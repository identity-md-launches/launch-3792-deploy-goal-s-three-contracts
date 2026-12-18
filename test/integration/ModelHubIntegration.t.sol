// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IntegrationBase} from "./IntegrationBase.sol";

import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../mocks/MockERC8004Reputation.sol";

/// @notice End-to-end flows across the real ModelRegistry, SecurityStaking and
///         AgentReputationAdapter: lineage, ERC-1271 pushes, attestations and benchmarks, funded
///         stakes, bonded commit-reveal, quorum resolution and every payout.
///         Negative and anti-collusion cases: ModelHubAntiCollusion.t.sol.
///         Boundaries, admin snapshots, exits and fuzzing: ModelHubEconomics.t.sol.
contract ModelHubIntegrationTest is IntegrationBase {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    // ------------------------------------------------------------ wiring

    function test_Wiring_realContractsAreBoundToOneRegistry() public view {
        assertEq(staking.modelRegistry(), address(registry));
        assertEq(adapter.modelRegistry(), address(registry));
        assertEq(block.chainid, SEPOLIA_CHAIN_ID);
        assertEq(
            registry.DOMAIN_SEPARATOR(),
            ModelHubSpec.domainSeparator("ModelRegistry", "1", SEPOLIA_CHAIN_ID, address(registry))
        );
        assertEq(
            staking.DOMAIN_SEPARATOR(),
            ModelHubSpec.domainSeparator("SecurityStaking", "1", SEPOLIA_CHAIN_ID, address(staking))
        );
        assertTrue(registry.DOMAIN_SEPARATOR() != staking.DOMAIN_SEPARATOR());
        assertEq(staking.owner(), owner);
        assertEq(staking.disputeThreshold(), THRESHOLD);
        assertTrue(registry.commitExists(headCommit));
    }

    // ----------------------------------------------------------- lineage

    /// @dev BASE plus one derivative of every relation, a derivative of a derivative, and commits
    ///      on each; the Model Tree is read back from chain.
    function test_Lineage_baseAndEveryDerivativeRelation() public {
        bytes32 ft = _createRepo(alice, "alice/base-ft", baseRepo, IModelRegistry.ModelRelation.FINETUNE);
        bytes32 qt = _createRepo(bob, "bob/base-q4", baseRepo, IModelRegistry.ModelRelation.QUANTIZED);
        bytes32 ad = _createRepo(alice, "alice/base-lora", baseRepo, IModelRegistry.ModelRelation.ADAPTER);
        bytes32 mg = _createRepo(bob, "bob/merge", ft, IModelRegistry.ModelRelation.MERGE);

        assertEq(registry.repoCount(), 5);
        assertEq(registry.derivativeCount(baseRepo), 3);
        assertEq(registry.derivativeAt(baseRepo, 0), ft);
        assertEq(registry.derivativeAt(baseRepo, 1), qt);
        assertEq(registry.derivativeAt(baseRepo, 2), ad);
        assertEq(registry.derivativeCount(ft), 1);
        assertEq(registry.derivativeAt(ft, 0), mg);

        _assertRepo(baseRepo, address(coldWallet), bytes32(0), IModelRegistry.ModelRelation.BASE);
        _assertRepo(ft, alice, baseRepo, IModelRegistry.ModelRelation.FINETUNE);
        _assertRepo(qt, bob, baseRepo, IModelRegistry.ModelRelation.QUANTIZED);
        _assertRepo(ad, alice, baseRepo, IModelRegistry.ModelRelation.ADAPTER);
        _assertRepo(mg, bob, ft, IModelRegistry.ModelRelation.MERGE);

        // Walk merge -> finetune -> base.
        bytes32 cursor = mg;
        uint256 steps;
        while (registry.getRepo(cursor).baseRepoId != bytes32(0)) {
            cursor = registry.getRepo(cursor).baseRepoId;
            ++steps;
        }
        assertEq(cursor, baseRepo);
        assertEq(steps, 2);

        // Every repository takes commits, and every commit can carry stake, bounty and attestations.
        bytes32[4] memory repos = [ft, qt, ad, mg];
        address[4] memory owners = [alice, bob, alice, bob];
        uint256 agentId = _registerAgent(auditor);
        for (uint256 i = 0; i < 4; ++i) {
            bytes32 c = _push(owners[i], repos[i], string.concat("bafy-derivative-", vm.toString(i)));
            assertEq(registry.repoOfCommit(c), repos[i]);
            assertEq(registry.getCommit(c).parentHash, bytes32(0));
            uint256 id = _stakeAs(auditor, c, usdc, 100e6);
            assertEq(staking.getPosition(id).commitHash, c);
            vm.prank(auditor);
            adapter.attest(address(identity), agentId, c, keccak256("schema"), keccak256("claim"), "");
            assertEq(adapter.attestationCountOf(c), 1);
        }
        assertEq(staking.positionCount(), 4);
        _assertSolvent(usdc);
    }

    function test_Lineage_invalidRelationsAreRefused() public {
        bytes32 missing = keccak256("no/such-repo");
        vm.expectRevert(IModelRegistry.BaseRepoRequired.selector);
        registry.createRepo("x/ft", bytes32(0), IModelRegistry.ModelRelation.FINETUNE);
        vm.expectRevert(IModelRegistry.BaseRepoRequired.selector);
        registry.createRepo("x/merge", bytes32(0), IModelRegistry.ModelRelation.MERGE);
        vm.expectRevert(IModelRegistry.BaseRepoNotAllowed.selector);
        registry.createRepo("x/base", baseRepo, IModelRegistry.ModelRelation.BASE);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.BaseRepoNotFound.selector, missing));
        registry.createRepo("x/q", missing, IModelRegistry.ModelRelation.QUANTIZED);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.RepoAlreadyExists.selector, baseRepo));
        registry.createRepo("imd/base-model", bytes32(0), IModelRegistry.ModelRelation.BASE);
        assertEq(registry.repoCount(), 1);
    }

    function _assertRepo(bytes32 repoId, address repoOwner, bytes32 base, IModelRegistry.ModelRelation relation)
        private
        view
    {
        IModelRegistry.Repo memory r = registry.getRepo(repoId);
        assertEq(r.owner, repoOwner);
        assertEq(r.baseRepoId, base);
        assertEq(uint8(r.relation), uint8(relation));
    }

    // ------------------------------------------------- ERC-1271 repo roles

    /// @dev The cold owner is an ERC-1271 wallet and so is the hot maintainer; both push by
    ///      signature through a relayer, the owner rotates its verification key and revokes the
    ///      maintainer, and the history stays one linear chain.
    function test_ERC1271_ownerAndMaintainerPushBySig() public {
        IModelRegistry.Commit memory c0 = registry.getCommit(headCommit);
        assertEq(c0.author, address(coldWallet));
        assertEq(c0.repoId, baseRepo);
        assertEq(c0.index, 0);
        assertEq(c0.manifestCID, CID0);
        assertEq(c0.changelogURI, LOG0);
        assertEq(registry.nonces(baseRepo, address(coldWallet)), 1);

        // Cold owner appoints the hot ERC-1271 maintainer.
        vm.prank(coldSigner);
        coldWallet.execute(
            address(registry), abi.encodeCall(IModelRegistry.setMaintainer, (baseRepo, address(hotWallet)))
        );
        assertEq(registry.roleEpoch(baseRepo), 2);
        assertTrue(registry.isRepoWriter(baseRepo, address(hotWallet)));
        assertFalse(registry.isRepoWriter(baseRepo, hotSigner));

        bytes32 c1 = _pushBySig(hotKey, address(hotWallet), baseRepo, "bafy-1", "ipfs://log-1");
        assertEq(registry.getCommit(c1).author, address(hotWallet));
        assertEq(registry.getCommit(c1).parentHash, headCommit);

        // The wallet moves to another verification key (the post-quantum migration path): the
        // address holding the role is unchanged, the old key stops working, the new one works.
        (address newHot, uint256 newHotKey) = makeAddrAndKey("hotSigner-rotated");
        uint256 deadline = _now() + 1 hours;
        bytes memory oldKeySig = _pushSig(registry, hotKey, address(hotWallet), baseRepo, "bafy-2", "", deadline);
        vm.prank(hotSigner);
        hotWallet.rotateSigner(newHot);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(baseRepo, c1, "bafy-2", "", address(hotWallet), deadline, oldKeySig);
        bytes32 c2 = _pushBySig(newHotKey, address(hotWallet), baseRepo, "bafy-2", "");

        // The cold owner signs too, on top of the maintainer's commits.
        bytes32 c3 = _pushBySig(coldKey, address(coldWallet), baseRepo, "bafy-3", "");

        // Revoking the maintainer ends its pushes, direct and signed.
        deadline = _now() + 1 hours;
        bytes memory revokedSig = _pushSig(registry, newHotKey, address(hotWallet), baseRepo, "bafy-4", "", deadline);
        vm.prank(coldSigner);
        coldWallet.execute(address(registry), abi.encodeCall(IModelRegistry.setMaintainer, (baseRepo, address(0))));
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, baseRepo, address(hotWallet)));
        registry.pushCommitBySig(baseRepo, c3, "bafy-4", "", address(hotWallet), deadline, revokedSig);

        assertEq(registry.commitCount(baseRepo), 4);
        assertEq(registry.commitHashAt(baseRepo, 0), headCommit);
        assertEq(registry.commitHashAt(baseRepo, 1), c1);
        assertEq(registry.commitHashAt(baseRepo, 2), c2);
        assertEq(registry.commitHashAt(baseRepo, 3), c3);
        assertEq(registry.headOf(baseRepo), c3);
        // Old commits stay stakeable: history is append-only.
        _stakeAs(auditor, headCommit, usdc, 100e6);
        _stakeAs(auditor, c2, usdc, 100e6);
    }

    /// @dev Cold-owner handover between two ERC-1271 wallets: two-step, the maintainer does not
    ///      carry over, and nothing signed under the old roles survives.
    function test_ERC1271_ownershipHandoverDropsMaintainerAndOldSignatures() public {
        vm.prank(coldSigner);
        coldWallet.execute(
            address(registry), abi.encodeCall(IModelRegistry.setMaintainer, (baseRepo, address(hotWallet)))
        );
        (address newColdSigner, uint256 newColdKey) = makeAddrAndKey("newColdSigner");
        MockERC1271Wallet newCold = new MockERC1271Wallet(newColdSigner);

        uint256 deadline = _now() + 1 hours;
        bytes memory oldOwnerSig = _pushSig(registry, coldKey, address(coldWallet), baseRepo, "bafy-old", "", deadline);
        bytes memory hotSig = _pushSig(registry, hotKey, address(hotWallet), baseRepo, "bafy-hot", "", deadline);

        vm.prank(coldSigner);
        coldWallet.execute(
            address(registry), abi.encodeCall(IModelRegistry.transferRepoOwnership, (baseRepo, address(newCold)))
        );
        // Not the owner yet: a pending owner has no power.
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, baseRepo, address(newCold)));
        vm.prank(address(newCold));
        registry.pushCommit(baseRepo, headCommit, "bafy-early", "");

        vm.prank(newColdSigner);
        newCold.execute(address(registry), abi.encodeCall(IModelRegistry.acceptRepoOwnership, (baseRepo)));
        IModelRegistry.Repo memory r = registry.getRepo(baseRepo);
        assertEq(r.owner, address(newCold));
        assertEq(r.pendingOwner, address(0));
        assertEq(r.maintainer, address(0));

        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, baseRepo, address(coldWallet)));
        registry.pushCommitBySig(baseRepo, headCommit, "bafy-old", "", address(coldWallet), deadline, oldOwnerSig);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, baseRepo, address(hotWallet)));
        registry.pushCommitBySig(baseRepo, headCommit, "bafy-hot", "", address(hotWallet), deadline, hotSig);

        bytes32 c1 = _pushBySig(newColdKey, address(newCold), baseRepo, "bafy-new-owner", "");
        assertEq(registry.getCommit(c1).author, address(newCold));
    }

    // --------------------------------------------- attestations, benchmarks

    function test_Adapter_attestationAndBenchmarkOnRealCommit() public {
        uint256 evaluator = _registerAgent(auditor);
        uint256 subject = _registerAgent(alice);

        vm.prank(auditor);
        uint256 attId = adapter.attest(
            address(identity), evaluator, headCommit, keccak256("safety-audit-v1"), keccak256("claim"), "ipfs://claim"
        );
        IAgentReputationAdapter.Attestation memory a = adapter.getAttestation(attId);
        assertEq(a.identityRegistry, address(identity));
        assertEq(a.agentId, evaluator);
        assertEq(a.attester, auditor);
        assertEq(a.commitHash, headCommit);
        assertEq(a.timestamp, _now());
        assertEq(adapter.attestationIdAt(headCommit, 0), attId);

        IAgentReputationAdapter.BenchmarkInput memory input = _benchmarkInput(evaluator, subject, headCommit);
        vm.prank(auditor);
        (uint256 benchId, uint64 feedbackIndex) = adapter.submitBenchmark(input);
        assertEq(feedbackIndex, 1);
        assertEq(reputation.getLastIndex(subject, address(adapter)), 1);
        IAgentReputationAdapter.Benchmark memory b = adapter.getBenchmark(benchId);
        assertEq(b.agentId, evaluator);
        assertEq(b.subjectAgentId, subject);
        assertEq(b.commitHash, headCommit);
        assertEq(b.value, 9_275);
        assertEq(b.valueDecimals, 2);
        assertEq(b.feedbackIndex, 1);
        assertEq(b.benchmarkTag, "mmlu");
        assertEq(adapter.benchmarkIdAt(headCommit, 0), benchId);

        // The ERC-1271 panel wallet owns an agent and attests through its own call.
        vm.prank(vm.addr(panelKeys[4]));
        seatWallet.execute(
            address(adapter),
            abi.encodeCall(
                IAgentReputationAdapter.attest,
                (address(identity), panelAgentIds[4], headCommit, keccak256("schema"), keccak256("claim-2"), "")
            )
        );
        assertEq(adapter.attestationCountOf(headCommit), 2);
        assertEq(adapter.getAttestation(1).attester, address(seatWallet));

        // A second benchmark by another agent increments the adapter's feedback index.
        input = _benchmarkInput(panelAgentIds[0], subject, headCommit);
        vm.prank(panelSigners[0]);
        (, feedbackIndex) = adapter.submitBenchmark(input);
        assertEq(feedbackIndex, 2);
        assertEq(adapter.benchmarkCountOf(headCommit), 2);
        assertEq(adapter.benchmarkCount(), 2);
    }

    // ---------------------------------------------- full flow: slash path

    /// @dev Flow A: sponsor funds a bounty, an auditor stakes on the ERC-1271-pushed commit, a
    ///      whistleblower commits and reveals, 3 of 5 seats (one of them ERC-1271) uphold the
    ///      challenge, and every party withdraws exactly its share.
    function test_Flow_slashPaysWhistleblowerTreasuryAndDisputeFee() public {
        uint256 amount = 1_000e6;
        uint256 bountyAmount = 250e6;
        _bounty(headCommit, usdc, bountyAmount);
        assertEq(staking.unallocatedBounty(headCommit, address(usdc)), bountyAmount);

        uint256 id = _stakeAs(auditor, headCommit, usdc, amount);
        ISecurityStaking.Position memory p = staking.getPosition(id);
        assertEq(p.bond, 100e6);
        assertEq(p.challengeDeadline, START + 7 days);
        assertEq(p.treasury, treasury);
        assertEq(p.feeRecipient, feeRecipient);
        assertEq(p.resolver, address(resolver));
        assertEq(p.threshold, THRESHOLD);
        assertEq(p.panelHash, ModelHubSpec.panelHash(address(identity), panelSigners, panelAgentIds));
        assertEq(staking.pendingBounty(id), bountyAmount);
        assertEq(staking.unallocatedBounty(headCommit, address(usdc)), 0);

        skip(2 days);
        _commitAs(challenger, id);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        assertEq(usdc.balanceOf(address(staking)), amount + bountyAmount + 100e6);
        _revealAs(challenger, id);
        ISecurityStaking.Challenge memory c = staking.getChallenge(id);
        assertEq(c.challenger, challenger);
        assertEq(c.evidenceHash, EVIDENCE);
        assertEq(c.oracleDeadline, _now() + 14 days);

        skip(3 days);
        _resolve(id, true);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));

        assertEq(staking.claimable(challenger, address(usdc)), 700e6 + 100e6, "70% + bond back");
        assertEq(staking.claimable(treasury, address(usdc)), 200e6, "20%");
        assertEq(staking.claimable(feeRecipient, address(usdc)), 100e6, "10%");
        assertEq(staking.claimable(auditor, address(usdc)), 0, "slashed auditor gets nothing");
        // The slashed auditor's bounty goes back to the pool for the next honest auditor.
        assertEq(staking.unallocatedBounty(headCommit, address(usdc)), bountyAmount);
        assertEq(staking.pendingBounty(id), 0);

        assertEq(_withdraw(challenger, usdc), 800e6);
        assertEq(_withdraw(treasury, usdc), 200e6);
        assertEq(_withdraw(feeRecipient, usdc), 100e6);
        assertEq(usdc.balanceOf(challenger), 800e6);
        assertEq(usdc.balanceOf(treasury), 200e6);
        assertEq(usdc.balanceOf(feeRecipient), 100e6);
        assertEq(usdc.balanceOf(auditor), 0);
        assertEq(usdc.balanceOf(address(staking)), bountyAmount);
        _assertSolvent(usdc);

        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        vm.prank(auditor);
        staking.withdraw(address(usdc));
        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        vm.prank(challenger);
        staking.withdraw(address(usdc));

        // A terminal position accepts nothing more.
        bytes memory wrongState =
            abi.encodeWithSelector(ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.SLASHED);
        vm.expectRevert(wrongState);
        vm.prank(auditor);
        staking.release(id);
        vm.expectRevert(wrongState);
        vm.prank(challenger);
        staking.commitChallenge(id, keccak256("again"));
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 4));
        vm.expectRevert(wrongState);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        // The next honest auditor inherits the returned bounty and is paid after the window.
        uint256 id2 = _stakeAs(auditor2, headCommit, usdc, 500e6);
        assertEq(staking.pendingBounty(id2), bountyAmount);
        skip(7 days);
        vm.prank(auditor2);
        staking.release(id2);
        uint256 fee = bountyAmount * 500 / 10_000;
        assertEq(_withdraw(auditor2, usdc), 500e6 + bountyAmount - fee);
        assertEq(_withdraw(treasury, usdc), fee);
        assertEq(usdc.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(usdc)), 0);
    }

    // --------------------------------------------- full flow: reject path

    /// @dev Flow B: an unfounded challenge is rejected by the panel; the bond is split 90/10
    ///      treasury / dispute fee, the window resumes, and the auditor is released with the
    ///      bounty less the snapshotted fee.
    function test_Flow_rejectedChallengeThenRelease() public {
        uint256 amount = 2_000e18;
        uint256 bountyAmount = 400e18;
        uint256 id = _stakeAs(auditor, headCommit, dai, amount);
        _bounty(headCommit, dai, bountyAmount);
        uint64 deadlineBefore = staking.getPosition(id).challengeDeadline;

        skip(1 days);
        uint256 committedAt = _now();
        _dispute(id);
        // While disputed the auditor cannot leave.
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.DISPUTED)
        );
        vm.prank(auditor);
        staking.release(id);

        skip(5 days);
        _resolve(id, false);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.getChallenge(id).challenger, address(0));
        uint64 deadlineAfter = staking.getPosition(id).challengeDeadline;
        assertEq(deadlineAfter, deadlineBefore + (_now() - committedAt), "window resumes, moved by the challenge");

        assertEq(staking.claimable(challenger, address(dai)), 0, "bond forfeited");
        assertEq(staking.claimable(treasury, address(dai)), 180e18);
        assertEq(staking.claimable(feeRecipient, address(dai)), 20e18);

        vm.warp(deadlineAfter - 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadlineAfter));
        vm.prank(auditor);
        staking.release(id);
        vm.warp(deadlineAfter);
        vm.prank(auditor);
        staking.release(id);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.RELEASED));

        uint256 fee = bountyAmount * 500 / 10_000;
        assertEq(_withdraw(auditor, dai), amount + bountyAmount - fee);
        assertEq(_withdraw(treasury, dai), 180e18 + fee);
        assertEq(_withdraw(feeRecipient, dai), 20e18);
        assertEq(dai.balanceOf(challenger), 0);
        assertEq(dai.balanceOf(address(staking)), 0);
        assertEq(staking.totalAccounted(address(dai)), 0);
    }

    // ------------------------------- full flow: several auditors and tokens

    /// @dev Flow C: two auditors share one commit's bounty pro rata, one is slashed and its accrued
    ///      bounty passes to the survivor; a second token's pool on the same commit is untouched.
    function test_Flow_twoAuditorsProRataAndSlashedShareMovesToSurvivor() public {
        uint256 idA = _stakeAs(auditor, headCommit, usdc, 300e6);
        uint256 idB = _stakeAs(auditor2, headCommit, usdc, 100e6);
        uint256 idDai = _stakeAs(auditor2, headCommit, dai, 100e18);
        _bounty(headCommit, usdc, 400e6);
        _bounty(headCommit, dai, 50e18);

        assertEq(staking.totalStaked(headCommit, address(usdc)), 400e6);
        assertEq(staking.pendingBounty(idA), 300e6);
        assertEq(staking.pendingBounty(idB), 100e6);
        assertEq(staking.pendingBounty(idDai), 50e18);

        _dispute(idA);
        _resolve(idA, true);
        assertEq(staking.totalStaked(headCommit, address(usdc)), 100e6);
        assertEq(staking.pendingBounty(idB), 400e6, "slashed share moved to the surviving auditor");
        assertEq(staking.pendingBounty(idDai), 50e18, "other token pool untouched");

        skip(7 days);
        vm.startPrank(auditor2);
        staking.release(idB);
        staking.release(idDai);
        vm.stopPrank();

        assertEq(_withdraw(auditor2, usdc), 100e6 + 380e6);
        assertEq(_withdraw(auditor2, dai), 100e18 + 47.5e18);
        assertEq(_withdraw(challenger, usdc), 210e6 + 30e6);
        assertEq(_withdraw(treasury, usdc), 60e6 + 20e6);
        assertEq(_withdraw(treasury, dai), 2.5e18);
        assertEq(_withdraw(feeRecipient, usdc), 30e6);
        assertEq(usdc.balanceOf(address(staking)), 0);
        assertEq(dai.balanceOf(address(staking)), 0);
        _assertSolvent(usdc);
        _assertSolvent(dai);
    }

    // -------------------------------------- full flow: everything together

    /// @dev Flow D: derivative repository, maintainer push by ERC-1271 signature, attestation and
    ///      benchmark, bounty, stake, challenge by an ERC-1271 wallet, resolution, payouts.
    function test_Flow_derivativeCommitAttestedStakedChallengedByWalletAndSlashed() public {
        bytes32 ft = _createRepo(alice, "alice/finetune", baseRepo, IModelRegistry.ModelRelation.FINETUNE);
        vm.prank(alice);
        registry.setMaintainer(ft, address(hotWallet));
        bytes32 commit = _pushBySig(hotKey, address(hotWallet), ft, "bafy-finetune-0", "ipfs://ft-log");
        assertEq(registry.getCommit(commit).author, address(hotWallet));

        uint256 evaluator = _registerAgent(auditor);
        uint256 subject = _registerAgent(alice);
        vm.prank(auditor);
        adapter.attest(address(identity), evaluator, commit, keccak256("schema"), keccak256("claim"), "ipfs://c");
        IAgentReputationAdapter.BenchmarkInput memory input = _benchmarkInput(evaluator, subject, commit);
        vm.prank(auditor);
        adapter.submitBenchmark(input);

        _bounty(commit, usdc, 90e6);
        uint256 id = _stakeAs(auditor, commit, usdc, 600e6);

        // The whistleblower is a smart wallet: it approves, commits and reveals through execute.
        (address wbSigner,) = makeAddrAndKey("whistleblower-signer");
        MockERC1271Wallet wb = new MockERC1271Wallet(wbSigner);
        usdc.mint(address(wb), 60e6);
        bytes32 commitment = staking.computeCommitment(id, address(wb), EVIDENCE, SALT);
        vm.startPrank(wbSigner);
        wb.execute(address(usdc), abi.encodeCall(usdc.approve, (address(staking), 60e6)));
        wb.execute(address(staking), abi.encodeCall(ISecurityStaking.commitChallenge, (id, commitment)));
        skip(1 hours);
        wb.execute(
            address(staking), abi.encodeCall(ISecurityStaking.revealChallenge, (id, EVIDENCE, SALT, EVIDENCE_URI))
        );
        vm.stopPrank();

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(2, 3, 4));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        assertEq(staking.claimable(address(wb), address(usdc)), 420e6 + 60e6);
        vm.prank(wbSigner);
        wb.execute(address(staking), abi.encodeCall(ISecurityStaking.withdraw, (address(usdc))));
        assertEq(usdc.balanceOf(address(wb)), 480e6);
        assertEq(_withdraw(treasury, usdc), 120e6);
        assertEq(_withdraw(feeRecipient, usdc), 60e6);
        assertEq(usdc.balanceOf(address(staking)), 90e6);
        assertEq(staking.unallocatedBounty(commit, address(usdc)), 90e6);
        _assertSolvent(usdc);

        // The registry and the adapter never hold funds.
        assertEq(usdc.balanceOf(address(registry)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
        // The attestation and benchmark outlive the slash: they are append-only records.
        assertEq(adapter.attestationCountOf(commit), 1);
        assertEq(adapter.benchmarkCountOf(commit), 1);
    }

    // ------------------------------------------------------------- fuzz

    /// @dev Slash conservation for any stake and bounty in either token: the three slash parts
    ///      and the returned bond leave, and only the bounty stays, fully accounted.
    function testFuzz_Flow_slashConservation(uint256 amount, uint256 bountyAmount, bool useDai) public {
        MockERC20 token = useDai ? dai : usdc;
        uint256 minimum = staking.minStakeFor(address(token));
        amount = bound(amount, minimum, minimum * 1_000_000);
        bountyAmount = bound(bountyAmount, 0, minimum * 1_000_000);
        if (bountyAmount != 0) _bounty(headCommit, token, bountyAmount);

        uint256 id = _stakeAs(auditor, headCommit, token, amount);
        uint256 bond = staking.getPosition(id).bond;
        assertEq(bond, amount / 10);
        _dispute(id);
        _resolve(id, true);

        (uint256 w, uint256 t, uint256 f) = ModelHubSpec.slashSplit(amount);
        assertEq(w + t + f, amount);
        assertEq(w, amount * 7_000 / 10_000);
        assertEq(t, amount * 2_000 / 10_000);
        assertLe(f - amount / 10, 2, "dispute fee is 10% plus at most 2 units of dust");

        assertEq(_withdraw(challenger, token), w + bond);
        assertEq(_withdraw(treasury, token), t);
        assertEq(_withdraw(feeRecipient, token), f);
        assertEq(_withdraw(auditor, token), 0);
        assertEq(token.balanceOf(challenger), w + bond);
        assertEq(token.balanceOf(address(staking)), bountyAmount);
        assertEq(staking.totalAccounted(address(token)), bountyAmount);
        uint256 parked = staking.unallocatedBounty(headCommit, address(token));
        assertLe(parked, bountyAmount);
        assertLe(bountyAmount - parked, amount / 1e18 + 1, "only accumulator dust is lost");
    }
}
