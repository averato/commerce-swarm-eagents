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
scenario(slow_pay) ->
    [{slow_pay, #{sellers => 16, clients => C, orders => 20_000, pay_ms => 50, max_in_flight => M}}
     || {C, M} <- [{1000, 10_000}, {5000, 10_000}, {5000, 2000}]].

%% -- one run -----------------------------------------------------------------------------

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
