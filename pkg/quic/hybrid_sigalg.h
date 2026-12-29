/*
 * Opt-in OpenSSL library context offering the hybrid Ed448 + ML-DSA-44 TLS 1.3 signature scheme
 * (private-use code point 0xfe48). Implemented by `hybrid_sigalg.c`.
 */
#ifndef BLOOD_QUIC_HYBRID_SIGALG_H
#define BLOOD_QUIC_HYBRID_SIGALG_H

#include <openssl/types.h>

/*
 * The process-wide library context holding OpenSSL's default provider and the hybrid provider, or
 * NULL when either cannot be loaded (reasons stay on the OpenSSL error queue of the first caller).
 * It is created once, is safe to use from any thread, and is never freed.
 */
OSSL_LIB_CTX *bq_hybrid_libctx(void);

#endif
