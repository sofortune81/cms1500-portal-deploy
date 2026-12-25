# Update the CMS-1500 review portal on Windows (Docker Desktop, Linux containers).
# Mirrors update.sh: back up the database, pull, restart, verify. [FEATURE: INSTALLER]
#
# Windows PowerShell 5.1 syntax only -- that is what a stock Windows Server runs: no `-and`
# chaining of native commands, no ternary, no null-conditional operator.
#
# Usage: .\update.ps1                  (uses the PORTAL_VERSION already in portal.env)
#        .\update.ps1 -Version 1.2.3   (also rewrites PORTAL_VERSION in portal.env)
#        .\update.ps1 -Version 1.2.3 -Tarball portal-1.2.3.tar   (air-gapped: load, no pull)
#   portal-<version>.tar in this folder is used automatically when you name that version.
#        .\update.ps1 -Version 1.2.3 -RefuseOlder   (what the update watcher runs)
# Exit codes of its own: 2 refused before any change; 7 -RefuseOlder and the version is older
# than the installed one; 8 the pulled image is not the one our licence server signed.
param(
  [string]$Version = '',
  [string]$Tarball = '',
  [switch]$RefuseOlder
)
$ErrorActionPreference = 'Stop'
Set-Location -Path $PSScriptRoot

# Docker Desktop ends a failed docker command with a "docker ai" upsell; silence it.
$env:DOCKER_CLI_HINTS = "false"

# Write-Error throws under $ErrorActionPreference = 'Stop', so an `exit <code>` written after
# one never runs and the documented exit codes would all collapse to 1. Writing straight to
# the error stream keeps the message and lets the exit code stand.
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

# The first value of $key in portal.env, or ''. Read as text, never dot-sourced.
function Get-EnvValue([string]$key) {
  $line = Select-String -Path $envPath -Pattern "^$key=(.*)$" | Select-Object -First 1
  if ($null -eq $line) { return '' }
  return $line.Matches[0].Groups[1].Value.Trim()
}

# The portal container's id, running or stopped, or nothing. The name is container_name in
# docker-compose.yml. `docker ps`, because `docker inspect` writes an error for a container that
# is not there.
function Get-PortalContainerId() {
  return @(docker ps --all --quiet --no-trunc --filter 'name=^cms1500-portal$') | Select-Object -First 1
}

# The version in the name of the image a container was made from, or ''. An image started by digest
# has no version in its name, and a registry port is not one.
function Get-ContainerVersion([string]$id) {
  $containerRef = [string](docker inspect --type container --format '{{.Config.Image}}' $id)
  if ((-not $containerRef.Contains('@')) -and ($containerRef -cmatch ':([0-9A-Za-z._-]+)\z')) { return $Matches[1] }
  return ''
}

# -1, 0 or 1 as $left is older than, the same as, or newer than $right. The function is
# byte-identical to the one in windows\update.ps1, which explains the order; pinned by a test.
function Compare-PortalVersion([string]$left, [string]$right) {
  $cores = @($left, $right)
  $pres = @($null, $null)
  for ($side = 0; $side -lt 2; $side++) {
    $dash = $cores[$side].IndexOf('-')
    if ($dash -ge 0) {
      $pres[$side] = $cores[$side].Substring($dash + 1)
      $cores[$side] = $cores[$side].Substring(0, $dash)
    }
  }
  $a = @($cores[0].Split('.'))
  $b = @($cores[1].Split('.'))
  $count = [math]::Max($a.Count, $b.Count)
  for ($i = 0; $i -lt $count; $i++) {
    $x = 0
    $y = 0
    if ($i -lt $a.Count) { [void][int]::TryParse(($a[$i] -replace '\D.*$', ''), [ref]$x) }
    if ($i -lt $b.Count) { [void][int]::TryParse(($b[$i] -replace '\D.*$', ''), [ref]$y) }
    if ($x -lt $y) { return -1 }
    if ($x -gt $y) { return 1 }
  }
  if (($null -eq $pres[0]) -and ($null -eq $pres[1])) { return 0 }
  if ($null -eq $pres[0]) { return 1 }
  if ($null -eq $pres[1]) { return -1 }
  $mx = [regex]::Match($pres[0], '^(\D*)(\d*)')
  $my = [regex]::Match($pres[1], '^(\D*)(\d*)')
  $order = [string]::Compare($mx.Groups[1].Value, $my.Groups[1].Value, $true)
  if ($order -lt 0) { return -1 }
  if ($order -gt 0) { return 1 }
  $nx = 0
  $ny = 0
  [void][int]::TryParse($mx.Groups[2].Value, [ref]$nx)
  [void][int]::TryParse($my.Groups[2].Value, [ref]$ny)
  if ($nx -lt $ny) { return -1 }
  if ($nx -gt $ny) { return 1 }
  return 0
}

