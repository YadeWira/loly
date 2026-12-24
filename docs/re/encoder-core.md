# WP15 — lolz v22c4b packer: encoder core algorithm (blueprint for a compatible encoder)

Scope: static reverse engineering of the compressor `lolz_x64.exe`
(749 056 B, PE32+ x86-64, sha256
`1a70827ef4062f8bb744a4b9d944e13f9b48453970e3c910268bd276399c8d42`).
Inputs used: Ghidra pseudocode export
`/mnt/IA_LAB/agentes/loly/work/pseudo_pack/` (849 analyzer functions),
`objdump -d -M intel` disassembly, and the Wave-1/Wave-2 reports
(`encoder-options.md`, `stream-format.md`, `entropy.md`, `lz-core.md`,
`detect-models.md`, `ldmf-blocks.md`, `decoder-map.md`, `refdec-notes.md`).
Scratch (extracted tables, `dis.txt`): `/mnt/IA_LAB/agentes/loly/work/wp15/`.
No REA MCP, no Wine/oracle, no binary modification.  All addresses below are
**packer** image VAs (base `0x140000000`) unless prefixed `dec` (decoder
`cls-lolz_x64.exe`).  Confidence tags: **[C]** confirmed by code/constants/
empirical samples, **[M]** strongly indicated by code, **[H]** hypothesis or
open.

This document covers the *compression-side* algorithm.  The decoder is
documented in the other reports; where the encoder mirrors the decoder we
point to the decoder report instead of re-deriving the decoder grammar.

---

## 0. Executive summary

* The packer is a **single-pass, thread-per-stream compressor** built from
  three big cooperating pieces (all in the packer, not shared with the
  decoder binary):
  1. **Detection + segmentation** (`0x140044d70`, workers `0x140012580…`,
     `0x140003500…`): splits each block into contiguous segments
     `{u32 type, u32 aux, u64 length}`.
  2. **LZ optimal parser + matchfinders** (`0x140054040` DP parser,
     matchfinder thread `0x140042c70`, rolz worker `0x140043cf0`, ldmf
     worker `0x1400429f0` → `0x14003ae60/3ddf0/40420`), plus the
     **token/model encoder** (`0x14004c010`) that re-plays the parser tokens
     through the *same adaptive models* the decoder will use and records
     rANS events.
  3. **Chunk & framing layer** (`0x14004ae40` record driver, `0x14004ba50`
     chunk builder, `0x14004a560` chunk-header event encoder, `0x14004a9b0`
     value-tree encoder; `0x1400675c0` ldmf blob finalizer; main
     `0x140001000` and thread proc `0x140044340`).
* **Probability coding is "record-forward / encode-backward"**: every
  adaptive probability update is performed *forward* exactly as the decoder
  will perform it, and each coded decision is appended to an event vector as
  an 8-byte record `{u32 start; u16 freq; u16 scale_bits}`.  When a chunk
  (or the stream header, or the ldmf blob) is flushed, the event records are
  compressed in **reverse order** with a backward rANS encoder into the
  payload; the final rANS state (4 bytes LE) is prepended.  This is why the
  encoder can use the exact same adaptive model definitions as the decoder
  while emitting a backward-written bitstream.
* Three independent event/model families exist:
  * **LZ token payload events** (`E+0xb0` count / `E+0xb8` cap / `E+0xc0`
    ptr / `E+0xc8` heap), with the model buffers `E+0xd0` (base,
    `0xe5fe8`), `E+0xd8` (literal, `0x1b96c0`), `E+0xe0` (extra literal
    model for `-lm`, `0x992200`/`0x3420000`), `E+0xe8` (rolz,
    `(rd+0x2000)*2+0x9c4c2`), `E+0xf0` (DXT, `0x2a7c00`), `E+0xf8` (raw
    graphics, `0x207800`), and shadow copies at `E+0x130..0x158`
    (`0x140067460`, `0x14004ba50`).
  * **Chunk-header events** (`E+0x108` count / `0x110` cap / `0x118` ptr /
    `0x120` heap) with the header model buffer `E+0x100` (size `0x4a5c`),
    encoded to the `H` stream (`0x14004a560` records events; `0x140044340`
    encodes them at stream/block end).
  * **ldmf blob events** (local to `0x1400675c0`) with a `0x128a14` model
    buffer mirroring `dec 0xab8`.
* Model arithmetic/geometry is a **near-exact mirror of the decoder**:
  same base/offset formulas, same 14-bit/15-bit binary updates, same 16/8/32
  symbol CDF thresholds/targets and shifts, same `cm` mixing formula and
  context shifts (`8-bm`, `8-blo`, `8-bll`, `8-blr`, `8-bc`), same literal
  model offsets, same history/rep ring.  The decoder therefore stays in sync
  automatically; **an encoder cannot change the probability update arithmetic
  at all without breaking decoding** (it can only choose which tokens/events
  to send).
* The packer runs **N=mt stream threads** (`0x140044340`) on contiguous
  chunks of the input.  In default `mtt0` mode each stream owns one shared
  `H` header stream and one ldmf blob, and blocks are dispatched in
  round-major order.  `mtt1` makes blocks self-contained (inline `V+H` per
  block) and forces `ldmf=0`.  Output bytes definitely depend on `mt` and
  blocking in `mtt0`; in `mtt1` they should depend only on block size.
* `-ac` moves match-price calculation into the matchfinder thread
  (`0x140043380`) with a critical section; it is a concurrency optimisation
  and should not change the produced bytes (unverified against the oracle).
