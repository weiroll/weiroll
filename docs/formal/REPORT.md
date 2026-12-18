# Weiroll VM: formal verification report

2026-12-17 · code under test: `weiroll/weiroll` @ `98d6a5c` (upstream; no fork), **plus the fixes for
B1–B4 and H1** on branch `fix-vm-bugs`

Specification: [`SPEC.md`](SPEC.md).

## 1. Summary

- **Four real bugs found, all now fixed** in `src/`. Each minimal reproduction is kept as a
  regression test (§5):
  - **B1 (high).** Extended commands were broken.
  - **B2 (medium).** An out-of-range dynamic output index wrote outside the state array.
  - **B3 (medium-low).** Revert data that is not an `Error(string)` was mis-decoded. A target could force a MemoryOOG that burned all forwarded gas.
  - **B4 (low).** `command_index` was always 0.
- **Halmos proves** input building, output writing, out-of-range handling and single-command
  decoding/dispatch equal to the spec for all inputs within stated bounds (§3). It also proves the
  regression properties for B1, B2 and B4, which produced counterexamples before the fix.
- **Mutation testing** shows the proofs aren't vacuous: all 7 planted bugs are caught. One was
  caught only after adding a check for a gap the mutation run exposed (§3.4).
- **Differential fuzzing** against an assembly-free reference model ran 100,000 runs per property
  with no mismatches (§4). Since the fixes, it has had no exclusions: extended commands,
  out-of-range outputs, and exact error data are all compared.

## 2. Toolchain

| Tool | Version |
|---|---|
| forge | 1.6.0-nightly, commit `5e88010a83d1b87b8f4d13058e42a2949d3e9dc0` (pinned in CI as `nightly-5e88010…`) |
| solc | 0.8.13 |
| Compiler settings | `via_ir = true`, `optimizer = true`, `optimizer_runs = 200` (unchanged from `foundry.toml`) |
| forge-std | v1.15.0-6-g3e6d5cd |
| halmos | 0.3.3 (via `uv tool install --python 3.12 halmos==0.3.3`) |
| SMT | yices 2.6.4 (`yices-solver 2.6.4.post23`, the halmos default); z3 4.12.6 (bundled) |
| Halmos config | `halmos.toml`: `loop = 128`, `solver-timeout-assertion = 600000` ms |
| Machine for timings | macOS (Darwin 27.2), a single local machine; CI timings will differ |

## 3. What is proven (Halmos)

### 3.1 How the bounds work

Values, selectors and byte contents are fully symbolic. Halmos 0.3.3 has two relevant limitations:
- It cannot read memory at a symbolic offset (`NotConcreteError`). The production code indexes the
  state array with the index byte.
- It needs concrete allocation sizes.

So index bytes and lengths are symbolic and then **case-split** into concrete values, giving one
path per value. Within a bound, this covers **every** index layout and length. Path counts match the
enumeration exactly. For example, `static_n2_k3` has 2+4+8 = 14 paths, and `unalignedReverts` has
93 = the 97 lengths 0–96 minus the 4 multiples of 32. This confirms nothing was pruned.

Halmos 0.3.3 quirk: `--match-test` seems to prepend the `--function` prefix (`check_`), so a pattern
that starts with `check_` silently matches nothing. Use `--function check_stretch_` or a pattern
without the prefix.

A check counts as proven only if it passes **and** Halmos reports `num_bounded_loops == 0`.
`scripts/halmos-gate.py prove` enforces this in CI. Halmos marks a check `[PASS]` even when the loop
bound cut paths. With an initial `loop = 64`, three checks passed that way, and they are not counted.

Notation in the tables: `n` = number of state slots, `k` = number of arguments, `w` = size in 32-byte
words, `l` = length in bytes, `m` = number of state elements, `e` = element size in words.

### 3.2 Default suite: runs in CI on every push and PR (43 checks, 60 s of solving plus build)

