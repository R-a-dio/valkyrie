# valkyrie ffmpeg/ffprobe nsjail sandbox

Drop-in wrappers that sandbox valkyrie's `ffmpeg` / `ffprobe` invocations with
[nsjail](https://github.com/google/nsjail), so the media binaries can only do
what valkyrie needs them to do — and if they are ever exploited, the attacker
is confined to a nearly-empty, read-only jail.

**No changes to valkyrie's code are required.** valkyrie invokes `ffmpeg` and
`ffprobe` via `exec.CommandContext`, resolving argv[0] through `PATH`. These
wrappers are installed earlier on `PATH` than the real binaries, and they exec
the *real* binaries (found by scanning `PATH`) inside an nsjail.

## Deployment contract (everything is self-located — nothing to tune)

1. Put the **whole `sandbox/` directory** earlier on the valkyrie service's
   `PATH` than the distro binaries, e.g.:
   ```bash
   cp -r sandbox /opt/valkyrie-sandbox
   # prepend to the service's PATH: /opt/valkyrie-sandbox before /usr/bin
   ```
2. `nsjail` must be installed and on `PATH`.
3. The `ffmpeg` / `ffprobe` wrapper scripts find the *real* binaries
   themselves: they scan `PATH` and skip their own directory, so whatever
   distro ffmpeg/ffprobe comes next in `PATH` is the one that gets sandboxed.
   No `REAL_FFMPEG`/`REAL_FFPROBE`/`NSJAIL_*` env vars exist anymore.
4. The only environment override is `VALKYRIE_ALLOW_FALLBACK=1` — an
   emergency switch that runs the real binary unsandboxed if jail setup fails.
   Default is **fail closed** (exit non-zero, never run unsandboxed).

## What valkyrie invokes (and what each invocation needs)

| # | valkyrie call site | command | input | output |
|---|---|---|---|---|
| 1 | `streamer/audio/ffprobe.go` `ProbeDuration` | `ffprobe -loglevel error -show_entries format=duration -of ... <file>` | file (positional) | stdout |
| 2 | `streamer/audio/ffprobe.go` `ProbeText` | `ffprobe -loglevel fatal -hide_banner -show_entries ... -i <file>` | file (`-i`) | stdout |
| 3 | `streamer/audio/ffprobe.go` `probeText` (tests) | `ffprobe ... -i -` | **stdin** | stdout |
| 4 | `streamer/audio/decode.go` `DecodeFile` / `jobs/verifier.go` | `ffmpeg -hide_banner -loglevel error -i <file> -f s16le ... -` | file | stdout |
| 5 | `streamer/audio/replaygain.go` `DecodeFileGain` | `ffmpeg -i <file> -af loudnorm=... -f null -` then `ffmpeg -i <file> -af loudnorm=... -f s16le ... -` | file | stdout; **pass 1 JSON read from stderr** |
| 6 | `streamer/audio/spectrum.go` `Spectrum` | `ffmpeg -nostdin -y -v error -hide_banner -i <file> -filter_complex ... -f webp -` | file | stdout |
| 7 | `streamer/audio/metadata.go` `WriteMetadata` → `decode.go` `newFFmpegCmdFile` (song download) | `ffmpeg -hide_banner -loglevel error -i - -c:a copy [-metadata ...] -f <fmt> -y /proc/<pid>/fd/<n>` | **stdin** | **`/proc/<valkyrie-pid>/fd/<n>` memfd path** |

Plus `streamer/audio/metadata.go` `DeleteID3Tags` (`id3v2`) — currently **dead
code** (the `*exec.Cmd` is created but never run); no wrapper needed.

## How the wrappers map each case

- **inputs**: file paths after `-i` (and the positional file for ffprobe's
  `ProbeDuration`) are bind-mounted **read-only** into the jail, at their
  absolute path. `-i -` means stdin, which passes straight through.
- **outputs**: `-` means stdout, which passes through unmodified (valkyrie
  feeds it into a memfd). The `-y /proc/<pid>/fd/<n>` case (song download) is
  special: the path refers to a memfd in the **parent** process, which cannot
  resolve inside the jail's PID namespace. The wrapper opens that fd itself
  (it runs as valkyrie's direct child, same permissions as the raw ffmpeg
  child had today), passes it through with nsjail `--pass_fd 200`, and
  rewrites the argument to `/proc/self/fd/200`.
- **stderr is data**: replaygain pass 1 parses loudnorm's JSON from stderr, so
  the wrapper never writes to the child's stderr and redirects *nsjail's* own
  logging to a file. stdout is unconverted; both fds pass through untouched.
- **exit codes**: the wrapper runs nsjail (which supervises the jailed
  binary), captures its exit code, and exits with the same code.
  `context.WithTimeout` (e.g. the 2s probe timeout) kills the wrapper; nsjail's
  `time_limit` handles the rest.
- **No leftover files**: the chroot root and nsjail's log live together in a
  single `mktemp -d` scratch dir, and a `trap` on `EXIT` (plus `INT`/`TERM`/`HUP`)
  removes it on *every* exit path — normal completion, `fail_closed`,
  `set -u`/bash errors, and signals. The only exception is `SIGKILL` (uncatchable):
  a hard-killed wrapper leaves one scratch dir in `$TMPDIR` that the next
  invocation's own tmp-cleanup and/or the OS reaps. Verified by `sandbox/test.sh`
  (t7) and a focused trap probe for the after-create failure, `set -u`, and
  signal cases.

## How the memfd output case works (the `/proc/<pid>/fd/<N>` trick)

`WriteMetadata` (song download) tells ffmpeg to write into a *memfd owned by
the valkyrie process*, using an output path of the form
`/proc/<valkyrie-pid>/fd/<memfd-fd>`. Inside an nsjail there is a fresh PID
namespace and a fresh `/proc`, so that path cannot resolve.

The wrapper preserves the exact same data flow valkyrie already relies on
today (unsandboxed): a **direct same-uid child** of valkyrie opens
`/proc/<valkyrie-pid>/fd/<n>` — a magic symlink into the parent's fd table —
which yields a handle to the same memfd. Then:

1. the wrapper opens that path itself (`exec 200<>"$last"`) while it is still
   valkyrie's direct child — identical permissions to what the raw ffmpeg
   child does today, so **no new /proc or ptrace requirement is introduced**;
2. the argument is rewritten from `/proc/<valkyrie-pid>/fd/<n>` to
   `/proc/self/fd/200` and `--pass_fd 200` is added, so nsjail keeps fd 200
   open (same fd number) into the jailed ffmpeg;
3. inside the jail, ffmpeg opens `/proc/self/fd/200` — its **own** inherited
   fd, which is the same memfd — and writes there as usual;
4. valkyrie seeks its own memfd handle back to 0 and reads the result,
   exactly as it does today.

Verified end-to-end against a real nsjail by `sandbox/memfd-test.sh`, which
plays valkyrie's role: it creates a real memfd, runs sandboxed ffmpeg writing
into `/proc/<parent>/fd/<N>`, then reads the bytes back out of the jail.
The wrapper-level argv rewrite (`--pass_fd`, fd survival across child
processes) is covered by `sandbox/test.sh` (see below).

## Tests

`sandbox/test.sh` (no root/nsjail needed) validates the wrapper end-to-end at
the argv level with a fake nsjail + fake real binaries, invoked **bare via
PATH** exactly as valkyrie will: stream/exit-code transparency, PATH-based
real-binary discovery, input bind-mount construction, chroot flag,
positional-arg handling (ffprobe `ProbeDuration`), stdin (`-i -`), the
`/proc/.../fd/N` rewrite + `--pass_fd`, and fail-closed behavior. Run:
`bash sandbox/test.sh`.

`sandbox/memfd-test.sh` (real Linux + nsjail) exercises the full memfd-output
jail round trip with a real ffmpeg, and doubles as a smoke test that lavfi /
non-file `-i` specifiers are not mistaken for input paths.

## Verification checklist

Run each real valkyrie operation under the wrapper and compare to an
unsandboxed run (same input, same golden output):

1. `ffprobe` duration + metadata probe (`ProbeDuration`, `ProbeText`).
2. Submit flow (`website/public/submit.go`) — uses `ProbeText`.
3. Streamer decode (`DecodeFile`/`DecodeFileGain`), all audio formats
   (mp3/flac/ogg/m4a).
4. Spectrum image (`Spectrum`).
5. Song download (`GET /v1/song?key=...&id=...` → `WriteMetadata`) — exercises
   the `pass_fd` memfd-output path for `.mp3` (and the ipod muxer for `.m4a`).
6. Cancel-test a probe mid-run (2s context) and confirm no leaked jails/
   scratch dirs.
7. Confirm a decode runs with the seccomp policy in place and that a
   deliberately network-syscalling child is killed (the policy is
   `DEFAULT ALLOW` + a KILL-list, so there is nothing to tune; `seccomp_log`
   is off by design — see the `.kafel`).

Also verify with `strace -f` (outside the jail) that the wrapper preserves
stdin/stdout/stderr wiring for a normal decode.

## Notes and limitations

- **Seccomp is defense-in-depth, not a boundary.** The `.kafel` is
  `DEFAULT ALLOW` plus a KILL-list of namespace/chroot-escape and privilege
  primitives (mount, pivot_root, chroot, setns, unshare, ptrace, bpf, keyctl,
  …) and network syscalls. It does not restrict file *paths* — the read-only
  mounts and tmpfs `/tmp` are what confine file access. Names are stable
  across amd64/aarch64; if your Kafel build rejects an unknown name, drop just
  that line. No `seccomp_log`/tuning needed.
- **Dynamic linking**: the jail bind-mounts the whole `/lib`, `/lib64`,
  `/usr/lib`, `/usr/lib64` read-only so the real binary's loader and codec libs
  resolve. If you want a tighter set, replace those with an explicit
  `ldd`-derived list (edit `_READONLY_DIRS` in `nsjail-wrapper.sh`).
- **`nsjail` on PATH**: the wrappers call `nsjail` (not a full path). If the
  service runs with a restricted PATH, make sure nsjail is reachable.
- **Real binary discovery**: `resolve_real` skips the sandbox directory and
  picks the next executable with the right name on PATH. If another wrapper
  for ffmpeg exists earlier in PATH (other than our own directory), it will
  be selected — keep our sandbox dir first, as documented.
- **The wrappers themselves are bash**; they add nothing to stdout/stderr in
  the success path, and `VALKYRIE_ALLOW_FALLBACK=1` is the only behavior
  switch (fail-closed by default).
- Kernel features needed: namespaces, `/proc` mounting, seccomp, and (for
  `memory_deny_write_execute` if enabled) kernel ≥ 6.3. Not all kernels allow
  unprivileged user namespaces; read nsjail's troubleshooting section.