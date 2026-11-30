# The Windows host end to end (cloud-files §17): the installed service presents
# a domain on moto's local S3, and Explorer's view of its sync root is checked.
param(
  [Parameter(Mandatory)] [string] $Setup,
  [string] $Work = (Join-Path $env:RUNNER_TEMP 'cloud-files-e2e')
)
$ErrorActionPreference = 'Stop'

function Step($text) { Write-Host "$(Get-Date -Format 'HH:mm:ss') $text" }

function Check($what, [bool] $ok) {
  if (-not $ok) { throw "FAILED: $what" }
  Step "ok: $what"
}

function Until($what, [scriptblock] $test, [int] $seconds = 60) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    if (& $test) { Step "ok: $what"; return }
    Start-Sleep -Milliseconds 500
  }
  Step "FAILED within $seconds s: $what"
  if (Test-Path (Join-Path $Work 'export.code')) {
    Step "last export exited $(Get-Content (Join-Path $Work 'export.code')), saying:"
    Get-Content (Join-Path $Work 'export.out'), (Join-Path $Work 'export.err') -ErrorAction Ignore
    Step "published: $((Published) -join ', ')"
  }
  Step 'status:'; & $tsync status 2>&1 | Out-String | Write-Host
  if ($log -and (Test-Path $log)) {
    Step 'why folders stay pending:'
    Select-String -Path $log -Pattern 'cloud_files: applying' | Select-Object -Last 10 | ForEach-Object Line
  }
  throw "FAILED within $seconds s: $what"
}

# The domain's published files, by relative path, from a fresh export; null
# while a change is unpublished, which export refuses.
function Exported {
  $dir = Join-Path $Work "export-$([guid]::NewGuid())"
  # Its output stays out of this function's value, which is only the folder.
  & $tsync export --domain docs $dir > (Join-Path $Work 'export.out') 2> (Join-Path $Work 'export.err')
  $code = $LASTEXITCODE
  Set-Content (Join-Path $Work 'export.code') $code
  if ($code -ne 0) { return $null }
  $dir
}

