%% cse_sales.erl
%% The sales desk: the front of a product company's server where the orders
%% of a peak arrive, before any of them reaches a seller (cse_sales_entity).
%%
%% Products. add_product/1 splits a product's stock over N sellers (each an
%% eSE entity with its own owner, spread over the partitions), and gives them
%% a cluster manager, so the product's figures come up as one aggregate.
%% With eagent owners on, each seller and the product get their eagent.
%%
%% An order, buy/2, runs in the caller's own process (the HTTP request's):
%% there is no queue in front of the sellers, and no process all orders pass
%% through. In order:
%%   1. admission: at most max_in_flight orders at once on this node, and at
%%      most buyer_rate_per_s per buyer; beyond, {busy, RetryAfterMs} at once,
%%      which a protocol answers 429 with Retry-After: a peak is shed at the
%%      door, cheaply, and never queues up behind the sellers;
%%   2. the protocol's own check (an x402 payment verified), when given, unless
%%      every seller of the product is known to be empty: sold_out at once;
%%   3. the buyer's quota of the product (max_per_buyer), counted over all its
%%      sellers;
%%   4. holds: the order goes to the seller its id hashes to, which holds what
%%      it can of it, and to the next ones for the rest (an order larger than
%%      one seller's allotment is gathered from several, all or none); a seller
%%      known to be empty is skipped, and when every one is, the order is
%%      sold_out without asking any;
%%   5. payment, the protocol's (an x402 settlement, ...);
%%   6. confirm (the holds become a sale), or release (they go back to stock).
%% Every step on a seller is a command through its owner and the Safety
%% Validator (cse_sales_rules): the desk cannot oversell, whatever it asks.
%%
%% An order id gives one outcome: a sale is kept (order_ttl_s) and a repeated
%% order gets it again, with no second effect; one still running answers
%% in_progress. An order that failed is forgotten, so it may be tried again.
%% A payment taken for a hold that could not be confirmed (it expired, the
%% seller was put in safe hold) is kept as paid_not_fulfilled, never charged
%% twice, counted (refunds_due) and reported as an event, for a refund.
%%
%% Without a protocol of its own the caller can do the steps itself:
%% reserve/1, then confirm/2 or release/1 (an external checkout).
%%
%% With a durable store (app env store_dir), the desk keeps there too:
%%   - its products (sales-products.dets): with restore_on_start a node started
%%     again sells them as before (the keepers bring back their sellers, the
%%     desk its products and their managers);
%%   - its orders, held and final (cse_sales_orders_N.dets, 16 files by the
%%     order's hash): a paid order's outcome is given again after a restart,
%%     and a held one can still be confirmed or released;
%%   - the buyers' quotas (sales-quotas.dets).
%% Only the per-second rates are memory. Each write costs: measured in
%% tools/bench_sales.sh's durable scenario.
%%
%% Settings: the app env `sales` (a map), or start_link/1's map:
%%   max_in_flight (10000), buyer_rate_per_s (20), retry_after_ms (1000),
%%   order_ttl_s (3600), command_timeout_ms (5000), reconcile_every_s (10),
%%   refund_with (a module that pays refunds back, refund/1, as cse_x402; none by default).
%% A seller's hold expires on the simulation clock: run it in realtime mode
%% (ese_run:start_clock(#{run_id, mode => realtime, step_ns => 1 s})).
-module(cse_sales).
-behaviour(gen_server).

-export([start_link/0, start_link/1, add_product/1, product/1, products/0, quote/2, available/1, set_price/2, restock/2]).
-export([remote_outcome/3, expire_holds/1]).
-export([stock_event/2, stock_report/1]).
-export([sales_feed/2]).
-export([buy/2, buy_lines/2, reserve/1, confirm/2, release/1, order/1, stats/0, seller_report/2, unsettled/0,
         reconcile/2, refunds/0, refunded/2, owe_refund/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(PRODUCTS, cse_sales_products).   %% {Product, #{sellers (tuple), mgr, price, ...}}
-define(ORDERS, cse_sales_orders).       %% {Order, pending | {held, Res} | {done, Result}, AtMs}
-define(QUOTA, cse_sales_quota).         %% {{Product, Buyer}, Qty}
-define(RATE, cse_sales_rate).           %% {{Buyer, Second}, N}
-define(EMPTY, cse_sales_empty).
-define(PEER_AVAIL, cse_sales_peer_avail).   %% {{Node, Product}, Available}: the peers' gossip         %% {SellerId}: no stock at its last report
-define(CFG, {?MODULE, cfg}).
-define(QUOTA_KEPT, cse_sales_quotas_kept).
-define(EVERY, (max(1, cfg(reconcile_every_s)))).   %% seconds between reconciliation rounds
-define(DURABLE, (persistent_term:get({?MODULE, durable}, false))).
-define(CTR, {?MODULE, counters}).
-define(C, [in_flight, admitted, shed, sales, sold_qty, sold_out, failed, refunds_due, unsettled, reconciled,
            refunds_paid]).
-define(STOCK_EVENTS, cse_sales_stock_events).  %% {{Product, Ref}, Result, AtMs}: applied once
-define(STOCK_EVENTS_KEPT, cse_sales_stock_events_kept).
-define(REFUNDS, cse_sales_refunds).    %% {Order, Refund}: ets, and dets when durable
-define(REFUNDS_KEPT, cse_sales_refunds_kept).
-define(FEED, cse_sales_feed).          %% {Seq, Entry}: the sales and refunds, in order (sales_feed/2)
-define(FEED_SEQ, cse_sales_feed_seq).  %% {seq, Last}: the last seq given, never given again
-define(FEED_KEPT, cse_sales_feed_kept).
-define(S, 1_000_000_000).

%% -- products ---------------------------------------------------------------------

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% Spec: #{product, stock, price (in the currency's smallest unit), and optionally
%% sellers (default 8), name, min_price, max_price, max_per_buyer, stock_min,
%% currency (USDC), decimals (6), protocols ([direct]; x402 to sell over x402)}.
%% Sellers that already run (restored from the store) are kept as they are.
add_product(#{product := P, stock := Stock, price := Price} = Spec) when is_binary(P), is_integer(Stock),
                                                                        Stock >= 0, is_integer(Price), Price > 0 ->
    gen_server:call(?MODULE, {add_product, Spec}, 60_000).

product(P) ->
    case ets:lookup(?PRODUCTS, P) of
        [{_, Prod}] -> {ok, Prod};
        [] -> {error, unknown_product}
    end.

products() -> [Prod || {_, Prod} <- ets:tab2list(?PRODUCTS)].

%% A held order's product: after a restart without restore_on_start it may not be
%% registered again (yet); its orders are still confirmed or released by their holds.
product_or_none(P) ->
    case product(P) of
        {ok, Prod} -> Prod;
        _ -> #{product => P, mgr => <<P/binary, "-sellers">>, max_per_buyer => undefined}
    end.

%% What Qty of a product costs now, and whether any seller has stock.
quote(P, Qty) ->
    case product(P) of
        {ok, #{price := Price, sellers := Ss} = Prod} ->
            {ok, (maps:with([product, name, currency, decimals], Prod))#{
                   qty => Qty, price => Price, total => Price * Qty,
                   available => lists:any(fun(S) -> not ets:member(?EMPTY, S) end, tuple_to_list(Ss))}};
        E -> E
    end.

%% A new price for every seller of the product; each seller's rules decide
%% (its floor, ceiling and largest step). All or none: a seller that refuses
%% puts the others back at the old price.
set_price(P, Price) when is_integer(Price) ->
    gen_server:call(?MODULE, {set_price, P, Price}, 60_000).

%% Goods arrived: spread over the product's sellers.
restock(P, Qty) when is_integer(Qty), Qty > 0 ->
    case product(P) of
        {ok, #{sellers := Ss} = Prod} ->
            N = tuple_size(Ss),
            Key = unique(<<"restock">>),
            Rs = [case Q of
                      0 -> {accepted, #{}};
                      _ -> cmd(Prod, S, restock, #{qty => Q}, <<Key/binary, "/", S/binary>>)
                  end || {S, Q} <- lists:zip(tuple_to_list(Ss), split(Qty, N))],
            [ets:delete(?EMPTY, S) || S <- tuple_to_list(Ss)],
            case [R || {St, #{reason_codes := R}} <- Rs, St =/= accepted] of
                [] -> ok;
                Refused -> {error, lists:usort(lists:append(Refused))}
            end;
        E -> E
    end.

%% -- orders -----------------------------------------------------------------------

%% Order: #{order (its id), product, qty, buyer, and price (the price the buyer
%% was quoted; default the current one), rate_key (whom the per-buyer rate counts;
%% default the buyer: a protocol whose buyer is not yet verified at admission gives
%% its peer), up_to (true: as many as can be held, at least one, the reservation's qty
%% and total what was held; for a payment of up to a ceiling, x402's upto)}. Steps: #{check => fun() -> ok |
%% {error, Why}, pay => fun(Reservation) -> {ok, Receipt} | {error, Why} | {unknown, Why}}:
%% {unknown, Why} for a payment that may have gone through (its settlement did not
%% answer): the order is then {error, {payment_outcome_unknown, Sale}}, kept for
%% reconciliation (counted as unsettled), never released or charged again;
%% {unknown, Why, {M, F, A}} also says how to settle the question: apply(M, F, A)
%% -> {paid, Receipt} | not_paid | unknown, tried every 10 s (reconcile/2).
%% -> {ok, Sale} | {busy, RetryAfterMs} | {error, Why}
buy(#{order := Id, buyer := _} = Order, Steps) ->
    %% an order known already is answered before admission: a resent one still running is
    %% in_progress, never busy (its buyer must not take it for unpaid)
    case ets:lookup(?ORDERS, Id) of
        [{_, {done, Result}, _}] -> Result;
        [{_, {unsettled, Res}, _}] -> unsettled_result(Res);
        [{_, _, _}] -> {error, in_progress};
        [] -> admitted(Order, Steps)
    end.

admitted(#{order := Id, buyer := B} = Order, Steps) ->
    case admit(maps:get(rate_key, Order, B)) of
        ok ->
            try
                case ets:lookup(?ORDERS, Id) of
                    [{_, {done, Result}, _}] -> Result;
                    [{_, {unsettled, Res}, _}] -> unsettled_result(Res);
                    [{_, _, _}] -> {error, in_progress};
                    [] ->
                        case {available_anywhere(maps:get(product, Order)),
                              cse_drop:gate(maps:get(product, Order), B, maps:get(qty, Order))} of
                            {false, _} ->
                                count(sold_out),
                                {error, sold_out};
                            {true, {false, Why}} ->
                                {error, Why};               %% a drop's rules, before any check or payment
                            {true, true} ->
                                case (maps:get(check, Steps, fun() -> ok end))() of
                                    ok ->
                                        case pay(new_hold(Order), maps:get(pay, Steps, fun(_) -> {ok, #{}} end)) of
                                            %% it finished while this caller was checking: its outcome, not paid again
                                            {done, Result} -> Result;
                                            R -> R
                                        end;
                                    {error, Why} -> {error, invalid_payment(Why)}
                                end
                        end
                end
            after
                counters:sub(ctr(), idx(in_flight), 1)
            end;
        Busy -> Busy
    end.

%% Several orders paid as one (a checkout's lines): what buy/2 does for one, for
%% all of them. Admission, sold out and the check once; every line held or none;
%% one payment, Pay([Reservation]); then each line confirmed. A checkout decided
%% already gives its outcome, one running in_progress.
%% -> {ok, [Sale]} (each with its receipt; eagent's commerce_shop:buy_lines/3's form) |
%% {busy, RetryAfterMs} | {error, Why}, Why
%% as buy/2's, and {paid_not_fulfilled, #{receipt, lines => [{OrderId, Why}]}} for
%% lines paid and not delivered, {payment_outcome_unknown, #{lines, why}} for a
%% payment that may have gone through (every line kept, resolved together).
buy_lines([#{buyer := B} = First | _] = Orders, Steps) ->
    Ids = [Id || #{order := Id} <- Orders],
    case lines_known(Ids) of
        none ->
            case admit(maps:get(rate_key, First, B)) of
                ok ->
                    try lines_admitted(Orders, Steps)
                    after counters:sub(ctr(), idx(in_flight), 1)
                    end;
                Busy -> Busy
            end;
        Known -> Known
    end.

lines_known(Ids) ->
    Ls = [ets:lookup(?ORDERS, Id) || Id <- Ids],
    case lists:all(fun(L) -> L =:= [] end, Ls) of
        true -> none;
        false ->
            case [{Id, St, R} || [{Id, {St, R}, _}] <- Ls, St =:= done orelse St =:= unsettled] of
                Decided when length(Decided) =:= length(Ids) -> replay(Ids, Decided);
                _ -> {error, in_progress}
            end
    end.

%% a checkout decided already: its answer as buy_lines/2 first gave it
replay(Ids, Decided) ->
    case [Res || {_, unsettled, Res} <- Decided] of
        [#{why := Why} | _] -> {error, {payment_outcome_unknown, #{lines => Ids, why => Why}}};
        [] ->
            case [{Id, W} || {Id, done, {error, W}} <- Decided] of
                [] -> {ok, [S || {_, done, {ok, S}} <- Decided]};
                Missed ->
                    case [W || {_, {paid_not_fulfilled, _} = W} <- Missed] of
                        [{paid_not_fulfilled, #{receipt := Receipt}} | _] ->
                            {error, {paid_not_fulfilled, #{receipt => Receipt, lines => Missed}}};
                        [] -> {error, element(2, hd(Missed))}
                    end
            end
    end.

lines_admitted(Orders, Steps) ->
    case [x || #{product := P} <- Orders, not available_anywhere(P)] of
        [_ | _] ->
            count(sold_out),
            {error, sold_out};
        [] ->
            case (maps:get(check, Steps, fun() -> ok end))() of
                ok ->
                    case hold_lines(Orders, []) of
                        {ok, Held} -> pay_lines(Held, maps:get(pay, Steps, fun(_) -> {ok, #{}} end));
                        Refused -> Refused
                    end;
                {error, Why} -> {error, invalid_payment(Why)}
            end
    end.

%% every line held, or none: a line refused gives the others back
hold_lines([], Held) -> {ok, lists:reverse(Held)};
hold_lines([O | Rest], Held) ->
    case new_hold(O) of
        {ok, Res} -> hold_lines(Rest, [Res | Held]);
        Other ->
            [release(Id) || #{order := Id} <- Held],
            case Other of
                {done, _} -> {error, in_progress};
                _ -> Other
            end
    end.

pay_lines(Held, Pay) ->
    Ids = [Id || #{order := Id} <- Held],
    case catch Pay(Held) of
        {ok, Receipt} ->
            Results = [{Id, confirm(Id, Receipt)} || Id <- Ids],
            case [{Id, Why} || {Id, {error, Why}} <- Results] of
                [] -> {ok, [S || {_, {ok, S}} <- Results]};
                Missed -> {error, {paid_not_fulfilled, #{receipt => Receipt, lines => Missed}}}
            end;
        Unknown when element(1, Unknown) =:= unknown ->
            %% every line kept, resolved together: the check, if any, on the first
            {Why, Check} = case Unknown of {unknown, W} -> {W, undefined}; {unknown, W, MFA} -> {W, MFA} end,
            count(unsettled),
            [record(Id, {unsettled, Res#{why => Why, group => Ids,
                                         reconcile => case Id =:= hd(Ids) of true -> Check; false -> undefined end}})
             || #{order := Id} = Res <- Held],
            ese_events:emit(payment_outcome_unknown, critical, [], #{orders => Ids, why => reason_text(Why)}),
            logger:error("[cse_sales] orders ~p: payment outcome unknown (~0p), kept for reconciliation", [Ids, Why]),
            {error, {payment_outcome_unknown, #{lines => Ids, why => Why}}};
        Failed ->
            [release(Id) || Id <- Ids],
            count(failed),
            {error, {payment_failed, case Failed of {error, Why} -> Why; _ -> payment_error end}}
    end.

pay({ok, #{order := Id} = Res}, Pay) ->
    case catch Pay(Res) of
        {ok, Receipt} ->
            confirm(Id, Receipt);
        Unknown when element(1, Unknown) =:= unknown ->
            %% it may have been paid (a settlement that did not answer): the order is kept, never
            %% released or charged again, until it is reconciled (reconcile/2: by the payment's own
            %% check, {M, F, A}, when the protocol gave one; or by a person)
            {Why, Check} = case Unknown of {unknown, W} -> {W, undefined}; {unknown, W, MFA} -> {W, MFA} end,
            count(unsettled),
            Kept = Res#{why => Why, reconcile => Check},
            ese_events:emit(payment_outcome_unknown, critical, [S || #{seller := S} <- maps:get(holds, Res)],
                            #{order => Id, why => reason_text(Why)}),
            logger:error("[cse_sales] order ~s: payment outcome unknown (~0p), kept for reconciliation", [Id, Why]),
            record(Id, {unsettled, Kept}),
            unsettled_result(Kept);
        Failed ->
            _ = release(Id),
            count(failed),
            {error, {payment_failed, case Failed of {error, Why} -> Why; _ -> payment_error end}}
    end;
pay(Other, _Pay) ->
    Other.

%% Holds for an order: {ok, Reservation} | {done, Result} (it is finished) |
%% {busy, RetryAfterMs} | {error, Why}. A held order's reservation is given
%% again (an external checkout may ask twice); to pay as part of the order,
%% use buy/2, which pays an order once however many callers run it at once.
%% Reservation: #{order, product, qty, price, total, buyer, holds, ref}; holds
%% are [#{seller, qty}]: an order larger than what one seller has left is
%% gathered from several, all or none. ref is this attempt's own reference at
%% the sellers, so an order tried again after a failure never finds an older
%% hold's outcome.
%% An order already finished answers {done, Result}, never {ok, _}: its caller
%% must not take a sale for a new hold, and pay for it again.
reserve(#{order := Id} = Order) ->
    case ets:lookup(?ORDERS, Id) of
        [{_, {done, Result}, _}] -> {done, Result};
        [{_, {unsettled, Res}, _}] -> {done, unsettled_result(Res)};
        _ ->
            case new_hold(Order) of
                {error, in_progress} ->
                    case ets:lookup(?ORDERS, Id) of
                        [{_, {held, Res}, _}] -> {ok, Res};
                        [{_, {done, Result}, _}] -> {done, Result};
                        [{_, {unsettled, Res}, _}] -> {done, unsettled_result(Res)};
                        _ -> {error, in_progress}
                    end;
                Other -> Other
            end
    end.

%% Holds made by this call, or none: an order running in another process (two
%% buys of one order at once) is in_progress here, and paid only once.
new_hold(#{order := Id, product := P, qty := Q, buyer := B} = Order) when is_binary(Id), is_integer(Q), Q > 0 ->
    case cse_drop:gate(P, B, Q) of
        true -> new_hold_open(Order);
        {false, Why} -> {error, Why}               %% a drop's rules (cse_drop): not now, or not this buyer
    end.

new_hold_open(#{order := Id, product := P, qty := Q, buyer := B} = Order) ->
    case ets:insert_new(?ORDERS, {Id, pending, now_ms()}) of
        false ->
            case ets:lookup(?ORDERS, Id) of
                [{_, {done, Result}, _}] -> {done, Result};
                [{_, {unsettled, Res}, _}] -> {done, unsettled_result(Res)};
                _ -> {error, in_progress}
            end;
        true ->
            case hold(P, Order#{qty => Q, buyer => B}) of
                {ok, Res} ->
                    record(Id, {held, Res}),
                    {ok, Res};
                Other ->
                    ets:delete(?ORDERS, Id),
                    Other
            end
    end.

hold(P, #{order := Id, qty := Q, buyer := B} = Order) ->
    Ref = unique(<<Id/binary, "#">>),
    case product(P) of
        {ok, #{price := Current} = Prod} ->
            Price = maps:get(price, Order, Current),
            case take_quota(Prod, B, Q) of
                ok ->
                    case gather(Prod, #{order => Ref, qty => Q, price => Price, buyer => B, partial => true},
                                maps:get(up_to, Order, false)) of
                        {ok, Holds} ->
                            %% up_to: fewer than asked, perhaps; the quota not held given back
                            Got = lists:sum([H || #{qty := H} <- Holds]),
                            _ = Got < Q andalso give_quota(Prod, B, Q - Got),
                            {ok, #{order => Id, product => P, qty => Got, price => Price, total => Got * Price,
                                   buyer => B, holds => Holds, ref => Ref,
                                   protocol => maps:get(protocol, Order, <<"direct">>)}};
                        Other ->
                            give_quota(Prod, B, Q),
                            %% sold out here: the peers' slices (sales_nodes), a forwarded order never again
                            Remote = Other =:= {error, sold_out} andalso not maps:get(remote, Order, false)
                                     andalso remote_hold(Order#{price => Price}, peers()),
                            case Remote of
                                {ok, _} = Held -> Held;
                                _ ->
                                    _ = Other =:= {error, sold_out} andalso count(sold_out),
                                    Other
                            end
                    end;
                E -> E
            end;
        E -> E
    end.

%% -- one product sold from several nodes (app env sales_nodes) -----------------------------
%%
%% Each node's desk sells the slice of a product its own sellers hold. An order this
%% node's slice cannot serve is held by a peer's desk (cse_sales:reserve/1 there), paid
%% here, and confirmed or released there: the sale, and a refund if one is owed, are kept
%% where the stock is. A confirm the peer does not answer is kept unsettled, and its
%% check (remote_outcome/3) asks again. Quotas are each node's own.

peers() -> [N || N <- application:get_env(cse, sales_nodes, []), N =/= node()].

remote_hold(_Order, []) -> false;
remote_hold(Order, [Peer | Rest]) ->
    case catch erpc:call(Peer, ?MODULE, reserve, [Order#{remote => true}], 5000) of
        {ok, #{} = Res} -> {ok, Res#{node => Peer}};
        _ -> remote_hold(Order, Rest)
    end.

%% did the peer confirm it? (an unsettled order's check)
remote_outcome(Node, Id, Receipt) ->
    case catch erpc:call(Node, ?MODULE, confirm, [Id, Receipt], 10_000) of
        {ok, _} -> {paid, Receipt};
        {error, {paid_not_fulfilled, _}} -> {paid, Receipt};    %% paid; the refund is owed there
        _ -> unknown
    end.

%% Whether product P may be bought here: from this node's slice, or a peer's (sales_nodes)
%% that has not said it has none. quote/2's available is this node's slice only. What a
%% front tells a buyer before an order (an x402 402, an A2A task, a catalog) is this.
available(P) -> available_anywhere(P).

%% a product sold out here and at every peer that says so (one that has not said: maybe not)
available_anywhere(P) ->
    case quote(P, 1) of
        {ok, #{available := true}} -> true;
        {ok, #{available := false}} ->
            lists:any(fun(N) -> ets:lookup(?PEER_AVAIL, {N, P}) =/= [{{N, P}, false}] end, peers());
        _ -> true
    end.

%% The order's sellers, from the one its reference hashes to (known-empty ones
%% skipped), each holding what it can of what is left to hold. UpTo: what they held,
%% when it is less than asked (and not nothing), is the order's.
gather(#{sellers := Ss} = Prod, #{order := Ref} = Payload, UpTo) ->
    N = tuple_size(Ss),
    Start = erlang:phash2(Ref, N),
    gather(Prod, Payload, [element((Start + I) rem N + 1, Ss) || I <- lists:seq(0, N - 1)], [], false, UpTo).

gather(_Prod, _Payload, [], [_ | _] = Taken, _Busy, true) ->
    {ok, lists:reverse(Taken)};
gather(Prod, #{order := Ref}, [], Taken, Busy, _UpTo) ->
    unhold(Prod, Ref, Taken),
    case Busy of
        true -> {busy, cfg(retry_after_ms)};
        false -> {error, sold_out}
    end;
gather(Prod, #{order := Ref, qty := Left} = Payload, [S | Rest], Taken, Busy, UpTo) ->
    case ets:member(?EMPTY, S) of
        true -> gather(Prod, Payload, Rest, Taken, Busy, UpTo);
        false ->
            case cmd(Prod, S, reserve, Payload, <<"rsv/", Ref/binary>>) of
                {St, #{status := accepted, figures := #{qty := Got, stock := Had}}} when St =:= accepted;
                                                                                    St =:= duplicate ->
                    %% it had no more than this order took: empty now, as far as the desk knows
                    _ = Got >= Had andalso ets:insert(?EMPTY, {S}),
                    Taken1 = [#{seller => S, qty => Got} | Taken],
                    case Left - Got of
                        0 -> {ok, lists:reverse(Taken1)};
                        Left1 -> gather(Prod, Payload#{qty := Left1}, Rest, Taken1, Busy, UpTo)
                    end;
                {_, #{reason_codes := Rs}} ->
                    case next(Rs) of
                        empty -> ets:insert(?EMPTY, {S}), gather(Prod, Payload, Rest, Taken, Busy, UpTo);
                        next -> gather(Prod, Payload, Rest, Taken, Busy, UpTo);
                        busy -> gather(Prod, Payload, Rest, Taken, true, UpTo);
                        stop -> unhold(Prod, Ref, Taken), {error, Rs}
                    end
            end
    end.

%% What a seller's refusal means for the order.
next(Rs) ->
    case Rs of
        [out_of_stock] -> empty;
        _ ->
            case [R || R <- Rs, not lists:member(R, [out_of_stock, holds_full, safe_hold, no_seller, timeout,
                                                      validator_unavailable, too_many_deferred, obsolete_epoch])] of
                [] -> case lists:member(holds_full, Rs) orelse lists:member(timeout, Rs) of
                          true -> busy;
                          false -> next
                      end;
                _ -> stop
            end
    end.

%% Holds given back now (not at their expiry).
unhold(Prod, Ref, Holds) ->
    [begin
         _ = cmd(Prod, S, release, #{order => Ref}, <<"rls/", Ref/binary>>),
         ets:delete(?EMPTY, S)
     end || #{seller := S} <- Holds],
    ok.

%% A held order paid: its holds become a sale. -> {ok, Sale} | {error, Why}
confirm(Id, Receipt) ->
    case ets:lookup(?ORDERS, Id) of
        [{_, {held, #{node := Node} = Res}, _}] ->
            case catch erpc:call(Node, ?MODULE, confirm, [Id, Receipt], 10_000) of
                {ok, _} = R -> record(Id, {done, R}), R;
                {error, _} = R -> record(Id, {done, R}), R;      %% decided there (a refund owed there)
                _ ->
                    %% not answered: it may have confirmed there; kept, its check asks again
                    Kept = Res#{why => remote_unreachable, reconcile => {?MODULE, remote_outcome, [Node, Id, Receipt]}},
                    count(unsettled),
                    record(Id, {unsettled, Kept}),
                    unsettled_result(Kept)
            end;
        [{_, {held, #{product := P, buyer := B, holds := Holds, ref := Ref} = Res}, _}] ->
            Prod = product_or_none(P),
            Sale = maps:remove(ref, Res#{receipt => Receipt}),
            Missed = [{H, Out} || #{seller := S} = H <- Holds,
                                  {St, Out} <- [cmd(Prod, S, confirm, #{order => Ref}, <<"cfm/", Ref/binary>>)],
                                  not ((St =:= accepted orelse St =:= duplicate) andalso map_get(status, Out) =:= accepted)],
            Unfulfilled = lists:sum([Q || {#{qty := Q}, _} <- Missed]),
            Sold = maps:get(qty, Res) - Unfulfilled,
            count(sold_qty, Sold),
            Result = case Missed of
                [] ->
                    count(sales),
                    cse_drop:claimed(P, B, maps:get(qty, Res)),
                    {ok, Sale};
                _ ->
                    %% paid, but (part of) the holds are gone: never charged again, kept for a refund
                    give_quota(Prod, B, Unfulfilled),
                    count(refunds_due),
                    Why = lists:usort(lists:append([maps:get(reason_codes, Out, []) || {_, Out} <- Missed])),
                    ese_events:emit(sale_not_fulfilled, critical, [S || {#{seller := S}, _} <- Missed],
                                    #{order => Id, unfulfilled => Unfulfilled, reason_codes => Why}),
                    logger:error("[cse_sales] order ~s paid but ~b of ~b not fulfilled: ~0p",
                                 [Id, Unfulfilled, maps:get(qty, Res), Why]),
                    ok = owe(Id, Sale#{unfulfilled => Unfulfilled}),
                    {error, {paid_not_fulfilled, Sale#{unfulfilled => Unfulfilled}}}
            end,
            record(Id, {done, Result}),
            %% paid: a sale in the feed (the money was taken; goods not delivered come back as
            %% a refund when it is paid, as its own entry)
            ok = feed(sale, Prod, Id, Sale),
            Result;
        [{_, {done, Result}, _}] -> Result;
        _ -> {error, unknown_order}
    end.

%% A held order not paid: its stock back now (not at its holds' expiry).
release(Id) ->
    case ets:lookup(?ORDERS, Id) of
        [{_, {held, #{node := Node}}, _}] ->
            _ = (catch erpc:call(Node, ?MODULE, release, [Id], 10_000)),
            forget(Id),
            ok;
        [{_, {held, #{product := P, qty := Q, buyer := B, holds := Holds, ref := Ref}}, _}] ->
            Prod = product_or_none(P),
            unhold(Prod, Ref, Holds),
            give_quota(Prod, B, Q),
            forget(Id),
            ok;
        _ -> {error, unknown_order}
    end.

%% An order's holds given back at its sellers, as when they expire, while the desk still
%% holds the order: its payment confirmed then is paid and not fulfilled (a refund owed).
%% For tests and a test console (cse_console). -> ok | {error, not_held}
expire_holds(Id) ->
    case ets:lookup(?ORDERS, Id) of
        [{_, {held, #{product := P, holds := Holds, ref := Ref}}, _}] ->
            unhold(product_or_none(P), Ref, Holds),
            ok;
        _ -> {error, not_held}
    end.

%% The orders whose payment's outcome is unknown: [#{order, at, why, total, buyer, ...}]
unsettled() ->
    [(maps:with([order, why, total, buyer, product, qty], Res))#{at => At}
     || {_, {unsettled, Res}, At} <- ets:tab2list(?ORDERS)].

%% An unsettled order resolved: {paid, Receipt} confirms its holds (or, gone by now,
%% keeps it as paid_not_fulfilled for a refund); not_paid releases them, and the order
%% may be placed again. -> confirm/2's or release/1's answer | {error, not_unsettled}
%% The lines of a checkout paid as one (buy_lines/2) are resolved together:
%% {group, [{OrderId, Answer}]}.
reconcile(Id, Outcome) when Outcome =:= not_paid; element(1, Outcome) =:= paid, tuple_size(Outcome) =:= 2 ->
    case ets:lookup(?ORDERS, Id) of
        [{_, {unsettled, #{group := Ids}}, _}] ->
            count(reconciled),
            {group, [{L, reconcile_one(L, Outcome)} || L <- Ids]};
        [{_, {unsettled, _}, _}] ->
            count(reconciled),
            reconcile_one(Id, Outcome);
        _ -> {error, not_unsettled}
    end;
reconcile(_Id, _Outcome) ->
    {error, outcome_must_be_paid_or_not_paid}.

%% claimed from unsettled to held in one step: of two reconcilers (a person's and the
%% desk's round) only one confirms or releases it
reconcile_one(Id, Outcome) ->
    case ets:select_replace(?ORDERS, [{{Id, {unsettled, '$1'}, '$2'}, [], [{{{const, Id}, {{held, '$1'}}, '$2'}}]}]) of
        1 ->
            [{_, {held, Res}, _}] = ets:lookup(?ORDERS, Id),
            ets:insert(?ORDERS, {Id, {held, maps:without([why, reconcile, group], Res)}, now_ms()}),
            case Outcome of
                {paid, Receipt} -> confirm(Id, Receipt);
                not_paid -> release(Id)
            end;
        0 -> {error, not_unsettled}
    end.

%% -- the sales feed ---------------------------------------------------------------------------
%%
%% What this node's desk sold and refunded, in order, for the books elsewhere (an ERP):
%%   sale     an order paid, as paid: its quantity, price, total, the payment's receipt
%%   refund   a refund paid (by the desk's refunder, or recorded by hand): the quantity
%%            refunded (maybe part of the order), the refund's own receipt
%% Each entry has a seq, strictly increasing and never given twice, also across restarts
%% with a durable store; kept feed_ttl_s (30 days). A reader keeps its last seq and asks
%% for what follows (at least once: it books each (order, kind) once). An order whose
%% payment is unknown is in it only once reconciled as paid. In a cluster, each node's
%% desk has its own feed: the sales whose holds it took.

%% Entries after seq After, at most Limit (1..1000): {Entries, Next}, Next the last seq
%% given back, or After when there is nothing new.
-spec sales_feed(non_neg_integer(), pos_integer()) -> {[map()], non_neg_integer()}.
sales_feed(After, Limit) when is_integer(After), After >= 0, is_integer(Limit) ->
    L = max(1, min(1000, Limit)),
    Es = feed_after(ets:next(?FEED, After), L, []),
    {[maps:remove(at_ms, E) || E <- Es], case Es of [] -> After; _ -> maps:get(seq, lists:last(Es)) end}.

feed_after('$end_of_table', _, Acc) -> lists:reverse(Acc);
feed_after(_, 0, Acc) -> lists:reverse(Acc);
feed_after(Seq, N, Acc) ->
    [{_, E}] = ets:lookup(?FEED, Seq),
    feed_after(ets:next(?FEED, Seq), N - 1, [E | Acc]).

feed(Kind, Prod, Id, #{product := P, qty := Q, price := Price} = X) ->
    Cur = case Prod of #{currency := C} -> C; _ -> <<"USDC">> end,
    Dec = case Prod of #{decimals := D} -> D; _ -> 6 end,
    Seq = ets:update_counter(?FEED_SEQ, seq, 1),
    At = now_ms(),
    E = #{seq => Seq, kind => Kind, order => Id, product => P, qty => Q, price => Price, total => Q * Price,
          currency => Cur, decimals => Dec, buyer => maps:get(buyer, X, null),
          protocol => maps:get(protocol, X, <<"direct">>), receipt => maps:get(receipt, X, null),
          at => list_to_binary(calendar:system_time_to_rfc3339(At, [{unit, millisecond}, {offset, "Z"}])),
          at_ms => At},
    true = ets:insert(?FEED, {Seq, E}),
    case ?DURABLE of
        true -> ok = dets:insert(?FEED_KEPT, [{Seq, E}, {hwm, Seq}]), dets:sync(?FEED_KEPT);
        false -> ok
    end.

%% a refund paid: the quantity not delivered, at the order's price, with the refund's receipt.
%% A payment owed back that was no sale (owe_refund/2: a drop's entry fee) is not in the feed,
%% as its payment was not: no goods to return
feed_refund(#{not_a_sale := true}, _) -> ok;
feed_refund(#{order := Id, product := P, unfulfilled := Q} = Rf, Receipt) when is_integer(Q), Q > 0 ->
    feed(refund, product_or_none(P), Id, Rf#{qty => Q, receipt => Receipt});
feed_refund(_, _) -> ok.

%% -- the warehouse ---------------------------------------------------------------------------
%%
%% What the warehouse (an ERP, a person) says of a product's goods, as events, never as a
%% count that would race with the sales made meanwhile:
%%   received   goods arrived: restocked, over the sellers
%%   shrink     goods lost, damaged or pulled: withdrawn from free stock (what is held is being
%%              paid for, what is sold is the buyer's); what free stock cannot cover is the
%%              shortfall, for a person: fewer goods than eSE counted
%% Each event once by its ref (an ERP sending again is answered as the first time), kept for
%% stock_event_ttl_s, on disk with a durable store.

%% Event: #{kind := received | shrink, qty := pos_integer(), ref := binary()}
%% -> {ok, #{applied => Qty, shortfall => N}} | {error, Why}
stock_event(P, #{kind := K, qty := Q, ref := Ref}) when (K =:= received orelse K =:= shrink), is_integer(Q), Q > 0,
                                                       is_binary(Ref) ->
    case product(P) of
        {ok, Prod} ->
            case ets:insert_new(?STOCK_EVENTS, {{P, Ref}, pending, now_ms()}) of
                false ->
                    case ets:lookup(?STOCK_EVENTS, {P, Ref}) of
                        [{_, pending, _}] -> {error, in_progress};
                        [{_, Result, _}] -> Result
                    end;
                true ->
                    Result = case K of
                        received ->
                            case restock(P, Q) of
                                ok -> {ok, #{applied => Q, shortfall => 0}};
                                E -> E
                            end;
                        shrink -> withdraw_free(Prod, Q)
                    end,
                    case Result of
                        {ok, _} -> keep_stock_event({{P, Ref}, Result, now_ms()});
                        _ -> ets:delete(?STOCK_EVENTS, {P, Ref})        %% not applied: may be sent again
                    end,
                    Result
            end;
        E -> E
    end;
stock_event(_, _) ->
    {error, malformed_event}.

%% from each seller's free stock, what it has, until Q is withdrawn or none is left
withdraw_free(#{sellers := Ss} = Prod, Q) ->
    Left = lists:foldl(fun(S, L) when L > 0 -> withdraw_from(Prod, S, L, 2); (_, L) -> L end, Q, tuple_to_list(Ss)),
    _ = Left > 0 andalso begin
        ese_events:emit(stock_shortfall, warning, tuple_to_list(Ss), #{product => maps:get(product, Prod), shortfall => Left}),
        logger:warning("[cse_sales] ~s: ~b fewer goods than counted, none free to withdraw", [maps:get(product, Prod), Left])
    end,
    {ok, #{applied => Q - Left, shortfall => Left}}.

%% a sale between reading a seller's stock and withdrawing it: read again, once more
withdraw_from(_Prod, _S, L, 0) -> L;
withdraw_from(Prod, S, L, Tries) ->
    case ese:whereis(S) of
        undefined -> L;
        Pid ->
            case gen_server:call(Pid, status) of
                #{stock := Free} when Free > 0 ->
                    W = min(Free, L),
                    case cmd(Prod, S, withdraw, #{qty => W}, unique(<<"withdraw/", S/binary>>)) of
                        {accepted, _} -> L - W;
                        _ -> withdraw_from(Prod, S, L, Tries - 1)
                    end;
                _ -> L
            end
    end.

%% eSE's view of a product's goods, for the warehouse to compare with its own
stock_report(P) ->
    case product(P) of
        {ok, #{sellers := Ss}} ->
            Sts = [gen_server:call(Pid, status) || S <- tuple_to_list(Ss), Pid <- [ese:whereis(S)], is_pid(Pid)],
            Sum = fun(K) -> lists:sum([maps:get(K, St, 0) || St <- Sts]) end,
            {ok, #{product => P, free => Sum(stock), held => Sum(held), sold => Sum(sold), withdrawn => Sum(withdrawn),
                   sellers => length(Sts)}};
        E -> E
    end.

keep_stock_event(Ev) ->
    true = ets:insert(?STOCK_EVENTS, Ev),
    case ?DURABLE of
        true -> ok = dets:insert(?STOCK_EVENTS_KEPT, Ev), dets:sync(?STOCK_EVENTS_KEPT);
        false -> ok
    end.

%% -- refunds --------------------------------------------------------------------------------
%%
%% A payment taken for goods not delivered (paid_not_fulfilled) is owed back: a refund,
%% due, kept with the payment's receipt (on disk with a durable store). With the setting
%% refund_with naming a module (refund/1, as cse_x402's), the desk pays it in its rounds:
%%   Mod:refund(Refund) -> {ok, RefundReceipt} | {retry, Why, State} | {failed, Why}
%% State is kept with the refund and given back at the next try (a refund payment already
%% signed is sent again, never a second one); failed leaves it to a person (refunded/2).

%% The refunds: [#{order, status (due | refunded | manual), receipt, qty, unfulfilled, ...}]
refunds() -> [Rf || {_, Rf} <- ets:tab2list(?REFUNDS)].

%% A refund paid outside the desk (a card refund, a person's transfer).
refunded(Id, Receipt) ->
    case ets:lookup(?REFUNDS, Id) of
        [{_, #{status := St} = Rf}] when St =/= refunded ->
            count(refunds_paid),
            keep_refund(Rf#{status := refunded, refund_receipt => Receipt}),
            feed_refund(Rf, Receipt);
        [{_, _}] -> {error, already_refunded};
        [] -> {error, no_refund}
    end.

%% A payment taken outside an order (a drop's entry fee, cse_drop), owed back: paid by the
%% desk's refunder as an order's would be (refund_with), Id its own, once.
%% Payment: #{product, buyer, receipt (the payment's: amount, asset, payer, network), total}
%% -> ok | {error, already_owed}
owe_refund(Id, #{product := _, buyer := _, receipt := _, total := T} = Payment) ->
    case ets:member(?REFUNDS, Id) of
        true -> {error, already_owed};
        false ->
            count(refunds_due),
            owe(Id, (maps:with([product, buyer, receipt, total], Payment))#{qty => 1, unfulfilled => 1, price => T,
                                                                             not_a_sale => true})
    end.

owe(Id, Sale) ->
    keep_refund((maps:with([product, qty, unfulfilled, buyer, receipt, total, price, protocol, not_a_sale], Sale))#{
                  order => Id, status => due, attempts => 0, state => undefined, at => now_ms()}).

keep_refund(#{order := Id} = Rf) ->
    ets:insert(?REFUNDS, {Id, Rf}),
    case ?DURABLE of
        true -> ok = dets:insert(?REFUNDS_KEPT, {Id, Rf}), dets:sync(?REFUNDS_KEPT);
        false -> ok
    end.

%% the due refunds, each in a process of its own, once at a time, later and later on retry
refund_some(#{refunding := R, refund_backoff := B, ticks := T} = S) ->
    case cfg(refund_with) of
        undefined -> S;
        Mod ->
            Desk = self(),
            New = [{Id, element(1, spawn_monitor(fun() -> Desk ! {refund_done, Id, catch Mod:refund(Rf)} end))}
                   || {Id, #{status := due} = Rf} <- ets:tab2list(?REFUNDS), not is_map_key(Id, R), due(Id, T, B)],
            S#{refunding := maps:merge(R, maps:from_list(New))}
    end.

refund_done(Id, Answer, #{refunding := R, refund_backoff := B, ticks := T} = S) ->
    S1 = S#{refunding := maps:remove(Id, R)},
    case {ets:lookup(?REFUNDS, Id), Answer} of
        {[{_, #{status := due} = Rf}], {ok, Receipt}} ->
            count(refunds_paid),
            keep_refund(Rf#{status := refunded, refund_receipt => Receipt}),
            ok = feed_refund(Rf, Receipt),
            S1#{refund_backoff := maps:remove(Id, B)};
        {[{_, #{status := due} = Rf}], {failed, Why}} ->
            logger:error("[cse_sales] refund of ~s needs a person: ~0p", [Id, Why]),
            keep_refund(Rf#{status := manual, why => Why}),
            S1#{refund_backoff := maps:remove(Id, B)};
        {[{_, #{status := due, attempts := N} = Rf}], {retry, Why, State}} ->
            keep_refund(Rf#{attempts := N + 1, state := State, why => Why}),
            S1#{refund_backoff := backoff(Id, unknown, T, B)};
        {[{_, #{status := due}}], _} ->              %% crashed, or an answer it should not give: again later
            S1#{refund_backoff := backoff(Id, unknown, T, B)};
        _ -> S1
    end.

%% a check's refusal, as eagent's commerce_shop gives it: once wrapped
invalid_payment({invalid_payment, _} = W) -> W;
invalid_payment(Why) -> {invalid_payment, Why}.

unsettled_result(Res) -> {error, {payment_outcome_unknown, maps:without([ref, reconcile, group], Res)}}.

order(Id) ->
    case ets:lookup(?ORDERS, Id) of
        [{_, St, _}] -> {ok, St};
        [] -> {error, unknown_order}
    end.

%% The desk's counters, and each product's figures from its sellers.
stats() ->
    C = ctr(),
    Counters = maps:from_list([{K, counters:get(C, idx(K))} || K <- ?C]),
    Counters#{products => [maps:merge(maps:with([product, price], Prod), totals(Prod)) || Prod <- products()]}.

totals(#{sellers := Ss}) ->
    lists:foldl(fun(S, Acc) ->
                        case ese:whereis(S) of
                            undefined -> Acc;
                            Pid -> cse_sales_entity:aggregate_merge(Acc, gen_server:call(Pid, status))
                        end
                end, cse_sales_entity:aggregate0(), tuple_to_list(Ss)).

%% From a seller after each step: whether it has stock (the desk's hint).
seller_report(Id, Stock) ->
    try
        case Stock > 0 of
            true -> ets:delete(?EMPTY, Id);
            false -> ets:insert(?EMPTY, {Id})
        end
    catch error:badarg -> ok          %% no desk on this node
    end.

%% -- the door -------------------------------------------------------------------------

admit(Buyer) ->
    C = ctr(),
    I = idx(in_flight),
    counters:add(C, I, 1),
    Sec = erlang:system_time(second),
    Over = counters:get(C, I) > cfg(max_in_flight)
           orelse ets:update_counter(?RATE, {Buyer, Sec}, 1, {{Buyer, Sec}, 0}) > cfg(buyer_rate_per_s),
    case Over of
        false -> count(admitted), ok;
        true -> counters:sub(C, I, 1), count(shed), {busy, cfg(retry_after_ms)}
    end.

take_quota(#{max_per_buyer := undefined}, _B, _Q) -> ok;
take_quota(#{product := P, max_per_buyer := Max}, B, Q) ->
    case ets:update_counter(?QUOTA, {P, B}, Q, {{P, B}, 0}) of
        N when N > Max -> ets:update_counter(?QUOTA, {P, B}, -Q), {error, buyer_quota};
        _ -> kept_quota({P, B}, Q)
    end.

give_quota(#{max_per_buyer := undefined}, _B, _Q) -> ok;
give_quota(#{product := P}, B, Q) ->
    _ = ets:update_counter(?QUOTA, {P, B}, -Q, {{P, B}, Q}),
    kept_quota({P, B}, -Q).

%% on disk, by dets' own counter: concurrent updates add up in any order
kept_quota(Key, D) ->
    case ?DURABLE of
        true ->
            _ = dets:insert_new(?QUOTA_KEPT, {Key, 0}),
            _ = dets:update_counter(?QUOTA_KEPT, Key, D),
            ok;
        false -> ok
    end.

%% A command to a seller, through its owner: decided on its current state (the
%% sellers' actions are unversioned), from its manager's current epoch.
cmd(#{mgr := M}, S, Type, Payload, Key) ->
    case ese:whereis(S) of
        undefined -> {rejected, #{status => rejected, reason_codes => [no_seller]}};
        Pid ->
            Env = #{command_id => Key, idempotency_key => Key, type => Type, payload => Payload,
                    source_epoch => epoch(M), deadline_sim_ns => now_ns() + 60 * ?S},
            call(Pid, Env, 3)
    end.

%% A command that timed out may still be applied: it is asked again with the same key,
%% which the seller answers with its one outcome (after the first, which it gets first).
%% Still no answer: a reserve's holds, if made, are released behind it.
call(Pid, #{type := Type, payload := P, idempotency_key := Key} = Env, Tries) ->
    try gen_server:call(Pid, {command, Env}, cfg(command_timeout_ms))
    catch exit:{timeout, _} when Tries > 1 -> call(Pid, Env, Tries - 1);
          exit:_ ->
              _ = Type =:= reserve andalso
                  gen_server:cast(Pid, {command, Env#{command_id := <<"rls/", Key/binary>>,
                                                      idempotency_key := <<"rls/", Key/binary>>,
                                                      type := release, payload := maps:with([order], P)},
                                        spawn(fun() -> receive _ -> ok after 60_000 -> ok end end)}),
              {rejected, #{status => rejected, reason_codes => [timeout]}}
    end.

epoch(M) -> ese_mgr:epoch(M).

now_ns() ->
    case catch ese_clock:now() of
        #{sim_ns := T} -> T;
        _ -> 0
    end.

now_ms() -> erlang:system_time(millisecond).

reason_text(W) when is_binary(W) -> W;
reason_text(W) -> iolist_to_binary(io_lib:format("~0p", [W])).

unique(Prefix) -> <<Prefix/binary, "-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>.

split(Total, N) -> [Total div N + case I =< Total rem N of true -> 1; false -> 0 end || I <- lists:seq(1, N)].

cfg(K) -> maps:get(K, persistent_term:get(?CFG)).

ctr() -> persistent_term:get(?CTR).

idx(K) -> idx(K, ?C, 1).
idx(K, [K | _], I) -> I;
idx(K, [_ | T], I) -> idx(K, T, I + 1).

count(K) -> count(K, 1).
count(K, N) -> counters:add(ctr(), idx(K), N).

%% -- gen_server: the tables' owner, products added one at a time, housekeeping ------

init(Opts) ->
    Cfg = maps:merge(#{max_in_flight => 10_000, buyer_rate_per_s => 20, retry_after_ms => 1000,
                       order_ttl_s => 3600, command_timeout_ms => 5000, reconcile_every_s => 10,
                       refund_with => undefined, stock_event_ttl_s => 7 * 86400,
                       feed_ttl_s => 30 * 86400},
                     maps:merge(application:get_env(cse, sales, #{}), Opts)),
    persistent_term:put(?CFG, Cfg),
    persistent_term:put(?CTR, counters:new(length(?C), [write_concurrency])),
    _ = ets:new(?PRODUCTS, [named_table, public, set, {read_concurrency, true}]),
    _ = ets:new(?ORDERS, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}]),
    _ = ets:new(?QUOTA, [named_table, public, set, {write_concurrency, true}]),
    _ = ets:new(?RATE, [named_table, public, set, {write_concurrency, true}]),
    _ = ets:new(?EMPTY, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}]),
    %% the A2A purchases' tasks (cse_a2a): {TaskId, State, Task, AtMs}
    _ = ets:new(?REFUNDS, [named_table, public, set, {read_concurrency, true}]),
    _ = ets:new(?STOCK_EVENTS, [named_table, public, set, {write_concurrency, true}]),
    _ = ets:new(?FEED, [named_table, public, ordered_set, {read_concurrency, true}]),
    _ = ets:new(?FEED_SEQ, [named_table, public, set]),
    true = ets:insert(?FEED_SEQ, {seq, 0}),
    _ = ets:new(?PEER_AVAIL, [named_table, public, set, {read_concurrency, true}]),
    _ = ets:new(cse_a2a_tasks, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}]),
    persistent_term:put({?MODULE, durable}, ese_store:durable()),
    ok = open_kept(),
    erlang:send_after(1000, self(), tidy),
    {ok, #{ticks => 0, reconciling => #{}, backoff => #{}, refunding => #{}, refund_backoff => #{}}}.

handle_call({add_product, #{product := P} = Spec}, _From, S) ->
    case ets:member(?PRODUCTS, P) of
        true -> {reply, {error, exists}, S};
        false -> {reply, start_product(Spec), S}
    end;
handle_call({set_price, P, Price}, _From, S) ->
    {reply, new_price(P, Price), S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast({available, Node, Avail}, S) ->
    true = ets:insert(?PEER_AVAIL, [{{Node, P}, A} || {P, A} <- Avail]),
    {noreply, S};
handle_cast(_Msg, S) -> {noreply, S}.

%% every second: the past seconds' rate windows; finished orders past order_ttl_s;
%% orders left pending by a caller that died (a minute); held orders nobody
%% confirmed or released, a minute after their hold expired at the seller
handle_info(tidy, S) ->
    Sec = erlang:system_time(second),
    ets:select_delete(?RATE, [{{{'_', '$1'}, '_'}, [{'<', '$1', Sec}], [true]}]),
    Now = now_ms(),
    Old = Now - cfg(order_ttl_s) * 1000,
    ets:select_delete(cse_a2a_tasks, [{{'_', '_', '_', '$1'}, [{'<', '$1', Old}], [true]}]),
    %% stock events past their ttl, by key (never a traversal of a dets file being written)
    EvOld = Now - cfg(stock_event_ttl_s) * 1000,
    [begin
         ets:delete(?STOCK_EVENTS, K),
         _ = ?DURABLE andalso dets:delete(?STOCK_EVENTS_KEPT, K)
     end || K <- ets:select(?STOCK_EVENTS, [{{'$1', '_', '$2'}, [{'<', '$2', EvOld}], ['$1']}])],
    %% the sales feed past feed_ttl_s, by key; its seq stays given (the high-water mark)
    FeedOld = Now - cfg(feed_ttl_s) * 1000,
    [begin
         ets:delete(?FEED, Seq),
         _ = ?DURABLE andalso dets:delete(?FEED_KEPT, Seq)
     end || Seq <- ets:select(?FEED, [{{'$1', #{at_ms => '$2'}}, [{'<', '$2', FeedOld}], ['$1']}])],
    %% finished orders past order_ttl_s, by key: a traversal of a file being written (dets'
    %% select_delete) fixes it, and every write meanwhile waits a millisecond
    [forget(Id) || Id <- ets:select(?ORDERS, [{{'$1', {done, '_'}, '$2'}, [{'<', '$2', Old}], ['$1']}])],
    ets:select_delete(?ORDERS, [{{'_', pending, '$1'}, [{'<', '$1', Now - 60_000}], [true]}]),
    Ttl = case catch ese_safety:policy() of #{hold_ttl_s := T} -> T; _ -> 120 end,
    Stale = Now - (Ttl + 60) * 1000,
    [begin
         _ = is_map_key(node, Res) orelse give_quota(product_or_none(P), B, Q),   %% a peer's hold: its quota there
         forget(Id)
     end || [Id, #{product := P, buyer := B, qty := Q} = Res] <- ets:select(?ORDERS, [{{'$1', {held, '$2'}, '$3'},
                                                                                   [{'<', '$3', Stale}],
                                                                                   [['$1', '$2']]}])],
    %% this node's availability, to its peers (their early sold out)
    _ = peers() =/= [] andalso
        gen_server:abcast(peers(), ?MODULE, {available, node(), [{P, A} || #{product := P} <- products(),
                                                                          {ok, #{available := A}} <- [quote(P, 1)]]}),
    erlang:send_after(1000, self(), tidy),
    {noreply, refund_some(reconcile_some(S))};
handle_info({refund_done, Id, Answer}, S) ->
    {noreply, refund_done(Id, Answer, S)};
handle_info({reconciled, Id, Answer}, #{reconciling := R, backoff := B, ticks := T} = S) ->
    {noreply, S#{reconciling := maps:remove(Id, R), backoff := backoff(Id, Answer, T, B)}};
handle_info({'DOWN', _, process, _, Why}, #{reconciling := R, refunding := F} = S) when Why =/= normal ->
    %% a check or a refund that crashed: tried again next round
    {noreply, S#{reconciling := maps:filter(fun(_, {Pid, _}) -> is_process_alive(Pid) end, R),
                 refunding := maps:filter(fun(_, Pid) -> is_process_alive(Pid) end, F)}};
handle_info(_Info, S) ->
    {noreply, S}.

%% every 10 s: the unsettled orders whose payment gave a check, each in a process of its
%% own (a facilitator may be slow), one at a time per order
reconcile_some(#{ticks := T, reconciling := R, backoff := B} = S) ->
    case (T + 1) rem ?EVERY of
        0 ->
            Desk = self(),
            Due = [{Id, MFA} || [Id, #{reconcile := {_, _, _} = MFA}] <-
                                    ets:select(?ORDERS, [{{'$1', {unsettled, '$2'}, '_'}, [], [['$1', '$2']]}]),
                                not is_map_key(Id, R), due(Id, T, B)],
            New = [{Id, {element(1, spawn_monitor(fun() -> Desk ! {reconciled, Id, try_reconcile(Id, MFA)} end)), T}}
                   || {Id, MFA} <- Due],
            S#{ticks := T + 1, reconciling := maps:merge(R, maps:from_list(New))};
        _ ->
            S#{ticks := T + 1}
    end.

%% an order whose check answers unknown is asked again later and later: twice the wait
%% each time, at most 10 minutes (a payment "already used" may never be settled here)
due(Id, T, B) ->
    case maps:get(Id, B, undefined) of
        undefined -> true;
        {_Tries, Next} -> T >= Next
    end.

backoff(Id, unknown, T, B) ->
    Tries = case maps:get(Id, B, undefined) of undefined -> 0; {N, _} -> N end,
    B#{Id => {Tries + 1, T + min(600, ?EVERY * (1 bsl min(Tries + 1, 10)))}};
backoff(Id, _, _T, B) ->
    maps:remove(Id, B).

try_reconcile(Id, {M, F, A}) ->
    case catch apply(M, F, A) of
        {paid, Receipt} -> _ = reconcile(Id, {paid, Receipt}), resolved;
        not_paid -> _ = reconcile(Id, not_paid), resolved;
        _ -> unknown                             %% still unknown: asked again later, or a person
    end.

start_product(#{product := P, stock := Stock, price := Price} = Spec) ->
    N = max(1, maps:get(sellers, Spec, 8)),
    Mgr = <<P/binary, "-sellers">>,
    Ids = [<<P/binary, "-", (integer_to_binary(I))/binary>> || I <- lists:seq(1, N)],
    Now = now_ns(),
    Common = maps:with([product, price, min_price, max_price, stock_min, currency, decimals, protocols], Spec),
    Started = [case ese:whereis(Id) of
                   undefined ->
                       Seller = Common#{id => Id, stock => Q, sim_ns => Now, cluster_mgr => Mgr, manager_epoch => 1},
                       _ = ese_eagent:enabled() andalso ese_eagent:agent() =/= undefined
                           andalso ese_eagent:attach(Seller),
                       ese:start_entity(Seller);
                   Pid -> {ok, Pid}
               end || {Id, Q} <- lists:zip(Ids, split(Stock, N))],
    case [E || {error, _} = E <- Started] of
        [] ->
            _ = case ese_mgr:whereis(Mgr) of
                undefined -> {ok, _} = ese_mgr_sup:start_mgr(#{id => Mgr, level => cluster, children => Ids,
                                                               child_kind => entity, epoch => 1});
                _ -> ok
            end,
            _ = ese_eagent:enabled() andalso ese_eagent:agent() =/= undefined andalso
                ese_eagent:attach_group(Mgr, #{name => <<"Product ", P/binary>>,
                                               description => <<"The sellers of product ", P/binary>>,
                                               instructions => <<"You are the owner agent of product ", P/binary,
                                                                 ": its sellers depend on you.">>}),
            Prod = (maps:with([name, currency, decimals], Spec))#{
                     product => P, sellers => list_to_tuple(Ids), mgr => Mgr,
                     price => current_price(Ids, Price),
                     currency => maps:get(currency, Spec, <<"USDC">>), decimals => maps:get(decimals, Spec, 6),
                     protocols => maps:get(protocols, Spec, [direct]),
                     max_per_buyer => maps:get(max_per_buyer, Spec, undefined)},
            keep(Prod),
            {ok, Prod};
        [E | _] -> E
    end.

%% -- products kept with the store ------------------------------------------------------

-define(KEPT, cse_sales_kept).
-define(LEDGERS, 16).                    %% the orders' files, by a hash of the order id

%% An order's held or final state: in memory, and with a durable store on disk too
%% (a node started again finds a paid order's outcome, and a held one's holds).
record(Id, St) ->
    At = now_ms(),
    ets:insert(?ORDERS, {Id, St, At}),
    case ?DURABLE of
        true -> ok = dets:insert(ledger(Id), {Id, St, At});
        false -> ok
    end.

forget(Id) ->
    ets:delete(?ORDERS, Id),
    case ?DURABLE of
        true -> ok = dets:delete(ledger(Id), Id);
        false -> ok
    end.

ledger(Id) -> element(erlang:phash2(Id, ?LEDGERS) + 1, persistent_term:get({?MODULE, ledgers})).



%% a product in the registry, and in the store when it is durable
keep(#{product := P} = Prod) ->
    ets:insert(?PRODUCTS, {P, Prod}),
    case ese_store:durable() of
        true -> ok = dets:insert(?KEPT, {P, Prod}), ok = dets:sync(?KEPT);
        false -> ok
    end.

%% the store's products opened (closed with this process); with restore_on_start,
%% sold again, each with its manager
open_kept() ->
    case application:get_env(ese, store_dir) of
        {ok, Dir} ->
            File = filename:join(Dir, "sales-products.dets"),
            ok = filelib:ensure_dir(File),
            {ok, _} = dets:open_file(?KEPT, [{file, File}, {type, set}, {repair, true}]),
            %% the orders and the quotas: back in memory, whatever is restored
            Ls = [list_to_atom("cse_sales_orders_" ++ integer_to_list(N)) || N <- lists:seq(0, ?LEDGERS - 1)],
            persistent_term:put({?MODULE, ledgers}, list_to_tuple(Ls)),
            [begin
                 F = filename:join(Dir, atom_to_list(L) ++ ".dets"),
                 {ok, _} = dets:open_file(L, [{file, F}, {type, set}, {repair, true}]),
                 true = ets:insert(?ORDERS, dets:match_object(L, '_'))
             end || L <- Ls],
            {ok, _} = dets:open_file(?QUOTA_KEPT, [{file, filename:join(Dir, "sales-quotas.dets")}, {type, set},
                                                  {repair, true}]),
            true = ets:insert(?QUOTA, dets:match_object(?QUOTA_KEPT, '_')),
            {ok, _} = dets:open_file(?REFUNDS_KEPT, [{file, filename:join(Dir, "sales-refunds.dets")}, {type, set},
                                                    {repair, true}]),
            true = ets:insert(?REFUNDS, dets:match_object(?REFUNDS_KEPT, '_')),
            {ok, _} = dets:open_file(?STOCK_EVENTS_KEPT, [{file, filename:join(Dir, "sales-stock-events.dets")},
                                                         {type, set}, {repair, true}]),
            true = ets:insert(?STOCK_EVENTS, dets:match_object(?STOCK_EVENTS_KEPT, '_')),
            {ok, _} = dets:open_file(?FEED_KEPT, [{file, filename:join(Dir, "sales-feed.dets")}, {type, set},
                                                 {repair, true}]),
            Kept = dets:match_object(?FEED_KEPT, '_'),
            true = ets:insert(?FEED, [E || {Seq, _} = E <- Kept, is_integer(Seq)]),
            %% the last seq given, also past the entries dropped at their ttl: never given again
            Last = lists:max([0 | [N || {hwm, N} <- Kept] ++ [Seq || {Seq, _} <- Kept, is_integer(Seq)]]),
            true = ets:insert(?FEED_SEQ, {seq, Last}),
            _ = [restore(Prod) || application:get_env(ese, restore_on_start, false), {_, Prod} <- dets:match_object(?KEPT, '_')],
            ok;
        undefined -> ok
    end.

restore(#{product := P, sellers := Ss, mgr := Mgr} = Prod) ->
    ets:insert(?PRODUCTS, {P, Prod}),
    _ = case ese_mgr:whereis(Mgr) of
        undefined -> ese_mgr_sup:start_mgr(#{id => Mgr, level => cluster, children => tuple_to_list(Ss),
                                             child_kind => entity, epoch => 1});
        _ -> ok
    end,
    ok.

%% restored sellers keep the price they had
current_price([Id | _], Default) ->
    case ese:whereis(Id) of
        undefined -> Default;
        Pid -> maps:get(price, gen_server:call(Pid, status), Default)
    end.

new_price(P, Price) ->
    case product(P) of
        {ok, #{price := Price}} -> ok;
        {ok, #{sellers := Ss, price := Old} = Prod} ->
            Key = unique(<<"price">>),
            Rs = [{S, cmd(Prod, S, set_price, #{price => Price}, <<Key/binary, "/", S/binary>>)}
                  || S <- tuple_to_list(Ss)],
            case [{S, R} || {S, {St, #{reason_codes := R}}} <- Rs, St =/= accepted] of
                [] ->
                    keep(Prod#{price := Price}),
                    ok;
                Refused ->
                    Back = unique(<<"price-back">>),
                    %% back on those that took it, and on those that did not answer (they may, later:
                    %% this reaches them after it)
                    [cmd(Prod, S, set_price, #{price => Old}, <<Back/binary, "/", S/binary>>)
                     || {S, {St, Out}} <- Rs, St =:= accepted orelse maps:get(reason_codes, Out, []) =:= [timeout]],
                    {error, maps:from_list(Refused)}
            end;
        E -> E
    end.
