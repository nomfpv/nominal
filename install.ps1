# Installs the newest nominal release for you alone, without administrator rights:
#   irm https://raw.githubusercontent.com/nomfpv/nominal/main/install.ps1 | iex
# It downloads the programs, checks their checksum and lets `nominal install` put them in your
# profile. From then on `nominal update` takes the next release by itself.
# Run by iex in your own PowerShell: no exit, which would close it, and nothing left behind.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'  # the progress bar of PowerShell 5 makes downloads slow
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $from = 'https://github.com/nomfpv/nominal/releases/latest/download'
    $file = 'nominal-windows-x86_64.zip'
    if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw "nominal: there is no ready-made nominal for $env:PROCESSOR_ARCHITECTURE" }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("nominal-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $sums = (Invoke-WebRequest -UseBasicParsing "$from/sha256sums.txt").Content
        if ($sums -is [byte[]]) { $sums = [Text.Encoding]::UTF8.GetString($sums) }
        $line = $sums -split "`n" | Where-Object { $_ -match "^([0-9a-f]{64}) [ *]$([regex]::Escape($file))\s*$" } | Select-Object -First 1
        if (-not $line) { throw "nominal: the newest release has no $file" }
        $sum = $line.Substring(0, 64)

        Write-Host "Downloading $file"
        $zip = Join-Path $tmp $file
        Invoke-WebRequest -UseBasicParsing "$from/$file" -OutFile $zip
        if ((Get-FileHash -Algorithm SHA256 $zip).Hash -ne $sum.ToUpper()) {
            throw 'nominal: the download has the wrong checksum, so nothing was installed'
        }

        Expand-Archive -Path $zip -DestinationPath $tmp
        & (Join-Path $tmp 'nominal\nominal.exe') install
        if ($LASTEXITCODE -ne 0) { throw 'nominal: the installation did not finish' }
    } finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}
