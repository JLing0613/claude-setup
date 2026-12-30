#!/usr/bin/env bash
# Tests for sync.sh. Builds fake "laptops" and a local bare git repo as origin
# under a temp dir; never touches the real ~/.claude or the real repo folder.
#
# Run:  /bin/bash tests/test_sync.sh
#       PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash tests/test_sync.sh   (openrsync)
set -u

HERE="$(cd "$(dirname "$0")" && pwd -P)"
SYNC="$HERE/../sync.sh"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
FAKEHOME="$TMP/home"
# The folder the repo used to sync memory from; it must never be copied now.
MEM_PROJ=projects/-Users-alex

# Hermetic git: no user/system config, fixed identity.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.invalid
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.invalid

PASS=0
FAIL=0
OUT=""
RC=0

ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

assert_file()   { if [ -f "$1" ]; then ok "$2"; else bad "$2 (missing file: $1)"; fi; }
assert_absent() { if [ ! -e "$1" ]; then ok "$2"; else bad "$2 (should not exist: $1)"; fi; }
assert_dir()    { if [ -d "$1" ]; then ok "$2"; else bad "$2 (missing dir: $1)"; fi; }
assert_same()   { if cmp -s "$1" "$2"; then ok "$3"; else bad "$3 (differs: $1 vs $2)"; fi; }
assert_eq()     { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
assert_has()    { if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else bad "$3 (output lacks '$2')"; fi; }
assert_lacks()  { if printf '%s\n' "$1" | grep -qF -- "$2"; then bad "$3 (output has '$2')"; else ok "$3"; fi; }

w() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }

# run_sync CLAUDE_DIR REPO_DIR MODE...   -> sets OUT (stdout+stderr) and RC
run_sync() {
  local c=$1 r=$2
  shift 2
  OUT=$(CLAUDE_DIR="$c" REPO_DIR="$r" HOME="$FAKEHOME" "$BASH" "$SYNC" "$@" 2>&1)
  RC=$?
}

# Same, but keeps stdout and stderr apart -> sets STDOUT, ERR and RC
run_sync_split() {
  local c=$1 r=$2 ef="$TMP/stderr.txt"
  shift 2
  STDOUT=$(CLAUDE_DIR="$c" REPO_DIR="$r" HOME="$FAKEHOME" "$BASH" "$SYNC" "$@" 2>"$ef")
  RC=$?
  ERR=$(cat "$ef")
}

# Laptop A: every item except statusline-context.py (a missing item must be
# skipped), plus its own keybindings.json and memory (never synced), plus files
# that must be excluded and look-alikes that must NOT be excluded.
build_a() {
  local d=$1
  # settings.json: only "command" values are scanned for paths. Permissions and
  # other strings mention missing paths too and must not produce warnings.
  mkdir -p "$d"
  cat > "$d/settings.json" <<EOF
{
  "A": 1,
  "permissions": {"allow": ["Read(~/Documents/**)", "Bash(/Users/nobody-zzz/perm-only.sh:*)"]},
  "note": "cd ~/x;ls /Users/nobody-zzz/note-only",
  "statusLine": {"type": "command", "command": "~/ok.sh"},
  "hooks": {"Stop": [
    {"hooks": [{"type": "command", "command": "~/ok.sh stop"}]},
    {"hooks": [{"type": "command", "command": "python3 ~/ok.sh --flag"}]},
    {"hooks": [{"type": "command", "command": "$EXISTING_ABS"}]},
    {"hooks": [{"type": "command", "command": "~/missing.sh"}]},
    {"hooks": [{"type": "command", "command": "bash '/Users/nobody-zzz/q.sh' --x"}]},
    {"hooks": [{"type": "command", "command": "'/Users/nobody-zzz/bin/hook' claude-hook"}]},
    {"hooks": [{"type": "command", "command": "/Users/nobody-zzz/dir/missing2.sh"}]},
    {"hooks": [{"type": "command", "command": "bash -c \"/Users/nobody-zzz/esc.sh\" --y"}]},
    {"hooks": [{"type": "command", "command": "~/ok.sh;/Users/nobody-zzz/after-semi.sh"}]},
    {"hooks": [{"type": "command", "command": "~/ok.sh && /Users/nobody-zzz/after-amp.sh"}]},
    {"hooks": [{"type": "command", "command": "~/ok.sh|/Users/nobody-zzz/after-pipe.sh"}]},
    {"hooks": [{"type": "command", "command": "(/Users/nobody-zzz/in-paren.sh)"}]}
  ]}
}
EOF
  w "$d/CLAUDE.md" "claude md from A"
  w "$d/keybindings.json" "keybindings of A"
  w "$d/agents/a.md" "agent a"
  w "$d/agents/b.md" "agent b"
  w "$d/agents/state.md" "named like the excluded hooks/state"
  w "$d/agents/__pycache__/x.pyc" "junk"
  w "$d/agents/.DS_Store" "junk"
  w "$d/agents/old.md.bak1" "junk"
  w "$d/agents/run.log" "junk"
  w "$d/skills/x/SKILL.md" "skill x"
  w "$d/skills/x/synced.md" "named like the excluded skills/synced"
  w "$d/skills/x/synced/inner.txt" "nested dir named synced"
  w "$d/skills/x/__pycache__/y.pyc" "junk"
  w "$d/skills/x/n.bak.old" "junk"
  w "$d/skills/synced/s.md" "managed by claude.ai account"
  w "$d/hooks/h.py" "print('hook')"
  w "$d/hooks/state.txt" "named like the excluded hooks/state"
  w "$d/hooks/sub/state/keep.txt" "nested dir named state"
  w "$d/hooks/state/st.json" "runtime state"
  w "$d/hooks/h.log" "junk"
  # memory and session logs of this laptop: not an item, so none of it may reach the repo
  w "$d/$MEM_PROJ/memory/MEMORY.md" "memory index"
  w "$d/$MEM_PROJ/memory/sub/note.md" "memory note"
  w "$d/$MEM_PROJ/memory/__pycache__/z.pyc" "junk"
  w "$d/$MEM_PROJ/other.jsonl" "session log, not an item"
}

