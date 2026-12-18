%% cse_sales_cluster_test.erl
%% One product sold from several nodes (app env sales_nodes): each node's desk sells its
%% own slice, then its peers'. Skipped where Erlang distribution cannot start.
-module(cse_sales_cluster_test).
-include_lib("eunit/include/eunit.hrl").

cluster_test_() ->
    {timeout, 60,
     fun() ->
         case cse_wallet_cluster_test:distributed() of
             false -> ok;
             true -> slices()
         end
     end}.

slices() ->
    Path = lists:append([["-pa", filename:dirname(code:which(M))] || M <- [cse_sales, ?MODULE, ese_events]]),
    Peers = [begin {ok, P, N} = peer:start_link(#{name => peer:random_name(), args => Path}), {P, N} end
             || _ <- [1, 2]],
    [N1, N2] = Nodes = [N || {_, N} <- Peers],
    Buy = fun(N, Id) -> erpc:call(N, cse_sales, buy, [#{order => Id, product => <<"kb">>, qty => 1,
                                                        buyer => Id}, #{}]) end,
    Sold = fun(N, P) -> hd([S || #{product := X, sold := S} <- maps:get(products, erpc:call(N, cse_sales, stats, [])),
                                 X =:= P]) end,
    try
        %% each node its slice: kb 3 and 3; x none here, 2 there
        ok = erpc:call(N1, fun() -> start_desk(Nodes, [{<<"kb">>, 3}, {<<"x">>, 0}]) end),
        ok = erpc:call(N2, fun() -> start_desk(Nodes, [{<<"kb">>, 3}, {<<"x">>, 2}]) end),
        %% six orders at the first node: its three, then the peer's three
        Rs = [Buy(N1, <<"o", (integer_to_binary(I))/binary>>) || I <- lists:seq(1, 6)],
        ?assertEqual(6, length([x || {ok, _} <- Rs])),
        {error, sold_out} = Buy(N1, <<"o7">>),
        %% each sale kept where its stock was
        {3, 3} = {Sold(N1, <<"kb">>), Sold(N2, <<"kb">>)},
        {ok, {done, {ok, _}}} = erpc:call(N2, cse_sales, order, [<<"o6">>]),
        %% held at the peer, which then goes away before the confirm: kept, not lost
        {ok, #{node := N2}} = erpc:call(N1, cse_sales, reserve, [#{order => <<"h1">>, product => <<"x">>, qty => 1,
                                                                  buyer => <<"b">>}]),
        {P2, _} = lists:keyfind(N2, 2, Peers),
        peer:stop(P2),
        {error, {payment_outcome_unknown, _}} = erpc:call(N1, cse_sales, confirm, [<<"h1">>, #{tx => 1}]),
        [#{order := <<"h1">>, why := remote_unreachable}] = erpc:call(N1, cse_sales, unsettled, [])
    after
        [catch peer:stop(P) || {P, _} <- Peers]
    end.

%% on a peer: eSE and its desk, its slices, its peers
start_desk(Nodes, Slices) ->
    [net_kernel:connect_node(N) || N <- Nodes, N =/= node()],
    application:load(ese),
    [application:set_env(ese, K, V) || {K, V} <- [{entity, cse_sales_entity}, {safety_rules, cse_sales_rules},
                                                   {partitions, 4}, {metrics, false}]],
    ok = application:set_env(cse, sales_nodes, Nodes),
    {ok, Sup} = ese_sup:start_link(), unlink(Sup),
    {ok, Desk} = cse_sales:start_link(#{buyer_rate_per_s => 1000}), unlink(Desk),
    [{ok, _} = cse_sales:add_product(#{product => P, stock => S, price => 100, sellers => 2}) || {P, S} <- Slices],
    ok.
