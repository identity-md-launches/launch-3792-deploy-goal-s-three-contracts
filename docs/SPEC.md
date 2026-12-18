# Model Hub protocol specification

Shared specification for the three deployable contracts of the non-KYC AI model hub on
**Ethereum Sepolia only (chain id 11155111)**. It is the single source for constructor, function,
event and error ABIs, EIP-712 types and economic rules. Implementations must match it; where an
implementation and this file disagree, this file is right until it is changed.

Words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

## 1. Files

| Path | What it is |
|---|---|
| `src/interfaces/IModelRegistry.sol` | ABI of `ModelRegistry` (section 3) |
| `src/interfaces/ISecurityStaking.sol` | ABI of `SecurityStaking` (section 4) |
| `src/interfaces/IAgentReputationAdapter.sol` | ABI of `AgentReputationAdapter` (section 5) |
| `src/interfaces/IDisputeResolver.sol` | The external dispute oracle `SecurityStaking` reads its panel from (4.6) |
| `src/interfaces/IERC8004Identity.sol`, `IERC8004Reputation.sol` | ERC-8004 registries, external (section 6) |
| `src/interfaces/ModelHubSpec.sol` | Internal library: every constant, type hash and pure rule below, executable |
| `test/mocks/*.sol` | Test doubles (section 8) |
| `test/spec/Spec.t.sol` | Vectors for the library, the ABIs, the signatures and the mocks |

The deployable contracts are exactly three: `src/ModelRegistry.sol`, `src/SecurityStaking.sol`,
`src/AgentReputationAdapter.sol`. Each MUST inherit its interface, and MUST take constants, type
hashes and the pure rules (slug validity, commit hash, slash split, normalization, panel validity)
from `ModelHubSpec` instead of restating them. `ModelHubSpec` has only internal functions, so it is
inlined and is not a fourth deployment.

Toolchain: Solidity `^0.8.24`, Foundry, the vendored OpenZeppelin Contracts v5.7.0 and forge-std,
`evm_version = cancun`, `via_ir = false`. Because the legacy code generator is used, functions with
many reference-type arguments are tight on stack; the ABIs below were shaped for that (for instance
`submitBenchmark` takes one struct).

## 2. Common conventions

- Time is `block.timestamp`, stored as `uint64`.
- Basis points: `BPS = 10_000`.
- EIP-712 domain of each signing contract: `EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)`
  through OpenZeppelin `EIP712`, with `version = "1"`. Both contracts expose `DOMAIN_SEPARATOR()`.
- Signatures are checked with OpenZeppelin `SignatureChecker.isValidSignatureNow(signer, digest, signature)`:
  ECDSA when `signer` has no code, ERC-1271 `isValidSignature` when it has. Nothing in the protocol
  assumes a 65-byte signature, so a smart wallet may verify with any scheme, including a
  post-quantum one.
- Where a function lists several checks, they are applied in the order listed and the first
  failing check decides the error.
- Nothing in any of the three contracts is upgradeable, pausable or self-destructible.

## 3. ModelRegistry

`constructor()` takes no arguments. EIP-712 name `"ModelRegistry"`. There is no global owner,
admin, pauser, moderator, allow-list, deny-list, fee or delete; no function exists that removes or
rewrites a repository or a commit. The only privileged accounts are the per-repository owner and
maintainer, and their power is limited to their own repository.

### 3.1 Slugs and repository ids

- `repoId = keccak256(bytes(slug))`.
- A slug is valid when it is 3 to 96 bytes long, every byte is one of `a-z`, `0-9`, `-`, `_`, `.`,
  `/`, and its first and last bytes are `a-z` or `0-9` (`ModelHubSpec.isValidSlug`). Upper case,
  spaces and non-ASCII bytes are invalid, so a slug has one spelling.
- Slugs are permissionless and first come, first served. The registry does not interpret `/`.

### 3.2 Lineage (Model Tree)

`ModelRelation` is `BASE=0, FINETUNE=1, QUANTIZED=2, ADAPTER=3, MERGE=4`.

- `BASE` MUST be created with `baseRepoId == 0`.
- Every other relation MUST name a `baseRepoId` that already exists. A repository cannot be its own
  base because it does not exist while it is being created, so the lineage graph is a forest.
- A `MERGE` names one on-chain base; its other parents go in the manifest (`mergeParents`).
- Relation and base are fixed at creation. `derivativeCount` / `derivativeAt` enumerate the
  children of a repository in creation order; `repoCount` / `repoIdAt` enumerate all repositories.
- Bounded page views (part of `IModelRegistry`): `repoIdsPage(offset, limit)`,
  `derivativesPage(repoId, offset, limit)` and `commitHashesPage(repoId, offset, limit)` return up
  to `min(limit, 100)` ids from `offset` in creation order, and an empty array when `offset` is at
  or past the end. The cap is the contract constant `MAX_PAGE_SIZE = 100`; it is a read-side bound
  only and no state-changing rule depends on it.

### 3.3 `createRepo(slug, baseRepoId, relation) → repoId`

Checks: `InvalidSlug`; `RepoAlreadyExists(repoId)`; for `BASE` with a non-zero base
`BaseRepoNotAllowed`; for another relation with a zero base `BaseRepoRequired`;
`BaseRepoNotFound(baseRepoId)`. A `relation` above 4 is rejected by the ABI decoder.

