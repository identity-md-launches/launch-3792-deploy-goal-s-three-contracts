# Deployment: Ethereum Sepolia (chain id 11155111)

Status: **prepared, not executed.** Nothing in this repository has been broadcast, no address
below is a deployed address, and this document names no owner, treasury, stablecoin or resolver
address: those are supplied at launch or afterwards by the owner. The launcher supplies its own
manifest later; nothing here writes one or edits the root configuration.

The launch is one imd.fun Contracts Launcher launch, `source: trunk`, `deployments: 3`, of exactly
`ModelRegistry`, `SecurityStaking` and `AgentReputationAdapter`. `script/deploy/Deploy.s.sol` is the
executable form of this document (same order, same constructor mapping, same post-launch checks)
and `test/deploy/Deploy.t.sol` proves it locally.

## 1. What is launched

| # | Contract | Source | Constructor | Launch argument mapping | Owner model |
|---|---|---|---|---|---|
| 1 | `ModelRegistry` | `src/ModelRegistry.sol` | `constructor()` | none | ownerless, immutable |
| 2 | `SecurityStaking` | `src/SecurityStaking.sol` | `constructor(address initialOwner, address initialTreasury, address modelRegistry_)` | `initialOwner` = the launch owner (`$owner`); `initialTreasury` = `$owner` as well, moved later with `setTreasury`; `modelRegistry_` = `$contract:ModelRegistry` | `Ownable2Step`, owner = launch owner |
| 3 | `AgentReputationAdapter` | `src/AgentReputationAdapter.sol` | `constructor(address modelRegistry_)` | `modelRegistry_` = `$contract:ModelRegistry` | ownerless, immutable |

Rules of the mapping:

- **Order is fixed: 1, 2, 3.** Constructors 2 and 3 store the registry address without
  looking at it, so each can be rehearsed on a chain where the registry does not exist yet; every
  function that uses the registry reverts while that address has no code. 2 and 3 do not depend on
  each other. A reference may only point at an earlier deployment of the same launch.
- **Three deployments, nothing else.** No token, no dispute resolver, no ERC-8004 registry, no
  proxy and no library is deployed (`ModelHubSpec` and `BountyPool` contain only internal functions
  and are inlined). No constructor takes ETH; the contracts have no `receive`/`fallback`.
- **Nothing is called after construction.** Every initial value is set by a constructor. No
  constructor reads `msg.sender`, so a factory deploying the contracts keeps no role
  (`test_factoryLaunch_sameWiringAndOwnerIsNotTheFactory`).
- **Owner and treasury are typed inputs with no default.** Both are `address`. Zero reverts:
  `OwnableInvalidOwner(address(0))` for the owner, `ZeroAddress()` for the treasury. The launch must
  state the owner explicitly: a launch that leaves the owner out falls back to the paying wallet,
  which is a choice the requester has to make, not this repository.
- Neither value may be one of the three project contracts: a contract of this project can neither
  act as owner nor withdraw treasury credit. The constructors cannot know this; `Deploy.verify`
  rejects it (`ProjectContractAsRole`).
- All launch arguments are static types (`address`); no dynamic argument is needed.

Encoded constructor arguments (what a verifier needs):

```sh
# 1 ModelRegistry: empty
# 2 SecurityStaking
cast abi-encode "constructor(address,address,address)" "$OWNER" "$TREASURY" "$MODEL_REGISTRY"
# 3 AgentReputationAdapter
cast abi-encode "constructor(address)" "$MODEL_REGISTRY"
```

`Deploy.registryConstructorArgs()`, `stakingConstructorArgs(owner, treasury, registry)` and
`adapterConstructorArgs(registry)` return the same bytes.

## 2. Build settings

Measured from the build artifacts (`out/<Contract>.sol/<Contract>.json`, field `metadata`) of this
commit, built with `forge build --offline`:

