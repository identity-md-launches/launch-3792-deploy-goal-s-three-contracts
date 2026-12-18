// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ISecurityStaking
/// @notice ABI of SecurityStaking: auditors stake supported stablecoins on ModelRegistry commits,
///         earn bounties, and can be slashed by a commit-reveal challenge that an N-of-M EIP-712
///         dispute oracle upholds. Normative behaviour: docs/SPEC.md section 4.
/// @dev Constructor: `constructor(address initialOwner, address initialTreasury, address modelRegistry_)`.
///      `initialOwner` and `initialTreasury` are launch-supplied and must be non-zero;
///      `initialTreasury` must not be the contract itself. `modelRegistry_` is not checked by the
///      constructor (in a launch it is deployed in the same transaction): its first use,
///      `commitExists`, reverts while it has no code. The contract is Ownable2Step (with renounceOwnership),
///      ReentrancyGuard, uses SafeERC20 and has the EIP-712 domain name "SecurityStaking",
///      version "1". The owner has exactly four bounded setters and can never freeze, delist,
///      ban, pause, or move a user's funds.
interface ISecurityStaking {
    // ------------------------------------------------------------------ types

    enum PositionState {
        NONE, // 0: no such position
        ACTIVE, // 1: staked, challengeable until challengeDeadline, then releasable
        CHALLENGE_COMMITTED, // 2: a challenger posted a bond and a commitment
        DISPUTED, // 3: the challenge was revealed and waits for the oracle
        RELEASED, // 4: terminal, stake and bounty credited to the auditor
        SLASHED, // 5: terminal, stake split 70/20/10
        TIMED_OUT // 6: terminal, the oracle did not answer in time, everyone refunded
    }

    /// @dev Everything below `state` is snapshotted when the position is opened and never changes.
    struct Position {
        address auditor;
        address token;
        bytes32 commitHash;
        uint256 amount; // stake, token units
        uint256 bond; // what a challenger must post, token units
        uint256 rewardDebt; // bounty accumulator checkpoint
        uint64 openedAt;
        uint64 challengeDeadline; // moves later by the time spent in failed challenges, at least a day ahead after one
        uint32 challengeRound; // number of challenges committed so far
        PositionState state;
        uint16 bountyFeeBps;
        uint8 threshold; // N
        address treasury;
        address resolver;
        address identityRegistry;
        address feeRecipient;
        bytes32 panelHash; // keccak256(abi.encode(identityRegistry, signers, agentIds))
    }

    /// @dev The challenge of the current round. Zeroed when a challenge ends without a slash.
    struct Challenge {
        address challenger;
        bytes32 commitment;
        bytes32 evidenceHash; // zero until revealed
        uint64 committedAt;
        uint64 revealDeadline; // committedAt + REVEAL_WINDOW
        uint64 oracleDeadline; // reveal time + ORACLE_TIMEOUT, zero until revealed
    }

    /// @dev One panel member's verdict signature. `panelIndex` indexes the snapshotted panel.
    struct VerdictSignature {
        uint256 panelIndex;
        bytes signature;
    }

    // ----------------------------------------------------------------- events

