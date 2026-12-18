// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ModelRegistry} from "../../../src/ModelRegistry.sol";
import {AgentReputationAdapter} from "../../../src/AgentReputationAdapter.sol";
import {IAgentReputationAdapter} from "../../../src/interfaces/IAgentReputationAdapter.sol";
import {MockERC8004Identity} from "../../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../../mocks/MockERC8004Reputation.sol";
import {HubHandlerBase} from "./HubHandlerBase.sol";

/// @notice Drives AgentReputationAdapter: attestations and benchmarks by ERC-8004 agent
///         authorities whose authority changes under them (approvals, operators, transfers), plus
///         the unauthenticated and malformed variants. The ghost models agent authority on its own
///         and keeps an independent copy of every record.
contract HubAdapterHandler is HubHandlerBase {
    AgentReputationAdapter public immutable adapter;
    MockERC8004Identity public immutable identity;
    MockERC8004Identity public immutable otherIdentity;
    MockERC8004Reputation public immutable reputation;
    MockERC8004Reputation public immutable otherReputation;

    uint256[] private _agents;
    mapping(uint256 => bool) private _agentExists;
    mapping(uint256 => address) private _agentOwner;
    mapping(uint256 => address) private _approved;
    mapping(uint256 => address) private _agentWallet;
    mapping(address => mapping(address => bool)) private _operator;

    struct GAttestation {
        uint256 agentId;
        address attester;
        bytes32 commitHash;
        bytes32 schema;
        bytes32 claimHash;
        uint64 timestamp;
        bytes32 uriHash;
    }

    struct GBenchmark {
        uint256 agentId;
        uint256 subjectAgentId;
        address attester;
        bytes32 commitHash;
        int128 value;
        uint8 valueDecimals;
        uint64 feedbackIndex;
        uint64 timestamp;
        bytes32 tagHash;
    }

    GAttestation[] private _attestations;
    GBenchmark[] private _benchmarks;
    mapping(bytes32 => uint256[]) private _attestationsOf;
    mapping(bytes32 => uint256[]) private _benchmarksOf;
    bytes32[] private _touchedCommits;
    mapping(bytes32 => bool) private _touched;
    mapping(uint256 => uint64) private _feedbackCount;

    constructor(ModelRegistry registry_, MockERC8004Identity identity_) HubHandlerBase(registry_) {
        identity = identity_;
        adapter = new AgentReputationAdapter(address(registry_));
        otherIdentity = new MockERC8004Identity();
        reputation = new MockERC8004Reputation(address(identity_));
        otherReputation = new MockERC8004Reputation(address(otherIdentity));
        _declare("attest");
        _declare("submitBenchmark");
        _declare("identity.approve");
        _declare("identity.setApprovalForAll");
        _declare("identity.transferFrom");
        _declare("identity.transferFrom.byCaller");
        for (uint256 i = 0; i < ACTORS; ++i) {
            vm.prank(actor(i));
            uint256 agentId = identity_.register();
            _agents.push(agentId);
            _agentExists[agentId] = true;
            _agentOwner[agentId] = actor(i);
            _agentWallet[agentId] = actor(i);
        }
    }

    function selectors() external pure returns (bytes4[] memory s) {
        s = new bytes4[](3);
        s[0] = this.attest.selector;
        s[1] = this.submitBenchmark.selector;
        s[2] = this.changeAuthority.selector;
    }

    function agentAt(uint256 i) external view returns (uint256) {
        return _agents[i % _agents.length];
    }

    function ghostAttestationCount() external view returns (uint256) {
        return _attestations.length;
    }

    function ghostBenchmarkCount() external view returns (uint256) {
        return _benchmarks.length;
    }

    /// @notice The ghost's own ERC-8004 authority rule: owner, approved, operator or agent wallet.
    function isAuthority(uint256 agentId, address who) public view returns (bool) {
        if (!_agentExists[agentId] || who == address(0)) return false;
        address owner = _agentOwner[agentId];
        return who == owner || _approved[agentId] == who || _operator[owner][who] || _agentWallet[agentId] == who;
    }

    // ------------------------------------------------------------ fuzz entry

    function attest(uint256 seed_) external {
        address caller = actor(_sub(seed_, 0));
        uint256 agentId = _agents[_sub(seed_, 1) % _agents.length];
        // Half of the time the caller is a real authority of the agent it speaks for.
        if (_sub(seed_, 2) % 2 == 0) caller = _agentOwner[agentId];
        if (_sub(seed_, 3) % 13 == 0) agentId = 1_000_000 + _sub(seed_, 3) % 7; // unregistered
        bytes32 commitHash = _sub(seed_, 4) % 9 == 0 ? keccak256(abi.encode("no-commit", seed_)) : _pickCommit(seed_);
        uint8 mode = uint8(_sub(seed_, 5) % 12); // 0 oversized URI, 1 identity registry without code
        doAttest(caller, agentId, commitHash, seed_, mode > 1 ? 2 : mode);
    }

    function submitBenchmark(uint256 seed_) external {
        address caller = actor(_sub(seed_, 0));
        uint256 agentId = _agents[_sub(seed_, 1) % _agents.length];
        if (_sub(seed_, 2) % 3 != 0) caller = _agentOwner[agentId];
        uint256 subject = _agents[_sub(seed_, 3) % _agents.length];
        bytes32 commitHash = _sub(seed_, 4) % 9 == 0 ? keccak256(abi.encode("no-commit", seed_)) : _pickCommit(seed_);
        uint8 mode = uint8(_sub(seed_, 5) % 16); // 0 empty tag, 1 too many decimals, 2 foreign namespace
        doBenchmark(caller, agentId, subject, commitHash, seed_, mode > 2 ? 3 : mode);
    }

    /// @notice Approve, set an operator, or transfer an agent, so authority moves between actors.
    function changeAuthority(uint256 seed_) external {
        uint256 agentId = _agents[_sub(seed_, 0) % _agents.length];
        address owner = _agentOwner[agentId];
        address other = actor(_sub(seed_, 1));
        uint256 kind = _sub(seed_, 2) % 4;
        if (kind == 0) {
            if (other == owner) other = address(0);
            vm.prank(owner);
            identity.approve(other, agentId);
            _approved[agentId] = other;
            _note("identity.approve", true, true);
        } else if (kind == 1) {
            if (other == owner) return;
            bool on = _sub(seed_, 3) % 2 == 0;
            vm.prank(owner);
            identity.setApprovalForAll(other, on);
            _operator[owner][other] = on;
            _note("identity.setApprovalForAll", true, true);
        } else if (kind == 2) {
            if (other == owner) return;
            vm.prank(owner);
            identity.transferFrom(owner, other, agentId);
            _agentOwner[agentId] = other;
            _approved[agentId] = address(0);
            _agentWallet[agentId] = address(0); // ERC-8004: a transfer clears the agent wallet
            _note("identity.transferFrom", true, true);
        } else {
            // A non-authority must not be able to move an agent: the model itself is under test.
            address thief = other;
            bool expected = thief == owner || _approved[agentId] == thief || _operator[owner][thief];
            bool ok;
            vm.prank(thief);
            try identity.transferFrom(owner, thief, agentId) {
                ok = true;
                _agentOwner[agentId] = thief;
                _approved[agentId] = address(0);
                if (thief != owner) _agentWallet[agentId] = address(0);
            } catch {}
            if (ok && thief == owner) _agentWallet[agentId] = address(0);
            _note("identity.transferFrom.byCaller", expected, ok);
        }
    }

    // --------------------------------------------------------------- directed

    /// @param mode 0 oversized URI, 1 identity registry without code, 2 well-formed.
    function doAttest(address caller, uint256 agentId, bytes32 commitHash, uint256 seed_, uint8 mode)
        public
        returns (uint256 id)
    {
        bytes32 schema = keccak256(abi.encode("schema", seed_ % 3));
        bytes32 claimHash = keccak256(abi.encode("claim", seed_));
        string memory uri =
            mode == 0 ? string(new bytes(257)) : string.concat("ipfs://claim/", vm.toString(seed_ % 997));
        address idRegistry = mode == 1 ? actor(3) : address(identity);
        bool expected = mode == 2 && registry.commitExists(commitHash) && isAuthority(agentId, caller);
        bool ok;
        vm.prank(caller);
        try adapter.attest(idRegistry, agentId, commitHash, schema, claimHash, uri) returns (uint256 attestationId) {
            ok = true;
            id = attestationId;
            if (id != _attestations.length) _violate("attest: id is not the next index");
            _attestations.push(
                GAttestation(
                    agentId, caller, commitHash, schema, claimHash, uint64(block.timestamp), keccak256(bytes(uri))
                )
            );
            _attestationsOf[commitHash].push(id);
            _touch(commitHash);
        } catch {}
        _note("attest", expected, ok);
    }

    /// @param mode 0 empty tag, 1 nineteen decimals, 2 reputation registry of another namespace, 3 well-formed.
    function doBenchmark(
        address caller,
        uint256 agentId,
        uint256 subject,
        bytes32 commitHash,
        uint256 seed_,
        uint8 mode
    ) public returns (uint256 id) {
        IAgentReputationAdapter.BenchmarkInput memory input;
        input.identityRegistry = address(identity);
        input.reputationRegistry = mode == 2 ? address(otherReputation) : address(reputation);
        input.agentId = agentId;
        input.subjectAgentId = subject;
        input.commitHash = commitHash;
        input.value = int128(int256(seed_ % 2_000_001)) - 1_000_000;
        input.valueDecimals = mode == 1 ? 19 : uint8(seed_ % 19);
        input.resultHash = keccak256(abi.encode("result", seed_));
        input.benchmarkTag = mode == 0 ? "" : string.concat("mmlu-", vm.toString(seed_ % 5));
        input.resultURI = string.concat("ipfs://result/", vm.toString(seed_ % 997));

        bool expected = mode == 3 && registry.commitExists(commitHash) && isAuthority(agentId, caller)
            && agentId != subject && !isAuthority(subject, caller);
        bool ok;
        vm.prank(caller);
        try adapter.submitBenchmark(input) returns (uint256 benchmarkId, uint64 feedbackIndex) {
            ok = true;
            id = benchmarkId;
            if (id != _benchmarks.length) _violate("submitBenchmark: id is not the next index");
            if (feedbackIndex != _feedbackCount[subject] + 1) _violate("submitBenchmark: feedback index skipped");
            _feedbackCount[subject] = feedbackIndex;
            _benchmarks.push(
                GBenchmark(
                    agentId,
                    subject,
                    caller,
                    commitHash,
                    input.value,
                    input.valueDecimals,
                    feedbackIndex,
                    uint64(block.timestamp),
                    keccak256(bytes(input.benchmarkTag))
                )
            );
            _benchmarksOf[commitHash].push(id);
            _touch(commitHash);
        } catch {}
        _note("submitBenchmark", expected, ok);
    }

    // ----------------------------------------------------------------- checks

    /// @notice Every stored attestation and benchmark is one the ghost saw an agent authority
    ///         submit for an existing commit, unchanged, in order; nothing else was ever recorded.
    function checkRecords() external view {
        uint256 n = _attestations.length;
        assertEq(adapter.attestationCount(), n, "attestationCount");
        for (uint256 i = 0; i < n; ++i) {
            IAgentReputationAdapter.Attestation memory a = adapter.getAttestation(i);
            GAttestation storage x = _attestations[i];
            assertEq(a.identityRegistry, address(identity), "attestation registry");
            assertEq(a.agentId, x.agentId, "attestation agent");
            assertEq(a.attester, x.attester, "attester is the authenticated caller");
            assertEq(a.commitHash, x.commitHash, "attestation commit");
            assertEq(a.schema, x.schema, "schema");
            assertEq(a.claimHash, x.claimHash, "claimHash");
            assertEq(a.timestamp, x.timestamp, "attestation timestamp");
            assertEq(keccak256(bytes(a.claimURI)), x.uriHash, "claimURI");
            assertTrue(registry.commitExists(a.commitHash), "attested commit exists");
        }
        uint256 m = _benchmarks.length;
        assertEq(adapter.benchmarkCount(), m, "benchmarkCount");
        for (uint256 i = 0; i < m; ++i) {
            _checkBenchmark(i);
        }
        for (uint256 i = 0; i < _agents.length; ++i) {
            assertEq(
                reputation.getLastIndex(_agents[i], address(adapter)),
                _feedbackCount[_agents[i]],
                "one ERC-8004 feedback per benchmark"
            );
            assertEq(
                otherReputation.getLastIndex(_agents[i], address(adapter)), 0, "no feedback in a foreign namespace"
            );
        }
    }

    function _checkBenchmark(uint256 i) private view {
        IAgentReputationAdapter.Benchmark memory b = adapter.getBenchmark(i);
        GBenchmark storage x = _benchmarks[i];
        assertEq(b.identityRegistry, address(identity), "benchmark identity registry");
        assertEq(b.reputationRegistry, address(reputation), "benchmark reputation registry");
        assertEq(b.agentId, x.agentId, "benchmark agent");
        assertEq(b.subjectAgentId, x.subjectAgentId, "benchmark subject");
        assertTrue(b.agentId != b.subjectAgentId, "no self-benchmark");
        assertEq(b.attester, x.attester, "benchmark attester is the authenticated caller");
        assertEq(b.commitHash, x.commitHash, "benchmark commit");
        assertEq(int256(b.value), int256(x.value), "value");
        assertEq(b.valueDecimals, x.valueDecimals, "valueDecimals");
        assertLe(b.valueDecimals, 18, "valueDecimals bound");
        assertEq(b.feedbackIndex, x.feedbackIndex, "feedbackIndex");
        assertEq(b.timestamp, x.timestamp, "benchmark timestamp");
        assertEq(keccak256(bytes(b.benchmarkTag)), x.tagHash, "benchmarkTag");
        assertTrue(registry.commitExists(b.commitHash), "benchmarked commit exists");
    }

    /// @notice The per-commit indexes are append-only and list exactly the ghost's ids.
    function checkIndexes() external view {
        uint256 total;
        uint256 totalBench;
        for (uint256 i = 0; i < _touchedCommits.length; ++i) {
            bytes32 commitHash = _touchedCommits[i];
            uint256[] storage ids = _attestationsOf[commitHash];
            assertEq(adapter.attestationCountOf(commitHash), ids.length, "attestationCountOf");
            for (uint256 j = 0; j < ids.length; ++j) {
                assertEq(adapter.attestationIdAt(commitHash, j), ids[j], "attestation index is append-only");
            }
            total += ids.length;
            uint256[] storage bids = _benchmarksOf[commitHash];
            assertEq(adapter.benchmarkCountOf(commitHash), bids.length, "benchmarkCountOf");
            for (uint256 j = 0; j < bids.length; ++j) {
                assertEq(adapter.benchmarkIdAt(commitHash, j), bids[j], "benchmark index is append-only");
            }
            totalBench += bids.length;
        }
        assertEq(total, _attestations.length, "every attestation is indexed once");
        assertEq(totalBench, _benchmarks.length, "every benchmark is indexed once");
    }

    /// @notice The contract's authority view agrees with the ghost's model for every actor and agent.
    function checkAuthority() external view {
        for (uint256 i = 0; i < _agents.length; ++i) {
            for (uint256 a = 0; a < ACTORS; ++a) {
                assertEq(
                    adapter.isAgentAuthority(address(identity), _agents[i], actor(a)),
                    isAuthority(_agents[i], actor(a)),
                    "agent authority"
                );
            }
        }
    }

    function _touch(bytes32 commitHash) private {
        if (!_touched[commitHash]) {
            _touched[commitHash] = true;
            _touchedCommits.push(commitHash);
        }
    }
}
