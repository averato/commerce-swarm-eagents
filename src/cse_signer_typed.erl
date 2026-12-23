%% cse_signer_typed.erl
%% A signer that signs EIP-712 typed data, not whole payments (cse_signer): a wallet
%% or key service such as eagent's tools/commerce/eagent-signer, which holds a test
%% key and applies its own limits. eSE makes the EIP-3009 TransferWithAuthorization
%% (the payer's account, the payee, the amount, a validity window and a fresh nonce),
%% the signer signs it, and eSE puts the x402 payment together. The key never leaves
%% the signer. Opts: #{url, address (the account), token (Bearer, optional), timeout_ms}.
%%
%%   POST <url>/typed_data {"account", "typed_data": eth_signTypedData_v4's JSON}
%%   -> 200 {"signature": "0x..."}; any other answer is a refusal
-module(cse_signer_typed).
-behaviour(cse_signer).

-export([address/1, sign/3, sign_typed/2, typed_data/2]).

address(#{address := A}) -> A.

sign(#{<<"network">> := <<"eip155:", Chain/binary>>, <<"scheme">> := <<"exact">>, <<"payTo">> := To,
       <<"amount">> := Amount, <<"asset">> := Asset} = Accepted, Resource, #{url := Url, address := From} = Opts) ->
    Now = erlang:system_time(second),
    Auth = #{<<"from">> => From, <<"to">> => To, <<"value">> => Amount,
             <<"validAfter">> => integer_to_binary(Now - 600),
             <<"validBefore">> => integer_to_binary(Now + maps:get(<<"maxTimeoutSeconds">>, Accepted, 120)),
             <<"nonce">> => <<"0x", (binary:encode_hex(crypto:strong_rand_bytes(32), lowercase))/binary>>},
    Extra = maps:get(<<"extra">>, Accepted, #{}),
    Domain = #{<<"name">> => maps:get(<<"name">>, Extra, <<"USDC">>), <<"version">> => maps:get(<<"version">>, Extra, <<"2">>),
               <<"chainId">> => binary_to_integer(Chain), <<"verifyingContract">> => Asset},
    case post(Url, Opts, #{<<"account">> => From, <<"typed_data">> => typed_data(Domain, Auth)}) of
        {ok, #{<<"signature">> := <<"0x", _/binary>> = Sig}} ->
            {ok, #{<<"x402Version">> => 2, <<"resource">> => Resource, <<"accepted">> => Accepted,
                   <<"payload">> => #{<<"signature">> => Sig, <<"authorization">> => Auth}}};
        {ok, Other} -> {error, {signer_refused, maps:get(<<"error">>, Other, Other)}};
        {error, _} = E -> E
    end;
sign(Accepted, _Resource, _Opts) ->
    {error, {unsupported, maps:with([<<"scheme">>, <<"network">>], Accepted)}}.

%% Any EIP-712 typed data (eth_signTypedData_v4's JSON) signed by the signer's account: a
%% batch-settlement claim's authorization (cse_channels). -> {ok, Signature} | {error, Why}
sign_typed(#{url := Url, address := From} = Opts, TypedData) ->
    case post(Url, Opts, #{<<"account">> => From, <<"typed_data">> => TypedData}) of
        {ok, #{<<"signature">> := <<"0x", _/binary>> = Sig}} -> {ok, Sig};
        {ok, Other} -> {error, {signer_refused, maps:get(<<"error">>, Other, Other)}};
        {error, _} = E -> E
    end.

%% eth_signTypedData_v4's JSON for an EIP-3009 transfer (USDC's TransferWithAuthorization)
typed_data(Domain, Auth) ->
    F = fun(N, T) -> #{<<"name">> => N, <<"type">> => T} end,
    #{<<"types">> => #{<<"EIP712Domain">> => [F(<<"name">>, <<"string">>), F(<<"version">>, <<"string">>),
                                              F(<<"chainId">>, <<"uint256">>), F(<<"verifyingContract">>, <<"address">>)],
                       <<"TransferWithAuthorization">> =>
                           [F(<<"from">>, <<"address">>), F(<<"to">>, <<"address">>), F(<<"value">>, <<"uint256">>),
                            F(<<"validAfter">>, <<"uint256">>), F(<<"validBefore">>, <<"uint256">>),
                            F(<<"nonce">>, <<"bytes32">>)]},
      <<"primaryType">> => <<"TransferWithAuthorization">>,
      <<"domain">> => Domain,
      <<"message">> => Auth}.

post(Url, Opts, Body) ->
    Headers = [{"authorization", "Bearer " ++ binary_to_list(T)} || T <- [maps:get(token, Opts, undefined)], is_binary(T)],
    case cse_http:post(iolist_to_binary([Url, "/typed_data"]), Headers, iolist_to_binary(json:encode(Body)),
                       maps:get(timeout_ms, Opts, 10_000)) of
        {ok, 200, _, Resp} ->
            case catch json:decode(Resp) of
                #{} = M -> {ok, M};
                _ -> {error, signer_answer_not_json}
            end;
        {ok, _, _, Resp} ->
            case catch json:decode(Resp) of
                #{} = M -> {ok, M};
                _ -> {error, {signer_refused, Resp}}
            end;
        {error, Why} -> {error, {signer_unreachable, Why}}
    end.
