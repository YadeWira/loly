# loly container (`.llyc`) and folder support

Status: initial implementation (container version 1, early 0.3.x line). This is
a separate, versioned container format for multiple files and directories; it
does **not** change the raw lolz v22c4b stream format or the existing
`.lly` / `.loly` / `.lolz` single-file behavior.

## Scope and decisions

- Extension: **`.llyc`**. `.lly`, `.loly` and `.lolz` remain raw single-stream
  names/outputs; the three raw suffixes are untouched.
- A container holds a list of entries (directories and regular files). Each
  regular file is stored as an **independent, complete lolz v22c4b stream**
  produced through the existing C codec ABI (`loly_encode`). There is no solid
  mode yet: files can be decoded, tested, verified and (in the future) accessed
  independently. Streams are written sequentially in manifest order for now.
- Every entry stores its normalized relative path (UTF-8, `/` separators),
  uncompressed size, stored stream offset/size, method, and a compact
  **SHA-256** of the uncompressed bytes (implemented in `src/fpc/loly_sha256.pas`,
  no external libraries). Directory entries preserve empty directories.
- The container is identified by **content magic**, not by extension, for
  `x`, `t`, `info` and `list`. Renaming a container to `file.bin` still works;
  renaming a raw `.lly` to `.llyc` still decodes as a raw stream.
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
  independent files. Unknown manifest entry kinds (for example a future
  symlink kind) are rejected as malformed by version 1 extract/test/list/info.

## Binary format (version 1)

All integers are **little-endian**. Offsets are absolute file offsets.
Strings are raw bytes without a NUL terminator.

### Header (32 bytes at offset 0)

| offset | size | field |
|---:|---:|---|
| 0 | 8 | magic: `4c 4f 4c 59 43 54 4e 1a` (`"LOLYCTN"` + `0x1A`) |
| 8 | 4 | container version (`u32`, currently `1`) |
| 12 | 4 | flags (`u32`, must be `0`) |
| 16 | 8 | header size (`u64`, currently `32`) |
| 24 | 8 | reserved (`u64`, must be `0`) |

The magic is distinct from the lolz stream magic
(`44 48 28 6e 1f 20 00 00`). A future solid mode or layout change must bump
the version (and/or reject unknown flags) rather than silently changing v1.

### Payload (offset 32 .. manifest_offset)

For every regular-file entry, in manifest order, the complete v22c4b stream
bytes. Entry `stored_offset >= 32`, `stored_offset + stored_size <=
manifest_offset`, and file-entry intervals must not overlap (gaps are allowed).
Directory entries have no stored bytes.

### Manifest

Located at `manifest_offset`, length `manifest_size`, immediately followed by
the trailer (`manifest_offset + manifest_size + 80 == total_size`). The
trailer also carries the SHA-256 of the manifest bytes (`manifest_sha256`).

Manifest header (64 bytes):

| offset | size | field |
|---:|---:|---|
| 0 | 4 | manifest version (`u32`, currently `1`) |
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

Each entry (repeated `entry_count` times):

| offset | size | field |
|---:|---:|---|
| 0 | 4 | kind: `0` = file, `1` = directory |
| 4 | 4 | name length (`1..4096`) |
| 8 | 8 | uncompressed size (`u64`; 0 for directories) |
| 16 | 8 | stored stream offset (`u64`; 0 for directories) |
| 24 | 8 | stored stream size (`u64`; >0 for files, 0 for directories) |
| 32 | 4 | method: file = `1` (lolz v22c4b stream), directory = `0` |
| 36 | 4 | entry flags (`u32`, must be `0`) |
| 40 | 32 | SHA-256 of the uncompressed bytes (all zero for directories) |
| 72 | name_len | UTF-8 relative path bytes, no trailing `/` |

The manifest must contain exactly `entry_count` complete entries and no
trailing bytes.

### Trailer (80 bytes at EOF)

| offset | size | field |
|---:|---:|---|
| 0 | 8 | end magic: `4c 4c 59 43 45 4f 46 31` (`"LLYCEOF1"`) |
| 8 | 8 | manifest_offset (`u64`) |
| 16 | 8 | manifest_size (`u64`) |
| 24 | 8 | total_size (`u64`, must equal the file size) |
| 32 | 8 | entry_count (`u64`) |
| 40 | 32 | SHA-256 of the manifest bytes |
| 72 | 8 | reserved (`u64`, must be `0`) |

### Bounds and malformed input

The reader never trusts container fields:

- minimum file size is `32 + 64 + 80 = 176` bytes;
- manifest size is capped at **64 MiB**, entry count at **1,000,000**, name
  length at **4096** bytes, path component at **255** bytes, path components
  at **256**;
- the manifest SHA-256, total size, manifest/trailer geometry, entry count,
  kind/method/flags, directory zero fields and file stream offsets/sizes are
  all checked before any allocation or decode; entry count is also checked
  against the manifest byte budget before `SetLength`;
- entry paths are validated for duplicates, ASCII case-insensitive collisions
  and file/directory ancestor conflicts; entry stream intervals are checked
  for non-overlap;
- each entry stream is read from exactly its `stored_offset`/`stored_size`
  into a bounded buffer and decoded through the normal v22c4b decoder, so a
  malformed stream cannot read past its declared end into the manifest;
- errors are clean file errors (exit 1), e.g. `truncated container`,
  `malformed or truncated container: bad trailer magic`,
  `malformed container: manifest checksum mismatch`,
  `malformed container: unsafe path "..."`, and never leave output or
  temporaries behind.

Unknown container version, unknown flags, unknown manifest version, unknown
entry kind and unknown method are rejected with a clear error rather than
best-effort interpretation.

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
validation before publishing). This is deliberate: a container is portable and
safe to extract on Windows too.

