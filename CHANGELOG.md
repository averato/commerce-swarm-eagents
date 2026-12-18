# Changelog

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
