#!/bin/sh
set -eu

umask 022

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
remote_root=${MSYS_TK_XFT_ROOT:-/opt/msys-dev/tk-xft-runtime}
identity=${MSYS_SSH_IDENTITY:-$HOME/.ssh/msys-dev-ed25519}
control_path=${MSYS_SSH_CONTROL_PATH:-$HOME/.ssh/msys-dev-%r@%h:%p}
cache=${CACHE_DIR:-$repo/cache}

usage() {
    cat >&2 <<EOF
usage:
  $0 [stage] USER@HOST [CANDIDATE_ID]
  $0 activate USER@HOST CANDIDATE_ID
  $0 rollback USER@HOST

stage is the default.  It downloads locked inputs, uploads only the build
bundle, builds one isolated candidate, and runs font-doctor once.  It never
activates the candidate.
EOF
}

fail() {
    echo "install-target: $*" >&2
    exit 2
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

case "$remote_root" in
    /opt/msys-dev/tk-xft-runtime) ;;
    *) fail "MSYS_TK_XFT_ROOT must be /opt/msys-dev/tk-xft-runtime" ;;
esac

action=${1:-}
case "$action" in
    stage|activate|rollback) shift ;;
    *) action=stage ;;
esac
target=${1:-}
test -n "$target" || { usage; exit 2; }
shift
case "$target" in
    -*|*[!A-Za-z0-9_.:@-]*) fail "unsafe SSH target: $target" ;;
esac

test -f "$identity" || fail "SSH identity is missing: $identity"

remote() {
    ssh -i "$identity" \
        -o BatchMode=yes \
        -o ControlMaster=auto \
        -o ControlPersist=2h \
        -o "ControlPath=$control_path" \
        "$target" "$1"
}

case "$action" in
    activate)
        candidate_id=${1:-}
        test "$#" -eq 1 || { usage; exit 2; }
        valid_candidate_id "$candidate_id" || fail "invalid candidate id: $candidate_id"
        remote "MSYS_TK_XFT_ROOT='$remote_root' '$remote_root/src/scripts/pointer-target.sh' activate '$candidate_id'"
        exit $?
        ;;
    rollback)
        test "$#" -eq 0 || { usage; exit 2; }
        remote "MSYS_TK_XFT_ROOT='$remote_root' '$remote_root/src/scripts/pointer-target.sh' rollback"
        exit $?
        ;;
esac

test "$#" -le 1 || { usage; exit 2; }
for tool in curl sha256sum tar ssh awk wc tr mktemp; do
    command -v "$tool" >/dev/null 2>&1 || fail "missing workstation tool: $tool"
done

tools_dir=${MSYS_TOOLS_DIR:-$repo/../msys-tools}
tools_python=${MSYS_TOOLS_PYTHON:-python3}
test -f "$tools_dir/msys_tools/dev.py" || fail "msys-tools is missing: $tools_dir"
command -v "$tools_python" >/dev/null 2>&1 || fail "missing Python for msys-tools: $tools_python"

candidate_id=${1:-${MSYS_TK_XFT_CANDIDATE_ID:-}}
if test -z "$candidate_id"; then
    lock_hash=$(sha256sum "$repo/sources.lock" | awk '{print $1}')
    build_hash=$(sha256sum "$repo/scripts/build-target.sh" | awk '{print $1}')
    bundle_hash=$(printf '%s%s' "$lock_hash" "$build_hash" | sha256sum | awk '{print $1}')
    candidate_id=tk9.0.3-xft-$(printf '%.12s' "$bundle_hash")
fi
valid_candidate_id "$candidate_id" || fail "invalid candidate id: $candidate_id"

transfer_dir=$(mktemp -d "${TMPDIR:-/tmp}/msys-tk-xft.XXXXXX")
cleanup_local() {
    rc=$?
    trap - EXIT HUP INT TERM
    rm -rf "$transfer_dir"
    exit "$rc"
}
trap cleanup_local EXIT HUP INT TERM

mkdir -p "$cache"

# Fetch is deliberately part of this one public entry point.  Existing files
# are accepted only when both their locked byte count and SHA-256 match.
while read -r digest size name url extra; do
    case "$digest" in ''|'#'*) continue ;; esac
    test -z "${extra:-}" || fail "malformed sources.lock row for $name"
    case "$name" in
        [A-Za-z0-9]*) ;;
        *) fail "unsafe locked filename: $name" ;;
    esac
    case "$name" in
        *[!A-Za-z0-9._+-]*|*..*) fail "unsafe locked filename: $name" ;;
    esac
    file=$cache/$name
    if test -f "$file"; then
        actual=$(sha256sum "$file" | awk '{print $1}')
        actual_size=$(wc -c < "$file" | tr -d ' ')
        test "$actual" = "$digest" && test "$actual_size" = "$size" || \
            fail "refusing mismatched cached file: $file"
        echo "[cached] $name"
        continue
    fi
    temporary=$file.part
    rm -f "$temporary"
    echo "[download] $name"
    curl --fail --location --retry 3 --output "$temporary" "$url"
    actual=$(sha256sum "$temporary" | awk '{print $1}')
    actual_size=$(wc -c < "$temporary" | tr -d ' ')
    if test "$actual" != "$digest" || test "$actual_size" != "$size"; then
        rm -f "$temporary"
        fail "integrity check failed for $name"
    fi
    mv "$temporary" "$file"
