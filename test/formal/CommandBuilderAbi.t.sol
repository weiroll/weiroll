// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "forge-std/Test.sol";
import "src/CommandBuilder.sol";
import "./ref/RefCommandBuilder.sol";
import "./utils/Gen.sol";

/// Oracle tests: production CommandBuilder AND the reference model are both compared with the
/// compiler's own ABI encoder (`abi.encodeWithSelector` / `abi.decode`) for typed argument shapes.
/// This anchors the reference model to the ABI spec rather than trusting it (SPEC 4.2 corollary).
contract CommandBuilderAbiTest is Test {
    using Gen for Gen.Rng;
    using CommandBuilder for bytes[];

    struct P {
        uint256 a;
        bytes b;
        uint256[] c;
    }

    function _idx(bytes memory list) internal pure returns (bytes32) {
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) b[j] = j < list.length ? list[j] : bytes1(0xff);
        return bytes32(b);
    }

    function _both(bytes[] memory s, bytes4 sel, bytes32 idx, bytes memory expected) internal {
        assertEq(s.buildInputs(sel, idx), expected, "production != abi.encode");
        assertEq(RefCommandBuilder.buildInputs(s, sel, idx), expected, "reference != abi.encode");
    }

    function _edge(uint256 seed) internal pure returns (bytes memory) {
        Gen.Rng memory r = Gen.init(seed);
        return r.randBytes(r.edgeLen());
    }

    // ---------------------------------------------------------------- inputs

    function testFuzz_abi_sixStatic(bytes4 sel, uint256 a, uint256 b, uint256 c, uint256 d, uint256 e, uint256 f) public {
        bytes[] memory s = new bytes[](6);
        s[0] = abi.encode(a); s[1] = abi.encode(b); s[2] = abi.encode(c);
        s[3] = abi.encode(d); s[4] = abi.encode(e); s[5] = abi.encode(f);
        _both(s, sel, _idx(hex"000102030405"), abi.encodeWithSelector(sel, a, b, c, d, e, f));
    }

    /// Maximum argument count: 32 static args, no END_OF_ARGS byte at all.
    function testFuzz_abi_thirtyTwoStatic(bytes4 sel, uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        uint256[32] memory v;
        bytes[] memory s = new bytes[](32);
        bytes memory list = new bytes(32);
        for (uint256 i; i < 32; ++i) {
            v[i] = r.next();
            s[i] = abi.encode(v[i]);
            list[i] = bytes1(uint8(31 - i)); // reversed order, to check index mapping
        }
        uint256[32] memory rev;
        for (uint256 i; i < 32; ++i) rev[i] = v[31 - i];
        _both(s, sel, bytes32(list), abi.encodeWithSelector(sel, rev));
    }

    /// Maximum argument count with dynamic args: 32 x `bytes`, all from the same slot.
    function testFuzz_abi_thirtyTwoDynamic(bytes4 sel, uint256 seed) public {
        bytes memory d = _edge(seed);
        bytes[] memory s = new bytes[](1);
        s[0] = Gen.tailOf(d);
        bytes memory list = new bytes(32);
        bytes[] memory typed = new bytes[](32);
        for (uint256 i; i < 32; ++i) {
            list[i] = bytes1(0x80);
            typed[i] = d;
        }
        // 32 dynamic args encode like the head+tail of a static-length array `bytes[32]`, i.e.
        // abi.encode(bytes[]) minus its offset and length words.
        bytes memory enc = abi.encode(typed);
        _both(s, sel, bytes32(list), bytes.concat(sel, RefCommandBuilder.dropFirstWord(RefCommandBuilder.dropFirstWord(enc))));
    }

    function testFuzz_abi_dynamicBytes(bytes4 sel, bytes memory d) public {
        bytes[] memory s = new bytes[](1);
        s[0] = Gen.tailOf(d);
        _both(s, sel, _idx(hex"80"), abi.encodeWithSelector(sel, d));
    }

    /// Lengths 0, 1, 31, 32, 33, 63, 64, 65, multiples of 32 ...
    function testFuzz_abi_dynamicEdgeLengths(bytes4 sel, uint256 seed) public {
        bytes memory d = _edge(seed);
        bytes[] memory s = new bytes[](1);
        s[0] = Gen.tailOf(d);
        _both(s, sel, _idx(hex"80"), abi.encodeWithSelector(sel, d));
    }

    function testFuzz_abi_mixed(bytes4 sel, uint256 x, uint256 seedA, uint256 y, uint256 seedB) public {
        bytes memory a = _edge(seedA);
        bytes memory b = _edge(seedB);
        bytes[] memory s = new bytes[](4);
        s[0] = Gen.tailOf(b); s[1] = abi.encode(y); s[2] = Gen.tailOf(a); s[3] = abi.encode(x);
        // f(uint x, bytes a, uint y, bytes b, bytes a)
        _both(s, sel, _idx(hex"0382018082"), abi.encodeWithSelector(sel, x, a, y, b, a));
    }

    function testFuzz_abi_stringAndArray(bytes4 sel, string memory str, uint256[] memory arr) public {
        bytes[] memory s = new bytes[](2);
        s[0] = Gen.tailOf(bytes(str));
        s[1] = RefCommandBuilder.dropFirstWord(abi.encode(arr));
        _both(s, sel, _idx(hex"8081"), abi.encodeWithSelector(sel, str, arr));
    }

    /// Raw tuple / struct as a dynamic argument.
    function testFuzz_abi_struct(bytes4 sel, uint256 a, uint256 seed, uint256[] memory c) public {
        P memory p = P(a, _edge(seed), c);
        bytes[] memory s = new bytes[](1);
        s[0] = RefCommandBuilder.dropFirstWord(abi.encode(p));
        _both(s, sel, _idx(hex"80"), abi.encodeWithSelector(sel, p));
    }

    /// USE_STATE: the whole state as `bytes[]`, alone and mixed with other args (twice).
    function testFuzz_abi_useState(bytes4 sel, uint256 seed, uint256 x) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(6);
        _both(s, sel, _idx(hex"fe"), abi.encodeWithSelector(sel, s));

        bytes[] memory s2 = new bytes[](s.length + 2);
        for (uint256 i; i < s.length; ++i) s2[i + 2] = s[i];
        bytes memory d = r.randBytes(r.edgeLen());
        s2[0] = abi.encode(x);
        s2[1] = Gen.tailOf(d);
        _both(s2, sel, _idx(hex"00fe81fe"), abi.encodeWithSelector(sel, x, s2, d, s2));
    }

    function testFuzz_abi_noArgs(bytes4 sel, uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        _both(r.state(4), sel, bytes32(type(uint256).max), abi.encodePacked(sel));
    }

    // ---------------------------------------------------------------- outputs

    function testFuzz_abi_outputStatic(uint256 seed, uint256 w, uint8 slot) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        vm.assume(s.length > 0);
        slot = uint8(slot % s.length);
        bytes memory before = abi.encode(s);
        bytes[] memory refOut = RefCommandBuilder.writeOutputs(s, bytes1(slot), abi.encode(w));
        s = s.writeOutputs(bytes1(slot), abi.encode(w));
        assertEq(abi.decode(s[slot], (uint256)), w);
        assertEq(keccak256(abi.encode(refOut)), keccak256(abi.encode(s)));
        bytes[] memory orig = abi.decode(before, (bytes[]));
        for (uint256 i; i < s.length; ++i) if (i != slot) assertEq(s[i], orig[i]);
    }

    /// Dynamic output round-trips: f() returns (bytes d)  =>  slot == tail(d), and feeding that slot
    /// to a later call encodes exactly abi.encodeWithSelector(sel, d).
    function testFuzz_abi_outputDynamicRoundTrip(uint256 seed, bytes4 sel, uint8 slot) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        vm.assume(s.length > 0);
        slot = uint8(slot % s.length);
        bytes memory d = r.randBytes(r.edgeLen());
        bytes[] memory refOut = RefCommandBuilder.writeOutputs(s, bytes1(0x80 | slot), abi.encode(d));
        s = s.writeOutputs(bytes1(0x80 | slot), abi.encode(d));
        assertEq(s[slot], Gen.tailOf(d));
        assertEq(abi.decode(bytes.concat(abi.encode(uint256(32)), s[slot]), (bytes)), d);
        assertEq(keccak256(abi.encode(refOut)), keccak256(abi.encode(s)));
        _both(s, sel, _idx(abi.encodePacked(uint8(0x80 | slot))), abi.encodeWithSelector(sel, d));
    }

    function testFuzz_abi_outputWholeState(uint256 seed) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(5);
        bytes[] memory next = r.state(5);
        s = s.writeOutputs(bytes1(0xfe), abi.encode(next));
        assertEq(keccak256(abi.encode(s)), keccak256(abi.encode(next)));
    }

    function testFuzz_abi_outputTuple(uint256 seed, uint256 a, uint256 b, uint256 c, uint8 slot) public {
        Gen.Rng memory r = Gen.init(seed);
        bytes[] memory s = r.state(8);
        vm.assume(s.length > 0);
        slot = uint8(slot % s.length);
        bytes memory ret = abi.encode(a, b, c);
        s.writeTuple(bytes1(slot), ret);
        assertEq(s[slot], bytes.concat(abi.encode(uint256(96)), ret));
        // The stored tuple is a valid `bytes` tail: it decodes back to the raw return data.
        assertEq(abi.decode(bytes.concat(abi.encode(uint256(32)), s[slot]), (bytes)), ret);
    }
}
