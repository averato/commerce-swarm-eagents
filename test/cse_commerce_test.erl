%% cse_commerce_test.erl
%% eagent's commerce protocols (ACP, UCP) on eSE's sales desk (cse_commerce).
%% Without eagent's commerce on the node they are answered 404; with it (the
%% env ESE_COMMERCE_EBIN names a directory with its beams, and its test signer),
%% eagent's own agent-side clients buy from eSE over HTTP.
-module(cse_commerce_test).
-include_lib("eunit/include/eunit.hrl").

-define(NET, <<"eip155:84532">>).
-define(USDC, <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>).
-define(SHOP, <<"0x209693bc6afc0c5328ba36faf03c514ef312287c">>).

commerce_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(Port) ->
         [{"without eagent's commerce: 404", fun not_served/0} || Port =:= no_commerce] ++
         [{"ACP, UCP and MPP: eagent's clients buy from eSE", fun() -> buying(Port) end} || is_integer(Port)]
     end}.

setup() ->
    _ = case os:getenv("ESE_COMMERCE_EBIN") of
        false -> ok;
        Dir -> code:add_patha(Dir)
    end,
    application:load(ese),
    [application:set_env(ese, K, V) || {K, V} <- [{entity, cse_sales_entity}, {safety_rules, cse_sales_rules},
                                                   {partitions, 4}, {metrics, false}]],
    {ok, Sup} = ese_sup:start_link(), unlink(Sup),
    {ok, Desk} = cse_sales:start_link(#{buyer_rate_per_s => 1000}), unlink(Desk),
    {ok, _} = cse_sales:add_product(#{product => <<"bearing">>, name => <<"Bearing 6204">>, stock => 5, price => 4_000,
                                      currency => <<"USD">>, decimals => 2, sellers => 4, protocols => [acp, ucp]}),
    {ok, _} = cse_sales:add_product(#{product => <<"internal">>, stock => 5, price => 100, currency => <<"USD">>,
                                      decimals => 2, protocols => [direct]}),
    [{ok, _} = cse_sales:add_product(#{product => P, stock => 5, price => 1_500, currency => <<"USD">>, decimals => 2,
                                       sellers => 2, protocols => [acp, ucp]}) || P <- [<<"washer">>, <<"nut">>]],
    {ok, _} = cse_sales:add_product(#{product => <<"seal">>, name => <<"Seal kit">>, stock => 3, price => 4_000,
                                      currency => <<"USD">>, decimals => 2, sellers => 2, protocols => [mpp]}),
    put(procs, [Desk, Sup]),
    case cse_commerce:available(acp) andalso code:ensure_loaded(commerce_test_signer) =:= {module, commerce_test_signer} of
        true ->
            {ok, H} = cse_x402_httpd:start(#{port => 0}),
            [{port, Port}] = httpd:info(H, [port]),
            application:set_env(cse, commerce, #{acp => #{merchant => #{id => <<"merchant_1">>}},
                                                 ucp => #{merchant => #{<<"id">> => <<"merchant_1">>},
                                                          endpoint => url(Port)},
                                                 mpp => #{secret => <<"ese-mpp-test">>, realm => <<"ese.test">>,
                                                          methods => [<<"evm">>, <<"stripe">>], pay_to => ?SHOP,
                                                          network_id => <<"merchant_1">>}}),
            put(httpd, H),
            Port;
        false ->
            no_commerce
    end.

cleanup(_) ->
    _ = case get(httpd) of undefined -> ok; H -> cse_x402_httpd:stop(H) end,
    _ = application:stop(commerce),
    [begin Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end
     || P <- get(procs)],
    [application:unset_env(ese, K) || K <- [entity, safety_rules, partitions, metrics, commerce]],
    persistent_term:erase({ese_safety, policy}).

url(Port) -> list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port)).

