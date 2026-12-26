#!/bin/sh
# Build nghttp2's library (static, C only: no tools, no servers, no C++) for
# HTTP/2 in libcurl (unit 869): neither vitaSDK's curl nor
# tools/build-host-curl.sh's had it.
#
#   host  -> $WORK/host-curl   (tools/build-host-curl.sh's prefix)
#   vita  -> $VITA_PREFIX      (tools/build-vita.sh's prefix; its curl,
#                               tools/build-vita-curl.sh)
#
# Release 1.71.0 from GitHub; the checksum is the one GitHub lists for the
# file. Licence: MIT.
#
# Usage: WORK=<WORK>/vitabrowser-work tools/build-nghttp2.sh host
#        WORK=... VITA_PREFIX=... VITASDK=... tools/build-nghttp2.sh vita
#        (re-running is a no-op once installed)
set -e
WORK="${WORK:-$HOME/vitabrowser-work}"
VER=1.71.0
SHA=c0f55121d88650e4b9227aec28cebaf664d2417ca60fe70be0f8d38829f52116
SRC="$WORK/src"
T="$SRC/nghttp2-$VER.tar.xz"

case "$1" in
host)
	PREFIX="${PREFIX:-$WORK/host-curl}"
	CC="${CC:-gcc}"; AR="${AR:-ar}"
	;;
vita)
	VITASDK="${VITASDK:-$HOME/vitasdk}"
	PREFIX="${VITA_PREFIX:?set VITA_PREFIX (tools/build-vita.sh prefix)}"
	CC="$VITASDK/bin/arm-vita-eabi-gcc"; AR="$VITASDK/bin/arm-vita-eabi-ar"
	;;
*)
	echo "usage: build-nghttp2.sh host|vita"; exit 2 ;;
esac

if [ -f "$PREFIX/lib/libnghttp2.a" ] && \
   grep -q "^Version: $VER" "$PREFIX/lib/pkgconfig/libnghttp2.pc" 2>/dev/null; then
	echo "== nghttp2 $VER ($1): installed in $PREFIX =="
	exit 0
fi

echo "== nghttp2 $VER ($1) -> $PREFIX =="
mkdir -p "$SRC"
if ! { [ -f "$T" ] && echo "$SHA  $T" | sha256sum -c --status; }; then
	curl -sSfL -o "$T" "https://github.com/nghttp2/nghttp2/releases/download/v$VER/nghttp2-$VER.tar.xz"
	echo "$SHA  $T" | sha256sum -c --status || { echo "  CHECKSUM MISMATCH"; rm -f "$T"; exit 1; }
fi
B="$SRC/nghttp2-$VER-$1"
rm -rf "$B"; mkdir -p "$B"
tar -xJf "$T" -C "$B" --strip-components=1
mkdir -p "$B/obj" "$PREFIX/lib/pkgconfig" "$PREFIX/include/nghttp2"
for c in "$B"/lib/*.c; do
	"$CC" -O2 -g -DNGHTTP2_STATICLIB -DHAVE_ARPA_INET_H -DHAVE_NETINET_IN_H \
		-I"$B/lib/includes" -c "$c" -o "$B/obj/$(basename "$c" .c).o" \
		>> "$B/build.log" 2>&1 || { echo "  FAILED (see $B/build.log)"; exit 1; }
done
rm -f "$PREFIX/lib/libnghttp2.a"
"$AR" rcs "$PREFIX/lib/libnghttp2.a" "$B"/obj/*.o
cp "$B"/lib/includes/nghttp2/*.h "$PREFIX/include/nghttp2/"
cp "$B/COPYING" "$PREFIX/include/nghttp2/COPYING"
cat > "$PREFIX/lib/pkgconfig/libnghttp2.pc" <<EOF
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libnghttp2
Description: HTTP/2 C library
Version: $VER
Libs: -L\${libdir} -lnghttp2
Cflags: -I\${includedir} -DNGHTTP2_STATICLIB
EOF
echo "  ok ($(du -k "$PREFIX/lib/libnghttp2.a" | cut -f1) KiB)"
