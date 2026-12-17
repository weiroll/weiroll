// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "forge-std/Test.sol";
import "src/CommandBuilder.sol";
import "./ref/RefCommandBuilder.sol";
import "./harness/Harnesses.sol";
import "./utils/Gen.sol";

/// Differential fuzzing of src/CommandBuilder.sol against the assembly-free reference model,
/// plus in-frame memory-safety checks (SPEC section 7).
///
/// Exclusions (each is a known deviation tested unrestricted in KnownBugs.t.sol):
///   [B2] dynamic output index whose slot is >= state.length
///   [H1] dynamic output with |R| < 32 where the word after R happens to be 0x20 (only reachable
///        with dirty memory, so it cannot arise through the external harness used here)
contract CommandBuilderDiffTest is Test {
    using Gen for Gen.Rng;
    using CommandBuilder for bytes[];

    RealCB real;
    RefCB ref;

    function setUp() public {
        real = new RealCB();
        ref = new RefCB();
    }

    // ------------------------------------------------------------------ helpers

    function _same(bytes memory callData) internal returns (bool ok, bytes memory ret) {
        (bool okReal, bytes memory retReal) = address(real).call(callData);
        (bool okRef, bytes memory retRef) = address(ref).call(callData);
        assertEq(okReal, okRef, "success differs");
        assertEq(retReal, retRef, "returndata differs");
        return (okReal, retReal);
    }

    // ------------------------------------------------------------------ buildInputs

    /// SPEC 4: buildInputs == reference for random state, selector and index layouts, covering
    /// static / dynamic (edge lengths) / USE_STATE / out-of-range / bad lengths / up to 32 args.
    function testFuzz_buildInputs_matchesReference(uint256 seed, bytes4 sel) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(10);
        bytes32 idx = r.indices(s, r.argCountChoice());
        _same(abi.encodeCall(RealCB.buildInputs, (s, sel, idx)));
    }

    /// Same, but forced onto the success path so the byte-level comparison is exercised often.
    function testFuzz_buildInputs_validLayouts(uint256 seed, bytes4 sel) public {
        Gen.Rng memory r = Gen.init(seed);
        uint256 n = 1 + r.below(8);
        bytes[] memory s = new bytes[](n);
        for (uint256 i; i < n; ++i) {
            s[i] = r.chance(50) ? abi.encode(r.next()) : r.randTail();
        }
        uint256 k = r.argCountChoice();
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) {
            if (j < k) {
                if (r.chance(8)) {
                    b[j] = bytes1(0xfe);
                } else {
                    uint256 slot = r.below(n);
                    b[j] = bytes1(uint8(s[slot].length == 32 && r.chance(60) ? slot : (0x80 | slot)));
                }
            } else {
                b[j] = j == k ? bytes1(0xff) : bytes1(uint8(r.next()));
            }
        }
        (bool ok,) = _same(abi.encodeCall(RealCB.buildInputs, (s, sel, bytes32(b))));
        assertTrue(ok, "valid layout must not revert");
    }

    /// SPEC 6.3: any slot >= n reverts (Panic 0x32), for static and dynamic inputs.
    function testFuzz_buildInputs_outOfRangeReverts(uint256 seed, uint8 slot, bool dyn, uint8 pos) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(6);
        slot = uint8(bound(slot, s.length, 0x7d));
        pos = uint8(bound(pos, 0, 5));
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) b[j] = bytes1(0xff);
        for (uint256 j; j < pos; ++j) b[j] = bytes1(0xfe); // args before it always succeed
        b[pos] = bytes1(dyn ? (0x80 | slot) : slot);
        (bool ok, bytes memory ret) = address(real).call(abi.encodeCall(RealCB.buildInputs, (s, bytes4(0), bytes32(b))));
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Panic(uint256)", 0x32));
    }

    // ------------------------------------------------------------------ writeOutputs / writeTuple

    function _output(Gen.Rng memory r) internal pure returns (bytes memory) {
        uint256 p = r.below(100);
        if (p < 30) return abi.encode(r.next()); // single static
        if (p < 60) return abi.encode(r.randBytes(r.edgeLen())); // single dynamic
        if (p < 75) {
            bytes[] memory s2 = r.state(4);
            return abi.encode(s2); // whole state
        }
        return r.randBytes(r.edgeLen()); // anything
    }

    function _outIndex(Gen.Rng memory r, uint256 n) internal pure returns (uint8) {
        uint256 p = r.below(100);
        if (p < 10) return 0xff;
        if (p < 20) return 0xfe;
        uint256 slot = r.chance(85) && n > 0 ? r.below(n < 126 ? n : 126) : r.below(126);
        return uint8(r.chance(50) ? slot : (0x80 | slot));
    }

    function _isB2(uint8 o, uint256 n) internal pure returns (bool) {
        return o != 0xff && o != 0xfe && (o & 0x80) != 0 && (o & 0x7f) >= n;
    }

    /// SPEC 5.1: writeOutputs == reference.  Excludes [B2].
    function testFuzz_writeOutputs_matchesReference(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        uint8 o = _outIndex(r, s.length);
        vm.assume(!_isB2(o, s.length)); // [B2] excluded; see KnownBugs
        bytes memory out = _output(r);
        _same(abi.encodeCall(RealCB.writeOutputs, (s, bytes1(o), out)));
    }

    /// SPEC 5.2: writeTuple == reference (index unmasked, any byte).
    function testFuzz_writeTuple_matchesReference(uint256 seed, uint8 o) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        if (r.chance(70) && s.length > 0) o = uint8(r.below(s.length));
        bytes memory out = _output(r);
        _same(abi.encodeCall(RealCB.writeTuple, (s, bytes1(o), out)));
    }

    // ------------------------------------------------------------------ in-frame memory safety

    /// Copies memory [0x80, fmp) into a fresh allocation.
    function _snapshot() internal pure returns (bytes memory snap) {
        assembly {
            let end := mload(0x40)
            let len := sub(end, 0x80)
            snap := end
            mstore(snap, len)
            for { let i := 0 } lt(i, len) { i := add(i, 32) } {
                mstore(add(add(snap, 32), i), mload(add(0x80, i)))
            }
            mstore(0x40, add(add(snap, 32), len))
        }
    }

    /// Returns the first word address in [0x80, 0x80+|snap|) that differs from the snapshot,
    /// ignoring the addresses `allow1` and `allow2`. 0 if none.
    function _firstDiff(bytes memory snap, uint256 allow1, uint256 allow2) internal pure returns (uint256 addr) {
        assembly {
            let len := mload(snap)
            for { let i := 0 } lt(i, len) { i := add(i, 32) } {
                let a := add(0x80, i)
                if and(and(iszero(eq(a, allow1)), iszero(eq(a, allow2))),
                       iszero(eq(mload(a), mload(add(add(snap, 32), i))))) {
                    addr := a
                    break
                }
            }
        }
    }

    function _fmp() internal pure returns (uint256 p) {
        assembly { p := mload(0x40) }
    }

    function _ptr(bytes memory b) internal pure returns (uint256 p) {
        assembly { p := b }
    }

    function _ptr(bytes[] memory b) internal pure returns (uint256 p) {
        assembly { p := b }
    }

    function _wouldSucceed(bytes memory callData) internal returns (bool ok) {
        (ok,) = address(ref).call(callData);
    }

    /// SPEC 4.3, M1, M2, M3: buildInputs writes no pre-existing memory, does not alter the state,
    /// returns a buffer that lies entirely in newly allocated memory, and never lowers the FMP.
    function testFuzz_buildInputs_memorySafety(uint256 seed, bytes4 sel) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        bytes32 idx = r.indices(s, r.argCountChoice());
        vm.assume(_wouldSucceed(abi.encodeCall(RefCB.buildInputs, (s, sel, idx))));
        bytes memory expected = RefCommandBuilder.buildInputs(s, sel, idx);

        bytes memory snap = _snapshot();
        uint256 fmpBefore = _fmp();
        bytes memory got = s.buildInputs(sel, idx);
        uint256 fmpAfter = _fmp();

        assertEq(_firstDiff(snap, 0, 0), 0, "pre-existing memory modified");
        assertGe(_ptr(got), fmpBefore, "result not freshly allocated");
        assertLe(_ptr(got) + 32 + got.length, fmpAfter, "result extends past FMP");
        assertEq(got, expected);
    }

    /// SPEC 5.1, M1: writeOutputs changes only the designated slot word (and R's first word in
    /// the dynamic case); every other slot keeps the same pointer and contents.  Excludes [B2].
    function testFuzz_writeOutputs_memorySafety(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        uint8 o = _outIndex(r, s.length);
        vm.assume(o != 0xfe); // whole-state replacement is a fresh abi.decode; covered by diff test
        vm.assume(!_isB2(o, s.length)); // [B2]
        bytes memory out = _output(r);
        vm.assume(_wouldSucceed(abi.encodeCall(RefCB.writeOutputs, (s, bytes1(o), out))));
        bytes[] memory expected = RefCommandBuilder.writeOutputs(s, bytes1(o), out);
        bytes32 expectedHash = keccak256(abi.encode(expected));

        uint256 slotAddr = o == 0xff ? 0 : _ptr(s) + 32 + 32 * (o & 0x7f);
        // dynamic case rewrites R's first data word in place (CommandBuilder.sol:123)
        uint256 outWord = (o != 0xff && (o & 0x80) != 0) ? _ptr(out) + 32 : 0;

        bytes memory snap = _snapshot();
        uint256 fmpBefore = _fmp();
        bytes[] memory got = s.writeOutputs(bytes1(o), out);
        assertGe(_fmp(), fmpBefore, "FMP decreased");
        assertEq(_firstDiff(snap, slotAddr, outWord), 0, "memory outside slot/R-head modified");
        assertEq(_ptr(got), _ptr(s), "array must be updated in place");
        assertEq(keccak256(abi.encode(got)), expectedHash, "result differs from reference");
    }

    /// SPEC 5.2, M1: writeTuple changes only the designated slot word.
    function testFuzz_writeTuple_memorySafety(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        uint8 o = s.length > 0 && r.chance(90) ? uint8(r.below(s.length)) : 0xff;
        bytes memory out = _output(r);
        bytes[] memory expected = RefCommandBuilder.writeTuple(s, bytes1(o), out);
        bytes32 expectedHash = keccak256(abi.encode(expected));

        uint256 slotAddr = o == 0xff ? 0 : _ptr(s) + 32 + 32 * o;
        bytes memory snap = _snapshot();
        uint256 fmpBefore = _fmp();
        s.writeTuple(bytes1(o), out);
        assertGe(_fmp(), fmpBefore, "FMP decreased");
        assertEq(_firstDiff(snap, slotAddr, 0), 0, "memory outside slot modified");
        assertEq(keccak256(abi.encode(s)), expectedHash, "result differs from reference");
    }

    /// SPEC 5.3: o == END_OF_ARGS leaves state untouched for both output paths.
    function testFuzz_noOutput_leavesStateUntouched(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        bytes memory out = r.randBytes(r.edgeLen());
        bytes32 h = keccak256(abi.encode(s));
        bytes memory snap = _snapshot();
        s.writeOutputs(bytes1(0xff), out);
        s.writeTuple(bytes1(0xff), out);
        assertEq(_firstDiff(snap, 0, 0), 0);
        assertEq(keccak256(abi.encode(s)), h);
    }
}
