# loly container (`.llyc`), folder support and dedup filters

Status: container version 2 (0.3.0 release, WP37 + WP40). This is a separate,
versioned container format for multiple files and directories with an
optional per-container dedup filter layer; it does **not** change the raw
lolz v22c4b stream format or the existing `.lly` / `.loly` / `.lolz`
single-file behavior. Filter details (embedded OSREP, optional external
SREP) are documented in [SREP.md](SREP.md).

## Scope and decisions

- Extension: **`.llyc`**. `.lly`, `.loly` and `.lolz` remain raw single-stream
  names/outputs; the three raw suffixes are untouched and never contain a
  filter.
- A container holds a list of entries (directories and regular files). Each
  regular file is stored as an **independent, complete lolz v22c4b stream**
  produced through the existing C codec ABI (`loly_encode`). There is no solid
  mode yet: files can be decoded, tested, verified and accessed
  independently. Streams are written sequentially in manifest order.
- Version 2 adds per-container and per-entry filter metadata:
  `filter` = `none` (default), `osrep` or `srep`, plus canonical parameters
  and implementation version strings. Compression is
  `original bytes -> dedup filter -> lolz v22c4b stream`; extraction is
  `lolz decode -> inverse filter -> verify original size/SHA-256 -> publish`.
  With `filter = none` the pipeline is the v22c4b stream over the original
  bytes (identical in effect to v1).
- Every entry stores its normalized relative path (UTF-8, `/` separators),
  **original** uncompressed size and SHA-256 (the bytes after inverse filter,
  before the forward filter), stored stream offset/size, method and filter
  metadata. Directory entries preserve empty directories.
- Container version 1 files (no filter metadata, 64-byte manifest header,
  72-byte entries, end magic `LLYCEOF1`) remain readable, testable and
  extractable; version 2 writers always emit version 2, even with
  `filter = none` (`tests/fixtures/containers/v1_single.llyc` pins old v1
  compatibility).
- The container is identified by **content magic**, not by extension, for
  `x`, `t`, `info` and `list`. Renaming a container to `file.bin` still works;
  renaming a raw `.lly` to `.llyc` still decodes as a raw stream.
- **Split volumes**: a container can be stored as contiguous `BASE.llyc.001`,
  `BASE.llyc.002`, ... parts (`a --split=SIZE`) using the same `.llyc` bytes
  split at arbitrary offsets; concatenating the parts is byte-for-byte one
  valid container (version/header/manifest/trailer/filters unchanged). `x`,
  `t`, `info` and `list` auto-read contiguous part sets from `.001`, seeking
  across part boundaries for container header/manifest/entry streams; see
  "Split volumes" below. Decoder-only builds support split reading.
- Encoder method/options (level, threads, lmode, parser-paths, dict/block sizes,
  ldmf/detect/oh/os) are recorded in the manifest header for information and
  `info` output; the per-entry v22c4b stream header remains authoritative for
  decoding. `-1` / `0` mean "preset/default" was not overridden.
- Not stored yet: timestamps, permissions/modes, ownership, hardlink identity,
  symlinks, alternate data streams, extended attributes. Extracted files get
  the process default mode and extracted directories get default
  `0777 & ~umask` (on Unix). Symlinks and special files (FIFO, device, socket)
  are **not followed and not stored**: when adding a directory they are skipped
  with `WARNING: DIR: skipping symlink "path"` / `skipping special file "path"`
  and counted in the summary warnings. Hard-linked regular files are stored as
  independent files. Unknown manifest entry kinds are rejected as malformed.

## Binary format (version 2)

All integers are **little-endian**. Offsets are absolute file offsets.
Strings are raw bytes without a NUL terminator.

### Header (32 bytes at offset 0)

| offset | size | field |
|---:|---:|---|
| 0 | 8 | magic: `4c 4f 4c 59 43 54 4e 1a` (`"LOLYCTN"` + `0x1A`) |
| 8 | 4 | container version (`u32`, currently `2`) |
| 12 | 4 | flags (`u32`, must be `0`) |
| 16 | 8 | header size (`u64`, currently `32`) |
| 24 | 8 | reserved (`u64`, must be `0`) |

