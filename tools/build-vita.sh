#!/bin/sh
# Cross-build the patched engine and the Vita frontend into a VPK.
#
# Runs after tools/build-patched.sh, which stages the patched trees in
# $WORK/applytest/upstream (the Vita build reuses them; object directories
# are per-host, so the two builds never share objects).
#
#   1. the five MacSurf-patched engine libraries, for arm-vita-eabi
#   2. NetSurf's support libraries (nsutils, utf8proc, nspsl, nsgif, nsbmp)
#   3. make TARGET=vita          -> nsvita.elf
#   4. make package-vita         -> VitaBrowser.vpk, with testpages/pages/
#                                   and the fonts (tools/fetch-fonts.sh) in
#                                   res/fonts/, licence texts beside them
#
# Each flag is load-bearing:
#
#   HOST=arm-vita-eabi          selects the cross compiler in the NetSurf
#                               buildsystem (it runs $(HOST)-gcc from PATH).
#   GCC14 demotions             vitaSDK ships GCC 15, which makes six former
#                               warnings errors by default. The host build is
#                               GCC 11, where they are warnings, and that is
#                               the build every finding so far was verified
#                               on. Demoting exactly those six keeps the
#                               cross build on the same language rules. Every
#                               site they fire on is recorded in
#                               docs/phase-0/09-vita-frontend.md §3 with why
#                               it is ABI-safe.
#   WITH_EXPAT_BINDING=yes      libdom's XML binding, which libsvgtiny parses
#                               SVG with (docs/phase-0/11: SVG logos and
#                               icons on real sites). Needs vdpm's expat.
#   -DWITHOUT_ICONV_FILTER      (libparserutils only) vitaSDK's newlib ships
#                               iconv with NO converters, so iconv_open()
#                               always fails -- and libparserutils' input
#                               filter calls it even for UTF-8, so no HTML
#                               or CSS parser could be created (hardware
#                               run 2, doc 10). This upstream build option
#                               uses libparserutils' own codecs instead
#                               (UTF-8/16, ISO-8859-x, Windows-125x).
#   -I compat ... decls.h       the same shim headers as the host build.
#
# Needs vdpm packages: expat (SVG), libvita2d (pulls freetype, libpng, libjpeg-turbo,
# zlib, bzip2), libpcre2, curl-mbedtls (pulls mbedtls, zstd) and libwebp
# (patch 355: WebP images). Install without sudo:
#   VDPM_NONINTERACTIVE=1 vdpm install libvita2d libpcre2 curl-mbedtls expat libwebp
#
# Usage: WORK=<WORK>/vitabrowser-work VITASDK=~/vitasdk tools/build-vita.sh
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="${WORK:-$HOME/vitabrowser-work}"
export VITASDK="${VITASDK:-$HOME/vitasdk}"
export PATH="$VITASDK/bin:$PATH"
UP="$WORK/applytest/upstream"
VP="${VITA_PREFIX:-$WORK/vita-prefix}"

