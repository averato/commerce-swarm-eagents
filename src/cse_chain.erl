%% cse_chain.erl
%% What an EVM chain says about an EIP-3009 payment (USDC's transferWithAuthorization),
%% read through a node's JSON-RPC, read only: no key, no transaction.
%%
%%   used(Rpc, Token, From, Nonce)          has the payer's nonce been used? (authorizationState)
%%   transfer(Rpc, Token, From, Nonce, To, Value, Blocks[, MaxRange])
%%                                          the transaction that used it, within the last Blocks
%%                                          blocks (read MaxRange at a time, 199 by default), when
%%                                          it moved Value from From to To: {ok, TxHash} | none |
%%                                          {error, Why}
%%
%% A nonce is used once; the AuthorizationUsed event names its payer and nonce, and the
%% Transfer event of the same transaction where the money went.
-module(cse_chain).

-export([used/4, transfer/7, transfer/8, rpc/3, pending_withdrawal/3]).

-define(AUTHORIZATION_STATE, <<"0xe94a0102">>).   %% authorizationState(address,bytes32)
-define(PENDING_WITHDRAWALS, <<"0xb7f06ebe">>).   %% pendingWithdrawals(bytes32), x402BatchSettlement's
-define(AUTHORIZATION_USED, <<"0x98de503528ee59b575ef0c0a2576a82497bfc029a5685b209e9ec333479b10a5">>).
-define(TRANSFER, <<"0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef">>).

used(Rpc, Token, From, Nonce) ->
    Data = <<?AUTHORIZATION_STATE/binary, (word(From))/binary, (word(Nonce))/binary>>,
    case rpc(Rpc, <<"eth_call">>, [#{<<"to">> => Token, <<"data">> => Data}, <<"latest">>]) of
        {ok, <<"0x", Hex/binary>>} when byte_size(Hex) =:= 64 -> {ok, binary_to_integer(Hex, 16) =/= 0};
        {ok, Other} -> {error, {unexpected, Other}};
        E -> E
    end.

%% a batch-settlement channel's timed withdrawal, as the escrow contract has it:
%% {ok, {Amount, InitiatedAt}} (InitiatedAt 0: none) | {error, Why}
pending_withdrawal(Rpc, Contract, ChannelId) ->
    Data = <<?PENDING_WITHDRAWALS/binary, (word(ChannelId))/binary>>,
    case rpc(Rpc, <<"eth_call">>, [#{<<"to">> => Contract, <<"data">> => Data}, <<"latest">>]) of
        {ok, <<"0x", Amount:64/binary, At:64/binary>>} -> {ok, {binary_to_integer(Amount, 16), binary_to_integer(At, 16)}};
        {ok, Other} -> {error, {unexpected, Other}};
        E -> E
    end.

transfer(Rpc, Token, From, Nonce, To, Value, Blocks) ->
    transfer(Rpc, Token, From, Nonce, To, Value, Blocks, 199).

%% MaxRange: the most blocks one eth_getLogs may span on this node (Base's public node: 200);
%% the last Blocks blocks are read in such windows, newest first, until the nonce's use is found
transfer(Rpc, Token, From, Nonce, To, Value, Blocks, MaxRange) ->
    case rpc(Rpc, <<"eth_blockNumber">>, []) of
        {ok, <<"0x", Head/binary>>} ->
            Latest = binary_to_integer(Head, 16),
            windows(Rpc, Token, From, Nonce, To, Value, Latest, max(0, Latest - Blocks), max(1, MaxRange));
        {ok, Other} -> {error, {unexpected, Other}};
        E -> E
    end.

windows(_Rpc, _Token, _From, _Nonce, _To, _Value, Hi, Lo, _R) when Hi < Lo -> none;
windows(Rpc, Token, From, Nonce, To, Value, Hi, Lo, R) ->
    WLo = max(Lo, Hi - R + 1),
    case rpc(Rpc, <<"eth_getLogs">>, [#{<<"address">> => Token, <<"fromBlock">> => hex(WLo), <<"toBlock">> => hex(Hi),
                                        <<"topics">> => [?AUTHORIZATION_USED, topic(From), topic(Nonce)]}]) of
        {ok, []} -> windows(Rpc, Token, From, Nonce, To, Value, WLo - 1, Lo, R);
        {ok, Logs} -> first_paying([Tx || #{<<"transactionHash">> := Tx} <- Logs], Rpc, Token, From, To, Value);
        E -> E
    end.

%% the first of these transactions in which From's Value went to To
first_paying([], _, _, _, _, _) -> none;
first_paying([Tx | Rest], Rpc, Token, From, To, Value) ->
    case rpc(Rpc, <<"eth_getTransactionReceipt">>, [Tx]) of
        {ok, #{<<"status">> := <<"0x1">>, <<"logs">> := Logs}} ->
            Paid = [L || #{<<"address">> := A, <<"topics">> := [T0, T1, T2 | _], <<"data">> := D} = L <- Logs,
                         lower(A) =:= lower(Token), lower(T0) =:= ?TRANSFER,
                         lower(T1) =:= topic(From), lower(T2) =:= topic(To),
                         quantity(D) =:= Value],
            case Paid of
                [_ | _] -> {ok, Tx};
                [] -> first_paying(Rest, Rpc, Token, From, To, Value)
            end;
        {ok, _} -> first_paying(Rest, Rpc, Token, From, To, Value);
        E -> E
    end.

%% JSON-RPC 2.0: {ok, Result} | {error, Why}
rpc(Url, Method, Params) ->
    Body = iolist_to_binary(json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => 1, <<"method">> => Method,
                                          <<"params">> => Params})),
    case cse_http:post(Url, [], Body, 20_000) of
        {ok, 200, _, Resp} ->
            case catch json:decode(Resp) of
                #{<<"result">> := R} -> {ok, R};
                #{<<"error">> := E} -> {error, {rpc, E}};
                _ -> {error, rpc_answer_malformed}
            end;
        {ok, S, _, Resp} ->
            case catch json:decode(Resp) of
                #{<<"error">> := E} -> {error, {rpc, E}};
                _ -> {error, {rpc_http, S}}
            end;
        {error, Why} -> {error, {rpc_unreachable, Why}}
    end.

%% a 20-byte address or a 32-byte value as one 32-byte ABI word / log topic, lowercase hex
word(<<"0x", H/binary>>) -> pad(lower(H)).
topic(V) -> <<"0x", (word(V))/binary>>.

pad(H) when byte_size(H) >= 64 -> H;
pad(H) -> pad(<<"0", H/binary>>).

quantity(<<"0x", H/binary>>) when H =/= <<>> -> binary_to_integer(H, 16);
quantity(_) -> -1.

hex(N) -> <<"0x", (integer_to_binary(N, 16))/binary>>.

lower(B) -> string:lowercase(B).