Effects: stores the slug; `owner = msg.sender`, `pendingOwner = 0`, `maintainer = 0`,
`roleEpoch = 1`, `createdAt = now`, no commits; appends to the base's derivative list.
Emits `RepoCreated(repoId, owner, baseRepoId, relation, slug)`.

### 3.4 Roles

- **REPO_OWNER** (cold): may push, set the maintainer and start an ownership transfer.
- **REPO_MAINTAINER** (hot, optional): may push. Nothing else.
- `isRepoWriter(repoId, a)` is true when `a` is non-zero and is the owner or the maintainer.

`transferRepoOwnership(repoId, newOwner)`: `RepoNotFound`, `NotRepoOwner(repoId, msg.sender)`.
Sets `pendingOwner = newOwner` (zero cancels). Emits `RepoOwnershipTransferStarted`. Roles do not
change, so the epoch does not.

`acceptRepoOwnership(repoId)`: `RepoNotFound`, `NotPendingRepoOwner(repoId, msg.sender)`.
The caller becomes owner, `pendingOwner` is cleared, **the maintainer is cleared** (a new cold owner
does not inherit a hot key), the epoch is bumped. Emits `RepoOwnershipTransferred`,
`RepoMaintainerSet(repoId, old, 0)` when there was a maintainer, and `RoleEpochBumped`.

`setMaintainer(repoId, maintainer)`: `RepoNotFound`, `NotRepoOwner`. Sets or clears the maintainer
and **always** bumps the epoch, also when the value does not change: that is how an owner revokes
every outstanding signed push. Emits `RepoMaintainerSet` and `RoleEpochBumped`.

`roleEpoch` starts at 1 and only grows. There is no way to give up ownership.

### 3.5 Commits

History is linear and append-only per repository. A commit is

| Field | Meaning |
|---|---|
| `commitHash` | derived on-chain, see below |
| `parentHash` | the previous head, zero for the first commit |
| `repoId`, `index` | the repository and the position in its history, from 0 |
| `timestamp` | `block.timestamp` of the push |
| `author` | the owner or maintainer that authorised it (`msg.sender`, or `signer` for a signed push) |
| `manifestCID` | 1..128 bytes, content address of the manifest (3.7) |
| `changelogURI` | 0..256 bytes |

```
commitHash = keccak256(abi.encode(
    MODEL_COMMIT_TYPEHASH, block.chainid, address(registry), repoId, parentHash, index,
    keccak256(bytes(manifestCID)), keccak256(bytes(changelogURI))))
MODEL_COMMIT_TYPEHASH = keccak256("ModelCommit(uint256 chainId,address registry,bytes32 repoId,bytes32 parentHash,uint64 index,string manifestCID,string changelogURI)")
```

Because it covers the repository and the parent, a commit hash is unique across the whole registry
and cannot be claimed first by another repository; that is what lets `SecurityStaking` key
positions by `commitHash` alone. `computeCommitHash` returns it in advance.

`pushCommit(repoId, parentHash, manifestCID, changelogURI) → commitHash`. Checks: `RepoNotFound`;
`NotRepoWriter(repoId, msg.sender)`; `InvalidManifestCID`; `InvalidChangelogURI`;
`ParentMismatch(repoId, head, parentHash)` unless `parentHash` equals the current head. Effects:
stores the commit, sets the head, increments the count. Emits `CommitPushed`.

### 3.6 Signed pushes

`pushCommitBySig(repoId, parentHash, manifestCID, changelogURI, signer, deadline, signature)` may be
relayed by anyone. The signer signs

```
PushCommit(bytes32 repoId,bytes32 parentHash,string manifestCID,string changelogURI,address signer,uint256 nonce,uint256 deadline,uint64 roleEpoch)
```

with `nonce = nonces(repoId, signer)` and `roleEpoch = roleEpoch(repoId)` as they are when the push
executes (strings are hashed with `keccak256` as EIP-712 prescribes). `hashPushCommit` returns the
digest for the current nonce and epoch.

Checks: `RepoNotFound`; `SignatureExpired(deadline)` when `block.timestamp > deadline`;
`NotRepoWriter(repoId, signer)`; `InvalidManifestCID`; `InvalidChangelogURI`; `ParentMismatch`;
`InvalidSignature` when `SignatureChecker` rejects. Effects: `nonces(repoId, signer)` increases by
one, then as `pushCommit` with `author = signer`.

What the signature is bound to, and why a replay fails: the repository and content (struct), the
parent (history is linear), the signer's per-repository nonce, the deadline, the role epoch (any
role change voids it), and the chain and contract (domain).

`invalidateNonce(repoId) → newNonce` (audit REG-01): `RepoNotFound`; otherwise
`nonces(repoId, msg.sender)` increases by one and `NonceInvalidated(repoId, signer, newNonce)` is
emitted. Every `PushCommit` signature the caller has outstanding for that repository is void. A
caller moves its own nonce and nobody else's; the call needs and grants no role and writes nothing
else, so a hot maintainer key can withdraw a signed push without appending a commit and without
the cold owner.

### 3.7 Manifest

`manifestCID` is the text form of an IPFS CID (v0 or v1) or an Arweave transaction id, optionally
with an `ipfs://` or `ar://` prefix. The registry checks only the length bounds; it cannot and does
not verify that the document exists or is well formed. The document is UTF-8 JSON:

```json
{
  "schema": "modelhub.manifest/1",
  "name": "org/model-7b",
  "license": "apache-2.0",
  "readme": { "uri": "ipfs://…", "sha256": "<64 hex>" },
  "links": [ { "rel": "paper|source|homepage|dataset|other", "href": "https://…" } ],
  "hardware": { "minRamGb": 16, "minVramGb": 8, "accelerators": ["cuda", "metal", "cpu"], "notes": "…" },
  "mergeParents": ["0x<repoId>", "…"],
  "builds": [
    {
      "id": "q4_k_m",
      "format": "gguf|safetensors|onnx|other",
      "quantization": "Q4_K_M",
      "sizeBytes": 4368438272,
      "sha256": "<64 hex, of the reassembled build>",
      "bittorrent": { "infoHash": "<40 hex, BitTorrent v1>", "infoHashV2": "<64 hex, optional>" },
      "shards": [ { "index": 0, "uri": "ipfs://…", "sizeBytes": 2147483648, "sha256": "<64 hex>" } ]
    }
  ]
}
```

Required: `schema`, `name`, `readme`, `builds` with at least one build, and for every build `id`,
`format`, `sizeBytes`, `sha256` and at least one shard with `index`, `uri`, `sizeBytes`, `sha256`.
`links`, `hardware`, `bittorrent`, `license` and `mergeParents` are optional. `changelogURI` is any
URI (`ipfs://`, `ar://`, `https://`) of at most 256 bytes and may be empty.

### 3.8 What the other contracts may call

`SecurityStaking` and `AgentReputationAdapter` call only `commitExists(bytes32)` (and MAY call
`repoOfCommit(bytes32)`). `MockModelRegistry` implements exactly these two.

## 4. SecurityStaking

`constructor(address initialOwner, address initialTreasury, address modelRegistry_)`.
`initialOwner` and `initialTreasury` are **launch-supplied inputs**: this specification names no
address for them, and a zero value reverts (`OwnableInvalidOwner` from OpenZeppelin for the owner,
`ZeroAddress` for the treasury), and so does the contract's own address as treasury
(`PayeeIsThisContract`). `modelRegistry_` is the deployed `ModelRegistry`, immutable,
not checked by the constructor, which the launch
runs before the registry exists; `stake`, `stakeWithTerms` and `fundBounty` call it before any token
moves and revert while it has no code (`ModelRegistryInvalid` stays in the ABI and is not raised).
Base contracts: `Ownable2Step` (with the standard
`renounceOwnership`), `ReentrancyGuard`, `EIP712("SecurityStaking", "1")`; token movements use
`SafeERC20`. Every state-changing function that moves tokens is `nonReentrant`.

### 4.1 Initial state and economics

| Item | Initial value | Bounds, changed by |
|---|---|---|
| `minStake` | `100e6` (100 whole coins, six-decimal units) | `10e6 ..= 1_000_000e6`, `tuneEconomicParams` |
| `challengePeriod` | `7 days` | `1 days ..= 14 days`, `tuneEconomicParams` |
| `bountyFeeBps` | `500` (5%) | `0 ..= 1500`, `tuneEconomicParams` |
| treasury | `initialTreasury` | non-zero and not the staking contract, `setTreasury` |
| dispute resolver, threshold | unset, 0 | `setDisputeResolver` |
| supported stablecoins | none | append-only, at most 32, `addSupportedStablecoin` |

Fixed constants: slash split 7000 / 2000 / 1000 bps; challenge bond 1000 bps of the challenged
stake; rejected bond 1000 bps to the dispute fee, rest to the treasury; `REVEAL_WINDOW = 1 days`;
`MIN_REOPENED_WINDOW = 1 days` (4.5);
`ORACLE_TIMEOUT = 14 days`; `MAX_PANEL_SIZE = 16`; evidence URI at most 256 bytes.

No stablecoin or resolver address is part of this specification: the owner supplies them after
deployment through the setters. Until both exist, `stake` and `fundBounty` revert, nothing else is
reachable and no token can enter the contract.

### 4.2 Owner operations

The owner can do these four things and nothing else. None of them touches an existing position,
because every position snapshots its terms (4.4).

- `setTreasury(newTreasury)`: `ZeroAddress`; `PayeeIsThisContract` for the staking contract's own
  address (a credit to it could only be paid to itself, which would leave the tokens in the contract
  with no owner). Emits `TreasurySet`.
- `addSupportedStablecoin(token)`: `ZeroAddress`; `TokenAlreadySupported`; `TooManyStablecoins` at
  32; reads `IERC20Metadata(token).decimals()` once and stores it, `TokenDecimalsOutOfRange` unless
  it is 6..18. Emits `StablecoinAdded`. A token is never removed.
- `setDisputeResolver(resolver, threshold)`: `ResolverInvalid` when `resolver` has no code, or its
  `identityRegistry()` has no code, or its `feeRecipient()` is zero or the staking contract itself;
  `PanelSizeOutOfRange(M)` unless
  `1 <= M <= 16`; `PanelInvalid` unless `ModelHubSpec.isValidPanel`; `ThresholdOutOfRange(N, M)`
  unless `N <= M` and `2N > M`. Emits `DisputeResolverSet`.
- `tuneEconomicParams(minStake, challengePeriod, bountyFeeBps)`: `MinStakeOutOfRange`,
  `ChallengePeriodOutOfRange`, `FeeTooHigh`. Emits `EconomicParamsTuned`.

There is no freeze, delist, ban, pause, sweep or rescue. After `renounceOwnership` the
configuration is final and every user flow keeps working.

