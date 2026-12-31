#!/usr/bin/env bats
#
# fork 専用: GitHub の fork から入れたとき、Duet と dots が同じ commit から入れ直して復元できること、
# 更新と修復の案内が npm に戻らないこと、上流と npm から入れたときの動きが変わらないこと。
#
# 実際の install.sh を使い捨ての HOME で動かす。fork は手元の git repo で、使い捨ての HOME の git 設定が
# GitHub の URL をそこへ向ける。書かれた行は、URL も含めて書かれたまま実行する。

load test_helper

FORK_REPO=someone/agmsg

setup_file() {
  export FIX="$BATS_FILE_TMPDIR/fork" REPO_ROOT
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  mkdir -p "$FIX"
  cp -R "$REPO_ROOT/install.sh" "$REPO_ROOT/uninstall.sh" "$REPO_ROOT/VERSION" "$REPO_ROOT/CHANGELOG.md" \
    "$REPO_ROOT/openai.yaml" "$REPO_ROOT/scripts" "$REPO_ROOT/plugins" "$FIX/"
  _g() { git -C "$FIX" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false -c core.autocrlf=false "$@"; }
  _g init -q
  _g checkout -q -b main
  _g add -A
  GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z' _g commit -q -m a
  _g tag "v$(cat "$REPO_ROOT/VERSION")"
  export COMMIT_A COMMIT_B
  COMMIT_A="$(_g rev-parse HEAD)"
  printf '\n<!-- b -->\n' >> "$FIX/CHANGELOG.md"
  GIT_AUTHOR_DATE='2026-01-02T00:00:00Z' GIT_COMMITTER_DATE='2026-01-02T00:00:00Z' _g commit -q -a -m b
  COMMIT_B="$(_g rev-parse HEAD)"
}

setup() {
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/home" "$T/mnt" "$T/bin" "$T/tmp" "$T/lib"
  export HOME="$T/home" TMPDIR="$T/tmp"
  # 控えと復元スクリプトは必ず使い捨ての場所に置く。実機の Duet の環境では、既定の場所が本物の控えになる。
  export AGMSG_DUET_BACKUP_BASE="$T/mnt/backup" AGMSG_DUET_SETUP_PATH="$T/mnt/agmsg-setup.sh"
  unset AGMSG_DUET_BACKUP_ROOT AGMSG_HOME AGMSG_INSTALL_HOME AGMSG_BIN_DIR CODEX_HOME CLAUDE_CODE_REMOTE CLAUDE_CODE_SESSION_ID
  unset AGMSG_STORAGE_PATH AGMSG_CONFIG AGMSG_STORAGE_DRIVER SKILL_DIR
  export AGMSG_AGENT_PID="" AGMSG_PLUGIN_DIRS=""
  SK="$HOME/.agents/skills/agmsg"
  # npx と npm は、呼ばれたら記録して失敗する。
  local n
  for n in npx npm; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 1\n' "$n" "$T/npm-calls" > "$T/bin/$n"
    chmod +x "$T/bin/$n"
  done
  export PATH="$T/bin:$PATH"
  _serve "$FIX"
}

teardown() {
  local h
  for h in "$T/home" "$T"/home-*; do
    [ -f "$h/.agents/skills/agmsg/scripts/agmsg" ] || continue
    HOME="$h" bash "$h/.agents/skills/agmsg/scripts/agmsg" daemon stop >/dev/null 2>&1 || true
  done
}

# <home>（既定は今の HOME）の git が、fork の URL を <dir> から取るようにする
_serve() {   # <dir> [home]
  HOME="${2:-$HOME}" git config --global --replace-all "url.file://$1.insteadOf" "https://github.com/$FORK_REPO"
}

_checkout() {   # <commit> <dir> [origin url]
  git clone -q "file://$FIX" "$2"
  git -C "$2" -c advice.detachedHead=false checkout -q "$1"
  git -C "$2" config remote.origin.url "${3:-https://github.com/$FORK_REPO.git}"
}

