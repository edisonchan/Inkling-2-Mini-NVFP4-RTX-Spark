# The image inputs' two decoders, built for aarch64-windows and placed beside the server in TF_PREFIX\native\lib.
# The Linux recipe built them in the image's "codecs" stage (scripts/prepare.sh's DOCKERFILE): libjpeg-turbo 3.1.4.1's
# turbojpeg and libwebp 1.6.0's decoder, at the same versions and with the same decoders. Windows has no cmake or nasm
# here, so Zig's own C compiler (zig cc) builds the same sources: an aarch64-windows-gnu DLL is a plain Win32 DLL, and
# the engine loads it by name (turbojpeg.dll, webpdecoder.dll) with GetProcAddress.
# PNG needs nothing: it is built into the engine.
# Usage: scripts/codecs.ps1 [-Rebuild] [-NoDownload]     Env: CODECS_DIR (sources), TF_PREFIX, ZIG
# -NoDownload builds strictly from sources already in CODECS_DIR (menu.ps1's Build (Vision) passes it: the download
# is that track's own step); without it, a missing tarball is fetched from the vendor, as the prepare.ps1 bootstrap does.
param(
    [switch]$Rebuild,
    [switch]$NoDownload
)

Set-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
$ErrorActionPreference = 'Stop'
# One unexpected error reports a line and the way forward instead of a stack dump; Die's exits bypass the trap.
trap {
    [Console]::Error.WriteLine('[codecs] ERROR: ' + $_)
    [Console]::Error.WriteLine('[codecs] at ' + $_.InvocationInfo.PositionMessage)
    [Console]::Error.WriteLine('[codecs] re-run Build (Vision) (it skips sources and DLLs that are already in place); if the build itself fails, check the zig cc line above')
    exit 1
}
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\config.ps1')

$CODECS_DIR = Setting 'CODECS_DIR' (Join-Path $TF_WORK 'codecs')
$LIBJPEG_TURBO_VERSION = '3.1.4.1'
$LIBWEBP_VERSION = '1.6.0'
$turbojpeg = Join-Path $SERVER_LIB 'turbojpeg.dll'
$webpdecoder = Join-Path $SERVER_LIB 'webpdecoder.dll'

if (-not $Rebuild -and (Test-Path -LiteralPath $turbojpeg) -and (Test-Path -LiteralPath $webpdecoder)) {
    Log "Decoders are in place: $SERVER_LIB (turbojpeg.dll $LIBJPEG_TURBO_VERSION, webpdecoder.dll $LIBWEBP_VERSION)"
    exit 0
}

if (-not (Test-Path -LiteralPath $ZIG)) { Die "Zig is not at ZIG=${ZIG}: the decoders build with zig cc" }
New-Item -ItemType Directory -Force -Path $CODECS_DIR, $SERVER_LIB | Out-Null
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
if (-not (Test-Path -LiteralPath $curl)) { $curl = 'curl.exe' }

function Get-Source([string]$Url, [string]$Tar, [string]$Dir, [string]$Marker) {
    if (Test-Path -LiteralPath $Dir) { return }
    if (-not (Test-Path -LiteralPath $Tar)) {
        if ($NoDownload) { Die "$(Split-Path -Leaf $Tar) is not in $(Split-Path -Parent $Tar): run menu.ps1's Download (Vision) first (this build is compile-only)" }
        Log "Downloading $Url"
        if ((Invoke-Native $curl @('-fsSL', '--retry', '3', '-o', $Tar, $Url)) -ne 0) { Die "could not download $Url" }
    }
    Log "Extracting $(Split-Path -Leaf $Tar)"
    if ((Invoke-Native 'tar.exe' @('-xzf', $Tar, '-C', $CODECS_DIR)) -ne 0) { Die "could not extract $Tar (Windows' tar.exe reads it)" }
    if (-not (Test-Path -LiteralPath (Join-Path $Dir $Marker))) { Die "$Tar did not produce $Dir\$Marker" }
}

