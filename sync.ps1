# Copy portable Claude Code config between laptops through a git repo.
# Windows PowerShell 5.1 twin of sync.sh (same behaviour, see notes below).
#
#   sync.ps1 push   SRC -> repo, commit, git push (refuses if origin is ahead)
#   sync.ps1 pull   git pull, back up SRC, repo -> SRC (never deletes in SRC)
#
# SRC defaults to %USERPROFILE%\.claude (override: CLAUDE_DIR); the repo defaults to the
# folder this script lives in (override: REPO_DIR). Run it through sync.cmd so
# the execution policy does not get in the way.
#
# Differences from sync.sh:
#   1. settings.json: the keys "hooks" and "statusLine" are per laptop and never
#      cross over. The copy keeps the destination file's values for them
#      (dropped when the destination has none).
#   2. pull does not scan hook commands for missing paths (hooks are per laptop).
#
# Source is ASCII only: 5.1 reads a BOM-less script as ANSI.
$ErrorActionPreference = 'Stop'

if ($args.Count -ne 1 -or ($args[0] -cne 'push' -and $args[0] -cne 'pull')) {
  [Console]::Error.WriteLine('Usage: sync.ps1 push|pull')
  exit 1
}
$Mode = [string]$args[0]

function Get-AbsPath([string]$Path) {
  # PowerShell's current folder is not the .NET one, so resolve through the session.
  $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
  $trim = $full.TrimEnd([char[]]'\/')
  # no trailing separator: a quoted "C:\dir\" argument would eat its closing quote
  if ($trim.Length -lt 3) { return $full }
  return $trim
}

# Claude Code on Windows keeps its folder under %USERPROFILE%; 5.1's $HOME is
# HOMEDRIVE+HOMEPATH and can be a different folder.
$UserHome = $env:USERPROFILE
if ([string]::IsNullOrEmpty($UserHome)) { $UserHome = $HOME }
if ([string]::IsNullOrEmpty($env:CLAUDE_DIR)) { $SrcDir = Join-Path $UserHome '.claude' } else { $SrcDir = $env:CLAUDE_DIR }
$SrcDir = Get-AbsPath $SrcDir
if ([string]::IsNullOrEmpty($env:REPO_DIR)) { $RepoDir = $PSScriptRoot } else { $RepoDir = $env:REPO_DIR }
$RepoDir = Get-AbsPath $RepoDir
$SelfCmd = Join-Path $PSScriptRoot 'sync.cmd'
if ([string]::IsNullOrEmpty($env:COMPUTERNAME)) { $Computer = [System.Environment]::MachineName } else { $Computer = $env:COMPUTERNAME }

# Local = path relative to SRC, Repo = path relative to the repo (the same for
# every item). Anchored = paths excluded only at that place, relative to the item
# (skills/synced is synced by the claude.ai account; hooks/state is runtime
# state), so a file or folder of the same name elsewhere is still copied.
$Items = @(
  [pscustomobject]@{ Local = 'settings.json'; Repo = 'settings.json'; Anchored = @(); Settings = $true },
  [pscustomobject]@{ Local = 'CLAUDE.md'; Repo = 'CLAUDE.md'; Anchored = @(); Settings = $false },
  [pscustomobject]@{ Local = 'statusline-context.py'; Repo = 'statusline-context.py'; Anchored = @(); Settings = $false },
  [pscustomobject]@{ Local = 'agents'; Repo = 'agents'; Anchored = @(); Settings = $false },
  [pscustomobject]@{ Local = 'skills'; Repo = 'skills'; Anchored = @('synced'); Settings = $false },
  [pscustomobject]@{ Local = 'hooks'; Repo = 'hooks'; Anchored = @('state'); Settings = $false }
)

# settings.json keys that belong to one laptop (Mac paths in hooks do not work here).
$PerLaptopKeys = @('hooks', 'statusLine')

function Die([string]$Message) {
  [Console]::Error.WriteLine("error: $Message")
  exit 1
}