_no_npm() {   # <text>
  if grep -qE 'npx|npm install|agmsg@latest' <<<"$1"; then echo "npm に戻る案内がある" >&2; grep -nE 'npx|agmsg@latest' <<<"$1" >&2; return 1; fi
  [ ! -e "$T/npm-calls" ]
}

_rc2_setup() {
  cat > "$AGMSG_DUET_SETUP_PATH" <<'SH'
#!/bin/bash
echo "agmsg setup: installing agmsg 1.11.0-rc.2 and restoring this agent from /mnt/project-files"
if npx -y agmsg@1.11.0-rc.2 install --terminal claude-code-remote --locator 0123456789abcdef; then exit 0; fi
[ "${1:-}" = --turn ] && exit 1
exit 0
SH
}

_duet_backup() {   # <key>
  mkdir -p "$SK/run/device"
  printf '%s\n' "$1" > "$SK/run/device/age.key"
  SKILL_DIR="$SK" bash "$SK/scripts/drivers/terminals/claude-code-remote/autobackup.sh" backup
}

_tree_sum() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 cksum); }

@test "fork source: a GitHub remote is read in every form, with credentials dropped; anything else is not a fork record" {
  source "$REPO_ROOT/scripts/lib/install-source.sh"
  local u
  for u in https://github.com/o/r https://github.com/o/r.git https://github.com/o/r/ https://user:tok3n@github.com/o/r.git \
           git@github.com:o/r.git ssh://git@github.com/o/r.git ssh://git@ssh.github.com:443/o/r.git http://GitHub.com/o/r; do
    run agmsg_source_github_repo "$u"
    [ "$status" -eq 0 ] || { echo "$u"; return 1; }
    [ "$output" = o/r ] || { echo "$u -> $output"; return 1; }
  done
  for u in '' /srv/agmsg ../agmsg C:/src/agmsg https://example.com/o/r https://github.com.example.com/o/r https://github.com/o \
           https://github.com/o/r/tree 'https://github.com/o/r;id' 'https://github.com/o/$(id)' https://github.com/../r https://github.com/-o/r alias:o/r; do
    run agmsg_source_github_repo "$u"
    [ "$status" -ne 0 ] || { echo "accepted: $u -> $output"; return 1; }
  done
}

@test "fork source: an install from the fork records the repository and the 40-character commit; upstream and packaged installs record nothing" {
  _checkout "$COMMIT_A" "$T/a" "https://user:tok3n@github.com/$FORK_REPO.git"
  run bash "$T/a/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fxq "repo=$FORK_REPO" "$SK/SOURCE"
  grep -Fxq "commit=$COMMIT_A" "$SK/SOURCE"
  [ "${#COMMIT_A}" -eq 40 ]
  grep -Fxq "release=$(cat "$REPO_ROOT/VERSION")" "$SK/SOURCE"
  refute grep -rFq tok3n "$SK/SOURCE"
  grep -Fq "source: https://github.com/$FORK_REPO commit $COMMIT_A" <<<"$output"
  # git の無い配布物（npm）で上書きすると、記録は消える。
  mkdir "$T/pkg"; cp -R "$T/a/." "$T/pkg/"; mv "$T/pkg/.git" "$T/pkg-git"
  run bash "$T/pkg/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ ! -e "$SK/SOURCE" ]
  # 上流の checkout も記録しない。
  _checkout "$COMMIT_A" "$T/up" https://github.com/fujibee/agmsg.git
  run bash "$T/up/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ ! -e "$SK/SOURCE" ]
  run bash "$SK/scripts/update-command.sh"
  [ "$output" = "npx -y agmsg@$(cat "$REPO_ROOT/VERSION") install --update" ]
}

