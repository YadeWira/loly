# WP4 — `lolz_x64.exe` packer: CLI options, parameter mapping, stream header, detection, architecture

Scope: static analysis of `/mnt/IA_LAB/agentes/loly/ref/pack/lolz_x64.exe`
(749056 bytes, PE32+ x86-64, sha256 `1a70827ef4062f8bb744a4b9d944e13f9b48453970e3c910268bd276399c8d42`).
Tools used: `objdump -d -M intel --no-show-raw-insn`, `rabin2`, `strings -a -n 4`, `python3 -I`
(scratch: `/mnt/IA_LAB/agentes/loly/work/wp4/dis.txt`, `str4.txt`, `functions.txt`).
No REA MCP, no Wine/oracle, no binary modification. All addresses below are image VAs
(image base `0x140000000`). File-offset map for the sections used:
`.text` file `0x400`→VA `0x140001000`; `.rdata` `0x8c600`→`0x14008e000`;
`.data` `0x9f800`→`0x1400a2000`; `.pdata` `0xa3c00`→`0x1400a9000`;
`_RDATA` `0xa6600`→`0x1400ac000`; `.debug_o` `0xa7800`→`0x1400ae000`.

**Confidence labels**: [C] confirmed from code/constants, [M] medium (strong indirect
evidence), [H] hypothesis / needs WP3/WP6/WP7/WP8 confirmation.

---

## 1. CLI parsing, banner, settings dump, FreeArc-style options

### 1.1 Entry and top-level flow

- `main` = `0x140001000` (called by CRT `__scrt_common_main_seh` at `0x140079e73`), args in
  `ecx=argc`, `rdx=argv`.
- Banner printed first with two `printf`-wrapper calls (`0x1400023a0`):
  - `0x14000103a` → string `0x1400a2130` = `"\nlolz\0"` (so output starts with a newline,
    then `lolz`);
  - `0x140001053` → string `0x1400a2136` = `" v22c4b [Dec 30 2018  16:44:58]\n\n"`.
  Full banner: `"\nlolz v22c4b [Dec 30 2018  16:44:58]\n\n"`.
  The same version data is also at `0x1400a2131` (`"lolz v22c4b [Dec 30 2018  16:44:58]"`).
- `0x140001083` calls the option parser `0x140002420(ecx=argc, rdx=argv,
  r8=&config, r9=&input_handle, [stack+0x20]=&output_handle)`.
  `config` is on main's stack at `rsp+0x23b8`; it is embedded at offset `+0x1c8` of the
  shared state object that begins at `rsp+0x21f0` (thread parameter field 0 points to that
  shared state). `input_handle` lives at `rsp+0x26c8`; `output_handle` at `rsp+0x2568`.
- `0x14000109e` calls the **settings printer `0x140002f20(config)` unconditionally**, even
  when parsing failed (no args, file error, too many files). Only afterwards does main test
  the parser result (`0x1400010a3`, `jl 0x1400018af` → returns `-1`).
- `0x1400023a0` is the varargs printf wrapper (stores `rcx` format, `rdx/r8/r9` + varargs on
  stack, calls `0x14007c970`/`0x14007df84`). Error/usage messages are C strings in `.rdata`.

### 1.2 Parser mechanics (`0x140002420`, validated by `0x140002c30`)

- Defaults are written first (`0x14000242d..0x1400024ec`) into the 0x? config struct (see §3).
- Loop over `argv[1..argc-1]`; `rsi` is the argv index, `rbx` counts non-option (file) args.
- Each argument is inspected by its first byte (`0x140002536`):
  - **If it does NOT start with `'-'`**: it is a file name.
    - First one (`rbx==0`): `fopen(name, "rb")` via `0x14007ba98`; handle stored at
      `*r9` (= main `[rsp+0x26c8]`, input). Then `fseek(handle,0,2)`, `ftell` → stored to
      `config+0x50` (qword input size), then `fseek(handle,0,0)` rewind
      (`0x140002545..0x14000258c`). On failure prints `"Can't open input file: %s"` at
      `0x14008e531`.
    - Second one (`rbx==1`): copies the name (inlined byte copy, no explicit length check)
      into the fixed buffer at `config+0x58`, opens `"wb"` (`0x14008e52e`) via
      `0x14007ba98`, stores the handle at `*[stack arg5]` = main `[rsp+0x2568]` (output)
      (`0x1400025d3..0x14000260e`). On failure prints `"Can't create output file: %s\n\n"`
      at `0x14008e54b`.
    - Any further file: prints `"You can specify only 2 files - input and output!\n\n"`
      (`0x14008e4fb`) and returns `-1` without validation.
  - **If it starts with `'-'`**: option parsing (`0x1400026e0`).
    - First computes `strlen(arg)` (`0x1400026e3..0x14000270b`) and **rejects any option
      shorter than 3 characters** (`cmp rax,3; jb 0x140002c00` returns `-1`). So `"-d"`
      or `"-x"` alone abort parsing; `"-d16m"`, `"-x0"`, `"-dt"` (length 3) pass this check.
    - Switches on `arg[1]`: `r11d = arg[1] - 'a'`; unsigned `<= 0x17` (`'a'..'x'`) indexes
      a 24-entry 16-bit jump table at `0x1400094240` (decoded below). Other letters (`'y'`,
      `'z'`, uppercase, digits…) are silently ignored (loop continues). A few table entries
      (`e,h,i,j,k,n,q,s,u,v,w`) point to the no-op `0x1400029b6` (ignored).
