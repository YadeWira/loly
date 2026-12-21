#!/usr/bin/env python3
"""
loly - improved reference encoder prototype: cost-based parser + matchfinder (WP22).

Derived from tools/ref/lolz_refenc.py (kept untouched).  Adds:
  * exact pre-update token price estimation from the live encoder models
    (literal, new classes 1/2/3, rep classes 4..10/12..15, cm=0/cm=1), using
    the same static PRICE_TABLE and threshold formulas as the decoder;
  * a receding-horizon dynamic-programming parser modelled on the original
    packer's optimal parser geometry (-tt paths, -oh hard window, -os soft
    window, -fba/-fbb long-match shortcut) plus greedy and lazy modes;
  * an enhanced hash-chain matchfinder (configurable chain depth / hash bits,
    candidate list with multiple lengths/distances, 2-byte head for class-1
    matches, rep-slot search with optional deduplication);
  * the emitted token stream is coded with the exact model-update and event
    order of lolz_refenc.EncState, so output decodes byte-exact.

Usage:
    python3 -I lolz_refenc_opt.py <input> <output.lolz> [options]

Options:
    --parser MODE        greedy | lazy | optimal | auto (default auto =
                         encode greedy+optimal and keep the smaller stream;
                         skips optimal when greedy chunks all raw-fell back)
    --parser-paths N     node arrivals kept per position (-tt, default 4)
    --oh N               hard lookahead exponent 8..14 (default 12; window=1<<N)
    --os N               soft slice exponent 0..oh (default 8; slice=1<<N)
    --max-chain N        matchfinder hash-chain depth (default 128)
    --hash-bits N        0 = exact 24-bit 3-byte dict (default); N>0 = fixed
                         2^N bucket table with multiplicative hash
    --fba N              long-match threshold (default 256; max(0,4096))
    --fbb N              > fba enables big-match jump shortcut (default 0)
    --long-skip N        >=N byte matches jump straight over intermediate
                         DP positions (0=off; default = max(fba,fbb)=256)
    --rep-slots M        all | distinct (default all; distinct dedupes same dm1)
    --match-lens M       long | short (default long: relax max length only;
                         short also relaxes 2..9/truncated lengths)
    --cm 0|1             context mixing off/on (default 1)
    --bm/--bc/--bll/--blr/--blo N  literal/match context shift options
                         (settings header fields; defaults 4/4/8/4/8)
    --no-lz              literal-only coding (no match tokens)
    --no-raw-fallback    never emit type-0x3f raw chunks
    --dict F             dictionary field (default auto)
    --chunk-size N       max bytes per chunk (default whole input)
    --quiet              suppress the one-line statistics on stderr
"""
import sys, os, struct, bisect, time
from array import array

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
import lolz_refdec as dec
import lolz_refenc as enc

PRICE_TABLE = dec.PRICE_TABLE
INF = 1 << 60
LEN_STARTS = enc._LEN_STARTS
LEN_CODE_TABLE = dec.LEN_CODE_TABLE
DIST_CODE_TABLE = dec.DIST_CODE_TABLE
A697 = dec.A697
A260 = dec.A260
A270 = dec.A270
A280 = dec.A280
REP_SLOTS = enc.Matcher.REP_SLOTS  # (0,1,2,3,17,18,4..16,19,20,21)


# ============================================================================
# 1. Matchfinder with candidate lists (multiple lengths / distances)
# ============================================================================