    event Staked(
        uint256 indexed positionId,
        bytes32 indexed commitHash,
        address indexed auditor,
        address token,
        uint256 amount,
        uint256 bond,
        uint64 challengeDeadline
    );
    event PositionTermsSnapshotted(
        uint256 indexed positionId,
        address treasury,
        address resolver,
        address identityRegistry,
        address feeRecipient,
        uint8 threshold,
        uint16 bountyFeeBps,
        bytes32 panelHash
    );
    event BountyFunded(bytes32 indexed commitHash, address indexed token, address indexed sponsor, uint256 amount);
    event ChallengeCommitted(
        uint256 indexed positionId,
        address indexed challenger,
        uint32 challengeRound,
        bytes32 commitment,
        uint256 bond,
        uint64 revealDeadline
    );
    event ChallengeRevealed(
        uint256 indexed positionId,
        address indexed challenger,
        bytes32 evidenceHash,
        string evidenceURI,
        uint64 oracleDeadline
    );
    event ChallengeExpired(
        uint256 indexed positionId, address indexed challenger, uint256 bondToTreasury, uint64 challengeDeadline
    );
    event DisputeResolved(uint256 indexed positionId, bool upheld, uint256 signatures);
    event Slashed(
        uint256 indexed positionId,
        address indexed challenger,
        uint256 toWhistleblower,
        uint256 toTreasury,
        uint256 toDisputeFee,
        uint256 bondRefunded,
        uint256 bountyReturned
    );
    event ChallengeRejected(
        uint256 indexed positionId,
        address indexed challenger,
        uint256 bondToTreasury,
        uint256 bondToDisputeFee,
        uint64 challengeDeadline
    );
    event OracleTimedOut(
        uint256 indexed positionId, uint256 stakeRefunded, uint256 bondRefunded, uint256 bountyReturned
    );
    event Released(
        uint256 indexed positionId, address indexed auditor, uint256 stake, uint256 bountyNet, uint256 bountyFee
    );
    event Withdrawn(address indexed account, address indexed token, uint256 amount);
    /// @notice SS-04: an upheld verdict named `whistleblower` as the receiver of the 70% share.
    ///         Emitted after `Slashed`, only by `resolveDisputeWithAward`.
    event WhistleblowerAwarded(
        uint256 indexed positionId, address indexed whistleblower, address indexed challenger, uint256 amount
    );
    /// @notice SS-04: `claimant` timestamped a hidden evidence commitment against a live challenge.
    event PriorityClaimed(
        uint256 indexed positionId, uint32 indexed challengeRound, address indexed claimant, bytes32 commitment
    );
    event TreasurySet(address indexed previousTreasury, address indexed newTreasury);
    event StablecoinAdded(address indexed token, uint8 decimals);
    event DisputeResolverSet(address indexed resolver, uint256 threshold);
    event EconomicParamsTuned(uint256 minStake, uint256 challengePeriod, uint256 bountyFeeBps);

    // ----------------------------------------------------------------- errors

    error ZeroAddress();
    /// @dev Kept for ABI stability; no longer raised (the registry is checked by its first use).
    error ModelRegistryInvalid();
    error CommitNotFound(bytes32 commitHash);
    error UnsupportedToken(address token);
    error TokenAlreadySupported(address token);
    error TokenDecimalsOutOfRange(uint8 decimals);
    error TooManyStablecoins();
    error StakeBelowMinimum(uint256 amount, uint256 minimum);
    error ZeroAmount();
    error TransferAmountMismatch(uint256 expected, uint256 received);
    error ResolverNotSet();
    error ResolverInvalid();
    error PanelSizeOutOfRange(uint256 size);
    error PanelInvalid();
    error ThresholdOutOfRange(uint256 threshold, uint256 panelSize);
    error MinStakeOutOfRange(uint256 minStake);
    error ChallengePeriodOutOfRange(uint256 challengePeriod);
    error FeeTooHigh(uint256 feeBps);
    error PositionNotFound(uint256 positionId);
    error WrongState(uint256 positionId, PositionState state);
    error NotAuditor(address account);
    error AuditorCannotChallenge();
    error ChallengeWindowClosed(uint64 challengeDeadline);
    error ChallengeWindowOpen(uint64 challengeDeadline);
    error EmptyCommitment();
    error NotChallenger(address account);
    error RevealTooEarly();
    error RevealWindowClosed(uint64 revealDeadline);
    error RevealWindowOpen(uint64 revealDeadline);
    error CommitmentMismatch();
    error EmptyEvidence();
    error InvalidEvidenceURI();
    error OracleDeadlinePassed(uint64 oracleDeadline);
    error OracleDeadlineNotPassed(uint64 oracleDeadline);
    error PanelMismatch();
    error PanelIndexOutOfBounds(uint256 panelIndex);
    error SignersNotAscending();
    error ConflictedSigner(address signer);
    error SignerNotAgentAuthority(address signer, uint256 agentId);
    error InvalidVerdictSignature(address signer);
    error ThresholdNotMet(uint256 signatures, uint256 threshold);
    error NothingToWithdraw();
    /// @notice SS-01: `stakeWithTerms` found terms other than the ones the staker pinned.
    error TermsChanged(bytes32 expectedTermsHash, bytes32 actualTermsHash);
    /// @notice `commitChallengeInRound` would open round `actualRound`, not the pinned one.
    error ChallengeRoundChanged(uint32 expectedRound, uint32 actualRound);
    /// @notice A treasury or named whistleblower may not be this contract: a credit to it could
    ///         only be paid to itself, which would leave the tokens here with no owner.
    error PayeeIsThisContract();

