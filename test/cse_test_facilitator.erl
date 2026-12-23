%% cse_test_facilitator.erl (test stand-in for an x402 facilitator): a payment
%% is valid when its signature is <<"good">>, its amount is the requirement's,
%% and its nonce was never settled; settling it records the nonce (ets cse_test_x402).
%% The signature <<"lost">>: a settlement that does not answer; <<"slow">>: one held
%% until the process registered as cse_test_slow_settle gets go.
%% upto (permit2Authorization): verified at its signed ceiling, settled for the
%% requirement's amount (the actual), never above the ceiling; each nonce settled once
%% (recorded with the amount settled: {N, Amount}).
-module(cse_test_facilitator).
-export([verify/2, settle/2, bs/1, bs_withdraw/1]).

%% batch-settlement: a fake x402BatchSettlement escrow, per channel (ets cse_test_x402,
%% {{bs, ChannelId}, #{balance, claimed, swept, withdraw}}); a voucher is good when its
%% signature is <<"good">> and its ceiling within the balance; a deposit's authorization
%% signature <<"lost_once">> leaves its first settlement unanswered; claims and sweeps
%% are recorded ({bs_claims, [Claim]}, {bs_sweeps, [Amount]}). The channel id stands in
%% for the config's hash: the config's salt is the channel id here.
bs(Cid) ->
    case ets:lookup(cse_test_x402, {bs, Cid}) of
        [{_, St}] -> St;
        [] -> #{balance => 0, claimed => 0, swept => 0, withdraw => 0, refund_nonce => 0}
    end.

%% the buyer asks to withdraw (initiateWithdraw)
bs_withdraw(Cid) -> ets:insert(cse_test_x402, {{bs, Cid}, (bs(Cid))#{withdraw => 1_700_000_000}}).

%% a claim's channel: the salt where a test made it the id, else the real id (a buyer's channel)
cid(#{<<"salt">> := Salt} = Cfg) ->
    case ets:member(cse_test_x402, {bs, Salt}) of
        true -> Salt;
        false -> cse_buyer_channels:channel_id(Cfg, 84532, <<"0x4020074e9dF2ce1deE5A9C1b5c3f541D02a10003">>)
    end.

bs_state(Cid) ->
    #{balance := B, claimed := C, withdraw := W} = St = bs(Cid),
    #{<<"channelId">> => Cid, <<"balance">> => integer_to_binary(B), <<"totalClaimed">> => integer_to_binary(C),
      <<"withdrawRequestedAt">> => W, <<"refundNonce">> => integer_to_binary(maps:get(refund_nonce, St, 0))}.

verify(#{<<"payload">> := #{<<"type">> := T, <<"channelConfig">> := #{<<"payer">> := F},
                             <<"voucher">> := #{<<"channelId">> := Cid, <<"maxClaimableAmount">> := Max,
                                                <<"signature">> := S}} = PL}, _Req)
  when T =:= <<"deposit">>; T =:= <<"voucher">> ->
    #{balance := B} = bs(Cid),
    Dep = case PL of #{<<"deposit">> := #{<<"amount">> := D}} -> binary_to_integer(D); _ -> 0 end,
    if
        %% good: <<"good">>, or a typed-data signer's (cse_test_typed_httpd's) 0x signature
        S =/= <<"good">>, not (is_binary(S) andalso byte_size(S) =:= 66 andalso binary_part(S, 0, 2) =:= <<"0x">>) ->
            #{<<"isValid">> => false, <<"invalidReason">> => <<"invalid_batch_settlement_evm_voucher_signature">>, <<"payer">> => F};
        T =:= <<"voucher">>, B =:= 0 -> #{<<"isValid">> => false, <<"invalidReason">> => <<"invalid_batch_settlement_evm_channel_not_found">>, <<"payer">> => F};
        true ->
            case binary_to_integer(Max) =< B + Dep of
                true -> #{<<"isValid">> => true, <<"payer">> => F, <<"extra">> => bs_state(Cid)};
                false -> #{<<"isValid">> => false, <<"invalidReason">> => <<"invalid_batch_settlement_evm_insufficient_balance">>, <<"payer">> => F}
            end
    end;
