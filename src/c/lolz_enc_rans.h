/*
 * lolz_enc_rans.h -- forward event recording and backward rANS encoding for
 * the lolz v22c4b chunk-header (H) stream.
 *
 * The encoder records one event per adaptive decision in forward order while
 * updating the same model buffer arithmetic as the decoder, then encodes the
 * events from last to first (backward rANS) producing the 4-byte state prefix
 * followed by renormalisation bytes.
 */
#ifndef LOLZ_ENC_RANS_H
#define LOLZ_ENC_RANS_H

#include <stddef.h>
#include <stdint.h>

/* Word count of the b90 chunk-header model buffer (0x4a5c bytes). */
#define LOLZ_ENC_HDR_MODEL_WORDS (0x4A5Cu / 2u)

typedef struct lolz_enc_event {
    uint32_t start; /* cumulative interval start in [0, 2^bits) */
    uint16_t freq;  /* interval width (> 0)                        */
    uint16_t bits;  /* scale bits (15 for chunk-header models)     */
} lolz_enc_event;

typedef struct lolz_enc_evvec {
    lolz_enc_event *ev;
    size_t count;
    size_t cap;
    int failed;
} lolz_enc_evvec;

void lolz_enc_evvec_init(lolz_enc_evvec *v);
void lolz_enc_evvec_free(lolz_enc_evvec *v);
void lolz_enc_ev_push(lolz_enc_evvec *v, uint32_t start, uint32_t freq,
                      unsigned bits);

/* Forward-encode one chunk header (type/A/B/C) into the event vector. */
typedef struct lolz_enc_hdr_state {
    uint16_t *m16;    /* b90 model buffer [LOLZ_ENC_HDR_MODEL_WORDS] */
    uint32_t flagctx; /* 0 or 1 same-type context                    */
    uint32_t prev_type;
} lolz_enc_hdr_state;

/* Fill m16 with the decoder-identical initial b90 template. */
void lolz_enc_hdr_model_init(uint16_t *m16);
void lolz_enc_hdr_state_init(lolz_enc_hdr_state *s, uint16_t *m16);

/*
 * Record the chunk-header events for one chunk:
 *   same-type flag (15-bit binary, shift 5) ->
 *   type symbol (16-symbol, escape if needed) ->
 *   tree0 A (output length) ->
 *   tree1 B (payload length) and tree2 C (aux) for non-0x3f types.
 * Sets v->failed on unsupported types or allocation/interval errors.
 */
void lolz_enc_hdr_chunk(lolz_enc_evvec *v, lolz_enc_hdr_state *s,
                        uint8_t type, uint32_t out_len,
                        uint32_t payload_len, uint32_t aux);

/*
 * Backward rANS encode all recorded events.  On success returns the payload
 * length (> 0) and stores a malloc'd buffer in *out_buf (caller frees).  On
 * failure returns 0 and sets *out_buf to NULL.
 */
size_t lolz_enc_rans_flush(const lolz_enc_evvec *v, uint8_t **out_buf);

#endif /* LOLZ_ENC_RANS_H */
