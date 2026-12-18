%% cse_shop_acp.erl
%% eSE's sales desk as eagent's commerce shop for ACP (cse_commerce), given as
%% {cse_shop_acp, Ctx}, Ctx the request's #{peer}: only the products whose
%% protocols list acp; a checkout paid through cse_sales:buy/2 (one line) or
%% cse_sales:buy_lines/2 (several).
-module(cse_shop_acp).

-export([quote/3, reserve/2, confirm/3, release/2, buy/3, buy_lines/3]).

quote(_Ctx, Sku, Qty) -> cse_commerce:quote(acp, Sku, Qty).
reserve(_Ctx, Order) -> cse_commerce:reserve(acp, Order).
confirm(_Ctx, Id, Receipt) -> cse_commerce:confirm(acp, Id, Receipt).
release(_Ctx, Id) -> cse_commerce:release(acp, Id).
buy(Ctx, Order, Steps) -> cse_commerce:buy(acp, Ctx, Order, Steps).
buy_lines(Ctx, Orders, Steps) -> cse_commerce:buy_lines(acp, Ctx, Orders, Steps).
