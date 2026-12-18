// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "forge-std/Test.sol";
import "src/test/TestableVM.sol";
import "../mocks/Targets.sol";
import "./SVM.sol";

/// Shared helpers for the VM-level symbolic checks.
abstract contract VMHalmosBase is Test, SymTest {
    TestableVM internal vm_;
    Echo internal echo;
    Shapes internal shapes;

    function setUp() public virtual {
        vm_ = new TestableVM();
        echo = new Echo();
        shapes = new Shapes();
        vm.deal(address(vm_), 1 ether);
    }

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

    function _eq(bytes memory a, bytes memory b) internal pure returns (bool) {
        return a.length == b.length && keccak256(a) == keccak256(b);
    }

    function _dropWords(bytes memory b, uint256 words) internal pure returns (bytes memory r) {
        uint256 n = b.length - 32 * words;
        r = new bytes(n);
        assembly {
            let src := add(add(b, 32), mul(words, 32))
            let dst := add(r, 32)
            for { let i := 0 } lt(i, n) { i := add(i, 32) } { mstore(add(dst, i), mload(add(src, i))) }
        }
    }

    function _exec(bytes32[] memory cmds, bytes[] memory s) internal returns (bytes[] memory) {
        return vm_.execute(cmds, s);
    }

    function _one(bytes32 c) internal pure returns (bytes32[] memory cs) {
        cs = new bytes32[](1);
        cs[0] = c;
    }
}

/// Symbolic checks for src/VM.sol command decoding and dispatch (SPEC §3, §6.1).
contract VMHalmos is VMHalmosBase {
    /// Short command, any call type 0..2, any reserved flag bits, symbolic selector; up to kMax args
    /// each chosen from {static slot 0, dynamic slot 1, USE_STATE}. Echo returns its calldata,
    /// stored via the tuple flag, so the check observes exactly what the VM sent:
    /// it must be selector || ABI encoding per SPEC §4.2.
    function _decode(uint256 kMax, uint256 tailWords) internal {
        bytes4 sel = svm.createBytes4("sel");
        uint8 flags = uint8(svm.createUint(8, "flags"));
        vm.assume(flags & 0x80 == 0); // short command
        vm.assume(flags & 0x03 != 0x03); // value calls: see check_valueCall
        flags |= 0x40; // tuple output, to capture raw return data

        bytes[] memory s = new bytes[](3);
        s[0] = abi.encode(svm.createUint(256, "x"));
        s[1] = svm.createBytes(32 * (1 + _symIndex("tw", tailWords)), "t");
        s[2] = "";

        uint256 k = _symIndex("k", kMax + 1);
        bytes memory six = hex"ffffffffffff";
        bytes memory head;
        bytes memory tail;
        bytes memory stateTail = _dropWords(abi.encode(s), 1);
        for (uint256 j; j < k; ++j) {
            uint256 c = _symIndex(j == 0 ? "a0" : j == 1 ? "a1" : j == 2 ? "a2" : "a3", 3);
            if (c == 0) {
                six[j] = 0x00;
                head = bytes.concat(head, s[0]);
            } else if (c == 1) {
                six[j] = 0x81;
                head = bytes.concat(head, abi.encode(32 * k + tail.length));
                tail = bytes.concat(tail, s[1]);
            } else {
                six[j] = 0xfe;
                head = bytes.concat(head, abi.encode(32 * k + tail.length));
                tail = bytes.concat(tail, stateTail);
            }
        }
        bytes32 cmd = bytes32(abi.encodePacked(sel, flags, bytes6(six), uint8(2), address(echo)));
        bytes[] memory out = _exec(_one(cmd), s);

        bytes memory calldataSeen = bytes.concat(sel, head, tail);
        assert(_eq(out[2], bytes.concat(abi.encode(calldataSeen.length), calldataSeen)));
        assert(_eq(out[0], s[0]) && _eq(out[1], s[1]));
    }

    function check_decode_k2_t1() public { _decode(2, 1); }
    function check_decode_k3_t2() public { _decode(3, 2); }

    /// Value call: the first index byte selects the value; the remaining bytes are the args.
    function check_valueCall(uint64 value, uint256 a) public {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = new bytes[](3);
        s[0] = abi.encode(uint256(value));
        s[1] = abi.encode(a);
        s[2] = "";
        uint256 before = address(echo).balance;
        bytes32 cmd = bytes32(abi.encodePacked(sel, uint8(0x43), bytes6(hex"000101ffffff"), uint8(2), address(echo)));
        bytes[] memory out = _exec(_one(cmd), s);
        bytes memory seen = abi.encodeWithSelector(sel, a, a);
        assert(_eq(out[2], bytes.concat(abi.encode(seen.length), seen)));
        assert(address(echo).balance == before + value);
    }

    /// Error(string) reasons of symbolic content (lengths 1..lMax, split) propagate verbatim, with the
    /// right target.
    function _revertString(uint256 lMax) internal {
        uint256 len = 1 + _symIndex("len", lMax);
        bytes memory m = svm.createBytes(len, "m");
        bytes[] memory s = new bytes[](1);
        s[0] = bytes.concat(abi.encode(len), m, new bytes((32 - (len % 32)) % 32));
        bytes32 cmd = bytes32(abi.encodePacked(Shapes.failString.selector, uint8(0x01), bytes6(hex"80ffffffffff"), uint8(0xff), address(shapes)));
        try vm_.execute(_one(cmd), s) {
            assert(false);
        } catch (bytes memory ret) {
            assert(_eq(ret, abi.encodeWithSelector(VM.ExecutionFailed.selector, uint256(0), address(shapes), string(m))));
        }
    }

    function check_revertString_l40() public { _revertString(40); }

    /// Non-tuple outputs through the VM: the output byte (command byte 11) routes the return value
    /// to slot o (split over 0..n-1), static via word(x) and dynamic via blob(t); nothing else
    /// changes. (Added after mutation testing showed no VM-level check covered this byte.)
    function check_outputRouting(uint256 x) public {
        uint256 n = 4;
        bytes[] memory s = new bytes[](n);
        s[0] = abi.encode(x);
        uint256 len = _symIndex("len", 33); // every bytes length 0..32
        // valid bytes tail w(len) || data || zero padding (blob re-encodes, so padding must be zero)
        s[1] = bytes.concat(abi.encode(len), svm.createBytes(len, "d"), new bytes((32 - (len % 32)) % 32));
        s[2] = abi.encode(uint256(0));
        s[3] = abi.encode(uint256(0));
        uint256 o = _symIndex("o", n);
        bool dyn = svm.createBool("dyn");
        bytes32 cmd = dyn
            ? bytes32(abi.encodePacked(Shapes.blob.selector, uint8(0x01), bytes6(hex"81ffffffffff"), uint8(0x80 | o), address(shapes)))
            : bytes32(abi.encodePacked(Shapes.word.selector, uint8(0x01), bytes6(hex"00ffffffffff"), uint8(o), address(shapes)));
        bytes32[4] memory h;
        for (uint256 i; i < n; ++i) h[i] = keccak256(s[i]);
        bytes memory expected = dyn ? s[1] : s[0];
        bytes[] memory out = _exec(_one(cmd), s);
        assert(out.length == n);
        for (uint256 i; i < n; ++i) {
            if (i == o) assert(_eq(out[i], expected));
            else assert(keccak256(out[i]) == h[i]);
        }
    }
}

