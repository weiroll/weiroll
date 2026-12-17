// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "src/CommandBuilder.sol";
import "src/test/TestableVM.sol";
import "../ref/RefCommandBuilder.sol";

/// External wrapper around the production library so reverts can be captured byte-for-byte.
contract RealCB {
    using CommandBuilder for bytes[];

    function buildInputs(bytes[] memory s, bytes4 sel, bytes32 indices) external view returns (bytes memory) {
        return s.buildInputs(sel, indices);
    }

    function writeOutputs(bytes[] memory s, bytes1 o, bytes memory r) external pure returns (bytes[] memory) {
        return s.writeOutputs(o, r);
    }

    function writeTuple(bytes[] memory s, bytes1 o, bytes memory r) external view returns (bytes[] memory) {
        s.writeTuple(o, r);
        return s;
    }
}

/// External wrapper around the reference model, same ABI as RealCB.
contract RefCB {
    using RefCommandBuilder for bytes[];

    function buildInputs(bytes[] memory s, bytes4 sel, bytes32 indices) external pure returns (bytes memory) {
        return s.buildInputs(sel, indices);
    }

    function writeOutputs(bytes[] memory s, bytes1 o, bytes memory r) external pure returns (bytes[] memory) {
        return s.writeOutputs(o, r);
    }

    function writeTuple(bytes[] memory s, bytes1 o, bytes memory r) external pure returns (bytes[] memory) {
        return s.writeTuple(o, r);
    }
}
