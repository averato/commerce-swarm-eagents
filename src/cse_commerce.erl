%% cse_commerce.erl
%% Selling over eagent's commerce protocols (eagent's apps/commerce): ACP
%% (OpenAI and Stripe's Agentic Commerce Protocol), UCP (the Universal
%% Commerce Protocol, with AP2 mandates when configured) and MPP (the Machine
%% Payments Protocol: evm and stripe), served on eSE's
%% sales desk. As eSE uses eagent elsewhere (ese_eagent), there is no
%% dependency: the protocols are served when eagent's commerce modules are on
%% the node, and answered 404 when they are not.
%%
%%   POST /checkout_sessions[/:id[/complete|/cancel]], GET /checkout_sessions/:id    ACP
%%   GET /.well-known/ucp; POST /checkout-sessions, PUT, GET, .../complete, .../cancel UCP
%%   POST /mpp/orders {"sku", "qty"}                                                   MPP (commerce_mpp:sell/3)
%%
%% Each protocol's shop is eSE's desk for the products whose protocols list it
%% (cse_shop_acp, cse_shop_ucp, cse_shop_mpp, given as {Module, #{peer}}: eagent's
%% commerce from f4acca8 on): a checkout's payment goes through
%% cse_sales:buy/2 (admission, sold out at once, an order paid once).
%%
%% Settings, the app env `commerce` (a map): acp => commerce_acp's opts (merchant,
%% handlers, auth, ...), ucp => commerce_ucp's (merchant, endpoint, ap2, ...),
%% mpp => commerce_mpp's (secret, required: the challenges' HMAC key; realm,
%% methods, pay_to and asset for evm, network_id for stripe);
%% eSE sets their shop. x402 over eagent's commerce needs nothing here: its
%% commerce_x402 is a facilitator module for cse_x402 (app env x402's facilitator).
-module(cse_commerce).

-export([handle/1, available/1, route/1]).
-export([quote/3, reserve/2, confirm/3, release/2, buy/4, buy_lines/4]).

%% Which protocol serves a request's path, or none.
route(<<"/checkout_sessions", _/binary>>) -> acp;
route(<<"/checkout-sessions", _/binary>>) -> ucp;
route(<<"/.well-known/ucp">>) -> ucp;
route(<<"/mpp/orders">>) -> mpp;
route(_) -> none.

%% Whether eagent's commerce serves Protocol on this node (its application started on first use).
available(P) ->
    Mod = mod(P),
    case code:ensure_loaded(Mod) of
        {module, Mod} -> case application:ensure_all_started(commerce) of {ok, _} -> true; _ -> false end;
        _ -> false
    end.

handle(#{path := Path} = Req) ->
    case route(Path) of
        none -> {404, #{}, #{error => <<"not found">>}};
        P ->
            case available(P) of
                true ->
                    Opts = maps:get(P, application:get_env(cse, commerce, #{}), #{}),
                    serve(P, Req, Opts);
                false ->
                    {404, #{}, #{error => <<(atom_to_binary(P))/binary, " is not served on this node "
                                            "(eagent's commerce is not loaded)">>}}
            end
    end.

%% The shop with this request's context ({Module, Context}, as eagent's commerce takes
%% it): the peer, for the desk's rate. The protocols may call the shop from another
%% process (ACP's and UCP's sessions complete in theirs), so it travels with the shop.
serve(mpp, Req, Opts) ->
    case is_map_key(secret, Opts) of
        true -> commerce_mpp:sell(Req, shop(mpp, Req), Opts);
        false -> {500, #{}, #{error => <<"mpp has no secret configured (the app env commerce's mpp)">>}}
    end;
serve(P, Req, Opts) ->
    (mod(P)):handle(Req, Opts#{shop => shop(P, Req)}).

mod(acp) -> commerce_acp;
mod(ucp) -> commerce_ucp;
mod(mpp) -> commerce_mpp.

shop(P, Req) -> {shop_mod(P), #{peer => maps:get(peer, Req, undefined)}}.

shop_mod(acp) -> cse_shop_acp;
shop_mod(ucp) -> cse_shop_ucp;
shop_mod(mpp) -> cse_shop_mpp.

%% -- the shop, for one protocol (eagent's commerce_shop callbacks) ---------------------------

%% only the products sold over P (their protocols)
sold(P, Sku) ->
    case cse_sales:product(Sku) of
        {ok, #{protocols := Ps} = Prod} -> lists:member(P, Ps) andalso {ok, Prod};
        _ -> false
    end.

quote(P, Sku, Qty) ->
    case sold(P, Sku) of
        {ok, Prod} ->
            {ok, Q} = cse_sales:quote(Sku, Qty),
            %% available from this node's slice or a peer's (sales_nodes)
            {ok, Q#{name => maps:get(name, Prod, Sku), available => cse_sales:available(Sku)}};
        false -> {error, unknown_product}
    end.

reserve(P, #{product := Sku} = Order) ->
    case sold(P, Sku) of
        {ok, _} -> cse_sales:reserve(Order#{protocol => atom_to_binary(P)});
        false -> {error, unknown_product}
    end.

confirm(_P, Id, Receipt) -> cse_sales:confirm(Id, Receipt).

release(_P, Id) -> cse_sales:release(Id).

%% a checkout paid: through the desk, paid once; its rate by the request's peer (Ctx),
%% and an MPP buyer that names itself in no way (source) known by its peer, not as
%% "mpp", one buyer for all of them
buy(P, Ctx, #{product := Sku} = Order, Steps) ->
    case sold(P, Sku) of
        {ok, _} ->
            Peer = maps:get(peer, Ctx, undefined),
            O1 = case Peer of undefined -> Order; _ -> Order#{rate_key => Peer} end,
            O2 = case {P, maps:get(buyer, O1, undefined), Peer} of
                {mpp, <<"mpp">>, Pr} when Pr =/= undefined -> O1#{buyer => <<"peer:", Pr/binary>>};
                _ -> O1
            end,
            cse_sales:buy(O2#{protocol => atom_to_binary(P)}, Steps);
        false -> {error, unknown_product}
    end.

%% a checkout of several lines paid as one, through the desk (cse_sales:buy_lines/2):
%% only when every line's product is sold over P; its rate by the request's peer
buy_lines(P, Ctx, Orders, Steps) ->
    case lists:all(fun(#{product := Sku}) -> sold(P, Sku) =/= false end, Orders) of
        true ->
            Os = case maps:get(peer, Ctx, undefined) of
                undefined -> Orders;
                Peer -> [O#{rate_key => Peer} || O <- Orders]
            end,
            cse_sales:buy_lines([O#{protocol => atom_to_binary(P)} || O <- Os], Steps);
        false -> {error, unknown_product}
    end.
