#!/usr/bin/env python3
"""
loly - reference decoder for lolz v22c4b streams (Python 3 stdlib only).
Run with: python3 -I lolz_refdec.py <input.lolz> <output.bin>
"""
import sys, struct, math, base64, zlib, bisect

# ============================================================================
# Section 1: static tables and constants
# ============================================================================

def _tgt(n, step):
    return tuple(tuple(step * k if k <= r else ((0x8000 + step * k - 1) & 0xFFFF)
                       for k in range(n)) for r in range(n))

TGT16_2980 = _tgt(16, 2)
TGT16_1F00 = _tgt(16, 4)
TGT16_1C00 = _tgt(16, 8)
TGT32_2140 = _tgt(32, 2)
TGT32_1260 = _tgt(32, 4)
TGT8_11A0 = _tgt(8, 8)
TGT8_2F20 = _tgt(8, 0x10)
TGT7_10E0 = tuple(
    tuple(((9 * k) if k <= r else ((0x8000 + 9 * k - 1) & 0xFFFF)) if k < 7
          else (0x8000 if r < 7 else 0) for k in range(8)) for r in range(8))
TGT9_1AA0 = tuple(
    tuple(((7 * k) if k <= r else ((0x8000 + 7 * k - 1) & 0xFFFF)) if k < 9
          else (0x8000 if k == 9 else 0) for k in range(16)) for r in range(9))

TPL16 = tuple(0x800 * i for i in range(16))
TPL8 = tuple(0x1000 * i for i in range(8))
TPL32 = tuple(0x400 * i for i in range(32))
TPL7 = tuple((32768 * i) // 7 for i in range(7)) + (0x8000,)
TPL9 = tuple((32768 * i) // 9 for i in range(9)) + (0x8000,) + (0,) * 6

# DXT color-index 4-symbol CDF targets (0x140002d40): 4 rows x 8 shorts
TGT4_2D40 = (
    (0, 32799, 32831, 32863, 32768, 0, 0, 0),
    (0, 32, 32831, 32863, 32768, 0, 0, 0),
    (0, 32, 64, 32863, 32768, 0, 0, 0),
    (0, 32, 64, 96, 32768, 0, 0, 0),
)
# Table used by table-A colour endpoint residuals (0x14000a4d0 / 0x14000a4f0)
A4_TABLE = (0, 0x10000, 0x100, 0x10100, 1, 0x10001, 0x101, 0x10101)

def _make_price_table():
    p = [65535]
    for i in range(1, 8192):
        v = -math.log2(i / 8192.0) * 4096.0
        q = int(math.floor(v + 0.5))
        if q < 1:
            q = 1
        elif q > 65535:
            q = 65535
        p.append(q)
    return tuple(p)

PRICE_TABLE = _make_price_table()

A6A7 = bytes([0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 13, 14, 15, 63, 62, 0])
A6B7 = bytes([16, 17, 18, 19, 32, 33, 34, 35, 36, 0, 0, 0, 0, 0, 0, 0])
A6C7 = bytes([0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0,
              3, 3, 3, 3, 3, 4, 4, 4, 5, 5, 6, 7, 8, 9, 10, 11,
              5, 5, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
              5, 6, 7, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 0])
A690 = bytes([0, 1, 2, 3, 0x11, 0x12, 0])
A697 = bytes([4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 19, 20, 21])
A6D7 = bytes([3, 3, 3, 3, 3, 4, 4, 4, 5, 5, 6, 7, 8, 9, 10, 11])
A6E7 = bytes([5, 5, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
              5, 6, 7, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 0])
A706 = bytes([0, 0, 0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6])
A716 = bytes([2, 2, 2, 3, 3, 4, 5, 6, 4, 4, 4, 4, 5, 5, 6, 7])
A71E = bytes([4, 4, 4, 4, 5, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15])
A72E = bytes([0, 0, 0, 1, 2, 3, 4, 5, 4, 4, 4, 4, 6, 6, 6, 6,
              5, 5, 5, 5, 7, 7, 7, 7])
A260 = bytes([0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 7, 8, 0])
A270 = bytes([10] * 10 + [13] * 5 + [10])
A280 = bytes([11] * 10 + [14] * 5 + [11])
A290 = bytes([12] * 10 + [14] * 5 + [12])
A2A0 = bytes([15] * 16)
A2B0 = bytes([13] * 16)

CHUNK_MASK_5A98 = bytes([0, 0, 1, 0, 3, 7, 15, 15, 15, 0, 0, 0, 1, 3, 7, 15,
                        0, 1, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                        3, 3, 7, 3, 15])

_STATE_LOOKUP = [99] * 100
for _i, _v in [(0x1f, 2), (0x23, 3), (0x27, 4), (0x2f, 0), (0x31, 1),
               (0x37, 5), (0x38, 6), (0x3a, 7), (0x3d, 8), (0x41, 9),
               (0x45, 10), (0x46, 11), (0x47, 12), (0x48, 13)]:
    _STATE_LOOKUP[_i] = _v
for _i in range(0x49, 0x64):
    _STATE_LOOKUP[_i] = 0
STATE_LOOKUP_5AC0 = bytes(_STATE_LOOKUP)

ROWS_5B40 = bytes([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 55, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 56, 57, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 58, 59, 60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 61, 62, 63, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 31, 32, 33, 34, 35, 36, 37, 38, 0, 0, 0, 0, 0, 0, 0, 0, 39, 40, 41, 42, 43, 44, 45, 46, 31, 32, 33, 34, 35, 36, 37, 38, 47, 48, 49, 50, 51, 52, 53, 54, 31, 32, 33, 34, 35, 36, 37, 38, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 4, 5, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7, 8, 9, 10, 11, 12, 13, 14, 0, 0, 0, 0, 0, 0, 0, 0, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 65, 66, 67, 68, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 69, 66, 67, 68, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 70, 66, 67, 68, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 71, 66, 67, 68, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 72, 66, 67, 68, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
assert len(ROWS_5B40) == 37 * 16

def build_code_map(bits_bytes, total):
    entries = []
    acc = 0
    i = 0
    n = len(bits_bytes)
    while i < n:
        b = bits_bytes[i]
        if b == 0xFF:
            break
        i += 1
        entries.append((acc, b))
        acc += 1 << b
        if acc >= total:
            break
    return entries

LEN_CODE_TABLE = build_code_map(A6D7, 0x1058)
DIST_CODE_TABLE = build_code_map(A6E7, 0x7FFFFFE0)
RAW_CODE_TABLE = build_code_map(A706, 0x100)
MAP_A = build_code_map(A716, 0x118)
MAP_B = build_code_map(A71E, 0x10000)
assert len(LEN_CODE_TABLE) == 16 and len(DIST_CODE_TABLE) == 31
assert len(RAW_CODE_TABLE) == 16 and len(MAP_A) == 15 and len(MAP_B) == 16

def s16(v):
    v &= 0xFFFF
    return v - 0x10000 if v >= 0x8000 else v

# Fixed price table extracted from 0x140005e60 (8192 u16 entries).
_PRICE_B64 = (
    "eNoV1wV7VNcaBeDj7mfOuFtmJsnE3ROiBAga3J3gTnF3d5eQ4qRQXIu7FwiupUgDFCt+z13vX9jP/tb6+RO4BBwu3wlUVm0or1DW"
    "ACsLllUtrlhYPv/sXGXOsFnAzMXTC6YRU6sm75lUMXHFhPLx28edHftqjDImb/SwUftHAiOLRiweXj2sYFjFUGJoz1+qhuQP2TM4"
    "OLhikGPQioH2geUDAgO290/vf7Zf036v+o7sq/Td1Cevz8Pew3qbe+/v1aIX0Ku8Z1HPtz0W98jpUd19SfeC7h/LKspKy4iyfd16"
    "dnN3q+o6s2t+V6Drni59uwS7vOhc0bldZ0fnB51WdGrdyd7pUcfyjp06BjpWd9jeYVCH9A5Ih7PtZ7dv2t7V/lW7ne1Gtitqp7R7"
    "2HZT28Ft89rKbR+22dpmWJviNuY2L1vvbz21dYvWwdZA6yutylsNbFXUytrqbcvjLRe37NEyp6WhZXWLYy2WtOjdoqCFrcXH5hea"
    "VzQf3ry0eURzovmjZvuazWvWs1lhM3ezH02rmu5oOrNpWdP8pu6mQNM7TfY0md+kb5OSJsEmTJMXjU81rmg8rnG7xtmNHY3Bxg9K"
    "D5euKB1R2ro0s9ReCpY+anS0UXmjcY06NSpoFGjENKpueKnh9obzGg5q2KxhekNHQ6ThswZnG2xtMLvBgAZNG2Q0cDXAG7yqf7n+"
    "zvqL64+s36F+Uf3I+kr9r/Ue1jtRb1O9OfUG12tVL69eWD253pe6D+ueqru17vy6w+p2qFtcN7auuS5S92XJ1ZL9JeUlU0v6l7Qo"
    "ySsJluhKgJLnda7U2VenvM70OgPrtKlTVCe2jrUOXudt7du1j9eurL249tjaPWo3qZ1TO1jbUBupXV2rqtaxWltrLak1vlbvWi1q"
    "FdSKrWWrRdf6WPyo+ELx3uKK4tnFw4u7FpcW5xRHFJuLieIPNR/VvFBzX811NefVHF2zZ83mNQtrxtd01xRr/ih6VVRVdLJoR9Hq"
    "oplFw4vKipoW5RfFFbmLpCKgqLrwTuHZwj2F6wrnF44r7FvYtrCkMKMwWGgpZAq/FrwoqCo4VbCroKJgXsG4gn4F7QrqF2QXRBc4"
    "CsQCsOBN/oP8S/mH8yvzV+TPyB+R3yu/dX5JfmZ+ZL49X8wH89/mPcq7knc0b3teed68vHF5A/I65TXOK8hLygvkmfKYvO+51bn3"
    "cy/lHsndnlueOy93Qu6g3C65zXKLc9NzI3IduVIukvuxxrMaVTXO1jhQY2uNVTVm1xhbY0CNzjWa1qhVI6NGVA1XDaUGXuNLzquc"
    "ezmXc47m7MxZl7M4Z1rOyJw+OR1ySnOKctJyInOcOUoOkfM1uzr7YfbV7BPZe7I3Za/MnpM9Pntwdll2q+x62XnZSdlh2fZsORvL"
    "/pL1T9bDrGtZp7L2ZW3NWp01P2ty1rCs3lkdsppkFWdlZsVm+bLMWUIWkvUp82Xm/cyrmacy92dWZpZnLsycmjkys39ml8wWmXUz"
    "8zKTM4OZrkxdJpMJZL7PeJ5xN+NKxsmMfRmVGeUZizKmZ4zOGJhRltEmo2FGUUZGRmyGP8OaIWXgGd/S36b/lX47/VL68fS96ZXp"
    "a9MXp89IH5s+OL1Hevv0Jum103PSk9KD6a50QzqXjqR/TqtOe5JWlXYx7Vja3rStaWvTlqTNTBufNjStd1qntBZp9dIK0tLTYtP8"
    "abY0JY1OA9M+pr5KfZR6M/VC6rHUvamVqRWpS1Nnp05MHZ7aL7VrapvU0tRaqTmpSakRqd5Uc6qUSqT+TPmQ8jLlUcrNlAspx1P2"
    "pWxLWZeyImVeypSU0SmDUnqmdExpnlI/pTAlMyU+JTzFnWJMEVOIlB/JH5JfJT9Orkq+lHwy+WDyjuSNyauTFyXPTJ6QPDy5f3JZ"
    "crvkpsklyfnJ6clxyeHJ7mRTspRMJgPJn5Kqk54m3Um6lnQ26UjSnqTKpHVJK5LmJ01LGpc0NKlvUtektklNkkqSCpIykhKSgkme"
    "JEuSJolJgpO+Jv6b+CLxYWJV4qXEU4mHEnclbk2sSFyeOC9xWuK4xKGJ/RLLEtslNkusn1gzMTsxOTE6MZDoSDQkiolkIpj4X8Kb"
    "hL8THiTcTLiUcCrhcMLuhMqEdQkrEhYkzEiYkDAiYWBCr4TOCa0TGieUJBQkZCYkJkQm+BLsCYYEMYFMABM+x7+NfxH/KP5W/JX4"
    "s/FH4/fFb4/fFF8evzR+Xvy0+HHxw+MHxPeI7xTfKr5xfEl8QXxWfFJ8dHwg3hVvitfEM/Fo/Pe4j3HVcc/i7sfdjLsUdzruSNze"
    "uO1xG+PK45bFzYubHjchbkTcoLjecV3i2sY1i2sQVxyXG5celxAXEeeLc8QZ46Q4Og6J+x77MfZ17LPYB7FVsVdiz8Yeiz0QuzN2"
    "a+y62FWxi2Jnx06JHRs7LHZAbM/YzrFtYpvG1o+tFZsXmxGbGBsVG4h1xZpjlVguFo8FY7/EvIt5FfM05l7MjZjLMWdijsbsj9kZ"
    "szVmXcyqmMUxc2OmxYyPGRkzOKZPTLeYDjEtY0pj6sYUxeTEpMXEx0TG+GOcMeYYJYaLIWLAmK/R76Oro59FP4y+FX01+nz0iejD"
    "0Xuit0dviq6IXhm9KHpO9NTo8dEjogdH94kui+4Y3Sq6SXS96OLovOiM6KTomOiwaG+0PdoQLUez0Vg0EP0l6n3UP1HPoh5G3Yq6"
    "FnUh6lTUH1H7onZEbY1aH7U6amnU/KiZUZOjxkYNixoY1TuqW1SHqFZRTaLqRRVH5UVlRiVHxUYFo3xRzihzlDZKiKKikKgfkZ8i"
    "30a+jHwaeT+yKvJq5IXIU5FHIvdH7oysjNwQWR65PHJh5OzIqZHjI0dGDonsH9kzsktku8gWkaWRdSOLI/MiMyOTI2Mjg5H+SFek"
    "JVIXKUYykVgkEPkl4n3E64jnEY8j7kbcjLgScS7iZMQfEfsidkRURmyIKI9YEbEoYk7E9IiJEaMjhkUMjOgdURbRMaJNRLOIhhEl"
    "EUURuREZEUkRsRHBCH+EK8IaoY+QItgIPAKK+Bb8FHwbfBX8K/gweDt4PXgpeDZ4PHg4uDe4I1gZ3BBcG1wRXBycG5wRnBQcGxwR"
    "HBzsF+wR7BJsH2wZbBJsEKwdLAzmBNODScGYYDDoD7qC1qAhqAlyQTKIBH+Efw5/H14d/jz8Sfj98Krwa+EXw8+EHws/FL43fEf4"
    "1vAN4WvDV4YvCZ8XPjN8Svj48FHhQ8MHhPcOLwvvFN42vEV4aXi98FrhBeE54enhSeGx4cFwf7g73BZuDFfChXA6HAsHw7+FfQx7"
    "G/Yq7FnYo7C7YTfDroZdCDsddizsUNjesB1hlWEbwyrCVoUtDVsQNjtsWtjEsDFhw8MGh/UL6xnWNaxjWJuw5mGlYfXCaoUVhOWE"
    "pYclhcWGRYSFhnnDHGHmMF2YFMaGEWFI2M/QL6EfQt+Evgx9Fvoo9G7ozdCroRdCz4QeDz0cui90Z+i20M2h60LXhK4IXRw6L3Rm"
    "6JTQCaGjQ4eFDgrtF9oztGtox9A2oc1DS0Prh9YOLQzNDc0MTQmND40ODQ/1hbpDbaHGUG2oGMqEEqFw6I/Al8CHwNvAq8CzwOPA"
    "vUBV4M/ApcC5wMnAkcDBwJ7AjkBlYGPg18DqwPLAosC8wMzAlMCEwOjA8MDgQP9Ar0BZoFOgXaBloGmgYaAkUBzID+QE0gPJgbhA"
    "VCA84Au4A7aAKaANSAE2QAaQABD46v/kf+ev9r/wP/U/9N/x3/Rf81/0n/Wf8B/xH/Dv8e/wV/o3+df51/hX+Bf75/tn+6f5J/nH"
    "+Uf6h/oH+vv6e/q7+jv62/pb+Jv4G/pL/MX+An8Nf4Y/xZ/gj/YH/QG/x+/wW/wGv8Yv+Bk/7of9P31ffR99//qqfS98T30PfXd9"
    "Vb4/fZd853ynfMd8h3z7fLt8231bfRt8Fb7VvuW+xb55vlm+ab5JvnG+Ub6hvkG+fr5evjJfZ187XytfM1+pr76vjq+mL8+X7Uv3"
    "JfvifdG+oC/g8/gcPovP4FN8oo/1kT7UB/q+h/wX8j7kTcirkL9DnoQ8CLkTcjPkWsilkHMhp0KOhRwO2R+yO+T3kMqQTSHrQspD"
    "VoQsCVkQMidkRsiUkAkhY0JGhPwSMjCkb0ivkLKQziHtQ1qHNA9pHNIgpCSkOKQgpEZIZkhqSGJIbEhkSFiIL8QdYg8xhxhClBAx"
    "hA0hQ9AQMOS797P3g/ett9r7wvuX95H3nveW97r3iveC96z3pPeo95B3n3eXd7u30rvJu85b7l3pXepd6J3nneWd5p3kHecd5R3u"
    "HeId4O3j7eHt5u3kbedt5W3mbext4C3xFnsLvLneLG+aN8kb5432Br0Br9fr8tq8Jq/Oq/EKXsZLeFEv6P3u+ez56PnXU+154Xnm"
    "eey577njuem55rnkOe857TnuOeI56Nnr2enZ7tnq2ehZ5yn3rPQs8yzyzPPM9kz3TPZM8IzxjPAM9Qzy9PP09nT3dPF09LT1tPQ0"
    "85R6GnhKPMWeQk+uJ8uT7kn2JHhiPBGeMI/P4/Y4PBaP0aP1SB7eQ3sID+IBPd/dn90f3f+6X7tfup+5n7gfuO+6q9zX3VfcF91n"
    "3Sfdx9yH3Qfce9w73dvcW90b3evc5e5V7mXuRe757tnuGe4p7onuse5R7mHuIe4B7r7unu4yd2d3B3cbd0t3U3epu767xF3LXejO"
    "c2e7M9wp7kR3rDvKHe4OuL1ul9vuNrsNbsUtuTk37cbdiBt0f3d9cX10vXO9dr1yPXc9dT1y3XPddt1wXXNddp13nXGdcB11HXbt"
    "d+1x7XRtc211bXStc611rXItdy12LXDNdc10TXNNdo13jXGNdA11DXb1d/Vx9XR1c3V2dXC1cbV0NXOVuhq46rpquYpc+a4cV6Yr"
    "zZXkinfFuCJdYS6/y+tyumwus0vvUlySi3PRLsKFukDXD+dX5yfne+dbZ7XzhfOZ84nzofOu85bzhvOq85LzvPOM84TzqPOw84Bz"
    "j3Onc7uz0rnJud5Z4VzjXOlc6lzknO+c45zhnOqc5BzvHOMc4RzqHOwc4Ozj7Oksc3ZxdnS2dbZyNnc2cTZy1nPWcRY7C515zhxn"
    "hjPVmeSMd8Y4I5xhTr/T63Q57U6z0+DUOmWn4GSdlBNzwk7A+d3xxfHJ8d7xxvGP44XjmeOJ46HjnuOW44bjmuOy44LjrOOU47jj"
    "D8dBxz7HbscOxzbHVscmx3pHhWO1Y4VjqWORY75jjmOmY5pjsmOCY6xjpGOYY4hjoKOfo7ejh6Obo7Ojg6Oto5WjuaOJo5GjnqOO"
    "o9hR6Mhz5DgyHWmOZEeCI9YR5Qg6Qh0+h8fhdNgcZofBoXXIDsHBOigH7kAcoOOH/Yv9k/29/a292v7S/rf9qf2R/b79jr3Kft1+"
    "1X7JfsF+1n7Kftx+xH7Ivt++x77Tvt1ead9s32D/1V5uX2Vfbl9iX2ifZ59tn2Gfap9kH28fYx9pH2YfYh9k72/vY+9pL7N3sXe0"
    "t7O3trewN7WX2hvY69pr24vthfY8e449055mT7Yn2GPtUfagPdTut3vtLrvdbrEb7Tq7xi7aOTtjJ+2YHbYD9u+2L7ZPtve2f22v"
    "ba9sz21/2R7bHtju2m7bbtr+tF2xXbSds522nbQds/1hO2jbZ9tt22Hbbqu0bbZtsP1qK7ettq2wLbUtss23zbHNsk23TbFNtI2z"
    "jbaNtA2zDbENtPWz9bb1tJXZutg62trZ2tha2prZGtsa2urbSmy1bEW2fFuuLduWYUu1JdkSbLG2KFvQFmrz27w2l81us9pMNr1N"
    "sUk2wcbaKBtuQ22Q7af1m/WL9ZP1vfWt9bX1lfW59S/rE+tD6z3rbWuV9br1qvWS9YL1rPWU9bj1qPWw9YB1r3W3dYd1m7XSutm6"
    "wfqrda11tXWFdal1sXWBda51tnWGdap1knWCdax1lHWEdah1sHWgtZ+1t7WHtczaxdrR2t7axtrS2tzaxNrI2sBa11rbWmwttOZZ"
    "c6xZ1nRrijXJGm+NsUZZg9ZQq9/qtbqsDqvVarIarFqrxipaOStjJa2YFbGC1h+Wb5bPlo+W95a3lmrLK8tzyzPLE8tDy33LHUuV"
    "5YblmuWK5aLlnOWM5aTlmOWI5ZDlgGWvZZdlh2WbZatls2WDZZ1lrWW1ZaVlmWWJZaFlnmWOZaZlumWKZaJlvGWMZZRluGWoZbBl"
    "gKWfpbelp6XM0sXSydLe0tbSytLC0tRSamloqWcpsdSy1LQUWHItOZZMS7olxZJkibfEWqIsQUuYxW8JsbgtTovNYrEYLTqLYpEs"
    "goW10BbCgllgC2j5Yf5m/mz+aH5vfmt+bX5lfmF+Zn5qfmR+YL5rvm2+ab5uvmq+bL5gPmc+bT5pPmY+Yj5kPmDea95t3mHebq40"
    "bzFvNK83V5jLzavMK8xLzYvNC8zzzLPNM83TzFPME83jzWPMo8zDzUPNg80Dzf3Mfcw9zd3NXc2dzR3N7cxtzC3Nzc1NzKXmBuZ6"
    "5jrmWuYic4E5z5xjzjKnm1PNSeYEc6w52hxhDjeHmn1mr9lldpitZrPZaNaZFbNkFsysmTYTZsyMmEHzT9M30xfTf6YPpnemN6Zq"
    "00vTc9Mz0xPTI9N9013TbdNN03XTVdNl0wXTOdMZ00nTcdMR02HTQdM+0x7TTtPvpm2mrabNpg2mdaYK0xrTKtMK01LTYtMC0zzT"
    "HNNM03TTFNMk0wTTWNNo00jTMNMvpkGmAaZ+pt6mnqbupq6mzqaOpnamNqaWpuampqZSU0NTfVOJqbap2FRoyjflmrJNmaY0U4op"
    "yRRvijVFmyJM4aZQk8/kNblNDpPNZDEZTXqT1iSbRBNvYkyUiTChJtgEmn4Yvxm/GD8ZPxjfGd8aq42vjC+Mz4xPjY+ND4z3jHeM"
    "VcYbxj+NV4yXjBeM54ynjSeNx41HjIeNB437jHuMu4w7jNuMlcYtxo3G9cZfjWuNq40rjcuNS4yLjAuM84yzjTON041TjJOME4zj"
    "jKONI43Djb8YBxsHGvsb+xh7GXsYy4xdjJ2MHYztjK2NLY3NjU2NpcaGxvrGEmNtY7GxyJhvzDXmGLOM6cZUY7Ix0RhnjDFGGSOM"
    "4caA0Wf0Gt1Gh9FmtBhNRr1Ra9QYJSNvZI20kTTiRsQIGQHjD8NXw2fDJ8MHwzvDG0O14ZXhheGZ4anhseGh4b7hjuGW4abhuuGa"
    "4bLhouG84azhlOGE4ZjhiOGw4YBhn2GPYZdhh2GbodKwxbDJsMGwzrDWsMawyrDCsMyw2LDQMN8w1zDbMMMwzTDFMMkwwTDOMNow"
    "0jDcMNQwxDDQ0N/Q19Db0NPQ3dDV0NnQ0dDe0NbQ2tDC0MzQxFBqaGiobygx1DYUG4oMBYY8Qw1DliHDkGZIMSQZEgyxhmhDpCFo"
    "CDMEDD6Dx+AyOAw2g8VgMhgMWoPGIBkEA2dgDJQBN6AG2AAafuq/67/qP+s/6t/r/9W/0VfrX+lf6P/WP9U/1j/U39ff1d/WV+lv"
    "6P/UX9Ff0l/Qn9Of0Z/Sn9Af0x/RH9If0O/T79Hv0u/Qb9f/pt+q36TfoF+nr9CX61frV+qX65fqF+sX6Ofp5+hn6Wfop+mn6Cfp"
    "J+jH6cfoR+mH64fqh+gH6Qfo++n76Hvpe+jL9F31nfUd9O30bfSt9C30zfRN9KX6hvr6+rr6Ovpa+pr6An2evoY+W5+pT9en6pP1"
    "ifp4faw+Wh+pD+rD9AG9T+/Ru/QOvU1v0Zv0Br1Or+hlvajn9aye1pN6XI/qYT2o/6n7rvuq+0/3Ufde96/uja5a90r3Qve37i/d"
    "E90j3QPdPd0d3S3dTd113TXdFd0l3QXdOd0Z3SndCd0x3RHdYd1B3X7dXt1u3U7d77ptukrdFt0m3QbdOl2Frly3SrdCt0y3RLdI"
    "t0A3TzdHN0s3QzdNN0U3STdBN043RjdKN0I3TPeLbrBuoK6/rq+uj66XroeuTNdV11nXUdde11bXWtdS11zXVNdY10jXQFdPV6Kr"
    "rSvWFekKdHm6GrpsXaYuXZeqS9Yl6uJ1sbpoXaQuqAvTBXQ+nVfn1jl1dp1VZ9aZdAadTqfoZJ2o43WsjtaROlyH6mAdqPup/a79"
    "qv2s/aT9oH2nfat9ra3WvtK+0P6t/Uv7RPtI+0B7T3tHe0t7U3tde017RXtJe0F7XntWe1p7Untce1T7h/aQ9oB2n3aPdpd2h3a7"
    "9jdtpXaLdpN2g3adtkJbrl2tXaldrl2qXaxdqF2gnaedo52lnaGdpp2inaSdoB2nHaMdpR2pHa4dqh2iHaQdoO2n7aPtpe2hLdN2"
    "03bRdtJ20LbTttG20rbQNtM20TbWNtI20NbTlmhra4u1RdoCbZ42V5ujzdJmaNO0KdokbYI2ThurjdZGaoPaMG1A69N6tW6tS+vQ"
    "2rQWrUlr0Oq0ilajlbSCltMyWkpLaDEtqoW1oPan8l35qnxWPikflffKv8obpVp5pbxQnivPlKfKY+Whcl+5q9xRbik3levKNeWK"
    "ckm5qJxXziqnlZPKceWockQ5rBxU9it7ld3KTmWHsl35TdmqbFY2KhuUdUqFUq6sVlYqy5VlyhJlkbJAmafMUWYrM5XpylRlsjJR"
    "maCMU8Yoo5QRyjBlqDJEGaQMUPopfZTeSk+lu9JN6aJ0Vjoq7ZW2SmulpdJCaaY0UUqVhkoDpZ5SotRWipUipVDJV3KVHCVLyVTS"
    "lVQlWUlUEpQ4JUaJUiKUcCVMCSg+xau4FZfiUGyKRTEpRkWvaBWNIimiwiusQiukQiiYgiiQAio/Nd81XzWfNf9pPmrea/7VvNG8"
    "1vyjeal5rnmm+UvzRPNI80BzX3NXc1tTpbmhua65prmiuaS5qDmvOas5rTmpOaE5pjmiOaw5pDmg2afZo9ml2an5XbNNU6nZqtms"
    "2ahZr1mnqdCUa1ZrVmlWaJZplmgWaRZq5mvmamZrZmlmaKZppmgmayZqxmvGasZoRmlGaIZphmqGaAZpBmj6a/pqemt6anpoyjRd"
    "NZ01nTQdNO00bTStNS01zTVNNU00pZqGmvqaepoSTW1NLU1NTaEmX5OnqaHJ1mRqMjRpmhRNkiZRE6+J1cRoojQRmnBNmCag8Wm8"
    "Go/GpXFo7BqrxqwxagwanUbRyBpJI2g4DauhNaQG12AaRANpQM1P+bv8Vf4i/yd/lD/I7+S38mu5Wn4lv5Cfy8/kp/Jj+ZH8QL4n"
    "35Vvy1XyDfm6fE2+Il+WL8rn5XPyGfmUfEI+Lh+V/5APywfl/fI+eY+8S94p/y5vkyvlrfJmeaO8QV4nV8hr5TXyKnmlvFxeKi+W"
    "F8kL5HnyXHm2PFOeIU+Tp8iT5YnyeHmcPEYeJY+Uh8tD5V/kwfJAub/cT+4j95J7yt3lbnJXubPcUe4gt5PbyK3llnJzuZncRC6V"
    "G8kN5HpyXbmOXEsulovkAjlfzpVz5Gw5U06X0+QUOUlOlOPlWDlGjpIj5aAcJofKfjlE9spu2Sk7ZJtskc2yUdbLOlmRZVmSBZmT"
    "WZmWKZmQMRmVYRmUAfmH9E36Kn2WPkkfpffSO+mt9Fqqll5JL6Tn0jPpqfREeiQ9lO5Ld6U70i3ppnRD+lO6Kl2RLkkXpfPSWemM"
    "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"
    "1FEKoIBaEQEYgAD1yQL/A9F8ng4="
)
PRICE_TABLE = struct.unpack('<8192H', zlib.decompress(base64.b64decode(_PRICE_B64)))
RAW_BASES = tuple(e[0] for e in RAW_CODE_TABLE)
RAW_BITS = tuple(e[1] for e in RAW_CODE_TABLE)
assert len(RAW_BASES) == 16
A120 = (0x0, 0x1, 0x100, 0x101)
A1A0 = (0x0, 0x1, 0x100, 0x101, 0x10000, 0x10001, 0x10100, 0x10101)
A220 = tuple((i & 1) | (((i >> 1) & 1) << 8) | (((i >> 2) & 1) << 16) | (((i >> 3) & 1) << 24) for i in range(16))
TGT8_1E40 = _tgt(8, 0x20)

def zigzag_s8(x):
    x &= 0xFF
    if x >= 0x80:
        x -= 0x100
    return (x << 1) if x >= 0 else ((-x << 1) - 1)

def code_to_raw_sym(code):
    return bisect.bisect_right(RAW_BASES, code & 0xFFFFFFFF) - 1

def cdf_price(mv, off, sym, bits=None):
    wi = off >> 1
    width = (mv[wi + sym + 1] - mv[wi + sym]) & 0xFFFF
    pr = PRICE_TABLE[width >> 2]
    if bits is None:
        bits = RAW_BITS[sym]
    if bits:
        pr += bits << 12
    return pr

def cdf_update16(mv, off, sym, tgt, shift):
    wi = off >> 1
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF

def decode_sym16_price(r, mv, off, tgt, shift):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(16):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    mask |= 0x10000
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    width = (hi - lo) & 0xFFFF
    x = ((slot - lo) + width * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    pr = PRICE_TABLE[width >> 2] + (RAW_BITS[sym] << 12 if RAW_BITS[sym] else 0)
    return sym, ctz, pr

# ============================================================================
# Section 2: rANS primitives and models
# ============================================================================
def decode_sym9_price(r, mv, off):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(9):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    mask |= 0x200
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    width = (hi - lo) & 0xFFFF
    x = ((slot - lo) + width * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = TGT9_1AA0[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 6)) & 0xFFFF
    pr = PRICE_TABLE[width >> 2]
    return sym, ctz, pr

def bin16_decode(r, mv, off, want_price=False):
    x = r.x
    slot = x & 0xFFFF
    wi = off >> 1
    p = mv[wi]
    hi = x >> 16
    if slot < p:
        x = (slot + hi * p) & 0xFFFFFFFF
        mv[wi] = (p + ((0x10000 - p) >> 5)) & 0xFFFF
        bit = 0
        sel = p
    else:
        x = (x - hi * p - p) & 0xFFFFFFFF
        mv[wi] = (p - (p >> 5)) & 0xFFFF
        bit = 1
        sel = (0x10000 - p) & 0xFFFF
    r.x = x
    r.renorm()
    if want_price:
        return bit, PRICE_TABLE[(sel >> 3) & 0x1FFF]
    return bit, 0

def bin16_cost(mv, off, bit):
    wi = off >> 1
    p = mv[wi]
    if bit == 0:
        nv = (p + ((0x10000 - p) >> 5)) & 0xFFFF
        sel = p
    else:
        nv = (p - (p >> 5)) & 0xFFFF
        sel = (0x10000 - p) & 0xFFFF
    mv[wi] = nv
    return bit, PRICE_TABLE[(sel >> 3) & 0x1FFF]

def cdf8_price(mv, off):
    wi = off >> 1
    x = 0
    # caller supplies thresholds; locate bin for price using stored thresholds impossible without slot;
    return 0

def cdf8_span_price(mv, off, sym, ctz):
    wi = off >> 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    width = (hi - lo) & 0xFFFF
    return PRICE_TABLE[width >> 2]

def cdf8_update(mv, off, sym, tgt=TGT8_1E40, shift=8):
    wi = off >> 1
    row = tgt[sym]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF

def cdf8_cost(mv, off, sym, tgt=TGT8_1E40, shift=8):
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFF
    pr = PRICE_TABLE[width >> 2]
    cdf8_update(mv, off, sym, tgt, shift)
    return pr

def decode_sym8_price(r, mv, off, tgt=TGT8_1E40, shift=8):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(8):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    mask |= 0x100
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    width = (hi - lo) & 0xFFFF
    x = ((slot - lo) + width * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = tgt[sym]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    pr = PRICE_TABLE[width >> 2]
    return sym, ctz, pr

def cdf16_cost(mv, off, sym, tgt=TGT16_1C00, shift=7):
    wi = off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    width = (hi - lo) & 0xFFFF
    pr = PRICE_TABLE[width >> 2]
    cdf_update16(mv, off, sym, tgt, shift)
    return pr

def decode_sym16_tree_price(r, mv, off, tgt=TGT16_1C00, shift=7):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(16):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    mask |= 0x10000
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    width = (hi - lo) & 0xFFFF
    x = ((slot - lo) + width * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    pr = PRICE_TABLE[width >> 2]
    return sym, ctz, pr


class DecodeError(Exception):
    pass

class Rans:
    __slots__ = ('x', 'buf', 'pos', 'end')
    def __init__(self, x, buf, pos=0):
        self.x = x & 0xFFFFFFFF
        self.buf = buf
        self.pos = pos
        self.end = len(buf)

    def renorm(self):
        x = self.x
        p = self.pos
        buf = self.buf
        end = self.end
        while x < 0x800000:
            if p >= end:
                raise DecodeError("rANS stream underrun")
            x = ((x << 8) | buf[p]) & 0xFFFFFFFF
            p += 1
        self.x = x
        self.pos = p

    def bin(self, mv, off, k, shift):
        x = self.x
        m = 1 << k
        mask = m - 1
        idx = off >> 1
        p = mv[idx]
        slot = x & mask
        if slot < p:
            x = (slot + (x >> k) * p) & 0xFFFFFFFF
            mv[idx] = (p + ((m - p) >> shift)) & 0xFFFF
            bit = 0
        else:
            x = (x - (x >> k) * p - p) & 0xFFFFFFFF
            mv[idx] = (p - (p >> shift)) & 0xFFFF
            bit = 1
        self.x = x
        self.renorm()
        return bit

    def bin15(self, mv, off, shift=5):
        return self.bin(mv, off, 15, shift)

    def low_bits(self, k):
        if k == 0:
            return 0
        x = self.x
        v = x & ((1 << k) - 1)
        self.x = (x >> k) & 0xFFFFFFFF
        self.renorm()
        return v

def decode_sym16(r, mv, off, tgt, shift):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(16):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    mask |= 0x10000
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    x = ((slot - lo) + ((hi - lo) & 0xFFFF) * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = tgt[sym]
    for k in range(16):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    return sym, ctz

def decode_sym8(r, mv, off, tgt, shift):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(8):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    mask |= 0x100
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    x = ((slot - lo) + ((hi - lo) & 0xFFFF) * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = tgt[sym]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    return sym, ctz

def decode_sym32(r, mv, off, tgt, shift):
    x = r.x
    slot = x & 0x7FFF
    wi = off >> 1
    mask = 0
    for k in range(32):
        if s16(mv[wi + k]) > slot:
            mask |= (1 << k)
    if mask == 0:
        sym = 31
        ctz = 32
    else:
        ctz = (mask & -mask).bit_length() - 1
        sym = ctz - 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    x = ((slot - lo) + ((hi - lo) & 0xFFFF) * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    row = tgt[sym]
    for k in range(32):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> shift)) & 0xFFFF
    return sym, ctz

def decode_sym_mixed16(r, A, aoff, B, boff, w, tgt, shift):
    aw = aoff >> 1
    bw = boff >> 1
    wneg = (-w) & 0xFFFF
    th = [0] * 17
    for k in range(16):
        a = A[aw + k]
        b = B[bw + k]
        th[k] = ((((w * a) >> 16) & 0xFFFF) + (((wneg * b) >> 16) & 0xFFFF)) & 0xFFFF
    th[16] = 0x8000
    x = r.x
    slot = x & 0x7FFF
    mask = 0
    for k in range(16):
        if s16(th[k]) > slot:
            mask |= (1 << k)
    mask |= 0x10000
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = th[sym] if sym >= 0 else 0
    hi = th[ctz]
    x = ((slot - lo) + ((hi - lo) & 0xFFFF) * (x >> 15)) & 0xFFFFFFFF
    r.x = x
    r.renorm()
    wa = (A[aw + ctz] - A[aw + ctz - 1]) & 0xFFFF
    wb = (B[bw + ctz] - B[bw + ctz - 1]) & 0xFFFF
    neww = (w - (w >> 4)) & 0xFFFF
    if wb <= wa:
        neww = (neww + 0xFFF) & 0xFFFF
    row = tgt[sym]
    for k in range(16):
        oa = A[aw + k]
        ob = B[bw + k]
        da = s16((row[k] - oa) & 0xFFFF)
        db = s16((row[k] - ob) & 0xFFFF)
        A[aw + k] = (oa + (da >> shift)) & 0xFFFF
        B[bw + k] = (ob + (db >> shift)) & 0xFFFF
    return sym, ctz, neww

# ---- DXT colour helpers (state 2 table-A records and state 3) ----

def _dec7_10e0(r, mv, byte_off):
    """7-symbol adaptive CDF, 8 stored shorts, target 0x1400010e0, shift 6."""
    x = r.x
    slot = x & 0x7FFF
    wi = byte_off >> 1
    mask = 0
    for k in range(8):
        if s16(mv[wi + k]) > slot:
            mask |= 1 << k
    m = (mask | (mask << 8)) + 0x80
    ctz = (m & -m).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    delta = (hi - lo) & 0xFFFFFFFF
    xnew = ((slot - lo) + delta * (x >> 15)) & 0xFFFFFFFF
    r.x = xnew
    r.renorm()
    row = TGT7_10E0[sym] if sym >= 0 else TGT7_10E0[7]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 6)) & 0xFFFF
    return sym, lo, hi

def _dec8_11a0(r, mv, byte_off):
    """8-symbol adaptive CDF, 9 stored shorts (sentinel fixed), target 0x1400011a0, shift 6."""
    x = r.x
    slot = x & 0x7FFF
    wi = byte_off >> 1
    mask = 0
    for k in range(8):
        if s16(mv[wi + k]) > slot:
            mask |= 1 << k
    m = (mask | (mask << 8)) + 0x100
    ctz = (m & -m).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    delta = (hi - lo) & 0xFFFFFFFF
    xnew = ((slot - lo) + delta * (x >> 15)) & 0xFFFFFFFF
    r.x = xnew
    r.renorm()
    row = TGT8_11A0[sym] if sym >= 0 else TGT8_11A0[0]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 6)) & 0xFFFF
    return sym, lo, hi

def _dec32_1260(r, mv, byte_off):
    """32-symbol adaptive CDF, 33 stored shorts (sentinel fixed), target 0x140001260, shift 7."""
    x = r.x
    slot = x & 0x7FFF
    wi = byte_off >> 1
    mask = 0
    for k in range(32):
        if s16(mv[wi + k]) > slot:
            mask |= 1 << k
    if mask == 0:
        sym = 31
        ctz = 32
    else:
        ctz = (mask & -mask).bit_length() - 1
        sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + sym + 1] if sym >= 0 else mv[wi]
    if mask == 0:
        hi = mv[wi + 32]
    delta = (hi - lo) & 0xFFFFFFFF
    xnew = ((slot - lo) + delta * (x >> 15)) & 0xFFFFFFFF
    r.x = xnew
    r.renorm()
    row = TGT32_1260[sym]
    for k in range(32):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 7)) & 0xFFFF
    return sym, lo, hi

def _dec4_2d40(r, mv, byte_off):
    """4-symbol adaptive CDF, 8 stored shorts, target 0x140002d40, shift 7.
    Returns (symbol 0..3, lo, hi)."""
    x = r.x
    slot = x & 0x7FFF
    wi = byte_off >> 1
    mask = 0
    for k in range(8):
        if s16(mv[wi + k]) > slot:
            mask |= 1 << k
    m = (mask | (mask << 8)) + 0x10
    ctz = (m & -m).bit_length() - 1
    sym = ctz - 1
    lo = mv[wi + sym] if sym >= 0 else 0
    hi = mv[wi + ctz]
    delta = (hi - lo) & 0xFFFFFFFF
    xnew = ((slot - lo) + delta * (x >> 15)) & 0xFFFFFFFF
    r.x = xnew
    r.renorm()
    row = TGT4_2D40[sym] if sym >= 0 else TGT4_2D40[0]
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 7)) & 0xFFFF
    return sym, lo, hi

