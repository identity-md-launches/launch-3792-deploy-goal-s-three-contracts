// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IntegrationBase} from "./IntegrationBase.sol";

import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";

/// @notice Economic and time boundaries, failed ownership operations, snapshot safety under the
///         owner's allowed changes, exits after renunciation and oracle silence, and fuzzing of
///         amounts and timestamps, all on the real contracts.
contract ModelHubEconomicsTest is IntegrationBase {
    address internal treasury2 = makeAddr("treasury2");
    address internal feeRecipient2 = makeAddr("feeRecipient2");
    address internal auditor3 = makeAddr("auditor3");

    uint256[] internal panel2Keys;
    address[] internal panel2Signers;
    uint256[] internal panel2AgentIds;

    // ------------------------------------------------------------ helpers

    function _unauthorized(address who) private pure returns (bytes memory) {
        return abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
    }

    function _tune(uint256 minStake, uint256 period, uint256 feeBps) private {
        vm.prank(owner);
        staking.tuneEconomicParams(minStake, period, feeBps);
    }

    function _positionHash(uint256 id) private view returns (bytes32) {
        return keccak256(abi.encode(staking.getPosition(id)));
    }

    /// @dev A second resolver: 3 fresh seats, another fee recipient.
    function _deployResolver2() private returns (MockDisputeResolver r) {
        r = new MockDisputeResolver(address(identity), feeRecipient2);
        for (uint256 i = 0; i < 3; ++i) {
            (address signer, uint256 key) = makeAddrAndKey(string.concat("panel2-seat", vm.toString(i)));
            panel2Keys.push(key);
            panel2Signers.push(signer);
            panel2AgentIds.push(_registerAgent(signer));
        }
        r.setPanel(panel2Signers, panel2AgentIds);
    }

    function _sigs2(uint256 id, bool upheld) private view returns (ISecurityStaking.VerdictSignature[] memory sigs) {
        bytes32 digest = staking.hashVerdict(id, upheld);
        sigs = new ISecurityStaking.VerdictSignature[](2);
        sigs[0] = ISecurityStaking.VerdictSignature(0, _sign(panel2Keys[0], digest));
        sigs[1] = ISecurityStaking.VerdictSignature(2, _sign(panel2Keys[2], digest));
    }

    function _expectTuneRevert(bytes memory err, uint256 minStake, uint256 period, uint256 feeBps) private {
        vm.expectRevert(err);
        vm.prank(owner);
        staking.tuneEconomicParams(minStake, period, feeBps);
    }

    // --------------------------------------------- parameter boundaries

    function test_Bounds_tuneEconomicParamsEveryEdge() public {
        assertEq(staking.minStake(), 100e6);
        assertEq(staking.challengePeriod(), 7 days);
        assertEq(staking.bountyFeeBps(), 500);

        // minStake: [10e6, 1_000_000e6]
        _expectTuneRevert(
            abi.encodeWithSelector(ISecurityStaking.MinStakeOutOfRange.selector, 10e6 - 1), 10e6 - 1, 7 days, 500
        );
        _expectTuneRevert(abi.encodeWithSelector(ISecurityStaking.MinStakeOutOfRange.selector, 0), 0, 7 days, 500);
        _expectTuneRevert(
            abi.encodeWithSelector(ISecurityStaking.MinStakeOutOfRange.selector, 1_000_000e6 + 1),
            1_000_000e6 + 1,
            7 days,
            500
        );
        // challengePeriod: [1 day, 14 days]
        _expectTuneRevert(
            abi.encodeWithSelector(ISecurityStaking.ChallengePeriodOutOfRange.selector, 1 days - 1),
            100e6,
            1 days - 1,
            500
        );
        _expectTuneRevert(abi.encodeWithSelector(ISecurityStaking.ChallengePeriodOutOfRange.selector, 0), 100e6, 0, 500);
        _expectTuneRevert(
            abi.encodeWithSelector(ISecurityStaking.ChallengePeriodOutOfRange.selector, 14 days + 1),
            100e6,
            14 days + 1,
            500
        );
        // fee: [0, 1500]
        _expectTuneRevert(abi.encodeWithSelector(ISecurityStaking.FeeTooHigh.selector, 1_501), 100e6, 7 days, 1_501);
        _expectTuneRevert(abi.encodeWithSelector(ISecurityStaking.FeeTooHigh.selector, 10_000), 100e6, 7 days, 10_000);
        // One bad value voids the whole call, whatever the others are.
        _expectTuneRevert(abi.encodeWithSelector(ISecurityStaking.FeeTooHigh.selector, 1_501), 10e6, 1 days, 1_501);

        assertEq(staking.minStake(), 100e6);
        assertEq(staking.challengePeriod(), 7 days);
        assertEq(staking.bountyFeeBps(), 500);

        _tune(10e6, 1 days, 0);
        assertEq(staking.minStake(), 10e6);
        assertEq(staking.challengePeriod(), 1 days);
        assertEq(staking.bountyFeeBps(), 0);
        _tune(1_000_000e6, 14 days, 1_500);
        assertEq(staking.minStake(), 1_000_000e6);
        assertEq(staking.challengePeriod(), 14 days);
        assertEq(staking.bountyFeeBps(), 1_500);
    }

    function test_Bounds_minStakeEdgesInBothTokenDecimals() public {
        _fund(usdc, auditor, type(uint128).max);
        _fund(dai, auditor, type(uint128).max);
        uint256[3] memory mins = [uint256(10e6), 100e6, 1_000_000e6];
        for (uint256 i = 0; i < 3; ++i) {
            _tune(mins[i], 7 days, 500);
            uint256 min6 = mins[i];
            uint256 min18 = mins[i] * 1e12;
            assertEq(staking.minStakeFor(address(usdc)), min6);
            assertEq(staking.minStakeFor(address(dai)), min18);

            vm.startPrank(auditor);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, min6 - 1, min6));
            staking.stake(headCommit, address(usdc), min6 - 1);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, min18 - 1, min18));
            staking.stake(headCommit, address(dai), min18 - 1);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, 0, min6));
            staking.stake(headCommit, address(usdc), 0);
            uint256 a = staking.stake(headCommit, address(usdc), min6);
            uint256 b = staking.stake(headCommit, address(dai), min18);
            vm.stopPrank();
            assertEq(staking.getPosition(a).bond, min6 / 10);
            assertEq(staking.getPosition(b).bond, min18 / 10);
        }
        // Raising the minimum never closes or blocks a position opened under a lower one.
        skip(7 days);
        vm.prank(auditor);
        staking.release(1); // the 10e6 USDC position, minStake now 1_000_000e6
        assertEq(staking.claimable(auditor, address(usdc)), 10e6);
        _assertSolvent(usdc);
        _assertSolvent(dai);
    }

    /// @dev For the shortest and the longest challenge period: the last second of the window takes
    ///      a challenge and refuses a release; the deadline second does the opposite.
    function test_Bounds_challengePeriodEdges() public {
        uint256[2] memory periods = [uint256(1 days), 14 days];
        for (uint256 i = 0; i < 2; ++i) {
            _tune(100e6, periods[i], 500);
            uint256 a = _stakeAs(auditor, headCommit, usdc, 100e6);
            uint256 b = _stakeAs(auditor, headCommit, usdc, 100e6);
            uint64 deadline = staking.getPosition(a).challengeDeadline;
            assertEq(deadline, _now() + periods[i]);
            _fund(usdc, challenger, 20e6);
            bytes32 commitment = staking.computeCommitment(b, challenger, EVIDENCE, SALT);

            vm.warp(deadline - 1);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadline));
            vm.prank(auditor);
            staking.release(a);
            _commitAs(challenger, a);

            vm.warp(deadline);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowClosed.selector, deadline));
            vm.prank(challenger);
            staking.commitChallenge(b, commitment);
            vm.prank(auditor);
            staking.release(b);
            assertEq(uint8(_state(a)), uint8(ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
            assertEq(uint8(_state(b)), uint8(ISecurityStaking.PositionState.RELEASED));
        }
    }

    function test_Bounds_revealWindowEdges() public {
        uint256 a = _stakeAs(auditor, headCommit, usdc, 100e6);
        uint256 b = _stakeAs(auditor, headCommit, usdc, 100e6);
        _commitAs(challenger, a);
        _commitAs(challenger, b);
        uint64 revealDeadline = staking.getChallenge(a).revealDeadline;
        assertEq(revealDeadline, _now() + 1 days);

        vm.expectRevert(ISecurityStaking.RevealTooEarly.selector);
        vm.prank(challenger);
        staking.revealChallenge(a, EVIDENCE, SALT, EVIDENCE_URI);

        vm.warp(revealDeadline);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.RevealWindowOpen.selector, revealDeadline));
        staking.expireChallenge(a);
        vm.prank(challenger);
        staking.revealChallenge(a, EVIDENCE, SALT, EVIDENCE_URI); // the last second is inside

        vm.warp(uint256(revealDeadline) + 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.RevealWindowClosed.selector, revealDeadline));
        vm.prank(challenger);
        staking.revealChallenge(b, EVIDENCE, SALT, EVIDENCE_URI);
        vm.prank(stranger);
        staking.expireChallenge(b);
        assertEq(uint8(_state(a)), uint8(ISecurityStaking.PositionState.DISPUTED));
        assertEq(uint8(_state(b)), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.claimable(treasury, address(usdc)), 10e6);
        assertEq(staking.claimable(challenger, address(usdc)), 0);
        // A revealed challenge cannot be expired.
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.WrongState.selector, a, ISecurityStaking.PositionState.DISPUTED)
        );
        staking.expireChallenge(a);
    }

    function test_Bounds_oracleDeadlineEdges() public {
        uint256 a = _stakeAs(auditor, headCommit, usdc, 100e6);
        uint256 b = _stakeAs(auditor, headCommit, usdc, 100e6);
        _commitAs(challenger, a);
        _commitAs(challenger, b);
        skip(1);
        vm.startPrank(challenger);
        staking.revealChallenge(a, EVIDENCE, SALT, EVIDENCE_URI);
        staking.revealChallenge(b, EVIDENCE, SALT, EVIDENCE_URI);
        vm.stopPrank();
        uint64 oracleDeadline = staking.getChallenge(a).oracleDeadline;
        assertEq(oracleDeadline, _now() + 14 days);
        ISecurityStaking.VerdictSignature[] memory sigsB = _sigs(b, true, _seats(0, 1, 4));

        vm.warp(oracleDeadline);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlineNotPassed.selector, oracleDeadline));
        staking.exitOracleTimeout(a);
        _resolve(a, true); // the last second still belongs to the oracle

        vm.warp(uint256(oracleDeadline) + 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlinePassed.selector, oracleDeadline));
        staking.resolveDispute(b, true, panelSigners, panelAgentIds, sigsB);
        vm.prank(stranger);
        staking.exitOracleTimeout(b);
        assertEq(uint8(_state(a)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(uint8(_state(b)), uint8(ISecurityStaking.PositionState.TIMED_OUT));
        assertEq(staking.claimable(auditor, address(usdc)), 100e6);
        assertEq(staking.claimable(challenger, address(usdc)), 70e6 + 10e6 + 10e6);
    }

    /// @dev Fee 0 and fee 1500 bps (the cap) on the same bounty.
    function test_Bounds_bountyFeeEdges() public {
        _tune(100e6, 1 days, 0);
        uint256 a = _stakeAs(auditor, headCommit, usdc, 100e6);
        _tune(100e6, 1 days, 1_500);
        uint256 b = _stakeAs(auditor2, headCommit, usdc, 100e6);
        _bounty(headCommit, usdc, 200e6);
        skip(1 days);
        vm.prank(auditor);
        staking.release(a);
        vm.prank(auditor2);
        staking.release(b);
        assertEq(staking.claimable(auditor, address(usdc)), 200e6, "fee 0: whole bounty");
        assertEq(staking.claimable(auditor2, address(usdc)), 185e6, "fee 1500 bps");
        assertEq(staking.claimable(treasury, address(usdc)), 15e6);
        _withdraw(auditor, usdc);
        _withdraw(auditor2, usdc);
        _withdraw(treasury, usdc);
        assertEq(usdc.balanceOf(address(staking)), 0);
    }

    // ------------------------------------------ failed ownership operations

    function test_Ownership_everyFailedOperationLeavesStateUnchanged() public {
        MockERC20 extra = new MockERC20("Extra", "XTR", 8);
        address newOwner = makeAddr("newOwner");
        bytes32 termsBefore = staking.currentTermsHash();

        address[3] memory outsiders = [stranger, treasury, address(resolver)];
        for (uint256 i = 0; i < 3; ++i) {
            address who = outsiders[i];
            vm.startPrank(who);
            vm.expectRevert(_unauthorized(who));
            staking.setTreasury(who);
            vm.expectRevert(_unauthorized(who));
            staking.addSupportedStablecoin(address(extra));
            vm.expectRevert(_unauthorized(who));
            staking.setDisputeResolver(address(resolver), 5);
            vm.expectRevert(_unauthorized(who));
            staking.tuneEconomicParams(10e6, 1 days, 0);
            vm.expectRevert(_unauthorized(who));
            staking.transferOwnership(who);
            vm.expectRevert(_unauthorized(who));
            staking.renounceOwnership();
            vm.expectRevert(_unauthorized(who));
            staking.acceptOwnership();
            vm.stopPrank();
        }

        // The owner's own calls outside the bounds.
        MockERC20 five = new MockERC20("Five", "FIVE", 5);
        MockERC20 nineteen = new MockERC20("Nineteen", "NINETEEN", 19);
        vm.startPrank(owner);
        vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        staking.setTreasury(address(0));
        vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        staking.addSupportedStablecoin(address(0));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TokenAlreadySupported.selector, address(usdc)));
        staking.addSupportedStablecoin(address(usdc));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TokenDecimalsOutOfRange.selector, 5));
        staking.addSupportedStablecoin(address(five));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TokenDecimalsOutOfRange.selector, 19));
        staking.addSupportedStablecoin(address(nineteen));
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        staking.setDisputeResolver(stranger, 1);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        staking.setDisputeResolver(address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 0, 5));
        staking.setDisputeResolver(address(resolver), 0);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 2, 5));
        staking.setDisputeResolver(address(resolver), 2);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 6, 5));
        staking.setDisputeResolver(address(resolver), 6);
        vm.stopPrank();

        assertEq(staking.owner(), owner);
        assertEq(staking.pendingOwner(), address(0));
        assertEq(staking.treasury(), treasury);
        assertEq(staking.supportedStablecoinCount(), 2);
        assertFalse(staking.isSupportedStablecoin(address(extra)));
        assertEq(staking.currentTermsHash(), termsBefore);

        // Two-step transfer: the pending owner has no power, a stranger cannot accept, and the
        // old owner keeps its power until the hand-over is accepted.
        vm.prank(owner);
        staking.transferOwnership(newOwner);
        assertEq(staking.owner(), owner);
        vm.expectRevert(_unauthorized(newOwner));
        vm.prank(newOwner);
        staking.setTreasury(newOwner);
        vm.expectRevert(_unauthorized(stranger));
        vm.prank(stranger);
        staking.acceptOwnership();
        vm.prank(owner);
        staking.setTreasury(treasury2);
        vm.prank(newOwner);
        staking.acceptOwnership();
        assertEq(staking.owner(), newOwner);
        vm.expectRevert(_unauthorized(owner));
        vm.prank(owner);
        staking.setTreasury(treasury);
        vm.expectRevert(_unauthorized(owner));
        vm.prank(owner);
        staking.acceptOwnership();

        // Renunciation with a hand-over pending: both are gone for good.
        vm.startPrank(newOwner);
        staking.transferOwnership(owner);
        staking.renounceOwnership();
        vm.stopPrank();
        assertEq(staking.owner(), address(0));
        assertEq(staking.pendingOwner(), address(0));
        // (address(0) is the recorded owner now; no transaction can come from it.)
        address[3] memory former = [owner, newOwner, stranger];
        for (uint256 i = 0; i < 3; ++i) {
            vm.startPrank(former[i]);
            vm.expectRevert(_unauthorized(former[i]));
            staking.acceptOwnership();
            vm.expectRevert(_unauthorized(former[i]));
            staking.setTreasury(treasury);
            vm.expectRevert(_unauthorized(former[i]));
            staking.addSupportedStablecoin(address(extra));
            vm.expectRevert(_unauthorized(former[i]));
            staking.setDisputeResolver(address(resolver), THRESHOLD);
            vm.expectRevert(_unauthorized(former[i]));
            staking.tuneEconomicParams(10e6, 1 days, 0);
            vm.expectRevert(_unauthorized(former[i]));
            staking.transferOwnership(former[i]);
            vm.stopPrank();
        }
        assertEq(staking.treasury(), treasury2);
        assertEq(staking.supportedStablecoinCount(), 2);
    }

    function test_Ownership_registryRolesFailClosedAndStayInTheirRepository() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        bytes32 repoA = _createRepo(alice, "alice/a", bytes32(0), IModelRegistry.ModelRelation.BASE);
        bytes32 repoB = _createRepo(bob, "bob/b", repoA, IModelRegistry.ModelRelation.ADAPTER);
        bytes32 missing = keccak256("missing/repo");
        vm.prank(alice);
        registry.setMaintainer(repoA, hotSigner);

        // The maintainer is a writer, never an owner.
        vm.startPrank(hotSigner);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoOwner.selector, repoA, hotSigner));
        registry.setMaintainer(repoA, hotSigner);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoOwner.selector, repoA, hotSigner));
        registry.transferRepoOwnership(repoA, hotSigner);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotPendingRepoOwner.selector, repoA, hotSigner));
        registry.acceptRepoOwnership(repoA);
        // ... and only in its own repository, even one derived from it.
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, repoB, hotSigner));
        registry.pushCommit(repoB, bytes32(0), "bafy", "");
        registry.pushCommit(repoA, bytes32(0), "bafy-a0", "");
        vm.stopPrank();

        // The owner of the base has no power over a derivative, and the reverse.
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoOwner.selector, repoB, alice));
        registry.setMaintainer(repoB, alice);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, repoB, alice));
        registry.pushCommit(repoB, bytes32(0), "bafy", "");
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.RepoNotFound.selector, missing));
        registry.setMaintainer(missing, alice);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.RepoNotFound.selector, missing));
        registry.transferRepoOwnership(missing, alice);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.RepoNotFound.selector, missing));
        registry.pushCommit(missing, bytes32(0), "bafy", "");
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoOwner.selector, repoA, bob));
        vm.prank(bob);
        registry.transferRepoOwnership(repoA, bob);

        // A started transfer can be accepted only by its target, and can be retargeted.
        vm.prank(alice);
        registry.transferRepoOwnership(repoA, bob);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotPendingRepoOwner.selector, repoA, stranger));
        vm.prank(stranger);
        registry.acceptRepoOwnership(repoA);
        vm.prank(alice);
        registry.transferRepoOwnership(repoA, address(0)); // cancelled
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotPendingRepoOwner.selector, repoA, bob));
        vm.prank(bob);
        registry.acceptRepoOwnership(repoA);

        IModelRegistry.Repo memory r = registry.getRepo(repoA);
        assertEq(r.owner, alice);
        assertEq(r.maintainer, hotSigner);
        assertEq(r.commitCount, 1);
        assertEq(registry.commitCount(repoB), 0);
        // The staking owner has no role in the registry at all.
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoOwner.selector, baseRepo, owner));
        vm.prank(owner);
        registry.setMaintainer(baseRepo, owner);
    }

    // ---------------------------------------------------- snapshot safety

    /// @dev The owner uses every setter it has while positions are open. Open positions keep
    ///      their treasury, fee, panel, fee recipient, threshold and deadline to the last payout;
    ///      positions opened afterwards get the new terms.
    function test_Snapshot_allowedAdminChangesNeverTouchOpenPositions() public {
        uint256 idSlash = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        uint256 idHold = _stakeAs(auditor2, headCommit, usdc, 1_000e6);
        _bounty(headCommit, usdc, 200e6);
        bytes32 hSlash = _positionHash(idSlash);
        bytes32 hHold = _positionHash(idHold);
        uint64 oldDeadline = staking.getPosition(idHold).challengeDeadline;

        // Every allowed admin change at once.
        MockDisputeResolver resolver2 = _deployResolver2();
        MockERC20 extra = new MockERC20("Extra", "XTR", 8);
        vm.startPrank(owner);
        staking.setTreasury(treasury2);
        staking.setDisputeResolver(address(resolver2), 2);
        staking.tuneEconomicParams(2_000e6, 1 days, 1_500);
        staking.addSupportedStablecoin(address(extra));
        vm.stopPrank();
        assertEq(_positionHash(idSlash), hSlash);
        assertEq(_positionHash(idHold), hHold);

        // A new position: new minimum, new terms.
        _fund(usdc, auditor3, 1_999_999_999);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, 1_999_999_999, 2_000e6));
        vm.prank(auditor3);
        staking.stake(headCommit, address(usdc), 1_999_999_999);
        uint256 idNew = _stakeAs(auditor3, headCommit, usdc, 2_000e6);
        ISecurityStaking.Position memory pn = staking.getPosition(idNew);
        assertEq(pn.treasury, treasury2);
        assertEq(pn.feeRecipient, feeRecipient2);
        assertEq(pn.resolver, address(resolver2));
        assertEq(pn.threshold, 2);
        assertEq(pn.bountyFeeBps, 1_500);
        assertEq(pn.challengeDeadline, _now() + 1 days);
        _bounty(headCommit, usdc, 400e6); // 100 / 100 / 200

        // The old position is disputed after the change: the new panel is not its panel.
        _dispute(idSlash);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs2(idSlash, false);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(idSlash, false, panel2Signers, panel2AgentIds, sigs);
        // Old threshold (3), not the new one (2).
        sigs = _sigs(idSlash, true, _seats(0, 1));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 2, 3));
        staking.resolveDispute(idSlash, true, panelSigners, panelAgentIds, sigs);
        _resolve(idSlash, true);

        assertEq(staking.claimable(treasury, address(usdc)), 200e6, "old treasury");
        assertEq(staking.claimable(feeRecipient, address(usdc)), 100e6, "old fee recipient");
        assertEq(staking.claimable(treasury2, address(usdc)), 0);
        assertEq(staking.claimable(feeRecipient2, address(usdc)), 0);
        assertEq(staking.claimable(challenger, address(usdc)), 800e6);

        // New terms: 1-day window. Old terms: still 7 days.
        vm.warp(uint256(pn.challengeDeadline));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, oldDeadline));
        vm.prank(auditor2);
        staking.release(idHold);
        uint256 grossNew = staking.pendingBounty(idNew);
        vm.prank(auditor3);
        staking.release(idNew);
        uint256 feeNew = grossNew * 1_500 / 10_000;
        assertEq(staking.claimable(auditor3, address(usdc)), 2_000e6 + grossNew - feeNew);
        assertEq(staking.claimable(treasury2, address(usdc)), feeNew, "new fee to new treasury");

        vm.warp(uint256(oldDeadline));
        uint256 grossOld = staking.pendingBounty(idHold);
        vm.prank(auditor2);
        staking.release(idHold);
        uint256 feeOld = grossOld * 500 / 10_000;
        assertEq(staking.claimable(auditor2, address(usdc)), 1_000e6 + grossOld - feeOld);
        assertEq(staking.claimable(treasury, address(usdc)), 200e6 + feeOld, "old fee rate to old treasury");
        assertEq(staking.claimable(treasury2, address(usdc)), feeNew);
        assertLe(grossNew + grossOld, 600e6);
        assertGe(grossNew + grossOld, 600e6 - 2);

        // A position opened on the new panel is judged by the new panel only.
        uint256 idNew2 = _stakeAs(auditor3, headCommit, usdc, 2_000e6);
        _dispute(idNew2);
        sigs = _sigs(idNew2, true, _seats(0, 1, 4));
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(idNew2, true, panelSigners, panelAgentIds, sigs);
        sigs = _sigs2(idNew2, true);
        staking.resolveDispute(idNew2, true, panel2Signers, panel2AgentIds, sigs);
        assertEq(staking.claimable(feeRecipient2, address(usdc)), 200e6);
        assertEq(staking.claimable(treasury2, address(usdc)), feeNew + 400e6);
        assertEq(staking.claimable(feeRecipient, address(usdc)), 100e6);
        _assertSolvent(usdc);
    }

    /// @dev The resolver contract itself changes under an open position: other panel, other fee
    ///      recipient, other identity registry. The position is settled on what it snapshotted.
    function test_Snapshot_resolverMutatingInPlaceDoesNotMoveOpenPositions() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        bytes32 h = _positionHash(id);
        _dispute(id);
        h = _positionHash(id); // state and round moved with the challenge; terms did not

        MockDisputeResolver r2 = _deployResolver2();
        r2; // only used to mint the second panel's agents
        resolver.setPanel(panel2Signers, panel2AgentIds);
        resolver.setFeeRecipient(feeRecipient2);
        MockERC8004Identity identity2 = new MockERC8004Identity();
        resolver.setIdentityRegistry(address(identity2));
        assertEq(_positionHash(id), h);

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs2(id, false);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(id, false, panel2Signers, panel2AgentIds, sigs);

        _resolve(id, true);
        assertEq(staking.claimable(feeRecipient, address(usdc)), 100e6);
        assertEq(staking.claimable(feeRecipient2, address(usdc)), 0);

        // New stakes read the resolver as it is now; an unusable one stops them explicitly.
        resolver.setFeeRecipient(address(0));
        _fund(usdc, auditor2, 1_000e6);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(auditor2);
        staking.stake(headCommit, address(usdc), 1_000e6);
        resolver.setFeeRecipient(feeRecipient2);
        resolver.setIdentityRegistry(address(identity));
        vm.prank(auditor2);
        uint256 id2 = staking.stake(headCommit, address(usdc), 1_000e6);
        assertEq(staking.getPosition(id2).feeRecipient, feeRecipient2);
        assertEq(
            staking.getPosition(id2).panelHash, ModelHubSpec.panelHash(address(identity), panel2Signers, panel2AgentIds)
        );
    }

    // ------------------------------- exits: renunciation, oracle silence

    /// @dev The owner renounces with positions in every live state and the oracle never answers.
    ///      Every party still gets out with exactly what it put in, by permissionless calls.
    function test_Exit_afterRenunciationAndOracleSilenceEveryoneGetsOut() public {
        uint256 idActive = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        uint256 idCommitted = _stakeAs(auditor2, headCommit, usdc, 500e6);
        uint256 idDisputed = _stakeAs(auditor3, headCommit, usdc, 2_000e6);
        _bounty(headCommit, usdc, 350e6); // 100 / 50 / 200
        address lazy = makeAddr("lazyChallenger");
        _commitAs(lazy, idCommitted);
        _dispute(idDisputed);
        uint256 disputedAt = _now();

        vm.prank(owner);
        staking.renounceOwnership();
        assertEq(staking.owner(), address(0));
        // Nobody can change a parameter any more.
        vm.expectRevert(_unauthorized(owner));
        vm.prank(owner);
        staking.tuneEconomicParams(10e6, 1 days, 0);

        // The oracle is silent. Nothing can be forced before the deadlines.
        ISecurityStaking.VerdictSignature[] memory none = new ISecurityStaking.VerdictSignature[](0);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 0, THRESHOLD));
        staking.resolveDispute(idDisputed, true, panelSigners, panelAgentIds, none);
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.OracleDeadlineNotPassed.selector, uint64(disputedAt + 14 days))
        );
        staking.exitOracleTimeout(idDisputed);

        // 1. The unrevealed challenge expires; anybody may call it. Its bond goes to the treasury.
        skip(1 days);
        vm.prank(stranger);
        staking.expireChallenge(idCommitted);
        assertEq(staking.claimable(treasury, address(usdc)), 50e6);

        // 2. The untouched position is released on time.
        vm.warp(START + 7 days);
        vm.prank(auditor);
        staking.release(idActive);
        assertEq(staking.claimable(auditor, address(usdc)), 1_000e6 + 95e6);

        // 3. The once-challenged position is released after its extended window.
        uint64 extended = staking.getPosition(idCommitted).challengeDeadline;
        assertGt(extended, START + 7 days);
        vm.warp(extended);
        vm.prank(auditor2);
        staking.release(idCommitted);
        assertEq(staking.claimable(auditor2, address(usdc)), 500e6 + 47.5e6);

        // 4. Oracle silence: stake and bond are refunded in full, by anybody's call.
        vm.warp(disputedAt + 14 days + 1);
        ISecurityStaking.VerdictSignature[] memory late = _sigs(idDisputed, true, _seats(0, 1, 4));
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.OracleDeadlinePassed.selector, uint64(disputedAt + 14 days))
        );
        staking.resolveDispute(idDisputed, true, panelSigners, panelAgentIds, late);
        vm.prank(stranger);
        staking.exitOracleTimeout(idDisputed);
        assertEq(uint8(_state(idDisputed)), uint8(ISecurityStaking.PositionState.TIMED_OUT));
        assertEq(staking.claimable(auditor3, address(usdc)), 2_000e6, "stake back, no bounty for an unresolved dispute");
        assertEq(staking.claimable(challenger, address(usdc)), 200e6, "bond back");
        assertEq(staking.unallocatedBounty(headCommit, address(usdc)), 200e6, "its bounty is back in the pool");
        vm.expectRevert(
            abi.encodeWithSelector(
                ISecurityStaking.WrongState.selector, idDisputed, ISecurityStaking.PositionState.TIMED_OUT
            )
        );
        staking.exitOracleTimeout(idDisputed);

        // 5. Everybody withdraws; the treasury snapshot still pays although nobody can set it.
        assertEq(_withdraw(auditor, usdc), 1_095e6);
        assertEq(_withdraw(auditor2, usdc), 547.5e6);
        assertEq(_withdraw(auditor3, usdc), 2_000e6);
        assertEq(_withdraw(challenger, usdc), 200e6);
        assertEq(_withdraw(lazy, usdc), 0);
        assertEq(_withdraw(treasury, usdc), 50e6 + 5e6 + 2.5e6);
        assertEq(usdc.balanceOf(address(staking)), 200e6);
        _assertSolvent(usdc);

        // 6. The ownerless system keeps working on its frozen parameters: a new auditor collects
        //    the parked bounty, and the panel can still slash.
        uint256 idLate = _stakeAs(auditor, headCommit, usdc, 100e6);
        assertEq(staking.pendingBounty(idLate), 200e6);
        uint256 idLate2 = _stakeAs(auditor2, headCommit, dai, 100e18);
        _dispute(idLate2);
        _resolve(idLate2, true);
        assertEq(staking.claimable(challenger, address(dai)), 80e18);
        skip(7 days);
        vm.prank(auditor);
        staking.release(idLate);
        assertEq(_withdraw(auditor, usdc), 100e6 + 190e6);
        assertEq(_withdraw(treasury, usdc), 10e6);
        assertEq(usdc.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(usdc)), 0);
    }

    /// @dev Oracle silence because the identity registry stopped answering for the panel (every
    ///      seat gave its agent away): resolution is impossible, the timeout exit is not.
    function test_Exit_oracleUnableToSignStillTimesOut() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 2));
        for (uint256 i = 0; i < 4; ++i) {
            vm.prank(panelSigners[i]);
            identity.transferFrom(panelSigners[i], stranger, panelAgentIds[i]);
        }
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.SignerNotAgentAuthority.selector, panelSigners[0], panelAgentIds[0])
        );
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        skip(14 days + 1);
        staking.exitOracleTimeout(id);
        assertEq(_withdraw(auditor, usdc), 1_000e6);
        assertEq(_withdraw(challenger, usdc), 100e6);
        assertEq(usdc.balanceOf(address(staking)), 0);
    }

    /// @dev RESIDUAL, documented in docs/audit/integration.md (INT-R2): `renounceOwnership` is
    ///      unconditional, so renouncing before a resolver is set leaves a staking contract that
    ///      can never take a stake. No funds can be in it (nothing could be staked), and the
    ///      registry and adapter are unaffected. Asserted as-is; deployment must configure first.
    function test_Residual_renouncingBeforeConfigurationBricksOnlyNewStakes() public {
        SecurityStaking fresh = new SecurityStaking(owner, treasury, address(registry));
        vm.startPrank(owner);
        fresh.addSupportedStablecoin(address(usdc));
        fresh.renounceOwnership();
        vm.stopPrank();
        usdc.mint(auditor, 100e6);
        vm.startPrank(auditor);
        usdc.approve(address(fresh), 100e6);
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        fresh.stake(headCommit, address(usdc), 100e6);
        // A bounty would wait for a staker that can never come, so it is refused as well.
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        fresh.fundBounty(headCommit, address(usdc), 100e6);
        vm.stopPrank();
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        fresh.currentTermsHash();
        assertEq(usdc.balanceOf(address(fresh)), 0);
    }

    // ------------------------------------------------------------- fuzz

    struct ReleaseCase {
        MockERC20 token;
        uint256 period;
        uint256 feeBps;
        uint256 a1;
        uint256 a2;
        uint256 bounty;
        uint256 id1;
        uint256 id2;
        uint256 g1;
        uint256 g2;
    }

    /// @dev Any allowed parameters, any two stakes and any bounty: the minimum is enforced at its
    ///      edge, the window at its edge, the fee is the snapshotted one, and nothing is created
    ///      or lost beyond accumulator dust that stays accounted.
    function testFuzz_Economics_releaseUnderAnyAllowedParams(
        uint256 minStake,
        uint256 period,
        uint256 feeBps,
        uint256 a1,
        uint256 a2,
        uint256 bountyAmount,
        bool useDai
    ) public {
        ReleaseCase memory c;
        c.period = bound(period, 1 days, 14 days);
        c.feeBps = bound(feeBps, 0, 1_500);
        _tune(bound(minStake, 10e6, 1_000_000e6), c.period, c.feeBps);
        c.token = useDai ? dai : usdc;
        uint256 minimum = staking.minStakeFor(address(c.token));
        c.a1 = bound(a1, minimum, minimum * 1_000);
        c.a2 = bound(a2, minimum, minimum * 1_000);
        c.bounty = bound(bountyAmount, 1, minimum * 10_000);

        _fund(c.token, auditor, minimum);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, minimum - 1, minimum));
        vm.prank(auditor);
        staking.stake(headCommit, address(c.token), minimum - 1);

        c.id1 = _stakeAs(auditor2, headCommit, c.token, c.a1);
        c.id2 = _stakeAs(auditor3, headCommit, c.token, c.a2);
        _bounty(headCommit, c.token, c.bounty);
        // The owner moves everything again; these two positions must not notice.
        vm.startPrank(owner);
        staking.tuneEconomicParams(1_000_000e6, c.period == 14 days ? 1 days : 14 days, c.feeBps == 0 ? 1_500 : 0);
        staking.setTreasury(treasury2);
        vm.stopPrank();
        _releaseBothAndCheck(c);
    }

    function _releaseBothAndCheck(ReleaseCase memory c) private {
        uint256 deadline = START + c.period;
        vm.warp(deadline - 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, uint64(deadline)));
        vm.prank(auditor2);
        staking.release(c.id1);
        vm.warp(deadline);

        c.g1 = staking.pendingBounty(c.id1);
        c.g2 = staking.pendingBounty(c.id2);
        assertLe(c.g1, c.bounty * c.a1 / (c.a1 + c.a2), "never more than the exact share");
        assertLe(c.g2, c.bounty * c.a2 / (c.a1 + c.a2), "never more than the exact share");
        assertLe(c.bounty - c.g1 - c.g2, (c.a1 + c.a2) / 1e18 + 2, "only dust is left behind");
        vm.prank(auditor2);
        staking.release(c.id1);
        vm.prank(auditor3);
        staking.release(c.id2);

        uint256 f1 = c.g1 * c.feeBps / 10_000;
        uint256 f2 = c.g2 * c.feeBps / 10_000;
        assertEq(_withdraw(auditor2, c.token), c.a1 + c.g1 - f1);
        assertEq(_withdraw(auditor3, c.token), c.a2 + c.g2 - f2);
        assertEq(_withdraw(treasury, c.token), f1 + f2);
        assertEq(staking.claimable(treasury2, address(c.token)), 0);
        assertEq(c.token.balanceOf(address(staking)), c.bounty - c.g1 - c.g2);
        _assertSolvent(c.token);
    }

    /// @dev For any allowed period and any moment: before the deadline a challenge is accepted
    ///      and a release refused; from the deadline on, the opposite.
    function testFuzz_Time_challengeWindowIsExact(uint256 period, uint256 elapsed) public {
        period = bound(period, 1 days, 14 days);
        elapsed = bound(elapsed, 0, 15 days);
        _tune(100e6, period, 500);
        uint256 id = _stakeAs(auditor, headCommit, usdc, 100e6);
        uint64 deadline = uint64(START + period);
        assertEq(staking.getPosition(id).challengeDeadline, deadline);
        _fund(usdc, challenger, 10e6);
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);

        vm.warp(START + elapsed);
        if (elapsed < period) {
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadline));
            vm.prank(auditor);
            staking.release(id);
            vm.prank(challenger);
            staking.commitChallenge(id, commitment);
            assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        } else {
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowClosed.selector, deadline));
            vm.prank(challenger);
            staking.commitChallenge(id, commitment);
            vm.prank(auditor);
            staking.release(id);
            assertEq(staking.claimable(auditor, address(usdc)), 100e6);
        }
    }

    /// @dev Reveal window and oracle deadline for any timing; every branch ends solvent.
    function testFuzz_Time_revealAndOracleWindowsAreExact(uint256 revealAfter, uint256 oracleAfter, uint256 amount)
        public
    {
        revealAfter = bound(revealAfter, 0, 2 days);
        oracleAfter = bound(oracleAfter, 0, 28 days);
        amount = bound(amount, 100e6, 1_000_000e6);
        uint256 id = _stakeAs(auditor, headCommit, usdc, amount);
        uint256 bond = amount / 10;
        _commitAs(challenger, id);

        vm.warp(START + revealAfter);
        if (revealAfter == 0) {
            vm.expectRevert(ISecurityStaking.RevealTooEarly.selector);
            vm.prank(challenger);
            staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
            return;
        }
        if (revealAfter > 1 days) {
            vm.expectRevert(
                abi.encodeWithSelector(ISecurityStaking.RevealWindowClosed.selector, uint64(START + 1 days))
            );
            vm.prank(challenger);
            staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
            staking.expireChallenge(id);
            assertEq(staking.claimable(treasury, address(usdc)), bond);
            assertEq(staking.getPosition(id).challengeDeadline, START + 7 days + revealAfter);
            _assertSolvent(usdc);
            return;
        }
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.RevealWindowOpen.selector, uint64(START + 1 days)));
        staking.expireChallenge(id);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);

        uint64 oracleDeadline = uint64(START + revealAfter + 14 days);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(1, 2, 3));
        vm.warp(START + revealAfter + oracleAfter);
        if (oracleAfter <= 14 days) {
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlineNotPassed.selector, oracleDeadline));
            staking.exitOracleTimeout(id);
            staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
            assertEq(_withdraw(challenger, usdc), amount * 7_000 / 10_000 + bond);
            assertEq(_withdraw(auditor, usdc), 0);
        } else {
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlinePassed.selector, oracleDeadline));
            staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
            staking.exitOracleTimeout(id);
            assertEq(_withdraw(auditor, usdc), amount);
            assertEq(_withdraw(challenger, usdc), bond);
            assertEq(usdc.balanceOf(address(staking)), 0);
        }
        _assertSolvent(usdc);
    }

    /// @dev A rejected challenge at any point of the window: the bond is split 90/10, the window
    ///      resumes moved by exactly the time the challenge was live (or with one day left, where
    ///      less than a day was left when it was committed), and the auditor is released at the
    ///      new deadline and not a second earlier.
    function testFuzz_Time_rejectedChallengeMovesDeadlineExactly(
        uint256 commitAt,
        uint256 revealAfter,
        uint256 resolveAfter,
        uint256 amount
    ) public {
        commitAt = bound(commitAt, 0, 7 days - 1);
        revealAfter = bound(revealAfter, 1, 1 days);
        resolveAfter = bound(resolveAfter, 0, 14 days);
        amount = bound(amount, 100e18, 1_000_000e18);
        uint256 id = _stakeAs(auditor, headCommit, dai, amount);
        uint256 bond = amount / 10;

        vm.warp(START + commitAt);
        _commitAs(challenger, id);
        skip(revealAfter);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        skip(resolveAfter);
        _resolve(id, false);

        uint256 left = 7 days - commitAt;
        if (left < 1 days) left = 1 days; // ModelHubSpec.MIN_REOPENED_WINDOW
        uint256 newDeadline = _now() + left;
        if (7 days - commitAt >= 1 days) assertEq(newDeadline, START + 7 days + revealAfter + resolveAfter);
        assertEq(staking.getPosition(id).challengeDeadline, newDeadline);
        assertGt(newDeadline, _now(), "what was left of the window is still left");
        (uint256 toTreasury, uint256 toFee) = ModelHubSpec.rejectedBondSplit(bond);
        assertEq(toTreasury + toFee, bond);
        assertEq(toFee, bond / 10);
        assertEq(staking.claimable(treasury, address(dai)), toTreasury);
        assertEq(staking.claimable(feeRecipient, address(dai)), toFee);
        assertEq(staking.claimable(challenger, address(dai)), 0);

        vm.warp(newDeadline - 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, uint64(newDeadline)));
        vm.prank(auditor);
        staking.release(id);
        vm.warp(newDeadline);
        vm.prank(auditor);
        staking.release(id);
        assertEq(_withdraw(auditor, dai), amount);
        assertEq(_withdraw(treasury, dai), toTreasury);
        assertEq(_withdraw(feeRecipient, dai), toFee);
        assertEq(dai.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(dai)), 0);
    }

    /// @dev Whatever the owner tunes after a stake, within or at the bounds, the position's
    ///      snapshot is bit-for-bit what it was, and a slash pays the snapshotted payees.
    function testFuzz_Snapshot_tuningNeverMovesAnOpenPosition(
        uint256 minStake,
        uint256 period,
        uint256 feeBps,
        uint256 threshold,
        uint256 amount
    ) public {
        amount = bound(amount, 100e6, 1_000_000e6);
        uint256 id = _stakeAs(auditor, headCommit, usdc, amount);
        _dispute(id);
        bytes32 before = _positionHash(id);
        bytes32 digest = staking.hashVerdict(id, true);

        vm.startPrank(owner);
        staking.tuneEconomicParams(
            bound(minStake, 10e6, 1_000_000e6), bound(period, 1 days, 14 days), bound(feeBps, 0, 1_500)
        );
        staking.setDisputeResolver(address(resolver), bound(threshold, 3, 5));
        staking.setTreasury(treasury2);
        vm.stopPrank();
        resolver.setFeeRecipient(feeRecipient2);

        assertEq(_positionHash(id), before);
        assertEq(staking.hashVerdict(id, true), digest, "signed verdicts stay valid");
        _resolve(id, true); // 3 signatures: the snapshotted threshold
        (uint256 w, uint256 t, uint256 f) = ModelHubSpec.slashSplit(amount);
        assertEq(staking.claimable(challenger, address(usdc)), w + amount / 10);
        assertEq(staking.claimable(treasury, address(usdc)), t);
        assertEq(staking.claimable(feeRecipient, address(usdc)), f);
        assertEq(staking.claimable(treasury2, address(usdc)), 0);
        assertEq(staking.claimable(feeRecipient2, address(usdc)), 0);
        _assertSolvent(usdc);
    }
}
