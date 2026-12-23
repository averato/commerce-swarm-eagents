%% cse_x402_cowboy.erl
%% The same as cse_x402_httpd (x402, A2A and its card, eagent's commerce protocols;
%% cse_x402_httpd:serve/1), served by Cowboy, for a node that has it: start(#{port, ip,
%% max_connections}) -> {ok, Pid}. As eSE uses eagent, there is no dependency: Cowboy
%% (and Ranch, Cowlib) on the node's code path, or {error, cowboy_not_loaded}.
%%
%% Measured (tools/bench_http.sh, 32 sellers, 100 and 500 keep-alive connections): as
%% many orders a second as inets' httpd; the node is CPU-bound in both. It is here for
%% deployments built on Cowboy (TLS, HTTP/2). Its header names are lowercase, as HTTP/2's.
-module(cse_x402_cowboy).

-export([start/1, stop/1]).
-export([init/2]).

-define(LISTENER, cse_x402_cowboy).

start(Opts) ->
    case code:ensure_loaded(cowboy) of
        {module, cowboy} ->
            {ok, _} = application:ensure_all_started(cowboy),
            Dispatch = cowboy_router:compile([{'_', [{'_', ?MODULE, #{}}]}]),
            cowboy:start_clear(?LISTENER,
                               #{socket_opts => [{ip, maps:get(ip, Opts, {127, 0, 0, 1})}, {port, maps:get(port, Opts, 8401)}],
                                 max_connections => maps:get(max_connections, Opts, 100_000)},
                               #{env => #{dispatch => Dispatch}});
        _ -> {error, cowboy_not_loaded}
    end.

stop(_) -> cowboy:stop_listener(?LISTENER).

%% one request: read whole, served, answered as JSON
init(Req0, State) ->
    {ok, Body, Req1} = read(Req0, <<>>),
    {IP, _Port} = cowboy_req:peer(Req1),
    Req = #{method => cowboy_req:method(Req1), path => cowboy_req:path(Req1), qs => cowboy_req:qs(Req1),
            headers => cowboy_req:headers(Req1), body => Body, peer => list_to_binary(inet:ntoa(IP))},
    {Code, Headers, Resp} = cse_x402_httpd:serve(Req),
    {CType, Out} = cse_x402_httpd:encode(Resp),
    Hs = maps:merge(#{<<"content-type">> => CType}, maps:from_list([{string:lowercase(K), V} || K := V <- Headers])),
    {ok, cowboy_req:reply(Code, Hs, Out, Req1), State}.

read(Req, Acc) ->
    case cowboy_req:read_body(Req, #{length => 4_000_000}) of
        {ok, B, R} -> {ok, <<Acc/binary, B/binary>>, R};
        {more, B, R} when byte_size(Acc) < 4_000_000 -> read(R, <<Acc/binary, B/binary>>);
        {more, _, R} -> {ok, <<"{">>, R}                     %% too large: answered as not JSON
    end.