# ---- state 2/3 fixed small helpers (FUN_140032fe0 / 2f90 / 2f20) ----

def _colors_fe0(w0, w1):
    g0 = (w0 >> 5) & 0x3F
    g1 = (w1 >> 5) & 0x3F
    cand = [0, 0, 0, 0]
    cand[0] = g0
    cand[1] = g1
    if w1 < w0:
        cand[2] = ((g1 + g0 * 2) * 0x56 >> 8) & 0xFF
        cand[3] = ((g0 + g1 * 2) * 0x56 >> 8) & 0xFF
        order = 0x01020003 if g0 >= g1 else 0x02010300
    else:
        cand[3] = 0
        cand[2] = (g0 + g1) >> 1
        order = 0x00020103 if g0 >= g1 else 0x00020301
    return abs(g0 - g1), cand, order

def _colors_f90(w0, w1):
    g0 = (w0 >> 5) & 0x3F
    g1 = (w1 >> 5) & 0x3F
    cand = [0, 0, 0, 0]
    cand[0] = g0
    cand[1] = g1
    if w1 < w0:
        cand[2] = ((g1 + g0 * 2) * 0x56 >> 8) & 0xFF
        cand[3] = ((g0 + g1 * 2) * 0x56 >> 8) & 0xFF
    else:
        cand[2] = (g0 + g1) >> 1
        cand[3] = 0
    return cand

def _nearest4(cand, target):
    best = abs(cand[0] - target)
    idx = 0
    d = abs(cand[1] - target)
    if d < best:
        idx = 1
        best = d
    d = abs(cand[2] - target)
    if d < best:
        idx = 2
        best = d
    d = abs(cand[3] - target)
    if d < best:
        idx = 3
    return idx

# ---- table-A colour endpoint model update helpers ----

def _upd7(mv, byte_off, sym):
    row = TGT7_10E0[sym]
    wi = byte_off >> 1
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 6)) & 0xFFFF

def _upd8(mv, byte_off, sym):
    row = TGT8_11A0[sym]
    wi = byte_off >> 1
    for k in range(8):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 6)) & 0xFFFF

def _upd32(mv, byte_off, sym):
    row = TGT32_1260[sym]
    wi = byte_off >> 1
    for k in range(32):
        old = mv[wi + k]
        d = s16((row[k] - old) & 0xFFFF)
        mv[wi + k] = (old + (d >> 7)) & 0xFFFF

def _price_diff(lo, hi):
    idx = (((hi - lo) & 0xFFFFFFFF) >> 2)
    return PRICE_TABLE[idx]

def _price_at(mv, byte_off, sym):
    wi = byte_off >> 1
    lo = mv[wi + sym]
    hi = mv[wi + sym + 1]
    return _price_diff(lo, hi)

def _expand565(v):
    return (((v & 0xF800) << 5) | ((v * 8) & 0x3F00) | (v & 0x1F))

def _rgb565_from_E(e):
    return ((e >> 16 & 0x1F) << 11) | ((e >> 8 & 0x3F) << 5) | (e & 0x1F)

def _interp_pack(v):
    r = 0
    for i in range(4):
        r |= (((((v >> (8 * i)) & 0xFF) * 0x56) >> 8) & 0xFF) << (8 * i)
    return r

def _rec0_features(ctx):
    prev0 = ctx['prev0']
    prev1 = ctx['prev1']
    sel_max = ctx['sel_max']
    sel_min = ctx['sel_min']
    q1 = (sel_max << 32) | prev0
    q2 = (sel_min << 32) | prev1
    tb = []
    for i in range(8):
        d = ((q1 >> (8 * i)) - (q2 >> (8 * i))) & 0xFF
        tb.append((255 - d) if d >= 128 else d)
    A = (tb[0] | tb[1] | tb[2] | tb[3]).bit_length()
    B = tb[5].bit_length()
    C = ((((sel_max + sel_min) & 0xFFFFFFFF) >> 9) & 0x3F).bit_length()
    return A, B, C

def _zz_code(out_byte, sel_byte, bits):
    mod = 1 << bits
    d = (out_byte - sel_byte) % mod
    if d >= mod // 2:
        d -= mod
    return (2 * d if d >= 0 else -2 * d - 1) & 0xFF

def _rec0_decode(r, ctx, m70, with_price):
    A, B, C = _rec0_features(ctx)
    base1 = A * 0x80 + B * 0x10 + C * 0x400
    price = 0
    sym0, lo, hi = _dec7_10e0(r, m70, base1)
    if with_price:
        price += _price_diff(lo, hi)
    acc_lo = 0
    if sym0 != 0:
        base = 0x1C00 + (sym0 - 1) * 0x480
        prev = 0
        for j in range(sym0):
            off = base + j * 0x90 + prev * 0x12
            sy, lo, hi = _dec8_11a0(r, m70, off)
            if with_price:
                price += _price_diff(lo, hi)
            acc_lo = (A4_TABLE[sy] + acc_lo * 2) & 0xFFFFFFFF
            prev = sy
    base2 = base1 + sym0 * 0x2000 + 0x3700
    sym1, lo, hi = _dec7_10e0(r, m70, base2)
    if with_price:
        price += _price_diff(lo, hi)
    acc_hi = 0
    if sym1 != 0:
        base = 0x11700 + (sym1 - 1) * 0x480
        prev = 0
        for j in range(sym1):
            off = base + j * 0x90 + prev * 0x12
            sy, lo, hi = _dec8_11a0(r, m70, off)
            if with_price:
                price += _price_diff(lo, hi)
            acc_hi = (A4_TABLE[sy] + acc_hi * 2) & 0xFFFFFFFF
            prev = sy
    # zigzag-decode accumulators and add to selected endpoints
    out = []
    for i, (acc_byte, sel_byte, mask) in enumerate((
            ((acc_lo >> 0) & 0xFF, ctx['sel_max'] & 0xFF, 0x1F),
            ((acc_lo >> 8) & 0xFF, (ctx['sel_max'] >> 8) & 0xFF, 0x3F),
            ((acc_lo >> 16) & 0xFF, (ctx['sel_max'] >> 16) & 0xFF, 0x1F),
            (0, 0, 0),
            ((acc_hi >> 0) & 0xFF, ctx['sel_min'] & 0xFF, 0x1F),
            ((acc_hi >> 8) & 0xFF, (ctx['sel_min'] >> 8) & 0xFF, 0x3F),
            ((acc_hi >> 16) & 0xFF, (ctx['sel_min'] >> 16) & 0xFF, 0x1F),
            (0, 0, 0))):
        if mask == 0:
            out.append(0)
        else:
            d = (acc_byte >> 1) if (acc_byte & 1) == 0 else -((acc_byte + 1) >> 1)
            out.append((sel_byte + d) & mask)
    ctx['out0'] = out[0] | (out[1] << 8) | (out[2] << 16)
    ctx['out1'] = out[4] | (out[5] << 8) | (out[6] << 16)
    return price

def _rec0_cost(ctx, m70):
    A, B, C = _rec0_features(ctx)
    sel_max = ctx['sel_max']
    sel_min = ctx['sel_min']
    out0 = ctx['out0']
    out1 = ctx['out1']
    code0 = (_zz_code(out0 & 0xFF, sel_max & 0xFF, 5) |
             (_zz_code((out0 >> 8) & 0xFF, (sel_max >> 8) & 0xFF, 6) << 8) |
             (_zz_code((out0 >> 16) & 0xFF, (sel_max >> 16) & 0xFF, 5) << 16))
    code1 = (_zz_code(out1 & 0xFF, sel_min & 0xFF, 5) |
             (_zz_code((out1 >> 8) & 0xFF, (sel_min >> 8) & 0xFF, 6) << 8) |
             (_zz_code((out1 >> 16) & 0xFF, (sel_min >> 16) & 0xFF, 5) << 16))
    D = ((code0 & 0xFF) | ((code0 >> 8) & 0xFF) | ((code0 >> 16) & 0xFF)).bit_length()
    E = ((code1 & 0xFF) | ((code1 >> 8) & 0xFF) | ((code1 >> 16) & 0xFF)).bit_length()
    base1 = A * 0x80 + B * 0x10 + C * 0x400
    total = _price_at(m70, base1, D)
    _upd7(m70, base1, D)
    if D != 0:
        base = 0x1C00 + (D - 1) * 0x480
        prev = 0
        for j in range(D):
            bitpos = D - 1 - j
            idx = 4 * ((code0 >> bitpos) & 1) + 2 * ((code0 >> (bitpos + 8)) & 1) + \
                  ((code0 >> (bitpos + 16)) & 1)
            off = base + j * 0x90 + prev * 0x12
            total += _price_at(m70, off, idx)
            _upd8(m70, off, idx)
            prev = idx
    base2 = base1 + D * 0x2000 + 0x3700
    total += _price_at(m70, base2, E)
    _upd7(m70, base2, E)
    if E != 0:
        base = 0x11700 + (E - 1) * 0x480
        prev = 0
        for j in range(E):
            bitpos = E - 1 - j
            idx = 4 * ((code1 >> bitpos) & 1) + 2 * ((code1 >> (bitpos + 8)) & 1) + \
                  ((code1 >> (bitpos + 16)) & 1)
            off = base + j * 0x90 + prev * 0x12
            total += _price_at(m70, off, idx)
            _upd8(m70, off, idx)
            prev = idx
    return total