| Property (SPEC ref) | Checks and bounds | Paths | Time |
|---|---|---|---|
| Static args equal sel ‖ referenced words, for **every** index layout (§4.2) | n1 k1 · n2 k≤3 · n3 k≤4 · n2 k≤6 · n4 k≤4 | 1 · 14 · 120 · 126 · 340 | 0.02–6.3 s |
| 32 static args, no END byte (max count) | `static_max32` | 1 | 0.16 s |
| Typed ABI oracle (= `abi.encodeWithSelector`) | `static_abiOracle` | 2 | 0.03 s |
| One dynamic arg between statics; symbolic tail of w words, copied verbatim | w ≤ 2, 4, 8 | 3, 5, 9 | ≤0.16 s |
| Two dynamic args, sizes independent, both orders and same slot | w ≤ 2, 4 each | 36, 100 | 0.7, 2.0 s |
| `bytes` of **every length** 0..l equals `abi.encodeWithSelector(sel, x, d)` | l ≤ 33, 65 | 34, 66 | 0.5, 1.6 s |
| USE_STATE equals `abi.encode(state)` as `bytes[]`, alone and mixed | m ≤ 3, e ≤ 2 words; mixed | 3–27; 4 | ≤0.6 s |
| Unaligned dynamic slot reverts; static slot of wrong length reverts | lengths 0..96 | 93, 96 | 1.4, 1.3 s |
| Out-of-range input slot reverts with Panic(0x32), any position 0–3, static or dynamic (slot fully symbolic) | n = 3 | 10 | 0.18 s |
| Static output: only slot s changes (other pointers and contents identical), new value = R | n ≤ 2, 4 | 18, 324 | 0.26, 11.8 s |
| Dynamic output: only slot s changes, new value = R[32:] | n ≤ 3, w ≤ 8 | 6, 15, 27 | ≤0.44 s |
| Dynamic output with a bad head word reverts; static output with \|R\| ≠ 32 reverts | \|R\| = 96; \|R\| 0..96 | 1, 96 | ≤1.3 s |
| Tuple output: slot s = w(\|R\|) ‖ R, nothing else changes | n 3, w ≤ 4 | 15 | 0.5 s |
| END_OF_ARGS output changes nothing (both paths) | | 4 | 0.08 s |
| USE_STATE output equals the decoded state | 2 elements | 6 | 4.7 s |
| Out-of-range static and tuple output slots revert (slot fully symbolic) | n = 3 | 2, 2 | ≤0.06 s |
| `buildInputs` memory safety: pre-existing memory unchanged, result inside newly allocated memory, FMP does not decrease (static, dynamic and state args together) | 1 layout, tail ≤ 3 words | 4 | 0.08 s |
| **VM** decoding and dispatch: symbolic selector, call type 0–2, **symbolic reserved flag bits**, up to k args from {static, dynamic, state}; `Echo` sees exactly the spec calldata; other slots unchanged | k ≤ 2, tail ≤ 1 · k ≤ 3, tail ≤ 2 | 39, 240 | 1.3, 9.8 s |
| **VM** value call: value from the first index byte, remaining bytes are the args, balance moves | symbolic value and arg | 3 | 0.07 s |
| **VM** `Error(string)` reason of symbolic content, length 1..40, propagates verbatim with the right target | | 40 | 1.0 s |
| **Regression (B2):** every out-of-range dynamic output slot reverts with Panic(0x32) (slot fully symbolic) | n = 1 | 2 | 0.03 s |
| **Regression (B1):** an extended command takes its args from the next word (symbolic selector and value) | | 1 | 0.03 s |
| **Regression (B4):** `command_index` of a failing second command is 1 | | 1 | 0.01 s |
| **VM** non-tuple output routing: the output byte sends static (`word`) and dynamic (`blob`, every length 0..32) returns to slot o; other slots unchanged | n = 4 | 520 | 19 s |

### 3.3 Stretch suite: weekly and manual (17 checks)

Bounds were raised until single checks took minutes. Times below were measured while two other
Halmos jobs were running, so they are upper bounds.

