# Prebuilt build image for android-ndk-custom. Bakes the build tools and the
# zig / llvm-mingw / zig-as-llvm / osxcross toolchains so CI only pulls.
# zig: linux/bsd host tools; llvm-mingw: windows; osxcross (cctools-port):
# macOS (zig segfaults on macOS binaries).
# Build scripts are bind-mounted from the checkout at run time, not copied in.
#
#   docker run --rm -v "$PWD:/work" -w /work \
#     -e PLATFORM=bionic -e TARGET=x86_64-linux-android -e NDK_VERSION=30 \
#     ghcr.io/<owner>/ndk-builder \
#     bash -c 'scripts/make-ndk.sh'
FROM ubuntu:24.04

ARG ZIG_VERSION=0.18.0-dev.349+d924f83bf
ARG LLVM_MINGW_VERSION=20261006
ARG REPO_OWNER=HomuHomu833
ARG MACOS_SDK_VERSION=26.1

ENV DEBIAN_FRONTEND=noninteractive
# python3.11: build interpreter for cross-compiling CPython 3.11.4 (24.04 ships
#   3.12, so pull 3.11 from deadsnakes).
# p7zip-full: 7z for the windows NDK archive.
# autoconf-archive + pkg-config: needed by the windows autoreconf.
# bison + flex: AOSP's binutils tree ships no generated parsers.
RUN apt-get update && apt-get install -y --no-install-recommends software-properties-common \
    && add-apt-repository -y ppa:deadsnakes/ppa \
    && apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates aria2 xz-utils unzip git make cmake ninja-build \
        build-essential file p7zip-full python3 python3.11 \
        autoconf automake libtool autoconf-archive pkg-config bison flex \
        clang lld zlib1g-dev libssl-dev libxml2-dev liblzma-dev libbz2-dev uuid-dev cpio bzip2 \
    && rm -rf /var/lib/apt/lists/*

# fetch: download with retries, re-running aria2c on any failure so transient
# GitHub errors recover. make-ndk.sh defines an identical helper for standalone
# runs.
RUN printf '%s\n' '#!/bin/sh' \
    'i=0; until aria2c --console-log-level=error --check-certificate=false --max-tries=5 --retry-wait=2 --connect-timeout=15 --allow-overwrite=true --auto-file-renaming=false "$@"; do' \
    '  i=$((i+1)); [ "$i" -ge 5 ] && { echo "fetch: giving up after $i attempts" >&2; exit 1; }' \
    '  echo "fetch: aria2c failed, retry $i/5 in 2s..." >&2; sleep 2' \
    'done' > /usr/local/bin/fetch && chmod +x /usr/local/bin/fetch

# qemu-user-static + x86_64 libs so the NDK's prebuilt binaries run on non-x86 hosts
RUN arch="$(uname -m)"; \
    if [ "$arch" != x86_64 ]; then \
        apt-get update && apt-get install -y --no-install-recommends \
            qemu-user-static libc6-amd64-cross \
        && rm -rf /var/lib/apt/lists/* \
        && fetch --dir=/tmp -o zlib.deb \
            "http://archive.ubuntu.com/ubuntu/pool/main/z/zlib/zlib1g_1.3.dfsg-3.1ubuntu2.1_amd64.deb" \
        && dpkg-deb -x /tmp/zlib.deb /tmp/zlib \
        && cp -a /tmp/zlib/usr/lib/x86_64-linux-gnu/* /usr/x86_64-linux-gnu/lib/ \
        && rm -rf /tmp/zlib.deb /tmp/zlib \
        && fetch --dir=/tmp -o gcc.deb \
            "http://archive.ubuntu.com/ubuntu/pool/main/g/gcc-14/libgcc-s1_14.2.0-4ubuntu2~24.04.1_amd64.deb" \
        && dpkg-deb -x /tmp/gcc.deb /tmp/gcc \
        && cp -a /tmp/gcc/usr/lib/x86_64-linux-gnu/* /usr/x86_64-linux-gnu/lib/ \
        && rm -rf /tmp/gcc.deb /tmp/gcc; \
    fi

# zig (provides the cross C/C++ toolchain for linux/bsd targets)
RUN arch="$(uname -m)"; \
    case "$arch" in \
        x86_64)       zig_arch="x86_64" ;; \
        aarch64)      zig_arch="aarch64" ;; \
        armv7l|armv8l) zig_arch="arm" ;; \
        riscv64)      zig_arch="riscv64" ;; \
        ppc64le)      zig_arch="powerpc64le" ;; \
        i686|i386)    zig_arch="x86" ;; \
        loongarch64)  zig_arch="loongarch64" ;; \
        s390x)        zig_arch="s390x" ;; \
        *) echo "WARNING: unsupported zig host arch '$arch'; skipping zig and zig-as-llvm"; touch /opt/.no-zig ;; \
    esac; \
    if [ ! -f /opt/.no-zig ]; then \
        case "$ZIG_VERSION" in \
            *dev*) zig_base="https://pkg.machengine.org/zig/${ZIG_VERSION}" ;;        \
            *)     zig_base="https://ziglang.org/download/${ZIG_VERSION}" ;; \
        esac; \
        fetch --dir=/tmp -o zig.tar.xz \
            "${zig_base}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" \
        && tar -xJf /tmp/zig.tar.xz -C /opt \
        && rm /tmp/zig.tar.xz \
        && mv "/opt/zig-${zig_arch}-linux-${ZIG_VERSION}" /opt/zig \
        && chmod -R a+w /opt/zig/lib; \
    fi   # make-ndk.sh overlays patches/musl/zig here at run time (non-root)

# llvm-mingw (windows targets; only x86_64 / aarch64 linux hosts)
RUN arch="$(uname -m)"; \
    case "$arch" in \
        x86_64|aarch64) \
            fetch --dir=/tmp -o llvm-mingw.tar.xz \
                "https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VERSION}/llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-${arch}.tar.xz" \
            && tar -xJf /tmp/llvm-mingw.tar.xz -C /opt \
            && rm /tmp/llvm-mingw.tar.xz \
            && mv "/opt/llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-${arch}" /opt/llvm-mingw ;; \
        *) echo "WARNING: llvm-mingw does not support host arch '$arch'; Windows cross-builds will be unavailable" ;; \
    esac

# zig-as-llvm: thin cc/c++/ar/... wrappers around zig, keyed off $ZIG_TARGET.
# The wrappers `exec zig ...`, so zig must be on PATH (below) for linux/bsd builds.
# The ref file changes with every push, so the build cache cannot keep a stale clone.
ADD https://api.github.com/repos/${REPO_OWNER}/zig-as-llvm/git/refs/heads/main /opt/.zig-as-llvm.ref
RUN if [ ! -f /opt/.no-zig ]; then \
        git clone --depth 1 "https://github.com/${REPO_OWNER}/zig-as-llvm" /opt/zig-as-llvm; \
    fi

# zig on PATH so the zig-as-llvm wrappers resolve it. llvm-mingw stays off PATH
# (called by absolute path) so its clang doesn't shadow zig.
ENV QEMU_LD_PREFIX=/usr/x86_64-linux-gnu

ENV PATH="/opt/zig:${PATH}"

# osxcross -> /opt/osxcross: macOS cross toolchain (cctools-port + clang
# wrappers) with the SDK baked into /opt/osxcross/SDK. make-ndk.sh points the
# darwin tools at the arch-prefixed wrappers in /opt/osxcross/bin. Only the
# target arches (x86_64/x86_64h/arm64/arm64e) are built to keep it quick.
ARG OSXCROSS_REF=master
RUN git clone https://github.com/tpoechtrager/osxcross /tmp/osxcross \
    && git -C /tmp/osxcross checkout "$OSXCROSS_REF" \
    && fetch \
        --dir=/tmp/osxcross/tarballs -o "MacOSX${MACOS_SDK_VERSION}.sdk.tar.xz" \
        "https://github.com/joseluisq/macosx-sdks/releases/download/${MACOS_SDK_VERSION}/MacOSX${MACOS_SDK_VERSION}.sdk.tar.xz" \
    && cd /tmp/osxcross \
    && UNATTENDED=1 ENABLE_ARCHS="x86_64 x86_64h arm64 arm64e" OSX_VERSION_MIN=11.0 \
       TARGET_DIR=/opt/osxcross ./build.sh \
    && cd / \
    && rm -rf /tmp/osxcross

# osxcross runs the image's clang, and upstream clang only enables the arm64e
# pointer authentication ABI from 21. Older ones compile -arch arm64e as plain
# arm64 code in a binary marked arm64e, so dyld maps the arm64e system libraries
# and the first callback they authenticate (qsort, pthread_create, call_once)
# faults. Install clang 21 and put scripts in place of the arm64e wrappers that
# hand it to the real ones; the wrapper reads its target from its own name.
ARG ARM64E_CLANG_VERSION=21
RUN . /etc/os-release \
    && mkdir -p /etc/apt/keyrings \
    && fetch --dir=/etc/apt/keyrings -o llvm-arm64e.asc "https://apt.llvm.org/llvm-snapshot.gpg.key" \
    && echo "deb [signed-by=/etc/apt/keyrings/llvm-arm64e.asc] http://apt.llvm.org/${VERSION_CODENAME}/ llvm-toolchain-${VERSION_CODENAME}-${ARM64E_CLANG_VERSION} main" \
        > /etc/apt/sources.list.d/llvm-arm64e.list \
    && apt-get update && apt-get install -y --no-install-recommends "clang-${ARM64E_CLANG_VERSION}" \
    && rm -rf /var/lib/apt/lists/* \
    && pac="/usr/lib/llvm-${ARM64E_CLANG_VERSION}/bin" \
    && real="$(readlink -f "$(ls /opt/osxcross/bin/arm64e-apple-darwin*-clang | head -n1)")" \
    && mkdir -p /opt/osxcross/libexec/arm64e \
    && for f in /opt/osxcross/bin/arm64e-apple-darwin*-* /opt/osxcross/bin/oa64e-*; do \
           [ -L "$f" ] && [ "$(readlink -f "$f")" = "$real" ] || continue; \
           n="$(basename "$f")"; \
           case "$n" in *-clang|*-clang++|*-clang++-*|*-cc|*-c++) ;; *) continue ;; esac; \
           ln -s "$real" "/opt/osxcross/libexec/arm64e/$n"; \
           rm "$f"; \
           printf '#!/bin/sh\nexec /opt/osxcross/libexec/arm64e/%s -foc-compiler-path=%s "$@"\n' "$n" "$pac" > "$f"; \
           chmod +x "$f"; \
       done \
    && ls /opt/osxcross/libexec/arm64e \
    && /opt/osxcross/bin/arm64e-apple-darwin*-clang --version | head -n1 | grep -q " 21\." \
    && printf 'void g(void (*)(void *));\nstatic void cb(void *p) { (void)p; }\nvoid f(void) { g(cb); }\n' \
        | /opt/osxcross/bin/arm64e-apple-darwin*-clang -x c -S -O2 -o - - | grep -q paciza

WORKDIR /work