def _rec1_decode(r, ctx, m70, with_price):
    price = 0
    A = ((((ctx['sel_max'] + ctx['sel_min']) & 0xFFFFFFFF) >> 17)).bit_length()
    B = (ctx['prev0'] & 0xFF).bit_length()
    off = 0x13200 + A * 0x42 + B * 0x210
    b0, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x15480 + b0 * 0x12
    g1, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x14280 + b0 * 0x12 + g1 * 0x240
    g2, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    green = g1 * 8 + g2
    off = 0x156c0 + b0 * 0x1080 + green * 0x42
    r0, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    out0 = b0 | (green << 8) | (r0 << 16)

    p1b = ctx['prev1'] & 0xFF
    off = 0x366c0 + p1b * 0x42
    b1, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x38100 + b1 * 0x12
    h1, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x36F00 + b1 * 0x12 + h1 * 0x240
    h2, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    green1 = h1 * 8 + h2
    off = 0x38340 + b1 * 0x1080 + green1 * 0x42
    r1, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    out1 = b1 | (green1 << 8) | (r1 << 16)
    ctx['out0'] = out0
    ctx['out1'] = out1
    return price

def _rec1_cost(ctx, m70):
    sel_max = ctx['sel_max']
    sel_min = ctx['sel_min']
    out0 = ctx['out0']
    out1 = ctx['out1']
    A = ((((sel_max + sel_min) & 0xFFFFFFFF) >> 17)).bit_length()
    B = (ctx['prev0'] & 0xFF).bit_length()
    base = 0x13200 + A * 0x42 + B * 0x210
    blue = out0 & 0xFF
    total = _price_at(m70, base, blue)
    _upd32(m70, base, blue)
    off = 0x15480 + blue * 0x12
    gh = (out0 >> 11) & 7
    total += _price_at(m70, off, gh)
    _upd8(m70, off, gh)
    off2 = 0x14280 + blue * 0x12 + gh * 0x240
    gl = (out0 >> 8) & 7
    total += _price_at(m70, off2, gl)
    _upd8(m70, off2, gl)
    green = gl + gh * 8
    off = 0x156c0 + blue * 0x1080 + green * 0x42
    red = (out0 >> 16) & 0xFF
    total += _price_at(m70, off, red)
    _upd32(m70, off, red)

    base1 = 0x366c0 + (ctx['prev1'] & 0xFF) * 0x42
    blue1 = out1 & 0xFF
    total += _price_at(m70, base1, blue1)
    _upd32(m70, base1, blue1)
    off = 0x38100 + blue1 * 0x12
    gh1 = (out1 >> 11) & 7
    total += _price_at(m70, off, gh1)
    _upd8(m70, off, gh1)
    off2 = 0x36F00 + blue1 * 0x12 + gh1 * 0x240
    gl1 = (out1 >> 8) & 7
    total += _price_at(m70, off2, gl1)
    _upd8(m70, off2, gl1)
    green1 = gl1 + gh1 * 8
    off = 0x38340 + blue1 * 0x1080 + green1 * 0x42
    red1 = (out1 >> 16) & 0xFF
    total += _price_at(m70, off, red1)
    _upd32(m70, off, red1)
    return total

def _rec2_decode(r, ctx, m70, with_price):
    price = 0
    red_feat0 = (ctx['prev0'] >> 16) & 0xFFFF
    sum_feat = ((ctx['sel_max'] + ctx['sel_min']) & 0xFFFFFFFF) >> 18
    off = 0x59340 + sum_feat * 0x42 + red_feat0 * 0x420
    p0, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x62940 + p0 * 0x12
    g1, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x61740 + p0 * 0x12 + g1 * 0x240
    g2, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    green = g1 * 8 + g2
    off = 0x62B80 + p0 * 0x1080 + green * 0x42
    b0, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    out0 = (p0 << 16) | (green << 8) | b0

    red_feat1 = (ctx['prev1'] >> 16) & 0xFFFF
    off = 0x83B80 + red_feat1 * 0x42
    p1, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x855C0 + p1 * 0x12
    h1, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    off = 0x843C0 + p1 * 0x12 + h1 * 0x240
    h2, lo, hi = _dec8_11a0(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    green1 = h1 * 8 + h2
    off = 0x85800 + p1 * 0x1080 + green1 * 0x42
    b1, lo, hi = _dec32_1260(r, m70, off)
    if with_price:
        price += _price_diff(lo, hi)
    out1 = (p1 << 16) | (green1 << 8) | b1
    ctx['out0'] = out0
    ctx['out1'] = out1
    return price

def _rec2_cost(ctx, m70):
    sel_max = ctx['sel_max']
    sel_min = ctx['sel_min']
    out0 = ctx['out0']
    out1 = ctx['out1']
    red_feat0 = (ctx['prev0'] >> 16) & 0xFFFF
    sum_feat = ((sel_max + sel_min) & 0xFFFFFFFF) >> 18
    base = 0x59340 + sum_feat * 0x42 + red_feat0 * 0x420
    red = (out0 >> 16) & 0xFF
    total = _price_at(m70, base, red)
    _upd32(m70, base, red)
    off = 0x62940 + red * 0x12
    gh = (out0 >> 11) & 7
    total += _price_at(m70, off, gh)
    _upd8(m70, off, gh)
    off2 = 0x61740 + red * 0x12 + gh * 0x240
    gl = (out0 >> 8) & 7
    total += _price_at(m70, off2, gl)
    _upd8(m70, off2, gl)
    green = gl + gh * 8
    off = 0x62B80 + red * 0x1080 + green * 0x42
    blue = out0 & 0xFF
    total += _price_at(m70, off, blue)
    _upd32(m70, off, blue)

    red_feat1 = (ctx['prev1'] >> 16) & 0xFFFF
    base1 = 0x83B80 + red_feat1 * 0x42
    red1 = (out1 >> 16) & 0xFF
    total += _price_at(m70, base1, red1)
    _upd32(m70, base1, red1)
    off = 0x855C0 + red1 * 0x12
    gh1 = (out1 >> 11) & 7
    total += _price_at(m70, off, gh1)
    _upd8(m70, off, gh1)
    off2 = 0x843C0 + red1 * 0x12 + gh1 * 0x240
    gl1 = (out1 >> 8) & 7
    total += _price_at(m70, off2, gl1)
    _upd8(m70, off2, gl1)
    green1 = gl1 + gh1 * 8
    off = 0x85800 + red1 * 0x1080 + green1 * 0x42
    blue1 = out1 & 0xFF
    total += _price_at(m70, off, blue1)
    _upd32(m70, off, blue1)
    return total

# ============================================================================
# Section 3: model buffer templates
# ============================================================================

def _pack16(vals):
    return struct.pack('<%dH' % len(vals), *[v & 0xFFFF for v in vals])

MODEL16_BYTES = _pack16(list(TPL16) + [0x8000])
PAIR16_BYTES = MODEL16_BYTES * 2
MODEL8_BYTES = _pack16(list(TPL8) + [0x8000])
PAIR8_BYTES = MODEL8_BYTES * 2
BIN2000_BYTES = _pack16([0x2000] * 16)
BIN8000_BYTES = _pack16([0x8000] * 16)

def fill_pat(buf, off, pat, count, end=None):
    data = pat * count
    buf[off:off + len(data)] = data
    if end is not None:
        assert off + len(data) == end, (hex(off), len(data), hex(end))
    return off + len(data)

def build_b50_template():
    buf = bytearray(0xE5FE8)
    off = 0
    off = fill_pat(buf, off, BIN2000_BYTES, 0x92, 0x1240)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x248, 0xAD60)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x400, 0x1BD60)
    off = fill_pat(buf, off, BIN8000_BYTES, 0x40, 0x1C560)
    base = off
    off = fill_pat(buf, off, PAIR8_BYTES, 0x24, base + 0x510)
    off = fill_pat(buf, off, MODEL8_BYTES, 1)
    off = fill_pat(buf, off, PAIR8_BYTES, 584, base + 22338)
    off = fill_pat(buf, off, BIN2000_BYTES, 73, base + 24674)
    off = fill_pat(buf, off, PAIR16_BYTES, 17, base + 25830)
    off = fill_pat(buf, off, BIN8000_BYTES, 1, base + 25862)
    off = fill_pat(buf, off, PAIR16_BYTES, 16, base + 26950)
    off = fill_pat(buf, off, PAIR16_BYTES, 256, base + 44358)
    off = fill_pat(buf, off, BIN2000_BYTES, 32, base + 45382)
    off = fill_pat(buf, off, PAIR16_BYTES, 584, base + 85094)
    off = fill_pat(buf, off, MODEL16_BYTES, 16, base + 85638)
    off = fill_pat(buf, off, PAIR16_BYTES, 17, base + 86794)
    off = fill_pat(buf, off, BIN8000_BYTES, 1, base + 86826)
    off = fill_pat(buf, off, PAIR16_BYTES, 16, base + 87914)
    off = fill_pat(buf, off, PAIR16_BYTES, 256, base + 105322)
    off = fill_pat(buf, off, BIN2000_BYTES, 32, 0x364CA)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x248, 0x3FFEA)
    off = fill_pat(buf, off, PAIR8_BYTES, 0x490, 0x4A42A)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x2480, 0xE562A)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x24, 0xE5FBA)
    off = fill_pat(buf, off, MODEL16_BYTES, 1, 0xE5FDC)
    struct.pack_into('<3H', buf, 0xE5FE0, 0x2000, 0x6000, 0)
    return buf

def build_b58_template():
    buf = bytearray(0x1B96C0)
    off = 0
    off = fill_pat(buf, off, PAIR16_BYTES, 0x920, 0x26C80)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x2480, 0xC1E80)
    off = fill_pat(buf, off, BIN8000_BYTES, 0x1240, 0xE6680)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x490, 0xF9CC0)
    off = fill_pat(buf, off, PAIR16_BYTES, 0x2480, 0x194EC0)
    off = fill_pat(buf, off, BIN8000_BYTES, 0x1240, 0x1B96C0)
    return buf

TPL16_BYTES = _pack16(list(TPL16))          # 32 bytes
TPL8_BYTES = _pack16(list(TPL8))            # 16 bytes
TPL32_BYTES = _pack16(list(TPL32))          # 64 bytes
TPL7_BYTES = _pack16(list(TPL7))            # 16 bytes (7 thresholds + sentinel)
TPL9_BYTES = _pack16(list(TPL9))            # 32 bytes (16 words)
TPL2D_BYTES = _pack16([0, 0x2000, 0x4000, 0x6000, 0x8000, 0, 0, 0])  # 16 bytes
MODEL32_BYTES = TPL32_BYTES + _pack16([0x8000])  # 66 bytes
PAIR32_BYTES = MODEL32_BYTES * 2              # 0x84
BIN4000_BYTES = _pack16([0x4000] * 16)      # 32 bytes

def build_b70_template():
    buf = bytearray(0x2A7C00)
    def f(off, pat, cnt, end):
        o = fill_pat(buf, off, pat, cnt)
        assert o == end, (hex(off), hex(o), hex(end))
        return o
    f(0x000000, TPL7_BYTES, 0xE0 * 2, 0x001C00)
    f(0x001C00, PAIR8_BYTES, 0xC0, 0x003700)
    f(0x003700, TPL7_BYTES, 0x700 * 2, 0x011700)
    f(0x011700, PAIR8_BYTES, 0xC0, 0x013200)
    f(0x013200, PAIR32_BYTES, 0x20, 0x014280)
    f(0x014280, PAIR8_BYTES, 0x90, 0x0156C0)
    f(0x0156C0, PAIR32_BYTES, 0x400, 0x0366C0)
    f(0x0366C0, PAIR32_BYTES, 0x10, 0x036F00)
    f(0x036F00, PAIR8_BYTES, 0x90, 0x038340)
    f(0x038340, PAIR32_BYTES, 0x400, 0x059340)
    f(0x059340, PAIR32_BYTES, 0x100, 0x061740)
    f(0x061740, PAIR8_BYTES, 0x90, 0x062B80)
    f(0x062B80, PAIR32_BYTES, 0x400, 0x083B80)
    f(0x083B80, PAIR32_BYTES, 0x10, 0x0843C0)
    f(0x0843C0, PAIR8_BYTES, 0x90, 0x085800)
    f(0x085800, PAIR32_BYTES, 0x400, 0x0A6800)
    f(0x0A6800, TPL2D_BYTES, 0x920 * 2, 0x0B8C00)
    f(0x0B8C00, TPL9_BYTES, 0x28 * 2, 0x0B9600)
    f(0x0B9600, TPL9_BYTES, 1, 0x0B9620)
    f(0x0B9620, BIN2000_BYTES, 0x240, 0x0BDE20)
    f(0x0BDE20, PAIR16_BYTES, 0x880, 0x0E2020)
    f(0x0E2020, BIN4000_BYTES, 1, 0x0E2040)
    f(0x0E2040, PAIR16_BYTES, 0x1100, 0x12A440)
    f(0x12A440, BIN4000_BYTES, 2, 0x12A480)
    f(0x12A480, PAIR16_BYTES, 0x880, 0x14E680)
    f(0x14E680, PAIR16_BYTES, 0x440, 0x160780)
    f(0x160780, PAIR16_BYTES, 0x1100, 0x1A8B80)
    f(0x1A8B80, PAIR16_BYTES, 0x1100, 0x1F0F80)
    f(0x1F0F80, PAIR8_BYTES, 0x4220, 0x285C00)
    f(0x285C00, PAIR16_BYTES, 0x800, 0x2A7C00)
    return buf

def build_b78_template():
    buf = bytearray(0x207800)
    # header zeros at 0..0x38 already
    def f(off, pat, cnt, end):
        o = fill_pat(buf, off, pat, cnt)
        assert o == end, (hex(off), hex(o), hex(end))
        return o
    f(0x000038, PAIR16_BYTES, 0x800, 0x022038)
    f(0x022038, TPL9_BYTES, 0x48 * 2, 0x023238)
    f(0x023238, BIN8000_BYTES, 0x40, 0x023A38)
    # raw16 base 0x23a38 (qword zero + rec headers 0x30 zero already) : 2 sections
    for i in range(2):
        f(0x023A38 + 0x38 + i * 0x22030, PAIR16_BYTES, 0x800,
          0x023A38 + 0x38 + i * 0x22030 + 0x22000)
    f(0x067AA0, TPL9_BYTES, 0x90 * 2, 0x069EA0)
    f(0x069EA0, BIN8000_BYTES, 0x400, 0x071EA0)
    # raw24 base 0x71ea0 : 3 sections
    for i in range(3):
        f(0x071EA0 + 0x38 + i * 0x22030, PAIR16_BYTES, 0x800,
          0x071EA0 + 0x38 + i * 0x22030 + 0x22000)
    f(0x0D7F38, TPL9_BYTES, 0x120 * 2, 0x0DC738)
    f(0x0DC738, PAIR8_BYTES, 0x800, 0x0EE738)
    # raw32 base 0xee738 : 4 sections
    for i in range(4):
        f(0x0EE738 + 0x38 + i * 0x22030, PAIR16_BYTES, 0x800,
          0x0EE738 + 0x38 + i * 0x22030 + 0x22000)
    f(0x176800, TPL9_BYTES, 0x240 * 2, 0x17F800)
    f(0x17F800, PAIR16_BYTES, 0x2000, 0x207800)
    return buf

def build_b90_template():
    buf = bytearray(0x4A5C)
    buf[0:0x10] = _pack16([0x4000] * 8)
    buf[0x10:0x30] = _pack16(TPL16)
    struct.pack_into('<H', buf, 0x30, 0x8000)
    buf[0x32:0x52] = _pack16(TPL16)
    struct.pack_into('<H', buf, 0x52, 0x8000)
    for T in (0x54, 0x1900, 0x31AC):
        buf[T + 0x0C:T + 0x2C] = _pack16([0x4000] * 16)
        buf[T + 0x2C:T + 0x46C] = MODEL16_BYTES * 32
        buf[T + 0x46C:T + 0x8AC] = MODEL16_BYTES * 32
        buf[T + 0x8AC:T + 0x18AC] = _pack16([0x4000] * (32 * 64))
    return buf

_TEMPLATES = {}
def get_template(name):
    t = _TEMPLATES.get(name)
    if t is None:
        if name == 'b50': t = build_b50_template()
        elif name == 'b58': t = build_b58_template()
        elif name == 'b70': t = build_b70_template()
        elif name == 'b78': t = build_b78_template()
        elif name == 'b90': t = build_b90_template()
        else: raise KeyError(name)
        _TEMPLATES[name] = t
    return t

class ModelBuffer:
    __slots__ = ('buf', 'u16')
    def __init__(self, template):
        self.buf = bytearray(template)
        self.u16 = memoryview(self.buf).cast('H')
    def reset(self, template):
        self.buf[:] = template

# ============================================================================
# Section 4: chunk header decoder
# ============================================================================

class ChunkHeaderDecoder:
    def __init__(self, template_b90):
        self.M = ModelBuffer(template_b90)
        self.m16 = self.M.u16
        self.flagctx = 0
        self.prev_type = 0
        self.r = None

    def reset(self, template_b90):
        self.M.reset(template_b90)
        self.flagctx = 0
        self.prev_type = 0

    def start_stream(self, H):
        if len(H) < 4:
            raise DecodeError("H stream too short")
        self.r = Rans(struct.unpack_from('<I', H, 0)[0], H, 4)

    def _val(self, T):
        r = self.r
        m16 = self.m16
        buf = self.M.buf
        st = buf[T + 8]
        bit = r.bin(m16, T + 0x0C + st * 2, 15, 4)
        st = ((st << 1) | bit) & 3
        buf[T + 8] = st
        if bit == 0:
            buf[T + 10] = 0
            return 0
        row = buf[T + 10]
        sym, _ = decode_sym16(r, m16, T + 0x2C + row * 0x22, TGT16_2980, 5)
        if sym == 15:
            s2, _ = decode_sym16(r, m16, T + 0x46C + row * 0x22, TGT16_2980, 5)
            exp = 15 + s2
        else:
            exp = sym
        node = 1
        acc = 1
        poff = T + 0x8AC + exp * 0x80
        for _ in range(exp):
            b = r.bin(m16, poff + node * 2, 15, 4)
            node = (b + 2 * node) & 0x3F
            acc = b + 2 * acc
        buf[T + 10] = (exp + 1) & 0xFF
        return acc

    def decode_chunk(self):
        r = self.r
        m16 = self.m16
        bit = r.bin(m16, self.flagctx * 2, 15, 5)
        if bit == 0:
            self.flagctx = 0
            s1, _ = decode_sym16(r, m16, 0x10, TGT16_2980, 5)
            if s1 < 15:
                typ = A6A7[s1]
            else:
                s2, _ = decode_sym16(r, m16, 0x32, TGT16_2980, 5)
                typ = A6B7[s2]
        else:
            self.flagctx = 1
            typ = self.prev_type
        self.prev_type = typ
        A = self._val(0x54)
        if typ == 0x3F:
            B = A
            C = 0
        else:
            B = self._val(0x1900)
            if typ < 0x10 and A6C7[typ] != 0:
                C = self._val(0x31AC)
            else:
                C = 0
        return typ, A, B, C

# ============================================================================
# Section 5: LZ helper decoders
# ============================================================================

def decode_length(r, m16, off4, off5):
    s1, _ = decode_sym16(r, m16, off4, TGT16_1F00, 6)
    if s1 < 8:
        return s1
    s2, _ = decode_sym16(r, m16, off5, TGT16_1F00, 6)
    base, bits = LEN_CODE_TABLE[s2]
    res = s1 + base
    if bits > 3:
        res += r.low_bits(bits - 3) * 8
    return res

def decode_dist_tail(r, m16, base_off, slot):
    base_val, bitlen = DIST_CODE_TABLE[slot]
    val = base_val
    extra = 0
    if bitlen >= 6:
        extra, _ = decode_sym16(r, m16, base_off + 0x4A4 + slot * 0x22, TGT16_1F00, 6)
        sh = 5 if bitlen < 9 else (bitlen - 4)
        val += extra << sh
        if bitlen >= 10:
            raw = r.low_bits(bitlen - 9)
            val += raw << 5
    s3, _ = decode_sym16(r, m16, base_off + 0x8E4 + extra * 0x440 + slot * 0x22, TGT16_1C00, 7)
    bit = r.bin(m16, base_off + 0x4CE4 + extra * 0x40 + slot * 2, 14, 5)
    return val + s3 * 2 + bit

def decode_dist2(r, m16, state, model_state, rep0_dist, cm):
    base_off = 0x225C2
    bl = rep0_dist.bit_length()
    a_off = base_off
    b_off = base_off + 0x44 + bl * 0x22
    w_off = base_off + 0x484 + model_state * 2
    if cm:
        w = m16[w_off >> 1]
        slot, ctz, neww = decode_sym_mixed16(r, m16, a_off, m16, b_off, w, TGT16_2980, 5)
        m16[w_off >> 1] = neww
    else:
        slot, _ = decode_sym16(r, m16, a_off, TGT16_2980, 5)
    return decode_dist_tail(r, m16, base_off, slot)

def decode_dist3(r, m16, state, model_state, rep0_dist, cm):
    base_off = 0x313E6
    bl = rep0_dist.bit_length()
    a_off = base_off
    b_off = base_off + 0x44 + bl * 0x22
    w_off = base_off + 0x484 + model_state * 2
    if cm:
        w = m16[w_off >> 1]
        sym, ctz, neww = decode_sym_mixed16(r, m16, a_off, m16, b_off, w, TGT16_2980, 5)
        m16[w_off >> 1] = neww
    else:
        sym, _ = decode_sym16(r, m16, a_off, TGT16_2980, 5)
    if sym == 15:
        s2, _ = decode_sym16(r, m16, base_off + 0x22, TGT16_2980, 5)
        slot = 15 + s2
    else:
        slot = sym
    return decode_dist_tail(r, m16, base_off, slot)

# ============================================================================
# Section 5b: ldmf (long-distance match finder) blob and descriptor machine
# ============================================================================

def _ldmf_build_model():
    """Build ldmf model buffer (0x128a14 bytes) per 0x14003d330 layout."""
    M = bytearray(0x128A14)
    B16_4000 = _pack16([0x4000] * 8)
    R32 = _pack16(list(TPL32))
    R16 = _pack16(list(TPL16))
    M16 = _pack16(list(TPL16) + [0x8000])
    M32 = _pack16(list(TPL32) + [0x8000])
    def put(o, data):
        M[o:o + len(data)] = data
    def fill16(o, nwords, val):
        M[o:o + 2 * nwords] = _pack16([val] * nwords)
    fill16(0, 24, 0x2000)
    for B in (0x20, 0x612F0, 0xC25C0):
        put(B, B16_4000)
        base = B + 0x10
        for row in range(0x18):
            for half in range(2):
                o = base + row * 0x84 + half * 0x42
                put(o, R32)
                put(o + 0x40, b'\x00\x80')
        base = B + 0xC70
        for row in range(0x18):
            o = base + row * 0x44
            put(o, M16)
            put(o + 0x22, M16)
        base = B + 0x12D0
        fill16(base, 0x3000 * 0x10, 0x2000)
    put(0x123890, R16)
    put(0x1238B0, b'\x00\x80')
    put(0x1238B2, R16)
    put(0x1238D2, b'\x00\x80')
    for B6 in (0x1238D4, 0x126174):
        fill16(B6, 32, 0x8000)
        for c in range(32):
            o = B6 + 0x40 + c * 0x22
            put(o, M16)
        for s in range(16):
            o = B6 + 0x480 + s * 0x22
            put(o, M16)
        for c in range(256):
            o = B6 + 0x6A0 + c * 0x22
            put(o, M16)
    return M

_LDMF_MODEL_CACHE = None

