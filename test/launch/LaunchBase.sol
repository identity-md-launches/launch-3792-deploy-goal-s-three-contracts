// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockERC8004Reputation} from "../mocks/MockERC8004Reputation.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";

/// @notice Creates every contract of a launch with CREATE2 in one call, as the Contracts Launcher
///         does in one transaction. One failed creation reverts all of them.
contract Create2Launcher {
    error CreationFailed(uint256 index, bytes reason);

    function launch(bytes[] calldata codes, bytes32[] calldata salts) external returns (address[] memory deployed) {
        deployed = new address[](codes.length);
        for (uint256 i = 0; i < codes.length; ++i) {
            bytes memory code = codes[i];
            bytes32 salt = salts[i];
            address created;
            assembly ("memory-safe") {
                created := create2(0, add(code, 32), mload(code), salt)
            }
            if (created == address(0)) {
                bytes memory reason;
                assembly ("memory-safe") {
                    reason := mload(0x40)
                    mstore(reason, returndatasize())
                    returndatacopy(add(reason, 32), 0, returndatasize())
                    mstore(0x40, add(add(reason, 32), and(add(returndatasize(), 31), not(31))))
                }
                revert CreationFailed(i, reason);
            }
            deployed[i] = created;
        }
    }
}

/// @notice ERC-1271 wallet whose check costs about `burn` gas, like a passkey or multisig wallet.
contract HungryWallet is MockERC1271Wallet {
    uint256 public immutable burn;

    constructor(address signer_, uint256 burn_) MockERC1271Wallet(signer_) {
        burn = burn_;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) public view override returns (bytes4) {
        uint256 start = gasleft();
        bytes32 x = hash;
        while (start - gasleft() < burn) x = keccak256(abi.encode(x));
        require(x != bytes32(0));
        return super.isValidSignature(hash, signature);
    }
}