- Numeric parsing everywhere uses wrapper `0x14007e364` (a `strtol`/atoi-style base-10
  conversion; it stops at the first non-digit, so `-d16m` → 16, `-mtt0:...` → 0).
  There is **no `':'` or `'='` option syntax anywhere** in the packer: a token such as
  `mtt0:mt3:d64m` (no leading `-`) is treated as an input file name; a token
  `-mtt0:mt3:d64m` is parsed as `-mtt` with `atoi("0:mt3:d64m") = 0`, and the rest of the
  token is silently discarded. Options must be **separate argv tokens, each starting with
  `'-'`** [C]. FreeArc must therefore split `mtt0:mt3:d64m` into `-mtt0 -mt3 -d64m` before
  invoking the packer (FreeArc's own expansion is outside this binary; see open questions).
- After each option (or all argv) the parser calls validation `0x140002c30(config)`
  (`0x14000264c`), then returns 0 iff exactly 2 filenames were seen (`0x140002652`), else -1.
  With `argc==1` (`0x1400024e4 dec ecx; je 0x140002bf2`) it skips argv and calls validation,
  then returns -1; main still prints banner + settings.

### 1.3 Jump table for `arg[1]` (`0x1400094240`, 16-bit offsets + base `0x140002742`)

| `arg[1]` | target VA | handled forms (exact character positions, no `-` spelling check) |
|---|---|---|
| a | `0x140002b9f` | `-al<n>` → `atoi(arg+3)` → cfg+0x2a; `-ac<n>` → `atoi(arg+3)` → cfg+0x42 |
| b | `0x140002b02` | `-bc<n>` → cfg+0x1e; `-bm<n>` → cfg+0x1a; `-bll<n>`→cfg+0x1d; `-blo<n>`→cfg+0x1b; `-blr<n>`→cfg+0x1c |
| c | `0x140002ae3` | `-cm<n>` → cfg+0x04 |
| d | `0x1400029bb` | `-dmXY` (`arg[3]-'0'`→cfg+0x16=X, `arg[4]-'0'`→cfg+0x17=Y); `-dt...` (below); otherwise `-d<num>` → `atoi(arg+2)>>4` → cfg+0x00 |
| e,h,i,j,k,n,q,s,u,v,w | `0x1400029b6` | ignored no-op |
| f | `0x14000295e` | `-fba<n>` → cfg+0x2c and **cfg+0x30=0**; `-fbb<n>` → cfg+0x30 and **cfg+0x2c=0** (mutually exclusive) |
| g | `0x14000293d` | `-gmXY`: cfg+0x18 byte = `2*X + Y` (X=`arg[3]-'0'`, Y=`arg[4]-'0'`) |
| l | `0x1400028ae` | `-ldc<n>`→cfg+0x10; `-lde<n>`→cfg+0x0e; `-ldl<n>`→`n-5`→cfg+0x0d; `-ldmf<n>` (atoi at arg+5)→cfg+0x0c; `-lm<n>`→cfg+0x15 |
| m | `0x140002830` | `-mc<n>`→cfg+0x38; `-mtb<n>`→`(n>>1)-1`→cfg+0x24; `-mtt<n>`→cfg+0x20; `-mt<n>`→`n-1`→cfg+0x21 |
| o | `0x1400027f2` | `-oh<n>`→cfg+0x41; `-os<n>`→cfg+0x40 |
| p | `0x1400027d3` | `-pc<n>`→cfg+0x19 |
| r | `0x140002776` | `-rd<n>`→`(n>>1)-1`→cfg+0x08; `-rmc<n>` (atoi at `arg+4`, does not check the `'c'`)→cfg+0x3c; `-rt<n>`→cfg+0x14 |
| t | `0x140002757` | `-tt<n>` (requires `arg[2]=='t'`)→cfg+0x34 |
| x | `0x140002742` | `-x<n>` (atoi at `arg+2`)→cfg+0x29 |
| y,z etc. | — | ignored |

`-dt...` sub-dispatch (`0x1400029e2..0x140002ac7`; byte table at `0x1400094270`, targets
`0x140002a18 + byte`): `arg[3]`:

| `arg[3]` | cfg offset | option (recognized name) | default |
|---|---|---|---|
| `'w'` | +0x43 | `-dtw<n>` (width detect algo) | 1 |
| `'p'` | +0x44 | `-dtp<n>` (probs propagate) | 1 |
| `'b'` | +0x45 | `-dtb<n>` (brute detect) | 0 |
| `'o'` | +0x46 | `-dto<n>` (o1 detect) | 1 |
| `'a'` | +0x47 | `-dta<n>` **undocumented** (accepted, stored, used by detector) | 0 |
| `'m'` | +0x48 | `-dtm<n>` (raw graphic mm detect) | 1 |
| `'f'` | +0x49 | `-dtf<n>` **undocumented** (accepted, stored, used by detector) | 0 |
| `'d'` | +0x4a | `-dtd<n>` (dxt detect) | 1 |
| any other char (incl. digits) | +0x1f | `-dt<digit>`: stores `(arg[3]-'0')`; validation turns `>0` into 1. Thus `-dt1`/`-dt0` work; bare `-dt` (`arg[3]=NUL`, 0xD0) becomes 1 (enabled); `-dtc1` also becomes enabled (0x33→1). | 1 |

All recognized `-dt<letter><n>` values use `atoi(arg+4)` and are later clamped to 0/1.
The undocumented flags are real: `-dta` and `-dtf` are stored and read by the detection
driver (`0x140045612`, `0x1400467ba`, `0x1400467c4`) and detector init.

### 1.4 The two `Usage:` strings in `.rdata`

`0x140094cbc` `"Usage: %s input_file output_file"` and `0x140094ce0`
`"Usage: %s segment_size input_file [-trace]"` are **not lolz's CLI usage**. They are
entries 13 and 14 of a 12-entry, 16-byte-stride message table at `0x140094880`
(entries `{u32 id, u32 flags, char *msg}`, ids 0x0a..0x15, including
`"Conversion from text file %s to binary %s completed"` at `0x140094d0c`,
`"segment_size = 0x%x = %d"` at `0x140094d40`, `"Cannot allocate memory to hold segment"`,
`"Input file: %s corrupted"`, `"Dynamic profile created..."`). No code in `lolz_x64.exe`
references the table or any of these strings (no RIP-relative xrefs in the whole `.text`,
no pointer to the table anywhere in the image). They belong to statically linked compiler
runtime/profiling support (see §6) and are dead data for the packer. `[-trace]` is not
implemented by lolz: `-trace` starts with `t`, and the `t` branch only accepts `-tt<n>`
(`arg[2]=='t'`), so `-trace` is silently ignored [C].

### 1.5 Complete option table (name → config offset → parsing → validation → default)

Config struct base is passed as `r8` to the parser and as `r14` to encoder-context init
`0x140066800`; offsets are relative to that base (main stack `rsp+0x23b8` = shared state
`+0x1c8`). “stored” is what actually sits in the struct; “displayed” is what the settings
printer shows.

| Option | cfg off | size | stored encoding | default | validation (`0x140002c30`) | notes / header |
|---|---|---|---|---|---|---|
| `-d<MB>` | 0x00 | u32 | `atoi>>4` (MB/16) | 4 (=64 MB) | clamp to `[1, min(127, ceil(S_eff/16MB))]` (S_eff = S/mt if mtt=0 else S) | header B bits13-19; displayed `stored*16` “m” |
| `-cm<0/1>` | 0x04 | u8 | atoi | 1 | `>0→1` | header A bit30 |
| (none) | 0x05 | u8 | — | 1 | `>0→1` | **no CLI option**; header A bit29; init uses 0 vs nonzero → threshold 7 vs 0x16 (`E+0x250`). Internal flag |
| `-rd<MB>` | 0x08 | u32 | `(atoi>>1)-1` | 0x1f (=64 MB) | clamp `0..255` (unsigned; negatives→255) | header B bits0-7; MB=`2*code+2`; used only if rt!=2 |
| `-ldmf<0/1>` | 0x0c | u8 | atoi | 1 | `>0→1` | header byte8 bit0 (plus gm) |
| `-ldl<5..12>` | 0x0d | u8 | `atoi-5` | 3 (=8) | clamp code `0..7` (u8 wrap means `-ldl0..4` → 12) | not in global header; ldmf context |
| `-lde<0..2>` | 0x0e | u8 | atoi | 0 | `>=2→2` | not in header |
| `-ldc<0..9>` | 0x10 | u32 | atoi | 1 | `min(9, val)` (neg→9) | init converts to `1<<(ldc+31)` clamped 0xff (`E+0x1f8`); stored in header? not in first 9 bytes |
| `-rt<0..2>` | 0x14 | u8 | atoi | 0 | `>=2→2` | header B bits11-12; 0=lz,1=lz+rolz,2=rolz only (strings `0x14009402a/43/60`) |
| `-lm<0..4>` | 0x15 | u8 | atoi | 0 | `min(4,val)` | header B bits8-10; literal-model mode (5 strings `0x14009407b..114`) |
| `-dmXY` | 0x16,0x17 | u8×2 | digits X,Y (not atoi; `arg[k]-'0'`) | 3,4 | `pminub` limits X≤3, Y≤4 | header A bits26-28 (X), 23-25 (Y); DXT color/alpha model |
| `-gmXY` | 0x18 | u8 | `2*X+Y` | 0 (`00`) | clamp byte ≤7 (`pminub 7`) | header byte8 = `(gm<<1)|ldmf`; displayed X=>>1,Y=&1 |
| `-pc<0..4>` | 0x19 | u8 | atoi | 2 | `pminub 4` | header A bits20-22; ignored by encoder when dt=1 (code 0x14000322f) |
| `-bm<0..6>` | 0x1a | u8 | atoi | 4 | **no clamp in validate** (printed max 6; header 4 bits) | header A bits0-3; init stores `8-bm` at E+0x202 |
| `-blo<0..8>` | 0x1b | u8 | atoi | 8 | no clamp | header A bits16-19; init `8-blo` E+0x204 |
| `-blr<0..6>` | 0x1c | u8 | atoi | 4 | no clamp | header A bits12-15; init `8-blr` E+0x205 |
| `-bll<0..8>` | 0x1d | u8 | atoi | 8 | no clamp | header A bits8-11; init `8-bll` E+0x206 |
| `-bc<0..6>` | 0x1e | u8 | atoi | 4 | `min(6,val)` | header A bits4-7; init `8-bc` E+0x207 |
| `-dt<0/1>` | 0x1f | u8 | see §1.3 | 1 | `>0→1`; auto-forced 0 if dto=dta=dtm=dtf=dtd=0 | not in global header; gates detection |
| `-mtt<0/1>` | 0x20 | u8 | atoi | 0 | `>0→1` | header A bit31; main framing/mt mode |
| `-mt<1..16>` | 0x21 | u8 | `atoi-1` | 0 (=1) | `min(15, val)` (u8; `-mt0` wraps to 0xff→15 → 16 threads) | header B bits20-23; main creates `mt` encoder threads |
| (none) | 0x28 | u8 | — | 1 | not touched | **no CLI option**; copied to E+0x210; init allocates `0x16` vs `7` threshold depending on 0x05 too; semantics unknown |
| `-mtb<2..512>` | 0x24 | u32 | `(atoi>>1)-1` | 15 (=32 MB) | cap `min(code, cap2)` where `cap2=min(255, ceil(S_eff/2MB)-1)`; then if mtt==0 `code=min(code, 4*dict-1)`; if mtt==1 special combined clamp (see §1.6) | header B bits24-31; MB=`2*code+2` |
| `-x<0..2>` | 0x29 | u8 | atoi | 0 | `>=2→2` | not in header; copied E+0x211; “slow parser mode (mlr)” |
| `-al<0/1>` | 0x2a | u8 | atoi | 1 | `>0→1` | not in header; copied E+0x212 |
| `-fba<0..4096>` | 0x2c | u32 | atoi | 256 | clamp ≤4096 | parser clears fbb; not in header; E+0x220=max(fba,fbb), flag E+0x213=fbb>fba |
| `-fbb<0..4096>` | 0x30 | u32 | atoi | 0 | clamp ≤4096 | parser clears fba; not in header; E+0x220/E+0x213 |
| `-tt<1..256>` | 0x34 | u32 | atoi | 4 | clamp `[1,256]` | not in header; E+0x228; allocates parser table (`tt*124*((1<<oh)+1)+0x151c`) |
| `-mc<2..1023>` | 0x38 | u32 | atoi | 128 | clamp `[2,1023]` (u32; neg→1023) | E+0x230; lz mf cycles |
| `-rmc<2..1023>` | 0x3c | u32 | atoi (from arg+4; ignores char) | 256 | clamp `[2,1023]` | E+0x238; rolz mf cycles; printed only if rt!=2 |
| `-os<0..oh>` | 0x40 | u8 | atoi | 8 | `min(os, oh)` (u8; ≤255) | E+0x240=`1<<os`; not in header |
| `-oh<8..14>` | 0x41 | u8 | atoi | 12 | clamp `[8,14]` | E+0x248=`1<<oh`; not in header; parser allocation size |
| `-ac<0/1>` | 0x42 | u8 | atoi | 0 | if `rt>1` forced 0; else `<=0→0`/`>0→1` (negatives stored as low byte) | E+0x203 flag `ac!=0`; not in header |
| `-dtw` | 0x43 | u8 | atoi | 1 | `pminub 1` | printed only if dtm or dtd nonzero |
| `-dtp` | 0x44 | u8 | atoi | 1 | `pminub 1` | |
| `-dtb` | 0x45 | u8 | atoi | 0 | `pminub 1` | |
| `-dto` | 0x46 | u8 | atoi | 1 | `pminub 1` | |
| `-dta` | 0x47 | u8 | atoi | 0 | `pminub 1` | undocumented; not printed |
| `-dtm` | 0x48 | u8 | atoi | 1 | `pminub 1` | |
| `-dtf` | 0x49 | u8 | atoi | 0 | `pminub 1` | undocumented; not printed |
| `-dtd` | 0x4a | u8 | atoi | 1 | `pminub 1` | |
| — | 0x50 | u64 | input file size (`ftell`) | — | — | used in validation and main loop |
| — | 0x58 | char[] | output file name copied from argv | — | — | main `strcat(name,".tmp")` at `0x1400010b8` |

Also accepted by parser but ignored (no cfg field): `-rt` strings are printed via table
`0x14008e808`; `-lm` strings via `0x14008e820`; `-rt[0..2]` string labels are in
`0x14009402a`, `0x140094043`, `0x140094060`; `-lm` labels `0x14009407b..0x140094114`.

### 1.6 Validation details worth knowing (`0x140002c30`)

Let `S` = `config+0x50`, `T = min(config.mt-1,15)+1`, `S_eff = S/T` if `mtt==0` else `S`.
- `cap16 = min(127, (S_eff+0xffffff)>>24)` (ceil to 16 MB, capped 127); `dict =
  max(1, min(dict, cap16))`.
- `cap2 = min(255, ((S_eff+0x1fffff)>>21) - 1)` (unsigned; for `S_eff=0` the `0-1`
  becomes 0xffffffff and the `min(255)` gives 255); `mtb=min(mtb,cap2)`.
- If `mtt==0`: `mtb = min(mtb, 4*dict - 1)`; i.e. actual block size ≤ dict_MB/2.
- If `mtt==1`: combined value
  `v = max(dict<<24, (mtb+1)<<21) & 0xff000000; if v < 0x20000000 keep v else 0x20000000`
  (floor to 16 MB, cap 512 MB); then `dict = v>>24`, `mtb = (v>>21)-1`.
  (This is why `-d64m -mtt1` and large `-mtb` interact; default `dict=64MB`,
  `mtb=32MB` → max=64MB, v=0x04000000, dict stays 4, `mtb=(v>>21)-1=31` → block
  MB=`2*31+2=64 MB` in mtt1 mode; arithmetic [C], intended semantics open.)
- `-mt0` byte wrap: parser stores `atoi-1` into u8; validation clamps unsigned `min(15,val)`
  so `0xff`→15 → 16 threads (quirk).
- Detection auto-off: `dto=0 && dta=0 && dtm=0 && dtf=0 && dtd=0` forces `config+0x1f=0`
  (`0x140002f0c..0x140002f1a`). `-dtp`, `-dtb`, `-dtw` do not keep detection alive.
- The settings printer prints `dmXY` with `X` max 3, `Y` max 4, but help text says X[0..2],
  Y[0..1] (parser accepts any digit; validation clamps to 3/4; `gm` stored 2X+Y clamped ≤7).

### 1.7 Settings dump (`0x140002f20`)

Order (format strings at addresses in parentheses; `%u` values from cfg offsets):
`Settings:` (`0x14008e848`) → `----- detection settings -----` (`0x14008e580`):
if dt (0x1f) nonzero: `detection is enabled(-dt)`, `-dtp`(0x44), `-dtb`(0x45), `-dto`(0x46),
`-dtm`(0x48), and if `(u32 at 0x48 & 0xff00ff)` (dtm or dtd) `-dtw`(0x43), `-dtd`(0x4a);
else `detection is disabled. Use -dt1 for detecting data types`.
Then `----- multithreading settings -----` (`0x14008e5e0`): `-mtt`(0x20), `-mt`(0x21+1),
`-mtb`(0x24 as `2*code+2`m). Then `----- lz & parser settings -----` (`0x14008e640`):
`-d` (0x00*16m), `-tt`(0x34), `-oh`(0x41), `-os`(0x40), `-fba`(0x2c), `-fbb`(0x30),
`-al`(0x2a), `-x`(0x29), `-ac`(0x42). Then `----- matchfinder settings -----`
(`0x14008e700`): `-rt` label table + value; if rt!=0 print `-rd`(0x08*2+2 m) and `-rmc`(0x3c);
if rt!=2 print `-mc`(0x38); `-ldmf`(0x0c); if ldmf!=0 print `-ldl`(0x0d+5), `-ldc`(0x10),
`-lde`(0x0e). Then `----- models settings -----` (`0x14008e760`): `general models :`
`-cm`(0x04); if cm!=0 `-bc`(0x1e); `-lm` label table+value; if lm<=2 print `-blo`(0x1b),
`-bll`(0x1d), `-blr`(0x1c); always `-bm`(0x1a); if dt!=0 print `all -p* settings are
ignored due to using detect`, else `-pc`(0x19); `dxt models :` + `-dmXY`(0x16,0x17);
`raw graphic models :` + `-gmXY`(0x18>>1, 0x18&1). Undocumented 0x05/0x28/0x47/0x49 are
not printed.

---

## 2. Parameter → internal structure mapping

Two copies exist:

1. **CLI config** (main stack, base `rsp+0x23b8` = shared state `+0x1c8`), offsets above.
2. **Encoder context** `E` created per-thread by `0x140066800` (returns allocated context
   pointer in `rbx`, stored in thread proc `rbp`). `0x140066800` reads every option and
   packs transformed values into `E+0x1e8..E+0x257`:

| E offset | source cfg / transformation | meaning (name) |
|---|---|---|
| E+0x000 | `VirtualAlloc(2*dict_bytes + 0x18000)` pointer | dictionary/window buffer (default 128 MB + 96 KB) |
| E+0x008 | `HeapAlloc(0x40010)` ptr, E+0x010=0x40000 | 256 KB+16 work buffer |
| E+0x1e8 | `dict << 24` (dword) | dictionary bytes (low 8 bits? dword holds MB*2^24) |
| E+0x1ec | 0x04 cm | simple cm |
| E+0x1ed | 0x05 (internal flag) | header bit29 flag |
| E+0x1f0 | 0x08 rd → `(rd<<11)+0x800` | rolz index memory/geometry |
| E+0x1f4 | 0x0c ldmf | ldmf enable |
| E+0x1f5 | 0x0d+5 ldl | ldmf min len exp (5..12) |
| E+0x1f6 | 0x0e lde | ldmf efficiency |
| E+0x1f8 | from 0x10 ldc: `ldc? 1<<((ldc+31)&31) : 0`, cap 0xff | ldmf compr/mem coefficient-derived |
| E+0x1fc | 0x14 rt | rolz mode |
| E+0x1fd | 0x15 lm | literal model mode |
| E+0x1fe | 0x16 dmX | dxt color model |
| E+0x1ff | 0x17 dmY | dxt alpha model |
| E+0x200 | 0x18 gm | raw graphic model option |
| E+0x201 | `(1<<pc)-1` (0x19) | position-context mask |
| E+0x202 | `8-bm` (0x1a) | match flag rep0lit context shift |
| E+0x203 | 0x42 ac | move calc to lz mf thread flag |
| E+0x204 | `8-blo` (0x1b) | literal hi o1 ctx shift |
| E+0x205 | `8-blr` (0x1c) | literal hi rep0lit ctx shift |
| E+0x206 | `8-bll` (0x1d) | literal lo o1 ctx shift |
| E+0x207 | `8-bc` (0x1e) | context mixer o1 ctx shift |
| E+0x208 | 0x1f dt | detection enabled |
| E+0x209 | 0x20 mtt | mt mode |
| E+0x20a | 0x21+1 mt | thread count |
| E+0x20c | `((mtb<<21)+0x200000)` dword | block size bytes (`(mtb_code+1)<<21`) |
| E+0x210 | 0x28 internal flag | default 1 |
| E+0x211 | 0x29 x | slow parser mode |
| E+0x212 | 0x2a al | calc all literals |
| E+0x213 | `fbb>fba` flag (0x2c/0x30) | which fb type dominates |
| E+0x220 | `max(fba,fbb)` qword | fb threshold |
| E+0x228 | 0x34 tt qword | parser arrivals |
| E+0x230 | 0x38 mc | lz mf cycles |
| E+0x238 | 0x3c rmc | rolz mf cycles |
| E+0x240 | `1<<os` | soft parser limit |
| E+0x248 | `1<<oh` | hard parser limit |
| E+0x250 | 7 if cfg+5==0 else 0x16 | internal threshold |

`0x140066800` also allocates:
- parser state block: `size = tt*124*((1<<oh)+1) + 0x151c` (`0x1400669ea..0x140066a18`;
  default tt=4, oh=12 → 2,037,516 bytes ≈ 2 MB, matching author's “stats 700 KB -> 2 MB”
  note) — this is the returned encoder-context block `E`;
- 0x40010-byte buffer, 0x8a0-byte object, and further model tables; `0x14006ce10(E)` is
  called from the thread proc and reads `E+0x1f4/1f5/1f6/1f8` (ldmf context init/reset);
  `0x14006c890(E)` at cleanup reads rt/ac/ldmf (cleanup).
- `E+0x1c0` = thread-param pointer `p`; `E+0x1c8` = `&p[0x30]` (input/record descriptor)
  (`0x1400443e4/0x1400443f5`).

---

## 3. Stream header emission

### 3.1 Packed 9-byte settings header (confirmed by matching PROJECT observations)

Main `0x1400010df..0x1400011d8` computes three words from cfg and does
`fwrite(rsp+0x2550, 1, 9, output_handle)` at `0x1400011d8` (`0x14007baa4` = CRT fwrite).
The three words are packed by mixed-radix shifts (not a byte struct); decoded:

**Dword A (bytes 0..3, little-endian)**:
```
A = ((((v5*16 + blo)*16 + blr)*16 + bll)*16 + bc)*16 + bm
v5 = pc + 8*v4;  v4 = dmY + 8*v3;  v3 = dmX + 8*v2;  v2 = f5 + 2*(cm + 2*mtt)
```
Bit fields (LSB first):
| bits | width | field (cfg off) |
|---|---|---|
| 0..3 | 4 | bm (0x1a) |
| 4..7 | 4 | bc (0x1e) |
| 8..11 | 4 | bll (0x1d) |
| 12..15 | 4 | blr (0x1c) |
| 16..19 | 4 | blo (0x1b) |
| 20..22 | 3 | pc (0x19) |
| 23..25 | 3 | dmY (0x17) |
| 26..28 | 3 | dmX (0x16) |
| 29 | 1 | internal flag cfg+0x05 |
| 30 | 1 | cm (0x04) |
| 31 | 1 | mtt (0x20) |

Default A = `0x6e284844` → bytes `44 48 28 6e`.

**Dword B (bytes 4..7, little-endian)**:
```
B = ((((((mtb_code<<4) + (mt-1)) << 7) + dict) * 4 + rt) * 8 + lm) << 8 | rd
```
Bit fields:
| bits | width | field (cfg off) |
|---|---|---|
| 0..7 | 8 | rd code (0x08, MB=2*code+2) |
| 8..10 | 3 | lm (0x15) |
| 11..12 | 2 | rt (0x14) |
| 13..19 | 7 | dict (0x00, units of 16 MB) |
| 20..23 | 4 | mt-1 (0x21) |
| 24..31 | 8 | mtb code (0x24, MB=2*code+2) |

Default large-file B (dict=4, mtb=15, rd=31) = `0x0f00801f`. For a small input
validation clamps dict=1, mtb=0 → B=`0x0000201f` → bytes `1f 20 00 00`, matching
PROJECT's magic `44 48 28 6e 1f 20 00 00`. On a 4 MiB input cap2 gives mtb=1 →
B=`0x0100201f` → bytes `1f 20 00 01`, matching PROJECT's “byte 7 becomes 01 on 4 MiB”
[checked numerically].

**Byte 8**: `fwrite` count is 9, and `[rcx+8]` was set to dword `ldmf + 2*gm`; only its
low byte is written (since gm validated ≤7, `2*gm+ldmf ≤ 15`):
```
byte8 = ldmf | (gm << 1)      (cfg 0x0c, 0x18)
```
Default = 1; `-ldmf0` → 0; matches PROJECT. Therefore the “magic” is not a fixed magic:
`44 48 28 6e 1f 20 00 00` is the default packed options with small-file clamps.
**No other CLI option appears in these 9 bytes** (tt, oh, os, fba/fbb, al, x, ac, mc, rmc,
ldl/ldc/lde, dtx flags, mtt? mtt is bit31, mt is included).

### 3.2 Writes after byte 8 and payload staging

Main creates `output_name + ".tmp"` (`strcat` `0x14006fe60` at `0x1400010b8`, `.tmp`
`0x14008e3d2`; `fopen(..., "w+b")` `0x1400010ce`) and stages compressed/thread data there;
later it copies the `.tmp` contents to the real output (`0x140002159`: close/flush, get
size, rewind; `0x140002280..0x1400022da` fread chunk → fwrite to output; remove `.tmp` at
`0x1400022e4`; close output `0x1400022f9`). The `.tmp` exists in all modes (not only ldmf)
[C].

After all encoder threads finish, main emits the remaining header/framing to the output
handle *before* copying `.tmp` (code at `0x140001f5d..0x140002088`, using fields filled by
the thread proc/finalizer `0x1400675c0`):

- `if (mtt != 0)`: write **u16** `ceil([rsp+0x2600] / 0x10000)` (`0x140001f67..0x1f9b`,
  fwrite 2 bytes; `[rsp+0x2600]` is the global max per-thread compressed block size
  tracked at `0x1400017c2/0x180a`). Then per-thread loop is skipped (`0x1fbe jne 0x2088`).
- `if (mtt == 0)`: for each thread `i` (`rsi` = per-thread base, `rsp+0x...` offsets are
  `p+...` as noted):
  1. `if (ldmf != 0)`: **u32** `p[+0x1c8]` (ldmf section length) then `p[+0x1c8]` bytes
     from `p[+0x1c0]` (`0x140001fc4..0x140002009`; p base = rsp+0x30+thread*0x218;
     these are the pointer/length fields in thread-param struct, output of ldmf/table
     finalization).
  2. **u16** `ceil(per_thread_max / 0x10000)` from `[rsp+r14*4+0x2600]`
     (`0x14000200e..0x140002043`, buffer at `rsp+0x2580`).
  3. **u32** `p[+0x1b0]` (block-size-table length) then that many bytes from `p[+0x1a8]`
     (`0x140002048..0x140002083`).
- Then the `.tmp` file content (staged compressed per-block records) is copied verbatim
  to the output.

Observed headers from PROJECT fit this order:
- default (mtt=0, ldmf=1, 1 thread): 9 bytes `44 48 28 6e 1f 20 00 00 01`, then u32 ldmf
  length = `06/07/08 00 00 00` for size classes n≤63 / 64..16383 / ≥16384; the following
  ldmf bytes, then u16 max-block class, then u32 table length + table, then temp payload.
  (The 13-byte prefix `44 48 28 6e 1f 20 00 00 01 06 00 00 00` is just 9+u32.)
- `-ldmf0` 256 KiB/2 MiB: 9 bytes ending in `00`, no ldmf section, u16 `01 00`, u32
  `09 00 00 00` / `0a 00 00 00` (table length 9/10), then table/payload; matches
  PROJECT's `00 01 00 09/0a 00 00 00` bytes.
**Hypothesis [M/H]**: `p[+0x1c8]/p[+0x1c0]` is the ldmf chunk index/pointer array,
`p[+0x1b0]/p[+0x1a8]` is the block offset/size table (built by `0x1400675c0`); exact
encoding and the `.tmp` per-block framing (u32 size + bytes in `mtt=0`, other layout in
`mtt=1` — see main `0x140001760..0x14000186c`) belong to WP3/WP8.

The per-segment/detected-type information is not in the 9-byte global header; it is
carried in the per-block/per-segment stream produced by the block encoder (§5).

---

## 4. Data detection (`-dt*`)

### 4.1 Where it runs

- Config flag `dt` (0x1f, default 1) is copied to `E+0x208` (`0x140066800`); the sub-flags
  `dtw..dtd` at cfg `0x43..0x4a` are passed **directly** from shared state as a pointer to
  `cfg+0x43` (`0x1400443a7: add r13,0x20b`, since state+0x1c8+0x43 = state+0x20b).
- In encoder thread `0x140044340`: after creating `E` (`0x140066800`), if `E+0x208 != 0`
  (`0x140044381`), it allocates a **detector context** of `0x1683e88` bytes via
  `0x140079c4c` and initializes it with `0x140022290(ctx, &cfg[0x43], callbacks)`
  (`0x14004438a..0x1400443df`). If `dt==0`, detector pointer is 0 and no detection runs.
- Per input block: the thread proc waits on its event, then if `dt` calls
  `0x140044d70(ctx)` (`0x140044cde..0x140044d06`) **before** encoding; without `dt` it
  fabricates a single pseudo-segment record `{type=0x3e, aux=0, len=input_bytes}`
  (`0x14004448d..0x1400444b1`). `0x140044d70` reads raw input via callback
  `0x140042b70` from the descriptor at `p+0x30` (`[0]=buffer ptr`, `[+8]=read offset`,
  `[+0x10]=limit`) in `0x2000` (8 KiB) chunks; its progress callback `0x140042bc0` prints
  `"\rdetecting"` every ~512 ms (`GetTickCount`).
- Detector cleanup: when `dt` and `ctx` non-null, `0x140022b00(ctx)` + free
  `0x140079c44` (`0x140044a72..0x140044a95`).

### 4.2 Which data types/widths are selected

Model/display names are a pointer table in `.data` `0x1400a2000..0x1400a2130`, indexed
into `0x1400a2000` by `r8*8` for 0..0x26 in the memory report (`0x140001b9a`):

```
idx 0: o1 model                     (0x140093f14)
idx 1: raw graphic model 8 bit      (0x140093f1d)
idx 2: raw graphic model 16 bit     (0x140093f35)
idx 3: raw graphic model 24 bit     (0x140093f4e)
idx 4: raw graphic model 32 bit     (0x140093f67)
idx 5: dxt1 model / 6: dxt3 / 7: dxt5 / 8: bc5   (0x140093f80..0x140093fa1)
idx 12..15: o1 model pos mod 2/4/8/16 (0x140093fab..0x140093fe4)
idx 32..36: float0..4               (0x140093ff8..0x140094014)
idx 37: remaining data              (0x14009401b)
```

Detector init `0x140022290` creates worker thread pools according to the flag byte at
`ctx+0x20..0x27` = `[dtw,dtp,dtb,dto,dta,dtm,dtf,dtd]`:

| group | workers | table (VA, stride 16: `{fn, u64 packed=(size<<32)|mode}`) | condition | worker functions |
|---|---|---|---|---|
| base (9 types) | 9 | `0x1400a2960` | unconditional when dt=1 | entries 0..4 `0x140012580` (mode 1,2,4,8,16; size 0x200..0x2000); 5..8 `0x140012850`, `0x140012ac0`, `0x140012d50`, `0x140012ff0` (size 0x100..0x400) |
| raw/graphic | 16 | `0x1400a2a00` | `dta|dtm` nonzero (`0x1400223e1`) | `0x140019760`, `0x140019820`, `0x1400198e0`, `0x1400199a0`, `0x14001a2d0`, `0x14001af50`, `0x14001b7c0` (sizes 0x44048/0x10121; mode 0..3) |
| o1 detect | 31 active (32 slots, last null) | `0x1400a2b00` | `dto` (`0x1400224b9`) | `0x14001d560` (modes 0x100,0x200..0x100f; sizes 0x200..0x2000) |
| extra dtf | 4 | `0x1400a2d00` | `dtf` (`0x14002258a`) | `0x140013280` (mode 0..3, packed 0x39d1ae...) |
| dxt | 8 | `0x1400a2d40` | `dtd` (`0x14002265b`) | `0x14001c440` (mode 0..7, packed 0xb2...) |

Further fixed worker groups are created at `0x1400227c0` (`0x140021ae0`, `0x140021bb0`,
`0x140021cd0`, `0x14001f6f0`, `0x140020770`; 4 threads each), with extra checks for `dtm`
at `0x140022a58` and `dta` at `0x140022ab0`. How each worker maps to exact bit-widths and
which of `dta/dt m/dto/dtf/dtd` selects which of the 9/12..15/32..36 classes needs WP7;
the mapping above (counts, worker table order, flags) is [C]/[M].

Flag consumption inside driver `0x140044d70(ctx=rdi)` is confirmed:
`dtw` at `rdi+0x20` (`0x140046f8a`, `0x1400473d9`, `0x1400475da`, `0x140047abc`),
`dtp` +0x21 (`0x1400477ae`), `dtb` +0x22 (`0x140045581`, `0x14004597b`, `0x140045d87`,
`0x14004654b`, `0x1400467c4`), `dto` +0x23 (`0x140045971`), `dta` +0x24
(`0x1400454dc` word, `0x140045612`), `dtm` +0x25 (`0x1400455c6`), `dtf` +0x26
(`0x1400467ba`), `dtd` +0x27 (`0x140045d7d`). So `-dtw` is final width-algo weighting,
`-dtb` is a brute/fallback path, `-dtp` is probability propagation, and the others gate
specific detectors.

### 4.3 What detection emits and how it reaches the stream/decoder

Detection pushes **segments** through callback `0x140042b00`: it appends 16-byte records to
a dynamic array stored in the thread descriptor at `p+0x30`:
- count at `p+0x30+0x18`, capacity at `+0x20`, pointer at `+0x28`, heap at `+0x30`
  (callback at `0x140042b00`, structure growth via `HeapReAlloc`).
- record layout (from stores `0x140042b4c..0x140042b54` and consumer reads): `{u32 type,
  u32 aux, u64 length}` (16 bytes). `length` is the byte length of the segment.

The thread proc then calls the segment encoder `0x14004ae40(E, records_ptr, record_count,
total_bytes)`:
- In `dt` path `0x140044cee..0x140044d06`: `rdx = p[+0x58]` (records ptr), `r8 = p[+0x48]>>4`
  (count), `r9 = p[+0x40]` (bytes).
- Without `dt`, the single pseudo-record has `type=0x3e` (`0x14004448d`).

In `0x14004ae40` (`0x14004af50..0x14004afbd`), the record's `u32 type` selects the
probability-model context list:
- `dt==0`: fixed table `0x14008f1f0` = models `0x0f..0x1e` (16 contexts).
- `dt==1`: table `0x14008f100` (0x25 rows × 16 bytes; row `type` holds model IDs):
  - type 0 → `{0}`
  - type 1 → `{0x37}`, 2 → `{0x38,0x39}`, 3 → `{0x3a,0x3b,0x3c}`, 4 → `{0x3d..0x40}`
    (1/2/3/4 contexts for 8/16/24/32-bit raw graphics)
  - 5 → `{0x1f..0x26}` (8), 6 → `{0x27..0x2e,0x1f..0x26}` (16), 7 → `{0x2f..0x36,
    0x1f..0x26}` (16); row 8 empty (bc5; mapping of row 8 not clear)
  - 12..15 → pos-mod lists `{1,2}`, `{3..6}`, `{7..0x0e}`, `{0x0f..0x1e}`
  - 32..36 → `{0x41,0x42,0x43,0x44}`, `{0x45,0x42..}`, `{0x46,..}`, `{0x47,..}`, `{0x48,..}`
  (byte-table `0x14008eef0` indexed by type <0x25 at `0x14004af8c` supplies an extra
  per-type byte stored at E+0x308; table values include 0,1,3,7,0x0f patterns).
Thus detection **does affect decoding**: the decoder must recover the same segment
type/aux/length (or equivalent model-selection info) to use the same model lists. The
exact place those fields are written into the compressed payload is not in the 9-byte
main header; it is inside the per-block/segment coder (`0x14004ae40`/`0x14004ba50`, and
the block-table builder `0x1400675c0`), so the bit-level layout is left to WP3/WP7/WP8.
The global header contains no detection flags at all [C]. `E+0x203=ac` is also used at
`0x14004b179` to set a per-block flag.

---

## 5. Encoder architecture outline (address candidates)

| component | functions / addresses | confidence |
|---|---|---|
| CLI, validation, settings, memory stats | main `0x140001000`; parser `0x140002420`; validate `0x140002c30`; print settings `0x140002f20`; printf wrapper `0x1400023a0`; speed/stats printer `0x1400032c0` (uses `0x14009412f..0x140094201`) | [C] |
| Orchestration / threads / staging | main: header pack+write `0x1400010df..0x1400011d8`; thread-param init & `CreateThread(0x140044340)` loop `0x14000130f..0x140001500`; block dispatch/events/fread/staging `0x140001582..0x1400018a1`; close/stats `0x1400018ec..0x140001f4d`; post-header writes `0x140001f5d..0x140002088`; temp copy `0x140002280..0x1400022da` | [C] |
| Worker thread entry | `0x140044340..0x140044d70`; alloc/init encoder context `0x140066800..0x140067460`; cleanup `0x14006c890` (reads rt/ac/ldmf); ldmf context init/reset `0x14006ce10` | [C] |
| Input descriptor / detection record vector | p+0x30 struct (`base`, offset, limit, count, cap, ptr, heap); reader `0x140042b70`; record push `0x140042b00`; progress `0x140042bc0` | [C] |
| Data detection subsystem | init/thread pools `0x140022290..0x140022b00`; driver `0x140044d70..0x140047ba0` (11.8 KB); worker fns `0x140012580/12850/12ac0/12d50/12ff0`, `0x140019760..0x14001b7c0`, `0x14001d560`, `0x140013280`, `0x14001c440`, plus `0x140021ae0/21bb0/21cd0/1f6f0/20770`; tables `0x1400a2960/2a00/2b00/2d00/2d40`; model-name table `0x1400a2000`; model selection `0x14008f100`, `0x14008f1f0`; destroy `0x140022b00` | [C]/[M] |
| Block / segment encoder driver | `0x14004ae40..0x14004ba50` (reads input descriptor, iterates detection records, selects model table, calls per-segment coder); thread-proc table stores `p+0x1a8/p+0x1b0` (`0x140044620..0x140044644`); finalizer `0x1400675c0..0x140068ce0` called with `r9=&p+0x1b8` (`0x140044a51`), writes struct at `p+0x1b8` including `p+0x1c0/p+0x1c8` from ctx `0x340`/`0x3d8`; progress/report `0x140066160..0x140066800` (uses locks/GetTickCount, prints ldmf/detect stats); arg prep `0x14006b2b0..0x14006c510` (reads tt, mc, rmc, maxfb, oh/os) | [C]/[M] |
| LDMF (v22c4 long-distance MF) | config E+0x1f4(ldmf), 1f5(ldl), 1f6(lde), 1f8(ldc-derived); big core functions `0x14003ae60..0x14003d500` (9.9 KB), `0x14003ddf0..0x140040420` (9.8 KB), `0x140040420..0x1400429f0` (9.7 KB) — all reference the error string `"ldmf->last_total_chunk_idx > total_chunk_idx!"` (`0x140094171`) at `0x14003d33d`, `0x140040235`, `0x14004280e`; progress strings `0x14008ee01` (`0x14004497c`), `0x14009420c` (`0x140069bec`); per-block output/finalize `0x140044909..0x140044a72` (`0x1400675c0`) | [M] ldmf core; [C] string/option refs |
| LZ/rolz matchfinders and optimal parser | window at E+0 with `rd,mc,rmc,tt,oh,os,max(fba,fbb)`; large hot coder functions `0x14004c034..0x14004e35c` (9 KB), `0x1400516f0..0x140052d30`, `0x1400538f0..`, `0x14005414c..0x1400589d1` (18.6 KB), `0x140058b50..0x1400599f0`, `0x14005ce60..0x14005f860` (10.7 KB); `0x140016093`, `0x1400174dd`, `0x1400188ee`, `0x14001e850` read parser/mf params. lz/rolz modes at E+0x1fc (`rt`), `lm` E+0x1fd | [M] parser+model+bitstream are interleaved in these big functions; exact matchfinder/parser split belongs WP6/WP8 |
| Probability models / context mixer | functions reading `cm` E+0x1ec, `lm` E+0x1fd, `dmX/Y` E+0x1fe/1ff, `pc` E+0x201, `bm` E+0x202, `ac` 0x203, `blo/bll/blr` 0x204..206, `bc` 0x207: `0x14004c034`, `0x1400538f0`, `0x14005414c`, `0x14005a7f0`, `0x14005b360`, `0x14005c3c0`, `0x14005c7e0`, `0x14005ca10`, `0x14005ce60`, `0x140061ac0`, `0x140061e00`, `0x1400648f0`, `0x140064c30` | [M] model/mixer layer; exact model formulas WP6 |
| Entropy coder | not isolated in this pass; likely inlined in the segment coder cluster `0x14004ae40..0x14005ce60` (no standalone range coder strings/symbols) | [H] WP5 to identify |
| Multithreading / framing | `mtt` cfg 0x20; main splits file across `mt` threads when mtt=0 (`0x1400015c9..0x140001654` distributes remaining bytes, needs same mt to decode); each worker has events (`p+0x20/p+0x28`), input buffers (`p+0x08`, `p+0x30`), thread param size 0x218; main joins/frames results (`0x140001741..0x1400018a1`, `0x140001f5d..0x140002088`); detection has its own worker pools (see §4) | [C] framing, [M] details |
| Temp file | output staging `output_name+".tmp"` (`strcat 0x14006fe60`, `fopen "w+b" 0x1400010ce`), used in all modes, removed at end; ldmf's `CLS.ini` `ldmfTempPath` is decoder/bridge-side — no such option/string exists in the packer. `.tmp` is not ldmf-specific | [C] |

Note on `.pdata`: the table at `0x1400a9000` (861 RUNTIME_FUNCTION entries) is heavily
fragmented (even `main` is split into many entries with no `ret` between them, e.g.
`0x140001000..0x130f`, `0x130f..0x1518`), so `.pdata` boundaries are not reliable
high-level function boundaries; addresses above are actual prologue/call-target blocks.

---

## 6. Compiler / runtime / PDB strings and notable messages

- PE: x86-64 PE32+, image base `0x140000000`, subsystem Windows CUI, 6 sections; only
  import DLL is `KERNEL32.dll` (88 imports); static CRT. Timestamp/checksum in header:
  compiled `Sun Dec 30 08:45:12 2018` (banner local time `Dec 30 2018 16:44:58`).
- Embedded PDB path at `0x14009da3c`: `F:\DelphiProjects\!NEW\lolz\test\lolz_x64.pdb`
  (GUID `34DDBAB6B22D40F4884060867D3CE3161`). The folder name is a misnomer: runtime
  strings are MSVC C++/Intel-compiler, not Delphi (`std::bad_alloc`, `bad array new
  length`, `Run-Time Check Failure`, `Unknown exception` at `0x140094340`).
- Intel compiler runtime: `__INTEL_LIBIRC_DEBUG` (`0x140095b74`), `irc_msg.dll`
  (`0x140095888`), `msvcrt.dll` (`0x140095b50`), `Intel(R) libirc` diagnostics
  (`0x14009571e`, `0x14009576f`), CPU feature strings (`GENERIC_IA32`, `AVX2`, ...),
  `"Fatal Error: This program was not built to run on the processor in your system."`,
  AVX/AVX2/AVX512 checks. `"You must link with libunwind to use traceback functionality"`
  at `0x1400950e4`; `"StackWalk is terminated abnormally..."`, `"Signal %s is raised"`,
  `"Fatal Error: Can not initiate the Heap"` (`0x140094c94`), `"Run-Time Check Failure:
  The variable '%s' is being used without being initialized"`.
- Dead generic message table `0x140094880` (12 entries, ids 10–21) includes the two
  `Usage:` strings (see §1.4), `"Conversion from text file %s to binary %s completed"`
  (`0x140094d0c`), `"segment_size = 0x%x = %d"` (`0x140094d40`),
  `"Cannot allocate memory to hold segment (size = 0x%x)"` (`0x140094d5c`),
  `"Input file: %s corrupted"` (`0x140094d94`), `"routine_name = '%s'"`,
  `"file_name = '%s'"`, `"prof_dir = '%s'"`, `"Dynamic profile created from file %s
  completed"`. No xrefs from .text; likely Intel profiling/profiler-converter support
  accidentally linked in, not reachable from lolz CLI.
- lolz messages:
  - `0x14008e4fb` `"You can specify only 2 files - input and output!\n\n"`
  - `0x14008e531` `"Can't open input file: %s"` (note: no trailing `\n` in string)
  - `0x14008e54b` `"Can't create output file: %s\n\n"`
  - `0x14008e3db` `"Can't create temp file!\n"`
  - `0x140094171` `"ldmf->last_total_chunk_idx > total_chunk_idx!"`
  - Progress/status: `0x14009412f` `"\r%5.2f%% "`, `0x140094139` `" ldmf dec_mem="`,
    `0x14009414c` `"  %u:%02u:%02u"`, `0x14009415b` `"\rdetecting"`,
    `0x140094201` `"%4.0fk/s  "`, `0x14009420c` `"\rldmf calculating... %5.2f%%    "`,
    `0x14008e4ba` `"decode mem usage per thread = "`, `0x14008e4d9`
    `"total decode mem usage = "`, `0x14008e455` `"stat compr_size = %u"`, etc.
  - `"Input file: %s corrupted"` exists but is part of the dead generic catalog; it is
    not referenced by packer code.

---

## 7. Open questions / things to verify (WP3/WP7/WP8)

1. **FreeArc colon syntax in practice**: static parser accepts only separate `-` tokens.
   Confirm how `arc.exe` expands `-m=lolz:mtt0:mt3:d64m` into `{options}` (does it add
   dashes and split on `:` or pass `mtt0:mt3:d64m` as one token? The latter would break
   the packer as shown). Check with real FreeArc/arc if available.
2. **Byte 8 semantics**: `byte8 = ldmf | (gm<<1)`; PROJECT only observed ldmf 0/1 with
   gm=00. Verify with `-gmXY` samples whether byte8 changes as predicted and what the
   decoder does with bits 1..3 (WP3).
3. **Post-9-byte header fields**: exact semantics/encoding of ldmf blob (`p+0x1c0/1c8`),
   per-thread u16 block-size class, and u32 table (`p+0x1a8/1b0`), and the `mtt=1` layout
   (main `0x140001760..`). My mapping to observed `06/07/08` and `01 00 09/0a` is
   [C] on write order/values but [H] on field meaning.
4. **Internal flags cfg+0x05 and cfg+0x28**: default 1, no CLI setter, included in header
   bit29 (0x05) and E+0x210/0x250 (both); semantics unknown (maybe compatibility/version
   or model selection flags). Check decoder source for bit29.
5. **`-dta` and `-dtf`**: accepted, stored, used by detector; semantics/names unknown
   (possibly alternate raw-graphic width detector and floating-point detector? dtf gates
   4 workers; dta/dt m gate 16 raw workers; guesses only).
6. **`mtt=1` combined dict/mtb clamp** (`0x140002cdf..0x140002d1c`): my formula gives
   config.dict and config.mtb after clamping to max(dict,blocksize) rounded to 16 MB; verify
   with oracle headers/settings for `-mtt1 -d64m -mtb32` etc.
7. **Detection record stream encoding**: records `{u32 type,u32 aux,u64 len}` selected from
   detection push callback; where type/aux/len are serialized (probably in segment/block
   header written by `0x14004ba50`/`0x1400675c0`, not global header) and whether decoder
   uses type IDs or model-list IDs directly — WP3/WP7/WP8.
8. **Usage strings/table origin and reachability**: table at `0x140094880` has no xrefs;
   likely dead Intel runtime data. Same for exit code: code returns `-1` from main on
   parse failure (`0x1400018b7`), while PROJECT oracle notes no-arg exit 0 — check whether
   the oracle wrapper masks the code or Wine/CRT differs.
9. **Model-type workers**: exact mapping of detector worker tables (0x1400a2a00 rows,
   `dtf/dta/dt m`) to raw widths/bytes-per-pixel/floats and row 8 (`bc5`) empty in
   `0x14008f100`; WP7 should confirm the type-ID numbering.
10. **ldmf temporary files**: packer has only the generic output staging `.tmp`; confirm
    no other file creation path (all file I/O goes through CRT wrappers; `CLS.ini`
    `ldmfTempPath/ldmfMaxMemoryUsage/ldmfDeleteTmp` are decoder-side and absent from
    packer strings).
