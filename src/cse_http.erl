%% cse_http.erl
%% eSE's outbound HTTP (facilitators, chain nodes, signers, sellers it buys from):
%% httpc on profiles of its own, started on first use. One httpc profile does about
%% 7,000 requests a second at most, however fast the server (its manager is one
%% process): an x402 order is two facilitator calls, so one profile caps a node near
%% 3,500 orders a second. Requests are spread over http_profiles profiles (default 8:
%% measured 6,500 requests a second with one, 37,000 with eight), each caller on one, so
%% its connections are reused (keep-alive, http_max_sessions per host and profile, never
%% pipelined: a slow answer never holds another back).
%%
%%   post(Url, Headers, Body, TimeoutMs) / request(Method, Url, Headers, Body, TimeoutMs)
%%     -> {ok, Status, RespHeaders (lowercase), RespBody} | {error, Why}
%%
%% Settings (app env ese): http_profiles (8), http_max_sessions (256),
%% http_keep_alive_timeout_ms (60000).
-module(cse_http).

-export([post/4, request/5, profile/0]).

%% this caller's profile (a caller stays on one: its connections are reused)
profile() ->
    Ps = profiles(),
    element(erlang:phash2(self(), tuple_size(Ps)) + 1, Ps).

post(Url, Headers, Body, Timeout) -> request(post, Url, Headers, Body, Timeout).

request(Method, Url, Headers, Body, Timeout) ->
    ok = ensure(),
    Hs = [{to_list(K), to_list(V)} || {K, V} <- Headers],
    Req = case Method of
        get -> {to_list(Url), Hs};
        _ -> {to_list(Url), Hs, "application/json", Body}
    end,
    case httpc:request(Method, Req, [{timeout, Timeout}, {connect_timeout, min(Timeout, 10_000)}],
                       [{body_format, binary}], profile()) of
        {ok, {{_, S, _}, RH, RB}} ->
            {ok, S, maps:from_list([{list_to_binary(string:lowercase(K)), list_to_binary(V)} || {K, V} <- RH]), RB};
        {error, Why} -> {error, Why}
    end.

profiles() -> persistent_term:get({?MODULE, profiles}).

%% the profiles, once: inets (and ssl, for https) started, each profile started and set
ensure() ->
    case persistent_term:get({?MODULE, profiles}, undefined) of
        undefined ->
            {ok, _} = application:ensure_all_started([inets, ssl]),
            N = max(1, application:get_env(cse, http_profiles, 8)),
            Ps = [list_to_atom("cse_http_" ++ integer_to_list(I)) || I <- lists:seq(1, N)],
            [begin
                 case inets:start(httpc, [{profile, P}]) of
                     {ok, _} -> ok;
                     {error, {already_started, _}} -> ok
                 end,
                 ok = httpc:set_options([{max_sessions, application:get_env(cse, http_max_sessions, 256)},
                                         {max_keep_alive_length, 1},
                                         {keep_alive_timeout, application:get_env(cse, http_keep_alive_timeout_ms, 60_000)},
                                         {max_pipeline_length, 0}, {pipeline_timeout, 0}], P)
             end || P <- Ps],
            persistent_term:put({?MODULE, profiles}, list_to_tuple(Ps)),
            ok;
        _ -> ok
    end.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L;
to_list(A) when is_atom(A) -> atom_to_list(A).
