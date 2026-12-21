# lolz v22c4b differential test corpus and harness (WP10)

This directory contains the **differential test corpus** for the lolz v22c4b
format and a runner that checks any decoder implementation against outputs
produced by the original v22c4b packer (`tools/oracle/oracle.sh`, Wine).
It is independent of the encoder/decoder implementations: the same fixtures
must pass for `tools/ref/lolz_refdec.py`, the FPC+C `loly` binary (`build/loly d`)
and any other decoder.

Files:

| path | purpose |
|---|---|
| `gen_corpus.py` | deterministic input generator + oracle packing + mutation builder + manifest writer/verifier |
| `fixtures/manifest.json` | machine-readable fixture metadata (hashes, sizes, options, features, notes) |
| `fixtures/manifest.tsv` | same metadata as tab-separated text (used by `oracle_ref.sh`) |
| `fixtures/inputs/*.bin` | committed deterministic inputs (also the expected decoder outputs) |
| `fixtures/packed/*.lolz` | committed `.lolz` streams: oracle-packed valid fixtures and derived edge/malformed fixtures |
| `run_diff.sh` / `run_diff.py` | differential runner: decodes every selected fixture with a candidate decoder and compares byte-for-byte |
| `oracle_ref.sh` | verifies fixtures are reproducible with the original oracle (repack, mutation replay, unpack) |

Current corpus: **129 fixtures** total — **112 committed core fixtures**
(64 oracle-packed valid streams: 61 `exact` + 3 `safe` for the `-lm1`,
`-lm4` and `-rt1` original-decoder defect streams; 6 tolerated edge; 42
malformed; 28 deterministic inputs, ~2.0 MB committed) and **17 transient
large fixtures** (14 `exact` valid + 2 `fail` + 1 `safe` malformed; packed
streams ~15 MB under the work directory, inputs regenerated on demand).
`manifest.json`/`manifest.tsv` list every fixture including large ones, so
`run_diff.sh --all` knows what to test.

Reference binaries are **not** included in the repo; they stay under
`/mnt/IA_LAB/agentes/loly/ref/`.  Large fixtures are **not** committed: their
packed streams and metadata live transiently under
`/mnt/IA_LAB/agentes/loly/work/wp10/corpus/` (override with `--work-dir` or
`$LOLY_TEST_WORK`); their deterministic inputs are regenerated on demand.
`tests/cli/` belongs to WP11 and is not touched here.

## Quick start

```sh
# run all committed core fixtures (valid + edge + malformed)
tests/run_diff.sh python3 -I tools/ref/lolz_refdec.py

# once the FPC+C binary exists (decoder subcommand d, legacy-compatible args)
tests/run_diff.sh build/loly d

# fast subset (26 representative core fixtures)
tests/run_diff.sh --quick -- python3 -I tools/ref/lolz_refdec.py

# include transient large fixtures (>2 MiB, 6 MiB, >16 MiB, 21 MiB ldmf)
tests/run_diff.sh --all -- python3 -I tools/ref/lolz_refdec.py

# options: --fixtures-dir DIR, --manifest FILE, --work-dir DIR, --timeout SEC,
#          --filter REGEX, --fail-fast, --list, --verbose
tests/run_diff.sh --help
```

The decoder command prefix is invoked as:

```text
<decoder-cmd...> <packed.lolz> <output.bin>
```

(absolute paths; the candidate is expected to create the output file).  The
runner copies each fixture into a private temp directory first, applies a
per-fixture timeout (default 60 s for core, 600 s for large), and reports
`PASS`/`FAIL` per fixture plus a summary.  Exit status is 0 iff all selected
fixtures pass; any mismatch, timeout, crash, unexpected success or missing
output makes it nonzero.

### Expected behavior (`expect` field)

| expect | applies to | PASS condition |
|---|---|---|
| `exact` | valid core/large fixtures and tolerated edge cases (trailing bytes, 1–3 missing terminator bytes) | exit 0, output file exists, and bytes are **identical** to the expected input |
| `fail` | structural malformed fixtures (truncations, bad header lengths, missing streams, corrupt blob on ldmf-active stream, garbage) | **clean** nonzero exit (`1..123` or `255`), no timeout and no signal/crash; no requirement on partial output |
| `safe` | ambiguous corruptions where a valid stream has no checksum (e.g. model-context bytes zeroed, H/bitstream or blob bit flips), plus the `-lm1`/`-lm4`/`-rt1` streams whose own original decoder crashes/hangs | clean nonzero exit **or** exit 0 with byte-identical output.  Never timeout/crash and never silently emit wrong output |