One power comes with the **treasury address**, not with the owner role: the treasury a position
snapshotted can delay that position's release indefinitely, because the bonds it forfeits are paid
to itself (section 9). Whoever chooses the treasury grants that power for every position opened
while it is set, and neither `setTreasury` nor `renounceOwnership` takes it back for those.

### 4.3 Tokens, normalization and accounting

- `minStake` is expressed with six decimals. For a token with `d` decimals the minimum is
  `minStake * 10**(d - 6)` (`minStakeFor(token)`, `ModelHubSpec.toTokenUnits`). All other amounts
  are in the token's own units; a position has one token and nothing is converted between tokens.
- Every inbound transfer (`stake`, `fundBounty`, the challenge bond) uses `safeTransferFrom` and
  MUST verify by balance difference that exactly `amount` arrived, else
  `TransferAmountMismatch(expected, received)`. Fee-on-transfer tokens therefore cannot be used.
- Every payout is a **credit**: `claimable[account][token]` increases, and the account calls
  `withdraw(token)` (`NothingToWithdraw` when zero). No function pushes tokens to a third party, so
  a recipient that cannot receive (for instance a blocked address) blocks only its own withdrawal.
- `totalAccounted(token)` increases by every inbound amount and decreases only in `withdraw`. It
  equals live stakes + live bonds + undistributed bounties (including rounding dust) + unclaimed
  credits. Invariant: `IERC20(token).balanceOf(staking) >= totalAccounted(token)`, with equality
  when nobody sent tokens directly.

### 4.4 Positions

`stake(commitHash, token, amount) → positionId` (ids start at 1; `positionCount()` is the last id).
Checks: `UnsupportedToken`; `ResolverNotSet`; `CommitNotFound` unless
`IModelRegistry(modelRegistry).commitExists(commitHash)`; `StakeBelowMinimum(amount, minStakeFor(token))`;
the transfer check; then the resolver is read once (`getPanel()`, `identityRegistry()`,
`feeRecipient()`) and validated as in `setDisputeResolver` with the current threshold, same errors.
Then `ConflictedSigner(msg.sender)` unless the panel keeps at least N seats whose signer is not the
auditor (audit SS-02): a seat signer may stake only while the quorum stays reachable without it.

`stakeWithTerms(commitHash, token, amount, expectedTermsHash) → positionId` (audit SS-01) is
`stake` plus one check: `TermsChanged(expectedTermsHash, actualTermsHash)` unless the terms the
position snapshots hash to `expectedTermsHash`. `currentTermsHash()` returns that hash for a
position opened now and reverts like `stake` while the resolver is unset or unusable:

```
keccak256(abi.encode(
  keccak256(abi.encode(treasury, resolver, identityRegistry, feeRecipient)),
  threshold, bountyFeeBps, panelHash, challengePeriod))
```

A staker reads `currentTermsHash()`, reviews the panel behind it, and stakes with that value; a
setter or a resolver change ordered in front of the stake then reverts it instead of swapping the
panel under the staker. Front ends and integrations SHOULD use `stakeWithTerms`. Plain `stake`
snapshots whatever is live when it executes and is kept for callers that accept that.

The position snapshots, for its whole life: auditor, token, commit, amount,
`bond = amount * 1000 / 10000`, `challengeDeadline = now + challengePeriod`, `bountyFeeBps`,
treasury, resolver, identity registry, fee recipient, threshold `N`, and
`panelHash = keccak256(abi.encode(identityRegistry, signers, agentIds))`. Later owner or resolver
changes do not affect it. Emits `Staked` and `PositionTermsSnapshotted`. The panel members are
recoverable from the resolver's state at that block; callers pass them back in `resolveDispute`.

State machine (`PositionState`):

```
ACTIVE --commitChallenge--> CHALLENGE_COMMITTED --revealChallenge--> DISPUTED
  ^  |                          |                                     |  |  |
  |  +--release (after          +--expireChallenge (no reveal)--+     |  |  +--resolveDispute(upheld)--> SLASHED
  |     challengeDeadline)--> RELEASED                          |     |  +-----exitOracleTimeout-------> TIMED_OUT
  +-------------------------------------------------------------+-----+ resolveDispute(rejected)
```

`RELEASED`, `SLASHED` and `TIMED_OUT` are terminal. Every position reaches a terminal state by
calls anyone (or the auditor) can make, whatever the owner, the resolver or the oracle do; new
challenges can postpone it, each at the cost of a bond to everyone but the snapshotted treasury
(section 9).

`release(positionId)`: `PositionNotFound`; `WrongState` unless `ACTIVE`; `NotAuditor`;
`ChallengeWindowOpen(challengeDeadline)` while `now < challengeDeadline`. Credits the auditor with
the stake plus the net bounty and the snapshotted treasury with the bounty fee (4.7). Emits
`Released`.

### 4.5 Challenges: commit, reveal, expiry

`commitChallenge(positionId, commitment)`: `PositionNotFound`; `WrongState` unless `ACTIVE`;
`AuditorCannotChallenge` when `msg.sender` is the auditor; `ChallengeWindowClosed` when
`now >= challengeDeadline`; `EmptyCommitment` for zero; `ConflictedSigner(msg.sender)` unless the
position's snapshotted panel keeps at least N seats signed by neither the auditor nor the
challenger (audit SS-02); pulls the bond in the position's token.
Increments `challengeRound`, stores the challenger, the commitment, `committedAt = now`,
`revealDeadline = now + 1 days`. One challenge is live per position at a time. Emits
`ChallengeCommitted`.