| Check | Paths | Time |
|---|---|---|
| static n4 k≤5 / n4 k≤6 / n2 k≤10 | 1365 / 5462 / 2046 | 46 s / **178 s** / 64 s |
| one dynamic arg, w ≤ 16 / 32 | 17 / 33 | 0.4 s / 0.8 s |
| two dynamic args, w ≤ 8 / 16 | 324 / 1156 | 7 s / 27 s |
| ABI oracle, every `bytes` length 0..128 | 129 | 2.3 s |
| whole state m4 e≤2 / m5 e≤2 | 81 / 243 | 1.9 s / 5.9 s |
| static output n6 | 4374 | **109 s** |
| dynamic output n4 w≤16 / w≤32 | 68 / 132 | 1.6 s / 3.3 s |
| tuple output n4 w≤16 | 68 | 1.5 s |
| VM decode k≤4 tail≤2 / k≤4 tail≤4 | 726 / 1452 | 33 s / 72 s |
| VM revert string length 1..128 | 128 | 2.6 s |

**What scales and what doesn't.** Data size is nearly free: tails of 32 words and `bytes` up to 128
bytes take seconds. Cost is driven by index-layout enumeration, which grows as roughly `n^k` paths.
Larger `n`/`k` (realistic scripts use up to 32 args and up to 127 slots) need an unbounded proof
(§7), not more Halmos time.

### 3.4 Non-vacuity: mutation testing

Each mutant changes one expression in a scratch copy of `src/`. The whole default Halmos suite is
then rerun. A mutant counts as killed if at least one check fails.

| Mutant | Change | Killed by |
|---|---|---|
| M1 | USE_STATE head offset `free` → `free + 32` (`CommandBuilder.sol:67`) | 7 checks (all `wholeState_*`, `decode_*`) |
| M2 | static arg writes the length word instead of the value (`:91`) | 16 checks (`static_*`, `dynamic1_*`, ABI oracles, `decode_*`, `valueCall`) |
| M3 | dynamic output length `- 32` → `- 31` (`:123`) | 3 (`outDynamic_*`) |
| M4 | tuple length word `+ 1` (`:156`) | 4 (`outTuple`, `decode_*`, `valueCall`) |
| M5 | head size `free += 32` → `+= 64` (`:50`) | 15 (all dynamic and state checks, `decode_*`, `revertString`) |
| M6 | output byte read from command byte 10 instead of 11 (`VM.sol:118`) | 1 (`check_outputRouting`), **added after this mutant first survived** |
| M7 | value-call index shift `<< 8` → `<< 16` (`VM.sol:95`) | 1 (`valueCall`) |

**M6 initially survived.** Every VM-level check stored its result through the tuple flag or
ignored it, so non-tuple output routing through the VM was only fuzzed. `check_outputRouting`
(520 paths, 19 s) closes that gap: static and dynamic outputs go to a symbolic slot, with every
`bytes` length 0..32. M7 is caught by a single check; a weekly stretch variant with more value-call
layouts would add margin.

## 4. What is only fuzzed (Foundry)

The reference model (`test/formal/ref/`) is assembly-free Solidity written from SPEC.md. The
reference itself is checked against the compiler's ABI encoder (`CommandBuilderAbi`), so the oracle
isn't trusted blindly. Default CI runs 1,000 runs per property. The `deep` profile runs 100,000; on the
fixed code, all 64 formal fuzz, unit and regression tests passed at that setting in 6.1 minutes on
this machine.

