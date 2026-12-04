#!/usr/bin/env bash
# Assemble one Android NDK for a single cross target. Driven entirely by env vars
# so it runs identically in CI and in `docker run`.
#
#   PLATFORM    bionic | linux | bsd | windows | macos
#   TARGET      target triple, e.g.
#                 aarch64-linux-android        (bionic)
#                 x86_64-linux-gnu / -musl     (linux)
#                 aarch64-freebsd-none         (bsd)
#                 x86_64-w64-mingw32           (windows)
#                 arm64-apple-darwin           (macos)
#   NDK_VERSION   required (e.g. 30)
#   NDK_REVISION  optional (e.g. b)
#   ANDROID_PLATFORM  bionic API level (default 24, riscv64 forced to 35)
#   ROOTDIR     work dir = checkout root (default: cwd); holds sources/ config/
#               patches/. HOME is also set here in CI.
#   REPO_OWNER  GitHub owner for the llvm-custom release download (default HomuHomu833)
#   EXTRA_CMAKE_FLAGS  optional extra -D flags for the cmake (shaderc) configure
#
# Build make/yasm/shaderc/python (and python's static deps), fetch the llvm-custom
# toolchain, splice into the official NDK, then archive (xz; 7z for windows).
set -euo pipefail

ROOTDIR="${ROOTDIR:-$PWD}"
ROOT="$ROOTDIR"                       # repo assets: sources/ config/ patches/
: "${PLATFORM:?set PLATFORM}" "${TARGET:?set TARGET}" "${NDK_VERSION:?set NDK_VERSION}"
NDK_REVISION="${NDK_REVISION:-}"
REPO_OWNER="${REPO_OWNER:-HomuHomu833}"
BUILD="${BUILD:-$ROOTDIR/build}"      # scratch for tool source trees (NOT the checkout root)

NDK_NAME="android-ndk-r${NDK_VERSION}${NDK_REVISION}"
NDK_TAG="ndk-r${NDK_VERSION}${NDK_REVISION}"
if [ "$PLATFORM" = windows ]; then MAKE_VERSION=4.4.1; else MAKE_VERSION=4.4; fi
LLVM_PKG="${LLVM_PKG:-bolt+clang+clang-tools-extra+lld+polly}"
SHADERC_BASE="https://android.googlesource.com/platform/external/shaderc"
NDK_SRC_BASE="https://android.googlesource.com/platform/ndk"

mkdir -p "$BUILD"
log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ncpu() { nproc 2>/dev/null || echo 4; }

# Download with retries: re-run aria2c on any failure so transient GitHub errors
# recover. Pass aria2c args, e.g. fetch --dir=/tmp -o f.zip URL.
fetch() {
  local i=0
  until aria2c --console-log-level=error --check-certificate=false \
               --max-tries=5 --retry-wait=2 --connect-timeout=15 \
               --allow-overwrite=true --auto-file-renaming=false "$@"; do
    i=$((i + 1)); [ "$i" -ge 5 ] && { echo "fetch: giving up after $i attempts" >&2; return 1; }
    echo "fetch: aria2c failed, retry $i/5 in 2s..." >&2; sleep 2
  done
}

# Unpack ARCHIVE into DEST, picking the tool from the extension.
unpack() {
  case "$1" in
    *.tar.gz|*.tgz) tar -xzf "$1" -C "$2" ;;
    *.tar.xz)       tar -xJf "$1" -C "$2" ;;
    *.tar.bz2)      tar -xjf "$1" -C "$2" ;;
    *.zip)          unzip -qq -o "$1" -d "$2" ;;
    *) echo "unpack: don't know how to unpack $1" >&2; return 1 ;;
  esac
}

# Download URL to ARCHIVE and unpack it into DEST (default: the current
# directory), re-downloading when the unpack fails. ARCHIVE is removed on the
# way out. Usage: fetch_unpack URL ARCHIVE [DEST]
#
# aria2c's own retries cannot see a truncated download. Endpoints that generate
# archives on the fly, such as codeload, stream them chunked with
# no Content-Length (aria2 logs the size as "0B/0B"), so when the far end cuts
# the stream short there is no expected size to compare against: aria2 prints
# "(OK):download completed" and exits 0 on a 600KiB truncation of a 200MiB
# archive, and the damage only surfaces further down as "gzip: stdin:
# unexpected end of file". Unpacking is the only integrity check available, so
# the retry has to wrap the download and the unpack together.
fetch_unpack() {
  local url="$1" archive="$2" dest="${3:-.}" i=0
  mkdir -p "$dest"
  while :; do
    rm -f "$archive" "$archive.aria2"
    if fetch --dir="$(dirname "$archive")" -o "$(basename "$archive")" "$url" \
       && unpack "$archive" "$dest"; then
      rm -f "$archive"
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge 5 ] && { echo "fetch_unpack: $url still incomplete after $i attempts" >&2; return 1; }
    echo "fetch_unpack: $(basename "$archive") came down incomplete, retry $i/5 in $((5 * i))s..." >&2
    sleep $((5 * i))
  done
}

# Check out REF of REPO into DEST, or only SUBDIR of it when SUBDIR is given.
# gitiles builds its +archive tarballs on the fly and streams them with no
# Content-Length, so a short read arrives as a silent truncation that only
# surfaces at unpack time; a packfile carries its own checksum and a bad
# transfer fails on the spot. SUBDIR pulls trees without blobs and checks out
# sparsely, so a path inside a huge repo costs megabytes instead of gigabytes.
# DEST is left without a .git. Usage: git_fetch REPO REF DEST [SUBDIR]
git_fetch() {
  local repo="$1" ref="$2" dest="$3" sub="${4:-}" work="$3" filter="" i=0
  [ -n "$sub" ] && { work="$dest.gitsrc"; filter="--filter=blob:none"; }
  rm -rf "$work" "$dest"
  git init -q "$work"
  git -C "$work" remote add origin "$repo"
  if [ -n "$sub" ]; then
    git -C "$work" config core.sparseCheckout true
    printf '/%s/*\n' "$sub" > "$work/.git/info/sparse-checkout"
  fi
  until git -C "$work" fetch -q --depth 1 $filter origin "$ref"; do
    i=$((i + 1))
    # googlesource answers 503 under load (many parallel jobs); back off longer
    [ "$i" -ge 8 ] && { echo "git_fetch: $repo $ref failed after $i attempts" >&2; return 1; }
    echo "git_fetch: $repo $ref failed, retry $i/8 in $((15 * i + RANDOM % 15))s..." >&2
    sleep $((15 * i + RANDOM % 15))
  done
  git -C "$work" checkout -q FETCH_HEAD
  rm -rf "$work/.git"
  if [ -n "$sub" ]; then
    mkdir -p "$dest"
    cp -a "$work/$sub/." "$dest/"
    rm -rf "$work"
  fi
}

resolve_shaderc_ref() {
  if git ls-remote --exit-code --tags "$SHADERC_BASE/shaderc" "refs/tags/$NDK_TAG" >/dev/null 2>&1; then
    echo "refs/tags/$NDK_TAG"
  elif [ "$NDK_VERSION" -le 24 ]; then
    echo "refs/tags/ndk-r$NDK_VERSION"
  else
    echo "refs/heads/mirror-goog-main-ndk"
  fi
}

# Same tag-or-main fallback for platform/ndk; not every release is tagged.
resolve_ndk_src_ref() {
  if git ls-remote --exit-code --tags "$NDK_SRC_BASE" "refs/tags/$NDK_TAG" >/dev/null 2>&1; then
    echo "refs/tags/$NDK_TAG"
  else
    echo "refs/heads/main"
  fi
}

# --- cmp + echo, straight from AOSP ----------------------------------------
# Windows-only by construction: they use <windows.h>, and every other host has
# a shell that supplies both. Builds into $1.
build_toolbox() {
  local dest="$1" ref
  ref="$(resolve_ndk_src_ref)"
  log "Building toolbox cmp/echo from AOSP ($ref)"
  git_fetch "$NDK_SRC_BASE" "$ref" "$BUILD/toolbox" "sources/host-tools/toolbox"
  # -lshell32 for CommandLineToArgvW; mingw links it by default, but say so.
  "$CROSS_CC" $CROSS_CFLAGS $CROSS_LDFLAGS "$BUILD/toolbox/cmp_win.c"  -lshell32 -o "$dest/cmp.exe"
  "$CROSS_CC" $CROSS_CFLAGS $CROSS_LDFLAGS "$BUILD/toolbox/echo_win.c" -lshell32 -o "$dest/echo.exe"
}