class MatchFinder:
    """Hash-chain matchfinder over the whole input buffer.

    For a position it produces a list of new-match candidates (length, dm1),
    lengths strictly increasing as the chain is walked from most recent to
    oldest (mirrors the original MatchList: candidate appended whenever a
    farther match strictly improves the length).  A 2-byte head supplies a
    length-2 class-1 candidate (distance <= 64).  Rep candidates are handled
    by the parser against the live/simulated 22-word history.
    """
    def __init__(self, data, dict_bytes, max_chain=128, hash_bits=0):
        self.data = data
        self.n = len(data)
        self.dict_bytes = dict_bytes
        self.max_chain = max_chain
        self.hash_bits = hash_bits
        self.prev3 = array('i', [-1]) * self.n
        self.head2 = array('i', [-1]) * 0x10000
        if hash_bits:
            self.hsize = 1 << hash_bits
            self.hmask = self.hsize - 1
            self.head3 = array('i', [-1]) * self.hsize
        else:
            self.hsize = 0
            self.hmask = 0
            self.head3 = {}
        self.inserted = 0

    def insert_until(self, limit):
        data = self.data
        n = self.n
        prev3 = self.prev3
        head3 = self.head3
        head2 = self.head2
        hb = self.hash_bits
        hmask = self.hmask
        i = self.inserted
        limit = min(limit, n)
        end2 = min(limit, n - 1)
        if hb:
            while i < end2:
                d0 = data[i]
                d1 = data[i + 1]
                head2[(d0 << 8) | d1] = i
                if i + 2 < n:
                    key = (d0 << 16) | (d1 << 8) | data[i + 2]
                    h = ((key * 2654435761) >> 32) & hmask
                    prev3[i] = head3[h]
                    head3[h] = i
                i += 1
        else:
            while i < end2:
                d0 = data[i]
                d1 = data[i + 1]
                head2[(d0 << 8) | d1] = i
                if i + 2 < n:
                    key = (d0 << 16) | (d1 << 8) | data[i + 2]
                    prev3[i] = head3.get(key, -1)
                    head3[key] = i
                i += 1
        if i < limit and i < n:
            if i + 1 < n:
                head2[(data[i] << 8) | data[i + 1]] = i
            i += 1
        self.inserted = i

    def _hget3(self, key):
        if self.hash_bits:
            h = ((key * 2654435761) >> 32) & self.hmask
            return self.head3[h]
        return self.head3.get(key, -1)

    def lcp(self, pos, src, maxlen, start=0):
        data = self.data
        l = start
        while l + 64 <= maxlen:
            if data[pos + l:pos + l + 64] != data[src + l:src + l + 64]:
                break
            l += 64
        while l < maxlen and data[pos + l] == data[src + l]:
            l += 1
        return l

    def new_candidates(self, pos, maxlen_cap):
        """Candidate list [(len, dm1), ...] with strictly increasing lengths."""
        res = []
        if maxlen_cap < 2:
            return res
        data = self.data
        n = self.n
        win = min(pos, self.dict_bytes)
        self.insert_until(pos)
        # 2-byte class-1 candidate (dm1 < 64)
        if pos + 2 <= n:
            k2 = (data[pos] << 8) | data[pos + 1]
            cand2 = self.head2[k2]
            if cand2 >= 0:
                dist = pos - cand2
                if 1 <= dist <= 64 and dist <= win:
                    res.append((2, dist - 1))
        # 3+ byte candidates via hash chain
        if maxlen_cap < 3 or pos + 3 > n:
            return res
        d0 = data[pos]
        d1 = data[pos + 1]
        d2 = data[pos + 2]
        key = (d0 << 16) | (d1 << 8) | d2
        cand = self._hget3(key)
        steps = 0
        max_chain = self.max_chain
        prev3 = self.prev3
        hb = self.hash_bits
        bestlen = 2 if res else 0
        while cand >= 0 and steps < max_chain:
            steps += 1
            dist = pos - cand
            if dist > win:
                break
            if hb:
                # fixed hash table may contain collisions: verify prefix
                if (data[cand] != d0 or data[cand + 1] != d1 or
                        data[cand + 2] != d2):
                    cand = prev3[cand]
                    continue
            # a candidate must beat bestlen to matter; cheap prune byte
            if bestlen and data[pos + bestlen] != data[cand + bestlen]:
                cand = prev3[cand]
                continue
            l = self.lcp(pos, cand, maxlen_cap, 3)
            if l > bestlen:
                dm1 = dist - 1
                if l >= 5 or dm1 < 524320:
                    res.append((l, dm1))
                    bestlen = l
                    if l >= maxlen_cap:
                        break
            cand = prev3[cand]
        return res

# ============================================================================
# 2. Exact pre-update token price model
# ============================================================================

