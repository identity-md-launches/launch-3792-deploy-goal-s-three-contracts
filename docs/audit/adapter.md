# `AgentReputationAdapter` audit

Scope: `src/AgentReputationAdapter.sol`, its interface `src/interfaces/IAgentReputationAdapter.sol`
(read-only in this review; owned by the `spec` target), and its tests under `test/adapter/**`.
Normative reference: `docs/SPEC.md` section 5 ("AgentReputationAdapter") and section 6 ("ERC-8004").

## 1. Reviewed source identifiers

| Identifier | Location |
|---|---|
| `AgentReputationAdapter` (contract) | `src/AgentReputationAdapter.sol:17` |
| `attest` | `src/AgentReputationAdapter.sol:33` |
| `submitBenchmark` | `src/AgentReputationAdapter.sol:66` |
| `_giveFeedback` (private) | `src/AgentReputationAdapter.sol:130` |
| `isAgentAuthority` | `src/AgentReputationAdapter.sol:153` |
| `IAgentReputationAdapter` (ABI, struct and error source of truth) | `src/interfaces/IAgentReputationAdapter.sol` |
| `IERC8004Identity`, `IERC8004Reputation` (external-call surfaces) | `src/interfaces/IERC8004Identity.sol`, `src/interfaces/IERC8004Reputation.sol` |
| `ModelHubSpec` (shared constants: `MAX_ADAPTER_URI_LENGTH`, `MAX_BENCHMARK_TAG_LENGTH`, `MAX_VALUE_DECIMALS`, `BENCHMARK_TAG1`) | `src/interfaces/ModelHubSpec.sol:75-81` |

## 2. Standard references

- **ERC-8004 "Trustless Agents"**, status Draft, <https://eips.ethereum.org/EIPS/eip-8004>, file
  `ERCS/erc-8004.md` of <https://github.com/ethereum/ERCs> at commit
  `503591a6e80e6e1affdd6403341e25269141f046` (2026-01-25). `src/interfaces/IERC8004Identity.sol`
  and `IERC8004Reputation.sol` copy this revision's "Identity Registry" and "Reputation Registry"
  signatures (docs/SPEC.md section 6). This review checked the adapter's calls against those two
  interface files, which are the project's fixed revision of the draft, not against any other
  draft or against a live deployment — the standard is explicitly not final, and the project's own
  rule is that the interface files, not a particular live registry, are what the adapter must match.
- **OpenZeppelin v5.7.0** `IERC721`, `ReentrancyGuard`, `Strings` (vendored, unchanged in this review).
- **EVM static-call semantics** (Yellow Paper, `STATICCALL`): a call compiled from a `view`-typed
  call site forbids every state-changing opcode in its entire call subtree, regardless of the
  callee's own declared mutability. This is relied on in finding F-4 below and is not specific to
  this contract's Solidity version.

## 3. Threat model and findings

The adapter is ownerless and immutable: there is no admin path to review, so the model is entirely
about what a caller-chosen identity registry, reputation registry, or attester can do to another
caller's records or to the adapter's own invariants. For each category in the batch brief:

### F-1 — Interface/call-behavior compatibility with ERC-8004 — **informational, no change**

