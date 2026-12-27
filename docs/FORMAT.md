# The lolz v22c4b stream format

This describes, at the level of behaviour, the stream that loly reads and writes,
for people who want to interoperate with it. It is an unofficial description
written from loly's own source. lolz was written by ProFrager and has no published
specification.

It is **not complete enough to write a decoder on its own**. Exact constants,
tables, model layouts and several arithmetic details are only in the source; the
[gaps are listed at the end](#what-this-document-does-not-cover). Where this text
and the source disagree, the source is what has been tested.

| Topic | Source (`src/c/`) |
|---|---|
| Settings header | `dec/lzdec.c`; written by `lolz_enc_stream.c` |
| Container framing | `dec/lzdec.c` |
| Entropy coder | `dec/entropy.h`; `lolz_rans.c` (encoder) |
| Chunks and LZ tokens | `dec/lz.c` |
| Special data models | `dec/sample.c`, `dec/texture.c` |
| Long-distance matches | `dec/far.c`, `lolz_enc_ldmf.c` |
| Constant tables | `lolz_tables.c` |

All integers in the framing are little-endian. There is no magic number, no stored
total size and no checksum: the stream starts directly with the settings.

## Settings header (9 bytes)

Read bytes 0-3 as a 32-bit word `w0`, bytes 4-7 as `w1`, then byte 8. Bit 0 is
the least significant bit.

| Field | Bits | Accepted values | Meaning |
|---|---|---|---|
| `bm` | w0 0-3 | 0-6 | bits of the byte at the most recent reused distance used by the second match-class model (`cm` = 1) |
| `bc` | w0 4-7 | 0-6 | context bits for the mixer weights |
| `bll` | w0 8-11 | 0-8 | context bits for the low literal nibble |
| `blr` | w0 12-15 | 0-6 | context bits taken from the byte at the most recent reused distance |
| `blo` | w0 16-19 | 0-8 | context bits for the high literal nibble |
| `pc` | w0 20-22 | 0-4 | initial position context: mask `2^pc - 1` |
| `dmY` | w0 23-25 | 0-4 | DXT5 alpha endpoint model; 4 selects adaptively |
| `dmX` | w0 26-27 | 0-3 | DXT colour endpoint model; 3 selects adaptively |
| (fixed) | w0 28-29 | bit 28 = 0, bit 29 = 1 | |
| `cm` | w0 30 | 0-1 | two-model mixing on or off |
| `mtt` | w0 31 | 0-1 | threading layout, see below |
| `rd` | w1 0-7 | 0x1F, or any value if `rt` = 1 | size of the rolz history |
| `lm` | w1 8-10 | 0-4 | validated; the decoder does not otherwise use it |
| `rt` | w1 11-12 | 0-2 | 1 enables rolz matches; loly does not decode rolz-only mode (2) |
| `dict` | w1 13-19 | 1-127 | dictionary size in units of 16 MiB |
| `mt` | w1 20-23 | | number of streams minus one |
| `block` | w1 24-31 | | block size = (value + 1) x 2 MiB |
| `ldmf` | byte 8 bit 0 | | long-distance match data present |
| `gm` | byte 8 bits 1-3 | 0-5 | raw graphic models: `gm = 2X + Y`, see below |
| (fixed) | byte 8 bits 4-7 | 0 | |

## Container layout

There are two layouts, chosen by `mtt`.

### `mtt` = 0: parallel streams

`S = mt + 1` independent decoder states. After the settings come `S` stream
headers, then the data records.

```
settings                        9 bytes
repeat S times:
    if ldmf:  u32 N, N bytes    long-distance data (the "blob")
    u16  buffer size            largest record of this stream, in 64 KiB units, rounded up
    u32  V, V bytes             header stream of this stream
repeat:
    u32  L, L bytes             data record
u32 0                           terminator
```

- Record number `i` (from 0) belongs to stream `i mod S`.
- The output is the decoded records concatenated **in file order**. loly's encoder
  hands input to the streams in rounds of one block each, splitting the last
  partial round among them.
- A record longer than the buffer size of its stream is rejected.
- loly stops at the zero length and ignores anything after it. After at least one
  record, it also accepts a terminator cut short to 1-3 zero bytes. A missing
  terminator is an error in this layout.
- At the terminator every stream must have reached its end mark, a raw chunk of
  size 0 in its header stream (below).  A stream whose last block was short has
  read it as the end of that record; after a full last block it is the next
  chunk header.  loly and lolz write it in every stream; without the check a
  file cut at a record boundary and padded with zeros would pass as complete.
- Each stream keeps its dictionary, models, header stream and long-distance state
  from one record to the next. Streams share nothing.

### `mtt` = 1: independent blocks

```
settings                        9 bytes
u16  buffer size                one value for the whole file
repeat:
    u32  V, V bytes             header stream of this block
    u32  L, L bytes             data record
u32 0                           terminator
```

Every block starts from a fresh state. There is no long-distance data.  As in
`mtt` = 0, loly also accepts a terminator cut short to 1-3 zero bytes after a
block and rejects a missing one.  A file with no block is accepted only when the
buffer size is 0 (empty input).  There is no end mark beyond that: a file cut
after a whole block and followed by zeros cannot be told from a complete one.

## Blocks, records and chunks

A data record holds one block: the payloads of its chunks, back to back. What
those chunks are is not written in the record but in the stream's header stream, a
rANS stream that runs on across all records of the stream.

For each chunk the header stream codes:

1. **Type.** A flag for "same as the previous chunk"; otherwise a 16-ary symbol,
   with an escape to a second one, mapped to a type number.
2. **A**, the decoded size.
3. **B**, the payload size in the record (not coded for raw chunks, where B = A).
4. **C**, a row width, only for types that have one.

Integers are coded as a zero flag, then the bit length (16-ary, with an escape),
then the bits below the leading one through a binary tree model.

A raw chunk copies A bytes from the record to the output; a raw chunk of size 0
ends the record. A record also ends when the chunks have produced one block size.
Every other chunk payload is its own rANS stream, at least 4 bytes long.

| Type | Content |
|---|---|
| 0 | general data |
| 1-4 | raw samples of 1, 2, 3, 4 bytes (images, audio and similar) |
| 5, 6, 7 | DXT1, DXT3, DXT5 blocks |
| 8 | reserved; no special model |
| 12-15 | general data with position contexts of period 2, 4, 8, 16 |
| 0x10-0x13 | further position-context variants without special models |
| 0x20-0x24 | floating-point contexts; no special models |
| 0x3E | type detection off: literals and matches only |
| 0x3F | raw |

C times the type's unit (the sample width for types 1-4; 2, 4 and 4 bytes for
types 5-7) is the byte offset back to the previous row. C = 0 means no row.