| Suite | What it covers beyond Halmos |
|---|---|
| `CommandBuilderDiff` | Production vs reference compared byte-for-byte, **including revert data**. Random states (0–10 slots) whose elements are words, valid tails, raw multiples of 32, or arbitrary lengths (0, 1, 31, 32, 33, 63, 64, 65, 96, 128, …); random index lists up to 32 args with garbage after END. **In-frame memory safety:** a snapshot of all pre-existing memory is diffed after each call, and only the target slot word (plus R's first data word in the dynamic case) may change. |
| `CommandBuilderAbi` | Typed oracle shapes: 6 and 32 statics, 32 dynamics, mixed, `string` + `uint256[]`, structs, USE_STATE twice, outputs round-tripping into inputs. |
| `VMEndToEnd` | Execution context for delegatecall, call and staticcall; staticcall cannot write; value calls (balance, value-slot errors, non-payable target); `Error(string)` / empty / Panic reverts; static, dynamic, empty, tuple and whole-state returns; short raw returns into dynamic slots; 6-command chains; out-of-range input and output slots through the VM; H7. |
| `VMDiff` | Random 1–4 command scripts (type-aware generator: about 46% succeed, about 37% of multi-command scripts succeed), including extended commands with up to 32 args, trailing extended commands, and out-of-range dynamic outputs, on the VM vs `RefVM`: same success, same final state, byte-identical revert data including `ExecutionFailed`'s index and message. **Invariant:** a slot no command names as an output is byte-identical afterwards. |
| `Regressions` | The minimal reproductions of B1–B4 and H1, plus unrestricted fuzz versions (§5). |

**Properties that are only fuzzed, not proven:**
- Multi-command scripts.
- Memory safety of `writeOutputs` and `writeTuple` at the whole-memory level. Halmos proves only that
  slot pointers and contents are unchanged.
- `buildInputs` memory safety beyond one layout.
- Value calls with more than one arg layout.
- USE_STATE outputs for arbitrary R. Halmos checks only R = `abi.encode(S2)`; malformed R is fuzzed.
- All revert-data shapes other than `Error(string)`.

**Exclusions:** none. Before the fixes, the main suites had to skip extended commands (B1) and
out-of-range dynamic outputs (B2), and couldn't compare `ExecutionFailed`'s message or index
(B3/B4). Those restrictions have been removed.

## 5. Bugs and suspicious behaviour

B1–B4 and H1 are **fixed**. Each minimal reproduction below is now a passing regression test in
`test/formal/Regressions.t.sol`. B1, B2 and B4 also have Halmos regression proofs
(`RegressionsHalmos`, `RegressionsVMHalmos`) that produced counterexamples on the original code.
Locations and behaviour describe the original code at `98d6a5c`.

| ID | Severity | Location (original) | Minimal reproduction (original behaviour) | Fix |
|---|---|---|---|---|
| **B1** | High | `VM.sol:49` `indices = commands[i++]` | `test_B1_extendedCommandUsesNextWord`: extended `add(s0,s1)` reverts with Panic 0x32. The post-increment reads the command word itself as indices, and the real index word is skipped. If those bytes happen to be valid indices, the call **succeeds with the wrong arguments**. A trailing extended command doesn't revert. Halmos: `check_B1_extendedCommand` gave counterexamples. | **Fixed:** `commands[++i]` |
| **B2** | Medium (memory safety) | `CommandBuilder.sol:121-129` | `test_B2_dynamicOutputOutOfRange_vm`: `cat` with output `0x82` on a 2-slot state returns successfully with `state[0].length == 704`. It wrote a pointer past the array into the next allocation. Halmos: `check_B2_dynamicOutputOutOfRange` gave counterexamples. | **Fixed:** assign through bounds-checked Solidity indexing (Panic 0x32) |
| **B3** | Medium-low | `VM.sol:102-112` | `test_B3_customErrorWithLargeSecondWord`: a target reverting with `TwoArgs(1, 2^256-1)` makes the VM fail with **MemoryOOG, consuming all forwarded gas**, instead of `ExecutionFailed`. Panics and short custom errors lose their payload ("Unknown"), and small second words produce a message read from **beyond** the revert buffer. | **Fixed:** decode only canonical `Error(string)`; otherwise pass the payload through raw |
| **B4** | Low | `VM.sol:109` | `test_B4_commandIndexReported`: the second command fails, and the error reports index 0. | **Fixed:** record `i` before the extended increment |
| H1 | Hardening | `CommandBuilder.sol:113-123` | A dynamic output with \|R\| < 32 is accepted if the stale word after R reads as 0x20; the stored length underflows. Reproduced at library level only (`test_H1_…`). Through the VM, 1–31 byte returns revert (fuzzed 100k runs). | **Fixed:** `require(output.length >= 32 && …)` |
| H2 | Hardening | `CommandBuilder.sol:168` | `memcpy` ignores the identity precompile's success flag. Not practically exploitable: the caller would have ≤ 1/64 of the gas left. | — |
| H3 | Note | `VM.sol:83`, `CommandBuilder.sol:149-152` | The value slot and the tuple output use the full index byte (slots up to 254) instead of the 7-bit index. Safe, since it's bounds-checked. | — |
| H4 | Note | `VM.sol:98-100` | Reserved flag bits are silently ignored (proved in `check_decode_*`); `"Invalid calltype"` is dead code. | — |
| H5 | Note | | Dynamic tails aren't validated as ABI on input or output. | — |
| H6 | Note | `VM.sol:21` | `self` is set but never used, so there's no "must be delegatecalled" guard. | — |
| H7 | Integration | `VM.sol:118` | `_execute` updates the caller's array in place for slot outputs but replaces it for USE_STATE outputs (`test_note_H7_…`). Integrators must use the return value. | — |

**Spec revision found by fuzzing.** The first draft said `Error("")` propagates as `""`. The code
reports it as `"Unknown"`, deliberately (`VM.sol:111` tests the decoded length), so this was a spec
mistake, not a bug. SPEC §6.1 was revised and the change is recorded there.

**Test-harness issues found and fixed** (not product bugs):
- an off-by-one-word allow-list in a memory-safety check;
- reference-only out-of-gas under a 30M gas cap;
- the loop bound cutting three Halmos checks;
- after the fixes, the deep run found scripts where production succeeded and the reference hit
  **MemoryOOG**. The generator was appending up to ~30 USE_STATE args to extended commands whose
  tuple outputs feed later commands, so the state grew exponentially (production used 362M gas).
  The extra args are now mostly static references, with at most 2 extra USE_STATE args; 32-arg
  commands are still generated. A mismatch where the reference reverts without data now logs a
  hint.
- The B2 Halmos regression had to be restated as an external call. Once fixed, every path
  reverts, and Halmos rejects all-revert checks as vacuous.

**Behaviour changes for integrators.** The fixes change some behaviour that callers can observe:
- **B1** changes the meaning of every extended command (flag `0x80`). Any off-chain planner that
  emits them must be checked against the fixed VM.
- **B3**: `ExecutionFailed.message` now carries raw custom-error and panic payloads. Before, these
  were `"Unknown"` or garbage.
- **B4**: `command_index` is the word position of the failing command in `commands[]`.
- **B2 / H1**: scripts that used to "succeed" while corrupting memory now revert.

## 6. Not covered

- **Script safety.** Any script can do anything in the caller's context: delegatecall to arbitrary
  code, `selfdestruct`, draining tokens and ETH. Out of scope by design.
- **Gas.** No gas bounds or gas-equivalence claims. Note that a staticcall violation consumes 63/64
  of the gas (seen in `test_staticcall_cannotWrite`). Before the B3 fix, a target could make the VM burn all gas.
- **Integration and access control.** There is no production wrapper in this repository (see §8).
- **Forks / chains.** Behaviour depends on standard EVM semantics only (identity precompile at
  `0x04`). Nothing chain-specific is tested; no mainnet-fork tests.
- **Compiler trust.** `abi.encode`/`abi.decode` and the via-IR pipeline at solc 0.8.13 are trusted.
  The proofs are about the compiled bytecode under these settings, not other compiler versions or
  settings.
- **Unbounded sizes.** Everything in §3 is bounded (see §7).
- **`forge coverage`** cannot run: forge-std 1.15 doesn't compile under unoptimized via-IR on solc
  0.8.13, 0.8.28 or 0.8.30. Branch coverage was mapped by hand (SPEC §10). Every reachable branch of both
  files is now exercised by at least one test or check. The exceptions are a failure of the
  identity precompile inside `memcpy` (not practical to trigger) and the unreachable
  `"Invalid calltype"` branch.

## 7. Kontrol scoping (no implementation)

| Property | Why unbounded matters | Main loop invariants and lemmas | Rough effort |
|---|---|---|---|
| `writeOutputs` / `writeTuple` for arbitrary \|R\|, n, slot | No loops, so this is the cheapest way to remove all bounds | Byte-buffer slicing lemmas (`#range`/`#buf` over symbolic-length R); memory-disjointness of R, the state array and new allocations; Solidity allocator FMP lemma | 3–5 days including setup |
| `buildInputs` static-only, any k ≤ 32 and n ≤ 127 | Halmos stops at about n4 k6; scripts use more | Loop 1: `count = 32·i`, `free = 32·i`. Loop 2: `ret[4:4+32i] = heads(<i)`, `count = 32i` | 1 week |
| `buildInputs` full (dynamic + USE_STATE) | Same plus arbitrary tail lengths | Loop 1: `count = Σ_{j<i} size(a_j)`, `free = 32i`, `stateData ∈ {"", abi.encode(S)}`. Loop 2 adds `ret[4+32k : 4+free] = tails(<i)` and `free = 32k + Σ\|T\|`. Lemmas: identity precompile as a memory copy; no overlap of writes across iterations; `abi.encode(bytes[])` treated as an opaque function (the compiler is trusted), so the proof is about its slice | 2–3 weeks; lemma engineering is the risk |
| Memory safety (M1–M3) unbounded | Halmos proves one layout | Frame conditions per assembly block: write sets ⊆ [ret, ret+32+len); FMP monotone | +1 week on top of the above |
| `_execute` over arbitrary command lists | Halmos checks one command; multi-command is fuzz-only | Loop invariant `state_i = RefVM(cmds[:i], S0)`, proved with a per-command step lemma; external calls abstracted as arbitrary (success, returndata) | 2–4 weeks; the extended-command increment (B1, now fixed) is part of the invariant |

Recommended order: (1) `writeOutputs`/`writeTuple`, quick and closes all output bounds;
(2) `buildInputs` static-only, to set up the loop-invariant machinery; (3) full `buildInputs`.
Leave `_execute` for last; the fuzz differential covers it reasonably. These estimates assume
someone already familiar with KEVM lemmas, and the via-IR artifacts may need extra work before
Kontrol can load them.

## 8. Review of wrappers and callers (findings only)

This repository has **no production contract that calls `_execute`**. The only wrapper is
`src/test/TestableVM.sol`:

- `execute` is `public payable` with **no access control and no target allowlist**. Anyone can make
  the contract delegatecall arbitrary code, so it can be made to send away any ETH or tokens it
  holds, or `selfdestruct` it. It must never be deployed, or hold value, outside tests.
- It accepts ETH and keeps it. Value calls spend the contract's balance, so the ETH behaves like a
  shared pot, and anyone can spend ETH someone else sent.

For integrators (wrappers elsewhere):
1. **Who can call it.** Restrict `execute` to the owner or a strategy role. Anyone who controls
   `commands` controls everything the contract owns and every approval granted to it.
2. **Delegatecall exposure.** Call type 0 runs target code in the wrapper's context, including
   storage writes, `selfdestruct`, and approvals given to the wrapper. An allowlist of targets
   (and ideally selectors) per call type is the main defence. Allowlist delegatecall targets
   separately from call targets.
3. **Direct calls vs. delegatecall.** `VM.self` exists but is unused (H6). If the VM is meant to
   be delegatecalled (for example from a smart-wallet module), add the check
   `address(this) != self` yourself.
4. **Value.** Value calls spend the wrapper's balance, not `msg.value`. Wrappers should bound the
   spend (for example, require the spend ≤ `msg.value`, or check balances before and after).
5. **State aliasing (H7).** Use the return value of `_execute`, not the `state` variable passed in.
6. **Extended commands (B1, fixed).** Wrappers that run the original upstream VM should reject
   commands with flag `0x80`.
7. **Revert handling (B3, fixed).** `ExecutionFailed.message` may now contain raw ABI-encoded
   errors, not only human-readable text. Callers that parse it should check for the
   `Error(string)` selector themselves.

## 9. How to run

```bash
forge test                                                   # default suite, incl. regressions
FOUNDRY_PROFILE=deep forge test                              # 100k fuzz runs
halmos --json-output h.json; python3 scripts/halmos-gate.py prove h.json   # proofs + regression proofs
halmos --match-contract '^(CommandBuilderHalmosStretch|VMHalmosStretch)$' --function check_stretch_
```

CI: `.github/workflows/formal.yml` runs on push and PR (pinned forge tests; Halmos proofs including
the regression proofs) and weekly or manually (deep fuzz, Halmos stretch). The
existing `test.yml` is unchanged. It uses an **unpinned** Foundry, so you may want to pin it to the
same version or drop it in favour of `formal.yml`'s `forge-test` job.
