# lolz v22c4b — ldmf blob and stream/block/thread framing (WP8)

Scope: recovery of (1) the outer container framing after the 9-byte settings block
(per-thread headers, `mtt0`/`mtt1`, block/thread schedulers, worker synchronisation) and
(2) the **ldmf** long-distance-match-finder format (per-thread blob, its bit/field grammar,
state tables, match representation and the 8 MiB virtual-memory backing store), for the
decoder `cls-lolz_x64.exe` and, where available, the encoder `lolz_x64.exe`.

Confidence tags: **[C]** confirmed (from code and/or reproduced on samples), **[H]**
strongly supported hypothesis, **[O]** open.

Primary evidence:
- Offline Ghidra pseudocode of `cls-lolz_x64.exe`:
  `/mnt/IA_LAB/agentes/loly/work/pseudo_x64/functions/0x<VA>.c`.
- Offline Ghidra pseudocode of `lolz_x64.exe`:
  `/mnt/IA_LAB/agentes/loly/work/pseudo_pack/functions/0x<VA>.c`.
- Raw disassembly `objdump -d` of the reference binaries for spot checks (used to fix
  three misreadings of pseudocode: brace scopes in `0x14002eab0`, target-table row
  indexing, and raw-bit rANS state handling).
- WP3 samples `/mnt/IA_LAB/agentes/loly/work/wp3/samples/*.lolz`.
- WP8 verification prototype:
  - `/mnt/IA_LAB/agentes/loly/work/wp8/parse_container2.py` — container/header parser.
  - `/mnt/IA_LAB/agentes/loly/work/wp8/ldmf_emu2.py` — offline Python emulator of
    `0x14003d330` model init, `0x14002dc90/2e160/2eab0/2e630` field decoders and the
    `0x14002d170` descriptor state machine.
  - `/mnt/IA_LAB/agentes/loly/work/wp8/parse_ldmf_blob.py` — end-to-end blob parser.
  The emulator consumes **every byte** of **all 22 ldmf blobs** in the WP3 sample set and
  produces consistent uncompressed sizes / match coverage (table in §2.9).

This report supersedes/corrects a few points in WP3's `stream-format.md`:
- the 6-byte common header is **`u16 A` + `u32 V`**, not `u8 A, u8 B, u32 V` (`B` is the
  high byte of a 16-bit little-endian value `A`, which is a 64 KiB buffer-size code);
- the mtt0 data records are **round-major/thread-minor** (round-robin interleaving),
  not stream-major (§1.4);
- the ldmf blob is not only a size descriptor: it is an adaptive-rANS-coded descriptor
  stream with a complete state machine (§2).

---

## 1. Stream / block / thread framing after the 9-byte settings block

### 1.1 `mtt0` (default) layout **[C]**

`w0[31]` (header bit 31, byte 3 bit 7) selects mode 0 (`0`) or mode 1 (`1`). For
`mtt0`, the decoder orchestrator `FUN_140013da0` (`0x140013da0`) and encoder main
`FUN_140001000` (`0x140001000`, post-header writes at lines 181–190 and 786–808) agree
on the exact order:

```
offset 0
  u8[9]   settings block (bitfield, see WP4 §3.1 and decoder-map §2.3)
  for t = 0 .. S-1:                 S = threads = ((w1 >> 20) & 0xf) + 1   [decoder]
    if (byte8 & 1):                 ldmf flag
      u32  N_t                       ldmf blob length for stream/thread t
      u8[N_t] blob_t                 ldmf descriptor stream (starts with 32-bit rANS state)
    u16  A_t                         data-record buffer size units (bytes = A_t << 16)
    u32  V_t                         H-stream length
    u8[V_t] H_t                      chunk-header rANS stream
  # data records, round-major / thread-minor:
  for round r = 0 .. R-1:
    for t = 0 .. S-1:
      if stream t has a block in round r:
        u32  L_{r,t}
        u8[L_{r,t}] data_{r,t}
  u32 0                              terminator (globally one)
  [any trailing bytes are never read]
```

Decoder reads (`0x140013da0`, lines 657–984):
- 9 bytes → `local_12c` (u32 w0), `local_128` (u32 w1), `local_124[0]` (byte 8).
  Bit extraction follows decoder-map §2.3 exactly (fields from `w0`, `w1`, `b8`; see §1.3).
- Per thread `uVar7 = t*0xf0`:
  - if `ldmf` (byte 8 bit 0 = 1): `ReadFile` 4 bytes → `N`; if `N != 0`
    `VirtualAlloc(N)` and `ReadFile(N)` into it. Stored at per-thread ctx `T+0xb8`
    (pointer, `auStack_11a8`) and length `T+0xcc` (`auStack_1194`).
  - if `ldmf` (or not): `ReadFile` 6 bytes into `local_6c`:
    - `local_6c` (u16) = **A**; `uStack_6a` (u16 low of V) + `uStack_68` (u16 high) =
      **V = (uStack_68<<16)|uStack_6a**.
    - `unaff_R13 = (u64)A << 16` — the per-thread slot buffer size.
    - if `V != 0`: `HeapAlloc(V)` and `ReadFile(V)` → H; stored at `T+0xa0`
      (`auStack_11c0`), length `T+0xb4` (`auStack_11a8 + uVar7 - 4`).
    - (If `ldmf==0`, the 6-byte header follows the 9-byte settings directly. Verified
      e.g. `z64_ldmf0.lolz`: `4448286e1f20000000` + `01 00 07 00 00 00` + H7 +
      `[L=6,data]` + terminator.)
- Thread context allocation (`0x140013da0` lines 937–984):
  - `T` is 0xf0 bytes: `T+0x00 = &shared_context` (critical section + options),
    `T+0x08 = thread index`, `T+0x0c = thread count`, `T+0x10 = state` (filled by worker
    through `0x14003b8a0`), `T+0x18 = current slot pointer`, `T+0x20` status,
    `T+0x24` next sequence, `T+0x28` result/error, `T+0x30` job event, `T+0x38` done
    event, `T+0x40` slot0, `T+0x70` slot1, `T+0xa0` H ptr, `T+0xb4` V, `T+0xb8` blob ptr,
    `T+0xcc` N.
  - Each thread gets **two** slot descriptors (stride 0x30) in `mtt0`:
    ```
    slot +0x00 u32 state (0 free, 1 busy, 2 done)
    slot +0x04 u32 sequence/block index
    slot +0x08 u32 final ring position written by worker
    slot +0x0c u32 final output length written by worker
    slot +0x10 u32 block target size = 2 MiB * (byte7 + 1)
    slot +0x14 u32 unused
    slot +0x18 ptr buffer = VirtualAlloc(A << 16)   (data-record buffer)
    slot +0x20 u64 consumed bytes inside the data record (worker advances)
    slot +0x28 u64 capacity = A << 16
    ```
  - The block target size is computed once from header byte 7:
    `block_size = byte7 * 0x200000 + 0x200000` (`0x140013da0` line 671
    `local_148 = local_30c * 0x200000 + 0x200000`), where `byte7` is the full 8-bit
    `w1>>24`, passed to thread state `state+0xc44` in `0x14003b8a0` and mirrored into
    `slot+0x10`.
  - For `mtt0`, `FUN_140013da0` passes the 2-slot buffers to worker `FUN_140028a40`
    (`CreateThread(..., FUN_140028a40, T, ...)` with `SetThreadPriority(-1)`).

Encoder post-header (`0x140001000` lines 786–808):
- `bVar38 = (bStack_330 == 0)` = `mtt0`; if `mtt0`:
  - for each thread `t`:
    1. if ldmf flag (`bStack_344 != 0`): write u32 `N_t` and `N_t` bytes from
       `thread+0x1c8` / `thread+0x1c0` (filled by finalizer `0x1400675c0`);
    2. write u16 `A_t = (thread_max_compressed_block_len + 0xffff) >> 16`
       (max over all block data-record lengths for this thread; tracked in `auStack_108[t]`);
    3. write u32 `V_t` and `V_t` bytes from `thread+0x1b0` / `thread+0x1a8` (H stream).
- The data records themselves (`u32 L`, bytes, terminator) were staged into
  `output_name + ".tmp"` by main's dispatch loop (lines 340–416) and copied verbatim
  after these post-header writes (`0x140001000` lines ~880–928).
- `A_t` is thus a **per-thread, 64 KiB-rounded upper bound on the data-record length**
  (minimum 1 for any non-empty record). The decoder trusts it for `VirtualAlloc(A<<16)`
  without checking `L <= A<<16`.

### 1.2 `mtt1` independent-block layout **[C]**

Header bit 31 = 1. **ldmf is forced off** in mtt1 streams (byte8 bit0 = 0 in all observed
mtt1 samples; the decoder's mtt1 worker path has no ldmf init at all — see §1.3/§2.1;
the packer validation/header setup clears/omits ldmf). Layout:

```
u8[9] settings                       (with bit31=1, bit0 of byte8=0)
u16   A                              global ceil(max compressed block record / 65536)
for each block i (round-major/thread-minor, see §1.4):
    u32 V_i
    u8[V_i] H_i                      inline block chunk-header stream
    u32 L_i
    u8[L_i] data_i                   compressed payload record
u32 0                                terminator (occupies the position of the next V)
```

Evidence:
- Encoder main lines 785–792: if `bStack_330 != 0` (mtt1) writes a single u16
  `uStock_1ec = (auStack_108 + 0xffff) >> 16` before the per-thread loop, and skips
  per-thread blob/A/V/H.
- Encoder staging loop lines 391–405 (mtt1 branch): per block writes
  `u32 *(uStack_2528+...)` (V/H length at thread+0x1b0), then `V` bytes from
  thread+0x1a8, then `u32` compressed length at thread+0x10, then that many bytes from
  thread+8.
- Decoder scheduler `FUN_1400166b0` (`0x1400166b0`) lines 76–161 read u32 V, grow the
  thread's H buffer (`T+0xb4` capacity, `T+0xa0` pointer, HeapReAlloc rounded to 4 KiB)
  and read V bytes; lines 218–277 read u32 L and L bytes into slot buffer `slot+0x18`.
  A u32 `0` at the block-header position is the terminator (line 135 `local_84 == 0`).
