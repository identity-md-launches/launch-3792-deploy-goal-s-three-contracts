// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {IModelRegistry} from "../../src/interfaces/IModelRegistry.sol";
import {LaunchBase, HungryWallet} from "../launch/LaunchBase.sol";
import {WalletGas} from "./WalletGas.sol";

/// @notice Every function a person or a bot sends does the same at a wallet's gas as with gas to
///         spare. The three calls that swallow a failed inner call (`SignatureChecker` turns an
///         ERC-1271 check that runs out of gas into "invalid") are `pushCommitBySig`,
///         `resolveDispute` and `resolveDisputeWithAward`; they are checked with wallets whose
///         signature check alone costs 400,000 gas.
contract HubWalletGasTest is LaunchBase, WalletGas {
    uint256 internal constant BURN = 400_000;

    function setUp() public {
        _launch();
        _configure(3, 2, BURN);
    }

    // ------------------------------------------- calls that catch a failed call

    function _signedPush(address signer, uint256 key) internal view returns (bytes memory) {
        bytes32 head = registry.headOf(repoId);
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = registry.hashPushCommit(repoId, head, "bafy-2", "ipfs://2", signer, deadline);
        return abi.encodeCall(
            registry.pushCommitBySig, (repoId, head, "bafy-2", "ipfs://2", signer, deadline, _sign(key, digest))
        );
    }

    function test_WalletGas_pushCommitBySig_eoa() public {
        assertSameAtWalletGas(stranger, address(registry), _signedPush(writer, writerKey));
    }

    function test_WalletGas_pushCommitBySig_hungryErc1271Wallet() public {
        (address hot, uint256 hotKey) = makeAddrAndKey("hot");
        HungryWallet wallet = new HungryWallet(hot, BURN);
        vm.prank(writer);
        registry.setMaintainer(repoId, address(wallet));
        bytes memory data = _signedPush(address(wallet), hotKey);
        assertSameAtWalletGas(stranger, address(registry), data);

        // Below that gas the push is refused as a whole: no commit, and the signature is still good.
        bytes32 head = registry.headOf(repoId);
        vm.prank(stranger);
        (bool ok, bytes memory why) = address(registry).call{gas: BURN}(data);
        assertFalse(ok, "short of gas");
        assertEq(bytes4(why), IModelRegistry.InvalidSignature.selector);
        assertEq(registry.headOf(repoId), head, "nothing pushed");
        assertEq(registry.nonces(repoId, address(wallet)), 0, "nonce not spent");
        vm.prank(stranger);
        (ok,) = address(registry).call(data);
        assertTrue(ok, "the same signature with enough gas");
        assertEq(registry.commitCount(repoId), 2);
    }

    function _verdict(uint256 id, bool upheld) internal view returns (bytes memory) {
        return abi.encodeCall(
            staking.resolveDispute,
            (id, upheld, seatSigners, seatAgents, _firstSeats(staking.hashVerdict(id, upheld), 2))
        );
    }

    function _award(uint256 id, address named) internal view returns (bytes memory) {
        return abi.encodeCall(
            staking.resolveDisputeWithAward,
            (id, named, seatSigners, seatAgents, _firstSeats(staking.hashAward(id, named), 2))
        );
    }

    function test_WalletGas_resolveDispute() public {
        _stakeOf(stranger, usdc, 500e6); // a second staker, so an upheld verdict also redistributes
        uint256 id = _stakeOf(auditor, usdc, 1_000e6 + 3);
        _bounty(usdc, 77e6 + 1);
        _disputeBy(challenger, id);
        assertSameAtWalletGas(stranger, address(staking), _verdict(id, true));
        assertSameAtWalletGas(stranger, address(staking), _verdict(id, false));

        // Short of gas nothing is settled, whichever inner call ran out.
        uint256[4] memory limits = [uint256(200_000), BURN, 2 * BURN, 2 * BURN + 40_000];
        for (uint256 i = 0; i < limits.length; ++i) {
            vm.prank(stranger);
            (bool ok,) = address(staking).call{gas: limits[i]}(_verdict(id, true));
            assertFalse(ok, "short of gas");
            assertEq(_state(id), uint8(ISecurityStaking.PositionState.DISPUTED), "still disputed");
        }
    }

    function test_WalletGas_resolveDisputeWithAward() public {
        uint256 id = _stakeOf(auditor, dai, 1_000e18 + 3);
        _bounty(dai, 77e18 + 1);
        _disputeBy(challenger, id);
        assertSameAtWalletGas(stranger, address(staking), _award(id, sponsor));
        assertSameAtWalletGas(stranger, address(staking), _award(id, challenger));
    }

    // ------------------------------------------------------- the other calls

    function test_WalletGas_registry() public {
        address reg = address(registry);
        assertSameAtWalletGas(
            stranger, reg, abi.encodeCall(registry.createRepo, ("x/lora", repoId, IModelRegistry.ModelRelation.ADAPTER))
        );
        assertSameAtWalletGas(writer, reg, abi.encodeCall(registry.pushCommit, (repoId, commitHash, "bafy-2", "")));
        assertSameAtWalletGas(writer, reg, abi.encodeCall(registry.setMaintainer, (repoId, stranger)));
        assertSameAtWalletGas(stranger, reg, abi.encodeCall(registry.invalidateNonce, (repoId)));
        assertSameAtWalletGas(writer, reg, abi.encodeCall(registry.transferRepoOwnership, (repoId, stranger)));
        vm.startPrank(writer);
        registry.setMaintainer(repoId, sponsor);
        registry.transferRepoOwnership(repoId, stranger);
        vm.stopPrank();
        assertSameAtWalletGas(stranger, reg, abi.encodeCall(registry.acceptRepoOwnership, (repoId)));
    }

    function test_WalletGas_stakeAndFund() public {
        address stk = address(staking);
        _give(usdc, auditor, 1_000e6);
        _give(usdc, sponsor, 1_000e6);
        bytes32 terms = staking.currentTermsHash();
        assertSameAtWalletGas(sponsor, stk, abi.encodeCall(staking.fundBounty, (commitHash, address(usdc), 9e6)));
        _bounty(usdc, 5e6); // parked, so the first stake also distributes it
        assertSameAtWalletGas(auditor, stk, abi.encodeCall(staking.stake, (commitHash, address(usdc), 1_000e6)));
        assertSameAtWalletGas(
            auditor, stk, abi.encodeCall(staking.stakeWithTerms, (commitHash, address(usdc), 1_000e6, terms))
        );
    }

    function test_WalletGas_challengeLifecycle() public {
        address stk = address(staking);
        uint256 id = _stakeOf(auditor, usdc, 1_000e6);
        _bounty(usdc, 50e6);
        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        _give(usdc, challenger, 100e6);
        assertSameAtWalletGas(challenger, stk, abi.encodeCall(staking.commitChallenge, (id, commitment)));
        assertSameAtWalletGas(challenger, stk, abi.encodeCall(staking.commitChallengeInRound, (id, commitment, 1)));
        _commitBy(challenger, id);
        skip(1);
        assertSameAtWalletGas(stranger, stk, abi.encodeCall(staking.claimPriority, (id, commitment)));
        assertSameAtWalletGas(challenger, stk, abi.encodeCall(staking.revealChallenge, (id, EVIDENCE, SALT, URI)));

        uint256 fork = vm.snapshotState();
        skip(1 days);
        assertSameAtWalletGas(stranger, stk, abi.encodeCall(staking.expireChallenge, (id)));
        vm.revertToState(fork);

        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        skip(14 days + 1);
        assertSameAtWalletGas(stranger, stk, abi.encodeCall(staking.exitOracleTimeout, (id)));
    }

    function test_WalletGas_releaseAndWithdraw() public {
        address stk = address(staking);
        uint256 id = _stakeOf(auditor, usdc, 1_000e6);
        _bounty(usdc, 50e6);
        skip(7 days);
        assertSameAtWalletGas(auditor, stk, abi.encodeCall(staking.release, (id)));
        vm.prank(auditor);
        staking.release(id);
        assertSameAtWalletGas(auditor, stk, abi.encodeCall(staking.withdraw, (address(usdc))));
        assertSameAtWalletGas(stranger, stk, abi.encodeCall(staking.withdrawFor, (auditor, address(usdc))));
    }

    function test_WalletGas_owner() public {
        address stk = address(staking);
        assertSameAtWalletGas(launchOwner, stk, abi.encodeCall(staking.setTreasury, (stranger)));
        assertSameAtWalletGas(launchOwner, stk, abi.encodeCall(staking.setDisputeResolver, (address(resolver), 3)));
        assertSameAtWalletGas(launchOwner, stk, abi.encodeCall(staking.tuneEconomicParams, (10e6, 1 days, 1500)));
        assertSameAtWalletGas(
            launchOwner, stk, abi.encodeCall(staking.addSupportedStablecoin, (address(new HubToken())))
        );
        assertSameAtWalletGas(launchOwner, stk, abi.encodeCall(staking.transferOwnership, (stranger)));
        assertSameAtWalletGas(launchOwner, stk, abi.encodeCall(staking.renounceOwnership, ()));
    }

    function test_WalletGas_adapter() public {
        vm.prank(stranger);
        uint256 agent = identity.register();
        vm.prank(sponsor);
        uint256 subject = identity.register();
        assertSameAtWalletGas(
            stranger,
            address(adapter),
            abi.encodeCall(adapter.attest, (address(identity), agent, commitHash, "schema", "claim", "ipfs://claim"))
        );
        IAgentReputationAdapter.BenchmarkInput memory input = IAgentReputationAdapter.BenchmarkInput({
            identityRegistry: address(identity),
            reputationRegistry: address(reputation),
            agentId: agent,
            subjectAgentId: subject,
            commitHash: commitHash,
            value: -987,
            valueDecimals: 2,
            benchmarkTag: "mmlu",
            resultURI: "ipfs://result",
            resultHash: keccak256("result")
        });
        assertSameAtWalletGas(stranger, address(adapter), abi.encodeCall(adapter.submitBenchmark, (input)));
    }
}

/// @dev The least a listed stablecoin needs at listing time.
contract HubToken {
    uint8 public constant decimals = 18;
}