# An /Users/... path that exists on this machine (macOS); elsewhere fall back
# to a ~ path that exists in FAKEHOME, so the "no warning" check stays valid.
EXISTING_ABS=/Users/Shared
[ -e "$EXISTING_ABS" ] || EXISTING_ABS='~/ok.sh'

PRESENT="settings.json CLAUDE.md agents/a.md agents/b.md agents/state.md skills/x/SKILL.md skills/x/synced.md skills/x/synced/inner.txt hooks/h.py hooks/state.txt hooks/sub/state/keep.txt"
ABSENT="keybindings.json statusline-context.py skills/synced agents/__pycache__ agents/.DS_Store agents/old.md.bak1 agents/run.log skills/x/__pycache__ skills/x/n.bak.old hooks/state hooks/h.log projects"

# ---------------------------------------------------------------- setup
mkdir -p "$FAKEHOME"
: > "$FAKEHOME/ok.sh"
printf 'rsync: %s\n' "$(rsync --version 2>&1 | head -1)"
printf 'bash:  %s\n' "$BASH_VERSION"

A="$TMP/laptopA/claude"
B="$TMP/laptopB/claude"
RA="$TMP/laptopA/repo"
RB="$TMP/laptopB/repo"
ORIGIN="$TMP/origin.git"

git init -q --bare -b main "$ORIGIN"
git clone -q "$ORIGIN" "$RA" 2>/dev/null
build_a "$A"

# ---------------------------------------------------------------- 1. push copies items, honours excludes
echo "== push copies items and honours excludes"
run_sync "$A" "$RA" push
assert_eq "$RC" "0" "push exits 0"
for f in $PRESENT; do assert_file "$RA/$f" "repo has $f"; done
for f in $PRESENT; do assert_same "$A/$f" "$RA/$f" "repo copy of $f is identical"; done
for f in $ABSENT; do assert_absent "$RA/$f" "repo lacks $f"; done
assert_eq "$(git -C "$RA" ls-files keybindings.json)" "" "keybindings.json is not tracked in the repo"
assert_eq "$(git -C "$ORIGIN" rev-list --count main 2>/dev/null)" "1" "origin has exactly 1 commit after push"
assert_eq "$(git -C "$RA" status --porcelain)" "" "repo is clean after push"
subject=$(git -C "$ORIGIN" log -1 --format=%s main 2>/dev/null)
if printf '%s\n' "$subject" | grep -Eq '^sync from [^ ]+ [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}$'; then
  ok "commit message is 'sync from <host> <date time>' ($subject)"
else
  bad "commit message format (got '$subject')"
fi

# ---------------------------------------------------------------- 2a. push with no changes
echo "== push with no changes"
run_sync "$A" "$RA" push
assert_eq "$RC" "0" "second push exits 0"
assert_has "$OUT" "nothing new" "second push prints 'nothing new'"
assert_eq "$(git -C "$ORIGIN" rev-list --count main)" "1" "no extra commit on origin"

# ---------------------------------------------------------------- 2b. push with no origin
echo "== push with no origin"
RC_REPO="$TMP/laptopC/repo"
git init -q -b main "$RC_REPO"
run_sync "$A" "$RC_REPO" push
assert_eq "$RC" "0" "push without origin exits 0"
assert_has "$OUT" "no remote yet; committed locally" "prints the no-remote message"
assert_eq "$(git -C "$RC_REPO" rev-list --count HEAD 2>/dev/null)" "1" "commit was made locally"
assert_file "$RC_REPO/CLAUDE.md" "local repo has CLAUDE.md"
run_sync "$A" "$RC_REPO" push
assert_has "$OUT" "nothing new" "no-origin repeat push prints 'nothing new'"

