%% cse_buyer_channels.erl
%% x402's batch-settlement, the buyer's side (cse_wallet's channels): one channel per seller
%% (payee, receiver authorizer, token, network) and buyer. Its first payment deposits into
%% the x402BatchSettlement escrow with the first voucher; every next one is a voucher, a
%% cumulative ceiling one price higher; when the deposit is used up, the next payment tops it
%% up. Signed by the buyer's typed-data signer (cse_signer_typed): an EIP-3009
%% ReceiveWithAuthorization to the deposit collector, and an EIP-712 Voucher; the key stays in
%% the signer. The channel id (an EIP-712 hash of its config) and the deposit's nonce are
%% computed here (cse_keccak).
%%
%% A payment's outcome moves its channel: paid, its charge is the voucher's ceiling; not paid,
%% unchanged; unknown, the ceiling too (a next voucher never reuses a ceiling a seller may have
%% sold on, which would answer the earlier order). A seller's corrective 402 (its state of the
%% channel) is adopted when it says less than this ledger does, or when it shows a voucher this
%% buyer signed at that ceiling: a seller can never make it sign more than it owes.
%%
%% Each channel's payments go one at a time. With a durable store (eSE's store_dir) the ledger
%% is kept in buyer-channels.dets.
-module(cse_buyer_channels).

-export([init/0, payload/4, settled/2, not_paid/1, unknown/1, resync/2, replayed/2, channel/1, channels/0, channel_id/3,
         deposit_nonce/2, voucher_typed_data/4]).

-define(CH, cse_buyer_channels).
-define(LOCKS, cse_buyer_channels_locks).
-define(KEPT, cse_buyer_channels_kept).
-define(CONTRACT, <<"0x4020074e9dF2ce1deE5A9C1b5c3f541D02a10003">>).
-define(COLLECTOR, <<"0x4020806089470a89826cB9fB1f4059150b550004">>).   %% ERC3009DepositCollector
-define(MISMATCH, <<"invalid_batch_settlement_evm_cumulative_amount_mismatch">>).

