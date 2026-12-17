// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "./utils/ScriptDiff.sol";
import "./harness/Harnesses.sol";
import "src/CommandBuilder.sol";

/// Spec-correct properties that the production code currently VIOLATES (docs/formal/SPEC.md §8).
/// Every test here asserts the SPEC behaviour and is expected to FAIL until the bug is fixed.
/// Excluded from the default profile via `no_match_contract`; run with:
///     forge test --match-contract KnownBugs
/// CI (scripts/check-known-bugs.sh) asserts that each listed test still fails, so a fix (or an
/// accidental behaviour change) is noticed and this file is updated deliberately.
contract KnownBugs is ScriptDiff {
    using Gen for Gen.Rng;
    using CommandBuilder for bytes[];

    RealCB realCB;
    RefCB refCB;

    function setUp() public override {
        super.setUp();
        realCB = new RealCB();
        refCB = new RefCB();
    }

    function _cmd(bytes4 sel, uint8 flags, bytes6 ins, uint8 out, address t) internal pure returns (bytes32) {
        return bytes32(abi.encodePacked(sel, flags, ins, out, t));
    }

    function _run(bytes32[] memory cmds, bytes[] memory s) internal returns (bool, bytes memory) {
        return address(vm_).call{gas: 5_000_000}(abi.encodeWithSelector(TestableVM.execute.selector, cmds, s));
    }

    // ================================================================ B1 extended commands

    /// Minimal repro: add(s0, s1) -> s2 using an extended command.
    function test_B1_extendedCommandUsesNextWord() public {
        bytes32[] memory cmds = new bytes32[](2);
        cmds[0] = _cmd(Shapes.add.selector, 0x80 | 0x01, bytes6(0), 0x02, address(shapes));
        cmds[1] = bytes32(abi.encodePacked(uint8(0), uint8(1), bytes30(type(uint240).max)));
        bytes[] memory s = new bytes[](3);
        s[0] = abi.encode(uint256(2));
        s[1] = abi.encode(uint256(3));
        (bool ok, bytes memory ret) = _run(cmds, s);
        assertTrue(ok, "extended command reverted");
        assertEq(abi.decode(abi.decode(ret, (bytes[]))[2], (uint256)), 5);
    }

    /// SPEC 6.4: an extended command with no following index word must revert.
    function test_B1_trailingExtendedCommandReverts() public {
        bytes32[] memory cmds = new bytes32[](1);
        // selector 0xffffffff makes the (buggy) self-read stop at once, so the call itself succeeds
        cmds[0] = _cmd(bytes4(0xffffffff), 0x80 | 0x01, bytes6(0), 0xff, address(echo));
        (bool ok,) = _run(cmds, new bytes[](0));
        assertFalse(ok, "trailing extended command executed");
    }

    function testFuzz_B1_scriptsWithExtendedCommands(uint256 seed) public {
        _compare(seed, Opts({allowExtended: true, allowDynamicOutOfRange: false, strictFailureData: false}));
    }

    // ================================================================ B2 dynamic output OOB

    function test_B2_dynamicOutputOutOfRange_reverts() public {
        bytes[] memory s = new bytes[](1);
        s[0] = abi.encode(uint256(0xdead));
        (bool ok,) = address(realCB).call(abi.encodeCall(RealCB.writeOutputs, (s, bytes1(0x81), abi.encode(bytes("hi")))));
        assertFalse(ok, "out-of-range dynamic output did not revert");
    }

    /// In-frame repro showing the neighbouring allocation is overwritten. Spec: revert, or (if
    /// it does not revert) leave the neighbour intact.
    function test_B2_dynamicOutputOutOfRange_corruptsNeighbour() public {
        try this.b2InFrame() returns (uint256 victimLen) {
            assertEq(victimLen, 32, "neighbouring allocation overwritten");
        } catch {}
    }

    function b2InFrame() external pure returns (uint256) {
        bytes[] memory s = new bytes[](1);
        bytes memory victim = abi.encode(uint256(0xdead)); // allocated right after `s`
        s[0] = victim;
        s.writeOutputs(bytes1(0x81), abi.encode(bytes("hi")));
        return victim.length;
    }

    /// Through the VM: strcat-like `cat` into slot 2 of a 2-slot state.
    function test_B2_dynamicOutputOutOfRange_vm() public {
        bytes32[] memory cmds = new bytes32[](1);
        cmds[0] = _cmd(Shapes.cat.selector, 0x01, bytes6(0x8081ffffffff), 0x82, address(shapes));
        bytes[] memory s = new bytes[](2);
        s[0] = Gen.tailOf("a");
        s[1] = Gen.tailOf("b");
        (bool ok,) = _run(cmds, s);
        assertFalse(ok, "VM accepted out-of-range dynamic output (and returned corrupted state)");
    }

    function testFuzz_B2_writeOutputsUnrestricted(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(6);
        uint8 o = uint8(0x80 | r.below(126));
        bytes memory out = abi.encode(r.randBytes(r.edgeLen()));
        bytes memory cd = abi.encodeCall(RealCB.writeOutputs, (s, bytes1(o), out));
        (bool okA, bytes memory a) = address(realCB).call(cd);
        (bool okB, bytes memory b) = address(refCB).call(cd);
        assertEq(okA, okB, "success differs");
        assertEq(a, b, "returndata differs");
    }

    function testFuzz_B2_scriptsUnrestricted(uint256 seed) public {
        _compare(seed, Opts({allowExtended: false, allowDynamicOutOfRange: true, strictFailureData: false}));
    }

    // ================================================================ B3 revert data decoding

    function _isSubstring(bytes memory needle, bytes memory hay) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i + needle.length <= hay.length; ++i) {
            bool m = true;
            for (uint256 j; j < needle.length && m; ++j) m = hay[i + j] == needle[j];
            if (m) return true;
        }
        return false;
    }

    function _revertWith(bytes memory d) internal returns (bool ok, bytes memory ret) {
        bytes32[] memory cmds = new bytes32[](1);
        cmds[0] = _cmd(Shapes.failRaw.selector, 0x01, bytes6(0x80ffffffffff), 0xff, address(shapes));
        bytes[] memory s = new bytes[](1);
        s[0] = Gen.tailOf(d);
        return _run(cmds, s);
    }

    /// Minimal repro: TwoArgs(1, 2^256-1) -> MemoryOOG instead of ExecutionFailed.
    function test_B3_customErrorWithLargeSecondWord() public {
        (bool ok, bytes memory ret) = _revertWith(abi.encodeWithSignature("TwoArgs(uint256,uint256)", 1, type(uint256).max));
        assertFalse(ok);
        assertEq(bytes4(ret), VM.ExecutionFailed.selector, "not a clean ExecutionFailed (out of gas?)");
    }

    /// SPEC 6.1 minimum: any revert data D yields a clean ExecutionFailed whose message is
    /// "Unknown" or a substring of D.
    function testFuzz_B3_anyRevertDataGivesCleanFailure(bytes memory d) public {
        (bool ok, bytes memory ret) = _revertWith(d);
        assertFalse(ok);
        (bool ef,,, string memory m) = _failure(ret);
        assertTrue(ef, "not a clean ExecutionFailed");
        assertTrue(
            keccak256(bytes(m)) == keccak256("Unknown") || _isSubstring(bytes(m), d),
            "message contains bytes that are not in the revert data"
        );
    }

    // ================================================================ B4 command_index

    function test_B4_commandIndexReported() public {
        bytes32[] memory cmds = new bytes32[](2);
        cmds[0] = _cmd(Shapes.nothing.selector, 0x01, bytes6(0xffffffffffff), 0xff, address(shapes));
        cmds[1] = _cmd(Shapes.failEmpty.selector, 0x01, bytes6(0xffffffffffff), 0xff, address(shapes));
        (bool ok, bytes memory ret) = _run(cmds, new bytes[](0));
        assertFalse(ok);
        (, uint256 i,,) = _failure(ret);
        assertEq(i, 1);
    }

    function testFuzz_B4_strictScripts(uint256 seed) public {
        _compare(seed, Opts({allowExtended: false, allowDynamicOutOfRange: false, strictFailureData: true}));
    }

    // ================================================================ H1 short dynamic output

    /// Library-level only: |R| < 32 with stale memory reading as 0x20 is accepted, and the stored
    /// element gets length |R| - 32 (underflow). Not reproduced through the VM (see VMEndToEnd).
    function test_H1_shortDynamicOutputWithDirtyMemory() public {
        try this.h1InFrame() {
            fail("accepted a 1-byte return value as a dynamic output");
        } catch {}
    }

    function h1InFrame() external pure {
        bytes memory out = abi.encode(uint256(32));
        assembly {
            mstore(out, 1) // R is 1 byte long; the rest of its first word still reads as 0x20
        }
        bytes[] memory s = new bytes[](1);
        s.writeOutputs(bytes1(0x80), out);
    }
}
