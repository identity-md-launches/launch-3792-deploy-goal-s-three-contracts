// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {stdError} from "forge-std/Test.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {LaunchBase} from "../launch/LaunchBase.sol";

/// @notice Reputation registry whose index moves by a scripted step for each feedback.
contract SteppingReputation {
    address public immutable getIdentityRegistry;
    uint64 public index;
    int256 public step;

    constructor(address identityRegistry_, uint64 index_, int256 step_) {
        getIdentityRegistry = identityRegistry_;
        index = index_;
        step = step_;
    }

    function giveFeedback(uint256, int128, uint8, string memory, string memory, string memory, string memory, bytes32)
        external
    {
        index = uint64(uint256(int256(uint256(index)) + step));
    }

    function getLastIndex(uint256, address) external view returns (uint64) {
        return index;
    }
}

/// @notice A benchmark stores the index of its own feedback, so it is recorded only when the
///         reputation registry moved by exactly one: not by none, not by two, not backwards.
contract AgentReputationAdapterFeedbackIndexTest is LaunchBase {
    uint256 internal agent;
    uint256 internal subject;

    function setUp() public {
        _launch();
        _configure(3, 2, 0);
        vm.prank(stranger);
        agent = identity.register();
        vm.prank(sponsor);
        subject = identity.register();
    }

    function _submit(SteppingReputation rep) internal returns (uint256 id, uint64 index) {
        vm.prank(stranger);
        return adapter.submitBenchmark(
            IAgentReputationAdapter.BenchmarkInput({
                identityRegistry: address(identity),
                reputationRegistry: address(rep),
                agentId: agent,
                subjectAgentId: subject,
                commitHash: commitHash,
                value: type(int128).min,
                valueDecimals: 18,
                resultHash: bytes32(0),
                benchmarkTag: "t",
                resultURI: ""
            })
        );
    }

    function testFuzz_FeedbackIndex_anyStepButOneIsRefusedAndRolledBack(uint64 start, int256 step) public {
        start = uint64(bound(start, 100, type(uint64).max - 100));
        step = bound(step, -100, 100);
        SteppingReputation rep = new SteppingReputation(address(identity), start, step);
        if (step == 1) {
            (, uint64 index) = _submit(rep);
            assertEq(index, start + 1);
            return;
        }
        vm.expectRevert(IAgentReputationAdapter.FeedbackNotRecorded.selector);
        _submit(rep);
        assertEq(rep.index(), start, "the feedback is rolled back with the benchmark");
        assertEq(adapter.benchmarkCount(), 0);
        assertEq(adapter.benchmarkCountOf(commitHash), 0);
    }

    function test_FeedbackIndex_theStepsNextToOne() public {
        int256[3] memory steps = [int256(-1), 0, 2];
        for (uint256 i = 0; i < steps.length; ++i) {
            SteppingReputation rep = new SteppingReputation(address(identity), 7, steps[i]);
            vm.expectRevert(IAgentReputationAdapter.FeedbackNotRecorded.selector);
            _submit(rep);
        }
        (uint256 id, uint64 index) = _submit(new SteppingReputation(address(identity), 7, 1));
        assertEq(id, 0);
        assertEq(index, 8);
        assertEq(adapter.getBenchmark(0).feedbackIndex, 8);
        assertEq(adapter.getBenchmark(0).value, type(int128).min);
    }

    /// @dev A registry at the last index can record nothing more: the call reverts, it never wraps.
    function test_FeedbackIndex_neverWrapsAtTheMaximum() public {
        SteppingReputation rep = new SteppingReputation(address(identity), type(uint64).max, 1);
        vm.expectRevert(stdError.arithmeticError);
        _submit(rep);
        assertEq(adapter.benchmarkCount(), 0);
    }
}
