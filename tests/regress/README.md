# Regression streams

`orig_d64m_17m.lolz`: 17 MiB of synthetic text packed by the **original** v22c4b
packer (`-mt1 -d64m`; header dict=32M, block=16M).  loly up to 0.4.0 failed on
it: at the start of each 16 MiB block it took the "previous byte" from the end
of that same block instead of the previous one, so every original stream with a
dictionary above 16 MiB was unreadable past the first 16 MiB.  Encoder and
decoder shared the mistake, so loly-only roundtrips could not show it.

Expected output SHA-256: `5faef65c2d486b0af8b684f79e36712f8a08b99bd476083aa541711f01650826`

## Special tokens and ring clobbering

The original decoder stores a 3-byte raw token with a 4-byte write and a 6-byte
DXT5 token with an 8-byte write, and copies a match whose source runs past a
16 MiB block end in 16-byte steps.  The bytes just ahead of the cursor are
therefore overwritten, and a distance close to the dictionary size reads the
overwritten value.  A special token or match that runs past the end of its
chunk makes the original loop forever.

The streams below were produced from synthetic data by loly builds that did not
yet keep their distances away from the oldest bytes of the window (and, for
`cross_chunk`, that let a token cross the chunk end).  The expected hashes are
what the **original** unpacker writes, which differs from the packer's input.

| stream | covers | expected output SHA-256 |
|---|---|---|
| `tail_raw24.lolz` | match reading the byte after a 3-byte token | `388ee5cac86665a228a53cfbd514aff716f2bec576b9c35562dee6eacde230e3` |
| `tail_dxt5.lolz` | the two bytes after a 6-byte DXT5 token | `3e1cab1469a28370f33f57c5d23df07678cca0597d5bb6fcfb3af09dd9224537` |
| `straddle_copy.lolz` | junk left by a copy across a 16 MiB block end | `d47785c55f630944237dda469d1f257c7cb71a95eea67ba32d3b70668ff9492e` |
| `cross_chunk.lolz` | raw token past the chunk end (original hangs) | must be rejected |

`run.sh [LOLY]` checks these and roundtrips the matching inputs with the
current encoder.  With `LOLY_ORACLE=tools/oracle/oracle.sh` it also unpacks the
new streams with the original.

## ROLZ (`rt=1`) streams

The original packer accepts `-rt1` but in practice emits no class 11 (ROLZ)
tokens, while its unpacker decodes them.  These streams of synthetic data were
written by an experimental ROLZ encoder (not `a --rolz`) and each was checked
with the **original** x64 and x86 unpackers, which write the input back.

| stream | covers | expected output SHA-256 |
|---|---|---|
| `rolz_mix.lolz` | rd field 28 (candidate index above 30), special tokens, data chunks 1 and 3 between ROLZ chunks | `e3ef7e563a3043a06537f3f8fd3779f67f3a940387f0a831a5cdca97a5680a60` |
| `rolz_raw.lolz` | two streams, raw chunks feeding the rings | `e3ef7e563a3043a06537f3f8fd3779f67f3a940387f0a831a5cdca97a5680a60` |
| `rolz_cm0.lolz` | `cm=0`, smallest ring (rd field 0) | `8aecb4bb9c9234e53c0f347336f61af59ed45833e02f4c39512c072c6ad7b676` |
| `rolz_bad_index.lolz` | candidate index past what the ring holds | must be rejected |

`run.sh` also encodes inputs from `gen_inputs.py` with `a --rolz` (levels 1-4,
mtt1, several streams, ldmf spans) and roundtrips them; with `LOLY_ORACLE` the
original unpacks them too.
