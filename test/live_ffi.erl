-module(live_ffi).
-export([sh/1, write_file/2, slow_network/4]).

sh(Command) ->
    unicode:characters_to_binary(os:cmd(binary_to_list(Command))).

write_file(Path, Data) ->
    ok = file:write_file(Path, Data),
    nil.

slow_network(Port, Delay, Stall, Stalled) ->
    Loopback = {127, 0, 0, 1},
    Options = [binary, {active, false}, {nodelay, true}],
    {ok, Listener} = gen_tcp:listen(0, [{ip, Loopback} | Options]),
    {ok, Slow} = inet:port(Listener),
    spawn_link(fun() ->
        {ok, Client} = gen_tcp:accept(Listener),
        {ok, Server} = gen_tcp:connect(Loopback, Port, Options),
        spawn(fun() -> forward(Client, Server, Delay, never) end),
        forward(Server, Client, Delay, {3, Stall, Stalled})
    end),
    Slow.

%% A writer of its own sends each part when it is due, while this process
%% reads on.
forward(From, To, Delay, Pause) ->
    Writer = spawn(fun() -> deliver(To, Pause) end),
    read_on(From, Writer, Delay).

read_on(From, Writer, Delay) ->
    case gen_tcp:recv(From, 0) of
        {ok, Data} ->
            Writer ! {erlang:monotonic_time(millisecond) + Delay, Data},
            read_on(From, Writer, Delay);
        {error, _} ->
            Writer ! closed
    end.

deliver(To, Pause) ->
    receive
        closed ->
            gen_tcp:close(To);
        {Due, Data} ->
            timer:sleep(max(0, Due - erlang:monotonic_time(millisecond))),
            _ = gen_tcp:send(To, Data),
            deliver(To, pause(Data, Pause))
    end.

%% Counts the updates that hold one ExtendedDesktopSize rectangle (-308) and
%% are sent alone: only then does the pause come before what follows them.
pause(<<0, _, 1:16, _:64, -308:32/signed, Screens, _:24, _:Screens/binary-unit:128>>,
      {Count, Stall, Stalled}) ->
    case Count of
        1 ->
            timer:sleep(Stall),
            Stalled(),
            never;
        _ ->
            {Count - 1, Stall, Stalled}
    end;
pause(_, Pause) ->
    Pause.