# ---------------------------------------------------------------- 3. deletions propagate
echo "== deleted files disappear from the repo"
rm "$A/agents/b.md"
rm "$A/skills/x/synced/inner.txt"
run_sync "$A" "$RA" push
assert_eq "$RC" "0" "push after deletes exits 0"
assert_absent "$RA/agents/b.md" "deleted agents/b.md is gone from repo"
assert_absent "$RA/skills/x/synced/inner.txt" "deleted skills/x/synced/inner.txt is gone from repo"
assert_file "$RA/agents/a.md" "untouched agents/a.md stays"
assert_eq "$(git -C "$ORIGIN" rev-list --count main)" "2" "origin has 2 commits"

# ---------------------------------------------------------------- 3b. --delete does not touch excluded paths
echo "== --delete leaves excluded paths in the repo alone"
RD="$TMP/laptopD/repo"
git init -q -b main "$RD"
w "$RD/hooks/state/marker" "m"
w "$RD/skills/synced/marker" "m"
w "$RD/agents/run.log" "m"
run_sync "$A" "$RD" push
assert_eq "$RC" "0" "push into repo with excluded leftovers exits 0"
assert_file "$RD/hooks/state/marker" "hooks/state/marker not deleted in repo"
assert_file "$RD/skills/synced/marker" "skills/synced/marker not deleted in repo"
assert_file "$RD/agents/run.log" "agents/run.log not deleted in repo"

# ---------------------------------------------------------------- 4. pull on laptop B
echo "== pull on a second laptop"
git clone -q "$ORIGIN" "$RB" 2>/dev/null
w "$B/settings.json" '{"laptop":"B"}'
w "$B/CLAUDE.md" "old claude md on B"
w "$B/agents/a.md" "old agent a on B"
w "$B/agents/b.md" "agent b that A has deleted"
w "$B/agents/local-only.md" "only on B"
w "$B/skills/synced/mine.md" "B synced skill"
w "$B/hooks/state/b.json" "B runtime state"
w "$B/$MEM_PROJ/memory/b-only.md" "only on B memory"
w "$B/agents/__pycache__/z.pyc" "junk"
w "$B/agents/x.log" "junk"
w "$B/agents/n.bak2" "junk"
w "$B/agents/.DS_Store" "junk"
run_sync "$B" "$RB" pull
PULL_OUT=$OUT
assert_eq "$RC" "0" "pull exits 0"
backup=$(printf '%s\n' "$PULL_OUT" | sed -n 's/^backup: //p' | head -1)
assert_has "$PULL_OUT" "done - restart Claude Code" "pull prints the restart hint"
case "$backup" in "$B"/backups/sync-*) ok "backup path printed under \$SRC/backups/sync-* ($backup)" ;; *) bad "backup path printed (got '$backup')" ;; esac
assert_eq "$(cat "$backup/settings.json" 2>/dev/null)" '{"laptop":"B"}' "backup holds the old settings.json"
assert_eq "$(cat "$backup/CLAUDE.md" 2>/dev/null)" "old claude md on B" "backup holds the old CLAUDE.md"
assert_eq "$(cat "$backup/agents/a.md" 2>/dev/null)" "old agent a on B" "backup holds the old agents/a.md"
assert_file "$backup/agents/local-only.md" "backup holds local-only file"
assert_absent "$backup/skills/synced" "backup omits skills/synced"
assert_absent "$backup/hooks/state" "backup omits hooks/state"
assert_absent "$backup/projects" "backup omits projects/ (memory is not an item)"
assert_same "$A/settings.json" "$B/settings.json" "pulled settings.json matches laptop A"
assert_same "$A/CLAUDE.md" "$B/CLAUDE.md" "pulled CLAUDE.md matches laptop A"
assert_same "$A/agents/a.md" "$B/agents/a.md" "pulled agents/a.md matches laptop A"
assert_same "$A/agents/state.md" "$B/agents/state.md" "pulled agents/state.md (anchoring)"
assert_same "$A/skills/x/synced.md" "$B/skills/x/synced.md" "pulled skills/x/synced.md (anchoring)"
assert_same "$A/hooks/sub/state/keep.txt" "$B/hooks/sub/state/keep.txt" "pulled hooks/sub/state/keep.txt (anchoring)"
assert_absent "$B/$MEM_PROJ/memory/MEMORY.md" "A's memory did not arrive on B"
assert_absent "$B/$MEM_PROJ/other.jsonl" "A's session log did not arrive on B"
assert_eq "$(cat "$B/$MEM_PROJ/memory/b-only.md")" "only on B memory" "B's own memory file is untouched"
assert_eq "$(cat "$B/agents/local-only.md")" "only on B" "local-only file survives pull"
assert_eq "$(cat "$B/agents/b.md")" "agent b that A has deleted" "pull has no --delete (b.md survives)"
assert_eq "$(cat "$B/skills/synced/mine.md")" "B synced skill" "skills/synced/mine.md on B is untouched"
assert_absent "$B/skills/synced/s.md" "A's skills/synced did not arrive on B"
assert_eq "$(cat "$B/hooks/state/b.json")" "B runtime state" "hooks/state/b.json on B is untouched"
assert_absent "$B/hooks/state/st.json" "A's hooks/state did not arrive on B"

