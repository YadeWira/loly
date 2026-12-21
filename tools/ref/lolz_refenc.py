#!/usr/bin/env python3
"""
loly - reference *encoder* for lolz v22c4b streams (Python 3 stdlib only).

Wave 5 prototype: validates the encoding-side symmetry of the format (rANS
event queue + backward rANS, model updates, chunk headers, literal and LZ
token grammar) before porting the encoder to C.  It reuses the static tables
and model templates of tools/ref/lolz_refdec.py.

Usage:
    python3 -I lolz_refenc.py <input> <output.lolz> [options]

Options:
    --cm 0|1           context mixing off/on (default 1, packer default)
    --no-lz            literal-only coding (no match tokens)
    --no-raw-fallback  never emit type-0x3f raw chunks (force coded chunks)
    --max-chain N      matchfinder hash-chain depth (default 64)
    --quiet            suppress the one-line statistics on stderr

The output is a valid v22c4b stream (mtt0, one stream, ldmf=0, type-0 coded
chunks / type-0x3f raw fallback) decodable by lolz_refdec.py and by the
original cls-lolz_x64.exe decoder.  It does not attempt to match the original
encoder byte-for-byte; it optimises for verified correctness.
"""
import sys, os, struct, bisect
from array import array

# Make the sibling reference decoder importable even under `python3 -I`.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
import lolz_refdec as dec


# ============================================================================
# 1. rANS event queue and backward rANS flush (inverse of dec.Rans)
# ============================================================================

