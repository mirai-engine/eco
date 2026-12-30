# The FFmpeg that Eco for Windows is built against and ships with, checked by its digest.
# FFmpeg-Builds deletes a daily build after two weeks and keeps the last one of each month for two years.
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $Directory)

$ErrorActionPreference = 'Stop'
$Build = 'autobuild-2026-12-30-12-43'
$Name = 'ffmpeg-n8.1.4-54-gc9f829d653-win64-lgpl-shared-8.1'
$Sha256 = '49bb8e697667f0373ece75c10996d8ee6702017eda3c00d30167641a59c8efcc'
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
