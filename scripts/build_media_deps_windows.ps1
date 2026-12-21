<#
.SYNOPSIS
  Builds libudfread + libbluray for Windows/MSVC via meson+ninja, so DonbyKernelC's
  Blu-ray/DVD disc-scanning code (dk_ffi_disc.c / dk_ffi_disc_dvd.c) has something to
  link against on Windows.

.DESCRIPTION
  Mirrors the existing macOS x86_64 CI step in .github/workflows/build-dmg.yml
  ("Install FFmpeg, libass, libbluray, libudfread & Rust toolchain"), adapted for
  MSVC. The one real gap versus the upstream build recipe -- MSVC has no `ssize_t`
  typedef, which libudfread's own `_WIN32` branch assumes exists -- is patched into
  the generated `config.h` after `meson setup`, before `meson compile`. Full
  background and the manual verification this was derived from:
  docs/agent/local/SPIKE4_BLURAY_DVD_WINDOWS_NOTES.md.

  Must run inside an MSVC x64 developer environment (cl.exe / link.exe on PATH),
  e.g. via the `ilammy/msvc-dev-cmd` GitHub Action in CI, or after calling
  `vcvarsall.bat x64` locally. This script does not set up MSVC itself.

.PARAMETER DepsPrefix
  Install prefix for the built libraries/headers. Defaults to
  "$env:RUNNER_TEMP\donby-deps-windows" so it works unmodified inside GitHub Actions
  (RUNNER_TEMP is always set there); pass an explicit path for local runs.

.EXAMPLE
  # Local run, after calling vcvarsall.bat x64 in the same shell:
  pwsh -File scripts\build_media_deps_windows.ps1 -DepsPrefix C:\build\ci_deps_test
#>
param(
    [string]$DepsPrefix = "$(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP })\donby-deps-windows",
    [string]$UdfreadVersion = "1.2.0",
    [string]$BlurayVersion = "1.5.0"
)

$ErrorActionPreference = "Stop"

function Invoke-Checked($exe, $argList) {
    & $exe @argList
    if ($LASTEXITCODE -ne 0) {
        throw "$exe $($argList -join ' ') failed with exit code $LASTEXITCODE"
    }
}

if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    throw "cl.exe not found on PATH -- run this inside an MSVC x64 developer environment (vcvarsall.bat x64 / ilammy/msvc-dev-cmd) first."
}

# pip --user installs meson.exe/ninja.exe into Python's per-user Scripts dir,
# which is NOT on PATH by default on GitHub-hosted Windows runners (pip prints
# a "not on PATH" warning when this happens) -- Get-Command would then still
# fail for the rest of this script even though the install itself succeeded.
# Resolve that directory via sysconfig (works regardless of Python version/
# install location) and prepend it to PATH in-process before the first use.
$PyUserScripts = (python -c "import sysconfig; print(sysconfig.get_path('scripts', 'nt_user'))").Trim()
if ($PyUserScripts -and (Test-Path $PyUserScripts) -and ($env:Path -notlike "*$PyUserScripts*")) {
    $env:Path = "$PyUserScripts;$env:Path"
}

foreach ($tool in @("meson", "ninja")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Host "==> $tool not found, installing via pip --user..."
        Invoke-Checked "python" @("-m", "pip", "install", "--user", "--quiet", $tool)
        if ($PyUserScripts -and (Test-Path $PyUserScripts) -and ($env:Path -notlike "*$PyUserScripts*")) {
            $env:Path = "$PyUserScripts;$env:Path"
        }
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool still not found on PATH after pip --user install (looked in: $PyUserScripts)"
        }
    }
}

Write-Host "==> Deps prefix: $DepsPrefix"
New-Item -ItemType Directory -Force -Path $DepsPrefix | Out-Null
$SrcWork = Join-Path $env:TEMP "donby-videolan-src-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Force -Path $SrcWork | Out-Null

