#!/usr/bin/env python3
"""Review lock for everyday Claude Code sessions: changed code gets a reviewer's check before the session ends.

  review_hook.py stop      Stop hook: a full-tier session (not Sonnet/Haiku) may not finish while code it changed
                           has no complete review after the change; it is told to call the `reviewer` agent.
  review_hook.py subagent  SubagentStop hook: the `reviewer` agent may not finish until it gives one verdict line per
                           numbered done-item in its brief (in its text or in the report it hands back); the finished
                           review is recorded once for the Stop hook.

"Code it changed" (main session and its sub-agents except the reviewer, after the start of the last complete review):
  - Edit/Write/MultiEdit/NotebookEdit calls that succeeded, on code or config files that still exist;
  - code files a shell command named (paths and globs, also after `cd dir`), or any code file under its folder for
    bulk commands (find -exec, xargs, sed -i, patch, formatters), whose file time falls inside that command's run
    (failed commands too: an edit can be followed by failing tests; background commands: their first 5 minutes).
  Shell checks share SCAN_SECONDS per run, newest commands first; one glob gets at most a quarter of it. Globs are
  matched one folder part at a time, as the shell does; bulk commands walk each folder once (dot folders and PRUNE
  names skipped); `**` and bulk walks never start from /, a folder right under /, or ~; temp and job folders are
  never scanned.
Read-only commands on files someone else changed don't count (their file time is outside the run).
No model, no network, standard library only. Fails open: any error lets Claude stop and is logged.
State: $REVIEW_HOOK_HOME (default ~/.claude/hooks)/state/<session>.json; log: review-hook.log next to it.
"""
import contextlib
import fnmatch
import glob
import hashlib
import json
import os
import re
import sys
import tempfile
import time
import traceback
from datetime import datetime

try:
    import fcntl
except ImportError:  # not on Unix: run without the lock
    fcntl = None

HOME_DIR = os.environ.get("REVIEW_HOOK_HOME", os.path.expanduser("~/.claude/hooks"))
STATE_DIR = os.path.join(HOME_DIR, "state")
LOG = os.path.join(HOME_DIR, "review-hook.log")

CODE_EXT = {".py", ".ipynb", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".vue", ".svelte", ".html", ".css",
            ".scss", ".sh", ".bash", ".zsh", ".ps1", ".go", ".rs", ".java", ".kt", ".scala", ".rb", ".php", ".pl",
            ".lua", ".r", ".c", ".h", ".cpp", ".hpp", ".cs", ".swift", ".dart", ".sql", ".mk"}
CODE_NAMES = {"Makefile", "Dockerfile", "CMakeLists.txt", "Justfile"}
DATA_EXT = {".json", ".yaml", ".yml", ".toml", ".ini", ".cfg"}  # counted only via the edit tools
EDIT_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
HANDBACK_TOOLS = {"SubagentHandback"}  # a sub-agent hands its report to its caller in this call's "message"
PRUNE = {"node_modules", "venv", "__pycache__", "dist", "build", "site-packages", "graphify-out"}
BULK = re.compile(r"find\b.*-exec|\bxargs\b|\bsed\s+(-[a-zA-Z]*\s+)*-i|\bperl\s+-[a-zA-Z]*i|\bpatch\b|"
                  r"\bgit\s+apply\b|\bblack\b|\bruff\b.*(--fix|\bformat\b)|\bprettier\b.*--write|"
                  r"\beslint\b.*--fix|\bisort\b|\bautopep8\b|\bgofmt\b.*-w|\brustfmt\b|\bclang-format\b.*-i")
WORD = re.compile(r"[^\s;&|<>()`'\"=,{}]+")
CD = re.compile(r"(?:^|[;&|(\n])\s*(?:cd|pushd)\s+(\"[^\"]+\"|'[^']+'|[^\s;&|)]+)")
LIGHT_MODELS = ("sonnet", "haiku")
PAUSE_PHRASE = "review later"
INJECTED = ("<", "Another Claude session", "[SYSTEM", "[Request interrupted", "This session is being continued")
TYPED_COMMAND = ("<command-name>", "<command-message>")  # a slash command the admin typed
PASTED = re.compile(r"</?pasted_content\b[^>]*>")  # text the admin pasted: typed, though it starts with "<"
LOCAL_OUTPUT = "<local-command-stdout>"  # follows a command Claude Code runs itself (/effort, /model, /compact)
COMMAND_NAME = re.compile(r"<command-name>\s*(/[^<\s]+)")
WILD = "*?["
FINAL_STATUS = {"completed", "complete", "done", "finished", "failed", "error", "killed", "stopped", "cancelled",
                "canceled", "timeout", "timed_out"}
