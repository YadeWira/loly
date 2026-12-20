# WP2 — x86 decoder and CLS wrapper (`cls-lolz.dll`)

Static analysis only (`r2`, `objdump`, `strings`, `python3 -I`); no REA MCP, no Wine/oracle,
no reference binary modified. Scratch files: `/mnt/IA_LAB/agentes/loly/work/wp2/`.

Files analysed (sha256 / size / timestamp):

| file | sha256 | size | PE |
|---|---|---|---|
| `unpack/cls-lolz_x86.exe` | `6ea07aa4…c091a9` | 312320 | PE32 i386 CUI, image base `0x400000`, linker 14.16, 2018-12-30 08:45:23 UTC |
| `unpack/cls-lolz_x64.exe` | `d92f7c60…f062ea29` | 343040 | PE32+ amd64 CUI, image base `0x140000000`, linker 14.16, 2018-12-30 08:45:04 UTC |
| `unpack/cls-lolz.dll` | `87df573a…b1154f061` | 16384 | PE32 i386 DLL GUI, image base `0x10000000`, linker 14.12, 2017-12-29 08:29:36 UTC |
| `unpack/CLS.ini` | `eac357e8…5d6255ce` | 284 | |
| `unpack/unpack.bat` | `730e9d7a…ff8b43a2a` | 74 | |
| `pack/arc.ini` | `5bec1834…64cab7cc` | 218 | |
| `pack/pack.bat` | `c91c17ee…d0a3e4f` | 165 | |

Commands used (reproducible):

```sh
rabin2 -I/-E/-i/-S/-e FILE
objdump -d -M intel FILE > disasm.asm
objdump -p FILE            # PE header/import/export/debug dirs
strings -a -t x -n 3 FILE
python3 -I - <<'EOF' ... EOF   # string/VA/table extraction, PE debug-dir parsing
r2 -q -c 'e anal.timeout=60; aaa; afl' FILE
r2 -q -c 'af @ ADDR; pdf @ ADDR' FILE
```

Confidence labels below: **[C]** confirmed directly from code/bytes, **[S]** strongly inferred
from call sites/constants, **[H]** hypothesis/open question.

---

## 1. `cls-lolz.dll` — CLS bridge

### 1.1 Identity and exports

- PE32 x86, 3 sections: `.text` RVA `0x1000` (VA `0x10001000`, file `0x400`, size `0x3600`,
  almost all code+literals+pointer tables), `.idata` RVA `0x5000`, `.reloc` RVA `0x6000`;
  `DYNAMIC_BASE | NX_COMPAT`, subsystem GUI. Fixed imports: 20 KERNEL32 + `USER32!MessageBoxA`.
- Export directory (RVA `0x4430`): one export, ordinal 1, name **`ClsMain`**, RVA **`0x16e0`**
  (VA `0x100016e0`, file `0xae0`). The export-table DLL name is **`cls-uni.dll`** (not the
  file name `cls-lolz.dll`). PDB (CodeView RSDS in debug dir, file `0x7f4`):
  `F:\DelphiProjects\!NEW\cls-universal\test\cls-uni.pdb`, GUID `b56997d9-170e-45cf-8e07-61dac28b896c`.
- `DllMain` at 0x100023a0 is just `mov eax,1; ret 0xc`. No `.data` section; all per-call
  state is on the stack (local frame `0x194` bytes = context).
- The public CLS API types are documented in the local DArc-Lab copy
  `/home/forum/git/DArc-Lab/DArc86/Compression/_CLS/cls.h` and match constants used here:
  `int __cdecl ClsMain(int op, CLS_CALLBACK callback, void* instance)`,
  `int callback(void* instance, int op, void* ptr, int n)`.
  **[C]** verified by disassembly (plain `ret`, caller/callee stack handling) and constants.

### 1.2 `ClsMain` op dispatch (`0x100016e0`..`0x10001943`)

- `arg1` (`[esp+0x19c]`) is `op`:
  - **op 1 (CLS_INIT) or 2 (CLS_DONE)** → return 0 immediately (0x100016f8). No callback
    queries are made; the DLL is stateless at init/done.
  - **op 3 (CLS_COMPRESS) or 4 (CLS_DECOMPRESS)** → call init/launch helper `0x10001950`
    with `ecx = ctx` (ClsMain stack frame), stack args `(ClsMain.arg2, ClsMain.arg3,
    (op==3)?1:0)`, then run protocol service loop `0x10002120(ctx)`, then cleanup, return
    the loop's result.
  - any other op incl. **5 (CLS_PREPARE_METHOD)** → return `0xfffffffe` = **-2**
    (`CLS_ERROR_NOT_IMPLEMENTED`) at 0x1000170a.
- `arg2` is used as **callback function pointer**; `arg3` as **callback `instance`**.
  Only callback opcodes the DLL uses are `0x1000` (`CLS_FULL_READ`) and `0x1800`
  (`CLS_FULL_WRITE`) **[C]** (calls at 0x10001551 and 0x1000216a, cf. cls.h).
- Return value on op 3/4: value supplied by worker in finish message (normally 0, -1 on
  error); -1 on launch/mapping errors (ctx+0x12c set to -1, service loop returns it).

### 1.3 Context layout (`ctx` = ClsMain local frame; used identically by init/loop/cleanup)

| off | contents |
|---:|---|
| +0x00 | `IOEvent_<base><NN>` handle |
| +0x04 | `IOCompleteEvent_<base><NN>` handle |
| +0x08 | `IO_MapFile_<base><NN>` file-mapping handle |
| +0x0c | `Global\Read_MapFile_<base><NN>` mapping handle |
| +0x10 | `Global\Write_MapFile_<base><NN>` mapping handle |
| +0x14 | view of 256-byte `IO_MapFile` |
| +0x18 | view of `Read_MapFile` |
| +0x1c | size of Read mapping |
| +0x20 | view of `Write_MapFile` |
| +0x24 | size of Write mapping |
| +0x28..+0x12b | 260-byte module-path buffer (after strip, holds DLL directory string) |
| +0x12c | init status: 0 ok, -1 error |
| +0x130 | watcher thread handle (routine `0x100015e0`) |
| +0x134 | watcher active flag |
| +0x138 | worker process handle (PROCESS_INFORMATION.hProcess) |
| +0x13c | worker primary-thread handle (hThread) |
| +0x140 | callback fn ptr (ClsMain arg2) |
| +0x144 | callback instance (ClsMain arg3) |
| +0x148 | callback-reader sub-object base (see below) |

Callback-reader sub-object at `ctx+0x148` (fields relative to it):
`+0x00` slot size (=`map[0]>>2`), `+0x08` ring index, `+0x0c..0x0f` 4 slot state bytes,
`+0x10..0x1c` 4 VirtualAlloc'd slot pointers, `+0x20` event A, `+0x24` event B,
`+0x28` reader thread handle, `+0x2c/+0x2d` flags, `+0x30` short-read result,
`+0x34` slot size, `+0x38` callback fn, `+0x3c` instance, `+0x40` stop flag,
`+0x44` error code. (`ctx+0x168/+0x16c/+0x170` handles in cleanup.)

### 1.4 Initialisation and worker launch (`0x10001950`..`0x10002111`)

Confirmed sequence (all calls through IAT):

1. Zero ctx; save args; `GetModuleHandleExA(6, 0x10001660, &hmod)` (FROM_ADDRESS|UNCHANGED_REFCOUNT)
   then `GetModuleFileNameA(hmod, buf, 260)` to get the **DLL path** (0x100019f1..0x10001a22).
   The address `0x10001660` is only used as a module anchor.
