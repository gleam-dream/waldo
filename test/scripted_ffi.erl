%% Runs the scripts of `scripted.gleam`: one connection each, in order.
-module(scripted_ffi).
-export([count_ticks/2, serve/1, decrypt/2, halves/1, await_waiting/1, login_process/1, suspend/1, resume/1]).

serve(Scripts) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listener),
    %% Unlinked: a script the client did not follow shows as a failed login or
    %% a message that never comes, with this process's crash report.
    Server = spawn(fun() ->
        receive go -> ok end,
        lists:foreach(fun(Script) -> play(Listener, Script) end, Scripts)
    end),
    ok = gen_tcp:controlling_process(Listener, Server),
    Server ! go,
    Port.

play(Listener, Script) ->
    {ok, Socket} = gen_tcp:accept(Listener),
    steps(Script, {gen_tcp, Socket}, <<>>).

steps([], {Transport, Socket}, _) ->
    wait_for_close(Transport, Socket);
steps([drop | _], {Transport, Socket}, _) ->
    Transport:close(Socket);
steps([{send, Bytes} | Steps], {Transport, Socket} = Link, Seen) ->
    ok = Transport:send(Socket, Bytes),
    steps(Steps, Link, Seen);
steps([{'receive', Bytes} | Steps], Link, Seen) ->
    Size = byte_size(Bytes),
    <<Bytes:Size/binary, Rest/binary>> = at_least(Size, Link, Seen),
    steps(Steps, Link, Rest);
steps([{check, Size, Check} | Steps], Link, Seen) ->
    <<Bytes:Size/binary, Rest/binary>> = at_least(Size, Link, Seen),
    true = Check(Bytes),
    steps(Steps, Link, Rest);
steps([{await, Bytes} | Steps] = All, Link, Seen) ->
    case binary:split(Seen, Bytes) of
        [_, Rest] -> steps(Steps, Link, Rest);
        [_] -> steps(All, Link, at_least(byte_size(Seen) + 1, Link, Seen))
    end;
steps([{await_unless, Bytes, Request, Asked, Otherwise} | Steps] = All, Link, Seen) ->
    case binary:split(Seen, Bytes) of
        [Skipped, Rest] ->
            Next = case binary:match(Skipped, Request) of
                nomatch -> Otherwise;
                _ -> Asked
            end,
            steps(Next ++ Steps, Link, Rest);
        [_] -> steps(All, Link, at_least(byte_size(Seen) + 1, Link, Seen))
    end;
steps([{sleep, Time} | Steps], Link, Seen) ->
    timer:sleep(Time),
    steps(Steps, Link, Seen);
steps([{receive_slowly, Bytes} | Steps], {Transport, Socket} = Link, Seen) ->
    Size = byte_size(Seen),
    <<Seen:Size/binary, Rest/binary>> = Bytes,
    receive_slowly(Rest, Transport, Socket),
    steps(Steps, Link, <<>>);
steps([{tell, Subject} | Steps], Link, Seen) ->
    gleam@erlang@process:send(Subject, nil),
    steps(Steps, Link, Seen);
steps([{outlive, Pid} | Steps], Link, Seen) ->
    Ref = monitor(process, Pid),
    receive {'DOWN', Ref, _, _, _} -> ok end,
    steps(Steps, Link, Seen);
steps([closed | Steps], {Transport, Socket} = Link, Seen) ->
    case Transport:recv(Socket, 0, 3000) of
        {ok, _} -> steps([closed | Steps], Link, Seen);
        {error, Reason} when Reason =/= timeout -> steps(Steps, Link, Seen)
    end;
steps([{start_tls, Certificate} | Steps], {gen_tcp, Socket}, <<>>) ->
    {ok, _} = application:ensure_all_started(ssl),
    case ssl:handshake(Socket, tls_options(Certificate), 5000) of
        {ok, Tls} -> steps(Steps, {ssl, Tls}, <<>>);
        %% The client may refuse the certificate.
        {error, _} -> ok
    end.

at_least(Size, _, Seen) when byte_size(Seen) >= Size ->
    Seen;
at_least(Size, {Transport, Socket} = Link, Seen) ->
    {ok, More} = Transport:recv(Socket, 0, 15000),
    at_least(Size, Link, <<Seen/binary, More/binary>>).

receive_slowly(<<>>, _, _) ->
    ok;
receive_slowly(Bytes, Transport, Socket) ->
    Size = min(200000, byte_size(Bytes)),
    <<Next:Size/binary, Rest/binary>> = Bytes,
    {ok, Next} = Transport:recv(Socket, Size, 5000),
    timer:sleep(50),
    receive_slowly(Rest, Transport, Socket).

wait_for_close(Transport, Socket) ->
    case Transport:recv(Socket, 0, 10000) of
        {ok, _} -> wait_for_close(Transport, Socket);
        {error, _} -> ok
    end.

tls_options(false) ->
    %% The anonymous suites include some that need a shared key.
    Anonymous = fun(Exchange) -> lists:member(Exchange, [dh_anon, ecdh_anon]) end,
    Suites = ssl:filter_cipher_suites(
        ssl:cipher_suites(anonymous, 'tlsv1.2'), [{key_exchange, Anonymous}]),
    [{log_level, none}, {versions, ['tlsv1.2']}, {ciphers, Suites}];
tls_options(true) ->
    Key = {key, {rsa, 2048, 65537}},
    Chain = #{root => [Key], intermediates => [], peer => [Key]},
    #{server_config := Options} =
        public_key:pkix_test_data(#{server_chain => Chain, client_chain => Chain}),
    [{log_level, none}, {verify, verify_none} | Options].

decrypt(Key, Data) ->
    crypto:crypto_one_time(aes_128_ecb, Key, Data, [{encrypt, false}, {padding, none}]).

halves(Data) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z),
    First = iolist_to_binary(zlib:deflate(Z, Data, sync)),
    Second = iolist_to_binary(zlib:deflate(Z, Data, sync)),
    zlib:close(Z),
    {First, Second}.

await_waiting(Pid) ->
    case process_info(Pid, status) of
        {status, waiting} -> nil;
        undefined -> nil;
        _ -> erlang:yield(), await_waiting(Pid)
    end.

%% The process logging a supervised connection in: the only one it monitors
%% while nobody but the test subscribes.
login_process(Connection) ->
    {monitors, Monitors} = process_info(Connection, monitors),
    [Login] = [P || {process, P} <- Monitors, P =/= self()],
    Login.

suspend(Pid) -> erlang:suspend_process(Pid), nil.
resume(Pid) -> erlang:resume_process(Pid), nil.

%% How many clock messages the connection behind a handle takes in Time ms.
count_ticks(Desktop, Time) ->
    {ok, Pid} = gleam@erlang@process:subject_owner(element(2, Desktop)),
    erlang:trace(Pid, true, ['receive']),
    timer:sleep(Time),
    erlang:trace(Pid, false, ['receive']),
    ticks(0).

ticks(N) ->
    receive
        {trace, _, 'receive', {_, tick}} -> ticks(N + 1);
        {trace, _, 'receive', _} -> ticks(N)
    after 0 -> N
    end.
