// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ISecurityStaking} from "./interfaces/ISecurityStaking.sol";
import {IModelRegistry} from "./interfaces/IModelRegistry.sol";
import {IDisputeResolver} from "./interfaces/IDisputeResolver.sol";
import {IERC8004Identity} from "./interfaces/IERC8004Identity.sol";
import {ModelHubSpec} from "./interfaces/ModelHubSpec.sol";
import {BountyPool} from "./staking/BountyPool.sol";

/// @title SecurityStaking
/// @notice Auditors stake supported stablecoins on ModelRegistry commits and earn the commit's
///         bounty. A bonded commit-reveal challenge, upheld by an N-of-M EIP-712 verdict of an
///         imd.fun / ERC-8004 dispute panel, slashes the stake 70% whistleblower / 20% treasury /
///         10% dispute fee. Normative behaviour: docs/SPEC.md section 4.
/// @dev Design rules that hold everywhere in this file:
///      - The owner has four bounded setters (`setTreasury`, `addSupportedStablecoin`,
///        `setDisputeResolver`, `tuneEconomicParams`) plus the Ownable2Step lifecycle. There is no
///        pause, freeze, delist, ban, sweep or rescue, and no setter touches an open position:
///        every position snapshots its terms, including the hash of the resolver's panel.
///      - Tokens come in only through `_pullExact`, which requires the balance to grow by exactly
///        the requested amount, so fee-on-transfer and other balance-changing tokens are refused.
///      - Tokens go out only through `withdraw`, to `msg.sender`, from its own credit. Every other
///        payout is a credit, so no call does unbounded work or depends on a third party being
///        able to receive.
///      - Rounding: the slash split floors the 70% and 20% parts and gives the remainder to the
///        dispute fee (10% plus at most 2 units), so the parts sum to the stake exactly. The bounty
///        fee and the rejected-bond dispute fee are floored and the counterpart takes the
///        remainder. Bounty accrual rounds against the claimant (see BountyPool).
///      Audit hardening (docs/audit/staking.md), all additive to the docs/SPEC.md ABI:
///      - SS-01 `stakeWithTerms` pins the terms a position snapshots, so an owner transaction
///        ordered in front of a stake cannot swap the dispute panel under the staker.
///      - SS-02 a seat signer of the snapshotted panel may only stake or challenge while at least
///        N seats that are not a party remain, so a party cannot make the quorum unreachable.
///      - SS-04 `resolveDisputeWithAward` lets the panel name the receiver of the whistleblower
///        share, so an auditor that front-runs its whistleblower with a challenge of its own does
///        not recover 70% of its stake; `claimPriority` timestamps a front-run claim.
///      - SS-07 `withdrawFor` pays a credited account that cannot call `withdraw` itself.
///      - `commitChallengeInRound` pins the round a commitment was computed for, so a stale
///        commitment is refused instead of costing its bond.
///      - SS-03 two counted seats may not share an ERC-8004 agent owner or agent wallet, so N
///        signatures are N distinct controllers and not one controller with several agents.
contract SecurityStaking is ISecurityStaking, Ownable2Step, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;
    using BountyPool for BountyPool.Pool;

    /// @inheritdoc ISecurityStaking
    address public immutable modelRegistry;

    /// @inheritdoc ISecurityStaking
    address public treasury;
    /// @inheritdoc ISecurityStaking
    address public disputeResolver;
    /// @inheritdoc ISecurityStaking
    uint256 public disputeThreshold;
    /// @inheritdoc ISecurityStaking
    uint256 public minStake = ModelHubSpec.INITIAL_MIN_STAKE;
    /// @inheritdoc ISecurityStaking
    uint256 public challengePeriod = ModelHubSpec.INITIAL_CHALLENGE_PERIOD;
    /// @inheritdoc ISecurityStaking
    uint256 public bountyFeeBps = ModelHubSpec.INITIAL_BOUNTY_FEE_BPS;

    /// @inheritdoc ISecurityStaking
    mapping(address token => bool) public isSupportedStablecoin;
    /// @inheritdoc ISecurityStaking
    mapping(address token => uint8) public stablecoinDecimals;
    address[] private _stablecoins;

    /// @inheritdoc ISecurityStaking
    uint256 public positionCount;
    mapping(uint256 positionId => Position) private _positions;
    mapping(uint256 positionId => Challenge) private _challenges;
    mapping(bytes32 commitHash => mapping(address token => BountyPool.Pool)) private _pools;

    /// @dev SS-02: the seat signers of every panel a position snapshotted, written once per
    ///      distinct `panelHash` (at most 16 entries), so `commitChallenge` can test membership
    ///      of the snapshotted panel without trusting the resolver's current answer.
    struct PanelRecord {
        uint8 size;
        mapping(address signer => bool) isSigner;
    }

    mapping(bytes32 panelHash => PanelRecord) private _panels;

    /// @inheritdoc ISecurityStaking
    mapping(address account => mapping(address token => uint256)) public claimable;
    /// @inheritdoc ISecurityStaking
    mapping(address token => uint256) public totalAccounted;

    constructor(address initialOwner, address initialTreasury, address modelRegistry_)
        Ownable(initialOwner)
        EIP712(ModelHubSpec.STAKING_NAME, ModelHubSpec.STAKING_VERSION)
    {
        if (initialTreasury == address(0)) revert ZeroAddress();
        if (initialTreasury == address(this)) revert PayeeIsThisContract();
        treasury = initialTreasury;
        modelRegistry = modelRegistry_;
        emit TreasurySet(address(0), initialTreasury);
    }

    // ------------------------------------------------------------------ owner

    /// @inheritdoc ISecurityStaking
    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        if (newTreasury == address(this)) revert PayeeIsThisContract();
        emit TreasurySet(treasury, newTreasury);
        treasury = newTreasury;
    }

    /// @inheritdoc ISecurityStaking
    function addSupportedStablecoin(address token) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (isSupportedStablecoin[token]) revert TokenAlreadySupported(token);
        if (_stablecoins.length >= ModelHubSpec.MAX_STABLECOINS) revert TooManyStablecoins();
        uint8 decimals = IERC20Metadata(token).decimals();
        if (decimals < ModelHubSpec.MIN_TOKEN_DECIMALS || decimals > ModelHubSpec.MAX_TOKEN_DECIMALS) {
            revert TokenDecimalsOutOfRange(decimals);
        }
        isSupportedStablecoin[token] = true;
        stablecoinDecimals[token] = decimals;
        _stablecoins.push(token);
        emit StablecoinAdded(token, decimals);
    }

    /// @inheritdoc ISecurityStaking
    function setDisputeResolver(address resolver, uint256 threshold) external onlyOwner {
        _readResolver(resolver, threshold);
        disputeResolver = resolver;
        disputeThreshold = threshold;
        emit DisputeResolverSet(resolver, threshold);
    }

    /// @inheritdoc ISecurityStaking
    function tuneEconomicParams(uint256 newMinStake, uint256 newChallengePeriod, uint256 newBountyFeeBps)
        external
        onlyOwner
    {
        if (!ModelHubSpec.isValidMinStake(newMinStake)) revert MinStakeOutOfRange(newMinStake);
        if (!ModelHubSpec.isValidChallengePeriod(newChallengePeriod)) {
            revert ChallengePeriodOutOfRange(newChallengePeriod);
        }
        if (!ModelHubSpec.isValidBountyFee(newBountyFeeBps)) revert FeeTooHigh(newBountyFeeBps);
        minStake = newMinStake;
        challengePeriod = newChallengePeriod;
        bountyFeeBps = newBountyFeeBps;
        emit EconomicParamsTuned(newMinStake, newChallengePeriod, newBountyFeeBps);
    }

    // ------------------------------------------------------- auditors, sponsors

    /// @inheritdoc ISecurityStaking
    function stake(bytes32 commitHash, address token, uint256 amount)
        external
        nonReentrant
        returns (uint256 positionId)
    {
        return _stake(commitHash, token, amount, false, bytes32(0));
    }

    /// @inheritdoc ISecurityStaking
    /// @dev SS-01. Additive; `stake` is unchanged.
    function stakeWithTerms(bytes32 commitHash, address token, uint256 amount, bytes32 expectedTermsHash)
        external
        nonReentrant
        returns (uint256 positionId)
    {
        return _stake(commitHash, token, amount, true, expectedTermsHash);
    }

    function _stake(bytes32 commitHash, address token, uint256 amount, bool pinned, bytes32 expectedTermsHash)
        private
        returns (uint256 positionId)
    {
        if (!isSupportedStablecoin[token]) revert UnsupportedToken(token);
        address resolver = disputeResolver;
        if (resolver == address(0)) revert ResolverNotSet();
        if (!IModelRegistry(modelRegistry).commitExists(commitHash)) revert CommitNotFound(commitHash);
        uint256 minimum = minStakeFor(token);
        if (amount < minimum) revert StakeBelowMinimum(amount, minimum);
        _pullExact(token, amount);

        positionId = ++positionCount;
        Position storage p = _positions[positionId];
        _snapshotTerms(p, resolver);
        if (pinned) {
            bytes32 actual = _termsHash(
                p.treasury,
                resolver,
                p.identityRegistry,
                p.feeRecipient,
                p.threshold,
                p.bountyFeeBps,
                p.panelHash,
                challengePeriod
            );
            if (actual != expectedTermsHash) revert TermsChanged(expectedTermsHash, actual);
        }
        p.auditor = msg.sender;
        p.token = token;
        p.commitHash = commitHash;
        p.amount = amount;
        p.bond = ModelHubSpec.challengeBond(amount);
        p.openedAt = uint64(block.timestamp);
        p.challengeDeadline = uint64(block.timestamp + challengePeriod);
        p.state = PositionState.ACTIVE;
        p.rewardDebt = _pools[commitHash][token].enter(amount);

        emit Staked(positionId, commitHash, msg.sender, token, amount, p.bond, p.challengeDeadline);
        _emitTerms(positionId, p);
    }

    /// @inheritdoc ISecurityStaking
    function fundBounty(bytes32 commitHash, address token, uint256 amount) external nonReentrant {
        if (!isSupportedStablecoin[token]) revert UnsupportedToken(token);
        if (amount == 0) revert ZeroAmount();
        if (!IModelRegistry(modelRegistry).commitExists(commitHash)) revert CommitNotFound(commitHash);
        BountyPool.Pool storage pool = _pools[commitHash][token];
        // With no live stake the bounty is parked for the pool's next staker and has no other way
        // out, so it is taken only while a stake can be opened: the same resolver checks as `stake`.
        if (pool.totalStaked == 0) {
            address resolver = disputeResolver;
            if (resolver == address(0)) revert ResolverNotSet();
            _readResolver(resolver, disputeThreshold);
        }
        _pullExact(token, amount);
        pool.distribute(amount);
        emit BountyFunded(commitHash, token, msg.sender, amount);
    }

    /// @inheritdoc ISecurityStaking
    function release(uint256 positionId) external nonReentrant {
        Position storage p = _positions[positionId];
        PositionState state = p.state;
        if (state == PositionState.NONE) revert PositionNotFound(positionId);
        if (state != PositionState.ACTIVE) revert WrongState(positionId, state);
        if (msg.sender != p.auditor) revert NotAuditor(msg.sender);
        if (block.timestamp < p.challengeDeadline) revert ChallengeWindowOpen(p.challengeDeadline);

        uint256 amount = p.amount;
        address token = p.token;
        BountyPool.Pool storage pool = _pools[p.commitHash][token];
        uint256 gross = pool.pending(amount, p.rewardDebt);
        uint256 fee = ModelHubSpec.bountyFee(gross, p.bountyFeeBps);
        pool.exit(amount);
        p.state = PositionState.RELEASED;

        _credit(msg.sender, token, amount + gross - fee);
        _credit(p.treasury, token, fee);
        emit Released(positionId, msg.sender, amount, gross - fee, fee);
    }

    // ------------------------------------------------------------- challenges

    /// @inheritdoc ISecurityStaking
    function commitChallenge(uint256 positionId, bytes32 commitment) external nonReentrant {
        _commitChallenge(positionId, commitment, false, 0);
    }

    /// @inheritdoc ISecurityStaking
    /// @dev Additive; `commitChallenge` is unchanged. A commitment is bound to the round it opens,
    ///      so one computed before another challenge came and went can never be revealed: this
    ///      entry point refuses it before the bond is taken.
    function commitChallengeInRound(uint256 positionId, bytes32 commitment, uint32 round) external nonReentrant {
        _commitChallenge(positionId, commitment, true, round);
    }

    function _commitChallenge(uint256 positionId, bytes32 commitment, bool pinned, uint32 expectedRound) private {
        Position storage p = _positions[positionId];
        PositionState state = p.state;
        if (state == PositionState.NONE) revert PositionNotFound(positionId);
        if (state != PositionState.ACTIVE) revert WrongState(positionId, state);
        if (msg.sender == p.auditor) revert AuditorCannotChallenge();
        if (block.timestamp >= p.challengeDeadline) revert ChallengeWindowClosed(p.challengeDeadline);
        if (commitment == bytes32(0)) revert EmptyCommitment();
        // SS-02: a challenger sitting on the snapshotted panel must leave a reachable quorum.
        _requireQuorumReachable(_panels[p.panelHash], p.threshold, p.auditor, msg.sender);

        uint32 round = ++p.challengeRound;
        if (pinned && round != expectedRound) revert ChallengeRoundChanged(expectedRound, round);
        p.state = PositionState.CHALLENGE_COMMITTED;
        uint64 revealDeadline = uint64(block.timestamp + ModelHubSpec.REVEAL_WINDOW);
        Challenge storage c = _challenges[positionId];
        c.challenger = msg.sender;
        c.commitment = commitment;
        c.committedAt = uint64(block.timestamp);
        c.revealDeadline = revealDeadline;

        uint256 bond = p.bond;
        _pullExact(p.token, bond);
        emit ChallengeCommitted(positionId, msg.sender, round, commitment, bond, revealDeadline);
    }

    /// @inheritdoc ISecurityStaking
    function revealChallenge(uint256 positionId, bytes32 evidenceHash, bytes32 salt, string calldata evidenceURI)
        external
        nonReentrant
    {
        Position storage p = _positions[positionId];
        if (p.state != PositionState.CHALLENGE_COMMITTED) revert WrongState(positionId, p.state);
        Challenge storage c = _challenges[positionId];
        if (msg.sender != c.challenger) revert NotChallenger(msg.sender);
        if (block.timestamp == c.committedAt) revert RevealTooEarly();
        if (block.timestamp > c.revealDeadline) revert RevealWindowClosed(c.revealDeadline);
        if (evidenceHash == bytes32(0)) revert EmptyEvidence();
        if (bytes(evidenceURI).length > ModelHubSpec.MAX_EVIDENCE_URI_LENGTH) revert InvalidEvidenceURI();
        bytes32 expected = ModelHubSpec.challengeCommitment(
            block.chainid, address(this), positionId, p.challengeRound, msg.sender, evidenceHash, salt
        );
        if (expected != c.commitment) revert CommitmentMismatch();

        uint64 oracleDeadline = uint64(block.timestamp + ModelHubSpec.ORACLE_TIMEOUT);
        c.evidenceHash = evidenceHash;
        c.oracleDeadline = oracleDeadline;
        p.state = PositionState.DISPUTED;
        emit ChallengeRevealed(positionId, msg.sender, evidenceHash, evidenceURI, oracleDeadline);
    }

    /// @inheritdoc ISecurityStaking
    function expireChallenge(uint256 positionId) external nonReentrant {
        Position storage p = _positions[positionId];
        if (p.state != PositionState.CHALLENGE_COMMITTED) revert WrongState(positionId, p.state);
        Challenge storage c = _challenges[positionId];
        if (block.timestamp <= c.revealDeadline) revert RevealWindowOpen(c.revealDeadline);

        address challenger = c.challenger;
        uint256 bond = p.bond;
        uint64 deadline = _reopen(positionId, p, c);
        _credit(p.treasury, p.token, bond);
        emit ChallengeExpired(positionId, challenger, bond, deadline);
    }

    /// @inheritdoc ISecurityStaking
    function resolveDispute(
        uint256 positionId,
        bool upheld,
        address[] calldata panelSigners,
        uint256[] calldata panelAgentIds,
        VerdictSignature[] calldata signatures
    ) external nonReentrant {
        Position storage p = _positions[positionId];
        if (p.state != PositionState.DISPUTED) revert WrongState(positionId, p.state);
        Challenge storage c = _challenges[positionId];
        if (block.timestamp > c.oracleDeadline) revert OracleDeadlinePassed(c.oracleDeadline);
        if (ModelHubSpec.panelHash(p.identityRegistry, panelSigners, panelAgentIds) != p.panelHash) {
            revert PanelMismatch();
        }

        _verifyVerdict(positionId, hashVerdict(positionId, upheld), panelSigners, panelAgentIds, signatures);
        emit DisputeResolved(positionId, upheld, signatures.length);

        if (upheld) {
            _slash(positionId, p, c, c.challenger);
        } else {
            _reject(positionId, p, c);
        }
    }

    /// @inheritdoc ISecurityStaking
    /// @dev SS-04. The panel, not transaction ordering, decides who found the problem: an auditor
    ///      that front-runs a whistleblower with its own challenge gets only its bond back when
    ///      the panel names the whistleblower, so a self-challenge no longer recovers 70%.
    function resolveDisputeWithAward(
        uint256 positionId,
        address whistleblower,
        address[] calldata panelSigners,
        uint256[] calldata panelAgentIds,
        VerdictSignature[] calldata signatures
    ) external nonReentrant {
        Position storage p = _positions[positionId];
        if (p.state != PositionState.DISPUTED) revert WrongState(positionId, p.state);
        Challenge storage c = _challenges[positionId];
        if (block.timestamp > c.oracleDeadline) revert OracleDeadlinePassed(c.oracleDeadline);
        if (whistleblower == address(0)) revert ZeroAddress();
        if (whistleblower == address(this)) revert PayeeIsThisContract();
        if (whistleblower == p.auditor || _panels[p.panelHash].isSigner[whistleblower]) {
            revert ConflictedSigner(whistleblower);
        }
        if (ModelHubSpec.panelHash(p.identityRegistry, panelSigners, panelAgentIds) != p.panelHash) {
            revert PanelMismatch();
        }

        _verifyVerdict(positionId, hashAward(positionId, whistleblower), panelSigners, panelAgentIds, signatures);
        emit DisputeResolved(positionId, true, signatures.length);
        _slash(positionId, p, c, whistleblower);
    }

    /// @inheritdoc ISecurityStaking
    /// @dev SS-04. An event only: it gives a front-run whistleblower an on-chain timestamp for a
    ///      hidden evidence commitment. It cannot block, delay or alter the live challenge.
    function claimPriority(uint256 positionId, bytes32 commitment) external {
        Position storage p = _positions[positionId];
        PositionState state = p.state;
        if (state != PositionState.CHALLENGE_COMMITTED && state != PositionState.DISPUTED) {
            revert WrongState(positionId, state);
        }
        if (msg.sender == p.auditor) revert AuditorCannotChallenge();
        if (msg.sender == _challenges[positionId].challenger) revert ConflictedSigner(msg.sender);
        if (commitment == bytes32(0)) revert EmptyCommitment();
        emit PriorityClaimed(positionId, p.challengeRound, msg.sender, commitment);
    }

    /// @inheritdoc ISecurityStaking
    function exitOracleTimeout(uint256 positionId) external nonReentrant {
        Position storage p = _positions[positionId];
        if (p.state != PositionState.DISPUTED) revert WrongState(positionId, p.state);
        Challenge storage c = _challenges[positionId];
        if (block.timestamp <= c.oracleDeadline) revert OracleDeadlineNotPassed(c.oracleDeadline);

        address challenger = c.challenger;
        address token = p.token;
        uint256 amount = p.amount;
        uint256 bond = p.bond;
        uint256 bounty = _leavePool(p);
        p.state = PositionState.TIMED_OUT;
        delete _challenges[positionId];

        _credit(p.auditor, token, amount);
        _credit(challenger, token, bond);
        emit OracleTimedOut(positionId, amount, bond, bounty);
    }

    // ------------------------------------------------------------------ funds

    /// @inheritdoc ISecurityStaking
    function withdraw(address token) external nonReentrant returns (uint256 amount) {
        return _withdraw(msg.sender, token);
    }

    /// @inheritdoc ISecurityStaking
    /// @dev SS-07. The payee is always the credited account, so the caller gains nothing.
    function withdrawFor(address account, address token) external nonReentrant returns (uint256 amount) {
        return _withdraw(account, token);
    }

    function _withdraw(address account, address token) private returns (uint256 amount) {
        amount = claimable[account][token];
        if (amount == 0) revert NothingToWithdraw();
        claimable[account][token] = 0;
        totalAccounted[token] -= amount;
        IERC20(token).safeTransfer(account, amount);
        emit Withdrawn(account, token, amount);
    }

    // ------------------------------------------------------------------ views

    /// @inheritdoc ISecurityStaking
    function supportedStablecoinCount() external view returns (uint256) {
        return _stablecoins.length;
    }

    /// @inheritdoc ISecurityStaking
    function supportedStablecoinAt(uint256 index) external view returns (address) {
        return _stablecoins[index];
    }

    /// @inheritdoc ISecurityStaking
    function minStakeFor(address token) public view returns (uint256) {
        if (!isSupportedStablecoin[token]) revert UnsupportedToken(token);
        return ModelHubSpec.toTokenUnits(minStake, stablecoinDecimals[token]);
    }

    /// @inheritdoc ISecurityStaking
    function getPosition(uint256 positionId) external view returns (Position memory) {
        return _positions[positionId];
    }

    /// @inheritdoc ISecurityStaking
    function getChallenge(uint256 positionId) external view returns (Challenge memory) {
        return _challenges[positionId];
    }

    /// @inheritdoc ISecurityStaking
    function pendingBounty(uint256 positionId) external view returns (uint256) {
        Position storage p = _positions[positionId];
        PositionState state = p.state;
        if (
            state != PositionState.ACTIVE && state != PositionState.CHALLENGE_COMMITTED
                && state != PositionState.DISPUTED
        ) return 0;
        return _pools[p.commitHash][p.token].pending(p.amount, p.rewardDebt);
    }

    /// @inheritdoc ISecurityStaking
    function totalStaked(bytes32 commitHash, address token) external view returns (uint256) {
        return _pools[commitHash][token].totalStaked;
    }

    /// @inheritdoc ISecurityStaking
    function unallocatedBounty(bytes32 commitHash, address token) external view returns (uint256) {
        return _pools[commitHash][token].unallocated;
    }

    /// @inheritdoc ISecurityStaking
    function currentTermsHash() external view returns (bytes32) {
        address resolver = disputeResolver;
        if (resolver == address(0)) revert ResolverNotSet();
        uint256 threshold = disputeThreshold;
        (address identityRegistry, address feeRecipient, bytes32 panelHash,) = _readResolver(resolver, threshold);
        return _termsHash(
            treasury, resolver, identityRegistry, feeRecipient, threshold, bountyFeeBps, panelHash, challengePeriod
        );
    }

    /// @inheritdoc ISecurityStaking
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @inheritdoc ISecurityStaking
    /// @dev The domain binds chain and contract; the struct binds position, commit, both parties,
    ///      the revealed evidence, the challenge round (the nonce: it increases with every challenge,
    ///      so a verdict can never be replayed on a later round), the outcome and the panel. A
    ///      verdict expires with the round's `oracleDeadline`, enforced in `resolveDispute`.
    function hashVerdict(uint256 positionId, bool upheld) public view returns (bytes32) {
        Position storage p = _positions[positionId];
        Challenge storage c = _challenges[positionId];
        return _hashTypedDataV4(
            ModelHubSpec.verdictStructHash(
                positionId, p.commitHash, p.auditor, c.challenger, c.evidenceHash, p.challengeRound, upheld, p.panelHash
            )
        );
    }

    /// @inheritdoc ISecurityStaking
    /// @dev Same bindings as `hashVerdict`, with the named whistleblower in place of the outcome.
    function hashAward(uint256 positionId, address whistleblower) public view returns (bytes32) {
        Position storage p = _positions[positionId];
        Challenge storage c = _challenges[positionId];
        return _hashTypedDataV4(
            ModelHubSpec.awardStructHash(
                positionId,
                p.commitHash,
                p.auditor,
                c.challenger,
                c.evidenceHash,
                p.challengeRound,
                whistleblower,
                p.panelHash
            )
        );
    }

    /// @inheritdoc ISecurityStaking
    function computeCommitment(uint256 positionId, address challenger, bytes32 evidenceHash, bytes32 salt)
        external
        view
        returns (bytes32)
    {
        return ModelHubSpec.challengeCommitment(
            block.chainid,
            address(this),
            positionId,
            _positions[positionId].challengeRound + 1,
            challenger,
            evidenceHash,
            salt
        );
    }

    // --------------------------------------------------------------- internal

    /// @dev Pull exactly `amount` from the caller, or revert. The only way tokens are accounted in.
    function _pullExact(address token, uint256 amount) private {
        uint256 beforeBalance = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        uint256 afterBalance = IERC20(token).balanceOf(address(this));
        uint256 received = afterBalance > beforeBalance ? afterBalance - beforeBalance : 0;
        if (received != amount) revert TransferAmountMismatch(amount, received);
        totalAccounted[token] += amount;
    }

    function _credit(address account, address token, uint256 amount) private {
        if (amount != 0) claimable[account][token] += amount;
    }

    /// @dev Read and validate a resolver once. Shared by `setDisputeResolver` and `stake`, so a
    ///      resolver that changed into something unusable stops new stakes with an explicit error
    ///      and cannot affect positions that already snapshotted it.
    function _readResolver(address resolver, uint256 threshold)
        private
        view
        returns (address identityRegistry, address feeRecipient, bytes32 panelHash, address[] memory signers)
    {
        if (resolver.code.length == 0) revert ResolverInvalid();
        identityRegistry = IDisputeResolver(resolver).identityRegistry();
        if (identityRegistry.code.length == 0) revert ResolverInvalid();
        feeRecipient = IDisputeResolver(resolver).feeRecipient();
        if (feeRecipient == address(0) || feeRecipient == address(this)) revert ResolverInvalid();
        uint256[] memory agentIds;
        (signers, agentIds) = IDisputeResolver(resolver).getPanel();
        uint256 size = signers.length;
        if (size == 0 || size > ModelHubSpec.MAX_PANEL_SIZE) revert PanelSizeOutOfRange(size);
        if (!ModelHubSpec.isValidPanel(signers, agentIds)) revert PanelInvalid();
        if (!ModelHubSpec.isValidThreshold(threshold, size)) revert ThresholdOutOfRange(threshold, size);
        panelHash = ModelHubSpec.panelHash(identityRegistry, signers, agentIds);
    }

    function _snapshotTerms(Position storage p, address resolver) private {
        uint256 threshold = disputeThreshold;
        (address identityRegistry, address feeRecipient, bytes32 panelHash, address[] memory signers) =
            _readResolver(resolver, threshold);
        PanelRecord storage record = _panels[panelHash];
        if (record.size == 0) {
            uint256 size = signers.length; // 1..16, validated by _readResolver
            record.size = uint8(size);
            for (uint256 i = 0; i < size; ++i) {
                record.isSigner[signers[i]] = true;
            }
        }
        // SS-02: an auditor sitting on the panel must leave a reachable quorum.
        _requireQuorumReachable(record, threshold, msg.sender, address(0));
        p.bountyFeeBps = uint16(bountyFeeBps); // <= 1500
        p.threshold = uint8(threshold); // <= 16
        p.treasury = treasury;
        p.resolver = resolver;
        p.identityRegistry = identityRegistry;
        p.feeRecipient = feeRecipient;
        p.panelHash = panelHash;
    }

    function _emitTerms(uint256 positionId, Position storage p) private {
        emit PositionTermsSnapshotted(
            positionId,
            p.treasury,
            p.resolver,
            p.identityRegistry,
            p.feeRecipient,
            p.threshold,
            p.bountyFeeBps,
            p.panelHash
        );
    }

    /// @dev SS-02. Seats whose signer is the auditor or the challenger can never be counted
    ///      (`ConflictedSigner` in `_checkSeat`); at least `threshold` other seats must exist.
    function _requireQuorumReachable(PanelRecord storage record, uint256 threshold, address auditor, address other)
        private
        view
    {
        uint256 usable = record.size;
        if (record.isSigner[auditor]) --usable;
        if (other != address(0) && other != auditor && record.isSigner[other]) --usable;
        if (usable < threshold) revert ConflictedSigner(msg.sender);
    }

    function _termsHash(
        address treasury_,
        address resolver,
        address identityRegistry,
        address feeRecipient,
        uint256 threshold,
        uint256 feeBps,
        bytes32 panelHash,
        uint256 period
    ) private pure returns (bytes32) {
        bytes32 payees = keccak256(abi.encode(treasury_, resolver, identityRegistry, feeRecipient));
        return keccak256(abi.encode(payees, threshold, feeBps, panelHash, period));
    }

    /// @dev Checks every supplied signature, then the count. `panelIndex` strictly ascending means
    ///      no seat signs twice and at most M (<= 16) entries are processed, which also bounds
    ///      `controllers` (two entries per counted seat, SS-03).
    function _verifyVerdict(
        uint256 positionId,
        bytes32 digest,
        address[] calldata panelSigners,
        uint256[] calldata panelAgentIds,
        VerdictSignature[] calldata signatures
    ) private view {
        address[] memory controllers = new address[](2 * panelSigners.length);
        uint256 previous;
        for (uint256 i = 0; i < signatures.length; ++i) {
            uint256 index = signatures[i].panelIndex;
            if (index >= panelSigners.length) revert PanelIndexOutOfBounds(index);
            if (i != 0 && index <= previous) revert SignersNotAscending();
            previous = index;
            _checkSeat(
                positionId, digest, panelSigners[index], panelAgentIds[index], signatures[i].signature, controllers, i
            );
        }
        uint256 threshold = _positions[positionId].threshold;
        if (signatures.length < threshold) revert ThresholdNotMet(signatures.length, threshold);
    }

    /// @dev One seat: not a party, a current authority of its ERC-8004 agent, the agent not
    ///      controlled by a party nor by the controller of a seat already counted, and a valid
    ///      ECDSA or ERC-1271 signature.
    function _checkSeat(
        uint256 positionId,
        bytes32 digest,
        address signer,
        uint256 agentId,
        bytes calldata signature,
        address[] memory controllers,
        uint256 slot
    ) private view {
        if (_isParty(positionId, signer)) revert ConflictedSigner(signer);
        IERC8004Identity identity = IERC8004Identity(_positions[positionId].identityRegistry);
        address agentOwner = identity.ownerOf(agentId);
        address wallet = identity.getAgentWallet(agentId);
        if (signer != agentOwner && signer != wallet) revert SignerNotAgentAuthority(signer, agentId);
        if (_isParty(positionId, agentOwner) || _isParty(positionId, wallet)) revert ConflictedSigner(signer);
        if (_sharesController(controllers, slot, agentOwner, wallet)) revert ConflictedSigner(signer);
        if (!SignatureChecker.isValidSignatureNow(signer, digest, signature)) revert InvalidVerdictSignature(signer);
    }

    function _isParty(uint256 positionId, address account) private view returns (bool) {
        return account == _positions[positionId].auditor || account == _challenges[positionId].challenger;
    }

    /// @dev SS-03. True when `agentOwner` or a non-zero `wallet` already controls a counted seat;
    ///      otherwise records both for the seats that follow. At most 2 * 15 comparisons.
    function _sharesController(address[] memory controllers, uint256 slot, address agentOwner, address wallet)
        private
        pure
        returns (bool)
    {
        uint256 used = 2 * slot;
        for (uint256 j = 0; j < used; ++j) {
            address seen = controllers[j];
            if (seen == agentOwner || (wallet != address(0) && seen == wallet)) return true;
        }
        controllers[used] = agentOwner;
        controllers[used + 1] = wallet;
        return false;
    }

    /// @dev Take a position out of its pool and hand its accrued bounty back to the pool.
    function _leavePool(Position storage p) private returns (uint256 bounty) {
        BountyPool.Pool storage pool = _pools[p.commitHash][p.token];
        bounty = pool.pending(p.amount, p.rewardDebt);
        pool.exit(p.amount);
        pool.distribute(bounty);
    }

    /// @dev A challenge ended without a slash: clear it and resume the challenge window, moved
    ///      later by the time the challenge was live, and never shorter than `MIN_REOPENED_WINDOW`
    ///      from now. Without the floor a challenge committed in the window's last moment would
    ///      hand back almost no time, and whoever it kept out could not challenge at all.
    function _reopen(uint256 positionId, Position storage p, Challenge storage c) private returns (uint64 deadline) {
        deadline = p.challengeDeadline + (uint64(block.timestamp) - c.committedAt);
        uint64 earliest = uint64(block.timestamp + ModelHubSpec.MIN_REOPENED_WINDOW);
        if (deadline < earliest) deadline = earliest;
        p.challengeDeadline = deadline;
        p.state = PositionState.ACTIVE;
        delete _challenges[positionId];
    }

    /// @dev `whistleblower` is the challenger for `resolveDispute` and the account the panel named
    ///      for `resolveDisputeWithAward` (SS-04). The bond always returns to the challenger.
    function _slash(uint256 positionId, Position storage p, Challenge storage c, address whistleblower) private {
        address challenger = c.challenger;
        address token = p.token;
        uint256 bond = p.bond;
        (uint256 toWhistleblower, uint256 toTreasury, uint256 toDisputeFee) = ModelHubSpec.slashSplit(p.amount);
        uint256 bounty = _leavePool(p);
        p.state = PositionState.SLASHED;

        _credit(whistleblower, token, toWhistleblower);
        _credit(challenger, token, bond);
        _credit(p.treasury, token, toTreasury);
        _credit(p.feeRecipient, token, toDisputeFee);
        emit Slashed(positionId, challenger, toWhistleblower, toTreasury, toDisputeFee, bond, bounty);
        if (whistleblower != challenger) {
            emit WhistleblowerAwarded(positionId, whistleblower, challenger, toWhistleblower);
        }
    }

    function _reject(uint256 positionId, Position storage p, Challenge storage c) private {
        address challenger = c.challenger;
        (uint256 toTreasury, uint256 toDisputeFee) = ModelHubSpec.rejectedBondSplit(p.bond);
        uint64 deadline = _reopen(positionId, p, c);
        _credit(p.treasury, p.token, toTreasury);
        _credit(p.feeRecipient, p.token, toDisputeFee);
        emit ChallengeRejected(positionId, challenger, toTreasury, toDisputeFee, deadline);
    }
}