    // ------------------------------------------------------- auditors, sponsors

    /// @notice Open a position: stake `amount` of a supported stablecoin on an existing commit.
    function stake(bytes32 commitHash, address token, uint256 amount) external returns (uint256 positionId);

    /// @notice `stake`, reverting with `TermsChanged` unless the terms the position snapshots hash
    ///         to `expectedTermsHash`, read from `currentTermsHash()` after reviewing the panel
    ///         (SS-01). Front ends and integrations SHOULD stake through this function.
    function stakeWithTerms(bytes32 commitHash, address token, uint256 amount, bytes32 expectedTermsHash)
        external
        returns (uint256 positionId);

    /// @notice Add `amount` of `token` to the bounty of `commitHash`. Not refundable. While the
    ///         pool has no live stake the bounty waits for its next staker, so the call then
    ///         reverts like `stake` (`ResolverNotSet`, `ResolverInvalid`, `PanelSizeOutOfRange`,
    ///         `PanelInvalid`, `ThresholdOutOfRange`) unless a stake could be opened.
    function fundBounty(bytes32 commitHash, address token, uint256 amount) external;

    /// @notice Auditor only, once the challenge window has closed with the position ACTIVE.
    function release(uint256 positionId) external;

    // ------------------------------------------------------------- challenges

    /// @notice Post the bond and a commitment to evidence against an ACTIVE position.
    function commitChallenge(uint256 positionId, bytes32 commitment) external;

    /// @notice `commitChallenge`, reverting with `ChallengeRoundChanged` before the bond is taken
    ///         unless the challenge opens round `round`: `getPosition(positionId).challengeRound + 1`
    ///         as read together with `computeCommitment`. A commitment only opens in the round it
    ///         was computed for, so challengers SHOULD commit through this function.
    function commitChallengeInRound(uint256 positionId, bytes32 commitment, uint32 round) external;

    /// @notice Challenger only. Open the commitment; the dispute then waits for the oracle.
    function revealChallenge(uint256 positionId, bytes32 evidenceHash, bytes32 salt, string calldata evidenceURI)
        external;

    /// @notice Anyone, after the reveal window closed without a reveal.
    function expireChallenge(uint256 positionId) external;

    /// @notice Anyone, with at least N valid verdict signatures of the snapshotted panel.
    function resolveDispute(
        uint256 positionId,
        bool upheld,
        address[] calldata panelSigners,
        uint256[] calldata panelAgentIds,
        VerdictSignature[] calldata signatures
    ) external;

    /// @notice Anyone, with at least N valid `DisputeAward` signatures of the snapshotted panel:
    ///         an upheld verdict whose 70% whistleblower share is credited to `whistleblower`,
    ///         the account the panel found to be the origin of the evidence, instead of to the
    ///         on-chain challenger. The challenger gets its bond back and nothing else (SS-04).
    /// @dev `whistleblower` must be non-zero, not this contract, and neither the auditor nor a seat signer of the
    ///      snapshotted panel. All seat rules of `resolveDispute` apply.
    function resolveDisputeWithAward(
        uint256 positionId,
        address whistleblower,
        address[] calldata panelSigners,
        uint256[] calldata panelAgentIds,
        VerdictSignature[] calldata signatures
    ) external;

