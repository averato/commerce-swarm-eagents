%% device_metrics.erl (test stand-in for eagent's): keeps the readings eSE records, in ets cse_test_eagent;
%% an id starting "full" has no room left (eagent's metrics_max_series): its readings are rejected.
-module(device_metrics).
-export([record/3]).

record(<<"full", _/binary>>, R, _Ms) -> {ok, #{rejected => maps:keys(R)}};
record(Id, R, _Ms) -> ets:insert(cse_test_eagent, {{readings, Id, erlang:unique_integer([monotonic])}, R}), {ok, #{rejected => []}}.
