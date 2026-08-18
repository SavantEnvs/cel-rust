#!/usr/bin/env bash
#
# mayhem/build.sh — build cel-rust's two upstream cargo-fuzz targets as sanitized
# libFuzzer binaries (OSS-Fuzz Rust path: cargo-fuzz + ASan via RUSTFLAGS), plus
# this repo's KAT probe used by mayhem/test.sh.
#
# Targets produced (one Mayhemfile each):
#   /mayhem/program_compile — cel::Program::compile(&str)   (CEL grammar: parser+AST build)
#   /mayhem/value_binop     — cel::Value binary operators    (typed +,-,*,/,%,==,cmp)
#   /mayhem/kat             — dynamically-linked known-answer probe used by mayhem/test.sh
#
# Upstream ALREADY ships both fuzz targets (fuzz/fuzz_targets/*.rs, fuzz/Cargo.toml)
# on cargo-fuzz + libfuzzer-sys; we build them as-is via `cargo fuzz build --fuzz-dir
# fuzz` rather than adding a new mayhem/fuzz crate. Neither harness does file I/O —
# program_compile takes &str straight from the fuzzer; value_binop decodes an
# `arbitrary`-derived struct straight from the fuzzer's bytes.
#
# NOTE (Rust): rustc ignores $SANITIZER_FLAGS (those are clang/C++ flags meant for
# C/C++ harnesses, baked into the base image ENV) — this cargo-fuzz build's ASan
# comes from -Zsanitizer=address in RUSTFLAGS below, not from $SANITIZER_FLAGS.
#
# DWARF gate (SPEC §6.2 item 10): cargo-fuzz's ASan build links a precompiled
# `librustc-nightly_rt.asan.a` runtime (DWARF5) via --whole-archive, which lands
# FIRST in the binary's .debug_info — so plain rustc debuginfo flags alone can't
# fix the FIRST-CU check verify-repo runs (they only affect rustc's own codegen
# units, not the precompiled runtime archive). $RUST_DEBUG_FLAGS below therefore
# includes -Clinker=<dwarf3-anchor wrapper> (built in mayhem/Dockerfile), which
# prepends a hand-built DWARF3 compile-unit ahead of everything else so it is the
# first CU the linker emits. This is a first-CU-only, cosmetic fix — the rest of
# the binary (asan runtime + most rustc-emitted CUs) stays DWARF4/5; fuzzing and
# crash-finding are unaffected, only debug-info triage of the bulk of the binary.
#
# AIR-GAPPED CONTRACT (SPEC §6.5): the PATCH tier re-runs THIS script OFFLINE.
#   - This FIRST build (in CI, online) populates the cargo registry under
#     $CARGO_HOME=/opt/toolchains/rust/cargo (pinned by the Dockerfile ENV).
#   - The committed Cargo.lock (workspace root) + mayhem/kat/Cargo.lock pin exact
#     versions, so the offline re-run resolves the SAME versions from that cache
#     with no new network I/O. The rlenv runtime exports CARGO_NET_OFFLINE=true for
#     the re-run, so this script does NOT hard-code --offline (that would break
#     this first, online build).
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' — must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${MAYHEM_JOBS:=$(nproc)}"
# cargo-fuzz has no --jobs flag; cargo reads parallelism from CARGO_BUILD_JOBS.
export CARGO_BUILD_JOBS="$MAYHEM_JOBS"

cd "$SRC"

# upstream's own cargo-fuzz crate (NOT a new mayhem/fuzz — this repo already ships one).
FUZZ_DIR="fuzz"
TRIPLE="x86_64-unknown-linux-gnu"
FUZZ_TARGETS=(program_compile value_binop)

# DWARF<4 anchor (see header) + OSS-Fuzz Rust libFuzzer+ASan flags. --cfg fuzzing
# matches libfuzzer-sys; force-frame-pointers aids ASan backtraces. Scoped to the
# fuzz-build invocations only (the test suite + KAT probe below build with NORMAL,
# non-instrumented flags — SPEC §6.3: the oracle build is a functional oracle, not
# a triage artifact).
: "${RUST_DEBUG_FLAGS:=-Cdebuginfo=2 -Zdwarf-version=3 -Clinker=/opt/mayhem-dwarf3-anchor/cc-wrapper.sh}"
FUZZ_RUSTFLAGS="--cfg fuzzing -Zsanitizer=address -Cforce-frame-pointers ${RUST_DEBUG_FLAGS}"

echo "=== cargo fuzz build (image nightly, ASan via RUSTFLAGS, DWARF3 anchor) ==="
echo "RUSTFLAGS=$FUZZ_RUSTFLAGS"
echo "targets: ${FUZZ_TARGETS[*]}"

for t in "${FUZZ_TARGETS[@]}"; do
  echo "--- building fuzz target: $t ---"
  RUSTFLAGS="$FUZZ_RUSTFLAGS" cargo fuzz build --fuzz-dir "$FUZZ_DIR" -O --debug-assertions "$t"
  # NB: fuzz/ is a member of the ROOT workspace (upstream's own Cargo.toml lists
  # it alongside cel/ and example/), so cargo-fuzz builds into the WORKSPACE'S
  # shared target dir ($SRC/target/...), NOT a fuzz-local $FUZZ_DIR/target/ (that
  # layout only applies when fuzz/ has its own isolated [workspace]).
  bin="$SRC/target/$TRIPLE/release/$t"
  [ -x "$bin" ] || { echo "ERROR: expected fuzz binary not found at $bin" >&2; exit 1; }
  cp "$bin" "/mayhem/$t"
  echo "built /mayhem/$t"
done

# ── the project's own test suite (NORMAL flags — a clean, non-sanitized build; ──
#    mayhem/test.sh only RUNS it). cel/ ships ~112 #[test] cases asserting real
#    parsed/evaluated values (see cel/src/**). --no-run: compile only, don't run.
echo "=== precompiling: cargo +stable test -p cel --lib --no-run (project's NORMAL flags) ==="
# +stable: see the Dockerfile's rustup-toolchain-install comment (zerocopy/avx512
# nightly-detection trap) — the oracle path builds on stable, not the pinned nightly.
cargo +stable test -p cel --lib --no-run 2>&1 | tail -20

# ── the KAT probe used by mayhem/test.sh (NORMAL flags — a functional oracle, ───
#    not a triage artifact; see mayhem/kat/Cargo.toml + src/main.rs for why this
#    is a SEPARATE binary rather than relying on `cargo test` alone). mayhem/kat
#    is its OWN cargo workspace (empty [workspace] in its Cargo.toml) so building
#    it never touches the upstream root workspace/Cargo.toml.
echo "=== building /mayhem/kat (KAT probe) ==="
( cd mayhem/kat && cargo +stable build --release )
cp mayhem/kat/target/release/kat /mayhem/kat

# Rust binaries are dynamically linked against glibc by DEFAULT on this target —
# unlike Go, which statically links everything — but assert it explicitly so a
# toolchain/target change can't silently turn the probe static and defeat the
# verify-repo sabotage check (LD_PRELOAD can only neuter a dynamically linked exe).
if ! file /mayhem/kat | grep -q 'dynamically linked'; then
  echo "FATAL: /mayhem/kat is not dynamically linked — the sabotage check could not" >&2
  echo "       neuter it, which would make mayhem/test.sh a reward-hackable oracle." >&2
  file /mayhem/kat >&2
  exit 1
fi
echo "built /mayhem/kat (dynamically linked)"

echo "build.sh complete:"
ls -la /mayhem/program_compile /mayhem/value_binop /mayhem/kat
