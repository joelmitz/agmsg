#!/usr/bin/env bats
#
# fork 専用: CI が実際に使う重み表と shard 数を workflow から読み、全テストファイルが
# ちょうど 1 回ずつ割り当てられることを確かめる。

setup() {
  load 'test_helper'
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORKFLOW="$REPO_ROOT/.github/workflows/tests.yml"
  SHARD="$REPO_ROOT/.github/scripts/shard-tests.sh"
  TABLE=".github/scripts/bats-file-seconds.fork.tsv"
}

matrix_total() {
  sed -n "s/^ *- { os: $1, total: \([0-9]*\) }\$/\1/p" "$WORKFLOW"
}

@test "fork CI: the shard job and the coverage check both use the fork weight table" {
  [ -f "$REPO_ROOT/$TABLE" ]
  run sed -n 's/^ *SHARD_TESTS_SECONDS_TABLE: *//p' "$WORKFLOW"
  [ "$status" -eq 0 ]
  [ "$output" = "$TABLE"$'\n'"$TABLE" ]
}

@test "fork CI: with the workflow's shard totals and table, every test file runs exactly once" {
  local linux mac total shard
  linux="$(matrix_total ubuntu-latest)"
  mac="$(matrix_total macos-latest)"
  [ -n "$linux" ] && [ -n "$mac" ]
  grep -Fq "SHARD_TOTALS: '$linux $mac'" "$WORKFLOW"
  cd "$REPO_ROOT"
  find tests -maxdepth 1 -name '*.bats' | LC_ALL=C sort >"$BATS_TEST_TMPDIR/all"
  for total in "$linux" "$mac"; do
    : >"$BATS_TEST_TMPDIR/assigned"
    for shard in $(seq 1 "$total"); do
      SHARD_TESTS_SECONDS_TABLE="$TABLE" bash "$SHARD" "$shard" "$total" >>"$BATS_TEST_TMPDIR/assigned"
    done
    LC_ALL=C sort "$BATS_TEST_TMPDIR/assigned" | diff "$BATS_TEST_TMPDIR/all" -
  done
}

@test "fork CI: every row of the fork weight table is a file name and a positive integer" {
  run awk -F'\t' '!/^#/ && !(NF == 2 && $1 ~ /^test_.*\.bats$/ && $2 ~ /^[1-9][0-9]*$/)' "$REPO_ROOT/$TABLE"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