try {
    # ---- libudfread ----
    Write-Host "==> Fetching libudfread $UdfreadVersion..."
    $UdfreadTarball = Join-Path $SrcWork "libudfread.tar.gz"
    Invoke-WebRequest -Uri "https://code.videolan.org/videolan/libudfread/-/archive/$UdfreadVersion/libudfread-$UdfreadVersion.tar.gz" -OutFile $UdfreadTarball
    tar -xzf $UdfreadTarball -C $SrcWork
    $UdfreadSrc = Join-Path $SrcWork "libudfread-$UdfreadVersion"
    $UdfreadBuild = Join-Path $UdfreadSrc "build"

    Write-Host "==> meson setup libudfread..."
    Invoke-Checked "meson" @("setup", $UdfreadBuild, $UdfreadSrc, "--prefix=$DepsPrefix", "--libdir=lib", "--buildtype=release", "-Ddefault_library=shared")

    # MSVC has no ssize_t typedef; libudfread's _WIN32 branch (default_blockinput.c,
    # the public udfread.h header) assumes one exists. See SPIKE4 notes, "Root cause
    # of the only real compile failure".
    $ConfigH = Join-Path $UdfreadBuild "config.h"
    if (-not (Test-Path $ConfigH)) { throw "expected $ConfigH after meson setup, not found" }
    $sentinel = "_SSIZE_T_DEFINED"
    $existing = Get-Content -Raw $ConfigH
    if ($existing -notmatch [regex]::Escape($sentinel)) {
        Add-Content -Path $ConfigH -Value "`n#if defined(_MSC_VER) && !defined(_SSIZE_T_DEFINED)`n#include <basetsd.h>`ntypedef SSIZE_T ssize_t;`n#define _SSIZE_T_DEFINED`n#endif`n"
        Write-Host "==> Patched $ConfigH with the MSVC ssize_t shim"
    } else {
        Write-Host "==> $ConfigH already has the ssize_t shim, skipping patch"
    }

    Write-Host "==> building + installing libudfread..."
    Invoke-Checked "meson" @("compile", "-C", $UdfreadBuild)
    Invoke-Checked "meson" @("install", "-C", $UdfreadBuild)

    # ---- libbluray (embed_udfread=false; falls back to its own bundled copy if no
    # pkg-config.exe is on PATH to find the libudfread we just installed -- harmless,
    # see SPIKE4 notes "libbluray: didn't even need the patch, via meson subproject
    # fallback". Either way the headers/.lib this script verifies below get produced.) ----
    Write-Host "==> Fetching libbluray $BlurayVersion..."
    $BlurayTarball = Join-Path $SrcWork "libbluray.tar.xz"
    Invoke-WebRequest -Uri "https://download.videolan.org/pub/videolan/libbluray/$BlurayVersion/libbluray-$BlurayVersion.tar.xz" -OutFile $BlurayTarball
    tar -xf $BlurayTarball -C $SrcWork
    $BlurayDir = Join-Path $SrcWork "libbluray-$BlurayVersion"
    $BlurayBuild = Join-Path $BlurayDir "build"

    Write-Host "==> meson setup libbluray..."
    Invoke-Checked "meson" @("setup", $BlurayBuild, $BlurayDir, "--prefix=$DepsPrefix", "--libdir=lib", "--buildtype=release", `
        "-Ddefault_library=shared", "-Denable_tools=false", "-Denable_examples=false", "-Denable_docs=false", `
        "-Dbdj_jar=disabled", "-Dembed_udfread=false", "-Dfreetype=disabled", "-Dfontconfig=disabled", "-Dlibxml2=disabled")

    Write-Host "==> building + installing libbluray..."
    Invoke-Checked "meson" @("compile", "-C", $BlurayBuild)
    Invoke-Checked "meson" @("install", "-C", $BlurayBuild)

    # ---- verify, same shape as build-dmg.yml's check_x86_deps() ----
    $missing = @()
    foreach ($h in @("libbluray\bluray.h", "udfread\udfread.h")) {
        $p = Join-Path $DepsPrefix "include\$h"
        if (-not (Test-Path $p)) { $missing += $p }
    }
    foreach ($l in @("bluray.lib", "udfread.lib")) {
        $p = Join-Path $DepsPrefix "lib\$l"
        if (-not (Test-Path $p)) { $missing += $p }
    }
    if ($missing.Count -gt 0) {
        throw "missing expected output(s) after build:`n$($missing -join "`n")"
    }

    Write-Host "==> libudfread $UdfreadVersion + libbluray $BlurayVersion installed OK to $DepsPrefix"
    if ($env:GITHUB_ENV) {
        Add-Content -Path $env:GITHUB_ENV -Value "DONBY_MEDIA_DEPS_WINDOWS=$DepsPrefix"
    }
}
finally {
    Remove-Item -Recurse -Force $SrcWork -ErrorAction SilentlyContinue
}