Signal termination (`rc < 0`) or timeout always fails, as do `0` on `fail`
fixtures and `0` with wrong output on `safe` fixtures.

## Corpus coverage

The corpus is generated deterministically by `tests/gen_corpus.py` (SHAKE-256
for pseudo-random bytes, fixed formulas for text/structured/executable-like/
raster/DXT content; no dependency on external files).  The committed manifest
records the input and packed SHA-256/size for every fixture.

### Sizes

| size | fixtures / inputs |
|---|---|
| 0 bytes | `core_sz_0_zero_ldmf0` (23-byte stream), `core_sz_0_zero_mtt1` (15-byte stream), `core_sz_0_zero_mt2_ldmf0` (33-byte two-stream) — empty input packs successfully with `-ldmf0` or `-mtt1` and the original decoder outputs 0 bytes; default `-mt1 -d16m` (ldmf1) **crashes the packer** (exit 5).  Also malformed empty `.lolz` (`mal_z64_trunc0`) must fail cleanly. |
| 1, 2, 15, 16, 63, 64, 100 bytes | `core_sz_*_zero` default (`-mt1 -d16m`) — header size classes around 1/63/64 boundaries |
| 4 KiB, 16 KiB, 64 KiB | `core_sz_*_zero`, plus content types at 16 KiB / 64 KiB |
| >2 MiB | `big_2m1_zeros_*` (2,097,153 bytes) — block-size code 1; single- and two-stream |
| 6 MiB | `big_6m_mixed_*` — multi-block (`-mtb2m`) and two-stream variants |
| >16 MiB | `big_16m1_zeros_*` (16,777,217 bytes) — default 8 MiB multi-block, `-mtt1` 16 MiB inline blocks, `-mt2` multi-stream |
| 21 MiB | `big_ldmf_long_*` (22,020,096 bytes = 1 MiB random + 19 MiB zeros + repeated 1 MiB at 20 MiB distance) — ldmf long-distance match path |

Large fixtures are generated and packed in the transient work directory; the
committed repo only carries their manifest entries and deterministic input
recipe.

### Content types

