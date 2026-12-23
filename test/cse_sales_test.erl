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
      {timeout, 30, fun a_drop_survives_a_restart/0},
      {timeout, 30, fun a_drop_with_an_entry_fee/0},
      fun selling_upto/0,
      {timeout, 60, fun selling_over_batch_settlement/0},
      {timeout, 60, fun batch_settlement_refunds_and_owners/0},
      {timeout, 60, fun a_quiet_buyers_withdrawal_claimed/0},
      {timeout, 60, fun buying_over_batch_settlement/0},
      {timeout, 60, fun the_test_console/0},
      fun the_warehouse_events/0,
      fun the_sales_feed/0]}.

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
    {409, _, #{error := <<"sold out">>}} = order(Body, payment(Req, <<"0xC">>, <<"0x06">>, <<"forged">>)),
    %% in the sales feed as sold over x402, with the settlement as its receipt
    {Feed, _} = cse_sales:sales_feed(0, 100),
    [#{protocol := <<"x402">>, receipt := #{<<"transaction">> := _}} | _] = [E || #{kind := sale} = E <- Feed].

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

%% A drop with a durable store: entries, the draw it missed, winners and claims, all kept
%% across restarts of cse_drop, which holds a draw due while it was down when it starts.
a_drop_survives_a_restart() ->
    Dir = filename:join(filename:basedir(user_cache, "ese-drop-test"), integer_to_list(erlang:unique_integer([positive]))),
    %% the store_dir cse_drop sees at its start (the desk's own store stays in memory)
    Start = fun() ->
        application:set_env(ese, store_dir, Dir),
        {ok, D} = cse_drop:start_link(), unlink(D),
        application:unset_env(ese, store_dir),
        D
    end,
    Stop = fun(D) -> Ref = monitor(process, D), exit(D, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end,
    try
        product(#{stock => 2, sellers => 1}),
        D1 = Start(),
        ok = cse_drop:open(#{drop => <<"d2">>, product => <<"kb">>, window_s => 2, claim_s => 30}),
        Bs = [<<"b", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 5)],
        [{ok, entered} = cse_drop:enter(<<"d2">>, B) || B <- Bs],
        %% down through the window's end: the draw missed, held when it starts again
        Stop(D1),
        timer:sleep(2_500),
        D2 = Start(),
        {ok, #{entries := 5}} = cse_drop:info(<<"d2">>),
        wait(fun() -> case cse_drop:info(<<"d2">>) of {ok, #{phase := claim}} -> true; _ -> false end end, 100),
        {ok, #{winners := 2, won := 2}} = cse_drop:info(<<"d2">>),
        [W1, W2] = [B || B <- Bs, cse_drop:status(<<"d2">>, B) =:= won],
        {ok, _} = cse_sales:buy(#{order => <<"c1">>, product => <<"kb">>, qty => 1, buyer => W1}, #{}),
        {claimed, 1} = cse_drop:status(<<"d2">>, W1),
        %% and again: the same winners, the claim kept
        Stop(D2),
        D3 = Start(),
        {claimed, 1} = cse_drop:status(<<"d2">>, W1),
        won = cse_drop:status(<<"d2">>, W2),
        {ok, #{winners := 2, entries := 5}} = cse_drop:info(<<"d2">>),
        {error, already_claimed} = cse_sales:buy(#{order => <<"c2">>, product => <<"kb">>, qty => 1, buyer => W1}, #{}),
        Stop(D3)
    after
        persistent_term:erase({cse_drop, durable}),
        file:del_dir_r(Dir)
    end.

%% A drop whose entries cost a fee (a bot's thousand addresses cost a thousand fees): an entry
%% is an x402 payment of the fee, the payer it proves the entry; nothing charged twice, nor to
%% a buyer already in; a settlement that did not answer asked about when the payment comes
%% again; every loser's fee paid back after the draw (refund_losers).
a_drop_with_an_entry_fee() ->
    ets:new(cse_test_x402, [named_table, public]),
    application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                     refund_signer => {cse_test_signer, #{address => ?PAY_TO}}}),
    Cfg = persistent_term:get({cse_sales, cfg}),
    persistent_term:put({cse_sales, cfg}, Cfg#{refund_with => cse_x402, reconcile_every_s => 1}),
    {ok, Drop} = cse_drop:start_link(), unlink(Drop),
    try
        product(#{stock => 1, sellers => 1, protocols => [x402]}),
        ok = cse_drop:open(#{drop => <<"d3">>, product => <<"kb">>, window_s => 3, claim_s => 2,
                             entry_fee => 100_000, refund_losers => true}),
        wait(fun() -> case cse_drop:info(<<"d3">>) of {ok, #{phase := window}} -> true; _ -> false end end, 150),
        {error, entry_fee_required} = cse_drop:enter(<<"d3">>, <<"0xa">>),
        Path = <<"/drops/d3/entries">>,
        %% no payment: what an entry costs
        {402, #{<<"payment-required">> := _}, #{<<"accepts">> := [#{<<"amount">> := <<"100000">>} = Req]}} =
            x402(<<"POST">>, Path, <<"{}">>, #{}),
        Enter = fun(From, Nonce, Sig) ->
            x402(<<"POST">>, Path, <<"{}">>, #{<<"payment-signature">> => cse_x402:encode(payment(Req, From, Nonce, Sig))})
        end,
        %% not the fee: refused
        Wrong = Req#{<<"amount">> => <<"1">>},
        {402, _, _} = x402(<<"POST">>, Path, <<"{}">>,
                           #{<<"payment-signature">> => cse_x402:encode(payment(Wrong, <<"0xA">>, <<"0x0">>, <<"good">>))}),
        {402, _, _} = Enter(<<"0xA">>, <<"0x00">>, <<"bad">>),
        %% paid: the payer is in; a second payment from it is not charged
        {202, #{<<"payment-response">> := _}, #{buyer := <<"0xa">>, status := entered}} = Enter(<<"0xA">>, <<"0x01">>, <<"good">>),
        {200, _, #{status := entered}} = Enter(<<"0xA">>, <<"0x02">>, <<"good">>),
        false = ets:member(cse_test_x402, <<"0x02">>),
        {202, _, _} = Enter(<<"0xB">>, <<"0x03">>, <<"good">>),
        %% its settlement unanswered: not in; the same payment again, asked about, settled once: in
        {502, _, #{code := payment_outcome_unknown}} = Enter(<<"0xC">>, <<"0x04">>, <<"lost_once">>),
        not_entered = cse_drop:status(<<"d3">>, <<"0xc">>),
        {202, _, #{status := entered}} = Enter(<<"0xC">>, <<"0x04">>, <<"lost_once">>),
        {ok, #{entries := 3}} = cse_drop:info(<<"d3">>),
        %% the draw: one winner of three; both losers' fees paid back to them
        wait(fun() -> case cse_drop:info(<<"d3">>) of {ok, #{phase := claim}} -> true; _ -> false end end, 300),
        Lost = [B || B <- [<<"0xa">>, <<"0xb">>, <<"0xc">>], cse_drop:status(<<"d3">>, B) =:= lost],
        2 = length(Lost),
        wait(fun() -> length([x || #{order := <<"drop-fee-d3-", _/binary>>, status := refunded} <- cse_sales:refunds()]) =:= 2 end,
             300),
        Paid = lists:sort([string:lowercase(To) || #{order := <<"drop-fee-d3-", _/binary>>,
                                   refund_receipt := #{<<"to">> := To, <<"amount">> := <<"100000">>}} <- cse_sales:refunds()]),
        Paid = lists:sort(Lost),
        %% fees are no sales: their refunds are not in the sales feed
        {Feed, _} = cse_sales:sales_feed(0, 1000),
        [] = [E || #{order := <<"drop-fee-", _/binary>>} = E <- Feed]
    after
        Ref = monitor(process, Drop), exit(Drop, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end
    end.

%% x402's upto (schemes [exact, upto]): a buyer's Permit2 ceiling for 5; 3 left, so 3 sold
%% and paid for, the settlement for 3's price; sold out then, nothing settled; a ceiling not
%% the order's refused; an unanswered settlement settled once by asking again.
selling_upto() ->
    ets:new(cse_test_x402, [named_table, public]),
    Fac = <<"0x00000000000000000000000000000000000000fa">>,
    Base = application:get_env(cse, x402, #{}),
    try
        product(#{stock => 3, sellers => 2, protocols => [x402]}),
        %% not offered: upto refused
        {402, _, #{<<"accepts">> := [#{<<"scheme">> := <<"exact">>}]}} =
            x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"kb\", \"qty\": 5}">>, #{}),
        application:set_env(cse, x402, Base#{schemes => [exact, upto], upto_facilitator_address => Fac}),
        {402, _, #{<<"accepts">> := [_, #{<<"scheme">> := <<"upto">>, <<"amount">> := <<"125000000">>,
                                          <<"extra">> := #{<<"facilitatorAddress">> := Fac}} = Up]}} =
            x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"kb\", \"qty\": 5}">>, #{}),
        Permit = fun(Req, From, Nonce, Sig) ->
            #{<<"x402Version">> => 2, <<"accepted">> => Req,
              <<"payload">> => #{<<"signature">> => Sig,
                                 <<"permit2Authorization">> =>
                                     #{<<"permitted">> => #{<<"token">> => maps:get(<<"asset">>, Req),
                                                            <<"amount">> => maps:get(<<"amount">>, Req)},
                                       <<"from">> => From, <<"spender">> => <<"0x4020A4f3b7b90ccA423B9fabCc0CE57C6C240002">>,
                                       <<"nonce">> => Nonce, <<"deadline">> => <<"9999999999">>,
                                       <<"witness">> => #{<<"to">> => maps:get(<<"payTo">>, Req), <<"facilitator">> => Fac,
                                                          <<"validAfter">> => <<"0">>}}}}
        end,
        Body5 = <<"{\"sku\": \"kb\", \"qty\": 5}">>,
        %% a ceiling for 4, sent for 5: not this order's
        {402, _, _} = order(Body5, Permit(Up#{<<"amount">> => <<"100000000">>}, <<"0xU1">>, <<"0xp0">>, <<"good">>)),
        %% up to 5: the 3 left, 3's price settled
        {201, #{<<"payment-response">> := PR}, #{qty := 3, total := 75.0}} = order(Body5, Permit(Up, <<"0xU1">>, <<"0xp1">>, <<"good">>)),
        #{<<"amount">> := <<"75000000">>} = cse_x402:decode(PR),
        [{_, <<"75000000">>}] = ets:lookup(cse_test_x402, <<"0xp1">>),
        %% sold out: nothing settled
        {409, _, _} = order(Body5, Permit(Up, <<"0xU2">>, <<"0xp2">>, <<"good">>)),
        [] = ets:lookup(cse_test_x402, <<"0xp2">>),
        %% an unanswered settlement: kept, then settled once (asked again)
        ok = cse_sales:restock(<<"kb">>, 2),
        Cfg = persistent_term:get({cse_sales, cfg}),
        persistent_term:put({cse_sales, cfg}, Cfg#{reconcile_every_s => 1}),
        Body2 = <<"{\"sku\": \"kb\", \"qty\": 2}">>,
        Up2 = cse_x402:upto_requirements(element(2, cse_sales:product(<<"kb">>)), 2),
        {502, _, #{order_id := Id}} = order(Body2, Permit(Up2, <<"0xU3">>, <<"0xp3">>, <<"lost_once">>)),
        wait(fun() -> case cse_sales:order(Id) of {ok, {done, {ok, _}}} -> true; _ -> false end end, 300),
        [{_, <<"50000000">>}] = ets:lookup(cse_test_x402, <<"0xp3">>)
    after
        application:set_env(cse, x402, Base)
    end.

%% x402's batch-settlement (cse_channels, schemes [exact, batch]): a deposit with its first
%% voucher, then vouchers only (no transfer); a voucher resent sold once; a voucher not the
%% next one answered with the channel's state (a corrective 402); a channel not ours, or a
%% deposit below the least, refused. Claimed in a batch and swept; the ledger kept across a
%% restart; a buyer's withdraw request claimed at once; claims signed by the seller's own
%% typed-data signer when the facilitator is not the receiver authorizer.
selling_over_batch_settlement() ->
    ets:new(cse_test_x402, [named_table, public]),
    ets:new(cse_test_typed, [named_table, public]),
    Base = application:get_env(cse, x402, #{}),
    Auth = <<"0x00000000000000000000000000000000000000f1">>,
    Usdc = <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>,
    Dir = filename:join(filename:basedir(user_cache, "ese-channels-test"), integer_to_list(erlang:unique_integer([positive]))),
    Start = fun() ->
        application:set_env(ese, store_dir, Dir),
        {ok, Ch} = cse_channels:start_link(), unlink(Ch),
        application:unset_env(ese, store_dir),
        Ch
    end,
    Stop = fun(Ch) -> Ref = monitor(process, Ch), exit(Ch, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end,
    HDir = filename:basedir(user_cache, "ese-typed-test"),
    ok = filelib:ensure_dir(filename:join(HDir, "x")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "t"},
                                  {server_root, HDir}, {document_root, HDir}, {modules, [cse_test_typed_httpd]}]),
    [{port, Port}] = httpd:info(H, [port]),
    Cfg = fun(Cid, A) -> #{<<"payer">> => <<"0xBuyer">>, <<"payerAuthorizer">> => <<"0xBuyer">>, <<"receiver">> => ?PAY_TO,
                           <<"receiverAuthorizer">> => A, <<"token">> => Usdc, <<"withdrawDelay">> => 3600, <<"salt">> => Cid} end,
    Pay = fun(Req, Cid, A, Max, Deposit0) ->
        {Deposit, DSig} = case Deposit0 of {Dp, Sg} -> {Dp, Sg}; Dp -> {Dp, <<"good">>} end,
        PL = #{<<"type">> => case Deposit of 0 -> <<"voucher">>; _ -> <<"deposit">> end, <<"channelConfig">> => Cfg(Cid, A),
               <<"voucher">> => #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(Max), <<"signature">> => <<"good">>}},
        PL1 = case Deposit of
            0 -> PL;
            _ -> PL#{<<"deposit">> => #{<<"amount">> => integer_to_binary(Deposit),
                                        <<"authorization">> => #{<<"erc3009Authorization">> =>
                                                                     #{<<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>,
                                                                       <<"salt">> => <<"0x01">>, <<"signature">> => DSig}}}}
        end,
        order(<<"{\"sku\": \"kb\", \"qty\": 1}">>, #{<<"x402Version">> => 2, <<"accepted">> => Req, <<"payload">> => PL1})
    end,
    P = 25_000_000,
    application:set_env(cse, x402, Base#{schemes => [exact, batch], batch_receiver_authorizer => Auth, batch_tick_ms => 50,
                                         claim_every_s => 3600, claim_above => 10_000_000_000,
                                         batch_min_deposit => <<"100000000">>}),
    Ch1 = Start(),
    try
        product(#{stock => 20, sellers => 2, protocols => [x402]}),
        %% offered: the receiver authorizer, the least withdraw delay and deposit
        {402, _, #{<<"accepts">> := [_, #{<<"scheme">> := <<"batch-settlement">>, <<"amount">> := <<"25000000">>,
                                          <<"extra">> := #{<<"receiverAuthorizer">> := Auth, <<"withdrawDelay">> := 3600,
                                                           <<"minDeposit">> := <<"100000000">>}} = Req]}} =
            x402(<<"POST">>, <<"/orders">>, <<"{\"sku\": \"kb\", \"qty\": 1}">>, #{}),
        C1 = <<"0xc1">>,
        %% a deposit below the least; a channel whose receiver authorizer is not ours
        {402, _, _} = Pay(Req, C1, Auth, P, 1_000_000),
        {402, _, _} = Pay(Req, C1, <<"0xbad">>, P, 200_000_000),
        %% the deposit and the first voucher: the deposit settled, the order sold
        {201, #{<<"payment-response">> := R1}, #{qty := 1}} = Pay(Req, C1, Auth, P, 200_000_000),
        #{<<"transaction">> := <<"0xdeposit-0xc1">>, <<"amount">> := <<"200000000">>,
          <<"extra">> := #{<<"chargedAmount">> := <<"25000000">>,
                           <<"channelState">> := #{<<"chargedCumulativeAmount">> := <<"25000000">>,
                                                   <<"balance">> := <<"200000000">>}}} = cse_x402:decode(R1),
        %% the next voucher: no transfer; the same voucher again: the same sale, charged once
        {201, #{<<"payment-response">> := R2}, _} = Pay(Req, C1, Auth, 2 * P, 0),
        #{<<"transaction">> := <<>>} = cse_x402:decode(R2),
        {201, _, _} = Pay(Req, C1, Auth, 2 * P, 0),
        {ok, #{charged := 50_000_000}} = cse_channels:channel(C1),
        %% not the next one: the channel's state, to resync
        {402, _, #{<<"error">> := <<"invalid_batch_settlement_evm_cumulative_amount_mismatch">>,
                   <<"accepts">> := [_, #{<<"extra">> := #{<<"channelState">> := #{<<"chargedCumulativeAmount">> := <<"50000000">>},
                                                           <<"voucherState">> := #{<<"signedMaxClaimable">> := <<"50000000">>}}}]}} =
            Pay(Req, C1, Auth, 4 * P, 0),
        %% claimed in one batch (the facilitator authorizes: no signature of ours), then swept
        {ok, #{claimed := 1, swept := true}} = cse_channels:claim_now(),
        #{claimed := 50_000_000, swept := 50_000_000} = cse_test_facilitator:bs(C1),
        [#{<<"claims">> := [#{<<"totalClaimed">> := <<"50000000">>}]} = Claim1] = ets:lookup_element(cse_test_x402, bs_claims, 2),
        false = is_map_key(<<"claimAuthorizerSignature">>, Claim1),
        %% a restart: the ledger kept
        Stop(Ch1),
        Ch2 = Start(),
        {ok, #{charged := 50_000_000, claimed := 50_000_000}} = cse_channels:channel(C1),
        {201, _, _} = Pay(Req, C1, Auth, 3 * P, 0),
        %% the buyer asks to withdraw: its next voucher tells, and it is claimed at once
        cse_test_facilitator:bs_withdraw(C1),
        {201, _, _} = Pay(Req, C1, Auth, 4 * P, 0),
        wait(fun() -> maps:get(claimed, cse_test_facilitator:bs(C1)) =:= 100_000_000 end, 200),
        %% a deposit whose settlement did not answer: kept, then settled again and charged once
        SalesCfg = persistent_term:get({cse_sales, cfg}),
        persistent_term:put({cse_sales, cfg}, SalesCfg#{reconcile_every_s => 1}),
        {502, _, #{order_id := Lost}} = Pay(Req, <<"0xc3">>, Auth, P, {200_000_000, <<"lost_once">>}),
        {ok, #{charged := 0}} = cse_channels:channel(<<"0xc3">>),      %% verified, not charged
        wait(fun() -> case cse_sales:order(Lost) of {ok, {done, {ok, _}}} -> true; _ -> false end end, 300),
        {ok, #{charged := 25_000_000, balance := 200_000_000}} = cse_channels:channel(<<"0xc3">>),
        Stop(Ch2),
        %% the seller's own receiver authorizer: each claim batch signed by its typed-data signer
        Own = <<"0x00000000000000000000000000000000000000f2">>,
        application:set_env(cse, x402, Base#{schemes => [exact, batch], batch_tick_ms => 50, claim_every_s => 3600,
                                             claim_above => 10_000_000_000, batch_min_deposit => <<"100000000">>,
                                             batch_authorizer_signer => #{url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port)),
                                                                          address => Own, token => <<"t">>}}),
        Ch3 = Start(),
        Req2 = cse_x402:batch_requirements(element(2, cse_sales:product(<<"kb">>)), 1),
        #{<<"extra">> := #{<<"receiverAuthorizer">> := Own}} = Req2,
        {201, _, _} = Pay(Req2, <<"0xc2">>, Own, P, 200_000_000),
        %% 0xc3 (the facilitator's) is no channel this config can authorize: left out, raised
        {ok, #{claimed := 1}} = cse_channels:claim_now(),
        {ok, #{claimed := 0}} = cse_channels:channel(<<"0xc3">>),
        #{<<"claimAuthorizerSignature">> := <<"0x", _/binary>>} = lists:last(ets:lookup_element(cse_test_x402, bs_claims, 2)),
        [{request, #{<<"account">> := Own, <<"typed_data">> := #{<<"primaryType">> := <<"ClaimBatch">>,
            <<"message">> := #{<<"claims">> := [#{<<"channelId">> := <<"0xc2">>, <<"totalClaimed">> := <<"25000000">>}]}}}}] =
            ets:lookup(cse_test_typed, request),
        Stop(Ch3)
    after
        application:set_env(cse, x402, Base),
        persistent_term:erase({cse_channels, durable}),
        inets:stop(httpd, H),
        file:del_dir_r(Dir)
    end.

%% Batch-settlement, phase 2: an order not delivered paid back from its channel's escrow (the
%% charge claimed first, the refund's nonce the channel's); what is left of the deposit short
%% of it, paid as any x402 refund; a refund whose answer was lost never sent again blind (and
%% no other refund on that channel meanwhile), taken as paid once the channel's nonce moved;
%% refunds signed by the seller's own authorizer; a channel kept by another node forwarded there.
batch_settlement_refunds_and_owners() ->
    ets:new(cse_test_x402, [named_table, public]),
    ets:new(cse_test_typed, [named_table, public]),
    Base = application:get_env(cse, x402, #{}),
    Auth = <<"0x00000000000000000000000000000000000000f1">>,
    Usdc = <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>,
    HDir = filename:basedir(user_cache, "ese-typed-test"),
    ok = filelib:ensure_dir(filename:join(HDir, "x")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "t"},
                                  {server_root, HDir}, {document_root, HDir}, {modules, [cse_test_typed_httpd]}]),
    [{port, Port}] = httpd:info(H, [port]),
    Pay = fun(Req, Cid, A, Max, Deposit) ->
        Cfg = #{<<"payer">> => <<"0xBuyer">>, <<"payerAuthorizer">> => <<"0xBuyer">>, <<"receiver">> => ?PAY_TO,
                <<"receiverAuthorizer">> => A, <<"token">> => Usdc, <<"withdrawDelay">> => 3600, <<"salt">> => Cid},
        PL = #{<<"type">> => case Deposit of 0 -> <<"voucher">>; _ -> <<"deposit">> end, <<"channelConfig">> => Cfg,
               <<"voucher">> => #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => integer_to_binary(Max), <<"signature">> => <<"good">>}},
        PL1 = case Deposit of
            0 -> PL;
            _ -> PL#{<<"deposit">> => #{<<"amount">> => integer_to_binary(Deposit),
                                        <<"authorization">> => #{<<"erc3009Authorization">> =>
                                                                     #{<<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>,
                                                                       <<"salt">> => <<"0x01">>, <<"signature">> => <<"good">>}}}}
        end,
        {S, Hs, B} = order(<<"{\"sku\": \"kb\", \"qty\": 1}">>, #{<<"x402Version">> => 2, <<"accepted">> => Req, <<"payload">> => PL1}),
        {S, case Hs of #{<<"payment-response">> := R} -> cse_x402:decode(R); _ -> none end, B}
    end,
    Refund = fun(Receipt, State) ->
        cse_x402:refund(#{order => <<"r">>, receipt => Receipt, qty => 1, unfulfilled => 1, state => State})
    end,
    P = 25_000_000,
    Env = Base#{schemes => [exact, batch], batch_receiver_authorizer => Auth, batch_tick_ms => 3_600_000,
                claim_every_s => 3600, claim_above => 10_000_000_000, batch_min_deposit => <<"100000000">>,
                refund_signer => {cse_test_signer, #{address => ?PAY_TO}}},
    application:set_env(cse, x402, Env),
    {ok, Ch} = cse_channels:start_link(), unlink(Ch),
    try
        product(#{stock => 50, sellers => 2, protocols => [x402]}),
        {ok, Prod} = cse_sales:product(<<"kb">>),
        Req = cse_x402:batch_requirements(Prod, 1),
        C1 = <<"0xc1">>,
        %% paid back from the escrow: the charge claimed in the same action, nonce 0
        {201, R1, _} = Pay(Req, C1, Auth, P, 200_000_000),
        {ok, #{<<"to">> := <<"0xbuyer">>, <<"amount">> := <<"25000000">>, <<"channelId">> := C1}} = Refund(R1, undefined),
        #{balance := 175_000_000, claimed := 25_000_000, refund_nonce := 1} = cse_test_facilitator:bs(C1),
        [#{<<"refundNonce">> := <<"0">>, <<"claims">> := [#{<<"totalClaimed">> := <<"25000000">>}]} = Rf1] =
            ets:lookup_element(cse_test_x402, bs_refunds, 2),
        false = is_map_key(<<"refundAuthorizerSignature">>, Rf1),
        {ok, #{balance := 175_000_000, refund_nonce := 1, total_claimed := 25_000_000}} = cse_channels:channel(C1),
        %% a deposit spent to its last unit: the refund paid as any x402 refund (the seller's refund signer)
        C2 = <<"0xc2">>,
        {201, _, _} = Pay(Req, C2, Auth, P, 100_000_000),
        [{201, _, _} = Pay(Req, C2, Auth, K * P, 0) || K <- [2, 3]],
        {201, R2, _} = Pay(Req, C2, Auth, 4 * P, 0),
        {ok, #{<<"to">> := <<"0xbuyer">>, <<"transaction">> := <<"0x0x", _/binary>>}} = Refund(R2, undefined),
        #{refund_nonce := 0} = cse_test_facilitator:bs(C2),
        %% a refund whose answer is lost (it paid): not sent again, no other refund on the channel
        {201, R3, _} = Pay(Req, C1, Auth, 2 * P, 0),
        ets:insert(cse_test_x402, {bs_refund_lost_once}),
        {retry, facilitator_unavailable, #{lost_nonce := 1} = Lost} = Refund(R3, undefined),
        {failed, {refund_outcome_unknown, C1, 1}} = Refund(R3, Lost),
        {failed, {channel_refund_unknown, C1, 1}} = Refund(R1, undefined),   %% another order's, same channel
        %% the buyer's next voucher brings the channel's nonce (2): the lost one paid
        {201, R4, _} = Pay(Req, C1, Auth, 3 * P, 0),
        {ok, #{<<"inferred">> := _}} = Refund(R3, Lost),
        2 = length(ets:lookup_element(cse_test_x402, bs_refunds, 2)),
        {ok, _} = Refund(R4, undefined),
        Stop = fun() -> Ref = monitor(process, Ch), exit(Ch, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end,
        Stop(),
        %% the seller's own authorizer: the refund and its claim signed by its typed-data signer
        Own = <<"0x00000000000000000000000000000000000000f2">>,
        application:set_env(cse, x402, maps:remove(batch_receiver_authorizer, Env#{batch_authorizer_signer =>
            #{url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port)), address => Own, token => <<"t">>}})),
        {ok, Ch2} = cse_channels:start_link(), unlink(Ch2),
        Req2 = cse_x402:batch_requirements(Prod, 1),
        {201, R5, _} = Pay(Req2, <<"0xc5">>, Own, P, 200_000_000),
        {ok, _} = Refund(R5, undefined),
        #{<<"refundAuthorizerSignature">> := <<"0x", _/binary>>, <<"claimAuthorizerSignature">> := <<"0x", _/binary>>} =
            lists:last(ets:lookup_element(cse_test_x402, bs_refunds, 2)),
        [{request, #{<<"typed_data">> := #{<<"primaryType">> := Last}}}] = ets:lookup(cse_test_typed, request),
        true = lists:member(Last, [<<"Refund">>, <<"ClaimBatch">>]),
        %% a channel another node keeps (sales_nodes): forwarded there; that node not answering, 503
        application:set_env(cse, sales_nodes, [node(), 'cse_nowhere@nohost']),
        Far = hd([Cid || I <- lists:seq(1, 64), Cid <- [<<"0xf", (integer_to_binary(I))/binary>>],
                         cse_channels:owner(Cid) =:= 'cse_nowhere@nohost']),
        {503, _, #{code := channel_owner_unavailable}} = Pay(Req2, Far, Own, P, 200_000_000),
        application:unset_env(cse, sales_nodes),
        Ref2 = monitor(process, Ch2), exit(Ch2, shutdown), receive {'DOWN', Ref2, _, _, _} -> ok end
    after
        application:unset_env(cse, sales_nodes),
        application:set_env(cse, x402, Base),
        persistent_term:erase({cse_channels, durable}),
        inets:stop(httpd, H)
    end.

%% A buyer that stops buying and asks to withdraw (chain_rpc): its channel read on the chain
%% (pendingWithdrawals), its vouchers claimed before the withdrawal can take them; none claimed
%% while the chain shows no withdrawal.
a_quiet_buyers_withdrawal_claimed() ->
    ets:new(cse_test_x402, [named_table, public]),
    ets:new(cse_test_chain, [named_table, public]),
    Base = application:get_env(cse, x402, #{}),
    Auth = <<"0x00000000000000000000000000000000000000f1">>,
    Dir = filename:basedir(user_cache, "ese-chain-test"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "c"},
                                  {server_root, Dir}, {document_root, Dir}, {modules, [cse_test_chain_httpd]}]),
    [{port, Port}] = httpd:info(H, [port]),
    application:set_env(cse, x402, Base#{schemes => [exact, batch], batch_receiver_authorizer => Auth, batch_tick_ms => 50,
                                         claim_every_s => 3600, claim_above => 10_000_000_000, batch_min_deposit => <<"1">>,
                                         batch_watch_s => 1,
                                         chain_rpc => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port))}),
    {ok, Ch} = cse_channels:start_link(), unlink(Ch),
    try
        product(#{stock => 10, sellers => 1, protocols => [x402]}),
        {ok, Prod} = cse_sales:product(<<"kb">>),
        Req = cse_x402:batch_requirements(Prod, 1),
        Cid = <<"0x00000000000000000000000000000000000000000000000000000000000000c9">>,
        Cfg = #{<<"payer">> => <<"0xQuiet">>, <<"payerAuthorizer">> => <<"0xQuiet">>, <<"receiver">> => ?PAY_TO,
                <<"receiverAuthorizer">> => Auth, <<"token">> => maps:get(<<"asset">>, Req), <<"withdrawDelay">> => 3600,
                <<"salt">> => Cid},
        Deposit = #{<<"x402Version">> => 2, <<"accepted">> => Req,
                    <<"payload">> => #{<<"type">> => <<"deposit">>, <<"channelConfig">> => Cfg,
                                       <<"voucher">> => #{<<"channelId">> => Cid, <<"maxClaimableAmount">> => <<"25000000">>,
                                                          <<"signature">> => <<"good">>},
                                       <<"deposit">> => #{<<"amount">> => <<"100000000">>,
                                                          <<"authorization">> => #{<<"erc3009Authorization">> =>
                                                              #{<<"validAfter">> => <<"0">>, <<"validBefore">> => <<"9999999999">>,
                                                                <<"salt">> => <<"0x01">>, <<"signature">> => <<"good">>}}}}},
        {201, _, _} = order(<<"{\"sku\": \"kb\", \"qty\": 1}">>, Deposit),
        %% no withdrawal on the chain: nothing claimed through a watch round
        timer:sleep(1500),
        #{claimed := 0} = cse_test_facilitator:bs(Cid),
        %% the buyer starts a timed withdrawal, and sends nothing more: read on the chain, claimed
        <<"0x", Hex/binary>> = Cid,
        ets:insert(cse_test_chain, {{withdrawal, Hex}, 75_000_000, 1_700_000_000}),
        wait(fun() -> maps:get(claimed, cse_test_facilitator:bs(Cid)) =:= 25_000_000 end, 200),
        {ok, #{withdraw_requested_at := 1_700_000_000}} = cse_channels:channel(Cid),
        Ref = monitor(process, Ch), exit(Ch, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end
    after
        application:set_env(cse, x402, Base),
        inets:stop(httpd, H)
    end.

%% eSE's buyer on batch-settlement (cse_wallet with channels, cse_buyer_channels), against
%% eSE's seller: the channel opened with a deposit, then vouchers only; topped up when the
%% deposit is spent; the budget counting each price; a ledger behind the seller's resynced
%% from the seller's corrective 402 (a voucher it signed) and paid again; a seller's state
%% above the ledger with no voucher of the buyer's not adopted; no channels policy: exact.
buying_over_batch_settlement() ->
    ets:new(cse_test_x402, [named_table, public]),
    ets:new(cse_test_typed, [named_table, public]),
    Base = application:get_env(cse, x402, #{}),
    Auth = <<"0x00000000000000000000000000000000000000f1">>,
    Me = <<"0x00000000000000000000000000000000000000b0">>,
    HDir = filename:basedir(user_cache, "ese-typed-test"),
    ok = filelib:ensure_dir(filename:join(HDir, "x")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "t"},
                                  {server_root, HDir}, {document_root, HDir}, {modules, [cse_test_typed_httpd]}]),
    [{port, Port}] = httpd:info(H, [port]),
    application:set_env(cse, x402, Base#{schemes => [exact, batch], batch_receiver_authorizer => Auth,
                                         batch_tick_ms => 3_600_000, batch_min_deposit => <<"50000000">>}),
    {ok, Ch} = cse_channels:start_link(), unlink(Ch),
    {ok, W} = cse_wallet:start_link(), unlink(W),
    Signer = {cse_signer_typed, #{url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port)), address => Me,
                                  token => <<"t">>}},
    Shop = fun(M, <<"http://cse.test", Path/binary>>, Hs, B) ->
                   {S, RHs, Body} = cse_x402:handle(#{method => M, path => Path, headers => Hs, body => B, peer => <<"127.0.0.1">>}),
                   {ok, S, RHs, iolist_to_binary(json:encode(Body))}
           end,
    Buy = fun(Who) -> cse_x402_client:request(Who, <<"POST">>, <<"http://cse.test/orders">>,
                                              #{<<"sku">> => <<"kb">>, <<"qty">> => 1}, #{http => Shop}) end,
    try
        product(#{stock => 50, sellers => 2, protocols => [x402]}),
        ok = cse_wallet:open(<<"agent">>, #{signer => Signer, max_per_payment => 50_000_000, max_per_period => 1_000_000_000,
                                            channels => #{deposit => 100_000_000, max_deposit => 200_000_000}}),
        %% the first: a deposit (100) and the first voucher; three more, vouchers only
        {ok, #{status := 201, receipt := #{<<"transaction">> := <<"0xdeposit-", _/binary>>}}} = Buy(<<"agent">>),
        [{ok, #{status := 201, receipt := #{<<"transaction">> := <<>>}}} = Buy(<<"agent">>) || _ <- [2, 3, 4]],
        [{Key, #{id := Cid, charged := 100_000_000, balance := 100_000_000}}] = ets:tab2list(cse_buyer_channels),
        {ok, #{charged := 100_000_000}} = cse_channels:channel(Cid),
        %% the fifth needs more than is deposited: topped up (another deposit, the same channel)
        {ok, #{status := 201, receipt := #{<<"transaction">> := <<"0xdeposit-", _/binary>>}}} = Buy(<<"agent">>),
        {ok, #{charged := 125_000_000, balance := 200_000_000}} = cse_buyer_channels:channel(Key),
        #{balance := 200_000_000} = cse_test_facilitator:bs(Cid),
        #{spent := 125_000_000} = cse_wallet:spent(<<"agent">>),
        %% the typed data signed: an EIP-3009 ReceiveWithAuthorization to the deposit collector, Vouchers
        Requests = [T || {request, #{<<"typed_data">> := #{<<"primaryType">> := T}}} <- ets:tab2list(cse_test_typed)],
        true = Requests =/= [],
        %% the ledger ahead of the seller's (a payment whose outcome was not known, which the seller
        %% never had): its corrective 402 is adopted (less than the ledger), and the order paid again
        {ok, C0} = cse_buyer_channels:channel(Key),
        true = ets:insert(cse_buyer_channels, {Key, C0#{charged := 150_000_000,
                                                         vouchers := (maps:get(vouchers, C0))#{150_000_000 => <<"0xlost">>}}}),
        {ok, #{status := 201, receipt := #{<<"extra">> := #{<<"channelState">> := #{<<"chargedCumulativeAmount">> := <<"150000000">>}}}}} =
            Buy(<<"agent">>),
        {ok, #{charged := 150_000_000}} = cse_buyer_channels:channel(Key),
        {ok, #{charged := 150_000_000}} = cse_channels:channel(Cid),
        %% a seller's state above the ledger: adopted with a voucher this buyer signed at it, not without
        {ok, #{vouchers := Vs}} = cse_buyer_channels:channel(Key),
        Mismatch = fun(M, Sig) -> #{<<"error">> => <<"invalid_batch_settlement_evm_cumulative_amount_mismatch">>,
                                    <<"accepts">> => [#{<<"scheme">> => <<"batch-settlement">>,
                                                        <<"extra">> => #{<<"channelState">> => #{<<"chargedCumulativeAmount">> => integer_to_binary(M)},
                                                                         <<"voucherState">> => #{<<"signedMaxClaimable">> => integer_to_binary(M),
                                                                                                 <<"signature">> => Sig}}}]} end,
        {ok, C1} = cse_buyer_channels:channel(Key),
        true = ets:insert(cse_buyer_channels, {Key, C1#{charged := 125_000_000}}),
        ok = cse_buyer_channels:resync(#{key => Key}, Mismatch(150_000_000, maps:get(150_000_000, Vs))),
        {ok, #{charged := 150_000_000}} = cse_buyer_channels:channel(Key),
        {error, {untrusted_channel_state, 999_000_000, 150_000_000}} =
            cse_buyer_channels:resync(#{key => Key}, Mismatch(999_000_000, <<"0xforged">>)),
        {ok, #{charged := 150_000_000}} = cse_buyer_channels:channel(Key),
        %% a wallet without channels pays exact
        ok = cse_wallet:open(<<"plain">>, #{signer => {cse_test_signer, #{address => <<"0xPlain">>}},
                                            max_per_payment => 50_000_000, max_per_period => 1_000_000_000}),
        {ok, #{status := 201, receipt := #{<<"transaction">> := <<"0x0x", _/binary>>}}} = Buy(<<"plain">>)
    after
        [begin Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end || P <- [W, Ch]],
        application:set_env(cse, x402, Base),
        inets:stop(httpd, H)
    end.

%% The test console (cse_console): off unless started (404); its API only with its token; its
%% page; a product added, a purchase as a named buyer (paid; a bad signature refused, nothing
%% paid), an upto ceiling partly sold, a drop opened and entered; the state, and the
%% exchanges logged with the x402 headers decoded.
the_test_console() ->
    ets:new(cse_test_x402, [named_table, public]),
    Base = application:get_env(cse, x402, #{}),
    application:set_env(cse, x402, Base#{schemes => [exact, upto],
                                         upto_facilitator_address => <<"0x00000000000000000000000000000000000000fa">>}),
    {ok, W} = cse_wallet:start_link(), unlink(W),
    {ok, D} = cse_drop:start_link(), unlink(D),
    Token = <<"console-token-for-the-test">>,
    Call = fun(M, Path, Body, Tok) ->
        Hs = case Tok of none -> #{}; _ -> #{<<"x-console-token">> => Tok} end,
        {S, _, B} = cse_x402_httpd:serve(#{method => M, path => Path, qs => <<>>, headers => Hs, body => Body,
                                           peer => <<"127.0.0.1">>}),
        {S, case B of {raw, _, Bin} -> Bin; _ -> json:decode(iolist_to_binary(json:encode(B))) end}
    end,
    try
        {404, _} = Call(<<"GET">>, <<"/console/api/state">>, <<>>, Token),
        ok = cse_console:start(#{token => Token, exact_signer => {cse_test_signer, #{}}}),
        {200, <<"<!doctype html>", _/binary>>} = Call(<<"GET">>, <<"/console">>, <<>>, none),
        {401, _} = Call(<<"GET">>, <<"/console/api/state">>, <<>>, none),
        {401, _} = Call(<<"GET">>, <<"/console/api/state">>, <<>>, <<"console-token-for-the-tesX">>),
        {200, #{<<"ok">> := true}} = Call(<<"POST">>, <<"/console/api/products">>,
                                          <<"{\"sku\":\"kb\",\"stock\":3,\"price\":25000000,\"sellers\":1}">>, Token),
        {200, #{<<"outcome">> := #{<<"status">> := 201, <<"paid">> := true}}} =
            Call(<<"POST">>, <<"/console/api/buy">>, <<"{\"buyer\":\"alice\",\"sku\":\"kb\",\"qty\":1}">>, Token),
        {200, #{<<"outcome">> := #{<<"error">> := Refused}}} =
            Call(<<"POST">>, <<"/console/api/buy">>, <<"{\"buyer\":\"alice\",\"sku\":\"kb\",\"qty\":1,\"mode\":\"bad\"}">>, Token),
        true = binary:match(Refused, <<"invalid_exact_evm_payload_signature">>) =/= nomatch,
        %% upto for 5 with 2 left: 2 sold
        {200, #{<<"status">> := 201, <<"body">> := #{<<"qty">> := 2}}} =
            Call(<<"POST">>, <<"/console/api/buy">>, <<"{\"buyer\":\"bob\",\"sku\":\"kb\",\"qty\":5,\"scheme\":\"upto\"}">>, Token),
        {200, #{<<"ok">> := true}} = Call(<<"POST">>, <<"/console/api/products">>,
                                          <<"{\"sku\":\"lamp\",\"stock\":1,\"price\":1000000,\"sellers\":1}">>, Token),
        {200, #{<<"ok">> := true}} = Call(<<"POST">>, <<"/console/api/drops">>,
                                          <<"{\"drop\":\"d9\",\"sku\":\"lamp\",\"window_s\":30,\"claim_s\":30}">>, Token),
        {200, #{<<"status">> := 202}} = Call(<<"POST">>, <<"/console/api/drops/d9/enter">>, <<"{\"buyer\":\"carol\"}">>, Token),
        {400, _} = Call(<<"POST">>, <<"/console/api/buy">>, <<"{\"sku\":\"kb\"}">>, Token),
        %% the operator's API, through the console with the node's admin token; nothing else
        application:set_env(cse, admin_token, <<"admin-token-of-the-test">>),
        {200, #{<<"status">> := 200, <<"body">> := #{<<"applied">> := 4}}} =
            Call(<<"POST">>, <<"/console/api/admin">>,
                 <<"{\"method\":\"POST\",\"path\":\"/admin/products/lamp/stock_events\","
                   "\"body\":{\"kind\":\"received\",\"qty\":4,\"ref\":\"R-1\"}}">>, Token),
        {200, #{<<"status">> := 200, <<"body">> := #{<<"free">> := 5}}} =
            Call(<<"POST">>, <<"/console/api/admin">>, <<"{\"path\":\"/admin/products/lamp/stock\"}">>, Token),
        {400, _} = Call(<<"POST">>, <<"/console/api/admin">>, <<"{\"path\":\"/console/api/state\"}">>, Token),
        %% paid after its holds expired at the sellers: a refund owed (a product in no drop)
        {200, #{<<"ok">> := true}} = Call(<<"POST">>, <<"/console/api/products">>,
                                          <<"{\"sku\":\"cup\",\"stock\":2,\"price\":1000000,\"sellers\":1}">>, Token),
        {200, #{<<"refund">> := [#{<<"status">> := <<"due">>}]}} =
            Call(<<"POST">>, <<"/console/api/simulate/undelivered">>, <<"{\"buyer\":\"erin\",\"sku\":\"cup\",\"qty\":1}">>, Token),
        application:unset_env(cse, admin_token),
        %% A2A: an agent's message, its x402 payment in the task, the buyer's wallet paying
        {200, #{<<"outcome">> := Ok}} = Call(<<"POST">>, <<"/console/api/buy">>,
                                             <<"{\"buyer\":\"dana\",\"sku\":\"cup\",\"qty\":1,\"scheme\":\"a2a\"}">>, Token),
        true = binary:match(Ok, <<"{ok,">>) =/= nomatch,
        %% ACP, UCP, MPP need eagent's commerce here: refused plainly without it
        {409, _} = Call(<<"POST">>, <<"/console/api/buy">>,
                        <<"{\"buyer\":\"dana\",\"sku\":\"cup\",\"qty\":1,\"scheme\":\"acp\"}">>, Token),
        %% a request the console did not send (an outside agent's) is in its log too
        {200, _, _} = cse_x402_httpd:serve(#{method => <<"GET">>, path => <<"/catalog">>, qs => <<>>, headers => #{},
                                             body => <<>>, peer => <<"10.0.0.7">>}),
        {200, #{<<"products">> := Ps, <<"drops">> := [#{<<"drop">> := <<"d9">>, <<"entries">> := 1}],
                <<"feed">> := Feed, <<"log">> := [_ | _] = Log, <<"nodes">> := Nodes}} =
            Call(<<"GET">>, <<"/console/api/state">>, <<>>, Token),
        [<<"cup">>, <<"kb">>, <<"lamp">>] = lists:sort([P || #{<<"product">> := P} <- Ps]),
        %% alice's, bob's upto, the order paid but not delivered (a sale when paid, its refund to come), dana's A2A
        4 = length([x || #{<<"kind">> := <<"sale">>} <- Feed]),
        true = lists:any(fun(#{<<"path">> := <<"/catalog">>, <<"peer">> := <<"10.0.0.7">>}) -> true; (_) -> false end, Log),
        [] = [E || #{<<"path">> := <<"/console", _/binary>>} = E <- Log],     %% not its own calls
        %% the nodes selling together: this one alone here
        [#{<<"here">> := true, <<"reachable">> := true, <<"products">> := [_ | _]}] = Nodes,
        %% an exchange with its PAYMENT-RESPONSE decoded
        true = lists:any(fun(#{<<"response">> := #{<<"headers">> := #{<<"payment-response">> := #{<<"success">> := true}}}}) -> true;
                            (_) -> false end, Log)
    after
        cse_console:stop(),
        [begin Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end || P <- [W, D]],
        application:set_env(cse, x402, Base)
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

%% The sales feed (cse_sales:sales_feed/2, GET /admin/sales): each sale as paid, in order,
%% its seq strictly increasing; a sale paid but not delivered, then its refund once paid;
%% read after a seq, a page at a time; the same order confirmed again, not twice.
the_sales_feed() ->
    product(#{stock => 10, sellers => 1, currency => <<"USD">>, decimals => 2, price => 1_250}),
    {[], 0} = cse_sales:sales_feed(0, 10),
    {ok, _} = buy(<<"f1">>, <<"anna">>, 2),
    {ok, _} = cse_sales:reserve(#{order => <<"f2">>, product => <<"kb">>, qty => 1, buyer => <<"bob">>, protocol => <<"acp">>}),
    {ok, _} = cse_sales:confirm(<<"f2">>, #{<<"charge">> => <<"ch_f2">>}),
    {ok, _} = cse_sales:confirm(<<"f2">>, #{<<"charge">> => <<"ch_f2">>}),            %% asked again: once in the feed
    {[#{seq := S1, kind := sale, order := <<"f1">>, product := <<"kb">>, qty := 2, price := 1_250, total := 2_500,
        currency := <<"USD">>, decimals := 2, buyer := <<"anna">>, protocol := <<"direct">>, at := <<_:4/binary, "-", _/binary>>},
      #{seq := S2, kind := sale, order := <<"f2">>, protocol := <<"acp">>, receipt := #{<<"charge">> := <<"ch_f2">>}}], Next} =
        cse_sales:sales_feed(0, 10),
    true = S2 > S1,
    Next = S2,
    %% what follows a seq; a page at a time; nothing new: next stays
    {[#{order := <<"f2">>}], S2} = cse_sales:sales_feed(S1, 10),
    {[#{order := <<"f1">>}], S1} = cse_sales:sales_feed(0, 1),
    {[], S2} = cse_sales:sales_feed(S2, 10),
    %% paid, but its hold gone: a sale as paid, and a refund of what was not delivered once it is paid
    {ok, C} = ese_clock:start_link(#{run_id => <<"feed">>, step_ns => 60 * ?S}),
    unlink(C),
    {ok, _} = cse_sales:reserve(#{order => <<"f3">>, product => <<"kb">>, qty => 3, buyer => <<"cid">>}),
    {ok, _} = ese_clock:step(3),
    {error, {paid_not_fulfilled, _}} = cse_sales:confirm(<<"f3">>, #{<<"charge">> => <<"ch_f3">>}),
    {[#{kind := sale, order := <<"f3">>, qty := 3}], S3} = cse_sales:sales_feed(S2, 10),
    {[], S3} = cse_sales:sales_feed(S3, 10),                                          %% no refund until it is paid
    ok = cse_sales:refunded(<<"f3">>, #{<<"refund">> => <<"re_f3">>}),
    {[#{kind := refund, order := <<"f3">>, qty := 3, total := 3_750, receipt := #{<<"refund">> := <<"re_f3">>}}], _} =
        cse_sales:sales_feed(S3, 10),
    %% over HTTP, with the admin token
    Get = fun(Qs, Token) ->
              H = case Token of none -> #{}; _ -> #{<<"authorization">> => <<"Bearer ", Token/binary>>} end,
              {Code, _, B} = cse_x402_httpd:serve(#{method => <<"GET">>, path => <<"/admin/sales">>, qs => Qs,
                                                     headers => H, body => <<>>}),
              {Code, json:decode(iolist_to_binary(json:encode(B)))}
          end,
    application:set_env(cse, admin_token, <<"feed-token">>),
    {401, _} = Get(<<"after=0">>, none),
    {200, #{<<"entries">> := [#{<<"order">> := <<"f1">>, <<"kind">> := <<"sale">>}, _, _, #{<<"kind">> := <<"refund">>}],
            <<"next">> := N4}} = Get(<<"after=0">>, <<"feed-token">>),
    {200, #{<<"entries">> := [], <<"next">> := N4}} = Get(<<"after=", (integer_to_binary(N4))/binary>>, <<"feed-token">>),
    {200, #{<<"entries">> := [#{<<"order">> := <<"f1">>}]}} = Get(<<"after=0&limit=1">>, <<"feed-token">>),
    {200, #{<<"entries">> := [_, _, _, _]}} = Get(<<>>, <<"feed-token">>),
    {400, _} = Get(<<"after=-1">>, <<"feed-token">>).

%% With a durable store the feed comes back after a restart, and its seq goes on: none is
%% given twice, also when the entries past feed_ttl_s are gone.
the_sales_feed_after_a_restart_test() ->
    Dir = filename:join("/tmp", "cse-feed-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(ese, store_dir, Dir),
    application:set_env(ese, restore_on_start, true),
    try
        S1 = setup(),
        product(#{stock => 10, sellers => 2}),
        {ok, _} = buy(<<"k1">>, <<"a">>),
        {ok, _} = buy(<<"k2">>, <<"a">>),
        {[_, #{seq := Last}], Last} = cse_sales:sales_feed(0, 10),
        cleanup(S1),
        S2 = setup(),
        {[#{order := <<"k1">>}, #{order := <<"k2">>, seq := Last}], Last} = cse_sales:sales_feed(0, 10),
        %% all of it past its ttl: dropped at the next tidy; the next sale's seq still follows
        Cfg = persistent_term:get({cse_sales, cfg}),
        persistent_term:put({cse_sales, cfg}, Cfg#{feed_ttl_s => 0}),
        wait(fun() -> element(1, cse_sales:sales_feed(0, 10)) =:= [] end, 200),
        persistent_term:put({cse_sales, cfg}, Cfg),
        cleanup(S2),
        S3 = setup(),
        {[], 0} = cse_sales:sales_feed(0, 10),
        wait_for(fun() -> [x || is_pid(ese:whereis(<<"kb-1">>))] end, 100),
        {ok, _} = buy(<<"k3">>, <<"b">>),
        {[#{order := <<"k3">>, seq := S}], S} = cse_sales:sales_feed(0, 10),
        true = S > Last,
        cleanup(S3)
    after
        application:unset_env(ese, store_dir),
        application:unset_env(ese, restore_on_start),
        os:cmd("rm -rf " ++ Dir)
    end.
