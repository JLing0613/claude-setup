#!/usr/bin/env bash
# Copy portable Claude Code config between laptops through a git repo.
#
#   sync.sh push   SRC -> repo, commit, git push (refuses if origin is ahead)
#   sync.sh pull   git pull, back up SRC, repo -> SRC (never deletes in SRC)
#
# SRC defaults to ~/.claude (override: CLAUDE_DIR); the repo defaults to the
# folder this script lives in (override: REPO_DIR).
set -euo pipefail

SRC="${CLAUDE_DIR:-$HOME/.claude}"
REPO="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)}"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"

# Paths relative to SRC; a missing item is skipped. A nested item lands at the
# same relative path in the repo.
ITEMS=(
  settings.json
  CLAUDE.md
  statusline-context.py
  agents
  skills
  hooks
)

# Excluded from every rsync, wherever they sit in the tree.
COMMON_EXCLUDES=(--exclude=__pycache__ '--exclude=*.log' '--exclude=*.bak*' --exclude=.DS_Store)

# Excluded only at this exact path relative to SRC (skills/synced is synced by
# the claude.ai account; hooks/state is runtime state). Each is turned into an
# anchored rule (/synced, /state) relative to its item, so a file or folder of
# the same name elsewhere is still copied.
ANCHORED_EXCLUDES=(skills/synced hooks/state)

usage() {
  echo "Usage: $(basename "$0") push|pull" >&2
  exit 1
}

die() {
  echo "error: $*" >&2
  exit 1
}

# EXCL = rsync exclude options for one item (never empty, safe under set -u).
build_excludes() {
  local item=$1 p
  EXCL=("${COMMON_EXCLUDES[@]}")
  for p in "${ANCHORED_EXCLUDES[@]}"; do
    case "$p" in
      "$item"/*) EXCL+=("--exclude=/${p#"$item"/}") ;;
    esac
  done
}

# sync_item FROM TO ITEM DELETE: copy FROM/ITEM to TO/ITEM, skipping it when it
# does not exist. DELETE=1 adds --delete for directory items.
sync_item() {
  local from=$1 to=$2 item=$3 del=$4 parent=$2
  build_excludes "$item"
  case "$item" in
    */*) parent="$to/${item%/*}" ;;
  esac
  if [ -d "$from/$item" ]; then
    mkdir -p "$to/$item"
    if [ "$del" = 1 ]; then
      rsync -a --delete "${EXCL[@]}" "$from/$item/" "$to/$item/"
    else
      rsync -a "${EXCL[@]}" "$from/$item/" "$to/$item/"
    fi
  elif [ -f "$from/$item" ]; then
    mkdir -p "$parent"
    rsync -a "${EXCL[@]}" "$from/$item" "$parent/"
  fi
}

has_origin() {
  git -C "$REPO" remote get-url origin >/dev/null 2>&1
}

# Die unless this repo has everything origin has. If the other laptop pushed
# first, our commit would be rejected and pull (--ff-only) would then refuse
# too, leaving this laptop stuck. A failed fetch dies as well. No upstream
# (empty origin, first push) means nothing to compare, so it passes.
check_not_behind() {
  local upstream="" branch behind
  git -C "$REPO" fetch -q origin \
    || die "could not fetch from origin (git fetch failed); nothing was copied"

  if git -C "$REPO" rev-parse -q --verify '@{u}' >/dev/null 2>&1; then
    upstream='@{u}'
  else
    branch=$(git -C "$REPO" symbolic-ref -q --short HEAD 2>/dev/null || true)
    if [ -n "$branch" ] && git -C "$REPO" rev-parse -q --verify "refs/remotes/origin/$branch" >/dev/null 2>&1; then
      upstream="origin/$branch"
    fi
  fi
  [ -n "$upstream" ] || return 0

  if git -C "$REPO" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    behind=$(git -C "$REPO" rev-list --count "HEAD..$upstream")
  else
    # a clone of an empty origin has no commit yet: everything upstream is new
    behind=$(git -C "$REPO" rev-list --count "$upstream")
  fi
  if [ "$behind" -gt 0 ]; then
    {
      echo "error: your other laptop pushed newer settings."
      echo "run: $SELF pull   (your current files are backed up first)"
      echo "then redo your change and push again."
    } >&2
    exit 1
  fi
}