echo "== pull lists files only on this laptop, deleting nothing"
only=$(printf '%s\n' "$PULL_OUT" | grep '^only on this laptop: ' | sort)
want=$(printf '%s\n' \
  "only on this laptop: agents/b.md" \
  "only on this laptop: agents/local-only.md" | sort)
assert_eq "$only" "$want" "lists exactly the local-only files (excluded paths never show)"
assert_file "$B/agents/x.log" "excluded local file x.log left alone"

# ---------------------------------------------------------------- 4b. keybindings.json is never pulled
echo "== pull never creates or overwrites keybindings.json"
RKB="$TMP/laptopKB/repo"
git init -q -b main "$RKB"
w "$RKB/CLAUDE.md" "claude md in the keybindings repo"
w "$RKB/keybindings.json" "keybindings that somehow sit in the repo"
KB1="$TMP/laptopKB1/claude"
KB2="$TMP/laptopKB2/claude"
mkdir -p "$KB1"
w "$KB2/keybindings.json" "keybindings of this laptop"
w "$KB2/CLAUDE.md" "claude md of this laptop"
run_sync "$KB1" "$RKB" pull
assert_eq "$RC" "0" "pull from a repo that has keybindings.json exits 0"
assert_same "$RKB/CLAUDE.md" "$KB1/CLAUDE.md" "other items are still pulled (CLAUDE.md matches the repo)"
assert_absent "$KB1/keybindings.json" "pull does not create keybindings.json on a laptop without one"
run_sync "$KB2" "$RKB" pull
assert_eq "$RC" "0" "pull onto a laptop with its own keybindings.json exits 0"
assert_same "$RKB/CLAUDE.md" "$KB2/CLAUDE.md" "other items are still pulled there too (CLAUDE.md replaced by the repo copy)"
assert_eq "$(cat "$KB2/keybindings.json")" "keybindings of this laptop" "pull leaves this laptop's keybindings.json unchanged"
bk=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p' | head -1)
assert_dir "$bk" "the pull printed a backup folder that exists ($bk)"
assert_eq "$(cat "$bk/CLAUDE.md" 2>/dev/null)" "claude md of this laptop" "that backup holds the laptop's CLAUDE.md"
assert_absent "$bk/keybindings.json" "the backup does not hold keybindings.json (it is not an item)"

# ---------------------------------------------------------------- 4c. a single-file item is copied when present
echo "== statusline-context.py is copied when present, in both directions"
RSC="$TMP/laptopSC/repo"
SC1="$TMP/laptopSC1/claude"
SC2="$TMP/laptopSC2/claude"
git init -q -b main "$RSC"
w "$SC1/statusline-context.py" "print('SC1')"
run_sync "$SC1" "$RSC" push
assert_eq "$RC" "0" "push of a laptop that has only statusline-context.py exits 0"
assert_same "$SC1/statusline-context.py" "$RSC/statusline-context.py" "push copies statusline-context.py into the repo"
mkdir -p "$SC2"
run_sync "$SC2" "$RSC" pull
assert_eq "$RC" "0" "pull of that repo exits 0"
assert_same "$RSC/statusline-context.py" "$SC2/statusline-context.py" "pull copies statusline-context.py onto the other laptop"

