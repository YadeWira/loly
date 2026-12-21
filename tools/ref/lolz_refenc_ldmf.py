#!/usr/bin/env python3
"""
loly - reference *ldmf* encoder prototype (Python 3 stdlib only).

Wave 8 prototype: encodes lolz v22c4b-compatible streams with the settings
`ldmf` bit set, including the per-thread ldmf blob (adaptive rANS descriptor
stream) and long-distance match pieces outside the dictionary window.

It imports and extends the existing reference modules without modifying them:
  * tools/ref/lolz_refdec.py  -- ldmf model template and static tables
  * tools/ref/lolz_refenc.py  -- rANS event queue, model/event primitives,
                                 LZ token model state and greedy matcher

What is implemented
-------------------
1. ``LdmfBlobEncoder``: exact inverse of the reference decoder's ldmf blob
   value codecs (``0x14002dc90/2e160/2eab0/2e630``) and descriptor command
   encoder.  Emits the four header fields ``f1..f4`` followed by regular
   history entries (``A,B,C``).  For a stream with no long-distance matches the
   blob is the original packer-equivalent single entry ``{A=size,B=0,C=0}``
   (byte-identical to WP3 no-match blobs).  For active matches it emits the
   match piece entries, a closing entry (``A=remaining,B=0,C=0``) and the final
   flush command, reproducing the decoder's lazy descriptor/flush/pipeline
   semantics.
2. ``find_ldmf_spans``: simple long-distance match finder over the whole input
   (default grid step 16 bytes, configurable).  It only selects matches whose
   source is farther than the dictionary window and whose source spans advance
   monotonically without overlap, matching the descriptor construction.
3. ``encode_stream_ldmf``: single-thread ``mtt0`` encoder with block splitting
   (header byte 7 according to dictionary/input), one chunk per block, proper
   per-thread ``[N][blob][u16 A][u32 V][H]`` header, round-major records, and
   ldmf-aware token encoding (skipping long-match spans without LZ events,
   updating ``lit_state`` via ``A2B0`` exactly like the decoder).

Usage:
    python3 -I lolz_refenc_ldmf.py <input> <output.lolz> [options]

Options:
    --ldmf 0|1            emit ldmf flag/blob (default 1)
    --dict F              dictionary field in 16 MiB units (default auto)
    --ldmf-step N         long-match finder grid step in bytes (default 16)
    --ldmf-min-len N      minimum long-distance match length (default 256)
    --chunk-size N        encoded sub-chunk size within a block (default 262144)
    --no-raw-fallback     never emit type-0x3f raw chunks
    --quiet               suppress stats line
"""
import sys, os, struct, bisect, zlib

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
import lolz_refdec as dec
import lolz_refenc as enc


# ============================================================================
# 1. ldmf blob inverse rANS encoder (decoder primitives in lolz_refdec§5b)
# ============================================================================

_LDMF_MODEL_CACHE = None


def _ldmf_model_template():
    global _LDMF_MODEL_CACHE
    if _LDMF_MODEL_CACHE is None:
        _LDMF_MODEL_CACHE = dec._ldmf_build_model()
    return _LDMF_MODEL_CACHE


