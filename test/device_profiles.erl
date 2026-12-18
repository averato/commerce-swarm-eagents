%% device_profiles.erl (test stand-in for eagent's): keeps the profiles eSE puts for commerce's sellers, in ets cse_test_eagent.
-module(device_profiles).
-export([put_profile/1]).

put_profile(#{<<"id">> := Id} = P) -> ets:insert(cse_test_eagent, {{profile, Id}, P}), {ok, P}.
