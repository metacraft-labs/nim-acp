# Admit the MSYS user tools of a pinned, verified PortableGit archive.
#
# Why this exists: on Windows, `repro.nim` declares `uses: "bash >=4"`,
# `"cat"` and `"sleep"`, because the Bash stdio fixtures run real child
# scripts. CI resolves those tools from PATH (`--tool-provisioning=path`),
# and the Reprobuild standard library has no `cat` or `sleep` package, so
# per-tool provisioning cannot supply them. Git for Windows ships all three
# in its MSYS `usr\bin`.
#
# This script does not rely on whatever Git the runner image installs. It
# downloads the PortableGit archive that Reprobuild's standard library pins
# for this OS architecture (the `git` package's aarch64 realization and the
# `bash` package's x86_64 one, at the Reprobuild revision CI runs), refuses
# it unless its SHA-256 matches the pin, and only then runs it.
#
# Steps:
#   1. Select the pin by the native OS architecture. An x64 engine running
#      under emulation on ARM64 still gets the ARM64 archive, because the
#      archive is unpacked and post-installed by the OS, not by the engine.
#      (The MSYS tools in `usr\bin` are AMD64 images in both archives; on
#      ARM64 Windows they run under emulation. The receipt records each
#      image's PE machine.)
#   2. Download into a fresh directory under RUNNER_TEMP (or the user's
#      temporary directory outside CI). Transport failures are retried; an
#      HTTP error status is not.
#   3. Verify the SHA-256 of the held file before executing anything from
#      it. The file stays open, read-share only, until extraction finishes.
#   4. Extract it with the self-extractor's documented unattended form,
#      `<archive> -y -o"<directory>"`, into a fresh directory, and require a
#      zero exit code. `-y` answers every prompt and runs the archive's
#      `post-install.bat`, which deletes itself when it completes, so its
#      absence afterwards is checked too.
#   5. Check that `usr\bin\bash.exe`, `cat.exe` and `sleep.exe` exist, are
#      regular files and not reparse points, and that `bash --version` runs.
#   6. Append `<directory>\usr\bin` to GITHUB_PATH when it is set, which puts
#      it first on PATH for the job's later steps (not this one). Outside CI
#      nothing is published; the receipt names the directory.
#
# Output: a JSON receipt on stdout (archive URL and SHA-256, architecture,
# directory, and each tool's SHA-256 and PE machine). It is printed on
# failure too, with an `error` field.
#
# Archive format: a 7-Zip self-extracting archive. Git for Windows documents
# `PortableGit-<version>-<arch>.7z.exe -y -o"<path>"` for unattended
# extraction of the portable distribution.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Mirrors Reprobuild's standard library at the engine revision CI runs:
# packages/git.nim (aarch64-windows archive) and packages/bash.nim
# (x86_64-windows archive). Change these together with that pin.
$pins = @{
  Arm64 = @{
    url = 'https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-arm64.7z.exe'
    sha256 = 'f8e92cd3359fcbb96998cfd606a536ccc6dbfb23c04e12b29042f9ba45b6b0c7'
  }
  X64 = @{
    url = 'https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe'
    sha256 = 'bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311'
  }
}
$tools = @('bash', 'cat', 'sleep')
$downloadAttempts = 4
$extractTimeout = [TimeSpan]::FromMinutes(15)

$receipt = [ordered]@{
  scope = 'Pinned PortableGit MSYS user tools for the Windows Bash fixtures'
  workflowSHA = $env:GITHUB_SHA
  architecture = $null
  URL = $null
  SHA256 = $null
  directory = $null
  usrBin = $null
  postInstallCompleted = $false
  bashVersion = $null
  images = @()
  admitted = $false
  PATHChanged = $false
}

# Downloads $Url to the new file $Destination. Retries only failures of the
# transport (connection, reset, timeout); an HTTP error status means the
# pinned URL is wrong or gone, which a retry cannot fix.
function Get-PinnedArchive([string]$Url, [string]$Destination) {
  $client = [Net.Http.HttpClient]::new()
  $client.Timeout = [TimeSpan]::FromMinutes(10)
  try {
    for ($attempt = 1; ; $attempt++) {
      try {
        $response = $client.GetAsync($Url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
          if (-not $response.IsSuccessStatusCode) {
            throw [InvalidOperationException]::new("Download refused: HTTP $([int]$response.StatusCode) for $Url")
          }
          $source = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
          $target = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
          try { $source.CopyTo($target); $target.Flush($true) }
          finally { $target.Dispose(); $source.Dispose() }
          return
        } finally { $response.Dispose() }
      } catch [Net.Http.HttpRequestException], [IO.IOException], [Threading.Tasks.TaskCanceledException] {
        if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
        if ($attempt -ge $downloadAttempts) { throw }
        [Console]::Error.WriteLine("Download attempt $attempt of $downloadAttempts failed: $($_.Exception.Message)")
        Start-Sleep -Seconds (5 * $attempt)
      }
    }
  } finally { $client.Dispose() }
}