# Compose substitutes ${PORTAL_IMAGE}:${PORTAL_VERSION} in docker-compose.yml from the process
# environment, a file literally named `.env`, or --env-file, and from nothing else. The
# service's `env_file: portal.env` populates the CONTAINER, not that substitution, and this
# bundle never creates a `.env`. Every compose call goes through here so the flag cannot be
# dropped from one of them; $LASTEXITCODE is global, so Assert-LastExit still sees the real code.
function Invoke-Compose {
  docker compose --env-file portal.env @args
}
# What to tell an operator to type; keep in step with Invoke-Compose above.
$composeCmd = 'docker compose --env-file portal.env'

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

# A tarball host was installed with -Tarball and cannot reach the registry at all, so a pull
# there fails AFTER the backup and strands the operator mid-update. Checked before any write.
if ($Tarball -ne '') {
  if (-not (Test-Path $Tarball)) { Fail "no such tarball: $Tarball" 2 }
}
# Named a version and its tarball is right here: use it. An offline host has no registry
# credentials, so pulling because the flag was left off is a dead end. A bare .\update.ps1
# keeps its meaning -- re-apply the version already in portal.env -- and never guesses.
if ($Tarball -eq '' -and $Version -ne '') {
  if (Test-Path "portal-$Version.tar") {
    $Tarball = "portal-$Version.tar"
    Write-Host "Using $Tarball found in this folder."
  }
}

$envPath = Join-Path $PSScriptRoot 'portal.env'
if (-not (Test-Path $envPath)) {
  # update.ps1 swaps portal.env.new over portal.env. Cut off at the wrong moment, it leaves the
  # portal's only keys in portal.env.new; a new install would make different ones.
  if (Test-Path "$envPath.new") { Fail 'portal.env is missing, but portal.env.new holds its contents. Rename portal.env.new to portal.env, then run the update again. Do not run install.ps1.' 2 }
  Fail 'portal.env is missing; this host is not installed. Use: .\install.ps1 -Version <version>' 2
}

if ($Version -ne '') {
  # Same charset update.sh enforces before the value reaches sed, and the same one the
  # configurator validates: anything else could corrupt portal.env or the image reference.
  # \z, not $: .NET's $ also matches just before a trailing newline, which would let a
  # pasted "1.2.3`n" through here while the POSIX case pattern in update.sh rejects it.
  # -cnotmatch: a case-insensitive match folds the Kelvin sign and dotted I into [A-Za-z].
  if ($Version -cnotmatch '^[0-9A-Za-z._-]+\z') { Fail "bad version: $Version" 2 }
  $lines = @(Get-Content -Path $envPath -Encoding UTF8)
  # With no such line the -replace below matches nothing, and the update would report success
  # while still running the old tag. Refuse instead of updating to a version nobody set.
  if (@($lines -match '^PORTAL_VERSION=').Count -eq 0) {
    Fail "portal.env has no PORTAL_VERSION= line; cannot pin version $Version." 2
  }
}

# The installed version is the one the portal's container was made from, running or stopped:
# after a failed restart portal.env already names the next one. portal.env answers only when there
# is no container. The image is taken by its id, which nothing can re-point, unlike a tag.
$portalImage = Get-EnvValue 'PORTAL_IMAGE'
$pinnedVersion = Get-EnvValue 'PORTAL_VERSION'
$installedVersion = $pinnedVersion
$installedImage = "${portalImage}:${pinnedVersion}"
$containerId = Get-PortalContainerId
if ($containerId) {
  $installedImage = [string](docker inspect --type container --format '{{.Image}}' $containerId)
  $containerVersion = Get-ContainerVersion $containerId
  if ($containerVersion -ne '') { $installedVersion = $containerVersion }
}

