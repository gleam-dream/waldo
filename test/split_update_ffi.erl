%% A scripted RFB server for one connection: it answers the first request with
%% a whole 4x4 screen, and the first incremental request with one update of two
%% rectangles, the second sent late. Real servers send too fast to time this.
-module(split_update_ffi).
-export([serve/2]).

-define(SIZE, 4).

%% Returns the port. Waits Before ms, then sends the first rectangle, and the
%% second one Between ms later.
serve(Before, Between) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listener),
    spawn_link(fun() -> session(Listener, Before, Between) end),
    Port.

session(Listener, Before, Between) ->
    {ok, Socket} = gen_tcp:accept(Listener),
    ok = gen_tcp:send(Socket, <<"RFB 003.008\n">>),
    {ok, _} = gen_tcp:recv(Socket, 12),
    ok = gen_tcp:send(Socket, <<1, 1>>),
    {ok, <<1>>} = gen_tcp:recv(Socket, 1),
    ok = gen_tcp:send(Socket, <<0:32>>),
    {ok, _} = gen_tcp:recv(Socket, 1),
    Format = <<32, 24, 0, 1, 255:16, 255:16, 255:16, 0, 8, 16, 0:24>>,
    ok = gen_tcp:send(Socket, <<?SIZE:16, ?SIZE:16, Format/binary, 4:32, "test">>),
    Rest = until(Socket, <<3, 0, 0:32, ?SIZE:16, ?SIZE:16>>, <<>>),
    ok = gen_tcp:send(Socket, [<<0, 0, 1:16>>, rectangle(?SIZE)]),
    _ = until(Socket, <<3, 1, 0:32, ?SIZE:16, ?SIZE:16>>, Rest),
    timer:sleep(Before),
    ok = gen_tcp:send(Socket, [<<0, 0, 2:16>>, rectangle(1)]),
    timer:sleep(Between),
    ok = gen_tcp:send(Socket, rectangle(1)),
    closed(Socket).

closed(Socket) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, _} -> closed(Socket);
        {error, _} -> ok
    end.

rectangle(Size) ->
    <<0:16, 0:16, Size:16, Size:16, 0:32, 0:(Size * Size * 32)>>.

%% Reads until Message has arrived and returns the bytes after it.
until(Socket, Message, Seen) ->
    case binary:split(Seen, Message) of
        [_, Rest] -> Rest;
        [_] ->
            {ok, More} = gen_tcp:recv(Socket, 0, 5000),
            until(Socket, Message, <<Seen/binary, More/binary>>)
    end.