class LdmfBlobEncoder:
    """Forward adaptive coder for the per-thread ldmf descriptor blob.

    Maintains the exact same model buffer and update arithmetic as
    ``dec.LdmfBlobDecoder`` / ``dec.LdmfState``; events are appended forward
    and flushed backwards as one 15-bit/14-bit/16-bit adaptive rANS stream.
    """

    def __init__(self):
        self.M = bytearray(_ldmf_model_template())
        self.ev = enc.EvVec()

    # -- model u16 helpers --------------------------------------------------
    def u16(self, off):
        return struct.unpack_from('<H', self.M, off)[0]

    def w16(self, off, val):
        self.M[off:off + 2] = struct.pack('<H', val & 0xFFFF)

    # -- binary decisions ---------------------------------------------------
    def bin_enc(self, off, bits, shift, bit):
        """Encode one binary decision (inverse of dec.Rans.bin)."""
        p = self.u16(off)
        m = 1 << bits
        if bit == 0:
            self.ev.add(0, p, bits)
            self.w16(off, p + ((m - p) >> shift))
        else:
            self.ev.add(p, m - p, bits)
            self.w16(off, p - (p >> shift))

    def bin15(self, off, shift, bit):
        self.bin_enc(off, 15, shift, bit)

    def bin14(self, off, shift, bit):
        self.bin_enc(off, 14, shift, bit)

    def bin16(self, off, shift, bit):
        self.bin_enc(off, 16, shift, bit)

    # -- adaptive threshold symbol models -----------------------------------
    def sym16(self, thr_off, tgt, shift, sym):
        if not (0 <= sym < 16):
            raise ValueError("sym16 symbol out of range: %r" % (sym,))
        th = [self.u16(thr_off + 2 * i) for i in range(16)]
        lo = th[sym]
        hi = th[sym + 1] if sym < 15 else self.u16(thr_off + 0x20)
        self.ev.add(lo, (hi - lo) & 0xFFFF, 15)
        row = tgt[sym]
        for k in range(16):
            old = th[k]
            d = dec.s16((row[k] - old) & 0xFFFF) >> shift
            self.w16(thr_off + 2 * k, old + d)

    def sym32(self, thr_off, tgt, shift, sym):
        if not (0 <= sym < 32):
            raise ValueError("sym32 symbol out of range: %r" % (sym,))
        th = [self.u16(thr_off + 2 * i) for i in range(32)]
        lo = th[sym]
        hi = th[sym + 1] if sym < 31 else self.u16(thr_off + 0x40)
        self.ev.add(lo, (hi - lo) & 0xFFFF, 15)
        row = tgt[sym]
        for k in range(32):
            old = th[k]
            d = dec.s16((row[k] - old) & 0xFFFF) >> shift
            self.w16(thr_off + 2 * k, old + d)

    def bit_tree(self, off, nbits, node_mask, value):
        """Encode the nbits residual of ``value`` (value in [2^n,2^(n+1)))."""
        node = 1
        for i in range(nbits - 1, -1, -1):
            poff = off + node * 2
            bit = (value >> i) & 1
            self.bin14(poff, 4, bit)
            node = (bit + 2 * node) & node_mask

    # -- ldmf value codecs --------------------------------------------------
    def f_2dc90(self, base, ctx, value, node_mask=0xFFF):
        """Inverse of dec.LdmfBlobDecoder.f_2dc90 / f_2e160."""
        if not (0 <= ctx < 48):
            raise ValueError("ldmf value context out of range: %d" % ctx)
        if value == 0:
            self.bin15(base + (2 if ctx != 0 else 0), 5, 0)
            return
        if value < 0:
            raise ValueError("negative ldmf value")
        self.bin15(base + (2 if ctx != 0 else 0), 5, 1)
        n = value.bit_length() - 1
        if n > 46:
            raise ValueError("ldmf value too large: %d" % value)
        if n <= 30:
            self.sym32(base + 0x10 + ctx * 0x42, dec.TGT32_2140, 6, n)
        else:
            self.sym32(base + 0x10 + ctx * 0x42, dec.TGT32_2140, 6, 31)
            self.sym16(base + 0xC70 + ctx * 0x22, dec.TGT16_2980, 5, n - 31)
        self.bit_tree(base + 0x12D0 + n * 0x2000, n, node_mask, value)

    def f_2e160(self, base, ctx, value, node_mask=0x3FF):
        self.f_2dc90(base, ctx, value, node_mask)

    def f_2eab0(self, thr_off, value):
        """Inverse of dec.LdmfBlobDecoder.f_2eab0 (values 0..343)."""
        if value <= 0xB:
            self.sym16(thr_off, dec.TGT16_1F00, 6, value)
            return
        # find s1 in 12..15, map idx in 0..14, raw < 2^(bits-2)
        found = None
        for s1 in range(12, 16):
            for idx, (baseval, bits) in enumerate(dec.MAP_A):
                sh = bits - 2
                rem = value - s1 - baseval
                if rem < 0 or (rem & 3):
                    continue
                raw = rem >> 2
                if raw < (1 << sh):
                    found = (s1, idx, raw, sh)
                    break
            if found is not None:
                break
        if found is None:
            raise ValueError("f_2eab0 value out of range: %d" % value)
        s1, idx, raw, sh = found
        self.sym16(thr_off, dec.TGT16_1F00, 6, s1)
        self.sym16(thr_off + 0x22, dec.TGT16_1F00, 6, idx)
        if sh > 0:
            enc.ev_low_bits(sh, raw, self.ev)

    def f_2e630(self, base, ctx, value):
        """Inverse of dec.LdmfBlobDecoder.f_2e630 (values 0..65568)."""
        if not (0 <= ctx < 32):
            raise ValueError("f_2e630 ctx out of range: %d" % ctx)
        if value == 0:
            self.bin16(base + ctx * 2, 7, 0)
            return
        if value < 0 or value > 65568:
            raise ValueError("f_2e630 value out of range: %d" % value)
        self.bin16(base + ctx * 2, 7, 1)
        # choose MAP_B entry s1: values (baseval, baseval + 2^bits]
        s1 = None
        for i, (bval, bits) in enumerate(dec.MAP_B):
            if bval < value <= bval + (1 << bits):
                s1 = i
                break
        if s1 is None:
            raise ValueError("f_2e630 no map entry for %d" % value)
        bval, bits = dec.MAP_B[s1]
        residual = value - bval - 1
        self.sym16(base + ctx * 0x22 + 0x40, dec.TGT16_2980, 5, s1)
        if bits > 4:
            shift = max(8, bits) - 4
            s2 = residual >> shift
            low = residual & ((1 << shift) - 1)
            if s2 >= 16:
                raise ValueError("f_2e630 s2 overflow")
            self.sym16(base + s1 * 0x22 + 0x480, dec.TGT16_1F00, 6, s2)
            if bits >= 9:
                sh = bits - 8
                raw = low >> 4
                s3 = low & 15
                enc.ev_low_bits(sh, raw, self.ev)
            else:
                s3 = low
            self.sym16(base + s1 * 0x22 + s2 * 0x220 + 0x6A0,
                       dec.TGT16_1C00, 7, s3)
        else:
            s3 = residual
            if s3 >= 16:
                raise ValueError("f_2e630 s3 overflow")
            self.sym16(base + s1 * 0x22 + 0x0 * 0x220 + 0x6A0,
                       dec.TGT16_1C00, 7, s3)

    # -- descriptor blob builder -------------------------------------------
    def encode_blob(self, total_size, pieces, dict_bytes, f_hint=None):
        """Build a complete ldmf blob.

        ``pieces`` is an ordered list of (dest, src, length) match pieces with
        1 <= length <= 65535 and monotonic non-overlapping source spans.
        Returns (blob_bytes, fields_dict).
        """
        n_pieces = len(pieces)
        if f_hint is None:
            hint = 1 if n_pieces > 0 else 0
        else:
            hint = f_hint
        f1 = f2 = f3 = hint
        f4 = max(0, total_size.bit_length() - 16)

        # header fields
        self.f_2dc90(0xC25C0, 0, f1)
        self.f_2dc90(0xC25C0, 0, f2)
        self.f_2dc90(0xC25C0, 0, f3)
        self.f_2eab0(0x123890, f4)

        ld6 = 0
        prevA = prevB = prevC = 0
        base = 0

        def emit_regular(A, B, C):
            nonlocal ld6, prevA, prevB, prevC
            self.bin14(ld6 * 2, 5, 0)
            self.f_2e160(0x20, prevA.bit_length(), A, 0x3FF)
            self.f_2dc90(0x20, prevB.bit_length(), B, 0xFFF)
            self.f_2dc90(0xC25C0, prevC.bit_length(), C, 0xFFF)
            ld6 = dec.A72E[ld6 + 0]
            prevA, prevB, prevC = A, B, C

        if n_pieces == 0:
            # single size-only entry: {A=total,B=0,C=0}
            if total_size < 0:
                raise ValueError("negative total")
            emit_regular(total_size, 0, 0)
            # Original packer still appends the flush command after it (unused
            # by the decoder for a no-match stream, but present in WP3 blobs).
            self.bin14(ld6 * 2, 5, 1)
            self.bin14(0x10, 5, 0)
            self.bin14(0x12, 2, 1)
        else:
            # Check monotonic source and non-overlap, dest ordering
            prev_dest_end = -1
            prev_src_end = -1
            for i, (dest, src, length) in enumerate(pieces):
                if length <= 0 or length > 65535:
                    raise ValueError("bad ldmf piece length %d" % length)
                if dest < prev_dest_end:
                    raise ValueError("ldmf destinations overlap/out of order")
                if src < prev_src_end:
                    raise ValueError("ldmf sources overlap/out of order")
                if src + length > dest:
                    raise ValueError("ldmf source overlaps destination")
                prev_dest_end = dest + length
                prev_src_end = src + length
                if dest + length > total_size:
                    raise ValueError("ldmf destination beyond chunk")
                A = src - base
                if A < 0:
                    raise ValueError("negative ldmf A")
                B = dest - src - dict_bytes
                if B < 0:
                    raise ValueError("ldmf match is not outside dictionary")
                emit_regular(A, B, length)
                base += A
            close_A = total_size - base
            if close_A < 0:
                raise ValueError("ldmf closing A negative")
            emit_regular(close_A, 0, 0)
            # final flush command: b0=1, b1=0, b2=1 (does not update ld6)
            self.bin14(ld6 * 2, 5, 1)
            self.bin14(0x10, 5, 0)
            self.bin14(0x12, 2, 1)

        blob = self.ev.flush()
        return blob, {'f1': f1, 'f2': f2, 'f3': f3, 'f4': f4,
                      'entries': n_pieces}


