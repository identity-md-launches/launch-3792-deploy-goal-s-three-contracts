// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

import {IAgentReputationAdapter} from "./interfaces/IAgentReputationAdapter.sol";
import {IModelRegistry} from "./interfaces/IModelRegistry.sol";
import {IERC8004Identity} from "./interfaces/IERC8004Identity.sol";
import {IERC8004Reputation} from "./interfaces/IERC8004Reputation.sol";
import {ModelHubSpec} from "./interfaces/ModelHubSpec.sol";

/// @title AgentReputationAdapter
/// @notice Ownerless, immutable bridge letting ERC-8004 agents attest to, and benchmark, commits of
///         a bound ModelRegistry. Normative behaviour: docs/SPEC.md section 5.
contract AgentReputationAdapter is IAgentReputationAdapter, ReentrancyGuard {
    address public immutable modelRegistry;

    Attestation[] private _attestations;
    Benchmark[] private _benchmarks;

    mapping(bytes32 => uint256[]) private _attestationIdsByCommit;
    mapping(bytes32 => uint256[]) private _benchmarkIdsByCommit;

    constructor(address modelRegistry_) {
        modelRegistry = modelRegistry_;
    }

    // ------------------------------------------------------------- mutating

    function attest(
        address identityRegistry,
        uint256 agentId,
        bytes32 commitHash,
        bytes32 schema,
        bytes32 claimHash,
        string calldata claimURI
    ) external nonReentrant returns (uint256 attestationId) {
        if (identityRegistry.code.length == 0) revert RegistryNotContract(identityRegistry);
        if (!IModelRegistry(modelRegistry).commitExists(commitHash)) revert CommitNotFound(commitHash);
        if (bytes(claimURI).length > ModelHubSpec.MAX_ADAPTER_URI_LENGTH) revert InvalidURI();
        if (!isAgentAuthority(identityRegistry, agentId, msg.sender)) {
            revert NotAgentAuthority(identityRegistry, agentId, msg.sender);
        }

        attestationId = _attestations.length;
        _attestations.push(
            Attestation({
                identityRegistry: identityRegistry,
                agentId: agentId,
                attester: msg.sender,
                commitHash: commitHash,
                schema: schema,
                claimHash: claimHash,
                timestamp: uint64(block.timestamp),
                claimURI: claimURI
            })
        );
        _attestationIdsByCommit[commitHash].push(attestationId);

        emit AttestationRecorded(
            attestationId, commitHash, identityRegistry, agentId, msg.sender, schema, claimHash, claimURI
        );
    }

    function submitBenchmark(BenchmarkInput calldata input)
        external
        nonReentrant
        returns (uint256 benchmarkId, uint64 feedbackIndex)
    {
        if (input.identityRegistry.code.length == 0) revert RegistryNotContract(input.identityRegistry);
        if (input.reputationRegistry.code.length == 0) revert RegistryNotContract(input.reputationRegistry);
        if (!IModelRegistry(modelRegistry).commitExists(input.commitHash)) revert CommitNotFound(input.commitHash);

        uint256 tagLen = bytes(input.benchmarkTag).length;
        if (tagLen == 0 || tagLen > ModelHubSpec.MAX_BENCHMARK_TAG_LENGTH) revert InvalidTag();
        if (bytes(input.resultURI).length > ModelHubSpec.MAX_ADAPTER_URI_LENGTH) revert InvalidURI();
        if (input.valueDecimals > ModelHubSpec.MAX_VALUE_DECIMALS) revert InvalidValueDecimals(input.valueDecimals);

        address repIdentity = IERC8004Reputation(input.reputationRegistry).getIdentityRegistry();
        if (repIdentity != input.identityRegistry) revert NamespaceMismatch(input.identityRegistry, repIdentity);

        if (!isAgentAuthority(input.identityRegistry, input.agentId, msg.sender)) {
            revert NotAgentAuthority(input.identityRegistry, input.agentId, msg.sender);
        }
        if (
            input.agentId == input.subjectAgentId
                || isAgentAuthority(input.identityRegistry, input.subjectAgentId, msg.sender)
                || _sameOwner(input.identityRegistry, input.agentId, input.subjectAgentId)
        ) {
            revert SelfBenchmark(input.agentId, input.subjectAgentId);
        }

        feedbackIndex = _giveFeedback(input);

        benchmarkId = _benchmarks.length;
        _benchmarks.push(
            Benchmark({
                identityRegistry: input.identityRegistry,
                reputationRegistry: input.reputationRegistry,
                agentId: input.agentId,
                subjectAgentId: input.subjectAgentId,
                attester: msg.sender,
                commitHash: input.commitHash,
                value: input.value,
                valueDecimals: input.valueDecimals,
                feedbackIndex: feedbackIndex,
                timestamp: uint64(block.timestamp),
                resultHash: input.resultHash,
                benchmarkTag: input.benchmarkTag,
                resultURI: input.resultURI
            })
        );
        _benchmarkIdsByCommit[input.commitHash].push(benchmarkId);

        emit BenchmarkRecorded(
            benchmarkId,
            input.commitHash,
            input.reputationRegistry,
            input.identityRegistry,
            input.agentId,
            input.subjectAgentId,
            msg.sender,
            input.value,
            input.valueDecimals,
            feedbackIndex,
            input.benchmarkTag
        );
    }

    function _giveFeedback(BenchmarkInput calldata input) private returns (uint64 feedbackIndex) {
        IERC8004Reputation reputation = IERC8004Reputation(input.reputationRegistry);
        uint64 before = reputation.getLastIndex(input.subjectAgentId, address(this));
        reputation.giveFeedback(
            input.subjectAgentId,
            input.value,
            input.valueDecimals,
            ModelHubSpec.BENCHMARK_TAG1,
            input.benchmarkTag,
            _commitHashEndpoint(input.commitHash),
            input.resultURI,
            input.resultHash
        );
        feedbackIndex = reputation.getLastIndex(input.subjectAgentId, address(this));
        if (feedbackIndex != before + 1) revert FeedbackNotRecorded();
    }

    /// @dev A delegate of one agent is not an authority of its owner's other agents, so the
    ///      caller's authority over the subject alone would let an owner rate its own agent
    ///      through an operator approved on the benchmarking agent only.
    function _sameOwner(address identityRegistry, uint256 agentId, uint256 subjectAgentId) private view returns (bool) {
        IERC721 identity = IERC721(identityRegistry);
        return identity.ownerOf(agentId) == identity.ownerOf(subjectAgentId);
    }

    function _commitHashEndpoint(bytes32 commitHash) private pure returns (string memory) {
        return Strings.toHexString(uint256(commitHash), 32);
    }

    // ---------------------------------------------------------------- views

    function isAgentAuthority(address identityRegistry, uint256 agentId, address account) public view returns (bool) {
        if (account == address(0)) return false;
        IERC721 identity = IERC721(identityRegistry);
        address owner = identity.ownerOf(agentId);
        if (account == owner) return true;
        if (identity.getApproved(agentId) == account) return true;
        if (identity.isApprovedForAll(owner, account)) return true;
        if (IERC8004Identity(identityRegistry).getAgentWallet(agentId) == account) return true;
        return false;
    }

    function attestationCount() external view returns (uint256) {
        return _attestations.length;
    }

    function getAttestation(uint256 attestationId) external view returns (Attestation memory) {
        if (attestationId >= _attestations.length) revert IndexOutOfBounds(attestationId, _attestations.length);
        return _attestations[attestationId];
    }

    function attestationCountOf(bytes32 commitHash) external view returns (uint256) {
        return _attestationIdsByCommit[commitHash].length;
    }

    function attestationIdAt(bytes32 commitHash, uint256 index) external view returns (uint256) {
        uint256[] storage ids = _attestationIdsByCommit[commitHash];
        if (index >= ids.length) revert IndexOutOfBounds(index, ids.length);
        return ids[index];
    }

    function benchmarkCount() external view returns (uint256) {
        return _benchmarks.length;
    }

    function getBenchmark(uint256 benchmarkId) external view returns (Benchmark memory) {
        if (benchmarkId >= _benchmarks.length) revert IndexOutOfBounds(benchmarkId, _benchmarks.length);
        return _benchmarks[benchmarkId];
    }

    function benchmarkCountOf(bytes32 commitHash) external view returns (uint256) {
        return _benchmarkIdsByCommit[commitHash].length;
    }

    function benchmarkIdAt(bytes32 commitHash, uint256 index) external view returns (uint256) {
        uint256[] storage ids = _benchmarkIdsByCommit[commitHash];
        if (index >= ids.length) revert IndexOutOfBounds(index, ids.length);
        return ids[index];
    }
}
