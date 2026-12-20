# `cls-lolz_x64.exe` — Wave 1 static-analysis map

Target: `/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe`
Size 343040 bytes, SHA-256 `d92f7c60256509f74e36d9b5aab041fe44999b1a3910d70aa83c9d01f062ea29`.
PE32+ x86-64, image base `0x140000000`, entry RVA `0x43914` (VA `0x140043914`),
sections: `.text` RVA `0x1000` / VA `0x140001000` (raw `0x400..0x52dff`, vsize `0x55000`),
`.idata` RVA `0x56000` / VA `0x140056000` (raw `0x52e00`).
For `.text` data: `VA = file_offset + 0x140000c00`.
Statically linked MSVC 2017 CRT; imports KERNEL32/USER32 only (no symbols).
Banner string in the decoder: `lolz` / ` v22c4b [Dec 30 2018  16:44:57]` (packer prints `...16:44:58`).

All addresses below are virtual addresses (VA) with image base applied. Confidence tags:
**[C]** confirmed from disassembly/decompiler, **[H]** hypothesis/inference, **[?]** open.

Tooling used (REA/Ghidra 12.2 through `mcp__rea__*`, plus CLI fallback):
`mcp__rea__open_binary(path=...)`, `binary_overview`, `search_strings`, `xrefs`,
`list_procedures`, `search_procedures`, `procedure_pseudo_code`,
`inspect_analysis_view` (native facets / pages), `procedure_callees`,
`procedure_callers`, `analyze_function`, `xrefs`.
CLI: `rabin2 -I/-S/-i`, `strings -t x`, `objdump -d -M intel --no-show-raw-insn`.
Scratch artifacts kept in `/mnt/IA_LAB/agentes/loly/work/wp1/`:
`dis.txt` (full objdump disassembly), `strings.txt`, `r2_afl.txt`, `r2_funcs.txt`.
The binary was not executed or modified. The REA session was opened for this
binary only and closed at the end of the task.

---

## 1. Entry point, main, CLI, CLS.ini, I/O and exit codes

### 1.1 Startup call chain **[C]**

```
0x140043914 entry            ; PE AddressOfEntryPoint
  -> __security_init_cookie
  -> 0x140043798 __scrt_common_main_seh (MSVC 2017 CRT; Ghidra library match)
       -> 0x1400134a0 FUN_1400134a0(argc, argv, envp)
            -> 0x140041950 (CRT/FPU init helper)
            -> MXCSR |= 0x8040
            -> 0x1400134e0 FUN_1400134e0(argc, argv)   ; real main
```

The `main` wrapper (`0x1400134a0`) is 2.29 KB and calls `FUN_1400134e0` with
`argc`, `argv`; `FUN_1400134e0` is 9.8 KB / 115 basic blocks (one giant function
containing banner printing, argument parsing, file/transfer setup, all cleanup
and exit-code returns).

### 1.2 Banner / stdout **[C]**

`FUN_1400134e0` unconditionally (before parsing arguments) writes to
`GetStdHandle(STD_OUTPUT_HANDLE = -12)` with `WriteConsoleA`:

| VA | string | notes |
|---|---|---|
| `0x140002fa0` | `"\nlolz"` | length from `strlen` helper `0x14003f520` |
| `0x140002fa6` | `" v22c4b [Dec 30 2018  16:44:57]\n\n"` | |
| `0x14000a520` | `"available options: \n"` | |
| `0x140005da0` | `" transfer data options: -Bufsize, -transfer_ReadBufSize, -transfer_WriteBufSize\n"` | |
| `0x14000a535` | `" for mtt1:  -MaxThreadsUsage, -MaxMemoryUsage\n"` | |
| `0x140005e00` | `" for ldmf1: -ldmfTempPath, -ldmfMaxMemoryUsage, -ldmfDeleteTmp\n\n"` | |

If output is redirected, `WriteConsoleA` fails silently; nothing is written to
stderr. There is **no usage message printed**. The strings
`"Usage: %s input_file output_file"` (`0x14000b1e0`) and
`"Usage: %s segment_size input_file [-trace]"` (`0x14000b204`) exist only as
string descriptors in an unreferenced CRT data table around
`0x14000adc0..0x14000ae10`; Ghidra reports no code/data xrefs to those
addresses or the table itself (dead CRT/compiler-runtime data). **[C]**

### 1.3 Command-line parsing **[C]**

`FUN_1400134e0` scans `argv[1..argc-1]` (it examines args in pairs and a final
odd arg; the net effect is a linear scan of all arguments):

