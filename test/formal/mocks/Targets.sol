// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

/// Returns its calldata verbatim (raw, not ABI-encoded). With the tuple flag set, the VM stores
/// `w(len) || msg.data`, which lets end-to-end tests observe the exact calldata the VM built.
/// Context-free, so delegatecall / call / staticcall all behave the same.
contract Echo {
    fallback(bytes calldata input) external payable returns (bytes memory) {
        return input;
    }
}

/// Return-shape and revert-shape fixtures. All functions are context-free.
contract Shapes {
    error Custom(uint256 a, uint256 b);

    function word(uint256 x) external pure returns (uint256) {
        return x;
    }

    function blob(bytes calldata b) external pure returns (bytes memory) {
        return b;
    }

    function cat(bytes calldata a, bytes calldata b) external pure returns (bytes memory) {
        return bytes.concat(a, b);
    }

    function add(uint256 a, uint256 b) external pure returns (uint256) {
        unchecked {
            return a + b;
        }
    }

    function pair(uint256 a, uint256 b) external pure returns (uint256, uint256) {
        return (b, a);
    }

    function nothing() external pure {}

    function states(bytes[] calldata s) external pure returns (bytes[] memory) {
        return s;
    }

    function failString(string calldata m) external pure {
        revert(m);
    }

    function failRaw(bytes calldata d) external pure {
        bytes memory m = d;
        assembly {
            revert(add(m, 32), mload(m))
        }
    }

    function failEmpty() external pure {
        revert();
    }

    function returnRaw(bytes calldata d) external pure {
        bytes memory m = d;
        assembly {
            return(add(m, 32), mload(m))
        }
    }
}

/// Context probe: reports execution context. Used to tell call types apart.
contract Ctx {
    uint256 public writes;

    function whoami() external payable returns (address self, address sender, uint256 value) {
        return (address(this), msg.sender, msg.value);
    }

    function viewWhoami() external view returns (address self, address sender) {
        return (address(this), msg.sender);
    }

    function poke() external returns (uint256) {
        return ++writes;
    }

    function nonPayable() external pure returns (uint256) {
        return 1;
    }
}
