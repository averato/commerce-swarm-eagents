%% cse_sales_test.erl
%% Selling with eSE: products over sellers (cse_sales_entity, cse_sales_rules),
%% the sales desk at a peak (cse_sales), and x402 (cse_x402, with a stand-in
%% facilitator, cse_test_facilitator).
-module(cse_sales_test).
-include_lib("eunit/include/eunit.hrl").

-define(S, 1_000_000_000).
-define(PAY_TO, <<"0x00000000000000000000000000000000000000aa">>).

sales_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun a_product_over_its_sellers/0,
      fun a_peak_never_oversells/0,
      fun the_door_sheds_a_peak/0,
      fun an_order_has_one_outcome/0,
      fun an_order_tried_again_after_a_failed_payment/0,
      fun an_order_gathered_from_several_sellers/0,
      fun a_buyers_quota/0,
      fun an_unpaid_hold_goes_back_to_stock/0,
      fun the_rules_hold_whatever_is_asked/0,
      fun a_seller_whose_books_do_not_add_up/0,
      fun a_sellers_eagent_owner/0,
      fun selling_over_x402/0,
      fun selling_over_a2a/0,
      fun x402_pays_in_the_assets_units/0,
      fun an_order_finished_while_another_checked_it/0,
      fun a_settlement_that_did_not_answer/0,
      fun a_slow_seller_is_asked_again/0,
      fun the_rate_counts_peers_not_claimed_payers/0,
      fun unsettled_orders_are_reconciled/0,
      fun a_checkout_of_several_lines/0,
      fun refunds_are_paid_back/0,
      fun the_operators_api/0,
      {timeout, 20, fun a_fair_drop/0},
      fun the_warehouse_events/0]}.

setup() ->
    application:load(ese),
    application:set_env(ese, entity, cse_sales_entity),
    application:set_env(ese, safety_rules, cse_sales_rules),
    application:set_env(ese, partitions, 8),
    application:set_env(ese, metrics, false),
    application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                     resource_base => <<"http://shop.test">>}),
    {ok, Sup} = ese_sup:start_link(),
    unlink(Sup),
    {ok, Desk} = cse_sales:start_link(#{max_in_flight => 100_000, buyer_rate_per_s => 1000}),
    unlink(Desk),
    {Sup, Desk}.

cleanup({Sup, Desk}) ->
    catch ese_clock:stop(),
    [begin Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end
     || P <- [Desk, Sup]],
    [application:unset_env(ese, K) || K <- [entity, safety_rules, partitions, metrics, safety_policy, sales, x402,
                                            agent, eagent_owners, eagent_device_api, admin_token, metrics_token]],
    catch ets:delete(cse_test_eagent),
    catch ets:delete(cse_test_x402),
    persistent_term:erase({ese_safety, policy}).

product(Extra) ->
    {ok, Prod} = cse_sales:add_product(maps:merge(#{product => <<"kb">>, name => <<"Keyboard">>, stock => 100,
                                                    price => 25_000_000, sellers => 4}, Extra)),
    Prod.

