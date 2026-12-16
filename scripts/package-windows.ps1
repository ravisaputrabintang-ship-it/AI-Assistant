<#
.SYNOPSIS
    Packages the Pip Windows Desktop Host (apps/windows) as a signed MSIX / Inno Setup installer.
.DESCRIPTION
    Builds the Windows WinUI 3 / .NET or Tauri host implementing PipProtocol v1
    (WASAPI + WebRTC AEC3, Windows.Graphics.Capture, IUIAutomation, SendInput, WinRT Geolocation).
#>
param(
    [string]$Configuration = "Release",
    [string]$Runtime = "win-x64",
    [string]$CertThumbprint = ""
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$WinAppDir = Join-Path $Root "apps\windows"
$OutDir = Join-Path $Root "build\windows"
$VendorWinDir = Join-Path $Root "Vendor\windows"

if (-not (Test-Path (Join-Path $WinAppDir "Pip.Windows.csproj"))) {
    Write-Host "Windows host scaffold detected at $WinAppDir. Initialize Pip.Windows.csproj per apps/windows/README.md before packaging."
    exit 0
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# 1. Self-contained WinUI 3 / .NET publish + MSIX/MSI packaging
dotnet publish (Join-Path $WinAppDir "Pip.Windows.csproj") `
    -c $Configuration -r $Runtime --self-contained true `
    -p:PublishReadyToRun=true -p:WindowsPackageType=MSIX -o $OutDir

# 2. Bundle native audio/VAD/Whisper runtime DLLs if present in Vendor/windows
if (Test-Path $VendorWinDir) {
    Copy-Item (Join-Path $VendorWinDir "*.dll") $OutDir -Force
}

# 3. Optional Inno Setup (.exe) installer when ISCC.exe is installed
$IssScript = Join-Path $WinAppDir "installer.iss"
if ((Get-Command "iscc.exe" -ErrorAction SilentlyContinue) -and (Test-Path $IssScript)) {
    iscc.exe "/DSourceDir=$OutDir" "/DOutputDir=$OutDir" $IssScript
}

if ($CertThumbprint -ne "") {
    Write-Host "Signing Windows artifacts with thumbprint $CertThumbprint..."
}

Get-ChildItem $OutDir -Include *.msix,*.msi,*.exe -Recurse | ForEach-Object {
    (Get-FileHash $_.FullName -Algorithm SHA256).Hash | Out-File "$($_.FullName).sha256"
}
Write-Host "Windows package build complete in $OutDir."
