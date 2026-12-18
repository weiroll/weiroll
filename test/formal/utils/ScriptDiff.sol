// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "forge-std/Test.sol";
import "src/test/TestableVM.sol";
import "../ref/RefVM.sol";
import "../mocks/Targets.sol";
import "./Gen.sol";

/// Random-script differential harness: production VM vs RefVM. Used by VMDiff.t.sol and
/// Regressions.t.sol.
abstract contract ScriptDiff is Test {
    using Gen for Gen.Rng;

    TestableVM internal vm_;
    RefVM internal ref_;
    Echo internal echo;
    Shapes internal shapes;

    struct Opts {
        bool allowExtended; // B1
        bool allowDynamicOutOfRange; // B2
        bool strictFailureData; // B3, B4: compare ExecutionFailed index and message too
    }

    function setUp() public virtual {
        vm_ = new TestableVM();
        ref_ = new RefVM();
        echo = new Echo();
        shapes = new Shapes();
        vm.deal(address(vm_), 1 ether);
        vm.deal(address(ref_), 1 ether);
    }

    function _shapesSel(Gen.Rng memory r) internal pure returns (bytes4) {
        uint256 p = r.below(9);
        if (p == 0) return Shapes.word.selector;
        if (p == 1) return Shapes.blob.selector;
        if (p == 2) return Shapes.cat.selector;
        if (p == 3) return Shapes.add.selector;
        if (p == 4) return Shapes.pair.selector;
        if (p == 5) return Shapes.nothing.selector;
        if (p == 6) return Shapes.states.selector;
        if (p == 7) return Shapes.returnRaw.selector;
        return Shapes.failString.selector;
    }

    function _outByte(Gen.Rng memory r, uint256 n, Opts memory o, bool tuple) internal pure returns (uint8) {
        uint256 p = r.below(100);
        if (p < 15) return 0xff;
        uint256 slot = (n > 0 && r.chance(90)) ? r.below(n < 126 ? n : 126) : r.below(126);
        if (tuple) return uint8(slot);
        if (r.chance(50)) return uint8(slot);
        if (slot >= n && !o.allowDynamicOutOfRange) return 0xff;
        return uint8(0x80 | slot);
    }

    // Slot kinds tracked by the generator, so most commands are well-typed and succeed.
    uint8 internal constant K_WORD = 0; // 32 bytes
    uint8 internal constant K_SMALL = 1; // 32-byte word <= 1000 (usable as call value)
    uint8 internal constant K_TAIL = 2; // valid `bytes` tail
    uint8 internal constant K_OTHER = 3;

    function _kind(bytes memory v) internal pure returns (uint8) {
        if (v.length == 32) return uint256(bytes32(v)) <= 1000 ? K_SMALL : K_WORD;
        if (v.length >= 32 && v.length % 32 == 0) {
            uint256 l = uint256(bytes32(v));
            if (l <= v.length - 32 && (l + 31) / 32 == (v.length - 32) / 32) return K_TAIL;
        }
        return K_OTHER;
    }

    function _pick(Gen.Rng memory r, uint8[] memory kinds, uint8 a, uint8 b) internal pure returns (bool, uint256) {
        uint256 n = kinds.length;
        if (n == 0) return (false, 0);
        uint256 start = r.below(n);
        for (uint256 i; i < n; ++i) {
            uint256 j = (start + i) % n;
            if (j < 126 && (kinds[j] == a || kinds[j] == b)) return (true, j);
        }
        return (false, 0);
    }

    struct Cmd {
        bytes4 sel;
        address target;
        uint8 ct;
        bool tuple;
        bytes32 idx;
        uint8 out;
        uint8 outKind;
    }

    /// A well-typed command for one of the mock functions, or ok=false if the state lacks inputs.
    function _typed(Gen.Rng memory r, uint8[] memory kinds, Opts memory o) internal view returns (bool, Cmd memory c) {
        uint256 n = kinds.length;
        uint256 p = r.below(9);
        c.ct = uint8(r.below(3));
        c.target = address(shapes);
        bytes memory args;
        bool f1; bool f2; uint256 a; uint256 b;
        if (p == 0) { // word(uint) -> static
            (f1, a) = _pick(r, kinds, K_WORD, K_SMALL);
            if (!f1) return (false, c);
            c.sel = Shapes.word.selector; args = abi.encodePacked(uint8(a)); c.outKind = kinds[a];
        } else if (p == 1) { // add(uint,uint) -> static
            (f1, a) = _pick(r, kinds, K_WORD, K_SMALL);
            (f2, b) = _pick(r, kinds, K_WORD, K_SMALL);
            if (!f1 || !f2) return (false, c);
            c.sel = Shapes.add.selector; args = abi.encodePacked(uint8(a), uint8(b)); c.outKind = K_WORD;
        } else if (p == 2) { // blob(bytes) -> dynamic
            (f1, a) = _pick(r, kinds, K_TAIL, K_TAIL);
            if (!f1) return (false, c);
            c.sel = Shapes.blob.selector; args = abi.encodePacked(uint8(0x80 | a)); c.outKind = K_TAIL;
        } else if (p == 3) { // cat(bytes,bytes) -> dynamic
            (f1, a) = _pick(r, kinds, K_TAIL, K_TAIL);
            (f2, b) = _pick(r, kinds, K_TAIL, K_TAIL);
            if (!f1 || !f2) return (false, c);
            c.sel = Shapes.cat.selector; args = abi.encodePacked(uint8(0x80 | a), uint8(0x80 | b)); c.outKind = K_TAIL;
        } else if (p == 4) { // pair(uint,uint) -> tuple
            (f1, a) = _pick(r, kinds, K_WORD, K_SMALL);
            (f2, b) = _pick(r, kinds, K_WORD, K_SMALL);
            if (!f1 || !f2) return (false, c);
            c.sel = Shapes.pair.selector; args = abi.encodePacked(uint8(a), uint8(b)); c.tuple = true; c.outKind = K_TAIL;
        } else if (p == 5) { // nothing()
            c.sel = Shapes.nothing.selector; c.out = 0xff;
        } else if (p == 6) { // states(state) -> whole state
            c.sel = Shapes.states.selector; args = hex"fe"; c.out = 0xfe;
        } else { // Echo: arbitrary well-typed args, tuple output; value call 50%
            c.target = address(echo);
            c.sel = bytes4(uint32(r.next()));
            c.tuple = true;
            c.outKind = K_TAIL;
            uint256 k = r.below(6);
            if (r.chance(50)) {
                (f1, a) = _pick(r, kinds, K_SMALL, K_SMALL);
                if (f1) { c.ct = 3; args = abi.encodePacked(uint8(a)); }
            }
            for (uint256 j; j < k; ++j) {
                uint256 q = r.below(3);
                if (q == 0) { (f1, a) = _pick(r, kinds, K_WORD, K_SMALL); if (f1) args = bytes.concat(args, bytes1(uint8(a))); }
                else if (q == 1) { (f1, a) = _pick(r, kinds, K_TAIL, K_OTHER); if (f1 && kinds[a] == K_TAIL) args = bytes.concat(args, bytes1(uint8(0x80 | a))); }
                else args = bytes.concat(args, bytes1(0xfe));
            }
        }
        if (c.ct != 3 && c.tuple == false && r.chance(15)) c.tuple = (c.sel != Shapes.states.selector);
        if (c.tuple && c.sel != Shapes.states.selector) c.outKind = K_TAIL;
        bytes memory b32 = new bytes(32);
        for (uint256 j; j < 32; ++j) b32[j] = j < args.length ? args[j] : bytes1(0xff);
        c.idx = bytes32(b32);
        if (c.out == 0 && c.sel != Shapes.nothing.selector && c.sel != Shapes.states.selector) {
            if (r.chance(10) || n == 0) {
                c.out = 0xff;
            } else {
                uint256 slot = r.below(n < 126 ? n : 126);
                bool dyn = !c.tuple && c.outKind == K_TAIL;
                if (dyn && o.allowDynamicOutOfRange && n < 126 && r.chance(25)) slot = n + r.below(126 - n); // B2
                c.out = uint8(dyn ? (0x80 | slot) : slot);
            }
        }
        if (c.tuple && c.out == 0xfe) c.out = 0xff;
        return (true, c);
    }

    /// Fully random command (breadth).
    function _chaos(Gen.Rng memory r, bytes[] memory s, uint256 n, Opts memory o) internal view returns (Cmd memory c) {
        bool toEcho = r.chance(40);
        c.target = toEcho ? address(echo) : address(shapes);
        c.sel = toEcho ? bytes4(uint32(r.next())) : _shapesSel(r);
        c.ct = uint8(r.below(4));
        c.tuple = r.chance(25);
        c.idx = r.indices(s, r.below(7));
        c.out = _outByte(r, n, o, c.tuple);
        c.outKind = K_OTHER;
    }

    struct Build {
        bytes32[] buf;
        uint256 used;
        uint256 written;
        bool replaced;
        uint8[] kinds;
        uint256 n;
    }

    function _addCommand(Gen.Rng memory r, Build memory st, bytes[] memory s, Opts memory o) internal view {
        Cmd memory c;
        bool ok;
        if (r.chance(80)) (ok, c) = _typed(r, st.kinds, o);
        if (!ok) c = _chaos(r, s, st.n, o);
        if (c.out == 0xfe) st.replaced = true;

        bool ext = o.allowExtended && r.chance(30);
        if (ext && r.chance(30)) {
            // More than 6 args (up to 32): append extra args after the typed ones. Mostly static
            // slot references; at most 2 extra USE_STATE args. Unlimited USE_STATE fan-out with
            // tuple outputs makes the state grow exponentially across commands, and the
            // (deliberately naive) reference model then hits MemoryOOG where production does not.
            bytes memory b32 = abi.encodePacked(c.idx);
            uint256 k = RefCommandBuilder.argCount(c.idx);
            uint256 last = k + r.below(32 - k + 1);
            uint256 stateArgs;
            for (uint256 j = k; j < last; ++j) {
                (bool f, uint256 slot) = _pick(r, st.kinds, K_WORD, K_SMALL);
                if (f && (stateArgs >= 2 || r.chance(85))) {
                    b32[j] = bytes1(uint8(slot));
                } else if (stateArgs < 2) {
                    b32[j] = bytes1(0xfe);
                    ++stateArgs;
                } else {
                    last = j; // nothing usable left: end the list here
                }
            }
            c.idx = bytes32(b32);
        }
        uint8 flags = c.ct | (c.tuple ? 0x40 : 0) | (ext ? 0x80 : 0) | (r.chance(10) ? uint8(r.next()) & 0x3c : 0);

        if (c.out != 0xff && c.out != 0xfe) {
            uint256 slot = c.tuple ? c.out : (c.out & 0x7f);
            st.written |= 1 << slot;
            if (slot < st.n) st.kinds[slot] = c.outKind;
        }
        st.buf[st.used++] = bytes32(abi.encodePacked(c.sel, flags, bytes6(c.idx), c.out, c.target));
        if (ext) st.buf[st.used++] = c.idx;
    }

    /// Generates a script. Returns the command words and the initial state, plus the set of slots
    /// any command may write (bit i set) and whether any command replaces the whole state.
    function _script(uint256 seed, Opts memory o)
        internal
        view
        returns (bytes32[] memory cmds, bytes[] memory s, uint256 written, bool replaced)
    {
        Gen.Rng memory r = Gen.init(seed);
        s = r.state(7);
        if (s.length > 0 && r.chance(60)) s[r.below(s.length)] = abi.encode(r.below(1000)); // value slot

        Build memory st;
        st.n = s.length;
        st.kinds = new uint8[](st.n);
        for (uint256 i; i < st.n; ++i) st.kinds[i] = _kind(s[i]);
        st.buf = new bytes32[](10);

        uint256 count = 1 + r.below(4);
        for (uint256 i; i < count; ++i) _addCommand(r, st, s, o);

        // occasionally drop the final word (tests a trailing extended command)
        if (o.allowExtended && st.used > 1 && r.chance(10)) --st.used;
        cmds = new bytes32[](st.used);
        for (uint256 i; i < st.used; ++i) cmds[i] = st.buf[i];
        return (cmds, s, st.written, st.replaced);
    }

    function _failure(bytes memory ret) internal pure returns (bool isEF, uint256 i, address t, string memory m) {
        if (ret.length < 4 || bytes4(ret) != VM.ExecutionFailed.selector) return (false, 0, address(0), "");
        bytes memory body = new bytes(ret.length - 4);
        for (uint256 k; k < body.length; ++k) body[k] = ret[k + 4];
        (i, t, m) = abi.decode(body, (uint256, address, string));
        isEF = true;
    }

    function _compare(uint256 seed, Opts memory o) internal {
        (bytes32[] memory cmds, bytes[] memory s, uint256 written, bool replaced) = _script(seed, o);
        bytes memory callData = abi.encodeWithSelector(TestableVM.execute.selector, cmds, s);

        // No gas cap: the reference is far more gas-hungry than production, and a cap made
        // reference-only OutOfGas show up as false mismatches.
        (bool okReal, bytes memory retReal) = address(vm_).call(callData);
        (bool okRef, bytes memory retRef) = address(ref_).call(callData);

        if (okReal && !okRef && retRef.length == 0) {
            // Make this failure mode self-explanatory: it is almost always the reference model
            // running out of gas/memory on a script the production VM handles fine.
            emit log("reference reverted without data while production succeeded: check for reference OOG/MemoryOOG (-vvvv)");
        }
        assertEq(okReal, okRef, "success differs");
        if (okReal) {
            assertEq(retReal, retRef, "final state differs");
            if (!replaced) {
                // Property: a slot that no command names as its output is never changed.
                bytes[] memory fin = abi.decode(retReal, (bytes[]));
                assertEq(fin.length, s.length, "state length changed");
                for (uint256 i; i < s.length; ++i) {
                    if (i >= 256 || (written >> i) & 1 == 0) assertEq(fin[i], s[i], "unwritten slot changed");
                }
            }
            return;
        }
        (bool efReal, uint256 iReal, address tReal, string memory mReal) = _failure(retReal);
        (bool efRef, uint256 iRef, address tRef, string memory mRef) = _failure(retRef);
        if (efReal && efRef) {
            assertEq(tReal, tRef, "failing target differs");
            if (o.strictFailureData) {
                assertEq(iReal, iRef, "command_index differs");
                assertEq(mReal, mRef, "message differs");
            }
        } else {
            assertEq(retReal, retRef, "revert data differs");
        }
    }
}