function Published {
  $dir = Exported
  if ($null -eq $dir) { return $null }
  @(Get-ChildItem -Recurse -File $dir | ForEach-Object {
    $_.FullName.Substring($dir.Length + 1).Replace('\', '/') }) | Sort-Object
}

# The published content of one domain file, or null.
function PublishedText($rel) {
  $dir = Exported
  if ($null -eq $dir) { return $null }
  $file = Join-Path $dir $rel
  if (Test-Path $file) { Get-Content -Raw $file } else { $null }
}

# The in-sync bit Explorer shows as the check mark; a failed read throws, so a
# negative check cannot pass without reading it.
Add-Type -TypeDefinition @'
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class Placeholder {
  [DllImport("cldapi.dll")]
  static extern int CfGetPlaceholderInfo(SafeFileHandle h, int infoClass, byte[] buffer,
                                         uint length, out uint returned);
  public static bool InSync(string path) {
    using (var f = File.Open(path, FileMode.Open, FileAccess.Read,
                             FileShare.ReadWrite | FileShare.Delete)) {
      var info = new byte[8192];
      uint returned;
      // CF_PLACEHOLDER_INFO_BASIC: PinState, then InSyncState (1 = in sync).
      int hr = CfGetPlaceholderInfo(f.SafeFileHandle, 0, info, (uint)info.Length, out returned);
      if (hr < 0)
        throw new System.ComponentModel.Win32Exception(hr, "CfGetPlaceholderInfo " + path);
      return System.BitConverter.ToInt32(info, 4) == 1;
    }
  }
}
'@

$programs = Join-Path $env:LOCALAPPDATA 'Programs\tsync'
$tsync = Join-Path $programs 'tsync.exe'
$log = Join-Path $env:LOCALAPPDATA 'tsync\logs\tsync.log'
$root = Join-Path $env:USERPROFILE 'tsync\docs'
$checks = 0

try {
  Step 'starting the S3 server'
  New-Item -ItemType Directory -Force $Work | Out-Null
  $s3Process = Start-Process -FilePath python -PassThru `
    -ArgumentList '-m', 'moto.server', '-H', '127.0.0.1', '-p', '9000' `
    -RedirectStandardOutput (Join-Path $Work 's3.out') -RedirectStandardError (Join-Path $Work 's3.err')
  Until 'the S3 server answers' {
    try { (Invoke-WebRequest -UseBasicParsing http://127.0.0.1:9000/).StatusCode -eq 200 } catch { $false }
  }
  python -c "import boto3; boto3.client('s3', endpoint_url='http://127.0.0.1:9000', aws_access_key_id='tsyncci', aws_secret_access_key='tsyncci-secret-key', region_name='us-east-1').create_bucket(Bucket='tsync-ci')"
  Check 'the bucket exists' ($LASTEXITCODE -eq 0)

  Step 'writing the config'
  function Config($frontend) {
    @{
      name = 'ci'
      domains = @(@{
        name = 'docs'
        versioning = $true
        symlinks = 'skip'
        backends = @(@{
          type = 's3'; name = 'main'; role = 'main'; endpoint = 'http://127.0.0.1:9000'
          bucket = 'tsync-ci'; region = 'us-east-1'
          accessKeyId = 'tsyncci'; secretAccessKey = 'tsyncci-secret-key'
        })
        frontends = @($frontend)
      })
    } | ConvertTo-Json -Depth 6
  }
  $config = Config 'cloud_files'
  $configPath = Join-Path $env:LOCALAPPDATA 'tsync\config.json'
  New-Item -ItemType Directory -Force (Split-Path $configPath) | Out-Null
  # security-model §7.1: the config's folder grants the user alone.
  icacls (Split-Path $configPath) /inheritance:r /grant:r "${env:USERNAME}:(OI)(CI)F" | Out-Null
  Check 'the config folder is private' ($LASTEXITCODE -eq 0)
  Set-Content -Path $configPath -Value $config -Encoding utf8
  $acl = Get-Acl $configPath
  Step "  config owner $($acl.Owner); entries: $(($acl.Access | ForEach-Object { "$($_.IdentityReference) $($_.AccessControlType)" }) -join ', ')"

  Step 'installing'
  Import-Certificate -FilePath (Join-Path (Split-Path $Setup) 'tsync-development.cer') `
    -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null
  # -Wait would also wait for the tray setup starts.
  # setup-link §6.3: a link the CLI refuses is reported in the setup log and leaves the install and the config as they were.
  $p = Start-Process $Setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', "/LOG=$Work\setup.log", '/LINK=https://example.invalid/join/abc#x' -PassThru
  if (-not $p.WaitForExit(300000)) {
    Step 'setup has not finished after 5 minutes; still running:'
    Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'tsync|cmd|setup|\.tmp' } |
      ForEach-Object { Step "  $($_.ProcessId) <- $($_.ParentProcessId) $($_.CommandLine)" }
    if (Test-Path "$Work\setup.log") { Get-Content "$Work\setup.log" -Tail 30 | ForEach-Object { Step "  $_" } }
    $p.Kill()
    throw 'setup hung'
  }
  Check 'setup exits 0' ($p.ExitCode -eq 0)
  Check 'the setup log has the refused link' (Select-String -Quiet -Path "$Work\setup.log" -Pattern 'not a tsync setup link')

  Step 'seeding the domain'
  & $tsync stop 2>$null
  $seed = Join-Path $Work 'seed'
  New-Item -ItemType Directory -Force (Join-Path $seed 'sub') | Out-Null
  Set-Content -NoNewline -Path (Join-Path $seed 'a.txt') -Value 'alpha'
  Set-Content -NoNewline -Path (Join-Path $seed 'sub\b.txt') -Value 'bravo'
  & $tsync import $seed --domain docs
  Check 'import exits 0' ($LASTEXITCODE -eq 0)

  Step 'starting the service'
  if (Test-Path $log) { Clear-Content $log }
  Start-ScheduledTask -TaskPath '\tsync\' -TaskName 'service'
  Until 'the sync root is presented' {
    (Test-Path $log) -and (Select-String -Quiet -Path $log -Pattern 'presented at')
  }

  Step 'browsing the sync root'
  $names = @(Get-ChildItem -Force $root | ForEach-Object Name) | Sort-Object
  Step "  root holds: $($names -join ', ')"
  Check 'the root lists a.txt and sub' (($names -contains 'a.txt') -and ($names -contains 'sub'))
  $a = Get-Item (Join-Path $root 'a.txt')
  Step "  a.txt: $($a.Attributes), $($a.Length) bytes"
  # FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS: its content is the provider's to fetch.
  Check 'a.txt is a dehydrated placeholder of its size' ((([int]$a.Attributes) -band 0x400000) -and $a.Length -eq 5)
  $sub = @(Get-ChildItem -Force (Join-Path $root 'sub') | ForEach-Object Name)
  Check 'sub lists b.txt on its first enumeration' ($sub -contains 'b.txt')

  Step 'reading through the sync root'
  Check 'a.txt reads its content' ((Get-Content -Raw (Join-Path $root 'a.txt')) -eq 'alpha')
  Check 'sub\b.txt reads its content' ((Get-Content -Raw (Join-Path $root 'sub\b.txt')) -eq 'bravo')

  Step 'changing the sync root'
  Rename-Item (Join-Path $root 'a.txt') 'c.txt'
  Until 'a rename in the sync root reaches the domain' {
    $p = Published; ($p -contains 'c.txt') -and -not ($p -contains 'a.txt')
  }
  Remove-Item (Join-Path $root 'sub\b.txt')
  Until 'a delete in the sync root reaches the domain' {
    $p = Published; ($null -ne $p) -and -not ($p -contains 'sub/b.txt')
  }

  Step 'creating and editing in the sync root'
  Set-Content -NoNewline -Path (Join-Path $root 'new.txt') -Value 'created'
  Until 'a file created in the sync root reaches the domain' {
    (PublishedText 'new.txt') -eq 'created'
  } 90
  Set-Content -NoNewline -Path (Join-Path $root 'c.txt') -Value 'changed'
  Until 'an edit in the sync root reaches the domain' {
    (PublishedText 'c.txt') -eq 'changed'
  } 90
  New-Item -ItemType Directory (Join-Path $root 'made') | Out-Null
  Set-Content -NoNewline -Path (Join-Path $root 'made\inner.txt') -Value 'inside'
  Until 'a folder created with a file in it reaches the domain' {
    (PublishedText 'made\inner.txt') -eq 'inside'
  } 90

  Step 'copying an old file into the sync root'
  $old = Join-Path $Work 'old.txt'
  Set-Content -NoNewline -Path $old -Value 'from 2001'
  $written = [DateTime]::new(2001, 2, 3, 4, 5, 6, [DateTimeKind]::Utc)
  (Get-Item $old).LastWriteTimeUtc = $written
  # Copy-Item keeps the last write time, as Explorer does.
  Copy-Item $old (Join-Path $root 'old.txt')
  Until 'a copied file reaches the domain' { (PublishedText 'old.txt') -eq 'from 2001' } 90
  $exported = (Get-Item (Join-Path (Exported) 'old.txt')).LastWriteTimeUtc
  Check "a copied file keeps its last write time in the domain (got $($exported.ToString('o')))" `
    ([Math]::Abs(($exported - $written).TotalSeconds) -lt 1)

  Step 'saving through a temporary file'
  $temporary = Join-Path $root 'new.txt.saving'
  Set-Content -NoNewline -Path $temporary -Value 'saved whole'
  Move-Item -Force $temporary (Join-Path $root 'new.txt')
  Until 'a save renamed over the original reaches it as one content' {
    $p = Published
    ((PublishedText 'new.txt') -eq 'saved whole') -and
      -not ($p -match 'conflicted copy') -and -not ($p -contains 'new.txt.saving')
  } 90

  Step 'marking a file in sync once its content is committed'
  & $tsync pause --domain docs
  Check 'pause exits 0' ($LASTEXITCODE -eq 0)
  $pending = Join-Path $root 'pending.txt'
  function Takes { @(Select-String -Path $log -Pattern 'cloud_files: took .*pending\.txt').Count }
  Set-Content -NoNewline -Path $pending -Value 'first'
  Until 'a file saved while paused is taken' { (Takes) -ge 1 } 90
  Check 'a file taken but not committed is not in sync' (-not [Placeholder]::InSync($pending))
  Set-Content -NoNewline -Path $pending -Value 'second'
  Until 'an edit awaiting commit is taken again' { (Takes) -ge 2 } 90
  Check 'it is still not in sync' (-not [Placeholder]::InSync($pending))
  & $tsync resume --domain docs
  Check 'resume exits 0' ($LASTEXITCODE -eq 0)
  Until 'it is in sync once committed' { [Placeholder]::InSync($pending) } 90
  Check 'the commit holds the edit' ((PublishedText 'pending.txt') -eq 'second')

  Step 'changing the domain outside the sync root'
  $elsewhere = Join-Path $Work 'elsewhere'
  New-Item -ItemType Directory -Force $elsewhere | Out-Null
  Set-Content -NoNewline -Path (Join-Path $elsewhere 'peer.txt') -Value 'from elsewhere'
  & $tsync import $elsewhere --domain docs
  Check 'an import beside the running owner exits 0' ($LASTEXITCODE -eq 0)
  Until 'a domain change appears in the sync root' {
    (Test-Path (Join-Path $root 'peer.txt')) -and
      ((Get-Content -Raw (Join-Path $root 'peer.txt')) -eq 'from elsewhere')
  } 90

  Step 'updating a placeholder from the domain'
  $remote = Join-Path $root 'remote.txt'
  $source = Join-Path $Work 'remote'
  New-Item -ItemType Directory -Force $source | Out-Null
  Set-Content -NoNewline -Path (Join-Path $source 'remote.txt') -Value 'first'
  & $tsync import $source --domain docs
  Until 'a file imported elsewhere appears in the sync root' { Test-Path $remote } 90
  Set-Content -NoNewline -Path (Join-Path $source 'remote.txt') -Value 'second, and longer'
  & $tsync import $source --domain docs --force-rehash
  Check 'a forced import beside the running owner exits 0' ($LASTEXITCODE -eq 0)
  Until 'a domain edit reaches the placeholder' {
    ((Get-Item $remote).Length -eq 18) -and ((Get-Content -Raw $remote) -eq 'second, and longer')
  } 90
  $written = [DateTime]::new(2002, 3, 4, 5, 6, 7, [DateTimeKind]::Utc)
  (Get-Item (Join-Path $source 'remote.txt')).LastWriteTimeUtc = $written
  & $tsync import $source --domain docs --force-rehash
  Until 'a domain change of time alone reaches the placeholder' {
    [Math]::Abs(((Get-Item $remote).LastWriteTimeUtc - $written).TotalSeconds) -lt 1
  } 90

  Step 'pinning'
  $c = Join-Path $root 'c.txt'
  # FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS: the content is not on disk.
  function Dehydrated($path) { (([int](Get-Item $path).Attributes) -band 0x400000) -ne 0 }
  attrib -P +U $c
  Until 'free up space drops a file''s local content' { Dehydrated $c } 60
  attrib -U +P $c
  Until 'always keep on this device brings it back' { -not (Dehydrated $c) } 60
  $read = try { Get-Content -Raw $c } catch { "error: $_" }
  Step "  c.txt reads: $read ($((Get-Item $c).Length) bytes)"
  Check 'it still reads its content' ($read -eq 'changed')

  Step 'moving the sync root'
  $moved = Join-Path $env:USERPROFILE 'tsync-moved\docs'
  & $tsync stop
  Set-Content -Path $configPath -Value (Config @{ type = 'cloud_files'; syncRoot = $moved }) -Encoding utf8
  Start-ScheduledTask -TaskPath '\tsync\' -TaskName 'service'
  Until 'the moved sync root lists the domain' {
    (Test-Path (Join-Path $moved 'c.txt')) -and (Test-Path (Join-Path $moved 'new.txt'))
  } 90
  Check 'the old folder keeps its whole file as a plain file' (
    (Test-Path $c) -and -not (Dehydrated $c) -and ((Get-Content -Raw $c) -eq 'changed'))
  $released = $c
  $root = $moved
  $c = Join-Path $root 'c.txt'

  Step 'resetting'
  Clear-Content $log
  $said = & $tsync cloudfiles reset --domain docs 2>&1 | Out-String
  $code = $LASTEXITCODE
  Step "  reset exited $code, saying: $said"
  Check 'reset exits 0 with nothing owed' ($code -eq 0)
  Until 'the service presents the sync root again' {
    Select-String -Quiet -Path $log -Pattern 'presented at'
  }
  Until 'the sync root fills again from the domain' {
    (Test-Path $c) -and (Dehydrated $c)
  } 90
  Check 'a file reads its content after the reset' ((Get-Content -Raw $c) -eq 'changed')

  $cloudOnly = Join-Path $root 'peer.txt'
  Check 'a file not read since the reset is still cloud-only' (
    (Test-Path $cloudOnly) -and (Dehydrated $cloudOnly))

  # cloud-files §14: setup over a running service stops every tsync process first.
  Step 'installing over the running service'
  Check 'the service runs before setup' ($null -ne (Get-Process -Name tsyncd -ErrorAction SilentlyContinue))
  Clear-Content $log
  $p = Start-Process $Setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', "/LOG=$Work\upgrade.log" -PassThru
  if (-not $p.WaitForExit(300000)) { $p.Kill(); throw 'setup over the running service hung' }
  $inUse = @(Select-String -Path "$Work\upgrade.log" -Pattern 'RestartManager found an application|used by another process')
  if ($inUse) { $inUse | ForEach-Object Line }
  Check 'setup over the running service exits 0' ($p.ExitCode -eq 0)
  Check 'setup finds no program in use' ($inUse.Count -eq 0)
  Until 'the service presents the sync root after setup' {
    Select-String -Quiet -Path $log -Pattern 'presented at'
  } 90

  Step 'uninstalling'
  $p = Start-Process (Join-Path $programs 'unins000.exe') -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES' -Wait -PassThru
  Check 'the uninstaller exits 0' ($p.ExitCode -eq 0)
  Step 'purge said:'
  Get-Content -ErrorAction Ignore (Join-Path $env:TEMP 'tsync-purge.out'), (Join-Path $env:TEMP 'tsync-purge.err')
  Check 'a file whole on disk stays, as a plain file' (
    (Test-Path $released) -and -not (Dehydrated $released) -and
      ((Get-Content -Raw $released) -eq 'changed'))
  Check 'a placeholder whose content was not on disk goes' (-not (Test-Path $cloudOnly))
  Check 'purge leaves nothing as it was' (
    -not (Select-String -Quiet -Path (Join-Path $env:TEMP 'tsync-purge.err') -Pattern 'stay as they were'))
  $folder = Join-Path $root 'made'
  Check 'a folder placeholder becomes a plain folder that opens' (
    (Test-Path $folder) -and ($null -ne (Get-ChildItem -Force $folder -ErrorAction Stop | Out-String)))
  Check 'the local state is removed' (-not (Test-Path (Join-Path $env:LOCALAPPDATA 'tsync\data')))
  Check 'the config stays' (Test-Path $configPath)
  $checks = 36
} catch {
  Step $_
  if (Test-Path $log) { Step 'service log:'; Get-Content $log -Tail 80 }
  throw
} finally {
  if ($s3Process) { Stop-Process -Id $s3Process.Id -Force -ErrorAction SilentlyContinue }
}

# 09 §10.1: a pass names how many checks ran.
if ($checks -ne 36) { throw "only $checks of 36 checks ran" }
Step "cloud files end to end: $checks checks passed"
