// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

// Phase 0 probes. Each test asserts the behaviour required by docs/formal/SPEC.md.
// Failing tests here are candidate bugs and are written up in SPEC.md section 7.

import "forge-std/Test.sol";
import "src/test/TestableVM.sol";
import "src/CommandBuilder.sol";
import "src/Libraries/Math.sol";
import "src/Libraries/Strings.sol";

contract ProbeTarget {
    error NoArgs();
    error OneArg(uint256 x);

    function failNoArgs() external pure { revert NoArgs(); }
    function failOneArg() external pure { revert OneArg(0x1234); }
    function failPanic() external pure { assert(false); }
    function failEmpty() external pure { revert(); }
    function failString() external pure { revert("boom"); }
    error TwoArgs(uint256 a, uint256 b);
    function failTwoArgsHuge() external pure { revert TwoArgs(1, type(uint256).max); }
    function failTwoArgsSmall() external pure { revert TwoArgs(1, 3); }
    function ok() external pure returns (uint256) { return 1; }
}

contract Phase0Probes is Test {
    using CommandBuilder for bytes[];

    TestableVM vm_;
    Math math;
    Strings strings;
    ProbeTarget target;

    function setUp() public {
        vm_ = new TestableVM();
        math = new Math();
        strings = new Strings();
        target = new ProbeTarget();
    }

    function _cmd(bytes4 sel, uint8 flags, bytes6 ins, uint8 out, address t) internal pure returns (bytes32) {
        return bytes32(abi.encodePacked(sel, flags, ins, out, t));
    }

    // ---------------------------------------------------------------- P1
    // SPEC 3.2: with FLAG_EXTENDED_COMMAND the *next* command word is the 32-byte index list.
    function test_P1_extendedCommandUsesNextWordAsIndices() public {
        bytes32[] memory commands = new bytes32[](2);
        commands[0] = _cmd(Math.add.selector, 0x80 | 0x01, bytes6(0), 0x02, address(math));
        commands[1] = bytes32(abi.encodePacked(uint8(0), uint8(1), bytes30(type(uint240).max)));

        bytes[] memory state = new bytes[](3);
        state[0] = abi.encode(uint256(2));
        state[1] = abi.encode(uint256(3));
        state[2] = abi.encode(uint256(0));

        bytes[] memory out = vm_.execute(commands, state);
        assertEq(abi.decode(out[2], (uint256)), 5);
    }

    // ---------------------------------------------------------------- P2
    // SPEC 4.3/6: an output index outside the state array must revert, never write out of bounds.
    function test_P2a_dynamicOutputOutOfRange_library() public {
        bytes[] memory state = new bytes[](1);
        bytes memory victim = abi.encode(uint256(0xdead)); // allocated directly after `state`
        state[0] = victim;
        bytes memory output = abi.encode(bytes("hi"));

        uint256 sp; uint256 vp;
        assembly { sp := state vp := victim }
        assertEq(vp, sp + 64, "layout precondition");

        // index 0x81 = dynamic, slot 1; state.length == 1.
        try this.extWriteOutputs(state, bytes1(0x81), output) {
            fail("expected revert for out-of-range dynamic output index");
        } catch {}
    }

    function extWriteOutputs(bytes[] memory state, bytes1 idx, bytes memory output)
        external pure returns (bytes[] memory, bytes memory victimAfter)
    {
        state = state.writeOutputs(idx, output);
        victimAfter = state[0];
    }

    // Same thing in-frame so the corrupted neighbour is observable.
    function test_P2b_dynamicOutputOutOfRange_corruptsNeighbour() public {
        bytes[] memory state = new bytes[](1);
        bytes memory victim = abi.encode(uint256(0xdead));
        state[0] = victim;
        bytes memory output = abi.encode(bytes("hi"));
        state.writeOutputs(bytes1(0x81), output); // should revert; does not
        assertEq(victim.length, 32, "neighbouring allocation was overwritten");
    }

    // End-to-end through the VM.
    function test_P2c_dynamicOutputOutOfRange_vm() public {
        bytes32[] memory commands = new bytes32[](1);
        // strcat(state[0], state[1]) -> dynamic output slot 2, but state.length == 2
        commands[0] = _cmd(Strings.strcat.selector, 0x01, bytes6(0x8081ffffffff), 0x82, address(strings));
        bytes[] memory state = new bytes[](2);
        state[0] = abi.encodePacked(uint256(1), bytes32("a"));
        state[1] = abi.encodePacked(uint256(1), bytes32("b"));

        try vm_.execute(commands, state) returns (bytes[] memory out) {
            emit log_named_uint("out.length", out.length);
            emit log_named_uint("out[0].length (was 64)", out[0].length);
            fail("expected revert for out-of-range dynamic output index");
        } catch {}
    }

    // ---------------------------------------------------------------- P3
    // SPEC 5: target revert data must be surfaced faithfully (or at least without reading
    // memory outside the returned buffer).
    function _runFail(bytes4 sel) internal returns (bytes memory) {
        bytes32[] memory commands = new bytes32[](1);
        commands[0] = _cmd(sel, 0x01, bytes6(0xffffffffffff), 0xff, address(target));
        (bool ok, bytes memory ret) = address(vm_).call(
            abi.encodeWithSelector(TestableVM.execute.selector, commands, new bytes[](0))
        );
        assertFalse(ok);
        return ret;
    }

    function _decodeExecFailed(bytes memory ret) internal pure returns (uint256 i, address t, string memory m) {
        require(bytes4(ret) == VM.ExecutionFailed.selector, "not ExecutionFailed");
        bytes memory body = new bytes(ret.length - 4);
        for (uint256 k; k < body.length; ++k) body[k] = ret[k + 4];
        (i, t, m) = abi.decode(body, (uint256, address, string));
    }

    function test_P3a_revertString() public {
        (, , string memory m) = _decodeExecFailed(_runFail(ProbeTarget.failString.selector));
        assertEq(m, "boom");
    }

    function test_P3b_revertEmpty() public {
        (, , string memory m) = _decodeExecFailed(_runFail(ProbeTarget.failEmpty.selector));
        assertEq(m, "Unknown");
    }

    function test_P3c_revertCustomErrorNoArgs() public {
        bytes memory ret = _runFail(ProbeTarget.failNoArgs.selector);
        emit log_named_bytes("raw", ret);
        (, , string memory m) = _decodeExecFailed(ret);
        emit log_named_bytes("message", bytes(m));
        // Characterisation only (spec decision pending, SPEC.md B3): the payload is dropped and the
        // message is whatever word lies 36 bytes into the buffer; here that word is zero -> "Unknown".
        assertEq(m, "Unknown");
    }

    function test_P3d_revertPanic() public {
        bytes memory ret = _runFail(ProbeTarget.failPanic.selector);
        emit log_named_bytes("raw", ret);
        (, , string memory m) = _decodeExecFailed(ret);
        emit log_named_bytes("message", bytes(m));
        // Characterisation only (spec decision pending, SPEC.md B3): the payload is dropped and the
        // message is whatever word lies 36 bytes into the buffer; here that word is zero -> "Unknown".
        assertEq(m, "Unknown");
    }

    function test_P3e_revertCustomErrorOneArg() public {
        bytes memory ret = _runFail(ProbeTarget.failOneArg.selector);
        emit log_named_bytes("raw", ret);
        (, , string memory m) = _decodeExecFailed(ret);
        emit log_named_bytes("message", bytes(m));
        // Characterisation only (spec decision pending, SPEC.md B3): the payload is dropped and the
        // message is whatever word lies 36 bytes into the buffer; here that word is zero -> "Unknown".
        assertEq(m, "Unknown");
    }

    // Custom error whose 2nd word is huge: the shifted pointer reads it as a string length.
    function test_P3f_revertCustomErrorHugeSecondWord() public {
        bytes32[] memory commands = new bytes32[](1);
        commands[0] = _cmd(ProbeTarget.failTwoArgsHuge.selector, 0x01, bytes6(0xffffffffffff), 0xff, address(target));
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = address(vm_).call{gas: 5_000_000}(
            abi.encodeWithSelector(TestableVM.execute.selector, commands, new bytes[](0))
        );
        emit log_named_uint("gas used", g - gasleft());
        emit log_named_bytes("ret", ret);
        assertFalse(ok);
        assertEq(bytes4(ret), VM.ExecutionFailed.selector, "expected clean ExecutionFailed, got OOG/other");
    }

    // Custom error whose 2nd word is 3: message is 3 bytes taken from *after* the payload.
    function test_P3g_revertCustomErrorSmallSecondWord() public {
        bytes memory ret = _runFail(ProbeTarget.failTwoArgsSmall.selector);
        (, , string memory m) = _decodeExecFailed(ret);
        emit log_named_bytes("message", bytes(m));
    }

    // ---------------------------------------------------------------- P4
    // SPEC 5: ExecutionFailed.command_index identifies the failing command.
    function test_P4_commandIndexReported() public {
        bytes32[] memory commands = new bytes32[](2);
        commands[0] = _cmd(ProbeTarget.ok.selector, 0x01, bytes6(0xffffffffffff), 0xff, address(target));
        commands[1] = _cmd(ProbeTarget.failString.selector, 0x01, bytes6(0xffffffffffff), 0xff, address(target));
        (bool ok, bytes memory ret) = address(vm_).call(
            abi.encodeWithSelector(TestableVM.execute.selector, commands, new bytes[](0))
        );
        assertFalse(ok);
        (uint256 i, , ) = _decodeExecFailed(ret);
        assertEq(i, 1);
    }
}
