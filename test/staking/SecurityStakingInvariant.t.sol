// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {StakingBase} from "./StakingBase.sol";

/// @notice Drives SecurityStaking through arbitrary interleavings of every user and owner call.
///         Calls that revert are simply dropped (`fail_on_revert = false`); the ghost totals only
///         move when a call went through.
contract StakingHandler is Test {
    bytes32 internal constant EVIDENCE = keccak256("evidence");
    bytes32 internal constant SALT = keccak256("salt");

    SecurityStaking public staking;
    MockERC20 public usdc;
    address public owner;
    bytes32[2] public commits;
    address[] public actors;
    address[] public treasuries;
    uint256[] internal keys;
    address[] internal signers;
    uint256[] internal agentIds;

    uint256 public tokensIn;
    uint256 public tokensOut;
    uint256 public settled; // positions that reached a terminal state
    mapping(uint256 => bytes32) public terminalSnapshot;

    constructor(
        SecurityStaking staking_,
        MockERC20 usdc_,
        address owner_,
        bytes32[2] memory commits_,
        address[] memory actors_,
        address[] memory treasuries_,
        uint256[] memory keys_,
        address[] memory signers_,
        uint256[] memory agentIds_
    ) {
        staking = staking_;
        usdc = usdc_;
        owner = owner_;
        commits = commits_;
        actors = actors_;
        treasuries = treasuries_;
        keys = keys_;
        signers = signers_;
        agentIds = agentIds_;
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function treasuryCount() external view returns (uint256) {
        return treasuries.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    /// @dev A position chosen by `seed`; when `prefer` is set, the first one at or after it that
    ///      is in the `wanted` state, so the deeper states are reached often enough to matter.
    function _position(uint256 seed, bool prefer, ISecurityStaking.PositionState wanted)
        internal
        view
        returns (uint256 id, ISecurityStaking.Position memory p)
    {
        uint256 count = staking.positionCount();
        if (count == 0) return (0, p);
        id = 1 + seed % count;
        p = staking.getPosition(id);
        for (uint256 i = 1; prefer && p.state != wanted && i < count; ++i) {
            uint256 other = 1 + (seed + i) % count;
            ISecurityStaking.Position memory q = staking.getPosition(other);
            if (q.state == wanted) return (other, q);
        }
    }

    function _pay(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(address(staking), amount);
    }

    function _noteTerminal(uint256 id) internal {
        ++settled;
        terminalSnapshot[id] = keccak256(abi.encode(staking.getPosition(id)));
    }

    function stake(uint256 actorSeed, uint256 amount, uint256 commitSeed, bool pinned) external {
        address who = _actor(actorSeed);
        amount = bound(amount, staking.minStakeFor(address(usdc)), 1e13);
        _pay(who, amount);
        bytes32 terms = staking.currentTermsHash();
        vm.prank(who);
        if (pinned) staking.stakeWithTerms(commits[commitSeed % 2], address(usdc), amount, terms);
        else staking.stake(commits[commitSeed % 2], address(usdc), amount);
        tokensIn += amount;
    }

    function fundBounty(uint256 actorSeed, uint256 amount, uint256 commitSeed) external {
        address who = _actor(actorSeed);
        amount = bound(amount, 1, 1e12);
        _pay(who, amount);
        vm.prank(who);
        staking.fundBounty(commits[commitSeed % 2], address(usdc), amount);
        tokensIn += amount;
    }

    function commitChallenge(uint256 actorSeed, uint256 idSeed) external {
        (uint256 id, ISecurityStaking.Position memory p) =
            _position(idSeed, actorSeed % 4 != 0, ISecurityStaking.PositionState.ACTIVE);
        address who = _actor(actorSeed);
        _pay(who, p.bond);
        bytes32 commitment = staking.computeCommitment(id, who, EVIDENCE, SALT);
        vm.prank(who);
        staking.commitChallenge(id, commitment);
        tokensIn += p.bond;
    }

    function revealChallenge(uint256 idSeed) external {
        (uint256 id,) = _position(idSeed, true, ISecurityStaking.PositionState.CHALLENGE_COMMITTED);
        skip(1);
        vm.prank(staking.getChallenge(id).challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, "ipfs://evidence");
    }

    function expireChallenge(uint256 idSeed, bool wait) external {
        (uint256 id,) = _position(idSeed, wait, ISecurityStaking.PositionState.CHALLENGE_COMMITTED);
        uint256 deadline = staking.getChallenge(id).revealDeadline;
        if (wait && deadline != 0 && block.timestamp <= deadline) vm.warp(deadline + 1);
        staking.expireChallenge(id);
    }

    function resolveDispute(uint256 idSeed, bool upheld, uint256 skipSeat) external {
        (uint256 id,) = _position(idSeed, skipSeat % 5 != 0, ISecurityStaking.PositionState.DISPUTED);
        bytes32 digest = staking.hashVerdict(id, upheld);
        skipSeat = skipSeat % 3;
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](2);
        uint256 filled;
        for (uint256 i = 0; i < 3; ++i) {
            if (i == skipSeat) continue;
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(keys[i], digest);
            sigs[filled++] = ISecurityStaking.VerdictSignature(i, abi.encodePacked(r, s, v));
        }
        staking.resolveDispute(id, upheld, signers, agentIds, sigs);
        if (upheld) _noteTerminal(id);
    }

    function exitOracleTimeout(uint256 idSeed, bool wait) external {
        (uint256 id,) = _position(idSeed, wait, ISecurityStaking.PositionState.DISPUTED);
        uint256 deadline = staking.getChallenge(id).oracleDeadline;
        if (wait && deadline != 0 && block.timestamp <= deadline) vm.warp(deadline + 1);
        staking.exitOracleTimeout(id);
        _noteTerminal(id);
    }

    function release(uint256 idSeed, bool wait) external {
        (uint256 id, ISecurityStaking.Position memory p) =
            _position(idSeed, wait, ISecurityStaking.PositionState.ACTIVE);
        if (wait && block.timestamp < p.challengeDeadline) vm.warp(p.challengeDeadline);
        vm.prank(p.auditor);
        staking.release(id);
        _noteTerminal(id);
    }

    function withdraw(uint256 seed) external {
        uint256 n = actors.length + treasuries.length;
        seed = seed % (n + 1);
        address who = seed < actors.length
            ? actors[seed]
            : seed < n ? treasuries[seed - actors.length] : makeAddr("feeRecipient");
        vm.prank(who);
        tokensOut += staking.withdraw(address(usdc));
    }

    function warp(uint256 dt) external {
        skip(bound(dt, 1, 3 days));
    }

    // owner calls, valid or not
    function tune(uint256 minStake, uint256 period, uint256 fee) external {
        vm.prank(owner);
        staking.tuneEconomicParams(minStake % 2_000_000e6, period % 20 days, fee % 2_000);
    }

    function setTreasury(uint256 seed) external {
        vm.prank(owner);
        staking.setTreasury(treasuries[seed % treasuries.length]);
    }

    function setThreshold(uint256 threshold) external {
        address resolver = staking.disputeResolver();
        vm.prank(owner);
        staking.setDisputeResolver(resolver, threshold % 5);
    }
}

contract SecurityStakingInvariantTest is StakingBase {
    StakingHandler internal handler;

    function setUp() public override {
        super.setUp();
        address[] memory actors = new address[](5);
        actors[0] = auditor;
        actors[1] = challenger;
        actors[2] = sponsor;
        actors[3] = panelSigners[0]; // a panel member who also stakes and challenges
        actors[4] = stranger;
        address[] memory treasuries = new address[](2);
        treasuries[0] = treasury;
        treasuries[1] = makeAddr("treasury2");
        handler = new StakingHandler(
            staking, usdc, owner, [COMMIT, COMMIT2], actors, treasuries, panelKeys, panelSigners, panelAgentIds
        );
        targetContract(address(handler));
    }

    /// @dev SPEC 4.8 (1): the books equal the balance, and equal what came in minus what left.
    function invariant_BalanceEqualsAccounted() public view {
        uint256 accounted = staking.totalAccounted(address(usdc));
        assertEq(usdc.balanceOf(address(staking)), accounted);
        assertEq(accounted, handler.tokensIn() - handler.tokensOut());
    }

    /// @dev Live stakes, live bonds and every credit are covered; the rest is bounty. The pool
    ///      totals equal the live stakes. A terminal position never changes again.
    function invariant_LiabilitiesAreCoveredAndPositionsConsistent() public view {
        uint256 liveStake;
        uint256 liveBonds;
        uint256 terminal;
        uint256 count = staking.positionCount();
        for (uint256 id = 1; id <= count; ++id) {
            ISecurityStaking.Position memory p = staking.getPosition(id);
            ISecurityStaking.PositionState state = p.state;
            assertTrue(state != ISecurityStaking.PositionState.NONE);
            assertEq(p.bond, p.amount / 10);
            assertLe(p.bountyFeeBps, 1500);
            assertTrue(p.threshold >= 2 && p.threshold <= 3, "a strict majority of the 3 seats");
            if (uint8(state) >= uint8(ISecurityStaking.PositionState.RELEASED)) {
                ++terminal;
                assertEq(handler.terminalSnapshot(id), keccak256(abi.encode(p)), "terminal position changed");
                assertEq(
                    staking.getChallenge(id).challenger == address(0), state != ISecurityStaking.PositionState.SLASHED
                );
                assertEq(staking.pendingBounty(id), 0);
                continue;
            }
            liveStake += p.amount;
            ISecurityStaking.Challenge memory c = staking.getChallenge(id);
            if (state == ISecurityStaking.PositionState.ACTIVE) {
                assertEq(c.challenger, address(0));
            } else {
                liveBonds += p.bond;
                assertTrue(c.challenger != address(0) && c.challenger != p.auditor);
                assertEq(c.oracleDeadline != 0, state == ISecurityStaking.PositionState.DISPUTED);
            }
        }
        assertEq(terminal, handler.settled());
        assertEq(staking.totalStaked(COMMIT, address(usdc)) + staking.totalStaked(COMMIT2, address(usdc)), liveStake);

        uint256 credits = staking.claimable(feeRecipient, address(usdc));
        for (uint256 i = 0; i < handler.actorCount(); ++i) {
            credits += staking.claimable(handler.actors(i), address(usdc));
        }
        for (uint256 i = 0; i < handler.treasuryCount(); ++i) {
            credits += staking.claimable(handler.treasuries(i), address(usdc));
        }
        assertLe(liveStake + liveBonds + credits, staking.totalAccounted(address(usdc)));
    }

    /// @dev SPEC 4.8 (4): whatever the owner tried, the parameters are inside their bounds.
    function invariant_ParametersStayBounded() public view {
        assertGe(staking.minStake(), 10e6);
        assertLe(staking.minStake(), 1_000_000e6);
        assertGe(staking.challengePeriod(), 1 days);
        assertLe(staking.challengePeriod(), 14 days);
        assertLe(staking.bountyFeeBps(), 1500);
        assertEq(staking.supportedStablecoinCount(), 2);
        assertTrue(staking.treasury() != address(0));
        uint256 threshold = staking.disputeThreshold();
        assertTrue(threshold == 2 || threshold == 3);
    }

    /// @dev The handler is not a wall of reverts: a fixed sequence through it reaches every
    ///      terminal state and pays everybody out.
    function test_HandlerReachesEveryOutcome() public {
        handler.stake(0, 500e6, 0, true); // 1: auditor
        handler.stake(4, 700e6, 1, false); // 2: stranger
        handler.stake(3, 900e6, 0, false); // 3: a panel member
        handler.fundBounty(2, 300e6, 0);
        handler.commitChallenge(1, 0); // challenger -> 1
        handler.revealChallenge(0);
        handler.resolveDispute(0, true, 0); // seats 1 and 2: slashed
        handler.commitChallenge(1, 1); // challenger -> 2
        handler.revealChallenge(1);
        handler.exitOracleTimeout(1, true); // timed out
        handler.release(2, true); // released
        assertEq(handler.settled(), 3);
        assertEq(uint8(_state(1)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(uint8(_state(2)), uint8(ISecurityStaking.PositionState.TIMED_OUT));
        assertEq(uint8(_state(3)), uint8(ISecurityStaking.PositionState.RELEASED));
        for (uint256 i = 0; i < 8; ++i) {
            try handler.withdraw(i) {} catch {}
        }
        assertEq(handler.tokensIn() - handler.tokensOut(), usdc.balanceOf(address(staking)));
        // stakes and bonds all left; what remains is the slashed position's bounty share
        assertLe(usdc.balanceOf(address(staking)), 300e6);
        invariant_BalanceEqualsAccounted();
        invariant_LiabilitiesAreCoveredAndPositionsConsistent();
    }
}
