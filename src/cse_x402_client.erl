%% cse_x402_client.erl
%% Buying over x402 (version 2, HTTP): a buyer of this node (its cse_wallet)
%% requests a resource; a 402 is paid within its wallet, and the request sent
%% again with the payment.
%%
%%   request(Buyer, Method, Url, Body, Opts) ->
%%     {ok, #{status, headers, body, paid, receipt}}    the seller's answer (paid => false: it was free)
%%     {busy, RetryAfterMs}                             the seller is busy: nothing was paid
%%     {error, Why}                                     nothing was paid, unless Why says so:
%%       {paid_not_fulfilled, Receipt, Body}            paid, the goods not delivered (a refund is the seller's)
%%       {outcome_unknown, Pending}                     the payment was sent, its answer lost (or the
%%                                                      seller is still settling it, or its settlement did
%%                                                      not answer): the
%%                                                      budget stays spent; send it again, unchanged,
%%                                                      with Opts pending => Pending (the seller gives
%%                                                      a payment's first outcome, the facilitator
%%                                                      settles a nonce once)
%%
%% Opts: http => fun(Method, Url, Headers, Body) -> {ok, Status, Headers, Body} | {error, Why}
%% (headers lowercase), default httpc; headers => #{...}, sent with both requests.
%% Body: a binary, or a map (sent as JSON).
-module(cse_x402_client).

-export([request/5]).

request(Buyer, Method, Url, Body0, Opts) ->
    Http = maps:get(http, Opts, fun http/4),
    Body = case Body0 of #{} -> iolist_to_binary(json:encode(Body0)); _ -> Body0 end,
    H0 = maps:merge(#{<<"content-type">> => <<"application/json">>}, maps:get(headers, Opts, #{})),
    case maps:get(pending, Opts, undefined) of
        #{payload := Payload, hold := Hold} ->
            paid(Http(Method, Url, H0#{<<"payment-signature">> => cse_x402:encode(Payload)}, Body), Payload, Hold, true);
        undefined ->
            case Http(Method, Url, H0, Body) of
                {ok, 402, H, B} -> pay(Buyer, required(H, B), Http, Method, Url, H0, Body);
                {ok, S, H, B} -> {ok, #{status => S, headers => H, body => json(B), paid => false, receipt => null}};
                {error, Why} -> {error, {unreachable, Why}}
            end
    end.

pay(_Buyer, none, _Http, _M, _Url, _H0, _Body) ->
    {error, no_payment_required_header};
pay(Buyer, #{<<"accepts">> := Accepts} = Req, Http, Method, Url, H0, Body) ->
    case cse_wallet:choose(Buyer, Accepts) of
        {ok, Accepted} ->
            case cse_wallet:pay(Buyer, Accepted, maps:get(<<"resource">>, Req, #{})) of
                {ok, Payload, Hold} ->
                    paid(Http(Method, Url, H0#{<<"payment-signature">> => cse_x402:encode(Payload)}, Body),
                         Payload, Hold);
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end;
pay(_, _, _, _, _, _, _) ->
    {error, payment_required_malformed}.

%% The seller's answer to a request with its payment.
paid(Ans, Payload, Hold) -> paid(Ans, Payload, Hold, false).

paid({ok, S, H, B}, _Payload, Hold, _Resent) when S >= 200, S < 300 ->
    Receipt = receipt(H),
    ok = cse_wallet:commit(Hold, Receipt),
    {ok, #{status => S, headers => H, body => json(B), paid => true, receipt => Receipt}};
paid({ok, 429, _H, _B}, Payload, Hold, true) ->
    %% resent: its first sending may still be settling
    {error, {outcome_unknown, #{payload => Payload, hold => Hold, status => 429}}};
paid({ok, 429, H, _B}, _Payload, Hold, false) ->
    ok = cse_wallet:refund(Hold),
    {busy, 1000 * case catch binary_to_integer(maps:get(<<"retry-after">>, H, <<"1">>)) of
                      N when is_integer(N) -> N;
                      _ -> 1
                  end};
paid({ok, S, H, B}, Payload, Hold, _Resent) when S >= 500 ->
    case receipt(H) of
        #{<<"success">> := true} = R -> ok = cse_wallet:commit(Hold, R), {error, {paid_not_fulfilled, R, json(B)}};
        _ -> {error, {outcome_unknown, #{payload => Payload, hold => Hold, status => S}}}
    end;
paid({ok, 409, _H, B} = Ans, Payload, Hold, _Resent) ->
    case json(B) of
        %% the first sending of this payment is still being settled: not refunded
        #{<<"code">> := <<"in_progress">>} ->
            {error, {outcome_unknown, #{payload => Payload, hold => Hold, status => 409}}};
        _ -> not_paid(Ans, Hold)
    end;
paid({ok, _S, _H, _B} = Ans, _Payload, Hold, _Resent) ->
    not_paid(Ans, Hold);
paid({error, Why}, Payload, Hold, _Resent) ->
    {error, {outcome_unknown, #{payload => Payload, hold => Hold, transport => Why}}}.

not_paid({ok, S, H, B}, Hold) ->
    %% 402 again, 409 sold out, 400: the seller did not settle it
    ok = cse_wallet:refund(Hold),
    Why = case S of
        402 -> case required(H, B) of #{<<"error">> := E} -> E; _ -> json(B) end;
        _ -> json(B)
    end,
    {error, {not_paid, S, Why}}.

required(H, B) ->
    case maps:get(<<"payment-required">>, H, undefined) of
        undefined -> case json(B) of #{<<"accepts">> := _} = R -> R; _ -> none end;
        V -> case catch cse_x402:decode(V) of #{} = R -> R; _ -> none end
    end.

receipt(H) ->
    case catch cse_x402:decode(maps:get(<<"payment-response">>, H, <<>>)) of
        #{} = R -> R;
        _ -> null
    end.

json(B) when is_binary(B) ->
    case catch json:decode(B) of
        {'EXIT', _} -> B;
        D -> D
    end;
json(B) -> B.

%% httpc, its headers lowercase binaries both ways
http(Method, Url, Headers, Body) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    Hs = [{binary_to_list(K), binary_to_list(V)} || K := V <- maps:remove(<<"content-type">>, Headers)],
    Req = case Method of
        <<"GET">> -> {binary_to_list(Url), Hs};
        _ -> {binary_to_list(Url), Hs, "application/json", Body}
    end,
    M = list_to_atom(string:lowercase(binary_to_list(Method))),
    case httpc:request(M, Req, [{timeout, 60_000}], [{body_format, binary}]) of
        {ok, {{_, S, _}, RH, RB}} ->
            {ok, S, maps:from_list([{list_to_binary(string:lowercase(K)), list_to_binary(V)} || {K, V} <- RH]), RB};
        {error, Why} -> {error, Why}
    end.
