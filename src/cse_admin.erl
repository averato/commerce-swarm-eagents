%% cse_admin.erl
%% The sales desk for its operators, over HTTP (served by cse_x402_httpd and
%% cse_x402_cowboy beside the sales), and its metrics for Prometheus.
%%
%%   GET  /admin/stats                        the desk's counters and each product's figures
%%   GET  /admin/products                     the products
%%   POST /admin/products                     {"product", "stock", "price", ...}: one more (add_product/1)
%%   POST /admin/products/<sku>/price         {"price"}: every seller, all or none
%%   POST /admin/products/<sku>/restock       {"qty"}
%%   POST /admin/products/<sku>/stock_events  {"kind": "received" | "shrink", "qty", "ref"}: the warehouse's,
%%                                            each once by its ref
%%   GET  /admin/products/<sku>/stock         eSE's view: free, held, sold, withdrawn
%%   GET  /admin/orders/<id>                  an order's state
%%   GET  /admin/unsettled                    the orders whose payment's outcome is unknown
%%   POST /admin/orders/<id>/reconcile        {"outcome": "paid", "receipt": {...}} | {"outcome": "not_paid"}
%%   GET  /admin/refunds                      the refunds
%%   POST /admin/refunds/<id>/refunded        {"receipt": {...}}: paid outside eSE
%%   GET  /admin/sales?after=<seq>&limit=<n>  the sales feed: sales and refunds paid, in order, after seq
%%                                            (limit 100 by default, at most 1000) -> {"entries", "next"}
%%   GET  /metrics                            Prometheus' text format
%%
%% Each needs its Bearer token: the app env admin_token for /admin, metrics_token for
%% /metrics (the admin token opens it too). Without the token set, the area is closed
%% (403): it is never open by default.
-module(cse_admin).

-export([handle/1, route/1, metrics/0]).

route(<<"/admin", _/binary>>) -> admin;
route(<<"/metrics">>) -> metrics;
route(_) -> none.