- Decoder orchestrator mtt1 branch (`0x140013da0` lines 207–289):
  - reads the 2 extra bytes (`local_120`) right after settings;
  - reads `MaxThreadsUsage` (argv/INI, default `75%` string at `0x14000a58c`) and
    `MaxMemoryUsage` (default `0x2000000` = 32 MiB);
  - **recomputes** `threads` (overwriting header byte6 nibble `local_30f`; `max 16`,
    `min 1`):
    ```
    buf    = (u16 at offset 9) * 0x10000              # global A << 16
    model  = dict_units*0x1000000 + 0x599e44
             + (ldmf? 0x128a14 : 0)                  # never with mtt1 in valid streams
             + (c34? (rd*0x800+0x800)*4 : 0)
             + (c35 < 3 ? 0x1b96c0 : 0)
             + (c35==1||3 ? 0x992200 : c35==2||4 ? 0x3420000 : 0)
             + (c34? 0x9c4c2 : 0)
    mem_threads = MaxMemoryUsage / (buf + model)
    n = min(16, mem_threads, MaxThreadsUsage_result) ; if n < 1 -> 1
    local_30f = n - 1
    ```
    (lines 256–289). Prints `"mtt1 mode threads = ... kb memory per thread = ..."`.
  - Each thread gets **one** slot (loop breaks after first slot when `uVar28 != 0`,
    line 975), buffer `VirtualAlloc(A<<16)`; H buffer is only `HeapAlloc(0x1000)` at
    start and grows in scheduler.
- `mtt1` also changes block size: validation `FUN_140002c30` (`0x140002c30` lines 64–88)
  sets `v = min(0x20000000, max(dict_units<<24, (mtb_code+1)<<21) & 0xff000000)` and
  writes `dict_units = v>>24`, `mtb_code = (v>>21)-1`; i.e. block size = dictionary
  size rounded down to 16 MiB, capped at 512 MiB. For sample `z21m_mtt1_mt1.lolz`
  (`444828ee1f20000700`): dict=1 unit (16 MiB), byte7=7 => block 16 MiB; `mt=1`.

### 1.3 Header field effects on framing **[C]**

Decoder extraction from the 9-byte header (decoder-map §2.3; verified against pseudocode
lines 186–206):
- `mt` = `((w1 >> 20) & 0xf) + 1` (byte6 high nibble + 1) — used for mtt0 thread count.
- `mtt` = `w0[31]` (byte3 bit7) — selects scheduler/mode and worker branch.
- `dict_units` = `(w1 >> 13) & 0x7f` (bits 45–51) — dictionary ring = `dict_units << 24`
  bytes (16 MiB units). State field `0xc20`.
- `rd` = `w1 & 0x80?` actually `local_328 = w1 & 0xff` = `rd` code (header bits 0–7,
  default 0x1f → state `c28 = rd*0x800 + 0x800 = 0x10000`).
- `byte7` (`w1 >> 24`, bits 56–63 as an **8-bit** field; WP3 saw values 0..7 in samples)
  → `state+0xc44 = byte7*0x200000 + 0x200000` = block target size.
  Validation in the encoder `FUN_14000230` clamps it as described in WP4 §1.6:
  `cap = ceil(S_eff/2MiB)-1` where `S_eff = S/mt` for mtt0, `S` for mtt1; for mtt0
  also `min(code, 4*dict_units-1)` (block size ≤ dict/2). For mtt1 the combined clamp
  above applies.
- `byte8 = ldmf | (gm << 1)` (decoder: `local_324 = byte8 & 1`,
  `local_318 = (byte8 >> 1) & 7`). `ldmf` selects per-thread blob + VM state.
- `c34` (w1 bits 11–12, `local_31c`) selects extra model buffers and ldmf `rd`-dependent
  memory term; `c35` (w1 bits 8–10, `local_31b`) chooses secondary model size class.
  These affect memory formulas above, not framing bytes.
- `local_30c = w1>>24` (top byte) also controls `local_148` block size and per-thread
  model allocation term in `0x140013da0` (`local_30c*0x200000+0x200000`).

### 1.4 Block splitting, scheduling and record order **[C]**

Encoder main (`0x140001000` lines 218–416):
- Allocates per-thread input/output buffers of `block_size` (staging round buffer) and a
  block-dispatch descriptor array.
- It feeds blocks in **rounds**: each round dispatches one block per thread in thread
  order `t=0..S-1`. A full round gives every thread `block_size` bytes. When the remaining
  input is less than `S*block_size` (final partial round), it splits the remainder:
  `q = rem / S`, `r = rem % S`; **thread 0 gets q + r**, threads 1..S-1 get q
  (evidenced by decoded chunk sizes from ldmf blobs: `mixed64k_mt4` chunks
  `8965, 8962, 8962, 8962` for 35851 bytes, `mixed64k_mtt0_mt2` `17926,17925`, and
  WP3's 16384/3 case; encoder code lines 303–329 computes `uVar36 = pFVar8/uVar22`,
  gives `uVar36` to threads 1.. and assigns the remainder `pFVar8 - lVar9` to the first
  slot `auStack_2698[0]`).
- After each round of dispatch, main waits for each thread's completion event in thread
  order and writes the result record `[u32 L][L bytes]` for that thread **in that same
  round**. Hence the record sequence in the stream is **round-major, thread-minor**:
  `(r=0,t=0),(r=0,t=1),…,(r=0,t=S-1),(r=1,t=0),…`. Verified by
  `mb6m_mtt0_mt2_mtb2m` (6 MiB, mt2, block 2 MiB, records `[599,674,260,367]`:
  round0 thread0/thread1 2 MiB blocks `599,674`, then round1 thread0/thread1 1 MiB
  remaining blocks `260,367`). WP3's sample comments hypothesised stream-major; the
  code and this sample show round-major.
- Each thread's total chunk = `full_rounds*block_size` plus final-round share.
  `mt` splits the input into these per-thread chunks; each chunk's uncompressed size is
  also what the ldmf blob's total `LD0` reaches (when ldmf is on).
- A single u32 `0` terminator is written into the staged temp stream once all blocks
  have been dispatched (main lines 367–375/425). Extra bytes after it are ignored by
  decoder; the terminator is not a block record.

Decoder schedulers:
- **mtt0 `FUN_140015f70`** (`0x140015f70`):
  - Track `iVar18` = number of blocks dispatched, `iVar12` = next output sequence.
  - For the current thread (round-robin `uVar11 = (uVar11+1) mod S`), scan its two
    slots for `state==0`; if found, read `u32 L` from the stream. If `L==0`:
    - if `iVar12 == iVar18` (all dispatched blocks completed) return `local_50` (0);
    - otherwise set `bVar3=true` and wait for completions until all outstanding blocks
      finish, then return the thread result.
    - If `L!=0`: read `L` bytes into `slot+0x18` buffer, set `slot state=1`,
      `slot+4=iVar18`, assign it as thread's active slot, wake thread `T+0x30`,
      `iVar18++`.
  - Completion side: waits on `WaitForMultipleObjects(S, thread_done_handles, false)`
    (events `T+0x38`), checks completed slot state==2 and sequence==`iVar12`, writes
    `slot+0x0c` bytes from dictionary ring at `slot+0x08` (ring offset wraps modulo
    `state->c20` dict size and 16 MiB block addresses) to output, sets slot free,
    `iVar12++`. It waits until sequence order matches, so output order is dispatch order.
  - Because there are no thread/block IDs in the record stream, **mtt0 requires the
    decoder's thread count S to equal the encoder's**: allocation of per-thread headers
    and blocks follows S; changing header `mt` (WP3 corruption tests) misparses the
    stream (crash/clean 0 output).
- **mtt1 `FUN_1400166b0`** (`0x1400166b0`):
  - Same sequence discipline with **one slot per thread**, thread order round-robin.
  - Reads inline `u32 V`, grows/read H into `T+0xa0`, then reads `u32 L`, reads L into
    `slot+0x18`, sets slot state=1, sequence, wakes worker.
  - When first u32 is 0: waits for all outstanding completions (`local_58 == iVar17`)
    and returns; if not all completed sets `cVar7=1` and waits.
  - Thread count S is computed from `CLS.ini`/argv (`MaxThreadsUsage`/`MaxMemoryUsage`)
    and the global `A`, not from header byte6 (see §1.2). Original encoder has no way to
    encode its thread count in the stream for mtt1, so the decoding environment must
    derive the same S (for mtt1 packs use one thread or matching memory config).

### 1.5 Worker loop, block termination, uncompressed-size inference **[C]**

Worker `FUN_140028a40` (`0x140028a40`) is created once per thread in both modes.
Per block (`LAB_140028b3e`/`LAB_140028bed`):
- In mtt0, at thread start it initialises state once, resets model buffers
  (`0x14003e430`, `0x14003edb0`), clears the last 128 KiB of the first dictionary block,
  reads the initial chunk-header rANS state from the first 4 bytes of H (`T+0xa0`), and
  (if ldmf) performs ldmf init (fields + VM temp filename). For each subsequent block
  assigned to the thread, `LAB_140028bed` resets per-block counters
  (`state+0x84 = 0`, slot fields) and continues consuming the **same H rANS state and
  byte pointer** (`state+0xb40/0xb48`) and the same ldmf descriptor state.
  In mtt1, every block waits for the job, reinitialises H state from the fresh inline
  H buffer, resets dict tail, and decodes.
- Chunk loop:
  1. `FUN_14003afc0(state, chunk[0..3])` decodes a chunk header from the 15-bit rANS H
     stream:
     - `chunk[0]` = type `0..0x3f` (first a binary "reuse previous type" flag at model
       `state->b90 + 0x4a58*2`; if new type, 16-symbol adaptive decoder and table
       `0x14000a6a7`/`0x14000a6b7`);
     - `chunk[1] = FUN_14003b430(model+0x54)` (always);
     - `chunk[2] = FUN_14003b430(model+0x1900)` (unless type==0x3f, in which case
       `chunk[2] = chunk[1]`; for type==0x3f this is the raw byte count);
     - `chunk[3] = FUN_14003b430(model+0x31ac)` only if type<0x10 and
       `table 0x14000a6c7[type]!=0`, else 0.
  2. Worker computes chunk output size:
     - type 1..4: `chunk[3] * type`;
     - type 5..7: `chunk[3] * table_0x14000a510[type-5]` (`{2,4,4,4}`);
     - stores `state+0xc50 = -size` and context mask from `0x140005a98[type]`.
  3. **Raw/stored chunk type `0x3f`**:
     - `chunk[2]` bytes are copied verbatim from the data-record buffer to dictionary
       ring (wrapping per 16 MiB block), and `state+0x84` output count advanced.
     - **If `chunk[2] == 0`, this is the explicit end-of-block marker**: worker sets
       `iVar9 = 1`, writes final `state+0x84` to `slot+0x0c` and final ring position
       `state+0x58` to `slot+0x08`, and exits the block decode loop immediately
       (lines 336–343). This is how a partial final block (< block_size) terminates.
     - For a non-empty raw chunk the loop continues.
  4. Other types: payload pointer `state+0xb38 = data_record_buffer + slot+0x20`
     (consumed offset), advances `slot+0x20` by `chunk[2]` (clamped to
     `slot+0x28 - consumed`), and calls the core LZ decoder selected by
     `state+0xc24` (`FUN_140029700` default, `FUN_140037790` when `w0[30]==0`) with
     `chunk[1]` as its length parameter. The core writes `state+0x58`/`state+0x84`.
  5. After each chunk, loop condition `while (state+0x84 < *(uint*)(slot+0x10))`
     (produced bytes < target block size), unless the type-0x3f zero marker exited.
