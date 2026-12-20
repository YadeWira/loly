# lolz v22c4b — empirical stream-format notes (WP3)

Scope: black-box probing of the v22c4b stream written by `lolz_x64.exe` and accepted by
`cls-lolz_x64.exe` / `cls-lolz_x86.exe`, using the packaged reference binaries under Wine.
All statements below are tagged `[confirmed]` (reproduced from files/oracle), `[hypothesised]`,
or `[open]`. The entropy/LZ payload internals themselves are intentionally left to WP5–WP8;
this document establishes the container/header framing and its observable validation behavior.

## 0. Method and reproducibility

Oracle wrapper: `/home/forum/git/loly/tools/oracle/oracle.sh` (`pack <in> <out> [opts...]`,
`unpack <in> <out>`), Wine 10.0, prefix `/tmp/loly-wine`, serialized by `flock`.

Important oracle caveat `[confirmed]`:

* `oracle.sh pack <in> <out>` with **no options** passes `-mt1 -d16m` (the wrapper's default).
* If **any** option is passed, `oracle.sh` passes only those options and the packer's own
  defaults apply (`-mt1 -d64m`, block size 32m as printed by a no-arg invocation; however
  `-mt1 -d16m` makes the packer print a block size of 8m, so block size is linked to the
  dictionary setting). Always include explicit `-mt1 -d16m` (or the options under test) when
  comparing streams.
* `-mtb2m` and `-mtb2` are accepted; `-mtb=2m` is silently ignored. Unknown options such as
  `-zzz` are silently ignored (identical output). `-rt2` crashes the packer under Wine
  (exit 5, page fault). `-ldmf temp` is rejected/returns 255 (the ldmf temp path is a
  `CLS.ini` setting, not a packer CLI option).
* Test input sizes are in `inputs/`, scratch outputs in `out*/`, corruption tests in
  `corrupt/`; representative streams are copied to `samples/` (table in §7).
* Under Wine, `cls-lolz_x86/x64.exe` fail with exit 255 when given Unix-absolute paths;
  using paths relative to a cwd works. All decoder tests below used relative paths in
  `/mnt/IA_LAB/agentes/loly/work/wp3/corrupt/`.

Bit numbering used below: bit offset `8*byte + bit_in_byte`, LSB-first within a byte.
All multi-byte integers are little-endian.

## 1. Top-level stream layout `[confirmed]`

Empty (0-byte) input: the packer **crashes** under Wine with an unhandled page fault (exit 5)
and leaves a 0-byte output file; this contradicts the earlier note "empty input -> empty
output" (probably a different invocation/artifact). Non-empty streams are as follows.

For a normal (mode 0 / `-mtt0`, default) stream:

```
offset 0:
  settings/parameters       9 bytes  (72-bit packed fields, §2)
  for each stream s = 0 .. S-1:           S = mt threads from settings (§3)
    if (settings.byte8 & 1):              # ldmf flag, default 1
      uint32 N_s
      N_s bytes  ldmf metadata ("blob")
    byte  A_s                             # observed 0x01, 0x02, 0x04, 0x11
    byte  B_s                             # always 0x00 in every sample
    uint32 V_s                            # length of H_s
    V_s bytes  H_s                        # control/bitstream substream
  then data records for all streams/blocks:
    repeat: uint32 L; L bytes data
    uint32 0                              # terminator / end marker (4 zero bytes)
```

There is no fixed magic string: the first 9 bytes are the packed parameter/settings block.
The default parameter block is the byte sequence
`44 48 28 6e 1f 20 00 00 01` (which looked like a magic in the earlier notes). The first
8 bytes change with model/thread options; byte 8 holds the ldmf/other flags.

Examples (full bytes for small samples):

* 1 byte of zero, default: 39 bytes
  `4448286e1f200000010600000073279103262001000500000044a8430800010000000000000000`
  settings `4448286e1f20000001`, N=6, blob `732791032620`, A=01, B=00, V=5,
  H=`44a8430800`, record L=1 `00`, terminator `00000000`.
* 64 zero bytes, default: 47 bytes
  `4448286e1f2000000107000000b38ce400090620010007000000b10208101108c006000000f0630001280000000000`
  settings `4448286e1f20000001`, N=7, blob `b38ce400090620`, A=01, B=00, V=7,
  H=`b10208101108c0`, record L=6 `f06300012800`, terminator `00000000`.
* 64 zero bytes, `-ldmf0`: 36 bytes
  `4448286e1f20000000010007000000b10208101108c006000000f0630001280000000000000000`
  settings `4448286e1f20000000` (byte8=00, no N/blob), common `010007000000`,
  H `b10208101108c0`, record L=6 `f06300012800`, terminator 4 zeros.
  Note the payload (H + data record) is identical to the ldmf1 stream; only the blob
  section disappears.
* 16384 zero bytes, default: 58 bytes
  `4448286e1f20000001080000002f24a300480d1b82010008000000f0061808314adac00f000000f267670f63f2d228f255b7f2fd0c0000000000`
  N=8 blob `2f24a300480d1b82`, common `010008000000` (A=1,V=8),
  H `f0061808314adac0`, record L=15, terminator 4 zeros.

`[confirmed]` There is **no checksum/CRC field** in the container that we could identify:
every trailing/extra byte appended after the terminator is ignored, and payload bytes can
be altered without any checksum error (the decoder merely produces wrong output or
crashes, §6). The end marker is a zero 32-bit record length.

## 2. The 9-byte settings block `[confirmed layout from option sweeps]`

Bit offsets below are exact observable positions (the block is a packed bitfield; some
fields straddle byte boundaries). Default values are those of the explicit
`-mt1 -d16m` invocation (`44 48 28 6e 1f 20 00 00 01`).

| bits | width | observed meaning | default | packer option / evidence |
|---|---:|---|---:|---|
| 0–3 | 4 | `bm` match-flag rep0-lit context | 4 | `-bm0..6`; value 4 = `0100`; `-bm8` clamps to 6 |
| 4–7 | 4 | `bc` context-mixer o1 context | 4 | `-bc0..6`; value in high nibble of byte 0 |
| 8–11 | 4 | `bll` literal-lo o1 context | 8 | `-bll0..8`; low nibble of byte 1 |
| 12–15 | 4 | `blr` literal-hi rep0lit context | 4 | `-blr0..6`; high nibble of byte 1 |
| 16–19 | 4 | `blo` literal-hi o1 context | 8 | `-blo0..8`; low nibble of byte 2 |
| 20–22 | 3 | `pc` position context (0..4) | 2 | `-pc0..4`; bits 4–6 of byte 2 |
| 23–25 | 3 | `dmY` DXT alpha model Y (0..4) | 4 | `-dmXY`, Y part; bit 23 = byte2 bit7, bits 24–25 = byte3 bits 0–1 |
| 26–27 | 2 | `dmX` DXT color model X (0..3) | 3 | `-dmXY`, X part; byte3 bits 2–3 |
| 28–29 | 2 | unknown/constant | 2 | never changed by tested options; byte3 bits 4–5 = `01` |
| 30 | 1 | `cm` simple context mixer | 1 | `-cm0` clears bit 30 |
| 31 | 1 | `mtt` multithread block mode (0=mode0, 1=mode1) | 0 | `-mtt1` sets bit 31 |
| 32–36 | 5 | unknown/constant | 0x1f | byte 4 low 5 bits always 1 in all samples |
| 37–39 | 3 | unknown/constant | 0 | byte 4 high 3 bits always 0 |
| 40–42 | 3 | `lm` literal model (0..4) | 0 | `-lm1..4` sets value; bits 0–2 of byte 5 |
| 43–44 | 2 | `rt` (0..2 claimed; only 0/1 observed) | 0 | `-rt1` sets bit 43; `-rt2` crashes the packer |
| 45–47 | 3 | dictionary/window class `dcode` (open meaning) | 1 | value 1 (`0x20` byte5) for `-d16m`; value 2 for `-d32m/-d64m/-d128m` on 21 MiB input; inputs ≤4 MiB stayed at 1 for all `-d` values |
| 48–51 | 4 | unknown/constant | 0 | low nibble of byte 6 always 0 |
| 52–55 | 4 | `mt - 1` (thread count minus one) | 0 | byte 6 high nibble; 2→1, 3→2, 4→3, 8→7, 16→15 |
| 56–58 | 3 | block-size code (see §3) | 0 | low 3 bits of byte 7; formula in §3; values 0,1,2,3,7 seen |
| 59–63 | 5 | unknown/constant | 0 | high 5 bits of byte 7 always 0 |
| 64 | 1 | ldmf flag / presence of per-stream blob | 1 | byte 8 bit0; `-ldmf0` clears it and removes N/blob |
| 65–67 | 3 | `gm` raw-graphic model value `2*X + Y` (0..5) | 0 | byte 8 bits 1–3; `-gm01`→1, `-gm10`→2, `-gm11`→3, `-gm20`→4, `-gm21`→5 |
| 68–71 | 4 | unknown/constant | 0 | byte 8 high nibble always 0 |

`[confirmed]` Fields not touching the stream in our tests (decoder does not need/record
them, or they only affect the payload): `-tt`, `-mc`, `-fba`, `-fbb`, `-al`, `-x`, `-ac`,
all `-dt*` detection toggles, `-oh`, `-os`, `-ldl`, `-ldc`, `-lde` on small inputs. Some
of these change the compressed payload/H bytes (e.g. `-dt0` changed V from 16 to 10 on
`mixed64k.bin`) but left the 9-byte settings block unchanged. `-rt1` changed only bit 43.
`-ldmf1/0` changes bit 64 and blob presence; `-mt`, `-mtt`, `-gm`, `-dm`, `-lm`, `-pc`,
`-blo`, `-bll`, `-blr`, `-bm`, `-bc`, `-cm` changed the bits listed.

`[hypothesised]` The unexplained constant bits (28–29 = 2, byte 4 = 0x1f, zero reserved
runs) may be version/model constants or fields for options not exposed on this build.
Decoder mutation tests show byte 4 is ignored (zeroing it on two streams still decoded
identically), while corrupting active model fields (bytes 0–3) on a complex stream
causes a page fault (§6).

## 3. Streams, blocks, uncompressed sizes

### Streams (`mt`, byte 6) `[confirmed]`

Let `S = ((byte6 >> 4) & 0xf) + 1`. The stream contains **S per-stream headers** of the
form `[N/blob if flag bit64][A,B,V,H]` back-to-back, then the data records. Verified for
`-mt1..-mt16` and `-mt4`/`-mtt0`/`-mtt1`:

* `-mt2` on 16384 zeros: two identical stream headers, N=7/blob for 8192-byte chunk,
  V=8, H8 each, then two 9-byte data records, terminator 0.
* `-mt3` on 16384 zeros: three stream headers, blobs take two distinct values
  (`c121e33c582820` and `22289532b0a820`) corresponding to the rounded 5461/5462-byte
  chunks.
* `-mt4` on 16384 zeros: four headers, blob matches the size-4096 blob
  `0080b8351d0c20`, V=8, four data records of 7 bytes.
* `-mt8`/`-mt16`: 8/16 headers respectively; blobs match 2048/1024-byte chunks; 6-byte
  data records each.
* `-mt4` on 35851-byte `mixed64k.bin`: four stream headers (blobs differ for the
  non-equal chunk sizes), then records `[12, 570, 8962, 7095]`; splitting the input into
  four contiguous chunks reproduces the record sizes (first chunk is mostly zeros, later
  chunks contain the random/tail sections).
* `-mtt0 -mt2 -mtb2m` on 6 MiB (`mb6m.bin`, three 2 MiB blocks): two stream headers whose
  blob `940b4e0e30079f49` equals the single-stream blob for size 3,145,728 (6 MiB / 2);
  four data records `[599, 674, 260, 367]` = each stream's 3 MiB chunk split into a 2 MiB
  block + 1 MiB block. `-mtt0 -mt4 -mtb2m` on the same input: four headers, four records
  (each 1.5 MiB chunk < 2 MiB block).

So `[confirmed]`: `mt` splits the input into contiguous balanced chunks (one per stream,
roughly `ceil/floor(n/S)`), and each stream is further split into blocks by the effective
block size. The per-stream blob size/content matches the chunk's uncompressed size
(table in §5). Data records are ordered stream-major then block order within each stream
(`[hypothesised]` ordering for mt>1 based on matching record sizes of the contiguous
chunks; `[confirmed]` count = Σ_s ceil(chunk_s / eff_block)).

### Block size (`byte7`, bits 56–58) `[confirmed formula]`

Observed code = `ceil(B / 2MiB) - 1`, where `B` is the size of the first block
`min(input_size, effective_block_size)`. Values 0,1,2,3,7 observed (3-bit field, max 7
corresponds to 16 MiB; larger block sizes appear clamped to 8/16 MiB in this build):

* input 2 MiB → 0; 2 MiB+1 → 1; 3 MiB → 1; 4 MiB → 1; 4 MiB+1 → 2; 6 MiB−1 and 6 MiB → 2;
  6 MiB+1 → 3; 8 MiB, 12 MiB, 16 MiB, 21 MiB with block ≥8 MiB → 3; block 16 MiB → 7.
* `-mt1 -d16m -mtb2m` on 4 MiB input: code 0 (2 MiB blocks, 2 records).
* `-mt1 -d16m -mtb2m` on 21 MiB input: code 0, 11 records
  `[599,517,516,516,516,516,516,516,516,516,260]` (10 full 2 MiB blocks + 1 MiB).
* `-mt1 -d16m` (default block prints 8m) on 21 MiB input: 3 records
  `[2141,2058,1289]` (8+8+5 MiB); `-mtb16m`/`-mtb32m` with `-d16m` give the same
  8 MiB split under this build (clamped).
* `-mt1 -d64m` (default block 32m) on 21 MiB input: 16 MiB effective block (2 records
  `[1052528,2379]` for the repeated-random input, or `[2141,2058,1289]` for
  `-mtb8m`).
* `-mtt1` changes block size to the dictionary size (and forces `-ldmf0`): with `-d16m`
  on 21 MiB, block code 7 and two blocks 16 MiB + 5 MiB (§4.3).

### Common stream header `[confirmed layout, A meaning open]`

After the optional N/blob: `byte A`, `byte B`, `uint32 V`, then `V` bytes H. `B` was 0 in
every sample. `A` is content-dependent (not merely option-dependent; `[open]` semantics):

| sample / content | options | A |
|---|---|---:|
| zeros, all-zero-like, text, repetitive `A` bytes | default / ldmf0 | 0x01 |
| 64 KiB random repeated (adjacent or separated by gaps), 256 KiB repeated pattern | default / ldmf0 | 0x02 |
| 256 KiB raw random (incompressible) | default / ldmf0 | 0x04 |
| 21 MiB input with long-distance repeat, `-d16m` or `-d64m` | default / ldmf0 | 0x11 |

`[confirmed]` `A=0` on a small valid stream page-faults the decoder; `A=2`/`A=0x11`
substituted into a small zero stream still decoded correctly; `A=2` on `mixed64k` also
decoded correctly. `[open]` Whether A is a bitmask of model/literal modes or a small
enum value.

### `-mtt1` independent-block variant `[confirmed]`

For `-mtt1` (bit 31 = 1, ldmf is forced off by the packer: byte8 bit0=0, and byte7 block
code=7 for 16 MiB block), each block after the first is self-contained with its own
inline control stream:

```
settings 9 bytes
common A, B=0, V0 (uint32), H0 (V0 bytes)       # first block
uint32 L0, L0 bytes data0
for each subsequent block i:
    uint32 V_i, V_i bytes H_i
    uint32 L_i, L_i bytes data_i
uint32 0
```

Verified by comparing 21 MiB zeros packed `-mtt1 -mt2`/`-mt1` (blocks 16 MiB + 5 MiB)
with single-block packs of 16 MiB and 5 MiB:
the 16 MiB H (`f8072a02...3184`, 21 bytes) and data (4199 bytes) equal the 16 MiB
single-block output; the second block is prefixed by `uint32 14`, H
`38021f682334fd48282a64469ec0` (identical to the 5 MiB single-block H), then `uint32
1372` and its 1372-byte data. All other modes (`mt>1`, `-mtt0`) share one H per stream and
just list data records.

## 4. Payload contents and size encodings

### 4.1 Two-part payload per block/stream `[confirmed]`

Each stream header has a `V`-byte `H` substream; after all stream headers come length-
prefixed data records `[uint32 L][L bytes]`, terminated by `uint32 0`. Examples:

| input / options | V | H (hex) | record lengths | data record content |
|---|---:|---|---|---|
| zero 16384, ldmf0/default | 8 | `f0061808314adac0` | 15 | coded bytes, not zero literals |
| zero 65536, ldmf0 | 9 | `f801040404190848c0` | 43 | coded |
| zero 4 MiB, ldmf0 | 10 | `f8074e022201478608c0` | 1112 | coded |
| random 64 KiB, ldmf0 | 14 | `dfaf2b6f9beb1e090b4d07f40fa6` | 65536 | **byte-identical to input** |
| random 1 KiB, ldmf0 | 6 | `c8ad8f108400` | 1000 | **byte-identical to input** |
| random 256 KiB, ldmf0 | 35 | `37aa8b27f0...0decba` | 262144 | **byte-identical to input** |
| text 64 KiB, ldmf0 | 22 | `41adf004...` | 106 | coded |
| `mixed64k`, default | 16 | `0003df46209d972450016c6f1dce2e10` | 16674 | coded |

`[confirmed]` For incompressible inputs the data record is stored raw (equals the input,
L = uncompressed size); the tiny H stream carries the control/metadata needed to emit
it. For compressible inputs both H and the L-byte record are coded; their internal
format is `[open]` for WP5–WP8. The final 4-byte terminator is always `00 00 00 00` in
valid packs. Extra bytes after it are ignored; removing 1–3 bytes of it is tolerated;
changing it to nonzero causes the decoder to look for another record (hangs/crashes).

`[open]` The uncompressed size is **not** stored as a plain integer in the outer header
(the decoder can restore ldmf0 streams without any blob); it is encoded implicitly in
the H/data bitstreams. The blob (§5) provides the ldmf pre-pass metadata, including the
per-stream uncompressed chunk size when ldmf is on.

### 4.2 Multi-block/multi-stream record framing

* Single stream, multiple blocks (`-mt1 -mtb2m`, etc.): one H stream for the stream,
  followed by one `[L][data]` record per block (e.g. 21 MiB zeros with 2 MiB blocks →
  11 records; 6 MiB `mb6m` with 2 MiB blocks → `[599,674,549]`).
* `mt > 1` with mode 0 (`-mtt0`): S stream headers followed by records for each stream's
  blocks (stream-major). Example 6 MiB, mt2, block 2 MiB → 2 headers, 4 records
  `[599,674,260,367]`; 4 MiB, mt2, block 2 MiB → 2 headers, 2 records `[599,599]`.
* Mode 1 (`-mtt1`): independent blocks with inline `[V_i][H_i][L_i][data_i]` as in §3.

## 5. ldmf metadata blob (present iff settings byte8 bit0 = 1)

`[confirmed]` Every stream header starts with `uint32 N` + `N` blob bytes when `-ldmf1`
(default), and omits them when `-ldmf0`. For a stream whose data has **no ldmf long-distance
matches**, the blob is a deterministic function of the stream's uncompressed chunk size
only (same bytes for zero/text/random of the same size; identical across different
threads handling equal-size chunks):

| chunk size | N | blob (hex) |
|---:|---:|---|
| 1 | 6 | `732791032620` |
| 2 | 6 | `668122074620` |
| 4 | 6 | `4800460e8620` |
| 5 | 6 | `4800460ec620` |
| 17 | 6 | `b11d1b398620` |
| 20 | 6 | `b11d1b392620` |
| 24 | 6 | `f13f22390620` |
| 64 | 7 | `b38ce400090620` |
| 1000 | 7 | `a5812207f90620` |
| 16384 | 8 | `2f24a300480d1b82` |
| 65536 | 8 | `ae0fa1013012e3c1` |
| 262144 | 8 | `68089d031800300a` |
| 4 MiB | 8 | `b821dd0c14163a05` |
| 8,000,000 (not power of two) | **9** | `3793e400b840590620` |
| 8 MiB (2^23) | 8 | `ac0fbc10041b10d9` |
| 16 MiB | 8 | `b01554150e081d10` |
| 21 MiB | 8 | `1007737250079f49` |

`[hypothesised]` The blob is itself a bit-packed (LSB-first) size descriptor; variable
length 6/7/8/9 shows it is not a fixed-width integer. For 6-byte blobs the last three bits
of the size appear in byte 4 bits 5–7 in LSB-first order: e.g. sizes 16..20 share
`b11d1b39 ?? 20` with byte4 `06,86,46,c6,26`; sizes 24/30/31 share `f13f2239 ?? 20`
with byte4 `06,66,e6`. Exact bit-level encoding is `[open]` (WP4/WP8 can resolve from
the packer/decoder code).

When ldmf actually emits long-distance matches, the blob grows and carries match data.
Example: `ldmf_21m.bin` (1 MiB random + 19 MiB zeros + same 1 MiB random at distance
20 MiB) packed with `-mt1 -d16m`:

| options | total | N | V | records |
|---|---:|---:|---:|---|
| `-mt1 -d16m` (ldmf1 default) | 1054527 | 211 | 299 | `[1050470, 2059, 1453]` |
| `-mt1 -d16m -ldmf0` | 2102334 | — | 169 | `[1050470, 2059, 1049605]` |
| `-mt1 -d16m -lde1` / `-lde2` | 1054528 | 212 | 299 | `[1050470, 2059, 1453]` |
| `-mt1 -d16m -ldl5` | 1054527 | 211 | 299 | `[1050470, 2059, 1453]` |
| `-mt1 -d16m -ldl12` | 1054776 | 206 | 300 | `[1050470, 2059, 1706]` |
| `-mt1 -d16m -ldc0` | 1054527 | 211 | 299 | same as default |
| `-mt1 -d16m -ldc9` | 1054778 | 209 | 300 | `[1050470, 2059, 1705]` |

Thus `-ldl`/`-lde`/`-ldc` affect only the ldmf metadata blob (and, when matches change,
the affected block's V/data record), not the header bits 0–71. ldmf1 vs ldmf0 payloads
are byte-identical when no matches are found (e.g. 21 MiB zeros); for the long-repeat
sample, ldmf1 reduces the third block record from 1,049,605 to 1,453 bytes while the
first two block records stay identical. `[confirmed]` Corrupting blob bytes on the
ldmf-active 21 MiB stream makes the decoder return exit 255 with a 0-byte output (silent);
flipping a blob bit on a small zero stream was tolerated, while flipping a blob bit on
`mixed64k` (no long repeats) caused a page fault `[hypothesised]` blob bits are read even
when table is empty but some fields are only effective in model paths.

## 6. Magic/field validation and decoder behavior

All tests used small `zero_64` stream (47 bytes: header ends at offset 33; H 26–32;
L field 33–36 = 6; data 37–42; terminator 43–46) and corrupt copies under `corrupt/`.
Decoders were run under Wine x64/x86; "CRASH" means Wine printed an unhandled page fault
and the process had to be killed (no clean exit code; in native Windows this is an access
violation). "rc=0 out=0" is a clean silent failure; no error text was printed for clean
failures. Valid decode prints nothing and exits 0 with byte-identical output on both x64
and x86.

| mutation | x64 result | x86 result / notes |
|---|---|---|
| valid stream | rc0, output identical | rc0 identical |
| append 1/4/0xff bytes after terminator | rc0, output identical (ignored) | same |
| remove 1–3 bytes of 4-byte zero terminator | rc0, output identical | — |
| change terminator to 1 or 0xffffffff | writes output then TIMEOUT (tries another record) | same |
| truncate at 0/1/4/9/12/19/20/25/26/29/32/36/40/42 bytes | mixed: page faults (trunc 1,4,9,12,36); clean rc0 out=0 (8,19,20,25,26,29,32,33); trunc 40/42 hang after writing output | x86 crashed where x64 returned clean on trunc20; other tested cases similar |
| mutate bytes 0–3 (model fields) | **zero64:** all decoded identical (settings not exercised for this simple stream). **mixed64k:** zeroing byte0/1/2/3 gives page faults | — |
| mutate byte4 (0x1f→0) | zero64 and mixed64k decode identical (ignored/unused) | — |
| mutate byte5 high field (0x20→0) | CRASH page fault | — |
| flip byte6 mt-1 nibble on single-stream mixed64k (0→1, i.e. expects mt2) | CRASH | — |
| flip byte7 block code on single-block mixed64k (0→1) | rc0 identical output | — |
| change byte7 block code on 4 MiB 2-block stream (0→3 or7) | CRASH | — |
| byte8 bit0 ldmf flag 1→0 (leaves blob present) | zero64: TIMEOUT; mixed: same as shifting parse | — |
| byte8 gm bit flip (01→09) on mixed64k | CRASH (zero64 was identical) | — |
| A byte 01→02 / 01→11 | rc0 identical output on tested streams | A=0 CRASH |
| B byte 0→1 | rc0 identical | — |
| V wrong (0/1/6/7/8/100) | V0/V1/V8 CRASH, V6 TIMEOUT, V100 rc0 out=0 | x86: V0 CRASH, V100 rc0 out=0 |
| H first byte xor1 | CRASH | — |
| H last byte xor1 | rc0 identical output | — |
| N blob length changed (0→CRASH; 6→rc0 out0; 8/100→TIMEOUT) | as listed | x86: N0 CRASH |
| blob byte bit flips on zero64 | rc0 identical output | — |
| data first byte xor1 | rc0 identical output (zero64) | same |
| data last byte xor1 | TIMEOUT after 0-byte/partial output | — |
| L field changed: 0→rc0 out0; 5/7→rc0 identical; 100→TIMEOUT out64 | as listed | x86: L0 rc0 out0, L100 TIMEOUT |
| thread count mismatch on 2-thread stream (byte6 mt2→mt1/mt4 CRASH; mt2→mt3 rc0 out0) | as listed | confirms mode0 requires same thread count |
| `-mtt1` stream bit31 flipped to mode0 | writes first block then TIMEOUT | — |
| 0-byte file input | TIMEOUT (no output) | — |
| 16/64-byte garbage input | rc0, 0-byte output, no message | — |
| no arguments / missing input file | exit 255, no output | exit 255 |
| ldmf-active 21 MiB stream with any blob byte zeroed/xored, or blob swapped from `-lde2` (same payload, N changed 211→212) | exit 255, 0-byte output (silent) | — |

Summary `[confirmed]`: there is no robust error reporting in these decoders. Malformed
structural lengths routinely crash the process (Wine page fault) or hang, while some
corruptions return exit 0/255 with a 0-byte output and no diagnostics. There is no
integrity check over payload bytes and extra trailing data is ignored; however some
header fields (model bytes on complex data, thread count, block code, ldmf blob on
ldmf-active streams) are trusted and wrong values can crash or fail.

## 7. Representative samples

All under `/mnt/IA_LAB/agentes/loly/work/wp3/samples/` (sha256 manifest in
`samples/sha256.txt`; inputs under `inputs/`). Input hashes (sha256):

* `zero_1.bin` `6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d`
* `zero_5.bin` `8855508aade16ec573d21e6a485dfd0a7624085c1a14b5ecdd6485de0c6839a4`
* `zero_64.bin` `f5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4b`
* `zero_16384.bin` `4fe7b59af6de3b665b67788cc2f99892ab827efae3a467342b3bb4e3bc8e5bfe`
* `zero_262144.bin` `8a39d2abd3999ab73c34db2476849cddf303ce389b35826850f9a700589b4a90`
* `zero_8000000.bin` `6506614505e113daab08b3f894ca46d4d61867c7b007c413b47a669abe8aae67`
* `mixed64k.bin` `e9ddc820fa7a0be8e450dedde4fb82d042c9591f9feb9a9e12fd76948f62f21e`
* `mb6m.bin` `6dc23f50d8d539da3ce63446a33b262fd905dab84a12701a1b4913e524f7bb52`
* `zero_22020096.bin` `e5699dfba328f8ea58f0cec082bb38bd21137651b3c01e3a14cc62cbca2697ff`
* `ldmf_21m.bin` `7829a6dbda50fb1e78fde2b3e718c9c34f6d5fbaf08fbd1bcfb162bc61a3fe06`
* `pat_rand256k.bin` `71222dc14e5040f1e1619ac089227bb3609db87dd040189d40312d2b551e5035`
* `pat_dup64_adj.bin` `f93d645c06c3aef81bb0c331d46339188f39e847fa8f2f0d38c7e396a31f3deb`
* `pat_text256k.bin` (actually 90000 bytes) `9d06cf6f06bb443f9d68b585be0e11b1b6886a1893ce123db578218033a9ea39`

| sample file | source input | options | size | sha256 (short) | header / structure summary |
|---|---|---|---:|---|---|
| `z1_default.lolz` | `zero_1.bin` | default (`-mt1 -d16m`) | 39 | `29eb20749e8f2c67` | `4448286e1f20000001`; N6 blob `732791032620`; A1 V5 H `44a8430800`; rec[1] |
| `z5_default.lolz` | `zero_5.bin` | default | 43 | `ab2f7f176440d9b2` | N6 blob `4800460ec620`; A1 V5; rec[5] |
| `z5_ldmf0.lolz` | `zero_5.bin` | `-ldmf0` | 33 | `37b69c2e9803f103` | byte8=00; no blob; A1 V5; rec[5] |
| `z64_default.lolz` | `zero_64.bin` | default | 47 | `fde56f19aa0b8d86` | N7 blob `b38ce400090620`; A1 V7 H `b10208101108c0`; rec[6] |
| `z64_ldmf0.lolz` | `zero_64.bin` | `-ldmf0` | 36 | `122642341be04066` | no blob; same A/V/H/rec |
| `z16384_default.lolz` | `zero_16384.bin` | default | 58 | `101e31ce0721c870` | N8 blob `2f24a300480d1b82`; A1 V8; rec[15] |
| `z16384_ldmf0.lolz` | `zero_16384.bin` | `-ldmf0` | 46 | `4295427fee6e88de` | no blob; A1 V8; rec[15] |
| `z262144_default.lolz` | `zero_262144.bin` | default | 166 | `295f5c4fe6b2bd20` | N8 blob `68089d031800300a`; A1 V9; rec[122] |
| `z8000000_default_N9.lolz` | `zero_8000000.bin` | default | 2100 | `9abe6fff9f0071ca` | N=9 blob `3793e400b840590620`; A1 V15; rec[2049] |
| `mixed64k_default.lolz` | `mixed64k.bin` | default | 16725 | `4037c83119713637` | N8 blob `ac08c9016039c620`; A1 V16; rec[16674] |
| `mixed64k_ldmf0.lolz` | `mixed64k.bin` | `-ldmf0` | 16713 | `67829e19ea6a59e2` | no blob; identical payload to default |
| `mixed64k_mt4.lolz` | `mixed64k.bin` | `-mt4` (defaults) | 16774 | `dd517f5dd76bc8da` | byte6=0x30; 4 stream headers; rec[12,570,8962,7095] |
| `mixed64k_mtt0_mt2.lolz` | `mixed64k.bin` | `-mtt0 -mt2 -mtb2m` | 16710 | `9dd54a5d893b7544` | byte6=0x10; 2 stream headers; rec[574,16057] |
| `mb6m_mt1_mtb2m.lolz` | `mb6m.bin` | `-mt1 -mtb2m` | 1903 | `928627e23e17386f` | byte7=0; one stream; V38; rec[599,674,549] |
| `mb6m_mtt0_mt2_mtb2m.lolz` | `mb6m.bin` | `-mtt0 -mt2 -mtb2m` | 2012 | `d3e1c41efeda4b65` | byte6=0x10; 2 headers (blob=3MiB); 4 rec[599,674,260,367] |
| `z21m_mtt1_mt1.lolz` | `zero_22020096.bin` | `-mt1 -d16m -mtt1 -mt1` | 5637 | `8b114d694c47f4c4` | byte3=0xee (bit31), byte7=07, byte8=00; V21,H21; rec0 L4199; then inline `V1=14,H1`, `L1=1372` |
| `ldmf21m_d16m_default.lolz` | `ldmf_21m.bin` | `-mt1 -d16m` | 1054527 | `140b4b2583a4987d` | N211 match blob; A=0x11 V299; rec[1050470,2059,1453] |
| `ldmf21m_d16m_lde2.lolz` | `ldmf_21m.bin` | `-mt1 -d16m -lde2` | 1054528 | `a737c6ca0a988ccb` | N212 blob; same V299/recs as default |
| `ldmf21m_d16m_ldl12.lolz` | `ldmf_21m.bin` | `-mt1 -d16m -ldl12` | 1054776 | `e5bea8850deae70f` | N206 blob; V300; rec[1050470,2059,1706] |
| `ldmf21m_d16m_ldmf0.lolz` | `ldmf_21m.bin` | `-mt1 -d16m -ldmf0` | 2102334 | `be9560181c7ce926` | no blob; A=0x11 V169; rec[1050470,2059,1049605] |
| `rand256k_default.lolz` | `pat_rand256k.bin` | default | 262214 | `0d6b22c3c834188f` | A=0x04 V35; rec[262144] byte-identical input |
| `dup64_adj_default.lolz` | `pat_dup64_adj.bin` | default | 65705 | `076378d23a2e5ddc` | A=0x02 V37; rec[65633] |
| `text90k_default.lolz` | `pat_text256k.bin` (90000 B) | default | 178 | `384333475bc28008` | A=01 V22 H22; rec[121] |

Sample sha256 full values are in `/mnt/IA_LAB/agentes/loly/work/wp3/samples/sha256.txt`.

## 8. Open questions / follow-ups

1. `[open]` Exact semantics and bit-level encoding of the per-stream ldmf blob
   (size descriptor + long-match table). We established length/content rules and
   option effects, but not the full grammar (WP4/WP8 should decode from packer/decoder).
2. `[open]` Meaning of common header `A` (0x01/0x02/0x04/0x11) and the `dcode` field
   (bits 45–47: 1 vs 2 with dict/input sizes). Also why `-d32m/-d64m/-d128m` collapse to
   the same code 2 on 21 MiB.
3. `[open]` Exact effective-block-size clamp interaction between `-mtb`, `-d` and
   `-mtt1` (observed 8 MiB cap with `-d16m`, 16 MiB with `-d64m`/mtb32, and mtt1 block =
   dict capped at 16 MiB; more sizes/options needed).
4. `[open]` Internal semantics of H vs data-record streams (WP5–WP8), including whether
   all uncompressed lengths are coded inside H/data and where block uncompressed sizes
   live when ldmf is disabled.
5. `[hypothesised]` Record ordering for mt>1 multi-block streams (stream-major inferred
   from sizes; no decoder-side permutation test performed) and exact chunk rounding at
   thread boundaries (blob values prove rounded sizes differ by ≤1 byte).
6. `[open]` Native Windows behavior of corrupted streams (Wine shows page faults/timeouts;
   the VMs could determine real exit codes/exception dialogs), and whether any hidden
   checksum exists for very large/ldmf streams (blob-corrupt 21 MiB returned clean 255).