* The encoder-side code contains three near-identical ldmf matcher clones
  selected by `-lde` (`0x14003ae60/0x14003ddf0/0x140040420` via table
  `0x14008ede8`), and an undocumented/legacy rolz worker (`-rt`).  Several
  details remain open (exact detector classifiers, parser tie-break/DP
  weights, ldmf finalizer's f1..f3 source, exact `-x/-al/-fba/-fbb` intent);
  see §8.

---

## 1. End-to-end encoder pipeline

### 1.1 Main flow (`FUN_140001000`)

1. **CLI parse / validate** (`0x140002420`, `0x140002c30`; see
   `encoder-options.md`).  Validation clamps options and computes the 9-byte
   settings block fields from `config` (cfg base = main stack `rsp+0x23b8`,
   also `shared+0x1c8`).
2. **Banner + settings dump** (`0x1400023a0`, `0x140002f20`).
3. **Open input** (`fopen rb`, size into cfg+0x50) and **output** (`fopen wb`).
4. **Create staging temp file** `output_name + ".tmp"` (`strcat 0x14006fe60`,
   `fopen "w+b"` at `0x1400010ce`).  All compressed block records are
   written to `.tmp`; the true output is written in two phases (header first,
   then `.tmp` copied verbatim at `0x140002280..0x1400022da`, then `.tmp`
   removed at `0x1400022e4`).
5. **Pack + write 9-byte settings header** (`0x1400010df..0x1400011d8`,
   `fwrite(...,1,9,output)`): exact bit packing is in
   `encoder-options.md` §3.1 (default small-file magic `44 48 28 6e 1f 20 00 00 01`;
   byte 8 = `ldmf | gm<<1`).  Header fields come from the **validated** cfg;
   notably `-mtt1` has already forced `ldmf=0` inside validation.
6. **Allocate thread parameter array** (16×0x218-byte blocks on main's stack
   area `rsp + i*0x218`; each thread receives pointer `p = base+0x30`).
   Per thread:
   * `p+0x00` = shared-state pointer (contains cfg at `+0x1c8`);
   * `p+0x08` = one `VirtualAlloc(block_size)` buffer (payload destination);
   * `p+0x30` = input buffer pointer (`VirtualAlloc(block_size)`);
   * `p+0x38` read offset, `p+0x40` block length, `p+0x48` detector record
     byte count, `p+0x50` record capacity (init `0x100`), `p+0x58` record
     array ptr (`HeapAlloc 0x100`), `p+0x60` heap handle;
   * `p+0x14` dword block size? / `p+0x18` thread index / `p+0x1c` thread
     count (written from loop);
   * `p+0x20` event "block available" (`CreateEvent`), `p+0x28` event
     "block done";
   * `p+0x70..` zeroed stats/model counters;
   * `p+0x1d0` thread handle, `p+0x1d8` per-round block-descriptor pointer;
   * finalizer output fields at `p+0x1a0..0x1b8`, `p+0x1c0/1c8`, `p+0x204`.
   A descriptor pool `VirtualAlloc(rounds*16*mt)` is allocated for the block
   descriptor; `CreateThread(0x140044340)` per thread, priority -1.
7. **Dispatch loop (rounds)** (`0x140001303..0x1400018a1`):
   * For each round, read one block per thread from the input file into the
     thread's `p+0x30` buffer, fill the descriptor (`*p+0x1d8` points to a
     16-byte descriptor `{stream/file offset, ...}`), `SetEvent(p+0x20)`.
   * Wait on each thread's `p+0x28` done event **in thread order**, then
     write that block's result to `.tmp`:
     - `mtt0`: `u32 L` + `L` bytes (compressed block payload
       `p+0x08`/`p+0x10`);
     - `mtt1`: `u32 V` + `V` bytes (block's own `H`) + `u32 L` + `L`
       bytes payload.
   * Block sizes: full rounds give each thread `block_size` bytes (from cfg
     `mtb`); the final partial round splits the remaining `rem` across
     `S=mt` threads as `q=rem/S`, `r=rem%S`: **thread 0 gets q+r, threads
     1..S-1 get q** (code `0x1400015c9..0x140001654`, matches WP8).
   * When no input remains, after the last full/partial round main sends each
     thread one more "zero length" job (`p+0x40=0`); this terminates the
     threads and makes them finalize/emit `H`/ldmf.
   * `.tmp` ends with a single `u32 0` terminator; it is written once after
     all rounds.
8. **Post-header emission** (after all threads finish,
   `0x140001f5d..0x140002088`, details in `ldmf-blocks.md`):
   * `mtt1`: write one `u16 ceil(global_max_block_payload / 0x10000)` then skip
     per-stream header loop.
   * `mtt0`: for each thread `i=0..S-1`: if `ldmf`: `u32 N_i` + `N_i`-byte
     ldmf blob (`p+0x1c0/0x1c8`); then `u16 ceil(max_block_payload_i /
     0x10000)`; then `u32 table_len_i` + table bytes (`p+0x1a8/0x1b0`, block
     layout table built by the finalizer; see WP8 §3.2).
   * Then copy `.tmp` verbatim, delete it, close files, print stats/memory
     report (stats are informational only).

### 1.2 Per-thread block pipeline (`FUN_140044340`, `FUN_14004ae40`)

`0x140044340` is the worker thread.  In outline (C-ready):

```c
void encoder_thread(ThreadParam *p) {
    Shared *sh = p->shared;
    EncCtx *E = enc_ctx_create(0x40000, &sh->cfg, p->payload_buf, &sh->cs);
    Detector *det = cfg.dt ? detector_init(0x1683e88, &sh->cfg.dtflags, callbacks) : NULL;
    E->p = p; E->desc = &p->desc;          // E+0x1c0, E+0x1c8
    for (;;) {                             // outer: per stream / per block in mtt1
        enc_ctx_reset(E);                  // 0x14006ce10
        E->stats_flag = 0;                 // E+0x4d0
        if (det) detector_reset_worker_state(det);
        for (;;) {                         // inner: block loop
            wait(p->ev_work, INFINITE);
            len = p->block_len;
            if (len == 0) break;
            p->read_off = 0;
            if (!cfg.dt) { seg = {0x3e, 0, len}; nseg = 1; }
            else { detector_run(det); seg = p->recs; nseg = p->rec_bytes >> 4; }
            E->payload_cursor = 0;         // E+0x4c8
            encode_block(E, seg, nseg, len); // 0x14004ae40
            p->payload_len = E->payload_cursor;
            if (!E->mtt) { SetEvent(p->ev_done); continue; }
            if (len == 0) goto finalize;
            flush_headers(E);              // 0x14004a560(type=0x3f,0,0,0) + rANS(H)
            teardown_model_workers(E);     // mtt1: each block is independent
            SetEvent(p->ev_done);          // outer loop re-inits E (0x14006ce10)
        }
        break;
    }
    finalize:                              // LAB_140044909
    if (E->ldmf) {
        p->ldmf_entries++;                 // append {total,total,0} closing triple
        sort = ldmf_sort(E+0x340, &E->entries, f4 = max(0,bitlen(E+0x418)-16)); // 0x14006b2b0
        p->blob_len = ldmf_finalize(p, sort, E->entries.count, &p->out, f4);   // 0x1400675c0
    }
    if (det) detector_destroy(det);
    enc_ctx_free(E);  SetEvent(p->ev_done);
}
```

Details added/confirmed by the pseudocode:

* **E context creation** `0x140066800` (553 lines) reads cfg and fills
  `E+0x1e8..0x257` (table in §1.3), allocates the big buffers, the two
  `0x8a0`-entry code-length/weight tables, model tables, and calls
  `0x140067460` twice to allocate working model buffers `E+0xd0..0xf8` and
  shadow copies `E+0x130..0x158`.  On `-ac` it also allocates `E+0x50`
  (`0x364ca`), `E+0x51` (`n*0xa0014`), `E+0x52` (`n<<0x12`) and the
  critical section `E+0x53` (byte `0x298`) for the price precompute.
* **Thread reset** `0x14006ce10`: zeroes `E+0x2c0..0xcd8` (parser state),
  sets parser geometry (`E+0x2f0 = tt*0x7c`, `E+0x330` context row pointer
  etc), resets the chunk-header model (`E+0x100`) to its template, and
  starts/recreates the auxiliary worker threads (see below).  It also calls
  `0x14006d5d0` which **resets all working model buffers** (`0xd0..0xf8`) to
  the decoder-identical initial thresholds/weights.  In `mtt0` this happens
  once per stream; in `mtt1` the outer loop repeats it per block (each block
  independent).
* **Auxiliary workers started by `0x14006ce10`**:
  * if `rt < 2` (`E+0x1fc`): LZ matchfinder thread `0x140042c70` on context
    `E+0xad8` (thread param block at `param_1+0x15b`);
  * if `rt != 0`: rolz matchfinder thread `0x140043cf0` on `E+0xb78`
    (`param_1+0x16f`);
  * if `ldmf != 0` (`E+0x1f4`, offset 500): ldmf matcher thread
    `0x1400429f0` on `E+0xc18` (`param_1+0x183`).
  Each worker has its own event/critical section and two ping-pong result
  buffers.  Cleanup of these workers is in `0x140044340` lines 229-281 (a
  handshake via events/critical sections).
* **Block encode** `0x14004ae40(E, records, count, total_bytes)`:
  1. Sets `E+0x4c8`/payload cursor to 0.
  2. Iterates the detection record list `{u32 type, u32 aux, u64 len}`.
     For each: updates a per-type stats counter (`E+0x4d8 + 16*type`); selects
     the model context list pointer `E+0x338` (`0x14004ae40:91-103`):
     `dt==0` → `0x14008f1f0` (IDs `0x0f..0x1e`); else
     `0x14008f100 + min(type,0x24)*16` (16 IDs per row; see WP7); also
     copies `0x14008eef0[type]` (position-mask mirror of decoder `5a98`)
     into `E+0x308` (byte) when `type < 0x25`.
  3. Copies the segment input into the dictionary/window ring buffer
     (`E+0` base, offsets/limits tracked at `E+0x15c`/`0x170`/`0x184`, ring
     copy in `0x8000`-byte pieces through `memcpy` helper `0x140070290`;
     wrapping uses negative dictionary-delta arithmetic).  It also feeds the
     matchfinder workers via the input position `E+0x2c0`/`E+0x2c8`.
  4. Splits each record into **sub-blocks** of at most `0x8000` output bytes
     (`uVar12=0x8000`; record length clamped to `0x7ffffff0`), for each
     sub-block:
     * `E+0x15b` (mf context current slot selection) picks the ping-pong
       match candidates: `E+0xcb8` (LZ), `E+0xcc0` (rolz), `E+0xcc8` (ldmf);
     * sets `E+0x2e8 = (E+0x203 != 0)` (the `-ac` sync flag) and
       `E+0x201 = E+0x308` (current position mask);
     * calls `0x14004ba50(E, block_ptr+pos, sub_len, prev_type, prev_aux,
       last_flag)` for the previous sub-block (the loop defers the call so it
       knows the next sub-block/last flag), then advances input position;
     * updates last/type/aux and stats.
  5. At segment end injects the end marker chunk header (the driver calls
     `0x14004ba50` with `last_flag=1` at the end of the record loop and
     `0x140044340` adds the final `type=0x3f, len=0` header via
     `0x14004a560(E,0,0x3f,0,0,0)` in `flush_headers`).
  6. Records per-type byte counts and calls `0x140066160` for progress/UI
     stats.
* **Chunk builder** `0x14004ba50` (232 lines, see §3.5): snapshots models and
  rep/state into shadow buffers, calls the token coder `0x14004c010`, and
  either accumulates the coded sub-block into a pending chunk (merging
  sub-blocks of the same segment) or flushes (rANS-encode token events →
  `0x14004a560` chunk-header event + payload copy into `E+0x128`) and, if
  coding did not beat raw bytes or limits exceeded, restores the model/state
  snapshots and emits a raw `type=0x3f` chunk.
* **Token coder** `0x14004c010` (loop body `0x14004c034`, return at
  `0x14004e35c`): while remaining bytes > 0 calls parser `0x140054040` to get
  a parsed byte count and a token-node list at `E+0xcd8`, walks the chosen
  token chain, updates the adaptive models, appends rANS events to
  `E+0xb0..0xc8`; at the end backward-rANS-encodes new events into `E[1]`
  buffer (`E[1]`, cap `E+0x10=0x40000`, growing) and returns the compressed
  length (leaving `E+0x320`/`E+0x318`/`E+0x31c` pending counters).
* **Finalize / H build** (thread proc lines 136-227 and
  `LAB_140044909`): after the stream/block completes, adds chunk header
  `type=0x3f, f1=0, f2=0` via `0x14004a560(E,0,0x3f,0,0,0)` and backward
  rANS-encodes the header event vector `E+0x108` into `E[1]` buffer; stores
  the resulting `H` pointer/length into the thread param (`p+0x1a8/0x1b0`
  area); accumulates per-type stats; ldmf finalizer `0x1400675c0` builds the
  blob into `p+0x1b8` struct (`p+0x1c0` ptr, `p+0x1c8` len, returned len
  stored at `p+0x204`).

### 1.3 Data structures (packer `E` context and thread param `p`)

`E` is the per-thread encoder context returned by `0x140066800` (pointer
stored in `E[0x38]` = `E+0x1c0` in many functions; big because it includes
the parser arena and auxiliary worker contexts).  Known layout:

| offset (bytes) | size | meaning |
|---|---:|---|
| `E+0x000` | ptr | dictionary/window buffer `VirtualAlloc(2*dict_bytes + 0x18000)` (`0x140066800:208`) |
| `E+0x008` | ptr | `0x40010`-byte work buffer (also `H`/header encoding buffer; grown via `E+0x24` heap) |
| `E+0x010` | u32 | capacity `0x40000` of `E[1]`/`E+0x008` buffer |
| `E+0x018` | ptr | LZ MF hash table (65536 `u32`, `0x40000` bytes) |
| `E+0x020` | ptr | LZ MF BST/link table (`8*dict_bytes` bytes; two `u32` per position) |
| `E+0x028` | ptr | rolz auxiliary structure (`0x4000408` bytes) |
| `E+0x030..0x068` | | LF/rolz tables (`E[5]`, `E[6]`, etc.) |
| `E+0x070..` | | LZ/rolz table arrays (code-length tables etc.) |
| `E+0x0b0` | u64 | token event count |
| `E+0x0b8` | u64 | token event capacity (init `0x40000`) |
| `E+0x0c0` | ptr | token event array (init `HeapAlloc 0x200000`) |
| `E+0x0c8` | handle | heap handle for token events |
| `E+0x0d0` | ptr | working model buffer A (base, `0xe5fe8`) |
| `E+0x0d8` | ptr | working literal model buffer (`0x1b96c0`, iff `lm<3`) |
| `E+0x0e0` | ptr | working extra literal model (`0x992200` for lm 1/3, `0x3420000` for lm 2/4) |
| `E+0x0e8` | ptr | working rolz model (`(rd+0x2000)*2+0x9c4c2` iff `rt!=0`) |
| `E+0x0f0` | ptr | working DXT model (`0x2a7c00`) |
| `E+0x0f8` | ptr | working raw-graphic model (`0x207800`) |
| `E+0x100` | ptr | working chunk-header model (`0x4a5c`) |
| `E+0x108/0x110/0x118/0x120` | | chunk-header event vector: count/cap/ptr/heap (init cap `0x40000`, ptr `0x200000`) |
| `E+0x128` | ptr | payload accumulation buffer (points to `p[1]` block buffer; cursor `E+0x4c8`) |
| `E+0x130..0x158` | ptrs | shadow copies of `0xd0,0xd8,0xe0,0xe8,0xf0,0xf8` model buffers (allocated by `0x140067460`) |
| `E+0x160` | u32 | saved model state byte (from `E+0x2dc`) for rollback in `0x14004ba50` |
| `E+0x164..0x1b4` | qwords | saved rep/history (`E+0x470..0x4c8`) for rollback |
| `E+0x1c0` | ptr | thread param `p` |
| `E+0x1c8` | ptr | `&p[0x30]` input/record descriptor |
| `E+0x1d0` | u64 | input file size (from cfg+0x50) |
| `E+0x1e0` | u64 | total compressed bytes stat |
| `E+0x1e8` | u32 | `dict_code << 24` (dictionary bytes) |
| `E+0x1ec` | u8 | `cm` |
| `E+0x1ed` | u8 | cfg+0x05 internal flag (default 1; header bit29) |
| `E+0x1f0` | u32 | `rd_code*0x800 + 0x800` |
| `E+0x1f4` | u8 | `ldmf` |
| `E+0x1f5` | u8 | `ldl` (5..12) |
| `E+0x1f6` | u8 | `lde` (0..2) |
| `E+0x1f8` | u32 | `-ldc` derived: `ldc? 1<<((ldc+31)&31) : 0`, capped `0xff` |
| `E+0x1fc` | u8 | `rt` |
| `E+0x1fd` | u8 | `lm` |
| `E+0x1fe` | u8 | `dmX` |
| `E+0x1ff` | u8 | `dmY` |
| `E+0x200` | u8 | `gm` |
| `E+0x201` | u8 | position-context mask `(1<<pc)-1` (overwritten per chunk from mask table) |
| `E+0x202` | u8 | `8-bm` |
| `E+0x203` | u8 | `ac` |
| `E+0x204` | u8 | `8-blo` |
| `E+0x205` | u8 | `8-blr` |
| `E+0x206` | u8 | `8-bll` |
| `E+0x207` | u8 | `8-bc` |
| `E+0x208` | u8 | `dt` |
| `E+0x209` | u8 | `mtt` |
| `E+0x20a` | u8 | thread count `mt` |
| `E+0x20c` | u32 | block size bytes `((mtb_code+1)<<21)` |
| `E+0x210` | u8 | cfg+0x28 internal flag |
| `E+0x211` | u8 | `x` |
| `E+0x212` | u8 | `al` |
| `E+0x213` | u8 | `fbb > fba` flag |
| `E+0x220` | u64 | `max(fba,fbb)` |
| `E+0x228` | u64 | `tt` |
| `E+0x230` | u64 | `mc` |
| `E+0x238` | u64 | `rmc` |
| `E+0x240` | u64 | `1<<os` |
| `E+0x248` | u64 | `1<<oh` |
| `E+0x250` | u32 | `7` if cfg+0x05==0 else `0x16` |
| `E+0x260/0x268/0x270/0x278` | | byte scratch vector used by literal/match price routines (len/cap/ptr/heap, init cap `0x10000`, ptr `0x10000` bytes) |
| `E+0x280` | ptr | model snapshot used by `-ac` pricing (`0x364ca` bytes; `0x140042c70/43cf0` copy `E+0xd0` here) |
| `E+0x288` | ptr | `-ac` precomputed price table |
| `E+0x298` | CS | critical section for `-ac` (allocated at `E+0x53` qword) |
| `E+0x2c0` | ptr | current block base pointer |
| `E+0x2c8` | u64 | current input position within block |
| `E+0x2d0` | u64 | dictionary offset/wrap reference (MF/parser) |
| `E+0x2d8` | u32 | last output byte |
| `E+0x2dc` | u32 | current model-state slot (0..15) |
| `E+0x2e0` | ptr | parser arena end pointer |
| `E+0x2e8` | u8 | `-ac` wait flag |
| `E+0x2f0` | u64 | parser row stride = `tt*0x7c` |
| `E+0x2f8` | u64 | chunk start position (for position-context mask) |
| `E+0x300` | ptr | current context-row pointer? (used in `-ac`/parser) |
| `E+0x308` | u8 | per-chunk type mask copied to `E+0x201` |
| `E+0x318` | u32 | pending chunk payload bytes (accumulated) |
| `E+0x31c` | u32 | pending chunk output bytes (accumulated) |
| `E+0x320` | u64 | pending token event cursor |
| `E+0x328` | u32 | header model previous chunk type |
| `E+0x32c` | u32 | header event count/stat (`+=6` per header) |
| `E+0x330` | ptr | current context row (chunk type row, 16 bytes) |
| `E+0x338` | ptr | current model-ID context list (16 bytes) |
| `E+0x340..` | | ldmf encoder state (`L`), see §5 |
| `E+0x3d8` | u64 | ldmf history-entry count (array at `E+0x3e8`, cap `E+0x3e0`, heap `E+0x3f0`) |
| `E+0x3f8/0x3fc` | u32 | ldmf entry counters (used for merging/limits) |
| `E+0x470..0x4c8` | u32[22] | rep/distance history mirror of decoder `state+0..0x54` (22 values, distance-1) |
| `E+0x4b4..0x4c0` | | overlap with history[17..20] (`E+0x470+17*4`); written by new-match cases |
| `E+0x4c8` | u32 | payload accumulation cursor into `E+0x128` buffer |
| `E+0x4d0` | i32 | verbose/stat counter enable (`0x140044340` clears it each reset; many routines increment `*_stats` when nonzero) |
| `E+0x4d8..` | | per-chunk-type + per-context statistics counters |
| `E+0xcb8` | ptr | current LZ matchfinder candidate buffer (ping-pong from `E+0x15f` slot) |
| `E+0xcc0` | ptr | current rolz candidate buffer (`E+0x173` slot) |
| `E+0xcc8` | ptr | current ldmf candidate buffer (`E+0x187` slot) |
| `E+0xcd8..` | 124-byte nodes | parser DP node arena; `tt*124*((1<<oh)+1)` bytes + `0x151c` prefix (`0x140066800:145`) |
| `E+0xad8..` | | LZ MF worker context (flag, block pos, events, ping-pong buffers) |
| `E+0xb78..` | | rolz worker context |
| `E+0xc18..` | | ldmf worker context |

Some of the high offsets (`0x300`, `0x338`, worker contexts) are inferred from
usage rather than named; see §8.  Worker contexts overlap/are laid out
contiguously after the parser arena (they are addressed via qword indices in
the pseudocode, e.g. `E[0x15b]` = `E+0xad8`).

### 1.4 Function map (encoder side)

| group | function VAs | role | confidence |
|---|---|---|---|
| CLI/main | `0x140001000`, `0x140002420`, `0x140002c30`, `0x140002f20`, `0x1400032c0` | main, parse, validate, settings, stats | C |
| context | `0x140066800`, `0x140067460`, `0x14006d5d0`, `0x14006c890` | E init/alloc, model buffer alloc ×2, model reset, cleanup | C/M |
| thread | `0x140044340` | worker thread, block loop, H/build, ldmf finalize | C |
| block/segment | `0x14004ae40`, `0x14004ba50`, `0x14004c010` (`0x14004c034` body), `0x140054040` | record driver, chunk builder, token coder, optimal parser | C/M |
| matchfinders | `0x140042c70` (LZ), `0x140043cf0` (rolz), `0x1400429f0` + `0x14003ae60/3ddf0/40420` (ldmf), `0x140043380` (`-ac` price) | candidate generation | C/M |
| chunk header | `0x14004a560`, `0x14004a9b0` | chunk header event encoder + value-tree encoder (inverse of dec `0x14003afc0`/`0x14003b430`) | C |
| probability helpers | `0x1400538f0` (16-sym match-class, cm mix), `0x140053e20`/`0x1400514e0`/`0x140052d30`/`0x140052f40`/`0x14004fba0` (binary14 event+update variants), `0x140064c30`/`0x140065370`/`0x14004e400`/`0x14004e610`/`0x140064530`/`0x1400648f0`/`0x140065590` (literal decisions/nibbles), `0x140053150`/`0x1400534a0` (class-11 slots), `0x1400623a0` etc. (DXT/raw) | model updates + event append | C/M |
| match token encoders | `0x140062d80` (+`0x140063260/63a90/641e0`), `0x140062980`, `0x1400538f0`, `0x140051370/51420` | classes 1/2/3, reps, class11, mix weights | C/M |
| price/cost | `0x14005a7f0`, `0x14005ab40`, `0x14005b020`, `0x14005b360`, `0x14005ba40`, `0x14005ce60`, `0x140059ad0`, `0x14005a040`, `0x140059ef0`, `0x14005a5b0`, `0x14005a6e0`, `0x14005f860`, `0x140060460`, `0x140061210`, `0x14005c3c0`, `0x14005c7e0`, `0x14005ca10`, `0x1400599f0` | DP price functions using `0x14008fa60` price table | C/M |
| detection | `0x140022290/22b00` (init/destroy), `0x140044d70` (driver), `0x140042b00/42b70/42bc0` (callbacks), `0x140047ba0` (propagation helper), classifier workers `0x140012580/12850/12ac0/12d50/12ff0`, `0x140003500/6830/9d00/d1c0`, `0x1400106b0/110d0/11b00`, `0x140019760…1b7c0`, `0x14001d560`, `0x140013280`, `0x14001c440`, … | segmentation / classification | C/M (per WP7) |
| ldmf | `0x14006ce10`, `0x14006d5d0`, `0x1400429f0`, `0x14003ae60/3ddf0/40420`, `0x14003d500`, `0x14003d6b0`, `0x14006b2b0`, `0x1400675c0`, `0x140069150`, `0x140069c10`, `0x14006ae00`, `0x140069600`, `0x14006a320/6a5e0`, `0x14006ac20`, `0x14006b130`, `0x14006ded0` | long-distance MF + blob finalizer + sort + sub-encoders | C/M/H |

---

## 2. Matchfinding and optimal parsing

### 2.1 LZ matchfinder worker `FUN_140042c70` [C/M]

Started by `0x14006ce10` when `rt<2` (one per encoder thread).  It consumes
one job per ping-pong slot: `{block_start, position, remaining, cycles_limit,
region_len}` and writes a per-position candidate list into its slot buffer
(`E+0xcb8` points to the current slot on the parser side).

* **Hash table** `E+0x18` (base `E[3]`, `0x40000` bytes = 65536 × u32):
  indexed by the **exact 16-bit little-endian value** of the next two bytes
  at the current position (`uVar29 = *(u16*)(input+pos)`).  The entry holds
  the most recent position (or `0xffffffff`).  No multiplicative hash: this
  is a 2-byte literal hash.
* **BST/link table** `E+0x20` (base `E[4]`, `8*dict_bytes` bytes): two `u32`
  per input position (`puVar26 = base + pos*8; puVar17 = puVar26+1`).  They
  are the left/right child links of a **binary search tree per 2-byte
  bucket**, ordered by comparing bytes past the shared 2-byte prefix (match
  extension compares 8 bytes at a time, capped at `0x1000` bytes).
* **Chain budget**: `lVar28 = E+0x230` (`-mc`, default 128) caps the number
  of nodes visited per position (`lVar28--; if 0 break`).  For a candidate
  distance `d = (pos - prev) - 1`, the minimum accepted match length is
  distance-dependent (`0x140042c70:171-179`, also visible in the `-ac`
  precompute `0x140043380:104-112`):
  - `d < 0x40` → min len 2;
  - `d < 0x80020` → min len 3;
  - `d < 0x1000000` → min len 5;
  - otherwise → min len 6.
* **Output candidate buffer format** (ping-pong pair; slot selection via
  `E+0x15b`/`E+0xcb8`):
  ```c
  struct MatchList {
      u32 count;       // number of candidates
      u32 big_flag;    // set to 1 if a match length >= E+0x220 (maxfb)
      struct { u32 len; u32 dist_minus1; } c[count];
  };
  ```
  Candidates are appended only when `new_len >= best_len_so_far` and
  `new_len >= min_len(d)`; lengths are therefore non-decreasing.  When a
  candidate reaches `0x1000` bytes the loop stops early and the result is
  capped (`0x140042c70:186-194`).  The parser at `0x140054040:426-430` also
  inspects `count`/`big_flag` (it may skip to the tail entry when
  `big_flag==0`; exact semantics [H]).
* **Ping-pong and synchronization** (`0x14006ce10:62-83`): the MF context has
  two buffers (`0x200000` bytes each initially, grown by `HeapReAlloc` to
  `mc*0x800` bytes per block job), an event and a critical section.  In
  `0x14004c010:155-161`, if `E+0x2e8` (set by `0x14004ae40` from `E+0x203 =
  ac`) is nonzero, the token coder spin-waits on `E+0xb28`, enters
  `E+0x298`, and clears `E+0x2e8` — the `-ac` handshake.

#### Rolz worker `FUN_140043cf0` (`rt != 0`) [M/H]

* Uses `E+0x238` (`-rmc`, default 256) as chain budget and `E+0x230` (`-mc`)
  for buffer sizing (`mc*0xc00` bytes per block slot).
* For each byte value 0..255 it keeps a ring of recent positions
  (`E+0x1f0 = rd_code*0x800+0x800` entries; ring arrays in `E+0x28`-based
  storage, 12-byte entries `{pos, len/arg, dist/prev?}`), indexed by bytes at
  distance `1..`; it writes the same `{len,dist}` candidate list format into
  the rolz ping-pong slot (`E+0xcc0`).  `-rt1` enables both LZ and rolz
  workers; `-rt2` skips the LZ worker (see §7).  WP6 maps rolz matches to
  class 11 with model buffer `E+0xe8`; the encoder rolz path is barely
  exercised in the original and marked [M]/[H].

### 2.2 ldmf matcher worker `FUN_1400429f0` → 3 clones [M]

Started when `E+0x1f4` (`ldmf`) != 0.  It dispatches via
`PTR_FUN_14008ede8[E+0x1f6]` (`-lde`):

| `-lde` | function | notes |
|---:|---|---|
| 0 | `0x14003ae60` | default |
| 1 | `0x14003ddf0` | clone, slightly different search/threshold constants (e.g. `128` extra const) |
| 2 | `0x140040420` | clone |

All three consume the same interface `(E, L=E+0x340, block_start_offset,
worker_ctx, out_buf, block_len)` and write ldmf triples/entries.  See §5.

### 2.3 Optimal parser `FUN_140054040` [C/M]

Signature `int parse(EncCtx *E, u64 remaining, int rt)`; returns the number
of bytes consumed in this parse call (normally a slice up to `1<<os`/`1<<oh`).
It reads the input via `E+0x2c0 + E+0x2c8` (current block pointer/offset),
the context rows `E+0x330`/mask `E+0x201`, and the three candidate pointers
`E+0xcb8/0xcc0/0xcc8`.  Main structure:

1. **Window setup** (`0x140054040:358-390`):
   * `hard = min(remaining, E+0x248 = 1<<oh)`;
   * `soft = min(hard, E+0x240 = 1<<os)`;
   * parser row stride `E+0x2f0 = tt*0x7c`; arena starts `E+0xcd8` with
     `(1<<oh)+1` position rows of `tt` 124-byte nodes; resets nodes up to the
     soft window to `0xffffffff`;
   * copies last byte `E+0x2d8` into `local_1b0`; rep/history state
     `E+0x470..0x4c8` is read and snapshotted into nodes.
2. **Forward DP loop** over positions (`local_50` input pointer; `local_90`
   current row; `local_1f8` bytes/tokens counter; `local_190` remaining
   window): for each position it loops `while (uVar31 < E+0x228)` (tt path
   arrivals) over the current row's nodes.  For each reachable node
   (`price != 0xffffffff`) it computes the cost of every possible next token
   and relaxes (inserts sorted by price) into the destination row at
   `pos+len` (node arrays are kept sorted by price; insertion shifts nodes in
   a row — the many 124-byte copies in the pseudocode).
3. **Candidate types evaluated at a position**:
   * **Literal**: primary model price `0x14005a7f0` (`lm=0` and fallback)
     plus `-lm` alternate prices `0x14005b020` (lm=1/3) or `0x14005ab40`
     (lm=2/4) when `lm!=0`; this produces node kinds 0 (primary) and 1
     (alternate).  Byte value comes from `*(input)`.  Literal price uses
     current context id `local_a8` (= `row[phase]`, 0..0x48), `rep0` source
     byte, last byte, model state `E+0x2dc`.
   * **Matches**: iterate the LZ candidate list at `E+0xcb8` for all
     `{len,dist}` entries and additionally the special candidate sets: rep
     matches (from history `E+0x470..` compared via `0x14005c3c0/0x14005c7e0/
     0x14005ca10` and `0x14005ce60`), class 1/2/3 prices for new matches
     (using `0x140062d80`-equivalent pricing paths), class 11 (rolz) prices
     when `rt!=0`.  A match relaxes the destination node with price = current
     price + token price; node kind = 2 (new match class 1/2/3), 5 (rep class
     0/4..10/12..15), 3 (class 11), etc.; length in node `+6`, arg1 (`+8`) =
     dist/rep index, arg2 (`+0x10`) = extra/aux.
   * **Long-distance ldmf matches**: when an ldmf descriptor/candidate is
     active (`E+0x348 != 0` / `local_1d0 = E+0xcc8`), evaluates the
     dictionary-range match price and emits node kind 4 with source/dest
     info in `+8/+0x10` and length `+6` (see §5.4).
   * **Special model symbols** (states 0..8): switch on
     `DAT_14008f380[context_byte]` (encoder mirror of decoder `5ac0`: 99
     sentinel or 0..13).  For cases 0..8 it computes the price of decoding
     the corresponding special symbol (DXT5 alpha endpoints, DXT5 alpha
     indexes, DXT color endpoints, DXT color indexes, DXT3 alpha, raw
     8/16/24/32) and creates node kinds `8..16` (`state+8`) with the required
     fixed byte length (1/2/3/4/6/8); source/context values are read from the
     ring/previous rows per `dmX`/`dmY`/`gm` options.
   * **Compound internal nodes** (kinds 6/7): parser can create nodes stored
     with data in the byte scratch buffer `E+0x270`; before returning it
     **expands** any node with `(kind & 0xfe)==6` into a chain of sub-nodes
     (`0x140054040:3715-3755`, sub-kinds 2 or 5 depending `bVar4==6`, using
     a length-code table at `0x14008ef4f`), so the token coder only sees
     kinds 0/1/2/3/4/5/8..16.  The exact meaning of kinds 6/7 (likely
     compact rep/literal-run aggregates) is open [H].
4. **Backtracking / output**: nodes carry state snapshots (model/history/
   context) so each candidate position can be extended with correct contexts.
   When the parser returns, the chosen chain is represented by nodes at the
   current row; `0x14004c010` walks `local_90` via node links and consumes
   tokens in order.  Key node fields observed: `+0`=u32 price, `+4`=byte
   context/state, `+5`=kind, `+6`=u16 len, `+8`=arg1, `+0x10`=arg2,
   `+0x18..0x73`=model/context snapshot, `+0x74`/`+0x7c`=link/placement [M].
5. **Option hooks**:
   * `-tt` (`E+0x228`): max arrivals per position (`do … while (uVar31 <
     E+0x228)` at `:3692`).
   * `-oh` (`E+0x248=1<<oh`): hard lookahead/row count; `-os`
     (`E+0x240=1<<os`): soft window reset limit.
   * `-x` (`E+0x211` → `local_d8`): slow/extra parser mode; consulted at
     `:1801,2123,2279,2333,2380,2709,2870,2974` to enable additional
     relaxation/lookahead branches.
   * `-al` (`E+0x212`): consulted at `:540`; if nonzero the parser takes the
     alternate literal-cost path (`LAB_140054568`) before considering the
     primary literal node.
   * `-fba/-fbb` (`E+0x220`=max, `E+0x213`=`fbb>fba`): `:3408`, `:3659`,
     `:3684`; when `fbb>fba`, a candidate with `MatchList.big_flag != 0` and
     long `uVar30` rolls back the parser position by `uVar30-1` (forcing a
     long-match shortcut), while `E+0x220 != 0` stores `local_1d8 = uVar30`
     for the next position; exact intent [H].
   * `-pc` (`E+0x201=(1<<pc)-1`) is used for the position phase when the
     chunk type does not override the mask via `0x14008eef0`.

### 2.4 Price functions and cost table [C/M]

All price routines are deterministic integer sums of lookups into the
**price table at `0x14008fa60`** (8192 `u16` entries, mirror of decoder
`0x140005e60`; values roughly scaled -log2(p)).  Typical pattern
(`0x14005ab40:130-141`, `0x1400538f0`, `0x14005b360`):

```c
price += price_tab[ (uint16_t)(C[k] - C[k-1]) >> 2 ];  // 16-sym model
price += price_tab[ (uint16_t)(0x4000 - p) >> 2 ];     // binary 14-bit
```

(with `>>2` or `>>3` variants depending on precision; models are read without
updating them — prices are computed from current model state).  The price
functions split by model family:

| function | what it prices |
|---|---|
| `0x14005a7f0(E, ctx, ctx2, state, rep0s, last)` | primary literal cost (uses `E+0xd0`/`E+0xd8` base/literal models; cm=0 vs cm=1 formulas) |
| `0x14005b020`, `0x14005ab40` | literal cost for `lm` 1/3 and 2/4 (extra model `E+0xe0`) |
| `0x14005b360` | match-class symbol cost (A/B/W models, cm mixing) |
| `0x14005ba40`, `0x14005ce60` | compound literal/match token cost (token decisions + literal/match models; also write byte scratch/context snapshots into `E+0x260` and model state) |
| `0x14005c3c0`, `0x14005c7e0`, `0x14005ca10` | match-distance/length price for class 1/2/3 and rep slots |
| `0x140059ad0`, `0x14005a040`, `0x140059ef0`, `0x14005a5b0`, `0x14005a6e0`, `0x14005f860`, `0x140060460`, `0x140061210` | special-state (DXT/raw) model prices |
| `0x1400538f0` | updates a 16-symbol model while appending event; also used for **encoding**, not pure price |
| `0x140051370`, `0x140051420` | weight adaptation helper for 16-symbol model |

The price table is also used in special models (`0x14005ce60:543…`, DXT/raw
predictors) to compare candidate predictors; exact extras are in WP7 §3.

### 2.5 Token kinds ↔ decoder classes [C/M]

`0x14004c010` switches on the parser node's `kind` byte (`node+5`).  The
mapping mirrors the decoder token grammar (`lz-core.md` §5):

| kind | parser-produced when | encoder handling | decoder equivalent |
|---:|---|---|---|
| 0 | primary literal (lm=0..2) | `0x140064c30`: calls `0x140065370` (token binary decisions bit0=0/bit1=0 where applicable + update), then literal nibble model encoder (`0x14004e400` / `0x140065590` etc); advances 1 byte; state `a260` (`0x140093c60`) | literal (bit0=0, bit1=0) |
| 1 | alternate literal (`lm` 1..4) | `0x140053e20` (token decision: writes b0=0; for non-sentinel contexts it then writes a second event with start=p,freq=0x4000-p, i.e. b1=1 as read by the decoder's special branch — see open issue in §8; observed only for non-default lm) + `0x14004e610`/`0x140064530`/`0x1400648f0` literal models; advances 1 byte; state `a260` | literal variant (unverified) |
| 2 | LZ new match candidates (`E+0xcb8`) | `0x140062d80`: encodes class 1 (len=2), class 2 (len=3/4), class 3 (len≥5); uses `0x1400538f0` class symbol + `0x140063260`/`0x140063a90`/`0x1400641e0`; updates rep ring `E+0x4b4..`; state `a270` (`93c70`) | classes 1/2/3 |
| 3 | rolz match (`rt!=0`) | `0x1400538f0(...,11)` + `0x140053150` (length) + `0x1400534a0` (distance-slot, `b68` `E+0xe8`); state `a270` | class 11 |
| 4 | ldmf long-distance match (see §5.4) | appends/merges triple `{u64 A,u64 B,u32 C}` into `E+0x3d8` (`0x18` stride); advances by len; state `a2b0` (`93cb0`); **emits no LZ event** | ldmf branch / automatic long match |
| 5 | rep match candidates | `0x140062980`: class 0 (len=1), classes 12..15 (len=2, rep slot) or 4..10 (len≥3; class 10 selector at `b50+0x364ca`); updates rep history MTF in `E+0x470..`; state `a280`/`a290` | classes 0,4..10,12..15 |
| 8..16 | special symbol for state `kind-8` 0..8 | `0x140052f40`/`0x1400514e0`/`0x140052d30`/`0x14004fba0` (token decision bits) + state-specific encoder (`0x14004e400` etc; see §4.4); advances fixed width; state `a2a0` (`93ca0`, all `0x0f`) | data-symbol states 0..8 |
| 6,7 | internal compound nodes | must be expanded by `0x140054040` before return into kinds 2/5; switch default aborts (`0x1400023a0` error string `0x14008ef30`) | n/a |

State transition tables are duplicated at `0x140093c60..0x140093cbf` (16
bytes each): `93c60`=literal `a260`, `93c70`=match `a270`, `93c80`=rep
`a280`, `93c90`=short-rep `a290`, `93ca0`=special `a2a0`, `93cb0`=ldmf
`a2b0` — exact bytes match `lz-core.md` §6.1.

### 2.6 Rep-cache / history simulation [C/M]

The parser keeps a simulated copy of the decoder's 22-word `state+0x00..0x54`
history (distance-1 values) in `E+0x470..0x4c8` (`E+0x470 = history[0]`).
Because each node snapshots this region, a relaxation path carries its own
history.  The token encoder applies the actual update to `E+0x470..0x4c8`
the same way the decoder does:

* **new match (kind 2/3)**: `history[18]=history[17]; history[19]=history[18];
  history[20]=history[19]; history[17]=dist_minus1` (`0x14004c010:273-276,
  314-316`), exactly decoder §5.2/§5.6.
* **rep (kind 5)**: decoder parity: if rep index 0 no shift; 1..16 shift
  `history[idx-1..0]` right; `>=17` shifts words 0..20 and handles packed
  tail (`0x14004c010:364-414`); sentinel handling at `:411`.  The parser uses
  the same rule when computing match distance for each rep candidate.
* **class 11**: inserts its distance into the rep history at slot 17 of 17..21
  (decoder semantics, `lz-core.md` §5.7).
* Encoder state transitions: literal updates `E+0x2dc` via `0x140093c60[state]`;
  match classes via `93c70/93c80/93c90`; special via `93ca0`; ldmf via
  `93cb0`.

`-mc`/`-rmc` tune matchfinder search effort, `-tt` parser path count,
`-oh/-os` parser horizon, `-x` extra slow-parser branches, `-al` alternate
literal path, `-fba/-fbb` long-match shortcut, `-pc` fallback position mask.
None appear in the 9-byte stream header; they only change token selection
(and hence payload), never decoder-visible model geometry.

### 2.7 C-ready parser / matchfinder skeleton

```c
/* Matchfinder candidate list shared through ping-pong buffer. */
typedef struct { u32 count, big_flag; struct { u32 len, dist_minus1; } c[]; } MatchList;

void mf_thread(EncCtx *E) {
  /* hash = *(u16*)(in+pos) into u32 h[65536]; bst links 2*u32 per pos */
  for each position pos in block:
      h = in[pos] | in[pos+1]<<8;
      prev = H[h]; H[h] = pos;
      n = 0; best = 0;
      while (prev != 0xffffffff && steps-- < E->mc) {
          len = match_len(in+pos, in+prev, max=0x1000);
          d = pos - prev - 1;
          minlen = d < 0x40 ? 2 : d < 0x80020 ? 3 : d < 0x1000000 ? 5 : 6;
          if (len >= minlen && len >= best)
              list.c[n++] = (len, d), best = len;
          prev = bst_child(prev, in+pos+len, ...);
      }
      list.count = n;
      list.big_flag = (E->maxfb && best >= E->maxfb);
      publish(list, slot);
}

/* Optimal parser: rows[0..(1<<oh)] each tt nodes of 124 B */
u32 parse(EncCtx *E, u64 remaining, int rt) {
  s64 hard = min(remaining, 1<<E->oh);
  s64 soft = min(hard, 1<<E->os);
  init_rows(0..soft, price=INF);
  rows[0][0].price = 0; /* + rep/model snapshot from E+0x470... */
  for (p = 0; p < hard; p++) {
      MatchList *ml = E->cb8;
      for (k = 0; k < E->tt; k++) {
          Node *n = &rows[p][k]; if (n->price == INF) continue;
          relax_literal(p+1, n, price_literal(E, ...));       /* kinds 0/1 */
          for (each cand in ml) {
              if (cand.len >= minlen(cand.dist))
                  relax_match(p+cand.len, n, cand, price_match(...));
          }
          relax_reps(...);                                     /* kind 5 */
          if (rt) relax_class11(...);                          /* kind 3 */
          if (E->ldmf) relax_ldmf(p, n);                       /* kind 4 */
          if (mstate < 99) relax_special(state, ...);          /* kinds 8+state */
      }
  }
  expand_literal_runs();  /* kinds 6/7 -> 0/1/5 */
  return consumed;
}

/* Token coder: walk parser nodes in order and emit model events. */
void encode_slice(EncCtx *E, u8 *data, u64 len) {
  u64 rem = len;
  while (rem) {
      u64 used = parse(E, rem, E->rt);
      rem -= used;
      walk_nodes_and_update_models(E);  /* 0x14004c010 switch kinds 0..16 */
  }
  /* backward-rANS encode new events in E->ev into E->buf (E+0x008);
     return payload length */
}
```

---

## 3. Probability models and rANS encoder

### 3.1 Event queue and backward rANS encoder [C]

Every coded decision is appended as one 8-byte event record (a dynamic array
grown by HeapReAlloc, initial capacity `0x200000` bytes for token events and
`0x40000` events for header events):

```c
typedef struct {         // 8 bytes, little-endian
    u32 start;           // cumulative interval start in [0, 2^bits)
    u16 freq;            // cumulative interval width (>0)
    u16 bits;            // scale: 14 (0xe) for LZ binary models,
                         //        15 (0xf) for 15-bit models/header,
                         //        16/7/6/5 for other special models
} RansEvent;
```

The encoder performs each model update *forward* in the order the decoder
will see the symbols, computes the interval `[start, start+freq)` in the
model's current probability space, appends `{start,freq,bits}`, and then
updates the model in place (same arithmetic as the decoder; see
`lz-core.md` §1).  At flush time the recorded events are encoded **from last
to first** with the standard backward rANS loop (`0x14004c010:1160-1191`,
`0x14004ba50:99-127,198-219`, `0x140044340:140-196`):

```c
/* backward encode: out is filled from the end backwards; x starts at RANS_L */
uint32_t x = 0x800000;                     // initial rANS state
uint8_t *p = buffer_end;                   // writes descending
for (i = event_count - 1; i >= 0; i--) {
    RansEvent e = ev[i];
    uint32_t xmax = (uint32_t)e.freq << (31 - e.bits);   // == (L>>bits<<8)*freq
    while (x >= xmax) {
        *--p = (uint8_t)x;  x >>= 8;        // renorm bytes prepended
    }
    x = e.start + (x / e.freq << e.bits) + (x % e.freq);
}
*(uint32_t*)(p - 4) = x;  p -= 4;          // 4-byte LE initial state prefix
return (buffer_end - p);                   // payload length incl. 4 state bytes
```

The resulting bytes are exactly what the forward decoder primitive in
`lz-core.md` §1 reads: 4-byte LE state followed by renorm bytes in forward
order.  All additions are mod 2^32; `e.freq` is `u16`, `e.bits` is 14 or 15
for binary/token/header models and up to 16 for special value encoders;
`xmax` uses `freq << (31-bits)` which matches decoder renorm threshold
`0x800000` (`(0x800000 >> bits) << 8 * freq` for bits 14/15: `freq<<17`,
`freq<<16`).  The backward encoder functions are inlined in the three call
sites above (no standalone function).  Decoder reads the 4-byte state at
the start of each chunk payload; each chunk/stream has its own event queue
(section §3.5).

### 3.2 Binary models (14-bit and 15-bit) [C]

* **14-bit binary** (total `0x4000`): used for token decision slots, literal
  nibble position bits, match sub-flags, DXT/raw model bits, etc.  Encoder
  helpers:
  * `0x140053e20`, `0x1400514e0`, `0x140052d30`, `0x140052f40`,
    `0x14004fba0`, `0x140065370`, ... all update a `u16` probability at
    `model + ctx*slot_stride + state*4` and append `{start,freq,0xe}`.
  * bit 0: `event = {0, p, 14}`, then `p += (0x4000 - p) >> 5`
    (`0x140053e20:40-48`, `0x14004fba0:44-52`, etc.).
  * bit 1: `event = {p, 0x4000 - p, 14}`, then `p -= p >> 5`
    (e.g. `0x1400514e0:64-72`, `0x14004fba0:64-72`).
  * Shift is 5 for almost all LZ/token binary models; some special model
    counters use shift 4/6/7/2 (mirroring WP7/`refdec-notes.md`).
  * Conditional variants: several helpers embed the decoder's
    special-context rule (`DAT_14008f380[ctx] >= 0x63` sentinel and `lm`
    variants) so that a literal token in a non-special context codes only
    the first token bit, or codes both bits in special contexts; e.g.
    `0x140053e20` and `0x140065370` (both code bit0 then optional bit1).
    The exact condition for lm 1/2 vs 0/3/4 is outlined in §2.5 and should
    be tested against decoder traces (open subtlety §8).
* **15-bit binary** (total `0x8000`, bits=0xf, shift 5): used by chunk-header
  model (`0x14004a560:44-60`: same-type bit `bit1` event `{p,0x8000-p,15}`,
  `p-=p>>5`; new-type bit0 `{0,p,15}`, `p+=(0x8000-p)>>5`) and value-tree
  binary decisions (`0x14004a9b0:30-49`, total `0x8000`? Actually value-tree
  binary uses `0x8000`? `0x14004a9b0` writes `bits=0xf` and `-0x8000-p`,
  target update `p += (0x8000-p)>>4` for bit0 / `p -= p>>4` for bit1 —
  matching decoder `rbin15(...,shift=4)` inside valtree, with 15-bit scale).
  The top-level chunk type decision uses shift 5; value-tree bits use shift 4.
* **32-symbol / 16-symbol / 8-symbol threshold CDFs**:
  * 16-symbol model = 17 `u16` thresholds (stride `0x22`, implicit sentinel
    `0x8000`); encoder `0x1400538f0` (match class), `0x14004a9b0` (value-tree),
    `0x14004a560` (header type CDF), `0x14004e400/4e610` (literal nibbles),
    etc. compute the symbol interval `{C[s], C[s+1]-C[s], bits}` (bits=15),
    append it, then update `C[k] += (target[s][k] - C[k]) >> shift` on all
    16 thresholds (signed 16-bit diff, arithmetic shift), exactly
    `lz-core.md` §1.2.  Typical shifts: 5 (header/type/size/pos/match
    fallback), 6 (match class/literal high/DXT), 7 (literal low/color index).
  * 8-symbol model in the LZ core is encoded by the `0x1400538f0`-family
    threshold code with 8 thresholds (`stride 0x12`, sentinel at +0x10,
    target stride 0x10, shift 7; see `0x140062d80` class 1 two 8-sym codes
    and `0x140062980` length code for rep classes).
  * **cm=0 vs cm=1**: cm=1 helpers mix two threshold arrays A and B with a
    weight `w` exactly like decoder `lz-core.md` §1.5:
    `mixed[j] = (uint16_t)( (w*A[j]>>16) + ((uint16_t)(-w)*B[j]>>16) )`
    (`pmulhuw`/`paddw` in `0x1400538f0`, `0x14005a7f0` etc.), then code with
    the mixed CDF and update A, B (different target rows / shift), then
    update the weight `w`: `w_new = w - (w>>4); if ((uint16_t)(A[i]-A[i-1])
    >= (uint16_t)(B[i]-B[i-1])) w_new += 0xfff;` (weight update helpers
    `0x140051370`/`0x140051420` implement generalized forms for DXT/raw
    selector weights).  cm=0 reads/updates only model A (single array) with
    the same targets and shift; `0x1400538f0` explicitly branches on
    `E+0x1ec` (`cm`) for this.
* **Target tables in the packer binary** are duplicates of the decoder
  tables at different VAs ([C], extracted to `wp15` scratch):
  * `0x1400a4080` / `0x1400a4090`: 16-row ×16-short targets used for match
    class / literal high-nibble (shift 6; row0 = `0, -0x7ffd, ...` mirroring
    decoder `0x140001f00/1f10`).
  * `0x1400a4400`: low-nibble / color-index target rows (shift 7, mirroring
    `0x140001c00/1c10`).
  * `0x1400a2ec0`: match-class/rep length target rows (shift 5/6).
  * `0x1400a3920`: 8-symbol length target rows (mirror `0x140002f20`).
  * `0x1400a3c20`: chunk-header 16-symbol header rows (mirror decoder
    `0x140002980/2990`, ramp step 2, signed negatives for high columns).
  * `0x1400a3be0`..`0x1400a4058`: model reset ramps (`0,0x800,0x1000,...`)
    used by `0x14006d5d0`/`0x14006ce10` (encoder initialization copies).
  * `0x14008fa60`: price table (8192 u16; decoder copy at `0x140005e60`).
  * Literal model buffer layout (`E+0xd8`, `0x1b96c0`) is byte-for-byte the
    same offset scheme as decoder `b58` (`lz-core.md` §2.3): high A
    `+ctx*0x880 + (rep0s>>(8-blr))*0x22`; high B `+0x26c80 + ctx*0x2200 +
    (last>>(8-blo))*0x22`; high weights `+0xc1e80 + (last>>(8-bc))*0x920 +
    ctx*0x20 + state*2`; low A `+0xe6680 + ctx*0x440 + lowctx*0x22`; low B
    `+0xf9cc0 + ctx*0x2200 + (last>>(8-bll))*0x22`; low weights
    `+0x194ec0 + (last>>(8-bc))*0x920 + ctx*0x20 + state*2`.  Encoder
    helpers `0x14004e400`, `0x14004e610`, `0x140065590`, `0x140064530`,
    `0x1400648f0` implement the same mixing/updating.  NOTE: `-lm` 1..4
    adds an extra model buffer `E+0xe0` (sizes `0x992200`/`0x3420000`) and
    alternative literal encoders; the existing decoder analysis did not find
    main-loop references to decoder `b60`, so `lm>0` decoder compatibility
    must be checked against the oracle (likely "non-functional" as the
    author says; use `lm=0` for safe streams). [M/H]
* **Binary/shift geometry** from header options is copied verbatim into E:
  `E+0x202=8-bm`, `E+0x204=8-blo`, `E+0x205=8-blr`, `E+0x206=8-bll`,
  `E+0x207=8-bc`; they index the same right-shift context formulas as the
  decoder (`lz-core.md` §4.3/§5).  Check that the packed header fields
  (`bm,bc,bll,blr,blo,pc,dmX,dmY,lm,rt,cm`) are always emitted from the
  validated config (they are).

### 3.3 Chunk header encoder (`FUN_14004a560` + `FUN_14004a9b0`) [C]

`0x14004a560(E, payload_ptr_or_null, type, payload_len, out_len, aux)`
appends one chunk to the header event stream and copies its payload:

```c
/* model M = E+0x100, header event vector H = E+0x108..0x120 */
same = (type == E->prev_type);              // E+0x328
u16 *p = &((u16*)M)[ *(u32*)(M+0x4a58) ];   // probability pair M+0 / M+2,
                                            // index stored at M+0x4a58
if (same) { emit_bin15(bit=1, p); }         // start=p, freq=0x8000-p, p-=p>>5
else      { emit_bin15(bit=0, p);           // start=0, freq=p, p+=(0x8000-p)>>5
            s = type_map_8ee60[type];      // 0..8,12..15,0x3e->14,0x3f->13
            if (s != 15) emit_sym16(M+0x10, s);        // target rows A3C20, shift 5
            else { emit_sym16(M+0x32, type_map_8eea0[type]); } // escape symbols
          }
*(u32*)(M+0x4a58) = same ? 1 : 0;           // remembers last decision
E->prev_type = type;
emit_valtree(M+0x54,   out_len);           // tree0 = output byte count
if (type != 0x3f) {
    emit_valtree(M+0x1900, payload_len);   // tree1 = compressed payload len
    if (type < 0x10 && type_present_8eee0[type])
        emit_valtree(M+0x31ac, aux);       // tree2 = width/aux
}
if (payload_ptr == NULL) { /* type 0x3f end-marker/zero chunk: nothing to copy */ }
else { memcpy(E->payload_buf + E->cursor, payload_ptr, payload_len);
       E->cursor += payload_len; }
```

Exact details:
* `type` maps (`0x14008ee60`, `0x14008eea0`) are duplicates of decoder
  `0x14000a6a7`/`a6b7` ([C], dumped in scratch): `8ee60[0..8]=0..8`,
  `8ee60[12..15]=9..12`, `8ee60[0x3e]=14`, `8ee60[0x3f]=13`,
  `8ee60[0x10..0x13]=15` and `8ee60[0x20..0x24]=15` (escape symbol 15);
  unused indices 9..11 and most others are 0 (no detector emits them).
  `8eea0` maps `0x10..0x13`→0..3 and `0x20..0x24`→4..8 (escape second-level
  alphabet), exactly as `detect-models.md` §1.2.
* `0x14008eee0` (aux-present map): 1 for types 1..11, 0 otherwise; used
  only for `type<0x10` to decide whether to code tree2 (mirror of decoder
  `0x14000a6c7`).
* Value-tree encoder `0x14004a9b0(events, T, value)` is the exact inverse
  of decoder `0x14003b430`: first binary decision at `T+0xc + (T[8]&3)*2`
  (15-bit, shift 4) for `value!=0`, updating `T[8]=(bit+2*T[8])&3`;
  if nonzero, class=`T[0x0a]` (previous bit-length, 0..31), block
  `T+class*0x22`; encodes `n=bitlen(value)` in the 16-symbol CDF at
  `blk+0x2c` (target `0x1400a3c20`, shift 5) or escape `blk+0x46c` when
  `n>=15` (second 16-symbol, symbol `n-15`); then encodes the `n` residual
  bits MSB-first via binary tree probs at `T+0x8ac + n*0x80 + node*2`
  (node starts 1, `node=(bit+2*node)&0x3f`, 15-bit binary update shift 4 —
  note the decoder's tree mask is 0x3f in `0x14003b430` and 0x3ff/0xfff in
  other contexts; packer valtree uses 0x3f as in decoder chunk header
  `0x14003b430`), then sets `T[0x0a]=n+1`.  Table/offset/event format match
  `detect-models.md` §1.3 (verified inverses).
* `0x14004a560` also increments `E+0x32c` by 6 (statistics) and sets
  `E+0x328 = type`; the header-event vector remains pending until
  `0x140044340` backward-rANS encodes it (`H` stream).  For `type==0x3f`
  tree1 is not coded; the decoder reconstructs `f2=f1` (raw length).
* At the end of every block/stream the thread proc appends a zero-length
  `type=0x3f` header (`0x140044340` calls `0x14004a560(E,0,0x3f,0,0,0)`);
  the decoder detects the this `type=0x3f, f2=0` chunk as the explicit end
  marker (`ldmf-blocks.md` §1.5).
* `E` header model initialization `0x14006ce10:240-260` matches decoder
  `0x14003edb0`: binary half-probs `0x4000`, 16-symbol ramps from
  `0x1400a3be0`, value-tree resets via `0x14006f960` at `+0x54`, `+0x1900`,
  `+0x31ac`.

### 3.4 Model initialization/reset and differences from decoder [C/M]

* Encoder model reset `0x14006d5d0` (`E+0xd0..0xf8` pointer array):
  * binary probability array (`b50+0..0x123f`, 0x92 × 0x20 bytes) filled
    with `0x2000` (half of 14-bit `0x4000`);
  * 16-symbol match-class/rep CDF grids initialized from ramp constants
    `0x1400a4040`/`0x1400a4050`/`0x1400a4080`/`0x1400a4090` with sentinels
    `0x8000`, using `0x14006f900`, `0x14006ea90`, `0x14006f020` (DXT),
    `0x14006e6f0` (raw).  These are the same values as decoder reset
    `0x14003e430` for `b50/b58/b70/b78`; **fresh streams start identical**.
  * The encoder calls this reset once per thread stream in `mtt0` and once
    per block in `mtt1`, matching the decoder worker behavior (decoder
    resets model buffers per block-group/worker, persists models across
    blocks in a thread's stream for mtt0; see `lz-core.md` §2).
* **Shadow copies/rollback**: the encoder keeps shadow copies of all six
  model buffers (`E+0x130..0x158`) and of the rep/state (`E+0x160..0x1b4`).
  At the start of each chunk encode (`0x14004ba50:52-87`) it `memcpy`s the
  current working buffers into the shadow; if it falls back to raw
  (`type=0x3f`) it restores models and rep history before continuing
  (`0x14004ba50:139-174`).  The decoder has no such rollback (it never
  encodes raw fallbacks), so only the final surviving model state matters.
* **Header model** (`0x14006ce10:240-260`): initialized once per reset; in
  `mtt1` reinitialized for every block because the outer loop repeats
  `0x14006ce10`.
* The encoder stores the header probability selector as `u32` at
  `M+0x4a58` (0/1 index into two binary probs at `M+0`), matching decoder
  `state+0x65` usage; its previous-type byte is `E+0x328` for the decoder's
  `state+0x65` logic.
* **cm branching** occurs in every model helper (`E+0x1ec`): cm=1 does
  mixing (weights `w` initialized 0x8000 at reset, per-model target rows)
  and cm=0 reads/updates A only.  The header has bit30 and decoders pick
  `0x140029700` (cm=1) vs `0x140037790` (cm=0); encoder follows the same
  branch so both settings roundtrip.
* **Encoder-only checks** (must be careful if reimplementing): `-al`,
  `-x`, `-fba/-fbb`, `-tt/-oh/-os` affect only parsing/prices, never the
  model arithmetic; `-cm/-bm/-blo/-bll/-blr/-bc/-pc/-dm/-gm/-lm/-rt` are in
  the header and change the decoder's model geometry/selection, so they
  must match exactly in the encoder.
* **Tables duplicated**: all static target tables used by the decoder are
  present again in the packer at different VAs; the packer never reads the
  decoder binary.  Extract list / scratch `wp15` contains dumps of
  `0x14008f380` (state-id map), `0x14008f100`/`8f1f0` (context lists),
  `0x14008ee60/8eea0/8eee0/8eef0` (type maps/mask), `0x14008ef18`
  multipliers `{2,4,4}`, state tables `0x140093c60..`, price table
  `0x14008fa60`, reset/target tables `0x1400a38e0..0x1400a4400`.

### 3.5 Chunk builder (`FUN_14004ba50`) and payload event lifecycle [C/M]

`0x14004ba50(E, data_ptr, len, type, aux, last)`:

1. If `E+0x208` (`dt`) nonzero: compute logical output bytes
   `logical = aux * mult(type)`, where `mult = type` for types 1..4,
   `{2,4,4}` (`0x14008ef18`) for types 5..7, `1` otherwise; store
   `E+0x218 = -logical` (the encoder's `state+0xc50` row stride mirror).
2. Copy model snapshots to `E+0x130..0x158`, copy rep/state to
   `E+0x164..0x1b4`.
3. `coded_len = FUN_14004c010(E, data_ptr, len)` (runs parser+token coder and
   backward-rANS encodes the pending token event range into `E[1]` buffer).
4. If `coded_len < len` and cumulative pending limits
   `E+0x318 + coded_len < 0x40001` (payload buffer <256 KiB),
   `E+0x31c + len < 0x400001` (uncompressed chunk <4 MiB) and
   `E+0xb0 < 0x800000` (event count <8M):
   **accumulate** this sub-block into the pending chunk: update
   `E+0x318/E+0x31c/E+0x1e0`, keep the token events pending so the next
   sub-block's stream is combined with them in the same chunk payload.
5. Otherwise: flush first (if any pending chunk exists) by backward-rANS
   encoding all pending events into `E[1]` and calling
   `0x14004a560(E, payload_ptr, type, payload_len, E+0x31c, aux)` (which
   appends the chunk header event and copies payload bytes to `E+0x128`),
   then reset event cursor/count, restore model/state snapshots, and emit a
   **raw stored chunk** `type=0x3f`:
   `0x14004a560(E, data_ptr, 0x3f, len, len, aux)` (payload copied raw,
   header tree2 skipped), updating `E+0x1e0 += len`.
   The restore matters: the decoder never saw the aborted coded attempt, so
   its models stay at the snapshot; the encoder rewinds its models the same
   way before subsequent chunks.  For a too-long segment the code flushes
   and continues with the remaining input (memmove/compact at
   `0x14004ba50:184-189`).
6. If `last` is true and pending output exists, flush the final coded chunk
   (encode full event range → `0x14004a560`), clear `E+0xb0=0`.  `0x14004ba50`
   then stores `E+0x320/E+0x318/E+0x31c` state for the next slice.
7. Limits beyond the cumulative checks also bound `E+0x3f8/0x3fc` ldmf
   entry counters (see §5). [M]

Note: a logical "chunk" in the output can therefore be composed of several
`0x8000`-byte sub-blocks of the same detected segment (this is why WP7
observed chunks like `type 0 f1=32768 f2=15527` for an 8 KiB sub-block
limit).  When coding fails, the aborted chunk is rolled back and emitted raw
with one header entry.

### 3.6 Flush of header/ldmf streams and final state [C]

* **Token payload stream (per chunk)**: backward-rANS encoded from the token
  event vector by `0x14004c010` / `0x14004ba50`; bytes appended to
  `E+0x128` and counted by the chunk's `f2` header field (payload length
  includes the 4-byte rANS state).  `E+0x4c8` cursor advances.
* **Chunk-header stream `H` (per stream in mtt0, per block in mtt1)**:
  events in `E+0x108..0x120` are backward-rANS encoded once by
  `0x140044340:137-196` into `E[1]` buffer (grown if needed via
  `HeapReAlloc(E+0x24)`).  The thread proc starts `x=0x800000`, writes bytes
  descending from `E[1]+cap`, emits 4-byte final state, and stores the
  pointer/length in the thread param fields (`p+0x1a0`, `p+0x1a8`,
  `p+0x1b0` etc; main emits them as the stream `V`+`H` header).  Every block
  ends with `type=0x3f, len=0` header event; `mtt0` accumulates headers for
  all blocks in one stream, `mtt1` encodes/finishes per block.
* **ldmf blob**: see §5; also backward rANS, fresh model buffer per blob.
* **Final state**: no checksum/footer; the rANS state is at the first 4
  bytes of each payload/H/blob (`0x800000` initial x during backward
  encoding).  The only end markers are the `type=0x3f len=0` header event
  in H and the single `u32 0` record terminator in the outer stream.

### 3.7 C-ready probability/event primitives

```c
typedef struct { RansEvent *ev; u64 n, cap; HANDLE heap; } EvVec;
static inline void ev_push(EvVec *v, u32 start, u32 freq, u32 bits) {
    if (v->n == v->cap) { v->cap *= 2; v->ev = realloc(v->ev, v->cap*8); }
    v->ev[v->n++] = (RansEvent){start, (u16)freq, (u16)bits};
}
static inline void enc_bin14(EvVec *v, u16 *p, int bit, int shift) {
    if (!bit) { ev_push(v, 0, *p, 14); *p += (0x4000 - *p) >> shift; }
    else      { ev_push(v, *p, 0x4000 - *p, 14); *p -= *p >> shift; }
}
static inline void enc_bin15(EvVec *v, u16 *p, int bit, int shift) {
    if (!bit) { ev_push(v, 0, *p, 15); *p += (0x8000 - *p) >> shift; }
    else      { ev_push(v, *p, 0x8000 - *p, 15); *p -= *p >> shift; }
}
/* 16-symbol threshold CDF (C[0..15] thresholds, C[16]=0x8000 implicit) */
static inline void enc_sym16(EvVec *v, u16 *C, const u16 *target_row,
                             int sym, int shift) {
    u32 lo = C[sym], hi = (sym == 15) ? 0x8000 : C[sym+1];
    ev_push(v, lo, hi - lo, 15);
    for (int k = 0; k < 16; k++)
        C[k] = (u16)(C[k] + ((int16_t)(target_row[k] - C[k]) >> shift));
}
/* Backward encode (see §3.1) */
u32 ev_flush(EvVec *v, u8 *buf, u32 cap) {
    u32 x = 0x800000; u8 *end = buf + cap, *p = end;
    for (s64 i = v->n - 1; i >= 0; i--) {
        RansEvent e = v->ev[i];
        u32 xmax = (u32)e.freq << (31 - e.bits);
        while (x >= xmax) { *--p = x & 0xff; x >>= 8; }
        x = e.start + ((x / e.freq) << e.bits) + (x % e.freq);
    }
    p -= 4; *(u32*)p = x;
    v->n = 0;
    return (u32)(end - p);
}
```

---

## 4. Detection and special models (encoder side)

### 4.1 Detection subsystem overview [C/M, details WP4 §4/WP7 §1,§4]

* **Enable**: cfg `dt` (`0x1f`) → `E+0x208`.  If zero the thread fabricates
  one pseudo-record `{type=0x3e, aux=0, length=block_len}` per block
  (`0x14004448d..0x1400444b1`) and skips the detector entirely; the model
  context list is fixed `0x14008f1f0` (`0x0f..0x1e`).  If nonzero, the
  thread allocates detector context (`0x1683e88` bytes, `0x140079c4c`) and
  initializes it with `0x140022290(ctx, &cfg[0x43] = &dtw, callbacks)`; the
  flag bytes land at `ctx+0x20..0x27` = `[dtw,dtp,dtb,dto,dta,dtm,dtf,dtd]`.
* **Callbacks** passed to detector init (`0x140044340:68-79`):
  * `ctx+0` input `{buffer, offset, limit}` pointer = `p+0x30`;
  * `0x140042b70` read callback (returns bytes, copies up to `0x2000`);
  * `0x140042b00` record push `{u32 type, u32 aux, u64 length}` into the
    dynamic vector at `p+0x30+0x18..0x30` (count/bytes at `+0x18`, cap
    `+0x20`, ptr `+0x28`, heap `+0x30`; `p+0x48`/`p+0x58` in thread-param
    view);
  * `0x140042bc0` progress callback printing `"\rdetecting"` every ~512 ms.
* **Driver** `0x140044d70(ctx)` (1826 pseudocode lines, 11.8 KB): loops
  reading input through callback in `0x2000`-byte windows into ctx work
  buffers (`ctx+0x859 + window*0x400`); it dispatches the various detector
  worker pools per window/event, waits on their events with
  `WaitForMultipleObjects`, and accumulates candidate segment scores.  The
  worker groups (initialized in `0x140022290`, gated by the flag bytes):
  * base 9 types (`dto/o1`, raw8/16/24/32, DXT1/3/5, BC5) workers
    `0x140012580/12850/12ac0/12d50/12ff0` etc. (table `0x1400a2960`);
  * raw-graphic 16 workers `0x140019760/19820/198e0/199a0/1a2d0/1af50/1b7c0`
    (table `0x1400a2a00`, gated by `dta|dtm`);
  * o1-position detectors 31 workers (`0x14001d560`, table
    `0x1400a2b00`, gated by `dto`);
  * extra `dtf` 4 workers (`0x140013280`, table `0x1400a2d00`);
  * DXT 8 workers (`0x14001c440`, table `0x1400a2d40`, gated by `dtd`);
  * additional fixed 4-thread groups `0x140021ae0/21bb0/21cd0/1f6f0/20770`
    created at `0x1400227c0` with `dtm/dta` checks.
  The per-type classifiers (`0x140003500`, `0x140006830`, `0x140009d00`,
  `0x14000d1c0`, `0x1400106b0`, `0x1400110d0`, `0x140011b00`) are stored
  in pointer table `0x140093eb8` (indexed type 1..7) and compute both type
  scores and the `aux` width hint for their segment.  WP7 §4 gives the
  empirical `aux` contract and the gating flags; exact SIMD classifier math
  remains open (§8).
* **Segmentation/arbitration** at the end of a window / input exhaustion
  (`0x140044d70` ~:165-210, 470-650, 1136+): the driver compares candidate
  lengths from the active detector groups (minimum-length tournament over
  4/16 candidate slots, lines 567-642), may apply propagation/fallback
  (`dtp`/`dtb` paths and `0x140047ba0`, lines 1286+, 1540+, 1676+, 1761+),
  updates per-result boolean channels at `ctx+0x1119..0x1579`, and finally
  emits segments through `param_1[2]` = `0x140042b00`:
  ```c
  push_record(state, type, length, aux);
  ```
  with `type` one of `0` (o1), `1..4` (raw8/16/24/32), `5..7` (DXT1/3/5),
  `12..15` (o1 pos-mod 2/4/8/16), `0x3e` (no-dt pseudo), `0x3f` (raw LZ
  fallback).  Types `32..36`/`8` are never emitted by the v22c4b detector
  (no classifier / empty row; `detect-models.md` §1.1).  `dtw` disables width
  hints (aux forced 0); `dtm` gates raw graphics types 1..4, `dtd` gates DXT
  5..7, `dto` gates o1 12..15; `dta`/`dtf` gate undocumented extra workers
  (no visible effect on ordinary samples); `dt=0`/all detectors disabled
  force cfg `dt=0` in validation (`0x140002f30`).
* **Segment record → chunk**: after detection, `0x14004ae40` maps each
  record's type to the 16-entry model context list (`0x14008f100` rows) and
  position mask `0x14008eef0[type]`, and `0x14004ba50` computes
  `E+0x218 = -aux*mult(type)`.  The decoder never sees type/aux directly in
  the container header: they are coded into each chunk's rANS header via
  `0x14004a560` (type symbol/escape, output length, payload length, aux as
  third tree when present).  The encoder-side chunk header layout is the
  exact inverse of `detect-models.md` §1.3 (implemented in `0x14004a560` and
  `0x14004a9b0`, §3.3).

### 4.2 Segment-record wire mapping and chunk headers [C]

| encoder record field | use in `0x14004ae40` / `0x14004ba50` |
|---|---|
| `type` | row select `0x14008f100 + min(type,0x24)*16` (or fixed `0x14008f1f0` if dt=0); position mask `0x14008eef0[type]` → `E+0x308`→`E+0x201`; header type map `8ee60/8eea0`; aux-present map `8eee0[type]`; multiplier `0x14008ef18` for types 5..7 |
| `aux` | width/row stride hint; encoded as header tree2 for types <0x10 with `8eee0[type]!=0` (i.e. types 1..11); used to compute `E+0x218=-aux*mult` (mirror of decoder `state+0xc50`) |
| `length` | split into `0x8000`-byte sub-blocks; each sub-block is coded/merged via `0x14004ba50`; final chunk header tree0 gets cumulative output length |

`0x14004a560` records chunk-header events into `E+0x108` in this exact order:
same-type binary (15-bit, shift5) → type 16-symbol (shift5) [+ escape
16-symbol] → tree0 output length → tree1 payload length (unless type 0x3f) →
tree2 aux (unless type 0x3f or aux-absent) → copy payload (`param_4` bytes)
into `E+0x128` at cursor `E+0x4c8`.  `0x14004a560` has no explicit EOF
record: the thread always appends `type=0x3f, f1=0` via
`0x14004a560(E,0,0x3f,0,0,0)` before flushing H; decoder treats this as
end-of-block.

### 4.3 Width, `-dt*` options and detector flags [C/M]

* Flags and defaults from `encoder-options.md` §1.3/§1.5: `dtw` (1) gates
  width algorithm, `dtp` (1) probability propagation, `dtb` (0) brute/fallback
  path, `dto` (1) o1 detection, `dta` (0) undocumented, `dtm` (1) raw graphic
  detection, `dtf` (0) undocumented, `dtd` (1) DXT detection, `dt` (1)
  overall; validation forces `dt=0` if `dto=dta=dtm=dtf=dtd=0`.  Only
  `dt`/subflags affect segmentation; none are in the 9-byte header (the
  decoder chooses models solely from the coded chunk type/aux/header
  parameters).
* Width hint `aux` meaning (confirmed WP7): raw8 aux=width in bytes; raw16/24/
  32 aux=width pixels (often 0); DXT1 aux=rowbytes/2 = 4*width_blocks;
  DXT3/5 aux=rowbytes/4 = 4*width_blocks; decoder computes
  `state+0xc50 = -aux * mult(type)` and uses row-above context at `pos+c50`.
  The encoder computes the same `E+0x218` and uses it in its special model
  pricing/encoding.
* `dt=0`: pseudo-record `type=0x3e`, aux=0, length=block_len; model list fixed
  `0x0f..0x1e`; decoder clamps type 0x3e row to 0x24 (fallback row) and
  initial `pc` mask applies; encoder must never select special states 9..13
  (parser switch covers only 0..8; `refdec-notes.md` §1.10 documents the
  literal-only behavior).
* Types `32..36`/`8` (float/BC5) are dead in the packer classifier switch
  and decoder dispatch (state IDs 9..13 have no handler); never emit them.

### 4.4 Special-model encoder dispatch [C/M]

The parser's special-state switch (`0x140054040`, switch on
`0x14008f380[ctx]` giving mstate 0..8) and the token coder's cases 8..16
implement the **encoder inverse** of decoder special models (WP7 §3,
`refdec-notes` §1.7-1.9).  Model buffers and offsets are mirrored:
`E+0xf0` DXT `0x2a7c00` ↔ decoder `b70`; `E+0xf8` raw graphic `0x207800` ↔
`b78`; `E+0xd0` base ↔ `b50`; `E+0xd8` literal ↔ `b58`; `E+0x100` header ↔
`b90`.  State meanings stay identical:

| state (kind-8) | decoder model | encoder token-coder path (`0x14004c010`) |
|---:|---|---|
| 0 (kind 8) | DXT5 alpha endpoints (2 bytes, `dec 0x1400351c0`) | `0x140052f40` token bits; `0x14004e400` (state predictor/mixing via DXT buffer), `dmY` = `E+0x1ff` |
| 1 (kind 9) | DXT5 alpha indices (6 bytes, `dec 0x140033770/33990`) | `0x140052d30` + `0x1400516f0(E+0xf0)` |
| 2 (kind 10) | DXT color endpoints (4 bytes, `dec 0x140033130`) | `0x1400623a0` (`0x140062770` helper) + `0x14004e610`, `dmX` = `E+0x1fe` |
| 3 (kind 11) | DXT color index bytes (4 bytes, `dec 0x140031740/319f0`) | `0x1400514e0` + `0x14004fdb0(E+0xf0)` |
| 4 (kind 12) | DXT3 explicit alpha (8 bytes, `dec 0x14002bde0`) | `0x14004fba0` + `0x14004e8a0(E+0xf0)` |
| 5 (kind 13) | raw 8-bit (1 byte, `dec 0x140030f10`) | `0x140052f40` + raw-table `PTR_FUN_1400a3e20` encoders on `E+0xf8` |
| 6 (kind 14) | raw 16-bit (2 bytes, `dec 0x140030410`) | `0x140052f40` + `PTR_FUN_1400a3e80` on `E+0xf8` |
| 7 (kind 15) | raw 24-bit (3 bytes, `dec 0x14002f940`) | `0x140052f40` + `PTR_FUN_1400a3ee0` on `E+0xf8` |
| 8 (kind 16) | raw 32-bit (4 bytes, `dec 0x14002ed20`) | `0x140052f40` + `PTR_FUN_1400a3f40` on `E+0xf8` |
| 9..13 | none (dead) | never emitted (no parser case; decoder switch has no handler) |

Additional details:
* The parser price functions for the same states are
  `0x140059ad0` (state0, dmY argument), `0x14005a040` (state2/color, dmX),
  `0x14005a5b0`, `0x14005a6e0`, `0x140059ef0`, `0x14005f860`,
  `0x140060460`, `0x140061210` (raw 1/2/3/4-byte; gm argument at
  `0x140054040:1209,1362,1517,1672` uses `E+0x200 >> 1` i.e. gm X), and
  `0x14005ce60` selects the generic special price.  The encoder's DXT/raw
  model tables (reset in `0x14006d5d0` via `0x14006f020`/`0x14006e6f0`)
  mirror decoder `0x14003db50`/`0x14003cee0`; the target tables are
  duplicates at `0x1400a3920`, `0x1400a2ec0`, `0x1400a4400`, etc.
* The encoder's predictor update/code helpers are dispatched through the
  same style of function-pointer tables as the decoder but at packer VAs:
  `PTR_FUN_1400a3e20..0x1400a3f70` (raw state 5..8 model records, 6-qword
  records {encode/update/price}), `0x1400a3fb0..0x1400a4028` (DXT color/
  alpha records), `0x1400a4300..0x1400a4390` (DXT3 alpha helpers).  Each
  helper appends events into the token event vector; their model-grid
  offsets are the decoder's offsets (e.g. `0x14004e400` uses
  `E+0xe0`/`E+0xf0` offsets 0x2200, 0xac200, 0x2cc200, 0x852200 mirroring
  DXT color/alpha grids; `0x14004e610` uses literal/DXT model offsets).
  `dmXY` (header bits 23-28, default 3/4) selects DXT color/alpha predictor
  variants; `gmXY` (byte8 bits 1-3, default 0) selects raw model mode X and
  catch-up flag Y exactly as decoder `state+0xc38`.
* The `-dtp` propagation helper `0x140047ba0` works on the detector's
  per-type context arrays (mode 0..3 copying SIMD history windows) and is
  also invoked by the `dtm`/`dta` gated paths in the driver; exact scoring
  formulas remain open.

---

## 5. ldmf encoder side

### 5.1 ldmf worker state and matcher (`0x1400429f0`, `0x14003ae60/3ddf0/40420`) [M]

The ldmf encoder runs in a dedicated thread per encoder thread, started by
`0x14006ce10` when `E+0x1f4 != 0`.  Its context is `E+0xc18` (the
`param_1` of `0x1400429f0` is a `uint*` view):
`*param_1` = ping-pong slot index, `param_1[2]` = block start offset,
`param_1[0x24]` = block length, `param_1[0x25]` = cycle/limit, `param_1+0x26`
qword = pointer to `E`.  The dispatcher calls
`(*PTR_FUN_14008ede8[E+0x1f6])(E, E+0x340, block_offset, worker_ctx,
slot_buffer, block_length)`.  The table at `0x14008ede8` (file offset
`0x8d3e8`) is `{0x14003ae60, 0x14003ddf0, 0x140040420}` for `lde=0/1/2`;
the three clones have the same interface and entry state machine but differ
in search/threshold heuristics (observed effect: `-lde2` produces slightly
different early descriptor splits; exact diff [H]).

`L = E+0x340` is the ldmf state (field offsets relative to `L`; `L` is
accessed as `uint*` so `param_2[k]` = byte `4k`):

| `L` byte offset | init/value (`0x14006ce10:115-235`, `0x14006d5d0`) | meaning |
|---:|---|---|
| `L+0x00` | `*(u32*)(E+0x1e8) >> ldl` (`0x14006ce10:126`) | dictionary size in `2^ldl` units |
| `L+0x08` | `E+0x1f8` (ldc-derived) | memory/compr ratio control (`-ldc`) |
| `L+0x10`, `L+0x18` | `pow(0x1b253, 1<<ldl) mod 2^64`, `1<<ldl` | rolling-hash bases/unit |
| `L+0x28` | `ldl` (5..12) | granularity exponent (`2^ldl` bytes per hash/unit) |
| `L+0x30` | thread H buffer pointer | output-side metadata pointer |
| `L+0x40..` | `E+0x380..`? | scratch/entry table pointers; `0x14006ce10` sets `0x14006d5d0` state |
| `L+0x50` (`param_2+0x14`) | hash/BST entry table (16-byte entries) | match-search hash table (built dynamically) |
| `L+0xc0` (`param_2+0x30`) | bucket/head table | bucketized hash index table |
| `L+0xc8` (`param_2+0x32`) | chain/head table | secondary lookup table |
| `L+0xd0` (`param_2+0x34`) | hash-entry/source table | triples/chain storage |
| `L+0xd8` (`param_2+0x36`) | `E+0x418` total stream position (u64) | length/position counter; its bitlen sets blob f4 (`bitlen(len)-16`) |
| `L+0xe0` (`param_2+0x38`) | next block/index start | scan start |
| `L+0xe8` (`param_2+0x3a`) | workspace pointer | per-block temp |
| `L+0xf0` (`param_2+0x3c`) | flag (byte) | force flush/reinit |
| `L+0xf8` (`param_2+0x3e`) | u16+u32 per-unit table (`*puVar2`) | per-2^ldl-unit scan flags/positions (`{u16 flag; u32 pos}` stride 8/16) |
| `L+0x98..0xb0` = `E+0x3d8..0x3f0` | entry count/cap/ptr/heap (`0x18` B entries) | ldmf history triples handed to finalizer |
| `L+0xd8` also shared with `E+0x418` | | used by `0x140044340` to compute `f4 = max(0, bitlen(E+0x418)-16)` |

Algorithmic outline of `0x14003ae60` (identical structure in the three
clones):

1. **Granularity**.  All positions/lengths are expressed in units of
   `2^ldl`: `local_70/local_60 = 1<<ldl`; masks `(1<<ldl)-1`; the per-unit
   table `L+0xf8` is initialized for every `2^ldl`-byte chunk of the block
   (`unit_count = block_len >> ldl`, plus remainder; `local_c0 = (0x8000 >>
   ldl)-1` caps unit counts).  This explains observed blob piece lengths
   being multiples of 256 for default `ldl=8` and the `-ldl12` effect of
   dropping shorter matches (§5.3).
2. **Rolling hash**.  For each candidate unit, a 64-bit rolling hash is
   computed over its bytes with the polynomial constants
   `0x48fa876df562c011`, `0x4e2267689bf8b`, `0x2e0dd86e9`, `0x1b253`
   (unrolled 8 bytes per iteration; see `0x14003d500` and the inline
   hashing in `0x14003ae60:211-246`).  `0x14003d500` recomputes/stores the
   hash of a unit into the entry table (`hash = base^len` polynomial mod
   2^64); `0x1b253^(1<<ldl)` is the power used to roll one unit forward.
3. **Search**.  For each unit, it looks up previous units with the same
   hash in a tree/chain (`L+0x50`, `L+0xc0`, `L+0xc8`), walks up to the
   cycle/limit configured by `-ldc`/`-lde` (`local_180`, `uVar44` etc.), and
   compares raw bytes to compute the longest match length (bounded by
   `0x8000`/region limits).  It maintains per-unit flags/lengths in
   `L+0xf8` and accumulates candidate matches (`local_428` array of
   `{u32 A, u32 B/len}`) that beat thresholds depending on `L+0x08`
   (`ldc`: when nonzero it performs an extra hash-chain lookup branch,
   `0x14003ae60:500-560`).  Matches are converted into ldmf **triples**:
   ```c
   typedef struct { u64 A; u64 B; u32 C; u32 pad; } LdmfTriple; // 0x18 bytes
   ```
   where semantically (see WP8 §2.5) `A` advances the cumulative output
   base (position delta), `B` is the dictionary-relative source offset,
   `C` is the match length (≤65535 per piece; pieces are emitted when a
   match spans multiple unit blocks or length caps).
4. **Entry flush**.  `0x14003d6b0` (called at the end of each matcher call)
   walks the per-unit chain markers `L+0xf8`, emits the triples into the
   output slot/`E+0x3d8` list (and updates the hash/chain tables used by
   the next block).  Adjacent triples with contiguous destinations and
   `C` sum `< 0x8000` are merged later by the token coder case 4
   (`0x14004c010:325-331`); otherwise a new 0x18-byte entry is appended.
5. **Block/token interaction**: in `0x14004ae40` the ldmf worker writes its
   candidate/descriptor buffer into ping-pong slot `E+0xcc8`; the parser
   reads this at `local_1d0` and creates node kind 4 for long-distance
   matches; the token coder case 4 appends/merges the triple into
   `E+0x3d8` and advances the input cursor by `C` without emitting an LZ
   token event (the decoder reconstructs ldmf matches from the blob's
   LD0/LD1 thresholds; see WP8 §2.4-2.5).  At end of thread
   (`0x140044340:287-363`) a closing entry `{total_len,total_len,0}` is
   appended, then the list is passed to the finalizer.

### 5.2 Blob finalizer (`FUN_1400675c0`) and command selection [C/M/H]

`FUN_1400675c0(p, triples_sorted, count, out_struct, f4)` builds the ldmf
blob with the **same state machine and model family as the decoder's
`FUN_14002d170`** (WP8 §2.4), but as a compressor:

1. Builds code-length maps from `0x14008f09f` (range 0x118) and `0x14008f0a7`
   (range 0x10000), initializes the `0x128a14` model buffer via
   `0x14006ded0`, allocates two 0x100000-byte lookup tables initialized to
   -1 and a small history table (`0x18018`), and initializes the three
   `0x140069150` streams (value encoders for f1/f2/f3) plus
   `0x14006ae00` for f4.  The four initial blob fields correspond exactly
   to decoder f1..f4 (decoded by `0x14002dc90` ×3 and `0x14002eab0`):
   * f4 = `max(0, bitlen(thread chunk length) - 16)`, computed in
     `0x140044340:341-357` from `E+0x418` and passed as `param_5`;
   * f1/f2/f3 are read from `*(u32*)(p+0x208)`, `p+0x20c`, `p+0x210` and
     encoded by `0x140069150` (observed decoded values are 0 when there are
     no ldmf matches and 1 when matches exist; WP8 §2.2 notes they are only
     initial capacity hints in units of 4096 entries).  The exact origin of
     these three p-fields is unclear (see §8; possibly they are populated by
     main/thread-param initialization) [H].
2. **Command selection over the triples**: the loop (`0x1400675c0:260-520`)
   mimics decoder `0x14002d170`'s history-table machine.  For each input
   triple it looks up a previous history entry by `(B & 0x3ffff)` hash and
   compares class/key fields to find the longest reusable run; it chooses
   one of the four decoder command forms:
   * **regular entry**: encode A, B, C with `0x140069150`/`0x140069c10`/
     `0x140069600` using contexts `bitlen(previous.A/B/C)` (the same
     `MAP_A`/`MAP_B` code tables, built from `0x14000a716/0x14000a71e`
     mirrors at `0x14008f0a7` etc.);
   * **copy-B entry** (A and C equal to an earlier history entry): encode
     A, C, and a `piv` delta with `0x14006ae00`/`0x14006a5e0` selecting a
     prior B value;
   * **run command**: when a run of descriptors can be reused, encode a
     run count via `0x14006ae00` and a `piv` via `0x140069c10`/`0x14006ae00`,
     copying history entries with `~piv` indexing;
   * **flush command**: encode the flush/finish binary sequence at each
     ~8 MiB batch/flush boundary (the finalizer's staging array and
     0x10000-entry history ring are flushed using the flush encoding at
     `0x1400675c0` lines ~420-520), matching decoder flush semantics.
   The command/entry encoders (`0x140069150`, `0x140069600`, `0x140069c10`,
   `0x14006a320`, `0x14006a5e0`, `0x14006ac20`, `0x14006ae00`, `0x14006b130`)
   are the **inverse** of the corresponding decoder value decoders
   (`0x14002dc90/2e160`, `0x14002eab0`, `0x14002e630`); they append events
   to the local event vector which is backward-rANS encoded into the blob
   (`f1..f4` first, then descriptor entries in reverse order).
3. `FUN_14006b2b0(E+0x340, &E+0x3d8, f4)` (called before the finalizer)
   sorts/merges the triple array by its key (`B`/hash with shift f4) and
   builds the `puVar12` array passed as `param_2` to `0x1400675c0`
   (`0x140044340:357-361`); `f4` selects the bucket shift for the
   0x10000-entry lookup table (`value >> f4`), matching WP8's f4 formula.
   `0x14006b2b0` also computes the hash of each triple; exact sort/tree
   structure [M/H].
4. The finalizer returns the blob byte length (stored at `p+0x204` and
   `p+0x1c8`; blob pointer at `p+0x1c0`), and `0x140044340` stores it in
   the thread param for main to emit as `u32 N + blob`.

Blob wire semantics (decoder side) are fully documented in WP8 §2: four
initial value fields, then the descriptor command stream inside the same
15-bit adaptive rANS; the encoder must reproduce the same model update
arithmetic (different init template than the LZ models, `0x14006ded0`), the
same code maps and the same four command kinds.  For a no-match stream the
encoder emits one regular entry `{A=chunk_len,B=0,C=0}` (sum A = chunk
length), giving the deterministic size-only blobs of WP3 §5; our finalizer
construction must at minimum reproduce this minimal blob.

### 5.3 ldmf options [C/M/H]

* **`-ldmf[0|1]`**: header byte8 bit0; `E+0x1f4`.  When 0, no ldmf worker,
  no blob (`N` omitted), no ldmf tokens; payload is identical to ldmf1 when
  no long matches exist.  In `mtt1` validation forces ldmf=0 (cfg+0x0c
  cleared in `0x140002c30`, confirmed) and the header bit is 0.
* **`-ldl[5..12]`** (`E+0x1f5`, stored as code ldl-5): minimum match
  granularity exponent.  Used in the matcher as `1<<ldl` unit size/masks and
  hash power (`L+0x28`); larger ldl means larger unit quantization, fewer/
  shorter matches (observed `-ldl12` increases N from 211 to 206, loses a
  256-byte piece, changes payload).  It is not in the global 9-byte header;
  only the blob/payload reflect it.
* **`-lde[0..2]`** (`E+0x1f6`): selects one of the three matcher clones via
  `0x14008ede8`; observed `-lde2` produces extra early split(s) in the blob
  (N 212 vs 211) with same total coverage and payload.  Exact clone
  differences are minor heuristic variations in search/accept thresholds
  (open to line-diff).
* **`-ldc[0..9]`** (`E+0x1f8` = `1<<((ldc+31)&31) capped 0xff`, 0 for
  ldc=0): stored at `L+0x08`; controls hash-table/memory ratio and gates
  extra chain-lookup branches in the matcher (`0x14003ae60:523+` tests
  `lVar27 = *(L+8) != 0`).  Observed `-ldc0` same as default, `-ldc9`
  similar to `-ldl12` (N 209, payload 1705).  Not in header.
* **`-ldmfTempPath/ldmfMaxMemoryUsage/ldmfDeleteTmp`** in `CLS.ini` are
  **decoder-side only** (VM temp spilling); the packer creates only the
  output `.tmp` staging file.  The encoder ldmf worker uses RAM buffers
  allocated in `0x14006ce10` (two 4 MiB buffers, 0x10000-entry tables,
  `uVD` etc; see WP8 §2.8 for decoder VM details).

### 5.4 Interaction with parser/block splitting and ldmf token case 4 [C/M/H]

* Parser sees ldmf candidates in `E+0xcc8` (`local_1d0` at
  `0x140054040:385,3545-3658`): it recognizes a long match descriptor with
  `*(u32*)(local_1d0+2)==len`, `local_1d0[0]`/`[1]` source/dest addresses,
  `*(u32*)(local_1d0+0x14)` weight, and computes a price
  `iVar37 = 0x40000` or `uVar24*0x3000 + ...` (line 3575-3580) depending on
  whether a matching triple entry already exists in `E+0x3d8`
  (`0x14004c010` merge logic checks the last entry for contiguous
  destination/source and total length < `0x8000`, lines 325-331).  It emits
  a parser node kind 4 with length `+6`, source/dest in `+8/+0x10`.
* In the token coder (`0x14004c010:319-354`) case 4:
  * tries to extend the last triple `E+0x3e8[count-1]` when
    `E+0x3f8 < count`, `last.B + last.C == arg2`, `last.A + last.C == arg1`,
    and `last.C + len < 0x8000`; adds `len` to `last.C`;
  * otherwise appends a new 0x18-byte triple `{arg1, arg2, len}` to the
    `E+0x3d8` array (growing by doubling from 0x1000 entries);
  * advances `E+0x2c8` by `len`, sets last byte, and updates model state via
    `0x140093cb0` (`a2b0` all 0x0d); **no event is appended** (no token
    bits).  This is the encoder's mechanism for "free" long-distance copies;
    the decoder aligns them from the blob's descriptor stream / LD0/LD1
    thresholds rather than a token code (WP8 §2.5).  Whether every
    ldmf match is gated by a preceding token or taken automatically at the
    decoder side is an important integration check for the loly encoder
    (§8).
* Block splitting: ldmf covers a whole thread stream chunk across blocks in
  `mtt0`; the matchfinder state (`L`) persists across blocks, and
  `0x140044340` appends a closing triple per thread after all blocks.  In
  `mtt1` ldmf is forced off.  The finalizer runs once per thread after all
  blocks (in `mtt0`), producing one blob per stream header.
* The blob does not contain explicit per-block boundaries beyond descriptor
  cumulative positions `A`; decoder consumes descriptors lazily while
  decoding the core LZ stream (WP8 §2.4), so encoder triples must align with
  the actual token-coder output positions.  The token coder builds them
  during the same pass, guaranteeing alignment.

---

## 6. Multithreading, staging, determinism

### 6.1 Thread count, chunking and header [C]

* `mt` (cfg+0x21 stored as atoi-1; validation clamps low 4 bits +1, so
  `-mt0` wraps to 16 threads) sets header byte6 high nibble (`mt-1`), the
  number of encoder threads, and the stream split.
* `mtt0` (default, `-mtt0`, bit31=0):
  * The input is split into `S=mt` contiguous chunks by round-robin block
    dispatch (full rounds of `block_size` bytes per thread; final partial
    round splits remainder q/r with thread0 getting remainder).  Each
    thread's chunk is a contiguous slice of input?  The round order reads
    thread chunks sequentially per round: round r, thread t gets input slice
    at `r*S*block_size + t*block_size`?  The code's descriptor assignment
    is sequential per round/thread, and per-thread `H`/ldmf blobs correspond
    to each thread's own chunk of size ~n/S; WP3 verified chunk sizes
    `[8965,8962,8962,8962]` for mt4/35851 (thread0 q+r) and mt2 3 MiB
    chunks.  Each thread's output is one stream: `[blob?][u16 maxclass]
    [u32 V][H][one or more data records]`; main emits all stream headers
    after all threads complete, then `.tmp` records in **round-major,
    thread-minor** order.
  * Blocks are `block_size = (mtb_code+1)<<21` (2 MiB units; validation
    clamps to size/dict as in `encoder-options.md` §1.6).  Header byte7
    stores `ceil(min(input,block_size)/2MiB)-1` (3 bits).
  * **Determinism**: for a fixed input + options + `mt`, output is
    deterministic (threads write to independent slots; detector workers are
    per-thread; main waits in fixed order).  Changing `mt` changes chunk
    boundaries, per-stream model reset points, stream headers/H/ldmf blobs
    and record ordering → different bytes; decoder must use the same `mt`
    (header byte6) in `mtt0`.  Changing `-mtb`/`-d` changes block boundaries
    and header byte7 similarly.
* `mtt1` (`-mtt1`, bit31=1):
  * validation forces `ldmf=0` (header byte8 bit0 cleared) and clamps dict/
    block size: `v = min(0x20000000, max(dict<<24, (mtb+1)<<21) &
    0xff000000)`, then `dict = v>>24`, `mtb = (v>>21)-1` (so a 16 MiB dict
    gives `mtb=7` = 16 MiB block, header byte7=7).
  * main writes a single `u16 ceil(max payload/0x10000)` then, per block
    (round-major/thread-minor), inline `u32 V + H + u32 L + data`; each
    block is self-contained (models reset per block in `0x140044340`'s outer
    loop, `H` ends with `type=0x3f len=0` marker); no stream headers or
    ldmf blobs.  `mt` only schedules blocks; block contents/order are
    sequential input blocks of `block_size`, so output bytes should be
    independent of `mt` for fixed block size (verify against oracle; §8).
    Decoder derives its thread count from `CLS.ini`/memory config, not from
    header byte6 (WP8 §1.2).
* **Block size caps**: validation caps `dict` to
  `[1, min(127, ceil(S_eff/16MB))]` and `mtb` to
  `[0, min(255, ceil(S_eff/2MB)-1)]` where `S_eff=S/mt` for mtt0 (so `mt`
  indirectly clamps header fields/block size).  Maximum encoded header dict
  code 127 (2 GiB) but byte7 only 3 bits (block code max 7 →16 MiB displayed
  in observed header due to 3-bit field; code stores truncation? see
  `stream-format.md` §3); exact handling >16 MiB is open.

### 6.2 Synchronization [C]

* Main ↔ worker: per-thread `p+0x20` block-available event, `p+0x28` block-
  done event; main waits on all done events in thread order per round.
  Shared-state critical section coordinates allocations/events; worker
  startup `CreateThread` with priority -1.
* Worker internal: detector has its own thread pools + events
  (`0x140022290`), `WaitForMultipleObjects` in `0x140044d70`; each encoder
  has LZ/rolz/ldmf workers with events + critical sections started in
  `0x14006ce10` and torn down in `0x140044340` at end / per mtt1 block.
* `-ac`: sets `E+0x203`, allocates `E+0x50..0x53`, sets `E+0x2e8` before
  each sub-block; matchfinder threads copy `E+0xd0`→`E+0x280` under
  `E+0x298` and run `0x140043380` to precompute candidate prices into
  `E+0x288` while the parser/token coder waits via `E+0xb28`/`E+0x298`
  before consuming.  Because the prices/models are copied exactly, output
  should be identical to `-ac0`; this needs oracle confirmation (§8) and is
  a concurrency optimization only.
* `0x14006ce10` also creates model worker pools only when options need them
  (`lm!=0`, `rt!=0`, `ldmf!=0`); cleanup `0x140044340:229-281` handshakes
  each.  `E+0x4d0` disables per-type statistics overhead.

### 6.3 Temp files and staging [C]

* Only one temp file: `output_name + ".tmp"` created `"w+b"` at start; all
  data records (mtt0: `[u32 L][data]`; mtt1: inline `[u32 V][H][u32 L][data]`)
  are written there during rounds; after all rounds a `u32 0` terminator is
  appended; main writes the 9-byte settings, per-stream headers (`ldmf blob`,
  `u16 maxclass`, `u32 V + H` for mtt0; `u16` for mtt1), then copies `.tmp`
  to output, fsync/close, and deletes `.tmp`.  No ldmf temp files are created
  by the packer (`CLS.ini` ldmf temp is decoder-side; WP4 §6).
* The final 4-byte zero terminator is not part of a block record.

---

## 7. Encoder-only tables, constants, dead/legacy options, fidelity

### 7.1 Encoder-side tables (duplicated decoder tables at packer VAs) [C]

| packer VA | size/type | meaning / decoder counterpart |
|---|---|---|
| `0x14008f380` | 100 u8 | context byte → model state id (`0..13` or `0x63` sentinel); mirror of decoder `0x140005ac0` (`1f→2,23→3,27→4,2f→0,31→1,37→5,38→6,3a→7,3d→8,41→9,45→10,46→11,47→12,48→13`) |
| `0x14008f100` | 0x25×16 u8 | chunk type → 16 model-ID list (detected); mirror decoder `0x140005b40` rows |
| `0x14008f1f0` | 16 u8 | fixed model-ID list `0x0f..0x1e` when `dt=0` |
| `0x14008eef0` | 37 u8 | type → position-context mask; mirror decoder `0x140005a98` (`0,0,1,0,3,7,15,15,15,0,0,0,1,3,7,15,0,1,1,3,0...`) |
| `0x14008ee60` | 64 u8 | chunk type → first-header symbol map (`0..8→0..8, 12..15→9..12, 0x3e→14, 0x3f→13, 0x10..0x13/0x20..0x24→15 escape`; unused 9..11→0) |
| `0x14008eea0` | 64 u8 | escape alphabet index map (`0x10..0x13→0..3`, `0x20..0x24→4..8`) |
| `0x14008eee0` | 16 u8 | aux-present flag per type (1 for types 1..11) |
| `0x14008ef18` | 4 u32 | aux→logical-size multipliers `{2,4,4,4}` for types 5..7 |
| `0x14008f060/70/8f/9f/a7` | byte tables | code-length/value code tables used to build the 0x8a0-entry encode/decode lookup tables in `0x140066800` (`0x14008f060` len-code bases, `…70` dist bases, etc.) |
| `0x140093c60..0x140093cbf` | 6×16 u8 | model-state transitions: `93c60` literal (`a260`), `93c70` match `a270`, `93c80` rep `a280`, `93c90` short-rep `a290`, `93ca0` special `a2a0` (all 0x0f), `93cb0` ldmf `a2b0` (all 0x0d) |
| `0x140093eb8` | 7 ptrs | detector classifiers for types 1..7: `0x140003500, 6830, 9d00, d1c0, 106b0, 110d0, 11b00` |
| `0x14008ede8` | 3 ptrs | ldmf matcher variants for `lde=0,1,2`: `0x14003ae60, 0x14003ddf0, 0x140040420` |
| `0x14009419f/941b5/941cb` | byte tables | rep class/index tables used by `0x140062980` (`-rep` class selection) |
| `0x14008fa60` | 0x4000 bytes / 8192 u16 | price table (mirror of decoder `0x140005e60`), indexed by `(C[j]-C[i])>>2/3` |
| `0x1400a38e0/38f0/3920/3be0/4040/4050/4080/4090/2ec0/4400/3c20/3c40` | target/reset rows | 16/8-symbol CDF target rows and model-reset ramps (mirror decoder target tables `0x140001f00/1c10/2980/2f20…`) |
| `0x1400a2960/2a00/2b00/2d00/2d40` | worker tables | detector worker function/mode descriptors (WP4 §4) |
| `0x1400a3e20..0x1400a4028`, `0x1400a4300..0x1400a4390` | ptr records | special-model encoder helper function tables (raw/DXT) |
| `0x1400a2ec0/4400` etc | target rows | DXT/raw special-model target rows |

Note: the decoder's tables were extracted in WP5/WP6/WP7; the packer
duplicates are semantically identical but at distinct VAs (important for
static tracing; a loly encoder can generate both from shared constants).

### 7.2 Dead / legacy / undocumented options and code [C/M/H]

* **`-rt`** (`E+0x1fc`, header bits 43-44): `0` LZ only (default), `1`
  LZ+rolz (`0x140043cf0` also started), `2` rolz only — validation accepts
  `0..2`, header stores 2 bits, but **the LZ matchfinder thread is only
  started when `rt<2`**, while parser/token coder still expect `E+0xcb8` LZ
  candidate list; `-rt2` crashes the packer under Wine (WP3).  Hypothesis
  [H]: `-rt2` leaves LZ candidate slot uninitialized/NULL and crash is the
  missing LZ worker.  `-rt1` payload is mostly unchanged on ordinary data
  (WP7); class-11 decode path is in decoder but encoder rolz matcher is
  barely characterised.  loly writes `rt=0` by default; `a --rolz` writes
  `rt=1` with `rd=27` and its own matcher (`src/c/lolz_enc_rolz.c`).
* **`-lm`** (`E+0x1fd`, header bits 40-42): author calls non-functional;
  encoder has real branches for lm 0..4 (extra literal model buffer
  `E+0xe0` and alternate literal encoders `0x14004e610/64530/648f0/65590`,
  `0x14005b020/5ab40`, parser alternate literal nodes kind 1, state machine
  still uses `0x093c60`).  Decoder main docs found no use of `b60` other
  than allocation/free, and at default lm=0 the parser emits only kind-0
  literal nodes; non-zero lm streams are suspect/broken (see §8 item 3, 8);
  use lm=0 in loly.  Note `0x140065370` (kind0 path) writes literal bits
  b0=0,b1=0 correctly, while `0x140053e20` (kind1 path) writes b0=0 and a
  b1=1 when the sentinel shortcut does not apply — an apparent
  original-binary inconsistency for lm>0.
* **`-pc`** (`E+0x201`, header bits 20-22): ignored by encoder when `-dt1`
  because every detected chunk type overrides the position mask via
  `0x14008eef0`; still written to header and used for `-dt0`/type>=0x25
  rows.  Author notes ignored with detect.
* **`-al`, `-x`, `-tt`, `-oh`, `-os`, `-fba`, `-fbb`, `-mc`, `-rmc`,
  `-ac`**: encoder-only controls not in global header; affect token choice
  (price/parse/search) or concurrency, not decoder format.  Do not need to
  be reproduced byte-exactly; a loly encoder can expose simpler equivalents
  with better defaults.  (Requirement: valid streams; header only carries
  model geometry.)
* **`-dta`, `-dtf`**: undocumented detector flags (accepted and stored at
  cfg+0x47/0x49, gate extra detector worker channels/4-worker group);
  semantics not named in strings; no observed effect on ordinary samples.
* **States 9..13 / types 32..36 (float0..4) and DXT/BC5 type 8**: decoder
  context rows exist for types 32..36 but classifier has no entry and
  decoder switch states 9..13 have no handler; type 8 BC5 has no classifier
  and empty row.  Dead in v22c4b; encoder never emits them.
* **Internal flags cfg+0x05/0x28** (default 1, no CLI): copied into header
  bit29 / `E+0x210`, `E+0x250` (7 or 0x16), model initialization branches;
  must be kept at defaults for v22c4b compatibility.
* **Dead generic message table** `0x140094880` / usage strings: Intel
  runtime dead data, not encoder logic (WP4 §1.4).

### 7.3 What must be reproduced for compatibility vs what may be improved

**Mandatory for every stream accepted by the original decoder / refdec**
(see `PROJECT.md` fidelity policy):
1. 9-byte settings layout and validation header clamping; correct 72-bit
   packing of model/geometry fields `bm,bc,bll,blr,blo,pc,dmX,dmY,lm,rt,
   cm,mtt,mt,rd,dict,mtb,ldmf,gm`.
2. Outer framing: 9-byte header; per-stream `[ldmf blob if ldmf][u16 max
   block class][u32 V][H]` (mtt0) or single u16 + inline `[V][H][L][data]`
   blocks (mtt1); `.tmp` record `[u32 L][data]`; final `u32 0`; round-major
   order in mtt0; header emission before data copy.
3. Exact probability model definitions/update arithmetic for every decoder
   model used: 14/15-bit binary shifts, 16/8-symbol CDF thresholds/targets/
   shifts, cm=0/1 mixing weights, literal model offsets, DXT/raw special
   model updates, ldmf blob model and value encoders.  These are **not**
   negotiable because probabilities are implicit in the stream; any
   deviation desynchronises the decoder.
4. Chunk header wire format: type reuse binary, type symbol/escape maps,
   value-tree encoding of output length/payload length/aux, type 0x3f raw
   and end-marker semantics; payload rANS state framing (backward written,
   4-byte LE state prefix, event interval encoding).
5. Token grammar equivalences so decoder consumes exactly what encoder
   meant: literal token decision bits (respecting `mstate==99` second-bit
   rule), match classes 0..15 distance/length/rep semantics and history
   updates, special state 0..8 fixed widths and model dispatch, ldmf
   descriptor/blob semantics and alignment, chunk boundaries/end marker.

**May be improved / need not be byte-identical to original:**
* Matchfinder structure (hash/BST/hash-chain, `-mc`, candidate limits) and
  parser algorithm/DP/cost tables (can use better parsing, length limits,
  fewer heuristic shortcuts); only token choices and valid model-event
  stream matter.
* Detection algorithm/classifier heuristics and width estimation: a loly
  encoder can use a simpler/stronger classifier producing valid chunk types
  (0..15, 0x3e/0x3f) and aux; exact original classifier output not required.
  Could even choose no detection (`-dt0` type 0x3e) as a baseline.
* Chunk merging/splitting policy, raw fallback thresholds, rolling window
  copy granularity, memory layout, thread scheduling/round-robin details
  (must still keep framing/record order compatible), `-ac` concurrency,
  statistics/console messages.
* ldmf matcher/parser clone heuristics and descriptor partitioning: any
  valid descriptor stream matching decoder state machine and your tokens is
  acceptable; `lde` variants are just encoder heuristics (interpret `-lde`
  as effort knobs or ignore/improve).
* Original bugs/limitations (unchecked stream errors, `-rt2` crash, memory
  pressure quirks, 0-byte input page fault, dead options): do not reproduce.

---

## 8. Open questions and implementation roadmap

### 8.1 Explicit open questions / confidence gaps

1. **Detector classifier internals** [H]: the large SIMD classifiers
   (`0x140003500/6830/9d00/d1c0/106b0/110d0/11b00`, `0x140019760…`,
   `0x140012580…`) and `0x140047ba0` propagation scoring are only mapped at
   flag/IO level.  Need exact equations if byte-compatible detection is
   desired; for loly a simpler classifier is allowed.  Why smooth raw16/24/32
   gave aux=0 while raw8 gave width hints is unexplained.
2. **Parser node semantics / DP tie-breaking** [M/H]: node fields `+0x18..
   0x73` snapshot/state layout, exact sorted insertion policy, literal-run
   expansion (kinds 6/7), `-x` branches, `-al` effect, `-fba/-fbb` intent,
   and the `local_1d8` long-match state need line-level transcription/ablation
   tests.  Current report gives VAs and roles.
3. **State-bit rule for literal kind 0 vs 1** [M/H]: `0x140065370` /
   `0x140053e20` encode one or two literal token bits depending on
   `0x14008f380[ctx] >= 0x63` and `lm` (`lm in {0,3,4}` vs `{1,2}`).  Need
   verify against decoder traces that the chosen node kind always matches
   decoder's `mstate`/second-bit rule; potential original quirk for lm1/2 in
   sentinel contexts.
4. **ldmf blob finalizer details** [M/H]: exact command-selection search
   over triple history (regular/copy-B/run/flush), `f1..f3` source
   (`p+0x208/20c/210` looked uninitialized in main thread-param setup,
   probably actually populated/overlapping or harmless zero/one hints),
   exact `0x14006b2b0` sort/hash tree, and byte-level rules for splitting
   matches/units; verify by generating minimal blobs and comparing with refdec.
   Also confirm `-lde0/1/2` clone differences and `-ldc` gate exactly.
5. **ldmf token/decoder alignment** [M/H]: encoder case 4 emits no LZ token
   events and only records descriptors; confirm decoder's automatic LD0/LD1
   check reproduces matches at exact times and that block boundaries/partial
   final blocks align (especially when a ldmf match crosses a 0x8000 sub-block,
   chunk boundary, or block end).
6. **`-ac` determinism** [H]: `0x140043380` must produce identical token
   decisions to the non-ac path; compare oracle packs `-ac0` vs `-ac1`.
7. **`-rt2` crash & rolz encoding** [M/H]: confirm missing LZ worker; rolz
   worker candidate format/class-11 encoder exact semantics; `-rt1` output
   differences.
8. **`-lm` compatibility** [M/H]: encoder model-B buffers and alternate
   literal paths vs decoder possible lack of `b60` usage; test `-lm1..4`
   streams with original decoder/refdec; until verified keep lm=0.
9. **Large dictionaries / block size >16 MiB** [H]: header byte7 only 3 bits
   (`ceil/2MiB -1` max7=16 MiB); validation allows larger dict/mtb; check
   original encoder truncation/behavior and whether decoder accepts; loly
   should cap to valid 16 MiB or verify header field.
10. **Thread/round details & mtt1 independence** [C/H]: verify bytes across
    mt values for mtt1 and across `-ac`; confirm `mt` split formula for
    remainder and block descriptors (WP8 pieces confirmed).
11. **Unused/undocumented flag cfg+0x28 and cfg+0x05** [H]: copied to E/header;
    only keep default value.
12. **`0x14008fa60` exact price scaling/rounding** [C for table, M for
    formula]: confirm `>>2` vs `>>3` index selection in each helper; it only
    affects parser decisions (not decode), so loly may use its own pricing.

### 8.2 Prioritized implementation roadmap for `loly a`

Goal per PROJECT: emit valid v22c4b streams decodable by `tools/ref/lolz_refdec.py`
and oracle, with good ratio/speed; byte-identical encoder output is not
required.  Because model arithmetic must be exact anyway, port the decoder's
model functions first (shared with decoder core), then build encoder choices
on top.

**Phase 0 — shared core + test harness (highest priority)**
- Port/extend `src/c/loly_tables.{c,h}` with encoder-needed constants: target
  tables, price table, type/mask maps, state transitions; verify against
  `wp15` extractions.
- Implement C event queue (`EvVec`) + backward rANS writer + binary 14/15,
  16/8-symbol encoders, valtree encoder (`0x14004a9b0` inverse of
  `0x14003b430`), chunk-header encoder (`0x14004a560`).  Unit-test each by
  comparing event traces/bytes against a Python model derived from
  `refdec-notes`/`entropy.md` and by decoding synthetic streams with the
  Python reference decoder.
- Harness: generate streams for small dirs, run `tools/ref/lolz_refdec.py`
  and (when allowed/available) oracle decoder; assert byte-exact
  reconstruction; fuzz header/fields.

**Phase 1 — minimal valid encoder (single-thread, no detection)**
- Emit 9-byte header (default `mv=0`, cfg values matching refdec), `mtt0
  mt1`, `ldmf0`, block `< = block_size`, no ldmf.
- Start with per-block single chunk `type=0x3e` (`-dt0` fallback; row0x24,
  model list `0x0f..0x1e`) or type 0x3f raw fallback paths.
- Implement literal-only token stream first: exact literal model updates
  for cm=1 (default), lm=0, `pc`/`bm`/`blo/bll/blr/bc` context formulas;
  two binary decisions with correct `mstate==99` handling; literal nibble
  events; then H stream with chunk header tree0/tree1/tree2 and end marker
  `type=0x3f,0`; final outer `u32 0`.
- Validate: decode with refdec; once works, add simple LZ matches:
  class 1/2/3 using exact match-class models (`0x1400538f0` mirror)
  and decoder distance/length encoding (implement encoder of classes 1/2/3
  from `lz-core.md` §5.2-5.5); rep classes 0/4..10/12..15.
- Test ratio on corpus; compare to original oracle as sanity (not byte equal).

**Phase 2 — matchfinder / parser (quality)**
- Implement a real hash-chain or BT matchfinder (can start with simple
  hash chain, minlen 3/4) producing candidates; implement greedy or small
  DP parser (`tt=1`, limited horizon) with correct literal/match prices
  (use simple estimated prices; cost affects only ratio).  Always emit
  exact decoder-compatible token model updates after choosing tokens.
- Add chunk builder merging/rollback semantics (raw fallback restores model
  snapshots), size limits, termination marker.

**Phase 3 — detection & special models**
- Implement a conservative detector producing valid types 1..7,12..15 or
  fallback 0x3e; for DXT/raw types implement special state 0..8 encoders
  mirroring decoder model updates (WP7 `detect-models.md`/`refdec-notes`),
  `dmX/dmY/gm` geometry and width aux estimation; test against controlled
  samples (`wp3/samples` DXT/raw streams) and decoder.
- Initially `-dt0` suffices for correctness; detection improves ratio.

**Phase 4 — ldmf (optional/big ratio)**
- Port ldmf blob format + model encoder/decoder state machine (shared with
  decoder; implement the inverse of `0x14002d170` command grammar and value
  encoders using `0x14006...` layout in this report/WP8).  First emit valid
  blob with single no-match entry `{A=chunk_len,B=0,C=0}` for any stream with
  `ldmf=1`; verify refdec parses it.
- Then implement long-match search + triples using current parser positions;
  start with simple matcher (ldl=8, simple hash table), emit descriptor
  stream matching actual matched spans; verify with refdec and oracle on
  repetitive large inputs (e.g. WP3 `ldmf_21m.bin` style).  `-lde/-ldc` can
  map to loly effort parameters rather than clone internals.

**Phase 5 — multithreading, mtt1, options, polish**
- Implement mtt0 multi-thread split/round scheduling and per-stream
  H/blob/header emission (or start with mt1 + mtt0 mt=1 which are fully
  valid); implement mtt1 independent blocks (easy, no ldmf).
- Map legacy options to loly options; keep header fields consistent; add
  `--json/--stats`; ensure safe temp handling/atomic publish per CLI.md.
- Performance: C hot paths; optional `-ac` equivalent not needed initially;
  consider improving prediction/detection/parser beyond original while
  keeping model arithmetic exact.

**Testing checklist**
- Roundtrip all `tests/` fixtures and `wp3/samples` (with refdec; original
  decoder oracle when available).
- Generate randomized inputs/options (header matrix from `stream-format.md`
  §2), including mtt0/mtt1, mt 1..4, block sizes, detection off/on, ldmf
  on/off, cm0/1, pc/dm/gm/lm/rt header options; assert decode output == input.
- Check raw fallback path, chunk merging/rollback, end markers, empty/small
  inputs, multi-block and multi-thread streams, ldmf blobs (no-match and
  match cases), malformed-input guards (loly decoder safety).
- Measure ratio/speed vs original level presets; do not require byte equality.

---

## Appendix A — quick index of key encoder VAs

```
main/CLI           0x140001000 0x140002420 0x140002c30 0x140002f20
ctx init/alloc     0x140066800 0x140067460 0x14006d5d0 0x14006c890
thread proc        0x140044340
block/records      0x14004ae40 0x14004ba50 0x14004c010 0x140054040
chunk header       0x14004a560 0x14004a9b0
matchfinders       0x140042c70 (LZ) 0x140043cf0 (rolz) 0x1400429f0 (ldmf)
ldmf variants      0x14003ae60 0x14003ddf0 0x140040420
ldmf helpers       0x14003d500 0x14003d6b0 0x14006b2b0 0x1400675c0
ldmf sub-encoders  0x140069150 0x140069c10 0x14006ae00 0x140069600
detector init/run  0x140022290 0x140044d70 0x140047ba0 0x140042b00/42b70
classifiers        0x140003500 0x140006830 0x140009d00 0x14000d1c0
                   0x1400106b0 0x1400110d0 0x140011b00 ...
model/token codecs 0x1400538f0 0x140053e20 0x1400514e0 0x140052d30
                   0x140052f40 0x14004fba0 0x14004e400 0x14004e610
                   0x140064c30 0x140065370 0x140064530 0x1400648f0
                   0x140065590 0x140062d80 0x140062980 0x1400623a0
                   ...
prices             0x14005a7f0 0x14005ab40 0x14005b020 0x14005b360
                   0x14005ba40 0x14005ce60 0x14005c3c0 0x14005c7e0
                   0x14005ca10 0x140059ad0 0x14005a040 ...
-tables            0x14008f380 0x14008f100 0x14008f1f0 0x14008eef0
                   0x14008ee60 0x14008eea0 0x14008eee0 0x14008ef18
                   0x140093c60 0x14008fa60 0x1400a3be0..0x1400a4400
```
