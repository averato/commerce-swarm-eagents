%% cse_x402.erl
%% Selling over x402 (https://docs.x402.org, version 2): an agent, or any
%% HTTP client with a wallet, buys a product by paying in the request itself.
%% The same wire format as eagent's x402 example (eagent's
%% docs/examples/x402), so an eagent purchasing agent with its wallet proxy
%% buys here as from that shop:
%%
%%   GET  /catalog            the products sold over x402 (protocols has x402), free
%%   GET  /catalog/<sku>      one of them
%%   POST /orders {"sku", "qty"}
%%        without PAYMENT-SIGNATURE: 402 and PAYMENT-REQUIRED, what to pay (scheme
%%        "exact": the amount, asset, network, payee), at the price of the moment
%%        (409 when it is sold out: nothing to pay for);
%%        with it: the payment checked against what this order costs now, then
%%        the sales desk (cse_sales:buy/2), with the facilitator's /verify as its
%%        check and its /settle as its payment: 201 and PAYMENT-RESPONSE, the
%%        receipt; or 429 with Retry-After at a peak, 409 sold out, 402 again
%%        when the payment is not good (or the price changed meanwhile).
%%
%% The order's id is the payment's (its payer and nonce): the same signed
%% payment sent again gets the same sale, never a second one; a nonce is
%% settled once by the facilitator anyway. The buyer, for the desk's rate and
%% quota, is the payment's payer, which /verify proves.
%%
%% eSE holds no key and checks no signature: the facilitator does, as x402
%% intends. Settings, the app env `x402` (a map):
%%   pay_to         the seller's address (required)
%%   facilitator    {http, BaseUrl} (POST BaseUrl/verify, /settle), or a module with
%%                  verify/2 and settle/2 (PaymentPayload, PaymentRequirements) -> its JSON answer,
%%                  and optionally status/2, a payment's outcome as only it knows (reconcile_payment/2)
%%   network        CAIP-2 (default eip155:84532, Base Sepolia)
%%   asset          the token's address (default USDC on Base Sepolia)
%%   extra          the token's EIP-712 domain (default #{name => USDC, version => 2})
%%   max_timeout_s  (default 120)
%%   chain_rpc      an EVM node's JSON-RPC URL (e.g. https://sepolia.base.org): reconciliation
%%                  reads the chain (cse_chain) to decide a payment whose settlement did not
%%                  answer; chain_block_s (2: Base), chain_max_range (199: the most blocks its
%%                  node lets one eth_getLogs span) and chain_max_blocks (50,000: the most it
%%                  reads back; a payment's use not found within it stays unknown) with it
%%   refund_signer  the seller's signer ({Module, Opts}, an cse_signer), which refunds are paid
%%                  with (refund/1, the desk's refund_with)
%%   rate_by        what the desk's per-buyer rate counts: peer (default, the connecting
%%                  address), forwarded (X-Forwarded-For's first, behind a proxy that sets it)
%%                  or payer (the payment's claimed payer: only where peers are trusted)
%%   asset_decimals the asset's decimals (default 6, USDC's): a product's price (in its own
%%                  decimals) is scaled to them
%%   currencies     the product currencies the asset pays (default USDC and USD, at par);
%%                  a product in another is not sold over x402
%%   resource_base  this service's public URL, for the resource it names (default "")
%% A product's price is in the token's smallest unit (USDC: 6 decimals).
%%
%% handle/1 is the logic, as ese_device_api's: the domain serves it over HTTP,
%% or uses cse_x402_httpd.
-module(cse_x402).

-export([handle/1, requirements/2, upto_requirements/2, batch_requirements/2, order_id/1, encode/1, decode/1]).
-export([facilitator_call/3]).
-export([reconcile_payment/2, refund/1]).
-export([purchase/3, purchase/4, payment_required/3, sold/0, sold/1, sale/1, reason/1, cfg/1]).

-define(V, 2).

%% Req: #{method, path, headers (lowercase names, binary values), body}
%% -> {HttpCode, #{HeaderName => binary()}, Body (a map, as JSON)}
handle(#{method := M, path := Path} = Req) ->
    try route(M, binary:split(Path, <<"/">>, [global, trim_all]), Req)
    catch throw:{reply, Code, Body} -> {Code, #{}, Body}
    end.

route(<<"GET">>, [<<"catalog">>], _) ->
    {200, #{}, #{currency => currency(), network => cfg(network), items => [item(P) || P <- sold()]}};
route(<<"GET">>, [<<"catalog">>, Sku], _) ->
    {200, #{}, item(sold(Sku))};
route(<<"POST">>, [<<"orders">>], #{body := Raw} = Req) ->
    order(body(Raw), maps:get(<<"payment-signature">>, maps:get(headers, Req, #{}), undefined), Req);
%% a fair drop's entries (cse_drop): the winner is the payer of the payment that claims;
%% with an entry fee, the entry is a payment too, its payer the entry
route(<<"POST">>, [<<"drops">>, Id, <<"entries">>], #{body := Raw} = Req) ->
    case catch cse_drop:entry_fee(Id) of
        {ok, {Fee, P}} -> paid_entry(Id, sold(P), Fee, maps:get(<<"payment-signature">>, maps:get(headers, Req, #{}), undefined));
        {ok, undefined} -> free_entry(Id, Raw);
        {error, unknown_drop} -> {404, #{}, #{error => <<"unknown drop">>}};
        _ -> {404, #{}, #{error => <<"no drops here">>}}
    end;
route(<<"GET">>, [<<"drops">>, Id], _) ->
    case catch cse_drop:info(Id) of
        {ok, Info} -> {200, #{}, Info};
        _ -> {404, #{}, #{error => <<"unknown drop">>}}
    end;
route(<<"GET">>, [<<"drops">>, Id, <<"entries">>, B], _) ->
    case catch cse_drop:status(Id, B) of
        St when is_atom(St) -> {200, #{}, #{drop => Id, buyer => B, status => St}};
        {claimed, Q} -> {200, #{}, #{drop => Id, buyer => B, status => claimed, qty => Q}};
        _ -> {404, #{}, #{error => <<"unknown drop">>}}
    end;
route(_, _, _) ->
    {404, #{}, #{error => <<"not found">>}}.

free_entry(Id, Raw) ->
    case body(Raw) of
        #{<<"buyer">> := B} when is_binary(B) ->
            case catch cse_drop:enter(Id, B) of
                {ok, entered} -> {202, #{}, #{drop => Id, buyer => B, status => entered}};
                {error, {not_entering, Ph}} -> {409, #{}, #{error => <<"not entering">>, phase => Ph}};
                {error, unknown_drop} -> {404, #{}, #{error => <<"unknown drop">>}};
                _ -> {404, #{}, #{error => <<"no drops here">>}}
            end;
        _ -> {400, #{}, #{error => <<"an entry needs {\"buyer\": its payer address}">>}}
    end.

%% An entry with a fee: the payment (the fee, exact) verified and settled before the entry,
%% whose buyer is the payer the facilitator proved, so an entry costs its fee and proves the
%% address it claims. Nothing is charged for a buyer already in, or a window not open.
paid_entry(Id, Prod, Fee, undefined) ->
    entry_required(Id, Prod, Fee, <<"PAYMENT-SIGNATURE header is required: this drop's entries have a fee">>);
paid_entry(Id, Prod, Fee, Sig) ->
    Req = (requirements(Prod#{price := Fee}, 1)),
    case payload(Sig) of
        #{<<"accepted">> := Acc, <<"payload">> := #{<<"authorization">> := #{<<"from">> := F}}} = Payload
          when is_binary(F) ->
            B = string:lowercase(F),
            case matches(Acc, Req) of
                false -> entry_required(Id, Prod, Fee, <<"the payment does not pay this drop's entry fee">>);
                true -> paid_entry(Id, Prod, Fee, B, Payload, Req)
            end;
        _ -> entry_required(Id, Prod, Fee, <<"invalid_payload">>)
    end.

paid_entry(Id, Prod, Fee, B, Payload, Req) ->
    case {pending_fee(Id, B, Payload), cse_drop:may_enter(Id, B)} of
        {{paid, Receipt}, _} -> entered(Id, B, Receipt);
        {unknown, _} -> fee_unknown(Id, B);
        {_, {already, St}} -> {200, #{}, #{drop => Id, buyer => B, status => St}};
        {_, {error, {not_entering, Ph}}} -> {409, #{}, #{error => <<"not entering">>, phase => Ph}};
        {_, {error, _}} -> {404, #{}, #{error => <<"unknown drop">>}};
        {_, ok} ->
            case verify(Payload, Req) of
                ok ->
                    case settle(Payload, Req) of
                        {ok, Receipt} -> entered(Id, B, Receipt);
                        {error, Why} -> entry_required(Id, Prod, Fee, reason(Why));
                        {unknown, _, _} ->
                            ok = cse_drop:fee_unknown(Id, B, {Payload, Req}),
                            fee_unknown(Id, B)
                    end;
                {error, {invalid_payment, Why}} -> entry_required(Id, Prod, Fee, reason(Why))
            end
    end.

%% a fee sent before whose settlement did not answer, asked about first: {paid, Receipt} |
%% unknown | none (none known: go on with this payment). Still unknown, a new payment goes on
%% only once the old one can no longer settle (past its validBefore), the old one left to a
%% person (event drop_fee_unknown): else a buyer whose lost settlement never paid could never enter.
pending_fee(Id, B, Payload) ->
    case cse_drop:fee_pending(Id, B) of
        {ok, {P0, R0}} ->
            case reconcile_payment(P0, R0) of
                {paid, R} -> {paid, receipt(R, R0)};
                unknown ->
                    case auth(P0, <<"nonce">>) =/= auth(Payload, <<"nonce">>) andalso
                         erlang:system_time(second) >= binary_to_integer(auth(P0, <<"validBefore">>)) of
                        true ->
                            ese_events:emit(drop_fee_unknown, warning, [],
                                            #{drop => Id, buyer => B, nonce => auth(P0, <<"nonce">>)}),
                            ok = cse_drop:fee_clear(Id, B),
                            none;
                        false -> unknown
                    end;
                _ -> ok = cse_drop:fee_clear(Id, B), none
            end;
        none -> none
    end.

auth(#{<<"payload">> := #{<<"authorization">> := A}}, K) -> maps:get(K, A, <<"0">>).

receipt(R, Req) -> R#{<<"amount">> => maps:get(<<"amount">>, Req), <<"asset">> => maps:get(<<"asset">>, Req)}.

entered(Id, B, Receipt) ->
    case cse_drop:enter_paid(Id, B, Receipt) of
        {ok, entered} ->
            {202, #{<<"payment-response">> => encode(Receipt)}, #{drop => Id, buyer => B, status => entered}};
        {error, {not_entering, Ph}} ->
            {409, #{<<"payment-response">> => encode(Receipt)},
             #{error => <<"the window closed as the fee was paid: the fee will be refunded">>, phase => Ph}};
        {error, _} -> {404, #{}, #{error => <<"unknown drop">>}}
    end.

fee_unknown(Id, B) ->
    {502, #{}, #{error => <<"the fee's settlement did not answer: send the same payment again">>,
                 drop => Id, buyer => B, code => payment_outcome_unknown}}.

entry_required(Id, Prod, Fee, Error) ->
    Body = #{<<"x402Version">> => ?V, <<"error">> => Error,
             <<"resource">> => #{<<"url">> => iolist_to_binary([cfg(resource_base), "/drops/", Id, "/entries"]),
                                 <<"description">> => <<"an entry to drop ", Id/binary>>,
                                 <<"mimeType">> => <<"application/json">>},
             <<"accepts">> => [requirements(Prod#{price := Fee}, 1)], <<"extensions">> => #{}},
    {402, #{<<"payment-required">> => encode(Body)}, Body}.

order(#{<<"qty">> := Q} = B, Sig, HttpReq) when is_integer(Q), Q > 0 ->
    Prod = sold(maps:get(<<"sku">>, B, maps:get(<<"product">>, B, undefined))),
    case Sig of
        undefined ->
            %% sold out only when no node selling it has any (sales_nodes), not this one's slice
            case cse_sales:available(maps:get(product, Prod)) of
                false -> result({error, sold_out}, Prod, Q);
                true -> required(Prod, Q, <<"PAYMENT-SIGNATURE header is required">>)
            end;
        _ -> paid(Prod, Q, HttpReq, payload(Sig))
    end;
order(_, _, _) ->
    throw({reply, 400, #{error => <<"an order needs a known sku and a whole qty >= 1">>}}).

paid(Prod, Q, HttpReq, Payload) ->
    result(purchase(Prod, Q, Payload, #{request => HttpReq}), Prod, Q).

%% An order of Qty of a product, paid with an x402 PaymentPayload: checked
%% against what it costs now, then the desk with the facilitator's /verify as
%% its check and /settle as its payment. The same for every transport (HTTP
%% here, A2A in cse_a2a). -> cse_sales:buy/2's answer, or {error, mismatch |
%% invalid_payload}
purchase(Prod, Q, Payload) -> purchase(Prod, Q, Payload, #{}).

%% Ctx: #{request => the HTTP request it came in} (its peer and headers: the desk's
%% per-buyer rate is not keyed on the payment's own, unverified payer), protocol (what
%% the sales feed says it was sold over: x402, or a2a for an A2A purchase)
purchase(Prod, Q, #{<<"accepted">> := Acc,
                    <<"payload">> := #{<<"authorization">> := #{<<"from">> := F, <<"nonce">> := N}}} = Payload, Ctx)
  when is_binary(F), is_binary(N) ->
    Req = requirements(Prod, Q),
    case matches(Acc, Req) of
        false ->
            {error, mismatch};
        true ->
            Order = #{order => order_id(Payload), product => maps:get(product, Prod), qty => Q,
                      price => maps:get(price, Prod), buyer => string:lowercase(F),
                      protocol => maps:get(protocol, Ctx, <<"x402">>),
                      rate_key => rate_key(maps:get(request, Ctx, #{}), string:lowercase(F))},
            cse_sales:buy(Order, #{check => fun() -> verify(Payload, Req) end,
                                   pay => fun(_Res) -> settle(Payload, Req) end})
    end;
%% x402's upto (Permit2, a ceiling signed): as many as can be held, at least one, verified
%% at the ceiling (Qty's price) and settled for what was held, never more (schemes: upto)
purchase(Prod, Q, #{<<"accepted">> := #{<<"scheme">> := <<"upto">>} = Acc,
                    <<"payload">> := #{<<"permit2Authorization">> := #{<<"from">> := F, <<"nonce">> := N}}} = Payload, Ctx)
  when is_binary(F), is_binary(N) ->
    Max = upto_requirements(Prod, Q),
    case lists:member(upto, cfg(schemes)) andalso matches(Acc, Max) of
        false ->
            {error, mismatch};
        true ->
            Order = #{order => order_id(Payload), product => maps:get(product, Prod), qty => Q, up_to => true,
                      price => maps:get(price, Prod), buyer => string:lowercase(F),
                      protocol => maps:get(protocol, Ctx, <<"x402">>),
                      rate_key => rate_key(maps:get(request, Ctx, #{}), string:lowercase(F))},
            cse_sales:buy(Order, #{check => fun() -> verify(Payload, Max) end,
                                   pay => fun(#{total := T}) ->
                                              settle(Payload, Max#{<<"amount">> := integer_to_binary(atomic(Prod, T))})
                                          end})
    end;
%% x402's batch-settlement (cse_channels): a deposit with its first voucher, or a voucher on
%% a channel already funded; the voucher checked (the next one, and the facilitator's
%% /verify), the order sold on it, a deposit settled into escrow. A channel's orders go one
%% at a time: another in flight is busy (409, try again). (schemes: batch)
purchase(Prod, Q, #{<<"accepted">> := #{<<"scheme">> := <<"batch-settlement">>} = Acc,
                    <<"payload">> := #{<<"type">> := T, <<"channelConfig">> := #{<<"payer">> := F} = Cfg,
                                       <<"voucher">> := #{<<"channelId">> := Cid}}} = Payload, Ctx)
  when (T =:= <<"deposit">> orelse T =:= <<"voucher">>), is_binary(F), is_binary(Cid) ->
    Req = batch_requirements(Prod, Q),
    Owner = cse_channels:owner(Cid),
    case lists:member(batch, cfg(schemes)) andalso matches(Acc, Req) andalso our_channel(Cfg, Req) of
        false ->
            {error, mismatch};
        %% another node decides this channel's orders (sales_nodes): there, once (never forwarded again)
        true when Owner =/= node(), not is_map_key(forwarded, Ctx) ->
            case catch erpc:call(Owner, ?MODULE, purchase, [Prod, Q, Payload, Ctx#{forwarded => true}], 60_000) of
                {'EXIT', _} -> {error, channel_owner_unavailable};
                Answer -> Answer
            end;
        true ->
            case cse_channels:lock(Cid) of
                false -> {error, channel_busy};
                true ->
                    try
                        Order = #{order => order_id(Payload), product => maps:get(product, Prod), qty => Q,
                                  price => maps:get(price, Prod), buyer => string:lowercase(F),
                                  protocol => maps:get(protocol, Ctx, <<"x402">>),
                                  rate_key => rate_key(maps:get(request, Ctx, #{}), string:lowercase(F))},
                        cse_sales:buy(Order, #{check => fun() -> cse_channels:check(Payload, Req) end,
                                               pay => fun(_Res) -> cse_channels:charge(Payload, Req) end})
                    after
                        cse_channels:unlock(Cid)
                    end
            end
    end;
purchase(_Prod, _Q, _, _) ->
    {error, invalid_payload}.

%% a channel paying this seller: its receiver, receiver authorizer and token ours, its
%% withdraw delay at least ours (the time the desk has to claim before a buyer leaves)
our_channel(#{<<"receiver">> := Rcv, <<"receiverAuthorizer">> := Auth, <<"token">> := Tok,
              <<"withdrawDelay">> := Wd}, #{<<"payTo">> := PayTo, <<"asset">> := Asset,
                                            <<"extra">> := #{<<"receiverAuthorizer">> := Ours, <<"withdrawDelay">> := Min}})
  when is_binary(Rcv), is_binary(Auth), is_binary(Tok), is_integer(Wd) ->
    string:lowercase(Rcv) =:= string:lowercase(PayTo) andalso string:lowercase(Auth) =:= string:lowercase(Ours)
        andalso string:lowercase(Tok) =:= string:lowercase(Asset) andalso Wd >= Min;
our_channel(_, _) -> false.

result({ok, Sale}, _Prod, _Q) ->
    #{receipt := Receipt} = Sale,
    {201, #{<<"payment-response">> => encode(Receipt)}, sale(Sale)};
result({busy, Ms}, _Prod, _Q) ->
    {429, #{<<"retry-after">> => integer_to_binary(max(1, (Ms + 999) div 1000))},
     #{error => <<"busy: try again later">>}};
result({error, {payment_failed, Why}}, Prod, Q) ->
    required(Prod, Q, reason(Why));
result({error, {invalid_payment, {cumulative_mismatch, Cid}}}, Prod, Q) ->
    %% x402's corrective 402: the channel as the desk has it, for the buyer to resync
    B0 = payment_required(Prod, Q, <<"invalid_batch_settlement_evm_cumulative_amount_mismatch">>),
    Accepts = [case A of
                   #{<<"scheme">> := <<"batch-settlement">>, <<"extra">> := X} ->
                       A#{<<"extra">> := X#{<<"channelState">> => cse_channels:channel_state(Cid),
                                            <<"voucherState">> => cse_channels:voucher_state(Cid)}};
                   _ -> A
               end || A <- maps:get(<<"accepts">>, B0)],
    Body = B0#{<<"accepts">> := Accepts},
    {402, #{<<"payment-required">> => encode(Body)}, Body};
result({error, channel_owner_unavailable}, _Prod, _Q) ->
    {503, #{<<"retry-after">> => <<"5">>}, #{error => <<"the node that keeps this channel does not answer: try again">>,
                                             code => channel_owner_unavailable}};
result({error, channel_busy}, _Prod, _Q) ->
    {409, #{}, #{error => <<"another order on this channel is in flight: send this one again">>, code => channel_busy}};
result({error, {invalid_payment, Why}}, Prod, Q) ->
    required(Prod, Q, reason(Why));
result({error, [price_changed]}, Prod, Q) ->
    required(Prod, Q, <<"the price changed">>);
result({error, {paid_not_fulfilled, #{receipt := Receipt} = Sale}}, _Prod, _Q) ->
    {500, #{<<"payment-response">> => encode(Receipt)},
     (sale(Sale))#{error => <<"paid, but the goods could not be delivered: the payment will be refunded">>}};
result({error, sold_out}, _Prod, _Q) ->
    {409, #{}, #{error => <<"sold out">>}};
result({error, buyer_quota}, _Prod, _Q) ->
    {409, #{}, #{error => <<"this buyer's quota of the product is used up">>}};
result({error, Why}, _Prod, _Q) when Why =:= drop_not_open; Why =:= drop_window_open; Why =:= not_selected;
                                     Why =:= already_claimed; Why =:= over_per_winner ->
    %% a fair drop's rules (cse_drop): nothing paid
    {403, #{}, #{error => atom_to_binary(Why)}};
result({error, in_progress}, _Prod, _Q) ->
    %% its first sending is still being settled: the buyer must not take it for unpaid
    {409, #{}, #{error => <<"this payment's order is still running">>, code => in_progress}};
result({error, {payment_outcome_unknown, #{order := Id}}}, _Prod, _Q) ->
    {502, #{}, #{error => <<"the payment's settlement did not answer: the order is kept until it is reconciled">>,
                 order_id => Id, code => payment_outcome_unknown}};
result({error, mismatch}, Prod, Q) ->
    required(Prod, Q, <<"the payment does not pay this order at its current price">>);
result({error, invalid_payload}, Prod, Q) ->
    required(Prod, Q, <<"invalid_payload">>);
result({error, Why}, _Prod, _Q) ->
    {409, #{}, #{error => reason(Why)}}.

sale(#{order := Id, product := P, qty := Q, total := T, receipt := R} = S) ->
    #{order_id => Id, sku => P, qty => Q, total => units(T, maps:get(product, S)), currency => currency(),
      payer => maps:get(<<"payer">>, R, null), transaction => maps:get(<<"transaction">>, R, null)}.

%% -- x402's objects ---------------------------------------------------------------------

%% What Qty of a product costs, as x402's PaymentRequirements ("exact").
%% The amount is in the asset's smallest unit (asset_decimals): a price in cents
%% (decimals 2) is 10,000 of USDC's (decimals 6), not 1.
requirements(#{price := Price} = Prod, Qty) ->
    #{<<"scheme">> => <<"exact">>, <<"network">> => cfg(network),
      <<"amount">> => integer_to_binary(atomic(Prod, Price * Qty)),
      <<"asset">> => cfg(asset), <<"payTo">> => pay_to(), <<"maxTimeoutSeconds">> => cfg(max_timeout_s),
      <<"extra">> => cfg(extra)}.

required(Prod, Q, Error) ->
    Body = payment_required(Prod, Q, Error),
    {402, #{<<"payment-required">> => encode(Body)}, Body}.

%% x402's PaymentRequired for Qty of a product.
payment_required(#{name := Name} = Prod, Q, Error) ->
    #{<<"x402Version">> => ?V, <<"error">> => Error,
             <<"resource">> => #{<<"url">> => iolist_to_binary([cfg(resource_base), "/orders"]),
                                 <<"description">> => iolist_to_binary([integer_to_binary(Q), " x ", Name]),
                                 <<"mimeType">> => <<"application/json">>},
             <<"accepts">> => [requirements(Prod, Q)] ++ [upto_requirements(Prod, Q) || lists:member(upto, cfg(schemes))]
                              ++ [batch_requirements(Prod, Q) || lists:member(batch, cfg(schemes)),
                                                                 cse_channels:receiver_authorizer() =/= undefined],
             <<"extensions">> => #{}}.

%% upto's PaymentRequirements: Qty's price the ceiling; extra names the facilitator,
%% whom the client's Permit2 witness lets settle it (upto_facilitator_address)
upto_requirements(Prod, Qty) ->
    R = requirements(Prod, Qty),
    R#{<<"scheme">> => <<"upto">>,
       <<"extra">> => (maps:get(<<"extra">>, R))#{<<"facilitatorAddress">> => cfg(upto_facilitator_address)}}.

%% batch-settlement's PaymentRequirements: the order's price; extra names the receiver
%% authorizer, the least withdraw delay, the deposit transfer (EIP-3009) and the least deposit
batch_requirements(Prod, Qty) ->
    R = requirements(Prod, Qty),
    Env = application:get_env(cse, x402, #{}),
    R#{<<"scheme">> => <<"batch-settlement">>,
       <<"extra">> => (maps:get(<<"extra">>, R))#{<<"receiverAuthorizer">> => cse_channels:receiver_authorizer(),
                                                  <<"withdrawDelay">> => maps:get(batch_withdraw_delay_s, Env, 3600),
                                                  <<"assetTransferMethod">> => <<"eip3009">>,
                                                  <<"minDeposit">> => maps:get(batch_min_deposit, Env, <<"1000000">>)}}.

%% The payment pays exactly this requirement: scheme, network, amount, asset, payee.
matches(Acc, Req) when is_map(Acc) ->
    lists:all(fun(K) -> same(K, maps:get(K, Acc, undefined), maps:get(K, Req)) end,
              [<<"scheme">>, <<"network">>, <<"amount">>, <<"asset">>, <<"payTo">>]);
matches(_, _) -> false.

same(K, A, B) when is_binary(A), (K =:= <<"asset">> orelse K =:= <<"payTo">>) -> string:lowercase(A) =:= string:lowercase(B);
same(_, A, B) -> A =:= B.

%% One order per payment: its payer and nonce.
order_id(#{<<"payload">> := #{<<"authorization">> := #{<<"from">> := F, <<"nonce">> := N}}}) ->
    <<"x402-", (binary:encode_hex(crypto:hash(sha256, [string:lowercase(F), $:, N]), lowercase))/binary>>;
%% upto's: Permit2's nonce, its own namespace (it is not EIP-3009's)
order_id(#{<<"payload">> := #{<<"permit2Authorization">> := #{<<"from">> := F, <<"nonce">> := N}}}) ->
    <<"x402-", (binary:encode_hex(crypto:hash(sha256, [string:lowercase(F), ":permit2:", N]), lowercase))/binary>>;
%% batch-settlement's: its channel and its voucher's ceiling (each voucher is one charge)
order_id(#{<<"payload">> := #{<<"voucher">> := #{<<"channelId">> := Cid, <<"maxClaimableAmount">> := M}}}) ->
    <<"x402-", (binary:encode_hex(crypto:hash(sha256, [string:lowercase(Cid), ":batch:", M]), lowercase))/binary>>.

payload(Sig) ->
    case catch decode(Sig) of
        #{<<"x402Version">> := ?V} = P -> P;
        _ -> throw({reply, 400, #{error => <<"PAYMENT-SIGNATURE is not an x402 version 2 payment (base64 JSON)">>}})
    end.

encode(Term) -> base64:encode(iolist_to_binary(json:encode(Term))).
decode(B64) -> json:decode(base64:decode(B64)).

%% -- the facilitator ----------------------------------------------------------------------

verify(Payload, Req) ->
    case facilitator(verify, Payload, Req) of
        #{<<"isValid">> := true} -> ok;
        #{<<"invalidReason">> := Why} -> {error, {invalid_payment, Why}};
        Other -> {error, {invalid_payment, facilitator_error(Other)}}
    end.

settle(Payload, Req) ->
    case facilitator(settle, Payload, Req) of
        #{<<"success">> := true} = R ->
            %% what was paid, kept with the receipt: a refund pays back exactly that
            {ok, (maps:with([<<"success">>, <<"transaction">>, <<"network">>, <<"payer">>], R))#{
                   <<"amount">> => maps:get(<<"amount">>, Req), <<"asset">> => maps:get(<<"asset">>, Req)}};
        #{<<"success">> := false} = R -> {error, maps:get(<<"errorReason">>, R, <<"settle_failed">>)};
        %% no answer, or not one: it may have settled; never taken for a failure, and the
        %% desk asks again later (reconcile_payment/2)
        Other -> {unknown, facilitator_error(Other), {?MODULE, reconcile_payment, [Payload, Req]}}
    end.

%% Did an unanswered settlement pay? Asked, in this order, of:
%%   - a facilitator module that knows (status/2 -> {paid, Receipt} | not_paid | unknown);
%%   - the chain, when chain_rpc names a node (cse_chain, read only): the payer's nonce used
%%     by a transfer of this amount to this payee, paid; used otherwise (spent elsewhere,
%%     so this authorization never will be), or unused past its validBefore, not paid;
%%     unused and still valid, settled again;
%%   - the facilitator, settling the same authorization again: it settles once, so this
%%     never charges twice, and settled now it is paid. Any refusal stays unknown:
%%     "expired", "insufficient funds" and "already used" are also what a first
%%     settlement that went through leaves behind.
%% A person resolves what stays unknown (cse_sales:reconcile/2).
reconcile_payment(Payload, Req) ->
    Mod = cfg(facilitator),
    Knows = is_atom(Mod) andalso Mod =/= undefined andalso
            code:ensure_loaded(Mod) =:= {module, Mod} andalso erlang:function_exported(Mod, status, 2),
    Upto = maps:get(<<"scheme">>, Req, <<"exact">>) =:= <<"upto">>,
    case {Knows, cfg(chain_rpc)} of
        {true, _} -> Mod:status(Payload, Req);
        {false, undefined} -> settle_again(Payload, Req);
        %% the chain lookup reads EIP-3009's nonces; a Permit2 one is the facilitator's to settle once
        {false, _} when Upto -> settle_again(Payload, Req);
        {false, Rpc} -> on_chain(Rpc, Payload, Req)
    end.

on_chain(Rpc, #{<<"payload">> := #{<<"authorization">> := #{<<"from">> := From, <<"nonce">> := Nonce} = A}} = Payload,
         #{<<"asset">> := Token, <<"payTo">> := To, <<"amount">> := Amount} = Req) ->
    Now = erlang:system_time(second),
    case cse_chain:used(Rpc, Token, From, Nonce) of
        {ok, true} ->
            %% every block since the authorization could first be used, at most chain_max_blocks:
            %% not found where every block was read is proof (spent elsewhere); not found where
            %% the search stopped short is not
            Since = binary_to_integer(maps:get(<<"validAfter">>, A, <<"0">>)),
            Needed = (Now - Since) div max(1, cfg(chain_block_s)) + 100,
            Blocks = min(Needed, cfg(chain_max_blocks)),
            case cse_chain:transfer(Rpc, Token, From, Nonce, To, binary_to_integer(Amount), Blocks,
                                    cfg(chain_max_range)) of
                {ok, Tx} ->
                    {paid, #{<<"success">> => true, <<"transaction">> => Tx, <<"network">> => cfg(network),
                             <<"payer">> => From}};
                none when Blocks >= Needed -> not_paid;
                _ -> unknown
            end;
        {ok, false} ->
            case Now >= binary_to_integer(maps:get(<<"validBefore">>, A, <<"0">>)) of
                true -> not_paid;                   %% it can never be used now
                false -> settle_again(Payload, Req)
            end;
        {error, _} -> unknown
    end;
on_chain(_Rpc, _Payload, _Req) ->
    unknown.

settle_again(Payload, Req) ->
    case facilitator(settle, Payload, Req) of
        #{<<"success">> := true} = R ->
            {paid, maps:with([<<"success">>, <<"transaction">>, <<"network">>, <<"payer">>], R)};
        _ -> unknown
    end.

%% A refund (cse_sales' refund_with): the part of an x402 payment whose goods were not
%% delivered, paid back to its payer, signed by the seller's signer (refund_signer,
%% an cse_signer: eSE holds no key) and settled by the facilitator. A refund payment
%% once signed is sent again until it settles or expires (its nonce settles once), so a
%% lost answer never refunds twice.
%% a batch-settlement order: paid back from its channel's escrow (cse_channels:refund/3);
%% what is left of the deposit short of it, as any x402 refund (below)
refund(#{receipt := #{<<"extra">> := #{<<"chargedAmount">> := Charged, <<"channelState">> := #{<<"channelId">> := Cid}}},
         qty := Q, unfulfilled := U} = Rf) when Q > 0, not is_map_key(channel_short, Rf) ->
    Amount = binary_to_integer(Charged) * U div Q,
    case catch cse_channels:refund(Cid, Amount, maps:get(state, Rf, undefined)) of
        short -> refund(Rf#{channel_short => true});
        {'EXIT', Why} -> {retry, {channels, Why}, maps:get(state, Rf, undefined)};
        Answer -> Answer
    end;
refund(#{receipt := #{<<"amount">> := Paid0, <<"asset">> := Asset, <<"payer">> := Payer, <<"network">> := Net} = Rc,
         qty := Q, unfulfilled := U} = Rf) when is_binary(Payer), Q > 0 ->
    %% a batch-settlement receipt's amount is its deposit (or none): what the order cost is chargedAmount
    Paid = maps:get(<<"chargedAmount">>, maps:get(<<"extra">>, Rc, #{}), Paid0),
    Amount = binary_to_integer(Paid) * U div Q,
    Req = #{<<"scheme">> => <<"exact">>, <<"network">> => Net, <<"amount">> => integer_to_binary(Amount),
            <<"asset">> => Asset, <<"payTo">> => Payer, <<"maxTimeoutSeconds">> => cfg(max_timeout_s),
            <<"extra">> => cfg(extra)},
    Now = erlang:system_time(second),
    Signed = case maps:get(state, Rf, undefined) of
        #{payload := P, valid_before := VB} when Now < VB -> {ok, P};
        _ ->
            case cfg(refund_signer) of
                undefined -> {failed, no_refund_signer};
                Signer -> cse_signer:sign(Signer, Req, #{<<"description">> => <<"refund of ", (maps:get(order, Rf))/binary>>})
            end
    end,
    case Signed of
        {ok, #{<<"payload">> := #{<<"authorization">> := #{<<"validBefore">> := VBs}}} = Payload} ->
            State = #{payload => Payload, valid_before => binary_to_integer(VBs)},
            case facilitator(settle, Payload, Req) of
                #{<<"success">> := true} = R ->
                    {ok, (maps:with([<<"transaction">>, <<"network">>], R))#{<<"amount">> => maps:get(<<"amount">>, Req),
                                                                           <<"to">> => Payer}};
                #{<<"success">> := false} = R -> {retry, maps:get(<<"errorReason">>, R, settle_failed), State};
                Other -> {retry, facilitator_error(Other), State}
            end;
        {failed, _} = F -> F;
        {ok, _} -> {failed, signer_answer_malformed};
        {error, Why} -> {failed, {signer, Why}}
    end;
refund(_) ->
    {failed, not_an_x402_payment}.

%% Whom the desk's per-buyer rate counts (rate_by): the connecting peer (default), the
%% first X-Forwarded-For address (behind a proxy that sets it), or the payer (as it
%% claims itself: only where peers are trusted).
rate_key(HttpReq, Payer) ->
    Peer = maps:get(peer, HttpReq, undefined),
    case cfg(rate_by) of
        payer -> Payer;
        forwarded ->
            case maps:get(<<"x-forwarded-for">>, maps:get(headers, HttpReq, #{}), undefined) of
                undefined -> fallback(Peer, Payer);
                Xff -> string:trim(hd(binary:split(Xff, <<",">>)))
            end;
        _ -> fallback(Peer, Payer)
    end.

fallback(undefined, Payer) -> Payer;
fallback(Peer, _) -> Peer.

facilitator(Op, Payload, Req) ->
    case cfg(facilitator) of
        {http, Base} -> post(iolist_to_binary([Base, "/", atom_to_binary(Op)]),
                             #{<<"x402Version">> => ?V, <<"paymentPayload">> => Payload,
                               <<"paymentRequirements">> => Req});
        Mod when is_atom(Mod), Mod =/= undefined -> Mod:Op(Payload, Req);
        _ -> throw({reply, 500, #{error => <<"x402 has no facilitator configured">>}})
    end.

%% through cse_http's pool: a peak's verifies and settles are not queued behind 2 connections
post(Url, Body) ->
    case cse_http:post(Url, [], iolist_to_binary(json:encode(Body)), 30_000) of
        {ok, 200, _, Resp} -> catch json:decode(Resp);
        Other -> {http_error, Other}
    end.

%% the facilitator, for cse_channels: its answer (a map), or what came instead
facilitator_call(Op, Payload, Req) -> facilitator(Op, Payload, Req).

facilitator_error({http_error, _}) -> <<"facilitator_unavailable">>;
facilitator_error(_) -> <<"facilitator_error">>.

reason(B) when is_binary(B) -> B;
reason(A) when is_atom(A) -> atom_to_binary(A);
reason(L) when is_list(L) -> iolist_to_binary(lists:join(<<", ">>, [reason(X) || X <- L]));
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- the catalog ---------------------------------------------------------------------------

%% the products sold over x402
sold() -> [P || #{protocols := Ps} = P <- cse_sales:products(), lists:member(x402, Ps), payable(P)].

%% A product's price, as the asset's amount: only for a currency the asset stands
%% for (currencies: USDC, and USD at par), at a precision the asset can pay.
payable(#{price := Price} = Prod) ->
    D = maps:get(decimals, Prod, cfg(asset_decimals)),
    A = cfg(asset_decimals),
    lists:member(maps:get(currency, Prod, currency()), cfg(currencies))
        andalso (D =< A orelse Price rem pow10(D - A) =:= 0).

atomic(Prod, X) ->
    D = maps:get(decimals, Prod, cfg(asset_decimals)),
    A = cfg(asset_decimals),
    case D =< A of
        true -> X * pow10(A - D);
        false -> X div pow10(D - A)          %% exact: payable/1 refused the rest
    end.

pow10(N) -> pow10(N, 1).
pow10(0, Acc) -> Acc;
pow10(N, Acc) -> pow10(N - 1, Acc * 10).

sold(Sku) when is_binary(Sku) ->
    case cse_sales:product(Sku) of
        {ok, #{protocols := Ps} = P} ->
            case lists:member(x402, Ps) of
                true ->
                    payable(P) orelse throw({reply, 404, #{error => <<"not payable over x402: its currency or precision "
                                                                       "is not the asset's">>}}),
                    P#{name => maps:get(name, P, Sku)};
                false -> throw({reply, 404, #{error => <<"not sold over x402">>}})
            end;
        _ -> throw({reply, 404, #{error => <<"unknown sku">>}})
    end;
sold(_) -> throw({reply, 400, #{error => <<"an order needs a known sku and a whole qty >= 1">>}}).

item(#{product := P, price := Price} = Prod) ->
    A = cse_sales:available(P),
    #{sku => P, name => maps:get(name, Prod, P), price => units(Price, P), price_atomic => integer_to_binary(Price),
      in_stock => A}.

units(Atomic, P) ->
    {ok, #{decimals := D}} = cse_sales:product(P),
    Atomic / math:pow(10, D).

body(Raw) ->
    case catch json:decode(Raw) of
        #{} = M -> M;
        _ -> #{}
    end.

currency() -> maps:get(<<"name">>, cfg(extra), <<"USDC">>).

pay_to() ->
    case cfg(pay_to) of
        undefined -> throw({reply, 500, #{error => <<"x402 has no pay_to address configured">>}});
        A -> A
    end.

%% the settings, merged once with their defaults (again only when the app env changes)
cfg(K) ->
    Env = application:get_env(cse, x402, #{}),
    case persistent_term:get({?MODULE, cfg}, undefined) of
        {Env, M} -> maps:get(K, M);
        _ ->
            M = defaults(Env),
            persistent_term:put({?MODULE, cfg}, {Env, M}),
            maps:get(K, M)
    end.

defaults(Env) ->
    maps:merge(#{network => <<"eip155:84532">>,
                             asset => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>,
                             extra => #{<<"name">> => <<"USDC">>, <<"version">> => <<"2">>},
                             max_timeout_s => 120, resource_base => <<>>, pay_to => undefined,
                 asset_decimals => 6, currencies => [<<"USDC">>, <<"USD">>], rate_by => peer,
                 refund_signer => undefined, chain_rpc => undefined, chain_block_s => 2, chain_max_range => 199, chain_max_blocks => 50_000,
                 facilitator => undefined, schemes => [exact], upto_facilitator_address => undefined,
                 batch_withdraw_delay_s => 3600, batch_min_deposit => <<"1000000">>},
               Env).
