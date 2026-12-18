# Commerce on eSE: the guide

The settings named here are commerce's own, in app env `cse`. The engine's (`entity`, `safety_rules`,
`store_dir`, …) are in app env `ese`: see [eSE's guide](https://github.com/quanterall/eagent-swarm-engine/blob/main/docs/guide.md),
which also says how to write a domain.

## Selling at a peak

Commerce as a domain of eSE, for a product company: `cse_sales_entity` (`entity` and `agent`) and `cse_sales_rules`
(`safety_rules`), with the sales desk `cse_sales` started after `ese_sup` (`cse_sales:start_link/1`), and the clock
running in realtime mode, which expires unpaid holds.

**A product,** `cse_sales:add_product/1`:
- `product`, `stock`, `price` (an integer, in the currency's smallest unit: USDC has 6 decimals);
- optional:
  - `name`;
  - `sellers` (8);
  - `min_price` (1), `max_price`;
  - `max_per_buyer`;
  - `stock_min` (an alert, and its eagent's monitor, below it);
  - `currency` (USDC), `decimals` (6);
  - `protocols` (`[direct]`; `x402` to sell over x402).

Its stock is split over the sellers `<product>-1` … `<product>-N`, and its cluster manager is `<product>-sellers`.

**The warehouse** (an ERP, a person): its news of a product's goods as events, never as a count, which would race
with the sales made meanwhile. Each event applies once by its `ref` (kept `stock_event_ttl_s`, 7 days; on disk with
a durable store).
- **`stock_event(Product, #{kind => received, qty, ref})`:** goods arrived; restocked over the sellers.
- **`stock_event(Product, #{kind => shrink, qty, ref})`:** goods lost, damaged or pulled. They are withdrawn from free
  stock only, by the sellers' `withdraw` actuation (refused beyond a seller's free stock): what is held is being
  paid for, and what is sold is the buyer's. What free stock cannot cover is the `shortfall`, reported (the event
  `stock_shortfall`) for a person.
- **`stock_report(Product)`:** the desk's view, `free`, `held`, `sold`, `withdrawn`, for the warehouse to compare with
  its own.
- **Over HTTP:** `POST /admin/products/<sku>/stock_events` and `GET /admin/products/<sku>/stock`.
- **The sellers' eagent owners:** they may propose `withdraw` as they do `restock`, each after their owner's
  approval.

A seller's books now add up as stock + held + sold + withdrawn = what it started with + what was restocked.

**A fair drop** (`cse_drop`, started after `cse_sales`): a lottery, not first come first served, for a product too
scarce for its demand. Arriving first gives nothing, which takes a bot's edge away.
1. **Open it:** `cse_drop:open(#{drop, product, opens_at, window_s, claim_s, per_winner})`. Before `opens_at` the
   product is not sold.
2. **The window:** buyers enter, one entry each: `enter/2`, or over x402 `POST /drops/<id>/entries {"buyer": its
   payer address}`.
3. **The draw** at the window's end: as many winners, by a strong random shuffle, as the stock allows.
4. **The claim window:** only the winners buy, once each, `per_winner` at most. A winner is the buyer the payment
   proves (x402: its payer), so nobody buys with another's win.
5. **After it:** what the winners left goes on sale to everyone.

The desk enforces it for every protocol (`gate/3` at every hold, and before the payment's check, so a refused buyer
costs no `/verify`); over x402 a refusal is 403 (`drop_not_open`, `drop_window_open`, `not_selected`,
`already_claimed`). `GET /drops/<id>` gives its phase and counts, `GET /drops/<id>/entries/<buyer>` a buyer's place.

**One product from several nodes** (app env `sales_nodes`, the nodes selling together):
- **Each node's slice:** each node's desk sells the slice of a product its own sellers hold, added with
  `add_product/1` on that node.
- **Its peers' slices:** an order its slice cannot serve is held by a peer's desk (`reserve/1` there), paid on this
  node, and confirmed or released there. The sale, and a refund if one is owed, are kept where the stock is.
- **Sold out early:** an order is answered sold out without asking anyone only when this node and every peer that
  has said so (each gossips its availability every second) have none.
- **A peer that does not answer a confirm:** the order is kept unsettled, and its check asks the peer again.
- **Per node:** quotas and prices are each node's own; set a price on every node.
- **Measured** (two nodes, 3 and 3): six orders at one node, all sold (three from each slice), the seventh sold out;
  a peer stopped before a confirm, the order kept unsettled.

**A restart:** with a durable `store_dir`, the desk keeps there:
- **its products,** with their prices (`sales-products.dets`);
- **its orders, held and final,** in 16 files by the order's hash (`cse_sales_orders_N.dets`). After a restart, a
  paid order gets its first outcome again, never a second sale, and a held order (an external checkout) can still
  be confirmed or released;
- **the buyers' quotas** (`sales-quotas.dets`). A quota may be off by an order that was being placed at the crash.

With `restore_on_start`, a node started again sells as before: the keepers bring back the sellers and the desk its
products and managers. Only the per-second rates start anew.

**A seller's actuations** (each through the Safety Validator):

| Action | What | Refused when |
|---|---|---|
| `reserve` | hold items for an order being paid (`partial`: up to the quantity) | `out_of_stock`, `price_changed`, `holds_full`, `qty_too_large`, `order_held` |
| `confirm` | a paid hold becomes a sale | `unknown_hold` (it expired) |
| `release` | an unpaid hold goes back to stock | `unknown_hold` |
| `restock` | goods arrived | `restock_too_large` |
| `set_price` | a new price | `below_floor`, `above_ceiling`, `price_step_too_large` |

Its books must add up: stock + held + sold = the start plus what was restocked. Otherwise it is not valid, and in safe
hold it sells nothing more until a person resumes it.

**The policy** (`safety_policy` overrides):

| Key | What | Default |
|---|---|---|
| `max_qty_per_order` | items in one order | 10 |
| `max_holds` | unpaid holds per seller | 1000 |
| `hold_ttl_s` | an unpaid hold's life, in simulation time | 120 |
| `max_restock` | items in one restock | 1,000,000 |
| `max_price_step` | the largest change of a price at once, as a fraction | 0.5 |

**The desk** (`cse_sales`):
- **`buy(Order, Steps)`:** `Order` is `#{order, product, qty, buyer, price}`; `Steps` is `#{check, pay}`, the
  protocol's. It returns `{ok, Sale}`, `{busy, RetryAfterMs}` or `{error, Why}`:
  - `sold_out`, `buyer_quota`, `in_progress`;
  - `{payment_failed, Why}`;
  - the seller's reasons, such as `[price_changed]`;
  - `{paid_not_fulfilled, Sale}`: paid, but its holds expired before the confirm. It is kept for a refund, counted
    in `refunds_due`, and reported as the event `sale_not_fulfilled`.
  - `{payment_outcome_unknown, Sale}`: the payment step answered `{unknown, Why}`, as x402 does when the
    facilitator's settle did not answer. The order may have been paid, so it is not released, failed or paid again.
    It is kept for reconciliation, counted in `unsettled` and reported as the event `payment_outcome_unknown`.
    Over HTTP it is a 502 without a receipt, which a buyer here keeps spent.
- **Reconciliation:** an unsettled order is resolved in one of two ways.
  - **By its payment's own check:** a step's `{unknown, Why, {M, F, A}}` names it, and the desk tries it every
    `reconcile_every_s`.
  - **By a person:** `cse_sales:unsettled/0` lists the orders; `cse_sales:reconcile(Order, {paid, Receipt} |
    not_paid)` confirms one (or keeps it as `paid_not_fulfilled` if its holds have expired by then) or releases it.

  For x402 the check asks, in this order:
  - **A facilitator module that knows:** `status/2`.
  - **The chain,** when the x402 setting `chain_rpc` names a node (`cse_chain`, read only; Base Sepolia's public node
    is `https://sepolia.base.org`):
    - the payer's nonce used by a transfer of this amount to this payee: **paid**, the transaction its receipt;
    - used otherwise (spent elsewhere, so this authorization never will be), or unused past its `validBefore`:
      **not paid**;
    - unused and still valid: settled again.

    The search covers every block since the authorization's `validAfter`, at most `chain_max_blocks` (50,000).
    Nothing found where it stopped short stays unknown. `chain_max_range` (199) is the most blocks one `eth_getLogs`
    may span: Base's public node allows 200.
  - **Otherwise the facilitator:** the check settles the same authorization again; it can settle only once, so this
    never charges twice.
  - **Settled now:** paid.
  - **Any refusal stays unknown, for a person:** "expired", "insufficient funds" and "already used" are also what
    the first settlement leaves behind if it went through, and only the chain can tell.
  - **A facilitator module that knows** (`status/2 -> {paid, Receipt} | not_paid | unknown`) is asked instead.

  An order that stays unknown is asked again later and later (twice the wait each time, at most 10 minutes).
  `reconcile/2` claims an order in one step, so of a person's call and the desk's round only one acts. An outcome
  other than `{paid, Receipt}` or `not_paid` changes nothing.

  Resolve it within `hold_ttl_s`: after that its holds are back in stock, and a paid one is a refund.
- **Refunds:** a payment taken for goods not delivered (`paid_not_fulfilled`) is owed back. It is kept as a refund,
  `due`, with the payment's receipt (on disk with a durable store), and `refunds/0` lists them.
  - **Paid by the desk:** the setting `refund_with` names a module with `refund/1`, tried in the desk's rounds,
    later and later on retry. `cse_x402` is one: the paid amount × undelivered ÷ ordered goes back to the payer,
    signed by the seller's signer (x402's `refund_signer`; nothing here holds a key) and settled by the facilitator.
  - **Never twice:** a refund payment once signed is sent again until it settles or expires, and its nonce settles
    only once.
  - **A person's:** a refund the module cannot pay (not x402, no signer) is `manual`; `refunded(Order, Receipt)`
    records one paid outside the desk (a card refund).
