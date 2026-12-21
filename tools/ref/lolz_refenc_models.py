#!/usr/bin/env python3
"""
loly - reference encoder prototype with special data-type models (WP20).

Extends the Wave 5 reference encoder (tools/ref/lolz_refenc.py) with
encoder-side detection-model support:
  - o1 position-context chunk types 12..15 (no special state model)
  - raw graphics 8/16/24/32-bit pixel models (chunk types 1..4,
    special states 5..8), including gm X=0/1/2, Y catch-up
  - DXT1/3/5 chunk types 5..7 and special states 0..4
    (state0 DXT5 alpha endpoints dmY 0..4, state1 DXT5 alpha
    indices, state2 colour endpoints dmX 0..3, state3 colour
    indices, state4 DXT3 explicit alpha)

It reuses the validated static tables, model reset templates and (for
non-selected adaptive-model cost updates) the cost functions of
tools/ref/lolz_refdec.py, and the rANS/event/header machinery of
tools/ref/lolz_refenc.py.  Output is a valid v22c4b stream decodable by
lolz_refdec.py and (for types accepted by the original decoder) by the
original cls-lolz_x64.exe.

Usage:
    python3 -I lolz_refenc_models.py <input> <output.lolz> [options]

Options:
    --type N           chunk type (0, 1..7, 12..15; default 0)
    --aux N            width hint (chunk header tree2; default 0)
    --gm N             raw-model gm (0..5, bits X=gm>>1, Y=gm&1)
    --dmX N            DXT colour endpoint model selector (0..3)
    --dmY N            DXT5 alpha endpoint model selector (0..4)
    --cm 0|1           context mixing off/on (default 1)
    --no-lz            literal-only coding (types 0/12..15)
    --no-raw-fallback  never emit type-0x3f raw chunks
    --max-chain N      matchfinder chain depth (default 64)
    --dict F           dictionary field (default auto)
    --chunk-size N     max bytes per chunk (default whole input)
    --match-min N      override match-length guard for special chunks
    --quiet            suppress statistics
"""
import sys, os, struct, bisect
from array import array

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
import lolz_refdec as dec
import lolz_refenc as enc


# ============================================================================
# 0. Shared constants and small helpers
# ============================================================================

TGT16_1F00 = dec.TGT16_1F00
TGT16_1C00 = dec.TGT16_1C00
TGT16_2980 = dec.TGT16_2980
TGT8_2F20 = dec.TGT8_2F20
TGT8_11A0 = dec.TGT8_11A0
TGT8_1E40 = dec.TGT8_1E40
TGT9_1AA0 = dec.TGT9_1AA0
TGT7_10E0 = dec.TGT7_10E0
TGT4_2D40 = dec.TGT4_2D40
TGT32_1260 = dec.TGT32_1260

RAW_BASES = dec.RAW_BASES
RAW_BITS = dec.RAW_BITS
RAW_CODE_TABLE = dec.RAW_CODE_TABLE
s16 = dec.s16
zigzag_s8 = dec.zigzag_s8
code_to_raw_sym = dec.code_to_raw_sym

# Special state widths (bytes advanced per special token).
SPECIAL_WIDTH = {0: 2, 1: 6, 2: 4, 3: 4, 4: 8,
                 5: 1, 6: 2, 7: 3, 8: 4}


def _s8(v):
    v &= 0xFF
    return v - 256 if v >= 128 else v


def _s32(v):
    v &= 0xFFFFFFFF
    return v - 0x100000000 if v >= 0x80000000 else v


# ============================================================================
# 1. Extended event/model primitives (forward inverses of special decoders)
# ============================================================================

def _cdf_span(mv, wi, sym, n, signed_width=False):
    """Return pre-update (lo, hi, width) for a threshold CDF model."""
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    if signed_width:
        width = ((hi - lo) & 0xFFFFFFFF)
    else:
        width = (hi - lo) & 0xFFFF
    return lo, hi, width


def ev_sym16_p(mv, off, tgt, shift, sym, ev, price_kind='classic'):
    """16-symbol CDF encode; returns decoder decA-style price.

    price_kind: 'classic' -> PRICE_TABLE[(hi-lo & 0xffff)>>2]
                'alpha'   -> dec._pdiff(lo, hi)  (32-bit mask, all CDF helpers)
    """
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFF
    if price_kind == 'alpha':
        price = dec._pdiff(lo, hi)
    else:
        price = dec.PRICE_TABLE[width >> 2]
    ev.add(lo, width, 15)
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    return price


def ev_sym9_p(mv, off, tgt, shift, sym, ev, price_kind='classic'):
    """9-symbol CDF (16 stored words, target TGT9_1AA0, shift 6)."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFF
    ev.add(lo, width, 15)
    if price_kind == 'alpha':
        price = dec._pdiff(lo, hi)
    else:
        price = dec.PRICE_TABLE[width >> 2]
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    return price


def ev_sym8_p(mv, off, tgt, shift, sym, ev, price_kind='classic'):
    """8-symbol CDF (9 stored words) encode; returns price."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFF
    if price_kind == 'alpha':
        price = dec._pdiff(lo, hi)
    elif price_kind == 'tableA':
        price = dec._price_diff(lo, hi)
    else:
        price = dec.PRICE_TABLE[width >> 2]
    ev.add(lo, width, 15)
    row = tgt[sym]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    return price


def ev_sym7_10e0(mv, off, sym, ev):
    """7-symbol CDF (8 stored words), target TGT7_10E0, shift 6."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFFFFFF
    ev.add(lo, (hi - lo) & 0xFFFF, 15)
    price = dec._price_diff(lo, hi)
    row = TGT7_10E0[sym]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 6)) & 0xFFFF
    return price


def ev_sym32_1260(mv, off, sym, ev):
    """32-symbol CDF (33 stored words), target TGT32_1260, shift 7."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFFFFFF
    ev.add(lo, (hi - lo) & 0xFFFF, 15)
    price = dec._price_diff(lo, hi)
    row = TGT32_1260[sym]
    for k in range(32):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 7)) & 0xFFFF
    return price


def ev_sym4_2d40(mv, off, sym, ev):
    """4-symbol CDF (8 stored words), target TGT4_2D40, shift 7."""
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFFFFFF
    ev.add(lo, (hi - lo) & 0xFFFF, 15)
    price = dec._price_diff(lo, hi)
    row = TGT4_2D40[sym]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 7)) & 0xFFFF
    return price


def ev_bin_p(mv, off, bits, shift, bit, ev, price_kind='classic', pshift=0):
    """Binary rANS decision encode; returns price (pre-update probability)."""
    wi = off >> 1
    p = mv[wi]
    m = 1 << bits
    if price_kind == 'classic':
        sel = p if bit == 0 else (m - p)
        price = dec.PRICE_TABLE[(sel >> 3) & 0x1FFF]
    elif price_kind == 'alpha':
        sel = p if bit == 0 else (m - p)
        price = dec._aprice(sel >> pshift)
    else:
        price = 0
    if bit == 0:
        ev.add(0, p, bits)
        mv[wi] = (p + ((m - p) >> shift)) & 0xFFFF
    else:
        ev.add(p, m - p, bits)
        mv[wi] = (p - (p >> shift)) & 0xFFFF
    return price


# ============================================================================
# 2. Ring adapter (compatible with refdec cost functions)
# ============================================================================

class RingWrap:
    __slots__ = ('buf', 'size')
    def __init__(self, buf, size):
        self.buf = buf
        self.size = size
    def read(self, idx):
        return self.buf[idx % self.size]
    def write(self, idx, val):
        self.buf[idx % self.size] = val & 0xFF
    def fill(self, start, length, val):
        if length <= 0:
            return
        size = self.size
        if length > size:
            length = size
        pos = start % size
        while length > 0:
            take = min(length, size - pos)
            self.buf[pos:pos + take] = bytes([val & 0xFF]) * take
            length -= take
            pos = (pos + take) % size


# ============================================================================
# 3. Main encoder state with chunk-type contexts and special models
# ============================================================================

