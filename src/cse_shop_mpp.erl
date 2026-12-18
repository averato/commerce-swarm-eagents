%% cse_shop_mpp.erl
%% eSE's sales desk as eagent's commerce shop for MPP (cse_commerce), given as
%% {cse_shop_mpp, Ctx}, Ctx the request's #{peer}: only the products whose
%% protocols list mpp; a checkout paid through cse_sales:buy/2.
-module(cse_shop_mpp).

-export([quote/3, reserve/2, confirm/3, release/2, buy/3]).

quote(_Ctx, Sku, Qty) -> cse_commerce:quote(mpp, Sku, Qty).
reserve(_Ctx, Order) -> cse_commerce:reserve(mpp, Order).
confirm(_Ctx, Id, Receipt) -> cse_commerce:confirm(mpp, Id, Receipt).
release(_Ctx, Id) -> cse_commerce:release(mpp, Id).
buy(Ctx, Order, Steps) -> cse_commerce:buy(mpp, Ctx, Order, Steps).
