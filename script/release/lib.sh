# shellcheck shell=sh
# Shared measurement, gating and rendering code for script/release/generate.sh and
# script/release/check.sh. POSIX sh; needs forge, cast, awk, sed, sort, find, cmp, tr, sha256sum.
#
# Nothing here reads a stored number: every figure is measured from a fresh, offline compile and a
# fresh run of the full test suite in a throw-away directory ($W). The caller decides whether the
# measured evidence is written to the repository (generate.sh) or compared with it (check.sh).

CONTRACTS="ModelRegistry SecurityStaking AgentReputationAdapter"
COVERAGE_THRESHOLD=95          # strict: covered * 100 > 95 * instrumented
EIP170_RUNTIME_LIMIT=24576
EIP3860_INITCODE_LIMIT=49152
SEPOLIA_CHAIN_ID=11155111
AUDIT_REPORTS="docs/audit/registry.md docs/audit/staking.md docs/audit/adapter.md docs/audit/invariants.md docs/audit/integration.md docs/audit/remediation.md"
# Each prefix must own at least one passing test in the measured run.
REQUIRED_SUITE_PREFIXES="test/spec/ test/registry/ test/staking/ test/adapter/ test/invariant/ test/integration/ test/deploy/"

FAILURES=0
fail() { echo "FAIL: $*"; FAILURES=$((FAILURES + 1)); }
pass() { echo "ok:   $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

# Choose a writable temporary location. Some build runners have no /tmp; in that case
# keep ephemeral compiler output under the explicitly disposable test/scratch tree.
release_workdir() {
  prefix=$1
  for base in "${TMPDIR:-/tmp}" /tmp "$ROOT/test/scratch"; do
    [ -n "$base" ] || continue
    if [ ! -d "$base" ]; then
      case "$base" in "$ROOT/test/scratch") mkdir -p "$base" 2>/dev/null || continue ;; *) continue ;; esac
    fi
    [ -w "$base" ] || continue
    d=$(mktemp -d "$base/$prefix.XXXXXX" 2>/dev/null) && { printf '%s\n' "$d"; return 0; }
  done
  return 1
}

sha_file() { sha256sum "$1" | awk '{print $1}'; }
compact() { tr -d ' \t\r\n' < "$1"; }
sha_compact() { compact "$1" | sha256sum | awk '{print $1}'; }
pct() { awk -v h="$1" -v f="$2" 'BEGIN { if (f + 0 == 0) printf "n/a"; else printf "%.2f", h * 100 / f }'; }

# Sorted list of the Solidity files under the given directories (scratch space excluded).
sol_files() { find "$@" -type f -name '*.sol' 2>/dev/null | grep -v '^test/scratch/' | LC_ALL=C sort; }
# One digest for a list of files read from stdin: sha256 over the sorted "<sha256>  <path>" lines.
list_digest() { xargs sha256sum | sha256sum | awk '{print $1}'; }

need_tools() {
  for t in forge cast awk sed sort find cmp tr sha256sum xargs grep mktemp; do
    command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
  done
}

# The Foundry configuration may be overridden from the environment without touching a file; a
# release measurement must describe foundry.toml and nothing else.
scrub_env() {
  for v in $(env | sed -n 's/^\(FOUNDRY_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(DAPP_[A-Za-z0-9_]*\)=.*/\1/p'); do
    unset "$v"
  done
  NO_COLOR=1; export NO_COLOR
  LC_ALL=C; export LC_ALL
}

# ---------------------------------------------------------------------------------------------
# Structural requirements that do not need a compiler.
# ---------------------------------------------------------------------------------------------
check_structure() {
  for c in $CONTRACTS; do
    if [ -s "src/$c.sol" ] && grep -Eq "^contract $c( |\$)" "src/$c.sol"; then
      pass "production contract src/$c.sol declares contract $c"
    else
      fail "production contract src/$c.sol is missing, empty or does not declare contract $c"
    fi
  done
  for f in foundry.toml remappings.txt docs/SPEC.md docs/DEPLOY.md script/deploy/Deploy.s.sol; do
    [ -s "$f" ] || fail "required file missing or empty: $f"
  done
  grep -Eq '^bytecode_hash[[:space:]]*=[[:space:]]*"none"' foundry.toml \
    || fail 'foundry.toml does not set bytecode_hash = "none" (required by the launcher)'
  for p in $REQUIRED_SUITE_PREFIXES; do
    n=$(find "${p%/}" -type f -name '*.t.sol' 2>/dev/null | xargs grep -Ehc 'function (test|invariant|statefulFuzz)[A-Za-z0-9_]*\(' 2>/dev/null | awk '{s += $1} END {print s + 0}')
    if [ "$n" -gt 0 ]; then pass "$p declares $n test functions"; else fail "$p declares no test functions"; fi
  done
}