class EvVec:
    __slots__ = ('starts', 'freqs', 'bits')

    def __init__(self):
        self.starts = array('I')
        self.freqs = array('H')
        self.bits = array('B')

    def add(self, start, freq, bits):
        if freq <= 0:
            raise ValueError("rANS event with zero frequency")
        self.starts.append(start & 0xFFFFFFFF)
        self.freqs.append(freq & 0xFFFF)
        self.bits.append(bits & 0xFF)

    def __len__(self):
        return len(self.starts)

    def flush(self):
        """Backward rANS encode, returning 4-byte state + renorm bytes.

        Exact inverse of dec.Rans: events are applied in forward order by the
        decoder; the encoder walks them last-to-first from x = 0x800000.
        """
        x = 0x800000
        out = bytearray()
        starts = self.starts
        freqs = self.freqs
        bits = self.bits
        for i in range(len(starts) - 1, -1, -1):
            start = starts[i]
            freq = freqs[i]
            b = bits[i]
            xmax = freq << (31 - b)
            while x >= xmax:
                out.append(x & 0xFF)
                x >>= 8
            x = (start + ((x // freq) << b) + (x % freq)) & 0xFFFFFFFF
        res = bytearray(struct.pack('<I', x))
        res.extend(reversed(out))
        return bytes(res)


def ev_bin(mv, off, bits, shift, bit, ev):
    """Encode one binary decision with a (1<<bits)-scale probability model."""
    idx = off >> 1
    p = mv[idx]
    m = 1 << bits
    if bit == 0:
        ev.add(0, p, bits)
        mv[idx] = (p + ((m - p) >> shift)) & 0xFFFF
    else:
        ev.add(p, m - p, bits)
        mv[idx] = (p - (p >> shift)) & 0xFFFF


def ev_sym16(mv, off, tgt, shift, sym, ev):
    """Encode one symbol with a 16-symbol 15-bit threshold CDF model."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    ev.add(lo, (hi - lo) & 0xFFFF, 15)
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = dec.s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF


def ev_sym8(mv, off, tgt, shift, sym, ev):
    """Encode one symbol with an 8-symbol 15-bit threshold CDF model."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    ev.add(lo, (hi - lo) & 0xFFFF, 15)
    row = tgt[sym]
    for k in range(8):
        old = mv[wi + k]
        d = dec.s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF


def ev_sym16_mixed(mv, aoff, boff, woff, tgt, shift, sym, ev):
    """Encode one symbol with the context-mixed 16-symbol model (cm=1).

    Mirrors dec.decode_sym_mixed16: thresholds are the mixed interpolation of
    A and B with weight w, update A and B toward tgt[sym], and update w using
    the 16-bit delta comparison of A/B at the decoded boundary.
    """
    aw = aoff >> 1
    bw = boff >> 1
    w = mv[woff >> 1]
    wneg = (-w) & 0xFFFF

    def th_at(k):
        if k == 16:
            return 0x8000
        a = mv[aw + k]
        b = mv[bw + k]
        return ((((w * a) >> 16) & 0xFFFF) + (((wneg * b) >> 16) & 0xFFFF)) & 0xFFFF

    lo = th_at(sym)
    hi = th_at(sym + 1)
    ev.add(lo, (hi - lo) & 0xFFFF, 15)
    ctz = sym + 1
    wa = (mv[aw + ctz] - mv[aw + ctz - 1]) & 0xFFFF
    wb = (mv[bw + ctz] - mv[bw + ctz - 1]) & 0xFFFF
    neww = (w - (w >> 4)) & 0xFFFF
    if wb <= wa:
        neww = (neww + 0xFFF) & 0xFFFF
    row = tgt[sym]
    for k in range(16):
        oa = mv[aw + k]
        ob = mv[bw + k]
        da = dec.s16((row[k] - oa) & 0xFFFF)
        db = dec.s16((row[k] - ob) & 0xFFFF)
        mv[aw + k] = (oa + (da >> shift)) & 0xFFFF
        mv[bw + k] = (ob + (db >> shift)) & 0xFFFF
    mv[woff >> 1] = neww


def ev_low_bits(k, value, ev):
    """Encode k raw low bits (dec.r.low_bits(k))."""
    if k <= 0:
        return
    ev.add(value & ((1 << k) - 1), 1, k)


# ============================================================================
# 2. Length and distance encoders (inverse of refdec decode_length/tail)
# ============================================================================

_LEN_STARTS = [b + 8 for b, _ in dec.LEN_CODE_TABLE]
_DIST_BASES = [b for b, _ in dec.DIST_CODE_TABLE]


def len_max_value():
    b, bits = dec.LEN_CODE_TABLE[-1]
    return b + (1 << bits) + 7


LEN_MAX = len_max_value()


def encode_length(ev, m16, off4, off5, length):
    """Inverse of dec.decode_length: encode a non-negative length value."""
    if length < 0:
        raise ValueError("negative length")
    if length < 8:
        ev_sym16(m16, off4, dec.TGT16_1F00, 6, length, ev)
        return
    if length > LEN_MAX:
        raise ValueError("length %d exceeds code maximum %d" % (length, LEN_MAX))
    s2 = bisect.bisect_right(_LEN_STARTS, length) - 1
    if s2 < 0:
        s2 = 0
    base, bits = dec.LEN_CODE_TABLE[s2]
    off = length - base
    # off = s1 + 8*low, s1 in 8..15, low < 2^(bits-3) when bits>3
    s1 = 8 + (off & 7)
    low = (off - s1) >> 3
    if s1 < 8 or s1 > 15:
        raise ValueError("length encoding failure")
    ev_sym16(m16, off4, dec.TGT16_1F00, 6, s1, ev)
    ev_sym16(m16, off5, dec.TGT16_1F00, 6, s2, ev)
    if bits > 3:
        if low < 0 or low >= (1 << (bits - 3)):
            raise ValueError("length low bits out of range")
        ev_low_bits(bits - 3, low, ev)


def dist_slot_for(dm1):
    """Return the canonical DIST_CODE_TABLE slot for distance-minus-1."""
    if dm1 < 0:
        raise ValueError("negative distance")
    slot = bisect.bisect_right(_DIST_BASES, dm1) - 1
    if slot < 0:
        slot = 0
    base, bits = dec.DIST_CODE_TABLE[slot]
    if dm1 >= base + (1 << bits):
        raise ValueError("distance %d outside code table" % dm1)
    return slot


def encode_dist_tail(ev, m16, base_off, slot, dm1):
    """Inverse of dec.decode_dist_tail for a known slot and dm1."""
    base_val, bitlen = dec.DIST_CODE_TABLE[slot]
    off = dm1 - base_val
    if off < 0 or off >= (1 << bitlen):
        raise ValueError("distance tail out of range")
    low5 = off & 31
    extra = 0
    if bitlen >= 6:
        if bitlen >= 10:
            sh = bitlen - 4
            extra = off >> sh
            rem = off - (extra << sh)
            raw = rem >> 5
        else:
            extra = off >> 5
            raw = 0
        if extra < 0 or extra > 15:
            raise ValueError("distance extra out of range")
        ev_sym16(m16, base_off + 0x4A4 + slot * 0x22, dec.TGT16_1F00, 6, extra, ev)
        if bitlen >= 10:
            ev_low_bits(bitlen - 9, raw, ev)
    s3 = low5 >> 1
    bit = low5 & 1
    ev_sym16(m16, base_off + 0x8E4 + extra * 0x440 + slot * 0x22,
             dec.TGT16_1C00, 7, s3, ev)
    ev_bin(m16, base_off + 0x4CE4 + extra * 0x40 + slot * 2, 14, 5, bit, ev)


# ============================================================================
# 3. Chunk-header encoder (inverse of dec.ChunkHeaderDecoder)
# ============================================================================

class HeaderEncoder:
    """Forward encoder for the per-stream chunk-header rANS substream (H)."""
    def __init__(self):
        self.M = dec.ModelBuffer(dec.get_template('b90'))
        self.m16 = self.M.u16
        self.buf = self.M.buf
        self.flagctx = 0
        # Original packer treats the first chunk as a new type even when its
        # type equals the decoder's initial prev_type (0); sentinel -1 mirrors
        # that and reproduces H byte-for-byte on original streams.
        self.prev_type = -1
        self.ev = EvVec()

    def encode_val(self, T, value):
        r = self.m16
        buf = self.buf
        st = buf[T + 8]
        bit = 1 if value != 0 else 0
        ev_bin(r, T + 0x0C + st * 2, 15, 4, bit, self.ev)
        st = ((st << 1) | bit) & 3
        buf[T + 8] = st
        if bit == 0:
            buf[T + 10] = 0
            return
        row = buf[T + 10]
        exp = value.bit_length() - 1
        if exp < 15:
            ev_sym16(r, T + 0x2C + row * 0x22, dec.TGT16_2980, 5, exp, self.ev)
        else:
            ev_sym16(r, T + 0x2C + row * 0x22, dec.TGT16_2980, 5, 15, self.ev)
            ev_sym16(r, T + 0x46C + row * 0x22, dec.TGT16_2980, 5, exp - 15, self.ev)
        node = 1
        poff = T + 0x8AC + exp * 0x80
        for i in range(exp - 1, -1, -1):
            b = (value >> i) & 1
            ev_bin(r, poff + node * 2, 15, 4, b, self.ev)
            node = (b + 2 * node) & 0x3F
        buf[T + 10] = (exp + 1) & 0xFF

    def encode_chunk(self, typ, out_len, payload_len=0, aux=0):
        same = (typ == self.prev_type)
        if same:
            ev_bin(self.m16, self.flagctx * 2, 15, 5, 1, self.ev)
            self.flagctx = 1
        else:
            ev_bin(self.m16, self.flagctx * 2, 15, 5, 0, self.ev)
            self.flagctx = 0
            try:
                s = list(dec.A6A7[:15]).index(typ)
            except ValueError:
                s = 15
            if s != 15:
                ev_sym16(self.m16, 0x10, dec.TGT16_2980, 5, s, self.ev)
            else:
                ev_sym16(self.m16, 0x10, dec.TGT16_2980, 5, 15, self.ev)
                s2 = list(dec.A6B7).index(typ)
                ev_sym16(self.m16, 0x32, dec.TGT16_2980, 5, s2, self.ev)
        self.prev_type = typ
        self.encode_val(0x54, out_len)
        if typ != 0x3F:
            self.encode_val(0x1900, payload_len)
            if typ < 0x10 and dec.A6C7[typ] != 0:
                self.encode_val(0x31AC, aux)

    def finish(self):
        return self.ev.flush()


# ============================================================================
# 4. LZ token encoder state (inverse of DecoderState for type-0 chunks)
# ============================================================================

class EncState:
    """Forward simulation of decoder models/ring/history for chunk type 0.

    Chunk type 0 fixes ctx = 0, context mask = 0, state_id = 99 (no data-symbol
    branch), so each token is either a literal (outcome bit 0) or a match
    (outcome bit 1).
    """
    def __init__(self, params):
        self.params = params
        self.cm = params['cm']
        self.dict_bytes = (params['dict'] & 0x7F) << 24
        self.block_count = self.dict_bytes >> 24
        self.ring = bytearray(self.dict_bytes)
        self.b50 = dec.ModelBuffer(dec.get_template('b50'))
        self.b58 = dec.ModelBuffer(dec.get_template('b58'))
        self.m16 = self.b50.u16
        self.m58 = self.b58.u16
        self.hist = [0] * 22
        self.lit_state = 0
        self.ppos = 0
        self.abs_pos = 0
        self.ctx_mask = 0  # type 0: CHUNK_MASK_5A98[0]
        self.sh_bm = (8 - params['bm']) & 0x3F
        self.sh_bc = (8 - params['bc']) & 0x3F
        self.sh_bll = (8 - params['bll']) & 0x3F
        self.sh_blo = (8 - params['blo']) & 0x3F
        self.sh_blr = (8 - params['blr']) & 0x3F

    # -- ring helpers -------------------------------------------------------
    def ring_get(self, idx):
        return self.ring[idx % self.dict_bytes]

    def ring_write(self, idx, data):
        n = len(data)
        if n == 0:
            return
        d = self.dict_bytes
        i = idx % d
        if n >= d:
            self.ring[:] = data[-d:]
            return
        take = min(n, d - i)
        self.ring[i:i + take] = data[:take]
        rem = n - take
        if rem:
            self.ring[0:rem] = data[take:]

    # -- symbol coding helpers ---------------------------------------------
    def code_sym16(self, mv, aoff, boff, woff, tgt, shift, sym, ev):
        if self.cm:
            ev_sym16_mixed(mv, aoff, boff, woff, tgt, shift, sym, ev)
        else:
            ev_sym16(mv, aoff, tgt, shift, sym, ev)

    # -- literal path -------------------------------------------------------
    def code_literal(self, ev, byte, st, last, rep0s):
        hi = byte >> 4
        lo = byte & 0xF
        a_off = (rep0s >> self.sh_blr) * 0x22
        b_off = 0x26C80 + (last >> self.sh_blo) * 0x22
        w_off = 0xC1E80 + (last >> self.sh_bc) * 0x920 + st * 2
        self.code_sym16(self.m58, a_off, b_off, w_off, dec.TGT16_1F00, 6, hi, ev)
        lowctx = hi if hi != (rep0s >> 4) else (0x10 + (rep0s & 0xF))
        a2_off = 0xE6680 + lowctx * 0x22
        b2_off = 0xF9CC0 + (last >> self.sh_bll) * 0x22
        w2_off = 0x194EC0 + (last >> self.sh_bc) * 0x920 + st * 2
        self.code_sym16(self.m58, a2_off, b2_off, w2_off, dec.TGT16_1C00, 7, lo, ev)

    # -- match path ---------------------------------------------------------
    def code_match_class(self, ev, k, st, last, rep0s, rep0_dist):
        a_off = 0x1240 + st * 0x22
        # Reproduce refdec's exact context expressions (bm/bc shifts).
        b_off = 0xAD60 + (rep0s >> self.sh_bm) * 0x440 + rep0_dist.bit_length() * 0x22
        w_off = 0x1BD60 + (last >> self.sh_bc) * 0x20 + st * 2
        self.code_sym16(self.m16, a_off, b_off, w_off, dec.TGT16_1F00, 6, k, ev)

    def _dist_slot_emit(self, ev, base_off, slot, st, rep0_dist, cm_initial=True):
        bl = rep0_dist.bit_length()
        if cm_initial:
            self.code_sym16(self.m16, base_off,
                            base_off + 0x44 + bl * 0x22,
                            base_off + 0x484 + st * 2,
                            dec.TGT16_2980, 5, slot, ev)
        else:
            ev_sym16(self.m16, base_off, dec.TGT16_2980, 5, slot, ev)

    def emit_new_match(self, ev, length, dm1, st, last, rep0s):
        """Emit a new-match token; returns new model_state. Updates hist."""
        rep0_dist = self.hist[0]
        if length == 2:
            if dm1 >= 64:
                raise ValueError("class1 distance out of range")
            self.code_match_class(ev, 1, st, last, rep0s, rep0_dist)
            s1 = dm1 >> 3
            s2 = dm1 & 7
            ev_sym8(self.m16, 0x1C560, dec.TGT8_11A0, 6, s1, ev)
            ev_sym8(self.m16, 0x1CA82 + (0x90 if st > 9 else 0) + s1 * 0x12,
                    dec.TGT8_2F20, 7, s2, ev)
            self.hist[18:22] = self.hist[17:21]
            self.hist[17] = dm1
            return dec.A270[st]
        slot = dist_slot_for(dm1)
        if length in (3, 4):
            if slot > 15:
                raise ValueError("class2 slot out of range")
            self.code_match_class(ev, 2, st, last, rep0s, rep0_dist)
            self._dist_slot_emit(ev, 0x225C2, slot, st, rep0_dist, cm_initial=True)
            encode_dist_tail(ev, self.m16, 0x225C2, slot, dm1)
            g = (dm1 & 0xFFFFFFFF).bit_length() & ~3 if dm1 else 0
            p_off = 0x21CA2 + (2 if st == 0 else 0) + g
            bit = length - 3
            ev_bin(self.m16, p_off, 14, 5, bit, ev)
            self.hist[18:22] = self.hist[17:21]
            self.hist[17] = dm1
            return dec.A270[st]
        # length >= 5 -> class 3
        if length > 4196:
            raise ValueError("class3 length too large")
        self.code_match_class(ev, 3, st, last, rep0s, rep0_dist)
        if slot < 15:
            self._dist_slot_emit(ev, 0x313E6, slot, st, rep0_dist, cm_initial=True)
        else:
            self._dist_slot_emit(ev, 0x313E6, 15, st, rep0_dist, cm_initial=True)
            ev_sym16(self.m16, 0x313E6 + 0x22, dec.TGT16_2980, 5, slot - 15, ev)
        encode_dist_tail(ev, self.m16, 0x313E6, slot, dm1)
        g = dm1.bit_length() if dm1 else 0
        q = (g >> 2) * 0x44
        off4 = 0x276A6 + (0x22 if st == 0 else 0) + q
        off5 = 0x311C6 + (g >> 2) * 0x22
        encode_length(ev, self.m16, off4, off5, length - 5)
        self.hist[18:22] = self.hist[17:21]
        self.hist[17] = dm1
        return dec.A270[st]

    def emit_rep_match(self, ev, length, idx, st, last, rep0s):
        """Emit a rep match for history slot idx; returns new model_state."""
        rep0_dist = self.hist[0]
        dm1 = self.hist[idx]
        if length == 2:
            if idx > 3:
                raise ValueError("len-2 rep class needs idx<=3")
            k = 12 + idx
            self.code_match_class(ev, k, st, last, rep0s, rep0_dist)
            if idx != 0:
                self.hist[1:idx + 1] = self.hist[0:idx]
                self.hist[0] = dm1
            return dec.A280[st]
        if idx <= 3:
            k = 4 + idx
        elif idx == 17:
            k = 8
        elif idx == 18:
            k = 9
        elif idx in (4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 19, 20, 21):
            k = 10
        else:
            raise ValueError("bad rep index %d" % idx)
        if length < 3:
            raise ValueError("rep length too small")
        if length > 4201:
            raise ValueError("rep length too large")
        self.code_match_class(ev, k, st, last, rep0s, rep0_dist)
        flag = 1 if idx != 0 else 0
        if k == 10:
            sel = list(dec.A697).index(idx)
            ev_sym16(self.m16, 0x364CA + st * 0x22, dec.TGT16_1F00, 6, sel, ev)
        if length <= 9:
            s = length - 3
            ev_sym8(self.m16, 0x3FFEA + st * 0x24 + flag * 0x12,
                    dec.TGT8_2F20, 7, s, ev)
        else:
            ev_sym8(self.m16, 0x3FFEA + st * 0x24 + flag * 0x12,
                    dec.TGT8_2F20, 7, 7, ev)
            extra = length - 10
            off4 = 0x4A42A + st * 0x22 + flag * 0x220
            off5 = 0xE562A + flag * 0x22
            encode_length(ev, self.m16, off4, off5, extra)
        # history move-to-front exactly as decoder
        if idx != 0:
            if idx < 17:
                self.hist[1:idx + 1] = self.hist[0:idx]
                self.hist[0] = dm1
            else:
                self.hist[1:17] = self.hist[0:16]
                if idx < 21:
                    self.hist[idx:21] = self.hist[idx + 1:22]
                self.hist[0] = dm1
                self.hist[21] = max(self.ctx_mask, 7)
        return dec.A280[st]

    # -- whole chunk --------------------------------------------------------
    def encode_chunk(self, ev, sdata, matcher):
        """Encode one chunk of bytes sdata into token events ev.

        Returns (lit_count, match_count) and updates models/ring/hist/ppos.
        """
        total = len(sdata)
        ppos_start = self.ppos
        cur = ppos_start % self.dict_bytes
        block_idx = ppos_start >> 24
        if block_idx >= self.block_count:
            block_idx = 0
        pos_start = ppos_start & 0xFFFFFF
        if pos_start == 0:
            last = self.ring_get((block_idx * 0x1000000 + 0xFFFFFF) % self.dict_bytes)
        else:
            last = self.ring_get((cur - 1) % self.dict_bytes)
        lit_state = self.lit_state
        hist = self.hist
        rel = 0
        lits = 0
        matches = 0
        while rel < total:
            st = lit_state
            slot_off = st * 4
            rep0s = self.ring_get(cur - hist[0] - 1)
            # Token choice
            tok = None
            if matcher is not None:
                tok = matcher.choose(rel, cur)
            if tok is None:
                # literal (outcome false)
                ev_bin(self.m16, slot_off, 14, 5, 0, ev)
                byte = sdata[rel]
                self.code_literal(ev, byte, st, last, rep0s)
                self.ring_write(cur, bytes([byte]))
                cur = (cur + 1) % self.dict_bytes
                last = byte
                lit_state = dec.A260[st]
                rel += 1
                lits += 1
            else:
                kind, length, arg = tok
                # match (outcome true)
                ev_bin(self.m16, slot_off, 14, 5, 1, ev)
                if kind == 'new':
                    dm1 = arg
                    newst = self.emit_new_match(ev, length, dm1, st, last, rep0s)
                    dist = dm1 + 1
                else:
                    idx = arg
                    dm1 = hist[idx]
                    dist = dm1 + 1
                    newst = self.emit_rep_match(ev, length, idx, st, last, rep0s)
                # copy ring bytes (verified equal to sdata by matchfinder)
                src = (cur - dist) % self.dict_bytes
                data = sdata[rel:rel + length]
                self.ring_write(cur, data)
                cur = (cur + length) % self.dict_bytes
                last = data[-1]
                lit_state = newst
                rel += length
                matches += 1
        self.lit_state = lit_state
        self.ppos = cur
        self.abs_pos += total
        return lits, matches


# ============================================================================
# 5. Greedy hash-chain matchfinder / parser
# ============================================================================

class Matcher:
    """Greedy LZ matchfinder over the whole input buffer.

    Candidate matches are restricted to the current chunk's remaining bytes,
    distance <= min(absolute position, dictionary size), and encodable class
    limits.  Rep-history candidates are checked before new hash-chain matches;
    ties prefer rep matches (cheaper model path).
    """
    REP_SLOTS = (0, 1, 2, 3, 17, 18, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
                 19, 20, 21)

    def __init__(self, data, hist, dict_bytes, max_chain=64, no_lz=False):
        self.data = data
        self.hist = hist
        self.dict_bytes = dict_bytes
        self.max_chain = max_chain
        self.no_lz = no_lz
        self.n = len(data)
        self.head3 = {}
        self.head2 = {}
        self.prev3 = array('i', [-1]) * self.n
        self.inserted = 0
        self.chunk_start = 0
        self.chunk_end = self.n
        self.chunk_base_state = None  # (lit_state, hist copy) for history checks? not needed

    def insert_until(self, limit):
        data = self.data
        n = self.n
        head3 = self.head3
        head2 = self.head2
        prev3 = self.prev3
        i = self.inserted
        while i < limit:
            if i + 3 <= n:
                k = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2]
                prev3[i] = head3.get(k, -1)
                head3[k] = i
            if i + 2 <= n:
                k2 = (data[i] << 8) | data[i + 1]
                head2[k2] = i
            i += 1
        self.inserted = i

    def lcp(self, pos, src, maxlen):
        data = self.data
        l = 0
        # Fast bulk compare in 64-byte chunks, then bytes.
        while l + 64 <= maxlen:
            if data[pos + l:pos + l + 64] != data[src + l:src + l + 64]:
                break
            l += 64
        while l < maxlen and data[pos + l] == data[src + l]:
            l += 1
        return l

    def choose(self, rel, cur):
        """Return None for literal, or ('new', length, dm1) / ('rep', length, idx)."""
        if self.no_lz:
            return None
        data = self.data
        pos = self.chunk_start + rel
        n = self.n
        remaining = self.chunk_end - pos
        if remaining < 2:
            return None
        dict_bytes = self.dict_bytes
        # Rep candidates against current live history
        best = None  # (length, priority, kind, arg)
        hist = self.hist
        max_rep = min(4201, remaining)
        for idx in self.REP_SLOTS:
            dm1 = hist[idx]
            dist = dm1 + 1
            if dist < 1 or dist > pos or dist > dict_bytes:
                continue
            src = pos - dist
            maxl = max_rep
            maxl = min(maxl, remaining)
            if maxl < 2:
                continue
            # quick first-two check
            if data[pos] != data[src] or data[pos + 1] != data[src + 1]:
                continue
            l = self.lcp(pos, src, maxl)
            if l < 2:
                continue
            if l == 2:
                if idx > 3:
                    continue
                k_ok = True
            else:
                k_ok = True
            cand_len = l
            # priority: longer wins, rep preferred on tie, earlier slot on tie
            prio = (cand_len, 1, -idx)
            if best is None or prio > best[0]:
                best = (prio, 'rep', cand_len, idx)
        # New matches via 3-byte hash chain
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
                    # Check encodability
                    if l >= 5:
                        ok = True
                    elif l in (3, 4):
                        ok = (dm1 < 524320)
                    else:
                        ok = False
                    if ok:
                        best_new_len = l
                        best_new_dm1 = dm1
                        if l >= maxl:
                            break
                cand = prev3_val(self.prev3, cand)
            if best_new_len >= 3:
                dm1 = best_new_dm1
                prio = (best_new_len, 0, -dm1)
                if best is None or prio > best[0]:
                    best = (prio, 'new', best_new_len, dm1)
        # 2-byte new match (class 1, dist <=64) only if nothing longer found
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


def prev3_val(prev3, i):
    return prev3[i]


# ============================================================================
# 6. Settings, stream assembly, top-level encode
# ============================================================================

DEFAULT_PARAMS = {
    'bm': 4, 'bc': 4, 'bll': 8, 'blr': 4, 'blo': 8, 'pc': 2,
    'dmY': 4, 'dmX': 3, 'bit29': 1, 'cm': 1, 'mtt': 0,
    'rd': 31, 'lm': 0, 'rt': 0, 'dict': 1, 'mt': 1,
    'blockbyte': 0, 'ldmf': 0, 'gm': 0,
}


def pack_settings(p):
    w0 = ((p['bm'] & 0xF) |
          ((p['bc'] & 0xF) << 4) |
          ((p['bll'] & 0xF) << 8) |
          ((p['blr'] & 0xF) << 12) |
          ((p['blo'] & 0xF) << 16) |
          ((p['pc'] & 7) << 20) |
          ((p['dmY'] & 7) << 23) |
          ((p['dmX'] & 7) << 26) |
          ((p['bit29'] & 1) << 29) |
          ((p['cm'] & 1) << 30) |
          ((p['mtt'] & 1) << 31)) & 0xFFFFFFFF
    w1 = ((p['rd'] & 0xFF) |
          ((p['lm'] & 7) << 8) |
          ((p['rt'] & 3) << 11) |
          ((p['dict'] & 0x7F) << 13) |
          (((p['mt'] - 1) & 0xF) << 20) |
          ((p['blockbyte'] & 0xFF) << 24)) & 0xFFFFFFFF
    b8 = (p['ldmf'] & 1) | ((p['gm'] & 7) << 1)
    return struct.pack('<IIB', w0, w1, b8)


def choose_blockbyte(n):
    if n <= 0:
        return 0
    code = (n + 0x200000 - 1) // 0x200000 - 1
    return max(0, min(7, code))


def encode_stream(data, params=None, no_lz=False, raw_fallback=True,
                  max_chain=64, chunk_size=None):
    """Encode `data` into a complete lolz v22c4b stream (bytes).

    chunk_size limits the uncompressed bytes per coded chunk (default: one
    chunk for the whole input).  Multiple chunks share the same per-stream
    model/history/header state, exercising chunk-boundary symmetry.
    """
    p = dict(DEFAULT_PARAMS)
    if params:
        p.update(params)
    n = len(data)
    if p.get('dict') is None:
        if n > 0:
            p['dict'] = max(1, min(127, (n + 0xFFFFFF) // 0x1000000))
        else:
            p['dict'] = 1
    p['blockbyte'] = choose_blockbyte(n)

    st = EncState(p)
    hdr = HeaderEncoder()
    record = bytearray()
    stats = {'chunks': 0, 'raw_chunks': 0, 'lits': 0, 'matches': 0,
             'events': 0, 'max_chain': max_chain}

    if n > 0:
        if chunk_size is None or chunk_size <= 0 or chunk_size >= n:
            chunk_size = n
        matcher = Matcher(data, st.hist, st.dict_bytes, max_chain=max_chain,
                          no_lz=no_lz)
        off = 0
        while off < n:
            clen = min(chunk_size, n - off)
            chunk = data[off:off + clen]
            matcher.chunk_start = off
            matcher.chunk_end = off + clen
            # Snapshot state needed if coded output is not smaller than raw.
            snap_b50 = bytes(st.b50.buf)
            snap_b58 = bytes(st.b58.buf)
            snap_hist = list(st.hist)
            snap_lit = st.lit_state
            snap_ppos = st.ppos
            snap_abs = st.abs_pos
            ev = EvVec()
            lits, matches = st.encode_chunk(ev, chunk, matcher)
            payload = ev.flush()
            stats['lits'] += lits
            stats['matches'] += matches
            stats['events'] += len(ev)
            if raw_fallback and len(payload) >= clen:
                # Roll back model/history state; the ring already holds the
                # raw bytes written by the attempted token simulation.
                st.b50.buf[:] = snap_b50
                st.b58.buf[:] = snap_b58
                st.hist[:] = snap_hist
                st.lit_state = snap_lit
                # Raw chunks do not run the token loop, but do advance the
                # output cursor and absolute position by clen bytes.
                st.ppos = (snap_ppos + clen) % st.dict_bytes
                st.abs_pos = snap_abs + clen
                hdr.encode_chunk(0x3F, clen)
                record.extend(chunk)
                stats['raw_chunks'] += 1
                stats['chunks'] += 1
            else:
                hdr.encode_chunk(0x00, clen, len(payload), 0)
                record.extend(payload)
                stats['chunks'] += 1
            off += clen
    # End-of-block marker chunk header: type 0x3f, A=0, B=0.
    hdr.encode_chunk(0x3F, 0)
    H = hdr.finish()

    out = bytearray()
    out.extend(pack_settings(p))
    # mode 0, one stream: [A16=ceil(max record/64KiB), uint32 V, H], record, u32 0.
    # Original samples carry A_s = ceil(record_len / 65536) (e.g. 256KiB raw ->
    # 0x04, 21MiB ldmf stream max record 1050470 -> 0x11); the decoder uses it
    # as the per-record capacity in 64KiB units.
    if len(record) > 0:
        rec_units = (len(record) + 0xFFFF) // 0x10000
    else:
        rec_units = 0
    out.extend(struct.pack('<HI', rec_units & 0xFFFF, len(H)))
    out.extend(H)
    if len(record) > 0:
        out.extend(struct.pack('<I', len(record)))
        out.extend(record)
    out.extend(struct.pack('<I', 0))
    stats['out_bytes'] = len(out)
    return bytes(out), stats


# ============================================================================
# 7. CLI
# ============================================================================

def main(argv):
    args = argv[1:]
    in_path = None
    out_path = None
    cm = 1
    no_lz = False
    raw_fallback = True
    quiet = False
    max_chain = 64
    dict_field = None
    chunk_size = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == '--cm':
            i += 1
            if i >= len(args):
                sys.stderr.write("argument --cm requires a value\n")
                return 2
            cm = int(args[i])
            if cm not in (0, 1):
                sys.stderr.write("--cm must be 0 or 1\n")
                return 2
        elif a == '--no-lz':
            no_lz = True
        elif a == '--no-raw-fallback':
            raw_fallback = False
        elif a == '--quiet':
            quiet = True
        elif a == '--max-chain':
            i += 1
            if i >= len(args):
                sys.stderr.write("argument --max-chain requires a value\n")
                return 2
            max_chain = int(args[i])
        elif a == '--dict':
            i += 1
            if i >= len(args):
                sys.stderr.write("argument --dict requires a value\n")
                return 2
            dict_field = int(args[i])
        elif a == '--chunk-size':
            i += 1
            if i >= len(args):
                sys.stderr.write("argument --chunk-size requires a value\n")
                return 2
            chunk_size = int(args[i])
        elif a in ('-h', '--help'):
            sys.stderr.write("usage: %s <input> <output.lolz> [--cm 0|1] "
                             "[--no-lz] [--no-raw-fallback] [--max-chain N] "
                             "[--dict F] [--chunk-size N] [--quiet]\n" % argv[0])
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
        sys.stderr.write("usage: %s <input> <output.lolz>\n" % argv[0])
        return 2
    try:
        with open(in_path, 'rb') as f:
            data = f.read()
        params = dict(DEFAULT_PARAMS)
        params['cm'] = cm
        params['dict'] = dict_field
        out, stats = encode_stream(data, params=params, no_lz=no_lz,
                                   raw_fallback=raw_fallback,
                                   max_chain=max_chain,
                                   chunk_size=chunk_size)
        with open(out_path, 'wb') as f:
            f.write(out)
        if not quiet:
            ratio = (len(out) / len(data)) if data else 0.0
            sys.stderr.write(
                "lolz_refenc: %d -> %d bytes (%.4f), cm=%d chunks=%d raw=%d "
                "lits=%d matches=%d events=%d\n" % (
                    len(data), len(out), ratio, cm, stats['chunks'],
                    stats['raw_chunks'], stats['lits'], stats['matches'],
                    stats['events']))
    except (OSError, ValueError, IndexError, struct.error) as e:
        sys.stderr.write("encode error: %s\n" % e)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
