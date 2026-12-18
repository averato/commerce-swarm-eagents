%% cse_drop.erl
%% A fair product drop: a lottery, not first come first served, for a product too
%% scarce for its demand. Arriving first gives nothing, which takes a bot's edge away.
%%
%%   open(#{drop, product, opens_at (s, default now), window_s, claim_s, per_winner (1)})
%%     before opens_at       the product is not sold
%%     the window            buyers enter (enter/2), one entry each
%%     its end               the draw: as many winners, at random, as the stock allows
%%                           (per_winner each)
%%     the claim window      only the winners buy (each once, per_winner at most); a winner
%%                           is the buyer the payment proves (x402: its payer)
%%     after it              what the winners left goes on sale to everyone
%%
%% The sales desk asks gate/3 for every order of a product in a drop (cse_sales:buy/2,
%% buy_lines/2, reserve/1), so every protocol keeps to it, and tells claimed/3 of a sale.
-module(cse_drop).
-behaviour(gen_server).

-export([start_link/0, open/1, enter/2, status/2, info/1, gate/3, claimed/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DROPS, cse_drops).          %% {Product, Drop}: the product's drop
-define(ENTRIES, cse_drop_entries). %% {{DropId, Buyer}, entered | won | lost | {claimed, Qty}}

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

open(#{drop := Id, product := P, window_s := W, claim_s := C} = Spec) when is_binary(Id), is_binary(P) ->
    gen_server:call(?MODULE, {open, Spec#{opens_at => maps:get(opens_at, Spec, now_s()), window_s => W,
                                         claim_s => C, per_winner => maps:get(per_winner, Spec, 1)}}).

%% an entry, while the window is open: {ok, entered} | {error, Why}
enter(Id, Buyer) when is_binary(Buyer) ->
    case drop(Id) of
        {ok, D} ->
            case phase(D) of
                window -> _ = ets:insert_new(?ENTRIES, {{Id, lower(Buyer)}, entered}), {ok, entered};
                Ph -> {error, {not_entering, Ph}}
            end;
        E -> E
    end.

%% a buyer's place: not_entered | entered | won | lost | {claimed, Qty}
status(Id, Buyer) ->
    case ets:lookup(?ENTRIES, {Id, lower(Buyer)}) of
        [{_, St}] -> St;
        [] -> not_entered
    end.

info(Id) ->
    case drop(Id) of
        {ok, D} ->
            Count = fun(St) -> length(ets:match(?ENTRIES, {{Id, '_'}, St})) end,
            {ok, (maps:with([drop, product, opens_at, window_s, claim_s, per_winner, winners], D))#{
                   phase => phase(D), entries => length(ets:match(?ENTRIES, {{Id, '_'}, '_'})),
                   won => Count(won), claimed => length(ets:match(?ENTRIES, {{Id, '_'}, {claimed, '_'}}))}};
        E -> E
    end.

%% may Buyer buy Qty of product P now? true | {false, Why}
gate(P, Buyer, Qty) ->
    case catch ets:lookup(?DROPS, P) of
        [{_, #{drop := Id, per_winner := Per} = D}] ->
            case phase(D) of
                before -> {false, drop_not_open};
                window -> {false, drop_window_open};
                draw -> {false, drop_window_open};
                claim ->
                    case status(Id, Buyer) of
                        won when Qty =< Per -> true;
                        won -> {false, over_per_winner};
                        {claimed, _} -> {false, already_claimed};
                        _ -> {false, not_selected}
                    end;
                over -> true
            end;
        _ -> true                                    %% no drop (or no cse_drop on this node)
    end.

%% a sale made in a drop's claim window: the winner's claim used
claimed(P, Buyer, Qty) ->
    case catch ets:lookup(?DROPS, P) of
        [{_, #{drop := Id} = D}] ->
            _ = phase(D) =:= claim andalso
                ets:update_element(?ENTRIES, {Id, lower(Buyer)}, {2, {claimed, Qty}}),
            ok;
        _ -> ok
    end.

drop(Id) ->
    case [D || {_, #{drop := X} = D} <- ets:tab2list(?DROPS), X =:= Id] of
        [D] -> {ok, D};
        [] -> {error, unknown_drop}
    end.

phase(#{opens_at := O, window_s := W, claim_s := C} = D) ->
    Now = now_s(),
    if
        Now < O -> before;
        Now < O + W -> window;
        not is_map_key(winners, D) -> draw;          %% closed, not drawn yet
        Now < O + W + C -> claim;
        true -> over
    end.

%% -- gen_server: the tables, and each drop's draw at its window's end ----------------------

init([]) ->
    _ = ets:new(?DROPS, [named_table, public, set, {read_concurrency, true}]),
    _ = ets:new(?ENTRIES, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
    {ok, #{}}.

handle_call({open, #{product := P, opens_at := O, window_s := W} = D}, _From, S) ->
    case ets:member(?DROPS, P) of
        true -> {reply, {error, product_in_a_drop}, S};
        false ->
            true = ets:insert(?DROPS, {P, D}),
            erlang:send_after(max(0, (O + W - now_s()) * 1000), self(), {draw, P}),
            {reply, ok, S}
    end.

handle_cast(_, S) -> {noreply, S}.

%% the draw: the entries shuffled (strong random), the first winners as the stock allows
handle_info({draw, P}, S) ->
    case ets:lookup(?DROPS, P) of
        [{_, #{drop := Id, per_winner := Per} = D}] when not is_map_key(winners, D) ->
            Entries = [B || [B] <- ets:match(?ENTRIES, {{Id, '$1'}, entered})],
            Stock = case catch cse_sales:quote(P, 1) of
                {ok, _} -> stock(P);
                _ -> 0
            end,
            Shuffled = [B || {_, B} <- lists:sort([{crypto:strong_rand_bytes(16), B} || B <- Entries])],
            {Won, Lost} = lists:split(min(length(Shuffled), Stock div max(1, Per)), Shuffled),
            [ets:insert(?ENTRIES, {{Id, B}, won}) || B <- Won],
            [ets:insert(?ENTRIES, {{Id, B}, lost}) || B <- Lost],
            true = ets:insert(?DROPS, {P, D#{winners => length(Won)}}),
            ese_events:emit(drop_drawn, info, [], #{drop => Id, entries => length(Entries), winners => length(Won)}),
            {noreply, S};
        _ -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

%% the product's free stock, all its sellers
stock(P) ->
    hd([St || #{product := X, stock := St} <- maps:get(products, cse_sales:stats()), X =:= P] ++ [0]).

now_s() -> erlang:system_time(second).

lower(B) -> string:lowercase(B).
