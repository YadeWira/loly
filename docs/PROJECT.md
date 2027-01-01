# loly — context and working notes

`loly` is the open-source reverse-engineering reconstruction of **lolz** v22c4b
(closed source, by ProFrager / Krinkels.org, last update 2018-12-30).

Decisions (Wira, 2026-12-20):

- Repo name: `loly` (local path `/home/forum/git/loly`).
- License: **MIT** for our code and docs. Original binaries are not redistributed in the
  repo; they remain in `/mnt/IA_LAB/agentes/loly/ref` (and the user's archive).
- Languages: **FreePascal + C**. FreePascal is the main/safety layer (CLI, parsing, bounds
  checks, memory ownership); C is for the speed-critical codec hot paths (and asm later if
  needed). No external dynamic libraries; OSREP 1.3.1 (MIT) is vendored under
  `contrib/osrep/` and linked in-process. Optional external SREP is not bundled and is
  only invoked when a filter explicitly requests it.
- Working copy of reference material: `/mnt/IA_LAB/agentes/loly/ref/`
  (extracted from `/home/forum/git/loly/lolz22c4b.7z`, sha256
  `ac6730b3041a3a05b62ec6a033e9447f7dc87171751c19704ee10d7eb0093cb6`).
- Scratch data and per-WP work: `/mnt/IA_LAB/agentes/loly/work/`.
- Versioning: **`x.y.z`** (SemVer style).
- Scope: **lolz v22c4b only**. Reconstructing older lolz versions (`v21a7`, `v22b8o`,
  `v19j`, etc.) is discarded/out of scope (Wira, 2026-12-21); streams from other versions
  are cleanly rejected.
- 0.3.0 (2026-12-21): live progress (`--progress`/`--no-progress`), folder support and
  `.llyc` multi-file container (v1/v2), optional OSREP/SREP dedup filters inside containers
  (raw `.lly`/`.loly`/`.lolz` unchanged), encoder ratio tuning, decoder hot-path speedups.
  Folder/directory support, progress reporting and the srep/OSREP pipeline design were
  explicitly requested/agreed with Wira on 2026-12-21.
- 0.4.0 (2026-12-21): container polish (`--clean-temps` stale staging dirs,
  `--include`/`--exclude` globs), opt-in `.llyc` v3 metadata (`--metadata=basic|full`),
  split volumes (`--split=SIZE`, auto `.001` part sets), stdin/stdout streaming pipes,
  public C/Pascal library package (`docs/API.md`, `make lib`, examples), OSREP v6 modes/
  params + progress/cancel hooks, SREP shared-library driver (`libsrep.so`/`srep.dll`),
  refreshed 35-case benchmark campaign and new 34-case filter benchmark,
  reproducible/static builds and a 5-job CI matrix. Raw v22c4b streams and default v2
  containers unchanged;
  decoder remains single-threaded and no solid container mode.
- 0.5.0 (2026-12-22): fixes for original streams that 0.1.0-0.4.0 could not decode and for
  loly streams the original could not read (see `NEWS`), class 0 tokens, segmented L4/L5
  candidate, default `--threads=1`. Lesson: round-trips with loly alone cannot show a
  mistake shared by encoder and decoder; check large original-packed streams and the
  original unpacker.
- 0.5.1 (2026-12-22): Windows x86 decoder loads on XP and non-ASCII names work on Windows;
  streams and compression unchanged; checked on real Windows 10, 7 and XP VMs.
- 0.5.2 (2026-12-22): without `--max-output`, extraction is limited by free disk space
  instead of 256 MiB (a user could not extract a 1.75 GB container); short options;
  streams and compression unchanged.
- 0.6.0 (2026-12-22): one progress bar per file, size/ratio/time on success lines, error
  advice; FreePascal 3.2.4 required.  Faster compression: automatic streams at levels
  1-3 (at least 8 MiB of input each; very repetitive data compresses up to 8x worse than
  with `--threads=1`), parallel candidate passes; stream formats unchanged.
- 0.8.0 (2026-12-24): encoder ratio tuning (raw/image/audio), opt-in solid containers (`a --solid`, container version 4) and
  `x --include/--exclude`; raw streams and default containers unchanged.
- 0.8.3 (2026-12-25): multithreaded decoding of multi-stream files (`x`, `t`, verification).
- 0.9.0 (2026-12-25): new terminal progress block and summary, `--no-color`/`NO_COLOR`.
- 0.9.1 (2026-12-25): `a` of a folder no longer leaves files out silently; what cannot be
  archived is an error.
- 0.10.0 (2026-12-26): much less memory (compression, extraction, `--osrep`), shared
  libraries (`libloly.so`, `loly.dll`), OSREP 1.3.1; output unchanged.
- 0.10.1 (2026-12-26): a cancelled or failed `--lmode=1` multithread encode no longer reads
  freed memory.
- 0.10.2 (2027-01-01): security fix: extracting a crafted `.llyc` with symlinks could create
  links pointing outside the output folder. Versions 0.4.0 to 0.10.1 are affected.
- Future ideas/backlog (after 0.8.0): see `docs/ROADMAP.md` (encoder/decoder tuning, CLS Windows/VM matrix, verification follow-ups, optional
  non-v22c4b extensions).
- File extension policy (Wira, 2026-12-21): loly's default compressed-output extension
  is **`.lly`**; **`.loly`** is also accepted as an alias/input suffix; original **`.lolz`**
  streams remain accepted for decompression/test/inspection. loly does not promise forever
  that the original lolz binary will open everything loly produces; streams currently stay
  valid v22c4b and are checked with the original decoder as best-effort, while loly keeps
  supporting original `.lolz` streams.

## Fidelity and improvement policy

`loly` is **not** a 100% clone of the original, unlike `nanozip-re`: fidelity is required
for the **format** and for reading original streams, but the original's defects and
limitations must **not** be reproduced, and improvements are welcome.

- **Decoder**: must decode every valid stream produced by the original `lolz v22c4b`
  byte-exact. On malformed/damaged input, do the safe thing (clean error, no crash, no
  memory bug, no out-of-bounds read); do not reproduce the original's crashes, uninitialised
  reads or garbage output.
- **Encoder**: must emit valid format that the original decoder (and loly) can read.
  It does **not** have to produce byte-identical streams to the original encoder. If a loly
  level compresses better than the original's same level on some or all inputs (e.g. level 1
  smaller everywhere), keep the improvement; never degrade loly to match the original.
  Where output bytes must be compared for format correctness, the test is "original decoder
  reconstructs the input", not "archive bytes equal".
