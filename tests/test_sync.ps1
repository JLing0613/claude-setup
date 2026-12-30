# Tests for sync.ps1 (Windows PowerShell 5.1). Builds fake "laptops" and a local
# bare git repo as origin under a temp folder; never touches the real ~\.claude
# or the real repo folder. sync.ps1 runs as a child process of this host with
# CLAUDE_DIR / REPO_DIR set per call.
#
# Run:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_sync.ps1
#
# Source is ASCII only: 5.1 reads a BOM-less script as ANSI.
$ErrorActionPreference = 'Continue'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$SyncPs1 = Join-Path $RepoRoot 'sync.ps1'
$SyncCmd = Join-Path $RepoRoot 'sync.cmd'
$HostExe = (Get-Process -Id $PID).Path
$Utf8 = New-Object System.Text.UTF8Encoding $false
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('synctest-' + [guid]::NewGuid())
# The folder the repo used to sync memory from; it must never be created or copied now.
$OldMemRoot = 'projects/-Users-alex'

$script:Pass = 0
$script:Fail = 0
$script:Stdout = ''
$script:Stderr = ''
$script:Rc = 0
$script:GitRc = 0

# ---------------------------------------------------------------- helpers
function Ok([string]$Msg) { $script:Pass++; [Console]::Out.WriteLine("ok   $Msg") }
function Bad([string]$Msg) { $script:Fail++; [Console]::Out.WriteLine("FAIL $Msg") }
function Section([string]$Title) { [Console]::Out.WriteLine("== $Title") }

function Assert-True([bool]$Cond, [string]$Msg) { if ($Cond) { Ok $Msg } else { Bad $Msg } }
function Assert-Eq($Got, $Want, [string]$Msg) {
  $g = [string]$Got
  $w = [string]$Want
  if ($g -ceq $w) { Ok $Msg } else { Bad "$Msg (got '$g', want '$w')" }
}
function Assert-Has([string]$Text, [string]$Needle, [string]$Msg) {
  if ($Text.Contains($Needle)) { Ok $Msg } else { Bad "$Msg (output lacks '$Needle')" }
}
function Assert-Lacks([string]$Text, [string]$Needle, [string]$Msg) {
  if ($Text.Contains($Needle)) { Bad "$Msg (output has '$Needle')" } else { Ok $Msg }
}