| Setting | Value | Where it comes from |
|---|---|---|
| Compiler | `0.8.38+commit.1835d247` | artifact `metadata.compiler.version` |
| Language / pragma | Solidity, `^0.8.24` | sources |
| Optimizer | enabled, 200 runs | `foundry.toml` |
| EVM version | `cancun` | `foundry.toml` |
| `via_ir` | false | `foundry.toml` |
| Metadata | `bytecode_hash = "none"` (`settings.metadata.bytecodeHash: "none"`) | `foundry.toml` |
| Remappings | `@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/`, `forge-std/=lib/forge-std/src/` | `remappings.txt` |
| Libraries | OpenZeppelin Contracts v5.7.0, forge-std v1.18.0, vendored | `lib/VERSIONS.md` |
| Foundry | forge 1.9.0 | `forge --version` |

**The compiler is not pinned.** `foundry.toml` has no `solc` key, so forge picks the newest
installed compiler that satisfies `^0.8.24`; on the machine that produced the table that was
0.8.38. A different machine can pick a different patch version and produce different bytecode.
`foundry.toml` is outside this target's scope and must not change, so the rule is: **read the
compiler from the launch build's own artifacts and pass exactly that version to every later CLI
command** (`--use` for build and script, `--compiler-version` for verification):

```sh
forge build --offline
jq -r '.metadata.compiler.version, .metadata.settings.optimizer, .metadata.settings.evmVersion, .metadata.settings.metadata.bytecodeHash' \
  out/ModelRegistry.sol/ModelRegistry.json out/SecurityStaking.sol/SecurityStaking.json \
  out/AgentReputationAdapter.sol/AgentReputationAdapter.json
```

With `bytecode_hash = "none"` each contract ends in the 12-byte CBOR trailer
`a1 64 736f6c63 43 <major minor patch> 000a`, the compiler version and no source hash; for 0.8.38
that is `a164736f6c6343000826000a`. `test_build_bytecodeHasNoMetadataHash` checks the trailer on all
three deployed contracts, so a build with a metadata hash fails the suite.

Reference figures of this commit with the settings above (they change with any change to `src/**`
or to the compiler; recompute with `forge inspect <Contract> bytecode | cast keccak`):

| Contract | Creation code | keccak256(creation code, no arguments) | Runtime | Creation gas (local gas report) |
|---|---|---|---|---|
| `ModelRegistry` | 10,693 bytes | `0x68c2d78ea24c7de3662218667e23ae126aa870062989c2892b8a6738d779253e` | 10,188 bytes | 2,262,393 |
| `SecurityStaking` | 21,951 bytes + 96 of arguments | `0xa4846c10575161e4b9538a54ca7bdebfbe630fa73ff8c5bf8685509886952dfb` | 20,933 bytes | 4,733,139 |
| `AgentReputationAdapter` | 8,289 bytes + 32 of arguments | `0xb7fdd13931bf7a7fefec78aac0efee26be096f067916107fc96a27cf35398817` | 8,108 bytes | 1,830,465 |

All runtimes are under the 24,576-byte limit and all creation codes under 49,152 bytes. The three
creations sum to 8,825,997 gas in the local report, before the launcher's own overhead; a launch
that records all three in one transaction must fit the chain's per-transaction gas cap.

Deployed runtime code differs from the artifact's `deployedBytecode` only in immutables: the
EIP-712 cache of `ModelRegistry` and `SecurityStaking` (domain separator, chain id, own address,
name and version hashes) and `modelRegistry` in the staking contract and the adapter.

## 3. Rehearsal (offline, no broadcast)

```sh
# full suite, includes test/deploy
forge test --offline

# the script on an in-memory chain with Sepolia's chain id: deploys, verifies, prints addresses
forge script script/deploy/Deploy.s.sol --offline --chain 11155111 \
  --sig "run(address,address)" "$OWNER" "$TREASURY"

# the same without --chain runs on chain id 31337 and must fail with WrongChain(31337, 11155111)
forge script script/deploy/Deploy.s.sol --offline --sig "run(address,address)" "$OWNER" "$TREASURY"
```

