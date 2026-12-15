#!/usr/bin/env bash
# Runs surrealdb-protocol's conformance scenarios through this SDK's driver
# (Conformance/Driver). Needs bun, and a surreal binary in SURREAL_BIN (or
# `surreal` on the PATH); the runner starts its own servers.
#
# Fails on a failure that Conformance/known-failures.txt doesn't list, and on
# a listed one that now passes, so the list stays accurate.
#
# SURREALDB_CONFORMANCE_CBOR2=1 has the driver offer cbor.2, as a client does
# by default.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
protocol="${SURREALDB_PROTOCOL_DIR:-$root/.build/surrealdb-protocol}"
report="${CONFORMANCE_REPORT:-$root/.build/conformance.json}"

if [[ ! -f "$protocol/conformance/runner/cli.ts" ]]; then
  "$root/scripts/fetch-surrealdb-protocol.sh"
fi

swift build --package-path "$root" --product SurrealConformanceDriver
driver="$(swift build --package-path "$root" --show-bin-path)/SurrealConformanceDriver"

# The runner starts every server with the experimental `files` capability.
# From SurrealDB 4.0 files need no flag and the server refuses to start when
# given it, so the runner starts such a server through a wrapper that drops it.
surreal="${SURREAL_BIN:-surreal}"
if ! grep -Eq '^[0-3]\.' <<<"$("$surreal" version 2>/dev/null)"; then
  export SURREAL_BIN="$root/.build/surreal-without-experimental"
  printf '#!/bin/sh\nunset SURREAL_CAPS_ALLOW_EXPERIMENTAL\nexec "%s" "$@"\n' "$surreal" > "$SURREAL_BIN"
  chmod +x "$SURREAL_BIN"
fi

rm -f "$report"
(
  cd "$protocol"
  bun install --frozen-lockfile
  # Exits non-zero on any failure; the report is checked below instead.
  bun conformance/runner/cli.ts --driver "$driver" --report "$report" || true
)

python3 -I - "$report" "$root/Conformance/known-failures.txt" <<'PY'
import json, os, sys

report, known_path = sys.argv[1], sys.argv[2]
offers_cbor2 = os.environ.get("SURREALDB_CONFORMANCE_CBOR2") == "1"
with open(report) as f:
    results = json.load(f)["results"]
known = set()
with open(known_path) as f:
    for line in f:
        line = line.split("#", 1)[0].strip()
        if line:
            transport, scenario, *only = line.split()
            if not only or (only == ["cbor.2"] and offers_cbor2):
                known.add((transport, scenario))

failed = {(r["transport"], r["scenario"]) for r in results if r["outcome"]["status"] == "fail"}
passed = {(r["transport"], r["scenario"]) for r in results if r["outcome"]["status"] == "pass"}
counts = {}
for r in results:
    counts[r["outcome"]["status"]] = counts.get(r["outcome"]["status"], 0) + 1
print("conformance:", ", ".join(f"{n} {s}" for s, n in sorted(counts.items())))

new = sorted(failed - known)
fixed = sorted(known & passed)
for transport, scenario in new:
    print(f"new failure: {transport} {scenario}")
for transport, scenario in fixed:
    print(f"now passes, remove it from Conformance/known-failures.txt: {transport} {scenario}")
sys.exit(1 if new or fixed else 0)
PY