# P BASE REL: REL is written with '/', the result uses '\'.
function P([string]$Base, [string]$Rel) { return (Join-Path $Base ($Rel.Replace('/', '\'))) }
function Exists([string]$Path) { return ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path)) }

function Assert-File([string]$Path, [string]$Msg) {
  if ([System.IO.File]::Exists($Path)) { Ok $Msg } else { Bad "$Msg (missing file: $Path)" }
}
function Assert-Absent([string]$Path, [string]$Msg) {
  if (Exists $Path) { Bad "$Msg (should not exist: $Path)" } else { Ok $Msg }
}
function Same-Bytes([string]$X, [string]$Y) {
  if (-not ([System.IO.File]::Exists($X) -and [System.IO.File]::Exists($Y))) { return $false }
  $bx = [System.IO.File]::ReadAllBytes($X)
  $by = [System.IO.File]::ReadAllBytes($Y)
  if ($bx.Length -ne $by.Length) { return $false }
  for ($i = 0; $i -lt $bx.Length; $i++) {
    if ($bx[$i] -ne $by[$i]) { return $false }
  }
  return $true
}
function Assert-Same([string]$X, [string]$Y, [string]$Msg) {
  if (Same-Bytes $X $Y) { Ok $Msg } else { Bad "$Msg (differs: $X vs $Y)" }
}

# Put PATH TEXT: write TEXT plus a newline, UTF-8 without BOM (hidden and
# read-only files are made writable first).
function Put([string]$Path, [string]$Text) {
  [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
  if ([System.IO.File]::Exists($Path)) { [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal) }
  [System.IO.File]::WriteAllText($Path, $Text + "`n", $Utf8)
}
function Hide([string]$Path) { [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Hidden) }
function Get-Text([string]$Path) {
  if (-not [System.IO.File]::Exists($Path)) { return '<missing>' }
  return ([System.IO.File]::ReadAllText($Path)).TrimEnd([char[]]"`r`n")
}
function Has-Bom([string]$Path) {
  $b = [System.IO.File]::ReadAllBytes($Path)
  return ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
}
function Has-Cr([string]$Path) {
  foreach ($b in [System.IO.File]::ReadAllBytes($Path)) {
    if ($b -eq 13) { return $true }
  }
  return $false
}
function Hash-Of([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Stamp-Of([string]$Path) {
  $i = Get-Item -LiteralPath $Path -Force
  return ('{0}|{1}' -f $i.LastWriteTimeUtc.Ticks, $i.Length)
}
function Read-Json([string]$Path) { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) }
function Keys-Of($Obj) { return ((@($Obj.PSObject.Properties | ForEach-Object { $_.Name })) -join ',') }
function Json-Of($Value) { return (ConvertTo-Json -Compress -Depth 100 -InputObject $Value) }

function Lines([string]$Text) { return @($Text -split '\r?\n' | Where-Object { $_ -ne '' }) }
function Backup-Of([string]$Text) {
  foreach ($l in @(Lines $Text)) {
    if ($l.StartsWith('backup: ')) { return $l.Substring(8) }
  }
  return ''
}
function Count-Backups([string]$Claude) {
  $d = P $Claude 'backups'
  if (-not [System.IO.Directory]::Exists($d)) { return 0 }
  return @(Get-ChildItem -LiteralPath $d -Directory -Force).Count
}

# Invoke-Git ARGS...: run git, return its stdout; stderr is discarded, the exit
# code lands in $script:GitRc. (Not named Git: a function would shadow git.exe.)
function Invoke-Git {
  $ErrorActionPreference = 'Continue'
  $o = & git @args 2>$null
  $script:GitRc = $LASTEXITCODE
  if ($null -eq $o) { return '' }
  return (((@($o) | ForEach-Object { [string]$_ }) -join "`n").Trim())
}
function Git-Run { $null = Invoke-Git @args }

# Invoke-Proc EXE ARGTEXT ENVMAP: run a child process, keep stdout, stderr and
# the exit code apart. A $null value in ENVMAP removes that variable.
function Invoke-Proc([string]$Exe, [string]$ArgText, [hashtable]$EnvMap) {
  # Safety: a child must never fall back to the real ~\.claude.
  $claudeDir = [string]$EnvMap['CLAUDE_DIR']
  if ($claudeDir.Length -eq 0 -or -not $claudeDir.StartsWith($Tmp, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "refusing to start a child without a CLAUDE_DIR under the temp root (got '$claudeDir')"
  }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  $psi.Arguments = $ArgText
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  foreach ($k in $EnvMap.Keys) {
    if ($null -eq $EnvMap[$k]) {
      if ($psi.EnvironmentVariables.ContainsKey($k)) { $psi.EnvironmentVariables.Remove($k) }
    } else {
      $psi.EnvironmentVariables[$k] = [string]$EnvMap[$k]
    }
  }
  $p = [System.Diagnostics.Process]::Start($psi)
  $errTask = $p.StandardError.ReadToEndAsync()
  $outText = $p.StandardOutput.ReadToEnd()
  $p.WaitForExit()
  $script:Stdout = $outText
  $script:Stderr = $errTask.Result
  $script:Rc = $p.ExitCode
  $p.Dispose()
}

# Invoke-Sync CLAUDE REPO ARGS: sets $Stdout, $Stderr and $Rc.
function Invoke-Sync([string]$Claude, [string]$Repo, [string[]]$SyncArgs) {
  $argText = '-NoProfile -ExecutionPolicy Bypass -File "' + $SyncPs1 + '"'
  foreach ($a in $SyncArgs) { $argText += ' ' + $a }
  Invoke-Proc $HostExe $argText @{ CLAUDE_DIR = $Claude; REPO_DIR = $Repo }
}

function New-Repo([string]$Path) { Git-Run init -q -b main $Path }

# Laptop A: every item except statusline-context.py (a missing item must be
# skipped), plus its own keybindings.json and memory (never synced), plus files
# that must be excluded and look-alikes that must NOT be excluded.
$SettingsA = '{"model":"opus-A","autoCompactWindow":400000,"permissions":{"allow":["Read(~/Documents/**)"]},"statusLine":{"type":"command","command":"A-status"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"A-hook"}]}]},"enabledPlugins":{"p@m":true}}'
$SettingsB = '{"model":"old-B","autoCompactWindow":100,"statusLine":{"type":"command","command":"B-status"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"B-hook"}]}],"Empty":[]},"bOnly":1}'
function Build-A([string]$D) {
  Put (P $D 'settings.json') $SettingsA
  Put (P $D 'CLAUDE.md') 'claude md from A'
  Put (P $D 'keybindings.json') 'keybindings of A'
  Put (P $D 'agents/a.md') 'agent a'
  Put (P $D 'agents/b.md') 'agent b'
  Put (P $D 'agents/state.md') 'named like the excluded hooks/state'
  Put (P $D 'agents/.dot.md') 'dot file'
  Put (P $D 'agents/hid.md') 'hidden file'
  Hide (P $D 'agents/hid.md')
  Put (P $D 'agents/__pycache__/x.pyc') 'junk'
  Put (P $D 'agents/.DS_Store') 'junk'
  Put (P $D 'agents/old.md.bak1') 'junk'
  Put (P $D 'agents/run.log') 'junk'
  Put (P $D 'skills/x/SKILL.md') 'skill x'
  Put (P $D 'skills/x/synced.md') 'named like the excluded skills/synced'
  Put (P $D 'skills/x/synced/in.txt') 'nested dir named synced'
  Put (P $D 'skills/x/__pycache__/y.pyc') 'junk'
  Put (P $D 'skills/x/n.bak.old') 'junk'
  Put (P $D 'skills/synced/s.md') 'managed by the claude.ai account'
  Put (P $D 'hooks/h.py') "print('hook')"
  Put (P $D 'hooks/state.txt') 'named like the excluded hooks/state'
  Put (P $D 'hooks/sub/state/keep.txt') 'nested dir named state'
  Put (P $D 'hooks/state/st.json') 'runtime state'
  Put (P $D 'hooks/h.log') 'junk'
  # memory and session logs of this laptop: not an item, so none of it may reach the repo
  Put (P $D 'projects/C--Users-test/memory/MEMORY.md') 'memory index'
  Put (P $D 'projects/C--Users-test/memory/sub/note.md') 'memory note'
  Put (P $D 'projects/C--Users-test/memory/__pycache__/z.pyc') 'junk'
  Put (P $D 'projects/C--Users-test/other.jsonl') 'session log, not an item'
}

# Repo-relative paths (the same place under the laptop's Claude folder).
$Present = @(
  'CLAUDE.md',
  'agents/a.md', 'agents/b.md', 'agents/state.md', 'agents/.dot.md', 'agents/hid.md',
  'skills/x/SKILL.md', 'skills/x/synced.md', 'skills/x/synced/in.txt',
  'hooks/h.py', 'hooks/state.txt', 'hooks/sub/state/keep.txt'
)
$Absent = @(
  'keybindings.json', 'statusline-context.py', 'skills/synced', 'agents/__pycache__', 'agents/.DS_Store',
  'agents/old.md.bak1', 'agents/run.log', 'skills/x/__pycache__', 'skills/x/n.bak.old',
  'hooks/state', 'hooks/h.log', 'projects'
)

# ---------------------------------------------------------------- run
try {
  [void][System.IO.Directory]::CreateDirectory($Tmp)

  # Hermetic git: no user/system config (Git for Windows sets autocrlf there), fixed identity.
  $EmptyCfg = P $Tmp 'empty.gitconfig'
  Put $EmptyCfg ''
  $env:GIT_CONFIG_GLOBAL = $EmptyCfg
  $env:GIT_CONFIG_NOSYSTEM = '1'
  $env:GIT_AUTHOR_NAME = 'tester'
  $env:GIT_AUTHOR_EMAIL = 'tester@example.invalid'
  $env:GIT_COMMITTER_NAME = 'tester'
  $env:GIT_COMMITTER_EMAIL = 'tester@example.invalid'
  $env:GIT_TERMINAL_PROMPT = '0'

  $gitVersion = Invoke-Git --version
  [Console]::Out.WriteLine("host: $HostExe")
  [Console]::Out.WriteLine("ps:   $($PSVersionTable.PSVersion)")
  [Console]::Out.WriteLine("git:  $gitVersion")
  if ($script:GitRc -ne 0) { throw 'git was not found on PATH' }

  # a space in these paths checks that every path is passed as one argument
  $LapA = P $Tmp 'laptop A\claude dir'
  $RepoA = P $Tmp 'laptop A\repo dir'
  $LapB = P $Tmp 'laptopB\claude'
  $RepoB = P $Tmp 'laptopB\repo'
  $Origin = P $Tmp 'origin.git'

  Git-Run init -q --bare -b main $Origin
  Git-Run clone -q $Origin $RepoA
  Build-A $LapA

  # ---------------------------------------------------------------- 1. push copies items, honours excludes
  Section 'push copies items and honours excludes'
  Invoke-Sync $LapA $RepoA @('push')
  Assert-Eq $Rc 0 'push exits 0'
  foreach ($f in $Present) { Assert-File (P $RepoA $f) "repo has $f" }
  foreach ($f in $Present) { Assert-Same (P $LapA $f) (P $RepoA $f) "repo copy of $f is identical" }
  foreach ($f in $Absent) { Assert-Absent (P $RepoA $f) "repo lacks $f" }
  Assert-Eq (Invoke-Git -C $RepoA ls-files keybindings.json) '' 'keybindings.json is not tracked in the repo'
  Assert-Eq (Invoke-Git -C $Origin rev-list --count main) '1' 'origin has exactly 1 commit after push'
  Assert-Eq (Invoke-Git -C $RepoA status --porcelain) '' 'repo is clean after push'
  $subject = Invoke-Git -C $Origin log -1 --format=%s main
  Assert-True ($subject -match '^sync from \S+ \d{4}-\d{2}-\d{2} \d{2}:\d{2}$') "commit message is 'sync from <host> <date time>' ($subject)"

  $repoSettings = P $RepoA 'settings.json'
  $js = Read-Json $repoSettings
  Assert-Eq (Keys-Of $js) 'model,autoCompactWindow,permissions,enabledPlugins' 'first push: repo settings.json has no hooks/statusLine (the repo had none)'
  Assert-Eq $js.model 'opus-A' 'first push: model comes from this laptop'
  Assert-Eq $js.autoCompactWindow 400000 'first push: autoCompactWindow comes from this laptop'
  Assert-True (-not (Has-Bom $repoSettings)) 'settings.json is written without a BOM'
  Assert-True ([System.IO.File]::ReadAllText($repoSettings).EndsWith("`n")) 'settings.json ends with a newline'
  Assert-True (-not (Has-Cr $repoSettings)) 'settings.json is written with LF only (no CR bytes)'
  Assert-Eq (Get-Text (P $RepoA 'agents/hid.md')) 'hidden file' 'hidden file was copied'

  # ---------------------------------------------------------------- 2a. push with no changes
  Section 'push with no changes'
  Invoke-Sync $LapA $RepoA @('push')
  Assert-Eq $Rc 0 'second push exits 0'
  Assert-Has $Stdout 'nothing new' "second push prints 'nothing new'"
  Assert-Eq (Invoke-Git -C $Origin rev-list --count main) '1' 'no extra commit on origin'

  # ---------------------------------------------------------------- 2b. push with no origin
  Section 'push with no origin'
  $RepoC = P $Tmp 'laptopC\repo'
  New-Repo $RepoC
  Invoke-Sync $LapA $RepoC @('push')
  Assert-Eq $Rc 0 'push without origin exits 0'
  Assert-Has $Stdout 'no remote yet; committed locally' 'prints the no-remote message'
  Assert-Eq (Invoke-Git -C $RepoC rev-list --count HEAD) '1' 'commit was made locally'
  Assert-File (P $RepoC 'CLAUDE.md') 'local repo has CLAUDE.md'
  Invoke-Sync $LapA $RepoC @('push')
  Assert-Has $Stdout 'nothing new' "no-origin repeat push prints 'nothing new'"

  # ---------------------------------------------------------------- 3. deletions propagate
  Section 'deleted files disappear from the repo'
  Remove-Item -LiteralPath (P $LapA 'agents/b.md') -Force
  Remove-Item -LiteralPath (P $LapA 'skills/x/synced/in.txt') -Force
  Put (P $LapA 'agents/hid.md') 'hidden file, edited'
  Hide (P $LapA 'agents/hid.md')
  Invoke-Sync $LapA $RepoA @('push')
  Assert-Eq $Rc 0 'push after deletes exits 0'
  Assert-Absent (P $RepoA 'agents/b.md') 'deleted agents/b.md is gone from repo'
  Assert-Absent (P $RepoA 'skills/x/synced/in.txt') 'deleted skills/x/synced/in.txt is gone from repo'
  Assert-File (P $RepoA 'agents/a.md') 'untouched agents/a.md stays'
  Assert-Eq (Get-Text (P $RepoA 'agents/hid.md')) 'hidden file, edited' 'a changed hidden file overwrites its hidden copy'
  Assert-Eq (Invoke-Git -C $Origin rev-list --count main) '2' 'origin has 2 commits'

  # ---------------------------------------------------------------- 3b. mirror delete does not touch excluded paths
  Section 'mirror delete leaves excluded paths in the repo alone'
  $RepoD = P $Tmp 'laptopD\repo'
  New-Repo $RepoD
  Put (P $RepoD 'hooks/state/marker') 'm'
  Put (P $RepoD 'skills/synced/marker') 'm'
  Put (P $RepoD 'agents/run.log') 'm'
  Put (P $RepoD 'agents/stale.md') 'not on A'
  Invoke-Sync $LapA $RepoD @('push')
  Assert-Eq $Rc 0 'push into repo with excluded leftovers exits 0'
  Assert-File (P $RepoD 'hooks/state/marker') 'hooks/state/marker not deleted in repo'
  Assert-File (P $RepoD 'skills/synced/marker') 'skills/synced/marker not deleted in repo'
  Assert-File (P $RepoD 'agents/run.log') 'agents/run.log not deleted in repo'
  Assert-Absent (P $RepoD 'agents/stale.md') 'a normal stale file is deleted'

  # ---------------------------------------------------------------- 4. pull on laptop B
  Section 'pull on a second laptop'
  Git-Run clone -q $Origin $RepoB
  Put (P $LapB 'settings.json') $SettingsB
  Put (P $LapB 'CLAUDE.md') 'old claude md on B'
  Put (P $LapB 'agents/a.md') 'old agent a on B'
  Put (P $LapB 'agents/b.md') 'agent b that A has deleted'
  Put (P $LapB 'agents/local-only.md') 'only on B'
  Put (P $LapB 'agents/hid.md') 'old hidden file on B'
  Hide (P $LapB 'agents/hid.md')
  Put (P $LapB 'skills/synced/mine.md') 'B synced skill'
  Put (P $LapB 'hooks/state/b.json') 'B runtime state'
  Put (P $LapB 'projects/C--Users-test/memory/b-only.md') 'only on B memory'
  Put (P $LapB 'agents/__pycache__/z.pyc') 'junk'
  Put (P $LapB 'agents/x.log') 'junk'
  Put (P $LapB 'agents/n.bak2') 'junk'
  Put (P $LapB 'agents/.DS_Store') 'junk'
  Invoke-Sync $LapB $RepoB @('pull')
  $pullOut = $Stdout
  Assert-Eq $Rc 0 'pull exits 0'
  $backup = Backup-Of $pullOut
  Assert-Has $pullOut 'done - restart Claude Code' 'pull prints the restart hint'
  Assert-True ($backup.StartsWith((P $LapB 'backups\sync-'), [System.StringComparison]::OrdinalIgnoreCase)) "backup path printed under SRC\backups\sync-* ($backup)"
  Assert-Eq (Get-Text (P $backup 'settings.json')) $SettingsB 'backup holds the old settings.json'
  Assert-Eq (Get-Text (P $backup 'CLAUDE.md')) 'old claude md on B' 'backup holds the old CLAUDE.md'
  Assert-Eq (Get-Text (P $backup 'agents/a.md')) 'old agent a on B' 'backup holds the old agents/a.md'
  Assert-File (P $backup 'agents/local-only.md') 'backup holds local-only file'
  Assert-Absent (P $backup 'projects') 'backup omits projects (memory is not an item)'
  Assert-Absent (P $backup 'skills/synced') 'backup omits skills/synced'
  Assert-Absent (P $backup 'hooks/state') 'backup omits hooks/state'
  Assert-Absent (P $backup 'agents/x.log') 'backup omits *.log'
  Assert-Absent (P $backup 'agents/__pycache__') 'backup omits __pycache__'
  Assert-Same (P $LapA 'CLAUDE.md') (P $LapB 'CLAUDE.md') 'pulled CLAUDE.md matches laptop A'
  Assert-Same (P $LapA 'agents/a.md') (P $LapB 'agents/a.md') 'pulled agents/a.md matches laptop A'
  Assert-Same (P $LapA 'agents/state.md') (P $LapB 'agents/state.md') 'pulled agents/state.md (anchoring)'
  Assert-Same (P $LapA 'agents/.dot.md') (P $LapB 'agents/.dot.md') 'pulled agents/.dot.md (dot file)'
  Assert-Eq (Get-Text (P $LapB 'agents/hid.md')) 'hidden file, edited' 'pull overwrote the hidden file'
  Assert-Same (P $LapA 'skills/x/synced.md') (P $LapB 'skills/x/synced.md') 'pulled skills/x/synced.md (anchoring)'
  Assert-Same (P $LapA 'hooks/sub/state/keep.txt') (P $LapB 'hooks/sub/state/keep.txt') 'pulled hooks/sub/state/keep.txt (anchoring)'
  Assert-Absent (P $LapB 'projects/C--Users-test/memory/MEMORY.md') "A's memory did not arrive on B"
  Assert-Absent (P $LapB $OldMemRoot) 'no repo-side memory folder is created on the laptop'
  Assert-Absent (P $LapB 'projects/C--Users-test/other.jsonl') "A's session log did not arrive on B"
  Assert-Eq (Get-Text (P $LapB 'projects/C--Users-test/memory/b-only.md')) 'only on B memory' "B's own memory file is untouched"
  Assert-Eq (Get-Text (P $LapB 'agents/local-only.md')) 'only on B' 'local-only file survives pull'
  Assert-Eq (Get-Text (P $LapB 'agents/b.md')) 'agent b that A has deleted' 'pull never deletes (b.md survives)'
  Assert-Eq (Get-Text (P $LapB 'skills/synced/mine.md')) 'B synced skill' 'skills/synced/mine.md on B is untouched'
  Assert-Absent (P $LapB 'skills/synced/s.md') "A's skills/synced did not arrive on B"
  Assert-Eq (Get-Text (P $LapB 'hooks/state/b.json')) 'B runtime state' 'hooks/state/b.json on B is untouched'
  Assert-Absent (P $LapB 'hooks/state/st.json') "A's hooks/state did not arrive on B"
  Assert-Lacks $pullOut 'WARNING' 'pull does not scan hook commands'

  Section 'pull lists files only on this laptop, deleting nothing'
  # no sorting here: the order is the script's own (items in order, sorted within an item)
  $only = (@(Lines $pullOut | Where-Object { $_.StartsWith('only on this laptop: ') })) -join '|'
  $want = @(
    'only on this laptop: agents/b.md',
    'only on this laptop: agents/local-only.md'
  ) -join '|'
  Assert-Eq $only $want 'lists exactly the local-only files, in order (excluded paths never show)'
  Assert-File (P $LapB 'agents/x.log') 'excluded local file x.log left alone'

  Section 'pull keeps this laptop hooks/statusLine, takes the rest from the repo'
  $pulledSettings = P $LapB 'settings.json'
  $jb = Read-Json $pulledSettings
  $old = Read-Json (P $backup 'settings.json')
  Assert-Eq (Keys-Of $jb) 'model,autoCompactWindow,permissions,enabledPlugins,hooks,statusLine' "repo's keys in the repo's order, local-only hooks/statusLine appended"
  Assert-Eq $jb.model 'opus-A' "model comes from the repo"
  Assert-Eq $jb.autoCompactWindow 400000 "autoCompactWindow comes from the repo"
  Assert-Eq (Json-Of $jb.hooks) (Json-Of $old.hooks) "hooks are this laptop's own"
  Assert-Eq (Json-Of $jb.statusLine) (Json-Of $old.statusLine) "statusLine is this laptop's own"
  Assert-Eq $old.bOnly 1 'the backup still has the local-only key'
  Assert-True ($null -eq $jb.bOnly) 'a key only the local file had is not kept (the repo wins)'
  Assert-True (-not (Has-Bom $pulledSettings)) 'pulled settings.json has no BOM'
  Assert-True (-not (Has-Cr $pulledSettings)) 'pulled settings.json has no CR bytes'

  # ---------------------------------------------------------------- 4b. keybindings.json is never pulled
  Section 'pull never creates or overwrites keybindings.json'
  $RepoKB = P $Tmp 'laptopKB\repo'
  $LapKB1 = P $Tmp 'laptopKB1\claude'
  $LapKB2 = P $Tmp 'laptopKB2\claude'
  New-Repo $RepoKB
  Put (P $RepoKB 'CLAUDE.md') 'claude md in the keybindings repo'
  Put (P $RepoKB 'keybindings.json') 'keybindings that somehow sit in the repo'
  [void][System.IO.Directory]::CreateDirectory($LapKB1)
  Put (P $LapKB2 'keybindings.json') 'keybindings of this laptop'
  Put (P $LapKB2 'CLAUDE.md') 'claude md of this laptop'
  Invoke-Sync $LapKB1 $RepoKB @('pull')
  Assert-Eq $Rc 0 'pull from a repo that has keybindings.json exits 0'
  Assert-Same (P $RepoKB 'CLAUDE.md') (P $LapKB1 'CLAUDE.md') 'other items are still pulled (CLAUDE.md matches the repo)'
  Assert-Absent (P $LapKB1 'keybindings.json') 'pull does not create keybindings.json on a laptop without one'
  Invoke-Sync $LapKB2 $RepoKB @('pull')
  Assert-Eq $Rc 0 'pull onto a laptop with its own keybindings.json exits 0'
  Assert-Same (P $RepoKB 'CLAUDE.md') (P $LapKB2 'CLAUDE.md') 'other items are still pulled there too (CLAUDE.md replaced by the repo copy)'
  Assert-Eq (Get-Text (P $LapKB2 'keybindings.json')) 'keybindings of this laptop' "pull leaves this laptop's keybindings.json unchanged"
  $kbBackup = Backup-Of $Stdout
  Assert-True (($kbBackup -ne '') -and [System.IO.Directory]::Exists($kbBackup)) "the pull printed a backup folder that exists ($kbBackup)"
  Assert-Eq (Get-Text (P $kbBackup 'CLAUDE.md')) 'claude md of this laptop' "that backup holds the laptop's CLAUDE.md"
  Assert-Absent (P $kbBackup 'keybindings.json') 'the backup does not hold keybindings.json (it is not an item)'

  # ---------------------------------------------------------------- 4c. a single-file item is copied when present
  Section 'statusline-context.py is copied when present, in both directions'
  $RepoSC = P $Tmp 'laptopSC\repo'
  $LapSC1 = P $Tmp 'laptopSC1\claude'
  $LapSC2 = P $Tmp 'laptopSC2\claude'
  New-Repo $RepoSC
  Put (P $LapSC1 'statusline-context.py') "print('SC1')"
  Invoke-Sync $LapSC1 $RepoSC @('push')
  Assert-Eq $Rc 0 'push of a laptop that has only statusline-context.py exits 0'
  Assert-Same (P $LapSC1 'statusline-context.py') (P $RepoSC 'statusline-context.py') 'push copies statusline-context.py into the repo'
  [void][System.IO.Directory]::CreateDirectory($LapSC2)
  Invoke-Sync $LapSC2 $RepoSC @('pull')
  Assert-Eq $Rc 0 'pull of that repo exits 0'
  Assert-Same (P $RepoSC 'statusline-context.py') (P $LapSC2 'statusline-context.py') 'pull copies statusline-context.py onto the other laptop'

  # ---------------------------------------------------------------- 6. second pull is fast-forward; diverged repo fails safely
  Section 'later pull fast-forwards; diverged repo aborts before overwriting'
  Put (P $LapA 'CLAUDE.md') 'claude md from A, second edition, longer'
  Invoke-Sync $LapA $RepoA @('push')
  Assert-Eq $Rc 0 'A pushes a change'
  Invoke-Sync $LapB $RepoB @('pull')
  Assert-Eq $Rc 0 'second pull exits 0'
  Assert-Same (P $LapA 'CLAUDE.md') (P $LapB 'CLAUDE.md') "B received A's new CLAUDE.md"
  Assert-Eq (Count-Backups $LapB) 2 'each pull made its own backup folder'

  Put (P $RepoB 'local-commit.txt') 'diverge'
  Git-Run -C $RepoB add -A
  Git-Run -C $RepoB commit -q -m 'local only'
  Put (P $LapA 'CLAUDE.md') 'claude md from A, third edition, even longer than before'
  Invoke-Sync $LapA $RepoA @('push')
  Assert-Eq $Rc 0 'A pushes again'
  $before = Get-Text (P $LapB 'CLAUDE.md')
  Invoke-Sync $LapB $RepoB @('pull')
  Assert-True ($Rc -ne 0) "pull of a diverged repo exits non-zero (rc=$Rc)"
  Assert-Eq (Get-Text (P $LapB 'CLAUDE.md')) $before 'CLAUDE.md on B untouched after failed pull'
  Assert-Eq (Count-Backups $LapB) 2 'failed pull made no backup'

  # ---------------------------------------------------------------- 6b. pull without any remote
  Section 'pull works from a repo with no origin'
  $LapE = P $Tmp 'laptopE\claude'
  [void][System.IO.Directory]::CreateDirectory($LapE)
  Invoke-Sync $LapE $RepoC @('pull')
  Assert-Eq $Rc 0 'pull without origin exits 0'
  Assert-File (P $LapE 'CLAUDE.md') 'CLAUDE.md copied into empty SRC'
  Assert-Has $Stdout 'done - restart Claude Code' 'restart hint printed'
  Assert-Lacks $Stdout 'only on this laptop' 'nothing is local-only on a fresh folder'

  # ---------------------------------------------------------------- 6c. first push after git init + remote add (no upstream yet)
  Section "first push from a fresh 'git init' repo with a freshly added origin"
  $Origin2 = P $Tmp 'origin2.git'
  $RepoF = P $Tmp 'laptopF\repo'
  Git-Run init -q --bare -b main $Origin2
  New-Repo $RepoF
  Git-Run -C $RepoF remote add origin $Origin2
  Invoke-Sync $LapA $RepoF @('push')
  Assert-Eq $Rc 0 'first push (no upstream configured) exits 0'
  Assert-Eq (Invoke-Git -C $Origin2 rev-list --count main) '1' 'origin2 has the commit on main'
  Assert-Eq (Invoke-Git -C $RepoF rev-parse --abbrev-ref 'main@{upstream}') 'origin/main' 'local main tracks origin/main'
  Assert-File (P $RepoF 'CLAUDE.md') 'fresh repo has CLAUDE.md'
  Put (P $LapA 'CLAUDE.md') 'claude md from A, fourth edition, longest of all so far'
  Invoke-Sync $LapA $RepoF @('push')
  Assert-Eq $Rc 0 'second push from that repo exits 0'
  Assert-Eq (Invoke-Git -C $Origin2 rev-list --count main) '2' 'origin2 has both commits'
  Invoke-Sync $LapA $RepoF @('push')
  Assert-Has $Stdout 'nothing new' "push with no changes still prints 'nothing new'"
  Assert-Eq $Rc 0 'no-change push to an existing upstream exits 0'

  # ---------------------------------------------------------------- 6d. two pulls in the same second keep separate backups
  Section 'a backup folder that already exists gets a -N suffix'
  $LapG = P $Tmp 'laptopG\claude'
  Put (P $LapG 'CLAUDE.md') 'mine'
  $now = Get-Date
  # Pre-create the folders for every second the pull could land in.
  for ($i = -2; $i -le 20; $i++) {
    $name = 'sync-' + $now.AddSeconds($i).ToString('yyyyMMdd-HHmmss', $Inv)
    [void][System.IO.Directory]::CreateDirectory((P $LapG "backups/$name"))
  }
  Invoke-Sync $LapG $RepoC @('pull')
  $bk1 = Backup-Of $Stdout
  Assert-Eq $Rc 0 'pull exits 0'
  Assert-True ($bk1 -match 'sync-\d{8}-\d{6}-2$') "the taken name got a -2 suffix ($bk1)"
  Assert-Eq (Get-Text (P $bk1 'CLAUDE.md')) 'mine' 'that backup holds the original CLAUDE.md'
  Invoke-Sync $LapG $RepoC @('pull')
  $bk2 = Backup-Of $Stdout
  Assert-True (($bk2 -ne '') -and ($bk2 -ne $bk1)) "the next pull gets another folder ($bk2)"
  Assert-Same (P $RepoC 'CLAUDE.md') (P $bk2 'CLAUDE.md') 'second backup holds the already-pulled CLAUDE.md'

  # ---------------------------------------------------------------- 6e. pull refuses a folder that is not a git repo
  Section 'pull dies when the repo folder has no .git'
  $NoGit = P $Tmp 'nogit\repo'
  $LapH = P $Tmp 'laptopH\claude'
  Put (P $NoGit 'CLAUDE.md') 'must not be copied'
  Put (P $LapH 'CLAUDE.md') 'mine'
  Invoke-Sync $LapH $NoGit @('pull')
  Assert-Eq $Rc 1 'pull without .git exits 1'
  Assert-Has $Stderr 'not a git repository' 'pull without .git says why, on stderr'
  Assert-Eq $Stdout '' 'nothing on stdout'
  Assert-Absent (P $LapH 'backups') 'no backup folder created'
  Assert-Eq (Get-Text (P $LapH 'CLAUDE.md')) 'mine' 'SRC untouched'
  Invoke-Sync $LapH (P $Tmp 'does-not-exist') @('pull')
  Assert-Eq $Rc 1 'pull with a missing repo folder exits 1'
  Assert-Absent (P $LapH 'backups') 'still no backup folder'
  Invoke-Sync $LapA $NoGit @('push')
  Assert-Eq $Rc 1 'push without .git exits 1'
  Assert-Has $Stderr 'not a git repository' 'push without .git says why'
  Invoke-Sync (P $Tmp 'no-such-claude') $RepoC @('push')
  Assert-Eq $Rc 1 'push with a missing SRC exits 1'
  Assert-Has $Stderr 'no such directory' 'push with a missing SRC says why'

  # ---------------------------------------------------------------- 6f. push to an origin when there is no commit yet
  Section 'push skips git push when the repo has no commit yet'
  $Origin3 = P $Tmp 'origin3.git'
  $RepoI = P $Tmp 'laptopI\repo'
  $LapI = P $Tmp 'laptopI\claude'
  Git-Run init -q --bare -b main $Origin3
  New-Repo $RepoI
  Git-Run -C $RepoI remote add origin $Origin3
  [void][System.IO.Directory]::CreateDirectory($LapI)
  Invoke-Sync $LapI $RepoI @('push')
  Assert-Eq $Rc 0 'push with origin but no commit exits 0'
  Assert-Has $Stdout 'nothing to push yet' "prints 'nothing to push yet'"
  Assert-Lacks $Stderr 'fatal' 'no git error shown'
  Assert-Lacks $Stderr 'error:' 'no error shown'
  Assert-Eq (Invoke-Git -C $Origin3 rev-list --all --count) '0' 'origin3 is still empty'

  # ---------------------------------------------------------------- 6g. push refuses when the other laptop pushed first
  Section 'stale clone: push refuses, then pull + push recovers'
  $Origin4 = P $Tmp 'origin4.git'
  $LapJ = P $Tmp 'laptopJ\claude'
  $RepoJ = P $Tmp 'laptopJ\repo'
  $LapK = P $Tmp 'laptopK\claude'
  $RepoK = P $Tmp 'laptopK\repo'
  Git-Run init -q --bare -b main $Origin4
  Git-Run clone -q $Origin4 $RepoJ
  Build-A $LapJ
  Invoke-Sync $LapJ $RepoJ @('push')
  Assert-Eq $Rc 0 "J's first push exits 0"
  Git-Run clone -q $Origin4 $RepoK
  Build-A $LapK
  Put (P $LapJ 'CLAUDE.md') 'claude md from J, newer'
  Invoke-Sync $LapJ $RepoJ @('push')
  Assert-Eq $Rc 0 'J pushes newer settings'
  Assert-Eq (Invoke-Git -C $Origin4 rev-list --count main) '2' 'origin4 has 2 commits'
  Put (P $LapK 'CLAUDE.md') 'claude md edited on K while its clone is stale, longer'
  Put (P $LapK 'agents/k-new.md') 'new agent on K'
  $headBefore = Invoke-Git -C $RepoK rev-parse HEAD
  Invoke-Sync $LapK $RepoK @('push')
  $wantMsg = @(
    'error: your other laptop pushed newer settings.',
    "run: $SyncCmd pull   (your current files are backed up first)",
    'then redo your change and push again.'
  ) -join '|'
  Assert-Eq $Rc 1 'stale push exits 1'
  Assert-Eq ((@(Lines $Stderr)) -join '|') $wantMsg 'stale push prints exactly the three-line message on stderr'
  Assert-Eq $Stdout '' 'stale push prints nothing on stdout'
  Assert-Eq (Invoke-Git -C $RepoK rev-parse HEAD) $headBefore 'stale push made no commit'
  Assert-Eq (Invoke-Git -C $RepoK status --porcelain) '' 'stale push left the repo working tree unchanged'
  Assert-Absent (P $RepoK 'agents/k-new.md') 'stale push copied nothing into the repo'
  Assert-Eq (Get-Text (P $RepoK 'CLAUDE.md')) 'claude md from A' 'repo CLAUDE.md untouched by stale push'
  Invoke-Sync $LapK $RepoK @('pull')
  Assert-Eq $Rc 0 'K pull succeeds after the refusal'
  Assert-Eq (Get-Text (P $LapK 'CLAUDE.md')) 'claude md from J, newer' "K got J's newer CLAUDE.md"
  $kb = Backup-Of $Stdout
  Assert-Eq (Get-Text (P $kb 'CLAUDE.md')) 'claude md edited on K while its clone is stale, longer' "K's own edit is in the backup"
  Assert-File (P $LapK 'agents/k-new.md') "K's local-only agent survived the pull"
  Put (P $LapK 'CLAUDE.md') 'claude md redone on K after the pull, longer still than before'
  Invoke-Sync $LapK $RepoK @('push')
  Assert-Eq $Rc 0 'K push after pull exits 0'
  Assert-Eq (Invoke-Git -C $Origin4 rev-list --count main) '3' "origin4 has K's commit"
  Assert-Eq (Invoke-Git -C $Origin4 show main:CLAUDE.md) 'claude md redone on K after the pull, longer still than before' "origin has K's redone change"
  Git-Run -C $Origin4 cat-file -e main:agents/k-new.md
  Assert-Eq $script:GitRc 0 "origin has K's new agent"

  # A clone made while origin was still empty has no commit at all; it is behind too.
  Section 'stale clone with no commit of its own is refused as well'
  $Origin6 = P $Tmp 'origin6.git'
  $LapP1 = P $Tmp 'laptopP1\claude'
  $RepoP1 = P $Tmp 'laptopP1\repo'
  $LapP2 = P $Tmp 'laptopP2\claude'
  $RepoP2 = P $Tmp 'laptopP2\repo'
  Git-Run init -q --bare -b main $Origin6
  Git-Run clone -q $Origin6 $RepoP1
  Git-Run clone -q $Origin6 $RepoP2
  Build-A $LapP1
  Build-A $LapP2
  Invoke-Sync $LapP1 $RepoP1 @('push')
  Assert-Eq $Rc 0 'P1 pushes first'
  Invoke-Sync $LapP2 $RepoP2 @('push')
  Assert-Eq $Rc 1 'push from a clone with no commit exits 1 when origin has commits'
  Assert-Has $Stderr 'your other laptop pushed newer settings.' 'same message'
  Assert-Absent (P $RepoP2 'CLAUDE.md') 'nothing copied into the repo'

  # ---------------------------------------------------------------- 6h. an ahead-only repo still pushes its pending commit
  Section 'pending local commit (earlier push failed) gets pushed'
  $Origin5 = P $Tmp 'origin5.git'
  $LapL = P $Tmp 'laptopL\claude'
  $RepoL = P $Tmp 'laptopL\repo'
  Git-Run init -q --bare -b main $Origin5
  Git-Run clone -q $Origin5 $RepoL
  Build-A $LapL
  Invoke-Sync $LapL $RepoL @('push')
  Assert-Eq $Rc 0 "L's first push exits 0"
  Put (P $Origin5 'hooks/pre-receive') "#!/bin/sh`nexit 1"
  Put (P $LapL 'CLAUDE.md') 'claude md on L, edit one, longer than before'
  Invoke-Sync $LapL $RepoL @('push')
  if ($Rc -ne 0) {
    Ok 'push rejected by the origin exits non-zero'
    Assert-Eq (Invoke-Git -C $RepoL rev-list --count 'origin/main..HEAD') '1' 'one commit is pending locally'
    Remove-Item -LiteralPath (P $Origin5 'hooks/pre-receive') -Force
    Invoke-Sync $LapL $RepoL @('push')
    Assert-Eq $Rc 0 'next push exits 0'
    Assert-Has $Stdout 'nothing new' 'nothing new to copy'
    Assert-Eq (Invoke-Git -C $Origin5 rev-list --count main) '2' 'the pending commit reached origin5'
    Assert-Eq (Invoke-Git -C $Origin5 rev-parse main) (Invoke-Git -C $RepoL rev-parse HEAD) 'origin5 main equals local HEAD'
  } else {
    Ok 'skipped: this git does not run the pre-receive hook (the push went through)'
  }
  Put (P $LapL 'CLAUDE.md') 'claude md on L, edit two, longer than before again'
  Invoke-Sync $LapL $RepoL @('push')
  Assert-Eq $Rc 0 'later push with a new change exits 0'

  # ---------------------------------------------------------------- 6i. fetch failure stops the push before anything is copied
  Section 'push dies when origin cannot be fetched'
  $countBefore = [int](Invoke-Git -C $Origin5 rev-list --count main)
  Put (P $LapL 'CLAUDE.md') 'claude md on L, edit three, origin unreachable now'
  Put (P $LapL 'agents/l-new.md') 'new agent on L'
  Move-Item -LiteralPath $Origin5 -Destination ($Origin5 + '.away')
  $headBefore = Invoke-Git -C $RepoL rev-parse HEAD
  Invoke-Sync $LapL $RepoL @('push')
  Assert-Eq $Rc 1 'push with unreachable origin exits 1'
  Assert-Has $Stderr 'error:' 'an error message is printed on stderr'
  Assert-Has $Stderr 'git fetch failed' 'the message says the fetch failed'
  Assert-Eq (Invoke-Git -C $RepoL rev-parse HEAD) $headBefore 'no commit made'
  Assert-Eq (Invoke-Git -C $RepoL status --porcelain) '' 'repo working tree unchanged'
  Assert-Absent (P $RepoL 'agents/l-new.md') 'nothing copied into the repo'
  Move-Item -LiteralPath ($Origin5 + '.away') -Destination $Origin5
  Invoke-Sync $LapL $RepoL @('push')
  Assert-Eq $Rc 0 'push works again once origin is back'
  Assert-Eq (Invoke-Git -C $Origin5 rev-list --count main) ($countBefore + 1) 'origin5 has the new commit'

  # ---------------------------------------------------------------- 6j. memory is not synced
  Section 'memory under projects is not synced, in either direction'
  $LapM1 = P $Tmp 'laptopM1\claude'
  $LapM2 = P $Tmp 'laptopM2\claude'
  $LapM3 = P $Tmp 'laptopM3\claude'
  $RepoM = P $Tmp 'laptopM\repo'
  New-Repo $RepoM
  Put (P $LapM1 'CLAUDE.md') 'claude md on M1'
  Put (P $LapM1 'projects/C--Users-test/memory/MEMORY.md') 'memory index on M1'
  Put (P $LapM1 'projects/C--Users-test/memory/sub/note.md') 'memory note on M1'
  Put (P $LapM1 'projects/C--Users-test/other.jsonl') 'session log on M1'
  Invoke-Sync $LapM1 $RepoM @('push')
  Assert-Eq $Rc 0 'push of a laptop that has memory exits 0'
  Assert-File (P $RepoM 'CLAUDE.md') 'the other items are still pushed'
  Assert-Absent (P $RepoM 'projects') 'push copies nothing from projects into the repo (no projects folder)'
  Assert-Eq (Invoke-Git -C $RepoM ls-files projects) '' 'nothing under projects is tracked in the repo'
  # a repo that still holds a projects folder (an old checkout) must not reach the laptop
  Put (P $RepoM "$OldMemRoot/memory/from-repo.md") 'memory an old repo still holds'
  Put (P $LapM2 'projects/C--Users-test/memory/MEMORY.md') 'memory index on M2'
  Put (P $LapM2 'projects/C--Users-test/memory/b-only.md') 'memory only on M2'
  Invoke-Sync $LapM2 $RepoM @('pull')
  Assert-Eq $Rc 0 'pull onto a laptop that has memory exits 0'
  Assert-Same (P $RepoM 'CLAUDE.md') (P $LapM2 'CLAUDE.md') 'the other items are still pulled'
  Assert-Eq (Get-Text (P $LapM2 'projects/C--Users-test/memory/MEMORY.md')) 'memory index on M2' "pull leaves this laptop's memory file unchanged"
  Assert-Eq (Get-Text (P $LapM2 'projects/C--Users-test/memory/b-only.md')) 'memory only on M2' "pull leaves this laptop's other memory file unchanged"
  Assert-Absent (P $LapM2 $OldMemRoot) 'a projects file in the repo is not pulled onto the laptop'
  $m2Files = @(Get-ChildItem -LiteralPath (P $LapM2 'projects') -Recurse -File -Force)
  Assert-Eq $m2Files.Count 2 'nothing was added under this laptop projects folder'
  Assert-Lacks $Stdout 'only on this laptop: projects' "pull does not list the laptop's memory as local-only"
  Assert-Absent (P (Backup-Of $Stdout) 'projects') 'the backup does not hold projects (it is not an item)'
  [void][System.IO.Directory]::CreateDirectory($LapM3)
  Invoke-Sync $LapM3 $RepoM @('pull')
  Assert-Eq $Rc 0 'pull onto a laptop without projects exits 0'
  Assert-Absent (P $LapM3 'projects') 'pull does not create projects on a laptop that has none'

  # ---------------------------------------------------------------- 6k. default repo folder
  Section 'without REPO_DIR the repo is the folder that holds sync.ps1'
  $RepoR = P $Tmp 'laptopR\repo'
  $LapR = P $Tmp 'laptopR\claude'
  $LapR2 = P $Tmp 'laptopR2\claude'
  New-Repo $RepoR
  Copy-Item -LiteralPath $SyncPs1 -Destination (P $RepoR 'sync.ps1')
  Put (P $LapR 'CLAUDE.md') 'claude md on R'
  # REPO_DIR is removed from the child; CLAUDE_DIR stays a temp folder (Invoke-Proc refuses anything else)
  $copied = '-NoProfile -ExecutionPolicy Bypass -File "' + (P $RepoR 'sync.ps1') + '"'
  Invoke-Proc $HostExe ($copied + ' push') @{ CLAUDE_DIR = $LapR; REPO_DIR = $null }
  Assert-Eq $Rc 0 'push with REPO_DIR unset exits 0'
  Assert-Has $Stdout 'no remote yet; committed locally' 'it committed in the repo next to the script'
  Assert-Eq (Get-Text (P $RepoR 'CLAUDE.md')) 'claude md on R' 'CLAUDE.md landed in the script folder'
  Put (P $RepoR 'agents/from-repo.md') 'agent from the repo'
  Invoke-Proc $HostExe ($copied + ' pull') @{ CLAUDE_DIR = $LapR2; REPO_DIR = $null }
  Assert-Eq $Rc 0 'pull with REPO_DIR unset exits 0'
  Assert-Eq (Get-Text (P $LapR2 'agents/from-repo.md')) 'agent from the repo' 'pull read the script folder'

  # ---------------------------------------------------------------- 8. settings.json
  Section 'settings.json pull: hooks/statusLine stay local, replaced keys keep their place'
  $S1c = P $Tmp 'S1\claude'
  $S1r = P $Tmp 'S1\repo'
  New-Repo $S1r
  Put (P $S1r 'settings.json') '{"model":"m-repo","hooks":{"Stop":"mac"},"autoCompactWindow":400000,"statusLine":{"command":"mac-status"},"theme":"dark"}'
  Put (P $S1c 'settings.json') '{"theme":"light","statusLine":{"command":"win-status"},"hooks":{"Stop":"win"},"localOnly":1}'
  Invoke-Sync $S1c $S1r @('pull')
  Assert-Eq $Rc 0 'pull exits 0'
  $s1 = P $S1c 'settings.json'
  $j1 = Read-Json $s1
  Assert-Eq (Keys-Of $j1) 'model,hooks,autoCompactWindow,statusLine,theme' "the repo's key order is kept"
  Assert-Eq $j1.hooks.Stop 'win' 'hooks: the local value'
  Assert-Eq $j1.statusLine.command 'win-status' 'statusLine: the local value'
  Assert-Eq $j1.model 'm-repo' 'model: the repo value'
  Assert-Eq $j1.autoCompactWindow 400000 'autoCompactWindow: the repo value'
  Assert-Eq $j1.theme 'dark' 'theme: the repo value'
  Assert-True (-not (Has-Bom $s1)) 'no BOM written'
  Assert-True ([System.IO.File]::ReadAllText($s1).EndsWith("`n")) 'ends with a newline'
  Assert-True (-not (Has-Cr $s1)) 'no CR bytes written'
  $bk = Backup-Of $Stdout
  Assert-Eq (Read-Json (P $bk 'settings.json')).localOnly 1 'the backup has the old local file'
  $h0 = Hash-Of $s1
  $t0 = Stamp-Of $s1
  Start-Sleep -Milliseconds 1200
  Invoke-Sync $S1c $S1r @('pull')
  Assert-Eq $Rc 0 'second pull exits 0'
  Assert-Eq (Hash-Of $s1) $h0 'settings.json untouched when nothing changed (same bytes)'
  Assert-Eq (Stamp-Of $s1) $t0 'settings.json untouched when nothing changed (same write time)'

  Section 'settings.json pull: the local file has no hooks/statusLine, or does not exist'
  $S2c = P $Tmp 'S2\claude'
  $S2r = P $Tmp 'S2\repo'
  New-Repo $S2r
  Put (P $S2r 'settings.json') '{"model":"m-repo","hooks":{"Stop":"mac"},"autoCompactWindow":400000,"statusLine":{"command":"mac-status"},"theme":"dark"}'
  Put (P $S2c 'settings.json') '{"theme":"x"}'
  Invoke-Sync $S2c $S2r @('pull')
  Assert-Eq $Rc 0 'pull exits 0'
  Assert-Eq (Keys-Of (Read-Json (P $S2c 'settings.json'))) 'model,autoCompactWindow,theme' "the repo's hooks/statusLine are dropped"
  $S3c = P $Tmp 'S3\claude'
  [void][System.IO.Directory]::CreateDirectory($S3c)
  Invoke-Sync $S3c $S2r @('pull')
  Assert-Eq $Rc 0 'pull into a folder without settings.json exits 0'
  Assert-Eq (Keys-Of (Read-Json (P $S3c 'settings.json'))) 'model,autoCompactWindow,theme' 'a new settings.json has no hooks/statusLine either'

  Section 'settings.json push: hooks/statusLine stay in the repo, the rest comes from this laptop'
  $S4c = P $Tmp 'S4\claude'
  $S4r = P $Tmp 'S4\repo'
  New-Repo $S4r
  Put (P $S4r 'settings.json') '{"statusLine":{"command":"mac-status"},"model":"old","hooks":{"Stop":"mac"}}'
  Put (P $S4c 'settings.json') '{"model":"m-win","hooks":{"Stop":"win"},"autoCompactWindow":123,"statusLine":{"command":"win-status"},"theme":"light"}'
  $local4 = Hash-Of (P $S4c 'settings.json')
  Invoke-Sync $S4c $S4r @('push')
  Assert-Eq $Rc 0 'push exits 0'
  $j4 = Read-Json (P $S4r 'settings.json')
  Assert-Eq (Keys-Of $j4) 'model,hooks,autoCompactWindow,statusLine,theme' "this laptop's key order is kept"
  Assert-Eq $j4.hooks.Stop 'mac' "hooks: the repo's value (the other laptop's hooks are never overwritten)"
  Assert-Eq $j4.statusLine.command 'mac-status' "statusLine: the repo's value"
  Assert-Eq $j4.model 'm-win' 'model: this laptop'
  Assert-Eq $j4.autoCompactWindow 123 'autoCompactWindow: this laptop'
  Assert-Eq (Hash-Of (P $S4c 'settings.json')) $local4 'the local file is not touched by a push'
  Assert-Eq (Invoke-Git -C $S4r rev-list --count HEAD) '1' 'the change was committed'
  Assert-Eq (Invoke-Git -C $S4r status --porcelain) '' 'repo is clean after push'

  Section 'settings.json push: hooks/statusLine that only the repo has go at the end'
  $S5c = P $Tmp 'S5\claude'
  $S5r = P $Tmp 'S5\repo'
  New-Repo $S5r
  Put (P $S5r 'settings.json') '{"hooks":{"Stop":"mac"},"statusLine":{"command":"mac-status"}}'
  Put (P $S5c 'settings.json') '{"model":"m"}'
  Invoke-Sync $S5c $S5r @('push')
  Assert-Eq $Rc 0 'push exits 0'
  Assert-Eq (Keys-Of (Read-Json (P $S5r 'settings.json'))) 'model,hooks,statusLine' 'the repo hooks/statusLine are kept, after the local keys'

  Section 'settings.json is left alone when the result means the same'
  $S6c = P $Tmp 'S6\claude'
  $S6r = P $Tmp 'S6\repo'
  New-Repo $S6r
  Put (P $S6r 'settings.json') '{"a":1,"hooks":{"x":1}}'
  Put (P $S6c 'settings.json') '{"a":1,"hooks":{"x":2}}'
  $s6 = P $S6c 'settings.json'
  $h6 = Hash-Of $s6
  $t6 = Stamp-Of $s6
  Start-Sleep -Milliseconds 1200
  Invoke-Sync $S6c $S6r @('pull')
  Assert-Eq $Rc 0 'pull exits 0'
  Assert-Eq (Hash-Of $s6) $h6 'compact file not reformatted by pull (same bytes)'
  Assert-Eq (Stamp-Of $s6) $t6 'compact file not rewritten by pull (same write time)'
  Put (P $S6r 'settings.json') '{"a":1,"hooks":{"x":2}}'
  Put (P $S6c 'settings.json') '{"a":1,"hooks":{"x":9}}'
  $r6 = P $S6r 'settings.json'
  $h6r = Hash-Of $r6
  $t6r = Stamp-Of $r6
  Git-Run -C $S6r add -A
  Git-Run -C $S6r commit -q -m 'seed'
  Start-Sleep -Milliseconds 1200
  Invoke-Sync $S6c $S6r @('push')
  Assert-Eq $Rc 0 'push exits 0'
  Assert-Has $Stdout 'nothing new' 'push of an equal result commits nothing'
  Assert-Eq (Hash-Of $r6) $h6r 'repo file not reformatted by push (same bytes)'
  Assert-Eq (Stamp-Of $r6) $t6r 'repo file not rewritten by push (same write time)'

  Section 'settings.json: a BOM in the source is accepted and not passed on'
  $S8c = P $Tmp 'S8\claude'
  $S8r = P $Tmp 'S8\repo'
  New-Repo $S8r
  $cafe = 'caf' + [string][char]0x00E9
  [void][System.IO.Directory]::CreateDirectory($S8r)
  [System.IO.File]::WriteAllText((P $S8r 'settings.json'), ('{"model":"' + $cafe + '","n":1}' + "`n"), (New-Object System.Text.UTF8Encoding $true))
  Put (P $S8c 'settings.json') '{"hooks":{"a":1}}'
  Invoke-Sync $S8c $S8r @('pull')
  Assert-Eq $Rc 0 'pull of a BOM source exits 0'
  $s8 = P $S8c 'settings.json'
  Assert-True (-not (Has-Bom $s8)) 'result has no BOM'
  Assert-Eq (Read-Json $s8).model $cafe 'non-ASCII text survives'
  Assert-Eq (Keys-Of (Read-Json $s8)) 'model,n,hooks' 'keys as expected'

  Section 'settings.json that is not valid JSON aborts before anything changes'
  $I1c = P $Tmp 'I1\claude'
  $I1r = P $Tmp 'I1\repo'
  New-Repo $I1r
  Put (P $I1r 'settings.json') '{"a":1}'
  Put (P $I1r 'CLAUDE.md') 'from the repo'
  Put (P $I1c 'settings.json') '{ not json'
  Invoke-Sync $I1c $I1r @('pull')
  Assert-Eq $Rc 1 'pull with an invalid local settings.json exits 1'
  Assert-Has $Stderr 'not valid JSON' 'and says why, on stderr'
  Assert-Absent (P $I1c 'backups') 'no backup folder created'
  Assert-Absent (P $I1c 'CLAUDE.md') 'nothing was copied'
  Assert-Eq (Get-Text (P $I1c 'settings.json')) '{ not json' 'the invalid file is untouched'
  Put (P $I1c 'settings.json') '{"a":2}'
  Put (P $I1r 'settings.json') '{ nope'
  Invoke-Sync $I1c $I1r @('pull')
  Assert-Eq $Rc 1 'pull with an invalid repo settings.json exits 1'
  Assert-Has $Stderr 'not valid JSON' 'and says why'
  Assert-Absent (P $I1c 'backups') 'no backup folder created either'
  Assert-Absent (P $I1c 'CLAUDE.md') 'nothing was copied either'
  Put (P $I1c 'settings.json') '[1,2]'
  Put (P $I1r 'settings.json') '{"a":1}'
  Invoke-Sync $I1c $I1r @('pull')
  Assert-Eq $Rc 1 'pull with a settings.json that is not an object exits 1'
  Assert-Absent (P $I1c 'backups') 'no backup folder for a non-object either'
  $I2c = P $Tmp 'I2\claude'
  $I2r = P $Tmp 'I2\repo'
  New-Repo $I2r
  Put (P $I2c 'settings.json') '{ not json'
  Put (P $I2c 'agents/a.md') 'agent'
  Invoke-Sync $I2c $I2r @('push')
  Assert-Eq $Rc 1 'push with an invalid local settings.json exits 1'
  Assert-Has $Stderr 'not valid JSON' 'and says why'
  Assert-Absent (P $I2r 'agents') 'nothing was copied into the repo'
  Put (P $I2c 'settings.json') '{"a":1}'
  Put (P $I2r 'settings.json') '{ nope'
  Invoke-Sync $I2c $I2r @('push')
  Assert-Eq $Rc 1 'push with an invalid repo settings.json exits 1'
  Assert-Absent (P $I2r 'agents') 'nothing was copied into the repo either'

  # ---------------------------------------------------------------- 7. usage and the cmd wrapper
  Section 'bad arguments'
  $usage = 'Usage: sync.ps1 push|pull'
  Invoke-Sync $LapA $RepoA @()
  Assert-Eq $Rc 1 'no argument exits 1'
  Assert-Eq ((@(Lines $Stderr)) -join '|') $usage 'no argument prints usage on stderr'
  Assert-Eq $Stdout '' 'and nothing on stdout'
  Invoke-Sync $LapA $RepoA @('bogus')
  Assert-Eq $Rc 1 'unknown argument exits 1'
  Assert-Eq ((@(Lines $Stderr)) -join '|') $usage 'unknown argument prints usage'
  Invoke-Sync $LapA $RepoA @('push', 'extra')
  Assert-Eq $Rc 1 'extra argument exits 1'
  Assert-Has $Stderr $usage 'extra argument prints usage'
  Invoke-Sync $LapA $RepoA @('PUSH')
  Assert-Eq $Rc 1 'the mode is case sensitive'

  Section 'sync.cmd wrapper and .gitattributes'
  $cmdText = [System.IO.File]::ReadAllText($SyncCmd).Replace("`r`n", "`n")
  Assert-Eq $cmdText ('@powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0sync.ps1" %*' + "`n" + '@exit /b %ERRORLEVEL%' + "`n") 'sync.cmd runs sync.ps1 with the execution policy bypassed'
  $attr = (Get-Text (Join-Path $RepoRoot '.gitattributes')).Replace("`r`n", "`n")
  Assert-Eq $attr ('* text=auto eol=lf' + "`n" + '*.cmd text eol=crlf') '.gitattributes keeps files LF and sync.cmd CRLF'
  $cmdExe = $env:ComSpec
  Invoke-Proc $cmdExe ('/c ""' + $SyncCmd + '" bogus"') @{ CLAUDE_DIR = $LapA; REPO_DIR = $RepoA }
  Assert-Eq $Rc 1 'sync.cmd passes the exit code through'
  Assert-Has $Stderr $usage 'sync.cmd passes the arguments through'
  $LapW = P $Tmp 'laptopW\claude'
  [void][System.IO.Directory]::CreateDirectory($LapW)
  Invoke-Proc $cmdExe ('/c ""' + $SyncCmd + '" pull"') @{ CLAUDE_DIR = $LapW; REPO_DIR = $RepoC }
  Assert-Eq $Rc 0 'sync.cmd pull exits 0'
  Assert-Has $Stdout 'done - restart Claude Code' 'sync.cmd pull runs sync.ps1'
  Assert-File (P $LapW 'CLAUDE.md') 'sync.cmd pull copied the repo into SRC'
} catch {
  Bad "unexpected error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
} finally {
  Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- summary
[Console]::Out.WriteLine('')
[Console]::Out.WriteLine("passed: $($script:Pass)  failed: $($script:Fail)")
if ($script:Fail -eq 0) { exit 0 } else { exit 1 }