`isAgentAuthority` and `_giveFeedback` call exactly the selectors of `IERC8004Identity` /
`IERC8004Reputation` as pinned in docs/SPEC.md section 6, with the same argument order and types as
the interface files (verified by reading every call site against the interface; `test/spec/Spec.t.sol`,
out of this target's scope, exercises the ABI itself). `submitBenchmark`'s feedback call matches
docs/SPEC.md 5.4 literally: `tag1 = "model-benchmark"` (`ModelHubSpec.BENCHMARK_TAG1`), `tag2 =
benchmarkTag`, `endpoint` = the commit hash as 66-byte lower-case `0x`-prefixed hex
(`Strings.toHexString(uint256(commitHash), 32)`). `test_SubmitBenchmarkHappyPathGivesFeedback`
reads the feedback back out of the reputation mock and checks `tag1`/`tag2`/`value`/`decimals`.
No change was needed. Because the standard is a Draft, a future revision that changes a selector or
argument order would require updating the two interface files (out of this target's scope) and,
if the semantics of `giveFeedback`'s self-feedback rule changed, re-checking `_giveFeedback` and the
`SelfBenchmark` guard together.

### F-2 — Namespace isolation and caller-selected trust — **informational, documented and tested**

`identityRegistry` and `reputationRegistry` are supplied by the caller on every call; the adapter
records which registry a statement was made under and makes no claim that the registry is real,
canonical or honest (docs/SPEC.md 5.1). `NamespaceMismatch` only checks that the two
caller-supplied registries agree with each other (`reputationRegistry.getIdentityRegistry() ==
identityRegistry`), not that either is a registry anyone should trust. Two attesters can use two
unrelated, mutually unaware registry pairs to make claims about the same `commitHash`, and
`attestationCountOf`/`benchmarkCountOf` aggregate across all of them — this is by design: a
consumer that wants only one namespace's claims must filter by the `identityRegistry` (and
`reputationRegistry`) field stored on each record, which the adapter always preserves.
`test_RecordsFromDifferentNamespacesAreAggregatedButDistinguishable` (new) proves the aggregate
count is 2 but the two records keep distinguishable registry fields, so a filtering consumer is not
misled into merging them. **Residual, by design: anyone can deploy and pass in a fake ERC-8004
registry; this is not fixable inside the adapter without reintroducing an allow-list, which the
goal explicitly forbids ("ownerless", "no admin"). Downstream consumers and UIs integrating this
adapter MUST treat `identityRegistry`/`reputationRegistry` as untrusted input and filter.**

### F-3 — Agent ownership / authorization, including smart-contract and rotating wallets — **informational, no change**

`isAgentAuthority` grants authority to `ownerOf`, `getApproved`, `isApprovedForAll`, or
`getAgentWallet` matching `account`, in that order, and returns `false` (not a revert) for an
account with none of those relations to an existing agent (docs/SPEC.md 5.2). This review added:
- `test_ApprovedAddressLosesAuthorityAfterTransfer`: a single-token `approve` stops granting
  authority the instant the ERC-721 transfer that clears it happens (OZ `ERC721._update` clears
  `getApproved`; the mock also clears the agent wallet). Confirms authority revocation is automatic
  and immediate, with no stale-approval window.
- `test_SubmitBenchmarkRevertsWhenCallerApprovedOnSubject`: the existing suite only covered the
  `setApprovalForAll` (operator) route into `SelfBenchmark`; this covers the single-token `approve`
  route to the *subject* agent, which `isAgentAuthority` treats identically.
- `test_SmartContractWalletOwnerHasAuthority`: an agent owned by an ERC-1271 smart wallet
  (`MockERC1271Wallet`, standing in for the goal's "future post-quantum smart wallets") attests
  successfully purely because the wallet address is `ownerOf(agentId)`; the wallet's own signer (who
  is *not* the wallet) has no direct authority. This confirms the adapter never needs to verify a
  signature itself — wallet-signature verification is the identity registry's job (for
  `setAgentWallet`) or the wallet's own `isValidSignature` (for whoever relays through it); the
  adapter only ever checks address identity, which composes correctly with any wallet scheme,
  present or future, without any adapter change. No change was needed.

### F-4 — Reentrancy and revert propagation from external calls — **informational, verified by a new, independent-mechanism test**

`attest` and `submitBenchmark` are `nonReentrant`. The pre-existing suite already proves the guard
blocks a reentrant `attest` call launched from inside `submitBenchmark`'s (state-changing)
`giveFeedback` call (`test_SubmitBenchmarkBlocksReentrancy`, `ReentrantReputation`). This review adds
`test_IsAgentAuthorityCallIsStaticAndBlocksReentrancyFromIdentityRegistry`
(`ReentrantIdentityOnOwnerOf` in `test/adapter/AdapterSecurityMocks.sol`): a malicious identity
registry whose `ownerOf` tries to reenter `attest`. Because the adapter calls `ownerOf` through
`IERC721`/`IERC8004Identity`, both declared `view`, Solidity compiles that call site to
`STATICCALL`; the EVM then forbids every state write anywhere in that call's subtree, so the inner
reentrant call to `attest` (which writes the `nonReentrant` lock) cannot succeed, independent of and
even before the `nonReentrant` modifier's own check is reached. The test asserts the honest call
still succeeds (the static restriction does not corrupt the legitimate authority check) and that
the reentrant attempt reports failure. Together, these two tests cover both of the adapter's
external-call sites (the one state-changing call in `_giveFeedback`, and the `view`-declared calls
in `isAgentAuthority`) against reentrancy by two independent mechanisms.

