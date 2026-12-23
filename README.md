# commerce-swarm-eagents

**Commerce as a domain of [eSE](https://github.com/quanterall/eagent-swarm-engine), the eagent Swarm Engine:** the
server of a company whose orders arrive in peaks (a product drop, a sale, agents buying for their owners), and the
buying side too.

eSE is domain-agnostic: it knows entities, their owners, managers, rules and a clock, never what an entity is. Here a
product's sellers are eSE entities, as satellites are in
[satellite-swarm-eagents](https://github.com/quanterall/satellite-swarm-eagents). This code was part of eSE 0.4.0
and has its own repository since eSE 0.5.0, as the `cse` application, its modules `cse_*`.

## Selling at a peak

```
 buyers, agents ─▶ cse_x402 (x402 v2) ─┐
 A2A agents ─────▶ cse_a2a (A2A + x402)┤                 ┌─▶ seller kb-1  ┐
                  your checkout ───────┼─▶ cse_sales ────┼─▶ seller kb-2  ├─ owners + Safety Validator
                                       │   the desk      ├─▶ ...          │  (no overselling, price floor)
                       429 Retry-After ◀ admission,      └─▶ seller kb-N  ┘  cluster manager: the product's totals
                                         quota, routing                      eagent owner per seller (optional)
```

- **Sellers:** a product's stock is split over N sellers, each an eSE entity spread over the partitions, so a peak
  never waits on one process. Each one's rules hold whatever is asked of it:
  - no stock sold that is not there;
  - only at its own current price;
  - a bounded number of unpaid holds;
  - prices within a floor, a ceiling and a largest step.
- **The desk** (`cse_sales:buy/2`) runs each order in the caller's own process:
  1. admission (in flight, per-buyer rate): a peak is shed at the door with a retry time, never queued;
  2. the buyer's quota;
  3. holds on the seller the order hashes to and the next ones, gathered from several when needed;
  4. payment;
  5. confirm or release.

  An order id gives one outcome, and nothing is charged twice. A sold-out product is answered without asking
  any seller.
- **A2A:** `cse_a2a` makes the desk an A2A agent whose skills are the products. A purchase is a task, paid with the
  A2A x402 extension (`x402.payment.required`, then `x402.payment.payload`, then `x402.payment.receipts`), for A2A
  1.0 clients (eagent's instances) and 0.3 ones.
- **ACP, UCP and MPP:** with eagent's commerce on the node, the desk serves OpenAI and Stripe's Agentic Commerce
  Protocol, the Universal Commerce Protocol (with AP2 mandates) and the Machine Payments Protocol on the same desk
  (`cse_commerce`).
- **Buying too:** a node can be the buyer. Any of its entities pays within its wallet (`cse_wallet`: limits per
  payment and period, networks, payees, an approver), signed by an external signer (`cse_signer`; nothing here holds a key),
  over x402 (`cse_x402_client`) or A2A (`cse_a2a_client`).
- **x402:** `cse_x402` sells to agents and wallets in x402 v2's own exchange (402 + `PAYMENT-REQUIRED`, then
  `PAYMENT-SIGNATURE`, then 201 + `PAYMENT-RESPONSE`), with a facilitator verifying and settling. eagent's purchasing
  agent and wallet proxy (eagent's `docs/examples/x402`) buy from it as they do from eagent's example shop. A product
  is sold over the protocols its `protocols` lists (`x402`, `direct`).

```erlang
application:set_env(ese, entity, cse_sales_entity),
application:set_env(ese, safety_rules, cse_sales_rules),
application:set_env(cse, x402, #{pay_to => <<"0x…">>, facilitator => {http, <<"https://…">>}}),
{ok, _} = ese_sup:start_link(),
{ok, _} = cse_sales:start_link(#{max_in_flight => 20000, buyer_rate_per_s => 5}),
{ok, _} = ese_run:start_clock(#{run_id => <<"shop">>, mode => realtime, step_ns => 1_000_000_000}),
ok = ese_clock:run(),
{ok, _} = cse_sales:add_product(#{product => <<"kb">>, name => <<"Keyboard">>, stock => 10000,
                                  price => 25_000_000, sellers => 32, max_per_buyer => 2, protocols => [x402]}),
{ok, _} = cse_x402_httpd:start(#{port => 8401}).
```

[docs/guide.md](docs/guide.md#selling-at-a-peak) has the settings and what each part decides.


## Settings

Commerce's own settings are in app env **`cse`**: `sales`, `sales_nodes`, `x402`, `commerce`, `wallet_scope`,
`wallet_nodes`, `admin_token`, `metrics_token`. The engine's (`entity`, `safety_rules`, `partitions`, `store_dir`,
`restore_on_start`, …) stay in app env `ese`, as [eSE's guide](https://github.com/quanterall/eagent-swarm-engine/blob/main/docs/guide.md) lists them.

## Running the tests

Erlang/OTP 27 and rebar3. eSE is fetched as a dependency (its GitHub tag).

```sh
rebar3 compile
rebar3 eunit           # the tests (the cluster tests need epmd: epmd -daemon)
rebar3 xref            # calls to functions that do not exist (eagent's and Cowboy's modules ignored)
rebar3 dialyzer        # types
tools/bench_sales.sh   # the sales desk under load; tools/bench_http.sh through HTTP (results in docs/results)
rebar3 compile && tools/test-console           # a test node with a web console (docs/guide.md, "The test console")
```

CI (`.github/workflows/ci.yml`) runs compile, xref, dialyzer and the tests on every push and pull request.

## Licence

Apache-2.0, Copyright 2026 Averato. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