function Say([string]$Message) {
  [Console]::Out.WriteLine($Message)
}

function Format-Now([string]$Format) {
  # invariant culture: ':' and the digits must not change with the Windows locale
  return (Get-Date).ToString($Format, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-Dir([string]$Path) { return [System.IO.Directory]::Exists($Path) }
function Test-File([string]$Path) { return [System.IO.File]::Exists($Path) }
function Test-Any([string]$Path) { return ([System.IO.Directory]::Exists($Path) -or [System.IO.File]::Exists($Path)) }

# Join-Rel BASE REL: REL uses '/', the result uses the platform separator.
function Join-Rel([string]$Base, [string]$Rel) {
  if ($Rel.Length -eq 0) { return $Base }
  return [System.IO.Path]::Combine($Base, $Rel.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
}

# Excluded everywhere: __pycache__, .DS_Store, *.log, *.bak* (any path segment,
# like rsync). Excluded only at an exact place: the Anchored paths (relative to
# the item root, '/' separated).
function Test-Excluded([string]$Name, [string]$Rel, [string[]]$Anchored) {
  if ($Name -eq '__pycache__' -or $Name -eq '.DS_Store') { return $true }
  if ($Name -like '*.log' -or $Name -like '*.bak*') { return $true }
  foreach ($a in $Anchored) {
    if ($Rel -eq $a -or $Rel -like ($a + '/*')) { return $true }
  }
  return $false
}

# Add-Tree DIR PREFIX ANCHORED FILES DIRS: fill two lists with the relative
# paths ('/' separated) under DIR, hidden entries included, excluded entries
# (and everything below an excluded folder) left out.
function Add-Tree([string]$Dir, [string]$Prefix, [string[]]$Anchored, $Files, $Dirs) {
  foreach ($e in @(Get-ChildItem -LiteralPath $Dir -Force)) {
    $rel = $Prefix + $e.Name
    if (Test-Excluded $e.Name $rel $Anchored) { continue }
    if ($e.PSIsContainer) {
      [void]$Dirs.Add($rel)
      Add-Tree $e.FullName ($rel + '/') $Anchored $Files $Dirs
    } else {
      [void]$Files.Add($rel)
    }
  }
}

# Copy one file unless the destination has the same size and write time (the
# copy keeps the write time, so an unchanged file is skipped next time).
function Copy-One([string]$From, [string]$To) {
  $parent = [System.IO.Path]::GetDirectoryName($To)
  [void][System.IO.Directory]::CreateDirectory($parent)
  if (Test-File $To) {
    $s = New-Object System.IO.FileInfo -ArgumentList $From
    $d = New-Object System.IO.FileInfo -ArgumentList $To
    if ($s.Length -eq $d.Length -and $s.LastWriteTimeUtc -eq $d.LastWriteTimeUtc) { return }
    # CopyFile refuses to overwrite a hidden or read-only file
    [System.IO.File]::SetAttributes($To, [System.IO.FileAttributes]::Normal)
  }
  [System.IO.File]::Copy($From, $To, $true)
}

# Copy-Tree FROM TO ANCHORED DELETE: copy a folder. DELETE removes files in TO
# that FROM lacks (never an excluded path) and folders that end up empty.
function Copy-Tree([string]$From, [string]$To, [string[]]$Anchored, [bool]$Delete) {
  $fromFiles = New-Object 'System.Collections.Generic.List[string]'
  $fromDirs = New-Object 'System.Collections.Generic.List[string]'
  Add-Tree $From '' $Anchored $fromFiles $fromDirs
  [void][System.IO.Directory]::CreateDirectory($To)

  if ($Delete) {
    $keepFiles = @{}
    foreach ($r in $fromFiles) { $keepFiles[$r] = $true }
    $keepDirs = @{}
    foreach ($r in $fromDirs) { $keepDirs[$r] = $true }
    $oldFiles = New-Object 'System.Collections.Generic.List[string]'
    $oldDirs = New-Object 'System.Collections.Generic.List[string]'
    Add-Tree $To '' $Anchored $oldFiles $oldDirs
    foreach ($r in $oldFiles) {
      if (-not $keepFiles.ContainsKey($r)) { Remove-Item -LiteralPath (Join-Rel $To $r) -Force }
    }
    # longest path first: a folder is looked at after everything below it
    foreach ($r in @($oldDirs | Sort-Object -Property Length -Descending)) {
      if (-not $keepDirs.ContainsKey($r)) {
        $p = Join-Rel $To $r
        if (@(Get-ChildItem -LiteralPath $p -Force).Count -eq 0) { Remove-Item -LiteralPath $p -Force }
      }
    }
  }

  foreach ($r in $fromDirs) { [void][System.IO.Directory]::CreateDirectory((Join-Rel $To $r)) }
  foreach ($r in $fromFiles) { Copy-One (Join-Rel $From $r) (Join-Rel $To $r) }
}

# Read-Settings PATH: $null when the file is missing; stops the script when the
# file is not a JSON object.
function Read-Settings([string]$Path) {
  if (-not (Test-File $Path)) { return $null }
  $obj = $null
  try {
    $text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'the file is empty' }
    $obj = $text | ConvertFrom-Json -ErrorAction Stop
  } catch {
    $why = $_.Exception.Message -replace '\s+', ' '
    Die "$Path is not valid JSON ($why)"
  }
  if ($obj -isnot [System.Management.Automation.PSCustomObject]) { Die "$Path is not a JSON object" }
  return $obj
}

# Assert-SettingsValid FROM TO: stop before anything is changed when a
# settings.json that is about to be used does not parse.
function Assert-SettingsValid([string]$From, [string]$To) {
  if (Test-File $From) {
    $null = Read-Settings $From
    $null = Read-Settings $To
  }
}

# The property of a parsed JSON object with exactly this name, or $null.
function Get-Prop($Obj, [string]$Name) {
  foreach ($p in $Obj.PSObject.Properties) {
    if ($p.Name -ceq $Name) { return $p }
  }
  return $null
}

# Sync-Settings FROM TO: write FROM to TO, but keep TO's own hooks/statusLine.
#   result  = FROM's keys in FROM's order; hooks/statusLine take TO's value (a
#             replaced key stays where it was) or are dropped when TO has none
#   extras  = hooks/statusLine that only TO has go at the end
# The file is left alone when the result means the same as TO already does, so
# formatting never causes churn. Written as UTF-8 without a BOM.
function Sync-Settings([string]$From, [string]$To) {
  $base = Read-Settings $From
  $other = Read-Settings $To
  $result = [ordered]@{}
  foreach ($p in $base.PSObject.Properties) {
    if ($PerLaptopKeys -ccontains $p.Name) {
      if ($null -ne $other) {
        $o = Get-Prop $other $p.Name
        if ($null -ne $o) { $result[$p.Name] = $o.Value }
      }
    } else {
      $result[$p.Name] = $p.Value
    }
  }
  if ($null -ne $other) {
    foreach ($name in $PerLaptopKeys) {
      if ($null -eq (Get-Prop $base $name)) {
        $o = Get-Prop $other $name
        if ($null -ne $o) { $result[$name] = $o.Value }
      }
    }
  }

  if ($null -ne $other) {
    $mine = ConvertTo-Json -Compress -Depth 100 -InputObject $result
    $theirs = ConvertTo-Json -Compress -Depth 100 -InputObject $other
    if ($mine -ceq $theirs) { return }
  }
  # 5.1 indents with CRLF; the repo files are LF
  $text = (ConvertTo-Json -Depth 100 -InputObject $result) -replace "`r`n", "`n"
  [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($To))
  if (Test-File $To) { [System.IO.File]::SetAttributes($To, [System.IO.FileAttributes]::Normal) }
  [System.IO.File]::WriteAllText($To, $text + "`n", (New-Object System.Text.UTF8Encoding $false))
}

# Sync-Item FROMROOT TOROOT FROMREL TOREL ITEM DELETE MERGE: copy one item, skip
# it when it does not exist. DELETE mirrors folders; MERGE applies the
# settings.json rule (a backup copies the file as it is).
function Sync-Item($FromRoot, $ToRoot, $FromRel, $ToRel, $Item, [bool]$Delete, [bool]$Merge) {
  $from = Join-Rel $FromRoot $FromRel
  $to = Join-Rel $ToRoot $ToRel
  if (Test-Dir $from) {
    Copy-Tree $from $to $Item.Anchored $Delete
  } elseif (Test-File $from) {
    if ($Merge -and $Item.Settings) { Sync-Settings $from $to } else { Copy-One $from $to }
  }
}

# Invoke-Git ARGS...: run git in the repo. Its stdout is the function output, its
# exit code lands in $script:GitRc (check it after every call). git's stderr is
# NOT redirected. ErrorActionPreference is Continue for the call because 5.1
# wraps native stderr lines in error records whenever this process's own stderr
# is redirected (a CI job, sync.cmd 2> log), and Stop would turn the first
# harmless line (git push progress) into a terminating error.
function Invoke-Git {
  $ErrorActionPreference = 'Continue'
  & git -C $RepoDir @args
  $script:GitRc = $LASTEXITCODE
}

function Test-HasOrigin {
  $remotes = @(Invoke-Git remote)
  if ($script:GitRc -ne 0) { Die 'git remote failed' }
  return ($remotes -ccontains 'origin')
}

# Die unless this repo has everything origin has. If the other laptop pushed
# first, our commit would be rejected and pull (--ff-only) would then refuse
# too, leaving this laptop stuck. A failed fetch dies as well. No upstream
# (empty origin, first push) means nothing to compare, so it passes.
function Assert-NotBehind {
  Invoke-Git fetch -q origin
  if ($script:GitRc -ne 0) { Die 'could not fetch from origin (git fetch failed); nothing was copied' }

  $upstream = ''
  $branch = ''
  $b = Invoke-Git symbolic-ref -q --short HEAD
  if ($script:GitRc -eq 0 -and $b) { $branch = ([string]$b).Trim() }
  if ($branch) {
    # the configured upstream, else origin/<branch> when that ref exists
    $u = Invoke-Git for-each-ref '--format=%(upstream)' "refs/heads/$branch"
    if ($script:GitRc -eq 0 -and $u) {
      $uref = ([string]$u).Trim()
      $null = Invoke-Git rev-parse -q --verify $uref
      if ($script:GitRc -eq 0) { $upstream = $uref }
    }
    if (-not $upstream) {
      $null = Invoke-Git rev-parse -q --verify "refs/remotes/origin/$branch"
      if ($script:GitRc -eq 0) { $upstream = "origin/$branch" }
    }
  }
  if (-not $upstream) { return }

  $null = Invoke-Git rev-parse -q --verify HEAD
  if ($script:GitRc -eq 0) {
    $count = Invoke-Git rev-list --count "HEAD..$upstream"
  } else {
    # a clone of an empty origin has no commit yet: everything upstream is new
    $count = Invoke-Git rev-list --count $upstream
  }
  if ($script:GitRc -ne 0) { Die 'git rev-list failed' }
  $behind = [int](([string]$count).Trim())
  if ($behind -gt 0) {
    [Console]::Error.WriteLine('error: your other laptop pushed newer settings.')
    [Console]::Error.WriteLine("run: $SelfCmd pull   (your current files are backed up first)")
    [Console]::Error.WriteLine('then redo your change and push again.')
    exit 1
  }
}

function Invoke-Push {
  if (-not (Test-Dir $SrcDir)) { Die "no such directory: $SrcDir" }
  if (-not (Test-Any (Join-Path $RepoDir '.git'))) { Die "$RepoDir is not a git repository" }

  Assert-SettingsValid (Join-Rel $SrcDir 'settings.json') (Join-Rel $RepoDir 'settings.json')
  $hasOrigin = Test-HasOrigin
  if ($hasOrigin) { Assert-NotBehind }

  foreach ($item in $Items) {
    Sync-Item $SrcDir $RepoDir $item.Local $item.Repo $item $true $true
  }

  Invoke-Git add -A
  if ($script:GitRc -ne 0) { Die 'git add failed' }
  Invoke-Git diff --cached --quiet
  $diffRc = $script:GitRc
  $committed = $false
  if ($diffRc -eq 0) {
    Say 'nothing new'
  } elseif ($diffRc -eq 1) {
    $stamp = Format-Now 'yyyy-MM-dd HH:mm'
    Invoke-Git commit -q -m "sync from $Computer $stamp"
    if ($script:GitRc -ne 0) { Die 'git commit failed' }
    $committed = $true
  } else {
    Die 'git diff failed'
  }

  if ($hasOrigin) {
    $null = Invoke-Git rev-parse -q --verify HEAD
    if ($script:GitRc -eq 0) {
      # -u origin HEAD also works on a fresh `git init` + `git remote add` repo
      Invoke-Git push -u origin HEAD
      if ($script:GitRc -ne 0) { Die 'git push failed' }
    } else {
      Say 'nothing to push yet'
    }
  } elseif ($committed) {
    Say 'no remote yet; committed locally'
  }
}

# List files that sit in a directory item on this laptop but not in the repo.
# Reads the pre-pull backup, which already has the usual excludes applied, so
# skills/synced, hooks/state, __pycache__ etc. never show. Only prints.
function Show-LocalOnly([string]$Backup) {
  foreach ($item in $Items) {
    $root = Join-Rel $Backup $item.Local
    if (-not (Test-Dir $root)) { continue }
    $files = New-Object 'System.Collections.Generic.List[string]'
    $dirs = New-Object 'System.Collections.Generic.List[string]'
    Add-Tree $root '' $item.Anchored $files $dirs
    $repoItem = Join-Rel $RepoDir $item.Repo
    foreach ($rel in @($files | Sort-Object)) {
      if (-not (Test-Any (Join-Rel $repoItem $rel))) { Say "only on this laptop: $($item.Local)/$rel" }
    }
  }
}

function Invoke-Pull {
  if (-not (Test-Any (Join-Path $RepoDir '.git'))) { Die "$RepoDir is not a git repository" }
  $localSettings = Join-Rel $SrcDir 'settings.json'
  $repoSettings = Join-Rel $RepoDir 'settings.json'
  $null = Read-Settings $localSettings

  if (Test-HasOrigin) {
    Invoke-Git pull --ff-only
    if ($script:GitRc -ne 0) { Die 'git pull --ff-only failed; nothing was changed in your Claude folder' }
  }
  Assert-SettingsValid $repoSettings $localSettings

  # Unique folder even for two pulls in the same second: -2, -3, ... suffix.
  $stamp = Format-Now 'yyyyMMdd-HHmmss'
  $n = 1
  $backup = Join-Rel $SrcDir "backups/sync-$stamp"
  while (Test-Any $backup) {
    $n++
    $backup = Join-Rel $SrcDir "backups/sync-$stamp-$n"
  }
  [void][System.IO.Directory]::CreateDirectory($backup)
  foreach ($item in $Items) {
    Sync-Item $SrcDir $backup $item.Local $item.Local $item $false $false
  }
  Say "backup: $backup"

  foreach ($item in $Items) {
    Sync-Item $RepoDir $SrcDir $item.Repo $item.Local $item $false $true
  }

  Show-LocalOnly $backup
  Say 'done - restart Claude Code'
}

try {
  if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Die 'git was not found on PATH' }
  if ($Mode -ceq 'push') { Invoke-Push } else { Invoke-Pull }
} catch {
  [Console]::Error.WriteLine('error: ' + $_.Exception.Message)
  exit 1
}
# explicit: the exit code of a -File run must not depend on the last git call
exit 0
