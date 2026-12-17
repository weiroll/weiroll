// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "./utils/ScriptDiff.sol";

/// Random multi-command scripts (1-4 commands, all call types, tuple / whole-state / static /
/// dynamic outputs, reserved flag bits) on the production VM vs the reference interpreter.
/// Checks: same success, same final state, same revert data (except ExecutionFailed payload), and
/// the invariant that slots never named as an output are unchanged.
///
/// Exclusions (tested unrestricted in KnownBugs.t.sol):
///   [B1] extended commands      [B2] dynamic output slot >= state.length
///   [B3]/[B4] ExecutionFailed message and command_index are not compared
contract VMDiffTest is ScriptDiff {
    function testFuzz_scripts_matchReference(uint256 seed) public {
        _compare(seed, Opts({allowExtended: false, allowDynamicOutOfRange: false, strictFailureData: false}));
    }
}