class LdmfBlobDecoder:
    """Adaptive rANS decoder for the per-thread ldmf blob (0x14002dc90/2eab0/2e630)."""
    def __init__(self):
        global _LDMF_MODEL_CACHE
        if _LDMF_MODEL_CACHE is None:
            _LDMF_MODEL_CACHE = _ldmf_build_model()
        self.M = bytearray(_LDMF_MODEL_CACHE)
        self.rng = 0
        self.ptr = 0
        self.buf = b''

    def load(self, blob):
        if len(blob) < 4:
            raise DecodeError("ldmf blob too short")
        self.buf = blob
        self.rng = struct.unpack_from('<I', blob, 0)[0]
        self.ptr = 4

    def u16(self, off):
        return struct.unpack_from('<H', self.M, off)[0]

    def w16(self, off, val):
        struct.pack_into('<H', self.M, off, val & 0xFFFF)

    def renorm(self, x):
        while x < 0x800000:
            if self.ptr >= len(self.buf):
                raise DecodeError("ldmf rANS underrun")
            x = (x << 8) | self.buf[self.ptr]
            self.ptr += 1
        return x

    def bin15(self, poff, shift):
        p = self.u16(poff)
        x = self.rng
        slot = x & 0x7FFF
        if slot < p:
            x = (x & 0x7FFF) + ((x >> 15) * p)
            self.w16(poff, p + ((0x8000 - p) >> shift))
            self.rng = self.renorm(x)
            return 0
        x = (x - ((x >> 15) * p)) - p
        self.w16(poff, p - (p >> shift))
        self.rng = self.renorm(x)
        return 1

    def bin14(self, poff, shift):
        p = self.u16(poff)
        x = self.rng
        slot = x & 0x3FFF
        if slot < p:
            x = (x & 0x3FFF) + ((x >> 14) * p)
            self.w16(poff, p + ((0x4000 - p) >> shift))
            self.rng = self.renorm(x)
            return 0
        x = (x - ((x >> 14) * p)) - p
        self.w16(poff, p - (p >> shift))
        self.rng = self.renorm(x)
        return 1

    def bin16(self, poff, shift):
        p = self.u16(poff)
        x = self.rng
        slot = x & 0xFFFF
        if slot < p:
            x = (x & 0xFFFF) + ((x >> 16) * p)
            self.w16(poff, p + ((0x10000 - p) >> shift))
            self.rng = self.renorm(x)
            return 0
        x = (x - ((x >> 16) * p)) - p
        self.w16(poff, p - (p >> shift))
        self.rng = self.renorm(x)
        return 1

    def sym16(self, thr_off, tgt, shift):
        x = self.rng
        slot = x & 0x7FFF
        th = [self.u16(thr_off + 2 * i) for i in range(16)]
        bnd = self.u16(thr_off + 0x20)
        mask = 0
        for i in range(16):
            if s16(th[i]) > slot:
                mask |= 1 << i
        mask |= 1 << 16
        k = (mask & -mask).bit_length() - 1
        sym = k - 1
        lo = th[sym] if sym >= 0 else 0
        hi = th[k] if k < 16 else bnd
        x = ((x & 0x7FFF) + (x >> 15) * (hi - lo)) - lo
        row = tgt[sym] if sym >= 0 else tgt[0]
        if sym >= 0:
            for i in range(16):
                d = s16((row[i] - th[i]) & 0xFFFF) >> shift
                self.w16(thr_off + 2 * i, th[i] + d)
        self.rng = self.renorm(x)
        return sym, k

    def sym32(self, thr_off, tgt, shift):
        x = self.rng
        slot = x & 0x7FFF
        th = [self.u16(thr_off + 2 * i) for i in range(32)]
        bnd = self.u16(thr_off + 0x40)
        mask = 0
        for i in range(32):
            if s16(th[i]) > slot:
                mask |= 1 << i
        if mask == 0:
            k = 32
            sym = 31
            lo = th[31]
            hi = bnd
        else:
            k = (mask & -mask).bit_length() - 1
            sym = k - 1
            lo = th[sym] if sym >= 0 else 0
            hi = th[k] if k < 32 else bnd
        x = ((x & 0x7FFF) + (x >> 15) * (hi - lo)) - lo
        if sym >= 0:
            row = tgt[sym]
            for i in range(32):
                d = s16((row[i] - th[i]) & 0xFFFF) >> shift
                self.w16(thr_off + 2 * i, th[i] + d)
        self.rng = self.renorm(x)
        return sym, k

    def bit_tree(self, off, nbits, node_mask):
        val = 1
        node = 1
        x = self.rng
        for _ in range(nbits):
            poff = off + node * 2
            p = self.u16(poff)
            slot = x & 0x3FFF
            if slot < p:
                x = (x & 0x3FFF) + ((x >> 14) * p)
                self.w16(poff, p + ((0x4000 - p) >> 4))
                bit = 0
            else:
                x = (x - ((x >> 14) * p)) - p
                self.w16(poff, p - (p >> 4))
                bit = 1
            x = self.renorm(x)
            self.rng = x
            val = bit + val * 2
            node = (bit + node * 2) & node_mask
        return val

    def f_2dc90(self, base, ctx, node_mask=0xFFF):
        if self.bin15(base + (2 if ctx != 0 else 0), 5) == 0:
            return 0
        sym, _ = self.sym32(base + 0x10 + ctx * 0x42, TGT32_2140, 6)
        if sym == 31:
            s2, k2 = self.sym16(base + 0xC70 + ctx * 0x22, TGT16_2980, 5)
            n = k2 + 0x1E
        else:
            n = sym
        return self.bit_tree(base + 0x12D0 + n * 0x2000, n, node_mask)

    def f_2e160(self, base, ctx, node_mask=0x3FF):
        return self.f_2dc90(base, ctx, node_mask)

    def f_2e630(self, base, ctx):
        if self.bin16(base + ctx * 2, 7) == 0:
            return 0
        s1, _ = self.sym16(base + ctx * 0x22 + 0x40, TGT16_2980, 5)
        baseval, bits = MAP_B[s1]
        iVar25 = baseval
        uVar24 = 0
        if bits > 4:
            s2, _ = self.sym16(base + s1 * 0x22 + 0x480, TGT16_1F00, 6)
            uVar24 = s2
            b21 = max(8, bits)
            iVar25 += s2 << ((b21 + 0x1C) & 0x1F)
            if bits >= 9:
                sh = (bits + 0x18) & 0x1F
                old = self.rng
                self.rng = self.renorm(old >> sh)
                iVar25 += (old & ((1 << sh) - 1)) * 0x10
        off = base + s1 * 0x22 + uVar24 * 0x220 + 0x6A0
        s3, k3 = self.sym16(off, TGT16_1C00, 7)
        return k3 + iVar25

    def f_2eab0(self, thr_off):
        s1, k1 = self.sym16(thr_off, TGT16_1F00, 6)
        x = self.rng
        idx = s1
        if s1 > 0xB:
            s2, _ = self.sym16(thr_off + 0x22, TGT16_1F00, 6)
            idx = s2
            x = self.rng
        if s1 <= 0xB:
            return s1
        baseval, bits = MAP_A[idx]
        val = s1 + baseval
        if bits > 2:
            sh = (bits + 0x1E) & 0x1F
            old = x
            self.rng = self.renorm(old >> sh)
            val += (old & ((1 << sh) - 1)) * 4
        return val

class LdmfState:
    """FUN_14002d170 descriptor state machine + in-memory VM."""
    def __init__(self, dec, f1, f2, f3, f4):
        self.d = dec
        self.hist = [[0, 0, 0] for _ in range(0x10000)]
        self.idx = 0
        self.LD0 = 0
        self.LD1 = 0
        self.LD2 = 0
        self.LD3 = 0
        self.LD6 = 0
        self.tab = bytes(A72E[:24]) + bytes(0x40 - 24)
        self.base = 0
        self.count2 = 0
        self.entries2 = []
        self.best = -1
        self.shift = f4
        self.bucket = [-1] * 0x10000
        self.cnt_values = 0
        self.values = []
        self.vm_used = {}
        self.vm_pages = {}
        self.LD40 = 0
        self.LD41 = 0
        self.run = 0
        self.rep = 0
        self.LD3e = 0
        self.dict_size = 1 << 24
        self.in_call = False
        self.f1, self.f2, self.f3 = f1, f2, f3
        self.max_high = 0
        self.seg_base = 0
        self.max_u24 = 0
        self.max_u24_idx = 0
        self.out = []
        self.cnt_out = 0
        self.consumed = set()

    def vm_alloc(self, length):
        if length == 0:
            return 0
        aligned = max((length + 0xF) & ~0xF, 0x90)
        p = 0
        while True:
            used = self.vm_used.get(p, 0)
            if used + aligned <= 0x800000:
                addr = p * 0x800000 + used
                self.vm_used[p] = used + aligned
                return addr
            p += 1

    def vm_page(self, page):
        pg = self.vm_pages.get(page)
        if pg is None:
            pg = bytearray(0x800000)
            self.vm_pages[page] = pg
        return pg

    def vm_write(self, va, data):
        pos = 0
        n = len(data)
        while pos < n:
            page = va >> 23
            off = va & 0x7FFFFF
            take = min(n - pos, 0x800000 - off)
            self.vm_page(page)[off:off + take] = data[pos:pos + take]
            va += take
            pos += take

    def vm_read(self, va, n):
        out = bytearray(n)
        pos = 0
        while pos < n:
            page = va >> 23
            off = va & 0x7FFFFF
            take = min(n - pos, 0x800000 - off)
            pg = self.vm_pages.get(page)
            if pg is not None:
                out[pos:pos + take] = pg[off:off + take]
            va += take
            pos += take
        return out

    def _begin_call(self):
        self.max_high = self.LD2
        self.max_u24 = self.LD3
        self.seg_base = self.base
        self.max_u24_idx = 0
        self.cnt_out = self.LD3e
        self.in_call = True

    def _finish(self, from_cond):
        if from_cond:
            self.LD2 = self._pending_local58
            self.LD3 = self._pending_u24
        self.LD0 = self.max_high
        total = (self.max_high - self.seg_base) & 0xFFFFFFFFFFFFFFFF
        u18 = self.cnt_out - 1
        self.LD40 = total
        if total != 0:
            vbase = self.vm_alloc(total)
            vid = self.cnt_values
            self.cnt_values += 1
            self.values.append((vbase + ((total & 0xFFFFFFFF) << 40)) & 0xFFFFFFFFFFFFFFFF)
            self.LD41 = vid
            n = max(0, u18)
            best = self.best
            for k in range(n):
                delta, C, local50 = self.out[k]
                packed_lo = ((delta & 0xFFFFFFFF) + ((vid & 0xFFFFFFFF) << 32)) & 0xFFFFFFFFFFFFFFFF
                packed_hi = (C & 0xFFFFFFFF) | (0x80000000 if k == self.max_u24_idx else 0)
                eid = self.count2
                self.count2 += 1
                self.entries2.append({'next': -1, 'val': local50, 'lo': packed_lo, 'hi': packed_hi})
                sh = self.shift & 0x3F
                key = (local50 >> sh) & 0xFFFF
                head = self.bucket[key]
                if head == -1:
                    self.bucket[key] = eid
                    if best == -1 or local50 <= self.entries2[best]['val']:
                        best = eid
                else:
                    if self.entries2[head]['val'] < local50:
                        cur = head
                        prev = -1
                        while cur != -1:
                            if local50 <= self.entries2[cur]['val']:
                                self.entries2[eid]['next'] = cur
                                break
                            prev = cur
                            cur = self.entries2[cur]['next']
                        if prev != -1:
                            self.entries2[prev]['next'] = eid
                        else:
                            self.bucket[key] = eid
                        if best == -1 or local50 <= self.entries2[best]['val']:
                            best = eid
                    else:
                        self.entries2[eid]['next'] = head
                        self.bucket[key] = eid
                        if best == -1 or local50 <= self.entries2[best]['val']:
                            best = eid
            self.best = best
            if len(self.out) > u18:
                last = self.out[u18]
                self.out[0][0] = 0
                self.out[0][1] = last[1]
                self.out[0][2] = last[2]
        self.LD1 = self.entries2[self.best]['val'] if self.best != -1 else 0xFFFFFFFFFFFFFFFF
        self.LD3e = 1
        self.in_call = False
        return 'flush' if from_cond else 'flushcmd'

    def step(self):
        d = self.d
        if not self.in_call:
            self._begin_call()
        idx_cur = self.idx
        flushcmd = False
        if self.run == 0:
            b0 = d.bin14(self.LD6 * 2, 5)
            if b0 == 0:
                prev = (idx_cur - 1) & 0xFFFF
                A = d.f_2e160(0x20, self.hist[prev][0].bit_length(), 0x3FF)
                B = d.f_2dc90(0x20, self.hist[prev][1].bit_length())
                C = d.f_2dc90(0xC25C0, self.hist[prev][2].bit_length())
                self.hist[idx_cur] = [A, B, C]
                self.LD6 = self.tab[self.LD6 + 0]
            else:
                b1 = d.bin14(0x10, 5)
                if b1 == 0:
                    b2 = d.bin14(0x12, 2)
                    if b2 == 1:
                        flushcmd = True
                    else:
                        run = d.f_2eab0(0x123890)
                        self.run = run
                        piv = d.f_2e630(0x1238D4, run.bit_length())
                        self.rep = ~piv
                        src = (idx_cur + self.rep) & 0xFFFF
                        self.hist[idx_cur] = self.hist[src][:]
                        self.LD6 = self.tab[self.LD6 + 8]
                else:
                    prev = (idx_cur - 1) & 0xFFFF
                    A = d.f_2dc90(0x20, self.hist[prev][0].bit_length(), 0x3FF)
                    C = d.f_2dc90(0xC25C0, self.hist[prev][2].bit_length())
                    self.hist[idx_cur][0] = A
                    self.hist[idx_cur][2] = C
                    piv = d.f_2e630(0x126174, 0)
                    src = (idx_cur + ~piv) & 0xFFFF
                    self.hist[idx_cur][1] = self.hist[src][1]
                    self.LD6 = self.tab[self.LD6 + 0x10]
        else:
            self.run -= 1
            src = (idx_cur + self.rep) & 0xFFFF
            self.hist[idx_cur] = self.hist[src][:]
        if flushcmd:
            return self._finish(False)
        old = idx_cur
        self.idx = (old + 1) & 0xFFFF
        A, B, C = self.hist[old]
        new_base = (A + self.base) & 0xFFFFFFFFFFFFFFFF
        self.base = new_base
        local_58 = (C + new_base) & 0xFFFFFFFFFFFFFFFF
        cnt = self.cnt_out
        if cnt == 0:
            newcnt = 1
            self.seg_base = new_base
            self.max_high = local_58
        else:
            newcnt = cnt + 1
        local_50 = (B + new_base + self.dict_size) & 0xFFFFFFFFFFFFFFFF
        u24 = (C + local_50) & 0xFFFFFFFFFFFFFFFF
        if cnt == 0:
            self.max_u24 = u24
        idx_out = self.cnt_out
        while len(self.out) <= idx_out:
            self.out.append([0, 0, 0])
        self.out[idx_out] = [(new_base - self.seg_base) & 0xFFFFFFFF, C, local_50]
        self.cnt_out = newcnt
        self._pending_local58 = local_58
        self._pending_u24 = u24
        flush = (self.max_high <= new_base) or (0x7FFF80 < ((local_58 - self.seg_base) & 0xFFFFFFFFFFFFFFFF))
        if flush:
            return self._finish(True)
        if self.max_high <= local_58:
            self.max_high = local_58
        if self.max_u24 < u24:
            self.max_u24 = u24
            self.max_u24_idx = cnt
        return 'cont'

    def take_match(self, ring, out_sink, cur, dict_bytes, abs_pos):
        """Perform one ldmf match copy at current output position.
        Returns (new_cur, new_abs_pos, last_byte, nbytes)."""
        if self.best < 0:
            return None
        e = self.entries2[self.best]
        C = e['hi'] & 0xFFFF
        delta = e['lo'] & 0xFFFFFFFF
        vid = (e['lo'] >> 32) & 0xFFFFFFFF
        va = (self.values[vid] & 0xFFFFFFFFFF) + delta
        if C > 0:
            data = self.vm_read(va, C)
            for i in range(C):
                ring.write(cur + i, data[i])
            if out_sink is not None:
                out_sink.extend(data)
            last = data[C - 1]
            cur = (cur + C) % dict_bytes
        else:
            last = None
        abs_pos += C
        # advance best to next chain entry / next bucket
        nxt = e['next']
        if nxt >= 0:
            self.best = nxt
        else:
            key = (e['val'] >> (self.shift & 0x3F)) & 0xFFFF
            best = -1
            for k in range(key + 1, 0x10000):
                if self.bucket[k] != -1:
                    best = self.bucket[k]
                    break
            self.best = best
        self.LD1 = self.entries2[self.best]['val'] if self.best >= 0 else 0xFFFFFFFFFFFFFFFF
        return cur, abs_pos, last, C

# ============================================================================
# Section 6: ring buffer and main LZ decoder
# ============================================================================

class Ring:
    __slots__ = ('size', 'pages')
    PAGE_SHIFT = 16
    PAGE_SIZE = 65536
    PAGE_MASK = 65535
    def __init__(self, size):
        self.size = size
        self.pages = {}

    def read(self, idx):
        # caller supplies absolute or modulo? We mod here
        idx %= self.size
        pg = self.pages.get(idx >> 16)
        if pg is None:
            return 0
        return pg[idx & 0xFFFF]

    def write(self, idx, val):
        idx %= self.size
        k = idx >> 16
        pg = self.pages.get(k)
        if pg is None:
            pg = bytearray(65536)
            self.pages[k] = pg
        pg[idx & 0xFFFF] = val & 0xFF

    def read_range(self, start, length):
        out = bytearray(length)
        if length <= 0:
            return out
        size = self.size
        pos = start % size
        off = 0
        while off < length:
            pg_idx = pos >> 16
            pg_off = pos & 0xFFFF
            take = min(length - off, 65536 - pg_off)
            pg = self.pages.get(pg_idx)
            if pg is not None:
                out[off:off + take] = pg[pg_off:pg_off + take]
            off += take
            pos = (pos + take) % size
        return out

    def fill(self, start, length, val):
        # fill length bytes starting at start (wrapping modulo size)
        if length <= 0:
            return
        size = self.size
        if length > size:
            length = size  # sane bounds
        pos = start % size
        while length > 0:
            take = min(length, size - pos)
            # split by pages
            while take > 0:
                k = pos >> 16
                off = pos & 0xFFFF
                n = min(take, 65536 - off)
                pg = self.pages.get(k)
                if pg is None:
                    pg = bytearray(65536)
                    self.pages[k] = pg
                pg[off:off + n] = bytes([val]) * n
                pos += n
                take -= n
                length -= n
            pos = 0

# ============================================================================
# Section 5c: DXT5 alpha model helpers (states 0 and 1), agent_alpha
# ============================================================================

ALPHA_TGT9_AA0 = (
    (0,32774,32781,32788,32795,32802,32809,32816,32823,32768,0,0,0,0,0,0),
    (0,7,32781,32788,32795,32802,32809,32816,32823,32768,0,0,0,0,0,0),
    (0,7,14,32788,32795,32802,32809,32816,32823,32768,0,0,0,0,0,0),
    (0,7,14,21,32795,32802,32809,32816,32823,32768,0,0,0,0,0,0),
    (0,7,14,21,28,32802,32809,32816,32823,32768,0,0,0,0,0,0),
    (0,7,14,21,28,35,32809,32816,32823,32768,0,0,0,0,0,0),
    (0,7,14,21,28,35,42,32816,32823,32768,0,0,0,0,0,0),
    (0,7,14,21,28,35,42,49,32823,32768,0,0,0,0,0,0),
    (0,7,14,21,28,35,42,49,56,32768,0,0,0,0,0,0),
)
ALPHA_TGT16_1C00 = (
    (0,32775,32783,32791,32799,32807,32815,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,32783,32791,32799,32807,32815,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,32791,32799,32807,32815,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32799,32807,32815,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,32807,32815,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,32815,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,32823,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,56,32831,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,56,64,32839,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,56,64,72,32847,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,56,64,72,80,32855,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,56,64,72,80,88,32863,32871,32879,32887),
    (0,8,16,24,32,40,48,56,64,72,80,88,96,32871,32879,32887),
    (0,8,16,24,32,40,48,56,64,72,80,88,96,104,32879,32887),
    (0,8,16,24,32,40,48,56,64,72,80,88,96,104,112,32887),
    (0,8,16,24,32,40,48,56,64,72,80,88,96,104,112,120),
)
ALPHA_TGT8_11A0 = (
    (0,32775,32783,32791,32799,32807,32815,32823),
    (0,8,32783,32791,32799,32807,32815,32823),
    (0,8,16,32791,32799,32807,32815,32823),
    (0,8,16,24,32799,32807,32815,32823),
    (0,8,16,24,32,32807,32815,32823),
    (0,8,16,24,32,40,32815,32823),
    (0,8,16,24,32,40,48,32823),
    (0,8,16,24,32,40,48,56),
)

def _pal8(a, b):
    if b < a:
        A = (7,0,6,5,4,3,2,1)
        B = (0,7,1,2,3,4,5,6)
        sc = 36
    else:
        A = (5,0,4,3,2,1,0,0)
        B = (0,5,1,2,3,4,0,0)
        sc = 51
    out = [0]*8
    for j in range(8):
        out[j] = (((a*A[j] + b*B[j]) * sc) >> 8) & 0xFF
    out[0] = a & 0xFF
    out[1] = b & 0xFF
    if b >= a:
        out[6] = 0
        out[7] = 0xFF
    return out

def _perm_ab(a, b):
    # 0x35030 permutation output (8 bytes)
    if b < a:
        return [7,0,6,5,4,3,2,1]
    return [1,6,2,3,4,5,0,7]

def _refl(x, a, b):
    lo = a if a < b else b
    hi = b if a < b else a
    if x >= hi:
        return lo
    if x > lo:
        return a + b - x
    return hi

def _nearest8(pal, target):
    best = -1
    bestd = 0x7FFFFFFF
    for i in range(8):
        d = pal[i] - target
        if d < 0:
            d = -d
        if d < bestd:
            bestd = d
            best = i
    return best

def _rdw(buf, off):
    return buf[off] | (buf[off+1] << 8)

def _wrw(buf, off, v):
    buf[off] = v & 0xFF
    buf[off+1] = (v >> 8) & 0xFF

def _bin_bits(buf, off, r, bits, shift):
    p = _rdw(buf, off)
    tot = 1 << bits
    mask = tot - 1
    x = r.x
    low = x & mask
    high = x >> bits
    if low < p:
        nx = low + high * p
        p2 = p + ((tot - p) >> shift)
        bit = 0
    else:
        nx = x - high * p - p
        p2 = p - (p >> shift)
        bit = 1
    _wrw(buf, off, p2 & 0xFFFF)
    r.x = nx & 0xFFFFFFFF
    r.renorm()
    return bit

def _cdf9(buf, off, r):
    th = [_rdw(buf, off + 2*k) for k in range(10)]
    slot = r.x & 0x7FFF
    mask = 0x200
    for k in range(9):
        v = th[k]
        sv = v - 0x10000 if v >= 0x8000 else v
        if sv > slot:
            mask |= 1 << k
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = th[sym] if sym >= 0 else 0
    hi = th[ctz]
    x = r.x
    nx = ((slot - lo) + (hi - lo) * (x >> 15)) & 0xFFFFFFFF
    row = ALPHA_TGT9_AA0[sym] if sym >= 0 else ALPHA_TGT9_AA0[0]
    for k in range(16):
        old = th[k] if k < 10 else _rdw(buf, off + 2*k)
        d = s16((row[k] - old) & 0xFFFF) >> 6
        nv = (old + d) & 0xFFFF
        _wrw(buf, off + 2*k, nv)
    r.x = nx
    r.renorm()
    return sym, ctz

def _cdf16(buf, off, r, shift, tgt):
    th = [_rdw(buf, off + 2*k) for k in range(16)]
    sent = _rdw(buf, off + 32)
    slot = r.x & 0x7FFF
    mask = 0
    for k in range(16):
        v = th[k]
        sv = v - 0x10000 if v >= 0x8000 else v
        if sv > slot:
            mask |= 1 << k
    mask |= 0x10000
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = th[sym] if sym >= 0 else 0
    hi = th[ctz] if ctz < 16 else sent
    x = r.x
    nx = ((slot - lo) + (hi - lo) * (x >> 15)) & 0xFFFFFFFF
    row = tgt[sym] if sym >= 0 else tgt[0]
    for k in range(16):
        old = th[k]
        d = s16((row[k] - old) & 0xFFFF) >> shift
        nv = (old + d) & 0xFFFF
        th[k] = nv
        _wrw(buf, off + 2*k, nv)
    r.x = nx
    r.renorm()
    return sym, ctz

def _cdf8(buf, off, r):
    th = [_rdw(buf, off + 2*k) for k in range(9)]
    slot = r.x & 0x7FFF
    mask = 0
    for k in range(8):
        v = th[k]
        sv = v - 0x10000 if v >= 0x8000 else v
        if sv > slot:
            mask |= 1 << k
    mask |= 0x100
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = th[sym] if sym >= 0 else 0
    hi = th[ctz] if ctz < 8 else th[8]
    x = r.x
    nx = ((slot - lo) + (hi - lo) * (x >> 15)) & 0xFFFFFFFF
    row = ALPHA_TGT8_11A0[sym] if sym >= 0 else ALPHA_TGT8_11A0[0]
    for k in range(8):
        old = th[k]
        d = s16((row[k] - old) & 0xFFFF) >> 6
        nv = (old + d) & 0xFFFF
        th[k] = nv
        _wrw(buf, off + 2*k, nv)
    r.x = nx
    r.renorm()
    return sym, ctz

def _rotr32(x, n):
    return ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF

def _pack8(syms):
    x = 0
    for s in syms:
        x = (x + s) & 0xFFFFFFFF
        x = _rotr32(x, 3)
    return (x >> 8) & 0xFFFFFF

# ---- adaptive table-B price/cost helpers (agent_alpha) ----
def _make_alpha_price_table():
    import math
    p = [65535]
    for i in range(1, 8192):
        v = -math.log2(i / 8192.0) * 4096.0
        q = int(math.floor(v + 0.5))
        if q < 1:
            q = 1
        elif q > 65535:
            q = 65535
        p.append(q)
    return tuple(p)

ALPHA_PRICE = _make_alpha_price_table()