# ---------------------------------------------------------------- 4d. memory under projects/ is not synced
echo "== memory under projects/ is not synced, in either direction"
RMEM="$TMP/laptopMem/repo"
M1="$TMP/laptopMem1/claude"
M2="$TMP/laptopMem2/claude"
M3="$TMP/laptopMem3/claude"
git init -q -b main "$RMEM"
w "$M1/CLAUDE.md" "claude md on M1"
w "$M1/$MEM_PROJ/memory/MEMORY.md" "memory index on M1"
w "$M1/$MEM_PROJ/memory/sub/note.md" "memory note on M1"
w "$M1/$MEM_PROJ/other.jsonl" "session log on M1"
run_sync "$M1" "$RMEM" push
assert_eq "$RC" "0" "push of a laptop that has memory exits 0"
assert_file "$RMEM/CLAUDE.md" "the other items are still pushed"
assert_absent "$RMEM/projects" "push copies nothing from projects/ into the repo (no projects/ folder)"
assert_eq "$(git -C "$RMEM" ls-files projects)" "" "nothing under projects/ is tracked in the repo"
# a repo that still holds a projects/ folder (an old checkout) must not reach the laptop
w "$RMEM/$MEM_PROJ/memory/from-repo.md" "memory an old repo still holds"
w "$M2/$MEM_PROJ/memory/MEMORY.md" "memory index on M2"
w "$M2/$MEM_PROJ/memory/b-only.md" "memory only on M2"
mem_before=$(cd "$M2/projects" && find . -type f -exec cksum {} + | sort)
run_sync "$M2" "$RMEM" pull
assert_eq "$RC" "0" "pull onto a laptop that has memory exits 0"
assert_same "$RMEM/CLAUDE.md" "$M2/CLAUDE.md" "the other items are still pulled"
mem_after=$(cd "$M2/projects" && find . -type f -exec cksum {} + | sort)
assert_eq "$mem_after" "$mem_before" "pull leaves everything under this laptop's projects/ unchanged"
assert_absent "$M2/$MEM_PROJ/memory/from-repo.md" "a projects/ file in the repo is not pulled onto the laptop"
assert_lacks "$OUT" "only on this laptop: projects/" "pull does not list the laptop's memory as local-only"
bk=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p' | head -1)
assert_absent "$bk/projects" "the backup does not hold projects/ (it is not an item)"
mkdir -p "$M3"
run_sync "$M3" "$RMEM" pull
assert_eq "$RC" "0" "pull onto a laptop without projects/ exits 0"
assert_absent "$M3/projects" "pull does not create projects/ on a laptop that has none"

# ---------------------------------------------------------------- 5. warnings for missing command paths
echo "== pull warns about missing command paths and still exits 0"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/dir/missing2.sh" "warns for missing /Users path"
assert_has "$PULL_OUT" "WARNING: missing ~/missing.sh" "warns for missing ~/ path"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/q.sh" "single quote ends a path"
assert_lacks "$PULL_OUT" "WARNING: missing ~/ok.sh" "no warning for existing ~/ok.sh (args after path ignored)"
assert_lacks "$PULL_OUT" "WARNING: missing /Users/Shared" "no warning for an existing /Users/... path"
assert_lacks "$PULL_OUT" "--x" "arguments after a path are not part of the path"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/bin/hook" "quoted command path warns"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/esc.sh" "path inside escaped quotes warns"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/after-semi.sh" "; ends a path"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/after-amp.sh" "& ends a path"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/after-pipe.sh" "| ends a path"
assert_has "$PULL_OUT" "WARNING: missing /Users/nobody-zzz/in-paren.sh" ") ends a path"
assert_lacks "$PULL_OUT" "Documents" "permissions entry Read(~/Documents/**) does not warn"
assert_lacks "$PULL_OUT" "perm-only" "permissions entry with a /Users path does not warn"
assert_lacks "$PULL_OUT" "note-only" "non-command string with a /Users path does not warn"
assert_lacks "$PULL_OUT" "WARNING: missing ~/x" "non-command string 'cd ~/x;ls' does not warn"
got_warn=$(printf '%s\n' "$PULL_OUT" | grep '^WARNING:' | sort)
want_warn=$(printf '%s\n' \
  "WARNING: missing ~/missing.sh" \
  "WARNING: missing /Users/nobody-zzz/q.sh" \
  "WARNING: missing /Users/nobody-zzz/bin/hook" \
  "WARNING: missing /Users/nobody-zzz/dir/missing2.sh" \
  "WARNING: missing /Users/nobody-zzz/esc.sh" \
  "WARNING: missing /Users/nobody-zzz/after-semi.sh" \
  "WARNING: missing /Users/nobody-zzz/after-amp.sh" \
  "WARNING: missing /Users/nobody-zzz/after-pipe.sh" \
  "WARNING: missing /Users/nobody-zzz/in-paren.sh" | sort)
assert_eq "$got_warn" "$want_warn" "the warnings are exactly the missing command paths"

# ---------------------------------------------------------------- 6. second pull is fast-forward; diverged repo fails safely
echo "== later pull fast-forwards; diverged repo aborts before overwriting"
w "$A/CLAUDE.md" "claude md from A, second edition, longer"
run_sync "$A" "$RA" push
assert_eq "$RC" "0" "A pushes a change"
sleep 1
run_sync "$B" "$RB" pull
assert_eq "$RC" "0" "second pull exits 0"
assert_same "$A/CLAUDE.md" "$B/CLAUDE.md" "B received A's new CLAUDE.md"
assert_eq "$(ls -d "$B"/backups/sync-* | wc -l | tr -d ' ')" "2" "each pull made its own backup dir"

