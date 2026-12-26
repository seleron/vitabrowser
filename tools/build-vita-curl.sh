#!/bin/sh
# Build libcurl for the Vita with HTTP/2 (unit 869) into
# tools/build-vita.sh's prefix, where the frontend's link finds it before
# vitaSDK's own libcurl.a (Makefile.tools: PKG_CONFIG_LIBDIR lists the prefix
# first).
#
# The same release as vitaSDK's `curl-mbedtls` package and
# tools/build-host-curl.sh (8.22.0, the tarball that script checks), with the
# package's options (github.com/vitasdk/packages: curl-mbedtls/VITABUILD) --
# mbedTLS and zlib are the SDK's -- plus nghttp2 (tools/build-nghttp2.sh vita,
# into the same prefix). HTTP/2 is one connection to a server instead of up to
# five, and each costs the Vita some half second of CPU for its handshake.
#
# Usage: WORK=... VITA_PREFIX=... VITASDK=... tools/build-vita-curl.sh
set -e
WORK="${WORK:-$HOME/vitabrowser-work}"
VITASDK="${VITASDK:-$HOME/vitasdk}"
export VITASDK
VP="${VITA_PREFIX:?set VITA_PREFIX (tools/build-vita.sh prefix)}"
VER=8.22.0
SHA=f7ef3ae8a22e521f289803fe93543eb64c329b58aa73a9e224dfd915a2a5f4f7
T="$WORK/src/curl-$VER.tar.xz"
B="$WORK/src/curl-$VER-vita"
export PATH="$VITASDK/bin:$PATH"

WORK="$WORK" VITA_PREFIX="$VP" VITASDK="$VITASDK" "$(dirname "$0")/build-nghttp2.sh" vita

echo "== curl $VER + HTTP/2 (arm-vita-eabi) -> $VP =="
[ -f "$T" ] || WORK="$WORK" "$(dirname "$0")/build-host-curl.sh" >/dev/null
echo "$SHA  $T" | sha256sum -c --status || { echo "  CHECKSUM MISMATCH: $T"; exit 1; }
rm -rf "$B"; mkdir -p "$B"
tar -xJf "$T" -C "$B" --strip-components=1
mkdir "$B/build"
( cd "$B/build" && \
  cmake .. -DCMAKE_TOOLCHAIN_FILE="$VITASDK/share/vita.toolchain.cmake" \
    -DCMAKE_INSTALL_PREFIX="$VP" -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_CURL_EXE=OFF -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
    -DENABLE_IPV6=OFF -DCURL_DISABLE_SOCKETPAIR=ON \
    -DHAVE_FCNTL_O_NONBLOCK=OFF -DENABLE_THREADED_RESOLVER=OFF \
    -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF \
    -DENABLE_CURL_MANUAL=OFF \
    -DCURL_CA_BUNDLE="vs0:data/external/cert/CA_LIST.cer" \
    -DCURL_USE_LIBPSL=OFF -DCURL_USE_MBEDTLS=ON -DHAVE_PIPE2=0 \
    -DCMAKE_DISABLE_FIND_PACKAGE_Threads=ON \
    -DUSE_NGHTTP2=ON -DNGHTTP2_INCLUDE_DIR="$VP/include" \
    -DNGHTTP2_LIBRARY="$VP/lib/libnghttp2.a" \
    -DCMAKE_C_FLAGS=-DNGHTTP2_STATICLIB > "$B/build.log" 2>&1 && \
  make -j"${JOBS:-4}" >> "$B/build.log" 2>&1 && \
  make install >> "$B/build.log" 2>&1 ) \
  || { echo "  FAILED (see $B/build.log)"; exit 1; }
"$VITASDK/bin/arm-vita-eabi-nm" "$VP/lib/libcurl.a" 2>/dev/null | grep -q nghttp2_session || \
	{ echo "  built without HTTP/2 (see $B/build.log)"; exit 1; }
# the same functions of the system as the SDK's library calls, HTTP/2 aside
for l in "$VITASDK/arm-vita-eabi/lib/libcurl.a" "$VP/lib/libcurl.a"; do
	"$VITASDK/bin/arm-vita-eabi-nm" -u "$l" 2>/dev/null | awk '{print $2}' | \
		grep -v 'nghttp2\|^Curl_\|^curlx\?_' | sort -u > "$B/calls-$(basename "$(dirname "$(dirname "$l")")")"
done
diff "$B"/calls-* > "$B/calls.diff" || { echo "  calls other functions than the SDK's:"; cat "$B/calls.diff"; }
echo "  ok ($(grep '^-- Features:' "$B/build.log" | tail -1 | cut -c4-))"