done < "$repo/sources.lock"

echo "[stage] candidate $candidate_id"
remote "umask 022; mkdir -p '$remote_root/src/scripts' '$remote_root/cache'"

# Upload only the three maintained scripts and the lock.  Tests, documents,
# arbitrary workspace archives, and an existing target candidate are excluded.
source_archive=$transfer_dir/source.tar
tar -C "$repo" -cf "$source_archive" -- \
    sources.lock scripts/build-target.sh scripts/pointer-target.sh
remote "umask 022; tar --no-same-owner --no-same-permissions -C '$remote_root/src' -xf -; chmod 0755 '$remote_root/src/scripts/build-target.sh' '$remote_root/src/scripts/pointer-target.sh'; chmod 0644 '$remote_root/src/sources.lock'" \
    < "$source_archive"
rm -f "$source_archive"

case "${MSYS_SKIP_CACHE_UPLOAD:-0}" in
    0)
        set --
        while read -r digest size name url extra; do
            case "$digest" in ''|'#'*) continue ;; esac
            test -z "${extra:-}" || fail "malformed sources.lock row"
            case "$name" in
                [A-Za-z0-9]*) ;;
                *) fail "unsafe locked filename: $name" ;;
            esac
            case "$name" in
                *[!A-Za-z0-9._+-]*|*..*) fail "unsafe locked filename: $name" ;;
            esac
            set -- "$@" "$name"
        done < "$repo/sources.lock"
        cache_archive=$transfer_dir/cache.tar
        tar -C "$cache" -cf "$cache_archive" -- "$@"
        remote "umask 022; tar --no-same-owner --no-same-permissions -C '$remote_root/cache' -xf -; chmod 0644 '$remote_root/cache'/*" \
            < "$cache_archive"
        rm -f "$cache_archive"
        ;;
    1) echo "[stage] using the target's already-locked cache" ;;
    *) fail "MSYS_SKIP_CACHE_UPLOAD must be 0 or 1" ;;
esac

resume=${MSYS_TK_XFT_RESUME:-0}
jobs=${MSYS_TK_XFT_JOBS:-2}
case "$resume" in 0|1) ;; *) fail "MSYS_TK_XFT_RESUME must be 0 or 1" ;; esac
case "$jobs" in ''|*[!0-9]*) fail "MSYS_TK_XFT_JOBS must be an integer" ;; esac
test "$jobs" -ge 1 && test "$jobs" -le 16 || fail "MSYS_TK_XFT_JOBS must be between 1 and 16"
if remote "test -x '$remote_root/candidates/$candidate_id/bin/python3' && test -s '$remote_root/evidence/$candidate_id/build.json'"; then
    echo "[stage] reusing built candidate; running font-doctor again"
else
    remote "MSYS_TK_XFT_ROOT='$remote_root' MSYS_TK_XFT_CANDIDATE_ID='$candidate_id' MSYS_TK_XFT_RESUME='$resume' MSYS_TK_XFT_JOBS='$jobs' '$remote_root/src/scripts/build-target.sh'"
fi

# Use the maintained MSYS probe exactly once.  That probe creates real Tk
# controls and checks CJK advances plus the live Xft/Fontconfig/FreeType maps.
set -- -m msys_tools.dev font-doctor \
    --target "$target" \
    --remote /opt/msys-dev \
    --runtime-dir "${MSYS_RUNTIME_DIR:-/tmp/msys-main}" \
    --python "$remote_root/candidates/$candidate_id/bin/python3" \
    --family "${MSYS_TK_XFT_FONT_FAMILY:-Noto Sans CJK SC}" \
    --size "${MSYS_TK_XFT_FONT_SIZE:-16}"
if test -n "${MSYS_TK_XFT_DISPLAY:-}"; then
    set -- "$@" --display "$MSYS_TK_XFT_DISPLAY"
fi
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$tools_dir${PYTHONPATH:+:$PYTHONPATH}" \
MSYS_DEV_SSH_KEY="$identity" \
MSYS_DEV_SSH_CONTROL="$control_path" \
MSYS_DEV_SSH_CONTROL_PERSIST=2h \
    "$tools_python" "$@"

# Only a successful maintained probe creates the activation gate.
remote "set -eu; marker='$remote_root/evidence/$candidate_id/font-doctor.ok'; printf '%s\n' accepted > \"\$marker.new\"; mv -T \"\$marker.new\" \"\$marker\""

# The formal Release composer accepts only a complete runtime carrying this
# post-probe attestation.  The candidate id alphabet is validated above, so the
# compact JSON can be emitted without a second serialization dependency.
remote "set -eu; marker='$remote_root/candidates/$candidate_id/.msys-tk-xft-runtime.json'; printf '%s\n' '{\"schema\":\"msys.tk-xft-runtime.v1\",\"candidate_id\":\"$candidate_id\",\"xft_backend\":\"libXft.so.2\",\"font_doctor\":\"passed\"}' > \"\$marker.new\"; chmod 0644 \"\$marker.new\"; mv -T \"\$marker.new\" \"\$marker\""

echo "install-target: verified candidate $candidate_id"
echo "candidate: $remote_root/candidates/$candidate_id"
echo "not activated; explicit command: $0 activate $target $candidate_id"