w "$RB/local-commit.txt" "diverge"
git -C "$RB" add -A
git -C "$RB" commit -q -m "local only"
w "$A/CLAUDE.md" "claude md from A, third edition, even longer than before"
run_sync "$A" "$RA" push
sleep 1
before=$(cat "$B/CLAUDE.md")
run_sync "$B" "$RB" pull
if [ "$RC" -ne 0 ]; then ok "pull of a diverged repo exits non-zero (rc=$RC)"; else bad "pull of a diverged repo should fail"; fi
assert_eq "$(cat "$B/CLAUDE.md")" "$before" "CLAUDE.md on B untouched after failed pull"
assert_eq "$(ls -d "$B"/backups/sync-* | wc -l | tr -d ' ')" "2" "failed pull made no backup"

# ---------------------------------------------------------------- 6b. pull without any remote
echo "== pull works from a repo with no origin"
E="$TMP/laptopE/claude"
mkdir -p "$E"
run_sync "$E" "$RC_REPO" pull
assert_eq "$RC" "0" "pull without origin exits 0"
assert_file "$E/CLAUDE.md" "CLAUDE.md copied into empty SRC"
assert_has "$OUT" "done - restart Claude Code" "restart hint printed"

# ---------------------------------------------------------------- 6c. first push after git init + remote add (no upstream yet)
echo "== first push from a fresh 'git init' repo with a freshly added origin"
ORIGIN2="$TMP/origin2.git"
RF="$TMP/laptopF/repo"
git init -q --bare -b main "$ORIGIN2"
git init -q -b main "$RF"
git -C "$RF" remote add origin "$ORIGIN2"
run_sync "$A" "$RF" push
assert_eq "$RC" "0" "first push (no upstream configured) exits 0"
assert_eq "$(git -C "$ORIGIN2" rev-list --count main 2>/dev/null)" "1" "origin2 has the commit on main"
assert_eq "$(git -C "$RF" rev-parse --abbrev-ref 'main@{upstream}' 2>/dev/null)" "origin/main" "local main tracks origin/main"
assert_file "$RF/CLAUDE.md" "fresh repo has CLAUDE.md"
w "$A/CLAUDE.md" "claude md from A, fourth edition, longest of all so far"
run_sync "$A" "$RF" push
assert_eq "$RC" "0" "second push from that repo exits 0"
assert_eq "$(git -C "$ORIGIN2" rev-list --count main 2>/dev/null)" "2" "origin2 has both commits"
run_sync "$A" "$RF" push
assert_has "$OUT" "nothing new" "push with no changes still prints 'nothing new'"
assert_eq "$RC" "0" "no-change push to an existing upstream exits 0"

# ---------------------------------------------------------------- 6d. two pulls in the same second keep separate backups
echo "== two pulls in the same second get distinct backup folders"
# A date shim pins the backup timestamp so both pulls hit the same second.
mkdir -p "$TMP/shim"
cat > "$TMP/shim/date" <<'SHIM'
#!/bin/sh
if [ "$*" = "+%Y%m%d-%H%M%S" ]; then echo 20260101-000000; else exec /bin/date "$@"; fi
SHIM
chmod +x "$TMP/shim/date"
G="$TMP/laptopG/claude"
RG="$TMP/laptopG/repo"
git clone -q "$ORIGIN" "$RG" 2>/dev/null
w "$G/settings.json" '{"laptop":"G"}'
SAVE_PATH=$PATH
PATH="$TMP/shim:$PATH"
run_sync "$G" "$RG" pull
RC1=$RC
first=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p' | head -1)
run_sync "$G" "$RG" pull
RC2=$RC
second=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p' | head -1)
run_sync "$G" "$RG" pull
RC3=$RC
third_out=$OUT
third=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p' | head -1)
PATH=$SAVE_PATH
assert_eq "$RC1$RC2$RC3" "000" "three same-second pulls all exit 0"
assert_lacks "$third_out" "only on this laptop" "nothing printed when no file is local-only"
assert_eq "$(ls -d "$G"/backups/sync-* 2>/dev/null | wc -l | tr -d ' ')" "3" "three backup folders exist"
if [ -n "$first" ] && [ "$first" != "$second" ] && [ "$second" != "$third" ] && [ "$first" != "$third" ]; then
  ok "the three printed backup paths are distinct"
else
  bad "the three printed backup paths are distinct (got '$first' '$second' '$third')"
fi
assert_eq "$(cat "$first/settings.json" 2>/dev/null)" '{"laptop":"G"}' "first backup still holds the original settings.json"
assert_same "$A/settings.json" "$second/settings.json" "second backup holds the already-pulled settings.json"

