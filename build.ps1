#Requires -Version 5.1
<#
.SYNOPSIS
    Build LLM Wiki for Windows: npm install -> tauri build -> rename -> sign.

.DESCRIPTION
    One-command release build. Steps:
      [1/5] Resolve environment (proxy, protoc, optional cargo mirror)
      [2/5] npm install
      [3/5] tauri build (msi + nsis)
      [4/5] Rename artifacts (drop the version suffix)
      [5/5] Self-sign msi and setup.exe

    The proxy is auto-detected: the Windows system proxy is tried first, then
    the usual local ports (7890, 7897). Cargo's own downloader does not read the
    Windows proxy, so HTTP_PROXY/HTTPS_PROXY are exported for the build.

.PARAMETER Proxy
    Explicit proxy URL (e.g. http://127.0.0.1:7890). Skips auto-detection.

.PARAMETER NoProxy
    Do not use any proxy even if one is reachable.

.PARAMETER CargoMirror
    crates.io mirror used for this build only, then reverted. Pass an empty
    string to use the default registry. Default: https://rsproxy.cn

.PARAMETER SkipSign
    Skip the self-signing step.

.PARAMETER SkipInstall
    Skip `npm install` (use the existing node_modules).

.EXAMPLE
    .\build.ps1
    .\build.ps1 -Proxy http://127.0.0.1:7890
    .\build.ps1 -CargoMirror "" -SkipSign
#>
[CmdletBinding()]
param(
    [string]$Proxy = "",
    [switch]$NoProxy,
    [string]$CargoMirror = "https://rsproxy.cn",
    [switch]$SkipSign,
    [switch]$SkipInstall
)

$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$overall = [System.Diagnostics.Stopwatch]::StartNew()

function Write-Step([string]$Text) {
    Write-Host "`n$Text" -ForegroundColor Cyan
}

function Invoke-Checked([string]$Label, [scriptblock]$Command) {
    & $Command
    if ($LASTEXITCODE -ne 0) {
        throw "$Label failed with exit code $LASTEXITCODE"
    }
}

# ---------------------------------------------------------------------------
# [1/5] Environment
# ---------------------------------------------------------------------------
Write-Step "[1/5] environment"

# Proxy: system proxy first, then common local ports.
function Resolve-Proxy {
    $candidates = @()
    try {
        $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        if ($settings.ProxyEnable -eq 1 -and $settings.ProxyServer) {
            $server = $settings.ProxyServer
            if ($server -match '=') {
                # e.g. "http=127.0.0.1:7890;https=127.0.0.1:7890"
                $httpPart = ($server -split ';' | Where-Object { $_ -match '^(http|https)=' } | Select-Object -First 1)
                if ($httpPart) { $server = ($httpPart -split '=', 2)[1] }
            }
            $candidates += "http://$server"
        }
    } catch {
        # Registry unavailable: fall through to the well-known ports.
    }
    $candidates += @("http://127.0.0.1:7890", "http://127.0.0.1:7897")

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if ($candidate -notmatch '^https?://([^:/]+):(\d+)') { continue }
        $hostName = $Matches[1]
        $port = [int]$Matches[2]
        $reachable = Test-NetConnection $hostName -Port $port -InformationLevel Quiet -WarningAction SilentlyContinue
        if ($reachable) { return $candidate }
    }
    return $null
}

if ($NoProxy) {
    Write-Host "  proxy: disabled (-NoProxy)"
} elseif ($Proxy) {
    $env:HTTP_PROXY = $Proxy
    $env:HTTPS_PROXY = $Proxy
    Write-Host "  proxy: $Proxy (explicit)"
} else {
    $detected = Resolve-Proxy
    if ($detected) {
        $env:HTTP_PROXY = $detected
        $env:HTTPS_PROXY = $detected
        Write-Host "  proxy: $detected (detected)"
    } else {
        Write-Host "  proxy: none reachable, connecting directly"
    }
}

