%% Scripted RFB servers, each for one connection, for what real servers do too
%% fast or never. Each returns its port.
-module(scripted_server_ffi).
-export([split_update/2, idle/0, bells/1, stalled_tls/0]).

-define(SIZE, 4).

%% Answers the first request with a whole 4x4 screen, and the first incremental
%% request with one update of two rectangles: the first after Before ms, the
%% second Between ms later.
split_update(Before, Between) ->
    serve(fun(Socket) ->
        Rest = log_in(Socket),
        _ = until(Socket, <<3, 1, 0:32, ?SIZE:16, ?SIZE:16>>, Rest),
        timer:sleep(Before),
        ok = gen_tcp:send(Socket, [<<0, 0, 2:16>>, rectangle(1)]),
        timer:sleep(Between),
        ok = gen_tcp:send(Socket, rectangle(1))
    end).

%% Logs the client in, sends the first screen and nothing more.
idle() ->
    serve(fun log_in/1).

%% Rings the bell Count times once the pointer moves to 1, 1.
bells(Count) ->
    serve(fun(Socket) ->
        Rest = log_in(Socket),
        _ = until(Socket, <<5, 0, 1:16, 1:16>>, Rest),
        ok = gen_tcp:send(Socket, binary:copy(<<2>>, Count))
    end).

%% Agrees on VeNCrypt with anonymous TLS, then never answers the TLS handshake.
stalled_tls() ->
    serve(fun(Socket) ->
        ok = gen_tcp:send(Socket, <<"RFB 003.008\n">>),
        {ok, _} = gen_tcp:recv(Socket, 12),
        ok = gen_tcp:send(Socket, <<1, 19>>),
        {ok, <<19>>} = gen_tcp:recv(Socket, 1),
        ok = gen_tcp:send(Socket, <<0, 2>>),
        {ok, <<0, 2>>} = gen_tcp:recv(Socket, 2),
        ok = gen_tcp:send(Socket, <<0, 1, 257:32>>),
        {ok, <<257:32>>} = gen_tcp:recv(Socket, 4),
        ok = gen_tcp:send(Socket, <<1>>)
    end).

serve(Script) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listener),
    spawn_link(fun() ->
        {ok, Socket} = gen_tcp:accept(Listener),
        try Script(Socket) of
            _ -> closed(Socket)
        catch
            %% The client may leave at any point.
            error:{badmatch, {error, closed}} -> ok
        end
    end),
    Port.

%% Returns the bytes received after the first full request.
log_in(Socket) ->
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
    Rest.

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