not_served() ->
    {404, _, #{error := <<"acp is not served on this node", _/binary>>}} =
        cse_commerce:handle(#{method => <<"POST">>, path => <<"/checkout_sessions">>, headers => #{}, body => <<"{}">>}),
    {404, _, _} = cse_commerce:handle(#{method => <<"GET">>, path => <<"/.well-known/ucp">>, headers => #{}, body => <<>>}),
    {404, _, #{error := <<"mpp is not served on this node", _/binary>>}} =
        cse_commerce:handle(#{method => <<"POST">>, path => <<"/mpp/orders">>, headers => #{}, body => <<"{}">>}),
    none = cse_commerce:route(<<"/orders">>).

buying(Port) ->
    U = binary_to_list(url(Port)),
    Signer = commerce_test_signer:new(),
    Opts = #{signer => Signer, max_amount => 100_000, merchant_id => <<"merchant_1">>},
    {ok, #{<<"status">> := <<"completed">>, <<"order">> := #{<<"id">> := <<"ord_cs_", _/binary>>}}} =
        commerce_acp:buy(U, [{<<"bearing">>, 2}], Opts),
    {ok, #{<<"status">> := <<"completed">>, <<"order">> := #{<<"id">> := <<"ord_chk_", _/binary>>}}} =
        commerce_ucp:buy(U, [{<<"bearing">>, 2}], Opts),
    %% more than is left: the checkout stays open, nothing charged
    {ok, #{<<"status">> := <<"ready_for_payment">>}} = commerce_acp:buy(U, [{<<"bearing">>, 2}], Opts),
    %% only the products sold over the protocol
    {ok, #{<<"messages">> := [#{<<"code">> := <<"not_found">>}]}} = commerce_ucp:buy(U, [{<<"internal">>, 1}], Opts),
    {ok, #{<<"status">> := <<"completed">>}} = commerce_acp:buy(U, [{<<"bearing">>, 1}], Opts),
    [#{sold := 5, stock := 0, held := 0, revenue := 20_000}] =
        [P || #{product := <<"bearing">>} = P <- maps:get(products, cse_sales:stats())],
    #{sales := 3, failed := 0, refunds_due := 0} = cse_sales:stats(),
    %% MPP: an EIP-3009 authorization (evm), settled in eagent's ledger, at 40 USD = 40 USDC an item
    Me = commerce_test_signer:account(Signer),
    ok = commerce_ledger:fund(?NET, ?USDC, Me, 1_000_000_000),
    {B0, S0} = {commerce_ledger:balance(?NET, ?USDC, Me), commerce_ledger:balance(?NET, ?USDC, ?SHOP)},
    Mpp = U ++ "/mpp/orders",
    {ok, 200, _, #{<<"method">> := <<"evm">>, <<"status">> := <<"success">>}} =
        commerce_mpp:pay(post, Mpp, {json, #{<<"sku">> => <<"seal">>, <<"qty">> => 2}},
                         #{signer => Signer, account => Me, max_amount => 200_000_000, methods => [<<"evm">>]}),
    {B1, S1} = {commerce_ledger:balance(?NET, ?USDC, Me), commerce_ledger:balance(?NET, ?USDC, ?SHOP)},
    {80_000_000, 80_000_000} = {B0 - B1, S1 - S0},
    %% a payment token (stripe), captured once
    {ok, 200, _, #{<<"method">> := <<"stripe">>}} =
        commerce_mpp:pay(post, Mpp, {json, #{<<"sku">> => <<"seal">>, <<"qty">> => 1}},
                         #{signer => Signer, max_amount => 10_000, methods => [<<"stripe">>]}),
    %% sold out: nothing paid
    {error, {payment_refused, 409, #{<<"error">> := <<"sold_out">>}}} =
        commerce_mpp:pay(post, Mpp, {json, #{<<"sku">> => <<"seal">>, <<"qty">> => 1}},
                                       #{signer => Signer, account => Me, max_amount => 200_000_000, methods => [<<"evm">>]}),
    B1 = commerce_ledger:balance(?NET, ?USDC, Me),
    [#{sold := 3, stock := 0, held := 0}] = [P || #{product := <<"seal">>} = P <- maps:get(products, cse_sales:stats())],
    %% a product not sold over MPP
    NotSold = commerce_mpp:pay(post, Mpp, {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                               #{signer => Signer, max_amount => 10_000, methods => [<<"stripe">>]}),
    ?assertMatch({_, 404, _, _}, NotSold),
    several_lines(U, Signer).

%% A checkout of several lines, where eagent's commerce has them: run by the desk
%% (cse_sales:buy_lines/2, through the shop's buy_lines/2), so admitted once for the checkout.
several_lines(U, Signer) ->
    _ = code:ensure_loaded(commerce_shop),
    case erlang:function_exported(commerce_shop, buy_lines, 3) of
        false -> ok;
        true ->
            #{admitted := A0, sales := S0} = cse_sales:stats(),
            {ok, #{<<"status">> := <<"completed">>}} =
                commerce_acp:buy(U, [{<<"washer">>, 2}, {<<"nut">>, 1}],
                                 #{signer => Signer, max_amount => 100_000, merchant_id => <<"merchant_1">>}),
            #{admitted := A1, sales := S1} = cse_sales:stats(),
            {1, 2} = {A1 - A0, S1 - S0},
            [#{sold := 2}] = [P || #{product := <<"washer">>} = P <- maps:get(products, cse_sales:stats())],
            [#{sold := 1}] = [P || #{product := <<"nut">>} = P <- maps:get(products, cse_sales:stats())],
            %% one line more than is left: nothing sold or held of either
            {ok, #{<<"status">> := <<"ready_for_payment">>}} =
                commerce_acp:buy(U, [{<<"washer">>, 1}, {<<"nut">>, 5}],
                                 #{signer => Signer, max_amount => 100_000, merchant_id => <<"merchant_1">>}),
            [#{sold := 2, held := 0}] = [P || #{product := <<"washer">>} = P <- maps:get(products, cse_sales:stats())]
    end.
