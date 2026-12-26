# The `loly` command line

`loly` is a single multiplatform command for the **lolz v22c4b** raw stream
format (see `docs/PROJECT.md`). The modern CLI is modeled on the
pack-algorithm / c-ex family conventions (PJA/PZA's `doc/CLI.md` is the model):
clean subcommands, readable switches with `=` or a separate value (never
glued), strict validation, safe overwrite/atomic-write rules, JSON/stats, and
family exit codes. The original `lolz_x64.exe` / `cls-lolz_x64.exe` command
line is **not** reproduced by the modern parser; it is available through the
native legacy compatibility layer (`loly compat ...` and `argv[0]` aliases,
§ Legacy compatibility).

Status note (0.6.0): the **decoder** core is implemented (`loly_decode`,
`loly_inspect`, `loly_decode_stream`, `loly_inspect_stream` in `src/c/`), so
`x`, `t`, `info` and `list` work on lolz v22c4b streams; 0.3.0 added
folder/container handling (`.llyc` v1/v2), embedded OSREP v7 and optional
external SREP filters inside `.llyc`, live progress and decoder/encoder
tuning; 0.4.0 adds opt-in v3 container metadata, split volumes, stdin/stdout
streaming, OSREP v6 modes, the SREP shared-library driver, entry-selection
globs, stale staging cleanup and the public library/API (see
`docs/CONTAINER.md`, `docs/SREP.md`, `docs/API.md`, split/streaming sections
below). The **encoder** is a compressing encoder (`loly_encode` in
`src/c/`): type-0 o1/context chunks
with literals + LZ tokens (classes 1, 2, 3, 4..10, 12..15), cm context
mixing, decoder-identical forward model updates with backward rANS event
encoding, rANS-encoded chunk-header `H` stream, raw type-`0x3f` fallback with
full model/history rollback, multi-chunk blocks and `mtt0`/`mtt1` framing.
LZ token selection uses the exact pre-update price model with `greedy`,
`lazy` and receding-horizon `optimal` parsers (DP arrivals `-tt`, lookahead
`-oh/-os`, long-match jump `-fba/-fbb`) and an `auto` mode that encodes the
greedy and optimal complete streams and keeps the smaller one (skipping the
optimal parse when greedy falls back to raw for every chunk).
With `--detect=on` (the default) it automatically selects between type-0, o1
position contexts (12..15), raw graphic models (types 1..4 / states 5..8,
`gm` X/Y) and DXT1/3/5 models (types 5..7 / states 0..4, `dmX`/`dmY`) per
chunk, comparing candidate payloads conservatively against type-0/raw;
`--detect=off` disables special chunks.  Level presets and `--dict`,
`--block-size`, `--parser-paths`, `--lmode`, `--ldmf`, `--ldmf-min-len`,
`--ldmf-memory`, `--ldmf-parser`, `--oh`, `--os`, `--fba` and
`--fbb` are applied (see the mapping below and `src/c/README.md`).
The ldmf long-distance match finder is implemented for `mtt0` streams
(`--ldmf=on` emits the per-thread blob, long-distance match spans and
ldmf-aware token skipping; levels 3..5 enable it, levels 1..2 leave it off);
`mtt1` (`--lmode=1`) forces it off as the format requires.  `--threads=N`
(default: auto at levels 1-3, one stream at levels 4-5; 0 = auto) drives real workers/multi-stream framing: `mtt0` splits input into
`mt` independent per-thread streams (own models/ring/ldmf blob/H, round-major
records; effective cap 16 because the header `mt` field is 4 bits), `mtt1`
encodes independent blocks in a worker pool with inline `[V][H][L][data]`.
Auto resolves to `min(CPUs, 16, floor(len / 8 MiB))`, at least 1, so every
stream gets at least 8 MiB of input and inputs under 16 MiB stay
single-stream; explicit thread counts (1 or more) split even small inputs.
The size is that of the data being encoded: stdin is read whole first, and in
a container each file is encoded (and counted) on its own, after its filter.
Output is deterministic for fixed input/options/effective thread count.
Streams are readable by loly, the Python reference decoder and the original
decoder (validated by the encode harness). `a --split=SIZE` writes a stream or
container as contiguous `BASE.001`, `BASE.002`, ... parts (concatenating them
is byte-identical to the unsplit output) and `x`/`t`/`info`/`list` read
contiguous part sets automatically from their `.001` entry point (see Split
volumes below). `selftest` checks the FreePascal safety layer and passes. Codec modules (`src/c/`, `src/c/README.md`) fill in
behavior without changing this CLI. The legacy compatibility layer is
implemented natively in `src/fpc/loly_compat.pas` (`loly compat ...` and
`argv[0]` aliases) and calls the same C codec ABI directly (§ Legacy
compatibility).

## Build and run

```sh
make                 # release build -> build/loly (fpc + gcc + vendored MIT OSREP, no external libs)
make debug           # debug build -> build/loly (range/overflow checks stay on)
make check           # build and run cli_smoke.sh + container_smoke.sh + srep_smoke.sh + api_smoke.sh
make lib             # static C codec library -> build/lib-linux-x64/libloly.a (alias lib-linux-x64)
make examples        # build examples/loly_c_api_demo -> build/examples/loly_c_api_demo
make windows-x64     # Windows x64 cross build -> build/windows-x64/loly.exe
make clean           # remove build/ (including build/windows-x64) and stray compiler output
```

The public C library API, Pascal facade and examples are documented in
`docs/API.md` (`make lib` / `make lib-linux-x64`, plus the decoder-only
archive `make lib-linux-x64-decoder`).

The FreePascal layer owns argument parsing, paths, bounds, atomic output and
messages; C owns the codec hot paths behind the ABI in `src/c/loly_dec.h`.
Folders/containers (`.llyc`, v1-v4) are specified in `docs/CONTAINER.md`;
the embedded OSREP / external SREP dedup filter layer is specified in
`docs/SREP.md`.
Windows x64 uses the same CLI/safety layer with a Win32 implementation of
`loly_sys` (UTF-16 path conversion, `CreateFileW`/`WriteFile`/`FlushFileBuffers`/
`MoveFileExW` atomic publishing, console Ctrl-C/Break stop events) and the same
C codec behind a portable thread/mutex layer; see `docs/PLATFORMS.md` for build
requirements, verification and Windows limitations.  Redirected stdout/stderr
use LF on both platforms.

## Commands

```
loly a [options] FILE|DIR...   compress: FILE -> FILE.lly; DIR/filtered FILE -> .llyc container
loly x [options] FILE...       decompress: raw .lly/.loly/.lolz -> FILE; .llyc -> DIR (else .out)
loly t [options] FILE...       test: decode and verify (containers: every entry + filter), no output (large OSREP entries use a temporary, see SREP.md)
loly info FILE...              inspect each raw stream header or container summary
loly list FILE...              one-line raw stream summary or container entries
loly bench [options] FILE...   time encode and decode N runs (raw streams)
loly selftest                  internal checks of this build (including container/filter checks)
loly compat pack|unpack ...    legacy lolz_x64.exe / cls-lolz_*.exe grammar
loly --version, -V             version, codec core and build details
loly --help, -h                help text
```

- `info` and `list` are synonyms for the same inspection API (`loly_inspect`);
  they differ only in human-readable formatting.
- `x` and `t` also read ROLZ streams (header `rt=1`, written by `a --rolz`).
  Such a stream needs up to about 8 more bytes of memory per output byte, at most
  `256 * (rd+1) * 8 KiB` per stream (56 MiB per stream for `a --rolz`, 64 MiB
  with the original's `rd` of 31).  `rt=2` and `lm` streams are rejected.
- `selftest` takes no input files and no `--json`; it checks size parsing,
  output naming, JSON escaping, temporary-name validation and atomic
  create/commit/no-clobber/force/abort behavior in a private temp directory.
  It also reports the linked codec core/capabilities (and skips codec checks
  only if a build reports capabilities 0).
- No arguments prints the help text to stdout and exits 2 (family usage
  error). `--help`/`-h` and `--version`/`-V` exit 0.
- `a` accepts existing regular files and directories; regular files become raw
  streams (or single-entry containers when a dedup filter or entry selection
  is applied) and directories become `.llyc` containers. `x`, `t`, `info` and
  `list` take regular files (raw streams or containers, detected by content
  magic, not by extension). Special files as inputs are file errors (exit 1);
  symlinks and special files inside a directory being added are skipped with a
  warning. The path `-` means stdin, and `-o -` writes a raw stream to stdout
  (see "Streaming stdin and stdout (pipes)" below).

## Names and outputs

- **Compress (`a`)**: a regular `NAME` -> `NAME.lly` in the input's directory
  (the base name is kept and the directory comes from the input path unless
  `-o`/`--output-dir` says otherwise). `.lly` is loly's own default extension;
  the encoder emits a v22c4b raw stream.
  - a directory `DIR` -> `DIR.llyc` (a v2 container with relative paths and
    empty directories, byte-identical default; `--metadata=basic|full` emits
    a v3 container with the selected metadata policy), including with
    `--include`/`--exclude` entry selection;
  - with `--osrep` or `--srep`, a regular `NAME` -> `NAME.llyc` single-entry
    container with the filter applied (unfiltered regular files stay raw
    `.lly`); `--include`/`--exclude` apply to that single entry name. Entry
    selection on an unfiltered regular file is a usage error (exit 2) with no
    output.
- **Decompress (`x`)**: for raw streams strips a case-insensitive `.lly`,
  `.loly` or `.lolz` suffix from the base name -> `NAME` (only when the
  basename is longer than the suffix; `.lolz` remains accepted for original
  lolz streams and `.loly` as an alias); any other suffix gets `.out` appended
  (`thing.bin` -> `thing.bin.out`). For a container, strips `.llyc` -> `NAME`
  directory (or `-o DIR`/`--output-dir=DIR`), extracting entries into a
  staging directory and publishing it atomically after all entry streams,
  sizes and SHA-256 values verify; an existing destination is refused unless
  `-f` (regular-file destination is replaced; existing directory is merged
  with conflict/type preflight), and symlink entries are never followed.
- **Detection is by content, not extension**: `.llyc` magic is checked first;
  renaming a container still lets `x`/`t`/`info`/`list` process it and renaming
  a raw stream to `.llyc` still decodes as a raw stream.

### Split volumes (`--split=SIZE`)

- **Creation (`a` only)**: `--split=SIZE` (strict size parser; binary K/M/G
  suffixes, range **1 KiB..1 TiB**, invalid/missing/`0`/out-of-range/option on
  another command is usage error exit 2) applies to raw `.lly` output,
  `.llyc` containers (folders and filtered single-file containers), `-o` and
  `--output-dir` alike. Stdin input `-` with a regular output base is
  supported (stdin is spooled first, then encoded and split); `--split` with
  `-o -`/stdout is a usage error (exit 2), because a split part set cannot be
  a binary stdout stream. Instead of a single file `base`, `a` writes contiguous
  parts `base.001`, `base.002`, ..., each exactly `SIZE` bytes except the
  last. Suffixes are zero-padded to at least three digits (`001`..`999`, then
  `1000`, `1001`, ...) so lexicographic and numeric order agree; a set is
  capped at **100000 parts**. No base file is created. Concatenating the parts
  in numeric order yields bytes identical to the unsplit output: still one
  valid v22c4b stream (original-decoder compatible) or one valid `.llyc`
  container (same format/version/filters, no format change). A zero-byte raw
  stream still emits its stream bytes in `.001`; an empty container still
  produces one `.001` part; an output of exactly `k*SIZE` bytes produces
  exactly `k` parts (no empty trailing part). For a split run the reported
  output path names the first part (`base.001`, plus `(split: N parts)`).
- **Atomic/staged writing**: parts are encoded into a private
  `.loly-tmp-<pid>-<seq>` staging directory in the output directory; each part
  is written through the normal atomic temp path, `fsync`ed (unless
  `--no-sync`), closed and kept staged, and the concatenated staged set is
  verified (unless `--no-verify`) before anything is published. Only then are
  all parts published to `base.001..base.N`; on any encoding/verification
  error, abort or signal stop the staging tree and its temp files are removed
  and no part is published. Cancellation is checked between parts and before
  publishing. `--dry-run`/`-n` performs the same validation/naming/existing
  output checks and encodes without creating staging files or parts; JSON
  reports `split_size` and `split_parts` (also on successful non-dry `a`).
  Progress output can show `output N parts` and the human line shows
  `(split: N parts)`.
- **No clobber / stale part policy**: if any matching part for the exact
  output base already exists, `a` without `-f` fails before codec work with
  `output already exists (use -f to replace): PART`; existing parts are left
  untouched. With `-f`, target parts are replaced and **stale higher-numbered
  parts from a previous longer split are removed only when they match the exact
  output base + canonical numeric part suffix and are regular files**
  (lstat no-follow; unrelated files and symlinks matching the pattern are
  never removed or followed). A matching noncanonical numeric name (e.g.
  `base.0002`) or non-regular target part is refused with a clear error.
  Outputs are still refused if they would overwrite an input file or an input
  part of a split set.
- **Reading (`x`, `t`, `info`, `list`)**: given a path whose basename ends in
  `.NNN` (numeric part suffix after the last dot, with a non-empty base):
  - **`.001` is the entry point** and is always treated as a split set, even
    with a single part or an unrelated `.001` file (content magic still decides
    raw stream vs container; a lone `.001` raw stream decodes normally).
    Contiguous `base.001`, `base.002`, ... siblings are discovered and read
    without creating a concatenated file in memory: container header/manifest/
    entry reads seek across parts, and raw decode/`t`/`info`/`list` stream
    sequentially across parts (only the codec's normal per-stream buffers, the
    container manifest and the data of filtered entries are held). Output naming strips the part
    suffix first, then applies the normal rule (`foo.lly.001` -> `foo`,
    `foo.llyc.001` -> `foo`, `foo.bin.001` -> `foo.bin.out`); extraction output
    itself is normal (never split).
  - Every part must be a regular file (no symlinks/reparse points/special
    files) of the same base; a missing part in the middle is a clean error
    naming it (`missing split part "...002"`); duplicate/ambiguous numeric
    names (e.g. both `.002` and `.0002`) and noncanonical numeric suffixes are
    rejected (`ambiguous or invalid split part name`). `.002`+ given directly
    is rejected with a message pointing to `base.001` (`part 2 of a split set;
    give the first part "...001" instead`); `.000`/`.01`/noncanonical direct
    inputs are rejected as invalid names. A path not ending in a numeric
    suffix is an ordinary single file (siblings are ignored). Missing `.001`
    is a file error; gaps are detected from the directory even when higher
    parts exist.
  - Split reading works on raw streams (v22c4b, `mtt0`/`mtt1`, ldmf), `.llyc`
    v1/v2 containers and OSREP/SREP-filtered containers; container `x`
    extraction, entry streams, SHA-256/manifest verification and filter
    pipelines cross part boundaries transparently. SHA-256/CRC/progress and
    JSON keys are otherwise unchanged; split input success adds
    `"parts": N` in JSON and `parts: N` in human `info`/`list` (and
    `(input: N parts)` on `x`/`t` lines). Decoder-only builds support reading
    split raw streams and containers (`--split` creation remains `a`-only).
    `compat` legacy commands do not read split sets.
- **`-o PATH` / `--output=PATH`**: with one input, `PATH` is the exact output
  file unless it is an existing directory or ends in `/`, in which case the
  default base name is placed inside it. With several inputs, `PATH` must name
  a directory (existing or ending in `/`), otherwise it is a usage error (2).
- **`--output-dir=DIR` / `--output-dir DIR`**: always a directory; default
  base names are placed inside. `-o`/`--output` and `--output-dir` are
  exclusive.
- Never overwrite:
  - Without `-f`/`--force`, an existing output is refused with a file error
    before any codec work (`output already exists (use -f to replace)`).
  - With `-f`, an existing regular file or symlink entry is replaced; an
    existing directory or other special file is refused.
  - An output that resolves to the same path or same file (device/inode) as
    any input of this run is refused even with `-f`.
  - Two inputs that would produce the same output in one run are refused for
    the second input (file error naming it).
- Multiple inputs are processed in argument order. `--` ends option parsing;
  every later token is an input file (including names starting with `-`).

## Streaming stdin and stdout (pipes)

The modern CLI supports raw v22c4b streams end-to-end through pipes:

```sh
loly a --level=1 - -o - < input.bin > stream.lly   # stdin raw -> stdout stream
loly x - -o - < stream.lly > output.bin            # stdin stream -> stdout bytes
loly t - < stream.lly                              # verify stdin stream
loly info - < stream.lly                           # inspect stdin stream
loly list --json - < stream.lly                    # JSON is stdout text here
cat input.bin | loly a - -o out.lly                # stdin -> named output file
loly x stream.lly -o - > output.bin                # named input -> stdout bytes
```

Policy (strict, validated in `ParseArgs`; violations are usage errors, exit 2):

- **Input `-` means stdin** for every input-taking command (`a`, `x`, `t`,
  `info`, `list`, `bench`). It can appear at most once and cannot be mixed with
  file inputs (`loly a - file` / `loly t - -` -> exit 2). Input `-` is always
  stdin, even after `--`; use `./-` for a file literally named `-`. Optional
  stream content (container magic) is still detected by content, not name.
- **Stdin is spooled to a private temporary** `.loly-tmp-<pid>-<seq>` in the
  system temporary directory (`TMPDIR` on Unix, `TEMP`/`TMP` on Windows) using
  the same registered atomic-temp machinery as other outputs. This makes all
  input modes seekable/repeatable (container magic checks, round-trip
  verification, `bench` reopens, `x`/`t`/`info`/`list` containers) without
  changing the C codec ABI. The spool is removed on success, every error path,
  and SIGHUP/SIGINT/SIGTERM (`128+sig`, 130/143/129); `SIGKILL` can leave a
  stale `.loly-tmp-*` removable with `--clean-temps`. `--clean-temps` also
  sweeps the system temporary directory when stdin or stdout is used (only
  stale dead-pid, old-enough, owned entries; never the current run's spool).
- **Output for stdin inputs (`a`, `x`) must be explicit**: `-o PATH`,
  `-o -`, or `--output-dir=DIR`/`--output-dir DIR` is required (no derived
  name from stdin); `loly a -` or `loly x -` alone is exit 2. When a directory
  or `--output-dir` asks for a base name, stdin uses `stdin.lly` (`a`),
  `stdin.out` (`x` raw) and `stdin` (`x` container). Regular file outputs keep
  all no-clobber/atomic rules (existing output refused unless `-f`, output ==
  input refused, no temp left).
- **`-o -` (`--output=-`) writes the raw stream to stdout** for `a` and `x`.
  It requires a single input (mixing files, multiple inputs and stdin mixing
  are exit 2). `--output-dir=-` is a usage error ("use -o - for stdout").
  Stdout has no no-clobber concept; use a file path/`./-` for a real file named
  `-`. `-o`/`--output` remains invalid for `t`/`info`/`list`/`bench`.
- **Stdout is reserved for binary stream bytes** when `-o -` is active:
  - `--json` cannot be combined with `-o -`: usage error exit 2 (for both `a`
    and `x`, including dry-run). `info`/`list` do not accept `-o` at all, so
    `info -o -`/`list -o -` is exit 2; `info --json -`/`list --json -` read
    stdin and write text JSON to stdout normally.
  - Human per-file lines, the summary line, warnings/errors and `--stats` go
    to **stderr** (progress is always stderr); `-q` suppresses the non-error
    human lines as usual. Stdout contains only the raw stream bytes.
  - `a -o -` (raw input only): encoding goes to a registered temporary spool
    in the system temporary directory, the normal round-trip verification
    decodes that spool and compares it with the input (`--no-verify` skips
    verification; `-n` dry-run skips the spool entirely), and only a verified
    stream is copied to stdout. Encode or verification failures/cancellation
    leave stdout empty and remove the spool. An I/O error during the final
    stdout copy may leave a partial stream on stdout and exits nonzero.
  - `x -o -` (raw stream only): decoding streams directly to stdout through
    the codec sink (no output temp, bounded memory, `--max-output` enforced).
    Late corruption/truncation errors, `--max-output`, stdout write failure
    or cancellation can therefore leave a **partial decoded prefix on
    stdout**; stdout is not atomic and exit status is nonzero. `-n` dry-run
    runs test-only validation and leaves stdout empty.
  - Broken pipe/write errors are reported on stderr and exit nonzero.
- **Containers and filters with streams**:
  - Container **input** from stdin is supported via the spool for `t -`,
    `info -`, `list -`, and `x - -o DIR`/`--output-dir DIR` (for example
    `loly x - -o extracted < archive.llyc`); `x` extraction still requires a
    directory destination and is never written to stdout.
  - `a` from stdin is raw-only: `--osrep`, `--srep`, `--include`,
    `--exclude`, and `--metadata=basic|full` with input `-` are usage errors
    (exit 2; `--metadata=none`/`--no-metadata` keep the default raw output).
    V3 container input from stdin (for example
    `loly x - -o DIR < v3.llyc`, `loly t - < v3.llyc`, `loly list - < v3.llyc`)
    uses the same stdin spool and preserves the stored metadata policy.
  - Container **output** to stdout is rejected with exit 2: `a -o -` with a
    filter/entry selection or a directory input (`loly a --osrep f -o -`),
    and `x -o -` when the input is a `.llyc` container (detected by content
    magic for named files or the stdin spool; message: `container extraction
    cannot be written to stdout (-o -)`). `--split=SIZE` output with `-o -`
    is also a usage error (exit 2; see "Split volumes"). Raw unfiltered
    streams remain the only `-o -` path.
- **Dry-run / clean-temps / signals**: `-n` still validates options/inputs,
  reads and spools stdin for `-` (when the command needs it), does no codec
  output/spool and creates no output; `--clean-temps` runs before work and
  includes the system temp dir for stdin/stdout runs; signal handlers cancel
  the codec/spool loops and remove every registered temporary before exiting.
- **Split volumes and pipes**: `--split=SIZE` (`a` only) is a usage error
  (exit 2) with `-o -`/stdout, since a binary split part set cannot be
  written to stdout. Stdin input `-` is supported with `--split` when the
  output is a regular base (`a --split=SIZE - -o PATH` or
  `--output-dir=DIR`): stdin is spooled first and then encoded/split like a
  named input (`stdin.lly` base under `--output-dir`). Split input sets are
  auto-detected for named paths (stdin is a single spooled file), and
  `x -o -` on a split raw input streams decoded bytes to stdout with the
  same partial-prefix caveat.
- **Windows**: binary pipes use the Win32 stdin/stdout handles directly
  (`ReadFile`/`WriteFile`) for stdin reads and stdout writes, bypassing CRT
  text-mode CRLF translation, so binary streams are byte-identical; stdout
  human text is routed to stderr in `-o -` mode as on Linux.

## Switches

Short forms are exact aliases of the long options: `-1`..`-5` (level), `-d` (dict),
`-b` (block size), `-s` (split), `-m` (metadata), `-i` (include), `-x` (exclude)
and `-D` (output dir). Values are a separate argument (`-d 64M`, not `-d64M`).
They do not apply to `loly compat`, which has its own grammar.

All long value options accept both `--opt=VALUE` and `--opt VALUE`. Glued
short spellings such as `-th4` or `-oFILE` are usage errors with a hint; old
original spellings (`-d64m`, `-mtt0:...`, ...) are **not** accepted by the
modern CLI (they belong to the legacy compatibility layer).

| switch | commands | meaning |
|---|---|---|
| `-o PATH`, `--output=PATH` | a, x | output path (one input) or directory; `-o -` writes a raw stream to stdout (see streaming section) |
| `-D DIR`, `--output-dir=DIR` | a, x | output directory (not `-`) |
| `-` | a, x, t, info, list, bench | input path meaning stdin (spooled; no mixing with files; single occurrence) |
| `-f`, `--force` | a, x | replace an existing output (see rules above) |
| `-th N`, `--threads=N` | a, x, t, bench | worker threads: 0 (auto) or 1..256. Default for `a`: **auto** at levels 1-3, **one stream** at levels 4-5 (it was 1 at every level in 0.5.x); default for decoding (`x`, `t`, the verification of `a`, `bench`): **auto** (it was 1 up to 0.8.2). See [Threads when decoding](#threads-when-decoding) |
| `--max-output=SIZE` | x, t | cap decoded output; binary K/M/G suffix (`0` = no limit); checked by the decoder both against declared sizes and bytes emitted. Without it, `x` is limited by the destination's free space and `t`/stdout are unlimited (see Decoder options) |
| `--no-verify` | a | skip decoding the encoded temp stream and byte-comparing it with the input before publishing |
| `--no-sync` | a, x | skip `fsync` of the temporary and the destination directory before/after publishing (faster, less durable) |
| `--clean-temps` | a, x | before work, delete stale loly temporaries in directories this run writes to (see below) |
| `-s SIZE`, `--split=SIZE` | a | write split parts `BASE.001`, `BASE.002`, ... of `SIZE` bytes (1K..1T; max 100000 parts); concatenation is one valid stream/container; `x`/`t`/`info`/`list` auto-read contiguous parts from `.001` (see Split volumes) |
| `-n`, `--dry-run` | a, x | run validation and the codec without creating a temp or publishing anything; for `a` the round-trip verification is also skipped because nothing is stored; for `x` the decoder runs in test-only mode (validates and obeys `--max-output`) |
| `-q`, `--quiet` | all | suppress non-error human output (per-file lines, stats, progress, summary, selftest notes); errors (`ERROR:` on stderr) are still printed; `--json` still emits JSON |
| `--progress=MODE` | a, x, t, bench | live progress on stderr: `auto` (default: only when stderr is a TTY), `always`, `never`; strict values, anything else is a usage error (2) |
| `--no-progress` | a, x, t, bench | alias for `--progress=never` |
| `--no-color` | all | no color on a terminal; a non-empty `NO_COLOR` environment variable does the same (see Terminal layout) |
| `--stats` | a, x, t | per-file timing line and `"stats"` object (see JSON) |
| `--json` | a, x, t, info, list, bench | one JSON object per input file, then one summary object; errors still also go to stderr |
| `-r N`, `--runs=N` | bench | measured runs per file, 1..1000 (default 3); the best encode and decode times are reported |
| `--` | all | everything after it is an input file |
| `--osrep[=PARAMS]`, `--osrep:PARAMS` | a | embedded OSREP 1.3.1 filter for container entries; `mode=m6` default (v7/`-m6`, canonical `minlen=512,align=16,block=8M,digest=off`) or `mode=m0..m5`/`mx` (v6); PARAMS is comma `key=value`: m6 `minlen`/`l`, `align`/`a`, `block`/`blocksize`/`b`, `digest`/`hash`; v6 adds `stride`, `chain`, `threads`, `seed`, `dup` (see `docs/SREP.md`); mutually exclusive with `--srep` |
| `--srep[=PARAMS]`, `--srep:PARAMS` | a | external SREP driver filter for container entries; PARAMS is whitespace-separated SREP switches from an allowlist (default `-m3`); needs the driver at run time (3.94+ recommended; 3.93a warns) and at decode time; the driver may be an executable or a shared library |
| `--srep-path=PATH` | a, x, t | explicit SREP executable or shared library (`.so`/`.so.*`/`.dylib`/`.dll`, e.g. `libsrep.so`/`srep.dll`; exports `srep_run`/`srep_version`); else libraries then executables next to loly, then in `PATH`; relative paths become absolute; invalid/missing path is an error |
| `--solid[=SIZE]` | a | solid `.llyc` (version 4): files share one stream per block of at most `SIZE` original bytes (default 64M; 64K..1G; a larger file gets its own block). Needs a directory or filtered file input. One thread unless `-th` is given. Not readable by loly 0.7.0 and older (see `docs/CONTAINER.md`) |
| `-i GLOB`, `--include=GLOB` | a, x | repeatable container entry selection (on `x`: extract only these): keep only regular files matching at least one include glob; ancestor directories of included files and directories whose own path matches are kept |
| `-x GLOB`, `--exclude=GLOB` | a, x | repeatable container entry selection: drop matching entries silently; a matching directory prunes its whole subtree; excludes win over includes |
| `-m MODE`, `--metadata=MODE` | a, x (only `none` on x) | container metadata policy: `none` default (v2, current behavior), `basic` (v3: mtime seconds+ns + rwx mode bits), `full` (v3: basic + POSIX uid/gid, hardlink identity, safe relative symlinks, `user.*` xattrs where supported); on `x` only `none` is accepted (suppress restoring metadata) |
| `--no-metadata` | a, x | alias for `--metadata=none`: default v2 creation on `a`; on `x` suppress restoring stored modes/mtimes/owner/xattrs while still materializing entries |

Entry-selection globs are case-sensitive and match the full normalized relative
path with `/` separators (no leading `/`): `*` matches any sequence of
characters including `/`, `?` matches one character (UTF-8 aware), and every
other byte is literal (no character classes or escapes). `--include=GLOB` /
`--exclude=GLOB` require a non-empty pattern, are valid only for `a` and `x`
(usage error exit 2 on other commands; on `x` with a raw stream, exit 1), and append within their own list; multiple
includes are OR-ed, multiple excludes are OR-ed, and an exclude always wins
over an include. They are only meaningful for containers: an unfiltered
regular-file input (which would otherwise become a raw `.lly`) is rejected as
a usage error (exit 2) with no output; directories and filtered regular-file
inputs (single-entry containers) apply selection to entry relative paths.

Validation is strict: unknown commands/options, a value out of range, a
missing value, an option used with the wrong command, or a malformed size is
a usage error (exit 2), never silently ignored. Duplicate options use the
last value, except `--fba` and `--fbb` which clear each other (legacy
behavior; last one wins), and repeatable `--include`/`--exclude` which append.

Metadata policy validation follows the same rules: `--metadata` accepts only
`none`, `basic` or `full` (anything else exits 2); it is valid for `a` and `x`
only; on `x` only `none` is accepted (`--metadata=basic|full` exits 2, use
`--no-metadata`/`--metadata=none` to suppress metadata application); any
metadata option on `t`, `list`, `info`, `bench` or `selftest` exits 2;
`--metadata=basic|full` with an unfiltered regular-file input (which would be
a raw `.lly`) exits 2 with no output (directories and filtered single-entry
containers are accepted); `--metadata=basic|full` with stdin input `-` is a
usage error (exit 2); default `a` without metadata options remains
byte-compatible v2. `--no-metadata` is accepted as an alias for
`--metadata=none` on both `a` and `x`. Metadata composes with `--split=SIZE`,
`--include`/`--exclude`, filters, `-n` dry-run and `--json` on creation, and
with split container part sets on `x`/`t`/`info`/`list` (including
decoder-only builds).

### Folders, containers and dedup filters

- `loly a DIR` creates a **`.llyc` v2 container** by default: every regular
  file entry is an independent complete v22c4b stream; a manifest stores
  normalized relative UTF-8 paths, original sizes, stored offsets/sizes, a
  SHA-256 per original file, a manifest SHA-256, and per-container/per-entry
  filter metadata (`none`, `osrep` or `srep`, canonical params, version).
  Empty directories are preserved. Version 1 containers (no filters) remain
  readable, testable and extractable; new writers write version 2 unless
  `--metadata=basic|full` selects **version 3** (see below). The full binary
  layout, bounds and malformed-input rules are in `docs/CONTAINER.md`; filter
  details are in `docs/SREP.md`.
- **Metadata policy (v3, opt-in):** `--metadata=basic` stores mtime
  (seconds+nanoseconds) and rwx permission bits (dirs additionally sticky;
  setuid/setgid stripped) for files and directories, including empty
  directories; `--metadata=full` adds numeric POSIX uid/gid, hardlink identity
  (one data stream + hardlink entries with per-path size/SHA-256 verification),
  validated relative symlink entries and `user.*` xattrs where supported.
  Linux/Unix `full` records all six categories; Windows `full` stores mtime
  (100ns), read-only-mode and NTFS hardlink identity, ignores owner/xattrs and
  skips symlink entries with a warning. On creation unsafe/absolute symlink
  targets and special files are skipped with `WARNING:`; on read unsafe
  symlink targets, malformed metadata and invalid hardlink groups are rejected
  as malformed container errors. Extraction applies metadata after content
  verification, directory modes/mtimes deepest-first, owner/xattr best-effort,
  creates symlinks only from validated targets (skipping with a warning on
  unsupported hosts), and refuses merge symlink targets traversing existing
  destination symlinks. `x --no-metadata` / `x --metadata=none` suppresses
  applying stored metadata while still materializing entries (files/hardlink
  links/safe symlinks). `list`/`info`/JSON expose `container_version: 3`,
  `metadata_policy`, `metadata_features` and per-entry metadata summaries.
- Safe paths on creation and extraction reject absolute paths, `..`, backslash
  and colon separators/names, control/NUL characters, empty components,
  duplicate or case-colliding paths, file/directory ancestor conflicts and
  overlapping streams. On creation nothing is left out without a message: a
  file or directory inside the input that cannot be examined, read or stored
  under its name (permissions, a path longer than the system allows, a
  backslash or colon in a name) is an error naming it and no archive is
  written; `--exclude` it to go on without it. A file whose content does not
  match its reported size (as in `/proc`) is such an error. On Windows only
  name-surrogate reparse points (symlinks, junctions and the like) are links
(under Wine every reparse point is treated as one);
  others (OneDrive and other cloud files, deduplicated files) are ordinary
  files and directories, so reading them may download their content. With the default policy and `basic`, symlinks and special
  files inside a directory are skipped with `WARNING:` and counted in warnings;
  special files are always skipped. Version 3 `full` stores safe relative
  symlinks (targets lexically resolving inside the root) and cannot be used to
  escape the extraction root.
- **Filters** are opt-in and only valid in containers: raw `.lly`/`.loly`/
  `.lolz` files never contain a filter. `--osrep` uses embedded MIT OSREP
  1.3.1 (mode `m6`/v7 default, v6 modes `m0..m5`/`mx`, in-process, works in
  full and decoder-only builds, no external binary); `--srep` runs an external
  SREP executable or loads `libsrep.so`/`srep.dll` in-process with isolated
  temp files, parameter allowlist, version probe/version symbol and
  cancellation/cleanup (an in-process library call cannot be interrupted
  mid-call). `loly a --osrep[=PARAMS]` / `--srep[=PARAMS]` on a regular file
  produces a single-entry `.llyc`; on a directory every file entry uses the
  filter. `loly x`/`t` decode the v22c4b stream, run the inverse filter and
  verify the original size and SHA-256 before publishing; a missing/failing
  driver is a clean error (exit 1) with no automatic fallback; decoding a
  SREP container needs the SREP driver. `list`/`info` and JSON expose filter
  metadata (including the v6 `mode=...` canonical params and stored version).
- **Entry selection** (`a` only): `--include=GLOB` and `--exclude=GLOB`
  (repeatable) filter what a container stores. Excluded files/directories are
  dropped silently (no warning count) and an excluded directory prunes its
  subtree; excluded symlinks/special files are also silent, while non-excluded
  symlinks/special files keep their usual warning. With an include list only
  matching regular files are stored; a directory is kept when it is an
  ancestor of at least one included file or its own path matches an include
  pattern (so an empty directory matching a pattern is preserved). Include
  patterns match the full relative path, so `*.log` also matches nested paths.
  If selection removes everything, a valid empty container (0 entries) is
  written. Symlinks and special files are never matched as included files.
- Containers support `-o`/`--output-dir`, `-f`, `-n/--dry-run`, `--json`,
  `--stats`, `-q`, `--max-output` (on `x`/`t`, limits original bytes),
  `--threads`, encoder options, `--include`/`--exclude` entry selection,
  `--metadata=none|basic|full` metadata policy (and `--no-metadata`) and
  `--clean-temps` (stale temp files and stale `.loly-tmp-<pid>-<seq>`
  staging directories) and `--split=SIZE` (split `.llyc` volumes, see Split
  volumes) and `--solid[=SIZE]` (files share a stream, off by default; `x`
  and `t` read solid containers without any option). Progress includes
  container `read+hash`, OSREP encoder passes
  (`pass p/3` for m6: filter/matches/blocks; `pass p/1` for v6 modes),
  `unfilter osrep` and `sha256` verification; an external SREP executable
  exposes no internal progress (static stage line refreshed while waiting)
  and an in-process library call shows the static line; Ctrl+C is polled
  during read/hash and at OSREP safe points.

### Decoder options (x, t)

- `--max-output=SIZE`: sizes use strict decimal digits with optional binary
  suffix `K`, `M` or `G` (case-insensitive; 1024-based), no signs, spaces,
  fractions or extra suffixes; overflow is rejected. 0 means no limit. `x`
  and `t` apply it to the decoder; `x` never writes beyond the cap.
- Default when `--max-output` is not given:
  - `x` to a file or directory (including `-n`): the space available to the
    user on the filesystem of the destination's parent directory (the nearest
    existing ancestor if it does not exist yet), queried before each input,
    so it shrinks as earlier inputs are written. With `-f` the old output is
    replaced only at the end, so the new one must fit beside it.
  - `t`, `x -o -`, and `x -n -o -`: unlimited.
  - If the free space cannot be queried (or the filesystem reports no size),
    `x` falls back to 256 MiB and says so.
- A container is refused before anything is written when its declared sizes
  exceed the limit. The free-space limit counts file contents only, because
  hardlinks normally take no space; an explicit `--max-output` counts every
  path. On a filesystem without hardlinks (FAT32) the copies may then fill the
  disk, which fails as a write error and is cleaned up. A raw stream has no declared total: decoding stops when it reaches
  the limit and the temporary output is removed.
- `--max-output=0` skips the check (useful on filesystems that compress or
  deduplicate); a really full disk then fails as a write error. Filesystem
  overhead and SREP temporary files (in the system temporary directory) are
  not part of the limit.

### Encoder options (a)

Sizes are parsed as above. Ranges are validated by the CLI (exit 2) and
again by the C codec core:

| option | legacy lolz equivalent | range / values | preset default (level 3) |
|---|---|---|---|
| `-1 .. -5`, `--level=N` | (new preset concept) | 1..5; default 3 | 3 |
| `-d SIZE`, `--dict=SIZE` | `-d<MB>` | 16M..2032M | 64M |
| `-b SIZE`, `--block-size=SIZE` | `-mtb<MB>` | 2M..512M (mtt0 also capped at dict/2) | 32M |
| `--lmode=0\|1` | `-mtt<0/1>` | 0 = interleaved blocks, 1 = independent blocks | 0 |
| `--parser-paths=N` | `-tt<N>` | 1..256 | 4 (level preset) |
| `--ldmf=on\|off` | `-ldmf<0/1>` | `on`/`off` (also `1`/`0`) | on |
| `--ldmf-min-len=N` | `-ldl<N>` | 5..12 | 8 |
| `--ldmf-memory=N` | `-ldc<N>` | 0..9 | 1 |
| `--ldmf-parser=N` | `-lde<N>` | 0..2 | 0 |
| `--detect=on\|off` | `-dt<0/1>` | `on`/`off` (also `1`/`0`) | on |
| `--oh=N` | `-oh<N>` | 8..14 | 12 |
| `--os=N` | `-os<N>` | 0..oh (effective oh; default 12), must not exceed `--oh` | 8 |
| `--fba=N` | `-fba<N>` | 0..4096; clears `--fbb` | 256 |
| `--fbb=N` | `-fbb<N>` | 0..4096; clears `--fba` | 0 |
| `--rolz` | `-rt1` | flag, no value | off |

### `--rolz`

Lets the encoder use a second match type (ROLZ, match class 11): a match named
by its age among the recent positions that followed the same byte, instead of
by its distance.  The stream declares `rt=1`.  Off by default, and without it
the output is exactly what it would be if the option did not exist.

Measured on copies of real files (default threads; size with `--rolz` against
size without it, and encode CPU time as a multiple of the time without it):

| files | L1 | L2 | L3 | L5 |
|---|---|---|---|---|
| text, 36 files, 33 MiB | -2.0 % (1.3x) | -1.4 % (1.2x) | -2.3 % (1.8x) | -2.2 % (2.0x) |
| logs/SQL/CSV, 4 files, 12 MiB | -3.9 % (1.4x) | -2.7 % (1.2x) | -7.2 % (3.1x) | -7.3 % (3.1x) |
| one 45 MiB text concatenation | -2.2 % | -1.4 % | -2.7 % (2.0x) | |
| executables, 14 files, 16 MiB | -0.9 % (1.5x) | -0.4 % (1.4x) | -0.1 % (1.5x) | 0.0 % (1.5x) |
| mixed, 12 files, 14 MiB | -0.8 % (1.4x) | -0.5 % (1.2x) | -0.5 % (1.3x) | -0.4 % (1.3x) |

Level 4 was not measured.  On very repetitive files levels 3 and 5 can take up
to about 5 times as long with `--rolz`.

- The gain comes from text, logs and similar data.  On executables and mixed
  binary data it is well under 1 %, and a few files come out slightly larger.
- It works at every level, with any thread count, block layout, ldmf setting,
  single files and containers.  `info`, `list` and the container manifest do not
  record it.
- Decoding needs more time, and up to 56 MiB of extra memory per stream (never
  more than about 8 bytes per output byte).
- The original lolz unpacker (`cls-lolz`) reads these streams.  The original
  packer accepts `-rt1` but never writes a ROLZ token.
- loly 0.6.0 and older reject such streams (`invalid stream header`).

Preset levels (`--level=N`; encoder parameter fields left unset use the
preset value, then explicit options override it):

| level | dict | block-size | chunk preset | parser | chain | parser-paths | ldmf | ldmf-parser | extra candidates (0.5.0, detect on) |
|---:|---|---|---|---|---:|---:|---|---|---|
| 1 | 16M | 16M | 256K | greedy | 16 | 1 | off | 0 | none |
| 2 | 32M | 32M | 512K | lazy | 32 | 2 | off | 0 | none |
| 3 (default) | 64M | 32M | 2M | auto | 64 | 4 | on | 0 | none (class 0 in optimal parse; the model-context pass is levels 4-5 only) |
| 4 | 256M | 64M | 2M | auto | 128 | 8 | on | 1 | class 0, segmented |
| 5 | 1024M | 128M | 2M | auto | 192 | 16 | on | 2 | class 0, segmented |

Other encoder parameters take the original defaults (lmode 0, ldmf-min-len
8, ldmf-memory 1, detect on, oh 12, os 8, fba 256, fbb 0) unless given.
`--threads` is the common switch. Without it `loly a` uses auto streams at
levels 1-3 and one stream at levels 4-5. With one stream (the default at 4-5,
or a level 3-5 input under 16 MiB) the complete-stream candidate passes
of the `auto` parser run on separate CPUs; the output is the same as with
`--threads=1`, which keeps the encoder strictly on one CPU. `loly compat`
keeps its default of 1. With `--osrep` the same switch sets the OSREP
encoder's threads (without it: one per CPU up to 8, at any level; the output
does not depend on it; see [SREP.md](SREP.md)).

### Threads when decoding

A stream made with several threads holds that many independent streams
(`info` shows `threads`), and `x`, `t`, the verification of `a`, `bench` and
`compat unpack` decode them on one thread each.

- `--threads=N` lets at most `N` of them decode at the same time, never more
  than one per CPU; the calling thread also works (it reads, writes and hashes).
  Without `--threads`, or with 0: one per CPU.
- `--threads=1` decodes on the calling thread alone, as 0.8.2 and older did.
- Only files with two or more streams gain (at most 16). One-stream files do
  not: levels 4-5 without `-th`, most `--solid` blocks, inputs under 16 MiB,
  `compat pack` without `-mt`, `--lmode=1` streams, and containers of many
  small files (each entry is decoded by itself, one after the other).
- The slowest stream sets the time, so 8 streams give less than 8 times the
  speed. A container's SHA-256 check still runs on one thread.
- The verification is a small part of the time of `a`, so it gains little.
- Output, error messages and exit codes are those of `--threads=1`. After an
  error, what `-o -` had already written to stdout may differ in length.
- Memory on top of what one thread uses: output buffers of up to one block per
  stream, never more in total than RAM/8 or 512 MiB (256 MiB on 32-bit builds,
  32 MiB there when the streams already need much address space), and for split
  volumes up to 1/8 of that in copies of records read ahead, plus one record.
  Smaller buffers only mean less speed. If memory runs out, try `--threads=1`.
- Under a memory limit (`ulimit -v` or `-d`, not Windows) the calling thread
  decodes alone, also with `--threads=N`, unless the limit leaves room for the
  worst case: per stream its dictionary plus 192 MiB, and the buffers. So a
  limit that is enough for `--threads=1` stays enough.

Since 0.5.0 the optimal parser emits class 0 (one-byte rep0) tokens. With
detection on, levels 4 and 5 also try class 0 whole chunks and a segmented
candidate (chunks of up to 32 KiB, each with its own data model and row-width
hints) and keep one only if it is smaller. This costs about 2.7-2.9x the encode
CPU time of 0.4.0 at those levels (`docs/BENCHMARKS.md`). `mtt1` block size is
also capped at the dictionary size. Encoder parameter options are only accepted for `a` (usage error 2
on other commands).

Parser/option mapping:

- **`--parser-paths=N`** (`-tt`) is the number of DP arrival nodes kept per
  position in the optimal parser (levels 3..5 and the optimal half of `auto`).
  Greedy (level 1) and lazy (level 2) do not use DP arrivals.  The effective
  value is capped by a memory budget (1,048,576 row entries per slice: up to
  256 at oh 8, ~255 at the default oh 12, 63 at oh 14).
- **`--oh=N` / `--os=N`** (`-oh`/`-os`) are the hard lookahead window
  (`1 << oh` bytes) and soft slice (`1 << os` bytes; `0` means 1 byte) used by
  the optimal parser; they affect optimal/auto levels and have no effect on
  greedy/lazy levels.
- **`--fba=N` / `--fbb=N`** (`-fba`/`-fbb`) set the long-match jump shortcut
  threshold `max(effective fba, fbb)` for the optimal DP (when only `--fbb`
  is given, effective `fba` is 0 because the switches clear each other;
  `0` disables the shortcut).  Default `fba` 256, `fbb` 0.  The shortcut
  affects optimal/auto; greedy/lazy are unaffected.
- **`--lmode=0|1`** selects `mtt0` shared-stream blocks (0) or independent
  `mtt1` blocks (1); both work with all parser modes and `auto` compares the
  complete stream in the selected layout.
- **`--detect=on|off`** enables per-chunk special-model detection (default)
  or restricts chunks to type-0/raw.  The optimal parser applies to type-0,
  o1 (12..15) and detect-off pseudo-type-0x3e LZ chunks; special-model
  chunks (types 1..7) keep their guarded matchfinder path.  `auto` compares
  the complete greedy and optimal streams and never grows beyond the greedy
  stream; if greedy falls back to raw for every chunk the optimal run is
  skipped for speed.
- **`--ldmf=on|off` and `--ldmf-*`** control the long-distance match finder
  (`mtt0` only):
  `--ldmf-min-len=N` sets the minimum long-match length to `1 << N` bytes
  (default 8 = 256 B), `--ldmf-memory=N` scales the finder hash-table memory
  budget (`16 MiB << min(N,4)`) and `--ldmf-parser=0|1|2` selects the hash
  grid density (16/8/4-byte step, clamped coarser when the memory budget
  cannot hold the grid at bounded load).  These approximate the original
  `-ldl` granularity exponent, `-ldc` memory ratio and `-lde` matcher clone
  heuristics; the wire format is unchanged.  `--lmode=1` (`mtt1`) forces ldmf
  off (byte8 bit0 = 0, no blob), as the original packer does.
- **`--threads=N`** (default auto at levels 1-3, one stream at 4-5; 0 = auto;
  explicit 1..256 validated) uses real workers/multi-stream framing as described above.
  In `mtt0`, multi-stream encoding resets models per stream, so more threads
  can trade some ratio for speed (e.g. the 35-fixture corpus: 0.7090
  single-stream vs 0.7183 at `--threads 4` quick); `mtt1` independent blocks
  parallelize with smaller changes.  `--threads=1` gives single-stream output
  on one CPU.  With auto, inputs of 16 MiB or more are split and the output
  depends on the number of CPUs; give `--threads` to get the same bytes on
  every machine.  The blocks of the input are dealt to the streams in
  turn and each stream has its own history, so repetitive data loses most
  with several streams (measured in `docs/BENCHMARKS.md`:
  up to 8 times larger output on very repetitive data).
- **`--block-size`** is capped for `mtt0` by `min(SIZE, dictionary/2)` (the
  original packer validation `blockbyte <= 4*dict_units - 1`), so streams with
  small dictionaries remain oracle-decodable.

## Output safety and lifecycle

- **Atomic writes (`a`, `x`)**: output is written to a fresh temporary in the
  destination directory named `.loly-tmp-<pid>-<seq>` (created `O_EXCL`,
  mode 0666 & umask). On success it is `fsync`ed (unless `--no-sync`),
  closed, and published:
  - without `-f`: `renameat2(RENAME_NOREPLACE)` where available, else
    `link()` + `unlink()`, so an existing name is never clobbered and a race
    still fails cleanly;
  - with `-f`: atomic `rename()` over the existing regular file/symlink.
  The destination directory is `fsync`ed after publishing (unless
  `--no-sync`).
- **Lifecycle**: on any failure, abort, or signal stop, the temporary is
  closed and unlinked; nothing partial is ever left under the output name.
  `SIGINT`, `SIGTERM` and `SIGHUP` set a stop flag (the C codec's progress
  callback returns cancel and long loops check it); files in progress are
  aborted, all registered temporaries removed, and the process exits
  `128 + signal` (130, 143, 129). `SIGKILL` or a power cut can leave a stale
  `.loly-tmp-<pid>-<seq>`, which is never published and can be removed with
  `--clean-temps`.
- **`--clean-temps`**: runs before processing for `a`/`x` (also with `-n`) in
  the output directories this run would write to. It removes only stale loly
  temporaries named exactly `.loly-tmp-<digits>-<digits>`: regular temporary
  files (unlinked) and real staging directories left by `x` (removed
  recursively without following symlinks/reparse points via
  `RemoveTreeQuiet`). The entry is checked with lstat (never a symlink), must
  be owned by the current effective uid, older than one hour and not
  future-dated, and its pid must be a valid, non-current, no longer alive
  process (`kill(pid, 0)` reports `ESRCH`); it never removes a live/current
  pid's temporary, its own run's entries, or any directory not matching the
  exact name pattern. Directory contents are removed as part of the tree
  removal; symlink entries inside a stale staging tree are unlinked, never
  followed. Stale files and staging directories share the removed count
  (reported unless quiet/JSON; `temps_removed` in JSON summary). Windows uses
  the same name/age/pid rules with `FindFirstFileW`, rejects reparse points,
  and has no uid check (see docs/PLATFORMS.md).
- **Split volumes (`a --split=SIZE`)**: each part is staged as an atomically
  committed file inside a private `.loly-tmp-<pid>-<seq>` staging directory
  in the destination directory (or copied/moved there by the normal temp
  pattern), fsynced/closed unless `--no-sync`, and the staged part set is
  decoded/verified as one stream (or container) before any part is published.
  Publication moves all staged parts to `BASE.NNN` (no-clobber unless `-f`);
  with `-f`, stale higher-numbered parts that are regular files matching the
  exact base + canonical numeric suffix are removed, while unrelated files and
  symlinks are left alone. Failure, abort or signal removes the staging tree
  and publishes no partial set; once publication starts it is not interrupted
  mid-set. `--clean-temps` removes stale staging directories left by a hard
  kill just like extraction staging trees.
- **Verification**:
  - `a` (unless `--no-verify` or `--dry-run`): after encoding to the temp
    file (or staged split part set), the CLI decodes that temp stream with
    `loly_decode` (staged parts via the streaming reader) to a comparison
    sink that streams the original input and rejects any byte or size
    mismatch, and requires the codec-reported decoded size to match. Only
    then is the temp/set published. If verification fails, the temp/staging
    is deleted and the input file is unchanged.
  - `x`: the decoder validates stream structure/integrity and honors
    `--max-output`; any error discards the temp before publishing. The CLI
    does not re-encode on extraction.
  - `t`: runs `loly_decode` in `LOLY_DEC_F_TEST_ONLY` mode (no sink,
    fully validated, `--max-output` enforced), writing nothing.
- **`--dry-run`**: does input/output naming and policy checks (including
  existing-output/part refusal), opens/validates the input, and calls the codec
  with a discarding sink (`a`) or test-only mode (`x`), without creating any
  temporary, staging directory or output/part. `a -n` does not run round-trip
  verification; stdin inputs are still spooled for validation and the spool is
  removed; `-o -` dry runs leave stdout empty and report on stderr; with
  `--split` it still reports the predicted `split_parts` count.
- **Streaming stdout (`-o -`)**: encoding uses a verified temp spool before
  copying to stdout; decoding streams directly to stdout and may emit a
  partial decoded prefix if a late error occurs. Stdout is not atomic, has no
  clobber concept, and is never mixed with `--json`, `--split` output or
  human/status lines (those go to stderr). See "Streaming stdin and stdout
  (pipes)".

## Progress display (`a`, `x`, `t`, `bench`)

One bar per input file, named by what is happening: `Compressing` then
`Verifying` (`a`), `Extracting` (`x`), `Testing` (`t`), `Benchmarking`
(`bench`). It covers the whole file or folder: hashing, filters and codec
passes are not shown separately.

- **Where**: only **stderr**, so stdout (including `--json` lines and summaries)
  is never polluted.
- **Modes**:
  - `--progress=auto` (default): enabled only when stderr is an interactive
    terminal (console on Windows) and `-q` is not given.
  - `--progress=always`: enabled even when stderr is redirected. On a terminal
    it draws the bar; redirected it prints plain LF-terminated lines.
  - `--progress=never` / `--no-progress`: disabled.
  - `-q`/`--quiet` suppresses progress even with `--progress=always`.
  - Duplicate progress options use the last value; invalid values or use on
    `info`/`list`/`selftest` are usage errors (exit 2).
- **On a terminal**: a block redrawn in place (see Terminal layout).  With
  `TERM=dumb`, a terminal of fewer than 6 rows, or `--json`, it is one line
  redrawn with `\r` and no ANSI escapes, e.g.
  `[2/5] Compressing name [#########-------]  55%   26.1 KiB/s  0:50 left`.
  Either is erased before errors, per-file lines and the summary.
- **Redirected lines**, e.g.
  `loly: progress [1/2] Compressing data.bin 43% 420.9 KiB/s 0:04 left`.
- **Estimates**: speed appears after 1 s; time left after 2 s and 3 % done, and
  not while the encoder cannot yet tell how much work a file needs. Both are
  rough: the codec reports by blocks and passes, so the bar can pause or jump.
- Signals cancel promptly even when progress display is off.

## Terminal layout

For `a`, `x` and `t`.  Redirected output does not change: it keeps the lines
described under "Output, errors, summary" so scripts can read it.  `-q` and
`--json` do not change either.

While working (stderr is a terminal):

```
loly 0.10.0 · compress · level 1 · auto threads · OSREP
NAME                                    1.75 GiB
Compressing  ━━━━━━━━━━━━━━╸─────────────  54%
968 MiB of 1.75 GiB · 9.4 MiB/s · output 512 MiB (52.9%)
elapsed 1:43 · 1:26 left
```

When a file is done (stdout is a terminal; stderr with `-o -`):

```
✔ NAME → NAME.llyc
  size       1.75 GiB → 698 MiB   (39.0%, saves 1.07 GiB)
  time       3:41   (OSREP 0:22 · compress 2:51 · verify 0:26 · other 1.8s)
  speed      8.1 MiB/s
  memory     2.9 GiB peak
  verified   SHA-256 ok
```

- **Header**: once per run.  `auto threads` means `--threads` was not given
  and the codec chooses.
- **Name line**: the original size; for `x` and `t` of a raw stream, which
  does not store it, the size of the compressed input.
- **Amounts**: `X of Y` follows the bar, so with several encoder passes or a
  filter it is the share of the work, expressed in bytes.  `output` and its
  ratio count only what is finished (container entries and solid blocks, or
  the whole stream once it is being verified), so it can be absent for a long
  time.
- **Lines are omitted when there is nothing measured to show**: `verified`
  appears as `SHA-256 ok` for containers, as `byte-for-byte ok` for a raw
  stream that `a` decoded and compared, and not at all for `x`/`t` of a raw
  stream (it stores no checksum), with `--no-verify` or for `a -n`.  `memory`
  is the peak resident size of the process: Linux and Windows only, and not
  shown when the external SREP, which runs in its own process, was used.
- **Time**: the total, then its parts in wall-clock time: the filter,
  `compress` or `decode`, `verify`, `write` (flushing and renaming the finished
  output; data written while the codec runs counts as `compress`/`decode`) and
  `other`, the rest (metadata, links, and in most cases reading and hashing;
  in solid extraction and test without a filter, hashing counts as `decode`).
  Parts under 0.1 s are left out, and the list is dropped if
  only one is left.  Figures are cut, not rounded, so their sum can be slightly
  below the total.
- **Paths**: on Windows the summary writes every separator as `\`.
- **Several inputs**: one line per file, then a `total` block.  When a file
  fails, the run ends with the usual `N file(s) ...` line instead.
- **Color**: the done part of the bar and the check mark are green, the phase
  name cyan.  `--no-color` or a non-empty `NO_COLOR` turns color off.
- **ASCII**: `[####----]`, `->`, `|` and `OK` replace the Unicode characters
  when the locale (`LC_ALL`, `LC_CTYPE`, `LANG`) is not UTF-8 or `TERM=linux`,
  and on Windows except under Windows Terminal (`WT_SESSION`).
- **Narrow terminals**: lines never wrap; names are shortened in the middle.
  The name line and bar use at most 46 columns, the lines of figures the width
  of the terminal (at most 78); figures that do not fit are dropped from the
  working block (`output` first) and continued on the next line in the
  summary.  Under 10 columns there is no working block.
- **Resizing**: after the window is narrowed, tmux, VTE terminals, kitty and
  Windows Terminal are handled; elsewhere a terminal that rewraps old lines
  may keep a few lines of the previous block on screen.

## Output, errors, summary, JSON, stats

- Errors: stderr, one line each, `ERROR: FILE: message` (or `ERROR: message`
  for usage errors, plus `Try 'loly --help' for usage.`). Usage errors exit 2
  immediately. Warnings use `WARNING: FILE: message` on stderr and increment
  the warning counter.
- Human success lines (unless `-q`, when not on a terminal; see Terminal
  layout): `FILE -> OUTPUT: OK  IN -> OUT (R%)  TIME`
  for `a`/`x` (`OK (dry run)` for `-n`; `R%` is the compressed size as a share of
  the original), `FILE: OK  N B decoded  TIME` for `t`, formatted header fields
  for `info`/`list`, and best times for `bench`. With more than one successful
  file, `a`/`x`/`t` also print a `total:` line. A raw stream does not store its
  original size, so `info`/`list` show `unknown` (`--json` keeps
  `"original_size":0`).
- Some human error messages end with advice in parentheses (what to check or
  change); the `"error"` string of `--json` does not include it.
- **Summary line** (stdout, unless `-q` or `--json`), family format with two
  spaces between groups:
  `N file(s)  N ok  N error(s)  N warning(s)`
  printed at the end of `a`, `x`, `t`, `info`, `list`, `bench`.
- **`--stats`**: appends `  stats: codec X ms, verify Y ms, write Z ms;
  total T ms` (three decimals) for successful `a`/`x`/`t` runs.
- **`--json`**: stdout carries only JSON lines (errors also on stderr):
  per file, in input order:
  `{"file":...,"command":"a","ok":false,"output":"...","in_bytes":N,"out_bytes":N,"error":"...",...}`
  - always: `file`, `command`, `ok`, `in_bytes`, `out_bytes`;
  - `output` when one is applicable (`a`, `x`); `dry_run: true` when `-n`;
  - `error` when `ok` is false; `internal_error: true` when a bug (exit 3)
    occurred;
  - on successful raw `info`/`list`: `format_version`, `original_size`,
    `stored_bytes`, `block_size`, `dict_size`, `ldmf` (0/1/2 unknown),
    `lmode` (0/1/2 unknown), `threads`, and `preview` when non-empty;
  - for a split output (`a --split`, successful, including dry-run):
    `split_size` (bytes per part) and `split_parts` (number of parts); when
    reading a split input (`x`/`t`/`info`/`list`): `parts` (number of input
    parts). These keys are added only for split runs, so existing JSON keys
    and forms are unchanged; human `a` lines add `(split: N parts)`,
    `x`/`t` lines add `(input: N parts)`, `info` and container `list` print
    `parts: N`, and raw `list` appends `(N parts)`;
  - for containers (`a`/`x`/`t`/`info`/`list`): `container: true`,
    `entry_count`, `file_count`, `dir_count`, `symlink_count`,
    `hardlink_count`; when a container manifest was read (`info`/`list`):
    `container_version`, `original_size` (sum of original file bytes, including
    hardlink path sizes), `stored_bytes` (container file size),
    `manifest_bytes`, `filter`, `filter_params`, `filter_version`,
    `metadata_policy`, `metadata_features`, `options`; `list` additionally
    includes `entries` with `path`, `kind` (`file`, `dir`, `symlink` or
    `hardlink`), `size`, `stored_size`, `method`, `sha256`, `filter`,
    `filter_params`, `filter_version`, plus v3 metadata fields `mode` (4-digit
    octal string), `mtime_sec`, `mtime_nsec`, `uid`/`gid` when owner metadata
    is present, `xattrs` name array when non-empty, `hardlink_group` when
    non-zero and `symlink_target` for symlinks;
  - on successful `bench`: `runs`, `best_encode_ms`, `best_decode_ms`;
  - with `--stats` on `a`/`x`/`t`: `"stats":{"codec_ms":...,"verify_ms":...,
    "write_ms":...,"total_ms":...}` (numeric, three decimals).
  Final line:
  `{"summary":{"command":"...","files":N,"ok":N,"errors":N,"warnings":N,"exit_code":N}}`
  (plus `"temps_removed":N` when `--clean-temps` was used).

## Exit codes

| code | meaning |
|---:|---|
| 0 | every file succeeded (`t`: every stream verified; `selftest`: all checks passed) |
| 1 | a file failed: missing/unreadable/non-regular input, existing output refusal, codec error/not implemented, verification failure, write/publish failure, `--max-output` exceeded |
| 2 | usage error: unknown command/option, missing value, glued value, value out of range, option for another command, no input files, invalid output-dir combination |
| 3 | internal bug: unexpected exception or a codec invariant failure (`ERROR: ... internal error ...`) |
| 129, 130, 143 | stopped by SIGHUP, SIGINT, SIGTERM after cleaning temporaries (`128 + signal`) |

The C ABI status codes map as: `LOLY_OK` 0, `LOLY_ERR_FILE` 1,
`LOLY_ERR_USAGE` 2, `LOLY_ERR_INTERNAL` 3, `LOLY_ERR_NOT_IMPLEMENTED` 4 -> CLI
exit 1 with the codec's message, `LOLY_ERR_CANCELLED` 5 -> CLI exit 1 (or
signal exit when a signal set the stop flag).

## Examples

```sh
loly a data.bin                    # data.bin -> data.bin.lly
loly a --level=4 data.bin          # preset 4, explicit options may override
loly a --dict=64M --block-size=32M --ldmf=on --threads=4 data.bin
loly x data.bin.lly                # data.bin.lly -> data.bin (no clobber)
loly x -f --max-output=256M pack.lly
loly x --output-dir=out pack.lly   # out/pack
loly t *.lly *.loly *.lolz         # verify all, write nothing
loly info stream.lly               # header/parameters
loly list --json *.lly
loly a -n --stats --json in.bin    # dry run, structured result
loly a --clean-temps -o out/ a.bin b.bin
loly a --progress=always data.bin      # progress on stderr even when redirected
loly x --no-progress pack.lly          # disable progress
loly a --json --progress=always in.bin # JSON stdout stays clean, progress on stderr
loly a --split=64M big.bin            # big.bin.lly.001, .002, ... (no base file)
loly a --split=1M -q - -o big.lly < big.bin  # stdin spooled then split (not -o -)
loly a --split=1M -f folder.llyc      # split container, replace/stale-clean with -f
loly x big.bin.lly.001                # auto-join contiguous parts by .001 entry
loly t --json --stats folder.llyc.001 # verify split container + input parts count
loly a folder                          # folder tree -> folder.llyc container
loly a -o out.llyc folder              # custom container path
loly x folder.llyc                     # extract to folder/ (no clobber without -f)
loly list folder.llyc                  # entries (path/size/filter/sha256 in --json)
loly t folder.llyc                     # verify every stream, size and SHA-256
loly a --include='*.txt' --exclude='drafts/*' dir  # filtered container entries
loly a --include='*.txt' --osrep data.bin         # filter + select single entry
loly a --metadata=basic folder         # v3 container: mtime + rwx modes
loly a --metadata=full folder          # v3: + uid/gid, hardlinks, safe symlinks, user.* xattrs
loly x --no-metadata folder.llyc       # extract content/links without restoring metadata
loly a --osrep data.bin                # single-entry container with embedded OSREP (m6/v7)
loly a --osrep=mode=m3,block=64K dir   # embedded OSREP v6 method + params
loly a --srep --srep-path=./srep64 dir # external SREP executable on every entry
loly a --srep --srep-path=./libsrep.so data.bin  # SREP shared library driver
loly x --srep-path=./srep64 dir.llyc   # decode needs the same SREP driver
loly bench -r 5 data.bin
loly a --level=1 - -o - < input.bin > stream.lly   # stdin -> stdout stream
loly x -o - stream.lly > output.bin                # raw stream -> stdout
loly t - < stream.lly                              # verify stdin stream
loly x - -o packed/ < archive.llyc                 # container from stdin -> dir
loly selftest
loly compat pack -mt1 -d16m in.bin out.lolz   # legacy packer grammar
loly compat unpack out.lolz in.bin            # legacy decoder file mode
```

## Legacy compatibility (native layer)

The original `lolz_x64.exe` (packer) and `cls-lolz_x64.exe` /
`cls-lolz_x86.exe` (CLS decoder) used positional arguments, glued
FreeArc-style options (`lolz_x64.exe {options} in out`, e.g. `-mt1 -d16m`
or `-mtt0:mt3:d64m` after FreeArc splits on `:`), a console settings dump,
and `CLS.ini` / `arc.ini` configuration files. The modern parser above is
unchanged and rejects those spellings. The compatibility layer lives in
`src/fpc/loly_compat.pas` inside the same `loly` binary; it parses only the
legacy grammar and calls `loly_encode` / `loly_decode` (and the FPC atomic
I/O/signal layer) **directly**, without spawning a subprocess or Python.

### Entry points and alias installation

```sh
loly compat pack [legacy options...] INPUT OUTPUT      # like lolz_x64.exe
loly compat unpack [CLS.ini overrides...] INPUT OUTPUT # like cls-lolz_x64.exe
loly compat cls  [d|e - - -idx=NN]                     # CLS transfer mode (Windows)
loly compat --help | --version
```

`argv[0]` dispatch also selects the legacy mode by basename, so existing
scripts can invoke loly through the original names. On Linux create symlinks
(the raw `argv[0]` is preserved by the FPC layer; `CLS.ini` is looked up
next to the invoked alias):

```sh
ln -sf "$(pwd)/build/loly" /opt/lolz/bin/lolz_x64.exe
ln -sf "$(pwd)/build/loly" /opt/lolz/bin/cls-lolz_x64.exe
ln -sf "$(pwd)/build/loly" /opt/lolz/bin/cls-lolz_x86.exe
```

Copies work too (`loly`, `lolz_x64.exe`, `cls-lolz_x64.exe`,
`cls-lolz_x86.exe`, `loly-compat`); on Windows a platform build can be
renamed/copied to the same names. Any `cls-<method>_x64|_x86.exe` name
derives the INI section `<method>` (default `lolz`), matching the original
naming convention.

### What the native layer accepts

- **Packer** (`pack`): single-dash separate tokens parsed with the original
  `atoi` prefix semantics (`-d16m`, `-mt4`, `-mtt0`, `-mtb32m`, `-tt4`,
  `-oh12`, `-os8`, `-fba256`, `-fbb0`, `-ldmf1`, `-ldl5..12`, `-ldc0..9`,
  `-lde0..2`, `-dt*`, `-pc`, `-cm`, `-dmXY`, `-gmXY`, `-al`, `-x`, `-ac`,
  `-mc`, `-bc`, `-bm`, `-blo/-bll/-blr`, `-lm`, `-rt`, `-rd`, `-rmc`,
  `-trace`, unknown/no-op tokens tolerated). Original clamps/quirks are
  kept for the mapped fields (`-d` 16 MB units 1..127, `-mtb` even MB 2..512,
  `-mt0`/`-mt17` -> 16, `-os` clamped to effective `-oh`, `-ldl` out of range
  -> 12, `-mtt1` forces ldmf off, `-fba`/`-fbb` clear each other, colon
  concatenation truncation, `-m=...` ignored with a note). See the mapping
  table and the complete compat options in `docs/compat.md` §2.
- **Decoder** (`unpack`): positional `INPUT OUTPUT`; file mode uses the
  original overwrite-on-create semantics implemented safely as atomic
  temp-file + rename (existing output is replaced by default; output ==
  input is still refused and the input stays untouched; `--no-overwrite`
  refuses an existing output). Unknown single-dash tokens are tolerated;
  `--` ends option parsing so names starting with `-` work; relative,
  absolute and space-containing POSIX paths are accepted.
- **`CLS.ini`**: path is `--cls-ini=PATH`, else `$LOLY_COMPAT_CLS_INI`,
  else `<dir of --exe-path / argv[0]>/CLS.ini`, else `<cwd>/CLS.ini`.
  Section is `--section=NAME`, else derived from `cls-<method>_<arch>`, else
  `lolz`. INI sections/keys are case-insensitive; `Bufsize`,
  `transfer_ReadBufsize`, `transfer_WriteBufsize`, `MaxThreadsUsage`,
  `MaxMemoryUsage`, `ldmfTempPath`, `ldmfMaxMemoryUsage`, `ldmfDeleteTmp`
  are parsed with the original defaults/floors/caps (512 KiB Bufsize floor,
  256 MiB cap, 64 KiB transfer floor, 32 MiB memory floor, percentages,
  `ldmfDeleteTmp` default true when absent, trailing separator normalization)
  and reported by `--print-json`/`--verbose`. Attached CLI overrides such as
  `-Bufsize=1m`, `-transfer_WriteBufSize=256k` or `-Bufsize512k` override
  the INI and are accepted case-insensitively (an improvement over the
  original's case-sensitive CLI key match; capital `S` spelling works).
  File-mode decoding has no ldmf temp spill and takes its thread count from
  `--threads` (see [Threads when decoding](#threads-when-decoding)), not from
  the legacy runtime-only keys, which are validated and reported but do not
  alter codec behaviour; `--max-output` defaults to
  `0` (no 256 MiB cap, matching the original decoder).
- **Compat extension options** (before/among legacy tokens, before `--`):
  `--mode=pack|unpack|cls` (or subcommand `pack`/`unpack`/`cls`),
  `--cls-ini=PATH`, `--section=NAME`, `--exe-path=PATH`,
  `--no-overwrite`, `--no-verify`, `--no-sync`, `--quiet`,
  `--max-output=SIZE` (default `0`), `--threads=N` (1..256),
  `--level=N` (pack preset 1..5), `--verbose`, `--print-command`,
  `--print-json`, `--help`, `--version`. `--print-json` emits the same
  translation/config record shape as the WP28 prototype
  (`legacy_cli.py`), and `--print-command` prints the equivalent modern
  command; neither writes files. `--help` is recognized before `--` even
  when legacy/subcommand tokens precede it (compat extension).
- **Errors and exit codes**: `0` ok, `1` file/decode/encode/CLS-transfer
  failure, `2` usage error, `3` internal bug, `128+sig` when stopped by
  SIGHUP/SIGINT/SIGTERM after removing temporaries (same family codes as
  the modern CLI; the original decoder's `-1`/255 failure and silent errors
  are not reproduced). Errors go to stderr as `ERROR: ...` (file-processing
  errors as `ERROR: INPUT: ...` plus a summary line unless `--quiet`).
  Console banner/settings text is intentionally not byte-identical to the
  original. No arguments prints a legacy banner/settings line and exits 0
  (like the original packer) for `pack`/`unpack`; `loly compat` alone prints
  the compat help.
- **CLS transfer mode**: invocations such as
  `cls-lolz_x86.exe e - - -idx=07` are recognised (`--print-json` reports
  `mode: "cls-transfer"`, base/section/suffix/direction/placeholders;
  `--print-command` describes the worker it would run), but the actual
  named Win32 events/mappings protocol is not implemented on Linux and is
  rejected with a clear `ERROR: CLS transfer mapping mode ...` and exit 1.
  See `docs/compat.md` §4 for the protocol and remaining Windows work.

The original `arc.ini` external-compressor line works unchanged when
`lolz_x64.exe` is the compat alias,
`lolz_x64.exe -mtt0 -mt3 -d64m $$arcdatafile$$.tmp $$arcpackedfile$$.tmp`;
FreeArc's `-m=lolz:...` method syntax is never passed to the packer and is
ignored with a note if given directly.

### Tests

`tests/cli/compat_smoke.sh` exercises the native layer (translation
matrix, real fixture round-trips, overwrite/paths/errors, CLS.ini
discovery/floors/overrides, aliases, CLS transfer refusal, simulated
FreeArc invocation, and optional Wine oracle checks when Wine and the
reference package are available). `make check` runs the modern CLI smoke
(`tests/cli/cli_smoke.sh`), the container/folder suite
(`tests/cli/container_smoke.sh`) and the OSREP/filter suite
(`tests/cli/srep_smoke.sh`, which exercises every OSREP v6 mode and exercises
a real external SREP driver when `LOLY_TEST_SREP` is set or `srep64`/`srep`
is in `PATH`, plus an optional SREP shared library via
`LOLY_TEST_SREP_LIB=/path/libsrep.so`).
