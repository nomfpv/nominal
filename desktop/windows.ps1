# Windows part of "nominal install": terminal profile, commands, shortcuts, programs nominal needs.
param([string]$Bin, [string]$Dir)
$ErrorActionPreference = 'Stop'
function Have($c) { [bool](Get-Command $c -ErrorAction SilentlyContinue) }
function Winget($id) {
  if (-not (Have winget)) { Write-Host "  winget is missing, please install $id yourself"; return }
  Write-Host "  installing $id"
  winget install --id $id -e --silent --accept-package-agreements --accept-source-agreements | Out-Null
  if ($LASTEXITCODE) { Write-Host "  $id could not be installed" }
}

# --- Programs: Git Bash for the model's commands, the terminal and its font
if (-not (Have git) -and -not (Test-Path "$env:ProgramFiles\Git\bin\bash.exe")) { Winget 'Git.Git' }
if (-not (Have wt)) { Winget 'Microsoft.WindowsTerminal' }
$fonts = "$env:WINDIR\Fonts", "$env:LOCALAPPDATA\Microsoft\Windows\Fonts"
if (-not (Get-ChildItem $fonts -Filter 'JetBrainsMonoNerdFont-*' -ErrorAction SilentlyContinue)) { Winget 'DEVCOM.JetBrainsMonoNerdFont' }

if (-not (Have uv)) { Winget 'astral-sh.uv' }

# --- Commands: the same program under other names, as hard links
foreach ($n in 'ds', 'miku', 'nominal-here', 'nominal-fast', 'nominal-usage', 'nominal-mcp', 'nominal-update', 'nominal-claude', 'nominal-claude-api', 'nominal-agent') {
  $link = Join-Path $Bin "$n.exe"
  if (Test-Path $link) {
    # One that still runs can be renamed but not deleted; the next install removes it
    try { Remove-Item $link -Force } catch { Move-Item $link "$link.old$PID" -Force }
  }
  New-Item -ItemType HardLink -Path $link -Target (Join-Path $Bin 'nominal.exe') | Out-Null
}
# PATH, without expanding the %VARIABLES% that are in it
$key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
$path = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
if (($path -split ';') -notcontains $Bin) {
  $key.SetValue('Path', ($path.TrimEnd(';') + ";$Bin").TrimStart(';'), 'ExpandString')
  # Changing any variable this way tells running programs about the new PATH
  [Environment]::SetEnvironmentVariable('NOMINAL_PATH_CHANGED', '1', 'User')
  [Environment]::SetEnvironmentVariable('NOMINAL_PATH_CHANGED', $null, 'User')
}
$key.Close()

# --- The pi version added functions to the PowerShell profile. They would hide the new commands.
$profiles = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'
if (Test-Path $profiles) {
  $lines = @(Get-Content $profiles -Encoding UTF8)
  $kept = @($lines | Where-Object { $_ -notmatch '^\s*\.\s+"[^"]*\\nominal\.ps1"\s*$' })
  if ($kept.Count -ne $lines.Count) {
    Copy-Item $profiles "$profiles.before-nominal-2" -Force
    [IO.File]::WriteAllLines($profiles, [string[]]$kept, (New-Object Text.UTF8Encoding $true))
    Write-Host '  removed the old commands from the PowerShell profile (a copy is next to it)'
  }
}