2. Backward scan of path (0x10001a41..0x10001a63, branches 0x100020f3/0x100020ff): every `.`
   is zeroed, first `\` or `/` is zeroed and `edi` is set to the basename after the last
   separator. Result: `ctx+0x28` = directory path, `edi` = DLL basename without extension
   (e.g. `cls-lolz`).
3. **Choose free event suffix**: build `IOEvent_<base><NN>` where `<base>` is the DLL
   basename and `NN` are two decimal digits. Probe `OpenEventA(0x1f0003, FALSE, name)` for
   NN = 00..99 (`0x10001a99..0x10001adb`); first NULL result (name not existing) is chosen.
   If an existing event opens, it is closed and the probe continues. (Loop stores the chosen
   two ASCII digits as a packed DWORD in `[esp+0xc]`.)
4. Create objects (0x10001aee..0x10001b98):
   - `CreateEventA(local SECURITY_ATTRIBUTES{nLength=0xc, lpSD=0, bInheritHandle=1}, FALSE, FALSE,
     "IOEvent_<base><NN>")` → ctx+0
   - `CreateEventA(same attrs, FALSE, FALSE, "IOCompleteEvent_<base><NN>")` → ctx+4
   - `CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, 0x100,
     "IO_MapFile_<base><NN>")` and `MapViewOfFile(handle, FILE_MAP_ALL_ACCESS=0xf001f, 0,0, 0x100)`
     → ctx+8 / ctx+0x14. (All three names are session-local, **no `Global\` prefix**;
     `CreateProcessA` uses `bInheritHandles=FALSE`, so the inheritable attrs are moot.)
   Error paths call `MessageBoxA(0, text, "CLS", MB_ICONERROR=0x10)`:
   `"Can't create i/o event!"`, `"Can't create i/o complete event!"`,
   `"Can't create i/o file mapping!"` (strings at 0x100012b8, 0x100012d0, 0x100012f4).
5. Architecture selection (0x10001c35..0x10001c5c): `IsWow64Process(GetCurrentProcess(), &flag)`;
   use pointer table at `0x10001000` = `{"_x86", "_x64"}` indexed by `flag` (0→`_x86`,
   non-zero→`_x64`). Thus the 32-bit DLL launches **`cls-lolz_x64.exe`** on 64-bit Windows
   (WoW64) and `cls-lolz_x86.exe` on native 32-bit.
6. Build command line into buffer:
   `"<DLL dir>\<DLL base><_x86|_x64>.exe" <e|d> - - -idx=<NN>`
   where `e` is used for op 3 (CLS_COMPRESS) and `d` for op 4 (CLS_DECOMPRESS)
   (`ctx+0x19c` pushes table `0x10001008 = {"d","e"}` indexed by `(op==3)`). The literal
   suffixes are at 0x10001314 (`" `), 0x10001318 (` - - -idx=`), with the 2-digit NN stored
   as a DWORD (two ASCII digits + two NULs).
   Note: this produces `argv = {exe, "e"|"d", "-", "-", "-idx=NN"}`.
7. `CreateProcessA(NULL, cmdline, NULL,NULL, FALSE, NORMAL_PRIORITY_CLASS(0x20), NULL,
   lpCurrentDirectory=ctx+0x28 (DLL directory), &STARTUPINFOA{cb=0x44,
   dwFlags=STARTF_USESHOWWINDOW(1), wShowWindow=SW_HIDE(0)}, &PROCESS_INFORMATION)`
   (STARTUPINFOA at esp+0x20, PI at esp+0x170; 0x10001baa..0x10001cca).
   On failure: MessageBox text `"Failed to start <DLL base><_x86|_x64>.exe"` (built from
   `"Failed to start "` 0x10001324 + base + arch + `".exe"`), caption `"CLS"`, then ctx+0x12c=-1.
8. Store hProcess/hThread in ctx+0x138/+0x13c; set ctx+0x134=1; wait for worker ready:
   `WaitForSingleObject(ctx+0 IOEvent, 30000ms=0x7530)` (0x10001d54). On `WAIT_TIMEOUT (0x102)`
   MessageBox `"Launched application does not respond!"` (0x10001338), ctx+0x12c=-1.
9. Read handshake from IO map (0x10001d90..0x10001daa): copies map[0] → local, map[4],
   map[8] (see layout below), then `SetEvent(ctx+4 IOCompleteEvent)`.
   Order after reading: `map[0]` = Bufsize, `map[4]` = ReadBufsize, `map[8]` = WriteBufsize
   **[C]** (worker writes in this order; DLL uses map[4] as Read mapping size, map[8] as
   Write mapping size in steps below).
10. Open worker-created mappings:
    - `OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, "Global\Read_MapFile_<base><NN>")` →
      ctx+0xc; `MapViewOfFile(..., map[4])` → ctx+0x18; ctx+0x1c = map[4].
    - same with `"Global\Write_MapFile_<base><NN>"`, map[8] → ctx+0x10/+0x20/+0x24.
    Failure MessageBoxes: `"Can't open read file mapping!"` (0x10001360),
    `"Can't open write file mapping!"` (0x10001380).
11. Create watcher thread `0x100015e0` (param ctx, inheritable SECURITY_ATTRIBUTES,
   stack 0) → ctx+0x130 (0x10001eb5..0x10001ecf).
12. Allocate 4 ring buffers: `slot_size = map[0] >> 2`; four
    `VirtualAlloc(NULL, slot_size, MEM_COMMIT|MEM_RESERVE(0x3000), PAGE_READWRITE(4))`
    into the sub-object (0x10001f34..0x10001f4c). Create two anonymous auto-reset events
    `CreateEventA(NULL,NULL,NULL,NULL)` at sub+0x20 / sub+0x24; slot state bytes at
    ctx+0x154..0x157 initialized `1,1,1,0`; ring index `ctx+0x150 = 3` (first rotation picks
    slot 0).
    Create callback-reader thread `0x10001520` with param `ctx+0x148` → sub+0x28
    (0x10001fa9..0x10001fb7). Store callback/instance into sub+0x38/+0x3c.
    (0x10001f2a stores index 3, states 1 in 0x154..0x157; 0x10001f00 clears flags.)
13. Return ctx to ClsMain; service loop `0x10002120` runs on the caller thread.

### 1.5 Threads in the DLL

- **Watcher thread `0x100015e0`** (param ctx, `ret 4`): if ctx+0x134 active, loop:
  `Sleep(100)`; `GetExitCodeProcess(ctx+0x138, &code)`; if call fails or `code != STILL_ACTIVE
  (0x103)`, then set map = ctx+0x14; `map[4] = -1; map[0] = 3; SetEvent(ctx+0 IOEvent)`;
  clear ctx+0x134; return. This unblocks ClsMain with synthetic finish result **-1** if the
  worker exits/crashes without finishing the handshake.
- **Callback-reader thread `0x10001520`** (param = `ctx+0x148` sub-object, `ret 4`):
  fills the 4-slot ring buffer by calling
  `callback(instance, CLS_FULL_READ=0x1000, slot_buffer, slot_size)` (push order:
  size, buffer, 0x1000, instance; caller cleans 16). If return == slot_size →
  slot state 2, SetEvent(event A); if shorter/negative → slot state 3, stores result in
  sub+0x30 / error in sub+0x44, sets flag/sub+0x40=1 and exits (signals event A);
  if all slots busy (no state 1), waits INFINITE on event B.
- **Service loop (ClsMain caller thread) `0x10002120`** (ecx=ctx, returns int):
  - if ctx+0x12c < 0 → return -1.
  - loop: `WaitForSingleObject(ctx+0 IOEvent, INFINITE)`; map=ctx+0x14; cmd=map[0]:
    - **cmd 1**: input read service. `[map+4]` = requested byte count N. Copies N bytes
      from ring slots into the `Read_MapFile` view (`ctx+0x18`) (rotating/freeing slots and
      waiting event A for slot state≥2; signalling event B to ask reader thread for more).
      Sets `map[8]` = copied bytes (or error/0 on EOF/short), `SetEvent(ctx+4 IOCompleteEvent)`,
      loops.
    - **cmd 2**: output service. Calls
      `callback(ctx+0x144, CLS_FULL_WRITE=0x1800, ctx+0x20 [Write_MapFile view], [map+4])`;
      `map[8] = return value`; `SetEvent(ctx+4)`; loops.
    - **cmd 3**: finish. `map[8] = 0`; `SetEvent(ctx+4)`; return `[map+4]` as ClsMain result.
    - any other cmd value: loops (wait next IOEvent).
- Cleanup in ClsMain: if ctx+0x134 active `TerminateThread(ctx+0x130, 0)`; close thread
  handles; close process/thread handles; `UnmapViewOfFile` three views; close mapping and
  event handles (`ctx+0x14c` etc. all cleared). Confirmed at 0x1000173c..0x10001943.

### 1.6 Shared-memory map protocol (confirmed)

All objects are pagefile-backed, cross-bitness, sizes 32-bit.

