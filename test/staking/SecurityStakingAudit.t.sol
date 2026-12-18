// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";
import {StakingBase} from "./StakingBase.sol";
import {FalseReturnERC20, NoReturnERC20, SwitchableFeeERC20} from "./mocks/AuditTokens.sol";

/// @notice Exploit reproductions and regression tests of docs/audit/staking.md. A test named
///         `test_SSnn_*` belongs to finding SS-nn; `Residual` tests pin down behaviour the audit
///         reports but could not change inside the shared ABI.
contract SecurityStakingAuditTest is StakingBase {
    uint256 internal constant S = 1_000e6;
    uint256 internal constant B = 100e6;
    uint256 internal constant NONE = type(uint256).max;

    function _conflicted(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, who);
    }

    function _wrongState(uint256 id, ISecurityStaking.PositionState state) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ISecurityStaking.WrongState.selector, id, state);
    }

    function _claimable(address who) internal view returns (uint256) {
        return staking.claimable(who, address(usdc));
    }

    /// @dev A one-seat panel wholly controlled by `key`, as a hostile owner would install.
    function _hostileResolver(string memory label)
        internal
        returns (MockDisputeResolver evil, uint256 key, address[] memory signers, uint256[] memory agentIds)
    {
        address signer;
        (signer, key) = makeAddrAndKey(label);
        vm.prank(signer);
        uint256 agentId = identity.register();
        signers = new address[](1);
        agentIds = new uint256[](1);
        signers[0] = signer;
        agentIds[0] = agentId;
        evil = new MockDisputeResolver(address(identity), owner);
        evil.setPanel(signers, agentIds);
    }

    // ------------------------------------------------- SS-01 owner front-run

    /// @dev The exploit, through the unpinned `stake`: the owner swaps the panel in front of the
    ///      stake and takes all of it (70% as "whistleblower", 20% treasury, 10% dispute fee).
    function test_SS01_Exploit_OwnerSwapsPanelInFrontOfPlainStake() public {
        (MockDisputeResolver evil, uint256 key, address[] memory signers, uint256[] memory agentIds) =
            _hostileResolver("ownerPuppet");
        _fund(usdc, auditor, S);
        // front-run
        vm.prank(owner);
        staking.setDisputeResolver(address(evil), 1);
        vm.prank(auditor);
        uint256 id = staking.stake(COMMIT, address(usdc), S);

        address sybil = makeAddr("ownerSybil");
        _commitAs(sybil, id);
        _revealAs(sybil, id);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](1);
        sigs[0] = ISecurityStaking.VerdictSignature(0, _sign(key, staking.hashVerdict(id, true)));
        staking.resolveDispute(id, true, signers, agentIds, sigs);
        assertEq(_claimable(auditor), 0, "the honest auditor lost everything");
        assertEq(_claimable(sybil) + _claimable(treasury) + _claimable(owner), S + B);
    }

    function test_SS01_StakeWithTerms_RefusesSwappedPanel() public {
        bytes32 reviewed = staking.currentTermsHash();
        (MockDisputeResolver evil,,,) = _hostileResolver("ownerPuppet");
        _fund(usdc, auditor, S);
        vm.prank(owner);
        staking.setDisputeResolver(address(evil), 1);
        bytes32 actual = staking.currentTermsHash();
        assertTrue(actual != reviewed);

        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TermsChanged.selector, reviewed, actual));
        vm.prank(auditor);
        staking.stakeWithTerms(COMMIT, address(usdc), S, reviewed);
        assertEq(usdc.balanceOf(auditor), S, "nothing was pulled");
        assertEq(staking.positionCount(), 0);
    }

    function test_SS01_StakeWithTerms_OpensTheSamePositionAsStake() public {
        bytes32 reviewed = staking.currentTermsHash();
        _fund(usdc, auditor, 2 * S);
        vm.startPrank(auditor);
        uint256 pinned = staking.stakeWithTerms(COMMIT, address(usdc), S, reviewed);
        uint256 plain = staking.stake(COMMIT, address(usdc), S);
        vm.stopPrank();
        ISecurityStaking.Position memory a = staking.getPosition(pinned);
        ISecurityStaking.Position memory b = staking.getPosition(plain);
        assertEq(pinned, 1);
        assertEq(plain, 2);
        assertEq(abi.encode(a), abi.encode(b), "identical snapshots");
        assertEq(uint8(a.state), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.totalStaked(COMMIT, address(usdc)), 2 * S);
        _assertSolvent(usdc);
    }

    /// @dev Each term on its own changes the hash, and with it refuses a pinned stake.
    function test_SS01_EveryTermIsPinned() public {
        bytes32 h0 = staking.currentTermsHash();
        _fund(usdc, auditor, S);

        vm.prank(owner);
        staking.setTreasury(makeAddr("treasury2"));
        bytes32 h1 = staking.currentTermsHash();
        assertTrue(h1 != h0, "treasury");

        vm.prank(owner);
        staking.tuneEconomicParams(100e6, 14 days, 500);
        bytes32 h2 = staking.currentTermsHash();
        assertTrue(h2 != h1, "challenge period");

        vm.prank(owner);
        staking.tuneEconomicParams(100e6, 14 days, 1500);
        bytes32 h3 = staking.currentTermsHash();
        assertTrue(h3 != h2, "bounty fee");

        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 3);
        bytes32 h4 = staking.currentTermsHash();
        assertTrue(h4 != h3, "threshold");

        // changes made inside the resolver, without any owner transaction
        resolver.setFeeRecipient(makeAddr("feeRecipient2"));
        bytes32 h5 = staking.currentTermsHash();
        assertTrue(h5 != h4, "fee recipient");

        (panelSigners[0], panelSigners[1]) = (panelSigners[1], panelSigners[0]);
        (panelAgentIds[0], panelAgentIds[1]) = (panelAgentIds[1], panelAgentIds[0]);
        resolver.setPanel(panelSigners, panelAgentIds);
        bytes32 h6 = staking.currentTermsHash();
        assertTrue(h6 != h5, "panel");

        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TermsChanged.selector, h5, h6));
        vm.prank(auditor);
        staking.stakeWithTerms(COMMIT, address(usdc), S, h5);
        vm.prank(auditor);
        assertEq(staking.stakeWithTerms(COMMIT, address(usdc), S, h6), 1);

        // the minimum stake is not a term of a position and is not pinned
        vm.prank(owner);
        staking.tuneEconomicParams(10e6, 14 days, 1500);
        assertEq(staking.currentTermsHash(), h6);
    }

    function test_SS01_CurrentTermsHash_RevertsWhileResolverUnusable() public {
        SecurityStaking fresh = new SecurityStaking(owner, treasury, address(registry));
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        fresh.currentTermsHash();

        resolver.setFeeRecipient(address(0));
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        staking.currentTermsHash();
        _fund(usdc, auditor, S);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(auditor);
        staking.stakeWithTerms(COMMIT, address(usdc), S, bytes32(0));
    }

    // ------------------------------------------- SS-02 quorum reachability

    function _expectStakeRefused(address who) internal {
        _fund(usdc, who, S);
        vm.expectRevert(_conflicted(who));
        vm.prank(who);
        staking.stake(COMMIT, address(usdc), S);
    }

    function _expectCommitRefused(address who, uint256 id) internal {
        _fund(usdc, who, B);
        bytes32 commitment = staking.computeCommitment(id, who, EVIDENCE, SALT);
        vm.expectRevert(_conflicted(who));
        vm.prank(who);
        staking.commitChallenge(id, commitment);
        assertEq(usdc.balanceOf(who), B, "no bond pulled");
    }

    /// @dev Before the fix a panel member staking under a unanimous panel could never be slashed:
    ///      its own seat is conflicted, so 3 of 3 is unreachable and every dispute times out with
    ///      a full refund.
    function test_SS02_PanelMemberCannotStakeWhenItsSeatIsNeeded() public {
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 3);
        _expectStakeRefused(panelSigners[0]);
        assertEq(staking.positionCount(), 0);
        // anybody else stakes under the same terms
        assertEq(_stake(S), 1);
    }

    /// @dev Before the fix a panel member could challenge any position at no cost: the dispute
    ///      cannot gather 3 of 3, times out, the bond comes back and the auditor is forced out
    ///      without its bounty.
    function test_SS02_PanelMemberCannotChallengeWhenItsSeatIsNeeded() public {
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 3);
        uint256 id = _stake(S);
        _expectCommitRefused(panelSigners[1], id);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
        // an outsider's challenge goes through and all three seats can answer it
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](3);
        for (uint256 i = 0; i < 3; ++i) {
            sigs[i] = ISecurityStaking.VerdictSignature(i, _sign(panelKeys[i], digest));
        }
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    /// @dev 2 of 3: one party on the panel leaves two seats, a second party would leave one.
    function test_SS02_AuditorAndChallengerSeatsAreCountedTogether() public {
        uint256 id = _stakeAs(panelSigners[0], COMMIT, usdc, S);
        _expectCommitRefused(panelSigners[1], id);
        _dispute(id);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, _sigs(id, true, 1, 2));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));

        // a panel member may challenge an outsider's position: two seats remain
        uint256 id2 = _stake(S);
        _commitAs(panelSigners[2], id2);
        _revealAs(panelSigners[2], id2);
        staking.resolveDispute(id2, false, panelSigners, panelAgentIds, _sigs(id2, false, 0, 1));
        assertEq(uint8(_state(id2)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    /// @dev Membership is judged against the panel the position snapshotted, not the resolver's
    ///      current one, so a panel rotation neither opens nor closes the door.
    function test_SS02_UsesTheSnapshottedPanel() public {
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 3);
        uint256 id = _stake(S);

        address oldSeat = panelSigners[0];
        (address newSeat,) = makeAddrAndKey("rotatedIn");
        vm.prank(newSeat);
        uint256 agentId = identity.register();
        address[] memory signers = new address[](3);
        uint256[] memory agentIds = new uint256[](3);
        (signers[0], signers[1], signers[2]) = (newSeat, panelSigners[1], panelSigners[2]);
        (agentIds[0], agentIds[1], agentIds[2]) = (agentId, panelAgentIds[1], panelAgentIds[2]);
        resolver.setPanel(signers, agentIds);

        _expectCommitRefused(oldSeat, id); // still a judge of position 1
        _expectStakeRefused(newSeat); // a judge of every new position
        uint256 id2 = _stakeAs(oldSeat, COMMIT, usdc, S); // no longer a judge of new positions
        assertEq(uint8(_state(id2)), uint8(ISecurityStaking.PositionState.ACTIVE));
        _commitAs(newSeat, id); // never a judge of position 1
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
    }

    function _newPanel(uint256 m) internal {
        delete panelKeys;
        delete panelSigners;
        delete panelAgentIds;
        for (uint256 i = 0; i < m; ++i) {
            (address signer, uint256 key) = makeAddrAndKey(string.concat("fuzzSeat", vm.toString(i)));
            vm.prank(signer);
            uint256 agentId = identity.register();
            panelKeys.push(key);
            panelSigners.push(signer);
            panelAgentIds.push(agentId);
        }
        resolver.setPanel(panelSigners, panelAgentIds);
    }

    /// @dev For every panel size, threshold and placement of the two parties: a stake or a
    ///      challenge is accepted exactly when N unconflicted seats exist, and whenever a dispute
    ///      opens, those N seats can settle it.
    function testFuzz_SS02_AnOpenDisputeAlwaysHasAReachableQuorum(uint256 m, uint256 n, uint256 a, uint256 c) public {
        m = bound(m, 1, 16);
        n = bound(n, m / 2 + 1, m);
        a = bound(a, 0, m); // == m: an outsider
        c = bound(c, 0, m);
        if (c == a && c < m) c = m;
        _newPanel(m);
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), n);

        address aud = a < m ? panelSigners[a] : auditor;
        address chal = c < m ? panelSigners[c] : challenger;
        if (m - (a < m ? 1 : 0) < n) {
            _expectStakeRefused(aud);
            return;
        }
        uint256 id = _stakeAs(aud, COMMIT, usdc, S);
        if (m - (a < m ? 1 : 0) - (c < m ? 1 : 0) < n) {
            _expectCommitRefused(chal, id);
            return;
        }
        _commitAs(chal, id);
        _revealAs(chal, id);

        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](n);
        uint256 filled;
        for (uint256 i = 0; i < m && filled < n; ++i) {
            if (i == a || i == c) continue;
            sigs[filled++] = ISecurityStaking.VerdictSignature(i, _sign(panelKeys[i], digest));
        }
        assertEq(filled, n, "N unconflicted seats exist");
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
        _assertSolvent(usdc);
    }

    // ----------------------------------------- SS-03 one controller, two seats

    /// @dev Seat 0 signs as the owner of agent 1; seat 1 signs as the agent wallet of agent 2,
    ///      which seat 0's signer also owns. Before the fix these two signatures met 2 of 3.
    function test_SS03_AgentsOfOneOwnerCountOnce() public {
        uint256 id = _stake(S);
        _dispute(id);
        vm.prank(panelSigners[1]);
        identity.transferFrom(panelSigners[1], panelSigners[0], panelAgentIds[1]);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory proof =
            _sign(panelKeys[1], identity.walletProofDigest(panelAgentIds[1], panelSigners[1], deadline));
        vm.prank(panelSigners[0]);
        identity.setAgentWallet(panelAgentIds[1], panelSigners[1], deadline, proof);
        assertEq(identity.ownerOf(panelAgentIds[0]), identity.ownerOf(panelAgentIds[1]));

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);
        vm.expectRevert(_conflicted(panelSigners[1]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        // either of them together with the independent seat is a quorum
        uint256 snap = vm.snapshotState();
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, _sigs(id, true, 1, 2));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
        vm.revertToState(snap);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, _sigs(id, false, 0, 2));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    /// @dev Two agents with different owners but one agent wallet are one controller too.
    function test_SS03_SharedAgentWalletCountsOnce() public {
        (address shared, uint256 sharedKey) = makeAddrAndKey("sharedWallet");
        uint256 deadline = block.timestamp + 1 hours;
        for (uint256 i = 1; i < 3; ++i) {
            bytes memory proof = _sign(sharedKey, identity.walletProofDigest(panelAgentIds[i], shared, deadline));
            vm.prank(panelSigners[i]);
            identity.setAgentWallet(panelAgentIds[i], shared, deadline, proof);
        }
        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 1, 2);
        vm.expectRevert(_conflicted(panelSigners[2]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, _sigs(id, true, 0, 2));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    /// @dev A cleared agent wallet is the zero address on every seat; that is not a shared controller.
    function test_SS03_ClearedWalletsAreNotASharedController() public {
        for (uint256 i = 0; i < 3; ++i) {
            vm.prank(panelSigners[i]);
            identity.unsetAgentWallet(panelAgentIds[i]);
        }
        uint256 id = _stake(S);
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](3);
        for (uint256 i = 0; i < 3; ++i) {
            sigs[i] = ISecurityStaking.VerdictSignature(i, _sign(panelKeys[i], digest));
        }
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    // ------------------------------------------------------- hostile tokens

    function test_Token_FalseReturnIsRefusedEverywhere() public {
        FalseReturnERC20 token = new FalseReturnERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(token));
        token.mint(auditor, S);
        vm.startPrank(auditor);
        token.approve(address(staking), S);
        bytes memory err = abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(token));
        vm.expectRevert(err);
        staking.stake(COMMIT, address(token), S);
        vm.expectRevert(err);
        staking.fundBounty(COMMIT, address(token), S);
        vm.stopPrank();
        assertEq(staking.totalAccounted(address(token)), 0);
        assertEq(staking.positionCount(), 0);
    }

    function test_Token_NoReturnValueStyleWorksEndToEnd() public {
        NoReturnERC20 token = new NoReturnERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(token));
        token.mint(auditor, S);
        vm.startPrank(auditor);
        token.approve(address(staking), S);
        uint256 id = staking.stake(COMMIT, address(token), S);
        skip(7 days);
        staking.release(id);
        assertEq(staking.withdraw(address(token)), S);
        vm.stopPrank();
        assertEq(token.balanceOf(auditor), S);
        assertEq(token.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(token)), 0);
    }

    /// @dev The issuer turns a transfer fee on after listing: new deposits are refused, and what
    ///      is already inside still leaves (the recipient bears the token's fee, the books stay exact).
    function test_Token_FeeSwitchedOnLaterStopsDepositsNotExits() public {
        SwitchableFeeERC20 token = new SwitchableFeeERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(token));
        token.mint(auditor, 2 * S);
        vm.startPrank(auditor);
        token.approve(address(staking), 2 * S);
        uint256 id = staking.stake(COMMIT, address(token), S);
        vm.stopPrank();
        token.setFeeOn(true);

        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TransferAmountMismatch.selector, S, S - S / 100));
        vm.prank(auditor);
        staking.stake(COMMIT, address(token), S);

        skip(7 days);
        vm.startPrank(auditor);
        staking.release(id);
        assertEq(staking.withdraw(address(token)), S);
        vm.stopPrank();
        assertEq(token.balanceOf(auditor), 2 * S - S / 100);
        assertEq(token.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(token)), 0);
    }

    // ------------------------------------- duplicate resolution, payout dust

    function test_DuplicateResolution_SecondSettlementOfARoundIsImpossible() public {
        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory yes = _sigs(id, true, 0, 1);
        ISecurityStaking.VerdictSignature[] memory no = _sigs(id, false, 1, 2);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, no);
        uint256 treasuryAfter = _claimable(treasury);

        // neither verdict of the finished round settles anything again
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, no);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, yes);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.exitOracleTimeout(id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.expireChallenge(id);

        // a new round with the same evidence does not accept the old "upheld" signatures
        _dispute(id);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, yes);
        yes = _sigs(id, true, 0, 1);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, yes);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, yes);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        staking.exitOracleTimeout(id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        vm.prank(auditor);
        staking.release(id);
        assertEq(_claimable(treasury), treasuryAfter + S * 2000 / 10_000);
        _assertSolvent(usdc);
    }

    /// @dev Exact 70/20/10 for every amount: the two floored parts and the remainder add up to
    ///      the stake, the dispute fee is never short and never more than 2 units over 10%.
    function testFuzz_PayoutDust_SlashSplitIsExact(uint256 amount) public {
        amount = bound(amount, 100e6, 1e15);
        uint256 id = _stake(amount);
        _dispute(id);
        _resolve(id, true);
        uint256 bond = amount / 10;
        uint256 w = _claimable(challenger) - bond;
        uint256 t = _claimable(treasury);
        uint256 f = _claimable(feeRecipient);
        assertEq(w, amount * 7000 / 10_000);
        assertEq(t, amount * 2000 / 10_000);
        assertEq(w + t + f, amount, "conservation");
        assertGe(f, amount / 10);
        assertLe(f, amount / 10 + 2);
        assertEq(_claimable(auditor), 0);

        // everything credited can be withdrawn and nothing is left behind
        address[3] memory who = [challenger, treasury, feeRecipient];
        for (uint256 i = 0; i < 3; ++i) {
            vm.prank(who[i]);
            staking.withdraw(address(usdc));
        }
        assertEq(usdc.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(usdc)), 0);
        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        vm.prank(challenger);
        staking.withdraw(address(usdc));
    }

    // -------------------------------------------- front-run, bond griefing

    function test_FrontRun_RevealDataIsUselessToAnyoneElse() public {
        uint256 id = _stake(S);
        _commitAs(challenger, id);
        skip(1);
        // the reveal is in the mempool: nobody else can submit it
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.NotChallenger.selector, stranger));
        vm.prank(stranger);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        // nor take the slot with a competing commitment while the challenge is live
        _fund(usdc, stranger, B);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        vm.prank(stranger);
        staking.commitChallenge(id, keccak256("x"));
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));
    }

    /// @dev Holding the single challenge slot without revealing costs a whole bond per day and
    ///      never shortens the time a real challenger has.
    function test_BondGriefing_EveryBlockedDayCostsABondAndBuysNoTime() public {
        uint256 id = _stake(S);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        address griefer = makeAddr("griefer");
        uint256 blockedFor;
        for (uint256 i = 0; i < 5; ++i) {
            uint256 remaining = staking.getPosition(id).challengeDeadline - block.timestamp;
            assertEq(remaining, 7 days, "the window is as long as it was");
            _commitAs(griefer, id);
            skip(1 days + 1);
            staking.expireChallenge(id);
            blockedFor += 1 days + 1;
        }
        assertEq(_claimable(treasury), 5 * B);
        assertEq(_claimable(griefer), 0);
        assertEq(staking.getPosition(id).challengeDeadline, deadline0 + blockedFor);
        // the real challenger still gets in, and the auditor cannot leave before the window ends
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, uint64(deadline0 + blockedFor))
        );
        vm.prank(auditor);
        staking.release(id);
        _dispute(id);
        _resolve(id, true);
        assertEq(_claimable(challenger), 700e6 + B);
    }

    /// @dev Accepted limit (docs/SPEC.md 4.2 and 9, ADAPTATION.md). A forfeited bond is credited to
    ///      the treasury the position snapshotted, so for that one account a blocked day is free:
    ///      it can hold a position open for as long as it keeps challenging. It moves no funds and
    ///      gains none. `setTreasury` does not change the treasury of a position already open.
    function test_Residual_SnapshottedTreasuryCanHoldAPositionOpenForGasOnly() public {
        uint256 id = _stake(S);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        vm.prank(owner);
        staking.setTreasury(makeAddr("treasury2"));
        _fund(usdc, treasury, B);

        vm.startPrank(treasury);
        for (uint256 i = 0; i < 30; ++i) {
            staking.commitChallenge(id, keccak256("never revealed"));
            skip(1 days + 1);
            staking.expireChallenge(id);
            staking.withdraw(address(usdc));
        }
        vm.stopPrank();

        assertEq(usdc.balanceOf(treasury), B, "thirty blocked days cost no bond");
        uint64 deadline = staking.getPosition(id).challengeDeadline;
        assertEq(deadline, deadline0 + 30 * (1 days + 1));
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadline));
        staking.release(id);

        // Once it stops, the auditor leaves with the whole stake.
        vm.warp(deadline);
        vm.prank(auditor);
        staking.release(id);
        assertEq(_claimable(auditor), S);
        _assertSolvent(usdc);
    }

    // ------------------------------------------------ renunciation, liveness

    /// @dev After renunciation, with the resolver contract turned unusable, positions in every
    ///      live state still reach a terminal state and every credit can be withdrawn.
    function test_Renounce_EveryLiveStateStillExits() public {
        uint256 active = _stake(S);
        uint256 committed = _stakeAs(makeAddr("aud2"), COMMIT, usdc, S);
        uint256 disputedA = _stakeAs(makeAddr("aud3"), COMMIT2, usdc, S);
        uint256 disputedB = _stakeAs(makeAddr("aud4"), COMMIT2, usdc, S);
        _commitAs(challenger, committed);
        _dispute(disputedA);
        _dispute(disputedB);

        vm.prank(owner);
        staking.renounceOwnership();
        assertEq(staking.owner(), address(0));
        resolver.setFeeRecipient(address(0));
        resolver.setPanel(new address[](0), new uint256[](0));

        // new stakes stop with an explicit error; nothing else does
        _fund(usdc, stranger, S);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(stranger);
        staking.stake(COMMIT, address(usdc), S);

        _resolve(disputedA, true); // the snapshotted panel still judges
        skip(14 days + 2);
        staking.exitOracleTimeout(disputedB);
        staking.expireChallenge(committed);
        vm.prank(makeAddr("aud2"));
        vm.expectRevert(); // its window was paused while the challenge was live
        staking.release(committed);
        skip(7 days);
        vm.prank(makeAddr("aud2"));
        staking.release(committed);
        vm.prank(auditor);
        staking.release(active);

        address[7] memory who =
            [auditor, makeAddr("aud2"), makeAddr("aud3"), makeAddr("aud4"), challenger, treasury, feeRecipient];
        uint256 out;
        for (uint256 i = 0; i < 7; ++i) {
            uint256 owed = _claimable(who[i]);
            if (owed == 0) continue;
            vm.prank(who[i]);
            out += staking.withdraw(address(usdc));
        }
        assertEq(out, 4 * S + 3 * B, "every stake and bond left the contract");
        assertEq(usdc.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(usdc)), 0);
    }

    // --------------------------------------------- residual (reported) behaviour

    /// @dev SS-04 as first reported, kept as the baseline: this is what a plain `DisputeVerdict`
    ///      still pays. The fix is `resolveDisputeWithAward` (SecurityStakingRemediation.t.sol),
    ///      with which the panel names the whistleblower and the sybil recovers only its bond.
    ///      An auditor about to be slashed puts its own second address in the single
    ///      challenge slot first: the real whistleblower is locked out and the pair keeps 70%.
    function test_Residual_SS04_SelfChallengeCapsTheLossAt30Percent() public {
        uint256 id = _stake(S);
        address sybil = makeAddr("auditorSybil");
        _commitAs(sybil, id); // ordered in front of the whistleblower's commitChallenge
        _fund(usdc, challenger, B);
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        vm.prank(challenger);
        staking.commitChallenge(id, commitment);

        _revealAs(sybil, id);
        _resolve(id, true); // the panel is honest: the commit really is bad
        assertEq(_claimable(sybil), 700e6 + B);
        assertEq(_claimable(challenger), 0, "the real whistleblower earns nothing");
        assertEq(_claimable(treasury) + _claimable(feeRecipient), 300e6, "the real cost of the slash");
    }

    /// @dev SS-05, open. With an oracle that does not answer, a dispute costs the challenger
    ///      nothing and takes the auditor's accrued bounty away.
    function test_Residual_SS05_TimeoutReturnsTheAuditorsBountyToThePool() public {
        uint256 id = _stake(S);
        _bounty(COMMIT, usdc, 500e6);
        assertEq(staking.pendingBounty(id), 500e6);
        _dispute(id);
        skip(14 days + 1);
        staking.exitOracleTimeout(id);
        assertEq(_claimable(auditor), S, "stake only");
        assertEq(_claimable(challenger), B, "bond back in full");
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 500e6);
        // the next staker of the commit, who may be the challenger, receives it
        uint256 next = _stakeAs(challenger, COMMIT, usdc, 100e6);
        assertEq(staking.pendingBounty(next), 500e6);
    }

    /// @dev SS-06, open. A position past its challenge window can no longer be challenged, yet
    ///      keeps its share of every later bounty until its auditor chooses to release.
    function test_Residual_SS06_UnchallengeablePositionKeepsEarning() public {
        uint256 old = _stake(S);
        skip(7 days);
        _fund(usdc, challenger, B);
        vm.expectRevert(
            abi.encodeWithSelector(
                ISecurityStaking.ChallengeWindowClosed.selector, staking.getPosition(old).challengeDeadline
            )
        );
        vm.prank(challenger);
        staking.commitChallenge(old, keccak256("late"));
        uint256 fresh = _stakeAs(makeAddr("aud2"), COMMIT, usdc, S);
        _bounty(COMMIT, usdc, 1_000e6);
        assertEq(staking.pendingBounty(old), 500e6);
        assertEq(staking.pendingBounty(fresh), 500e6);
    }
}