MAX_REVIEWS = 3          # reviews per user request before the hook stops asking
MAX_BLOCKS = 6           # asks per user request without a review: then let it stop (logged)
MAX_VERDICT_BLOCKS = 2   # times the reviewer is sent back for missing verdicts
STALE_RUNNING = 15 * 60  # a reviewer with no completion after this is no longer "running"
SCAN_SECONDS = float(os.environ.get("REVIEW_HOOK_SCAN_SECONDS") or 2.0)  # all walks of one run (tests set it)
BACKGROUND_WINDOW = 5 * 60  # a background command's changes: its first 5 minutes
STATE_DAYS = 14
LOG_MAX = 2_000_000
TAIL_BYTES = 30_000_000  # very long transcripts: only the last 30 MB is read
COMMAND_MAX = 200_000    # characters of one shell command searched for file names
PATH_MAX = 4096          # no longer path names a file (macOS: 1024)

ITEM = re.compile(r"^\s*[*>-]?\s*\**(\d+)\**\s*[.)]\s+\S")
LABEL = re.compile(r"^(#|\**[A-Za-z][\w /()-]{0,40}\**\s*:)")  # a heading or "Evidence:" ends the done-items list
VERDICT = re.compile(r"^[\s*>-]*\**(\d+)[\s.):*\-–—]*(PASS|FAIL|CAN['’]?T TELL|CANNOT TELL)\b", re.M | re.I)


def now():
    return time.time()


def ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
    except (TypeError, ValueError):
        return None


def norm(text):
    return re.sub(r"\s+", " ", text or "").strip()


def read_jsonl(path, tail=None):
    """Rows of a JSONL file; with `tail`, only its last `tail` bytes (older changes were asked about at earlier turns)."""
    rows = []
    if not path or not os.path.isfile(path):
        return rows
    with open(path, encoding="utf-8", errors="replace") as f:
        if tail and os.path.getsize(path) > tail:
            f.seek(os.path.getsize(path) - tail)
            f.readline()  # skip the partial line
        for line in f:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict):
                rows.append(row)
    return rows


