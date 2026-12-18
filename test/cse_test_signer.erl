%% cse_test_signer.erl (test stand-in for a signer service): signs with <<"good">>,
%% which cse_test_facilitator accepts, a fresh nonce each time. Opts mode:
%% bad (a signature the facilitator refuses), tamper (pays another amount), down,
%% lost and slow (cse_test_facilitator's settlement that does not answer, or waits).
-module(cse_test_signer).
-behaviour(cse_signer).
-export([address/1, sign/3]).

address(#{address := A}) -> A.

sign(_A, _R, #{mode := down}) -> {error, unreachable};
sign(Accepted, Resource, #{address := From} = Opts) ->
    Value = case maps:get(mode, Opts, good) of
        tamper -> integer_to_binary(binary_to_integer(maps:get(<<"amount">>, Accepted)) + 1);
        _ -> maps:get(<<"amount">>, Accepted)
    end,
    Nonce = <<"0x", (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary>>,
    {ok, #{<<"x402Version">> => 2, <<"resource">> => Resource,
           <<"accepted">> => Accepted#{<<"amount">> => Value},
           <<"payload">> => #{<<"signature">> => case maps:get(mode, Opts, good) of
                                                     bad -> <<"bad">>; lost -> <<"lost">>; slow -> <<"slow">>;
                                                     lost_once -> <<"lost_once">>;
                                                     _ -> <<"good">>
                                                 end,
                              <<"authorization">> => #{<<"from">> => From, <<"to">> => maps:get(<<"payTo">>, Accepted),
                                                       <<"value">> => Value, <<"nonce">> => Nonce,
                                                       <<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>}}}}.