# BSD system name (FreeBSD/NetBSD/OpenBSD) from field 2 of the triple.
bsd_system_name() {
  local field first middle last
  field=$(echo "$TARGET" | cut -d- -f2)
  first=${field:0:1}; middle=${field:1:${#field}-4}; last=${field: -3}
  echo "$(tr '[:lower:]' '[:upper:]' <<<"$first")$middle$(tr '[:lower:]' '[:upper:]' <<<"$last")"
}

# r24-rc1 and r26-rc1 unpack to android-ndk-r24-beta3/ and -r26-beta2/, not to
# $NDK_NAME. Resolve what landed and keep its name: archive() takes
# basename "$NDK", so our tarball mirrors Google's own pairing.
ndk_dir_in() {
  local d
  d="$(find "$1" -maxdepth 1 -mindepth 1 -type d -name 'android-ndk-*' | head -n1)"
  [ -n "$d" ] || { echo "ndk_dir_in: no android-ndk-* directory in $1" >&2; return 1; }
  echo "$d"
}

# --- drop the debuggers ------------------------------------------------------
strip_debugger() {
  log "Removing debuggers"
  rm -f "$NDK"/ndk-lldb "$NDK"/ndk-lldb.cmd "$NDK"/ndk-gdb "$NDK"/ndk-gdb.cmd
  rm -f "$PREBUILT_BIN"/ndk-gdb "$PREBUILT_BIN"/ndk-gdb.cmd "$PREBUILT_BIN"/ndkgdb.pyz
  rm -f "$NDK_TOOLCHAIN/bin"/*lldb*
  rm -rf "$NDK/python-packages"
  find "$NDK_TOOLCHAIN/lib" -name 'lldb-server' -delete 2>/dev/null || true
  rm -f "$PREBUILT_BIN"/gdb "$PREBUILT_BIN"/gdb.exe "$PREBUILT_BIN"/gdb-orig "$PREBUILT_BIN"/gdb-orig.exe "$PREBUILT_BIN"/gcore
  rm -rf "$PREBUILT_BIN/../share/gdb" "$NDK"/prebuilt/android-*
  rm -rf "$NDK/toolchains/renderscript"
}

# --- download the official NDK(s) ------------------------------------------
download_official_ndk() {
  local base="https://dl.google.com/android/repository/${NDK_NAME}"
  log "Downloading official NDK (linux)"
  # r22 through r23-beta4 name the archives -<os>-x86_64.zip.
  local sfx=""
  aria2c -q --dry-run=true --check-certificate=false --max-tries=3 "${base}-linux.zip" || sfx="-x86_64"
  fetch_unpack "${base}-linux$sfx.zip" "$BUILD/ndk-linux.zip" "$BUILD/ndk-linux"
  LINUX_NDK="$(ndk_dir_in "$BUILD/ndk-linux")"
  NDK_LLVM_BIN="$LINUX_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"
  # r20 and older ship llvm-readobj only; it acts as readelf under that name.
  NDK_READELF="$NDK_LLVM_BIN/llvm-readelf"
  if [ ! -x "$NDK_READELF" ]; then
    mkdir -p "$BUILD/bin"; ln -sf "$NDK_LLVM_BIN/llvm-readobj" "$BUILD/bin/llvm-readelf"
    NDK_READELF="$BUILD/bin/llvm-readelf"
  fi

  if [ "$PLATFORM" = windows ]; then
    log "Downloading official NDK (windows)"
    fetch_unpack "${base}-windows$sfx.zip" "$BUILD/ndk-windows.zip" "$ROOTDIR/ndk-windows"
    NDK="$(ndk_dir_in "$ROOTDIR/ndk-windows")"
  else
    NDK="$LINUX_NDK"
  fi

  # yasm version from the official NDK's prebuilt yasm
  YASM_VERSION=$("$LINUX_NDK/prebuilt/linux-x86_64/bin/yasm" --version | sed -n '1s/.*yasm \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p')
}

# --- sysroot libc.a: survive kernels without MADV_WIPEONFORK -----------------
# Newer bionic's arc4random aborts when madvise(MADV_WIPEONFORK) fails, which
# it does with EINVAL on kernels before 4.14, so every -static program built
# with the NDK died at startup there ("arc4random data MADV_WIPEONFORK failed").
# Point that one madvise call in libc.a's arc4random.o at the same fallback the
# host tools use (wipeonfork_compat.c): on EINVAL the range is cleared in the
# fork child instead, so the child still reseeds. arc4random itself stays the
# official one, and kernels with the flag never take the fallback.
patch_sysroot_arc4random() {
  local work="$BUILD/arc4random" root libc lib triple api syms seen=" " n=0
  mkdir -p "$work"
  for root in "$LINUX_NDK" "$NDK"; do
    # per-ABI libc.a, plus the per-API copies some releases ship (r25 betas)
    for libc in "$root"/toolchains/llvm/prebuilt/*/sysroot/usr/lib/*/libc.a \
                "$root"/toolchains/llvm/prebuilt/*/sysroot/usr/lib/*/[0-9]*/libc.a; do
      [ -f "$libc" ] || continue
      case "$seen" in *" $libc "*) continue ;; esac
      seen="$seen$libc "
      lib="${libc%/libc.a}"; lib="${lib##*/sysroot/usr/lib/}"; lib="${lib%%/*}"
      rm -f "$work"/*.o
      ( cd "$work" && "$NDK_LLVM_BIN/llvm-ar" x "$libc" arc4random.o ) || continue
      # older NDKs have no madvise in arc4random; skip those and patched ones
      # (grep the captured output: grep -q in a pipe trips pipefail via SIGPIPE)
      syms="$("$NDK_LLVM_BIN/llvm-nm" "$work/arc4random.o")"
      grep -qE ' U madvise$' <<<"$syms" || continue
      ! grep -qw __arc4random_madvise <<<"$syms" || continue
      log "Patching arc4random.o in $libc"
      triple=$lib; [ "$lib" = arm-linux-androideabi ] && triple=armv7a-linux-androideabi
      # a per-API copy uses its own level; otherwise the lowest level this NDK
      # ships for the ABI (21; riscv64 35-37). The headers reject an unversioned
      # triple, so fall back to 21.
      api="$(basename "$(dirname "$libc")")"
      case "$api" in
        *[!0-9]*) api="$(ls "$(dirname "$libc")" | grep -E '^[0-9]+$' | sort -n | head -n1 || true)" ;;
      esac
      api="${api:-21}"
      "$NDK_LLVM_BIN/llvm-objcopy" --redefine-sym madvise=__arc4random_madvise \
        "$work/arc4random.o" "$work/orig.o"
      "$NDK_LLVM_BIN/clang" --target="$triple$api" -O2 -fPIC \
        -c "$ROOT/patches/bionic/wipeonfork_compat.c" -o "$work/compat0.o"
      "$NDK_LLVM_BIN/llvm-objcopy" --redefine-sym __wrap_madvise=__arc4random_madvise \
        --redefine-sym __real_madvise=madvise "$work/compat0.o" "$work/compat.o"
      "$NDK_LLVM_BIN/ld.lld" -r -o "$work/merged.o" "$work/orig.o" "$work/compat.o"
      "$NDK_LLVM_BIN/llvm-objcopy" --localize-symbol=__arc4random_madvise "$work/merged.o" "$work/arc4random.o"
      syms="$("$NDK_LLVM_BIN/llvm-nm" -u "$work/arc4random.o")"
      grep -qw pthread_atfork <<<"$syms" \
        || { echo "patch_sysroot_arc4random: fallback missing from $libc" >&2; exit 1; }
      ( cd "$work" && "$NDK_LLVM_BIN/llvm-ar" r "$libc" arc4random.o )
      n=$((n + 1))
    done
  done
  log "arc4random.o patched in $n libc.a"
}

# --- toolchain selection (mirrors build.sh's case "$PLATFORM") -------------
# Link mimalloc into every executable in place of libc's malloc. musl's takes a
# global lock, the BSDs' are slow under threads.
link_mimalloc() {
  [ "${TARGET%%-*}" = sparc64 ] && return
  local mi="$BUILD/mimalloc-2.2.4"
  [ -f "$mi/src/static.c" ] || fetch_unpack https://github.com/microsoft/mimalloc/archive/refs/tags/v2.2.4.tar.gz "$BUILD/mimalloc.tar.gz" "$BUILD"
  local tls=local-exec
  case "$CROSS_LDFLAGS" in *-static\ *|*-static) ;; *) tls="initial-exec -fPIC" ;; esac
  "$CROSS_CC" $CROSS_CFLAGS -O2 -DNDEBUG -DMI_MALLOC_OVERRIDE -Wno-date-time -ftls-model=$tls -I"$mi/include" -c "$mi/src/static.c" -o "$BUILD/mimalloc.o"
  CROSS_LDFLAGS="$CROSS_LDFLAGS $BUILD/mimalloc.o"
}

setup_toolchain() {
  CROSS_CFLAGS="-fno-sanitize=undefined"; CROSS_LDFLAGS=""; SYSTEM_NAME=Linux
  BIONIC_EXE_LDFLAGS=""
  case "$PLATFORM" in
    bionic)
      API="${ANDROID_PLATFORM:-24}"; [ "$TARGET" = riscv64-linux-android ] && API=35
      TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
      CROSS_CC="$TC/bin/${TARGET}${API}-clang"; CROSS_CXX="${CROSS_CC}++"
      CROSS_LD="$TC/bin/ld"; CROSS_AR="$TC/bin/llvm-ar"; CROSS_RANLIB="$TC/bin/llvm-ranlib"
      CROSS_STRIP="$TC/bin/llvm-strip"; CROSS_OBJCOPY="$TC/bin/llvm-objcopy"
      # r20/r21 lack some of these; the LLVM multi-tools act by argv[0].
      mkdir -p "$BUILD/bin"
      [ -x "$CROSS_RANLIB" ] || { ln -sf "$TC/bin/llvm-ar" "$BUILD/bin/llvm-ranlib"; CROSS_RANLIB="$BUILD/bin/llvm-ranlib"; }
      [ -x "$CROSS_STRIP" ] || { ln -sf "$TC/bin/llvm-objcopy" "$BUILD/bin/llvm-strip"; CROSS_STRIP="$BUILD/bin/llvm-strip"; }
      [ -x "$CROSS_LD" ] || CROSS_LD="$TC/bin/ld.lld"
      NDK_HOST=linux-x86_64
      CROSS_LDFLAGS="-static -Wl,-z,max-page-size=16384"
      # Pre-4.14 kernels reject MADV_WIPEONFORK with EINVAL, and newer bionic's
      # arc4random aborts on that ("arc4random data MADV_WIPEONFORK failed").
      # Wrap madvise in every static executable to emulate it (see the .c).
      mkdir -p "$BUILD"
      "$CROSS_CC" -O2 -fPIC -c "$ROOT/patches/bionic/wipeonfork_compat.c" -o "$BUILD/bionic_wipeonfork_compat.o"
      BIONIC_EXE_LDFLAGS="$BUILD/bionic_wipeonfork_compat.o -Wl,--wrap=madvise"
      # arm/arm64 executables need an 8-word-aligned PT_TLS to clear bionic's TCB
      # slots, or startup aborts with "executable's TLS segment is underaligned".
      # crtbegin only supplies that from API 29 (older official NDKs, e.g. r25,
      # left it at 8 bytes), so link our own copy in. No-op elsewhere.
      "$CROSS_CC" -c "$ROOT/patches/bionic/tls_align.S" -o "$BUILD/bionic_tls_align.o"
      BIONIC_EXE_LDFLAGS="$BIONIC_EXE_LDFLAGS $BUILD/bionic_tls_align.o"
      # r21 defaults to GNU ld on some arches; use lld like r22+. Not on r20
      # (lld 8 emits broken SHN_XINDEX symbols), nor for armv7 where lld lacks
      # --fix-cortex-a8 (r21 itself), which clang passes there.
      if [ "$NDK_VERSION" = 21 ]; then
        case "$TARGET" in
          arm*) "$TC/bin/ld.lld" --help 2>/dev/null | grep -q fix-cortex-a8 \
                  && BIONIC_EXE_LDFLAGS="-fuse-ld=lld $BIONIC_EXE_LDFLAGS" ;;
          *)    BIONIC_EXE_LDFLAGS="-fuse-ld=lld $BIONIC_EXE_LDFLAGS" ;;
        esac
      fi
      ;;
    linux)
      TC=/opt/zig-as-llvm; export ZIG_TARGET="$TARGET"
      # ppc64le glibc: clang's IEEE-128 long double makes libc++ call
      # glibc's __*ieee128 printf entries, which arrived in 2.32.
      case "$TARGET" in powerpc64le-*-gnu*) export ZIG_TARGET="$TARGET.2.32" ;; esac
      # overlay the musl libc source fixes onto zig's bundled musl (lib is a+w)
      [ -d "$ROOT/patches/musl/zig" ] && cp -R "$ROOT/patches/musl/zig/." /opt/zig/ || true
      # hexagon: in a static executable, thread-locals compiled with a dynamic
      # TLS model crash, and zig builds libc++abi as PIC. Its exception state
      # (__cxa_get_globals) is one, so every throw, std::uncaught_exceptions()
      # and std::cerr write (unitbuf) died -- glslc segfaulted on every compile.
      # Give libc++abi's thread-locals the initial-exec model there, which is
      # what a static link resolves them to. (Same fix as android-sdk-custom.)
      local f
      for f in /opt/zig/lib/libcxxabi/src/cxa_exception_storage.cpp /opt/zig/lib/libcxxabi/src/cxa_thread_atexit.cpp; do
        [ -f "$f" ] && ! grep -q _NDK_TLS_IE "$f" || continue
        sed -i -e 's/^\(\s*\)static thread_local __cxa_eh_globals eh_globals;/\1_NDK_TLS_IE static thread_local __cxa_eh_globals eh_globals;/' \
               -e 's/^\(\s*\)__thread \(DtorList\* dtors = nullptr;\|bool dtors_alive = false;\)/\1_NDK_TLS_IE __thread \2/' \
               -e '0,/^#include/s//#if defined(__hexagon__)\n#define _NDK_TLS_IE __attribute__((tls_model("initial-exec")))\n#else\n#define _NDK_TLS_IE\n#endif\n#include/' "$f"
      done
      CROSS_CC="$TC/bin/cc"; CROSS_CXX="$TC/bin/c++"; CROSS_LD="$TC/bin/ld"; CROSS_AR="$TC/bin/ar"
      CROSS_RANLIB="$TC/bin/ranlib"; CROSS_STRIP="$TC/bin/strip"; CROSS_OBJCOPY="$TC/bin/objcopy"
      NDK_HOST=linux-x86_64
      case "$TARGET" in
        *musl*) CROSS_CFLAGS="-static -fno-sanitize=undefined"; CROSS_LDFLAGS="-static" ;;
        *)      CROSS_LDFLAGS="-static-libstdc++ -static-libgcc" ;;
      esac
      link_mimalloc
      ;;
    bsd)
      TC=/opt/zig-as-llvm; export ZIG_TARGET="$TARGET"
      # ppc64le glibc: clang's IEEE-128 long double makes libc++ call
      # glibc's __*ieee128 printf entries, which arrived in 2.32.
      case "$TARGET" in powerpc64le-*-gnu*) export ZIG_TARGET="$TARGET.2.32" ;; esac
      CROSS_CC="$TC/bin/cc"; CROSS_CXX="$TC/bin/c++"; CROSS_LD="$TC/bin/ld"; CROSS_AR="$TC/bin/ar"
      CROSS_RANLIB="$TC/bin/ranlib"; CROSS_STRIP="$TC/bin/strip"; CROSS_OBJCOPY="$TC/bin/objcopy"
      NDK_HOST=linux-x86_64; SYSTEM_NAME="$(bsd_system_name)"
      link_mimalloc
      ;;
    macos)
      # Darwin host tools use osxcross (cctools + clang wrappers); zig segfaults
      # on macOS targets. Wrappers carry the SDK sysroot.
      TC=/opt/osxcross
      # osxcross bin on PATH so clang finds the cctools linker (<triple>-ld) for
      # every link, including CMake's compiler probes.
      export PATH="$TC/bin:$PATH"
      case "$TARGET" in
        arm64e-*)          ARCH=arm64e ;;   # distinct PAC ABI, not arm64
        aarch64-*|arm64-*) ARCH=arm64 ;;
        x86_64h-*)         ARCH=x86_64h ;;  # Haswell+ x86_64 slice (same ABI)
        x86_64-*)          ARCH=x86_64 ;;
        *) echo "Unsupported macOS arch in TARGET='$TARGET'" >&2; exit 1 ;;
      esac
      # wrapper names carry the SDK's darwin version; glob it rather than pin.
      CCWRAP="$(ls "$TC/bin/${ARCH}-apple-darwin"*-clang 2>/dev/null | head -n1 || true)"
      [ -n "$CCWRAP" ] || { echo "osxcross clang wrapper for $ARCH not found in $TC/bin" >&2; exit 1; }
      HOST="$(basename "${CCWRAP%-clang}")"
      CROSS_CC="$TC/bin/${HOST}-clang"; CROSS_CXX="$TC/bin/${HOST}-clang++"
      CROSS_AR="$TC/bin/${HOST}-ar"; CROSS_RANLIB="$TC/bin/${HOST}-ranlib"
      CROSS_STRIP="$TC/bin/${HOST}-strip"; CROSS_LD="$TC/bin/${HOST}-ld"
      CROSS_OBJCOPY=""                  # cctools ships no objcopy; unused here
      NDK_HOST=linux-x86_64; SYSTEM_NAME=Darwin
      # shaderc calls a bare `libtool -static -o`; shim the cctools libtool onto
      # PATH so it wins over host GNU libtool (which can't merge archives).
      LIBTOOLBIN="$(ls "$TC/bin/${ARCH}-apple-darwin"*-libtool 2>/dev/null | head -n1 || true)"
      if [ -n "$LIBTOOLBIN" ]; then
        mkdir -p "$BUILD/.macos-shims"
        ln -sf "$LIBTOOLBIN" "$BUILD/.macos-shims/libtool"
        export PATH="$BUILD/.macos-shims:$PATH"
      fi
      ;;
    windows)
      TC=/opt/llvm-mingw
      CROSS_CC="$TC/bin/${TARGET}-clang"; CROSS_CXX="$TC/bin/${TARGET}-clang++"; CROSS_LD="$TC/bin/${TARGET}-ld"
      CROSS_AR="$TC/bin/${TARGET}-ar"; CROSS_RANLIB="$TC/bin/${TARGET}-ranlib"
      CROSS_STRIP="$TC/bin/${TARGET}-strip"; CROSS_OBJCOPY="$TC/bin/${TARGET}-objcopy"
      NDK_HOST=windows-x86_64; SYSTEM_NAME=Windows
      ;;
    *) echo "Unknown PLATFORM='$PLATFORM'" >&2; exit 1 ;;
  esac
  NDK_TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/$NDK_HOST"

  # Extra cmake (shaderc) flags: env-supplied plus Darwin SDK/arch/deployment
  # pins so CMake doesn't probe a host Xcode. Other platforms need none.
  EXTRA_CMAKE_FLAGS=(${EXTRA_CMAKE_FLAGS:-})
  if [ "$SYSTEM_NAME" = Darwin ]; then
    SDKROOT="$(ls -d "$TC/SDK/MacOSX"*.sdk 2>/dev/null | head -n1 || true)"
    [ -n "$SDKROOT" ] && EXTRA_CMAKE_FLAGS+=(-DCMAKE_OSX_SYSROOT="$SDKROOT")
    EXTRA_CMAKE_FLAGS+=(-DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
  fi
}

# --- GNU Make ---------------------------------------------------------------
build_make() {
  log "Building GNU Make $MAKE_VERSION"
  ( cd "$BUILD"
    tar -xzf "$ROOT/sources/make-$MAKE_VERSION.tar.gz"
    rm -rf make; mv "make-$MAKE_VERSION" make
    cd make
    if [ "$PLATFORM" = windows ]; then
      git init --quiet
      for p in make-linebuf-mingw.patch \
               make-4.3_undef-HAVE_STRUCT_DIRENT_D_TYPE.patch \
               005-fix-default-cxx.patch \
               006-fix-build-with-gcc-15.patch \
               007-fix-w32-printf-modifier.patch \
               make-4.4-timestamps.patch \
               make-4.2.1-Makefile.am-gcc-only-link-libgnumake-1.dll.a.patch; do
        git apply "$ROOT/patches/windows/make/$p"
      done
      rm -rf .git
      # mingw runs jobs through the w32 process API, not waitpid()/wait3(), and
      # configure forces the jobserver on there anyway; the "neither waitpid()
      # nor wait3()" warning is the only other effect of this flag.
      sed -i 's/^  has_wait_nohang=no$/  has_wait_nohang=yes/' configure
      [ "$(grep -c '^  has_wait_nohang=yes$' configure)" = 2 ] \
        || { echo "make: has_wait_nohang edit did not apply" >&2; exit 1; }
    fi
    # bionic has getloadavg only from API 29; job.c reads /proc/loadavg first,
    # so below that just report it as unsupported.
    if [ "$PLATFORM" = bionic ] && [ "$API" -lt 29 ]; then
      sed -i 's/getloadavg (&load, 1)/-1/' src/job.c
    fi
    cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" build-aux/
    local args=( --prefix="$PWD/build" --build=x86_64-linux-gnu --host="$TARGET"
                 CC="$CROSS_CC" CXX="$CROSS_CXX" LD="$CROSS_LD" OBJCOPY="$CROSS_OBJCOPY" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" )
    case "$PLATFORM" in
      # --disable-load: static bionic libdl lacks dlerror/dlclose on older NDKs.
      bionic)  local uv=""; [ "$NDK_VERSION" -ge 23 ] && uv="-Wl,--undefined-version"
               args+=( --disable-posix-spawn --disable-load
                       CFLAGS="-O2 -Wno-error=implicit-function-declaration"
                       CXXFLAGS="-O2 -Wno-error=implicit-function-declaration"
                      LDFLAGS="-static $uv $BIONIC_EXE_LDFLAGS"
                       ac_cv_lib_elf_elf_begin=no am_cv_func_iconv=no ac_cv_func_pselect=yes ) ;;
      linux)   args+=( CFLAGS="-O2 -Wno-error=incompatible-pointer-types $CROSS_CFLAGS"
                       CXXFLAGS="-O2 -Wno-error=incompatible-pointer-types $CROSS_CFLAGS"
                       LDFLAGS="$CROSS_LDFLAGS" )

        case "$TARGET" in
          *musl*)
               args+=( ac_cv_func_setgid=no ac_cv_func_setresgid=no
                       ac_cv_func_setresuid=no ac_cv_func_setreuid=no
                       ac_cv_func_setregid=no ac_cv_func_setuid=no
                       ac_cv_func_seteuid=no ac_cv_func_setfsgid=no
                       ac_cv_func_setfsuid=no ac_cv_func_setegid=no
                       ac_cv_func_getloadavg=no ac_cv_have_decl_getloadavg=no) ;;
        esac
        ;;
      bsd)     args+=( CFLAGS="-O2 -Wno-error=incompatible-pointer-types $CROSS_CFLAGS"
                       CXXFLAGS="-O2 -Wno-error=incompatible-pointer-types $CROSS_CFLAGS"
                       LDFLAGS="$CROSS_LDFLAGS" ) ;;
      macos)   args+=( CFLAGS="-O2 -Wno-error=incompatible-pointer-types $CROSS_CFLAGS"
                       CXXFLAGS="-O2 -Wno-error=incompatible-pointer-types $CROSS_CFLAGS"
                       LDFLAGS="$CROSS_LDFLAGS" ) ;;
      windows) args+=( CFLAGS="-O2 -Wno-error=implicit-function-declaration"
                       CXXFLAGS="-O2 -Wno-error=implicit-function-declaration" ) ;;
    esac
    ./configure "${args[@]}" || { grep -E -B2 -A6 'error|undefined' config.log | tail -n 120 >&2; exit 1; }
    make -j"$(ncpu)" install
  )
}

# --- yasm -------------------------------------------------------------------
build_yasm() {
  log "Building yasm $YASM_VERSION"
  ( cd "$BUILD"
    tar -xzf "$ROOT/sources/yasm-$YASM_VERSION.tar.gz"
    rm -rf yasm; mv "yasm-$YASM_VERSION" yasm
    cd yasm
    cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" config/
    local args=( --prefix="$PWD/build" --build=x86_64-linux-gnu --host="$TARGET" --disable-nls
                 CC="$CROSS_CC" CXX="$CROSS_CXX" LD="$CROSS_LD" OBJCOPY="$CROSS_OBJCOPY" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" )
    case "$PLATFORM" in
      bionic)  args+=( LDFLAGS="-static $BIONIC_EXE_LDFLAGS" ) ;;
      linux)    args+=( CFLAGS="-fwrapv -Wno-error=date-time $CROSS_CFLAGS"
                       CXXFLAGS="-fwrapv -Wno-error=date-time $CROSS_CFLAGS"
                       LDFLAGS="$CROSS_LDFLAGS" ) ;;
      bsd)     args+=( CFLAGS="-fwrapv $CROSS_CFLAGS" CXXFLAGS="-fwrapv $CROSS_CFLAGS"
                       LDFLAGS="$CROSS_LDFLAGS" ) ;;
      macos)   args+=( CFLAGS="-fwrapv $CROSS_CFLAGS" CXXFLAGS="-fwrapv $CROSS_CFLAGS"
                       LDFLAGS="$CROSS_LDFLAGS" ) ;;
      windows) args+=( CFLAGS="-Wno-error=implicit-function-declaration -fwrapv -Wno-error=date-time"
                       CXXFLAGS="-Wno-error=implicit-function-declaration -fwrapv -Wno-error=date-time" ) ;;
    esac
    ./configure "${args[@]}" || { grep -E -B2 -A6 'error|undefined' config.log | tail -n 120 >&2; exit 1; }
    case "$PLATFORM" in
      windows)
        make -j"$(ncpu)" install
        ;;
      macos)
        make CC=/usr/bin/cc genperf genmacro genversion genstring
        make -j"$(ncpu)" install
        ;;
      *)
        make CC=/usr/bin/cc re2c genperf genmacro genversion genstring
        make -j"$(ncpu)" install
        ;;
    esac
  )
}

# --- GNU binutils (r20-r23) -----------------------------------------------
# Only where the official NDK still ships them: the full set through r22, just
# `as` in r23. Built from AOSP's toolchain/binutils at the revision the NDK's
# manifest pins, with do_build.py's configure flags (no plugins: the only one
# was the official x86_64 LLVMgold.so). Installs to $BUILD/binutils/out.
build_binutils() {
  local tc="$LINUX_NDK/toolchains/llvm/prebuilt/linux-x86_64" rev full=yes arch t
  [ -e "$tc/bin/aarch64-linux-android-as" ] || return 0
  [ -e "$tc/bin/aarch64-linux-android-ld.bfd" ] || full=no
  rev="$(sed -n 's|.*name="toolchain/binutils".*revision="\([0-9a-f]\{40\}\)".*|\1|p' "$tc"/manifest_*.xml 2>/dev/null | head -n1)"
  [ -n "$rev" ] || { echo "binutils: no toolchain/binutils revision in the NDK manifest" >&2; exit 1; }
  log "Building binutils ($rev, $([ $full = yes ] && echo full || echo as only))"
  local src="$BUILD/binutils/src" out="$BUILD/binutils/out"
  rm -rf "$BUILD/binutils"; mkdir -p "$out"
  git_fetch https://android.googlesource.com/toolchain/binutils "$rev" "$src" binutils-2.27
  cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" "$src/"
  local p
  for p in "$ROOT"/patches/binutils/*.patch; do
    patch -d "$src" -Np1 -s -i "$p" || { echo "binutils: $(basename "$p") did not apply" >&2; exit 1; }
  done
  # NetBSD's <strings.h> declares popcount(); bfd's own static one clashes.
  grep -rlE '^(static[^;]*)?popcount *\(' "$src" --include='*.c' | xargs -r sed -i -E 's/\bpopcount *\(/binutils_popcount (/g'
  # one timestamp for the whole tree, or make sees its generated parsers and
  # docs as stale and wants bison and makeinfo
  find "$src" -exec touch -h -d '2016-08-03 00:00:00' {} +
  # 2016 sources under current clang: keep its old-C leniencies as warnings.
  local w="-Wno-error=implicit-function-declaration -Wno-error=implicit-int -Wno-error=int-conversion -Wno-error=incompatible-pointer-types -Wno-error=incompatible-function-pointer-types"
  local cflags="-O2 -fwrapv $w" cxxflags="-O2 -std=gnu++11 -Wno-register" ldflags=""
  case "$PLATFORM" in
    # bionic: glob() only from API 28; ld uses it just for ld.so.conf
    # bionic: pthreads live in libc, but gold links -lpthread; give it an empty one.
    # --static: libtool swallows -static instead of passing it to the compiler.
    bionic)  mkdir -p "$BUILD/binutils/stub"; "$CROSS_AR" rcs "$BUILD/binutils/stub/libpthread.a"
             ldflags="--static -L$BUILD/binutils/stub $BIONIC_EXE_LDFLAGS"; [ "$API" -lt 28 ] && export ac_cv_func_glob=no ;;
    windows) ldflags="--static" ;;
    *)       cflags="$cflags $CROSS_CFLAGS"; cxxflags="$cxxflags $CROSS_CFLAGS"; ldflags="$CROSS_LDFLAGS" ;;
  esac
  # NetBSD: posix_fallocate fails with EOPNOTSUPP, gold then refuses to write
  [ "${SYSTEM_NAME:-}" = NetBSD ] && export ac_cv_func_posix_fallocate=no ac_cv_func_fallocate=no
  for arch in aarch64 arm i686 x86_64; do
    t="$arch-linux-android"; [ "$arch" = arm ] && t=arm-linux-androideabi
    ( mkdir -p "$BUILD/binutils/$t" && cd "$BUILD/binutils/$t"
      local gold=--enable-gold=default
      [ "$arch" = aarch64 ] && gold="--enable-fix-cortex-a53-835769 --enable-gold"
      "$src/configure" --build=x86_64-linux-gnu --host="$TARGET" --target="$t" \
        --prefix=/toolchain --with-sysroot=/toolchain/sysroot --program-prefix="$t-" \
        --enable-initfini-array --enable-threads --disable-plugins --disable-nls \
        --disable-werror --disable-gdb --disable-sim $gold \
        CC="$CROSS_CC" CXX="$CROSS_CXX" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" \
        CFLAGS="$cflags" CXXFLAGS="$cxxflags" LDFLAGS="$ldflags" > configure.log 2>&1 \
        || { tail -n 40 configure.log >&2; exit 1; }
      if [ "$full" = yes ]; then
        make -j"$(ncpu)" MAKEINFO=true > make.log 2>&1 || { grep -E -B2 -A4 ' error|Error [0-9]' make.log | tail -n 80 >&2; exit 1; }
        make install MAKEINFO=true DESTDIR="$out" > install.log 2>&1 || { tail -n 30 install.log >&2; exit 1; }
      else
        make -j"$(ncpu)" MAKEINFO=true all-gas > make.log 2>&1 || { grep -E -B2 -A4 ' error|Error [0-9]' make.log | tail -n 80 >&2; exit 1; }
        make install-gas MAKEINFO=true DESTDIR="$out" > install.log 2>&1 || { tail -n 30 install.log >&2; exit 1; }
      fi )
  done
  local f
  find "$out/toolchain/bin" "$out"/toolchain/*-linux-android*/bin -type f | while IFS= read -r f; do
    if [ "$PLATFORM" = bionic ]; then "$CROSS_STRIP" -s "$f"; else "$CROSS_STRIP" "$f"; fi
  done
}

# Swap the official binutils for ours: bin/<triple>-* (handled in the assemble
# loops) and <triple>/bin/*. Only the names the official NDK ships; anything we
# did not build goes, since the official ones only run on x86_64.
replace_triple_binutils() {
  local out="$BUILD/binutils/out/toolchain" d f
  for d in "$NDK_TOOLCHAIN"/*-linux-android*/bin; do
    [ -d "$d" ] || continue
    find "$d" -maxdepth 1 -type f | while IFS= read -r f; do
      local rel="${f#"$NDK_TOOLCHAIN"/}"
      if [ -f "$out/$rel" ]; then cp "$out/$rel" "$f"; else echo "Removing $rel"; rm -f "$f"; fi
    done
  done
}

# r20/r21 still ship toolchains/<triple>-4.9 with x86_64 binutils: give them ours.
replace_gcc_binutils() {
  local out="$BUILD/binutils/out/toolchain" d f rel
  for d in "$NDK"/toolchains/*-4.9/prebuilt/*; do
    [ -d "$d" ] || continue
    find "$d/bin" "$d"/*-linux-android*/bin -maxdepth 1 -type f 2>/dev/null | while IFS= read -r f; do
      rel="${f#"$d"/}"
      if [ -f "$out/$rel" ]; then cp "$out/$rel" "$f"; else echo "Removing ${f#"$NDK"/}"; rm -f "$f"; fi
    done
  done
}

# --- SPIRV-Tools + shaderc --------------------------------------------------
build_shaderc() {
  log "Building shaderc"
  local SH="$BUILD/shaderc"
  local SHADERC_REF="$(resolve_shaderc_ref)"
  git_fetch "$SHADERC_BASE/shaderc" "$SHADERC_REF" "$SH"
  git_fetch "$SHADERC_BASE/spirv-tools" "$SHADERC_REF" "$SH/third_party/spirv-tools"
  # small_vector.h uses std::alignment_of/std::aligned_storage but never includes
  # <type_traits>, it relied on a transitive include that newer libc++ dropped.
  sed -i 's|#include <cassert>|#include <cassert>\n#include <type_traits>|' "$SH/third_party/spirv-tools/source/util/small_vector.h"
  if [ "$PLATFORM" = bsd ]; then
    # spirv-tools rejects unknown platforms; downgrade to a warning, assume Linux
    sed -i 's/message(FATAL_ERROR "Your platform '\''${CMAKE_SYSTEM_NAME}'\'' is not supported!")/message(WARNING "Your platform '\''${CMAKE_SYSTEM_NAME}'\'' is not supported! Assuming Linux.")\n  add_definitions(-DSPIRV_LINUX)/' "$SH/third_party/spirv-tools/CMakeLists.txt"
  fi
  git_fetch "$SHADERC_BASE/spirv-headers" "$SHADERC_REF" "$SH/third_party/spirv-tools/external/spirv-headers"
  git_fetch "$SHADERC_BASE/glslang" "$SHADERC_REF" "$SH/third_party/glslang"
  if [ "$PLATFORM" = bionic ]; then
    sed -i '/^elseif(UNIX)$/,/^[[:space:]]*endif()$/d' "$SH/third_party/glslang/StandAlone/CMakeLists.txt"
  fi
  # glslang compiles SPIRV/doc.cpp into both libSPIRV and libSPVRemapper.
  # Zig's Elf2 linker loads every archive member,
  # so spirv-remap ends up with two definitions of spv::SourceString.
  # Keep doc.cpp only in SPIRV and make SPVRemapper depend on it; this is the CMake
  # part of upstream glslang 33585c87.
  case "$TARGET" in
    sparc64-*)
      glslang_cmake="$SH/third_party/glslang/SPIRV/CMakeLists.txt"
      sed -i -e '/^[[:space:]]*SPVRemapper\.cpp$/s/$/)/' \
        -e '/^[[:space:]]*doc\.cpp)$/d' \
        -e '/^[[:space:]]*add_library(SPVRemapper .*SPVREMAP_SOURCES/a\
    target_link_libraries(SPVRemapper PRIVATE SPIRV)' \
        "$glslang_cmake"
      if ! grep -q 'target_link_libraries(SPVRemapper PRIVATE SPIRV)' "$glslang_cmake" ||
         grep -q '^[[:space:]]*doc\.cpp)$' "$glslang_cmake" ||
         ! grep -q '^[[:space:]]*SPVRemapper\.cpp)$' "$glslang_cmake"; then
        echo "glslang: failed to patch SPVRemapper for Elf2" >&2
        exit 1
      fi
      ;;
  esac
  # full_static: spirv r24+, shaderc r23+, and only where it applies (r24-beta1's
  # spirv-tools predates it). Without it the shared libraries still build.
  local d p v
  for d in "24:third_party/spirv-tools:spirv" "23::shaderc"; do
    v="${d%%:*}"; d="${d#*:}"; p="$ROOT/patches/ndk/${d#*:}/full_static.patch"
    [ "$NDK_VERSION" -ge "$v" ] || continue
    ( cd "$SH/${d%%:*}" && git init --quiet && { git apply --check "$p" 2>/dev/null && git apply "$p" || true; } && rm -rf .git )
  done
  grep -rlE "distutils|'rU'" --include='*.py' "$SH/third_party" | xargs -r sed -i \
    -e 's/^import distutils\.dir_util$/import os/' \
    -e 's/distutils\.dir_util\.mkpath(\(.*\))$/os.makedirs(\1, exist_ok=True)/' \
    -e "s/mode='rU'/mode='r'/"
  sed -i '/void setAllocator(TPoolAllocator\* a) { allocator = \*a; }/d' "$SH/third_party/glslang/glslang/Include/PoolAlloc.h"
  # old glslang: FreeBSD's cdefs.h defines __fastcall, which riscv64 rejects.
  [ "$PLATFORM" != windows ] && sed -i 's/ __fastcall / /' "$SH/third_party/glslang/glslang/Public/ShaderLang.h" "$SH/third_party/glslang/glslang/MachineIndependent/ShaderLang.cpp"
  # big-endian hosts: glslc writes the SPIR-V words in host byte order, but
  # .spv files are little-endian (Android/Vulkan load them as LE words, and
  # official glslc only runs on LE hosts). Byte-swap binary output there.
  local fc="$SH/glslc/src/file_compiler.cc"
  sed -i 's|^        out->write(compilation_output.data(), compilation_output.size());$|#if defined(__BYTE_ORDER__) \&\& __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__\
        if (std::is_same<CompilationResultType, shaderc::SpvCompilationResult>::value \&\&\
            potential_dependency_info_output.empty()) {\
          std::string le(compilation_output.data(), compilation_output.size());\
          for (size_t i = 0; i + 3 < le.size(); i += 4) {\
            std::swap(le[i], le[i + 3]);\
            std::swap(le[i + 1], le[i + 2]);\
          }\
          out->write(le.data(), le.size());\
        } else\
#endif\
&|' "$fc"
  grep -q '__ORDER_BIG_ENDIAN__' "$fc" \
    || { echo "glslc: binary output write not found in file_compiler.cc" >&2; exit 1; }

  local cflags="" exelink="" shlink=unset
  case "$PLATFORM" in
    # bionic: pre-r24 trees still build -shared libraries, which -static breaks.
    bionic)  exelink="-static $BIONIC_EXE_LDFLAGS"; shlink="" ;;
    linux)    exelink="$CROSS_LDFLAGS"; cflags="$CROSS_CFLAGS"
             [ "$TARGET" = hexagon-linux-musl ] && cflags="-Wno-bitfield-width -Wno-error=bitfield-width $CROSS_CFLAGS" ;;
    bsd)     cflags="-Wno-error=date-time $CROSS_CFLAGS"; exelink="$CROSS_LDFLAGS" ;;
    macos)   cflags="-Wno-error=date-time $CROSS_CFLAGS"; exelink="$CROSS_LDFLAGS" ;;
    windows) exelink="-static-libstdc++ -static-libgcc -pthread"; cflags="-Wno-error=implicit-function-declaration" ;;
  esac
  [ "$shlink" = unset ] && shlink="$exelink"
  # pass CMAKE_OBJCOPY only when the toolchain has one (empty on macos).
  # -fno-rtti/-fno-exceptions match the NDK's own shaderc build, but on the C++
  # flags only: it puts them in both and then needs
  # -Wno-unused-command-line-argument to stop clang complaining about them on the
  # C files. Tests are off, so gtest/effcee/re2 never see them.
  cmake -S "$SH" -B "$SH/build" -G Ninja \
    -DCMAKE_INSTALL_PREFIX="$SH/install" \
    -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_C_FLAGS="$cflags" -DCMAKE_CXX_FLAGS="$cflags -fno-rtti -fno-exceptions" \
    -DCMAKE_EXE_LINKER_FLAGS="$exelink" -DCMAKE_SHARED_LINKER_FLAGS="$shlink" \
    -DCMAKE_CROSSCOMPILING=True -DCMAKE_SYSTEM_NAME="$SYSTEM_NAME" \
    -DCMAKE_C_COMPILER="$CROSS_CC" -DCMAKE_CXX_COMPILER="$CROSS_CXX" -DCMAKE_ASM_COMPILER="$CROSS_CC" \
    -DCMAKE_LINKER="$CROSS_LD" ${CROSS_OBJCOPY:+-DCMAKE_OBJCOPY="$CROSS_OBJCOPY"} -DCMAKE_AR="$CROSS_AR" \
    -DCMAKE_RANLIB="$CROSS_RANLIB" -DCMAKE_STRIP="$CROSS_STRIP" \
    -DPYTHON_EXE="$(command -v python3)" -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    "${EXTRA_CMAKE_FLAGS[@]}"
  cmake --build "$SH/build" --target install
}

