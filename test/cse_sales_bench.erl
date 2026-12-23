%% cse_sales_bench.erl
%% The sales desk under load (not a test: tools/bench_sales.sh runs it).
%%
%%   throughput   orders per second against the number of sellers: stock enough
%%                for every order, payment at once, C clients each ordering in turn
%%   drop         a product drop: S items, many more buyers at once; time to sell
%%                out, never more sold than there was, how fast "sold out" is
%%                answered after it
%%   durable      throughput with a durable store (store_dir): every seller command, and the
%%                desk's orders, on disk
%%   slow_pay     a payment that takes D ms (a facilitator's settle): orders in
%%                flight and holds, against the desk's max_in_flight
%%
%% Each case runs in a VM of its own (tools/bench_sales.sh starts one per case: a run
%% after another in the same VM inherited its garbage, and measured several times
%% slower), starts eSE afresh with the sales domain, and prints one JSON line.
-module(cse_sales_bench).

-export([main/1, run/2, cases/1]).

%% main([Scenario]): how many cases it has; main([Scenario, N]): its case N, run
main([S]) -> io:format("~b~n", [length(scenario(list_to_atom(S)))]);
main([S, N]) ->
    {Kind, Opts} = lists:nth(list_to_integer(N), scenario(list_to_atom(S))),
    io:format("~s~n", [json:encode(run(Kind, Opts))]).

cases(S) -> scenario(S).

scenario(throughput) ->
    [{throughput, #{sellers => S, clients => 1000, orders => 100_000}} || S <- [1, 2, 4, 8, 16, 32, 64]];
scenario(drop) ->
    [{drop, #{sellers => S, stock => 10_000, clients => 20_000, orders_per_client => 5}} || S <- [8, 32]];
scenario(durable) ->
    [{throughput, #{sellers => S, clients => 1000, orders => 50_000, durable => true, backend => B}}
     || B <- [dets, wal], S <- [8, 16, 32]];
%% x402 with a facilitator over HTTP answering in 50 ms (served by Cowboy when it is on the
%% path, so its server is not the limit): one httpc profile against cse_http's eight
%% x402 exact against batch-settlement, the same facilitator (50 ms over HTTP), 8 profiles:
%% exact is two facilitator calls an order (verify, settle); a batch voucher is one (verify),
%% its money moved later in a claim
scenario(batch) ->
    [{facilitator, #{sellers => 16, clients => 1000, orders => 20_000, delay_ms => 50, profiles => 8, scheme => S}}
     || S <- [exact, batch]];
scenario(facilitator) ->
    [{facilitator, #{sellers => 16, clients => 1000, orders => 20_000, delay_ms => 50, profiles => N}}
     || N <- [1, 8]];
scenario(slow_pay) ->
    [{slow_pay, #{sellers => 16, clients => C, orders => 20_000, pay_ms => 50, max_in_flight => M}}
     || {C, M} <- [{1000, 10_000}, {5000, 10_000}, {5000, 2000}]].

%% -- one run -----------------------------------------------------------------------------

run(facilitator, Opts) -> facilitator(Opts);
run(Kind, Opts) ->
    Dir = case maps:get(durable, Opts, false) of
        true ->
            D = "/tmp/ese-bench-" ++ integer_to_list(erlang:unique_integer([positive])),
            application:set_env(ese, store_dir, D),
            application:set_env(ese, store_backend, maps:get(backend, Opts, dets)),
            D;
        false -> undefined
    end,
    {Sup, Desk} = start(maps:get(max_in_flight, Opts, 1_000_000)),
    try
        Stock = case Kind of drop -> maps:get(stock, Opts); _ -> 10_000_000 end,
        S = maps:get(sellers, Opts),
        {ok, _} = cse_sales:add_product(#{product => <<"p">>, stock => Stock, price => 1_000_000, sellers => S}),
        Pay = case maps:get(pay_ms, Opts, 0) of
            0 -> fun(_) -> {ok, #{}} end;
            Ms -> fun(_) -> timer:sleep(Ms), {ok, #{}} end
        end,
        C = maps:get(clients, Opts),
        PerClient = maps:get(orders_per_client, Opts, maps:get(orders, Opts, 0) div C),
        erlang:garbage_collect(),
        T0 = erlang:monotonic_time(microsecond),
        Rs = clients(C, PerClient, Pay),
        Wall = erlang:monotonic_time(microsecond) - T0,
        report(Kind, Opts, Wall, Rs, Stock)
    after
        stop(Sup, Desk),
        _ = Dir =/= undefined andalso os:cmd("rm -rf " ++ Dir)
    end.

%% C clients at once, each placing N orders one after another: [{Outcome, Us, AtUs}]
clients(C, N, Pay) ->
    Me = self(),
    T0 = erlang:monotonic_time(microsecond),
    Pids = [spawn_link(fun() -> Me ! {self(), client(I, N, Pay, T0, [])} end) || I <- lists:seq(1, C)],
    lists:append([receive {P, R} -> R end || P <- Pids]).

client(_I, 0, _Pay, _T0, Acc) -> Acc;
client(I, N, Pay, T0, Acc) ->
    Id = <<(integer_to_binary(I))/binary, "/", (integer_to_binary(N))/binary>>,
    T = erlang:monotonic_time(microsecond),
    R = cse_sales:buy(#{order => Id, product => <<"p">>, qty => 1, buyer => integer_to_binary(I)}, #{pay => Pay}),
    T1 = erlang:monotonic_time(microsecond),
    client(I, N - 1, Pay, T0, [{outcome(R), T1 - T, T1 - T0} | Acc]).

outcome({ok, _}) -> ok;
outcome({busy, _}) -> busy;
outcome({error, sold_out}) -> sold_out;
outcome({error, Why}) -> {error, Why}.

report(Kind, Opts, Wall, Rs, Stock) ->
    Count = fun(O) -> length([x || {X, _, _} <- Rs, X =:= O]) end,
    Ok = Count(ok),
    Lat = fun(Sel) -> pcts(lists:sort([Us || {O, Us, _} <- Rs, Sel(O)])) end,
    #{sold := Sold, stock := Left, held := Held} = totals(),
    Base = #{scenario => Kind, durable => maps:get(durable, Opts, false), backend => maps:get(backend, Opts, null),
             sellers => maps:get(sellers, Opts), clients => maps:get(clients, Opts),
             orders => length(Rs), wall_s => round3(Wall / 1.0e6),
             orders_per_s => round(length(Rs) / (Wall / 1.0e6)),
             sales_per_s => round(Ok / (Wall / 1.0e6)),
             ok => Ok, busy => Count(busy), sold_out => Count(sold_out),
             errors => length(Rs) - Ok - Count(busy) - Count(sold_out),
             latency_ok_us => Lat(fun(O) -> O =:= ok end),
             %% the books: what the sellers say against what the buyers got
             sold => Sold, left => Left, held => Held, oversold => Sold > Stock orelse Sold =/= Ok},
    Extra = case Kind of
        drop ->
            %% the last sale, and how "sold out" is answered once it is
            Last = lists:max([0 | [At || {ok, _, At} <- Rs]]),
            #{stock => Stock, sold_out_after_s => round3(Last / 1.0e6),
              latency_sold_out_us => Lat(fun(O) -> O =:= sold_out end)};
        slow_pay ->
            #{pay_ms => maps:get(pay_ms, Opts), max_in_flight => maps:get(max_in_flight, Opts),
              latency_busy_us => Lat(fun(O) -> O =:= busy end)};
        throughput -> #{}
    end,
    maps:merge(Base, Extra).

totals() ->
    [P] = maps:get(products, cse_sales:stats()),
    P.

pcts([]) -> null;
pcts(L) ->
    N = length(L),
    At = fun(Q) -> lists:nth(max(1, min(N, round(Q * N))), L) end,
    #{p50 => At(0.5), p90 => At(0.9), p99 => At(0.99), max => lists:last(L)}.

round3(X) -> round(X * 1000) / 1000.

%% -- eSE, fresh for each run ----------------------------------------------------------------

start(MaxInFlight) ->
    application:load(ese),
    application:set_env(ese, entity, cse_sales_entity),
    application:set_env(ese, safety_rules, cse_sales_rules),
    application:set_env(ese, metrics, false),
    %% holds bounded per seller as in production; a run's orders all fit
    application:set_env(ese, safety_policy, #{max_holds => 100_000}),
    {ok, Sup} = ese_sup:start_link(),
    unlink(Sup),
    {ok, Desk} = cse_sales:start_link(#{max_in_flight => MaxInFlight, buyer_rate_per_s => 1_000_000}),
    unlink(Desk),
    {Sup, Desk}.

stop(Sup, Desk) ->
    [begin Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end
     || P <- [Desk, Sup]],
    persistent_term:erase({ese_safety, policy}),
    ok.

%% -- x402 purchases, verified and settled by a facilitator over HTTP ---------------------------

facilitator(#{profiles := N, delay_ms := D} = Opts) ->
    Scheme = maps:get(scheme, Opts, exact),
    application:load(ese),
    application:set_env(cse, http_profiles, N),
    persistent_term:put({cse_test_facilitator, delay_ms}, D),
    ets:new(cse_test_x402, [named_table, public, {write_concurrency, true}]),
    {ok, _} = application:ensure_all_started(inets),
    Dir = filename:basedir(user_cache, "ese-bench-facilitator"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    {Server, Port, Stop} = case code:ensure_loaded(cowboy) of
        {module, cowboy} ->
            {ok, CPort} = cse_test_facilitator_cowboy:start(),
            {cowboy, CPort, fun() -> cowboy:stop_listener(cse_test_facilitator_cowboy) end};
        _ ->
            {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "f"},
                                          {server_root, Dir}, {document_root, Dir}, {max_clients, 10_000},
                                          {modules, [cse_test_facilitator_httpd]}]),
            [{port, IPort}] = httpd:info(H, [port]),
            {inets, IPort, fun() -> inets:stop(httpd, H) end}
    end,
    PayTo = <<"0x00000000000000000000000000000000000000aa">>,
    Auth = <<"0x00000000000000000000000000000000000000f1">>,
    application:set_env(cse, x402, #{pay_to => PayTo, schemes => [exact, batch], batch_receiver_authorizer => Auth,
                                     batch_min_deposit => <<"1">>, batch_tick_ms => 3_600_000,
                                     facilitator => {http, list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port))}}),
    {Sup, Desk} = start(1_000_000),
    Channels = case Scheme of
        batch -> {ok, Ch} = cse_channels:start_link(), unlink(Ch), Ch;
        exact -> none
    end,
    try
        {ok, _} = cse_sales:add_product(#{product => <<"p">>, stock => 10_000_000, price => 1_000_000,
                                          sellers => maps:get(sellers, Opts), protocols => [x402]}),
        {ok, Prod} = cse_sales:product(<<"p">>),
        Req = case Scheme of
            exact -> cse_x402:requirements(Prod, 1);
            batch -> cse_x402:batch_requirements(Prod, 1)
        end,
        Price = binary_to_integer(maps:get(<<"amount">>, Req)),
        C = maps:get(clients, Opts),
        Per = maps:get(orders, Opts) div C,
        Me = self(),
        T0 = erlang:monotonic_time(microsecond),
        Pids = [spawn_link(fun() ->
                    Me ! {self(), [begin
                        Nonce = <<"0x", (integer_to_binary(I))/binary, "x", (integer_to_binary(K))/binary>>,
                        Pay = case Scheme of
                            batch -> channel_payment(Req, PayTo, Auth, I, K, Price);
                            exact -> #{<<"x402Version">> => 2, <<"accepted">> => Req,
                                <<"payload">> => #{<<"signature">> => <<"good">>,
                                                   <<"authorization">> => #{<<"from">> => <<"0xB", (integer_to_binary(I))/binary>>,
                                                                            <<"to">> => PayTo, <<"value">> => maps:get(<<"amount">>, Req),
                                                                            <<"nonce">> => Nonce, <<"validAfter">> => <<"0">>,
                                                                            <<"validBefore">> => <<"9999999999">>}}}
                        end,
                        T = erlang:monotonic_time(microsecond),
                        R = cse_x402:purchase(Prod, 1, Pay),
                        {outcome(R), erlang:monotonic_time(microsecond) - T, 0}
                    end || K <- lists:seq(1, Per)]} end) || I <- lists:seq(1, C)],
        Rs = lists:append([receive {P, R} -> R end || P <- Pids]),
        Wall = erlang:monotonic_time(microsecond) - T0,
        Count = fun(O) -> length([x || {X, _, _} <- Rs, X =:= O]) end,
        Ok = Count(ok),
        #{sold := Sold} = totals(),
        #{scenario => facilitator, scheme => Scheme, profiles => N, server => Server, delay_ms => D, sellers => maps:get(sellers, Opts), clients => C,
          orders => length(Rs), ok => Ok, sold => Sold, busy => Count(busy), sold_out => Count(sold_out),
          oversold => Sold =/= Ok,
          wall_s => round3(Wall / 1.0e6), orders_per_s => round(length(Rs) / (Wall / 1.0e6)),
          latency_ok_us => pcts(lists:sort([Us || {ok, Us, _} <- Rs]))}
    after
        _ = is_pid(Channels) andalso begin
            Ref = monitor(process, Channels), exit(Channels, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end
        end,
        stop(Sup, Desk),
        Stop()
    end.

%% buyer I's K-th order on its own channel: the first a deposit (plenty) with its voucher,
%% the next ones vouchers only, each one price higher
channel_payment(Req, PayTo, Auth, I, K, Price) ->
    Cid = <<"0xch", (integer_to_binary(I))/binary>>,
    Cfg = #{<<"payer">> => <<"0xB", (integer_to_binary(I))/binary>>, <<"payerAuthorizer">> => <<"0x0">>,
            <<"receiver">> => PayTo, <<"receiverAuthorizer">> => Auth, <<"token">> => maps:get(<<"asset">>, Req),
            <<"withdrawDelay">> => 3600, <<"salt">> => Cid},
    PL = #{<<"type">> => case K of 1 -> <<"deposit">>; _ -> <<"voucher">> end, <<"channelConfig">> => Cfg,
           <<"voucher">> => #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(K * Price),
                              <<"signature">> => <<"good">>}},
    PL1 = case K of
        1 -> PL#{<<"deposit">> => #{<<"amount">> => integer_to_binary(1000 * Price),
                                    <<"authorization">> => #{<<"erc3009Authorization">> =>
                                        #{<<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>,
                                          <<"salt">> => <<"0x01">>, <<"signature">> => <<"good">>}}}};
        _ -> PL
    end,
    #{<<"x402Version">> => 2, <<"accepted">> => Req, <<"payload">> => PL1}.