    /// @notice Anyone but the auditor and the challenger, while a challenge is committed or
    ///         disputed: publish a hidden evidence commitment for the panel to weigh when it
    ///         names the whistleblower. Moves no funds and writes no storage (SS-04).
    function claimPriority(uint256 positionId, bytes32 commitment) external;

    /// @notice Anyone, after the oracle deadline passed without a verdict.
    function exitOracleTimeout(uint256 positionId) external;

    // ------------------------------------------------------------------ funds

    /// @notice Pay out everything credited to `msg.sender` in `token`.
    function withdraw(address token) external returns (uint256 amount);

    /// @notice Anyone: pay out everything credited to `account` in `token`, to `account` itself.
    ///         Lets a credited contract that cannot call `withdraw` be paid (SS-07).
    function withdrawFor(address account, address token) external returns (uint256 amount);

    // ------------------------------------------------------------------ owner

    function setTreasury(address newTreasury) external;

    /// @notice Append-only: a supported stablecoin can never be removed.
    function addSupportedStablecoin(address token) external;

    function setDisputeResolver(address resolver, uint256 threshold) external;

    function tuneEconomicParams(uint256 newMinStake, uint256 newChallengePeriod, uint256 newBountyFeeBps) external;

    // ------------------------------------------------------------------ views

    function modelRegistry() external view returns (address);

    function treasury() external view returns (address);

    function disputeResolver() external view returns (address);

    function disputeThreshold() external view returns (uint256);

    /// @notice Minimum stake in six-decimal units (10e6 = 10 whole stablecoins).
    function minStake() external view returns (uint256);

    function challengePeriod() external view returns (uint256);

    function bountyFeeBps() external view returns (uint256);

    function isSupportedStablecoin(address token) external view returns (bool);

    function stablecoinDecimals(address token) external view returns (uint8);

    function supportedStablecoinCount() external view returns (uint256);

    function supportedStablecoinAt(uint256 index) external view returns (address);

    /// @notice `minStake` converted to `token`'s own units.
    function minStakeFor(address token) external view returns (uint256);

    function positionCount() external view returns (uint256);

    function getPosition(uint256 positionId) external view returns (Position memory);

    function getChallenge(uint256 positionId) external view returns (Challenge memory);

    /// @notice Gross bounty accrued by a live position, before the bounty fee.
    function pendingBounty(uint256 positionId) external view returns (uint256);

    function totalStaked(bytes32 commitHash, address token) external view returns (uint256);

    function unallocatedBounty(bytes32 commitHash, address token) external view returns (uint256);

    function claimable(address account, address token) external view returns (uint256);

    /// @notice Every unit of `token` the contract owes to anyone: live stakes, live bonds,
    ///         undistributed bounties and unclaimed credits. Never exceeds the token balance.
    function totalAccounted(address token) external view returns (uint256);

    function DOMAIN_SEPARATOR() external view returns (bytes32);

    /// @notice The EIP-712 digest a panel member signs for the position's current dispute.
    function hashVerdict(uint256 positionId, bool upheld) external view returns (bytes32);

    /// @notice The EIP-712 `DisputeAward` digest a panel member signs to uphold the position's
    ///         current dispute and name `whistleblower` as the receiver of the 70% share.
    function hashAward(uint256 positionId, address whistleblower) external view returns (bytes32);

    /// @notice Hash of the terms a position opened now would snapshot: treasury, resolver, identity
    ///         registry, fee recipient, threshold, bounty fee, panel hash and challenge period.
    ///         Reverts like `stake` while the resolver is unset or unusable (SS-01).
    function currentTermsHash() external view returns (bytes32);

    /// @notice The commitment `challenger` must post to later reveal `evidenceHash` with `salt`
    ///         in the position's next challenge round.
    function computeCommitment(uint256 positionId, address challenger, bytes32 evidenceHash, bytes32 salt)
        external
        view
        returns (bytes32);
}
