# Automatic backup of this install on a Claude Duet container (terminal
# claude-code-remote). /root is wiped on a rebuild; /mnt/project-files is not.
# Every function here is a no-op on any other terminal: the gate is the
# install-level record run/install-terminal, read with `read` (no process).
#
# Sourced. Needs SKILL_DIR or an explicit <skill_dir> argument.

# fork 専用: 導入元の記録（install-source.sh）を読む。ファイルが無ければ上流と同じ動きになる。
# shellcheck source=install-source.sh
[ ! -f "${BASH_SOURCE[0]%/*}/install-source.sh" ] || . "${BASH_SOURCE[0]%/*}/install-source.sh"
# install-source.sh が無いとき: 記録も無ければ上流と同じ。記録があれば、読めないものとして扱う。
command -v agmsg_source_load >/dev/null 2>&1 || {
  agmsg_source_load() { [ -e "${1%/}/SOURCE" ] || [ -L "${1%/}/SOURCE" ] || return 1; return 2; }
  agmsg_source_newer_hint() { :; }
}

# This install's backup locator: 16 hex characters, not a secret, kept in
# run/duet-locator. It keys the folder, so two Duet containers of one project
# never share a root even if the mount is shared. A fresh container learns it
# from the start line (install --locator <id>), because nothing else survives a
# rebuild. Prints it; with "create" makes one when there is none.
agmsg_duet_locator() {   # <skill_dir> [create]
  local sd="${1:-${SKILL_DIR:-}}" loc=""
  { IFS= read -r loc < "$sd/run/duet-locator"; } 2>/dev/null || true
  case "$loc" in
    ''|*[!0123456789abcdef]*) loc="" ;;
  esac
  [ "${#loc}" -eq 16 ] || loc=""
  if [ -z "$loc" ] && [ "${2:-}" = create ]; then
    loc="$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [ "${#loc}" -eq 16 ] || return 1
    mkdir -p "$sd/run" 2>/dev/null && printf '%s\n' "$loc" > "$sd/run/duet-locator" 2>/dev/null || return 1
    printf 'agmsg backup locator: %s (put it in the start line as --locator %s, so a rebuilt container finds this backup)\n' "$loc" "$loc" >&2
  fi
  [ -n "$loc" ] || return 1
  printf '%s\n' "$loc"
}

# The one place that says where the copy lives:
#   /mnt/project-files/.agmsg/<install name>/<locator>
# A per-agent layout, if one is needed, changes only this function. With
# AGMSG_DUET_BACKUP_ROOT set, that is the root as it stands (tests).
agmsg_duet_backup_root() {   # [skill_dir] [create]
  local sd="${1:-${SKILL_DIR:-}}" loc
  if [ -n "${AGMSG_DUET_BACKUP_ROOT:-}" ]; then
    printf '%s\n' "$AGMSG_DUET_BACKUP_ROOT"
    return 0
  fi
  loc="$(agmsg_duet_locator "$sd" "${2:-}")" || { printf '%s/%s/(no locator yet)\n' "${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}" "${sd##*/}"; return 0; }
  printf '%s/%s/%s\n' "${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}" "${sd##*/}" "$loc"
}

# 0 when <a> is a newer agmsg than <b>. Unreadable versions are never newer.
agmsg_version_newer() {   # <a> <b>
  local a="${1#v}" b="${2#v}" ca cb pa pb
  # fork 専用: git describe の版は、clone が持つ tag によって同じ commit でも前半が変わる。末尾の
  # commit が同じなら同じ版とみなす（控えを書いた commit で入れ直したのに「控えのほうが新しい」と
  # 拒まないため）。
  local ha="${a%-dirty}" hb="${b%-dirty}"
  case "$ha" in *-[0-9]*-g[0-9a-f]*) ha="${ha##*-g}" ;; *) ha="" ;; esac
  case "$hb" in *-[0-9]*-g[0-9a-f]*) hb="${hb##*-g}" ;; *) hb="" ;; esac
  if [ -n "$ha" ] && [ -n "$hb" ]; then case "$ha" in "$hb"*) return 1 ;; esac; case "$hb" in "$ha"*) return 1 ;; esac; fi
  ca="${a%%-*}"; cb="${b%%-*}"
  pa=""; pb=""
  case "$a" in *-*) pa="${a#*-}" ;; esac
  case "$b" in *-*) pb="${b#*-}" ;; esac
  local -a xa xb
  IFS=. read -r -a xa <<<"$ca"
  IFS=. read -r -a xb <<<"$cb"
  local i x y
  for i in 0 1 2; do
    x="${xa[$i]:-}"; y="${xb[$i]:-}"
    case "$x$y" in ''|*[!0-9]*) return 1 ;; esac
    [ -n "$x" ] && [ -n "$y" ] || return 1
    [ "$((10#$x))" -gt "$((10#$y))" ] && return 0
    [ "$((10#$x))" -lt "$((10#$y))" ] && return 1
  done
  [ "$pa" = "$pb" ] && return 1
  [ -z "$pa" ] && return 0
  [ -z "$pb" ] && return 1
  [ "$(printf '%s\n%s\n' "$pa" "$pb" | sort -V | tail -n 1)" = "$pa" ]
}

