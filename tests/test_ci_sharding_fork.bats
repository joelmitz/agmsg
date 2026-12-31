#!/usr/bin/env bats
#
# fork 専用: 上流の取り込みで失われやすい、fork の CI の設定を確かめる。全テストファイルが
# ちょうど 1 回ずつ割り当てられることは、test_ci_sharding.bats が同じ重み表で確かめる。

setup() {
  load 'test_helper'
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORKFLOW="$REPO_ROOT/.github/workflows/tests.yml"
  LINUX_TABLE=".github/scripts/bats-file-seconds.tsv"
  MAC_TABLE=".github/scripts/bats-file-seconds-macos.tsv"
}

@test "fork CI: the shard job and the coverage check use the upstream weight tables" {
  [ -f "$REPO_ROOT/$LINUX_TABLE" ]
  [ -f "$REPO_ROOT/$MAC_TABLE" ]
  grep -Fq "SHARD_TESTS_SECONDS_TABLE: \${{ matrix.os == 'macos-latest' && '$MAC_TABLE' || '$LINUX_TABLE' }}" "$WORKFLOW"
  grep -Fq "export SHARD_TESTS_SECONDS_TABLE=$LINUX_TABLE" "$WORKFLOW"
  grep -Fq "SHARD_TESTS_SECONDS_TABLE=$MAC_TABLE" "$WORKFLOW"
  # shard の job に別の表を重ねて渡さない（YAML の重複キーは後の値だけが効く）。
  [ "$(grep -c '^ *SHARD_TESTS_SECONDS_TABLE: ' "$WORKFLOW")" -eq 1 ]
}

@test "fork CI: the Ubuntu jobs that run the lock code stay on ubuntu-24.04 and the bats shard cap stays at 45 minutes" {
  local job
  for job in node-unit age-v1-contract; do
    sed -n "/^  $job:\$/,/^    steps:\$/p" "$WORKFLOW" | grep -Fxq '    runs-on: ubuntu-24.04'
  done
  [ "$(grep -Fc "runs-on: \${{ matrix.os == 'ubuntu-latest' && 'ubuntu-24.04' || " "$WORKFLOW")" -eq 2 ]
  sed -n '/^  bats-shard:$/,/^    steps:$/p' "$WORKFLOW" | grep -Fxq '    timeout-minutes: 45'
}
