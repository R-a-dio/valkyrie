#!/usr/bin/env bash
# sandbox/test.sh — behavior tests for the ffmpeg/ffprobe nsjail wrappers.
# Needs no root, namespaces, or a real nsjail: runs the wrappers bare via PATH
# with fake "real" binaries and a fake nsjail that records argv and execs the
# target after "--". Run:  bash sandbox/test.sh

set -u

HERE="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd || exit 1)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

# Layout mirrors deployment: $TMP/bin holds fake real binaries + fake nsjail;
# the sandbox dir ($HERE) is put FIRST on PATH in every invocation.
mkdir -p "$TMP/bin" "$TMP/music"
printf 'DUMB-DATA' >"$TMP/music/song.flac"

cat >"$TMP/bin/ffmpeg" <<'EOF'
#!/usr/bin/env bash
printf 'FAKE-FFMPEG-OUT\n'
printf 'FAKE-FFMPEG-ERR\n' >&2
exit "${FAKE_FFMPEG_EXIT:-0}"
EOF
cat >"$TMP/bin/ffprobe" <<'EOF'
#!/usr/bin/env bash
printf 'FAKE-FFPROBE-OUT\n'
printf 'FAKE-FFPROBE-ERR\n' >&2
exit "${FAKE_FFPROBE_EXIT:-0}"
EOF
chmod +x "$TMP/bin/ffmpeg" "$TMP/bin/ffprobe"

cat >"$TMP/bin/nsjail" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${NSJAIL_RECORD:-}" ]]; then
  printf '%s\n' "$@" > "$NSJAIL_RECORD"
fi
args=("$@")
for i in "${!args[@]}"; do
  [[ "${args[$i]}" == "--" ]] && exec "${args[@]:$((i+1))}"
done
exit 99
EOF
chmod +x "$TMP/bin/nsjail"

# PATH with the sandbox dir first, then the fake real binaries.
run_path()   { printf '%s' "$HERE:$TMP/bin:$PATH"; }

# argv-inspection helpers (argv file is one-arg-per-line).
contains_line()  { grep -q -- "^$1$" "$2"; }
contains_after() { grep -A1 -- "^$1$" "$2" | grep -q -- "^$3$"; }

# Test 1: bare `ffmpeg` via PATH -> sandbox dir first; streams + exit code.
{
  PATH="$(run_path)" \
  TMPDIR="$TMP" \
  FAKE_FFMPEG_EXIT=0 \
  NSJAIL_RECORD="$TMP/argv1" \
  ffmpeg -hide_banner -i "$TMP/music/song.flac" -f s16le -ac 2 -ar 44100 -acodec pcm_s16le -
} >"$TMP/out1" 2>"$TMP/err1"
rc=$?

if [[ $rc -eq 0 ]] && grep -q 'FAKE-FFMPEG-OUT' "$TMP/out1" && grep -q 'FAKE-FFMPEG-ERR' "$TMP/err1"; then
  ok "t1 bare-ffmpeg-via-PATH forward+streams+exit0"
else
  bad "t1 rc=$rc out=$(cat "$TMP/out1" 2>/dev/null) err=$(cat "$TMP/err1" 2>/dev/null)"
fi

if contains_line --pass_fd "$TMP/argv1"; then
  bad "t1 unexpected --pass_fd in argv"
else
  ok "t1 argv has no --pass_fd for stdout output"
fi
if contains_after -R "$TMP/argv1" ".*$TMP/music/song.flac"; then
  ok "t1 input bind-mounted -R"
else
  bad "t1 missing -R input; argv: $(cat "$TMP/argv1" 2>/dev/null)"
fi
if contains_line -c "$TMP/argv1"; then
  ok "t1 chroot flag present"
else
  bad "t1 missing -c chroot"
fi
if contains_line -- "$TMP/argv1" && grep -q "bin/ffmpeg" "$TMP/argv1"; then
  ok "t1 real binary forwarded after --"
else
  bad "t1 real binary not forwarded"
fi
if grep -q "s16le" "$TMP/argv1"; then
  ok "t1 original args forwarded"
else
  bad "t1 args lost"
fi

# Test 2: exit code propagation on failure.
PATH="$(run_path)" FAKE_FFMPEG_EXIT=7 TMPDIR="$TMP" \
  ffmpeg -i "$TMP/music/song.flac" -f s16le - >/dev/null 2>&1
