%% cse_sales_rules.erl
%% What a seller's actuations are checked against (ese_rules for
%% cse_sales_entity): whatever the desk, a protocol adapter or an agent asks,
%% a seller never sells stock it does not have, never sells at another price
%% than its own, never holds more unpaid orders than the policy allows, and
%% never changes its price beyond its floor and ceiling or by too large a step.
%%
%%   reserve    #{order, qty, price, buyer}   stock held for an order being paid; with
%%                                            partial => true, up to qty (what is left, at least 1)
%%   confirm    #{order}                      a paid hold becomes a sale
%%   release    #{order}                      an unpaid hold goes back to stock
%%   restock    #{qty}                        goods arrive
%%   withdraw   #{qty}                        goods the warehouse lost, damaged or pulled: out of free stock
%%   set_price  #{price}                      a new price, in the currency's smallest unit
-module(cse_sales_rules).
-behaviour(ese_rules).

-export([default_policy/0, schema/2, checks/4, violations/0]).

default_policy() ->
    #{version => <<"sales-policy-1">>,
      max_qty_per_order => 10,
      max_holds => 1000,             %% unpaid holds per seller at once
      hold_ttl_s => 120,             %% an unpaid hold goes back to stock after this (simulation time)
      max_restock => 1_000_000,
      max_price_step => 0.5}.        %% a price changes by at most this fraction at once

schema(#{type := reserve, payload := #{order := O, qty := Q, price := P, buyer := B}} = Req, _)
  when is_binary(O), is_integer(Q), Q > 0, is_integer(P), P >= 0, is_binary(B) ->
    {ok, {O, Q, P, maps:get(partial, maps:get(payload, Req), false) =:= true}};
schema(#{type := T, payload := #{order := O}}, _) when (T =:= confirm orelse T =:= release), is_binary(O) ->
    {ok, O};
schema(#{type := T, payload := #{qty := Q}}, _) when (T =:= restock orelse T =:= withdraw), is_integer(Q), Q > 0 ->
    {ok, Q};
schema(#{type := set_price, payload := #{price := P}}, _) when is_integer(P), P > 0 ->
    {ok, P};
schema(_, _) ->
    {error, [malformed]}.

checks(#{type := reserve}, St, {_O, Q, P, Partial}, Pol) ->
    #{stock := S, price := Price, holds_n := N, order_held := Held} = St,
    {[R || {R, true} <- [{qty_too_large, Q > maps:get(max_qty_per_order, Pol)},
                         {order_held, Held},
                         {price_changed, P =/= Price},
                         {holds_full, N >= maps:get(max_holds, Pol)},
                         {out_of_stock, S =< 0 orelse (Q > S andalso not Partial)}]],
     #{qty => min(Q, max(S, 0)), stock => S, price => Price}};
checks(#{type := T}, #{order_held := Held}, _O, _Pol) when T =:= confirm; T =:= release ->
    {[unknown_hold || not Held], #{}};
checks(#{type := restock}, _St, Q, Pol) ->
    {[restock_too_large || Q > maps:get(max_restock, Pol)], #{qty => Q}};
%% only free stock: what is held is being paid for, what is sold is the buyer's
checks(#{type := withdraw}, #{stock := S}, Q, Pol) ->
    {[R || {R, true} <- [{over_free_stock, Q > S}, {withdraw_too_large, Q > maps:get(max_restock, Pol)}]],
     #{qty => Q, stock => S}};
checks(#{type := set_price}, #{price := Old, min_price := Min, max_price := Max}, P, Pol) ->
    Step = maps:get(max_price_step, Pol),
    {[R || {R, true} <- [{below_floor, P < Min},
                         {above_ceiling, Max =/= undefined andalso P > Max},
                         {price_step_too_large, Old > 0 andalso abs(P - Old) > Step * Old}]],
     #{from => Old, to => P}}.

%% a procedure that sells below the floor or above the ceiling is unsafe
violations() -> [below_floor, above_ceiling, malformed].