- Therefore:
  - **No uncompressed size is stored in the outer `mtt0`/`mtt1` framing** except the
    block target size code (header byte 7) and per-block H chunk headers; the actual
    output length of a block is whatever the worker accumulated (`slot+0x0c`), and for
    partial final blocks the H stream ends with the type-0x3f `chunk[2]=0` marker.
  - When ldmf is enabled the blob also encodes the thread's total uncompressed chunk
    size as the final cumulative base (`LD0`, see §2), which matches the sum of all
    block output sizes for that thread (verified on every WP3 sample).

### 1.6 End-of-stream, trailing bytes, errors, validation **[C/H]**

- **End marker**: a single 32-bit zero in the record/block-header position
  (`mtt0`: read by scheduler as `L==0`; `mtt1`: read as first u32 where `V` would be).
  After it the decoder waits for all in-flight blocks to complete, frees state, and
  returns; **any bytes after the terminator are not read** (ignored). Removing 1–3 bytes
  of the terminator is tolerated in practice because `ReadFile`'s short read is not
  rejected (the code checks only `(int)bytes_read < 0`, not `bytes_read == requested`,
  leaving partially updated stack bytes). Changing the terminator to nonzero makes the
  decoder treat it as another record length and block on reading that many bytes
  (WP3 hang/crash).