Revert propagation: `test_SubmitBenchmarkRevertsWhenReputationRegistryLookupReverts` (pre-existing)
covers a reputation registry whose `getIdentityRegistry()` reverts. This review adds
`test_SubmitBenchmarkPropagatesIdentityRegistryRevertOnUnknownAgent`, the identity-registry side of
the same property: `isAgentAuthority(identityRegistry, agentId, ...)` on an unregistered `agentId`
reverts (the mock's `ownerOf` reverts for an unknown token, per ERC-721), and that revert bubbles
out of `submitBenchmark` unmodified, exactly as docs/SPEC.md 5.2 specifies ("reverts when the
registry does"). No change was needed in either case; the adapter does not catch or reinterpret
registry reverts.

### F-5 — Forged benchmark evidence / provenance vs. truth — **residual, by design, documented (not a code defect)**

`submitBenchmark` authenticates two facts on-chain: *who* made the claim (an authority of
`agentId`, under the caller's own chosen registries) and *that* a claim naming an existing
`commitHash` was made, with a bounded `value`/`valueDecimals`/`benchmarkTag`/`resultURI`. It does
**not**, and architecturally cannot, verify that `resultHash`/`resultURI` correspond to a benchmark
that was actually run, or that `value` is accurate — the SPEC says this explicitly (5.4: "That
`subjectAgentId` is the agent that serves or represents `commitHash` is the attester's claim; the
adapter does not verify it"). `test_ForgedBenchmarkEvidenceIsRecordedWithoutVerification` (new)
submits an impossible score (`type(int128).max`) with a `resultHash` that matches no real document
and a non-existent `resultURI`, and shows it is accepted, stored, and forwarded to the reputation
registry exactly as given. **This is the key distinction the batch brief asks to be drawn
explicitly: authenticated provenance ("agent X, an authority of agent Y, claimed Z about commit
W, at time T, under registries R1/R2") is a different, narrower guarantee than truth of off-chain
performance ("the benchmark was actually run and produced Z"). The adapter only ever gives the
former. Nothing in this review's scope can close that gap on-chain** — doing so would require an
oracle or validation-registry integration, which docs/SPEC.md 6 explicitly excludes ("The
Validation Registry of the standard is not used") and which is out of this target's scope to add.

### F-6 — Duplicate submission — **by design, not a defect**

Both `attest` and `submitBenchmark` are append-only and allow exact duplicates
(`test_AttestRecordsAreAppendOnlyAndDuplicatesPreserved`,
`test_SubmitBenchmarkAppendOnlyMultipleBenchmarksSameCommit`, pre-existing). This matches
docs/SPEC.md: there is no de-duplication requirement, and the adapter has no admin path to add one
later. Each duplicate still costs its submitter gas and a real `giveFeedback` call for benchmarks
(so spamming is not free), and every duplicate is independently attributable to its own `attester`
and `timestamp`. No change needed.

### F-7 — Absence of global privileges — **verified, no change**

The contract has no owner, admin, pauser or setter; `modelRegistry` is `immutable`; there is no
function that deletes, edits or hides a record. `test_ConstructorStoresRegistry` and the full
absence of any privileged function in `IAgentReputationAdapter`/`AgentReputationAdapter.sol` confirm
this by inspection; the test suite contains no owner/admin-role test because there is no such role
to test.

### F-8 — Immutable commit binding — **verified, no change**

`modelRegistry` is set once in the constructor; while it has no code nothing can be recorded
(`test_RegistryWithoutCodeCanNeverRecordAnything`; until the launch adaptation the constructor
checked this itself); every `attest`/`submitBenchmark` call re-checks
`commitExists` against that one, fixed registry, so a commit that only exists in a different
`ModelRegistry` is rejected regardless of what that other registry believes
(`test_SubmitBenchmarkRevertsOnWrongCommitRegistryBinding`, pre-existing). There is no way to
re-point the binding after deployment.

### F-9 — Replay — **not applicable to this contract**

The adapter takes no signatures and has no nonce space: every call is a direct, single-use
transaction from `msg.sender`, authenticated by `isAgentAuthority` at the moment of the call, not
by a signed message that could be replayed later or on another chain. (Signed, replayable messages
are `ModelRegistry.pushCommitBySig` and `SecurityStaking`'s `DisputeVerdict`/challenge commitments,
both out of this target's scope.) No finding, no test needed beyond confirming the ABI has no
signature parameter (`src/interfaces/IAgentReputationAdapter.sol`).

## 4. Changed paths

| Path | Change |
|---|---|
| `test/adapter/AdapterSecurityMocks.sol` | New. `ReentrantIdentityOnOwnerOf`, a malicious identity registry used by F-4. |
| `test/adapter/AgentReputationAdapterSecurity.t.sol` | New. 7 regression tests for F-2, F-3, F-4, F-5, F-9 (see above; F-9 required no test, only the ABI read). |
| `docs/audit/adapter.md` | New. This document. |
| `src/AgentReputationAdapter.sol` | **Unchanged.** No defect was found that required a source change; see section 6. |
| `src/adapter/**` | Not created; no supporting library was needed beyond what already exists in `src/interfaces/`. |

## 5. Checks run and outcomes

All run offline, from the repository root, Foundry (`forge`), no network, no broadcast.

- `forge test --offline --match-path 'test/adapter/*.t.sol'` — **52 passed, 0 failed, 0 skipped**
  (45 pre-existing in `AgentReputationAdapter.t.sol` + 7 new in
  `AgentReputationAdapterSecurity.t.sol`). Includes 4 fuzz tests at 256 runs each (pre-existing).
- `forge coverage --offline --match-path 'test/adapter/*.t.sol' --report summary --ir-minimum`
  (the project's standard `via_ir=false`/legacy-codegen config makes plain `forge coverage` fail
  with "Stack too deep" inside an unrelated mock's helper view function —
  `test/mocks/MockERC8004Reputation.sol`'s `readAllFeedback`, outside this target's scope to
  change; `--ir-minimum` works around that *instrumentation* limitation without touching any
  in-scope file) — **`src/AgentReputationAdapter.sol`: 98.63% lines (72/73), 98.90% statements
  (90/91), 100.00% branches (24/24), 100.00% functions (14/14)**. The one uncovered line
  (`isAgentAuthority`'s final `return false;`, line 161) is, by inspection, exercised repeatedly in
  practice — `test_IsAgentAuthorityFalseForUnrelatedAccount`,
  `test_ApprovedAddressLosesAuthorityAfterTransfer` (after transfer), and every `NotAgentAuthority`
  revert test all drive execution through exactly that statement — and is believed to be a known
  `forge coverage --ir-minimum` line-attribution artifact on a terminal `return` following a chain
  of early returns, not a behavioral gap; branch and function coverage for the same function are
  both 100%. Line/branch coverage for the adapter exceeds the batch's >95% target.
- `forge build` (implicit in both commands above) — compiles cleanly under the project's pinned
  `^0.8.24` / `via_ir = false` / `evm_version = cancun` settings, no new warnings introduced by the
  new test/mock files.

No live network interaction, deployment, or broadcast was performed or is part of this target.

## 6. Severities and residual status

| ID | Severity | Status |
|---|---|---|
| F-1 interface/call-behavior compatibility | — | Verified compliant, no change |
| F-2 namespace isolation / caller-selected trust | Informational | **Residual by design** — downstream consumers must filter by registry; not fixable inside an ownerless adapter without an admin allow-list the goal forbids |
| F-3 agent ownership/authorization incl. smart wallets | — | Verified compliant, no change |
| F-4 reentrancy / revert propagation | — | Verified compliant (two independent mechanisms: `nonReentrant` + EVM static-call), no change |
| F-5 forged benchmark evidence vs. truth | Informational / architectural | **Residual, out of scope to close** — provenance-only guarantee is the documented design; closing it needs an oracle/validation layer the standard and SPEC explicitly exclude here |
| F-6 duplicate submission | — | By design (append-only), no change |
| F-7 absence of global privileges | — | Verified compliant, no change |
| F-8 immutable commit binding | — | Verified compliant, no change |
| F-9 replay | — | Not applicable (no signatures in this contract) |

**No critical, high, or medium-severity defect was found in `src/AgentReputationAdapter.sol`.**
The two residual items (F-2, F-5) are informational, architectural, and explicitly accepted by
docs/SPEC.md's own design (ownerless adapter, caller-chosen namespaces, no validation registry);
they are not defects this target can or should "fix" by adding privileged logic, and are recorded
here so later targets (`invariants`, `integration`, `remediation`) and any future SPEC revision are
aware of them.

## 7. Prerequisites / blockers

None. This target completed with the repository, interfaces and mocks as landed by the `spec` and
`adapter` targets; no additional input from the requester was needed.

## 8. Closure (target `remediation`)

No adapter source change was needed. F-2 and F-5 stay informational residuals by design (an
ownerless adapter cannot keep an allow-list, and provenance is the documented guarantee). The
`giveFeedback` test doubles in `test/adapter/AdapterMocks.sol` now take `string memory` so the
suite compiles under `forge coverage` without `--ir-minimum`; ABI and behaviour are unchanged.
`AgentReputationAdapter` after remediation: 73/73 lines, 24/24 branches.

## 9. Addendum (launch adaptation)

A later audit of this code found two limits this report missed, both accepted and stated in
docs/SPEC.md section 9: the owner of the rated agent can make `submitBenchmark` revert by approving
the adapter, or one attester, on its ERC-721 identity token. See ADAPTATION.md at the repository root.

## Launch review

An independent review of the launch adaptation found that `SelfBenchmark` looked only at the
caller's authority over the subject: an operator approved on agent A alone could benchmark agent B
of the same owner. `submitBenchmark` now also reverts with `SelfBenchmark` when both agents have the
same `ownerOf` (SPEC 5.4, `test_SelfBenchmark_OperatorOfOneAgentCannotRateItsOwnersOtherAgent`).
One person with two owner addresses still passes; SPEC section 9 says so.