# ---------------------------------------------------------------- 6e. pull refuses a folder that is not a git repo
echo "== pull dies when the repo folder has no .git"
NOGIT="$TMP/nogit/repo"
H="$TMP/laptopH/claude"
w "$NOGIT/CLAUDE.md" "must not be copied"
w "$H/CLAUDE.md" "mine"
run_sync "$H" "$NOGIT" pull
assert_eq "$RC" "1" "pull without .git exits 1"
assert_has "$OUT" "not a git repository" "pull without .git says why"
assert_absent "$H/backups" "no backup folder created"
assert_eq "$(cat "$H/CLAUDE.md")" "mine" "SRC untouched"
err=$(CLAUDE_DIR="$H" REPO_DIR="$NOGIT" HOME="$FAKEHOME" "$BASH" "$SYNC" pull 2>&1 >/dev/null)
assert_has "$err" "not a git repository" "the message goes to stderr"
out=$(CLAUDE_DIR="$H" REPO_DIR="$NOGIT" HOME="$FAKEHOME" "$BASH" "$SYNC" pull 2>/dev/null)
assert_eq "$out" "" "nothing on stdout"
run_sync "$H" "$TMP/does-not-exist" pull
assert_eq "$RC" "1" "pull with a missing repo folder exits 1"
assert_absent "$H/backups" "still no backup folder"

# ---------------------------------------------------------------- 6f. push to an origin when there is no commit yet
echo "== push skips git push when the repo has no commit yet"
ORIGIN3="$TMP/origin3.git"
RI="$TMP/laptopI/repo"
EMPTY="$TMP/laptopI/claude"
git init -q --bare -b main "$ORIGIN3"
git init -q -b main "$RI"
git -C "$RI" remote add origin "$ORIGIN3"
mkdir -p "$EMPTY"
run_sync "$EMPTY" "$RI" push
assert_eq "$RC" "0" "push with origin but no commit exits 0"
assert_has "$OUT" "nothing to push yet" "prints 'nothing to push yet'"
assert_lacks "$OUT" "fatal" "no git error shown"
assert_lacks "$OUT" "error:" "no error shown"
assert_eq "$(git -C "$ORIGIN3" rev-list --all --count)" "0" "origin3 is still empty"

# ---------------------------------------------------------------- 6g. push refuses when the other laptop pushed first
echo "== stale clone: push refuses, then pull + push recovers"
SELF_PATH="$(cd "$HERE/.." && pwd -P)/sync.sh"
ORIGIN4="$TMP/origin4.git"
J="$TMP/laptopJ/claude"
RJ="$TMP/laptopJ/repo"
K="$TMP/laptopK/claude"
RK="$TMP/laptopK/repo"
git init -q --bare -b main "$ORIGIN4"
git clone -q "$ORIGIN4" "$RJ" 2>/dev/null
build_a "$J"
run_sync "$J" "$RJ" push
assert_eq "$RC" "0" "J's first push exits 0"
git clone -q "$ORIGIN4" "$RK" 2>/dev/null
build_a "$K"
w "$J/CLAUDE.md" "claude md from J, newer"
run_sync "$J" "$RJ" push
assert_eq "$RC" "0" "J pushes newer settings"
assert_eq "$(git -C "$ORIGIN4" rev-list --count main)" "2" "origin4 has 2 commits"
w "$K/CLAUDE.md" "claude md edited on K while its clone is stale, longer"
w "$K/agents/k-new.md" "new agent on K"
head_before=$(git -C "$RK" rev-parse HEAD)
run_sync_split "$K" "$RK" push
want_msg=$(printf '%s\n' \
  "error: your other laptop pushed newer settings." \
  "run: $SELF_PATH pull   (your current files are backed up first)" \
  "then redo your change and push again.")
assert_eq "$RC" "1" "stale push exits 1"
assert_eq "$ERR" "$want_msg" "stale push prints exactly the three-line message on stderr"
assert_eq "$STDOUT" "" "stale push prints nothing on stdout"
assert_eq "$(git -C "$RK" rev-parse HEAD)" "$head_before" "stale push made no commit"
assert_eq "$(git -C "$RK" status --porcelain)" "" "stale push left the repo working tree unchanged"
assert_absent "$RK/agents/k-new.md" "stale push copied nothing into the repo"
assert_eq "$(cat "$RK/CLAUDE.md")" "claude md from A" "repo CLAUDE.md untouched by stale push"
run_sync "$K" "$RK" pull
assert_eq "$RC" "0" "K pull succeeds after the refusal"
assert_eq "$(cat "$K/CLAUDE.md")" "claude md from J, newer" "K got J's newer CLAUDE.md"
backup=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p' | head -1)
assert_eq "$(cat "$backup/CLAUDE.md")" "claude md edited on K while its clone is stale, longer" "K's own edit is in the backup"
assert_file "$K/agents/k-new.md" "K's local-only agent survived the pull"
w "$K/CLAUDE.md" "claude md redone on K after the pull, longer still than before"
run_sync "$K" "$RK" push
assert_eq "$RC" "0" "K push after pull exits 0"
assert_eq "$(git -C "$ORIGIN4" rev-list --count main)" "3" "origin4 has K's commit"
assert_eq "$(git -C "$ORIGIN4" show main:CLAUDE.md)" "claude md redone on K after the pull, longer still than before" "origin has K's redone change"
if git -C "$ORIGIN4" cat-file -e main:agents/k-new.md 2>/dev/null; then ok "origin has K's new agent"; else bad "origin has K's new agent"; fi

