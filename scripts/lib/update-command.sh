#!/usr/bin/env bash
# update-command.sh -- the command a person types to update THIS install.
#
# The channel comes from the install's own VERSION: a prerelease version (it has
# a `-` after the git-describe provenance is dropped, such as 1.8.0-rc.1) names that exact
# version, so a repair never moves it to whatever @next is today (an agent cannot tell that
# @next is the same release and stops to ask); a stable one updates from @latest, so a
# stable install is never pointed at a prerelease. A named install (its directory
# is not "agmsg") adds --cmd <name>, since several installs on a machine would
# otherwise be ambiguous.
#
#   agmsg_update_command <skill dir>   prints e.g. `npx -y agmsg@latest install --update`
#
# Reads one file with builtins; starts no process.
# fork 専用: GitHub の fork から入れたもの（install-source.sh の記録があるもの）には、npm ではなく
# 同じ commit から入れ直す 1 行を出す。記録が壊れているときは、npm ではなく直し方を出す。
# shellcheck source=install-source.sh
[ ! -f "${BASH_SOURCE[0]%/*}/install-source.sh" ] || . "${BASH_SOURCE[0]%/*}/install-source.sh"
# install-source.sh が無いとき: 記録も無ければ上流と同じ。記録があれば、読めないものとして扱う。
command -v agmsg_source_load >/dev/null 2>&1 || {
  agmsg_source_load() { [ -e "${1%/}/SOURCE" ] || [ -L "${1%/}/SOURCE" ] || return 1; return 2; }
  agmsg_source_recovery() { printf 'bash install.sh --update in a clone of the GitHub repository this install came from'; }
  agmsg_source_update_note() { agmsg_source_load "$1"; [ $? -eq 2 ] || return 1; printf 'To update or repair this install, run: '; agmsg_source_recovery "$1"; }
}

agmsg_update_command() {   # <skill dir>
  local skill="${1%/}" name version tag=latest src=0
  name="${skill##*/}"
  agmsg_source_load "$skill" || src=$?
  if [ "$src" -eq 2 ]; then agmsg_source_recovery "$skill"; return 0; fi
  if [ "$src" -eq 0 ]; then
    [ "$name" = agmsg ] && name=""
    agmsg_source_command "${AGMSG_SRC_REPO:-}" "${AGMSG_SRC_COMMIT:-}" "--update${name:+ --cmd $name}"
    return 0
  fi
  if [ -f "$skill/VERSION" ]; then
    IFS= read -r version < "$skill/VERSION" || true
    version="${version%$'\r'}"
    # `git describe` provenance (-<n>-g<hash>, -dirty) says where a build came
    # from, not which channel it is on.
    version="${version%-dirty}"
    version="${version#v}"
    case "$version" in *-[0-9]*-g[0-9a-f]*) version="${version%-[0-9]*-g[0-9a-f]*}" ;; esac
    case "$version" in *-*) tag="$version" ;; esac
  fi
  printf 'npx -y agmsg@%s install --update' "$tag"
  [ "$name" = agmsg ] || printf ' --cmd %s' "$name"
}

# Print the raw VERSION line (without trailing CR) when it carries git-describe
# provenance (-<n>-g<hash>) or -dirty, and return 0; otherwise return 1.
# Shared by update-command.sh and entry.sh so source-build detection lives in one place.
agmsg_source_build_version() {   # <skill dir>
  local skill="${1%/}" raw="" _prov _rest _count
  [ -f "$skill/VERSION" ] || return 1
  IFS= read -r raw < "$skill/VERSION" || true
  raw="${raw%$'\r'}"
  case "$raw" in
    *-dirty) printf '%s' "$raw"; return 0 ;;
    *-[0-9]*-g[0-9a-f]*)
      _prov="${raw##*-g}"
      _rest="${raw%-g*}"
      _count="${_rest##*-}"
      case "$_count" in
        ''|*[!0-9]*) return 1 ;;
      esac
      case "$_prov" in
        ''|*[!0-9a-f]*) return 1 ;;
      esac
      printf '%s' "$raw"
      return 0 ;;
  esac
  return 1
}
