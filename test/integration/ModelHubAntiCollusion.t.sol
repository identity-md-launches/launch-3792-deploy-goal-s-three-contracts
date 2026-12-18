// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IntegrationBase} from "./IntegrationBase.sol";

import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../mocks/MockERC8004Reputation.sol";

/// @notice Negative end-to-end cases on the real contracts: absent and wrong commits, signatures
///         moved across repositories, contracts, chains, positions and rounds, malformed signer
///         lists, parties trying to judge, repeated agent identities, short quorums and
///         front-running. Every case ends by showing the honest path still works.
contract ModelHubAntiCollusionTest is IntegrationBase {
    address internal alice;
    uint256 internal aliceKey;

    constructor() {
        (alice, aliceKey) = makeAddrAndKey("alice");
    }

    // ------------------------------------------------------------ helpers

    function _vsig(uint256 index, uint256 key, bytes32 digest)
        private
        pure
        returns (ISecurityStaking.VerdictSignature memory)
    {
        return ISecurityStaking.VerdictSignature(index, _sign(key, digest));
    }

    function _expectConflicted(address signer) private {
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, signer));
    }

    function _expectBadSig(address signer) private {
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, signer));
    }

    function _setAgentWallet(address agentOwner, uint256 agentId, address wallet, uint256 walletKey) private {
        uint256 deadline = _now() + 1 hours;
        bytes memory proof = _sign(walletKey, identity.walletProofDigest(agentId, wallet, deadline));
        vm.prank(agentOwner);
        identity.setAgentWallet(agentId, wallet, deadline, proof);
    }

    function _installPanel(address[] memory signers, uint256[] memory agentIds, uint256 threshold)
        private
        returns (MockDisputeResolver r)
    {
        r = new MockDisputeResolver(address(identity), feeRecipient);
        r.setPanel(signers, agentIds);
        vm.prank(owner);
        staking.setDisputeResolver(address(r), threshold);
    }

    /// @dev Stake by `auditor` and dispute by `challenger` on any staking instance.
    function _openDisputeOn(SecurityStaking s, uint256 amount) private returns (uint256 id) {
        _mintAndApprove(auditor, address(s), amount);
        vm.prank(auditor);
        id = s.stake(headCommit, address(usdc), amount);
        _mintAndApprove(challenger, address(s), amount / 10);
        bytes32 commitment = s.computeCommitment(id, challenger, EVIDENCE, SALT);
        vm.prank(challenger);
        s.commitChallenge(id, commitment);
        skip(1);
        vm.prank(challenger);
        s.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
    }

    function _mintAndApprove(address who, address spender, uint256 amount) private {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(spender, amount);
    }

    function _assertDisputed(uint256 id) private view {
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));
    }

    // ------------------------------------------------ absent / wrong commits

    function test_Neg_absentCommitIsRefusedByStakingAndAdapter() public {
        bytes32 absent = keccak256("never pushed");
        uint256 agentId = _registerAgent(auditor);
        uint256 subject = _registerAgent(alice);
        _fund(usdc, auditor, 1_000e6);

        bytes memory stakingErr = abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, absent);
        vm.startPrank(auditor);
        vm.expectRevert(stakingErr);
        staking.stake(absent, address(usdc), 100e6);
        vm.expectRevert(stakingErr);
        staking.stakeWithTerms(absent, address(usdc), 100e6, bytes32(0));
        vm.expectRevert(stakingErr);
        staking.fundBounty(absent, address(usdc), 100e6);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, bytes32(0)));
        staking.stake(bytes32(0), address(usdc), 100e6);

        bytes memory adapterErr = abi.encodeWithSelector(IAgentReputationAdapter.CommitNotFound.selector, absent);
        vm.expectRevert(adapterErr);
        adapter.attest(address(identity), agentId, absent, bytes32(0), bytes32(0), "");
        IAgentReputationAdapter.BenchmarkInput memory input = _benchmarkInput(agentId, subject, absent);
        vm.expectRevert(adapterErr);
        adapter.submitBenchmark(input);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.CommitNotFound.selector, absent));
        registry.getCommit(absent);
        assertEq(staking.positionCount(), 0);
        assertEq(adapter.attestationCount(), 0);
        assertEq(adapter.benchmarkCount(), 0);
        assertEq(usdc.balanceOf(address(staking)), 0);
        assertEq(reputation.getLastIndex(subject, address(adapter)), 0);
    }

    /// @dev A commit of another registry, or of this registry on another chain, has another hash
    ///      and is unknown here. A commit that is only predicted cannot be staked on before it is
    ///      pushed, and is the same hash once it is.
    function test_Neg_wrongCommitFromAnotherRegistryOrNotYetPushed() public {
        ModelRegistry registry2 = new ModelRegistry();
        vm.startPrank(alice);
        bytes32 repo2 = registry2.createRepo("imd/base-model", bytes32(0), IModelRegistry.ModelRelation.BASE);
        bytes32 foreign = registry2.pushCommit(repo2, bytes32(0), CID0, LOG0);
        vm.stopPrank();
        assertEq(repo2, baseRepo, "same slug, same repo id");
        assertTrue(foreign != headCommit, "the registry address is part of the commit hash");
        assertTrue(registry2.commitExists(foreign));
        assertFalse(registry.commitExists(foreign));
        assertEq(
            ModelHubSpec.commitHash(1, address(registry), baseRepo, bytes32(0), 0, CID0, LOG0) == headCommit,
            false,
            "the chain id is part of the commit hash"
        );
        assertEq(
            ModelHubSpec.commitHash(SEPOLIA_CHAIN_ID, address(registry), baseRepo, bytes32(0), 0, CID0, LOG0),
            headCommit
        );

        uint256 agentId = _registerAgent(auditor);
        _fund(usdc, auditor, 1_000e6);
        vm.startPrank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, foreign));
        staking.stake(foreign, address(usdc), 100e6);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.CommitNotFound.selector, foreign));
        adapter.attest(address(identity), agentId, foreign, bytes32(0), bytes32(0), "");

        bytes32 predicted = registry.computeCommitHash(baseRepo, headCommit, "bafy-next", "");
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, predicted));
        staking.stake(predicted, address(usdc), 100e6);
        vm.stopPrank();

        bytes32 pushed = _pushBySig(coldKey, address(coldWallet), baseRepo, "bafy-next", "");
        assertEq(pushed, predicted);
        vm.prank(auditor);
        uint256 id = staking.stake(predicted, address(usdc), 100e6);
        assertEq(staking.getPosition(id).commitHash, predicted);

        // An adapter bound to the other registry does not know this registry's commits either.
        AgentReputationAdapter adapter2 = new AgentReputationAdapter(address(registry2));
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.CommitNotFound.selector, headCommit));
        vm.prank(auditor);
        adapter2.attest(address(identity), agentId, headCommit, bytes32(0), bytes32(0), "");
    }

    // --------------------------------------------- push signatures moved

    function test_Neg_pushSignatureCannotCrossRepositories() public {
        bytes32 repoA = _createRepo(alice, "alice/a", bytes32(0), IModelRegistry.ModelRelation.BASE);
        bytes32 repoB = _createRepo(alice, "alice/b", bytes32(0), IModelRegistry.ModelRelation.BASE);
        uint256 deadline = _now() + 1 hours;
        // Same signer, same owner role, same parent (zero), same nonce (0), same epoch (1).
        bytes memory sigA = _pushSig(registry, aliceKey, alice, repoA, "bafy-x", "", deadline);

        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoB, bytes32(0), "bafy-x", "", alice, deadline, sigA);
        // Nor can the content be swapped under the signature.
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-evil", "", alice, deadline, sigA);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "ipfs://evil-log", alice, deadline, sigA);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline + 1, sigA);

        // A role in one repository gives nothing in another: the ERC-1271 owner of the base repo
        // signs for alice's repository.
        bytes memory coldSig = _pushSig(registry, coldKey, address(coldWallet), repoA, "bafy-x", "", deadline);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, repoA, address(coldWallet)));
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", address(coldWallet), deadline, coldSig);

        assertEq(registry.commitCount(repoA), 0);
        assertEq(registry.commitCount(repoB), 0);
        vm.prank(relayer);
        bytes32 c = registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sigA);
        assertEq(registry.repoOfCommit(c), repoA);
        assertEq(registry.commitCount(repoB), 0);
    }

    function test_Neg_pushSignatureCannotCrossContractsOrChains() public {
        bytes32 repoA = _createRepo(alice, "alice/a", bytes32(0), IModelRegistry.ModelRelation.BASE);
        ModelRegistry registry2 = new ModelRegistry();
        vm.prank(alice);
        registry2.createRepo("alice/a", bytes32(0), IModelRegistry.ModelRelation.BASE);
        uint256 deadline = _now() + 1 hours;

        // Signed for the other registry: identical struct, other verifyingContract.
        bytes memory sig2 = _pushSig(registry2, aliceKey, alice, repoA, "bafy-x", "", deadline);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig2);

        // Signed under the SecurityStaking domain: identical struct, other name and contract.
        bytes32 structHash = ModelHubSpec.pushCommitStructHash(repoA, bytes32(0), "bafy-x", "", alice, 0, deadline, 1);
        bytes memory sigStaking = _sign(aliceKey, ModelHubSpec.typedDataHash(staking.DOMAIN_SEPARATOR(), structHash));
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sigStaking);

        // The same construction under the registry's own domain is exactly what it accepts.
        bytes memory sig = _sign(aliceKey, ModelHubSpec.typedDataHash(registry.DOMAIN_SEPARATOR(), structHash));
        assertEq(
            ModelHubSpec.typedDataHash(registry.DOMAIN_SEPARATOR(), structHash),
            registry.hashPushCommit(repoA, bytes32(0), "bafy-x", "", alice, deadline)
        );

        // Signed on Sepolia, replayed after the chain id changes (a fork): refused.
        vm.chainId(1);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig);
        vm.chainId(SEPOLIA_CHAIN_ID);

        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig);
        // The signature is still good on the registry it was really signed for.
        registry2.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig2);
    }

    function test_Neg_pushSignatureWrongSignerExpiredReplayedRevoked() public {
        bytes32 repoA = _createRepo(alice, "alice/a", bytes32(0), IModelRegistry.ModelRelation.BASE);
        (address mallory, uint256 malloryKey) = makeAddrAndKey("mallory");
        uint256 deadline = _now() + 1 hours;

        // Mallory signs and claims to be alice.
        bytes memory forged =
            _sign(malloryKey, registry.hashPushCommit(repoA, bytes32(0), "bafy-x", "", alice, deadline));
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, forged);
        // Mallory signs as herself.
        bytes memory own = _pushSig(registry, malloryKey, mallory, repoA, "bafy-x", "", deadline);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, repoA, mallory));
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", mallory, deadline, own);

        bytes memory sig = _pushSig(registry, aliceKey, alice, repoA, "bafy-x", "", deadline);
        // Expired.
        vm.warp(deadline + 1);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.SignatureExpired.selector, deadline));
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig);
        vm.warp(deadline);
        bytes32 c0 = registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig);

        // Replayed: the head moved, and so did the nonce.
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.ParentMismatch.selector, repoA, c0, bytes32(0)));
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-x", "", alice, deadline, sig);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, c0, "bafy-x", "", alice, deadline, sig);

        // Maintainer signature withdrawn by the maintainer itself (invalidateNonce) ...
        (address hot, uint256 hotK) = makeAddrAndKey("alice-hot");
        vm.prank(alice);
        registry.setMaintainer(repoA, hot);
        deadline = _now() + 1 hours;
        bytes memory hotSig = _pushSig(registry, hotK, hot, repoA, "bafy-y", "", deadline);
        vm.prank(hot);
        registry.invalidateNonce(repoA);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, c0, "bafy-y", "", hot, deadline, hotSig);
        // ... or by the owner re-setting the same maintainer (role epoch bump).
        hotSig = _pushSig(registry, hotK, hot, repoA, "bafy-y", "", deadline);
        vm.prank(alice);
        registry.setMaintainer(repoA, hot);
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        registry.pushCommitBySig(repoA, c0, "bafy-y", "", hot, deadline, hotSig);
        // A stranger cannot burn somebody else's nonce.
        uint256 nonceBefore = registry.nonces(repoA, hot);
        vm.prank(mallory);
        registry.invalidateNonce(repoA);
        assertEq(registry.nonces(repoA, hot), nonceBefore);

        hotSig = _pushSig(registry, hotK, hot, repoA, "bafy-y", "", deadline);
        bytes32 c1 = registry.pushCommitBySig(repoA, c0, "bafy-y", "", hot, deadline, hotSig);
        assertEq(registry.getCommit(c1).author, hot);
        assertEq(registry.commitCount(repoA), 2);
    }

    // ------------------------------------------------ verdicts moved

    function test_Neg_verdictCannotCrossContractsOrChains() public {
        SecurityStaking staking2 = new SecurityStaking(owner, treasury, address(registry));
        vm.startPrank(owner);
        staking2.addSupportedStablecoin(address(usdc));
        staking2.setDisputeResolver(address(resolver), THRESHOLD);
        vm.stopPrank();

        uint256 id = _openDisputeOn(staking, 1_000e6);
        rewind(1); // both disputes are revealed in the same second and are otherwise identical
        uint256 id2 = _openDisputeOn(staking2, 1_000e6);
        assertEq(id, id2);

        bytes32 digest2 = staking2.hashVerdict(id2, true);
        assertTrue(digest2 != staking.hashVerdict(id, true), "only the domain differs");
        ISecurityStaking.VerdictSignature[] memory sigs2 = _sigsOver(digest2, _seats(0, 1, 4));
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs2);

        // The same verdict struct signed under the ModelRegistry domain.
        ISecurityStaking.Position memory p = staking.getPosition(id);
        bytes32 structHash =
            ModelHubSpec.verdictStructHash(id, headCommit, auditor, challenger, EVIDENCE, 1, true, p.panelHash);
        assertEq(ModelHubSpec.typedDataHash(staking.DOMAIN_SEPARATOR(), structHash), staking.hashVerdict(id, true));
        ISecurityStaking.VerdictSignature[] memory sigsReg =
            _sigsOver(ModelHubSpec.typedDataHash(registry.DOMAIN_SEPARATOR(), structHash), _seats(0, 1, 4));
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigsReg);

        // Signed on Sepolia, replayed on a fork with another chain id.
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 4));
        vm.chainId(1);
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        vm.chainId(SEPOLIA_CHAIN_ID);

        // Each contract accepts exactly the verdict signed for it.
        _assertDisputed(id);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        staking2.resolveDispute(id2, true, panelSigners, panelAgentIds, sigs2);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(uint8(staking2.getPosition(id2).state), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    function test_Neg_verdictCannotCrossPositionsOutcomesOrRounds() public {
        uint256 id1 = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        uint256 id2 = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id1);
        _dispute(id2);

        ISecurityStaking.VerdictSignature[] memory upheld1 = _sigs(id1, true, _seats(0, 1, 4));
        ISecurityStaking.VerdictSignature[] memory rejected1 = _sigs(id1, false, _seats(0, 1, 4));

        // Position 1's verdict on position 2 (same commit, auditor, challenger, evidence, round).
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id2, true, panelSigners, panelAgentIds, upheld1);
        // The outcome flipped by whoever submits it.
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id1, false, panelSigners, panelAgentIds, upheld1);
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id1, true, panelSigners, panelAgentIds, rejected1);

        // Round 1 is rejected; the challenger tries again and replays round-1 verdicts.
        staking.resolveDispute(id1, false, panelSigners, panelAgentIds, rejected1);
        _dispute(id1);
        assertEq(staking.getPosition(id1).challengeRound, 2);
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id1, false, panelSigners, panelAgentIds, rejected1);
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id1, true, panelSigners, panelAgentIds, upheld1);

        _resolve(id1, true);
        _resolve(id2, false);
        assertEq(uint8(_state(id1)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(uint8(_state(id2)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    /// @dev A challenge commitment is bound to chain, staking contract, position, round and
    ///      challenger.
    function test_Neg_challengeCommitmentCannotBeMoved() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _fund(usdc, challenger, 1_000e6);

        bytes32[4] memory wrong = [
            ModelHubSpec.challengeCommitment(1, address(staking), id, 1, challenger, EVIDENCE, SALT),
            ModelHubSpec.challengeCommitment(SEPOLIA_CHAIN_ID, address(adapter), id, 1, challenger, EVIDENCE, SALT),
            ModelHubSpec.challengeCommitment(SEPOLIA_CHAIN_ID, address(staking), id + 1, 1, challenger, EVIDENCE, SALT),
            ModelHubSpec.challengeCommitment(SEPOLIA_CHAIN_ID, address(staking), id, 2, challenger, EVIDENCE, SALT)
        ];
        for (uint256 i = 0; i < 4; ++i) {
            vm.prank(challenger);
            staking.commitChallenge(id, wrong[i]);
            skip(1);
            vm.expectRevert(ISecurityStaking.CommitmentMismatch.selector);
            vm.prank(challenger);
            staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
            skip(1 days);
            staking.expireChallenge(id);
        }
        // Four forfeited bonds went to the snapshotted treasury.
        assertEq(staking.claimable(treasury, address(usdc)), 400e6);

        // Round 5: the right commitment, but wrong evidence or salt at reveal.
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        assertEq(
            commitment,
            ModelHubSpec.challengeCommitment(SEPOLIA_CHAIN_ID, address(staking), id, 5, challenger, EVIDENCE, SALT)
        );
        vm.startPrank(challenger);
        staking.commitChallenge(id, commitment);
        skip(1);
        vm.expectRevert(ISecurityStaking.CommitmentMismatch.selector);
        staking.revealChallenge(id, keccak256("other evidence"), SALT, EVIDENCE_URI);
        vm.expectRevert(ISecurityStaking.CommitmentMismatch.selector);
        staking.revealChallenge(id, EVIDENCE, keccak256("other salt"), EVIDENCE_URI);
        vm.expectRevert(ISecurityStaking.EmptyEvidence.selector);
        staking.revealChallenge(id, bytes32(0), SALT, EVIDENCE_URI);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        vm.stopPrank();
        _assertDisputed(id);
    }

    // ------------------------------------- malformed signer lists, quorum

    function test_Neg_duplicateAndUnsortedSignersAreRefused() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 0, 1));
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs = _sigs(id, true, _seats(0, 1, 1));
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        // Three distinct, valid signatures in descending or shuffled order.
        sigs = _sigs(id, true, _seats(4, 1, 0));
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        sigs = _sigs(id, true, _seats(1, 0, 4));
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        // One real seat signing three times cannot make a quorum by padding with a bad index.
        sigs = _sigs(id, true, _seats(0, 1, 4));
        sigs[2].panelIndex = PANEL_SIZE;
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelIndexOutOfBounds.selector, PANEL_SIZE));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        // Seat 0's signature presented as seat 2's.
        sigs = _sigs(id, true, _seats(0, 1, 4));
        sigs[2] = ISecurityStaking.VerdictSignature(2, sigs[0].signature);
        _expectBadSig(panelSigners[2]);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        _assertDisputed(id);
        // More than the threshold, ascending: fine.
        uint256[] memory four = new uint256[](4);
        (four[0], four[1], four[2], four[3]) = (0, 2, 3, 4);
        sigs = _sigs(id, true, four);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    function test_Neg_panelMustBeTheSnapshottedOne() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 4));

        // Reordered seats.
        address[] memory signers = panelSigners;
        uint256[] memory agentIds = panelAgentIds;
        (signers[0], signers[1]) = (signers[1], signers[0]);
        (agentIds[0], agentIds[1]) = (agentIds[1], agentIds[0]);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(id, true, signers, agentIds, sigs);

        // A seat swapped for an attacker that really is an ERC-8004 agent.
        (address mallory, uint256 malloryKey) = makeAddrAndKey("mallory");
        uint256 malloryAgent = _registerAgent(mallory);
        signers = panelSigners;
        agentIds = panelAgentIds;
        signers[2] = mallory;
        agentIds[2] = malloryAgent;
        sigs[2] = _vsig(2, malloryKey, staking.hashVerdict(id, true));
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(id, true, signers, agentIds, sigs);

        // A truncated panel and mismatched lengths.
        address[] memory three = new address[](3);
        uint256[] memory threeIds = new uint256[](3);
        for (uint256 i = 0; i < 3; ++i) {
            (three[i], threeIds[i]) = (panelSigners[i], panelAgentIds[i]);
        }
        sigs = _sigs(id, true, _seats(0, 1, 2));
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(id, true, three, threeIds, sigs);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(id, true, panelSigners, threeIds, sigs);

        _assertDisputed(id);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Neg_insufficientQuorum() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);

        ISecurityStaking.VerdictSignature[] memory none = new ISecurityStaking.VerdictSignature[](0);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 0, THRESHOLD));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, none);

        ISecurityStaking.VerdictSignature[] memory two = _sigs(id, true, _seats(0, 4));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 2, THRESHOLD));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, two);

        // Two honest seats for "upheld" and one for "rejected" is not a quorum for either outcome.
        ISecurityStaking.VerdictSignature[] memory mixed = _sigs(id, true, _seats(0, 1, 2));
        mixed[2] = _vsig(2, panelKeys[2], staking.hashVerdict(id, false));
        _expectBadSig(panelSigners[2]);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, mixed);
        _expectBadSig(panelSigners[0]);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, mixed);

        // Two seats plus a non-member's signature in a seat.
        (, uint256 malloryKey) = makeAddrAndKey("mallory");
        mixed[2] = _vsig(2, malloryKey, staking.hashVerdict(id, true));
        _expectBadSig(panelSigners[2]);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, mixed);

        // Nothing moved.
        _assertDisputed(id);
        assertEq(staking.claimable(challenger, address(usdc)), 0);
        assertEq(staking.claimable(treasury, address(usdc)), 0);
        assertEq(usdc.balanceOf(address(staking)), 1_100e6);

        _resolve(id, true);
        assertEq(staking.claimable(challenger, address(usdc)), 800e6);
    }

    // ------------------------------------------ parties trying to judge

    /// @dev The original auditor sits on the panel. It may stake (4 other seats remain for a
    ///      3-seat quorum) but its seat can never be counted on its own position.
    function test_AntiCollusion_originalAuditorCannotJudgeOwnCommit() public {
        address seat0 = panelSigners[0];
        uint256 id = _stakeAs(seat0, headCommit, usdc, 1_000e6);
        _dispute(id);

        // The auditor votes to reject the challenge against itself.
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, false, _seats(0, 1, 2));
        _expectConflicted(seat0);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
        // Even with a full quorum of others next to it, a conflicted seat voids the submission.
        uint256[] memory four = new uint256[](4);
        (four[0], four[1], four[2], four[3]) = (0, 1, 2, 3);
        sigs = _sigs(id, false, four);
        _expectConflicted(seat0);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);

        _assertDisputed(id);
        sigs = _sigs(id, true, _seats(1, 2, 3));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(staking.claimable(seat0, address(usdc)), 0);
        assertEq(staking.claimable(challenger, address(usdc)), 800e6);
    }

    /// @dev The same seat is free to judge somebody else's position on the same commit.
    function test_AntiCollusion_auditorSeatMayJudgeOtherPositionsOnly() public {
        address seat0 = panelSigners[0];
        uint256 own = _stakeAs(seat0, headCommit, usdc, 1_000e6);
        uint256 other = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(own);
        _dispute(other);

        _resolve(other, true); // seats 0, 1, 4
        assertEq(uint8(_state(other)), uint8(ISecurityStaking.PositionState.SLASHED));
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(own, false, _seats(0, 1, 4));
        _expectConflicted(seat0);
        staking.resolveDispute(own, false, panelSigners, panelAgentIds, sigs);
    }

    function test_AntiCollusion_challengerCannotJudgeOwnChallenge() public {
        address seat1 = panelSigners[1];
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _commitAs(seat1, id);
        _revealAs(seat1, id);

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(1, 2, 3));
        _expectConflicted(seat1);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs = _sigs(id, false, _seats(0, 2, 4));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.claimable(seat1, address(usdc)), 0, "rejected: bond forfeited");
    }

    /// @dev The ERC-1271 seat wallet challenges through `execute`; its own seat is conflicted.
    function test_AntiCollusion_walletSeatChallengerCannotJudgeOwnChallenge() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _walletChallenge(id, 100e6);

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 4));
        _expectConflicted(address(seatWallet));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs = _sigs(id, true, _seats(0, 1, 2));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(staking.claimable(address(seatWallet), address(usdc)), 800e6);
    }

    function _walletExec(address target, bytes memory data) private {
        vm.prank(vm.addr(panelKeys[4]));
        seatWallet.execute(target, data);
    }

    function _walletChallenge(uint256 id, uint256 bond) private {
        usdc.mint(address(seatWallet), bond);
        bytes32 commitment = staking.computeCommitment(id, address(seatWallet), EVIDENCE, SALT);
        _walletExec(address(usdc), abi.encodeWithSelector(usdc.approve.selector, address(staking), bond));
        _walletExec(address(staking), abi.encodeCall(ISecurityStaking.commitChallenge, (id, commitment)));
        skip(1);
        _walletExec(
            address(staking), abi.encodeCall(ISecurityStaking.revealChallenge, (id, EVIDENCE, SALT, EVIDENCE_URI))
        );
    }

    /// @dev Auditor on seat 0 and challenger on seat 1 collude to settle between themselves:
    ///      neither seat counts, and the three remaining seats decide.
    function test_AntiCollusion_auditorAndChallengerBothOnPanel() public {
        address seat0 = panelSigners[0];
        address seat1 = panelSigners[1];
        uint256 id = _stakeAs(seat0, headCommit, usdc, 1_000e6);
        _commitAs(seat1, id);
        _revealAs(seat1, id);

        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 2));
        _expectConflicted(seat0);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        sigs = _sigs(id, true, _seats(1, 2, 3));
        _expectConflicted(seat1);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        sigs = _sigs(id, true, _seats(2, 3));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 2, THRESHOLD));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs = _sigs(id, false, _seats(2, 3, 4));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    /// @dev SS-02 end to end: a party that sits on the panel may not take a seat out of play when
    ///      that would leave fewer than N usable seats, so a dispute can never be made undecidable
    ///      (and refunded by timeout) from the inside.
    function test_AntiCollusion_partyCannotStarveTheQuorum() public {
        address seat0 = panelSigners[0];
        address seat1 = panelSigners[1];
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 4);

        uint256 id = _stakeAs(seat0, headCommit, usdc, 1_000e6); // 4 usable seats left: allowed
        _fund(usdc, seat1, 100e6);
        bytes32 commitment = staking.computeCommitment(id, seat1, EVIDENCE, SALT);
        _expectConflicted(seat1);
        vm.prank(seat1);
        staking.commitChallenge(id, commitment);
        assertEq(usdc.balanceOf(seat1), 100e6, "no bond taken");

        // An outsider challenges; the four remaining seats can still decide.
        _dispute(id);
        uint256[] memory four = new uint256[](4);
        (four[0], four[1], four[2], four[3]) = (1, 2, 3, 4);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, four);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));

        // 5-of-5: no seat signer may stake at all, an outsider may.
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 5);
        _fund(usdc, seat0, 1_000e6);
        _expectConflicted(seat0);
        vm.prank(seat0);
        staking.stake(headCommit, address(usdc), 1_000e6);
        uint256 id2 = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _fund(usdc, seat1, 100e6);
        commitment = staking.computeCommitment(id2, seat1, EVIDENCE, SALT);
        _expectConflicted(seat1);
        vm.prank(seat1);
        staking.commitChallenge(id2, commitment);
    }

    /// @dev The auditor does not sit on the panel itself: it owns the ERC-8004 agent of a seat and
    ///      lets a puppet key (the agent wallet) sign. The seat is traced to its controller.
    function test_AntiCollusion_auditorControlledAgentSeatIsConflicted() public {
        (address puppet, uint256 puppetKey) = makeAddrAndKey("puppet");
        uint256 agentId = _registerAgent(auditor);
        _setAgentWallet(auditor, agentId, puppet, puppetKey);

        address[] memory signers = new address[](3);
        uint256[] memory agentIds = new uint256[](3);
        (signers[0], agentIds[0]) = (puppet, agentId);
        (signers[1], agentIds[1]) = (panelSigners[1], panelAgentIds[1]);
        (signers[2], agentIds[2]) = (panelSigners[2], panelAgentIds[2]);
        _installPanel(signers, agentIds, 2);

        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);
        bytes32 rejected = staking.hashVerdict(id, false);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](2);
        sigs[0] = _vsig(0, puppetKey, rejected);
        sigs[1] = _vsig(1, panelKeys[1], rejected);
        _expectConflicted(puppet);
        staking.resolveDispute(id, false, signers, agentIds, sigs);

        // The same trick from the challenger's side: the challenger buys the agent.
        vm.prank(auditor);
        identity.transferFrom(auditor, challenger, agentId);
        _setAgentWallet(challenger, agentId, puppet, puppetKey);
        bytes32 upheld = staking.hashVerdict(id, true);
        sigs[0] = _vsig(0, puppetKey, upheld);
        sigs[1] = _vsig(1, panelKeys[1], upheld);
        _expectConflicted(puppet);
        staking.resolveDispute(id, true, signers, agentIds, sigs);

        sigs[0] = _vsig(1, panelKeys[1], upheld);
        sigs[1] = _vsig(2, panelKeys[2], upheld);
        staking.resolveDispute(id, true, signers, agentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    // ------------------------------------------- repeated agent identity

    function test_AntiCollusion_repeatedAgentIdentityPanelIsRefused() public {
        MockDisputeResolver r = new MockDisputeResolver(address(identity), feeRecipient);
        address[] memory signers = new address[](3);
        uint256[] memory agentIds = new uint256[](3);
        for (uint256 i = 0; i < 3; ++i) {
            (signers[i], agentIds[i]) = (panelSigners[i], panelAgentIds[i]);
        }

        // One agent id on two seats.
        agentIds[2] = agentIds[0];
        r.setPanel(signers, agentIds);
        vm.expectRevert(ISecurityStaking.PanelInvalid.selector);
        vm.prank(owner);
        staking.setDisputeResolver(address(r), 2);

        // One signer on two seats.
        agentIds[2] = panelAgentIds[2];
        signers[2] = signers[0];
        r.setPanel(signers, agentIds);
        vm.expectRevert(ISecurityStaking.PanelInvalid.selector);
        vm.prank(owner);
        staking.setDisputeResolver(address(r), 2);

        // A minority threshold would let one controller decide.
        signers[2] = panelSigners[2];
        r.setPanel(signers, agentIds);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 1, 3));
        vm.prank(owner);
        staking.setDisputeResolver(address(r), 1);
        assertEq(staking.disputeResolver(), address(resolver));

        // The resolver in use degrades its panel after it was accepted: new stakes stop with an
        // explicit error, and the position opened before is still resolved by its snapshot.
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        address[] memory dup = panelSigners;
        uint256[] memory dupIds = panelAgentIds;
        dupIds[4] = dupIds[3];
        resolver.setPanel(dup, dupIds);
        _fund(usdc, auditor2, 1_000e6);
        vm.expectRevert(ISecurityStaking.PanelInvalid.selector);
        vm.prank(auditor2);
        staking.stake(headCommit, address(usdc), 1_000e6);
        _dispute(id);
        _resolve(id, true);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    /// @dev SS-03 end to end: one controller behind two seats (it owns both agents and signs for
    ///      the second through an agent wallet) is one vote, not two.
    function test_AntiCollusion_oneControllerBehindTwoSeatsCountsOnce() public {
        (address whale, uint256 whaleKey) = makeAddrAndKey("whale");
        (address sock, uint256 sockKey) = makeAddrAndKey("sockpuppet");
        uint256 agentA = _registerAgent(whale);
        uint256 agentB = _registerAgent(whale);
        _setAgentWallet(whale, agentB, sock, sockKey);

        address[] memory signers = new address[](3);
        uint256[] memory agentIds = new uint256[](3);
        (signers[0], agentIds[0]) = (whale, agentA);
        (signers[1], agentIds[1]) = (sock, agentB);
        (signers[2], agentIds[2]) = (panelSigners[2], panelAgentIds[2]);
        _installPanel(signers, agentIds, 2);

        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](2);
        sigs[0] = _vsig(0, whaleKey, digest);
        sigs[1] = _vsig(1, sockKey, digest);
        _expectConflicted(sock);
        staking.resolveDispute(id, true, signers, agentIds, sigs);
        _assertDisputed(id);

        sigs[1] = _vsig(2, panelKeys[2], digest);
        staking.resolveDispute(id, true, signers, agentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    /// @dev A seat that gave its ERC-8004 agent away (sold it, here to the auditor) has no
    ///      authority left: identity is read at resolution time, not at snapshot time.
    function test_AntiCollusion_seatWithoutItsAgentCannotSign() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, false, _seats(0, 1, 2));

        vm.prank(panelSigners[1]);
        identity.transferFrom(panelSigners[1], auditor, panelAgentIds[1]);
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.SignerNotAgentAuthority.selector, panelSigners[1], panelAgentIds[1])
        );
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);

        // To a neutral third party: still no authority for the old seat signer.
        vm.prank(auditor);
        identity.transferFrom(auditor, stranger, panelAgentIds[1]);
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.SignerNotAgentAuthority.selector, panelSigners[1], panelAgentIds[1])
        );
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);

        sigs = _sigs(id, false, _seats(0, 2, 3));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    /// @dev The ERC-1271 seat rotates its key: verdicts signed with the old key stop counting.
    function test_AntiCollusion_rotatedWalletSeatOldKeyIsDead() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 1, 4));

        (address fresh, uint256 freshKey) = makeAddrAndKey("seat4-rotated");
        vm.prank(vm.addr(panelKeys[4]));
        seatWallet.rotateSigner(fresh);
        _expectBadSig(address(seatWallet));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs[2] = _vsig(4, freshKey, staking.hashVerdict(id, true));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    function test_AntiCollusion_adapterRefusesSelfBenchmarksAndForeignAgents() public {
        uint256 agentId = _registerAgent(auditor);
        uint256 second = _registerAgent(auditor);
        uint256 subject = _registerAgent(alice);

        // Somebody else's agent.
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), agentId, stranger
            )
        );
        vm.prank(stranger);
        adapter.attest(address(identity), agentId, headCommit, bytes32(0), bytes32(0), "");

        IAgentReputationAdapter.BenchmarkInput memory input = _benchmarkInput(agentId, subject, headCommit);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NotAgentAuthority.selector, address(identity), agentId, stranger
            )
        );
        vm.prank(stranger);
        adapter.submitBenchmark(input);

        // An agent benchmarking itself, and one controller benchmarking its second agent.
        input = _benchmarkInput(agentId, agentId, headCommit);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, agentId));
        vm.prank(auditor);
        adapter.submitBenchmark(input);
        input = _benchmarkInput(agentId, second, headCommit);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, second));
        vm.prank(auditor);
        adapter.submitBenchmark(input);
        // The subject's owner made the caller its operator: still the same controller.
        vm.prank(alice);
        identity.setApprovalForAll(auditor, true);
        input = _benchmarkInput(agentId, subject, headCommit);
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, agentId, subject));
        vm.prank(auditor);
        adapter.submitBenchmark(input);
        vm.prank(alice);
        identity.setApprovalForAll(auditor, false);

        // An agent id of one identity namespace used with another namespace's reputation registry.
        MockERC8004Identity identity2 = new MockERC8004Identity();
        MockERC8004Reputation reputation2 = new MockERC8004Reputation(address(identity2));
        input.reputationRegistry = address(reputation2);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAgentReputationAdapter.NamespaceMismatch.selector, address(identity), address(identity2)
            )
        );
        vm.prank(auditor);
        adapter.submitBenchmark(input);
        input.reputationRegistry = stranger;
        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.RegistryNotContract.selector, stranger));
        vm.prank(auditor);
        adapter.submitBenchmark(input);

        assertEq(adapter.attestationCount(), 0);
        assertEq(adapter.benchmarkCount(), 0);
        assertEq(reputation.getLastIndex(subject, address(adapter)), 0);
        assertEq(reputation2.getLastIndex(subject, address(adapter)), 0);

        input = _benchmarkInput(agentId, subject, headCommit);
        vm.prank(auditor);
        adapter.submitBenchmark(input);
        assertEq(reputation.getLastIndex(subject, address(adapter)), 1);
    }

    // -------------------------------------------------------- front-running

    /// @dev A watcher copies the whistleblower's commitment from the mempool and lands first.
    ///      The commitment names the challenger, so the copy can never be revealed; the copier
    ///      loses its bond to the treasury, the time it held the slot is added to the window, and
    ///      the whistleblower then challenges and wins.
    function test_FrontRun_copiedCommitmentIsWorthlessAndCostsTheBond() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        skip(6 days + 23 hours); // one hour before the window closes

        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        address copier = makeAddr("copier");
        _fund(usdc, copier, 100e6);
        _fund(usdc, challenger, 100e6);
        vm.prank(copier);
        staking.commitChallenge(id, commitment);

        // The whistleblower's own transaction now fails: one challenge at a time.
        vm.expectRevert(
            abi.encodeWithSelector(
                ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED
            )
        );
        vm.prank(challenger);
        staking.commitChallenge(id, commitment);

        skip(1);
        // The copier knows nothing; and even once evidence and salt are public it cannot reveal.
        vm.expectRevert(ISecurityStaking.CommitmentMismatch.selector);
        vm.prank(copier);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        // Nobody reveals for it either.
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.NotChallenger.selector, challenger));
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        // The auditor cannot use the blocked slot to leave, although the original deadline passes.
        skip(1 days);
        assertGt(_now(), deadline0);
        vm.expectRevert(
            abi.encodeWithSelector(
                ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED
            )
        );
        vm.prank(auditor);
        staking.release(id);

        staking.expireChallenge(id);
        assertEq(staking.claimable(treasury, address(usdc)), 100e6, "copier's bond forfeited");
        assertEq(staking.claimable(copier, address(usdc)), 0);
        uint64 deadline1 = staking.getPosition(id).challengeDeadline;
        // The slot was taken one hour before the window closed: the hour that was left is less than
        // the minimum a reopened window has, so the window is a full day from now.
        assertEq(uint256(deadline1), _now() + 1 days, "a reopened window is at least a day");
        assertGt(deadline1, deadline0 + 1 days + 1, "more than the blocked time is given back");
        assertLt(_now(), deadline1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadline1));
        vm.prank(auditor);
        staking.release(id);

        // Round 2: the round-1 commitment is stale, a fresh one works.
        bytes32 commitment2 = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        assertTrue(commitment2 != commitment);
        vm.prank(challenger);
        staking.commitChallenge(id, commitment2);
        _revealAs(challenger, id);
        _resolve(id, true);
        assertEq(staking.claimable(challenger, address(usdc)), 800e6);
    }

    /// @dev Reveal in the block of the commit is refused, so a commitment and its evidence are
    ///      never public in the same block; and a third party cannot reveal for the challenger.
    function test_FrontRun_revealNeedsALaterBlockAndTheChallenger() public {
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _commitAs(challenger, id);
        vm.expectRevert(ISecurityStaking.RevealTooEarly.selector);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        skip(1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.NotChallenger.selector, auditor));
        vm.prank(auditor);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
        _assertDisputed(id);
    }

    /// @dev SS-01 end to end: the owner orders a friendly panel in front of a stake. A staker that
    ///      pinned the terms it reviewed is not moved onto the new panel.
    function test_FrontRun_ownerSwapsPanelInFrontOfStake() public {
        bytes32 reviewed = staking.currentTermsHash();
        _fund(usdc, auditor, 2_000e6);

        (address crony, uint256 cronyKey) = makeAddrAndKey("crony");
        uint256 cronyAgent = _registerAgent(crony);
        address[] memory signers = new address[](1);
        uint256[] memory agentIds = new uint256[](1);
        (signers[0], agentIds[0]) = (crony, cronyAgent);
        MockDisputeResolver friendly = _installPanel(signers, agentIds, 1);

        bytes32 actual = staking.currentTermsHash();
        assertTrue(actual != reviewed);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TermsChanged.selector, reviewed, actual));
        vm.prank(auditor);
        staking.stakeWithTerms(headCommit, address(usdc), 1_000e6, reviewed);
        assertEq(usdc.balanceOf(auditor), 2_000e6);

        // Each term is pinned: treasury, fee, period, threshold and the resolver's own panel.
        vm.startPrank(owner);
        staking.setDisputeResolver(address(resolver), THRESHOLD);
        assertEq(staking.currentTermsHash(), reviewed);
        staking.setTreasury(stranger);
        assertTrue(staking.currentTermsHash() != reviewed);
        staking.setTreasury(treasury);
        staking.tuneEconomicParams(100e6, 7 days, 501);
        assertTrue(staking.currentTermsHash() != reviewed);
        staking.tuneEconomicParams(100e6, 7 days - 1, 500);
        assertTrue(staking.currentTermsHash() != reviewed);
        staking.tuneEconomicParams(100e6, 7 days, 500);
        staking.setDisputeResolver(address(resolver), 4);
        assertTrue(staking.currentTermsHash() != reviewed);
        staking.setDisputeResolver(address(resolver), THRESHOLD);
        vm.stopPrank();
        resolver.setFeeRecipient(stranger);
        assertTrue(staking.currentTermsHash() != reviewed);
        resolver.setFeeRecipient(feeRecipient);
        // minStake is not a term of an open position (it only gates entry).
        vm.prank(owner);
        staking.tuneEconomicParams(10e6, 7 days, 500);
        assertEq(staking.currentTermsHash(), reviewed);

        vm.prank(auditor);
        uint256 id = staking.stakeWithTerms(headCommit, address(usdc), 1_000e6, reviewed);

        // The owner swaps again after the stake: the position keeps its panel, and the crony's
        // signature decides nothing.
        vm.prank(owner);
        staking.setDisputeResolver(address(friendly), 1);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](1);
        sigs[0] = _vsig(0, cronyKey, staking.hashVerdict(id, false));
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDispute(id, false, signers, agentIds, sigs);
        _resolve(id, true);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    /// @dev A signed push races a direct push by the owner: the loser is refused as stale instead
    ///      of forking history, and a relayer cannot change who the author is.
    function test_FrontRun_stalePushAndRelayerCannotRewriteHistory() public {
        bytes32 repoA = _createRepo(alice, "alice/a", bytes32(0), IModelRegistry.ModelRelation.BASE);
        uint256 deadline = _now() + 1 hours;
        bytes memory sig = _pushSig(registry, aliceKey, alice, repoA, "bafy-signed", "", deadline);

        vm.prank(alice);
        bytes32 direct = registry.pushCommit(repoA, bytes32(0), "bafy-direct", "");
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.ParentMismatch.selector, repoA, direct, bytes32(0)));
        vm.prank(relayer);
        registry.pushCommitBySig(repoA, bytes32(0), "bafy-signed", "", alice, deadline, sig);
        // Rebasing the signed push onto the new head is not what was signed.
        vm.expectRevert(IModelRegistry.InvalidSignature.selector);
        vm.prank(relayer);
        registry.pushCommitBySig(repoA, direct, "bafy-signed", "", alice, deadline, sig);
        // The relayer claiming authorship.
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, repoA, relayer));
        vm.prank(relayer);
        registry.pushCommitBySig(repoA, direct, "bafy-signed", "", relayer, deadline, sig);

        assertEq(registry.commitCount(repoA), 1);
        assertEq(registry.headOf(repoA), direct);

        // Slug squatting in front of a derivative does not change the victim's lineage options.
        bytes32 squatted = _createRepo(stranger, "alice/a-ft", repoA, IModelRegistry.ModelRelation.FINETUNE);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.RepoAlreadyExists.selector, squatted));
        vm.prank(alice);
        registry.createRepo("alice/a-ft", repoA, IModelRegistry.ModelRelation.FINETUNE);
        vm.expectRevert(abi.encodeWithSelector(IModelRegistry.NotRepoWriter.selector, repoA, stranger));
        vm.prank(stranger);
        registry.pushCommit(repoA, direct, "bafy-evil", "");
    }

    // ------------------------------------------------------ residual risk

    /// @dev RESIDUAL, documented in docs/audit/integration.md (INT-R1). The contract can compare
    ///      addresses, ERC-8004 owners and agent wallets. It cannot see who holds the key behind
    ///      an ERC-1271 seat. Here the challenger EOA is the key holder of the seat-4 wallet, and
    ///      the wallet's signature is counted. This is asserted as-is so a change in behaviour is
    ///      noticed; the mitigation is the panel directory's vetting plus the strict-majority
    ///      threshold (the other two signatures are still required).
    function test_Residual_keyHolderBehindERC1271SeatIsNotVisibleOnChain() public {
        address keyHolder = vm.addr(panelKeys[4]);
        uint256 id = _stakeAs(auditor, headCommit, usdc, 1_000e6);
        _commitAs(keyHolder, id);
        _revealAs(keyHolder, id);

        // Alone (plus one more) it is still short of the quorum.
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, _seats(0, 4));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 2, THRESHOLD));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs = _sigs(id, true, _seats(0, 1, 4));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }
}