# The setup script that brings this agent back after its environment is rebuilt.
# One file on the mount; the owner may choose it as the environment's Setup script,
# and the agent's per-turn line runs it whenever the install is missing, so a
# rebuild recovers at the next turn even when that field was never filled.
agmsg_duet_setup_path() {
  printf '%s\n' "${AGMSG_DUET_SETUP_PATH:-/mnt/project-files/agmsg-setup.sh}"
}

# The agmsg version a setup script installs (its npx line), or nothing. No process.
# fork 専用: fork の commit から入れるスクリプトなら <owner>/<name>@<40 桁の commit> を出し、
# AGMSG_SETUP_SRC（repo commit 日時 数 版）にも入れる。npm の形では空にする。
AGMSG_SETUP_SRC=""
agmsg_duet_setup_version() {   # <path>
  local line v
  AGMSG_SETUP_SRC=""
  [ -f "$1" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      '# agmsg-source: '*)
        AGMSG_SETUP_SRC="${line#'# agmsg-source: '}"
        read -r v line _ <<<"$AGMSG_SETUP_SRC"
        printf '%s@%s\n' "$v" "$line"; return 0 ;;
      'if npx -y agmsg@'*|'npx -y agmsg@'*)
        v="${line#*npx -y agmsg@}"; printf '%s\n' "${v%% *}"; return 0 ;;
    esac
  done < "$1"
}

# fork 専用: AGMSG_SRC_*（今の導入）の commit が、スクリプトの commit（同じ repo で別の SHA）より
# newer / older / apart（同じ数なので、どちらも相手の子孫ではない）/ unknown のどれか。
# 子孫の commit 数は必ず大きいので、数があれば日時は見ない。日時は同じ秒にも、逆にもなる。
# 数の無いもの（浅い clone からの導入）だけ日時で比べ、同じなら決めない。
_agmsg_duet_commit_order() {   # <スクリプトの日時> <スクリプトの数>
  local t="$1" n="$2" a b
  if ! _agmsg_source_number_ok "$t" || [ -z "$t" ]; then t=0; fi
  if ! _agmsg_source_number_ok "$n" || [ -z "$n" ]; then n=0; fi
  if [ "$n" -gt 0 ] && [ "${AGMSG_SRC_COUNT:-0}" -gt 0 ]; then a="${AGMSG_SRC_COUNT:-0}"; b="$n"
  elif [ "$t" -gt 0 ] && [ "${AGMSG_SRC_TIME:-0}" -gt 0 ] && [ "$t" -ne "${AGMSG_SRC_TIME:-0}" ]; then a="${AGMSG_SRC_TIME:-0}"; b="$t"
  else echo unknown; return 0; fi
  if [ "$a" -gt "$b" ]; then echo newer; elif [ "$a" -lt "$b" ]; then echo older; else echo apart; fi
}

# fork 専用: スクリプトが今の導入と別のものを入れるまま残っていれば、そのことと直し方（文の続き）。
agmsg_duet_setup_kept_note() {   # <skill_dir>
  local path now
  agmsg_source_load "$1" || return 0
  path="$(agmsg_duet_setup_path)"
  now="$(agmsg_duet_setup_version "$path")"
  [ -n "$now" ] && [ "$now" != "${AGMSG_SRC_REPO:-}@${AGMSG_SRC_COMMIT:-}" ] || return 0
  printf ', not commit %s that runs here: it was kept because this commit is not known to be newer. A rebuild brings back the one in the script. If this commit is the one to keep, move %s aside and run  bash %s/scripts/host-setup.sh <team> <member>' "${AGMSG_SRC_COMMIT:-}" "$path" "${1%/}"
}

