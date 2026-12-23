%% Native bindings for waldo: sockets, TLS upgrade, zlib, crypto primitives,
%% a send to a registered name and a few binary helpers. Protocol logic lives
%% in Gleam; this module only converts between Erlang terms and the shapes the
%% Gleam code expects.
-module(waldo_ffi).

-export([
    connect/3,
    send/2,
    unsent/1,
    limit_sends/2,
    unlimit_sends/1,
    recv/3,
    pause/1,
    read/2,
    resume/2,
    activate/1,
    close/1,
    give/2,
    upgrade_tls/4,
    classify/1,
    inflate_open/0,
    inflate/2,
    inflate_close/1,
    repeat/2,
    des_ecb_encrypt/2,
    aes_128_ecb_encrypt/2,
    md5/1,
    dh_generate/2,
    dh_compute/4,
    rgbx_to_rgba/1,
    rgb_to_rgbx/1,
    latin1_to_string/1,
    monotonic_ms/0,
    has_message/2,
    send_to_name/2,
    send_named/3
]).

%% A socket is {tcp, Port} or {tls, SslSocket}, opaque to Gleam.

connect(Host, Port, Timeout) ->
    Options = [
        binary,
        {packet, raw},
        {active, false},
        {nodelay, true},
        {keepalive, true},
        {recbuf, 1048576},
        {buffer, 1048576}
    ],
    case gen_tcp:connect(binary_to_list(Host), Port, Options, Timeout) of
        {ok, Socket} -> {ok, {tcp, Socket}};
        {error, Reason} -> {error, socket_error(Reason)}
    end.

send({tcp, S}, Data) -> result(gen_tcp:send(S, Data));
send({tls, S}, Data) -> result(ssl:send(S, Data)).

%% Bytes accepted by send that the network has not taken yet. A send blocks
%% while there are many. A closed socket holds none; sending says why.
unsent({tcp, S}) -> unsent_bytes(inet:getstat(S, [send_pend]));
unsent({tls, S}) -> unsent_bytes(ssl:getstat(S, [send_pend])).

unsent_bytes({ok, [{send_pend, Bytes}]}) -> Bytes;
unsent_bytes({error, _}) -> 0.

%% Until unlimit_sends, a send fails after Timeout, and a close drops what is
%% unsent. Without this both can wait minutes for a server that stopped reading.
limit_sends(Socket, Timeout) ->
    set_options(Socket, [
        {send_timeout, Timeout}, {send_timeout_close, true}, {linger, {true, 0}}
    ]).

unlimit_sends(Socket) ->
    set_options(Socket, [
        {send_timeout, infinity}, {send_timeout_close, false}, {linger, {false, 0}}
    ]).

%% A closed socket takes no options; its next use says why.
set_options({tcp, S}, Options) ->
    _ = inet:setopts(S, Options),
    nil;
set_options({tls, S}, Options) ->
    _ = ssl:setopts(S, Options),
    nil.

recv(_Socket, 0, _Timeout) ->
    {ok, <<>>};
recv({tcp, S}, Length, Timeout) ->
    received(gen_tcp:recv(S, Length, Timeout));
recv({tls, S}, Length, Timeout) ->
    received(ssl:recv(S, Length, Timeout)).

%% Stops the socket's messages and returns the data of those already here.
pause(Socket) ->
    _ = case Socket of
        {tcp, S} -> inet:setopts(S, [{active, false}]);
        {tls, S} -> ssl:setopts(S, [{active, false}])
    end,
    iolist_to_binary(queued_data()).

queued_data() ->
    receive
        {tcp, _, Data} -> [Data | queued_data()];
        {ssl, _, Data} -> [Data | queued_data()]
    after 0 -> []
    end.

%% Whatever a paused socket has, or the first bytes within Timeout.
read({tcp, S}, Timeout) -> received(gen_tcp:recv(S, 0, Timeout));
read({tls, S}, Timeout) -> received(ssl:recv(S, 0, Timeout)).

%% Hands Data, read while paused, to the calling process as the socket's next
%% message. The socket is activated again when that message is handled.
resume(Socket, <<>>) ->
    activate(Socket);
resume({tcp, S}, Data) ->
    self() ! {tcp, S, Data},
    {ok, nil};
resume({tls, S}, Data) ->
    self() ! {ssl, S, Data},
    {ok, nil}.

activate({tcp, S}) -> result(inet:setopts(S, [{active, once}]));
activate({tls, S}) -> result(ssl:setopts(S, [{active, once}])).

close({tcp, S}) ->
    _ = gen_tcp:close(S),
    nil;
close({tls, S}) ->
    _ = ssl:close(S),
    nil.

%% Makes Pid the owner of the socket, which then closes when Pid ends.
give({tcp, S}, Pid) -> result(gen_tcp:controlling_process(S, Pid));
give({tls, S}, Pid) -> result(ssl:controlling_process(S, Pid)).