class PriceModel:
    """Computes token prices from the live model buffers (no updates)."""
    def __init__(self, st):
        self.st = st
        self.cm = st.cm
        self.m16 = st.m16
        self.m58 = st.m58
        self.sh_bm = st.sh_bm
        self.sh_bc = st.sh_bc
        self.sh_bll = st.sh_bll
        self.sh_blo = st.sh_blo
        self.sh_blr = st.sh_blr

    def bin_price(self, mv, off, bits, bit):
        idx = off >> 1
        p = mv[idx]
        if bit == 0:
            freq = p
        else:
            freq = (1 << bits) - p
        if freq <= 0:
            return 65535
        ti = freq >> (bits - 13)
        if ti < 1:
            ti = 1
        elif ti > 8191:
            ti = 8191
        return PRICE_TABLE[ti]

    def _width_price(self, width):
        ti = (width & 0xFFFF) >> 2
        if ti > 8191:
            ti = 8191
        return PRICE_TABLE[ti]

    def sym16_price(self, mv, off, sym):
        wi = off >> 1
        lo = mv[wi + sym]
        hi = mv[wi + sym + 1]
        return self._width_price((hi - lo) & 0xFFFF)

    def sym8_price(self, mv, off, sym):
        wi = off >> 1
        lo = mv[wi + sym]
        hi = mv[wi + sym + 1]
        return self._width_price((hi - lo) & 0xFFFF)

    def code_sym16_price(self, mv, aoff, boff, woff, sym):
        if not self.cm:
            return self.sym16_price(mv, aoff, sym)
        aw = aoff >> 1
        bw = boff >> 1
        w = mv[woff >> 1]
        wneg = (-w) & 0xFFFF
        a = mv[aw + sym]
        b = mv[bw + sym]
        lo = ((((w * a) >> 16) & 0xFFFF) +
              (((wneg * b) >> 16) & 0xFFFF)) & 0xFFFF
        if sym == 15:
            hi = 0x8000
        else:
            a = mv[aw + sym + 1]
            b = mv[bw + sym + 1]
            hi = ((((w * a) >> 16) & 0xFFFF) +
                  (((wneg * b) >> 16) & 0xFFFF)) & 0xFFFF
        ti = ((hi - lo) & 0xFFFF) >> 2
        if ti > 8191:
            ti = 8191
        return PRICE_TABLE[ti]

    def length_price(self, off4, off5, length):
        m16 = self.m16
        if length < 0:
            return INF
        if length < 8:
            return self.sym16_price(m16, off4, length)
        if length > enc.LEN_MAX:
            return INF
        s2 = bisect.bisect_right(LEN_STARTS, length) - 1
        if s2 < 0:
            s2 = 0
        base, bits = LEN_CODE_TABLE[s2]
        off = length - base
        s1 = 8 + (off & 7)
        low = (off - s1) >> 3
        p = self.sym16_price(m16, off4, s1) + self.sym16_price(m16, off5, s2)
        if bits > 3:
            if low < 0 or low >= (1 << (bits - 3)):
                return INF
            p += (bits - 3) << 12
        return p

    def dist_tail_price(self, base_off, slot, dm1):
        m16 = self.m16
        base_val, bitlen = DIST_CODE_TABLE[slot]
        off = dm1 - base_val
        if off < 0 or off >= (1 << bitlen):
            return INF
        low5 = off & 31
        extra = 0
        p = 0
        if bitlen >= 6:
            if bitlen >= 10:
                sh = bitlen - 4
                extra = off >> sh
                raw = (off - (extra << sh)) >> 5
            else:
                extra = off >> 5
                raw = 0
            if extra < 0 or extra > 15:
                return INF
            p += self.sym16_price(m16, base_off + 0x4A4 + slot * 0x22, extra)
            if bitlen >= 10:
                p += (bitlen - 9) << 12
        s3 = low5 >> 1
        bit = low5 & 1
        p += self.sym16_price(m16,
                              base_off + 0x8E4 + extra * 0x440 + slot * 0x22,
                              s3)
        p += self.bin_price(m16,
                            base_off + 0x4CE4 + extra * 0x40 + slot * 2,
                            14, bit)
        return p

    def literal_price(self, st_i, last, rep0s, byte):
        m16 = self.m16
        m58 = self.m58
        p = self.bin_price(m16, st_i * 4, 14, 0)
        hi = byte >> 4
        lo = byte & 0xF
        a_off = (rep0s >> self.sh_blr) * 0x22
        b_off = 0x26C80 + (last >> self.sh_blo) * 0x22
        w_off = 0xC1E80 + (last >> self.sh_bc) * 0x920 + st_i * 2
        p += self.code_sym16_price(m58, a_off, b_off, w_off, hi)
        lowctx = hi if hi != (rep0s >> 4) else (0x10 + (rep0s & 0xF))
        a2_off = 0xE6680 + lowctx * 0x22
        b2_off = 0xF9CC0 + (last >> self.sh_bll) * 0x22
        w2_off = 0x194EC0 + (last >> self.sh_bc) * 0x920 + st_i * 2
        p += self.code_sym16_price(m58, a2_off, b2_off, w2_off, lo)
        return p

    def match_class_price(self, st_i, last, rep0s, rep0_dist, k):
        m16 = self.m16
        a_off = 0x1240 + st_i * 0x22
        b_off = (0xAD60 + (rep0s >> self.sh_bm) * 0x440 +
                 rep0_dist.bit_length() * 0x22)
        w_off = 0x1BD60 + (last >> self.sh_bc) * 0x20 + st_i * 2
        return self.code_sym16_price(m16, a_off, b_off, w_off, k)

    def new_match_price(self, st_i, last, rep0s, rep0_dist, length, dm1):
        m16 = self.m16
        p = self.bin_price(m16, st_i * 4, 14, 1)
        if length == 2:
            if dm1 < 0 or dm1 >= 64:
                return INF
            p += self.match_class_price(st_i, last, rep0s, rep0_dist, 1)
            s1 = dm1 >> 3
            s2 = dm1 & 7
            p += self.sym8_price(m16, 0x1C560, s1)
            p += self.sym8_price(m16,
                                 0x1CA82 + (0x90 if st_i > 9 else 0) + s1 * 0x12,
                                 s2)
            return p
        if dm1 < 0:
            return INF
        slot = enc.dist_slot_for(dm1)
        bl = rep0_dist.bit_length()
        if length in (3, 4):
            if slot > 15:
                return INF
            p += self.match_class_price(st_i, last, rep0s, rep0_dist, 2)
            base = 0x225C2
            p += self.code_sym16_price(
                m16, base, base + 0x44 + bl * 0x22,
                base + 0x484 + st_i * 2, slot)
            p += self.dist_tail_price(base, slot, dm1)
            g = (dm1.bit_length() & ~3) if dm1 else 0
            p += self.bin_price(m16, 0x21CA2 + (2 if st_i == 0 else 0) + g,
                                14, length - 3)
            return p
        if length > 4196:
            return INF
        p += self.match_class_price(st_i, last, rep0s, rep0_dist, 3)
        base = 0x313E6
        if slot < 15:
            p += self.code_sym16_price(
                m16, base, base + 0x44 + bl * 0x22,
                base + 0x484 + st_i * 2, slot)
        else:
            p += self.code_sym16_price(
                m16, base, base + 0x44 + bl * 0x22,
                base + 0x484 + st_i * 2, 15)
            p += self.sym16_price(m16, base + 0x22, slot - 15)
        p += self.dist_tail_price(base, slot, dm1)
        g = dm1.bit_length() if dm1 else 0
        q = (g >> 2) * 0x44
        off4 = 0x276A6 + (0x22 if st_i == 0 else 0) + q
        off5 = 0x311C6 + (g >> 2) * 0x22
        p += self.length_price(off4, off5, length - 5)
        return p

    def rep_match_price(self, st_i, last, rep0s, rep0_dist, length, idx, dm1):
        m16 = self.m16
        p = self.bin_price(m16, st_i * 4, 14, 1)
        if length == 2:
            if idx > 3:
                return INF
            p += self.match_class_price(st_i, last, rep0s, rep0_dist, 12 + idx)
            return p
        if idx <= 3:
            k = 4 + idx
        elif idx == 17:
            k = 8
        elif idx == 18:
            k = 9
        elif idx in (4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 19, 20, 21):
            k = 10
        else:
            return INF
        if length < 3 or length > 4201:
            return INF
        p += self.match_class_price(st_i, last, rep0s, rep0_dist, k)
        flag = 1 if idx != 0 else 0
        if k == 10:
            sel = A697.index(idx)
            p += self.sym16_price(m16, 0x364CA + st_i * 0x22, sel)
        loff = 0x3FFEA + st_i * 0x24 + flag * 0x12
        if length <= 9:
            p += self.sym8_price(m16, loff, length - 3)
        else:
            p += self.sym8_price(m16, loff, 7)
            p += self.length_price(0x4A42A + st_i * 0x22 + flag * 0x220,
                                   0xE562A + flag * 0x22, length - 10)
        return p