- **The rate's key:** an order's `rate_key` is whom the per-buyer rate counts (default its buyer). `cse_x402` and
  `cse_a2a` give the connecting peer, by the x402 setting `rate_by`, so a payment's unverified payer is never
  counted.
- **An order known already** (finished, or running) is answered before admission, never busy.
- **A seller that does not answer within `command_timeout_ms`** is asked again with the same idempotency key, up to
  three times, so that its one outcome is known. A reserve still unanswered is released behind it.
- **A checkout of several lines,** `buy_lines([Order], Steps)` (eagent's ACP and UCP checkouts). It does for all of
  them what `buy/2` does for one: admission, sold out and the check once; every line held or none; one payment,
  `pay([Reservation])`; each line confirmed. It returns `{ok, [Sale]}`, or as `buy/2`. Paid lines not delivered are
  `{paid_not_fulfilled, #{receipt, lines}}`. An unknown payment keeps every line `unsettled`, and they are resolved
  together: `reconcile/2` on any of them answers `{group, [{Order, Answer}]}`.
- **An external checkout:** `reserve/1`, then `confirm(Order, Receipt)` or `release(Order)`. `reserve/1` answers
  `{done, Result}` for an order already finished, and a held order's reservation again. To pay within the order,
  use `buy/2`: it pays an order once, however many callers run it at once. A reserve-then-pay of one's own does
  not.
- **Products:** `quote/2`, `set_price/2` (every seller, all or none), `restock/2`, `product/1`, `products/0`.
- **Figures:** `stats/0` gives the counters (`in_flight`, `admitted`, `shed`, `sales`, `sold_qty`, `sold_out`,
  `failed`, `refunds_due`) and each product's totals.

| Setting (app env `sales`, or `start_link/1`) | What | Default |
|---|---|---|
| `max_in_flight` | orders at once on this node; beyond, busy | 10000 |
| `buyer_rate_per_s` | orders per buyer per second; beyond, busy | 20 |
| `retry_after_ms` | the retry time a busy answer gives | 1000 |
| `order_ttl_s` | how long a sale's outcome is kept for its order id | 3600 |
| `command_timeout_ms` | how long the desk waits for a seller (asked up to three times) | 5000 |
| `reconcile_every_s` | how often unsettled orders are checked | 10 |

**x402** (`cse_x402:handle/1`; `cse_x402_httpd:start(#{port, ip})` serves it with inets):
- `GET /catalog`, `GET /catalog/<sku>`;
- `POST /orders {"sku", "qty"}`: 402 and `PAYMENT-REQUIRED` without a payment; with `PAYMENT-SIGNATURE`, 201 and
  `PAYMENT-RESPONSE`. Otherwise:
  - 402 for a payment that does not pay this order now;
  - 409 sold out or over quota;
  - 429 with `Retry-After` at a peak;
  - 500 with the receipt for `paid_not_fulfilled`.

An order's id is its payment's (payer and nonce), so a payment sent again gets its first sale. nothing here holds a key and
checks no signature: the facilitator does.

| Setting (app env `x402`) | What | Default |
|---|---|---|
| `pay_to` | the seller's address | none: required |
| `facilitator` | `{http, BaseUrl}`, or a module with `verify/2` and `settle/2` | none: required |
| `network`, `asset`, `extra` | CAIP-2 network, token address, its EIP-712 domain | Base Sepolia USDC |
| `max_timeout_s` | the payment's validity it asks for | 120 |
| `rate_by` | whom the desk's per-buyer rate counts: `peer` (the connecting address), `forwarded` (X-Forwarded-For's first, behind a proxy that sets it), `payer` (the payment's claimed payer: only where peers are trusted) | `peer` |
| `asset_decimals` | the asset's decimals: a product's price, in its own `decimals`, is scaled to them (12.50 USD at decimals 2 is 12,500,000 USDC units) | 6 |
| `currencies` | the product currencies the asset pays; a product in another, or more precise than the asset can pay, is not sold over x402 | USDC, and USD at par |
| `resource_base` | this service's public URL | "" |

A release that sells over x402 includes inets and ssl (the desk starts them when it first needs them).

**On the test network:** checked against the public facilitator, `facilitator => {http,
<<"https://x402.org/facilitator">>}`, on Base Sepolia (`eip155:84532`, x402 v2 `exact`). A buyer here whose signer
held an unfunded test key bought from a seller here over x402 and over A2A:
- a genuine signature was verified and refused only for its balance (`invalid_exact_evm_insufficient_balance`; over
  A2A `INSUFFICIENT_FUNDS`);
- a tampered one was refused as `invalid_exact_evm_signature`;
- nothing was held, and the buyer's budget was refunded.

**A settled payment** (test USDC on Base Sepolia, no real money). nothing here holds a key; the buyer's signer does:
`cse_signer_typed`, for a signer that signs EIP-712 typed data (`POST /typed_data`), such as eagent's
`tools/commerce/eagent-signer`.
1. A test key, with eagent's tool: `~/eagent/tools/commerce/x402-live new-key ~/.config/eagent/testnet.key`. It
   prints the address, and the file is mode 600.
2. Test USDC for that address at <https://faucet.circle.com> (Base Sepolia). No test ETH is needed: the facilitator
   pays the gas.
3. The signer, with its own limits:
   `SIGNER_TOKEN=<random> ~/eagent/tools/commerce/eagent-signer --key ~/.config/eagent/testnet.key --port 8425
   --max-per-payment 100000 --token-env SIGNER_TOKEN`.
4. One purchase: `SIGNER_URL=http://127.0.0.1:8425 SIGNER_ADDRESS=<its address> SIGNER_TOKEN=<the same>
   PAY_TO=<an address of yours> tools/x402-testnet` prints the transaction's link on sepolia.basescan.org.

With an unfunded key, step 4 stops at `invalid_exact_evm_insufficient_balance`: the signature is accepted, and
only the balance is missing (checked).

**The HTTP front:** `cse_x402_httpd` (OTP's inets) or `cse_x402_cowboy` (Cowboy, when it is on the node: TLS and
HTTP/2 deployments). Both serve x402, A2A, eagent's commerce and the operators' API through `cse_x402_httpd:serve/1`.

**For operators** (`cse_admin`, on the same fronts; each area needs its Bearer token, and stays closed, 403, while
none is set):

| Request | What |
|---|---|
| `GET /admin/stats` | the desk's counters, each product's figures |
| `GET /admin/products`; `POST /admin/products` `{"product", "stock", "price", ...}` | the products; one more |
| `POST /admin/products/<sku>/price` `{"price"}`, `.../restock` `{"qty"}` | a new price (every seller, all or none); goods arriving |
| `GET /admin/orders/<id>` | an order's state (`pending`, `held`, `unsettled`, `done` with its result) |
| `GET /admin/unsettled`; `POST /admin/orders/<id>/reconcile` `{"outcome": "paid", "receipt"}` or `{"outcome": "not_paid"}` | payments whose outcome is unknown, resolved |
| `GET /admin/refunds`; `POST /admin/refunds/<id>/refunded` `{"receipt"}` | refunds; one paid elsewhere |
| `GET /metrics` | Prometheus' text: the desk's counters (`cse_sales_*`), unsettled orders, open refunds, each product's stock, held, sold, revenue, price (`cse_product_*{product=...}`) |

The tokens are the app env `admin_token` (for `/admin`, and `/metrics` too) and `metrics_token` (for `/metrics`
only), compared in constant time.

**A2A, paid with x402** (`cse_a2a:handle/1`, served by `cse_x402_httpd` too):
- **The paths:** `GET /.well-known/agent-card.json` and `POST /a2a` (JSON-RPC: `SendMessage`, `GetTask`; or
  A2A 0.3's `message/send`, `tasks/get`).
- **The card:** it declares the extension `https://github.com/google-a2a/a2a-x402/v0.1`, required. Its skills are
  the products sold over x402. A request naming the extension (`A2A-Extensions` or `X-A2A-Extensions`) gets it back.
- **The shapes:** A2A 1.0's with the header `A2A-Version: 1.0`, A2A 0.3's without.

| The buyer sends | The task |
|---|---|
| a message with a data part `{"sku", "qty"}` | input-required; status message metadata `x402.payment.status` = `payment-required`, `x402.payment.required` = x402's PaymentRequired. Rejected at once when sold out |
| a message with its `taskId` and metadata `x402.payment.status` = `payment-submitted`, `x402.payment.payload` | completed (`payment-completed`, `x402.payment.receipts`, the order as artifact `order`); failed (`payment-failed`, `x402.payment.error`: `INVALID_PAYMENT`, `INSUFFICIENT_FUNDS`, `EXPIRED_PAYMENT`); input-required again, fresh requirements, when the price changed (`INVALID_PAYMENT`) or the desk is busy (`ese.retryAfterMs`); rejected when sold out |
| `x402.payment.status` = `payment-rejected` | failed (`payment-rejected`) |
| the order and its payment in one message | decided at once |

A task decides its payment once: a further payment message for it gets the task as it is. Tasks are kept in memory,
for `order_ttl_s`. No token is asked for: the payment is the buyer's credential.

**eagent owners for sellers:**
- **Setup:** with `agent` = `cse_sales_entity` and `eagent_owners` on, each seller has an eagent owner and the product
  a group agent.
- **The owner's metrics:** stock (its minimum, `stock_min`), held, sold, revenue.
- **Its device-API commands,** each after its owner's approval:
  - `{"type": "restock", "qty": n}`: this seller;
  - `{"type": "set_price", "price": n}`: every seller of the product, through `cse_sales:set_price/2`.

**ACP, UCP and MPP, through eagent's commerce** (`cse_commerce:handle/1`, served by `cse_x402_httpd` too):
- **The paths:** ACP's `/checkout_sessions[/:id[/complete|/cancel]]`; UCP's `/.well-known/ucp` and
  `/checkout-sessions[...]`; MPP's `POST /mpp/orders {"sku", "qty"}` (`commerce_mpp:sell/3`: a 402 with
  `WWW-Authenticate: Payment`, then the sale with its `Payment-Receipt`; the methods `evm` and `stripe`).
- **Where they come from:** eagent's `apps/commerce` (`commerce_acp`, `commerce_ucp`), when it is on the node. Its
  application is started on first use. Without it, these paths answer 404. commerce-swarm-eagents has no dependency on it, as with
  eagent itself.
- **The shop:** each protocol's is the desk, for the products whose `protocols` list it (`acp`, `ucp`):
  `cse_shop_acp`, `cse_shop_ucp`, `cse_shop_mpp`. A checkout is paid through `cse_sales:buy/2`, so admission, sold
  out at once and an order paid once hold for them too.
- **The rate:** the per-buyer rate counts the request's peer, given to the shop as its context
  (`{cse_shop_acp, #{peer}}`; eagent's commerce from `f4acca8`), since ACP and UCP complete in their session's
  process. An MPP buyer that names no `source` is known by its
  peer, so that all such buyers do not share one quota.
- **Settings:** the app env `commerce`, `#{acp => Opts, ucp => Opts, mpp => Opts}`, with eagent's options for each
  (merchant, endpoint, payment handlers, AP2 keys, auth). For MPP: `secret` (the challenges' HMAC key, required),
  `realm`, `methods`, `pay_to` and `asset` for evm, `network_id` for stripe. the desk sets the shop.
- **x402 over eagent's commerce:** its `commerce_x402` is a facilitator module for `cse_x402` (`x402`'s
  `facilitator => commerce_x402`).

## Buying

What a node buys, for whichever of its entities (or processes) pays: the same protocols as it sells with, from
the buyer's side. The domain opens a wallet per buyer at start; any process may then buy with it.

**A wallet**, `cse_wallet:open(Buyer, Policy)` (`cse_wallet:start_link/0` after `ese_sup`):

| Policy | What | Default |
|---|---|---|
| `signer` | `{Module, Opts}`, an `cse_signer` | required |
| `max_per_payment` | the most one payment may be, in the asset's smallest unit | required |
| `max_per_period`, `period_s` | the most all payments in a period may be; the period | required; 86400 |
| `networks` | the CAIP-2 networks it pays on | `[<<"eip155:84532">>]` (a test network) |
| `assets`, `pay_to` | the tokens it pays with; the payees it pays | any |
| `approve_above`, `approve` | above this amount, `approve(Buyer, Accepted, Resource)` must answer `ok` (a person, eagent's approvals); without an approver, refused | none |

**A payment:**
1. The rules come first (`cse_wallet:check/3`, a pure function: `over_per_payment`, `over_budget`,
   `network_not_allowed`, `asset_not_allowed`, `payee_not_allowed`, `unsupported_scheme`).
2. Then the approval, when one is needed.
3. Then the amount is reserved from the period's budget, one payment at a time, whatever runs at once.
4. Then the signer signs. A signature for another amount, payee or network than the one accepted is refused.
5. The payment is then committed (settled) or refunded (not settled). A payment whose answer was lost stays spent:
   send it again unchanged (`pending`), and the seller answers with its first outcome.

With a durable `store_dir`, the spending is kept (`wallet-spent.dets`). Open the policies again at start.

**Budget shares** (app env `wallet_scope => shares`, with `wallet_nodes`, the nodes sharing budgets): never more
than the budget, even in a network partition.
- **Its own share:** each node owns a share of each buyer's period's budget, at first an even split over
  `wallet_nodes`, and spends within it alone.
- **Short of it:** the paying process asks the peers for their unused share. They give it up before answering, so
  an answer lost loses share and never doubles it. A request a peer gets after its deadline (its caller gone) is not
  given for.
- **Partitioned:** each side spends only the shares it holds.
- **`spent/1`:** each node's own spending as the nodes report it, summed. Each counts only its own, so nothing is
  lost or counted twice when a partition heals.
- **Measured** (two nodes, budget 100): one node paid 10 of 12 (its share, then the peer's); with the peer not
  answering, 5 (its own share), then the peer the other 5; 20 at once from both, never more than 10, then exactly
  the rest.

**One budget for a cluster** (app env `wallet_scope => cluster`; the default, `node`, is each node's own):
- **One leader decides:** every node runs a wallet, and the one holding the global name `cse_wallet_leader` decides
  every reservation, commit and refund. A buyer paying from several nodes at once spends one budget. The caller's
  policy comes with each reservation.
- **The others keep copies:** the leader copies each spending to the other nodes' wallets.
- **Failover:** when the leader's node is gone, another takes over from its copy within a second. A reservation in
  flight at that moment stays spent, never refunded twice.
- **A wallet that joins** takes the leader's copy; **a new leader** starts from every node's copy, the larger of
  each.
- **A network partition:** each side elects its own leader and may spend up to the budget. Healed, the larger side's
  spending is kept; the other's is not added to it. Measured: two nodes, 20
  payments of 10 at once against 100, exactly 10 paid; the leader stopped, the other refused the next.

**Who signs** (`cse_signer`: `address(Opts)`, `sign(Accepted, Resource, Opts) -> {ok, PaymentPayload}`):
- **`cse_signer_http`:** a signer service, `#{url, address, token}`. It answers `POST url {"x402Version": 2,
  "accepted", "resource"}` with the x402 PaymentPayload.
- **A domain's own signer:** a hardware key, a custody provider, eagent's signer.

**Buying:**
- **`cse_x402_client:request(Buyer, Method, Url, Body, Opts)`:** a 402 is paid and the request sent again with
  `PAYMENT-SIGNATURE`. It returns:
  - `{ok, #{status, body, paid, receipt}}`;
  - `{busy, Ms}`;
  - `{error, {not_paid, Status, Why}}`;
  - `{error, {paid_not_fulfilled, Receipt, Body}}`;
  - `{error, {outcome_unknown, Pending}}`, kept spent, also when a resend finds the first still settling (409
    `in_progress`, or 429), or the seller's settlement did not answer (502);
  - `{error, {outcome_unknown, Pending}}`;
  - the wallet's refusals.
- **`cse_a2a_client:buy(Buyer, Url, Order, Opts)`:** the order as a data part, `x402.payment.required` paid with
  `x402.payment.payload`. It returns `{ok, #{task_id, order, receipts}}` or as above. A requirement the wallet refuses
  is declined to the seller (`payment-rejected`).
- **Transports:** both take `http => Fun`; the default is httpc.

### Measured

`tools/bench_sales.sh` runs the desk under load (`test/cse_sales_bench.erl`) and appends each run to
`docs/results/bench_sales.jsonl`, with its commit and the machine's load. Each case runs in a VM of its own: one
run after another in the same VM measured several times slower. On one node with 20 cores (OTP 27), shared with other
work (load average about 10), with an in-memory store, payment at once unless stated, and 1,000 clients each
ordering in turn (three runs; the ranges are theirs):

| Sellers | 1 | 2 | 4 | 8 | 16 | 32 | 64 |
|---|---|---|---|---|---|---|---|
| orders a second | ~14,500 | ~28,000 | ~51,000 | ~94,000 | 108,000-125,000 | 108,000-135,000 | 77,000-101,000 |

- **Every order is two seller commands** (reserve, confirm). Each is decided by the Safety Validator and stored
  with its outcome before it is answered (exactly once). Near 120,000 orders a second the node is CPU-bound.
- **A drop:** 10,000 items, 20,000 buyers ordering at once (100,000 orders, the bench's door wide open). They sold
  out in 0.4 to 0.8 seconds; exactly 10,000 were sold, and the rest were answered sold out.
- **Slow payments** (a 50 ms settle, 16 sellers):
  - 1,000 clients: ~19,000 orders a second (1,000 / 50 ms, 20,000, is the most possible);
  - 5,000 clients: 30,000-38,000 orders a second;
  - with `max_in_flight` 2,000: what is above it is answered busy at once (p99 1 µs), and only those in flight are
    sold.

**With a durable store** (`store_dir`; the `durable` scenario): every seller command and the desk's held and final
orders are written to disk. 50,000 orders, load average about 7:

| Store | 8 sellers | 16 sellers | 32 sellers |
|---|---|---|---|
| `dets` (default): orders a second, p99 | ~11,000, 680 ms | ~12,000, 660 ms | ~17,000, 290 ms |
| `wal` (`store_backend => wal`): orders a second, p99 | ~28,000, 340 ms | ~42,000, 220 ms | ~52,000, 60 ms |

The `wal` backend writes each partition's changes as one append, a group commit, instead of rewriting each seller's
snapshot in place in a dets file (the sellers waited on dets with hundreds of requests queued). Prefer it for
durable selling.

The desk's own orders cost 5 to 13% of that: the sellers' writes are most of it. The desk deletes its old orders
key by key, never by a traversal: a traversal of a dets file being written slows every write to it.

**Through HTTP** (`tools/bench_http.sh`: a seller VM serving x402, a separate client VM on the same machine with
100 and 500 keep-alive connections, the stand-in facilitator; 32 sellers): about 20,000 to 30,000 orders a second,
every one sold.
- **inets' httpd and Cowboy (`cse_x402_cowboy`) sell as many:** the node is CPU-bound in both. Per order there is
  the HTTP request, the payment's base64 and JSON, verify and settle; the desk alone, called directly, sells about
  135,000.
- **The x402 handler alone,** without HTTP, sells about 99,000.
- **Requests from one address** (the loopback here, or a proxy without `rate_by => forwarded`) share the per-buyer
  rate's counter, and sell about a third fewer: behind a proxy, set `forwarded`.

**Sizing:**
- **What slows a seller:** each command stores the seller's state, its open holds with it. A seller with very many
  orders in flight is slower (one seller: ~44,000 orders a second with 10 orders at once, ~11,600 with 1,000).
- **How many sellers:** enough that each has a few dozen orders in flight at a peak, about the peak's orders in
  flight / 50, up to about the node's cores (16-32 here). Beyond that the sellers share the CPU, and 64 sold less
  than 32.
- **Where to set `max_in_flight`:** about what the node sells per second × the payment's time, so a peak waits at
  the door, not in the sellers' queues.