verify(#{<<"payload">> := #{<<"permit2Authorization">> := A, <<"signature">> := S}}, Req) ->
    #{<<"from">> := F, <<"nonce">> := N, <<"permitted">> := #{<<"amount">> := Max}} = A,
    if
        S =/= <<"good">>, S =/= <<"lost_once">> -> #{<<"isValid">> => false, <<"invalidReason">> => <<"invalid_upto_evm_payload_signature">>, <<"payer">> => F};
        Max =/= map_get(<<"amount">>, Req) -> #{<<"isValid">> => false, <<"invalidReason">> => <<"invalid_upto_evm_payload_permitted_amount">>, <<"payer">> => F};
        true ->
            case ets:member(cse_test_x402, N) of
                true -> #{<<"isValid">> => false, <<"invalidReason">> => <<"invalid_upto_evm_payload_nonce_used">>, <<"payer">> => F};
                false -> #{<<"isValid">> => true, <<"payer">> => F}
            end
    end;
verify(P, Req) ->
    case why(P, Req) of
        ok -> #{<<"isValid">> => true, <<"payer">> => from(P)};
        Why -> #{<<"isValid">> => false, <<"invalidReason">> => Why, <<"payer">> => from(P)}
    end.

settle(#{<<"payload">> := #{<<"type">> := <<"deposit">>, <<"channelConfig">> := #{<<"payer">> := F},
                             <<"voucher">> := #{<<"channelId">> := Cid},
                             <<"deposit">> := #{<<"amount">> := D, <<"authorization">> := #{<<"erc3009Authorization">> := A}}}},
       Req) ->
    Lost = maps:get(<<"signature">>, A) =:= <<"lost_once">> andalso ets:insert_new(cse_test_x402, {{tried, Cid, D}}),
    case Lost of
        true -> {http_error, timeout};
        false ->
            St = bs(Cid),
            ets:insert(cse_test_x402, {{bs, Cid}, St#{balance := maps:get(balance, St) + binary_to_integer(D)}}),
            #{<<"success">> => true, <<"transaction">> => <<"0xdeposit-", Cid/binary>>, <<"network">> => maps:get(<<"network">>, Req),
              <<"payer">> => F, <<"amount">> => D, <<"extra">> => #{<<"channelState">> => bs_state(Cid)}}
    end;
settle(#{<<"payload">> := #{<<"type">> := <<"claim">>, <<"claims">> := Claims0} = PL}, Req) ->
    Claims = [C#{cid => cid(Cfg)} || #{<<"voucher">> := #{<<"channel">> := Cfg}} = C <- Claims0],
    Ok = lists:all(fun(#{cid := Cid, <<"voucher">> := #{<<"maxClaimableAmount">> := M}, <<"totalClaimed">> := T}) ->
                       binary_to_integer(T) =< binary_to_integer(M) andalso binary_to_integer(T) =< maps:get(balance, bs(Cid))
                   end, Claims),
    case Ok of
        false -> #{<<"success">> => false, <<"errorReason">> => <<"invalid_batch_settlement_evm_claim">>, <<"transaction">> => <<>>};
        true ->
            [ets:insert(cse_test_x402, {{bs, Cid}, (bs(Cid))#{claimed := binary_to_integer(T)}})
             || #{cid := Cid, <<"totalClaimed">> := T} <- Claims],
            Prev = case ets:lookup(cse_test_x402, bs_claims) of [{_, L}] -> L; [] -> [] end,
            ets:insert(cse_test_x402, {bs_claims, Prev ++ [PL]}),
            #{<<"success">> => true, <<"transaction">> => <<"0xclaim">>, <<"network">> => maps:get(<<"network">>, Req),
              <<"amount">> => <<>>}
    end;
%% the refund action: its nonce the channel's, its claim applied, the amount out of what is left
%% of the deposit; {bs_refund_lost_once} in the table: the next refund pays, its answer lost
settle(#{<<"payload">> := #{<<"type">> := <<"refund">>, <<"voucher">> := #{<<"channelId">> := Cid},
                             <<"amount">> := A, <<"refundNonce">> := N, <<"claims">> := Claims} = PL}, Req) ->
    St0 = bs(Cid),
    Claimed = lists:max([maps:get(claimed, St0) | [binary_to_integer(T) || #{<<"totalClaimed">> := T} <- Claims]]),
    Amount = binary_to_integer(A),
    #{balance := B} = St0,
    case binary_to_integer(N) =:= maps:get(refund_nonce, St0, 0) andalso Amount =< B - Claimed of
        false -> #{<<"success">> => false, <<"errorReason">> => <<"invalid_batch_settlement_evm_refund">>, <<"transaction">> => <<>>};
        true ->
            ets:insert(cse_test_x402, {{bs, Cid}, St0#{balance := B - Amount, claimed := Claimed,
                                                       refund_nonce => maps:get(refund_nonce, St0, 0) + 1}}),
            Prev = case ets:lookup(cse_test_x402, bs_refunds) of [{_, L}] -> L; [] -> [] end,
            ets:insert(cse_test_x402, {bs_refunds, Prev ++ [PL]}),
            case ets:take(cse_test_x402, bs_refund_lost_once) of
                [_] -> {http_error, timeout};
                [] -> #{<<"success">> => true, <<"transaction">> => <<"0xrefund">>, <<"network">> => maps:get(<<"network">>, Req),
                        <<"amount">> => A, <<"extra">> => #{<<"channelState">> => bs_state(Cid)}}
            end
    end;
settle(#{<<"payload">> := #{<<"type">> := <<"settle">>}}, Req) ->
    Swept = lists:sum([C - Sw || {{bs, _}, #{claimed := C, swept := Sw}} <- ets:tab2list(cse_test_x402)]),
    [ets:insert(cse_test_x402, {K, St#{swept := C}}) || {{bs, _} = K, #{claimed := C} = St} <- ets:tab2list(cse_test_x402)],
    Prev = case ets:lookup(cse_test_x402, bs_sweeps) of [{_, L}] -> L; [] -> [] end,
    ets:insert(cse_test_x402, {bs_sweeps, Prev ++ [Swept]}),
    #{<<"success">> => true, <<"transaction">> => <<"0xsweep">>, <<"network">> => maps:get(<<"network">>, Req),
      <<"amount">> => integer_to_binary(Swept)};
settle(#{<<"payload">> := #{<<"permit2Authorization">> := A, <<"signature">> := S}}, Req) ->
    #{<<"from">> := F, <<"nonce">> := N, <<"permitted">> := #{<<"amount">> := Max}} = A,
    Amount = map_get(<<"amount">>, Req),
    First = S =:= <<"lost_once">> andalso ets:insert_new(cse_test_x402, {{tried, N}}),
    Used = ets:member(cse_test_x402, N),
    if
        First -> {http_error, timeout};
        Used -> #{<<"success">> => false, <<"errorReason">> => <<"invalid_upto_evm_payload_nonce_used">>, <<"transaction">> => <<>>};
        S =/= <<"good">>, S =/= <<"lost_once">> -> #{<<"success">> => false, <<"errorReason">> => <<"invalid_upto_evm_payload_signature">>, <<"transaction">> => <<>>};
        true ->
            case binary_to_integer(Amount) =< binary_to_integer(Max) of
                false -> #{<<"success">> => false, <<"errorReason">> => <<"invalid_upto_evm_settle_amount_exceeds_permitted">>, <<"transaction">> => <<>>};
                true ->
                    ets:insert(cse_test_x402, {N, Amount}),
                    #{<<"success">> => true, <<"payer">> => F, <<"network">> => maps:get(<<"network">>, Req),
                      <<"transaction">> => <<"0x", N/binary>>, <<"amount">> => Amount}
            end
    end;
settle(#{<<"payload">> := #{<<"signature">> := <<"lost">>}}, _Req) ->
    {http_error, timeout};                          %% the settlement did not answer
%% the first settlement does not answer; then: settled (lost_once), refused (lost_then_refused),
%% or it had settled after all, so the nonce is used (late)
settle(#{<<"payload">> := #{<<"signature">> := S}} = P, Req)
  when S =:= <<"lost_once">>; S =:= <<"lost_then_refused">>; S =:= <<"late">> ->
    #{<<"nonce">> := N} = auth(P),
    First = ets:insert_new(cse_test_x402, {{tried, N}}),
    case {S, First} of
        {<<"late">>, true} -> _ = settle(good(P), Req), {http_error, timeout};
        {_, true} -> {http_error, timeout};
        {<<"lost_then_refused">>, false} ->
            #{<<"success">> => false, <<"errorReason">> => <<"insufficient_funds">>, <<"transaction">> => <<>>};
        _ -> settle(good(P), Req)
    end;
settle(#{<<"payload">> := #{<<"signature">> := <<"slow">>}} = P, Req) ->
    %% held until the test says go (a settlement still in flight)
    register(cse_test_slow_settle, self()),
    receive go -> ok after 5000 -> ok end,
    unregister(cse_test_slow_settle),
    settle(good(P), Req);
settle(P, Req) ->
    case why(P, Req) of
        ok ->
            #{<<"nonce">> := N} = auth(P),
            ets:insert(cse_test_x402, {N}),
            #{<<"success">> => true, <<"payer">> => from(P), <<"network">> => maps:get(<<"network">>, Req),
              <<"transaction">> => <<"0x", N/binary>>};
        Why -> #{<<"success">> => false, <<"errorReason">> => Why, <<"payer">> => from(P), <<"transaction">> => <<>>}
    end.

good(#{<<"payload">> := PL} = P) -> P#{<<"payload">> := PL#{<<"signature">> := <<"good">>}}.

why(#{<<"payload">> := #{<<"signature">> := S}} = P, Req)
  when S =:= <<"lost">>; S =:= <<"slow">>; S =:= <<"lost_once">>; S =:= <<"lost_then_refused">>; S =:= <<"late">> ->
    why(good(P), Req);
why(#{<<"payload">> := #{<<"signature">> := Sig}} = P, Req) ->
    #{<<"nonce">> := N, <<"value">> := V} = auth(P),
    if
        Sig =/= <<"good">> -> <<"invalid_exact_evm_payload_signature">>;
        V =/= map_get(<<"amount">>, Req) -> <<"invalid_exact_evm_payload_authorization_value">>;
        true ->
            case ets:member(cse_test_x402, N) of
                true -> <<"invalid_exact_evm_payload_authorization_nonce_used">>;
                false -> ok
            end
    end.

auth(#{<<"payload">> := #{<<"authorization">> := A}}) -> A.
from(P) -> maps:get(<<"from">>, auth(P)).