- **Length/field validation**:
  - There is **no checksum, CRC or overall integrity check** in the container or ldmf
    blob. The 9 header bytes are parsed unconditionally (no magic check; the apparent
    magic `44 48 28 6e 1f 20 00 00 01` is just default option fields, WP4 §3.1).
  - `N`, `A`, `V`, `L` are trusted without range checks against remaining file or
    allocated buffers: `VirtualAlloc(N)`, `HeapAlloc(V)`, `VirtualAlloc(A<<16)` per slot
    (mtt0) or one slot (mtt1), `ReadFile` lengths. Short reads are not detected.
    Malformed lengths therefore cause uninitialised reads, heap overflows, page faults
    or hangs in the original (consistent with WP3's corruption table); a safe loly
    decoder must validate all lengths/bounds and return an error.
  - `A==0` / `N==0` / `V==0` are not rejected; NULL pointers then dereferenced or
    zero-size allocations occur (crash/hang).
  - The mtt1 thread count is derived externally (§1.2), so no stream-level check; if
    the computed S differs from the encoder's block arrangement, inline records are
    misallocated (no per-block thread ID).
  - ldmf blob corruption on streams with long-distance matches caused silent exit 255 /
    0-byte output in WP3 (likely worker error status propagated from VM/memory failure
    or out-of-range state); there is no explicit blob checksum in code.

---

## 2. ldmf format and logic

### 2.1 Blob placement and rANS framing **[C]**

- Present only when `settings.byte8 & 1` and only in `mtt0` streams (mtt1 has no ldmf
  init path in worker/scheduler).
- Per thread, a `u32 N` followed by `N` bytes (`blob_t`) precedes the `u16 A`/`u32 V`/H
  header. In mtt0 `ldmf0` the 4-byte `N` and blob are omitted entirely.
- The blob is a **single 15-bit adaptive rANS stream per thread**, not per block:
  - Worker ldmf setup (`0x140028a40` lines 104–130) reads
    `state+0x8e0 = *(u32*)blob` (rANS state, little-endian) and
    `state+0x8e8 = blob + 4` (byte pointer).
  - State pointer/state persists in `state+0x8e0/0x8e8` across field decoding and all
    later `FUN_14002d170` calls, so the blob encodes the descriptor stream for the
    entire thread chunk (covering all its blocks in mtt0).
- `state+0x8c0` holds the ldmf cursor/descriptor state (`LD` below); `state+0x8e0` is
  `LD[4]`, `state+0x8e8` is `LD[5]`.

### 2.2 Blob header: four initial fields **[C]**

Worker after loading state calls (`0x140028a40` lines 110–124):

```
f1 = FUN_14002dc90(state, ptr, model + 0xc25c0, 0)   # ctx 0
f2 = FUN_14002dc90(state, ptr, model + 0xc25c0, 0)
f3 = FUN_14002dc90(state, ptr, model + 0xc25c0, 0)
f4 = FUN_14002eab0(state, ptr, &mapA, model + 0x123890)
```

where `model = state+0xab8` (allocated `0x128a14` bytes, initialised by
`FUN_14003d330`), `mapA`/`mapB` are code maps built from byte tables
`0x14000a716` / `0x14000a71e` into `state+0xb18` / `state+0xaf8`
(`0x14003b8a0` lines 274–333).

Semantics/usage of f1..f4 (worker init lines 130–290, confirmed by decoded values):

| field | use in decoder | observed formula/meaning |
|---|---|---|
| `f1` | initial capacity groups for **VM allocation descriptor array** in `state+0x968` (VM ctx): `capacity = f1 << 12` entries of 0xc bytes, `HeapAlloc(f1*0xc000)` for ptr array; if 0 grows to 0x1000 on first use | 0 for no long-distance matches; 1 in all ldmf-active 21 MiB samples (capacity hint in 4096-entry units) **[H]** |
| `f2` | initial capacity groups for **match/value array** (`state+0xa80`, 8-byte entries): `capacity = f2 << 12`, `HeapAlloc(f2 << 15)` bytes | 0 or 1; same hint semantics (units of 4096 entries) |
| `f3` | initial capacity groups for **hash-entry array** (`state+0x930`, 0x1c-byte entries): `capacity = max(f3,1) << 12`, `HeapAlloc(max*0x1c000)`; min 1 group | 0 or 1 |
| `f4` | **hash shift** stored at `state+0x960`, used as `value >> (f4 & 0x3f)` into the 0x10000-bucket table | `max(0, bit_length(chunk_uncompressed_size) - 16)` exactly for all 17 WP3 size-class blobs: e.g. 64→0, 65536→1, 262144→3, 4 MiB→7, 8000000→7, 8 MiB→8, 16/21 MiB→9 **[C]** |

Evidence for f4 formula across WP3 sizes (decoded with the emulator):
`1..16384 → 0`, `65536 → 1`, `131072 → 2`, `262144 → 3`, `4194304 → 7`,
`8000000 → 7`, `8388608 → 8`, `16777216 → 9`, `22020096 → 9`.
f1/f2/f3 are 1 for `ldmf21m` (actual matches) and 0 for all no-match samples; they are
initial table-size hints only and may be recomputed by a loly encoder. The decoder uses
them only for initial allocation (all arrays grow dynamically if under-estimated).

### 2.3 Entropy/value field decoders used by ldmf **[C, shared with WP5]**

All value fields in the blob use adaptive rANS with 15-bit/14-bit binary decisions and
adaptive 16/32-symbol cumulative-threshold models. WP5 owns the generic primitives; the
exact ldmf-specific layout/offsets needed to parse blobs is:

- **Model buffer `state+0xab8` (0x128a14 bytes), built by `FUN_14003d330`**
  (constants at 0x14000a4a0/a4a8/a4c0/a4c8, 0x140002100..2140, 0x140002940..2960,
  0x140001ec0..1ed8, 0x140001bc0..1bd8):
  - three identical banks at **B = 0x20, 0x612f0, 0xc25c0**, each containing:
    - binary probs at `B+0..0x2f` (0x4000 etc; bank-specific);
    - 32-symbol threshold rows: 48 contexts at `B+0x10 + ctx*0x42` (each 32
      `u16` threshold ramp `0,0x400,…,0x7c00` followed by boundary `0x8000`);
    - 16-symbol escape rows: 48 contexts at `B+0xc70 + ctx*0x22` (16 `u16` ramp
      `0,0x800,…,0x7800`, boundary `0x8000`);
    - bit-tree models: 48 contexts at `B+0x12d0 + nbits*0x2000`, each 0x2000 bytes
      (4096 14-bit probs initialised to 0x2000);
  - fixed 16-symbol thresholds for `FUN_14002eab0` at `0x123890` (ramp step 0x800,
    second level at +0x22);
  - two banks for `FUN_14002e630` at `0x1238d4` and `0x126174`, each:
    binary context probs 32×`u16` initialised 0x8000 at B..B+0x3f;
    16-symbol first-level rows at `B+0x40 + ctx*0x22` (ctx 0..31, ramp 0x800);
    second-level blocks at `B+0x480 + s1*0x22` (s1 0..15);
    final 16-symbol rows at `B+0x6a0 + s1*0x22 + s2*0x220` (256 contexts).
- **Target tables** are read as 16-bit arrays with one row **per decoded symbol**
  (`psubw target-current; psraw shift; paddw`), which is critical:
  - 32-symbol: `0x140002140 + s*0x40`, update arithmetic shift 6;
  - 16-symbol (`FUN_14002dc90/2e160` escape, `FUN_14002eab0`, `FUN_14002e630`):
    `0x140002980 + s*0x20` (shift 5), `0x140001f00 + s*0x20` (shift 6) and
    `0x140001c00 + s*0x20` (shift 7) depending on the call site.
  All arithmetic is modulo 16-bit with signed `psraw` on the wrapped difference.
- **`FUN_14002dc90(state*, ptr*, model_base, ctx)`** (`0x14002dc90`, 0x2e160 differs only
  in bit-tree node mask 0xfff vs 0x3ff):
  1. 15-bit binary decision (`p` at `model_base + (ctx!=0)*2`, scale 0x8000, update
     `p += (0x8000-p)>>5` / `p -= p>>5`); if bit 0 return 0.
  2. 32-symbol adaptive decode: thresholds at `model_base + 0x10 + ctx*0x42`
     (boundary at +0x40); slot = `x & 0x7fff`; symbol = (index of first threshold
     strictly greater than slot) − 1, or 31 if none (`mask==0`); rANS update
     `x = slot + (x>>15)*(th[s+1]-th[s]) - th[s]`, then renorm (`while x < 0x800000:
     x=(x<<8)|byte`), then update all 32 thresholds toward target row `s`, shift 6.
  3. If `s==31`, decode a 16-symbol symbol `s2` at `model_base + 0xc70 + ctx*0x22`
     (same threshold style), combined `n = 31 + s2` (code: `ctz + 0x1e`).
  4. Decode an `n`-bit tree value from `model_base + 0x12d0 + n*0x2000`:
     start `node=1,val=1`; each bit is a 14-bit binary decision at
     `offset + node*2` (scale 0x4000, update >>4, renorm threshold 0x800000); bit
     0/1 updates `val=bit+2*val`, `node=(bit+2*node)&mask` (mask 0xfff in
     `2dc90`, 0x3ff in `2e160`). Returns `val` directly (its MSB is the tree's
     leading 1; e.g. depth 0 returns 1, depth n returns `2^n + bits`).
- **`FUN_14002eab0`** (`0x14002eab0`):
  1. 16-symbol decode at fixed thresholds `param_4` (`model+0x123890`), update toward
     `0x140001f00` row `s1`, shift6; `s1` = ctz−1 (0..15).
  2. **If `s1 < 12`, return `s1` immediately** (the map/raw-bit code is inside the
     `s1>0xb` branch; this brace scope was misread initially and fixed via asm).
  3. If `s1 >= 12`: decode second 16-symbol using thresholds `param_4+0x22` (update
     row `s2`). Then look up `MAP_A[idx]` with `idx = s2` (if escaped) or `s1`:
     `val = (ctz1-1) + mapA[idx].base` (`ctz1-1 = s1`).
     If map bit-length `bits > 2`, extract `sh = (bits+0x1e)&31 = bits-2` raw low
     bits from the **pre-shift** rANS state (`val += (old & ((1<<sh)-1))*4`), and
     replace state with `renorm(old >> sh)`.
  - `MAP_A` from table `0x14000a716` (15 entries, total 0x118): base values
    `0,4,8,12,20,28,44,76,140,156,172,188,204,236,268`, bit lengths
    `2,2,2,3,3,4,5,6,4,4,4,4,5,5,6`.
- **`FUN_14002e630(state*, ptr*, &mapB, model_base, ctx)`** (`0x14002e630`):
  - 16-bit binary at `model_base + ctx*2` (scale 0x10000, update >>7); bit 0 → return 0.
  - 16-symbol first-level at `model_base+ctx*0x22+0x40` target `0x140002980` shift5;
    `s1 = ctz-1`, `base,bits = MAP_B[s1]`.
  - If `bits > 4`: second 16-symbol at `model_base+s1*0x22+0x480`, target
    `0x140001f00` shift6; `val += s2 << (max(8,bits)-4)`;
    if `bits >= 9`: `sh = bits-8`, take `old & ((1<<sh)-1)` raw bits, multiply
    by 0x10, add; state becomes `renorm(old >> sh)`.
  - Final 16-symbol at `model_base+s1*0x22 + s2*0x220 + 0x6a0`, target
    `0x140001c00` shift7; return `ctz3 + val` (i.e. map base + terms + final
    symbol+1).
  - `MAP_B` from 0x14000a71e (16 entries, total 0x10040): bases
    `0,16,32,48,64,96,128,192,320,576,1088,2112,4160,8256,16448,32832`, bits
    `4,4,4,4,5,5,6,7,8,9,10,11,12,13,14,15`.

These details are sufficient to decode the blob bit-exactly; WP5 should cross-check
the generic rANS update formulas.

### 2.4 The descriptor state machine `FUN_14002d170` **[C, emulator-validated]**

`FUN_14002d170` is called by worker at thread initialisation (after allocating tables,
`0x140028a40` line 290) and then **lazily from the main LZ decoders**
(`0x140029700` line 1513, `0x140037790` line 1246) whenever the output position reaches
the next threshold. It decodes descriptor entries from the blob rANS stream and builds
tables used to copy long-distance match bytes and to save history into the VM.

Argument `param_1 = state + 0x8c0` (qword array `LD`). Relevant fields:

| LD index | state byte | meaning |
|---|---|---|
| `[0]` | 0x8c0 | `LD0`: highest output position covered/end of current batch (accumulated base); decoder calls again while `LD0 <= current_pos` |
| `[1]` | 0x8c8 | `LD1`: next long-distance match destination position threshold (`min` value in hash table, or closing entry) |
| `[2]` | 0x8d0 | saved high-water `C+base` from last bottom-condition flush |
| `[3]` | 0x8d8 | saved max `u24` from last bottom-condition flush |
| `[4]`,`[5]` | 0x8e0/0x8e8 | rANS state and blob byte pointer |
| `[6]`,`[7]` | 0x8f0/0x8f8 | small model-state index (0..7) and state-transition table `0x14000a72e` |
| `[8]`,`[9]`,`[0xa]`,`[0xb]` | 0x900/908/910/918 | staging output-entry array count / capacity 0x1000 / pointer / heap; entries 0x10 B `{u32 delta, u32 C, u64 local_50}` |
| `[0xc]`..`[0xf]` | 0x920..0x938 | hash entry array count / capacity = `max(f3,1)<<12` / pointer / heap; entries 0x1c B |
| `[0x10]`, `[0x11]` / high dword 0x94c | 0x940, 0x948 | 0x1000-int index/recycle table and two 32-bit counters (reuse ring head/tail; initially both 0) |
| `[0x12]` | 0x950 | best entry index (min `local_50`), init -1 |
| `[0x13]` | 0x958 | 0x10000-int bucket-head table (init -1), 0x40000 bytes |
| `[0x14]` | 0x960 | hash shift `f4` |
| `[0x15..]` | 0x968.. | VM context (see §2.8) |
| `[0x36]`..`[0x3a]` | 0xa70..0xa90 | values/match array count (`f2<<12` cap, ptr `HeapAlloc(f2<<15)`, heap, 0x1000-int recycle table) |
| `[0x3c]`, `[0x3d]` | 0xaa0/0xaa8 | max virtual-address/used counters (set on flush) |
| `[0x3e]` | 0xab0 | flag set to 1 after first flush; copied into `[8]` (count) at each new call |
| `[0x3f]` | 0xab8 | model buffer pointer |
| `[0x40]`,`[0x41]` | 0xac0/0xac8 | current flush VM length and VM id (packed into output entries) |
| `[0x42]` | 0xad0 | accumulated base `base` (sum of A events) |
| `[0x43]` | 0xad8 | run counter (`0` decode new command, else repeat entry) |
| `[0x44]` | 0xae0 | repeat source offset `~piv` (64-bit) |
| `[0x45]`,`[0x46]` | 0xae8/0xaf0 | 0x10000-entry history table (0x18 B), ring index (u16 wrap) |
| `[0x47]` | 0xaf8 | MAP_B pointer (code map 16 entries, range 0x10000) |
| `[0x4b]` | 0xb18 | MAP_A pointer (15 entries, range 0x118) |
| byte `+0x34` | 0x8f4 | dictionary size bytes (`state+0xc20`), copied in `0x14003b8a0` (32-bit, not an LD qword) |

**History table entry (0x18 bytes)**: `{u64 A, u64 B, u32 C, u32 pad}` at
`state+0xae8`, 0x10000 entries (VirtualAlloc 0x180000), pre-zeroed (worker also writes
zeros at 0x17ffe8..0x180000). Filled at ring index `LD[0x46]`, advancing mod 0x10000.

**Command decode** (top of entry loop; bitstream reads from rANS state `LD[4]`,
byte ptr `LD[5]`; binary decision `p = model+LD[6]*2`, scale 0x4000, mask 0x3fff,
update shift5):
- **If `LD[0x43] (run) != 0`**: no bits consumed; decrement run; copy
  `history[(idx + LD[0x44]) & 0xffff]` to `history[idx]`; proceed to bottom processing.
- **Else decode `b0 = bin14(model+LD[6]*2)`**:
  - `b0 == 0` (**regular entry**): decode three values using the **previous** history
    entry `prev=(idx-1)&0xffff` as context:
    - `A = FUN_14002e160(model+0x20, ctx=bitlen(hist[prev].A))` (bit-tree mask 0x3ff)
    - `B = FUN_14002dc90(model+0x20, ctx=bitlen(hist[prev].B))`
    - `C = FUN_14002dc90(model+0xc25c0, ctx=bitlen(hist[prev].C))`
    - store `[A,B,C]` at `history[idx]`; `LD[6] = table[LD[6]+0]`; bottom processing.
  - `b0 == 1`: update prob at `model+LD[6]*2` (`p -= p>>5`), renorm; decode
    `b1 = bin14(model+0x10)` (fixed prob, shift5):
    - `b1 == 0`: decode `b2 = bin14(model+0x12)` (fixed prob, update shift2):
      - `b2 == 1` (slot >= p) is the **flush/finish command**: jump directly to flush
        logic using current batch state, return to caller (`LD0`, VM segment etc.).
      - `b2 == 0` is the **run/repeat command**:
        - `run = FUN_14002eab0(model+0x123890, &mapA)`; `LD[0x43]=run`.
        - `piv = FUN_14002e630(model+0x1238d4, &mapB, ctx=bitlen(run))`;
        - `LD[0x44] = ~piv` (64-bit);
        - copy `history[(idx + ~piv)&0xffff]` → `history[idx]`;
        - `LD[6] = table[LD[6]+8]`; bottom processing.
    - `b1 == 1` (**copy-B entry**):
      - `A = FUN_14002dc90(model+0x20, ctx=bitlen(hist[prev].A))`
      - `C = FUN_14002dc90(model+0xc25c0, ctx=bitlen(hist[prev].C))`
      - write `history[idx].A=A`, `.C=C`
      - `piv = FUN_14002e630(model+0x126174, &mapB, ctx=0)`;
        `src = (idx + ~piv) & 0xffff`; `history[idx].B = history[src].B`;
      - `LD[6] = table[LD[6]+0x10]`; bottom processing.
  - State table `0x14000a72e[0..23]`: rows for delta 0/8/16:
    `[0,0,0,1,2,3,4,5, 4,4,4,4,6,6,6,6, 5,5,5,5,7,7,7,7]`.
    `LD[6]` is an index 0..7 into this 3×8 table; it indexes binary probs
    `model+LD[6]*2` (initial model+0..0x1f = 0x2000).

**Bottom processing after each entry** (persistent across entries; function-entry
initialisation loads `max_high = LD[2]`, `max_u24 = LD[3]`, `base = LD[0x42]`,
`cnt = LD[8] = LD[0x3e]`, `local_80 = 0`):
```
old_idx = LD[0x46]; LD[0x46] = (old_idx+1) & 0xffff
A,B,C = history[old_idx]
new_base = (base + A) mod 2^64;  base = new_base;  LD[0x42] = base
local_58 = (C + new_base) mod 2^64
cnt = LD[8];  newcnt = cnt + 1
if cnt == 0:
    seg_base = new_base            # uVar13
    max_high = local_58            # uVar20
    max_u24  = u24                 # uVar18
local_50 = (B + new_base + dict_size) mod 2^64
u24 = (C + local_50) mod 2^64
out[cnt] = { u32 (new_base - seg_base), C, local_50 }
if cnt == 0: max_u24 = u24
LD[8] = newcnt
if (max_high <= new_base) or ((local_58 - seg_base) > 0x7fff80):   # ~8 MiB span
    LD[2] = local_58; LD[3] = u24
    FLUSH (see below)
else:
    if max_high <= local_58: max_high = local_58
    if max_u24 < u24: max_u24 = u24; local_80 = cnt   # index of furthest start/end
```
`u24 = C + local_50`; the ~8 MiB check (`0x7fff80 = 8 MiB - 128`) bounds each VM page
batch. The `max_high <= new_base` condition triggers a flush when the source/base
advances to/past the previously tracked high-water (which happens on the first entry
because count==0 sets `max_high=local_58`; for one-entry no-match blobs this makes the
first entry flush immediately).

**Flush logic**:
```
LD0 = max_high
total = (max_high - seg_base) mod 2^64
u18 = cnt - 1                       # number of staging entries to insert
LD[0x40] = total                    # current VM segment length
if total != 0:
    vbase = FUN_1400283e0(&VM_ctx, &len)   # len = (total+0xf)&~0xf, min 0x90
    vid = alloc_value_id()                 # count LD[0x36]++ or recycle table
    LD[0x41] = vid
    values[vid] = (vbase & 0xffffffffff) | ((len & 0xffffff) << 40)
    for k = 0 .. u18-1:
        {delta,C,local_50} = out[k]
        packed_lo = delta | (vid << 32)
        packed_hi = C | ((k == local_80) << 31)
        eid = new hash entry; entry = {next=-1, val=local_50,
                                       lo=packed_lo, hi=packed_hi}
        bucket = (local_50 >> (shift & 0x3f)) & 0xffff
        insert eid into bucket chain sorted ascending by val
        update best (min val) if local_50 <= best.val
    # after insertion, rewrite out[0] for the NEXT flush (pipeline):
    out[0].delta = 0; out[0].C = out[u18].C; out[0].local50 = out[u18].local50
LD[1] = entries2[best].val          (or 0 if none)
LD[0x3e] = 1                         # next call starts count=1
return
```
The output-entry array persists across calls; `u18 = cnt-1` insertion with `out[0]`
rewritten **after** insertion forms a one-entry pipeline:
- first flush (after entries 0 and 1) inserts original entry 0;
- each later flush after one entry inserts the previously rewritten `out[0]`, then
  rewrites it with the new single entry (`out[1]`), using the current flush's `vid`.
This was confirmed by the ldmf21m blob: first entry `{delta=0,C=256,local50=20 MiB,
vid0}` then `{delta=0,C=32512,local50=20MiB+256,vid1}`, etc., giving contiguous
output coverage with matching VM source offsets.

Hash chain insertion is sorted ascending by `val` (bucket head is smallest); `best`
is kept with `<=` comparison (minimum value). The decoder later walks the chain or
recomputes buckets for the next match threshold.

### 2.5 Entry semantics, long-distance matches, and interaction with core LZ **[C/H]**

Decoded history entry fields:
- **A**: increment of cumulative `base` (position delta); sum of A over the stream's
  history entries reaches the thread chunk's uncompressed size (`LD0`);
- **B**: offset relative to the dictionary end, used in
  `local_50 = dict_size + base + B`;
- **C**: length of a long-distance match piece; sum of C over all inserted entries is
  the total number of bytes covered by ldmf matches (for `ldmf_21m` = 1,048,576 bytes
  = 1 MiB exactly for default and `-lde2`; 1,048,319 for `-ldl12`).
- The last closing history entry for `ldmf_21m` is `[A=20987894, B=0, C=0]`
  (starts at base 1,048,576? sum before =? reaches LD0=22,020,096); its flush inserts
  a sentinel hash entry with `val = dict_size + base` (37 MiB), `C=0` and usually
  `best` bit set; it is never copied (length 0, position beyond output).

For the `ldmf_21m` sample (`1 MiB random + 19 MiB zeros + same 1 MiB random`, dict
16 MiB, `-mt1 -d16m`, chunk 21 MiB):
- decoded blob fields `(f1,f2,f3,f4) = (1,1,1,9)`;
- 110 state-machine steps, 108 inserted match entries;
- `B` is constant `4,194,304` = 20 MiB − 16 MiB; `dict_size = 16,777,216`;
- `local_50 = dict_size + B + base = 20 MiB + base` = **destination position** of each
  match piece;
- first entry `dest=20 MiB, len=256, vid=0, delta=0,...`; subsequent entries cover
  `[20 MiB, 21 MiB)` contiguously, e.g. lengths `256, 32512, 256, 7939, 16381, 24579,
  8192, 16384, 16384?, …` (exact sequence in parser output); total `sum(C)=1 MiB`;
- VM source virtual address for entry = `(values[vid] & 0xffffffffff) + delta`; for
  this stream VM allocations are contiguous and equal the source position offsets
  (values low40 = cumulative source position; e.g. vid0 base 0, len256; vid1 base256,
  len32512; …), so match copies source `20MiB`-distance bytes exactly.
- `LD0 = 22,020,096` (21 MiB) is the final accumulated base after descriptor
  consumption; `LD1` initially `20,971,520` (20 MiB). `-lde2` changes the early piece
  splits (`256, 28928, 3840, 7939, …`) but same total coverage; `-ldl12` loses the
  first 256-byte match and starts at `20 MiB+256`, `sum(C)=1,048,319`.

How the core LZ decoders use it (`0x140029700` lines ~1317–1743; `0x140037790`
~1053–1475; WP6 owns the surrounding token model):
- In the main token loop, `cVar34` is decoded from adaptive binary decisions.
  `cVar34==0` is the literal branch; `cVar34==2` dispatches match types 0..8 by the
  small state-table byte; the remaining branch (the `else` at 0x140029700 line 1317,
  used when the context state is the 99 sentinel / ldmf match) performs ldmf work:
  1. While `LD0 <= current_output_position`:
     - copy history bytes from the dictionary ring range `[LD0 - LD[0x40], LD0)` into
       the VM at virtual address `values[LD[0x41]] & 0xffffffffff` (i.e. save old
       ring history that is about to fall out of the dictionary or be evicted, length
       `LD[0x40]`); handle 16 MiB ring wrap and 32-byte SIMD chunks;
     - call `FUN_14002d170(&LD)` to advance the descriptor; loop.
  2. If current output position `< LD1`, jump to the normal token decoder
     (`LAB_140029e04`) and resume ordinary LZ tokens.
  3. Otherwise take the best hash entry `idx = LD[0x12]`:
     - `entry = hash_entries[idx]`; `C = entry.hi & 0xffff` (match length),
       `delta = entry.lo & 0xffffffff`, `vid = entry.lo >> 32`;
     - source virtual address `va = (values[vid] & 0xffffffffff) + delta`;
     - if page index `va >> 23 <` number of evicted pages (`VM[0xe]`):
       `fseek(temp_file, va, SEEK_SET)` and `fread` into the 0x8000-byte scratch
       buffer (`VM[0x10]`), copy from scratch to output; else pointer =
       `VM slot_ptr[va >> 23] + (va & 0x7fffff)`, copy directly to output ring at
       current position (SIMD loop; wraps ring).
     - after the copy advance output offset by `C`; update hash chain / best
       (`entry.next` or recompute bucket using `local_50 >> (shift&0x3f)` and scan
       the bucket table), set `LD1 = entry[next].val`; the best-flag handling
       (bit 31 of `entry.hi`) performs extra VM bookkeeping/release when not read
       from temp (`lib` lines 1676–1740).
- Thus ldmf matches are not ordinary LZ tokens: at the ldmf token branch the decoder
  copies pre-saved history bytes from the VM/temp file straight to output, using a
  length `C` (low 16 bits of the stored `hi` field, so each piece is ≤65535 bytes) and
  a source virtual address built from `values[vid] + delta`. The compressed core
  stream only supplies the surrounding literals/normal matches and the token decisions
  that lead to the branch; the match bytes themselves come from the VM store.
- In a no-long-match stream the blob contains a single regular entry `[A=size,B=0,C=0]`
  (or equivalents via `b1=1` with B copied), which flushes `total=0` and sets
  `LD0=size`, `LD1=0`; no VM pages or hash entries are used; core LZ output is
  unchanged vs `-ldmf0`.

### 2.6 Option effects (`-ldmf`, `-ldl`, `-ldc`, `-lde`) **[C/H]**

- `-ldmf0`: header byte8 bit0=0, **no N/blob per stream header**; decoder skips ldmf
  option parsing, VM/state init and ldmf token branch. When no long matches exist the
  H/data payload is byte-identical to `-ldmf1`. For `ldmf_21m`, `-ldmf0` records
  `[1050470, 2059, 1049605]` vs default ldmf1 `[1050470, 2059, 1453]`: the third
  block's 1 MiB repeat must be stored/encoded conventionally (no ldmf match) and
  input is ~2x bigger.
- `-ldmf1` (default): blob present, as described.
- `-ldl<5..12>` (min match length exponent; default 8): encoded in neither header bits
  nor f1..f4 fields directly; changes the blob's descriptor entries and payload for
  long matches. `-ldl12` blob N=206 vs 211, `sum(C)=1,048,319` (vs 1,048,576),
  first dest shifts to 20 MiB+256, third block record 1706 vs 1453. Higher `-ldl`
  drops shorter match pieces.
- `-lde<0..2>` (parser level): affects descriptor split choices: `-lde2` blob N=212
  vs 211 (extra early split), same match coverage/total and same payload records;
  fields f1..f4 unchanged (1,1,1,9).
- `-ldc<0..9>` (memory ratio): WP3 observed `-ldc9` blob N=209, third block record
  1705 (similar to stronger match restriction); `-ldc0` identical to default. No
  header bit changes; only descriptor/payload. Exact encoder mapping of `-ldc` to
  memory/shift not resolved (`[O]`).

### 2.7 Tables summary (what is in the "0x10000-entry history table" and pointer tables) **[C]**

- **History ring table**: `state+0xae8`, size `0x10000 * 0x18 = 0x180000` bytes
  (`VirtualAlloc(0x180000)` in `0x14003b8a0` when ldmf on). 65536 entries:
  `{u64 A, u64 B, u32 C, u32 pad}`. Written by `FUN_14002d170` at ring index
  `LD[0x46]` (u16 wrap). Entries are indexed by the descriptor stream; previous entry
  `(idx-1)&0xffff` supplies bit-length contexts for decoding A/B/C and the source for
  B-copy commands; run commands copy entries from `idx + ~piv`.
- **VM context** (`state+0x968`, 0x148+ bytes; built in worker init):
  - `+0x00` desc count, `+0x08` desc capacity `f1<<12`, `+0x10` desc array ptr
    (`0xc` B per entry), `+0x20` 0x1000-int free ring, `+0x28` ring head/tail u32s;
  - `+0x30` RAM slot count, `+0x38` slot pointer-array cap (0x400), `+0x40` slot
    pointer array (8-byte pointers), `+0x50` 0x8000 scratch buffer (temp read),
    `+0x58` temp path string (HeapAlloc 0x104), `+0x60` `FILE*`, `+0x68` max RAM slots,
    `+0x70` next temp evict slot index, `+0x78` delete-tmp flag;
  - `+0x80..0xff` 32 dwords = 32 pairs of u16 range bookkeeping (init 0xffffffff);
  - `+0x100` pointer to 0x40000-byte (0x10000-int) allocator table.
- **Values array**: `state+0xa80` (count at `0xa70`/LD[0x36], capacity `f2<<12`,
  `HeapAlloc(f2<<15)` bytes). Each 8-byte entry packed
  `[low 40 bits = VM virtual address (slot*8MiB+offset)][high 24 bits = length]`;
  indexed by `vid` embedded in hash entries (`entry.lo >> 32`). `LD[0x41]` is the
  current flush's `vid`.
- **Hash entry table**: `state+0x930` (count `LD[0xc]`, capacity `max(f3,1)<<12`,
  `HeapAlloc`, 0x1c bytes): 
  `+0x00 int next`, `+0x04 u64 val (local_50 = dict + B + base)`, `+0x0c u64 lo
  (delta | vid<<32)`, `+0x14 u64 hi (C | best_flag<<31)`. Stored at index `(eid+1)*0x1c`
  (entry area offset pattern; `+0x1c` stride). Bucket table at `state+0x958`
  (0x10000 ints, init -1) indexed by `val >> (shift & 0x3f)`; chains sorted ascending
  by val. `LD[0x12]` = index of minimum-val entry.
- **Staging output array**: `state+0x910` (count `LD[8]`, capacity 0x1000, entries
  0x10 B `{u32 delta,u32 C,u64 local_50}`), persists across calls, flushed in batches
  (see §2.4 pipeline).
- **Model/code maps**: `state+0xaf8` MAP_B (16 entries ×8 B) and `state+0xb18` MAP_A
  (15 entries ×8 B), built from `0x14000a71e`/`0x14000a716`; model buffer
  `state+0xab8` (`0x128a14`); 0x1000-int recycle/ring table at `state+0x940`.

### 2.8 VM backing store `FUN_1400283e0`: 8 MiB slots, temp file, limits **[C/H]**

`FUN_1400283e0(VM_ctx *ctx, uint32 *len)` (`0x1400283e0`), called from flush in
`FUN_14002d170` to reserve a virtual range for saving history:

- **Virtual arena**: logical 8 MiB pages (`VirtualAlloc(0x800000)`), address =
  `page_index * 8 MiB + offset`; low 40 bits stored in values array, page index in bits
  23+. The VM context keeps a slot pointer array (0x40) and a 32-entry range/size
  bookkeeping table (0x80..0xff) + 0x10000-int table (0x100). At most **32 pages**
  (256 MiB) are addressable by the 32-entry table/search loop (`uVar6` 0..0x1f); each
  page is 8 MiB. Allocations are min 0x90 bytes rounded up 16 (`*len` updated to
  `max(len,0x90)`); first allocations append sequentially (confirmed for the 21 MiB
  sample: vbase 0,256,32768,…, cumulative source positions).
- **RAM slots**: number of live 8 MiB pages in RAM per thread is limited by
  `max_slots` from `CLS.ini`/argv `ldmfMaxMemoryUsage`:
  ```
  slots = max(1,
      ((ldmfMaxMemoryUsage_bytes >> 23) - 2*dict_units) / threads - 4 )
  ```
  (`0x140013da0` lines 446–452; integer division; `dict_units` is header bits45–51,
  each 16 MiB, so `2*dict_units = dict_bytes / 8 MiB`; default
  `ldmfMaxMemoryUsage=0x2000000` 32 MiB). Stored `shared+0x7c`, copied to VM `+0x68`.
  With default CLS.ini 32m and d16m, threads=1 → negative → clamped to **1 slot**;
  decoding ldmf_21m therefore spills.
- **Eviction / temp file**:
  - When allocating a new page and `RAM slot count >= max_slots`, VM does:
    1. lazily `fopen_s(&FILE*, path, "w+b")` (`0x14000a658`); on failure shows
       `MessageBoxA(..., "Can't create vm temp file!\n%s", "lolz (ldmf)", 0x10)` and
       executes `swi(3)`/int3 (crash).
    2. `fseek(file, evict_index << 23, SEEK_SET)` → file offset = `page_index * 8 MiB`.
    3. `fwrite(ptrarray[evict_index], 1, 0x800000, file); fflush(file);`
    4. marks `ptrarray[evict_index] = 1` (sentinel "evicted"), increments
       `VM[0xe]` (evicted page count); reuses the 8 MiB RAM buffer for a new logical page
       index (`VM[6]` continues growing) stored in the pointer array.
  - Reading: in main decoder match copy, if page index `< VM[0xe]` (number of evicted
    pages) it does `fseek(file, va, SEEK_SET)` and `fread(scratch, 1, length, file)`
    into the 0x8000 scratch buffer (`VM[0x10]` is 0x8000 bytes; reads chunks ≤64 KiB
    of the match via `uVar43 & 0xffff`? main loop uses fread `uVar43` bytes then copies
    in 32-byte SIMD chunks; note overflow risk if length > scratch — solver needs a
    bounded implementation). Otherwise direct pointer = `slot_ptrs[page] + (va &
    0x7fffff)`.
- **Temp file naming/path**:
  - `ldmfTempPath` (CLS.ini/argv `-ldmfTempPath...`; default empty) read in
    `0x140013da0` lines 407–445 into `ctx+0x88`; if nonempty and last char not `\`/`/`
    append `\`.
  - Worker builds `local_228` = that path + `"temp_"` (`0x14000a684`) +
    decimal thread index (`itoa` base 10) + `".ldmf"` (`0x14000a68a`); stored in heap
    buffer `VM[0xb]` (`state+0x9c0`). So files are
    `<ldmfTempPath>temp_<threadIndex>.ldmf` (e.g. `.\temp_0.ldmf`; default cwd).
- **Deletion**: cleanup `FUN_14003c170` (`0x14003c170` lines 75–80) at worker exit:
  if `FILE*` (`state+0x9c8`) != NULL, `fclose`; if `deleteTmp` byte (`state+0x9e0`,
  VM+0x78) != 0, `DeleteFileA(path)`. `ldmfDeleteTmp` read from INI/argv: if key
  present parse integer (`0` keeps, nonzero deletes); if GetPrivateProfileString returns
  0 (key absent) code sets default `1` (delete). Shipped `CLS.ini` has
  `ldmfDeleteTmp=0`, so temp files survive unless deleted elsewhere; if no spill (no
  `fopen`) no file exists and nothing is deleted.
- **Memory stats printed**: worker writes `param_1[0x1a]` = fixed table usage
  `N + f1*0x1000*0xc + f2*0x1000*8 + 0x21e000 + max(f3,1)*0x1000*0x1c` bytes,
  `param_1[0x1b]` = capped live pages <<23, `param_1[0x1c]` = evicted_pages <<23;
  orchestrator prints `ldmf mem usage = ... kb + ... kb + tmp file ... kb` per thread.
- **Implication for CLS.ini**: raising `ldmfMaxMemoryUsage` mainly increases the number
  of 8 MiB RAM pages per thread (after subtracting 2×dict_units×8 MiB and 4 pages
  baseline); with default 32m and d16m only 1 page is cached, so the 21 MiB ldmf test
  reliably exercises the temp-file spill path and writes ~2–3 evicted 8 MiB pages
  (16–24 MiB) to `temp_0.ldmf` (deleted only if `ldmfDeleteTmp` nonzero). Memory
  per thread scale is dominated by `dict_units*16 MiB` + model buffers (~0x599e44,
  0x128a14, 0x1b96c0, 0x992200/0x3420000, etc) as enumerated in §1.2.

### 2.9 Emulator validation against WP3 samples **[C]**

`ldmf_emu2.py` + `parse_ldmf_blob.py` decoded every ldmf blob in
`/mnt/IA_LAB/agentes/loly/work/wp3/samples`:

| sample / blob | N | f1,f2,f3,f4 | parsed | LD0 (thread chunk size) | LD1 / matches |
|---|---:|---|---:|---:|---|
| z1, z5, z64, z16384, z262144, text90k, rand256k, dup64_adj, mixed64k, mb6m, mixed64k_mt4/mtt0, z8000000 | 6–9 | `0,0,0,0..7` | N/N | equals input/thread chunk size (1,5,64,16384,262144,90000,262144,131072,35851, 6MiB, 8965/8962…, 8,000,000) | none (`LD1=0`, 0 entries) |
| `ldmf21m_d16m_default` | 211 | `1,1,1,9` | 211/211, 110 steps | 22,020,096 (21 MiB) | 108 entries, LD1=20,971,520 (20 MiB), sum C=1,048,576 |
| `ldmf21m_d16m_lde2` | 212 | `1,1,1,9` | 212/212, 110 steps | 22,020,096 | 108 entries, LD1=20,971,520; different early splits, sum C=1,048,576 |
| `ldmf21m_d16m_ldl12` | 206 | `1,1,1,9` | 206/206, 108 steps | 22,020,096 | 106 entries, LD1=20,971,776 (20 MiB+256), sum C=1,048,319 |

Also all 17 no-match size-class blob hexes in WP3 §5 (`1,2,4,5,17,20,24,64,1000,
16384,65536,262144,4MiB,8000000,8MiB,16MiB,21MiB`) decoded to field tuple
`(0,0,0,f4)` and entry `A=size` with pointer == N exactly, confirming both the
size-descriptor behaviour and f4 formula.

---

## 3. Encoder-side header, post-header and ldmf writes (from `pseudo_pack`)

### 3.1 9-byte settings header **[C, matches WP4]**

Main `FUN_140001000` lines 181–191 packs three values and `fwrite(&iStack_1b8,1,9)`:

```
byte[0..3] = A = (((((pc + 8*(dmY + 8*(dmX + 8*(f5 + 2*(cm + 2*mtt)))) ...)))
```
Explicit coefficient expansion of the source expression (verified symbolically):
- bit 0..3 = `bm` (`bStack_336`, cfg 0x1a)
- bit 4..7 = `bc` (`bStack_332`, 0x1e)
- bit 8..11 = `bll` (`bStack_333`, 0x1d)
- bit 12..15 = `blr` (`bStack_334`, 0x1c)
- bit 16..19 = `blo` (`bStack_335`, 0x1b)
- bit 20..22 = `pc` (`bStack_337`, 0x19)
- bit 23..25 = `dmY` (`bStack_339`, 0x17)
- bit 26..28 = `dmX` (`bStack_33a`, 0x16)
- bit 29 = internal constant 1 (`bStack_34b`, cfg+0x05)
- bit 30 = `cm` (`bStack_34c`, 0x04)
- bit 31 = `mtt` (`bStack_330`, 0x20)

```
byte[4..7] = B = (b33b + (b33c + ((uStack_32c*0x10 + bStack_32f)*0x80 + iStack_350)*4)*8)*0x100 + iStack_348
```
- bit 0..7 = `rd` (`iStack_348`, cfg 0x08, default 31)
- bit 8..10 = `lm` (`b33b`, 0x15)
- bit 11..12 = `rt` (`b33c`, 0x14)
- bit 13..19 = `dict_units` (`iStack_350`, cfg 0x00, `-dMB`→`MB>>4`)
- bit 20..23 = `mt-1` (`bStack_32f`, cfg 0x21)
- bit 24..31 = `mtb_code` (`uStack_32c`, cfg 0x24)

```
byte[8] = bStack_344 + 2*bStack_338   =  ldmf | (gm << 1)
```
(`ldmf` cfg0x0c, `gm` cfg0x18).

Values come from validation `FUN_140002c30` (`0x140002c30`), which clamps:
- `mt-1` ≤ 15;
- `dict_units = clamp(cfg dict, 1, min(127, ceil(S_eff/16MB)))`;
- `mtb_code = min(cfg mtb, min(255, ceil(S_eff/2MB)-1))`, then mtt0:
  `min(mtb, 4*dict-1)`; mtt1: combined
  `v = min(0x20000000, max(dict<<24, (mtb+1)<<21) & 0xff000000)` → dict=`v>>24`,
  mtb=`(v>>21)-1`. (`S_eff = S/mt` when mtt0, else `S`; see WP4 §1.6 for detail.)
- Byte7 therefore changes whenever `-mtb`, `-d`, `-mt`, input size, or `-mtt1`
  changes the permitted block code; byte8 bit0 changes with `-ldmf`, bits1–3 with
  `-gm` (`gm = 2*X+Y`, clamped ≤7). In mtt1 the packer forces ldmf off (observed
  samples byte8=0; mtt1 decoder lacks ldmf init; if ldmf were left on, the decoder
  would ignore/no blob anyway).

### 3.2 Post-header and staging **[C]**

After encoding threads finish, main writes to the real output:
1. 9-byte settings (already at start).
2. If mtt1: one u16 `A_global = ceil(max_compressed_block_len/65536)`.
3. If mtt0: for each thread:
   - if ldmf: u32 `N_t` + blob bytes (from finalizer `0x1400675c0`);
   - u16 `A_t = ceil(thread_max_block_len/65536)`;
   - u32 `V_t` + H_t bytes (from thread proc block scheduler/finalizer;
     `thread+0x1a8` ptr, `+0x1b0` length).
4. Then the staged `.tmp` content: records written during rounds (mtt0:
   `u32 L,tmp data` per round/thread; mtt1: inline `u32 V,H,u32 L,data` per
   round/thread), plus the single u32 0 terminator; main opens `output.tmp` earlier
   and copies it verbatim.
5. main removes `.tmp` (not ldmf-specific; ldmf temp file is decoder-side).

### 3.3 How encoder builds the blob and H **[H, code-identified]**

- Thread finalizer `FUN_1400675c0` (`0x1400675c0`) is called for ldmf-enabled threads
  right after `E` ldmf context update in thread proc `FUN_140044340` lines 287–363:
  it encodes the ldmf descriptor stream backwards with the same rANS model family
  (`FUN_140069600`, `FUN_140069150`, `FUN_140069...`, `FUN_14006b130`, etc.) from
  the encoder ldmf history array `E+0x3d8` (count), `E+0x3e0` (capacity), `E+0x3e8`
  (0x18-byte entries), produced by the ldmf match-finder worker threads and the
  per-block appends in `0x140044340` (entry `{lVar18,lVar18,0}` per block,
  ldmf match entries added by the ldmf threads `0x140042c70/0x140043cf0/0x1400429f0`
  via E context). Finalizer returns the blob length (`param_4+0x10`, stored to
  `thread+0x1c8`/`+0x204`) and start pointer `thread+0x1c0`; main emits `[N][blob]`.
  Exact encoder-side generation of fields f1..f4 and entry A/B/C mapping is not
  fully decoded (we decoded the decoder-side grammar and verified it on all blobs);
  the encoder finalizer also holds the initial capacity/shift parameters in E fields
  (`E+0x3d8` array, `E+0x69/..`).
- The H (chunk-header) stream is built by thread proc `FUN_140044340` lines 136–199
  for each block: it backward-rANS-encodes the list at `E+0x21` (8-byte records
  `{value, prob, shift?}`) using `FUN_14006b130`/`FUN_1400675c0`-style helpers and
  stores start pointer `thread+0x1a8`/length `thread+0x1b0` (mtt0 accumulated per
  thread; mtt1 per block inline). `FUN_14004ae40`/`0x14004ba50`/detector records
  (`{u32 type,u32 aux,u64 length}`) feed the chunk-type/size headers. WP6/WP7 own the
  chunk-header semantics; our framing only relies on H being opaque 15-bit rANS
  chunk headers terminated for each block.

---

## 4. Clean C-ready pseudocode

### 4.1 Decoder framing orchestration (mtt0, file mode)

```c
// header parse (little-endian)
read_exact(f, hdr, 9);
u32 w0 = le32(hdr), w1 = le32(hdr+4); u8 b8 = hdr[8];
uint mtt      = (w0 >> 31) & 1;
uint dict_u   = (w1 >> 13) & 0x7f;
uint threads  = ((w1 >> 20) & 0xf) + 1;       // mtt0; ignored/overridden for mtt1
uint mtb_code = (w1 >> 24) & 0xff;
uint ldmf     = b8 & 1;
uint block_sz = (mtb_code + 1) * 0x200000;    // target uncompressed block size
uint dict_sz  = dict_u << 24;

if (!mtt) {
    // ldmf options only if ldmf (0x140013da0 lines 406-665)
    uint max_slots = 1;
    if (ldmf) {
        parse ldmfTempPath, ldmfMaxMemoryUsage (default 32MB), ldmfDeleteTmp;
        int s = ((int)(ldmfMaxMem >> 23) - 2*(int)dict_u) / (int)threads - 4;
        max_slots = (s < 1) ? 1 : s;
    }
    for (t = 0; t < threads; t++) {
        T = &thread_ctx[t]; memset(T, 0, 0xf0);
        T->shared = ctx; T->index = t; T->count = threads;
        if (ldmf) {
            read_exact(f, &N, 4);
            blob = N ? alloc_read(f, N) : NULL;     // VirtualAlloc(N)
            T->blob = blob; T->blob_len = N;
        }
        u8 h6[6]; read_exact(f, h6, 6);
        T->A = le16(h6);                 // A<<16 buffer size
        T->V = le32(h6+2);
        T->H = T->V ? alloc_read(f, T->V) : NULL;
        // two slots per thread, each buffer VirtualAlloc(A<<16)
        for slot in 0..1:
            slot.state=0; slot.buf=VirtualAlloc(T->A<<16);
            slot.cap=T->A<<16; slot.target=block_sz;
        events job/done; create worker_thread(worker, T);
    }
    rc = schedule_mtt0(f, ctx, threads);   // reads records, assigns, writes output
    join_workers_stop(); return rc;
} else {
    // mtt1: read u16 A, derive S from CLS.ini/argv + memory formula, one slot/thread
    read_exact(f, &A16, 2); uint buf_sz = (u32)A16 << 16;
    uint S = derive_threads_mtt1(buf_sz, dict_u, ...);  // see §1.2
    for (t = 0; t < S; t++) { T...; one slot buf=VirtualAlloc(buf_sz); }
    rc = schedule_mtt1(f, ctx, S);         // inline V,H,L,data per block
    join_workers_stop(); return rc;
}
```

### 4.2 mtt0 record scheduler / worker contract (core logic)

```c
// wire = sequence of [u32 L][L bytes] ... [u32 0], round-major/thread-minor
// schedule:
uint dispatched=0, completed=0; bool term=false;
for (;;) {
    // try to feed each thread in round-robin (0x140015f70)
    if (!term) {
        t = rr_next(threads);
        slot = free_slot(T[t]);            // state==0 among 2 slots
        if (slot) {
            read_exact(f, &L, 4);
            if (L == 0) {
                term = true;
                if (dispatched == completed) return 0;
            } else {
                read_exact(f, slot->buf, L);   // MUST check L <= slot->cap
                slot->seq = dispatched++;
                slot->state = 1;
                T[t].cur = slot; T[t].status = 1;
                SetEvent(T[t].job_event);
            }
        }
    }
    // wait for any thread done event, write completed slot in sequence order
    wait_any_done();
    for each thread t with state==2 && slot_has_seq == next_to_write:
        slot = T[t].slot;
        write_output(ring_bytes_at(slot->pos, slot->out_len)); // slot+8/+0x0c
        slot->state = 0; next_to_write = (next_to_write+1) % ...;
    if (term && all dispatched blocks completed) return T.result;
}

// worker (0x140028a40): once at thread start:
state = alloc_state_and_models(); reset_models(); clear_dict_tail();
hs->rans = le32(H[0]); hs->ptr = H+4;        // H rANS state once per thread
if (ldmf) ldmf_init(state, T->blob, T->blob_len, max_slots, temp_path,...);
for (;;) {
    wait(T->job_event);
    if (T->status == 2) break;
    slot = T->cur; state->out_count = 0;
    // chunk loop:
    for (;;) {
        chunk = decode_chunk_header(state);   // 0x14003afc0 (H stream)
        if (chunk.type == 0x3f) {
            if (chunk.C == 0) break;          // end-of-block marker
            copy_raw_from_data_buf(chunk.C);  // advances slot->consumed
        } else {
            payload = slot->buf + slot->consumed;
            state->b38 = payload;
            slot->consumed += min(chunk.C, slot->cap - slot->consumed);
            core_lz_decode(state, chunk.B);   // 0x140029700 or 0x140037790
        }
        if (state->out_count >= slot->target) break;
    }
    slot->pos = state->pos; slot->out_len = state->out_count; // worker writes +8/+0x0c
    slot->state = 2; T->status = 0;
    SetEvent(T->done_event);
}
```

### 4.3 ldmf blob decode (bit-exact skeleton)

```c
// per-thread blob: state = le32(blob[0]); bytes = blob+4
// model buffer model (0x128a14) initialised exactly per 0x14003d330:
//   banks at 0x20,0x612f0,0xc25c0; fixed eab0 thresholds 0x123890;
//   e630 banks 0x1238d4,0x126174; maps A/B from 0x14000a716/0x14000a71e.
decode_prefix_ldmf(state, model, blob):
    f1 = f_2dc90(model+0xc25c0, ctx=0, mask=0xfff);
    f2 = f_2dc90(model+0xc25c0, ctx=0, mask=0xfff);
    f3 = f_2dc90(model+0xc25c0, ctx=0, mask=0xfff);
    f4 = f_2eab0(model+0x123890, mapA);
    allocate VM descriptors with capacity f1<<12;
    allocate values array with capacity f2<<12; hash entries max(f3,1)<<12;
    init history[0..0xffff] = {0,0,0}; idx=0; shift=f4;
    LD0=LD1=0; base=0; run=0; LD6=0; count=0; out_persistent[];

// called as needed by main decoder (while LD0 <= current output position):
run_descriptor_step(state, &LD):
    if (run != 0) {
        run--;
        hist[idx] = hist[(idx + LD44) & 0xffff];   // repeat
    } else {
        int b0 = bin14(model + LD6*2, shift=5);
        if (b0 == 0) {
            prev = (idx - 1) & 0xffff;
            A = f_2e160(model+0x20, bitlen(hist[prev].A), mask=0x3ff);
            B = f_2dc90(model+0x20, bitlen(hist[prev].B), mask=0xfff);
            C = f_2dc90(model+0xc25c0, bitlen(hist[prev].C), mask=0xfff);
            hist[idx] = {A,B,C};
            LD6 = table[LD6 + 0];       // table 0x14000a72e
        } else {
            int b1 = bin14(model+0x10, shift=5);
            if (b1 == 0) {
                int b2 = bin14(model+0x12, shift=2);   // 0=run, 1=flush
                if (b2 == 1) return FLUSH_COMMAND();   // flush current batch, return
                run = f_2eab0(model+0x123890, mapA);
                piv = f_2e630(model+0x1238d4, mapB, ctx=bitlen(run));
                LD44 = ~piv;
                hist[idx] = hist[(idx + LD44) & 0xffff];
                LD6 = table[LD6 + 8];
            } else { // b1 == 1: copy B
                prev = (idx - 1) & 0xffff;
                A = f_2dc90(model+0x20, bitlen(hist[prev].A), mask=0xfff);
                C = f_2dc90(model+0xc25c0, bitlen(hist[prev].C), mask=0xfff);
                hist[idx].A = A; hist[idx].C = C;
                piv = f_2e630(model+0x126174, mapB, ctx=0);
                hist[idx].B = hist[(idx + ~piv) & 0xffff].B;
                LD6 = table[LD6 + 0x10];
            }
        }
    }
    // bottom processing
    old = idx; idx = (idx + 1) & 0xffff;
    A=hist[old].A; B=hist[old].B; C=hist[old].C;
    base += A; LD42 = base;
    local58 = C + base;
    if (count == 0) { seg_base = base; max_high = local58; }
    local50 = dict_size + base + B;
    u24 = C + local50;
    out[count] = {base - seg_base, C, local50}; count++;
    LD8 = count;
    if (max_high <= base || (local58 - seg_base) > 0x7fff80) {
        LD2 = local58; LD3 = u24;
        return flush_batch(cond=true);
    }
    if (max_high <= local58) max_high = local58;
    if (u24_max < u24) { u24_max = u24; max_idx = count-1; }
    return CONTINUE;

// flush_batch (called on condition or b2==1 command):
flush_batch(LD, command):
    LD0 = max_high;
    total = max_high - seg_base;
    u18 = count - 1;
    LD40 = total;
    if (total != 0) {
        len = (total + 0xf) & ~0xf; vbase = vm_alloc(&VM, &len); // >0x90
        vid = alloc_values_id();
        LD41 = vid;
        values[vid] = (vbase & 0xffffffffff) | ((len & 0xffffff) << 40);
        for (k = 0; k < u18; k++) {
            {delta,C,local50} = out[k];
            lo = delta | (vid << 32);
            hi = C | ((k == max_idx) << 31);
            hash_insert(local50, lo, hi, shift);  // bucket=local50>>(shift&63)
        }
        // pipeline rewrite AFTER insertion:
        out[0] = {0, out[u18].C, out[u18].local50};
    }
    LD1 = best_entry_val (or 0);
    LD3e = 1;                 // next call starts count=1
    return FLUSHED;
```

### 4.4 ldmf match application in core LZ decoder

```c
if (cVar34 == 1 /* ldmf branch */) {
    while (LD0 <= current_pos) {            // save ring history to VM
        vm_addr = values[LD41].low40;
        src = ring_by_pos(LD0 - LD40);
        vm_write(vm_addr, src, LD40);       // ring -> VM (spill-aware address)
        run_descriptor_step(&LD);
    }
    if (current_pos < LD1) goto normal_token_loop;
    e = hash_entries[best_idx];
    len = e.hi & 0xffff;                    // match piece length (<=65535)
    va  = (values[e.vid].low40 + (e.lo & 0xffffffff)); // VM virtual address
    if ((va >> 23) < vm_evicted_pages)
        copy_via_temp_file(va, len);        // fseek(file, va); fread scratch; copy
    else
        copy_direct(slot_ptr[va>>23] + (va & 0x7fffff), len);
    current_pos += len;
    advance_best_entry_or_bucket(e, shift, &LD1);
}
```

---

## 5. Open questions / uncertainties

1. **[O] Exact ldmf VM allocation algorithm placement** (`FUN_1400283e0`): 8 MiB
   pages, 32-slot range table with u16 (min/max) 128-byte-unit bookkeeping, and a
   0x10000-int table are partially decoded. The observed 21 MiB stream's allocations
   are sequential at cumulative source offsets and match a simple bump allocator
   (confirmed by decoded values/low40 addresses), but the best-fit/reuse path for
   arbitrary streams (when multiple live pages/ranges share a slot) is not fully
   reconstructed. Also `vm_alloc` returns page base for a fresh page and prior end
   address for sequential allocations; exact behavior for the range table on reused
   slots needs targeted samples/REA-free emulation.
2. **[O] Exact encoder generation of f1..f4 and A/B/C entries** in
   `FUN_1400675c0` / encoder ldmf context `FUN_14006ce10` (we decoded decoder-side
   grammar and f4 formula; encoder-side f1..f3 hints and how `-lde/-ldl/-ldc` map to
   split choices are only behaviourally verified from blob differences).
3. **[O] Exact semantics of `entry.hi` bit 31 ("best" flag)** in decoder’s post-match
   VM bookkeeping (lines 1676–1740) and the differences between the two main decoders
   `0x140029700`/`0x140037790` in ldmf handling (they appear structurally identical in
   the ldmf branch; one uses `local_50`/`local_30` variants; WP6 to confirm).
4. **[O] Byte7 field upper bits**: decoder uses the full byte7 as `(byte7+1)*2MB`;
   WP3 observed only 0..7 due to encoder validation caps; whether any 8-bit value in
   corrupt streams can cause excessive allocation/crash beyond block buffer is handled
   by the original with trust/crash; loly must clamp.
5. **[H] mtt1 ldmf forcing** and **mtt1 thread-count reproducibility**: observed all
   mtt1 samples byte8=0 and no ldmf init in decoder mtt1 branch. The exact packer
   instruction clearing cfg ldmf in mtt1 validation was not pinpointed in the
   decompiled fragment (likely parser/normalization); any mtt1 stream with byte8 bit0=1
   would be ignored by decoder (blob read/skip logic in orchestrator only under
   `!mtt`), so loly encoder must force 0. mtt1 decoder thread count depends on
   `CLS.ini`/argv `MaxMemoryUsage`, `MaxThreadsUsage`, and the 2-byte global A; a loly
   decoder should document/replicate this for legacy compatibility or ignore it for
   modern CLI when possible (but the original mtt1 stream has no internal thread count
   tags, so block assignment must match the encoder’s block list—with mtt1 blocks are
   independent/inline, so a decoder can read and emit them in order with any number
   of worker threads as long as order is preserved; the original derived count only
   affects its own parallel output ordering, and blocks are ordered round-major).
6. **[H] First 256 bytes in ldmf21m**: decoded pipeline shows matches cover
   `[20 MiB, 21 MiB)` starting at 20 MiB (after fixing insertion-before-rewrite order),
   so full 1 MiB coverage is consistent; our earlier uncertainty about a 256-byte shift
   was an emulator order bug, now resolved. The exact encoder chunking of the 1 MiB
   into many pieces (mostly 8192-byte pieces) reflects match-finder/token interaction
   and `-ldl/-lde`; WP6/encoder will produce its own valid partition.
7. **[C] No checksum/CRC in container or blob**; malformed inputs must be bounds
   checked by loly (original trusts lengths and short reads, producing crashes/hangs/
   silent 0-byte outputs).

---

## Appendix A — key VAs and offsets (decoder unless stated)

| VA | role |
|---|---|
| `0x140013da0` | orchestrator: header parse, ldmf/mtt1 options, thread ctx allocation, scheduler dispatch |
| `0x140015f70` | mtt0 block I/O scheduler (records round-robin, 2 slots/thread, terminator u32 0) |
| `0x1400166b0` | mtt1 scheduler (inline `V,H,L,data` per block, one slot/thread) |
| `0x140028a40` | worker: state init, model reset, H rANS init, ldmf init, chunk loop, output slot update |
| `0x1400283e0` | ldmf VM: 8 MiB pages, RAM slots/maxslots, temp file eviction/read (`temp_<id>.ldmf`) |
| `0x14002d170` | ldmf descriptor state machine (blob fields/history/entries/flush) |
| `0x14002dc90` | 15-bit adaptive value decoder (32-symbol+16 escape+bit-tree) |
| `0x14002e160` | same as 2dc90, bit-tree node mask 0x3ff |
| `0x14002e630` | composite value decoder with MAP_B and two model banks (0x1238d4, 0x126174) |
| `0x14002eab0` | 16-symbol/MAP_A value decoder (escape map/raw bits) |
| `0x14003afc0` | chunk-header decoder (H stream: type, A/B/C, 0x3f raw/end) |
| `0x14003b430` | chunk size/value decoder |
| `0x14003b8a0` | per-thread state alloc/init (dict ring, model buffers, ldmf tables) |
| `0x14003c170` | worker cleanup (frees ldmf tables, VM slots, closes/deletes temp file) |
| `0x14003e430`/`0x14003edb0` | per-block model resets |
| `0x14003d330` | model buffer initialization (all ldmf model banks/target templates) |
| `0x140029700`/`0x140037790` | core LZ decoders with ldmf branch (`LD0`/`LD1`/VM copy) |
| `lolz_x64.exe 0x140001000` | encoder main: header pack, staging rounds, post-header, temp copy |
| `lolz_x64.exe 0x140002c30` | encoder option validation/clamps (dict, mtb, mtt1 block/dict combine) |
| `lolz_x64.exe 0x140044340` | encoder thread proc: block encode, H build, ldmf context append |
| `lolz_x64.exe 0x1400675c0` | encoder ldmf blob finalizer (backward rANS encoder) |
| `lolz_x64.exe 0x14006ce10` | encoder ldmf context init/reset |

The WP8 scratch scripts can reproduce every decoded value:
`python3 -I /mnt/IA_LAB/agentes/loly/work/wp8/parse_ldmf_blob.py <file.lolz> [--entries]`.
