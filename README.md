# claude-setup

A working setup for [Claude Code](https://claude.com/claude-code), and a small script that keeps it the same on all your
computers.

It treats Claude like a small team. The main session talks with you and decides. It hands the coding, the lookups and the reading to
helpers, and a reviewer who didn't do the work checks it before Claude may say "done".

## What is in it

| File | What it does |
|---|---|
| `CLAUDE.md` | the working rules: when to ask you, how to use git, how to report a result |
| `agents/coder.md` | writes code and tests from a clear order |
| `agents/helper.md` | runs commands and finds things, on a small, cheap model |
| `agents/explorer.md` | reads a lot and comes back with sources |
| `agents/reviewer.md` | checks finished work from the evidence only: PASS, FAIL or CAN'T TELL |
| `hooks/review_hook.py` | stops Claude from finishing while code it changed hasn't been reviewed; it uses no network |
| `statusline-context.py` | one line at the bottom: how full the conversation is, and how much of the week's usage is gone |
| `settings.json` | the model, the effort, and the lines that switch the hook and the status line on |
| `sync.sh`, `sync.cmd`, `sync.ps1` | copy all this between your computers through your own private repo |

A hook is a small program that Claude Code runs at a fixed moment, like a door that only opens once the light is off.

## Try one piece first

You don't have to take the whole setup. To try the reviewer alone, for example:

```bash
git clone https://github.com/JLing0613/claude-setup.git ~/claude-setup
mkdir -p ~/.claude/agents
cp ~/claude-setup/agents/reviewer.md ~/.claude/agents/
```

Restart Claude Code and ask it to "use the reviewer agent on my last change".

## Take the whole setup (about ten minutes)

You need Claude Code, git, Python 3, and the [GitHub CLI](https://cli.github.com) (`gh auth login`). On a Mac or Linux you also need
`rsync`.

> **This replaces your own `settings.json` and `CLAUDE.md`.** The script saves the old ones first, in
> `~/.claude/backups/sync-<time>/`. If you have settings that you want to keep, copy them into this folder's files before step 3.

1. Get the files:

   ```bash
   git clone https://github.com/JLing0613/claude-setup.git ~/claude-setup
   cd ~/claude-setup
   ```

2. Make the copy your own, in a **private** repo. Your settings will go there, so don't use GitHub's Fork button, because a fork of a
   public repo is public too:

   ```bash
   git remote remove origin
   gh repo create claude-setup --private --source . --remote origin --push
   ```

3. Read `CLAUDE.md` and `settings.json`, and change what doesn't suit you. Commit your changes with `git commit -am "my changes"`.
4. Copy everything into place, then restart Claude Code:

   ```bash
   ./sync.sh pull
   ```

   A line `WARNING: missing ...` names a command that a hook needs and this computer doesn't have.

On Windows, use `.\sync.cmd pull` in PowerShell. There, `hooks` and `statusLine` in `settings.json` always stay the computer's own, so
the review hook and the status line don't switch on by themselves.

To go back, copy the files from the backup folder into `~/.claude`.

## Keep two computers the same

1. On the second computer: `gh repo clone claude-setup ~/claude-setup`, then `~/claude-setup/sync.sh pull`.
2. Before you change a setting: `~/claude-setup/sync.sh pull`.
3. After you changed it: `~/claude-setup/sync.sh push`.

`push` stops when the other computer pushed something newer. Then run `pull`, make your change again, and push. `pull` never deletes a
file; it lists the files that only this computer has.

These stay out on purpose: your sign-in files, `settings.local.json`, your shortcuts (`keybindings.json`) and Claude's memory notes.

## Pause the review

The reviewer costs some usage. To skip it for one message, write "review later" in it. To switch it off for good, delete `hooks` from
`settings.json`. If the hook ever does something odd, `~/.claude/hooks/review-hook.log` says why. When the hook itself fails, it lets
Claude finish.

## Not in here

Two things that go well with this setup belong to other people, so get them from their own pages:

1. [Council of High Intelligence](https://github.com/0xNyk/council-of-high-intelligence): several thinkers argue about your question.
2. [find-skills](https://github.com/vercel-labs/skills): looks for ready-made skills.

Read what you install, because a skill or plugin can tell Claude to run commands.

## Tests

```bash
bash tests/test_sync.sh
```

On Windows: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_sync.ps1`. Both use temporary folders only and never touch
your real `~/.claude`.

## License

[Apache 2.0](LICENSE). This is a personal project. It isn't made or supported by Anthropic.
