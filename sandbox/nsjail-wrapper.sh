#!/usr/bin/env bash
# Shared nsjail for ffmpeg/ffprobe invocations.

set -u

# Find the path where this script is located to find the rest of the files.
_sandbox_dir="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd || exit 1)"
NSJAIL_CONF="$_sandbox_dir/nsjail.cfg"
NSJAIL_SECCOMP="$_sandbox_dir/nsjail.seccomp.kafel"

: "${VALKYRIE_ALLOW_FALLBACK:=0}"   # If this is set, the jail is bypassed.

# Use sensible defaults for the directories available to the jail.
_STD_DIRS=(/ /proc /tmp /dev /etc /lib /lib64 /usr /usr/lib /usr/lib64
           /usr/local /usr/local/lib /usr/local/lib64)

_READONLY_DIRS=(/lib /lib64 /usr/lib /usr/lib64 /usr/local/lib /usr/local/lib64)
_READONLY_FILES=(/etc/ld.so.cache /etc/ld.so.conf /etc/ld.so.conf.d
                 /dev/null /dev/zero /dev/urandom /dev/full)

_SCRATCH=""

# Remove the scratch dir (chroot root + nsjail log) on script exit.
scratch_cleanup() {
    if [[ -n "$_SCRATCH" && -d "$_SCRATCH" ]]; then
        rm -rf -- "$_SCRATCH"
    fi
}

# Abort with an error; optionally run unsandboxed as an explicit emergency override.
fail_closed() {
    echo "valkyrie-$(basename -- "$0"): ERROR: $*" >&2
    if [[ "${VALKYRIE_ALLOW_FALLBACK:-0}" == "1" ]] && [[ -x "${_REAL_BIN:-}" ]]; then
        echo "valkyrie-$(basename -- "$0"): unsandboxed fallback for $_REAL_BIN" >&2
        scratch_cleanup
        exec "$_REAL_BIN" "${_WRAP_ARGS[@]:-}"
    fi
    exit 1
}

# Find the first executable "$name" on PATH that is NOT in our sandbox dir
# (which is first on valkyrie's PATH, so the distro binary is the next match).
resolve_real() {
    local name="$1" dir path cand real
    local IFS=:
    for dir in $PATH; do
        [[ -n "$dir" ]] || dir="."
        path="$(readlink -f -- "$dir/$name" 2>/dev/null)" || continue
        # skip our own wrapper and anything living next to it
        [[ "$path" == "$_sandbox_dir/"* ]] && continue
        [[ -x "$path" && ! -d "$path" ]] || continue
        # refuse a binary that just sources our wrapper (self-wrap guard)
        if [[ -r "$path" ]] && head -c 200 "$path" 2>/dev/null | grep -q 'nsjail-wrapper.sh'; then
            continue
        fi
        printf '%s\n' "$path"
        return 0
    done
    return 1
}

