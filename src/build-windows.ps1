# Run in an x64 Native Tools Command Prompt or Developer PowerShell for Visual Studio.
[CmdletBinding()]
param([switch]$Test, [switch]$Desktop, [switch]$Viewer, [switch]$Tray)

$ErrorActionPreference = 'Stop'
function Invoke-Checked([string] $Program, [string[]] $Arguments) {
    # The exit code decides; Windows PowerShell turns redirected stderr lines into errors.
    $ErrorActionPreference = 'Continue'
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program exited with $LASTEXITCODE" }
}

function Get-Dependency([string] $Name, [string] $Url, [string] $Revision) {
    $Directory = ".eco-deps/$Name"
    if (!(Test-Path "$Directory/.git")) {
        Invoke-Checked git @('init', '-q', $Directory)
    }
    $Present = & git -C $Directory rev-parse -q --verify "$Revision`^{commit}"
    if (!$Present) {
        Invoke-Checked git @('-C', $Directory, 'fetch', '-q', '--depth', '1', $Url, $Revision)
    }
    Invoke-Checked git @('-C', $Directory, 'checkout', '-q', '--detach', $Revision)
}

Push-Location (Join-Path $PSScriptRoot '..')
try {
    if ($env:VSCMD_ARG_TGT_ARCH -and $env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
        throw 'Run this build in an x64 Visual Studio developer shell.'
    }
    $null = New-Item -ItemType Directory -Force -Path '.eco-deps', '.eco-deps/windows_amd64', 'bin'
    # FFmpeg is a separate download: see desktop_media.h.
    $DelayMedia = @('delayimp.lib', '/DELAYLOAD:avcodec-62.dll', '/DELAYLOAD:avutil-60.dll', '/DELAYLOAD:swscale-9.dll')
    if ($Desktop -or $Viewer) {
        # stb image headers; build.sh pins the same revision.
        Get-Dependency stb 'https://github.com/nothings/stb.git' '6b5799bae8a1fe3792691ef4b72ae26434c3e799'
    }
    if ($Viewer) {
        Invoke-Checked cl.exe (@('/nologo', '/O2', '/MD', '/std:c11', '/D_CRT_SECURE_NO_WARNINGS', '/external:I', '.eco-deps/stb',
                                '/external:W0', '/LD', 'src/desktop_viewer.c',
                                '/Fo.eco-deps/windows_amd64/desktop_viewer.obj', '/Febin/eco-viewer.dll',
                                '/link', 'SDL3.lib', 'SDL3_ttf.lib', 'avcodec.lib', 'avutil.lib', 'swscale.lib',
                                '/IMPLIB:.eco-deps/windows_amd64/eco-viewer.lib') + $DelayMedia)
        return
    }
    Get-Dependency blake3 'https://github.com/mirai-engine/odin-blake3.git' 'd937acf940a85fa26b2ec207df51b9bda04f6c20'
    $Objects = @()
    foreach ($Source in @('src/platform_windows_io.c', 'src/platform_windows_fs.c',
                          'src/platform_windows_process.c')) {
        $Stem = [IO.Path]::GetFileNameWithoutExtension($Source)
        $Object = ".eco-deps/windows_amd64/$Stem.obj"
        Invoke-Checked cl.exe @('/nologo', '/O2', '/MT', '/std:c11', '/D_CRT_SECURE_NO_WARNINGS',
                                '/c', $Source, "/Fo$Object")
        $Objects += $Object
    }
    Invoke-Checked lib.exe (@('/nologo', '/out:.eco-deps/eco_platform.lib') + $Objects)
    $Compiler = if ($env:ODIN) { $env:ODIN } else { 'odin' }
    if ($Desktop) {
        foreach ($Name in @('desktop_image', 'desktop_pointer')) {
            $Object = ".eco-deps/windows_amd64/$Name.obj"
            Invoke-Checked cl.exe @('/nologo', '/O2', '/MT', '/std:c11', '/D_CRT_SECURE_NO_WARNINGS',
                                    '/external:I', '.eco-deps/stb', '/external:W0', '/c', "src/$Name.c",
                                    "/Fo$Object")
            $Objects += $Object
        }
        foreach ($Name in @('desktop_encoder', 'desktop_dxgi')) {
            $Object = ".eco-deps/windows_amd64/$Name.obj"
            Invoke-Checked cl.exe @('/nologo', '/O2', '/MT', '/std:c11', '/D_CRT_SECURE_NO_WARNINGS',
                                    '/c', "src/$Name.c", "/Fo$Object")
            $Objects += $Object
        }
        Invoke-Checked lib.exe (@('/nologo', '/out:.eco-deps/eco_desktop.lib') + $Objects)
        $DesktopLinker = '-extra-linker-flags:user32.lib gdi32.lib shcore.lib ws2_32.lib advapi32.lib ' +
                         'bcrypt.lib iphlpapi.lib userenv.lib ole32.lib d3d11.lib dxgi.lib dxguid.lib ' +
                         'avcodec.lib avutil.lib swscale.lib ' + ($DelayMedia -join ' ')
        Invoke-Checked $Compiler @('build', 'src/desktop_helper', '-target:windows_amd64', '-subsystem:windows',
                                   $DesktopLinker, '-o:speed', '-out:bin/eco-desktop.exe')
        return
    }
    $Linker = '-extra-linker-flags:ws2_32.lib dnsapi.lib advapi32.lib bcrypt.lib iphlpapi.lib userenv.lib ole32.lib'
    if ($Tray) {
        $Options = @('src/tray', '-target:windows_amd64', "-collection:deps=$((Get-Location).Path)/.eco-deps",
                     "$Linker SDL3.lib SDL3_ttf.lib")
        if ($Test) {
            Invoke-Checked $Compiler (@('test') + $Options + @('-out:bin/eco-tray-tests.exe'))
        } else {
            Invoke-Checked $Compiler (@('build') + $Options + @('-subsystem:windows', '-o:speed', '-out:bin/eco-tray.exe'))
            # windows_app.py names it Eco.exe: here that is the name of the CLI.
            Invoke-Checked rc.exe @('/nologo', '/fo.eco-deps/windows_amd64/launcher.res', 'src/windows_launcher.rc')
            Invoke-Checked cl.exe @('/nologo', '/O2', '/MT', '/std:c11', '/W4', '/WX', '/D_CRT_SECURE_NO_WARNINGS',
                                    'src/windows_launcher.c', '/Fo.eco-deps/windows_amd64/launcher.obj',
                                    '/Febin/eco-launcher.exe', '/link', '/subsystem:windows',
                                    '.eco-deps/windows_amd64/launcher.res', 'user32.lib')
        }
        return
    }
    $Options = @('src', '-target:windows_amd64', "-collection:deps=$((Get-Location).Path)/.eco-deps", $Linker)
    $Version = $env:ECO_VERSION
    if (!$Version) { $Version = git describe --tags --always --dirty 2>$null }
    if ($Version) { $Options += "-define:ECO_VERSION=$Version" }
    if ($Test) {
        Invoke-Checked $Compiler (@('test') + $Options + @('-out:bin/eco-windows-tests.exe'))
    } else {
        $null = New-Item -ItemType Directory -Force -Path 'bin/eco-agents'
        Copy-Item 'src/agents/*.py' 'bin/eco-agents/'
        Invoke-Checked $Compiler (@('build') + $Options + @('-o:speed', '-out:bin/eco.exe'))
    }
} finally {
    Pop-Location
}