@test "fork source: Duet's npm setup script (rc.2) becomes the fork form with the installed commit, and no text names npm" {
  _rc2_setup
  _checkout "$COMMIT_A" "$T/a"
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef
  run bash "$T/a/install.sh" --terminal claude-code-remote
  [ "$status" -eq 0 ]
  grep -Fq "setup script at $AGMSG_DUET_SETUP_PATH installs agmsg $FORK_REPO@$COMMIT_A" <<<"$output"
  bash -n "$AGMSG_DUET_SETUP_PATH"
  grep -Fq "( c=$COMMIT_A; " "$AGMSG_DUET_SETUP_PATH"
  grep -Fq "git clone -q https://github.com/$FORK_REPO " "$AGMSG_DUET_SETUP_PATH"
  _no_npm "$(cat "$AGMSG_DUET_SETUP_PATH")"
  run bash "$SK/scripts/host-setup.sh" my-agents duet
  grep -Fq "done: setup script at $AGMSG_DUET_SETUP_PATH installs agmsg $FORK_REPO@$COMMIT_A" <<<"$output"
  grep -Fq "( c=$COMMIT_A; " <<<"$output"
  _no_npm "$output"
}

@test "fork source: Duet's setup script follows a newer commit and is never moved back, by the fork or by npm" {
  local s="$AGMSG_DUET_SETUP_PATH" lib="$REPO_ROOT/scripts/lib/duet-backup.sh" rel
  rel="$(cat "$REPO_ROOT/VERSION")"
  _sd() {   # <dir> [commit time]
    mkdir -p "$1/run"; printf '0123456789abcdef\n' > "$1/run/duet-locator"
    [ -z "${2:-}" ] || printf 'repo=%s\ncommit=%s\ncommitted=%s\nrelease=%s\n' "$FORK_REPO" "$2" "$3" "$rel" > "$1/SOURCE"
  }
  _sd "$T/A/agmsg" "$COMMIT_A" 100; _sd "$T/B/agmsg" "$COMMIT_B" 200; _sd "$T/N/agmsg"
  _w() { bash -c '. "$1"; agmsg_duet_write_setup "$2" "$3"' _ "$lib" "$T/$1/agmsg" "$2"; }
  _w A latest; grep -Fq "( c=$COMMIT_A; " "$s"
  grep -Fq -- '--locator 0123456789abcdef' "$s"
  _w B latest; grep -Fq "( c=$COMMIT_B; " "$s"
  _w A latest; grep -Fq "( c=$COMMIT_B; " "$s"
  # npm の古い版、同じ版、版の分からないものは、fork の行を置き換えない。
  _w N 1.10.2;  grep -Fq "( c=$COMMIT_B; " "$s"
  _w N "$rel";  grep -Fq "( c=$COMMIT_B; " "$s"
  _w N latest;  grep -Fq "( c=$COMMIT_B; " "$s"
  # 持ち主が npm のより新しい版を入れたときは、そちらに変わる。
  _w N 99.0.0;  grep -Fq 'if npx -y agmsg@99.0.0 install' "$s"
  # npm のより新しい版のスクリプトは、fork の古い版では戻さない。
  _w B latest;  grep -Fq 'if npx -y agmsg@99.0.0 install' "$s"
}