# libwebp 1.6.0: the decoder is src/dec, src/dsp and src/utils; -DWEBP_DLL exports WebP* (WEBP_EXTERN)
$webp_root = Join-Path $CODECS_DIR "libwebp-$LIBWEBP_VERSION"
Get-Source "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$LIBWEBP_VERSION.tar.gz" `
    (Join-Path $CODECS_DIR "libwebp-$LIBWEBP_VERSION.tar.gz") $webp_root 'src\webp\decode.h'
$webp_sources = @()
foreach ($d in @('dec', 'dsp', 'utils')) {
    $webp_sources += (Get-ChildItem -LiteralPath (Join-Path $webp_root "src\$d") -Filter *.c | ForEach-Object { $_.FullName })
}
Log "Building webpdecoder.dll (libwebp $LIBWEBP_VERSION, $($webp_sources.Count) sources)"
Push-Location $webp_root
try {
    if ((Invoke-Native $ZIG (@('cc', '-target', 'aarch64-windows-gnu', '-shared', '-O2', '-DWEBP_DLL', '-I.', '-Isrc', '-o', $webpdecoder) + $webp_sources)) -ne 0) {
        Die "zig cc could not build webpdecoder.dll from $webp_root"
    }
} finally { Pop-Location }

# libjpeg-turbo 3.1.4.1: TurboJPEG 3's decompressor. Its build generates three headers; the values are the ones its
# CMake build writes for a plain 8-bit C build (WITH_SIMD off: jsimd's NEON assembly needs a toolchain this machine has
# no cmake/nasm for, and the C paths are complete), and the wrapper files compile one core for each precision.
$jpeg_root = Join-Path $CODECS_DIR "libjpeg-turbo-$LIBJPEG_TURBO_VERSION"
Get-Source "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$LIBJPEG_TURBO_VERSION/libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz" `
    (Join-Path $CODECS_DIR "libjpeg-turbo-$LIBJPEG_TURBO_VERSION.tar.gz") $jpeg_root 'src\turbojpeg.h'

$jconfig = @'
/* Version ID for the JPEG library.
 * Might be useful for tests like "#if JPEG_LIB_VERSION >= 60".
 */
#define JPEG_LIB_VERSION  62

/* libjpeg-turbo version */
#define LIBJPEG_TURBO_VERSION  "3.1.4.1"

/* libjpeg-turbo version in integer form */
#define LIBJPEG_TURBO_VERSION_NUMBER  3001004001

/* Support arithmetic encoding when using 8-bit samples */
#define C_ARITH_CODING_SUPPORTED 1

/* Support arithmetic decoding when using 8-bit samples */
#define D_ARITH_CODING_SUPPORTED 1

/* Support in-memory source/destination managers */
#define MEM_SRCDST_SUPPORTED  1

#ifndef BITS_IN_JSAMPLE
#define BITS_IN_JSAMPLE  8
#endif

#ifdef _WIN32

#undef RIGHT_SHIFT_IS_UNSIGNED

/* Define "boolean" as unsigned char, not int, per Windows custom */
#ifndef __RPCNDR_H__            /* don't conflict if rpcndr.h already read */
typedef unsigned char boolean;
#endif
#define HAVE_BOOLEAN            /* prevent jmorecfg.h from redefining it */

/* Define "INT32" as int, not long, per Windows custom */
#if !(defined(_BASETSD_H_) || defined(_BASETSD_H))   /* don't conflict if basetsd.h already read */
typedef short INT16;
typedef signed int INT32;
#endif
#define XMD_H                   /* prevent jmorecfg.h from redefining it */

#endif
'@
$jconfigint = @'
/* libjpeg-turbo build number */
#define BUILD  "20261130"

/* How to hide global symbols. */
#define HIDDEN  __attribute__((visibility("hidden")))

/* Compiler's inline keyword */
#undef inline

/* How to obtain function inlining. */
#define INLINE  inline __attribute__((always_inline))

/* How to obtain thread-local storage */
#define THREAD_LOCAL  __thread

/* Define to the full name of this package. */
#define PACKAGE_NAME  "libjpeg-turbo"

/* Version number of package */
#define VERSION  "3.1.4.1"

/* The size of `size_t', as computed by sizeof. */
#define SIZEOF_SIZE_T  8

/* Define if your compiler has __builtin_ctzl() and sizeof(unsigned long) == sizeof(size_t). */
#define HAVE_BUILTIN_CTZL

#if defined(__has_attribute)
#if __has_attribute(fallthrough)
#define FALLTHROUGH  __attribute__((fallthrough));
#else
#define FALLTHROUGH
#endif
#else
#define FALLTHROUGH
#endif

#ifndef BITS_IN_JSAMPLE
#define BITS_IN_JSAMPLE  8      /* use 8 or 12 */
#endif

#undef C_ARITH_CODING_SUPPORTED
#undef D_ARITH_CODING_SUPPORTED
#undef WITH_SIMD

#if BITS_IN_JSAMPLE == 8