Addresses printed by a rehearsal are those of an in-memory chain and mean nothing on Sepolia.

Script behaviour:

- `run(address owner, address treasury)`: `preflight` (chain id, then non-zero owner, then non-zero
  treasury), then the three creations inside `vm.startBroadcast()`/`vm.stopBroadcast()`, then
  `verify`. The chain id is asserted before the broadcast starts, so no broadcast path exists on
  another chain. A failed `verify` reverts the simulation, and forge sends nothing from a failed
  simulation.
- `run()` without arguments reverts with `MissingLaunchArguments`; there is no environment
  variable, no default owner and no fallback to the broadcaster.
- `check(registry, staking, adapter, owner, treasury)`: read-only post-launch verification (section 5).
- The script deploys with plain `CREATE` from the broadcaster. The launcher deploys through its own
  factory, so its addresses differ from a script run; wiring and state are the same.

Broadcasting with the script is **not** part of this target and is not the launch path. For
completeness only, the command would add `--rpc-url <sepolia> --broadcast` and a signer to the
rehearsal command, plus `--use <compiler from section 2>`.

## 4. Launch (imd.fun Contracts Launcher)

Inputs of the launch; none has a default in this repository. The requester chose `$owner` for both
addresses:

| Input | Type | Used as |
|---|---|---|
| owner | `address`, non-zero, not a project contract | `SecurityStaking.initialOwner`; the only privileged account of the project |
| treasury | `address`, non-zero, not a project contract | `SecurityStaking.initialTreasury`; receives 20% of every slash, the bounty fee and 90% of a rejected challenge bond, as pull credit. It can also hold open any position opened while it is set (docs/SPEC.md section 9), which is a reason to move it to a neutral address before staking opens |
| chain | `11155111` | the only chain |

Launch shape: source `trunk` (the repository's trunk commit, whose `foundry.toml` sets
`bytecode_hash = "none"`), `deployments: 3`, in the order and with the argument mapping of
section 1, all or nothing. If the staking constructor reverts (zero owner or treasury) the whole
launch reverts and no registry is left behind (`test_factoryLaunch_invalidInputRevertsTheWholeLaunch`).

Before launching, on the exact trunk commit:

1. `forge build --offline` and record the compiler from the artifacts (section 2).
2. `forge test --offline` passes.
3. The rehearsal of section 3 passes with the real owner and treasury.
4. `git status` is clean, so the build is the trunk's and nothing else.

## 5. After the launch

### 5.1 Checks

Record chain id `11155111`, the three addresses, the creation transaction, and the compiler. Then,
read-only (no `--broadcast`, no key):

```sh
forge script script/deploy/Deploy.s.sol --rpc-url "$SEPOLIA_RPC_URL" \
  --sig "check(address,address,address,address,address)" \
  "$MODEL_REGISTRY" "$SECURITY_STAKING" "$AGENT_REPUTATION_ADAPTER" "$OWNER" "$TREASURY"
```

`check` reverts with the name of the failed condition unless all of these hold:

| Check | Expected |
|---|---|
| chain id | 11155111 |
| each address has code; the three are distinct | yes |
| `SecurityStaking.modelRegistry()` | the `ModelRegistry` address |
| `AgentReputationAdapter.modelRegistry()` | the `ModelRegistry` address |
| `ModelRegistry.DOMAIN_SEPARATOR()` | EIP-712 domain `("ModelRegistry", "1", 11155111, registry)` |
| `SecurityStaking.DOMAIN_SEPARATOR()` | EIP-712 domain `("SecurityStaking", "1", 11155111, staking)` |
| `SecurityStaking.owner()` / `pendingOwner()` | launch owner / zero |
| `ModelRegistry`, `AgentReputationAdapter` | answer none of `owner()`, `pendingOwner()`, `paused()`, `admin()` |
| `SecurityStaking.treasury()` | launch treasury |
| `minStake()` | `100000000` (100e6, six-decimal units; bounds 10e6..1,000,000e6) |
| `challengePeriod()` | `604800` (7 days; bounds 1..14 days) |
| `bountyFeeBps()` | `500` (bound 1500) |
| `disputeResolver()` / `disputeThreshold()` | zero / 0 |
| `supportedStablecoinCount()` / `positionCount()` | 0 / 0 |
| owner and treasury | neither is one of the three contracts |

