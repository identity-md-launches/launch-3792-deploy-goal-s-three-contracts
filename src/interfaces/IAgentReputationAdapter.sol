// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IAgentReputationAdapter
/// @notice ABI of AgentReputationAdapter: ERC-8004 agents attest to, and publish benchmarks of,
///         ModelRegistry commits. Normative behaviour: docs/SPEC.md section 5.
/// @dev Ownerless and immutable. Constructor: `constructor(address modelRegistry_)`, which
///      does not check the address; `attest` and `submitBenchmark` call the registry first and
///      revert while it has no code. The identity and reputation
///      registries are supplied by the caller on every call: they are namespaces, and the adapter
///      makes no statement about which registry is canonical or trustworthy.
interface IAgentReputationAdapter {
    struct Attestation {
        address identityRegistry;
        uint256 agentId;
        address attester; // msg.sender, an authority of agentId at the time
        bytes32 commitHash;
        bytes32 schema; // caller-defined meaning of the claim
        bytes32 claimHash; // keccak256 of the off-chain claim document
        uint64 timestamp;
        string claimURI;
    }

    struct Benchmark {
        address identityRegistry;
        address reputationRegistry;
        uint256 agentId; // the benchmarking agent
        uint256 subjectAgentId; // the agent the feedback was given to
        address attester;
        bytes32 commitHash;
        int128 value;
        uint8 valueDecimals;
        uint64 feedbackIndex; // index of the adapter's feedback in the reputation registry
        uint64 timestamp;
        bytes32 resultHash;
        string benchmarkTag;
        string resultURI;
    }

    /// @dev One calldata struct, so the function fits the legacy code generator's stack.
    struct BenchmarkInput {
        address identityRegistry;
        address reputationRegistry;
        uint256 agentId; // the benchmarking agent; msg.sender must be its authority
        uint256 subjectAgentId; // the agent that receives the feedback
        bytes32 commitHash;
        int128 value;
        uint8 valueDecimals; // 0..18
        bytes32 resultHash; // keccak256 of the off-chain result document
        string benchmarkTag; // becomes tag2 of the feedback, 1..64 bytes
        string resultURI; // becomes feedbackURI, at most 256 bytes
    }

    event AttestationRecorded(
        uint256 indexed attestationId,
        bytes32 indexed commitHash,
        address indexed identityRegistry,
        uint256 agentId,
        address attester,
        bytes32 schema,
        bytes32 claimHash,
        string claimURI
    );
    /// @dev The result URI and hash are in `getBenchmark` and in the registry's own NewFeedback.
    event BenchmarkRecorded(
        uint256 indexed benchmarkId,
        bytes32 indexed commitHash,
        address indexed reputationRegistry,
        address identityRegistry,
        uint256 agentId,
        uint256 subjectAgentId,
        address attester,
        int128 value,
        uint8 valueDecimals,
        uint64 feedbackIndex,
        string benchmarkTag
    );

    /// @dev Kept for ABI stability; no longer raised (the registry is checked by its first use).
    error ModelRegistryInvalid();
    error CommitNotFound(bytes32 commitHash);
    error RegistryNotContract(address registry);
    error NamespaceMismatch(address identityRegistry, address reputationIdentityRegistry);
    error NotAgentAuthority(address identityRegistry, uint256 agentId, address account);
    error SelfBenchmark(uint256 agentId, uint256 subjectAgentId);
    error InvalidValueDecimals(uint8 valueDecimals);
    error InvalidURI();
    error InvalidTag();
    error FeedbackNotRecorded();
    error IndexOutOfBounds(uint256 index, uint256 length);

    /// @notice Record that agent `agentId` of `identityRegistry` makes a claim about `commitHash`.
    ///         `msg.sender` must be an authority of the agent.
    function attest(
        address identityRegistry,
        uint256 agentId,
        bytes32 commitHash,
        bytes32 schema,
        bytes32 claimHash,
        string calldata claimURI
    ) external returns (uint256 attestationId);

    /// @notice Record a benchmark result of `commitHash` produced by agent `agentId` and forward it
    ///         as ERC-8004 feedback about `subjectAgentId` with a real `giveFeedback` call on
    ///         `reputationRegistry`. `msg.sender` must be an authority of `agentId` and must not be
    ///         an authority of `subjectAgentId`, and the two agents must not have the same owner.
    function submitBenchmark(BenchmarkInput calldata input) external returns (uint256 benchmarkId, uint64 feedbackIndex);

    /// @notice The ModelRegistry this adapter is bound to for its whole life.
    function modelRegistry() external view returns (address);

    /// @notice Whether `account` is the owner, the approved address, an approved-for-all operator
    ///         or the verified agent wallet of `agentId` in `identityRegistry`.
    function isAgentAuthority(address identityRegistry, uint256 agentId, address account) external view returns (bool);

    function attestationCount() external view returns (uint256);

    function getAttestation(uint256 attestationId) external view returns (Attestation memory);

    function attestationCountOf(bytes32 commitHash) external view returns (uint256);

    function attestationIdAt(bytes32 commitHash, uint256 index) external view returns (uint256);

    function benchmarkCount() external view returns (uint256);

    function getBenchmark(uint256 benchmarkId) external view returns (Benchmark memory);

    function benchmarkCountOf(bytes32 commitHash) external view returns (uint256);

    function benchmarkIdAt(bytes32 commitHash, uint256 index) external view returns (uint256);
}
