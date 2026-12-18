%% cse_wallet_cluster_test.erl
%% One budget for a cluster (cse_wallet, wallet_scope cluster): two nodes paying
%% at once spend one budget; the leader's node gone, the other takes over from
%% its copy. Skipped where Erlang distribution cannot start.
-module(cse_wallet_cluster_test).
-include_lib("eunit/include/eunit.hrl").

-export([distributed/0]).

cluster_test_() ->
    {timeout, 60,
     fun() ->
         case distributed() of
             false -> ok;
             true -> one_budget()
         end
     end}.

%% Budget shares (wallet_scope shares): each node its share, more asked of the peers; the
%% budget never exceeded, a peer that does not answer (as in a partition) or not.
shares_test_() ->
    {timeout, 90,
     fun() ->
         case distributed() of
             false -> ok;
             true -> shares()
         end
     end}.

shares() ->
    Path = lists:append([["-pa", filename:dirname(code:which(M))] || M <- [cse_wallet, cse_test_signer, ese_events]]),
    Peers = [begin {ok, P, N} = peer:start_link(#{name => peer:random_name(), args => Path}), {P, N} end
             || _ <- [1, 2]],
    [N1, N2] = Nodes = [N || {_, N} <- Peers],
    Pay = fun(N, B) -> erpc:call(N, cse_wallet, pay, [B, req(10), #{}]) end,
    Ok = fun(Rs) -> length([x || {ok, _, _} <- Rs]) end,
    try
        [ok = erpc:call(N, fun() -> start_shares(Nodes, [<<"w">>, <<"w2">>, <<"w3">>]) end) || N <- Nodes],
        %% one node pays: its share (50), then the peer's given to it (50), then no more
        R1 = [Pay(N1, <<"w">>) || _ <- lists:seq(1, 12)],
        10 = Ok(R1),
        [{error, [over_budget]}, {error, [over_budget]}] = lists:nthtail(10, R1),
        wait(fun() -> spent(N2, <<"w">>) =:= 100 end, 100),
        100 = spent(N1, <<"w">>),
        %% a peer that does not answer (its wallet suspended, as in a partition): only the own
        %% share; then the other, back, only what is left: never more than the budget together
        W2 = erpc:call(N2, erlang, whereis, [cse_wallet]),
        ok = erpc:call(N2, sys, suspend, [W2]),
        R2 = [Pay(N1, <<"w2">>) || _ <- lists:seq(1, 6)],
        5 = Ok(R2),
        ok = erpc:call(N2, sys, resume, [W2]),
        R3 = [Pay(N2, <<"w2">>) || _ <- lists:seq(1, 7)],
        5 = Ok(R3),
        wait(fun() -> spent(N1, <<"w2">>) =:= 100 end, 100),
        %% at once from both nodes: never more than the budget; asked again, exactly all of it
        Me = self(),
        [spawn(fun() -> Me ! {paid, Pay(N, <<"w3">>)} end) || N <- Nodes, _ <- lists:seq(1, 10)],
        R4 = [receive {paid, R} -> R after 30_000 -> error(timeout) end || _ <- lists:seq(1, 20)],
        Done = Ok(R4),
        true = Done =< 10,
        R5 = [Pay(N1, <<"w3">>) || _ <- lists:seq(1, 10 - Done + 1)],
        10 = Done + Ok(R5),
        wait(fun() -> spent(N2, <<"w3">>) =:= 100 end, 100)
    after
        [catch peer:stop(P) || {P, _} <- Peers]
    end.

start_shares(Nodes, Buyers) ->
    [net_kernel:connect_node(N) || N <- Nodes, N =/= node()],
    application:load(ese),
    application:set_env(cse, wallet_scope, shares),
    application:set_env(cse, wallet_nodes, Nodes),
    {ok, W} = cse_wallet:start_link(),
    unlink(W),
    [ok = cse_wallet:open(B, #{signer => {cse_test_signer, #{address => <<"0xB0b">>}},
                               max_per_payment => 50, max_per_period => 100}) || B <- Buyers],
    ok.

spent(N, B) -> maps:get(spent, erpc:call(N, cse_wallet, spent, [B])).

distributed() ->
    case node() of
        nonode@nohost ->
            case net_kernel:start(list_to_atom("cse_wallet_test_" ++ os:getpid()), #{name_domain => shortnames}) of
                {ok, _} -> true;
                _ -> false
            end;
        _ -> true
    end.

one_budget() ->
    Path = lists:append([["-pa", filename:dirname(code:which(M))] || M <- [cse_wallet, cse_test_signer, ese_events]]),
    Peers = [begin {ok, P, N} = peer:start_link(#{name => peer:random_name(), args => Path}), {P, N} end
             || _ <- [1, 2]],
    [N1, N2] = Nodes = [N || {_, N} <- Peers],
    try
        [ok = erpc:call(N, fun() -> start_wallet(Nodes) end) || N <- Nodes],
        %% one leader, whichever
        wait(fun() -> is_pid(global:whereis_name(cse_wallet_leader)) end, 100),
        %% 10 payments of 10 from each node at once, against one budget of 100
        Me = self(),
        [spawn(fun() -> Me ! {paid, erpc:call(N, cse_wallet, pay, [<<"w">>, req(10), #{}])} end)
         || N <- Nodes, _ <- lists:seq(1, 10)],
        Rs = [receive {paid, R} -> R after 20_000 -> error(timeout) end || _ <- lists:seq(1, 20)],
        ?assertEqual(10, length([x || {ok, _, _} <- Rs])),
        ?assertEqual(10, length([x || {error, [over_budget]} <- Rs])),
        #{spent := 100} = erpc:call(N1, cse_wallet, spent, [<<"w">>]),
        #{spent := 100} = erpc:call(N2, cse_wallet, spent, [<<"w">>]),
        %% a node that joins after the spending takes the leader's copy
        {ok, P3, N3} = peer:start_link(#{name => peer:random_name(), args => Path}),
        ok = erpc:call(N3, fun() -> start_wallet(Nodes ++ [N3]) end),
        wait(fun() -> copy(N3) =:= 100 end, 200),
        %% the leader's node stops: one of the others leads (either may win), from its copy
        Leader = node(global:whereis_name(cse_wallet_leader)),
        [Other] = Nodes -- [Leader],
        {LeaderPeer, _} = lists:keyfind(Leader, 2, Peers),
        peer:stop(LeaderPeer),
        wait(fun() -> leader_in([Other, N3]) end, 300),
        #{spent := 100} = erpc:call(Other, cse_wallet, spent, [<<"w">>]),
        {error, [over_budget]} = erpc:call(Other, cse_wallet, pay, [<<"w">>, req(10), #{}]),
        %% and the first two gone, the late one leads, from the copy it took
        {OtherPeer, _} = lists:keyfind(Other, 2, Peers),
        peer:stop(OtherPeer),
        wait(fun() -> leader_in([N3]) end, 300),
        {error, [over_budget]} = erpc:call(N3, cse_wallet, pay, [<<"w">>, req(10), #{}]),
        peer:stop(P3)
    after
        [catch peer:stop(P) || {P, _} <- Peers]
    end.

leader_in(Ns) ->
    case global:whereis_name(cse_wallet_leader) of
        Pid when is_pid(Pid) -> lists:member(node(Pid), Ns);
        _ -> false
    end.

%% a node's own copy of w's spending
copy(N) -> lists:sum([V || {{<<"w">>, _}, V} <- erpc:call(N, ets, tab2list, [cse_wallet_spent])]).

%% on a peer: a wallet in cluster scope, its buyer's policy, the other node connected
start_wallet(Nodes) ->
    [net_kernel:connect_node(N) || N <- Nodes, N =/= node()],
    application:load(ese),
    application:set_env(cse, wallet_scope, cluster),
    {ok, W} = cse_wallet:start_link(),
    unlink(W),
    cse_wallet:open(<<"w">>, #{signer => {cse_test_signer, #{address => <<"0xB0b">>}},
                               max_per_payment => 50, max_per_period => 100}).

req(Amount) ->
    #{<<"scheme">> => <<"exact">>, <<"network">> => <<"eip155:84532">>,
      <<"asset">> => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>,
      <<"payTo">> => <<"0x00000000000000000000000000000000000000aa">>,
      <<"amount">> => integer_to_binary(Amount), <<"maxTimeoutSeconds">> => 120, <<"extra">> => #{}}.

wait(_, 0) -> error(timeout);
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(20), wait(F, N - 1) end.
