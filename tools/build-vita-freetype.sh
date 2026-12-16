#!/bin/sh
# Build FreeType for the Vita with Brotli (WOFF2 web fonts, unit 649) into
# tools/build-vita.sh's prefix, where the frontend's link finds it before
# vitaSDK's own libfreetype.a (Makefile.tools: PKG_CONFIG_LIBDIR lists the
# prefix first, and its -L comes ahead of the SDK's library directory).
#
# The same release as vitaSDK's (2.14.3, the tarball
# tools/build-host-freetype.sh checks), with the SDK build's options --
# zlib, bzip2, PNG; no HarfBuzz -- plus Brotli (tools/build-brotli.sh vita,
# into the same prefix). The script compares the installed ftoption.h with
# the SDK's: Brotli must be the only option that differs, so text set in
# the bundled fonts rasterises as before.
#
# Usage: WORK=... VITA_PREFIX=... VITASDK=... tools/build-vita-freetype.sh
set -e
WORK="${WORK:-$HOME/vitabrowser-work}"
VITASDK="${VITASDK:-$HOME/vitasdk}"
VP="${VITA_PREFIX:?set VITA_PREFIX (tools/build-vita.sh prefix)}"
VER=2.14.3
SHA=36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f
T="$WORK/src/freetype-$VER.tar.xz"
B="$WORK/src/freetype-$VER-vita"
export PATH="$VITASDK/bin:$PATH"

WORK="$WORK" VITA_PREFIX="$VP" VITASDK="$VITASDK" "$(dirname "$0")/build-brotli.sh" vita

echo "== FreeType $VER + Brotli (arm-vita-eabi) -> $VP =="
[ -f "$T" ] || WORK="$WORK" "$(dirname "$0")/build-host-freetype.sh" >/dev/null
echo "$SHA  $T" | sha256sum -c --status || { echo "  CHECKSUM MISMATCH: $T"; exit 1; }
rm -rf "$B"; mkdir -p "$B"
tar -xJf "$T" -C "$B" --strip-components=1
# pkg-config for configure: the prefix's .pc files (Brotli), then the SDK's
# (zlib, bzip2, libpng), never the host's
cat > "$B/vita-pkg-config" <<EOF
#!/bin/sh
PKG_CONFIG_PATH= PKG_CONFIG_SYSROOT_DIR= \\
PKG_CONFIG_LIBDIR="$VP/lib/pkgconfig:$VITASDK/arm-vita-eabi/lib/pkgconfig" \\
exec pkg-config --define-prefix --static "\$@"
EOF
chmod +x "$B/vita-pkg-config"
( cd "$B" && \
  PKG_CONFIG="$B/vita-pkg-config" \
  ./configure --host=arm-vita-eabi --prefix="$VP" \
    --enable-static --disable-shared \
    --with-zlib=yes --with-bzip2=yes --with-png=yes --with-brotli=yes \
    --without-harfbuzz > "$B/build.log" 2>&1 && \
  make -j4 >> "$B/build.log" 2>&1 && \
  make install >> "$B/build.log" 2>&1 ) \
  || { echo "  FAILED (see $B/build.log)"; exit 1; }

OPT=include/freetype2/freetype/config/ftoption.h
grep '^#define' "$VITASDK/arm-vita-eabi/$OPT" | grep -v BROTLI > "$B/opt-sdk"
grep '^#define' "$VP/$OPT" | grep -v BROTLI > "$B/opt-ours"
cmp -s "$B/opt-sdk" "$B/opt-ours" || {
	echo "  options differ from vitaSDK's FreeType:"; diff "$B/opt-sdk" "$B/opt-ours"; exit 1; }
grep -q '^#define FT_CONFIG_OPTION_USE_BROTLI' "$VP/$OPT" || \
	{ echo "  built without Brotli (see $B/build.log)"; exit 1; }
echo "  ok (vitaSDK's options, plus Brotli)"
