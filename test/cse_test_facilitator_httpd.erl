%% cse_test_facilitator_httpd.erl (test stand-in for an x402 facilitator served over HTTP,
%% an inets httpd module): POST /verify and /settle answered by cse_test_facilitator after a
%% delay (persistent_term {cse_test_facilitator, delay_ms}), as a real one over a network.
-module(cse_test_facilitator_httpd).
-export([do/1]).
-include_lib("inets/include/httpd.hrl").

do(#mod{request_uri = Uri, entity_body = Body}) ->
    timer:sleep(persistent_term:get({cse_test_facilitator, delay_ms}, 0)),
    #{<<"paymentPayload">> := P, <<"paymentRequirements">> := R} = json:decode(list_to_binary(Body)),
    Out = case Uri of
        "/verify" -> cse_test_facilitator:verify(P, R);
        "/settle" -> cse_test_facilitator:settle(P, R)
    end,
    B = binary_to_list(iolist_to_binary(json:encode(Out))),
    {proceed, [{response, {response, [{code, 200}, {content_type, "application/json"},
                                      {content_length, integer_to_list(length(B))}], B}}]}.
