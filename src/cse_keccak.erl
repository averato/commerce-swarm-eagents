%% cse_keccak.erl
%% Keccak-256, as Ethereum uses it (the original Keccak padding, 0x01, not SHA-3's 0x06):
%% OTP's crypto has SHA3-256 but not this. For a batch-settlement buyer's channel id
%% (EIP-712) and deposit nonce (cse_buyer_channels). Plain Erlang, 64-bit lanes as integers.
-module(cse_keccak).

-export([hash/1]).

-define(MASK, 16#FFFFFFFFFFFFFFFF).
-define(RATE, 136).                   %% bytes: 1600 - 2 x 256 bits

-define(RC, {16#0000000000000001, 16#0000000000008082, 16#800000000000808A, 16#8000000080008000,
             16#000000000000808B, 16#0000000080000001, 16#8000000080008081, 16#8000000000008009,
             16#000000000000008A, 16#0000000000000088, 16#0000000080008009, 16#000000008000000A,
             16#000000008000808B, 16#800000000000008B, 16#8000000000008089, 16#8000000000008003,
             16#8000000000008002, 16#8000000000000080, 16#000000000000800A, 16#800000008000000A,
             16#8000000080008081, 16#8000000000008080, 16#0000000080000001, 16#8000000080008008}).

%% rotation offsets, lane x + 5y
-define(ROT, {0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14}).

%% -> 32 bytes
hash(Data) when is_list(Data) -> hash(iolist_to_binary(Data));
hash(Data) when is_binary(Data) ->
    Padded = pad(Data),
    S = absorb(Padded, erlang:make_tuple(25, 0)),
    <<Out:32/binary, _/binary>> = << <<L:64/little>> || L <- tuple_to_list(S) >>,
    Out.

pad(D) ->
    Q = ?RATE - (byte_size(D) rem ?RATE),
    case Q of
        1 -> <<D/binary, 16#81>>;
        _ -> <<D/binary, 16#01, 0:((Q - 2) * 8), 16#80>>
    end.

absorb(<<>>, S) -> S;
absorb(<<Block:?RATE/binary, Rest/binary>>, S) ->
    Lanes = [L || <<L:64/little>> <= Block],
    S1 = list_to_tuple([X bxor Y || {X, Y} <- lists:zip(tuple_to_list(S), Lanes ++ lists:duplicate(25 - 17, 0))]),
    absorb(Rest, f(S1, 0)).

f(S, 24) -> S;
f(A, R) ->
    %% theta
    C = list_to_tuple([lane(A, X, 0) bxor lane(A, X, 1) bxor lane(A, X, 2) bxor lane(A, X, 3) bxor lane(A, X, 4)
                       || X <- lists:seq(0, 4)]),
    D = list_to_tuple([element((X + 4) rem 5 + 1, C) bxor rotl(element((X + 1) rem 5 + 1, C), 1) || X <- lists:seq(0, 4)]),
    A1 = list_to_tuple([element(I + 1, A) bxor element(I rem 5 + 1, D) || I <- lists:seq(0, 24)]),
    %% rho and pi: B[y, 2x + 3y] = rot(A[x, y])
    B = lists:foldl(fun(I, Acc) ->
                        X = I rem 5, Y = I div 5,
                        setelement(Y + 5 * ((2 * X + 3 * Y) rem 5) + 1, Acc, rotl(element(I + 1, A1), element(I + 1, ?ROT)))
                    end, erlang:make_tuple(25, 0), lists:seq(0, 24)),
    %% chi
    A2 = list_to_tuple([begin
                            X = I rem 5, Y = I div 5,
                            element(I + 1, B) bxor ((bnot lane(B, (X + 1) rem 5, Y)) band ?MASK band lane(B, (X + 2) rem 5, Y))
                        end || I <- lists:seq(0, 24)]),
    %% iota
    f(setelement(1, A2, element(1, A2) bxor element(R + 1, ?RC)), R + 1).

lane(S, X, Y) -> element(X + 5 * Y + 1, S).

rotl(V, 0) -> V;
rotl(V, N) -> ((V bsl N) bor (V bsr (64 - N))) band ?MASK.