@test "fork source: the generated Duet script, run in an empty home, brings back the same commit, terminal, locator and keys; an update moves it on" {
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef
  _checkout "$COMMIT_A" "$T/a"
  run bash "$T/a/install.sh" --terminal claude-code-remote
  [ "$status" -eq 0 ]
  _duet_backup key-of-duet
  local loc; loc="$(cat "$SK/run/duet-locator")"
  run bash "$SK/scripts/host-setup.sh" my-agents duet
  grep -Fq -- "--locator $loc" "$AGMSG_DUET_SETUP_PATH"
  # 環境が消えた: 空の HOME。導入元の clone も無い。
  rm -rf "$T/a"
  mkdir "$T/home-2"; _serve "$FIX" "$T/home-2"
  run env HOME="$T/home-2" bash "$AGMSG_DUET_SETUP_PATH" --turn
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q 'restored this machine from the backup' <<<"$output"
  local n="$T/home-2/.agents/skills/agmsg"
  grep -Fxq "commit=$COMMIT_A" "$n/SOURCE"
  grep -Fxq "repo=$FORK_REPO" "$n/SOURCE"
  [ "$(cat "$n/run/device/age.key")" = key-of-duet ]
  [ "$(cat "$n/run/duet-locator")" = "$loc" ]
  [ "$(head -n 1 "$n/run/install-terminal")" = claude-code-remote ]
  [ -z "$(ls -A "$TMPDIR" | grep '^tmp\.' || true)" ]
  # 更新すると、スクリプトは新しい commit を指す。古い commit のままの導入が触っても戻らない。
  _checkout "$COMMIT_B" "$T/b"
  run bash "$T/b/install.sh" --update --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fxq "commit=$COMMIT_B" "$SK/SOURCE"
  grep -Fq "( c=$COMMIT_B; " "$AGMSG_DUET_SETUP_PATH"
  run env HOME="$T/home-2" bash "$n/scripts/host-setup.sh" my-agents duet
  grep -Fq "( c=$COMMIT_B; " "$AGMSG_DUET_SETUP_PATH"
  _duet_backup key-after-update
  mkdir "$T/home-3"; _serve "$FIX" "$T/home-3"
  run env HOME="$T/home-3" bash "$AGMSG_DUET_SETUP_PATH" --turn
  [ "$status" -eq 0 ]
  grep -Fxq "commit=$COMMIT_B" "$T/home-3/.agents/skills/agmsg/SOURCE"
  [ "$(cat "$T/home-3/.agents/skills/agmsg/run/device/age.key")" = key-after-update ]
  [ ! -e "$T/npm-calls" ]
}

@test "fork source: a clone that fails, or a repository without the commit, installs nothing, never asks npm and leaves the backup as it was" {
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef
  _checkout "$COMMIT_A" "$T/a"
  run bash "$T/a/install.sh" --terminal claude-code-remote
  [ "$status" -eq 0 ]
  _duet_backup key-of-duet
  run bash "$SK/scripts/host-setup.sh" my-agents duet
  grep -Fq -- "--locator $(cat "$SK/run/duet-locator")" "$AGMSG_DUET_SETUP_PATH"
  local before; before="$(_tree_sum "$T/mnt")"
  git init -q "$T/other"
  git -C "$T/other" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m other
  local from h
  for from in "$T/nowhere" "$T/other"; do
    h="$T/home-${from##*/}"; mkdir "$h"; _serve "$from" "$h"
    run env HOME="$h" bash "$AGMSG_DUET_SETUP_PATH" --turn
    [ "$status" -eq 1 ]
    grep -Fq 'agmsg could not be installed and restored' <<<"$output"
    [ ! -e "$h/.agents" ]
    # 環境の Setup script としては、失敗しても環境の起動を止めない。
    run env HOME="$h" bash "$AGMSG_DUET_SETUP_PATH"
    [ "$status" -eq 0 ]
    [ "$(_tree_sum "$T/mnt")" = "$before" ]
  done
  [ ! -e "$T/npm-calls" ]
  # つながるようになった次の回で、同じ行が復元する。
  _serve "$FIX" "$T/home-nowhere"
  HOME="$T/home-nowhere" git config --global --unset-all "url.file://$T/nowhere.insteadOf"
  run env HOME="$T/home-nowhere" bash "$AGMSG_DUET_SETUP_PATH" --turn
  [ "$status" -eq 0 ]
  [ "$(cat "$T/home-nowhere/.agents/skills/agmsg/run/device/age.key")" = key-of-duet ]
}

