%% cse_test_chain_httpd.erl (test stand-in for an EVM node's JSON-RPC, an inets httpd
%% module), from ets cse_test_chain: {{used, Nonce}} (lowercase 0x-hex), {{tx, Nonce}, Tx},
%% {{receipt, Tx}, Logs}. eth_blockNumber, eth_call (authorizationState), eth_getLogs
%% (by its nonce topic), eth_getTransactionReceipt; pendingWithdrawals(channelId) from
%% {{withdrawal, ChannelId (64 hex digits, no 0x)}, Amount, InitiatedAt}, none (0, 0) otherwise.
-module(cse_test_chain_httpd).
-export([do/1]).
-include_lib("inets/include/httpd.hrl").

do(#mod{entity_body = Body}) ->
    #{<<"method">> := M, <<"params">> := P} = json:decode(list_to_binary(Body)),
    Result = answer(M, P),
    B = binary_to_list(iolist_to_binary(json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => 1, <<"result">> => Result}))),
    {proceed, [{response, {response, [{code, 200}, {content_type, "application/json"},
                                      {content_length, integer_to_list(length(B))}], B}}]}.

answer(<<"eth_blockNumber">>, _) -> <<"0x100000">>;
answer(<<"eth_call">>, [#{<<"data">> := <<"0xe94a0102", _From:64/binary, Nonce:64/binary>>}, _]) ->
    case ets:member(cse_test_chain, {used, <<"0x", Nonce/binary>>}) of
        true -> <<"0x", (binary:copy(<<"0">>, 63))/binary, "1">>;
        false -> <<"0x", (binary:copy(<<"0">>, 64))/binary>>
    end;
answer(<<"eth_call">>, [#{<<"data">> := <<"0xb7f06ebe", Cid:64/binary>>}, _]) ->
    {A, At} = case ets:lookup(cse_test_chain, {withdrawal, Cid}) of
        [{_, Amount, Initiated}] -> {Amount, Initiated};
        [] -> {0, 0}
    end,
    W = fun(I) -> iolist_to_binary(io_lib:format("~64.16.0b", [I])) end,
    <<"0x", (W(A))/binary, (W(At))/binary>>;
answer(<<"eth_getLogs">>, [#{<<"topics">> := [_, _, Nonce]}]) ->
    [#{<<"transactionHash">> => Tx} || {_, Tx} <- ets:lookup(cse_test_chain, {tx, Nonce})];
answer(<<"eth_getTransactionReceipt">>, [Tx]) ->
    case ets:lookup(cse_test_chain, {receipt, Tx}) of
        [{_, Logs}] -> #{<<"status">> => <<"0x1">>, <<"logs">> => Logs};
        [] -> null
    end.
