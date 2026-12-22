# Installs nominal on Windows 10/11 (Windows PowerShell 5.1 or newer).
#   powershell -ExecutionPolicy Bypass -File .\install.ps1 [-NoDesktop]
# It only gets the two programs. "nominal install" does the rest.
# Running it again is fine; "nominal update" does exactly that.
param([switch]$NoDesktop)
$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
$tmp = $null

function Step($text) { Write-Host "==> $text" -ForegroundColor Cyan }

$cargo = (Get-Command cargo -ErrorAction SilentlyContinue).Source
if (-not $cargo -and (Test-Path "$env:USERPROFILE\.cargo\bin\cargo.exe")) { $cargo = "$env:USERPROFILE\.cargo\bin\cargo.exe" }

try {
  if ($cargo) {
    Step 'Building nominal (the first time takes a few minutes)'
    & $cargo build --quiet --release --locked --manifest-path (Join-Path $repo 'Cargo.toml') --target-dir (Join-Path $repo 'target')
    if ($LASTEXITCODE) {
      throw ("The build failed, see above. If Rust is too old, run: rustup update`n" +
        "If 'link.exe' is missing, install the Visual Studio Build Tools with 'Desktop development with C++':`n" +
        '  winget install Microsoft.VisualStudio.2022.BuildTools')
    }
    $built = Join-Path $repo 'target\release'
  } else {
    $help = "Get one of these, then run the installer again:`n" +
      "  Rust (builds nominal here):   winget install Rustlang.Rustup   (or https://rustup.rs)`n" +
      "  GitHub CLI (downloads it):    winget install GitHub.cli        then: gh auth login"
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { throw "Neither Rust nor the GitHub CLI is installed.`n$help" }
    Step 'Downloading the newest nominal release'
    $tmp = Join-Path $env:TEMP "nominal-install-$PID"
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $file = 'nominal-windows-x86_64.zip'
    & gh release download -R nomfpv/nominal-maki -p $file -p sha256sums.txt -D $tmp
    if ($LASTEXITCODE) { throw "The download failed. Are you logged in (gh auth login), and is there a release?`n$help" }
    $line = Get-Content (Join-Path $tmp 'sha256sums.txt') | Where-Object { $_ -match "\s\*?$([regex]::Escape($file))$" }
    $sum = (Get-FileHash (Join-Path $tmp $file) -Algorithm SHA256).Hash
    if (-not $line -or ($line -split '\s+')[0] -ne $sum) { throw 'The download has the wrong checksum, so nothing was installed.' }
    $built = Join-Path $tmp 'x'
    Expand-Archive (Join-Path $tmp $file) $built
  }

  Step 'Installing'
  $options = @('install', '--source', $repo)
  if ($NoDesktop) { $options += '--no-desktop' }
  & (Join-Path $built 'nominal.exe') @options
  if ($LASTEXITCODE) { throw 'The installation failed, see above.' }
} catch {
  Write-Host "`n$($_.Exception.Message)" -ForegroundColor Red
  exit 1
} finally {
  if ($tmp) { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# No key yet: open the window for it
$nominal = Join-Path $env:LOCALAPPDATA 'nominal\bin\nominal.exe'
if (-not $NoDesktop -and -not $env:SSH_CONNECTION -and [Environment]::UserInteractive) {
  if (-not (& $nominal key | Where-Object { $_ -notmatch 'missing\s*$' })) {
    Step 'No API key stored yet: opening the setup window'
    & $nominal setup
  }
}
exit 0
