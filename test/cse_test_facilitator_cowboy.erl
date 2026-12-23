%% cse_test_facilitator_cowboy.erl (test stand-in for an x402 facilitator served by Cowboy,
%% when it is on the path: a faster server than inets', so a benchmark measures eSE's side):
%% POST /verify and /settle answered by cse_test_facilitator after a delay
%% (persistent_term {cse_test_facilitator, delay_ms}).
-module(cse_test_facilitator_cowboy).
-export([start/0, init/2]).

%% -> {ok, Port}
start() ->
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = cowboy:start_clear(?MODULE, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}], num_acceptors => 32,
                                            max_connections => 100_000},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{'_', ?MODULE, []}]}])}}),
    {ok, ranch:get_port(?MODULE)}.

init(Req0, S) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0),
    timer:sleep(persistent_term:get({cse_test_facilitator, delay_ms}, 0)),
    #{<<"paymentPayload">> := P, <<"paymentRequirements">> := R} = json:decode(Body),
    Out = case cowboy_req:path(Req) of
        <<"/verify">> -> cse_test_facilitator:verify(P, R);
        <<"/settle">> -> cse_test_facilitator:settle(P, R)
    end,
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, json:encode(Out), Req), S}.
