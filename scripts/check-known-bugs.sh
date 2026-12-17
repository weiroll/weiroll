#!/usr/bin/env bash
# Asserts that every test in test/formal/KnownBugs.t.sol still FAILS.
#
# Each KnownBugs test states the spec-correct behaviour for a bug documented in
# docs/formal/SPEC.md §8. A test that starts passing means the behaviour changed (for example a fix
# landed): move that test into the main suite and update SPEC.md / REPORT.md, then re-run.
set -euo pipefail

cd "$(dirname "$0")/.."

out="$(mktemp)"
trap 'rm -f "$out"' EXIT

# forge exits non-zero when tests fail, which is the expected outcome here.
FOUNDRY_PROFILE=knownbugs forge test --match-contract '^KnownBugs$' --json > "$out" || true

python3 - "$out" <<'EOF'
import json, sys
raw = open(sys.argv[1]).read()
data = json.loads(raw[raw.index("{"):])
results = {}
for suite, body in data.items():
    if suite.endswith(":KnownBugs"):
        for name, r in body["test_results"].items():
            results[name.split("(")[0]] = r["status"]
if not results:
    sys.exit("no KnownBugs results found (did the build fail?)")
passing = sorted(n for n, s in results.items() if s == "Success")
for n in sorted(results):
    print(f"  {'UNEXPECTED PASS' if n in passing else 'fails (expected)':<16} {n}")
if passing:
    sys.exit(f"\n{len(passing)} known-bug test(s) now pass; a bug may be fixed. Update KnownBugs/SPEC/REPORT.")
print(f"\nAll {len(results)} known-bug tests still fail, as documented.")
EOF