- **CLI/messages/exit codes**: follow the project's clean design and safety conventions;
  keeping the original's switches accepted is useful for drop-in use, but its exact console
  text, bugs and quirks are not a goal.
- **Compatibility direction**: an original-encoded stream must always decode with loly, and
  a loly-encoded stream should be validated against the original decoder as an oracle so
  the raw stream format stays compatible within v22c4b. This is best-effort for output
  (loly's own `.lly`/`.loly` naming does not promise eternal acceptance by the abandoned
  original binary); it is permanent for input (`.lolz` streams remain supported).
- The original binaries are useful as an **oracle**: for decode output correctness, for
  probing the format, and for checking that our encoder output is accepted by the original.
  They are not a specification of intended defects.

## CLI modernization (decided 2026-12-20)

The original command line leaves much to be desired (two separate binaries for compress and
decompress, cryptic glued options, dead/ignored options, no proper help/version, mixed
settings dump and progress, unclear exit codes, no JSON/stats, no safe overwrite policy).
`loly` will have a **modern CLI**, aligned with the pack-algorithm / c-ex family
conventions, in a single multiplatform binary:

- Workflow commands adapted to a raw codec: `a` (compress), `x` (decompress), `t` (test),
  `info`/`list` (inspect stream header/parameters), `bench`, `selftest`, `--version`,
  `--help`/`-h`.
- Clean switches with `=` or a separate value (never glued): `--output-dir`, `-f/--force`,
  `-th N/--threads=N`, `--max-output=SIZE`, `--no-verify`, `--no-sync`,
  `--clean-temps`, `-n/--dry-run`, `-q/--quiet`, `--stats`, `--json`, `--`, and readable
  names for the codec parameters instead of `-d64m`, `-mtt0:mt3:d64m`, `-dm34`, etc.