/* Support arithmetic encoding */
#define C_ARITH_CODING_SUPPORTED 1

/* Support arithmetic decoding */
#define D_ARITH_CODING_SUPPORTED 1

#endif
'@
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $jpeg_root 'src\jconfig.h'), $jconfig, $utf8)
[System.IO.File]::WriteAllText((Join-Path $jpeg_root 'src\jconfigint.h'), $jconfigint, $utf8)
$jversion = [System.IO.File]::ReadAllText((Join-Path $jpeg_root 'src\jversion.h.in')) -replace '@COPYRIGHT_YEAR@', '2026'
[System.IO.File]::WriteAllText((Join-Path $jpeg_root 'src\jversion.h'), $jversion, $utf8)

# Its CMakeLists' set(JPEG_SOURCES ...) is the library's own list (every core through its precision wrappers); TurboJPEG,
# the transupp helper and the in-memory sources come with the library, and the arithmetic coders, the BMP/GIF/PPM
# readers and writers are the part TurboJPEG's file API needs.
$cmake = [System.IO.File]::ReadAllText((Join-Path $jpeg_root 'CMakeLists.txt'))
$start = $cmake.IndexOf('set(JPEG_SOURCES')
if ($start -lt 0) { Die "libjpeg-turbo's CMakeLists.txt has no set(JPEG_SOURCES to read the library's sources from" }
# The list's last item carries the closing paren on its own line ("... jutils-16.c)"), so the end is the first ')' after
# the name; the paths inside hold none.
$end = $cmake.IndexOf(')', $start)
if ($end -lt $start) { Die "libjpeg-turbo's set(JPEG_SOURCES is not closed: cannot tell where its list ends" }
$jpeg_sources = [regex]::Matches($cmake.Substring($start, $end - $start), 'src/[\w./-]+\.c') | ForEach-Object { $_.Value }
$jpeg_extra = @('src/jcarith.c', 'src/jdarith.c', 'src/rdbmp.c', 'src/wrbmp.c', 'src/rdgif.c', 'src/wrgif.c',
    'src/wrapper/rdppm-8.c', 'src/wrapper/rdppm-12.c', 'src/wrapper/rdppm-16.c',
    'src/wrapper/wrppm-8.c', 'src/wrapper/wrppm-12.c', 'src/wrapper/wrppm-16.c',
    'src/turbojpeg.c', 'src/transupp.c', 'src/jdatadst-tj.c', 'src/jdatasrc-tj.c', 'src/jaricom.c')
$seen = @{}
$files = @()
foreach ($f in ($jpeg_sources + $jpeg_extra)) {
    if ($seen.ContainsKey($f)) { continue }
    $seen[$f] = $true
    $files += (Join-Path $jpeg_root ($f -replace '/', '\'))
}
$missing = $files | Where-Object { -not (Test-Path -LiteralPath $_) }
if ($missing) { Die "libjpeg-turbo's source list names files its archive does not hold: $($missing -join ', ')" }
Log "Building turbojpeg.dll (libjpeg-turbo $LIBJPEG_TURBO_VERSION, $($files.Count) sources, no SIMD)"
Push-Location $jpeg_root
try {
    if ((Invoke-Native $ZIG (@('cc', '-target', 'aarch64-windows-gnu', '-shared', '-O2', '-DDLLDEFINE', '-DBMP_SUPPORTED', '-DGIF_SUPPORTED', '-DPPM_SUPPORTED', '-Isrc', '-o', $turbojpeg) + $files)) -ne 0) {
        Die "zig cc could not build turbojpeg.dll from $jpeg_root"
    }
} finally { Pop-Location }

foreach ($dll in @($turbojpeg, $webpdecoder)) {
    if (-not (Test-Path -LiteralPath $dll)) { Die "the codec build left no $dll" }
    Log "Built $dll ($([int]((Get-Item -LiteralPath $dll).Length / 1024)) KiB)"
}
# zig cc's shared build also leaves a debug file and an import library beside each DLL; the server loads the DLL only.
foreach ($by in @('*.pdb', '*.lib', '*.exp')) {
    foreach ($f in (Get-ChildItem -LiteralPath $SERVER_LIB -Filter $by -ErrorAction SilentlyContinue)) {
        if ($f.Name -match '^tfgrammar\.') { continue }
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
    }
}
Log "Decoders: $SERVER_LIB (turbojpeg.dll $LIBJPEG_TURBO_VERSION, webpdecoder.dll $LIBWEBP_VERSION)"
