%% cse_wallet.erl
%% A buyer's spending, guarded: what any entity (or any process) of an eSE node
%% may pay, and who signs it (cse_signer). eSE never holds a key.
%%
%% open(Buyer, Policy) gives a buyer its wallet. Policy:
%%   signer           {Module, Opts}, an cse_signer (required)
%%   max_per_payment  the most one payment may be, in the asset's smallest unit (required)
%%   max_per_period   the most all payments in a period may be (required)
%%   period_s         the period, in seconds (86400: a day, from midnight UTC)
%%   networks         CAIP-2 networks it pays on ([<<"eip155:84532">>]: Base Sepolia, a test network)
%%   assets           token addresses it pays with (any)
%%   pay_to           payees it pays (any)
%%   approve_above    above this amount a payment needs approve's ok (none)
%%   approve          fun(Buyer, Accepted, Resource) -> ok | {error, Why}: a person,
%%                    or eagent's approvals; without it, a payment above approve_above is refused
%%   channels         x402's batch-settlement, when a seller offers it (preferred then):
%%                    #{deposit (what a channel's deposit is at least), max_deposit (the most one
%%                    deposit may be), max_withdraw_delay_s (the longest a deposit may be locked,
%%                    86400)}; the signer must sign typed data (cse_signer_typed). The budget
%%                    counts each payment's price, as for exact; a deposit is the buyer's money
%%                    in escrow, bounded by max_deposit (cse_buyer_channels)
%%
%% A payment, pay/3: the rules (check/3, a pure function of the policy, the
%% requirement and what was spent this period), the approval when one is
%% needed, then its amount reserved from the period's budget (in this
%% process, one payment at a time: the budget holds whatever runs at once),
%% then signed. The caller then commits it (it was settled) or refunds it (it
%% was not): a hold neither committed nor refunded stays spent, as a payment
%% whose outcome is unknown must.
%%
%% Budget shares (app env wallet_scope = shares, with wallet_nodes, the nodes sharing
%% budgets): each node owns a share of each buyer's period's budget, at first an even
%% split, and spends within it alone; short of it, the paying process asks the peers
%% for their unused share, which they give up before answering. The budget is never
%% exceeded, even in a network partition (each side spends only the shares it holds);
%% a share given whose answer is lost is lost, never doubled. spent/1 sums each node's
%% own spending, as the nodes report it.
%%
%% One budget for a cluster (app env wallet_scope = cluster; default node: each
%% node's own): every node runs a wallet, and the one holding the global name
%% decides every reservation, commit and refund, so a buyer paying from several
%% nodes at once spends one budget. It copies each spending to the others'
%% wallets; when it is gone, another takes over from its copy: a reservation in
%% flight then is lost from its holds and stays spent (never refunded twice). A
%% new leader starts from every node's copy (the larger of each), and a wallet that
%% joins takes the leader's. In a network partition each side elects its own and
%% may spend up to the budget; healed, the larger side's spending is kept, the other's
%% not added to it.
%%
%% With a durable store (app env store_dir), what each buyer spent per period
%% is kept there (wallet-spent.dets): a node started again does not pay its
%% budget twice. The policies are the domain's to open again at start.
-module(cse_wallet).
-behaviour(gen_server).

-export([start_link/0, open/2, close/1, policy/1, check/3, choose/2, pay/3, commit/2, refund/1, outcome_unknown/1,
         spent/1, stats/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(POLICIES, cse_wallet_policies).    %% {Buyer, Policy}
-define(SPENT, cse_wallet_spent).          %% {{Buyer, Period}, Amount}: ets, and dets when durable
-define(KEPT, cse_wallet_kept).
-define(LEADER, cse_wallet_leader).
-define(SHARES, cse_wallet_shares).        %% {Key, Allowance, Spent}: this node's own share (shares)
-define(REPORTS, cse_wallet_reports).      %% {{Key, Node}, Spent}: the other nodes' spending, as they report it

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

open(Buyer, #{signer := {M, _}, max_per_payment := P, max_per_period := D} = Policy)
  when is_binary(Buyer), is_atom(M), is_integer(P), P > 0, is_integer(D), D > 0 ->
    ets:insert(?POLICIES, {Buyer, maps:merge(#{period_s => 86400, networks => [<<"eip155:84532">>],
                                               assets => any, pay_to => any, approve_above => undefined}, Policy)}),
    ok.

close(Buyer) -> ets:delete(?POLICIES, Buyer), ok.

policy(Buyer) ->
    case ets:lookup(?POLICIES, Buyer) of
        [{_, P}] -> {ok, P};
        [] -> {error, no_wallet}
    end.

%% The rules a payment is judged by: ok | {error, ReasonCodes}.
check(Pol, #{<<"scheme">> := S, <<"network">> := N, <<"asset">> := A, <<"payTo">> := To, <<"amount">> := Amt} = A0, Spent) ->
    case catch binary_to_integer(Amt) of
        X when is_integer(X), X > 0 ->
            case [R || {R, true} <- [{unsupported_scheme, not scheme_ok(S, A0, Pol)},
                                     {network_not_allowed, not allowed(N, maps:get(networks, Pol))},
                                     {asset_not_allowed, not allowed(A, maps:get(assets, Pol))},
                                     {payee_not_allowed, not allowed(To, maps:get(pay_to, Pol))},
                                     {over_per_payment, X > maps:get(max_per_payment, Pol)},
                                     {over_budget, Spent + X > maps:get(max_per_period, Pol)}]] of
                [] -> ok;
                Rs -> {error, Rs}
            end;
        _ -> {error, [malformed]}
    end;
check(_, _, _) ->
    {error, [malformed]}.

%% exact always; batch-settlement with a channels policy, a typed-data signer, a receiver
%% authorizer named and a withdraw delay the policy accepts
scheme_ok(<<"exact">>, _, _) -> true;
scheme_ok(<<"batch-settlement">>, #{<<"extra">> := #{<<"receiverAuthorizer">> := RA, <<"withdrawDelay">> := Wd}},
          #{channels := Ch, signer := {cse_signer_typed, _}}) when is_binary(RA), is_integer(Wd) ->
    Wd =< maps:get(max_withdraw_delay_s, Ch, 86400);
scheme_ok(_, _, _) -> false.

allowed(_, any) -> true;
allowed(V, L) -> lists:member(string:lowercase(V), [string:lowercase(X) || X <- L]).

%% The first of a seller's requirements (x402's accepts) the buyer may pay now.
choose(Buyer, Accepts) when is_list(Accepts) ->
    case policy(Buyer) of
        {ok, Pol} ->
            Spent = spent_now(Buyer, Pol),
            %% batch-settlement first when the policy has channels: no transfer per payment
            Ordered = case is_map_key(channels, Pol) of
                true -> [A || #{<<"scheme">> := <<"batch-settlement">>} = A <- Accepts]
                        ++ [A || A <- Accepts, maps:get(<<"scheme">>, A, none) =/= <<"batch-settlement">>];
                false -> Accepts
            end,
            case [{A, check(Pol, A, Spent)} || A <- Ordered] of
                [] -> {error, [nothing_to_pay]};
                Checked ->
                    case [A || {A, ok} <- Checked] of
                        [A | _] -> {ok, A};
                        [] -> {error, lists:usort(lists:append([Rs || {_, {error, Rs}} <- Checked]))}
                    end
            end;
        E -> E
    end;
choose(_, _) -> {error, [malformed]}.

%% A payment of Accepted for Resource: {ok, Payload, Hold} | {error, Why}.
pay(Buyer, Accepted, Resource) ->
    case policy(Buyer) of
        {ok, #{signer := Signer} = Pol} ->
            case approved(Buyer, Accepted, Resource, Pol) of
                ok ->
                    case reserve(Buyer, Accepted, Pol) of
                        {ok, Hold} ->
                            case sign(Buyer, Signer, Accepted, Resource, Pol) of
                                {ok, Payload, Channel} -> {ok, Payload, Hold#{channel => Channel}};
                                {ok, Payload} -> {ok, Payload, Hold};
                                {error, Why} -> refund(Hold), refused(Buyer, Accepted, [signer]), {error, {signer, Why}}
                            end;
                        {error, Rs} -> refused(Buyer, Accepted, Rs), {error, Rs}
                    end;
                {error, Why} -> refused(Buyer, Accepted, [not_approved]), {error, {not_approved, Why}}
            end;
        E -> E
    end.

%% a batch-settlement payment from the buyer's channel with that seller; any other, the signer's
sign(Buyer, Signer, #{<<"scheme">> := <<"batch-settlement">>} = Accepted, _Resource, #{channels := Ch}) ->
    cse_buyer_channels:payload(Buyer, Signer, Accepted, Ch);
sign(_Buyer, Signer, Accepted, Resource, _Pol) ->
    cse_signer:sign(Signer, Accepted, Resource).

%% shares: this node's share short, the peers' unused share asked for (by this caller,
%% never by a wallet of another: no two wallets wait on each other), then once more
reserve(Buyer, Accepted, Pol) ->
    case call({reserve, Buyer, Accepted, Pol}) of
        {short, Need, Key} ->
            gather(Key, Pol, Need, lists:sort(peers())),
            case call({reserve, Buyer, Accepted, Pol}) of
                {short, _, _} -> {error, [over_budget]};
                R -> R
            end;
        R -> R
    end.

gather(_Key, _Pol, Need, _) when Need =< 0 -> ok;
gather(_Key, _Pol, _Need, []) -> ok;
gather(Key, Pol, Need, [Peer | Rest]) ->
    %% the peer takes it off its share before it answers: an answer lost loses share,
    %% never makes more of it; a request it gets after its deadline (its caller gone,
    %% the peer slow or cut off) it does not give for
    Deadline = erlang:system_time(millisecond) + 1500,
    case catch gen_server:call({?MODULE, Peer}, {give, Key, Pol, Need, Deadline}, 2000) of
        G when is_integer(G), G > 0 ->
            ok = gen_server:call(?MODULE, {take_share, Key, Pol, G}),
            gather(Key, Pol, Need - G, Rest);
        _ -> gather(Key, Pol, Need, Rest)
    end.

peers() -> [N || N <- application:get_env(cse, wallet_nodes, []), N =/= node()].

approved(Buyer, #{<<"amount">> := Amt} = A, Resource, #{approve_above := Above} = Pol) ->
    case Above =/= undefined andalso binary_to_integer(Amt) > Above of
        false -> ok;
        true ->
            case maps:get(approve, Pol, undefined) of
                undefined -> {error, no_approver};
                F -> try F(Buyer, A, Resource) of
                         ok -> ok;
                         {error, _} = E -> E;
                         Other -> {error, Other}
                     catch C:E -> {error, {C, E}}
                     end
            end
    end.

refused(Buyer, Accepted, Rs) ->
    ese_events:emit(payment_refused, warning, [Buyer],
                    #{amount => maps:get(<<"amount">>, Accepted, null), pay_to => maps:get(<<"payTo">>, Accepted, null),
                      reason_codes => Rs}).

%% It was settled (Receipt: the seller's PAYMENT-RESPONSE, or A2A's receipt).
commit(Hold, Receipt) ->
    _ = is_map_key(channel, Hold) andalso cse_buyer_channels:settled(maps:get(channel, Hold), Receipt),
    call({commit, Hold, Receipt}).

%% Its outcome is not known (the hold stays, for a resend): a batch-settlement channel moves
%% past it, never reusing its voucher's ceiling.
outcome_unknown(Hold) ->
    _ = is_map_key(channel, Hold) andalso cse_buyer_channels:unknown(maps:get(channel, Hold)),
    ok.

%% It was not paid: its amount back in the period's budget.
refund(Hold) ->
    _ = is_map_key(channel, Hold) andalso cse_buyer_channels:not_paid(maps:get(channel, Hold)),
    call({refund, Hold}).

%% This period's spending: #{spent, budget, left, period_s}
spent(Buyer) ->
    case policy(Buyer) of
        {ok, #{max_per_period := B, period_s := P} = Pol} ->
            S = case scope() of
                node -> spent_now(Buyer, Pol);
                cluster -> call({spent, Buyer, Pol});         %% the leader's, not this node's copy
                shares -> shares_spent(Buyer, Pol)            %% every node's own, summed
            end,
            #{spent => S, budget => B, left => max(0, B - S), period_s => P};
        E -> E
    end.

stats() -> call(stats).

%% -- one budget for the cluster (wallet_scope cluster) -------------------------------------------

scope() -> application:get_env(cse, wallet_scope, node).

%% The process that decides: this node's wallet, or the cluster's leader (one of the
%% nodes' wallets, under a global name; another takes over when it is gone).
call(Msg) ->
    case scope() of
        S when S =:= node; S =:= shares -> gen_server:call(?MODULE, Msg, 30_000);
        cluster ->
            case global:whereis_name(?LEADER) of
                undefined -> ok = gen_server:call(?MODULE, lead), call_leader(Msg);
                _ -> call_leader(Msg)
            end
    end.

call_leader(Msg) ->
    case global:whereis_name(?LEADER) of
        undefined -> exit({no_wallet_leader, Msg});
        Pid -> gen_server:call(Pid, Msg, 30_000)
    end.

%% Lead when no one does: the global name, its conflicts (after a partition) notified
%% to both, never resolved by killing a wallet. A new leader starts from every node's
%% copy, the larger of each spending (never less than any side saw), and gives the
%% result to all; a wallet that is not the leader takes the leader's copy once.
%% Only once global has synced with every connected node: a node just connected is not in
%% global's view yet, so each side would register itself and lead (two budgets) until global
%% found the conflict.
lead() ->
    ok = global:sync(),
    case global:whereis_name(?LEADER) of
        undefined ->
            case global:register_name(?LEADER, self(), fun global:notify_all_name/3) of
                yes ->
                    merge_from(nodes()),
                    [gen_server:abcast(nodes(), ?MODULE, {replica, K, V}) || {K, V} <- ets:tab2list(?SPENT)],
                    ok;
                no -> ok
            end;
        _ -> ok
    end.

%% -- shares (wallet_scope shares) -----------------------------------------------------------

%% this node's share of a buyer's period: what it may spend, and what it spent. Its first
%% share is the budget split evenly over wallet_nodes (the remainder to the first ones, in
%% their sorted order); a node not among them starts with none.
share(Key, #{max_per_period := Budget}) ->
    case ets:lookup(?SHARES, Key) of
        [{_, Allow, Spent}] -> {Allow, Spent};
        [] ->
            Nodes = lists:usort(application:get_env(cse, wallet_nodes, [node()])),
            N = length(Nodes),
            Allow = case lists:keyfind(node(), 2, lists:enumerate(Nodes)) of
                false -> 0;
                {I, _} -> Budget div N + case I =< Budget rem N of true -> 1; false -> 0 end
            end,
            ok = put_share(Key, Allow, 0),
            {Allow, 0}
    end.

%% kept (on disk with a durable store), and this node's spending told to the others
put_share(Key, Allow, Spent) ->
    true = ets:insert(?SHARES, {Key, Allow, Spent}),
    case application:get_env(ese, store_dir) of
        {ok, _} -> ok = dets:insert(?KEPT, {{share, Key}, {Allow, Spent}}), dets:sync(?KEPT);
        undefined -> ok
    end,
    gen_server:abcast(peers(), ?MODULE, {spent_report, Key, node(), Spent}),
    ok.

%% a buyer's period's spending, every node's own summed (each counts only its own: none
%% is lost or counted twice when a partition heals)
shares_spent(Buyer, #{period_s := P}) ->
    Key = {Buyer, period(P)},
    Mine = case ets:lookup(?SHARES, Key) of [{_, _, Sp}] -> Sp; [] -> 0 end,
    Mine + lists:sum([Sp || [Sp] <- ets:match(?REPORTS, {{Key, '_'}, '$1'})]).

%% the larger of this node's and Nodes' spending, for each buyer and period
merge_from([]) -> ok;
merge_from(Nodes) ->
    {Copies, _Bad} = rpc:multicall(Nodes, ets, tab2list, [?SPENT], 5000),
    [case ets:lookup(?SPENT, K) of
         [{_, Mine}] when Mine >= V -> ok;
         _ -> keep_spent(K, V)
     end || Copy <- Copies, is_list(Copy), {K, V} <- Copy],
    ok.

spent_now(Buyer, #{period_s := P}) ->
    case ets:lookup(?SPENT, {Buyer, period(P)}) of
        [{_, S}] -> S;
        [] -> 0
    end.

period(P) -> erlang:system_time(second) div P.

forget_hold(#{id := Id} = H, Hs) ->
    case maps:find(Id, Hs) of
        {ok, H} -> maps:remove(Id, Hs);
        _ -> Hs
    end.

%% -- gen_server: every reservation, commit and refund in order -------------------------------

init([]) ->
    _ = ets:new(?POLICIES, [named_table, public, set, {read_concurrency, true}]),
    _ = ets:new(?SPENT, [named_table, protected, set, {read_concurrency, true}]),
    _ = ets:new(?SHARES, [named_table, protected, set, {read_concurrency, true}]),
    _ = ets:new(?REPORTS, [named_table, protected, set, {read_concurrency, true}]),
    ok = cse_buyer_channels:init(),
    case application:get_env(ese, store_dir) of
        {ok, Dir} ->
            File = filename:join(Dir, "wallet-spent.dets"),
            ok = filelib:ensure_dir(File),
            {ok, _} = dets:open_file(?KEPT, [{file, File}, {type, set}, {repair, true}]),
            Kept = dets:match_object(?KEPT, '_'),
            true = ets:insert(?SPENT, [KV || {K, _} = KV <- Kept, not is_tuple(K) orelse element(1, K) =/= share]),
            true = ets:insert(?SHARES, [{K, A, Sp} || {{share, K}, {A, Sp}} <- Kept]);
        undefined -> ok
    end,
    _ = scope() =:= cluster andalso (self() ! lead),
    {ok, #{holds => #{}, paid => 0, refunded => 0, refused => 0, scope => scope()}}.

%% shares: reserved within this node's share, or short of it by Need
handle_call({reserve, Buyer, #{<<"amount">> := Amt} = A, #{period_s := P} = Pol}, _From,
            #{holds := Hs, scope := shares} = S) ->
    case check(Pol, A, 0) of
        ok ->
            X = binary_to_integer(Amt),
            Key = {Buyer, period(P)},
            {Allow, Spent} = share(Key, Pol),
            case Spent + X =< Allow of
                true ->
                    ok = put_share(Key, Allow, Spent + X),
                    Hold = #{id => {node(), erlang:unique_integer([positive])}, buyer => Buyer, key => Key, amount => X},
                    {reply, {ok, Hold}, S#{holds := Hs#{maps:get(id, Hold) => Hold}}};
                false ->
                    {reply, {short, Spent + X - Allow, Key}, S}
            end;
        {error, Rs} ->
            {reply, {error, Rs}, S#{refused := maps:get(refused, S) + 1}}
    end;
handle_call({give, Key, Pol, Need, Deadline}, _From, S) ->
    case erlang:system_time(millisecond) > Deadline of
        true -> {reply, 0, S};                       %% its caller has given up
        false ->
            {Allow, Spent} = share(Key, Pol),
            G = max(0, min(Need, Allow - Spent)),
            ok = put_share(Key, Allow - G, Spent),
            {reply, G, S}
    end;
handle_call({take_share, Key, Pol, G}, _From, S) ->
    {Allow, Spent} = share(Key, Pol),
    ok = put_share(Key, Allow + G, Spent),
    {reply, ok, S};
%% the caller's policy comes with the reservation: the cluster's leader need not have it
handle_call({reserve, Buyer, #{<<"amount">> := Amt} = A, #{period_s := P} = Pol}, _From, #{holds := Hs} = S) ->
    %% judged again here, where no other payment of this buyer runs at once
    case check(Pol, A, spent_now(Buyer, Pol)) of
        ok ->
            X = binary_to_integer(Amt),
            Key = {Buyer, period(P)},
            ok = put_spent(Key, spent_now(Buyer, Pol) + X),
            Hold = #{id => {node(), erlang:unique_integer([positive])}, buyer => Buyer, key => Key, amount => X},
            {reply, {ok, Hold}, S#{holds := Hs#{maps:get(id, Hold) => Hold}}};
        {error, Rs} ->
            {reply, {error, Rs}, S#{refused := maps:get(refused, S) + 1}}
    end;
handle_call({spent, Buyer, Pol}, _From, S) ->
    {reply, spent_now(Buyer, Pol), S};
handle_call(lead, _From, S) ->
    {reply, lead(), S};
handle_call({commit, #{buyer := B, amount := X} = H, Receipt}, _From, #{holds := Hs} = S) ->
    ese_events:emit(payment_settled, info, [B], #{amount => X, transaction => tx(Receipt)}),
    {reply, ok, S#{holds := forget_hold(H, Hs), paid := maps:get(paid, S) + 1}};
handle_call({refund, #{id := Id, key := Key, amount := X} = H}, _From, #{holds := Hs, scope := shares} = S) ->
    case maps:find(Id, Hs) of
        {ok, H} ->
            [{_, Allow, Spent}] = ets:lookup(?SHARES, Key),
            ok = put_share(Key, Allow, max(0, Spent - X)),
            {reply, ok, S#{holds := maps:remove(Id, Hs), refunded := maps:get(refunded, S) + 1}};
        _ -> {reply, ok, S}
    end;
handle_call({refund, #{id := Id, key := Key, amount := X} = H}, _From, #{holds := Hs} = S) ->
    case maps:find(Id, Hs) of
        %% this very hold: its buyer, period and amount (a hold of an earlier leader is not
        %% this leader's to refund: it stays spent)
        {ok, H} ->
            Was = case ets:lookup(?SPENT, Key) of [{_, V}] -> V; [] -> 0 end,
            ok = put_spent(Key, max(0, Was - X)),
            {reply, ok, S#{holds := maps:remove(Id, Hs), refunded := maps:get(refunded, S) + 1}};
        _ ->
            {reply, ok, S}           %% refunded or committed already: once only
    end;
handle_call(stats, _From, #{holds := Hs} = S) ->
    {reply, (maps:with([paid, refunded, refused], S))#{pending => map_size(Hs)}, S}.

%% the leader's spending, copied here: this node takes over from it
handle_cast({spent_report, Key, Node, Spent}, S) ->
    true = ets:insert(?REPORTS, {{Key, Node}, Spent}),
    {noreply, S};
handle_cast({replica, Key, V}, S) ->
    ok = keep_spent(Key, V),
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

%% in a cluster, every second: lead if no one does
handle_info(lead, S) ->
    ok = lead(),
    %% once, when there is a leader and it is not this wallet: its copy
    S1 = case {maps:get(synced, S, false), global:whereis_name(?LEADER)} of
        {false, Pid} when is_pid(Pid), node(Pid) =/= node() -> merge_from([node(Pid)]), S#{synced => true};
        {false, Pid} when is_pid(Pid) -> S#{synced => true};
        _ -> S
    end,
    erlang:send_after(1000, self(), lead),
    {noreply, S1};
handle_info({global_name_conflict, ?LEADER, _Other}, S) ->
    %% after a partition: unregistered on both sides; the next tick elects one, which merges
    %% both sides' copies (the larger of each)
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

%% the leader's (or the node's) spending: kept, and in a cluster copied to every node's wallet
put_spent(Key, V) ->
    ok = keep_spent(Key, V),
    _ = scope() =:= cluster andalso gen_server:abcast(nodes(), ?MODULE, {replica, Key, V}),
    ok.

keep_spent(Key, V) ->
    true = ets:insert(?SPENT, {Key, V}),
    case application:get_env(ese, store_dir) of
        {ok, _} -> ok = dets:insert(?KEPT, {Key, V}), dets:sync(?KEPT);
        undefined -> ok
    end.

tx(#{<<"transaction">> := T}) -> T;
tx(_) -> null.