# Writes the setup script for <version> (and this install's name and locator).
# Never moves it to an older version: a script that already installs a newer one is
# kept. "latest" (a build that is not a published version) never replaces a script.
# fork 専用: fork から入れたとき（SOURCE の記録があるとき）は、<version> ではなく記録の commit を
# 入れるスクリプトを書く。npm の版との間では release で比べ、どちらの向きでも古いほうへは戻さない。
# 同じ repo の commit どうしは _agmsg_duet_commit_order で比べ、新しいときだけ書く。古いとき、順番が
# 分からないときは残す。履歴が分かれた commit と別の repo は、新旧では決まらないので、install.sh が
# 導入を終えたとき（"installed"）だけ書き、host-setup.sh からは残す。
# 記録が壊れているときは、npm の行も推測の行も書かず、今のスクリプトを残して 2 を返す。
# 0 = written or kept; 1 = the mount is missing or the write failed; 2 = SOURCE is damaged.
agmsg_duet_write_setup() {   # <skill_dir> <version> [installed]
  local sd="$1" v="$2" why="${3:-}" path old loc name cmd_flag="" tmp src=0 rc=0 o_repo="" o_commit="" o_time="" o_count="" o_release="" same=0
  path="$(agmsg_duet_setup_path)"
  [ -d "${path%/*}" ] || return 1
  agmsg_source_load "$sd" || rc=$?
  case "$rc" in 0) src=1 ;; 2) return 2 ;; esac
  agmsg_duet_setup_version "$path" >/dev/null   # AGMSG_SETUP_SRC を今のシェルに入れる
  [ -z "$AGMSG_SETUP_SRC" ] || read -r o_repo o_commit o_time o_count o_release _ <<<"$AGMSG_SETUP_SRC"
  old="$(agmsg_duet_setup_version "$path")"
  loc="$(agmsg_duet_locator "$sd" 2>/dev/null)" || loc=""
  if [ "$src" -eq 1 ]; then
    if [ -n "$o_repo" ]; then
      # 頭の行が壊れたスクリプトは、どの commit も入れられないので書き直す。
      if ! _agmsg_source_repo_ok "$o_repo" || ! _agmsg_source_commit_ok "$o_commit"; then :
      elif [ "$o_repo" != "${AGMSG_SRC_REPO:-}" ]; then [ "$why" = installed ] || return 0
      elif [ "$o_commit" = "${AGMSG_SRC_COMMIT:-}" ]; then same=1
      else
        case "$(_agmsg_duet_commit_order "$o_time" "$o_count")" in
          newer) ;;
          apart) [ "$why" = installed ] || return 0 ;;
          *) return 0 ;;
        esac
      fi
    elif [ -n "$old" ] && [ -n "${AGMSG_SRC_RELEASE:-}" ] && agmsg_version_newer "$old" "${AGMSG_SRC_RELEASE:-}"; then
      return 0
    fi
    if [ "$same" -eq 1 ] && grep -Fq -- '--turn' "$path" 2>/dev/null \
      && { [ -z "$loc" ] || grep -Fq -- "--locator $loc" "$path" 2>/dev/null; }; then
      return 0
    fi
  elif [ -n "$o_repo" ]; then
    [ "$v" != latest ] && [ -n "$o_release" ] && agmsg_version_newer "$v" "$o_release" || return 0
  elif [ -n "$old" ]; then
    [ "$v" != latest ] || return 0
    ! agmsg_version_newer "$old" "$v" || return 0
    # The same version is rewritten only when the file is from before the --turn form or
    # lacks this install's locator.
    if [ "$old" = "$v" ] && grep -Fq -- '--turn' "$path" 2>/dev/null \
      && { [ -z "$loc" ] || grep -Fq -- "--locator $loc" "$path" 2>/dev/null; }; then
      return 0
    fi
  fi
  name="${sd%/}"; name="${name##*/}"
  [ "$name" = agmsg ] || cmd_flag=" --cmd $name"
  tmp="$sd/run/agmsg-setup.sh.tmp.$$"
  local what="$v" install="npx -y agmsg@$v install --terminal claude-code-remote${loc:+ --locator $loc}$cmd_flag"
  if [ "$src" -eq 1 ]; then
    what="from https://github.com/${AGMSG_SRC_REPO:-} (commit ${AGMSG_SRC_COMMIT:-})"
    install="$(agmsg_source_command "${AGMSG_SRC_REPO:-}" "${AGMSG_SRC_COMMIT:-}" "--terminal claude-code-remote${loc:+ --locator $loc}$cmd_flag")"
  fi
  {
    echo '#!/bin/bash'
    [ "$src" -eq 0 ] || echo "# agmsg-source: ${AGMSG_SRC_REPO:-} ${AGMSG_SRC_COMMIT:-} ${AGMSG_SRC_TIME:-0} ${AGMSG_SRC_COUNT:-0} ${AGMSG_SRC_RELEASE:-}"
    echo '# agmsg: reinstall and restore this agent after its environment is rebuilt.'
    echo '# Runs as the environment Setup script, or from the per-turn line (with --turn) when agmsg is missing.'
    echo 'command -v sqlite3 >/dev/null 2>&1 || { echo "agmsg setup: installing sqlite3"; apt-get update -qq && apt-get install -y -qq sqlite3; }'
    echo "echo \"agmsg setup: installing agmsg $what and restoring this agent from /mnt/project-files\""
    printf '%s\n' "if $install; then exit 0; fi"
    echo "echo \"agmsg setup: agmsg could not be installed and restored (the lines above say why). Until it is, this agent does not read its agmsg messages. Run  bash $path --turn  again; the backup on /mnt/project-files is unchanged.\""
    echo '# As the Setup script, a failure must not stop the environment from starting; the next turn tries again.'
    echo '[ "${1:-}" = --turn ] && exit 1'
    echo 'exit 0'
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  # Copied beside the target, then renamed over it: a bash that is running the old script
  # (the setup script's own install rewrites it) keeps reading the old file. A mount that
  # cannot rename falls back to writing in place.
  if cp "$tmp" "$path.tmp.$$" 2>/dev/null && mv -f "$path.tmp.$$" "$path" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  rm -f "$path.tmp.$$" 2>/dev/null
  if cp "$tmp" "$path" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  rm -f "$tmp"
  return 1
}

