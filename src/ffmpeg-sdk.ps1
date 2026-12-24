# The FFmpeg that Eco for Windows is built against and ships with, checked by its digest.
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $Directory)

$ErrorActionPreference = 'Stop'
$Build = 'autobuild-2026-12-13-12-49'
$Name = 'ffmpeg-n8.1.4-18-g22b33bc196-win64-lgpl-shared-8.1'
$Sha256 = '592f2e69cfe0ba612b2f2335cb6dbc01b08894271ad71fcef000d44d088e8786'
$Temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = New-Item -ItemType Directory -Path $Temp
try {
    $Zip = Join-Path $Temp 'ffmpeg.zip'
    Invoke-WebRequest "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/$Build/$Name.zip" -OutFile $Zip -UseBasicParsing
    if ((Get-FileHash $Zip -Algorithm SHA256).Hash -ne $Sha256) { throw 'Unexpected FFmpeg digest' }
    Expand-Archive -LiteralPath $Zip -DestinationPath $Temp
    Move-Item -LiteralPath (Join-Path $Temp $Name) -Destination $Directory
} finally {
    Remove-Item -LiteralPath $Temp -Recurse -Force
}
