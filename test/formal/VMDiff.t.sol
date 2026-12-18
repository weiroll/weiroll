// SPDX-License-Identifier: MIT
pragma solidity ^0.8.11;

import "./utils/ScriptDiff.sol";

/// Random multi-command scripts (1-4 commands, all call types, tuple / whole-state / static /
/// dynamic outputs, reserved flag bits) on the production VM vs the reference interpreter.
/// Includes extended commands (up to 32 args, and a trailing extended command) and out-of-range
/// dynamic outputs. Checks: same success, same final state, byte-identical revert data including
/// ExecutionFailed's command_index and message, and the invariant that slots never named as an
/// output are unchanged.
contract VMDiffTest is ScriptDiff {
    function testFuzz_scripts_matchReference(uint256 seed) public {
        _compare(seed, Opts({allowExtended: true, allowDynamicOutOfRange: true, strictFailureData: true}));
    }
}
