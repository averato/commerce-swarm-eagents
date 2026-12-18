%% cse_signer.erl
%% Who signs a buyer's payments: eSE never holds a key. A buyer's wallet
%% (cse_wallet) names its signer, {Module, Opts}, a module of this behaviour:
%%
%%   address(Opts)                       the payer's address (the "from" of its payments)
%%   sign(Accepted, Resource, Opts)      an x402 version 2 PaymentPayload paying Accepted
%%                                       (one of the seller's PaymentRequirements), for
%%                                       Resource, or {error, Why}
%%
%% cse_signer_http asks a signer service over HTTP (a wallet that holds the key);
%% a domain may give its own (a hardware key, a custody provider, eagent's signer).
-module(cse_signer).

-export([address/1, sign/3]).

-callback address(Opts :: map()) -> binary().
-callback sign(Accepted :: map(), Resource :: map(), Opts :: map()) -> {ok, map()} | {error, term()}.

address({Mod, Opts}) -> Mod:address(Opts).

%% The payload, checked to pay what was accepted: a signer that answers for
%% another amount, payee or network is not trusted with it.
sign({Mod, Opts}, Accepted, Resource) ->
    case catch Mod:sign(Accepted, Resource, Opts) of
        {ok, #{<<"x402Version">> := 2, <<"accepted">> := A, <<"payload">> := #{}} = P} ->
            Same = [K || K <- [<<"scheme">>, <<"network">>, <<"amount">>, <<"asset">>, <<"payTo">>],
                         lower(maps:get(K, A, undefined)) =/= lower(maps:get(K, Accepted))],
            case Same of
                [] -> {ok, P};
                Diff -> {error, {signer_changed, Diff}}
            end;
        {ok, _} -> {error, signer_answer_malformed};
        {error, _} = E -> E;
        Other -> {error, {signer_failed, Other}}
    end.

lower(B) when is_binary(B) -> string:lowercase(B);
lower(X) -> X.