# ============================================================================
# 2. Long-distance match finder (spans outside the dictionary window)
# ============================================================================

def _lcp_bytes(data, x, y, maxlen):
    """Length of common prefix of data[x:] and data[y:], capped maxlen."""
    l = 0
    # bulk 64 KiB comparisons first
    while l + 65536 <= maxlen:
        if data[x + l:x + l + 65536] != data[y + l:y + l + 65536]:
            break
        l += 65536
    # finer chunks
    for chunk in (4096, 256):
        while l + chunk <= maxlen:
            if data[x + l:x + l + chunk] != data[y + l:y + l + chunk]:
                break
            l += chunk
    while l < maxlen and data[x + l] == data[y + l]:
        l += 1
    return l


def find_ldmf_spans(data, dict_bytes, step=16, min_len=256, max_spans=None):
    """Find non-overlapping long-distance matches with source outside dict.

    Returns list of (dest, src, length) sorted by dest, with destination and
    source spans non-overlapping and source spans monotonically advancing.
    Only matches with ``dest - src > dict_bytes`` are candidates (true
    long-distance, unreachable by the normal LZ dictionary window).
    """
    n = len(data)
    if n <= dict_bytes + min_len:
        return []
    step = max(1, int(step))
    if step > 1 and n > 4 * 1024 * 1024:
        # keep default grid but don't alter explicit smaller step
        pass
    klen = 16
    table = {}
    spans = []
    i = 0
    last_src_end = 0
    while i + klen <= n:
        key = data[i:i + klen]
        prev = table.get(key)
        matched = False
        if (prev is not None and i - prev > dict_bytes and
                prev >= last_src_end):
            maxl = min(n - i, i - prev)  # source end must stay <= dest start
            if maxl >= min_len:
                L = _lcp_bytes(data, prev, i, maxl)
                if L >= min_len:
                    spans.append((i, prev, L))
                    last_src_end = prev + L
                    # index grid points inside the copied span so later matches
                    # could use them as source, then skip destination scanning
                    for j in range(i + step, i + L, step):
                        if j + klen <= n:
                            table[data[j:j + klen]] = j
                    i += L
                    matched = True
                    if max_spans is not None and len(spans) >= max_spans:
                        break
        if matched:
            continue
        table[key] = i
        i += step
    return spans