# --- CPython dependencies ---------------------------------------------------
# Static archives cross-built into $PYDEPS for the modules the official NDK
# ships and we otherwise lack: zlib, _bz2, _lzma, _ctypes and _uuid. Nothing
# here is found automatically -- PKG_CONFIG=/bin/false (see build_python) keeps
# the host's copies out of a cross build -- so each is wired up explicitly.
#
# Not attempted: nis. zig ships rpcsvc/yp_prot.h only for freebsd and netbsd,
# never for glibc or musl, so there is no header to build it against.
PYDEPS="$BUILD/pydeps"
build_pydeps() {
  log "Building CPython deps (zlib, bzip2, xz, libffi, libuuid) for $TARGET"
  mkdir -p "$PYDEPS/include" "$PYDEPS/lib"
  # -fno-sanitize=undefined: these are prebuilt archives, so the ubsan runtime
  # is never linked in and __ubsan_handle_* would be left undefined.
  # MIPS -mabicalls needs -fPIC (a clang warning otherwise trips zlib's configure).
  # bsd: the stdlib modules are shared objects there and link these archives
  # in, so they must be PIC ("relocation ... recompile with -fPIC" otherwise,
  # which silently drops zlib/_bz2/_lzma).
  local dcf="-fno-sanitize=undefined"
  case "$TARGET" in mips*) dcf="-fPIC $dcf" ;; esac
  [ "$PLATFORM" = bsd ] && case "$dcf" in -fPIC*) ;; *) dcf="-fPIC $dcf" ;; esac

  if [ ! -f "$PYDEPS/lib/libz.a" ]; then
    ( cd "$BUILD"
      fetch_unpack https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.xz /tmp/zlib.tar.xz
      cd zlib-1.3.1
      CC="$CROSS_CC" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" CFLAGS="$dcf" \
        ./configure --prefix="$PYDEPS" --static
      make -j"$(ncpu)" install )
  fi

  if [ ! -f "$PYDEPS/lib/libbz2.a" ]; then
    ( cd "$BUILD"
      fetch_unpack https://www.sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz /tmp/bzip2.tar.gz
      cd bzip2-1.0.8
      make CC="$CROSS_CC" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" CFLAGS="$dcf" libbz2.a
      cp -f libbz2.a "$PYDEPS/lib/"; cp -f bzlib.h "$PYDEPS/include/" )
  fi

  if [ ! -f "$PYDEPS/lib/liblzma.a" ]; then
    ( cd "$BUILD"
      fetch_unpack https://github.com/tukaani-project/xz/releases/download/v5.4.5/xz-5.4.5.tar.gz /tmp/xz.tar.gz
      cd xz-5.4.5
      # xz's bundled config.sub predates several of our triples.
      cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" build-aux/
      # RC/WINDRES: liblzma builds a .rc resource on mingw, and without these
      # libtool feeds compiler flags to the wrong tool ("libtool: error:
      # unrecognised option: '-DHAVE_CONFIG_H'").
      local rcargs=()
      [ "$PLATFORM" = windows ] && rcargs=( RC="$TC/bin/${TARGET}-windres" WINDRES="$TC/bin/${TARGET}-windres" )
      # liblzma only: the CLI tools need more of the host than we can give them.
      ./configure --prefix="$PYDEPS" --build=x86_64-linux-gnu --host="$TARGET" \
        --disable-shared --enable-static --disable-xz --disable-xzdec --disable-lzmadec \
        --disable-lzmainfo --disable-lzma-links --disable-scripts --disable-doc --disable-nls \
        CC="$CROSS_CC" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" CFLAGS="$dcf" \
        "${rcargs[@]}"
      make -j"$(ncpu)" install )
  fi

  if [ ! -f "$PYDEPS/lib/libffi.a" ]; then
    # libffi matches configure.host against <cpu>-<vendor>-<os>, which neither
    # of our triple shapes gives it:
    #   x86-*             its table matches i?86, never a bare "x86"
    #   arm64e-*          its table matches aarch64*, and config.sub keeps arm64e
    #   arm64ec-*         its arm*-*-mingw* entry is the 32-bit ARM backend; Arm64EC
    #                     is the Windows AArch64 one (patches/libffi/0012)
    #   <cpu>-<os>-none   leaves "none" in the OS slot, so *-freebsd* etc. miss
    # Rewrite to the form its table expects. Everything else passes through.
    local ffi_host ffi_cpu ffi_os
    ffi_cpu="${TARGET%%-*}"
    [ "$ffi_cpu" = x86 ] && ffi_cpu=i686
    case "$ffi_cpu" in arm64e|arm64ec) ffi_cpu=aarch64 ;; esac
    case "$TARGET" in
      *-none) ffi_os="$(echo "$TARGET" | cut -d- -f2)"; ffi_host="$ffi_cpu-unknown-$ffi_os" ;;
      *)      ffi_host="$ffi_cpu-${TARGET#*-}" ;;
    esac
    local ffi_cf="$dcf" ffi_args=()
    # zig (linux/bsd): the wrapper adds -c to configure's `cc -Werror -S`
    # hidden-visibility probe, which then fails, so the assembly exports its
    # internal symbols and _ctypes.so cannot link them (R_386_PC32 against
    # __x86.get_pc_thunk.bx, R_390_PC32DBL, ...). Every zig target has it.
    case "$PLATFORM" in linux|bsd) ffi_args+=( libffi_cv_hidden_visibility_attribute=yes ) ;; esac
    # linux: the shared _ctypes.so links this archive in, so it must be PIC
    # (mips and bsd already are, see dcf).
    if [ "$PLATFORM" = linux ]; then case "$ffi_cf" in -fPIC*) ;; *) ffi_cf="-fPIC $ffi_cf" ;; esac; fi
    # NetBSD mips: its cacheflush() is missing from zig's libc stubs; the
    # builtin goes through compiler-rt, which issues sysarch() itself.
    case "$TARGET" in mips*-netbsd-*) ffi_cf="$ffi_cf -DUSE__BUILTIN___CLEAR_CACHE=1" ;; esac
    ( cd "$BUILD"
      fetch_unpack https://github.com/libffi/libffi/releases/download/v3.8.0/libffi-3.8.0.tar.gz /tmp/libffi.tar.gz
      cd libffi-3.8.0
      cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" .
      for p in "$ROOT"/patches/libffi/*.patch; do
        patch -Np1 -i "$p" >/dev/null || { echo "libffi: $(basename "$p") did not apply" >&2; exit 1; }
      done
      ./configure --prefix="$PYDEPS" --build=x86_64-linux-gnu --host="$ffi_host" \
        --disable-shared --enable-static --disable-docs --disable-multi-os-directory \
        CC="$CROSS_CC" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" CFLAGS="$ffi_cf" \
        "${ffi_args[@]}"
      make -j"$(ncpu)" install
      # libffi installs its headers under lib/libffi-*/include on some layouts.
      for h in "$PYDEPS"/lib/libffi-*/include/*.h; do [ -f "$h" ] && cp -f "$h" "$PYDEPS/include/"; done
      : ) || log "libffi did not build for $TARGET; _ctypes will be absent"
  fi

  # libuuid: linux and bionic only -- BSD and macOS get _uuid from libc
  # (uuid_create), windows from rpcrt4. Optional like libffi.
  case "$PLATFORM" in
    linux|bionic)
      if [ ! -f "$PYDEPS/lib/libuuid.a" ]; then
        ( cd "$BUILD"
          fetch_unpack https://mirrors.edge.kernel.org/pub/linux/utils/util-linux/v2.39/util-linux-2.39.3.tar.xz /tmp/util-linux.tar.xz
          cd util-linux-2.39.3
          cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" config/
          ./configure --prefix="$PYDEPS" --build=x86_64-linux-gnu --host="$TARGET" \
            --disable-shared --enable-static --disable-all-programs --enable-libuuid \
            --disable-nls --without-python --without-systemd --without-udev \
            CC="$CROSS_CC" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" CFLAGS="$dcf"
          make -j"$(ncpu)" install ) \
        || log "libuuid did not build for $TARGET; _uuid will be absent"
      fi ;;
  esac
}

# --- CPython (cross-compiled for every host, windows included) --------------
# windows builds the msys2-contrib cpython-mingw fork (vanilla CPython can't
# build under mingw); every other host uses the upstream tarball.
build_python() {
  log "Building Python 3.11.4"
  ( cd "$BUILD"
    if [ "$PLATFORM" = windows ]; then
      # mingw-v3.11.4 branch = CPython 3.11.4 + msys2 mingw patches; its
      # generated configure is stale, regenerated via autoreconf below.
      fetch_unpack "https://codeload.github.com/msys2-contrib/cpython-mingw/tar.gz/refs/heads/mingw-v3.11.4" /tmp/python.tar.gz
      rm -rf python; mv cpython-mingw-mingw-v3.11.4 python
    else
      fetch_unpack https://www.python.org/ftp/python/3.11.4/Python-3.11.4.tar.xz /tmp/python.tar.xz
      rm -rf python; mv Python-3.11.4 python
    fi
    cd python
    # bsd/macos: upstream configure refuses cross builds to hosts it does not
    # know ("cross build not supported"). Let them through: ac_sys_system comes
    # from $HOST_NAME (empty -> generic platform), the platform tag takes any
    # cpu (arm* folded to arm), and with no MODULE_BUILDTYPE default setup.py
    # builds the stdlib modules as shared objects.
    case "$PLATFORM" in bsd|macos)
      sed -i '0,/^\t\tMACHDEP="unknown"$/{/^\t\tMACHDEP="unknown"$/d}' configure
      sed -i '0,/^\t\tas_fn_error \$? "cross build not supported for \$host" "\$LINENO" 5$/s//\t\tac_sys_system=$HOST_NAME/' configure
      sed -i '/^\t\tMACHDEP="unknown"$/{N;s/^\t\tMACHDEP="unknown"\n\t\tas_fn_error \$? "cross build not supported for \$host" "\$LINENO" 5$/\t\t:/}' configure
      sed -i 's/^\t_PYTHON_HOST_PLATFORM="\$MACHDEP\${_host_cpu:+-\$_host_cpu}"$/\tcase "$host_cpu" in arm*) _host_cpu=arm ;; *) _host_cpu=$host_cpu ;; esac\n&/' configure
      sed -i -e 's/^    MODULE_BUILDTYPE=static ;; #($/    : ;; #(/' \
             -e 's/^    MODULE_BUILDTYPE=\${MODULE_BUILDTYPE:-shared}$/    :/' configure
      if grep -q 'cross build not supported' configure || grep -q 'MODULE_BUILDTYPE=\${MODULE_BUILDTYPE' configure \
         || [ "$(grep -c 'ac_sys_system=\$HOST_NAME\|_host_cpu=arm ;;' configure)" != 2 ]; then
        echo "python: configure cross-build edits did not apply" >&2; exit 1
      fi ;;
    esac
    # OpenBSD: thread_pthread.h calls getthrid() under #ifdef __OpenBSD__ (not a
    # HAVE_ knob); zig's headers don't declare it, so inject a forward decl.
    if [ "$SYSTEM_NAME" = OpenBSD ]; then
      sed -i 's|#elif defined(__OpenBSD__)|#elif defined(__OpenBSD__)\n    extern pid_t getthrid(void); /* not in zig cross headers */|' Python/thread_pthread.h
    fi
    # bionic: configure sets HAVE_SEM_CLOCKWAIT but bionic only ships
    # sem_clockwait from API 30. Supply an implementation for API < 30 by
    # including it into thread_pthread.h (its only user). It goes here, not via a
    # global -include, because the header pulls system headers and CPython
    # requires Python.h before any system header, thread_pthread.h is included
    # well after Python.h, so the ordering stays correct.
    if [ "$PLATFORM" = bionic ]; then
      cp "$ROOT/patches/bionic/python3/sem_clockwait.h" Python/sem_clockwait.h
      sed -i '1i #include "sem_clockwait.h"' Python/thread_pthread.h
      # getrandom: bionic declares it only from API 28, but configure finds it in
      # libc.a and sets HAVE_GETRANDOM. Below 28, take the raw syscall path.
      sed -i 's|^#include "pycore_fileutils.h".*|&\n#if __ANDROID_API__ < 28\n#undef HAVE_GETRANDOM\n#define HAVE_GETRANDOM_SYSCALL 1\n#endif|' Python/bootstrap_hash.c
      # expat has the same split. r26+ headers still declare getrandom below 28
      # (availability attributes), r25's #if-guard it away and expat fails to
      # compile, so send it down its syscall path too.
      sed -i '0,/^#.*include.*expat_config\.h.*/s||&\n#if __ANDROID_API__ < 28\n#undef HAVE_GETRANDOM\n#define HAVE_SYSCALL_GETRANDOM 1\n#endif|' Modules/expat/xmlparse.c
      grep -q 'define HAVE_SYSCALL_GETRANDOM 1' Modules/expat/xmlparse.c \
        || { echo "expat: expat_config.h include not found in xmlparse.c" >&2; exit 1; }
      # close_range: bionic ships it from API 34, but configure enables
      # HAVE_CLOSE_RANGE, so its callers (fileutils.c, _posixsubprocess.c) fail to
      # compile below 34. Inject a syscall-backed impl right after each caller's
      # Python.h (so it follows Python's feature macros). grep tracks the caller
      # set across CPython versions.
      cr="$ROOT/patches/bionic/python3/close_range.h"
      grep -rl 'close_range(' Python Modules 2>/dev/null | while IFS= read -r f; do
        sed -i "s|#include \"Python.h\"|#include \"Python.h\"\n#include \"$cr\"|" "$f"
      done
      # libc_compat: aggregate shim for ctermid, futimes, lutimes, fexecve,
      # and posix_spawn.  Each function is either missing from bionic entirely
      # (ctermid) or hidden from headers below its API level (futimes/lutimes
      # at API<26, posix_spawn at API<28) or suppressed by CPython's _POSIX_C_SOURCE
      # (fexecve).  Inject the compat header after Python.h in every file that
      # references one of the affected functions.
      lc="$ROOT/patches/bionic/python3/libc_compat.h"
      for fn in ctermid futimes lutimes fexecve posix_spawn preadv2 pwritev2 copy_file_range getloadavg shm_open wait3; do
        grep -rl "${fn}(" Python Modules 2>/dev/null | while IFS= read -r f; do
          grep -qF "$lc" "$f" && continue
          sed -i -E "s|#include [<\"]Python.h[>\"]|&\n#include \"$lc\"|" "$f"
        done
      done
    fi
    # windows: _uuidmodule.c wraps rpcrt4's UuidCreate, but configure sets
    # have_uuid only from a libuuid/BSD-uuid.h probe, so the module is reported
    # missing. Seed the answer instead; py_cv_module__uuid cannot do it, since
    # PY_STDLIB_MOD overwrites any value but n/a.
    if [ "$PLATFORM" = windows ]; then
      sed -i 's|^PY_STDLIB_MOD(\[_uuid\],|have_uuid=yes\nLIBUUID_LIBS="-lrpcrt4"\nPY_STDLIB_MOD([_uuid],|' configure.ac
      grep -q '^LIBUUID_LIBS="-lrpcrt4"' configure.ac \
        || { echo "_uuid: PY_STDLIB_MOD([_uuid], ...) not found in configure.ac" >&2; exit 1; }
      # arm64ec: the fork's PYD_PLATFORM_TAG map has no entry for it, so the
      # extensions install as *.cpython-311.pyd while python.exe only looks for
      # *.cp311-.pyd / *.pyd, and zlib, _struct, _bz2, ... fail to import.
      sed -i 's|^  armv7-\*-mingw\*)$|  arm64ec-*-mingw*)\n    PYD_PLATFORM_TAG+="mingw_arm64ec"\n    ;;\n&|' configure.ac
      grep -q 'PYD_PLATFORM_TAG+="mingw_arm64ec"' configure.ac \
        || { echo "PYD_PLATFORM_TAG: armv7 case not found in configure.ac" >&2; exit 1; }
    fi
    # windows: regenerate configure from the patched configure.ac
    [ "$PLATFORM" = windows ] && autoreconf -vfi
    # newer config.sub/config.guess (exotic triples); after autoreconf, which
    # would otherwise overwrite them
    cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" "$PWD/"
    mkdir -p build
    if [ "$PLATFORM" = linux ]; then
      cat > config.site <<'EOF'
ac_cv_file__dev_ptmx=no
ac_cv_file__dev_ptc=no
ac_cv_func_setgid=no
ac_cv_func_setresgid=no
ac_cv_func_setresuid=no
ac_cv_func_setreuid=no
ac_cv_func_setregid=no
ac_cv_func_setuid=no
ac_cv_func_seteuid=no
ac_cv_func_setfsgid=no
ac_cv_func_setfsuid=no
ac_cv_func_setegid=no
ac_cv_func_getloadavg=no
ac_cv_have_decl_getloadavg=no
EOF
    else
      cat > config.site <<'EOF'
ac_cv_file__dev_ptmx=no
ac_cv_file__dev_ptc=no
EOF
    fi
    # _posixshmem: shm_open/shm_unlink come from our shim.
    [ "$PLATFORM" = bionic ] && printf '%s\n' ac_cv_header_spawn_h=no "ac_cv_search_shm_open='none required'" ac_cv_func_shm_open=yes ac_cv_func_shm_unlink=yes >> config.site
    # macos: configure defines HAVE_SENDFILE, but the prototype is hidden without
    # _DARWIN_C_SOURCE; mkfifoat/mknodat pull in compiler-rt availability checks.
    # Host tools need none, so disable all three.
    [ "$PLATFORM" = macos ] && printf 'ac_cv_func_sendfile=no\nac_cv_func_mkfifoat=no\nac_cv_func_mknodat=no\n' >> config.site
    # OpenBSD: configure link tests pass (zig's libc is musl-derived) but these
    # are wrong/absent on OpenBSD, so force CPython's fallbacks: memrchr (not
    # declared), sendfile (BSD ABI), getrandom (use getentropy), posix_fadvise/
    # posix_fallocate (absent).
    if [ "$SYSTEM_NAME" = OpenBSD ]; then
      printf 'ac_cv_func_memrchr=no\nac_cv_func_sendfile=no\nac_cv_func_getrandom=no\nac_cv_func_posix_fadvise=no\nac_cv_func_posix_fallocate=no\n' >> config.site
    fi
    # FreeBSD: openpty/forkpty live in libutil, whose soname moves between
    # releases (.so.9 on 14, .so.10 on 15); host tools do not need ptys.
    [ "$SYSTEM_NAME" = FreeBSD ] && printf "ac_cv_func_openpty=no\nac_cv_func_forkpty=no\nac_cv_lib_util_openpty=no\nac_cv_lib_util_forkpty=no\nac_cv_search_login_tty=no\nac_cv_func_login_tty=no\n" >> config.site
    # r20 bionic links with GNU ld: -static with -export-dynamic gets a glibc PT_INTERP
    [ "$PLATFORM" = bionic ] && [ "$NDK_VERSION" = 20 ] && echo 'LINKFORSHARED=" "' >> config.site
    # NetBSD: memfd_create is Linux-only, and dup3 is exported as __dup3100 which
    # zig's libc stubs lack; both break the interpreter link. Use the fallbacks.
    if [ "$SYSTEM_NAME" = NetBSD ]; then
      printf 'ac_cv_func_memfd_create=no\nac_cv_func_dup3=no\n' >> config.site
    fi
    # Link every stdlib extension into the interpreter instead of emitting .so:
    # force MODULE_BUILDTYPE=static and point MODULES_SETUP_STDLIB at Setup.stdlib
    # (as the wasm path does) so setup.py builds nothing shared. Needed when the
    # interpreter is a static executable with no working dlopen at runtime:
    #  - linux/musl: zig's musl is static-only.
    #  - bionic:     host tools are linked -static.
    force_static_modules=no
    [ "$PLATFORM" = bionic ] && force_static_modules=yes
    case "$TARGET" in *musl*) [ "$PLATFORM" = linux ] && force_static_modules=yes ;; esac
    # sparc64: zig's own linker (lld cannot link it) emits extension .so files that crash on dlopen
    case "$TARGET" in sparc64-*) force_static_modules=yes ;; esac
    if [ "$force_static_modules" = yes ]; then
      sed -i '/^case \$host_cpu in #(/,/^esac$/c\
MODULE_BUILDTYPE=static
' configure
      sed -i 's#^\([[:space:]]*\)MODULES_SETUP_STDLIB=$#\1MODULES_SETUP_STDLIB=Modules/Setup.stdlib#' configure
      # _ctypes is not in 3.11's Setup.stdlib, so setup.py still builds it as
      # a .so the static interpreter cannot load ("libdl.a is a stub"). Build it
      # in via Setup.local (makesetup reads it; setup.py then skips the module).
      # bionic: older NDKs keep dlopen() & co. only in libdl.a, which r28 and
      # r28-beta3 ship as LLVM bitcode lld cannot read. A static executable
      # cannot load libraries anyway, so link failing stubs instead.
      if [ -f "$PYDEPS/lib/libffi.a" ]; then
        local ctypes_dl=""
        if [ "$PLATFORM" = bionic ]; then
          cp "$ROOT/patches/bionic/python3/dl_static.c" Modules/_ctypes/dl_static.c
          ctypes_dl=" _ctypes/dl_static.c"
        fi
        printf '*static*\n_ctypes _ctypes/_ctypes.c _ctypes/callbacks.c _ctypes/callproc.c _ctypes/stgdict.c _ctypes/cfield.c%s -I%s/include -L%s/lib -lffi -DHAVE_FFI_PREP_CIF_VAR -DHAVE_FFI_PREP_CLOSURE_LOC -DHAVE_FFI_CLOSURE_ALLOC\n' \
          "$ctypes_dl" "$PYDEPS" "$PYDEPS" > Modules/Setup.local
      fi
      # ctypes.pythonapi is PyDLL(None), i.e. dlopen(NULL), which fails without
      # a dynamic loader and would make `import ctypes` itself fail.
      sed -i 's/^    pythonapi = PyDLL(None)$/    try:\n        pythonapi = PyDLL(None)\n    except OSError:  # NDK: static interpreter, no dlopen()\n        pythonapi = None/' Lib/ctypes/__init__.py
      grep -q 'NDK: static interpreter, no dlopen()' Lib/ctypes/__init__.py \
        || { echo "ctypes: pythonapi = PyDLL(None) not found" >&2; exit 1; }
    fi
    # linux/bsd (zig): neuter setup.py's add_cross_compiling_paths() and
    # add_multiarch_paths(). Their `$(CC) -E -v` / `$(CC) -print-multiarch`
    # probes leak the host's /usr/include (and /usr/include/<multiarch>) into
    # the cross build, breaking every extension. The multiarch one only bites
    # when the target's multiarch dir exists on the runner, i.e. x86_64-linux-gnu.
    # zig resolves its own sysroot internally, so drop both. macos/mingw report
    # correct sysroots and keep them.
    case "$PLATFORM" in
      linux|bsd) sed -i 's/^\( *\)def \(add_cross_compiling_paths\|add_multiarch_paths\)(self):/\1def \2(self):\n\1    return  # NDK: zig embeds its sysroot; host \/usr\/include must not leak in/' setup.py
                 [ "$(grep -c 'host /usr/include must not leak in' setup.py)" = 2 ] \
                   || { echo "setup.py: path probes not neutered" >&2; exit 1; } ;;
    esac

    # PKG_CONFIG=/bin/false: host pkg-config reports x86_64-linux libs and would
    # wrongly enable modules (zlib/_lzma/_uuid/...) the cross sysroot lacks.
    local args=( --prefix="$PWD/build" --build=x86_64-linux-gnu --host="$TARGET"
                 --with-build-python --without-ensurepip
                 CONFIG_SITE=config.site TARGET="$TARGET" PKG_CONFIG=/bin/false
                 CC="$CROSS_CC" AS="$CROSS_CC" CXX="$CROSS_CXX" LD="$CROSS_LD" OBJCOPY="$CROSS_OBJCOPY"
                 READELF="$NDK_READELF" LLVM_PROFDATA="$NDK_LLVM_BIN/llvm-profdata"
                 AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" STRIP="$CROSS_STRIP" )
    # mingw is a shared build (libpython3.11.dll); every other host is static.
    if [ "$PLATFORM" != windows ]; then
      args+=( --disable-shared --disable-ipv6 --without-readline LDSHARED="$CROSS_CC -shared -fPIC"
              _PYTHON_HOST_PLATFORM="$TARGET" )
    fi
    # _ctypes_test: test-only, unused.
    args+=( py_cv_module__ctypes_test=n/a )
    # zlib/_bz2/_lzma: configure's pkg-config fallback reads these pairs, so the
    # archives build_pydeps made are picked up without anything reaching the
    # global CPPFLAGS. LZMA_API_STATIC: on windows lzma.h decorates its API
    # __declspec(dllimport) unless told the library is static.
    local lzma_cf="-I$PYDEPS/include"
    [ "$PLATFORM" = windows ] && lzma_cf="$lzma_cf -DLZMA_API_STATIC"
    args+=( ZLIB_CFLAGS="-I$PYDEPS/include"    ZLIB_LIBS="-L$PYDEPS/lib -lz"
            BZIP2_CFLAGS="-I$PYDEPS/include"   BZIP2_LIBS="-L$PYDEPS/lib -lbz2"
            LIBLZMA_CFLAGS="$lzma_cf"          LIBLZMA_LIBS="-L$PYDEPS/lib -llzma" )
    # _ctypes has no such pair, and LIBFFI_INCLUDEDIR cannot be passed in:
    # configure overwrites it from the (disabled) pkg-config. setup.py falls
    # back to searching inc_dirs/lib_dirs, which it builds from the Makefile's
    # CPPFLAGS -I and LDFLAGS -L. The -L is already there; supply the -I.
    # bionic: some NDK kernel headers (r28-beta2 asm/swab.h) use plain asm(),
    # which is not a keyword under CPython's -std=c11.
    local py_cpp="-I$PYDEPS/include"; [ "$PLATFORM" = bionic ] && py_cpp="$py_cpp -Dasm=__asm__"
    args+=( CPPFLAGS="$py_cpp" )
    case "$PLATFORM" in
      bionic) # grp/pwd n/a below API 26.
              local grpna=""; [ "$API" -lt 26 ] && grpna="py_cv_module_grp=n/a"
              local pwdna=""; [ "$API" -lt 26 ] && pwdna="py_cv_module_pwd=n/a"
              # Stub LIBC_N version script for 32-bit ARM __aeabi_* symbols.
              # Disable test .so modules: -static + i686 libc.a non-PIC conflict.
              local testna="py_cv_module__testimportmultiple=n/a py_cv_module__testmultiphase=n/a py_cv_module_xxlimited=n/a py_cv_module_xxlimited_35=n/a"
              local ndk_vs=""
              case "$TARGET" in arm-*|armv7a-*|armv7l-*)
                ndk_vs="$PWD/ndk_version.map"
                [ -f "$ndk_vs" ] || printf '%s\n' 'LIBC_N { };' > "$ndk_vs"
                ndk_vs="-Wl,--version-script=$ndk_vs"
              esac
              args+=( TOOLCHAIN="$TC" API="$API"
                      LD_LIBRARY_PATH="$TC/sysroot/usr/lib/$TARGET"
                      LDFLAGS="-L$PYDEPS/lib -static $ndk_vs $BIONIC_EXE_LDFLAGS"
                      $grpna $pwdna $testna ) ;;
      linux)   args+=( CFLAGS="-Wno-error=date-time $CROSS_CFLAGS"
                      CXXFLAGS="-Wno-error=date-time $CROSS_CFLAGS"
                      LDFLAGS="-L$PYDEPS/lib $CROSS_LDFLAGS" ) ;;
      bsd)    # -fPIC: configure omits CCSHARED for the "unknown" platform tag,
              # so the shared stdlib .so fail to link (R_AARCH64_* "recompile
              # with -fPIC"); build everything PIC. OpenBSD: -D_BSD_SOURCE
              # restores BSD visibility hidden when CPython sets _POSIX_C_SOURCE.
              # nis: OpenBSD dropped YP/NIS (no rpcsvc/yp_prot.h), so mark n/a.
              local obsd="" nisna=""
              if [ "$SYSTEM_NAME" = OpenBSD ]; then obsd="-D_BSD_SOURCE"; nisna="py_cv_module_nis=n/a"; fi
              # LINKFORSHARED: for the same "unknown" platform configure leaves it
              # empty, so python3 exports no Py* symbols and every lib-dynload
              # module (_struct, _posixsubprocess, ...) fails to load.
              args+=( CFLAGS="-fPIC -Wno-error=date-time $obsd $CROSS_CFLAGS"
                      CXXFLAGS="-fPIC -Wno-error=date-time $obsd $CROSS_CFLAGS"
                      LDFLAGS="-L$PYDEPS/lib $CROSS_LDFLAGS" $nisna
                      LINKFORSHARED="-Wl,--export-dynamic" ) ;;
      macos)  # _DARWIN_C_SOURCE: expose BSD extensions masked by _POSIX_C_SOURCE.
              # LDSHARED -bundle -undefined dynamic_lookup: defer Python API
              # symbols to the interpreter at dlopen().
              args+=( CFLAGS="-D_DARWIN_C_SOURCE -Wno-error=date-time $CROSS_CFLAGS"
                      CXXFLAGS="-D_DARWIN_C_SOURCE -Wno-error=date-time $CROSS_CFLAGS"
                      LDFLAGS="-L$PYDEPS/lib $CROSS_LDFLAGS"
                      LDSHARED="$CROSS_CC -bundle -undefined dynamic_lookup" ) ;;
      windows) # mingw shared interpreter. Static the compiler runtime so
               # python.exe/.dll don't drag in llvm-mingw DLLs; i686 wants
               # --large-address-aware. WINDRES compiles the PC/*.rc resources
               # (off-PATH, so pass it explicitly). -Wno-incompatible-pointer-
               # types: semaphore.c mispasses int*/long* on every mingw target.
               local laa=""; [ "$TARGET" = i686-w64-mingw32 ] && laa=" -Wl,--large-address-aware"
               args+=( --enable-shared
                       CFLAGS="-O2 -Wno-error=implicit-function-declaration -Wno-error=date-time -Wno-incompatible-pointer-types"
                       CXXFLAGS="-O2 -Wno-error=implicit-function-declaration -Wno-error=date-time -Wno-incompatible-pointer-types"
                       LDFLAGS="-L$PYDEPS/lib -static-libstdc++ -static-libgcc$laa"
                       LDSHARED="$CROSS_CC -shared"
                       WINDRES="$TC/bin/${TARGET}-windres" ) ;;
    esac
    ./configure "${args[@]}" || { grep -E -B2 -A6 'error|undefined' config.log | tail -n 120 >&2; exit 1; }
    # windows: sharedmods links .pyd against -lpython3.11 but doesn't depend on
    # the import lib, so under -j it races. Build the DLL (and its import lib)
    # first.
    [ "$PLATFORM" = windows ] && make -j"$(ncpu)" libpython3.11.dll
    make -j"$(ncpu)" build_all 2>&1 | tee build_all.log
    [ "${PIPESTATUS[0]}" = 0 ] || exit 1
    # setup.py only warns when stdlib extensions fail to build; a python3
    # without _struct/zlib/... breaks ndk-stack and every script, so fail here
    # when one of those is missing. linux/bsd only. _ctypes counts whenever
    # libffi built (hexagon has no libffi port).
    if [ "$PLATFORM" = linux ] || [ "$PLATFORM" = bsd ]; then
      local failed req="_struct zlib binascii _posixsubprocess select math _json _bz2 _lzma"
      [ -f "$PYDEPS/lib/libffi.a" ] && req="$req _ctypes"
      failed="$(awk '/^Failed to build these modules:/{f=1;next} f&&!NF{f=0} f' build_all.log)"
      for m in $req; do
        if printf '%s\n' $failed | grep -qx "$m"; then
          echo "python: required stdlib module $m failed to build:" >&2
          echo "$failed" >&2; exit 1
        fi
      done
    fi
    # bsd: the modules are dlopen()ed against the interpreter's own symbols.
    # (capture first: grep -q in the pipe would trip pipefail via SIGPIPE)
    if [ "$PLATFORM" = bsd ] && ! grep -qw PyModule_Create2 <<<"$("$NDK_READELF" --dyn-symbols -W python)"; then
      echo "python: interpreter does not export the C API (LINKFORSHARED); lib-dynload modules would not load" >&2
      exit 1
    fi
    make install
  )
}