- `IO_MapFile` is 256 bytes; first three DWORDs:
  - **handshake (before command loop)**: `[0]=Bufsize` (total DLL ring buffer, worker clamps
    to `0x10000000` = 256 MiB), `[4]=transfer_ReadBufsize`, `[8]=transfer_WriteBufsize`.
    DLL splits `[0]` by 4 for the reader ring; opens Read mapping of `[4]` and Write mapping
    of `[8]`.
  - **after handshake**: `[0]=cmd`, `[4]=arg`, `[8]=result`.
- Synchronisation: worker→DLL **`IOEvent`** (auto-reset) signals request/result ready;
  DLL→worker **`IOCompleteEvent`** (auto-reset) signals completion/ack. Strict alternating
  request/response (single slot each), no mutex needed.
- `Read_MapFile` (`max map[4]` bytes): DLL writes compressed input, worker reads it.
- `Write_MapFile` (`max map[8]` bytes): worker writes decoded output, DLL callback drains it.
- Names (base = DLL basename = worker exe basename minus `_x86`/`_x64`):
  - session-local: `IOEvent_<base><NN>`, `IOCompleteEvent_<base><NN>`, `IO_MapFile_<base><NN>`
  - global: `Global\Read_MapFile_<base><NN>`, `Global\Write_MapFile_<base><NN>`
  `<NN>` = two decimal ASCII digits (`00`..`99` chosen by DLL; worker copies raw 2 chars from
  argv `-idx=NN`).

### 1.7 CLS.ini in the DLL?

**No. [C]** The DLL imports no `GetPrivateProfileStringA` and contains no CLS.ini key strings.
It only launches the worker; CLS.ini is read by the worker exe (section 2.4).

---

## 2. `cls-lolz_x86.exe` — x86 decoder

### 2.1 Identity / startup banner

- PE32 CUI, `.text` RVA `0x1000` (VA `0x401000`, size `0x4b400`), `.idata` RVA `0x4e000`;
  fixed base `0x400000` (no relocations); imports 96 KERNEL32 + USER32!MessageBoxA.
- `.text` layout:
  - `0x401000`..`0x40f4df`: mostly static data/tables and strings (model tables, Intel
    runtime strings, locale tables, etc.; naive linear disassembly produces many false
    functions/strings here);
  - `0x40f4e0`..`0x438e??`: lolz code plus small compiler helper routines;
  - `0x43a000`..`0x44c400`: MSVC/Intel CRT and startup (entrypoint `0x43d43b`).
- `main` wrapper `0x40f4e0` (sets MXCSR bit `0x8000`, calls body) → body **`0x40f530`**
  (`eax=argc`, `edx=argv`, returns int).
- The body always tries to print to `STD_ERROR_HANDLE` (-12) via `GetStdHandle` +
  `WriteConsoleA` (silently fails on redirected/non-console handles):
  - `"\nlolz"` at VA `0x402e00`
  - `" v22c4b [Dec 30 2018  16:45:17]\n\n"` at `0x402e06` (x64 has `16:44:57`)
  - `"available options: \n"` at `0x408e20`
  - `" transfer data options: -Bufsize, -transfer_ReadBufSize, -transfer_WriteBufSize\n"` at `0x404620`
  - `" for mtt1:  -MaxThreadsUsage, -MaxMemoryUsage\n"` at `0x408e35`
  - `" for ldmf1: -ldmfTempPath, -ldmfMaxMemoryUsage, -ldmfDeleteTmp\n\n"` at `0x404680`.
