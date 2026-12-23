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
- **The sales feed,** for the books elsewhere: `GET /admin/sales?after=<seq>&limit=<n>` (`cse_sales:sales_feed/2`)
  answers `{"entries", "next"}`. Poll it with the last `next`; entries come in `seq` order.
  - **`sale`:** an order paid, as paid: `order`, `product`, `qty`, `price` and `total` (in the product's smallest
    unit), `currency`, `decimals`, `buyer`, `protocol` (`x402`, `a2a`, `acp`, `ucp`, `mpp`, `direct`), `receipt`
    (the payment's), `at` (ISO 8601, UTC). A checkout of several lines gives one entry per line.
  - **`refund`:** a refund paid (by the desk's refunder, or recorded with `POST /admin/refunds/<id>/refunded`): the
    quantity not delivered (maybe part of the order), with the refund's own receipt. An order paid but not (fully)
    delivered is a `sale` when paid, then a `refund` when its money goes back.
  - **Once each:** `seq` strictly increases and is never given twice, also across restarts with a durable store.
    Delivery is at least once: the reader books each (`order`, `kind`) once.
  - **Unknown payment outcome:** such an order is in the feed only once reconciled as paid.
  - **Kept** `feed_ttl_s` (30 days): a reader must not fall further behind. In a cluster, each node's desk has its
    own feed (the sales whose holds it took).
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

**An entry fee** (`entry_fee`, in the product's price units, and optionally `refund_losers: true`): free entries let a
bot enter a thousand addresses for nothing. A signature alone proves nothing either, since signatures cost nothing to
make. With a fee:
- **An entry is an x402 payment of the fee**, at `POST /drops/<id>/entries` with `PAYMENT-SIGNATURE`. Without one, the
  answer is 402 with what the entry costs. The facilitator verifies and settles it, and the entry is the payer it
  proves, so the fee also shows control of the address. `enter/2` is then refused (`entry_fee_required`).
- **Nothing is charged** to a buyer already in (200, its status) or outside the window (409).
- **A settlement that does not answer** gives 502 (`payment_outcome_unknown`): send the same payment again, and it is
  asked about first (as an order's is), so it never charges twice. Once that payment can no longer settle (past its
  `validBefore`), a new one goes on and the old one is left to a person (event `drop_fee_unknown`).
- **`refund_losers`** pays every loser's fee back after the draw through the desk's refunds (`refund_with`,
  `cse_sales:owe_refund/2`, each refund `drop-fee-<drop>-<buyer>`). A fee paid just as the window closed is paid back
  the same way (409, with its `PAYMENT-RESPONSE`). A fee is no sale: neither it nor its refund is in the sales feed.

**With a durable store** (`store_dir`), every change (a drop opened, an entry, the draw, a claim) is kept on disk
before it is answered (`drops.dets`, `drop-entries.dets`), and loaded when `cse_drop` starts. A restart in the middle
of a drop loses no entry, winner or claim; a draw that fell due while it was down is held when it starts.

**One product from several nodes** (app env `sales_nodes`, the nodes selling together):
- **Each node's slice:** each node's desk sells the slice of a product its own sellers hold, added with
  `add_product/1` on that node.
- **Its peers' slices:** an order its slice cannot serve is held by a peer's desk (`reserve/1` there), paid on this
  node, and confirmed or released there. The sale, and a refund if one is owed, are kept where the stock is.
- **Sold out early:** an order is answered sold out without asking anyone only when this node and every peer that
  has said so (each gossips its availability every second) have none. The fronts ask the same before an order
  (`cse_sales:available/1`): an x402 402, an A2A task, the catalog's `in_stock`, a commerce quote.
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
| `schemes` | the x402 schemes offered: `exact`, `upto`, and `batch` (batch-settlement) | `[exact]` |
| `upto_facilitator_address` | for `upto`: the facilitator's address, which the client's Permit2 witness names as the one that may settle | none |

A release that sells over x402 includes inets and ssl (the desk starts them when it first needs them).

**Batch settlement** (x402's `batch-settlement` scheme, with `schemes => [exact, batch]` and `cse_channels` started
after `cse_sales`). A buyer that pays many small amounts deposits once into the x402BatchSettlement escrow, then pays
each order with a voucher: a cumulative ceiling it signs, one price higher than the last. The desk sells on the voucher
with no transfer, and claims the vouchers in batches.
- **Per order:** the voucher must be exactly the next one (what the channel was charged plus this order's price), and
  the facilitator verifies every voucher (`/verify`). A deposit is settled by the facilitator, which moves it into
  escrow. A voucher resent is the same order, sold once. One that is not the next gets the corrective 402
  (`invalid_batch_settlement_evm_cumulative_amount_mismatch`), carrying the channel's state for the buyer to resync. A
  channel's orders go one at a time: another in flight gets 409 `channel_busy`.
- **The ledger** (`cse_channels`) keeps each channel's charge and latest voucher. With `store_dir` it is synced to
  `channels.dets` at every change: a voucher not claimed is the only proof of what the buyer owes. A channel whose
  ledger is lost starts again from the facilitator's `totalClaimed`, never from a buyer's voucher.
- **Claims:** a channel's vouchers are claimed when its unclaimed charge reaches `claim_above`, when `claim_every_s` has
  passed, and at once when its buyer has asked to withdraw (as the facilitator last reported it). One claim carries
  every due channel (at most 100), then a settle sweeps the claimed amount to `pay_to`. Events: `batch_claimed`,
  `batch_swept`.
- **The receiver authorizer**, which authorizes claims, is fixed in each channel's config. Either the facilitator
  (`batch_receiver_authorizer`: its address, and claims carry no signature of ours), or this seller through a
  typed-data signer (`batch_authorizer_signer`: `cse_signer_typed`'s options), which signs each claim batch (EIP-712
  `ClaimBatch`); the key stays in the signer. x402.org's facilitator names no authorizer of its own, so with it the
  seller's signer is needed. Channels are claimed in one batch per authorizer. A channel that neither configured
  authorizer can authorize raises `batch_unclaimable` (critical).
- **Refunds** (`refund_with => cse_x402`): an order paid on a channel and not delivered is paid back from the channel's
  escrow with x402's refund action. What the channel was charged is claimed in the same action, then the amount is
  refunded from what is left of the deposit, authorized as claims are (the seller's signer signs EIP-712 `Refund`).
  When what is left does not cover it, the refund is paid as any x402 refund, from the seller's `refund_signer`. A
  refund whose answer was lost is never sent again blind: its nonce settles once. It is taken as paid once the
  facilitator reports the channel's nonce past it; until then it is a person's, and no other refund is sent on that
  channel. Each refund paid shows in the sales feed, as for any order.
- **Several nodes** (`sales_nodes`): a channel's orders are decided on one node, its owner (the channel id hashed over
  the nodes), which keeps its ledger, claims it and refunds from it; the other nodes forward its orders there. The
  owner not answering gives 503 `channel_owner_unavailable`, with Retry-After.
- **A quiet buyer's withdrawal** (with x402's `chain_rpc`): every `batch_watch_s` the channels that owe unclaimed
  vouchers are read on the chain (the escrow's `pendingWithdrawals`, at most `batch_watch_max` a round, those read
  longest ago first). A withdrawal pending makes the channel's claim urgent (event `batch_withdraw_requested`).
  Without `chain_rpc`, a withdrawal is seen only in the buyer's next order: keep `claim_every_s` well under
  `batch_withdraw_delay_s` (default 300 s against 3600 s); `cse_channels` warns at start when it is not.
- **Not done, by decision:** local voucher checks. The design's phase 3 was gated on the facilitator's `/verify`
  limiting orders per second; measured, it does not (see the benchmarks), so it was dropped. It would shorten each
  voucher by one facilitator call, if per-order latency ever matters.

| Setting (app env `cse`, `x402`) | What | Default |
|---|---|---|
| `batch_receiver_authorizer` | the facilitator's receiver-authorizer address, when it is the authorizer | none |
| `batch_authorizer_signer` | this seller's typed-data signer, when the seller is the authorizer | none |
| `batch_withdraw_delay_s` | the least withdraw delay a channel may have | 3600 |
| `batch_min_deposit` | the least deposit, atomic units | "1000000" |
| `claim_every_s`, `claim_above` | claim a channel after this long, or past this much unclaimed (atomic units) | 300, 1000000 |
| `batch_tick_ms` | how often claims are looked at | 5000 |
| `batch_watch_s`, `batch_watch_max` | with `chain_rpc`: how often owed channels are read on the chain for a withdrawal, and how many a round | 60, 50 |

**Up to a quantity** (x402's `upto` scheme, with `schemes => [exact, upto]`): the buyer signs a ceiling (Permit2: the
quantity's price, the payee, the facilitator that may settle it), and the desk sells as many as it can hold, at least
one. The facilitator verifies at the ceiling, then settles for what was held, never more. With 3 left, an order for
up to 5 buys 3 and pays for 3; sold out, nothing is settled. The 402 offers `upto` next to `exact`, with
`extra.facilitatorAddress`. Any protocol can do the same through the desk: an order with `up_to => true` is held as far
as the stock goes, and its reservation's `qty` and `total` are what was held. An `upto` settlement that does not
answer is resolved by settling it again, since the facilitator settles a Permit2 nonce only once (the chain lookup
reads EIP-3009's nonces only).

**Outbound HTTP** (`cse_http`: the facilitator, chain nodes, signers, the buyer clients) runs on httpc profiles of its
own. One httpc profile tops out near 7,000 requests a second however fast the server, and an x402 order is two
facilitator calls, so calls are spread over several, each caller on one:

| Setting (app env `cse`) | What | Default |
|---|---|---|
| `http_profiles` | httpc profiles the calls are spread over | 8 |
| `http_max_sessions` | connections per host and profile, each kept alive, never pipelined | 256 |
| `http_keep_alive_timeout_ms` | how long an idle connection is kept | 60000 |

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

**A batch-settlement run** (`tools/x402-testnet-batch`): an eSE seller and an eSE buyer in one VM, x402.org's
facilitator, Base Sepolia. The buyer deposits once, buys `COUNT` (100) times with vouchers, then the seller claims
them in one claim and sweeps the claimed amount to `PAY_TO`.
- **The buyer's signer** (`SIGNER_*`, as above) signs the deposit (EIP-3009 `ReceiveWithAuthorization` to the deposit
  collector) and each voucher (EIP-712 `Voucher` of the `x402 Batch Settlement` domain).
- **The seller's receiver authorizer** (`AUTH_SIGNER_*`, by default the same signer and account) signs the claim
  batch (EIP-712 `ClaimBatch`): x402.org's facilitator has no authorizer of its own.
- **The signer must sign those typed data.** eagent's `eagent-signer` does, on a test network and at the
  x402BatchSettlement contract only. It signs the deposit as one transfer, within its limits, so `--max-per-payment`
  must reach `DEPOSIT`; with `--payee`, list the deposit collector. Vouchers and claim batches are signed as well, and
  a channel refund counts against its limits (eagent's `docs/commerce-testnet.md`, "x402 batch-settlement").
- `DRY=1 tools/x402-testnet-batch` runs the same against the test stand-ins, with no network and no key
  (compiled from `test/` by the script).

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
| `GET /admin/sales?after=<seq>&limit=<n>` | the sales feed: sales and paid refunds after `seq`, in order (`limit` 100 by default, at most 1000): `{"entries", "next"}` |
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

## The test console

`tools/test-console` starts a whole commerce node on stand-ins and a web page to try it from a browser. The stand-ins
are the test facilitator, a test EIP-3009 signer and a typed-data signer: no network, no key, no money.

```sh
rebar3 compile && tools/test-console                  # prints http://127.0.0.1:8460/console#token=...
BIND=0.0.0.0 PORT=8460 tools/test-console             # reachable from the network (the token still needed)
```

The node sells three sample products, with x402's `exact`, `upto` and batch-settlement on, and has fair drops,
channels and a buyer's wallets. The page (`cse_console`, `priv/console/index.html`) lets a tester:
- **add products** and restock them, and see each product's stock: free, held, sold;
- **buy as a named buyer.** `exact` pays one EIP-3009 payment, with the test signer's mode chosen per purchase:
  `bad` (refused by the facilitator), `tamper` (caught by the wallet), `lost_once` (an unanswered settlement,
  reconciled), `lost`, `down`. `batch` pays through the buyer's channel: a deposit, then vouchers. `upto` signs a
  Permit2 ceiling, and as many as can be held are sold. `A2A` sends the order in an agent's message, its x402 payment
  in the task. `ACP`, `UCP` and `MPP` (by `evm` or `stripe`) are bought by eagent's own agent-side clients over HTTP,
  when eagent's commerce is on the node (`COMMERCE_EBIN`, or `~/eagent/_build/test/lib/commerce` by default);
- **open fair drops and enter them.** With an entry fee, entering is an x402 payment. Then see the draw, the winners'
  claims and the losers refused;
- **claim and sweep the channels now,** and simulate a buyer's withdrawal request. The seller's and the buyers'
  ledgers are shown;
- **act as the operator,** through the node's own `/admin` API with its admin token: change a price, post the
  warehouse's stock events (each once by its reference) and read the stock report, look up an order, list the orders
  whose payment's outcome is unknown and reconcile one, mark a refund paid by hand, read the metrics;
- **make rare failures on purpose.** "Paid, not delivered": an order is held, its holds expire at the sellers
  (`cse_sales:expire_holds/1`), then its payment arrives, so a refund is owed and the desk's refunder pays it back.
  That works for an exact payment, or on a channel, refunded from its escrow. Unknown outcomes come from the signer
  modes `lost_once` (reconciled by itself) and `lost` (left to the operator);
- **see the refunds, the sales feed and the desk's counters;**
- **see every exchange** the node serves while the console is on, whoever sent it: the console's purchases, eagent's
  clients, an outside agent. They're listed newest first, each with where it came from, and the request and answer
  with the x402 headers (`PAYMENT-REQUIRED`, `PAYMENT-SIGNATURE`, `PAYMENT-RESPONSE`) decoded.
- **sell from two nodes** (`NODES=2`, needs epmd): a second node is started and sells with this one (`sales_nodes`).
  Product `shared` has a slice of 3 on each: six orders here sell all six, three of them held and sold at the peer,
  and the seventh is sold out. The **Nodes** panel shows each node's slices. Every other product is listed on the
  peer too, with no slice of its own, so a batch-settlement channel the peer owns sells from this node's stock. Each
  channel row shows its owner node, and a simulated withdrawal is made there. On these stand-ins, which read no chain,
  it shows at the buyer's next order.

The console is off on any node that does not start it: `/console` then answers 404. Its API (`/console/api/...`)
needs its token in `x-console-token`. It pays with the signers it is given, so it belongs on a test node only.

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
| `channels` | pay with x402's batch-settlement when a seller offers it, preferred over exact: `#{deposit, max_deposit, max_withdraw_delay_s}` (below); the signer must be `cse_signer_typed` | none: exact only |

**A payment:**
1. The rules come first (`cse_wallet:check/3`, a pure function: `over_per_payment`, `over_budget`,
   `network_not_allowed`, `asset_not_allowed`, `payee_not_allowed`, `unsupported_scheme`).
2. Then the approval, when one is needed.
3. Then the amount is reserved from the period's budget, one payment at a time, whatever runs at once.
4. Then the signer signs. A signature for another amount, payee or network than the one accepted is refused.
5. The payment is then committed (settled) or refunded (not settled). A payment whose answer was lost stays spent:
   send it again unchanged (`pending`), and the seller answers with its first outcome.

With a durable `store_dir`, the spending is kept (`wallet-spent.dets`). Open the policies again at start.

**Paying through a channel** (batch-settlement, `cse_buyer_channels`): one channel per seller (payee, receiver
authorizer, token, network) and buyer.
- **The first payment opens it:** a deposit of at least `deposit` (and the seller's `minDeposit`) into the escrow, with
  the first voucher. The deposit is an EIP-3009 ReceiveWithAuthorization to the deposit collector, its nonce bound to
  the channel. Every next payment is a voucher, a cumulative ceiling one price higher, with no transfer. When the
  deposit is used up, the next payment tops it up.
- **Limits:** no deposit above `max_deposit`, and no seller whose withdraw delay (how long the deposit stays locked)
  is above `max_withdraw_delay_s` (default 86400). The budget counts each payment's price, as for exact; the deposit
  is the buyer's own money in escrow, which a timed withdrawal takes back.
- **Signing:** the typed-data signer signs the deposit and each voucher; the key stays in it. The channel id (an EIP-712
  hash of the channel's config, as the contract's `getChannelId` gives it) and the deposit nonce are computed here,
  with Keccak-256 (`cse_keccak`).
- **Outcomes:** paid, the channel's charge is the voucher's ceiling. Refused, it stays, and that voucher is forgotten.
  Unknown, the charge moves to the ceiling: a ceiling the seller may hold is never signed again, because the seller
  would answer it with the earlier sale.
- **The seller's corrective 402** (its state of the channel) is adopted when it says less than the buyer's ledger, or
  when it shows a voucher this buyer signed at that ceiling, and the payment is made once more. A seller can never
  make the buyer sign for more than it owes.
- Payments on one channel go one at a time. With `store_dir` the ledger is kept (`buyer-channels.dets`): a channel
  lost from it is never reused, and the next payment opens a new one.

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

**x402 exact against batch-settlement** (`tools/bench_sales.sh batch`; a facilitator over HTTP in the same VM, 8 httpc
profiles, 16 sellers, load average 16 to 20):

| Buyers, facilitator delay | exact: orders a second, p50 | batch vouchers: orders a second, p50 |
|---|---|---|
| 100, 50 ms | 892, 103 ms | 1,612, 51 ms |
| 1,000, 50 ms | 3,793, 199 ms | 3,281, 222 ms |
| 1,000, 0 ms | 4,390, 143 ms | 3,604, 213 ms |

A voucher waits on one facilitator call where exact waits on two, so with few buyers it takes half the time. At a
peak the node is CPU-bound, facilitator or not, and a voucher does a little more work than an exact order (its
channel's lock and ledger, a larger payload). Checking vouchers locally would shorten each order by the one call that
is left, not raise what a node sells a second.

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
