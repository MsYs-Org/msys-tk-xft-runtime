#!/bin/sh
set -eu

umask 022
build_started_epoch=$(date +%s)
root=${MSYS_TK_XFT_ROOT:-/opt/msys-dev/tk-xft-runtime}
candidate_id=${1:-${MSYS_TK_XFT_CANDIDATE_ID:-}}
base_python=${MSYS_TK_XFT_BASE_PYTHON:-/opt/msys/current/.runtime/python/bin/python3}
resume=${MSYS_TK_XFT_RESUME:-0}
jobs=${MSYS_TK_XFT_JOBS:-2}

fail() {
    echo "build-target: $*" >&2
    exit "${2:-2}"
}

assert_no_python_cache() {
    tree=$1
    forbidden=$(find "$tree" \( \
        -type d -name __pycache__ -o \
        -type f \( -name '*.pyc' -o -name '*.pyo' \) \
    \) -print -quit)
    test -z "$forbidden" || \
        fail "candidate contains forbidden Python cache: ${forbidden#"$tree"/}"
}

valid_candidate_id() {
    value=$1
    test -n "$value" && test "${#value}" -le 64 || return 1
    case "$value" in
        [A-Za-z0-9]*) ;;
        *) return 1 ;;
    esac
    case "$value" in
        *[!A-Za-z0-9._-]*|*..*) return 1 ;;
    esac
    return 0
}

test "$#" -le 1 || fail "usage: $0 [CANDIDATE_ID]"
valid_candidate_id "$candidate_id" || fail "a safe candidate id is required"
case "$root" in
    /opt/msys-dev/tk-xft-runtime) ;;
    *) fail "root must be /opt/msys-dev/tk-xft-runtime" ;;
