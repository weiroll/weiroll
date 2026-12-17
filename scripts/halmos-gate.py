#!/usr/bin/env python3
"""Gate on Halmos --json-output results.

    halmos-gate.py prove      RESULTS.json   every check passed AND no path was cut by the loop bound
    halmos-gate.py knownbugs  RESULTS.json   every check still FAILS with a counterexample
                                             (for tracking future known bugs; unused while none are open)

Halmos reports a check as [PASS] even when the loop bound cut some paths ("paths have not been
fully explored"); such a check is not a proof, so `prove` treats num_bounded_loops > 0 as failure.
"""
import json
import sys


def main() -> int:
    mode, path = sys.argv[1], sys.argv[2]
    try:
        data = json.load(open(path))
    except (OSError, ValueError) as e:
        print(f"cannot read Halmos results {path}: {e} (did halmos fail before writing them?)")
        return 1
    rows = [(suite.split(":")[-1], r) for suite, rs in data.get("test_results", {}).items() for r in rs]
    if not rows:
        print("no Halmos results found (build failure or nothing matched)")
        return 1

    bad = []
    for contract, r in rows:
        name = f"{contract}.{r['name']}"
        passed = r["exitcode"] == 0
        cut = r.get("num_bounded_loops", 0) > 0
        paths = r["num_paths"][0] if r.get("num_paths") else "?"
        secs = r["time"][0] if r.get("time") else 0.0
        if mode == "prove":
            ok = passed and not cut
            status = "proved" if ok else ("PATHS CUT" if passed else "FAILED")
        elif mode == "knownbugs":
            ok = (not passed) and r.get("num_models", 0) > 0
            status = "counterexample (expected)" if ok else ("UNEXPECTED PASS" if passed else "error, no model")
        else:
            raise SystemExit(f"unknown mode {mode}")
        print(f"  {status:<26} {name:<70} paths={paths:<6} {secs:8.2f}s")
        if not ok:
            bad.append(name)

    if bad:
        print(f"\n{len(bad)} check(s) did not meet the '{mode}' gate: {', '.join(bad)}")
        if mode == "knownbugs":
            print("A known bug may have been fixed: update the known-bug checks, SPEC.md and REPORT.md.")
        return 1
    print(f"\nAll {len(rows)} checks meet the '{mode}' gate.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