# --- CPython 2.7 (only for NDKs that still ship it, e.g. r24) ----------------
# The official NDK carries a Python 2.7 in prebuilt/<host> next to the
# toolchain's python3 (ndk-stack runs on it), so rebuild it for every host.
# windows applies msys2's last mingw-w64-python2 patch set (2.7.18-8) from
# patches/windows/python2. Cross-compiling 2.7
# needs a python2.7 of the same version on the build machine (setup.py and
# pgen run on it), so one is built natively first.
PY2_VERSION=2.7.18
build_python2() {
  NEED_PY2=no
  [ -d "$LINUX_NDK/prebuilt/linux-x86_64/lib/python2.7" ] || return 0
  NEED_PY2=yes
  log "Building Python $PY2_VERSION"
  ( cd "$BUILD"
    fetch_unpack "https://www.python.org/ftp/python/$PY2_VERSION/Python-$PY2_VERSION.tar.xz" /tmp/python2.tar.xz
    rm -rf python2-src; mv "Python-$PY2_VERSION" python2-src

    # build python2.7, put on PATH for configure's PYTHON_FOR_BUILD probe
    if [ ! -x "$BUILD/python2-host/bin/python2.7" ]; then
      rm -rf python2-native; cp -a python2-src python2-native
      ( cd python2-native
        CC=/usr/bin/cc ./configure --prefix="$BUILD/python2-host" --without-ensurepip
        make -j"$(ncpu)" && make install ) > "$BUILD/python2-host.log" 2>&1 \
        || { tail -40 "$BUILD/python2-host.log" >&2; exit 1; }
    fi
    export PATH="$BUILD/python2-host/bin:$PATH"

    rm -rf python2; cp -a python2-src python2
    cd python2
    if [ "$PLATFORM" = windows ]; then
      # created by the patches
      rm -f Misc/config_mingw Misc/cross_mingw32 Misc/python-config.sh.in \
            Misc/python-config-u.sh.in Python/fileblocks.c Lib/list2cmdline.py
      for p in "$ROOT"/patches/windows/python2/*.patch; do
        patch -Nbp1 -i "$p" >/dev/null || { echo "python2: $(basename "$p") did not apply" >&2; exit 1; }
      done
      autoreconf -vfi
      touch Include/graminit.h Python/graminit.c Parser/Python.asdl Parser/asdl.py \
            Parser/asdl_c.py Include/Python-ast.h Python/Python-ast.c
      echo '""' > Parser/pgen.stamp
      # libffi from build_pydeps; zlib too. expat stays bundled.
      rm -r Modules/zlib Modules/_ctypes/darwin* Modules/_ctypes/libffi*
      # Lib/plat-win32 regen reads ${MINGW_PREFIX}/include/stddef.h
      export MINGW_PREFIX="$TC/generic-w64-mingw32"
    fi
    # Our own fixes: patches/common/python2/*.patch, then
    # patches/<platform>/python2/*.patch, and on windows
    # patches/windows/python2/custom/ on top of msys2's set. 2.7.18 is final,
    # so these are plain patches rather than guarded seds.
    local pdir="$ROOT/patches/$PLATFORM/python2"; [ "$PLATFORM" = windows ] && pdir="$pdir/custom"
    for p in "$ROOT"/patches/common/python2/*.patch "$pdir"/*.patch; do
      [ -f "$p" ] || continue
      patch -Np1 -i "$p" >/dev/null || { echo "python2: $(basename "$p") did not apply" >&2; exit 1; }
    done
    cp "$ROOT/config/config.sub" "$ROOT/config/config.guess" "$PWD/"
    printf 'ac_cv_file__dev_ptmx=no\nac_cv_file__dev_ptc=no\nac_cv_buggy_getaddrinfo=no\n' > config.site
    [ "${SYSTEM_NAME:-}" = FreeBSD ] && printf "ac_cv_func_openpty=no\nac_cv_func_forkpty=no\nac_cv_lib_util_openpty=no\nac_cv_lib_util_forkpty=no\nac_cv_search_login_tty=no\nac_cv_func_login_tty=no\n" >> config.site
    # r20 bionic links with GNU ld: -static with -export-dynamic gets a glibc PT_INTERP
    [ "$PLATFORM" = bionic ] && [ "$NDK_VERSION" = 20 ] && echo 'LINKFORSHARED=" "' >> config.site
    # static interpreters (musl, bionic) cannot load extension .so: build the
    # stdlib modules in via Setup.local (setup.py then skips them).
    local force_static_modules=no
    [ "$PLATFORM" = bionic ] && force_static_modules=yes
    case "$TARGET" in *musl*) [ "$PLATFORM" = linux ] && force_static_modules=yes ;; esac
    # sparc64: zig's own linker (lld cannot link it) emits extension .so files that crash on dlopen
    case "$TARGET" in sparc64-*) force_static_modules=yes ;; esac
    if [ "$force_static_modules" = yes ]; then
      {
        echo '*static*'
        sed -nE 's/^#((array|cmath|math|_struct|time|operator|_random|_collections|_heapq|itertools|strop|_functools|_elementtree|datetime|_bisect|unicodedata|_locale|_io|fcntl|spwd|grp|select|mmap|_csv|crypt|termios|resource|audioop|_md5|_sha|_sha256|_sha512|syslog|binascii|parser|cStringIO|cPickle|pyexpat|_multibytecodec|_codecs_(cn|hk|iso2022|jp|kr|tw))[[:space:]].*)$/\1/p' Modules/Setup.dist
        echo '_socket socketmodule.c'
        echo "zlib zlibmodule.c -I$PYDEPS/include -L$PYDEPS/lib -lz"
        echo "bz2 bz2module.c -I$PYDEPS/include -L$PYDEPS/lib -lbz2"
        echo '_json _json.c'
        echo 'future_builtins future_builtins.c'
        echo '_lsprof _lsprof.c rotatingtree.c'
        echo '_hotshot _hotshot.c'
        echo '_multiprocessing _multiprocessing/multiprocessing.c _multiprocessing/socket_connection.c _multiprocessing/semaphore.c -I$(srcdir)/Modules/_multiprocessing'
        if [ -f "$PYDEPS/lib/libffi.a" ]; then
          # bionic: failing dlopen() & co. stubs, as for python3.
          local ctypes_dl=""
          if [ "$PLATFORM" = bionic ]; then
            cp "$ROOT/patches/bionic/python3/dl_static.c" Modules/_ctypes/dl_static.c
            ctypes_dl=" _ctypes/dl_static.c"
          fi
          echo "_ctypes _ctypes/_ctypes.c _ctypes/callbacks.c _ctypes/callproc.c _ctypes/stgdict.c _ctypes/cfield.c$ctypes_dl -I$PYDEPS/include -L$PYDEPS/lib -lffi"
        fi
      } > Modules/Setup.local
      sed -i -e '/^cmath /s/ _math\.c//' -e 's/-DXML_POOR_ENTROPY=1/-DXML_POOR_ENTROPY/' Modules/Setup.local
      case "$PLATFORM-$TARGET" in linux-*musl*) ;; linux-*) sed -i '/^crypt /d' Modules/Setup.local ;; esac
      case "$PLATFORM" in linux|bionic) ;; *) sed -i '/^spwd /d' Modules/Setup.local ;; esac
      if [ "$PLATFORM" = bionic ]; then
        sed -i '/^spwd /d; /^crypt /d' Modules/Setup.local
        # r21 and older: ftime links but sys/timeb.h is gone.
        echo ac_cv_func_ftime=no >> config.site
        # getgrent() & co. and nl_langinfo() arrived in API 26.
        if [ "$API" -lt 26 ]; then
          sed -i '/^grp /d' Modules/Setup.local
          echo ac_cv_header_langinfo_h=no >> config.site
        fi
      fi
      sed -i 's/^    pythonapi = PyDLL(None)$/    try:\n        pythonapi = PyDLL(None)\n    except OSError:  # NDK: static interpreter, no dlopen()\n        pythonapi = None/' Lib/ctypes/__init__.py
    fi

    # build != host even for x86_64-linux-gnu, or setup.py uses this machine's headers.
    # our libffi, never the bundled copy (absent on Windows)
    [ -f "$PYDEPS/lib/libffi.a" ] && export LIBFFI_INCLUDEDIR="$PYDEPS/include"
    local args=( --prefix="$PWD/build" --build=x86_64-unknown-linux-gnu --host="$TARGET" --with-system-ffi
                 --without-ensurepip --with-threads
                 CONFIG_SITE=config.site PKG_CONFIG=/bin/false
                 CC="$CROSS_CC" CXX="$CROSS_CXX" AR="$CROSS_AR" RANLIB="$CROSS_RANLIB"
                 STRIP="$CROSS_STRIP" READELF="$NDK_READELF"
                 CPPFLAGS="-I$PYDEPS/include" )
    case "$PLATFORM" in
      windows) # as msys2's PKGBUILD; tzset/semaphores/getlogin probes misdetect
               export ac_cv_working_tzset=no ac_cv_posix_semaphores_enabled=no \
                      ac_cv_broken_sem_getvalue=no ac_cv_func_getlogin=no
               export MSYSTEM=MINGW
               local laa=""; [ "$TARGET" = i686-w64-mingw32 ] && laa=" -Wl,--large-address-aware"
               args+=( --enable-shared
                       CFLAGS="-O2 -fwrapv -D__USE_MINGW_ANSI_STDIO=1 -Wno-incompatible-function-pointer-types -Wno-incompatible-pointer-types -Wno-int-conversion -Wno-error=implicit-function-declaration"
                       LDFLAGS="-L$PYDEPS/lib -static-libgcc$laa"
                       WINDRES="$TC/bin/${TARGET}-windres" ) ;;
      linux)   args+=( CFLAGS="-fwrapv -Wno-error=date-time -Wno-incompatible-function-pointer-types -Wno-int-conversion $CROSS_CFLAGS"
                       LDFLAGS="-L$PYDEPS/lib $CROSS_LDFLAGS" ) ;;
      bsd)     # as for python3: PIC throughout, and export the interpreter's
               # symbols to the shared stdlib modules.
               local obsd=""; [ "$SYSTEM_NAME" = OpenBSD ] && obsd="-D_BSD_SOURCE"
               args+=( CFLAGS="-fPIC -fwrapv -Wno-error=date-time -Wno-incompatible-function-pointer-types -Wno-int-conversion $obsd $CROSS_CFLAGS"
                       LDFLAGS="-L$PYDEPS/lib $CROSS_LDFLAGS"
                       LDSHARED="$CROSS_CC -shared"
                       LINKFORSHARED="-Wl,--export-dynamic" ) ;;
      macos)   # as for python3: modules resolve Python symbols at dlopen().
               args+=( CFLAGS="-D_DARWIN_C_SOURCE -fwrapv -Wno-error=date-time -Wno-incompatible-function-pointer-types -Wno-int-conversion $CROSS_CFLAGS"
                       LDFLAGS="-L$PYDEPS/lib $CROSS_LDFLAGS"
                       LDSHARED="$CROSS_CC -bundle -undefined dynamic_lookup" ) ;;
      bionic)  # static like python3; LIBC_N stub version script on 32-bit ARM.
               local ndk_vs=""
               case "$TARGET" in arm-*|armv7a-*|armv7l-*)
                 ndk_vs="$PWD/ndk_version.map"
                 printf '%s\n' 'LIBC_N { };' > "$ndk_vs"
                 ndk_vs="-Wl,--version-script=$ndk_vs"
               esac
               args+=( CFLAGS="-fwrapv -Wno-error=date-time -Wno-incompatible-function-pointer-types -Wno-int-conversion -Dasm=__asm__"
                       LDFLAGS="-L$PYDEPS/lib -static $ndk_vs $BIONIC_EXE_LDFLAGS" ) ;;
    esac
    ./configure "${args[@]}" || { grep -E -B2 -A6 'error|undefined' config.log | tail -n 120 >&2; exit 1; }
    make -j"$(ncpu)" 2>&1 | tee build_all.log
    [ "${PIPESTATUS[0]}" = 0 ] || exit 1
    if [ "$PLATFORM" = windows ]; then
      make install
    else
      # make install runs the build machine's python2 with the target's build
      # directory on PYTHONPATH; give it only that directory's sysconfig data,
      # not the target's extension modules.
      mkdir -p sysconfigdata
      cp "$(cat pybuilddir.txt)/_sysconfigdata.py" sysconfigdata/
      make install PYTHON_FOR_BUILD='_PYTHON_PROJECT_BASE=$(abs_builddir) _PYTHON_HOST_PLATFORM=$(_PYTHON_HOST_PLATFORM) PYTHONPATH=$(abs_builddir)/sysconfigdata:$(srcdir)/Lib:$(srcdir)/Lib/$(PLATDIR) python2.7'
    fi
  )
}

# --- strip the freshly built host tools -------------------------------------
strip_deps() {
  local files f
  if [ "$PLATFORM" = windows ]; then
    files=( "$BUILD/make/build/bin/make.exe"
            "$BUILD/yasm/build/bin/yasm.exe" "$BUILD/yasm/build/bin/ytasm.exe" "$BUILD/yasm/build/bin/vsyasm.exe"
            "$BUILD/python/build/bin/python3.11.exe" "$BUILD/python/build/bin/libpython3.11.dll"
            "$BUILD/python2/build/bin/python2.7.exe" "$BUILD/python2/build/bin/libpython2.7.dll" )
  else
    files=( "$BUILD/make/build/bin/make"
            "$BUILD/yasm/build/bin/yasm" "$BUILD/yasm/build/bin/ytasm" "$BUILD/yasm/build/bin/vsyasm"
             "$BUILD/python/build/bin/python3.11" "$BUILD/python2/build/bin/python2.7" )
  fi
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    if [ "$PLATFORM" = bionic ]; then "$CROSS_STRIP" -s "$f"; else "$CROSS_STRIP" "$f"; fi
  done
}

# python2 (r24 and older): bin/python{,2,2.7} and lib/python2.7 in prebuilt/<host>,
# where the official NDK has them, without the test suites and test modules.
install_python2() {
  local b="$BUILD/python2/build" lib="$PREBUILT_BIN/../lib" exe="" n
  [ -d "$b/lib/python2.7" ] || return 0
  [ "$PLATFORM" = windows ] && exe=.exe
  # the official prebuilt ships these read-only
  chmod -R u+w "$PREBUILT_BIN"
  for n in python python2 python2.7; do cp -f "$b/bin/python2.7$exe" "$PREBUILT_BIN/$n$exe"; done
  [ "$PLATFORM" = windows ] && cp -f "$b/bin/libpython2.7.dll" "$PREBUILT_BIN/"
  rm -rf "$lib/python2.7"; mkdir -p "$lib"
  cp -R "$b/lib/python2.7" "$lib/"
  rm -rf "$lib/python2.7"/{test,config,bsddb/test,ctypes/test,distutils/tests,email/test,json/tests,lib-tk/test,lib2to3/tests,sqlite3/test,unittest/test}
  rm -f "$lib/python2.7/lib-dynload"/_ctypes_test.* "$lib/python2.7/lib-dynload"/_testcapi.*
  find "$lib/python2.7" -name '*.py[co]' -delete
  find "$lib/python2.7/lib-dynload" \( -name '*.so' -o -name '*.pyd' \) -exec "$CROSS_STRIP" {} \;
}

# --- download the matching llvm-custom toolchain ----------------------------
fetch_llvm() {
  local name="${LLVM_PKG}-r${NDK_VERSION}${NDK_REVISION}-${TARGET}"
  log "Fetching LLVM ($name)"
  fetch_unpack "https://github.com/${REPO_OWNER}/llvm-custom/releases/download/llvm-r${NDK_VERSION}/${name}.tar.xz" \
    /tmp/llvm-custom.tar.xz "$BUILD"
  HOST_TOOLCHAIN="$BUILD/$name"
}

# --- splice everything into the official NDK --------------------------------
assemble_ndk() {
  log "Assembling NDK ($PLATFORM / $TARGET)"
  if [ "$PLATFORM" = windows ]; then assemble_windows; else assemble_unix; fi

  cd "$NDK"
  /usr/bin/cc "$ROOT/sources/package-generator.c" -o "$BUILD/package-generator"
  "$BUILD/package-generator" package.xml "$(grep '^Pkg\.Revision =' source.properties | cut -d'=' -f2 | tr -d ' ')"
}

assemble_unix() {
  local PREBUILT_BIN="$NDK/prebuilt/linux-x86_64/bin"

  strip_debugger

  # replace ELF tools with the rebuilt ones; convert bash shebangs; drop the rest
  find "$NDK_TOOLCHAIN/bin" -type f | while IFS= read -r file; do
    bname="$(basename "$file")"
    if [ -f "$BUILD/binutils/out/toolchain/bin/$bname" ]; then
      echo "Replacing $bname (binutils)"; cp "$BUILD/binutils/out/toolchain/bin/$bname" "$file"
    elif [ -f "$HOST_TOOLCHAIN/bin/$bname" ] && file "$file" | grep -q 'ELF'; then
      echo "Replacing $bname"; cp "$HOST_TOOLCHAIN/bin/$bname" "$file"
    elif file "$file" | grep -q 'Bourne-Again shell script'; then
      # r26 and older write #!/bin/bash, which Android and the BSDs lack
      echo "Replacing SheBang $bname"; sed -i -E '1s,^#! ?(/usr/bin/env bash|/bin/bash)( |$),#!/usr/bin/env sh\2,' "$file"
    elif ! file "$file" | grep -Eq 'Python script|Perl script|ASCII text'; then
      echo "Removing $bname"; rm "$file"
    fi
  done

  sed -i -E '1s,^#! ?(/usr/bin/env bash|/bin/bash)( |$),#!/usr/bin/env sh\2,' $(ls -d "$NDK/build/tools/ndk_bin_common.sh" "$NDK/build/tools/make_standalone_toolchain.py" "$NDK/build/ndk-build" 2>/dev/null)
  sed -i 's,#!/bin/bash,#!/bin/sh,' "$PREBUILT_BIN/ndk-stack" "$PREBUILT_BIN/ndk-which"
  cp "$ROOT/patches/ndk/scripts/clang-tidy.sh" "$NDK_TOOLCHAIN/bin"
  cp "$ROOT/patches/ndk/scripts/ndk-which" "$PREBUILT_BIN"

  # bionic has no /bin/sh or /usr/bin/env; the shell lives at /system/bin/sh
  if [ "$PLATFORM" = bionic ]; then
    grep -rlIE '^#! ?(/usr/bin/env sh|/bin/sh)( |$)' "$NDK/build" "$NDK_TOOLCHAIN/bin" "$PREBUILT_BIN" 2>/dev/null \
      | while IFS= read -r f; do
          sed -i -E '1s,^#! ?(/usr/bin/env sh|/bin/sh)( |$),#!/system/bin/sh\2,' "$f"
        done
  fi

  fixup_host_arch
  fixup_host_tag_fallback
  [ "$PLATFORM" = bsd ] && fixup_bsd_host_os
  [ "$PLATFORM" = macos ] && fixup_macos_host_os

  # remove unused resources
  rm -rf "$NDK_TOOLCHAIN/python3"
  rm -rf "$NDK_TOOLCHAIN/musl"
  rm -rf "$NDK/simpleperf"                 # can't build simpleperf as it requires AOSP sources

  # copy compiled binaries
  replace_toolchain_libs
  replace_triple_binutils
  replace_gcc_binutils
  cp "$BUILD/make/build/bin/make" "$PREBUILT_BIN"
  cp "$BUILD/yasm/build/bin/yasm" "$PREBUILT_BIN"
  cp "$BUILD/yasm/build/bin/yasm" "$NDK_TOOLCHAIN/bin"
  cp "$BUILD/yasm/build/bin/ytasm" "$PREBUILT_BIN"
  cp "$BUILD/yasm/build/bin/vsyasm" "$PREBUILT_BIN"
  install_python2
  mkdir -p "$NDK_TOOLCHAIN/python3/bin" "$NDK_TOOLCHAIN/python3/lib"
  cp "$BUILD/python/build/bin/python3.11" "$NDK_TOOLCHAIN/python3/bin/python3"
  cp -R "$BUILD/python/build/lib/python3.11" "$NDK_TOOLCHAIN/python3/lib"
  find "$NDK/shader-tools/linux-x86_64" -type f | while IFS= read -r file; do
    bname="$(basename "$file")"; echo "Replacing $bname"
    cp "$BUILD/shaderc/install/bin/$bname" "$file" || true
  done
  # r23..r26 ship a libc++.so.1 here that nothing above replaces; glob the soname.
  rm -f "$NDK/shader-tools/linux-x86_64"/libc++.so*

  rename_host
  patch_cmake_toolchain
}

# host detection lives in build/tools/ndk_bin_common.sh from r25, in
# build/ndk-build itself before.
ndk_host_sh() {
  if [ -f "$NDK/build/tools/ndk_bin_common.sh" ]; then echo "$NDK/build/tools/ndk_bin_common.sh"
  else echo "$NDK/build/ndk-build"; fi
}

# Swap the toolchain's lib/ for llvm-custom's, keeping the official Android
# runtimes (lib/clang/<v>/lib/linux; lib64/clang/<v>/... before r25) and
# lib/gcc (libgcc.a, crtbegin.o: r20-r22 link apps with -lgcc).
replace_toolchain_libs() {
  local rt="$BUILD/android-clang-rt" d
  rm -rf "$rt"
  d="$(ls -d "$NDK_TOOLCHAIN"/lib64/clang/*/lib/linux "$NDK_TOOLCHAIN"/lib/clang/*/lib/linux 2>/dev/null | head -n1 || true)"
  [ -n "$d" ] && cp -R "$d" "$rt"
  find "$NDK_TOOLCHAIN/lib" -maxdepth 1 -mindepth 1 -not -name clang -not -name gcc -exec rm -rf {} \;
  find "$NDK_TOOLCHAIN" -maxdepth 5 -path "*/lib/clang/[0-9][0-9]/lib/*" -not -name linux -exec rm -rf {} \;
  # lib64: the official x86_64 host's libLLVM, libc++ and plugins, plus its runtimes (saved above)
  rm -rf "$NDK_TOOLCHAIN/lib64"
  for d in lib lib64; do
    [ -d "$HOST_TOOLCHAIN/$d/clang" ] || continue
    mkdir -p "$NDK_TOOLCHAIN/$d"; cp -R "$HOST_TOOLCHAIN/$d/clang" "$NDK_TOOLCHAIN/$d"
  done
  for d in libear libscanbuild; do
    [ -d "$HOST_TOOLCHAIN/lib/$d" ] && cp -R "$HOST_TOOLCHAIN/lib/$d" "$NDK_TOOLCHAIN/lib"
  done
  # each llvm-custom resource dir gets the Android runtimes it does not have
  if [ -d "$rt" ]; then
    for d in "$NDK_TOOLCHAIN"/lib*/clang/*/; do
      mkdir -p "$d/lib/linux"; cp -R --update=none "$rt/." "$d/lib/linux/"
    done
  fi
  rm -rf "$rt"
}

# ndk_bin_common.sh HOST_ARCH normalization (bionic has a smaller arch list)
fixup_host_arch() {
  if [ "$PLATFORM" = bionic ]; then
    sed -i -E '/case \$HOST_ARCH in/,/esac/ c\
case $HOST_ARCH in\
  armv5te|armv6|armv6l|armv7|armv7l|armv8l) HOST_ARCH=arm;;\
  armv8b) HOST_ARCH=arm_be;;\
  aarch64) HOST_ARCH=arm64;;\
  aarch64_be) HOST_ARCH=arm64_be;;\
  loongarch64) HOST_ARCH=loong64;;\
  i?86) HOST_ARCH=x86;;\
  amd64) HOST_ARCH=x86_64;;\
  arm64|x86_64|riscv32|riscv64|ppc|ppcle|ppc64|ppc64le|mips|mips64|s390x) HOST_ARCH=$HOST_ARCH;;\
  *) echo "ERROR: Unknown host CPU architecture: $HOST_ARCH"; exit 1;;\
esac' "$(ndk_host_sh)"
  else
    sed -i -E '/case \$HOST_ARCH in/,/esac/ c\
case $HOST_ARCH in\
  armv5te|armv5tel|armv6|armv6l|armv7|armv7l|armv8l) HOST_ARCH=arm;;\
  armv7b|armv8b) HOST_ARCH=arm_be;;\
  aarch64) HOST_ARCH=arm64;;\
  aarch64_be) HOST_ARCH=arm64_be;;\
  loongarch64) HOST_ARCH=loong64;;\
  i?86) HOST_ARCH=x86;;\
  amd64) HOST_ARCH=x86_64;;\
  arm64|x86_64|riscv32|riscv64|ppc|ppcle|ppc64|ppc64le|mips|mips64|s390x) HOST_ARCH=$HOST_ARCH;;\
  *) echo "ERROR: Unknown host CPU architecture: $HOST_ARCH"; exit 1;;\
esac' "$(ndk_host_sh)"
  fi
}

# bsd: add NetBSD/OpenBSD to the HOST_OS case and fix FreeBsd casing
fixup_bsd_host_os() {
  sed -i -e 's/FreeBsd/FreeBSD/' \
         -e '/case \$HOST_OS in/a \
NetBSD) HOST_OS=netbsd;;\
OpenBSD) HOST_OS=openbsd;;' "$(ndk_host_sh)"
  # build/core/init.mk only knows Linux/Darwin ("Unable to determine HOST_OS from
  # uname -s: FreeBSD"). Treat the BSDs like a Linux host: its HOST_TAG64
  # (linux-x86_64) is the compatibility symlink rename_host points at our dir.
  sed -i 's|^\( *\)# We should not be there, but just in case !|\1ifneq (,$(filter FreeBSD NetBSD OpenBSD,$(UNAME)))\n\1    HOST_OS := linux\n\1endif\n&|' "$NDK/build/core/init.mk"
  grep -q 'filter FreeBSD NetBSD OpenBSD' "$NDK/build/core/init.mk" \
    || { echo "init.mk: BSD host detection not patched" >&2; exit 1; }
}

# ndk_bin_common.sh: uname -m spellings vary (NetBSD evbarm/earmv7hf, FreeBSD
# powerpc for ppc64, i686 hosts whose dir is <os>-i686, mips*el ...). Each NDK
# ships exactly one host, so when the computed tag has no prebuilt dir, use the
# shipped one instead of failing.
fixup_host_tag_fallback() {
  sed -i 's|^  \*) echo "ERROR: Unknown host CPU architecture: \$HOST_ARCH"; exit 1;;$|  *) ;;|' \
    "$(ndk_host_sh)"
  sed -i '/^HOST_TAG=\$HOST_OS-\$HOST_ARCH$/a \
if [ ! -d "$ANDROID_NDK_ROOT/prebuilt/$HOST_TAG" ]; then\
  for _d in "$ANDROID_NDK_ROOT"/prebuilt/*; do\
    [ -d "$_d" ] \&\& [ ! -L "$_d" ] \&\& HOST_TAG=${_d##*/}\
  done\
fi' "$(ndk_host_sh)"
  grep -q 'ANDROID_NDK_ROOT"/prebuilt/\*' "$(ndk_host_sh)" \
    || { echo "ndk_bin_common.sh: host tag fallback not patched" >&2; exit 1; }
}

