// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {MockDisputeResolver} from "../mocks/MockDisputeResolver.sol";
import {LaunchBase} from "../launch/LaunchBase.sol";

/// @notice Drives the staking contract of the launch through every state with well-formed and
///         hostile calls. It differs from the other two handlers in what it watches:
///         - the panel's award path, `claimPriority` and `withdrawFor` are part of the mix;
///         - a well-formed call that reverts is a violation, so the invariants also cover liveness;
///         - what each call credits to each account is measured, not only the totals.
///         It never reverts on a violation (that would be dropped); it records it for the invariants.
contract AwardHandler is Test {
    struct Money {
        address who;
        uint256 expected;
    }

    bytes32 internal constant EVIDENCE = keccak256("evidence");
    uint256 public constant SEATS = 5;

    SecurityStaking public immutable staking;
    bytes32[2] public commits;
    MockERC20[2] public tokens;
    address public immutable owner;
    MockDisputeResolver[2] public resolvers; // 5 seats with 3 votes, and 3 seats with 2 votes

    address[6] public actors; // the first two sit on both panels
    address[3] public treasuries;
    address[2] public feeRecipients;
    uint256[] internal _keys;
    address[] internal _signers;
    uint256[] internal _agents;

    uint256[2] public paidIn;
    uint256[2] public paidOut;
    uint256[2] public bountyIn;
    uint256[2] public bountyOut;
    uint256[2] public dustBound;
    mapping(uint256 id => bytes32) public terminal;
    mapping(uint256 id => uint256) public panelOf;
    mapping(bytes32 op => uint256) public done;

    uint256 public violations;
    string public lastViolation;

    constructor(SecurityStaking staking_, bytes32[2] memory commits_, address owner_) {
        staking = staking_;
        commits = commits_;
        owner = owner_;
        tokens[0] = new MockERC20("USD Coin", "USDC", 6);
        tokens[1] = new MockERC20("Dai", "DAI", 18);
        treasuries = [owner_, makeAddr("treasury1"), makeAddr("treasury2")];
        feeRecipients = [makeAddr("fee0"), makeAddr("fee1")];

        MockERC8004Identity identity = new MockERC8004Identity();
        for (uint256 i = 0; i < SEATS; ++i) {
            (address seat, uint256 key) = makeAddrAndKey(string.concat("award-seat", vm.toString(i)));
            vm.prank(seat);
            _agents.push(identity.register());
            _keys.push(key);
            _signers.push(seat);
        }
        for (uint256 r = 0; r < 2; ++r) {
            resolvers[r] = new MockDisputeResolver(address(identity), feeRecipients[r]);
            (address[] memory signers, uint256[] memory agents) = panel(r);
            resolvers[r].setPanel(signers, agents);
        }
        actors = [_signers[0], _signers[1], makeAddr("a2"), makeAddr("a3"), makeAddr("a4"), makeAddr("a5")];
    }

    // ----------------------------------------------------------------- panels

    /// @dev Panel 0 is every seat, panel 1 is seats 0, 3 and 4.
    function panel(uint256 r) public view returns (address[] memory signers, uint256[] memory agents) {
        if (r == 0) return (_signers, _agents);
        signers = new address[](3);
        agents = new uint256[](3);
        uint8[3] memory seats = [0, 3, 4];
        for (uint256 i = 0; i < 3; ++i) {
            (signers[i], agents[i]) = (_signers[seats[i]], _agents[seats[i]]);
        }
    }

    function _keyOf(address signer) private view returns (uint256) {
        for (uint256 i = 0; i < SEATS; ++i) {
            if (_signers[i] == signer) return _keys[i];
        }
        revert("no such seat");
    }

    /// @dev The first `votes` seats that are no party to `id`.
    function _votes(uint256 id, bytes32 digest, uint256 votes)
        private
        view
        returns (ISecurityStaking.VerdictSignature[] memory sigs)
    {
        address a = staking.getPosition(id).auditor;
        address c = staking.getChallenge(id).challenger;
        (address[] memory signers,) = panel(panelOf[id]);
        sigs = new ISecurityStaking.VerdictSignature[](votes);
        uint256 n;
        for (uint256 i = 0; i < signers.length && n < votes; ++i) {
            if (signers[i] == a || signers[i] == c) continue;
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(_keyOf(signers[i]), digest);
            sigs[n++] = ISecurityStaking.VerdictSignature(i, abi.encodePacked(r, s, v));
        }
    }

    function _onPanel(uint256 id, address who) private view returns (bool) {
        (address[] memory signers,) = panel(panelOf[id]);
        for (uint256 i = 0; i < signers.length; ++i) {
            if (signers[i] == who) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------- records

    function _violation(string memory what) private {
        ++violations;
        lastViolation = what;
    }

    function _require(bool ok, string memory what) private {
        if (!ok) _violation(what);
    }

    /// @dev A well-formed call must go through.
    function _must(address from, bytes memory data, string memory op) private returns (bool ok) {
        vm.prank(from);
        (ok,) = address(staking).call(data);
        if (ok) ++done[keccak256(bytes(op))];
        else _violation(string.concat("a well-formed call reverted: ", op));
    }

    /// @dev A hostile call must not.
    function _mustNot(address from, bytes memory data, string memory op) private {
        vm.prank(from);
        (bool ok,) = address(staking).call(data);
        if (ok) _violation(string.concat("a hostile call went through: ", op));
        else ++done[keccak256(bytes(op))];
    }

    function doneOf(string calldata op) external view returns (uint256) {
        return done[keccak256(bytes(op))];
    }

    function tokenIndex(address token) public view returns (uint256) {
        return token == address(tokens[0]) ? 0 : 1;
    }

    /// @dev One bounty distribution loses less than one `acc` step over the pool, plus the two
    ///      roundings of a position.
    function _noteDust(bytes32 commitHash, uint256 t) private {
        dustBound[t] += staking.totalStaked(commitHash, address(tokens[t])) / 1e18 + 3;
    }

    function accountCount() public pure returns (uint256) {
        return 6 + 3 + 2;
    }

    function account(uint256 i) public view returns (address) {
        if (i < 6) return actors[i];
        if (i < 9) return treasuries[i - 6];
        return feeRecipients[i - 9];
    }

    function _credits(address token) private view returns (uint256[] memory c) {
        c = new uint256[](accountCount());
        for (uint256 i = 0; i < c.length; ++i) {
            c[i] = staking.claimable(account(i), token);
        }
    }

    /// @dev Every account's credit moved by exactly what `pay` says (entries of one account add up).
    function _requireCredits(address token, uint256[] memory before, Money[4] memory pay, string memory what) private {
        uint256[] memory now_ = _credits(token);
        for (uint256 i = 0; i < now_.length; ++i) {
            uint256 expected = before[i];
            for (uint256 j = 0; j < 4; ++j) {
                if (pay[j].who == account(i)) expected += pay[j].expected;
            }
            _require(now_[i] == expected, what);
        }
    }

    /// @dev The first position in `state` at or after `seed`, 0 when there is none.
    function _pick(uint256 seed, ISecurityStaking.PositionState state) private view returns (uint256) {
        uint256 n = staking.positionCount();
        for (uint256 i = 0; i < n; ++i) {
            uint256 id = 1 + (seed % n + i) % n;
            if (staking.getPosition(id).state == state) return id;
        }
        return 0;
    }

    function _pay(address who, uint256 t, uint256 amount) private {
        tokens[t].mint(who, amount);
        vm.prank(who);
        tokens[t].approve(address(staking), amount);
    }

    // --------------------------------------------------------------- deposits

    function stake(uint256 actorSeed, uint256 amount, uint256 t, uint256 commitSeed, bool pinned) external {
        t %= 2;
        address who = actors[actorSeed % 6];
        bytes32 commitHash = commits[commitSeed % 2];
        address token = address(tokens[t]);
        uint256 minimum = staking.minStakeFor(token);
        amount = bound(amount, minimum, minimum * 10);
        _pay(who, t, amount);
        bytes memory data = pinned
            ? abi.encodeCall(staking.stakeWithTerms, (commitHash, token, amount, staking.currentTermsHash()))
            : abi.encodeCall(staking.stake, (commitHash, token, amount));
        if (!_must(who, data, "stake")) return;
        panelOf[staking.positionCount()] = staking.disputeResolver() == address(resolvers[0]) ? 0 : 1;
        paidIn[t] += amount;
        _noteDust(commitHash, t);
    }

    function fundBounty(uint256 actorSeed, uint256 amount, uint256 t, uint256 commitSeed) external {
        t %= 2;
        address who = actors[actorSeed % 6];
        amount = bound(amount, 1, t == 0 ? 1e12 : 1e24);
        _pay(who, t, amount);
        bytes32 commitHash = commits[commitSeed % 2];
        if (!_must(who, abi.encodeCall(staking.fundBounty, (commitHash, address(tokens[t]), amount)), "fundBounty")) {
            return;
        }
        paidIn[t] += amount;
        bountyIn[t] += amount;
        _noteDust(commitHash, t);
    }

    // -------------------------------------------------------------- challenge

    function challenge(uint256 idSeed, uint256 actorSeed, bool reveal) external {
        uint256 id = _pick(idSeed, ISecurityStaking.PositionState.ACTIVE);
        if (id == 0) return;
        ISecurityStaking.Position memory p = staking.getPosition(id);
        address who = actors[actorSeed % 6];
        uint256 t = tokenIndex(p.token);
        _pay(who, t, p.bond);
        bytes32 salt = keccak256(abi.encode(id, p.challengeRound));
        bytes32 commitment = staking.computeCommitment(id, who, EVIDENCE, salt);
        bytes memory data = reveal
            ? abi.encodeCall(staking.commitChallengeInRound, (id, commitment, p.challengeRound + 1))
            : abi.encodeCall(staking.commitChallenge, (id, commitment));
        if (who == p.auditor) return _mustNot(who, data, "challenge by the auditor");
        if (vm.getBlockTimestamp() >= p.challengeDeadline) return _mustNot(who, data, "challenge too late");
        _mustNot(
            who, abi.encodeCall(staking.commitChallengeInRound, (id, commitment, p.challengeRound)), "a stale round"
        );
        if (!_must(who, data, "commitChallenge")) return;
        paidIn[t] += p.bond;
        if (!reveal) return;
        bytes memory open = abi.encodeCall(staking.revealChallenge, (id, EVIDENCE, salt, "ipfs://e"));
        _mustNot(who, open, "reveal in the same block");
        skip(1);
        _mustNot(p.auditor, open, "reveal by the auditor");
        _must(who, open, "revealChallenge");
    }

    function claimPriority(uint256 idSeed, uint256 actorSeed) external {
        uint256 id = _pick(idSeed, ISecurityStaking.PositionState.DISPUTED);
        if (id == 0) return;
        address who = actors[actorSeed % 6];
        bytes memory data = abi.encodeCall(staking.claimPriority, (id, keccak256("mine first")));
        bytes32 before = keccak256(abi.encode(staking.getPosition(id), staking.getChallenge(id)));
        if (who == staking.getPosition(id).auditor || who == staking.getChallenge(id).challenger) {
            _mustNot(who, data, "claimPriority by a party");
        } else {
            _must(who, data, "claimPriority");
        }
        _require(
            before == keccak256(abi.encode(staking.getPosition(id), staking.getChallenge(id))),
            "claimPriority changed the dispute"
        );
    }

    function expireChallenge(uint256 idSeed) external {
        uint256 id = _pick(idSeed, ISecurityStaking.PositionState.CHALLENGE_COMMITTED);
        if (id == 0) return;
        ISecurityStaking.Position memory p = staking.getPosition(id);
        uint256 deadline = staking.getChallenge(id).revealDeadline;
        bytes memory data = abi.encodeCall(staking.expireChallenge, (id));
        if (vm.getBlockTimestamp() <= deadline) {
            vm.warp(deadline);
            _mustNot(actors[0], data, "expire too early");
            vm.warp(deadline + 1);
        }
        uint256 live = vm.getBlockTimestamp() - staking.getChallenge(id).committedAt;
        uint256[] memory before = _credits(p.token);
        if (!_must(actors[0], data, "expireChallenge")) return;
        Money[4] memory pay;
        pay[0] = Money(p.treasury, p.bond);
        _requireCredits(p.token, before, pay, "expiry pays the bond to the treasury");
        _require(staking.getPosition(id).challengeDeadline == _reopened(p, live), "an expiry resumes the window");
    }

    // ---------------------------------------------------------------- verdicts

    /// @param kind 0 upheld, 1 rejected, 2 and 3 an award to somebody the panel names
    function decide(uint256 idSeed, uint8 kind, uint256 namedSeed) external {
        uint256 id = _pick(idSeed, ISecurityStaking.PositionState.DISPUTED);
        if (id == 0) return;
        if (vm.getBlockTimestamp() > staking.getChallenge(id).oracleDeadline) return;
        kind %= 4;
        if (kind == 1) _reject(id);
        else if (kind == 0) _slash(id, address(0));
        else _awardTo(id, actors[namedSeed % 6]);
    }

    function _awardTo(uint256 id, address named) private {
        if (named == staking.getPosition(id).auditor || _onPanel(id, named)) {
            _mustNot(actors[2], _awardCall(id, named, 0), "award to a conflicted account");
        } else {
            _slash(id, named);
        }
    }

    function _awardCall(uint256 id, address named, uint256 missing) private view returns (bytes memory) {
        (address[] memory signers, uint256[] memory agents) = panel(panelOf[id]);
        return abi.encodeCall(
            staking.resolveDisputeWithAward,
            (id, named, signers, agents, _quorum(id, staking.hashAward(id, named), missing))
        );
    }

    function _quorum(uint256 id, bytes32 digest, uint256 missing)
        private
        view
        returns (ISecurityStaking.VerdictSignature[] memory)
    {
        return _votes(id, digest, staking.getPosition(id).threshold - missing);
    }

    function _verdictCall(uint256 id, bool upheld, bool signedFor, uint256 missing)
        private
        view
        returns (bytes memory)
    {
        ISecurityStaking.VerdictSignature[] memory sigs = _quorum(id, staking.hashVerdict(id, signedFor), missing);
        (address[] memory signers, uint256[] memory agents) = panel(panelOf[id]);
        return abi.encodeCall(staking.resolveDispute, (id, upheld, signers, agents, sigs));
    }

    /// @dev `named` zero is a plain upheld verdict, which pays the challenger.
    function _slash(uint256 id, address named) private {
        ISecurityStaking.Position memory p = staking.getPosition(id);
        address challenger = staking.getChallenge(id).challenger;
        bool award = named != address(0);
        string memory op = award ? "award" : "upheld";
        _mustNot(actors[2], award ? _awardCall(id, named, 1) : _verdictCall(id, true, true, 1), "one vote short");
        _mustNot(actors[2], _verdictCall(id, true, false, 0), "a verdict signed for the other outcome");

        uint256[] memory before = _credits(p.token);
        bytes memory data = award ? _awardCall(id, named, 0) : _verdictCall(id, true, true, 0);
        if (!_must(actors[2], data, op)) return;

        uint256 seventy = p.amount * 7 / 10;
        uint256 twenty = p.amount / 5;
        Money[4] memory pay;
        pay[0] = Money(award ? named : challenger, seventy);
        pay[1] = Money(challenger, p.bond);
        pay[2] = Money(p.treasury, twenty);
        pay[3] = Money(p.feeRecipient, p.amount - seventy - twenty);
        _requireCredits(p.token, before, pay, "slash split 70/20/10 and the bond back");
        _noteDust(p.commitHash, tokenIndex(p.token));
        _freeze(id);
        _mustNot(actors[2], data, "the same verdict twice");
    }

    function _reject(uint256 id) private {
        ISecurityStaking.Position memory p = staking.getPosition(id);
        uint256 live = vm.getBlockTimestamp() - staking.getChallenge(id).committedAt;
        uint256[] memory before = _credits(p.token);
        if (!_must(actors[2], _verdictCall(id, false, false, 0), "rejected")) return;
        Money[4] memory pay;
        pay[0] = Money(p.feeRecipient, p.bond / 10);
        pay[1] = Money(p.treasury, p.bond - p.bond / 10);
        _requireCredits(p.token, before, pay, "a rejected bond is split 10/90");
        _require(staking.getPosition(id).challengeDeadline == _reopened(p, live), "the window resumes where it was");
    }

    /// @dev Where a failed challenge leaves the window: moved later by the time it was live, and
    ///      never less than a day (ModelHubSpec.MIN_REOPENED_WINDOW) from now.
    function _reopened(ISecurityStaking.Position memory p, uint256 live) private view returns (uint256 deadline) {
        deadline = p.challengeDeadline + live;
        uint256 earliest = vm.getBlockTimestamp() + 1 days;
        if (deadline < earliest) deadline = earliest;
    }

    function timeout(uint256 idSeed) external {
        uint256 id = _pick(idSeed, ISecurityStaking.PositionState.DISPUTED);
        if (id != 0) _timeout(id);
    }

    function _timeout(uint256 id) private {
        ISecurityStaking.Position memory p = staking.getPosition(id);
        ISecurityStaking.Challenge memory c = staking.getChallenge(id);
        bytes memory data = abi.encodeCall(staking.exitOracleTimeout, (id));
        if (vm.getBlockTimestamp() <= c.oracleDeadline) {
            vm.warp(c.oracleDeadline);
            _mustNot(actors[3], data, "timeout too early");
            vm.warp(uint256(c.oracleDeadline) + 1);
        }
        _mustNot(actors[3], _verdictCall(id, true, true, 0), "verdict too late");
        uint256[] memory before = _credits(p.token);
        if (!_must(actors[3], data, "timeout")) return;
        Money[4] memory pay;
        pay[0] = Money(p.auditor, p.amount);
        pay[1] = Money(c.challenger, p.bond);
        _requireCredits(p.token, before, pay, "a timeout refunds both sides");
        _noteDust(p.commitHash, tokenIndex(p.token));
        _freeze(id);
    }

    function release(uint256 idSeed) external {
        uint256 id = _pick(idSeed, ISecurityStaking.PositionState.ACTIVE);
        if (id != 0) _release(id);
    }

    function _release(uint256 id) private {
        ISecurityStaking.Position memory p = staking.getPosition(id);
        bytes memory data = abi.encodeCall(staking.release, (id));
        if (vm.getBlockTimestamp() < p.challengeDeadline) {
            vm.warp(p.challengeDeadline - 1);
            _mustNot(p.auditor, data, "release too early");
            vm.warp(p.challengeDeadline);
        }
        _mustNot(treasuries[2], data, "release by another account");
        uint256 gross = staking.pendingBounty(id);
        uint256 fee = gross * p.bountyFeeBps / 10_000;
        uint256[] memory before = _credits(p.token);
        if (!_must(p.auditor, data, "release")) return;
        Money[4] memory pay;
        pay[0] = Money(p.auditor, p.amount + gross - fee);
        pay[1] = Money(p.treasury, fee);
        _requireCredits(p.token, before, pay, "a release pays stake and net bounty");
        bountyOut[tokenIndex(p.token)] += gross;
        _freeze(id);
    }

    function _freeze(uint256 id) private {
        terminal[id] = keccak256(abi.encode(staking.getPosition(id)));
    }

    // -------------------------------------------------------------- withdrawals

    function withdraw(uint256 accountSeed, uint256 t, bool byAnother) external {
        _withdraw(account(accountSeed % accountCount()), t % 2, byAnother);
    }

    function _withdraw(address who, uint256 t, bool byAnother) private {
        address token = address(tokens[t]);
        uint256 credit = staking.claimable(who, token);
        address caller = byAnother ? address(0xCA11E4) : who;
        bytes memory data =
            byAnother ? abi.encodeCall(staking.withdrawFor, (who, token)) : abi.encodeCall(staking.withdraw, (token));
        if (credit == 0) return _mustNot(caller, data, "withdraw nothing");
        uint256 held = tokens[t].balanceOf(who);
        if (!_must(caller, data, byAnother ? "withdrawFor" : "withdraw")) return;
        paidOut[t] += credit;
        _require(tokens[t].balanceOf(who) == held + credit, "the credited account is paid");
        _require(staking.claimable(who, token) == 0, "a credit is spent once");
        _require(tokens[t].balanceOf(address(0xCA11E4)) == 0, "the caller earns nothing");
    }

    // ------------------------------------------------------------ owner and time

    function govern(uint256 seed, uint256 minStake, uint256 period, uint256 fee) external {
        uint256 what = seed % 3;
        if (what == 0) {
            minStake = bound(minStake, 10e6, 1_000e6);
            period = bound(period, 1 days, 14 days);
            fee = bound(fee, 0, 1500);
            _must(owner, abi.encodeCall(staking.tuneEconomicParams, (minStake, period, fee)), "tune");
        } else if (what == 1) {
            _mustNot(owner, abi.encodeCall(staking.setTreasury, (address(staking))), "treasury is the contract");
            _must(owner, abi.encodeCall(staking.setTreasury, (treasuries[minStake % 3])), "setTreasury");
        } else {
            uint256 r = period % 2;
            _must(
                owner, abi.encodeCall(staking.setDisputeResolver, (address(resolvers[r]), r == 0 ? 3 : 2)), "resolver"
            );
        }
    }

    function wait_(uint256 time) external {
        skip(bound(time, 1, 2 days));
    }

    // --------------------------------------------------------------- wind-down

    /// @notice Ends every position and empties every credit without one owner call.
    function windDown() external {
        uint256 n = staking.positionCount();
        for (uint256 id = 1; id <= n; ++id) {
            ISecurityStaking.PositionState state = staking.getPosition(id).state;
            if (state == ISecurityStaking.PositionState.CHALLENGE_COMMITTED) {
                uint256 deadline = staking.getChallenge(id).revealDeadline;
                if (vm.getBlockTimestamp() <= deadline) vm.warp(deadline + 1);
                _must(actors[0], abi.encodeCall(staking.expireChallenge, (id)), "expireChallenge");
                _release(id);
            } else if (state == ISecurityStaking.PositionState.DISPUTED) {
                _timeout(id);
            } else if (state == ISecurityStaking.PositionState.ACTIVE) {
                _release(id);
            }
        }
        for (uint256 i = 0; i < accountCount(); ++i) {
            for (uint256 t = 0; t < 2; ++t) {
                if (staking.claimable(account(i), address(tokens[t])) != 0) _withdraw(account(i), t, i % 2 == 0);
            }
        }
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 80
contract LaunchAwardInvariantTest is LaunchBase {
    AwardHandler internal handler;

    function setUp() public {
        _launch();
        _configure(3, 2, 0); // only for the real repository and its first commit
        vm.prank(writer);
        bytes32 second = registry.pushCommit(repoId, commitHash, "bafy-second", "");
        handler = new AwardHandler(staking, [commitHash, second], launchOwner);
        vm.startPrank(launchOwner);
        staking.addSupportedStablecoin(address(handler.tokens(0)));
        staking.addSupportedStablecoin(address(handler.tokens(1)));
        staking.setDisputeResolver(address(handler.resolvers(0)), 3);
        vm.stopPrank();

        bytes4[] memory s = new bytes4[](16);
        s[0] = s[1] = s[2] = handler.stake.selector;
        s[3] = s[4] = handler.fundBounty.selector;
        s[5] = s[6] = s[7] = handler.challenge.selector;
        s[8] = s[9] = handler.decide.selector;
        s[10] = handler.claimPriority.selector;
        s[11] = handler.expireChallenge.selector;
        s[12] = handler.timeout.selector;
        s[13] = handler.release.selector;
        s[14] = handler.withdraw.selector;
        s[15] = handler.govern.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: s}));
        targetContract(address(handler));
    }

    /// @dev What the contract holds is what it accounts for, what came in less what went out, and it
    ///      covers every stake, bond, credit, accrued and parked bounty. The excess is rounding dust:
    ///      nothing else can get stuck.
    function invariant_LaunchHoldsExactlyWhatItOwes() public view {
        _checkBooks();
    }

    /// @dev No well-formed call was refused, no hostile one accepted, and every account was credited
    ///      exactly its share by every call so far.
    function invariant_LaunchCallsDoWhatTheyPromise() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
    }

    function invariant_LaunchSettledPositionsNeverChange() public view {
        uint256 n = staking.positionCount();
        for (uint256 id = 1; id <= n; ++id) {
            ISecurityStaking.Position memory p = staking.getPosition(id);
            bool settled = uint8(p.state) >= uint8(ISecurityStaking.PositionState.RELEASED);
            assertEq(handler.terminal(id), settled ? keccak256(abi.encode(p)) : bytes32(0), "settled position");
        }
    }

    /// @dev After any sequence everybody gets out without the owner, and only dust and bounty that
    ///      no staker was there to earn stays behind.
    function afterInvariant() public {
        _windDownAndCheck();
    }

    function _windDownAndCheck() internal {
        handler.windDown();
        assertEq(handler.violations(), 0, handler.lastViolation());
        _checkBooks();
        for (uint256 t = 0; t < 2; ++t) {
            address token = address(handler.tokens(t));
            assertEq(staking.totalStaked(handler.commits(0), token), 0, "no stake left");
            assertEq(staking.totalStaked(handler.commits(1), token), 0, "no stake left");
            assertLe(handler.bountyOut(t), handler.bountyIn(t), "no more bounty paid than funded");
            uint256 parked = staking.unallocatedBounty(handler.commits(0), token)
                + staking.unallocatedBounty(handler.commits(1), token);
            uint256 left = staking.totalAccounted(token);
            assertGe(left, parked);
            assertLe(left - parked, handler.dustBound(t), "more than dust is stuck");
            assertEq(left, handler.bountyIn(t) - handler.bountyOut(t), "only bounty is left");
        }
    }

    function _checkBooks() internal view {
        for (uint256 t = 0; t < 2; ++t) {
            address token = address(handler.tokens(t));
            uint256 accounted = staking.totalAccounted(token);
            assertEq(handler.tokens(t).balanceOf(address(staking)), accounted, "balance is accounted");
            assertEq(accounted, handler.paidIn(t) - handler.paidOut(t), "in less out");
            uint256 owed = _owed(token);
            assertGe(accounted, owed, "owes more than it holds");
            assertLe(accounted - owed, handler.dustBound(t), "more than dust is unaccounted for");
        }
    }

    function _owed(address token) internal view returns (uint256 owed) {
        uint256 n = staking.positionCount();
        for (uint256 id = 1; id <= n; ++id) {
            ISecurityStaking.Position memory p = staking.getPosition(id);
            if (p.token != token || uint8(p.state) >= uint8(ISecurityStaking.PositionState.RELEASED)) continue;
            owed += p.amount + staking.pendingBounty(id);
            if (p.state != ISecurityStaking.PositionState.ACTIVE) owed += p.bond;
        }
        for (uint256 i = 0; i < handler.accountCount(); ++i) {
            owed += staking.claimable(handler.account(i), token);
        }
        owed += staking.unallocatedBounty(handler.commits(0), token);
        owed += staking.unallocatedBounty(handler.commits(1), token);
    }

    /// @dev The handler is not idle: a fixed sequence reaches every outcome, and each hostile twin
    ///      was really refused.
    function test_LaunchHandlerReachesEveryOutcome() public {
        for (uint256 i = 0; i < 6; ++i) {
            handler.stake(i, 1e9 + i, i % 2, i / 2, i % 2 == 0);
            handler.fundBounty(i, 12_345_679 + i, i % 2, i / 2);
        }
        handler.challenge(0, 0, true); // the auditor itself
        handler.challenge(0, 3, true); // position 1
        handler.claimPriority(0, 4);
        handler.claimPriority(0, 3);
        handler.decide(0, 2, 1); // a panel member may not be named
        handler.decide(0, 2, 5); // award to a third party
        handler.challenge(1, 3, true); // position 2
        handler.decide(0, 0, 0); // upheld
        handler.challenge(2, 5, true); // position 3
        handler.decide(0, 1, 0); // rejected
        handler.challenge(2, 5, false);
        handler.expireChallenge(0);
        handler.challenge(3, 5, true); // position 4
        handler.timeout(0);
        handler.release(4); // position 5
        handler.withdraw(5, 0, false);
        handler.withdraw(6, 0, true);
        handler.withdraw(6, 0, true); // nothing left
        for (uint256 i = 0; i < 3; ++i) {
            handler.govern(i, 10e6, 1 days, 1500);
        }
        string[26] memory ops = [
            "stake",
            "fundBounty",
            "commitChallenge",
            "a stale round",
            "treasury is the contract",
            "revealChallenge",
            "expireChallenge",
            "claimPriority",
            "claimPriority by a party",
            "award",
            "award to a conflicted account",
            "upheld",
            "one vote short",
            "a verdict signed for the other outcome",
            "the same verdict twice",
            "rejected",
            "timeout",
            "timeout too early",
            "verdict too late",
            "release",
            "withdraw",
            "withdrawFor",
            "withdraw nothing",
            "tune",
            "setTreasury",
            "resolver"
        ];
        for (uint256 i = 0; i < ops.length; ++i) {
            assertGt(handler.doneOf(ops[i]), 0, ops[i]);
        }
        _checkBooks();
        invariant_LaunchSettledPositionsNeverChange();
        _windDownAndCheck();
    }
}