# nsjail_wrap <name> [args...]  (name = "ffmpeg" or "ffprobe")
nsjail_wrap() {
    local name="$1"
    shift
    _WRAP_ARGS=("$@")

    local n=${#_WRAP_ARGS[@]}

    # Resolve the real binary + toolchain; fail if anything is missing.
    _REAL_BIN="$(resolve_real "$name")" || fail_closed "real $name not found on PATH"
    local real_basename="$name"

    command -v nsjail >/dev/null 2>&1 ||
        fail_closed "nsjail binary not found on PATH"

    [[ -r "$NSJAIL_CONF" ]] || fail_closed "missing nsjail config: $NSJAIL_CONF"
    [[ -r "$NSJAIL_SECCOMP" ]] || fail_closed "missing seccomp policy: $NSJAIL_SECCOMP"

    # Scratch dir holds both the chroot root and the nsjail log; the EXIT trap
    # removes it on every exit path (normal, fail_closed, errors, signals).
    local jdir jlog
    _SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/nsjail.XXXXXX" 2>/dev/null)" ||
        fail_closed "mktemp failed"
    trap 'scratch_cleanup' EXIT
    trap 'scratch_cleanup; exit 130' INT TERM HUP
    jdir="$_SCRATCH/root"
    jlog="$_SCRATCH/nsjail.log"
    mkdir -p "$jdir" 2>/dev/null || fail_closed "cannot create jail root"
    chmod 0755 "$jdir" 2>/dev/null || true

    # Pre-create the standard jail dirs inside the scratch root.
    local d
    for d in "${_STD_DIRS[@]}"; do
        mkdir -p "$jdir/$d" 2>/dev/null || true
    done

    # nsjail base: ONCE mode, logs to file (never to our stderr).
    local -a nsj=(
        "nsjail" -Mo -q -l "$jlog"
        -C "$NSJAIL_CONF"
        -P "$NSJAIL_SECCOMP"
        -c "$jdir"
    )

    # Read-only bind mounts of the system bits the dynamic binary needs.
    local -a mounts=()
    local m
    for d in "${_READONLY_DIRS[@]}"; do
        [[ -d "$d" ]] && { mounts+=(-R "$d"); mkdir -p "$jdir/$d" 2>/dev/null || true; }
    done
    for d in "${_READONLY_FILES[@]}"; do
        if [[ -e "$d" ]]; then
            mounts+=(-R "$d")
            if [[ -d "$d" ]]; then
                mkdir -p "$jdir/$d" 2>/dev/null || true
            else
                mkdir -p "$jdir/$(dirname -- "$d")" 2>/dev/null || true
            fi
        fi
    done
    mounts+=(-R "$_REAL_BIN")
    mkdir -p "$jdir/$(dirname -- "$_REAL_BIN")" 2>/dev/null || true

    # Collect input paths: args after -i, or the positional file for ffprobe.
    local -a inputs=() seen=()
    local i=0 a nb
    while (( i < n )); do
        a="${_WRAP_ARGS[$i]}"
        if [[ "$a" == "-i" ]] && (( i + 1 < n )); then
            nb="${_WRAP_ARGS[$((i + 1))]}"
            # Only if the file exists.
            if [[ -e "$nb" ]]; then
                inputs+=("$nb")
                i=$((i + 1))
            fi
        elif [[ "$real_basename" == "ffprobe" && "$a" != -* && -e "$a" ]]; then
            inputs+=("$a")
        fi
        i=$((i + 1))
    done

    # Bind-mount each input read-only (dedup by realpath).
    local rp key k dup
    if (( ${#inputs[@]} > 0 )); then
        for a in "${inputs[@]}"; do
            rp="$(realpath -m -- "$a" 2>/dev/null)" ||
                fail_closed "cannot resolve input path: $a"
            [[ -e "$rp" ]] || fail_closed "input path does not exist: $rp"

            dup=0
            for k in "${seen[@]}"; do
                [[ "$k" == "$rp" ]] && { dup=1; break; }
            done
            (( dup )) && continue
            seen+=("$rp")
            mounts+=(-R "$rp")
            if [[ -d "$rp" ]]; then
                mkdir -p "$jdir/$rp" 2>/dev/null || true
            else
                mkdir -p "$jdir/$(dirname -- "$rp")" 2>/dev/null || true
            fi
        done
    fi

    # Memfd output case (/proc/<pid>/fd/<N>): the path points into the parent,
    # so open that fd here, pass it via --pass_fd, and rewrite the arg to
    # /proc/self/fd/200 (same data flow valkyrie uses unsandboxed today).
	#
	# This only works if the memfd is the *last* argument!
    if (( n > 0 )) && [[ "${_WRAP_ARGS[$((n - 1))]}" =~ ^/proc/[0-9]+/fd/[0-9]+$ ]]; then
        local last="${_WRAP_ARGS[$((n - 1))]}"
        [[ -e "$last" ]] || fail_closed "output fd path not accessible: $last"
        if ! ( exec 200<>"$last" ) 2>/dev/null; then
            fail_closed "cannot open output fd $last"
        fi
        exec 200<>"$last"
        _WRAP_ARGS[$((n - 1))]="/proc/self/fd/200"
        nsj+=(--pass_fd 200)
    fi

    # Writable scratch via tmpfs; nothing else in the jail is writable.
    nsj+=(-m none:/tmp:tmpfs:size=1g,mode=1777)
    mkdir -p "$jdir/tmp" 2>/dev/null || true

    nsj+=("${mounts[@]}")

    # ---- go ----
    local rc
    "${nsj[@]}" -- "$_REAL_BIN" "${_WRAP_ARGS[@]}"
    rc=$?

    # Scratch cleaned by the EXIT trap; just propagate the child's exit code.
    exit "$rc"
}