# The locators that have a backup under the mount for this install name, one per
# line: "<locator> <time of its newest readable generation (epoch) | unknown>". A
# locator is listed when its folder holds any g*.tgz or g*.manifest, whether or not
# a manifest can be read: a damaged backup is still a backup, and the restore that
# follows verifies it or refuses it. Reads the mount only.
agmsg_duet_locators() {   # <skill_dir>
  local sd="${1:-${SKILL_DIR:-}}" base d loc m newest t k v any
  base="${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}/${sd##*/}"
  for d in "$base"/*/; do
    [ -d "$d" ] || continue
    loc="${d%/}"; loc="${loc##*/}"
    [ "${#loc}" -eq 16 ] && [ -z "${loc//[0123456789abcdef]/}" ] || continue
    any=0; newest=0
    for m in "$d"g*.tgz "$d"g*.manifest; do
      [ -e "$m" ] || continue
      any=1
      case "$m" in *.manifest) ;; *) continue ;; esac
      t=""
      while IFS='=' read -r k v; do [ "$k" = written ] && { t="$v"; break; }; done < "$m" 2>/dev/null
      case "$t" in ''|*[!0-9]*|0|00*) continue ;; esac
      [ "$t" -gt "$newest" ] && newest="$t"
    done
    [ "$any" -eq 1 ] || continue
    if [ "$newest" -gt 0 ]; then printf '%s %s\n' "$loc" "$newest"; else printf '%s unknown\n' "$loc"; fi
  done
  return 0
}

# 0 when <root> holds any generation file, a manifest or an archive: one alone counts.
agmsg_duet_has_generation() {   # <root>
  local f
  for f in "$1"/g*.tgz "$1"/g*.manifest; do
    [ -e "$f" ] && return 0
  done
  return 1
}

# A time for a message: the epoch as UTC text, or "unknown time".
agmsg_duet_when() {   # <epoch|unknown>
  case "$1" in ''|*[!0-9]*) printf 'unknown time\n' ;; *) date -u -d "@$1" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || date -u -r "$1" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || printf '%s\n' "$1" ;; esac
}

