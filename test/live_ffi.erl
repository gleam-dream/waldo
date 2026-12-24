-module(live_ffi).
-export([sh/1, write_file/2, slow_network/3]).

sh(Command) ->
    unicode:characters_to_binary(os:cmd(binary_to_list(Command))).

write_file(Path, Data) ->
    ok = file:write_file(Path, Data),
    nil.

slow_network(Port, Delay, Stall) ->
    Loopback = {127, 0, 0, 1},
    Options = [binary, {active, false}, {nodelay, true}],
    {ok, Listener} = gen_tcp:listen(0, [{ip, Loopback} | Options]),
    {ok, Slow} = inet:port(Listener),
    spawn_link(fun() ->
        {ok, Client} = gen_tcp:accept(Listener),
        {ok, Server} = gen_tcp:connect(Loopback, Port, Options),
        spawn(fun() -> forward(Client, Server, Delay, Stall, never) end),
        forward(Server, Client, Delay, Stall, 3)
    end),
    Slow.

%% A writer of its own sends each part when it is due, while this process
%% reads on.
forward(From, To, Delay, Stall, Sizes) ->
    Writer = spawn(fun() -> deliver(To, Stall, Sizes) end),
    read_on(From, Writer, Delay).

read_on(From, Writer, Delay) ->
    case gen_tcp:recv(From, 0) of
        {ok, Data} ->
            Writer ! {erlang:monotonic_time(millisecond) + Delay, Data},
            read_on(From, Writer, Delay);
        {error, _} ->
            Writer ! closed
    end.

deliver(To, Stall, Sizes) ->
    receive
        closed ->
            gen_tcp:close(To);
        {Due, Data} ->
            timer:sleep(max(0, Due - erlang:monotonic_time(millisecond))),
            _ = gen_tcp:send(To, Data),
            case {Data, Sizes} of
                %% An update with one rectangle, ExtendedDesktopSize (-308).
                {<<0, _, 1:16, _:64, -308:32/signed, _/binary>>, 1} ->
                    timer:sleep(Stall),
                    deliver(To, Stall, never);
                {<<0, _, 1:16, _:64, -308:32/signed, _/binary>>, _} when is_integer(Sizes) ->
                    deliver(To, Stall, Sizes - 1);
                _ ->
                    deliver(To, Stall, Sizes)
            end
    end.