| content | committed inputs / fixtures | detection notes (verified with WP7 stream parser) |
|---|---|---|
| zeros | all `zero_*` size inputs | o1 / literal model; raw stored H path for tiny/zeros |
| one-byte repeat | `onebyte_16k` (0xA5) | o1 model |
| text | `text_16k`, `text_64k` | o1/pos-mod detection |
| random | `random_16k`, `random_64k` | incompressible; raw-stored chunk data (type 0x3f / record equals input) |
| structured binary | `structured_16k`, `structured_64k` | record table with counters/tags |
| ELF/EXE-like bytes | `exe_16k` (MZ/PE + x86-like call/ret patterns), `elf_16k` (ELF64 header + x86-64-like patterns) | synthetic, deterministic |
| mixed | `mixed_64k` | zeros/text/structured/random/onebyte/exe sections; multi-chunk stream (observed types 0, 14, 0) |
| raw 8-bit raster | `raw8_32k` (64×512 slope) | type 1 chunks with width aux hints |
| raw 16-bit raster | `raw16_32k` (128×128) | type 2 chunk, aux width hint 127 |
| raw 24-bit raster | `raw24_48k` (128×128) | type 3 chunk |
| raw 32-bit raster | `raw32_64k` (128×128 RGBA) | type 4 chunk |
| DXT1 texture | `dxt1_32k` (256×256 synthetic blocks encoded from a smooth RGB image) | type 5 chunk (DXT1) |
| DXT5 texture | `dxt5_16k` (128×128, alpha gradient) | type 7 chunk with width aux hint 128 |
| DDS-like DXT1 | `dds_dxt1_8320` (128-byte `DDS ` header + 128×128 DXT1 body) | type 5 chunk covering header+body |
| long-distance repeat | `big_ldmf_long` | 1 MiB random at offset 0 repeated after 19 MiB zeros; ldmf active with `-d16m` (header byte A=0x11 in WP3's equivalent sample) |

### Options matrix

Every oracle fixture passes explicit options (never the wrapper's no-option
default, which differs from `-mt1 -d16m` when any option is given).

* default: `-mt1 -d16m` (all default content/size fixtures)
* `-mtt1` (mode 1 independent blocks; ldmf forced off, inline per-block headers)
  on `mixed_64k`, `random_64k`, and large `big_16m1_zeros`
* `-mt2 -mtt0 -mtb2m -d16m` (mode 0, 2 threads, 2 MiB blocks) on `mixed_64k`,
  large `big_2m1_zeros` and `big_6m_mixed` (4 round-major records)
* `-mt4`, `-mt8` on `mixed_64k` (stream/thread-count header encoding, round-robin records)
* `-ldmf0` on `mixed_64k` and large `big_ldmf_long`; explicit `-ldmf1` on `mixed_64k`
* ldmf variants `-ldl5`, `-lde2`, `-ldc9` on `mixed_64k`; `-lde2`, `-ldl12`,
  `-ldc9` on large ldmf-active `big_ldmf_long` (blob/match-table differences)
* `-dt0` and `-dt1`: on `mixed_64k`, `dxt1_32k`, `raw16_32k`; plus `-dt0 -pc0` on `mixed_64k`.
  **Important oracle defect:** `lolz_x64.exe` packs `-dt0` streams normally (chunk type
  `0x3e`, the no-detection pseudo type), but the original `cls-lolz_x64.exe` decoder
  page-faults (Wine `rc=5`) when decoding *any* of them (tested with `-cm0`, `-ldmf0`,
  `-mtt1`, `-d64m`).  These fixtures are therefore `expect=exact` (expected output is the
  input, per the packer's contract and WP7's fixed model list `0x0f..0x1e` for `dt=0`),
  the manifest marks them `oracle_unpack: "crash"`, and `oracle_ref.sh` skips the
  original-decoder unpack check for them.  A conforming `loly` decoder should decode
  type-0x3e chunks correctly rather than reproducing the original crash.
* `-cm0` and `-cm1`: on `mixed_64k`, plus `-cm0` on `zero_64k` (alternate cm=0 decoder path)
* `-d16m`: in every option list; dictionary/block-size interaction covered by large
  fixtures (8 MiB block cap with `-d16m`, `-mtb2m`, `-mtt1` 16 MiB block code 7)
* `-dmXY` values: `-dm04`, `-dm23` on DXT1; `-dm32` on DXT5
* `-gmXY` values: `-gm01`, `-gm21` on raw16; `-gm10` on raw8; `-gm11` on raw24;
  `-gm20` on raw32 (raw-graphic model selector)
* model/parser/other options: `-lm1`, `-lm4`, `-pc4`, `-bc0 -bm1 -blo2 -bll3 -blr1`,
  `-rt1`, `-tt2 -mc32 -oh10 -os8`, `-ac1 -x2 -fbb256` (informative subsets, not
  full cross-product).  **Oracle defect:** the original decoder page-faults on
  `-lm1`/`-lm4` (`lm1..4` all tested) and `-rt1` streams (text `rt1` crashes;
  a mixed `rt1` probe hung); these three fixtures are `expect=safe` and
  `oracle_unpack: "crash"` — a candidate may cleanly reject the mode or decode
  it exactly, but must not crash/hang.  `-lm0`/`-rt0` decode fine.

### Edge and malformed fixtures (WP3-derived mutations)

All mutations are deterministic byte edits of committed base streams; the
manifest stores `base`, `mutation` operations and `mutation_description`, and
`gen_corpus.py --verify-manifest` replays them from the base.  Anchors are
computed from the WP8-corrected framing (u16 A, u32 V, H substream, round-major
length-prefixed records, u32 zero terminator).

Tolerated by the original (expected `exact`, output must still decode identically):

| fixture | mutation |
|---|---|
| `edge_z64_append_1_zero`, `edge_z64_append_4_abcd`, `edge_z64_append_ff` | append 1 zero / `ABCD` / `0xff` after terminator (ignored by original) |
| `edge_z64_term_missing1/2/3` | remove 1, 2 or 3 of the 4 zero terminator bytes (original still succeeds) |

Structural/field corruptions (expected clean failure; `safe` where noted):

| fixture(s) | mutation (WP3 §6 class) | expect |
|---|---|---|
| `mal_z64_trunc{0,1,4,9,12,20,26,33,36,40,42}` | truncate 47-byte zero64 stream at listed lengths (header/blob/H/L/data/terminator boundary cuts) | fail |
| `mal_mixed_trunc_H`, `mal_mixed_trunc_data` | truncate inside H; remove last 5 bytes (partial data) | fail |
| `mal_z64_term1`, `mal_z64_termff`, `mal_mixed_term1` | terminator `0` → `1` / `0xffffffff` (original hangs looking for another record) | fail |
| `mal_z64_A0` | common header A (u16) low byte → 0 (original page fault) | fail |
| `mal_z64_dcode0`, `mal_mixed_dcode0` | settings byte5 `0x20` → 0 (dcode/window class field) | fail / safe |
| `mal_z64_mt2`, `mal_mixed_mt2` | settings mt-1 nibble 0 → 1 on a 1-stream payload | fail |
| `mal_z64_ldmf_off` | byte8 ldmf bit 1→0 while blob bytes remain | fail |
| `mal_z64_V0`, `mal_z64_V1`, `mal_z64_V100`, `mal_mixed_V0` | H length V → 0 / 1 / 100 (past EOF) | fail |
| `mal_z64_N0`, `mal_z64_N100`, `mal_mixed_N0` | ldmf blob length N 7→0/100 or 8→0 | fail / safe |
| `mal_z64_L100`, `mal_z64_Lhuge`, `mal_mixed_Lhuge` | record length L → 100 / `0xffffffff` (past EOF) | fail |
| `mal_garbage_16`, `mal_garbage_64` | 16/64 bytes deterministic garbage | fail |
| `mal_z64_Hfirst_xor`, `mal_mixed_Hfirst_xor` | flip H first byte (rANS state) | safe |
| `mal_mixed_zero_b0` … `mal_mixed_zero_b3` | zero settings bytes 0–3 (model context fields) | safe |
| `mal_mixed_gmflip` | byte8 `0x01`→`0x09` (gm 0→4 on payload encoded gm=0) | safe |
| `mal_mixed_blobflip` | flip all bits of first ldmf blob byte on non-ldmf-match stream | safe |
| `mal_big_ldmf_blobxor` | flip bits of ldmf blob byte 1 on ldmf-active 21 MiB stream (original exit 255) | fail |
| `mal_big_16m1_mtt1_flagoff` | clear mtt1 bit31 on mtt1 multi-block stream | fail |
| `mal_big_6m_blockcode7` | settings block-size code 0→7 (16 MiB block) on 6 MiB 3-block stream | safe |

`mal_z64_trunc0` is the 0-byte `.lolz` file (empty stream); `mal_garbage_*`
cover non-lolz garbage.

## How to regenerate with the oracle

`gen_corpus.py` builds inputs deterministically and calls
`tools/oracle/oracle.sh pack <relative-in> <relative-out> <explicit options>`
from a temp directory (Wine decoder quirks with absolute paths avoided).  The
oracle wrapper serializes calls with `flock`, so other agents can use Wine
concurrently.  A full core rebuild takes ~2 minutes (Wine startup ~1.5 s/pack);
each 21 MiB ldmf pack takes ~27 s.

```sh
# rebuild committed core fixtures + manifest (inputs, packed, mutations)
python3 -I tests/gen_corpus.py --build-core

# rebuild transient large fixtures under work dir (packs large inputs; ~3-5 min)
python3 -I tests/gen_corpus.py --build-large --work-dir /mnt/IA_LAB/agentes/loly/work/wp10/corpus

# verify manifest hashes and mutation replay
python3 -I tests/gen_corpus.py --verify-manifest              # core
python3 -I tests/gen_corpus.py --verify-manifest --include-large

# write one deterministic input to a file (used for large expected outputs)
python3 -I tests/gen_corpus.py --emit-input big_ldmf_long /tmp/big.bin

# independent oracle verification:
tests/oracle_ref.sh --quick          # fast subset (repack + unpack + mutation replay)
tests/oracle_ref.sh                  # all committed core fixtures
tests/oracle_ref.sh --large          # include large transient fixtures (slow)
tests/oracle_ref.sh --no-unpack      # only repack/mutation-replay checks
```

`oracle_ref.sh` re-runs the oracle pack for every `source=oracle` fixture and
compares the SHA-256 to the manifest, replays every mutation, and for
`expect=exact` fixtures runs the original decoder to confirm it reproduces the
expected input.  It intentionally does **not** unpack `expect=fail/safe`
fixtures because the original decoder has no robust error handling (page
faults, hangs, silent 0-byte output or exit 255 — see WP3 relations), and it
skips unpacking fixtures marked `oracle_unpack: "crash"` (`-dt0`, `-lm1`/`-lm4`,
`-rt1`) because the original decoder itself page-faults/hangs on them.

Oracle determinism: repeated packs of the same input/options (including
`-mt2/-mt4/-mt8`, `-mtt0 -mtb2m`, `-mtt1`) produced byte-identical streams in
our checks; `oracle_ref.sh` asserts this per fixture.

## Oracle surprises / caveats recorded by this corpus

1. **Empty input depends on options**: with the default ldmf1 settings
   (`-mt1 -d16m`) `lolz_x64.exe` on a 0-byte input exits with a Wine page
   fault (`rc=5`) and leaves a 0-byte output; with `-ldmf0` or `-mtt1` it
   succeeds and writes a valid tiny stream (23 bytes `-mt1 -d16m -ldmf0`; 15
   bytes `-mt1 -d16m -mtt1`; 33 bytes `-mt2 -d16m -ldmf0`) that the original
   decoder restores to a 0-byte output.  Both kinds of empty-input behavior
   are covered (`core_sz_0_zero_*` and `mal_z64_trunc0`).
2. **Wrapper defaults only apply when no options are passed**: `oracle.sh pack`
   with no options adds `-mt1 -d16m`; passing any option switches to the packer
   defaults (`-d64m`, 32 MiB block).  Every fixture here passes explicit
   options; regenerating with `oracle.sh` requires passing the recorded option
   list exactly.
3. **Empty/default header ambiguity**: the 9-byte settings block is packed
   bitfields (`bm,bc,bll,blr,blo,pc,dmX,dmY,cm,mtt` in dword A /
   `rd,lm,rt,dict,mt-1,mtb` in dword B / byte8 `ldmf|(gm<<1)`); it is not a
   fixed magic.  The WP3 initial byte-8/format description was superseded by
   WP8: the common per-stream header is `u16 A` + `u32 V`, and mode-0 data
   records are **round-major/thread-minor** (not stream-major).
4. **No checksum anywhere**: trailing bytes after the terminator are ignored;
   removing 1–3 bytes of the 4-byte zero terminator still decodes; a nonzero
   terminator makes the original look for another record (hang/crash).  Many
   payload/model corruptions therefore cannot be detected reliably; the
   `safe` expectation accepts either clean error or exact output but rejects
   silent wrong output.
5. **Original decoder is not a malformed-input oracle**: on structural
   corruptions it may page-fault (Wine signal), hang, return exit 0 with a
   0-byte output, or exit 255.  `loly`'s contract is a clean error instead
   (exit 1 / documented nonzero), never crash/hang; malformed fixtures thus
   encode the *desired* behavior, not original exit codes.
6. **Option-gated streams break the original decoder** (three independent
   defects observed; manifest field `oracle_unpack: "crash"`):
   * `-dt0`: packing with detection disabled succeeds (chunk type `0x3e`, the
     no-detection pseudo type), but `cls-lolz_x64.exe` consistently
     page-faults on decode (Wine `rc=5`, 0-byte output), reproducible for
     `mixed_64k` with `-mt1 -d16m` plus `-cm0`, `-ldmf0`, `-mtt1`, `-d64m`,
     and for `raw16_32k`.  `-dt1` decodes fine.  The 4 `-dt0` fixtures are
     `expect=exact` (expected output is the input; WP7 documents the fixed
     `0x0f..0x1e` model list the encoder used) so `loly` is tested on real
     original-encoder output; `oracle_ref.sh` skips the original unpack check
     because the original decoder itself cannot decode them.
   * `-lm1..4`: every literal-model mode tested on `mixed_64k`/`text_64k`
     packed successfully but made the original decoder page-fault (`rc=5`);
     `-lm0` works.  The corpus keeps `-lm1` and `-lm4` as `expect=safe`.
   * `-rt1`: rolz mode packed successfully; original unpack page-faulted on
     `text_64k` and hung (killed after >1 min in a probe) on `mixed_64k`;
     `-rt0` works.  The corpus keeps `-rt1` on `text_64k` as `expect=safe`.
   `oracle_ref.sh` skips unpacking all fixtures marked `oracle_unpack: "crash"`,
   but still verifies their oracle repack hash (and mutation replay).
7. **Decoder absolute paths under Wine**: WP3 observed `cls-lolz_x64.exe`/
   `cls-lolz_x86.exe` fail with exit 255 on Unix-absolute paths; `oracle_ref.sh`
   runs unpack in a temp cwd with relative names.  `run_diff.sh` passes
   absolute paths to the candidate decoder (the modern loly CLI should handle
   them; legacy Wine wrappers need their own path handling).
8. **Large fixture timing/disk**: 21 MiB ldmf packing is dominated by the
   ldmf prepass (~27 s per pack under Wine).  Large transient artifacts are
   kept only under `/mnt/IA_LAB/agentes/loly/work/wp10/corpus/` (packed
   streams a few MiB total); inputs are regenerated deterministically and not
   stored there.  `--quick` avoids them entirely.

## Manifest schema (`fixtures/manifest.json`)

```jsonc
{
  "version": 1,
  "generator": "tests/gen_corpus.py",
  "oracle": "tools/oracle/oracle.sh",
  "large_root_default": "/mnt/IA_LAB/agentes/loly/work/wp10/corpus",
  "inputs": {
    "zero_64": {
      "tier": "core", "content": "zeros", "size": 64,
      "sha256": "f5a5fd42…", "params": {}, "path": "inputs/zero_64.bin",
      "notes": ""
    }
    // large inputs have "path": null and are regenerated via --emit-input
  },
  "fixtures": [
    {
      "id": "core_sz_64_zero",
      "tier": "core",                 // core | large
      "kind": "valid",               // valid | edge | malformed
      "expect": "exact",             // exact | fail | safe
      "oracle_unpack": "",           // "" normally; "crash" for -dt0/-lm/-rt1 fixtures (original decoder defect)
      "source": "oracle",            // oracle | mutation
      "input": "zero_64", "input_sha256": "…", "input_size": 64,
      "options": ["-mt1", "-d16m"],
      "packed_root": "fixtures",     // fixtures | large
      "packed_path": "packed/core_sz_64_zero.lolz",
      "packed_sha256": "…", "packed_size": 47,
      "expected_sha256": "…", "expected_size": 64,
      "quick": true,
      "features": ["content:zeros", "size:64", "options:-mt1 -d16m", "size-sweep", "ldmf1"],
      "notes": "size class 64..16383 boundary; matches WP3 z64_default sample"
    },
    {
      "id": "mal_z64_trunc42",
      "tier": "core", "kind": "malformed", "expect": "fail", "source": "mutation",
      "base": "core_sz_64_zero",
      "mutation": [{"op": "truncate_at", "anchor": "file_start", "offset": 42}],
      "mutation_description": "truncate_at(file_start+42)",
      "input": "zero_64", /* same hashes/options copied from base */
      "packed_root": "fixtures", "packed_path": "packed/mal_z64_trunc42.lolz",
      /* … */
    }
  ]
}
```

`features` tags include `content:*`, `size:*`, `options:*`, detection chunk
types (`detection:type5-dxt1`, etc.), framing/model/ldmf features and `base:<id>`
for mutated fixtures.  `manifest.tsv` has one header row and tab-separated
columns `id, tier, kind, expect, oracle_unpack, input, input_size, options,
source, packed_root, packed_path, packed_size, packed_sha256,
expected_sha256, expected_size, quick, features, notes`.

## Notes for implementing decoders

* Valid fixtures are produced by the original packer only: decoding them
  byte-exact is the fidelity requirement.  Do not special-case fixture hashes;
  the corpus is a sample matrix, not an exhaustive test suite.
* `expect=fail` fixtures target structural validation (lengths, counts,
  truncation, missing terminator, invalid common-header/model fields,
  ldmf-active blob corruption).  A decoder must bounds-check every length and
  fail cleanly — no uncaught exception stack trace is still a nonzero exit,
  but no signals/OOM/hangs are allowed.
* `expect=safe` fixtures reflect the format's lack of checksums: a correct
  decoder may either reject the damaged stream cleanly or (only if its
  bitstream bounds permit) reproduce the exact original bytes; it must never
  silently succeed with wrong bytes or crash.
* `-mtt1` streams are self-contained per block (`V,H,L,data` inline after the
  9-byte settings block; ldmf bit is 0 and byte7 block code 7 for 16 MiB
  blocks).  Mode 0 streams carry one lmf blob per stream (when byte8 bit0=1)
  and round-major records terminated by a single u32 zero.
