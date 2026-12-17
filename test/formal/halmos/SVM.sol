// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

/// Minimal subset of the Halmos symbolic cheatcodes (same address and signatures as
/// a16z/halmos-cheatcodes SymTest), vendored to avoid another submodule.
interface SVM {
    function createUint(uint256 bits, string memory name) external pure returns (uint256);
    function createBytes(uint256 len, string memory name) external pure returns (bytes memory);
    function createBytes32(string memory name) external pure returns (bytes32);
    function createBytes4(string memory name) external pure returns (bytes4);
    function createAddress(string memory name) external pure returns (address);
    function createBool(string memory name) external pure returns (bool);
}

abstract contract SymTest {
    SVM internal constant svm = SVM(0xF3993A62377BCd56AE39D773740A5390411E8BC9);
}
