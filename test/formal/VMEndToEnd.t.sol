// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "forge-std/Test.sol";
import "src/test/TestableVM.sol";
import "./mocks/Targets.sol";
import "./ref/RefCommandBuilder.sol";
import "./utils/Gen.sol";

/// Exposes _execute to an *internal* caller to observe aliasing (H7).
contract InternalCallerVM is VM {
    function run(bytes32[] calldata cmds, bytes[] memory state)
        external
        returns (bytes memory callerSlot0, uint256 callerLen, uint256 returnedLen)
    {
        bytes[] memory returned = _execute(cmds, state);
        return (state[0], state.length, returned.length);
    }
}

/// End-to-end tests of VM._execute through TestableVM against small mock targets (SPEC 3, 5, 6).
contract VMEndToEndTest is Test {
    using Gen for Gen.Rng;
    TestableVM vm_;
    Echo echo;
    Shapes shapes;
    Ctx ctx;

    uint8 constant DELEGATE = 0x00;
    uint8 constant CALL = 0x01;
    uint8 constant STATIC = 0x02;
    uint8 constant VALUE = 0x03;
    uint8 constant TUP = 0x40;

    function setUp() public {
        vm_ = new TestableVM();
        echo = new Echo();
        shapes = new Shapes();
        ctx = new Ctx();
    }

    // ---------------------------------------------------------------- helpers

    function _cmd(bytes4 sel, uint8 flags, bytes memory ins, uint8 out, address t) internal pure returns (bytes32) {
        require(ins.length <= 6);
        bytes memory six = new bytes(6);
        for (uint256 i; i < 6; ++i) six[i] = i < ins.length ? ins[i] : bytes1(0xff);
        return bytes32(abi.encodePacked(sel, flags, six, out, t));
    }

    function _one(bytes32 c) internal pure returns (bytes32[] memory cs) {
        cs = new bytes32[](1);
        cs[0] = c;
    }

    function _run(bytes32[] memory cs, bytes[] memory s) internal returns (bool ok, bytes memory ret) {
        (ok, ret) = address(vm_).call(abi.encodeWithSelector(TestableVM.execute.selector, cs, s));
    }

    function _exec(bytes32[] memory cs, bytes[] memory s) internal returns (bytes[] memory) {
        (bool ok, bytes memory ret) = _run(cs, s);
        if (!ok) {
            assembly { revert(add(ret, 32), mload(ret)) }
        }
        return abi.decode(ret, (bytes[]));
    }

    function _untuple(bytes memory b) internal pure returns (bytes memory) {
        return RefCommandBuilder.dropFirstWord(b);
    }

    function _decodeFailure(bytes memory ret) internal pure returns (uint256 i, address t, string memory m) {
        assertEq(bytes4(ret), VM.ExecutionFailed.selector, "not ExecutionFailed");
        bytes memory body = new bytes(ret.length - 4);
        for (uint256 k; k < body.length; ++k) body[k] = ret[k + 4];
        (i, t, m) = abi.decode(body, (uint256, address, string));
    }

    // ---------------------------------------------------------------- call types (SPEC 3.3)

    function test_delegatecall_runsInVmContext() public {
        bytes[] memory s = new bytes[](1);
        s = _exec(_one(_cmd(Ctx.whoami.selector, DELEGATE | TUP, "", 0, address(ctx))), s);
        (address self, address sender, uint256 value) = abi.decode(_untuple(s[0]), (address, address, uint256));
        assertEq(self, address(vm_));
        assertEq(sender, address(this));
        assertEq(value, 0);
    }

    function test_call_runsInTargetContext() public {
        bytes[] memory s = new bytes[](1);
        s = _exec(_one(_cmd(Ctx.whoami.selector, CALL | TUP, "", 0, address(ctx))), s);
        (address self, address sender, uint256 value) = abi.decode(_untuple(s[0]), (address, address, uint256));
        assertEq(self, address(ctx));
        assertEq(sender, address(vm_));
        assertEq(value, 0);
    }

    function test_call_canWrite() public {
        bytes[] memory s = new bytes[](1);
        s = _exec(_one(_cmd(Ctx.poke.selector, CALL, "", 0, address(ctx))), s);
        assertEq(abi.decode(s[0], (uint256)), 1);
        assertEq(ctx.writes(), 1);
    }

    function test_staticcall_view() public {
        bytes[] memory s = new bytes[](1);
        s = _exec(_one(_cmd(Ctx.viewWhoami.selector, STATIC | TUP, "", 0, address(ctx))), s);
        (address self, address sender) = abi.decode(_untuple(s[0]), (address, address));
        assertEq(self, address(ctx));
        assertEq(sender, address(vm_));
    }

    function test_staticcall_cannotWrite() public {
        (bool ok, bytes memory ret) = _run(_one(_cmd(Ctx.poke.selector, STATIC, "", 0xff, address(ctx))), new bytes[](0));
        assertFalse(ok);
        (, address t, string memory m) = _decodeFailure(ret);
        assertEq(t, address(ctx));
        assertEq(m, "Unknown"); // SSTORE in static context reverts without data
        assertEq(ctx.writes(), 0);
    }

    // ---------------------------------------------------------------- value calls (SPEC 3.3)

    function testFuzz_valueCall_sendsValue(uint96 value, uint8 valueSlot) public {
        valueSlot = uint8(bound(valueSlot, 0, 3));
        vm.deal(address(vm_), value);
        bytes[] memory s = new bytes[](4);
        for (uint256 i; i < 4; ++i) s[i] = abi.encode(uint256(0xdead));
        s[valueSlot] = abi.encode(uint256(value));
        bytes memory ins = abi.encodePacked(valueSlot);
        uint8 outSlot = (valueSlot + 1) % 4;
        s = _exec(_one(_cmd(Ctx.whoami.selector, VALUE | TUP, ins, outSlot, address(ctx))), s);
        (address self, address sender, uint256 got) = abi.decode(_untuple(s[outSlot]), (address, address, uint256));
        assertEq(self, address(ctx));
        assertEq(sender, address(vm_));
        assertEq(got, value);
        assertEq(address(ctx).balance, value);
    }

    /// Value call: the remaining index bytes are the call arguments, shifted left by one.
    function testFuzz_valueCall_argsAfterValueSlot(uint96 value, uint256 a, uint256 seed) public {
        vm.deal(address(vm_), value);
        Gen.Rng memory r = Gen.init(seed);
        bytes memory d = r.randBytes(r.edgeLen());
        bytes[] memory s = new bytes[](4);
        s[0] = abi.encode(uint256(value));
        s[1] = abi.encode(a);
        s[2] = Gen.tailOf(d);
        bytes4 sel = bytes4(uint32(r.next()));
        s = _exec(_one(_cmd(sel, VALUE | TUP, hex"00018201", 3, address(echo))), s);
        assertEq(_untuple(s[3]), abi.encodeWithSelector(sel, a, d, a), "calldata seen by target");
        assertEq(address(echo).balance, value);
    }

    function testFuzz_valueCall_rejectsNonWordValue(uint8 len) public {
        vm.assume(len != 32);
        bytes[] memory s = new bytes[](1);
        s[0] = new bytes(len);
        (bool ok, bytes memory ret) = _run(_one(_cmd(Ctx.whoami.selector, VALUE, hex"00", 0xff, address(ctx))), s);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Error(string)", "_execute: value call has no value indicated."));
    }

    function test_valueCall_valueSlotOutOfRange() public {
        (bool ok, bytes memory ret) = _run(_one(_cmd(Ctx.whoami.selector, VALUE, hex"05", 0xff, address(ctx))), new bytes[](2));
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Panic(uint256)", 0x32));
    }

    function test_valueCall_toNonPayableFails() public {
        vm.deal(address(vm_), 1);
        bytes[] memory s = new bytes[](1);
        s[0] = abi.encode(uint256(1));
        (bool ok, bytes memory ret) = _run(_one(_cmd(Ctx.nonPayable.selector, VALUE, hex"00", 0xff, address(ctx))), s);
        assertFalse(ok);
        (, address t,) = _decodeFailure(ret);
        assertEq(t, address(ctx));
    }

    // ---------------------------------------------------------------- reverts (SPEC 6.1)

    function testFuzz_revert_errorStringPropagates(string memory m, uint8 ct) public {
        ct = uint8(bound(ct, 0, 2));
        bytes[] memory s = new bytes[](1);
        s[0] = Gen.tailOf(bytes(m));
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.failString.selector, ct, hex"80", 0xff, address(shapes))), s);
        assertFalse(ok);
        (, address t, string memory got) = _decodeFailure(ret);
        assertEq(t, address(shapes));
        // SPEC 6.1 (revised): an empty reason is reported as "Unknown", same as empty revert data.
        assertEq(got, bytes(m).length == 0 ? "Unknown" : m);
    }

    function test_revert_emptyIsUnknown() public {
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.failEmpty.selector, CALL, "", 0xff, address(shapes))), new bytes[](0));
        assertFalse(ok);
        (, address t, string memory m) = _decodeFailure(ret);
        assertEq(t, address(shapes));
        assertEq(m, "Unknown");
    }

    // ---------------------------------------------------------------- return shapes (SPEC 5)

    function testFuzz_return_static(uint256 x, uint8 ct) public {
        ct = uint8(bound(ct, 0, 2));
        bytes[] memory s = new bytes[](2);
        s[0] = abi.encode(x);
        s = _exec(_one(_cmd(Shapes.word.selector, ct, hex"00", 1, address(shapes))), s);
        assertEq(s[1], abi.encode(x));
        assertEq(s[0], abi.encode(x));
    }

    function testFuzz_return_dynamic(uint256 seed, uint8 ct) public {
        ct = uint8(bound(ct, 0, 2));
        Gen.Rng memory r = Gen.init(seed);
        bytes memory d = r.randBytes(r.edgeLen());
        bytes[] memory s = new bytes[](2);
        s[0] = Gen.tailOf(d);
        s[1] = hex"01";
        s = _exec(_one(_cmd(Shapes.blob.selector, ct, hex"80", 0x81, address(shapes))), s);
        assertEq(s[1], Gen.tailOf(d));
        assertEq(s[0], Gen.tailOf(d));
    }

    function testFuzz_return_none_ignored(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(6);
        bytes32 h = keccak256(abi.encode(s));
        s = _exec(_one(_cmd(Shapes.nothing.selector, CALL, "", 0xff, address(shapes))), s);
        assertEq(keccak256(abi.encode(s)), h);
    }

    function test_return_noneIntoStaticSlotReverts() public {
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.nothing.selector, CALL, "", 0, address(shapes))), new bytes[](1));
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Error(string)", "Only one return value permitted (static)"));
    }

    /// Empty return data into a dynamic slot. Exercises H1 (reads past R) through the real VM.
    function test_return_noneIntoDynamicSlotReverts() public {
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.nothing.selector, CALL, "", 0x80, address(shapes))), new bytes[](1));
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Error(string)", "Only one return value permitted (variable)"));
    }

    /// Short raw return data (1..31 bytes) into a dynamic slot must revert (H1).
    function testFuzz_return_shortRawIntoDynamicSlotReverts(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes memory raw = r.randBytes(1 + r.below(31));
        bytes[] memory s = new bytes[](1);
        s[0] = Gen.tailOf(raw);
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.returnRaw.selector, CALL, hex"80", 0x80, address(shapes))), s);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Error(string)", "Only one return value permitted (variable)"));
    }

    function testFuzz_return_tuple(uint256 a, uint256 b) public {
        bytes[] memory s = new bytes[](3);
        s[0] = abi.encode(a);
        s[1] = abi.encode(b);
        s = _exec(_one(_cmd(Shapes.pair.selector, CALL | TUP, hex"0001", 2, address(shapes))), s);
        assertEq(s[2], bytes.concat(abi.encode(uint256(64)), abi.encode(b, a)));
    }

    function test_return_tupleIntoStaticSlotReverts() public {
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.pair.selector, CALL, hex"0000", 0, address(shapes))), _words(1));
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Error(string)", "Only one return value permitted (static)"));
    }

    function testFuzz_return_wholeState(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(6);
        bytes32 h = keccak256(abi.encode(s));
        // states(state) -> state, round-tripped through USE_STATE in and out
        s = _exec(_one(_cmd(Shapes.states.selector, CALL, hex"fe", 0xfe, address(shapes))), s);
        assertEq(keccak256(abi.encode(s)), h);
    }

    function _words(uint256 n) internal pure returns (bytes[] memory s) {
        s = new bytes[](n);
        for (uint256 i; i < n; ++i) s[i] = abi.encode(i);
    }

    // ---------------------------------------------------------------- multi-command scripts

    /// Outputs feed later inputs: static chain, dynamic chain, tuple and whole-state in one script.
    function testFuzz_script_chain(uint128 a, uint128 b, uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes memory d = r.randBytes(r.edgeLen());
        bytes[] memory s = new bytes[](7);
        s[0] = abi.encode(uint256(a));
        s[1] = abi.encode(uint256(b));
        s[2] = Gen.tailOf(d);

        bytes32[] memory cs = new bytes32[](6);
        cs[0] = _cmd(Shapes.add.selector, DELEGATE, hex"0001", 3, address(shapes));     // s3 = a+b
        cs[1] = _cmd(Shapes.add.selector, STATIC, hex"0303", 3, address(shapes));       // s3 = 2(a+b)
        cs[2] = _cmd(Shapes.blob.selector, CALL, hex"82", 0x84, address(shapes));       // s4 = d
        cs[3] = _cmd(Shapes.cat.selector, CALL, hex"8482", 0x85, address(shapes));      // s5 = d||d
        cs[4] = _cmd(Shapes.pair.selector, CALL | TUP, hex"0300", 6, address(shapes));  // s6 = tuple(a, s3)
        cs[5] = _cmd(Shapes.states.selector, STATIC, hex"fe", 0xfe, address(shapes));   // identity on state

        s = _exec(cs, s);
        uint256 sum2 = 2 * (uint256(a) + uint256(b));
        assertEq(s[0], abi.encode(uint256(a)));
        assertEq(s[1], abi.encode(uint256(b)));
        assertEq(s[2], Gen.tailOf(d));
        assertEq(s[3], abi.encode(sum2));
        assertEq(s[4], Gen.tailOf(d));
        assertEq(s[5], Gen.tailOf(bytes.concat(d, d)));
        assertEq(s[6], bytes.concat(abi.encode(uint256(64)), abi.encode(uint256(a), sum2)));
    }

    function test_script_emptyCommandsReturnsStateUnchanged() public {
        bytes[] memory s = _words(5);
        bytes32 h = keccak256(abi.encode(s));
        s = _exec(new bytes32[](0), s);
        assertEq(keccak256(abi.encode(s)), h);
    }

    // ---------------------------------------------------------------- decoding details

    /// SPEC 3.2/3.3: target, selector and short indices are taken from the right bytes, for every
    /// call type; reserved flag bits (0x04..0x20) are ignored (H4). Echo returns its calldata.
    function testFuzz_decode_echoSeesExactCalldata(uint256 seed, uint8 ct, uint8 reserved) public {
        ct = uint8(bound(ct, 0, 2));
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = new bytes[](4);
        s[0] = abi.encode(r.next());
        s[1] = r.randTail();
        s[2] = abi.encode(r.next());
        bytes memory ins = new bytes(r.below(7));
        for (uint256 i; i < ins.length; ++i) {
            uint256 p = r.below(4);
            ins[i] = p == 0 ? bytes1(0x00) : p == 1 ? bytes1(0x81) : p == 2 ? bytes1(0x02) : bytes1(0xfe);
        }
        bytes4 sel = bytes4(uint32(r.next()));
        uint8 flags = ct | TUP | (reserved & 0x3c);
        s = _exec(_one(_cmd(sel, flags, ins, 3, address(echo))), s);

        bytes[] memory s0 = new bytes[](4);
        s0[0] = s[0]; s0[1] = s[1]; s0[2] = s[2]; s0[3] = "";
        bytes memory idx = new bytes(32);
        for (uint256 j; j < 32; ++j) idx[j] = j < ins.length ? ins[j] : bytes1(0xff);
        assertEq(_untuple(s[3]), RefCommandBuilder.buildInputs(s0, sel, bytes32(idx)));
    }

    /// SPEC 6.3 through the VM: input slots >= n revert with Panic(0x32).
    function testFuzz_inputOutOfRangeReverts(uint8 n, uint8 slot, bool dyn) public {
        n = uint8(bound(n, 0, 6));
        slot = uint8(bound(slot, n, 0x7d));
        bytes[] memory s = _words(n);
        bytes memory ins = abi.encodePacked(dyn ? (0x80 | slot) : slot);
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.word.selector, CALL, ins, 0xff, address(shapes))), s);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Panic(uint256)", 0x32));
    }

    /// SPEC 6.3: static and tuple output slots >= n revert with Panic(0x32).
    function testFuzz_staticAndTupleOutputOutOfRangeReverts(uint8 n, uint8 slot, bool tup) public {
        n = uint8(bound(n, 1, 6));
        slot = uint8(bound(slot, n, tup ? 0xfe : 0x7f));
        bytes[] memory s = _words(n);
        uint8 flags = CALL | (tup ? TUP : 0);
        (bool ok, bytes memory ret) = _run(_one(_cmd(Shapes.word.selector, flags, hex"00", slot, address(shapes))), s);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("Panic(uint256)", 0x32));
    }

    // ---------------------------------------------------------------- integration notes

    /// H7 (characterisation): _execute updates the caller's array in place for slot outputs but
    /// REPLACES it for USE_STATE outputs. Callers must use the return value, never their own
    /// `state` variable, after _execute.
    function test_note_H7_executeAliasesCallerState() public {
        InternalCallerVM ivm = new InternalCallerVM();
        bytes[] memory s = _words(2);

        bytes32[] memory cs = _one(_cmd(Shapes.word.selector, CALL, hex"01", 0, address(shapes)));
        (bytes memory slot0,,) = ivm.run(cs, s);
        assertEq(slot0, abi.encode(uint256(1)), "slot output is visible through the caller's array");

        // states(state ++ ...) via USE_STATE replaces the array; the caller's copy is stale.
        cs = new bytes32[](2);
        cs[0] = _cmd(Shapes.states.selector, CALL, hex"fe", 0xfe, address(shapes));
        cs[1] = _cmd(Shapes.word.selector, CALL, hex"01", 0, address(shapes));
        (slot0,,) = ivm.run(cs, s);
        assertEq(slot0, abi.encode(uint256(0)), "after a USE_STATE output, later writes go to the new array");
    }
}