## Entropy coder

Byte-wise rANS with a 32-bit state.

- The first 4 bytes of a stream are the initial state.
- After each symbol, while the state is below 2^23, shift it left 8 bits and add
  the next byte.
- **Binary symbols** use a 16-bit probability of a zero, with 14, 15 or 16 bits of
  precision depending on the model, and shift-based adaptation.
- **Multi-symbol models** (4, 7, 8, 9, 16 or 32 symbols) are cumulative frequency
  tables with total 2^15. The state's low 15 bits select the symbol; standard rANS
  update follows. Adaptation moves every boundary a fraction (1/2^k) of the way to
  a fixed target set that depends on the decoded symbol.
- **Mixed symbols** (16-ary, when `cm` = 1) decode from a weighted average of two
  cumulative tables. Both tables adapt to the symbol, and the weight moves towards
  the table that gave the symbol the higher probability.
- **Raw bits** are the low bits of the state, which is shifted right and
  renormalised.

## LZ tokens

Each stream has a ring dictionary of `dict` x 16 MiB, initially zero. At each
position of a chunk:

1. The context is chosen by the chunk type and the position in the chunk under the
   type's period mask.
2. A binary symbol, conditioned on that context and a 16-value token-history state,
   says whether this is a **match**.
3. If not, and the context has a special model, a second binary symbol says whether
   this is a **special token**. Otherwise it is a **literal**. The
   floating-point contexts (0x20-0x24) also code this second symbol, although
   they have no special model and it is always zero.

The period mask is the one of the current chunk type. Type 0x3E has none of its
own and keeps the previous chunk's (`2^pc - 1` at the start of a stream).

### Literals

