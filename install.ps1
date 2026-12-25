# First install of the CMS-1500 review portal on Windows (Docker Desktop, Linux containers).
# Mirrors install.sh step for step. [FEATURE: INSTALLER]
#
# Windows PowerShell 5.1 syntax only -- that is what a stock Windows Server runs: no `-and`
# chaining of native commands, no ternary, no null-conditional operator.
#
# Usage: .\install.ps1                        (uses the portal-*.tar in this folder, else asks)
#        .\install.ps1 -Version 1.4.0
#        .\install.ps1 -Version 1.4.0 -Tarball portal-1.4.0.tar
#        any of the above, plus -ConfiguratorArgs '--auth-mode','entra'
#
# -Version is deliberately NOT Mandatory: PowerShell would prompt for it itself, with a bare
# "Version:" and no explanation, before a line of this script had run.
param(
  [string]$Version = '',
  [string]$Tarball = '',
  [string[]]$ConfiguratorArgs = @()
)
$ErrorActionPreference = 'Stop'
Set-Location -Path $PSScriptRoot

# Docker Desktop ends a failed docker command with a "docker ai" upsell; silence it.
$env:DOCKER_CLI_HINTS = "false"

# Write-Error throws under $ErrorActionPreference = 'Stop', so an `exit <code>` written after
# one never runs and the documented exit codes would all collapse to 1. Writing straight to
# the error stream keeps the message and lets the exit code stand. `exit` inside a function
# ends the whole script, which is what every call site wants.
function Fail([string]$message, [int]$code) {
  [Console]::Error.WriteLine($message)
  exit $code
}

# 'Stop' does not see a native program's exit code -- only PowerShell errors -- so every
# docker call is followed by this. Native stderr is deliberately never redirected: under
# 'Stop' a redirected native error stream raises NativeCommandError in 5.1.
function Assert-LastExit([string]$what) {
  if ($LASTEXITCODE -ne 0) { Fail "$what failed (exit $LASTEXITCODE)" $LASTEXITCODE }
}

# >>> shared preflight: byte-identical in install.ps1 and update.ps1, pinned by a test >>>
# Windows only checks. Docker Desktop ships the compose plugin, so unlike install.sh there is
# nothing to provision -- a Desktop without compose is simply too old.
# Native stdout is piped to Out-Null rather than redirected with *> or 2>&1: under
# $ErrorActionPreference = 'Stop', redirecting a native command's ERROR stream can raise
# NativeCommandError in 5.1, and a pipe touches only the success stream. On a failure docker's
# own message reaches the console, which is what the operator needs.
function Assert-Docker() {
  if ($null -eq (Get-Command docker -ErrorAction SilentlyContinue)) {
    Fail 'docker is not installed, or not on this shell''s PATH. Install Docker Desktop: https://docs.docker.com/desktop/install/windows-install/' 2
  }
  # Not `docker info` with a format: when Docker Desktop's engine answers 500, that call prints the
  # error yet exits 0, so the script walked on to `docker login` and failed there instead.
  # `docker version` exits non-zero on a server error; the empty-output check covers any CLI
  # that still exits 0.
  $serverVersion = docker version --format '{{.Server.Version}}'
  if ($LASTEXITCODE -ne 0 -or -not $serverVersion) {
    Fail 'the docker daemon is not reachable. Start Docker Desktop, wait for it to report Running, then check: docker info' 2
  }
  docker compose version | Out-Null
  if ($LASTEXITCODE -ne 0) {
    Fail 'the docker compose plugin is missing. Update Docker Desktop -- every supported version ships it.' 2
  }
}

