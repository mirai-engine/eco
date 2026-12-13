# Optional Windows desktop runtime. The release build also uses the matching import libraries.
[CmdletBinding()]
param([string] $SdkDirectory)

$ErrorActionPreference = 'Stop'
$Build = 'autobuild-2026-12-13-12-49'
$Name = 'ffmpeg-n8.1.4-18-g22b33bc196-win64-lgpl-shared-8.1'
$Sha256 = '592f2e69cfe0ba612b2f2335cb6dbc01b08894271ad71fcef000d44d088e8786'
$Base = "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/$Build"
$Temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = New-Item -ItemType Directory -Path $Temp
try {
    $Zip = Join-Path $Temp 'ffmpeg.zip'
    Invoke-WebRequest "$Base/$Name.zip" -OutFile $Zip -UseBasicParsing
    if ((Get-FileHash $Zip -Algorithm SHA256).Hash -ne $Sha256) { throw 'Unexpected FFmpeg digest' }
    Expand-Archive -LiteralPath $Zip -DestinationPath $Temp
    $Root = Join-Path $Temp $Name
    if ($SdkDirectory) {
        Move-Item -LiteralPath $Root -Destination $SdkDirectory
    } else {
        foreach ($Dll in 'avcodec-62.dll', 'avutil-60.dll', 'swresample-6.dll', 'swscale-9.dll') {
            Copy-Item "$Root/bin/$Dll" $PSScriptRoot
        }
        Copy-Item "$Root/LICENSE.txt" "$PSScriptRoot/FFmpeg-LICENSE.txt"
    }
} finally {
    Remove-Item -LiteralPath $Temp -Recurse -Force
}