# The Vita's newlib printf has no C99 length modifiers (z, j, t, hh:
# _WANT_IO_C99_FORMATS is off in its newlib.h): a %zu shifts every
# later argument, so a following %s reads a size as a pointer (hardware run
# 16 crashed in strlen on boot). glibc prints it, so the simulator cannot
# catch this; refuse it in anything our patches add.
if grep -nE '^\+.*%(z|j|t|hh)[udxX]' "$ROOT"/patches/vitabrowser/*.patch; then
	echo "build-vita: %z format above: use %lu/%lx with casts (newlib)"; exit 1
fi
LIBS="libwapcaplet libparserutils libhubbub libcss libdom"
SUPPORT="libnsutils libutf8proc libnspsl libnsgif libnsbmp libsvgtiny"
GCC14="-Wno-error=implicit-function-declaration \
-Wno-error=incompatible-pointer-types -Wno-error=int-conversion \
-Wno-error=implicit-int -Wno-error=return-mismatch \
-Wno-error=declaration-missing-parameter-type"

[ -x "$VITASDK/bin/arm-vita-eabi-gcc" ] || { echo "no vitaSDK at $VITASDK"; exit 2; }
[ -f "$VITASDK/arm-vita-eabi/include/vita2d.h" ] || \
	{ echo "no libvita2d: VDPM_NONINTERACTIVE=1 vdpm install libvita2d libpcre2"; exit 2; }
[ -f "$VITASDK/arm-vita-eabi/include/pcre2posix.h" ] || \
	{ echo "no libpcre2: VDPM_NONINTERACTIVE=1 vdpm install libpcre2"; exit 2; }
[ -f "$VITASDK/arm-vita-eabi/include/webp/decode.h" ] || \
	{ echo "no libwebp (patch 355): VDPM_NONINTERACTIVE=1 vdpm install libwebp"; exit 2; }
grep -q 'mbedTLS\|mbedtls' "$VITASDK/arm-vita-eabi/lib/pkgconfig/libcurl.pc" 2>/dev/null || \
	{ echo "no curl-mbedtls: VDPM_NONINTERACTIVE=1 vdpm install curl-mbedtls"; exit 2; }
[ -f "$VITASDK/arm-vita-eabi/lib/libexpat.a" ] || \
	{ echo "no expat: VDPM_NONINTERACTIVE=1 vdpm install expat"; exit 2; }
[ -f "$UP/netsurf/frontends/vita/main.c" ] || \
	{ echo "no patched tree at $UP -- run tools/build-patched.sh"; exit 2; }

echo "== buildsystem -> $VP =="
rm -rf "$VP"
( cd "$WORK/buildsystem" && make install PREFIX="$VP" >/dev/null 2>&1 )

echo "== engine libraries (arm-vita-eabi) =="
LIBCFLAGS="-I$ROOT/compat -include macsurf_lib_decls.h $GCC14"
for l in $LIBS; do
	CFLAGS="$LIBCFLAGS"
	[ "$l" = libparserutils ] && CFLAGS="$CFLAGS -DWITHOUT_ICONV_FILTER"
	export CFLAGS
	( cd "$UP/$l" && make install HOST=arm-vita-eabi PREFIX="$VP" \
	    PKG_CONFIG_PATH="$VP/lib/pkgconfig" WARNFLAGS="-Wall" \
	    WITH_EXPAT_BINDING=yes > "$WORK/applytest/vita-build-$l.log" 2>&1 ) \
	  && echo "  $l ok" || { echo "  $l FAILED"; \
	     grep -m3 'error' "$WORK/applytest/vita-build-$l.log"; exit 1; }
done

if "$VITASDK/bin/arm-vita-eabi-nm" "$VP/lib/libparserutils.a" | grep -q " U iconv_open"; then
	echo "  libparserutils still calls iconv_open: no page could load on the Vita"
	exit 1
fi

echo "== support libraries (arm-vita-eabi) =="
# libsvgtiny is staged (patch 346): the Vita build picks up the PATCHED
# copy from $UP (the same one the host build uses).
export CFLAGS="$GCC14"
for l in $SUPPORT; do
	if [ "$l" = libsvgtiny ]; then
		src="$UP/$l"
	else
		src="$WORK/upstream/$l"
	fi
	( cd "$src" && make install HOST=arm-vita-eabi PREFIX="$VP" \
	    PKG_CONFIG_PATH="$VP/lib/pkgconfig" \
	    > "$WORK/applytest/vita-build-$l.log" 2>&1 ) \
	  && echo "  $l ok" || { echo "  $l FAILED"; \
	     grep -m3 'error' "$WORK/applytest/vita-build-$l.log"; exit 1; }
done

echo "== QuickJS-ng (arm-vita-eabi) =="
WORK="$WORK" VITA_PREFIX="$VP" VITASDK="$VITASDK" "$ROOT/tools/build-quickjs.sh" vita

# Unit 649: FreeType with Brotli (WOFF2 web fonts), vitaSDK's options
# otherwise; the frontend links it ahead of the SDK's libfreetype.a
WORK="$WORK" VITA_PREFIX="$VP" VITASDK="$VITASDK" "$ROOT/tools/build-vita-freetype.sh" \
	|| exit 1

# Unit 869: curl with HTTP/2, vitaSDK's options otherwise; the frontend links
# it ahead of the SDK's libcurl.a
WORK="$WORK" VITA_PREFIX="$VP" VITASDK="$VITASDK" "$ROOT/tools/build-vita-curl.sh" \
	|| exit 1

echo "== netsurf TARGET=vita =="
export CFLAGS="-I$VP/include/libutf8proc -I$ROOT/compat \
-include macsurf_core_decls.h -Wno-error=unused-variable -Wno-error=comment \
-Wno-error=nested-externs -Wno-error=redundant-decls \
-Wno-error=missing-prototypes $GCC14 -DVITABROWSER_ENGINE_TRACE"
EXTRA=""
for f in "$ROOT"/testpages/pages/*; do
	EXTRA="$EXTRA $f=testpages/$(basename "$f")"
done
# Text is FreeType from app0:/res/fonts (frontends/vita/text.c).
[ -f "$WORK/fonts/DejaVuSans.ttf" ] || WORK="$WORK" "$ROOT/tools/fetch-fonts.sh"
for f in "$WORK"/fonts/*.ttf "$WORK"/fonts/LICENSE-*.txt; do
	EXTRA="$EXTRA $f=res/fonts/$(basename "$f")"
done
# HTTPS is verified against Mozilla's roots (tools/fetch-certs.sh).
WORK="$WORK" "$ROOT/tools/fetch-certs.sh" >/dev/null
EXTRA="$EXTRA $WORK/certs/ca-bundle.pem=res/ca-bundle.pem"
# Two VPKs: the default memory budget, and the extended one (param.sfo
# ATTRIBUTE2=12, pre-phase-0 §1) under its own title id so both can be
# installed side by side. Patch 489: each has its OWN ELF. They shared one,
# so the extended VPK got ~365 MiB of MAIN from the system but the engine's
# newlib heap stayed 192 MiB -- the extra ~110 MiB went unused. The ext
# ELF is the same build relinked after main.c is recompiled with a larger
# heap (VITA_HEAP_MB, frontends/vita/main.c; passed in the environment's
# CFLAGS, which the Makefile extends -- on the command line it would
# replace them). Run 43's default VPK had
# 32 MiB of user memory free after init beside the 192 MiB heap; 288 MiB
# keeps ~45 MiB free in the ext budget. The ext VPK is the primary
# deliverable (VitaBrowser-ext.vpk, "VitaBrowser ext-mem").
# Patch 495 (run 44): 288 -> 256. The vitaSDK runtime takes the heap as ONE
# memory block before main (_init_vita_heap, sceKernelAllocMemBlock) and
# never clamps: all or nothing. Run 44's ext VPK sometimes died at launch
# with no netlog at all = that block not granted. Run 44's engine heap
# peaked ~22 MiB, so 256 is >10x headroom and a 32 MiB smaller
# contiguous request. The boot log line "mem: runtime heap span" proves
# what was granted.
EXT_HEAP_MB="${VITA_EXT_HEAP_MB:-256}"
( cd "$UP/netsurf" && rm -f nsvita.elf nsvita-default.elf VitaBrowser.vpk VitaBrowser-ext.vpk && \
  find build -path '*vita*' ! -path '*vita-sim*' -name frontends_vita_main.o -delete 2>/dev/null; \
  make TARGET=vita VITA_PREFIX="$VP" -j4 > "$WORK/applytest/vita-build-netsurf.log" 2>&1 && \
  make TARGET=vita VITA_PREFIX="$VP" package-vita VITA_EXTRA_FILES="$EXTRA" \
    >> "$WORK/applytest/vita-build-netsurf.log" 2>&1 && \
  mv nsvita.elf nsvita-default.elf && \
  find build -path '*vita*' ! -path '*vita-sim*' -name frontends_vita_main.o -delete && \
  CFLAGS="$CFLAGS -DVITA_HEAP_MB=$EXT_HEAP_MB" \
    make TARGET=vita VITA_PREFIX="$VP" -j4 \
    >> "$WORK/applytest/vita-build-netsurf.log" 2>&1 && \
  make TARGET=vita VITA_PREFIX="$VP" package-vita VITA_EXTRA_FILES="$EXTRA" \
    VITA_TITLE_ID=VBRW00002 VITA_APP_NAME="VitaBrowser ext-mem" \
    VITA_SFO_FLAGS="-d ATTRIBUTE2=12" VITA_VPK=VitaBrowser-ext.vpk \
    >> "$WORK/applytest/vita-build-netsurf.log" 2>&1 ) \
  && echo "  nsvita-default.elf + VitaBrowser.vpk, nsvita.elf (heap ${EXT_HEAP_MB} MiB) + VitaBrowser-ext.vpk ok" \
  || { echo "  netsurf FAILED"; \
       grep -oE '(error: |undefined reference to )[^[]*' \
         "$WORK/applytest/vita-build-netsurf.log" | sort -u | head -8; exit 1; }

"$VITASDK/bin/arm-vita-eabi-readelf" -h "$UP/netsurf/nsvita.elf" | grep -E 'Class|Machine'
ls -la "$UP/netsurf/nsvita-default.elf" "$UP/netsurf/nsvita.elf" "$UP/netsurf/VitaBrowser.vpk" "$UP/netsurf/VitaBrowser-ext.vpk"
# patch 489: each ELF carries its own heap size (the symbol's value)
for e in nsvita-default.elf nsvita.elf; do
	a=$("$VITASDK/bin/arm-vita-eabi-nm" "$UP/netsurf/$e" | awk '$3=="_newlib_heap_size_user" {print $1}')
	echo "  $e _newlib_heap_size_user at 0x$a"
done