# ---------------------------------------------------------------------------------------------
# measure <workdir> [solc-version]
# Compiles, tests (with gas report) and instruments everything into <workdir>; never touches the
# repository. Leaves raw logs and derived tables in <workdir>.
# ---------------------------------------------------------------------------------------------
measure() {
  W=$1; SOLC_PIN=${2:-}
  USE=""; [ -n "$SOLC_PIN" ] && USE="--use $SOLC_PIN"
  FB="--offline $USE --out $W/out --cache-path $W/cache"
  mkdir -p "$W/abi" "$W/metadata" "$W/bytecode" "$W/gas" "$W/coverage" "$W/tests"

  echo "== build (offline${SOLC_PIN:+, solc $SOLC_PIN}) =="
  # shellcheck disable=SC2086
  forge build $FB > "$W/build.log" 2>&1 || { tail -n 40 "$W/build.log"; die "forge build failed (is solc ${SOLC_PIN:-auto} installed for offline use?)"; }

  FORGE_VERSION=$(forge --version | sed -n 's/^forge Version: *//p' | head -n 1)
  FORGE_COMMIT=$(forge --version | sed -n 's/^Commit SHA: *//p' | head -n 1)

  SOLC_VERSION=""
  for c in $CONTRACTS; do
    # shellcheck disable=SC2086
    forge inspect $FB "src/$c.sol:$c" abi --json > "$W/abi/$c.json" 2>"$W/inspect.err" || die "forge inspect abi failed for $c: $(cat "$W/inspect.err")"
    # shellcheck disable=SC2086
    forge inspect $FB "src/$c.sol:$c" metadata > "$W/metadata/$c.json" 2>"$W/inspect.err" || die "forge inspect metadata failed for $c"
    # shellcheck disable=SC2086
    forge inspect $FB "src/$c.sol:$c" bytecode > "$W/bytecode/$c.init" 2>"$W/inspect.err" || die "forge inspect bytecode failed for $c"
    # shellcheck disable=SC2086
    forge inspect $FB "src/$c.sol:$c" deployedBytecode > "$W/bytecode/$c.runtime" 2>"$W/inspect.err" || die "forge inspect deployedBytecode failed for $c"
    # shellcheck disable=SC2086
    forge inspect $FB "src/$c.sol:$c" methodIdentifiers --json > "$W/abi/$c.methods" 2>"$W/inspect.err" || die "forge inspect methodIdentifiers failed for $c"
    [ -s "$W/abi/$c.json" ] && grep -q '"type"' "$W/abi/$c.json" || die "empty ABI for $c"
    for k in init runtime; do
      hex=$(tr -d ' \r\n' < "$W/bytecode/$c.$k")
      case $hex in 0x[0-9a-fA-F]*) : ;; *) die "no $k bytecode for $c" ;; esac
      echo $(( (${#hex} - 2) / 2 )) > "$W/bytecode/$c.$k.size"
      cast keccak "$hex" > "$W/bytecode/$c.$k.keccak" || die "cast keccak failed for $c $k"
    done
    v=$(compact "$W/metadata/$c.json" | sed -n 's/.*"compiler":{"version":"\([^"]*\)"}.*/\1/p')
    [ -n "$v" ] || die "cannot read the compiler version from the metadata of $c"
    [ -z "$SOLC_VERSION" ] || [ "$SOLC_VERSION" = "$v" ] || die "contracts were compiled by different compilers ($SOLC_VERSION, $v)"
    SOLC_VERSION=$v
  done
  SOLC_SHORT=${SOLC_VERSION%%+*}
  m=$(compact "$W/metadata/ModelRegistry.json")
  OPT_ENABLED=$(printf '%s' "$m" | sed -n 's/.*"optimizer":{[^}]*"enabled":\([a-z]*\).*/\1/p')
  OPT_RUNS=$(printf '%s' "$m" | sed -n 's/.*"optimizer":{[^}]*"runs":\([0-9]*\).*/\1/p')
  EVM_VERSION=$(printf '%s' "$m" | sed -n 's/.*"evmVersion":"\([^"]*\)".*/\1/p')
  BYTECODE_HASH=$(printf '%s' "$m" | sed -n 's/.*"bytecodeHash":"\([^"]*\)".*/\1/p')
  VIA_IR=$(printf '%s' "$m" | sed -n 's/.*"viaIR":\([a-z]*\).*/\1/p'); VIA_IR=${VIA_IR:-false}
  [ -n "$OPT_ENABLED" ] && [ -n "$OPT_RUNS" ] && [ -n "$EVM_VERSION" ] && [ -n "$BYTECODE_HASH" ] \
    || die "cannot read the build settings from the compiler metadata"
  for c in $CONTRACTS; do
    mc=$(compact "$W/metadata/$c.json")
    for want in "\"enabled\":$OPT_ENABLED" "\"runs\":$OPT_RUNS" "\"evmVersion\":\"$EVM_VERSION\"" "\"bytecodeHash\":\"$BYTECODE_HASH\""; do
      case $mc in *"$want"*) : ;; *) die "$c was compiled with different settings (missing $want)" ;; esac
    done
  done

  echo "== full test suite with gas report (offline, solc $SOLC_VERSION) =="
  # shellcheck disable=SC2086
  forge test $FB --gas-report > "$W/test.log" 2>&1; TEST_RC=$?
  parse_tests
  parse_gas

  echo "== coverage: instrumented run of the full suite (offline, solc $SOLC_VERSION) =="
  # shellcheck disable=SC2086
  forge coverage --offline $USE --out "$W/cov-out" --cache-path "$W/cov-cache" \
    --report lcov --report-file "$W/coverage/lcov.all.info" > "$W/coverage.log" 2>&1; COV_RC=$?
  parse_coverage
  digests
}

parse_tests() {
  awk '
    /^Ran [0-9]+ tests? for / { cur = $5 }
    /^Suite result: / { st = $3; sub(/\.$/, "", st); print cur "\t" st "\t" $4 "\t" $6 "\t" $8 }
  ' "$W/test.log" | LC_ALL=C sort > "$W/tests/suites.tsv"
  T_SUITES=$(awk 'END {print NR + 0}' "$W/tests/suites.tsv")
  T_PASSED=$(awk -F'\t' '{s += $3} END {print s + 0}' "$W/tests/suites.tsv")
  T_FAILED=$(awk -F'\t' '{s += $4} END {print s + 0}' "$W/tests/suites.tsv")
  T_SKIPPED=$(awk -F'\t' '{s += $5} END {print s + 0}' "$W/tests/suites.tsv")
  T_NOT_OK=$(awk -F'\t' '$2 != "ok" {n++} END {print n + 0}' "$W/tests/suites.tsv")
  # forge's own closing line, parsed independently of the per-suite lines.
  T_FINAL=$(sed -n 's/^Ran \([0-9]*\) test suites.*: \([0-9]*\) tests passed, \([0-9]*\) failed, \([0-9]*\) skipped (\([0-9]*\) total tests)$/\1 \2 \3 \4 \5/p' "$W/test.log" | tail -n 1)
  T_FUZZ=$(grep -c '^\[PASS\] .*(runs: [0-9][0-9]*, [^c]' "$W/test.log")
  T_FUZZ_MIN_RUNS=$(sed -n 's/^\[PASS\] .*(runs: \([0-9][0-9]*\), [^c].*/\1/p' "$W/test.log" | sort -n | head -n 1)
  awk '
    /^[A-Za-z0-9_]+ invariants:$/ { inv = 1; next }
    inv && /^\[PASS\]/ { n++ }
    inv && /^\[FAIL/ { bad++ }
    /^ [A-Za-z0-9_]+ invariants \(runs: [0-9]+, calls: [0-9]+, reverts: [0-9]+\)/ {
      inv = 0; camp++
      r = $0; sub(/.*\(runs: /, "", r); sub(/,.*/, "", r)
      c = $0; sub(/.*calls: /, "", c); sub(/,.*/, "", c)
      if (minr == "" || r + 0 < minr) minr = r + 0
      if (minc == "" || c + 0 < minc) minc = c + 0
    }
    END { print camp + 0, n + 0, bad + 0, minr + 0, minc + 0 }
  ' "$W/test.log" > "$W/tests/invariants.txt"
  read -r T_INV_SUITES T_INVARIANTS T_INV_FAILED T_INV_MIN_RUNS T_INV_MIN_CALLS < "$W/tests/invariants.txt"
  T_FUZZ_MIN_RUNS=${T_FUZZ_MIN_RUNS:-0}
  kw() { grep '^\[PASS\] ' "$W/test.log" | grep -Eic "$1"; }
  T_KW_ERC1271=$(kw '1271')
  T_KW_LINEAGE=$(kw 'lineage|relation')
  T_KW_CAPS=$(kw 'cap|bound|limit|max')
  T_KW_COLLUSION=$(awk -F'\t' '$1 ~ /AntiCollusion/ {s += $3} END {print s + 0}' "$W/tests/suites.tsv")
}

parse_gas() {
  # The forge gas tables of the configured contracts.
  awk '
    /^\| src\/[^ ]*:[A-Za-z0-9_]+ Contract +\|/ { print prev; on = 1 }
    on { print; if ($0 !~ /^[|+]/) { on = 0; print "" } }
    { prev = $0 }
  ' "$W/test.log" > "$W/gas/gas-report.forge.txt"
  # forge names a call by its selector, whatever the callee: the tests that prove a contract has no
  # owner, pause or setter call `owner()`, `pause()`, `setTreasury(address)` on it and expect the
  # revert, and forge lists those reverted calls as rows of that contract. A gas report of functions
  # the contract does not have misleads, so only rows of the contract's own ABI are kept (and the
  # rule under a dropped row with it).
  awk -F'|' -v dir="$W/abi" '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    function load(c,   f, line) {
      f = dir "/" c ".methods"
      while ((getline line < f) > 0) if (match(line, /"[A-Za-z0-9_]+\(/)) known[c, substr(line, RSTART + 1, RLENGTH - 2)] = 1
      close(f)
    }
    function flush() { if (held != "") { print held; held = "" } }
    /^\| src\/[^ ]*:[A-Za-z0-9_]+ Contract +\|/ {
      flush(); c = trim($2); sub(/^.*:/, "", c); sub(/ Contract$/, "", c)
      if (!(c in loaded)) { load(c); loaded[c] = 1 }
      fn = 0; print; next
    }
    /^\| Function Name/ { flush(); fn = 1; print; next }
    fn && /^\|-/ { flush(); held = $0; next }
    fn && /^\| [^ ]/ { if ((c, trim($2)) in known) { flush(); print } else held = ""; next }
    { flush(); if ($0 !~ /^[|+]/) fn = 0; print }
    END { flush() }
  ' "$W/gas/gas-report.forge.txt" > "$W/gas/gas-report.txt"
  gas_projection "$W/gas/gas-report.txt" > "$W/gas/deterministic.tsv"
  gas_costs "$W/gas/gas-report.txt" > "$W/gas/deployment-gas.tsv"
  awk -F'|' '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    /^\| src\/[^ ]*:[A-Za-z0-9_]+ Contract +\|/ { c = trim($2); sub(/^.*:/, "", c); sub(/ Contract$/, "", c); fn = 0; next }
    /^\| Function Name/ { fn = 1; next }
    fn && /^\| [^ ]/ { print c "\t" trim($2) "\t" trim($3) "\t" trim($4) "\t" trim($5) "\t" trim($6) "\t" trim($7) }
    !/^[|+]/ { fn = 0 }
  ' "$W/gas/gas-report.txt" > "$W/gas/calls.tsv"
  for c in $CONTRACTS; do
    eval "G_COST_$c=\$(awk -F'\t' -v c=$c '\$1 == c {print \$2}' \"$W/gas/deployment-gas.tsv\")"
    eval "G_SIZE_$c=\$(awk -F'\t' -v c=$c '\$1 == \"deploysize\" && \$2 == c {print \$3}' \"$W/gas/deterministic.tsv\")"
    eval "G_FNS_$c=\$(awk -F'\t' -v c=$c '\$1 == \"fn\" && \$2 == c {n++} END {print n + 0}' \"$W/gas/deterministic.tsv\")"
  done
}

# gas_projection <file>: the part of a forge gas report that is a pure function of the compiled
# bytecode and of the test sources: per contract the deployment size, and the set of
# functions measured. Call statistics (min/avg/median/max/#calls) are left out on purpose: the
# invariant campaigns pick call sequences that differ from run to run.
gas_projection() {
  awk -F'|' '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    /^\| src\/[^ ]*:[A-Za-z0-9_]+ Contract +\|/ { c = trim($2); sub(/^.*:/, "", c); sub(/ Contract$/, "", c); dep = 0; fn = 0; next }
    c != "" && /^\| Deployment Cost/ { dep = 1; next }
    dep && /^\| +[0-9]+ +\| +[0-9]+ +\|/ { print "deploysize\t" c "\t" trim($3); dep = 0; next }
    c != "" && /^\| Function Name/ { fn = 1; next }
    fn && /^\| [^ ]/ { print "fn\t" c "\t" trim($2) }
    !/^[|+]/ { fn = 0; dep = 0; c = "" }
  ' "$1" | LC_ALL=C sort
}

# gas_costs <file>: "<contract> TAB <deployment gas>" from a forge gas report. Deployment gas
# depends on the constructor arguments the tests happen to use (calldata bytes), so it moves by a
# few gas between runs and is compared with a tolerance, not exactly.
gas_costs() {
  awk -F'|' '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    /^\| src\/[^ ]*:[A-Za-z0-9_]+ Contract +\|/ { c = trim($2); sub(/^.*:/, "", c); sub(/ Contract$/, "", c); dep = 0; next }
    c != "" && /^\| Deployment Cost/ { dep = 1; next }
    dep && /^\| +[0-9]+ +\| +[0-9]+ +\|/ { print c "\t" trim($2); dep = 0; c = "" }
  ' "$1" | LC_ALL=C sort
}
GAS_TOLERANCE_PPM=1000   # 0.1%

# costs_close <label> <fresh.tsv> <recorded.tsv>
costs_close() {
  for c in $CONTRACTS; do
    a=$(awk -F'\t' -v c="$c" '$1 == c {print $2}' "$2"); b=$(awk -F'\t' -v c="$c" '$1 == c {print $2}' "$3")
    [ -n "$a" ] && [ -n "$b" ] || { fail "$1: no deployment gas for $c"; continue; }
    case "$a$b" in *[!0-9]*) fail "$1: unreadable deployment gas for $c"; continue ;; esac
    d=$((a - b)); [ "$d" -lt 0 ] && d=$((0 - d))
    if [ "$b" -gt 0 ] && [ $((d * 1000000)) -le $((GAS_TOLERANCE_PPM * b)) ]; then pass "$1: $c deployment gas recorded $b, measured $a (within 0.1%)"
    else fail "$1: $c deployment gas recorded $b but measured $a (run sh script/release/generate.sh)"; fi
  done
}

# lcov_normalize <file>: an lcov tracefile with every hit count reduced to 0 or 1, so that two runs
# of the same sources compare equal exactly when they cover the same lines, branches and functions.
lcov_normalize() {
  awk -F: '
    $1 == "DA" || $1 == "BRDA" { n = split($2, a, ","); s = a[1]; for (i = 2; i < n; i++) s = s "," a[i]; print $1 ":" s "," ((a[n] + 0) > 0 ? 1 : 0); next }
    $1 == "FNDA" { i = index($2, ","); print "FNDA:" ((substr($2, 1, i - 1) + 0) > 0 ? 1 : 0) "," substr($2, i + 1); next }
    { print }
  ' "$1"
}

parse_coverage() {
  : > "$W/coverage/production.lcov"; : > "$W/coverage/summary.tsv"; : > "$W/coverage/other.tsv"
  C_LF=0; C_LH=0; C_BRF=0; C_BRH=0; C_FNF=0; C_FNH=0
  [ -s "$W/coverage/lcov.all.info" ] || return 0
  # Raw evidence: the production records (src/**) of the tracefile, untouched.
  awk '/^SF:/ { keep = ($0 ~ /^SF:src\//) } keep { print }' "$W/coverage/lcov.all.info" > "$W/coverage/production.lcov"
  # Counts are recomputed from the DA/BRDA/FNDA records, not read from the LF/LH summary lines.
  awk -F: '
    /^SF:/ { f = $2; if (!(f in seen)) { seen[f] = 1; order[++n] = f } next }
    $1 == "DA" { split($2, a, ","); lf[f]++; if (a[2] + 0 > 0) lh[f]++ }
    $1 == "BRDA" { m = split($2, a, ","); bf[f]++; if (a[m] + 0 > 0) bh[f]++ }
    $1 == "FNDA" { split($2, a, ","); ff[f]++; if (a[1] + 0 > 0) fh[f]++ }
    END { for (i = 1; i <= n; i++) { f = order[i]; print f "\t" lf[f] + 0 "\t" lh[f] + 0 "\t" bf[f] + 0 "\t" bh[f] + 0 "\t" ff[f] + 0 "\t" fh[f] + 0 } }
  ' "$W/coverage/lcov.all.info" | LC_ALL=C sort > "$W/coverage/all.tsv"
  grep '^src/' "$W/coverage/all.tsv" > "$W/coverage/summary.tsv"
  grep '^script/' "$W/coverage/all.tsv" > "$W/coverage/other.tsv"
  awk -F'\t' '{a += $2; b += $3; c += $4; d += $5; e += $6; g += $7} END {print a + 0, b + 0, c + 0, d + 0, e + 0, g + 0}' "$W/coverage/summary.tsv" > "$W/coverage/combined.txt"
  read -r C_LF C_LH C_BRF C_BRH C_FNF C_FNH < "$W/coverage/combined.txt"
}

digests() {
  sol_files src > "$W/src.list"
  D_SRC=$(list_digest < "$W/src.list")
  N_SRC=$(awk 'END {print NR + 0}' "$W/src.list")
  sol_files test > "$W/test.list"; D_TEST=$(list_digest < "$W/test.list"); N_TEST=$(awk 'END {print NR + 0}' "$W/test.list")
  sol_files script > "$W/script.list"; D_SCRIPT=$(list_digest < "$W/script.list"); N_SCRIPT=$(awk 'END {print NR + 0}' "$W/script.list")
  sol_files lib > "$W/lib.list"; D_LIB=$(list_digest < "$W/lib.list"); N_LIB=$(awk 'END {print NR + 0}' "$W/lib.list")
  D_FOUNDRY_TOML=$(sha_file foundry.toml)
  D_REMAPPINGS=$(sha_file remappings.txt)
}

# ---------------------------------------------------------------------------------------------
# Gates. Every one of them looks at the measurement in $W, never at a stored file.
# ---------------------------------------------------------------------------------------------
gate_tests() {
  [ "$TEST_RC" -eq 0 ] && pass "forge test exited 0" || fail "forge test exited $TEST_RC (see the log above)"
  [ "$T_SUITES" -gt 0 ] && [ "$T_PASSED" -gt 0 ] || fail "no test suite ran or no test passed"
  [ "$T_FAILED" -eq 0 ] && [ "$T_NOT_OK" -eq 0 ] || fail "$T_FAILED tests failed in $T_NOT_OK suites"
  [ "$T_SKIPPED" -eq 0 ] || fail "$T_SKIPPED tests were skipped; a skipped test is not evidence"
  if [ "$T_FINAL" = "$T_SUITES $T_PASSED $T_FAILED $T_SKIPPED $((T_PASSED + T_FAILED + T_SKIPPED))" ]; then
    pass "tests: $T_SUITES suites, $T_PASSED passed, $T_FAILED failed, $T_SKIPPED skipped (matches forge's closing line)"
  else
    fail "per-suite totals ($T_SUITES suites, $T_PASSED/$T_FAILED/$T_SKIPPED) disagree with forge's closing line ($T_FINAL)"
  fi
  for p in $REQUIRED_SUITE_PREFIXES; do
    n=$(awk -F'\t' -v p="$p" 'index($1, p) == 1 {s += $3} END {print s + 0}' "$W/tests/suites.tsv")
    [ "$n" -gt 0 ] && pass "$p: $n tests passed" || fail "$p: no passing test in the measured run"
  done
  [ "$T_FUZZ" -gt 0 ] && [ "$T_FUZZ_MIN_RUNS" -gt 0 ] && pass "fuzz: $T_FUZZ fuzz tests passed, at least $T_FUZZ_MIN_RUNS runs each" || fail "no fuzz test ran"
  [ "$T_INVARIANTS" -gt 0 ] && [ "$T_INV_FAILED" -eq 0 ] && [ "$T_INV_MIN_CALLS" -gt 0 ] \
    && pass "invariant: $T_INVARIANTS invariants held in $T_INV_SUITES campaigns, at least $T_INV_MIN_RUNS runs and $T_INV_MIN_CALLS calls each" \
    || fail "invariant campaigns missing or failing ($T_INVARIANTS held, $T_INV_FAILED failed)"
  [ "$T_KW_ERC1271" -gt 0 ] && pass "ERC-1271: $T_KW_ERC1271 passing tests" || fail "no passing ERC-1271 test"
  [ "$T_KW_LINEAGE" -gt 0 ] && pass "lineage: $T_KW_LINEAGE passing tests" || fail "no passing lineage test"
  [ "$T_KW_CAPS" -gt 0 ] && pass "caps/bounds: $T_KW_CAPS passing tests" || fail "no passing cap/bound test"
  [ "$T_KW_COLLUSION" -gt 0 ] && pass "anti-collusion: $T_KW_COLLUSION passing tests" || fail "no passing anti-collusion test"
}

# strictly_above <covered> <instrumented>: true when covered/instrumented > threshold, with a
# missing or zero denominator rejected.
strictly_above() {
  case "$1$2" in ''|*[!0-9]*) return 1 ;; esac
  [ "$2" -gt 0 ] && [ $(( $1 * 100 )) -gt $(( COVERAGE_THRESHOLD * $2 )) ]
}

gate_coverage() {
  [ "$COV_RC" -eq 0 ] && pass "forge coverage exited 0" || { fail "forge coverage exited $COV_RC"; tail -n 30 "$W/coverage.log"; }
  [ -s "$W/coverage/summary.tsv" ] || { fail "coverage produced no record for any production source"; return; }
  # Every production file that declares a contract or a library must have been instrumented.
  while IFS= read -r f; do
    if grep -Eq '^[[:space:]]*(abstract[[:space:]]+)?(contract|library)[[:space:]]' "$f"; then
      grep -q "^$f	" "$W/coverage/summary.tsv" || fail "coverage: $f has code but was not instrumented"
    fi
  done < "$W/src.list"
  for c in $CONTRACTS; do
    grep -q "^src/$c.sol	" "$W/coverage/summary.tsv" || fail "coverage: no record for src/$c.sol"
  done
  while IFS='	' read -r f lf lh bf bh ff fh; do
    if strictly_above "$lh" "$lf"; then pass "coverage $f lines $lh/$lf = $(pct "$lh" "$lf")% > $COVERAGE_THRESHOLD%"
    else fail "coverage $f lines $lh/$lf = $(pct "$lh" "$lf")% is not > $COVERAGE_THRESHOLD% (or the denominator is zero)"; fi
    if strictly_above "$bh" "$bf"; then pass "coverage $f branches $bh/$bf = $(pct "$bh" "$bf")% > $COVERAGE_THRESHOLD%"
    else fail "coverage $f branches $bh/$bf = $(pct "$bh" "$bf")% is not > $COVERAGE_THRESHOLD% (or the denominator is zero)"; fi
  done < "$W/coverage/summary.tsv"
  if strictly_above "$C_LH" "$C_LF"; then pass "coverage combined production lines $C_LH/$C_LF = $(pct "$C_LH" "$C_LF")% > $COVERAGE_THRESHOLD%"
  else fail "coverage combined production lines $C_LH/$C_LF is not > $COVERAGE_THRESHOLD%"; fi
  if strictly_above "$C_BRH" "$C_BRF"; then pass "coverage combined production branches $C_BRH/$C_BRF = $(pct "$C_BRH" "$C_BRF")% > $COVERAGE_THRESHOLD%"
  else fail "coverage combined production branches $C_BRH/$C_BRF is not > $COVERAGE_THRESHOLD%"; fi
}

gate_build() {
  [ "$BYTECODE_HASH" = "none" ] && pass "compiler metadata: bytecodeHash none, optimizer $OPT_ENABLED/$OPT_RUNS runs, evm $EVM_VERSION, viaIR $VIA_IR, solc $SOLC_VERSION" \
    || fail "compiled with bytecodeHash=$BYTECODE_HASH, the launcher needs none"
  for c in $CONTRACTS; do
    rs=$(cat "$W/bytecode/$c.runtime.size"); is=$(cat "$W/bytecode/$c.init.size")
    [ "$rs" -gt 0 ] && [ "$rs" -le $EIP170_RUNTIME_LIMIT ] && pass "code size $c runtime $rs B (EIP-170 margin $((EIP170_RUNTIME_LIMIT - rs)) B)" \
      || fail "code size $c runtime $rs B is zero or above the EIP-170 limit $EIP170_RUNTIME_LIMIT"
    [ "$is" -gt 0 ] && [ "$is" -le $EIP3860_INITCODE_LIMIT ] && pass "code size $c initcode $is B (EIP-3860 margin $((EIP3860_INITCODE_LIMIT - is)) B)" \
      || fail "code size $c initcode $is B is zero or above the EIP-3860 limit $EIP3860_INITCODE_LIMIT"
    eval "gc=\$G_COST_$c; gs=\$G_SIZE_$c; gf=\$G_FNS_$c"
    case "$gc$gs" in ''|*[!0-9]*) fail "gas report has no deployment row for $c"; continue ;; esac
    [ "$gc" -gt 0 ] && [ "$gf" -gt 0 ] && pass "gas $c deployment $gc gas, $gf functions measured" \
      || fail "gas report for $c is empty (deployment $gc gas, $gf functions)"
  done
}

gate_audit() {
  for f in $AUDIT_REPORTS; do
    [ -s "$f" ] && pass "audit report present: $f" || fail "audit report missing or empty: $f"
  done
}

# ---------------------------------------------------------------------------------------------
# Rendering: every evidence file, written under <dest> with repository-relative paths.
# ---------------------------------------------------------------------------------------------
render() {
  D=$1
  mkdir -p "$D/abi" "$D/docs/release/metadata" "$D/docs/release/coverage" "$D/docs/release/gas" "$D/docs/release/tests"
  for c in $CONTRACTS; do
    cp "$W/abi/$c.json" "$D/abi/$c.json"
    cp "$W/metadata/$c.json" "$D/docs/release/metadata/$c.json"
  done
  cp "$W/coverage/production.lcov" "$D/docs/release/coverage/production.lcov"
  cp "$W/coverage/summary.tsv" "$D/docs/release/coverage/summary.tsv"
  cp "$W/gas/gas-report.txt" "$D/docs/release/gas/gas-report.txt"
  cp "$W/gas/deterministic.tsv" "$D/docs/release/gas/deterministic.tsv"
  cp "$W/gas/deployment-gas.tsv" "$D/docs/release/gas/deployment-gas.tsv"
  cp "$W/tests/suites.tsv" "$D/docs/release/tests/suites.tsv"
  render_manifest > "$D/docs/release/manifest.json"
  render_coverage_md > "$D/docs/coverage.md"
  render_gas_md > "$D/docs/gas-report.md"
}

render_manifest() {
  echo '{'
  echo '  "schema": "modelhub-release-manifest/1",'
  echo '  "generatedBy": "script/release/generate.sh",'
  echo '  "network": { "name": "sepolia", "chainId": '$SEPOLIA_CHAIN_ID' },'
  echo '  "toolchain": {'
  echo "    \"forge\": \"$FORGE_VERSION ($FORGE_COMMIT)\","
  echo "    \"solc\": \"$SOLC_VERSION\","
  echo "    \"solcSelector\": \"--use $SOLC_SHORT\","
  echo '    "solcSelectorNote": "foundry.toml does not pin solc; pass the selector on the command line (or FOUNDRY_SOLC_VERSION) to reproduce without changing configuration"'
  echo '  },'
  echo '  "buildSettings": {'
  echo "    \"optimizer\": $OPT_ENABLED,"
  echo "    \"optimizerRuns\": $OPT_RUNS,"
  echo "    \"evmVersion\": \"$EVM_VERSION\","
  echo "    \"viaIR\": $VIA_IR,"
  echo "    \"bytecodeHash\": \"$BYTECODE_HASH\","
  echo '    "remappings": ['
  awk 'NF { l[++n] = $0 } END { for (i = 1; i <= n; i++) printf "      \"%s\"%s\n", l[i], (i < n ? "," : "") }' remappings.txt
  echo '    ],'
  echo '    "source": "values read back from the solc metadata of the compiled contracts (docs/release/metadata/*.json)"'
  echo '  },'
  echo '  "config": {'
  echo "    \"foundry.toml\": \"sha256:$D_FOUNDRY_TOML\","
  echo "    \"remappings.txt\": \"sha256:$D_REMAPPINGS\""
  echo '  },'
  echo '  "sources": {'
  echo '    "digestRule": "sha256 over the lines <sha256><two spaces><path> of every *.sol file under the directory, sorted bytewise by path (find DIR -type f -name *.sol | LC_ALL=C sort | xargs sha256sum | sha256sum)",'
  echo "    \"production\": { \"directory\": \"src\", \"files\": $N_SRC, \"digest\": \"sha256:$D_SRC\" },"
  echo "    \"tests\": { \"directory\": \"test\", \"files\": $N_TEST, \"digest\": \"sha256:$D_TEST\" },"
  echo "    \"scripts\": { \"directory\": \"script\", \"files\": $N_SCRIPT, \"digest\": \"sha256:$D_SCRIPT\" },"
  echo "    \"dependencies\": { \"directory\": \"lib\", \"files\": $N_LIB, \"digest\": \"sha256:$D_LIB\" },"
  echo '    "productionFiles": {'
  n=$(awk 'END {print NR}' "$W/src.list"); i=0
  while IFS= read -r f; do
    i=$((i + 1)); sep=","; [ "$i" -eq "$n" ] && sep=""
    echo "      \"$f\": \"sha256:$(sha_file "$f")\"$sep"
  done < "$W/src.list"
  echo '    }'
  echo '  },'
  echo '  "contracts": {'
  i=0
  for c in $CONTRACTS; do
    i=$((i + 1)); sep=","; [ "$i" -eq 3 ] && sep=""
    rs=$(cat "$W/bytecode/$c.runtime.size"); is=$(cat "$W/bytecode/$c.init.size")
    eval "gc=\$G_COST_$c; gs=\$G_SIZE_$c; gf=\$G_FNS_$c"
    echo "    \"$c\": {"
    echo "      \"source\": \"src/$c.sol\","
    echo "      \"abi\": \"abi/$c.json\","
    echo "      \"abiSha256Compact\": \"$(sha_compact "$W/abi/$c.json")\","
    echo "      \"metadata\": \"docs/release/metadata/$c.json\","
    echo "      \"metadataSha256Compact\": \"$(sha_compact "$W/metadata/$c.json")\","
    echo "      \"creationCodeKeccak256\": \"$(cat "$W/bytecode/$c.init.keccak")\","
    echo "      \"creationCodeBytes\": $is,"
    echo "      \"runtimeCodeKeccak256\": \"$(cat "$W/bytecode/$c.runtime.keccak")\","
    echo "      \"runtimeCodeBytes\": $rs,"
    echo "      \"runtimeMarginBytes\": $((EIP170_RUNTIME_LIMIT - rs)),"
    echo "      \"initcodeMarginBytes\": $((EIP3860_INITCODE_LIMIT - is)),"
    echo "      \"measuredDeploymentSizeBytes\": $gs,"
    echo "      \"gasReportFunctions\": $gf"
    echo "    }$sep"
  done
  echo '  },'
  echo '  "bytecodeNote": "keccak256 of the compiler output without constructor arguments; runtime code is as emitted, with immutables still zero, so it differs from the code at a deployed address wherever an immutable is set. Compact sha256 is sha256 of the JSON with all spaces, tabs and newlines removed.",'
  echo '  "tests": {'
  echo '    "command": "forge test --offline --use '"$SOLC_SHORT"' --gas-report",'
  echo "    \"suites\": $T_SUITES,"
  echo "    \"passed\": $T_PASSED,"
  echo "    \"failed\": $T_FAILED,"
  echo "    \"skipped\": $T_SKIPPED,"
  echo "    \"fuzzTests\": $T_FUZZ,"
  echo "    \"fuzzRunsMin\": $T_FUZZ_MIN_RUNS,"
  echo "    \"invariantCampaigns\": $T_INV_SUITES,"
  echo "    \"invariants\": $T_INVARIANTS,"
  echo "    \"invariantRunsMin\": $T_INV_MIN_RUNS,"
  echo "    \"invariantCallsMin\": $T_INV_MIN_CALLS,"
  echo "    \"erc1271Tests\": $T_KW_ERC1271,"
  echo "    \"lineageTests\": $T_KW_LINEAGE,"
  echo "    \"capBoundTests\": $T_KW_CAPS,"
  echo "    \"antiCollusionTests\": $T_KW_COLLUSION,"
  echo '    "perSuite": "docs/release/tests/suites.tsv"'
  echo '  },'
  echo '  "coverage": {'
  echo '    "command": "forge coverage --offline --use '"$SOLC_SHORT"' --report lcov",'
  echo '    "gate": "strictly more than '$COVERAGE_THRESHOLD'% of lines AND of branches, per production file and combined; zero denominators rejected",'
  echo '    "raw": "docs/release/coverage/production.lcov",'
  echo '    "files": {'
  n=$(awk 'END {print NR}' "$W/coverage/summary.tsv"); i=0
  while IFS='	' read -r f lf lh bf bh ff fh; do
    i=$((i + 1)); sep=","; [ "$i" -eq "$n" ] && sep=""
    echo "      \"$f\": { \"lines\": [$lh, $lf], \"branches\": [$bh, $bf], \"functions\": [$fh, $ff] }$sep"
  done < "$W/coverage/summary.tsv"
  echo '    },'
  echo "    \"combined\": { \"lines\": [$C_LH, $C_LF], \"branches\": [$C_BRH, $C_BRF], \"functions\": [$C_FNH, $C_FNF] },"
  echo '    "pairOrder": "[covered, instrumented]"'
  echo '  },'
  echo '  "gas": {'
  echo '    "report": "docs/gas-report.md",'
  echo '    "raw": "docs/release/gas/gas-report.txt",'
  echo '    "deterministic": "docs/release/gas/deterministic.tsv",'
  echo '    "deploymentGasSample": "docs/release/gas/deployment-gas.tsv",'
  echo '    "note": "deployment size and the set of measured functions are compared exactly; deployment gas within 0.1%; call statistics vary between runs and are re-measured by the check"'
  echo '  },'
  echo '  "audit": {'
  echo '    "kind": "internal reviews by the pipeline that wrote the code; not an independent audit",'
  echo '    "reports": {'
  n=$(echo $AUDIT_REPORTS | wc -w); i=0
  for f in $AUDIT_REPORTS; do
    i=$((i + 1)); sep=","; [ "$i" -eq "$n" ] && sep=""
    echo "      \"$f\": \"sha256:$(sha_file "$f")\"$sep"
  done
  echo '    },'
  echo '    "releaseReview": "docs/release/review.json (written by the release-review target; absent until it lands)"'
  echo '  },'
  echo '  "deployment": {'
  echo '    "status": "pending-child-launch",'
  echo '    "note": "nothing has been broadcast; addresses, transactions and verification are produced by the imd.fun Contracts Launcher child launch and are not known to this repository",'
  echo '    "order": ["ModelRegistry", "SecurityStaking", "AgentReputationAdapter"],'
  echo '    "contracts": {'
  echo '      "ModelRegistry": { "address": null, "transactionHash": null, "verification": "pending" },'
  echo '      "SecurityStaking": { "address": null, "transactionHash": null, "verification": "pending" },'
  echo '      "AgentReputationAdapter": { "address": null, "transactionHash": null, "verification": "pending" }'
  echo '    }'
  echo '  }'
  echo '}'
}

render_coverage_md() {
  cat <<EOF
# Coverage

Generated by \`script/release/generate.sh\` from an instrumented run of the full test suite.
Do not edit by hand: \`script/release/check.sh\` regenerates this file and fails if it differs.

- Command: \`forge coverage --offline --use $SOLC_SHORT --report lcov\`
- Compiler: solc $SOLC_VERSION (forge coverage disables the optimizer and \`viaIR\` for instrumentation)
- Production sources digest (\`src\`, $N_SRC files): \`sha256:$D_SRC\`
- Test sources digest (\`test\`, $N_TEST files): \`sha256:$D_TEST\`
- Raw evidence: \`docs/release/coverage/production.lcov\` (the \`src/**\` records of the tracefile, unmodified)
- Counts below are recomputed from the \`DA\`, \`BRDA\` and \`FNDA\` records, not copied from a summary.

Gate: strictly more than $COVERAGE_THRESHOLD% of lines **and** of branches, for every production
file and for the combined production scope. A missing record or a zero denominator fails the gate.

| Production file | Lines | Branches | Functions |
|---|---|---|---|
EOF
  while IFS='	' read -r f lf lh bf bh ff fh; do
    echo "| \`$f\` | $(pct "$lh" "$lf")% ($lh/$lf) | $(pct "$bh" "$bf")% ($bh/$bf) | $(pct "$fh" "$ff")% ($fh/$ff) |"
  done < "$W/coverage/summary.tsv"
  echo "| **Combined production scope** | **$(pct "$C_LH" "$C_LF")% ($C_LH/$C_LF)** | **$(pct "$C_BRH" "$C_BRF")% ($C_BRH/$C_BRF)** | **$(pct "$C_FNH" "$C_FNF")% ($C_FNH/$C_FNF)** |"
  cat <<EOF

The three deployable contracts are \`src/ModelRegistry.sol\`, \`src/SecurityStaking.sol\` and
\`src/AgentReputationAdapter.sol\`. \`src/interfaces/ModelHubSpec.sol\` and
\`src/staking/BountyPool.sol\` are internal libraries inlined into them and are gated on their own
line as well. The other files under \`src/interfaces\` are interfaces with no executable code; the
gate checks that every \`src\` file declaring a contract or a library was instrumented.

A branch is what forge instruments as one: an \`if\` without \`else\` contributes one branch record.

Not gated, reported for information (deployment script, not production code):

| File | Lines | Branches | Functions |
|---|---|---|---|
EOF
  while IFS='	' read -r f lf lh bf bh ff fh; do
    echo "| \`$f\` | $(pct "$lh" "$lf")% ($lh/$lf) | $(pct "$bh" "$bf")% ($bh/$bf) | $(pct "$fh" "$ff")% ($fh/$ff) |"
  done < "$W/coverage/other.tsv"
  cat <<EOF

Test run behind these numbers: $T_SUITES suites, $T_PASSED tests passed, $T_FAILED failed,
$T_SKIPPED skipped; $T_FUZZ fuzz tests (at least $T_FUZZ_MIN_RUNS runs each) and $T_INVARIANTS invariants in
$T_INV_SUITES campaigns (at least $T_INV_MIN_RUNS runs and $T_INV_MIN_CALLS calls each).
EOF
}

GAS_MARKER='<!-- BEGIN RAW FORGE GAS TABLES (call statistics vary between runs) -->'

render_gas_md() {
  cat <<EOF
# Gas report

Generated by \`script/release/generate.sh\` from a fresh run of the full test suite.
Do not edit by hand: \`script/release/check.sh\` re-measures and fails if this file is stale.

- Command: \`forge test --offline --use $SOLC_SHORT --gas-report\`
- Compiler: solc $SOLC_VERSION, optimizer $OPT_ENABLED ($OPT_RUNS runs), evm \`$EVM_VERSION\`, viaIR $VIA_IR, bytecodeHash \`$BYTECODE_HASH\`
- Production sources digest (\`src\`, $N_SRC files): \`sha256:$D_SRC\`
- Test sources digest (\`test\`, $N_TEST files): \`sha256:$D_TEST\`
- Run: $T_SUITES suites, $T_PASSED tests passed, $T_FAILED failed, $T_SKIPPED skipped

## Deployment and code size

| Contract | Deployment size (B) | Creation code (B) | Runtime code (B) | EIP-170 margin (B) |
|---|---|---|---|---|
EOF
  for c in $CONTRACTS; do
    rs=$(cat "$W/bytecode/$c.runtime.size"); is=$(cat "$W/bytecode/$c.init.size")
    eval "gc=\$G_COST_$c; gs=\$G_SIZE_$c"
    echo "| \`$c\` | $gs | $is | $rs | $((EIP170_RUNTIME_LIMIT - rs)) |"
  done
  cat <<EOF

Deployment size is what forge measured for the deployments made by the test suite (creation code
plus ABI-encoded constructor arguments). Creation and runtime code sizes are read from the
compiler output. The EIP-170 limit is $EIP170_RUNTIME_LIMIT bytes.

## Deployment and per-function gas

The tables below are forge's output with one kind of row left out: calls of a selector the
contract does not have. The tests that prove \`ModelRegistry\` and \`AgentReputationAdapter\` have
no owner, pause or setter call \`owner()\`, \`pause()\`, \`setTreasury(address)\` and the like on
them and expect the revert; forge lists such reverted calls by name under the contract called.
Every row below is a function of the contract's ABI (\`abi/*.json\`). Deployment size and the set of functions are
reproducible and are compared exactly by the check. Deployment cost depends on the constructor
arguments the tests use and moves by a few gas between runs; the check accepts it within 0.1%.
Min, avg, median, max and the call counts include the invariant campaigns, whose call sequences
differ from run to run, so those columns are a sample from the run that generated this file: the
check prints its own fresh figures instead of comparing them.

$GAS_MARKER

| Contract | Deployment gas (this sample) |
|---|---|
EOF
  for c in $CONTRACTS; do
    eval "gc=\$G_COST_$c"
    echo "| \`$c\` | $gc |"
  done
  cat <<EOF

\`\`\`text
EOF
  cat "$W/gas/gas-report.txt"
  echo '```'
}