# protoc: required by lance-encoding's build script.
$protoc = $env:PROTOC
if (-not $protoc -or -not (Test-Path $protoc)) {
    $fromPath = (Get-Command protoc -ErrorAction SilentlyContinue).Source
    if ($fromPath) {
        $protoc = $fromPath
    } else {
        $candidate = Join-Path $env:USERPROFILE ".local\protoc\bin\protoc.exe"
        if (Test-Path $candidate) { $protoc = $candidate }
    }
}
if ($protoc) {
    $env:PROTOC = $protoc
    Write-Host "  protoc: $protoc"
} else {
    throw "protoc not found. Install it and set PROTOC, or drop it at $env:USERPROFILE\.local\protoc\bin\protoc.exe"
}

# Cargo toolchain must be on PATH for `tauri build`.
$cargoBin = Join-Path $env:USERPROFILE ".cargo\bin"
if ((Test-Path $cargoBin) -and ($env:PATH -notlike "*$cargoBin*")) {
    $env:PATH = "$cargoBin;$env:PATH"
    Write-Host "  cargo: added $cargoBin to PATH"
}

$cargoConfig = Join-Path $root "src-tauri\.cargo\config.toml"
$cargoConfigBackup = $null
if ($CargoMirror) {
    if (-not (Test-Path $cargoConfig)) {
        throw "Missing $cargoConfig (expected the rust-lld linker config)"
    }
    # Keep the original bytes: restoring through Set-Content would add a BOM.
    $cargoConfigBackup = [System.IO.File]::ReadAllBytes($cargoConfig)
    $mirrorConfig = @"

# Added by build.ps1 for this build only.
[source.crates-io]
replace-with = "build-mirror"

[source.build-mirror]
registry = "sparse+$CargoMirror/index/"
"@
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText($cargoConfig, $mirrorConfig, $utf8NoBom)
    Write-Host "  cargo registry: $CargoMirror (temporary)"
} else {
    Write-Host "  cargo registry: default"
}

