// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

/// Deterministic generator driven by a fuzzed seed. Lets tests control the input distribution
/// (edge lengths, valid/invalid slots) far better than raw fuzzed `bytes[]`.
library Gen {
    struct Rng {
        uint256 s;
    }

    function init(uint256 seed) internal pure returns (Rng memory) {
        return Rng(seed);
    }

    function next(Rng memory r) internal pure returns (uint256) {
        r.s = uint256(keccak256(abi.encode(r.s)));
        return r.s;
    }

    function below(Rng memory r, uint256 n) internal pure returns (uint256) {
        return n == 0 ? 0 : next(r) % n;
    }

    function chance(Rng memory r, uint256 pct) internal pure returns (bool) {
        return below(r, 100) < pct;
    }

    /// Lengths that stress word boundaries: 0, 1, 31, 32, 33, 63, 64, 65, multiples of 32, random.
    function edgeLen(Rng memory r) internal pure returns (uint256) {
        uint256 p = below(r, 14);
        if (p == 0) return 0;
        if (p == 1) return 1;
        if (p == 2) return 31;
        if (p == 3) return 32;
        if (p == 4) return 33;
        if (p == 5) return 63;
        if (p == 6) return 64;
        if (p == 7) return 65;
        if (p == 8) return 96;
        if (p == 9) return 128;
        if (p == 10) return 32 * below(r, 11);
        return below(r, 321);
    }

    function randBytes(Rng memory r, uint256 len) internal pure returns (bytes memory b) {
        b = new bytes(len);
        bytes32 w;
        for (uint256 i; i < len; ++i) {
            if (i % 32 == 0) w = bytes32(next(r));
            b[i] = w[i % 32];
        }
    }

    function pad32(bytes memory b) internal pure returns (bytes memory) {
        return bytes.concat(b, new bytes((32 - (b.length % 32)) % 32));
    }

    /// ABI tail of a `bytes` value: w(len) || pad32(data). Equals abi.encode(data)[32:].
    function tailOf(bytes memory data) internal pure returns (bytes memory) {
        return bytes.concat(abi.encode(data.length), pad32(data));
    }

    function randTail(Rng memory r) internal pure returns (bytes memory) {
        return tailOf(randBytes(r, edgeLen(r)));
    }

    /// Kinds: 0 = 32-byte word, 1 = valid bytes tail, 2 = raw multiple of 32, 3 = arbitrary length.
    function stateElem(Rng memory r) internal pure returns (bytes memory) {
        uint256 p = below(r, 100);
        if (p < 40) return abi.encode(next(r));
        if (p < 75) return randTail(r);
        if (p < 88) return randBytes(r, 32 * below(r, 6));
        return randBytes(r, edgeLen(r));
    }

    function state(Rng memory r, uint256 maxLen) internal pure returns (bytes[] memory s) {
        s = new bytes[](below(r, maxLen + 1));
        for (uint256 i; i < s.length; ++i) {
            s[i] = stateElem(r);
        }
    }

    /// Picks a slot whose element satisfies `pred`; returns (found, slot).
    function slotWhere(Rng memory r, bytes[] memory s, bool wantStatic) internal pure returns (bool, uint256) {
        if (s.length == 0) return (false, 0);
        uint256 start = below(r, s.length);
        for (uint256 i; i < s.length && i < 128; ++i) {
            uint256 j = (start + i) % s.length;
            if (j > 0x7f) continue;
            bool ok = wantStatic ? s[j].length == 32 : s[j].length % 32 == 0;
            if (ok) return (true, j);
        }
        return (false, 0);
    }

    /// One input index byte, biased towards valid choices.
    function indexByte(Rng memory r, bytes[] memory s) internal pure returns (uint8) {
        uint256 p = below(r, 100);
        if (p < 45) {
            (bool f, uint256 j) = slotWhere(r, s, true);
            if (f) return uint8(j);
        } else if (p < 80) {
            (bool f, uint256 j) = slotWhere(r, s, false);
            if (f) return uint8(0x80 | j);
        } else if (p < 87) {
            return 0xfe;
        } else if (p < 94) {
            // in-range slot, any type
            if (s.length > 0) {
                uint256 j = below(r, s.length < 128 ? s.length : 128);
                return uint8(chance(r, 50) ? j : (0x80 | j));
            }
        }
        // anything except END_OF_ARGS (end is placed explicitly)
        return uint8(below(r, 255));
    }

    /// 32-byte index list with `k` args (k = 32 means no terminator).
    function indices(Rng memory r, bytes[] memory s, uint256 k) internal pure returns (bytes32) {
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) {
            if (j < k) b[j] = bytes1(indexByte(r, s));
            else if (j == k) b[j] = bytes1(0xff);
            else b[j] = bytes1(uint8(next(r))); // garbage after END must be ignored
        }
        return bytes32(b);
    }

    function argCountChoice(Rng memory r) internal pure returns (uint256) {
        uint256 p = below(r, 100);
        if (p < 70) return below(r, 7); // 0..6, the short-command range
        if (p < 85) return 7 + below(r, 25); // 7..31
        return 32; // max: no terminator at all
    }
}