/// VM-level regression proofs for B1 and B4 (SPEC §8). Found counterexamples before the fix.
contract RegressionsVMHalmos is VMHalmosBase {
    /// B1: an extended command must take its indices from the next word. Symbolic selector and
    /// one static arg in the extension word.
    function check_B1_extendedCommand() public {
        bytes4 sel = svm.createBytes4("sel");
        bytes[] memory s = new bytes[](2);
        s[0] = abi.encode(svm.createUint(256, "x"));
        s[1] = "";
        bytes32[] memory cmds = new bytes32[](2);
        cmds[0] = bytes32(abi.encodePacked(sel, uint8(0xc1), bytes6(0), uint8(1), address(echo)));
        cmds[1] = bytes32(abi.encodePacked(uint8(0), bytes31(type(uint248).max)));
        bytes memory seen = bytes.concat(sel, s[0]);
        try vm_.execute(cmds, s) returns (bytes[] memory out) {
            assert(_eq(out[1], bytes.concat(abi.encode(seen.length), seen)));
        } catch {
            assert(false);
        }
    }

    /// B4: the failing command's index is reported.
    function check_B4_commandIndex() public {
        bytes32[] memory cmds = new bytes32[](2);
        cmds[0] = bytes32(abi.encodePacked(Shapes.nothing.selector, uint8(0x01), bytes6(hex"ffffffffffff"), uint8(0xff), address(shapes)));
        cmds[1] = bytes32(abi.encodePacked(Shapes.failEmpty.selector, uint8(0x01), bytes6(hex"ffffffffffff"), uint8(0xff), address(shapes)));
        try vm_.execute(cmds, new bytes[](0)) {
            assert(false);
        } catch (bytes memory ret) {
            assert(_eq(ret, abi.encodeWithSelector(VM.ExecutionFailed.selector, uint256(1), address(shapes), "Unknown")));
        }
    }
}

/// Larger bounds (scheduled CI): halmos --match-contract '^VMHalmosStretch$' --function check_stretch_
contract VMHalmosStretch is VMHalmos {
    function check_stretch_decode_k4_t2() public { _decode(4, 2); }
    function check_stretch_decode_k4_t4() public { _decode(4, 4); }
    function check_stretch_revertString_l128() public { _revertString(128); }
}
