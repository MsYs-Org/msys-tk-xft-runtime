#!/bin/sh
set -eu

umask 022

root=${MSYS_TK_XFT_ROOT:-/opt/msys-dev/tk-xft-runtime}
state=$root/state
generations=$state/generations
candidates=$root/candidates
evidence=$root/evidence

fail() {
    echo "pointer-target: $*" >&2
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

case "${MSYS_TK_XFT_TEST_MODE:-0}:$root" in
    0:/opt/msys-dev/tk-xft-runtime) ;;
    1:/tmp/*) ;;
    *) fail "root is outside the private Tk/Xft boundary" ;;
esac
mkdir -p "$root"
resolved_root=$(readlink -f "$root")
case "${MSYS_TK_XFT_TEST_MODE:-0}:$resolved_root" in
    0:/opt/msys-dev/tk-xft-runtime) ;;
    1:/tmp/*) ;;
    *) fail "resolved root is outside the private Tk/Xft boundary" ;;
esac
for tool in readlink mv; do
    command -v "$tool" >/dev/null 2>&1 || fail "missing required tool: $tool"
done

action=${1:-}
case "$action" in activate|rollback) ;; *) fail "usage: $0 activate CANDIDATE_ID | rollback" ;; esac
if test "$action" = activate; then
    test "$#" -eq 2 || fail "activate requires exactly one candidate id"
    requested=$2
    valid_candidate_id "$requested" || fail "invalid candidate id: $requested"
else
    test "$#" -eq 1 || fail "rollback takes no candidate id"
fi

mkdir -p "$generations" "$candidates" "$evidence"
lock=$state/.pointer-lock
if ! mkdir "$lock" 2>/dev/null; then
    fail "another pointer operation owns $lock"
fi
cleanup() {
    rc=$?
    trap - EXIT HUP INT TERM
    rm -f "$state/.active-new-$$"
    rm -rf "$generations/.new-$$"
    rmdir "$lock" 2>/dev/null || true
    exit "$rc"
}
trap cleanup EXIT HUP INT TERM

ensure_stable_link() {
    path=$1
    expected=$2
    if test -L "$path"; then
        test "$(readlink "$path")" = "$expected" || \
            fail "$path is not an MSYS Tk/Xft pointer"
    elif test -e "$path"; then
        fail "refusing to replace non-symlink $path"
    else
        ln -s "$expected" "$path"
    fi
}

decode_candidate_link() {
    link=$1
    prefix=../../../candidates/
    case "$link" in
        "$prefix"*) value=${link#"$prefix"} ;;
        *) return 1 ;;
    esac
    valid_candidate_id "$value" || return 1
    printf '%s\n' "$value"
}

active_candidate() {
    test -L "$state/active/current" || return 1
    link=$(readlink "$state/active/current")
    decode_candidate_link "$link"
}

previous_candidate() {
    test -L "$state/active/previous" || return 1
    link=$(readlink "$state/active/previous")
    decode_candidate_link "$link"
}

verified_candidate() {
    candidate_id=$1
    build=$evidence/$candidate_id/build.json
    marker=$evidence/$candidate_id/font-doctor.ok
    test -s "$build" && test -s "$marker"
}

current=$(active_candidate 2>/dev/null || true)
previous=$(previous_candidate 2>/dev/null || true)

if test "$action" = activate; then
    next=$requested
    test -x "$candidates/$next/bin/python3" || fail "candidate runtime is incomplete: $next"
    verified_candidate "$next" || fail "candidate has not passed font-doctor: $next"
    if test "$current" = "$next"; then
        ensure_stable_link "$root/current" state/active/current
        ensure_stable_link "$root/previous" state/active/previous
        echo "pointer-target: already active: $next"
        exit 0
    fi
    next_previous=$current
else
    test -n "$current" || fail "there is no active candidate"
    test -n "$previous" || fail "there is no previous candidate"
    test -x "$candidates/$previous/bin/python3" || fail "previous runtime is incomplete: $previous"
    verified_candidate "$previous" || fail "previous candidate has not passed font-doctor: $previous"
    next=$previous
    next_previous=$current
fi

ensure_stable_link "$root/current" state/active/current
ensure_stable_link "$root/previous" state/active/previous

generation=$(date -u +%Y%m%dT%H%M%SZ)-$$
generation_new=$generations/.new-$$
generation_final=$generations/$generation
test ! -e "$generation_new" && test ! -e "$generation_final" || \
    fail "generation collision: $generation"
mkdir "$generation_new"
ln -s "../../../candidates/$next" "$generation_new/current"
if test -n "$next_previous"; then
    ln -s "../../../candidates/$next_previous" "$generation_new/previous"
fi
mv -T "$generation_new" "$generation_final"

# The public current/previous links never change.  One rename changes the pair
# observed through them, so readers cannot see a new current with an old
# previous (or vice versa).
active_new=$state/.active-new-$$
ln -s "generations/$generation" "$active_new"
mv -T "$active_new" "$state/active"

echo "pointer-target: current=$next"
if test -n "$next_previous"; then
    echo "pointer-target: previous=$next_previous"
else
    echo "pointer-target: previous=(none)"
fi