```
commitment = keccak256(abi.encode(
    CHALLENGE_COMMITMENT_TYPEHASH, block.chainid, address(staking), positionId,
    challengeRound, challenger, evidenceHash, salt))
```

where `challengeRound` is the round the commitment opens (the value after the increment).
`computeCommitment` returns it for the next round. Binding the challenger, the position and the
round means a commitment copied from the mempool is worthless to the copier, and the evidence stays
hidden until the bond is locked.

`commitChallengeInRound(positionId, commitment, round)` is `commitChallenge` plus one check:
`ChallengeRoundChanged(round, actualRound)` unless the challenge opens round `round`, before the
bond is pulled. The value to pass is `getPosition(positionId).challengeRound + 1`, read together with
`computeCommitment`. A commitment computed before another challenge came and went belongs to a round
that is over: plain `commitChallenge` cannot know that, accepts it, and the bond is then lost because
nothing can be revealed against it (section 9). Challengers SHOULD use `commitChallengeInRound`.

`revealChallenge(positionId, evidenceHash, salt, evidenceURI)`: `WrongState` unless
`CHALLENGE_COMMITTED`; `NotChallenger`; `RevealTooEarly` when `now == committedAt`;
`RevealWindowClosed` when `now > revealDeadline`; `EmptyEvidence` for a zero hash;
`InvalidEvidenceURI` above 256 bytes; `CommitmentMismatch`. Stores `evidenceHash`,
`oracleDeadline = now + 14 days`; state `DISPUTED`. Emits `ChallengeRevealed`.

`expireChallenge(positionId)`, anyone: `WrongState` unless `CHALLENGE_COMMITTED`;
`RevealWindowOpen` while `now <= revealDeadline`. The whole bond is credited to the treasury, the
challenge is cleared, the state returns to `ACTIVE` and
`challengeDeadline += now - committedAt`: the challenge window's clock is paused while a challenge
is live, so occupying the single slot costs a bond and buys no time. If that leaves less than
`MIN_REOPENED_WINDOW` (1 day, the shortest challenge period the owner can set),
`challengeDeadline = now + MIN_REOPENED_WINDOW` instead: a challenge committed in the last moment of
the window would otherwise hand back that moment only, and whoever it kept out of the single slot
could not challenge at all. The exception to the cost is the snapshotted treasury, which receives the
bond it forfeits (section 9). Emits `ChallengeExpired`.

### 4.6 Dispute oracle (imd.fun / ERC-8004 panel, N of M)

The resolver contract (`IDisputeResolver`) publishes M `(signer, agentId)` seats, the ERC-8004
Identity Registry the agent ids belong to, and a fee recipient. `SecurityStaking` holds the
threshold N and verifies verdicts itself. Each panel member signs

```
DisputeVerdict(uint256 positionId,bytes32 commitHash,address auditor,address challenger,bytes32 evidenceHash,uint32 challengeRound,bool upheld,bytes32 panelHash)
```

under the `SecurityStaking` domain (`hashVerdict(positionId, upheld)`).

`resolveDispute(positionId, upheld, panelSigners, panelAgentIds, signatures)`, anyone:
`WrongState` unless `DISPUTED`; `OracleDeadlinePassed` when `now > oracleDeadline`; `PanelMismatch`
unless the supplied arrays hash to the snapshotted `panelHash`; then for every entry of
`signatures`, in order:

1. `PanelIndexOutOfBounds`; `SignersNotAscending` unless `panelIndex` is strictly greater than the
   previous entry's — this is what rejects a duplicate signer;
2. `ConflictedSigner(signer)` when the seat's signer is the auditor or the challenger;
3. two real external calls on the snapshotted identity registry,
   `owner = IERC8004Identity.ownerOf(agentId)` and `wallet = IERC8004Identity.getAgentWallet(agentId)`:
   `SignerNotAgentAuthority(signer, agentId)` unless the signer is `owner` or `wallet`;
   `ConflictedSigner(signer)` when `owner` or `wallet` is the auditor or the challenger (the
   original auditor cannot judge its own commit through an agent it controls); a revert of the
   registry reverts the call; `ConflictedSigner(signer)` when `owner`, or a non-zero `wallet`,
   is also the owner or wallet of a seat counted earlier in the same call (audit SS-03);
4. `InvalidVerdictSignature(signer)` unless `SignatureChecker` accepts the signature.

Any failing entry reverts the whole call; then `ThresholdNotMet(count, N)` unless
`signatures.length >= N`. Distinct seats have distinct signers and distinct agent ids because the
snapshot was validated with `isValidPanel`; that alone does not make them different identities
(one account can own two agents, two agents can share a wallet), which is why step 3 also refuses
a counted seat that shares an ERC-8004 owner or agent wallet with an earlier one. Common control
the identity registry does not show (two keys of one person) cannot be seen on chain. Since
`2N > M`, two contradicting verdicts cannot both gather N signatures from one panel. Emits
`DisputeResolved`.

**Upheld** (state `SLASHED`), with `S` the stake and `B` the bond:

| Credit | Amount |
|---|---|
| challenger (whistleblower) | `S * 7000 / 10000`, plus the bond `B` back |
| snapshotted treasury | `S * 2000 / 10000` |
| snapshotted dispute fee recipient | `S - whistleblower - treasury` (10%, plus at most 2 units of rounding dust) |

