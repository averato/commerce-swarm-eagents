#!/usr/bin/env bash
# The sales desk under load (test/cse_sales_bench.erl): each run's result, with when, which
# commit, uncommitted changes or not, OTP, the machine's cores and its load average (other work
# on the machine moves the figures), in docs/results/bench_sales.jsonl.
#
#   tools/bench_sales.sh                       throughput, drop, slow_pay
#   tools/bench_sales.sh throughput drop       some of them
#   tools/bench_sales.sh facilitator           x402 with a facilitator over HTTP (50 ms): 1 httpc profile, 8
#   tools/bench_sales.sh batch                 the same, x402 exact against batch-settlement vouchers
#                                              (served by Cowboy when it is on the path: ERL_LIBS)
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
rebar3 as test compile >/dev/null
ERL=(erl -noshell +P 4000000 -pa _build/test/lib/cse/ebin -pa _build/test/lib/cse/test -pa _build/test/lib/ese/ebin -pa _build/test/checkouts/ese/ebin
     -eval 'cse_sales_bench:main(init:get_plain_arguments()), halt().' -extra)
# one VM per case: a case run after another in the same VM inherits its garbage
OUT=""
for S in ${@:-throughput drop slow_pay}; do
    for N in $(seq 1 "$("${ERL[@]}" "$S")"); do
        OUT+=$("${ERL[@]}" "$S" "$N")$'\n'
    done
done
python3 - "$OUT" <<'PY'
import json, os, subprocess, sys, datetime
sh = lambda *c: subprocess.run(c, capture_output=True, text=True).stdout.strip()
stamp = {"utc": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
         "commit": sh("git", "rev-parse", "--short", "HEAD"),
         "uncommitted_changes": bool(sh("git", "status", "--porcelain", "--untracked-files=no")),
         "otp": sh("erl", "-noshell", "-eval", "io:format(\"~s\", [erlang:system_info(otp_release)]), halt()."),
         "cores": os.cpu_count(), "load_avg_1m": round(os.getloadavg()[0], 2)}
with open("docs/results/bench_sales.jsonl", "a") as f:
    for line in sys.argv[1].splitlines():
        if line.startswith("{"):
            r = json.loads(line)
            f.write(json.dumps({**stamp, **r}) + "\n")
            lat = r.get("latency_ok_us") or {}
            print(f"{r['scenario'] + ('/' + str(r.get('backend')) if r.get('durable') else ''):15} sellers={r['sellers']:<3} clients={r['clients']:<6} orders={r['orders']:<7} "
                  f"{r['orders_per_s']:>8}/s  sold={r['sold']:<7} busy={r['busy']:<6} sold_out={r['sold_out']:<7} "
                  f"ok p50/p99 us={lat.get('p50')}/{lat.get('p99')}  oversold={r['oversold']}"
                  + (f"  sold out after {r['sold_out_after_s']} s, sold-out p99 {r['latency_sold_out_us']['p99']} us"
                     if r['scenario'] == 'drop' else "")
                  + (f"  busy p99 {(r.get('latency_busy_us') or {}).get('p99')} us" if r['scenario'] == 'slow_pay' else "")
                  + (f"  {r['profiles']} httpc profile(s), {r['server']}, {r.get('scheme', 'exact')}" if r['scenario'] == 'facilitator' else ""))
PY
