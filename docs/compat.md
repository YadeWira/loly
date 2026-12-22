# Legacy compatibility layer (WP28 prototype -> Wave 10 native)

Status: **native production layer implemented inside the FPC `loly` binary for Linux file
mode (`loly compat ...` and `argv[0]` aliases; direct C ABI, no subprocess/Python); CLS
transfer mode is recognised and rejected cleanly on Linux and still awaits a Windows
implementation. The WP28 Python prototype remains in `tools/compat/` unchanged as a
reference/validator.**

The modern `loly` CLI deliberately does not reproduce the original `lolz_x64.exe` /
`cls-lolz_x64.exe` grammar. The compatibility layer lets existing FreeArc/unarc/Inno Setup
scripts and `CLS.ini` / `arc.ini` setups keep their commands:

```sh
lolz_x64.exe [options...] INPUT OUTPUT          # packer, positional files
cls-lolz_x64.exe [CLS overrides] INPUT OUTPUT   # decoder, positional files
cls-lolz_x64.exe d|e - - -idx=NN                # CLS bridge transfer mode (Windows)
```

Native implementation (Wave 10, Linux first):

```sh
loly compat pack [legacy options...] INPUT OUTPUT
loly compat unpack [CLS.ini overrides...] INPUT OUTPUT
loly compat cls [d|e - - -idx=NN]              # recognised, Windows-only transfer mode
```

| path | role |
|---|---|
| `src/fpc/loly_compat.pas` | native legacy parser/config layer -> direct `loly_encode` / `loly_decode` ABI calls, atomic I/O, CLS.ini, JSON/verbose/print-command diagnostics, argv[0] dispatch |
| `src/fpc/loly.lpr` | dispatches compat on `argv[0]` aliases and `loly compat ...` before the modern parser |
| `src/fpc/loly_cli.pas` | modern `--help` compat usage section and `--version` compat capability line (modern parser otherwise untouched) |
| `tests/cli/compat_smoke.sh` | native compat test suite (translation matrix, file round-trips, CLS.ini/aliases, errors/overwrite, simulated FreeArc, optional oracle) |

WP28 prototype deliverables (kept unchanged, used for cross-validation):

| path | role |
|---|---|
| `tools/compat/legacy_cli.py` | stdlib-only translator: legacy argv/config -> `build/loly a`/`x` |
| `tools/compat/lolz_x64.exe`, `cls-lolz_x64.exe`, `cls-lolz_x86.exe`, `loly-compat` | executable wrappers selecting mode by name |
| `tools/compat/cls_protocol_mock.py` | Linux simulation of the full CLS v0.10 DLL/worker wire protocol; drives real `loly x` |
| `tools/compat/test_compat.py` | prototype self-tests (translation matrix, file mode, oracle, CLS.ini/arc.ini, mock) |

Scratch/logs: `/mnt/IA_LAB/agentes/loly/work/wp28/` (`test_compat.log` has the full run).
Reference package: `/mnt/IA_LAB/agentes/loly/ref` (read-only; only `tools/oracle/oracle.sh`
was used to run the reference binaries as an oracle).

Sources used: `docs/re/encoder-options.md` (packer CLI parsing/options), `docs/re/x86-and-cls.md`
(CLS bridge protocol, worker CLI, `CLS.ini`), `docs/re/stream-format.md`, `docs/CLI.md`,
`docs/PROJECT.md`, `src/fpc/loly_cli.pas`, `src/fpc/loly_commands.pas`, `src/c/loly_enc.c`.

---

## 0. Native implementation (Wave 10)

`src/fpc/loly_compat.pas` is compiled into `build/loly`. The modern CLI parser
(`loly_cli.pas` / `loly_commands.pas`) is unchanged for `a`/`x`/`t`/`info`/`list`/`bench`/
`selftest`; `loly.lpr` checks `RawArgv0` (the raw `argv[0]`) for alias names before modern
parsing, and routes `loly compat ...` to the compat unit.

### Entry points and argv[0]

- `loly compat pack [legacy opts...] IN OUT`, `loly compat unpack [CLS.ini overrides...]
  IN OUT`, `loly compat cls ...` (`cls-transfer` accepted too), `loly compat --help`,
  `loly compat --version`; `loly compat` with no arguments prints compat help.
- Alias basenames (case-insensitive): `lolz_x64.exe`/`lolz_*.exe` -> pack,
  `cls-<method>_x64.exe`/`cls-<method>_x86.exe` (with or without `.exe`, general
  `cls-*_x64|_x86`) -> unpack, `loly-compat[.exe]` -> generic. Install on Linux by
  symlinking (or copying) `build/loly` to those names; the raw `argv[0]` is read from the
  FPC `System.argv` array, because `ParamStr(0)` resolves `/proc/self/exe` on Linux and
  would lose the alias name. `CLS.ini` and the section derivation use the invoked path
  (`--exe-path` overrides it). For print diagnostics (`--print-json` `loly` field and
  `--print-command`), `/proc/self/exe` (or `LOLY_BIN`/`LOLY_COMPAT_BIN`) is used as the
  modern binary path.
