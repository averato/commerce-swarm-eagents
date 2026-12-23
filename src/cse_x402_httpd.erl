%% cse_x402_httpd.erl
%% cse_x402 (and cse_a2a: /a2a, /.well-known/agent-card.json; cse_commerce: ACP's
%% /checkout_sessions, UCP's /checkout-sessions and /.well-known/ucp) served over HTTP
%% by OTP's own server (inets httpd), for a domain
%% that has no HTTP server of its own: start(#{port, ip}) -> {ok, Pid}.
%% Behind a TLS proxy in production, as any plain-HTTP service.
-module(cse_x402_httpd).

-export([start/1, stop/1, serve/1, encode/1]).
-export([do/1]).

-include_lib("inets/include/httpd.hrl").

start(Opts) ->
    {ok, _} = application:ensure_all_started(inets),
    Dir = filename:join(filename:basedir(user_cache, "ese"), "x402-httpd"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    inets:start(httpd, [{port, maps:get(port, Opts, 8401)}, {bind_address, maps:get(ip, Opts, {127, 0, 0, 1})},
                        {server_name, "ese-x402"}, {server_root, Dir}, {document_root, Dir},
                        {modules, [?MODULE]}, {max_clients, maps:get(max_clients, Opts, 10_000)}]).

stop(Pid) -> inets:stop(httpd, Pid).

do(#mod{method = Method, request_uri = Uri, parsed_header = H, entity_body = Body, http_version = Ver,
        socket_type = Type, socket = Sock, init_data = #init_data{peername = Peer}}) ->
    {Path, Qs} = case string:split(Uri, "?") of [P, Q] -> {P, Q}; [P] -> {P, ""} end,
    Req = #{method => list_to_binary(Method), path => list_to_binary(Path), qs => list_to_binary(Qs),
            headers => maps:from_list([{list_to_binary(string:lowercase(K)), list_to_binary(V)} || {K, V} <- H]),
            body => iolist_to_binary(Body), peer => peer(Peer)},
    {Code, Headers, Resp} = serve(Req),
    {CType, Out} = encode(Resp),
    %% the head written here: httpd would send x402's PAYMENT-* headers as Payment-*, which
    %% names them the same for HTTP, but not for every client (eagent's example wallet among them)
    Head = [Ver, " ", integer_to_list(Code), " ", httpd_util:reason_phrase(Code), "\r\n",
            [[N, ": ", V, "\r\n"] || {N, V} <- [{"Content-Type", CType},
                                                {"Content-Length", integer_to_list(byte_size(Out))}
                                                | [{string:uppercase(binary_to_list(K)), V} || K := V <- Headers,
                                                   not lists:member(string:lowercase(K), [<<"content-type">>,
                                                                                         <<"content-length">>])]]],
            "\r\n"],
    httpd_socket:deliver(Type, Sock, [Head, Out]),
    {proceed, [{response, {already_sent, Code, byte_size(Out)}}]}.

%% A request to its handler (x402, A2A and its card, eagent's commerce protocols, the
%% operators' cse_admin), and its answer: {Code, Headers, Body}, Body a map (JSON) or
%% {raw, ContentType, Binary}. cse_x402_cowboy serves the same.
encode({raw, CType, Bin}) -> {CType, Bin};
encode(Body) -> {<<"application/json">>, iolist_to_binary(json:encode(Body))}.

serve(#{path := Path} = Req) ->
    Handler = case Path of
        <<"/console", _/binary>> -> cse_console;          %% a test node's console (off unless started)
        <<"/a2a", _/binary>> -> cse_a2a;
        <<"/.well-known/agent-card.json">> -> cse_a2a;
        _ -> case {cse_admin:route(Path), cse_commerce:route(Path)} of
                 {none, none} -> cse_x402;
                 {none, _} -> cse_commerce;
                 _ -> cse_admin
             end
    end,
    Resp = try Handler:handle(Req)
           catch C:E:St ->
               logger:error("[cse_x402] ~0p:~0p ~0p", [C, E, St]),
               {500, #{}, #{error => <<"internal error">>}}
           end,
    %% a test node's console sees every exchange but its own (nothing when it is off)
    _ = Handler =/= cse_console andalso cse_console:observe(Req, Resp),
    Resp.

%% the connecting address, for the desk's per-buyer rate
peer({_Port, "unknown"}) -> undefined;
peer({_Port, Addr}) when is_list(Addr) -> list_to_binary(Addr);
peer(_) -> undefined.
