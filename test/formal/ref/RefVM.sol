// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "./RefCommandBuilder.sol";

/// @notice Assembly-free reference interpreter for src/VM.sol, written from docs/formal/SPEC.md
///         section 3. Differences from production are the spec decisions:
///         - extended commands take their indices from the NEXT word (SPEC 3.2, B1)
///         - ExecutionFailed.command_index is the index of the failing command (SPEC 6.1, B4)
///         - non-Error(string) revert data is passed through raw as the message (SPEC 6.1, B3;
///           one admissible policy: the spec only requires "clean revert, message derived from D")
contract RefVM {
    using RefCommandBuilder for bytes[];

    error ExecutionFailed(uint256 command_index, address target, string message);

    function shortIndices(bytes32 c) internal pure returns (bytes32) {
        bytes memory b = new bytes(32);
        for (uint256 j; j < 32; ++j) {
            b[j] = j < 6 ? c[5 + j] : bytes1(0xff);
        }
        return bytes32(b);
    }

    function shiftIndices(bytes32 indices) internal pure returns (bytes32) {
        bytes memory b = new bytes(32);
        for (uint256 j; j < 31; ++j) {
            b[j] = indices[j + 1];
        }
        b[31] = bytes1(0xff);
        return bytes32(b);
    }

    function word(bytes memory d, uint256 at) internal pure returns (uint256 w) {
        for (uint256 j; j < 32; ++j) {
            w = (w << 8) | uint8(d[at + j]);
        }
    }

    /// SPEC 6.1 policy used by the reference (and by docs/formal/proposed-fixes.patch):
    /// - empty D                                  -> "Unknown"
    /// - canonical Error(string): sel, w(0x20), w(L), L <= |D|-68 -> the string ("Unknown" if L == 0)
    /// - anything else                            -> D verbatim
    function message(bytes memory d) internal pure returns (string memory) {
        if (d.length == 0) return "Unknown";
        if (d.length >= 68 && bytes4(d) == bytes4(0x08c379a0) && word(d, 4) == 32) {
            uint256 len = word(d, 36);
            if (len <= d.length - 68) {
                if (len == 0) return "Unknown";
                bytes memory str = new bytes(len);
                for (uint256 j; j < len; ++j) str[j] = d[68 + j];
                return string(str);
            }
        }
        return string(d);
    }

    function execute(bytes32[] calldata commands, bytes[] memory state)
        external
        payable
        returns (bytes[] memory)
    {
        for (uint256 i; i < commands.length; ++i) {
            uint256 commandIndex = i;
            bytes32 c = commands[i];
            uint8 f = uint8(c[4]);
            bytes32 indices;
            if (f & 0x80 != 0) {
                ++i;
                indices = commands[i]; // reverts if the extended command is last (SPEC 6.4)
            } else {
                indices = shortIndices(c);
            }
            address target = address(uint160(uint256(c)));
            bytes4 sel = bytes4(c);

            bool ok;
            bytes memory out;
            uint8 ct = f & 0x03;
            if (ct == 0) {
                (ok, out) = target.delegatecall(state.buildInputs(sel, indices));
            } else if (ct == 1) {
                (ok, out) = target.call(state.buildInputs(sel, indices));
            } else if (ct == 2) {
                (ok, out) = target.staticcall(state.buildInputs(sel, indices));
            } else {
                bytes memory v = state[uint8(indices[0])];
                require(v.length == 32, "_execute: value call has no value indicated.");
                (ok, out) = target.call{value: uint256(bytes32(v))}(
                    state.buildInputs(sel, shiftIndices(indices))
                );
            }
            if (!ok) revert ExecutionFailed(commandIndex, target, message(out));

            if (f & 0x40 != 0) {
                state = state.writeTuple(c[11], out);
            } else {
                state = state.writeOutputs(c[11], out);
            }
        }
        return state;
    }

    receive() external payable {}
}
