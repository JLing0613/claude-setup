#!/usr/bin/env python3
"""Claude Code status line: context size against the auto-compact point, and the prompt cache.

Reads the session JSON Claude Code sends on stdin and prints one line, e.g.

    Opus 5.5 xhigh · ctx 212k/400k ▓▓▓▓▓░░░░░ · cache 99% warm 42m · week 41%

No network. One small write: the weekly usage figure, to ~/.claude/usage/weekly.json, only when it changes, for
hooks that act on the weekly usage (a project can keep such a hook in its own .claude/).
"""

from __future__ import annotations   # the Mac's own Python 3.9 reads "float | None" too

import json
import math
import os
import sys
import time

YELLOW, RED, DIM, RESET = "\033[33m", "\033[31m", "\033[2m", "\033[0m"
WEEK_FILE = os.path.expanduser("~/.claude/usage/weekly.json")   # read by hooks that act on the weekly usage


def k(n: float) -> str:
    return f"{n / 1e6:.1f}M" if n >= 1_000_000 else f"{n / 1000:.0f}k"


def compact_point(model_id: str, window: int) -> int:
    """Where auto-compact runs: env var, then this model's setting, then the global one, else the window."""
    env = os.environ.get("CLAUDE_CODE_AUTO_COMPACT_WINDOW", "")
    if env.isdigit():
        return min(int(env), window)
    try:
        with open(os.path.expanduser("~/.claude/settings.json"), encoding="utf-8") as fh:
            settings = json.load(fh)
    except (OSError, ValueError):
        settings = {}
    per_model = (settings.get("modelSettings") or {}).get(model_id, {}).get("autoCompactWindow")
    value = per_model if isinstance(per_model, int) else settings.get("autoCompactWindow")
    return min(value, window) if isinstance(value, int) else window


def plain(v: object) -> bool:
    """A number that is a finite float: never true, NaN, Infinity or an integer too big for a float
   ."""
    try:
        return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)
    except OverflowError:
        return False


def save_week(data: dict) -> float | None:
    """The weekly usage figure (rate_limits.seven_day, Pro and Max plans), kept for the weekly report rule; written
    only when it changes. Its percentage, or None when Claude Code gave none."""
    limits = data.get("rate_limits")   # any other shape: no figure, the line as before
    week = limits.get("seven_day") if isinstance(limits, dict) else None
    if not isinstance(week, dict):
        return None
    pct, resets = week.get("used_percentage"), week.get("resets_at")
    if not (plain(pct) and plain(resets)):
        return None
    new = {"pct": pct, "resets_at": int(resets)}
    try:
        with open(WEEK_FILE, encoding="utf-8") as fh:
            if json.load(fh) == new:
                return pct
    except (OSError, ValueError, RecursionError):   # RecursionError: nested too deep to read, written again
        pass
    try:
        os.makedirs(os.path.dirname(WEEK_FILE), exist_ok=True)
        with open(WEEK_FILE + ".tmp", "w", encoding="utf-8") as fh:
            json.dump(new, fh)
        os.replace(WEEK_FILE + ".tmp", WEEK_FILE)
    except OSError:
        pass
    return pct


def main() -> None:
    try:
        data = json.load(sys.stdin)
    except ValueError:
        print("status line: no data")
        return
    model = data.get("model") or {}
    cw = data.get("context_window") or {}
    usage = cw.get("current_usage") or {}
    window = cw.get("context_window_size") or 200_000
    point = compact_point(model.get("id", ""), window)

    parts = [f"{model.get('display_name', '?')} {(data.get('effort') or {}).get('level', '')}".strip()]

    if usage:
        used = sum(usage.get(f, 0) or 0 for f in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
        share = used / point if point else 0
        bar = "▓" * min(10, round(share * 10)) + "░" * (10 - min(10, round(share * 10)))
        color = RED if share >= 0.9 else YELLOW if share >= 0.7 else ""
        text = f"ctx {k(used)}/{k(point)} {bar}"
        if share >= 0.7:
            text += " → wrap up, new session next"
        parts.append(f"{color}{text}{RESET if color else ''}")
    else:
        parts.append(f"ctx –/{k(point)}")

    cache = data.get("prompt_cache") or {}
    if cache:
        ratio = cache.get("hit_ratio")
        text = f"cache {ratio:.0%}" if isinstance(ratio, (int, float)) else "cache"
        expires = cache.get("expires_at")
        if cache.get("warm") and isinstance(expires, (int, float)):
            text += f" warm {max(0, int((expires - time.time()) // 60))}m"
        elif cache.get("warm") is False:
            text += f" {YELLOW}cold (next turn re-caches){RESET}"
        parts.append(text)

    pct = save_week(data)
    if pct is not None:
        color = RED if pct >= 97 else YELLOW if pct >= 90 else ""
        # rounded down: "97%" never shown before the weekly report rule fires at 97
        parts.append(f"{color}week {int(pct)}%{RESET if color else ''}")

    print(f" {DIM}·{RESET} ".join(parts))


if __name__ == "__main__":
    main()
