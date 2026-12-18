// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {Deploy} from "../../script/deploy/Deploy.s.sol";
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

/// @notice Stand-in for the launcher's factory, for tests only: it creates the three contracts in
///         launch order inside one transaction from creation code and ABI-encoded constructor
///         arguments, resolves the `$contract:ModelRegistry` reference to the address it has just
///         created, calls nothing afterwards and reverts as a whole when any creation fails.
contract LauncherLikeFactory {
    error CreationFailed(uint256 index, bytes reason);

    event Launched(address registry, address staking, address adapter);

    function launch(
        bytes calldata registryCode,
        bytes calldata stakingCode,
        bytes calldata adapterCode,
        address owner,
        address treasury
    ) external returns (address registry, address staking, address adapter) {
        registry = _create(0, registryCode);
        staking = _create(1, bytes.concat(stakingCode, abi.encode(owner, treasury, registry)));
        adapter = _create(2, bytes.concat(adapterCode, abi.encode(registry)));
        emit Launched(registry, staking, adapter);
    }

    function _create(uint256 index, bytes memory initCode) private returns (address created) {
        assembly ("memory-safe") {
            created := create(0, add(initCode, 0x20), mload(initCode))
        }
        if (created == address(0)) {
            bytes memory reason;
            assembly ("memory-safe") {
                reason := mload(0x40)
                mstore(reason, returndatasize())
                returndatacopy(add(reason, 0x20), 0, returndatasize())
                mstore(0x40, add(add(reason, 0x20), returndatasize()))
            }
            revert CreationFailed(index, reason);
        }
    }
}

/// @notice A contract that is not a ModelRegistry, to show what the constructors do and do not check.
contract NotARegistry {
    uint256 public marker = 1;
}