The magic is distinct from the lolz stream magic
(`44 48 28 6e 1f 20 00 00`). The reader accepts container version `1` and `2`;
any other version or nonzero flags is rejected. A v1 reader rejects v2 with
`unsupported container version 2`.

### Payload (offset 32 .. manifest_offset)

For every regular-file entry, in manifest order, the complete v22c4b stream
bytes. For `filter = none` these encode the original file bytes; for `osrep`
or `srep` they encode the filter output. Entry `stored_offset >= 32`,
`stored_offset + stored_size <= manifest_offset`, and file-entry intervals
must not overlap (gaps are allowed). Directory entries have no stored bytes.

### Manifest (version 2)

Located at `manifest_offset`, length `manifest_size`, immediately followed by
the trailer (`manifest_offset + manifest_size + 80 == total_size`). The
trailer carries the SHA-256 of the manifest bytes (`manifest_sha256`).

Manifest header (80 bytes):

| offset | size | field |
|---:|---:|---|
| 0 | 4 | manifest version (`u32`, `2`) |
| 4 | 4 | entry count (`u32`, must equal trailer entry_count) |
| 8 | 4 | encoder level (`i32`; `-1` default) |
| 12 | 4 | encoder threads (`u32`; `0` auto) |
| 16 | 4 | encoder lmode (`i32`; `-1` default) |
| 20 | 4 | encoder parser-paths (`i32`; `-1` default) |
| 24 | 8 | encoder dict_size bytes (`u64`; `0` default) |
| 32 | 8 | encoder block_size bytes (`u64`; `0` default) |
| 40 | 4 | encoder ldmf (`i32`; `-1` default) |
| 44 | 4 | encoder detect (`i32`; `-1` default) |
| 48 | 4 | encoder oh (`i32`; `-1` default) |
| 52 | 4 | encoder os (`i32`; `-1` default) |
| 56 | 4 | flags (`u32`, must be `0`) |
| 60 | 4 | reserved (`u32`, must be `0`) |
| 64 | 4 | container filter id (`u32`: `0` none, `1` osrep, `2` srep) |
| 68 | 4 | filter params length (`u32`, `0..4096`; `0` only for `none`) |
| 72 | 4 | filter version length (`u32`, `0..256`; `0` only for `none`) |
| 76 | 4 | reserved2 (`u32`, must be `0`) |

Immediately after the header are the global **filter params** bytes
(`filter_params_len`) and **filter version** bytes (`filter_version_len`).
They are byte-for-byte repeated in every regular-file entry; for `none` both
are empty. Filter metadata strings must not contain NUL or control characters
(`< 0x20`, `0x7f`; space is allowed for SREP option lists).

Each entry (repeated `entry_count` times):

| offset | size | field |
|---:|---:|---|
| 0 | 4 | kind: `0` = file, `1` = directory |
| 4 | 4 | name length (`1..4096`) |
| 8 | 8 | original uncompressed size (`u64`; `0` for directories) |
| 16 | 8 | stored stream offset (`u64`; `0` for directories) |
| 24 | 8 | stored stream size (`u64`; `> 0` for files, `0` for directories) |
| 32 | 4 | method: file = `1` (lolz v22c4b stream), directory = `0` |
| 36 | 4 | entry flags (`u32`, must be `0`) |
| 40 | 32 | SHA-256 of the original uncompressed bytes (all zero for directories) |
| 72 | 4 | per-entry filter id (`u32`, must equal the container filter id for files; `0` for directories) |
| 76 | 4 | per-entry filter params length (`u32`; matches container metadata for files; `0` for directories) |
| 80 | 4 | per-entry filter version length (`u32`; matches container metadata for files; `0` for directories) |
| 84 | name_len | UTF-8 relative path bytes, no trailing `/` |
| + | params_len | per-entry filter params bytes (regular files only) |
| + | version_len | per-entry filter version bytes (regular files only) |