The three stake parts always sum to exactly `S` (`ModelHubSpec.slashSplit`). The position's accrued
bounty goes back to the commit's bounty pool (4.7). Emits `Slashed`.

**Rejected**: the bond is forfeited, `B * 1000 / 10000` to the dispute fee recipient and the rest
to the treasury (`rejectedBondSplit`); none of it goes to the auditor, so an auditor cannot clear
itself for free with a friendly challenger. The challenge is cleared, the state returns to
`ACTIVE`, `challengeDeadline += now - committedAt`, raised to `now + MIN_REOPENED_WINDOW` when it
is earlier (4.5). Emits `ChallengeRejected`.

**Upheld with a named whistleblower** (audit SS-04). One challenge is live per position, so an
auditor can put a challenge of its own in front of a whistleblower's. To keep that from paying,
the panel may sign, instead of a `DisputeVerdict`,

```
DisputeAward(uint256 positionId,bytes32 commitHash,address auditor,address challenger,bytes32 evidenceHash,uint32 challengeRound,address whistleblower,bytes32 panelHash)
```

under the same domain (`hashAward(positionId, whistleblower)`).
`resolveDisputeWithAward(positionId, whistleblower, panelSigners, panelAgentIds, signatures)`,
anyone: `WrongState` unless `DISPUTED`; `OracleDeadlinePassed`; `ZeroAddress` for a zero
`whistleblower`; `PayeeIsThisContract` when it is the staking contract; `ConflictedSigner(whistleblower)` when it is the auditor or the signer of any seat
of the snapshotted panel; `PanelMismatch`; then steps 1 to 4 and the threshold exactly as
`resolveDispute`, over the award digest. The outcome is the upheld table above with one change:
the `S * 7000 / 10000` share is credited to `whistleblower` and the challenger receives its bond
`B` and nothing else. Emits `DisputeResolved(positionId, true, count)`, `Slashed`, and, when
`whistleblower` is not the challenger, `WhistleblowerAwarded(positionId, whistleblower, challenger, amount)`.
The two typed structs have different type hashes, so a verdict is never an award or the reverse,
and an award names one account. The panel already decides whether a stake is slashed; it now also
decides who found the problem, which transaction ordering cannot.

`claimPriority(positionId, commitment)`: `WrongState` unless `CHALLENGE_COMMITTED` or `DISPUTED`;
`AuditorCannotChallenge` for the auditor; `ConflictedSigner(msg.sender)` for the challenger;
`EmptyCommitment`. Emits `PriorityClaimed(positionId, challengeRound, claimant, commitment)` and
does nothing else: no storage, no funds, no effect on the live challenge. It gives a front-run
whistleblower an on-chain timestamp for a hidden evidence commitment that the panel can weigh.

`exitOracleTimeout(positionId)`, anyone: `WrongState` unless `DISPUTED`; `OracleDeadlineNotPassed`
while `now <= oracleDeadline`. State `TIMED_OUT`: the stake is credited back to the auditor, the
bond back to the challenger, the accrued bounty back to the pool; nobody is fined for an oracle
that did not answer. Emits `OracleTimedOut`.

### 4.7 Bounties

`fundBounty(commitHash, token, amount)`, anyone: `UnsupportedToken`; `ZeroAmount`;
`CommitNotFound`; while the pool's `totalStaked` is 0, `ResolverNotSet` and the resolver errors of
`stake` (4.4); the transfer check. Bounties are not refundable. Emits `BountyFunded`.

A bounty funded while nobody is staked waits in `unallocated` for the pool's next staker and has no
other way out, so it is taken only while a stake could be opened. A bounty for a pool with live
stake is owed to those positions at once and is accepted whatever became of the resolver.

There is one pool per `(commitHash, token)` with `totalStaked`, an accumulator `acc` scaled by
`1e18` and `unallocated`:

- *distribute(x)*: when `totalStaked == 0`, `unallocated += x`; otherwise
  `acc += x * 1e18 / totalStaked`.
- `fundBounty` distributes `amount`.
- `stake`: `rewardDebt = ceil(amount * acc / 1e18)` with `acc` as it was (rounded up, so positions
  together can never collect more than was funded; audit SS-08); `totalStaked += amount`; then,
  when `unallocated > 0`, it is distributed and zeroed (it can only be non-zero when nobody was
  staked, so it goes to the new position).
- `pendingBounty = amount * acc / 1e18 - rewardDebt`, floored at zero, while the position is not
  terminal.
- `release`: `gross = pendingBounty`, `fee = gross * bountyFeeBps / 10000` (snapshotted rate) to
  the snapshotted treasury, `gross - fee` to the auditor; `totalStaked -= amount`.
- slash and oracle timeout: `totalStaked -= amount` first, then the position's pending bounty is
  distributed again, to the remaining positions or to `unallocated`.

