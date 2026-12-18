%% cse_test_typed_httpd.erl (test stand-in for a typed-data signer, an inets httpd module):
%% POST /typed_data answers a made-up signature and keeps the request (ets cse_test_typed);
%% a request without the Bearer token "t" is refused.
-module(cse_test_typed_httpd).
-export([do/1]).
-include_lib("inets/include/httpd.hrl").

do(#mod{request_uri = "/typed_data", parsed_header = H, entity_body = Body}) ->
    {Code, Out} = case proplists:get_value("authorization", H) of
        "Bearer t" ->
            ets:insert(cse_test_typed, {request, json:decode(list_to_binary(Body))}),
            {200, #{<<"signature">> => <<"0x", (binary:encode_hex(crypto:hash(sha256, Body), lowercase))/binary>>}};
        _ -> {401, #{<<"error">> => <<"unauthorized">>}}
    end,
    B = binary_to_list(iolist_to_binary(json:encode(Out))),
    {proceed, [{response, {response, [{code, Code}, {content_type, "application/json"},
                                      {content_length, integer_to_list(length(B))}], B}}]}.