# A clone made while origin was still empty has no commit at all; it is behind too.
echo "== stale clone with no commit of its own is refused as well"
ORIGIN6="$TMP/origin6.git"
P1="$TMP/laptopP1/claude"
RP1="$TMP/laptopP1/repo"
P2="$TMP/laptopP2/claude"
RP2="$TMP/laptopP2/repo"
git init -q --bare -b main "$ORIGIN6"
git clone -q "$ORIGIN6" "$RP1" 2>/dev/null
git clone -q "$ORIGIN6" "$RP2" 2>/dev/null
build_a "$P1"
build_a "$P2"
run_sync "$P1" "$RP1" push
assert_eq "$RC" "0" "P1 pushes first"
run_sync_split "$P2" "$RP2" push
assert_eq "$RC" "1" "push from a clone with no commit exits 1 when origin has commits"
assert_has "$ERR" "your other laptop pushed newer settings." "same message"
assert_absent "$RP2/CLAUDE.md" "nothing copied into the repo"

# ---------------------------------------------------------------- 6h. an ahead-only repo still pushes its pending commit
echo "== pending local commit (earlier push failed) gets pushed"
ORIGIN5="$TMP/origin5.git"
L="$TMP/laptopL/claude"
RL="$TMP/laptopL/repo"
git init -q --bare -b main "$ORIGIN5"
git clone -q "$ORIGIN5" "$RL" 2>/dev/null
build_a "$L"
run_sync "$L" "$RL" push
assert_eq "$RC" "0" "L's first push exits 0"
mkdir -p "$ORIGIN5/hooks"
printf '#!/bin/sh\nexit 1\n' > "$ORIGIN5/hooks/pre-receive"
chmod +x "$ORIGIN5/hooks/pre-receive"
w "$L/CLAUDE.md" "claude md on L, edit one, longer than before"
run_sync "$L" "$RL" push
if [ "$RC" -ne 0 ]; then ok "push rejected by the origin exits non-zero"; else bad "push rejected by the origin exits non-zero"; fi
assert_eq "$(git -C "$RL" rev-list --count origin/main..HEAD)" "1" "one commit is pending locally"
rm "$ORIGIN5/hooks/pre-receive"
run_sync "$L" "$RL" push
assert_eq "$RC" "0" "next push exits 0"
assert_has "$OUT" "nothing new" "nothing new to copy"
assert_eq "$(git -C "$ORIGIN5" rev-list --count main)" "2" "the pending commit reached origin5"
assert_eq "$(git -C "$ORIGIN5" rev-parse main)" "$(git -C "$RL" rev-parse HEAD)" "origin5 main equals local HEAD"
w "$L/CLAUDE.md" "claude md on L, edit two, longer than before again"
run_sync "$L" "$RL" push
assert_eq "$RC" "0" "later push with a new change exits 0"
assert_eq "$(git -C "$ORIGIN5" rev-list --count main)" "3" "origin5 has 3 commits"

# ---------------------------------------------------------------- 6i. fetch failure stops the push before anything is copied
echo "== push dies when origin cannot be fetched"
w "$L/CLAUDE.md" "claude md on L, edit three, origin unreachable now"
w "$L/agents/l-new.md" "new agent on L"
mv "$ORIGIN5" "$ORIGIN5.away"
head_before=$(git -C "$RL" rev-parse HEAD)
run_sync_split "$L" "$RL" push
assert_eq "$RC" "1" "push with unreachable origin exits 1"
assert_has "$ERR" "error:" "an error message is printed on stderr"
assert_has "$ERR" "git fetch failed" "the message says the fetch failed"
assert_eq "$(git -C "$RL" rev-parse HEAD)" "$head_before" "no commit made"
assert_eq "$(git -C "$RL" status --porcelain)" "" "repo working tree unchanged"
assert_absent "$RL/agents/l-new.md" "nothing copied into the repo"
mv "$ORIGIN5.away" "$ORIGIN5"
run_sync "$L" "$RL" push
assert_eq "$RC" "0" "push works again once origin is back"
assert_eq "$(git -C "$ORIGIN5" rev-list --count main)" "4" "origin5 has the new commit"

# ---------------------------------------------------------------- 7. usage
echo "== bad arguments"
run_sync "$A" "$RA"
assert_eq "$RC" "1" "no argument exits 1"
assert_has "$OUT" "Usage" "no argument prints usage"
run_sync "$A" "$RA" bogus
assert_eq "$RC" "1" "unknown argument exits 1"
assert_has "$OUT" "Usage" "unknown argument prints usage"
run_sync "$A" "$RA" push extra
assert_eq "$RC" "1" "extra argument exits 1"

# ---------------------------------------------------------------- summary
echo
echo "passed: $PASS  failed: $FAIL"
if [ "$FAIL" -eq 0 ]; then exit 0; else exit 1; fi
