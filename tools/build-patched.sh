#!/bin/sh
# Build the MacSurf-patched engine and nsmonkey from a clean upstream tree.
#
# The recipe has enough non-obvious parts that it must live in a file rather
# than in someone's shell history. Each flag below is load-bearing:
#
#   -I compat                 the shim headers (see compat/README in the docs)
#   -include macsurf_lib_decls.h for the LIBRARIES. The splitter strips MacSurf's
#                             nested extern declarations, which in the libraries
#                             were the only declaration of the trace function --
#                             without this you get "incompatible implicit
#                             declaration of macsurf_debug_log_writef".
#   -include macsurf_core_decls.h   for NETSURF. Same reason, plus the core
#                             additions MacSurf declared only in their frontend.
#   -Wno-error=unused-variable      MacSurf's debug leftovers (`ua`, `na` in
#                             content_broadcast) are assigned and never read.
#                             Demoted, not silenced: the warnings still print.
#   -Wno-error=nested-externs MacSurf declares its helpers inside the functions
#                             that call them. That is valid C and upstream only
#                             objects on style. Trying to strip those
#                             declarations instead made the build oscillate --
#                             see docs/phase-0/07-netsurf-port.md §9.3 -- so the
#                             style rule is demoted and the declarations stay.
#   -Wno-error=redundant-decls  MacSurf declares some helpers BOTH in a header
#                             (content_protected.h) and at file scope in the .c
#                             that uses them. Valid C, and the same style-rule
#                             situation as nested-externs above; removing one
#                             side is what made the build oscillate.
#   -Wno-error=comment        html/form.c has a comment reading "Sets *min/*max
#                             to", and `/*` inside a comment is what -Wcomment
#                             is for. Nothing to fix in the code.
#   C_INCLUDE_PATH not CFLAGS for the buildsystem's own -Isrc to survive; a
#                             CFLAGS on the make command line replaces it.
#
# Usage: WORK=<WORK>/vitabrowser-work tools/build-patched.sh
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="${WORK:-$HOME/vitabrowser-work}"
P="$WORK/applytest/prefix"
LIBS="libwapcaplet libparserutils libhubbub libcss libdom"
SUPPORT="libnsutils libutf8proc libnsgif libnsbmp libnspsl libsvgtiny nsgenbind"

# The splitter strips extern declarations for whatever compat/*.h declares, so
# the patch set is a function of the compat headers. Editing a header without
# regenerating leaves stale patches, which fail as redundant-declaration or
# undeclared-identifier errors that look like code problems. Regenerate first.
# The pristine upstream trees must be exactly their git HEAD: split-patches.py
# diffs MacSurf against their working files, and staging copies them. A tree
# patched in place (doc 11 §37) regenerates a gutted stack and stages stale
# files, silently. Refuse instead.
for l in $LIBS netsurf libsvgtiny; do
	if [ -n "$(git -C "$WORK/upstream/$l" status --porcelain 2>/dev/null)" ]; then
		echo "build-patched.sh: $WORK/upstream/$l is not pristine" \
		     "($(git -C "$WORK/upstream/$l" status --porcelain | wc -l) changed/untracked" \
		     "files). Back them up, then: git -C $WORK/upstream/$l checkout -- ." \
		     "&& git -C $WORK/upstream/$l clean -fd" >&2
		exit 1
	fi
done

# Unit 897: the patches fit one revision of each tree, bootstrap-work.sh's.
# Another one is told here, before its patches fail (811 was edited five times
# for that).
sed -n '/^PINS="/,/^"/p' "$ROOT/tools/bootstrap-work.sh" |
while read -r l rev; do
	[ -n "$rev" ] && [ -d "$WORK/upstream/$l/.git" ] || continue
	[ "$(git -C "$WORK/upstream/$l" rev-parse HEAD)" = "$rev" ] || \
		echo "build-patched.sh: WARNING: upstream/$l is not at" \
		     "bootstrap-work.sh's revision $rev; patches may fail" >&2
done

# SKIP_REGEN=1 builds the committed stack as-is: for a machine whose trees
# were set up by tools/bootstrap-work.sh (no MacSurf diff of its own to
# trust), or to test exactly what the repo holds.
if [ "${SKIP_REGEN:-}" = 1 ]; then
	echo "== using the committed patch stack (SKIP_REGEN=1) =="
else
	echo "== regenerating the patch stack =="
	python3 "$ROOT/tools/split-patches.py" | tail -1