handle(#{path := Path, method := M} = Req) ->
    Area = route(Path),
    case allowed(Area, Req) of
        closed -> {403, #{}, #{error => <<"closed: no token is set for it">>}};
        false -> {401, #{<<"www-authenticate">> => <<"Bearer">>}, #{error => <<"unauthorized">>}};
        true when Area =:= metrics -> {200, #{}, {raw, <<"text/plain; version=0.0.4">>, metrics()}};
        true ->
            try admin(M, binary:split(Path, <<"/">>, [global, trim_all]), input(M, Req)) of
                {Code, Body} -> {Code, #{}, jsonable(Body)}
            catch C:E ->
                logger:error("[cse_admin] ~s ~s: ~0p:~0p", [M, Path, C, E]),
                {400, #{}, #{error => <<"bad request">>}}
            end
    end.

%% a GET's query (its parameters), anything else's JSON body
input(<<"GET">>, Req) -> maps:from_list(uri_string:dissect_query(maps:get(qs, Req, <<>>)));
input(_, Req) -> body(Req).

int(B, Default) when is_binary(B) -> try binary_to_integer(B) catch _:_ -> Default end;
int(_, Default) -> Default.

allowed(none, _) -> false;
allowed(Area, #{headers := H}) ->
    Tokens = [T || K <- case Area of admin -> [admin_token]; metrics -> [metrics_token, admin_token] end,
                   {ok, T} <- [application:get_env(cse, K)], is_binary(T), T =/= <<>>],
    case {Tokens, maps:get(<<"authorization">>, H, <<>>)} of
        {[], _} -> closed;
        {_, <<"Bearer ", Given/binary>>} -> lists:any(fun(T) -> same(T, Given) end, Tokens);
        _ -> false
    end;
allowed(_, _) -> false.

%% compared in constant time
same(A, B) when byte_size(A) =:= byte_size(B) -> crypto:hash_equals(A, B);
same(_, _) -> false.

%% the sales feed: whoever keeps the books elsewhere reads what follows its last seq
admin(<<"GET">>, [<<"admin">>, <<"sales">>], Q) ->
    After = int(maps:get(<<"after">>, Q, <<"0">>), 0),
    Limit = int(maps:get(<<"limit">>, Q, <<"100">>), 100),
    case After >= 0 andalso Limit >= 1 of
        true ->
            {Entries, Next} = cse_sales:sales_feed(After, Limit),
            {200, #{entries => Entries, next => Next}};
        false -> {400, #{error => <<"after: 0 or more; limit: 1 to 1000">>}}
    end;
admin(<<"GET">>, [<<"admin">>, <<"stats">>], _) -> {200, cse_sales:stats()};
admin(<<"GET">>, [<<"admin">>, <<"products">>], _) -> {200, #{products => cse_sales:products()}};
admin(<<"POST">>, [<<"admin">>, <<"products">>], B) ->
    Spec = maps:from_list([{binary_to_existing_atom(K), spec_value(K, V)} || K := V <- B,
                           lists:member(K, [<<"product">>, <<"name">>, <<"stock">>, <<"price">>, <<"sellers">>,
                                            <<"min_price">>, <<"max_price">>, <<"max_per_buyer">>, <<"stock_min">>,
                                            <<"currency">>, <<"decimals">>, <<"protocols">>])]),
    answer(catch cse_sales:add_product(Spec), 201);
admin(<<"POST">>, [<<"admin">>, <<"products">>, P, <<"price">>], #{<<"price">> := Price}) when is_integer(Price) ->
    answer(cse_sales:set_price(P, Price), 200);
admin(<<"POST">>, [<<"admin">>, <<"products">>, P, <<"restock">>], #{<<"qty">> := Q}) when is_integer(Q), Q > 0 ->
    answer(cse_sales:restock(P, Q), 200);
admin(<<"POST">>, [<<"admin">>, <<"products">>, P, <<"stock_events">>],
      #{<<"kind">> := K, <<"qty">> := Q, <<"ref">> := Ref}) when K =:= <<"received">>; K =:= <<"shrink">> ->
    answer(cse_sales:stock_event(P, #{kind => binary_to_existing_atom(K), qty => Q, ref => Ref}), 200);
admin(<<"GET">>, [<<"admin">>, <<"products">>, P, <<"stock">>], _) -> answer(cse_sales:stock_report(P), 200);
admin(<<"GET">>, [<<"admin">>, <<"orders">>, Id], _) ->
    case cse_sales:order(Id) of
        {ok, St} -> {200, (order_view(St))#{order => Id}};
        E -> answer(E, 200)
    end;
admin(<<"GET">>, [<<"admin">>, <<"unsettled">>], _) -> {200, #{unsettled => cse_sales:unsettled()}};
admin(<<"POST">>, [<<"admin">>, <<"orders">>, Id, <<"reconcile">>], B) ->
    Outcome = case B of
        #{<<"outcome">> := <<"paid">>} -> {paid, maps:get(<<"receipt">>, B, #{})};
        #{<<"outcome">> := <<"not_paid">>} -> not_paid;
        _ -> bad
    end,
    answer(cse_sales:reconcile(Id, Outcome), 200);
admin(<<"GET">>, [<<"admin">>, <<"refunds">>], _) -> {200, #{refunds => cse_sales:refunds()}};
admin(<<"POST">>, [<<"admin">>, <<"refunds">>, Id, <<"refunded">>], B) ->
    answer(cse_sales:refunded(Id, maps:get(<<"receipt">>, B, #{})), 200);
admin(_, _, _) -> {404, #{error => <<"not found">>}}.

%% an order's state, as JSON can say it
order_view(pending) -> #{state => pending};
order_view({held, Res}) -> #{state => held, reservation => maps:without([ref], Res)};
order_view({unsettled, Res}) -> #{state => unsettled, why => maps:get(why, Res, null),
                                  reservation => maps:without([ref, reconcile, group, why], Res)};
order_view({done, {ok, Sale}}) -> #{state => done, result => ok, sale => Sale};
order_view({done, {error, {Why, #{} = Sale}}}) -> #{state => done, result => error, why => Why, sale => Sale};
order_view({done, {error, Why}}) -> #{state => done, result => error, why => Why};
order_view(Other) -> #{state => Other}.

spec_value(<<"protocols">>, Ps) when is_list(Ps) -> [binary_to_existing_atom(P) || P <- Ps];
spec_value(_, V) -> V.

answer(ok, Code) -> {Code, #{ok => true}};
answer({ok, R}, Code) -> {Code, R};
answer({group, Rs}, Code) -> {Code, #{group => [#{order => Id, answer => A} || {Id, A} <- Rs]}};
answer({error, Why}, _) -> {409, #{error => Why}};
answer({'EXIT', Why}, _) -> {400, #{error => Why}};
answer(Other, Code) -> {Code, Other}.

%% -- Prometheus ---------------------------------------------------------------------------

metrics() ->
    #{products := Ps} = Stats = cse_sales:stats(),
    Counters = [{K, V} || K := V <- Stats, is_integer(V)],
    Unsettled = length(cse_sales:unsettled()),
    Due = length([x || #{status := St} <- cse_sales:refunds(), St =/= refunded]),
    iolist_to_binary([
        [["# TYPE cse_sales_", atom_to_list(K), " ", kind(K), "\n",
          "cse_sales_", atom_to_list(K), " ", integer_to_list(V), "\n"] || {K, V} <- lists:sort(Counters)],
        "# TYPE cse_sales_unsettled_orders gauge\nese_sales_unsettled_orders ", integer_to_list(Unsettled), "\n",
        "# TYPE cse_sales_refunds_open gauge\nese_sales_refunds_open ", integer_to_list(Due), "\n",
        [["# TYPE cse_product_", F, " gauge\n",
          [["cse_product_", F, "{product=\"", label(P), "\"} ", integer_to_list(maps:get(Key, Prod, 0)), "\n"]
           || #{product := P} = Prod <- Ps]] || {F, Key} <- [{"stock", stock}, {"held", held}, {"sold", sold},
                                                             {"revenue", revenue}, {"price", price}]]]).

kind(in_flight) -> "gauge";
kind(_) -> "counter".

%% a label value, escaped as Prometheus asks
label(B) -> binary:replace(binary:replace(binary:replace(B, <<"\\">>, <<"\\\\">>, [global]),
                                          <<"\"">>, <<"\\\"">>, [global]), <<"\n">>, <<"\\n">>, [global]).

%% -- JSON ---------------------------------------------------------------------------------

body(#{body := <<>>}) -> #{};
body(#{body := B}) ->
    case catch json:decode(B) of
        #{} = M -> M;
        _ -> #{}
    end;
body(_) -> #{}.

%% the desk's terms as JSON: tuples, pids and the like as their text
jsonable(M) when is_map(M) -> maps:from_list([{key(K), jsonable(V)} || K := V <- M]);
jsonable(L) when is_list(L) -> [jsonable(X) || X <- L];
jsonable(B) when is_binary(B); is_number(B); is_boolean(B); B =:= null -> B;
jsonable(A) when is_atom(A) -> atom_to_binary(A);
jsonable(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

key(K) when is_atom(K); is_binary(K) -> K;
key(K) -> iolist_to_binary(io_lib:format("~0p", [K])).