# ============================================================================
# 3. LDMF-aware token encoder state (extends lolz_refenc.EncState)
# ============================================================================

class FastMatcher(enc.Matcher):
    """Greedy matcher with deduplicated rep slots and bulk LCP compare.

    Semantically identical token vocabulary to enc.Matcher (literal, new/rep
    matches within the reference constraints), but avoids duplicate history
    candidate checks (e.g. constant runs where all 22 rep slots hold dm1=0)
    and compares long runs in large slices.
    """

    def insert_until(self, limit):
        # For large gaps inside long matches (e.g. zero runs), index only a
        # sparse grid rather than every byte; this preserves useful recent
        # sources for the hash chain while keeping Python encoding tractable.
        if limit > self.n:
            limit = self.n
        if limit - self.inserted > 256:
            data = self.data
            n = self.n
            head3 = self.head3
            head2 = self.head2
            prev3 = self.prev3
            i = self.inserted
            stop = max(i, limit - 64)
            while i < stop:
                if i + 2 <= n:
                    head2[(data[i] << 8) | data[i + 1]] = i
                if i + 3 <= n:
                    k = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2]
                    prev3[i] = head3.get(k, -1)
                    head3[k] = i
                i += 64
            self.inserted = i
        enc.Matcher.insert_until(self, limit)

    def lcp(self, pos, src, maxlen):
        data = self.data
        l = 0
        for chunk in (4096, 256, 16):
            while l + chunk <= maxlen:
                if data[pos + l:pos + l + chunk] != data[src + l:src + l + chunk]:
                    break
                l += chunk
        while l < maxlen and data[pos + l] == data[src + l]:
            l += 1
        return l

    def choose(self, rel, cur):
        if self.no_lz:
            return None
        data = self.data
        pos = self.chunk_start + rel
        n = self.n
        remaining = self.chunk_end - pos
        if remaining < 2:
            return None
        dict_bytes = self.dict_bytes
        best = None
        hist = self.hist
        max_rep = min(4201, remaining)
        seen = set()
        for idx in self.REP_SLOTS:
            dm1 = hist[idx]
            if dm1 in seen:
                continue
            seen.add(dm1)
            dist = dm1 + 1
            if dist < 1 or dist > pos or dist > dict_bytes:
                continue
            src = pos - dist
            maxl = min(max_rep, remaining)
            if maxl < 2:
                continue
            if data[pos] != data[src] or data[pos + 1] != data[src + 1]:
                continue
            l = self.lcp(pos, src, maxl)
            if l < 2:
                continue
            if l == 2 and idx > 3:
                continue
            prio = (l, 1, -idx)
            if best is None or prio > best[0]:
                best = (prio, 'rep', l, idx)
        self.insert_until(pos)
        max_new = min(4196, remaining)
        if max_new >= 3 and pos + 3 <= n:
            key = (data[pos] << 16) | (data[pos + 1] << 8) | data[pos + 2]
            cand = self.head3.get(key, -1)
            steps = 0
            win = min(pos, dict_bytes)
            best_new_len = 0
            best_new_dm1 = None
            while cand >= 0 and steps < self.max_chain:
                steps += 1
                dist = pos - cand
                if dist > win:
                    break
                maxl = min(max_new, remaining)
                l = self.lcp(pos, cand, maxl)
                if l > best_new_len:
                    dm1 = dist - 1
                    if l >= 5:
                        ok = True
                    elif l in (3, 4):
                        ok = dm1 < 524320
                    else:
                        ok = False
                    if ok:
                        best_new_len = l
                        best_new_dm1 = dm1
                        if l >= maxl:
                            break
                cand = self.prev3[cand]
            if best_new_len >= 3:
                dm1 = best_new_dm1
                prio = (best_new_len, 0, -dm1)
                if best is None or prio > best[0]:
                    best = (prio, 'new', best_new_len, dm1)
        if best is None and remaining >= 2 and pos + 2 <= n:
            k2 = (data[pos] << 8) | data[pos + 1]
            cand = self.head2.get(k2, -1)
            if cand >= 0:
                dist = pos - cand
                if 1 <= dist <= 64 and dist <= pos and dist <= dict_bytes:
                    best = ((2, 0, -(dist - 1)), 'new', 2, dist - 1)
        if best is None:
            return None
        _, kind, length, arg = best
        return (kind, length, arg)