def _aprice(idx):
    if idx < 0:
        return 0
    if idx < 8192:
        return ALPHA_PRICE[idx]
    # reference table has zeros after 8192 (sufficient through max CDF interval)
    return 0

def _pdiff(lo, hi):
    return _aprice((((hi - lo) & 0xFFFFFFFF) >> 2))

def _bin_bits_p(buf, off, r, bits, shift, pshift):
    p = _rdw(buf, off)
    tot = 1 << bits
    mask = tot - 1
    x = r.x
    low = x & mask
    high = x >> bits
    if low < p:
        price = _aprice(p >> pshift)
        nx = low + high * p
        p2 = p + ((tot - p) >> shift)
        bit = 0
    else:
        price = _aprice((tot - p) >> pshift)
        nx = x - high * p - p
        p2 = p - (p >> shift)
        bit = 1
    _wrw(buf, off, p2 & 0xFFFF)
    r.x = nx & 0xFFFFFFFF
    r.renorm()
    return bit, price

def _cdf9_p(buf, off, r):
    th = [_rdw(buf, off + 2*k) for k in range(10)]
    slot = r.x & 0x7FFF
    mask = 0x200
    for k in range(9):
        v = th[k]
        sv = v - 0x10000 if v >= 0x8000 else v
        if sv > slot:
            mask |= 1 << k
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = th[sym] if sym >= 0 else 0
    hi = th[ctz]
    price = _pdiff(lo, hi)
    x = r.x
    nx = ((slot - lo) + (hi - lo) * (x >> 15)) & 0xFFFFFFFF
    row = ALPHA_TGT9_AA0[sym] if sym >= 0 else ALPHA_TGT9_AA0[0]
    for k in range(16):
        old = th[k] if k < 10 else _rdw(buf, off + 2*k)
        d = s16((row[k] - old) & 0xFFFF) >> 6
        nv = (old + d) & 0xFFFF
        _wrw(buf, off + 2*k, nv)
    r.x = nx
    r.renorm()
    return sym, ctz, price

def _cdf16_p(buf, off, r, shift, tgt):
    th = [_rdw(buf, off + 2*k) for k in range(16)]
    sent = _rdw(buf, off + 32)
    slot = r.x & 0x7FFF
    mask = 0
    for k in range(16):
        v = th[k]
        sv = v - 0x10000 if v >= 0x8000 else v
        if sv > slot:
            mask |= 1 << k
    mask |= 0x10000
    ctz = (mask & -mask).bit_length() - 1
    sym = ctz - 1
    lo = th[sym] if sym >= 0 else 0
    hi = th[ctz] if ctz < 16 else sent
    price = _pdiff(lo, hi)
    x = r.x
    nx = ((slot - lo) + (hi - lo) * (x >> 15)) & 0xFFFFFFFF
    row = tgt[sym] if sym >= 0 else tgt[0]
    for k in range(16):
        old = th[k]
        d = s16((row[k] - old) & 0xFFFF) >> shift
        nv = (old + d) & 0xFFFF
        th[k] = nv
        _wrw(buf, off + 2*k, nv)
    r.x = nx
    r.renorm()
    return sym, ctz, price

def _cdf16_upd(buf, off, sym, shift, tgt):
    row = tgt[sym]
    for k in range(16):
        old = _rdw(buf, off + 2*k)
        d = s16((row[k] - old) & 0xFFFF) >> shift
        _wrw(buf, off + 2*k, (old + d) & 0xFFFF)

def _cdf16_cost_sym(buf, off, sym, shift, tgt):
    lo = _rdw(buf, off + 2*sym)
    hi = _rdw(buf, off + 2*(sym + 1))
    price = _pdiff(lo, hi)
    _cdf16_upd(buf, off, sym, shift, tgt)
    return price

def _cdf9_cost_sym(buf, cell, sym):
    lo = _rdw(buf, cell + 2*sym)
    hi = _rdw(buf, cell + 2*(sym + 1))
    price = _pdiff(lo, hi)
    row = ALPHA_TGT9_AA0[sym]
    for k in range(16):
        old = _rdw(buf, cell + 2*k)
        d = s16((row[k] - old) & 0xFFFF) >> 6
        _wrw(buf, cell + 2*k, (old + d) & 0xFFFF)
    return price


