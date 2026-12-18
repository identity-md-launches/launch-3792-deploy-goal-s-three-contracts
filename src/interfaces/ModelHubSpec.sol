// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ModelHubSpec
/// @notice The constants, EIP-712 types and pure rules of docs/SPEC.md in executable form, so the
///         three contracts and their tests share one definition. Internal functions only: the
///         library is inlined and deploys nothing.
library ModelHubSpec {
    // ------------------------------------------------------------- registry

    uint256 internal constant MIN_SLUG_LENGTH = 3;
    uint256 internal constant MAX_SLUG_LENGTH = 96;
    uint256 internal constant MIN_CID_LENGTH = 1;
    uint256 internal constant MAX_CID_LENGTH = 128;
    uint256 internal constant MAX_CHANGELOG_URI_LENGTH = 256;
    uint64 internal constant INITIAL_ROLE_EPOCH = 1;

    string internal constant REGISTRY_NAME = "ModelRegistry";
    string internal constant REGISTRY_VERSION = "1";

    bytes32 internal constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    bytes32 internal constant PUSH_COMMIT_TYPEHASH = keccak256(
        "PushCommit(bytes32 repoId,bytes32 parentHash,string manifestCID,string changelogURI,address signer,uint256 nonce,uint256 deadline,uint64 roleEpoch)"
    );

    bytes32 internal constant MODEL_COMMIT_TYPEHASH = keccak256(
        "ModelCommit(uint256 chainId,address registry,bytes32 repoId,bytes32 parentHash,uint64 index,string manifestCID,string changelogURI)"
    );

    // -------------------------------------------------------------- staking

    string internal constant STAKING_NAME = "SecurityStaking";
    string internal constant STAKING_VERSION = "1";

    uint256 internal constant BPS = 10_000;
    uint256 internal constant SLASH_WHISTLEBLOWER_BPS = 7_000;
    uint256 internal constant SLASH_TREASURY_BPS = 2_000;
    uint256 internal constant SLASH_DISPUTE_FEE_BPS = 1_000;
    /// @dev Share of a rejected challenger's bond paid to the dispute fee recipient.
    uint256 internal constant REJECTED_BOND_DISPUTE_FEE_BPS = 1_000;
    /// @dev A challenger's bond, as a share of the challenged stake.
    uint256 internal constant CHALLENGE_BOND_BPS = 1_000;

    uint8 internal constant MIN_STAKE_DECIMALS = 6;
    uint8 internal constant MIN_TOKEN_DECIMALS = 6;
    uint8 internal constant MAX_TOKEN_DECIMALS = 18;
    uint256 internal constant MAX_STABLECOINS = 32;

    uint256 internal constant MIN_MIN_STAKE = 10e6;
    uint256 internal constant MAX_MIN_STAKE = 1_000_000e6;
    uint256 internal constant MIN_CHALLENGE_PERIOD = 1 days;
    uint256 internal constant MAX_CHALLENGE_PERIOD = 14 days;
    uint256 internal constant MAX_BOUNTY_FEE_BPS = 1_500;

    uint256 internal constant INITIAL_MIN_STAKE = 100e6;
    uint256 internal constant INITIAL_CHALLENGE_PERIOD = 7 days;
    uint256 internal constant INITIAL_BOUNTY_FEE_BPS = 500;

    uint256 internal constant REVEAL_WINDOW = 1 days;
    /// @dev The shortest challenge window a position has after a challenge ended without a slash.
    ///      Equal to the shortest challenge period the owner can set.
    uint256 internal constant MIN_REOPENED_WINDOW = 1 days;
    uint256 internal constant ORACLE_TIMEOUT = 14 days;
    uint256 internal constant MAX_PANEL_SIZE = 16;
    uint256 internal constant MAX_EVIDENCE_URI_LENGTH = 256;
    uint256 internal constant BOUNTY_PRECISION = 1e18;

    bytes32 internal constant DISPUTE_VERDICT_TYPEHASH = keccak256(
        "DisputeVerdict(uint256 positionId,bytes32 commitHash,address auditor,address challenger,bytes32 evidenceHash,uint32 challengeRound,bool upheld,bytes32 panelHash)"
    );

    /// @dev An upheld verdict that also names who receives the whistleblower share (SS-04).
    bytes32 internal constant DISPUTE_AWARD_TYPEHASH = keccak256(
        "DisputeAward(uint256 positionId,bytes32 commitHash,address auditor,address challenger,bytes32 evidenceHash,uint32 challengeRound,address whistleblower,bytes32 panelHash)"
    );

    bytes32 internal constant CHALLENGE_COMMITMENT_TYPEHASH = keccak256(
        "ChallengeCommitment(uint256 chainId,address staking,uint256 positionId,uint32 challengeRound,address challenger,bytes32 evidenceHash,bytes32 salt)"
    );

    // -------------------------------------------------------------- adapter

    uint256 internal constant MAX_ADAPTER_URI_LENGTH = 256;
    uint256 internal constant MAX_BENCHMARK_TAG_LENGTH = 64;
    uint8 internal constant MAX_VALUE_DECIMALS = 18;
    /// @dev `tag1` of every feedback the adapter gives; `tag2` is the caller's benchmark tag.
    string internal constant BENCHMARK_TAG1 = "model-benchmark";

    // ------------------------------------------------------- registry rules

    function repoId(string memory slug) internal pure returns (bytes32) {
        return keccak256(bytes(slug));
    }

    /// @notice 3..96 bytes of `a-z 0-9 - _ . /`, starting and ending with `a-z` or `0-9`.
    function isValidSlug(string memory slug) internal pure returns (bool) {
        bytes memory b = bytes(slug);
        uint256 len = b.length;
        if (len < MIN_SLUG_LENGTH || len > MAX_SLUG_LENGTH) return false;
        if (!_isAlphanumeric(b[0]) || !_isAlphanumeric(b[len - 1])) return false;
        for (uint256 i = 1; i + 1 < len; ++i) {
            bytes1 c = b[i];
            if (!_isAlphanumeric(c) && c != 0x2d && c != 0x5f && c != 0x2e && c != 0x2f) return false;
        }
        return true;
    }

    function isValidManifestCID(string memory manifestCID) internal pure returns (bool) {
        uint256 len = bytes(manifestCID).length;
        return len >= MIN_CID_LENGTH && len <= MAX_CID_LENGTH;
    }

    function isValidChangelogURI(string memory changelogURI) internal pure returns (bool) {
        return bytes(changelogURI).length <= MAX_CHANGELOG_URI_LENGTH;
    }

    /// @notice BASE takes no base repository; every other relation takes one.
    function relationAllowsBase(uint8 relation, bytes32 baseRepoId) internal pure returns (bool) {
        return relation == 0 ? baseRepoId == bytes32(0) : baseRepoId != bytes32(0);
    }

    function commitHash(
        uint256 chainId,
        address registry,
        bytes32 repoId_,
        bytes32 parentHash,
        uint64 index,
        string memory manifestCID,
        string memory changelogURI
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                MODEL_COMMIT_TYPEHASH,
                chainId,
                registry,
                repoId_,
                parentHash,
                index,
                keccak256(bytes(manifestCID)),
                keccak256(bytes(changelogURI))
            )
        );
    }

    function pushCommitStructHash(
        bytes32 repoId_,
        bytes32 parentHash,
        string memory manifestCID,
        string memory changelogURI,
        address signer,
        uint256 nonce,
        uint256 deadline,
        uint64 roleEpoch
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                PUSH_COMMIT_TYPEHASH,
                repoId_,
                parentHash,
                keccak256(bytes(manifestCID)),
                keccak256(bytes(changelogURI)),
                signer,
                nonce,
                deadline,
                roleEpoch
            )
        );
    }

    // -------------------------------------------------------------- EIP-712

    function domainSeparator(string memory name, string memory version, uint256 chainId, address verifyingContract)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256(bytes(version)), chainId, verifyingContract
            )
        );
    }

    function typedDataHash(bytes32 domainSeparator_, bytes32 structHash) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(hex"1901", domainSeparator_, structHash));
    }

    // -------------------------------------------------------- staking rules

    /// @notice `amount6`, an amount in six-decimal units, in the units of a token with `decimals`.
    function toTokenUnits(uint256 amount6, uint8 decimals) internal pure returns (uint256) {
        require(decimals >= MIN_TOKEN_DECIMALS && decimals <= MAX_TOKEN_DECIMALS, "decimals");
        return amount6 * 10 ** (decimals - MIN_STAKE_DECIMALS);
    }

    function isValidMinStake(uint256 minStake) internal pure returns (bool) {
        return minStake >= MIN_MIN_STAKE && minStake <= MAX_MIN_STAKE;
    }

    function isValidChallengePeriod(uint256 challengePeriod) internal pure returns (bool) {
        return challengePeriod >= MIN_CHALLENGE_PERIOD && challengePeriod <= MAX_CHALLENGE_PERIOD;
    }

    function isValidBountyFee(uint256 feeBps) internal pure returns (bool) {
        return feeBps <= MAX_BOUNTY_FEE_BPS;
    }

    /// @notice N must be a strict majority of M, and M must fit the panel bound.
    function isValidThreshold(uint256 threshold, uint256 panelSize) internal pure returns (bool) {
        return panelSize >= 1 && panelSize <= MAX_PANEL_SIZE && threshold <= panelSize && threshold * 2 > panelSize;
    }

    function challengeBond(uint256 stakeAmount) internal pure returns (uint256) {
        return stakeAmount * CHALLENGE_BOND_BPS / BPS;
    }

    /// @notice 70% whistleblower, 20% treasury, and the dispute fee takes the remainder, so the
    ///         three parts always add up to `amount` and the fee is 10% up to rounding dust.
    function slashSplit(uint256 amount)
        internal
        pure
        returns (uint256 toWhistleblower, uint256 toTreasury, uint256 toDisputeFee)
    {
        toWhistleblower = amount * SLASH_WHISTLEBLOWER_BPS / BPS;
        toTreasury = amount * SLASH_TREASURY_BPS / BPS;
        toDisputeFee = amount - toWhistleblower - toTreasury;
    }

    /// @notice A rejected challenger's bond: 10% dispute fee, the remainder to the treasury.
    function rejectedBondSplit(uint256 bond) internal pure returns (uint256 toTreasury, uint256 toDisputeFee) {
        toDisputeFee = bond * REJECTED_BOND_DISPUTE_FEE_BPS / BPS;
        toTreasury = bond - toDisputeFee;
    }

    /// @notice The bounty fee on a released position's gross bounty.
    function bountyFee(uint256 grossBounty, uint256 feeBps) internal pure returns (uint256) {
        return grossBounty * feeBps / BPS;
    }

    function panelHash(address identityRegistry, address[] memory signers, uint256[] memory agentIds)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(identityRegistry, signers, agentIds));
    }

    /// @notice A panel is usable when it is within bounds, the arrays match, no signer is zero
    ///         and no signer or agent id repeats.
    function isValidPanel(address[] memory signers, uint256[] memory agentIds) internal pure returns (bool) {
        uint256 n = signers.length;
        if (n == 0 || n > MAX_PANEL_SIZE || agentIds.length != n) return false;
        for (uint256 i = 0; i < n; ++i) {
            if (signers[i] == address(0)) return false;
            for (uint256 j = 0; j < i; ++j) {
                if (signers[j] == signers[i] || agentIds[j] == agentIds[i]) return false;
            }
        }
        return true;
    }

    function challengeCommitment(
        uint256 chainId,
        address staking,
        uint256 positionId,
        uint32 challengeRound,
        address challenger,
        bytes32 evidenceHash,
        bytes32 salt
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                CHALLENGE_COMMITMENT_TYPEHASH,
                chainId,
                staking,
                positionId,
                challengeRound,
                challenger,
                evidenceHash,
                salt
            )
        );
    }

    function awardStructHash(
        uint256 positionId,
        bytes32 commitHash_,
        address auditor,
        address challenger,
        bytes32 evidenceHash,
        uint32 challengeRound,
        address whistleblower,
        bytes32 panelHash_
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                DISPUTE_AWARD_TYPEHASH,
                positionId,
                commitHash_,
                auditor,
                challenger,
                evidenceHash,
                challengeRound,
                whistleblower,
                panelHash_
            )
        );
    }

    function verdictStructHash(
        uint256 positionId,
        bytes32 commitHash_,
        address auditor,
        address challenger,
        bytes32 evidenceHash,
        uint32 challengeRound,
        bool upheld,
        bytes32 panelHash_
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                DISPUTE_VERDICT_TYPEHASH,
                positionId,
                commitHash_,
                auditor,
                challenger,
                evidenceHash,
                challengeRound,
                upheld,
                panelHash_
            )
        );
    }

    function _isAlphanumeric(bytes1 c) private pure returns (bool) {
        return (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39);
    }
}