## CLI behavior

### Compression (`loly a`)

- `loly a DIR` compresses the directory tree to `DIR.llyc` in the parent
  directory of `DIR` (after stripping trailing `/`/`\`). `loly a .` or `loly a
  DIR -o DIR/out.llyc` is refused because the output would lie inside the
  input tree (`output path is inside the input directory`); write the
  container outside the tree.
- `-o PATH` / `--output=PATH` with one input names the exact container file;
  `--output-dir=DIR` places the default `DIR.llyc` base inside `DIR`.
- Multiple inputs are allowed and processed in argument order; each regular
  file stays a raw `FILE.lly` stream and each directory becomes a container.
  With multiple inputs `-o` must name a directory (same rule as raw mode).
- Directories and regular files are walked in deterministic byte-order sorted
  leaf-name order; every directory (including empty ones) becomes a directory
  entry and every regular file becomes a single independent stream entry.
- Symlinks and special files are skipped with a warning (they are not
  followed).
- Default max output of `a` does not apply to container entries; `--threads`
  and all encoder options are passed to each per-entry encode call.
- The container is written to the normal `.loly-tmp-<pid>-<seq>` temporary in
  the destination directory, optionally verified (unless `--no-verify`) by
  re-reading the temporary as a container, decoding every entry to a hash sink
  and comparing size and SHA-256, then published atomically (no overwrite
  without `-f`, `rename` replacement with `-f`, fsync unless `--no-sync`).
- `-n/--dry-run` runs walking, hashing and encoding to a discarding sink,
  checks output policy, reports the predicted container size in `out_bytes`,
  and creates no temp or output. `--stats` and `--json` work as in raw mode.
- Container `a --json` result adds `"container":true`, `"entry_count"`,
  `"file_count"`, `"dir_count"`; `in_bytes` is the total uncompressed content
  size and `out_bytes` is the container size.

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
  and implicit parents are created there, every file stream is decoded to a
  per-file atomic temporary inside staging with a per-entry max-output cap
  (`size + 1` to detect overrun), and its decoded size and SHA-256 are
  compared with the manifest. Only when every entry verifies does publishing
  happen (directory rename without replacement when the destination is absent,
  or the merge/replace paths above). Any error or signal removes the staging
  tree; no partial file is ever visible under the destination path.
- `--max-output=SIZE` also applies to containers: the sum of declared file
  sizes must not exceed the limit, each stream is capped, and decoded totals
  are checked. `--threads` is passed to each per-entry decode.
- `-n/--dry-run` parses and validates the container, checks output policy and
  max-output, decodes every entry to a discarding hash sink (validating size
  and SHA-256), and creates neither staging directory nor destination.
- Container `x/t --json` adds `"container":true`, entry counts, and the usual
  `in_bytes` (container size) / `out_bytes` (total decoded bytes). Human
  success lines keep the normal `FILE -> DEST: OK` / `FILE: OK  N B decoded`
  form with a `(container: N entries)` suffix.

### Listing, inspection and testing (`list`, `info`, `t`)

- `loly list FILE...` on a container prints a header line plus one line per
  entry (`d  path/`; `f  SIZE B  stored STORED B  path`). `info` prints the
  format version, entry/file/directory counts, total original size, container
  size, manifest size and recorded encoder options.
- `--json` for `info`/`list` adds `container`, `container_version`,
  `entry_count`, `file_count`, `dir_count`, `original_size`, `stored_bytes`,
  `manifest_bytes`, `options`; `list --json` also includes the `entries` array
  (`path`, `kind`, `size`, `stored_size`, `method`, `sha256`).
- `loly t FILE...` on a container validates header/trailer/manifest/bounds and
  decodes every entry stream to a discarding hash sink, checking decoded size,
  SHA-256 and `--max-output`, writing nothing. `--stats` reports codec time.
- `info`/`list` do not decode payload streams; `t` and `x` decode and verify
  every file entry.

### Exit codes, output and temp safety

Same family conventions as the raw CLI: 0 ok, 1 file/container error, 2 usage
error, 3 internal bug, 128+signal on SIGHUP/SIGINT/SIGTERM after cleanup.
`-q` suppresses non-error human output, warnings remain on stderr and are
counted in the summary (`warnings` in JSON).

## Cross-platform notes

- Linux and Windows x64 use the same format and FPC safety layer. Directory
  enumeration uses SysUtils/BaseUnix on Unix and UTF-16 `FindFirstFileW` /
  `FindNextFileW` on Windows (names converted to/from UTF-8; `.` and `..`
  skipped; reparse points treated as symlinks and skipped with a warning).
- `SeekFd` uses `lseek` on Unix and `_lseeki64` on the CRT descriptor on
  Windows; container output temp files use the existing `loly_sys` atomic
  layer (`AtomicBegin`/`AtomicWrite`/`AtomicCommit`/`AtomicAbort`).
- Staging directories are registered for signal cleanup. `--clean-temps`
  intentionally still removes only stale regular `.loly-tmp-<pid>-<seq>` files
  (not directories), so a `SIGKILL` during extraction may leave a hidden
  `.loly-tmp-*` directory that can be removed manually.
- Wine round-trip check: Windows x64 `loly.exe` can create/list/test/extract a
  container; see `tests/cli/container_smoke.sh` for the Linux suite and the
  release verification notes for Windows.

## Limits / future work

- Sequential per-entry encode/decode (no container-level parallel workers yet);
  `--threads` affects each codec stream. Per-entry independence leaves room for
  parallel and random access later.
- No solid mode, compression filters/excludes, split volumes, timestamps/modes,
  or streaming stdin/stdout yet.
- A future format version may add entry metadata/solid blocks; v1 readers
  reject unknown flags/kinds/methods rather than guessing.
