%% Native bindings for waldo: sockets, TLS upgrade, zlib, crypto primitives,
%% a send to a registered name and a few binary helpers. Protocol logic lives in Gleam; this module only
%% converts between Erlang terms and the shapes the Gleam code expects.
-module(waldo_ffi).

-export([
    connect/3,
    send/2,
    recv/3,
    activate/1,
    close/1,
    upgrade_tls/5,
    classify/1,
    inflate_open/0,
    inflate/2,
    inflate_close/1,
    compress/1,
    crc32/1,
    repeat/2,
    des_ecb_encrypt/2,
    aes_128_ecb_encrypt/2,
    md5/1,
    dh_generate/2,
    dh_compute/4,
    random_bytes/1,
    rgbx_to_rgba/1,
    rgbx_to_rgb/1,
    rgb_to_rgbx/1,
    latin1_to_string/1,
    monotonic_ms/0,
    send_to_name/2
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
        {error, Reason} -> {error, reason(Reason)}
    end.

send({tcp, S}, Data) -> result(gen_tcp:send(S, Data));
send({tls, S}, Data) -> result(ssl:send(S, Data)).

recv(_Socket, 0, _Timeout) ->
    {ok, <<>>};
recv({tcp, S}, Length, Timeout) ->
    recv_result(gen_tcp:recv(S, Length, Timeout));
recv({tls, S}, Length, Timeout) ->
    recv_result(ssl:recv(S, Length, Timeout)).

activate({tcp, S}) -> result(inet:setopts(S, [{active, once}]));
activate({tls, S}) -> result(ssl:setopts(S, [{active, once}])).

close({tcp, S}) ->
    _ = gen_tcp:close(S),
    nil;
close({tls, S}) ->
    _ = ssl:close(S),
    nil.

%% Verification is {verify_peer, CaSource} or verify_none; Anonymous selects
%% anonymous Diffie-Hellman suites, which authenticate no server.
upgrade_tls({tcp, S}, Verification, ServerName, Anonymous, Timeout) ->
    _ = application:ensure_all_started(ssl),
    %% Failures return as values with their reason; skip the alert reports.
    Options = [{log_level, error} | tls_options(Verification, ServerName, Anonymous)],
    case ssl:connect(S, Options, Timeout) of
        {ok, Tls} -> {ok, {tls, Tls}};
        {error, Reason} -> {error, reason(Reason)}
    end;
upgrade_tls({tls, _}, _, _, _, _) ->
    {error, <<"already encrypted">>}.

tls_options(_, _, true) ->
    Versions = ['tlsv1.2'],
    Suites = ssl:filter_cipher_suites(ssl:cipher_suites(anonymous, 'tlsv1.2'), []),
    [{verify, verify_none}, {versions, Versions}, {ciphers, Suites}];
tls_options(verify_none, _, false) ->
    [{verify, verify_none}];
tls_options({verify_peer, Source}, ServerName, false) ->
    Base = [
        {verify, verify_peer},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ],
    Ca =
        case Source of
            system_certificates -> [{cacerts, public_key:cacerts_get()}];
            {ca_certificate_file, Path} -> [{cacertfile, binary_to_list(Path)}]
        end,
    Name =
        case ServerName of
            {some, N} -> [{server_name_indication, binary_to_list(N)}];
            none -> []
        end,
    Base ++ Ca ++ Name.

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

compress(Data) -> zlib:compress(Data).

crc32(Data) -> erlang:crc32(Data).

repeat(Bin, Count) when Count > 0 -> binary:copy(Bin, Count);
repeat(_, _) -> <<>>.

des_ecb_encrypt(Key, Data) ->
    crypto:crypto_one_time(des_ecb, Key, Data, true).

aes_128_ecb_encrypt(Key, Data) ->
    crypto:crypto_one_time(aes_128_ecb, Key, Data, [{encrypt, true}, {padding, none}]).

md5(Data) -> crypto:hash(md5, Data).

dh_generate(Prime, Generator) ->
    {Public, Private} = crypto:generate_key(dh, [Prime, Generator]),
    {Public, Private}.

dh_compute(OtherPublic, Private, Prime, Generator) ->
    crypto:compute_key(dh, OtherPublic, Private, [Prime, Generator]).

random_bytes(N) -> crypto:strong_rand_bytes(N).

rgbx_to_rgba(Bin) -> <<<<R, G, B, 255>> || <<R, G, B, _>> <= Bin>>.

rgbx_to_rgb(Bin) -> <<<<R, G, B>> || <<R, G, B, _>> <= Bin>>.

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
            Pid ! {Name, Message},
            {ok, nil}
    end.

result(ok) -> {ok, nil};
result({error, Reason}) -> {error, reason(Reason)}.

recv_result({ok, Data}) -> {ok, Data};
recv_result({error, Reason}) -> {error, reason(Reason)}.

%% An atom that names no POSIX error, such as timeout or closed, is its own
%% text; the handshake matches on those two.
reason(Reason) when is_atom(Reason) ->
    case inet:format_error(Reason) of
        "unknown POSIX error" ++ _ -> atom_to_binary(Reason);
        Text -> unicode:characters_to_binary(Text)
    end;
reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~0p", [Reason])).