class LdmfEncState(enc.EncState):
    """EncState with ldmf match spans skipped without emitting LZ events."""

    def encode_block(self, ev, sdata, abs_start, spans, matcher):
        """Encode one block's uncompressed bytes ``sdata`` located at
        absolute output offset ``abs_start``.

        ``spans``: sorted list of (start_abs, end_abs) ldmf-covered ranges
        clipped to this block (or global; only those intersecting are used).
        ``matcher``: object with ``choose(rel, cur)`` and ``chunk_start`` /
        ``chunk_end`` attributes (e.g. enc.Matcher).
        Returns (lits, matches, ldmf_bytes).
        """
        total = len(sdata)
        dict_bytes = self.dict_bytes
        ppos_start = self.ppos
        cur = ppos_start % dict_bytes
        block_idx = ppos_start >> 24
        if block_idx >= self.block_count:
            block_idx = 0
        pos_start = ppos_start & 0xFFFFFF
        if pos_start == 0:
            last = self.ring_get(
                (block_idx * 0x1000000 + 0xFFFFFF) % dict_bytes)
        else:
            last = self.ring_get((cur - 1) % dict_bytes)
        lit_state = self.lit_state
        hist = self.hist
        rel = 0
        lits = matches = ldmf_bytes = 0
        si = 0
        nspans = len(spans)
        abs_end = abs_start + total
        while si < nspans and spans[si][1] <= abs_start:
            si += 1
        while rel < total:
            abs_pos = abs_start + rel
            if si < nspans:
                s_start, s_end = spans[si]
                if s_end <= abs_pos:
                    si += 1
                    continue
                if s_start <= abs_pos < s_end:
                    nb = min(s_end, abs_end) - abs_pos
                    chunk = sdata[rel:rel + nb]
                    self.ring_write(cur, chunk)
                    cur = (cur + nb) % dict_bytes
                    if nb > 0:
                        last = chunk[-1]
                    lit_state = dec.A2B0[lit_state]
                    rel += nb
                    ldmf_bytes += nb
                    if abs_start + rel >= s_end:
                        si += 1
                    continue
                next_span = s_start
            else:
                next_span = abs_end
            boundary = min(next_span, abs_end)
            st = lit_state
            slot_off = st * 4
            rep0s = self.ring_get(cur - hist[0] - 1)
            # constrain matcher to the segment before the next ldmf span
            if hasattr(matcher, 'chunk_start'):
                matcher.chunk_start = abs_start
                matcher.chunk_end = boundary
            tok = matcher.choose(rel, cur) if matcher is not None else None
            if tok is None:
                ev_bin = enc.ev_bin
                ev_bin(self.m16, slot_off, 14, 5, 0, ev)
                byte = sdata[rel]
                self.code_literal(ev, byte, st, last, rep0s)
                self.ring_write(cur, bytes([byte]))
                cur = (cur + 1) % dict_bytes
                last = byte
                lit_state = dec.A260[st]
                rel += 1
                lits += 1
            else:
                kind, length, arg = tok
                if length > boundary - abs_pos:
                    raise ValueError("matcher token crosses ldmf span")
                ev_bin = enc.ev_bin
                ev_bin(self.m16, slot_off, 14, 5, 1, ev)
                if kind == 'new':
                    dm1 = arg
                    newst = self.emit_new_match(ev, length, dm1, st, last,
                                                rep0s)
                else:
                    idx = arg
                    newst = self.emit_rep_match(ev, length, idx, st, last,
                                                rep0s)
                chunk = sdata[rel:rel + length]
                self.ring_write(cur, chunk)
                cur = (cur + length) % dict_bytes
                last = chunk[-1]
                lit_state = newst
                rel += length
                matches += 1
        self.lit_state = lit_state
        self.ppos = cur
        self.abs_pos += total
        return lits, matches, ldmf_bytes


