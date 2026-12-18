%% cse_shop_ucp.erl
%% eSE's sales desk as eagent's commerce shop for UCP (cse_commerce), given as
%% {cse_shop_ucp, Ctx}, Ctx the request's #{peer}: only the products whose
%% protocols list ucp; a checkout paid through cse_sales:buy/2 (one line) or
%% cse_sales:buy_lines/2 (several).
-module(cse_shop_ucp).

-export([quote/3, reserve/2, confirm/3, release/2, buy/3, buy_lines/3]).

quote(_Ctx, Sku, Qty) -> cse_commerce:quote(ucp, Sku, Qty).
reserve(_Ctx, Order) -> cse_commerce:reserve(ucp, Order).
confirm(_Ctx, Id, Receipt) -> cse_commerce:confirm(ucp, Id, Receipt).
release(_Ctx, Id) -> cse_commerce:release(ucp, Id).
buy(Ctx, Order, Steps) -> cse_commerce:buy(ucp, Ctx, Order, Steps).
buy_lines(Ctx, Orders, Steps) -> cse_commerce:buy_lines(ucp, Ctx, Orders, Steps).