# ============================================================================
# 3. Greedy / lazy / optimal parser
# ============================================================================

def rep_hist_update(hist, idx, dm1):
    """Return new 22-word history after a rep match (mirrors decoder MTF)."""
    if idx == 0:
        return hist
    if idx < 17:
        h = list(hist)
        h[1:idx + 1] = hist[0:idx]
        h[0] = dm1
        return tuple(h)
    h = list(hist)
    h[1:17] = hist[0:16]
    if idx < 21:
        h[idx:21] = hist[idx + 1:22]
    h[0] = dm1
    h[21] = 7  # max(ctx_mask, 7); type-0 ctx_mask == 0
    return tuple(h)


class Node:
    __slots__ = ('price', 'kind', 'length', 'arg', 'pred', 'st', 'hist', 'seq')

    def __init__(self, price, kind, length, arg, pred, st, hist, seq):
        self.price = price
        self.kind = kind
        self.length = length
        self.arg = arg
        self.pred = pred
        self.st = st
        self.hist = hist
        self.seq = seq


class Parser:
    """Token selector: greedy, price-lazy, or receding-horizon DP."""
    def __init__(self, data, mf, dict_bytes, mode='optimal', paths=4,
                 oh=12, os_exp=8, fba=256, fbb=0, rep_mode='all',
                 match_lens='long', no_lz=False, long_skip=None):
        self.data = data
        self.n = len(data)
        self.mf = mf
        self.dict_bytes = dict_bytes
        self.mode = mode
        self.paths = paths
        self.oh = oh
        self.os_exp = os_exp
        self.fba = fba
        self.fbb = fbb
        self.rep_mode = rep_mode
        self.match_lens = match_lens
        if long_skip is None:
            long_skip = fbb if fbb > fba else fba
        self.long_skip = long_skip
        self.no_lz = no_lz
        self.stats = {'slices': 0, 'nodes': 0, 'relax': 0}

    # -- single-token greedy/lazy --------------------------------------------
    def _best_greedy(self, state, pos, chunk_end):
        if self.no_lz:
            return None
        data = self.data
        remaining = chunk_end - pos
        if remaining < 2:
            return None
        hist = state.hist
        dict_bytes = self.dict_bytes
        best = None  # (len, kindprio, tie, kind, arg)
        # rep slots
        max_rep = min(4201, remaining)
        for idx in REP_SLOTS:
            dm1 = hist[idx]
            dist = dm1 + 1
            if dist < 1 or dist > pos or dist > dict_bytes:
                continue
            src = pos - dist
            minl = 2 if idx <= 3 else 3
            if max_rep < minl:
                continue
            if data[pos] != data[src] or data[pos + 1] != data[src + 1]:
                continue
            if minl == 3 and data[pos + 2] != data[src + 2]:
                continue
            l = self.mf.lcp(pos, src, max_rep)
            if l < minl:
                continue
            prio = (l, 1, -idx)
            if best is None or prio > best[0]:
                best = (prio, 'rep', l, idx)
        # new matches
        max_new = min(4196, remaining)
        if max_new >= 2:
            for (l, dm1) in self.mf.new_candidates(pos, max_new):
                prio = (l, 0, -dm1)
                if best is None or prio > best[0]:
                    best = (prio, 'new', l, dm1)
        if best is None:
            return None
        _, kind, length, arg = best
        return (kind, length, arg)

    def choose(self, state, rel, chunk_end):
        if self.mode == 'greedy':
            pos = state.abs_pos + rel
            return self._best_greedy(state, pos, chunk_end)
        if self.mode == 'lazy':
            pos = state.abs_pos + rel
            cur = self._best_greedy(state, pos, chunk_end)
            if cur is not None and pos + 1 < chunk_end:
                nxt = self._best_greedy(state, pos + 1, chunk_end)
                if nxt is not None and nxt[1] > cur[1]:
                    return None
            return cur
        raise ValueError("choose() only for greedy/lazy")

    # -- optimal slice -------------------------------------------------------
    def plan(self, state, rel, chunk_end):
        data = self.data
        n = self.n
        mf = self.mf
        pm = PriceModel(state)
        base_abs = state.abs_pos + rel
        remaining = chunk_end - base_abs
        if remaining <= 0:
            return []
        hard = min(remaining, 1 << self.oh)
        soft = min(hard, 1 << self.os_exp)
        rows = [None] * (hard + 1)
        start = Node(0, -1, 0, 0, None, state.lit_state, tuple(state.hist), 0)
        rows[0] = [start]
        horizon = soft
        seq = 1
        paths = self.paths
        rep_mode = self.rep_mode
        match_lens = self.match_lens
        dict_bytes = self.dict_bytes
        long_skip = self.long_skip
        lit_cache = {}
        new_cache = {}
        rep_cache = {}
        A260_ = A260
        A270_ = A270
        A280_ = A280
        self.stats['slices'] += 1

        def do_relax(dest, price, kind, length, arg, src_node, new_st,
                     new_hist):
            nonlocal horizon, seq
            rowd = rows[dest]
            if rowd is None:
                rowd = []
                rows[dest] = rowd
            if len(rowd) >= paths and price >= rowd[-1].price:
                return False
            node = Node(price, kind, length, arg, src_node, new_st,
                        new_hist, seq)
            seq += 1
            i = len(rowd)
            while i > 0 and rowd[i - 1].price > price:
                i -= 1
            rowd.insert(i, node)
            if len(rowd) > paths:
                rowd.pop()
            if dest > horizon:
                horizon = dest
            self.stats['nodes'] += 1
            return True

        p = 0
        while p < horizon:
            row = rows[p]
            if not row:
                p += 1
                continue
            pos = base_abs + p
            last = data[pos - 1] if pos > 0 else 0
            byte = data[pos]
            rem_window = hard - p
            max_new_cap = 4196 if rem_window > 4196 else rem_window
            cands = mf.new_candidates(pos, max_new_cap)
            rep_cap = 4201 if rem_window > 4201 else rem_window
            row_d0 = data[pos]
            row_d1 = data[pos + 1] if pos + 1 < n else -1
            row_d2 = data[pos + 2] if pos + 2 < n else -1
            rep_lcp_cache = {}
            jump_to = -1
            for node in row:
                if node.price >= INF:
                    continue
                st_i = node.st
                hist = node.hist
                h0 = hist[0]
                ridx = pos - h0 - 1
                rep0s = data[ridx] if 0 <= ridx < n else 0
                # literal
                lk = (st_i, last, rep0s, byte)
                lc = lit_cache.get(lk)
                if lc is None:
                    lc = pm.literal_price(st_i, last, rep0s, byte)
                    lit_cache[lk] = lc
                dest = p + 1
                do_relax(dest, node.price + lc, 0, 1, byte, node,
                         A260_[st_i], hist)
                if self.no_lz:
                    continue
                # new matches
                for (L, dm1) in cands:
                    if L == 2:
                        if dm1 >= 64:
                            continue
                    elif L > 4196:
                        continue
                    nk = (st_i, last, rep0s, h0, L, dm1)
                    nc = new_cache.get(nk)
                    if nc is None:
                        nc = pm.new_match_price(st_i, last, rep0s, h0, L, dm1)
                        new_cache[nk] = nc
                    if nc >= INF:
                        continue
                    dest = p + L
                    hist_new = hist[:17] + (dm1,) + hist[17:21]
                    did = do_relax(dest, node.price + nc, 1, L, dm1, node,
                                   A270_[st_i], hist_new)
                    if did and long_skip > 0 and L >= long_skip and dest > p + 1:
                        jump_to = dest
                        break
                if jump_to > 0:
                    # emulate original big-match jump: skip intermediate rows
                    break
                # rep matches
                seen = set() if rep_mode == 'distinct' else None
                for idx in REP_SLOTS:
                    dm1 = hist[idx]
                    if seen is not None:
                        if dm1 in seen:
                            continue
                        seen.add(dm1)
                    dist = dm1 + 1
                    if dist < 1 or dist > pos or dist > dict_bytes:
                        continue
                    src = pos - dist
                    minl = 2 if idx <= 3 else 3
                    if rep_cap < minl:
                        continue
                    if row_d0 != data[src] or row_d1 != data[src + 1]:
                        continue
                    if minl == 3 and row_d2 != data[src + 2]:
                        continue
                    l = rep_lcp_cache.get(dm1)
                    if l is None:
                        l = mf.lcp(pos, src, rep_cap, minl)
                        rep_lcp_cache[dm1] = l
                    if l < minl:
                        continue
                    rk = (st_i, last, rep0s, h0, l, idx, dm1)
                    rc = rep_cache.get(rk)
                    if rc is None:
                        rc = pm.rep_match_price(st_i, last, rep0s, h0, l,
                                                idx, dm1)
                        rep_cache[rk] = rc
                    if rc >= INF:
                        continue
                    dest = p + l
                    hist_new = rep_hist_update(hist, idx, dm1)
                    did = do_relax(dest, node.price + rc, 2, l, idx, node,
                                   A280_[st_i], hist_new)
                    if did and long_skip > 0 and l >= long_skip and dest > p + 1:
                        jump_to = dest
                        break
                    if match_lens == 'short' and l > 2:
                        lo = minl
                        for ll in range(lo, min(l, 10)):
                            rk2 = (st_i, last, rep0s, h0, ll, idx, dm1)
                            rc2 = rep_cache.get(rk2)
                            if rc2 is None:
                                rc2 = pm.rep_match_price(st_i, last, rep0s,
                                                         h0, ll, idx, dm1)
                                rep_cache[rk2] = rc2
                            if rc2 < INF:
                                do_relax(p + ll, node.price + rc2, 2, ll,
                                         idx, node, A280_[st_i], hist_new)
                if match_lens == 'short' and jump_to <= 0:
                    for (L, dm1) in cands:
                        if L > 5:
                            for ll in range(3, min(L, 10)):
                                if ll in (3, 4) and dm1 >= 524320:
                                    continue
                                nk2 = (st_i, last, rep0s, h0, ll, dm1)
                                nc2 = new_cache.get(nk2)
                                if nc2 is None:
                                    nc2 = pm.new_match_price(
                                        st_i, last, rep0s, h0, ll, dm1)
                                    new_cache[nk2] = nc2
                                if nc2 < INF:
                                    hist_new2 = (hist[:17] + (dm1,) +
                                                 hist[17:21])
                                    do_relax(p + ll, node.price + nc2, 1,
                                             ll, dm1, node, A270_[st_i],
                                             hist_new2)
            if jump_to > 0:
                p = jump_to - 1
            p += 1

        if horizon > hard:
            horizon = hard
        row = rows[horizon]
        if not row:
            raise ValueError("parser endpoint row %d unreachable" % horizon)
        node = row[0]
        toks = []
        total_len = 0
        while node.pred is not None:
            if node.kind == 0:
                toks.append(None)
            elif node.kind == 1:
                toks.append(('new', node.length, node.arg))
            else:
                toks.append(('rep', node.length, node.arg))
            total_len += node.length
            node = node.pred
        if total_len != horizon:
            raise ValueError("parser path length %d != horizon %d" %
                             (total_len, horizon))
        toks.reverse()
        return toks


