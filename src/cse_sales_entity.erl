%% cse_sales_entity.erl
%% A seller: an entity holding one allotment of one product's stock, which
%% eSE owns like any other (ese_entity). A product's stock is split over
%% several sellers (cse_sales:add_product/1) so that at a peak no single
%% process is in the way of every order: the desk spreads the orders over
%% them, and each one decides about its own allotment alone.
%%
%% Its state: stock (free to sell), holds (stock held for an order being
%% paid, each with its quantity, price, buyer and expiry), sold and revenue.
%% stock + held + sold + withdrawn is always what it started with plus what was
%% restocked (withdrawn: goods the warehouse lost, damaged or pulled);
%% a state where it is not, or anything is negative, is not valid, and puts
%% the seller in safe hold: it sells nothing more until a person looks.
%%
%% Its actuations (cse_sales_rules checks each): reserve, confirm, release,
%% restock, withdraw, set_price. All of them commute (unversioned_actions/0): many
%% buyers reserve at once without naming a state version, and each is decided
%% on the stock as it is then. A hold that is not paid in time
%% (hold_ttl_s, the policy's) goes back to stock at the next clock step.
%%
%% As an ese_agent it gives its eagent owner a profile (stock, held, sold,
%% revenue, with a minimum stock its monitor watches), its readings, and two
%% commands through the device API: restock (this seller) and set_price (the
%% whole product, cse_sales:set_price/2). Each waits for its owner's approval
%% in eagent, then the Safety Validator decides.
-module(cse_sales_entity).
-behaviour(ese_entity).
-behaviour(ese_agent).

-export([init/1, telemetry/2, fault/2, limits/1, severity/1, valid/1, actions/0, unversioned_actions/0,
         validator_state/3, validator_route/0,
         validator_state/1, start_action/5, hold/1, advance/3, step_actions/2, report/2, summary/1,
         physics_state/1, limit_defaults/0, aggregate0/0, aggregate_merge/2, cluster_goal/2, procedures/0,
         plural/0]).
-export([profile/1, readings/2, api_command/3]).

-define(S, 1_000_000_000).

%% Spec: #{id, product, stock, price, and optionally min_price (default 1), max_price,
%% stock_min (an alert below it), currency, decimals, protocols}
init(#{product := P, stock := S, price := Price} = Spec) ->
    {ok, #{product => P, stock => S, held => 0, sold => 0, revenue => 0, restocked => 0, initial => S,
           price => Price, min_price => maps:get(min_price, Spec, 1), max_price => maps:get(max_price, Spec, undefined),
           stock_min => maps:get(stock_min, Spec, maps:get(stock_min, ese_limits:get())),
           currency => maps:get(currency, Spec, <<"USDC">>), decimals => maps:get(decimals, Spec, 6),
           protocols => maps:get(protocols, Spec, [direct]), holds => #{}}}.

%% a seller has no sensors: its state changes only by its actuations and its steps
telemetry(_Sample, D) -> D.

%% tests and drills: stock that went missing (the books no longer add up)
fault(lost_stock, #{stock := S} = D) -> D#{stock := S - 1};
fault(_, D) -> D.

limits(#{stock := S, held := H, stock_min := Min}) ->
    [K || {K, true} <- [{sold_out, S =< 0 andalso H =:= 0}, {stock_low, S > 0 andalso S < Min}]].

severity(_) -> warning.

%% checked after every command, so in constant time; the holds' own sum at each step (advance/3)
valid(#{stock := S, held := H, sold := Sold, initial := I, restocked := R} = D) ->
    W = maps:get(withdrawn, D, 0),                  %% none in a seller from before withdraw
    S >= 0 andalso H >= 0 andalso Sold >= 0 andalso W >= 0 andalso S + H + Sold + W =:= I + R.

actions() -> [reserve, confirm, release, restock, withdraw, set_price].

unversioned_actions() -> actions().

%% sellers decide nothing together: each one's actuations by its own validator shard
validator_route() -> entity.

validator_state(#{holds := Hs} = D) ->
    (maps:with([stock, price, min_price, max_price], D))#{holds_n => map_size(Hs)}.

%% what each action is decided on: never the holds themselves, which a peak makes large
validator_state(reserve, #{order := O}, #{holds := Hs} = D) ->
    (maps:with([stock, price], D))#{holds_n => map_size(Hs), order_held => is_map_key(O, Hs)};
validator_state(T, #{order := O}, #{holds := Hs}) when T =:= confirm; T =:= release ->
    #{order_held => is_map_key(O, Hs)};
validator_state(_, _, D) ->
    validator_state(D).

%% a partial reserve holds what the validator decided on: up to its qty
start_action(#{figures := #{qty := Q}}, reserve, #{order := O, price := P, buyer := B}, #{sim_ns := Now}, D) ->
    #{stock := S, held := H, holds := Hs} = D,
    Ttl = maps:get(hold_ttl_s, ese_safety:policy()) * ?S,
    D#{stock := S - Q, held := H + Q, holds := Hs#{O => {Q, P, B, Now + Ttl}}};
start_action(_V, confirm, #{order := O}, _Ctx, #{holds := Hs, held := H, sold := Sold, revenue := Rev} = D) ->
    {Q, P, _B, _Exp} = maps:get(O, Hs),
    D#{holds := maps:remove(O, Hs), held := H - Q, sold := Sold + Q, revenue := Rev + Q * P};
start_action(_V, release, #{order := O}, _Ctx, D) ->
    unhold([O], D);
start_action(_V, restock, #{qty := Q}, _Ctx, #{stock := S, restocked := R} = D) ->
    D#{stock := S + Q, restocked := R + Q};
start_action(_V, withdraw, #{qty := Q}, _Ctx, #{stock := S} = D) ->
    D#{stock := S - Q, withdrawn => maps:get(withdrawn, D, 0) + Q};
start_action(_V, set_price, #{price := P}, _Ctx, D) ->
    D#{price := P}.

%% safe hold: nothing new is sold; holds already paid for may still be confirmed
%% once it is resumed, or go back to stock when they expire
hold(D) -> D.

%% a step: holds past their expiry go back to stock; holds that do not add up to
%% what is held are not committed (safe hold)
advance(_Ctx, To, #{holds := Hs, held := H} = D) ->
    case lists:sum([Q || {Q, _, _, _} <- maps:values(Hs)]) of
        H -> {ok, unhold([O || O := {_, _, _, Exp} <- Hs, Exp =< To], D)};
        Sum -> {failed, {holds_do_not_add_up, Sum, H}}
    end.

unhold(Orders, D) ->
    lists:foldl(fun(O, #{holds := Hs, stock := S, held := H} = Acc) ->
                        case maps:take(O, Hs) of
                            {{Q, _, _, _}, Hs1} -> Acc#{holds := Hs1, stock := S + Q, held := H - Q};
                            error -> Acc
                        end
                end, D, Orders).

step_actions(_Ctx, _D) -> [].

%% after each step: the desk's hint of which sellers have stock, and the manager's figures
report(#{id := Id}, #{stock := S} = D) ->
    cse_sales:seller_report(Id, S),
    maps:with([stock, held, sold, revenue], D).

summary(#{holds := Hs} = D) ->
    (maps:with([product, stock, held, sold, revenue, price, currency, decimals], D))#{
        holds => map_size(Hs), withdrawn => maps:get(withdrawn, D, 0)}.

physics_state(D) -> maps:with([stock, held, sold, revenue, price], D).

limit_defaults() -> #{stock_min => 1}.

aggregate0() -> #{stock => 0, held => 0, sold => 0, revenue => 0}.

aggregate_merge(A, B) -> maps:from_list([{K, maps:get(K, A, 0) + maps:get(K, B, 0)} || K <- [stock, held, sold, revenue]]).

cluster_goal(Goal, _Latest) -> Goal.

procedures() -> [].

plural() -> "sellers".

%% -- ese_agent --------------------------------------------------------------------

profile(#{id := Id, product := P} = Spec) ->
    Min = maps:get(stock_min, Spec, maps:get(stock_min, ese_limits:get())),
    Protocols = lists:join(", ", [atom_to_binary(X) || X <- maps:get(protocols, Spec, [direct])]),
    #{owner_of => [<<"seller ">>, Id, <<" of product ">>, P],
      name => <<"Seller ", Id/binary>>,
      description => iolist_to_binary([<<"An allotment of product ">>, P, <<"'s stock, sold through: ">>, Protocols,
                                       <<".">>]),
      metrics => [metric(<<"stock">>, <<"items">>, <<"items free to sell">>, Min),
                  metric(<<"held">>, <<"items">>, <<"items held for orders being paid">>, undefined),
                  metric(<<"sold">>, <<"items">>, <<"items sold">>, undefined),
                  metric(<<"revenue">>, maps:get(currency, Spec, <<"USDC">>), <<"revenue">>, undefined)],
      manual => <<"\n\nThe device API: GET /status; POST /commands with {\"type\": \"restock\", \"qty\": n} "
                  "(goods arrived for this seller), {\"type\": \"withdraw\", \"qty\": n} (goods lost or damaged: "
                  "out of its free stock) or {\"type\": \"set_price\", \"price\": n} (the product's price "
                  "for every seller, in the currency's smallest unit, within its floor and ceiling). Propose a "
                  "restock when stock runs low; every command waits for your owner's approval.">>}.

metric(Name, Unit, Desc, Min) ->
    M = #{<<"name">> => Name, <<"unit">> => Unit, <<"description">> => Desc},
    case Min of undefined -> M; _ -> M#{<<"min">> => Min} end.

readings(_Ctx, #{stock := S, held := H, sold := Sold, revenue := R, decimals := Dec}) ->
    #{<<"stock">> => S, <<"held">> => H, <<"sold">> => Sold, <<"revenue">> => R / math:pow(10, Dec)}.

api_command(_Id, #{<<"type">> := <<"restock">>, <<"qty">> := Q}, _Status) when is_integer(Q), Q > 0 ->
    {command, restock, #{qty => Q}};
api_command(_Id, #{<<"type">> := <<"withdraw">>, <<"qty">> := Q}, _Status) when is_integer(Q), Q > 0 ->
    {command, withdraw, #{qty => Q}};
api_command(_Id, #{<<"type">> := <<"set_price">>, <<"price">> := P}, #{product := Product}) when is_integer(P), P > 0 ->
    case cse_sales:set_price(Product, P) of
        ok -> {reply, 200, #{product => Product, price => P}};
        {error, Why} -> {reply, 409, #{product => Product, error => Why}}
    end;
api_command(_, _, _) ->
    {error, <<"type must be safe_hold, resume, restock or withdraw with qty, or set_price with price">>}.