- Exit codes: 0 ok, 1 file error, 2 usage error, 3 internal bug (same as the family).
- Safety: decode output verified before publishing; write to a temporary file, fsync and
  rename; never overwrite without `-f`; `--max-output` guards the decoder; clean handling of
  signals/temp files.
- Multithreading UX improved (e.g. `d` auto-detects the thread/block requirements from the
  stream header instead of making the user match the encoder's `-mtt0` thread count).
- **Legacy compatibility layer** kept separate (e.g. a compat subcommand/binary and
  `CLS.ini`/`arc.ini` support) so FreeArc/unarc/Inno Setup and existing scripts that invoke
  `lolz_x64.exe` / `cls-lolz_x64.exe` positionally can drop in loly without changes. The
  modern CLI itself does not reproduce the original's console quirks.

## What lolz is

- Proprietary, closed-source general-purpose compressor from **ProFrager**
  (krinkels.org). Best results on structured/game data; used in game repacks (FitGirl et
  al.) via FreeArc and Inno Setup's `unarc.dll` + `cls-lolz.dll`.
- Author description: universal compressor built around adaptive rANS with special models
  for DXT textures and raw graphics, multithreaded. Observable options and strings are very
  LZMA-family: LZ77 matchfinder + optimal parser, literal/match/rep0 coding, position
  context, context mixer, automatic data detection (`-dt`), `ldmf` long-distance match finder
  (v22c4+).
- Name origin: lz + rolz; rolz was abandoned (`-rt` is documented as non-functional by lolz; loly's opt-in `--rolz` uses the `rt=1` path the original unpacker still has).
- **No backwards compatibility between versions**: each `cls-lolz_*.exe` decoder decodes
  only streams made by the same version's `lolz_x64.exe`. Version banner is printed by
  `lolz_x64.exe` (ours: `lolz v22c4b [Dec 30 2018 16:44:58]`).
- Not related to LZMA official/7-Zip; custom stream format with its own header. FreeArc
  uses it with `header = 0` (raw external stream; FreeArc container carries metadata).

### Version history (from FileForums / Krinkels)

`lolz` (2016-12) -> `lolzi` (2017-03) -> `lolzx` / `lolz test17g` (2017-06) ->
`lolly` v19j (2017-09) -> `lollypop` v20d3 (2017-10) -> `lollypop2` v21a7 (2018-01) ->
`magic`/`magicl` v22b8o (2018-07) -> `magic2`/`magic2l` v22c4b (2018-12, **ours**).
A 2019 build seen inside a FitGirl repack has no clear lineage.

v22c4 changelog: added `ldmf` (long distance match finder, alternative to srep) with
options `-ldmf`, `-ldl` (min len exp 5..12), `-ldc` (memory ratio 0..9), `-lde` (parser level
0..2); `CLS.ini` options `ldmfTempPath`, `ldmfMaxMemoryUsage`, `ldmfDeleteTmp`; reworked
parser-matchfinder thread sync; removed large pages; added `-ac[0..1]`; reduced base model
stats; improved DXT color/alpha index models; extra raw graphics contexts (stats 700 KB ->
2 MB); repaired `-fbb`.
v22c4b: fixed a bug that sometimes occurred at the end of FreeArc unpacking.

## Reference binaries (in `/mnt/IA_LAB/agentes/loly/ref`)

| path | role | size | sha256 |
|---|---|---:|---|
| `pack/lolz_x64.exe` | compressor (CLI). PE32+ x64, static. | 749056 | `1a70827ef4062f8bb744a4b9d944e13f9b48453970e3c910268bd276399c8d42` |
| `unpack/cls-lolz_x64.exe` | decoder used by CLS bridge (x64) | 343040 | `d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29` |
| `unpack/cls-lolz_x86.exe` | decoder (x86) | 312320 | `6ea07aa4f5565ac289402ade3b2e52bf8089ad6185e0ecf0e1f36cea39c091a9` |
| `unpack/cls-lolz.dll` | 32-bit CLS bridge DLL (export `ClsMain`; PDB `cls-uni.pdb`; same hash as v21a7 `cls-lollypop2.dll`) | 16384 | `87df573ac240e09ea4941e169fb2d15d5316a1b0e053446b8144e04b1154f061` |
| `pack/arc.ini` | FreeArc external compressor config | 218 | |
| `pack/pack.bat` | FreeArc pack example | 165 | |
| `unpack/CLS.ini` | decoder options (buffers, max threads/memory, ldmf temp) | 284 | `eac357e887760309975ec3c997b39e0c2391feee490e65d4320bb15c5d6255ce` |
| `unpack/unpack.bat` | FreeArc unpack example | 74 | |

PDB path embedded: `F:\DelphiProjects\!NEW\lolz\test\lolz_x64.pdb`; bridge:
`F:\DelphiProjects\!NEW\cls-universal\test\cls-uni.pdb`. Static runtime; only
KERNEL32/USER32 imports. Strings include `__INTEL_LIBIRC_DEBUG`, `irc_msg.dll`,
`msvcrt.dll` markers.

Config files:

- `pack/arc.ini`: `[External compressor:lolz] header=0 packcmd = lolz_x64.exe {options}
  $$arcdatafile$$.tmp $$arcpackedfile$$.tmp`; also `[External compressor:srep]`.
- `pack/pack.bat`: `arc.exe a -r --dirs -s; -ep1 -di=acmwfdte# -i1 -lc- -w.\ -m=lolz:mtt0:mt3:d64m "test.arc" "data\*"`.
- `unpack/CLS.ini`: `[lolz] Bufsize=512k transfer_ReadBufSize=512k
  transfer_WriteBufSize=512k MaxThreadsUsage=75% MaxMemoryUsage=75% ldmfTempPath=.\
  ldmfMaxMemoryUsage=32m ldmfDeleteTmp=0`.

## Oracle

The original binaries run under Wine 10 on this machine with an isolated prefix
(`WINEPREFIX=${LOLY_WINE_PREFIX:-/tmp/loly-wine}`). Wrapper: `tools/oracle/oracle.sh`.

```sh
tools/oracle/oracle.sh pack   input.bin output.lolz [options...]   # default: -mt1 -d16m
tools/oracle/oracle.sh unpack output.lolz restored.bin
tools/oracle/oracle.sh version
```

Direct calls (as tested):

```sh
WINEPREFIX=/tmp/loly-wine WINEDEBUG=-all wine $REF/pack/lolz_x64.exe -mt1 -d16m in out
WINEPREFIX=/tmp/loly-wine WINEDEBUG=-all wine $REF/unpack/cls-lolz_x64.exe in.lolz out.bin
```

Roundtrip verified on small files (byte-identical). Empty input -> empty output (0 bytes).
The packer with no args prints all settings (`lolz v22c4b ...`) and exits 0.
Also available for final verification: Windows 10 / Windows 7 / Windows XP VMs
(`vm claim/start/stop`, see `/home/forum/vms/LEEME-VMS.md`).

## Stream header — first observations (seed for WP3)

Non-empty streams start with `44 48 28 6e 1f 20 00 00` (small inputs; byte 7 becomes `01`
on a 4 MiB input). Byte 8 appears to be the ldmf flag (`01` default/ldmf1, `00` with
`-ldmf0`). Small-input headers continue `01 06 00 00 00` (n<=63), `01 07 00 00 00`
(64..16383), `01 08 00 00 00` (>=16384); with `-ldmf0` the bytes differ:
`00 01 00 09 00 00 00` (256 KiB), `00 01 00 0a 00 00 00` (2 MiB). Header is ~13-15 bytes
depending on mode; payload follows immediately (no FreeArc framing). Exact field semantics
are open (WP3).

## Options documented by the author (summary)

- Detection: `-dt[0|1]` (default 1), `-dtp[0|1]` (1), `-dtb[0|1]` (0), `-dto[0|1]` (1),
  `-dtm[0|1]` (1), `-dtw[0|1]` (1), `-dtd[0|1]` (1). No headers: detected from statistics.
- Threads: `-mtt[0|1]` (0; mode 0 interleaves blocks and requires same thread count to
  decode; mode 1 independent blocks), `-mt[1..16]` (1), `-mtb[2..512]` MB block size (32m
  default in packer, 8m reported on v22c4).
- Core: `-d[16..2032]` MB dict (64m default), `-tt[1..256]` parser paths (4),
  `-oh[8..14]` (12), `-os[0..oh]` (8), `-fba[0..4096]` (256), `-fbb[0..4096]` (0),
  `-al[0|1]` (1), `-x[0..2]` (0), `-ac[0|1]` (0), `-mc[2..1023]` (128), `-rt[0..2]` (0,
  non-functional).
- ldmf: `-ldmf[0|1]`, `-ldl[5..12]` (8), `-ldc[0..9]` (1), `-lde[0..2]` (0).
- Models: `-cm[0|1]` (1), `-bc[0..8]` (4), `-lm[0..4]` (0, non-functional),
  `-blo[0..8]` (8), `-bll[0..8]` (8), `-blr[0..8/6]` (4), `-bm[0..8/6]` (4),
  `-pc[0..4]` (2, ignored with detect), `-dmXY` (34: X 0..3, Y 0..4), `-gmXY` (00: X 0..2,
  Y 0..1).

## Reverse-engineering status (2026-12-20; historical wave log — see NEWS/wiki for release state)

The reports, Python prototypes and table extractor named in this log are no longer in the
repository; the current format description is `docs/FORMAT.md`.

- **Wave 1 complete**: `decoder-map.md` (decoder structure, header bitfields,
  routines), `x86-and-cls.md` (x86 check + CLS v0.10 protocol), `stream-format.md`
  (empirical framing/header matrix), `encoder-options.md` (packer CLI/options,
  config struct, header emission, detection).
- **Wave 2 complete**:
  - `entropy.md` — adaptive byte-renormalised rANS (14/15/16-bit models, threshold
    models, primitives, resets, extracted tables; Python prototype validated on WP3 samples).
  - `lz-core.md` — core LZ token grammar/state machine, 16 match classes, model
    buffer layouts, static tables, cm=0 vs cm=1 differences, C-ready pseudocode.
  - `detect-models.md` — detection chunk/type/aux wire mapping, context dispatch,
    DXT/raw special models, flags, width hint; Python header parser validated on samples.
  - `ldmf-blocks.md` — exact mtt0/mtt1 framing, round-robin record order, ldmf blob
    format/state machine/VM temp spill, encoder-side layout; bit-exact ldmf emulator.
- **Shared artifacts** (not committed; under `/mnt/IA_LAB/agentes/loly/work/`): `pseudo_x64/`
  (606 Ghidra pseudocode files of decoder), `pseudo_pack/` (849 of packer), `wp1/` disasm,
  `wp3/samples/`, `wp5/tables/`, `wp6/`, `wp7/tables/`, `wp8/` prototypes.
- **Wave 3 complete (2026-12-20)**:
  - `lolz_refdec.py`: complete stdlib-only Python reference decoder, validated
    byte-exact: 112/112 committed fixtures, 17/17 large fixtures, 23/23 WP3 samples,
    44/44 extra DXT streams, 24/24 raw `gm` matrix streams; clean failures on malformed
    inputs. Spec corrections in `refdec-notes.md`.
  - `tests/`: 129-fixture corpus (112 committed core + 17 transient large), `run_diff.sh`
    differential harness, `gen_corpus.py`, `oracle_ref.sh`, malformed/edge expectations.
  - `src/fpc/` + `src/c/loly_dec.h` + `Makefile` + `docs/CLI.md`: modern FPC CLI skeleton
    (subcommands, switches, exit codes, atomic writes, signals, JSON/stats) and C ABI stub;
    `make`, `make check` (132 CLI checks), `make debug`.
  - `extract_tables.py` + `src/c/lolz_tables.{c,h}` + manifest/verify: 77 static
    tables (25,898 bytes) generated deterministically and verified byte-for-byte against the
    reference decoder binary.
- **Wave 4 complete (2026-12-20)**:
  - `src/c/loly_dec.c`, `lolz_common`, `lolz_rans`, `lolz_framing`, `lolz_lz`,
    `lolz_models`, `lolz_ldmf`: complete C decoder behind `loly_dec.h` (all four input
    kinds, sink, test-only, `max_output`, progress/cancel, stats, `loly_inspect`);
    stub removed. `tests/decoders/loly.sh` wrapper for the differential harness.
    Verified: 112/112 core fixtures, 17/17 large fixtures, 26/26 quick, `make check`
    130/130, ASan+UBSan clean on fixtures, ABI contract and ~5,500 malformed mutations;
    `-dt0` type 0x3e row 0x0f correction included. `loly a`/`bench` still not implemented.
  - `encoder-core.md`: reverse engineering of the packer core (pipeline,
    matchfinder/parser, rANS encoder, detection classifiers, ldmf encoder, threading) as
    blueprint for the future encoder.
  - `fuzz-notes.md` + `tests/extra/`: differential fuzz tools, mutation fuzz,
    88 feature probes; found and fixed the type-0x3e `pc>=3` row bug in the refdec.
  - `WP14` follow-up and encoder implementation are the next work items; then legacy
    CLI/CLS compatibility (older lolz versions are out of scope, see decisions).

## References

- Resource: https://krinkels.org/resources/lolz.264/ (description, changelog, history;
  captured via Wayback 20260807191725)
- Thread: https://krinkels.org/threads/lolz.3649/ (20 pages; Wayback snapshot)
- FileForums NEW LOLZ V22c4 thread: https://www.fileforums.com/showthread.php?t=102509
  (attached `lolz22c4b.7z` 427.2 KB, changelog, benchmarks: Enwik9 21.7-21.8 %)
- FileForums variants/history thread: https://fileforums.com/showthread.php?t=107257
  (hashes of all `cls-*` decoders and DLLs)
- Reddit thread: https://www.reddit.com/r/compression/comments/17uiq8m/lolz_compressor_by_profrager/
- FreeArc-c lolz preset: https://github.com/seb3773/freearc-c/tree/main/cls/presets/lolz
- Local ecosystem precedents: YadeWira/nanozip-re, ytool, cat-re; c-ex family
  (`FreeArc-ex`, `lzfse-ex`, `lz5-ex`, `lz6`, etc.) uses wiki templates.

## Work packages and agents

Repo paths: `tools/oracle/` harness, `src/` implementation,
`/mnt/IA_LAB/agentes/loly/work/wp<N>/` scratch per WP.

- **WP1 — decoder map**: static analysis of `cls-lolz_x64.exe` (main, header parser,
  decode loop, key functions, addresses, pseudocode). Owns REA/Ghidra MCP session for now.
- **WP2 — x86 cross-check + CLS wrapper**: `cls-lolz_x86.exe`, `cls-lolz.dll`, `CLS.ini`,
  `unpack.bat`, protocol/error strings. Use r2/objdump CLI; do not use shared REA session.
- **WP3 — empirical stream format probe**: samples through oracle, header fields,
  block/mode flags, option effects, bit-level layout. Owns Wine oracle use.
- **WP4 — packer options/binary analysis**: `lolz_x64.exe` static strings/options, mapping
  CLI -> real stream parameters, defaults, validation/detect logic. Use r2/objdump CLI.
- **WP5** entropy coder, **WP6** LZ core models, **WP7** detect/dxt/raw models, **WP8**
  ldmf/blocks, **WP9** FPC+C decoder, **WP10** encoder (next waves).

Agent rules:

- One agent = one WP; write only your own deliverable file and scratch dir. Do not commit,
  push, tag or release (Wira's OK is required). Do not run or modify the reference binaries.
- Do not use shared `mcp__rea__` tooling unless assigned WP1; it is a single shared session.
- Shared offline Ghidra pseudocode export for `cls-lolz_x64.exe` (all 606 analyzable
  functions, Wave 2 onward): `/mnt/IA_LAB/agentes/loly/work/pseudo_x64/functions/0xVA.c`
  with `decompile-index.json`; read-only, no REA needed. Use `objdump`/`r2` CLI and
  `/mnt/IA_LAB/agentes/loly/work/wp1/dis.txt` for raw instructions.
- Record commands/samples/hashes as evidence; keep report concise and reproducible.
- Best effort: reverse engineering can be slow; rank findings by confidence and leave
  explicit open questions.
