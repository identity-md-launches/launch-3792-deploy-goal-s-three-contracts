// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";
import {MockERC20, MockFeeOnTransferERC20} from "../mocks/MockERC20.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";
import {StakingBase} from "./StakingBase.sol";
import {ReentrantERC20, ShrinkingERC20, BonusERC20, BlockingERC20, NoDecimalsToken} from "./mocks/HostileTokens.sol";

contract SecurityStakingTest is StakingBase {
    uint256 internal constant S = 1_000e6;
    uint256 internal constant B = 100e6;
    uint256 internal constant NONE = type(uint256).max;

    function _err(bytes4 selector) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(selector);
    }

    function _wrongState(uint256 id, ISecurityStaking.PositionState state) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ISecurityStaking.WrongState.selector, id, state);
    }

    // ------------------------------------------------------------ constructor

    function test_Constructor_InitialState() public {
        SecurityStaking s = new SecurityStaking(owner, treasury, address(registry));
        assertEq(s.owner(), owner);
        assertEq(s.pendingOwner(), address(0));
        assertEq(s.treasury(), treasury);
        assertEq(s.modelRegistry(), address(registry));
        assertEq(s.disputeResolver(), address(0));
        assertEq(s.disputeThreshold(), 0);
        assertEq(s.minStake(), 100e6);
        assertEq(s.challengePeriod(), 7 days);
        assertEq(s.bountyFeeBps(), 500);
        assertEq(s.supportedStablecoinCount(), 0);
        assertEq(s.positionCount(), 0);
        assertEq(s.DOMAIN_SEPARATOR(), ModelHubSpec.domainSeparator("SecurityStaking", "1", block.chainid, address(s)));
    }

    function test_Constructor_RevertsOnZeroOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new SecurityStaking(address(0), treasury, address(registry));
    }

    function test_Constructor_RevertsOnZeroTreasury() public {
        vm.expectRevert(_err(ISecurityStaking.ZeroAddress.selector));
        new SecurityStaking(owner, address(0), address(registry));
    }

    /// @dev The launch rehearses constructors before the registry exists, so the constructor accepts
    ///      an address without code. No token can enter through it: every entry point that pulls a
    ///      stake or a bounty calls the registry first and reverts, with empty data, while it has none.
    function test_Constructor_RegistryWithoutCodeCanNeverTakeAToken() public {
        address noCode = makeAddr("eoa");
        SecurityStaking s = new SecurityStaking(owner, treasury, noCode);
        assertEq(s.modelRegistry(), noCode);
        vm.startPrank(owner);
        s.addSupportedStablecoin(address(usdc));
        s.setDisputeResolver(address(resolver), 2);
        vm.stopPrank();

        usdc.mint(auditor, 1_000e6);
        bytes32 terms = s.currentTermsHash();
        vm.startPrank(auditor);
        usdc.approve(address(s), type(uint256).max);
        vm.expectRevert(bytes(""));
        s.stake(COMMIT, address(usdc), 100e6);
        vm.expectRevert(bytes(""));
        s.stakeWithTerms(COMMIT, address(usdc), 100e6, terms);
        vm.expectRevert(bytes(""));
        s.fundBounty(COMMIT, address(usdc), 100e6);
        vm.stopPrank();

        assertEq(s.positionCount(), 0);
        assertEq(usdc.balanceOf(address(s)), 0);
        assertEq(usdc.balanceOf(auditor), 1_000e6);
    }

    // ------------------------------------------------------------- owner ops

    function test_SetTreasury() public {
        address next = makeAddr("next");
        vm.expectEmit(address(staking));
        emit ISecurityStaking.TreasurySet(treasury, next);
        vm.prank(owner);
        staking.setTreasury(next);
        assertEq(staking.treasury(), next);
    }

    function test_SetTreasury_Reverts() public {
        vm.prank(owner);
        vm.expectRevert(_err(ISecurityStaking.ZeroAddress.selector));
        staking.setTreasury(address(0));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.setTreasury(stranger);
    }

    function test_AddSupportedStablecoin() public {
        MockERC20 t = new MockERC20("T", "T", 8);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.StablecoinAdded(address(t), 8);
        vm.prank(owner);
        staking.addSupportedStablecoin(address(t));
        assertTrue(staking.isSupportedStablecoin(address(t)));
        assertEq(staking.stablecoinDecimals(address(t)), 8);
        assertEq(staking.supportedStablecoinCount(), 3);
        assertEq(staking.supportedStablecoinAt(0), address(usdc));
        assertEq(staking.supportedStablecoinAt(1), address(dai));
        assertEq(staking.supportedStablecoinAt(2), address(t));
        assertEq(staking.minStakeFor(address(t)), 100e8);
    }

    function test_AddSupportedStablecoin_Reverts() public {
        vm.startPrank(owner);
        vm.expectRevert(_err(ISecurityStaking.ZeroAddress.selector));
        staking.addSupportedStablecoin(address(0));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TokenAlreadySupported.selector, address(usdc)));
        staking.addSupportedStablecoin(address(usdc));
        MockERC20 low = new MockERC20("L", "L", 5);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TokenDecimalsOutOfRange.selector, uint8(5)));
        staking.addSupportedStablecoin(address(low));
        MockERC20 high = new MockERC20("H", "H", 19);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TokenDecimalsOutOfRange.selector, uint8(19)));
        staking.addSupportedStablecoin(address(high));
        NoDecimalsToken bad = new NoDecimalsToken();
        vm.expectRevert(bytes("no decimals"));
        staking.addSupportedStablecoin(address(bad));
        vm.expectRevert();
        staking.addSupportedStablecoin(makeAddr("eoaToken"));
        vm.stopPrank();
        MockERC20 t = new MockERC20("T", "T", 6);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.addSupportedStablecoin(address(t));
    }

    function test_AddSupportedStablecoin_CapAt32() public {
        vm.startPrank(owner);
        for (uint256 i = staking.supportedStablecoinCount(); i < ModelHubSpec.MAX_STABLECOINS; ++i) {
            staking.addSupportedStablecoin(address(new MockERC20("T", "T", 6)));
        }
        assertEq(staking.supportedStablecoinCount(), 32);
        MockERC20 extra = new MockERC20("T", "T", 6);
        vm.expectRevert(_err(ISecurityStaking.TooManyStablecoins.selector));
        staking.addSupportedStablecoin(address(extra));
        vm.stopPrank();
    }

    function test_SetDisputeResolver() public {
        MockDisputeResolver r = new MockDisputeResolver(address(identity), feeRecipient);
        r.setPanel(panelSigners, panelAgentIds);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.DisputeResolverSet(address(r), 3);
        vm.prank(owner);
        staking.setDisputeResolver(address(r), 3);
        assertEq(staking.disputeResolver(), address(r));
        assertEq(staking.disputeThreshold(), 3);
    }

    function test_SetDisputeResolver_RevertsOnInvalidResolver() public {
        vm.startPrank(owner);
        vm.expectRevert(_err(ISecurityStaking.ResolverInvalid.selector));
        staking.setDisputeResolver(makeAddr("eoaResolver"), 1);
        vm.expectRevert(_err(ISecurityStaking.ResolverInvalid.selector));
        staking.setDisputeResolver(address(0), 1);

        MockDisputeResolver noIdentity = new MockDisputeResolver(makeAddr("eoaIdentity"), feeRecipient);
        noIdentity.setPanel(panelSigners, panelAgentIds);
        vm.expectRevert(_err(ISecurityStaking.ResolverInvalid.selector));
        staking.setDisputeResolver(address(noIdentity), 2);

        MockDisputeResolver noFee = new MockDisputeResolver(address(identity), address(0));
        noFee.setPanel(panelSigners, panelAgentIds);
        vm.expectRevert(_err(ISecurityStaking.ResolverInvalid.selector));
        staking.setDisputeResolver(address(noFee), 2);
        vm.stopPrank();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.setDisputeResolver(address(resolver), 2);
    }

    function test_SetDisputeResolver_RevertsOnPanelBounds() public {
        MockDisputeResolver r = new MockDisputeResolver(address(identity), feeRecipient);
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelSizeOutOfRange.selector, 0));
        staking.setDisputeResolver(address(r), 1);

        address[] memory signers = new address[](17);
        uint256[] memory ids = new uint256[](17);
        for (uint256 i = 0; i < 17; ++i) {
            signers[i] = address(uint160(0x1000 + i));
            ids[i] = i + 1;
        }
        r.setPanel(signers, ids);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelSizeOutOfRange.selector, 17));
        staking.setDisputeResolver(address(r), 9);
        vm.stopPrank();
    }

    function test_SetDisputeResolver_RevertsOnInvalidPanel() public {
        MockDisputeResolver r = new MockDisputeResolver(address(identity), feeRecipient);
        address[] memory signers = new address[](3);
        uint256[] memory ids = new uint256[](3);
        (signers[0], signers[1], signers[2]) = (panelSigners[0], panelSigners[1], panelSigners[0]);
        (ids[0], ids[1], ids[2]) = (1, 2, 3);
        vm.startPrank(owner);

        r.setPanel(signers, ids); // repeated signer
        vm.expectRevert(_err(ISecurityStaking.PanelInvalid.selector));
        staking.setDisputeResolver(address(r), 2);

        signers[2] = panelSigners[2];
        ids[2] = 1; // repeated agent identity
        r.setPanel(signers, ids);
        vm.expectRevert(_err(ISecurityStaking.PanelInvalid.selector));
        staking.setDisputeResolver(address(r), 2);

        ids[2] = 3;
        signers[1] = address(0); // zero signer
        r.setPanel(signers, ids);
        vm.expectRevert(_err(ISecurityStaking.PanelInvalid.selector));
        staking.setDisputeResolver(address(r), 2);

        r.setPanel(panelSigners, new uint256[](2)); // length mismatch
        vm.expectRevert(_err(ISecurityStaking.PanelInvalid.selector));
        staking.setDisputeResolver(address(r), 2);
        vm.stopPrank();
    }

    function test_SetDisputeResolver_RevertsOnThreshold() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 0, 3));
        staking.setDisputeResolver(address(resolver), 0);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 1, 3));
        staking.setDisputeResolver(address(resolver), 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 4, 3));
        staking.setDisputeResolver(address(resolver), 4);
        vm.stopPrank();
    }

    function test_TuneEconomicParams() public {
        vm.expectEmit(address(staking));
        emit ISecurityStaking.EconomicParamsTuned(10e6, 1 days, 1500);
        vm.prank(owner);
        staking.tuneEconomicParams(10e6, 1 days, 1500);
        assertEq(staking.minStake(), 10e6);
        assertEq(staking.challengePeriod(), 1 days);
        assertEq(staking.bountyFeeBps(), 1500);
        vm.prank(owner);
        staking.tuneEconomicParams(1_000_000e6, 14 days, 0);
        assertEq(staking.minStakeFor(address(dai)), 1_000_000e18);
    }

    function test_TuneEconomicParams_Reverts() public {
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
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.tuneEconomicParams(100e6, 7 days, 500);
    }

    function testFuzz_TuneEconomicParams_StaysInBounds(uint256 minStake_, uint256 period, uint256 fee) public {
        bool ok = minStake_ >= 10e6 && minStake_ <= 1_000_000e6 && period >= 1 days && period <= 14 days && fee <= 1500;
        vm.prank(owner);
        if (!ok) vm.expectRevert();
        staking.tuneEconomicParams(minStake_, period, fee);
        assertGe(staking.minStake(), 10e6);
        assertLe(staking.minStake(), 1_000_000e6);
        assertGe(staking.challengePeriod(), 1 days);
        assertLe(staking.challengePeriod(), 14 days);
        assertLe(staking.bountyFeeBps(), 1500);
    }

    // -------------------------------------------------------------- ownership

    function test_Ownership_TwoStep() public {
        address next = makeAddr("nextOwner");
        vm.prank(owner);
        staking.transferOwnership(next);
        assertEq(staking.owner(), owner);
        assertEq(staking.pendingOwner(), next);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.acceptOwnership();
        vm.prank(next);
        staking.acceptOwnership();
        assertEq(staking.owner(), next);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        staking.setTreasury(owner);
    }

    function test_Renounce_ConfigurationFinalAndFlowsKeepWorking() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        staking.renounceOwnership();
        vm.prank(owner);
        staking.renounceOwnership();
        assertEq(staking.owner(), address(0));

        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner);
        vm.startPrank(owner);
        vm.expectRevert(unauthorized);
        staking.setTreasury(owner);
        vm.expectRevert(unauthorized);
        staking.addSupportedStablecoin(address(1));
        vm.expectRevert(unauthorized);
        staking.setDisputeResolver(address(resolver), 2);
        vm.expectRevert(unauthorized);
        staking.tuneEconomicParams(100e6, 7 days, 500);
        vm.stopPrank();

        uint256 slashed = _stake(S);
        _dispute(slashed);
        _resolve(slashed, true);
        uint256 released = _stake(S);
        skip(7 days);
        vm.prank(auditor);
        staking.release(released);
        vm.prank(auditor);
        assertEq(staking.withdraw(address(usdc)), S);
        vm.prank(challenger);
        assertEq(staking.withdraw(address(usdc)), 700e6 + B);
        _assertSolvent(usdc);
    }

    // ------------------------------------------------------------------ stake

    function test_Stake_SnapshotsTerms() public {
        _fund(usdc, auditor, S);
        uint64 deadline = uint64(block.timestamp + 7 days);
        bytes32 panelHash = ModelHubSpec.panelHash(address(identity), panelSigners, panelAgentIds);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.Staked(1, COMMIT, auditor, address(usdc), S, B, deadline);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.PositionTermsSnapshotted(
            1, treasury, address(resolver), address(identity), feeRecipient, 2, 500, panelHash
        );
        vm.prank(auditor);
        uint256 id = staking.stake(COMMIT, address(usdc), S);

        assertEq(id, 1);
        assertEq(staking.positionCount(), 1);
        ISecurityStaking.Position memory p = staking.getPosition(id);
        assertEq(p.auditor, auditor);
        assertEq(p.token, address(usdc));
        assertEq(p.commitHash, COMMIT);
        assertEq(p.amount, S);
        assertEq(p.bond, B);
        assertEq(p.rewardDebt, 0);
        assertEq(p.openedAt, block.timestamp);
        assertEq(p.challengeDeadline, deadline);
        assertEq(p.challengeRound, 0);
        assertEq(uint8(p.state), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(p.bountyFeeBps, 500);
        assertEq(p.threshold, 2);
        assertEq(p.treasury, treasury);
        assertEq(p.resolver, address(resolver));
        assertEq(p.identityRegistry, address(identity));
        assertEq(p.feeRecipient, feeRecipient);
        assertEq(p.panelHash, panelHash);
        assertEq(staking.totalStaked(COMMIT, address(usdc)), S);
        assertEq(staking.totalAccounted(address(usdc)), S);
        _assertSolvent(usdc);
    }

    function test_Stake_RevertsOnUnsupportedToken() public {
        MockERC20 other = new MockERC20("O", "O", 6);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, address(other)));
        staking.stake(COMMIT, address(other), S);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, address(other)));
        staking.minStakeFor(address(other));
    }

    function test_Stake_RevertsWhileResolverUnconfigured() public {
        SecurityStaking s = new SecurityStaking(owner, treasury, address(registry));
        vm.prank(owner);
        s.addSupportedStablecoin(address(usdc));
        usdc.mint(auditor, S);
        vm.startPrank(auditor);
        usdc.approve(address(s), S);
        vm.expectRevert(_err(ISecurityStaking.ResolverNotSet.selector));
        s.stake(COMMIT, address(usdc), S);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(s)), 0);
    }

    function test_Stake_RevertsOnUnknownCommit() public {
        bytes32 unknown = keccak256("unknown");
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, unknown));
        staking.stake(unknown, address(usdc), S);
    }

    function test_Stake_MinimumIsNormalisedToTokenDecimals() public {
        _fund(usdc, auditor, 200e6);
        _fund(dai, auditor, 200e18);
        vm.startPrank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, 100e6 - 1, 100e6));
        staking.stake(COMMIT, address(usdc), 100e6 - 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, 100e18 - 1, 100e18));
        staking.stake(COMMIT, address(dai), 100e18 - 1);
        // 100e6 raw units of an 18-decimal token is far below 100 whole coins
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.StakeBelowMinimum.selector, 100e6, 100e18));
        staking.stake(COMMIT, address(dai), 100e6);
        staking.stake(COMMIT, address(usdc), 100e6);
        staking.stake(COMMIT, address(dai), 100e18);
        vm.stopPrank();
        assertEq(staking.getPosition(2).bond, 10e18);
        assertEq(staking.totalStaked(COMMIT, address(dai)), 100e18);
        assertEq(staking.totalStaked(COMMIT, address(usdc)), 100e6);
        _assertSolvent(usdc);
        _assertSolvent(dai);
    }

    function test_Stake_RevertsWhenResolverBecameInvalid() public {
        _fund(usdc, auditor, S);
        address[] memory five = new address[](5);
        uint256[] memory ids = new uint256[](5);
        for (uint256 i = 0; i < 5; ++i) {
            five[i] = address(uint160(0x2000 + i));
            ids[i] = 10 + i;
        }
        resolver.setPanel(five, ids); // threshold 2 is no longer a majority of 5
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 2, 5));
        staking.stake(COMMIT, address(usdc), S);

        ids[4] = 10;
        resolver.setPanel(five, ids);
        vm.prank(auditor);
        vm.expectRevert(_err(ISecurityStaking.PanelInvalid.selector));
        staking.stake(COMMIT, address(usdc), S);

        resolver.setPanel(new address[](0), new uint256[](0));
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelSizeOutOfRange.selector, 0));
        staking.stake(COMMIT, address(usdc), S);

        resolver.setPanel(panelSigners, panelAgentIds);
        resolver.setFeeRecipient(address(0));
        vm.prank(auditor);
        vm.expectRevert(_err(ISecurityStaking.ResolverInvalid.selector));
        staking.stake(COMMIT, address(usdc), S);

        resolver.setFeeRecipient(feeRecipient);
        resolver.setIdentityRegistry(makeAddr("gone"));
        vm.prank(auditor);
        vm.expectRevert(_err(ISecurityStaking.ResolverInvalid.selector));
        staking.stake(COMMIT, address(usdc), S);
        assertEq(staking.positionCount(), 0);
        assertEq(usdc.balanceOf(auditor), S);
    }

    // ---------------------------------------------------------- hostile tokens

    function test_HostileToken_FeeOnTransferRefused() public {
        MockFeeOnTransferERC20 fot = new MockFeeOnTransferERC20(6, 100);
        vm.prank(owner);
        staking.addSupportedStablecoin(address(fot));
        _fund(fot, auditor, 2 * S);
        vm.startPrank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TransferAmountMismatch.selector, S, S - S / 100));
        staking.stake(COMMIT, address(fot), S);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TransferAmountMismatch.selector, 1000, 990));
        staking.fundBounty(COMMIT, address(fot), 1000);
        vm.stopPrank();
        assertEq(staking.totalAccounted(address(fot)), 0);
    }

    function test_HostileToken_ShrinkingBalanceRefused() public {
        ShrinkingERC20 t = new ShrinkingERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(t));
        _fund(t, auditor, S);
        t.mint(address(staking), 5);
        t.setSink(address(staking));
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TransferAmountMismatch.selector, S, 0));
        staking.stake(COMMIT, address(t), S);
    }

    function test_HostileToken_BonusBalanceRefused() public {
        BonusERC20 t = new BonusERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(t));
        _fund(t, auditor, S);
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TransferAmountMismatch.selector, S, S + 1));
        staking.stake(COMMIT, address(t), S);
    }

    function test_HostileToken_BondPullIsCheckedToo() public {
        // The token turns fee-on-transfer only for the challenger's bond: stake succeeds, bond fails.
        ShrinkingERC20 t = new ShrinkingERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(t));
        uint256 id = _stakeAs(auditor, COMMIT, MockERC20(address(t)), S);
        _fund(MockERC20(address(t)), challenger, B);
        t.setSink(address(staking));
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        vm.prank(challenger);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.TransferAmountMismatch.selector, B, 0));
        staking.commitChallenge(id, commitment);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
    }

    function _reentrantSetup() internal returns (ReentrantERC20 t) {
        t = new ReentrantERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(t));
    }

    function _assertBlockedByGuard(ReentrantERC20 t) internal view {
        assertFalse(t.armed(), "callback ran");
        assertFalse(t.lastCallOk(), "reentrant call must fail");
        assertEq(bytes4(t.lastCallReturn()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
    }

    function test_Reentrancy_InboundTransferCannotReenter() public {
        ReentrantERC20 t = _reentrantSetup();
        MockERC20 m = MockERC20(address(t));
        _fund(m, auditor, 3 * S);

        t.arm(address(staking), abi.encodeCall(staking.stake, (COMMIT, address(t), S)));
        vm.prank(auditor);
        uint256 id = staking.stake(COMMIT, address(t), S);
        _assertBlockedByGuard(t);

        t.arm(address(staking), abi.encodeCall(staking.withdraw, (address(t))));
        vm.prank(auditor);
        staking.fundBounty(COMMIT, address(t), 10);
        _assertBlockedByGuard(t);

        _fund(m, challenger, B);
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        t.arm(address(staking), abi.encodeCall(staking.expireChallenge, (id)));
        vm.prank(challenger);
        staking.commitChallenge(id, commitment);
        _assertBlockedByGuard(t);
        assertEq(staking.positionCount(), 1);
        assertEq(t.balanceOf(address(staking)), staking.totalAccounted(address(t)));
    }

    function test_Reentrancy_WithdrawCannotReenterAnyEntryPoint() public {
        ReentrantERC20 t = _reentrantSetup();
        MockERC20 m = MockERC20(address(t));
        uint256 id = _stakeAs(auditor, COMMIT, m, S);
        _commitAs(challenger, id);
        _revealAs(challenger, id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        bytes[] memory payloads = new bytes[](8);
        payloads[0] = abi.encodeCall(staking.withdraw, (address(t)));
        payloads[1] = abi.encodeCall(staking.stake, (COMMIT, address(t), S));
        payloads[2] = abi.encodeCall(staking.fundBounty, (COMMIT, address(t), 1));
        payloads[3] = abi.encodeCall(staking.release, (id));
        payloads[4] = abi.encodeCall(staking.commitChallenge, (id, bytes32(uint256(1))));
        payloads[5] = abi.encodeCall(staking.revealChallenge, (id, EVIDENCE, SALT, URI));
        payloads[6] = abi.encodeCall(staking.resolveDispute, (id, true, panelSigners, panelAgentIds, sigs));
        payloads[7] = abi.encodeCall(staking.exitOracleTimeout, (id));

        uint256 snapshot = vm.snapshotState();
        for (uint256 i = 0; i < payloads.length; ++i) {
            t.arm(address(staking), payloads[i]);
            vm.prank(challenger);
            assertEq(staking.withdraw(address(t)), 700e6 + B);
            _assertBlockedByGuard(t);
            assertEq(t.balanceOf(challenger), 700e6 + B);
            assertEq(staking.claimable(challenger, address(t)), 0);
            vm.revertToState(snapshot);
        }
    }

    function test_BlockedRecipientBlocksOnlyItself() public {
        BlockingERC20 t = new BlockingERC20();
        vm.prank(owner);
        staking.addSupportedStablecoin(address(t));
        MockERC20 m = MockERC20(address(t));
        uint256 id = _stakeAs(auditor, COMMIT, m, S);
        _commitAs(challenger, id);
        _revealAs(challenger, id);
        t.setBlocked(treasury, true);
        _resolve(id, true); // settles although the treasury cannot receive

        vm.prank(treasury);
        vm.expectRevert(bytes("blocked"));
        staking.withdraw(address(t));
        assertEq(staking.claimable(treasury, address(t)), 200e6);
        vm.prank(challenger);
        assertEq(staking.withdraw(address(t)), 800e6);
        vm.prank(feeRecipient);
        assertEq(staking.withdraw(address(t)), 100e6);
        t.setBlocked(treasury, false);
        vm.prank(treasury);
        assertEq(staking.withdraw(address(t)), 200e6);
        assertEq(staking.totalAccounted(address(t)), 0);
    }

    // ----------------------------------------------------------------- bounty

    function test_FundBounty_Reverts() public {
        MockERC20 other = new MockERC20("O", "O", 6);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.UnsupportedToken.selector, address(other)));
        staking.fundBounty(COMMIT, address(other), 1);
        vm.expectRevert(_err(ISecurityStaking.ZeroAmount.selector));
        staking.fundBounty(COMMIT, address(usdc), 0);
        bytes32 unknown = keccak256("unknown");
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, unknown));
        staking.fundBounty(unknown, address(usdc), 1);
    }

    function test_FundBounty_BeforeAnyStakeGoesToFirstStaker() public {
        _fund(usdc, sponsor, 50e6);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.BountyFunded(COMMIT, address(usdc), sponsor, 50e6);
        vm.prank(sponsor);
        staking.fundBounty(COMMIT, address(usdc), 50e6);
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 50e6);
        assertEq(staking.totalAccounted(address(usdc)), 50e6);

        uint256 id = _stake(S);
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 0);
        assertEq(staking.pendingBounty(id), 50e6);
        uint256 late = _stakeAs(stranger, COMMIT, usdc, S);
        assertEq(staking.pendingBounty(late), 0, "late staker does not share earlier funding");
        assertEq(staking.pendingBounty(id), 50e6);
    }

    function test_FundBounty_SharedProRataAndKeptPerPool() public {
        uint256 a = _stakeAs(auditor, COMMIT, usdc, 100e6);
        uint256 b = _stakeAs(stranger, COMMIT, usdc, 300e6);
        uint256 other = _stakeAs(stranger, COMMIT2, usdc, 300e6);
        uint256 otherToken = _stakeAs(stranger, COMMIT, dai, 300e18);
        _bounty(COMMIT, usdc, 40e6);
        assertEq(staking.pendingBounty(a), 10e6);
        assertEq(staking.pendingBounty(b), 30e6);
        assertEq(staking.pendingBounty(other), 0);
        assertEq(staking.pendingBounty(otherToken), 0);
        assertEq(staking.pendingBounty(999), 0);
        _assertSolvent(usdc);
    }

    // ---------------------------------------------------------------- release

    function test_Release_PaysStakeAndNetBounty() public {
        uint256 id = _stake(S);
        _bounty(COMMIT, usdc, 100e6);
        skip(7 days);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.Released(id, auditor, S, 95e6, 5e6);
        vm.prank(auditor);
        staking.release(id);

        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.RELEASED));
        assertEq(staking.claimable(auditor, address(usdc)), S + 95e6);
        assertEq(staking.claimable(treasury, address(usdc)), 5e6);
        assertEq(staking.totalStaked(COMMIT, address(usdc)), 0);
        assertEq(staking.pendingBounty(id), 0);
        assertEq(staking.totalAccounted(address(usdc)), S + 100e6);

        vm.expectEmit(address(staking));
        emit ISecurityStaking.Withdrawn(auditor, address(usdc), S + 95e6);
        vm.prank(auditor);
        assertEq(staking.withdraw(address(usdc)), S + 95e6);
        assertEq(usdc.balanceOf(auditor), S + 95e6);
        assertEq(staking.totalAccounted(address(usdc)), 5e6);
        vm.prank(auditor);
        vm.expectRevert(_err(ISecurityStaking.NothingToWithdraw.selector));
        staking.withdraw(address(usdc));
        _assertSolvent(usdc);
    }

    function test_Release_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PositionNotFound.selector, 1));
        staking.release(1);
        uint256 id = _stake(S);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.NotAuditor.selector, stranger));
        staking.release(id);
        uint64 deadline = staking.getPosition(id).challengeDeadline;
        skip(7 days - 1);
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadline));
        staking.release(id);

        _commitAs(challenger, id);
        vm.prank(auditor);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        staking.release(id);
        _revealAs(challenger, id);
        vm.prank(auditor);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.DISPUTED));
        staking.release(id);
    }

    function test_Release_TerminalPositionNeverChangesAgain() public {
        uint256 id = _stake(S);
        skip(7 days);
        vm.startPrank(auditor);
        staking.release(id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.RELEASED));
        staking.release(id);
        vm.stopPrank();
        vm.prank(challenger);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.RELEASED));
        staking.commitChallenge(id, bytes32(uint256(1)));
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.RELEASED));
        staking.expireChallenge(id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.RELEASED));
        staking.exitOracleTimeout(id);
    }

    // ------------------------------------------------------ commit and reveal

    function test_CommitChallenge() public {
        uint256 id = _stake(S);
        _fund(usdc, challenger, B);
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        assertEq(
            commitment,
            ModelHubSpec.challengeCommitment(block.chainid, address(staking), id, 1, challenger, EVIDENCE, SALT)
        );
        uint64 revealDeadline = uint64(block.timestamp + 1 days);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.ChallengeCommitted(id, challenger, 1, commitment, B, revealDeadline);
        vm.prank(challenger);
        staking.commitChallenge(id, commitment);

        ISecurityStaking.Challenge memory c = staking.getChallenge(id);
        assertEq(c.challenger, challenger);
        assertEq(c.commitment, commitment);
        assertEq(c.evidenceHash, bytes32(0));
        assertEq(c.committedAt, block.timestamp);
        assertEq(c.revealDeadline, revealDeadline);
        assertEq(c.oracleDeadline, 0);
        assertEq(staking.getPosition(id).challengeRound, 1);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        assertEq(staking.totalAccounted(address(usdc)), S + B);
        _assertSolvent(usdc);
    }

    function test_CommitChallenge_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PositionNotFound.selector, 7));
        staking.commitChallenge(7, bytes32(uint256(1)));
        uint256 id = _stake(S);
        vm.prank(auditor);
        vm.expectRevert(_err(ISecurityStaking.AuditorCannotChallenge.selector));
        staking.commitChallenge(id, bytes32(uint256(1)));
        vm.prank(challenger);
        vm.expectRevert(_err(ISecurityStaking.EmptyCommitment.selector));
        staking.commitChallenge(id, bytes32(0));
        vm.prank(challenger); // no bond approved
        vm.expectRevert();
        staking.commitChallenge(id, bytes32(uint256(1)));

        _commitAs(challenger, id);
        vm.prank(stranger); // one live challenge per position
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        staking.commitChallenge(id, bytes32(uint256(1)));

        uint256 late = _stake(S);
        uint64 deadline = staking.getPosition(late).challengeDeadline;
        vm.warp(deadline);
        vm.prank(challenger);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowClosed.selector, deadline));
        staking.commitChallenge(late, bytes32(uint256(1)));
    }

    function test_RevealChallenge() public {
        uint256 id = _stake(S);
        _commitAs(challenger, id);
        skip(1 days); // exactly the reveal deadline is still in time
        uint64 oracleDeadline = uint64(block.timestamp + 14 days);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.ChallengeRevealed(id, challenger, EVIDENCE, URI, oracleDeadline);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        ISecurityStaking.Challenge memory c = staking.getChallenge(id);
        assertEq(c.evidenceHash, EVIDENCE);
        assertEq(c.oracleDeadline, oracleDeadline);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));
    }

    function test_RevealChallenge_Reverts() public {
        vm.expectRevert(_wrongState(1, ISecurityStaking.PositionState.NONE));
        staking.revealChallenge(1, EVIDENCE, SALT, URI);
        uint256 id = _stake(S);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        _commitAs(challenger, id);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.NotChallenger.selector, stranger));
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        vm.startPrank(challenger);
        vm.expectRevert(_err(ISecurityStaking.RevealTooEarly.selector));
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        skip(1);
        vm.expectRevert(_err(ISecurityStaking.EmptyEvidence.selector));
        staking.revealChallenge(id, bytes32(0), SALT, URI);
        vm.expectRevert(_err(ISecurityStaking.InvalidEvidenceURI.selector));
        staking.revealChallenge(id, EVIDENCE, SALT, string(new bytes(257)));
        vm.expectRevert(_err(ISecurityStaking.CommitmentMismatch.selector));
        staking.revealChallenge(id, EVIDENCE, keccak256("wrong salt"), URI);
        vm.expectRevert(_err(ISecurityStaking.CommitmentMismatch.selector));
        staking.revealChallenge(id, keccak256("other evidence"), SALT, URI);
        uint64 revealDeadline = staking.getChallenge(id).revealDeadline;
        vm.warp(uint256(revealDeadline) + 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.RevealWindowClosed.selector, revealDeadline));
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        vm.stopPrank();
    }

    function test_RevealChallenge_AcceptsMaxLengthUri() public {
        uint256 id = _stake(S);
        _commitAs(challenger, id);
        skip(1);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, string(new bytes(256)));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));
    }

    function test_CopiedCommitmentIsWorthlessToTheCopier() public {
        uint256 id = _stake(S);
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        _fund(usdc, stranger, B);
        vm.prank(stranger); // front-runs with the commitment seen in the mempool
        staking.commitChallenge(id, commitment);
        skip(1);
        vm.prank(stranger);
        vm.expectRevert(_err(ISecurityStaking.CommitmentMismatch.selector));
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
    }

    // ------------------------------------------------------- expiry, lost reveal

    function test_ExpireChallenge_LostRevealForfeitsBondAndPausesClock() public {
        uint256 id = _stake(S);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        skip(1 days);
        _commitAs(challenger, id);
        uint64 revealDeadline = staking.getChallenge(id).revealDeadline;

        vm.warp(revealDeadline);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.RevealWindowOpen.selector, revealDeadline));
        staking.expireChallenge(id);

        vm.warp(uint256(revealDeadline) + 1);
        uint64 expected = deadline0 + 1 days + 1;
        vm.expectEmit(address(staking));
        emit ISecurityStaking.ChallengeExpired(id, challenger, B, expected);
        vm.prank(stranger); // permissionless
        staking.expireChallenge(id);

        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.getPosition(id).challengeDeadline, expected);
        assertEq(staking.getChallenge(id).challenger, address(0));
        assertEq(staking.getChallenge(id).commitment, bytes32(0));
        assertEq(staking.claimable(treasury, address(usdc)), B);
        assertEq(staking.claimable(challenger, address(usdc)), 0);
        assertEq(staking.claimable(auditor, address(usdc)), 0);

        vm.prank(challenger); // the old commitment cannot be revealed any more
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.expireChallenge(id);

        vm.warp(uint256(expected) - 1);
        vm.prank(auditor);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, expected));
        staking.release(id);
        vm.warp(expected);
        vm.prank(auditor);
        staking.release(id);
        assertEq(staking.claimable(auditor, address(usdc)), S);
        _assertSolvent(usdc);
    }

    // ---------------------------------------------------------------- verdicts

    function test_Resolve_UpheldSplits70_20_10() public {
        uint256 id = _stake(S);
        _bounty(COMMIT, usdc, 50e6);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 2);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.DisputeResolved(id, true, 2);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.Slashed(id, challenger, 700e6, 200e6, 100e6, B, 50e6);
        vm.prank(stranger); // anyone can submit the verdict
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
        assertEq(staking.claimable(challenger, address(usdc)), 700e6 + B);
        assertEq(staking.claimable(treasury, address(usdc)), 200e6);
        assertEq(staking.claimable(feeRecipient, address(usdc)), 100e6);
        assertEq(staking.claimable(auditor, address(usdc)), 0);
        assertEq(staking.totalStaked(COMMIT, address(usdc)), 0);
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 50e6, "bounty returns to the pool");
        assertEq(staking.pendingBounty(id), 0);
        assertEq(staking.getChallenge(id).challenger, challenger, "slashed challenge stays on record");
        assertEq(staking.totalAccounted(address(usdc)), S + B + 50e6);
        _assertSolvent(usdc);

        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        staking.exitOracleTimeout(id);
        vm.prank(auditor);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.SLASHED));
        staking.release(id);

        uint256 next = _stakeAs(stranger, COMMIT, usdc, S);
        assertEq(staking.pendingBounty(next), 50e6, "returned bounty goes to the next staker");
    }

    function test_Resolve_UpheldRedistributesBountyToRemainingStakers() public {
        uint256 a = _stakeAs(auditor, COMMIT, usdc, 100e6);
        uint256 b = _stakeAs(stranger, COMMIT, usdc, 300e6);
        _bounty(COMMIT, usdc, 40e6);
        _dispute(a);
        _resolve(a, true);
        // 10e6 redistributed over 300e6 floors the accumulator: one unit of dust stays in the pool
        assertEq(staking.pendingBounty(b), 40e6 - 1);
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 0);
        assertEq(staking.totalStaked(COMMIT, address(usdc)), 300e6);
        _assertSolvent(usdc);
    }

    function test_Resolve_UpheldRoundingDustGoesToDisputeFee() public {
        uint256 amount = 100e6 + 7; // 7000 bps and 2000 bps both leave a remainder
        uint256 id = _stake(amount);
        _dispute(id);
        _resolve(id, true);
        uint256 bond = amount / 10;
        uint256 toWhistleblower = amount * 7000 / 10_000;
        uint256 toTreasury = amount * 2000 / 10_000;
        uint256 toFee = amount - toWhistleblower - toTreasury;
        assertEq(staking.claimable(challenger, address(usdc)), toWhistleblower + bond);
        assertEq(staking.claimable(treasury, address(usdc)), toTreasury);
        assertEq(staking.claimable(feeRecipient, address(usdc)), toFee);
        assertEq(toFee, amount / 10 + 2, "10% plus two units of dust here");
        assertEq(
            staking.claimable(challenger, address(usdc)) + staking.claimable(treasury, address(usdc))
                + staking.claimable(feeRecipient, address(usdc)),
            amount + bond
        );
    }

    function test_Resolve_RejectedForfeitsBondAndReopens() public {
        uint256 id = _stake(S);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        _commitAs(challenger, id);
        uint64 committedAt = staking.getChallenge(id).committedAt;
        _revealAs(challenger, id);
        skip(3 days);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, false, 1, 2);
        uint64 expected = deadline0 + (uint64(block.timestamp) - committedAt);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.DisputeResolved(id, false, 2);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.ChallengeRejected(id, challenger, 90e6, 10e6, expected);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);

        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.getPosition(id).challengeDeadline, expected);
        assertEq(staking.getChallenge(id).challenger, address(0));
        assertEq(staking.getChallenge(id).oracleDeadline, 0);
        assertEq(staking.claimable(treasury, address(usdc)), 90e6);
        assertEq(staking.claimable(feeRecipient, address(usdc)), 10e6);
        assertEq(staking.claimable(challenger, address(usdc)), 0);
        assertEq(staking.claimable(auditor, address(usdc)), 0, "a friendly challenger clears nothing for free");
        assertEq(staking.totalStaked(COMMIT, address(usdc)), S);

        vm.warp(expected);
        vm.prank(auditor);
        staking.release(id);
        assertEq(staking.claimable(auditor, address(usdc)), S);
        _assertSolvent(usdc);
    }

    function test_Resolve_AllSeatsAndExactDeadline() public {
        uint256 id = _stake(S);
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](3);
        for (uint256 i = 0; i < 3; ++i) {
            sigs[i] = ISecurityStaking.VerdictSignature(i, _sign(panelKeys[i], digest));
        }
        vm.warp(staking.getChallenge(id).oracleDeadline);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.DisputeResolved(id, true, 3);
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Resolve_RevertsOnStateDeadlineAndPanel() public {
        ISecurityStaking.VerdictSignature[] memory none = new ISecurityStaking.VerdictSignature[](0);
        vm.expectRevert(_wrongState(1, ISecurityStaking.PositionState.NONE));
        staking.resolveDispute(1, true, panelSigners, panelAgentIds, none);
        uint256 id = _stake(S);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.ACTIVE));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, none);
        _commitAs(challenger, id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, none);
        _revealAs(challenger, id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);

        uint256[] memory otherIds = new uint256[](3);
        (otherIds[0], otherIds[1], otherIds[2]) = (1, 2, 4);
        vm.expectRevert(_err(ISecurityStaking.PanelMismatch.selector));
        staking.resolveDispute(id, true, panelSigners, otherIds, sigs);
        address[] memory otherSigners = new address[](3);
        (otherSigners[0], otherSigners[1], otherSigners[2]) = (panelSigners[1], panelSigners[0], panelSigners[2]);
        vm.expectRevert(_err(ISecurityStaking.PanelMismatch.selector));
        staking.resolveDispute(id, true, otherSigners, panelAgentIds, sigs);

        uint64 oracleDeadline = staking.getChallenge(id).oracleDeadline;
        vm.warp(uint256(oracleDeadline) + 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlinePassed.selector, oracleDeadline));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Resolve_RejectsDuplicateAndOutOfRangeSeats() public {
        uint256 id = _stake(S);
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](2);
        sigs[0] = ISecurityStaking.VerdictSignature(0, _sign(panelKeys[0], digest));
        sigs[1] = sigs[0]; // the same signer twice
        vm.expectRevert(_err(ISecurityStaking.SignersNotAscending.selector));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs[0] = ISecurityStaking.VerdictSignature(1, _sign(panelKeys[1], digest));
        sigs[1] = ISecurityStaking.VerdictSignature(0, _sign(panelKeys[0], digest));
        vm.expectRevert(_err(ISecurityStaking.SignersNotAscending.selector));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs[1] = ISecurityStaking.VerdictSignature(3, _sign(panelKeys[0], digest));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PanelIndexOutOfBounds.selector, 3));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Resolve_RevertsBelowThreshold() public {
        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory one = _sigs(id, true, 1, NONE);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 1, 2));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, one);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 0, 2));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, new ISecurityStaking.VerdictSignature[](0));
    }

    function test_Resolve_RejectsInvalidSignatures() public {
        uint256 id = _stake(S);
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);

        sigs[1].signature = _sign(panelKeys[2], digest); // seat 1 signed by seat 2's key
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[1]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        sigs[1].signature = hex"1234"; // malformed
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[1]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        // signatures for the opposite outcome
        sigs = _sigs(id, false, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    // ------------------------------------------------------------------ replay

    function test_Replay_VerdictOfEarlierRoundRejected() public {
        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory round1 = _sigs(id, false, 0, 1);
        bytes32 digest1 = staking.hashVerdict(id, false);
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, round1);

        // the same challenger, evidence and salt again: only the round differs
        _dispute(id);
        assertEq(staking.getPosition(id).challengeRound, 2);
        assertTrue(staking.hashVerdict(id, false) != digest1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, round1);
        _resolve(id, true);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    function test_Replay_VerdictOfOtherPositionRejected() public {
        uint256 a = _stake(S);
        uint256 b = _stake(S);
        _dispute(a);
        _dispute(b);
        ISecurityStaking.VerdictSignature[] memory sigsA = _sigs(a, true, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        staking.resolveDispute(b, true, panelSigners, panelAgentIds, sigsA);
    }

    function test_Replay_VerdictBoundToContractAndChain() public {
        SecurityStaking other = new SecurityStaking(owner, treasury, address(registry));
        assertTrue(other.DOMAIN_SEPARATOR() != staking.DOMAIN_SEPARATOR());
        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);
        bytes32 digest = staking.hashVerdict(id, true);

        vm.chainId(1);
        assertTrue(staking.hashVerdict(id, true) != digest);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);

        vm.chainId(31337);
        bytes32 structHash = ModelHubSpec.verdictStructHash(
            id, COMMIT, auditor, challenger, EVIDENCE, 1, true, staking.getPosition(id).panelHash
        );
        bytes32 foreign = ModelHubSpec.typedDataHash(other.DOMAIN_SEPARATOR(), structHash);
        assertEq(digest, ModelHubSpec.typedDataHash(staking.DOMAIN_SEPARATOR(), structHash));
        sigs[0].signature = _sign(panelKeys[0], foreign);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, panelSigners[0]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    // ------------------------------------------------------------ anti-collusion

    function test_Collusion_AuditorOnPanelCannotJudgeOwnCommit() public {
        address insider = panelSigners[0];
        uint256 id = _stakeAs(insider, COMMIT, usdc, S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, false, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, insider));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
        // the two independent seats still reach the threshold
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, _sigs(id, true, 1, 2));
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    function test_Collusion_ChallengerOnPanelCannotJudge() public {
        uint256 id = _stake(S);
        address insider = panelSigners[1];
        _commitAs(insider, id);
        _revealAs(insider, id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, insider));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Collusion_AgentOwnedByAuditorCannotJudge() public {
        // The auditor owns agent 4 and delegates its wallet to a panel signer.
        vm.prank(auditor);
        uint256 agentId = identity.register();
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory proof = _sign(panelKeys[1], identity.walletProofDigest(agentId, panelSigners[1], deadline));
        vm.prank(auditor);
        identity.setAgentWallet(agentId, panelSigners[1], deadline, proof);
        panelAgentIds[1] = agentId;
        resolver.setPanel(panelSigners, panelAgentIds);

        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, false, 1, 2);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, panelSigners[1]));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
    }

    function test_Collusion_AgentWalletOfChallengerCannotJudge() public {
        (address insider, uint256 insiderKey) = makeAddrAndKey("insiderChallenger");
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory proof = _sign(insiderKey, identity.walletProofDigest(panelAgentIds[1], insider, deadline));
        vm.prank(panelSigners[1]);
        identity.setAgentWallet(panelAgentIds[1], insider, deadline, proof);

        uint256 id = _stake(S);
        _commitAs(insider, id);
        _revealAs(insider, id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 1, 2);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, panelSigners[1]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Collusion_AgentOwnedByChallengerOrWalletOfAuditorCannotJudge() public {
        // seat 1: agent owned by the challenger; seat 2: agent wallet is the auditor
        (address aud, uint256 audKey) = makeAddrAndKey("keyedAuditor");
        vm.prank(challenger);
        uint256 agentId = identity.register();
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory proof1 = _sign(panelKeys[1], identity.walletProofDigest(agentId, panelSigners[1], deadline));
        bytes memory proof2 = _sign(audKey, identity.walletProofDigest(panelAgentIds[2], aud, deadline));
        vm.prank(challenger);
        identity.setAgentWallet(agentId, panelSigners[1], deadline, proof1);
        vm.prank(panelSigners[2]);
        identity.setAgentWallet(panelAgentIds[2], aud, deadline, proof2);
        panelAgentIds[1] = agentId;
        resolver.setPanel(panelSigners, panelAgentIds);

        uint256 id = _stakeAs(aud, COMMIT, usdc, S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, panelSigners[1]));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        sigs = _sigs(id, false, 0, 2);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ConflictedSigner.selector, panelSigners[2]));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
    }

    function test_Resolve_SignerMustStillBeAgentAuthority() public {
        uint256 id = _stake(S);
        _dispute(id);
        vm.prank(panelSigners[2]); // sells the agent: the wallet is cleared on transfer
        identity.transferFrom(panelSigners[2], stranger, panelAgentIds[2]);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 1, 2);
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.SignerNotAgentAuthority.selector, panelSigners[2], panelAgentIds[2])
        );
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    function test_Resolve_AgentWalletMaySignForAgentOwnedByThirdParty() public {
        // seat 1's agent is owned by an unrelated account; the signer is its agent wallet
        vm.prank(stranger);
        uint256 agentId = identity.register();
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory proof = _sign(panelKeys[1], identity.walletProofDigest(agentId, panelSigners[1], deadline));
        vm.prank(stranger);
        identity.setAgentWallet(agentId, panelSigners[1], deadline, proof);
        panelAgentIds[1] = agentId;
        resolver.setPanel(panelSigners, panelAgentIds);
        uint256 id = _stake(S);
        _dispute(id);
        _resolve(id, true);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));
    }

    function test_Resolve_RevertsWhenIdentityRegistryReverts() public {
        panelAgentIds[0] = 999; // never registered: ownerOf reverts
        resolver.setPanel(panelSigners, panelAgentIds);
        uint256 id = _stake(S);
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = _sigs(id, true, 0, 1);
        vm.expectRevert();
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        // the dispute still ends: seats 1 and 2 can answer, or the oracle times out
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, _sigs(id, true, 1, 2));
    }

    function test_Resolve_Erc1271PanelMember() public {
        (address walletKeyHolder, uint256 walletKey) = makeAddrAndKey("walletKey");
        MockERC1271Wallet wallet = new MockERC1271Wallet(walletKeyHolder);
        vm.prank(walletKeyHolder);
        bytes memory ret = wallet.execute(address(identity), abi.encodeWithSignature("register()"));
        panelSigners[0] = address(wallet);
        panelAgentIds[0] = abi.decode(ret, (uint256));
        resolver.setPanel(panelSigners, panelAgentIds);

        uint256 id = _stake(S);
        _dispute(id);
        bytes32 digest = staking.hashVerdict(id, true);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](2);
        sigs[0] = ISecurityStaking.VerdictSignature(0, _sign(walletKey, digest));
        sigs[1] = ISecurityStaking.VerdictSignature(1, _sign(panelKeys[1], digest));

        uint256 snapshot = vm.snapshotState();
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.SLASHED));

        vm.revertToState(snapshot);
        vm.prank(walletKeyHolder);
        wallet.rotateSigner(makeAddr("rotated")); // the wallet no longer vouches for the old key
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.InvalidVerdictSignature.selector, address(wallet)));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, sigs);
    }

    // ---------------------------------------------------- oracle silence, timeout

    function test_OracleTimeout_RefundsEveryone() public {
        uint256 id = _stake(S);
        uint256 other = _stakeAs(stranger, COMMIT, usdc, S);
        _bounty(COMMIT, usdc, 60e6);
        _dispute(id);
        uint64 oracleDeadline = staking.getChallenge(id).oracleDeadline;

        vm.warp(oracleDeadline);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.OracleDeadlineNotPassed.selector, oracleDeadline));
        staking.exitOracleTimeout(id);

        vm.warp(uint256(oracleDeadline) + 1);
        vm.expectEmit(address(staking));
        emit ISecurityStaking.OracleTimedOut(id, S, B, 30e6);
        vm.prank(stranger);
        staking.exitOracleTimeout(id);

        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.TIMED_OUT));
        assertEq(staking.claimable(auditor, address(usdc)), S);
        assertEq(staking.claimable(challenger, address(usdc)), B);
        assertEq(staking.claimable(treasury, address(usdc)), 0);
        assertEq(staking.claimable(feeRecipient, address(usdc)), 0);
        assertEq(staking.getChallenge(id).challenger, address(0));
        assertEq(staking.pendingBounty(id), 0);
        assertEq(staking.pendingBounty(other), 60e6, "accrued bounty goes back to the pool");

        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.TIMED_OUT));
        staking.exitOracleTimeout(id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.TIMED_OUT));
        staking.resolveDispute(id, true, panelSigners, panelAgentIds, new ISecurityStaking.VerdictSignature[](0));
        _assertSolvent(usdc);
    }

    function test_OracleTimeout_Reverts() public {
        vm.expectRevert(_wrongState(1, ISecurityStaking.PositionState.NONE));
        staking.exitOracleTimeout(1);
        vm.expectRevert(_wrongState(1, ISecurityStaking.PositionState.NONE));
        staking.expireChallenge(1);
        uint256 id = _stake(S);
        _commitAs(challenger, id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED));
        staking.exitOracleTimeout(id);
        _revealAs(challenger, id);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.DISPUTED));
        staking.expireChallenge(id);
        vm.prank(stranger);
        vm.expectRevert(_wrongState(id, ISecurityStaking.PositionState.DISPUTED));
        staking.commitChallenge(id, bytes32(uint256(1)));
    }

    // ---------------------------------------------------------------- snapshots

    address internal newTreasury = makeAddr("newTreasury");
    address internal newFeeRecipient = makeAddr("newFeeRecipient");
    address[] internal newSigners;
    uint256[] internal newIds;
    uint256 internal newKey;
    MockDisputeResolver internal resolver2;

    /// @dev The owner and the resolver change everything they can.
    function _rewriteEverySetting() internal {
        resolver2 = new MockDisputeResolver(address(identity), newFeeRecipient);
        address s9;
        (s9, newKey) = makeAddrAndKey("panel9");
        vm.prank(s9);
        uint256 a9 = identity.register();
        newSigners.push(s9);
        newIds.push(a9);
        resolver2.setPanel(newSigners, newIds);
        resolver.setPanel(newSigners, newIds);
        resolver.setFeeRecipient(newFeeRecipient);
        vm.startPrank(owner);
        staking.setTreasury(newTreasury);
        staking.setDisputeResolver(address(resolver2), 1);
        staking.tuneEconomicParams(10e6, 1 days, 1500);
        vm.stopPrank();
    }

    function test_Snapshot_LaterSettingsDoNotRewriteOpenPositions() public {
        uint256 id = _stake(S);
        _bounty(COMMIT, usdc, 100e6);
        bytes32 before = keccak256(abi.encode(staking.getPosition(id)));
        _rewriteEverySetting();
        assertEq(keccak256(abi.encode(staking.getPosition(id))), before);

        // a new position takes the new terms
        uint256 fresh = _stakeAs(stranger, COMMIT2, usdc, 10e6);
        ISecurityStaking.Position memory p2 = staking.getPosition(fresh);
        assertEq(p2.treasury, newTreasury);
        assertEq(p2.resolver, address(resolver2));
        assertEq(p2.feeRecipient, newFeeRecipient);
        assertEq(p2.threshold, 1);
        assertEq(p2.bountyFeeBps, 1500);
        assertEq(p2.challengeDeadline, block.timestamp + 1 days);

        // the old position is judged by its own panel and pays its own treasury
        _dispute(id);
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](1);
        sigs[0] = ISecurityStaking.VerdictSignature(0, _sign(newKey, staking.hashVerdict(id, true)));
        vm.expectRevert(_err(ISecurityStaking.PanelMismatch.selector));
        staking.resolveDispute(id, true, newSigners, newIds, sigs);
        sigs = _sigs(id, false, 0, NONE);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdNotMet.selector, 1, 2));
        staking.resolveDispute(id, false, panelSigners, panelAgentIds, sigs);
        _resolve(id, false);
        assertEq(staking.claimable(treasury, address(usdc)), 90e6);
        assertEq(staking.claimable(feeRecipient, address(usdc)), 10e6);
        assertEq(staking.claimable(newTreasury, address(usdc)), 0);
        assertEq(staking.claimable(newFeeRecipient, address(usdc)), 0);

        // released with the snapshotted 5% fee and 7-day window, not 15% and 1 day
        vm.warp(staking.getPosition(id).challengeDeadline);
        vm.prank(auditor);
        staking.release(id);
        assertEq(staking.claimable(auditor, address(usdc)), S + 95e6);
        assertEq(staking.claimable(treasury, address(usdc)), 90e6 + 5e6);
        _assertSolvent(usdc);
    }

    function test_OwnerCannotMoveFunds() public {
        uint256 id = _stake(S);
        _bounty(COMMIT, usdc, 10e6);
        bytes32 before = keccak256(abi.encode(staking.getPosition(id)));
        vm.startPrank(owner);
        staking.setTreasury(owner);
        staking.tuneEconomicParams(1_000_000e6, 14 days, 0);
        vm.expectRevert(_err(ISecurityStaking.NothingToWithdraw.selector));
        staking.withdraw(address(usdc));
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.NotAuditor.selector, owner));
        staking.release(id);
        vm.stopPrank();
        assertEq(keccak256(abi.encode(staking.getPosition(id))), before);
        assertEq(staking.pendingBounty(id), 10e6);
        assertEq(usdc.balanceOf(address(staking)), S + 10e6);
    }

    function test_DirectDonationIsNeverAccounted() public {
        uint256 id = _stake(S);
        usdc.mint(address(staking), 123);
        assertEq(staking.totalAccounted(address(usdc)), S);
        assertGt(usdc.balanceOf(address(staking)), staking.totalAccounted(address(usdc)));
        skip(7 days);
        vm.prank(auditor);
        staking.release(id);
        vm.prank(auditor);
        assertEq(staking.withdraw(address(usdc)), S);
        assertEq(usdc.balanceOf(address(staking)), 123);
    }
}