- The strings `"Usage: %s input_file output_file"` (0x409900) and
  `"Usage: %s segment_size input_file [-trace]"` (0x409924) are **not referenced by lolz
  code**; they are part of the linked Intel compiler runtime (alongside "Conversion from
  text file", "Dynamic profile", "StackWalk", "libirc", CPU feature messages). Do not use
  them as lolz CLI usage. **[C]** (no xrefs to 0x409900/0x409924 in code).

### 2.2 CLI argument parsing (`0x40f780`..`0x40f933`, clean disassembly)

- Arguments after argv[0] are processed pairwise, then a final leftover token; each token is
  inspected individually:
  - starts with `'-'`:
    - exactly `"-"` (length 1): marks state `ebx=2`, records previous pointer into
      stack slot `[esp+0x270]` and current `-` into `[esp+0x274]`/`esi`.
    - starts with `"-idx="` (`dword [tok+1] == 'idx='`, little-endian `0x3d786469`) and not
      state 1: reads `WORD [tok+5]` (two raw ASCII chars) into `[esp+0x294]` (CLS suffix).
    - any other `-...` token: ignored by this parser (handled later as options).
  - starts with `'/'` or `'\\'`: ignored by this parser (jump to next token).
  - otherwise (ordinary token): records previous `ecx` into `[esp+0x270]`, sets
    `ecx=tok`, `[esp+0x274]=tok`, `esi=tok`, state `ebx=1`.
- After parsing, `[esp+0x270]` is the input filename slot, `esi` the output filename slot;
  `ebx` decides mode:
  - `ebx==1` → **file mode**: `CreateFileA(input=[esp+0x270], GENERIC_READ=0x80000000,
    share=1, OPEN_EXISTING=3, FILE_FLAG_SEQUENTIAL_SCAN|FILE_ATTRIBUTE_NORMAL=0x08000080)`
    → handle stored `ctx+0x258`; `CreateFileA(output=esi, GENERIC_WRITE=0x40000000, share=1,
    CREATE_ALWAYS=2, FILE_ATTRIBUTE_NORMAL=0x80)` → `ctx+0x25c`. If either `INVALID_HANDLE_VALUE`
    → silent return -1.
  - `ebx==2` with non-zero parsed suffix → **CLS mapping mode**: call mapping setup
    `0x438390(ctx, suffix)`; if it returns non-zero → return -1. (File handles not opened.)
  - `ebx==2` with zero suffix, or missing input, or argc<=1 → silent return -1.
- Normal file CLI is therefore `cls-lolz_x86.exe <input_file> <output_file>` (order matches
  `arc.ini` `packcmd lolz_x64.exe {options} $$arcdatafile$$.tmp $$arcpackedfile$$.tmp`).
- Mapping-mode CLI emitted by the DLL is `cls-lolz_{x86,x64}.exe "e"|"d" - - -idx=NN`.
  Trace of the parser: after `e` (state1, file ptr=e), first `-` (state2, slot=e),
  second `-` overwrites slots to `-` (state2), then `-idx=NN` stores suffix. **The `e`/`d`
  mode character is discarded/never used by the x86 worker** — no comparisons against
  `'e'`/`'d'` found in custom code **[C for parser; S that it is vestigial]**. Possibly the
  decoder ignores the compress direction; op 3 (CLS_COMPRESS) may simply fail if used.
- `[esp+0x264]` stores final mode (1 file, 2 mapping); `[esp+0x140]` = finished flag later
  (mapping mode). `0x438390` also sets up worker context at main stack frame base
  (called `ctx` below) and `ctx+0x254` = mode.

### 2.3 Main flow (`0x40f530` → `0x40fcc0` → `0x438700`)

1. Banner/help printing; get own exe path via `GetModuleFileNameA(NULL, buf, 260)`
   (0x40f69a).
2. Backward scan (0x40f6bf..0x40f6e6, branches 0x40fc92/0x40fc9e/0x40fca8):
   zero every `.` and the last `\`/`/`; yields directory string at `buf` and basename pointer.
3. Derive names **[C]**:
   - `basename` without extension; then zero byte at `basename+strlen(basename)-4`, i.e.
     remove the last 4 characters (intended `_x86`/`_x64`) → mapping **base** (`cls-lolz`).
     Stored pointer at `ctx+0x13c` (`[esp+0x14c]`), used for mapping/event names and
     MessageBox caption.
   - section name = substring `basename[4 : strlen(basename)-4]`: pointer `separator+5`
     (4 chars into basename) copied (max 15 chars + NUL, 16-byte buffer at `ctx+0x140`
     = `[esp+0x150]`). For `cls-lolz_x86.exe` → `"lolz"`. Also zero at buffer offset 15.
   - path `<exe_dir>\CLS.ini` copied into 260-byte buffer `ctx+0x150` (via strcpy/strcat
     helpers 0x43a2d0/0x43a2f0).
4. Parsing mode (file/CLS) and optional mapping setup `0x438390` (section 2.6);
   else file handles.
5. Call worker main **`0x40fcc0(eax=&ctx)`** → decode; result saved in `ebx`.
6. Call finish helper **`0x438700(ctx, result)`** (mapping mode only; sends cmd3).
7. Cleanup: unmap views / close handles; return result as process exit code
   (`main` 0x40f530 returns ebx). Error paths set `ctx+0x12c=-1` and return -1.

### 2.4 CLS.ini reading and CLI option overrides

Path: `<exe dir>\CLS.ini` (ctx+0x150). `GetPrivateProfileStringA` is called with
`lpAppName = section name derived above` (`"lolz"`), `lpDefault = NULL`, nSize=0x104,
`lpFileName = ctx+0x150`. Key names are case-insensitive in the Win32 INI API.

Confirmed call sites and defaults:

| key / CLI option | parsed at | default string if key missing | numeric floor passed | use |
|---|---|---|---|---|
| `Bufsize` | helper 0x4359e0 call `0x4383b9` (args: key `0x409046`, qword `0x80000`, high `[0]`, default string `"1024k"` @0x40904e) | `"1024k"` | `0x80000` (512 KiB) | `map[0]`, total DLL ring buffer, capped `0x10000000` (256 MiB), split /4 by DLL |
| `transfer_ReadBufsize` | call `0x4383e7` (key `0x409054`, qword `0x10000`, default `"512k"` @0x409069) | `"512k"` | `0x10000` (64 KiB) | `map[4]`, size of `Global\Read_MapFile_...` |
| `transfer_WriteBufsize` | call `0x438410` (key `0x40906e`, qword `0x10000`, default `"1024k"` @0x40904e) | `"1024k"` | `0x10000` | `map[8]`, size of `Global\Write_MapFile_...` |
| `MaxThreadsUsage` | helper 0x4115a0 call `0x410157` (key `0x408ed6`, default `"75%"` @0x408e8c) | `"75%"` | — | mtt1 path: % of `GetSystemInfo` processor count, clamped 1..NCPU |
| `MaxMemoryUsage` | helper 0x4359e0 call `0x410182` (key `0x408ee6`, qword `0x2000000` = 32 MiB, default `"75%"`) | `"75%"` | `0x2000000` | mtt1 path: memory budget; main derives thread count and per-thread memory |
| `ldmfTempPath` | direct `GetPrivateProfileStringA` at `0x40fee9` (key `0x408e6c`) + CLI scan at `0x40fe9e`/`0x4112fc` | empty (len 0) | — | ldmf path prefix; if non-empty and not ending `\`/`/`, a `\` is appended (`0x40fef1..0x40ff14`) |
| `ldmfMaxMemoryUsage` | helper 0x4359e0 call `0x40ff36` (key `0x408e79`, qword `0x2000000`, default `"75%"`) | `"75%"` | `0x2000000` (32 MiB) | ldmf path: per-thread budget (converted to 8 MiB units, overhead subtracted, divided by threads; printed in KiB) |
| `ldmfDeleteTmp` | helper 0x411980 call `0x40ff8d` (key `0x408e90`) | **1 (true)** (missing key returns 1 at 0x4119e4) | — | ldmf: delete temp file on cleanup if true; shipped CLS.ini sets 0 |

- **[C]** Help text prints `-transfer_ReadBufSize` / `-transfer_WriteBufSize` (capital S),
  but the option parser's key-name strings are `transfer_ReadBufsize` /
  `transfer_WriteBufsize` (lowercase `s`) and CLI matching is byte-exact/case-sensitive
  (`0x435e24..`) → CLI override must use lowercase `s`; INI lookup is case-insensitive so
  the shipped `transfer_ReadBufSize=512k` works.
- **[C]** CLI option syntax: token starting `-` + exact key name, optionally followed by
  one or more `=` (matcher skips `=`), then value in same token:
  `-Bufsize=512k`, `-Bufsize512k`, `-MaxThreadsUsage=75%`, etc. A space-separated value
  is **not** accepted as an option value. Options are accepted anywhere in argv.
- **[C]** Units parser (both 0x4359e0 and 0x4115a0 percent helper, and 0x411980 bool):
  decimal integer, optional `k/K` (×1024), `m/M` (×1024²), `g/G` (×1024³), or `%`/`p`
  percentage (clamped ≤100; multiplied by a base: in 0x4359e0 memory base from
  `GlobalMemoryStatusEx` / fallback `GlobalMemoryStatus`, in 0x4115a0 processor count from
  `GetSystemInfo`), then clamped against the numeric floor argument. **[S]** memory base is
  `min(ullAvailPhys, ullAvailVirtual)` from the structures read in 0x435a7e/0x435abc
  (an approximation of available memory, not total); exact upper clamp not fully traced.
- Worker context offsets used later: `+0x254` mode, `+0x258` input file handle,
  `+0x25c` output file handle; mapping fields `+0x00` IOEvent, `+0x04` IOCompleteEvent,
  `+0x08` IO map handle, `+0x0c` Read handle, `+0x10` Write handle, `+0x14` IO map view,
  `+0x18` Read view, `+0x1c` Read size, `+0x20` Write view, `+0x24` Write size,
  `+0x13c` basename ptr, `+0x140` 16-byte section buffer, `+0x150` CLS.ini path buffer.

### 2.5 Worker mapping setup (`0x438390`..`0x4386f4`, `ret 4`)

Called from main with `ecx = ctx`, stack arg = suffix DWORD (2 raw chars). **[C]**:

1. Parse Bufsize → `var_104`; transfer_ReadBufsize → `esi`; transfer_WriteBufsize → `ebp`
   via helper `0x4359e0` (args on pre-allocated stack slots, callee `ret 0x10`; caller
   `add esp,-16` after each).
2. Build names by `strcpy`(0x43a2d0)+`strcat`(0x43a2f0) of `"IOEvent_"`/`"IOCompleteEvent_"`/
   `"IO_MapFile_"`/`"Global\Read_MapFile_"`/`"Global\Write_MapFile_"` + `[ctx+0x13c]` base
   + suffix DWORD (two ASCII chars). Open events with `OpenEventA(0x1f0003, FALSE, name)`
   (no `Global\` prefix), IO map with `OpenFileMappingA(0xf001f, FALSE, name)` then
   `MapViewOfFile(0xf001f, 0,0, 0x100)`.
   Errors (MessageBoxA caption = `[ctx+0x13c]` i.e. `cls-lolz`, type 0x10):
   `"Can't open i/o event!"` (0x40913d), `"Can't open i/o complete event!"` (0x40911e),
   `"Can't open i/o mapping!"` (0x409106).
3. Create `Global\Read_MapFile_...`:
   `CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE(4), 0, si, name)`,
   `MapViewOfFile(handle, 0xf001f, 0,0, si)`; store handle ctx+0x0c, view ctx+0x18, size
   ctx+0x1c. Failure → `"Can't create read mapping!"` (0x4090eb).
4. Create `Global\Write_MapFile_...` with size ebp → ctx+0x10/0x20/0x24; failure →
   `"Can't create write mapping!"` (0x4090cf).
5. Handshake write (0x4385f0..0x43860f):
   `map[0] = min(Bufsize, 0x10000000)`, `map[4] = si (Read)`, `map[8] = ebp (Write)`;
   `SetEvent(ctx+0 IOEvent)`; `WaitForSingleObject(ctx+4 IOCompleteEvent, INFINITE)`.
   Return 0. (DLL init waits IOEvent 30 s, reads sizes, acks IOCompleteEvent, opens both
   `Global\` mappings.)

### 2.6 Worker transfer protocol and I/O helpers

Protocol matches section 1.6; worker-side calls:
- **Read compressed input**: in worker main header read (`0x40fd13..0x40fd61`, 9 bytes) and
  in stream helpers `0x411d20` (`0x41207c..0x4120d5`, `0x41217a..0x4121d3`, and inlined
  copies in `0x40fcc0`):
  set `map[0]=1`, `map[4]=min(remaining, ReadBufsize or chunk)`, `SetEvent(ctx+0 IOEvent)`,
  `WaitForSingleObject(ctx+4, INFINITE)`, read `map[8]`; if `<=0` handle EOF/error
  (negative error; 0 treated EOF in helper, fail for header), else `memcpy` requested chunk
  from `ctx+0x18` (`Read_MapFile` view).
- **Write decoded output**: helper `0x411d20` branch at `0x411ee6`/`0x411f16..0x411f6a`
  (mapping mode): copies chunk (≤ `ctx+0x24` WriteBufsize) from decoded buffer into
  `ctx+0x20` Write view, sets `map[0]=2`, `map[4]=len`, `SetEvent(IOEvent)`,
  `WaitForSingleObject(IOCompleteEvent, INFINITE)`, reads `map[8]` (callback return; `<0`
  = error, otherwise advance by len). File mode uses `WriteFile(ctx+0x25c, ...)`.
  Helper `0x412310` has the same protocol in its alternate decode path (second inlined set
  of reads/writes).
- **Finish**: `0x438700(ctx, result)`: if `ctx+0x254 != 2` return; if byte `ctx+0x130`
  (finished flag; stored main `[esp+0x140]`) !=0 return; if map ptr `ctx+0x14` null return;
  `map[0]=3`, `map[4]=result`, `SetEvent(ctx+0 IOEvent)`, `WaitForSingleObject(ctx+4,
  INFINITE)`, set `ctx+0x130=1`, return. DLL replies map[8]=0 + SetEvent and returns
  `map[4]` as ClsMain result. A fallback copy of this handshake exists in main error paths
  (`0x40fb99`, `0x40fc25`; sends result 0).
- The two stream-helper functions:
  - `0x411d20` size 1516, and `0x412310` size 2128 — buffered read/write drivers that
    support both file mode (`ReadFile`/`WriteFile` on ctx+0x258/+0x25c) and mapping mode
    (cmd1/cmd2), with internal 2-slot/thread synchronization (`EnterCriticalSection`,
    `WaitForMultipleObjects`, `CreateThread`, `HeapAlloc/Free`). They are called from
    worker main at `0x410c1f` and `0x410c3c` depending on the decode branch flag
    `[var_d54h]`.

### 2.7 Decoder main `0x40fcc0` (size 6356; x64 0x140013da0)

- Reads the 9-byte stream header via file `ReadFile` (mode 1, `0x40fcd7`) or mapping cmd1
  (mode 2, `0x40fcfe..0x40fd61`), then unpacks header bitfields at `0x40fd63..0x40fe98`
  (all fields stored in local `var_*`; see WP1/WP3 for semantics).
- Branch flags after header:
  - flag `ebx` (set from `seta bl` at 0x40fe5d) non-zero → **mtt1 path** at
    `0x410143..0x411?`: parses `MaxThreadsUsage` (helper 0x4115a0), `MaxMemoryUsage`
    (helper 0x4359e0); computes thread count = max(1, min(percentHelperResult,
    memoryDerivedCap capped to 16)); prints to stderr (WriteConsoleA):
    `"mtt1 mode\n"`, `" threads = "`, `" memory per thread = "`, `"kb\n"`; spawns threads
    (strings at 0x408ef5/0x408eff/0x408f0e; code around 0x410325..0x411180).
  - flag `eax` non-zero → **ldmf option path** `0x40fe9e..0x410143`: parses
    `ldmfTempPath`/`ldmfMaxMemoryUsage`/`ldmfDeleteTmp`; prints `"ldmf mode\n temp path = "`,
    `"\n ldmf memory per thread = "`, numeric value, `"kb + tmp file "` etc. (strings
    0x408e9e, 0x408eb7, 0x408f49); computes per-thread budget in 8 MiB units:
    `u = ldmfMaxMemoryUsage >> 23`; subtracts `2*header_field` (`var_ac0h`), divides by
    `(threads_count+1)`, subtracts 4, clamps min 1 → then `<< 13` gives KiB (8 MiB units).
  - both zero → `0x4105b8` (normal/mtt0 path).
- Option scanning also uses `argc/argv` stored at `ctx+0x134/0x138`; both helper
  `0x4359e0` and direct ldmf scan compare options case-sensitively as described.
- Worker prints/errors: mapping errors caption = basename `cls-lolz`; LDML temp error
  caption `"lolz (ldmf)"`; all worker mapping errors use MessageBoxA type 0x10.

### 2.8 ldmf temp files and cleanup

- Temp file open routine at `0x422015..0x422059` (inside function `0x421ca0`, size 1647):
  calls `fopen_s(&FILE, filename, "w+b")` (helper `0x43faf1`; `"w+b"` @0x408f58). On error
  (return !=0): builds `MessageBoxA(0, "Can't create vm temp file!\n" + filename,
  "lolz (ldmf)", 0x10)` then executes `int3` at `0x422058` (crash/abort path).
- Temp filename constructed at `0x422a7d..0x422ad2` (inside function `0x422310`, size 2969):
  `strcpy(buf, ldmfTempPath)`; `strcat(buf, "temp_")` (0x408f84); `_itoa_s(value=[esi+4],
  buf, 16, 10)` (call `0x43fc0c`; `[esi+4]` is a decimal thread/instance number);
  `strcat(buf, ".ldmf")` (0x408f8a). So path = `<ldmfTempPath>temp_<decimal_id>.ldmf`
  (with appended `\` if ldmfTempPath lacked one; empty path → cwd relative name).
- Cleanup function `0x4355a0` (size 1086; x64 `0x14003c170`) frees many buffers, closes
  FILE* (`0x43ffb4`), and at `0x4356ee..0x4356fd`:
  `if (byte [ctx+0x750]) DeleteFileA(ctx+0x740)` — i.e. deletes the temp path only when
  the `ldmfDeleteTmp` flag is true; shipped CLS.ini `ldmfDeleteTmp=0` keeps temp files.
- Worker cleanup unmaps/closes mapping handles and events in main `0x40f9c6..0x40fa7e`.
- `fopen`/temp path failure does not return an error code; it message-boxes then traps.

### 2.9 Result / exit behaviour

- Worker process exit code = decoder result (0 success, -1 errors) from `0x40fcc0` returned
  by `main`; in mapping mode also sent as cmd3 arg → DLL ClsMain returns same int.
- File mode has no success message; failures return -1 silently (aside from banner/help
  printed to stderr at startup).
- Mapping setup failure returns -1; if worker crashes before finish, DLL watcher sends
  synthetic cmd3 (-1) and ClsMain returns -1.

---

## 3. x86 vs x64 decoder cross-check

### 3.1 PE / compiler / runtime markers

- Both exes: only 2 sections `.text` (contains code+literals+tables) and `.idata`, no
  `.rdata`/`.reloc`; relocations stripped, fixed image bases (`0x400000` / `0x140000000`);
  subsystem CUI; linker **14.16**; checksum 0. x86 DllCharacteristics `0x8100`
  (`NX_COMPAT|TERMINAL_SERVICE_AWARE`), x64 `0x8120` (adds `HIGH_ENTROPY_VA`).
- Build timestamps: x64 2018-12-30 08:45:04 UTC, x86 08:45:23 UTC. Banner strings:
  x86 `" v22c4b [Dec 30 2018  16:45:17]\n\n"` at `0x402e06`; x64 `" v22c4b [Dec 30 2018
  16:44:57]\n\n"` at `0x140002fa6`. (packer `lolz_x64.exe` banner is `16:44:58`.)
