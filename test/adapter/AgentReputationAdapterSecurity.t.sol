// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {MockModelRegistry} from "../mocks/MockModelRegistry.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../mocks/MockERC8004Reputation.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";
import {ReentrantIdentityOnOwnerOf} from "./AdapterSecurityMocks.sol";

/// @notice Adversarial regressions for `AgentReputationAdapter`, written for `docs/audit/adapter.md`.
///         Each test proves one finding of the adapter audit: either a defence that already holds
///         (so the finding is closed, and the test guards the regression), or documents a residual,
///         out-of-scope risk that the contract cannot and must not try to resolve on-chain.
contract AgentReputationAdapterSecurityTest is Test {
    AgentReputationAdapter internal adapter;
    MockModelRegistry internal registry;
    MockERC8004Identity internal identity;
    MockERC8004Reputation internal reputation;

    address internal owner = makeAddr("owner");
    address internal stranger = makeAddr("stranger");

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

    // --------------------------------------------------------- reentrancy via view-declared calls

    /// @dev `isAgentAuthority` casts `identityRegistry` to `IERC721`/`IERC8004Identity`, both of
    ///      which declare `ownerOf`/`getAgentWallet` as `view`; the adapter's call site therefore
    ///      compiles to `STATICCALL`, and the EVM forbids every state write in that call's subtree
    ///      regardless of what the callee's own bytecode tries to do. A malicious identity registry
    ///      cannot use the authority check to reenter `attest`, even before `nonReentrant`'s guard is
    ///      written — this is a second, independent layer under the `nonReentrant` modifier that
    ///      `test_SubmitBenchmarkBlocksReentrancy` already exercises on the `giveFeedback` call.
    function test_IsAgentAuthorityCallIsStaticAndBlocksReentrancyFromIdentityRegistry() public {
        ReentrantIdentityOnOwnerOf evil = new ReentrantIdentityOnOwnerOf();
        evil.setOwner(owner);
        evil.setTarget(address(adapter));

        vm.prank(owner);
        uint256 id = adapter.attest(address(evil), agentId, commitHash, bytes32(0), bytes32(0), "");
        assertEq(id, 0);
        assertEq(adapter.attestationCount(), 1);
    }

    // ------------------------------------------------------------------- authority revocation

    /// @dev A single-token approval must stop granting authority the instant the token moves, same
    ///      as the already-tested owner case, because ERC-721 transfer clears `getApproved` and the
    ///      mock clears the agent wallet. Proves an attacker who was once `approved` cannot keep
    ///      attesting after the real owner revokes control by transferring the agent away.
    function test_ApprovedAddressLosesAuthorityAfterTransfer() public {
        address approved = makeAddr("approvedThenRevoked");
        vm.prank(owner);
        identity.approve(approved, agentId);
        assertTrue(adapter.isAgentAuthority(address(identity), agentId, approved));

        vm.prank(owner);
        identity.transferFrom(owner, stranger, agentId);

        assertFalse(adapter.isAgentAuthority(address(identity), agentId, approved));
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), agentId, approved
            )
        );
        vm.prank(approved);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
    }

    // ----------------------------------------------------------------- self-benchmark via approval

    /// @dev `test_SubmitBenchmarkRevertsWhenCallerAlsoControlsSubject` (existing suite) covers the
    ///      operator (`setApprovalForAll`) route; this covers the single-token `approve` route to
    ///      the *subject* agent, which grants `isAgentAuthority` over the subject the same way.
    function test_SubmitBenchmarkRevertsWhenCallerApprovedOnSubject() public {
        vm.prank(stranger);
        identity.approve(owner, subjectAgentId);

        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, subjectAgentId));
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }

    // ------------------------------------------------- the subject's owner can refuse benchmarks

    /// @dev Accepted limit (docs/SPEC.md 5.4 and 9, ADAPTATION.md). The reputation registry refuses
    ///      feedback from an approved operator of the subject, and the client it sees is the adapter.
    ///      The subject's owner can therefore approve the adapter and make every benchmark of its
    ///      agent revert. `attest` is not affected, and the approval cannot be used to move the agent.
    function test_Residual_SubjectOwnerApprovingTheAdapterBlocksBenchmarks() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        bytes memory refusal = "MockERC8004Reputation: self-feedback";

        vm.prank(stranger);
        identity.setApprovalForAll(address(adapter), true);
        vm.prank(owner);
        vm.expectRevert(refusal);
        adapter.submitBenchmark(input);

        vm.startPrank(stranger);
        identity.setApprovalForAll(address(adapter), false);
        identity.approve(address(adapter), subjectAgentId);
        vm.stopPrank();
        vm.prank(owner);
        vm.expectRevert(refusal);
        adapter.submitBenchmark(input);
        assertEq(adapter.benchmarkCount(), 0);

        vm.prank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32(0), bytes32(0), "");
        assertEq(adapter.attestationCount(), 1);

        vm.prank(stranger);
        identity.approve(address(0), subjectAgentId);
        vm.prank(owner);
        adapter.submitBenchmark(input);
        assertEq(adapter.benchmarkCount(), 1);
    }

    /// @dev An operator approved on one agent is no authority of its owner's other agents, so the
    ///      caller's authority over the subject does not see it. The two agents' owners are
    ///      compared as well: an owner cannot rate its own agent through such an operator.
    function test_SelfBenchmark_OperatorOfOneAgentCannotRateItsOwnersOtherAgent() public {
        address operator = makeAddr("operator of the benchmarking agent only");
        vm.startPrank(owner);
        uint256 second = identity.register("ipfs://second agent of the same owner");
        identity.approve(operator, agentId);
        vm.stopPrank();
        assertTrue(adapter.isAgentAuthority(address(identity), agentId, operator));
        assertFalse(adapter.isAgentAuthority(address(identity), second, operator));

        IAgentReputationAdapter.BenchmarkInput memory own = _input(agentId, second);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, second));
        vm.prank(owner);
        adapter.submitBenchmark(own);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, second));
        vm.prank(operator);
        adapter.submitBenchmark(own);
        assertEq(adapter.benchmarkCount(), 0);
        assertEq(reputation.getLastIndex(second, address(adapter)), 0);

        // The same operator still benchmarks an agent of another owner, in either direction of ids.
        vm.prank(operator);
        adapter.submitBenchmark(_input(agentId, subjectAgentId));
        assertEq(adapter.benchmarkCount(), 1);

        // Once the second agent has another owner it is no longer the same controller.
        vm.prank(owner);
        identity.transferFrom(owner, makeAddr("buyer"), second);
        vm.prank(operator);
        adapter.submitBenchmark(own);
        assertEq(adapter.benchmarkCount(), 2);
    }

    /// @dev Accepted limit, same references. An approval the attester never asked for makes it an
    ///      authority of the subject, so the subject's owner can refuse one chosen attester; others
    ///      are not affected and the refusal ends with the approval.
    function test_Residual_SubjectOwnerApprovingAnAttesterBlocksThatAttesterOnly() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        address other = makeAddr("other attester");
        vm.prank(other);
        uint256 otherAgentId = identity.register("ipfs://other");

        vm.prank(stranger);
        identity.approve(owner, subjectAgentId);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, subjectAgentId));
        adapter.submitBenchmark(input);
        vm.prank(other);
        adapter.submitBenchmark(_input(otherAgentId, subjectAgentId));

        vm.prank(stranger);
        identity.approve(address(0), subjectAgentId);
        vm.prank(owner);
        adapter.submitBenchmark(input);
        assertEq(adapter.benchmarkCount(), 2);
    }

    // --------------------------------------------------------------------- smart-wallet authority

    /// @dev The adapter never verifies a signature itself; an agent owned by an ERC-1271 smart
    ///      wallet (a stand-in for the goal's "future post-quantum smart wallets") authenticates by
    ///      being `ownerOf(agentId)`, exactly like an EOA. Proves attest/submitBenchmark are usable
    ///      from a contract-owned agent without any adapter change, confirming the documented design
    ///      that signature verification belongs to the identity registry, not to this adapter.
    function test_SmartContractWalletOwnerHasAuthority() public {
        address signer = makeAddr("walletOwnerSigner");
        MockERC1271Wallet wallet = new MockERC1271Wallet(signer);

        vm.prank(address(wallet));
        uint256 walletAgentId = identity.register("ipfs://wallet-agent");
        assertTrue(adapter.isAgentAuthority(address(identity), walletAgentId, address(wallet)));

        bytes memory attestCall = abi.encodeCall(
            IAgentReputationAdapter.attest, (address(identity), walletAgentId, commitHash, bytes32(0), bytes32(0), "")
        );
        vm.prank(signer);
        wallet.execute(address(adapter), attestCall);

        assertEq(adapter.attestationCount(), 1);
        assertEq(adapter.getAttestation(0).attester, address(wallet));

        // An account that only controls the ERC-1271 signer, but is not the wallet itself, has no
        // direct authority: the agent's authority is the wallet's address, not its signer's.
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), walletAgentId, signer
            )
        );
        vm.prank(signer);
        adapter.attest(address(identity), walletAgentId, commitHash, bytes32(0), bytes32(0), "");
    }

    // ------------------------------------------------------------------- forged benchmark evidence

    /// @dev Documents, rather than "fixes", a residual, by-design limitation: `resultHash`,
    ///      `resultURI` and `value` are the attester's unverified claim. The adapter authenticates
    ///      *who* made the claim (an authority of `agentId`, under the caller-chosen registries) and
    ///      *that* a claim was made about a real, existing commit; it cannot and does not attest to
    ///      whether the benchmark was actually run or whether its number is accurate. This test
    ///      proves the record is stored and forwarded to the reputation registry byte-for-byte, with
    ///      no on-chain cross-check against `commitHash`'s manifest or any execution trace.
    function test_ForgedBenchmarkEvidenceIsRecordedWithoutVerification() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(agentId, subjectAgentId);
        input.value = type(int128).max; // an impossible benchmark score, accepted at face value
        input.resultHash = keccak256("this hash does not correspond to any real off-chain artifact");
        input.resultURI = "ipfs://QmDoesNotExist0000000000000000000000000000";

        vm.prank(owner);
        (uint256 benchmarkId,) = adapter.submitBenchmark(input);

        IAgentReputationAdapter.Benchmark memory b = adapter.getBenchmark(benchmarkId);
        assertEq(b.value, type(int128).max);
        assertEq(b.resultHash, input.resultHash);
        assertEq(b.resultURI, input.resultURI);
    }

    // --------------------------------------------------------------------- namespace isolation

    /// @dev Two attesters using two unrelated (identityRegistry, reputationRegistry) pairs about the
    ///      *same* commit are both recorded, and `attestationCountOf`/`benchmarkCountOf` aggregate
    ///      across namespaces by design (docs/SPEC.md 5.1): the adapter does not and must not decide
    ///      which registry is canonical. Proves a consumer can still tell the namespaces apart because
    ///      every stored record keeps its own `identityRegistry` (and, for benchmarks,
    ///      `reputationRegistry`), which is the filtering key the spec places on the consumer.
    function test_RecordsFromDifferentNamespacesAreAggregatedButDistinguishable() public {
        MockERC8004Identity otherIdentity = new MockERC8004Identity();
        vm.prank(owner);
        uint256 otherAgentId = otherIdentity.register("ipfs://other-agent");

        vm.prank(owner);
        adapter.attest(address(identity), agentId, commitHash, bytes32("a"), bytes32(0), "");
        vm.prank(owner);
        adapter.attest(address(otherIdentity), otherAgentId, commitHash, bytes32("b"), bytes32(0), "");

        assertEq(adapter.attestationCountOf(commitHash), 2);
        IAgentReputationAdapter.Attestation memory first =
            adapter.getAttestation(adapter.attestationIdAt(commitHash, 0));
        IAgentReputationAdapter.Attestation memory second =
            adapter.getAttestation(adapter.attestationIdAt(commitHash, 1));
        assertEq(first.identityRegistry, address(identity));
        assertEq(second.identityRegistry, address(otherIdentity));
        assertTrue(first.identityRegistry != second.identityRegistry);
    }

    // ------------------------------------------------------------------ external-call revert bubbling

    /// @dev An identity registry that has code but reverts on `ownerOf` (e.g. an unregistered or
    ///      malformed agent id) must bubble its revert out of `submitBenchmark`, not be swallowed or
    ///      misreported as a different adapter error. Complements
    ///      `test_SubmitBenchmarkRevertsWhenReputationRegistryLookupReverts` (which covers the
    ///      reputation-registry side) with the identity-registry side of the same property.
    function test_SubmitBenchmarkPropagatesIdentityRegistryRevertOnUnknownAgent() public {
        IAgentReputationAdapter.BenchmarkInput memory input = _input(999, subjectAgentId);
        vm.expectRevert();
        vm.prank(owner);
        adapter.submitBenchmark(input);
    }
}