Two 4-bit symbols, high nibble first. The high nibble is conditioned on the context
and top bits of the byte found at the most recent reused distance. The low nibble is
conditioned on the high nibble (or, when it equals the high nibble of that reference
byte, on the reference byte's low nibble). With `cm` = 1 each of the two is mixed
with a model on the previous byte.

### Matches

A 16-ary class selects the form:

| Class | Distance | Length |
|---|---|---|
| 0 | most recent reused distance | 1 |
| 1 | new, 1-64 | 2 |
| 2 | new, coded | 3 or 4 |
| 3 | new, coded, wider range | 5 and up |
| 4-9 | a fixed history slot per class | 3 and up |
| 10 | a history slot named by a further symbol | 3 and up |
| 11 | rolz (only when `rt` = 1) | 2 and up |
| 12-15 | history slots 0-3 | 2 |

Coded distances are a slot symbol followed by up to two more symbols, raw bits and
a final bit. Long lengths use a symbol below 8 directly, or add a second symbol
that selects a range plus raw bits.

The distance history has 22 entries. The first 17 are move-to-front entries for
distances that have been **reused**. A **new** distance (classes 1, 2, 3 and 11)
does not go to the front: it enters a short queue in the last five entries, and
moves to the front only when a later token picks it from there. Literals, special
tokens and long-distance copies leave the history alone.

A match may overlap its own output, and may not run past the end of its chunk.

### rolz

For each value of the previous byte the decoder keeps the most recent dictionary
positions that followed it, `(rd + 1) x 2048` of them. A class 11 token codes a
length and an age in that list, instead of a distance. Literals, matches, raw
chunks and DXT special tokens add to the lists; raw-sample special tokens and
long-distance copies do not.

### Quirks a compatible decoder must reproduce

These come from how the original programs write memory, and later data can refer
to the affected bytes:

- After a 3-byte raw-sample token one extra dictionary byte is zeroed, and after a
  6-byte DXT5 alpha-index token two are. They are not output, and the write does
  not wrap at the end of the dictionary.
- With `rt` = 0, a match whose source crosses a 16 MiB boundary in the older part
  of the dictionary can leave up to 15 stray bytes after the match.

## Special tokens

A special token produces several bytes from a dedicated model that uses the data
already decoded and, when C is not zero, the previous row.

| Model | Output | Used by types |
|---|---|---|
| DXT5 alpha endpoints | 2 bytes | 7 |
| DXT5 alpha indices | 6 bytes | 7 |
| DXT colour endpoints | 4 bytes | 5, 6, 7 |
| DXT colour indices | 4 bytes | 5, 6, 7 |
| DXT3 explicit alpha | 8 bytes | 6 |
| raw sample, 1 to 4 bytes | one sample | 1-4 |

The alpha and colour endpoint models exist in several variants. `dmY` and `dmX`
fix one, or select **adaptive** mode: the token is decoded with the current
variant, the decoder computes what each other variant would have cost for the same
output, and a small stored counter switches variants when another keeps being
cheaper. The cost estimates come from a fixed table and also feed model updates, so
a decoder has to reproduce them exactly.

For raw samples, `X = gm >> 1` chooses variant 0, variant 1 or (2) the same kind of
adaptive selection between them. `Y = gm & 1` additionally trains the models on the
samples skipped since the last raw token of that width (up to a fixed limit) before
decoding the next one.

## Long-distance matches (ldmf)

When the `ldmf` bit is set, each stream of an `mtt` = 0 file carries a blob
describing copies from further back than the dictionary. It is a rANS stream (the
first 4 bytes are the initial state) with its own models.

- It opens with a few setup values, then codes a sequence of descriptors. A
  descriptor is three numbers: how far the source position advances, how far the
  destination lies beyond one dictionary size from the source, and the length.
- A descriptor can be coded in full, partly copied from an earlier one, or as a run
  repeating earlier ones. An end command closes the list.
- Sources only move forward. The decoder saves each group of source ranges aside
  while they are still in the dictionary, and keeps the pending copies ordered by
  destination.
- When the output position of the stream reaches a destination, the saved bytes are
  written before the next token is decoded. The token-history state changes; the
  distance history does not.

Descriptors allow lengths up to 65535, but the original decoder fails on pieces
longer than 32767, so loly's encoder stays at or below that.

## Robustness

The format carries no integrity check, so damaged input can decode to wrong data
without any error. loly rejects what it can detect (bad settings, truncation,
rANS underrun, oversized records, tokens past the end of a chunk, invalid
long-distance data). Use an outer checksum when integrity matters; loly's
[container](CONTAINER.md) is a separate format that wraps streams of this one.

## What this document does not cover

Read the source for these; an independent decoder needs all of them.

- The constant tables: chunk type mapping, context rows and period masks,
  token-history transitions, history slot selection, code ranges, adaptation
  targets and the cost table.  `lolz_tables.c` computes those that follow a
  formula and lists the rest.
- How many models of each kind exist, their initial values, adaptation rates,
  precisions and exactly which context selects each one.
- The internals of every special data model, including prediction, weights, cost
  calculation and the thresholds of adaptive selection. This is the largest part of
  the decoder.
- The exact coding of chunk headers, lengths, distances and ldmf descriptors.
- The encoder's choices (type detection, parsing, chunking). They do not affect
  decoding.
- Compatibility has been checked for the features loly exercises. Floating-point
  chunk types and rolz-only mode are not implemented as distinct models.