* A non-option argument (first byte not `-`, `/` or `\`) selects **mode 1
  (file mode)**. The first/last non-option path becomes input; the other path
  becomes output. In practice `cls-lolz_x64.exe input output`.
* A bare `"-"` argument selects **mode 2 (transfer mode)** (`local_5c == 2`);
  it requires an index option (see below).
* `-idx=<...>`: compares `DWORD [arg+1]` with `0x3d786469` = bytes
  `"idx="`; then loads `WORD [arg+5]` into `param_2`. This is passed to
  `FUN_14003f0c0` and appended (as a 4-byte little-endian value, in practice
  1–2 ASCII characters plus NUL) to the named IPC object names.
  Effectively `-idx=NN` gives a per-instance suffix used by the transfer-mode
  named events/mappings.
* All other `-...` arguments are ignored here (the options associated with
  `CLS.ini` keys are consulted inside `FUN_140013da0` by scanning argv again
  with prefix matching, e.g. `-ldmfTempPath=...`, `-MaxThreadsUsage=...`).

If no path pair is found, or mode 2 has no `-idx=` value, or an open fails:
the function cleans up and returns `0xFFFFFFFF` (`-1`); `main` returns that as
process exit code. **[C]**

### 1.4 File mode (default) **[C]**

Mode 1 opens files with `CreateFileA` and stores handles in the context struct
(`ctx` base = `rsp+0x40` in `FUN_1400134e0`; the same pointer is passed to
`FUN_140013da0`):

* input: `CreateFileA(path, GENERIC_READ=0x80000000, FILE_SHARE_READ=1,
  NULL, OPEN_EXISTING=3, FILE_ATTRIBUTE_NORMAL|FILE_FLAG_SEQUENTIAL_SCAN
  =0x08000080, NULL)`; handle at `ctx+0x290`.
* output: `CreateFileA(path, GENERIC_WRITE=0x40000000, FILE_SHARE_READ=1,
  NULL, CREATE_ALWAYS=2, FILE_ATTRIBUTE_NORMAL=0x80, NULL)`; handle at
  `ctx+0x298`.

No memory mapping is used in file mode: all input/output goes through
`ReadFile` / `WriteFile` (`ctx+0x28c == 1` discriminates this mode in
`FUN_140013da0`, `FUN_140015f70`, `FUN_1400166b0`). Output data is written from
the per-thread ring/dictionary buffers through the block I/O schedulers below.

**Exit code:** `FUN_140013da0` returns the I/O scheduler status: `0` on success
(paths that complete the block loop return `local_50`/`local_c8` initialized 0);
errors propagate negative values (e.g. thread/chunk failure sets `-1`), and
argument/open failures return `0xFFFFFFFF` from `FUN_1400134e0`. **[C]**
(Internal positive error codes, if any, were not enumerated in this wave; error
paths visibly copy the failing DWORD returned by the thread/block layer.)

### 1.5 Transfer mode (mode 2) **[C]**

`-` + `-idx=` triggers `FUN_14003f0c0(ctx, idx_char)` (mode 2, no file handles).
It reads the same options from argv/`CLS.ini` and creates/opens named kernel
objects:

* Config keys and defaults (`FUN_14003f0c0` calls `0x14003c650`):
  `Bufsize` (default string `1024k` at `0x14000a74e`, min 0x80000),
  `transfer_ReadBufsize` (default `512k` at `0x14000a769`),
  `transfer_WriteBufsize` (default `1024k`/`512k` at `0x14000a76e`).
* Name strings: `IOEvent_` (`0x14000a784`), `IOCompleteEvent_`
  (`0x14000a78d`), `IO_MapFile_` (`0x14000a79e`), `Global\`
  (`0x14000a7aa`), `Read_MapFile_` (`0x14000a7b2`), `Write_MapFile_`
  (`0x14000a7c0`). Names are built as `<prefix><ctx+0x170 module name><idx>`
  with `Global\` prefix where applicable.
* APIs: `OpenEventA`, `OpenFileMappingA` + `MapViewOfFile(...,0x100)` (shared
  control page in `ctx+0x28`/`ctx+0x30`, fields `[state, request_len,...]`),
  `CreateFileMappingA` + `MapViewOfFile` for read and write ring buffers
  (`ctx+0x30`/`ctx+0x38` map views, sizes stored).
* It writes `{Bufsize, ReadBufsize, WriteBufsize}` (first clamped to
  0x10000000) into the shared control page and signals `IOEvent_`.
* Error reporting is via `MessageBoxA` (caption: module name at
  `ctx+0x170`; icon 0x10) with the strings below:

| VA | string |
|---|---|
| `0x14000a7cf` | `Can't create write mapping!` |
| `0x14000a7eb` | `Can't create read mapping!` |
| `0x14000a806` | `Can't open i/o mapping!` |
| `0x14000a81e` | `Can't open i/o complete event!` |
| `0x14000a83d` | `Can't open i/o event!` |
| `0x14000a65c` | `Can't create vm temp file!\n` (ldmf temp file, MessageBox caption `lolz (ldmf)` at `0x14000a678`) |

`FUN_14003f4c0(ctx, status)` sends the completion status in transfer mode
(`ctx+0x28c == 2`, one-shot `ctx+0x15c` flag) through the control block:
writes `{3, status}` to `ctx+0x28`, `SetEvent(ctx+0)`, waits `ctx+8`.

### 1.6 `CLS.ini` and option helpers **[C]**

`FUN_1400134e0` obtains its own module path with
`GetModuleFileNameA(NULL, buf, 0x104)`, finds the last `\`/`/`, strips the last
4 characters of the basename (`.exe`), builds `<exe_dir>\CLS.ini` (appending
`\` and `"CLS.ini"` at `0x14000a564`), and stores:

* `ctx+0x160` = argc, `ctx+0x168` = argv
* `ctx+0x170` = pointer to exe basename minus `.exe` (e.g. `cls-lolz_x64`)
* `ctx+0x178` = a 15-char copy starting at **basename byte offset 4**
  (e.g. for `cls-lolz_x64.exe` -> `"lolz_x64"`)
* `ctx+0x188` = `<exe_dir>\CLS.ini` path used by `GetPrivateProfileStringA`.

**Discrepancy / open question:** the bundled `CLS.ini` in this package uses
section `[lolz]`, while the binary derives `"lolz_x64"` from the current file
name with this exact formula. Either the historical decoder shipped under a
different basename (`cls-lolz.exe` would yield `"lolz"`), or the provided ini is
a v21a7-era file and values fall back to code defaults when the section is not
found. Flagged for WP2/WP3/WP4 to verify (e.g. by checking effective options
under Wine). Ghidra decompilation of this path is at `0x1400136c9..0x1400137af`.

INI/argv helpers (all match a leading `-` argument by key prefix, skip `=`, and
fall back to `GetPrivateProfileStringA(ctx+0x178, key, default, buf, 0x104,
ctx+0x188)`):

| helper | keys / values | defaults and notes |
|---|---|---|
| `0x140015c50` | `MaxThreadsUsage` | percentage string default `"75%"` (`0x14000a58c`); parses `%` of `GetSystemInfo().dwNumberOfProcessors`, clamps [1..CPU count]; used only when header mtt1 flag is set |
| `0x14003c650` | `MaxMemoryUsage`, `ldmfMaxMemoryUsage` (also `Bufsize` etc. via its string parser) | parses integer with `K/M/G/%` suffixes; percentage of available physical/virtual memory via `GlobalMemoryStatusEx` (fallback `GlobalMemoryStatus`); clamps to `param_3` base value and available memory |
| `0x140013da0` (inline) | `ldmfTempPath`, `ldmfDeleteTmp`; argv prefixes `-ldmfTempPath=...`, `-ldmfDeleteTmp=...` | `ldmfTempPath` gets `\` appended if missing; `ldmfMaxMemoryUsage` default 32 MiB (`0x2000000`); ldmf memory-per-thread computed from that and header fields, clamped >= 1 |
| `0x14003f0c0` | `Bufsize`, `transfer_ReadBufsize`, `transfer_WriteBufsize` | transfer mode ring sizes only |

`ldmfDeleteTmp` is stored as a byte flag at `ctx+0x58` (later state `c48`); an
empty string/lookup failure leaves the default (`1` in code path? – exact
default requires reading `0x140014117..` branch; see open questions).

All INI/argv lookups run during header processing in `FUN_140013da0`; the CLI
mode never parses decode-side options other than `-idx=` and the transfer mode
`"-"`.

---

## 2. Stream header parser (first 9 bytes) **[C]**

### 2.1 Read site

In `FUN_140013da0` (`0x140013da0`, 7.8 KB, 345 basic blocks) the very first
stream operation is a 9-byte read:

```asm
; 0x140013dc0..0x140013dfc (mode 1: file)
mov    eax, [r12+0x28c]      ; 1 = file, 2 = transfer
cmp    eax, 1
jne    transfer_path
lea    rdx, [rsp+0x126c]      ; 9-byte buffer = local_12c(4), local_128(4), local_124(1)
mov    rcx, [r12+0x290]       ; input handle
mov    r8d, 9
lea    r9,  [rsp+0x1268]      ; &bytes_read
call   ReadFile
```

In transfer mode (mode 2) the same 9 bytes are obtained from the shared read
ring buffer/event protocol (`ctx+0x30`, `ctx+0x38`, event `ctx+0`, `ctx+8`)
through a small loop that copies `min(remaining, ring_avail)` bytes.
The 9 bytes are interpreted as two little-endian 32-bit words (`w0` at
`rsp+0x126c`, `w1` at `rsp+0x1270`) and one byte (`b8` at `rsp+0x1274`; upper
bytes are not used).

### 2.2 No magic equality test was found

The bytes observed in real streams (`44 48 28 6e 1f 20 00 00 01`, and byte 7
changing to `01` on a 4 MiB input) are **not checked as a signature** anywhere
in the decode path: the code immediately unpacks bit fields from `w0`, `w1`,
`b8`; there is no `cmp` against `0x6e284844`/`0x284844` or an expected
constant in `FUN_140013da0` or the worker. The apparent magic is the default
encoding of packed model/stream parameters for v22c4b (see bitfield table).
Malformed headers are not validated by the parser (later bounds checks only).
**[C for no check found; H that the constants are default option fields]**

### 2.3 Header bitfield layout **[C]** (field names are Ghidra local names; exact
semantic names are partly open)

`w0 = le32(bytes[0..3])`, `w1 = le32(bytes[4..7])`, `b8 = bytes[8]`.

| bits / expr | Ghidra name | default small stream | stored at ctx offset | state init use (`FUN_14003b8a0`) |
|---|---|---:|---:|---|
| `w0[3:0]` | local_316 | 4 | `ctx+0x4a` | `c3a = 8 - v` (=4) |
| `w0[7:4]` | local_312 | 4 | `ctx+0x4e` | `c3f = 8 - v` (=4) |
| `w0[11:8]` | local_313 | 8 | `ctx+0x4d` | `c3e = 8 - v` (=0) |
| `w0[15:12]` | local_314 | 4 | `ctx+0x4c` | `c3d = 8 - v` (=4) |
| `w0[19:16]` | local_315 | 8 | `ctx+0x4b` | `c3c = 8 - v` (=0) |
| `w0[22:20]` | local_317 | 2 | `ctx+0x49` | `c39 = (1<<v)-1` (=3) position-context mask default |
| `w0[25:23]` | local_319 | 4 | `ctx+0x47` | `c37 = v` |
| `w0[28:26]` | local_31a | 3 | `ctx+0x46` | `c36 = v` |
| `w0[29]` | local_32b | 1 | `ctx+0x35` | `c25 = v` |
| `w0[30]` | local_32c | 1 | `ctx+0x34` | `c24 = v` **decoder variant select** |
| `w0[31]` | local_310 | 0 | `ctx+0x50` | `c41 = v` **mtt1 mode flag** |
| `w1[7:0]` | local_328 | 31 (`0x1f`) | `ctx+0x38` | `c28 = v*0x800 + 0x800` (=0x10000) |
| `w1[10:8]` | local_31b | 0 | `ctx+0x45` | `c35 = v`: model stats variant: `<3` allocates 0x1b96c0; `1/3` +0x992200; `2/4` +0x3420000 |
| `w1[12:11]` | local_31c | 0 | `ctx+0x44` | `c34 = v`: if nonzero allocate extra `(c28+0x2000)*2 + 0x9c4c2` model buffer and init big tables |
| `w1[19:13]` | local_330 | 1 | `ctx+0x30` | `c20 = v << 24` **dictionary size in 16 MiB units** (value 1 = 16 MiB ring block count/bytes; matches 16 MiB block pointers) |
| `w1[23:20]` | local_30f | 0 | `ctx+0x51` | `c42 = v+1` = **threads-1 / thread count** in mtt0 mode |
| `w1[31:24]` | local_30c | 0 (1 for 4 MiB input) | `ctx+0x54` | `c44 = v*0x200000 + 0x200000`; also `local_148 = v*0x200000+0x200000` per-thread allocation/block size parameter |
| `b8[0]` | local_324 | 1 | `ctx+0x3c` | `c2c = v` **ldmf flag** (0 = ldmf0, 1 = ldmf1) |
| `b8[3:1]` | local_318 | 0 | `ctx+0x48` | `c38 = v` |

Observed field values for `44 48 28 6e 1f 20 00 00 01`:
`local_316=4, local_312=4, local_313=8, local_314=4, local_315=8,
local_317=2, local_319=4, local_31a=3, local_32b=1, local_32c=1,
local_310=0, local_328=31, local_31b=0, local_31c=0, local_330=1,
local_30f=0, local_30c=0, local_324=1, local_318=0`.
For the 4 MiB sample only `byte7` (`local_30c`) changes 0→1, changing
`2MB*(v+1)` to 4 MiB. This strongly matches a packed model geometry/config
word rather than a conventional fixed magic. **[C for extraction/values; H for
option mapping]**

### 2.4 Branch interpretation

* `w0[31]` (`local_310`, ctx+0x50) — **mtt1 mode**:
  * if 1, `FUN_140013da0` enters the branch at `0x1400143c2`: calls
    `0x140015c50` (`MaxThreadsUsage`) and `0x14003c650` (`MaxMemoryUsage`),
    reads 2 extra bytes from the stream into `local_120` (used as
    `local_120[0] * 0x10000` memory/block parameter, stored into thread state),
    computes the memory required per thread from `local_330`/`local_31c`/
    `local_31b` (`local_330*0x1000000 + 0x599e44 + ...`), derives thread count
    (capped 0x10, min 1) into `local_30f`, prints `"mtt1 mode threads = ... kb
    memory per thread = ... kb\n"` strings (`0x14000a5f5`, `0x14000a60b`,
    `0x14000a5d2`), and uses the mtt1 I/O scheduler `FUN_1400166b0`.
  * if 0 (default): thread count is `local_30f + 1` from the header (default
    one thread); uses `FUN_140015f70`.