fi

echo "== staging clean upstream trees =="
rm -rf "$WORK/applytest/upstream"
mkdir -p "$WORK/applytest/upstream"
# libsvgtiny is staged too (patch 346): its path bugs are fixed in the
# staged copy, which is what the support build picks up below.
for l in $LIBS netsurf libsvgtiny; do
	cp -r "$WORK/upstream/$l" "$WORK/applytest/upstream/$l"
	# The pristine trees are checked clean above; resetting the staged copy
	# to HEAD as well is belt and braces (git apply, used by
	# apply-patches.sh, refuses to patch files that differ from HEAD).
	git -C "$WORK/applytest/upstream/$l" checkout -- .
done
( cd "$WORK/applytest/upstream/netsurf" && rm -f nsmonkey && \
  make clean TARGET=monkey >/dev/null 2>&1 || true )

echo "== applying the stack =="
# Not `| tail`: a pipeline's status is its last command's, so a failed
# patch let the build carry on with the patch missing. Show every FAIL
# line and the count, and stop on any -- except the two known collisions
# (doc 08 §1: pristine upstream already ships the autogenerated files these
# re-add; the build regenerates them). Any other FAIL stops the build.
KNOWN_FAILS="libhubbub/04-treebuilder.patch libcss/08-parse-properties.patch"
if ! WORK="$WORK/applytest" "$ROOT/tools/apply-patches.sh" \
		> "$WORK/applytest/apply.log" 2>&1; then
	unknown=$(grep '^FAIL' "$WORK/applytest/apply.log" | \
		awk '{print $2}' | grep -vxF "$(echo $KNOWN_FAILS | tr ' ' '\n')" || true)
	if [ -n "$unknown" ]; then
		grep -A6 '^FAIL' "$WORK/applytest/apply.log"
		tail -1 "$WORK/applytest/apply.log"
		exit 1
	fi
	echo "  (only the known collisions failed: $KNOWN_FAILS)"
fi
tail -1 "$WORK/applytest/apply.log"

echo "== building libraries =="
rm -rf "$P"
export PKG_CONFIG_PATH="$P/lib/pkgconfig"
export PATH="$P/bin:$PATH"
( cd "$WORK/buildsystem" && make install PREFIX="$P" >/dev/null 2>&1 )
CFLAGS="-I$ROOT/compat -include macsurf_lib_decls.h"
export CFLAGS
for l in $LIBS; do
	( cd "$WORK/applytest/upstream/$l" && \
	  make install PREFIX="$P" WARNFLAGS="-Wall" \
	    > "$WORK/applytest/build-$l.log" 2>&1 ) \
	  && echo "  $l ok" || { echo "  $l FAILED"; \
	     grep -m2 'error:' "$WORK/applytest/build-$l.log"; exit 1; }
done

echo "== building support libraries =="
# libsvgtiny is staged (patch 346): build the PATCHED copy, not the
# pristine upstream tree.
unset CFLAGS
for l in $SUPPORT; do
	if [ "$l" = libsvgtiny ]; then
		src="$WORK/applytest/upstream/$l"
	else
		src="$WORK/upstream/$l"
	fi
	( cd "$src" && make install PREFIX="$P" > "$WORK/applytest/build-$l.log" 2>&1 ) \
		&& echo "  $l ok" || { echo "  $l FAILED"; \
		   grep -m2 'error:' "$WORK/applytest/build-$l.log"; exit 1; }
done

echo "== building netsurf + nsmonkey =="
export PREFIX="$P"
export CFLAGS="-I$P/include/libutf8proc -I$ROOT/compat \
-include macsurf_core_decls.h -Wno-error=unused-variable -Wno-error=comment -Wno-error=nested-externs -Wno-error=redundant-decls -Wno-error=missing-prototypes -Wno-error=implicit-function-declaration -Wno-error=int-conversion -DVITABROWSER_ENGINE_TRACE"
( cd "$WORK/applytest/upstream/netsurf" && \
  make TARGET=monkey -j4 > "$WORK/applytest/build-netsurf.log" 2>&1 ) \
  && echo "  netsurf ok" \
  || { echo "  netsurf FAILED"; \
       grep -oE 'error: [^[]*' "$WORK/applytest/build-netsurf.log" \
         | sort -u | head -8; exit 1; }

ls -la "$WORK/applytest/upstream/netsurf/nsmonkey"
