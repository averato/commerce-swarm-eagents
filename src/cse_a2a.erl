%% cse_a2a.erl
%% Selling to agents over A2A (the Agent2Agent protocol, JSON-RPC binding),
%% paid with x402: the A2A x402 extension (https://github.com/google-a2a/a2a-x402/v0.1,
%% as x402 version 2's A2A transport specifies it). The desk is one A2A agent
%% whose skills are the products sold over x402 (protocols has x402):
%%
%%   GET  /.well-known/agent-card.json   its Agent Card, the extension declared (required)
%%   POST /a2a                           JSON-RPC 2.0: SendMessage, GetTask (A2A 1.0),
%%                                       or message/send, tasks/get (A2A 0.3)
%%
%% A purchase is a task:
%%   1. the buyer sends a message with a data part {"sku", "qty"}: a task in
%%      input-required, its status message's metadata x402.payment.status
%%      "payment-required" and x402.payment.required (x402's PaymentRequired);
%%   2. the buyer sends a message with that taskId, x402.payment.status
%%      "payment-submitted" and x402.payment.payload (a PaymentPayload): the
%%      order goes through the desk as over HTTP (cse_x402:purchase/3), and the
%%      task is completed with "payment-completed", x402.payment.receipts and the
%%      order as its artifact; or failed with "payment-failed" and
%%      x402.payment.error (INVALID_PAYMENT, INSUFFICIENT_FUNDS, EXPIRED_PAYMENT);
%%      or input-required again with fresh requirements when the price changed or
%%      the desk is busy (metadata ese.retryAfterMs); or rejected when sold out.
%%   A first message that carries both the order and its payment does both at once.
%%   "payment-rejected" from the buyer ends the task (failed).
%%
%% A task decides its payment once: a second payment message for it gets the
%% task as it is. Its shapes follow the request: with the header A2A-Version:
%% 1.0, A2A 1.0's (TASK_STATE_INPUT_REQUIRED, ROLE_AGENT, a result {"task"});
%% without, A2A 0.3's (input-required, kind). Tasks are kept in memory
%% (cse_sales' table) for its order_ttl_s.
%%
%% No token: the payment is the buyer's credential. handle/1 is the logic, as
%% cse_x402's; cse_x402_httpd serves both.
-module(cse_a2a).

-export([handle/1, card/0, extension/0]).

-define(EXT, <<"https://github.com/google-a2a/a2a-x402/v0.1">>).
-define(TASKS, cse_a2a_tasks).          %% {TaskId, State, Task, AtMs}
-define(ST, <<"x402.payment.status">>).

extension() -> ?EXT.

%% Req: #{method, path, headers (lowercase names), body} -> {HttpCode, Headers, Body}
handle(#{method := <<"GET">>, path := <<"/.well-known/agent-card.json">>}) ->
    {200, #{}, card()};
handle(#{method := <<"POST">>, path := P, headers := H, body := Raw} = Req) when P =:= <<"/a2a">>; P =:= <<"/a2a/">> ->
    V = version(H),
    Ext = case binary:match(<<(maps:get(<<"a2a-extensions">>, H, <<>>))/binary, " ",
                              (maps:get(<<"x-a2a-extensions">>, H, <<>>))/binary>>, ?EXT) of
        nomatch -> #{};
        _ -> #{<<"a2a-extensions">> => ?EXT, <<"x-a2a-extensions">> => ?EXT}
    end,
    {200, Ext, rpc(catch json:decode(Raw), V, Req)};
handle(_) ->
    {404, #{}, #{error => <<"not found">>}}.

version(H) ->
    case string:trim(maps:get(<<"a2a-version">>, H, <<>>)) of
        V when V =:= <<"1.0">>; V =:= <<"1">> -> v1;
        <<>> -> v03;
        <<"0.3", _/binary>> -> v03;
        _ -> unsupported
    end.

rpc(#{<<"jsonrpc">> := <<"2.0">>, <<"method">> := M} = Rpc, V, Req) ->
    Id = maps:get(<<"id">>, Rpc, null),
    Params = case maps:get(<<"params">>, Rpc, #{}) of P when is_map(P) -> P; _ -> #{} end,
    Res = case V of
        unsupported -> {error, -32009, <<"A2A version not supported: send A2A-Version: 1.0, or none for 0.3">>};
        _ -> try call(method(M), Params, V, Req)
             catch throw:{reply, _, #{error := Why}} -> {error, -32602, <<"Invalid parameters: ", Why/binary>>}
             end
    end,
    case Res of
        {ok, R} -> #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => R};
        {error, C, Msg} -> #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id,
                             <<"error">> => #{<<"code">> => C, <<"message">> => Msg}}
    end;
rpc(#{}, _, _) ->
    #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => null, <<"error">> => #{<<"code">> => -32600, <<"message">> => <<"Invalid Request">>}};
rpc(_, _, _) ->
    #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => null, <<"error">> => #{<<"code">> => -32700, <<"message">> => <<"Parse error">>}}.

method(M) when M =:= <<"SendMessage">>; M =:= <<"message/send">> -> send;
method(M) when M =:= <<"GetTask">>; M =:= <<"tasks/get">> -> get;
method(M) when M =:= <<"SendStreamingMessage">>; M =:= <<"message/stream">>;
               M =:= <<"SubscribeToTask">>; M =:= <<"tasks/resubscribe">> -> streaming;
method(_) -> unknown.

call(send, #{<<"message">> := #{} = Msg}, V, Req) ->
    Meta = case maps:get(<<"metadata">>, Msg, #{}) of #{} = M -> M; _ -> #{} end,
    case maps:get(<<"taskId">>, Msg, null) of
        T when is_binary(T), T =/= <<>> -> continue(T, Meta, V, Req);
        _ -> start(Msg, Meta, V, Req)
    end;
call(send, _, _, _) ->
    {error, -32602, <<"Invalid parameters: message is required">>};
call(get, #{<<"id">> := T}, V, _Req) when is_binary(T) ->
    case ets:lookup(?TASKS, T) of
        [{_, St, Task, _}] -> {ok, task(view(St, Task), V, get)};
        [] -> {error, -32001, <<"Task not found">>}
    end;
call(get, _, _, _) ->
    {error, -32602, <<"Invalid parameters: id is required">>};
call(streaming, _, _, _) ->
    {error, -32004, <<"Streaming is not supported by this agent">>};
call(unknown, _, _, _) ->
    {error, -32601, <<"Method not found">>}.

%% -- the task ---------------------------------------------------------------------------

%% A new purchase: the order from its data part; paid at once when its payment came with it.
start(Msg, Meta, V, Req) ->
    case order(maps:get(<<"parts">>, Msg, [])) of
        {Sku, Q} ->
            Prod = cse_x402:sold(Sku),
            Id = <<"ese-task-", (binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))/binary>>,
            Ctx = case maps:get(<<"contextId">>, Msg, null) of C when is_binary(C), C =/= <<>> -> C; _ -> Id end,
            T0 = #{id => Id, ctx => Ctx, sku => maps:get(product, Prod), qty => Q},
            %% sold out only when no node selling it has any (sales_nodes), not this one's slice
            case cse_sales:available(maps:get(product, Prod)) of
                false ->
                    %% sold out: no payment asked for
                    T = outcome({error, sold_out}, T0, Prod),
                    ets:insert(?TASKS, {Id, rejected, T, now_ms()}),
                    {ok, task(T, V, send)};
                _ ->
                    T = required(T0, Prod, <<"payment is required">>, #{}),
                    ets:insert(?TASKS, {Id, input_required, T, now_ms()}),
                    case Meta of
                        #{?ST := <<"payment-submitted">>} -> continue(Id, Meta, V, Req);
                        _ -> {ok, task(T, V, send)}
                    end
            end;
        none ->
            {error, -32602, <<"Invalid parameters: send a data part {\"sku\", \"qty\"} (qty a whole number >= 1)">>}
    end.

%% A message for a task waiting for its payment: decided once.
continue(Id, Meta, V, Req) ->
    case claim(Id) of
        not_found -> {error, -32001, <<"Task not found">>};
        {decided, St, T} -> {ok, task(view(St, T), V, send)};
        {ok, T} ->
            try decide(T, Meta, Req) of
                T1 ->
                    ets:insert(?TASKS, {Id, maps:get(state, T1), T1, now_ms()}),
                    {ok, task(T1, V, send)}
            catch C:E:St ->
                %% nothing decided: the task waits for its payment again
                ets:insert(?TASKS, {Id, input_required, T, now_ms()}),
                erlang:raise(C, E, St)
            end
    end.

decide(#{sku := Sku, qty := Q} = T, Meta, Req) ->
    case Meta of
        #{?ST := <<"payment-submitted">>, <<"x402.payment.payload">> := #{} = Payload} ->
            Prod = cse_x402:sold(Sku),
            outcome(cse_x402:purchase(Prod, Q, Payload, #{request => Req, protocol => <<"a2a">>}), T, Prod);
        #{?ST := <<"payment-rejected">>} ->
            T#{state => failed, x402 => <<"payment-rejected">>, text => <<"The buyer rejected the payment.">>,
               meta => #{}};
        _ ->
            (required(T, cse_x402:sold(Sku), <<"payment is required">>, #{}))#{
                text => <<"Send x402.payment.status \"payment-submitted\" with x402.payment.payload.">>}
    end.

%% The task from input_required to working, atomically: one payment decides it.
claim(Id) ->
    case ets:select_replace(?TASKS, [{{Id, input_required, '$1', '$2'}, [], [{{{const, Id}, working, '$1', '$2'}}]}]) of
        1 -> [{_, _, T, _}] = ets:lookup(?TASKS, Id), {ok, T};
        0 ->
            case ets:lookup(?TASKS, Id) of
                [{_, St, T, _}] -> {decided, St, T};
                [] -> not_found
            end
    end.

%% A task as it is: one whose payment is being settled (working) is shown so, never
%% as the payment-required it was stored with: its buyer must not take it for unpaid.
view(working, T) ->
    T#{state => working, x402 => <<"payment-submitted">>, meta => #{},
       text => <<"The payment is being settled.">>};
view(_, T) -> T.

outcome({ok, #{receipt := R} = Sale}, T, _Prod) ->
    S = cse_x402:sale(Sale),
    T#{state => completed, x402 => <<"payment-completed">>, meta => #{<<"x402.payment.receipts">> => [R]},
       text => iolist_to_binary(io_lib:format("Paid. Order ~s: ~b x ~s.", [maps:get(order_id, S), maps:get(qty, S),
                                                                           maps:get(sku, S)])),
       artifact => S};
outcome({busy, Ms}, T, Prod) ->
    required(T, Prod, <<"busy">>, #{<<"ese.retryAfterMs">> => Ms});
outcome({error, Why}, T, Prod) when Why =:= mismatch; Why =:= invalid_payload; Why =:= [price_changed] ->
    (required(T, Prod, <<"the payment does not pay this order at its current price">>,
              #{<<"x402.payment.error">> => <<"INVALID_PAYMENT">>}));
outcome({error, {invalid_payment, Why}}, T, _Prod) ->
    failed(T, Why, #{});
outcome({error, {payment_failed, Why}}, T, _Prod) ->
    failed(T, Why, #{<<"x402.payment.receipts">> =>
                         [#{<<"success">> => false, <<"errorReason">> => cse_x402:reason(Why), <<"transaction">> => <<>>,
                            <<"network">> => cse_x402:cfg(network)}]});
outcome({error, {payment_outcome_unknown, #{order := Order}}}, T, _Prod) ->
    %% it may have been paid: not failed, not to be paid again; kept for reconciliation
    T#{state => working, x402 => <<"payment-submitted">>, meta => #{<<"ese.order">> => Order},
       text => <<"The payment's settlement did not answer: the order is kept until it is reconciled.">>};
outcome({error, {paid_not_fulfilled, #{receipt := R} = Sale}}, T, _Prod) ->
    T#{state => failed, x402 => <<"payment-completed">>, meta => #{<<"x402.payment.receipts">> => [R]},
       text => <<"Paid, but the goods could not be delivered: the payment will be refunded.">>,
       artifact => (cse_x402:sale(Sale))#{refund_due => true}};
outcome({error, Why}, T, _Prod) ->
    T#{state => rejected, x402 => <<"payment-failed">>, meta => #{<<"x402.payment.error">> => <<"SERVER_ERROR">>},
       text => case Why of
                   sold_out -> <<"Sold out: nothing was paid.">>;
                   buyer_quota -> <<"This buyer's quota of the product is used up: nothing was paid.">>;
                   _ -> <<"Not sold (", (cse_x402:reason(Why))/binary, "): nothing was paid.">>
               end}.

required(T, Prod, Error, Meta) ->
    T#{state => input_required, x402 => <<"payment-required">>,
       meta => Meta#{<<"x402.payment.required">> => cse_x402:payment_required(Prod, maps:get(qty, T), Error)},
       text => case Error of
                   <<"busy">> -> <<"Busy: send the same payment again shortly.">>;
                   _ -> <<"Payment is required: see x402.payment.required.">>
               end}.

failed(T, Why, Meta) ->
    T#{state => failed, x402 => <<"payment-failed">>, meta => Meta#{<<"x402.payment.error">> => code(Why)},
       text => <<"The payment failed: ", (cse_x402:reason(Why))/binary>>}.

code(Why) ->
    W = string:lowercase(cse_x402:reason(Why)),
    case {binary:match(W, <<"insufficient">>), binary:match(W, [<<"valid_before">>, <<"expired">>])} of
        {{_, _}, _} -> <<"INSUFFICIENT_FUNDS">>;
        {_, {_, _}} -> <<"EXPIRED_PAYMENT">>;
        _ -> <<"INVALID_PAYMENT">>
    end.

%% The order a message's parts ask for: a data part (or a text part that is JSON).
order(Parts) when is_list(Parts) ->
    Found = [D || P <- Parts, D <- [data(P)], is_map(D)],
    case Found of
        [#{<<"qty">> := Q} = D | _] when is_integer(Q), Q > 0 ->
            {maps:get(<<"sku">>, D, maps:get(<<"product">>, D, undefined)), Q};
        _ -> none
    end;
order(_) -> none.

data(#{<<"data">> := #{} = D}) -> D;
data(#{<<"text">> := T}) when is_binary(T) ->
    case catch json:decode(T) of #{} = D -> D; _ -> none end;
data(_) -> none.

%% -- A2A's shapes, 1.0 or 0.3 -------------------------------------------------------------

task(#{id := Id, ctx := Ctx, state := St, x402 := X, meta := Meta, text := Text} = T, V, How) ->
    Msg = kind(V, message, #{<<"messageId">> => <<Id/binary, "-", X/binary>>, <<"contextId">> => Ctx,
                             <<"taskId">> => Id, <<"role">> => role(V),
                             <<"parts">> => [part(V, text, Text)], <<"metadata">> => Meta#{?ST => X}}),
    Task0 = kind(V, task, #{<<"id">> => Id, <<"contextId">> => Ctx,
                            <<"status">> => #{<<"state">> => state(V, St), <<"message">> => Msg,
                                              <<"timestamp">> => iso()}}),
    Task = case T of
        #{artifact := A} -> Task0#{<<"artifacts">> => [#{<<"artifactId">> => <<"order">>, <<"name">> => <<"order">>,
                                                         <<"parts">> => [part(V, data, A)]}]};
        _ -> Task0
    end,
    case {V, How} of
        {v1, send} -> #{<<"task">> => Task};
        _ -> Task
    end.

kind(v1, _, M) -> M;
kind(v03, K, M) -> M#{<<"kind">> => atom_to_binary(K)}.

role(v1) -> <<"ROLE_AGENT">>;
role(v03) -> <<"agent">>.

part(v1, text, T) -> #{<<"text">> => T, <<"mediaType">> => <<"text/plain">>};
part(v1, data, D) -> #{<<"data">> => D, <<"mediaType">> => <<"application/json">>};
part(v03, text, T) -> #{<<"kind">> => <<"text">>, <<"text">> => T};
part(v03, data, D) -> #{<<"kind">> => <<"data">>, <<"data">> => D}.

state(v1, S) -> <<"TASK_STATE_", (string:uppercase(atom_to_binary(S)))/binary>>;
state(v03, S) -> binary:replace(atom_to_binary(S), <<"_">>, <<"-">>).

%% -- the Agent Card ------------------------------------------------------------------------

card() ->
    Url = iolist_to_binary([cse_x402:cfg(resource_base), "/a2a"]),
    {ok, Vsn} = application:get_key(ese, vsn),
    #{<<"name">> => <<"eSE sales desk">>,
      <<"description">> => <<"Sells products to agents, paid with x402 (A2A x402 extension). Send a data part "
                             "{\"sku\", \"qty\"}; the task asks for the payment (x402.payment.required).">>,
      <<"version">> => list_to_binary(Vsn),
      <<"supportedInterfaces">> => [#{<<"url">> => Url, <<"protocolBinding">> => <<"JSONRPC">>,
                                      <<"protocolVersion">> => <<"1.0">>}],
      %% A2A 0.3's fields, for its clients
      <<"url">> => Url, <<"preferredTransport">> => <<"JSONRPC">>, <<"protocolVersion">> => <<"0.3.0">>,
      <<"capabilities">> => #{<<"streaming">> => false, <<"pushNotifications">> => false,
                              <<"extensions">> => [#{<<"uri">> => ?EXT, <<"required">> => true,
                                                     <<"description">> => <<"Supports payments using the x402 protocol "
                                                                            "for on-chain settlement.">>}]},
      <<"defaultInputModes">> => [<<"application/json">>, <<"text/plain">>],
      <<"defaultOutputModes">> => [<<"application/json">>, <<"text/plain">>],
      <<"skills">> => [skill(P) || P <- cse_x402:sold()]}.

skill(#{product := Sku, price := Price, decimals := D} = P) ->
    Name = maps:get(name, P, Sku),
    #{<<"id">> => Sku, <<"name">> => Name,
      <<"description">> => iolist_to_binary(io_lib:format("Buy ~s at ~s ~s each: {\"sku\": \"~s\", \"qty\": n}",
                                                          [Name, float_to_binary(Price / math:pow(10, D), [{decimals, D}, compact]),
                                                           maps:get(currency, P, <<"USDC">>), Sku])),
      <<"tags">> => [<<"sale">>, <<"x402">>]}.

iso() -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{unit, second}, {offset, "Z"}])).

now_ms() -> erlang:system_time(millisecond).
