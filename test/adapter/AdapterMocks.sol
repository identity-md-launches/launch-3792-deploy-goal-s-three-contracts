// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC8004Reputation} from "../../src/interfaces/IERC8004Reputation.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";

/// @notice Reputation registry whose `getIdentityRegistry()` always reverts, for testing that a
///         malformed registry's revert propagates out of `submitBenchmark`.
contract RevertingIdentityLookupReputation {
    function getIdentityRegistry() external pure returns (address) {
        revert("RevertingIdentityLookupReputation: boom");
    }
}

/// @notice Reputation registry bound to a fixed (wrong) identity registry, for testing
///         `NamespaceMismatch`.
contract WrongNamespaceReputation {
    address public immutable boundIdentityRegistry;

    constructor(address boundIdentityRegistry_) {
        boundIdentityRegistry = boundIdentityRegistry_;
    }

    function getIdentityRegistry() external view returns (address) {
        return boundIdentityRegistry;
    }
}

/// @notice Reputation registry that accepts `giveFeedback` but never advances `getLastIndex`, so the
///         adapter's own post-check must revert with `FeedbackNotRecorded`.
contract SilentReputation {
    address public immutable identityRegistry;

    constructor(address identityRegistry_) {
        identityRegistry = identityRegistry_;
    }

    function getIdentityRegistry() external view returns (address) {
        return identityRegistry;
    }

    function giveFeedback(uint256, int128, uint8, string memory, string memory, string memory, string memory, bytes32)
        external {
        // intentionally does not record anything
    }

    function getLastIndex(uint256, address) external pure returns (uint64) {
        return 0;
    }
}

/// @notice Reputation registry that, while `giveFeedback` runs, calls back into the adapter to prove
///         `nonReentrant` blocks the reentrant call.
contract ReentrantReputation {
    address public immutable identityRegistry;
    address public target;
    uint64 private _lastIndex;

    constructor(address identityRegistry_) {
        identityRegistry = identityRegistry_;
    }

    function setTarget(address target_) external {
        target = target_;
    }

    function getIdentityRegistry() external view returns (address) {
        return identityRegistry;
    }

    function giveFeedback(
        uint256 agentId,
        int128,
        uint8,
        string memory,
        string memory,
        string memory,
        string memory,
        bytes32
    ) external {
        _lastIndex += 1;
        // Reenter the adapter mid-flight; must revert with ReentrancyGuardReentrantCall.
        IAgentReputationAdapter(target)
            .attest(identityRegistry, agentId, bytes32(uint256(1)), bytes32(0), bytes32(0), "");
    }

    function getLastIndex(uint256, address) external view returns (uint64) {
        return _lastIndex;
    }
}
