#!/usr/bin/env bash
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT"

echo "[check] 1/4 rustfmt --check (changed .rs files only)"
CHANGED_RS_FILES=()
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  while IFS= read -r -d '' f; do
    if [ -f "$f" ]; then
      CHANGED_RS_FILES+=("$f")
    fi
  done < <(
    {
      if git rev-parse --verify HEAD >/dev/null 2>&1; then
        git diff --name-only -z HEAD -- '*.rs'
      else
        git diff --name-only -z -- '*.rs'
      fi
      git diff --cached --name-only -z -- '*.rs'
      git ls-files --others --exclude-standard -z -- '*.rs'
    } | LC_ALL=C sort -zu
  )
fi
if [ "${#CHANGED_RS_FILES[@]}" -gt 0 ]; then
  rustfmt --edition 2024 --check "${CHANGED_RS_FILES[@]}"
else
  echo "  (no changed .rs files, skipped)"
fi

if [ "$(uname -s)" = "Linux" ]; then
  echo "[check] 2/4 cargo check (kernel bins + tests on Linux)"
  cargo check --locked --manifest-path kernel/Cargo.toml --bins --tests
else
  echo "[check] 2/4 cargo check (kernel lib + macOS runtime bins)"
  cargo check --locked --manifest-path kernel/Cargo.toml --lib \
    --bin loop-engine --bin loop-mcp --bin loop-supervisor \
    --bin loop-job --bin loop-ask --bin loop-source-audit
fi

echo "[check] 3/4 loop-source-audit --check-project"
cargo run --quiet --locked --manifest-path kernel/Cargo.toml --bin loop-source-audit -- --check-project

if [ "$(uname -s)" = "Linux" ]; then
  echo "[check] 4/4 cargo test --lib (kernel full unit tests on Linux)"
  env -u LOOP_ENGINE_DB -u LOOP_MEMORY_DIR -u LOOP_CAPSULES_DIR -u LOOP_CRUISE_DIR -u LOOP_ROUTING_POLICY_DIR \
    cargo test --locked --manifest-path kernel/Cargo.toml --lib
else
  echo "[check] 4/4 cargo test --lib (kernel unit tests on macOS, skipping 4 Linux-only/private-var tests)"
  env -u LOOP_ENGINE_DB -u LOOP_MEMORY_DIR -u LOOP_CAPSULES_DIR -u LOOP_CRUISE_DIR -u LOOP_ROUTING_POLICY_DIR \
    cargo test --locked --manifest-path kernel/Cargo.toml --lib -- \
    --skip authority_store::writer_lock_regression::closed_store_releases_writer_lock_while_unrelated_child_keeps_inherited_fd \
    --skip host_executor::tests::all_34_command_vectors_match_retired_python \
    --skip runtime_config::native::tests::existing_link_parent_precedes_lexical_parent_and_missing_suffix \
    --skip runtime_config::native::tests::finite_long_link_chains_resolve_and_cycles_remain_nonstrict
fi

echo "[check] ALL PASSED"