`check` describes the state **right after launch**. Once the owner has configured or tuned
anything, the matching row fails by design; use the single `cast call` reads from then on. The
runtime code can also be compared with the artifact (`cast code <address>` against
`deployedBytecode`, immutables aside).

### 5.2 Verification and ABI

Constructor arguments are those of section 1; the compiler is the one recorded from the artifacts.

```sh
forge verify-contract "$MODEL_REGISTRY" src/ModelRegistry.sol:ModelRegistry \
  --chain sepolia --compiler-version "$SOLC_VERSION" --num-of-optimizations 200 --evm-version cancun --watch

forge verify-contract "$SECURITY_STAKING" src/SecurityStaking.sol:SecurityStaking \
  --chain sepolia --compiler-version "$SOLC_VERSION" --num-of-optimizations 200 --evm-version cancun \
  --constructor-args "$(cast abi-encode 'constructor(address,address,address)' "$OWNER" "$TREASURY" "$MODEL_REGISTRY")" --watch

forge verify-contract "$AGENT_REPUTATION_ADAPTER" src/AgentReputationAdapter.sol:AgentReputationAdapter \
  --chain sepolia --compiler-version "$SOLC_VERSION" --num-of-optimizations 200 --evm-version cancun \
  --constructor-args "$(cast abi-encode 'constructor(address)' "$MODEL_REGISTRY")" --watch
```

`$SOLC_VERSION` is the artifact's full version string (for this commit's build,
`0.8.38+commit.1835d247`). Do not pass `--via-ir`. `bytecode_hash = "none"` is read from
`foundry.toml`. An explorer API key, if the verifier needs one, comes from the operator's
environment and is never committed. `--verifier sourcify` is the keyless alternative.

ABI export, from the same build (committed as `abi/<Contract>.json`):

```sh
forge inspect ModelRegistry abi --json
forge inspect SecurityStaking abi --json
forge inspect AgentReputationAdapter abi --json
```

The release record is: chain id, three addresses, creation transaction, compiler version and
settings, verification links, ABI JSON, trunk commit.

## 6. State after launch, and what the owner must do

`ModelRegistry` and `AgentReputationAdapter` need no configuration and work from the first block:
slugs, commits, lineage, attestations and benchmarks are permissionless.

`SecurityStaking` launches **unconfigured**: no supported stablecoin and no dispute resolver. In
that state (all tested in `test/deploy/Deploy.t.sol`):

- `stake`, `stakeWithTerms` and `fundBounty` revert with `UnsupportedToken(token)` for every token;
- with a stablecoin but no resolver, `stake`, `stakeWithTerms` and `fundBounty` revert with
  `ResolverNotSet()`;
- no position exists, so nothing else is reachable and no token can enter the contract;
- the four owner setters work, and reject placeholders: a zero token (`ZeroAddress`), a resolver
  without code (`ResolverInvalid`), a zero treasury (`ZeroAddress`), the staking contract itself as
  treasury (`PayeeIsThisContract`) or as the resolver's fee recipient (`ResolverInvalid`).

This repository supplies no stablecoin and no resolver address, and none is deployed by the launch.
When the real addresses exist, the owner sends, on Sepolia:

1. `addSupportedStablecoin(token)` once per stablecoin. `decimals()` must be 6..18. **Append-only
   and permanent**: a token can never be removed (at most 32), so check the address before sending.