# Returns the IMAGE_FILE_HEADER.Machine of a PE file as a hex string.
function Get-PeMachine([IO.Stream]$Stream) {
  $reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::ASCII, $true)
  try {
    $Stream.Position = 0
    if ($reader.ReadUInt16() -ne 0x5a4d) { throw 'Missing MZ header' }
    $Stream.Position = 0x3c
    $offset = $reader.ReadUInt32()
    if ($offset -gt $Stream.Length - 6) { throw 'Invalid PE header offset' }
    $Stream.Position = $offset
    if ($reader.ReadUInt32() -ne 0x00004550) { throw 'Missing PE signature' }
    return ('0x{0:x4}' -f $reader.ReadUInt16())
  } finally { $reader.Dispose(); $Stream.Position = 0 }
}

# Refuses anything at $Path that is not a plain directory or file.
function Assert-PlainItem([string]$Path, [bool]$Directory) {
  $item = Get-Item -LiteralPath $Path -Force
  if ($item.PSIsContainer -ne $Directory -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw "Not a plain $(if ($Directory) { 'directory' } else { 'file' }): $Path"
  }
}

$archiveHold = $null
try {
  if (-not $IsWindows) { throw 'This role is Windows-only' }
  $arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
  if (-not $pins.ContainsKey($arch)) { throw "No PortableGit pin for native OS architecture $arch" }
  $pin = $pins[$arch]
  $receipt.architecture = $arch
  $receipt.URL = $pin.url
  $receipt.SHA256 = $pin.sha256

  $parent = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
  if (-not [IO.Path]::IsPathFullyQualified($parent)) { throw 'An absolute temporary parent directory is required' }
  $root = Join-Path $parent ('acp-portable-git-' + [Guid]::NewGuid().ToString('N'))
  [void](New-Item -ItemType Directory -Path $root)
  # The archive's default target is a PortableGit folder beside it. Keep the
  # download in its own folder, so an ignored `-o` cannot pass for success.
  $downloadDir = Join-Path $root 'download'
  [void](New-Item -ItemType Directory -Path $downloadDir)
  $directory = Join-Path $root 'PortableGit'
  if ($directory.Contains('"')) { throw 'The extraction directory cannot be quoted for the self-extractor' }
  $receipt.directory = $directory

  $archive = Join-Path $downloadDir ([IO.Path]::GetFileName(([Uri]$pin.url).AbsolutePath))
  Get-PinnedArchive $pin.url $archive

  # Verify the held bytes, then keep the handle (read-share only) so the file
  # that runs is the file that was hashed.
  $archiveHold = [IO.File]::Open($archive, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
  $actual = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($archiveHold)).ToLowerInvariant()
  if ($actual -cne $pin.sha256) { throw "PortableGit archive SHA-256 $actual does not match the pin $($pin.sha256)" }

  $start = [Diagnostics.ProcessStartInfo]::new($archive)
  $start.Arguments = '-y -o"' + $directory + '"'
  $start.UseShellExecute = $false
  $start.WorkingDirectory = $downloadDir
  $process = [Diagnostics.Process]::Start($start)
  try {
    if (-not $process.WaitForExit([int]$extractTimeout.TotalMilliseconds)) {
      $process.Kill($true)
      throw "PortableGit self-extractor did not finish within $extractTimeout"
    }
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw "PortableGit self-extractor exited with code $($process.ExitCode)" }
  } finally { $process.Dispose() }
  $archiveHold.Dispose(); $archiveHold = $null

  Assert-PlainItem $directory $true
  $usrBin = Join-Path $directory 'usr\bin'
  Assert-PlainItem (Join-Path $directory 'usr') $true
  Assert-PlainItem $usrBin $true
  $receipt.usrBin = $usrBin
  if (Test-Path -LiteralPath (Join-Path $directory 'post-install.bat')) { throw 'PortableGit post-install did not complete' }
  $receipt.postInstallCompleted = $true

  foreach ($tool in $tools) {
    $image = Join-Path $usrBin ($tool + '.exe')
    Assert-PlainItem $image $false
    $stream = [IO.File]::Open($image, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
      $machine = Get-PeMachine $stream
      $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant()
    } finally { $stream.Dispose() }
    $receipt.images += [ordered]@{ tool = $tool; path = $image; SHA256 = $hash; peMachine = $machine }
  }

  $bash = Join-Path $usrBin 'bash.exe'
  $version = @(& $bash --version)
  if ($LASTEXITCODE -ne 0 -or $version.Count -eq 0 -or $version[0] -notmatch '^GNU bash, version (\d+)\.') {
    throw 'The pinned Bash version probe failed'
  }
  if ([int]$Matches[1] -lt 4) { throw "The pinned Bash is older than the declared floor 4: $($version[0])" }
  $receipt.bashVersion = $version[0]

  if ($env:GITHUB_PATH) {
    if (-not (Test-Path -LiteralPath $env:GITHUB_PATH -PathType Leaf)) { throw 'GITHUB_PATH does not name a file' }
    [IO.File]::AppendAllText($env:GITHUB_PATH, $usrBin + "`n", [Text.UTF8Encoding]::new($false))
    $receipt.PATHChanged = $true
  }
  $receipt.admitted = $true
} catch {
  $receipt.error = $_.Exception.Message
  throw
} finally {
  if ($archiveHold) { $archiveHold.Dispose() }
  $receipt | ConvertTo-Json -Depth 6
}
exit 0
