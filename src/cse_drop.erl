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
%%
%% An entry fee (entry_fee, in the product's price units) makes entries cost something,
%% so a bot cannot enter a thousand addresses for nothing: an entry is then paid over x402
%% (cse_x402, POST /drops/<id>/entries), the facilitator settling it, and the payer it
%% proves is the entry (enter_paid/3; enter/2 is refused). refund_losers: true pays every
%% loser's fee back after the draw (cse_sales:owe_refund/2, the desk's refunder).
%%
%% With a durable store (eSE's app env store_dir) every change (a drop opened, an entry, a
%% draw, a claim) is kept on disk before it is answered (drops.dets, drop-entries.dets, as
%% the desk keeps its ledgers), loaded when cse_drop starts again: a restart in the middle
%% of a drop loses no entry, winner or claim, and a draw still due is held then.
-module(cse_drop).
-behaviour(gen_server).

-export([start_link/0, open/1, enter/2, status/2, info/1, drops/0, gate/3, claimed/3]).
-export([entry_fee/1, may_enter/2, enter_paid/3, fee_unknown/3, fee_pending/2, fee_clear/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DROPS, cse_drops).          %% {Product, Drop}: the product's drop
-define(ENTRIES, cse_drop_entries). %% {{DropId, Buyer}, entered | won | lost | {claimed, Qty}}

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

open(#{drop := Id, product := P, window_s := W, claim_s := C} = Spec) when is_binary(Id), is_binary(P) ->
    gen_server:call(?MODULE, {open, Spec#{opens_at => maps:get(opens_at, Spec, now_s()), window_s => W,
                                         claim_s => C, per_winner => maps:get(per_winner, Spec, 1),
                                         refund_losers => maps:get(refund_losers, Spec, false)}}).

%% -> {ok, undefined | {Fee, Product}} | {error, unknown_drop}
entry_fee(Id) ->
    case drop(Id) of
        {ok, #{entry_fee := F, product := P}} when is_integer(F), F > 0 -> {ok, {F, P}};
        {ok, _} -> {ok, undefined};
        E -> E
    end.

%% before a fee is charged: ok | {already, Status} | {error, Why}
may_enter(Id, Buyer) ->
    case drop(Id) of
        {ok, D} ->
            case {phase(D), status(Id, Buyer)} of
                {window, not_entered} -> ok;
                {window, St} -> {already, St};
                {Ph, _} -> {error, {not_entering, Ph}}
            end;
        E -> E
    end.

%% an entry whose fee is paid (Receipt: the settlement's, amount and asset with it):
%% {ok, entered} | {error, Why} (its fee then owed back: the caller tells the buyer)
enter_paid(Id, Buyer, Receipt) ->
    B = lower(Buyer),
    case drop(Id) of
        {ok, #{product := P} = D} ->
            ok = write(?ENTRIES, [{{fee, Id, B}, Receipt}]),
            case phase(D) of
                window ->
                    Key = {Id, B},
                    _ = ets:member(?ENTRIES, Key) orelse write(?ENTRIES, [{Key, entered}]),
                    ok = fee_clear(Id, B),
                    {ok, entered};
                Ph ->
                    _ = refund_fee(Id, P, B),
                    {error, {not_entering, Ph}}
            end;
        E -> E
    end.

%% a fee payment whose settlement did not answer, kept to be asked about when the buyer
%% sends it again (fee_pending/2)
fee_unknown(Id, Buyer, PaymentAndReq) ->
    write(?ENTRIES, [{{fee_unknown, Id, lower(Buyer)}, PaymentAndReq}]).

fee_clear(Id, Buyer) ->
    Key = {fee_unknown, Id, lower(Buyer)},
    case ets:member(?ENTRIES, Key) of
        true -> forget(?ENTRIES, [Key]);
        false -> ok
    end.

fee_pending(Id, Buyer) ->
    case ets:lookup(?ENTRIES, {fee_unknown, Id, lower(Buyer)}) of
        [{_, PR}] -> {ok, PR};
        [] -> none
    end.

%% an entry, while the window is open: {ok, entered} | {error, Why}
enter(Id, Buyer) when is_binary(Buyer) ->
    case drop(Id) of
        {ok, #{entry_fee := F}} when is_integer(F), F > 0 ->
            {error, entry_fee_required};
        {ok, D} ->
            case phase(D) of
                window ->
                    Key = {Id, lower(Buyer)},
                    _ = ets:member(?ENTRIES, Key) orelse write(?ENTRIES, [{Key, entered}]),
                    {ok, entered};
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

%% every drop's info/1
drops() ->
    lists:sort(fun(#{opens_at := A}, #{opens_at := B}) -> A >= B end,
               [I || {_, #{drop := Id}} <- ets:tab2list(?DROPS), {ok, I} <- [info(Id)]]).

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
            _ = phase(D) =:= claim andalso write(?ENTRIES, [{{Id, lower(Buyer)}, {claimed, Qty}}]),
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
    Store = application:get_env(ese, store_dir),
    persistent_term:put({?MODULE, durable}, Store =/= undefined),
    case Store of
        {ok, Dir} ->
            %% each table's file, loaded into it before anything is served
            [begin
                 File = filename:join(Dir, F),
                 ok = filelib:ensure_dir(File),
                 {ok, _} = dets:open_file(kept(T), [{file, File}, {type, set}, {repair, true}]),
                 true = ets:insert(T, dets:match_object(kept(T), '_'))
             end || {T, F} <- [{?DROPS, "drops.dets"}, {?ENTRIES, "drop-entries.dets"}]],
            %% the draws still due, held at their time (now, if it is past)
            [case is_map_key(winners, D) of
                 false -> erlang:send_after(max(0, (O + W - now_s()) * 1000), self(), {draw, P});
                 true -> self() ! {late, Id}
             end || {P, #{drop := Id, opens_at := O, window_s := W} = D} <- ets:tab2list(?DROPS)];
        undefined -> ok
    end,
    {ok, #{}}.

kept(?DROPS) -> cse_drops_kept;
kept(?ENTRIES) -> cse_drop_entries_kept.

forget(Tab, Keys) ->
    case persistent_term:get({?MODULE, durable}, false) of
        true -> [ok = dets:delete(kept(Tab), K) || K <- Keys], [ets:delete(Tab, K) || K <- Keys], ok;
        false -> [ets:delete(Tab, K) || K <- Keys], ok
    end.

%% a change: on disk first with a durable store (as it was when cse_drop started), then the
%% table; a drop's own changes (opened, drawn) synced at once, an entry's as the desk's orders
write(Tab, Objs) ->
    case persistent_term:get({?MODULE, durable}, false) of
        true ->
            ok = dets:insert(kept(Tab), Objs),
            _ = Tab =:= ?DROPS andalso dets:sync(kept(Tab)),
            true = ets:insert(Tab, Objs), ok;
        false -> true = ets:insert(Tab, Objs), ok
    end.

handle_call({open, #{product := P, opens_at := O, window_s := W} = D}, _From, S) ->
    case ets:member(?DROPS, P) of
        true -> {reply, {error, product_in_a_drop}, S};
        false ->
            ok = write(?DROPS, [{P, D}]),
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
            ok = write(?ENTRIES, [{{Id, B}, won} || B <- Won] ++ [{{Id, B}, lost} || B <- Lost]),
            _ = persistent_term:get({?MODULE, durable}, false) andalso dets:sync(kept(?ENTRIES)),
            ok = write(?DROPS, [{P, D#{winners => length(Won)}}]),
            _ = maps:get(refund_losers, D, false) andalso [refund_fee(Id, P, B) || B <- Lost],
            ese_events:emit(drop_drawn, info, [], #{drop => Id, entries => length(Entries), winners => length(Won)}),
            erlang:send_after(5_000, self(), {late, Id}),
            {noreply, S};
        _ -> {noreply, S}
    end;
%% an entry let in at the window's last instant, written after the draw: lost (gate/3 never
%% sold it anything, entered not being won)
handle_info({late, Id}, S) ->
    case [{{Id, B}, lost} || [B] <- ets:match(?ENTRIES, {{Id, '$1'}, entered})] of
        [] -> ok;
        Late ->
            ok = write(?ENTRIES, Late),
            %% each paid for an entry it never had: its fee back
            {ok, #{product := P}} = drop(Id),
            [refund_fee(Id, P, B) || {{_, B}, _} <- Late]
    end,
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

%% a fee paid back (if one was paid): through the desk's refunds, once per drop and buyer
refund_fee(Id, P, B) ->
    case ets:lookup(?ENTRIES, {fee, Id, B}) of
        [{_, #{<<"amount">> := A} = Receipt}] ->
            catch cse_sales:owe_refund(<<"drop-fee-", Id/binary, "-", B/binary>>,
                                       #{product => P, buyer => B, receipt => Receipt, total => binary_to_integer(A)});
        [] -> ok
    end.

%% the product's free stock, all its sellers
stock(P) ->
    hd([St || #{product := X, stock := St} <- maps:get(products, cse_sales:stats()), X =:= P] ++ [0]).

now_s() -> erlang:system_time(second).

lower(B) -> string:lowercase(B).