class DecoderState:
    def __init__(self, params):
        self.params = params
        self.dict_bytes = (params['dict'] & 0x7F) << 24
        self.block_count = self.dict_bytes >> 24
        if self.dict_bytes == 0:
            raise DecodeError("zero dictionary")
        self.ring = Ring(self.dict_bytes)
        self.b50 = ModelBuffer(get_template('b50'))
        self.b58 = ModelBuffer(get_template('b58'))
        self.b70 = ModelBuffer(get_template('b70'))
        self.b78 = ModelBuffer(get_template('b78'))
        self.m16 = self.b50.u16
        self.m58 = self.b58.u16
        self.m70 = self.b70.u16
        self.m78 = self.b78.u16
        self.hdr = ChunkHeaderDecoder(get_template('b90'))
        self.abs_pos = 0
        self.ldmf = None
        self.reset_thread()

    def init_ldmf(self, blob):
        dec = LdmfBlobDecoder()
        dec.load(blob)
        f1 = dec.f_2dc90(0xC25C0, 0)
        f2 = dec.f_2dc90(0xC25C0, 0)
        f3 = dec.f_2dc90(0xC25C0, 0)
        f4 = dec.f_2eab0(0x123890)
        ld = LdmfState(dec, f1, f2, f3, f4)
        ld.dict_size = self.dict_bytes
        ld.step()  # worker's initial descriptor advance
        self.ldmf = ld

    def _ldmf_advance(self, abs_pos):
        ld = self.ldmf
        if ld is None:
            return
        guard = 0
        while ld.LD0 <= abs_pos:
            guard += 1
            if guard > 100000:
                raise DecodeError("ldmf descriptor loop")
            flen = ld.LD40
            if flen:
                vid = ld.LD41
                start = ld.LD0 - flen
                va = ld.values[vid] & 0xFFFFFFFFFF
                data = self.ring.read_range(start, flen)
                ld.vm_write(va, data)
            ld.step()

    def reset_thread(self):
        self.hist = [0] * 22
        self.abs_pos = 0
        self.ldmf = None
        self.ppos = 0
        self.lit_state = 0
        self.last_byte = 0
        self.produced_total = 0
        self.ctx_mask = (1 << self.params['pc']) - 1
        self.hdr.reset(get_template('b90'))
        self.b50.reset(get_template('b50'))
        self.b58.reset(get_template('b58'))
        self.b70.reset(get_template('b70'))
        self.b78.reset(get_template('b78'))
        self.m16 = self.b50.u16
        self.m58 = self.b58.u16
        self.m70 = self.b70.u16
        self.m78 = self.b78.u16
        self.predictor_state = [self.m16[0xE5FE0 >> 1], self.m16[0xE5FE2 >> 1], self.m16[0xE5FE4 >> 1]]
        self.raw_last = {5: 0, 6: 0, 7: 0, 8: 0}
        p = self.params
        self.sh_bm = (8 - p['bm']) & 0x3F
        self.sh_bc = (8 - p['bc']) & 0x3F
        self.sh_bll = (8 - p['bll']) & 0x3F
        self.sh_blo = (8 - p['blo']) & 0x3F
        self.sh_blr = (8 - p['blr']) & 0x3F

    def reset_block(self):
        self.hist = [0] * 22
        self.ppos = 0
        self.lit_state = 0
        self.last_byte = 0
        self.produced_total = 0
        self.ctx_mask = (1 << self.params['pc']) - 1
        self.hdr.reset(get_template('b90'))
        self.b50.reset(get_template('b50'))
        self.b58.reset(get_template('b58'))
        self.b70.reset(get_template('b70'))
        self.b78.reset(get_template('b78'))
        self.m16 = self.b50.u16
        self.m58 = self.b58.u16
        self.m70 = self.b70.u16
        self.m78 = self.b78.u16
        self.predictor_state = [self.m16[0xE5FE0 >> 1], self.m16[0xE5FE2 >> 1], self.m16[0xE5FE4 >> 1]]
        self.raw_last = {5: 0, 6: 0, 7: 0, 8: 0}

    def _literal(self, r, ctx, st, last, cur):
        m58 = self.m58
        ppos_cur = cur
        # rep0s byte
        src_idx = (cur - self.hist[0] - 1) % self.dict_bytes
        rep0s = self.ring.read(src_idx) if src_idx >= 0 else 0
        # high nibble
        a_off = ctx * 0x880 + (rep0s >> self.sh_blr) * 0x22
        if self.params['cm']:
            b_off = 0x26C80 + ctx * 0x2200 + (last >> self.sh_blo) * 0x22
            w_off = 0xC1E80 + (last >> self.sh_bc) * 0x920 + ctx * 0x20 + st * 2
            w = m58[w_off >> 1]
            hi, ctz_hi, neww = decode_sym_mixed16(r, m58, a_off, m58, b_off, w, TGT16_1F00, 6)
            m58[w_off >> 1] = neww
        else:
            hi, ctz_hi = decode_sym16(r, m58, a_off, TGT16_1F00, 6)
        # low nibble
        lowctx = hi if hi != (rep0s >> 4) else (0x10 + (rep0s & 0xF))
        a2_off = 0xE6680 + ctx * 0x440 + lowctx * 0x22
        if self.params['cm']:
            b2_off = 0xF9CC0 + ctx * 0x2200 + (last >> self.sh_bll) * 0x22
            w2_off = 0x194EC0 + (last >> self.sh_bc) * 0x920 + ctx * 0x20 + st * 2
            w2 = m58[w2_off >> 1]
            lo, ctz_lo, neww2 = decode_sym_mixed16(r, m58, a2_off, m58, b2_off, w2, TGT16_1C00, 7)
            m58[w2_off >> 1] = neww2
        else:
            lo, ctz_lo = decode_sym16(r, m58, a2_off, TGT16_1C00, 7)
        return ((hi << 4) | lo) & 0xFF

    def _match(self, r, ctx, st, last, rep0s, rep0_dist):
        """Decode one match token; returns (length, dist_minus1, new_state)."""
        m16 = self.m16
        cm = self.params['cm']
        a_off = 0x1240 + ctx * 0x220 + st * 0x22
        if cm:
            b_off = 0xAD60 + (rep0s >> self.sh_bm) * 0x440 + rep0_dist.bit_length() * 0x22
            w_off = 0x1BD60 + (last >> self.sh_bc) * 0x20 + st * 2
            w = m16[w_off >> 1]
            k, ctz, neww = decode_sym_mixed16(r, m16, a_off, m16, b_off, w, TGT16_1F00, 6)
            m16[w_off >> 1] = neww
        else:
            k, _ = decode_sym16(r, m16, a_off, TGT16_1F00, 6)
        hist = self.hist
        if k == 0:
            return 1, hist[0], A290[st]
        if k == 1:
            s1, _ = decode_sym8(r, m16, 0x1C560 + ctx * 0x12, TGT8_11A0, 6)
            s2, _ = decode_sym8(r, m16, 0x1CA82 + ctx * 0x120 + (0x90 if st > 9 else 0) + s1 * 0x12,
                                TGT8_2F20, 7)
            dm1 = s2 + s1 * 8
            hist[18:22] = hist[17:21]
            hist[17] = dm1
            return 2, dm1, A270[st]
        if k == 2:
            dm1 = decode_dist2(r, m16, ctx, st, rep0_dist, cm)
            g = ((dm1 & 0xFFFFFFFF).bit_length() & ~3) if (dm1 & 0xFFFFFFFF) else 0
            p_off = 0x21CA2 + ctx * 0x20 + (2 if st == 0 else 0) + g
            bit = r.bin(m16, p_off, 14, 5)
            length = 3 + bit
            hist[18:22] = hist[17:21]
            hist[17] = dm1
            return length, dm1, A270[st]
        if k == 3:
            dm1 = decode_dist3(r, m16, ctx, st, rep0_dist, cm)
            g = ((dm1 & 0xFFFFFFFF).bit_length()) if (dm1 & 0xFFFFFFFF) else 0
            q = (g >> 2) * 0x44
            off4 = 0x276A6 + ctx * 0x220 + (0x22 if st == 0 else 0) + q
            off5 = 0x311C6 + (g >> 2) * 0x22
            length = decode_length(r, m16, off4, off5) + 5
            hist[18:22] = hist[17:21]
            hist[17] = dm1
            return length, dm1, A270[st]
        if 4 <= k <= 10:
            if k == 10:
                sel, _ = decode_sym16(r, m16, 0x364CA + ctx * 0x220 + st * 0x22, TGT16_1F00, 6)
                idx = A697[sel]
            else:
                idx = A690[k - 4]
            flag = 1 if idx != 0 else 0
            dm1 = hist[idx]
            if idx != 0:
                if idx < 17:
                    hist[1:idx + 1] = hist[0:idx]
                    hist[0] = dm1
                else:
                    hist[1:17] = hist[0:16]
                    if idx < 21:
                        hist[idx:21] = hist[idx + 1:22]
                    hist[0] = dm1
                    hist[21] = max(self.ctx_mask, 7)
            s, _ = decode_sym8(r, m16, 0x3FFEA + ctx * 0x240 + st * 0x24 + flag * 0x12, TGT8_2F20, 7)
            length = s + 3
            if s == 7:
                extra = decode_length(r, m16,
                                      0x4A42A + ctx * 0x2200 + st * 0x22 + flag * 0x220,
                                      0xE562A + flag * 0x22)
                length = 10 + extra
            return length, dm1, A280[st]
        if k == 11:
            if self.params['rt'] == 0:
                raise DecodeError("rolz class 11 without rt")
            raise DecodeError("rolz class 11 not implemented")
        # k 12..15
        idx = k - 12
        dm1 = hist[idx]
        if idx != 0:
            hist[1:idx + 1] = hist[0:idx]
            hist[0] = dm1
        return 2, dm1, A280[st]

    def _gauge(self, v):
        signmask = 0xFFFFFFFF if v < 0 else 0
        x = ((v & 0xFFFFFFFF) ^ signmask)
        bl = x.bit_length()
        if bl > 7:
            bl = 7
        return (8 if v < 0 else 0) + bl

    def _raw8_rec0_decB(self, r, model_off, stride, cur, want_price=False):
        m78 = self.m78
        ring = self.ring
        price = 0
        if stride == 0:
            b = [ring.read(cur - 3), ring.read(cur - 2), ring.read(cur - 1), 0, 0, 0, 0, 0]
        else:
            b = [ring.read(cur - 3 + i) for i in range(8)]
        fc = [0] * 8
        fc[0] = s16((b[1] - b[0]) & 0xFFFF)
        fc[1] = s16((b[2] - b[1]) & 0xFFFF)
        if stride != 0:
            R = [ring.read(cur + stride - 2 + i) for i in range(8)]
            r2_0 = ring.read(cur + 2 * stride)
            r2_1 = ring.read(cur + 2 * stride + 1)
            p_m2 = ring.read(cur - 2)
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
        w1off = (model_off + 8) >> 1
        w2off = (model_off + 0x18) >> 1
        total = 0
        for i in range(8):
            total += fc[i] * s16(m78[w1off + i])
            total += fr[i] * s16(m78[w2off + i])
        total &= 0xFFFFFFFF
        s = (total + 0x800) & 0xFFFFFFFF
        if s >= 0x80000000:
            s -= 0x100000000
        pred = s >> 12
        gpred = self._gauge(pred)
        gcur = self._gauge(fc[1])
        grow = self._gauge(fr[5])
        cell = model_off + 0x38 + gpred * 0x2200 + gcur * 0x220 + grow * 0x22
        if want_price:
            sym, ctz, pr = decode_sym16_price(r, m78, cell, TGT16_1C00, 7)
            price += pr
        else:
            sym, ctz = decode_sym16(r, m78, cell, TGT16_1C00, 7)
        base, bits = RAW_CODE_TABLE[sym]
        if bits > 0:
            code = base + r.low_bits(bits)
        else:
            code = base
        # zigzag decode to signed byte (as movsx dl)
        if code & 1:
            v = (~(code >> 1)) & 0xFF
        else:
            v = (code >> 1) & 0xFF
        res = v - 256 if v >= 128 else v
        outbyte = (b[2] + pred + res) & 0xFF
        if res != 0:
            res_sign = 1 if res < 0 else 0
            for j in range(2):
                f = fc[j]
                if f != 0:
                    fs = 1 if f < 0 else 0
                    delta = 1 if fs == res_sign else -1
                    m78[w1off + j] = (m78[w1off + j] + delta) & 0xFFFF
            if stride != 0:
                for j in range(8):
                    f = fr[j]
                    if f != 0:
                        fs = 1 if f < 0 else 0
                        delta = 1 if fs == res_sign else -1
                        m78[w2off + j] = (m78[w2off + j] + delta) & 0xFFFF
        if want_price:
            return price, outbyte
        return outbyte


    def _raw8_rec0_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        if stride == 0:
            b = [ring.read(cur - 3), ring.read(cur - 2), ring.read(cur - 1), 0, 0, 0, 0, 0]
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
        w1off = (model_off + 8) >> 1
        w2off = (model_off + 0x18) >> 1
        total = 0
        for i in range(8):
            total += fc[i] * s16(m78[w1off + i])
            total += fr[i] * s16(m78[w2off + i])
        s = (total + 0x800) & 0xFFFFFFFF
        if s >= 0x80000000:
            s -= 0x100000000
        pred = s >> 12
        cell = model_off + 0x38 + self._gauge(pred) * 0x2200 + self._gauge(fc[1]) * 0x220 + self._gauge(fr[5]) * 0x22
        actual = ring.read(cur)
        diff = (actual - b[2] - pred) & 0xFF
        res = diff - 256 if diff >= 128 else diff
        code = zigzag_s8(res)
        sym = code_to_raw_sym(code)
        price = cdf_price(m78, cell, sym)
        cdf_update16(m78, cell, sym, TGT16_1C00, 7)
        if res != 0:
            rs = 1 if res < 0 else 0
            for j in range(2):
                f = fc[j]
                if f != 0:
                    fs = 1 if f < 0 else 0
                    m78[w1off + j] = (m78[w1off + j] + (1 if fs == rs else -1)) & 0xFFFF
            if stride != 0:
                for j in range(8):
                    f = fr[j]
                    if f != 0:
                        fs = 1 if f < 0 else 0
                        m78[w2off + j] = (m78[w2off + j] + (1 if fs == rs else -1)) & 0xFFFF
        return price

    def _raw8_rec1_decB(self, r, model_off, stride, cur, want_price=False):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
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
        sym, ctz, price = decode_sym9_price(r, m78, cell)
        i = 0
        if sym > 0:
            tree_base = model_off + 0x23238 + bsr * 0x100
            p_off = tree_base + (sym - 1) * 0x10 + top * 4
            bit0, pr = bin16_decode(r, m78, p_off, want_price=True)
            price += pr
            i = bit0
            if sym >= 2:
                node = model_off + 0x23238 + bsr * 0x100 + (sym - 2) * 0x10 + bit0 * 0x80
                prev_bit = bit0
                for lvl in range(sym - 2, -1, -1):
                    off = node + prev_bit * 4
                    bit, pr = bin16_decode(r, m78, off, want_price=True)
                    price += pr
                    if lvl & 3:
                        node -= 0x10
                    prev_bit = bit
                    i = bit + i * 2
        if (i & 1) == 0:
            u = (i + 1) & 0xFFFF
        else:
            u = (-i) & 0xFFFF
        out = ((((u + b1 + x1) & 0xFFFF) >> 1) & 0xFF)
        if want_price:
            return price, out
        return out


    def _raw8_rec1_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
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
        actual = ring.read(cur)
        a = (b1 + x1 + 1) >> 1
        r = zigzag_s8((actual - a) & 0xFF)
        sym = r.bit_length()
        price = cdf_price(m78, cell, sym, 0)
        cdf_update16(m78, cell, sym, TGT9_1AA0, 6)
        if sym > 0:
            tree_base = model_off + 0x23238 + bsr * 0x100
            p_off = tree_base + (sym - 1) * 0x10 + top * 4
            bit0 = (r >> (sym - 1)) & 1
            _, pr = bin16_cost(m78, p_off, bit0)
            price += pr
            if sym >= 2:
                node = model_off + 0x23238 + bsr * 0x100 + (sym - 2) * 0x10 + bit0 * 0x80
                prev_bit = bit0
                for lvl in range(sym - 2, -1, -1):
                    bit = (r >> lvl) & 1
                    off = node + prev_bit * 4
                    _, pr = bin16_cost(m78, off, bit)
                    price += pr
                    if lvl & 3:
                        node -= 0x10
                    prev_bit = bit
        return price

    def _raw16_rec0_decB(self, r, model_off, stride, cur, want_price=False):
        """State 6 raw16 record 0 decB (0x1400205e0): decodes 2 bytes."""
        m78 = self.m78
        price = 0
        def dsym(cell):
            nonlocal price
            if want_price:
                sym, _, pr = decode_sym16_price(r, m78, cell, TGT16_1C00, 7)
                price += pr
                return sym
            sym, _ = decode_sym16(r, m78, cell, TGT16_1C00, 7)
            return sym
        ring = self.ring
        stride = int(stride)
        # current features fc[i] = byte[cur-4+i] - byte[cur-6+i], i=0..7
        w_lo = [ring.read(cur - 4 + i) for i in range(8)]
        w_hi = [ring.read(cur - 6 + i) for i in range(8)]
        fc = [w_lo[i] - w_hi[i] for i in range(8)]
        if stride != 0:
            row0 = [ring.read(cur + stride - 4 + i) for i in range(8)]
            shifted = [ring.read(cur + stride - 2 + i) for i in range(8)]
            frB = [row0[i] - shifted[i] for i in range(8)]
            q0 = [ring.read(cur - 4 + i) for i in range(4)]
            q1 = [ring.read(cur + 2 * stride + i) for i in range(4)]
            q = q0 + q1
            frA = [row0[i] - q[i] for i in range(8)]
        else:
            frA = [0] * 8
            frB = [0] * 8

        def wget(byte_off, i):
            return s16(m78[byte_off >> 1] + 0) if False else s16(m78[(byte_off >> 1) + i])

        def wset(byte_off, i, val):
            m78[(byte_off >> 1) + i] = val & 0xFFFF

        def dot_w(fld, woff):
            return sum(fld[i] * wget(woff, i) for i in range(len(fld)))

        def signed16_arith(s):
            s &= 0xFFFFFFFF
            return s - 0x100000000 if s >= 0x80000000 else s

        def update_weights(woff, fld):
            if res == 0:
                return
            rs = 1 if res < 0 else 0
            for i, f in enumerate(fld):
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(woff, i, wget(woff, i) + (1 if fs == rs else -1))

        # ---- stage 1: first byte ----
        total = dot_w(fc[:4], model_off + 8)
        if stride != 0:
            total += dot_w(frA, model_off + 0x18)
            total += dot_w(frB, model_off + 0x28)
        pred1 = signed16_arith(total + 0x800) >> 12
        gpred = self._gauge(pred1)
        gcur = self._gauge(fc[2])
        grow = self._gauge(frA[2])
        cell1 = model_off + 0x38 + gpred * 0x2200 + gcur * 0x220 + grow * 0x22
        sym = dsym(cell1)
        base, bits = RAW_CODE_TABLE[sym]
        code = (base + r.low_bits(bits)) if bits > 0 else base
        vv = ((code >> 1) if not (code & 1) else ~(code >> 1)) & 0xFF
        res = vv - 256 if vv >= 128 else vv
        if res != 0:
            rs = 1 if res < 0 else 0
            for i in range(4):
                f = fc[i]
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(model_off + 8, i, wget(model_off + 8, i) +
                         (1 if fs == rs else -1))
            if stride != 0:
                update_weights(model_off + 0x18, frA)
                update_weights(model_off + 0x28, frB)
        delta1 = (pred1 + res) & 0xFF
        d1s = delta1 - 256 if delta1 >= 128 else delta1

        # ---- stage 2: second byte, first byte delta inserted at lane 4 ----
        cur_vec = fc[:4] + [d1s]
        total2 = dot_w(cur_vec, model_off + 0x22038)
        if stride != 0:
            total2 += dot_w(frA, model_off + 0x22048)
            total2 += dot_w(frB, model_off + 0x22058)
        pred2 = signed16_arith(total2 + 0x800) >> 12
        gpred = self._gauge(pred2)
        gcur = self._gauge(fc[3])
        grow = self._gauge(frA[3])
        cell2 = model_off + 0x22068 + gpred * 0x2200 + gcur * 0x220 + grow * 0x22
        sym = dsym(cell2)
        base, bits = RAW_CODE_TABLE[sym]
        code = (base + r.low_bits(bits)) if bits > 0 else base
        vv = ((code >> 1) if not (code & 1) else ~(code >> 1)) & 0xFF
        res = vv - 256 if vv >= 128 else vv
        if res != 0:
            rs = 1 if res < 0 else 0
            feats = fc[:4] + [d1s] + [0, 0, 0]
            for i in range(5):
                f = feats[i]
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(model_off + 0x22038, i,
                         wget(model_off + 0x22038, i) +
                         (1 if fs == rs else -1))
            if stride != 0:
                update_weights(model_off + 0x22048, frA)
                update_weights(model_off + 0x22058, frB)
        delta2 = (pred2 + res) & 0xFF
        out0 = (ring.read(cur - 2) + delta1) & 0xFF
        out1 = (ring.read(cur - 1) + delta2) & 0xFF
        if want_price:
            return price, bytes([out0, out1])
        return bytes([out0, out1])


    def _raw16_rec0_cost(self, model_off, stride, cur):
        """State 6 raw16 record 0 cost (0x14001fa20)."""
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        w_lo = [ring.read(cur - 4 + i) for i in range(8)]
        w_hi = [ring.read(cur - 6 + i) for i in range(8)]
        fc = [w_lo[i] - w_hi[i] for i in range(8)]
        if stride != 0:
            row0 = [ring.read(cur + stride - 4 + i) for i in range(8)]
            shifted = [ring.read(cur + stride - 2 + i) for i in range(8)]
            frB = [row0[i] - shifted[i] for i in range(8)]
            q0 = [ring.read(cur - 4 + i) for i in range(4)]
            q1 = [ring.read(cur + 2 * stride + i) for i in range(4)]
            q = q0 + q1
            frA = [row0[i] - q[i] for i in range(8)]
        else:
            frA = [0] * 8
            frB = [0] * 8
        def wget(byte_off, i):
            return s16(m78[(byte_off >> 1) + i])
        def wset(byte_off, i, val):
            m78[(byte_off >> 1) + i] = val & 0xFFFF
        def dot_w(fld, woff):
            return sum(fld[i] * wget(woff, i) for i in range(len(fld)))
        def s32(x):
            x &= 0xFFFFFFFF
            return x - 0x100000000 if x >= 0x80000000 else x
        def s8(x):
            x &= 0xFF
            return x - 256 if x >= 128 else x
        def update_weights(woff, fld, res):
            if res == 0:
                return
            rs = 1 if res < 0 else 0
            for i, f in enumerate(fld):
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(woff, i, wget(woff, i) + (1 if fs == rs else -1))
        total_price = 0
        # stage 1
        total = dot_w(fc[:4], model_off + 8)
        if stride != 0:
            total += dot_w(frA, model_off + 0x18)
            total += dot_w(frB, model_off + 0x28)
        pred1 = s32(total + 0x800) >> 12
        gpred = self._gauge(pred1)
        gcur = self._gauge(fc[2])
        grow = self._gauge(frA[2])
        cell1 = model_off + 0x38 + gpred * 0x2200 + gcur * 0x220 + grow * 0x22
        out0 = ring.read(cur)
        out1 = ring.read(cur + 1)
        prev0 = ring.read(cur - 2)
        prev1 = ring.read(cur - 1)
        delta1b = (out0 - prev0) & 0xFF
        d1s = delta1b - 256 if delta1b >= 128 else delta1b
        res = s8(delta1b - pred1)
        code = zigzag_s8(res)
        sym = code_to_raw_sym(code)
        total_price += cdf_price(m78, cell1, sym)
        cdf_update16(m78, cell1, sym, TGT16_1C00, 7)
        if res != 0:
            rs = 1 if res < 0 else 0
            for i in range(4):
                f = fc[i]
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(model_off + 8, i, wget(model_off + 8, i) + (1 if fs == rs else -1))
            if stride != 0:
                update_weights(model_off + 0x18, frA, res)
                update_weights(model_off + 0x28, frB, res)
        # stage 2
        cur_vec = fc[:4] + [d1s]
        total2 = dot_w(cur_vec, model_off + 0x22038)
        if stride != 0:
            total2 += dot_w(frA, model_off + 0x22048)
            total2 += dot_w(frB, model_off + 0x22058)
        pred2 = s32(total2 + 0x800) >> 12
        gpred = self._gauge(pred2)
        gcur = self._gauge(fc[3])
        grow = self._gauge(frA[3])
        cell2 = model_off + 0x22068 + gpred * 0x2200 + gcur * 0x220 + grow * 0x22
        delta2b = (out1 - prev1) & 0xFF
        res2 = s8(delta2b - pred2)
        code2 = zigzag_s8(res2)
        sym2 = code_to_raw_sym(code2)
        total_price += cdf_price(m78, cell2, sym2)
        cdf_update16(m78, cell2, sym2, TGT16_1C00, 7)
        if res2 != 0:
            rs = 1 if res2 < 0 else 0
            feats = fc[:4] + [d1s] + [0, 0, 0]
            for i in range(5):
                f = feats[i]
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(model_off + 0x22038, i, wget(model_off + 0x22038, i) + (1 if fs == rs else -1))
            if stride != 0:
                update_weights(model_off + 0x22048, frA, res2)
                update_weights(model_off + 0x22058, frB, res2)
        return total_price

    def _raw16_rec1_ctx(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        arr = [ring.read(cur - 4 + i) for i in range(8)]
        if stride != 0:
            row = [ring.read(cur + stride - 2 + i) for i in range(4)]
            m = row + [0, 0, 0, 0]
        else:
            row = arr[:4]
            m = arr
        z = []
        for i in range(2):
            f = (((2 * arr[i + 2] - arr[i] - m[i]) & 0xFFFF) >> 1) & 0xFF
            z.append(zigzag_s8(f))
        prev_or = arr[2] | arr[3]
        prev_bl = prev_or.bit_length()
        z_or = (z[0] | z[1]) & 0xFF
        if z_or == 0:
            bsr = 0
            E = 0
        else:
            bsr = z_or.bit_length() - 1
            E = ((z[0] >> bsr) & 1) | (((z[1] >> bsr) & 1) << 1)
        return prev_bl, bsr, E, arr, row

    def _raw16_rec1_tree_decode(self, r, model_off, bsr, E, sym, want_price=True):
        m78 = self.m78
        price = 0
        if sym == 0:
            return 0, 0
        tb = model_off + 0x46468 + bsr * 0x1000
        base1 = tb + E * 8 + (sym - 1) * 0x80
        node = 1
        for _ in range(2):
            off = base1 + node * 2
            bit, pr = bin16_decode(r, m78, off, want_price=want_price)
            price += pr
            node = node * 2 + bit
        P2 = node & 3
        val = A120[P2]
        ebp = sym - 2
        r14 = tb + ebp * 0x80 + P2 * 0x400
        P2prev = P2
        if ebp >= 0:
            for g in range(ebp, -1, -1):
                r13 = r14 + P2prev * 8
                node = 1
                for _ in range(2):
                    off = r13 + node * 2
                    bit, pr = bin16_decode(r, m78, off, want_price=want_price)
                    price += pr
                    node = node * 2 + bit
                P2new = node & 3
                if g & 3:
                    r14 -= 0x80
                val = A120[P2new] + val * 2
                P2prev = P2new
        return val, price

    def _raw16_rec1_tree_cost(self, r, model_off, bsr, E, sym, r0, r1):
        """Update tree probs along actual residual bit path and return price."""
        m78 = self.m78
        price = 0
        if sym == 0:
            return 0
        tb = model_off + 0x46468 + bsr * 0x1000
        base1 = tb + E * 8 + (sym - 1) * 0x80
        node = 1
        pos0 = sym - 1
        for j in range(2):
            bit = ((r1 if j == 0 else r0) >> pos0) & 1
            off = base1 + node * 2
            _, pr = bin16_cost(m78, off, bit)
            price += pr
            node = node * 2 + bit
        P2 = node & 3
        ebp = sym - 2
        r14 = tb + ebp * 0x80 + P2 * 0x400
        P2prev = P2
        if ebp >= 0:
            for g in range(ebp, -1, -1):
                r13 = r14 + P2prev * 8
                node = 1
                posg = g
                for j in range(2):
                    bit = ((r1 if j == 0 else r0) >> posg) & 1
                    off = r13 + node * 2
                    _, pr = bin16_cost(m78, off, bit)
                    price += pr
                    node = node * 2 + bit
                P2new = node & 3
                if g & 3:
                    r14 -= 0x80
                P2prev = P2new
        return price

    def _raw16_rec1_decB(self, r, model_off, stride, cur, want_price=False):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = self._raw16_rec1_ctx(model_off, stride, cur)
        cell = model_off + 0x44068 + prev_bl * 0x400 + bsr * 0x80 + E * 0x20
        sym, ctz, price = decode_sym9_price(r, m78, cell)
        val, tprice = self._raw16_rec1_tree_decode(r, model_off, bsr, E, sym, want_price=want_price)
        price += tprice
        r0 = val & 0xFF
        r1 = (val >> 8) & 0xFF
        def inv(r8, prev, above):
            u = ((r8 + 1) & 0xFFFF) if (r8 & 1) == 0 else ((-r8) & 0xFFFF)
            return ((((u + prev + above) & 0xFFFF) >> 1) & 0xFF)
        prev0, prev1 = arr[2], arr[3]
        if int(stride) != 0:
            above0 = ring.read(cur + int(stride))
            above1 = ring.read(cur + int(stride) + 1)
        else:
            above0, above1 = prev0, prev1
        out0 = inv(r0, prev0, above0)
        out1 = inv(r1, prev1, above1)
        out = bytes((out0, out1))
        if want_price:
            return price, out
        return out

    def _raw16_rec1_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = self._raw16_rec1_ctx(model_off, stride, cur)
        cell = model_off + 0x44068 + prev_bl * 0x400 + bsr * 0x80 + E * 0x20
        out0 = ring.read(cur)
        out1 = ring.read(cur + 1)
        prev0, prev1 = arr[2], arr[3]
        if int(stride) != 0:
            above0 = ring.read(cur + int(stride))
            above1 = ring.read(cur + int(stride) + 1)
        else:
            above0, above1 = prev0, prev1
        a0 = (prev0 + above0 + 1) >> 1
        a1 = (prev1 + above1 + 1) >> 1
        r0 = zigzag_s8((out0 - a0) & 0xFF)
        r1 = zigzag_s8((out1 - a1) & 0xFF)
        sym = max(r0.bit_length(), r1.bit_length())
        total_price = cdf_price(m78, cell, sym, 0)
        cdf_update16(m78, cell, sym, TGT9_1AA0, 6)
        total_price += self._raw16_rec1_tree_cost(None, model_off, bsr, E, sym, r0, r1)
        return total_price

    def _raw24_rec0_decB(self, r, model_off, stride, cur, want_price=False):
        """State 7 raw24 record 0 decB (0x140023670): decodes 3 bytes."""
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        total_price = 0
        # current features: 3 words fc[i] = byte[cur-3+i] - byte[cur-6+i]
        fc = [ring.read(cur - 3 + i) - ring.read(cur - 6 + i)
              for i in range(8)]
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

        def wget(byte_off, i):
            return s16(m78[(byte_off >> 1) + i])

        def wset(byte_off, i, val):
            m78[(byte_off >> 1) + i] = val & 0xFFFF

        def dot_w(fld, woff):
            return sum(fld[i] * wget(woff, i) for i in range(8))

        def s32(v):
            v &= 0xFFFFFFFF
            return v - 0x100000000 if v >= 0x80000000 else v

        def update(woff, fld, res):
            if res == 0:
                return
            rs = 1 if res < 0 else 0
            for i, f in enumerate(fld):
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(woff, i, wget(woff, i) +
                         (1 if fs == rs else -1))

        def decode_one(base, gauges, d2=None):
            cell = base + 0x38 + gauges[0] * 0x2200 + \
                   gauges[1] * 0x220 + gauges[2] * 0x22
            nonlocal total_price
            if want_price:
                sym, _, pr = decode_sym16_price(r, m78, cell, TGT16_1C00, 7)
                total_price += pr
            else:
                sym, _ = decode_sym16(r, m78, cell, TGT16_1C00, 7)
            b0, bits = RAW_CODE_TABLE[sym]
            code = (b0 + r.low_bits(bits)) if bits > 0 else b0
            vv = ((code >> 1) if not (code & 1) else ~(code >> 1)) & 0xFF
            return vv - 256 if vv >= 128 else vv

        bases = (model_off, model_off + 0x22030, model_off + 0x44060)
        # stage 1: fc[0], frA[0]
        p1 = s32(dot_w(fc, bases[0] + 8) +
                 (dot_w(frA, bases[0] + 0x18) +
                  dot_w(frB, bases[0] + 0x28) if stride != 0 else 0) + 0x800) >> 12
        r1 = decode_one(bases[0], (self._gauge(p1), self._gauge(fc[0]),
                                   self._gauge(frA[0])))
        if r1 != 0:
            update(bases[0] + 8, fc, r1)
            if stride != 0:
                update(bases[0] + 0x18, frA, r1)
                update(bases[0] + 0x28, frB, r1)
        d1b = (p1 + r1) & 0xFF
        d1s = d1b - 256 if d1b >= 128 else d1b
        v2 = fc[:4] + [d1s] + [0, 0, 0]
        # stage 2: fc[1], frA[1]
        p2 = s32(dot_w(v2, bases[1] + 8) +
                 (dot_w(frA, bases[1] + 0x18) +
                  dot_w(frB, bases[1] + 0x28) if stride != 0 else 0) + 0x800) >> 12
        r2 = decode_one(bases[1], (self._gauge(p2), self._gauge(fc[1]),
                                   self._gauge(frA[1])))
        if r2 != 0:
            update(bases[1] + 8, v2, r2)
            if stride != 0:
                update(bases[1] + 0x18, frA, r2)
                update(bases[1] + 0x28, frB, r2)
        d2b = (p2 + r2) & 0xFF
        d2s = d2b - 256 if d2b >= 128 else d2b
        v3 = fc[:4] + [d1s, d2s, 0, 0]
        # stage 3: fc[2], frA[2]
        p3 = s32(dot_w(v3, bases[2] + 8) +
                 (dot_w(frA, bases[2] + 0x18) +
                  dot_w(frB, bases[2] + 0x28) if stride != 0 else 0) + 0x800) >> 12
        r3 = decode_one(bases[2], (self._gauge(p3), self._gauge(fc[2]),
                                   self._gauge(frA[2])))
        if r3 != 0:
            update(bases[2] + 8, v3, r3)
            if stride != 0:
                update(bases[2] + 0x18, frA, r3)
                update(bases[2] + 0x28, frB, r3)
        d3b = (p3 + r3) & 0xFF
        out = bytes((ring.read(cur - 3 + i) + dd) & 0xFF
                    for i, dd in enumerate((d1b, d2b, d3b)))
        if want_price:
            return total_price, out
        return out


    def _raw24_rec0_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        fc = [ring.read(cur - 3 + i) - ring.read(cur - 6 + i)
              for i in range(8)]
        fc[3:] = [0, 0, 0, 0, 0]
        if stride != 0:
            rowb = [ring.read(cur + stride - 3 + i) for i in range(8)]
            shb = [ring.read(cur + stride + i) for i in range(8)]
            frB = [rowb[i] - shb[i] for i in range(8)]
            frB[6] = 0
            frB[7] = 0
            qb = [ring.read(cur - 3 + i) for i in range(3)] + [ring.read(cur + 2 * stride + i) for i in range(3)]
            frA = [rowb[i] - qb[i] for i in range(6)] + [0, 0]
        else:
            frA = [0] * 8
            frB = [0] * 8
        def wget(byte_off, i):
            return s16(m78[(byte_off >> 1) + i])
        def wset(byte_off, i, val):
            m78[(byte_off >> 1) + i] = val & 0xFFFF
        def dot_w(fld, woff):
            return sum(fld[i] * wget(woff, i) for i in range(8))
        def s32(v):
            v &= 0xFFFFFFFF
            return v - 0x100000000 if v >= 0x80000000 else v
        def s8(x):
            x &= 0xFF
            return x - 256 if x >= 128 else x
        def update(woff, fld, res):
            if res == 0:
                return
            rs = 1 if res < 0 else 0
            for i, f in enumerate(fld):
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(woff, i, wget(woff, i) + (1 if fs == rs else -1))
        bases = (model_off, model_off + 0x22030, model_off + 0x44060)
        outs = [ring.read(cur + i) for i in range(3)]
        prev = [ring.read(cur - 3 + i) for i in range(3)]
        total_price = 0
        for st in range(3):
            if st == 0:
                vec = fc
            elif st == 1:
                vec = fc[:4] + [d1s, 0, 0, 0]
            else:
                vec = fc[:4] + [d1s, d2s, 0, 0]
            pv = s32(dot_w(vec, bases[st] + 8) +
                     (dot_w(frA, bases[st] + 0x18) + dot_w(frB, bases[st] + 0x28) if stride != 0 else 0) + 0x800) >> 12
            cell = bases[st] + 0x38 + self._gauge(pv) * 0x2200 + self._gauge(fc[st]) * 0x220 + self._gauge(frA[st]) * 0x22
            delta = (outs[st] - prev[st]) & 0xFF
            res = s8(delta - pv)
            code = zigzag_s8(res)
            sym = code_to_raw_sym(code)
            total_price += cdf_price(m78, cell, sym)
            cdf_update16(m78, cell, sym, TGT16_1C00, 7)
            if res != 0:
                update(bases[st] + 8, vec, res)
                if stride != 0:
                    update(bases[st] + 0x18, frA, res)
                    update(bases[st] + 0x28, frB, res)
            dsv = delta - 256 if delta >= 128 else delta
            if st == 0:
                d1s = dsv
            elif st == 1:
                d2s = dsv
        return total_price

    def _raw24_rec1_ctx(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        arr = [ring.read(cur - 6 + i) for i in range(11)]
        if stride != 0:
            row = [ring.read(cur + stride - 3 + i) for i in range(8)]
        else:
            row = arr[:8]
        z = []
        for i in range(3):
            f = (((2 * arr[i + 3] - arr[i] - row[i]) & 0xFFFF) >> 1) & 0xFF
            z.append(zigzag_s8(f))
        prev_or = arr[3] | arr[4] | arr[5]
        prev_bl = prev_or.bit_length()
        z_or = (z[0] | z[1] | z[2]) & 0xFF
        if z_or == 0:
            bsr = 0
            E = 0
        else:
            bsr = z_or.bit_length() - 1
            E = ((z[0] >> bsr) & 1) | (((z[1] >> bsr) & 1) << 1) | (((z[2] >> bsr) & 1) << 2)
        return prev_bl, bsr, E, arr, row

    def _raw24_rec1_decB(self, r, model_off, stride, cur, want_price=False):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = self._raw24_rec1_ctx(model_off, stride, cur)
        cell = model_off + 0x66098 + prev_bl * 0x800 + bsr * 0x100 + E * 0x20
        sym, ctz, price = decode_sym9_price(r, m78, cell)
        val = 0
        if sym > 0:
            tb = model_off + 0x6a898 + bsr * 0x2400
            slot = tb + E * 0x12 + (sym - 1) * 0x90
            sf, _, pr = decode_sym8_price(r, m78, slot)
            price += pr
            val = A1A0[sf]
            ORp = sf
            r14 = tb + sf * 0x480 + (sym - 2) * 0x90
            for g in range(sym - 2, -1, -1):
                slot = r14 + ORp * 0x12
                sg, _, pr = decode_sym8_price(r, m78, slot)
                price += pr
                ORp |= sg
                val = A1A0[sg] + val * 2
                r14 -= 0x90
        r0 = val & 0xFF
        r1 = (val >> 8) & 0xFF
        r2 = (val >> 16) & 0xFF
        def inv(r8, prev, above):
            u = ((r8 + 1) & 0xFFFF) if (r8 & 1) == 0 else ((-r8) & 0xFFFF)
            return ((((u + prev + above) & 0xFFFF) >> 1) & 0xFF)
        if int(stride) != 0:
            above = [ring.read(cur + int(stride) + i) for i in range(3)]
        else:
            above = [arr[3], arr[4], arr[5]]
        out = bytes(inv(rr, arr[3 + i], above[i]) for i, rr in enumerate((r0, r1, r2)))
        if want_price:
            return price, out
        return out

    def _raw24_rec1_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = self._raw24_rec1_ctx(model_off, stride, cur)
        cell = model_off + 0x66098 + prev_bl * 0x800 + bsr * 0x100 + E * 0x20
        outs = [ring.read(cur + i) for i in range(3)]
        if int(stride) != 0:
            above = [ring.read(cur + int(stride) + i) for i in range(3)]
        else:
            above = [arr[3], arr[4], arr[5]]
        rs = []
        for i in range(3):
            prevb = arr[3 + i]
            ab = above[i]
            a = (prevb + ab + 1) >> 1
            rs.append(zigzag_s8((outs[i] - a) & 0xFF))
        sym = max(r.bit_length() for r in rs)
        total_price = cdf_price(m78, cell, sym, 0)
        cdf_update16(m78, cell, sym, TGT9_1AA0, 6)
        if sym > 0:
            tb = model_off + 0x6a898 + bsr * 0x2400
            def group_sym(pos):
                return ((rs[0] >> pos) & 1) | (((rs[1] >> pos) & 1) << 1) | (((rs[2] >> pos) & 1) << 2)
            sg0 = group_sym(sym - 1)
            slot = tb + E * 0x12 + (sym - 1) * 0x90
            total_price += cdf8_cost(m78, slot, sg0)
            ORp = sg0
            r14 = tb + sg0 * 0x480 + (sym - 2) * 0x90
            for g in range(sym - 2, -1, -1):
                sg = group_sym(g)
                slot = r14 + ORp * 0x12
                total_price += cdf8_cost(m78, slot, sg)
                ORp |= sg
                r14 -= 0x90
        return total_price

    def _raw32_rec0_decB(self, r, model_off, stride, cur, want_price=False):
        """State 8 raw32 record 0 decB (0x140026620): decodes 4 bytes."""
        m78 = self.m78
        price = 0
        def dsym(cell):
            nonlocal price
            if want_price:
                sym, _, pr = decode_sym16_price(r, m78, cell, TGT16_1C00, 7)
                price += pr
                return sym
            sym, _ = decode_sym16(r, m78, cell, TGT16_1C00, 7)
            return sym
        ring = self.ring
        stride = int(stride)
        # fc[i] = byte[cur-4+i] - byte[cur-8+i], i=0..7 (only 4 lanes used)
        fc = [ring.read(cur - 4 + i) - ring.read(cur - 8 + i) for i in range(8)]
        if stride != 0:
            rowb = [ring.read(cur + stride - 4 + i) for i in range(8)]
            shb = [ring.read(cur + stride + i) for i in range(8)]
            frB = [rowb[i] - shb[i] for i in range(8)]
            qb = [ring.read(cur - 4 + i) for i in range(4)] + \
                 [ring.read(cur + 2 * stride + i) for i in range(4)]
            frA = [rowb[i] - qb[i] for i in range(8)]
        else:
            frA = [0] * 8
            frB = [0] * 8

        def wget(byte_off, i):
            return s16(m78[(byte_off >> 1) + i])

        def wset(byte_off, i, val):
            m78[(byte_off >> 1) + i] = val & 0xFFFF

        def dot_w(fld, woff):
            return sum(fld[i] * wget(woff, i) for i in range(len(fld)))

        def s32(v):
            v &= 0xFFFFFFFF
            return v - 0x100000000 if v >= 0x80000000 else v

        def update(woff, fld, res):
            if res == 0:
                return
            rs = 1 if res < 0 else 0
            for i, f in enumerate(fld):
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(woff, i, wget(woff, i) +
                         (1 if fs == rs else -1))

        def decode_one(base, gauges):
            cell = base + 0x38 + gauges[0] * 0x2200 + \
                   gauges[1] * 0x220 + gauges[2] * 0x22
            sym = dsym(cell)
            b0, bits = RAW_CODE_TABLE[sym]
            code = (b0 + r.low_bits(bits)) if bits > 0 else b0
            vv = ((code >> 1) if not (code & 1) else ~(code >> 1)) & 0xFF
            return vv - 256 if vv >= 128 else vv

        bases = (model_off, model_off + 0x22030,
                 model_off + 0x44060, model_off + 0x66090)
        deltas = []
        for st in range(4):
            if st == 0:
                vec = fc[:4]
            elif st == 1:
                vec = fc[:4] + [d1s]
            elif st == 2:
                vec = fc[:4] + [d1s, d2s]
            else:
                vec = fc[:4] + [d1s, d2s, d3s, 0]
            pv = s32(dot_w(vec, bases[st] + 8) +
                     (dot_w(frA, bases[st] + 0x18) +
                      dot_w(frB, bases[st] + 0x28) if stride != 0 else 0)
                     + 0x800) >> 12
            rv = decode_one(bases[st],
                            (self._gauge(pv), self._gauge(fc[st]),
                             self._gauge(frA[st])))
            if rv != 0:
                update(bases[st] + 8, vec, rv)
                if stride != 0:
                    update(bases[st] + 0x18, frA, rv)
                    update(bases[st] + 0x28, frB, rv)
            db = (pv + rv) & 0xFF
            deltas.append(db)
            ds = db - 256 if db >= 128 else db
            if st == 0:
                d1s = ds
            elif st == 1:
                d2s = ds
            elif st == 2:
                d3s = ds
        out = bytes((ring.read(cur - 4 + i) + dd) & 0xFF
                    for i, dd in enumerate(deltas))
        if want_price:
            return price, out
        return out


    def _raw32_rec0_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        fc = [ring.read(cur - 4 + i) - ring.read(cur - 8 + i) for i in range(8)]
        if stride != 0:
            rowb = [ring.read(cur + stride - 4 + i) for i in range(8)]
            shb = [ring.read(cur + stride + i) for i in range(8)]
            frB = [rowb[i] - shb[i] for i in range(8)]
            qb = [ring.read(cur - 4 + i) for i in range(4)] + [ring.read(cur + 2 * stride + i) for i in range(4)]
            frA = [rowb[i] - qb[i] for i in range(8)]
        else:
            frA = [0] * 8
            frB = [0] * 8
        def wget(byte_off, i):
            return s16(m78[(byte_off >> 1) + i])
        def wset(byte_off, i, val):
            m78[(byte_off >> 1) + i] = val & 0xFFFF
        def dot_w(fld, woff):
            return sum(fld[i] * wget(woff, i) for i in range(len(fld)))
        def s32(x):
            x &= 0xFFFFFFFF
            return x - 0x100000000 if x >= 0x80000000 else x
        def s8(x):
            x &= 0xFF
            return x - 256 if x >= 128 else x
        def update(woff, fld, res):
            if res == 0:
                return
            rs = 1 if res < 0 else 0
            for i, f in enumerate(fld):
                if f != 0:
                    fs = 1 if f < 0 else 0
                    wset(woff, i, wget(woff, i) + (1 if fs == rs else -1))
        bases = (model_off, model_off + 0x22030, model_off + 0x44060, model_off + 0x66090)
        outs = [ring.read(cur + i) for i in range(4)]
        prev = [ring.read(cur - 4 + i) for i in range(4)]
        ds = []
        total_price = 0
        for st in range(4):
            if st == 0:
                vec = fc[:4]
            elif st == 1:
                vec = fc[:4] + [d1s]
            elif st == 2:
                vec = fc[:4] + [d1s, d2s]
            else:
                vec = fc[:4] + [d1s, d2s, d3s, 0]
            pv = s32(dot_w(vec, bases[st] + 8) +
                     (dot_w(frA, bases[st] + 0x18) + dot_w(frB, bases[st] + 0x28) if stride != 0 else 0) + 0x800) >> 12
            cell = bases[st] + 0x38 + self._gauge(pv) * 0x2200 + self._gauge(fc[st]) * 0x220 + self._gauge(frA[st]) * 0x22
            delta = (outs[st] - prev[st]) & 0xFF
            res = s8(delta - pv)
            code = zigzag_s8(res)
            sym = code_to_raw_sym(code)
            total_price += cdf_price(m78, cell, sym)
            cdf_update16(m78, cell, sym, TGT16_1C00, 7)
            if res != 0:
                update(bases[st] + 8, vec, res)
                if stride != 0:
                    update(bases[st] + 0x18, frA, res)
                    update(bases[st] + 0x28, frB, res)
            ds.append(delta)
            dsv = delta - 256 if delta >= 128 else delta
            if st == 0:
                d1s = dsv
            elif st == 1:
                d2s = dsv
            elif st == 2:
                d3s = dsv
        return total_price

    def _raw32_rec1_ctx(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        stride = int(stride)
        arr = [ring.read(cur - 8 + i) for i in range(12)]
        if stride != 0:
            row = [ring.read(cur + stride - 4 + i) for i in range(8)]
        else:
            row = arr[:8]
        z = []
        for i in range(4):
            f = (((2 * arr[i + 4] - arr[i] - row[i]) & 0xFFFF) >> 1) & 0xFF
            z.append(zigzag_s8(f))
        prev_or = arr[4] | arr[5] | arr[6] | arr[7]
        prev_bl = prev_or.bit_length()
        z_or = (z[0] | z[1] | z[2] | z[3]) & 0xFF
        if z_or == 0:
            bsr = 0
            E = 0
        else:
            bsr = z_or.bit_length() - 1
            E = (((z[0] >> bsr) & 1) | (((z[1] >> bsr) & 1) << 1) |
                 (((z[2] >> bsr) & 1) << 2) | (((z[3] >> bsr) & 1) << 3))
        return prev_bl, bsr, E, arr, row

    def _raw32_rec1_decB(self, r, model_off, stride, cur, want_price=False):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = self._raw32_rec1_ctx(model_off, stride, cur)
        cell = model_off + 0x880c8 + prev_bl * 0x1000 + bsr * 0x200 + E * 0x20
        sym, ctz, price = decode_sym9_price(r, m78, cell)
        val = 0
        if sym > 0:
            tb = model_off + 0x910c8 + bsr * 0x11000
            slot = tb + E * 0x22 + (sym - 1) * 0x220
            sf, _, pr = decode_sym16_tree_price(r, m78, slot)
            price += pr
            val = A220[sf]
            ORp = sf
            r14 = tb + sf * 0x1100 + (sym - 2) * 0x220
            for g in range(sym - 2, -1, -1):
                slot = r14 + ORp * 0x22
                sg, _, pr = decode_sym16_tree_price(r, m78, slot)
                price += pr
                ORp |= sg
                val = A220[sg] + val * 2
                r14 -= 0x220
        rs = [(val >> (8 * i)) & 0xFF for i in range(4)]
        def inv(r8, prev, above):
            u = ((r8 + 1) & 0xFFFF) if (r8 & 1) == 0 else ((-r8) & 0xFFFF)
            return ((((u + prev + above) & 0xFFFF) >> 1) & 0xFF)
        if int(stride) != 0:
            above = [ring.read(cur + int(stride) + i) for i in range(4)]
        else:
            above = [arr[4], arr[5], arr[6], arr[7]]
        out = bytes(inv(rs[i], arr[4 + i], above[i]) for i in range(4))
        if want_price:
            return price, out
        return out

    def _raw32_rec1_cost(self, model_off, stride, cur):
        m78 = self.m78
        ring = self.ring
        prev_bl, bsr, E, arr, row = self._raw32_rec1_ctx(model_off, stride, cur)
        cell = model_off + 0x880c8 + prev_bl * 0x1000 + bsr * 0x200 + E * 0x20
        outs = [ring.read(cur + i) for i in range(4)]
        if int(stride) != 0:
            above = [ring.read(cur + int(stride) + i) for i in range(4)]
        else:
            above = [arr[4], arr[5], arr[6], arr[7]]
        rs = []
        for i in range(4):
            prevb = arr[4 + i]
            ab = above[i]
            a = (prevb + ab + 1) >> 1
            rs.append(zigzag_s8((outs[i] - a) & 0xFF))
        sym = max(r.bit_length() for r in rs)
        total_price = cdf_price(m78, cell, sym, 0)
        cdf_update16(m78, cell, sym, TGT9_1AA0, 6)
        if sym > 0:
            tb = model_off + 0x910c8 + bsr * 0x11000
            def group_sym(pos):
                return (((rs[0] >> pos) & 1) | (((rs[1] >> pos) & 1) << 1) |
                        (((rs[2] >> pos) & 1) << 2) | (((rs[3] >> pos) & 1) << 3))
            sg0 = group_sym(sym - 1)
            slot = tb + E * 0x22 + (sym - 1) * 0x220
            total_price += cdf16_cost(m78, slot, sg0)
            ORp = sg0
            r14 = tb + sg0 * 0x1100 + (sym - 2) * 0x220
            for g in range(sym - 2, -1, -1):
                sg = group_sym(g)
                slot = r14 + ORp * 0x22
                total_price += cdf16_cost(m78, slot, sg)
                ORp |= sg
                r14 -= 0x220
        return total_price

    def _dxt3_state4(self, r, cur, stride):
        ring = self.ring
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
        feats = [
            lambda: (x12, z16, x12),
            lambda: (n[0], z20, z16),
            lambda: (n[1], z24, z20),
            lambda: (n[2], z28, z24),
            lambda: (x28, n[0], x12),
            lambda: (n[4], n[1], n[0]),
            lambda: (n[5], n[2], n[1]),
            lambda: (n[6], n[3], n[2]),
            lambda: (y12, n[4], x28),
            lambda: (n[8], n[5], n[4]),
            lambda: (n[9], n[6], n[5]),
            lambda: (n[10], n[7], n[6]),
            lambda: (y28, n[8], y12),
            lambda: (n[12], n[9], n[8]),
            lambda: (n[13], n[10], n[9]),
            lambda: (n[14], n[11], n[10]),
        ]
        m70 = self.m70
        for i in range(16):
            A, B, C = feats[i]()
            cell = 0x285C00 + A * 0x2200 + B * 0x220 + C * 0x22
            sym, _ = decode_sym16(r, m70, cell, TGT16_1F00, 6)
            n[i] = sym
        out = bytes(((n[2 * i]) | (n[2 * i + 1] << 4)) & 0xFF
                    for i in range(8))
        return out

    def _state3(self, r, cur, c50):
        """State 3: DXT1/3/5 four-byte colour index block (0x140031740/0x1400319f0)."""
        ring = self.ring
        m70 = self.m70

        def u8(idx):
            return ring.read(idx)
        def u16(idx):
            return u8(idx) | (u8(idx + 1) << 8)
        def u32(idx):
            return (u8(idx) | (u8(idx + 1) << 8) |
                    (u8(idx + 2) << 16) | (u8(idx + 3) << 24))

        w0 = u16(cur - 4)
        w1 = u16(cur - 2)
        diff, local_c4, order = _colors_fe0(w0, w1)
        local_50 = [(order >> (8 * i)) & 0xFF for i in range(4)]
        uVar32 = diff.bit_length()
        cond = (w1 <= w0 and w0 != w1)
        lVar1 = 0xA6800 + (0x1240 if cond else 0) + uVar32 * 0x2480

        prev = cur - self.ctx_mask - 5
        prev_w0 = u16(prev)
        prev_w1 = u16(prev + 2)
        prev_idx = u32(prev + 4)
        local_4c = _colors_f90(prev_w0, prev_w1)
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
            local_c8 = _colors_f90(rw0, rw1)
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
        uVar28 = _nearest4(local_c4, uVar33)
        lVar29 = uVar28 * 0x10 + lVar1
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        uVar28 = _nearest4(local_c4, uVar31)
        lVar29 = local_b8 * 0x40 + lVar1 + uVar28 * 0x10
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        uVar17 = _nearest4(local_c4, bVar21 & 0xFF)
        lVar29 = uVar18 * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        uVar17 = _nearest4(local_c4, uVar31 & 0xFF)
        lVar29 = uVar32 * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        uVar17 = _nearest4(local_c4, uVar22 & 0xFF)
        lVar29 = (local_b8 + 4) * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        uVar17 = _nearest4(local_c4, uVar30 & 0xFF)
        lVar29 = (local_88 + 4) * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        uVar17 = _nearest4(local_c4, uVar24 & 0xFF)
        lVar29 = (uVar31 + 4) * 0x40 + lVar1 + uVar17 * 0x10
        sym, _lo, _hi = _dec4_2d40(r, m70, lVar29 + 0x1000)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        sym, _lo, _hi = _dec4_2d40(r, m70, off)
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
        iVar19, _lo, _hi = _dec4_2d40(r, m70, off)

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
        return out

    def _state2(self, r, cur, c50):
        """State 2: DXT1/3/5 four-byte colour endpoint block (0x140033130)."""
        ring = self.ring
        m70 = self.m70

        def u8(idx):
            return ring.read(idx)
        def u16(idx):
            return u8(idx) | (u8(idx + 1) << 8)
        def u32(idx):
            return (u8(idx) | (u8(idx + 1) << 8) |
                    (u8(idx + 2) << 16) | (u8(idx + 3) << 24))

        prev = cur - self.ctx_mask - 1
        pw0 = u16(prev)
        pw1 = u16(prev + 2)
        pidx = u32(prev + 4)
        prev0 = _expand565(pw0)
        prev1 = _expand565(pw1)
        ctx = {'prev0': prev0, 'prev1': prev1,
               'row0': prev0, 'row1': prev1,
               'sel_max': prev0, 'sel_min': prev1,
               'out0': 0, 'out1': 0}
        if c50 != 0:
            row = cur + c50
            rw0 = u16(row)
            rw1 = u16(row + 2)
            ridx = u32(row + 4)
            row0 = _expand565(rw0)
            row1 = _expand565(rw1)
            ctx['row0'] = row0
            ctx['row1'] = row1
            prevcand = [prev0, prev1, 0, 0]
            if prev0 > prev1:
                prevcand[2] = _interp_pack(prev0 * 2 + prev1)
                prevcand[3] = _interp_pack(prev0 + prev1 * 2)
            else:
                prevcand[2] = ((prev0 + prev1) >> 1) & 0x1F3F1F
                prevcand[3] = 0
            rowcand = [row0, row1, 0, 0]
            if row0 > row1:
                rowcand[2] = _interp_pack(row0 * 2 + row1)
                rowcand[3] = _interp_pack(row0 + row1 * 2)
            else:
                rowcand[2] = ((row0 + row1) >> 1) & 0x1F3F1F
                rowcand[3] = 0
            # previous-block selected candidates from pidx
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
            # row-above selected candidates from ridx bits 24,26,28,30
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

        decs = (_rec0_decode, _rec1_decode, _rec2_decode)
        costs_fns = (_rec0_cost, _rec1_cost, _rec2_cost)
        dmx = self.params['dmX']
        if dmx < 3:
            decs[dmx](r, ctx, m70, False)
        else:
            v = self.predictor_state[0] & 0xFFFF
            sel = (v >> 13) & 3
            weight = v & 0x1FFF
            if sel > 2:
                sel = 2
            costs = [0, 0, 0]
            costs[sel] = decs[sel](r, ctx, m70, True)
            for i in range(3):
                if i != sel:
                    costs[i] = costs_fns[i](ctx, m70)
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

        res = _rgb565_from_E(ctx['out0']) | (_rgb565_from_E(ctx['out1']) << 16)
        return 4, (res >> 24) & 0xFF, bytes((res & 0xFF, (res >> 8) & 0xFF,
                                             (res >> 16) & 0xFF, (res >> 24) & 0xFF))

    # ------------------------------------------------------------------
    # DXT5 alpha state decoders (agent_alpha)
    # ------------------------------------------------------------------
    def _state0_recB(self, r, DS, dmY):
        buf = self.b70.buf
        A, B, C, D, E, F, c50 = DS
        if dmY == 0:
            feat = ((abs(A-B) + abs(C-D)) >> 1) & 0xFF
            h1 = feat.bit_length()
            h2 = (abs(E-F) & 0xFF).bit_length()
            cell = 0xB8C00 + h1*0x120 + h2*0x20
            sym, ctz = _cdf9(buf, cell, r)
            accA = 0; accB = 0
            if ctz != 1:
                tbase = 0xB9620 + h2*0x800 + (ctz-2)*0x100
                node = 0
                for lev in range(ctz-1):
                    po = tbase + lev*0x20 + node*8
                    bitA = _bin_bits(buf, po, r, 14, 4)
                    bitB = _bin_bits(buf, po + 2 + 2*bitA, r, 14, 4)
                    accA = bitA + 2*accA
                    accB = bitB + 2*accB
                    node = bitB + 2*bitA
            def zig(y):
                if y & 1:
                    return -((y+1) >> 1)
                return y >> 1
            return ((E + zig(accA)) & 0xFF, (F + zig(accB)) & 0xFF)
        if dmY == 1:
            S = abs(C-D) + abs(A-B)
            base = (S >> 7)*0x22 + ((E+F) >> 3)*0x88
            symA, ctzA = _cdf16(buf, base + 0xDFE20, r, 7, ALPHA_TGT16_1C00)
            symB, ctzB = _cdf16(buf, base + symA*0x2200 + 0xBDE20, r, 7, ALPHA_TGT16_1C00)
            comb = (ctzA << 4) + ctzB - 0x11
            bl = (S >> 2).bit_length()
            boff = 0xE2020 + bl*4 + (2 if C <= D else 0)
            b = _bin_bits(buf, boff, r, 15, 6)
            symD, ctzD = _cdf16(buf, 0x126040 + comb*0x44 + b*0x22, r, 7, ALPHA_TGT16_1C00)
            symE, ctzE = _cdf16(buf, 0xE2040 + comb*0x44 + symD*0x4400 + b*0x22, r, 7, ALPHA_TGT16_1C00)
            comb2 = (ctzD << 4) + ctzE - 0x11
            v = -comb2 if b else comb2
            out0 = comb + (v >> 1) + (v & 1)
            return (out0 & 0xFF, (out0 - v) & 0xFF)
        if dmY == 2:
            absCD = abs(C-D)
            bl1 = absCD.bit_length()
            flag = 1 if C <= D else 0
            b = _bin_bits(buf, 0x12A440 + bl1*4 + flag*2, r, 15, 6)
            h = ((A+B) >> 2).bit_length()
            base0 = bl1*0x220 + b*0x22 + h*0x44
            sym1, ctz1 = _cdf16(buf, 0x14C480 + base0, r, 7, ALPHA_TGT16_1C00)
            sym2, ctz2 = _cdf16(buf, 0x12A480 + base0 + sym1*0x2200, r, 7, ALPHA_TGT16_1C00)
            comb = (ctz1 << 4) + ctz2 - 0x11
            cap = min(sym1.bit_length(), 7)
            base1 = ((E+F) >> 5)*0x110 + cap*0x22
            sym3, ctz3 = _cdf16(buf, 0x15F680 + base1, r, 7, ALPHA_TGT16_1C00)
            sym4, ctz4 = _cdf16(buf, 0x14E680 + base1 + sym3*0x1100, r, 7, ALPHA_TGT16_1C00)
            v = -comb if b else comb
            out0 = (sym3*16 + sym4) + (v >> 1) + (v & 1)
            return (out0 & 0xFF, (out0 - v) & 0xFF)
        if dmY == 3:
            capF = min(F.bit_length(), 7)
            baseE = (E >> 2)*0x110
            sym1, ctz1 = _cdf16(buf, 0x1A4780 + baseE + capF*0x22, r, 7, ALPHA_TGT16_1C00)
            sym2, ctz2 = _cdf16(buf, 0x160780 + baseE + sym1*0x4400 + capF*0x22, r, 7, ALPHA_TGT16_1C00)
            B1 = (ctz1 << 4) + ctz2 - 0x11
            capB1 = min(B1.bit_length(), 7)
            baseF = (F >> 2)*0x110
            sym3, ctz3 = _cdf16(buf, 0x1ECB80 + baseF + capB1*0x22, r, 7, ALPHA_TGT16_1C00)
            sym4, ctz4 = _cdf16(buf, 0x1A8B80 + baseF + sym3*0x4400 + capB1*0x22, r, 7, ALPHA_TGT16_1C00)
            B2 = (ctz3 << 4) + ctz4 - 0x11
            return (B1 & 0xFF, B2 & 0xFF)
        raise DecodeError("dxt5 alpha endpoint adaptive selector not implemented")

    # ---- adaptive table-B cost/decA + selector (dmY == 4) ----
    def _state0_decA(self, rec, r, DS):
        buf = self.b70.buf
        A, B, C, D, E, F, c50 = DS
        if rec == 0:
            feat = ((abs(A-B) + abs(C-D)) >> 1) & 0xFF
            h1 = feat.bit_length()
            h2 = (abs(E-F) & 0xFF).bit_length()
            cell = 0xB8C00 + h1*0x120 + h2*0x20
            sym, ctz, price = _cdf9_p(buf, cell, r)
            accA = 0; accB = 0
            if ctz != 1:
                tbase = 0xB9620 + h2*0x800 + (ctz-2)*0x100
                node = 0
                for lev in range(ctz-1):
                    po = tbase + lev*0x20 + node*8
                    bitA, pr = _bin_bits_p(buf, po, r, 14, 4, 1)
                    price += pr
                    bitB, pr = _bin_bits_p(buf, po + 2 + 2*bitA, r, 14, 4, 1)
                    price += pr
                    accA = bitA + 2*accA
                    accB = bitB + 2*accB
                    node = bitB + 2*bitA
            def zig(y):
                return -((y+1) >> 1) if (y & 1) else (y >> 1)
            out0 = (E + zig(accA)) & 0xFF
            out1 = (F + zig(accB)) & 0xFF
            return out0, out1, price
        if rec == 1:
            S = abs(C-D) + abs(A-B)
            base = (S >> 7)*0x22 + ((E+F) >> 3)*0x88
            symA, ctzA, pA = _cdf16_p(buf, base + 0xDFE20, r, 7, ALPHA_TGT16_1C00)
            symB, ctzB, pB = _cdf16_p(buf, base + symA*0x2200 + 0xBDE20, r, 7, ALPHA_TGT16_1C00)
            comb = (ctzA << 4) + ctzB - 0x11
            bl = (S >> 2).bit_length()
            boff = 0xE2020 + bl*4 + (2 if C <= D else 0)
            b, pr = _bin_bits_p(buf, boff, r, 15, 6, 2)
            symD, ctzD, pD = _cdf16_p(buf, 0x126040 + comb*0x44 + b*0x22, r, 7, ALPHA_TGT16_1C00)
            symE, ctzE, pE = _cdf16_p(buf, 0xE2040 + comb*0x44 + symD*0x4400 + b*0x22, r, 7, ALPHA_TGT16_1C00)
            comb2 = (ctzD << 4) + ctzE - 0x11
            v = -comb2 if b else comb2
            out0 = comb + (v >> 1) + (v & 1)
            out1 = out0 - v
            return out0, out1, pA + pB + pr + pD + pE
        if rec == 2:
            absCD = abs(C-D)
            bl1 = absCD.bit_length()
            flag = 1 if C <= D else 0
            b, pr0 = _bin_bits_p(buf, 0x12A440 + bl1*4 + flag*2, r, 15, 6, 2)
            h = ((A+B) >> 2).bit_length()
            base0 = bl1*0x220 + b*0x22 + h*0x44
            sym1, ctz1, p1 = _cdf16_p(buf, 0x14C480 + base0, r, 7, ALPHA_TGT16_1C00)
            sym2, ctz2, p2 = _cdf16_p(buf, 0x12A480 + base0 + sym1*0x2200, r, 7, ALPHA_TGT16_1C00)
            comb = (ctz1 << 4) + ctz2 - 0x11
            cap = min(sym1.bit_length(), 7)
            base1 = ((E+F) >> 5)*0x110 + cap*0x22
            sym3, ctz3, p3 = _cdf16_p(buf, 0x15F680 + base1, r, 7, ALPHA_TGT16_1C00)
            sym4, ctz4, p4 = _cdf16_p(buf, 0x14E680 + base1 + sym3*0x1100, r, 7, ALPHA_TGT16_1C00)
            v = -comb if b else comb
            out0 = (sym3*16 + sym4) + (v >> 1) + (v & 1)
            out1 = out0 - v
            return out0, out1, pr0 + p1 + p2 + p3 + p4
        if rec == 3:
            capF = min(F.bit_length(), 7)
            baseE = (E >> 2)*0x110
            sym1, ctz1, p1 = _cdf16_p(buf, 0x1A4780 + baseE + capF*0x22, r, 7, ALPHA_TGT16_1C00)
            sym2, ctz2, p2 = _cdf16_p(buf, 0x160780 + baseE + sym1*0x4400 + capF*0x22, r, 7, ALPHA_TGT16_1C00)
            B1 = (ctz1 << 4) + ctz2 - 0x11
            capB1 = min(B1.bit_length(), 7)
            baseF = (F >> 2)*0x110
            sym3, ctz3, p3 = _cdf16_p(buf, 0x1ECB80 + baseF + capB1*0x22, r, 7, ALPHA_TGT16_1C00)
            sym4, ctz4, p4 = _cdf16_p(buf, 0x1A8B80 + baseF + sym3*0x4400 + capB1*0x22, r, 7, ALPHA_TGT16_1C00)
            B2 = (ctz3 << 4) + ctz4 - 0x11
            return B1, B2, p1 + p2 + p3 + p4
        raise DecodeError("bad alpha record")

    def _state0_cost(self, rec, DS, out0, out1):
        buf = self.b70.buf
        A, B, C, D, E, F, c50 = DS
        if rec == 0:
            feat = ((abs(A-B) + abs(C-D)) >> 1) & 0xFF
            h1 = feat.bit_length()
            h2 = (abs(E-F) & 0xFF).bit_length()
            def zz(d):
                return (((d << 1) if d >= 0 else ((-d << 1) - 1)) & 0xFF)
            yA = zz(out0 - E)
            yB = zz(out1 - F)
            sym = (yA | yB).bit_length()
            cell = 0xB8C00 + h1*0x120 + h2*0x20
            price = _cdf9_cost_sym(buf, cell, sym)
            if sym:
                tbase = 0xB9620 + h2*0x800 + (sym-1)*0x100
                node = 0
                for lev in range(sym):
                    bitpos = sym - 1 - lev
                    ba = (yA >> bitpos) & 1
                    bb = (yB >> bitpos) & 1
                    po = tbase + lev*0x20 + node*8
                    p = _rdw(buf, po)
                    if ba:
                        price += _aprice((0x4000 - p) >> 1)
                        p = (p - (p >> 4)) & 0xFFFF
                    else:
                        price += _aprice(p >> 1)
                        p = (p + ((0x4000 - p) >> 4)) & 0xFFFF
                    _wrw(buf, po, p)
                    po2 = po + 2 + 2*ba
                    p = _rdw(buf, po2)
                    if bb:
                        price += _aprice((0x4000 - p) >> 1)
                        p = (p - (p >> 4)) & 0xFFFF
                    else:
                        price += _aprice(p >> 1)
                        p = (p + ((0x4000 - p) >> 4)) & 0xFFFF
                    _wrw(buf, po2, p)
                    node = bb + 2*ba
            return price
        if rec == 1:
            S = abs(C-D) + abs(A-B)
            base = (S >> 7)*0x22 + ((E+F) >> 3)*0x88
            Bsum = out0 + out1
            v = out0 - out1
            symA = (Bsum >> 5) & 0xF
            symB = (Bsum >> 1) & 0xF
            b = 1 if v < 1 else 0
            av = v if v >= 0 else -v
            symD = av >> 4
            symE = av & 0xF
            comb = (symA << 4) | symB
            price = _cdf16_cost_sym(buf, base + 0xDFE20, symA, 7, ALPHA_TGT16_1C00)
            price += _cdf16_cost_sym(buf, base + symA*0x2200 + 0xBDE20, symB, 7, ALPHA_TGT16_1C00)
            bl = (S >> 2).bit_length()
            boff = 0xE2020 + bl*4 + (2 if C <= D else 0)
            p = _rdw(buf, boff)
            if b:
                price += _aprice((0x8000 - p) >> 2)
                p = (p - (p >> 6)) & 0xFFFF
            else:
                price += _aprice(p >> 2)
                p = (p + ((0x8000 - p) >> 6)) & 0xFFFF
            _wrw(buf, boff, p)
            offD = 0x126040 + comb*0x44 + b*0x22
            price += _cdf16_cost_sym(buf, offD, symD, 7, ALPHA_TGT16_1C00)
            offE = 0xE2040 + comb*0x44 + symD*0x4400 + b*0x22
            price += _cdf16_cost_sym(buf, offE, symE, 7, ALPHA_TGT16_1C00)
            return price
        if rec == 2:
            absCD = abs(C-D)
            bl1 = absCD.bit_length()
            Bsum = out0 + out1
            v = out0 - out1
            b = 1 if v < 1 else 0
            av = v if v >= 0 else -v
            flag = 1 if C <= D else 0
            boff = 0x12A440 + bl1*4 + flag*2
            p = _rdw(buf, boff)
            if b:
                price = _aprice((0x8000 - p) >> 2)
                p = (p - (p >> 6)) & 0xFFFF
            else:
                price = _aprice(p >> 2)
                p = (p + ((0x8000 - p) >> 6)) & 0xFFFF
            _wrw(buf, boff, p)
            h = ((A+B) >> 2).bit_length()
            base0 = bl1*0x220 + b*0x22 + h*0x44
            sym1 = av >> 4
            sym2 = av & 0xF
            price += _cdf16_cost_sym(buf, 0x14C480 + base0, sym1, 7, ALPHA_TGT16_1C00)
            price += _cdf16_cost_sym(buf, 0x12A480 + base0 + sym1*0x2200, sym2, 7, ALPHA_TGT16_1C00)
            cap = min(sym1.bit_length(), 7)
            base1 = ((E+F) >> 5)*0x110 + cap*0x22
            sym3 = (Bsum >> 5) & 0xF
            sym4 = (Bsum >> 1) & 0xF
            price += _cdf16_cost_sym(buf, 0x15F680 + base1, sym3, 7, ALPHA_TGT16_1C00)
            price += _cdf16_cost_sym(buf, 0x14E680 + base1 + sym3*0x1100, sym4, 7, ALPHA_TGT16_1C00)
            return price
        if rec == 3:
            B1 = out0
            B2 = out1
            sym1 = (B1 >> 4) & 0xF
            sym2 = B1 & 0xF
            sym3 = (B2 >> 4) & 0xF
            sym4 = B2 & 0xF
            capF = min(F.bit_length(), 7)
            baseE = (E >> 2)*0x110
            price = _cdf16_cost_sym(buf, 0x1A4780 + baseE + capF*0x22, sym1, 7, ALPHA_TGT16_1C00)
            price += _cdf16_cost_sym(buf, 0x160780 + baseE + sym1*0x4400 + capF*0x22, sym2, 7, ALPHA_TGT16_1C00)
            capB1 = min(B1.bit_length(), 7)
            baseF = (F >> 2)*0x110
            price += _cdf16_cost_sym(buf, 0x1ECB80 + baseF + capB1*0x22, sym3, 7, ALPHA_TGT16_1C00)
            price += _cdf16_cost_sym(buf, 0x1A8B80 + baseF + sym3*0x4400 + capB1*0x22, sym4, 7, ALPHA_TGT16_1C00)
            return price
        raise DecodeError("bad alpha record")

    def _state0_adaptive(self, r, DS):
        v = self.predictor_state[1] & 0xFFFF
        sel = (v >> 13) & 3
        weight = v & 0x1FFF
        # selected record decodes (also produces outputs used by costs of other records)
        out0, out1, csel = self._state0_decA(sel, r, DS)
        costs = [0, 0, 0, 0]
        costs[sel] = csel
        for i in range(4):
            if i != sel:
                costs[i] = self._state0_cost(i, DS, out0, out1)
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
        return out0 & 0xFF, out1 & 0xFF

    def _state0(self, r, cur, c50):
        ring = self.ring
        C = ring.read(cur - 16)
        D = ring.read(cur - 15)
        D1 = (ring.read(cur - 13) << 8) | (ring.read(cur - 12) << 16)
        D2 = (ring.read(cur - 10) << 8) | (ring.read(cur - 9) << 16)
        candC = _pal8(C, D)
        if c50 != 0:
            A = ring.read(cur + c50)
            B = ring.read(cur + c50 + 1)
            D3 = (ring.read(cur + c50 + 6) << 8) | (ring.read(cur + c50 + 7) << 16)
            candR = _pal8(A, B)
            vals = (
                candC[(D2 >> 21) & 7], candC[(D1 >> 9) & 7],
                candC[(D1 >> 21) & 7], candC[(D2 >> 9) & 7],
                candR[(D3 >> 12) & 7], candR[(D3 >> 15) & 7],
                candR[(D3 >> 18) & 7], candR[(D3 >> 21) & 7],
            )
            E = max(vals); F = min(vals)
        else:
            A = C; B = D; E = C; F = D
        DS = (A, B, C, D, E, F, c50)
        dmY = self.params['dmY']
        if dmY >= 4:
            return self._state0_adaptive(r, DS)
        return self._state0_recB(r, DS, dmY)

    def _state1(self, r, cur, c50):
        ring = self.ring
        a = ring.read(cur - 2)
        b = ring.read(cur - 1)
        c0 = ring.read(cur - 18)
        d0 = ring.read(cur - 17)
        D1 = (ring.read(cur - 15) << 8) | (ring.read(cur - 14) << 16)
        D2 = (ring.read(cur - 12) << 8) | (ring.read(cur - 11) << 16)
        curpal = _pal8(a, b)
        perm = _perm_ab(a, b)
        diff = a - b
        if diff < 0:
            diff = -diff
        if diff == 0:
            bucket = 0
        else:
            bl = diff.bit_length()
            bucket = bl if bl < 5 else bl - 1
        base = 0x1F0F80 + bucket*0x12990
        pc = _pal8(c0, d0)
        val0 = pc[(D1 >> 9) & 7]
        val1 = pc[(D1 >> 21) & 7]
        val2 = pc[(D2 >> 9) & 7]
        val3 = pc[(D2 >> 21) & 7]
        if c50 != 0:
            rc = _pal8(ring.read(cur + c50 - 2), ring.read(cur + c50 - 1))
            D3 = (ring.read(cur + c50 + 4) << 8) | (ring.read(cur + c50 + 5) << 16)
            r0 = rc[(D3 >> 12) & 7]
            r1 = rc[(D3 >> 15) & 7]
            r2 = rc[(D3 >> 18) & 7]
            r3 = rc[(D3 >> 21) & 7]
        else:
            r0 = r1 = r2 = r3 = 0
        buf = self.b70.buf
        s = [0]*17
        c = [0]*17
        q = [0]*17

        def decR(row, target):
            j = _nearest8(curpal, target)
            addr = base + 0x12000 + row*0x90 + j*0x12
            return _cdf8(buf, addr, r)

        def decP(plane, idx):
            addr = base + plane*0x2400 + idx*0x12
            return _cdf8(buf, addr, r)

        s[1], c[1] = decR(0, r0)
        s[2], c[2] = decR(c[1], _refl(r0, r1, curpal[s[1]]))
        s[3], c[3] = decR(c[2], _refl(r1, r2, curpal[s[2]]))
        s[4], c[4] = decR(c[3], _refl(r2, r3, curpal[s[3]]))
        s[5], c[5] = decR(c[1] + 8, _refl(val0, val1, curpal[s[1]]))
        for i in range(1, 6):
            q[i] = perm[s[i]]
        s[6], c[6] = decP(_refl(q[1], q[2], q[5]), (s[1] << 6) | (s[2] << 3) | s[5])
        q[6] = perm[s[6]]
        s[7], c[7] = decP(_refl(q[2], q[3], q[6]), (s[2] << 6) | (s[3] << 3) | s[6])
        q[7] = perm[s[7]]
        s[8], c[8] = decP(_refl(q[3], q[4], q[7]), (s[3] << 6) | (s[4] << 3) | s[7])
        q[8] = perm[s[8]]
        s[9], c[9] = decR(c[5] + 8, _refl(val1, val2, curpal[s[5]]))
        q[9] = perm[s[9]]
        s[10], c[10] = decP(_refl(q[5], q[6], q[9]), (s[5] << 6) | (s[6] << 3) | s[9])
        q[10] = perm[s[10]]
        s[11], c[11] = decP(_refl(q[6], q[7], q[10]), (s[6] << 6) | (s[7] << 3) | s[10])
        q[11] = perm[s[11]]
        s[12], c[12] = decP(_refl(q[7], q[8], q[11]), (s[7] << 6) | (s[8] << 3) | s[11])
        q[12] = perm[s[12]]
        s[13], c[13] = decR(c[9] + 8, _refl(val2, val3, curpal[s[9]]))
        q[13] = perm[s[13]]
        s[14], c[14] = decP(_refl(q[9], q[10], q[13]), (s[9] << 6) | (s[10] << 3) | s[13])
        q[14] = perm[s[14]]
        s[15], c[15] = decP(_refl(q[10], q[11], q[14]), (s[10] << 6) | (s[11] << 3) | s[14])
        q[15] = perm[s[15]]
        s[16], c[16] = decP(_refl(q[11], q[12], q[15]), (s[11] << 6) | (s[12] << 3) | s[15])
        lo = _pack8(s[1:9])
        hi = _pack8(s[9:17])
        out = lo | (hi << 24)
        return bytes(((out >> (8*i)) & 0xFF) for i in range(6))

    def _raw_make_cur_buf(self, bs, cur):
        """Write already-decoded pixel bytes into ring at cur (for cost reads)."""
        if isinstance(bs, int):
            bs = bytes([bs & 0xFF])
        for i, bb in enumerate(bs):
            self.ring.write(cur + i, bb)

    def _raw_cost_rec(self, sid, rec, stride, p_ring):
        if sid == 5 and rec == 0:
            return self._raw8_rec0_cost(0, stride, p_ring)
        if sid == 5 and rec == 1:
            return self._raw8_rec1_cost(0, stride, p_ring)
        if sid == 6 and rec == 0:
            return self._raw16_rec0_cost(0x23A38, stride, p_ring)
        if sid == 6 and rec == 1:
            return self._raw16_rec1_cost(0x23A38, stride, p_ring)
        if sid == 7 and rec == 0:
            return self._raw24_rec0_cost(0x71EA0, stride, p_ring)
        if sid == 7 and rec == 1:
            return self._raw24_rec1_cost(0x71EA0, stride, p_ring)
        if sid == 8 and rec == 0:
            return self._raw32_rec0_cost(0xEE738, stride, p_ring)
        if sid == 8 and rec == 1:
            return self._raw32_rec1_cost(0xEE738, stride, p_ring)
        raise DecodeError("raw%x rec%d cost not implemented" % (sid - 5, rec))

    def _raw_dec_rec(self, r, sid, rec, stride, cur, mode):
        if rec == 1 and sid == 5:
            if mode == 'A':
                price, b = self._raw8_rec1_decB(r, 0, stride, cur, want_price=True)
                return price, b
            return 0, self._raw8_rec1_decB(r, 0, stride, cur)
        if rec == 1 and sid == 6:
            if mode == 'A':
                price, b = self._raw16_rec1_decB(r, 0x23A38, stride, cur, want_price=True)
                return price, b
            return 0, self._raw16_rec1_decB(r, 0x23A38, stride, cur)
        if rec == 1 and sid == 7:
            if mode == 'A':
                price, b = self._raw24_rec1_decB(r, 0x71EA0, stride, cur, want_price=True)
                return price, b
            return 0, self._raw24_rec1_decB(r, 0x71EA0, stride, cur)
        if rec == 1 and sid == 8:
            if mode == 'A':
                price, b = self._raw32_rec1_decB(r, 0xEE738, stride, cur, want_price=True)
                return price, b
            return 0, self._raw32_rec1_decB(r, 0xEE738, stride, cur)
        if rec == 0:
            if sid == 5:
                if mode == 'A':
                    price, b = self._raw8_rec0_decB(r, 0, stride, cur, want_price=True)
                    return price, b
                return 0, self._raw8_rec0_decB(r, 0, stride, cur)
            if sid == 6:
                if mode == 'A':
                    price, b = self._raw16_rec0_decB(r, 0x23A38, stride, cur, want_price=True)
                    return price, b
                return 0, self._raw16_rec0_decB(r, 0x23A38, stride, cur)
            if sid == 7:
                if mode == 'A':
                    price, b = self._raw24_rec0_decB(r, 0x71EA0, stride, cur, want_price=True)
                    return price, b
                return 0, self._raw24_rec0_decB(r, 0x71EA0, stride, cur)
            if sid == 8:
                if mode == 'A':
                    price, b = self._raw32_rec0_decB(r, 0xEE738, stride, cur, want_price=True)
                    return price, b
                return 0, self._raw32_rec0_decB(r, 0xEE738, stride, cur)
            raise DecodeError("raw state %d not implemented" % sid)
        raise DecodeError("raw state %d record %d not implemented" % (sid, rec))

    def _special_raw_wrapper(self, r, sid, cur, pos_block, stride, X, Y):
        p = self.params
        width = {5: 1, 6: 2, 7: 3, 8: 4}[sid]
        cap = {5: 0x100, 6: 0x200, 7: 0x300, 8: 0x400}[sid]
        # C coordinates: block_idx<<24 | block_pos. cur is ring offset:
        # its low 24 bits are block_pos; keep high bits (block index).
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
                    # map absolute block position back to ring index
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
            _, b = self._raw_dec_rec(r, sid, X, stride, cur, 'B')
            if isinstance(b, int):
                b = bytes([b & 0xFF])
            return b
        # adaptive X == 2
        cell = self.predictor_state[2]
        sel = (cell >> 13) & 7
        if sel > 1:
            raise DecodeError("raw adaptive selector %d" % sel)
        weight = cell & 0x1FFF
        price_sel, b = self._raw_dec_rec(r, sid, sel, stride, cur, 'A')
        if isinstance(b, int):
            b = bytes([b & 0xFF])
        # decA writes decoded bytes to history; mirror into ring so the other
        # record's cost function sees the actual output bytes.
        self._raw_make_cur_buf(b, cur)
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
        return b

    def _special(self, r, sid, cur, pos_block, c50, aux_ctx, last):
        """Returns (nbytes, last_byte, bytes_to_write_to_ring_and_output)."""
        p = self.params
        if sid == 0:
            b = self._state0(r, cur, c50)
            return 2, b[1], b
        if sid == 1:
            b = self._state1(r, cur, c50)
            return 6, b[5], b
        if sid == 2:
            return self._state2(r, cur, c50)
        if sid == 3:
            out = self._state3(r, cur, c50)
            b = out.to_bytes(4, 'little')
            return 4, b[3], b
        if sid == 4:
            b = self._dxt3_state4(r, cur, c50)
            return 8, b[7], b
        if 5 <= sid <= 8:
            gm = p['gm']
            X = gm >> 1
            Y = gm & 1
            b = self._special_raw_wrapper(r, sid, cur, pos_block, c50, X, Y)
            if isinstance(b, int):
                b = bytes([b & 0xFF])
            return len(b), b[-1], b
        raise DecodeError("special model state %d not implemented" % sid)

    def _copy_raw(self, data, offset, length, cur):
        ring = self.ring
        for i in range(length):
            ring.write(cur + i, data[offset + i])
        return (cur + length) % self.dict_bytes

    def decode_block(self, record, block_size, out_sink):
        """Decode one block from a data record using persistent thread state.
        Appends output bytes to out_sink bytearray. Returns consumed bytes."""
        self.produced_total = 0
        self.cur_out = out_sink
        rec_pos = 0
        rlen = len(record)
        while self.produced_total < block_size:
            typ, A, B, C = self.hdr.decode_chunk()
            # c50 from aux C
            if typ >= 1 and typ <= 4:
                unit = typ
            elif 5 <= typ <= 7:
                unit = (2, 4, 4)[typ - 5]
            else:
                unit = 1
            c50 = -(C * unit)
            if typ < 0x25:
                self.ctx_mask = CHUNK_MASK_5A98[typ]
            # type clamp for main ctx row
            if typ == 0x3F:
                if B == 0:
                    break
                # copy B raw bytes from record
                if rec_pos + B > rlen:
                    raise DecodeError("raw chunk exceeds record")
                cur = self.ppos
                self._copy_raw(record, rec_pos, B, cur)
                out_sink.extend(record[rec_pos:rec_pos + B])
                rec_pos += B
                self.ppos = (self.ppos + B) % self.dict_bytes
                self.abs_pos += B
                self.produced_total += B
            else:
                if rec_pos + B > rlen:
                    raise DecodeError("chunk payload exceeds record")
                payload = record[rec_pos:rec_pos + B]
                if B < 4:
                    raise DecodeError("chunk payload too short")
                rec_pos += B
                # run main chunk decode
                produced = self.decode_chunk_main(payload, A, typ, c50, C)
                self.produced_total += produced
        return rec_pos

    def decode_chunk_main(self, payload, nbytes, typ, c50, aux):
        if nbytes == 0:
            return 0
        out_sink = getattr(self, 'cur_out', None)
        r = Rans(struct.unpack_from('<I', payload, 0)[0], payload, 4)
        m16 = self.m16
        ring = self.ring
        dict_bytes = self.dict_bytes
        cm = self.params['cm']
        mask = self.ctx_mask
        # Type 0x3e (packer -dt0 pseudo-type) uses the packer's fixed 0x0f..0x1e
        # context row, not the clamped 0x24 fallback (WP14 fuzz/feature probes).
        row_off = (0x0F if typ == 0x3E else (typ if typ < 0x24 else 0x24)) * 16
        hist = self.hist
        lit_state = self.lit_state
        ppos_start = self.ppos
        cur = ppos_start % dict_bytes
        rel = 0
        total = nbytes
        abs_pos = self.abs_pos
        ldmf_on = self.ldmf is not None
        # initial last byte per original main entry
        block_idx = ppos_start >> 24
        if block_idx >= self.block_count:
            block_idx = 0
        pos_start = ppos_start & 0xFFFFFF
        if pos_start == 0:
            last = ring.read((block_idx * 0x1000000 + 0xFFFFFF) % dict_bytes)
        else:
            last = ring.read((cur - 1) % dict_bytes)
        while rel < total:
            if ldmf_on:
                self._ldmf_advance(abs_pos)
                if abs_pos >= self.ldmf.LD1:
                    res = self.ldmf.take_match(ring, out_sink, cur, dict_bytes, abs_pos)
                    if res is None:
                        raise DecodeError("ldmf no active match")
                    cur, abs_pos, lastb, nb = res
                    if lastb is not None:
                        last = lastb
                    rel += nb
                    lit_state = A2B0[lit_state]
                    continue
            phase = rel & mask
            ctx = ROWS_5B40[row_off + phase]
            sid = STATE_LOOKUP_5AC0[ctx]
            slot_off = ctx * 0x40 + lit_state * 4
            if r.bin(m16, slot_off, 14, 5):
                outcome = 1
            else:
                if sid != 99 and sid <= 8:
                    outcome = 2 if r.bin(m16, slot_off + 2, 14, 5) else 0
                else:
                    outcome = 0
            if outcome == 0:
                byte = self._literal(r, ctx, lit_state, last, cur)
                ring.write(cur, byte)
                if out_sink is not None: out_sink.append(byte)
                cur = (cur + 1) % dict_bytes
                rel += 1
                abs_pos += 1
                last = byte
                lit_state = A260[lit_state]
            elif outcome == 1:
                rep0s = ring.read((cur - hist[0] - 1))
                length, dm1, newst = self._match(r, ctx, lit_state, last, rep0s, hist[0])
                dist = dm1 + 1
                # copy length bytes from cur-dist
                src = (cur - dist) % dict_bytes
                if dist == 1:
                    b = ring.read(src)
                    ring.fill(cur, length, b)
                    if out_sink is not None: out_sink.extend(bytes([b]) * length)
                    last = b
                    cur = (cur + length) % dict_bytes
                else:
                    for _ in range(length):
                        b = ring.read(src)
                        ring.write(cur, b)
                        if out_sink is not None: out_sink.append(b)
                        src = (src + 1) % dict_bytes
                        cur = (cur + 1) % dict_bytes
                        last = b
                rel += length
                abs_pos += length
                lit_state = newst
            else:
                block_pos = ((ppos_start & 0xFFFFFF) + rel) & 0xFFFFFF
                nb, last_new, wbytes = self._special(r, sid, cur, block_pos, c50, aux, last)
                for i, bb in enumerate(wbytes):
                    ring.write(cur + i, bb)
                if out_sink is not None:
                    out_sink.extend(wbytes)
                cur = (cur + nb) % dict_bytes
                rel += nb
                abs_pos += nb
                last = last_new
                lit_state = A2A0[lit_state]
        self.lit_state = lit_state
        self.ppos = cur
        self.abs_pos = abs_pos
        return rel

# ============================================================================
# Section 7: container framing and top-level decode
# ============================================================================

def parse_settings(hdr9):
    w0, w1 = struct.unpack_from('<II', hdr9, 0)
    b8 = hdr9[8]
    return {
        'w0': w0, 'w1': w1, 'b8': b8,
        'bm': w0 & 0xF,
        'bc': (w0 >> 4) & 0xF,
        'bll': (w0 >> 8) & 0xF,
        'blr': (w0 >> 12) & 0xF,
        'blo': (w0 >> 16) & 0xF,
        'pc': (w0 >> 20) & 7,
        'dmY': (w0 >> 23) & 7,
        'dmX': (w0 >> 26) & 7,
        'bit29': (w0 >> 29) & 1,
        'cm': (w0 >> 30) & 1,
        'mtt': (w0 >> 31) & 1,
        'rd': w1 & 0xFF,
        'lm': (w1 >> 8) & 7,
        'rt': (w1 >> 11) & 3,
        'dict': (w1 >> 13) & 0x7F,
        'mt': ((w1 >> 20) & 0xF) + 1,
        'blockbyte': (w1 >> 24) & 0xFF,
        'ldmf': b8 & 1,
        'gm': (b8 >> 1) & 7,
    }

def decode_stream(data):
    if len(data) < 9:
        raise DecodeError("stream too short")
    p = parse_settings(data[:9])
    block_size = (p['blockbyte'] + 1) * 0x200000
    pos = 9
    out = bytearray()
    if p['mtt'] == 0:
        S = p['mt']
        threads = []
        for t in range(S):
            blob = None
            if p['ldmf']:
                if pos + 4 > len(data):
                    raise DecodeError("truncated blob length")
                N = struct.unpack_from('<I', data, pos)[0]; pos += 4
                if pos + N > len(data):
                    raise DecodeError("truncated blob")
                blob = data[pos:pos + N]; pos += N
            if pos + 6 > len(data):
                raise DecodeError("truncated stream header")
            A16, V = struct.unpack_from('<HI', data, pos); pos += 6
            if pos + V > len(data):
                raise DecodeError("truncated H stream")
            H = data[pos:pos + V]; pos += V
            st = DecoderState(p)
            st.hdr.start_stream(H)
            if blob is not None:
                st.init_ldmf(blob)
            threads.append({'state': st, 'blob': blob, 'H': H, 'A16': A16})
        # records in stream order (round-major, thread-minor => record i -> thread i % S)
        idx = 0
        while True:
            if pos + 4 > len(data):
                # Tolerate only 1..3 missing zero terminator bytes after records.
                rem = data[pos:]
                if idx > 0 and 1 <= len(rem) <= 3 and all(b == 0 for b in rem):
                    break
                raise DecodeError("truncated stream terminator")
            L = struct.unpack_from('<I', data, pos)[0]; pos += 4
            if L == 0:
                break
            if pos + L > len(data):
                raise DecodeError("truncated data record")
            rec = data[pos:pos + L]; pos += L
            th = threads[idx % S]
            if L > (th['A16'] << 16):
                raise DecodeError("data record exceeds thread buffer")
            block_buf = bytearray()
            th['state'].decode_block(rec, block_size, block_buf)
            out.extend(block_buf)
            idx += 1
    else:
        # mtt1 independent blocks
        if pos + 2 > len(data):
            raise DecodeError("truncated mtt1 global A")
        pos += 2
        while True:
            if pos + 4 > len(data):
                break
            V = struct.unpack_from('<I', data, pos)[0]; pos += 4
            if V == 0:
                break
            if pos + V > len(data):
                raise DecodeError("truncated mtt1 H")
            H = data[pos:pos + V]; pos += V
            if pos + 4 > len(data):
                raise DecodeError("truncated mtt1 L")
            L = struct.unpack_from('<I', data, pos)[0]; pos += 4
            if pos + L > len(data):
                raise DecodeError("truncated mtt1 data")
            rec = data[pos:pos + L]; pos += L
            st = DecoderState(p)
            st.hdr.start_stream(H)
            block_buf = bytearray()
            st.decode_block(rec, block_size, block_buf)
            out.extend(block_buf)
    return bytes(out)

def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: %s <input.lolz> <output.bin>\n" % argv[0])
        return 2
    try:
        with open(argv[1], 'rb') as f:
            data = f.read()
        out = decode_stream(data)
        with open(argv[2], 'wb') as f:
            f.write(out)
    except DecodeError as e:
        sys.stderr.write("decode error: %s\n" % e)
        return 1
    except (OSError, ValueError, IndexError, struct.error) as e:
        sys.stderr.write("decode error: %s\n" % e)
        return 1
    return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv))