- A subcommand token at the start of the compat arguments (`pack`/`unpack`/`cls`) is
  stripped; `--mode=pack|unpack|cls` overrides it. Compat extension options are consumed
  before legacy parsing; `--` after the compat layer is passed through to the legacy
  parser so dash-leading file names work. `--help` is recognized before `--` anywhere
  (extension over the prototype's "only before other tokens"); `--version` likewise.

### Direct codec ABI and safety

- Packer: legacy option tokens -> `TPackConfig` (same parser/clamps as §2) ->
  `TlolyEncOptions` fields directly: `dictGiven` -> `dict_size = dict_mb * MiB`,
  `blockGiven` -> `block_size`, `lmode`, `threads` (`-mt`, or compat `--threads` override),
  `parser_paths`, `ldmf` (effective; `-mtt1` forces off), `ldmf_min_len`,
  `ldmf_memory`, `ldmf_parser`, `detect` (effective; all `dto/dta/dtm/dtf/dtd=0`
  disables), `oh`, `os` (clamped to effective `oh`), `fba`/`fbb` (last one wins; the other
  is passed as AUTO so the codec resolves it to 0). `--level=N` sets `level`. Unmapped
  model pins (`-pc`, `-cm`, `-dmXY`, `-gmXY`, `-al`, `-x`, `-ac`, `-mc`, `-bc`, `-bm`,
  `-blo/-bll/-blr`, `-lm`, `-rt`, `-rd`, `-rmc`) are accepted and recorded but have no
  C option field (unchanged policy). Input is opened with `OpenInputFile` (regular-file
  check), encoded through the FPC atomic temporary sink, optionally round-trip verified
  with `loly_decode` (unless `--no-verify`), then fsync/rename published. Default is
  legacy overwrite (`force=True`); `--no-overwrite` disables it. Output == input is
  refused safely, directories/special files are refused, and signals abort/clean the
  temp (`HaltIfStopped`).
- Decoder: positional `IN OUT` -> opens input with `OpenInputFile`, checks output policy,
  writes through the atomic sink with `TlolyDecOptions` (`flags=0`,
  `max_output` from compat `--max-output`, default `0` = unlimited, `threads` from compat
  `--threads` else 1 (since 0.5.0), progress callback stops on signals), then fsync/rename
  publishes. Default overwrite replaces an existing regular file/symlink atomically; the
  original `-1` exit is mapped to family exit `1` (no silent failure).
- Errors/exit codes: `0` ok, `1` file/codec/CLS-transfer failure, `2` usage error, `3`
  internal bug; file-processing errors print `ERROR: INPUT: ...` and a modern-style
  single-file summary unless `--quiet`. Early argument/output-path errors print `ERROR:
  ...` only. No modern CLI behavior/messages were changed.
- `--print-json` emits the WP28 translation record shape (`mode`, `loly`, `argv`,
  `legacy_argv`, `input`, `output`, `pack_config`/`cls_ini`, `overrides`, `ignored`,
  `warnings`, CLS fields). Native translation output was compared field-for-field against
  `tools/compat/legacy_cli.py --print-json` on 39 pack and 8 unpack cases (identical after
  host-memory override `LOLY_COMPAT_MEM_AVAIL=104857600`). `--print-command` prints the
  equivalent modern command (diagnostic only; native execution never spawns it).
  `--verbose` prints mapped config / CLS values / ignored tokens / notes to stderr.

### CLS.ini parsing (native)

Path order: `--cls-ini`, `$LOLY_COMPAT_CLS_INI`, `<dir of exe-path/argv[0]>/CLS.ini`
(with invoked-arg `PATH` search for bare names), then `<cwd>/CLS.ini` (convenience
fallback; original checks only exe dir). Section: `--section`, else derived from
`cls-<method>_<arch>` stem (`stem[4:-4]`), else `lolz`. Section/key lookup is
case-insensitive; `;`/`#` comments, `[section]`, `key=value` splitting; defaults from the
table in §3; numeric parser supports signs/whitespace, `k/K`, `m/M`, `g/G`, `%`/`p`
percentages (0..100 clamped, integer arithmetic) and floors; Bufsize capped at 256 MiB;
`ldmfDeleteTmp` missing defaults to 1 (true); `ldmfTempPath` gets a trailing separator
when non-empty. Attached overrides `-Key=value`/`-Keyvalue` are accepted case-insensitively
(including the capital-`S` help spelling, a documented improvement over the original's
case-sensitive CLI matcher). Native file mode parses, validates and reports all keys via
`--print-json`/`--verbose`; they do not change the decoder (`loly_decode` is in-memory
and has no ldmf temp spill, and current decoder threading is stream-driven/auto; Bufsize
and transfer sizes belong to the CLS mapping protocol). `--max-output` defaults to 0 for
legacy file mode. Missing/unreadable/empty explicit INI falls back to defaults without a
file error (matches prototype behavior).

### CLS transfer mode

`cls-lolz_x64/x86.exe e|d - - -idx=NN`, `loly compat unpack ...`, `loly compat cls ...`
and `--mode=cls` are recognised. `--print-json` reports `mode: "cls-transfer"`,
`base`/`section`/`suffix`/`direction`/`placeholders`/`positionals`/`overrides`/`cls_ini`;
`--print-command` prints the worker description. Normal execution is refused cleanly
with `ERROR: CLS transfer mapping mode (-idx=...) requires Win32 named events and file
mappings; ...` and exit 1 on Linux. The Windows worker/DLL protocol in §4 remains future
work; `cls_protocol_mock.py` still simulates it in Python against `build/loly x`.

### Native validation results (Wave 10)

- `make check` (modern CLI smoke): **137/137** checks passed.
- `tests/cli/compat_smoke.sh`: **277/277** checks passed (includes optional Wine oracle
  checks when Wine + reference package are present; the suite covers legacy pack/unpack
  round-trips on committed fixtures, option mapping via `--print-json`, overwrite/paths/
  `--`/errors, CLS.ini discovery/floors/overrides/section derivation, symlink aliases,
  CLS-transfer refusal/JSON/print-command, and a simulated FreeArc invocation).
- `tests/run_diff.sh -- tests/decoders/loly.sh`: **112/112** decoder fixtures passed.
- Encoder regression (current C snapshot, `--no-oracle`, loly + refdec):
  `tests/encode/run_encode_diff.sh --quick --no-oracle` **20/20 PASS** (0 WARN/FAIL);
  `tests/encode/run_encode_diff.sh --no-oracle` **71/71 PASS** (0 WARN/FAIL).
- `make clean && make`: clean rebuild with **0 warnings** (FPC informational notes only).
- Native vs prototype translation matrix: 39 pack + 8 unpack cases compared JSON
  field-for-field; all matched (with `LOLY_COMPAT_MEM_AVAIL` fixed for host memory
  percentages).
- Real fixture checks: 7 legacy option profiles packed via native compat decode
  byte-exact with modern `loly x` and `loly compat unpack`; representative profiles decode
  byte-exact with the original decoder under Wine when available (`compat_smoke.sh`
  optional oracle blocks; manually confirmed too). Prototype `test_compat.py` remains
  untouched and passing.

---

## 1. Requirement matrix (original behavior vs loly compat)

| requirement | original (`lolz_x64.exe` / `cls-lolz_*.exe`) | native `loly` compat (Wave 10) | remaining / notes |
|---|---|---|---|
| positional CLI | `lolz_x64.exe [options] in out`; `cls-lolz_x64.exe in out` | implemented in FPC (`loly compat pack|unpack`, argv[0] aliases), direct C ABI, no subprocess/Python | Windows build/alias copies once OS layer is ported |
| option tokens | separate `-...` argv tokens, values glued (`-d16m`, `-mtt0`); no `:`/`=` syntax; `-mtt0:mt3:d64m` truncates at `atoi` | implemented; same truncation + verbose note; legacy flags mapped into `TlolyEncOptions` | same legacy quirks accepted; model pins still ignored |
| FreeArc `-m=lolz:...` | handled by `arc.exe`, never passed to packer; `{options}` arrives as separate `-mtt0 -mt3 -d64m` | implemented; `-m=` ignored with note; simulated `packcmd` run validated | no real `arc.exe` available in repo/host |
| unknown/legacy options | ignores letters outside `a..x` and no-op letters `e,h,i,j,k,n,q,s,u,v,w`; `-trace` ignored; rejects options shorter than 3 chars; `-rt2` crashes | same tolerance inside native parser; short token -> usage exit 2; `-rt2` safely ignored | never reproduces original crash |
| option validation | clamps ranges, some depend on input size / `mtt1` (16 MB units, even MB, etc.) | original CLI-level clamps kept (dict 16..2032, block 2..512, threads wrap/clamp, os<=oh, ldl wrap, lde/ldc, detect aggregation, fba/fbb mutual clear); input-size clamps delegated to codec | stream bytes/size may differ from original (allowed policy); stream valid |
| options with no modern switch | `-pc`, `-cm`, `-dmXY`, `-gmXY`, `-al`, `-x`, `-ac`, `-mc`, `-bc`, `-bm`, `-blo`, `-bll`, `-blr`, `-lm`, `-rt`, `-rd`, `-rmc` change original stream/model | accepted/ignored/recorded; mapped fields set directly on `TlolyEncOptions` | no C option fields for those model pins; explicit non-default model choices not honored |
| packer outputs | writes `out.tmp` staging, truncates output (`"wb"`), prints banner/settings, errors often exit 255 | atomic temp + verify + fsync/rename publish; legacy overwrite default (safe: output==input refused); family exits 0/1/2/3; summary output; `--no-overwrite` opt-out | console text not byte-identical |
| decoder file CLI | `cls-lolz_x*.exe input output`; x86 parser ignores `/`/`\` tokens; file errors silently return -1 | POSIX relative/absolute/space paths, `--` dash names; atomic overwrite default; `--max-output=0` default; clean `ERROR: ...` and exit 1 | `/`/`\` POSIX acceptance is an improvement; Windows test pending platform port |
| CLS.ini | worker reads `<exe dir>\CLS.ini`, section derived from name (`basename[4:-4]`), keys below | native parser: explicit/env/exe-dir/cwd lookup, section derivation/override, case-insensitive keys, defaults/floors/caps, attached CLI overrides; reported via JSON/verbose | file-mode runtime keys parsed/validated/reported; no ldmf temp spill/thread mapping in current decoder |
| `arc.ini` | external compressor entries `packcmd`/`unpackcmd` with `{options}`, `$$arcdatafile$$.tmp`, `$$arcpackedfile$$.tmp` | simulated FreeArc invocation via `lolz_x64.exe -mtt0 -mt3 -d64m ...` alias validated byte-exact | real `arc.exe`/`unarc.exe` still not installed |
| CLS transfer mode | `cls-lolz.dll` launches `cls-lolz_x64.exe d - - -idx=NN`, shared named events/mappings, cmd 1/2/3 | invocation detected; `--print-json`/`--print-command` describe it; Linux execution refused cleanly exit 1 | Windows named-object worker/DLL implementation remains future work (§4/§6) |
| console text / exit codes | banner + settings dump; `-1` failures; silent decoder errors | not byte-identical (project policy); banners on no-arg pack/unpack exit 0; clean errors/family exits | documented compatibility promise is "command/config works" |

---

## 2. Packer option mapping

`src/fpc/loly_compat.pas` parses each single-dash token with the same rules as
`tools/compat/legacy_cli.py` (`atoi`-style decimal prefix, trailing unit/colon text ignored),
applies the original CLI-level clamps, and maps the result directly into `TlolyEncOptions`
fields (the equivalent modern `loly a` command line shown in the table is still produced for
`--print-command`/`--print-json` diagnostics; modern defaults `--level=3`, dict 64M, block 32M,
parser-paths 4, ldmf on, ldmf-parser 0, detect on, oh 12, os 8, fba 256, fbb 0, lmode 0 match
the original defaults for the mappable fields, so no `--level` is passed unless requested via
compat `--level=N`).

| legacy token | original parse/meaning (default) | modern switch emitted | notes / gaps |
|---|---|---|---|
| `-d<N>` (`-d16m`, `-d64m`, `-d24m`) | `atoi(rest)>>4` in 16 MB units; clamp 1..127 (64M) | `--dict=<code*16>M` | e.g. `-d24m` -> 16M, `-d4096m` -> 2032M; original per-input cap not reproduced |
| `-mtb<N>` | `(atoi>>1)-1`, block MB `2*code+2`, 2..512 (32M) | `--block-size=<even>M` | odd MB rounded down; `-mtb33m` -> 32M; `mtt1` combined clamp not reproduced |
| `-mt<N>` | stored `N-1` u8, clamp 0..15; `-mt0` wraps to 16 threads (1) | `--threads=<1..16>` | mapped to C encoder workers/multi-stream (WP29); exact original scheduling/ratios differ (allowed policy) |
| `-mtt<0/1>` | lmode bit31 (0 interleaved, 1 independent) | `--lmode=0|1` | implemented; when `mtt1`, compat forces `--ldmf=off` (original validation) |
| `-tt<N>` | parser paths, clamp 1..256 (4) | `--parser-paths=N` | modern maps to chain depth/DP paths; not algorithm-identical |
| `-oh<N>` | 8..14 (12) | `--oh=N` | implemented (optimal parser) |
| `-os<N>` | 0..oh, original clamps `min(os, oh)` (8) | `--os=N` | compat clamps against final effective `oh` before emitting |
| `-fba<N>` / `-fbb<N>` | 0..4096; each clears the other (256 / 0) | `--fba=N` or `--fbb=N` (last token only) | original mutual clear + default `fba256 fbb0` preserved |
| `-ldmf<0/1>` | header byte8 bit0 (1) | `--ldmf=on|off` | implemented by C ldmf encoder (WP26); blobs bit-exact for no-match/active spans; improvements allowed |
| `-ldl<N>` | min length 5..12; values <5 wrap to 12 (8) | `--ldmf-min-len=N` | mapped to min long-match length `1<<N` |
| `-ldc<N>` | memory ratio 0..9; negatives -> 9 (1) | `--ldmf-memory=N` | mapped to hash budget `16 MiB << min(N,4)` (approximation) |
| `-lde<N>` | parser level 0..2 (0) | `--ldmf-parser=N` | mapped to grid step 16/8/4 (approximation) |
| `-dt<0/1>`, `-dt` | detection enable (1); `-dt0` off, other char/absent = on | `--detect=on|off` | mapped; the original packer's `-dt0` output can be corrupt with `-mt>1` (`docs/re/fuzz-notes.md`), loly's is not affected |
| `-dto/-dta/-dtm/-dtf/-dtd` | detection sub-flags (1/0/1/0/1); if all five 0 battery forces detection off | aggregate `--detect=off/on` | selective sub-detector disabling unsupported; subflags recorded |
| `-dtw/-dtp/-dtb` | width algorithm / probs / brute knobs (1/1/0) | ignored (accepted) | tolerated like original; modern detector has no switch |
| `-pc<N>` | position context 0..4 (2) | ignored (accepted) | no modern switch; stream valid |
| `-cm<0/1>` | context mixer (1) | ignored (accepted) | modern encoder defaults cm=1; `-cm0` not exposed on CLI |
| `-dmXY` / `-gmXY` | DXT/raw model digits (34 / 00) | ignored (accepted) | modern detection auto-selects models; no CLI override |
| `-al<n>`, `-x<n>`, `-ac<n>` | parser tuning (1/0/0) | ignored (accepted) | no modern switch |
| `-mc<N>`, `-bc/-bm/-blo/-bll/-blr<N>` | matchfinder/model knobs | ignored (accepted) | no modern switch |
| `-lm<N>`, `-rt<N>`, `-rd<N>`, `-rmc<N>` | literal-model / rolz options (0/0/64M/256) | ignored (accepted) | `-rt2` original crashes; compat ignores safely |
| `-trace`, any other `-zzz` | ignored by original (`-trace` fails `arg[2]=='t'` check); token shorter than 3 chars aborts parse | ignored (recorded for `--verbose`); short single-dash token -> usage error 2 | double-dash tokens tolerated; `--` ends options as compat extension |
| `-mtt0:mt3:d64m` | parsed as `-mtt` with `atoi("0:...")=0`, rest discarded | `--lmode=0` + note | FreeArc normally splits, so only malformed direct calls hit this |
| `-m=lolz:...` | not a packer option; `arc.exe` owns it | ignored with note; helper expands for tests | verified from `encoder-options.md` |

Unmapped-but-recognised tokens are never passed to modern `loly` (which would reject them) and
never fail the pack; they are listed in `--print-json` / `--verbose`.

### FreeArc `arc.ini` and `{options}`

The shipped `ref/pack/arc.ini` is:

```ini
[External compressor:lolz]
header = 0
packcmd = lolz_x64.exe {options} $$arcdatafile$$.tmp $$arcpackedfile$$.tmp
```

`pack.bat` runs `arc.exe ... -m=lolz:mtt0:mt3:d64m ...`. `arc.exe` parses its own method
specification and passes `-mtt0 -mt3 -d64m` as `{options}` (separate tokens, each starting `-`);
the original packer never sees `-m=lolz:...`. `header = 0` stays unchanged because lolz writes
its raw stream directly, with no FreeArc wrapper header. For drop-in use, replace the original
`lolz_x64.exe` with the compat wrapper/alias of the same name (on Windows a native
`lolz_x64.exe`; on Linux the wrapper in `tools/compat/`), or edit `packcmd` to invoke
`loly-compat`/`legacy_cli.py` with the same placeholders. The prototype supplies
`parse_arc_ini`, `arc_packcmd_context`, `arc_unpackcmd_context`,
`expand_freearc_method_options` and tests a simulated FreeArc invocation (placeholders
expanded, `{options}` tokens, stream decoded byte-exact). `unpackcmd` does not appear in the
shipped `arc.ini` (unarc uses the CLS DLL convention); the helper supports the common external
form `unpackcmd = cls-lolz_x64.exe $$arcpackedfile$$.tmp $$arcdatafile$$.tmp`. No FreeArc
executable was found in PATH or the project; real `arc.exe`/`unarc.exe` testing is still open.

---

## 3. Decoder file mode and `CLS.ini`

Original invocation: `cls-lolz_x86/x64.exe <input_file> <output_file>` (file mode when the
worker parser does not see the literal `-` placeholders plus `-idx=NN`). The x86 filename
state machine ignored tokens starting `/` or `\`; the native compat layer deliberately fixes
this so POSIX relative and absolute paths work. Unknown `-...` tokens are tolerated like the
original; recognised CLS keys override `CLS.ini`. The native implementation calls
`loly_decode` directly through `TlolyDecOptions`; the modern command line below is the
diagnostic `--print-command`/`--print-json` equivalent (also what the WP28 prototype spawned):

Equivalent modern command:

```text
loly x [-q] -f --max-output=0 [--threads=N] --output OUTPUT -- INPUT
```

- `-f` gives the original overwrite-on-create semantics; `--no-overwrite` disables it.
- `--max-output=0` is passed because the original decoder had no output cap; the modern
  `x` default (the destination's free space) is not part of the legacy behaviour. Compat
  `--max-output=SIZE` can set a cap.
- Atomic temp + rename and clean errors stay those of the modern layer; output == input is
  refused even with `-f` (original would truncate the input; safety policy forbids reproducing
  that). An output path naming a directory or ending in a separator is refused early (modern
  `-o` would treat a directory as an output directory).
- File-mode unpack does not need `Bufsize`/transfer sizes (they describe CLS mapping buffers),
  and the current loly decoder has no ldmf temp-spill file or explicit worker-thread count; the
  keys are parsed/validated/reported (`--verbose`, `--print-json`) and accepted without error.

### `CLS.ini` parsing and effective values

Path resolution: `--cls-ini`, else `$LOLY_COMPAT_CLS_INI`, else `<exe dir>/CLS.ini`
(original), else `<cwd>/CLS.ini` (convenience; original only checks the exe dir). Section name:
`--section`, else derived from the executable stem: for `cls-lolz_x64.exe`,
`base = stem[:-4] = "cls-lolz"` and `section = stem[4:-4] = "lolz"`; anything else defaults
to `lolz`. INI section/key matching is case-insensitive like Win32
`GetPrivateProfileStringA`.

| key | original default / floor / cap | original use | compat prototype |
|---|---|---|---|
| `Bufsize` | `1024k`; floor 512 KiB; handshake cap 256 MiB | mapping handshake `map[0]`; DLL splits into 4 ring slots | parsed/clamped; simulated handshake uses it |
| `transfer_ReadBufsize` | `512k`; floor 64 KiB | size of `Global\Read_MapFile_...` (`map[4]`) | parsed/clamped; simulated |
| `transfer_WriteBufsize` | `1024k`; floor 64 KiB | size of `Global\Write_MapFile_...` (`map[8]`) | parsed/clamped; simulated |
| `MaxThreadsUsage` | `75%`; percent of CPU count, clamped 1..NCPU | mtt1 worker thread count | parsed/clamped (`os.cpu_count()`); not mapped in file-mode `loly x` (decoder auto; `--threads` accepted but currently no-op) |
| `MaxMemoryUsage` | `75%`; floor 32 MiB | mtt1 memory budget | parsed/clamped; host-dependent percent base approximated (sysconf vs GlobalMemoryStatusEx); unused currently |
| `ldmfTempPath` | empty; separator appended if non-empty | ldmf VM spill path `<path>temp_<id>.ldmf` | parsed/normalized; not used (loly decodes ldmf in memory) |
| `ldmfMaxMemoryUsage` | `75%`; floor 32 MiB | ldmf per-thread cache budget | parsed/clamped; not used |
| `ldmfDeleteTmp` | missing => **1 (true)**; shipped `0` | delete ldmf temp on cleanup | parsed bool; not used |

Numeric syntax parsed like the original helper: decimal integer with optional `k/K`, `m/M`,
`g/G` binary suffix or `%`/`p` percentage (percentage clamped 0..100 of base), then floor.
CLI override tokens are attached (`-Bufsize=512k` or `-Bufsize512k`), anywhere in argv. The
original CLI key comparison is byte-exact and uses lowercase `s` in
`transfer_ReadBufsize`/`transfer_WriteBufsize` (while the shipped INI uses `ReadBufSize` /
`WriteBufSize`, which works because INI lookup is case-insensitive); the prototype accepts
key names case-insensitively as an improvement.

---

## 4. CLS transfer mode (v0.10 bridge protocol)

### 4.1 Exact protocol (verified from `docs/re/x86-and-cls.md`)

1. `unarc.exe`/Inno `unarc.dll` loads `cls-lolz.dll` (PE32, export `ClsMain`, internal export
   name `cls-uni.dll`, same hash as v21a7 `cls-lollypop2.dll`; generic, no version string) and
   calls `int __cdecl ClsMain(int op, CLS_CALLBACK cb, void* instance)`.
2. `ClsMain` op dispatch: `1` INIT / `2` DONE -> `0`; `3` COMPRESS / `4` DECOMPRESS -> worker
   launch + service loop; anything else incl. `5` PREPARE_METHOD -> `-2` (not implemented).
3. DLL derives `base` from its own filename without extension (`cls-lolz`), picks free suffix
   `NN` in `00..99` by probing session-local event `IOEvent_<base><NN>`, creates
   `IOEvent_<base><NN>`, `IOCompleteEvent_<base><NN>`, `IO_MapFile_<base><NN>` (256 bytes), and
   launches `<dll dir>\<base>_x64.exe` (WoW64) or `_x86.exe` (32-bit) with cwd = DLL directory:
   `<exe> <d|e> - - -idx=<NN>` (`d` for op 4, `e` for op 3). `CreateProcessA` has no inherited
   handles. It waits up to 30 s for the worker handshake on `IOEvent`.
4. Worker derives base by removing the last 4 chars of its stem (`_x86`/`_x64`), section =
   `stem[4:-4]`, reads `<exe dir>\CLS.ini` `[section]` plus attached CLI overrides. Mapping
   mode is selected by the literal `-` placeholder state plus `-idx=NN`; the `e`/`d` argv token
   is ignored by the decoder. Worker opens the two events/IO map, creates
   `Global\Read_MapFile_<base><NN>` of size `transfer_ReadBufsize` and
   `Global\Write_MapFile_<base><NN>` of size `transfer_WriteBufsize`, writes handshake
   DWORDs `map[0]=min(Bufsize, 256 MiB)`, `map[4]=ReadBufsize`, `map[8]=WriteBufsize`,
   `SetEvent(IOEvent)`, waits `IOCompleteEvent`.
5. DLL reads the handshake, acks `IOCompleteEvent`, opens both `Global\` mappings, allocates
   four ring buffers of `map[0]/4` (128 KiB each for shipped 512k), starts callback-reader
   thread (callback op `CLS_FULL_READ=0x1000`, fills slots, short/negative marks EOF/error),
   and enters the service loop.
6. Service loop (strict ping-pong on the two auto-reset events; single map slot):
   - worker sets `map[0]=1`, `map[4]=N`, signals `IOEvent`, waits `IOCompleteEvent`, reads
     `map[8]`: DLL copies up to N bytes of compressed input from the ring into Read view; 0 =
     EOF, negative = error.
   - worker sets `map[0]=2`, `map[4]=len`, writes decoded bytes into Write view, signals/waits,
     reads `map[8]`: DLL calls `callback(instance, CLS_FULL_WRITE=0x1800, WriteView, len)`;
     negative return = error.
   - worker sets `map[0]=3`, `map[4]=result`, signals/waits, reads `map[8]`: DLL acks
     `map[8]=0` and returns `map[4]` from `ClsMain`.
   - Watcher thread polls the worker process every 100 ms; if it exits before finish, watcher
     synthesises `map[4]=-1`, `map[0]=3`, `SetEvent(IOEvent)`.
7. ldmf/mtt1 paths in the original worker parse `CLS.ini` memory/thread/ldmf temp keys and may
   spawn decode threads and spill to `<ldmfTempPath>temp_<id>.ldmf`.

`MapFile` names are session-local for events/IO map, `Global\` for Read/Write mappings. All
sizes are 32-bit DWORDs; `Bufsize` is capped at `0x10000000`; slot size is `Bufsize >> 2`.

### 4.2 Feasibility and what is needed for real unarc/Inno

- **Worker replacement (smallest path):** keep the original generic `cls-lolz.dll` and drop in
  a loly-built `cls-lolz_x64.exe` (and optionally `cls-lolz_x86.exe`) in the same directory.
  It must implement the mapping-mode argv parser, `CLS.ini`/section derivation, Win32 named
  events/mappings (`CreateEventA`/`OpenEventA`, `CreateFileMappingA`/`OpenFileMappingA`,
  `MapViewOfFile`, `SetEvent`, `WaitForSingleObject`, including `Global\` names), the
  handshake, cmd 1/2/3 loop, and stream compressed input into the loly decoder via the sink
  callback (output chunked <= `transfer_WriteBufsize`). No native CLS DLL is needed for users
  who already have the original bridge DLL; naming constraints are rigid: `cls-<method>_<arch>.exe`
  must match the DLL base and derive `[lolz]`; renaming silently loses `CLS.ini` settings or
  breaks object names.
- **Self-contained drop-in:** because loly does not redistribute reference binaries, a full
  package for Inno/FreeArc should also supply a 32-bit Windows DLL named `cls-lolz.dll`
  exporting `ClsMain` (`__cdecl`), e.g. a thin bridge implementing the DLL half of this
  protocol (probing suffix, events/maps, ring reader, service loop, callback dispatch) and
  launching `cls-lolz_{x64,x86}.exe`, or an in-process decoder DLL (x86 codec + C ABI). The
  original DLL is 32-bit; on 64-bit Windows it runs under WoW64 and launches `_x64.exe`.
- **Bitness/toolchain on this host:** FPC 3.2.2 supports native Win64 x64 (and mingw-w64
  `x86_64-w64-mingw32-gcc` / `i686-w64-mingw32-gcc` are installed), so Win64 worker C/Pascal
  sources can be cross-compiled and import-checked here; Win32 x86 FPC cross RTL is not in the
  installed target list, so use mingw-w64 or add the FPC Win32 RTL. Actual runs need Windows
  VMs (`win10`/`win7`, `vm claim` per policy) or Wine.
- **Compression op (3):** the original worker's parser never compares the `e`/`d` token; it
  appears vestigial and op 3 likely fails unless a compressed stream is supplied (the worker
  always decodes). For real Inno/unarc use, decompression is the relevant path; a production
  bridge can return `-1`/not-supported for encode until a CLS encode design exists.

### 4.3 What was implemented/tested without Windows

`tools/compat/cls_protocol_mock.py` implements both sides over in-memory simulated named
objects and verifies:

- `ClsMain` op dispatch (`1/2` -> 0, `5` -> -2, `4` -> protocol, `3` uses `e` token);
- DLL launch argv `cls-lolz_x64.exe d - - -idx=NN`, suffix probing from `00` to `01` when `00`
  is occupied, session vs `Global\` names;
- handshake values: shipped-style `[lolz]` gives `(0x80000,0x80000,0x80000)` and slot size
  128 KiB; 64 KiB transfer-buffer config gives `(0x80000,0x10000,0x10000)`, forcing multiple
  cmd1 reads and multiple cmd2 writes; CLI overrides via worker argv (`-Bufsize=1m`,
  `-transfer_WriteBufsize=64k`) change the handshake;
- 4-slot ring callback reader (`CLS_FULL_READ`), input chunking, 9-byte header request first,
  cmd2 output chunks bounded by `transfer_WriteBufsize`, cmd3 finish result;
- real `build/loly x` decoding inside the simulated worker, byte-exact round-trip on
  multi-hundred-KiB payloads; invalid streams produce `cmd3 result -1` and no output
  callbacks; decoder exceptions map to `-1`;
- 51 mock checks pass, including the CLI/CLS.ini parser checks.

What cannot be established on Linux and remains for Windows VMs: actual Win32 named
object/session/`Global\` behaviour and privileges, `CreateProcessA`/`Wow64` DLL loading,
original `cls-lolz.dll` compatibility, real `unarc.exe` and Inno Setup `unarc.dll`, watcher
process-exit timing, concurrent unpackers/object suffix safety, path/Unicode edge cases. The
mock uses an equivalent FIFO ring abstraction, not the original internal slot-state byte
machine, so exact DLL ring timing is not proven.

---

## 5. Validation results

### Native results (Wave 10)

Reproduce:

```sh
make clean && make
make check                              # 137/137 modern CLI checks
tests/cli/compat_smoke.sh               # 277/277 native compat checks (oracle checks optional)
tests/run_diff.sh -- tests/decoders/loly.sh   # 112/112 decoder fixtures
```

- Native translation vs WP28 prototype: 39 pack + 8 unpack `--print-json` cases identical
  after fixing `LOLY_COMPAT_MEM_AVAIL=104857600` (host-memory percentages).
- Native file mode: 7 legacy profiles over committed fixtures decode byte-exact with
  modern `loly x` and native `compat unpack`; all overwrite/path/error cases pass; CLS.ini
  discovery/section/overrides/floors/caps verified; symlink alias dispatch verified;
  CLS transfer refusal/JSON/print-command verified; simulated FreeArc packcmd round-trip
  byte-exact; optional Wine oracle checks passed when Wine/reference present.
- Scratch logs: `/mnt/IA_LAB/agentes/loly/work/wp30/`.

### WP28 prototype results (historical, unchanged)

Reproduce:

```sh
python3 tools/compat/test_compat.py              # includes oracle when Wine/ref present
python3 tools/compat/test_compat.py --no-oracle
python3 tools/compat/cls_protocol_mock.py --test
```

Latest full run (`/mnt/IA_LAB/agentes/loly/work/wp28/test_compat.log`): **109 passed, 0 failed**
(58 CLI/oracle checks + 51 protocol-mock checks; oracle available: Wine 10 + reference
package).

Validated:

- Translation matrix: dict/block/thread/lmode/tt/oh/os/fba/fbb/ldmf/ldl/ldc/lde/dt mapping,
  clamping/wrap quirks, unmapped legacy tokens tolerated, colon truncation / `-m=` ignored,
  short-option rejection, print-json argv/config.
- File mode on 7 option profiles (default; `-mt1 -d16m`; `-mtt0 -mt3 -d64m`; `-mt2 -d16m -mtt1`;
  `-mt1 -d16m -ldmf0 -dt0`; full mapped set incl. `-mtb16m/-tt8/-oh13/-os7/-fba128/-fbb64/-ldl9/-lde1/-ldc2/-dt1`;
  unmapped legacy set) over committed fixtures (`text_64k`, `dxt5_16k`, `raw16_32k`,
  `random_16k`, `zero_16k`, `mixed_64k`):
  - all compat packs decode byte-exact with `build/loly x`;
  - 6 representative compat packs decode byte-exact with the original decoder via
    `tools/oracle/oracle.sh unpack`;
  - all compat unpack file-mode runs reproduce input byte-exact;
  - 3 original-packed streams (`-mt1 -d16m` ldmf, `-mt1 -d16m -mtt1`, `-mt2 -d16m -mtt0`)
    decode byte-exact through compat unpack.
- Overwrite behavior (pack twice, unpack over existing), relative/absolute paths, spaces,
  names starting `-` after `--`; clean exit codes for missing input (1), same input/output
  refused with input untouched (1), directory output (1), wrong positional count (2), malformed
  stream (1, no output published).
- `CLS.ini`: discovery next to `--exe-path`, shipped values/floors/deleteTmp, attached CLI
  overrides (including capital-S typo), percent/floor parsing, file-mode unpack with overrides.
- CLS invocation detection (`d|e - - -idx=NN` -> structured record, clear refusal in file mode),
  `arc.ini` parsing/expansion and simulated FreeArc packcmd run (wrapper + expanded `-mtt0 -mt3
  -d64m` on `mixed_64k.bin`) decoding byte-exact.

---

## 6. Recommended production design (status)

Items 1, 2, 3 and the file-mode fixture/test parts of item 6 are implemented natively in
`src/fpc/loly_compat.pas` + `tests/cli/compat_smoke.sh`. Items 4 and 5 (Windows CLS
transfer worker and optional own CLS DLL) remain future Windows work; the analysis below is
retained as the implementation blueprint.

1. **Entry points and naming.** Ship a native `loly-compat` binary (FPC safety layer + C codec,
   same build as `loly`) with `pack`/`unpack` modes, plus alias names or small launchers:
   - Unix: `lolz_x64.exe` -> compat pack, `cls-lolz_x64.exe`/`cls-lolz_x86.exe` -> compat unpack
     (`argv[0]` mode detection, or `loly compat pack|unpack`; keep the modern `loly` commands
     untouched).
   - Windows: actual `lolz_x64.exe` / `cls-lolz_x64.exe` / `cls-lolz_x86.exe` PE binaries
     (FPC Win64 for x64; mingw-w64/Win32 FPC RTL or C for x86), and optionally a 32-bit
     `cls-lolz.dll` exporting `ClsMain` as described in §4.2.
   - Keep the legacy layer out of the modern parser: legacy args are translated/validated in
     its own unit, then call the same C ABI (`loly_decode`, `loly_encode`, `loly_inspect`) and
     the same FPC atomic-I/O/overwrite/signal helpers rather than spawning a subprocess as the
     Python prototype does.
2. **Direct ABI mapping instead of CLI flags.** Map packer options into `TlolyEncOptions`
   directly (dict bytes, block bytes, lmode, parser paths, oh/os, fba/fbb, ldmf fields, detect)
   and decoder to `TlolyDecOptions` (max_output=0 for legacy file mode, threads hint). This
   avoids modern CLI range differences and allows future exposure of cm/pc/dm/gm/bm/etc. until
   then either ignore-with-note or reject per compatibility policy.
3. **Overwrite/path safety.** Default legacy entry to overwrite (`-f` equivalent, because the
   original opens output with truncate) while refusing output == input and directories; offer a
   compat opt-out flag; keep atomic temp/rename and fsync behavior. Preserve `--max-output=0`
   default for legacy unpack.
4. **CLS transfer worker (Windows).** Implement the worker in FPC Win64 first:
   - parse `d|e - - -idx=NN` and `<exe> <in> <out>` file mode; derive base/section exactly
     (`cls-<method>_<arch>.exe`); parse `<exe dir>\CLS.ini` `[section]` with defaults/floors
     and CLI overrides;
   - Win32 objects with exact names, handshake, 4-slot ring/callback semantics, cmd1/cmd2/cmd3;
   - feed compressed bytes from cmd1 into `loly_decode` with a sink that emits cmd2 chunks
     <= `transfer_WriteBufsize` (or buffer in-memory for simplicity with bounded chunking);
     finish with `map[4]=0` or negative error; never MessageBox/abort on malformed input;
   - map `Bufsize`/transfer buffers to handshake; ldmf temp keys/threads only when codec
     supports spill/threads; honor `ldmfDeleteTmp` defaults if spill is added;
   - open a minimal `Global\` mapping test in Wine/VM first; then test with original
     `cls-lolz.dll` + `unarc.exe` (`-dp_TEST`) and Inno Setup extraction.
5. **Optional own CLS DLL.** Implement minimal 32-bit `cls-lolz.dll` (`ClsMain` export,
   `__cdecl`, op 1/2/3/4/5 dispatch, suffix probe, event/map creation, reader ring, service
   loop, callback dispatch, watcher) if reference DLL cannot be assumed present. Keep
   `base`/section derivation identical to original; consider embedding the x86 decoder or
   keeping worker-exe architecture for x64 performance.
6. **Tests.** Promote `tools/compat/test_compat.py` cases into the repo test suite (without
   depending on Wine in CI when unavailable); add Windows VM tests for naming/CLS.ini section
   derivation, concurrency suffix handling, original DLL + `unarc.exe`, Inno `unarc.dll`,
   malformed stream error path, Very large output (no 256 MiB cap), and `arc.ini` packcmd with
   real `arc.exe` if a freely available build is installed later.

---

## 7. Honest gaps / open items

- The native layer lives inside `build/loly` on Linux (validated) and is not yet a Windows
  drop-in binary: the FPC OS layer (`loly_sys.pas`), Win32 named-object CLS worker/DLL, and
  Windows alias copies remain future work. Console text/banners/settings and exit `-1`
  (255) conventions are intentionally not byte-identical; scripts must rely on nonzero
  failure rather than exact text.
- The WP28 Python prototype remains in `tools/compat/` unchanged as a reference; native
  code does not spawn Python or `build/loly a`/`x`.
- `--threads` is mapped to the C encoder's multithreading/multi-stream layer (WP29):
  `mtt0` splits into per-thread streams (`mt` cap 16), `mtt1` parallelizes independent
  blocks.  Output bytes/ratio can differ from the original (each stream resets models)
  and scheduling is not algorithm-identical.  `-mtt1` forces `ldmf=off` as in the
  original.
- `-ldmf/-ldl/-ldc/-lde` now map to the C ldmf encoder (WP26) using hashed long-distance
  spans with approximations for memory/parser mapping (see table above); streams remain
  valid and original-decoder-compatible. `-pc/-cm/-dm/-gm/...` model pins remain ignored.
- Model/tuning pins (`-pc`, `-cm`, `-dmXY`, `-gmXY`, `-al`, `-x`, `-ac`, `-mc`, `-bc`, `-bm`,
  `-blo`, `-bll`, `-blr`, `-lm`, `-rt`, `-rd`, `-rmc`) have no modern CLI switches and are
  ignored (accepted); original defaults align for `cm=1`, `dm=34`, `gm=00`, so default scripts
  are unaffected, but explicit non-default model choices are not honored.
- Original input-size-dependent clamps (`dict`/`block`/`mtt1` combination) are not reproduced;
  the modern encoder applies its own legal clamps, so compressed bytes/size can differ from
  the original (allowed by project policy; format compatibility verified).
- `CLS.ini` thread/memory/ldmf-temp keys are parsed but not mapped in file-mode unpack (loly
  decoder auto-threads/in-memory; no ldmf temp spill); percent memory is host-dependent and
  approximated on Linux.
- CLS mapping transfer mode is **not** implemented as a Windows executable here; only its
  invocation detection and a Linux protocol simulation exist. Real named events/mappings,
  original `cls-lolz.dll`, `unarc.exe`, Inno Setup, WoW64, and `Global\` privilege behavior
  were not exercised; no free FreeArc executable was available, so `arc.ini` was tested by
  simulating the exact command line.
- The mock ring uses a clean FIFO/condition implementation rather than the original's exact
  4-slot state-byte rotation; wire commands, sizes, ordering, chunking and real decoder data
  path are validated, but exact DLL timing/race behavior is not.
- POSIX absolute paths work as an improvement over the original x86 worker's `/`/`\` token
  ignore; Windows paths/Unicode/long paths/UNC and case-insensitive filesystem quirks remain
  for Windows testing. Same-input-as-output is refused safely instead of reproducing the
  original destructive behavior. `--` and long compat options are extensions not present in the
  original grammar.
