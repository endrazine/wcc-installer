#!/bin/sh
#
# install-wcc.sh - rootless build of WCC/wsh on a GCC Compile Farm host.
#
# Fetches build dependencies into a private sysroot (no root needed),
# builds a pinned WCC commit against it, stages the wsh scripts, writes a
# wrapper that runs wsh with the right rpath and scripts dir, and records a
# per-host manifest for the SAL benchmark.
#
# Everything lives under $ROOT (default ~/wcc-env) and that dir ONLY is
# wiped on each run, so a rebuild is clean and reproducible. Stray files
# elsewhere in $HOME are never touched.
#
# usage:   ./install-wcc.sh
#          WCC_REF=sal-multiarch-v1 ./install-wcc.sh     # pin a tag/commit
#          ROOT=/scratch/wcc JOBS=8 ./install-wcc.sh
#
# The entire body runs inside a brace group so that a truncated download
# (e.g. a dropped connection during `curl | sh`) fails to parse and executes
# nothing, instead of running a partial command. The closing '}' must be the
# last bytes of this file.
{
set -eu

# ---- configuration (override via environment) ----
WCC_REPO=${WCC_REPO:-https://github.com/endrazine/wcc.git}
WCC_REF=${WCC_REF:-master}                         # commit or tag to build
ROOT=${ROOT:-$HOME/wcc-env}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 2)}

SYSROOT=$ROOT/sysroot
SRC=$ROOT/wcc
SCRIPTS=$ROOT/share/wcc/scripts
WORK=$ROOT/debs

# Build deps. Debian folds libbfd/libsframe into binutils-dev; Ubuntu ships
# them separately. Unresolvable names are skipped with a note.
DEPS="binutils-dev libbfd-dev libsframe-dev uthash-dev libzstd-dev libelf-dev \
      libcapstone-dev libreadline-dev libiberty-dev libgsl-dev"

MA=$(gcc -print-multiarch 2>/dev/null || dpkg-architecture -qDEB_HOST_MULTIARCH)

log(){ printf '== %s\n' "$*"; }

# ---- 0. toolchain sanity (these need root to install; ask cfarm admins) ----
for t in gcc cc make git dpkg-deb dpkg-query apt-get apt-cache; do
	command -v "$t" >/dev/null 2>&1 || { echo "!! missing: $t (ask the cfarm admins to install it)"; exit 1; }
done
# Rust: the demangler's Cargo.toml needs edition-2021 support (cargo >= 1.56).
# Old distros ship older cargo (bullseye 1.48, buster 1.41). If cargo is
# missing or too old, non-interactively bootstrap rustup into $HOME (no root).
# WCC_NO_RUST=1 skips Rust entirely (for hosts that can't reach crates.io /
# sh.rustup.rs, e.g. NAT4 boxes); wsh then links a stub demangler. The Rust
# demangler is not needed for the SAL benchmark. WCC_NO_RUST is passed to make.
if [ -n "${WCC_NO_RUST:-}" ]; then
	log "WCC_NO_RUST set: skipping Rust; wsh will link a stub rust_demangle()"