# ============================================================================
# 4. Stream assembly (mtt0 single thread, per-thread ldmf blob, blocks)
# ============================================================================

def _choose_blockbyte(n, dict_units):
    """Encoder header byte7 -> block size (byte7+1)*2 MiB.

    Mirrors the packer validation: <= ceil(n/2MiB)-1 (min 0) and, for mtt0,
    block size <= dict_bytes/2 -> byte7 <= 4*dict_units-1.
    """
    if n <= 0:
        return 0
    code = (n + 0x200000 - 1) // 0x200000 - 1
    if code < 0:
        code = 0
    cap = max(0, 4 * dict_units - 1)
    if code > cap:
        code = cap
    if code > 255:
        code = 255
    return code


def _build_chunks(n, block_size, chunk_size):
    """Split 0..n into blocks (outer records) and chunks (encoded headers)."""
    chunks = []
    blocks = []
    off = 0
    while off < n:
        blen = min(block_size, n - off)
        be = off + blen
        block_chunk_idx = []
        pos = off
        while pos < be:
            ce = min(be, pos + chunk_size)
            chunks.append((pos, ce))
            block_chunk_idx.append(len(chunks) - 1)
            pos = ce
        blocks.append((off, be, block_chunk_idx))
        off += blen
    return chunks, blocks


def _make_pieces(spans, chunks, max_piece=65535):
    """Split match spans at chunk boundaries and into <=max_piece pieces."""
    starts = [c[0] for c in chunks]
    pieces = []
    skip = []
    for (dest, src, length) in spans:
        cur = dest
        end = dest + length
        while cur < end:
            ci = bisect.bisect_right(starts, cur) - 1
            if ci < 0:
                ci = 0
            cs, ce = chunks[ci]
            if ce <= cur:
                # cur at/behind next chunk boundary
                ci += 1
                if ci >= len(chunks):
                    raise ValueError("span beyond chunks")
                cs, ce = chunks[ci]
            lim = min(end, ce)
            take = min(lim - cur, max_piece)
            if take <= 0:
                raise ValueError("failed to split ldmf span")
            abs_s = src + (cur - dest)
            pieces.append((cur, abs_s, take))
            if skip and skip[-1][1] == cur:
                skip[-1] = (skip[-1][0], cur + take)
            else:
                skip.append((cur, cur + take))
            cur += take
    return pieces, skip