# dots の指示の 2 番から、実行する 1 行を取り出す
_dots_line() { sed -n 's/^2\. .*run this one line: \(( c=.* )\) \. If it fails.*/\1/p' <<<"$1"; }
_wake() { bash "$HOME/.agents/skills/agmsg/scripts/dots-wake.sh" "$@"; }
_upload() {   # <backup の行>
  local p; p="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$1")"
  cp "$p" "$T/lib/"
  ID="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$1")"
}

@test "fork source: a Dot's instruction reinstalls the same commit in an empty home and restores its bundle; after an update the old commit is pointed out until it is replaced" {
  _checkout "$COMMIT_A" "$T/a"
  run bash "$T/a/install.sh" --terminal dots
  [ "$status" -eq 0 ]
  run _wake
  local loc; loc="$(sed -n 's/.*agmsg locator: \([0-9a-f]\{16\}\) (initializing).*/\1/p' <<<"$output")"
  [ -n "$loc" ]
  run _wake --locator-saved; _upload "$output"
  run _wake --uploaded "$ID"
  run _wake --locator-saved
  [ "$output" = ready ]
  run bash "$SK/scripts/host-setup.sh" my-agents dots
  [ "$status" -eq 0 ]
  _no_npm "$output"
  grep -Fq -- "--state <state> --source $COMMIT_A " <<<"$output"
  local line keys; line="$(_dots_line "$output")"
  grep -Fq "( c=$COMMIT_A; " <<<"$line"
  keys="$(cat "$SK/run/device/"* | cksum)"
  # 指示の commit が今の導入と同じなら、何も足さない。
  run _wake --locator "$loc" --state active --source "$COMMIT_A"
  [ "$output" = ready ]
  # 環境が消えた: 空の HOME で、指示の 2 番の行をそのまま実行し、控えを戻す。
  rm -rf "$T/a"
  mkdir "$T/home-dot"; _serve "$FIX" "$T/home-dot"
  run env HOME="$T/home-dot" bash -c "$line"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local n="$T/home-dot/.agents/skills/agmsg" pick
  grep -Fxq "commit=$COMMIT_A" "$n/SOURCE"
  [ "$(head -n 1 "$n/run/install-terminal")" = dots ]
  HOME="$T/home-dot" run _wake --locator "$loc" --state active --listing $(ls "$T/lib")
  pick="$(sed -n 's/^restore: download \([^ ]*\) from.*/\1/p' <<<"$output")"
  HOME="$T/home-dot" run _wake --locator "$loc" --state active --restore "$T/lib/$pick" --newest-confirmed
  [ "$status" -eq 0 ]
  grep -q '^restored generation 1' <<<"$output"
  [ "$(cat "$n/run/device/"* | cksum)" = "$keys" ]
  [ "$(cat "$n/run/dots/locator")" = "$loc" ]
  # 更新: 導入が指示の書き換えを案内し、古い commit のままの指示には毎回知らせる。
  _checkout "$COMMIT_B" "$T/b"
  run bash "$T/b/install.sh" --update --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fq "agent: this Dot now runs commit $COMMIT_B of https://github.com/$FORK_REPO." <<<"$output"
  _no_npm "$(grep 'agent:' <<<"$output")"
  run _wake --locator "$loc" --state active --source "$COMMIT_A"
  grep -q "^source: your scheduled-check instruction names commit $COMMIT_A, but this computer runs $COMMIT_B" <<<"$output"
  run _wake --locator "$loc" --state active --source "$COMMIT_B"
  refute grep -q '^source:' <<<"$output"
  run bash "$SK/scripts/host-setup.sh" my-agents dots
  grep -Fq "( c=$COMMIT_B; " <<<"$(_dots_line "$output")"
  # 取得に失敗した行は 0 以外で終わり、何も入れない。
  mkdir "$T/home-off"; _serve "$T/nowhere" "$T/home-off"
  local before; before="$(_tree_sum "$T/lib")"
  run env HOME="$T/home-off" bash -c "$line"
  [ "$status" -ne 0 ]
  [ ! -e "$T/home-off/.agents" ]
  [ "$(_tree_sum "$T/lib")" = "$before" ]
  [ ! -e "$T/npm-calls" ]
}