2. `setDisputeResolver(resolver, threshold)`. The resolver must have code, name an identity
   registry that has code and a non-zero fee recipient that is not the staking contract, and expose a valid panel of `M` seats,
   `1 <= M <= 16`, no zero or repeated signer, no repeated agent id; `threshold` `N` must satisfy
   `N <= M` and `2N > M`.
3. Optionally `tuneEconomicParams(minStake, challengePeriod, bountyFeeBps)` inside the bounds of
   section 5.1, and `setTreasury(newTreasury)`.

Staking opens after steps 1 and 2 (`test_bringUp_ownerConfiguresThenStakingOpens`). Existing
positions snapshot their terms, so later owner calls never change them.

Ownership:

- `transferOwnership(newOwner)` only nominates; `newOwner` must call `acceptOwnership()`.
- `renounceOwnership()` is final. Afterwards no stablecoin can be added, the resolver and its
  threshold can never be replaced, and treasury and economics are frozen.
- **Do not renounce before steps 1 and 2.** A hub renounced while unconfigured can never accept a
  stake (`test_stakingOwnership_renounceBeforeConfigurationFreezesAnUnusableHub`) and the only
  remedy is a new launch. Before renouncing, confirm with `cast call`: every intended stablecoin
  in `supportedStablecoinAt`, the resolver and threshold, the treasury, the three economic values,
  and `pendingOwner() == 0`.

## 7. Constructor and wiring review

`src/**` was reviewed for constructor and wiring defects for this launch. The one change is the
launch adaptation (ADAPTATION.md): the constructors no longer require the registry to have code. The
ABI of docs/SPEC.md is untouched. Observations that follow from the
specified design and are handled outside the contracts:

| # | Observation | Handling |
|---|---|---|
| D-1 | Constructors 2 and 3 do not check `modelRegistry_` (SPEC 4 and 5): neither that it has code nor that it is a `ModelRegistry`. A wrong address would be bound immutably; one without code makes every function that uses the registry revert, so no token can enter. | The launch passes `$contract:ModelRegistry`; `Deploy.verify`/`check` compare both bindings and the registry's EIP-712 domain (`test_verify_rejectsWiringToAnotherContract`). |
| D-2 | The constructor cannot reject an owner or treasury equal to a project contract, whose address does not exist yet. | `Deploy.verify` reverts with `ProjectContractAsRole`; in a script run that aborts the simulation before anything is sent. |
| D-3 | `foundry.toml` does not pin `solc`, so the compiler depends on what is installed. | Out of scope here (configuration must not change). Record the compiler from the artifacts and pass it to every command (section 2). A later target that may edit configuration could pin it, but the trunk's `foundry.toml` is meant not to change once written. |
| D-4 | Ownership is handed to the launch owner in the constructor (no acceptance step at launch), as specified. | The launch input is checked in the rehearsal; `check` confirms `owner()` after launch. |

## 8. Local tests

`test/deploy/Deploy.t.sol` (46 tests, 3 of them fuzz) runs the script's `run` on a local chain with
chain id 11155111 and covers: exactly three creations in order with no other transaction and only
the two constructor events; wiring of both registry references; EIP-712 domains; staking ownership
(launch owner, no pending owner, deployer and factory hold nothing, two-step transfer, renounce);
ownerless registry and adapter; initial economics and their bounds; unconfigured behaviour and the
bring-up; wrong chain (fixed ids and fuzz, for `run`, `preflight`, `verify`, `check`, and before
argument errors); missing, zero and project-contract owner/treasury; constructor reverts for zero
owner and zero treasury; constructors that succeed before the registry exists, and the first use that
reverts until it does; every `verify` failure; a
launcher-shaped single-transaction factory launch and its all-or-nothing failure; the metadata
trailer. Addresses in the tests are derived inside the test; tokens, resolver and identity registry
are the repository's test doubles and are not part of the launch.
