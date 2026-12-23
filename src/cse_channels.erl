%% cse_channels.erl
%% x402's batch-settlement (EVM), the seller's side: a buyer deposits once into the
%% x402BatchSettlement escrow, then pays each order with a voucher, a cumulative ceiling it
%% signs, and the desk sells on it with no transfer. The desk keeps each channel's ledger
%% here and claims the vouchers in batches, then sweeps what was claimed to its payTo.
%%
%%   check(Payload, Req)  before an order is held: the voucher is the next one (its
%%                        maxClaimableAmount = what this channel was charged + this order's
%%                        price), and the facilitator verifies it (/verify, every voucher)
%%   charge(Payload, Req) the order paid: a deposit is settled by the facilitator (it moves
%%                        the deposit into escrow), a voucher charged here only
%%
%% Each channel's orders go one at a time (lock/1): its vouchers are cumulative. A channel
%% whose ledger is lost starts again from the facilitator's totalClaimed, never from a
%% buyer's voucher. With a durable store (eSE's app env store_dir) the ledger is kept in
%% channels.dets, synced at every change: a voucher not claimed is the only proof of what
%% the buyer owes.
%%
%% Claims (this process, every batch_tick_ms): a channel's vouchers are claimed when its
%% unclaimed charge reaches claim_above, when claim_every_s has passed since its last claim,
%% and at once when its buyer has asked to withdraw (withdrawRequestedAt, as the facilitator
%% last reported it). One claim carries every due channel (at most 100), then a settle
%% sweeps the claimed amount to payTo. The receiver authorizer signs claims: the facilitator,
%% when the 402 names its address (batch_receiver_authorizer), or this seller through a
%% typed-data signer (batch_authorizer_signer: cse_signer_typed's options), which signs
%% each claim batch (EIP-712 ClaimBatch); the key stays in the signer.
%%
%% Refunds (refund/3, through the desk's refund_with: cse_x402:refund/1): an order paid on
%% a channel and not delivered is paid back from the channel's escrow, with x402's refund
%% action: what the channel was charged claimed first, then the amount refunded from what
%% is left of the deposit, authorized as claims are (the facilitator, or this seller's
%% signer signing EIP-712 Refund). When what is left does not cover it, the refund is paid
%% as any x402 refund (short: the seller's refund_signer). A refund whose answer was lost
%% is not sent again blind: its nonce settles once, so it is left to a person.
%%
%% A quiet buyer's withdrawal (with chain_rpc, x402's setting): every batch_watch_s the
%% channels that owe unclaimed vouchers are read on the chain (pendingWithdrawals, at most
%% batch_watch_max a round, those read longest ago first); a withdrawal pending makes the
%% channel's claim urgent, as a withdraw request the facilitator reports does (event
%% batch_withdraw_requested). Without it, a withdrawal is seen only in the buyer's next order.
%%
%% Several nodes (cse_sales' sales_nodes): a channel's orders are decided on one node, its
%% owner (owner/1: the channel id hashed over the nodes), which keeps its ledger and claims
%% it; the others forward its orders there (cse_x402).
%%
%% Settings (app env cse, x402): batch_receiver_authorizer, batch_authorizer_signer,
%% batch_withdraw_delay_s (3600), batch_min_deposit (atomic units, "1000000"), claim_every_s
%% (300), claim_above (atomic units, 1000000), batch_tick_ms (5000), batch_contract.
-module(cse_channels).
-behaviour(gen_server).

-export([start_link/0, check/2, charge/2, reconcile_deposit/2, lock/1, unlock/1, with_lock/2, channel/1, channels/0,
         channel_state/1, voucher_state/1, receiver_authorizer/0, claim_now/0, refund/3, owner/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(CH, cse_channels).             %% {ChannelId, Channel}
-define(LOCKS, cse_channels_locks).    %% {ChannelId}: an order of that channel in flight
-define(KEPT, cse_channels_kept).      %% dets, with a durable store
-define(CONTRACT, <<"0x4020074e9dF2ce1deE5A9C1b5c3f541D02a10003">>).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% one order at a time per channel: true when taken
lock(Id) -> ets:insert_new(?LOCKS, {lower(Id)}).
unlock(Id) -> ets:delete(?LOCKS, lower(Id)), ok.

%% Fun run holding the channel's lock (another's order, or a claim, waited out)
with_lock(Id, Fun) -> with_lock(Id, Fun, 2000).

with_lock(_Id, _Fun, 0) -> error(channel_lock_timeout);
with_lock(Id, Fun, N) ->
    case lock(Id) of
        true -> try Fun() after unlock(Id) end;
        false -> timer:sleep(5), with_lock(Id, Fun, N - 1)
    end.

channel(Id) ->
    case ets:lookup(?CH, lower(Id)) of
        [{_, C}] -> {ok, C};
        [] -> none
    end.

channels() -> [C || {_, C} <- ets:tab2list(?CH)].

%% the receiver authorizer the 402 names: the facilitator's, or this seller's signer's
receiver_authorizer() ->
    case {cfg(batch_receiver_authorizer), cfg(batch_authorizer_signer)} of
        {A, _} when is_binary(A) -> A;
        {_, #{address := A}} -> A;
        _ -> undefined
    end.

%% -- an order ---------------------------------------------------------------------------

%% ok | {error, Why}: Why {cumulative_mismatch, ChannelId} (the 402 then carries the
%% channel's state, for the buyer to resync), deposit_below_min, or the facilitator's reason
check(#{<<"payload">> := #{<<"type">> := T, <<"voucher">> := #{<<"channelId">> := Cid0,
                                                            <<"maxClaimableAmount">> := MaxB}} = P} = Payload,
      #{<<"amount">> := AmtB} = Req) ->
    Cid = lower(Cid0),
    Max = int(MaxB),
    Amt = int(AmtB),
    Min = int(cfg(batch_min_deposit)),
    case {channel(Cid), T} of
        {{ok, #{charged := C}}, _} when Max =/= C + Amt -> {error, {cumulative_mismatch, Cid}};
        {_, <<"deposit">>} when Min > 0 ->
            case int(maps:get(<<"amount">>, maps:get(<<"deposit">>, P, #{}), <<"0">>)) >= Min of
                true -> verify(Cid, Max, Amt, Payload, Req);
                false -> {error, deposit_below_min}
            end;
        _ -> verify(Cid, Max, Amt, Payload, Req)
    end;
check(_, _) ->
    {error, invalid_payload}.

verify(Cid, Max, Amt, #{<<"payload">> := #{<<"channelConfig">> := Cfg}} = Payload, Req) ->
    case cse_x402:facilitator_call(verify, Payload, Req) of
        #{<<"isValid">> := true} = R ->
            X = maps:get(<<"extra">>, R, #{}),
            case lower(maps:get(<<"channelId">>, X, Cid)) of
                Cid ->
                    New = case channel(Cid) of
                        {ok, C} -> C;
                        %% no ledger here: what the chain says was claimed is what was charged
                        none -> #{id => Cid, config => Cfg, payer => lower(maps:get(<<"payer">>, Cfg, <<>>)),
                                  charged => int(maps:get(<<"totalClaimed">>, X, <<"0">>)), signed_max => 0,
                                  signature => null, claimed => int(maps:get(<<"totalClaimed">>, X, <<"0">>)),
                                  last_claim_ms => now_ms()}
                    end,
                    ok = keep(onchain(New, X)),
                    #{charged := Base} = New,
                    case Max =:= Base + Amt of
                        true -> ok;
                        false -> {error, {cumulative_mismatch, Cid}}
                    end;
                _ -> {error, channel_id_mismatch}
            end;
        #{<<"invalidReason">> := Why} -> {error, Why};
        _ -> {error, facilitator_unavailable}
    end.

%% -> {ok, Receipt} | {error, Why} | {unknown, Why, MFA}
charge(#{<<"payload">> := #{<<"type">> := <<"deposit">>}} = Payload, Req) ->
    case cse_x402:facilitator_call(settle, Payload, Req) of
        #{<<"success">> := true} = R -> {ok, charged(Payload, Req, R)};
        #{<<"success">> := false} = R -> {error, maps:get(<<"errorReason">>, R, <<"deposit_failed">>)};
        %% no answer: the deposit may have gone through; asked again (it settles once)
        _ -> {unknown, facilitator_unavailable, {?MODULE, reconcile_deposit, [Payload, Req]}}
    end;
charge(Payload, Req) ->
    {ok, charged(Payload, Req, #{})}.

%% an unanswered deposit, settled again: {paid, Receipt} | unknown
reconcile_deposit(#{<<"payload">> := #{<<"voucher">> := #{<<"channelId">> := Cid}}} = Payload, Req) ->
    case cse_x402:facilitator_call(settle, Payload, Req) of
        #{<<"success">> := true} = R -> {paid, with_lock(Cid, fun() -> charged(Payload, Req, R) end)};
        _ -> unknown
    end.

%% the order's price charged to its channel, the voucher kept: the receipt (PAYMENT-RESPONSE)
charged(#{<<"payload">> := #{<<"voucher">> := #{<<"channelId">> := Cid0, <<"maxClaimableAmount">> := MaxB} = V,
                             <<"channelConfig">> := Cfg} = P},
        #{<<"amount">> := AmtB, <<"network">> := Net, <<"asset">> := Asset}, R) ->
    Cid = lower(Cid0),
    C0 = case channel(Cid) of
        {ok, C} -> C;
        none -> #{id => Cid, config => Cfg, payer => lower(maps:get(<<"payer">>, Cfg, <<>>)), charged => 0,
                  signed_max => 0, signature => null, claimed => 0, last_claim_ms => now_ms()}
    end,
    St = maps:get(<<"channelState">>, maps:get(<<"extra">>, R, #{}), #{}),
    Dep = case P of
        #{<<"type">> := <<"deposit">>, <<"deposit">> := #{<<"amount">> := D}} -> int(D);
        _ -> 0
    end,
    C1 = case St of
        #{<<"balance">> := _} -> onchain(C0, St);
        _ -> C0#{balance => maps:get(balance, C0, 0) + Dep}
    end,
    C2 = C1#{charged := maps:get(charged, C1) + int(AmtB), signed_max := int(MaxB),
             signature := maps:get(<<"signature">>, V)},
    ok = keep(C2),
    #{<<"success">> => true, <<"transaction">> => maps:get(<<"transaction">>, R, <<>>), <<"network">> => Net,
      <<"payer">> => maps:get(payer, C2),
      <<"amount">> => case Dep of 0 -> <<>>; _ -> integer_to_binary(Dep) end,
      <<"asset">> => Asset,
      <<"extra">> => #{<<"chargedAmount">> => AmtB, <<"channelState">> => channel_state(C2)}}.

%% the facilitator's view of the channel, kept with it
onchain(C, X) ->
    C#{balance => int(maps:get(<<"balance">>, X, integer_to_binary(maps:get(balance, C, 0)))),
       total_claimed => int(maps:get(<<"totalClaimed">>, X, integer_to_binary(maps:get(total_claimed, C, 0)))),
       withdraw_requested_at => int(maps:get(<<"withdrawRequestedAt">>, X, maps:get(withdraw_requested_at, C, 0))),
       refund_nonce => int(maps:get(<<"refundNonce">>, X, maps:get(refund_nonce, C, 0)))}.

%% x402's channelState and voucherState, for a receipt or a corrective 402
channel_state(#{id := Cid} = C) ->
    #{<<"channelId">> => Cid, <<"balance">> => integer_to_binary(maps:get(balance, C, 0)),
      <<"totalClaimed">> => integer_to_binary(maps:get(total_claimed, C, 0)),
      <<"withdrawRequestedAt">> => maps:get(withdraw_requested_at, C, 0),
      <<"refundNonce">> => integer_to_binary(maps:get(refund_nonce, C, 0)),
      <<"chargedCumulativeAmount">> => integer_to_binary(maps:get(charged, C))};
channel_state(Cid) when is_binary(Cid) ->
    case channel(Cid) of
        {ok, C} -> channel_state(C);
        none -> #{}
    end.

voucher_state(#{signed_max := M, signature := S}) when is_binary(S) ->
    #{<<"signedMaxClaimable">> => integer_to_binary(M), <<"signature">> => S};
voucher_state(Cid) when is_binary(Cid) ->
    case channel(Cid) of
        {ok, C} -> voucher_state(C);
        none -> #{}
    end;
voucher_state(_) -> #{}.

%% -- refunds -----------------------------------------------------------------------------

%% Amount (atomic units) paid back from channel Cid's escrow. State: refund_with's, from a
%% try before. -> {ok, Receipt} | {retry, Why, State} | {failed, Why} | short
refund(Cid0, Amount, State) when is_integer(Amount), Amount > 0 ->
    Cid = lower(Cid0),
    case channel(Cid) of
        none -> short;
        {ok, _} -> with_lock(Cid, fun() -> {ok, C} = channel(Cid), refund_locked(C, Amount, State) end)
    end.

refund_locked(#{id := Cid} = C, Amount, #{lost_nonce := N}) ->
    case maps:get(refund_nonce, C, 0) of
        M when M > N ->
            %% the nonce moved past the unanswered try (the facilitator's later answers say so),
            %% and no other refund ran on this channel meanwhile: that try paid
            ok = keep(maps:remove(refund_unknown, C)),
            {ok, #{<<"transaction">> => <<>>, <<"network">> => cse_x402:cfg(network),
                   <<"amount">> => integer_to_binary(Amount), <<"to">> => maps:get(payer, C), <<"channelId">> => Cid,
                   <<"inferred">> => <<"refund nonce moved past the unanswered try">>}};
        _ ->
            %% it may have paid, and sending it again would be refused if it did: a person decides
            {failed, {refund_outcome_unknown, Cid, N}}
    end;
refund_locked(#{id := Cid, refund_unknown := N} = C, _Amount, _State) ->
    case maps:get(refund_nonce, C, 0) > N of
        true -> refund_locked(maps:remove(refund_unknown, C), _Amount, _State);
        %% another refund's outcome is not known on this channel: none sent until it is
        false -> {failed, {channel_refund_unknown, Cid, N}}
    end;
refund_locked(#{balance := B, charged := Ch}, Amount, _State) when B - Ch < Amount ->
    short;                                       %% what is left of the deposit does not cover it
refund_locked(#{id := Cid, config := Cfg, signed_max := M, signature := Sig, charged := Ch} = C, Amount, State) ->
    Nonce = maps:get(refund_nonce, C, 0),
    Claims = [#{<<"voucher">> => #{<<"channel">> => Cfg, <<"maxClaimableAmount">> => integer_to_binary(M)},
                <<"signature">> => Sig, <<"totalClaimed">> => integer_to_binary(Ch)}
              || Ch > maps:get(total_claimed, C, 0)],
    Body0 = #{<<"type">> => <<"refund">>, <<"channelConfig">> => Cfg,
              <<"voucher">> => #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(M),
                                 <<"signature">> => Sig},
              <<"amount">> => integer_to_binary(Amount), <<"refundNonce">> => integer_to_binary(Nonce),
              <<"claims">> => Claims},
    case refund_auth(C, Amount, Nonce, Claims) of
        {ok, Auth} ->
            case cse_x402:facilitator_call(settle, envelope(maps:merge(Body0, Auth)), requirements()) of
                #{<<"success">> := true} = R ->
                    St = maps:get(<<"channelState">>, maps:get(<<"extra">>, R, #{}), #{}),
                    C1 = C#{balance := maps:get(balance, C) - Amount, claimed := max(Ch, maps:get(claimed, C)),
                            total_claimed => Ch, refund_nonce => Nonce + 1},
                    ok = keep(case St of #{<<"balance">> := _} -> onchain(C1, St); _ -> C1 end),
                    ese_events:emit(batch_refunded, info, [], #{channel => Cid, amount => Amount,
                                                                transaction => maps:get(<<"transaction">>, R, <<>>)}),
                    {ok, #{<<"transaction">> => maps:get(<<"transaction">>, R, <<>>),
                           <<"network">> => cse_x402:cfg(network), <<"amount">> => integer_to_binary(Amount),
                           <<"to">> => maps:get(payer, C), <<"channelId">> => Cid}};
                #{<<"success">> := false} = R ->
                    {retry, maps:get(<<"errorReason">>, R, refund_refused), State};
                _ ->
                    ok = keep(C#{refund_unknown => Nonce}),
                    {retry, facilitator_unavailable, #{lost_nonce => Nonce}}
            end;
        {error, Why} -> {failed, Why}
    end.

%% a refund authorized by the channel's receiver authorizer: the facilitator (nothing of ours),
%% or this seller's signer (EIP-712 Refund, and ClaimBatch for the claim it carries)
refund_auth(#{id := Cid, config := Cfg, signed_max := M, charged := Ch}, Amount, Nonce, Claims) ->
    A = lower_or(maps:get(<<"receiverAuthorizer">>, Cfg, undefined)),
    Fac = lower_or(cfg(batch_receiver_authorizer)),
    Signer = cfg(batch_authorizer_signer),
    Own = case Signer of #{address := Oa} -> lower_or(Oa); _ -> none end,
    if
        A =:= Fac, A =/= none -> {ok, #{}};
        A =:= Own, A =/= none ->
            case cse_signer_typed:sign_typed(Signer, refund_typed_data(Cid, Nonce, Amount)) of
                {ok, RSig} when Claims =:= [] -> {ok, #{<<"refundAuthorizerSignature">> => RSig}};
                {ok, RSig} ->
                    Entry = #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(M),
                              <<"totalClaimed">> => integer_to_binary(Ch)},
                    case cse_signer_typed:sign_typed(Signer, claim_typed_data([Entry])) of
                        {ok, CSig} -> {ok, #{<<"refundAuthorizerSignature">> => RSig,
                                             <<"claimAuthorizerSignature">> => CSig}};
                        E -> E
                    end;
                E -> E
            end;
        true -> {error, no_receiver_authorizer}
    end.

refund_typed_data(Cid, Nonce, Amount) ->
    #{<<"types">> := Ts} = D = claim_typed_data([]),
    D#{<<"types">> := (maps:without([<<"ClaimBatch">>, <<"ClaimEntry">>], Ts))#{
           <<"Refund">> => [#{<<"name">> => <<"channelId">>, <<"type">> => <<"bytes32">>},
                            #{<<"name">> => <<"nonce">>, <<"type">> => <<"uint256">>},
                            #{<<"name">> => <<"amount">>, <<"type">> => <<"uint128">>}]},
       <<"primaryType">> := <<"Refund">>,
       <<"message">> := #{<<"channelId">> => Cid, <<"nonce">> => integer_to_binary(Nonce),
                          <<"amount">> => integer_to_binary(Amount)}}.

%% the node that decides channel Cid's orders: hashed over sales_nodes (this node alone without them)
owner(Cid) ->
    case lists:usort(application:get_env(cse, sales_nodes, [])) of
        [] -> node();
        Nodes ->
            case lists:member(node(), Nodes) of
                false -> node();
                true -> lists:nth(erlang:phash2(lower(Cid), length(Nodes)) + 1, Nodes)
            end
    end.

%% -- claims ------------------------------------------------------------------------------

%% the due claims now (tests, an operator): {ok, #{claimed, swept}} | {error, Why}
claim_now() -> gen_server:call(?MODULE, claim_now, 120_000).

init([]) ->
    _ = ets:new(?CH, [named_table, public, set, {read_concurrency, true}]),
    _ = ets:new(?LOCKS, [named_table, public, set, {write_concurrency, true}]),
    Store = application:get_env(ese, store_dir),
    persistent_term:put({?MODULE, durable}, Store =/= undefined),
    case Store of
        {ok, Dir} ->
            File = filename:join(Dir, "channels.dets"),
            ok = filelib:ensure_dir(File),
            {ok, _} = dets:open_file(?KEPT, [{file, File}, {type, set}, {repair, true}]),
            true = ets:insert(?CH, dets:match_object(?KEPT, '_'));
        undefined -> ok
    end,
    %% a buyer's withdrawal completes after its channel's withdraw delay: claims must come well before
    _ = cfg(claim_every_s) * 4 > cfg(batch_withdraw_delay_s) andalso
        logger:warning("[cse_channels] claim_every_s ~b is more than a quarter of batch_withdraw_delay_s ~b: a "
                       "withdrawing buyer may take back vouchers not yet claimed",
                       [cfg(claim_every_s), cfg(batch_withdraw_delay_s)]),
    erlang:send_after(cfg(batch_tick_ms), self(), tick),
    erlang:send_after(cfg(batch_watch_s) * 1000, self(), watch),
    {ok, #{sweep => false, watched => #{}}}.

handle_call(claim_now, _From, S) ->
    {R, S1} = claim(all, S),
    {reply, R, S1}.

handle_cast(_, S) -> {noreply, S}.

%% the chain read for withdrawals pending on channels still owed (each in a process of its own)
handle_info(watch, #{watched := W} = S) ->
    erlang:send_after(cfg(batch_watch_s) * 1000, self(), watch),
    case cse_x402:cfg(chain_rpc) of
        undefined -> {noreply, S};
        Rpc ->
            Owed = [C || #{withdraw_requested_at := 0} = C <- channels(), unclaimed(C) > 0]
                   ++ [C || C <- channels(), not is_map_key(withdraw_requested_at, C), unclaimed(C) > 0],
            Pick = lists:sublist(lists:sort(fun(#{id := A}, #{id := B}) -> maps:get(A, W, 0) =< maps:get(B, W, 0) end, Owed),
                                 cfg(batch_watch_max)),
            Me = self(),
            Contract = cfg(batch_contract),
            [spawn(fun() -> Me ! {watched, Id, catch cse_chain:pending_withdrawal(Rpc, Contract, Id)} end)
             || #{id := Id} <- Pick],
            Now = now_ms(),
            {noreply, S#{watched := maps:merge(W, maps:from_list([{Id, Now} || #{id := Id} <- Pick]))}}
    end;
handle_info({watched, Id, {ok, {Amount, At}}}, S) when At > 0 ->
    ok = with_lock(Id, fun() ->
        {ok, C} = channel(Id),
        keep(C#{withdraw_requested_at => At})
    end),
    ese_events:emit(batch_withdraw_requested, warning, [], #{channel => Id, amount => Amount, initiated_at => At}),
    {noreply, S};
handle_info({watched, _, _}, S) ->
    {noreply, S};
handle_info(tick, S) ->
    {_, S1} = claim(due, S),
    erlang:send_after(cfg(batch_tick_ms), self(), tick),
    {noreply, S1};
handle_info(_, S) -> {noreply, S}.

claim(Which, S) ->
    Now = now_ms(),
    Due = [C || C <- channels(), unclaimed(C) > 0, Which =:= all orelse due(C, Now)],
    %% each claim authorized by the channels' own receiver authorizer (fixed in their config):
    %% the facilitator's in one claim, this seller's in another (signed), any other left to a person
    Fac = lower_or(cfg(batch_receiver_authorizer)),
    Own = case cfg(batch_authorizer_signer) of #{address := Oa} -> lower_or(Oa); _ -> none end,
    Of = fun(#{config := Cfg}) -> lower_or(maps:get(<<"receiverAuthorizer">>, Cfg, undefined)) end,
    {FacDue, OwnDue, Orphans} = lists:foldr(fun(C, {F, O, X}) ->
        case Of(C) of
            Ra when Ra =:= Fac -> {[C | F], O, X};
            Ra when Ra =:= Own -> {F, [C | O], X};
            _ -> {F, O, [C | X]}
        end
    end, {[], [], []}, Due),
    _ = Orphans =/= [] andalso
        ese_events:emit(batch_unclaimable, critical, [],
                        #{channels => [Id || #{id := Id} <- Orphans],
                          why => <<"no configured receiver authorizer is theirs">>}),
    {R1, S1} = claim_group(lists:sublist(FacDue, 100), fun(_) -> {ok, #{}} end, Now, S),
    {R2, S2} = claim_group(lists:sublist(OwnDue, 100), fun sign_claims/1, Now, S1),
    Claimed = lists:sum([N || {ok, #{claimed := N}} <- [R1, R2]]),
    case [E || {error, _} = E <- [R1, R2]] of
        [E | _] -> {E, S2};
        [] -> sweep(#{claimed => Claimed}, S2)
    end.

claim_group([], _Authorize, _Now, S) -> {{ok, #{claimed => 0}}, S};
claim_group(Due, Authorize, Now, S) ->
    Claims = [#{<<"voucher">> => #{<<"channel">> => Cfg, <<"maxClaimableAmount">> => integer_to_binary(M)},
                <<"signature">> => Sig, <<"totalClaimed">> => integer_to_binary(Ch)}
              || #{config := Cfg, signed_max := M, signature := Sig, charged := Ch} <- Due],
    case Authorize(Due) of
        {ok, Auth} ->
            Body = maps:merge(#{<<"type">> => <<"claim">>, <<"claims">> => Claims}, Auth),
            case cse_x402:facilitator_call(settle, envelope(Body), requirements()) of
                #{<<"success">> := true} = R ->
                    Amount = lists:sum([unclaimed(C) || C <- Due]),
                    %% the channel as it is now (an order may have charged it since), under its lock
                    [ok = with_lock(Id, fun() ->
                             {ok, C} = channel(Id),
                             keep(C#{claimed := max(Ch, maps:get(claimed, C)), total_claimed => Ch,
                                     last_claim_ms := Now})
                         end) || #{id := Id, charged := Ch} <- Due],
                    ese_events:emit(batch_claimed, info, [],
                                    #{channels => length(Due), amount => Amount,
                                      transaction => maps:get(<<"transaction">>, R, <<>>)}),
                    {{ok, #{claimed => length(Due)}}, S#{sweep := true}};
                Other ->
                    logger:warning("[cse_channels] claim of ~b channel(s) refused or unanswered: ~0p",
                                   [length(Due), Other]),
                    {{error, {claim_failed, Other}}, S}
            end;
        {error, Why} ->
            logger:error("[cse_channels] claim not signed: ~0p", [Why]),
            {{error, {claim_not_signed, Why}}, S}
    end.

lower_or(B) when is_binary(B) -> string:lowercase(B);
lower_or(_) -> none.

%% what was claimed, swept to payTo (settle, permissionless): until it is, tried at every tick
sweep(R, #{sweep := false} = S) -> {{ok, R#{swept => false}}, S};
sweep(R, S) ->
    Body = #{<<"type">> => <<"settle">>, <<"receiver">> => cse_x402:cfg(pay_to), <<"token">> => cse_x402:cfg(asset)},
    case cse_x402:facilitator_call(settle, envelope(Body), requirements()) of
        #{<<"success">> := true} = A ->
            ese_events:emit(batch_swept, info, [], #{amount => maps:get(<<"amount">>, A, <<>>),
                                                     transaction => maps:get(<<"transaction">>, A, <<>>)}),
            {{ok, R#{swept => true}}, S#{sweep := false}};
        Other ->
            logger:warning("[cse_channels] sweep refused or unanswered: ~0p", [Other]),
            {{ok, R#{swept => false}}, S}
    end.

unclaimed(#{charged := Ch, claimed := Cl}) -> Ch - Cl.

due(#{withdraw_requested_at := W}, _Now) when W > 0 -> true;      %% its buyer is leaving: claim now
due(#{last_claim_ms := L} = C, Now) ->
    unclaimed(C) >= int(cfg(claim_above)) orelse Now - L >= cfg(claim_every_s) * 1000.

%% this seller's signer signs the batch (EIP-712 ClaimBatch over the x402BatchSettlement domain)
sign_claims(Due) ->
    case cfg(batch_authorizer_signer) of
        #{} = Opts ->
            Entries = [#{<<"channelId">> => Id, <<"maxClaimableAmount">> => integer_to_binary(M),
                         <<"totalClaimed">> => integer_to_binary(Ch)}
                       || #{id := Id, signed_max := M, charged := Ch} <- Due],
            case cse_signer_typed:sign_typed(Opts, claim_typed_data(Entries)) of
                {ok, Sig} -> {ok, #{<<"claimAuthorizerSignature">> => Sig}};
                E -> E
            end;
        _ -> {error, no_authorizer_signer}
    end.

claim_typed_data(Entries) ->
    <<"eip155:", Chain/binary>> = cse_x402:cfg(network),
    F = fun(N, T) -> #{<<"name">> => N, <<"type">> => T} end,
    #{<<"types">> => #{<<"EIP712Domain">> => [F(<<"name">>, <<"string">>), F(<<"version">>, <<"string">>),
                                              F(<<"chainId">>, <<"uint256">>), F(<<"verifyingContract">>, <<"address">>)],
                       <<"ClaimBatch">> => [F(<<"claims">>, <<"ClaimEntry[]">>)],
                       <<"ClaimEntry">> => [F(<<"channelId">>, <<"bytes32">>), F(<<"maxClaimableAmount">>, <<"uint128">>),
                                            F(<<"totalClaimed">>, <<"uint128">>)]},
      <<"primaryType">> => <<"ClaimBatch">>,
      <<"domain">> => #{<<"name">> => <<"x402 Batch Settlement">>, <<"version">> => <<"1">>,
                        <<"chainId">> => binary_to_integer(Chain), <<"verifyingContract">> => cfg(batch_contract)},
      <<"message">> => #{<<"claims">> => Entries}}.

%% the seller's own calls (claim, settle) to /settle: a payment payload of its own, as the
%% x402 reference server sends them
envelope(Body) -> #{<<"x402Version">> => 2, <<"payload">> => Body, <<"accepted">> => requirements()}.

requirements() ->
    #{<<"scheme">> => <<"batch-settlement">>, <<"network">> => cse_x402:cfg(network),
      <<"asset">> => cse_x402:cfg(asset), <<"amount">> => <<"0">>, <<"payTo">> => cse_x402:cfg(pay_to),
      <<"maxTimeoutSeconds">> => 0, <<"extra">> => #{}}.

%% -- the ledger --------------------------------------------------------------------------

keep(#{id := Id} = C) ->
    case persistent_term:get({?MODULE, durable}, false) of
        true -> ok = dets:insert(?KEPT, {Id, C}), ok = dets:sync(?KEPT);
        false -> ok
    end,
    true = ets:insert(?CH, {Id, C}),
    ok.

cfg(K) ->
    Defaults = #{batch_receiver_authorizer => undefined, batch_authorizer_signer => undefined,
                 batch_withdraw_delay_s => 3600, batch_min_deposit => <<"1000000">>, claim_every_s => 300,
                 claim_above => 1_000_000, batch_tick_ms => 5000, batch_contract => ?CONTRACT,
                 batch_watch_s => 60, batch_watch_max => 50},
    maps:get(K, maps:merge(Defaults, application:get_env(cse, x402, #{}))).

int(I) when is_integer(I) -> I;
int(B) when is_binary(B) -> binary_to_integer(B).

lower(B) when is_binary(B) -> string:lowercase(B).

now_ms() -> erlang:system_time(millisecond).
