<#
.SYNOPSIS
  Builds libass (DirectWrite + GDI font providers) for Windows/MSVC via
  meson+ninja, so DonbyKernelC's subtitle rendering code can link against it
  on Windows.

.DESCRIPTION
  Formalizes the manual verification in
  docs/agent/local/SPIKE5_LIBASS_WINDOWS_NOTES.md into a repeatable script,
  mirroring scripts/build_media_deps_windows.ps1's shape (same pip --user
  PATH-resolution handling, same Invoke-Checked helper, same
  $DepsPrefix/$env:RUNNER_TEMP default so both scripts can share one CI
  cache root).

  libass's own meson.build calls dependency('freetype2'), dependency('fribidi'),
  dependency('harfbuzz'), etc. with NO `fallback:` argument, and the upstream
  release tarball ships no subprojects/*.wrap files -- so `--wrap-mode=forcefallback`
  alone does nothing (there is no fallback subproject declared to force), and
  meson falls through to pkg-config/cmake system lookup, which fails on a bare
  MSVC runner. This script fixes that by writing pinned subprojects/*.wrap
  files (fetched from WrapDB) into the extracted source tree before `meson
  setup`, so freetype/fribidi/harfbuzz/libpng/zlib are really built as wrap
  subprojects. This requires network access, same as the existing
  libbluray/libudfread build.

  Unlike build_media_deps_windows.ps1, libass's dependency archives are NOT
  all installed by `meson install` -- only the public libass.a + headers
  are. The private subproject static libs (freetype/fribidi/harfbuzz/
  libpng/zlib) are collected by filename out of the build tree into
  <DepsPrefix>\lib\libass-deps\ for any consumer (e.g. the link+run smoke
  test in windows-libass-smoke.yml) that needs to link the full static
  dependency chain.

  Must run inside an MSVC x64 developer environment (cl.exe / link.exe on
  PATH), e.g. via the `ilammy/msvc-dev-cmd` GitHub Action in CI, or after
  calling `vcvarsall.bat x64` locally. This script does not set up MSVC
  itself.

.PARAMETER DepsPrefix
  Install prefix for libass's public lib + headers. Defaults to
  "$env:RUNNER_TEMP\donby-deps-windows" (same default as
  build_media_deps_windows.ps1) so it works unmodified inside GitHub
  Actions; pass an explicit path for local runs.

.EXAMPLE
  # Local run, after calling vcvarsall.bat x64 in the same shell:
  pwsh -File scripts\build_libass_windows.ps1 -DepsPrefix C:\build\ci_deps_test
#>
param(
    [string]$DepsPrefix = "$(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP })\donby-deps-windows",
    [string]$LibassVersion = "0.17.5"
)

# Pinned WrapDB wrap-db versions for the subproject dependencies libass's
# meson.build declares via plain dependency(...) calls with no `fallback:`
# (freetype2/fribidi/harfbuzz/libpng/zlib). Fetched from
# https://wrapdb.mesonbuild.com/v2/<name>_<version>/<name>.wrap and written
# into <libass-src>/subprojects/ before `meson setup` so --wrap-mode=forcefallback
# has a real subproject to fall back to instead of silently no-op'ing.
$WrapDbVersions = [ordered]@{
    "freetype2" = "2.15.0-1"
    "fribidi"   = "1.0.18-1"
    "harfbuzz"  = "13.0.1-1"
    "libpng"    = "1.6.59-1"
    "zlib"      = "1.4-1"
}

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

# Same PATH gap as build_media_deps_windows.ps1 (pip --user meson/ninja not on
# PATH on GitHub-hosted Windows runners) -- resolve it the same way.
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
$DepsLibDir = Join-Path $DepsPrefix "lib\libass-deps"
New-Item -ItemType Directory -Force -Path $DepsLibDir | Out-Null

$SrcWork = Join-Path $env:TEMP "donby-libass-src-$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-Item -ItemType Directory -Force -Path $SrcWork | Out-Null

try {
    Write-Host "==> Fetching libass $LibassVersion..."
    $Tarball = Join-Path $SrcWork "libass.tar.gz"
    Invoke-WebRequest -Uri "https://github.com/libass/libass/archive/refs/tags/$LibassVersion.tar.gz" -OutFile $Tarball
    tar -xzf $Tarball -C $SrcWork
    $Src = Join-Path $SrcWork "libass-$LibassVersion"
    $Build = Join-Path $Src "builddir"

    # Provision the wrap subprojects libass needs (see $WrapDbVersions above)
    # -- the upstream tarball has no subprojects/ dir and libass's
    # dependency() calls have no `fallback:`, so without this,
    # --wrap-mode=forcefallback has nothing to force and meson falls through
    # to a system pkg-config/cmake lookup that doesn't exist on a bare MSVC
    # runner.
    Write-Host "==> provisioning wrap subprojects (freetype2/fribidi/harfbuzz/libpng/zlib) from WrapDB..."
    $SubprojectsDir = Join-Path $Src "subprojects"
    New-Item -ItemType Directory -Force -Path $SubprojectsDir | Out-Null
    foreach ($depName in $WrapDbVersions.Keys) {
        $depVersion = $WrapDbVersions[$depName]
        $wrapUrl = "https://wrapdb.mesonbuild.com/v2/${depName}_${depVersion}/${depName}.wrap"
        $wrapDest = Join-Path $SubprojectsDir "$depName.wrap"
        Write-Host "    fetching $depName $depVersion.wrap <- $wrapUrl"
        Invoke-WebRequest -Uri $wrapUrl -OutFile $wrapDest
    }

    # Matches docs/agent/local/SPIKE5_LIBASS_WINDOWS_NOTES.md's verified
    # command exactly, plus --prefix/-Ddefault_library=static so `meson
    # install` produces a usable, path-stable output for this script's
    # callers (the spike's artifacts were already static .a files; this
    # pins that explicitly instead of relying on an implicit default).
    Write-Host "==> meson setup libass (DirectWrite + GDI font providers)..."
    Invoke-Checked "meson" @("setup", $Build, $Src, "--prefix=$DepsPrefix", "--buildtype=release", `
        "--wrap-mode=forcefallback", `
        "-Dtest=disabled", "-Dcompare=disabled", "-Dprofile=disabled", "-Dfuzz=disabled", `
        "-Dcheckasm=disabled", "-Dfontconfig=disabled", "-Dasm=disabled", "-Ddefault_library=static")

    Write-Host "==> building libass..."
    Invoke-Checked "meson" @("compile", "-C", $Build)

    Write-Host "==> installing libass public lib + headers to $DepsPrefix..."
    Invoke-Checked "meson" @("install", "-C", $Build)

    # The subproject dependency archives (freetype/fribidi/harfbuzz/libpng/
    # zlib) are private to libass's build and are NOT installed by `meson
    # install`; collect them by filename (not a hardcoded subproject-version
    # path, since meson's wrap-fetched subproject versions can drift
    # independently of our pinned $LibassVersion) from the build tree.
    $depNames = @("libfreetype.a", "libfribidi.a", "libharfbuzz.a", "libharfbuzz-subset.a", "libpng16.a", "libz.a")
    foreach ($name in $depNames) {
        $found = Get-ChildItem -Path $Build -Recurse -Filter $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) {
            throw "expected subproject archive '$name' not found anywhere under $Build -- libass's subproject layout may have changed"
        }
        Copy-Item -Path $found.FullName -Destination (Join-Path $DepsLibDir $name) -Force
        Write-Host "    collected $name <- $($found.FullName)"
    }

    # ---- verify, same shape as build_media_deps_windows.ps1 ----
    $missing = @()
    $headerPath = Join-Path $DepsPrefix "include\ass\ass.h"
    if (-not (Test-Path $headerPath)) { $missing += $headerPath }
    $libassLib = Get-ChildItem -Path (Join-Path $DepsPrefix "lib") -Filter "libass.a" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $libassLib) { $missing += (Join-Path $DepsPrefix "lib\libass.a") }
    foreach ($name in $depNames) {
        $p = Join-Path $DepsLibDir $name
        if (-not (Test-Path $p)) { $missing += $p }
    }
    if ($missing.Count -gt 0) {
        throw "missing expected output(s) after build:`n$($missing -join "`n")"
    }

    Write-Host "==> libass $LibassVersion installed OK to $DepsPrefix (deps collected to $DepsLibDir)"
    if ($env:GITHUB_ENV) {
        Add-Content -Path $env:GITHUB_ENV -Value "DONBY_LIBASS_DEPS_WINDOWS=$DepsLibDir"
    }
}
finally {
    Remove-Item -Recurse -Force $SrcWork -ErrorAction SilentlyContinue
}
