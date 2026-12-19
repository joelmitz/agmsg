#!/usr/bin/env bats
# Extract the run block from .github/workflows/fork-daily-rerun-2nd.yml and run
# it under bash -e with a stubbed gh. Never touches GitHub or real runners.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORKFLOW="$REPO_ROOT/.github/workflows/fork-daily-rerun-2nd.yml"
  export CASE_DIR="$BATS_TEST_TMPDIR"
  export FIX="$CASE_DIR/fix"
  mkdir -p "$FIX/ann" "$CASE_DIR/bin"
  export GH_LOG="$CASE_DIR/gh.log"
  : > "$GH_LOG"
  export PATH="$CASE_DIR/bin:$PATH"
  export REPO=o/r RUN_ID=88 ATTEMPT=2 RUN_URL=https://example.invalid/run/88
  export LATEST_RUN=$'schedule\t2\tcompleted\tfailure'
  NOT_ACQUIRED='The job was not acquired by Runner of type hosted even after multiple attempts'

  awk '
    $0 == "      - name: Re-run once if unacquired" { found = 1; next }
    /^      - name: / && found { exit }
    found && /^        run: \|$/ { body = 1; next }
    body && /^          / { print substr($0, 11); next }
    body && NF { exit }
  ' "$WORKFLOW" > "$CASE_DIR/rerun.sh"
  test -s "$CASE_DIR/rerun.sh"

  cat > "$CASE_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  "api repos/"*"/check-runs/"*)
    id="${2#*/check-runs/}"; id="${id%%/*}"
    if [ -e "$FIX/ann/$id.fail" ]; then
      exit 1
    fi
    cat "$FIX/ann/$id" 2>/dev/null || true ;;
  "api --paginate")
    cat "$FIX/jobs.json" ;;
  "api repos/"*"/actions/runs/"*)
    printf '%s\n' "$LATEST_RUN" ;;
  *)
    printf '%s\n' "$*" >> "$GH_LOG" ;;
esac
STUB
  chmod +x "$CASE_DIR/bin/gh"

  cat > "$FIX/jobs.json" <<'JSON'
{"jobs":[
 {"id":101,"name":"app typecheck","conclusion":"cancelled","runner_name":"","steps":[]},
 {"id":102,"name":"bats (macos-latest 2/6)","conclusion":"cancelled","runner_name":"","steps":[]},
 {"id":103,"name":"storage contract","conclusion":"success","runner_name":"GitHub Actions 1","steps":[{"name":"Set up job"}]}
]}
JSON
  cd "$REPO_ROOT"
}

@test "attempt 2 with unacquired jobs re-runs failed jobs once" {
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/101"
  run bash -e "$CASE_DIR/rerun.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$GH_LOG")" = "run rerun 88 -R o/r --failed" ]
  grep -Fq 'app typecheck' <<< "$output"
}

@test "attempt 2 with no unacquired jobs does not re-run" {
  printf '%s\n' 'The operation was canceled.' > "$FIX/ann/101"
  printf '%s\n' 'The operation was canceled.' > "$FIX/ann/102"
  run bash -e "$CASE_DIR/rerun.sh"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  grep -Fq 'nothing to re-run' <<< "$output"
}

@test "unacquired-jobs.sh failure aborts without re-running" {
  touch "$FIX/ann/101.fail"
  run bash -e "$CASE_DIR/rerun.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "does not re-run if latest attempt is already 3 or higher" {
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/101"
  LATEST_RUN=$'schedule\t3\tcompleted\tfailure' run bash -e "$CASE_DIR/rerun.sh"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  grep -Fq 'attempt=3' <<< "$output"
}

@test "does not re-run if target run is already in progress" {
  printf '%s\n' "$NOT_ACQUIRED" > "$FIX/ann/101"
  LATEST_RUN=$'schedule\t2\tin_progress\t' run bash -e "$CASE_DIR/rerun.sh"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  grep -Fq 'status=in_progress' <<< "$output"
}

@test "fork-daily-rerun-2nd workflow conditions, concurrency, and 30-minute wait" {
  grep -q 'workflows: \[tests\]' "$WORKFLOW"
  grep -q "github.event.workflow_run.event == 'schedule' && github.event.workflow_run.conclusion == 'failure' && github.event.workflow_run.run_attempt == 2" "$WORKFLOW"
  grep -q 'group: fork-daily-rerun-2nd-\${{ github.event.workflow_run.id }}' "$WORKFLOW"
  grep -q 'cancel-in-progress: false' "$WORKFLOW"
  grep -q '^      contents: read$' "$WORKFLOW"
  grep -q '^      actions: write$' "$WORKFLOW"
  grep -q 'run: sleep 1800' "$WORKFLOW"
  grep -q 'bash .github/scripts/unacquired-jobs.sh' "$WORKFLOW"
}
