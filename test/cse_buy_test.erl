%% cse_buy_test.erl
%% eSE buying: a buyer's wallet (cse_wallet) and its signer (cse_signer), and the
%% two ways to pay, x402 over HTTP (cse_x402_client) and A2A with x402
%% (cse_a2a_client). The seller is eSE's own (cse_x402, cse_a2a), reached
%% without a network, with the stand-in facilitator and signer.
-module(cse_buy_test).
-include_lib("eunit/include/eunit.hrl").

-define(PAY_TO, <<"0x00000000000000000000000000000000000000aa">>).
-define(NET, <<"eip155:84532">>).
-define(USDC, <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>).

buy_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun the_wallets_rules/0,
      fun one_budget_whatever_pays_at_once/0,
      fun buying_over_x402/0,
      fun what_the_wallet_does_not_pay/0,
      fun a_payment_whose_answer_was_lost/0,
      fun a_settlement_that_did_not_answer/0,
      fun sent_again_while_the_first_is_settling/0,
      fun sent_again_over_a2a_while_the_first_is_settling/0,
      fun buying_over_a2a/0]}.

setup() ->
    application:load(ese),
    application:set_env(ese, entity, cse_sales_entity),
    application:set_env(ese, safety_rules, cse_sales_rules),
    application:set_env(ese, partitions, 4),
    application:set_env(ese, metrics, false),
    application:set_env(cse, x402, #{pay_to => ?PAY_TO, facilitator => cse_test_facilitator,
                                     resource_base => <<"http://shop.test">>}),
    ets:new(cse_test_x402, [named_table, public]),
    Ps = [begin {ok, P} = Start(), unlink(P), P end
          || Start <- [fun ese_sup:start_link/0, fun() -> cse_sales:start_link(#{buyer_rate_per_s => 1000}) end,
                       fun cse_wallet:start_link/0]],
    {ok, _} = cse_sales:add_product(#{product => <<"kb">>, name => <<"Keyboard">>, stock => 6, price => 25_000_000,
                                      sellers => 2, protocols => [x402]}),
    Ps.

cleanup(Ps) ->
    [begin Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end end
     || P <- lists:reverse(Ps)],
    [application:unset_env(ese, K) || K <- [entity, safety_rules, partitions, metrics, x402, store_dir]],
    catch ets:delete(cse_test_x402),
    persistent_term:erase({ese_safety, policy}).

wallet(Buyer, Extra) ->
    ok = cse_wallet:open(Buyer, maps:merge(#{signer => {cse_test_signer, #{address => <<"0xB0b">>}},
                                             max_per_payment => 60_000_000, max_per_period => 100_000_000}, Extra)).

req(Amount) ->
    #{<<"scheme">> => <<"exact">>, <<"network">> => ?NET, <<"asset">> => ?USDC, <<"payTo">> => ?PAY_TO,
      <<"amount">> => integer_to_binary(Amount), <<"maxTimeoutSeconds">> => 120, <<"extra">> => #{}}.

