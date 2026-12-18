// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../mocks/MockERC8004Reputation.sol";

/// @notice Shared fixture of the cross-contract suite. The three contracts under test are the real
///         implementations, wired the way they are deployed: one ModelRegistry, and a
///         SecurityStaking and an AgentReputationAdapter bound to it. Only the things that are
///         external to the project are doubles, and each implements its documented ABI:
///         - `MockERC20` (ERC-20 + decimals) for the stablecoins,
///         - `MockERC8004Identity` (IERC8004Identity, an ERC-721) and `MockERC8004Reputation`
///           (IERC8004Reputation) for the ERC-8004 registries,
///         - `MockDisputeResolver` (IDisputeResolver) for the imd.fun panel directory,
///         - `MockERC1271Wallet` (IERC1271) for smart wallets.
///
///         Panel: 5 seats, threshold 3. Seats 0..3 are EOAs that own their ERC-8004 agent; seat 4
///         is an ERC-1271 wallet that owns its agent and signs through `isValidSignature`.
///         Repository `imd/base-model` (BASE) is owned by an ERC-1271 cold wallet and has one
///         commit, `headCommit`, pushed with `pushCommitBySig`.
abstract contract IntegrationBase is Test {
    uint256 internal constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 internal constant START = 1_800_000_000;
    uint256 internal constant THRESHOLD = 3;
    uint256 internal constant PANEL_SIZE = 5;

    bytes32 internal constant EVIDENCE = keccak256("evidence: backdoored weights shard 3");
    bytes32 internal constant SALT = keccak256("salt");
    string internal constant EVIDENCE_URI = "ipfs://bafy-evidence";
    string internal constant CID0 = "bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi";
    string internal constant LOG0 = "ipfs://bafy-changelog-0";

    ModelRegistry internal registry;
    SecurityStaking internal staking;
    AgentReputationAdapter internal adapter;

    MockERC8004Identity internal identity;
    MockERC8004Reputation internal reputation;
    MockDisputeResolver internal resolver;
    MockERC20 internal usdc;
    MockERC20 internal dai;

    address internal owner = makeAddr("stakingOwner");
    address internal treasury = makeAddr("treasury");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal auditor = makeAddr("auditor");
    address internal auditor2 = makeAddr("auditor2");
    address internal challenger = makeAddr("challenger");
    address internal sponsor = makeAddr("sponsor");
    address internal stranger = makeAddr("stranger");
    address internal relayer = makeAddr("relayer");

    // Repository roles: an ERC-1271 cold owner wallet and an ERC-1271 hot maintainer wallet.
    address internal coldSigner;
    uint256 internal coldKey;
    address internal hotSigner;
    uint256 internal hotKey;
    MockERC1271Wallet internal coldWallet;
    MockERC1271Wallet internal hotWallet;

    // Panel. `panelKeys[i]` signs for seat i; seat 4's key is the signer of `seatWallet`.
    uint256[] internal panelKeys;
    address[] internal panelSigners;
    uint256[] internal panelAgentIds;
    MockERC1271Wallet internal seatWallet;

    bytes32 internal baseRepo;
    bytes32 internal headCommit;

    /// @dev Kept as three small steps: one large body does not fit the stack when the suite is
    ///      built for `forge coverage --ir-minimum` and a derived contract calls `super.setUp()`.
    function setUp() public virtual {
        vm.chainId(SEPOLIA_CHAIN_ID);
        vm.warp(START);
        _deployHub();
        _configureStaking();
        _createBaseRepo();
    }

    function _deployHub() private {
        registry = new ModelRegistry();
        staking = new SecurityStaking(owner, treasury, address(registry));
        adapter = new AgentReputationAdapter(address(registry));
        identity = new MockERC8004Identity();
        reputation = new MockERC8004Reputation(address(identity));
        resolver = new MockDisputeResolver(address(identity), feeRecipient);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        dai = new MockERC20("Dai", "DAI", 18);
    }

    function _configureStaking() private {
        _buildPanel();
        resolver.setPanel(panelSigners, panelAgentIds);
        vm.startPrank(owner);
        staking.addSupportedStablecoin(address(usdc));
        staking.addSupportedStablecoin(address(dai));
        staking.setDisputeResolver(address(resolver), THRESHOLD);
        vm.stopPrank();
    }

    function _createBaseRepo() private {
        (coldSigner, coldKey) = makeAddrAndKey("coldSigner");
        (hotSigner, hotKey) = makeAddrAndKey("hotSigner");
        coldWallet = new MockERC1271Wallet(coldSigner);
        hotWallet = new MockERC1271Wallet(hotSigner);
        bytes memory create = abi.encodeCall(
            IModelRegistry.createRepo, ("imd/base-model", bytes32(0), IModelRegistry.ModelRelation.BASE)
        );
        vm.prank(coldSigner);
        coldWallet.execute(address(registry), create);
        baseRepo = registry.repoIdOf("imd/base-model");
        headCommit = _pushBySig(coldKey, address(coldWallet), baseRepo, CID0, LOG0);
    }

    function _buildPanel() private {
        for (uint256 i = 0; i < PANEL_SIZE - 1; ++i) {
            (address signer, uint256 key) = makeAddrAndKey(string.concat("seat", vm.toString(i)));
            _seat(signer, key, _registerAgent(signer));
        }
        (address walletSigner, uint256 walletKey) = makeAddrAndKey("seat4-wallet-signer");
        seatWallet = new MockERC1271Wallet(walletSigner);
        _seat(address(seatWallet), walletKey, _registerWalletAgent(walletSigner));
    }

    function _seat(address signer, uint256 key, uint256 agentId) private {
        panelKeys.push(key);
        panelSigners.push(signer);
        panelAgentIds.push(agentId);
    }

    function _registerWalletAgent(address walletSigner) private returns (uint256) {
        bytes memory call = abi.encodeWithSignature("register()");
        vm.prank(walletSigner);
        return abi.decode(seatWallet.execute(address(identity), call), (uint256));
    }

    // ------------------------------------------------------------------ time

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    // -------------------------------------------------------------- registry

    function _createRepo(address who, string memory slug, bytes32 base, IModelRegistry.ModelRelation relation)
        internal
        returns (bytes32 repoId)
    {
        vm.prank(who);
        repoId = registry.createRepo(slug, base, relation);
    }

    function _push(address who, bytes32 repoId, string memory cid) internal returns (bytes32 commitHash) {
        bytes32 parent = registry.headOf(repoId);
        vm.prank(who);
        commitHash = registry.pushCommit(repoId, parent, cid, "");
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev A PushCommit signature of `key` for `signer` (an EOA, or an ERC-1271 wallet `key` signs for)
    ///      on top of the repository's current head.
    function _pushSig(
        ModelRegistry reg,
        uint256 key,
        address signer,
        bytes32 repoId,
        string memory cid,
        string memory uri,
        uint256 deadline
    ) internal view returns (bytes memory) {
        return _sign(key, reg.hashPushCommit(repoId, reg.headOf(repoId), cid, uri, signer, deadline));
    }

    struct PushArgs {
        bytes32 repoId;
        bytes32 parent;
        string cid;
        string uri;
        address signer;
        uint256 deadline;
    }

    /// @dev Sign and relay a push; the relayer is an unrelated account. The arguments travel in
    ///      one memory struct so the helper also fits the stack of an unoptimised coverage build.
    function _pushBySig(uint256 key, address signer, bytes32 repoId, string memory cid, string memory uri)
        internal
        returns (bytes32)
    {
        PushArgs memory a = PushArgs(repoId, registry.headOf(repoId), cid, uri, signer, _now() + 1 hours);
        return _relayPush(a, _sign(key, _pushDigestOf(a)));
    }

    function _pushDigestOf(PushArgs memory a) private view returns (bytes32) {
        return registry.hashPushCommit(a.repoId, a.parent, a.cid, a.uri, a.signer, a.deadline);
    }

    function _relayPush(PushArgs memory a, bytes memory sig) private returns (bytes32) {
        vm.prank(relayer);
        return registry.pushCommitBySig(a.repoId, a.parent, a.cid, a.uri, a.signer, a.deadline, sig);
    }

    // --------------------------------------------------------------- staking

    function _fund(MockERC20 token, address who, uint256 amount) internal {
        token.mint(who, amount);
        vm.prank(who);
        token.approve(address(staking), type(uint256).max);
    }

    function _stakeAs(address who, bytes32 commit, MockERC20 token, uint256 amount) internal returns (uint256 id) {
        _fund(token, who, amount);
        vm.prank(who);
        id = staking.stake(commit, address(token), amount);
    }

    function _bounty(bytes32 commit, MockERC20 token, uint256 amount) internal {
        _fund(token, sponsor, amount);
        vm.prank(sponsor);
        staking.fundBounty(commit, address(token), amount);
    }

    function _commitAs(address who, uint256 id) internal {
        ISecurityStaking.Position memory p = staking.getPosition(id);
        _fund(MockERC20(p.token), who, p.bond);
        bytes32 commitment = staking.computeCommitment(id, who, EVIDENCE, SALT);
        vm.prank(who);
        staking.commitChallenge(id, commitment);
    }

    function _revealAs(address who, uint256 id) internal {
        skip(1);
        vm.prank(who);
        staking.revealChallenge(id, EVIDENCE, SALT, EVIDENCE_URI);
    }

    function _dispute(uint256 id) internal {
        _commitAs(challenger, id);
        _revealAs(challenger, id);
    }

    function _seats(uint256 a, uint256 b) internal pure returns (uint256[] memory s) {
        s = new uint256[](2);
        (s[0], s[1]) = (a, b);
    }

    function _seats(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory s) {
        s = new uint256[](3);
        (s[0], s[1], s[2]) = (a, b, c);
    }

    /// @dev Signatures of `seats` (in the given order, valid or not) over `digest`.
    function _sigsOver(bytes32 digest, uint256[] memory seats)
        internal
        view
        returns (ISecurityStaking.VerdictSignature[] memory sigs)
    {
        sigs = new ISecurityStaking.VerdictSignature[](seats.length);
        for (uint256 i = 0; i < seats.length; ++i) {
            sigs[i] = ISecurityStaking.VerdictSignature(seats[i], _sign(panelKeys[seats[i]], digest));
        }
    }

    function _sigs(uint256 id, bool upheld, uint256[] memory seats)
        internal
        view
        returns (ISecurityStaking.VerdictSignature[] memory)
    {
        return _sigsOver(staking.hashVerdict(id, upheld), seats);
    }

    /// @dev Resolve with seats 0, 1 and the ERC-1271 seat 4, relayed by an unrelated account.
    function _resolve(uint256 id, bool upheld) internal {
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, upheld, _seats(0, 1, 4));
        vm.prank(relayer);
        staking.resolveDispute(id, upheld, panelSigners, panelAgentIds, sigs);
    }

    function _state(uint256 id) internal view returns (ISecurityStaking.PositionState) {
        return staking.getPosition(id).state;
    }

    function _withdraw(address who, MockERC20 token) internal returns (uint256 amount) {
        if (staking.claimable(who, address(token)) == 0) return 0;
        vm.prank(who);
        amount = staking.withdraw(address(token));
    }

    function _assertSolvent(MockERC20 token) internal view {
        assertEq(token.balanceOf(address(staking)), staking.totalAccounted(address(token)), "balance == accounted");
    }

    // --------------------------------------------------------------- adapter

    function _registerAgent(address who) internal returns (uint256 agentId) {
        vm.prank(who);
        agentId = identity.register();
    }

    function _benchmarkInput(uint256 agentId, uint256 subjectAgentId, bytes32 commit)
        internal
        view
        returns (IAgentReputationAdapter.BenchmarkInput memory input)
    {
        input.identityRegistry = address(identity);
        input.reputationRegistry = address(reputation);
        input.agentId = agentId;
        input.subjectAgentId = subjectAgentId;
        input.commitHash = commit;
        input.value = 9_275;
        input.valueDecimals = 2;
        input.resultHash = keccak256("result");
        input.benchmarkTag = "mmlu";
        input.resultURI = "ipfs://bafy-result";
    }
}