else
rust_ok() {
	command -v cargo >/dev/null 2>&1 || return 1
	v=$(cargo --version 2>/dev/null | awk '{print $2}')   # e.g. 1.48.0
	maj=${v%%.*}; rest=${v#*.}; min=${rest%%.*}
	[ "${maj:-0}" -gt 1 ] && return 0
	[ "${maj:-0}" -eq 1 ] && [ "${min:-0}" -ge 56 ] && return 0
	return 1
}
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
if ! rust_ok; then
	log "cargo missing or too old (need >= 1.56); bootstrapping rustup into \$HOME"
	if command -v curl >/dev/null 2>&1; then
		curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
			| sh -s -- -y --profile minimal --no-modify-path || true
	elif command -v wget >/dev/null 2>&1; then
		wget -qO- https://sh.rustup.rs \
			| sh -s -- -y --profile minimal --no-modify-path || true
	fi
	[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
fi
rust_ok || { echo "!! no usable Rust (need cargo >= 1.56); install rustup, or set WCC_NO_RUST=1 to skip it"; exit 1; }
fi

# ---- 1. clean slate (only $ROOT) ----
log "clean $ROOT"
rm -rf "$ROOT"
mkdir -p "$SYSROOT" "$WORK" "$SCRIPTS"

# ---- 2. fetch dependencies without root ----
installed(){ dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed'; }
resolve(){
	# apt-cache show exits 0 even for purely virtual names, so test for a
	# real candidate version; otherwise fall back to the providing package.
	if LC_ALL=C apt-cache policy "$1" 2>/dev/null | grep -q 'Candidate: [^(]'; then
		echo "$1"
	else
		apt-cache showpkg "$1" 2>/dev/null \
			| sed -n '/^Reverse Provides:/,$p' | sed -n '2p' | cut -d' ' -f1
	fi
}

log "resolve dependencies"
want=""
for p in $DEPS; do
	r=$(resolve "$p")
	[ -z "$r" ] && { echo "-- $p: no provider on this host, skipping"; continue; }
	[ "$r" != "$p" ] && log "$p provided by $r"
	installed "$r" || want="$want $r"
done
# de-duplicate (libbfd-dev and binutils-dev can both map to binutils-dev)
want=$(printf '%s\n' $want | sort -u | tr '\n' ' ')

if [ -n "$(printf '%s' "$want" | tr -d ' ')" ]; then
	cd "$WORK"
	todo=$(apt-cache depends --recurse --no-recommends --no-suggests \
			--no-conflicts --no-breaks --no-replaces --no-enhances $want \
		| grep '^[a-z0-9]' | sed 's/:.*//' | sort -u)
	dl=""
	for p in $todo; do installed "$p" || dl="$dl $p"; done
	if [ -n "$dl" ]; then
		log "download:$dl"
		# Fetch each package on its own so one bad/missing .deb (e.g. a
		# debian-ports stale-index 404) can't abort the whole install.
		# libsframe/libbfd are also shipped by binutils-dev, and the wsh
		# Makefile has a libsframe link-test fallback, so a miss here is
		# non-fatal: warn and keep going.
		failed=""
		for p in $dl; do
			apt-get download "$p" || { echo "-- skip $p (fetch failed)"; failed="$failed $p"; }
		done
		[ -n "$failed" ] && echo "-- warning: not fetched:$failed (continuing; binutils-dev / Makefile fallback usually cover these)"
		for d in *.deb; do [ -e "$d" ] && dpkg-deb -x "$d" "$SYSROOT"; done
	fi
	# repoint dangling -dev symlinks at the system runtime libs
	find "$SYSROOT" -xtype l 2>/dev/null | while read -r l; do
		t=$(readlink "$l"); case $t in /*) continue ;; esac
		d=$(dirname "/${l#"$SYSROOT"/}")
		[ -e "$d/$t" ] && ln -sf "$d/$t" "$l"
	done
else
	log "all dependencies already present system-wide"
fi

# ---- 3. build environment (absolute rpath -> no LD_PRELOAD at runtime) ----
export CPATH=$SYSROOT/usr/include
export LIBRARY_PATH=$SYSROOT/usr/lib/$MA
export LDFLAGS="-L$SYSROOT/usr/lib/$MA -Wl,-rpath,$SYSROOT/usr/lib/$MA"
export PKG_CONFIG_PATH=$SYSROOT/usr/lib/$MA/pkgconfig
export PKG_CONFIG_SYSROOT_DIR=$SYSROOT

# ---- source fallbacks for ports arches whose apt pool is incomplete ----
# debian-ports (loong64, …) can 404 whole packages, leaving the sysroot without
# capstone/uthash. wcc.c needs <capstone/capstone.h>; build/fetch from source.
MA_LIB="$SYSROOT/usr/lib/$MA"
if ! [ -e "$SYSROOT/usr/include/capstone/capstone.h" ] && ! [ -e /usr/include/capstone/capstone.h ]; then
	log "capstone missing from sysroot/system -- building 5.0.6 core-only from source"
	cd "$WORK"
	curl -fsSL https://github.com/capstone-engine/capstone/archive/refs/tags/5.0.6.tar.gz -o capstone-5.0.6.tar.gz
	tar xf capstone-5.0.6.tar.gz
	( cd capstone-5.0.6 && CAPSTONE_BUILD_CORE_ONLY=yes make -j"$JOBS" )
	mkdir -p "$SYSROOT/usr/include/capstone" "$MA_LIB"
	cp capstone-5.0.6/include/capstone/*.h "$SYSROOT/usr/include/capstone/"
	cp capstone-5.0.6/libcapstone.a   "$MA_LIB/" 2>/dev/null || true
	cp capstone-5.0.6/libcapstone.so* "$MA_LIB/" 2>/dev/null || true
fi
if ! [ -e "$SYSROOT/usr/include/uthash.h" ] && ! [ -e /usr/include/uthash.h ]; then
	log "uthash.h missing -- fetching header"
	mkdir -p "$SYSROOT/usr/include"
	curl -fsSL https://raw.githubusercontent.com/troydhanson/uthash/v2.3.0/src/uthash.h -o "$SYSROOT/usr/include/uthash.h"
fi

# ---- 4. obtain WCC source, then build ----
# WCC_SRC: build from an existing local tree instead of cloning. For hosts
# that cannot reach GitHub (e.g. NAT4 boxes where git-over-IPv4 is reset);
# copy a tree over with submodules ALREADY populated. Skips clone+submodule.
if [ -n "${WCC_SRC:-}" ]; then
	[ -f "$WCC_SRC/src/wcc/Makefile" ] || { echo "!! WCC_SRC=$WCC_SRC is not a WCC tree"; exit 1; }
	log "using local tree $WCC_SRC (no clone; submodules must be populated there)"
	mkdir -p "$SRC"
	cp -a "$WCC_SRC/." "$SRC/"
	cd "$SRC"
else
	log "clone $WCC_REPO @ $WCC_REF"
	git clone "$WCC_REPO" "$SRC"
	cd "$SRC"
	git checkout --detach "$WCC_REF"
	# Flaky GitHub (debian-ports farm boxes): HTTP/1.1 dodges the GnuTLS -110 resets,
	# and init ONLY the submodule the build needs. linenoise is required by wsh;
	# openlibm is used only without a system libm (we link -lm), doc/wikidocs is
	# docs -- cloning those over a flaky link stalls for minutes and aborts.
	git config http.version HTTP/1.1 2>/dev/null || true
	git submodule update --init src/wsh/linenoise
fi
log "build (-j$JOBS)"
make -j"$JOBS"
[ -x bin/wsh ] || { echo "!! build produced no bin/wsh"; exit 1; }

# ---- 5. stage scripts ----
cp -r "$SRC/src/wsh/scripts/." "$SCRIPTS"

# ---- 6. wrapper: correct rpath for every wcc tool + scripts dir for wsh ----
cat > "$ROOT/wsh" <<EOF
#!/bin/sh
# generated by install-wcc.sh
export LD_LIBRARY_PATH="$SYSROOT/usr/lib/$MA\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$SRC/bin/wsh" -S "$SCRIPTS" "\$@"
EOF
chmod +x "$ROOT/wsh"

# Put `wsh` on PATH if a standard user bin dir exists, so the wrapper is
# callable by name. The raw bin/wsh has no -S default and will not work.
for bindir in "$HOME/.local/bin" "$HOME/bin"; do
	if [ -d "$bindir" ]; then
		ln -sf "$ROOT/wsh" "$bindir/wsh"
		log "linked $bindir/wsh -> $ROOT/wsh"
		break
	fi
done

# ---- 7. per-host manifest ----
COMMIT=$(git -C "$SRC" rev-parse HEAD 2>/dev/null || echo unknown)
ENDIAN=$(lscpu 2>/dev/null | awk -F: '/Byte Order/{gsub(/^[ \t]+/,"",$2);print $2}')
[ -z "$ENDIAN" ] && ENDIAN=unknown
{
	echo "host:      $(uname -n)"
	echo "arch:      $(uname -m)"
	echo "endian:    $ENDIAN"
	echo "kernel:    $(uname -r)"
	echo "pagesize:  $(getconf PAGESIZE 2>/dev/null || echo '?')"
	echo "multiarch: $MA"
	echo "gcc:       $(gcc -dumpfullversion 2>/dev/null || gcc -dumpversion)"
	echo "libc:      $(ldd --version 2>&1 | head -1)"
	echo "wcc_ref:   $WCC_REF"
	echo "commit:    $COMMIT"
	echo "built:     $(date -u +%FT%TZ)"
} | tee "$ROOT/manifest.txt"
"$ROOT/wsh" -V 2>/dev/null | sed 's/^/wsh:       /' | tee -a "$ROOT/manifest.txt" || true

log "done"
echo "   run:      $ROOT/wsh /lib/$MA/libc.so.6"
echo "   manifest: $ROOT/manifest.txt"

} # end install-wcc.sh (closing brace must be the last bytes; see note above)
