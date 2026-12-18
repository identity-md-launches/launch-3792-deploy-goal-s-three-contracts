// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ModelRegistry} from "../../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../../src/interfaces/ISecurityStaking.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockDisputeResolver} from "../../mocks/MockDisputeResolver.sol";
import {MockERC1271Wallet} from "../../mocks/MockERC1271Wallet.sol";
import {MockERC8004Identity} from "../../mocks/MockERC8004Identity.sol";
import {HubHandlerBase} from "./HubHandlerBase.sol";

/// @notice Drives SecurityStaking over the real ModelRegistry: stakes, bounties, bonded
///         commit-reveal challenges, N-of-M verdicts, expiries, oracle timeouts, releases,
///         withdrawals, the owner's bounded setters and its 2-step hand-over and renunciation,
///         resolver-side panel and fee-recipient changes, direct token donations and synthetic
///         time. The ghost keeps its own money ledger and its own copy of every position.
/// @dev Panel seats (all agents live in one ERC-8004 identity registry):
///        seat 0  actor 0, an EOA that also stakes and challenges (party conflicts)
///        seat 1  an ERC-1271 wallet
///        seat 2  an EOA
///        seat 3  an EOA that owns two agents
///        seat 4  the agent wallet of seat 3's second agent (shares seat 3's controller)
///        seat 5  actor 2, an EOA that also stakes and challenges
///        seat 6, 7, 8  EOAs
///      Panel A is seats 0-4 or, after a resolver-side swap, seats 0-3 and 8; panel B is seats 5-7.
contract HubStakingHandler is HubHandlerBase {
    bytes32 private constant VERDICT_TYPEHASH = keccak256(
        "DisputeVerdict(uint256 positionId,bytes32 commitHash,address auditor,address challenger,bytes32 evidenceHash,uint32 challengeRound,bool upheld,bytes32 panelHash)"
    );
    bytes32 private constant COMMITMENT_TYPEHASH = keccak256(
        "ChallengeCommitment(uint256 chainId,address staking,uint256 positionId,uint32 challengeRound,address challenger,bytes32 evidenceHash,bytes32 salt)"
    );

    uint8 internal constant NONE = 0;
    uint8 internal constant ACTIVE = 1;
    uint8 internal constant COMMITTED = 2;
    uint8 internal constant DISPUTED = 3;
    uint8 internal constant RELEASED = 4;
    uint8 internal constant SLASHED = 5;
    uint8 internal constant TIMED_OUT = 6;

    uint256 public constant TOKENS = 3;
    uint256 public constant MAX_POSITIONS = 24;

    SecurityStaking public immutable staking;
    MockERC8004Identity public immutable identity;
    MockERC1271Wallet public immutable panelWallet;
    bytes32 private immutable _domainSeparator;

    MockERC20[3] public tokens; // 6, 18 and 8 decimals; the third is supported only once the owner adds it
    MockERC20 public lowDecimals; // 5 decimals: never supportable
    MockERC20 public highDecimals; // 19 decimals: never supportable
    MockDisputeResolver[2] public resolvers;
    address[2] public owners;
    address[3] public treasuries;
    address[3] public feeRecipients;
    address[] public accounts; // every address that can ever hold a credit

    struct Seat {
        address signer;
        uint256 key;
        uint256 agentId;
        address owner;
        address wallet;
    }

    Seat[9] private _seats;
    mapping(uint256 cfg => uint8[]) private _cfgSeats;
    mapping(uint256 cfg => bytes32) private _cfgHash;

    struct GPos {
        address auditor;
        uint8 token;
        bytes32 commitHash;
        uint256 amount;
        uint256 bond;
        uint64 openedAt;
        uint64 deadline;
        uint32 round;
        uint8 state;
        uint16 feeBps;
        uint8 threshold;
        address treasury;
        address resolver;
        address feeRecipient;
        bytes32 panelHash;
        uint8 cfg;
        uint8 terminalCount;
        // live challenge
        address challenger;
        uint64 committedAt;
        uint64 revealDeadline;
        uint64 oracleDeadline;
        bytes32 commitment;
        bytes32 evidence;
        bytes32 salt;
        bool revealed;
    }

    mapping(uint256 => GPos) private _pos;
    uint256 public posCount;

    // ghost: current terms
    address public gOwner;
    address public gPendingOwner;
    address public gTreasury;
    uint8 public gResolver; // index into resolvers
    uint256 public gThreshold;
    uint256 public gMinStake = 100e6;
    uint256 public gPeriod = 7 days;
    uint256 public gFeeBps = 500;
    address[2] public gFeeRecipient;
    uint8[2] public gCfg;
    bool[3] public gSupported;
    address[] public gStablecoins;
    bool public renounced;

    // ghost: money, per token index
    uint256[3] public gIn;
    uint256[3] public gOut;
    uint256[3] public gDonated;
    uint256[3] public gLiveStake;
    uint256[3] public gLiveBond;
    uint256[3] public gBountyFunded;
    uint256[3] public gBountyPaid;
    mapping(address => uint256[3]) private _claim;
    uint256[3] public gCredited;
    uint256[3] public gSlashedStake;
    uint256[3] public gSlashPaid;

    struct GPool {
        bytes32 commitHash;
        uint8 token;
        uint256 funded;
        uint256 paid;
        uint256 live;
    }

    GPool[] private _pools;
    mapping(bytes32 => uint256) private _poolIndex; // +1

    constructor(ModelRegistry registry_, MockERC8004Identity identity_) HubHandlerBase(registry_) {
        identity = identity_;
        owners = [vm.addr(0xA11CE), vm.addr(0xB0B)];
        treasuries = [vm.addr(0x7EA5), vm.addr(0x7EA6), actor(5)];
        feeRecipients = [vm.addr(0xFEE1), vm.addr(0xFEE2), actor(4)];
        for (uint256 i = 0; i < ACTORS; ++i) {
            accounts.push(actor(i));
        }
        accounts.push(treasuries[0]);
        accounts.push(treasuries[1]);
        accounts.push(feeRecipients[0]);
        accounts.push(feeRecipients[1]);

        tokens[0] = new MockERC20("USD Coin", "USDC", 6);
        tokens[1] = new MockERC20("Dai", "DAI", 18);
        tokens[2] = new MockERC20("PayPal USD", "PYUSD", 8);
        lowDecimals = new MockERC20("Low", "LOW", 5);
        highDecimals = new MockERC20("High", "HIGH", 19);

        panelWallet = new MockERC1271Wallet(vm.addr(_panelKey(1)));
        _buildSeats();
        for (uint8 i = 0; i < 5; ++i) {
            _cfgSeats[0].push(i);
            _cfgSeats[2].push(i == 4 ? 8 : i);
        }
        for (uint8 i = 5; i < 8; ++i) {
            _cfgSeats[1].push(i);
        }
        for (uint256 c = 0; c < 3; ++c) {
            (address[] memory signers, uint256[] memory agentIds) = panelOf(c);
            _cfgHash[c] = keccak256(abi.encode(address(identity_), signers, agentIds));
        }
        resolvers[0] = new MockDisputeResolver(address(identity_), feeRecipients[0]);
        resolvers[1] = new MockDisputeResolver(address(identity_), feeRecipients[1]);
        _setPanel(0, 0);
        _setPanel(1, 1);
        gFeeRecipient = [feeRecipients[0], feeRecipients[1]];

        staking = new SecurityStaking(owners[0], treasuries[0], address(registry_));
        _domainSeparator = _domain("SecurityStaking", address(staking));
        gOwner = owners[0];
        gTreasury = treasuries[0];
        vm.startPrank(owners[0]);
        staking.addSupportedStablecoin(address(tokens[0]));
        staking.addSupportedStablecoin(address(tokens[1]));
        staking.setDisputeResolver(address(resolvers[0]), 3);
        vm.stopPrank();
        gSupported[0] = true;
        gSupported[1] = true;
        gStablecoins.push(address(tokens[0]));
        gStablecoins.push(address(tokens[1]));
        gResolver = 0;
        gThreshold = 3;
        _declare("stake");
        _declare("stakeWithTerms");
        _declare("fundBounty");
        _declare("commitChallenge");
        _declare("revealChallenge");
        _declare("expireChallenge");
        _declare("resolveDispute.upheld");
        _declare("resolveDispute.rejected");
        _declare("exitOracleTimeout");
        _declare("release");
        _declare("withdraw");
        _declare("withdraw.again");
        _declare("setTreasury");
        _declare("tuneEconomicParams");
        _declare("setDisputeResolver");
        _declare("addSupportedStablecoin");
        _declare("transferOwnership");
        _declare("acceptOwnership");
        _declare("renounceOwnership");
        _declare("warp");
        _declare("donate");
        _declare("resolver.setFeeRecipient");
        _declare("resolver.setPanel");
        _declare("resettle.release");
        _declare("resettle.commitChallenge");
        _declare("resettle.revealChallenge");
        _declare("resettle.expireChallenge");
        _declare("resettle.exitOracleTimeout");
        _declare("resettle.resolveDispute");
    }

    function _buildSeats() private {
        MockERC8004Identity id = identity;
        for (uint256 i = 0; i < 9; ++i) {
            uint256 key = i == 0 ? actorKey(0) : i == 5 ? actorKey(2) : _panelKey(i);
            address signer = i == 1 ? address(panelWallet) : vm.addr(key);
            address agentOwner = i == 4 ? vm.addr(_panelKey(3)) : signer;
            vm.prank(agentOwner);
            uint256 agentId = id.register();
            if (i == 4) {
                // Seat 4 signs as the agent wallet of an agent that seat 3's signer owns.
                uint256 deadline = block.timestamp + 1 days;
                bytes memory proof = _sign(key, id.walletProofDigest(agentId, signer, deadline));
                vm.prank(agentOwner);
                id.setAgentWallet(agentId, signer, deadline, proof);
            }
            _seats[i] = Seat(signer, key, agentId, agentOwner, signer);
        }
    }

    function _panelKey(uint256 i) private pure returns (uint256) {
        return uint256(keccak256(abi.encode("modelhub.invariant.panel", i)));
    }

    function _setPanel(uint256 resolverIndex, uint8 cfg) private {
        (address[] memory signers, uint256[] memory agentIds) = panelOf(cfg);
        resolvers[resolverIndex].setPanel(signers, agentIds);
        gCfg[resolverIndex] = cfg;
    }

    function panelOf(uint256 cfg) public view returns (address[] memory signers, uint256[] memory agentIds) {
        uint8[] storage idx = _cfgSeats[cfg];
        signers = new address[](idx.length);
        agentIds = new uint256[](idx.length);
        for (uint256 i = 0; i < idx.length; ++i) {
            signers[i] = _seats[idx[i]].signer;
            agentIds[i] = _seats[idx[i]].agentId;
        }
    }

    function selectors() external pure returns (bytes4[] memory s) {
        s = new bytes4[](11);
        s[0] = this.stake.selector;
        s[1] = this.fundBounty.selector;
        s[2] = this.challenge.selector;
        s[3] = this.adjudicate.selector;
        s[4] = this.release.selector;
        s[5] = this.withdraw.selector;
        s[6] = this.governance.selector;
        s[7] = this.environment.selector;
        s[8] = this.resettle.selector;
        // Listed twice: the challenge life cycle needs several calls in a row to reach a verdict.
        s[9] = this.challenge.selector;
        s[10] = this.adjudicate.selector;
    }

    function ghostState(uint256 id) external view returns (uint8) {
        return _pos[id].state;
    }

    function ghostClaim(address who, uint256 token) external view returns (uint256) {
        return _claim[who][token];
    }

    function accountCount() external view returns (uint256) {
        return accounts.length;
    }

    // ------------------------------------------------------------------- seed

    /// @notice Two open positions and a bounty, so challenges can start at the first call of a run.
    function seed() external {
        bytes32 commitHash = _pickCommit(0);
        doStake(1, commitHash, 0, 137_000_003, 0);
        doStake(3, commitHash, 1, 250e18 + 7, 1);
        doFund(4, commitHash, 0, 55_000_001);
    }

    // ------------------------------------------------------------ fuzz entry

    function stake(uint256 seed_) public {
        if (posCount >= MAX_POSITIONS) return;
        bytes32 commitHash = _sub(seed_, 1) % 9 == 0 ? keccak256(abi.encode("no-commit", seed_)) : _pickCommit(seed_);
        uint8 token = uint8(_sub(seed_, 2) % TOKENS);
        uint256 minimum = _minFor(token);
        uint256 amount =
            _sub(seed_, 3) % 10 == 0 ? minimum - 1 - _sub(seed_, 4) % 1000 : minimum + _sub(seed_, 4) % (minimum * 4);
        uint8 pin = uint8(_sub(seed_, 5) % 8); // 1, 2 pinned to the live terms; 3 pinned to stale terms
        doStake(_sub(seed_, 0), commitHash, token, amount, pin == 3 ? 2 : (pin == 1 || pin == 2) ? 1 : 0);
    }

    function fundBounty(uint256 seed_) external {
        bytes32 commitHash = _sub(seed_, 1) % 9 == 0 ? keccak256(abi.encode("no-commit", seed_)) : _pickCommit(seed_);
        uint8 token = uint8(_sub(seed_, 2) % TOKENS);
        uint256 amount = _sub(seed_, 3) % 10 == 0 ? 0 : 1 + _sub(seed_, 4) % (_minFor(token) * 3);
        doFund(_sub(seed_, 0), commitHash, token, amount);
    }

    /// @notice Move a challenge forward: reveal a committed one, or commit a new one. Every third
    ///         call first lets the panel answer a dispute that is waiting, so verdicts are reached
    ///         within the run's depth.
    function challenge(uint256 seed_) public {
        uint256 disputed = _pick(seed_, DISPUTED);
        if (disputed != 0 && _sub(seed_, 9) % 3 == 0) {
            doResolve(disputed, _sub(seed_, 10) % 3 != 0, 0, 0);
            return;
        }
        uint256 committed = _pick(seed_, COMMITTED);
        uint256 open = _pickActive(seed_, true);
        if (committed != 0 && (open == 0 || _sub(seed_, 0) % 3 != 0)) {
            uint8 mode = uint8(_sub(seed_, 1) % 12); // 1 early, 2 wrong salt, 3 not the challenger
            doReveal(committed, mode > 3 ? 0 : mode);
        } else if (open != 0) {
            GPos storage p = _pos[open];
            address caller = actor(_sub(seed_, 2));
            if (_sub(seed_, 3) % 8 == 0) caller = p.auditor;
            else if (caller == p.auditor) caller = actor(_sub(seed_, 2) % ACTORS + 1);
            doCommit(open, caller, _sub(seed_, 4) % 10 == 0, seed_);
        } else {
            stake(seed_);
        }
    }

    /// @notice End a challenge: an N-of-M verdict, an oracle timeout, or an expiry of an
    ///         unrevealed commitment.
    function adjudicate(uint256 seed_) external {
        uint256 disputed = _pick(seed_, DISPUTED);
        uint256 committed = _pick(seed_, COMMITTED);
        uint256 kind = _sub(seed_, 0) % 8;
        if (disputed != 0 && (kind < 6 || committed == 0)) {
            if (kind < 5) {
                uint8 mode = uint8(_sub(seed_, 1) % 10); // 1 random seats, 2 duplicate, 3 other verdict, 4 foreign panel
                doResolve(disputed, _sub(seed_, 2) % 2 == 0, mode > 4 ? 0 : mode, _sub(seed_, 3));
            } else {
                doTimeout(disputed, _sub(seed_, 4) % 4 != 0);
            }
        } else if (committed != 0) {
            if (kind % 2 == 0) doReveal(committed, 0);
            else doExpire(committed, _sub(seed_, 4) % 4 != 0, actor(_sub(seed_, 5)));
        } else {
            challenge(seed_);
        }
    }

    function release(uint256 seed_) external {
        uint256 id = _pickActive(seed_, false);
        if (id == 0) {
            stake(seed_);
            return;
        }
        address caller = _sub(seed_, 0) % 8 == 0 ? actor(_sub(seed_, 1)) : _pos[id].auditor;
        doRelease(id, caller, _sub(seed_, 2) % 2 == 0);
    }

    function withdraw(uint256 seed_) external {
        uint8 token = uint8(_sub(seed_, 1) % TOKENS);
        uint256 n = accounts.length;
        address who = accounts[_sub(seed_, 0) % n];
        // Prefer an account that has something to take.
        for (uint256 k = 0; k < n && _claim[who][token] == 0; ++k) {
            who = accounts[(_sub(seed_, 0) % n + k) % n];
        }
        doWithdraw(who, token);
    }

    function governance(uint256 seed_) external {
        uint256 kind = _sub(seed_, 0) % 16;
        address caller = _sub(seed_, 1) % 6 == 0 ? actor(_sub(seed_, 2)) : gOwner;
        if (caller == address(0)) caller = owners[_sub(seed_, 2) % 2]; // renounced: former owners try
        if (kind < 3) {
            uint256 t = _sub(seed_, 3) % 4;
            doSetTreasury(caller, t == 3 ? address(0) : treasuries[t]);
        } else if (kind < 7) {
            uint256 minStake_ = _sub(seed_, 3) % 5 == 0
                ? (_sub(seed_, 4) % 2 == 0 ? 10e6 - 1 : 1_000_000e6 + 1)
                : 10e6 + _sub(seed_, 4) % 490e6;
            uint256 period = _sub(seed_, 5) % 7 == 0
                ? (_sub(seed_, 6) % 2 == 0 ? 1 days - 1 : 14 days + 1)
                : 1 days + _sub(seed_, 6) % (13 days + 1);
            uint256 fee = _sub(seed_, 7) % 6 == 0 ? 1501 + _sub(seed_, 8) % 9000 : _sub(seed_, 8) % 1501;
            doTune(caller, minStake_, period, fee);
        } else if (kind < 10) {
            uint256 which = _sub(seed_, 3) % 2;
            uint256 threshold = which == 0 ? 3 + _sub(seed_, 4) % 2 : 2 + _sub(seed_, 4) % 2;
            address target = address(resolvers[which]);
            uint256 hostile = _sub(seed_, 5) % 8;
            if (hostile == 0) threshold = which == 0 ? 2 : 1; // not a strict majority
            if (hostile == 1) threshold = 6; // more than the panel
            if (hostile == 2) target = actor(0); // no code
            doSetResolver(caller, target, threshold);
        } else if (kind < 12) {
            doAddStablecoin(caller, uint8(_sub(seed_, 3) % 5));
        } else if (kind < 14) {
            doTransferOwner(caller, _sub(seed_, 3) % 5 == 0 ? actor(_sub(seed_, 4)) : owners[_sub(seed_, 4) % 2]);
        } else if (kind == 14) {
            doAcceptOwner(_sub(seed_, 3) % 4 == 0 ? actor(_sub(seed_, 4)) : gPendingOwner);
        } else {
            // The owner renounces only late in a run, so the bounded setters stay exercised.
            if (caller == gOwner && (posCount < 5 || _sub(seed_, 3) % 3 == 0)) caller = actor(_sub(seed_, 2));
            doRenounce(caller);
        }
    }

    /// @notice Time, donations and resolver-side changes: things no party of a position controls.
    function environment(uint256 seed_) external {
        uint256 kind = _sub(seed_, 0) % 10;
        if (kind < 5) {
            uint256[7] memory steps = [uint256(1), 1 hours, 1 days, 1 days + 1, 3 days, 7 days, 14 days + 1];
            skip(steps[_sub(seed_, 1) % 7]);
            _note("warp", true, true);
        } else if (kind < 6) {
            uint8 token = uint8(_sub(seed_, 1) % TOKENS);
            uint256 amount = 1 + _sub(seed_, 2) % 1e9;
            address from = actor(_sub(seed_, 3));
            tokens[token].mint(from, amount);
            vm.prank(from);
            tokens[token].transfer(address(staking), amount);
            gDonated[token] += amount;
            _note("donate", true, true);
        } else if (kind < 8) {
            uint256 which = _sub(seed_, 1) % 2;
            address recipient = feeRecipients[_sub(seed_, 2) % 3];
            resolvers[which].setFeeRecipient(recipient);
            gFeeRecipient[which] = recipient;
            _note("resolver.setFeeRecipient", true, true);
        } else {
            _setPanel(0, gCfg[0] == 0 ? 2 : 0);
            _note("resolver.setPanel", true, true);
        }
    }

    /// @notice Every state-changing entry point against a position that is already settled.
    function resettle(uint256 seed_) external {
        uint256 start = _sub(seed_, 0);
        uint256 id;
        for (uint256 k = 0; k < posCount; ++k) {
            uint256 candidate = (start % posCount + k) % posCount + 1;
            if (_pos[candidate].state >= RELEASED) {
                id = candidate;
                break;
            }
        }
        if (id == 0) return;
        doResettle(id, actor(_sub(seed_, 1)));
    }

    // --------------------------------------------------------------- directed

    /// @param pin 0 `stake`, 1 `stakeWithTerms` with the live terms, 2 with stale terms.
    function doStake(uint256 actorIndex, bytes32 commitHash, uint8 token, uint256 amount, uint8 pin)
        public
        returns (uint256 id)
    {
        address who = actor(actorIndex);
        uint8 cfg = gCfg[gResolver];
        bool expected = gSupported[token] && registry.commitExists(commitHash) && amount >= _minFor(token) && pin != 2
            && _usable(cfg, who, address(0)) >= gThreshold;
        tokens[token].mint(who, amount);
        vm.prank(who);
        tokens[token].approve(address(staking), amount);

        bool ok;
        vm.prank(who);
        if (pin == 0) {
            try staking.stake(commitHash, address(tokens[token]), amount) returns (uint256 positionId) {
                ok = true;
                id = positionId;
            } catch {}
        } else {
            bytes32 terms = pin == 1 ? _termsHash() : keccak256("stale terms");
            try staking.stakeWithTerms(commitHash, address(tokens[token]), amount, terms) returns (uint256 positionId) {
                ok = true;
                id = positionId;
            } catch {}
        }
        if (ok) {
            if (id != posCount + 1) _violate("stake: position id is not the next id");
            posCount = id;
            GPos storage p = _pos[id];
            p.auditor = who;
            p.token = token;
            p.commitHash = commitHash;
            p.amount = amount;
            p.bond = amount * 1000 / 10_000;
            p.openedAt = uint64(block.timestamp);
            p.deadline = uint64(block.timestamp + gPeriod);
            p.state = ACTIVE;
            p.feeBps = uint16(gFeeBps);
            p.threshold = uint8(gThreshold);
            p.treasury = gTreasury;
            p.resolver = address(resolvers[gResolver]);
            p.feeRecipient = gFeeRecipient[gResolver];
            p.panelHash = _cfgHash[cfg];
            p.cfg = cfg;
            gIn[token] += amount;
            gLiveStake[token] += amount;
            _pool(commitHash, token).live += amount;
        }
        _note(pin == 0 ? "stake" : "stakeWithTerms", expected, ok);
    }

    function doFund(uint256 actorIndex, bytes32 commitHash, uint8 token, uint256 amount) public {
        address who = actor(actorIndex);
        bool expected = gSupported[token] && amount != 0 && registry.commitExists(commitHash);
        tokens[token].mint(who, amount);
        vm.prank(who);
        tokens[token].approve(address(staking), amount);
        bool ok;
        vm.prank(who);
        try staking.fundBounty(commitHash, address(tokens[token]), amount) {
            ok = true;
            gIn[token] += amount;
            gBountyFunded[token] += amount;
            _pool(commitHash, token).funded += amount;
        } catch {}
        _note("fundBounty", expected, ok);
    }

    function doCommit(uint256 id, address caller, bool zeroCommitment, uint256 seed_) public {
        GPos storage p = _pos[id];
        bytes32 evidence = keccak256(abi.encode("evidence", seed_, id));
        bytes32 salt = keccak256(abi.encode("salt", seed_, id));
        bytes32 commitment = zeroCommitment
            ? bytes32(0)
            : keccak256(
                abi.encode(
                    COMMITMENT_TYPEHASH, block.chainid, address(staking), id, p.round + 1, caller, evidence, salt
                )
            );
        bool expected = p.state == ACTIVE && caller != p.auditor && block.timestamp < p.deadline && !zeroCommitment
            && _usable(p.cfg, p.auditor, caller) >= p.threshold;
        tokens[p.token].mint(caller, p.bond);
        vm.prank(caller);
        tokens[p.token].approve(address(staking), p.bond);
        bool ok;
        vm.prank(caller);
        try staking.commitChallenge(id, commitment) {
            ok = true;
            ++p.round;
            p.state = COMMITTED;
            p.challenger = caller;
            p.committedAt = uint64(block.timestamp);
            p.revealDeadline = uint64(block.timestamp + 1 days);
            p.oracleDeadline = 0;
            p.commitment = commitment;
            p.evidence = evidence;
            p.salt = salt;
            p.revealed = false;
            gIn[p.token] += p.bond;
            gLiveBond[p.token] += p.bond;
        } catch {}
        _note("commitChallenge", expected, ok);
    }

    /// @param mode 0 reveal (one second later when still in the commit block), 1 reveal without
    ///        waiting, 2 wrong salt, 3 somebody else reveals.
    function doReveal(uint256 id, uint8 mode) public {
        GPos storage p = _pos[id];
        if (mode != 1 && block.timestamp == p.committedAt) skip(1);
        address caller = mode == 3 ? actor(_actorIndexOtherThan(p.challenger)) : p.challenger;
        bytes32 salt = mode == 2 ? keccak256("wrong salt") : p.salt;
        bool expected = p.state == COMMITTED && mode != 2 && mode != 3 && block.timestamp > p.committedAt
            && block.timestamp <= p.revealDeadline;
        bool ok;
        vm.prank(caller);
        try staking.revealChallenge(id, p.evidence, salt, "ipfs://evidence") {
            ok = true;
            p.state = DISPUTED;
            p.revealed = true;
            p.oracleDeadline = uint64(block.timestamp + 14 days);
        } catch {}
        _note("revealChallenge", expected, ok);
    }

    function doExpire(uint256 id, bool warp, address caller) public {
        GPos storage p = _pos[id];
        if (warp && p.state == COMMITTED && block.timestamp <= p.revealDeadline) {
            vm.warp(uint256(p.revealDeadline) + 1);
        }
        bool expected = p.state == COMMITTED && block.timestamp > p.revealDeadline;
        bool ok;
        vm.prank(caller);
        try staking.expireChallenge(id) {
            ok = true;
            _creditTo(p.treasury, p.token, p.bond);
            gLiveBond[p.token] -= p.bond;
            _reopen(p);
        } catch {}
        _note("expireChallenge", expected, ok);
    }

    /// @param mode 0 the first N usable seats, 1 the seats of `mask`, 2 a seat twice, 3 signatures
    ///        over the opposite verdict, 4 another panel's seats.
    function doResolve(uint256 id, bool upheld, uint8 mode, uint256 mask) public {
        GPos storage p = _pos[id];
        uint8 cfg = mode == 4 ? (p.cfg == 1 ? 0 : 1) : p.cfg;
        if (mode != 1) mask = _honestMask(id, cfg);
        (address[] memory signers, uint256[] memory agentIds) = panelOf(cfg);
        ISecurityStaking.VerdictSignature[] memory sigs =
            _signatures(cfg, mask, _verdictDigest(id, mode == 3 ? !upheld : upheld), mode == 2);
        bool expected = p.state == DISPUTED && (mode == 0 || mode == 1) && block.timestamp <= p.oracleDeadline
            && _maskValid(id, cfg, mask);
        bool ok;
        vm.prank(actor(mask)); // anybody may relay a verdict
        try staking.resolveDispute(id, upheld, signers, agentIds, sigs) {
            ok = true;
            if (upheld) _slash(p);
            else _reject(p);
        } catch {}
        _note(upheld ? "resolveDispute.upheld" : "resolveDispute.rejected", expected, ok);
    }

    function doTimeout(uint256 id, bool warp) public {
        GPos storage p = _pos[id];
        if (warp && p.state == DISPUTED && block.timestamp <= p.oracleDeadline) vm.warp(uint256(p.oracleDeadline) + 1);
        bool expected = p.state == DISPUTED && block.timestamp > p.oracleDeadline;
        bool ok;
        try staking.exitOracleTimeout(id) {
            ok = true;
            _creditTo(p.auditor, p.token, p.amount);
            _creditTo(p.challenger, p.token, p.bond);
            gLiveBond[p.token] -= p.bond;
            _terminal(p, TIMED_OUT);
        } catch {}
        _note("exitOracleTimeout", expected, ok);
    }

    function doRelease(uint256 id, address caller, bool warp) public {
        GPos storage p = _pos[id];
        if (warp && p.state == ACTIVE && block.timestamp < p.deadline) vm.warp(p.deadline);
        bool expected = p.state == ACTIVE && caller == p.auditor && block.timestamp >= p.deadline;
        uint256 gross = staking.pendingBounty(id);
        bool ok;
        vm.prank(caller);
        try staking.release(id) {
            ok = true;
            uint256 fee = gross * p.feeBps / 10_000;
            _creditTo(p.auditor, p.token, p.amount + gross - fee);
            _creditTo(p.treasury, p.token, fee);
            gBountyPaid[p.token] += gross;
            _pool(p.commitHash, p.token).paid += gross;
            _terminal(p, RELEASED);
        } catch {}
        _note("release", expected, ok);
    }

    function doWithdraw(address who, uint8 token) public {
        uint256 owed = _claim[who][token];
        uint256 balanceBefore = tokens[token].balanceOf(who);
        bool ok;
        vm.prank(who);
        try staking.withdraw(address(tokens[token])) returns (uint256 amount) {
            ok = true;
            if (amount != owed) _violate("withdraw: paid something other than the credit");
            if (tokens[token].balanceOf(who) != balanceBefore + owed) {
                _violate("withdraw: balance moved by another amount");
            }
            _claim[who][token] = 0;
            gOut[token] += amount;
        } catch {}
        _note("withdraw", owed != 0, ok);
        if (ok) {
            // The credit is consumed: taking it again must fail.
            bool again;
            vm.prank(who);
            try staking.withdraw(address(tokens[token])) {
                again = true;
            } catch {}
            _note("withdraw.again", false, again);
        }
    }

    function doResettle(uint256 id, address stranger) public {
        GPos storage p = _pos[id];
        bool ok;
        vm.prank(p.auditor);
        try staking.release(id) {
            ok = true;
        } catch {}
        _note("resettle.release", false, ok);

        ok = false;
        address challenger = stranger == p.auditor ? actor(_actorIndexOtherThan(p.auditor)) : stranger;
        tokens[p.token].mint(challenger, p.bond);
        vm.startPrank(challenger);
        tokens[p.token].approve(address(staking), p.bond);
        try staking.commitChallenge(id, keccak256("late")) {
            ok = true;
        } catch {}
        vm.stopPrank();
        _note("resettle.commitChallenge", false, ok);

        ok = false;
        vm.prank(challenger);
        try staking.revealChallenge(id, p.evidence, p.salt, "") {
            ok = true;
        } catch {}
        _note("resettle.revealChallenge", false, ok);

        ok = false;
        try staking.expireChallenge(id) {
            ok = true;
        } catch {}
        _note("resettle.expireChallenge", false, ok);

        ok = false;
        try staking.exitOracleTimeout(id) {
            ok = true;
        } catch {}
        _note("resettle.exitOracleTimeout", false, ok);

        // A verdict signed for the settled round, by seats that were good enough then.
        ok = false;
        (address[] memory signers, uint256[] memory agentIds) = panelOf(p.cfg);
        ISecurityStaking.VerdictSignature[] memory sigs =
            _signatures(p.cfg, _honestMask(id, p.cfg), _verdictDigest(id, true), false);
        try staking.resolveDispute(id, true, signers, agentIds, sigs) {
            ok = true;
        } catch {}
        _note("resettle.resolveDispute", false, ok);
    }

    function doSetTreasury(address caller, address newTreasury) public {
        bool expected = caller == gOwner && newTreasury != address(0);
        bool ok;
        vm.prank(caller);
        try staking.setTreasury(newTreasury) {
            ok = true;
            gTreasury = newTreasury;
        } catch {}
        _note("setTreasury", expected, ok);
    }

    function doTune(address caller, uint256 minStake_, uint256 period, uint256 fee) public {
        bool expected = caller == gOwner && minStake_ >= 10e6 && minStake_ <= 1_000_000e6 && period >= 1 days
            && period <= 14 days && fee <= 1500;
        bool ok;
        vm.prank(caller);
        try staking.tuneEconomicParams(minStake_, period, fee) {
            ok = true;
            gMinStake = minStake_;
            gPeriod = period;
            gFeeBps = fee;
        } catch {}
        _note("tuneEconomicParams", expected, ok);
    }

    function doSetResolver(address caller, address target, uint256 threshold) public {
        uint256 which = target == address(resolvers[0]) ? 0 : target == address(resolvers[1]) ? 1 : 2;
        uint256 size = which == 2 ? 0 : _cfgSeats[gCfg[which]].length;
        bool expected = caller == gOwner && which != 2 && threshold <= size && threshold * 2 > size;
        bool ok;
        vm.prank(caller);
        try staking.setDisputeResolver(target, threshold) {
            ok = true;
            gResolver = uint8(which);
            gThreshold = threshold;
        } catch {}
        _note("setDisputeResolver", expected, ok);
    }

    /// @param mode 0 the 8-decimal token, 1 an already supported token, 2 a 5-decimal token,
    ///        3 a 19-decimal token, 4 the zero address.
    function doAddStablecoin(address caller, uint8 mode) public {
        address token = mode == 0
            ? address(tokens[2])
            : mode == 1
                ? address(tokens[0])
                : mode == 2 ? address(lowDecimals) : mode == 3 ? address(highDecimals) : address(0);
        bool expected = caller == gOwner && mode == 0 && !gSupported[2];
        bool ok;
        vm.prank(caller);
        try staking.addSupportedStablecoin(token) {
            ok = true;
            gSupported[2] = true;
            gStablecoins.push(token);
        } catch {}
        _note("addSupportedStablecoin", expected, ok);
    }

    function doTransferOwner(address caller, address to) public {
        bool expected = caller == gOwner;
        bool ok;
        vm.prank(caller);
        try staking.transferOwnership(to) {
            ok = true;
            gPendingOwner = to;
        } catch {}
        _note("transferOwnership", expected, ok);
    }

    function doAcceptOwner(address caller) public {
        if (caller == address(0)) caller = actor(0);
        bool expected = caller == gPendingOwner;
        bool ok;
        vm.prank(caller);
        try staking.acceptOwnership() {
            ok = true;
            gOwner = caller;
            gPendingOwner = address(0);
        } catch {}
        _note("acceptOwnership", expected, ok);
    }

    function doRenounce(address caller) public {
        bool expected = caller == gOwner;
        bool ok;
        vm.prank(caller);
        try staking.renounceOwnership() {
            ok = true;
            gOwner = address(0);
            gPendingOwner = address(0);
            renounced = true;
        } catch {}
        _note("renounceOwnership", expected, ok);
    }

    // ----------------------------------------------------------------- checks

    /// @notice Per token: the contract holds exactly what it accounts plus what was donated to it;
    ///         what it accounts is everything that came in minus everything that went out; and
    ///         that sum is exactly the open credits, the live stakes, the live bonds and the
    ///         bounty that has not been paid out. Nothing is created, lost or counted twice.
    function checkSolvency() external view {
        for (uint256 t = 0; t < TOKENS; ++t) {
            address token = address(tokens[t]);
            uint256 accounted = staking.totalAccounted(token);
            assertEq(tokens[t].balanceOf(address(staking)), accounted + gDonated[t], "balance = accounted + donations");
            assertEq(accounted, gIn[t] - gOut[t], "accounted = in - out");
            uint256 credits;
            uint256 ghostCredits;
            for (uint256 i = 0; i < accounts.length; ++i) {
                uint256 onChain = staking.claimable(accounts[i], token);
                assertEq(onChain, _claim[accounts[i]][t], "credit equals the ghost ledger");
                credits += onChain;
                ghostCredits += _claim[accounts[i]][t];
            }
            assertEq(
                accounted,
                credits + gLiveStake[t] + gLiveBond[t] + (gBountyFunded[t] - gBountyPaid[t]),
                "accounted = credits + live stake + live bonds + unpaid bounty"
            );
            assertEq(gCredited[t], ghostCredits + gOut[t], "every credit is withdrawn at most once");
            assertEq(gSlashPaid[t], gSlashedStake[t], "slashed stake is allocated exactly, dust included");
        }
    }

    /// @notice Every position equals its ghost: the terms and the panel it snapshotted never
    ///         change, its state is the one the ghost's transitions produced, and it reached a
    ///         terminal state at most once.
    function checkPositions() external view {
        assertEq(staking.positionCount(), posCount, "positionCount");
        for (uint256 id = 1; id <= posCount; ++id) {
            ISecurityStaking.Position memory p = staking.getPosition(id);
            GPos storage x = _pos[id];
            _checkTerms(p, x);
            assertEq(uint8(p.state), x.state, "state");
            assertEq(p.challengeDeadline, x.deadline, "challengeDeadline");
            assertEq(p.challengeRound, x.round, "challengeRound");
            assertEq(x.terminalCount, x.state >= RELEASED ? 1 : 0, "settled exactly once");
            _checkChallenge(id, x);
            if (x.state >= RELEASED) assertEq(staking.pendingBounty(id), 0, "a settled position accrues nothing");
        }
    }

    function _checkTerms(ISecurityStaking.Position memory p, GPos storage x) private view {
        assertEq(p.auditor, x.auditor, "auditor");
        assertEq(p.token, address(tokens[x.token]), "token");
        assertEq(p.commitHash, x.commitHash, "commitHash");
        assertEq(p.amount, x.amount, "amount");
        assertEq(p.bond, x.bond, "bond");
        assertEq(p.openedAt, x.openedAt, "openedAt");
        assertEq(p.bountyFeeBps, x.feeBps, "snapshotted bounty fee");
        assertEq(p.threshold, x.threshold, "snapshotted threshold");
        assertEq(p.treasury, x.treasury, "snapshotted treasury");
        assertEq(p.resolver, x.resolver, "snapshotted resolver");
        assertEq(p.identityRegistry, address(identity), "snapshotted identity registry");
        assertEq(p.feeRecipient, x.feeRecipient, "snapshotted fee recipient");
        assertEq(p.panelHash, x.panelHash, "snapshotted panel");
        assertLe(p.bountyFeeBps, 1500, "fee cap");
        assertTrue(p.threshold * 2 > _cfgSeats[x.cfg].length, "threshold is a strict majority of the panel");
    }

    function _checkChallenge(uint256 id, GPos storage x) private view {
        ISecurityStaking.Challenge memory c = staking.getChallenge(id);
        // ISecurityStaking: the challenge is "zeroed when a challenge ends without a slash"; the
        // challenge that slashed a position stays readable for good.
        if (x.state == COMMITTED || x.state == DISPUTED || x.state == SLASHED) {
            assertEq(c.challenger, x.challenger, "challenger");
            assertTrue(c.challenger != x.auditor, "an auditor never challenges its own position");
            assertEq(c.commitment, x.commitment, "commitment");
            assertEq(c.committedAt, x.committedAt, "committedAt");
            assertEq(c.revealDeadline, x.revealDeadline, "revealDeadline");
            assertEq(c.oracleDeadline, x.oracleDeadline, "oracleDeadline");
            assertEq(c.evidenceHash, x.revealed ? x.evidence : bytes32(0), "evidenceHash");
        } else {
            assertEq(c.challenger, address(0), "no challenge left behind");
            assertEq(c.commitment, bytes32(0), "no commitment left behind");
            assertEq(uint256(c.committedAt) + c.revealDeadline + c.oracleDeadline, 0, "no deadline left behind");
        }
    }

    /// @notice Per bounty pool: the live stake equals the ghost's, and what the open positions can
    ///         still claim, plus what is parked, never exceeds what was funded and not yet paid.
    function checkPools() external view {
        for (uint256 i = 0; i < _pools.length; ++i) {
            GPool storage pool = _pools[i];
            address token = address(tokens[pool.token]);
            assertEq(staking.totalStaked(pool.commitHash, token), pool.live, "pool live stake");
            uint256 owed = staking.unallocatedBounty(pool.commitHash, token);
            for (uint256 id = 1; id <= posCount; ++id) {
                GPos storage x = _pos[id];
                if (x.state < RELEASED && x.token == pool.token && x.commitHash == pool.commitHash) {
                    owed += staking.pendingBounty(id);
                }
            }
            assertLe(owed, pool.funded - pool.paid, "a pool never owes more than its unpaid bounty");
        }
    }

    /// @notice The owner's reach: parameters inside their bounds and equal to the last accepted
    ///         setter call, an append-only stablecoin list, and nothing at all after renunciation.
    function checkConfig() external view {
        assertEq(staking.owner(), gOwner, "owner");
        assertEq(staking.pendingOwner(), gPendingOwner, "pendingOwner");
        if (renounced) assertEq(staking.owner(), address(0), "renunciation is final");
        assertEq(staking.treasury(), gTreasury, "treasury");
        assertTrue(staking.treasury() != address(0), "treasury is never zero");
        assertEq(staking.minStake(), gMinStake, "minStake");
        assertEq(staking.challengePeriod(), gPeriod, "challengePeriod");
        assertEq(staking.bountyFeeBps(), gFeeBps, "bountyFeeBps");
        assertGe(staking.minStake(), 10e6, "minStake floor");
        assertLe(staking.minStake(), 1_000_000e6, "minStake cap");
        assertGe(staking.challengePeriod(), 1 days, "challengePeriod floor");
        assertLe(staking.challengePeriod(), 14 days, "challengePeriod cap");
        assertLe(staking.bountyFeeBps(), 1500, "bounty fee cap");
        assertEq(staking.disputeResolver(), address(resolvers[gResolver]), "disputeResolver");
        assertEq(staking.disputeThreshold(), gThreshold, "disputeThreshold");
        assertEq(staking.modelRegistry(), address(registry), "modelRegistry is immutable");

        uint256 n = gStablecoins.length;
        assertEq(staking.supportedStablecoinCount(), n, "stablecoin count");
        for (uint256 i = 0; i < n; ++i) {
            assertEq(staking.supportedStablecoinAt(i), gStablecoins[i], "stablecoin list is append-only");
            assertTrue(staking.isSupportedStablecoin(gStablecoins[i]), "a stablecoin is never delisted");
        }
        for (uint256 t = 0; t < TOKENS; ++t) {
            assertEq(staking.isSupportedStablecoin(address(tokens[t])), gSupported[t], "support flag");
            if (gSupported[t]) {
                assertEq(staking.stablecoinDecimals(address(tokens[t])), tokens[t].decimals(), "decimals");
            }
        }
        assertFalse(staking.isSupportedStablecoin(address(lowDecimals)), "5 decimals is never supported");
        assertFalse(staking.isSupportedStablecoin(address(highDecimals)), "19 decimals is never supported");
    }

    // --------------------------------------------------------------- internal

    function _slash(GPos storage p) private {
        uint256 toWhistleblower = p.amount * 7000 / 10_000;
        uint256 toTreasury = p.amount * 2000 / 10_000;
        uint256 toDisputeFee = p.amount - toWhistleblower - toTreasury;
        // 10% plus at most two units of rounding dust: nothing is left over and nothing is minted.
        if (toDisputeFee < p.amount / 10 || toDisputeFee - p.amount * 1000 / 10_000 > 2) {
            _violate("slash: dust out of bounds");
        }
        _creditTo(p.challenger, p.token, toWhistleblower + p.bond);
        _creditTo(p.treasury, p.token, toTreasury);
        _creditTo(p.feeRecipient, p.token, toDisputeFee);
        gSlashedStake[p.token] += p.amount;
        gSlashPaid[p.token] += toWhistleblower + toTreasury + toDisputeFee;
        gLiveBond[p.token] -= p.bond;
        _terminal(p, SLASHED);
    }

    function _reject(GPos storage p) private {
        uint256 toDisputeFee = p.bond * 1000 / 10_000;
        _creditTo(p.treasury, p.token, p.bond - toDisputeFee);
        _creditTo(p.feeRecipient, p.token, toDisputeFee);
        gLiveBond[p.token] -= p.bond;
        _reopen(p);
    }

    function _reopen(GPos storage p) private {
        p.deadline += uint64(block.timestamp) - p.committedAt;
        uint64 earliest = uint64(block.timestamp + 1 days); // ModelHubSpec.MIN_REOPENED_WINDOW
        if (p.deadline < earliest) p.deadline = earliest;
        p.state = ACTIVE;
    }

    function _terminal(GPos storage p, uint8 state) private {
        p.state = state;
        ++p.terminalCount;
        gLiveStake[p.token] -= p.amount;
        _pool(p.commitHash, p.token).live -= p.amount;
    }

    function _creditTo(address who, uint8 token, uint256 amount) private {
        _claim[who][token] += amount;
        gCredited[token] += amount;
    }

    function _pool(bytes32 commitHash, uint8 token) private returns (GPool storage) {
        bytes32 key = keccak256(abi.encode(commitHash, token));
        uint256 index = _poolIndex[key];
        if (index == 0) {
            _pools.push(GPool(commitHash, token, 0, 0, 0));
            index = _pools.length;
            _poolIndex[key] = index;
        }
        return _pools[index - 1];
    }

    function _minFor(uint8 token) private view returns (uint256) {
        return gMinStake * 10 ** (tokens[token].decimals() - 6);
    }

    function _termsHash() private view returns (bytes32) {
        uint8 r = gResolver;
        bytes32 payees = keccak256(abi.encode(gTreasury, address(resolvers[r]), address(identity), gFeeRecipient[r]));
        return keccak256(abi.encode(payees, gThreshold, gFeeBps, _cfgHash[gCfg[r]], gPeriod));
    }

    /// @dev Seats of `cfg` whose signer is neither `a` nor `b`.
    function _usable(uint8 cfg, address a, address b) private view returns (uint256 usable) {
        uint8[] storage idx = _cfgSeats[cfg];
        for (uint256 i = 0; i < idx.length; ++i) {
            address signer = _seats[idx[i]].signer;
            if (signer != a && signer != b) ++usable;
        }
    }

    function _isParty(GPos storage p, address who) private view returns (bool) {
        return who == p.auditor || who == p.challenger;
    }

    /// @dev The ghost's own reading of the verdict rules: no seat of a party, no seat whose agent a
    ///      party controls, no two seats under one controller, and at least N seats.
    function _maskValid(uint256 id, uint8 cfg, uint256 mask) private view returns (bool) {
        GPos storage p = _pos[id];
        if (cfg != p.cfg) return false;
        uint8[] storage idx = _cfgSeats[cfg];
        address[] memory controllers = new address[](2 * idx.length);
        uint256 used;
        uint256 count;
        for (uint256 i = 0; i < idx.length; ++i) {
            if ((mask >> i) & 1 == 0) continue;
            Seat storage seat = _seats[idx[i]];
            if (_isParty(p, seat.signer) || _isParty(p, seat.owner) || _isParty(p, seat.wallet)) return false;
            for (uint256 j = 0; j < used; ++j) {
                if (controllers[j] == seat.owner || controllers[j] == seat.wallet) return false;
            }
            controllers[used++] = seat.owner;
            controllers[used++] = seat.wallet;
            ++count;
        }
        return count >= p.threshold;
    }

    /// @dev The first N seats that are no party's and share no controller, or fewer if there are not N.
    function _honestMask(uint256 id, uint8 cfg) private view returns (uint256 mask) {
        GPos storage p = _pos[id];
        uint8[] storage idx = _cfgSeats[cfg];
        uint256 count;
        for (uint256 i = 0; i < idx.length && count < p.threshold; ++i) {
            Seat storage seat = _seats[idx[i]];
            if (_isParty(p, seat.signer) || _isParty(p, seat.owner) || _isParty(p, seat.wallet)) continue;
            bool shared;
            for (uint256 j = 0; j < i; ++j) {
                if ((mask >> j) & 1 == 0) continue;
                Seat storage other = _seats[idx[j]];
                if (other.owner == seat.owner || other.wallet == seat.owner || other.owner == seat.wallet) {
                    shared = true;
                }
            }
            if (shared) continue;
            mask |= 1 << i;
            ++count;
        }
    }

    function _verdictDigest(uint256 id, bool upheld) private view returns (bytes32) {
        GPos storage p = _pos[id];
        bytes32 structHash = keccak256(
            abi.encode(
                VERDICT_TYPEHASH,
                id,
                p.commitHash,
                p.auditor,
                p.state == DISPUTED || p.state == SLASHED ? p.challenger : address(0),
                p.state == DISPUTED || p.state == SLASHED ? p.evidence : bytes32(0),
                p.round,
                upheld,
                p.panelHash
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator, structHash));
    }

    function _signatures(uint8 cfg, uint256 mask, bytes32 digest, bool duplicateLast)
        private
        view
        returns (ISecurityStaking.VerdictSignature[] memory sigs)
    {
        uint8[] storage idx = _cfgSeats[cfg];
        uint256 count;
        for (uint256 i = 0; i < idx.length; ++i) {
            if ((mask >> i) & 1 == 1) ++count;
        }
        sigs = new ISecurityStaking.VerdictSignature[](count + (duplicateLast && count != 0 ? 1 : 0));
        uint256 k;
        for (uint256 i = 0; i < idx.length; ++i) {
            if ((mask >> i) & 1 == 0) continue;
            sigs[k++] = ISecurityStaking.VerdictSignature(i, _sign(_seats[idx[i]].key, digest));
        }
        if (duplicateLast && count != 0) sigs[k] = sigs[k - 1];
    }

    function _pick(uint256 seed_, uint8 state) private view returns (uint256) {
        uint256 n = posCount;
        if (n == 0) return 0;
        uint256 start = _sub(seed_, 200) % n;
        for (uint256 k = 0; k < n; ++k) {
            uint256 id = (start + k) % n + 1;
            if (_pos[id].state == state) return id;
        }
        return 0;
    }

    /// @dev An ACTIVE position, preferring one whose challenge window is open (`open`) or closed.
    function _pickActive(uint256 seed_, bool open) private view returns (uint256 fallbackId) {
        uint256 n = posCount;
        if (n == 0) return 0;
        uint256 start = _sub(seed_, 201) % n;
        for (uint256 k = 0; k < n; ++k) {
            uint256 id = (start + k) % n + 1;
            GPos storage p = _pos[id];
            if (p.state != ACTIVE) continue;
            if ((block.timestamp < p.deadline) == open) return id;
            if (fallbackId == 0) fallbackId = id;
        }
    }

    function _actorIndexOtherThan(address who) private pure returns (uint256 i) {
        while (actor(i) == who) ++i;
    }
}
