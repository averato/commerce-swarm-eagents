%% cse_console.erl
%% A test console for a commerce node: one web page (priv/console/index.html) and a small
%% JSON API under /console, served by the node's own HTTP front (cse_x402_httpd,
%% cse_x402_cowboy). From a browser, a tester adds products, buys over x402 as a buyer of
%% this node (cse_wallet: exact, and batch-settlement through a channel; upto with a
%% Permit2 ceiling), opens fair drops and enters them, claims and sweeps the channels, and
%% sees the desk's state: products and stock, stats, drops, both sides' channels, refunds,
%% the sales feed, and every exchange with the x402 headers decoded.
%%
%% Off unless started (start/1, from tools/test-console): /console then answers 404. Each
%% API call needs the console's token (header x-console-token); the page itself does not
%% (it asks for the token). Meant for a test node whose facilitator and signers are
%% stand-ins: it pays with the signers it is given, whatever they are.
%%
%%   start(#{token, exact_signer => {Mod, Opts}, typed_signer => Opts (cse_signer_typed),
%%           withdraw => {M, F} (a stand-in's "the buyer asks to withdraw", optional),
%%           self_url => this node's address (for eagent's clients, over HTTP),
%%           commerce => #{signer => Module} (eagent's commerce on the node: ACP, UCP and MPP
%%                       bought by its own clients, signing with Module:new/0's signer)})
%%
%% Every exchange the node serves while the console is on is logged (observe/2, from the
%% HTTP front), whoever sent it: the console's purchases, eagent's clients, outside agents.
%%
%% The operator's side goes through the node's own /admin API (cse_admin), with its admin
%% token (app env admin_token), each exchange logged: prices, the warehouse's stock events,
%% orders whose payment's outcome is unknown and their reconciliation, refunds paid by hand,
%% the metrics. And a failure made on purpose: an order paid after its hold was given back,
%% so a refund is owed (and the desk's refunder pays it), as an exact payment or on a channel.
%%
%% The buyers are named by the tester; each has an address made from its name, a wallet
%% for exact payments (its signer's mode chosen per purchase) and one with channels.
-module(cse_console).

-export([start/1, stop/0, handle/1, observe/2]).

-define(LOG, cse_console_log).
-define(HOST, <<"http://cse.console">>).
-define(BIG, 1_000_000_000_000_000).

start(#{token := T} = Opts) when is_binary(T), byte_size(T) >= 16 ->
    Me = self(),
    Holder = spawn(fun() ->
        _ = ets:new(?LOG, [named_table, public, ordered_set]),
        Me ! {self(), ready},
        receive stop -> ok end
    end),
    receive {Holder, ready} -> ok end,
    persistent_term:put(?MODULE, Opts#{holder => Holder}),
    ok.

%% an exchange the node served (cse_x402_httpd:serve/1): logged while the console is on
observe(#{method := M, path := Path} = Req, {S, RH, RB}) ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> ok;
        _ ->
            Out = case RB of {raw, _, Bin} -> Bin; _ -> iolist_to_binary(json:encode(RB)) end,
            log(#{method => M, path => Path, peer => maps:get(peer, Req, null),
                  request => #{headers => decoded(maps:get(headers, Req, #{})),
                               body => decode_body(iolist_to_binary(maps:get(body, Req, <<>>)))},
                  status => S, response => #{headers => decoded(RH), body => decode_body(Out)}})
    end.

%% the console off again (/console answers 404), its log gone
stop() ->
    case persistent_term:get(?MODULE, undefined) of
        #{holder := H} ->
            Ref = monitor(process, H),
            H ! stop,
            receive {'DOWN', Ref, _, _, _} -> ok end,
            _ = persistent_term:erase(?MODULE),
            ok;
        _ -> ok
    end.

%% -- the HTTP side -----------------------------------------------------------------------

%% Req: cse_x402_httpd's -> {Code, Headers, Body}
handle(#{path := Path} = Req) ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> {404, #{}, #{error => <<"not found">>}};
        Cfg ->
            case binary:split(Path, <<"/">>, [global, trim_all]) of
                [<<"console">>] -> page();
                [<<"console">>, <<"api">> | Rest] ->
                    case authorized(Req, Cfg) of
                        true ->
                            try api(maps:get(method, Req), Rest, body(Req), Cfg)
                            catch throw:{bad, Why} -> {400, #{}, #{error => Why}}
                            end;
                        false -> {401, #{}, #{error => <<"the console's token is needed (x-console-token)">>}}
                    end;
                _ -> {404, #{}, #{error => <<"not found">>}}
            end
    end.

page() ->
    File = filename:join([code:priv_dir(cse), "console", "index.html"]),
    case file:read_file(File) of
        {ok, Html} -> {200, #{<<"cache-control">> => <<"no-store">>}, {raw, <<"text/html; charset=utf-8">>, Html}};
        {error, _} -> {500, #{}, #{error => <<"the console's page is missing (priv/console/index.html)">>}}
    end.

authorized(#{headers := H}, #{token := T}) ->
    case maps:get(<<"x-console-token">>, H, <<>>) of
        G when byte_size(G) =:= byte_size(T) -> crypto:hash_equals(G, T);
        _ -> false
    end.

body(#{body := <<>>}) -> #{};
body(#{body := B}) ->
    case catch json:decode(B) of
        #{} = M -> M;
        _ -> throw({bad, <<"a JSON object is needed">>})
    end.

%% -- the API -----------------------------------------------------------------------------

api(<<"GET">>, [<<"state">>], _, _Cfg) ->
    {200, #{}, jsonable(state())};

api(<<"POST">>, [<<"products">>], B, _Cfg) ->
    Spec = #{product => str(B, <<"sku">>), name => maps:get(<<"name">>, B, str(B, <<"sku">>)),
             stock => int(B, <<"stock">>), price => int(B, <<"price">>),
             sellers => maps:get(<<"sellers">>, B, 2),
             protocols => [binary_to_existing_atom(P) || P <- maps:get(<<"protocols">>, B, [<<"x402">>])]},
    answer(catch cse_sales:add_product(Spec));
api(<<"POST">>, [<<"products">>, Sku, <<"restock">>], B, _Cfg) ->
    answer(catch cse_sales:restock(Sku, int(B, <<"qty">>)));

api(<<"POST">>, [<<"buy">>], B, Cfg) ->
    Buyer = str(B, <<"buyer">>),
    Sku = str(B, <<"sku">>),
    Qty = int(B, <<"qty">>),
    case maps:get(<<"scheme">>, B, <<"exact">>) of
        <<"exact">> -> client(exact_wallet(Buyer, mode(B), Cfg), <<"/orders">>, #{<<"sku">> => Sku, <<"qty">> => Qty});
        <<"batch">> -> client(batch_wallet(Buyer, B, Cfg), <<"/orders">>, #{<<"sku">> => Sku, <<"qty">> => Qty});
        <<"upto">> -> upto(Buyer, Sku, Qty);
        %% A2A: the order in a message, its x402 payment in the task (cse_a2a_client), the
        %% buyer's exact wallet paying
        <<"a2a">> ->
            W = exact_wallet(Buyer, mode(B), Cfg),
            Seq = seq(),
            R = cse_a2a_client:buy(W, <<?HOST/binary, "/a2a">>, #{<<"sku">> => Sku, <<"qty">> => Qty},
                                   #{http => fun(Url, Hs, Bd) -> shop(<<"POST">>, Url, Hs, Bd) end}),
            {200, #{}, jsonable(#{wallet => W, outcome => R, log_from => Seq})};
        %% eagent's own agent-side clients, over HTTP to this node
        P when P =:= <<"acp">>; P =:= <<"ucp">>; P =:= <<"mpp">> -> commerce(P, Buyer, Sku, Qty, B, Cfg);
        _ -> throw({bad, <<"scheme: exact, batch, upto, a2a, acp, ucp or mpp">>})
    end;

api(<<"POST">>, [<<"drops">>], B, _Cfg) ->
    Now = erlang:system_time(second),
    Spec0 = #{drop => str(B, <<"drop">>), product => str(B, <<"sku">>),
              opens_at => Now + maps:get(<<"opens_in_s">>, B, 0),
              window_s => int(B, <<"window_s">>), claim_s => int(B, <<"claim_s">>),
              per_winner => maps:get(<<"per_winner">>, B, 1),
              refund_losers => maps:get(<<"refund_losers">>, B, false) =:= true},
    Spec = case maps:get(<<"entry_fee">>, B, 0) of
        F when is_integer(F), F > 0 -> Spec0#{entry_fee => F};
        _ -> Spec0
    end,
    answer(catch cse_drop:open(Spec));
api(<<"POST">>, [<<"drops">>, Id, <<"enter">>], B, Cfg) ->
    Buyer = str(B, <<"buyer">>),
    case catch cse_drop:info(Id) of
        {ok, _} ->
            %% with an entry fee the entry is a payment (the buyer's exact wallet answers the
            %% 402); without one, the buyer's address
            case catch cse_drop:entry_fee(Id) of
                {ok, {_, _}} -> client(exact_wallet(Buyer, mode(B), Cfg), <<"/drops/", Id/binary, "/entries">>, #{});
                _ -> {200, #{}, jsonable(exchange(<<"POST">>, <<"/drops/", Id/binary, "/entries">>, #{},
                                                  json(#{<<"buyer">> => address(Buyer)})))}
            end;
        _ -> {404, #{}, #{error => <<"unknown drop">>}}
    end;

api(<<"POST">>, [<<"claims">>], _, _Cfg) ->
    answer(catch cse_channels:claim_now());
api(<<"POST">>, [<<"channels">>, Cid, <<"withdraw">>], _, Cfg) ->
    case maps:get(withdraw, Cfg, undefined) of
        {M, F} ->
            %% on the channel's owner node (its stand-in facilitator keeps that channel's escrow)
            Owner = hd([N || N <- lists:usort([node() | application:get_env(cse, sales_nodes, [])]),
                             at_args(N, cse_channels, channel, [Cid]) =/= none] ++ [node()]),
            answer({ok, #{node => Owner, done => at_args(Owner, M, F, [Cid])}});
        _ -> {409, #{}, #{error => <<"no stand-in to ask for a withdrawal on this node">>}}
    end;

%% the operator's API, as an operator calls it: {method, path (/admin/... or /metrics), body}
api(<<"POST">>, [<<"admin">>], B, _Cfg) ->
    Path = str(B, <<"path">>),
    M = maps:get(<<"method">>, B, <<"GET">>),
    case (binary:longest_common_prefix([Path, <<"/admin/">>]) =:= 7 orelse Path =:= <<"/metrics">>)
         andalso (M =:= <<"GET">> orelse M =:= <<"POST">>) of
        false -> throw({bad, <<"only GET or POST, on /admin/... or /metrics">>});
        true ->
            Tok = case application:get_env(cse, admin_token) of
                {ok, T} when is_binary(T) -> T;
                _ -> <<>>
            end,
            Body = case maps:get(<<"body">>, B, undefined) of
                undefined -> <<>>;
                Bd -> json(Bd)
            end,
            {200, #{}, jsonable(exchange(M, Path, #{<<"authorization">> => <<"Bearer ", Tok/binary>>}, Body))}
    end;

%% a refund owed on purpose: an order held, its holds given back at the sellers (as at their
%% expiry: cse_sales:expire_holds/1), then paid (exact: a receipt
%% from the buyer's address; channel: on one of the seller's channels, refunded from its escrow)
api(<<"POST">>, [<<"simulate">>, <<"undelivered">>], B, _Cfg) ->
    Buyer = str(B, <<"buyer">>),
    Sku = str(B, <<"sku">>),
    Qty = int(B, <<"qty">>),
    {ok, #{price := Price} = Prod} = case cse_sales:product(Sku) of
        {ok, _} = Ok -> Ok;
        _ -> throw({bad, <<"unknown product">>})
    end,
    Amount = integer_to_binary(Price * Qty),
    Receipt = case maps:get(<<"via">>, B, <<"exact">>) of
        <<"exact">> ->
            #{<<"success">> => true, <<"transaction">> => <<"0xsimulated">>, <<"network">> => cse_x402:cfg(network),
              <<"payer">> => address(Buyer), <<"amount">> => amount(Prod, Price * Qty), <<"asset">> => cse_x402:cfg(asset)};
        <<"channel">> ->
            Cid = str(B, <<"channel">>),
            {ok, Ch} = case cse_channels:channel(Cid) of
                {ok, _} = C -> C;
                none -> throw({bad, <<"no such channel on this seller">>})
            end,
            #{<<"success">> => true, <<"transaction">> => <<>>, <<"network">> => cse_x402:cfg(network),
              <<"payer">> => maps:get(payer, Ch), <<"amount">> => <<>>, <<"asset">> => cse_x402:cfg(asset),
              <<"extra">> => #{<<"chargedAmount">> => amount(Prod, Price * Qty),
                               <<"channelState">> => cse_channels:channel_state(Ch)}};
        _ -> throw({bad, <<"via: exact or channel">>})
    end,
    Id = <<"console-undelivered-", (binary:encode_hex(crypto:strong_rand_bytes(4), lowercase))/binary>>,
    Order = #{order => Id, product => Sku, qty => Qty, buyer => address(Buyer)},
    {ok, _} = case cse_sales:reserve(Order) of
        {ok, _} = Held -> Held;
        Other -> throw({bad, iolist_to_binary(io_lib:format("not held: ~0p", [Other]))})
    end,
    ok = cse_sales:expire_holds(Id),
    {200, #{}, jsonable(#{order => Id, price => Amount, confirmed => cse_sales:confirm(Id, Receipt),
                          refund => [R || #{order := O} = R <- cse_sales:refunds(), O =:= Id]})};

api(<<"POST">>, [<<"log">>, <<"clear">>], _, _Cfg) ->
    true = ets:select_delete(?LOG, [{{'$1', '_'}, [{is_integer, '$1'}], [true]}]) >= 0,
    {200, #{}, #{ok => true}};

api(_, _, _, _) ->
    {404, #{}, #{error => <<"no such console call">>}}.

answer(ok) -> {200, #{}, #{ok => true}};
answer({ok, R}) -> {200, #{}, jsonable(#{ok => true, result => R})};
answer({error, Why}) -> {409, #{}, jsonable(#{error => Why})};
answer({'EXIT', Why}) -> {500, #{}, jsonable(#{error => Why})};
answer(Other) -> {200, #{}, jsonable(#{result => Other})}.

%% a price in the asset's units (the receipt's amount), as cse_x402 asks for it
amount(Prod, X) ->
    #{<<"amount">> := A} = cse_x402:requirements(Prod#{price := X}, 1),
    A.

%% -- buying, as a buyer of this node ----------------------------------------------------

%% a buyer's address, from its name (the same name, the same payer)
address(Buyer) ->
    <<A:20/binary, _/binary>> = crypto:hash(sha256, Buyer),
    <<"0x", (binary:encode_hex(A, lowercase))/binary>>.

mode(B) ->
    case maps:get(<<"mode">>, B, <<"good">>) of
        M when M =:= <<"good">>; M =:= <<"bad">>; M =:= <<"tamper">>; M =:= <<"lost">>; M =:= <<"lost_once">>;
               M =:= <<"down">> -> binary_to_atom(M);
        _ -> throw({bad, <<"mode: good, bad, tamper, lost, lost_once or down">>})
    end.

exact_wallet(Buyer, Mode, #{exact_signer := {M, Opts}}) ->
    W = <<Buyer/binary, " (exact)">>,
    ok = cse_wallet:open(W, #{signer => {M, Opts#{address => address(Buyer), mode => Mode}},
                              max_per_payment => ?BIG, max_per_period => ?BIG}),
    W;
exact_wallet(_, _, _) -> throw({bad, <<"no signer for exact payments on this node">>}).

batch_wallet(Buyer, B, #{typed_signer := Opts}) ->
    W = <<Buyer/binary, " (channel)">>,
    Deposit = maps:get(<<"deposit">>, B, 100_000_000),
    ok = cse_wallet:open(W, #{signer => {cse_signer_typed, Opts#{address => address(Buyer)}},
                              max_per_payment => ?BIG, max_per_period => ?BIG,
                              channels => #{deposit => Deposit, max_deposit => ?BIG}}),
    W;
batch_wallet(_, _, _) -> throw({bad, <<"no typed-data signer for channels on this node">>}).

%% the buyer's wallet pays the 402 (cse_x402_client), every exchange through this node's
%% own front and logged
client(Wallet, Path, Body) ->
    Seq = seq(),
    R = cse_x402_client:request(Wallet, <<"POST">>, <<?HOST/binary, Path/binary>>, Body, #{http => fun shop/4}),
    {200, #{}, jsonable(#{wallet => Wallet, outcome => outcome(R), log_from => Seq})}.

outcome({ok, #{status := S, body := B, paid := P, receipt := Rc}}) ->
    #{status => S, paid => P, receipt => Rc, body => B};
outcome({busy, Ms}) -> #{busy_ms => Ms};
outcome({error, Why}) -> #{error => Why}.

%% ACP, UCP, MPP: bought by eagent's commerce clients (commerce_acp, commerce_ucp,
%% commerce_mpp) from this node over HTTP, each buyer with its own test signer; MPP's evm
%% method pays from eagent's ledger, funded for the buyer first
commerce(_P, _Buyer, _Sku, _Qty, _B, Cfg) when not is_map_key(commerce, Cfg) ->
    {409, #{}, #{error => <<"eagent's commerce is not on this node (tools/test-console: COMMERCE_EBIN)">>}};
commerce(P, Buyer, Sku, Qty, B, #{commerce := #{signer := SignerMod}, self_url := Url}) ->
    Signer = signer(Buyer, SignerMod),
    Base = binary_to_list(Url),
    R = case P of
        <<"mpp">> ->
            Method = maps:get(<<"method">>, B, <<"evm">>),
            Account = SignerMod:account(Signer),
            _ = Method =:= <<"evm">> andalso
                apply(commerce_ledger, fund, [cse_x402:cfg(network), cse_x402:cfg(asset), Account, 1_000_000_000_000]),
            apply(commerce_mpp, pay, [post, Base ++ "/mpp/orders", {json, #{<<"sku">> => Sku, <<"qty">> => Qty}},
                                      #{signer => Signer, account => Account, max_amount => ?BIG, methods => [Method]}]);
        _ ->
            Mod = binary_to_atom(<<"commerce_", P/binary>>),
            apply(Mod, buy, [Base, [{Sku, Qty}], #{signer => Signer, max_amount => ?BIG, merchant_id => <<"merchant_1">>}])
    end,
    {200, #{}, jsonable(#{protocol => P, outcome => R})}.

%% a buyer's eagent test signer, the same for the same name
signer(Buyer, Mod) ->
    case ets:lookup(?LOG, {signer, Buyer}) of
        [{_, S}] -> S;
        [] -> S = Mod:new(), true = ets:insert(?LOG, {{signer, Buyer}, S}), S
    end.

%% upto: a Permit2 ceiling for Qty, signed for the stand-in facilitator
upto(Buyer, Sku, Qty) ->
    case cse_sales:product(Sku) of
        {ok, Prod} ->
            Req = cse_x402:upto_requirements(Prod, Qty),
            Pay = #{<<"x402Version">> => 2, <<"accepted">> => Req,
                    <<"payload">> => #{<<"signature">> => <<"good">>,
                                       <<"permit2Authorization">> =>
                                           #{<<"permitted">> => #{<<"token">> => maps:get(<<"asset">>, Req),
                                                                  <<"amount">> => maps:get(<<"amount">>, Req)},
                                             <<"from">> => address(Buyer),
                                             <<"spender">> => <<"0x4020A4f3b7b90ccA423B9fabCc0CE57C6C240002">>,
                                             <<"nonce">> => <<"0x", (binary:encode_hex(crypto:strong_rand_bytes(16), lowercase))/binary>>,
                                             <<"deadline">> => <<"9999999999">>,
                                             <<"witness">> => #{<<"to">> => maps:get(<<"payTo">>, Req),
                                                                <<"facilitator">> => maps:get(<<"facilitatorAddress">>, maps:get(<<"extra">>, Req)),
                                                                <<"validAfter">> => <<"0">>}}}},
            {200, #{}, jsonable(exchange(<<"POST">>, <<"/orders">>, #{<<"payment-signature">> => cse_x402:encode(Pay)},
                                         json(#{<<"sku">> => Sku, <<"qty">> => Qty})))};
        _ -> {404, #{}, #{error => <<"unknown product">>}}
    end.

exchange(M, Path, Hs, Body) ->
    {ok, S, RH, RB} = shop(M, <<?HOST/binary, Path/binary>>, Hs#{<<"content-type">> => <<"application/json">>}, Body),
    #{status => S, headers => RH, body => decode_body(RB)}.

%% cse_x402_client's http: this node's own front (cse_x402_httpd:serve/1), logged
shop(M, <<"http://cse.console", Path0/binary>>, Hs, Body) ->
    {Path, Qs} = case binary:split(Path0, <<"?">>) of [P, Q] -> {P, Q}; [P] -> {P, <<>>} end,
    %% served (and so logged, observe/2) by the node's own front
    {S, RH, RB} = cse_x402_httpd:serve(#{method => M, path => Path, qs => Qs, headers => Hs,
                                         body => iolist_to_binary(Body), peer => <<"console">>}),
    Out = case RB of {raw, _, Bin} -> Bin; _ -> iolist_to_binary(json:encode(RB)) end,
    {ok, S, RH, Out}.

%% the x402 headers' base64 JSON, readable
decoded(Hs) ->
    maps:map(fun(K, V) when K =:= <<"payment-signature">>; K =:= <<"payment-required">>; K =:= <<"payment-response">> ->
                     case catch cse_x402:decode(V) of
                         #{} = M -> M;
                         _ -> V
                     end;
                (_, V) -> V
             end, Hs).

decode_body(<<>>) -> null;
decode_body(B) ->
    case catch json:decode(B) of
        {'EXIT', _} -> B;
        D -> D
    end.

json(M) -> iolist_to_binary(json:encode(M)).

%% -- the state ----------------------------------------------------------------------------

state() ->
    Stats = catch cse_sales:stats(),
    Nodes = [{N, at(N, cse_sales, stats), case at(N, cse_channels, channels) of L when is_list(L) -> L; _ -> [] end}
             || N <- lists:usort([node() | application:get_env(cse, sales_nodes, [])])],
    Products = case Stats of
        #{products := Ps} -> [P#{protocols => protocols(maps:get(product, P))} || P <- Ps];
        _ -> []
    end,
    {Feed, _} = case catch cse_sales:sales_feed(0, 1000) of
        {Es, N} when is_list(Es) -> {lists:sublist(lists:reverse(Es), 30), N};
        _ -> {[], 0}
    end,
    #{products => Products,
      stats => case Stats of #{} -> maps:remove(products, Stats); _ -> #{} end,
      drops => case catch cse_drop:drops() of L when is_list(L) -> L; _ -> [] end,
      %% every node selling with this one (sales_nodes): its slices, its channels
      nodes => [#{node => N, here => N =:= node(), reachable => is_map(St),
                  products => case St of #{products := NodePs} -> NodePs; _ -> [] end}
                || {N, St, _} <- Nodes],
      seller_channels => [(maps:with([id, payer, charged, claimed, balance, total_claimed, withdraw_requested_at], C))#{node => N}
                          || {N, _, Cs} <- Nodes, C <- Cs],
      buyer_channels => [#{buyer => B, payee => To, id => Id, charged => Ch, balance => Bal}
                         || {{B, _Net, To, _Auth, _Asset}, #{id := Id, charged := Ch, balance := Bal}}
                                <- (case catch cse_buyer_channels:channels() of L when is_list(L) -> L; _ -> [] end)],
      refunds => [maps:with([order, product, status, qty, unfulfilled, total, buyer, why], R)
                  || R <- (case catch cse_sales:refunds() of L when is_list(L) -> L; _ -> [] end)],
      feed => Feed,
      %% whether eagent's commerce is here (ACP, UCP, MPP)
      commerce => is_map_key(commerce, persistent_term:get(?MODULE, #{})),
      log => log_tail(60)}.

%% M:F() on node N (this one, or a peer, a few seconds at most)
at(N, M, F) when N =:= node() -> catch M:F();
at(N, M, F) -> catch erpc:call(N, M, F, [], 3000).

at_args(N, M, F, A) when N =:= node() -> catch apply(M, F, A);
at_args(N, M, F, A) -> catch erpc:call(N, M, F, A, 3000).

protocols(P) ->
    case catch cse_sales:product(P) of
        {ok, #{protocols := Ps}} -> Ps;
        _ -> []
    end.

%% -- the exchange log (the last 200) -------------------------------------------------------

seq() ->
    case ets:select(?LOG, [{{'$1', '_'}, [{is_integer, '$1'}], ['$1']}]) of
        [] -> 1;
        Ns -> lists:max(Ns) + 1
    end.

log(E) ->
    N = seq(),
    true = ets:insert(?LOG, {N, E#{seq => N, at => list_to_binary(calendar:system_time_to_rfc3339(
                                                            erlang:system_time(millisecond), [{unit, millisecond}]))}}),
    _ = N > 200 andalso ets:delete(?LOG, N - 200),
    ok.

%% the newest K exchanges (the table also keeps the buyers' eagent signers, under {signer, _})
log_tail(K) ->
    [E || {_, E} <- lists:sublist(lists:reverse(lists:sort([{N, E} || {N, E} <- ets:tab2list(?LOG), is_integer(N)])), K)].

%% -- JSON ---------------------------------------------------------------------------------

%% any term, as JSON can carry it: tuples and other terms shown as Erlang writes them
jsonable(M) when is_map(M) -> maps:from_list([{key(K), jsonable(V)} || {K, V} <- maps:to_list(M)]);
jsonable(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) andalso L =/= [] of
        true -> unicode:characters_to_binary(L);
        false -> [jsonable(X) || X <- L]
    end;
jsonable(B) when is_binary(B) ->
    case unicode:characters_to_binary(B) of
        B -> B;
        _ -> <<"0x", (binary:encode_hex(B, lowercase))/binary>>
    end;
jsonable(X) when is_atom(X); is_number(X) -> X;
jsonable(X) -> iolist_to_binary(io_lib:format("~0tp", [X])).

key(K) when is_binary(K); is_atom(K) -> K;
key(K) -> iolist_to_binary(io_lib:format("~0tp", [K])).

str(B, K) ->
    case maps:get(K, B, undefined) of
        V when is_binary(V), V =/= <<>> -> V;
        _ -> throw({bad, <<K/binary, " is needed">>})
    end.

int(B, K) ->
    case maps:get(K, B, undefined) of
        V when is_integer(V), V >= 0 -> V;
        _ -> throw({bad, <<K/binary, " is needed (a whole number)">>})
    end.
