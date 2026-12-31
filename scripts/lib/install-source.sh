# install-source.sh -- fork 専用: この導入がどの GitHub repo のどの commit から来たかの記録と、
# 同じ commit から入れ直す 1 行。
#
# 上流（fujibee/agmsg）と npm から入れたときは記録を作らない。記録が無ければ、読む側は
# すべて上流と同じ動きをする。fork から入れたときだけ <skill dir>/SOURCE に次の 4 行を書く:
#   repo=<owner>/<name>      github.com の repo
#   commit=<40 桁の 16 進>   導入した commit
#   committed=<epoch 秒>     その commit の日時（同じ repo の commit の新旧を比べる）
#   release=<VERSION の値>   その tree の版（npm の版との新旧を比べる）
# 版の文字列（git describe）では fork と上流を見分けられないので、判定には使わない。
#
# Sourced. Works in bash 3.2.

AGMSG_SOURCE_UPSTREAM="fujibee/agmsg"

# remote の URL から owner/name を出す。github.com 以外と読めない形は 1 を返す。URL に
# 埋め込まれた認証情報は捨て、出力にも記録にも残さない。
agmsg_source_github_repo() {   # <url>
  local u="${1%/}" host path
  u="${u%.git}"
  case "$u" in
    https://*|http://*|ssh://*|git://*) u="${u#*://}"; host="${u%%/*}"; path="${u#*/}" ;;
    */*:*) return 1 ;;
    *:*) host="${u%%:*}"; path="${u#*:}" ;;
    *) return 1 ;;
  esac
  host="${host##*@}"; host="${host%%:*}"
  case "$(printf '%s' "$host" | tr 'A-Z' 'a-z')" in github.com|www.github.com|ssh.github.com) ;; *) return 1 ;; esac
  path="${path#/}"
  _agmsg_source_repo_ok "$path" || return 1
  printf '%s\n' "$path"
}

# 記録の値はシェルの 1 行に入るので、読むときも書くときも文字を絞る。
_agmsg_source_repo_ok() {   # <owner/name>
  case "$1" in ''|/*|*/|-*|*/-*|*/*/*|*..*|*[!A-Za-z0-9._/-]*) return 1 ;; */*) return 0 ;; esac
  return 1
}
_agmsg_source_commit_ok() {   # <commit>
  [ "${#1}" -eq 40 ] || return 1
  case "$1" in *[!0123456789abcdef]*) return 1 ;; esac
}

_agmsg_source_clear() { AGMSG_SRC_REPO=""; AGMSG_SRC_COMMIT=""; AGMSG_SRC_TIME=0; AGMSG_SRC_RELEASE=""; }
_agmsg_source_clear

# <src dir> が fork の checkout なら AGMSG_SRC_* に入れて 0。上流、git でないもの、github.com で
# ないものは 1。親の repo を自分と取り違えないよう、checkout の最上位が <src dir> のときだけ読む
# （Windows の git は C:/... で答えるので cygpath でも比べる。install.sh の agmsg_source_version と同じ）。
agmsg_source_detect() {   # <src dir>
  local dir="$1" top physical native="" url repo commit when release=""
  _agmsg_source_clear
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 1
  physical="$(cd -P "$dir" 2>/dev/null && pwd)" || physical=""
  if command -v cygpath >/dev/null 2>&1; then native="$(cygpath -m "$dir" 2>/dev/null)" || native=""; fi
  [ -n "$top" ] && { [ "$top" = "$dir" ] || [ "$top" = "$physical" ] || [ "$top" = "$native" ]; } || return 1
  url="$(git -C "$dir" config --get remote.origin.url 2>/dev/null)" || return 1
  repo="$(agmsg_source_github_repo "$url")" || return 1
  [ "$(printf '%s' "$repo" | tr 'A-Z' 'a-z')" != "$AGMSG_SOURCE_UPSTREAM" ] || return 1
  commit="$(git -C "$dir" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || return 1
  _agmsg_source_commit_ok "$commit" || return 1
  when="$(git -C "$dir" show -s --format=%ct HEAD 2>/dev/null)" || when=0
  case "$when" in ''|*[!0-9]*) when=0 ;; esac
  if [ -f "$dir/VERSION" ]; then { IFS= read -r release < "$dir/VERSION"; } 2>/dev/null || true; fi
  release="${release%$'\r'}"; release="${release#v}"
  case "$release" in *[!0-9A-Za-z.-]*) release="" ;; esac
  AGMSG_SRC_REPO="$repo"; AGMSG_SRC_COMMIT="$commit"; AGMSG_SRC_TIME="$when"; AGMSG_SRC_RELEASE="$release"
}

