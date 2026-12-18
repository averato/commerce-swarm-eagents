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

-export([handle/1, requirements/2, order_id/1, encode/1, decode/1]).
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
%% a fair drop's entries (cse_drop): the winner is the payer of the payment that claims
route(<<"POST">>, [<<"drops">>, Id, <<"entries">>], #{body := Raw}) ->
    case body(Raw) of
        #{<<"buyer">> := B} when is_binary(B) ->
            case catch cse_drop:enter(Id, B) of
                {ok, entered} -> {202, #{}, #{drop => Id, buyer => B, status => entered}};
                {error, {not_entering, Ph}} -> {409, #{}, #{error => <<"not entering">>, phase => Ph}};
                {error, unknown_drop} -> {404, #{}, #{error => <<"unknown drop">>}};
                _ -> {404, #{}, #{error => <<"no drops here">>}}
            end;
        _ -> {400, #{}, #{error => <<"an entry needs {\"buyer\": its payer address}">>}}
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

order(#{<<"qty">> := Q} = B, Sig, HttpReq) when is_integer(Q), Q > 0 ->
    Prod = sold(maps:get(<<"sku">>, B, maps:get(<<"product">>, B, undefined))),
    case Sig of
        undefined ->
            case cse_sales:quote(maps:get(product, Prod), Q) of
                {ok, #{available := false}} -> result({error, sold_out}, Prod, Q);
                _ -> required(Prod, Q, <<"PAYMENT-SIGNATURE header is required">>)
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
%% per-buyer rate is not keyed on the payment's own, unverified payer)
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
                      rate_key => rate_key(maps:get(request, Ctx, #{}), string:lowercase(F))},
            cse_sales:buy(Order, #{check => fun() -> verify(Payload, Req) end,
                                   pay => fun(_Res) -> settle(Payload, Req) end})
    end;
purchase(_Prod, _Q, _, _) ->
    {error, invalid_payload}.

result({ok, Sale}, _Prod, _Q) ->
    #{receipt := Receipt} = Sale,
    {201, #{<<"payment-response">> => encode(Receipt)}, sale(Sale)};
result({busy, Ms}, _Prod, _Q) ->
    {429, #{<<"retry-after">> => integer_to_binary(max(1, (Ms + 999) div 1000))},
     #{error => <<"busy: try again later">>}};
result({error, {payment_failed, Why}}, Prod, Q) ->
    required(Prod, Q, reason(Why));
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
             <<"accepts">> => [requirements(Prod, Q)], <<"extensions">> => #{}}.

%% The payment pays exactly this requirement: scheme, network, amount, asset, payee.
matches(Acc, Req) when is_map(Acc) ->
    lists:all(fun(K) -> same(K, maps:get(K, Acc, undefined), maps:get(K, Req)) end,
              [<<"scheme">>, <<"network">>, <<"amount">>, <<"asset">>, <<"payTo">>]);
matches(_, _) -> false.

same(K, A, B) when is_binary(A), (K =:= <<"asset">> orelse K =:= <<"payTo">>) -> string:lowercase(A) =:= string:lowercase(B);
same(_, A, B) -> A =:= B.

%% One order per payment: its payer and nonce.
order_id(#{<<"payload">> := #{<<"authorization">> := #{<<"from">> := F, <<"nonce">> := N}}}) ->
    <<"x402-", (binary:encode_hex(crypto:hash(sha256, [string:lowercase(F), $:, N]), lowercase))/binary>>.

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
    case {Knows, cfg(chain_rpc)} of
        {true, _} -> Mod:status(Payload, Req);
        {false, undefined} -> settle_again(Payload, Req);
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
refund(#{receipt := #{<<"amount">> := Paid, <<"asset">> := Asset, <<"payer">> := Payer, <<"network">> := Net},
         qty := Q, unfulfilled := U} = Rf) when is_binary(Payer), Q > 0 ->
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

post(Url, Body) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    case httpc:request(post, {binary_to_list(Url), [], "application/json", iolist_to_binary(json:encode(Body))},
                       [{timeout, 30_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Resp}} -> catch json:decode(Resp);
        Other -> {http_error, Other}
    end.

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
    {ok, #{available := A}} = cse_sales:quote(P, 1),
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
                 facilitator => undefined},
               Env).