The manifest must contain exactly `entry_count` complete entries and no
trailing bytes.

### Trailer (80 bytes at EOF)

| offset | size | field |
|---:|---:|---|
| 0 | 8 | end magic: v2 `4c 4c 59 43 45 4f 46 32` (`"LLYCEOF2"`); v1 `"LLYCEOF1"` |
| 8 | 8 | manifest_offset (`u64`) |
| 16 | 8 | manifest_size (`u64`) |
| 24 | 8 | total_size (`u64`, must equal the file size) |
| 32 | 8 | entry_count (`u64`) |
| 40 | 32 | SHA-256 of the manifest bytes |
| 72 | 8 | reserved (`u64`, must be `0`) |

### Version 1 (legacy, read-only in this implementation)

Version 1 is the original WP37 layout: header version `1`, trailer end magic
`LLYCEOF1`, manifest version `1`, 64-byte manifest header (same fields through
offset 63; offset 56 flags `0`, offset 60 reserved `0`), entries of fixed
72 bytes (`kind`..`SHA-256`, no filter fields) followed immediately by the
name bytes, and no filter metadata. All v1 file entries have effective filter
`none`. `list`/`info`/JSON report `container_version: 1`, `filter: "none"` and
empty params/version; `t`/`x` run the normal v22c4b decode + size + SHA-256
checks. v1 files are never written by the current tool.

### Bounds and malformed input

The reader never trusts container fields:

- minimum file size is `32 + 64 + 80 = 176` bytes (v1) or
  `32 + 80 + 80 = 192` bytes (v2);
- manifest size is capped at **64 MiB**, entry count at **1,000,000**, name
  length at **4096** bytes, path component at **255** bytes, path components
  at **256**; filter params at **4096** bytes and filter version at **256**
  bytes per entry/global (and repeated per entry within the manifest size cap);
- the manifest SHA-256, total size, manifest/trailer geometry, entry count,
  version, trailer magic (v1/v2), kind/method/flags, directory zero fields and
  file stream offsets/sizes are all checked before any allocation or decode;
  entry count is also checked against the manifest byte budget before
  `SetLength`;
- version 2 checks filter ids (`0..2`), metadata lengths, absence of control
  characters, that `none` has empty metadata, that `osrep`/`srep` carry
  non-empty params/version, that directories carry no filter metadata, and
  that every file entry matches the container-level filter id/params/version;
  unknown filter ids are rejected (`malformed container: unsupported filter N`);
- entry paths are validated for duplicates, ASCII case-insensitive collisions
  and file/directory ancestor conflicts; entry stream intervals are checked
  for non-overlap;
- each entry stream is read from exactly its `stored_offset`/`stored_size`
  into a bounded buffer and decoded through the normal v22c4b decoder, so a
  malformed stream cannot read past its declared end into the manifest;
- filtered decode also verifies the inverse filter's declared/actual size and
  original SHA-256; OSREP params embedded in a container are parsed and range
  checked before allocation (mode m6/v7 uses `OsrepM6Bound`; modes m0..m5/v6
  use a bounded worst-case v6 stream cap) and the stream format must match the
  metadata mode (v7 with m6 or v6 with m0..m5; mismatches are file errors);
  SREP params are validated against the safe compression-switch whitelist
  before running the driver;
- errors are clean file errors (exit 1), e.g. `truncated container`,
  `malformed or truncated container: bad trailer magic`,
  `malformed container: manifest checksum mismatch`,
  `malformed container: unsupported filter 9`,
  `malformed container: unsafe path "..."`, and never leave output or
  temporaries behind.

Unknown container version, unknown flags, unknown manifest version, unknown
entry kind, unknown method and unknown filter id are rejected with a clear
error rather than best-effort interpretation. Version 1 and 2 trailer/header
layouts are not mixed (a v2 header must carry `LLYCEOF2`, a v1 header
`LLYCEOF1`).

## Filter pipeline

Filters are opt-in on creation only:

