# Changelog

## Unreleased

## 0.3.0 (2026-12-23)

**A test console, and a fix for selling from several nodes.** A test node on stand-ins (no network, key or money)
comes with a web page to try every function from a browser: purchases over each x402 scheme, A2A, ACP, UCP and MPP;
fair drops; channels; the operator's API; failures and refunds on purpose; and two nodes selling together. Building the
two-node mode found a bug: once a node's own slice was sold, buyers there were told "sold out" while a peer still had
stock.

### Fixed

- **Sold out at one node, while a peer had stock.** With several nodes (`sales_nodes`), the x402 front's 402, the A2A
  task, the catalog's `in_stock` and a commerce quote looked only at this node's slice. So a buyer was told "sold out"
  once that slice was gone, though `cse_sales:buy/2` would have sold from a peer's. They now ask
  `cse_sales:available/1` (this node's slice, or a peer that has not said it has none).

### The test console

`tools/test-console` (after `rebar3 compile`), `cse_console`, `priv/console/index.html`. It is off unless started
(`/console` answers 404) and token-protected.

- **Products and purchases** as named buyers over x402's `exact` (with the signer's failure modes), batch-settlement
  and `upto`.
- **A2A and the agent protocols:** buy over A2A (the buyer's wallet paying the task's x402 requirement), and over ACP,
  UCP and MPP (`evm`, `stripe`) through eagent's own clients when its commerce is on the node (`COMMERCE_EBIN`).
- **Fair drops,** with or without an entry fee.
- **Channels:** claims, sweeps, a simulated withdrawal.
- **The operator's API from the page,** through `/admin` with the node's admin token: prices, the warehouse's stock
  events and the stock report, an order, unknown outcomes and their reconciliation, refunds marked paid, the metrics.
- **Failures on purpose:** "paid, not delivered" lets an order's holds expire at the sellers, then pays it, so a refund
  is owed and paid back, for an exact payment or on a channel.
- **Several nodes:** `NODES=2` starts a second node selling with the first. The Nodes panel shows each node's slices;
  channels show their owner node, and a simulated withdrawal is made there.
- **Every exchange the node serves** while the console is on, whoever sent it, with where it came from and the x402
  headers decoded (`cse_console:observe/2`, from the HTTP front). Also: refunds, the sales feed and the counters.
- **New functions** for it: `cse_sales:expire_holds/1`, `cse_drop:drops/0`, `cse_buyer_channels:channels/0`.
- **The tools compile their own stand-ins** from `test/`: `tools/test-console` and `tools/x402-testnet-batch`
  (`DRY=1`) run on the default build.

### Dependencies

- **On eSE 0.7.0** (was 0.5.0, `rebar.config`). 0.6.0 and 0.7.0 changed only what a domain may choose (its own model,
  incident texts, model-budget levels, monitor settings). cse's managers are all at the `cluster` level, whose defaults
  are kept, so cse needs no setting for them.
- **Tested with eagent's commerce from its current main** (ACP, UCP, MPP: `cse_commerce_test` with
  `ESE_COMMERCE_EBIN`). The 54 tests, xref and dialyzer pass.

## 0.2.0 (2026-12-23)

**Selling in batches, and selling safely at a peak.** The desk now sells over x402's batch-settlement: a buyer
deposits once and pays each order with a signed voucher, which the seller claims in batches. The buyer's side is
included, so eSE can pay through a channel too. This release also adds x402's `upto` scheme, a facilitator connection
pool that sells up to twice the x402 orders a second, durable drops with entry fees, a sales feed for the books
elsewhere, and a fix for a wallet budget that could be spent twice while nodes connect.

### Selling at a peak