* `b8[0]` (`local_324`, ctx+0x3c) — **ldmf flag**:
  * if 0 (ldmf0): skips the ldmf option block and goto `0x14001489e`; in the
    worker, after reading the chunk-header rANS seed, it skips ldmf setup.
  * if 1 (ldmf1): reads `ldmfTempPath`, `ldmfMaxMemoryUsage`,
    `ldmfDeleteTmp` from argv/INI (above), computes ldmf memory per thread
    (`0x140014036..`), prints `"ldmf mode\n temp path = ... ldmf memory per
    thread = ... kb\n"` via strings `0x14000a59e`, `0x14000a5b6`,
    `0x14000a5d2`, `0x14000a631`, `0x14000a643`, `0x14000a649`. In the worker
    it enters ldmf initialisation (`0x14002916a`) and creates the temp-file VM.
* `w0[30]` (`local_32c`, ctx+0x34) — **decoder variant**:
  * state field `c24` (byte `state+0xc24`, set in `FUN_14003b8a0`) selects the
    main block decoder in the thread worker at `0x14002909a`:
    `cmp BYTE [r12+0xc24],0`; if nonzero -> `0x140029700`, else
    `0x140037790`. Default header has bit30=1 -> **`0x140029700` is the normal
    v22c4b decoder**.
* `w1[19:13]` (`local_330`): dictionary block count/capacity in 16 MiB units;
  `FUN_14003b8a0` allocates that many 16 MiB blocks via `VirtualAlloc` and
  stores pointers in arrays at state `+0x4a8` and `+0x4b0` (see §4).
* `w1[31:24]` (`local_30c`): controls 2 MiB-scaled allocation (`2MB*(v+1)`),
  likely block/dictionary region size; matches the 4 MiB input where byte7=1.
* Other fields are passed as model geometry parameters; the 4-bit nibbles map
  to the 8-minus-nibble shift fields and to model sizes. Exact mapping to
  packer options (`-bc`, `-blo`, `-bll`, `-blr`, `-pc`, `-mc`, ...) is left to
  WP4/WP6/WP7.

### 2.5 Bytes after the 9-byte header **[C for code path; mapping to sample bytes is H]**

After the 9-byte header, the stream is chunk/block framed; the next 4 bytes are
consumed by the per-thread worker as the **initial 32-bit rANS state** for the
chunk-header stream:

```asm
; 0x14002911a (mtt0 path taken for default w0[31]==0)
mov    rax, [r13+0xa0]      ; thread ctx input buffer pointer
mov    [r12+0xb48], rax     ; state+0xb48 = byte pointer
mov    ebx, [rax]           ; first 4 bytes = rANS state
lea    rax, [rax+4]
mov    [r12+0xb48], rax     ; byte stream starts at +4
mov    [r12+0xb40], ebx     ; state+0xb40 = chunk-header rANS value
```

Then `FUN_14003afc0` decodes chunk headers (chunk type etc.) from
`state+0xb40/+0xb48`, and the block decoder gets its payload pointer from the
worker at `state+0xb38`, reading another initial 4-byte rANS state in
`FUN_140029700`/`FUN_140037790`.

For ldmf1 streams the main thread also reads `(size, bytes)` side blobs into
per-thread buffers before starting the worker (see §2.6); with ldmf0 those
blobs are absent. This matches the empirical observation that header-visible
bytes after the 9-byte prefix (`01 06 00 00 00 ...`) vary with size/mode and
should be treated by WP3 as **the first chunk-header rANS stream/chunk data**,
not as static header fields (the `44 48 28 6e 1f 20 00 00/01` prefix itself is
9 bytes). **[C for code reading order; H for exact byte 9+ sample attribution]**

### 2.6 Side buffers / ldmf blobs read by `FUN_140013da0` **[C]**

In the `local_324 != 0` (ldmf1) branch, for each thread (`uVar7` stride 0xf0)
`FUN_140013da0` reads from the input stream:

1. a 4-byte value (`local_6c`/`uStack_6a`), used as length; `VirtualAlloc(len)`
   and `ReadFile(len)` into it (stored in the per-thread context arrays; this is
   the ldmf side buffer later read at `ctx+0xb8` by the worker). If len==0 a
   null pointer is kept.
2. a 6-byte header (three 16-bit values), then `HeapAlloc` of a derived length
   and `ReadFile` of that many bytes (later accessed through other ctx fields).
Then the worker's ldmf setup case (`0x14002916a`) reads the first 4 bytes of
the `ctx+0xb8` buffer into `state+0xb8e0/0xb8e8` and calls
`FUN_14002dc90` three times to decode initial ldmf table fields, and
`FUN_14002eab0` to decode another field. Exact blob layout belongs to WP8.

---

## 3. Probability / entropy coder routines

### 3.1 Algorithm: adaptive rANS (confirmed) **[C]**

The stream coder is an **adaptive byte-renormalized range ANS (rANS)** with
two internal precision variants:

* **15-bit model** (`M = 0x8000`, mask `0x7fff`, renormalisation threshold
  `0x800000`, probability update shift 5):
  used by chunk-header / value decoders (`0x14003afc0`, `0x14003b430`,
  `0x14002d070`, `0x14002dc90`, `0x14002e160`, `0x14002e630`, `0x14002eab0`,
  and the decoder's context predictors).
* **14-bit model** (`M = 0x4000`, mask `0x3fff`, same threshold `0x800000`,
  update shift 5): used inside the main LZ block decoders
  `0x140029700`/`0x140037790` for binary context decisions.

Binary decode pattern (reconstructed from `0x14003afc0`; `x` = 32-bit state
loaded little-endian from the input prefix, `p` = 16-bit probability of symbol 0
within `[0,M]`; `in` = byte pointer):

```
slot = x & (M-1)
if slot < p:
    x = (x >> 15) * p + slot        ; Ghidra: (x&mask) + (x>>15)*p
    p += (M - p) >> 5
    bit = 0
else:
    x = (x >> 15) * (M - p) + (slot - p)
    p -= p >> 5
    bit = 1
while x < 0x800000:
    x = (x << 8) | *in++
```

(The second branch appears in decompiled form as `(x - (x>>15)*p) - p`,
algebraically identical.)

Multi-symbol models are stored as arrays of 16 unsigned 16-bit cumulative
thresholds (`freq[0..15]`); the decoder compares `slot = x & mask`
simultaneously against all 16 thresholds using SSE (`pcmpgtw`/`packsswb`/
`pmovmskb` or the equivalent Ghidra vector sequence), finds bin `k` by leading
zero/one count, updates `x` with
`x = (slot - cum[k]) + (cum[k+1] - cum[k]) * (x >> 15)` and adapts the
cumulative table toward a per-bin **target distribution** constant (stored in
static tables) using `cum += (target - cum) >> shift` (`shift=5` or 6, vectorized
`psraw`). This is an adaptive rANS with fixed target priors (the “base model
stats” mentioned in the changelog).

### 3.2 Decoder primitives and their call graph **[C]**

| VA | size | role | evidence |
|---|---:|---|---|
| `0x14003afc0` | 1124 B | **Chunk header decoder**. Decodes a first binary flag using probability at `state_model+uVar24*2` with context index at `state+0x4a58` (2-state context); if flag==1 reuses previous chunk type (`state+0x65`), otherwise decodes 16-symbol type via 16 threshold table at `state_model+0x10..0x2e` (target table `0x140002980`, shift 5). Then calls `0x14003b430` 2 or 3 times: size A with model `state_model+0x54`, size B with `state_model+0x1900`, optional size C with `state_model+0x31ac` when type<0x10 and byte table `0x14000a6c7[type]!=0`. Outputs `param_2[0]=type(0..0x3f), [1]=A, [2]=B, [3]=C`. Reads rANS state from `param_1+0xb40` and byte ptr `+0xb48`; model base = `state+0xb90` (0x4a5c bytes). | decompile; called only from thread worker `0x140028c3d`; callee `0x14003b430` |
| `0x14003b430` | 1124 B | **Value/length rANS decoder** (15-bit). Binary decision: probability array at `model+0xc + ctx_idx*2` indexed by `model+8` (2-bit state context updated `ctx = ctx*2 + bit & 3`), update shift 4 (`>>4`). If bit=0 returns 0. If bit=1 decodes 16-symbol symbol via 16 thresholds at `model + 0x2c + row*0x22` (row=`model+10` state), target table `0x140002980`, shift5. If symbol==15 decodes second 16-symbol with thresholds `+0x46c + row*0x22` (same target table); result = base + second. Then decodes `value` refinement bits using binary probs at `model + 0x8ac + ...` (bit-tree of depth `result`, max 63) with update shift4. Updates `model+10` = previous result+1. Return in `eax` is the decoded value (Ghidra shows `return iVar27`; verify register in WP5). | decompile |
| `0x14002d070` | 244 B | **16-symbol threshold rANS decoder** (15-bit, 16 thresh at `param_3+0..0x1f`, update toward target table `0x140001f00`, shift6). Called 3× by `0x14002bde0`. Returns bin index (register return; see WP5). Also same logic used as `0x14002dc90`/`0x14002e160`/`0x14002e630` with different target tables / extra bit trees. | decompile |
| `0x14002dc90` | 1221 B | **Composite 15-bit value decoder**: binary flag at `param_3+ctx*2` (update shift5) then 2×16-symbol decoders (32 thresholds at `param_3+0x10..0x4f`, target tables `0x140002140`/`0x140002150`/`0x140002160`/`0x140002170` stride 0x40), optional second 16-symbol (`+0xc70`, target `0x140002980`), then bit-tree of up to ~32 binary probs (`param_3+0x2000*... +0x12d0`, update shift4). Used by ldmf setup and `0x14002d170`. | decompile |
| `0x14002e160` | 1221 B | variant of `0x14002dc90` (different target/model offsets); used in `0x14002d170`. | caller/branch |
| `0x14002e630` | 1144 B | variant of composite value decoder with bit-tree; used in `0x14002d170`. | caller |
| `0x14002eab0` | 610 B | **15-bit interval-value decoder**: 16-symbol decoder with target table `0x140001f00` (shift6), optional second 16-symbol (`+0x11..0x20` thresholds, same target), then reads extra uniform bits of length from `param_3` table (bit-count from byte at `*param_3 + 7 + idx*8`), update shift6. Used by ldmf setup and `0x14002d170`. | decompile |
| `0x14002bde0` | 4751 B | **Context-model block helper**; calls `0x14002d070` 3× with different sub-tables on the buffer `state+0xb70` (0x2a7c00 bytes), builds/updates probabilities (inlined). Called by both main decoders (via `0x1400399a0` for the alternate one). Exact semantic (literal context bytes?) open for WP6. | callers/callees |
| `0x140029700` / `0x140037790` | 7.1K / 6.3K | **Main LZ chunk decoders**; binary adaptive rANS (14-bit, shift5) is inlined throughout (see §4). | decompile head + call chain |

Probability initialisation:

* `0x14003edb0(state_model_buf)` — resets the chunk-header model buffer
  (`state+0xb90`, size 0x4a5c): fills 16-entry threshold structures (stride
  0x44 bytes; two 16-short cumulative arrays + 0x8000 boundary values) with
  patterns from `0x140002940`/`0x140002950` and `0x14000a4c0`/`0x14000a4c8`;
  zeroes context bytes.
* `0x14003e430(ptr_table, options)` — called at **every block/chunk group**
  before `0x14003edb0` in the worker; re-initialises the six big model buffers
  pointed to by state `0xb50/0xb58/0xb60/0xb68/0xb70/0xb78` using constant
  templates `0x14000a4a0` (0x2000 x8), `0x14000a4b0` (0x8000 x8),
  `0x14000a4c0` (0x4000 x8), `0x140001bc0/1bd0`, `0x140001ec0/1ed0`,
  `0x140002940/2950`, `0x140002ee0`, and the target table. It calls
  `0x14003c9d0`, `0x14003db50`, `0x14003cee0` for sub-table initialisation and
  uses `options+0x14` (`c34`) / `options+0x15` (`c35`) to choose sizes.
* `0x14003c9d0`, `0x14003d330`, `0x14003db50`, `0x14003cee0` — initialise
  specific model arrays (see candidate list and table list; details for WP5/6).

### 3.3 Model layout notes (for WP5/6)

* Big model buffers are funnelled through `FUN_14003b8a0` (called once per
  worker thread, result pointer stored in thread ctx field `[2]` and returned
  to callers):
  * `state+0xb50` (size `0x0e5fe8`): base model; also referenced as
    `state->b50`, model base for chunk-header buffers? (header model is
    separate at `state+0xb90` size `0x4a5c`).
  * `state+0xb90` (0x4a5c): chunk-header/block-header adaptive model.
  * `state+0xb58` (0x1b96c0 if `c35<3`): secondary stats/model.
  * `state+0xb60` (0x992200 if c35 in {1,3}; 0x3420000 if {2,4}; else
    unallocated): large context/model for selected detection modes.
  * `state+0xb68` (`(c28+0x2000)*2 + 0x9c4c2` if `c34 != 0`): optional extra
    model/graphic contexts.
  * `state+0xb70` (0x2a7c00): predictor/model workspace used by
    `0x14002bde0`, `0x140033130`, `0x140033770`, `0x1400351c0`.
  * `state+0xb78` (0x207800), `state+0xb90` model state, dictionary blocks
    (see below), etc.
* Model entries seen: stride `0x44` (68 bytes) = `[16 ushort cumulative][0x8000]
  [16 ushort cumulative][0x8000]`, used for 16-symbol models; binary models
  are single 16-bit probabilities (`0x4000`/`0x8000` scale) or pairs.

---

## 4. Main orchestration and decode-loop structure

### 4.1 `FUN_140013da0` (top-level orchestrator) **[C]**

After header parse and INI/argv option handling (`0x14001489e` onward):

1. Initializes `CRITICAL_SECTION` at `local_360` (the shared context object;
   `ctx` base = `rsp+0x1038`; thread/macro state stored alongside it).
2. Chooses number of threads = `ctx+0x51 (local_30f) + 1` (or mtt1 computed
   value), max 16, min 1.
3. For each thread creates two buffers (`VirtualAlloc` when ldmf1, or
   `HeapAlloc(0x1000)` in mtt1) and per-thread context block of `0xf0` bytes:
   * offset 0: pointer to shared context `/ local_360`
   * +0x08 thread index, +0x0c thread count
   * +0x10 state pointer (filled by worker via `0x14003b8a0`)
   * +0x18 block descriptor pointer, +0x20 state, +0x28 completion status
   * +0x30/+0x38 events, +0x40..+0x48 etc. block descriptors, +0xa0/+0xb8
     input/side-buffer pointers, +0xd0/+0xd8/+0xe0 timing/stat fields
   * per-thread handles array (`local_f0`).
4. Creates worker thread: `CreateThread(NULL,0,0x140028a40, &thread_ctx, 0,
   &tid)`, priority `SetThreadPriority(-1)` (THREAD_PRIORITY_LOWEST).
5. Runs the **block I/O scheduler** in the main thread:
   * `0x140015f70` when mtt0 (`w0[31]==0`, default);
   * `0x1400166b0` when mtt1 (`w0[31]==1`).
   These functions (1846/2525 bytes) exchange 16 MiB-ish blocks with workers
   through the per-thread slots/events, using `ReadFile`/`WriteFile` (mode 1)
   or transfer ring/events (mode 2). They read/write block sizes and copy data
   into per-thread buffers (`state+0xb38` / block descriptors). They do not
   call codec functions directly.
6. Joins workers: signals stop (`block state=2`), waits events, frees buffers,
   calls `DeleteCriticalSection`, prints ldmf stats if enabled, returns status.

### 4.2 Worker `FUN_140028a40` **[C]**

Called once per thread with thread context pointer in `rcx`.

1. `state = FUN_14003b8a0(&ctx_shared+0x30, ctx_crit)` -> allocates and
   initialises the per-thread state (`0x1498` bytes) and large model buffers
   listed in §3.3; copies option fields at `shared_ctx+0x30..0x58` to state
   offsets `0xc20..0xc48`.
2. Per block/chunk-group loop (`LAB_0x140028b3e`):
   * clears state first `0x4a8` bytes and sets `state+0x70 =
     0x140005ac0` (state table), `state+0x60=0`;
   * calls `FUN_14003e430(&state->b50, &state->options)` (reset model buffers)
     and `FUN_14003edb0(state->b90)` (reset chunk-header model);
   * if mtt1 (`ctx+0x50 !=0`) waits for block job (`WaitForSingleObject`),
     else (mtt0 default) clears last 128 KiB of first dictionary block and
     reads initial chunk-header rANS state from `[thread_ctx+0xa0]` as shown in
     §2.5;
   * if ldmf flag (`ctx+0x3c`) != 0, performs ldmf init at `0x14002916a`
     (reads `[thread_ctx+0xb8]` headers via `0x14002dc90`/`0x14002eab0`, builds
     temp filename `<ldmfTempPath>temp_<threadIndex>.ldmf` from strings
     `0x14000a684` `"temp_"` and `0x14000a68a` `".ldmf"`, opens it, sets up
     the ldmf VM `0x14002d170` and calls `0x14002d170`); otherwise skips;
   * sets `state+0xb38` payload pointer and calls the block decoder selected
     by `state+0xc24`:
     - `state c24 != 0` (default) -> `FUN_140029700(state, length)`
     - `state c24 == 0` -> `FUN_140037790(state, length)`
   * block header decode before each chunk via `FUN_14003afc0(state, &chunk)`:
     * `chunk[0]` = chunk type `0..0x3f`
     * if type 1..4: chunk output size = `chunk[3] * type`
     * if type 5..7: chunk output size = `chunk[3] * dword_0x14000a510[type-5]`
       where table = `{2,4,4,4}`
     * if type == 0x3f: raw/stored copy of `chunk[2]` (`local_78`) bytes from
       input buffer to output buffer (SIMD loop, no codec call)
     * otherwise call main decoder with `chunk[1]` (`local_7c`) as length
       parameter; decoder writes output to the ring at `state+0x58` etc.
   * after each chunk: updates `state+0xc39` (context mask) from byte table
     `0x140005a98[type]` if `type < 0x25`; sets `state+0x2e6 =
     max(c39,7)`; updates `state+0x58` output position (24-bit offset within
     16 MiB block + block index in top 8 bits); advances chunk output
     accounting (`state+0xc50` etc); if data detection flag `state+0x30d`
     (`c34?` actually byte `state+0x30d*4=0xc34`) nonzero tracks per-position
     data type byte (`state+0x2d2...`).
3. Completion: signals events, calls `FUN_14003c170(state)` cleanup, returns.

### 4.3 Main LZ decoders `FUN_140029700` / `FUN_140037790` **[C / H]**

Both take `(state, length)`. Their first ~7k characters of pseudocode are
nearly identical; call sites mirror each other almost exactly:

| stage | `FUN_140029700` call site | `FUN_140037790` call site |
|---|---|---|
| init ldmf/dict helper | `0x140029a44 -> 0x14002d170` | `0x140037ac0 -> 0x14002d170` |
| CRT copy helpers | `0x140029b01 -> 0x14004529c`, `0x140029b1c -> 0x140045c34` | `0x140037b7d`, `0x140037b98` |
| token/value decoders | `0x14002ed20`, `0x14002f940`, `0x140030410`, `0x140030f10` (call sites `0x14002a0e5`, `0x14002a162`, `0x14002a1e0`, `0x14002a257`) | `0x14003811e`, `0x14003818d`, `0x1400381fd`, `0x140038266` |
| context-mix helper | `0x14002bde0` at `0x14002a2f7` | `0x1400399a0` at `0x1400382b2` (calls `0x14002bde0`) |
| mode/context helper | `0x140031740` at `0x14002a376` (-> `0x1400319f0`) | `0x14003831f` |
| context predictors | `0x140033130` at `0x14002a3fe`, `0x140033770` at `0x14002a470`, `0x1400351c0` at `0x14002a4fc` | `0x14003839e`, `0x140038408`, `0x14003848e` |
| extra wrapper | `0x140035820` at `0x14002a59a` (-> `0x1400364c0`, `0x140036730`) | `0x140039ae0` at `0x140038527` (-> same two) |
| output ring grow | `call [IAT HeapReAlloc]` at `0x14002a890` | at `0x140038806` |

Head of both decoders (confirmed from decompile):

* Reads rANS state from `**state+0xb38` (first 4 bytes at payload pointer) and
  sets byte pointer `in = payload_ptr + 4`; uses 14-bit binary decisions
  (`mask 0x3fff`, threshold `0x4000`, `while x < 0x800000: x=(x<<8)|*in++`,
  `p += (0x4000-p)>>5` / `p -= p>>5`).
* Keeps output position `state+0x58` (low 24 bits offset inside a 16 MiB
  dictionary block; high byte selects block in arrays at `state+0x4a8`
  (block end/pred ptr) and `state+0x4b0` (block base)); block count at
  `state+0x8b8`; previous byte before current position fetched from ring
  (`(pos&0xffffff)==0 ? block[last] : block[pos-1]`).
* Context/token model selection (seen at `LAB_140029e04`/`LAB_140037e75`):
  `pos_context = ((pos - state_pos_base) & (state+0xc39 /*mask*/))` indexes
  table `state+0x68` (`&0x140005b40 + min(type,0x24)*0x10`), giving a context
  byte; then `state+0x70` (`0x140005ac0`, 100-byte state table) maps that
  context to a small state id (`bVar6`, with 99 sentinel), and the
  corresponding probability array entries in `state+0xb50` (base model) are
  decoded with the 14-bit rANS binary coder (`lVar36 + ctx*0x40 + local_78*4`,
  second probability at `+2`). **No explicit literal/match split was decoded
  in this wave** beyond the first binary decision and its second conditional
  bit; WP6 will recover the exact state machine.
* On a literal token, byte-level model/context mixing is done through the
  helper family; on match tokens, previous/distance-context helper
  `0x1400351c0` and predictors produce context addresses; output bytes are
  copied from ring/dictionary (`state+0x4a8/+0x4b0` with 16 MiB block
  wraparound; helper functions `0x140017090` etc update probability models).
* **Detection / model selection**:
  * chunk type (from `0x14003afc0`) determines: context-table row in
    `0x140005b40` (min(type,0x24)), context bit count/mask from
    `0x140005a98[type]` (values 0,1,3,7,15) stored at `state+0xc39`, and
    per-chunk model state table choice through `state+0x64` (`max(mask,7)` at
    `state+0x2e6`).
  * `w0[30]` (`state+0xc24`) chooses between `0x140029700` and
    `0x140037790` (the two decoders). Their only structural differences are
    the context-mixing helper (`0x14002bde0` vs wrapper `0x1400399a0`) and the
    extra wrapper (`0x140035820` vs `0x140039ae0`), suggesting two variants of
    the same LZ core (e.g. detection/context mode); exact semantic difference
    left for WP6/WP7.
  * The helper `0x140031740 -> 0x1400319f0` (5.4 KB) plus
    `0x140032f20/32f90/32fe0/33060/...` is a large detection/context/model
    chooser; it is called unconditionally in the token loop (likely the
    `-dt`/position-context selection logic). WP7 should own it.
* **ldmf handling**:
  * flag in header (`b8[0]`) enables ldmf initialisation in worker and side
    buffers; `FUN_14002d170` (2.8 KB) is called at worker ldmf setup and at the
    start of both decoders; it decodes ldmf descriptor fields with
    `FUN_14002dc90/2e160/2e630/2eab0`, manages a 0x10000-entry (×0x18 bytes)
    history table plus a pointer table, and calls `FUN_1400283e0` (below) to
    allocate 8 MiB “virtual memory” blocks.
  * `FUN_1400283e0` (1.6 KB) is the ldmf VM backing store: index by offset
    (`>>18`), maps up to 0x20 slots of 8 MiB (`VirtualAlloc(0x800000)`), and
    when out of RAM writes/reads a block to the temp file opened with `"w+b"`
    (`0x14000a658`) at offset `slot<<23` using `fseek`/`fwrite`/`fflush`;
    on failure `MessageBoxA(..., "Can't create vm temp file!\n...", "lolz
    (ldmf)", 0x10)` and `swi(3)` trap.
  * `FUN_14002dc90/2e160/2e630/2eab0` decode the ldmf stream's initial tables
    (their models live at `state+0xab8` buffer `0x128a14`, offsets `0xc25c0`
    and `0x123890`; allocated when `c2c` ldmf flag set in `FUN_14003b8a0`);
    `FUN_14003d330` initialises that ldmf model buffer.

### 4.4 Thread/block and memory layout inside state **[C]**

From `FUN_14003b8a0` (2.2 KB, allocates `0x1498` byte state with
`HeapAlloc`+zero) and `FUN_14003e430`:

* dictionary ring: `uVar12 = options.c20` (dictionary bytes, `local_330<<24`),
  allocated in 16 MiB (`0x1000000`) `VirtualAlloc` chunks; block pointers
  stored at state `+0x4b0` and associated array `+0x4a8`; block count at
  `+0x8b8`; wraparound copies last/first entry. `FUN_14003b8a0` also builds
  small `HeapAlloc(0x8a0)` code-length/value mapping arrays from byte tables
  `0x14000a6d7` (12-bit range), `0x14000a6e7` (0x7fffffe0 range),
  `0x14000a706`, `0x14000a716`, `0x14000a71e`; these are the canonical
  code-length distribution tables used by the model/output helpers.
* allocates model/lookup buffers at state offsets listed §3.3,
  model header `state+0xb90` (`0x4a5c`), `state+0x8c0/0x8e0/0x920/0x968...
  fields used by ldmf/ldmf-vm and predictors; option/constant copies at
  `state+0xc20..0xc48`.
* `FUN_14003c170` frees state buffers at thread end (calls `0x140045d80`).

---

## 5. Static tables (addresses and extraction)

All addresses in `.text`; extract with file offset `va - 0x140001000 + 0x400`
(`objdump -s -j .text` or the Python helper below).

| VA / range | shape / size (observed) | contents / role | confidence |
|---|---|---|---|
| `0x1400010a0` | 10 shorts | `0, 0x1249, 0x2492, ..., 0x8000` (`32768/7` steps): 8-bin unnormalized init? | [C] used? not in codec direct list |
| `0x1400010e0..0x140001160` | 8 rows × 8 shorts (0x10 stride) | target update distributions (0→0x35 staircase, 0x8000 markers), used by predictor `0x140017090` etc (`DAT_1400010e0`) | [C] |
| `0x140001160` | 8 shorts | 0,0x1000,0x2000,...,0x7000 ramp; used by model-init `0x14003c9d0`/`0x14003db50` | [C] |
| `0x1400011a0..` | rows of 8 shorts, stride 0x10 | target distributions used by predictors (`DAT_1400011a0`) | [C] address/use; bounds TBD |
| `0x140001220..0x140001260` | 4 × 8? shorts | 0..0x7c ramp (step 4) + mirrored ramp; used by init helpers | [C] |
| `0x140001260..0x140001a60` | 32? rows × 0x40 bytes (32 shorts) | model target distributions used by SIMD model updates (`[image+0x1260 + row*0x40]`) | [C] address/stride |
| `0x140001a60`/`0x140001a70` | 10 shorts | `0, 0x0e38, ..., 0x8000` (32768/9 steps) staircase | [C] |
| `0x140001aa0..` | rows stride 0x20 (16 shorts) | target distributions used by `0x140027e60` (`DAT_140001aa0`, then `DAT_140001c00`) | [C] address/stride; bounds TBD |
| `0x140001bc0`/`0x140001bd0` | 16 shorts total (8+8) | 0,0x800..0x7800 / 0x4000..0x7800 targets; model init templates used by `0x14003e430`, `0x14003db50` | [C] |
| `0x140001c00..` | rows stride 0x20 | target distributions used by predictors (e.g. `0x140027e60`, `0x14001e340`) | [C] |
| `0x140001e00` | 8 shorts | 0,0x1000..0x7000 ramp | [C] |
| `0x140001ec0`/`0x140001ed0` | 16 shorts (8+8) | same staircase as 1bc0/1bd0, used in model init | [C] |
| `0x140001f00..0x140002100` | 16 rows × 0x20 (16 shorts), stride 0x20 | target distributions for 16-symbol decoder `0x14002d070`/`0x14002eab0` (`DAT_140001f00`, shift 6) | [C] |
| `0x140002100..0x140002140` | 32 shorts | ramp 0,4,8,...,0x7c (0x10000?) | [C] |
| `0x140002140..0x140002940` | 32 rows × 0x40 (4×16 shorts), stride 0x40 | target distributions for `0x14002dc90` (`DAT_140002140/150/160/170`) | [C] |
| `0x140002940`, `0x140002950` | 16 shorts each (two 8-short halves) | model init templates (0,0x800..0x7800 / 0x4000..0x7800) used by `0x14003edb0`, `0x14003e430`, `0x14003c9d0`, `0x14003d330` | [C] |
| `0x140002980..0x140002b80` | 16 rows × 0x20 (16 shorts), stride 0x20 | target distributions for chunk-header 16-symbol model (`0x14003afc0`, `0x14003b430`, `0x14002dc90`, `0x14003edb0`) | [C] |
| `0x140002b80..0x140002d78` | pointer tables of 8-byte function pointers, 0x30-byte records; two families (0x2b80, 0x2d80) | context-mixer / predictor dispatch tables: entries at `0x2b80` -> `0x14001e340` ... records: `{func, ?, func@+0x20, func@+0x28}` (list below) | [C] pointer values |
| `0x140002ee0..` | shorts/ramp tables | init data for `0x14003e430` (`0x140002ee0` etc) | [C] |
| `0x140005a98` | 37 bytes | chunk type -> context mask table: bytes `00 00 01 00 03 07 0f 0f 0f 00 00 00 01 03 07 0f 00 01 01 03 00 ... 03 03 07 03 0f 00 00 00` (indexed by chunk type 0..0x24) | [C] read in worker `0x140028c84` |
| `0x140005ac0` | 100 bytes (`0..0x63`) | state lookup table: mostly `0x63` (=99 sentinel), with values 0..13 at scattered indices (`0x3f`=0, `0x29`=2, ...); assigned to `state+0x70`; indexed by context byte from `0x140005b40` | [C] |
| `0x140005b40` | 37 rows × 16 bytes (0x250) | context-class table per chunk type; pointer `&0x140005b40 + min(type,0x24)*0x10` stored `state+0x68`; row 0 all zero, row 1 `0x37 00...`, row 2 `38 39`, row 3 `3a 3b 3c`, row 4 `3d 3e 3f 40`, row 5 `1f 20 21 22 23 24 25 26`, ... | [C] |
| `0x140005e60` | 16-bit lookup table (at least ~0x1000 bytes; accessed with index `(cum_hi-cum_lo)>>2 * 2`) | model probability/price-like split table; values start `ffff d000 c000 b6a4 ...` (decreasing) | [C] address/use; size to confirm WP7 |
| `0x14000a3c0..0x14000a490` | small SIMD mask/shuffle/constant arrays (16–64 B each) | used by context predictors: `a3c0`=16×1; `a3d0`=0x001f3f1f ×4; `a3e0`=4×1; `a3f0`/`a420` masks; `a400`=0x0001 ×8; `a410`=0x00ff ×8; `a430`=0x0056 ×8; `a440/a450`=reverse order tables 0..7/7..0; `a460`=0x24 ×8; `a470/a480`=0..5/5..0; `a490`=0x33 ×8 | [C] |
| `0x14000a4a0`, `0x14000a4b0`, `0x14000a4c0` | 8 shorts each | pattern constants `0x2000`, `0x8000`, `0x4000` (model init) | [C] |
| `0x14000a4d0..0x14000a510` | 64 bytes | 0/1 pattern tables used by predictors | [C] |
| `0x14000a510` | 4 dwords | `{2, 4, 4, 4}` chunk size multipliers for chunk types 5..7 | [C] |
| `0x14000a690..0x14000a746` | byte tables / arrays (varies) | chunk-header auxiliary tables: `0x14000a6a7`, `0x14000a6b7`, `0x14000a6c7`, `0x14000a6d7`, `0x14000a6e7`, `0x14000a706`, `0x14000a716`, `0x14000a71e` (canonical code-length / tree tables used in `0x14003afc0`/`0x14003b430`/`0x14003b8a0`); e.g. 0x14000a6d7/6e7/706/716/71e are byte-length sequences used to build decoding maps (`0xff`-terminated for some) | [C] |
| `0x14000a726..` | strings | option/section/IO names (see §1), `lolz`, banner etc | [C] |
| `0x140002b80` pointer entries | see list | `0x14001e340, 1e620, 1e920, 1ed10, 1f0b0, 1f5a0, 1fa20, 20050, 205e0, 20da0, 21b40, 220b0, 22590, 22ed0, 23670, 24210, 24520, 24a60, 24f30, 25b00, 26620, 274a0, 27870, 27e60` | [C] |
| `0x140002d80` pointer entries | see list | `0x140017090, 17410, 179b0, 17ea0, 18450, 18b90, 191c0, 19770, 19cf0, 1a190, 1adb0, 1b200, 1b5f0, 1b940, 1c010, 1c600, 1c980, 1d040, 1d630, 1d910, 1de70` | [C] |

Extraction snippet (validated against `objdump`):

```sh
python3 - <<'EOF'
data = open('/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe','rb').read()
def read(va, n):
    off = va - 0x140001000 + 0x400
    return data[off:off+n]
print(read(0x140001260, 64).hex(' '))
print(read(0x140002980, 64).hex(' '))
print(read(0x140005a98, 37).hex(' '))
print(read(0x140005ac0, 0x64).hex(' '))
print(read(0x140005b40, 37*16).hex(' '))
EOF
```

---

## 6. Function summary / call graph

### 6.1 Top-level call graph

```
entry 0x140043914
 └─ __scrt_common_main_seh 0x140043798
     └─ 0x1400134a0
         └─ 0x1400134e0 main (banner, args, CreateFile/transfer setup)
             ├─ 0x14003f0c0 transfer setup (mode 2)
             ├─ 0x140013da0 orchestrator
             │   ├─ 0x140015c50 MaxThreadsUsage parser
             │   ├─ 0x14003c650 MaxMemoryUsage/ldmfMaxMemoryUsage parser
             │   ├─ 0x140015f70 block I/O scheduler (mtt0)
             │   ├─ 0x1400166b0 block I/O scheduler (mtt1)
             │   └─ CreateThread -> 0x140028a40 worker
             │       ├─ 0x14003b8a0 state alloc/init
             │       ├─ 0x14003e430 model reset (-> 0x14003c9d0, 0x14003db50, 0x14003cee0)
             │       ├─ 0x14003edb0 header model reset
             │       ├─ 0x14003afc0 chunk header decode (-> 0x14003b430 x2/3)
             │       ├─ 0x14002d170 ldmf setup/update (-> 0x1400283e0 VM, 0x14002dc90/2e160/2e630/2eab0)
             │       ├─ 0x140029700 main decoder (default)  [or 0x140037790]
             │       │   ├─ 0x14002ed20 / 0x14002f940 / 0x140030410 / 0x140030f10  (16-ary token/value rANS decoders)
             │       │   ├─ 0x14002bde0 (-> 0x14002d070 x3) or 0x1400399a0 (->0x14002bde0)
             │       │   ├─ 0x140031740 (-> 0x1400319f0 -> 0x140032f20/32f90/32fe0/33060...)
             │       │   ├─ 0x140033130 (table-dispatch predictors)
             │       │   ├─ 0x140033770 (-> 0x140033990 -> 0x140034f80/35030/350f0)
             │       │   ├─ 0x1400351c0 (-> 0x1400353a0, table-dispatch predictors)
             │       │   ├─ 0x140035820 (-> 0x1400364c0, 0x140036730) or 0x140039ae0 (same)
             │       │   └─ 0x14004529c/0x140045c34 (CRT copy helpers), HeapReAlloc
             │       └─ 0x14003c170 state free
             ├─ 0x14003f4c0 transfer completion
             ├─ 0x14003f520 strlen helper, 0x14003f570 memcpy thunk
             └─ 0x140045xxx CRT / 0x140046xxx exit runtime
```

### 6.2 Important functions (address, role, confidence)

| VA | size (r2) | role | confidence |
|---|---:|---|---|
| `0x140043914` | 22 B | PE entry; security cookie + CRT main | [C] |
| `0x140043798` | — | `__scrt_common_main_seh` | [C] |
| `0x1400134a0` | 116 B | CRT main wrapper; sets MXCSR, calls `FUN_1400134e0` | [C] |
| `0x1400134e0` | 2293 B | real `main`: banner, `-idx=`, file/transfer setup, exit codes | [C] |
| `0x140013da0` | 7845 B | orchestrator: 9-byte header parse & bitfields, ldmf/mtt1 options, thread creation, calls block scheduler | [C] |
| `0x140015c50` | 800 B | `MaxThreadsUsage` parser (percentage of CPU count) | [C] |
| `0x14003c650` | 886 B | `MaxMemoryUsage`/`ldmfMaxMemoryUsage`/buffer-size parser | [C] |
| `0x140015f70` | 1846 B | block I/O scheduler, mtt0 | [C] |
| `0x1400166b0` | 2525 B | block I/O scheduler, mtt1 | [C] |
| `0x140028a40` | — (Ghidra) | worker thread: state/model init, chunk loop, calls main decoder, ldmf setup | [C] |
| `0x14003b8a0` | 2242 B | allocate/init per-thread decoder state (0x1498) + model/dict buffers | [C] |
| `0x14003e430` | 3519 B | per-block model-buffer reset + constants | [C] |
| `0x14003edb0` | 771 B | chunk-header model reset | [C] |
| `0x14003afc0` | 1124 B | chunk header rANS decode: type + 3 values (calls `0x14003b430`) | [C] |
| `0x14003b430` | 1124 B | 15-bit rANS value decoder (bit + 16-sym + refinement tree) | [C] |
| `0x14002d070` | 244 B | 16-symbol 15-bit rANS decoder/updater | [C] |
| `0x14002dc90` | 1221 B | 15-bit composite value decoder (ldmf/chunk fields) | [C/H] |
| `0x14002e160` | 1221 B | variant composite value decoder | [H] |
| `0x14002e630` | 1144 B | variant composite value decoder with bit tree | [H] |
| `0x14002eab0` | 610 B | 15-bit interval-value decoder with extra bits | [C] |
| `0x14002d170` | 2843 B | ldmf table/state updater (called from worker/decoders) | [C/H] |
| `0x1400283e0` | 1618 B | ldmf 8 MiB VM block allocator + temp-file swap | [C] |
| `0x140029700` | 7129 B | main LZ block decoder (default variant, header bit30=1) | [C] |
| `0x140037790` | 6310 B | main LZ block decoder (alternate variant, bit30=0) | [C] |
| `0x14002bde0` | 4751 B | context/mix helper called once per token loop; uses `0x14002d070` 3× | [C caller, H semantics] |
| `0x14002ed20/2f940/30410/30f10` | 3.1K/2.8K/2.8K/2.1K | four adaptive 16-ary rANS token/value decoders (tables `0x2ca0/2cd0`, `0x2c40/2c70`, `0x2be0/2c10`, `0x2b80/2bb0`) | [C addresses, H exact token meaning] |
| `0x140031740` | 677 B | wrapper into `0x1400319f0` (5.4 KB) model/detect chooser | [C caller] |
| `0x140033130` | 1600 B | context predictor using previous bytes via function pointers `0x140002d80...` | [C] |
| `0x140033770` | 536 B | context predictor -> `0x140033990` (5.6 KB) -> subhelpers | [C] |
| `0x1400351c0` | 478 B | distance-based context predictor -> `0x1400353a0` | [C] |
| `0x140035820` | 877 B | wrapper `0x1400364c0` + `0x140036730` (variant A) | [C] |
| `0x1400399a0` | 307 B | wrapper over `0x14002bde0` (variant B) | [C] |
| `0x140039ae0` | 499 B | wrapper over `0x1400364c0` + `0x140036730` (variant B) | [C] |
| `0x1400364c0` | 611 B | context helper | [H] |
| `0x140036730` | 972 B | context helper | [H] |
| `0x140036b00` | 1736 B | detection/context helper (not directly called in list; table/indirect) | [H] |
| `0x1400371d0` | 1469 B | detection/context helper | [H] |
| `0x1400399a0/39ae0` | see above | alternate variant wrappers | [C] |
| `0x14003a540` | 1469 B | detection/context helper (indirect/table) | [H] |
| `0x14003ab00` | 1213 B | detection/context helper | [H] |
| `0x14003c170` | 1240 B | free per-thread state at worker exit | [C] |
| `0x14003c9d0` | 1288 B | initialise model table (called by `0x14003e430`) | [C] |
| `0x14003d330` | 2079 B | initialise ldmf model buffer (called by `0x14003b8a0`) | [C] |
| `0x14003db50` | 2261 B | initialise model buffer (called by `0x14003e430`) | [C] |
| `0x14003cee0` | — | initialise/clear model buffer (called by `0x14003e430`) | [C] |
| `0x14003f0c0` | 1024 B | transfer-mode named events/mappings setup; error MessageBoxes | [C] |
| `0x14003f4c0` | 87 B | transfer-mode completion status | [C] |
| `0x14003f520` | 66 B | `strlen` (SIMD) helper | [C] |
| `0x14003f570` | 6 B | `memcpy` thunk via `0x140003160` -> `0x140041480` | [C] |
| `0x140041190` / `0x1400411b0` | small | strcpy/strcat-like string helpers | [C] |
| `0x14004529c`/`0x140045c34` | CRT | memory copy helpers (`memcpy_s`-like / `memmove_s`-like) called in decoders for ring wrap copies | [H] |
| `0x140041480` | — | memset-like helper (used to clear blocks/state) | [H] |

Additional codec-range functions that form the model-predictor families and
appear in the function-pointer tables (Ghidra list; candidate targets for
WP7/WP5):
`0x140017090, 0x140017410, 0x1400179b0, 0x140017ea0, 0x140018450, 0x1400189e0,
0x140018b90, 0x140019030, 0x1400191c0, 0x140019770, 0x140019cf0, 0x14001a190,
0x14001adb0, 0x14001b200, 0x14001b5f0, 0x14001b940, 0x14001c010, 0x14001c600,
0x14001c980, 0x14001d040, 0x14001d630, 0x14001d910, 0x14001de70,
0x14001e340, 0x14001e620, 0x14001e920, 0x14001ed10, 0x14001f0b0,
0x14001f5a0, 0x14001fa20, 0x140020050, 0x1400205e0, 0x140020da0,
0x140021b40, 0x1400220b0, 0x140022590, 0x140022ed0, 0x140023670,
0x140024210, 0x140024520, 0x140024a60, 0x140024f30, 0x140025b00,
0x140026490, 0x140026620, 0x1400274a0, 0x140027870, 0x140027e60`
(these are SIMD probability-predictor/context-mix routines operating on
`state+0xb70`/model structs; each uses target tables from `0x1400010e0..` and
returns a 16/32-bit prediction; selected through pointer tables around
`0x140002b80` and `0x140002d80`).

Function-pointer table entries observed in data (addresses of function
pointers): see §5. The two tables are 8-record families (`0x2b80` based) and
predictor family (`0x2d80` based) with records containing pointers at
`+0x00`, `+0x20`, `+0x28` (the caller `0x140033130` dispatches through
`(&PTR_FUN_140002da0)[k*6]`, i.e. 0x30-byte records).

---

## 7. How to reproduce this map

```sh
BIN=/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe
rabin2 -I "$BIN"; rabin2 -S "$BIN"
strings -t x -n 4 "$BIN" > strings.txt
objdump -d -M intel --no-show-raw-insn "$BIN" > dis.txt
# key addresses
grep -n '140043914:\|1400134a0:\|1400134e0:\|140013da0:' dis.txt
grep -n '1400290a[0-9a-f]\|140028a40:' dis.txt
```

REA calls that produced the evidence (in order):
`mcp__rea__open_binary(path=/mnt/IA_LAB/agentes/loly/ref/unpack/cls-lolz_x64.exe)`,
`mcp__rea__binary_overview()`, `mcp__rea__search_strings(pattern=...)`,
`mcp__rea__xrefs(address=...)`, `mcp__rea__list_procedures(detail="summary")`,
`mcp__rea__search_procedures(...)`, `mcp__rea__procedure_pseudo_code(procedure=...)`,
`mcp__rea__inspect_analysis_view(source=retained, view={kind:"native",
facet:"pseudocode", offset, limit})`, `mcp__rea__procedure_callees`, 
`mcp__rea__procedure_callers`, `mcp__rea__analyze_function(detail="summary")`.
Retained evidence IDs for key decompilations: `FUN_140013da0`
`ev_5bafd6628b6efa92adbef2ed481045957dc7d4d8c95a57fce4ce76f6a8c5a201`,
`FUN_140029700` `ev_30b5762fccff6fab340281b8f1ad91c945bc3a1d39ea19ef56fce12ea99f4485`,
`FUN_140037790` `ev_3933b91bc77a2f8bbcf1be506530f4811b853144538508119d9c7c47794d355f`.

---

## 8. Open questions / handoff to later WPs

1. **Header field semantics**: bitfield extraction and default values are
   confirmed; mapping of `w0[3:0],[7:4],[11:8],[15:12],[19:16]`,
   `w0[22:20]`, `w0[25:23]`, `w0[28:26]`, `w0[29]`, `w0[30]`,
   `w1[10:8]`, `w1[12:11]`, `w1[19:13]`, `w1[23:20]`, `w1[31:24]`,
   `b8[3:1]` to packer options/defaults is not yet mapped (WP4/WP6). The
   observed `w1[31:24]` byte7 change on 4 MiB input (0→1) is consistent with
   `2MB*(v+1)` buffer size but not yet proven.
2. **No magic check**: the decoder trusts the 9-byte prefix. Confirm whether
   any downstream function rejects a wrong `44 48 28 6e` prefix (none found in
   the parser; malformed input likely mis-decodes/crashes rather than clean
   error).
3. **CLS.ini section name**: binary derives `lolz_x64` from
   `cls-lolz_x64.exe`, while bundled `CLS.ini` has `[lolz]`; verify effective
   options under Wine (WP2/WP3).
4. **Byte layout after the 9-byte prefix** (`01 06/07/08 00 00 00 ...` in
   PROJECT.md) is not yet reconciled with code: likely 4-byte chunk-header rANS
   seed + ldmf side blobs + chunk framing. WP3/WP8 should verify with samples.
5. **Main LZ decode grammar**: exact meaning of the inlined binary decisions
   (literals vs match/rep0/length/distance), context selection/model index
   arithmetic, and which subset of the 16-ary value decoders maps to which
   field belong to WP6.
6. **Detection / DXT / raw models**: `0x140031740`/`0x1400319f0`,
   `0x14002bde0`/`0x1400399a0`, `0x140035820`/`0x140039ae0`,
   `0x1400364c0`/`0x140036730`, predictor tables at `0x140002b80`/`0x140002d80`
   and target tables are mapped only by address/call relationships (WP7).
7. **ldmf**: `FUN_14002d170` state machine and `FUN_14002dc90/2e160/2e630/2eab0`
   field parsing, 8 MiB VM (`0x1400283e0`) and temp-file behavior need detailed
   decompilation (WP8). `ldmfDeleteTmp` default/use unresolved.
8. **Two main decoders**: `0x140029700` vs `0x140037790` differ only in two
   helper wrappers per call-site comparison; exact condition/meaning of
   `w0[30]` (`state+0xc24`) is open.
9. **Static table bounds**: exact row counts for target tables at
   `0x140001260`, `0x140001aa0`, `0x140001c00`, `0x140005e60` and the
   byte-table offsets around `0x14000a690` should be verified by xrefs/usage
   in WP7/WP5 (addresses and strides above are confirmed).
10. **Transfer mode**: protocol is identified as named events/mappings with
    `IOEvent_`/`IOCompleteEvent_`/`IO_MapFile_`; exact message/state machine
    (control page fields, ring semantics) not detailed here (WP2 can
    cross-check with `cls-lolz.dll` and x86 build).