/// @notice Local deployment tests of script/deploy/Deploy.s.sol. Every address is derived inside the
///         test (`makeAddr`), none is a production identity; tokens, resolver and identity registry
///         are the repository's test doubles and are not part of the launch.
contract DeployTest is Test {
    uint256 internal constant SEPOLIA = 11155111;

    Deploy internal script;
    address internal owner = makeAddr("launch-owner");
    address internal treasury = makeAddr("launch-treasury");
    address internal stranger = makeAddr("stranger");
    address internal auditor = makeAddr("auditor");

    ModelRegistry internal registry;
    SecurityStaking internal staking;
    AgentReputationAdapter internal adapter;

    function setUp() public {
        vm.chainId(SEPOLIA);
        script = new Deploy();
        Deploy.Deployment memory d = script.run(owner, treasury);
        registry = d.registry;
        staking = d.staking;
        adapter = d.adapter;
    }

    // ------------------------------------------------------------ the launch

    function test_constants() public view {
        assertEq(script.SEPOLIA_CHAIN_ID(), 11155111);
        assertEq(script.DEPLOYMENT_COUNT(), 3);
    }

    function test_run_deploysExactlyThreeDistinctContracts() public view {
        assertGt(address(registry).code.length, 0);
        assertGt(address(staking).code.length, 0);
        assertGt(address(adapter).code.length, 0);
        assertTrue(address(registry) != address(staking));
        assertTrue(address(registry) != address(adapter));
        assertTrue(address(staking) != address(adapter));
    }

    function test_run_createsExactlyThreeContractsInOrderAndCallsNothingElse() public {
        // In a test, `vm.startBroadcast()` sends from the account that called the test.
        address sender = DEFAULT_SENDER;
        uint64 nonceBefore = vm.getNonce(sender);
        vm.recordLogs();
        Deploy.Deployment memory d = script.run(owner, treasury);

        assertEq(vm.getNonce(sender), nonceBefore + 3, "three creations, no other transaction");
        assertEq(address(d.registry), vm.computeCreateAddress(sender, nonceBefore));
        assertEq(address(d.staking), vm.computeCreateAddress(sender, nonceBefore + 1));
        assertEq(address(d.adapter), vm.computeCreateAddress(sender, nonceBefore + 2));

        // Only the SecurityStaking constructor emits: OwnershipTransferred and TreasurySet.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        assertEq(logs[0].emitter, address(d.staking));
        assertEq(logs[0].topics[0], keccak256("OwnershipTransferred(address,address)"));
        assertEq(logs[0].topics[2], bytes32(uint256(uint160(owner))));
        assertEq(logs[1].emitter, address(d.staking));
        assertEq(logs[1].topics[0], keccak256("TreasurySet(address,address)"));
        assertEq(logs[1].topics[2], bytes32(uint256(uint160(treasury))));
    }

    function test_run_constructorWiring() public view {
        assertEq(staking.modelRegistry(), address(registry));
        assertEq(adapter.modelRegistry(), address(registry));
        assertEq(staking.treasury(), treasury);
    }

    function test_run_deployerKeepsNoRole() public {
        // The broadcaster of setUp is the default sender; it is neither owner nor pending owner.
        assertTrue(staking.owner() != DEFAULT_SENDER);
        assertTrue(staking.owner() != address(script));
        assertTrue(staking.owner() != address(this));
        vm.prank(DEFAULT_SENDER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, DEFAULT_SENDER));
        staking.setTreasury(DEFAULT_SENDER);
    }

    function test_run_eip712DomainsBindSepoliaAndEachContract() public view {
        assertEq(registry.DOMAIN_SEPARATOR(), _domain("ModelRegistry", address(registry)));
        assertEq(staking.DOMAIN_SEPARATOR(), _domain("SecurityStaking", address(staking)));
    }

    function test_verifyAndCheck_acceptAFreshLaunch() public view {
        script.verify(Deploy.Deployment(registry, staking, adapter), owner, treasury);
        script.check(address(registry), address(staking), address(adapter), owner, treasury);
    }

    function testFuzz_run_anyNonZeroOwnerAndTreasury(address owner_, address treasury_) public {
        vm.assume(owner_ != address(0) && treasury_ != address(0));
        // The three contracts are created by the default sender at its next three nonces.
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        for (uint64 i = 0; i < 3; ++i) {
            address predicted = vm.computeCreateAddress(DEFAULT_SENDER, nonce + i);
            vm.assume(owner_ != predicted && treasury_ != predicted);
        }
        Deploy.Deployment memory d = script.run(owner_, treasury_);
        assertEq(d.staking.owner(), owner_);
        assertEq(d.staking.pendingOwner(), address(0));
        assertEq(d.staking.treasury(), treasury_);
        assertEq(d.staking.modelRegistry(), address(d.registry));
        assertEq(d.adapter.modelRegistry(), address(d.registry));
        assertEq(d.staking.minStake(), 100e6);
        assertEq(d.staking.challengePeriod(), 7 days);
        assertEq(d.staking.bountyFeeBps(), 500);
    }

    // ------------------------------------------------------------ wrong chain

    function test_run_revertsOnWrongChainBeforeAnyCreation() public {
        uint256[4] memory chains = [uint256(1), 31337, 4663, 11155112];
        for (uint256 i = 0; i < chains.length; ++i) {
            vm.chainId(chains[i]);
            uint64 nonce = vm.getNonce(DEFAULT_SENDER);
            vm.expectRevert(abi.encodeWithSelector(Deploy.WrongChain.selector, chains[i], SEPOLIA));
            script.run(owner, treasury);
            assertEq(vm.getNonce(DEFAULT_SENDER), nonce, "nothing was created");
        }
    }

    function testFuzz_run_revertsOnEveryOtherChain(uint64 chainId) public {
        vm.assume(chainId != SEPOLIA && chainId != 0);
        vm.chainId(chainId);
        vm.expectRevert(abi.encodeWithSelector(Deploy.WrongChain.selector, uint256(chainId), SEPOLIA));
        script.run(owner, treasury);
    }

    function test_wrongChainIsReportedBeforeInvalidArguments() public {
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(Deploy.WrongChain.selector, 1, SEPOLIA));
        script.run(address(0), address(0));
        vm.expectRevert(abi.encodeWithSelector(Deploy.WrongChain.selector, 1, SEPOLIA));
        script.preflight(address(0), address(0));
    }

    function test_requireSepolia_verify_check_revertOnWrongChain() public {
        script.requireSepolia();
        vm.chainId(1);
        bytes memory err = abi.encodeWithSelector(Deploy.WrongChain.selector, 1, SEPOLIA);
        vm.expectRevert(err);
        script.requireSepolia();
        vm.expectRevert(err);
        script.verify(Deploy.Deployment(registry, staking, adapter), owner, treasury);
        vm.expectRevert(err);
        script.check(address(registry), address(staking), address(adapter), owner, treasury);
    }

    // ------------------------------------------------- invalid launch inputs

    function test_run_withoutArgumentsReverts() public {
        vm.expectRevert(Deploy.MissingLaunchArguments.selector);
        script.run();
    }

    function test_run_revertsOnZeroOwner() public {
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        vm.expectRevert(Deploy.ZeroOwner.selector);
        script.run(address(0), treasury);
        assertEq(vm.getNonce(DEFAULT_SENDER), nonce);
    }

    function test_run_revertsOnZeroTreasury() public {
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        vm.expectRevert(Deploy.ZeroTreasury.selector);
        script.run(owner, address(0));
        assertEq(vm.getNonce(DEFAULT_SENDER), nonce);
    }

    function test_run_revertsWhenOwnerOrTreasuryIsAProjectContract() public {
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        address nextRegistry = vm.computeCreateAddress(DEFAULT_SENDER, nonce);
        address nextStaking = vm.computeCreateAddress(DEFAULT_SENDER, nonce + 1);
        address nextAdapter = vm.computeCreateAddress(DEFAULT_SENDER, nonce + 2);

        vm.expectRevert(abi.encodeWithSelector(Deploy.ProjectContractAsRole.selector, "owner", nextStaking));
        script.run(nextStaking, treasury);
        vm.expectRevert(abi.encodeWithSelector(Deploy.ProjectContractAsRole.selector, "owner", nextRegistry));
        script.run(nextRegistry, treasury);
        vm.expectRevert(abi.encodeWithSelector(Deploy.ProjectContractAsRole.selector, "treasury", nextAdapter));
        script.run(owner, nextAdapter);
        // The staking contract refuses itself as treasury in its own constructor, before the
        // script's check is reached. Last here: a revert inside the broadcast leaves it open.
        vm.expectRevert(ISecurityStaking.PayeeIsThisContract.selector);
        script.run(owner, nextStaking);
    }

    // ------------------------------------------- invalid constructor inputs

    function test_constructor_staking_zeroOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new SecurityStaking(address(0), treasury, address(registry));
    }

    function test_constructor_staking_zeroTreasury() public {
        vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        new SecurityStaking(owner, address(0), address(registry));
    }

    /// @dev The launch checks run each constructor on an empty chain, where `$contract:ModelRegistry`
    ///      is an address without code. The constructors must succeed there and make no call to it.
    function test_constructor_staking_registryNotDeployedYet() public {
        address future = makeAddr("no code here");
        vm.expectCall(future, "", 0);
        SecurityStaking s = new SecurityStaking(owner, owner, future);
        assertEq(s.modelRegistry(), future);
        assertEq(s.owner(), owner);
        assertEq(s.treasury(), owner);
    }

    function test_constructor_adapter_registryNotDeployedYet() public {
        address future = makeAddr("no code here");
        vm.expectCall(future, "", 0);
        assertEq(new AgentReputationAdapter(future).modelRegistry(), future);
    }

    /// @dev What the constructors used to refuse is refused at first use: a registry without code
    ///      never takes a stake, a bounty or an attestation, whatever the address.
    function testFuzz_firstUse_registryMustHaveCode(address notDeployed) public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockDisputeResolver resolver = _resolver();
        SecurityStaking s = new SecurityStaking(owner, treasury, notDeployed);
        AgentReputationAdapter a = new AgentReputationAdapter(notDeployed);
        vm.assume(notDeployed.code.length == 0);
        assumeNotPrecompile(notDeployed);

        vm.startPrank(owner);
        s.addSupportedStablecoin(address(usdc));
        s.setDisputeResolver(address(resolver), 2);
        vm.stopPrank();
        usdc.mint(auditor, 200e6);
        address identity = resolver.identityRegistry();

        vm.startPrank(auditor);
        usdc.approve(address(s), type(uint256).max);
        vm.expectRevert(bytes(""));
        s.stake(keccak256("c"), address(usdc), 100e6);
        vm.expectRevert(bytes(""));
        s.fundBounty(keccak256("c"), address(usdc), 100e6);
        vm.expectRevert(bytes(""));
        a.attest(identity, 1, keccak256("c"), bytes32(0), bytes32(0), "");
        vm.stopPrank();
        assertEq(usdc.balanceOf(auditor), 200e6);
        assertEq(s.positionCount(), 0);
        assertEq(a.attestationCount(), 0);
    }

    /// @dev Wrong order: staking bound to a registry address that is deployed only afterwards takes
    ///      nothing until the registry is there, and works from then on.
    function test_firstUse_orderMatters_registryMustExistFirst() public {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockDisputeResolver resolver = _resolver();
        address future =
            vm.computeCreate2Address(bytes32(0), keccak256(type(ModelRegistry).creationCode), address(this));
        SecurityStaking s = new SecurityStaking(owner, treasury, future);
        vm.startPrank(owner);
        s.addSupportedStablecoin(address(usdc));
        s.setDisputeResolver(address(resolver), 2);
        vm.stopPrank();
        usdc.mint(auditor, 100e6);
        vm.prank(auditor);
        usdc.approve(address(s), type(uint256).max);

        vm.prank(auditor);
        vm.expectRevert(bytes(""));
        s.stake(keccak256("c"), address(usdc), 100e6);

        registry = new ModelRegistry{salt: bytes32(0)}();
        assertEq(address(registry), future);
        bytes32 commitHash = _commit();
        vm.prank(auditor);
        assertEq(s.stake(commitHash, address(usdc), 100e6), 1);
    }

    /// @dev The constructors do not check the registry. A contract that is not the registry is accepted
    ///      at construction; `verify` is what rejects such a launch.
    function test_verify_rejectsWiringToAnotherContract() public {
        address other = address(new NotARegistry());
        SecurityStaking badStaking = new SecurityStaking(owner, treasury, other);
        AgentReputationAdapter badAdapter = new AgentReputationAdapter(other);

        _expectCheck("SecurityStaking.modelRegistry != ModelRegistry");
        script.verify(Deploy.Deployment(registry, badStaking, adapter), owner, treasury);
        _expectCheck("AgentReputationAdapter.modelRegistry != ModelRegistry");
        script.verify(Deploy.Deployment(registry, staking, badAdapter), owner, treasury);
        // A second, unrelated registry is not accepted either.
        ModelRegistry otherRegistry = new ModelRegistry();
        _expectCheck("SecurityStaking.modelRegistry != ModelRegistry");
        script.verify(Deploy.Deployment(otherRegistry, staking, adapter), owner, treasury);
    }

    function test_verify_rejectsMissingOrRepeatedContracts() public {
        _expectCheck("ModelRegistry has no code");
        script.verify(Deploy.Deployment(ModelRegistry(makeAddr("empty")), staking, adapter), owner, treasury);
        _expectCheck("SecurityStaking has no code");
        script.verify(Deploy.Deployment(registry, SecurityStaking(makeAddr("empty")), adapter), owner, treasury);
        _expectCheck("AgentReputationAdapter has no code");
        script.verify(Deploy.Deployment(registry, staking, AgentReputationAdapter(makeAddr("empty"))), owner, treasury);
        _expectCheck("deployments are not three distinct contracts");
        script.verify(Deploy.Deployment(registry, staking, AgentReputationAdapter(address(staking))), owner, treasury);
    }

    function test_verify_rejectsWrongOwnerOrTreasury() public {
        Deploy.Deployment memory d = Deploy.Deployment(registry, staking, adapter);
        _expectCheck("SecurityStaking.owner != launch owner");
        script.verify(d, stranger, treasury);
        _expectCheck("SecurityStaking.treasury != launch treasury");
        script.verify(d, owner, stranger);
        vm.expectRevert(Deploy.ZeroOwner.selector);
        script.check(address(registry), address(staking), address(adapter), address(0), treasury);
        vm.expectRevert(Deploy.ZeroTreasury.selector);
        script.check(address(registry), address(staking), address(adapter), owner, address(0));
    }

    function test_verify_rejectsAnOwnedContractInAnOwnerlessSlot() public {
        // SecurityStaking answers owner(), so it can stand in for neither ownerless contract.
        SecurityStaking owned = new SecurityStaking(owner, treasury, address(registry));
        _expectCheck("AgentReputationAdapter exposes an owner");
        script.verify(Deploy.Deployment(registry, staking, AgentReputationAdapter(address(owned))), owner, treasury);
    }

    function test_verify_rejectsStateThatIsNoLongerInitial() public {
        Deploy.Deployment memory d = Deploy.Deployment(registry, staking, adapter);
        uint256 snap = vm.snapshotState();

        vm.prank(owner);
        staking.tuneEconomicParams(10e6, 7 days, 500);
        _expectCheck("minStake != 100e6");
        script.verify(d, owner, treasury);
        vm.revertToState(snap);

        vm.prank(owner);
        staking.tuneEconomicParams(100e6, 1 days, 500);
        _expectCheck("challengePeriod != 7 days");
        script.verify(d, owner, treasury);
        vm.revertToState(snap);

        vm.prank(owner);
        staking.tuneEconomicParams(100e6, 7 days, 0);
        _expectCheck("bountyFeeBps != 500");
        script.verify(d, owner, treasury);
        vm.revertToState(snap);

        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        vm.prank(owner);
        staking.addSupportedStablecoin(address(usdc));
        _expectCheck("stablecoin list is not empty");
        script.verify(d, owner, treasury);
        vm.revertToState(snap);

        MockDisputeResolver resolver = _resolver();
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 2);
        _expectCheck("dispute resolver is not unset");
        script.verify(d, owner, treasury);
        vm.revertToState(snap);

        vm.prank(owner);
        staking.transferOwnership(stranger);
        _expectCheck("SecurityStaking.pendingOwner != 0");
        script.verify(d, owner, treasury);
    }

    /// @dev Conditions no honest build of the three contracts can produce are forced with
    ///      `vm.mockCall`, to show that `verify` reads each of them.
    function test_verify_rejectsForgedDomainsOwnerProbeAndPositions() public {
        Deploy.Deployment memory d = Deploy.Deployment(registry, staking, adapter);

        vm.mockCall(address(registry), abi.encodeWithSignature("DOMAIN_SEPARATOR()"), abi.encode(bytes32(uint256(1))));
        _expectCheck("ModelRegistry EIP-712 domain");
        script.verify(d, owner, treasury);
        vm.clearMockedCalls();

        vm.mockCall(address(staking), abi.encodeWithSignature("DOMAIN_SEPARATOR()"), abi.encode(bytes32(uint256(1))));
        _expectCheck("SecurityStaking EIP-712 domain");
        script.verify(d, owner, treasury);
        vm.clearMockedCalls();

        vm.mockCall(address(registry), abi.encodeWithSignature("owner()"), abi.encode(stranger));
        _expectCheck("ModelRegistry exposes an owner");
        script.verify(d, owner, treasury);
        vm.clearMockedCalls();

        vm.mockCall(address(staking), abi.encodeWithSignature("positionCount()"), abi.encode(uint256(1)));
        _expectCheck("positions exist");
        script.verify(d, owner, treasury);
        vm.clearMockedCalls();

        script.verify(d, owner, treasury);
    }

    // ------------------------------------------------------------- ownership

    function test_stakingOwnership_isTheLaunchOwnerWithNoPendingOwner() public view {
        assertEq(staking.owner(), owner);
        assertEq(staking.pendingOwner(), address(0));
    }

    function test_stakingOwnership_onlyOwnerReachesTheFourSetters() public {
        bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger);
        vm.startPrank(stranger);
        vm.expectRevert(err);
        staking.setTreasury(stranger);
        vm.expectRevert(err);
        staking.addSupportedStablecoin(stranger);
        vm.expectRevert(err);
        staking.setDisputeResolver(stranger, 1);
        vm.expectRevert(err);
        staking.tuneEconomicParams(10e6, 1 days, 0);
        vm.expectRevert(err);
        staking.transferOwnership(stranger);
        vm.expectRevert(err);
        staking.renounceOwnership();
        vm.stopPrank();
    }

    function test_stakingOwnership_twoStepTransfer() public {
        vm.prank(owner);
        staking.transferOwnership(stranger);
        assertEq(staking.owner(), owner, "unchanged until accepted");
        assertEq(staking.pendingOwner(), stranger);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        staking.acceptOwnership();

        vm.prank(stranger);
        staking.acceptOwnership();
        assertEq(staking.owner(), stranger);
        assertEq(staking.pendingOwner(), address(0));
    }

    /// @dev Renouncing before configuration leaves a hub nobody can ever stake on: this is the
    ///      reason docs/DEPLOY.md orders configuration before any renounce.
    function test_stakingOwnership_renounceBeforeConfigurationFreezesAnUnusableHub() public {
        vm.prank(owner);
        staking.renounceOwnership();
        assertEq(staking.owner(), address(0));

        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        staking.addSupportedStablecoin(address(usdc));
        assertEq(staking.supportedStablecoinCount(), 0);
        assertEq(staking.disputeResolver(), address(0));

        bytes32 commitHash = _commit();
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, address(usdc)));
        staking.stake(commitHash, address(usdc), 100e6);
    }

    function test_registryAndAdapter_areOwnerless() public {
        string[10] memory signatures = [
            "owner()",
            "pendingOwner()",
            "renounceOwnership()",
            "acceptOwnership()",
            "transferOwnership(address)",
            "paused()",
            "pause()",
            "unpause()",
            "admin()",
            "setTreasury(address)"
        ];
        for (uint256 i = 0; i < signatures.length; ++i) {
            bytes memory data = abi.encodePacked(bytes4(keccak256(bytes(signatures[i]))), abi.encode(stranger));
            (bool okRegistry,) = address(registry).call(data);
            (bool okAdapter,) = address(adapter).call(data);
            assertFalse(okRegistry, signatures[i]);
            assertFalse(okAdapter, signatures[i]);
        }
        // The same probe does answer on the owned contract, so the negative result means something.
        (bool okStaking, bytes memory ret) = address(staking).call(abi.encodeWithSignature("owner()"));
        assertTrue(okStaking);
        assertEq(abi.decode(ret, (address)), owner);
    }

    function test_registryAndAdapter_acceptNoEther() public {
        vm.deal(address(this), 3 ether);
        (bool a,) = address(registry).call{value: 1 ether}("");
        (bool b,) = address(adapter).call{value: 1 ether}("");
        (bool c,) = address(staking).call{value: 1 ether}("");
        assertFalse(a);
        assertFalse(b);
        assertFalse(c);
    }

    // ------------------------------------------------- initial economics

    function test_initialEconomics_matchTheSpecAndAreInsideTheBounds() public view {
        assertEq(staking.minStake(), 100e6);
        assertEq(staking.challengePeriod(), 7 days);
        assertEq(staking.bountyFeeBps(), 500);

        assertGe(staking.minStake(), 10e6);
        assertLe(staking.minStake(), 1_000_000e6);
        assertGe(staking.challengePeriod(), 1 days);
        assertLe(staking.challengePeriod(), 14 days);
        assertLe(staking.bountyFeeBps(), 1500);

        assertEq(staking.positionCount(), 0);
    }

    function test_initialEconomics_ownerCanOnlyTuneInsideTheBounds() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.MinStakeOutOfRange.selector, 10e6 - 1));
        staking.tuneEconomicParams(10e6 - 1, 7 days, 500);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.MinStakeOutOfRange.selector, 1_000_000e6 + 1));
        staking.tuneEconomicParams(1_000_000e6 + 1, 7 days, 500);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengePeriodOutOfRange.selector, 1 days - 1));
        staking.tuneEconomicParams(100e6, 1 days - 1, 500);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengePeriodOutOfRange.selector, 14 days + 1));
        staking.tuneEconomicParams(100e6, 14 days + 1, 500);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.FeeTooHigh.selector, 1501));
        staking.tuneEconomicParams(100e6, 7 days, 1501);

        staking.tuneEconomicParams(10e6, 1 days, 0);
        staking.tuneEconomicParams(1_000_000e6, 14 days, 1500);
        vm.stopPrank();
        assertEq(staking.minStake(), 1_000_000e6);
        assertEq(staking.challengePeriod(), 14 days);
        assertEq(staking.bountyFeeBps(), 1500);
    }

    // ------------------------------------- unconfigured state and bring-up

    function test_unconfigured_noStablecoinNoResolver() public view {
        assertEq(staking.supportedStablecoinCount(), 0);
        assertEq(staking.disputeResolver(), address(0));
        assertEq(staking.disputeThreshold(), 0);
    }

    function test_unconfigured_registryAndAdapterWorkStakingDoesNot() public {
        // The registry is usable at once: it needs no configuration.
        bytes32 commitHash = _commit();
        assertTrue(registry.commitExists(commitHash));
        assertEq(registry.repoCount(), 1);

        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        usdc.mint(auditor, 1_000e6);
        vm.startPrank(auditor);
        usdc.approve(address(staking), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, address(usdc)));
        staking.stake(commitHash, address(usdc), 100e6);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, address(usdc)));
        staking.fundBounty(commitHash, address(usdc), 100e6);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(staking)), 0);
    }

    function test_unconfigured_stablecoinAloneIsNotEnough() public {
        bytes32 commitHash = _commit();
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        usdc.mint(auditor, 1_000e6);
        vm.prank(owner);
        staking.addSupportedStablecoin(address(usdc));

        vm.startPrank(auditor);
        usdc.approve(address(staking), type(uint256).max);
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        staking.stake(commitHash, address(usdc), 100e6);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(staking)), 0);
    }

    function test_unconfigured_ownerSettersRejectPlaceholders() public {
        vm.startPrank(owner);
        vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        staking.addSupportedStablecoin(address(0));
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        staking.setDisputeResolver(address(0), 1);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        staking.setDisputeResolver(makeAddr("resolver without code"), 1);
        vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        staking.setTreasury(address(0));
        vm.stopPrank();
    }

    /// @dev The documented bring-up, with test doubles in place of the real stablecoin and resolver:
    ///      after both owner calls, staking opens with the initial economics.
    function test_bringUp_ownerConfiguresThenStakingOpens() public {
        bytes32 commitHash = _commit();
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockDisputeResolver resolver = _resolver();
        usdc.mint(auditor, 1_000e6);

        vm.startPrank(owner);
        staking.addSupportedStablecoin(address(usdc));
        staking.setDisputeResolver(address(resolver), 2);
        vm.stopPrank();
        assertEq(staking.supportedStablecoinCount(), 1);
        assertEq(staking.supportedStablecoinAt(0), address(usdc));
        assertEq(staking.disputeResolver(), address(resolver));
        assertEq(staking.disputeThreshold(), 2);
        assertEq(staking.minStakeFor(address(usdc)), 100e6);

        vm.startPrank(auditor);
        usdc.approve(address(staking), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, 100e6 - 1, 100e6));
        staking.stake(commitHash, address(usdc), 100e6 - 1);
        uint256 positionId = staking.stake(commitHash, address(usdc), 100e6);
        vm.stopPrank();

        assertEq(positionId, 1);
        assertEq(usdc.balanceOf(address(staking)), 100e6);
        assertEq(staking.totalStaked(commitHash, address(usdc)), 100e6);
        ISecurityStaking.Position memory p = staking.getPosition(positionId);
        assertEq(p.auditor, auditor);
        assertEq(p.commitHash, commitHash);
        assertEq(p.treasury, treasury);
    }

    // ------------------------------------------- launcher-shaped deployment

    function test_constructorArgs_matchTheDocumentedMapping() public view {
        assertEq(script.registryConstructorArgs().length, 0);
        assertEq(
            script.stakingConstructorArgs(owner, treasury, address(registry)),
            abi.encode(owner, treasury, address(registry))
        );
        assertEq(script.stakingConstructorArgs(owner, treasury, address(registry)).length, 96);
        assertEq(script.adapterConstructorArgs(address(registry)), abi.encode(address(registry)));
        assertEq(script.adapterConstructorArgs(address(registry)).length, 32);
    }

    /// @dev A factory is `msg.sender` of every constructor in a launcher launch. No constructor
    ///      reads `msg.sender`, so ownership still goes to the supplied owner and the factory keeps nothing.
    function test_factoryLaunch_sameWiringAndOwnerIsNotTheFactory() public {
        LauncherLikeFactory factory = new LauncherLikeFactory();
        (address r, address s, address a) = factory.launch(
            type(ModelRegistry).creationCode,
            type(SecurityStaking).creationCode,
            type(AgentReputationAdapter).creationCode,
            owner,
            treasury
        );
        script.check(r, s, a, owner, treasury);
        assertEq(SecurityStaking(s).owner(), owner);
        assertTrue(SecurityStaking(s).owner() != address(factory));

        // Same runtime as the script's deployment (immutables aside, hence lengths).
        assertEq(r.code.length, address(registry).code.length);
        assertEq(s.code.length, address(staking).code.length);
        assertEq(a.code.length, address(adapter).code.length);

        vm.prank(address(factory));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(factory)));
        SecurityStaking(s).setTreasury(address(factory));
    }

    /// @dev The arguments of this launch: `$owner` is the owner and the first treasury, and moves the
    ///      treasury afterwards.
    function test_factoryLaunch_ownerIsTheInitialTreasury() public {
        LauncherLikeFactory factory = new LauncherLikeFactory();
        (address r, address s, address a) = factory.launch(
            type(ModelRegistry).creationCode,
            type(SecurityStaking).creationCode,
            type(AgentReputationAdapter).creationCode,
            owner,
            owner
        );
        script.check(r, s, a, owner, owner);
        vm.prank(owner);
        SecurityStaking(s).setTreasury(treasury);
        assertEq(SecurityStaking(s).treasury(), treasury);
    }

    /// @dev All or nothing: an invalid owner or treasury fails the whole launch, registry included.
    function test_factoryLaunch_invalidInputRevertsTheWholeLaunch() public {
        LauncherLikeFactory factory = new LauncherLikeFactory();
        address wouldBeRegistry = vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)));
        bytes memory rc = type(ModelRegistry).creationCode;
        bytes memory sc = type(SecurityStaking).creationCode;
        bytes memory ac = type(AgentReputationAdapter).creationCode;

        vm.expectRevert(
            abi.encodeWithSelector(
                LauncherLikeFactory.CreationFailed.selector,
                1,
                abi.encodeWithSelector(ISecurityStaking.ZeroAddress.selector)
            )
        );
        factory.launch(rc, sc, ac, owner, address(0));
        assertEq(wouldBeRegistry.code.length, 0, "registry was rolled back with the launch");

        vm.expectRevert(
            abi.encodeWithSelector(
                LauncherLikeFactory.CreationFailed.selector,
                1,
                abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0))
            )
        );
        factory.launch(rc, sc, ac, address(0), treasury);
        assertEq(wouldBeRegistry.code.length, 0);
    }

    // ------------------------------------------------ build settings

    /// @dev `bytecode_hash = "none"`: the CBOR trailer of each contract is exactly
    ///      `a1 64 "solc" 43 <major minor patch> 00 0a`, with no ipfs/bzzr metadata hash, and the
    ///      compiler is a 0.8.x at or above the pragma floor 0.8.24.
    function test_build_bytecodeHasNoMetadataHash() public view {
        _assertSolcOnlyTrailer(address(registry).code);
        _assertSolcOnlyTrailer(address(staking).code);
        _assertSolcOnlyTrailer(address(adapter).code);
        _assertSolcOnlyTrailer(type(ModelRegistry).creationCode);
    }

    // ---------------------------------------------------------------- helpers

    function _assertSolcOnlyTrailer(bytes memory code) private pure {
        uint256 n = code.length;
        assertGt(n, 12);
        // a1 64 73 6f 6c 63 43 MM mm pp 00 0a
        assertEq(uint8(code[n - 12]), 0xa1, "CBOR map with one entry");
        assertEq(uint8(code[n - 11]), 0x64);
        assertEq(uint8(code[n - 10]), 0x73);
        assertEq(uint8(code[n - 9]), 0x6f);
        assertEq(uint8(code[n - 8]), 0x6c);
        assertEq(uint8(code[n - 7]), 0x63);
        assertEq(uint8(code[n - 6]), 0x43);
        assertEq(uint8(code[n - 5]), 0, "solc major");
        assertEq(uint8(code[n - 4]), 8, "solc minor");
        assertGe(uint8(code[n - 3]), 24, "solc patch");
        assertEq(uint8(code[n - 2]), 0x00);
        assertEq(uint8(code[n - 1]), 0x0a, "trailer is 10 bytes: no metadata hash");
    }

    function _expectCheck(string memory what) private {
        vm.expectRevert(abi.encodeWithSelector(Deploy.PostDeployCheckFailed.selector, what));
    }

    function _domain(string memory name, address verifyingContract) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                SEPOLIA,
                verifyingContract
            )
        );
    }

    function _commit() private returns (bytes32 commitHash) {
        vm.startPrank(stranger);
        bytes32 repoId = registry.createRepo("deploy/check", bytes32(0), IModelRegistry.ModelRelation.BASE);
        commitHash = registry.pushCommit(repoId, bytes32(0), "bafy-deploy-check", "");
        vm.stopPrank();
    }

    /// @dev A three-seat test panel on the repository's resolver double.
    function _resolver() private returns (MockDisputeResolver resolver) {
        MockERC8004Identity identity = new MockERC8004Identity();
        resolver = new MockDisputeResolver(address(identity), makeAddr("dispute-fee-recipient"));
        address[] memory signers = new address[](3);
        uint256[] memory agentIds = new uint256[](3);
        for (uint256 i = 0; i < 3; ++i) {
            signers[i] = makeAddr(string.concat("seat", vm.toString(i)));
            vm.prank(signers[i]);
            agentIds[i] = identity.register();
        }
        resolver.setPanel(signers, agentIds);
    }
}