def text_blocks(content):
    if isinstance(content, str):
        return [content]
    if isinstance(content, list):
        return [c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text"]
    return []


def text_of(content):
    return "\n".join(text_blocks(content))


def tool_uses(rows, since=0.0):
    """(time, tool_use block, the row's cwd) for assistant tool calls at or after `since`."""
    for r in rows:
        if r.get("type") != "assistant":
            continue
        t = ts(r.get("timestamp")) or 0.0
        if t < since:
            continue
        for c in (r.get("message") or {}).get("content") or []:
            if isinstance(c, dict) and c.get("type") == "tool_use":
                yield t, c, r.get("cwd")


def tool_results(rows):
    """tool_use_id -> (time of its result, is_error)."""
    out = {}
    for r in rows:
        content = (r.get("message") or {}).get("content") if r.get("type") == "user" else None
        if isinstance(content, list):
            for c in content:
                if isinstance(c, dict) and c.get("type") == "tool_result":
                    out[c.get("tool_use_id")] = (ts(r.get("timestamp")) or 0.0, bool(c.get("is_error")))
    return out


@contextlib.contextmanager
def state_lock(sid):
    """One hook at a time per session changes its state file."""
    os.makedirs(STATE_DIR, exist_ok=True)
    if fcntl is None:
        yield
        return
    with open(os.path.join(STATE_DIR, f"{sid}.lock"), "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:  # another hook holds it: log that (the tests wait for this line), then wait
            log({"note": "lock wait", "session": sid[:8]})
            fcntl.flock(f, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def load_state(sid):
    try:
        with open(os.path.join(STATE_DIR, f"{sid}.json")) as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    if not isinstance(st, dict):
        st = {}
    for key, empty in (("reviews", []), ("blocks", []), ("verdict_blocks", {})):
        st.setdefault(key, empty)
    return st


def save_state(sid, st):
    os.makedirs(STATE_DIR, exist_ok=True)
    path = os.path.join(STATE_DIR, f"{sid}.json")
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, path)


def log(entry):
    try:
        os.makedirs(HOME_DIR, exist_ok=True)
        if os.path.exists(LOG) and os.path.getsize(LOG) > LOG_MAX:
            os.replace(LOG, LOG + ".1")
        with open(LOG, "a") as f:
            f.write(json.dumps({"t": datetime.now().isoformat(timespec="seconds"), **entry}) + "\n")
    except OSError:
        pass


def clean_old_state():
    """At most once a day: remove state and lock files older than STATE_DAYS."""
    try:
        marker = os.path.join(STATE_DIR, ".last-clean")
        if os.path.exists(marker) and now() - os.path.getmtime(marker) < 86400:
            return
        os.makedirs(STATE_DIR, exist_ok=True)
        cutoff = now() - STATE_DAYS * 86400
        for name in os.listdir(STATE_DIR):
            path = os.path.join(STATE_DIR, name)
            if name != ".last-clean" and os.path.getmtime(path) < cutoff:
                os.remove(path)
        with open(marker, "w"):
            pass
    except OSError:
        pass


def finish(decision, kind, ctx, reason=None, message=None):
    log({**ctx, "decision": decision, "kind": kind})
    out = {}
    if decision == "block":
        out = {"decision": "block", "reason": reason}
    elif message:
        out = {"systemMessage": message}
    if out:
        print(json.dumps(out))
    sys.exit(0)


def session_of(inp):
    """The main session's id: its transcript's file name (SubagentStop also gets the main transcript_path)."""
    stem = os.path.splitext(os.path.basename(inp.get("transcript_path") or ""))[0]
    return stem or inp.get("session_id") or "unknown"


# ---------- Stop ----------

def last_model(rows):
    for r in reversed(rows):
        if r.get("type") == "assistant":
            model = str((r.get("message") or {}).get("model") or "").lower()
            if model and not model.startswith("<"):
                return model
    return ""


def genuine_text(row):
    """The text the admin typed in a user row: no meta rows, notifications, other sessions' messages, interrupts or
    summaries (a slash command or pasted text counts, though it starts with "<")."""
    if row.get("type") != "user" or row.get("isMeta"):
        return ""
    blocks = [b for b in text_blocks((row.get("message") or {}).get("content"))
              if b.strip() and (b.lstrip().startswith(TYPED_COMMAND) or PASTED.match(b.lstrip())
                                or not b.lstrip().startswith(INJECTED))]
    return "\n".join(blocks)


def local_output(row):
    """A row Claude Code adds after a command it runs itself (/effort, /model, /compact, /clear ...)."""
    if row.get("type") == "system":
        return row.get("subtype") == "local_command"
    return any(b.lstrip().startswith(LOCAL_OUTPUT) for b in text_blocks((row.get("message") or {}).get("content")))


def last_prompt(rows):
    """The admin's latest prompt (full text) and its time. Claude Code keeps it in a 'last-prompt' row, whitespace
    collapsed, paste tags dropped, cut at 200 characters + '…'; the full text and time come from the matching user
    row. A slash command typed later counts as the latest prompt, unless Claude Code ran it itself (an output row
    follows it; then the plain "/name" copy it wrote before is skipped too); a newer typed row still wins over it.
    Fallback: the latest genuine user row."""
    want = next((str(r.get("lastPrompt") or "") for r in reversed(rows) if r.get("type") == "last-prompt"), "")
    cut = want.endswith("…")
    key = norm(want[:-1] if cut else want)
    fallback, after, local = None, {}, []
    for r in reversed(rows):
        text, nxt = genuine_text(r), after
        if r.get("type") in ("user", "assistant", "system"):
            after = r
        if not text:
            continue
        if text.lstrip().startswith(TYPED_COMMAND):
            if local_output(nxt):
                local += COMMAND_NAME.findall(text)
                continue
            return fallback or (text, ts(r.get("timestamp")) or 0.0)
        word = norm(text).split(" ")[0]
        if word in local:
            local.remove(word)
            continue
        flat = [norm(PASTED.sub("", t)) for t in [text] + text_blocks((r.get("message") or {}).get("content"))]
        if key and any(f.startswith(key) if cut else f == key for f in flat):
            return text, ts(r.get("timestamp")) or 0.0
        if fallback is None:
            fallback = (text, ts(r.get("timestamp")) or 0.0)
    return fallback or (want, 0.0)


def excluded_roots(inp):
    home = os.path.expanduser("~")
    roots = [inp.get("scratchpad_dir"), os.path.join(home, ".claude", "projects"), os.path.join(home, ".claude", "jobs"),
             "/tmp", "/private/tmp", "/var/folders", "/private/var/folders", tempfile.gettempdir()]
    return tuple(os.path.realpath(r) + os.sep for r in roots if r)


def is_code(path, data_too=False):
    name = os.path.basename(path)
    ext = os.path.splitext(name)[1].lower()
    return name in CODE_NAMES or ext in CODE_EXT or (data_too and ext in DATA_EXT)


def mtime(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        return None


def walk_allowed(root):
    """Folder walks never start from /, a folder right under / (/Users, /System, /var ...; also through a link such
    as /var -> /private/var) or ~: far too big for a hook."""
    real = os.path.realpath(root)
    depth = min(len([p for p in path.split(os.sep) if p]) for path in (os.path.normpath(root), real))
    return depth >= 2 and real != os.path.realpath(os.path.expanduser("~"))


def code_times(root, deadline, walked):
    """(path, file time) of each code file under `root`, for bulk commands (dot folders and PRUNE names skipped).
    One walk per folder per run, kept in `walked`: a folder inside one already walked reuses that walk, unless the
    walk skipped it; it stops at `deadline`."""
    root = os.path.realpath(root)
    if not walk_allowed(root):
        return []
    up = root
    while up not in walked and os.path.dirname(up) != up:
        up = os.path.dirname(up)
    if up == root and up in walked:
        return walked[root]
    if up in walked:
        rel = os.path.relpath(root, up).split(os.sep)
        if not any(p in PRUNE or p.startswith(".") for p in rel):
            return [(p, m) for p, m in walked[up] if p.startswith(root + os.sep)]
    items = walked[root] = []
    if now() > deadline:
        return items
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in PRUNE and not d.startswith(".")]
        for name in filenames:
            path = os.path.join(dirpath, name)
            m = mtime(path) if is_code(path) else None
            if m is not None:
                items.append((path, m))
        if now() > deadline:
            log({"mode": "stop", "note": "scan cut", "root": root})
            break
    return items


def listing(base, listed):
    """(name, is a folder) of each entry in folder `base`, read once per run (kept in `listed`)."""
    if base not in listed:
        try:
            with os.scandir(base) as entries:
                listed[base] = [(e.name, e.is_dir()) for e in entries]
        except OSError:
            listed[base] = []
    return listed[base]


def shell_glob(path, deadline, skip=(), listed=None):
    """The paths an absolute glob names, matched one folder part at a time as the shell does: `*`, `?` and `[..]`
    stay inside one part (`[^..]` = `[!..]`); `**` is zero or more folders (not hidden ones; never walked from ~ or
    /); a hidden name matches only a part that starts with "."; nothing if `deadline` passes first or the glob
    starts inside a folder in `skip` (temp and job folders). Folder listings and `**` walks are kept in `listed`, so
    the globs of one run share them."""
    listed = {} if listed is None else listed
    cut = min(path.index(ch) for ch in WILD if ch in path)
    if (os.path.realpath(os.path.dirname(path[:cut] + "x")) + os.sep).startswith(skip):
        return []
    parts = [p.replace("[^", "[!") for p in path.split(os.sep) if p and p != "."]
    current = [os.sep] if os.path.isabs(path) else []
    for i, part in enumerate(parts):
        last, found = i == len(parts) - 1, []
        if part == "**":
            for base in current:
                found.append(base)
                if not walk_allowed(base) or (os.path.realpath(base) + os.sep).startswith(skip):
                    continue
                if ("**", base) not in listed:
                    below = []
                    for dirpath, dirnames, filenames in os.walk(base):
                        listed[dirpath] = [(d, True) for d in dirnames] + [(f, False) for f in filenames]
                        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
                        below += [os.path.join(dirpath, d) for d in dirnames]
                        if now() > deadline:
                            return []
                    listed[("**", base)] = below
                found += listed[("**", base)]
        elif not any(ch in part for ch in WILD):
            found = [os.path.join(base, part) for base in current]
        else:
            for base in current:
                found += [os.path.join(base, name) for name, is_dir in listing(base, listed)
                          if fnmatch.fnmatchcase(name, part) and (part[0] == "." or name[0] != ".")
                          and (last or is_dir)]
                if now() > deadline:
                    return []
        current = found
        if now() > deadline:
            return []
    return current


def named_files(path, start, end, deadline, skip=(), listed=None):
    """Code files a command word names whose file time is inside [start, end]: the word as a plain path (also a
    quoted one, like `app/[slug]/page.tsx`) and, if it has wildcards, the files it matches as a glob."""
    if len(path) > PATH_MAX:
        return set()
    paths = [path]
    if any(ch in path for ch in WILD):
        cap = min(deadline, now() + SCAN_SECONDS / 4)  # one glob gets at most a quarter of the time
        paths += [p for p in shell_glob(path, cap, skip, listed) if is_code(p)]
    found = set()
    for p in paths:
        if now() > deadline:
            break
        m = mtime(p)
        if m is not None and start <= m <= end:
            found.add(p)
    return found


def command_dirs(command, base):
    """The folder the command starts in, plus each folder it moves to with cd/pushd."""
    dirs, cur = [base], base
    for target in CD.findall(command):
        cur = os.path.join(cur, os.path.expandvars(os.path.expanduser(target.strip("\"'"))))
        dirs.append(cur)
    return list(dict.fromkeys(dirs))


def changed_files(all_rows, ref, cwd, inp):
    """Code changed after `ref` by the session's own tool calls (see the module doc). Newest calls first, so a long
    history can't use up the walk time before the latest change."""
    home = os.path.expanduser("~")
    changed, deadline, walked, listed, calls, late = set(), now() + SCAN_SECONDS, {}, {}, [], 0
    skip = excluded_roots(inp)
    for rows in all_rows:
        results = tool_results(rows)
        calls += [(t, c, row_cwd, results.get(c.get("id"), (now(), False))) for t, c, row_cwd in tool_uses(rows, ref)]
    for t, c, row_cwd, (done_t, failed) in sorted(calls, key=lambda call: -call[0]):
        args = c.get("input") or {}
        base = row_cwd or cwd or home
        if c.get("name") in EDIT_TOOLS:
            path = os.path.join(base, os.path.expanduser(args.get("file_path") or args.get("notebook_path") or ""))
            if not failed and is_code(path, data_too=True) and mtime(path) is not None:
                changed.add(path)
        elif c.get("name") == "Bash":
            if now() > deadline:
                late += 1
                continue
            command = str(args.get("command") or "")[:COMMAND_MAX]
            start = t - 1
            end = min(now(), t + BACKGROUND_WINDOW) if args.get("run_in_background") else done_t + 2
            dirs = command_dirs(command, base)
            for word in WORD.findall(command):
                if not is_code(word):
                    continue
                word = os.path.expandvars(os.path.expanduser(word))
                for d in dirs:
                    if now() > deadline:
                        break
                    changed |= named_files(os.path.join(d, word), start, end, deadline, skip, listed)
            if BULK.search(command):
                for d in dirs:
                    if os.path.isdir(d) and now() <= deadline and not (os.path.realpath(d) + os.sep).startswith(skip):
                        changed |= {p for p, m in code_times(d, deadline, walked) if start <= m <= end}
    if late or now() > deadline:  # some shell checks were cut short
        log({"mode": "stop", "note": "scan cut", "commands": late})
    return sorted({os.path.realpath(p) for p in changed if not os.path.realpath(p).startswith(skip)})


def helper_transcripts(transcript, ref, st):
    """Sub-agent transcripts written to after `ref`, except the reviewer's (its scratch files are not the work)."""
    reviewers = {r.get("agent") for r in st["reviews"]}
    out = []
    for p in glob.glob(os.path.join(os.path.splitext(transcript)[0], "subagents", "*.jsonl")):
        if (mtime(p) or 0) <= ref:
            continue
        agent = os.path.basename(p)[len("agent-"):-len(".jsonl")]
        try:
            with open(p[:-len(".jsonl")] + ".meta.json") as f:
                agent_type = json.load(f).get("agentType")
        except (OSError, ValueError, AttributeError):
            agent_type = None
        if agent_type != "reviewer" and agent not in reviewers:
            out.append(read_jsonl(p, TAIL_BYTES))
    return out


def reviewer_running(rows, st, background_tasks=None):
    """A reviewer still at work: listed in the Stop input's background tasks with a non-final status, or an Agent
    call to it with no completion notice yet (and not stale)."""
    for task in background_tasks or []:
        if isinstance(task, dict) and task.get("agent_type") == "reviewer" and \
                str(task.get("status", "")).lower() not in FINAL_STATUS:
            return True
    blob = None
    for t, c, _ in tool_uses(rows):
        if c.get("name") not in ("Agent", "Task") or (c.get("input") or {}).get("subagent_type") != "reviewer":
            continue
        if any(r.get("end", 0) >= t for r in st["reviews"]):
            continue
        if blob is None:
            blob = "\n".join(json.dumps(r) for r in rows if r.get("type") in ("user", "queue-operation", "system"))
        notice = f"<tool-use-id>{c.get('id')}</tool-use-id>" in blob and "<status>" in blob
        if not notice and now() - t < STALE_RUNNING:
            return True
    return False


def stop_mode(inp):
    sid = session_of(inp)
    transcript = inp.get("transcript_path") or ""
    clean_old_state()
    rows = read_jsonl(transcript, TAIL_BYTES)
    ctx = {"mode": "stop", "session": sid[:8], "cwd": inp.get("cwd")}
    if any(m in last_model(rows) for m in LIGHT_MODELS):
        finish("allow", "light", ctx)
    st = load_state(sid)
    start = next((ts(r.get("timestamp")) for r in rows if ts(r.get("timestamp"))), 0.0)
    ref = max([r["start"] for r in st["reviews"] if r.get("ok")], default=start)
    files = changed_files([rows] + helper_transcripts(transcript, ref, st), ref, inp.get("cwd"), inp)
    ctx["files"] = len(files)
    if not files:
        finish("allow", "no-change", ctx)
    if reviewer_running(rows, st, inp.get("background_tasks")):
        finish("allow", "review-running", ctx)
    text, prompt_t = last_prompt(rows)
    if PAUSE_PHRASE in (text or "").lower():
        finish("allow", "paused", ctx, message=f"Review pending for {len(files)} changed file(s); "
               f"it runs at the first finish after a message without '{PAUSE_PHRASE}'.")
    with state_lock(sid):  # only around reading and writing the state; the scan above runs without it
        st = load_state(sid)
        if len([r for r in st["reviews"] if r.get("start", 0) >= prompt_t]) >= MAX_REVIEWS:
            if st.get("cap_notice") == prompt_t:
                finish("allow", "cap", ctx)
            st["cap_notice"] = prompt_t
            save_state(sid, st)
            finish("block", "cap-notice", ctx, reason=(
                f"{MAX_REVIEWS} reviews are done for this request: stop reviewing. Tell the user in a short list "
                "which items still FAIL or CAN'T TELL, then finish."))
        if len([b for b in st["blocks"] if b >= prompt_t]) >= MAX_BLOCKS:
            finish("allow", "ignored", ctx)
        st["blocks"].append(now())
        save_state(sid, st)
    cwd = os.path.realpath(inp.get("cwd") or "/")
    shown = ", ".join(os.path.relpath(f, cwd) if f.startswith(cwd + os.sep) else f for f in files[:12])
    more = f" (+{len(files) - 12} more)" if len(files) > 12 else ""
    finish("block", "review-needed", ctx, reason=(
        f"Review needed before finishing (Stop hook): code changed since the last review: {shown}{more}. "
        "Call the `reviewer` agent and wait for its report. Brief: a line 'Done-items:' followed by the task's "
        "done-items as a numbered list, then a line 'Evidence:' with these file paths and any test output; never "
        "your own summary. Then fix each FAIL (its new changes get their own review) and tell the user each "
        "CAN'T TELL."))


# ---------- SubagentStop ----------

def brief_items(brief):
    """Numbers of the done-items: the numbered list after a 'Done-items:' line, up to the next heading or label line
    such as 'Evidence:' (None if there is no 'Done-items:' line)."""
    lines = brief.splitlines()
    head = next((i for i, line in enumerate(lines) if re.search(r"done-items\s*\**\s*:", line, re.I)), None)
    if head is None:
        return None
    items = set()
    for line in lines[head + 1:]:
        m = ITEM.match(line)
        if m:
            items.add(m.group(1))
        elif LABEL.match(line):
            break
    return items


def report_of(inp, rows):
    """(the reviewer's report as its caller gets it, where it was found): the newest of its texts, the "message" of
    its SubagentHandback calls (a hand-back is its last message, so that has no text) and last_assistant_message
    (when the transcript does not have it yet)."""
    found = []  # oldest first
    for r in rows:
        if r.get("type") != "assistant":
            continue
        content = (r.get("message") or {}).get("content")
        found.append((text_of(content), "text"))
        found += [(str((c.get("input") or {}).get("message") or ""), "handback")
                  for c in (content if isinstance(content, list) else [])
                  if isinstance(c, dict) and c.get("type") == "tool_use" and c.get("name") in HANDBACK_TOOLS]
    last = inp.get("last_assistant_message")
    if isinstance(last, str) and norm(last) not in {norm(text) for text, _ in found}:
        found.append((last, "last-message"))
    return ([f for f in found if f[0].strip()] or [("", "none")])[-1]


def subagent_mode(inp):
    if (inp.get("agent_type") or "") != "reviewer":
        sys.exit(0)
    clean_old_state()
    sid = session_of(inp)
    path = inp.get("agent_transcript_path")
    agent = inp.get("agent_id") or os.path.basename(path or "?")
    ctx = {"mode": "subagent", "session": sid[:8], "agent": agent}
    rows = read_jsonl(path)
    first = next((r for r in rows if r.get("type") == "user"), {})
    brief = text_of((first.get("message") or {}).get("content"))
    start = ts(first.get("timestamp")) or now()
    report, source = report_of(inp, rows)
    digest = hashlib.sha256(norm(report).encode()).hexdigest()[:16]
    ctx.update({"report": len(report), "source": source})
    items = brief_items(brief)
    verdicts = {num: word.upper() for num, word in VERDICT.findall(report)}
    complete = bool(verdicts) and (items is None or items <= set(verdicts))
    with state_lock(sid):
        st = load_state(sid)
        if any(r.get("agent") == agent and r.get("report_hash") == digest for r in st["reviews"]):
            finish("allow", "already-recorded", ctx)  # the same report again, e.g. handed back after it was recorded
        sent_back = st["verdict_blocks"].get(agent, 0)
        if not complete and sent_back < MAX_VERDICT_BLOCKS:
            st["verdict_blocks"][agent] = sent_back + 1
            save_state(sid, st)
            finish("block", "verdicts-missing", ctx, reason=(
                "Give one verdict line per numbered done-item in your brief, in this form: "
                "'N. PASS|FAIL|CAN'T TELL — the evidence you used'. "
                f"Done-items in the brief: {len(items) if items is not None else 'not listed'}; "
                f"verdict lines found: {len(verdicts)}."))
        st["reviews"].append({"start": start, "end": now(), "ok": complete, "agent": agent, "report_hash": digest,
                              "items": len(items) if items is not None else None,
                              "fail": sum(w.startswith("FAIL") for w in verdicts.values()),
                              "cant_tell": sum(w.startswith("CAN") for w in verdicts.values()),
                              "pass": sum(w == "PASS" for w in verdicts.values())})
        save_state(sid, st)
    finish("allow", "review-recorded" if complete else "review-incomplete", ctx)


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "stop"
    try:
        inp = json.load(sys.stdin)
        if not isinstance(inp, dict):
            raise ValueError("hook input is not an object")
        (subagent_mode if mode == "subagent" else stop_mode)(inp)
    except SystemExit:
        raise
    except Exception:
        log({"mode": mode, "error": traceback.format_exc()[-1500:]})
    sys.exit(0)


if __name__ == "__main__":
    main()