# 導入の記録を書く。fork の checkout でなければ、前の導入が残した記録を消す（npm の版に入れ
# 替えたあとも fork だと言い続けないため）。
agmsg_source_write() {   # <src dir> <skill dir>
  local skill="${2%/}" tmp
  if ! agmsg_source_detect "$1"; then rm -f "$skill/SOURCE"; return; fi
  tmp="$skill/SOURCE.tmp.$$"
  if printf 'repo=%s\ncommit=%s\ncommitted=%s\nrelease=%s\n' \
      "$AGMSG_SRC_REPO" "$AGMSG_SRC_COMMIT" "$AGMSG_SRC_TIME" "$AGMSG_SRC_RELEASE" > "$tmp" &&
     mv -f "$tmp" "$skill/SOURCE"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# 記録を AGMSG_SRC_* に読む。fork から入れたものなら 0、それ以外は 1。プロセスを起こさない。
agmsg_source_load() {   # <skill dir>
  local k v
  _agmsg_source_clear
  [ -f "${1%/}/SOURCE" ] || return 1
  while IFS='=' read -r k v || [ -n "$k" ]; do
    v="${v%$'\r'}"
    case "$k" in
      repo) AGMSG_SRC_REPO="$v" ;;
      commit) AGMSG_SRC_COMMIT="$v" ;;
      committed) AGMSG_SRC_TIME="$v" ;;
      release) AGMSG_SRC_RELEASE="$v" ;;
    esac
  done < "${1%/}/SOURCE"
  case "$AGMSG_SRC_TIME" in ''|*[!0-9]*) AGMSG_SRC_TIME=0 ;; esac
  case "$AGMSG_SRC_RELEASE" in *[!0-9A-Za-z.-]*) AGMSG_SRC_RELEASE="" ;; esac
  if _agmsg_source_repo_ok "$AGMSG_SRC_REPO" && _agmsg_source_commit_ok "$AGMSG_SRC_COMMIT"; then return 0; fi
  _agmsg_source_clear
  return 1
}

# <repo> の <commit> を取り、照合してから install.sh を動かす 1 行。Duet の復元スクリプト、dots の
# 定期の指示、更新と修復の案内が同じものを使う（scripts/daemon/status.mjs の sourceInstallCommand も
# 同じ文字列を作る。tests/test_fork_source.bats が一致を確かめる）。
#   - 全体を ( ) に入れ、変数、trap、終了を呼び出し側に漏らさない。
#   - tag と履歴を含めて clone する（浅い clone では git describe の版が出ず、控えの新旧を比べられない）。
#   - どの branch にも載っていない commit は、番号を指定して取り直す。
#   - どこで失敗しても 0 以外で終わる。npm には切り替えない。控えには触れない。
agmsg_source_command() {   # <repo> <commit> <install.sh の引数>
  printf '%s' "( c=$2; d=\"\$(mktemp -d)\" || exit 1; trap 'rm -rf -- \"\$d\"' EXIT; export GIT_TERMINAL_PROMPT=0; git clone -q https://github.com/$1 \"\$d/agmsg\" && { git -C \"\$d/agmsg\" checkout -q --detach \"\$c\" 2>/dev/null || { git -C \"\$d/agmsg\" fetch -q origin \"\$c\" && git -C \"\$d/agmsg\" checkout -q --detach \"\$c\"; }; } && [ \"\$(git -C \"\$d/agmsg\" rev-parse HEAD)\" = \"\$c\" ] && bash \"\$d/agmsg/install.sh\"${3:+ $3} </dev/null )"
}

# fork から入れたものの更新の案内（1 行）。どの commit へ進むかは持ち主が決めるので、commit の所は
# 空けておく。記録が無ければ 1。
agmsg_source_update_note() {   # <skill dir>
  local skill="${1%/}" name
  agmsg_source_load "$skill" || return 1
  name="${skill##*/}"; [ "$name" = agmsg ] && name=""
  printf 'This install came from https://github.com/%s (commit %s), not from npm. To move it to a newer commit of that repository, put its 40 characters in place of NEW_COMMIT and run: ' "$AGMSG_SRC_REPO" "$AGMSG_SRC_COMMIT"
  agmsg_source_command "$AGMSG_SRC_REPO" NEW_COMMIT "--update${name:+ --cmd $name}"
}

# dots の定期の指示の 2 番（環境が消えたときの入れ直し）。fork から入れたときの形。
agmsg_source_dots_step() {   # 先に agmsg_source_load
  printf 'If ~/.agents/skills/agmsg is missing (the computer was reset), run this one line: %s . If it fails, say its error in one line and stop this check: do not install agmsg from anywhere else and change nothing in the Library; the next check tries the same line again.' \
    "$(agmsg_source_command "$AGMSG_SRC_REPO" "$AGMSG_SRC_COMMIT" "--terminal dots")"
}

# 「控えのほうが新しい」と断る文に足す語。fork から入れたものでは、npm を探しに行かないように repo を示す。
agmsg_source_newer_hint() {   # <skill dir>
  agmsg_source_load "$1" || return 0
  printf ' (look for that commit in https://github.com/%s, not on npm)' "$AGMSG_SRC_REPO"
}
