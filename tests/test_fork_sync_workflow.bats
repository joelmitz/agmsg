#!/usr/bin/env bats
# ワークフロー本文の run ブロックを抽出し、Actions と同じ bash -e で実行する。
# gh は全てダミーで、GitHub や agmsg に接続しない。

setup() {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/sync-upstream.yml"
  export CASE_DIR="$BATS_TEST_TMPDIR"
  export PATH="$CASE_DIR:$PATH"
  export GITHUB_REPOSITORY=joelmitz/agmsg GITHUB_SERVER_URL=https://github.com GITHUB_RUN_ID=123
  export GITHUB_OUTPUT="$CASE_DIR/step-output"
  export SYNC_STATUS= VERIFY_STATUS= MISSING= TAGS_OUTCOME=skipped RELEASES_OUTCOME=skipped
  export POST_MODE=ok COMPARE_MODE=ok ISSUE_MODE=new
  extract() {
    awk -v step="$1" '
      $0 == "      - name: " step { found = 1; next }
      /^      - name: / && found { exit }
      found && /^        run: \|$/ { body = 1; next }
      body && /^          / { print substr($0, 11); next }
      body && NF { exit }
    ' "$workflow" > "$CASE_DIR/$2"
    test -s "$CASE_DIR/$2"
  }
  extract 'Sync main from upstream' sync
  extract 'Verify main is in sync with upstream' verify
  extract 'Open an issue on failure' issue

  cat > "$CASE_DIR/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  'api -X')
    [[ "$3 $4 $5 $6" == 'POST repos/joelmitz/agmsg/merge-upstream -f branch=main' ]] || exit 90
    case "$POST_MODE" in
      ok) echo '{"merge_type":"none","message":"This branch is not behind the upstream"}' ;;
      transport) echo 'connection failed' >&2; exit 7 ;;
      *) printf 'gh: diagnostic (HTTP %s)\n%s\n' "$POST_MODE" 'unexpected API content' >&2; exit 1 ;;
    esac ;;
  'api repos/joelmitz/agmsg/compare/main...fujibee:agmsg:main')
    case "$COMPARE_MODE" in
      fail) echo 'comparison unavailable' >&2; exit 17 ;;
      invalid) printf '{"ahead_by":"5","behind_by":2}\n' ;;
      behind) printf '{"ahead_by":5,"behind_by":2}\n' ;;
      ok) printf '{"ahead_by":0,"behind_by":2}\n' ;;
    esac ;;
  'issue list')
    if [[ "$ISSUE_MODE" == existing ]]; then printf '70\n'; fi ;;
  'issue create'|'issue comment')
    printf '%s\n' "$2" > "$CASE_DIR/issue-operation"
    while (( $# > 0 )); do
      if [[ "$1" == --body ]]; then printf '%s\n' "$2" > "$CASE_DIR/issue-body"; exit; fi
      shift
    done
    exit 90 ;;
  *) exit 90 ;;
esac
GH
  chmod +x "$CASE_DIR/gh"
}

@test "merge_type=none の成功と HTTP コードなしの終了7を bash -e 下で区別する" {
  run bash -e "$CASE_DIR/sync"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = 'sync_status=ok' ]
  : > "$GITHUB_OUTPUT"
  export POST_MODE=transport
  run bash -e "$CASE_DIR/sync"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = 'sync_status=no-http-code' ]
  grep -Fq 'merge-upstream rc=7' <<< "$output"
  grep -Fq '::error::merge-upstream failed (no-http-code)' <<< "$output"
}

@test "HTTP 409/401/403/422/404 とその他を固定の値に分類する" {
  for code in 409 401 403 422 404 500; do
    : > "$GITHUB_OUTPUT"
    export POST_MODE="$code"
    expected="http-$code"
    if [[ "$code" == 500 ]]; then expected=http-other; fi
    run bash -e "$CASE_DIR/sync"
    [ "$status" -eq 0 ]
    [ "$(cat "$GITHUB_OUTPUT")" = "sync_status=$expected" ]
    grep -Fq "::error::merge-upstream failed ($expected)" <<< "$output"
  done
}

