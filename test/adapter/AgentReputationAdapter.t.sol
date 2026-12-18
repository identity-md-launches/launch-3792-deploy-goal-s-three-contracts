// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {MockModelRegistry} from "../mocks/MockModelRegistry.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../mocks/MockERC8004Reputation.sol";
import {
    RevertingIdentityLookupReputation,
    WrongNamespaceReputation,
    SilentReputation,
    ReentrantReputation
} from "./AdapterMocks.sol";

contract AgentReputationAdapterTest is Test {
    AgentReputationAdapter internal adapter;
    MockModelRegistry internal registry;
    MockERC8004Identity internal identity;
    MockERC8004Reputation internal reputation;

    address internal owner = makeAddr("owner");
    address internal stranger = makeAddr("stranger");
    address internal operator = makeAddr("operator");
    address internal approved = makeAddr("approved");
    address internal wallet = makeAddr("wallet");

    bytes32 internal commitHash = keccak256("commit-1");
    bytes32 internal repoId = keccak256("repo-1");

    uint256 internal agentId;
    uint256 internal subjectAgentId;

    function setUp() public {
        registry = new MockModelRegistry();
        identity = new MockERC8004Identity();
        reputation = new MockERC8004Reputation(address(identity));
        adapter = new AgentReputationAdapter(address(registry));

        registry.setCommit(commitHash, repoId);

        vm.prank(owner);
        agentId = identity.register("ipfs://agent");
        vm.prank(stranger);
        subjectAgentId = identity.register("ipfs://subject");
    }

    // ------------------------------------------------------------ constructor

    /// @dev The launch rehearses constructors before the registry exists, so the constructor accepts
    ///      an address without code; nothing can be recorded through it, nor any feedback given.
    function test_RegistryWithoutCodeCanNeverRecordAnything() public {
        AgentReputationAdapter unbound = new AgentReputationAdapter(address(0xBEEF));
        assertEq(unbound.modelRegistry(), address(0xBEEF));

        vm.startPrank(owner);
        vm.expectRevert(bytes(""));
        unbound.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        vm.expectRevert(bytes(""));
        unbound.submitBenchmark(_input(agentId, subjectAgentId));
        vm.stopPrank();

        assertEq(unbound.attestationCount(), 0);
        assertEq(unbound.benchmarkCount(), 0);
        assertEq(reputation.getLastIndex(subjectAgentId, address(unbound)), 0);
    }

    function test_ConstructorStoresRegistry() public view {
        assertEq(adapter.modelRegistry(), address(registry));
    }

    // ------------------------------------------------------------------ attest

    function test_AttestByOwnerRecordsAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IAgentReputationAdapter.AttestationRecorded(
            0, commitHash, address(identity), agentId, owner, bytes32("schema"), bytes32("claim"), "ipfs://claim"
        );
        vm.prank(owner);
        uint256 id =
            adapter.attest(address(identity), agentId, commitHash, bytes32("schema"), bytes32("claim"), "ipfs://claim");

        assertEq(id, 0);
        assertEq(adapter.attestationCount(), 1);
        assertEq(adapter.attestationCountOf(commitHash), 1);
        assertEq(adapter.attestationIdAt(commitHash, 0), 0);

        IAgentReputationAdapter.Attestation memory a = adapter.getAttestation(0);
        assertEq(a.identityRegistry, address(identity));
        assertEq(a.agentId, agentId);
        assertEq(a.attester, owner);
        assertEq(a.commitHash, commitHash);
        assertEq(a.schema, bytes32("schema"));
        assertEq(a.claimHash, bytes32("claim"));
        assertEq(a.claimURI, "ipfs://claim");
        assertEq(a.timestamp, block.timestamp);
    }

    function test_AttestByApprovedAddressSucceeds() public {
        vm.prank(owner);
        identity.approve(approved, agentId);

        vm.prank(approved);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        assertEq(adapter.attestationCount(), 1);
    }

    function test_AttestByOperatorSucceeds() public {
        vm.prank(owner);
        identity.setApprovalForAll(operator, true);

        vm.prank(operator);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        assertEq(adapter.attestationCount(), 1);
    }

    function test_AttestByAgentWalletSucceeds() public {
        (address walletSigner, uint256 walletKey) = makeAddrAndKey("walletSigner");
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = identity.walletProofDigest(agentId, walletSigner, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(walletKey, digest);

        vm.prank(owner);
        identity.setAgentWallet(agentId, walletSigner, deadline, abi.encodePacked(r, s, v));

        assertTrue(adapter.isAgentAuthority(address(identity), agentId, walletSigner));
        assertTrue(adapter.isAgentAuthority(address(identity), agentId, owner));

        vm.prank(walletSigner);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        assertEq(adapter.attestationCount(), 1);
    }

    function test_AttestRevertsForForgedAuthority() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), agentId, stranger
            )
        );
        vm.prank(stranger);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
    }

    function test_AttestRevertsWhenRegistryNotContract() public {
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.RegistryNotContract.selector, address(0xDEAD)));
        vm.prank(owner);
        adapter.attest(address(0xDEAD), agentId, commitHash, bytes32(0), bytes32(0), "");
    }

    function test_AttestRevertsWhenCommitNotFound() public {
        bytes32 missing = keccak256("missing");
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.CommitNotFound.selector, missing));
        vm.prank(owner);
        adapter.attest(address(identity), agentId, missing, bytes32(0), bytes32(0), "");
    }

    function test_AttestRevertsWhenUriTooLong() public {
        string memory tooLong = _repeat("a", 257);
        vm.expectRevert(IAgentReputationAdapter.InvalidURI.selector);
        vm.prank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), tooLong);
    }

    function test_AttestAcceptsMaxLengthUri() public {
        string memory maxLen = _repeat("a", 256);
        vm.prank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), maxLen);
        assertEq(adapter.attestationCount(), 1);
    }

    function test_AttestRevertsForUnknownAgent() public {
        vm.expectRevert(); // MockERC8004Identity.ownerOf reverts for an unregistered token
        vm.prank(owner);
        adapter.attest(address(identity), 999, commitHash, bytes32(0), bytes32(0), "");
    }

    function test_AttestAuthorityMovesWithAgentTransfer() public {
        vm.prank(owner);
        identity.transferFrom(owner, stranger, agentId);

        // Old owner no longer has authority.
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), agentId, owner
            )
        );
        vm.prank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");

        // New owner does.
        vm.prank(stranger);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        assertEq(adapter.attestationCount(), 1);
    }

    function test_AttestRecordsAreAppendOnlyAndDuplicatesPreserved() public {
        vm.startPrank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32("s"), bytes32("c"), "ipfs://a");
        adapter.attest(address(identity), agentId, commitHash, bytes32("s"), bytes32("c"), "ipfs://a");
        vm.stopPrank();

        assertEq(adapter.attestationCount(), 2);
        assertEq(adapter.attestationCountOf(commitHash), 2);
        assertEq(adapter.attestationIdAt(commitHash, 0), 0);
        assertEq(adapter.attestationIdAt(commitHash, 1), 1);
    }

    function test_GetAttestationRevertsOutOfBounds() public {
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.IndexOutOfBounds.selector, 0, 0));
        adapter.getAttestation(0);
    }

    function test_AttestationIdAtRevertsOutOfBounds() public {
        vm.prank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.IndexOutOfBounds.selector, 1, 1));
        adapter.attestationIdAt(commitHash, 1);
    }

    function testFuzz_AttestUriBound(uint8 len) public {
        string memory uri = _repeat("x", len);
        vm.prank(owner);
        if (len > 256) {
            vm.expectRevert(IAgentReputationAdapter.InvalidURI.selector);
            adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), uri);
        } else {
            adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), uri);
            assertEq(adapter.attestationCount(), 1);
        }
    }

    // ------------------------------------------------------------ submitBenchmark

    function _input(uint256 agentId_, uint256 subjectAgentId_)
        internal
        view
        returns (IAgentReputationAdapter.BenchmarkInput memory)
    {
        return IAgentReputationAdapter.BenchmarkInput({
            identityRegistry: address(identity),
            reputationRegistry: address(reputation),
            agentId: agentId_,
            subjectAgentId: subjectAgentId_,
            commitHash: commitHash,
            value: int128(1234),
            valueDecimals: 4,
            resultHash: keccak256("result"),
            benchmarkTag: "mmlu",
            resultURI: "ipfs://result"
        });
    }

    function test_SubmitBenchmarkHappyPathGivesFeedback() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);

        vm.prank(owner);
        (uint256 benchmarkId, uint64 feedbackIndex) = adapter.submitBenchmark(input);

        assertEq(benchmarkId, 0);
        assertEq(feedbackIndex, 1);
        assertEq(reputation.getLastIndex(subjectAgentId, address(adapter)), 1);

        (int128 value, uint8 decimals, string memory tag1, string memory tag2,) =
            reputation.readFeedback(subjectAgentId, address(adapter), 1);
        assertEq(value, int128(1234));
        assertEq(decimals, 4);
        assertEq(tag1, "model-benchmark");
        assertEq(tag2, "mmlu");

        IAgentReputationAdapter.Benchmark memory b = adapter.getBenchmark(0);
        assertEq(b.identityRegistry, address(identity));
        assertEq(b.reputationRegistry, address(reputation));
        assertEq(b.agentId, agentId);
        assertEq(b.subjectAgentId, subjectAgentId);
        assertEq(b.attester, owner);
        assertEq(b.commitHash, commitHash);
        assertEq(b.feedbackIndex, 1);
        assertEq(adapter.benchmarkCount(), 1);
        assertEq(adapter.benchmarkCountOf(commitHash), 1);
        assertEq(adapter.benchmarkIdAt(commitHash, 0), 0);
    }

    function test_SubmitBenchmarkRevertsWhenIdentityRegistryNotContract() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.identityRegistry = address(0xDEAD);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.RegistryNotContract.selector, address(0xDEAD)));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsWhenReputationRegistryNotContract() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.reputationRegistry = address(0xDEAD);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.RegistryNotContract.selector, address(0xDEAD)));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsWhenCommitNotFound() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.commitHash = keccak256("missing");
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.CommitNotFound.selector, input.commitHash));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnEmptyTag() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.benchmarkTag = "";
        vm.expectRevert(IAgentReputationAdapter.InvalidTag.selector);
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnTooLongTag() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.benchmarkTag = _repeat("t", 65);
        vm.expectRevert(IAgentReputationAdapter.InvalidTag.selector);
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkAcceptsMaxLengthTag() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.benchmarkTag = _repeat("t", 64);
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnTooLongResultUri() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.resultURI = _repeat("u", 257);
        vm.expectRevert(IAgentReputationAdapter.InvalidURI.selector);
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnTooManyValueDecimals() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.valueDecimals = 19;
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.InvalidValueDecimals.selector, 19));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkAcceptsMaxValueDecimals() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.valueDecimals = 18;
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnNamespaceMismatch() public {
        MockERC8004Identity otherIdentity = new MockERC8004Identity();
        MockERC8004Reputation mismatched = new MockERC8004Reputation(address(otherIdentity));

        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.reputationRegistry = address(mismatched);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NamespaceMismatch.selector, address(identity), address(otherIdentity)
            )
        );
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnWrongCommitRegistryBinding() public {
        // The commit only exists in `registry`, not in a second, unbound ModelRegistry; the
        // adapter is immutably bound to the first, so a commit that is not in it is rejected
        // regardless of what any other registry believes.
        MockModelRegistry otherRegistry = new MockModelRegistry();
        bytes32 otherOnly = keccak256("other-only");
        otherRegistry.setCommit(otherOnly, repoId);

        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.commitHash = otherOnly;

        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.CommitNotFound.selector, otherOnly));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsWhenCallerNotAgentAuthority() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), agentId, stranger
            )
        );
        vm.prank(stranger);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnSelfBenchmarkSameAgent() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, agentId);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, agentId));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsWhenCallerAlsoControlsSubject() public {
        // owner is also approved-for-all on the subject agent, so it controls both sides.
        vm.prank(stranger);
        identity.setApprovalForAll(owner, true);

        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, subjectAgentId));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsWhenReputationRegistryLookupReverts() public {
        RevertingIdentityLookupReputation bad = new RevertingIdentityLookupReputation();
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.reputationRegistry = address(bad);

        vm.expectRevert();
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsOnWrongNamespaceRegistry() public {
        WrongNamespaceReputation wrong = new WrongNamespaceReputation(address(0x1234));
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.reputationRegistry = address(wrong);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NamespaceMismatch.selector, address(identity), address(0x1234)
            )
        );
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkRevertsWhenFeedbackNotRecorded() public {
        SilentReputation silent = new SilentReputation(address(identity));
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.reputationRegistry = address(silent);

        vm.expectRevert(IAgentReputationAdapter.FeedbackNotRecorded.selector);
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkBlocksReentrancy() public {
        ReentrantReputation reentrant = new ReentrantReputation(address(identity));
        reentrant.setTarget(address(adapter));

        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.reputationRegistry = address(reentrant);

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    function test_SubmitBenchmarkAppendOnlyMultipleBenchmarksSameCommit() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        vm.startPrank(owner);
        adapter.submitBenchmark(input);
        adapter.submitBenchmark(input);
        vm.stopPrank();

        assertEq(adapter.benchmarkCount(), 2);
        assertEq(adapter.benchmarkCountOf(commitHash), 2);
        assertEq(reputation.getLastIndex(subjectAgentId, address(adapter)), 2);
    }

    function test_GetBenchmarkRevertsOutOfBounds() public {
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.IndexOutOfBounds.selector, 0, 0));
        adapter.getBenchmark(0);
    }

    function test_BenchmarkIdAtRevertsOutOfBounds() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        vm.prank(owner);
        adapter.submitBenchmark(input);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.IndexOutOfBounds.selector, 1, 1));
        adapter.benchmarkIdAt(commitHash, 1);
    }

    function testFuzz_SubmitBenchmarkValueDecimalsBound(uint8 decimals) public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.valueDecimals = decimals;
        vm.prank(owner);
        if (decimals > 18) {
            vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.InvalidValueDecimals.selector, decimals));
            adapter.submitBenchmark(input);
        } else {
            adapter.submitBenchmark(input);
            assertEq(adapter.benchmarkCount(), 1);
        }
    }

    function testFuzz_SubmitBenchmarkTagLengthBound(uint8 len) public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.benchmarkTag = _repeat("t", len);
        vm.prank(owner);
        if (len == 0 || len > 64) {
            vm.expectRevert(IAgentReputationAdapter.InvalidTag.selector);
            adapter.submitBenchmark(input);
        } else {
            adapter.submitBenchmark(input);
            assertEq(adapter.benchmarkCount(), 1);
        }
    }

    function testFuzz_SubmitBenchmarkValueRoundtrips(int128 value) public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.value = value;
        vm.prank(owner);
        adapter.submitBenchmark(input);
        IAgentReputationAdapter.Benchmark memory b = adapter.getBenchmark(0);
        assertEq(b.value, value);
    }

    // ------------------------------------------------------------ isAgentAuthority

    function test_IsAgentAuthorityFalseForZeroAddress() public view {
        assertFalse(adapter.isAgentAuthority(address(identity), agentId, address(0)));
    }

    function test_IsAgentAuthorityFalseForUnrelatedAccount() public view {
        assertFalse(adapter.isAgentAuthority(address(identity), agentId, stranger));
    }

    function test_IsAgentAuthorityRevertsForUnknownAgent() public {
        vm.expectRevert();
        adapter.isAgentAuthority(address(identity), 999, owner);
    }

    // ------------------------------------------------------------------- utils

    function _repeat(string memory ch, uint256 n) internal pure returns (string memory out) {
        bytes memory c = bytes(ch);
        bytes memory buf = new bytes(n * c.length);
        for (uint256 i = 0; i < n; ++i) {
            for (uint256 j = 0; j < c.length; ++j) {
                buf[i * c.length + j] = c[j];
            }
        }
        return string(buf);
    }
}