- Imports: x86 96 KERNEL32 + USER32, x64 98 KERNEL32 + USER32; both import the same
  Win32 API set used by codec/bridge (`CreateFileA/W`, `ReadFile`, `WriteFile`,
  `CreateFileMappingA`, `MapViewOfFile`, `OpenFileMappingA`, `OpenEventA`, `CreateEventA`,
  `CreateThread`, `WaitForMultipleObjects`, `SetThreadPriority`, `GetPrivateProfileStringA`,
  `GlobalMemoryStatus(Ex)`, `IsDebuggerPresent`, `MessageBoxA`, etc.).
  x86-only imports: `DecodePointer`, `RtlUnwind`; x64-only: `RtlCaptureContext`,
  `RtlLookupFunctionEntry`, `RtlUnwindEx`, `RtlVirtualUnwind` (SEH/CRT differences).
  `IsDebuggerPresent` is called only from CRT abort/debug paths (`0x43d8cd/0x441bb0` x86,
  `0x140043dfb/0x140047bc5` x64), not by lolz logic. **[C]**
- Compiler/runtime strings identical on both: Intel C++ runtime/libirc markers
  (`Intel(R) Pentium/P4/Core...`, `AVX`, `irc_msg.dll`, `Use of incompatible...`,
  `__INTEL_LIBIRC_DEBUG` **x86 only**, absent x64) and MSVC/UCRT markers (`ucrtbase.dll`,
  `msvcrt.dll`, `#__stdio_common_*`, `#__acrt_iob_func`, `FlsAlloc`, `UTF-16LE`, etc.).
  CPU feature message strings are at x86 `0x4086e4..0x40a4c0` and x64 `~0x14000d?`.