esac
case "$base_python" in
    /opt/msys/current/.runtime/python/bin/python3|/opt/msys/releases/*/.runtime/python/bin/python3) ;;
    *) fail "base Python must name a complete MSYS runtime" ;;
esac
case "$resume" in 0|1) ;; *) fail "MSYS_TK_XFT_RESUME must be 0 or 1" ;; esac
case "$jobs" in ''|*[!0-9]*) fail "MSYS_TK_XFT_JOBS must be an integer" ;; esac
test "$jobs" -ge 1 && test "$jobs" -le 16 || fail "MSYS_TK_XFT_JOBS must be between 1 and 16"

mkdir -p "$root"
resolved_root=$(readlink -f "$root")
test "$resolved_root" = /opt/msys-dev/tk-xft-runtime || \
    fail "resolved root escaped /opt/msys-dev/tk-xft-runtime"

src=$root/src
cache=$root/cache
work=$root/work/$candidate_id
candidate=$root/candidates/$candidate_id
evidence=$root/evidence/$candidate_id
stage_root=$root/.staging
install_stage=$stage_root/install-$candidate_id-$$
candidate_stage=$stage_root/candidate-$candidate_id-$$
evidence_stage=$stage_root/evidence-$candidate_id-$$

test ! -e "$candidate" && test ! -L "$candidate" || \
    fail "candidate already exists; choose another id: $candidate_id"
test ! -e "$evidence" && test ! -L "$evidence" || \
    fail "evidence already exists; choose another id: $candidate_id"

base_python=$(readlink -f "$base_python")
base=$(CDPATH= cd -- "$(dirname -- "$base_python")/.." && pwd)
test -x "$base/bin/python3" || fail "base runtime is incomplete: $base"
test "$base" != "$candidate" || fail "candidate cannot be its own base"

for tool in gcc make tar sha256sum dpkg-deb readelf nm comm cmp awk sed \
    grep find sort wc tr readlink cp date head; do
    command -v "$tool" >/dev/null 2>&1 || fail "missing required tool: $tool"
done
test -f "$src/sources.lock" || fail "sources.lock is missing"

build_lock=$root/.build-lock
if ! mkdir "$build_lock" 2>/dev/null; then
    echo "build-target: another build owns $build_lock" >&2
    exit 73
fi
printf '%s\n' "$$" > "$build_lock/pid"
published_evidence=0
published_candidate=0
commit_complete=0
cleanup() {
    rc=$?
    trap - EXIT HUP INT TERM
    if test "$rc" -ne 0 && test "$commit_complete" = 0; then
        test "$published_candidate" = 0 || rm -rf "$candidate"
        test "$published_evidence" = 0 || rm -rf "$evidence"
    fi
    rm -rf "$install_stage" "$candidate_stage" "$evidence_stage"
    rm -f "$build_lock/pid"
    rmdir "$build_lock" 2>/dev/null || true
    exit "$rc"
}
trap cleanup EXIT HUP INT TERM

while read -r digest size name url extra; do
    case "$digest" in ''|'#'*) continue ;; esac
    test -z "${extra:-}" || fail "malformed lock row for $name"
    case "$name" in
        [A-Za-z0-9]*) ;;
        *) fail "unsafe locked filename: $name" ;;
    esac
    case "$name" in
        *[!A-Za-z0-9._+-]*|*..*) fail "unsafe locked filename: $name" ;;
    esac
    file=$cache/$name
    test -f "$file" || fail "missing cache/$name"
    actual=$(sha256sum "$file" | awk '{print $1}')
    actual_size=$(wc -c < "$file" | tr -d ' ')
    test "$actual" = "$digest" && test "$actual_size" = "$size" || {
        echo "build-target: locked input mismatch: $name" >&2
        exit 3
    }
done < "$src/sources.lock"

case "$resume" in
    0) rm -rf "$work" ;;
    1)
        test -f "$work/tcl9.0.3/unix/Makefile" || \
            fail "resume requested without a configured Tcl tree"
        ;;
esac
rm -rf "$install_stage" "$candidate_stage" "$evidence_stage"
rm -rf "$work/sysroot" "$work/tools" "$work/link"
mkdir -p "$work/sysroot" "$work/tools/bin" "$work/link" \
    "$install_stage" "$evidence_stage" "$root/candidates" "$root/evidence" "$stage_root"

for deb in \
    libxft-dev_2.3.2-2_arm64.deb \
    libfontconfig-dev_2.13.1-4.2_arm64.deb \
    libfreetype-dev_2.10.4+dfsg-1+deb11u1_arm64.deb \
    libxrender-dev_0.9.10-1_arm64.deb
do
    dpkg-deb -x "$cache/$deb" "$work/sysroot"
done

sysroot=$work/sysroot
tools=$work/tools
link=$work/link
: > "$evidence_stage/host-font-libraries.sha256"
: > "$evidence_stage/host-font-libraries.paths"
: > "$evidence_stage/host-font-libraries.dynamic.txt"
for spec in \
    'libXft.so:libXft.so.2' \
    'libfontconfig.so:libfontconfig.so.1' \
    'libfreetype.so:libfreetype.so.6' \
    'libXrender.so:libXrender.so.1'
do
    name=${spec%%:*}
    soname=${spec#*:}
    versioned=$(gcc -print-file-name="$soname")
    case "$versioned" in /*) ;; *) versioned= ;; esac
    real=$(readlink -f "${versioned:-/nonexistent}" 2>/dev/null || true)
    test -f "$real" || fail "target runtime library is missing: $soname"
    ln -s "$real" "$link/$name"
    printf '%s -> %s\n' "$name" "$real" >> "$evidence_stage/host-font-libraries.paths"
    sha256sum "$real" >> "$evidence_stage/host-font-libraries.sha256"
    {
        printf '\n[%s -> %s]\n' "$name" "$real"
        readelf -d "$real"
    } >> "$evidence_stage/host-font-libraries.dynamic.txt"
done

cat > "$tools/bin/xft-config" <<EOF
#!/bin/sh
case "\${1:-}" in
  --cflags) echo -I$sysroot/usr/include -I$sysroot/usr/include/freetype2 ;;
  --libs) echo -L$link -lXft -lfontconfig -lfreetype -lXrender ;;
  *) exit 1 ;;
esac
EOF
chmod 0755 "$tools/bin/xft-config"

tar -C "$work" -xzf "$cache/tcl9.0.3-src.tar.gz"
tcl_source=$work/tcl9.0.3
# Only Tcl core is needed to build Tk.  The complete private Python copy keeps
# the base runtime's already-validated extension package directories.
rm -rf "$tcl_source/pkgs"
(
    cd "$tcl_source/unix"
    CFLAGS="-O2 -g0 -fPIC -I$tcl_source/compat/zlib" \
    CPPFLAGS="-O2 -g0 -fPIC -I$tcl_source/compat/zlib" \
    LDFLAGS="-L$link -Wl,-z,noexecstack" \
      ./configure \
        --build=aarch64-unknown-linux-gnu \
        --host=aarch64-unknown-linux-gnu \
        --prefix="$candidate" \
        --enable-shared \
        --disable-rpath \
        --disable-zipfs
    cp config.log "$evidence_stage/tcl-config.log"
    if test "$resume" = 1; then
        rm -f tclPkgConfig.o tclStubCall.o tclUnixFile.o
    fi
    make -j "$jobs"
    make install DESTDIR="$install_stage"
)

tar -C "$work" -xzf "$cache/tk9.0.3-src.tar.gz"
tk_source=$work/tk9.0.3
(
    cd "$tk_source/unix"
    PATH="$tools/bin:$PATH" \
    CFLAGS="-O2 -g0 -fPIC -I$sysroot/usr/include -I$sysroot/usr/include/freetype2" \
    CPPFLAGS="-O2 -g0 -fPIC -I$sysroot/usr/include -I$sysroot/usr/include/freetype2" \
    LDFLAGS="-L$link -Wl,-z,noexecstack" \
      ./configure \
        --build=aarch64-unknown-linux-gnu \
        --host=aarch64-unknown-linux-gnu \
        --prefix="$candidate" \
        --with-tcl="$tcl_source/unix" \
        --enable-shared \
        --disable-rpath \
        --disable-zipfs \
        --enable-xft=yes \
        --x-includes=/usr/include \
        --x-libraries=/usr/lib/aarch64-linux-gnu
    grep -q '^ac_cv_lib_Xft_XftFontOpen=yes' config.log || {
        echo "build-target: Tk configure did not accept XftFontOpen" >&2
        exit 4
    }
    cp config.log "$evidence_stage/tk-config.log"
    if test "$resume" = 1; then
        rm -f tkPkgConfig.o
    fi
    make -j "$jobs"
    make install DESTDIR="$install_stage"
)

payload=$install_stage$candidate
new_tcl=$payload/lib/libtcl9.0.so
new_tk=$payload/lib/libtcl9tk9.0.so
test -s "$new_tcl" && test -s "$new_tk" || {
    echo "build-target: expected Tcl/Tk shared libraries were not produced" >&2
    exit 4
}
readelf -d "$new_tk" | grep -q 'NEEDED.*libXft.so.2' || {
    echo "build-target: candidate Tk has no dynamic Xft dependency" >&2
    exit 4
}
for library in "$new_tcl" "$new_tk"; do
    if readelf -d "$library" | grep -E \
        '/opt/msys-dev/tk-xft-runtime/(work|\.staging)|/opt/msys/releases/' >/dev/null; then
        echo "build-target: candidate library retained a build or release path" >&2
        exit 4
    fi
done

elf_soname() {
    readelf -d "$1" | sed -n '/(SONAME)/s/.*\[\([^]]*\)\].*/\1/p'
}
test "$(elf_soname "$new_tcl")" = "$(elf_soname "$base/lib/libtcl9.0.so")" || {
    echo "build-target: Tcl SONAME differs from the base ABI" >&2
    exit 4
}
test "$(elf_soname "$new_tk")" = "$(elf_soname "$base/lib/libtcl9tk9.0.so")" || {
    echo "build-target: Tk SONAME differs from the base ABI" >&2
    exit 4
}