%% the tables, owned by the caller (cse_wallet's process), loaded from the store
init() ->
    _ = ets:new(?CH, [named_table, public, set]),
    _ = ets:new(?LOCKS, [named_table, public, set]),
    Store = application:get_env(ese, store_dir),
    persistent_term:put({?MODULE, durable}, Store =/= undefined),
    case Store of
        {ok, Dir} ->
            File = filename:join(Dir, "buyer-channels.dets"),
            ok = filelib:ensure_dir(File),
            {ok, _} = dets:open_file(?KEPT, [{file, File}, {type, set}, {repair, true}]),
            true = ets:insert(?CH, dets:match_object(?KEPT, '_'));
        undefined -> ok
    end,
    ok.

%% every buyer's channels: [{Key, Channel}]
channels() -> ets:tab2list(?CH).

channel(Key) ->
    case ets:lookup(?CH, Key) of
        [{_, C}] -> {ok, C};
        [] -> none
    end.

%% A payment of Accepted (batch-settlement) by Buyer: {ok, Payload, Ref} | {error, Why}.
%% Channels: the policy's channels (deposit, max_deposit). The channel stays locked until
%% the payment's outcome is told (settled/2, not_paid/1, unknown/1).
payload(Buyer, {cse_signer_typed, Opts}, #{<<"network">> := Net, <<"payTo">> := PayTo, <<"asset">> := Asset,
                                           <<"amount">> := AmtB, <<"extra">> := #{<<"receiverAuthorizer">> := Auth} = X} = Acc,
        Channels) ->
    Key = {Buyer, Net, lower(PayTo), lower(Auth), lower(Asset)},
    case lock(Key, 600) of
        false -> {error, channel_busy};
        true ->
            try make(Key, Opts, Acc, X, binary_to_integer(AmtB), Channels) of
                {ok, _, _} = Ok -> Ok;
                E -> unlock(Key), E
            catch C:E:St ->
                unlock(Key),
                {error, {C, E, St}}
            end
    end;
payload(_Buyer, _Signer, _Acc, _Channels) ->
    {error, unsupported_signer}.

make(Key, #{address := Me} = Opts, Acc, X, Amt, Channels) ->
    {_, Net, PayTo, Auth, Asset} = Key,
    <<"eip155:", ChainB/binary>> = Net,
    Chain = binary_to_integer(ChainB),
    Contract = maps:get(contract, Channels, ?CONTRACT),
    Ch = case channel(Key) of
        {ok, C} -> C;
        none ->
            Cfg = #{<<"payer">> => Me, <<"payerAuthorizer">> => Me, <<"receiver">> => PayTo,
                    <<"receiverAuthorizer">> => Auth, <<"token">> => Asset,
                    <<"withdrawDelay">> => maps:get(<<"withdrawDelay">>, X), <<"salt">> => hex32(crypto:strong_rand_bytes(32))},
            #{key => Key, config => Cfg, id => channel_id(Cfg, Chain, Contract), charged => 0, balance => 0,
              vouchers => #{}}
    end,
    #{id := Cid, charged := Charged, balance := Balance, vouchers := Vs0} = Ch,
    %% never a ceiling already signed: the seller may hold that voucher, and would answer it
    %% with the earlier sale (a refused voucher is forgotten, an adopted seller state prunes those above it)
    Max = lists:max([Charged | maps:keys(Vs0)]) + Amt,
    Deposit = case Max > Balance of
        false -> 0;
        true -> lists:max([maps:get(deposit, Channels, 0), int(maps:get(<<"minDeposit">>, X, <<"0">>)), Max - Balance])
    end,
    case Deposit > maps:get(max_deposit, Channels, Deposit) of
        true -> {error, deposit_over_limit};
        false ->
            case cse_signer_typed:sign_typed(Opts, voucher_typed_data(Cid, Max, Chain, Contract)) of
                {ok, VSig} ->
                    Voucher = #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(Max),
                                <<"signature">> => VSig},
                    Base = #{<<"channelConfig">> => maps:get(config, Ch), <<"voucher">> => Voucher},
                    Signed = case Deposit of
                        0 -> {ok, Base#{<<"type">> => <<"voucher">>}};
                        _ ->
                            case deposit(Opts, Me, Cid, Deposit, Acc, X, Chain) of
                                {ok, D} -> {ok, Base#{<<"type">> => <<"deposit">>, <<"deposit">> => D}};
                                DepositRefused -> DepositRefused
                            end
                    end,
                    case Signed of
                        {ok, PL} ->
                            ok = keep(Ch#{vouchers := maps:put(Max, VSig, recent(maps:get(vouchers, Ch)))}),
                            {ok, #{<<"x402Version">> => 2, <<"accepted">> => Acc, <<"payload">> => PL},
                             #{key => Key, max => Max, deposit => Deposit}};
                        NotSigned -> NotSigned
                    end;
                E -> E
            end
    end.

%% an EIP-3009 ReceiveWithAuthorization to the deposit collector, its nonce bound to the
%% channel (keccak256(abi.encode(channelId, salt)))
deposit(Opts, Me, Cid, Amount, Acc, X, Chain) ->
    Salt = hex32(crypto:strong_rand_bytes(32)),
    VB = integer_to_binary(erlang:system_time(second) + maps:get(<<"maxTimeoutSeconds">>, Acc, 300)),
    Auth = #{<<"from">> => Me, <<"to">> => ?COLLECTOR, <<"value">> => integer_to_binary(Amount),
             <<"validAfter">> => <<"0">>, <<"validBefore">> => VB, <<"nonce">> => deposit_nonce(Cid, Salt)},
    F = fun(N, T) -> #{<<"name">> => N, <<"type">> => T} end,
    TD = #{<<"types">> => #{<<"EIP712Domain">> => domain_fields(),
                            <<"ReceiveWithAuthorization">> =>
                                [F(<<"from">>, <<"address">>), F(<<"to">>, <<"address">>), F(<<"value">>, <<"uint256">>),
                                 F(<<"validAfter">>, <<"uint256">>), F(<<"validBefore">>, <<"uint256">>),
                                 F(<<"nonce">>, <<"bytes32">>)]},
           <<"primaryType">> => <<"ReceiveWithAuthorization">>,
           <<"domain">> => #{<<"name">> => maps:get(<<"name">>, X, <<"USDC">>), <<"version">> => maps:get(<<"version">>, X, <<"2">>),
                             <<"chainId">> => Chain, <<"verifyingContract">> => maps:get(<<"asset">>, Acc)},
           <<"message">> => Auth},
    case cse_signer_typed:sign_typed(Opts, TD) of
        {ok, Sig} ->
            {ok, #{<<"amount">> => integer_to_binary(Amount),
                   <<"authorization">> => #{<<"erc3009Authorization">> =>
                                               #{<<"validAfter">> => <<"0">>, <<"validBefore">> => VB,
                                                 <<"salt">> => Salt, <<"signature">> => Sig}}}};
        E -> E
    end.

