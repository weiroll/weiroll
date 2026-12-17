// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "forge-std/Test.sol";
import "src/CommandBuilder.sol";
import "../harness/Harnesses.sol";
import "./SVM.sol";

/// Halmos symbolic checks for src/CommandBuilder.sol (docs/formal/SPEC.md §4, §5, §6.3, §7).
///
/// Conventions
/// - Values, selectors and byte contents are fully symbolic.
/// - Halmos cannot read memory at a symbolic offset, and the production code indexes the state
///   array with the index byte. Index bytes are therefore made symbolic and then case-split into
///   concrete values with `_split`. Every in-range value is explored on its own path, so the check
///   is exhaustive over index layouts within the bound.
/// - Byte-string lengths are case-split the same way (Halmos needs concrete allocation sizes).
/// - Bounds are the numeric suffix of each check name (e.g. `_n3_k4`: 3 state slots, 4 args).
///   Results and timings are in docs/formal/REPORT.md.
contract CommandBuilderHalmos is Test, SymTest {
    using CommandBuilder for bytes[];

    RealCB internal real;

    function setUp() public {
        real = new RealCB();
    }

    // ================================================================ helpers

    /// Returns x as a concrete value on each path (requires x < n).
    function _split(uint256 x, uint256 n) internal pure returns (uint256) {
        for (uint256 j; j < n; ++j) {
            if (x == j) return j;
        }
        revert("unreachable");
    }

    function _symIndex(string memory name, uint256 n) internal view returns (uint256) {
        uint256 x = svm.createUint(8, name);
        vm.assume(x < n);
        return _split(x, n);
    }

    /// Decimal string (vm.toString is not supported by Halmos).
    function _str(uint256 x) internal pure returns (string memory) {
        if (x == 0) return "0";
        bytes memory b;
        while (x > 0) {
            b = bytes.concat(bytes1(uint8(48 + (x % 10))), b);
            x /= 10;
        }
        return string(b);
    }

    function _indices(uint8[] memory list) internal pure returns (bytes32 r) {
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) b[j] = j < list.length ? bytes1(list[j]) : bytes1(0xff);
        return bytes32(b);
    }

    function _eq(bytes memory a, bytes memory b) internal pure returns (bool) {
        return a.length == b.length && keccak256(a) == keccak256(b);
    }

    function _symWords(uint256 n, string memory name) internal view returns (bytes[] memory s) {
        s = new bytes[](n);
        for (uint256 i; i < n; ++i) s[i] = abi.encode(svm.createUint(256, string.concat(name, _str(i))));
    }

    // ================================================================ §4 static arguments

    /// k static args (k = 1..kMax, split) drawn from n symbolic words with every index layout:
    /// buildInputs == selector || the k referenced words.
    function _staticArgs(uint256 n, uint256 kMax) internal view {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = _symWords(n, "w");
        uint256 k = 1 + _symIndex("k", kMax);
        uint8[] memory list = new uint8[](k);
        bytes memory expected = abi.encodePacked(sel);
        for (uint256 j; j < k; ++j) {
            list[j] = uint8(_symIndex(string.concat("i", _str(j)), n));
            expected = bytes.concat(expected, s[list[j]]);
        }
        assert(_eq(s.buildInputs(sel, _indices(list)), expected));
    }

    function check_static_n1_k1() public view { _staticArgs(1, 1); }
    function check_static_n2_k3() public view { _staticArgs(2, 3); }
    function check_static_n3_k4() public view { _staticArgs(3, 4); }
    function check_static_n2_k6() public view { _staticArgs(2, 6); }
    function check_static_n4_k4() public view { _staticArgs(4, 4); }

    /// Maximum argument count: 32 static args and no END_OF_ARGS byte at all.
    function check_static_max32() public view {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = _symWords(2, "w");
        bytes memory list = new bytes(32);
        bytes memory expected = abi.encodePacked(sel);
        for (uint256 j; j < 32; ++j) {
            list[j] = bytes1(uint8(j % 2));
            expected = bytes.concat(expected, s[j % 2]);
        }
        assert(_eq(s.buildInputs(sel, bytes32(list)), expected));
    }

    /// Typed oracle: identical to the compiler's abi.encodeWithSelector for (uint256 x 3).
    function check_static_abiOracle(bytes4 sel, uint256 a, uint256 b, uint256 c) public view {
        bytes[] memory s = new bytes[](3);
        s[0] = abi.encode(a);
        s[1] = abi.encode(b);
        s[2] = abi.encode(c);
        uint8[] memory list = new uint8[](4);
        list[0] = 2; list[1] = 0; list[2] = 1; list[3] = 2;
        assert(_eq(s.buildInputs(sel, _indices(list)), abi.encodeWithSelector(sel, c, a, b, c)));
    }

    // ================================================================ §4 dynamic arguments

    /// Symbolic tail of `w` words, w split over 0..wMax.
    function _symTail(string memory name, uint256 wMax) internal view returns (bytes memory) {
        uint256 w = _symIndex(string.concat(name, "_w"), wMax + 1);
        return svm.createBytes(32 * w, name);
    }

    /// One dynamic arg between two static args: f(uint a, bytes d, uint b). Tail content is fully
    /// symbolic (any multiple of 32 bytes, not only valid tails), so this is stronger than the ABI
    /// form: the VM must copy it verbatim and point at it.
    function _oneDynamic(uint256 wMax) internal view {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = _symWords(2, "w");
        bytes[] memory s3 = new bytes[](3);
        s3[0] = s[0];
        s3[1] = s[1];
        s3[2] = _symTail("t", wMax);
        uint8[] memory list = new uint8[](3);
        list[0] = 0; list[1] = 0x82; list[2] = 1;
        bytes memory expected = bytes.concat(sel, s3[0], abi.encode(uint256(96)), s3[1], s3[2]);
        assert(_eq(s3.buildInputs(sel, _indices(list)), expected));
    }

    function check_dynamic1_w2() public view { _oneDynamic(2); }
    function check_dynamic1_w4() public view { _oneDynamic(4); }
    function check_dynamic1_w8() public view { _oneDynamic(8); }

    /// Two dynamic args, independently sized, in both orders and possibly the same slot.
    function _twoDynamic(uint256 wMax) internal view {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = new bytes[](2);
        s[0] = _symTail("t0", wMax);
        s[1] = _symTail("t1", wMax);
        uint256 a = _symIndex("a", 2);
        uint256 b = _symIndex("b", 2);
        uint8[] memory list = new uint8[](2);
        list[0] = uint8(0x80 | a);
        list[1] = uint8(0x80 | b);
        bytes memory expected = bytes.concat(
            sel, abi.encode(uint256(64)), abi.encode(64 + s[a].length), s[a], s[b]
        );
        assert(_eq(s.buildInputs(sel, _indices(list)), expected));
    }

    function check_dynamic2_w2() public view { _twoDynamic(2); }
    function check_dynamic2_w4() public view { _twoDynamic(4); }

    /// Typed oracle with symbolic `bytes` of every length 0..lMax (split): the state holds the ABI
    /// tail, and the result equals abi.encodeWithSelector(sel, x, d).
    function _abiBytes(uint256 lMax) internal view {
        bytes4 sel = svm.createBytes4("sel");
        uint256 x = svm.createUint(256, "x");
        uint256 len = _symIndex("len", lMax + 1);
        bytes memory d = svm.createBytes(len, "d");
        bytes[] memory s = new bytes[](2);
        s[0] = abi.encode(x);
        s[1] = bytes.concat(abi.encode(len), d, new bytes((32 - (len % 32)) % 32));
        uint8[] memory list = new uint8[](2);
        list[0] = 0; list[1] = 0x81;
        assert(_eq(s.buildInputs(sel, _indices(list)), abi.encodeWithSelector(sel, x, d)));
    }

    function check_dynamicAbiOracle_l33() public view { _abiBytes(33); }
    function check_dynamicAbiOracle_l65() public view { _abiBytes(65); }

    /// Dynamic slots whose length is not a multiple of 32 always revert (lengths 0..wMax*32, split).
    function check_dynamic_unalignedReverts() public {
        uint256 len = _symIndex("len", 97);
        vm.assume(len % 32 != 0);
        bytes[] memory s = new bytes[](1);
        s[0] = svm.createBytes(len, "d");
        (bool ok,) = address(real).call(abi.encodeCall(RealCB.buildInputs, (s, bytes4(0), _indices(_one(0x80)))));
        assert(!ok);
    }

    /// Static slots whose length is not 32 always revert (lengths 0..96, split).
    function check_static_wrongLengthReverts() public {
        uint256 len = _symIndex("len", 97);
        vm.assume(len != 32);
        bytes[] memory s = new bytes[](1);
        s[0] = svm.createBytes(len, "d");
        (bool ok,) = address(real).call(abi.encodeCall(RealCB.buildInputs, (s, bytes4(0), _indices(_one(0x00)))));
        assert(!ok);
    }

    function _one(uint8 b) internal pure returns (uint8[] memory l) {
        l = new uint8[](1);
        l[0] = b;
    }

    // ================================================================ §4 whole state

    /// USE_STATE == abi.encode(state) as `bytes[]`, for states of m elements, each element of
    /// split length 0..eMax words with symbolic content; alone and mixed (static, state, state).
    function _wholeState(uint256 m, uint256 eMax) internal view {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = new bytes[](m);
        for (uint256 i; i < m; ++i) s[i] = _symTail(string.concat("e", _str(i)), eMax);
        assert(_eq(s.buildInputs(sel, _indices(_one(0xfe))), abi.encodeWithSelector(sel, s)));
    }

    function check_wholeState_m1_e2() public view { _wholeState(1, 2); }
    function check_wholeState_m2_e2() public view { _wholeState(2, 2); }
    function check_wholeState_m3_e1() public view { _wholeState(3, 1); }
    function check_wholeState_m3_e2() public view { _wholeState(3, 2); }

    function check_wholeState_mixed(bytes4 sel, uint256 x) public view {
        bytes[] memory s = new bytes[](2);
        s[0] = abi.encode(x);
        s[1] = _symTail("e1", 2);
        uint8[] memory list = new uint8[](3);
        list[0] = 0; list[1] = 0xfe; list[2] = 0xfe;
        assert(_eq(s.buildInputs(sel, _indices(list)), abi.encodeWithSelector(sel, x, s, s)));
    }

    // ================================================================ §6.3 out-of-range inputs

    /// Any input slot >= n (fully symbolic, no split needed: the bounds check fires before any
    /// memory access) reverts, at any argument position up to p, static or dynamic.
    function check_inputOutOfRangeReverts(uint8 slot, bool dyn) public {
        uint256 n = 3;
        vm.assume(slot >= n && slot <= 0x7d);
        uint256 p = _symIndex("pos", 4);
        bytes[] memory s = _symWords(n, "w");
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) b[j] = j < p ? bytes1(0x00) : bytes1(0xff);
        b[p] = bytes1(dyn ? (0x80 | slot) : slot);
        (bool ok, bytes memory ret) = address(real).call(abi.encodeCall(RealCB.buildInputs, (s, bytes4(0), bytes32(b))));
        assert(!ok);
        assert(keccak256(ret) == keccak256(abi.encodeWithSignature("Panic(uint256)", 0x32)));
    }

    // ================================================================ §5 outputs

    function _snapshotSlots(bytes[] memory s) internal pure returns (uint256[] memory ptrs, bytes32[] memory hs) {
        ptrs = new uint256[](s.length);
        hs = new bytes32[](s.length);
        for (uint256 i; i < s.length; ++i) {
            bytes memory e = s[i];
            uint256 p;
            assembly { p := e }
            ptrs[i] = p;
            hs[i] = keccak256(e);
        }
    }

    function _othersUnchanged(bytes[] memory s, uint256 slot, uint256[] memory ptrs, bytes32[] memory hs) internal pure {
        for (uint256 i; i < s.length; ++i) {
            if (i == slot) continue;
            bytes memory e = s[i];
            uint256 p;
            assembly { p := e }
            assert(p == ptrs[i]);
            assert(keccak256(e) == hs[i]);
        }
    }

    /// Static output: exactly slot s changes, and it equals the 32-byte return data.
    function _staticOut(uint256 n) internal view {
        bytes[] memory s = new bytes[](n);
        for (uint256 i; i < n; ++i) s[i] = _symTail(string.concat("e", _str(i)), 2);
        uint256 slot = _symIndex("slot", n);
        bytes memory r = svm.createBytes(32, "r");
        (uint256[] memory ptrs, bytes32[] memory hs) = _snapshotSlots(s);
        bytes[] memory out = s.writeOutputs(bytes1(uint8(slot)), r);
        assert(_eq(out[slot], r));
        assert(out.length == n);
        _othersUnchanged(out, slot, ptrs, hs);
    }

    function check_outStatic_n2() public view { _staticOut(2); }
    function check_outStatic_n4() public view { _staticOut(4); }

    /// Dynamic output: R = w(32) || T with T symbolic of w words (split). Exactly slot s changes and
    /// it equals T byte-for-byte.
    function _dynamicOut(uint256 n, uint256 wMax) internal view {
        bytes[] memory s = _symWords(n, "w");
        uint256 slot = _symIndex("slot", n);
        bytes memory t = _symTail("t", wMax);
        bytes memory r = bytes.concat(abi.encode(uint256(32)), t);
        (uint256[] memory ptrs, bytes32[] memory hs) = _snapshotSlots(s);
        bytes[] memory out = s.writeOutputs(bytes1(uint8(0x80 | slot)), r);
        assert(_eq(out[slot], t));
        assert(out.length == n);
        _othersUnchanged(out, slot, ptrs, hs);
    }

    function check_outDynamic_n2_w2() public view { _dynamicOut(2, 2); }
    function check_outDynamic_n3_w4() public view { _dynamicOut(3, 4); }
    function check_outDynamic_n3_w8() public view { _dynamicOut(3, 8); }

    /// Dynamic output whose first word is not 0x20 reverts.
    function check_outDynamic_badHeadReverts() public {
        bytes[] memory s = _symWords(2, "w");
        bytes memory r = svm.createBytes(96, "r");
        vm.assume(uint256(bytes32(r)) != 32);
        (bool ok,) = address(real).call(abi.encodeCall(RealCB.writeOutputs, (s, bytes1(0x81), r)));
        assert(!ok);
    }

    /// Static output with |R| != 32 reverts (|R| split over 0..96).
    function check_outStatic_wrongLengthReverts() public {
        bytes[] memory s = _symWords(2, "w");
        uint256 len = _symIndex("len", 97);
        vm.assume(len != 32);
        (bool ok,) = address(real).call(abi.encodeCall(RealCB.writeOutputs, (s, bytes1(0x01), svm.createBytes(len, "r"))));
        assert(!ok);
    }

    /// Tuple output: slot s := w(|R|) || R for |R| split over 0..wMax words.
    function _tupleOut(uint256 n, uint256 wMax) internal view {
        bytes[] memory s = _symWords(n, "w");
        uint256 slot = _symIndex("slot", n);
        bytes memory r = _symTail("r", wMax);
        (uint256[] memory ptrs, bytes32[] memory hs) = _snapshotSlots(s);
        s.writeTuple(bytes1(uint8(slot)), r);
        assert(_eq(s[slot], bytes.concat(abi.encode(r.length), r)));
        _othersUnchanged(s, slot, ptrs, hs);
    }

    function check_outTuple_n3_w4() public view { _tupleOut(3, 4); }

    /// END_OF_ARGS: nothing changes for either output path, for any return data.
    function check_outNone() public view {
        bytes[] memory s = _symWords(3, "w");
        bytes memory r = _symTail("r", 3);
        (uint256[] memory ptrs, bytes32[] memory hs) = _snapshotSlots(s);
        bytes[] memory out = s.writeOutputs(bytes1(0xff), r);
        s.writeTuple(bytes1(0xff), r);
        assert(out.length == 3);
        _othersUnchanged(out, type(uint256).max, ptrs, hs);
        _othersUnchanged(s, type(uint256).max, ptrs, hs);
    }

    /// USE_STATE output: the state becomes abi.decode(R, (bytes[])) — checked for R = abi.encode(S2).
    function check_outWholeState() public view {
        bytes[] memory s = _symWords(2, "w");
        bytes[] memory s2 = new bytes[](2);
        s2[0] = _symTail("a", 2);
        s2[1] = _symTail("b", 1);
        bytes[] memory out = s.writeOutputs(bytes1(0xfe), abi.encode(s2));
        assert(out.length == 2);
        assert(_eq(out[0], s2[0]));
        assert(_eq(out[1], s2[1]));
    }

    // ================================================================ §6.3 out-of-range outputs

    /// Static and tuple output slots >= n revert (fully symbolic slot).
    function check_outStaticOutOfRangeReverts(uint8 slot) public {
        vm.assume(slot >= 3 && slot < 0x80);
        bytes[] memory s = _symWords(3, "w");
        (bool ok,) = address(real).call(abi.encodeCall(RealCB.writeOutputs, (s, bytes1(slot), svm.createBytes(32, "r"))));
        assert(!ok);
    }

    function check_outTupleOutOfRangeReverts(uint8 slot) public {
        vm.assume(slot >= 3 && slot != 0xff);
        bytes[] memory s = _symWords(3, "w");
        (bool ok,) = address(real).call(abi.encodeCall(RealCB.writeTuple, (s, bytes1(slot), svm.createBytes(64, "r"))));
        assert(!ok);
    }

    // ================================================================ §7 memory safety

    /// buildInputs writes no pre-existing memory and returns a freshly allocated buffer below the
    /// new free-memory pointer. (static, dynamic and whole-state args together)
    function check_memory_buildInputs() public view {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = new bytes[](2);
        s[0] = abi.encode(svm.createUint(256, "x"));
        s[1] = _symTail("t", 3);
        uint8[] memory list = new uint8[](3);
        list[0] = 0x81; list[1] = 0; list[2] = 0xfe;
        bytes32 idx = _indices(list);

        bytes32 before = _memHash();
        uint256 fmp0 = _fmp();
        bytes memory got = s.buildInputs(sel, idx);
        uint256 fmp1 = _fmp();
        uint256 p;
        assembly { p := got }
        assert(_memHashUpTo(fmp0) == before);
        assert(fmp1 >= fmp0);
        assert(p >= fmp0 && p + 32 + got.length <= fmp1);
    }

    function _fmp() internal pure returns (uint256 p) {
        assembly { p := mload(0x40) }
    }

    function _memHash() internal pure returns (bytes32 h) {
        assembly { h := keccak256(0x80, sub(mload(0x40), 0x80)) }
    }

    function _memHashUpTo(uint256 end) internal pure returns (bytes32 h) {
        assembly { h := keccak256(0x80, sub(end, 0x80)) }
    }
}