class ParserAdapter:
    """Object passed to EncState.encode_chunk as 'matcher'."""
    def __init__(self, parser, state, chunk_end):
        self.parser = parser
        self.state = state
        self.chunk_end = chunk_end
        self.queue = []
        self.head = 0

    def choose(self, rel, cur):
        if self.parser.no_lz:
            return None
        if self.parser.mode in ('greedy', 'lazy'):
            return self.parser.choose(self.state, rel, self.chunk_end)
        if self.head >= len(self.queue):
            self.queue = self.parser.plan(self.state, rel, self.chunk_end)
            self.head = 0
        tok = self.queue[self.head]
        self.head += 1
        return tok


# ============================================================================
# 4. Stream assembly (mirrors lolz_refenc.encode_stream)
# ============================================================================

def encode_stream_opt(data, params=None, parser_opts=None, raw_fallback=True,
                      chunk_size=None):
    p = dict(enc.DEFAULT_PARAMS)
    if params:
        p.update(params)
    n = len(data)
    if p.get('dict') is None:
        if n > 0:
            p['dict'] = max(1, min(127, (n + 0xFFFFFF) // 0x1000000))
        else:
            p['dict'] = 1
    p['blockbyte'] = enc.choose_blockbyte(n)
    po = dict(parser_opts or {})
    mode = po.get('mode', 'optimal')
    paths = po.get('paths', 4)
    oh = po.get('oh', 12)
    os_exp = po.get('os_exp', 8)
    max_chain = po.get('max_chain', 128)
    hash_bits = po.get('hash_bits', 0)
    fba = po.get('fba', 256)
    fbb = po.get('fbb', 0)
    rep_mode = po.get('rep_mode', 'distinct')
    match_lens = po.get('match_lens', 'long')
    long_skip = po.get('long_skip', None)
    if long_skip is None:
        long_skip = fbb if fbb > fba else fba
    no_lz = po.get('no_lz', False)

    if mode == 'auto':
        # Encode both greedy and optimal token streams and keep the smaller
        # complete stream (guards against local-price attractors where a
        # greedy longest-match path adapts the adaptive models better).
        po_g = dict(po); po_g['mode'] = 'greedy'
        po_o = dict(po); po_o['mode'] = 'optimal'
        out_g, stats_g = encode_stream_opt(data, params, po_g, raw_fallback,
                                           chunk_size)
        if (stats_g['chunks'] > 0 and
                stats_g['raw_chunks'] == stats_g['chunks']):
            # Greedy already failed to compress any chunk (raw fallback);
            # skip the expensive optimal parse (still baseline-equal output).
            stats_g['parser'] = 'auto(greedy_raw)'
            stats_g['alt_greedy_bytes'] = len(out_g)
            stats_g['alt_optimal_bytes'] = None
            return out_g, stats_g
        out_o, stats_o = encode_stream_opt(data, params, po_o, raw_fallback,
                                           chunk_size)
        if len(out_o) <= len(out_g):
            stats_o['parser'] = 'auto(optimal)'
            stats_o['alt_greedy_bytes'] = len(out_g)
            stats_o['alt_optimal_bytes'] = len(out_o)
            return out_o, stats_o
        stats_g['parser'] = 'auto(greedy)'
        stats_g['alt_greedy_bytes'] = len(out_g)
        stats_g['alt_optimal_bytes'] = len(out_o)
        return out_g, stats_g

    st = enc.EncState(p)
    hdr = enc.HeaderEncoder()
    record = bytearray()
    stats = {'chunks': 0, 'raw_chunks': 0, 'lits': 0, 'matches': 0,
             'events': 0, 'max_chain': max_chain, 'parser': mode,
             'parser_stats': None}
    parser = None
    if n > 0:
        mf = MatchFinder(data, st.dict_bytes, max_chain=max_chain,
                         hash_bits=hash_bits)
        parser = Parser(data, mf, st.dict_bytes, mode=mode, paths=paths,
                        oh=oh, os_exp=os_exp, fba=fba, fbb=fbb,
                        rep_mode=rep_mode, match_lens=match_lens,
                        no_lz=no_lz, long_skip=long_skip)
        if chunk_size is None or chunk_size <= 0 or chunk_size >= n:
            chunk_size = n
        off = 0
        while off < n:
            clen = min(chunk_size, n - off)
            chunk = data[off:off + clen]
            adapter = ParserAdapter(parser, st, off + clen)
            snap_b50 = bytes(st.b50.buf)
            snap_b58 = bytes(st.b58.buf)
            snap_hist = list(st.hist)
            snap_lit = st.lit_state
            snap_ppos = st.ppos
            snap_abs = st.abs_pos
            ev = enc.EvVec()
            lits, matches = st.encode_chunk(ev, chunk, adapter)
            payload = ev.flush()
            stats['lits'] += lits
            stats['matches'] += matches
            stats['events'] += len(ev)
            if raw_fallback and len(payload) >= clen:
                st.b50.buf[:] = snap_b50
                st.b58.buf[:] = snap_b58
                st.hist[:] = snap_hist
                st.lit_state = snap_lit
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
        stats['parser_stats'] = parser.stats
    hdr.encode_chunk(0x3F, 0)
    H = hdr.finish()
    out = bytearray()
    out.extend(enc.pack_settings(p))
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
# 5. CLI
# ============================================================================

def main(argv):
    args = argv[1:]
    in_path = None
    out_path = None
    params = {'cm': 1, 'dict': None}
    po = {'mode': 'auto', 'paths': 4, 'oh': 12, 'os_exp': 8,
          'max_chain': 128, 'hash_bits': 0, 'fba': 256, 'fbb': 0,
          'rep_mode': 'all', 'match_lens': 'long', 'no_lz': False,
          'long_skip': None}
    raw_fallback = True
    quiet = False
    chunk_size = None
    i = 0
    while i < len(args):
        a = args[i]
        if a in ('--parser', '--parser-paths', '--tt', '--oh', '--os',
                 '--max-chain', '--hash-bits', '--fba', '--fbb',
                 '--rep-slots', '--match-lens', '--long-skip', '--cm', '--dict',
                 '--chunk-size', '--bm', '--bc', '--bll', '--blr',
                 '--blo'):
            if i + 1 >= len(args):
                sys.stderr.write("argument %s requires a value\n" % a)
                return 2
            v = args[i + 1]
            if a == '--parser':
                if v not in ('greedy', 'lazy', 'optimal', 'auto'):
                    sys.stderr.write("--parser must be greedy|lazy|optimal|auto\n")
                    return 2
                po['mode'] = v
            elif a in ('--parser-paths', '--tt'):
                po['paths'] = max(1, min(256, int(v)))
            elif a == '--oh':
                po['oh'] = max(8, min(14, int(v)))
            elif a == '--os':
                po['os_exp'] = max(0, min(po['oh'], int(v)))
            elif a == '--max-chain':
                po['max_chain'] = max(1, int(v))
            elif a == '--hash-bits':
                po['hash_bits'] = max(0, min(24, int(v)))
            elif a == '--fba':
                po['fba'] = max(0, min(4096, int(v)))
            elif a == '--fbb':
                po['fbb'] = max(0, min(4096, int(v)))
            elif a == '--rep-slots':
                if v not in ('all', 'distinct'):
                    sys.stderr.write("--rep-slots must be all|distinct\n")
                    return 2
                po['rep_mode'] = v
            elif a == '--match-lens':
                if v not in ('long', 'short'):
                    sys.stderr.write("--match-lens must be long|short\n")
                    return 2
                po['match_lens'] = v
            elif a == '--long-skip':
                po['long_skip'] = max(0, int(v))
            elif a == '--cm':
                cm = int(v)
                if cm not in (0, 1):
                    sys.stderr.write("--cm must be 0 or 1\n")
                    return 2
                params['cm'] = cm
            elif a == '--dict':
                params['dict'] = int(v)
            elif a == '--chunk-size':
                chunk_size = int(v)
            elif a == '--bm':
                params['bm'] = int(v)
            elif a == '--bc':
                params['bc'] = int(v)
            elif a == '--bll':
                params['bll'] = int(v)
            elif a == '--blr':
                params['blr'] = int(v)
            elif a == '--blo':
                params['blo'] = int(v)
            i += 1
        elif a == '--no-lz':
            po['no_lz'] = True
        elif a == '--no-raw-fallback':
            raw_fallback = False
        elif a == '--quiet':
            quiet = True
        elif a in ('-h', '--help'):
            sys.stderr.write("usage: %s <input> <output.lolz> [options]\n"
                             % argv[0])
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
        t0 = time.time()
        with open(in_path, 'rb') as f:
            data = f.read()
        out, stats = encode_stream_opt(data, params=params, parser_opts=po,
                                       raw_fallback=raw_fallback,
                                       chunk_size=chunk_size)
        dt = time.time() - t0
        with open(out_path, 'wb') as f:
            f.write(out)
        if not quiet:
            ratio = (len(out) / len(data)) if data else 0.0
            sys.stderr.write(
                "lolz_refenc_opt: %d -> %d bytes (%.4f), cm=%d parser=%s "
                "tt=%d oh=%d os=%d mc=%d chunks=%d raw=%d lits=%d matches=%d "
                "events=%d time=%.3fs\n" % (
                    len(data), len(out), ratio, params['cm'],
                    stats.get('parser', po['mode']),
                    po['paths'], po['oh'], po['os_exp'], po['max_chain'],
                    stats['chunks'], stats['raw_chunks'], stats['lits'],
                    stats['matches'], stats['events'], dt))
    except (OSError, ValueError, IndexError, struct.error, KeyError) as e:
        sys.stderr.write("encode error: %s\n" % e)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