voucher_typed_data(Cid, Max, Chain, Contract) ->
    #{<<"types">> => #{<<"EIP712Domain">> => domain_fields(),
                       <<"Voucher">> => [#{<<"name">> => <<"channelId">>, <<"type">> => <<"bytes32">>},
                                         #{<<"name">> => <<"maxClaimableAmount">>, <<"type">> => <<"uint128">>}]},
      <<"primaryType">> => <<"Voucher">>,
      <<"domain">> => #{<<"name">> => <<"x402 Batch Settlement">>, <<"version">> => <<"1">>, <<"chainId">> => Chain,
                        <<"verifyingContract">> => Contract},
      <<"message">> => #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(Max)}}.

domain_fields() ->
    [#{<<"name">> => N, <<"type">> => T} || {N, T} <- [{<<"name">>, <<"string">>}, {<<"version">>, <<"string">>},
                                                       {<<"chainId">>, <<"uint256">>}, {<<"verifyingContract">>, <<"address">>}]].

%% -- outcomes ----------------------------------------------------------------------------

%% paid (Receipt: the seller's PAYMENT-RESPONSE): the charge is the voucher's ceiling, the
%% balance the escrow's as the seller reports it
settled(#{key := Key, max := Max, deposit := Dep}, Receipt) ->
    _ = update(Key, fun(C) ->
        St = maps:get(<<"channelState">>, maps:get(<<"extra">>, Receipt, #{}), #{}),
        Bal = case St of
            #{<<"balance">> := B} -> int(B);
            _ -> maps:get(balance, C) + Dep
        end,
        C#{charged := max(Max, maps:get(charged, C)), balance := max(Bal, maps:get(balance, C))}
    end),
    unlock(Key).

%% not paid: the channel as it was, the refused voucher forgotten (its ceiling free again)
not_paid(#{key := Key, max := Max}) ->
    _ = update(Key, fun(C) -> C#{vouchers := maps:remove(Max, maps:get(vouchers, C))} end),
    unlock(Key).

%% the outcome is not known: a next voucher goes above this one (never reuses its ceiling);
%% a deposit not known is not counted (a top-up may come again: money in escrow, not lost)
unknown(#{key := Key, max := Max}) ->
    _ = update(Key, fun(C) -> C#{charged := max(Max, maps:get(charged, C))} end),
    unlock(Key).

%% A seller's corrective 402 for this payment's channel: its channelState and voucherState
%% (Required: the 402's PaymentRequired) adopted when trusted. -> ok | {error, Why}
resync(#{key := Key}, #{<<"error">> := ?MISMATCH, <<"accepts">> := Accepts}) ->
    case [X || #{<<"scheme">> := <<"batch-settlement">>, <<"extra">> := #{<<"channelState">> := _} = X} <- Accepts] of
        [#{<<"channelState">> := #{<<"chargedCumulativeAmount">> := ChB} = St} = X | _] ->
            V = maps:get(<<"voucherState">>, X, #{}),
            Sig = case int(maps:get(<<"signedMaxClaimable">>, V, <<"-1">>)) =:= int(ChB) of
                true -> maps:get(<<"signature">>, V, none);
                false -> none
            end,
            adopt(Key, int(ChB), Sig, maps:get(<<"balance">>, St, none));
        _ -> {error, no_channel_state}
    end;
resync(_, _) ->
    {error, not_a_mismatch}.

%% A seller's 2xx whose receipt is not this payment's: its channel's charge is not the
%% voucher's ceiling, so the seller answered an earlier payment with that same voucher (this
%% ledger was behind). -> fresh | {replayed, ok | {error, Why}}: the seller's state adopted
%% as resync/2 would (the voucher at its charge being one this buyer signed)
replayed(#{key := Key, max := Max}, Receipt) ->
    case maps:get(<<"channelState">>, maps:get(<<"extra">>, Receipt, #{}), #{}) of
        #{<<"chargedCumulativeAmount">> := ChB} = St ->
            case int(ChB) of
                Max -> fresh;
                Theirs ->
                    Sig = case channel(Key) of
                        {ok, #{vouchers := Vs}} -> maps:get(Theirs, Vs, none);
                        none -> none
                    end,
                    {replayed, adopt(Key, Theirs, Sig, maps:get(<<"balance">>, St, none))}
            end;
        _ -> fresh
    end.

%% the seller's charge Theirs adopted when no more than this ledger's, or when Sig is a voucher
%% this buyer signed at exactly that ceiling
adopt(Key, Theirs, Sig, Balance) ->
    case channel(Key) of
        {ok, #{charged := Ours, vouchers := Vs}} ->
            Signed = Sig =/= none andalso maps:get(Theirs, Vs, mine_not) =:= Sig,
            case Theirs =< Ours orelse Signed of
                true ->
                    %% the seller's charge counts every voucher it sold on: those above it it never had
                    update(Key, fun(C) -> C#{charged := Theirs,
                                             vouchers := maps:filter(fun(M, _) -> M =< Theirs end, maps:get(vouchers, C)),
                                             balance := case Balance of
                                                            none -> maps:get(balance, C);
                                                            B -> int(B)
                                                        end} end);
                false -> {error, {untrusted_channel_state, Theirs, Ours}}
            end;
        none -> {error, unknown_channel}
    end.

%% -- the channel's hashes ----------------------------------------------------------------

%% EIP-712 hash of the ChannelConfig under the x402 Batch Settlement domain (the contract's
%% getChannelId gives the same)
channel_id(Cfg, Chain, Contract) ->
    TH = cse_keccak:hash("ChannelConfig(address payer,address payerAuthorizer,address receiver,address receiverAuthorizer,"
                         "address token,uint40 withdrawDelay,bytes32 salt)"),
    SH = cse_keccak:hash([TH | [word(maps:get(F, Cfg)) || F <- [<<"payer">>, <<"payerAuthorizer">>, <<"receiver">>,
                                                                <<"receiverAuthorizer">>, <<"token">>, <<"withdrawDelay">>,
                                                                <<"salt">>]]]),
    DS = cse_keccak:hash([cse_keccak:hash("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                          cse_keccak:hash("x402 Batch Settlement"), cse_keccak:hash("1"), word(Chain), word(Contract)]),
    hex32(cse_keccak:hash([<<16#19, 1>>, DS, SH])).

deposit_nonce(Cid, Salt) -> hex32(cse_keccak:hash([word(Cid), word(Salt)])).

word(<<"0x", H/binary>>) -> <<(binary_to_integer(H, 16)):256>>;
word(I) when is_integer(I) -> <<I:256>>.

hex32(<<B:32/binary>>) -> <<"0x", (binary:encode_hex(B, lowercase))/binary>>.

%% -- the ledger --------------------------------------------------------------------------

%% the last vouchers signed, by ceiling (a seller's corrective 402 is checked against them)
recent(Vs) when map_size(Vs) < 32 -> Vs;
recent(Vs) -> maps:from_list(lists:nthtail(map_size(Vs) - 31, lists:sort(maps:to_list(Vs)))).

update(Key, Fun) ->
    case channel(Key) of
        {ok, C} -> keep(Fun(C));
        none -> ok
    end.

keep(#{key := Key} = C) ->
    case persistent_term:get({?MODULE, durable}, false) of
        true -> ok = dets:insert(?KEPT, {Key, C}), ok = dets:sync(?KEPT);
        false -> ok
    end,
    true = ets:insert(?CH, {Key, C}),
    ok.

lock(_Key, 0) -> false;
lock(Key, N) ->
    case ets:insert_new(?LOCKS, {Key}) of
        true -> true;
        false -> timer:sleep(50), lock(Key, N - 1)
    end.

unlock(Key) -> ets:delete(?LOCKS, Key), ok.

int(I) when is_integer(I) -> I;
int(B) when is_binary(B) -> binary_to_integer(B).

lower(B) -> string:lowercase(B).