%% Tls is anonymous or {certificate, Verification}, a waldo/config
%% TlsVerification.
upgrade_tls({tcp, S}, Host, Tls, Timeout) ->
    _ = application:ensure_all_started(ssl),
    %% Failures return as values with their reason; skip the alert reports.
    case ssl:connect(S, [{log_level, error} | tls_options(Tls, Host)], Timeout) of
        {ok, Upgraded} -> {ok, {tls, Upgraded}};
        {error, Reason} -> {error, socket_error(Reason)}
    end.

tls_options(anonymous, _) ->
    Versions = ['tlsv1.2'],
    Suites = ssl:filter_cipher_suites(ssl:cipher_suites(anonymous, 'tlsv1.2'), []),
    [{verify, verify_none}, {versions, Versions}, {ciphers, Suites}];
tls_options({certificate, unverified}, _) ->
    [{verify, verify_none}];
tls_options({certificate, system_certificates}, Host) ->
    [{cacerts, public_key:cacerts_get()} | verify_host(Host)];
tls_options({certificate, {ca_certificate_file, Path}}, Host) ->
    [{cacertfile, binary_to_list(Path)} | verify_host(Host)].

verify_host(Host) ->
    [
        {verify, verify_peer},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]},
        {server_name_indication, binary_to_list(Host)}
    ].

%% Socket messages for the owning actor, without regard to which socket:
%% an actor owns exactly one.
classify({tcp, _, Data}) -> {socket_data, Data};
classify({ssl, _, Data}) -> {socket_data, Data};
classify({tcp_closed, _}) -> socket_closed;
classify({ssl_closed, _}) -> socket_closed;
classify({tcp_error, _, Reason}) -> {socket_failed, reason(Reason)};
classify({ssl_error, _, Reason}) -> {socket_failed, reason(Reason)};
classify(_) -> unrecognised.

%% One zlib stream per encoding per connection, owned by the actor.
inflate_open() ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z),
    Z.

inflate(Z, Data) ->
    try zlib:inflate(Z, Data) of
        Out -> {ok, iolist_to_binary(Out)}
    catch
        error:Reason -> {error, reason(Reason)}
    end.

inflate_close(Z) ->
    try zlib:close(Z) of
        _ -> nil
    catch
        _:_ -> nil
    end.

repeat(Bin, Count) when Count > 0 -> binary:copy(Bin, Count);
repeat(_, _) -> <<>>.

des_ecb_encrypt(Key, Data) ->
    crypto:crypto_one_time(des_ecb, Key, Data, true).

aes_128_ecb_encrypt(Key, Data) ->
    crypto:crypto_one_time(aes_128_ecb, Key, Data, [{encrypt, true}, {padding, none}]).

md5(Data) -> crypto:hash(md5, Data).

dh_generate(Prime, Generator) ->
    crypto:generate_key(dh, [Prime, Generator]).

dh_compute(OtherPublic, Private, Prime, Generator) ->
    crypto:compute_key(dh, OtherPublic, Private, [Prime, Generator]).

rgbx_to_rgba(Bin) -> <<<<R, G, B, 255>> || <<R, G, B, _>> <= Bin>>.

rgb_to_rgbx(Bin) -> <<<<R, G, B, 0>> || <<R, G, B>> <= Bin>>.

latin1_to_string(Bin) ->
    case unicode:characters_to_binary(Bin, latin1, utf8) of
        Out when is_binary(Out) -> Out;
        _ -> <<>>
    end.

monotonic_ms() -> erlang:monotonic_time(millisecond).

%% Looks the name up once and sends to the process found, so the name cannot
%% go missing in between. {Name, Message} is what a gleam_erlang named subject
%% receives.
send_to_name(Name, Message) ->
    case whereis(Name) of
        undefined ->
            {error, nil};
        Pid ->
            send_named(Pid, Name, Message),
            {ok, nil}
    end.

send_named(Pid, Name, Message) ->
    Pid ! {Name, Message},
    nil.

%% A gleam_erlang subject receives {Tag, Message}; the tag of a named one is
%% its name.
has_message(Subject, Check) ->
    Tag = case Subject of
        {named_subject, Name} -> Name;
        {subject, _, Reference} -> Reference
    end,
    {messages, Messages} = process_info(self(), messages),
    lists:any(fun
        ({T, Message}) when T =:= Tag -> Check(Message);
        (_) -> false
    end, Messages).

result(ok) -> {ok, nil};
result({error, Reason}) -> {error, reason(Reason)}.

received({ok, Data}) -> {ok, Data};
received({error, Reason}) -> {error, socket_error(Reason)}.

socket_error(timeout) -> timed_out;
socket_error(closed) -> closed;
socket_error(Reason) -> {failed, reason(Reason)}.

%% An atom that names no POSIX error, such as closed, is its own text.
reason(Reason) when is_atom(Reason) ->
    case inet:format_error(Reason) of
        "unknown POSIX error" ++ _ -> atom_to_binary(Reason);
        Text -> unicode:characters_to_binary(Text)
    end;
reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~0p", [Reason])).