rc=$?
[[ $rc -eq 7 ]] && ok "t2 exit code 7 propagated" || bad "t2 rc=$rc expected 7"

# Test 3: ffprobe positional input (ProbeDuration style: file is LAST arg).
PATH="$(run_path)" TMPDIR="$TMP" FAKE_FFPROBE_EXIT=0 NSJAIL_RECORD="$TMP/argv3" \
  ffprobe -loglevel error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$TMP/music/song.flac" >"$TMP/out3" 2>&1
rc=$?
if [[ $rc -eq 0 ]] && grep -q 'FAKE-FFPROBE-OUT' "$TMP/out3" && \
   contains_after -R "$TMP/argv3" ".*$TMP/music/song.flac"; then
  ok "t3 ffprobe positional input mounted"
else
  bad "t3 rc=$rc argv=$(cat "$TMP/argv3" 2>/dev/null)"
fi

# Test 4: /proc/<pid>/fd/<N> output rewrite + --pass_fd. Open a real fd owned
# by this shell, then run the wrapper as our direct child (mirrors
# valkyrie -> ffmpeg). If opening /proc/<pid>/fd/<N> is possible here the
# wrapper must rewrite + pass_fd; otherwise it must fail closed.
exec {keepfd}<>"$TMP/music/song.flac"
fixture="/proc/$$/fd/$keepfd"

if ( exec 200<>"$fixture" ) 2>/dev/null; then
  expect_rewrite=1
else
  expect_rewrite=0
fi

PATH="$(run_path)" TMPDIR="$TMP" NSJAIL_RECORD="$TMP/argv4" \
  ffmpeg -hide_banner -loglevel error -i - -c:a copy -f flac -y "$fixture" >"$TMP/out4" 2>"$TMP/err4"
rc=$?

if [[ $expect_rewrite -eq 1 ]]; then
  if contains_line --pass_fd "$TMP/argv4" && \
     contains_after -y "$TMP/argv4" "/proc/self/fd/[0-9]\\+"; then
    ok "t4 /proc openable: arg rewritten + --pass_fd present"
  else
    bad "t4 /proc openable: missing rewrite; argv=$(cat "$TMP/argv4" 2>/dev/null)"
  fi
else
  if [[ $rc -ne 0 ]] && [[ ! -e "$TMP/argv4" ]]; then
    ok "t4 /proc not openable: failed closed (rc=$rc)"
  else
    bad "t4 /proc not openable: should have failed closed (rc=$rc)"
  fi
fi

# Test 5: stdin passthrough (probeText: -i -).
printf 'STDIN-DATA' | PATH="$(run_path)" TMPDIR="$TMP" FAKE_FFPROBE_EXIT=0 NSJAIL_RECORD="$TMP/argv5" \
  ffprobe -loglevel fatal -hide_banner -show_entries format_tags=title -of default=noprint_wrappers=1 -i - >"$TMP/out5" 2>&1
rc=$?
if [[ $rc -eq 0 ]] && contains_line -- "$TMP/argv5" && grep -q "bin/ffprobe" "$TMP/argv5"; then
  ok "t5 stdin (-i -) invocation forwarded"
else
  bad "t5 rc=$rc argv=$(cat "$TMP/argv5" 2>/dev/null)"
fi

# Test 6: fail-closed when the real binary is missing (only the sandbox dir on PATH).
PATH_ONLY_SANDBOX="$HERE:$PATH"
PATH="$PATH_ONLY_SANDBOX" NSJAIL_RECORD="$TMP/argv6" \
  bash "$HERE/ffmpeg" -i "$TMP/music/song.flac" -f s16le - >"$TMP/out6" 2>"$TMP/err6"
rc=$?
if [[ $rc -ne 0 ]] && grep -q "real ffmpeg not found" "$TMP/err6"; then
  ok "t6 fail-closed when real binary missing (rc=$rc)"
else
  bad "t6 rc=$rc err=$(cat "$TMP/err6" 2>/dev/null)"
fi

# Test 7: no scratch dirs/logs left behind (every path goes through the EXIT trap).
leftover="$(find "$TMP" -maxdepth 1 -name 'nsjail.*' -print 2>/dev/null)"
if [[ -z "$leftover" ]]; then
  ok "t7 no leftover nsjail.* scratch/log in TMPDIR"
else
  bad "t7 leftover scratch: $(printf '%s' "$leftover")"
fi

printf '\n== %d passed, %d failed ==\n' "$pass" "$fail"
[[ $fail -eq 0 ]]