do_push() {
  local item committed=0
  [ -d "$SRC" ] || die "no such directory: $SRC"
  [ -e "$REPO/.git" ] || die "$REPO is not a git repository"

  if has_origin; then
    check_not_behind
  fi

  for item in "${ITEMS[@]}"; do
    sync_item "$SRC" "$REPO" "$item" 1
  done

  git -C "$REPO" add -A
  if git -C "$REPO" diff --cached --quiet; then
    echo "nothing new"
  else
    git -C "$REPO" commit -q -m "sync from $(hostname -s) $(date '+%Y-%m-%d %H:%M')"
    committed=1
  fi

  if has_origin; then
    if git -C "$REPO" rev-parse -q --verify HEAD >/dev/null 2>&1; then
      # -u origin HEAD also works on a fresh `git init` + `git remote add` repo
      git -C "$REPO" push -u origin HEAD
    else
      echo "nothing to push yet"
    fi
  elif [ "$committed" = 1 ]; then
    echo "no remote yet; committed locally"
  fi
}

# Warn about /Users/... and ~/... paths in the "command" values of the pulled
# settings.json that do not exist on this machine. Other strings (permissions,
# notes) are not looked at. A path ends at a quote, whitespace, backslash or
# one of ; & | ), so "~/hook.py stop" checks ~/hook.py. Never fails the script.
warn_missing() {
  local f="$SRC/settings.json" re_cmd re_path sq="'" p path
  [ -f "$f" ] || return 0
  re_cmd='"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"'
  re_path="(/Users/|~/)[^$sq\"[:space:]\\\\;&|)]*"
  { grep -oE "$re_cmd" "$f" || true; } \
    | sed -E 's/^"command"[[:space:]]*:[[:space:]]*"//; s/"$//' \
    | { grep -oE "$re_path" || true; } \
    | sort -u | while IFS= read -r p; do
        path=$p
        case "$p" in
          "~/"*) path="$HOME/${p#"~/"}" ;;
        esac
        [ -e "$path" ] || echo "WARNING: missing $p"
      done
}

# List files that sit in a directory item on this laptop but not in the repo.
# Reads the pre-pull backup, which rsync already filtered with the usual
# excludes, so skills/synced, hooks/state, __pycache__ etc. never show. Only
# prints; deletes nothing.
report_local_only() {
  local backup=$1 item rel
  for item in "${ITEMS[@]}"; do
    [ -d "$backup/$item" ] || continue
    (cd "$backup/$item" && find . ! -type d -print) | sort | while IFS= read -r rel; do
      rel=${rel#./}
      [ -e "$REPO/$item/$rel" ] || [ -L "$REPO/$item/$rel" ] || echo "only on this laptop: $item/$rel"
    done
  done
}

do_pull() {
  local item backup stamp n=1
  [ -e "$REPO/.git" ] || die "$REPO is not a git repository"

  if has_origin; then
    git -C "$REPO" pull --ff-only
  fi

  # Unique folder even for two pulls in the same second: -2, -3, ... suffix.
  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$SRC/backups/sync-$stamp"
  while [ -e "$backup" ]; do
    n=$((n + 1))
    backup="$SRC/backups/sync-$stamp-$n"
  done
  mkdir -p "$backup"
  for item in "${ITEMS[@]}"; do
    sync_item "$SRC" "$backup" "$item" 0
  done
  echo "backup: $backup"

  for item in "${ITEMS[@]}"; do
    sync_item "$REPO" "$SRC" "$item" 0
  done

  report_local_only "$backup"
  warn_missing
  echo "done - restart Claude Code"
}

[ $# -eq 1 ] || usage
case "$1" in
  push) do_push ;;
  pull) do_pull ;;
  *) usage ;;
esac