def encode_stream_ldmf(data, params=None, ldmf=True, ldmf_step=16,
                       ldmf_min_len=256, raw_fallback=True, quiet=False,
                       chunk_size=262144):
    """Encode ``data`` into a complete lolz v22c4b stream with ldmf blob."""
    p = dict(enc.DEFAULT_PARAMS)
    if params:
        p.update(params)
    n = len(data)
    if p.get('dict') is None:
        if n > 0:
            p['dict'] = max(1, min(127, (n + 0xFFFFFF) // 0x1000000))
        else:
            p['dict'] = 1
    dict_bytes = (p['dict'] & 0x7F) << 24
    blockbyte = _choose_blockbyte(n, p['dict'])
    p['blockbyte'] = blockbyte
    block_size = (blockbyte + 1) * 0x200000
    p['ldmf'] = 1 if ldmf else 0
    p['mtt'] = 0
    p['mt'] = 1
    if chunk_size is None or chunk_size <= 0:
        chunk_size = 262144

    stats = {'blocks': 0, 'chunks': 0, 'raw_chunks': 0, 'lits': 0,
             'matches': 0, 'events': 0, 'ldmf_spans': 0,
             'ldmf_bytes': 0, 'ldmf_pieces': 0, 'blob_bytes': 0,
             'blockbyte': blockbyte, 'block_size': block_size,
             'chunk_size': chunk_size}

    out = bytearray()
    out.extend(enc.pack_settings(p))

    if n == 0:
        # Keep original behavior for empty input: empty output.
        return bytes(out[:0]), stats

    chunks, blocks = _build_chunks(n, block_size, chunk_size)

    # ---- long-distance match spans (global absolute output positions) ----
    spans = []
    if ldmf:
        spans = find_ldmf_spans(data, dict_bytes, step=ldmf_step,
                                min_len=ldmf_min_len)
    stats['ldmf_spans'] = len(spans)

    pieces, skip_spans = _make_pieces(spans, chunks)
    stats['ldmf_pieces'] = len(pieces)

    # Map each chunk to its clipped skip spans (chunk boundaries split pieces,
    # so a skip span lies inside one chunk, except adjacent spans merge).
    chunk_spans = [[] for _ in chunks]
    ci = 0
    for (s0, s1) in skip_spans:
        while ci < len(chunks) and chunks[ci][1] <= s0:
            ci += 1
        k = ci
        while k < len(chunks) and chunks[k][0] < s1:
            a = max(s0, chunks[k][0])
            b = min(s1, chunks[k][1])
            if b > a:
                chunk_spans[k].append((a, b))
            if chunks[k][1] >= s1:
                break
            k += 1

    # Build the per-thread ldmf blob (whole thread chunk = sum of blocks).
    blob = None
    if ldmf:
        be = LdmfBlobEncoder()
        blob, bfields = be.encode_blob(n, pieces, dict_bytes)
        stats['blob_bytes'] = len(blob)
        stats['blob_fields'] = bfields
        stats['blob_hex'] = blob.hex()

    # Source intervals for raw-fallback safety checks after skipped descriptor
    # thresholds (pieces sorted by destination, source end monotonic).
    piece_srcs = sorted((src + ln, src) for (_d, src, ln) in pieces)
    src_ends = [e for (e, _s) in piece_srcs]
    src_starts = [s for (_e, s) in piece_srcs]

    def raw_safe_for_chunk(chunk_end, saved_upto):
        if not piece_srcs:
            return True
        i = bisect.bisect_right(src_ends, saved_upto)
        j = bisect.bisect_right(src_ends, chunk_end)
        if i >= j:
            return True
        earliest = min(src_starts[i:j])
        return earliest >= chunk_end - dict_bytes

    # ---- encode chunks, accumulate per-block records ----------------------
    st = LdmfEncState(p)
    hdr = enc.HeaderEncoder()
    matcher = FastMatcher(data, st.hist, st.dict_bytes, max_chain=64,
                          no_lz=False)
    records = []
    saved_upto = 0
    for b_start, b_end, chunk_ids in blocks:
        block_record = bytearray()
        for cid in chunk_ids:
            c_start, c_end = chunks[cid]
            clen = c_end - c_start
            chunk = data[c_start:c_end]
            cspans = chunk_spans[cid]
            raw_ok = (raw_fallback and not cspans and
                      raw_safe_for_chunk(c_end, saved_upto))
            # Fast raw path for likely-incompressible chunks (avoids token
            # simulation cost and matches the original per-segment raw
            # fallback behaviour on random data).
            if raw_ok and len(zlib.compress(chunk, 1)) >= clen:
                cur = st.ppos % st.dict_bytes
                st.ring_write(cur, chunk)
                st.ppos = (st.ppos + clen) % st.dict_bytes
                st.abs_pos += clen
                hdr.encode_chunk(0x3F, clen)
                block_record.extend(chunk)
                stats['raw_chunks'] += 1
                stats['chunks'] += 1
                continue
            snap_b50 = bytes(st.b50.buf)
            snap_b58 = bytes(st.b58.buf)
            snap_hist = list(st.hist)
            snap_lit = st.lit_state
            snap_ppos = st.ppos
            snap_abs = st.abs_pos
            ev = enc.EvVec()
            lits, matches, ldmf_b = st.encode_block(ev, chunk, c_start,
                                                    cspans, matcher)
            payload = ev.flush()
            stats['chunks'] += 1
            if raw_ok and len(payload) >= clen:
                # Roll back models/history/state; ring already holds raw bytes
                st.b50.buf[:] = snap_b50
                st.b58.buf[:] = snap_b58
                st.hist[:] = snap_hist
                st.lit_state = snap_lit
                st.ppos = (snap_ppos + clen) % st.dict_bytes
                st.abs_pos = snap_abs + clen
                hdr.encode_chunk(0x3F, clen)
                block_record.extend(chunk)
                stats['raw_chunks'] += 1
            else:
                stats['lits'] += lits
                stats['matches'] += matches
                stats['events'] += len(ev)
                stats['ldmf_bytes'] += ldmf_b
                hdr.encode_chunk(0x00, clen, len(payload), 0)
                block_record.extend(payload)
                saved_upto = max(saved_upto, c_end)
        records.append(bytes(block_record))
        stats['blocks'] += 1
    # final end-of-block marker (consumed by decoder for a partial last block)
    hdr.encode_chunk(0x3F, 0)
    H = hdr.finish()

    # ---- per-thread header: [N][blob][u16 A][u32 V][H] ------------------
    if ldmf:
        out.extend(struct.pack('<I', len(blob)))
        out.extend(blob)
    max_rec = max((len(r) for r in records), default=0)
    rec_units = max(1, (max_rec + 0xFFFF) // 0x10000) if n > 0 else 0
    out.extend(struct.pack('<HI', rec_units & 0xFFFF, len(H)))
    out.extend(H)

    # ---- data records (single thread -> sequential blocks), terminator ----
    for rec in records:
        out.extend(struct.pack('<I', len(rec)))
        out.extend(rec)
    out.extend(struct.pack('<I', 0))

    stats['out_bytes'] = len(out)
    return bytes(out), stats


# ============================================================================
# 5. CLI
# ============================================================================

def main(argv):
    args = argv[1:]
    in_path = out_path = None
    ldmf = True
    dict_field = None
    ldmf_step = 16
    ldmf_min_len = 256
    raw_fallback = True
    quiet = False
    chunk_size = 262144
    i = 0
    while i < len(args):
        a = args[i]
        if a == '--ldmf':
            i += 1
            if i >= len(args):
                sys.stderr.write("--ldmf requires 0 or 1\n")
                return 2
            ldmf = bool(int(args[i]))
        elif a == '--dict':
            i += 1
            if i >= len(args):
                sys.stderr.write("--dict requires a value\n")
                return 2
            dict_field = int(args[i])
        elif a == '--ldmf-step':
            i += 1
            if i >= len(args):
                sys.stderr.write("--ldmf-step requires a value\n")
                return 2
            ldmf_step = max(1, int(args[i]))
        elif a == '--ldmf-min-len':
            i += 1
            if i >= len(args):
                sys.stderr.write("--ldmf-min-len requires a value\n")
                return 2
            ldmf_min_len = max(16, int(args[i]))
        elif a == '--chunk-size':
            i += 1
            if i >= len(args):
                sys.stderr.write("--chunk-size requires a value\n")
                return 2
            chunk_size = max(64, int(args[i]))
        elif a == '--no-raw-fallback':
            raw_fallback = False
        elif a == '--quiet':
            quiet = True
        elif a in ('-h', '--help'):
            sys.stderr.write(
                "usage: %s <input> <output.lolz> [--ldmf 0|1] [--dict F] "
                "[--ldmf-step N] [--ldmf-min-len N] [--chunk-size N] "
                "[--no-raw-fallback] [--quiet]\n" % argv[0])
            return 0
        elif a.startswith('-'):
            sys.stderr.write("unknown option: %s\n" % a)
            return 2
        elif in_path is None:
            in_path = a
        elif out_path is None:
            out_path = a
        else:
            sys.stderr.write("unexpected argument: %s\n" % a)
            return 2
        i += 1
    if in_path is None or out_path is None:
        sys.stderr.write("usage: %s <input> <output.lolz> [options]\n" %
                         argv[0])
        return 2
    try:
        with open(in_path, 'rb') as f:
            data = f.read()
        params = {'dict': dict_field}
        out, stats = encode_stream_ldmf(
            data, params=params, ldmf=ldmf, ldmf_step=ldmf_step,
            ldmf_min_len=ldmf_min_len, raw_fallback=raw_fallback,
            quiet=quiet, chunk_size=chunk_size)
        with open(out_path, 'wb') as f:
            f.write(out)
        if not quiet:
            ratio = (len(out) / len(data)) if data else 0.0
            sys.stderr.write(
                "lolz_refenc_ldmf: %d -> %d bytes (%.4f), dict=%d "
                "blocks=%d block_size=%d ldmf=%d spans=%d pieces=%d "
                "blob=%d ldmf_bytes=%d lits=%d matches=%d raw=%d\n" % (
                    len(data), len(out), ratio, params['dict'],
                    stats['blocks'], stats['block_size'], int(ldmf),
                    stats['ldmf_spans'], stats['ldmf_pieces'],
                    stats['blob_bytes'], stats['ldmf_bytes'],
                    stats['lits'], stats['matches'],
                    stats['raw_chunks']))
    except (OSError, ValueError, IndexError, struct.error) as e:
        sys.stderr.write("encode error: %s\n" % e)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
