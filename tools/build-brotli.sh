#!/bin/sh
# Build Brotli's decoder (libbrotlidec + libbrotlicommon, static) for
# FreeType's WOFF2 support (unit 649): WOFF2 fonts are Brotli-compressed,
# and neither vitaSDK's FreeType nor tools/build-host-freetype.sh's had it.
# Only the decoder: nothing here compresses.
#
#   host  -> $WORK/host-brotli   (the simulator's FreeType links it)
#   vita  -> $VITA_PREFIX        (tools/build-vita.sh's prefix; its
#                                 FreeType, tools/build-vita-freetype.sh)
#
# Each writes lib/pkgconfig/libbrotlicommon.pc and libbrotlidec.pc, which
# FreeType's configure looks for. Release 1.1.0 from GitHub; the checksum
# is the one distributions record for the same tarball (Homebrew, vcpkg).
#
# Usage: WORK=<WORK>/vitabrowser-work tools/build-brotli.sh host
#        WORK=... VITA_PREFIX=... VITASDK=... tools/build-brotli.sh vita
#        (host: re-running is a no-op once installed)
set -e
WORK="${WORK:-$HOME/vitabrowser-work}"
VER=1.1.0
SHA=e720a6ca29428b803f4ad165371771f5398faba397edf6778837a18599ea13ff
SRC="$WORK/src"
T="$SRC/brotli-$VER.tar.gz"

case "$1" in
host)
	PREFIX="$WORK/host-brotli"
	CC="${CC:-gcc}"; AR="${AR:-ar}"
	CF="-O2 -fPIC"
	;;
vita)
	VITASDK="${VITASDK:-$HOME/vitasdk}"
	PREFIX="${VITA_PREFIX:?set VITA_PREFIX (tools/build-vita.sh prefix)}"
	CC="$VITASDK/bin/arm-vita-eabi-gcc"; AR="$VITASDK/bin/arm-vita-eabi-ar"
	CF="-O2"
	;;
*)
	echo "usage: build-brotli.sh host|vita"; exit 2 ;;
esac

if [ "$1" = host ] && [ -f "$PREFIX/lib/libbrotlidec.a" ] && \
   grep -q "^Version: $VER" "$PREFIX/lib/pkgconfig/libbrotlidec.pc" 2>/dev/null; then
	echo "== host Brotli $VER: installed in $PREFIX =="
	exit 0
fi

echo "== Brotli $VER decoder ($1) -> $PREFIX =="
mkdir -p "$SRC"
if ! { [ -f "$T" ] && echo "$SHA  $T" | sha256sum -c --status; }; then
	curl -sSfL -o "$T" "https://github.com/google/brotli/archive/refs/tags/v$VER.tar.gz"
	echo "$SHA  $T" | sha256sum -c --status || { echo "  CHECKSUM MISMATCH"; rm -f "$T"; exit 1; }
fi
B="$SRC/brotli-$VER-$1"
rm -rf "$B"; mkdir -p "$B"
tar -xzf "$T" -C "$B" --strip-components=1
mkdir -p "$B/obj/common" "$B/obj/dec" "$PREFIX/lib/pkgconfig" "$PREFIX/include"
for d in common dec; do
	for c in "$B"/c/$d/*.c; do
		"$CC" $CF -I"$B/c/include" -c "$c" -o "$B/obj/$d/$(basename "$c" .c).o" \
			>> "$B/build.log" 2>&1 || { echo "  FAILED (see $B/build.log)"; exit 1; }
	done
done
rm -f "$PREFIX/lib/libbrotlicommon.a" "$PREFIX/lib/libbrotlidec.a"
"$AR" rcs "$PREFIX/lib/libbrotlicommon.a" "$B"/obj/common/*.o
"$AR" rcs "$PREFIX/lib/libbrotlidec.a" "$B"/obj/dec/*.o
rm -rf "$PREFIX/include/brotli"
cp -r "$B/c/include/brotli" "$PREFIX/include/"
cat > "$PREFIX/lib/pkgconfig/libbrotlicommon.pc" <<EOF
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libbrotlicommon
Description: Brotli common dictionary library
Version: $VER
Libs: -L\${libdir} -lbrotlicommon
Cflags: -I\${includedir}
EOF
cat > "$PREFIX/lib/pkgconfig/libbrotlidec.pc" <<EOF
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libbrotlidec
Description: Brotli decoder library
Version: $VER
Requires.private: libbrotlicommon >= $VER
Libs: -L\${libdir} -lbrotlidec
Libs.private: -lbrotlicommon
Cflags: -I\${includedir}
EOF
echo "  ok"