# macos: stock ndk_bin_common.sh folds darwin-arm64 onto darwin-x86_64 (Google
# ships universal binaries); we ship per-arch, so drop that remap.
fixup_macos_host_os() {
  sed -i '/if \[ \$HOST_TAG = darwin-arm64 \]; then/,/^fi$/d' "$(ndk_host_sh)"
}

# map a target triple's arch field to the NDK host-tag arch
host_tag_arch() {
  local arch="${TARGET%%-*}"
  if [ "$PLATFORM" = bionic ]; then
    case "$arch" in
      aarch64) arch=arm64 ;;
      armv7a)  arch=arm ;;
      i686)    arch=x86 ;;
    esac
  else
    case "$arch" in
      aarch64)         arch=arm64 ;;
      aarch64_be)      arch=arm64_be ;;
      loongarch64)     arch=loong64 ;;
      powerpc64le)     arch=ppc64le ;;
      powerpc64)       arch=ppc64 ;;
      powerpcle)       arch=ppcle ;;
      powerpc)         arch=ppc ;;
      thumb)           arch=arm ;;
      thumbeb|armeb)   arch=arm_be ;;
      x86)             arch=i686 ;;
    esac
  fi
  echo "$arch"
}

# rename prebuilt/<host> dirs to the target host tag + a fallback symlink
# (linux->linux-x86_64, darwin->darwin-x86_64).
rename_host() {
  local tag arch link
  arch="$(host_tag_arch)"
  case "$PLATFORM" in
    bionic)  [ "$TARGET" = x86_64-linux-android ] && return 0; tag="linux-$arch" ;;
    linux)    case "$TARGET" in x86_64-linux-musl|x86_64-linux-muslx32|x86_64-linux-gnu|x86_64-linux-gnux32) return 0 ;; esac; tag="linux-$arch" ;;
    bsd)     tag="${SYSTEM_NAME,,}-$arch" ;;
    macos)   tag="darwin-$arch" ;;
  esac

  case "$PLATFORM" in
    macos)   link="darwin-x86_64" ;;
    *)       link="linux-x86_64" ;;
  esac

  mv "$NDK/prebuilt/linux-x86_64" "$NDK/prebuilt/$tag"
  mv "$NDK/toolchains/llvm/prebuilt/linux-x86_64" "$NDK/toolchains/llvm/prebuilt/$tag"
  mv "$NDK/shader-tools/linux-x86_64" "$NDK/shader-tools/$tag"
  local g
  for g in "$NDK"/toolchains/*-4.9/prebuilt/linux-x86_64; do
    [ -d "$g" ] || continue
    mv "$g" "${g%/*}/$tag"; [ "$tag" != "$link" ] && ln -s "$tag" "$g"
  done
  # only add the fallback symlink when the real dir isn't already that tag
  if [ "$tag" != "$link" ]; then
    ( cd "$NDK/toolchains/llvm/prebuilt" && ln -s "$tag" "$link" )
    ( cd "$NDK/prebuilt" && ln -s "$tag" "$link" )
    ( cd "$NDK/shader-tools" && ln -s "$tag" "$link" )
  fi
  # init.mk guesses <os>-x86_64 for every host; each NDK ships one, so name it
  sed -i "s|^HOST_TAG64 := .*|HOST_TAG64 := $tag|" "$NDK/build/core/init.mk"
  grep -q "^HOST_TAG64 := $tag\$" "$NDK/build/core/init.mk" \
    || { echo "init.mk: HOST_TAG64 not patched" >&2; exit 1; }
  # r26+ scripts guess the tag from uname -m; a 32-bit NDK on a 64-bit kernel guesses wrong
  local c="$NDK/build/tools/ndk_bin_common.sh"
  if [ -f "$c" ]; then
    sed -i -e "s|^HOST_TAG=\$HOST_OS-\$HOST_ARCH\$|HOST_TAG=$tag|" -e 's|^\(  \*) echo "ERROR: Unknown host CPU architecture.*\)exit 1;;|\1;;|' "$c"
    grep -q "^HOST_TAG=$tag\$" "$c" || { echo "ndk_bin_common.sh: HOST_TAG not patched" >&2; exit 1; }
  fi
  local f
  for f in "$NDK/ndk-stack" "$NDK/ndk-which"; do
    sed -i "s|linux-x86_64|$tag|g" "$f"
  done
}

# rewrite the ANDROID_HOST_TAG block in the cmake toolchain files
patch_cmake_toolchain() {
  local files=( "$NDK/build/cmake/android.toolchain.cmake" )
  [ -f "$NDK/build/cmake/android-legacy.toolchain.cmake" ] && files+=( "$NDK/build/cmake/android-legacy.toolchain.cmake" )
  case "$PLATFORM" in
    bionic)
      sed -i -E '/^if\(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux\)$/,/^endif\(\)$/c\
if(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux OR CMAKE_HOST_SYSTEM_NAME STREQUAL Android)\
    execute_process(\
        COMMAND uname -m\
        OUTPUT_VARIABLE HOST_ARCH\
        OUTPUT_STRIP_TRAILING_WHITESPACE\
    )\
\
    if(HOST_ARCH STREQUAL "aarch64")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH MATCHES "^armv[0-9]+l$")\
        set(ARCH "arm")\
    elseif(HOST_ARCH STREQUAL "arm64" OR HOST_ARCH STREQUAL "arm64e")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH STREQUAL "aarch64_be")\
        set(ARCH "arm64_be")\
    elseif(HOST_ARCH STREQUAL "loongarch64")\
        set(ARCH "loong64")\
    elseif(HOST_ARCH STREQUAL "powerpc64le")\
        set(ARCH "ppc64le")\
    elseif(HOST_ARCH STREQUAL "powerpc64")\
        set(ARCH "ppc64")\
    elseif(HOST_ARCH STREQUAL "powerpcle")\
        set(ARCH "ppcle")\
    elseif(HOST_ARCH STREQUAL "powerpc")\
        set(ARCH "ppc")\
    elseif(HOST_ARCH STREQUAL "amd64")\
        set(ARCH "x86_64")\
    elseif(HOST_ARCH MATCHES "^i[3-6]86$")\
        set(ARCH "x86")\
    else()\
        set(ARCH "${HOST_ARCH}")\
    endif()\
\
    set(ANDROID_HOST_TAG "linux-${ARCH}")\
\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Darwin)\
    set(ANDROID_HOST_TAG "darwin-x86_64")\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Windows)\
    set(ANDROID_HOST_TAG "windows-x86_64")\
endif()' "${files[@]}"
      ;;
    linux)
      sed -i -E '/^if\(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux\)$/,/^endif\(\)$/c\
if(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux OR CMAKE_HOST_SYSTEM_NAME STREQUAL Android)\
    execute_process(\
        COMMAND uname -m\
        OUTPUT_VARIABLE HOST_ARCH\
        OUTPUT_STRIP_TRAILING_WHITESPACE\
    )\
\
    if(HOST_ARCH STREQUAL "aarch64")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH MATCHES "^armv[0-9]+l$")\
        set(ARCH "arm")\
    elseif(HOST_ARCH STREQUAL "armv7b" OR HOST_ARCH STREQUAL "armv8b")\
        set(ARCH "arm_be")\
    elseif(HOST_ARCH STREQUAL "arm64" OR HOST_ARCH STREQUAL "arm64e")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH STREQUAL "aarch64_be")\
        set(ARCH "arm64_be")\
    elseif(HOST_ARCH STREQUAL "loongarch64")\
        set(ARCH "loong64")\
    elseif(HOST_ARCH STREQUAL "powerpc64le")\
        set(ARCH "ppc64le")\
    elseif(HOST_ARCH STREQUAL "powerpc64")\
        set(ARCH "ppc64")\
    elseif(HOST_ARCH STREQUAL "powerpcle")\
        set(ARCH "ppcle")\
    elseif(HOST_ARCH STREQUAL "powerpc")\
        set(ARCH "ppc")\
    elseif(HOST_ARCH STREQUAL "amd64")\
        set(ARCH "x86_64")\
    elseif(HOST_ARCH MATCHES "^i[3-6]86$")\
        set(ARCH "x86")\
    else()\
        set(ARCH "${HOST_ARCH}")\
    endif()\
\
    set(ANDROID_HOST_TAG "linux-${ARCH}")\
\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Darwin)\
    set(ANDROID_HOST_TAG "darwin-x86_64")\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Windows)\
    set(ANDROID_HOST_TAG "windows-x86_64")\
endif()' "${files[@]}"
      ;;
    bsd)
      sed -i -E '/^if\(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux\)$/,/^endif\(\)$/c\
if(CMAKE_HOST_SYSTEM_NAME STREQUAL NetBSD OR CMAKE_HOST_SYSTEM_NAME STREQUAL FreeBSD OR CMAKE_HOST_SYSTEM_NAME STREQUAL OpenBSD)\
    execute_process(\
        COMMAND uname -m\
        OUTPUT_VARIABLE HOST_ARCH\
        OUTPUT_STRIP_TRAILING_WHITESPACE\
    )\
\
    if(HOST_ARCH STREQUAL "aarch64")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH MATCHES "^armv[0-9]+l$")\
        set(ARCH "arm")\
    elseif(HOST_ARCH STREQUAL "armv7b" OR HOST_ARCH STREQUAL "armv8b")\
        set(ARCH "arm_be")\
    elseif(HOST_ARCH STREQUAL "arm64" OR HOST_ARCH STREQUAL "arm64e")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH STREQUAL "aarch64_be")\
        set(ARCH "arm64_be")\
    elseif(HOST_ARCH STREQUAL "loongarch64")\
        set(ARCH "loong64")\
    elseif(HOST_ARCH STREQUAL "powerpc64le")\
        set(ARCH "ppc64le")\
    elseif(HOST_ARCH STREQUAL "powerpc64")\
        set(ARCH "ppc64")\
    elseif(HOST_ARCH STREQUAL "powerpcle")\
        set(ARCH "ppcle")\
    elseif(HOST_ARCH STREQUAL "powerpc")\
        set(ARCH "ppc")\
    elseif(HOST_ARCH STREQUAL "amd64")\
        set(ARCH "x86_64")\
    elseif(HOST_ARCH MATCHES "^i[3-6]86$")\
        set(ARCH "x86")\
    else()\
        set(ARCH "${HOST_ARCH}")\
    endif()\
\
    string(TOLOWER "${CMAKE_HOST_SYSTEM_NAME}" HOST_SYSTEM_NAME_LOWER)\
\
    set(ANDROID_HOST_TAG "${HOST_SYSTEM_NAME_LOWER}-${ARCH}")\
\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux)\
    set(ANDROID_HOST_TAG "linux-x86_64")\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Darwin)\
    set(ANDROID_HOST_TAG "darwin-x86_64")\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Windows)\
    set(ANDROID_HOST_TAG "windows-x86_64")\
endif()' "${files[@]}"
      ;;
    macos)
      # uname -m reports only arm64/x86_64, so collapse the sub-slices onto them.
      sed -i -E '/^if\(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux\)$/,/^endif\(\)$/c\
if(CMAKE_HOST_SYSTEM_NAME STREQUAL Darwin)\
    execute_process(\
        COMMAND uname -m\
        OUTPUT_VARIABLE HOST_ARCH\
        OUTPUT_STRIP_TRAILING_WHITESPACE\
    )\
\
    if(HOST_ARCH STREQUAL "arm64" OR HOST_ARCH STREQUAL "arm64e")\
        set(ARCH "arm64")\
    elseif(HOST_ARCH STREQUAL "x86_64" OR HOST_ARCH STREQUAL "x86_64h")\
        set(ARCH "x86_64")\
    else()\
        set(ARCH "${HOST_ARCH}")\
    endif()\
\
    set(ANDROID_HOST_TAG "darwin-${ARCH}")\
\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux)\
    set(ANDROID_HOST_TAG "linux-x86_64")\
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Windows)\
    set(ANDROID_HOST_TAG "windows-x86_64")\
endif()' "${files[@]}"
      ;;
  esac
}

assemble_windows() {
  # r20's ndk-stack.py looks for llvm-symbolizer without .exe on Windows
  local f; for f in "$NDK"/prebuilt/*/bin/ndk-stack.py; do
    [ -f "$f" ] && sed -i "s|'llvm-symbolizer')|'llvm-symbolizer' + ('.exe' if os.name == 'nt' else ''))|" "$f"
  done
  local PREBUILT_BIN="$NDK/prebuilt/windows-x86_64/bin"

  strip_debugger

  # llvm-custom ships some bin/ entries as symlinks; hard-link them so the copy
  # below picks up real PE files
  find "$HOST_TOOLCHAIN/bin" -type l | while IFS= read -r file; do
    if [ -L "$file" ]; then
      target="$(readlink -f "$file")"; echo "Hard linking $(basename "$file")"
      rm "$file"; ln "$target" "$file"
    fi
  done

  find "$NDK_TOOLCHAIN/bin" -type f | while IFS= read -r file; do
    bname="$(basename "$file")"
    if [ -f "$BUILD/binutils/out/toolchain/bin/$bname" ]; then
      echo "Replacing $bname (binutils)"; cp "$BUILD/binutils/out/toolchain/bin/$bname" "$file"
    elif [ -f "$HOST_TOOLCHAIN/bin/$bname" ] && file "$file" | grep -q 'PE32'; then
      echo "Replacing $bname"; cp "$HOST_TOOLCHAIN/bin/$bname" "$file"
    elif ! file "$file" | grep -Eq 'Python script|Perl script|ASCII text'; then
      echo "Removing $bname"; rm "$file"
    fi
  done

  sed -i -E '/case \$HOST_ARCH in/,/esac/ c\
HOST_ARCH=x86_64' "$(ndk_host_sh)"
  sed -i '/^HOST_ARCH=$(uname -m)$/d' "$(ndk_host_sh)"

  # remove unused resources
  rm -rf "$NDK_TOOLCHAIN/python3"
  rm -rf "$NDK/simpleperf"                 # can't build simpleperf as it requires AOSP sources

  # copy compiled binaries
  replace_toolchain_libs
  replace_triple_binutils
  replace_gcc_binutils
  cp "$BUILD/make/build/bin/make.exe" "$PREBUILT_BIN"
  cp "$BUILD/yasm/build/bin/yasm.exe" "$PREBUILT_BIN"
  cp "$BUILD/yasm/build/bin/yasm.exe" "$NDK_TOOLCHAIN/bin"
  cp "$BUILD/yasm/build/bin/ytasm.exe" "$PREBUILT_BIN"
  cp "$BUILD/yasm/build/bin/vsyasm.exe" "$PREBUILT_BIN"
  build_toolbox "$PREBUILT_BIN"
  install_python2
  # python3: python.exe at the python3/ root (ndk-build's Windows layout);
  # libpython3.11.dll and the winpthread runtime ride next to it.
  mkdir -p "$NDK_TOOLCHAIN/python3/lib"
  cp "$BUILD/python/build/bin/python3.11.exe" "$NDK_TOOLCHAIN/python3/python.exe"
  cp "$BUILD/python/build/bin/libpython3.11.dll" "$NDK_TOOLCHAIN/python3/"
  # libpython3.dll: stable-ABI forwarder for limited-API extensions
  [ -f "$BUILD/python/build/bin/libpython3.dll" ] && cp "$BUILD/python/build/bin/libpython3.dll" "$NDK_TOOLCHAIN/python3/"
  cp -R "$BUILD/python/build/lib/python3.11" "$NDK_TOOLCHAIN/python3/lib/"
  pthread_dll="$(find "$TC" -name libwinpthread-1.dll -path "*${TARGET}*" 2>/dev/null | head -n1 || true)"
  [ -n "$pthread_dll" ] && cp "$pthread_dll" "$NDK_TOOLCHAIN/python3/"
  find "$NDK/shader-tools/windows-x86_64" -type f | while IFS= read -r file; do
    bname="$(basename "$file")"; echo "Replacing $bname"
    cp "$BUILD/shaderc/install/bin/$bname" "$file" || true
  done
}

# --- package ----------------------------------------------------------------
archive() {
  local parent base out
  parent="$(dirname "$NDK")"; base="$(basename "$NDK")"
  # Ad-hoc (re)sign what strip broke; Apple Silicon kills unsigned binaries.
  if [ "$PLATFORM" = macos ]; then
    "$ROOT/scripts/macos-sign.sh" "$NDK"
  fi
  if [ "$PLATFORM" = windows ]; then
    out="$ROOTDIR/${NDK_NAME}-${TARGET}.7z"
    ( cd "$parent" && 7z a -snl -t7z -mx=9 -m0=LZMA2 -md=256m -mfb=273 -mtc=on -mmt=on "$out" "$base" )
  else
    out="$ROOTDIR/${NDK_NAME}-${TARGET}.tar.xz"
    ( cd "$parent" && tar -cf - "$base" | xz -T0 -9e --lzma2=dict=256MiB > "$out" )
  fi
  log "Archive -> $out"
}

# --- orchestrate ------------------------------------------------------------
download_official_ndk
patch_sysroot_arc4random
setup_toolchain
build_make
build_yasm
build_binutils
build_shaderc
build_pydeps
build_python
build_python2
strip_deps
fetch_llvm
assemble_ndk
archive
log "Done -> $NDK"