- `--osrep[=PARAMS]` / `--osrep:PARAMS` selects embedded OSREP 0.0.23 (MIT,
  in-process): default `mode=m6` (`.osr` v7) with canonical parameters
  `minlen=512,align=16,block=8388608,digest=off`; `mode=m0..m5`/`mx` selects
  the v6 methods with canonical parameters
  `mode=mX,minlen=...,block=...,digest=...,stride=...,chain=...,threads=...,seed=...,dup=...`
  (see SREP.md for keys and ranges);
- `--srep[=PARAMS]` / `--srep:PARAMS` selects an external SREP driver
  (executable or shared library `libsrep.so`/`srep.dll`);
- both are mutually exclusive (usage error exit 2); with neither option the
  filter is `none` (version 2, no metadata);
- decoder commands (`x`, `t`) never take a filter selection: they use the
  filter metadata stored in the container. `--srep-path=PATH` is accepted for
  `a`, `x` and `t` to select the SREP executable or shared library (otherwise
  library names `libsrep.so`/`srep.dll`, then `srep64`/`srep(.exe)`, are
  searched next to `loly` and then in `PATH`).

Compression (`a`) computes the original size/SHA-256, runs the forward filter
over the original bytes, encodes the filter output to a v22c4b stream, and
records the original size/SHA-256. Extraction (`x`) decodes the stream,
verifies the decoded size cap derived from the original size and filter
metadata (OSREP bound / SREP safe bound), runs the inverse filter, checks the
original size and SHA-256, and only then publishes atomically. `t` runs the
full pipeline (loly decode + inverse filter + original size/SHA-256) to a
discarding sink; `x -n` does the same plus output-policy checks; `list` and
`info` do not run filters and only display recorded metadata.

Details of OSREP parameters, SREP discovery/version handling, memory limits
and failure behavior are in [SREP.md](SREP.md).

## Safe path rules (creation and extraction)

A stored entry name is a relative path with `/` separators and must:

- be 1..4096 bytes, non-empty, valid raw UTF-8 bytes as produced by the OS
  (names are stored/compared as bytes; no Unicode normalization is attempted);