# Empties and removes a scratch directory this code made (agmsg-*-stage.XXXXXX under
# TMPDIR), one named file at a time: single-file rm, then rmdir, never a recursive remove
# of a variable path.
agmsg_scrub_dir() {   # <dir>
  local d="$1" f
  case "${d##*/}" in agmsg-*-stage.??*) ;; *) return 1 ;; esac
  [ -d "$d" ] && [ ! -L "$d" ] || return 0
  while IFS= read -r -d '' f; do rm -f -- "$f"; done < <(find "$d" -mindepth 1 ! -type d -print0 2>/dev/null)
  while IFS= read -r -d '' f; do rmdir -- "$f" 2>/dev/null; done < <(find "$d" -mindepth 1 -depth -type d -print0 2>/dev/null)
  rmdir -- "$d" 2>/dev/null
  return 0
}

# 0 when run/install-terminal records claude-code-remote.
agmsg_duet_terminal_active() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" t=""
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = claude-code-remote ]
}

# 0 when run/install-terminal records dots (a Dot on its own cloud computer). There
# the backup is one bundle file the agent uploads to its Library, so a trigger
# asks scripts/dots-wake.sh for the line that says so, instead of copying anywhere.
agmsg_dots_terminal_active() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" t=""
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = dots ]
}

# A Dot may not ask a server for an approval before its first backup is uploaded
# and the locator is in its instruction: a reset during the wait would leave an
# approval nothing can resume. 0 = go ahead.
agmsg_dots_gate() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" up="" want=""
  agmsg_dots_terminal_active "$sd" || return 0
  { IFS= read -r up < "$sd/run/dots/uploaded"; } 2>/dev/null || true
  { IFS= read -r want < "$sd/run/dots/instr"; } 2>/dev/null || true
  if [ -z "$up" ] || { [ "$want" != active ] && [ "$want" != ready ]; }; then
    echo "agmsg: this Dot has not uploaded its first backup yet, so it must not ask for an approval: run  bash $sd/scripts/dots-wake.sh  and do what it says first (a reset during the approval wait would otherwise leave a request nothing can resume)." >&2
    return 1
  fi
  return 0
}

# One backup, at the end of a command that changed what identifies this
# machine or its teams. A failure is one line on stderr; the caller's own
# status is never changed.
agmsg_duet_backup_after() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" root script err
  if agmsg_dots_terminal_active "$sd"; then
    [ -z "${AGMSG_DUET_IN_ACTION:-}" ] || return 0
    sd="$(cd "$sd" 2>/dev/null && pwd)" || return 0
    [ -f "$sd/scripts/dots-wake.sh" ] || return 0
    SKILL_DIR="$sd" bash "$sd/scripts/dots-wake.sh" --after-change 2>&1
    return 0
  fi
  agmsg_duet_terminal_active "$sd" || return 0
  # One backup per top-level action: a command run by another one does not back up again.
  [ -z "${AGMSG_DUET_IN_ACTION:-}" ] || return 0
  sd="$(cd "$sd" 2>/dev/null && pwd)" || return 0   # a path with .. in it names no install
  script="$sd/scripts/drivers/terminals/claude-code-remote/autobackup.sh"
  [ -f "$script" ] || return 0
  if err="$(SKILL_DIR="$sd" bash "$script" backup 2>&1 >/dev/null)"; then
    [ -z "$err" ] || printf '%s\n' "$err" >&2
  else
    root="$(agmsg_duet_backup_root "$sd")"
    printf 'agmsg: could not back up this install to %s: %s; a rebuild now would lose what changed since the last backup\n' \
      "$root" "$(printf '%s' "$err" | tail -n 1)" >&2
  fi
  return 0
}

# Run a command, then back up when it succeeded. Off Duet the command runs
# as it is, with no subshell. On Duet it runs in a subshell, so its own
# `exit` and traps stay its own and the status is passed through.
agmsg_duet_run_then_backup() {   # <skill_dir> <command...>
  local sd="$1" rc e=0
  shift
  if { ! agmsg_duet_terminal_active "$sd" && ! agmsg_dots_terminal_active "$sd"; } || [ -n "${AGMSG_DUET_IN_ACTION:-}" ]; then
    "$@"
    return $?
  fi
  case $- in *e*) e=1 ;; esac
  set +e
  ( export AGMSG_DUET_IN_ACTION=1; [ "$e" = 1 ] && set -e; "$@" )
  rc=$?
  [ "$e" = 1 ] && set -e
  [ "$rc" -eq 0 ] && agmsg_duet_backup_after "$sd"
  return "$rc"
}
