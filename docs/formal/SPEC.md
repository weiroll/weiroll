# Weiroll VM: specification for formal verification

Status: B1–B4 and H1 fixed in `src/` (branch `fix-vm-bugs`), 2026-12-17. Revisions since the Phase 0 draft are marked *(Revised …)*.

**Line numbers** in this document refer to the original code at `98d6a5c`, the version the spec was
written against. The fixes in section 8 shift some `VM.sol` lines: +1 after line 44 and +16 after line 112.

This document states what `src/VM.sol` and `src/CommandBuilder.sol` must do. It is the reference
for the fuzz (Phase 1) and Halmos (Phase 2) properties. Every encoding fact below comes from the
source at the commit named in section 0 and quotes the line it comes from. Where the code and this
spec disagree, the disagreement is listed in section 8 and is *not* folded into the spec.

## 0. Provenance and toolchain

| Item | Value |
|---|---|
| Code under test | `weiroll/weiroll` `main` @ `98d6a5c58eb0e3015b64bc5d09125471e8290342` (local `main` is identical to upstream HEAD, so this is upstream, not a fork) |
| `src/VM.sol` | 124 lines, `abstract contract VM`, pragma `^0.8.11` |
| `src/CommandBuilder.sol` | 180 lines, `library CommandBuilder`, pragma `^0.8.11` |
| solc | 0.8.13 (`foundry.toml: solc = "0.8.13"`) |
| Compiler settings | `via_ir = true`, `optimizer = true`, `optimizer_runs = 200` |
| forge | 1.6.0-nightly, commit `5e88010a83d1b87b8f4d13058e42a2949d3e9dc0` (built 2026-04-28) |
| forge-std | v1.15.0-6-g3e6d5cd |
| halmos | not installed yet (Phase 2) |

## 1. Notation

- `S` is the state: a list of byte strings `S[0..n-1]`, `n = S.length`.
- `‖` is concatenation. `w(x)` is the 32-byte big-endian word for the integer `x`.
- `pad32(b)` right-pads `b` with zero bytes to a multiple of 32.
- For a byte string `b`, `b[i:j]` is the slice from `i` inclusive to `j` exclusive.
- An *index byte* is one byte from an input list or the output field.

## 2. Constants (quoted)

`VM.sol`:

```solidity
11    uint256 constant FLAG_CT_DELEGATECALL = 0x00;
12    uint256 constant FLAG_CT_CALL = 0x01;
13    uint256 constant FLAG_CT_STATICCALL = 0x02;
14    uint256 constant FLAG_CT_VALUECALL = 0x03;
15    uint256 constant FLAG_CT_MASK = 0x03;
16    uint256 constant FLAG_EXTENDED_COMMAND = 0x80;
17    uint256 constant FLAG_TUPLE_RETURN = 0x40;
19    uint256 constant SHORT_COMMAND_FILL = 0x000000000000FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF;
```

`CommandBuilder.sol`:

```solidity
 7    uint256 constant IDX_VARIABLE_LENGTH = 0x80;
 8    uint256 constant IDX_VALUE_MASK = 0x7f;
 9    uint256 constant IDX_END_OF_ARGS = 0xff;
10    uint256 constant IDX_USE_STATE = 0xfe;
```

