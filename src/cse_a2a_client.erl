%% cse_a2a_client.erl
%% Buying from an A2A agent that sells with the A2A x402 extension (as eSE's
%% cse_a2a does): a buyer of this node (its cse_wallet) sends the order, pays
%% the task's x402.payment.required within its wallet, and gets the order.
%% A2A 1.0 (SendMessage, A2A-Version: 1.0).
%%
%%   buy(Buyer, Url, Order, Opts) -> Url: the agent's JSON-RPC endpoint; Order: the
%%   data part the seller asks for (eSE's: #{<<"sku">>, <<"qty">>})
%%     {ok, #{task_id, order (the artifact's data), receipts}}
%%     {busy, RetryAfterMs}                     the seller is busy: nothing paid
%%     {error, Why}                             nothing paid, unless Why says so:
%%       {paid_not_fulfilled, Receipts, Text}   paid, not delivered
%%       {outcome_unknown, Pending}             the payment was sent, its answer lost: the budget
%%                                              stays spent; Opts pending => Pending sends it again
%%
%% A requirement its wallet refuses is declined to the seller (payment-rejected).
%% Opts: http => fun(Url, Headers, Body) -> {ok, Status, Headers, Body} | {error, Why}.
-module(cse_a2a_client).

-export([buy/4]).

-define(ST, <<"x402.payment.status">>).

buy(Buyer, Url, Order, Opts) ->
    Http = maps:get(http, Opts, fun http/3),
    case maps:get(pending, Opts, undefined) of
        #{task_id := T, payload := P, hold := Hold} ->
            paid(send(Http, Url, payment(T, P)), T, P, Hold);
        undefined ->
            Msg = #{<<"messageId">> => id(), <<"role">> => <<"ROLE_USER">>, <<"parts">> => [#{<<"data">> => Order}]},
            case send(Http, Url, Msg) of
                {ok, #{<<"id">> := T} = Task} ->
                    case {state(Task), meta(Task)} of
                        {<<"TASK_STATE_INPUT_REQUIRED">>, #{?ST := <<"payment-required">>,
                                                            <<"x402.payment.required">> := Req}} ->
                            pay(Buyer, Http, Url, T, Req);
                        {<<"TASK_STATE_REJECTED">>, _} -> {error, {rejected, text(Task)}};
                        {St, _} -> {error, {unexpected, St, text(Task)}}
                    end;
                {error, _} = E -> E
            end
    end.

pay(Buyer, Http, Url, T, #{<<"accepts">> := Accepts} = Req) ->
    Outcome = case cse_wallet:choose(Buyer, Accepts) of
        {ok, Accepted} -> cse_wallet:pay(Buyer, Accepted, maps:get(<<"resource">>, Req, #{}));
        {error, _} = E -> E
    end,
    case Outcome of
        {ok, Payload, Hold} -> paid(send(Http, Url, payment(T, Payload)), T, Payload, Hold);
        {error, Why} ->
            %% declined: the seller's task ends
            _ = send(Http, Url, #{<<"messageId">> => id(), <<"role">> => <<"ROLE_USER">>, <<"taskId">> => T,
                                  <<"parts">> => [], <<"metadata">> => #{?ST => <<"payment-rejected">>}}),
            {error, Why}
    end;
pay(_, _, _, _, _) ->
    {error, payment_required_malformed}.

paid({ok, Task}, T, Payload, Hold) ->
    M = meta(Task),
    Receipts = maps:get(<<"x402.payment.receipts">>, M, []),
    case {state(Task), maps:get(?ST, M, undefined)} of
        {<<"TASK_STATE_COMPLETED">>, <<"payment-completed">>} ->
            ok = cse_wallet:commit(Hold, first(Receipts)),
            {ok, #{task_id => T, order => artifact(Task), receipts => Receipts}};
        {_, <<"payment-completed">>} ->
            ok = cse_wallet:commit(Hold, first(Receipts)),
            {error, {paid_not_fulfilled, Receipts, text(Task)}};
        {<<"TASK_STATE_INPUT_REQUIRED">>, _} ->
            ok = cse_wallet:refund(Hold),
            case M of
                #{<<"ese.retryAfterMs">> := Ms} -> {busy, Ms};
                _ -> {error, {payment_required_again, maps:get(<<"x402.payment.error">>, M, null)}}
            end;
        {<<"TASK_STATE_FAILED">>, _} ->
            ok = cse_wallet:refund(Hold),
            {error, {payment_failed, maps:get(<<"x402.payment.error">>, M, null), text(Task)}};
        {<<"TASK_STATE_REJECTED">>, _} ->
            ok = cse_wallet:refund(Hold),
            {error, {rejected, text(Task)}};
        {St, _} ->
            {error, {outcome_unknown, #{task_id => T, payload => Payload, hold => Hold, state => St}}}
    end;
paid({error, Why}, T, Payload, Hold) ->
    {error, {outcome_unknown, #{task_id => T, payload => Payload, hold => Hold, transport => Why}}}.

payment(T, Payload) ->
    #{<<"messageId">> => id(), <<"role">> => <<"ROLE_USER">>, <<"taskId">> => T, <<"parts">> => [],
      <<"metadata">> => #{?ST => <<"payment-submitted">>, <<"x402.payment.payload">> => Payload}}.

%% SendMessage: {ok, Task} | {error, Why}
send(Http, Url, Msg) ->
    Body = iolist_to_binary(json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => id(), <<"method">> => <<"SendMessage">>,
                                          <<"params">> => #{<<"message">> => Msg}})),
    H = #{<<"content-type">> => <<"application/json">>, <<"a2a-version">> => <<"1.0">>,
          <<"a2a-extensions">> => cse_a2a:extension()},
    case Http(Url, H, Body) of
        {ok, 200, _, B} ->
            case catch json:decode(B) of
                #{<<"result">> := #{<<"task">> := Task}} -> {ok, Task};
                #{<<"error">> := E} -> {error, {rpc, maps:get(<<"code">>, E, null), maps:get(<<"message">>, E, null)}};
                _ -> {error, answer_malformed}
            end;
        {ok, S, _, B} -> {error, {http, S, B}};
        {error, Why} -> {error, {unreachable, Why}}
    end.

state(#{<<"status">> := #{<<"state">> := S}}) -> S;
state(_) -> undefined.

meta(#{<<"status">> := #{<<"message">> := #{<<"metadata">> := #{} = M}}}) -> M;
meta(_) -> #{}.

text(#{<<"status">> := #{<<"message">> := #{<<"parts">> := Ps}}}) ->
    iolist_to_binary([T || #{<<"text">> := T} <- Ps]);
text(_) -> <<>>.

artifact(#{<<"artifacts">> := [#{<<"parts">> := [#{<<"data">> := D} | _]} | _]}) -> D;
artifact(_) -> null.

first([R | _]) -> R;
first(_) -> null.

id() -> binary:encode_hex(crypto:strong_rand_bytes(8), lowercase).

http(Url, Headers, Body) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    Hs = [{binary_to_list(K), binary_to_list(V)} || K := V <- maps:remove(<<"content-type">>, Headers)],
    case httpc:request(post, {binary_to_list(Url), Hs, "application/json", Body}, [{timeout, 60_000}],
                       [{body_format, binary}]) of
        {ok, {{_, S, _}, RH, RB}} ->
            {ok, S, maps:from_list([{list_to_binary(string:lowercase(K)), list_to_binary(V)} || {K, V} <- RH]), RB};
        {error, Why} -> {error, Why}
    end.