- String sets: 317 common custom strings; only selected x86-only string is
  `__INTEL_LIBIRC_DEBUG`; other extras are compiler/runtime noise. Exact same key strings
  and lengths for all CLS/CLS.ini/ldmf strings.
- Debug directories: unlike the **packer** `pack/lolz_x64.exe` (which carries PDB path
  `F:\DelphiProjects\!NEW\lolz\test\lolz_x64.pdb`), both unpack exes have **no CodeView
  RSDS/PDB entry**; their single debug-directory entry type `0x0d` (13) points to a
  linker section/COMDAT table (payload lists `.CRT$XCA`, `.data`, `.rdata`, `.xdata`,
  `.text$mn`, etc.). `cls-lolz.dll` has RSDS/PDB `cls-uni.pdb` as above. **[C]**
- Data/code layout: x86 `.text` `0x401000..0x40f4df` is static data/strings/tables
  (~58 KiB; linear disassembly misleads: r2 finds fake functions like 0x4098d3 inside
  data). x64 equivalent data region is `0x140001000..0x14001349f` (~74 KiB). Real code
  starts at `main` (`0x40f4e0` x86 / `0x1400134a0` x64); the laughably large x86 "function"
  reported by r2 at `0x4098d3` is string/data misparse, not codec code.

### 3.2 Function layout and high-value addresses (x86 ↔ x64)

Verified/anchored wrapper & protocol functions:

| role | x86 VA (size) | x64 VA (size) | evidence |
|---|---:|---:|---|
| `main` wrapper | `0x40f4e0` (68) | `0x1400134a0` (stub, jumps `0x1400134e0`) | banner xrefs 0x402e00 ↔ 0x140002fa0, 0x402e06 ↔ 0x140002fa6 |
| `main` body (argc/argv, banner, CLS.ini path, launch/mapping setup) | `0x40f530` (1921) | `0x1400134e0` (body of r2 `main`, total 2293 w/ stub) | string xrefs + identical arg/branch logic |
| worker decoder main / header + options + orchestration | `0x40fcc0` (6356) | `0x140013da0` (7845) | ldmf option xrefs 0x40fedd.. ↔ 0x140014008..; mtt1 xrefs 0x410148/0x41016d ↔ 0x1400143c5/0x1400143de |
| percent option helper (`MaxThreadsUsage`, GetSystemInfo) | `0x4115a0` (992) | `0x140015c50` (800) | calls 0x410157 ↔ 0x1400143d3 |
| bool option helper (`ldmfDeleteTmp`, default 1) | `0x411980` (920) | inlined in worker (0x1400140e4..) | x86 call 0x40ff8d; x64 direct INI parse |
| size/percent option parser (INI+CLI; `ret 0x10`) | `0x4359e0` (1173) | `0x14003c650` (886) | calls 0x4383b9/3e7/410, 0x40ff36, 0x410182 ↔ 0x14003f0ec/10b/12d, 0x140014070, 0x1400143f2; same GetPrivateProfileStringA/GlobalMemoryStatusEx/Status |
| stream I/O driver A (file/mapping, read/write) | `0x411d20` (1516) | `0x140015f70` (1846) | calls 0x410c1f ↔ 0x140014fd5 |
| stream I/O driver B (alternate decode path) | `0x412310` (2128) | `0x1400166b0` (2525) | calls 0x410c3c ↔ 0x140014ff7 |
| ldmf temp open (`fopen_s "w+b"`, "lolz (ldmf)") | `0x421ca0` (1647) | `0x1400283e0` (1618) | error string xref 0x422031 ↔ 0x140028751 |
| ldmf temp path/`temp_*.ldmf`/ldmf setup | `0x422310` (2969) | `0x140028a40` (3261) | string xrefs 0x422a8e/422ac3 ↔ 0x140029280/0x1400292c0 |
| cleanup (VirtualFree, fclose, `DeleteFileA` if flag) | `0x4355a0` (1086) | `0x14003c170` (1240) | DeleteFileA ref 0x4356fd ↔ 0x14003c2e6 |
| worker mapping setup (open events/IO map, create Global Read/Write maps, handshake) | `0x438390` (868) | `0x14003f0c0` (1024) | option string xrefs 0x4383a4.. ↔ 0x14003f0d5..; same hardcoded defaults/cap 0x10000000 |
| mapping finish (cmd3) | `0x438700` (75) | `0x14003f4c0` (87) | identical logic/ctx fields (x86 ctx+0x254/+0x14/+0x130 ↔ x64 +0x28c/+0x28/+0x15c) |
| memmove/memcpy runtime helper | `0x438ce0` (1131) | `0x14003f8d0` (409 scalar; AVX512 variant 0x14003f5d5) | same 64-byte scalar memcpy/memmove body |

Note x64 context offsets differ because pointer fields are 64-bit (e.g. IO map view at
ctx+0x28 vs x86 ctx+0x14, mode at ctx+0x28c vs +0x254, finished flag +0x15c vs +0x130);
semantics are the same.

High-value decoder-core function alignment (heuristic monotonic order+size alignment of
the ≥150-byte functions; ratios mostly 1.0-1.2; anchors above are verified, core semantics
belong to WP1; "?" = alignment affected by inlining/merging):

