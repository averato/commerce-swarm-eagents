%% cse_test_peer_node.erl (test support: a second commerce node for tools/test-console's
%% NODES=2): on the peer, a process that keeps the stand-ins' tables and starts eSE, the
%% sales desk and the channels, with the same x402 settings as the first node, sells its
%% slices of the shared products, and sells with the nodes named (sales_nodes).
-module(cse_test_peer_node).
-export([start/1]).

%% Opts: #{x402 => the x402 settings, nodes => sales_nodes, products => [add_product/1 specs]}
start(#{x402 := X402, nodes := Nodes, products := Products}) ->
    Me = self(),
    Pid = spawn(fun() ->
        _ = ets:new(cse_test_x402, [named_table, public]),
        application:load(ese),
        [application:set_env(ese, K, V) || {K, V} <- [{entity, cse_sales_entity}, {safety_rules, cse_sales_rules},
                                                       {metrics, false}]],
        ok = application:set_env(cse, x402, X402),
        ok = application:set_env(cse, sales_nodes, Nodes),
        {ok, Sup} = ese_sup:start_link(),
        {ok, Desk} = cse_sales:start_link(#{buyer_rate_per_s => 1000}),
        {ok, Ch} = cse_channels:start_link(),
        [{ok, _} = cse_sales:add_product(P) || P <- Products],
        Me ! {self(), ready},
        receive stop -> [exit(P, shutdown) || P <- [Ch, Desk, Sup]] end
    end),
    receive {Pid, ready} -> {ok, Pid} after 60_000 -> {error, timeout} end.