- **Outbound HTTP on a pool of its own** (`cse_http`): facilitators, chain nodes, signers and the buyer clients now
  go through it.
  - **The limit was httpc itself:** one httpc profile tops out near 7,000 requests a second however fast the server,
    its manager being one process. An x402 order is two facilitator calls, so that capped a node near 3,500 orders a
    second.
  - **The fix:** calls are spread over `http_profiles` profiles (default 8, app env `cse`), each caller on one, its
    connections reused, never pipelined.
  - **Measured** with a facilitator answering in 50 ms (`tools/bench_sales.sh facilitator`, 1,000 buyers, every order
    sold, none oversold): 6,200 orders a second against 2,900 with one profile, median 103 ms (the two calls' floor)
    against 343 ms, on a machine at load 8; 4,500 against 2,700 at load 12.
- **x402's `upto` scheme** (`schemes => [exact, upto]`, `upto_facilitator_address`): the buyer signs a ceiling
  (Permit2), and the desk sells as many as it can hold, at least one, and settles for those only. An order for up to 5
  with 3 left buys and pays for 3. The desk's side is open to any protocol: an order with `up_to => true`.

### Drops

- **Durable drops:** with `store_dir`, a drop, its entries, its draw and its claims are kept on disk before they are
  answered (`drops.dets`, `drop-entries.dets`) and loaded at start. A draw that fell due while `cse_drop` was down is
  held when it starts. An entry let in at the window's last instant and written after the draw is made `lost`, as
  `gate/3` already treated it.
- **Drop entry fees** (`entry_fee`, `refund_losers`): a drop's entries can cost a fee, paid over x402 at
  `POST /drops/<id>/entries`, so a bot's thousand addresses cost a thousand fees. The entry is the payer the
  facilitator proves, so it also shows control of the address. Nothing is charged to a buyer already in or outside the
  window. A settlement that gets no answer is asked about when the same payment comes again. With `refund_losers`,
  every loser's fee is paid back after the draw through the desk's refunds (`cse_sales:owe_refund/2`), as is a fee
  paid as the window closed.

### The books

- **The sales feed** (`GET /admin/sales?after=<seq>&limit=<n>`, `cse_sales:sales_feed/2`): what the desk sold and
  refunded, in order, for the books elsewhere. A `sale` is each order paid, as paid; a `refund` is each refund paid,
  for the quantity not delivered. Each entry has `seq`, `kind`, `order`, `product`, `qty`, `price`, `total`,
  `currency`, `decimals`, `buyer`, `protocol`, `receipt` and `at`. `seq` is never given twice, also across restarts
  with a durable store. Entries are kept `feed_ttl_s` (30 days).
- **What an order was sold over** is now kept with it (`protocol`: `x402`, `a2a`, `acp`, `ucp`, `mpp`, `direct`).
- **The HTTP fronts pass the query string** to the operators' API (`qs` in the request).

### x402's batch-settlement, selling

- **x402's batch-settlement, phase 1** (`cse_channels`, `schemes => [exact, batch]`). A buyer deposits once into
  escrow and pays each order with a voucher, which the desk sells on with no transfer. The facilitator verifies every
  voucher and settles deposits. Each channel's ledger is kept durably (`channels.dets`). Vouchers are claimed in
  batches (on a timer, past an amount, at once on a withdraw request) and the claimed amount is swept to `pay_to`.
  The receiver authorizer is the facilitator, or the seller through a typed-data signer that signs each claim batch.
  Refunds through the channel, several nodes on one channel and local voucher checks are later phases.
- **Batch-settlement, phase 2.** An order not delivered is paid back from its channel's escrow (x402's refund action,
  the charge claimed first). When what is left of the deposit does not cover it, the refund is paid by the seller's
  `refund_signer`. A refund whose answer was lost is never resent: it is taken as paid once the channel's nonce moves
  past it, and until then no other refund goes out on that channel. With `sales_nodes`, each channel's orders are
  decided on one owner node (the channel id hashed over the nodes), and the others forward to it.
- **A quiet batch-settlement buyer's withdrawal is caught** (with `chain_rpc`). Channels that owe unclaimed vouchers are
  read on the chain every `batch_watch_s` (the escrow's `pendingWithdrawals`, `cse_chain:pending_withdrawal/3`), and a
  pending withdrawal makes their claim urgent. Before, a withdrawal was seen only in the buyer's next order.
- **Benchmark: x402 exact against batch-settlement** (`tools/bench_sales.sh batch`). With 100 buyers, a voucher's
  median is 51 ms against exact's 103 ms (one facilitator call instead of two). With 1,000 buyers the node is
  CPU-bound either way: 3,300 to 3,800 orders a second.
- **Local voucher checks (batch-settlement phase 3) dropped:** measured not to raise throughput.

### x402's batch-settlement, buying

- **Buying over batch-settlement** (`cse_wallet` policy `channels`, `cse_buyer_channels`, `cse_keccak`). A wallet pays a
  seller that offers batch-settlement through a channel, preferring it over exact:
  - a deposit (EIP-3009 to the deposit collector) with the first voucher, then vouchers only, topped up when spent;
  - each signed by the typed-data signer (`cse_signer_typed:sign_typed/2`);
  - the channel id and deposit nonce computed with Keccak-256 (checked against the contract's `getChannelId` on Base
    Sepolia);
  - a ceiling never signed twice;
  - the seller's corrective 402 adopted only when it is less than the ledger or shows the buyer's own voucher.
- **`tools/x402-testnet-batch`**: batch-settlement on Base Sepolia, with an eSE seller and buyer in one VM. One
  deposit, `COUNT` vouchers, one claim and a sweep, signed by typed-data signers. `DRY=1` runs it against the test
  stand-ins.

### Fixes

- **Fix: one wallet leader when nodes connect** (`wallet_scope => cluster`). A wallet could take the leader's global
  name before `global` had synced with a node that had just connected. Both nodes then led for a moment, each
  approving payments against its own copy of the budget, so a buyer paying from both could spend up to twice it. A
  wallet now leads only after `global:sync()`. The cluster test, which failed 4 runs out of 4, passes 6 out of 6. A
  real network partition still elects a leader on each side, as documented.

## 0.1.0

**The commerce domain, out of eSE into its own repository** (it was in eSE 0.4.0; eSE 0.5.0 is domain-agnostic).
Everything eSE 0.4.0's CHANGELOG lists for selling and buying is here, unchanged in behaviour:
- sellers (`cse_sales_entity`, `cse_sales_rules`) and the sales desk (`cse_sales`), drops (`cse_drop`), the
  operators' API and metrics (`cse_admin`);
- x402 (`cse_x402`, the client, the inets and Cowboy fronts), A2A (`cse_a2a`, `cse_a2a_client`), the ACP, UCP and
  MPP shops through eagent's commerce (`cse_commerce`, `cse_shop_*`);
- buyers' wallets (`cse_wallet`), signers (`cse_signer`, `cse_signer_http`, `cse_signer_typed`), and the chain's
  reconciliation of unsettled orders (`cse_chain`).

**What changed in the move:**
- **Modules:** `ese_*` → `cse_*`, and so are their tables and registered names.
- **Settings:** app env `ese` → `cse` for commerce's own settings.
- **The engine's API only:** it reads a manager's epoch with `ese_mgr:epoch/1` (new in eSE 0.5.0).
- **Tests:** the 43 tests pass against eSE 0.5.0.