# What our licence server signed for this version: the image's digest, compared after the pull.
# The host has no Python, so the image already installed does the checking, in a throwaway
# container with no network and data\ read-only: a compromised portal can write data\, not that
# image. -P and -w /app because it can also plant modules in data\, the image's working folder,
# which plain `python -m` imports first.
# 0 prints the digest, 4 is nothing announced or an offline host, 7 the older-version refusal.
$targetVersion = $pinnedVersion
if ($Version -ne '') { $targetVersion = $Version }
$imageRef = "${portalImage}:${targetVersion}"
$signedDigest = ''
$verifyCode = 1
if (Test-Path (Join-Path $PSScriptRoot 'data') -PathType Container) {
  $olderFlag = @()
  if ($RefuseOlder) { $olderFlag = @('--refuse-older') }
  $verified = @(docker run --rm --pull never --network none -v "${PSScriptRoot}\data:/data:ro" -w /app --entrypoint python $installedImage -P -m review_portal.image_verify --version $targetVersion --installed $installedVersion @olderFlag)
  $verifyCode = $LASTEXITCODE
}
if ($verifyCode -eq 0) {
  foreach ($line in $verified) {
    if ($line.StartsWith('DIGEST=')) { $signedDigest = $line.Substring(7).Trim() }
  }
} elseif ($RefuseOlder -and (@(125, 126, 127) -contains $verifyCode)) {
  # docker's own codes: the check never started, so nothing says this version may go on.
  Fail "could not start the installed image $installedImage to check version $targetVersion; nothing was changed. Once docker can run it, ask again, or run by hand: .\update.ps1 -Version $targetVersion" 2
} elseif ($RefuseOlder -and (@(4, 7) -notcontains $verifyCode)) {
  # An installed image from before the check. It still updates, unchecked and saying so, but which
  # version is older needs no image to answer.
  if ((Compare-PortalVersion $targetVersion $installedVersion) -lt 0) { $verifyCode = 7 }
}
if ($verifyCode -eq 7) {
  Fail "refusing to install $targetVersion over $installedVersion; to go back, see README.md, 'Rollback'." 7
}

New-Item -ItemType Directory -Force -Path (Join-Path $PSScriptRoot 'data\backups') | Out-Null

Write-Host '== backup'
# Before the pull, so a bad image never leaves the previous schema unbacked-up. -T because
# db_backup never prompts and a scheduled run has no tty.
Invoke-Compose exec -T portal python -P -m dev_tools.db_backup --db /data/runtime/review_portal/review_portal.db --out /data/backups --keep 14
Assert-LastExit 'database backup'

