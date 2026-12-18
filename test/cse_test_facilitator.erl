%% cse_test_facilitator.erl (test stand-in for an x402 facilitator): a payment
%% is valid when its signature is <<"good">>, its amount is the requirement's,
%% and its nonce was never settled; settling it records the nonce (ets cse_test_x402).
%% The signature <<"lost">>: a settlement that does not answer; <<"slow">>: one held
%% until the process registered as cse_test_slow_settle gets go.
-module(cse_test_facilitator).
-export([verify/2, settle/2]).

verify(P, Req) ->
    case why(P, Req) of
        ok -> #{<<"isValid">> => true, <<"payer">> => from(P)};
        Why -> #{<<"isValid">> => false, <<"invalidReason">> => Why, <<"payer">> => from(P)}
    end.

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
