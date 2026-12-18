#!/usr/bin/env bash
# The sales desk through its HTTP front (test/cse_http_bench.erl): a seller VM and a separate
# client VM; each result, with its commit, the machine's cores and load, appended to
# docs/results/bench_http.jsonl.
#
#   tools/bench_http.sh                 inets, 100 and 500 connections
#   FRONTS="inets cowboy" COWBOY_LIBS="<dir with cowboy, cowlib, ranch>" tools/bench_http.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
rebar3 as test compile >/dev/null
E=(-pa _build/test/lib/cse/ebin -pa _build/test/lib/cse/test -pa _build/test/lib/ese/ebin -pa _build/test/checkouts/ese/ebin)
for L in cowboy cowlib ranch; do [ -n "${COWBOY_LIBS:-}" ] && E+=(-pa "$COWBOY_LIBS/$L/ebin"); done
PORT=${PORT:-8441}
OUT=""
for FRONT in ${FRONTS:-inets}; do
    LOG=$(mktemp)
    erl -noshell +P 4000000 "${E[@]}" -s cse_http_bench server "$PORT" 32 "$FRONT" > "$LOG" 2>&1 &
    SRV=$!
    for _ in $(seq 1 50); do grep -q up "$LOG" && break; sleep 0.2; done
    for C in ${CONNS:-100 500}; do
        R=$(erl -noshell "${E[@]}" -s cse_http_bench client "$PORT" "$C" "${ORDERS:-50000}" -s init stop | tail -1)
        OUT+="${R%\}},\"front\":\"$FRONT\"}"$'\n'
    done
    kill "$SRV"; wait "$SRV" 2>/dev/null || true; rm -f "$LOG"
done
python3 - "$OUT" <<'PY'
import json, os, subprocess, sys, datetime
sh = lambda *c: subprocess.run(c, capture_output=True, text=True).stdout.strip()
stamp = {"utc": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
         "commit": sh("git", "rev-parse", "--short", "HEAD"),
         "uncommitted_changes": bool(sh("git", "status", "--porcelain", "--untracked-files=no")),
         "cores": os.cpu_count(), "load_avg_1m": round(os.getloadavg()[0], 2)}
with open("docs/results/bench_http.jsonl", "a") as f:
    for line in sys.argv[1].splitlines():
        if line.startswith("{"):
            r = json.loads(line)
            f.write(json.dumps({**stamp, **r}) + "\n")
            l = r["latency_us"]
            print(f"{r['front']:7} conns={r['conns']:<4} {r['orders_per_s']:>7}/s  status={r['status']}  "
                  f"p50/p99 us={l['p50']}/{l['p99']}")
PY