# portal.env still names the installed version here, and does until the image is on this host and
# has passed: whatever stops the run before that (a failed step, a stalled backup, a reboot) leaves
# no unchecked version for a later `compose up` or update to start from.
if ($Tarball -ne '') {
  Write-Host "== load $Tarball"
  docker load -i $Tarball
  Assert-LastExit 'docker load'
} else {
  Write-Host "== pull $imageRef"
  # Compose takes a variable from the environment before the --env-file, so this one must not
  # outlive the pull; removing it leaves $LASTEXITCODE alone.
  $env:PORTAL_VERSION = $targetVersion
  Invoke-Compose pull
  Remove-Item Env:\PORTAL_VERSION
  Assert-LastExit 'compose pull'
}
if (($Tarball -ne '') -or ($signedDigest -eq '')) {
  # A loaded image carries no registry digest to compare.
  Write-Host "note: $imageRef was not checked against a signed release."
} else {
  $digests = @(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' $imageRef)
  if ($digests -ccontains "${portalImage}@${signedDigest}") {
    Write-Host 'image matches the signed release'
  } else {
    # Off the tag, so no later `compose up` can start it. The installed version's tag goes back to the
    # image its container runs, not to what the tag named before this pull: a run cut off between
    # pull and check leaves an unchecked image there.
    if ($containerId -and ($targetVersion -ceq $installedVersion)) { docker tag $installedImage $imageRef } else { docker image rm $imageRef | Out-Null }
    Fail "the image at $imageRef is not the one we released; the portal was not changed. Contact support." 8
  }
}

# The pin stays even if the restart fails: the image is here, so asking again finishes the job.
# Written beside portal.env and swapped in whole, so a full disk never leaves half a file of
# secrets; Replace keeps the permissions of the file it replaces.
if ($Version -ne '') {
  $envNew = "$envPath.new"
  try {
    # -Encoding: 5.1 reads a file without a BOM as ANSI, which garbles every accent and dash.
    $lines = @(Get-Content -Path $envPath -Encoding UTF8) -replace '^PORTAL_VERSION=.*$', "PORTAL_VERSION=$Version"
    # Set-Content in Windows PowerShell 5.1 writes the ANSI code page (or UTF-16 via Out-File)
    # with CRLF line endings. Compose reads portal.env as a literal env file: a trailing
    # CR ends up inside the value and a BOM ends up inside the first key's name. So the rewrite
    # goes through .NET as UTF-8 without BOM, LF-terminated. The path must be absolute -- .NET's
    # working directory is the process's, not the one Set-Location moved PowerShell to.
    [System.IO.File]::WriteAllText($envNew, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    # [NullString]::Value, not $null, which .NET would get as '' and refuse as a backup file name.
    # A virus scanner can hold either file for a moment, hence the retries.
    for ($try = 1; $true; $try++) {
      try {
        [System.IO.File]::Replace($envNew, $envPath, [NullString]::Value)
        break
      } catch {
        if (($try -ge 5) -or -not (Test-Path -LiteralPath $envPath)) { throw }
        Start-Sleep -Seconds 1
      }
    }
  } catch {
    $reason = $_.Exception.Message
    # Replace can fail with the old file already gone (ERROR_UNABLE_TO_MOVE_REPLACEMENT). The new
    # one is then the only copy of the portal's keys: put it in place, never delete it.
    if (Test-Path -LiteralPath $envPath) {
      Remove-Item -LiteralPath $envNew -Force -ErrorAction SilentlyContinue
    } else {
      for ($try = 1; ($try -le 5) -and -not (Test-Path -LiteralPath $envPath); $try++) {
        if ($try -gt 1) { Start-Sleep -Seconds 1 }
        Move-Item -LiteralPath $envNew -Destination $envPath -ErrorAction SilentlyContinue
      }
      if (-not (Test-Path -LiteralPath $envPath)) { Fail "portal.env could not be put back. Its contents are safe in $envNew. Rename that file to portal.env, then run the update again. ($reason)" 1 }
    }
    Fail "could not write version $Version to portal.env, so the portal was not restarted and still runs $installedVersion. Check the free disk space and that this account may write in $PSScriptRoot, then run the update again. ($reason)" 1
  }
}

Write-Host '== restart'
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

# What answered is not proof of what was asked for; compose can leave the old container in place.
$containerId = Get-PortalContainerId
$runningVersion = ''
if ($containerId) { $runningVersion = Get-ContainerVersion $containerId }
if ((-not $containerId) -or ($LASTEXITCODE -ne 0)) {
  Fail "something answers on the portal's port, but docker did not say which version runs; see: $composeCmd ps" 1
}
if (($runningVersion -ne '') -and ($runningVersion -cne $targetVersion)) {
  Fail "the portal answers but still runs $runningVersion, not $targetVersion; see: $composeCmd ps" 1
}
Write-Host 'portal is up'

# A folder installed before install.ps1 did this. After the health check, so a large data folder
# never delays the restart, and never fatal: the update itself is done.
if (-not (Protect-BundleFolder)) {
  [Console]::Error.WriteLine('warning: other accounts on this computer may be able to read this folder, which holds patient data and the portal''s secrets. Fix the cause above.')
}

Install-UpdateWatcher