| x86 VA | size | x64 VA | size | notes |
|---|---:|---|---:|---|
| 0x412b60 | 802 | 0x140017090 | 896 | first codec core fn after I/O helpers |
| 0x412e90 | 1338 | 0x140017410 | 1426 | |
| 0x4133d0 | 1227 | 0x1400179b0 | 1251 | |
| 0x4138a0 | 1302 | 0x140017ea0 | 1453 | |
| 0x413dc0 | 1233 | 0x140018450 | 1416 | |
| 0x414410 | 1066 | 0x140018b90 | 1183 | |
| 0x414990 | 1281 | 0x1400191c0 | 1446 | |
| 0x414ea0 | 1209 | 0x140019770 | 1401 | |
| 0x415360 | 1045 | 0x140019cf0 | 1169 | |
| 0x415780 | 505 | — | | likely merged into 0x14001a190 (3102) with next |
| 0x415980 | 1060 | 0x14001adb0 | 1096 | |
| 0x415db0 | 958 | 0x14001b200 | 999 | |
| 0x416470 | 1615 | 0x14001b940 | 1734 | |
| 0x416ac0 | 1445 | 0x14001c010 | 1519 | |
| 0x417390 | 1620 | 0x14001c980 | 1721 | |
| 0x4179f0 | 1462 | 0x14001d040 | 1519 | |
| 0x418220 | 1251 | 0x14001d910 | 1363 | |
| 0x418710 | 1143 | 0x14001de70 | 1222 | |
| 0x419810 | 1193 | 0x14001f0b0 | 1263 | |
| 0x419cc0 | 1071 | 0x14001f5a0 | 1151 | |
| 0x41a0f0 | 1560 | 0x14001fa20 | 1579 | |
| 0x41a710 | 1461 | 0x140020050 | 1412 | |
| 0x41acd0 | 1844 | 0x1400205e0 | 1983 | |
| 0x41b410 | 942 | ? | | a 3.5 KB x64 fn at 0x140020da0 may absorb/split |
| 0x41b7c0 | 1309 | 0x140021b40 | 1388 | |
| 0x41bce0 | 1169 | 0x1400220b0 | 1243 | |
| 0x41c180 | 2272 | 0x140022590 | 2360 | |
| 0x41ca60 | 2136 | 0x140022ed0 | 1950 | |
| 0x41d2c0 | 2693 | 0x140023670 | 2965 | |
| 0x41e030 | 1210 | 0x140024520 | 1344 | |
| 0x41e4f0 | 1146 | 0x140024a60 | 1224 | |
| 0x41e970 | 2941 | 0x140024f30 | 3019 | |
| 0x41f4f0 | 2744 | 0x140025b00 | 2433 | |
| 0x420130 | 3468 | 0x140026620 | 3704 | |
| 0x420ec0 | 891 | 0x1400274a0 | 972 | |
| 0x421240 | 1370 | 0x140027870 | 1520 | |
| 0x4217a0 | 1272 | 0x140027e60 | 1395 | |
| 0x421ca0 | 1647 | 0x1400283e0 | 1618 | verified ldmf temp open |
| 0x422310 | 2969 | 0x140028a40 | 3261 | verified ldmf temp naming |
| 0x422eb0 | 7635 | 0x140029700 | 7129 | largest core block |
| 0x425730 | 3532 | 0x14002bde0 (4751) / 0x14002d170 (2843) | | ? x64 split/merge; 0x14002bde0 unpaired by DP |
| 0x426500 | 1128 | 0x14002dc90 | 1221 | |
| 0x426970 | 1128 | 0x14002e160 | 1221 | |
| 0x426de0 | 1154 | 0x14002e630 | 1144 | |
| 0x427270 | 637 | 0x14002eab0 | 610 | |
| 0x4274f0 | 3086 | 0x14002ed20 | 3099 | |
| 0x428100 | 2749 | 0x14002f940 | 2755 | |
| 0x428bc0 | 2762 | 0x140030410 | 2813 | |
| 0x429690 | 2018 | 0x140030f10 | 2086 | |
| 0x429f80 | 4259 | 0x14002bde0? / 0x1400319f0? | | ? alignment ambiguous; x64 4751 unpaired |
| 0x42b360 | 5048 | 0x1400319f0 | 5423 | |
| 0x42c910 | 1535 | 0x140033130 | 1600 | |
| 0x42d0d0 | 5301 | 0x140033990 | 5602 | |
| 0x42e940 | 1081 | 0x1400353a0 | 1152 | |
| 0x42fb20 | 856 | 0x140036730 | 972 | |
| 0x42fe80 | 1619 | 0x140036b00 | 1736 | |
| 0x4304e0 | 1375 | 0x1400371d0 | 1469 | |
| 0x430a40 | 6852 | 0x140037790 | 6310 | second large block |
| 0x433910 | 1389 | 0x14003a540 | 1469 | |
| 0x433e80 | 1142 | 0x14003ab00 | 1213 | |
| 0x434300 | 1023 | 0x14003afc0 | 1124 | |
| 0x434700 | 1031 | 0x14003b430 | 1124 | |
| 0x434b10 | 2700 | 0x14003b8a0 | 2242 | |
| 0x4355a0 | 1086 | 0x14003c170 | 1240 | verified cleanup |
| 0x4359e0 | 1173 | 0x14003c650 | 886 | verified option parser |
| 0x435e80 | 1238 | 0x14003c9d0 | 1288 | |
| 0x436360 | 972 | 0x14003cee0 | 1094 | |
| 0x436730 | 1943 | 0x14003d330 | 2079 | |
| 0x436ed0 | 2199 | 0x14003db50 | 2261 | |
| 0x437770 | 2360 | 0x14003e430 | 2425 | |
| 0x4380b0 | 734 | 0x14003edb0 | 771 | |
| 0x438390 | 868 | 0x14003f0c0 | 1024 | verified mapping setup |
| 0x438700 | 75 | 0x14003f4c0 | 87 | verified finish |

(Other small x64 functions `0x140026490/0x14002d070/0x1400399a0/…` and small x86
`0x4142a0/0x414840/0x415780/0x41b410/0x428100…` account for inlining/splitting; full
function lists in scratch `x86_afl.txt` and `x64_afl.txt`.)

---

## 4. `unpack.bat`, `CLS.ini`, `arc.ini` semantics and practical constraints

### 4.1 Observed config files

- `unpack.bat` (CRLF):
  `@ECHO OFF` / `PATH ;` / blank / `unarc.exe x -o+ -w.\ -dp_TEST test.arc` / `PAUSE` / `EXIT`.
  FreeArc unarc extracts `test.arc` with overwrite (`-o+`), working/temp dir `.\` (`-w.\`),
  output directory `_TEST` (`-dp_TEST`); `_TEST` exists empty in the reference tree.
- `pack.bat`: sets `options=-r --dirs -s; -ep1 -di=acmwfdte# -i1 -lc- -w.\` and runs
  `arc.exe a %options% -m=lolz:mtt0:mt3:d64m "test.arc" "data\*"`.
- `arc.ini`:
  - `[External compressor:lolz]` `header=0` (raw stream, no FreeArc header; matches observed
    stream starting immediately with custom header), `packcmd = lolz_x64.exe {options}
    $$arcdatafile$$.tmp $$arcpackedfile$$.tmp`.
  - `[External compressor:srep]` `header=0`, `packcmd = srep {options} - $$arcpackedfile$$.tmp <stdin>`
    (not part of lolz; separate compressor sharing the same `CLS.ini` global file).