# Reflinks are copy-on-write when supported; otherwise cp performs a real byte
# copy.  Hard links are forbidden so diagnostics can never mutate a release.
mkdir "$candidate_stage"
cp -a --reflink=auto "$base/." "$candidate_stage/"
test ! "$base/bin/python3" -ef "$candidate_stage/bin/python3" || {
    echo "build-target: candidate Python shares a released inode" >&2
    exit 4
}

base_tkinter=$(find "$base/lib" -type f -path '*/lib-dynload/_tkinter*.so' -print | head -n 1)
test -n "$base_tkinter" || {
    echo "build-target: base _tkinter extension is missing" >&2
    exit 4
}
tkinter_relative=${base_tkinter#"$base/"}
candidate_tkinter=$candidate_stage/$tkinter_relative
test -f "$candidate_tkinter" && test ! "$base_tkinter" -ef "$candidate_tkinter" || {
    echo "build-target: candidate _tkinter shares a released inode" >&2
    exit 4
}

for lib in libtcl9.0.so libtcl9tk9.0.so; do
    rm -f "$candidate_stage/lib/$lib"
    cp "$payload/lib/$lib" "$candidate_stage/lib/$lib"
    chmod 0755 "$candidate_stage/lib/$lib"
done
for library_dir in tcl9.0 tk9.0; do
    if test -d "$payload/lib/$library_dir"; then
        rm -rf "$candidate_stage/lib/$library_dir"
        cp -a "$payload/lib/$library_dir" "$candidate_stage/lib/$library_dir"
    fi
done

test "$(sha256sum "$candidate_tkinter" | awk '{print $1}')" = \
     "$(sha256sum "$base_tkinter" | awk '{print $1}')" || {
    echo "build-target: candidate changed the base _tkinter extension" >&2
    exit 4
}
readelf -d "$candidate_tkinter" > "$evidence_stage/tkinter.dynamic.txt"
readelf -d "$base_tkinter" > "$evidence_stage/tkinter.base-dynamic.txt"
sed -n '/(RPATH)/p;/(RUNPATH)/p' "$evidence_stage/tkinter.dynamic.txt" \
    > "$evidence_stage/tkinter.runtime-paths.txt"
sed -n '/(RPATH)/p;/(RUNPATH)/p' "$evidence_stage/tkinter.base-dynamic.txt" \
    > "$evidence_stage/tkinter.base-runtime-paths.txt"
cmp "$evidence_stage/tkinter.runtime-paths.txt" \
    "$evidence_stage/tkinter.base-runtime-paths.txt" >/dev/null || {
    echo "build-target: candidate _tkinter RPATH/RUNPATH changed" >&2
    exit 4
}
grep -q 'NEEDED.*libtcl9.0.so' "$evidence_stage/tkinter.dynamic.txt" && \
grep -q 'NEEDED.*libtcl9tk9.0.so' "$evidence_stage/tkinter.dynamic.txt" || {
    echo "build-target: _tkinter does not request the expected Tcl/Tk ABI" >&2
    exit 4
}

readelf -W -Ws "$candidate_tkinter" > "$evidence_stage/tkinter.symbols.txt"
readelf -W -Ws "$new_tcl" > "$evidence_stage/tcl.symbols.txt"
readelf -W -Ws "$new_tk" > "$evidence_stage/tk.symbols.txt"
readelf -W -Ws "$candidate_tkinter" | awk '
    $7 == "UND" && $8 ~ /^(Tcl|Tk|Ttk)(_|[A-Z])/ {
        name = $8; sub(/@.*/, "", name); print name
    }
' | sort -u > "$evidence_stage/tkinter.required-tcltk-symbols.txt"
nm -D --defined-only "$new_tcl" "$new_tk" | awk '
    NF >= 3 && $3 ~ /^(Tcl|Tk|Ttk)(_|[A-Z])/ {
        name = $3; sub(/@.*/, "", name); print name
    }
' | sort -u > "$evidence_stage/candidate.exported-tcltk-symbols.txt"
comm -23 \
    "$evidence_stage/tkinter.required-tcltk-symbols.txt" \
    "$evidence_stage/candidate.exported-tcltk-symbols.txt" \
    > "$evidence_stage/tkinter.missing-tcltk-symbols.txt"
test ! -s "$evidence_stage/tkinter.missing-tcltk-symbols.txt" || {
    echo "build-target: candidate libraries do not satisfy _tkinter symbols" >&2
    exit 4
}

PYTHONDONTWRITEBYTECODE=1 "$base/bin/python3" -B - \
    "$candidate_id" "$base" "$candidate_stage" "$candidate" \
    "$src/sources.lock" "$src/scripts/build-target.sh" \
    "$evidence_stage/build.json" <<'PY'
import glob
import hashlib
import json
import os
import platform
import subprocess
import sys

candidate_id, base, staged, final, lock_path, build_script, output = sys.argv[1:]


def sha(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def capture(*argv):
    return subprocess.check_output(argv, text=True, stderr=subprocess.STDOUT).strip()


base_tkinter = glob.glob(os.path.join(base, "lib", "python*", "lib-dynload", "_tkinter*.so"))
candidate_tkinter = glob.glob(os.path.join(staged, "lib", "python*", "lib-dynload", "_tkinter*.so"))
if len(base_tkinter) != 1 or len(candidate_tkinter) != 1:
    raise SystemExit("expected exactly one base and candidate _tkinter extension")

record = {
    "schema": "msys.tk-xft-build-evidence.v2",
    "classification": "private-opt-in-xft-candidate",
    "formal_system_release_eligible": False,
    "candidate_id": candidate_id,
    "candidate_runtime": final,
    "architecture": platform.machine(),
    "base_runtime": os.path.realpath(base),
    "base_python_sha256": sha(os.path.join(base, "bin", "python3")),
    "candidate_python_sha256": sha(os.path.join(staged, "bin", "python3")),
    "base_tkinter_sha256": sha(base_tkinter[0]),
    "candidate_tkinter_sha256": sha(candidate_tkinter[0]),
    "compiler": capture("gcc", "--version").splitlines()[0],
    "flags": {
        "cflags": "-O2 -g0 -fPIC",
        "ldflags": "-Wl,-z,noexecstack",
        "xft_link": "-lXft -lfontconfig -lfreetype -lXrender",
    },
    "sources_lock_sha256": sha(lock_path),
    "build_script_sha256": sha(build_script),
    "candidate_libraries": {},
}
for name in ("libtcl9.0.so", "libtcl9tk9.0.so"):
    path = os.path.join(staged, "lib", name)
    record["candidate_libraries"][name] = {
        "sha256": sha(path),
        "elf_dynamic": capture("readelf", "-d", path).splitlines(),
    }
with open(output, "w", encoding="utf-8") as handle:
    json.dump(record, handle, ensure_ascii=False, indent=2, sort_keys=True)
    handle.write("\n")
PY

# A candidate is an immutable runtime artifact, not a Python working tree.
# Reject caches inherited from the base as well as anything generated during
# this build before either half of the publish transaction becomes visible.
assert_no_python_cache "$candidate_stage"

build_finished_epoch=$(date +%s)
printf '%s\n' "$((build_finished_epoch - build_started_epoch))" \
    > "$evidence_stage/build-duration-seconds.txt"

# Evidence becomes visible first; the immutable candidate directory is the
# readiness boundary used by the pointer tool.
mv -T "$evidence_stage" "$evidence"
published_evidence=1
mv -T "$candidate_stage" "$candidate"
published_candidate=1
commit_complete=1
rm -rf "$work" "$install_stage"

echo "build-target: private candidate ready"
echo "candidate: $candidate"
echo "python: $candidate/bin/python3"
echo "evidence: $evidence"