@test "fork source: every update and repair text of a fork install names the fork's commit, never npm; the shell and the daemon print the same line" {
  _checkout "$COMMIT_A" "$T/a"
  run bash "$T/a/install.sh" --cmd agmsg-side
  [ "$status" -eq 0 ]
  local s="$HOME/.agents/skills/agmsg-side" repair js
  run bash "$s/scripts/update-command.sh"
  [ "$status" -eq 0 ]; repair="$output"
  grep -Fq "( c=$COMMIT_A; " <<<"$repair"
  grep -Fq 'install.sh" --update --cmd agmsg-side </dev/null )' <<<"$repair"
  js="$(node --input-type=module -e "const m = await import('file://$s/scripts/daemon/status.mjs'); console.log(m.installUpdateCommand('$s'))")"
  [ "$js" = "$repair" ]
  run bash "$s/scripts/update-command.sh" --newer-only
  [ "$status" -eq 3 ]; [ -z "$output" ]
  run bash "$s/scripts/update-command.sh" --newest
  [ "$status" -eq 3 ]
  grep -Fq "came from https://github.com/$FORK_REPO (commit $COMMIT_A), not from npm" <<<"$output"
  _no_npm "$output"
  run bash "$s/scripts/agmsg" install
  [ "$status" -eq 2 ]
  grep -Fq "$repair" <<<"$output"
  _no_npm "$output"
  run bash -c '. "$1/scripts/lib/daemon-state.sh"; _AGMSG_DAEMON_ROOT="$1" AGMSGD_HEALTH=down AGMSGD_REASON="digest verification failed"; agmsg_daemon_recovery_text' _ "$s"
  grep -Fq "$repair" <<<"$output"
  _no_npm "$output"
  mkdir -p "$HOME/.codex"; printf '[sandbox_workspace_write]\nwritable_roots = ["/x"]\n' > "$HOME/.codex/config.toml"
  run bash -c '. "$1/scripts/lib/codex-config.sh"; . "$1/scripts/lib/state-root.sh"; agmsg_codex_writable_roots_notice "$1"' _ "$s"
  grep -Fq "run this line once: $repair" <<<"$output"
  _no_npm "$output"
  # 更新の途中の控えの知らせ（JSON）に入れても、同じ行が読み出せる。
  AGMSG_DOWN_NOTICE_ROOT="$s" bash -c '. "$1/scripts/lib/down-notice.sh"; down_notice_set state degraded why "$2"' _ "$s" "$repair"
  [ "$(node -p 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).recovery' "$s/run/down/state.json")" = "$repair" ]
  # 修復の行は、書かれたまま動く。
  rm -rf "$T/a"
  run bash -c "$repair"
  [ "$status" -eq 0 ]
  grep -Fxq "commit=$COMMIT_A" "$s/SOURCE"
}

@test "fork source: a damaged record is not used, and the same commit under two describe names is one version" {
  mkdir -p "$T/x/agmsg"
  source "$REPO_ROOT/scripts/lib/duet-backup.sh"
  local bad
  for bad in "repo=$FORK_REPO"$'\n'"commit=abc1234" "repo=a/b;id"$'\n'"commit=$COMMIT_A" "commit=$COMMIT_A"; do
    printf '%s\n' "$bad" > "$T/x/agmsg/SOURCE"
    run agmsg_source_load "$T/x/agmsg"
    [ "$status" -eq 1 ]
  done
  run agmsg_version_newer v1.11.0-rc.17-2-gabcdef0 v1.11.0-rc.12-547-gabcdef01
  [ "$status" -eq 1 ]
  agmsg_version_newer v1.11.0-rc.12-560-gabcdef0 v1.11.0-rc.12-547-g1234567
  agmsg_version_newer v1.11.0-rc.12-547-g1234567 1.11.0-rc.2
}