- `CLS.ini`:
  - `[Srep]` section (`Bufsize=24m`, transfer buffers 512k, `Memory=80%-512m`, `TempPath=.\`)
    belongs to srep, ignored by lolz worker (section name derived as `lolz`).
  - `[lolz]` values: `Bufsize=512k`, `transfer_ReadBufSize=512k`,
    `transfer_WriteBufSize=512k`, `MaxThreadsUsage=75%`, `MaxMemoryUsage=75%`,
    `ldmfTempPath=.\`, `ldmfMaxMemoryUsage=32m`, `ldmfDeleteTmp=0`.
  - With these values mapping handshake is `map[0]=map[4]=map[8]=0x80000` (512 KiB);
    DLL ring slot = 128 KiB × 4 slots; Read/Write mappings 512 KiB each.
- `unpack.bat` uses FreeArc's `cls-<method>.dll` convention: `unarc.exe` loads the CLS
  wrapper DLL; the DLL launches `cls-lolz_x86.exe`/`cls-lolz_x64.exe` in the same directory
  and puts that directory as the worker's current directory. This also explains the rigid
  naming convention in the code (below).

### 4.2 Naming constraints (confirmed from string derivation)

- DLL derives base from its own filename without extension (`cls-lolz`); it launches
  `<dir>\<base>_x86.exe` on non-WoW64 or `<dir>\<base>_x64.exe` under WoW64. Worker path
  must be in the DLL's directory.
- Worker derives its own base by taking its filename without extension and zeroing the
  last 4 characters (`_x86`/`_x64`) → must match DLL base. It also derives the INI section
  name as `basename[4:]` (from character offset 4 up to the truncated base), so the
  `cls-<method>_<arch>.exe` naming with `cls-` (4 chars) and method `lolz` is required to
  find `[lolz]`. Renaming DLL/exes in a non-matching way silently loses CLS.ini settings
  (falls back to defaults) or causes event/mapping name mismatches (worker MessageBox
  errors).
- Map/event names use `<base><NN>`; `NN` is chosen by probing `IOEvent` names 00..99, so
  concurrent ClsMain calls get different suffixes; `Global\` prefix is used only for
  Read/Write mappings (events and IO map are session-local).

### 4.3 Practical protocol constraints / gotchas

1. **Objects**: worker creates `Global\Read_MapFile_...` and `Global\Write_MapFile_...`
   after opening DLL's events/IO map; DLL cannot proceed until worker writes handshake
   sizes and signals `IOEvent`. DLL waits max **30,000 ms** → otherwise MessageBox
   `"Launched application does not respond!"` and returns -1.
2. **Ordering**: strict ping-pong on `IOEvent`/`IOCompleteEvent`: DLL init waits IOEvent,
   reads map[0]/map[4]/map[8] = (Bufsize, ReadBufsize, WriteBufsize), acks IOCompleteEvent.
   After that worker sends cmd1 (read input), cmd2 (write output), cmd3 (finish), each
   followed by wait on IOCompleteEvent; DLL sets map[8] then acks. No other synchronization.
3. **Sizes**: worker caps `Bufsize` handshake at 256 MiB (`0x10000000`); DLL divides it
   into four equal slots (`Bufsize/4`); Read/Write mapping sizes are exact transfer buffer
   sizes; worker requests input chunks ≤ ReadBufsize and writes output chunks ≤
   WriteBufsize (both 32-bit).
4. **Input/output callback**: DLL uses only `CLS_FULL_READ` (0x1000) via callback reader
   thread into 4-slot ring buffer, and `CLS_FULL_WRITE` (0x1800) directly on worker cmd2
   with the `Write_MapFile` view. Callback return conventions: read: `>0` bytes (0 EOF,
   `<0` error); write: `<0` error; full-read expected to fill slot or returns shorter at
   EOF.
5. **Error strings/captions**: DLL caption `"CLS"`; worker mapping caption `"cls-lolz"`
   (derived basename); ldmf temp caption `"lolz (ldmf)"`; exact texts listed above.
   Worker mapping errors use `"Can't open ..."`/`"Can't create ..."`; DLL uses
   `"Can't create i/o ..."`/`"Can't open ... file mapping!"` as appropriate.
6. **CLS.ini**: must be beside the worker exe (`<exe dir>\CLS.ini`); section `lolz`;
   missing keys fall back to hardcoded strings/floors listed in 2.4; INI API is
   case-insensitive; CLI option names are case-sensitive and require `=` attached
   (note help typo capital `S` in `transfer_ReadBufSize` vs accepted lowercase `s`).
7. **CLI mode vs mapping mode**: worker runs mapping mode only if `-idx=NN` parsed with
   state `ebx=2` (triggered by a literal `"-"` placeholder token) and suffix non-zero.
   Normal CLI (`input output`) uses CreateFileA/ ReadFile/WriteFile; mapping mode doesn't
   touch files. DLL's emitted `e`/`d` arg is not used by the decoder.
8. **Threads**: mtt1 path creates worker decode threads according to
   MaxThreadsUsage (percent of CPU count, 1..NCPU) and MaxMemoryUsage (memory-derived cap,
   absolute cap 16); ldmf path additionally creates temp files
   `<ldmfTempPath>temp_<id>.ldmf` opened with CRT `"w+b"` (C library, not Win32
   `CreateFile`); if temp open fails MessageBox+`int3`; cleanup closes and deletes iff
   `ldmfDeleteTmp` true (default true when key missing; shipped config false keeps files).
9. **Exit/diagnostics**: decoder exes print banner/help to stderr via `WriteConsoleA`
   only (so redirected stderr typically shows nothing); in mtt1/ldmf modes additional
   status lines go the same route. File mode failure returns -1 silently; mapping mode
   error paths show MessageBoxes or rely on DLL watcher synthetic cmd3 -1. The
   `"Usage: %s input_file output_file"` string is Intel runtime, not lolz.
10. **Bitness**: DLL is 32-bit only; on 64-bit Windows it runs as WoW64 and launches the
    x64 worker via `IsWow64Process`; on 32-bit Windows launches x86 worker. Protocol
    structures are 32-bit DWORDs and pagefile-backed named mappings, so both directions
    interoperate. `Global\` named mappings may require `SeCreateGlobalPrivilege` on real
    Windows (normal non-elevated users?) — **[H]** not tested here; Wine behavior is a
    WP3 oracle item.
11. **DLL version independence**: `cls-lolz.dll` built 2017 has internal export name
    `cls-uni.dll`/PDB `cls-uni.pdb` and same hash as v21a7 `cls-lollypop2.dll`; it is a
    generic bridge with no version string, so it should work with any worker implementing
    the same names/protocol. **[S]**

### 4.4 Confirmed vs hypothesised / open questions

- **[C]** `ClsMain` op values/returns, callback signature and constants (matches local
  `cls.h`); launch/event/mapping names; handshake sizes; map header layout & cmd1/2/3;
  watcher thread; ring buffer slot size; all exact error strings and captions; CLS.ini
  key names/defaults/floors; x86 arg parser and CLI modes; ldmf temp filename/error/cleanup;
  PE metadata/imports/no-PDB in decoders; function mappings marked verified above.
- **[S]** memory percentage base = min(avail physical, avail virtual); size parser floor
  clamp semantics; ldmf temp `<decimal_id>` is thread/instance index from `[esi+4]`;
  `e`/`d` argv is vestigial because worker decoder ignores it; x86/x64 codec-core
  alignment pairs from monotonic size/order heuristic (anchors verified).
- **[H] / open:** 
  - whether the x86/x64 decoder exe has any encode path triggered by `e`/argv (no evidence
    in strings/code; likely no);
  - exact codec-core semantic roles for the non-anchored functions (`0x412b60`.. etc) —
    WP1's x64 map should own this; use size/order table above to cross-match;
  - exact arithmetic/upper-bound in `0x4359e0`/`0x4115a0`/`0x411980` percent computation
    beyond observed formula (code is in scratch `x86_4359e0_r2.txt` / `x86_4115a0.asm`);
  - `SeCreateGlobalPrivilege`/Wine behavior and actual 32/64 worker choice under the
    oracle/Wine prefix (WP3);
  - whether DLL's watcher/cleanup has race with worker exit; code closes handles but
    does not WaitForSingleObject(worker process) on normal path (relies on cmd3).

---

## Appendix: key evidence file/offset/VA summary

### DLL strings (VA = file offset + 0x10000c00)

```
0x10001244 IOEvent_              0x1000124d IOCompleteEvent_
0x1000125e IO_MapFile_            0x1000126a .exe        0x1000126f CLS
0x10001273 Global\               0x1000127b Read_MapFile_ 0x10001289 Write_MapFile_
0x100012a0 _x86                  0x100012a8 _x64        0x100012b0 d   0x100012b4 e
0x100012b8 Can't create i/o event!
0x100012d0 Can't create i/o complete event!
0x100012f4 Can't create i/o file mapping!
0x10001314 "\" "                 0x10001318 " - - -idx="  0x10001324 Failed to start 
0x10001338 Launched application does not respond!
0x10001360 Can't open read file mapping!
0x10001380 Can't open write file mapping!
```

### x86 key VAs (VA = file offset + 0x400c00)

```
0x402e00 "\nlolz"
0x402e06 " v22c4b [Dec 30 2018  16:45:17]\n\n"
0x408e20 available options:       0x408e35 for mtt1...
0x404620 transfer data options... 0x404680 for ldmf1...
0x408e64 CLS.ini
0x408e6c ldmfTempPath  0x408e79 ldmfMaxMemoryUsage  0x408e90 ldmfDeleteTmp
0x408e8c 75%           0x408e9e ldmf mode\n temp path =   0x408eb7 \n ldmf memory per thread = 
0x408ed6 MaxThreadsUsage 0x408ee6 MaxMemoryUsage 0x408ef5 mtt1 mode
0x408f25 thread  0x408f31 ldmf mem usage =  0x408f43 kb +  0x408f49 kb + tmp file 
0x408f58 w+b  0x408f5c Can't create vm temp file!\n  0x408f78 lolz (ldmf)
0x408f84 temp_ 0x408f8a .ldmf
0x409046 Bufsize 0x40904e 1024k 0x409054 transfer_ReadBufsize 0x409069 512k
0x40906e transfer_WriteBufsize 0x409084 IOEvent_ 0x40908d IOCompleteEvent_
0x40909e IO_MapFile_ 0x4090aa Global\ 0x4090b2 Read_MapFile_ 0x4090c0 Write_MapFile_
0x4090cf Can't create write mapping! 0x4090eb Can't create read mapping!
0x409106 Can't open i/o mapping! 0x40911e Can't open i/o complete event!
0x40913d Can't open i/o event!
```

### x64 key VAs (VA = file offset + 0x140000c00; selected)

```
0x140002fa0 "\nlolz"
0x140002fa6 " v22c4b [Dec 30 2018  16:44:57]\n\n"
0x140005da0 transfer data options... 0x140005e00 for ldmf1...
0x14000a520 available options:       0x14000a535 for mtt1...
0x14000a564 CLS.ini
0x14000a56c ldmfTempPath 0x14000a579 ldmfMaxMemoryUsage 0x14000a590 ldmfDeleteTmp
0x14000a746 Bufsize       0x14000a754 transfer_ReadBufsize 0x14000a76e transfer_WriteBufsize
0x14000a784 IOEvent_      0x14000a78d IOCompleteEvent_  0x14000a79e IO_MapFile_
0x14000a7b2 Read_MapFile_ 0x14000a7c0 Write_MapFile_   0x14000a7cf Can't create write mapping!
0x14000a7eb Can't create read mapping! 0x14000a806 Can't open i/o mapping!
0x14000a65c Can't create vm temp file! 0x14000a678 lolz (ldmf)
0x14000a684 temp_         0x14000a68a .ldmf
```

(All x86/x64 code-address and size pairs above were produced/checked with r2 `afl` and
`objdump`; see scratch `x86_afl.txt`, `x64_afl.txt`, `dll_disasm.asm`,
`x86_disasm.asm`, `x64_disasm.asm`, `x86_4359e0_r2.txt`.)