# --- The logos of the model makers, a small font beside the normal one. Windows Terminal takes a second font since 1.21.
$mark = Join-Path $env:USERPROFILE '.nominal\icons'
$icons = $false
try {
  $new = @(Get-AppxPackage 'Microsoft.WindowsTerminal*' | Where-Object { [version]$_.Version -ge [version]'1.21' }).Count -gt 0
  if ($new) {
    $from = Join-Path $Dir 'nominal-icons.ttf'
    # The name has the checksum: a font in use can't be replaced
    $sum = (Get-FileHash $from -Algorithm SHA256).Hash.Substring(0, 8).ToLower()
    $own = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Fonts'
    $font = Join-Path $own "nominal-icons-$sum.ttf"
    New-Item -ItemType Directory -Force $own, (Split-Path $mark) | Out-Null
    if (-not (Test-Path $font)) { Copy-Item $from $font }
    $list = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Fonts'
    if (-not (Test-Path $list)) { New-Item $list -Force | Out-Null }
    Set-ItemProperty $list 'Nominal Icons (TrueType)' $font
    # Programs that run already hear about it
    $gdi = Add-Type -Name Gdi -Namespace Nominal -PassThru -MemberDefinition @'
[DllImport("gdi32.dll", CharSet = CharSet.Unicode)] public static extern int AddFontResourceW(string file);
[DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr window, uint message, IntPtr w, IntPtr l);
'@
    $gdi::AddFontResourceW($font) | Out-Null
    $gdi::PostMessageW([IntPtr]0xffff, 0x1d, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    $icons = $true
  }
} catch { Write-Host "  the logos could not be installed: $_" }
if ($icons) { Set-Content $mark 'on' } else {
  Remove-Item $mark -Force -ErrorAction SilentlyContinue
  $json = Join-Path $Dir 'nominal.json'
  [IO.File]::WriteAllText($json, [IO.File]::ReadAllText($json).Replace(', Nominal Icons', ''))
}

# --- Windows Terminal profile as a fragment; the user's settings.json keeps its content
$frag = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\Nominal'
New-Item -ItemType Directory -Force $frag | Out-Null
Copy-Item (Join-Path $Dir 'nominal.json') $frag -Force
# Windows Terminal reads new fragments when its settings file changes, so touch it
foreach ($pkg in 'Microsoft.WindowsTerminal_8wekyb3d8bbwe', 'Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe') {
  $s = Join-Path $env:LOCALAPPDATA "Packages\$pkg\LocalState\settings.json"
  if (Test-Path $s) { (Get-Item $s).LastWriteTime = Get-Date }
}

# --- Shortcuts
$ws = New-Object -ComObject WScript.Shell
$desktop = [Environment]::GetFolderPath('Desktop')
$menu = [Environment]::GetFolderPath('Programs')
foreach ($place in $desktop, $menu) {
  $l = $ws.CreateShortcut((Join-Path $place 'Nominal.lnk'))
  $l.TargetPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
  $l.Arguments = '-w new -p "Nominal"'
  $l.IconLocation = Join-Path $Dir 'nominal.ico'
  $l.Save()
}
$l = $ws.CreateShortcut((Join-Path $menu 'Nominal Setup.lnk'))
$l.TargetPath = Join-Path $Bin 'nominal-setup.exe'
$l.IconLocation = Join-Path $Dir 'nominal.ico'
$l.Save()

# --- Extras for those who have the tools
# Programs installed just now are not in this process's PATH yet
$env:Path += ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ';' + [Environment]::GetEnvironmentVariable('Path', 'Machine')
if ((Have npm) -and -not (Have rea)) { Write-Host '  installing REA (reverse engineering)'; cmd /c 'npm install -g rea-agents@6.10.1 >nul 2>&1' }
if ((Have uv) -and -not (Have vibe)) { Write-Host '  installing Mistral Vibe'; cmd /c 'uv tool install mistral-vibe >nul 2>&1' }
if ((Have claude) -and (Test-Path (Join-Path $Bin 'source'))) {
  $repo = [IO.File]::ReadAllText((Join-Path $Bin 'source')).Trim()
  Write-Host '  Claude Code plugin'
  cmd /c "claude plugin marketplace add `"$repo`" >nul 2>&1 & claude plugin marketplace update nominal >nul 2>&1 & claude plugin install nominal@nominal --scope user >nul 2>&1 & claude plugin update nominal@nominal >nul 2>&1"
}
if ((Have agy) -and (Test-Path (Join-Path $Bin 'source'))) {
  $plugin = Join-Path ([IO.File]::ReadAllText((Join-Path $Bin 'source')).Trim()) 'claude-plugin'
  Write-Host '  Antigravity plugin'
  cmd /c "agy plugin install `"$plugin`" >nul 2>&1"
}
exit 0