try {
    # -----------------------------------------------------------------------
    # [2/5] npm install
    # -----------------------------------------------------------------------
    if ($SkipInstall) {
        Write-Step "[2/5] npm install (skipped)"
    } else {
        Write-Step "[2/5] npm install"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Push-Location $root
        try {
            Invoke-Checked "npm install" { npm install --no-audit --no-fund }
        } finally {
            Pop-Location
        }
        $sw.Stop()
        Write-Host "  -> done in $($sw.Elapsed.TotalSeconds.ToString('0.0'))s"
    }

    # -----------------------------------------------------------------------
    # [3/5] tauri build
    # -----------------------------------------------------------------------
    Write-Step "[3/5] tauri build"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Push-Location $root
    try {
        Invoke-Checked "tauri build" { npm run tauri build }
    } finally {
        Pop-Location
    }
    $sw.Stop()
    Write-Host "  -> done in $($sw.Elapsed.TotalSeconds.ToString('0.0'))s"

    # -----------------------------------------------------------------------
    # [4/5] rename artifacts (drop the version suffix)
    # -----------------------------------------------------------------------
    Write-Step "[4/5] rename artifacts (remove version)"
    $bundleDir = Join-Path $root "src-tauri\target\release\bundle"
    $version = (Get-Content (Join-Path $root "src-tauri\tauri.conf.json") -Raw | ConvertFrom-Json).version
    $suffix = "_$([regex]::Escape($version))"
    Get-ChildItem -Path $bundleDir -Recurse -File | Where-Object { $_.Name -match $suffix } | ForEach-Object {
        $newName = $_.Name -replace $suffix, ""
        $newPath = Join-Path $_.Directory.FullName $newName
        if (Test-Path $newPath) { Remove-Item $newPath -Force }
        Rename-Item -Path $_.FullName -NewName $newName
        Write-Host "  $($_.Name)  ->  $newName"
    }

    # -----------------------------------------------------------------------
    # [5/5] sign msi & setup.exe
    # -----------------------------------------------------------------------
    if ($SkipSign) {
        Write-Step "[5/5] sign (skipped)"
    } else {
        Write-Step "[5/5] sign msi & setup.exe"
        $certSubject = "CN=LLM Wiki Internal CA, O=LLMWiki, C=CN"
        $certFriendlyName = "LLM Wiki Code Signing"
        $certPassword = "LLMWiki2024"
        $certValidityYears = 3

        $msiDir = Join-Path $bundleDir "msi"
        $nsisDir = Join-Path $bundleDir "nsis"
        $pfxPath = Join-Path $msiDir "llm-wiki-cs.pfx"
        $cerPath = Join-Path $msiDir "llm-wiki-cs.cer"

        $cert = Get-ChildItem "Cert:\CurrentUser\My" -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -eq $certSubject } |
            Select-Object -First 1
        if ($cert) {
            Write-Host "  [cert] Reusing existing cert: $($cert.Thumbprint)"
        } else {
            Write-Host "  [cert] Generating new self-signed certificate..."
            $cert = New-SelfSignedCertificate `
                -Type CodeSigningCert `
                -Subject $certSubject `
                -KeyUsage DigitalSignature `
                -FriendlyName $certFriendlyName `
                -CertStoreLocation "Cert:\CurrentUser\My" `
                -HashAlgorithm SHA256 `
                -NotAfter (Get-Date).AddYears($certValidityYears)
            Write-Host "  [cert] Certificate generated: $($cert.Thumbprint)"
        }

        $securePwd = ConvertTo-SecureString -String $certPassword -Force -AsPlainText
        Export-PfxCertificate -Cert $cert -FilePath $pfxPath -Password $securePwd -Force | Out-Null
        Export-Certificate -Cert $cert -FilePath $cerPath -Force | Out-Null
        Write-Host "  [cert] PFX -> $pfxPath"
        Write-Host "  [cert] CER -> $cerPath"

        $signtool = @("$env:WindowsSdkVerBinPath\x64\signtool.exe") |
            Where-Object { $_ -and (Test-Path $_) } |
            Select-Object -First 1
        if (-not $signtool) {
            $sdkRoot = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots"
            if (Test-Path $sdkRoot) {
                $kitsRoot = (Get-ItemProperty $sdkRoot).KitsRoot10
                if ($kitsRoot) {
                    $signtool = Get-ChildItem "$kitsRoot\bin\*\x64\signtool.exe" -ErrorAction SilentlyContinue |
                        Sort-Object FullName -Descending |
                        Select-Object -First 1 -ExpandProperty FullName
                }
            }
        }

        if (-not $signtool) {
            Write-Warning "  [sign] signtool.exe not found, skipping signing. Install the Windows SDK."
        } else {
            Write-Host "  [sign] signtool: $signtool"
            $targets = @(
                (Get-ChildItem "$msiDir\*.msi" -ErrorAction SilentlyContinue | Select-Object -First 1),
                (Get-ChildItem "$nsisDir\*.exe" -ErrorAction SilentlyContinue | Select-Object -First 1)
            ) | Where-Object { $_ }
            foreach ($target in $targets) {
                Write-Host "  [sign] Signing $($target.Name)"
                & $signtool sign /f $pfxPath /p $certPassword /fd SHA256 $target.FullName
                if ($LASTEXITCODE -ne 0) {
                    Write-Warning "  [sign] $($target.Name) signing failed (exit $LASTEXITCODE)"
                }
            }
        }
    }

    $overall.Stop()
    Write-Host ""
    Write-Host "============================================" -ForegroundColor Green
    Write-Host "  Build complete in $($overall.Elapsed.TotalSeconds.ToString('0.0'))s" -ForegroundColor Green
    Write-Host "============================================" -ForegroundColor Green
    Write-Host "  msi: $(Join-Path $bundleDir 'msi')"
    Write-Host "  exe: $(Join-Path $bundleDir 'nsis')"
    Write-Host ""
} finally {
    if ($null -ne $cargoConfigBackup) {
        [System.IO.File]::WriteAllBytes($cargoConfig, $cargoConfigBackup)
        Write-Host "  cargo registry: restored"
    }
}
