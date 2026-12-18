// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {LaunchBase} from "../launch/LaunchBase.sol";

/// @notice Verdicts at the edges: the largest panel, the exact threshold, the exact deadline, and
///         signature encodings a relayer could try, on `resolveDispute` and on the award path.
contract SecurityStakingPanelEdgesTest is LaunchBase {
    uint8 internal constant DISPUTED = uint8(ISecurityStaking.PositionState.DISPUTED);
    uint8 internal constant SLASHED = uint8(ISecurityStaking.PositionState.SLASHED);
    uint8 internal constant ACTIVE = uint8(ISecurityStaking.PositionState.ACTIVE);

    function _open(uint256 seats, uint256 threshold, uint256 burn) internal returns (uint256 id) {
        _launch();
        _configure(seats, threshold, burn);
        id = _stakeOf(auditor, usdc, 1_000e6);
        _disputeBy(challenger, id);
    }

    function _award(uint256 id, address named, ISecurityStaking.VerdictSignature[] memory sigs) internal {
        staking.resolveDisputeWithAward(id, named, seatSigners, seatAgents, sigs);
    }

    function _verdict(uint256 id, bool upheld, ISecurityStaking.VerdictSignature[] memory sigs) internal {
        staking.resolveDispute(id, upheld, seatSigners, seatAgents, sigs);
    }

    // ----------------------------------------------------------- largest panel

    /// @dev Sixteen ERC-1271 seats, all signing, must settle inside one transaction (EIP-7825 allows
    ///      16,777,216 gas), or a large panel could never decide anything.
    function test_PanelEdge_sixteenWalletSeatsSettleInsideOneTransaction() public {
        uint256 id = _open(16, 16, 100_000);
        ISecurityStaking.VerdictSignature[] memory sigs = _firstSeats(staking.hashAward(id, sponsor), 16);
        uint256 before = gasleft();
        _award(id, sponsor, sigs);
        assertLt(before - gasleft(), 5_000_000, "sixteen seats of 100,000 gas each");
        assertEq(_state(id), SLASHED);
        assertEq(_credit(sponsor, usdc), 700e6);
    }

    /// @dev Nine of sixteen is the smallest strict majority: eight are refused, nine decide.
    function testFuzz_PanelEdge_exactlyTheThresholdDecides(uint256 size) public {
        size = bound(size, 1, 16);
        uint256 threshold = size / 2 + 1;
        uint256 id = _open(size, threshold, 0);
        bytes32 digest = staking.hashVerdict(id, true);

        ISecurityStaking.VerdictSignature[] memory fewer = _firstSeats(digest, threshold - 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, threshold - 1, threshold));
        _verdict(id, true, fewer);
        _verdict(id, true, _firstSeats(digest, threshold));
        assertEq(_state(id), SLASHED);
    }

    /// @dev Two opposite strict majorities share at least one seat, so half the panel (or less) can
    ///      never be configured as the threshold.
    function testFuzz_PanelEdge_halfThePanelIsNeverAThreshold(uint256 size, uint256 threshold) public {
        size = bound(size, 1, 16);
        threshold = bound(threshold, 0, size / 2);
        _launch();
        _configure(size, size, 0);
        vm.prank(launchOwner);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, threshold, size));
        staking.setDisputeResolver(address(resolver), threshold);
    }

    // ------------------------------------------------------------- signatures

    /// @dev Enough good signatures do not excuse a bad one, wherever it stands in the list.
    function test_PanelEdge_oneBadSignatureAmongEnoughGoodOnesIsRefused() public {
        uint256 id = _open(5, 3, 0);
        bytes32 digest = staking.hashAward(id, sponsor);
        for (uint256 bad = 0; bad < 5; ++bad) {
            ISecurityStaking.VerdictSignature[] memory sigs = _firstSeats(digest, 5);
            sigs[bad].signature = _sign(uint256(keccak256("not a seat")), digest);
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, seatSigners[bad]));
            _award(id, sponsor, sigs);
        }
        assertEq(_state(id), DISPUTED);
    }

    /// @dev Re-encodings of a valid signature: high `s`, EIP-2098, `v` of 0/1, padded, cut, empty.
    function test_PanelEdge_awardRefusesEveryOtherEncodingOfASignature() public {
        uint256 id = _open(3, 2, 0);
        bytes32 digest = staking.hashAward(id, sponsor);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(seatKeys[1], digest);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes[6] memory encodings = [
            abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27)),
            abi.encodePacked(r, bytes32(uint256(s) | (uint256(v - 27) << 255))),
            abi.encodePacked(r, s, uint8(v - 27)),
            abi.encodePacked(r, s, v, uint8(0)),
            abi.encodePacked(r, s),
            bytes("")
        ];
        for (uint256 i = 0; i < encodings.length; ++i) {
            ISecurityStaking.VerdictSignature[] memory sigs = _firstSeats(digest, 2);
            sigs[1].signature = encodings[i];
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, seatSigners[1]));
            _award(id, sponsor, sigs);
        }
        _award(id, sponsor, _firstSeats(digest, 2));
        assertEq(_state(id), SLASHED);
    }

    function test_PanelEdge_awardRefusesDuplicateUnsortedAndUnknownSeats() public {
        uint256 id = _open(3, 2, 0);
        bytes32 digest = staking.hashAward(id, sponsor);
        ISecurityStaking.VerdictSignature[] memory sigs = _firstSeats(digest, 2);
        sigs[1] = sigs[0];
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        _award(id, sponsor, sigs);

        sigs = _firstSeats(digest, 2);
        (sigs[0], sigs[1]) = (sigs[1], sigs[0]);
        vm.expectRevert(ISecurityStaking.SignersNotAscending.selector);
        _award(id, sponsor, sigs);

        sigs = _firstSeats(digest, 2);
        sigs[1].panelIndex = 3;
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelIndexOutOfBounds.selector, 3));
        _award(id, sponsor, sigs);
        sigs[1].panelIndex = type(uint256).max;
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelIndexOutOfBounds.selector, type(uint256).max));
        _award(id, sponsor, sigs);

        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 0, 2));
        _award(id, sponsor, new ISecurityStaking.VerdictSignature[](0));
        assertEq(_state(id), DISPUTED);
    }

    /// @dev Any change to the panel the caller supplies is refused, also one nobody would sign for.
    function test_PanelEdge_awardRefusesAnyOtherPanel() public {
        uint256 id = _open(3, 2, 0);
        ISecurityStaking.VerdictSignature[] memory sigs = _firstSeats(staking.hashAward(id, sponsor), 2);

        address[] memory signers = seatSigners;
        uint256[] memory agents = seatAgents;
        (signers[0], signers[1]) = (signers[1], signers[0]);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDisputeWithAward(id, sponsor, signers, agents, sigs);

        signers = seatSigners;
        agents[2] += 1;
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDisputeWithAward(id, sponsor, signers, agents, sigs);

        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDisputeWithAward(id, sponsor, new address[](0), new uint256[](0), sigs);
        vm.expectRevert(ISecurityStaking.PanelMismatch.selector);
        staking.resolveDisputeWithAward(id, sponsor, seatSigners, new uint256[](2), sigs);
    }

    // ------------------------------------------------------------------- time

    function test_PanelEdge_awardAtTheDeadlineAndOneSecondLater() public {
        uint256 id = _open(3, 2, 0);
        ISecurityStaking.VerdictSignature[] memory sigs = _firstSeats(staking.hashAward(id, sponsor), 2);
        uint64 deadline = staking.getChallenge(id).oracleDeadline;

        vm.warp(deadline);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlineNotPassed.selector, deadline));
        staking.exitOracleTimeout(id);
        uint256 atDeadline = vm.snapshotState();
        _award(id, sponsor, sigs);
        assertEq(_state(id), SLASHED);
        vm.revertToState(atDeadline);

        vm.warp(uint256(deadline) + 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlinePassed.selector, deadline));
        _award(id, sponsor, sigs);
        staking.exitOracleTimeout(id);
        assertEq(_credit(auditor, usdc), 1_000e6);
        assertEq(_credit(challenger, usdc), 100e6);
        assertEq(_credit(sponsor, usdc), 0);
    }

    /// @dev A panel that signed both outcomes: the first to land decides, the other is void.
    function test_PanelEdge_afterARejectionNoOlderVerdictOrAwardCounts() public {
        uint256 id = _open(3, 2, 0);
        ISecurityStaking.VerdictSignature[] memory no = _firstSeats(staking.hashVerdict(id, false), 2);
        ISecurityStaking.VerdictSignature[] memory yes = _firstSeats(staking.hashVerdict(id, true), 2);
        ISecurityStaking.VerdictSignature[] memory award = _firstSeats(staking.hashAward(id, sponsor), 2);
        _verdict(id, false, no);
        assertEq(_state(id), ACTIVE);

        bytes memory wrongState =
            abi.encodeWithSelector(ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.ACTIVE);
        vm.expectRevert(wrongState);
        _verdict(id, true, yes);
        vm.expectRevert(wrongState);
        _award(id, sponsor, award);

        // The same challenger, evidence and salt again: the round number alone voids them.
        _disputeBy(challenger, id);
        bytes memory invalid = abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, seatSigners[0]);
        vm.expectRevert(invalid);
        _verdict(id, true, yes);
        vm.expectRevert(invalid);
        _verdict(id, false, no);
        vm.expectRevert(invalid);
        _award(id, sponsor, award);
        assertEq(_state(id), DISPUTED);
    }

    // ----------------------------------------------------------------- amounts

    /// @dev 70/20/10 to the unit for any stake and both decimals, when the treasury, the owner and
    ///      a credited third party are distinct from the challenger.
    function testFuzz_PanelEdge_awardSplitIsExact(uint256 amount, bool eighteen) public {
        _launch();
        _configure(3, 2, 0);
        (address token, uint256 low) = eighteen ? (address(dai), 100e18) : (address(usdc), 100e6);
        amount = bound(amount, low, low * 1e9);
        uint256 id = _stakeOf(auditor, eighteen ? dai : usdc, amount);
        _disputeBy(challenger, id);
        _award(id, sponsor, _firstSeats(staking.hashAward(id, sponsor), 2));

        uint256 seventy = amount * 7 / 10;
        uint256 twenty = amount / 5;
        assertEq(staking.claimable(sponsor, token), seventy);
        assertEq(staking.claimable(launchOwner, token), twenty);
        assertEq(staking.claimable(feeRecipient, token), amount - seventy - twenty);
        assertLe(amount - seventy - twenty - amount / 10, 2, "the fee is 10% and at most two units");
        assertEq(staking.claimable(challenger, token), amount / 10, "the bond, no more");
        assertEq(staking.claimable(auditor, token), 0);
    }
}