`withdraw(token)` pays everything credited to `msg.sender`; `withdrawFor(account, token)` (audit
SS-07), anyone, pays everything credited to `account` to `account` itself, so a credited contract
that cannot call `withdraw` (a treasury, a resolver's fee recipient) is still paid. Both revert
with `NothingToWithdraw` for a zero credit and emit `Withdrawn(account, token, amount)`.

### 4.8 Invariants

1. `balanceOf(staking) >= totalAccounted(token)` for every supported token.
2. A slash credits exactly `S + B` in total; a rejection exactly `B`; an expiry exactly `B`; a
   timeout exactly `S + B`; a release exactly `S + gross`.
3. A terminal position never changes again; a position's snapshot never changes.
4. `minStake`, `challengePeriod`, `bountyFeeBps` stay inside their bounds; the stablecoin list
   only grows and never exceeds 32.
5. The owner cannot change any account's `claimable`, any position, or any pool.

## 5. AgentReputationAdapter

`constructor(address modelRegistry_)`: the address is not checked, since the launch runs constructors
before the registry exists; `attest` and `submitBenchmark` call it before anything is recorded and
revert while it has no code (`ModelRegistryInvalid` stays in the ABI and is not raised). The
binding is immutable. No owner, no admin, no setter, no fee, nothing to pause; records are
append-only. State-changing functions are `nonReentrant` because they call caller-supplied
contracts.

### 5.1 Namespaces and trust

Callers pass the ERC-8004 Identity Registry and Reputation Registry addresses on every call. A
registry address is a **namespace**, nothing more: the adapter records which registry a statement
was made under and does not, and cannot, say that the registry is canonical, honest or even a real
ERC-8004 deployment. Anyone can deploy a registry that answers whatever suits them. Consumers MUST
filter records by the registries they have chosen to trust; an agent id means nothing without its
registry address.

### 5.2 Agent authority

`isAgentAuthority(identityRegistry, agentId, account)` makes real calls on the registry and is true
when `account` is non-zero and is `ownerOf(agentId)`, or `getApproved(agentId)`, or
`isApprovedForAll(owner, account)`, or `getAgentWallet(agentId)`. It reverts when the registry
does (for instance for an unknown agent).

### 5.3 `attest(identityRegistry, agentId, commitHash, schema, claimHash, claimURI) → attestationId`

Checks: `RegistryNotContract(identityRegistry)`; `CommitNotFound` unless the bound registry's
`commitExists(commitHash)`; `InvalidURI` when `claimURI` exceeds 256 bytes;
`NotAgentAuthority(identityRegistry, agentId, msg.sender)`. Stores the `Attestation` (ids from 0)
and indexes it by commit. Emits `AttestationRecorded`. `schema` is a caller-defined identifier of
what is claimed (for example `keccak256("modelhub.audit.safe/1")`).

### 5.4 `submitBenchmark(BenchmarkInput) → (benchmarkId, feedbackIndex)`

Checks: `RegistryNotContract` for each registry; `CommitNotFound`; `InvalidTag` unless
`benchmarkTag` is 1..64 bytes; `InvalidURI` above 256 bytes; `InvalidValueDecimals` above 18;
`NamespaceMismatch` unless `IERC8004Reputation(reputationRegistry).getIdentityRegistry()` equals
`identityRegistry`; `NotAgentAuthority` for `agentId`; `SelfBenchmark(agentId, subjectAgentId)`
when the two ids are equal, `msg.sender` is also an authority of `subjectAgentId`, or both agents
have the same `ownerOf` (an operator approved on one agent is no authority of its owner's other
agents, so the caller's authority alone would let an owner rate its own agent through it).

Then the adapter performs the feedback as a genuine external call, not a local event:

```
before = reputation.getLastIndex(subjectAgentId, address(this))
reputation.giveFeedback(subjectAgentId, value, valueDecimals,
    "model-benchmark",              // tag1
    benchmarkTag,                   // tag2
    <commitHash as 0x-prefixed lower-case hex, 66 bytes>,   // endpoint
    resultURI, resultHash)
feedbackIndex = reputation.getLastIndex(subjectAgentId, address(this))
```

and reverts with `FeedbackNotRecorded` unless `feedbackIndex == before + 1`. It stores the
`Benchmark` (ids from 0), indexes it by commit and emits `BenchmarkRecorded`.

In the registry the feedback's `clientAddress` is the adapter, so the registry's own rule against
self-feedback sees the adapter and not the caller; the `SelfBenchmark` check is what keeps an
agent's controller from rating its own agent through the adapter. Both rules count ERC-721 approvals,
which only the subject's owner grants, so that owner can refuse benchmarks (section 9). The adapter never calls
`revokeFeedback`, so feedback given through it stays. That `subjectAgentId` is the agent that
serves or represents `commitHash` is the attester's claim; the adapter does not verify it.

## 6. ERC-8004

Standard: ERC-8004 "Trustless Agents", status Draft, <https://eips.ethereum.org/EIPS/eip-8004>,
file `ERCS/erc-8004.md` of <https://github.com/ethereum/ERCs> at commit
`503591a6e80e6e1affdd6403341e25269141f046` (2026-01-25), read on 2026-12-18. The two interfaces
copy the signatures of its "Identity Registry" and "Reputation Registry" sections; only data
locations were added where the text leaves them out, which does not change selectors.

Facts of the standard this protocol relies on:

- The Identity Registry is an ERC-721 (URIStorage); `agentId` is the token id, the agent owner is
  `ownerOf(agentId)`, operators are ERC-721 approvals.
- `getAgentWallet(agentId)` starts as the owner, changes only with the new wallet's signature
  (EIP-712 or ERC-1271) and is cleared when the agent is transferred.
- `giveFeedback`: the agent must be registered, `valueDecimals` is 0..18, the submitter must not be
  the agent's owner or approved operator; the feedback's client is `msg.sender`.
- `getLastIndex(agentId, client)` is the client's latest 1-based feedback index, 0 when none.

The Validation Registry of the standard is not used. The standard is a draft: if a deployed
registry differs from this revision, the two interface files are the place to change.

## 7. Deployment (Sepolia, chain id 11155111)

Order and inputs. No address is fixed by this specification and none is invented:

1. `ModelRegistry()`.
2. `SecurityStaking(initialOwner, initialTreasury, modelRegistry)` — owner and treasury supplied
   at launch by the requester: both are `$owner`, who moves the treasury later with `setTreasury`.
3. `AgentReputationAdapter(modelRegistry)`.

Afterwards the owner calls `addSupportedStablecoin` and `setDisputeResolver` with addresses the
requester supplies. `foundry.toml` already sets `bytecode_hash = "none"` for the launcher.

## 8. Test doubles

| Mock | Use |
|---|---|
| `MockERC20(name, symbol, decimals)` | mintable stablecoin with 6..18 (or out-of-range) decimals |
| `MockFeeOnTransferERC20(decimals, feeBps)` | must be refused with `TransferAmountMismatch` |
| `MockERC1271Wallet(signer)` | ERC-1271 wallet with a rotatable signer and `execute` |
| `MockModelRegistry` | `commitExists` / `repoOfCommit` with `setCommit` |
| `MockDisputeResolver(identityRegistry, feeRecipient)` | settable panel; validates nothing on purpose |
| `MockERC8004Identity` | ERC-721 agents from id 1, agent wallet rules, reserved `agentWallet` key |
| `MockERC8004Reputation(identityRegistry)` | feedback with the standard's caller-visible rules |

`MockERC8004Identity.setAgentWallet` checks a mock digest (`walletProofDigest`), not the reference
registry's EIP-712 type; the protocol never calls `setAgentWallet`, only `getAgentWallet`.

## 9. Known limits

- **Oracle incentive.** The dispute fee is 10% of the stake when a challenge is upheld and 10% of
  the bond (1% of the stake) when it is rejected, so the fee recipient earns more from upholding.
  The split is fixed by the goal; panel integrity rests on the resolver, not on this fee.
- **Snapshotted panel.** A position keeps the panel of the block it was opened in. If that panel
  later loses its keys, disputes of old positions end by oracle timeout with full refunds.
- **Repeated challenges.** Each failed challenge costs the challenger a bond and delays the
  auditor's release by its duration; the number of rounds is not capped, since a cap would let a
  colluding challenger exhaust it.
- **The treasury as challenger.** A forfeited bond goes whole to the treasury the position
  snapshotted. That account, or an address it funds, can commit, let the reveal window pass, expire
  and withdraw its own bond again without end: the position stays open, stake and accrued bounty stay
  locked, and the only cost is gas. Repeating rejected challenges costs it 1% of the stake per round.
  It can take nothing this way. Every position trusts its treasury for this; an auditor sees the
  address in `treasury()` and pins it with `stakeWithTerms`. Choose a treasury that has no interest in
  blocking auditors, such as a splitter or a multisig
  (`test_Residual_SnapshottedTreasuryCanHoldAPositionOpenForGasOnly`).
- **The rated agent's owner can refuse benchmarks.** The owner of `subjectAgentId` can approve the
  adapter (`approve` or `setApprovalForAll`): an ERC-8004 reputation registry then refuses the
  adapter's feedback as self-feedback and every `submitBenchmark` about that agent reverts. It can
  instead approve one attester, whose benchmarks then revert with `SelfBenchmark`. It can lift the
  approval for a submission it likes. So the benchmarks of an agent are a set its owner may have
  curated: consumers MUST NOT read the absence of a low score as evidence, and should look at the
  subject's approvals. `attest` is not affected
  (`test_Residual_SubjectOwnerApprovingTheAdapterBlocksBenchmarks`,
  `test_Residual_SubjectOwnerApprovingAnAttesterBlocksThatAttesterOnly`).
- **Self-rating by one person with two owner addresses.** `SelfBenchmark` compares the caller's
  authority and the two `ownerOf` values. Agents registered from two addresses of one person pass
  it; nothing on-chain can tell them apart.
- **Parked bounty.** `fundBounty` takes a bounty for a pool with no live stake only while a stake
  can be opened. It cannot know the future: if every staker of the pool later leaves, or the resolver
  becomes unusable after the funding, and no stake is ever opened on that commit and token again,
  the parked amount stays in the contract. There is no refund and no sweep, as specified.
- **Stale commitment through `commitChallenge`.** The unpinned call accepts a commitment computed
  for a round that is over; it can never be revealed and its bond is forfeited
  (`test_Residual_UnpinnedCommitChallengeAcceptsAStaleCommitment`). Use `commitChallengeInRound`.
- **Last-moment challenges.** After a challenge that ended without a slash the window is open for at
  least a day. Whoever wants to keep others out of the single slot has to commit again, and pays a
  bond for each round; a whistleblower has a day, each time, to get its own commitment in first.
- **Bounty timing.** A bounty is shared by the stake present when it is funded; a late staker does
  not share earlier funding, and a staker present at funding still serves the full challenge period.
- **Content.** Slugs can be squatted; manifests and evidence are off-chain and unverified; the
  registry records who said what and when, not whether it is true.
- **Registries.** ERC-8004 registries are caller-supplied in the adapter and resolver-supplied in
  staking; neither is vouched for by these contracts (5.1).
