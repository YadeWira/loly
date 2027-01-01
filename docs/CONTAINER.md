# loly container (`.llyc`), folder support and dedup filters

Status: container versions 1–4 (4 is the opt-in solid layout, `a --solid`); 1–3 (0.3.0 release WP37 + WP40; 0.4.0 adds WP41
entry-selection globs/stale-staging cleanup, WP44 opt-in version 3 metadata
policy and WP45 split volumes). This is a separate, versioned container
format for multiple files and directories with an optional per-container
dedup filter layer and optional metadata; it does **not** change the raw
lolz v22c4b stream format or the existing `.lly` / `.loly` / `.lolz`
single-file behavior. Filter details (embedded OSREP, optional external
SREP) are documented in [SREP.md](SREP.md).

## Scope and decisions

- Extension: **`.llyc`**. `.lly`, `.loly` and `.lolz` remain raw single-stream
  names/outputs; the three raw suffixes are untouched and never contain a
  filter.
- A container holds a list of entries (directories and regular files). Each
  regular file is stored as an **independent, complete lolz v22c4b stream**
  produced through the existing C codec ABI (`loly_encode`), so files can be
  decoded, tested, verified and accessed independently. Streams are written
  sequentially in manifest order. The opt-in solid layout
  ([version 4](#version-4-solid)) stores one stream per block of files
  instead.
- Version 2 adds per-container and per-entry filter metadata:
  `filter` = `none` (default), `osrep` or `srep`, plus canonical parameters
  and implementation version strings. Compression is
  `original bytes -> dedup filter -> lolz v22c4b stream`; extraction is
  `lolz decode -> inverse filter -> verify original size/SHA-256 -> publish`.
  With `filter = none` the pipeline is the v22c4b stream over the original
  bytes (identical in effect to v1).
- Version 3 is the **opt-in container metadata policy** (`--metadata=basic`
  or `--metadata=full` on `a`). Without a metadata option (or with
  `--metadata=none` / `--no-metadata`) the writer emits byte-identical
  version 2 containers, exactly as before. Version 3 adds a per-container
  metadata policy and feature mask, file/directory mtime and permission
  bits (`basic`), and in `full` POSIX owner uid/gid, hardlink identity,
  symlink entries and `user.*` extended attributes where supported. Filter
  metadata and the v22c4b per-entry streams are unchanged; a version 3
  container may combine a filter and metadata. Version 1 and 2 containers
  remain readable, testable and extractable; readers reject unknown versions,
  kinds, flags and metadata as malformed.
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
- With the default policy (`none`, version 2) extracted files get the process
  default mode and extracted directories get default `0777 & ~umask` (on
  Unix); symlinks and special files (FIFO, device, socket) are **not followed
  and not stored**: when adding a directory they are skipped with
  `WARNING: DIR: skipping symlink "path"` / `skipping special file "path"`
  and counted in the summary warnings. Hard-linked regular files are stored as
  independent files. `basic` stores only mtime (seconds+nanoseconds) and
  rwx permission bits (setuid/setgid stripped; sticky preserved on
  directories), and still skips symlinks with a warning. `full` additionally
  stores numeric POSIX owner uid/gid, detects hardlinks inside the selected
  tree (one data stream + hardlink entries), stores validated relative
  symlink entries (unsafe targets are skipped with a warning on creation and
  rejected as malformed on read) and `user.*` extended attributes where the
  platform supports them. Special files are always skipped with a warning;
  alternate data streams and ACLs are not stored. Unknown manifest entry kinds
  are rejected as malformed.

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

### Version 3 (metadata policy)

Version 3 is written only when container metadata is requested
(`--metadata=basic` or `--metadata=full`); the header has version `3` and
the trailer end magic is `LLYCEOF3` (`4c 4c 59 43 45 4f 46 33`). The header,
payload streams, manifest SHA-256 cover and trailer layout are otherwise the
same as version 2 (entry streams are still per-entry independent v22c4b
streams, optionally filtered; directory/symlink/hardlink entries have no
stream).

Manifest header (96 bytes) keeps the 80-byte version 2 header (with manifest
version `3`) and appends four `u32` fields:

| offset | size | field |
|---:|---:|---|
| 80 | 4 | metadata policy (`u32`: `1`=`basic`, `2`=`full`; `0` and others rejected in v3) |
| 84 | 4 | metadata feature mask (`u32`, bits `0..5`; others must be `0`) |
| 88 | 4 | reserved3 (`u32`, must be `0`) |
| 92 | 4 | reserved4 (`u32`, must be `0`) |

Feature bits: `0x01` mtime, `0x02` mode, `0x04` owner (uid/gid), `0x08`
hardlink identity, `0x10` symlink entries, `0x20` xattr. Both `mtime` and
`mode` are always required. `basic` requires the mask to be exactly `0x03`
(no extra bits); `full` allows any subset of the remaining bits on top of
`0x03`. The mask describes the metadata categories enabled in the container;
absent categories require zeroed fields on entries (`uid`/`gid` 0 when owner
is absent, empty xattr blob when xattr is absent, `link_id` 0 when hardlink
is absent, no symlink/hardlink kinds without their feature bit). A writer
stores only categories available on its platform: Linux/Unix `full` records
all six bits (`owner`, `hardlink`, `symlink`, `xattr` included); Windows
`full` records `mtime`, `mode` and `hardlink` (NTFS identity), while POSIX
owner ids and xattrs are not stored and symlinks are skipped as on the
default policy. A container reads identically on every platform regardless
of where it was written.

Global filter params/version bytes (as in version 2) follow the manifest
header. Each entry then has a fixed 124-byte header:

| offset | size | field |
|---:|---:|---|
| 0 | 4 | kind: `0` = file, `1` = directory, `2` = symlink, `3` = hardlink |
| 4 | 4 | name length (`1..4096`) |
| 8 | 8 | original/logical size (`u64`; `0` for directories and symlinks) |
| 16 | 8 | stored stream offset (`u64`; `0` for directories/symlinks/hardlinks) |
| 24 | 8 | stored stream size (`u64`; `>0` for files, `0` otherwise) |
| 32 | 4 | method (`1` = lolz v22c4b stream for files, `0` otherwise) |
| 36 | 4 | entry flags (`u32`, must be `0`) |
| 40 | 32 | SHA-256 of original bytes (files and hardlinks); SHA-256 of the target bytes for symlinks; all zero for directories |
| 72 | 4 | per-entry filter id (files match container; `0` for others) |
| 76 | 4 | per-entry filter params length (`u32`) |
| 80 | 4 | per-entry filter version length (`u32`) |
| 84 | 4 | mode (`u32`): permission bits, rwx (`0..0o777`) for files/hardlinks, rwx+sticky (`0..0o1777`) for directories, `0` for symlinks |
| 88 | 4 | numeric owner uid (`u32`; `0xFFFFFFFF` rejected) |
| 92 | 4 | numeric owner gid (`u32`; `0xFFFFFFFF` rejected) |
| 96 | 8 | mtime seconds (`u64`, two's-complement signed; range `-62135596800..253402300799`, year 0001..9999) |
| 104 | 4 | mtime nanoseconds (`u32`, `0..999999999`) |
| 108 | 4 | hardlink group id (`u32`; `0` = none) |
| 112 | 4 | xattr metadata blob length (`u32`, `0..262144`) |
| 116 | 4 | symlink target length (`u32`, `0..4096`; `0` for non-symlinks) |
| 120 | 4 | reserved (`u32`, must be `0`) |
| 124 | name_len | UTF-8 relative path bytes |
| + | params_len | per-entry filter params bytes |
| + | version_len | per-entry filter version bytes |
| + | meta_len | xattr metadata blob bytes |
| + | target_len | symlink target bytes |

Entry kinds:

- **file** (`0`) is the version 2 stream entry plus metadata. Its stream is
  decoded and verified exactly as before; metadata is applied only after all
  content and hardlink checks succeed.
- **directory** (`1`) keeps all zero size/stream/method rules and metadata
  (including optional `user.*` xattrs); sticky (`0o1000`) is preserved.
- **symlink** (`2`, only `full` with `symlink` feature): size/stored
  offset/size/method/filter fields must be zero, mode must be `0`, xattr
  blob must be empty, `link_id` must be `0`, SHA-256 must equal
  `SHA-256(target bytes)`. The target must be a non-empty relative path
  (1..4096 bytes) with `/` separators only: no leading `/`, no `\` or `:`,
  no NUL/control characters, no empty/trailing-slash components, components
  `<=255` bytes and not ending with space or dot, at most 256 components,
  and lexical resolution against the symlink entry's parent directory must
  never pop above the container root (`..` is allowed only while it stays
  inside the root; `.` components are no-ops). A symlink entry also cannot
  be an ancestor of another entry (paths under a non-directory are rejected).
- **hardlink** (`3`, only `full` with `hardlink` feature): size is the
  canonical content size (counted in `original_size` and `--max-output`),
  stored offset/size/method/filter fields must be zero, target length must
  be `0`, and `link_id > 0` must reference exactly one kind-`file` base
  entry in the same manifest. Each group must have a unique base file and
  at least one hardlink entry; every hardlink entry must have the same
  size, SHA-256, mode, uid/gid, mtime (seconds+nanoseconds) and xattr blob as
  its base file. The base file carries the only data stream.

Xattr metadata blob: a sequence of records `u32 name_len` (`1..255`),
`u32 value_len` (`0..65536`), `name` bytes, `value` bytes. At most 64 records
and `262144` bytes per entry. Names must start with `user.` (non-empty
suffix) and contain no NUL/control/`/`; duplicate names are rejected, as are
`security.*`, `trusted.*` and `system.*` names. Trailing or truncated record
data makes the container malformed. On creation only `user.*` attributes are
read, sorted by name for deterministic manifests; an oversized/oversized-count
attribute set is skipped with a warning instead of producing invalid
metadata. On extraction xattrs are restored best-effort (failures such as
unsupported filesystems or permissions are ignored).

Creation and extraction rules for metadata:

- Creation keys follow the selected policy: `basic` stores mtime from `lstat`
  and permission bits stripped to rwx (directories additionally keep sticky;
  setuid/setgid are stripped); `full` adds uid/gid, hardlink detection within
  the selected/included tree (same device+inode with link count >= 2; first
  stored path is the base file, later paths become hardlink entries copied
  with the base metadata), safe relative symlinks (unsafe/absolute/too-long
  targets are skipped with a `WARNING:` and warning count; include globs do
  not match symlinks, matching the existing selection rule) and `user.*`
  xattrs. Timestamps outside the valid range are clamped on creation. On
  macOS (FPC Darwin `Stat` lacks nanosecond fields), creation stores mtime
  seconds with nanoseconds 0.
- Extraction stages all entries first: directories, file streams, hardlink
  paths (hardlink to the base path inside staging, verifying size and
  SHA-256 for each path; if the host cannot create a hardlink the content is
  copied from the verified base file and the destination path is re-verified
  by size/SHA-256), then symlink entries (validated target relative to the
  staging root; Windows/unsupported hosts skip symlinks with a `WARNING:` and
  warning count rather than failing; safe relative targets inside the root
  are created as symlinks and never followed). Per-entry metadata is applied
  after content and link verification (owner via `lchown` best-effort,
  xattrs best-effort, mode via `chmod`/read-only attribute, mtime last via
  `utimensat`/`SetFileTime` with 100ns Windows resolution; symlinks use
  `lchown` and no-follow mtime only). Directory modes/mtimes are applied
  last, deepest-first, so read-only directories never block writing children
  and directory mtime survives child creation. Restoring mode/mtime failures
  are warnings, never extraction failures; owner/xattr failures are ignored
  best-effort. Owner ids from a container created on another system may not
  be changeable and are then simply not applied.
- `x --no-metadata` / `x --metadata=none` suppresses applying stored modes,
  mtimes, owner and xattrs, but still materializes the entries themselves
  (file content, hardlink links/copy, safe symlinks) so the tree structure is
  preserved.
- With `-f` merging into an existing destination directory, v3 symlink
  entries cannot replace an existing directory (preflight conflict), and a
  symlink target whose lexically resolved path traverses an existing
  destination symlink is refused (`destination symlink target contains a
  symlink`), so metadata cannot redirect extraction through an outside link.
  Files/hardlinks/symlinks are moved into the merged destination preserving
  inode identity, then directory metadata is applied to the destination
  directories deepest-first.

### Version 4 (solid)

Written only by `a --solid[=SIZE]`; header version `4`, trailer end magic
`LLYCEOF4` (`4c 4c 59 43 45 4f 46 34`), manifest version `4`. Header, trailer
and the manifest SHA-256 are as in version 2. Versions 1–3 are still what is
written without `--solid`, byte for byte. loly 0.7.0 and older refuse a
version 4 container with `unsupported container version 4`.

**Payload**: a contiguous run of blocks from offset 32 to the manifest. Each
block is one complete v22c4b stream over the bytes of several files laid end
to end (after the container filter, if any: OSREP/SREP run once per block, so
they also find repeats between its files). Files are ordered by lower-case
extension, then lower-case name, then path, and packed into blocks of at most
SIZE original bytes (default 64 MiB, 64 KiB..1 GiB). A file is never split: one
larger than SIZE gets a block of its own. Empty files belong to no block.

**Stored manifest**: unlike versions 1-3 it is compressed, since solid
containers are for many files. `manifest_offset`/`manifest_size` and the
trailer's SHA-256 refer to the stored bytes:

| offset | size | field |
|---:|---:|---|
| 0 | 4 | magic `"LMZ1"` |
| 4 | 4 | reserved (`u32`, must be `0`) |
| 8 | 8 | manifest size before compression (`u64`, `104` .. 64 MiB) |
| 16 | rest | one v22c4b stream decoding to exactly that many bytes |

The reader checks the SHA-256, then the prefix, decodes with the declared size
as the output limit and requires exactly that length. Everything below
describes the decoded manifest.

**Manifest header** (104 bytes): the version 3 header of 96 bytes (version `4`;
the metadata policy may also be `0` with feature mask `0`, the default),
followed by

| offset | size | field |
|---:|---:|---|
| 96 | 4 | block count (`u32`, at most the entry count) |
| 100 | 4 | reserved (`u32`, must be `0`) |

Then the global filter params and version bytes, then the **block table**, one
24-byte record per block:

| offset | size | field |
|---:|---:|---|
| 0 | 8 | stored offset of the block's stream (`u64`) |
| 8 | 8 | stored size (`u64`, `> 0`) |
| 16 | 8 | original size of the block (`u64`, `> 0`) |

Then the entries, laid out exactly as in version 3 (124-byte header; all
metadata fields `0` when the policy is `0`), in the same walk order as other
versions. For a regular file, three fields change meaning:

| offset | size | field |
|---:|---:|---|
| 16 | 8 | offset of the file's first byte inside its decoded block |
| 24 | 8 | block number |
| 32 | 4 | method = `2` (slice of a solid block) |

An empty file has offset `0`, block `0` and the SHA-256 of no bytes.

**Validation**, before anything is decoded or written: the blocks are
contiguous, start at offset 32 and end exactly at the manifest; every file
slice lies inside its block; the slices of each block cover it with no gap or
overlap and add up to its declared original size. All other version 3 rules
(paths, metadata, hardlink groups, symlink targets) apply unchanged.

**Extraction** decodes each block once and cuts the output into its files,
verifying each file's SHA-256, inside the usual staging directory; nothing is
published unless every selected file verifies. An unfiltered block is streamed
to disk (memory: the block's compressed bytes plus the decoder's dictionary);
a filtered block is held in memory (decoded and unfiltered). `t` and the
verification after `a` check every file.

**Trade-offs**: `x --include` has to decode a block from its start up to the
last file asked for; damage in a block loses all its files, and as with any bad
entry the extraction then fails as a whole (`x --include` can still take files
from the other blocks); creating uses memory for one
block plus the encoder. Unless `-th` is given, a solid block is compressed as
one stream (levels 1-3 would otherwise split 16 MiB and more into streams with
separate histories), so large blocks are compressed on one thread: on large
mixed data creating a solid container can take about 3x as long as a normal one.
`-th 0` trades ratio for speed and memory (33% larger on 30 source snapshots,
9% on 105 MB of mixed files, 2-8x faster). A block
larger than the level's dictionary (16/32/64/256/1024 MiB for levels 1-5) finds
little more without `--dict`.

### Bounds and malformed input

The reader never trusts container fields:

- minimum file size is `32 + 64 + 80 = 176` bytes (v1),
  `32 + 80 + 80 = 192` bytes (v2) or `32 + 96 + 80 = 208` bytes (v3); v4 needs
  a stored manifest of more than 16 bytes that decodes to at least 104;
- manifest size is capped at **64 MiB**, entry count at **1,000,000**, name
  length at **4096** bytes, path component at **255** bytes, path components
  at **256**; filter params at **4096** bytes and filter version at **256**
  bytes per entry/global (and repeated per entry within the manifest size cap);
- the manifest SHA-256, total size, manifest/trailer geometry, entry count,
  version, trailer magic (v1-v4), kind/method/flags, directory zero fields
  and file stream offsets/sizes are all checked before any allocation or
  decode;
  entry count is also checked against the manifest byte budget before
  `SetLength`;
- version 2 checks filter ids (`0..2`), metadata lengths, absence of control
  characters, that `none` has empty metadata, that `osrep`/`srep` carry
  non-empty params/version, that directories carry no filter metadata, and
  that every file entry matches the container-level filter id/params/version;
  unknown filter ids are rejected (`malformed container: unsupported filter N`);
- version 3 additionally validates the metadata policy (`basic`/`full`) and
  feature mask (known bits, required mtime+mode, `basic` has no extra bits),
  entry modes (rwx / rwx+sticky / symlink 0), timestamp nanoseconds
  `<= 999999999` and seconds in the year 0001..9999 range, uid/gid not
  `0xFFFFFFFF`, xattr blob limits/names/duplicates/trailing bytes, symlink
  targets (relative lexical containment, length/component/control/backslash/
  colon rules, SHA-256 of target bytes), hardlink groups (link id references
  a unique base file, at least one link, size/SHA-256/metadata equal to the
  base) and kind/feature consistency (no symlink/hardlink entries or
  metadata fields without their feature bits); unknown metadata policies,
  feature bits, nonzero reserved fields, oversized/truncated metadata blobs
  and unsafe targets are rejected as malformed;
- entry paths are validated for duplicates, ASCII case-insensitive collisions
  and file/directory ancestor conflicts (a symlink or hardlink cannot be an
  ancestor of another entry); entry stream intervals are checked for
  non-overlap;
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
  `malformed container: unsafe path "..."`,
  `malformed container: invalid metadata timestamp`,
  `malformed container: unsafe symlink target: symlink target escapes
  container root`, and never leave output or temporaries behind.

Unknown container version, unknown flags, unknown manifest version, unknown
entry kind, unknown method, unknown filter id, unknown metadata policy and
unknown metadata feature bits are rejected with a clear error rather than
best-effort interpretation. Version 1, 2 and 3 trailer/header layouts are not
mixed (a v1 header must carry `LLYCEOF1`, v2 `LLYCEOF2`, v3 `LLYCEOF3`).

## Filter pipeline

Filters are opt-in on creation only:

- `--osrep[=PARAMS]` / `--osrep:PARAMS` selects embedded OSREP 1.3.1 (MIT,
  in-process): default `mode=m6` (`.osr` v7) with canonical parameters
  `minlen=512,align=16,block=8388608,digest=off`; `mode=m0..m5`/`mx` selects
  the v6 methods with canonical parameters
  `mode=mX,minlen=...,block=...,digest=...,stride=...,chain=...,threads=...,seed=...,dup=...`
  (see SREP.md for keys and ranges);
- `--srep[=PARAMS]` / `--srep:PARAMS` selects an external SREP driver
  (executable or shared library `libsrep.so`/`srep.dll`);
- both are mutually exclusive (usage error exit 2); with neither option the
  filter is `none` (and without `--metadata`, version 2 with no metadata);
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
- symlink targets are checked lexically and then again against the whole
  manifest, following the other symlink entries (chains included), once with
  case-sensitive and once with case-insensitive name matching. A target that
  leaves the root this way makes the container malformed. A `..` that backs out
  of something that is not a directory in the extracted set (a missing name or
  a file) could be redirected by a later extraction: writers and extractors
  skip that symlink with a warning. Loops and chains longer than 40 links never
  resolve and are kept. When merging into an existing directory, a target that
  goes through a symlink or reparse point already there is refused;
- the parent directories of a skipped symlink are still created, and a link
  that the system fails to create counts as a missing name for the links going
  through it. A merge creates all directories before moving anything and moves
  symlinks last, removing those already moved if one of them fails;
- version 3 metadata is validated without trusting it: symlink targets are
  relative paths whose lexical resolution against the entry's parent stays
  inside the container root (absolute paths, backslash/colon/control bytes,
  empty/trailing components and `..` pops above the root are rejected at
  read time), symlink entries cannot be ancestors of other entries, and
  symlink targets/hardlink ids never contain arbitrary path names; hardlink
  entries only reference a validated kind-`file` base entry in the same
  manifest by numeric link id. On creation unsafe symlink targets are skipped
  with a warning; on extraction safe validated targets are created as links
  without following them, and merging into an existing destination refuses a
  symlink target that would traverse an existing destination symlink.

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
  `--metadata=basic|full` applies to containers only; with an unfiltered
  regular-file input (which would be raw `.lly`) it is a usage error (exit 2)
  with no output, while a filtered regular-file input accepts it for its
  single-entry container. `--metadata=none` / `--no-metadata` keeps raw files
  unchanged and writes v2 for containers.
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
- With the default metadata policy (`none`) and for `--metadata=basic`,
  symlinks and special files are skipped with a warning (they are not
  followed); with `--metadata=full` on a platform with symlink support (`*nix`),
  symlinks with safe relative targets inside the root are stored as symlink
  entries, unsafe/absolute/too-long targets and all special files are skipped
  with a warning. An exclude pattern matching the relative path drops any
  entry/symlink/special file silently instead. Include globs match only
  regular files (symlinks keep the usual warning when an include list is
  active).
- With `--metadata=full`, regular files sharing the same device+inode (link
  count >= 2) inside the selected tree are stored once with a base file entry
  and hardlink entries referencing its link group id; every other path still
  appears in the manifest and counts in `original_size`. `user.*` xattrs are
  stored when supported; oversized/invalid xattr sets are skipped with a
  warning.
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
  `"file_count"`, `"dir_count"`, `"symlink_count"`, `"hardlink_count"`,
  `"metadata_policy"` and `"metadata_features"`; filtered containers also
  report `"filter"`, `"filter_params"` and `"filter_version"` (for
  `info`/`list`/`x`/`t` too). `in_bytes` is the total original content size
  (including hardlink path sizes) and `out_bytes` is the container size.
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
(`x` creates the destination directory). Both options are valid for `a` and `x`;
using them with `t`, `info`, `list`, `bench` or `selftest` is a usage error
(exit 2).

On `x`, the same two options extract part of a container (any version).
Excludes prune a matching directory and everything below it; includes match
files, hardlinks and symlinks by their own path, and a directory that matches is
created; directories above a selected entry are kept. A selected hardlink whose
base file is not selected becomes the file itself. If nothing matches, a warning
is printed and the destination is an empty directory. `--max-output` and the
free-space check count the selected files only. On a raw stream the options are
an error (exit 1); on `t`, `list` and `info` a usage error.

#### Metadata policy (`--metadata=MODE`, `--no-metadata`)

- `loly a --metadata=MODE DIR` (or filtered FILE), MODE `none|basic|full`
  (`--metadata=MODE` or `--metadata MODE`; lowercase/case-insensitive values;
  default `none`). `none` emits byte-compatible version 2; `basic` emits
  version 3 storing mtime seconds+nanoseconds and rwx mode bits (dirs may
  keep sticky; setuid/setgid stripped); `full` emits version 3 storing
  `basic` plus numeric uid/gid, hardlink identity, safe relative symlinks and
  `user.*` xattrs where supported. On Windows `full` stores mtime, mode
  (read-only attribute mapping) and NTFS hardlink identity; owner ids and
  xattrs are not stored and symlinks remain skipped with warnings.
- `--no-metadata` is an alias for `--metadata=none` on `a`, and on `x` it
  (or `--metadata=none`) suppresses restoring stored modes/mtimes/owner/xattrs
  while still materializing all entries (files, hardlink links/copies, safe
  symlinks). `--metadata=basic|full` on `x` is a usage error (exit 2); any
  metadata option on `t`, `list`, `info`, `bench` or `selftest` is a usage
  error (exit 2); a bad value is a usage error (exit 2). `--metadata=basic|full`
  requires a directory or filtered file input; with stdin `-` (raw-only for
  `a`) it is a usage error (exit 2). Metadata composes with `--split`
  (v3 containers split into contiguous `.001` parts are read/extracted by
  `x`/`t`/`info`/`list`, including decoder-only builds, with metadata applied
  or suppressed by `--no-metadata`), filters, `--include`/`--exclude`,
  `-n` dry-run and `--json`. Creating a v3 container from stdin is rejected as
  above; extracting/testing/inspecting a v3 container from stdin works through
  the stdin spool (an unsplit v3 stream; split part sets are auto-detected
  only for named `.001` paths). Metadata options are not stored in raw
  streams.
- Creation metadata comes from `lstat`/`llistxattr` (no symlink following).
  Load/extraction applies mode/mtime after content verification (directories
  deepest-first after children), owner/xattr best-effort (`chown` permission
  failures ignored), mode/mtime restore failures become warnings; see the
  version 3 section for the exact format, caps, validation and symlink/hardlink
  extraction policy.

### Extraction (`loly x`)

- Containers are detected by content magic regardless of the input extension.
- Default destination directory: input basename with a case-insensitive
  `.llyc` suffix stripped (`foo.llyc` -> `foo/`); any other suffix gets
  `.out` (`foo.bin` -> `foo.bin.out/`). `-o PATH` with one input names the
  exact extraction directory; with several inputs or `--output-dir=DIR`, the
  default base name is placed inside the given directory.
- One-file containers (0.8.1): when the only entry is a regular file whose
  name is the container name without its suffix, and `-o` is not given, `x`
  writes that file itself (next to the container or in `--output-dir`),
  replacing an existing file only with `-f` and never replacing a folder.
- Destination policy: without `-f` the destination path must not exist (file
  or directory), or it is refused before decoding. With `-f`:
  - existing file or symlink where a folder would go: refused (0.8.1; a
    folder never replaces a file);
  - existing destination directory: merge mode, validated by preflight
    (no symlink components, no file/dir type conflict; for v3 symlinks also
    no target path traversing an existing destination symlink); container
    files replace matching regular files atomically, hardlinks/symlinks are
    moved preserving link identity, missing directories are created,
    directory metadata is applied deepest-first, extra files remain.
- Extraction stages everything into a fresh `.loly-tmp-<pid>-<seq>` directory
  in the destination's parent (so parent must exist). All directory entries
  and implicit parents are created there. Unfiltered file streams are decoded
  directly to a per-file atomic temporary inside staging; filtered entries are
  decoded to memory (bounded by the filter decode cap), inverse-filtered,
  verified against original size and SHA-256, then written atomically into
  staging. Version 3 hardlink entries are linked to their base entry inside
  staging and verified per path by size/SHA-256 (if hardlinking is
  unavailable, content is copied from the verified base file, verified again
  and metadata is applied to each path); symlink entries are created only
  from validated relative targets (unsupported hosts skip with a warning);
  metadata is applied after all content/link checks, directory metadata
  deepest-first before publishing. Only when every entry verifies does
  publishing happen (directory rename without replacement when the
  destination is absent, or the merge/replace paths above). Any error or
  signal removes the staging tree (making read-only staging directories
  writable first); no partial file is ever visible under the destination
  path.
- `--max-output=SIZE` applies to original output sizes: the sum of declared
  original file sizes (including hardlink entry sizes; symlink targets and
  directories contribute 0) must not exceed the limit, each decoded original
  size is checked, and decoded totals are checked. Without the option, `x`
  requires the declared file contents (hardlink paths excluded) to fit in the
  destination's free space and `t` is unlimited (see `docs/CLI.md`). `--threads` is passed to
  each per-entry loly decode. Decoding a filtered container needs the
  embedded OSREP (always present) or the SREP driver
  (`--srep-path`/next-to-loly/PATH).
- `-n/--dry-run` parses and validates the container, checks output policy and
  max-output, decodes every entry through the full filter pipeline to a
  discarding sink (validating original size and SHA-256), and creates neither
  staging directory nor destination.
- Container `x/t --json` adds `"container":true`, entry counts (including
  `symlink_count`/`hardlink_count`), container metadata (version, sizes,
  options, filter fields, `metadata_policy` and `metadata_features`), and the
  usual `in_bytes` (container size) / `out_bytes` (total original bytes).
  Human success lines keep the normal `FILE -> DEST: OK` / `FILE: OK  N B
  decoded` form with a `(container: N entries)` suffix.

### Listing, inspection and testing (`list`, `info`, `t`)

- `loly list FILE...` on a container prints a header line (including
  `filter none|osrep|srep`; v3 appends `, metadata <policy> (<features>)`)
  plus one line per entry (`d  path/`; `f  SIZE B  stored STORED B  path`
  with `  [filter]` for filtered file entries; `l  path -> target` for v3
  symlinks; `h  SIZE B  stored 0 B  path` for v3 hardlinks; v3 entries append
  a compact `[meta: mode ..., mtime ..., uid/gid ..., xattrs ..., hardlink_group
  ...]` suffix). `info` prints the format version, entry counts (symlink and
  hardlink counts when non-zero), total original size, container size,
  manifest size, `filter`, `filter_params`/`filter_version` when non-none,
  `metadata` policy and `metadata_features` (non-none), and recorded encoder
  options.
- `--json` for `info`/`list` adds `container`, `container_version`,
  `entry_count`, `file_count`, `dir_count`, `symlink_count`,
  `hardlink_count`, `original_size`, `stored_bytes`, `manifest_bytes`,
  `filter`, `filter_params`, `filter_version`, `metadata_policy`,
  `metadata_features` (array), `options`; a split-input run also adds
  `"parts": N` (and human output `parts: N`), and `a --split` adds
  `"split_size"`/`"split_parts"`; `list --json` also includes the
  `entries` array (`path`, `kind` = `file|dir|symlink|hardlink`, `size`,
  `stored_size`, `method`, `sha256`, `filter`, `filter_params`,
  `filter_version`, plus for v3 metadata: `mode` (4-digit octal string),
  `mtime_sec`, `mtime_nsec`, `uid`/`gid` when owner feature is present,
  `xattrs` name array when non-empty, `hardlink_group` when non-zero,
  `symlink_target` for symlink entries). v1/v2 containers report
  `container_version: 1|2`, `filter: "none"`, `metadata_policy: "none"` and
  empty filter metadata/feature array.
- `loly t FILE...` on a container validates header/trailer/manifest/bounds,
  including v3 metadata policy/features/fields, symlink targets and hardlink
  groups, and runs every file entry through loly decode + inverse filter +
  original size/SHA-256 verification, writing nothing and mutating no
  filesystem metadata. Hardlink entries contribute their logical size and
  are checked by the manifest group validation (base entry decode verifies
  the shared bytes); `--max-output` counts them. `--stats` reports codec time
  (including the inverse filter stage). `t` never creates symlinks,
  hardlinks, chmod/chown/xattr changes.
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
  On Unix `ListDirectory` includes `faSymLink` so dangling symlinks are
  enumerated via `lstat` and can be validated/skipped with a warning instead
  of being silently dropped.
- Container metadata platform support (v3): on Unix/Linux `full` stores all
  six categories (`mtime` with nanoseconds, rwx/sticky `mode`, `owner`
  uid/gid, `hardlink`, `symlink`, `xattr`); `xattr` uses `listxattr`/
  `getxattr`/`setxattr` for `user.*` only, `mtime` uses `utimensat` (32-bit
  hosts clamp/reject timestamps outside 32-bit `time_t` as best-effort
  warnings), `owner` uses `lchown`. On Windows `full` stores `mtime` at
  NTFS 100ns resolution (`SetFileTime`), `mode` mapped to/from the read-only
  attribute only (no POSIX permission bits or executable bit), and NTFS
  hardlink identity via `GetFileInformationByHandle`/`CreateHardLinkW`; POSIX
  owner ids and xattrs are not stored/applied, and symlink entries in
  containers are skipped with a warning on extraction (creating Windows
  symlinks needs privileges and is not attempted). Hardlink extraction falls
  back to a verified content copy if the host/filesystem cannot link.
  A Linux-created `full` container read on Windows keeps its metadata
  structurally validated and extracts content/hardlinks/directory modes/
  mtimes, skipping its symlinks/xattrs/owner changes with the documented
  best-effort rules.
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
  containers using `srep.exe` as the external driver under Wine 10) and
  round-trips v3 `basic` metadata (mtime) under Wine; see
  `tests/cli/container_smoke.sh` and `tests/cli/srep_smoke.sh` for the Linux
  suites and the release verification notes for Windows in SREP.md/PLATFORMS.md.
  Wine/Z: drive limitations: host Unix symlinks may be exposed as regular
  files/hardlinks to the Windows build (so they are stored as such rather
  than skipped), POSIX mode bits are only the Windows read-only flag on
  extraction, and Windows has no owner/xattr restoration; real Windows
  symlink/reparse handling is not exercised under Wine.

## Limits / future work

- Sequential per-entry encode/decode (no container-level parallel workers yet);
  `--threads` affects each loly codec stream. Embedded OSREP is
  memory-to-memory (`-m6` runs its finder on the calling thread; v6 modes use
  their `threads` parameter for per-block workers); filtered entries are read
  into memory (original + filter output) rather than streamed. SREP is one
  external process or one in-process library call per entry and also stages
  the file in memory/temp.
- Entry selection (`--include`/`--exclude`) is per-entry path globbing only;
  no size/age/content-based excludes and no ACLs. Split volumes
  (`--split` creation and automatic contiguous `.001` part reading for raw
  streams and containers, including decoder-only builds) are supported.
  Streaming stdin/stdout is supported by the CLI for raw streams and for
  container input from stdin (`t -`, `info -`, `list -`, `x - -o DIR` through
  the stdin spool, including v3 metadata containers); container output or
  extraction to stdout (`-o -`) is rejected (exit 2), as is `--split` output
  to stdout and `--metadata` with stdin input. Mixed filters within one
  container are not supported (v2/v3 enforce one filter per container). Both
  OSREP stream formats (v7 `-m6` and v6 `-m0..-m5`) are supported; SREP runs
  from an executable or an in-process shared library (`libsrep.so`/`srep.dll`).
- Metadata policy (v3) stores POSIX rwx+sticky modes, numeric uid/gid, mtime
  only (no atime/ctime/birthtime), `user.*` xattrs only (no ACLs,
  `security.*`/`trusted.*`/`system.*`), hardlinks only among selected regular
  files, and relative symlinks that resolve inside the root; absolute/escaping
  symlinks, special files, Windows owner ids/ACLs/xattrs and Windows symlink
  creation remain out of scope. `--no-metadata` extraction still materializes
  hardlinks/symlinks. V3 containers (including split volumes) round-trip
  through basic/full metadata extraction; the encoder/decoder remains
  sequential per entry.
- Version 1 and 2 containers remain supported for reading; v2 and v3 readers
  reject unknown flags/kinds/methods/filter ids/metadata policies/features and
  metadata mismatches rather than guessing. A future format version may add
  ACLs etc. Solid blocks (version 4) are decoded and encoded one at a time.
