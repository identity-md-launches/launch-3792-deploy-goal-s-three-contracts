// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";

/// @title Deploy
/// @notice Reference deployment of the model hub for Ethereum Sepolia (chain id 11155111) and the
///         executable form of docs/DEPLOY.md: the same three contracts, in the same order, with the
///         same constructor mapping the imd.fun Contracts Launcher is given.
///
///         1. `ModelRegistry()`                                                   ownerless
///         2. `SecurityStaking(owner, treasury, ModelRegistry)`                   Ownable2Step
///         3. `AgentReputationAdapter(ModelRegistry)`                             ownerless
///
///         `owner` and `treasury` are typed, launch-supplied arguments. This file names no address
///         and has no default identity: there is no environment fallback, and the argument-less
///         `run()` reverts. No token, resolver or any other contract is deployed, and nothing is
///         called on the three contracts after their constructors, exactly as in a launcher launch.
///
///         Every entry point checks the chain id before anything else, so no broadcast path can
///         be reached on another chain.
contract Deploy is Script {
    /// @notice The only chain this project is deployed on.
    uint256 public constant SEPOLIA_CHAIN_ID = 11155111;
    /// @notice Number of contracts in the launch (`deployments:3`).
    uint256 public constant DEPLOYMENT_COUNT = 3;

    struct Deployment {
        ModelRegistry registry;
        SecurityStaking staking;
        AgentReputationAdapter adapter;
    }

    /// @notice `block.chainid` is not 11155111.
    error WrongChain(uint256 actual, uint256 expected);
    /// @notice `run()` was called without the launch-supplied owner and treasury.
    error MissingLaunchArguments();
    /// @notice The launch-supplied owner is the zero address.
    error ZeroOwner();
    /// @notice The launch-supplied treasury is the zero address.
    error ZeroTreasury();
    /// @notice The owner or the treasury is one of the three project contracts, which could never
    ///         act as owner or withdraw as treasury.
    error ProjectContractAsRole(string role, address account);
    /// @notice A deployed contract does not have the wiring, ownership or initial state the launch
    ///         must produce. `check` names the failed condition.
    error PostDeployCheckFailed(string check);

    // ------------------------------------------------------------ entry points

    /// @notice Refuses to run: the owner and the treasury are launch inputs and have no default.
    function run() external pure {
        revert MissingLaunchArguments();
    }

    /// @notice Deploy the three contracts and verify the result.
    ///         `forge script script/deploy/Deploy.s.sol --sig "run(address,address)" <owner> <treasury>`
    /// @param owner The account that receives `SecurityStaking` ownership (the launch's `$owner`).
    /// @param treasury The account credited with the treasury share of slashes and bounty fees.
    function run(address owner, address treasury) external returns (Deployment memory d) {
        preflight(owner, treasury);

        vm.startBroadcast();
        d = _deploy(owner, treasury);
        vm.stopBroadcast();

        verify(d, owner, treasury);
        _log(d, owner, treasury);
    }

    /// @notice Post-launch check of contracts deployed elsewhere (for instance by the launcher).
    ///         Read-only: run it without `--broadcast`.
    ///         `forge script script/deploy/Deploy.s.sol --rpc-url <sepolia> --sig
    ///         "check(address,address,address,address,address)" <registry> <staking> <adapter> <owner> <treasury>`
    /// @dev It asserts the state right after launch. Once the owner has added a stablecoin, set the
    ///      resolver, tuned the parameters or moved ownership, the corresponding check fails by design.
    function check(address registry, address staking, address adapter, address owner, address treasury) external view {
        preflight(owner, treasury);
        verify(
            Deployment(ModelRegistry(registry), SecurityStaking(staking), AgentReputationAdapter(adapter)),
            owner,
            treasury
        );
    }

    // -------------------------------------------------------------- preflight

    /// @notice Reverts unless the chain is Sepolia.
    function requireSepolia() public view {
        if (block.chainid != SEPOLIA_CHAIN_ID) revert WrongChain(block.chainid, SEPOLIA_CHAIN_ID);
    }

    /// @notice Everything that can be rejected before a transaction is sent. The chain is checked first.
    function preflight(address owner, address treasury) public view {
        requireSepolia();
        if (owner == address(0)) revert ZeroOwner();
        if (treasury == address(0)) revert ZeroTreasury();
    }

    // ---------------------------------------------------- constructor mapping

    /// @notice ABI-encoded constructor arguments of deployment 1, `ModelRegistry()`: none.
    function registryConstructorArgs() public pure returns (bytes memory) {
        return "";
    }

    /// @notice ABI-encoded constructor arguments of deployment 2,
    ///         `SecurityStaking(address initialOwner, address initialTreasury, address modelRegistry_)`.
    function stakingConstructorArgs(address owner, address treasury, address registry)
        public
        pure
        returns (bytes memory)
    {
        return abi.encode(owner, treasury, registry);
    }

    /// @notice ABI-encoded constructor arguments of deployment 3,
    ///         `AgentReputationAdapter(address modelRegistry_)`.
    function adapterConstructorArgs(address registry) public pure returns (bytes memory) {
        return abi.encode(registry);
    }

    // ----------------------------------------------------------- verification

    /// @notice Reverts unless `d` is a correctly wired, freshly launched hub owned by `owner`.
    function verify(Deployment memory d, address owner, address treasury) public view {
        requireSepolia();
        address registry = address(d.registry);
        address staking = address(d.staking);
        address adapter = address(d.adapter);

        if (registry.code.length == 0) revert PostDeployCheckFailed("ModelRegistry has no code");
        if (staking.code.length == 0) revert PostDeployCheckFailed("SecurityStaking has no code");
        if (adapter.code.length == 0) revert PostDeployCheckFailed("AgentReputationAdapter has no code");
        if (registry == staking || registry == adapter || staking == adapter) {
            revert PostDeployCheckFailed("deployments are not three distinct contracts");
        }

        _requireNotProject("owner", owner, d);
        _requireNotProject("treasury", treasury, d);

        _verifyWiring(d);
        _verifyOwnership(d, owner);
        _verifyInitialState(d, treasury);
    }

    function _verifyWiring(Deployment memory d) private view {
        address registry = address(d.registry);
        if (d.staking.modelRegistry() != registry) {
            revert PostDeployCheckFailed("SecurityStaking.modelRegistry != ModelRegistry");
        }
        if (d.adapter.modelRegistry() != registry) {
            revert PostDeployCheckFailed("AgentReputationAdapter.modelRegistry != ModelRegistry");
        }
        if (
            d.registry.DOMAIN_SEPARATOR()
                != _domain(ModelHubSpec.REGISTRY_NAME, ModelHubSpec.REGISTRY_VERSION, registry)
        ) revert PostDeployCheckFailed("ModelRegistry EIP-712 domain");
        if (
            d.staking.DOMAIN_SEPARATOR()
                != _domain(ModelHubSpec.STAKING_NAME, ModelHubSpec.STAKING_VERSION, address(d.staking))
        ) revert PostDeployCheckFailed("SecurityStaking EIP-712 domain");
    }

    function _verifyOwnership(Deployment memory d, address owner) private view {
        if (d.staking.owner() != owner) revert PostDeployCheckFailed("SecurityStaking.owner != launch owner");
        if (d.staking.pendingOwner() != address(0)) {
            revert PostDeployCheckFailed("SecurityStaking.pendingOwner != 0");
        }
        if (!_isOwnerless(address(d.registry))) revert PostDeployCheckFailed("ModelRegistry exposes an owner");
        if (!_isOwnerless(address(d.adapter))) {
            revert PostDeployCheckFailed("AgentReputationAdapter exposes an owner");
        }
    }

    function _verifyInitialState(Deployment memory d, address treasury) private view {
        SecurityStaking s = d.staking;
        if (s.treasury() != treasury) revert PostDeployCheckFailed("SecurityStaking.treasury != launch treasury");
        if (s.minStake() != ModelHubSpec.INITIAL_MIN_STAKE || !ModelHubSpec.isValidMinStake(s.minStake())) {
            revert PostDeployCheckFailed("minStake != 100e6");
        }
        if (
            s.challengePeriod() != ModelHubSpec.INITIAL_CHALLENGE_PERIOD
                || !ModelHubSpec.isValidChallengePeriod(s.challengePeriod())
        ) revert PostDeployCheckFailed("challengePeriod != 7 days");
        uint256 feeBps = s.bountyFeeBps();
        if (feeBps != ModelHubSpec.INITIAL_BOUNTY_FEE_BPS || !ModelHubSpec.isValidBountyFee(feeBps)) {
            revert PostDeployCheckFailed("bountyFeeBps != 500");
        }
        if (s.disputeResolver() != address(0) || s.disputeThreshold() != 0) {
            revert PostDeployCheckFailed("dispute resolver is not unset");
        }
        if (s.supportedStablecoinCount() != 0) revert PostDeployCheckFailed("stablecoin list is not empty");
        if (s.positionCount() != 0) revert PostDeployCheckFailed("positions exist");
    }

    function _requireNotProject(string memory role, address account, Deployment memory d) private pure {
        if (account == address(d.registry) || account == address(d.staking) || account == address(d.adapter)) {
            revert ProjectContractAsRole(role, account);
        }
    }

    /// @dev True when the contract answers none of the ownership or pause selectors.
    function _isOwnerless(address target) private view returns (bool) {
        bytes4[4] memory selectors = [
            bytes4(keccak256("owner()")),
            bytes4(keccak256("pendingOwner()")),
            bytes4(keccak256("paused()")),
            bytes4(keccak256("admin()"))
        ];
        for (uint256 i = 0; i < selectors.length; ++i) {
            (bool ok,) = target.staticcall(abi.encodeWithSelector(selectors[i]));
            if (ok) return false;
        }
        return true;
    }

    function _domain(string memory name, string memory version, address verifyingContract)
        private
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                ModelHubSpec.EIP712_DOMAIN_TYPEHASH,
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                block.chainid,
                verifyingContract
            )
        );
    }

    // ------------------------------------------------------------- deployment

    /// @dev The registry goes first because the other two take its address. Neither constructor
    ///      checks that address for code; a registry without code fails at its first use.
    function _deploy(address owner, address treasury) private returns (Deployment memory d) {
        d.registry = new ModelRegistry();
        d.staking = new SecurityStaking(owner, treasury, address(d.registry));
        d.adapter = new AgentReputationAdapter(address(d.registry));
    }

    function _log(Deployment memory d, address owner, address treasury) private view {
        console2.log("chainId", block.chainid);
        console2.log("1 ModelRegistry", address(d.registry));
        console2.log("2 SecurityStaking", address(d.staking));
        console2.log("3 AgentReputationAdapter", address(d.adapter));
        console2.log("SecurityStaking.owner", owner);
        console2.log("SecurityStaking.treasury", treasury);
        console2.log("minStake (6-decimal units)", d.staking.minStake());
        console2.log("challengePeriod (seconds)", d.staking.challengePeriod());
        console2.log("bountyFeeBps", d.staking.bountyFeeBps());
        console2.log("UNCONFIGURED: no stablecoin and no dispute resolver; stake() reverts until the owner sets both");
    }
}