/// @notice The three contracts exactly as this launch deploys them (`$owner` is also the first
///         treasury, registry address predicted), on the real ModelRegistry, plus the configuration
///         the owner does afterwards.
abstract contract LaunchBase is Test {
    uint256 internal constant SEPOLIA = 11_155_111;
    bytes32 internal constant EVIDENCE = keccak256("evidence");
    bytes32 internal constant SALT = keccak256("salt");
    string internal constant URI = "ipfs://evidence";

    Create2Launcher internal launcher;
    ModelRegistry internal registry;
    SecurityStaking internal staking;
    AgentReputationAdapter internal adapter;

    address internal launchOwner = makeAddr("launchOwner");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal auditor = makeAddr("auditor");
    address internal challenger = makeAddr("challenger");
    address internal sponsor = makeAddr("sponsor");
    address internal stranger = makeAddr("stranger");
    address internal writer;
    uint256 internal writerKey;

    MockERC8004Identity internal identity;
    MockERC8004Reputation internal reputation;
    MockDisputeResolver internal resolver;
    MockERC20 internal usdc;
    MockERC20 internal dai;

    bytes32 internal repoId;
    bytes32 internal commitHash;

    uint256[] internal seatKeys;
    address[] internal seatSigners;
    uint256[] internal seatAgents;

    // ---------------------------------------------------------------- launch

    function _launchInputs(Create2Launcher from, address owner_, address treasury_)
        internal
        pure
        returns (bytes[] memory codes, bytes32[] memory salts, address[] memory predicted)
    {
        codes = new bytes[](3);
        salts = new bytes32[](3);
        predicted = new address[](3);
        salts[0] = keccak256("launch/0");
        salts[1] = keccak256("launch/1");
        salts[2] = keccak256("launch/2");
        codes[0] = type(ModelRegistry).creationCode;
        predicted[0] = vm.computeCreate2Address(salts[0], keccak256(codes[0]), address(from));
        codes[1] = abi.encodePacked(type(SecurityStaking).creationCode, abi.encode(owner_, treasury_, predicted[0]));
        codes[2] = abi.encodePacked(type(AgentReputationAdapter).creationCode, abi.encode(predicted[0]));
        for (uint256 i = 1; i < 3; ++i) {
            predicted[i] = vm.computeCreate2Address(salts[i], keccak256(codes[i]), address(from));
        }
    }

    function _launch() internal {
        vm.chainId(SEPOLIA);
        vm.warp(1_800_000_000);
        launcher = new Create2Launcher();
        (bytes[] memory codes, bytes32[] memory salts,) = _launchInputs(launcher, launchOwner, launchOwner);
        address[] memory deployed = launcher.launch(codes, salts);
        registry = ModelRegistry(deployed[0]);
        staking = SecurityStaking(deployed[1]);
        adapter = AgentReputationAdapter(deployed[2]);
    }

    // --------------------------------------------------------- after the launch

    /// @dev `seats` seats, every one an ERC-1271 wallet of `burn` gas when `burn` is not zero.
    function _configure(uint256 seats, uint256 threshold, uint256 burn) internal {
        identity = new MockERC8004Identity();
        reputation = new MockERC8004Reputation(address(identity));
        resolver = new MockDisputeResolver(address(identity), feeRecipient);
        for (uint256 i = 0; i < seats; ++i) {
            (address signer, uint256 key) = makeAddrAndKey(string.concat("seat", vm.toString(i)));
            address seat = signer;
            if (burn != 0) {
                HungryWallet wallet = new HungryWallet(signer, burn);
                seat = address(wallet);
                vm.prank(signer);
                wallet.execute(address(identity), abi.encodeWithSignature("register()"));
            } else {
                vm.prank(signer);
                identity.register();
            }
            seatKeys.push(key);
            seatSigners.push(seat);
            seatAgents.push(identity.lastAgentId());
        }
        resolver.setPanel(seatSigners, seatAgents);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        dai = new MockERC20("Dai", "DAI", 18);
        vm.startPrank(launchOwner);
        staking.addSupportedStablecoin(address(usdc));
        staking.addSupportedStablecoin(address(dai));
        staking.setDisputeResolver(address(resolver), threshold);
        vm.stopPrank();

        (writer, writerKey) = makeAddrAndKey("writer");
        vm.startPrank(writer);
        repoId = registry.createRepo("acme/model", bytes32(0), IModelRegistry.ModelRelation.BASE);
        commitHash = registry.pushCommit(repoId, bytes32(0), "bafy-manifest", "ipfs://changelog");
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- helpers

    function _give(MockERC20 token, address who, uint256 amount) internal {
        token.mint(who, amount);
        vm.prank(who);
        token.approve(address(staking), type(uint256).max);
    }

    function _stakeOf(address who, MockERC20 token, uint256 amount) internal returns (uint256 id) {
        _give(token, who, amount);
        vm.prank(who);
        id = staking.stake(commitHash, address(token), amount);
    }

    function _bounty(MockERC20 token, uint256 amount) internal {
        _give(token, sponsor, amount);
        vm.prank(sponsor);
        staking.fundBounty(commitHash, address(token), amount);
    }

    function _commitBy(address who, uint256 id) internal {
        ISecurityStaking.Position memory p = staking.getPosition(id);
        _give(MockERC20(p.token), who, p.bond);
        bytes32 commitment = staking.computeCommitment(id, who, EVIDENCE, SALT);
        vm.prank(who);
        staking.commitChallenge(id, commitment);
    }

    function _disputeBy(address who, uint256 id) internal {
        _commitBy(who, id);
        skip(1);
        vm.prank(who);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev Signatures of the first `count` seats.
    function _firstSeats(bytes32 digest, uint256 count)
        internal
        view
        returns (ISecurityStaking.VerdictSignature[] memory sigs)
    {
        sigs = new ISecurityStaking.VerdictSignature[](count);
        for (uint256 i = 0; i < count; ++i) {
            sigs[i] = ISecurityStaking.VerdictSignature(i, _sign(seatKeys[i], digest));
        }
    }

    function _state(uint256 id) internal view returns (uint8) {
        return uint8(staking.getPosition(id).state);
    }

    function _credit(address who, MockERC20 token) internal view returns (uint256) {
        return staking.claimable(who, address(token));
    }
}