%% the seller, eSE's own, as an HTTP server would serve it
shop(Method, <<"http://shop.test", Path/binary>>, Headers, Body) ->
    {S, H, B} = cse_x402:handle(#{method => Method, path => Path, headers => Headers, body => Body}),
    {ok, S, H, iolist_to_binary(json:encode(B))}.

agent(<<"http://shop.test", Path/binary>>, Headers, Body) ->
    {S, H, B} = cse_a2a:handle(#{method => <<"POST">>, path => Path, headers => Headers, body => Body}),
    {ok, S, H, iolist_to_binary(json:encode(B))}.

order(Qty) -> #{<<"sku">> => <<"kb">>, <<"qty">> => Qty}.

x402(Buyer, Qty) -> x402(Buyer, Qty, #{}).
x402(Buyer, Qty, Opts) ->
    cse_x402_client:request(Buyer, <<"POST">>, <<"http://shop.test/orders">>, order(Qty), Opts#{http => fun shop/4}).

sold() -> [#{sold := S}] = [P || #{product := <<"kb">>} = P <- maps:get(products, cse_sales:stats())], S.

spent(B) -> maps:get(spent, cse_wallet:spent(B)).

%% -- the wallet -------------------------------------------------------------------------------------

the_wallets_rules() ->
    wallet(<<"w">>, #{pay_to => [?PAY_TO]}),
    {ok, Pol} = cse_wallet:policy(<<"w">>),
    ok = cse_wallet:check(Pol, req(60_000_000), 0),
    {error, [over_per_payment]} = cse_wallet:check(Pol, req(60_000_001), 0),
    {error, [over_budget]} = cse_wallet:check(Pol, req(50_000_000), 60_000_000),
    {error, [network_not_allowed]} = cse_wallet:check(Pol, (req(1))#{<<"network">> => <<"eip155:8453">>}, 0),
    {error, [payee_not_allowed]} = cse_wallet:check(Pol, (req(1))#{<<"payTo">> => <<"0xother">>}, 0),
    {error, [unsupported_scheme]} = cse_wallet:check(Pol, (req(1))#{<<"scheme">> => <<"upto">>}, 0),
    {error, [malformed]} = cse_wallet:check(Pol, (req(1))#{<<"amount">> => <<"lots">>}, 0),
    %% the first of a seller's offers it may pay
    {ok, #{<<"amount">> := <<"5">>}} = cse_wallet:choose(<<"w">>, [req(70_000_000), req(5)]),
    {error, [over_per_payment]} = cse_wallet:choose(<<"w">>, [req(70_000_000)]),
    {error, no_wallet} = cse_wallet:choose(<<"nobody">>, [req(1)]).

%% 20 payments of 10 at once against a budget of 100: 10 of them, never more
one_budget_whatever_pays_at_once() ->
    wallet(<<"w">>, #{max_per_period => 100}),
    Me = self(),
    [spawn(fun() -> Me ! {paid, cse_wallet:pay(<<"w">>, req(10), #{})} end) || _ <- lists:seq(1, 20)],
    Rs = [receive {paid, R} -> R after 5000 -> error(timeout) end || _ <- lists:seq(1, 20)],
    Holds = [H || {ok, _, H} <- Rs],
    ?assertEqual(10, length(Holds)),
    ?assertEqual(10, length([x || {error, [over_budget]} <- Rs])),
    100 = spent(<<"w">>),
    %% a refund naming another hold (another amount) changes nothing
    [H1 | _] = Holds,
    ok = cse_wallet:refund(H1#{amount => 1}),
    100 = spent(<<"w">>),
    %% one refunded, once only
    ok = cse_wallet:refund(H1),
    ok = cse_wallet:refund(H1),
    90 = spent(<<"w">>),
    #{pending := 9, refunded := 1, refused := 10} = cse_wallet:stats().

%% -- x402 over HTTP -----------------------------------------------------------------------------------

buying_over_x402() ->
    wallet(<<"w">>, #{}),
    %% a free request is not paid
    {ok, #{status := 200, paid := false, body := #{<<"items">> := [_]}}} =
        cse_x402_client:request(<<"w">>, <<"GET">>, <<"http://shop.test/catalog">>, <<>>, #{http => fun shop/4}),
    %% 402, paid within the wallet, sent again: 201 and the receipt
    {ok, #{status := 201, paid := true, body := #{<<"qty">> := 2, <<"payer">> := <<"0xB0b">>},
           receipt := #{<<"success">> := true}}} = x402(<<"w">>, 2),
    50_000_000 = spent(<<"w">>),
    2 = sold(),
    {ok, #{status := 201}} = x402(<<"w">>, 2),
    100_000_000 = spent(<<"w">>),
    %% the budget is used up: nothing is sent to pay
    {error, [over_budget]} = x402(<<"w">>, 1),
    4 = sold(),
    #{paid := 2, pending := 0} = cse_wallet:stats().

what_the_wallet_does_not_pay() ->
    %% above approve_above: an approver's ok, or nothing
    wallet(<<"a">>, #{approve_above => 30_000_000}),
    {error, {not_approved, no_approver}} = x402(<<"a">>, 2),
    wallet(<<"a">>, #{approve_above => 30_000_000, approve => fun(<<"a">>, _, #{<<"description">> := D}) ->
                                                                     <<"2 x Keyboard">> = D, ok end}),
    {ok, #{paid := true}} = x402(<<"a">>, 2),
    %% a signer that pays another amount is not trusted; one that is down pays nothing
    wallet(<<"t">>, #{signer => {cse_test_signer, #{address => <<"0xT">>, mode => tamper}}}),
    {error, {signer, {signer_changed, [<<"amount">>]}}} = x402(<<"t">>, 1),
    0 = spent(<<"t">>),
    wallet(<<"d">>, #{signer => {cse_test_signer, #{address => <<"0xD">>, mode => down}}}),
    {error, {signer, unreachable}} = x402(<<"d">>, 1),
    %% a signature the seller's facilitator refuses: not paid, refunded
    wallet(<<"b">>, #{signer => {cse_test_signer, #{address => <<"0xBad">>, mode => bad}}}),
    {error, {not_paid, 402, <<"invalid_exact_evm_payload_signature">>}} = x402(<<"b">>, 1),
    0 = spent(<<"b">>),
    %% the seller busy: nothing paid, the budget back
    wallet(<<"z">>, #{}),
    Cfg = persistent_term:get({cse_sales, cfg}),
    persistent_term:put({cse_sales, cfg}, Cfg#{max_in_flight => 0}),
    {busy, 1000} = x402(<<"z">>, 1),
    persistent_term:put({cse_sales, cfg}, Cfg),
    0 = spent(<<"z">>),
    %% 4 left: an order of 5 (a wallet with room for it) is not sold, not paid
    wallet(<<"z">>, #{max_per_payment => 200_000_000, max_per_period => 500_000_000}),
    {error, {not_paid, 409, #{<<"error">> := <<"sold out">>}}} = x402(<<"z">>, 5),
    0 = spent(<<"z">>),
    2 = sold().

%% The payment went out and its answer was lost: the budget stays spent; sent
%% again, unchanged, it is the same sale (no second one, no second charge).
a_payment_whose_answer_was_lost() ->
    wallet(<<"w">>, #{}),
    Lost = fun(M, U, H, B) ->
                   case is_map_key(<<"payment-signature">>, H) of
                       true -> _ = shop(M, U, H, B), {error, timeout};      %% the seller got it; the answer is lost
                       false -> shop(M, U, H, B)
                   end
           end,
    {error, {outcome_unknown, Pending}} =
        cse_x402_client:request(<<"w">>, <<"POST">>, <<"http://shop.test/orders">>, order(1), #{http => Lost}),
    25_000_000 = spent(<<"w">>),
    1 = sold(),
    {ok, #{status := 201, paid := true}} = x402(<<"w">>, 1, #{pending => Pending}),
    25_000_000 = spent(<<"w">>),
    1 = sold(),
    #{paid := 1, pending := 0} = cse_wallet:stats().

%% -- A2A with x402 ----------------------------------------------------------------------------------

a2a(Buyer, Qty) ->
    cse_a2a_client:buy(Buyer, <<"http://shop.test/a2a">>, order(Qty), #{http => fun agent/3}).

buying_over_a2a() ->
    wallet(<<"w">>, #{}),
    {ok, #{task_id := T, order := #{<<"qty">> := 2, <<"sku">> := <<"kb">>},
           receipts := [#{<<"success">> := true}]}} = a2a(<<"w">>, 2),
    50_000_000 = spent(<<"w">>),
    2 = sold(),
    %% what its wallet refuses is declined to the seller: the task ends, nothing paid
    {error, [over_budget, over_per_payment]} = a2a(<<"w">>, 3),
    50_000_000 = spent(<<"w">>),
    [{_, failed, _, _}] = [X || {_, St, _, _} = X <- ets:tab2list(cse_a2a_tasks), St =:= failed],
    %% a signature refused: the task fails, the budget is back
    wallet(<<"b">>, #{signer => {cse_test_signer, #{address => <<"0xBad">>, mode => bad}}}),
    {error, {payment_failed, <<"INVALID_PAYMENT">>, _}} = a2a(<<"b">>, 1),
    0 = spent(<<"b">>),
    %% sold out: rejected before any payment
    {ok, _} = a2a(<<"w">>, 2),
    wallet(<<"c">>, #{}),
    {ok, _} = a2a(<<"c">>, 2),
    {error, {rejected, <<"Sold out: nothing was paid.">>}} = a2a(<<"c">>, 1),
    50_000_000 = spent(<<"c">>),
    6 = sold(),
    ?assertNotEqual(undefined, T).

%% With a durable store, what a buyer spent survives a restart: its budget is not paid twice.
spending_survives_a_restart_test() ->
    Dir = filename:join("/tmp", "ese-wallet-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(ese, store_dir, Dir),
    try
        {ok, W1} = cse_wallet:start_link(), unlink(W1),
        wallet(<<"w">>, #{}),
        {ok, _, _} = cse_wallet:pay(<<"w">>, req(40_000_000), #{}),
        stop(W1),
        {ok, W2} = cse_wallet:start_link(), unlink(W2),
        wallet(<<"w">>, #{}),
        40_000_000 = spent(<<"w">>),
        {ok, _, _} = cse_wallet:pay(<<"w">>, req(60_000_000), #{}),
        {error, [over_budget]} = cse_wallet:pay(<<"w">>, req(1), #{}),
        stop(W2)
    after
        application:unset_env(ese, store_dir),
        os:cmd("rm -rf " ++ Dir)
    end.

stop(P) -> Ref = monitor(process, P), exit(P, shutdown), receive {'DOWN', Ref, _, _, _} -> ok end.

%% -- the review's findings ----------------------------------------------------------------------------

%% the seller's settlement did not answer: it may have paid, so the budget stays spent;
%% sent again, the seller gives the same answer, and nothing is paid twice
a_settlement_that_did_not_answer() ->
    wallet(<<"l">>, #{signer => {cse_test_signer, #{address => <<"0xL">>, mode => lost}}}),
    {error, {outcome_unknown, #{status := 502} = Pending}} = x402(<<"l">>, 1),
    25_000_000 = spent(<<"l">>),
    {error, {outcome_unknown, #{status := 502}}} = x402(<<"l">>, 1, #{pending => Pending}),
    25_000_000 = spent(<<"l">>),
    #{refunded := 0} = cse_wallet:stats().

%% Sent: the transport gave up while the seller settles. Sent again meanwhile: the seller
%% says it is still running, and the budget stays held. Settled: sent again, the sale.
sent_again_while_the_first_is_settling() ->
    wallet(<<"s">>, #{signer => {cse_test_signer, #{address => <<"0xS">>, mode => slow}}}),
    GaveUp = fun(M, U, H, B) ->
                     case is_map_key(<<"payment-signature">>, H) of
                         true -> spawn(fun() -> shop(M, U, H, B) end), {error, timeout};
                         false -> shop(M, U, H, B)
                     end
             end,
    {error, {outcome_unknown, Pending}} =
        cse_x402_client:request(<<"s">>, <<"POST">>, <<"http://shop.test/orders">>, order(1), #{http => GaveUp}),
    settling(),
    {error, {outcome_unknown, #{status := 409}}} = x402(<<"s">>, 1, #{pending => Pending}),
    25_000_000 = spent(<<"s">>),
    cse_test_slow_settle ! go,
    {ok, #{status := 201, paid := true}} = wait_sold(fun() -> x402(<<"s">>, 1, #{pending => Pending}) end),
    25_000_000 = spent(<<"s">>),
    1 = sold(),
    #{refunded := 0} = cse_wallet:stats().

%% The same over A2A: the task is shown working while its payment settles, never as unpaid.
sent_again_over_a2a_while_the_first_is_settling() ->
    wallet(<<"s">>, #{signer => {cse_test_signer, #{address => <<"0xS">>, mode => slow}}}),
    GaveUp = fun(U, H, B) ->
                     case binary:match(B, <<"payment-submitted">>) of
                         nomatch -> agent(U, H, B);
                         _ -> spawn(fun() -> agent(U, H, B) end), {error, timeout}
                     end
             end,
    {error, {outcome_unknown, Pending}} =
        cse_a2a_client:buy(<<"s">>, <<"http://shop.test/a2a">>, order(1), #{http => GaveUp}),
    settling(),
    {error, {outcome_unknown, #{state := <<"TASK_STATE_WORKING">>}}} =
        cse_a2a_client:buy(<<"s">>, <<"http://shop.test/a2a">>, order(1), #{http => fun agent/3, pending => Pending}),
    25_000_000 = spent(<<"s">>),
    cse_test_slow_settle ! go,
    {ok, #{order := #{<<"qty">> := 1}}} =
        wait_sold(fun() -> cse_a2a_client:buy(<<"s">>, <<"http://shop.test/a2a">>, order(1),
                                              #{http => fun agent/3, pending => Pending}) end),
    25_000_000 = spent(<<"s">>),
    #{refunded := 0} = cse_wallet:stats().

%% the seller's settlement started (held by the stand-in facilitator)
settling() -> settling(100).
settling(0) -> error(not_settling);
settling(N) ->
    case whereis(cse_test_slow_settle) of
        undefined -> timer:sleep(10), settling(N - 1);
        _ -> ok
    end.

wait_sold(F) -> wait_sold(F, 50).
wait_sold(F, N) ->
    case F() of
        {ok, _} = R -> R;
        _ when N > 0 -> timer:sleep(20), wait_sold(F, N - 1);
        R -> R
    end.

%% A typed-data signer (cse_signer_typed, as eagent's eagent-signer): eSE makes the
%% EIP-3009 authorization and its eth_signTypedData_v4 JSON, the signer signs it.
typed_data_signer_test() ->
    ets:new(cse_test_typed, [named_table, public]),
    Dir = filename:basedir(user_cache, "ese-typed-test"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, H} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "t"},
                                  {server_root, Dir}, {document_root, Dir}, {modules, [cse_test_typed_httpd]}]),
    [{port, Port}] = httpd:info(H, [port]),
    try
        Url = list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port)),
        Opts = #{url => Url, address => <<"0xB0b">>, token => <<"t">>},
        Req = req(25_000_000),
        {ok, #{<<"x402Version">> := 2, <<"accepted">> := Req,
               <<"payload">> := #{<<"signature">> := <<"0x", _/binary>>,
                                  <<"authorization">> := #{<<"from">> := <<"0xB0b">>, <<"to">> := ?PAY_TO,
                                                           <<"value">> := <<"25000000">>, <<"nonce">> := <<"0x", N/binary>>}}}} =
            cse_signer:sign({cse_signer_typed, Opts}, Req, #{<<"url">> => <<"r">>}),
        64 = byte_size(N),
        [{request, #{<<"account">> := <<"0xB0b">>,
                     <<"typed_data">> := #{<<"primaryType">> := <<"TransferWithAuthorization">>,
                                           <<"domain">> := #{<<"chainId">> := 84532, <<"verifyingContract">> := ?USDC,
                                                             <<"name">> := <<"USDC">>, <<"version">> := <<"2">>},
                                           <<"message">> := #{<<"value">> := <<"25000000">>}}}}] =
            ets:lookup(cse_test_typed, request),
        {error, {signer_refused, <<"unauthorized">>}} =
            cse_signer:sign({cse_signer_typed, Opts#{token => <<"wrong">>}}, Req, #{}),
        {error, {unsupported, _}} = cse_signer:sign({cse_signer_typed, Opts}, Req#{<<"network">> => <<"solana:x">>}, #{})
    after
        inets:stop(httpd, H),
        ets:delete(cse_test_typed)
    end.

%% Keccak-256 (cse_keccak) and a batch-settlement channel's id (cse_buyer_channels): known
%% vectors, and a channel id the x402BatchSettlement contract's getChannelId gave on Base Sepolia
%% for this very config.
keccak_and_channel_id_test() ->
    <<16#c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470:256>> = cse_keccak:hash(<<>>),
    <<16#e94a0102:32, _/binary>> = cse_keccak:hash("authorizationState(address,bytes32)"),
    <<16#b7f06ebe:32, _/binary>> = cse_keccak:hash("pendingWithdrawals(bytes32)"),
    Cfg = #{<<"payer">> => <<"0x857b06519E91e3A54538791bDbb0E22373e36b66">>,
            <<"payerAuthorizer">> => <<"0x857b06519E91e3A54538791bDbb0E22373e36b66">>,
            <<"receiver">> => <<"0x209693Bc6afc0C5328bA36FaF03C514EF312287C">>,
            <<"receiverAuthorizer">> => <<"0xd407e409E34E0b9afb99EcCeb609bDbcD5e7f1bf">>,
            <<"token">> => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>, <<"withdrawDelay">> => 3600,
            <<"salt">> => <<"0x1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef">>},
    <<"0x5338091871c8815568370f210943cb589688c44a2562513733134debebfe0471">> =
        cse_buyer_channels:channel_id(Cfg, 84532, <<"0x4020074e9dF2ce1deE5A9C1b5c3f541D02a10003">>).
