%% cse_signer_http.erl
%% A signer service over HTTP (cse_signer): the key stays in the service.
%% Opts: #{url, address, token (optional, a Bearer token), timeout_ms (10000)}.
%%
%%   POST <url> {"x402Version": 2, "accepted": PaymentRequirements, "resource": Resource}
%%   -> 200 and the PaymentPayload; any other answer is a refusal (its body the reason)
%%
%% The service applies its own limits besides the wallet's, as eagent's x402
%% example wallet does.
-module(cse_signer_http).
-behaviour(cse_signer).

-export([address/1, sign/3]).

address(#{address := A}) -> A.

sign(Accepted, Resource, #{url := Url} = Opts) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    Body = iolist_to_binary(json:encode(#{<<"x402Version">> => 2, <<"accepted">> => Accepted,
                                          <<"resource">> => Resource})),
    Headers = case maps:get(token, Opts, undefined) of
        undefined -> [];
        T -> [{"authorization", "Bearer " ++ binary_to_list(T)}]
    end,
    case httpc:request(post, {binary_to_list(Url), Headers, "application/json", Body},
                       [{timeout, maps:get(timeout_ms, Opts, 10_000)}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Resp}} ->
            case catch json:decode(Resp) of
                #{} = P -> {ok, P};
                _ -> {error, signer_answer_not_json}
            end;
        {ok, {{_, Code, _}, _, Resp}} -> {error, {signer_refused, Code, Resp}};
        {error, Why} -> {error, {signer_unreachable, Why}}
    end.