/// Halmos checks that are EXPECTED TO FIND COUNTEREXAMPLES on the current code (SPEC §8).
contract KnownBugsHalmos is Test, SymTest {
    using CommandBuilder for bytes[];

    function _split(uint256 x, uint256 n) internal pure returns (uint256) {
        for (uint256 j; j < n; ++j) {
            if (x == j) return j;
        }
        revert("unreachable");
    }

    /// B2: a dynamic output slot >= n must revert (or at least not touch memory outside the array).
    /// The slot is split over n..n+3 because the write goes to a slot-dependent address.
    function check_B2_dynamicOutputOutOfRange() public view {
        bytes[] memory s = new bytes[](1);
        bytes memory victim = abi.encode(svm.createUint(256, "v"));
        s[0] = victim;
        bytes32 h = keccak256(victim);
        uint256 x = svm.createUint(8, "slot");
        vm.assume(x >= 1 && x < 4);
        uint256 slot = _split(x, 4);
        bytes memory t = svm.createBytes(32, "t");
        s.writeOutputs(bytes1(uint8(0x80 | slot)), bytes.concat(abi.encode(uint256(32)), t));
        // reaching here means no revert: the neighbouring allocation must be intact
        assert(victim.length == 32 && keccak256(victim) == h);
    }
}

