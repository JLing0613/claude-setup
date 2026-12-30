# Security

## Never put a token in this repo

`sync.sh push` copies only the items in its list (`settings.json`, `CLAUDE.md`, `agents/`, `skills/`, `hooks/` and the status line).
Your sign-in files (`~/.claude.json`, `~/.claude/.credentials.json`) and `settings.local.json` are not in that list.

A token can still get in by hand, for example inside a command in `settings.json`. So:

1. Keep your own copy of this repo private.
2. Read `git show` after your first push.
3. If a token got out, make it useless on the service's own page first. Deleting the file isn't enough, because git keeps old
   versions.

## Report a problem privately

If you find a security problem in the scripts or the hook, please don't open a public issue. Use **Security** > **Report a
vulnerability** on this repo's GitHub page. Only the owner sees that report.

Only the newest version on `main` gets fixes.
