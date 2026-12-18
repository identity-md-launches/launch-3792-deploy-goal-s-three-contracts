// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {StakingBase} from "./StakingBase.sol";

/// @dev A treasury-like contract with no function that could call `withdraw` (SS-07).
contract PassiveTreasury {}

/// @notice Regression tests of docs/audit/remediation.md for SecurityStaking: SS-04 (the panel
///         names the whistleblower), SS-07 (`withdrawFor`) and SS-01 (pinned terms in the shared
///         interface). Everything is called through `ISecurityStaking`.
contract SecurityStakingRemediationTest is StakingBase {
    uint256 internal constant S = 1_000e6;
    uint256 internal constant B = 100e6;

    ISecurityStaking internal hub;
    address internal sybil = makeAddr("auditorSybil");

    function setUp() public override {
        super.setUp();
        hub = ISecurityStaking(address(staking));
    }

    function _claimable(address who) internal view returns (uint256) {
        return hub.claimable(who, address(usdc));
    }

    function _awardSigs(uint256 id, address who, uint256 a, uint256 b)
        internal
        view
        returns (ISecurityStaking.VerdictSignature[] memory sigs)
    {
        bytes32 digest = hub.hashAward(id, who);
        sigs = new ISecurityStaking.VerdictSignature[](b == type(uint256).max ? 1 : 2);
        sigs[0] = ISecurityStaking.VerdictSignature(a, _sign(panelKeys[a], digest));
        if (b != type(uint256).max) sigs[1] = ISecurityStaking.VerdictSignature(b, _sign(panelKeys[b], digest));
    }

    function _award(uint256 id, address who) internal {
        hub.resolveDisputeWithAward(id, who, panelSigners, panelAgentIds, _awardSigs(id, who, 0, 1));
    }

    /// @dev The auditor's second address takes the single challenge slot and reveals.
    function _selfChallenged() internal returns (uint256 id) {
        id = _stake(S);
        _commitAs(sybil, id);
        _revealAs(sybil, id);
    }

    function _wrongState(uint256 id, ISecurityStaking.PositionState state) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ISecurityStaking.WrongState.selector, id, state);
    }

    // ------------------------------------------------------------------ SS-04

    /// @dev The SS-04 exploit with the fix applied: the front-run whistleblower timestamps its
    ///      claim, the panel names it, and the self-challenge recovers the bond and nothing else.
    function test_SS04_PanelNamesWhistleblower_SelfChallengeRecoversNothing() public {
        uint256 id = _stake(S);
        _commitAs(sybil, id); // ordered in front of the whistleblower's commitChallenge

        bytes32 claim = keccak256("whistleblower evidence commitment");
        vm.expectEmit(true, true, true, true, address(staking));
        emit ISecurityStaking.PriorityClaimed(id, 1, challenger, claim);
        vm.prank(challenger);
        hub.claimPriority(id, claim);

        _revealAs(sybil, id);
        vm.expectEmit(true, true, true, true, address(staking));
        emit ISecurityStaking.DisputeResolved(id, true, 2);
        vm.expectEmit(true, true, true, true, address(staking));
        emit ISecurityStaking.Slashed(id, sybil, 700e6, 200e6, 100e6, B, 0);
        vm.expectEmit(true, true, true, true, address(staking));
        emit ISecurityStaking.WhistleblowerAwarded(id, challenger, sybil, 700e6);
        _award(id, challenger);

        assertEq(_claimable(challenger), 700e6, "the whistleblower is paid");
        assertEq(_claimable(sybil), B, "the self-challenge only gets its bond back");
        assertEq(_claimable(auditor), 0);
        assertEq(_claimable(treasury), 200e6);
        assertEq(_claimable(feeRecipient), 100e6);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(hub.totalStaked(COMMIT, address(usdc)), 0);
        // auditor + sybil together: paid in S + B, got back B. The loss is the whole stake.
        _assertSolvent(usdc);

        vm.prank(challenger);
        assertEq(hub.withdraw(address(usdc)), 700e6);
        assertEq(usdc.balanceOf(challenger), 700e6);
        _assertSolvent(usdc);
    }

    /// @dev Naming the challenger itself pays exactly what `resolveDispute(true)` pays and emits
    ///      no `WhistleblowerAwarded`.
    function test_SS04_AwardToTheChallengerEqualsAPlainUpheldVerdict() public {
        uint256 id = _stake(S);
        _dispute(id);
        vm.recordLogs();
        _award(id, challenger);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != ISecurityStaking.WhistleblowerAwarded.selector, "no award event");
        }
        assertEq(_claimable(challenger), 700e6 + B);
        assertEq(_claimable(treasury), 200e6);
        assertEq(_claimable(feeRecipient), 100e6);
        _assertSolvent(usdc);
    }

    function test_SS04_Award_ReturnsAccruedBountyToThePool() public {
        uint256 id = _stake(S);
        _bounty(COMMIT, usdc, 500e6);
        _commitAs(sybil, id);
        _revealAs(sybil, id);
        _award(id, challenger);
        assertEq(_claimable(auditor), 0, "a slashed auditor keeps no bounty");
        assertEq(hub.unallocatedBounty(COMMIT, address(usdc)), 500e6);
        _assertSolvent(usdc);
    }

    function test_SS04_Award_RevertsOutsideAnOpenDispute() public {
        uint256 id = _stake(S);
        ISecurityStaking.VerdictSignature[] memory none = new ISecurityStaking.VerdictSignature[](0);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, none);
        vm.expectRevert(_wrongState(99, ISecurityStaking.PositionState.NONE));
        hub.resolveDisputeWithAward(99, challenger, panelSigners, panelAgentIds, none);

        _commitAs(sybil, id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, none);

        _revealAs(sybil, id);
        ISecurityStaking.VerdictSignature[] memory sigs = _awardSigs(id, challenger, 0, 1);
        uint64 deadline = hub.getChallenge(id).oracleDeadline;
        vm.warp(deadline + 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlinePassed.selector, deadline));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, sigs);
        // at the deadline itself the award still settles
        vm.warp(deadline);
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, sigs);
        // a settled round takes no second verdict of either kind
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, sigs);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        hub.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_SS04_Award_RefusesConflictedOrEmptyBeneficiary() public {
        uint256 id = _selfChallenged();
        ISecurityStaking.VerdictSignature[] memory sigs = _awardSigs(id, challenger, 0, 1);

        vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        hub.resolveDisputeWithAward(id, address(0), panelSigners, panelAgentIds, sigs);

        ISecurityStaking.VerdictSignature[] memory s1 = _awardSigs(id, auditor, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, auditor));
        hub.resolveDisputeWithAward(id, auditor, panelSigners, panelAgentIds, s1);

        // no seat of the snapshotted panel may be paid, whether or not it signed
        for (uint256 i = 0; i < panelSigners.length; ++i) {
            address seat = panelSigners[i];
            ISecurityStaking.VerdictSignature[] memory s2 = _awardSigs(id, seat, 0, 1);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, seat));
            hub.resolveDisputeWithAward(id, seat, panelSigners, panelAgentIds, s2);
        }
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));
    }

    function test_SS04_Award_KeepsEverySeatRuleOfResolveDispute() public {
        uint256 id = _selfChallenged();

        // panel arrays that do not hash to the snapshot
        uint256[] memory otherIds = new uint256[](3);
        (otherIds[0], otherIds[1], otherIds[2]) = (panelAgentIds[0], panelAgentIds[1], 777);
        ISecurityStaking.VerdictSignature[] memory s3 = _awardSigs(id, challenger, 0, 1);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        hub.resolveDisputeWithAward(id, challenger, panelSigners, otherIds, s3);

        // one signature is below the 2-of-3 threshold
        ISecurityStaking.VerdictSignature[] memory s4 = _awardSigs(id, challenger, 0, type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 1, 2));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, s4);

        // a duplicated seat
        ISecurityStaking.VerdictSignature[] memory dup = _awardSigs(id, challenger, 1, 1);
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, dup);

        // a seat index outside the panel
        ISecurityStaking.VerdictSignature[] memory far = _awardSigs(id, challenger, 0, 1);
        far[1].panelIndex = 3;
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelIndexOutOfBounds.selector, 3));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, far);
    }

    /// @dev The two typed structs are disjoint: an upheld `DisputeVerdict` cannot be replayed as
    ///      an award, an award for one account cannot pay another, and an award is no verdict.
    function test_SS04_Award_SignaturesBindTheNamedAccountAndTheType() public {
        uint256 id = _selfChallenged();

        ISecurityStaking.VerdictSignature[] memory s5 = _sigs(id, true, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, s5);

        ISecurityStaking.VerdictSignature[] memory s6 = _awardSigs(id, challenger, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        hub.resolveDisputeWithAward(id, stranger, panelSigners, panelAgentIds, s6);

        ISecurityStaking.VerdictSignature[] memory s7 = _awardSigs(id, challenger, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        hub.resolveDispute(id, true, panelSigners, panelAgentIds, s7);

        assertTrue(hub.hashAward(id, challenger) != hub.hashAward(id, stranger));
        assertTrue(hub.hashAward(id, challenger) != hub.hashVerdict(id, true));
    }

    /// @dev An award signed for round 1 is worthless in round 2 of the same position.
    function test_SS04_Award_CannotBeReplayedOnALaterRound() public {
        uint256 id = _selfChallenged();
        ISecurityStaking.VerdictSignature[] memory old = _awardSigs(id, challenger, 0, 1);
        _resolve(id, false); // the panel rejects round 1; the position reopens
        _commitAs(sybil, id);
        _revealAs(sybil, id);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        hub.resolveDisputeWithAward(id, challenger, panelSigners, panelAgentIds, old);
    }

    function test_SS04_HashAward_IsTheDocumentedEip712Digest() public {
        uint256 id = _selfChallenged();
        ISecurityStaking.Position memory p = hub.getPosition(id);
        ISecurityStaking.Challenge memory c = hub.getChallenge(id);
        bytes32 typeHash = keccak256(
            "DisputeAward(uint256 positionId,bytes32 commitHash,address auditor,address challenger,bytes32 evidenceHash,uint32 challengeRound,address whistleblower,bytes32 panelHash)"
        );
        bytes32 structHash = keccak256(
            abi.encode(
                typeHash,
                id,
                p.commitHash,
                p.auditor,
                c.challenger,
                c.evidenceHash,
                p.challengeRound,
                challenger,
                p.panelHash
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", hub.DOMAIN_SEPARATOR(), structHash));
        assertEq(hub.hashAward(id, challenger), digest);
    }

    function testFuzz_SS04_AwardConservesExactly(uint256 amount, address whistleblower, uint256 bounty) public {
        amount = bound(amount, 100e6, 1e15);
        bounty = bound(bounty, 0, 1e15);
        vm.assume(whistleblower != address(0) && whistleblower != auditor);
        for (uint256 i = 0; i < panelSigners.length; ++i) {
            vm.assume(whistleblower != panelSigners[i]);
        }
        vm.assume(whistleblower != treasury && whistleblower != feeRecipient && whistleblower != sybil);

        uint256 id = _stake(amount);
        if (bounty != 0) _bounty(COMMIT, usdc, bounty);
        uint256 bond = hub.getPosition(id).bond;
        _commitAs(sybil, id);
        _revealAs(sybil, id);
        _award(id, whistleblower);

        uint256 toWhistleblower = amount * 7000 / 10_000;
        assertEq(_claimable(whistleblower), toWhistleblower);
        assertEq(_claimable(sybil), bond);
        assertEq(_claimable(treasury), amount * 2000 / 10_000);
        assertEq(
            _claimable(whistleblower) + _claimable(treasury) + _claimable(feeRecipient), amount, "the stake, exactly"
        );
        assertEq(hub.totalAccounted(address(usdc)), amount + bond + bounty);
        // the returned bounty is floored by the pool: at most one unit of dust stays accounted
        assertLe(hub.unallocatedBounty(COMMIT, address(usdc)), bounty);
        assertGe(hub.unallocatedBounty(COMMIT, address(usdc)) + 1, bounty);
        _assertSolvent(usdc);
    }

    // ---------------------------------------------------------- claimPriority

    function test_SS04_ClaimPriority_OnlyAgainstALiveChallengeAndNeverByAParty() public {
        uint256 id = _stake(S);
        bytes32 claim = keccak256("claim");

        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        vm.prank(challenger);
        hub.claimPriority(id, claim);
        vm.expectRevert(_wrongState(42, ISecurityStaking.PositionState.NONE));
        vm.prank(challenger);
        hub.claimPriority(42, claim);

        _commitAs(sybil, id);
        vm.expectRevert(ISecurityStaking.AuditorCannotChallenge.selector);
        vm.prank(auditor);
        hub.claimPriority(id, claim);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, sybil));
        vm.prank(sybil);
        hub.claimPriority(id, claim);
        vm.expectRevert(ISecurityStaking.EmptyCommitment.selector);
        vm.prank(challenger);
        hub.claimPriority(id, bytes32(0));
    }

    /// @dev A claim is an event and nothing else: no state, no funds, no effect on the challenge.
    function test_SS04_ClaimPriority_ChangesNothingAndWorksInBothLiveStates() public {
        uint256 id = _stake(S);
        _commitAs(sybil, id);
        bytes32 positionBefore = keccak256(abi.encode(hub.getPosition(id)));
        bytes32 challengeBefore = keccak256(abi.encode(hub.getChallenge(id)));
        uint256 accounted = hub.totalAccounted(address(usdc));

        vm.prank(challenger);
        hub.claimPriority(id, keccak256("a"));
        vm.prank(stranger);
        hub.claimPriority(id, keccak256("b"));
        assertEq(keccak256(abi.encode(hub.getPosition(id))), positionBefore);
        assertEq(keccak256(abi.encode(hub.getChallenge(id))), challengeBefore);
        assertEq(hub.totalAccounted(address(usdc)), accounted);
        assertEq(usdc.balanceOf(challenger), 0, "no bond, no fee");

        _revealAs(sybil, id);
        vm.expectEmit(true, true, true, true, address(staking));
        emit ISecurityStaking.PriorityClaimed(id, 1, challenger, keccak256("c"));
        vm.prank(challenger);
        hub.claimPriority(id, keccak256("c"));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));

        // the live challenge is unaffected: it can still be rejected and the window resumes
        _resolve(id, false);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    // ------------------------------------------------------------------ SS-07

    /// @dev A treasury contract that cannot call `withdraw` collects through `withdrawFor`; the
    ///      caller receives nothing.
    function test_SS07_WithdrawFor_PaysTheCreditedAccountNotTheCaller() public {
        address passive = address(new PassiveTreasury());
        vm.prank(owner);
        staking.setTreasury(passive);
        uint256 id = _stake(S);
        _dispute(id);
        _resolve(id, true);
        assertEq(_claimable(passive), 200e6);

        vm.expectEmit(true, true, true, true, address(staking));
        emit ISecurityStaking.Withdrawn(passive, address(usdc), 200e6);
        vm.prank(stranger);
        assertEq(hub.withdrawFor(passive, address(usdc)), 200e6);
        assertEq(usdc.balanceOf(passive), 200e6);
        assertEq(usdc.balanceOf(stranger), 0);
        assertEq(_claimable(passive), 0);
        _assertSolvent(usdc);

        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        hub.withdrawFor(passive, address(usdc));
        // other credits are untouched and still collectable by their owners
        vm.prank(challenger);
        assertEq(hub.withdraw(address(usdc)), 700e6 + B);
        _assertSolvent(usdc);
    }

    function test_SS07_WithdrawFor_RevertsWhenNothingIsCredited() public {
        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        hub.withdrawFor(stranger, address(usdc));
        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        hub.withdrawFor(address(0), address(usdc));
    }

    function testFuzz_SS07_WithdrawForNeverMovesAnotherAccountsCredit(uint256 amount, address caller) public {
        amount = bound(amount, 100e6, 1e15);
        vm.assume(caller != auditor && caller != address(staking));
        uint256 id = _stake(amount);
        skip(7 days);
        vm.prank(auditor);
        hub.release(id);
        uint256 callerBefore = usdc.balanceOf(caller);
        vm.prank(caller);
        assertEq(hub.withdrawFor(auditor, address(usdc)), amount);
        assertEq(usdc.balanceOf(auditor), amount);
        assertEq(usdc.balanceOf(caller), callerBefore);
        assertEq(hub.totalAccounted(address(usdc)), 0);
    }

    // ------------------------------------------------------------------ SS-01

    /// @dev The pinned stake is part of the shared interface and guards against the panel swap.
    function test_SS01_PinnedStakeThroughTheSharedInterface() public {
        bytes32 reviewed = hub.currentTermsHash();
        _fund(usdc, auditor, 2 * S);
        vm.prank(auditor);
        uint256 id = hub.stakeWithTerms(COMMIT, address(usdc), S, reviewed);
        assertEq(hub.getPosition(id).auditor, auditor);

        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 3);
        bytes32 actual = hub.currentTermsHash();
        assertTrue(actual != reviewed);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TermsChanged.selector, reviewed, actual));
        vm.prank(auditor);
        hub.stakeWithTerms(COMMIT, address(usdc), S, reviewed);
    }

    function test_SharedAbi_RemediationSelectorsAndTopics() public pure {
        assertEq(
            ISecurityStaking.stakeWithTerms.selector,
            bytes4(keccak256("stakeWithTerms(bytes32,address,uint256,bytes32)"))
        );
        assertEq(ISecurityStaking.currentTermsHash.selector, bytes4(keccak256("currentTermsHash()")));
        assertEq(
            ISecurityStaking.resolveDisputeWithAward.selector,
            bytes4(keccak256("resolveDisputeWithAward(uint256,address,address[],uint256[],(uint256,bytes)[])"))
        );
        assertEq(ISecurityStaking.claimPriority.selector, bytes4(keccak256("claimPriority(uint256,bytes32)")));
        assertEq(ISecurityStaking.withdrawFor.selector, bytes4(keccak256("withdrawFor(address,address)")));
        assertEq(ISecurityStaking.hashAward.selector, bytes4(keccak256("hashAward(uint256,address)")));
        assertEq(ISecurityStaking.TermsChanged.selector, bytes4(keccak256("TermsChanged(bytes32,bytes32)")));
        assertEq(
            ISecurityStaking.WhistleblowerAwarded.selector,
            keccak256("WhistleblowerAwarded(uint256,address,address,uint256)")
        );
        assertEq(
            ISecurityStaking.PriorityClaimed.selector, keccak256("PriorityClaimed(uint256,uint32,address,bytes32)")
        );
    }
}