/// Larger bounds for the same properties (scheduled CI). Run with:
///     halmos --match-contract '^CommandBuilderHalmosStretch$' --function check_stretch_
contract CommandBuilderHalmosStretch is CommandBuilderHalmos {
    function check_stretch_static_n4_k5() public view { _staticArgs(4, 5); }
    function check_stretch_static_n4_k6() public view { _staticArgs(4, 6); }
    function check_stretch_static_n2_k10() public view { _staticArgs(2, 10); }
    function check_stretch_dynamic1_w16() public view { _oneDynamic(16); }
    function check_stretch_dynamic1_w32() public view { _oneDynamic(32); }
    function check_stretch_dynamic2_w8() public view { _twoDynamic(8); }
    function check_stretch_dynamic2_w16() public view { _twoDynamic(16); }
    function check_stretch_dynamicAbiOracle_l128() public view { _abiBytes(128); }
    function check_stretch_wholeState_m4_e2() public view { _wholeState(4, 2); }
    function check_stretch_wholeState_m5_e2() public view { _wholeState(5, 2); }
    function check_stretch_outStatic_n6() public view { _staticOut(6); }
    function check_stretch_outDynamic_n4_w16() public view { _dynamicOut(4, 16); }
    function check_stretch_outDynamic_n4_w32() public view { _dynamicOut(4, 32); }
    function check_stretch_outTuple_n4_w16() public view { _tupleOut(4, 16); }
}