The index constants and call types match the README tables. **The flag bits did not.** The README
diagram at `98d6a5c` put `tup` at bit 0 (`0x80`) and `ext` at bit 1 (`0x40`); the code has
`EXT = 0x80` and `TUP = 0x40` (issue #90; README fixed in #115). weiroll.js 0.3.0 followed the
README, so its extended and `rawValue()` commands fail on this VM, before and after the B1 fix
(planner fixed in weiroll/weiroll.js#39). This spec follows the code.
Flag bits `0x04`–`0x20` (README "bits 2-5") are reserved and ignored:
nothing reads them, and nothing reverts when they are set.

### 2.1 Classifying an index byte `b`

| `b` | Meaning | Slot addressed |
|---|---|---|
| `0xff` | END_OF_ARGS | none |
| `0xfe` | USE_STATE (whole state) | none |
| `0x80`–`0xfd` | variable-length (dynamic) | `b & 0x7f` (0–125) |
| `0x00`–`0x7f` | fixed-length (static) | `b` |

Only slots 0–127 are addressable through the input and `writeOutputs` paths. That is a limit on
addressing, not on `S.length`; no code checks the state length. Two paths do **not** apply the
7-bit mask (section 8, H3): the value slot of a value call (`VM.sol:83`) and `writeTuple`
(`CommandBuilder.sol:152`).

## 3. Command decoding (`VM._execute`, `VM.sol:33-123`)

### 3.1 Command word layout

For a command word `c` (bytes32, byte 0 = most significant):

| Field | Bytes | Source |
|---|---|---|
| selector `sel` | `c[0:4]` | `bytes4(command)` (`VM.sol:59` etc.) |
| flags `f` | `c[4]` | `flags = uint256(uint8(bytes1(command << 32)));` (`:46`) |
| short input list `in` | `c[5:11]` (6 bytes) | `bytes32(uint256(command << 40) \| SHORT_COMMAND_FILL)` (`:51`) |
| output `o` | `c[11]` | `bytes1(command << 88)` (`:116`, `:118`) |
| target | `c[12:32]` | `address(uint160(uint256(command)))` (`:55` etc.) |

### 3.2 Index list `I` (32 bytes)

- **Short command** (`f & 0x80 == 0`): `I = c[5:11] ‖ 0xff×26`. `command << 40` puts the six index
  bytes at the top, and OR-ing `SHORT_COMMAND_FILL` forces bytes 6–31 to `0xff`.
- **Extended command** (`f & 0x80 != 0`): the README says "the next command should be treated as
  32-byte `in` list of indices". **Spec:** `I = commands[i+1]` and execution resumes at `i+2`. If
  `i+1 >= commands.length`, execution must revert.
  The original code, `indices = commands[i++];` (`:49`), did something else; see section 8, B1 (fixed).

### 3.3 Call type `f & 0x03`

| Value | Behaviour | Lines |
|---|---|---|
| 0 | `target.delegatecall(buildInputs(S, sel, I))` | 54-62 |
| 1 | `target.call(buildInputs(S, sel, I))` (value 0) | 63-71 |
| 2 | `target.staticcall(buildInputs(S, sel, I))` | 72-80 |
| 3 | value call, below | 81-97 |

Each call forwards all available gas, which the EVM caps at 63/64.

**Value call:** `v = uint8(I[0])` with no mask (`:83`). Requires `v < n` (otherwise
Panic `0x32`) and `|S[v]| == 32`, otherwise `"_execute: value call has no value indicated."`
(`:84`). Then `target.call{value: uint256(S[v])}(buildInputs(S, sel, I'))`, where
`I' = I[1:32] ‖ 0xff` (`:95`, `indices << 8 | IDX_END_OF_ARGS`). So a short value call takes at most
5 arguments and an extended one at most 31.

The `else revert("Invalid calltype")` at `:98-100` is unreachable, because the four branches cover
every value of `f & 3`.

### 3.4 Output dispatch

After a successful call with return data `R`:
- if `f & 0x40` (tuple flag): `writeTuple(S, o, R)` (`:115-116`)
- otherwise: `S := writeOutputs(S, o, R)` (`:118`)

`_execute` returns the final `S`.

## 4. Input building: `buildInputs(S, sel, I)` (`CommandBuilder.sol:12-97`)

Let `k` be the position of the first `0xff` in `I`, or 32 if there is none. The arguments are
`a_0 … a_{k-1} = I[0..k-1]`. Bytes after the first `0xff` are ignored (`:26`, `:62` `break`).

### 4.1 Preconditions (each failure must revert)

For each `a_j`:
- static (`a_j < 0x80`): `a_j < n` and `|S[a_j]| == 32`. Otherwise Panic `0x32` or
  `"Static state variables must be 32 bytes"` (`:44-47`).
- dynamic (`0x80 ≤ a_j ≤ 0xfd`), slot `s = a_j & 0x7f`: `s < n` and `|S[s]| % 32 == 0`. Otherwise
  Panic `0x32` or `"Dynamic state variables must be a multiple of 32 bytes"` (`:37-40`).
- USE_STATE (`a_j == 0xfe`): none.

### 4.2 Result

Define the tail `T_j`:
- dynamic: `T_j = S[s]`, verbatim (`:78-84`).
- USE_STATE: `T_j = abi.encode(S)[32:]`. This is the ABI encoding of `S` as `bytes[]` without the
  leading offset word (`:31`, `:69`). It is computed once and reused for repeated USE_STATE
  arguments (`:30`).

Define the head `H_j`:
- static: `H_j = S[a_j]` (`:89-92`).
- dynamic or USE_STATE: `H_j = w(off_j)` with
  `off_j = 32·k + Σ_{i<j, a_i dynamic or USE_STATE} |T_i|` (`:50`, `:67`, `:76`, `:70`, `:85`).

**Required:** `buildInputs(S, sel, I) = sel ‖ H_0 ‖ … ‖ H_{k-1} ‖ T_{j1} ‖ T_{j2} ‖ …` over the
dynamic and USE_STATE arguments in order. The length is exactly `4 + 32k + Σ|T|` (`:55`).

**ABI equivalence (corollary):** suppose every static slot holds `abi.encode(x_j)` for some 32-byte
value type, and every dynamic slot holds the ABI *tail* of a value `y_j`, i.e.
`abi.encode(y_j)[32:]`. For `bytes`/`string` that is `w(len) ‖ pad32(data)`. Then
`buildInputs = abi.encodeWithSelector(sel, v_0, …, v_{k-1})`, with each USE_STATE argument
standing for `S` typed as `bytes[]`. In particular, a raw `bytes` value whose length is not a
multiple of 32 cannot be put in a state slot directly; it must be stored in tail form. The VM does
**not** check that a tail is well-formed ABI (that the length word matches the payload). It encodes
bytes, not types.

Raw tuples and structs: any ABI tail (a static tuple, `T[]`, a nested dynamic type) works as a
dynamic argument, because the VM copies `S[s]` verbatim.

### 4.3 Purity

`buildInputs` must not modify `S` or any element of `S`. It allocates a fresh buffer `ret` and,
when needed, `stateData`.

## 5. Output writing

### 5.1 `writeOutputs(S, o, R)` (`CommandBuilder.sol:99-142`)

| `o` | Required result |
|---|---|
| `0xff` | `S` returned unchanged: same array, same element contents (`:105`) |
| `0xfe` | `S' = abi.decode(R, (bytes[]))`, which reverts if `R` is malformed; the whole state is replaced (`:108-109`) |
| `0x80`–`0xfd`, slot `s = o & 0x7f` | requires `s < n`, `|R| ≥ 32` and `R[0:32] == w(32)` (otherwise `"Only one return value permitted (variable)"`, `:116-119`). `S'[s] = R[32:]`, and `S'[t] = S[t]` for every `t ≠ s`. |
| `0x00`–`0x7f`, slot `s = o` | requires `s < n` (Panic `0x32`) and `|R| == 32` (otherwise `"Only one return value permitted (static)"`, `:133-136`). `S'[s] = R`, and `S'[t] = S[t]` for `t ≠ s`. |

In the dynamic case the implementation does not copy. It rewrites the first word of `R` in place
to `|R| - 32` and stores the pointer `R + 32` into the array slot (`:121-129`). The observable
result is `S'[s] = R[32:]`. Side effects on the caller's `R` are allowed, because `R` is the
VM-owned return buffer.

The original code did not check `s < n` or `|R| ≥ 32` in the dynamic case; see section 8, B2 and H1
(both fixed).

The stored value is the ABI tail of a single dynamic return value. That is the same format the
input path consumes (section 4.2), so outputs can feed later inputs.

### 5.2 `writeTuple(S, o, R)` (`CommandBuilder.sol:144-158`)

| `o` | Required result |
|---|---|
| `0xff` | no change (`:150`) |
| any other value `s = o` (**unmasked**, 0–254) | requires `s < n` (Panic `0x32`). `S[s] := w(|R|) ‖ R` in a fresh allocation; other slots are unchanged. |

The raw return bytes are stored as a `bytes` tail. The result is a valid dynamic input only when
`|R| % 32 == 0`, which every ABI-encoded return satisfies.

### 5.3 No-output case

If `o == 0xff`, `S` is unchanged after the command (`:105`, `:150`), whatever the flags are.

## 6. Error behaviour

1. **Call failure** (`VM.sol:102-113`). If the sub-call returns `success == false` with return
   data `D`, `_execute` must revert with `ExecutionFailed(command_index, target, message)`, where:
   - `command_index` is the position `i` of the failing command's word in `commands`. With
     extended commands this counts words, not commands. (The original code always passed `0`;
     section 8, B4, fixed.)
   - `target` is the command's target.
   - `message`: if `D` is empty, `"Unknown"`. If `D` is an `Error(string)` payload
     (`0x08c379a0 ‖ w(0x20) ‖ w(len) ‖ pad32(str)`), the decoded `str`, except that an empty
     `str` is reported as `"Unknown"`. *(Revised in Phase 1: the first draft said `str`. Fuzzing
     found `revert("")` giving `"Unknown"`, and `VM.sol:111` tests the decoded length, so this is
     deliberate.)*
     Only the canonical encoding (offset word `0x20` and `len ≤ |D| − 68`) is decoded.
     **Anything else**, including custom errors, `Panic`, and malformed `Error(string)` payloads,
     is passed through raw: `message = string(D)`. *(Decided when fixing B3. Upstream left this
     unspecified, and the original code mis-decoded such payloads; section 8, B3.)*
2. **Precondition failures**: the error strings and Panics in sections 3.3, 4.1, 5.1 and 5.2. No
   precondition failure may leave a state change behind (true trivially: everything is memory, and
   a revert discards it).
3. **Out-of-range indices**: every index that selects a slot (static or dynamic input, value slot,
   static or dynamic or tuple output) must revert when the slot is `≥ n`. It must never read or
   write outside the array.
4. **Extended command at the end of `commands`**: must revert.

## 7. Memory safety

For each call to `buildInputs`, `writeOutputs` and `writeTuple`:

- **M1.** All memory writes land in (a) buffers allocated during that call, (b) the scratch region
  `0x00–0x3f` (used by the identity precompile and by Solidity), or (c) a single array slot
  `S + 32 + 32·s` with `s < n` (`writeOutputs` dynamic case), or the first word of `R` when
  `|R| ≥ 32`.
  - `buildInputs`: `mstore(add(ret,32), selector)` writes 32 bytes at `ret+32`. That is inside
    `ret`'s allocation even when `count == 0`, because Solidity rounds `new bytes(4)` up to a whole
    word. The head writes are `mstore(add(add(ret,36),count), …)` with `count < 32k`. Tails are
    written by `memcpy` into `[ret+36+off_j, ret+36+off_j+|T_j|)`. Everything stays inside
    `ret[0 : 4+32k+Σ|T|]`.
- **M2.** All memory reads stay inside the buffers being read: `S`, the elements of `S`, `R`, and
  `stateData`.
- **M3.** The free memory pointer (`0x40`) never decreases. No assembly block moves it, and all
  allocation goes through Solidity (`new bytes`, `abi.encode`, `abi.decode`).
- **M4.** `memcpy` (`:160-179`) calls the identity precompile `0x04` and **discards the success
  flag** (`pop(staticcall(...))`). Spec: the copy must succeed or the transaction must revert. In
  practice an identity call that runs out of gas leaves at most 1/64 of the gas for the caller,
  which almost always runs out too, so this is hardening (H2), not a property we prove.

## 8. Deviations found in Phase 0 (B1–B4 and H1 fixed)

All four bugs and H1 were fixed on branch `fix-vm-bugs`. Each minimal reproduction is now a
regression test in `test/formal/Regressions.t.sol`, alongside an unrestricted fuzz test. B1, B2
and B4 also have Halmos regression proofs (`RegressionsHalmos`, `RegressionsVMHalmos`); before the
fix, these produced counterexamples. Line numbers below are for the original code at `98d6a5c`.

### B1. Extended commands were broken (high, functional) — fixed

`VM.sol:48-50` (original):
```solidity
            if (flags & FLAG_EXTENDED_COMMAND != 0) {
                indices = commands[i++];
```
`i++` is a post-increment, so `indices` got `commands[i]`, which is the command word itself. The
real index word `commands[i+1]` was then skipped by the loop's `++i` (`:120`). The selector,
flags, output and target bytes were interpreted as argument indices. An extended `add(s0, s1)`
reverted with Panic `0x32`. If the command word's bytes happened to be in-range indices, the call
succeeded **with the wrong arguments**. No existing test covered the extended path, and the
invariant handler `executeJunkFlags` swallowed the reverts.

**Fix:** `indices = commands[++i];`. A trailing extended command now reverts with Panic `0x32`
(the calldata bounds check), as required by 6.4.
Regressions: `test_B1_*`, `testFuzz_B1_scriptsWithExtendedCommands`,
`check_B1_extendedCommand`. `VMDiff` now generates extended commands too.

### B2. Out-of-bounds memory write on dynamic output (medium, memory safety) — fixed

`CommandBuilder.sol:121-129` (original) stored the result pointer with
`mstore(add(add(state, 32), mul(and(idx, IDX_VALUE_MASK), 32)), add(output, 32))` and no bounds
check. With `o = 0x80 | s` and `s ≥ n`, it wrote `32·(s-n+1)` bytes past the end of the array.
Through the VM, `cat` with output `0x82` on a 2-slot state did not revert, and returned
`S[0].length == 704` instead of 64.

**Fix:** the pointer is stored through Solidity indexing, `state[idx & IDX_VALUE_MASK] = value;`,
so an out-of-range slot reverts with Panic `0x32`.
Regressions: `test_B2_*`, `testFuzz_B2_*`, `check_B2_dynamicOutputOutOfRange` (slot fully
symbolic). `CommandBuilderDiff` and `VMDiff` no longer exclude out-of-range dynamic outputs.

### B3. Revert reason decoding assumed `Error(string)` (medium-low) — fixed

`VM.sol:103-107` (original) set `outdata := add(outdata, 68)` for any non-empty revert data,
treating the word at byte offset 36 of `D` as a string length.
- `Panic` and short custom errors lost their payload (`"Unknown"`).
- `TwoArgs(1, 2^256−1)` made the VM fail with **MemoryOOG, consuming all forwarded gas**.
- `TwoArgs(1, 3)` produced a message taken from **beyond** the revert buffer.

**Fix:** the policy in 6.1. The code decodes canonical `Error(string)` in place; otherwise
`message = string(D)`. This changes integrator-visible behaviour: custom-error and panic payloads
now appear raw in `message`, where they used to be `"Unknown"` or garbage.
Regressions: `test_B3_*`, `testFuzz_B3_anyRevertDataGivesCleanFailure`; `VMDiff` compares
messages byte-for-byte.

### B4. `command_index` was always 0 (low) — fixed

`VM.sol:109` (original): `command_index: 0`.
**Fix:** the index is recorded before the extended-command increment.
Regressions: `test_B4_commandIndexReported`, `check_B4_commandIndex`; `VMDiff` compares the index.

### Hardening notes

- **H1.** `writeOutputs` dynamic branch with `|R| < 32`. `mload(add(output,32))` reads past `R`,
  and `sub(mload(output), 32)` underflows. If `R` is empty, Solidity may represent it as the zero
  slot `0x60`, so the write `mstore(add(output,32), …)` targets `0x80`. To reach this, the 32 bytes
  read must equal `w(32)`, which requires stale memory. Reproduced at library level only.
  **Fixed:** the require is now `output.length >= 32 && argptr == 32` (regression: `test_H1_*`).
  The word after a short `R` is still *read* before the length check; that read is harmless,
  because the call then reverts.
- **H2.** `memcpy` ignores the identity precompile's success flag (M4).
- **H3.** Index masking is inconsistent. The value slot (`VM.sol:83`) and `writeTuple`
  (`CommandBuilder.sol:149-152`) use the full byte. `0xfe` as a tuple output means `S[254]`, not
  the whole state. This is safe, because it is bounds-checked, but it contradicts the README's
  7-bit `idx`.
- **H4.** Reserved flag bits are silently ignored, and `"Invalid calltype"` is dead code.
- **H5.** Dynamic tails are not validated on input or output. `R = abi.encode(uint256(32))` with a
  dynamic output gives `S[s] = ""` (zero length), which is not a valid tail.
- **H7.** Aliasing for integrators. `_execute` writes slot outputs into the caller's `state`
  array in place, but a USE_STATE output replaces the array (`VM.sol:118`,
  `CommandBuilder.sol:109`). After `_execute`, a caller that reads its own `state` variable instead
  of the return value sees a partly updated state. See `VMEndToEnd.test_note_H7_…`.
- **H6.** `address immutable self` (`VM.sol:21`, set at `:30`) is never read, so the VM has no
  built-in "must be delegatecalled" guard. That check is left to integrators.

## 9. Function and assembly inventory

| Function | Lines | Visibility | Assembly blocks |
|---|---|---|---|
| `VM.constructor` | 29-31 | n/a | none |
| `VM._execute` | 33-123 | internal | `:85-87` load call value; `:104-106` shift revert-data pointer by 68 |
| `CommandBuilder.buildInputs` | 12-97 | internal view | `:56-58` selector store; `:66-68` / `:75-77` head offset store; `:90-92` static head store |
| `CommandBuilder.writeOutputs` | 99-142 | internal pure | `:113-115` read first return word; `:121-129` in-place length rewrite + slot pointer store |
| `CommandBuilder.writeTuple` | 144-158 | internal view | `:154-157` write length word into new entry |
| `CommandBuilder.memcpy` | 160-179 | internal view | `:167-178` identity precompile copy, result discarded |

There is no production wrapper in `src/`. `TestableVM` (`src/test/TestableVM.sol`) exposes
`execute` as `public payable` with no access control; it is a test harness only.

## 10. Existing test coverage (manual; `forge coverage` is not usable)

*Phase 0 snapshot of the tests that existed before this work. For current coverage see REPORT.md §3–§4.*

`forge coverage` fails with "stack too deep" in both modes. The default mode fails in legacy
codegen. `--ir-minimum` fails because **forge-std v1.15** does not compile under unoptimised via-IR
(reproduced with a stub test that only imports `forge-std/Test.sol`). Retrying with solc 0.8.28
and 0.8.30 fails the same way. The map below is therefore built by hand from the 45 existing tests
(all passing):

| Path | Covered by |
|---|---|
| delegatecall | VM.t.sol (most), fuzz, invariant |
| call | `test_ERC20Transfer`, fuzz |
| **staticcall** | **none** |
| value call | `test_PayableFunction`, `testFuzz_VM_RejectsValueCallWithoutValueSlot` |
| **extended command** | **none** (invariant swallows the revert, see B1) |
| tuple return | Tuple.t.sol (2 tests) |
| static / dynamic inputs | unit + fuzz |
| USE_STATE input / output | `test_RawStatePassAndReturn`, fuzz |
| revert with `Error(string)` | `test_RevertPropagation` (checks only that it reverts) |
| revert with custom error / panic / empty | **none** |
| out-of-range input index | **none** |
| out-of-range output index | **none** |
| `memcpy` failure | **none** (impractical) |