buy(Order, Buyer) -> buy(Order, Buyer, 1).
buy(Order, Buyer, Qty) ->
    cse_sales:buy(#{order => Order, product => <<"kb">>, qty => Qty, buyer => Buyer},
                  #{pay => fun(#{total := T}) -> {ok, #{paid => T}} end}).

totals() -> [P] = [P || #{product := <<"kb">>} = P <- maps:get(products, cse_sales:stats())], P.

status(Id) -> gen_server:call(ese:whereis(Id), status).

seq(Prefix, I) -> <<Prefix/binary, (integer_to_binary(I))/binary>>.

%% -- the engine: actions that commute ----------------------------------------------------------

a_product_over_its_sellers() ->
    #{sellers := {<<"kb-1">>, <<"kb-2">>, <<"kb-3">>, <<"kb-4">>}, mgr := <<"kb-sellers">>} = product(#{stock => 102}),
    [26, 26, 25, 25] = [maps:get(stock, status(seq(<<"kb-">>, I))) || I <- lists:seq(1, 4)],
    %% a seller's reserve names no state version: it is decided on the stock as it is
    P = ese:whereis(<<"kb-1">>),
    {accepted, _} = gen_server:call(P, {command, #{command_id => <<"r">>, idempotency_key => <<"r">>, type => reserve,
                                                   source_epoch => 1, deadline_sim_ns => 60 * ?S,
                                                   payload => #{order => <<"o">>, qty => 1, price => 25_000_000,
                                                                buyer => <<"b">>}}}),
    #{stock := 25, held := 1, holds := 1} = status(<<"kb-1">>),
    {ok, #{available := true, total := 50_000_000}} = cse_sales:quote(<<"kb">>, 2),
    {ok, #{qty := 1, total := 25_000_000, receipt := #{paid := 25_000_000}}} = buy(<<"o1">>, <<"alice">>),
    #{sold := 1, stock := 100, held := 1} = totals(),
    {error, exists} = cse_sales:add_product(#{product => <<"kb">>, stock => 1, price => 1}).

%% 2,000 buyers at once for 60 items over 8 sellers: exactly 60 sold, never more.
a_peak_never_oversells() ->
    product(#{stock => 60, sellers => 8}),
    Me = self(),
    N = 2000,
    [spawn(fun() -> Me ! {done, buy(seq(<<"p">>, I), seq(<<"b">>, I))} end) || I <- lists:seq(1, N)],
    Rs = [receive {done, R} -> R after 30_000 -> error(timeout) end || _ <- lists:seq(1, N)],
    Ok = length([x || {ok, _} <- Rs]),
    SoldOut = length([x || {error, sold_out} <- Rs]),
    ?assertEqual(60, Ok),
    ?assertEqual(N, Ok + SoldOut + length([x || {busy, _} <- Rs])),
    #{sold := 60, stock := 0, held := 0} = totals(),
    #{sales := 60, sold_qty := 60, in_flight := 0} = cse_sales:stats(),
    %% sold out: a further order is answered without asking any seller
    {error, sold_out} = buy(<<"late">>, <<"z">>),
    %% every seller's books still add up (not valid would have put it in safe hold)
    [?assertNotEqual(safe_hold, maps:get(lifecycle, status(seq(<<"kb-">>, I)))) || I <- lists:seq(1, 8)].

the_door_sheds_a_peak() ->
    persistent_term:put({cse_sales, cfg}, (persistent_term:get({cse_sales, cfg}))#{max_in_flight => 5,
                                                                                    buyer_rate_per_s => 3}),
    product(#{}),
    Me = self(),
    Slow = #{pay => fun(_) -> timer:sleep(100), {ok, #{}} end},
    [spawn(fun() -> Me ! {done, cse_sales:buy(#{order => seq(<<"s">>, I), product => <<"kb">>, qty => 1,
                                                 buyer => seq(<<"b">>, I)}, Slow)} end)
     || I <- lists:seq(1, 40)],
    Rs = [receive {done, R} -> R after 10_000 -> error(timeout) end || _ <- lists:seq(1, 40)],
    Busy = length([x || {busy, 1000} <- Rs]),
    ?assert(Busy >= 30),
    ?assertEqual(40 - Busy, length([x || {ok, _} <- Rs])),
    %% one buyer's rate: 3 a second here (10 at once span at most two seconds: 4 shed at least)
    Rate = [buy(seq(<<"r">>, I), <<"eager">>) || I <- lists:seq(1, 10)],
    ?assert(length([x || {busy, _} <- Rate]) >= 4),
    #{shed := Shed, in_flight := 0} = cse_sales:stats(),
    ?assert(Shed >= Busy + 4).

an_order_has_one_outcome() ->
    product(#{}),
    {ok, Sale} = buy(<<"once">>, <<"alice">>),
    {ok, Sale} = buy(<<"once">>, <<"alice">>),
    #{sold := 1} = totals(),
    {ok, {done, {ok, Sale}}} = cse_sales:order(<<"once">>),
    %% a finished order is never taken for a new hold
    {done, {ok, Sale}} = cse_sales:reserve(#{order => <<"once">>, product => <<"kb">>, qty => 1, buyer => <<"alice">>}),
    %% one order sent twice at once: paid once, the other in_progress
    Me = self(),
    Pay = #{pay => fun(_) -> Me ! paid, timer:sleep(50), {ok, #{}} end},
    [spawn(fun() -> Me ! {done, cse_sales:buy(#{order => <<"twice">>, product => <<"kb">>, qty => 1,
                                                buyer => <<"bob">>}, Pay)} end) || _ <- [1, 2]],
    Rs = lists:sort([receive {done, R} -> R after 5000 -> error(timeout) end || _ <- [1, 2]]),
    [{error, in_progress}, {ok, _}] = Rs,
    receive paid -> ok after 0 -> error(not_paid) end,
    receive paid -> error(paid_twice) after 100 -> ok end,
    #{sold := 2} = totals().

%% A payment that failed releases the hold at once; the same order tried again is
%% a new attempt, with a hold of its own, and is sold (not taken for the old hold).
an_order_tried_again_after_a_failed_payment() ->
    product(#{}),
    {error, {payment_failed, declined}} =
        cse_sales:buy(#{order => <<"o">>, product => <<"kb">>, qty => 2, buyer => <<"a">>},
                      #{pay => fun(_) -> {error, declined} end}),
    #{stock := 100, held := 0, sold := 0} = totals(),
    {error, {payment_failed, payment_error}} =
        cse_sales:buy(#{order => <<"o">>, product => <<"kb">>, qty => 2, buyer => <<"a">>},
                      #{pay => fun(_) -> error(crash) end}),
    {ok, #{qty := 2}} = buy(<<"o">>, <<"a">>, 2),
    #{stock := 98, held := 0, sold := 2} = totals(),
    #{failed := 2, refunds_due := 0} = cse_sales:stats().

%% Stock 5 over 4 sellers is 2, 1, 1, 1: whichever seller an order starts at, an
%% order of 2 is sold while 2 are left anywhere (gathered from several when no
%% single seller has them); one of 2 with 1 left takes nothing at all.
an_order_gathered_from_several_sellers() ->
    product(#{stock => 5, sellers => 4}),
    {ok, _} = buy(<<"g1">>, <<"a">>, 2),
    {ok, _} = buy(<<"g2">>, <<"a">>, 2),
    #{sold := 4, stock := 1, held := 0} = totals(),
    {error, sold_out} = buy(<<"g3">>, <<"a">>, 2),
    #{stock := 1, held := 0} = totals(),
    {ok, #{qty := 1}} = buy(<<"g4">>, <<"a">>, 1),
    #{sold := 5, stock := 0} = totals(),
    #{sales := 3, sold_qty := 5} = cse_sales:stats(),
    %% one item per seller: an order of 3 is held by 3 of them
    {ok, _} = cse_sales:add_product(#{product => <<"ones">>, stock => 4, price => 1, sellers => 4}),
    {ok, #{holds := [#{qty := 1}, #{qty := 1}, #{qty := 1}]}} =
        cse_sales:buy(#{order => <<"g5">>, product => <<"ones">>, qty => 3, buyer => <<"a">>}, #{}).

a_buyers_quota() ->
    product(#{max_per_buyer => 3}),
    {ok, _} = buy(<<"q1">>, <<"alice">>, 2),
    {error, buyer_quota} = buy(<<"q2">>, <<"alice">>, 2),
    {ok, _} = buy(<<"q3">>, <<"alice">>, 1),
    {error, buyer_quota} = buy(<<"q4">>, <<"alice">>, 1),
    {ok, _} = buy(<<"q5">>, <<"bob">>, 3),
    %% a failed order gives its quota back
    {error, {payment_failed, no}} = cse_sales:buy(#{order => <<"q6">>, product => <<"kb">>, qty => 1, buyer => <<"carol">>},
                                                  #{pay => fun(_) -> {error, no} end}),
    {ok, _} = buy(<<"q7">>, <<"carol">>, 3).

%% reserve/1 without a confirm: at the next clock step past hold_ttl_s its stock
%% is back; paid later, it is not sold twice but kept for a refund.
an_unpaid_hold_goes_back_to_stock() ->
    product(#{stock => 4, sellers => 1}),
    {ok, C} = ese_clock:start_link(#{run_id => <<"sales">>, step_ns => 60 * ?S}),
    unlink(C),
    {ok, #{holds := [#{seller := <<"kb-1">>, qty := 3}], total := 75_000_000}} =
        cse_sales:reserve(#{order => <<"h">>, product => <<"kb">>, qty => 3, buyer => <<"a">>}),
    {ok, {held, _}} = cse_sales:order(<<"h">>),
    #{stock := 1, held := 3} = status(<<"kb-1">>),
    {ok, _} = ese_clock:step(1),
    #{held := 3} = status(<<"kb-1">>),
    {ok, _} = ese_clock:step(2),                        %% 180 s: past its 120 s
    #{stock := 4, held := 0, holds := 0} = status(<<"kb-1">>),
    {error, {paid_not_fulfilled, #{order := <<"h">>, receipt := #{tx := 1}}}} = cse_sales:confirm(<<"h">>, #{tx => 1}),
    {error, {paid_not_fulfilled, _}} = cse_sales:confirm(<<"h">>, #{tx => 1}),
    #{refunds_due := 1, sales := 0} = cse_sales:stats(),
    #{sold := 0, stock := 4} = status(<<"kb-1">>),
    %% released by the caller instead: back at once
    {ok, _} = cse_sales:reserve(#{order => <<"r">>, product => <<"kb">>, qty => 4, buyer => <<"a">>}),
    {error, sold_out} = buy(<<"x">>, <<"b">>),
    ok = cse_sales:release(<<"r">>),
    {ok, _} = buy(<<"y">>, <<"b">>).

the_rules_hold_whatever_is_asked() ->
    product(#{min_price => 20_000_000, max_price => 40_000_000}),
    %% more than an order may take, at once
    {error, [qty_too_large]} = buy(<<"big">>, <<"a">>, 11),
    %% a price within the floor, the ceiling and the step: every seller
    ok = cse_sales:set_price(<<"kb">>, 30_000_000),
    [30_000_000 = maps:get(price, status(seq(<<"kb-">>, I))) || I <- lists:seq(1, 4)],
    %% an order at the price it was quoted before: refused
    {error, [price_changed]} = cse_sales:buy(#{order => <<"old">>, product => <<"kb">>, qty => 1, buyer => <<"a">>,
                                               price => 25_000_000}, #{}),
    {error, #{<<"kb-1">> := [below_floor]}} = cse_sales:set_price(<<"kb">>, 19_000_000),
    {error, #{<<"kb-1">> := [above_ceiling]}} = cse_sales:set_price(<<"kb">>, 41_000_000),
    {ok, #{price := 30_000_000}} = cse_sales:product(<<"kb">>),
    %% all or none: one seller refuses (safe hold), the others are put back
    {accepted, _} = gen_server:call(ese:whereis(<<"kb-3">>),
                                    {command, #{command_id => <<"h">>, idempotency_key => <<"h">>, type => safe_hold,
                                                expected_state_version => maps:get(state_version, status(<<"kb-3">>)),
                                                source_epoch => 1, deadline_sim_ns => 60 * ?S}}),
    {error, #{<<"kb-3">> := [safe_hold]}} = cse_sales:set_price(<<"kb">>, 35_000_000),
    [30_000_000 = maps:get(price, status(seq(<<"kb-">>, I))) || I <- [1, 2, 4]],
    %% goods for the held seller are refused; the others take theirs
    {error, [safe_hold]} = cse_sales:restock(<<"kb">>, 3),
    #{stock := 102} = totals().

a_seller_whose_books_do_not_add_up() ->
    product(#{stock => 8, sellers => 2}),
    ok = gen_server:call(ese:whereis(<<"kb-1">>), {fault, lost_stock}),
    #{lifecycle := safe_hold} = status(<<"kb-1">>),
    %% its stock is not sold; the other seller's is, all of it
    Rs = [buy(seq(<<"o">>, I), seq(<<"b">>, I)) || I <- lists:seq(1, 8)],
    ?assertEqual(4, length([x || {ok, #{holds := [#{seller := <<"kb-2">>}]}} <- Rs])),
    ?assertEqual(4, length([x || {error, sold_out} <- Rs])).

a_sellers_eagent_owner() ->
    _ = (catch ets:delete(cse_test_eagent)),
    ets:new(cse_test_eagent, [named_table, public, ordered_set]),
    application:set_env(ese, agent, cse_sales_entity),
    application:set_env(ese, eagent_owners, true),
    application:set_env(ese, eagent_device_api, <<"http://127.0.0.1:1/sellers">>),
    product(#{stock => 10, sellers => 2, protocols => [x402], stock_min => 3}),
    [{_, #{<<"kind">> := <<"device">>, <<"depends_on">> := [<<"kb-sellers">>], <<"api_base_url">> := Url,
           <<"metrics">> := [#{<<"name">> := <<"stock">>, <<"min">> := 3} | _], <<"description">> := Desc}}] =
        ets:lookup(cse_test_eagent, {profile, <<"kb-1">>}),
    <<"http://127.0.0.1:1/sellers/kb-1">> = Url,
    {_, _} = binary:match(Desc, <<"x402">>),
    [{_, #{<<"kind">> := <<"component">>}}] = ets:lookup(cse_test_eagent, {profile, <<"kb-sellers">>}),
    %% its commands through the device API (in eagent, after its owner's approval)
    {200, #{status := accepted}} =
        ese_device_api:handle(<<"POST">>, <<"kb-1">>, <<"commands">>, <<"{\"type\": \"restock\", \"qty\": 5}">>),
    #{stock := 10} = status(<<"kb-1">>),
    {409, #{reason_codes := [restock_too_large]}} =
        ese_device_api:handle(<<"POST">>, <<"kb-1">>, <<"commands">>, <<"{\"type\": \"restock\", \"qty\": 9999999}">>),
    %% goods lost: out of its free stock only
    {200, #{status := accepted}} =
        ese_device_api:handle(<<"POST">>, <<"kb-1">>, <<"commands">>, <<"{\"type\": \"withdraw\", \"qty\": 2}">>),
    {409, #{reason_codes := [over_free_stock]}} =
        ese_device_api:handle(<<"POST">>, <<"kb-1">>, <<"commands">>, <<"{\"type\": \"withdraw\", \"qty\": 99}">>),
    {ok, _} = cse_sales:stock_event(<<"kb">>, #{kind => received, qty => 4, ref => <<"back">>}),   %% 2 a seller
    {200, #{price := 26_000_000}} =
        ese_device_api:handle(<<"POST">>, <<"kb-1">>, <<"commands">>, <<"{\"type\": \"set_price\", \"price\": 26000000}">>),
    {409, #{error := #{<<"kb-1">> := [price_step_too_large]}}} =
        ese_device_api:handle(<<"POST">>, <<"kb-1">>, <<"commands">>, <<"{\"type\": \"set_price\", \"price\": 99000000}">>),
    %% its readings after a step
    {ok, C} = ese_clock:start_link(#{run_id => <<"sales">>, step_ns => ?S}),
    unlink(C),
    {ok, _} = ese_clock:step(1),
    %% an owner records its readings just after it answered the step
    Readings = fun() -> [R || {{readings, <<"kb-1">>, _}, R} <- ets:tab2list(cse_test_eagent)] end,
    [#{<<"stock">> := 10, <<"revenue">> := +0.0} | _] = wait_for(Readings, 100).

wait_for(F, 0) -> F();
wait_for(F, N) ->
    case F() of
        [] -> timer:sleep(10), wait_for(F, N - 1);
        R -> R
    end.

%% -- x402 ------------------------------------------------------------------------------------------

x402(Method, Path, Body, Headers) ->
    cse_x402:handle(#{method => Method, path => Path, headers => Headers, body => Body}).

payment(Req, From, Nonce, Sig) ->
    #{<<"x402Version">> => 2, <<"accepted">> => Req,
      <<"payload">> => #{<<"signature">> => Sig,
                         <<"authorization">> => #{<<"from">> => From, <<"to">> => maps:get(<<"payTo">>, Req),
                                                  <<"value">> => maps:get(<<"amount">>, Req), <<"nonce">> => Nonce,
                                                  <<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>}}}.

order(Body, Payment) ->
    x402(<<"POST">>, <<"/orders">>, Body, #{<<"payment-signature">> => cse_x402:encode(Payment)}).

selling_over_x402() ->
    ets:new(cse_test_x402, [named_table, public]),
    product(#{stock => 3, sellers => 2, protocols => [x402, direct]}),
    {ok, _} = cse_sales:add_product(#{product => <<"internal">>, stock => 5, price => 1}),
    %% the catalog: products sold over x402 only
    {200, _, #{items := [#{sku := <<"kb">>, price := 25.0, price_atomic := <<"25000000">>, in_stock := true}]}} =
        x402(<<"GET">>, <<"/catalog">>, <<>>, #{}),
    {404, _, _} = x402(<<"GET">>, <<"/catalog/internal">>, <<>>, #{}),
    %% no payment: 402, what to pay
    Body = <<"{\"sku\": \"kb\", \"qty\": 2}">>,
    {402, #{<<"payment-required">> := H}, _} = x402(<<"POST">>, <<"/orders">>, Body, #{}),
    #{<<"x402Version">> := 2, <<"resource">> := #{<<"url">> := <<"http://shop.test/orders">>,
                                                   <<"description">> := <<"2 x Keyboard">>},
      <<"accepts">> := [#{<<"scheme">> := <<"exact">>, <<"amount">> := <<"50000000">>, <<"payTo">> := ?PAY_TO,
                          <<"network">> := <<"eip155:84532">>} = Req]} = cse_x402:decode(H),
    %% paid: 201, the receipt
    Pay = payment(Req, <<"0xBuyer">>, <<"0x01">>, <<"good">>),
    {201, #{<<"payment-response">> := R}, #{order_id := Id, qty := 2, total := 50.0, payer := <<"0xBuyer">>}} =
        order(Body, Pay),
    #{<<"success">> := true, <<"transaction">> := <<"0x0x01">>} = cse_x402:decode(R),
    %% the same payment again: the same sale, not a second one
    {201, _, #{order_id := Id}} = order(Body, Pay),
    #{sold := 2} = totals(),
    %% a bad signature, a payment for another amount, a body that is not one
    {402, _, #{<<"error">> := <<"invalid_exact_evm_payload_signature">>}} =
        order(Body, payment(Req, <<"0xB">>, <<"0x02">>, <<"forged">>)),
    {402, _, #{<<"error">> := <<"the payment does not pay this order at its current price">>}} =
        order(<<"{\"sku\": \"kb\", \"qty\": 1}">>, payment(Req, <<"0xB">>, <<"0x03">>, <<"good">>)),
    {400, _, _} = x402(<<"POST">>, <<"/orders">>, Body, #{<<"payment-signature">> => <<"%%%">>}),
    #{sold := 2, held := 0, stock := 1} = totals(),
    {402, _, #{<<"error">> := <<"invalid_payload">>}} =
        order(Body, #{<<"x402Version">> => 2, <<"accepted">> => Req, <<"payload">> => #{<<"authorization">> => #{}}}),
    %% 1 left: an order of 2 is sold out, and nothing is paid
    {409, _, #{error := <<"sold out">>}} = order(Body, payment(Req, <<"0xC">>, <<"0x04">>, <<"good">>)),
    #{stock := 1, held := 0} = totals(),
    false = ets:member(cse_test_x402, <<"0x04">>),
    %% sold out everywhere: answered before the facilitator is asked at all
    {201, _, _} = order(<<"{\"sku\": \"kb\", \"qty\": 1}">>,
                        payment(cse_x402:requirements(#{price => 25_000_000}, 1), <<"0xC">>, <<"0x05">>, <<"good">>)),
    {409, _, #{error := <<"sold out">>}} = order(Body, payment(Req, <<"0xC">>, <<"0x06">>, <<"forged">>)).

%% -- A2A, paid with x402 (the A2A x402 extension) --------------------------------------------------

a2a(V, Method, Params) -> a2a(V, Method, Params, #{}).
a2a(V, Method, Params, H0) ->
    H = case V of v1 -> H0#{<<"a2a-version">> => <<"1.0">>}; v03 -> H0 end,
    {200, Hs, Body} = cse_a2a:handle(#{method => <<"POST">>, path => <<"/a2a">>, headers => H,
                                       body => iolist_to_binary(json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => 7,
                                                                             <<"method">> => Method,
                                                                             <<"params">> => Params}))}),
    %% as a client would read it: through JSON
    {Hs, json:decode(iolist_to_binary(json:encode(Body)))}.

result(V, Method, Params) -> {_, #{<<"result">> := R}} = a2a(V, Method, Params), R.

ask(V, Sku, Qty) ->
    Data = case V of
        v1 -> #{<<"data">> => #{<<"sku">> => Sku, <<"qty">> => Qty}};
        v03 -> #{<<"kind">> => <<"data">>, <<"data">> => #{<<"sku">> => Sku, <<"qty">> => Qty}}
    end,
    #{<<"messageId">> => <<"m1">>, <<"role">> => case V of v1 -> <<"ROLE_USER">>; v03 -> <<"user">> end,
      <<"parts">> => [Data]}.

paying(TaskId, Payment) ->
    #{<<"messageId">> => <<"m2">>, <<"role">> => <<"ROLE_USER">>, <<"taskId">> => TaskId, <<"parts">> => [],
      <<"metadata">> => #{<<"x402.payment.status">> => <<"payment-submitted">>, <<"x402.payment.payload">> => Payment}}.

selling_over_a2a() ->
    ets:new(cse_test_x402, [named_table, public]),
    product(#{stock => 4, sellers => 2, protocols => [x402]}),
    {ok, _} = cse_sales:add_product(#{product => <<"internal">>, stock => 5, price => 1}),
    Ext = cse_a2a:extension(),
    %% the Agent Card: the extension, required; the products sold over x402 as skills
    {200, _, #{<<"capabilities">> := #{<<"extensions">> := [#{<<"uri">> := Ext, <<"required">> := true}]},
               <<"skills">> := [#{<<"id">> := <<"kb">>, <<"description">> := <<"Buy Keyboard at 25.0 USDC", _/binary>>}],
               <<"supportedInterfaces">> := [#{<<"url">> := <<"http://shop.test/a2a">>, <<"protocolVersion">> := <<"1.0">>}]}} =
        cse_a2a:handle(#{method => <<"GET">>, path => <<"/.well-known/agent-card.json">>}),

    %% A2A 1.0: the order, then a task asking for the payment
    {Hs, #{<<"result">> := #{<<"task">> := T1}}} =
        a2a(v1, <<"SendMessage">>, #{<<"message">> => ask(v1, <<"kb">>, 2)}, #{<<"a2a-extensions">> => Ext}),
    #{<<"a2a-extensions">> := Ext} = Hs,
    #{<<"id">> := Id, <<"status">> := #{<<"state">> := <<"TASK_STATE_INPUT_REQUIRED">>,
                                        <<"message">> := #{<<"role">> := <<"ROLE_AGENT">>, <<"metadata">> := M1}}} = T1,
    #{<<"x402.payment.status">> := <<"payment-required">>,
      <<"x402.payment.required">> := #{<<"x402Version">> := 2,
                                        <<"accepts">> := [#{<<"amount">> := <<"50000000">>} = Req]}} = M1,
    %% paid: completed, the receipt and the order
    Pay = payment(Req, <<"0xA">>, <<"0xa1">>, <<"good">>),
    #{<<"task">> := #{<<"id">> := Id, <<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>,
                                                         <<"message">> := #{<<"metadata">> := M2}},
                      <<"artifacts">> := [#{<<"parts">> := [#{<<"data">> := #{<<"qty">> := 2, <<"sku">> := <<"kb">>}}]}]}} =
        result(v1, <<"SendMessage">>, #{<<"message">> => paying(Id, Pay)}),
    #{<<"x402.payment.status">> := <<"payment-completed">>,
      <<"x402.payment.receipts">> := [#{<<"success">> := true, <<"transaction">> := <<"0x0xa1">>}]} = M2,
    %% decided once: another payment for it changes nothing
    #{<<"task">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>}}} =
        result(v1, <<"SendMessage">>, #{<<"message">> => paying(Id, payment(Req, <<"0xA">>, <<"0xa2">>, <<"good">>))}),
    #{sold := 2} = totals(),
    #{<<"id">> := Id, <<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>}} =
        result(v1, <<"GetTask">>, #{<<"id">> => Id}),

    %% A2A 0.3: its shapes; a forged signature fails the task, nothing sold
    #{<<"kind">> := <<"task">>, <<"id">> := Id3, <<"status">> := #{<<"state">> := <<"input-required">>}} =
        result(v03, <<"message/send">>, #{<<"message">> => ask(v03, <<"kb">>, 1)}),
    Req1 = cse_x402:requirements(#{price => 25_000_000}, 1),
    #{<<"status">> := #{<<"state">> := <<"failed">>,
                        <<"message">> := #{<<"kind">> := <<"message">>,
                                           <<"metadata">> := #{<<"x402.payment.status">> := <<"payment-failed">>,
                                                               <<"x402.payment.error">> := <<"INVALID_PAYMENT">>}}}} =
        result(v03, <<"message/send">>, #{<<"message">> => paying(Id3, payment(Req1, <<"0xB">>, <<"0xb1">>, <<"bad">>))}),
    %% a payment for another amount: asked again, at the current price
    #{<<"id">> := Id4} = result(v03, <<"message/send">>, #{<<"message">> => ask(v03, <<"kb">>, 1)}),
    #{<<"status">> := #{<<"state">> := <<"input-required">>,
                        <<"message">> := #{<<"metadata">> := #{<<"x402.payment.error">> := <<"INVALID_PAYMENT">>}}}} =
        result(v03, <<"message/send">>, #{<<"message">> => paying(Id4, Pay)}),
    %% the buyer declines: failed
    #{<<"status">> := #{<<"state">> := <<"failed">>,
                        <<"message">> := #{<<"metadata">> := #{<<"x402.payment.status">> := <<"payment-rejected">>}}}} =
        result(v03, <<"message/send">>, #{<<"message">> => #{<<"messageId">> => <<"m3">>, <<"taskId">> => Id4,
                                                             <<"metadata">> => #{<<"x402.payment.status">> => <<"payment-rejected">>}}}),

    %% two payments for one task at once: one decides it, one sale
    #{<<"task">> := #{<<"id">> := Id5}} = result(v1, <<"SendMessage">>, #{<<"message">> => ask(v1, <<"kb">>, 1)}),
    Me = self(),
    [spawn(fun() -> Me ! {paid, result(v1, <<"SendMessage">>,
                                       #{<<"message">> => paying(Id5, payment(Req1, <<"0xC">>, N, <<"good">>))})} end)
     || N <- [<<"0xc1">>, <<"0xc2">>]],
    _ = [receive {paid, _} -> ok after 5000 -> error(timeout) end || _ <- [1, 2]],
    #{sold := 3} = totals(),
    ?assertEqual(1, length([x || N <- [<<"0xc1">>, <<"0xc2">>], ets:member(cse_test_x402, N)])),

    %% the order and its payment in one message: done at once
    #{<<"task">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>}}} =
        result(v1, <<"SendMessage">>, #{<<"message">> => (ask(v1, <<"kb">>, 1))#{
            <<"metadata">> => #{<<"x402.payment.status">> => <<"payment-submitted">>,
                                <<"x402.payment.payload">> => payment(Req1, <<"0xD">>, <<"0xd1">>, <<"good">>)}}}),
    %% sold out: rejected, nothing paid
    #{<<"task">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_REJECTED">>}}} =
        result(v1, <<"SendMessage">>, #{<<"message">> => (ask(v1, <<"kb">>, 1))#{
            <<"metadata">> => #{<<"x402.payment.status">> => <<"payment-submitted">>,
                                <<"x402.payment.payload">> => payment(Req1, <<"0xD">>, <<"0xd2">>, <<"good">>)}}}),
    false = ets:member(cse_test_x402, <<"0xd2">>),
    %% and an order alone: rejected at once, no payment asked for
    #{<<"task">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_REJECTED">>, <<"message">> := #{<<"metadata">> := M6}}}} =
        result(v1, <<"SendMessage">>, #{<<"message">> => ask(v1, <<"kb">>, 1)}),
    false = is_map_key(<<"x402.payment.required">>, M6),
    {409, _, #{error := <<"sold out">>}} = x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"kb\", \"qty\": 1}">>, #{}),

    %% JSON-RPC's errors
    {_, #{<<"error">> := #{<<"code">> := -32001}}} = a2a(v1, <<"GetTask">>, #{<<"id">> => <<"nope">>}),
    {_, #{<<"error">> := #{<<"code">> := -32601}}} = a2a(v1, <<"Fly">>, #{}),
    {_, #{<<"error">> := #{<<"code">> := -32602}}} = a2a(v1, <<"SendMessage">>, #{<<"message">> => ask(v1, <<"internal">>, 1)}),
    {_, #{<<"error">> := #{<<"code">> := -32602}}} = a2a(v1, <<"SendMessage">>, #{<<"message">> => ask(v1, <<"kb">>, 0)}),
    {_, #{<<"error">> := #{<<"code">> := -32009}}} = a2a(v03, <<"GetTask">>, #{}, #{<<"a2a-version">> => <<"2.0">>}),
    {200, _, #{<<"error">> := #{<<"code">> := -32700}}} =
        cse_a2a:handle(#{method => <<"POST">>, path => <<"/a2a">>, headers => #{}, body => <<"{nope">>}).

%% With a durable store and restore_on_start, a node started again sells as
%% before: its sellers (the keepers), its products, prices and managers (the desk).
products_come_back_after_a_restart_test() ->
    Dir = filename:join("/tmp", "ese-sales-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(ese, store_dir, Dir),
    application:set_env(ese, restore_on_start, true),
    try
        S1 = setup(),
        product(#{stock => 10, sellers => 3, protocols => [x402], max_per_buyer => 3}),
        {ok, Before} = buy(<<"before">>, <<"a">>, 2),
        ok = cse_sales:set_price(<<"kb">>, 30_000_000),
        %% held, its payment outside (an external checkout), when the node stops
        {ok, _} = cse_sales:reserve(#{order => <<"held">>, product => <<"kb">>, qty => 1, buyer => <<"c">>}),
        cleanup(S1),
        S2 = setup(),
        {ok, #{price := 30_000_000, sellers := {<<"kb-1">>, <<"kb-2">>, <<"kb-3">>}, protocols := [x402]}} =
            cse_sales:product(<<"kb">>),
        wait_for(fun() -> [x || lists:all(fun(I) -> is_pid(ese:whereis(seq(<<"kb-">>, I))) end, [1, 2, 3])] end, 100),
        #{sold := 2, held := 1, stock := 7} = totals(),
        %% a paid order's outcome, again, with no second sale
        {ok, Before} = buy(<<"before">>, <<"a">>, 2),
        %% the held one is confirmed after the restart
        {ok, #{qty := 1}} = cse_sales:confirm(<<"held">>, #{tx => <<"0xext">>}),
        %% the buyer's quota: 2 of 3 taken before
        {error, buyer_quota} = buy(<<"q">>, <<"a">>, 2),
        true = is_pid(ese_mgr:whereis(<<"kb-sellers">>)),
        {error, exists} = cse_sales:add_product(#{product => <<"kb">>, stock => 1, price => 1}),
        {ok, #{price := 30_000_000}} = cse_sales:buy(#{order => <<"after">>, product => <<"kb">>, qty => 1,
                                                       buyer => <<"b">>}, #{}),
        #{sold := 4} = totals(),
        cleanup(S2)
    after
        application:unset_env(ese, store_dir),
        application:unset_env(ese, restore_on_start),
        os:cmd("rm -rf " ++ Dir)
    end.

%% x402's amount is in the asset's smallest unit: a price in USD cents is scaled to
%% USDC's 6 decimals; a currency the asset does not stand for is not sold over x402.
x402_pays_in_the_assets_units() ->
    {ok, _} = cse_sales:add_product(#{product => <<"usd">>, name => <<"Cable">>, stock => 5, price => 1_250,
                                      currency => <<"USD">>, decimals => 2, protocols => [x402]}),
    {ok, _} = cse_sales:add_product(#{product => <<"eur">>, stock => 5, price => 1_000, currency => <<"EUR">>,
                                      decimals => 2, protocols => [x402]}),
    {ok, _} = cse_sales:add_product(#{product => <<"fine">>, stock => 5, price => 1_000_000_000_000_001,
                                      currency => <<"USDC">>, decimals => 18, protocols => [x402]}),
    {ok, _} = cse_sales:add_product(#{product => <<"round">>, stock => 5, price => 2_000_000_000_000_000_000,
                                      currency => <<"USDC">>, decimals => 18, protocols => [x402]}),
    %% 12.50 USD, twice: 25 USDC, 25,000,000 of its units
    {402, #{<<"payment-required">> := H}, _} = x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"usd\", \"qty\": 2}">>, #{}),
    #{<<"accepts">> := [#{<<"amount">> := <<"25000000">>}]} = cse_x402:decode(H),
    %% the same over A2A
    #{<<"status">> := #{<<"message">> := #{<<"metadata">> := #{<<"x402.payment.required">> := #{<<"accepts">> := [#{<<"amount">> := <<"12500000">>}]}}}}} =
        maps:get(<<"task">>, result(v1, <<"SendMessage">>, #{<<"message">> => ask(v1, <<"usd">>, 1)})),
    %% 2 USDC at 18 decimals: paid as 2,000,000
    {402, #{<<"payment-required">> := H2}, _} = x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"round\", \"qty\": 1}">>, #{}),
    #{<<"accepts">> := [#{<<"amount">> := <<"2000000">>}]} = cse_x402:decode(H2),
    %% EUR, and a precision USDC cannot pay: not sold over x402
    {200, _, #{items := Items}} = x402(<<"GET">>, <<"/catalog">>, <<>>, #{}),
    [<<"round">>, <<"usd">>] = lists:sort([S || #{sku := S} <- Items]),
    {404, _, #{error := <<"not payable over x402", _/binary>>}} = x402(<<"GET">>, <<"/catalog/eur">>, <<>>, #{}),
    {404, _, _} = x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"fine\", \"qty\": 1}">>, #{}).

%% -- the review's findings ----------------------------------------------------------------------------

%% An order finished while a second request for it was in its check: the second gets
%% its outcome, and it is not paid again.
an_order_finished_while_another_checked_it() ->
    product(#{}),
    Me = self(),
    C = counters:new(1, []),
    Pay = #{pay => fun(_) -> counters:add(C, 1, 1), {ok, #{}} end},
    Order = #{order => <<"race">>, product => <<"kb">>, qty => 1, buyer => <<"b">>},
    B = spawn(fun() -> Me ! {b, cse_sales:buy(Order, Pay#{check => fun() -> Me ! checking, receive go -> ok end end})} end),
    receive checking -> ok end,
    {ok, Sale} = cse_sales:buy(Order, Pay),
    B ! go,
    {ok, Sale} = receive {b, R} -> R after 5000 -> error(timeout) end,
    1 = counters:get(C, 1),
    #{sold := 1} = totals(),
    #{failed := 0} = cse_sales:stats().

%% A settlement that did not answer may have paid: the order is kept (unsettled), not
%% released, failed or paid again; sent again, the same answer.
a_settlement_that_did_not_answer() ->
    ets:new(cse_test_x402, [named_table, public]),
    product(#{stock => 2, sellers => 1, protocols => [x402]}),
    Lost = payment(cse_x402:requirements(#{price => 25_000_000}, 1), <<"0xL">>, <<"0xl1">>, <<"lost">>),
    Body = <<"{\"sku\": \"kb\", \"qty\": 1}">>,
    {502, H, #{code := payment_outcome_unknown}} = order(Body, Lost),
    false = is_map_key(<<"payment-response">>, H),
    {502, _, #{code := payment_outcome_unknown}} = order(Body, Lost),
    #{unsettled := 1, sales := 0, failed := 0} = cse_sales:stats(),
    #{held := 1, sold := 0} = totals().

%% A seller too slow for the desk's timeout is asked again with the same key: its one
%% outcome, never a hold left behind or a sale taken for failed.
a_slow_seller_is_asked_again() ->
    Cfg = persistent_term:get({cse_sales, cfg}),
    persistent_term:put({cse_sales, cfg}, Cfg#{command_timeout_ms => 100}),
    product(#{stock => 3, sellers => 1}),
    P = ese:whereis(<<"kb-1">>),
    ok = sys:suspend(P),
    spawn(fun() -> timer:sleep(150), sys:resume(P) end),
    {ok, _} = buy(<<"slow">>, <<"a">>),
    #{sold := 1, held := 0, stock := 2} = totals(),
    #{refunds_due := 0} = cse_sales:stats().

%% The per-buyer rate counts the connecting peer, not the payment's claimed payer: junk
%% claiming a victim's address does not shut the victim out, nor does a rotating payer escape it.
the_rate_counts_peers_not_claimed_payers() ->
    ets:new(cse_test_x402, [named_table, public]),
    Cfg = persistent_term:get({cse_sales, cfg}),
    persistent_term:put({cse_sales, cfg}, Cfg#{buyer_rate_per_s => 2}),
    product(#{stock => 5, sellers => 1, protocols => [x402]}),
    Req = cse_x402:requirements(#{price => 25_000_000}, 1),
    Body = <<"{\"sku\": \"kb\", \"qty\": 1}">>,
    From = fun(Peer, Payer, Nonce, Sig) ->
               {S, _, _} = cse_x402:handle(#{method => <<"POST">>, path => <<"/orders">>, body => Body, peer => Peer,
                                             headers => #{<<"payment-signature">> =>
                                                              cse_x402:encode(payment(Req, Payer, Nonce, Sig))}}),
               S
           end,
    %% an attacker's peer, junk in the victim's name, then in rotating names: limited
    Junk = [From(<<"10.0.0.66">>, <<"0xVictim">>, <<"0xj", (integer_to_binary(I))/binary>>, <<"bad">>) || I <- [1, 2, 3]]
        ++ [From(<<"10.0.0.66">>, <<"0xR", (integer_to_binary(I))/binary>>, <<"0xr", (integer_to_binary(I))/binary>>, <<"bad">>)
            || I <- [1, 2]],
    ?assert(length([x || 429 <- Junk]) >= 1),            %% 5 at 2 a second, even across a second's edge
    %% the victim, from its own peer: sold
    201 = From(<<"10.0.0.7">>, <<"0xVictim">>, <<"0xv1">>, <<"good">>).

%% Held orders come back with a durable store even when their products do not
%% (restore_on_start false): releasing one, or the desk's tidying, does not crash it.
held_orders_without_their_product_after_a_restart_test() ->
    Dir = filename:join("/tmp", "ese-norestore-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(ese, store_dir, Dir),
    try
        S1 = setup(),
        product(#{stock => 3, sellers => 1}),
        {ok, _} = cse_sales:reserve(#{order => <<"held">>, product => <<"kb">>, qty => 1, buyer => <<"c">>}),
        cleanup(S1),
        S2 = setup(),
        {error, unknown_product} = cse_sales:product(<<"kb">>),
        {ok, {held, _}} = cse_sales:order(<<"held">>),
        ok = cse_sales:release(<<"held">>),
        {error, unknown_order} = cse_sales:order(<<"held">>),
        Desk = whereis(cse_sales),
        timer:sleep(1100),                                  %% a tidy
        Desk = whereis(cse_sales),
        cleanup(S2)
    after
        application:unset_env(ese, store_dir),
        os:cmd("rm -rf " ++ Dir)
    end.

%% A buyer's quota on disk adds up whatever order concurrent orders write it in.
quotas_on_disk_add_up_test() ->
    Dir = filename:join("/tmp", "ese-quota-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(ese, store_dir, Dir),
    application:set_env(ese, restore_on_start, true),
    try
        S1 = setup(),
        product(#{stock => 200, sellers => 4, max_per_buyer => 100}),
        Me = self(),
        [spawn(fun() -> Me ! {q, buy(seq(<<"q">>, I), <<"q">>)} end) || I <- lists:seq(1, 50)],
        50 = length([x || _ <- lists:seq(1, 50), {ok, _} <- [receive {q, R} -> R after 10_000 -> error(timeout) end]]),
        cleanup(S1),
        S2 = setup(),
        [{_, 50}] = ets:lookup(cse_sales_quota, {<<"kb">>, <<"q">>}),
        cleanup(S2)
    after
        application:unset_env(ese, store_dir),
        application:unset_env(ese, restore_on_start),
        os:cmd("rm -rf " ++ Dir)
    end.

%% Orders whose settlement did not answer, reconciled by settling the same authorization
%% again (it settles once): settled now, paid. Any refusal stays unknown, for a person:
%% "expired", "insufficient funds" or "already used" are also what a first settlement
%% that went through leaves behind.
unsettled_orders_are_reconciled() ->
    ets:new(cse_test_x402, [named_table, public]),
    Cfg = persistent_term:get({cse_sales, cfg}),
    persistent_term:put({cse_sales, cfg}, Cfg#{reconcile_every_s => 1}),
    product(#{stock => 5, sellers => 1, protocols => [x402]}),
    Req = cse_x402:requirements(#{price => 25_000_000}, 1),
    Body = <<"{\"sku\": \"kb\", \"qty\": 1}">>,
    Once = payment(Req, <<"0xA">>, <<"0xa1">>, <<"lost_once">>),
    Refused = payment(Req, <<"0xB">>, <<"0xb1">>, <<"lost_then_refused">>),
    Late = payment(Req, <<"0xC">>, <<"0xc1">>, <<"late">>),
    [{502, _, #{order_id := OnceId}}, {502, _, #{order_id := RefusedId}}, {502, _, #{order_id := LateId}}] =
        [order(Body, P) || P <- [Once, Refused, Late]],
    3 = length(cse_sales:unsettled()),
    #{held := 3} = totals(),
    %% a round or two: the one that settles now is paid, and the same payment sent again gets its sale
    wait(fun() -> length(cse_sales:unsettled()) =:= 2 end, 300),
    {ok, {done, {ok, _}}} = cse_sales:order(OnceId),
    {201, _, #{order_id := OnceId}} = order(Body, Once),
    %% refused ("insufficient funds") and "already used": unknown, kept, for a person
    timer:sleep(2500),
    [LateId, RefusedId] = lists:sort([O || #{order := O} <- cse_sales:unsettled()]),
    {error, outcome_must_be_paid_or_not_paid} = cse_sales:reconcile(RefusedId, unknown),
    [_, _] = cse_sales:unsettled(),
    %% two at once on one order: one of them acts
    Me = self(),
    [spawn(fun() -> Me ! {r, cse_sales:reconcile(RefusedId, not_paid)} end) || _ <- [1, 2]],
    Rs = [receive {r, R} -> R after 5000 -> error(timeout) end || _ <- [1, 2]],
    [ok] = [R || R <- Rs, R =/= {error, not_unsettled}],
    {error, unknown_order} = cse_sales:order(RefusedId),
    {ok, #{order := LateId}} = cse_sales:reconcile(LateId, {paid, #{<<"transaction">> => <<"0xfound">>}}),
    [] = cse_sales:unsettled(),
    #{sold := 2, held := 0, stock := 3} = totals(),
    #{unsettled := 3, sales := 2, refunds_due := 0} = cse_sales:stats().

wait(_, 0) -> error(timeout);
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(20), wait(F, N - 1) end.

%% A checkout of several lines (eagent's ACP and UCP): every line held or none, one
%% payment for all, each confirmed; decided once; an unknown payment keeps every line,
%% resolved together.
a_checkout_of_several_lines() ->
    product(#{}),
    {ok, _} = cse_sales:add_product(#{product => <<"mouse">>, stock => 1, price => 5_000_000, sellers => 1}),
    C = counters:new(1, []),
    Pay = #{pay => fun(Held) -> counters:add(C, 1, 1), 2 = length(Held), {ok, #{tx => <<"0xpaid">>}} end},
    Lines = fun(Base, L) -> [#{order => <<Base/binary, "-", (integer_to_binary(I))/binary>>, product => P, qty => Q,
                               buyer => <<"b">>} || {I, {P, Q}} <- lists:zip(lists:seq(1, length(L)), L)] end,
    C1 = Lines(<<"c1">>, [{<<"kb">>, 2}, {<<"mouse">>, 1}]),
    {ok, [#{qty := 2, receipt := #{tx := <<"0xpaid">>}}, #{qty := 1}] = R1} = cse_sales:buy_lines(C1, Pay),
    1 = counters:get(C, 1),
    {ok, R1} = cse_sales:buy_lines(C1, Pay),                    %% decided once
    1 = counters:get(C, 1),
    %% a line sold out: refused before any check or payment, nothing held
    {error, sold_out} = cse_sales:buy_lines(Lines(<<"c2">>, [{<<"kb">>, 1}, {<<"mouse">>, 1}]), Pay),
    %% a line refused while holding: the lines held before it given back
    {error, [qty_too_large]} = cse_sales:buy_lines(Lines(<<"c3">>, [{<<"kb">>, 1}, {<<"kb">>, 11}]), Pay),
    #{held := 0, sold := 2} = totals(),
    %% a check that refused: invalid_payment, as for one line
    {error, {invalid_payment, bad_mandate}} =
        cse_sales:buy_lines(Lines(<<"c6">>, [{<<"kb">>, 1}, {<<"kb">>, 1}]), #{check => fun() -> {error, bad_mandate} end}),
    {error, {invalid_payment, bad_mandate}} =
        cse_sales:buy(#{order => <<"c7">>, product => <<"kb">>, qty => 1, buyer => <<"b">>},
                      #{check => fun() -> {error, bad_mandate} end}),
    %% a payment that failed: every line released
    {error, {payment_failed, declined}} =
        cse_sales:buy_lines(Lines(<<"c4">>, [{<<"kb">>, 1}, {<<"kb">>, 1}]), #{pay => fun(_) -> {error, declined} end}),
    #{held := 0} = totals(),
    %% a payment whose outcome is unknown: every line kept, resolved together
    C5 = Lines(<<"c5">>, [{<<"kb">>, 1}, {<<"kb">>, 3}]),
    {error, {payment_outcome_unknown, #{lines := [<<"c5-1">>, <<"c5-2">>]}}} =
        cse_sales:buy_lines(C5, #{pay => fun(_) -> {unknown, timeout} end}),
    2 = length(cse_sales:unsettled()),
    %% sent again: the first answer's own shape, every line
    {error, {payment_outcome_unknown, #{lines := [<<"c5-1">>, <<"c5-2">>], why := timeout}}} =
        cse_sales:buy_lines(C5, Pay),
    {group, [{<<"c5-1">>, {ok, _}}, {<<"c5-2">>, {ok, _}}]} = cse_sales:reconcile(<<"c5-2">>, {paid, #{tx => 1}}),
    [] = cse_sales:unsettled(),
    {ok, [_, _]} = cse_sales:buy_lines(C5, Pay),
    #{held := 0, sold := 6} = totals(),
    1 = counters:get(C, 1).

%% Unsettled orders decided by the chain (chain_rpc; a stand-in node): the nonce used by
%% a transfer to us, paid; used for another payee, or unused past its window, not paid;
%% unused and still valid, settled again (no answer: still unknown).
orders_decided_by_the_chain_test_() ->
    {timeout, 30, fun orders_decided_by_the_chain/0}.

orders_decided_by_the_chain() ->
    S = setup(),
    ets:new(cse_test_x402, [named_table, public]),
    ets:new(cse_test_chain, [named_table, public, bag]),
    Dir = filename:basedir(user_cache, "ese-chain-test"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "c"},
                                  {server_root, Dir}, {document_root, Dir}, {modules, [cse_test_chain_httpd]}]),
    [{port, Port}] = httpd:info(H, [port]),
    try
        application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                         chain_rpc => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port))}),
        Cfg = persistent_term:get({cse_sales, cfg}),
        persistent_term:put({cse_sales, cfg}, Cfg#{reconcile_every_s => 1}),
        product(#{stock => 5, sellers => 1, protocols => [x402]}),
        Req = cse_x402:requirements(#{price => 25_000_000}, 1),
        Body = <<"{\"sku\": \"kb\", \"qty\": 1}">>,
        Pay = fun(Nonce, ValidBefore) ->
                  P = payment(Req, <<"0xAbc">>, Nonce, <<"lost">>),
                  #{<<"payload">> := #{<<"authorization">> := A} = PL} = P,
                  %% valid from ten minutes ago, as a wallet signs it
                  After = integer_to_binary(erlang:system_time(second) - 600),
                  P#{<<"payload">> := PL#{<<"authorization">> := A#{<<"validBefore">> := ValidBefore,
                                                                     <<"validAfter">> := After}}}
              end,
        Nonce = fun(C) -> <<"0x", (binary:copy(<<C>>, 64))/binary>> end,
        Ours = Nonce($1), Elsewhere = Nonce($2), Expired = Nonce($3), Valid = Nonce($4),
        Transfer = fun(To, V) -> #{<<"address">> => maps:get(<<"asset">>, Req),
                                   <<"topics">> => [<<"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef">>,
                                                    word(<<"0xabc">>), word(To)],
                                   <<"data">> => <<"0x", (integer_to_binary(V, 16))/binary>>} end,
        ets:insert(cse_test_chain, [{{used, Ours}}, {{tx, Ours}, <<"0xt1">>}, {{receipt, <<"0xt1">>}, [Transfer(?PAY_TO, 25_000_000)]},
                                    {{used, Elsewhere}}, {{tx, Elsewhere}, <<"0xt2">>},
                                    {{receipt, <<"0xt2">>}, [Transfer(<<"0x00000000000000000000000000000000000000bb">>, 25_000_000)]}]),
        [{502, _, #{order_id := OursId}}, {502, _, #{order_id := ElseId}}, {502, _, #{order_id := ExpId}},
         {502, _, #{order_id := ValidId}}] =
            [order(Body, P) || P <- [Pay(Ours, <<"9999999999">>), Pay(Elsewhere, <<"9999999999">>),
                                     Pay(Expired, <<"1">>), Pay(Valid, <<"9999999999">>)]],
        4 = length(cse_sales:unsettled()),
        wait(fun() -> length(cse_sales:unsettled()) =:= 1 end, 300),
        {ok, {done, {ok, #{receipt := #{<<"transaction">> := <<"0xt1">>}}}}} = cse_sales:order(OursId),
        {error, unknown_order} = cse_sales:order(ElseId),
        {error, unknown_order} = cse_sales:order(ExpId),
        [#{order := ValidId}] = cse_sales:unsettled(),
        #{sold := 1, held := 1} = totals()
    after
        inets:stop(httpd, H),
        application:unset_env(cse, x402),
        ets:delete(cse_test_chain),
        cleanup(S)
    end.

word(<<"0x", H/binary>>) -> <<"0x", (binary:copy(<<"0">>, 64 - byte_size(H)))/binary, (string:lowercase(H))/binary>>.

%% A payment taken for goods not delivered is owed back: refunded by the desk through
%% x402 (refund_with cse_x402: the seller's signer pays the payer, the facilitator
%% settles), or left to a person when it is not an x402 payment.
refunds_are_paid_back() ->
    ets:new(cse_test_x402, [named_table, public]),
    application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                     refund_signer => {cse_test_signer, #{address => ?PAY_TO}}}),
    Cfg = persistent_term:get({cse_sales, cfg}),
    persistent_term:put({cse_sales, cfg}, Cfg#{refund_with => cse_x402, reconcile_every_s => 1}),
    product(#{stock => 4, sellers => 1}),
    {ok, C} = ese_clock:start_link(#{run_id => <<"sales">>, step_ns => 60 * ?S}),
    unlink(C),
    Hold = fun(Id, Q) -> {ok, _} = cse_sales:reserve(#{order => Id, product => <<"kb">>, qty => Q, buyer => <<"b">>}) end,
    Hold(<<"r1">>, 2),
    Hold(<<"r2">>, 1),
    {ok, _} = ese_clock:step(3),                        %% their holds expire
    Paid = #{<<"success">> => true, <<"transaction">> => <<"0xpaid">>, <<"network">> => <<"eip155:84532">>,
             <<"payer">> => <<"0xBuyer">>, <<"amount">> => <<"50000000">>,
             <<"asset">> => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>},
    {error, {paid_not_fulfilled, _}} = cse_sales:confirm(<<"r1">>, Paid),
    {error, {paid_not_fulfilled, _}} = cse_sales:confirm(<<"r2">>, #{card => <<"ch_1">>}),
    %% the x402 one paid back by the desk: 50 USDC to its payer, settled once
    wait(fun() -> [St || #{order := <<"r1">>, status := St} <- cse_sales:refunds()] =:= [refunded] end, 200),
    [#{refund_receipt := #{<<"to">> := <<"0xBuyer">>, <<"amount">> := <<"50000000">>,
                           <<"transaction">> := <<"0x0x", _/binary>>}}] =
        [Rf || #{order := <<"r1">>} = Rf <- cse_sales:refunds()],
    %% the other is not x402: a person's
    wait(fun() -> [St || #{order := <<"r2">>, status := St} <- cse_sales:refunds()] =:= [manual] end, 200),
    ok = cse_sales:refunded(<<"r2">>, #{card_refund => <<"re_1">>}),
    {error, already_refunded} = cse_sales:refunded(<<"r2">>, #{}),
    {error, no_refund} = cse_sales:refunded(<<"nope">>, #{}),
    %% a refund whose settlement did not answer: the same refund payment sent again, never a second
    application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                     refund_signer => {cse_test_signer, #{address => ?PAY_TO, mode => lost_once}}}),
    Hold(<<"r3">>, 1),
    {ok, _} = ese_clock:step(3),
    {error, {paid_not_fulfilled, _}} = cse_sales:confirm(<<"r3">>, Paid),
    wait(fun() -> [St || #{order := <<"r3">>, status := St} <- cse_sales:refunds()] =:= [refunded] end, 400),
    [#{attempts := 1, state := #{payload := #{<<"payload">> := #{<<"authorization">> := #{<<"nonce">> := N3}}}}}] =
        [Rf || #{order := <<"r3">>} = Rf <- cse_sales:refunds()],
    %% one refund nonce tried twice, settled once
    [{{tried, N3}}] = ets:lookup(cse_test_x402, {tried, N3}),
    true = ets:member(cse_test_x402, N3),
    #{refunds_due := 3, refunds_paid := 3} = cse_sales:stats().

%% The desk for its operators (cse_admin), through the same routing the HTTP fronts use.
the_operators_api() ->
    product(#{min_price => 20_000_000}),
    Call = fun(M, Path, Token, Body) ->
               H = case Token of none -> #{}; _ -> #{<<"authorization">> => <<"Bearer ", Token/binary>>} end,
               {Code, _, B} = cse_x402_httpd:serve(#{method => M, path => Path, headers => H, body => Body}),
               {Code, case B of {raw, _, Bin} -> Bin; _ -> json:decode(iolist_to_binary(json:encode(B))) end}
           end,
    %% closed until a token is set
    {403, _} = Call(<<"GET">>, <<"/admin/stats">>, none, <<>>),
    {403, _} = Call(<<"GET">>, <<"/metrics">>, none, <<>>),
    application:set_env(cse, admin_token, <<"secret-1">>),
    application:set_env(cse, metrics_token, <<"m-2">>),
    {401, _} = Call(<<"GET">>, <<"/admin/stats">>, none, <<>>),
    {401, _} = Call(<<"GET">>, <<"/admin/stats">>, <<"secret-2">>, <<>>),
    {401, _} = Call(<<"GET">>, <<"/admin/stats">>, <<"m-2">>, <<>>),
    {200, #{<<"sales">> := 0, <<"products">> := [_]}} = Call(<<"GET">>, <<"/admin/stats">>, <<"secret-1">>, <<>>),
    %% products: one more, a price, goods arriving; a price below the floor refused
    {201, #{<<"product">> := <<"cable">>}} =
        Call(<<"POST">>, <<"/admin/products">>, <<"secret-1">>,
             <<"{\"product\": \"cable\", \"stock\": 6, \"price\": 2000000, \"sellers\": 2, \"protocols\": [\"x402\"]}">>),
    {200, #{<<"products">> := [_, _]}} = Call(<<"GET">>, <<"/admin/products">>, <<"secret-1">>, <<>>),
    {200, _} = Call(<<"POST">>, <<"/admin/products/kb/price">>, <<"secret-1">>, <<"{\"price\": 30000000}">>),
    {409, #{<<"error">> := #{<<"kb-1">> := [<<"below_floor">>]}}} =
        Call(<<"POST">>, <<"/admin/products/kb/price">>, <<"secret-1">>, <<"{\"price\": 19000000}">>),
    {200, _} = Call(<<"POST">>, <<"/admin/products/kb/restock">>, <<"secret-1">>, <<"{\"qty\": 4}">>),
    {400, _} = Call(<<"POST">>, <<"/admin/products">>, <<"secret-1">>, <<"{\"product\": \"x\", \"protocols\": [\"no_such_protocol_zz\"]}">>),
    %% orders, reconciliation and refunds
    {ok, _} = buy(<<"o1">>, <<"a">>),
    {200, #{<<"order">> := <<"o1">>, <<"state">> := <<"done">>, <<"result">> := <<"ok">>,
            <<"sale">> := #{<<"qty">> := 1}}} = Call(<<"GET">>, <<"/admin/orders/o1">>, <<"secret-1">>, <<>>),
    {409, #{<<"error">> := <<"unknown_order">>}} = Call(<<"GET">>, <<"/admin/orders/nope">>, <<"secret-1">>, <<>>),
    {200, #{<<"unsettled">> := []}} = Call(<<"GET">>, <<"/admin/unsettled">>, <<"secret-1">>, <<>>),
    {409, _} = Call(<<"POST">>, <<"/admin/orders/o1/reconcile">>, <<"secret-1">>, <<"{\"outcome\": \"maybe\"}">>),
    {200, #{<<"refunds">> := []}} = Call(<<"GET">>, <<"/admin/refunds">>, <<"secret-1">>, <<>>),
    {409, #{<<"error">> := <<"no_refund">>}} = Call(<<"POST">>, <<"/admin/refunds/o1/refunded">>, <<"secret-1">>, <<"{}">>),
    %% Prometheus: with its own token, or the admin's
    {200, Text} = Call(<<"GET">>, <<"/metrics">>, <<"m-2">>, <<>>),
    {200, _} = Call(<<"GET">>, <<"/metrics">>, <<"secret-1">>, <<>>),
    [_ | _] = binary:matches(Text, <<"cse_product_stock{product=\"kb\"} 103">>),
    [_ | _] = binary:matches(Text, <<"cse_sales_sales 1">>),
    [_ | _] = binary:matches(Text, <<"# TYPE cse_sales_in_flight gauge">>).

%% A fair drop (cse_drop): no sale before it opens or while its window takes entries; at
%% the window's end a draw, as many winners as the stock allows; then only the winners,
%% once each; after the claim window, the rest to everyone. Its entries over x402.
a_fair_drop() ->
    {ok, Drop} = cse_drop:start_link(), unlink(Drop),
    try
        product(#{stock => 3, sellers => 1, protocols => [x402]}),
        Buy = fun(Id, B) -> cse_sales:buy(#{order => Id, product => <<"kb">>, qty => 1, buyer => B}, #{}) end,
        ok = cse_drop:open(#{drop => <<"d1">>, product => <<"kb">>, opens_at => erlang:system_time(second) + 1,
                             window_s => 2, claim_s => 2}),
        {error, drop_not_open} = Buy(<<"pre">>, <<"b1">>),
        {error, {not_entering, before}} = cse_drop:enter(<<"d1">>, <<"b1">>),
        %% its window, by the drop's own clock (whole seconds), not a sleep's
        wait(fun() -> case cse_drop:info(<<"d1">>) of {ok, #{phase := window}} -> true; _ -> false end end, 150),
        %% the window: entries (one each, a second no more), no sale
        Bs = [<<"b", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 10)],
        [{ok, entered} = cse_drop:enter(<<"d1">>, B) || B <- Bs],
        {ok, entered} = cse_drop:enter(<<"d1">>, <<"B1">>),
        {202, _, _} = x402(<<"POST">>, <<"/drops/d1/entries">>, <<"{\"buyer\": \"0xLate\"}">>, #{}),
        {error, drop_window_open} = Buy(<<"win">>, <<"b1">>),
        {200, _, #{entries := 11}} = x402(<<"GET">>, <<"/drops/d1">>, <<>>, #{}),
        %% the draw: three winners of eleven
        wait(fun() -> case cse_drop:info(<<"d1">>) of {ok, #{phase := claim}} -> true; _ -> false end end, 300),
        {ok, #{winners := 3, won := 3}} = cse_drop:info(<<"d1">>),
        Won = [B || B <- [<<"0xlate">> | Bs], cse_drop:status(<<"d1">>, B) =:= won],
        Lost = [B || B <- [<<"0xlate">> | Bs], cse_drop:status(<<"d1">>, B) =:= lost],
        {3, 8} = {length(Won), length(Lost)},
        [W1 | _] = Won,
        [L1 | _] = Lost,
        {ok, _} = Buy(<<"c1">>, W1),
        {claimed, 1} = cse_drop:status(<<"d1">>, W1),
        {error, already_claimed} = Buy(<<"c2">>, W1),
        {error, not_selected} = Buy(<<"c3">>, L1),
        {200, _, #{status := lost}} = x402(<<"GET">>, <<"/drops/d1/entries/", L1/binary>>, <<>>, #{}),
        %% the claim window over: what the winners left, to everyone
        wait(fun() -> case cse_drop:info(<<"d1">>) of {ok, #{phase := over}} -> true; _ -> false end end, 200),
        {ok, _} = Buy(<<"c4">>, L1),
        {ok, _} = Buy(<<"c5">>, <<"someone">>),
        {error, sold_out} = Buy(<<"c6">>, <<"someone-else">>)
    after
        Ref = monitor(process, Drop), exit(Drop, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end
    end.

%% The warehouse's events (an ERP's): goods received restocked; goods lost withdrawn from free
%% stock only, a shortfall reported; each event once by its ref; the books still adding up.
the_warehouse_events() ->
    product(#{stock => 10, sellers => 2}),
    {ok, _} = buy(<<"s1">>, <<"a">>, 2),
    {ok, _} = cse_sales:reserve(#{order => <<"h1">>, product => <<"kb">>, qty => 3, buyer => <<"b">>}),
    {ok, #{free := 5, held := 3, sold := 2, withdrawn := 0}} = cse_sales:stock_report(<<"kb">>),
    %% four lost: out of the five free
    Shrink = fun(Q, Ref) -> cse_sales:stock_event(<<"kb">>, #{kind => shrink, qty => Q, ref => Ref}) end,
    {ok, #{applied := 4, shortfall := 0}} = Shrink(4, <<"r1">>),
    {ok, #{applied := 4, shortfall := 0}} = Shrink(4, <<"r1">>),          %% sent again: once
    {ok, #{free := 1, held := 3, sold := 2, withdrawn := 4}} = cse_sales:stock_report(<<"kb">>),
    %% five more lost, one free: four short (held and sold goods are not taken back)
    {ok, #{applied := 1, shortfall := 4}} = Shrink(5, <<"r2">>),
    {ok, #{free := 0, held := 3, withdrawn := 5}} = cse_sales:stock_report(<<"kb">>),
    %% goods arrived
    {ok, #{applied := 6}} = cse_sales:stock_event(<<"kb">>, #{kind => received, qty => 6, ref => <<"r3">>}),
    {ok, #{free := 6}} = cse_sales:stock_report(<<"kb">>),
    {error, malformed_event} = cse_sales:stock_event(<<"kb">>, #{kind => stolen, qty => 1, ref => <<"r4">>}),
    {error, unknown_product} = cse_sales:stock_event(<<"nope">>, #{kind => shrink, qty => 1, ref => <<"r5">>}),
    %% every seller's books still add up: none in safe hold
    [?assertNotEqual(safe_hold, maps:get(lifecycle, status(<<"kb-", (integer_to_binary(I))/binary>>))) || I <- [1, 2]],
    %% the same through the operators' API
    application:set_env(cse, admin_token, <<"t-1">>),
    Admin = fun(M, Path, Body) ->
                {C, _, B} = cse_x402_httpd:serve(#{method => M, path => Path, body => Body,
                                                   headers => #{<<"authorization">> => <<"Bearer t-1">>}}),
                {C, json:decode(iolist_to_binary(json:encode(B)))}
            end,
    {200, #{<<"applied">> := 2}} = Admin(<<"POST">>, <<"/admin/products/kb/stock_events">>,
                                         <<"{\"kind\": \"shrink\", \"qty\": 2, \"ref\": \"r6\"}">>),
    {200, #{<<"free">> := 4, <<"withdrawn">> := 7}} = Admin(<<"GET">>, <<"/admin/products/kb/stock">>, <<>>).