class EncStateModels:
    def __init__(self, params):
        self.params = params
        self.cm = params['cm']
        self.dict_bytes = (params['dict'] & 0x7F) << 24
        self.block_count = self.dict_bytes >> 24
        self.ring_buf = bytearray(self.dict_bytes)
        self.ring = RingWrap(self.ring_buf, self.dict_bytes)
        self.ring_obj = self.ring  # alias for reused refdec cost funcs
        self.b50 = dec.ModelBuffer(dec.get_template('b50'))
        self.b58 = dec.ModelBuffer(dec.get_template('b58'))
        self.b70 = dec.ModelBuffer(dec.get_template('b70'))
        self.b78 = dec.ModelBuffer(dec.get_template('b78'))
        self.m16 = self.b50.u16
        self.m58 = self.b58.u16
        self.m70 = self.b70.u16
        self.m78 = self.b78.u16
        self.hist = [0] * 22
        self.lit_state = 0
        self.ppos = 0
        self.abs_pos = 0
        self.ctx_mask = (1 << params['pc']) - 1
        self.sh_bm = (8 - params['bm']) & 0x3F
        self.sh_bc = (8 - params['bc']) & 0x3F
        self.sh_bll = (8 - params['bll']) & 0x3F
        self.sh_blo = (8 - params['blo']) & 0x3F
        self.sh_blr = (8 - params['blr']) & 0x3F
        self.predictor_state = [
            self.m16[0xE5FE0 >> 1], self.m16[0xE5FE2 >> 1],
            self.m16[0xE5FE4 >> 1]]
        self.raw_last = {5: 0, 6: 0, 7: 0, 8: 0}

    # -- ring helpers -------------------------------------------------------
    def ring_get(self, idx):
        return self.ring_buf[idx % self.dict_bytes]

    def ring_write(self, idx, data):
        n = len(data)
        if n == 0:
            return
        d = self.dict_bytes
        i = idx % d
        if n >= d:
            self.ring_buf[:] = data[-d:]
            return
        take = min(n, d - i)
        self.ring_buf[i:i + take] = data[:take]
        rem = n - take
        if rem:
            self.ring_buf[0:rem] = data[take:]

    def _gauge(self, v):
        return dec.DecoderState._gauge(self, v)

    # -- context row / state dispatch --------------------------------------
    def chunk_ctx(self, typ, rel):
        row_off = (0x0F if typ == 0x3E else (typ if typ < 0x24 else 0x24)) * 16
        phase = rel & self.ctx_mask
        ctx = dec.ROWS_5B40[row_off + phase]
        sid = dec.STATE_LOOKUP_5AC0[ctx]
        return ctx, sid

    # -- model snapshots (raw fallback rollback) ----------------------------
    def snapshot(self):
        return {
            'b50': bytes(self.b50.buf),
            'b58': bytes(self.b58.buf),
            'b70': bytes(self.b70.buf),
            'b78': bytes(self.b78.buf),
            'hist': list(self.hist),
            'lit_state': self.lit_state,
            'ppos': self.ppos,
            'abs_pos': self.abs_pos,
            'ctx_mask': self.ctx_mask,
            'predictor_state': list(self.predictor_state),
            'raw_last': dict(self.raw_last),
        }

    def restore_models(self, snap):
        self.b50.buf[:] = snap['b50']
        self.b58.buf[:] = snap['b58']
        self.b70.buf[:] = snap['b70']
        self.b78.buf[:] = snap['b78']
        self.hist[:] = snap['hist']
        self.lit_state = snap['lit_state']
        self.ctx_mask = snap['ctx_mask']
        self.predictor_state[:] = snap['predictor_state']
        self.raw_last = dict(snap['raw_last'])

    # -- symbol coding helpers ---------------------------------------------
    def code_sym16(self, mv, aoff, boff, woff, tgt, shift, sym, ev):
        if self.cm:
            enc.ev_sym16_mixed(mv, aoff, boff, woff, tgt, shift, sym, ev)
        else:
            enc.ev_sym16(mv, aoff, tgt, shift, sym, ev)

    # -- literal path -------------------------------------------------------
    def code_literal(self, ev, ctx, byte, st, last, rep0s):
        hi = byte >> 4
        lo = byte & 0xF
        a_off = ctx * 0x880 + (rep0s >> self.sh_blr) * 0x22
        if self.cm:
            b_off = 0x26C80 + ctx * 0x2200 + (last >> self.sh_blo) * 0x22
            w_off = 0xC1E80 + (last >> self.sh_bc) * 0x920 + ctx * 0x20 + st * 2
            enc.ev_sym16_mixed(self.m58, a_off, b_off, w_off, TGT16_1F00, 6, hi, ev)
        else:
            enc.ev_sym16(self.m58, a_off, TGT16_1F00, 6, hi, ev)
        lowctx = hi if hi != (rep0s >> 4) else (0x10 + (rep0s & 0xF))
        a2_off = 0xE6680 + ctx * 0x440 + lowctx * 0x22
        if self.cm:
            b2_off = 0xF9CC0 + ctx * 0x2200 + (last >> self.sh_bll) * 0x22
            w2_off = 0x194EC0 + (last >> self.sh_bc) * 0x920 + ctx * 0x20 + st * 2
            enc.ev_sym16_mixed(self.m58, a2_off, b2_off, w2_off,
                               TGT16_1C00, 7, lo, ev)
        else:
            enc.ev_sym16(self.m58, a2_off, TGT16_1C00, 7, lo, ev)

    # -- match path ---------------------------------------------------------
    def code_match_class(self, ev, ctx, k, st, last, rep0s, rep0_dist):
        a_off = 0x1240 + ctx * 0x220 + st * 0x22
        if self.cm:
            b_off = 0xAD60 + (rep0s >> self.sh_bm) * 0x440 + \
                    rep0_dist.bit_length() * 0x22
            w_off = 0x1BD60 + (last >> self.sh_bc) * 0x20 + st * 2
            enc.ev_sym16_mixed(self.m16, a_off, b_off, w_off,
                               TGT16_1F00, 6, k, ev)
        else:
            enc.ev_sym16(self.m16, a_off, TGT16_1F00, 6, k, ev)

    def _dist_slot_emit(self, ev, base_off, slot, st, rep0_dist, cm_initial=True):
        bl = rep0_dist.bit_length()
        if cm_initial:
            self.code_sym16(self.m16, base_off,
                            base_off + 0x44 + bl * 0x22,
                            base_off + 0x484 + st * 2,
                            TGT16_2980, 5, slot, ev)
        else:
            enc.ev_sym16(self.m16, base_off, TGT16_2980, 5, slot, ev)

    def emit_new_match(self, ev, ctx, length, dm1, st, last, rep0s):
        rep0_dist = self.hist[0]
        if length == 2:
            if dm1 >= 64:
                raise ValueError("class1 distance out of range")
            self.code_match_class(ev, ctx, 1, st, last, rep0s, rep0_dist)
            s1 = dm1 >> 3
            s2 = dm1 & 7
            enc.ev_sym8(self.m16, 0x1C560 + ctx * 0x12, TGT8_11A0, 6, s1, ev)
            enc.ev_sym8(self.m16, 0x1CA82 + ctx * 0x120 +
                        (0x90 if st > 9 else 0) + s1 * 0x12,
                        TGT8_2F20, 7, s2, ev)
            self.hist[18:22] = self.hist[17:21]
            self.hist[17] = dm1
            return dec.A270[st]
        slot = enc.dist_slot_for(dm1)
        if length in (3, 4):
            if slot > 15:
                raise ValueError("class2 slot out of range")
            self.code_match_class(ev, ctx, 2, st, last, rep0s, rep0_dist)
            self._dist_slot_emit(ev, 0x225C2, slot, st, rep0_dist, True)
            enc.encode_dist_tail(ev, self.m16, 0x225C2, slot, dm1)
            g = (dm1 & 0xFFFFFFFF).bit_length() & ~3 if dm1 else 0
            p_off = 0x21CA2 + ctx * 0x20 + (2 if st == 0 else 0) + g
            bit = length - 3
            enc.ev_bin(self.m16, p_off, 14, 5, bit, ev)
            self.hist[18:22] = self.hist[17:21]
            self.hist[17] = dm1
            return dec.A270[st]
        if length > 4196:
            raise ValueError("class3 length too large")
        self.code_match_class(ev, ctx, 3, st, last, rep0s, rep0_dist)
        if slot < 15:
            self._dist_slot_emit(ev, 0x313E6, slot, st, rep0_dist, True)
        else:
            self._dist_slot_emit(ev, 0x313E6, 15, st, rep0_dist, True)
            enc.ev_sym16(self.m16, 0x313E6 + 0x22, TGT16_2980, 5, slot - 15, ev)
        enc.encode_dist_tail(ev, self.m16, 0x313E6, slot, dm1)
        g = dm1.bit_length() if dm1 else 0
        q = (g >> 2) * 0x44
        off4 = 0x276A6 + ctx * 0x220 + (0x22 if st == 0 else 0) + q
        off5 = 0x311C6 + (g >> 2) * 0x22
        enc.encode_length(ev, self.m16, off4, off5, length - 5)
        self.hist[18:22] = self.hist[17:21]
        self.hist[17] = dm1
        return dec.A270[st]

    def emit_rep_match(self, ev, ctx, length, idx, st, last, rep0s):
        rep0_dist = self.hist[0]
        dm1 = self.hist[idx]
        if length == 2:
            if idx > 3:
                raise ValueError("len-2 rep class needs idx<=3")
            k = 12 + idx
            self.code_match_class(ev, ctx, k, st, last, rep0s, rep0_dist)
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
        if length < 3 or length > 4201:
            raise ValueError("rep length out of range")
        self.code_match_class(ev, ctx, k, st, last, rep0s, rep0_dist)
        flag = 1 if idx != 0 else 0
        if k == 10:
            sel = list(dec.A697).index(idx)
            enc.ev_sym16(self.m16, 0x364CA + ctx * 0x220 + st * 0x22,
                         TGT16_1F00, 6, sel, ev)
        if length <= 9:
            s = length - 3
            enc.ev_sym8(self.m16, 0x3FFEA + ctx * 0x240 + st * 0x24 + flag * 0x12,
                        TGT8_2F20, 7, s, ev)
        else:
            enc.ev_sym8(self.m16, 0x3FFEA + ctx * 0x240 + st * 0x24 + flag * 0x12,
                        TGT8_2F20, 7, 7, ev)
            extra = length - 10
            off4 = 0x4A42A + ctx * 0x2200 + st * 0x22 + flag * 0x220
            off5 = 0xE562A + flag * 0x22
            enc.encode_length(ev, self.m16, off4, off5, extra)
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

    # -- special model encoding hooks (implemented below) ------------------
    def _raw16_rec1_ctx(self, model_off, stride, cur):
        return dec.DecoderState._raw16_rec1_ctx(self, model_off, stride, cur)

    def _raw16_rec1_tree_cost(self, r, model_off, bsr, E, sym, r0, r1):
        return dec.DecoderState._raw16_rec1_tree_cost(
            self, r, model_off, bsr, E, sym, r0, r1)

    def _raw24_rec1_ctx(self, model_off, stride, cur):
        return dec.DecoderState._raw24_rec1_ctx(self, model_off, stride, cur)

    def _raw32_rec1_ctx(self, model_off, stride, cur):
        return dec.DecoderState._raw32_rec1_ctx(self, model_off, stride, cur)

    def _raw_cost_rec(self, sid, rec, stride, p_ring):
        fn = {
            (5, 0): dec.DecoderState._raw8_rec0_cost,
            (5, 1): dec.DecoderState._raw8_rec1_cost,
            (6, 0): dec.DecoderState._raw16_rec0_cost,
            (6, 1): dec.DecoderState._raw16_rec1_cost,
            (7, 0): dec.DecoderState._raw24_rec0_cost,
            (7, 1): dec.DecoderState._raw24_rec1_cost,
            (8, 0): dec.DecoderState._raw32_rec0_cost,
            (8, 1): dec.DecoderState._raw32_rec1_cost,
        }[(sid, rec)]
        model_off = {5: 0, 6: 0x23A38, 7: 0x71EA0, 8: 0xEE738}[sid]
        return fn(self, model_off, stride, p_ring)

    @staticmethod
    def _dot_w(mv, fld, byte_off):
        wi = byte_off >> 1
        return sum(fld[i] * s16(mv[wi + i]) for i in range(len(fld)))

    @staticmethod
    def _upd_w(mv, byte_off, fld, res):
        if res == 0:
            return
        wi = byte_off >> 1
        rs = 1 if res < 0 else 0
        for i, f in enumerate(fld):
            if f != 0:
                fs = 1 if f < 0 else 0
                old = s16(mv[wi + i])
                mv[wi + i] = (old + (1 if fs == rs else -1)) & 0xFFFF

    def _raw_res16_emit(self, ev, cell, res, want_price):
        code = zigzag_s8(res)
        sym = code_to_raw_sym(code)
        price = ev_sym16_p(self.m78, cell, TGT16_1C00, 7, sym, ev)
        base, bits = RAW_CODE_TABLE[sym]
        if bits > 0:
            ev_low_bits = enc.ev_low_bits
            ev_low_bits(bits, code - base, ev)
            price += bits << 12
        return price if want_price else 0

    # ---- raw8 rec0 / rec1 -------------------------------------------------
    def _enc_raw8_rec0(self, ev, model_off, stride, cur, outbyte, want_price):
        m78 = self.m78
        ring = self.ring
        if stride == 0:
            b = [ring.read(cur - 3), ring.read(cur - 2), ring.read(cur - 1),
                 0, 0, 0, 0, 0]
        else:
            b = [ring.read(cur - 3 + i) for i in range(8)]
        fc = [0] * 8
        fc[0] = s16((b[1] - b[0]) & 0xFFFF)
        fc[1] = s16((b[2] - b[1]) & 0xFFFF)
        if stride != 0:
            R = [ring.read(cur + stride - 2 + i) for i in range(8)]
            r2_0 = ring.read(cur + 2 * stride)
            r2_1 = ring.read(cur + 2 * stride + 1)
            p_m1 = ring.read(cur - 1)
            fr = [0] * 8
            fr[0] = s16((R[0] - R[1]) & 0xFFFF)
            fr[1] = s16((R[1] - R[2]) & 0xFFFF)
            fr[2] = s16((R[2] - R[3]) & 0xFFFF)
            fr[3] = s16((R[3] - R[4]) & 0xFFFF)
            fr[4] = 0
            fr[5] = s16((R[1] - p_m1) & 0xFFFF)
            fr[6] = s16((R[2] - r2_0) & 0xFFFF)
            fr[7] = s16((R[3] - r2_1) & 0xFFFF)
        else:
            fr = [0] * 8
        w1off = model_off + 8
        w2off = model_off + 0x18
        total = 0
        for i in range(8):
            total += fc[i] * s16(m78[(w1off >> 1) + i])
            total += fr[i] * s16(m78[(w2off >> 1) + i])
        total &= 0xFFFFFFFF
        s = (total + 0x800) & 0xFFFFFFFF
        if s >= 0x80000000:
            s -= 0x100000000
        pred = s >> 12
        cell = (model_off + 0x38 + self._gauge(pred) * 0x2200 +
                self._gauge(fc[1]) * 0x220 + self._gauge(fr[5]) * 0x22)
        res = _s8(outbyte - b[2] - pred)
        price = self._raw_res16_emit(ev, cell, res, want_price)
        if res != 0:
            self._upd_w(m78, w1off, fc[:2], res)
            if stride != 0:
                self._upd_w(m78, w2off, fr, res)
        return price

    def _enc_raw8_rec1(self, ev, model_off, stride, cur, outbyte, want_price):
        m78 = self.m78
        ring = self.ring
        b0 = ring.read(cur - 2)
        b1 = ring.read(cur - 1)
        if stride != 0:
            x0 = ring.read(cur + stride - 1)
            x1 = ring.read(cur + stride)
        else:
            x0 = b0
            x1 = b1
        f0 = (((2 * b1 - b0 - x0) & 0xFFFF) >> 1) & 0xFF
        z0 = zigzag_s8(f0)
        prev_bl = b1.bit_length()
        if z0 == 0:
            bsr = 0
            top = 0
        else:
            bsr = z0.bit_length() - 1
            top = (z0 >> bsr) & 1
        cell = model_off + 0x22038 + prev_bl * 0x200 + bsr * 0x40 + top * 0x20
        actual = outbyte
        a = (b1 + x1 + 1) >> 1
        r = zigzag_s8((actual - a) & 0xFF)
        sym = r.bit_length()
        price = ev_sym9_p(m78, cell, TGT9_1AA0, 6, sym, ev)
        if sym > 0:
            tree_base = model_off + 0x23238 + bsr * 0x100
            p_off = tree_base + (sym - 1) * 0x10 + top * 4
            bit0 = (r >> (sym - 1)) & 1
            price += ev_bin_p(m78, p_off, 16, 5, bit0, ev)
            if sym >= 2:
                node = model_off + 0x23238 + bsr * 0x100 + \
                       (sym - 2) * 0x10 + bit0 * 0x80
                prev_bit = bit0
                for lvl in range(sym - 2, -1, -1):
                    bit = (r >> lvl) & 1
                    off = node + prev_bit * 4
                    price += ev_bin_p(m78, off, 16, 5, bit, ev)
                    if lvl & 3:
                        node -= 0x10
                    prev_bit = bit
        return price if want_price else 0

    # ---- raw16 rec0 / rec1 ------------------------------------------------
    def _raw16_rec0_pre(self, model_off, stride, cur):
        ring = self.ring
        fc = [ring.read(cur - 4 + i) - ring.read(cur - 6 + i) for i in range(8)]
        if stride != 0:
            row0 = [ring.read(cur + stride - 4 + i) for i in range(8)]
            shifted = [ring.read(cur + stride - 2 + i) for i in range(8)]
            frB = [row0[i] - shifted[i] for i in range(8)]
            q = [ring.read(cur - 4 + i) for i in range(8)][:4] + \
                [ring.read(cur + 2 * stride + i) for i in range(8)][:4]
            frA = [row0[i] - q[i] for i in range(8)]
        else:
            frA = [0] * 8
            frB = [0] * 8
        return fc, frA, frB

    def _enc_raw16_rec0(self, ev, model_off, stride, cur, outbytes, want_price):
        m78 = self.m78
        ring = self.ring
        fc, frA, frB = self._raw16_rec0_pre(model_off, stride, cur)
        price = 0
        # stage 1
        total = self._dot_w(m78, fc[:4], model_off + 8)
        if stride != 0:
            total += self._dot_w(m78, frA, model_off + 0x18)
            total += self._dot_w(m78, frB, model_off + 0x28)
        pred1 = _s32(total + 0x800) >> 12
        cell1 = (model_off + 0x38 + self._gauge(pred1) * 0x2200 +
                 self._gauge(fc[2]) * 0x220 + self._gauge(frA[2]) * 0x22)
        prev0 = ring.read(cur - 2)
        prev1 = ring.read(cur - 1)
        delta1b = (outbytes[0] - prev0) & 0xFF
        res = _s8(delta1b - pred1)
        price += self._raw_res16_emit(ev, cell1, res, True)
        if res != 0:
            self._upd_w(m78, model_off + 8, fc[:4], res)
            if stride != 0:
                self._upd_w(m78, model_off + 0x18, frA, res)
                self._upd_w(m78, model_off + 0x28, frB, res)
        d1s = _s8(delta1b)
        # stage 2
        base2 = model_off + 0x22030
        cur_vec = fc[:4] + [d1s]
        total2 = self._dot_w(m78, cur_vec, base2 + 8)
        if stride != 0:
            total2 += self._dot_w(m78, frA, base2 + 0x18)
            total2 += self._dot_w(m78, frB, base2 + 0x28)
        pred2 = _s32(total2 + 0x800) >> 12
        cell2 = (base2 + 0x38 + self._gauge(pred2) * 0x2200 +
                 self._gauge(fc[3]) * 0x220 + self._gauge(frA[3]) * 0x22)
        delta2b = (outbytes[1] - prev1) & 0xFF
        res2 = _s8(delta2b - pred2)
        price += self._raw_res16_emit(ev, cell2, res2, True)
        if res2 != 0:
            self._upd_w(m78, base2 + 8, cur_vec, res2)
            if stride != 0:
                self._upd_w(m78, base2 + 0x18, frA, res2)
                self._upd_w(m78, base2 + 0x28, frB, res2)
        return price if want_price else 0

    def _enc_raw16_rec1_tree(self, ev, model_off, bsr, E, sym, r0, r1):
        if sym == 0:
            return 0
        m78 = self.m78
        price = 0
        tb = model_off + 0x46468 + bsr * 0x1000
        base1 = tb + E * 8 + (sym - 1) * 0x80
        node = 1
        pos0 = sym - 1
        for j in range(2):
            bit = ((r1 if j == 0 else r0) >> pos0) & 1
            price += ev_bin_p(m78, base1 + node * 2, 16, 5, bit, ev)
            node = node * 2 + bit
        P2 = node & 3
        ebp = sym - 2
        r14 = tb + ebp * 0x80 + P2 * 0x400
        P2prev = P2
        if ebp >= 0:
            for g in range(ebp, -1, -1):
                r13 = r14 + P2prev * 8
                node = 1
                for j in range(2):
                    bit = ((r1 if j == 0 else r0) >> g) & 1
                    price += ev_bin_p(m78, r13 + node * 2, 16, 5, bit, ev)
                    node = node * 2 + bit
                P2new = node & 3
                if g & 3:
                    r14 -= 0x80
                P2prev = P2new
        return price

    def _enc_raw16_rec1(self, ev, model_off, stride, cur, outbytes, want_price):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = dec.DecoderState._raw16_rec1_ctx(
            self, model_off, stride, cur)
        prev0, prev1 = arr[2], arr[3]
        if stride != 0:
            above0 = ring.read(cur + stride)
            above1 = ring.read(cur + stride + 1)
        else:
            above0, above1 = prev0, prev1
        r0 = zigzag_s8((outbytes[0] - ((prev0 + above0 + 1) >> 1)) & 0xFF)
        r1 = zigzag_s8((outbytes[1] - ((prev1 + above1 + 1) >> 1)) & 0xFF)
        sym = max(r0.bit_length(), r1.bit_length())
        cell = model_off + 0x44068 + prev_bl * 0x400 + bsr * 0x80 + E * 0x20
        price = ev_sym9_p(m78, cell, TGT9_1AA0, 6, sym, ev)
        price += self._enc_raw16_rec1_tree(ev, model_off, bsr, E, sym, r0, r1)
        return price if want_price else 0

    # ---- raw24 rec0 / rec1 ------------------------------------------------
    def _raw24_rec0_pre(self, model_off, stride, cur):
        ring = self.ring
        fc = [ring.read(cur - 3 + i) - ring.read(cur - 6 + i) for i in range(8)]
        fc[3:] = [0, 0, 0, 0, 0]
        if stride != 0:
            rowb = [ring.read(cur + stride - 3 + i) for i in range(8)]
            shb = [ring.read(cur + stride + i) for i in range(8)]
            frB = [rowb[i] - shb[i] for i in range(8)]
            frB[6] = 0
            frB[7] = 0
            qb = [ring.read(cur - 3 + i) for i in range(3)] + \
                 [ring.read(cur + 2 * stride + i) for i in range(3)]
            frA = [rowb[i] - qb[i] for i in range(6)] + [0, 0]
        else:
            frA = [0] * 8
            frB = [0] * 8
        return fc, frA, frB

    def _enc_raw24_rec0(self, ev, model_off, stride, cur, outbytes, want_price):
        m78 = self.m78
        ring = self.ring
        fc, frA, frB = self._raw24_rec0_pre(model_off, stride, cur)
        bases = (model_off, model_off + 0x22030, model_off + 0x44060)
        price = 0
        d1s = d2s = 0
        prev = [ring.read(cur - 3 + i) for i in range(3)]
        for st in range(3):
            if st == 0:
                vec = fc
            elif st == 1:
                vec = fc[:4] + [d1s, 0, 0, 0]
            else:
                vec = fc[:4] + [d1s, d2s, 0, 0]
            total = self._dot_w(m78, vec, bases[st] + 8)
            if stride != 0:
                total += self._dot_w(m78, frA, bases[st] + 0x18)
                total += self._dot_w(m78, frB, bases[st] + 0x28)
            pv = _s32(total + 0x800) >> 12
            cell = (bases[st] + 0x38 + self._gauge(pv) * 0x2200 +
                    self._gauge(fc[st]) * 0x220 + self._gauge(frA[st]) * 0x22)
            delta = (outbytes[st] - prev[st]) & 0xFF
            res = _s8(delta - pv)
            price += self._raw_res16_emit(ev, cell, res, True)
            if res != 0:
                self._upd_w(m78, bases[st] + 8, vec, res)
                if stride != 0:
                    self._upd_w(m78, bases[st] + 0x18, frA, res)
                    self._upd_w(m78, bases[st] + 0x28, frB, res)
            dsv = _s8(delta)
            if st == 0:
                d1s = dsv
            elif st == 1:
                d2s = dsv
        return price if want_price else 0

    def _enc_raw24_rec1(self, ev, model_off, stride, cur, outbytes, want_price):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = dec.DecoderState._raw24_rec1_ctx(
            self, model_off, stride, cur)
        if stride != 0:
            above = [ring.read(cur + stride + i) for i in range(3)]
        else:
            above = [arr[3], arr[4], arr[5]]
        rs = []
        for i in range(3):
            a = (arr[3 + i] + above[i] + 1) >> 1
            rs.append(zigzag_s8((outbytes[i] - a) & 0xFF))
        sym = max(r.bit_length() for r in rs)
        cell = model_off + 0x66098 + prev_bl * 0x800 + bsr * 0x100 + E * 0x20
        price = ev_sym9_p(m78, cell, TGT9_1AA0, 6, sym, ev)
        if sym > 0:
            tb = model_off + 0x6a898 + bsr * 0x2400

            def group_sym(pos):
                return ((rs[0] >> pos) & 1) | (((rs[1] >> pos) & 1) << 1) | \
                       (((rs[2] >> pos) & 1) << 2)
            sg0 = group_sym(sym - 1)
            slot = tb + E * 0x12 + (sym - 1) * 0x90
            price += ev_sym8_p(m78, slot, TGT8_1E40, 8, sg0, ev)
            ORp = sg0
            r14 = tb + sg0 * 0x480 + (sym - 2) * 0x90
            for g in range(sym - 2, -1, -1):
                sg = group_sym(g)
                slot = r14 + ORp * 0x12
                price += ev_sym8_p(m78, slot, TGT8_1E40, 8, sg, ev)
                ORp |= sg
                r14 -= 0x90
        return price if want_price else 0

    # ---- raw32 rec0 / rec1 ------------------------------------------------
    def _raw32_rec0_pre(self, model_off, stride, cur):
        ring = self.ring
        fc = [ring.read(cur - 4 + i) - ring.read(cur - 8 + i) for i in range(8)]
        if stride != 0:
            rowb = [ring.read(cur + stride - 4 + i) for i in range(8)]
            shb = [ring.read(cur + stride + i) for i in range(8)]
            frB = [rowb[i] - shb[i] for i in range(8)]
            qb = [ring.read(cur - 4 + i) for i in range(8)][:4] + \
                 [ring.read(cur + 2 * stride + i) for i in range(8)][:4]
            frA = [rowb[i] - qb[i] for i in range(8)]
        else:
            frA = [0] * 8
            frB = [0] * 8
        return fc, frA, frB

    def _enc_raw32_rec0(self, ev, model_off, stride, cur, outbytes, want_price):
        m78 = self.m78
        ring = self.ring
        fc, frA, frB = self._raw32_rec0_pre(model_off, stride, cur)
        bases = (model_off, model_off + 0x22030,
                 model_off + 0x44060, model_off + 0x66090)
        prev = [ring.read(cur - 4 + i) for i in range(4)]
        price = 0
        ds = [0, 0, 0, 0]
        for st in range(4):
            if st == 0:
                vec = fc[:4]
            elif st == 1:
                vec = fc[:4] + [ds[0]]
            elif st == 2:
                vec = fc[:4] + [ds[0], ds[1]]
            else:
                vec = fc[:4] + [ds[0], ds[1], ds[2], 0]
            total = self._dot_w(m78, vec, bases[st] + 8)
            if stride != 0:
                total += self._dot_w(m78, frA, bases[st] + 0x18)
                total += self._dot_w(m78, frB, bases[st] + 0x28)
            pv = _s32(total + 0x800) >> 12
            cell = (bases[st] + 0x38 + self._gauge(pv) * 0x2200 +
                    self._gauge(fc[st]) * 0x220 + self._gauge(frA[st]) * 0x22)
            delta = (outbytes[st] - prev[st]) & 0xFF
            res = _s8(delta - pv)
            price += self._raw_res16_emit(ev, cell, res, True)
            if res != 0:
                self._upd_w(m78, bases[st] + 8, vec, res)
                if stride != 0:
                    self._upd_w(m78, bases[st] + 0x18, frA, res)
                    self._upd_w(m78, bases[st] + 0x28, frB, res)
            ds[st] = _s8(delta)
        return price if want_price else 0

    def _enc_raw32_rec1(self, ev, model_off, stride, cur, outbytes, want_price):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = dec.DecoderState._raw32_rec1_ctx(
            self, model_off, stride, cur)
        if stride != 0:
            above = [ring.read(cur + stride + i) for i in range(4)]
        else:
            above = [arr[4], arr[5], arr[6], arr[7]]
        rs = []
        for i in range(4):
            a = (arr[4 + i] + above[i] + 1) >> 1
            rs.append(zigzag_s8((outbytes[i] - a) & 0xFF))
        sym = max(r.bit_length() for r in rs)
        cell = model_off + 0x880c8 + prev_bl * 0x1000 + bsr * 0x200 + E * 0x20
        price = ev_sym9_p(m78, cell, TGT9_1AA0, 6, sym, ev)
        if sym > 0:
            tb = model_off + 0x910c8 + bsr * 0x11000

            def group_sym(pos):
                return ((rs[0] >> pos) & 1) | (((rs[1] >> pos) & 1) << 1) | \
                       (((rs[2] >> pos) & 1) << 2) | \
                       (((rs[3] >> pos) & 1) << 3)
            sg0 = group_sym(sym - 1)
            slot = tb + E * 0x22 + (sym - 1) * 0x220
            price += ev_sym16_p(m78, slot, TGT16_1C00, 7, sg0, ev)
            ORp = sg0
            r14 = tb + sg0 * 0x1100 + (sym - 2) * 0x220
            for g in range(sym - 2, -1, -1):
                sg = group_sym(g)
                slot = r14 + ORp * 0x22
                price += ev_sym16_p(m78, slot, TGT16_1C00, 7, sg, ev)
                ORp |= sg
                r14 -= 0x220
        return price if want_price else 0

    def _encode_raw_rec(self, sid, rec, stride, cur, outbytes, ev, want_price):
        model_off = {5: 0, 6: 0x23A38, 7: 0x71EA0, 8: 0xEE738}[sid]
        if sid == 5:
            if rec == 0:
                return self._enc_raw8_rec0(ev, 0, stride, cur, outbytes[0], want_price)
            return self._enc_raw8_rec1(ev, 0, stride, cur, outbytes[0], want_price)
        if sid == 6:
            if rec == 0:
                return self._enc_raw16_rec0(ev, model_off, stride, cur, outbytes, want_price)
            return self._enc_raw16_rec1(ev, model_off, stride, cur, outbytes, want_price)
        if sid == 7:
            if rec == 0:
                return self._enc_raw24_rec0(ev, model_off, stride, cur, outbytes, want_price)
            return self._enc_raw24_rec1(ev, model_off, stride, cur, outbytes, want_price)
        if sid == 8:
            if rec == 0:
                return self._enc_raw32_rec0(ev, model_off, stride, cur, outbytes, want_price)
            return self._enc_raw32_rec1(ev, model_off, stride, cur, outbytes, want_price)
        raise ValueError("bad raw sid %d" % sid)

    def encode_special_raw(self, ev, sid, cur, pos_block, stride, outbytes):
        p = self.params
        X = p['gm'] >> 1
        Y = p['gm'] & 1
        width = SPECIAL_WIDTH[sid]
        cap = {5: 0x100, 6: 0x200, 7: 0x300, 8: 0x400}[sid]
        blkbase = cur - (cur & 0xFFFFFF)
        abs_w = blkbase + pos_block
        if Y:
            last_pos = self.raw_last.get(sid, 0)
            delta = abs_w - last_pos
            if delta < 0:
                delta += self.dict_bytes
            self.raw_last[sid] = abs_w
            if delta >= 2 * width:
                if width == 2:
                    delta &= ~1
                elif width == 4:
                    delta &= ~3
                n = min(delta, cap)
                p_abs = abs_w - n + width
                while p_abs < abs_w:
                    p_ring = blkbase + (p_abs & 0xFFFFFF) if abs_w == cur else p_abs
                    if X < 2:
                        self._raw_cost_rec(sid, X, stride, p_ring)
                    else:
                        sel = (self.predictor_state[2] >> 13) & 7
                        if sel > 1:
                            sel = 1
                        self._raw_cost_rec(sid, sel, stride, p_ring)
                        self._raw_cost_rec(sid, 1 - sel, stride, p_ring)
                    p_abs += width
        if X < 2:
            self._encode_raw_rec(sid, X, stride, cur, outbytes, ev, False)
            return bytes(outbytes)
        cell = self.predictor_state[2]
        sel = (cell >> 13) & 7
        if sel > 1:
            raise ValueError("raw adaptive selector %d" % sel)
        weight = cell & 0x1FFF
        price_sel = self._encode_raw_rec(sid, sel, stride, cur, outbytes, ev, True)
        # mirror decoder _raw_make_cur_buf
        self.ring_write(cur, outbytes)
        price_other = self._raw_cost_rec(sid, 1 - sel, stride, cur)
        if sel == 0:
            slot0, slot1 = price_sel, price_other
        else:
            slot0, slot1 = price_other, price_sel
        cheaper = 1 if slot1 < slot0 else 0
        if cheaper == sel:
            new_weight = weight >> 2
            new_sel = sel
        else:
            minp = slot0 if slot0 < slot1 else slot1
            wt = weight + ((price_sel - minp) >> 1)
            if wt > 0x1FFF:
                wt = 0x1FFF
            new_sel = sel
            new_weight = wt
            if wt >= 0x1F40:
                new_sel = cheaper
                new_weight = wt >> 3
        new_cell = ((new_sel & 7) << 13) + (new_weight & 0x1FFF)
        self.predictor_state[2] = new_cell
        self.m16[0xE5FE4 >> 1] = new_cell
        return bytes(outbytes)

    # ---- DXT state 4: explicit DXT3 alpha nibbles -------------------------
    def _enc_state4(self, ev, cur, stride, outbytes):
        ring = self.ring
        m70 = self.m70
        def u32(off):
            return (ring.read(off) | (ring.read(off + 1) << 8) |
                    (ring.read(off + 2) << 16) | (ring.read(off + 3) << 24))
        X = u32(cur - 16)
        Y = u32(cur - 12)
        if stride != 0:
            Z = u32(cur + stride + 4)
            z16 = (Z >> 16) & 0xF
            z20 = (Z >> 20) & 0xF
            z24 = (Z >> 24) & 0xF
            z28 = (Z >> 28) & 0xF
        else:
            z16 = z20 = z24 = z28 = 0
        x12 = (X >> 12) & 0xF
        x28 = X >> 28
        y12 = (Y >> 12) & 0xF
        y28 = Y >> 28
        n = [0] * 16

        def feats(i):
            if i == 0: return (x12, z16, x12)
            if i == 1: return (n[0], z20, z16)
            if i == 2: return (n[1], z24, z20)
            if i == 3: return (n[2], z28, z24)
            if i == 4: return (x28, n[0], x12)
            if i == 5: return (n[4], n[1], n[0])
            if i == 6: return (n[5], n[2], n[1])
            if i == 7: return (n[6], n[3], n[2])
            if i == 8: return (y12, n[4], x28)
            if i == 9: return (n[8], n[5], n[4])
            if i == 10: return (n[9], n[6], n[5])
            if i == 11: return (n[10], n[7], n[6])
            if i == 12: return (y28, n[8], y12)
            if i == 13: return (n[12], n[9], n[8])
            if i == 14: return (n[13], n[10], n[9])
            return (n[14], n[11], n[10])
        for i in range(16):
            A, B, C = feats(i)
            cell = 0x285C00 + A * 0x2200 + B * 0x220 + C * 0x22
            sym = (outbytes[i >> 1] >> (4 * (i & 1))) & 0xF
            ev_sym16_p(m70, cell, TGT16_1F00, 6, sym, ev)
            n[i] = sym
        return bytes(outbytes)

    # ---- DXT state 2: colour endpoints ------------------------------------
    @staticmethod
    def _rec0_code(out0, sel_max, out1, sel_min):
        c0 = (dec._zz_code(out0 & 0xFF, sel_max & 0xFF, 5) |
              (dec._zz_code((out0 >> 8) & 0xFF, (sel_max >> 8) & 0xFF, 6) << 8) |
              (dec._zz_code((out0 >> 16) & 0xFF, (sel_max >> 16) & 0xFF, 5) << 16))
        c1 = (dec._zz_code(out1 & 0xFF, sel_min & 0xFF, 5) |
              (dec._zz_code((out1 >> 8) & 0xFF, (sel_min >> 8) & 0xFF, 6) << 8) |
              (dec._zz_code((out1 >> 16) & 0xFF, (sel_min >> 16) & 0xFF, 5) << 16))
        return c0, c1

    def _enc_rec0(self, ev, ctx, out0, out1, want_price):
        m70 = self.m70
        A, B, C = dec._rec0_features(ctx)
        base1 = A * 0x80 + B * 0x10 + C * 0x400
        sel_max = ctx['sel_max']
        sel_min = ctx['sel_min']
        code0, code1 = self._rec0_code(out0, sel_max, out1, sel_min)
        D = ((code0 & 0xFF) | ((code0 >> 8) & 0xFF) | ((code0 >> 16) & 0xFF)).bit_length()
        E = ((code1 & 0xFF) | ((code1 >> 8) & 0xFF) | ((code1 >> 16) & 0xFF)).bit_length()
        price = ev_sym7_10e0(m70, base1, D, ev)
        if D != 0:
            base = 0x1C00 + (D - 1) * 0x480
            prev = 0
            for j in range(D):
                bitpos = D - 1 - j
                idx = 4 * ((code0 >> bitpos) & 1) + \
                      2 * ((code0 >> (bitpos + 8)) & 1) + \
                      ((code0 >> (bitpos + 16)) & 1)
                off = base + j * 0x90 + prev * 0x12
                price += ev_sym8_p(m70, off, TGT8_11A0, 6, idx, ev, 'tableA')
                prev = idx
        base2 = base1 + D * 0x2000 + 0x3700
        price += ev_sym7_10e0(m70, base2, E, ev)
        if E != 0:
            base = 0x11700 + (E - 1) * 0x480
            prev = 0
            for j in range(E):
                bitpos = E - 1 - j
                idx = 4 * ((code1 >> bitpos) & 1) + \
                      2 * ((code1 >> (bitpos + 8)) & 1) + \
                      ((code1 >> (bitpos + 16)) & 1)
                off = base + j * 0x90 + prev * 0x12
                price += ev_sym8_p(m70, off, TGT8_11A0, 6, idx, ev, 'tableA')
                prev = idx
        return price

    def _enc_rec1(self, ev, ctx, out0, out1, want_price):
        m70 = self.m70
        A = ((((ctx['sel_max'] + ctx['sel_min']) & 0xFFFFFFFF) >> 17)).bit_length()
        B = (ctx['prev0'] & 0xFF).bit_length()
        blue = out0 & 0xFF
        green = (out0 >> 8) & 0xFF
        red = (out0 >> 16) & 0xFF
        price = ev_sym32_1260(m70, 0x13200 + A * 0x42 + B * 0x210, blue, ev)
        gh = green >> 3
        gl = green & 7
        price += ev_sym8_p(m70, 0x15480 + blue * 0x12, TGT8_11A0, 6, gh, ev, 'tableA')
        price += ev_sym8_p(m70, 0x14280 + blue * 0x12 + gh * 0x240,
                           TGT8_11A0, 6, gl, ev, 'tableA')
        price += ev_sym32_1260(m70, 0x156C0 + blue * 0x1080 + green * 0x42, red, ev)
        blue1 = out1 & 0xFF
        green1 = (out1 >> 8) & 0xFF
        red1 = (out1 >> 16) & 0xFF
        price += ev_sym32_1260(m70, 0x366C0 + (ctx['prev1'] & 0xFF) * 0x42, blue1, ev)
        gh1 = green1 >> 3
        gl1 = green1 & 7
        price += ev_sym8_p(m70, 0x38100 + blue1 * 0x12, TGT8_11A0, 6, gh1, ev, 'tableA')
        price += ev_sym8_p(m70, 0x36F00 + blue1 * 0x12 + gh1 * 0x240,
                           TGT8_11A0, 6, gl1, ev, 'tableA')
        price += ev_sym32_1260(m70, 0x38340 + blue1 * 0x1080 + green1 * 0x42, red1, ev)
        ctx['out0'] = out0
        ctx['out1'] = out1
        return price

    def _enc_rec2(self, ev, ctx, out0, out1, want_price):
        m70 = self.m70
        red_feat0 = (ctx['prev0'] >> 16) & 0xFFFF
        sum_feat = ((ctx['sel_max'] + ctx['sel_min']) & 0xFFFFFFFF) >> 18
        red = (out0 >> 16) & 0xFF
        green = (out0 >> 8) & 0xFF
        blue = out0 & 0xFF
        price = ev_sym32_1260(m70, 0x59340 + sum_feat * 0x42 + red_feat0 * 0x420, red, ev)
        gh = green >> 3
        gl = green & 7
        price += ev_sym8_p(m70, 0x62940 + red * 0x12, TGT8_11A0, 6, gh, ev, 'tableA')
        price += ev_sym8_p(m70, 0x61740 + red * 0x12 + gh * 0x240,
                           TGT8_11A0, 6, gl, ev, 'tableA')
        price += ev_sym32_1260(m70, 0x62B80 + red * 0x1080 + green * 0x42, blue, ev)
        red1 = (out1 >> 16) & 0xFF
        green1 = (out1 >> 8) & 0xFF
        blue1 = out1 & 0xFF
        red_feat1 = (ctx['prev1'] >> 16) & 0xFFFF
        price += ev_sym32_1260(m70, 0x83B80 + red_feat1 * 0x42, red1, ev)
        gh1 = green1 >> 3
        gl1 = green1 & 7
        price += ev_sym8_p(m70, 0x855C0 + red1 * 0x12, TGT8_11A0, 6, gh1, ev, 'tableA')
        price += ev_sym8_p(m70, 0x843C0 + red1 * 0x12 + gh1 * 0x240,
                           TGT8_11A0, 6, gl1, ev, 'tableA')
        price += ev_sym32_1260(m70, 0x85800 + red1 * 0x1080 + green1 * 0x42, blue1, ev)
        ctx['out0'] = out0
        ctx['out1'] = out1
        return price

    def _enc_state2(self, ev, cur, c50, outbytes):
        ring = self.ring
        m70 = self.m70
        def u16(idx):
            return ring.read(idx) | (ring.read(idx + 1) << 8)
        def u32(idx):
            return (ring.read(idx) | (ring.read(idx + 1) << 8) |
                    (ring.read(idx + 2) << 16) | (ring.read(idx + 3) << 24))
        prev = cur - self.ctx_mask - 1
        pw0 = u16(prev)
        pw1 = u16(prev + 2)
        pidx = u32(prev + 4)
        prev0 = dec._expand565(pw0)
        prev1 = dec._expand565(pw1)
        ctx = {'prev0': prev0, 'prev1': prev1,
               'row0': prev0, 'row1': prev1,
               'sel_max': prev0, 'sel_min': prev1,
               'out0': 0, 'out1': 0}
        if c50 != 0:
            row = cur + c50
            rw0 = u16(row)
            rw1 = u16(row + 2)
            ridx = u32(row + 4)
            row0 = dec._expand565(rw0)
            row1 = dec._expand565(rw1)
            ctx['row0'] = row0
            ctx['row1'] = row1
            prevcand = [prev0, prev1, 0, 0]
            if prev0 > prev1:
                prevcand[2] = dec._interp_pack(prev0 * 2 + prev1)
                prevcand[3] = dec._interp_pack(prev0 + prev1 * 2)
            else:
                prevcand[2] = ((prev0 + prev1) >> 1) & 0x1F3F1F
                prevcand[3] = 0
            rowcand = [row0, row1, 0, 0]
            if row0 > row1:
                rowcand[2] = dec._interp_pack(row0 * 2 + row1)
                rowcand[3] = dec._interp_pack(row0 + row1 * 2)
            else:
                rowcand[2] = ((row0 + row1) >> 1) & 0x1F3F1F
                rowcand[3] = 0
            vals = [prevcand[(pidx >> sh) & 3] for sh in (6, 14, 22, 30)]
            A = vals[0]
            B = vals[1]
            ka = A & 0xFFFF
            kb = B & 0xFFFF
            max_full = A
            min_full = A
            max_key = ka
            min_key = ka
            if kb > ka:
                max_full = B
                max_key = kb
            if kb < ka:
                min_full = B
                min_key = kb
            for c in vals[2:]:
                k = c & 0xFFFF
                if k > max_key:
                    max_full = c
                    max_key = k
                if k < min_key:
                    min_full = c
                    min_key = k
            rvals = [rowcand[(ridx >> sh) & 3] for sh in (24, 26, 28, 30)]
            for c in rvals:
                k = c & 0xFFFF
                if k > max_key:
                    max_full = c
                    max_key = k
                if k < min_key:
                    min_full = c
                    min_key = k
            ctx['sel_max'] = max_full
            ctx['sel_min'] = min_full
        w0 = outbytes[0] | (outbytes[1] << 8)
        w1 = outbytes[2] | (outbytes[3] << 8)
        out0 = dec._expand565(w0)
        out1 = dec._expand565(w1)
        ctx['out0'] = out0
        ctx['out1'] = out1
        decs = (self._enc_rec0, self._enc_rec1, self._enc_rec2)
        cost_fns = (dec._rec0_cost, dec._rec1_cost, dec._rec2_cost)
        dmx = self.params['dmX']
        if dmx < 3:
            decs[dmx](ev, ctx, out0, out1, False)
        else:
            v = self.predictor_state[0] & 0xFFFF
            sel = (v >> 13) & 3
            weight = v & 0x1FFF
            if sel > 2:
                sel = 2
            costs = [0, 0, 0]
            costs[sel] = decs[sel](ev, ctx, out0, out1, True)
            for i in range(3):
                if i != sel:
                    costs[i] = cost_fns[i](ctx, m70)
            if costs[1] < costs[0]:
                min01 = costs[1]
                best01 = 1
            else:
                min01 = costs[0]
                best01 = 0
            if costs[2] < min01:
                minall = costs[2]
                best = 2
            else:
                minall = min01
                best = best01
            if best == sel:
                wnew = weight >> 2
                nsel = sel
            else:
                diff = ((costs[sel] - minall) & 0xFFFFFFFF) >> 1
                wv = (weight + diff) & 0xFFFFFFFF
                if wv >= 0x1FFF:
                    wv = 0x1FFF
                if wv >= 0xDAC:
                    nsel = best
                    wnew = wv >> 3
                else:
                    nsel = sel
                    wnew = wv
            self.predictor_state[0] = ((nsel << 13) + wnew) & 0xFFFF
        return bytes(outbytes)

    # ---- DXT state 0: DXT5 alpha endpoints --------------------------------
    def _enc_state0_rec(self, ev, rec, DS, outbytes, want_price):
        buf = self.b70.buf
        m70 = self.m70
        A, B, C, D, E, F, c50 = DS
        u0, u1 = outbytes[0], outbytes[1]
        price = 0
        if rec == 0:
            feat = ((abs(A - B) + abs(C - D)) >> 1) & 0xFF
            h1 = feat.bit_length()
            h2 = (abs(E - F) & 0xFF).bit_length()
            cell = 0xB8C00 + h1 * 0x120 + h2 * 0x20
            yA = zigzag_s8((u0 - E) & 0xFF)
            yB = zigzag_s8((u1 - F) & 0xFF)
            sym = (yA | yB).bit_length()
            price += ev_sym9_p(m70, cell, TGT9_1AA0, 6, sym, ev, 'alpha')
            if sym != 0:
                tbase = 0xB9620 + h2 * 0x800 + (sym - 1) * 0x100
                node = 0
                for lev in range(sym):
                    bitpos = sym - 1 - lev
                    bitA = (yA >> bitpos) & 1
                    bitB = (yB >> bitpos) & 1
                    po = tbase + lev * 0x20 + node * 8
                    price += ev_bin_p(m70, po, 14, 4, bitA, ev, 'alpha', 1)
                    price += ev_bin_p(m70, po + 2 + 2 * bitA, 14, 4,
                                      bitB, ev, 'alpha', 1)
                    node = bitB + 2 * bitA
            return price
        if rec == 1:
            S = abs(C - D) + abs(A - B)
            base = (S >> 7) * 0x22 + ((E + F) >> 3) * 0x88
            m = (u0 - u1) & 0xFF
            if m == 0 or m <= 127:
                v = m
                b = 0
            else:
                v = m - 256
                b = 1
            comb2 = v if v >= 0 else -v
            comb = (u0 - ((v >> 1) + (v & 1))) & 0xFF
            symA = comb >> 4
            symB = comb & 0xF
            price += ev_sym16_p(m70, base + 0xDFE20, TGT16_1C00, 7, symA, ev, 'alpha')
            price += ev_sym16_p(m70, base + symA * 0x2200 + 0xBDE20,
                                TGT16_1C00, 7, symB, ev, 'alpha')
            bl = (S >> 2).bit_length()
            boff = 0xE2020 + bl * 4 + (2 if C <= D else 0)
            price += ev_bin_p(m70, boff, 15, 6, b, ev, 'alpha', 2)
            symD = comb2 >> 4
            symE = comb2 & 0xF
            price += ev_sym16_p(m70, 0x126040 + comb * 0x44 + b * 0x22,
                                TGT16_1C00, 7, symD, ev, 'alpha')
            price += ev_sym16_p(m70, 0xE2040 + comb * 0x44 + symD * 0x4400 + b * 0x22,
                                TGT16_1C00, 7, symE, ev, 'alpha')
            return price
        if rec == 2:
            absCD = abs(C - D)
            bl1 = absCD.bit_length()
            flag = 1 if C <= D else 0
            m_low = (u0 - u1) & 0xFF
            if m_low == 0 or m_low <= 127:
                v = m_low
                b = 0
            else:
                v = m_low - 256
                b = 1
            comb = v if v >= 0 else -v
            baseB = (u0 - ((v >> 1) + (v & 1))) & 0xFF
            sym1 = comb >> 4
            sym2 = comb & 0xF
            sym3 = baseB >> 4
            sym4 = baseB & 0xF
            boff = 0x12A440 + bl1 * 4 + flag * 2
            price += ev_bin_p(m70, boff, 15, 6, b, ev, 'alpha', 2)
            h = ((A + B) >> 2).bit_length()
            base0 = bl1 * 0x220 + b * 0x22 + h * 0x44
            price += ev_sym16_p(m70, 0x14C480 + base0, TGT16_1C00, 7, sym1, ev, 'alpha')
            price += ev_sym16_p(m70, 0x12A480 + base0 + sym1 * 0x2200,
                                TGT16_1C00, 7, sym2, ev, 'alpha')
            cap = min(sym1.bit_length(), 7)
            base1 = ((E + F) >> 5) * 0x110 + cap * 0x22
            price += ev_sym16_p(m70, 0x15F680 + base1, TGT16_1C00, 7, sym3, ev, 'alpha')
            price += ev_sym16_p(m70, 0x14E680 + base1 + sym3 * 0x1100,
                                TGT16_1C00, 7, sym4, ev, 'alpha')
            return price
        if rec == 3:
            sym1 = u0 >> 4
            sym2 = u0 & 0xF
            sym3 = u1 >> 4
            sym4 = u1 & 0xF
            capF = min(F.bit_length(), 7)
            baseE = (E >> 2) * 0x110
            price += ev_sym16_p(m70, 0x1A4780 + baseE + capF * 0x22,
                                TGT16_1C00, 7, sym1, ev, 'alpha')
            price += ev_sym16_p(m70, 0x160780 + baseE + sym1 * 0x4400 + capF * 0x22,
                                TGT16_1C00, 7, sym2, ev, 'alpha')
            B1 = u0
            capB1 = min(B1.bit_length(), 7)
            baseF = (F >> 2) * 0x110
            price += ev_sym16_p(m70, 0x1ECB80 + baseF + capB1 * 0x22,
                                TGT16_1C00, 7, sym3, ev, 'alpha')
            price += ev_sym16_p(m70, 0x1A8B80 + baseF + sym3 * 0x4400 + capB1 * 0x22,
                                TGT16_1C00, 7, sym4, ev, 'alpha')
            return price
        raise ValueError("bad alpha record")

    def _enc_state0(self, ev, cur, c50, outbytes):
        ring = self.ring
        C = ring.read(cur - 16)
        D = ring.read(cur - 15)
        D1 = (ring.read(cur - 13) << 8) | (ring.read(cur - 12) << 16)
        D2 = (ring.read(cur - 10) << 8) | (ring.read(cur - 9) << 16)
        candC = dec._pal8(C, D)
        if c50 != 0:
            A = ring.read(cur + c50)
            B = ring.read(cur + c50 + 1)
            D3 = (ring.read(cur + c50 + 6) << 8) | (ring.read(cur + c50 + 7) << 16)
            candR = dec._pal8(A, B)
            vals = (
                candC[(D2 >> 21) & 7], candC[(D1 >> 9) & 7],
                candC[(D1 >> 21) & 7], candC[(D2 >> 9) & 7],
                candR[(D3 >> 12) & 7], candR[(D3 >> 15) & 7],
                candR[(D3 >> 18) & 7], candR[(D3 >> 21) & 7],
            )
            E = max(vals)
            F = min(vals)
        else:
            A = C
            B = D
            E = C
            F = D
        DS = (A, B, C, D, E, F, c50)
        dmY = self.params['dmY']
        if dmY < 4:
            self._enc_state0_rec(ev, dmY, DS, outbytes, False)
            return bytes(outbytes)
        v = self.predictor_state[1] & 0xFFFF
        sel = (v >> 13) & 3
        weight = v & 0x1FFF
        costs = [0, 0, 0, 0]
        costs[sel] = self._enc_state0_rec(ev, sel, DS, outbytes, True)
        for i in range(4):
            if i != sel:
                costs[i] = dec.DecoderState._state0_cost(self, i, DS,
                                                         outbytes[0], outbytes[1])
        best = 0
        bestc = costs[0]
        for i in range(1, 4):
            if costs[i] < bestc:
                bestc = costs[i]
                best = i
        if best == sel:
            nsel = sel
            wnew = weight >> 2
        else:
            diff = ((costs[sel] - bestc) & 0xFFFFFFFF) >> 1
            wv = (weight + diff) & 0xFFFFFFFF
            if wv > 0x1FFF:
                wv = 0x1FFF
            if wv >= 0xFA0:
                nsel = best
                wnew = wv >> 3
            else:
                nsel = sel
                wnew = wv
        self.predictor_state[1] = ((nsel << 13) + wnew) & 0xFFFF
        return bytes(outbytes)

    # ---- DXT state 1: DXT5 alpha index bits -------------------------------
    def _enc_state1(self, ev, cur, c50, outbytes):
        ring = self.ring
        m70 = self.m70
        a = ring.read(cur - 2)
        b = ring.read(cur - 1)
        c0 = ring.read(cur - 18)
        d0 = ring.read(cur - 17)
        D1 = (ring.read(cur - 15) << 8) | (ring.read(cur - 14) << 16)
        D2 = (ring.read(cur - 12) << 8) | (ring.read(cur - 11) << 16)
        curpal = dec._pal8(a, b)
        perm = dec._perm_ab(a, b)
        diff = a - b
        if diff < 0:
            diff = -diff
        if diff == 0:
            bucket = 0
        else:
            bl = diff.bit_length()
            bucket = bl if bl < 5 else bl - 1
        base = 0x1F0F80 + bucket * 0x12990
        pc = dec._pal8(c0, d0)
        val0 = pc[(D1 >> 9) & 7]
        val1 = pc[(D1 >> 21) & 7]
        val2 = pc[(D2 >> 9) & 7]
        val3 = pc[(D2 >> 21) & 7]
        if c50 != 0:
            rc = dec._pal8(ring.read(cur + c50 - 2), ring.read(cur + c50 - 1))
            D3 = (ring.read(cur + c50 + 4) << 8) | (ring.read(cur + c50 + 5) << 16)
            r0 = rc[(D3 >> 12) & 7]
            r1 = rc[(D3 >> 15) & 7]
            r2 = rc[(D3 >> 18) & 7]
            r3 = rc[(D3 >> 21) & 7]
        else:
            r0 = r1 = r2 = r3 = 0
        buf = self.b70.buf
        word = int.from_bytes(bytes(outbytes), 'little')
        syms = [0] * 17
        for i in range(1, 17):
            syms[i] = (word >> (3 * (i - 1))) & 7
        s = [0] * 17
        c = [0] * 17
        q = [0] * 17

        def emit(idx, addr):
            sym = syms[idx]
            ev_sym8_p(m70, addr, TGT8_11A0, 6, sym, ev)
            s[idx] = sym
            c[idx] = sym + 1
            return sym, sym + 1

        def decR(idx, row, target):
            j = dec._nearest8(curpal, target)
            addr = base + 0x12000 + row * 0x90 + j * 0x12
            return emit(idx, addr)

        def decP(idx, plane, ix):
            addr = base + plane * 0x2400 + ix * 0x12
            return emit(idx, addr)

        decR(1, 0, r0)
        decR(2, c[1], dec._refl(r0, r1, curpal[s[1]]))
        decR(3, c[2], dec._refl(r1, r2, curpal[s[2]]))
        decR(4, c[3], dec._refl(r2, r3, curpal[s[3]]))
        decR(5, c[1] + 8, dec._refl(val0, val1, curpal[s[1]]))
        for i in range(1, 6):
            q[i] = perm[s[i]]
        decP(6, dec._refl(q[1], q[2], q[5]),
             (s[1] << 6) | (s[2] << 3) | s[5])
        q[6] = perm[s[6]]
        decP(7, dec._refl(q[2], q[3], q[6]),
             (s[2] << 6) | (s[3] << 3) | s[6])
        q[7] = perm[s[7]]
        decP(8, dec._refl(q[3], q[4], q[7]),
             (s[3] << 6) | (s[4] << 3) | s[7])
        q[8] = perm[s[8]]
        decR(9, c[5] + 8, dec._refl(val1, val2, curpal[s[5]]))
        q[9] = perm[s[9]]
        decP(10, dec._refl(q[5], q[6], q[9]),
             (s[5] << 6) | (s[6] << 3) | s[9])
        q[10] = perm[s[10]]
        decP(11, dec._refl(q[6], q[7], q[10]),
             (s[6] << 6) | (s[7] << 3) | s[10])
        q[11] = perm[s[11]]
        decP(12, dec._refl(q[7], q[8], q[11]),
             (s[7] << 6) | (s[8] << 3) | s[11])
        q[12] = perm[s[12]]
        decR(13, c[9] + 8, dec._refl(val2, val3, curpal[s[9]]))
        q[13] = perm[s[13]]
        decP(14, dec._refl(q[9], q[10], q[13]),
             (s[9] << 6) | (s[10] << 3) | s[13])
        q[14] = perm[s[14]]
        decP(15, dec._refl(q[10], q[11], q[14]),
             (s[10] << 6) | (s[11] << 3) | s[14])
        q[15] = perm[s[15]]
        decP(16, dec._refl(q[11], q[12], q[15]),
             (s[11] << 6) | (s[12] << 3) | s[15])
        return bytes(outbytes)

    def _enc_state3(self, ev, cur, c50, outbytes):
        """State 3: DXT1/3/5 colour index block (0x140031740/0x1400319f0)."""
        word = int.from_bytes(bytes(outbytes), 'little')
        syms = [(word >> (2 * i)) & 3 for i in range(16)]
        sym_i = [0]
        ring = self.ring
        m70 = self.m70

        def dec4(off):
            s_ = syms[sym_i[0]]
            sym_i[0] += 1
            ev_sym4_2d40(m70, off, s_, ev)
            return s_, 0, 0

        def u8(idx):
            return ring.read(idx)
        def u16(idx):
            return u8(idx) | (u8(idx + 1) << 8)
        def u32(idx):
            return (u8(idx) | (u8(idx + 1) << 8) |
                    (u8(idx + 2) << 16) | (u8(idx + 3) << 24))

        w0 = u16(cur - 4)
        w1 = u16(cur - 2)
        diff, local_c4, order = dec._colors_fe0(w0, w1)
        local_50 = [(order >> (8 * i)) & 0xFF for i in range(4)]
        uVar32 = diff.bit_length()
        cond = (w1 <= w0 and w0 != w1)
        lVar1 = 0xA6800 + (0x1240 if cond else 0) + uVar32 * 0x2480

        prev = cur - self.ctx_mask - 5
        prev_w0 = u16(prev)
        prev_w1 = u16(prev + 2)
        prev_idx = u32(prev + 4)
        local_4c = dec._colors_f90(prev_w0, prev_w1)
        uVar32 = prev_idx
        local_88 = local_4c[(uVar32 >> 6) & 3]
        local_68 = local_4c[(uVar32 >> 14) & 3]
        local_90 = local_4c[(uVar32 >> 22) & 3]
        local_98 = local_4c[uVar32 >> 30]

        if c50 != 0:
            row8 = cur - 4 + c50
            rw0 = u16(row8)
            rw1 = u16(row8 + 2)
            row_idx = u32(row8 + 4)
            local_c8 = dec._colors_f90(rw0, rw1)
            bVar2 = (row_idx >> 24) & 0xFF
            uVar18 = local_c8[bVar2 & 3]
            uVar32 = local_c8[(bVar2 >> 2) & 3]
            local_78 = local_c8[(bVar2 >> 4) & 3]
            local_a0 = local_c8[bVar2 >> 6]
        else:
            uVar18 = 0
            uVar32 = 0
            local_78 = 0
            local_a0 = 0

        # ---- decode 1 ----
        uVar36 = uVar18
        if uVar18 < local_88:
            uVar36 = local_88
        uVar23 = uVar18
        if local_88 < uVar18:
            uVar23 = local_88
        uVar33 = uVar23
        if uVar18 < uVar36:
            uVar33 = local_88
            if uVar18 <= uVar23:
                uVar33 = uVar36
        uVar28 = dec._nearest4(local_c4, uVar33)
        lVar29 = uVar28 * 0x10 + lVar1
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        local_b8 = sym + 1
        uVar28 = sym
        uVar33 = local_c4[uVar28]
        local_80 = local_50[uVar28]

        # ---- decode 2 ----
        uVar23 = uVar32
        if uVar32 < uVar33:
            uVar23 = uVar33
        uVar22 = uVar32
        if uVar33 < uVar32:
            uVar22 = uVar33
        uVar31 = uVar22
        if uVar18 < uVar23:
            uVar31 = uVar23
            if uVar22 < uVar18:
                uVar31 = (uVar33 + uVar32 - uVar18) & 0xFF
        uVar31 &= 0xFF
        uVar28 = dec._nearest4(local_c4, uVar31)
        lVar29 = local_b8 * 0x40 + lVar1 + uVar28 * 0x10
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        uVar18 = sym + 1
        local_b0 = uVar18
        uVar28 = sym
        bVar2 = local_c4[uVar28]
        bVar3 = local_50[uVar28]
        uVar28 = bVar3

        # ---- decode 3 ----
        uVar23 = local_78
        if local_78 < bVar2:
            uVar23 = bVar2
        uVar22 = local_78
        if bVar2 < local_78:
            uVar22 = bVar2
        bVar21 = uVar22
        if uVar32 < uVar23:
            bVar21 = uVar23
            if uVar22 < uVar32:
                bVar21 = (bVar2 + local_78 - uVar32) & 0xFF
        uVar17 = dec._nearest4(local_c4, bVar21 & 0xFF)
        lVar29 = uVar18 * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        uVar32 = sym + 1
        local_a8 = uVar32
        uVar27 = sym

        # ---- decode 4 ----
        bVar2 = local_c4[uVar27]
        uVar23 = bVar2
        uVar36 = local_a0
        if local_a0 < bVar2:
            uVar36 = uVar23
        uVar22 = local_a0
        if bVar2 < local_a0:
            uVar22 = uVar23
        bVar2 = local_50[uVar27]
        uVar27 = bVar2
        uVar31 = uVar22
        if local_78 < uVar36:
            uVar31 = uVar36
            if uVar22 < local_78:
                uVar31 = (uVar23 + local_a0 - local_78) & 0xFF
        uVar17 = dec._nearest4(local_c4, uVar31 & 0xFF)
        lVar29 = uVar32 * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        local_a0 = sym + 1
        uVar36 = sym

        # ---- decode 5 ----
        uVar18 = uVar33
        if uVar33 < local_68:
            uVar18 = local_68
        uVar23 = uVar33
        if local_68 < uVar33:
            uVar23 = local_68
        uVar22 = uVar23
        if local_88 < uVar18:
            uVar22 = uVar18
            if uVar23 < local_88:
                uVar22 = (uVar33 + local_68 - local_88) & 0xFF
        uVar17 = dec._nearest4(local_c4, uVar22 & 0xFF)
        lVar29 = (local_b8 + 4) * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        local_88 = sym + 1
        uVar26 = sym

        # ---- decode 6 model selection ----
        bVar21 = local_50[uVar26]
        uVar33 = bVar3
        uVar23 = bVar21
        uVar18 = uVar33
        if uVar33 < bVar21:
            uVar18 = uVar23
        bVar4 = local_c4[uVar26]
        uVar22 = uVar33
        if bVar21 < uVar33:
            uVar28 = uVar23
        uVar33 = bVar21
        if local_80 < uVar18:
            uVar31 = uVar28
            uVar28 = uVar18
            if uVar31 < local_80:
                uVar28 = (uVar22 - local_80 + uVar33) & 0xFFFFFFFF
        off = ((local_b8 * 0x10 + local_b0 * 4 - 0x15 + local_88) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        local_78 = sym + 1
        uVar18 = sym

        # ---- decode 7 model selection ----
        bVar21 = local_50[uVar18]
        uVar24 = bVar2
        uVar30 = bVar2
        uVar18 = bVar21
        uVar31 = uVar24
        if uVar24 < bVar21:
            uVar31 = uVar18
        if bVar21 < uVar24:
            uVar27 = uVar18
        uVar24 = bVar21
        if uVar22 < uVar31:
            uVar25 = uVar27
            uVar27 = uVar31
            if uVar25 < bVar3:
                uVar27 = (uVar30 - uVar22 + uVar24) & 0xFFFFFFFF
        off = ((local_b0 * 0x10 + local_a8 * 4 - 0x15 + local_78) * 0x10 +
               lVar1 + uVar27 * 0x400)
        sym, _lo, _hi = dec4(off)
        local_70 = sym + 1
        uVar22 = sym

        # ---- decode 8 model selection ----
        bVar3 = local_50[uVar22]
        bVar21 = local_50[uVar36]
        uVar22 = bVar3
        uVar36 = bVar3
        bVar5 = bVar3
        if bVar3 < bVar21:
            bVar5 = bVar21
        uVar31 = uVar36
        if bVar21 < bVar3:
            uVar31 = bVar21
        uVar28 = uVar31
        if uVar30 < bVar5:
            uVar28 = bVar5 & 0xFFFFFFFF
            if uVar31 < bVar2:
                uVar28 = (bVar21 - uVar30 + uVar22) & 0xFFFFFFFF
        off = ((local_a8 * 0x10 + local_a0 * 4 - 0x15 + local_70) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        local_80 = sym + 1
        local_60 = sym

        # ---- decode 9 model selection ----
        uVar30 = bVar4
        uVar31 = uVar30
        if uVar30 < local_90:
            uVar31 = local_90
        uVar25 = bVar4
        if local_90 < uVar30:
            uVar25 = local_90
        uVar30 = uVar25
        if local_68 < uVar31:
            uVar30 = uVar31
            if uVar25 < local_68:
                uVar30 = (bVar4 + local_90 - local_68) & 0xFF
        uVar17 = dec._nearest4(local_c4, uVar30 & 0xFF)
        lVar29 = (local_88 + 4) * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        uVar31 = sym + 1
        uVar28 = sym

        # ---- decode 10 model selection ----
        bVar2 = local_50[uVar28]
        uVar25 = bVar2
        uVar30 = uVar18
        if uVar24 < bVar2:
            uVar30 = uVar25
        bVar3 = local_c4[uVar28]
        if bVar2 < uVar24:
            uVar18 = uVar25
        uVar28 = uVar18
        if uVar33 < uVar30:
            uVar28 = uVar30
            if uVar18 <= uVar23 and uVar33 != uVar18:
                uVar28 = (uVar24 - uVar23 + uVar25) & 0xFFFFFFFF
        off = ((local_88 * 0x10 + local_78 * 4 - 0x15 + uVar31) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        uVar18 = sym + 1
        uVar23 = sym

        # ---- decode 11 model selection ----
        bVar2 = local_50[uVar23]
        uVar23 = bVar2
        uVar33 = uVar22
        if uVar22 < bVar2:
            uVar33 = uVar23
        uVar30 = uVar36
        if bVar2 < uVar22:
            uVar30 = uVar23
        uVar28 = uVar30
        uVar22 = bVar2
        if uVar24 < uVar33:
            uVar28 = uVar33
            if uVar30 < uVar24:
                uVar28 = (uVar36 - uVar24 + uVar22) & 0xFFFFFFFF
        off = ((local_78 * 0x10 + local_70 * 4 - 0x15 + uVar18) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        uVar33 = sym + 1
        local_68 = sym

        # ---- decode 12 model selection ----
        bVar2 = local_50[local_68]
        uVar24 = bVar2
        bVar21 = local_50[local_60]
        uVar20 = bVar21
        uVar30 = bVar2
        if uVar24 < bVar21:
            uVar30 = uVar20
        if bVar21 < uVar24:
            uVar24 = uVar20
        uVar28 = uVar24
        if uVar36 < uVar30:
            uVar28 = uVar30
            if uVar24 < uVar36:
                uVar28 = (uVar20 - uVar36 + bVar2) & 0xFFFFFFFF
        off = ((local_70 * 0x10 + local_80 * 4 - 0x15 + uVar33) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        uVar36 = sym + 1
        local_60 = uVar36
        local_58 = sym

        # ---- decode 13 model selection ----
        uVar24 = bVar3
        uVar36 = uVar24
        if uVar24 < local_98:
            uVar36 = local_98
        uVar30 = bVar3
        if local_98 < uVar24:
            uVar30 = local_98
        uVar24 = uVar30
        if local_90 < uVar36:
            uVar24 = uVar36
            if uVar30 < local_90:
                uVar24 = (bVar3 + local_98 - local_90) & 0xFF
        local_98 = bVar2
        local_90 = uVar25
        uVar17 = dec._nearest4(local_c4, uVar24 & 0xFF)
        lVar29 = (uVar31 + 4) * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = dec4(lVar29 + 0x1000)
        uVar36 = sym + 1
        uVar30 = sym
        bVar2 = local_50[uVar30]
        uVar30 = bVar2
        uVar24 = uVar23
        if uVar22 < bVar2:
            uVar24 = uVar30
        if bVar2 < uVar22:
            uVar23 = uVar30
        uVar28 = uVar23
        if local_90 < uVar24:
            uVar28 = uVar24
            if uVar23 < local_90:
                uVar28 = (uVar22 - local_90 + uVar30) & 0xFFFFFFFF
        off = ((uVar31 * 0x10 + uVar18 * 4 - 0x15 + uVar36) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        uVar23 = sym + 1
        uVar24 = sym

        # ---- decode 14->15 model selection (pseudocode line 1405) ----
        bVar2 = local_50[uVar24]
        uVar30 = bVar2
        uVar24 = local_98
        if local_98 < bVar2:
            uVar24 = uVar30
        uVar25 = local_98
        if bVar2 < local_98:
            uVar25 = uVar30
        uVar28 = uVar25
        if uVar22 < uVar24:
            uVar28 = uVar24
            if uVar25 < uVar22:
                uVar28 = (local_98 - uVar22 + uVar30) & 0xFFFFFFFF
        off = ((uVar18 * 0x10 + uVar33 * 4 - 0x15 + uVar23) * 0x10 +
               lVar1 + uVar28 * 0x400)
        sym, _lo, _hi = dec4(off)
        uVar22 = sym + 1
        uVar24 = sym

        # ---- final symbol (FUN_140033060) ----
        bVar2 = local_50[local_58]
        uVar28 = bVar2
        bVar3 = local_50[uVar24]
        uVar24 = bVar3
        uVar32 = bVar2
        if bVar2 < bVar3:
            uVar32 = uVar24
        if bVar3 < bVar2:
            uVar28 = uVar24
        if local_98 < uVar32:
            uVar30 = uVar28
            uVar28 = uVar32
            if uVar30 < local_98:
                uVar28 = (bVar2 - local_98 + uVar24) & 0xFFFFFFFF
        local_98 = uVar36
        off = (lVar1 + (local_68 * 0x10 + (local_60 & 0xffffffff) * 4 - 5 + uVar22) * 0x10 +
               uVar28 * 0x400)
        iVar19, _lo, _hi = dec4(off)

        def ror2(x):
            x &= 0xFFFFFFFF
            return ((x >> 2) | (x * 0x40000000)) & 0xFFFFFFFF
        local_b0 = ((ror2(local_b8 - 1) - 1) + local_b0) & 0xFFFFFFFF
        local_a8 = ((ror2(local_b0) - 1) + local_a8) & 0xFFFFFFFF
        local_a0 = ((ror2(local_a8) - 1) + local_a0) & 0xFFFFFFFF
        local_88 = ((ror2(local_a0) - 1) + local_88) & 0xFFFFFFFF
        local_78 = ((ror2(local_88) - 1) + local_78) & 0xFFFFFFFF
        local_70 = ((ror2(local_78) - 1) + local_70) & 0xFFFFFFFF
        local_80 = ((ror2(local_70) - 1) + local_80) & 0xFFFFFFFF
        uVar31 = ((ror2(local_80) - 1) + uVar31) & 0xFFFFFFFF
        uVar18 = ((ror2(uVar31) - 1) + uVar18) & 0xFFFFFFFF
        uVar33 = ((ror2(uVar18) - 1) + uVar33) & 0xFFFFFFFF
        uVar32 = ((ror2(uVar33) - 1) + local_60) & 0xFFFFFFFF
        local_98 = ((ror2(uVar32) - 1) + local_98) & 0xFFFFFFFF
        uVar23 = ((ror2(local_98) - 1) + uVar23) & 0xFFFFFFFF
        uVar22 = ((ror2(uVar23) - 1) + uVar22) & 0xFFFFFFFF
        uVar32 = (ror2(uVar22) + iVar19) & 0xFFFFFFFF
        out = ror2(uVar32)
        if out != word:
            raise ValueError("state3 packing mismatch %08x != %08x" % (out, word))
        if sym_i[0] != 16:
            raise ValueError("state3 consumed %d symbols" % sym_i[0])
        return bytes(outbytes)

    def encode_special(self, ev, sid, cur, pos_block, stride, outbytes):
        if sid >= 5:
            return self.encode_special_raw(ev, sid, cur, pos_block, stride, outbytes)
        if sid == 0:
            return self._enc_state0(ev, cur, stride, outbytes)
        if sid == 1:
            return self._enc_state1(ev, cur, stride, outbytes)
        if sid == 2:
            return self._enc_state2(ev, cur, stride, outbytes)
        if sid == 3:
            return self._enc_state3(ev, cur, stride, outbytes)
        if sid == 4:
            return self._enc_state4(ev, cur, stride, outbytes)
        raise NotImplementedError("special state %d" % sid)

    # -- chunk loop for generic LZ types (0, 12..15) ------------------------
    def encode_chunk_lz(self, ev, sdata, matcher, typ):
        total = len(sdata)
        cur = self.ppos % self.dict_bytes
        if typ < 0x25:
            self.ctx_mask = dec.CHUNK_MASK_5A98[typ]
        block_idx = self.ppos >> 24
        if block_idx >= self.block_count:
            block_idx = 0
        pos_start = self.ppos & 0xFFFFFF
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
            ctx, sid = self.chunk_ctx(typ, rel)
            st = lit_state
            slot_off = ctx * 0x40 + st * 4
            rep0s = self.ring_get(cur - hist[0] - 1)
            tok = matcher.choose(rel, cur) if matcher is not None else None
            if tok is None:
                enc.ev_bin(self.m16, slot_off, 14, 5, 0, ev)
                if sid in (0, 1, 2, 3, 4, 5, 6, 7, 8):
                    enc.ev_bin(self.m16, slot_off + 2, 14, 5, 0, ev)
                byte = sdata[rel]
                self.code_literal(ev, ctx, byte, st, last, rep0s)
                self.ring_write(cur, bytes([byte]))
                cur = (cur + 1) % self.dict_bytes
                last = byte
                lit_state = dec.A260[st]
                rel += 1
                lits += 1
            else:
                kind, length, arg = tok
                enc.ev_bin(self.m16, slot_off, 14, 5, 1, ev)
                if kind == 'new':
                    dm1 = arg
                    newst = self.emit_new_match(ev, ctx, length, dm1, st, last, rep0s)
                    dist = dm1 + 1
                else:
                    idx = arg
                    dm1 = hist[idx]
                    dist = dm1 + 1
                    newst = self.emit_rep_match(ev, ctx, length, idx, st, last, rep0s)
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

    # -- chunk loop for special-model types (1..7) -------------------------
    def encode_chunk_special(self, ev, sdata, matcher, typ):
        total = len(sdata)
        if typ < 0x25:
            self.ctx_mask = dec.CHUNK_MASK_5A98[typ]
        ppos_start = self.ppos
        cur = ppos_start % self.dict_bytes
        lit_state = self.lit_state
        hist = self.hist
        block_idx = ppos_start >> 24
        if block_idx >= self.block_count:
            block_idx = 0
        pos_start = ppos_start & 0xFFFFFF
        if pos_start == 0:
            last = self.ring_get((block_idx * 0x1000000 + 0xFFFFFF) % self.dict_bytes)
        else:
            last = self.ring_get((cur - 1) % self.dict_bytes)
        rel = 0
        lits = 0
        matches = 0
        specials = 0
        # aux width stride: decoder c50 = -(aux*unit)
        unit = typ if 1 <= typ <= 4 else ((2, 4, 4)[typ - 5] if 5 <= typ <= 7 else 1)
        aux = self.chunk_aux if hasattr(self, 'chunk_aux') else 0
        stride = -(aux * unit)
        while rel < total:
            ctx, sid = self.chunk_ctx(typ, rel)
            st = lit_state
            slot_off = ctx * 0x40 + st * 4
            rep0s = self.ring_get(cur - hist[0] - 1)
            width = SPECIAL_WIDTH.get(sid, 0) if sid <= 8 else 0
            tok = matcher.choose(rel, cur) if matcher is not None else None
            # Greedy token guard (mirrors original parser's price preference):
            #  - DXT endpoint/alpha-endpoint states (0,2,4) are cheap predictors:
            #    only accept a long match replacing many blocks.
            #  - DXT index states (1,3) accept matches covering the token.
            #  - raw pixel states 5..8 accept matches only if clearly longer than
            #    one pixel model token (raw8 width1: len>=2).
            if getattr(self, 'match_min', None) is not None:
                min_len = self.match_min
            elif sid in (0, 2, 4):
                min_len = max(8, width * 4)
            elif sid in (1, 3):
                min_len = width
            elif 5 <= sid <= 8:
                min_len = 2 if width <= 1 else 8 * width
            else:
                min_len = 2
            if tok is not None and tok[1] < min_len:
                tok = None
            # Block/pixel phase alignment: for detection chunks require a match
            # to land on a phase whose row entry is a special model state (so
            # the next token can continue the tiled DXT/pixel stream without
            # falling into literal sentinel phases).  A longer match candidate
            # can be truncated to the largest encodable aligned length.
            if tok is not None and typ in (1, 2, 3, 4, 5, 6, 7):
                kind, length, arg = tok
                row_off = typ * 16

                def valid_len(l):
                    if kind == 'new':
                        if l == 2:
                            return arg < 64
                        if l <= 4:
                            return enc.dist_slot_for(arg) <= 15
                        return l <= 4196
                    else:
                        if l == 2:
                            return arg <= 3
                        return 3 <= l <= 4201
                chosen = None
                for l in range(min(length, 4201), min_len - 1, -1):
                    end_phase = (rel + l) & self.ctx_mask
                    ec = dec.ROWS_5B40[row_off + end_phase]
                    if dec.STATE_LOOKUP_5AC0[ec] <= 8 and valid_len(l):
                        chosen = l
                        break
                if chosen is None:
                    tok = None
                else:
                    tok = (kind, chosen, arg)
            if tok is not None:
                kind, length, arg = tok
                enc.ev_bin(self.m16, slot_off, 14, 5, 1, ev)
                if kind == 'new':
                    dm1 = arg
                    newst = self.emit_new_match(ev, ctx, length, dm1, st, last, rep0s)
                    dist = dm1 + 1
                else:
                    idx = arg
                    dm1 = hist[idx]
                    dist = dm1 + 1
                    newst = self.emit_rep_match(ev, ctx, length, idx, st, last, rep0s)
                data = sdata[rel:rel + length]
                self.ring_write(cur, data)
                cur = (cur + length) % self.dict_bytes
                last = data[-1]
                lit_state = newst
                rel += length
                matches += 1
                continue
            if width and rel + width <= total:
                # special model outcome: bit0=0, bit1=1
                enc.ev_bin(self.m16, slot_off, 14, 5, 0, ev)
                enc.ev_bin(self.m16, slot_off + 2, 14, 5, 1, ev)
                outbytes = bytes(sdata[rel:rel + width])
                block_pos = ((ppos_start & 0xFFFFFF) + rel) & 0xFFFFFF
                self.encode_special(ev, sid, cur, block_pos, stride, outbytes)
                self.ring_write(cur, outbytes)
                cur = (cur + width) % self.dict_bytes
                rel += width
                last = outbytes[-1]
                lit_state = dec.A2A0[st]
                specials += 1
            else:
                # literal token (with second outcome bit 0 when sid 0..8)
                enc.ev_bin(self.m16, slot_off, 14, 5, 0, ev)
                if sid != 99 and sid <= 8:
                    enc.ev_bin(self.m16, slot_off + 2, 14, 5, 0, ev)
                byte = sdata[rel]
                self.code_literal(ev, ctx, byte, st, last, rep0s)
                self.ring_write(cur, bytes([byte]))
                cur = (cur + 1) % self.dict_bytes
                rel += 1
                last = byte
                lit_state = dec.A260[st]
                lits += 1
        self.lit_state = lit_state
        self.ppos = cur
        self.abs_pos += total
        return lits, matches, specials


# ============================================================================
# 4. Stream driver and CLI
# ============================================================================

DEFAULT_PARAMS = dict(enc.DEFAULT_PARAMS)


def encode_stream(data, params=None, typ=0, aux=0, no_lz=False,
                  raw_fallback=True, max_chain=64, chunk_size=None,
                  match_min=None):
    p = dict(DEFAULT_PARAMS)
    if params:
        p.update(params)
    p['blockbyte'] = enc.choose_blockbyte(len(data))
    if p.get('dict') is None:
        p['dict'] = max(1, min(127, (len(data) + 0xFFFFFF) // 0x1000000)) \
            if len(data) > 0 else 1
    st = EncStateModels(p)
    st.chunk_aux = aux
    st.match_min = match_min
    hdr = enc.HeaderEncoder()
    record = bytearray()
    stats = {'chunks': 0, 'raw_chunks': 0, 'lits': 0, 'matches': 0,
             'specials': 0, 'events': 0, 'type': typ, 'aux': aux,
             'max_chain': max_chain}
    n = len(data)
    if n > 0:
        if chunk_size is None or chunk_size <= 0 or chunk_size >= n:
            chunk_size = n
        matcher = enc.Matcher(data, st.hist, st.dict_bytes,
                              max_chain=max_chain, no_lz=no_lz)
        off = 0
        while off < n:
            clen = min(chunk_size, n - off)
            chunk = data[off:off + clen]
            matcher.chunk_start = off
            matcher.chunk_end = off + clen
            snap = st.snapshot()
            ev = enc.EvVec()
            if typ in (1, 2, 3, 4, 5, 6, 7):
                lits, matches, specials = st.encode_chunk_special(
                    ev, chunk, matcher, typ)
            else:
                lits, matches = st.encode_chunk_lz(ev, chunk, matcher, typ)
                specials = 0
            payload = ev.flush()
            stats['events'] += len(ev)
            if raw_fallback and len(payload) >= clen:
                # roll back model/state changes; raw chunk still writes ring
                st.restore_models(snap)
                st.ring_write(snap['ppos'] % st.dict_bytes, chunk)
                st.ppos = (snap['ppos'] + clen) % st.dict_bytes
                st.abs_pos = snap['abs_pos'] + clen
                hdr.encode_chunk(0x3F, clen)
                record.extend(chunk)
                stats['raw_chunks'] += 1
                stats['chunks'] += 1
            else:
                if typ in (1, 2, 3, 4, 5, 6, 7):
                    hdr.encode_chunk(typ, clen, len(payload), aux)
                else:
                    hdr.encode_chunk(typ, clen, len(payload), 0)
                record.extend(payload)
                stats['lits'] += lits
                stats['matches'] += matches
                stats['specials'] += specials
                stats['chunks'] += 1
            off += clen
    hdr.encode_chunk(0x3F, 0)
    H = hdr.finish()
    out = bytearray()
    out.extend(enc.pack_settings(p))
    rec_units = (len(record) + 0xFFFF) // 0x10000 if len(record) > 0 else 0
    out.extend(struct.pack('<HI', rec_units & 0xFFFF, len(H)))
    out.extend(H)
    if len(record) > 0:
        out.extend(struct.pack('<I', len(record)))
        out.extend(record)
    out.extend(struct.pack('<I', 0))
    stats['out_bytes'] = len(out)
    return bytes(out), stats


def main(argv):
    args = argv[1:]
    in_path = out_path = None
    typ = 0
    aux = 0
    quiet = False
    params = dict(DEFAULT_PARAMS)
    opts = {'no_lz': False, 'raw_fallback': True, 'max_chain': 64,
            'chunk_size': None, 'dict': None, 'match_min': None}
    i = 0
    while i < len(args):
        a = args[i]
        if a in ('--type', '--force-type'):
            i += 1; typ = int(args[i])
        elif a == '--aux':
            i += 1; aux = int(args[i])
        elif a == '--gm':
            i += 1; params['gm'] = int(args[i])
        elif a == '--dmX':
            i += 1; params['dmX'] = int(args[i])
        elif a == '--dmY':
            i += 1; params['dmY'] = int(args[i])
        elif a == '--cm':
            i += 1; params['cm'] = int(args[i])
        elif a == '--no-lz':
            opts['no_lz'] = True
        elif a == '--no-raw-fallback':
            opts['raw_fallback'] = False
        elif a == '--max-chain':
            i += 1; opts['max_chain'] = int(args[i])
        elif a == '--dict':
            i += 1; opts['dict'] = int(args[i])
        elif a == '--chunk-size':
            i += 1; opts['chunk_size'] = int(args[i])
        elif a == '--match-min':
            i += 1; opts['match_min'] = int(args[i])
        elif a == '--quiet':
            quiet = True
        elif a in ('-h', '--help'):
            sys.stderr.write(__doc__)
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
        sys.stderr.write("usage: %s <input> <output.lolz> [options]\n" % argv[0])
        return 2
    try:
        with open(in_path, 'rb') as f:
            data = f.read()
        params['dict'] = opts['dict']
        out, stats = encode_stream(
            data, params=params, typ=typ, aux=aux, no_lz=opts['no_lz'],
            raw_fallback=opts['raw_fallback'], max_chain=opts['max_chain'],
            chunk_size=opts['chunk_size'], match_min=opts['match_min'])
        with open(out_path, 'wb') as f:
            f.write(out)
        if not quiet:
            ratio = (len(out) / len(data)) if data else 0.0
            sys.stderr.write(
                "lolz_refenc_models: %d -> %d bytes (%.4f), type=%d aux=%d "
                "cm=%d chunks=%d raw=%d lits=%d matches=%d specials=%d "
                "events=%d\n" % (
                    len(data), len(out), ratio, typ, aux, params['cm'],
                    stats['chunks'], stats['raw_chunks'], stats['lits'],
                    stats['matches'], stats['specials'], stats['events']))
    except (OSError, ValueError, IndexError, struct.error) as e:
        sys.stderr.write("encode error: %s\n" % e)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
