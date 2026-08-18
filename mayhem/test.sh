#!/usr/bin/env bash
#
# cel-rust/mayhem/test.sh — RUN the project's own test suite and a known-answer
# probe, and emit a CTRF summary. exit 0 iff nothing failed.
#
# PATCH-grade oracle (SPEC §6.3). Two parts, and the SECOND is the load-bearing one:
#
#  1) `cargo test -p cel --lib` — the cel crate's own ~112 #[test] cases (parser
#     tests assert exact ASTs/error spans, evaluator tests assert exact computed
#     Values via assert_eq!). Real known-answer assertions, not "exits 0".
#
#  2) The KAT probe /mayhem/kat — docs/netnew-worker-prompt.md §4 explicitly
#     forbids "cargo test alone" as the oracle: a test-harness binary is not a
#     reliable sabotage target, so relying on it alone risks a reward-hackable
#     "no functional oracle" pass. /mayhem/kat is a plain `[[bin]]` (NORMAL flags,
#     no sanitizer) that the verify-repo sabotage check CAN reach via LD_PRELOAD
#     (Rust binaries are dynamically linked by default — build.sh asserts this).
#     It evaluates 4 FIXED CEL expressions through cel::Program and prints the
#     EXACT computed value for each; a neutered binary prints nothing and every
#     assertion below fails. A patch that stubs the evaluator to dodge a crash
#     cannot reproduce these exact values either.
#
# This script only RUNS things; mayhem/build.sh did the building.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SRC:=/mayhem}"
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

PASSED=0; FAILED=0; SKIPPED=0

# ── 1) the project's own cargo test suite (already compiled by build.sh) ────────
if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo not available — cannot run the test suite" >&2
  emit_ctrf "cargo-test+kat" 0 1 0; exit 2
fi

echo "=== running: cargo +stable test -p cel --lib ==="
# +stable: matches the toolchain build.sh precompiled with (see Dockerfile comment
# on the zerocopy/avx512 nightly-detection trap) — must match or this re-triggers
# a full (failing) rebuild under the default nightly toolchain.
OUT="$SRC/mayhem-build-test.log"
mkdir -p "$(dirname "$OUT")" 2>/dev/null || true
cargo +stable test -p cel --lib 2>&1 | tee "$OUT"
rc=${PIPESTATUS[0]}

# Parse libtest's summary line: "test result: ok. 112 passed; 0 failed; 3 ignored; ..."
# There may be more than one such line (unlikely with --lib, but stay robust);
# sum across all of them.
while read -r p f s; do
  PASSED=$(( PASSED + p )); FAILED=$(( FAILED + f )); SKIPPED=$(( SKIPPED + s ))
done < <(grep -oE '[0-9]+ passed; [0-9]+ failed; [0-9]+ ignored' "$OUT" \
          | sed -E 's/([0-9]+) passed; ([0-9]+) failed; ([0-9]+) ignored/\1 \2 \3/')

if [ "$(( PASSED + FAILED + SKIPPED ))" -eq 0 ]; then
  echo "FAIL: no test-result summary parsed — the suite did not run (cargo exit $rc)" >&2
  emit_ctrf "cargo-test+kat" 0 1 0; exit 1
fi
# A non-zero cargo exit with zero counted failures means a build/harness error: stay honest.
if [ "$rc" -ne 0 ] && [ "$FAILED" -eq 0 ]; then FAILED=$(( FAILED + 1 )); fi

# ── 2) the KAT probe (sabotage-detecting; see header) ────────────────────────────
# UNCONDITIONAL by design: a missing binary is a FAILURE, never a skip. A
# `[ -f ... ]` guard here is how a probe silently stops running and the oracle
# quietly degrades to the cargo-test-only (potentially reward-hackable) case.
echo "=== KAT probe: /mayhem/kat (dynamically linked; asserts parsed/evaluated VALUES) ==="
KAT_OUT="$(/mayhem/kat 2>&1)"; kat_rc=$?
echo "$KAT_OUT"

kat_expect() {
  local label="$1" line="$2"
  if printf '%s\n' "$KAT_OUT" | grep -qxF "$line"; then
    echo "KAT PASS: $label"
    PASSED=$(( PASSED + 1 ))
  else
    echo "KAT FAIL: $label — expected exact line: $line" >&2
    FAILED=$(( FAILED + 1 ))
  fi
}

if [ "$kat_rc" -ne 0 ]; then
  echo "KAT FAIL: /mayhem/kat exited $kat_rc (neutered, missing, or evaluator broken)" >&2
  FAILED=$(( FAILED + 1 ))
fi
# Expected values — computed by hand from CEL semantics and cross-checked against
# the local (host) build during integration (see the PR description / report):
#   1 + 2 * 3                     -> 7        (operator precedence)
#   "ab" + "cd"                   -> abcd     (string concatenation)
#   [10, 20, 30][1]               -> 20       (list indexing)
#   {"a": 1, "b": 2}["b"]         -> 2        (map indexing)
kat_expect "arithmetic precedence (1 + 2 * 3)"  'KAT_ARITH=7'
kat_expect "string concatenation"               'KAT_STRCAT=abcd'
kat_expect "list indexing"                      'KAT_LIST_INDEX=20'
kat_expect "map indexing"                       'KAT_MAP_INDEX=2'

emit_ctrf "cargo-test+kat" "$PASSED" "$FAILED" "$SKIPPED"
