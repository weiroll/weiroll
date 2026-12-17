// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

/// @notice Assembly-free reference model of src/CommandBuilder.sol, written directly from
///         docs/formal/SPEC.md sections 4 and 5. Functional: it never mutates its inputs.
/// @dev    Revert order and revert data match the spec (and the production error strings) so that
///         differential tests can compare (success, returndata) byte-for-byte.
library RefCommandBuilder {
    uint8 internal constant IDX_VARIABLE_LENGTH = 0x80;
    uint8 internal constant IDX_VALUE_MASK = 0x7f;
    uint8 internal constant IDX_END_OF_ARGS = 0xff;
    uint8 internal constant IDX_USE_STATE = 0xfe;

    /// Number of arguments: position of the first END_OF_ARGS byte, or 32.
    function argCount(bytes32 indices) internal pure returns (uint256 k) {
        while (k < 32 && uint8(indices[k]) != IDX_END_OF_ARGS) {
            ++k;
        }
    }

    /// b[32:]
    function dropFirstWord(bytes memory b) internal pure returns (bytes memory r) {
        r = new bytes(b.length - 32);
        for (uint256 i; i < r.length; ++i) {
            r[i] = b[i + 32];
        }
    }

    /// SPEC 4.2: sel || H_0 .. H_{k-1} || tails
    function buildInputs(bytes[] memory state, bytes4 selector, bytes32 indices)
        internal
        pure
        returns (bytes memory)
    {
        uint256 k = argCount(indices);
        bytes memory head;
        bytes memory tail;
        bytes memory stateTail; // computed once (pure function of `state`, so caching is exact)
        bool haveStateTail;
        for (uint256 j; j < k; ++j) {
            uint8 b = uint8(indices[j]);
            if (b == IDX_USE_STATE) {
                if (!haveStateTail) {
                    stateTail = dropFirstWord(abi.encode(state));
                    haveStateTail = true;
                }
                head = bytes.concat(head, abi.encode(32 * k + tail.length));
                tail = bytes.concat(tail, stateTail);
            } else if (b & IDX_VARIABLE_LENGTH != 0) {
                bytes memory v = state[b & IDX_VALUE_MASK];
                require(v.length % 32 == 0, "Dynamic state variables must be a multiple of 32 bytes");
                head = bytes.concat(head, abi.encode(32 * k + tail.length));
                tail = bytes.concat(tail, v);
            } else {
                bytes memory v = state[b];
                require(v.length == 32, "Static state variables must be 32 bytes");
                head = bytes.concat(head, v);
            }
        }
        return bytes.concat(selector, head, tail);
    }

    function copy(bytes[] memory state) internal pure returns (bytes[] memory s2) {
        s2 = new bytes[](state.length);
        for (uint256 i; i < state.length; ++i) {
            s2[i] = state[i];
        }
    }

    /// SPEC 5.1
    function writeOutputs(bytes[] memory state, bytes1 index, bytes memory output)
        internal
        pure
        returns (bytes[] memory)
    {
        uint8 b = uint8(index);
        if (b == IDX_END_OF_ARGS) return state;
        if (b == IDX_USE_STATE) return abi.decode(output, (bytes[]));

        bytes[] memory s2 = copy(state);
        if (b & IDX_VARIABLE_LENGTH != 0) {
            // A single dynamic return value is `w(0x20) || tail`; anything shorter than one word
            // cannot be that (SPEC 5.1, hardening note H1).
            require(
                output.length >= 32 && uint256(bytes32(output)) == 32,
                "Only one return value permitted (variable)"
            );
            s2[b & IDX_VALUE_MASK] = dropFirstWord(output); // bounds-checked (SPEC 6.3)
        } else {
            require(output.length == 32, "Only one return value permitted (static)");
            s2[b] = output;
        }
        return s2;
    }

    /// SPEC 5.2 (index deliberately unmasked, matching the production code; see H3)
    function writeTuple(bytes[] memory state, bytes1 index, bytes memory output)
        internal
        pure
        returns (bytes[] memory)
    {
        uint8 b = uint8(index);
        if (b == IDX_END_OF_ARGS) return state;
        bytes[] memory s2 = copy(state);
        s2[b] = bytes.concat(abi.encode(output.length), output);
        return s2;
    }
}
