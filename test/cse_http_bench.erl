%% cse_http_bench.erl
%% The sales desk through its HTTP front, under load (tools/bench_http.sh runs it).
%% Two VMs, so the load does not share the server's schedulers:
%%   server(Port, Sellers, Front)  an eSE seller selling over x402 through cse_x402_httpd
%%                                 (inets) or cse_x402_cowboy (Front: inets | cowboy), with
%%                                 the stand-in facilitator (cse_test_facilitator): HTTP and
%%                                 the desk are measured, not a network's round trip
%%   client(Port, Conns, Orders)   Conns keep-alive connections, each placing its share of
%%                                 Orders in turn (POST /orders with a PAYMENT-SIGNATURE),
%%                                 written to the socket directly; prints one JSON line
-module(cse_http_bench).

-export([server/1, client/1]).

-define(PAY_TO, <<"0x00000000000000000000000000000000000000aa">>).

%% -- the server ------------------------------------------------------------------------------

server([Port, Sellers, Front]) -> server([Port, Sellers, Front, peer]);
server([Port, Sellers, Front, RateBy]) ->
    application:load(ese),
    [application:set_env(ese, K, V) || {K, V} <- [{entity, cse_sales_entity}, {safety_rules, cse_sales_rules},
                                                   {metrics, false},
                                                   {safety_policy, #{max_holds => 100_000}}]],
    ok = application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                                             rate_by => RateBy}),
    ets:new(cse_test_x402, [named_table, public, {write_concurrency, true}]),
    {ok, _} = ese_sup:start_link(),
    {ok, _} = cse_sales:start_link(#{max_in_flight => 1_000_000, buyer_rate_per_s => 1_000_000}),
    {ok, _} = cse_sales:add_product(#{product => <<"p">>, stock => 10_000_000, price => 1_000_000,
                                      sellers => list_to_integer(atom_to_list(Sellers)), protocols => [x402]}),
    P = list_to_integer(atom_to_list(Port)),
    {ok, _} = case Front of
        inets -> cse_x402_httpd:start(#{port => P, max_clients => 100_000});
        cowboy -> cse_x402_cowboy:start(#{port => P});
        none -> {ok, none}                          %% the handler alone (no HTTP)
    end,
    io:format("up~n"),
    receive stop -> ok end.

%% -- the client ------------------------------------------------------------------------------

client([Port, Conns, Orders]) ->
    P = list_to_integer(atom_to_list(Port)),
    C = list_to_integer(atom_to_list(Conns)),
    N = list_to_integer(atom_to_list(Orders)),
    Req = req(),
    Me = self(),
    %% every request built before the clock starts: the load generator's own work is not measured
    Pids = [spawn_link(fun() ->
                           Reqs = [request(I, K, Req) || K <- lists:seq(1, N div C)],
                           Me ! {ready, self()},
                           receive go -> ok end,
                           Me ! {self(), conn(P, Reqs)}
                       end) || I <- lists:seq(1, C)],
    [receive {ready, Pid} -> ok end || Pid <- Pids],
    T0 = erlang:monotonic_time(microsecond),
    [Pid ! go || Pid <- Pids],
    Rs = lists:append([receive {Pid, R} -> R end || Pid <- Pids]),
    Wall = erlang:monotonic_time(microsecond) - T0,
    Lat = lists:sort([Us || {_, Us} <- Rs]),
    Codes = lists:foldl(fun({S, _}, M) -> M#{S => maps:get(S, M, 0) + 1} end, #{}, Rs),
    io:format("~s~n", [json:encode(#{scenario => http, conns => C, orders => length(Rs),
                                     wall_s => round(Wall / 1000) / 1000,
                                     orders_per_s => round(length(Rs) / (Wall / 1.0e6)),
                                     status => maps:from_list([{integer_to_binary(K), V} || K := V <- Codes]),
                                     latency_us => pcts(Lat)})]).

%% one keep-alive connection: its orders in turn, each with its own payment (nonce)
conn(Port, Reqs) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {packet, raw}, {nodelay, true}]),
    R = [order(S, Bytes) || Bytes <- Reqs],
    gen_tcp:close(S),
    R.

order(S, Bytes) ->
    T = erlang:monotonic_time(microsecond),
    ok = gen_tcp:send(S, Bytes),
    Status = response(S, <<>>),
    {Status, erlang:monotonic_time(microsecond) - T}.

request(I, K, Req) ->
    Nonce = <<"0x", (integer_to_binary(I))/binary, "x", (integer_to_binary(K))/binary>>,
    From = <<"0xB", (integer_to_binary(I))/binary>>,
    Pay = #{<<"x402Version">> => 2, <<"accepted">> => Req,
            <<"payload">> => #{<<"signature">> => <<"good">>,
                               <<"authorization">> => #{<<"from">> => From, <<"to">> => ?PAY_TO,
                                                        <<"value">> => maps:get(<<"amount">>, Req), <<"nonce">> => Nonce,
                                                        <<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>}}},
    Body = <<"{\"sku\": \"p\", \"qty\": 1}">>,
    Sig = base64:encode(iolist_to_binary(json:encode(Pay))),
    iolist_to_binary(["POST /orders HTTP/1.1\r\nHost: b\r\nContent-Type: application/json\r\n",
                      "Content-Length: ", integer_to_binary(byte_size(Body)), "\r\n",
                      "PAYMENT-SIGNATURE: ", Sig, "\r\n\r\n", Body]).

%% one response: its status, its body read to its Content-Length
response(S, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [<<_:9/binary, Code:3/binary, _/binary>> | Lines] = binary:split(Head, <<"\r\n">>, [global]),
            Len = hd([binary_to_integer(string:trim(V)) || L <- Lines,
                                                           [K, V] <- [binary:split(L, <<":">>)],
                                                           string:lowercase(K) =:= <<"content-length">>] ++ [0]),
            ok = body(S, Len - byte_size(Rest)),
            binary_to_integer(Code);
        [_] ->
            {ok, More} = gen_tcp:recv(S, 0, 30_000),
            response(S, <<Acc/binary, More/binary>>)
    end.

body(_S, N) when N =< 0 -> ok;
body(S, N) -> {ok, B} = gen_tcp:recv(S, 0, 30_000), body(S, N - byte_size(B)).

req() ->
    #{<<"scheme">> => <<"exact">>, <<"network">> => <<"eip155:84532">>,
      <<"asset">> => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>, <<"payTo">> => ?PAY_TO,
      <<"amount">> => <<"1000000">>, <<"maxTimeoutSeconds">> => 120,
      <<"extra">> => #{<<"name">> => <<"USDC">>, <<"version">> => <<"2">>}}.

pcts([]) -> null;
pcts(L) ->
    N = length(L),
    At = fun(Q) -> lists:nth(max(1, min(N, round(Q * N))), L) end,
    #{p50 => At(0.5), p90 => At(0.9), p99 => At(0.99), max => lists:last(L)}.