- contain no NUL, no control characters (`< 0x20`, `0x7F`), no backslash `\`,
  no colon `:`;
- not start with `/` (not absolute, also covering Windows drive/root syntax
  since `:` is rejected);
- have no empty component (leading, trailing or double `/`), no `.` or `..`
  component;
- have every component <= 255 bytes, at most 256 components, and no component
  ending with a space or dot (Windows-safe aliasing).

On extraction, in addition to validating the manifest:

- paths are joined strictly under the destination directory; because
  absolute paths/`..`/backslashes are rejected, no entry can escape it;
- duplicates and ASCII case-insensitive collisions are rejected at parse time
  (protects Windows/macOS case-insensitive filesystems); Unicode-only case
  collisions are not folded;
- a path cannot be both a file and an ancestor directory of another entry;
- with `-f` merging into an existing destination directory, every existing
  path component of every target is checked: if any is a symlink (or reparse
  point on Windows) the extraction is refused, and a directory/file type
  conflict is refused. Existing extra files in the destination are kept;
  regular files listed in the container are replaced atomically.

On creation, any source name that fails these rules aborts the command with a
file error naming the path (for example a Linux filename containing `\` or
`:`), and source names that collide exactly or case-insensitively abort with
`duplicate or case-colliding path` (writer-side check plus the same manifest
validation before publishing).

## CLI behavior

### Compression (`loly a`)

- `loly a DIR` compresses the directory tree to `DIR.llyc` in the parent
  directory of `DIR` (after stripping trailing `/`/`\`). `loly a .` or `loly a
  DIR -o DIR/out.llyc` is refused because the output would lie inside the
  input tree (`output path is inside the input directory`); write the
  container outside the tree.
- An unfiltered regular-file input stays a raw `FILE.lly` v22c4b stream
  (`.lly`), unchanged. A **filtered** regular-file input (`--osrep` or
  `--srep`) produces a single-entry container `FILE.llyc` (entry name = input
  basename) through the same pipeline and atomic/verify/publication rules.
- `-o PATH` / `--output=PATH` with one input names the exact output file;
  `--output-dir=DIR` places the default base name (`FILE.llyc`/`DIR.llyc`)
  inside `DIR`.
- Multiple inputs are allowed and processed in argument order; each directory
  becomes a container, each unfiltered regular file a raw `FILE.lly`, and
  each filtered regular file a single-entry `FILE.llyc` container. With
  multiple inputs `-o` must name a directory (same rule as raw mode).
- Directories and regular files are walked in deterministic byte-order sorted
  leaf-name order; every directory (including empty ones) becomes a directory
  entry and every regular file becomes a single independent stream entry
  (before optional `--include`/`--exclude` entry selection below). All regular
  file entries of a container use the selected filter (or `none`).
- Symlinks and special files are skipped with a warning (they are not
  followed). An exclude pattern matching their relative path drops them
  silently instead.
- Default max output of `a` does not apply to container entries; `--threads`
  and all encoder options are passed to each per-entry encode call.
- The container is written to the normal `.loly-tmp-<pid>-<seq>` temporary in
  the destination directory, optionally verified (unless `--no-verify`) by
  re-reading the temporary as a container, decoding every entry through the
  full filter pipeline and comparing original size and SHA-256, then published
  atomically (no overwrite without `-f`, `rename` replacement with `-f`, fsync
  unless `--no-sync`).
- `-n/--dry-run` runs walking, hashing, the forward filter and encoding to a
  discarding sink, checks output policy, reports the predicted container size
  in `out_bytes`, and creates no temp or output. `--stats` and `--json` work
  as in raw mode; filter time is counted in `codec_ms`.
- With `--split=SIZE` (1K..1T, max 100000 parts), the same container bytes are
  written to staged parts `BASE.llyc.001`, `BASE.llyc.002`, ... in a private
  `.loly-tmp-<pid>-<seq>` staging directory in the output directory, each part
  fsynced/closed (unless `--no-sync`) and the staged part set reopened/verified
  as a container before publication. No base `BASE.llyc` file is created.
  `--force` replaces existing target parts and removes stale higher-numbered
  regular parts matching the exact base + canonical numeric suffix; unrelated
  files/symlinks are untouched. Failure/cancel/signal removes staging and
  publishes nothing. Positional output naming and `--dry-run` (no parts;
  `split_parts` reported) are shared with the raw CLI; a dry-run/verification
  failure leaves no parts or temps. Split creation is `a`-only.

- Container `a --json` result adds `"container":true`, `"entry_count"`,
  `"file_count"`, `"dir_count"`; filtered containers also report
  `"filter"`, `"filter_params"` and `"filter_version"` (for `info`/`list`/`x`/`t`
  too). `in_bytes` is the total original content size and `out_bytes` is the
  container size.
- SREP is an optional external driver: a missing/failing driver is a clean
  file error (exit 1) with no output, no silent fallback to `none`, and
  temporary directories are removed. Discovered SREP versions older than 3.94
  (e.g. 3.93a) emit a warning (recommended 3.94+).

#### Entry selection (`--include=GLOB`, `--exclude=GLOB`)

Container creation (`a`) accepts repeatable `--include=GLOB` and
`--exclude=GLOB` options (`--include=GLOB` or `--include GLOB` forms; the glob
must be non-empty). Globs are case-sensitive, use the same normalized relative
`/` paths as manifest entries (no leading `/`), and support only:

- `*`: any sequence of characters, including `/` (so `*.log` matches both
  `a.log` and `sub/a.log`, and `sub/*` matches arbitrary depth under `sub`);
- `?`: exactly one character (UTF-8 code point);
- every other byte is literal (no character classes, brace alternation or
  escape sequences).

Multiple include patterns are OR-ed; multiple exclude patterns are OR-ed; an
exclude always wins over an include. A directory matching an exclude pattern
is pruned with its entire subtree (excluded directories are not even
descended). Excluded files/directories are removed silently (no warning and no
warning count); symlinks and special files are not matched by include globs
and keep their usual warning unless dropped by an exclude pattern.

With an include list, only matching regular files are stored. Directories are
stored when at least one included regular file lies below them (ancestors) or
when the directory's own relative path matches an include pattern (so an empty
matching directory is preserved). Without an include list, all non-excluded
directories are stored as usual, including empty ones. Selection applies to
container input entries only: filtered regular-file inputs are single-entry
containers whose entry is the input basename, and include/exclude apply to that
name. Using `--include`/`--exclude` with an unfiltered regular-file input
(which would otherwise be written as a raw `.lly` stream) is a usage error
(exit 2) with no output. If selection removes every entry, a valid empty
container (0 entries) is produced; `t`/`x`/`list`/`info` handle it normally
(`x` creates the destination directory). Both options are valid only for `a`;
using them with `x`, `t`, `info`, `list`, `bench` or `selftest` is a usage error
(exit 2).

### Extraction (`loly x`)

- Containers are detected by content magic regardless of the input extension.
- Default destination directory: input basename with a case-insensitive
  `.llyc` suffix stripped (`foo.llyc` -> `foo/`); any other suffix gets
  `.out` (`foo.bin` -> `foo.bin.out/`). `-o PATH` with one input names the
  exact extraction directory; with several inputs or `--output-dir=DIR`, the
  default base name is placed inside the given directory.
- Destination policy: without `-f` the destination path must not exist (file
  or directory), or it is refused before decoding. With `-f`:
  - existing regular file/symlink destination (symlink is refused earlier):
    the regular file is removed after successful staging and replaced by the
    extracted directory;
  - existing destination directory: merge mode, validated by preflight
    (no symlink components, no file/dir type conflict); container files
    replace matching regular files atomically, missing directories are
    created, extra files remain.
- Extraction stages everything into a fresh `.loly-tmp-<pid>-<seq>` directory
  in the destination's parent (so parent must exist). All directory entries
  and implicit parents are created there. Unfiltered file streams are decoded
  directly to a per-file atomic temporary inside staging; filtered entries are
  decoded to memory (bounded by the filter decode cap), inverse-filtered,
  verified against original size and SHA-256, then written atomically into
  staging. Only when every entry verifies does publishing happen (directory
  rename without replacement when the destination is absent, or the
  merge/replace paths above). Any error or signal removes the staging tree;
  no partial file is ever visible under the destination path.
- `--max-output=SIZE` applies to original output sizes: the sum of declared
  original file sizes must not exceed the limit, each decoded original size is
  checked, and decoded totals are checked. `--threads` is passed to each
  per-entry loly decode. Decoding a filtered container needs the embedded
  OSREP (always present) or the SREP driver (`--srep-path`/next-to-loly/PATH).
- `-n/--dry-run` parses and validates the container, checks output policy and
  max-output, decodes every entry through the full filter pipeline to a
  discarding sink (validating original size and SHA-256), and creates neither
  staging directory nor destination.
- Container `x/t --json` adds `"container":true`, entry counts, container
  metadata (version, sizes, options, filter fields), and the usual
  `in_bytes` (container size) / `out_bytes` (total original bytes). Human
  success lines keep the normal `FILE -> DEST: OK` / `FILE: OK  N B decoded`
  form with a `(container: N entries)` suffix.

### Listing, inspection and testing (`list`, `info`, `t`)

- `loly list FILE...` on a container prints a header line (including
  `filter none|osrep|srep`) plus one line per entry
  (`d  path/`; `f  SIZE B  stored STORED B  path` with `  [filter]` appended
  for filtered file entries). `info` prints the format version, entry counts,
  total original size, container size, manifest size, `filter`,
  `filter_params`/`filter_version` when non-none, and recorded encoder options.
- `--json` for `info`/`list` adds `container`, `container_version`,
  `entry_count`, `file_count`, `dir_count`, `original_size`, `stored_bytes`,
  `manifest_bytes`, `filter`, `filter_params`, `filter_version`, `options`;
  a split-input run also adds `"parts": N` (and human output `parts: N`), and
  `a --split` adds `"split_size"`/`"split_parts"`;
  `list --json` also includes the `entries` array (`path`, `kind`, `size`,
  `stored_size`, `method`, `sha256`, `filter`, `filter_params`,
  `filter_version`). v1 containers report `container_version: 1`,
  `filter: "none"` and empty filter metadata.
- `loly t FILE...` on a container validates header/trailer/manifest/bounds and
  runs every file entry through loly decode + inverse filter + original
  size/SHA-256 verification, writing nothing. `--stats` reports codec time
  (including the inverse filter stage).
- `info`/`list` do not decode payload streams or run filters; `t` and `x`
  decode and verify every file entry. `--max-output`, `-n`, `-q`, `--stats`,
  `--json` and `--progress` work for filtered containers as for unfiltered
  ones. Progress covers container `read+hash`, OSREP encoder passes (`pass
  1/3` filter, `2/3` matches, `3/3` blocks), `unfilter osrep` + `sha256`
  verification, and the loly codec stages. External SREP shows a static filter
  stage line (the driver exposes no internal progress). Ctrl+C/SIGINT/TERM/HUP
  is checked while reading/hashing and at OSREP safe points; cancellation exits
  128+sig promptly and cleans temporaries/staging, publishing nothing.

### Split volumes

- **Writing**: `loly a --split=SIZE DIR` writes `DIR.llyc.001`, `.002`, ... (or
  the exact `-o BASE` path with `.NNN` suffixes). Every part except the last is
  exactly `SIZE` bytes; naming is zero-padded to at least three digits and
  `1000` follows `999`; sets are capped at 100000 parts. Concatenation in
  numeric order is byte-identical to an unsplit `DIR.llyc`, including entry
  stream offsets, manifest SHA-256, trailer total size, OSREP/SREP filter
  metadata and per-entry SHA-256. An empty container still produces a single
  `.001` part (192 bytes for filter none). `--osrep`/`--srep` and
  `--include`/`--exclude` work unchanged. Output/part naming, dry-run, JSON
  fields, staging and stale cleanup are the same policy as the raw CLI
  (`docs/CLI.md` § Split volumes).
- **Reading**: `.llyc.001` is the entry point for a split container; `x`, `t`,
  `info`, `list` discover contiguous same-base `.001`... siblings, require
  each part to be a regular non-symlink file, reject gaps naming the missing
  part, reject noncanonical/duplicate numeric suffixes (`base.0002` alongside
  `base.002`), and reject `.002`+ passed directly with a hint to use `.001`.
  Content magic still determines container vs raw stream (a lone `.001` is a
  one-part set; an unrelated file ending in `.001` decodes according to its
  actual content). A non-numeric-suffix path is treated as a normal single
  file. Container reading uses `TPartReader` offset reads across part
  boundaries rather than creating a concatenated in-memory or on-disk file:
  header, trailer, manifest, per-entry compressed streams and residual data all
  cross boundaries transparently; extraction stages/verifies entries and
  publishes the normal destination directory, never split output. Filtered
  containers decode through the same OSREP/SREP inverse paths and SHA-256
  checks; `--max-output`, `--threads`, `-n`, `--json`, `--stats`, `--progress`
  and cancellation behave as for single containers. Output defaults strip the
  part suffix first (`tree.llyc.001` -> `tree/`; an unrenamed extension uses
  the normal `.out` rule). Split reading is available in decoder-only builds;
  legacy `compat` commands do not read split sets.

### Exit codes, output and temp safety

Same family conventions as the raw CLI: 0 ok, 1 file/container error, 2 usage
error, 3 internal bug, 128+signal on SIGHUP/SIGINT/SIGTERM after cleanup.
`-q` suppresses non-error human output, warnings remain on stderr and are
counted in the summary (`warnings` in JSON). Filter selection errors
(`--osrep` with `--srep`, invalid params, filter option on a non-`a` command,
invalid `--srep-path`) are usage errors (exit 2). Missing/failing OSREP
embedded (e.g. corrupt stream) or external SREP driver are file errors
(exit 1) and produce no output.

## Cross-platform notes

- Linux and Windows x64 use the same format and FPC safety layer. Directory
  enumeration uses SysUtils/BaseUnix on Unix and UTF-16 `FindFirstFileW` /
  `FindNextFileW` on Windows (names converted to/from UTF-8; `.` and `..`
  skipped; reparse points treated as symlinks and skipped with a warning).
- `SeekFd` uses `lseek` on Unix and `_lseeki64` on the CRT descriptor on
  Windows; container output temp files use the existing `loly_sys` atomic
  layer (`AtomicBegin`/`AtomicWrite`/`AtomicCommit`/`AtomicAbort`).
- Embedded OSREP is vendored in `contrib/osrep/` (Pascal units + freestanding
  target objects for Linux/Windows x64/x86) and links into full and
  decoder-only builds; decoder-only builds still include OSREP decode (the
  encoder half is linked but `a` remains unavailable). SREP uses only an
  external process started without a shell (Unix `fork`/`execv`; Windows
  `CreateProcessW` with quoted arguments) and temp files in a private temp
  directory (`.loly-srep-<pid>-<seq>` under `TMPDIR`/`TEMP`), registered for
  signal cleanup and removed on success/failure/cancellation.
- Staging directories are registered for signal cleanup. `--clean-temps`
  removes stale `.loly-tmp-<pid>-<seq>` entries in the target output
  directories: both regular temporary files and real staging directories
  (name pattern exact, lstat-not-symlink/reparse, current euid on Unix, mtime
  older than one hour and not future, pid dead and not current/own run).
  Stale staging directories are removed recursively with `RemoveTreeQuiet`
  (nested symlinks are unlinked, never followed); other names are left
  untouched, and Windows applies the same checks without a uid check (see
  `docs/PLATFORMS.md`). Scribbling temp SREP dirs from a hard `SIGKILL` can
  still leave `.loly-srep-*`; normal exits, errors and SIGINT/SIGTERM/SIGHUP
  clean them.
- Wine round-trip check: Windows x64 `loly.exe` can create/list/test/extract a
  container (including OSREP v7/v6-filtered containers and real SREP-filtered
  containers using `srep.exe` as the external driver under Wine 10); see
  `tests/cli/container_smoke.sh` and `tests/cli/srep_smoke.sh` for the Linux
  suites and the release verification notes for Windows in SREP.md/PLATFORMS.md.

## Limits / future work

- Sequential per-entry encode/decode (no container-level parallel workers yet);
  `--threads` affects each loly codec stream. Embedded OSREP is
  memory-to-memory (`-m6` runs its finder on the calling thread; v6 modes use
  their `threads` parameter for per-block workers); filtered entries are read
  into memory (original + filter output) rather than streamed. SREP is one
  external process or one in-process library call per entry and also stages
  the file in memory/temp.
- Entry selection (`--include`/`--exclude`) is per-entry path globbing only;
  no size/age/content-based excludes, no solid mode, or timestamps/modes.
  Streaming stdin/stdout is supported by the CLI for raw streams and for
  container input from stdin (`t -`, `info -`, `list -`, `x - -o DIR` through
  the stdin spool); container output/extraction to stdout (`-o -`) is rejected
  (exit 2), as is `--split` output to stdout. Split volumes (`--split`
  creation and automatic contiguous `.001` part reading for raw streams and
  containers, including decoder-only builds) are supported. Mixed filters
  within one container are not supported (v2 enforces one filter per
  container). Both OSREP stream formats (v7 `-m6` and v6 `-m0..-m5`) are
  supported; SREP runs from an executable or an in-process shared library
  (`libsrep.so`/`srep.dll`).
- A future format version may add entry metadata/solid blocks; v2 readers
  reject unknown flags/kinds/methods/filter ids and metadata mismatches rather
  than guessing. Version 1 containers remain supported for reading.
