// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {LaunchBase, Create2Launcher} from "./LaunchBase.sol";

/// @notice The launch itself: three CREATE2 creations in one call, `$owner` as owner and treasury,
///         the registry known only by its predicted address, and nothing configured afterwards.
contract LaunchRehearsalTest is LaunchBase {
    function setUp() public {
        _launch();
    }

    function test_Launch_addressesAreThePredictedOnesAndWiredTogether() public view {
        (,, address[] memory predicted) = _launchInputs(launcher, launchOwner, launchOwner);
        assertEq(address(registry), predicted[0]);
        assertEq(address(staking), predicted[1]);
        assertEq(address(adapter), predicted[2]);
        assertEq(staking.modelRegistry(), address(registry));
        assertEq(adapter.modelRegistry(), address(registry));
        assertEq(staking.owner(), launchOwner);
        assertEq(staking.treasury(), launchOwner);
        assertEq(staking.pendingOwner(), address(0));
    }

    /// @dev A launch check runs each constructor where no other contract exists. Every order works
    ///      and gives the same addresses, so no constructor reads another contract.
    function test_Launch_constructorsNeedNoOtherContract() public {
        uint256[3][5] memory orders =
            [[uint256(1), 2, 0], [uint256(2), 1, 0], [uint256(1), 0, 2], [uint256(2), 0, 1], [uint256(0), 2, 1]];
        for (uint256 o = 0; o < orders.length; ++o) {
            Create2Launcher other = new Create2Launcher();
            (bytes[] memory codes, bytes32[] memory salts, address[] memory predicted) =
                _launchInputs(other, launchOwner, launchOwner);
            bytes[] memory c = new bytes[](3);
            bytes32[] memory s = new bytes32[](3);
            for (uint256 i = 0; i < 3; ++i) {
                (c[i], s[i]) = (codes[orders[o][i]], salts[orders[o][i]]);
            }
            address[] memory deployed = other.launch(c, s);
            for (uint256 i = 0; i < 3; ++i) {
                assertEq(deployed[i], predicted[orders[o][i]], "address moved with the order");
            }
            assertEq(SecurityStaking(predicted[1]).modelRegistry(), predicted[0]);
        }
    }

    function test_Launch_zeroOwnerRevertsEverything() public {
        Create2Launcher other = new Create2Launcher();
        (bytes[] memory codes, bytes32[] memory salts, address[] memory predicted) =
            _launchInputs(other, address(0), address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                Create2Launcher.CreationFailed.selector,
                1,
                abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0))
            )
        );
        other.launch(codes, salts);
        assertEq(predicted[0].code.length, 0, "no registry is left behind");
    }

    function test_Launch_sameInputsCannotBeDeployedTwice() public {
        (bytes[] memory codes, bytes32[] memory salts,) = _launchInputs(launcher, launchOwner, launchOwner);
        vm.expectRevert(abi.encodeWithSelector(Create2Launcher.CreationFailed.selector, 0, bytes("")));
        launcher.launch{gas: 20_000_000}(codes, salts); // a collision burns what it is given
    }

    /// @dev The launcher's floor: EIP-170 and EIP-3860 sizes, and no DELEGATECALL, CALLCODE or
    ///      SELFDESTRUCT that execution can reach.
    function test_Launch_runtimeIsBoundedAndHasNoForbiddenOpcode() public view {
        address[3] memory all = [address(registry), address(staking), address(adapter)];
        (bytes[] memory codes,,) = _launchInputs(launcher, launchOwner, launchOwner);
        for (uint256 i = 0; i < 3; ++i) {
            bytes memory code = all[i].code;
            assertGt(code.length, 0);
            assertLe(code.length, 24_576, "EIP-170");
            assertLe(codes[i].length, 49_152, "EIP-3860");
            assertFalse(_hasForbiddenOpcode(code), "forbidden opcode");
        }
        // The scan does see one when it is there, and not inside push data or after STOP.
        assertTrue(_hasForbiddenOpcode(hex"6000f4"));
        assertTrue(_hasForbiddenOpcode(hex"005bff"));
        assertFalse(_hasForbiddenOpcode(hex"60f46000"));
        assertFalse(_hasForbiddenOpcode(hex"00f4"));
    }

    function _hasForbiddenOpcode(bytes memory code) private pure returns (bool) {
        bool reachable = true;
        for (uint256 j = 0; j < code.length; ++j) {
            uint8 op = uint8(code[j]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                j += op - 0x5f;
                continue;
            }
            if (reachable && (op == 0xf4 || op == 0xf2 || op == 0xff)) return true;
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe) reachable = false;
        }
        return false;
    }

    function test_Launch_nothingAcceptsEther() public {
        address[3] memory all = [address(registry), address(staking), address(adapter)];
        for (uint256 i = 0; i < 3; ++i) {
            (bool ok,) = all[i].call{value: 1}("");
            assertFalse(ok, "plain transfer");
            (ok,) = all[i].call{value: 1}(abi.encodeCall(staking.setTreasury, (stranger)));
            assertFalse(ok, "with calldata");
        }
        vm.deal(launchOwner, 1 ether);
        vm.prank(launchOwner);
        (bool paid,) = address(staking).call{value: 1}(abi.encodeCall(staking.setTreasury, (stranger)));
        assertFalse(paid, "a valid owner call with value");
        assertEq(staking.treasury(), launchOwner);
    }

    /// @dev Before the owner has configured anything, no path takes a token, whoever calls.
    function test_Launch_unconfiguredStakingTakesNothing() public {
        vm.startPrank(launchOwner);
        bytes32 repo = registry.createRepo("acme/model", bytes32(0), IModelRegistry.ModelRelation.BASE);
        bytes32 commit = registry.pushCommit(repo, bytes32(0), "bafy", "");
        address token = address(0x1234);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, token));
        staking.stake(commit, token, 1e9);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, token));
        staking.fundBounty(commit, token, 1e9);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, token));
        staking.minStakeFor(token);
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        staking.currentTermsHash();
        vm.expectRevert(ISecurityStaking.NothingToWithdraw.selector);
        staking.withdraw(token);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PositionNotFound.selector, 0));
        staking.release(0);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PositionNotFound.selector, 1));
        staking.commitChallenge(1, bytes32(uint256(1)));
        vm.stopPrank();
    }

    /// @dev This launch makes `$owner` the first treasury. Moving it later redirects new positions
    ///      only: one opened before keeps paying the launch owner.
    function test_Launch_movingTheTreasuryLeavesOpenPositionsAlone() public {
        _configure(3, 2, 0);
        uint256 first = _stakeOf(auditor, usdc, 1_000e6);
        address newTreasury = makeAddr("newTreasury");
        vm.prank(launchOwner);
        staking.setTreasury(newTreasury);
        uint256 second = _stakeOf(stranger, usdc, 1_000e6);

        _disputeBy(challenger, first);
        _disputeBy(challenger, second);
        for (uint256 id = first; id <= second; ++id) {
            staking.resolveDispute(id, true, seatSigners, seatAgents, _firstSeats(staking.hashVerdict(id, true), 2));
        }
        assertEq(_credit(launchOwner, usdc), 200e6, "the old position's 20%");
        assertEq(_credit(newTreasury, usdc), 200e6, "the new position's 20%");
    }

    /// @dev `$owner` holds three roles at once here: owner, treasury and auditor.
    function test_Launch_ownerWhoStakesIsSlashedLikeAnyoneElse() public {
        _configure(3, 2, 0);
        uint256 id = _stakeOf(launchOwner, usdc, 1_000e6);
        _disputeBy(challenger, id);
        staking.resolveDispute(id, true, seatSigners, seatAgents, _firstSeats(staking.hashVerdict(id, true), 2));
        assertEq(_credit(launchOwner, usdc), 200e6, "only the treasury share returns");
        assertEq(_credit(challenger, usdc), 700e6 + 100e6);
        assertEq(_credit(feeRecipient, usdc), 100e6);
    }

    /// @dev Renouncing with a transfer under way must not leave a door open.
    function test_Launch_renounceCancelsAPendingTransfer() public {
        vm.startPrank(launchOwner);
        staking.transferOwnership(stranger);
        staking.renounceOwnership();
        vm.stopPrank();
        assertEq(staking.pendingOwner(), address(0));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.acceptOwnership();
        assertEq(staking.owner(), address(0));
    }

    /// @dev The registry and the adapter answer none of the calls an administrator would need.
    function test_Launch_registryAndAdapterAnswerNoAdminCall() public {
        bytes[12] memory calls = [
            abi.encodeWithSignature("owner()"),
            abi.encodeWithSignature("pendingOwner()"),
            abi.encodeWithSignature("transferOwnership(address)", launchOwner),
            abi.encodeWithSignature("renounceOwnership()"),
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("paused()"),
            abi.encodeWithSignature("deleteRepo(bytes32)", bytes32(0)),
            abi.encodeWithSignature("blacklist(address)", launchOwner),
            abi.encodeWithSignature("upgradeTo(address)", launchOwner),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", launchOwner, ""),
            abi.encodeWithSignature("initialize(address)", launchOwner),
            abi.encodeWithSignature("grantRole(bytes32,address)", bytes32(0), launchOwner)
        ];
        address[2] memory ownerless = [address(registry), address(adapter)];
        for (uint256 t = 0; t < 2; ++t) {
            for (uint256 i = 0; i < calls.length; ++i) {
                vm.prank(launchOwner);
                (bool ok,) = ownerless[t].call(calls[i]);
                assertFalse(ok, "an admin call was answered");
            }
        }
    }
}