# [FEATURE: IN-APP UPDATE] The scheduled task that lets the portal's Updates tab apply a version
# (install_watcher.ps1). Called last, once the portal answers. Never fatal: a host whose Task
# Scheduler refuses still runs the portal and still updates by hand, so a refusal is a warning
# naming the retry. update.ps1 calls it too, which is how a bundle that predates the watcher
# gains it. The installer's own refusals are `exit`, which ends only that script.
# Mutates: the Task Scheduler entry install_watcher.ps1 names.
function Install-UpdateWatcher() {
  $installer = Join-Path $PSScriptRoot 'install_watcher.ps1'
  if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) {
    [Console]::Error.WriteLine('warning: install_watcher.ps1 is not in this folder, so the in-app update watcher was not installed.')
    return
  }
  Write-Host '== update watcher'
  $installed = $false
  try {
    & $installer
    $installed = ($LASTEXITCODE -eq 0)
  } catch {
    [Console]::Error.WriteLine("install_watcher.ps1 stopped: $($_.Exception.Message)")
  }
  if (-not $installed) {
    [Console]::Error.WriteLine('warning: the in-app update watcher was not installed; the portal runs, but its Updates tab cannot apply a version.')
    [Console]::Error.WriteLine('  Fix the cause above, then run:  .\install_watcher.ps1')
  }
}
# The Allow entries on one file or folder that let in everyone, or every user of this computer or
# of a Windows domain. By SID, because the names are localised. Throws when it cannot read them.
function Get-BroadAccess([string]$path) {
  # Everyone, Users, Authenticated Users, INTERACTIVE, Guests, Anonymous, NETWORK.
  $broadSids = 'S-1-1-0', 'S-1-5-32-545', 'S-1-5-11', 'S-1-5-4', 'S-1-5-32-546', 'S-1-5-7', 'S-1-5-2'
  $rules = (Get-Acl -LiteralPath $path -ErrorAction Stop).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
  foreach ($rule in $rules) {
    $sid = $rule.IdentityReference.Value
    # -513 is Domain Users, and on a computer outside a domain the group every local account is in.
    if ($rule.AccessControlType -eq 'Allow' -and ($broadSids -contains $sid -or $sid -like 'S-1-5-21-*-513')) { $rule }
  }
}
# Quoted as PowerShell itself quotes, because a name in data\ is chosen inside the container and
# an administrator pastes the line it is printed in.
function Get-QuotedText([string]$text) {
  return "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($text) + "'"
}
# The command that closes one path. /remove:g leaves an inherited
# entry in place, so a path still holding one takes its permissions from its folder again (/reset).
function Get-CloseCommand([string]$path, [string[]]$ownSids, [bool]$inherited) {
  $quoted = Get-QuotedText $path
  if ($inherited) { return "icacls $quoted /reset" }
  $sids = ($ownSids | Sort-Object -Unique | ForEach-Object { "'*$_'" }) -join ' '
  return "icacls $quoted /remove:g $sids"
}
# Closes one path whose only broad entries are left over from its old folder: it takes its
# permissions from the folder it is in again. Nobody set those entries, so this is safe; a path
# that also has an entry added by hand is left alone, because /reset would drop that one too.
# /L: a link swapped in since the check is changed itself, never what it points to.
# Returns $true when the path, read back, is closed. Mutates: the permissions of $path.
function Reset-LeftoverAccess([string]$path) {
  $byHand = (Get-Acl -LiteralPath $path -ErrorAction Stop).GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier])
  if ($byHand.Count -gt 0) { return $false }
  icacls $path /reset /L | Out-Null
  if ($LASTEXITCODE -ne 0) { return $false }
  return (@(Get-BroadAccess $path).Count -eq 0)
}
# Whether a file or folder is a link (junction, symlink), whose permissions and content are those
# of another place. OneDrive marks its files as reparse points too, but they point nowhere else:
# 0x20000000 in the reparse tag is what tells the two apart. PowerShell 5.1 names only the usual
# links, so fsutil reads the tag of the rest. An unreadable tag counts as a link.
function Test-IsLink($item) {
  if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
  try {
    if ('Junction', 'SymbolicLink' -contains $item.LinkType) { return $true }
    $tag = [regex]::Match((fsutil reparsepoint query $item.FullName | Out-String), '0x([0-9A-Fa-f]{8})')
  } catch {
    return $true
  }
  if (-not $tag.Success) { return $true }
  return (([Convert]::ToUInt32($tag.Groups[1].Value, 16) -band 0x20000000) -ne 0)
}
# Who can open the folder, everything directly in it and everything directly in data\. No deeper,
# so 100,000 claim folders cost nothing, except inside a folder that was just closed, and with
# $deep, which reads every file. Closes leftovers on the way down (Reset-LeftoverAccess).
# Fixes: one command per path still open. Links: links directly in the folder. Unchecked: paths
# whose permissions are unknown. Closed: how many leftovers were closed.
function Get-BundleAccess([string]$folder, [bool]$deep) {
  $found = @{
    Fixes = New-Object System.Collections.ArrayList
    Links = New-Object System.Collections.ArrayList
    Unchecked = New-Object System.Collections.ArrayList
    Closed = 0
  }
  $refused = 0
  $data = Join-Path $folder 'data'
  $sids = @(Get-BroadAccess $folder | ForEach-Object { $_.IdentityReference.Value })
  if ($sids.Count -gt 0) { [void]$found.Fixes.Add((Get-CloseCommand $folder $sids $false)) }
  $parents = New-Object System.Collections.Queue
  $parents.Enqueue(@{ Path = $folder; Broad = $sids })
  while ($parents.Count -gt 0) {
    $parent = $parents.Dequeue()
    try {
      $children = @(Get-ChildItem -LiteralPath $parent.Path -Force -ErrorAction Stop)
    } catch {
      [void]$found.Unchecked.Add("$($parent.Path) (could not be opened)")
      continue
    }
    foreach ($child in $children) {
      # Reading a link's permissions would follow it. The container can plant one in data\.
      if (Test-IsLink $child) {
        if ($parent.Path -eq $folder) { [void]$found.Links.Add($child.FullName) }
        continue
      }
      $closed = $false
      try {
        $broad = @(Get-BroadAccess $child.FullName)
        $own = @($broad | Where-Object { -not $_.IsInherited } | ForEach-Object { $_.IdentityReference.Value })
        # An entry the folder above has too goes when that one is closed, so it is not named twice.
        $left = @($broad | Where-Object { $_.IsInherited -and $parent.Broad -notcontains $_.IdentityReference.Value })
        # After ten refusals the rest are only named: this account may not change them, and each
        # try starts a program.
        if ($left.Count -gt 0 -and $own.Count -eq 0 -and $refused -lt 10) {
          $closed = Reset-LeftoverAccess $child.FullName
          if (-not $closed) { $refused++ }
        }
      } catch [System.Management.Automation.ItemNotFoundException], [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        continue   # the running portal deleted it meanwhile
      } catch {
        [void]$found.Unchecked.Add("$($child.FullName) (permissions could not be read)")
        continue
      }
      if ($closed) {
        $found.Closed++
        $broad = @()
      } elseif ($own.Count -gt 0 -or $left.Count -gt 0) {
        [void]$found.Fixes.Add((Get-CloseCommand $child.FullName $own ($left.Count -gt 0)))
      }
      if ($child.PSIsContainer -and ($deep -or $closed -or $child.FullName -eq $data)) {
        $parents.Enqueue(@{ Path = $child.FullName; Broad = @($broad | ForEach-Object { $_.IdentityReference.Value }) })
      }
    }
  }
  return $found
}
function Write-FirstTen([string[]]$lines) {
  foreach ($line in ($lines | Select-Object -First 10)) { [Console]::Error.WriteLine("  $line") }
  if ($lines.Count -gt 10) { [Console]::Error.WriteLine("  and $($lines.Count - 10) more") }
}
# The name of a user account, or '' for anything else. User accounts are local or domain ones (500
# is the built-in Administrator, below 1000 the rest are groups such as Domain Users) and Microsoft
# Entra ones (S-1-12-1).
function Get-UserName([string]$sid) {
  if ($sid -notmatch '^S-1-5-21-(\d+-){3}(500|\d{4,})$|^S-1-12-1-') { return '' }
  try {
    return (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
  } catch {
    return ''   # a deleted account, or another computer's; icacls could not grant it either
  }
}
# Names the other accounts a task called like the update watcher (install_watcher.ps1) runs as.
# Says it and grants nothing: any local user can register a task with that name, so the name does
# not prove that the account runs the portal. $known: accounts that have access anyway.
function Write-WatcherTaskAccounts([string]$folder, [string[]]$known) {
  $taskName = 'CMS1500 Portal Update Watcher'
  # No such task yet is the normal first install.
  foreach ($task in @(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) {
    $sid = $task.Principal.UserId
    if (-not $sid) { continue }
    if ($sid -notlike 'S-1-*') {
      try {
        $sid = (New-Object System.Security.Principal.NTAccount($sid)).Translate([System.Security.Principal.SecurityIdentifier]).Value
      } catch {
        continue   # an account that no longer exists
      }
    }
    if ($known -contains $sid) { continue }
    $known += $sid
    $name = Get-UserName $sid
    if (-not $name) { continue }
    Write-Host "A scheduled task named '$taskName' runs as $name. That account was given no access here, because anybody can make a task with that name."
    Write-Host "  Only if $name really runs this portal, an administrator can give it access with:"
    Write-Host "  icacls $(Get-QuotedText $folder) /grant '*${sid}:(OI)(CI)F'"
  }
}
# [FEATURE: FS_PERMISSIONS] portal.env holds the AWS secret and PORTAL_SECRET_KEY, data\ the
# patient database, and update.ps1 is run unattended by the watcher; all inherit this folder's
# permissions, and a folder made directly under C:\ lets every local account read and change it.
# So the folder stops inheriting and keeps the account running this, SYSTEM and Administrators (as
# SIDs, whose names are localised), plus the folder's owner: an administrator updating for somebody
# else must not lock that person out, and an owner can change the permissions anyway. Entries
# somebody added by hand stay; one that lets in a whole group is named, never removed. No /T, which
# would follow a junction planted in data\; what is inside inherits the change from the folder.
# Returns $true only when the permissions, read back, let no broad group in; $false after saying
# why. The run that changes the folder reads every file back, because icacls exits 0 past a file it
# may not change. $unfinished is there from before the change until that check has completed, so a
# run cut short is done again; what a completed check found does not make later runs read it all.
# Mutates: the permissions of $PSScriptRoot, while it inherits or a change is unfinished, and of
# leftovers inside it.
function Protect-BundleFolder() {
  $folder = $PSScriptRoot
  if ($folder -eq [System.IO.Path]::GetPathRoot($folder)) {
    [Console]::Error.WriteLine("$folder is a whole drive, so its permissions were not changed. Move these files into a folder of their own.")
    return $false
  }
  $unfinished = Join-Path $folder '.folder-permissions-unfinished'
  try {
    $acl = Get-Acl -LiteralPath $folder -ErrorAction Stop
    $change = -not $acl.AreAccessRulesProtected -or (Test-Path -LiteralPath $unfinished)
    if ($change) {
      $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
      $grants = @("*${me}:(OI)(CI)F", '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
      Write-Host '== folder permissions (you, SYSTEM and Administrators only; every file is checked, so a large data folder takes a while)'
      $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
      $ownerName = Get-UserName $owner
      if ($ownerName -and $owner -ne $me) {
        $grants += "*${owner}:(OI)(CI)F"
        Write-Host "$ownerName keeps full access too: that account owns this folder."
      }
      Write-WatcherTaskAccounts $folder @($me, $owner)
      New-Item -ItemType File -Path $unfinished -Force -ErrorAction Stop | Out-Null
      icacls $folder /inheritance:r /grant:r @grants | Out-Null
      if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("icacls could not restrict $folder (exit $LASTEXITCODE).")
        [Console]::Error.WriteLine('  Run this in a PowerShell opened with Run as administrator:')
        [Console]::Error.WriteLine("  icacls `"$folder`" /inheritance:r /grant:r " + (($grants | ForEach-Object { "`"$_`"" }) -join ' '))
        return $false
      }
      $acl = Get-Acl -LiteralPath $folder -ErrorAction Stop
    }
    $access = Get-BundleAccess $folder $change
    if ($access.Closed -gt 0) { Write-Host "Closed $($access.Closed) files or folders that still had their old permissions." }
    if ($change) { Remove-Item -LiteralPath $unfinished -Force -ErrorAction Stop }
  } catch {
    [Console]::Error.WriteLine("could not check or change the permissions of ${folder}: $($_.Exception.Message)")
    return $false
  }
  $private = $true
  if (-not $acl.AreAccessRulesProtected) {
    [Console]::Error.WriteLine("$folder still takes its permissions from the folder above it.")
    $private = $false
  }
  if ($access.Fixes.Count -gt 0) {
    [Console]::Error.WriteLine('Other accounts on this computer can open what is named below. To close it, run each line in a PowerShell opened with Run as administrator:')
    Write-FirstTen $access.Fixes
    $private = $false
  }
  if ($access.Links.Count -gt 0) {
    [Console]::Error.WriteLine('These are links to another place, so who can open what is there was not checked. Put the real file or folder here instead of the link, then run this script again:')
    Write-FirstTen $access.Links
    $private = $false
  }
  if ($access.Unchecked.Count -gt 0) {
    [Console]::Error.WriteLine('Could not check who can open:')
    Write-FirstTen $access.Unchecked
    $private = $false
  }
  if ($change -and -not $private) {
    [Console]::Error.WriteLine('Every file was checked this time; the next run looks only at the main folders. To have it check every file again, first run:')
    [Console]::Error.WriteLine("  New-Item $(Get-QuotedText $unfinished)")
  }
  if (-not $private) { return $false }
  return $true
}
# <<< shared preflight <<<

Assert-Docker

# portal.env doubles as the "this host is installed" sentinel; re-running would regenerate
# PORTAL_SECRET_KEY and make the stored AWS-connection secret unreadable with no recovery.
if (Test-Path portal.env) {
  Fail 'portal.env exists; this host is installed. Use: .\update.ps1 -Version <version>' 3
}
if (Test-Path portal.env.new) {
  # update.ps1 swaps portal.env.new over portal.env. Cut off at the wrong moment, it leaves the
  # portal's only keys in portal.env.new; a new install would make different ones.
  Fail 'this host is installed, but its portal.env was lost in an update; portal.env.new holds its contents. Rename portal.env.new to portal.env, then use: .\update.ps1 -Version <version>' 3
}
# -- what to install, and where the image comes from. A customer runs .\install.ps1 with
# nothing else, so resolve in this order: -Version; the single portal-<version>.tar in this
# folder; a prompt, when there is a console to prompt on.
if ($Tarball -eq '') {
  if ($Version -ne '') {
    # A tarball customer has no registry credentials, so sending them to `docker login`
    # because they left the flag off is a dead end. A tar for any OTHER version is ignored.
    if (Test-Path "portal-$Version.tar") {
      $Tarball = "portal-$Version.tar"
      Write-Host "Using $Tarball found in this folder."
    }
  } else {
    $tars = @(Get-ChildItem -Path . -Filter 'portal-*.tar' -File)
    if ($tars.Count -gt 1) {
      [Console]::Error.WriteLine('more than one portal-*.tar in this folder, so which version is not obvious:')
      foreach ($tar in $tars) { [Console]::Error.WriteLine('  ' + $tar.Name) }
      Fail 'Name the one you want:  .\install.ps1 -Version <version>' 2
    }
    if ($tars.Count -eq 1) {
      $Tarball = $tars[0].Name
      $Version = ($Tarball -replace '^portal-', '') -replace '\.tar\z', ''
      Write-Host "Using $Tarball found in this folder (version $Version)."
    }
  }
}
if ($Version -eq '') {
  if (-not [Console]::IsInputRedirected) {
    $Version = Read-Host 'Version to install (from your onboarding email)'
  }
}
if ($Version -eq '') {
  [Console]::Error.WriteLine('usage: .\install.ps1 [-Version <version>] [-Tarball <file>] [-ConfiguratorArgs ...]')
  [Console]::Error.WriteLine('  With no version: put portal-<version>.tar in this folder, or run this in a')
  Fail '  console and it will ask. The version is in your onboarding email.' 2
}
# The same charset check whether the version was typed, passed, or read off a file name.
# \z, not $: .NET's $ also matches just before a trailing newline, which would let a
# pasted "1.4.0`n" through here while the POSIX case pattern in install.sh rejects it.
# -cnotmatch: a case-insensitive match folds the Kelvin sign and dotted I into [A-Za-z].
if ($Version -cnotmatch '^[0-9A-Za-z._-]+\z') { Fail "bad version: $Version" 2 }

# Compose substitutes ${PORTAL_IMAGE}:${PORTAL_VERSION} in docker-compose.yml from the process
# environment, a file literally named `.env`, or --env-file, and from nothing else. The
# service's `env_file: portal.env` populates the CONTAINER, not that substitution, and this
# bundle never creates a `.env`. Without the flag `up` dies on "invalid reference format"
# AFTER the configurator has written portal.env, at which point install.ps1 refuses to re-run
# and the host is wedged. Every compose call goes through here so the flag cannot be dropped
# from one of them; $LASTEXITCODE is global, so Assert-LastExit still sees the real code.
function Invoke-Compose {
  docker compose --env-file portal.env @args
}
# What to tell an operator to type; keep in step with Invoke-Compose above.
$composeCmd = 'docker compose --env-file portal.env'

if (-not (Test-Path portal.env.template)) {
  Fail 'portal.env.template is missing; run this from the unpacked deployment bundle.' 2
}
$imageLine = Select-String -Path portal.env.template -Pattern '^PORTAL_IMAGE=(.*)$' | Select-Object -First 1
if ($null -eq $imageLine) {
  Fail 'no PORTAL_IMAGE= line in portal.env.template; run this from the unpacked bundle.' 2
}
$image = $imageLine.Matches[0].Groups[1].Value.Trim()

# Before the configurator writes the first secret, and after the template proved this is the
# bundle's own folder. Nothing has been written yet, so stopping here costs a re-run.
if (-not (Protect-BundleFolder)) {
  Fail 'this folder is not private to you, and the portal would keep its secrets and patient data in it. Nothing was installed; fix the cause above, then run install.ps1 again.' 2
}

# -- get the image (the one step a licence-gated download would replace)
if ($Tarball -ne '') {
  if (-not (Test-Path $Tarball)) { Fail "no such tarball: $Tarball" 2 }
  Write-Host "== load $Tarball"
  docker load -i $Tarball
  Assert-LastExit 'docker load'
} else {
  Write-Host '== registry sign-in (username and token from your second onboarding email)'
  docker login ghcr.io
  Assert-LastExit 'docker login'
  docker pull "${image}:${Version}"
  Assert-LastExit 'docker pull'
}

# The configurator takes the licence from a *.lic file in this folder when there is one, and
# otherwise reads a pasted one from stdin. `docker run -t` needs a console; a scripted install
# (answers as flags, licence via --licence-file or a pipe) has none, and -t would fail with
# "the input device is not a TTY" instead of reading the pipe.
if ([Console]::IsInputRedirected) { $ttyFlags = @('-i') } else { $ttyFlags = @('-i', '-t') }

Write-Host '== configure'
# "${PWD}:/work" is the bind-mount form Docker Desktop takes: after Set-Location, $PWD is the
# bundle folder and stringifies to a Windows path such as C:\portal-bundle, which the daemon
# accepts with its backslashes. There is no --user counterpart to install.sh here and none is
# needed: NTFS carries no POSIX mode, so files written through the mount come back owned by
# the signed-in Windows user whatever uid the container used.
# The image sets PYTHONPATH=/app, so -m resolves from WORKDIR /data; it has a CMD and no
# ENTRYPOINT, so --entrypoint python replaces the whole command. -P, here and on every other python
# call into the image: never import from /data, which the portal can write.
docker run --rm @ttyFlags -v "${PWD}:/work" --entrypoint python "${image}:${Version}" -P -m dev_tools.install_configurator --version $Version --host-os windows @ConfiguratorArgs
# 2 invalid input, 3 already installed, 4 licence terms declined. Nothing was written and
# nothing is started; the configurator printed its own reason above.
Assert-LastExit 'configuration (nothing was written, the portal was not started); it'

# Read as text, never dot-sourced: portal.env holds the AWS secret and PORTAL_SECRET_KEY.
# Compose reads the file itself through --env-file; these three reads decide whether the
# proxy is expected and what to say about it.
$profilesLine = Select-String -Path portal.env -Pattern '^COMPOSE_PROFILES=(.*)$' | Select-Object -First 1
$profiles = ''
if ($null -ne $profilesLine) { $profiles = $profilesLine.Matches[0].Groups[1].Value.Trim() }
$hostnameLine = Select-String -Path portal.env -Pattern '^PORTAL_HOSTNAME=(.*)$' | Select-Object -First 1
$hostnameSet = ''
if ($null -ne $hostnameLine) { $hostnameSet = $hostnameLine.Matches[0].Groups[1].Value.Trim() }
$tlsModeLine = Select-String -Path portal.env -Pattern '^PORTAL_TLS_MODE=(.*)$' | Select-Object -First 1
$tlsMode = ''
if ($null -ne $tlsModeLine) { $tlsMode = $tlsModeLine.Matches[0].Groups[1].Value.Trim() }

# Port preflight, only when the proxy will run: it publishes 80 and 443, so a container
# already holding either would fail `up` after everything else succeeded. Only docker-held
# ports are visible here; a non-docker listener is caught by the HTTPS wait below.
if ($profiles -eq 'tls') {
  foreach ($p in 80, 443) {
    $held = docker ps --format '{{.Ports}}' | Select-String -Pattern "[:.]$p->"
    if ($null -ne $held) {
      [Console]::Error.WriteLine("port $p is already in use by another container; free it or re-run with --tls-mode none")
      exit 2
    }
  }
}

Write-Host '== start'
Invoke-Compose up -d
Assert-LastExit 'compose up'

Write-Host '== health'
# Invoke-WebRequest ships with Windows PowerShell, so the health wait needs no curl.
$up = $false
for ($i = 0; $i -lt 30; $i++) {
  try {
    Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:8000/health' | Out-Null
    $up = $true
    break
  } catch {
    Start-Sleep -Seconds 2
  }
}
if (-not $up) { Fail "portal did not come up; see: $composeCmd logs portal" 1 }

if ($profiles -eq 'tls') {
  Write-Host '== https'
  $proxyUp = $false
  for ($i = 0; $i -lt 30; $i++) {
    Invoke-Compose exec -T proxy wget -q -O /dev/null http://portal:8000/health
    if ($LASTEXITCODE -eq 0) { $proxyUp = $true; break }
    Start-Sleep -Seconds 2
  }
  if (-not $proxyUp) {
    [Console]::Error.WriteLine("the HTTPS proxy did not come up; see: $composeCmd logs proxy")
    [Console]::Error.WriteLine('(if it says a port is already in use, another web server holds 80 or 443)')
    exit 1
  }
  Write-Host "The portal is served at https://$hostnameSet"
  if ($tlsMode -eq 'internal') {
    Write-Host "Browsers will warn until they trust the portal's own certificate authority:"
    Write-Host '  caddy-data/caddy/pki/authorities/local/root.crt   (import it as a trusted root on each PC)'
  }
}

# portal.env exists from here on, so install.ps1 refuses to run again. Every way this step can
# fail therefore has to hand the operator the one command that finishes the job. Defined
# before the prompts because a function only exists once its definition has been executed.
# Read as text, never sourced. In entra mode a password is refused for every id but the
# break-glass one (review_portal/auth.py, ENTRA_REQUIRED_CODE), so the activation token that
# `create` prints is useless and the account must be pre-bound to the administrator's Microsoft
# address -- otherwise their first Microsoft sign-in creates a SECOND, inactive account and no
# active admin is left who could activate it.
$authLine = Select-String -Path portal.env -Pattern '^AUTH_MODE=(.*)$' | Select-Object -First 1
$authMode = ''
if ($null -ne $authLine) { $authMode = $authLine.Matches[0].Groups[1].Value.Trim() }
$adminDb = '/data/runtime/review_portal/review_portal.db'

function Write-AdminRetryHint() {
  [Console]::Error.WriteLine('The portal is installed and running, but it has no administrator and install.ps1')
  [Console]::Error.WriteLine('will now refuse to re-run. Create the first administrator with:')
  [Console]::Error.WriteLine("  $composeCmd exec -T portal python -P -m dev_tools.portal_user_admin --db $adminDb create <sign-in-id> '<display name>' --role admin")
  if ($authMode -eq 'entra') {
    [Console]::Error.WriteLine("  $composeCmd exec -T portal python -P -m dev_tools.portal_user_admin --db $adminDb set-upn <sign-in-id> <user@domain>")
    [Console]::Error.WriteLine('  Both are needed in entra mode: the second binds the account to the Microsoft')
    [Console]::Error.WriteLine('  address, so signing in lands on it instead of creating a new inactive account.')
  }
}

Write-Host '== first administrator'
# Read-Host raises a terminating error at end-of-input under 'Stop'; catching it keeps the
# retry hint reachable on a host with no console.
$adminId = ''
$adminName = ''
$adminUpn = ''
try {
  $adminId = Read-Host 'Administrator sign-in id'
  $adminName = Read-Host 'Administrator display name'
  if ($authMode -eq 'entra') {
    $adminUpn = Read-Host 'Administrator Microsoft sign-in address (user@domain)'
  }
} catch {
  Write-Host 'no console to prompt on.'
}

if ($adminId.Trim() -eq '') {
  [Console]::Error.WriteLine('no administrator sign-in id given.')
  Write-AdminRetryHint
  exit 1
}
if ($adminName.Trim() -eq '') {
  [Console]::Error.WriteLine('no administrator display name given.')
  Write-AdminRetryHint
  exit 1
}

# Checked BEFORE create, so entra mode never leaves a created-but-unbound account behind.
if ($authMode -eq 'entra') {
  if ($adminUpn -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+\z') {
    [Console]::Error.WriteLine('AUTH_MODE=entra needs the administrator''s Microsoft address, like admin@clinic.com.')
    Write-AdminRetryHint
    exit 1
  }
}

# -T: neither subcommand prompts, so no tty is needed.
# --no-activation in entra mode: sign-in is Microsoft and auth.py refuses passwords for every
# id but break-glass, so the token `create` would otherwise mint is a live credential nobody
# can ever use. Not minting it replaces the old capture-and-filter of the command's stdout.
if ($authMode -eq 'entra') {
  Invoke-Compose exec -T portal python -P -m dev_tools.portal_user_admin --db $adminDb create $adminId $adminName --role admin --no-activation
} else {
  Invoke-Compose exec -T portal python -P -m dev_tools.portal_user_admin --db $adminDb create $adminId $adminName --role admin
}
if ($LASTEXITCODE -ne 0) {
  [Console]::Error.WriteLine("creating the administrator failed (exit $LASTEXITCODE).")
  Write-AdminRetryHint
  exit $LASTEXITCODE
}

if ($authMode -eq 'entra') {
  Invoke-Compose exec -T portal python -P -m dev_tools.portal_user_admin --db $adminDb set-upn $adminId $adminUpn
  if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine("the administrator account was created but could not be bound to $adminUpn (exit $LASTEXITCODE).")
    [Console]::Error.WriteLine("  Retry just the binding:")
    [Console]::Error.WriteLine("  $composeCmd exec -T portal python -P -m dev_tools.portal_user_admin --db $adminDb set-upn $adminId $adminUpn")
    exit $LASTEXITCODE
  }
  Write-Host ''
  Write-Host "$adminId is bound to $adminUpn -- have them open the portal and Sign in with Microsoft."
} else {
  Write-Host ''
  Write-Host 'The activation token printed above is single-use and expires in 48 hours. Give it to'
  Write-Host "$adminId out of band; they enter it with a new password at the portal's sign-in screen."
}

Write-Host ''
Install-UpdateWatcher

if ($profiles -eq 'tls') {
  Write-Host "Portal $Version is running at https://$hostnameSet."
  Write-Host 'Allow inbound TCP 443 (and 80 for public certificates) in Windows Defender Firewall.'
} else {
  Write-Host "Portal $Version is running on 127.0.0.1:8000."
  Write-Host "You chose no HTTPS proxy: put your own TLS in front before users sign in (README.md, 'TLS')."
}
Write-Host "Do not try it over plain http first -- README.md, 'TLS', explains why the first click"
Write-Host "after a successful sign-in looks signed out."