@test "Verify は POST 成功後の遅れと同期済みを区別する" {
  run bash -e "$CASE_DIR/sync"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = 'sync_status=ok' ]
  : > "$GITHUB_OUTPUT"
  export COMPARE_MODE=behind
  run bash -e "$CASE_DIR/verify"
  [ "$status" -eq 1 ]
  [ "$(cat "$GITHUB_OUTPUT")" = $'missing=5\nverify_status=behind' ]
  : > "$GITHUB_OUTPUT"
  export COMPARE_MODE=ok
  run bash -e "$CASE_DIR/verify"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = $'missing=0\nverify_status=in-sync' ]
}

@test "Verify は照会失敗・不正な count で非ゼロ終了する前に query-failed を残す" {
  for mode in fail invalid; do
    : > "$GITHUB_OUTPUT"
    export COMPARE_MODE="$mode"
    run bash -e "$CASE_DIR/verify"
    [ "$status" -eq 1 ]
    [ "$(cat "$GITHUB_OUTPUT")" = 'verify_status=query-failed' ]
  done
}

@test "新規 Issue に 409 の競合と遅れを含め、既存への追記では POST 成功後の遅れも説明する" {
  export SYNC_STATUS=http-409 VERIFY_STATUS=behind MISSING=9
  run bash -e "$CASE_DIR/issue"
  [ "$status" -eq 0 ]
  [ "$(cat "$CASE_DIR/issue-operation")" = create ]
  grep -F 'Sync POST: http-409 → Verify: behind 9.' "$CASE_DIR/issue-body"
  grep -F 'Resolve the merge conflict in a PR.' "$CASE_DIR/issue-body"
  grep -F 'https://github.com/joelmitz/agmsg/actions/runs/123' "$CASE_DIR/issue-body"

  export ISSUE_MODE=existing SYNC_STATUS=ok MISSING=5
  run bash -e "$CASE_DIR/issue"
  [ "$status" -eq 0 ]
  [ "$(cat "$CASE_DIR/issue-operation")" = comment ]
  grep -F 'Sync POST: ok → Verify: behind 5.' "$CASE_DIR/issue-body"
  grep -F 'Cause unconfirmed. Check the run log.' "$CASE_DIR/issue-body"
}

@test "401/403 はトークン確認を案内し、422 と通信エラーは原因未特定とする" {
  export VERIFY_STATUS=query-failed
  for SYNC_STATUS in http-401 http-403 http-422 no-http-code; do
    export SYNC_STATUS
    run bash -e "$CASE_DIR/issue"
    [ "$status" -eq 0 ]
    grep -F "Sync POST: $SYNC_STATUS → Verify: query-failed." "$CASE_DIR/issue-body"
    case "$SYNC_STATUS" in
      http-401|http-403) grep -F 'Check the expiry and permissions of SYNC_UPSTREAM_TOKEN.' "$CASE_DIR/issue-body" ;;
      *) grep -F 'Cause unconfirmed. Check the run log.' "$CASE_DIR/issue-body" ;;
    esac
  done
}

@test "Verify 同期済みの後ではタグまたは Release の失敗段階を示す" {
  export SYNC_STATUS=ok VERIFY_STATUS=in-sync MISSING=0 TAGS_OUTCOME=failure
  run bash -e "$CASE_DIR/issue"
  [ "$status" -eq 0 ]
  grep -F 'Sync POST: ok → Verify: in-sync.' "$CASE_DIR/issue-body"
  grep -F 'Stage: tag sync failed.' "$CASE_DIR/issue-body"
  run grep -F 'Stage: release sync failed.' "$CASE_DIR/issue-body"
  [ "$status" -eq 1 ]
  export TAGS_OUTCOME=success RELEASES_OUTCOME=failure
  run bash -e "$CASE_DIR/issue"
  [ "$status" -eq 0 ]
  grep -F 'Stage: release sync failed.' "$CASE_DIR/issue-body"
  run grep -F 'Stage: tag sync failed.' "$CASE_DIR/issue-body"
  [ "$status" -eq 1 ]
}

@test "Issue 本文に許可リスト外の値や不正な count を渡さない" {
  export SYNC_STATUS='unexpected-output' VERIFY_STATUS=behind MISSING='unexpected-count'
  run bash -e "$CASE_DIR/issue"
  [ "$status" -eq 0 ]
  grep -F 'Sync POST: unavailable → Verify: behind.' "$CASE_DIR/issue-body"
  run grep -F 'unexpected-' "$CASE_DIR/issue-body"
  [ "$status" -eq 1 ]
}
