/*
 * OpenSSL provider for the hybrid Ed448 + ML-DSA-44 TLS 1.3 signature scheme 0xfe48.
 *
 * A key is a master seed; its three parts derive from SHAKE256(domain || seed). Wire formats:
 * - SubjectPublicKeyInfo: OID 2.25.15706015608844328098153814057505240489 without parameters, then
 *   Ed448 (57) || ML-DSA-44 (1312) || X448 (56) public keys. TLS never uses the X448 part; it is
 *   kept because peers pin a hash over the whole SubjectPublicKeyInfo.
 * - PKCS#8 v1: the same OID and the 32-byte seed as the private key OCTET STRING.
 * - Signature: Ed448 (114) || ML-DSA-44 (2420), both pure and over the same message with the
 *   context string "stencil-node-v2". It is valid only when both halves verify.
 *
 * Every primitive is OpenSSL's own; this file only composes and encodes them. The provider lives in
 * a private OSSL_LIB_CTX, so SSL_CTX objects made in the default context never see or offer it.
 */

#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <openssl/core.h>
#include <openssl/core_dispatch.h>
#include <openssl/core_names.h>
#include <openssl/core_object.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/params.h>
#include <openssl/provider.h>
#include <openssl/tls1.h>

#include "hybrid_sigalg.h"

#define HYB_NAME          "stencil-node-v2"
#define HYB_OID           "2.25.15706015608844328098153814057505240489"
/* Keys are looked up by OID until libssl registers the OID, and by name from then on. */
#define HYB_NAMES         HYB_NAME ":" HYB_OID
#define HYB_PROVIDER      "blood-quic-hybrid"
#define HYB_PROPS         "provider=" HYB_PROVIDER
#define HYB_CONTEXT       "stencil-node-v2"
#define HYB_CODE_POINT    0xfe48u
#define HYB_SECURITY_BITS 128u

#define HYB_SEED_LEN      32u
#define HYB_ED448_LEN     57u
#define HYB_MLDSA_LEN     1312u
#define HYB_X448_LEN      56u
#define HYB_PUB_LEN       (HYB_ED448_LEN + HYB_MLDSA_LEN + HYB_X448_LEN)
#define HYB_ED448_SIG_LEN 114u
#define HYB_MLDSA_SIG_LEN 2420u
#define HYB_SIG_LEN       (HYB_ED448_SIG_LEN + HYB_MLDSA_SIG_LEN)
#define HYB_PREFIX_LEN    32u
#define HYB_SPKI_LEN      (HYB_PREFIX_LEN + HYB_PUB_LEN)
#define HYB_PKCS8_LEN     (HYB_PREFIX_LEN + HYB_SEED_LEN)

/* DER before the public keys: outer SEQUENCE, AlgorithmIdentifier, BIT STRING header. */
static const uint8_t hyb_spki_prefix[HYB_PREFIX_LEN] = {
    0x30, 0x82, 0x05, 0xad, 0x30, 0x15, 0x06, 0x13, 0x69, 0x97, 0xd0, 0xef, 0x96, 0xe1, 0xcb, 0xda,
    0x8f, 0xcb, 0xa1, 0x88, 0xa3, 0xf6, 0x8e, 0x82, 0xde, 0xeb, 0x29, 0x03, 0x82, 0x05, 0x92, 0x00,
};

/* DER before the seed: outer SEQUENCE, version 0, AlgorithmIdentifier, OCTET STRING header. */
static const uint8_t hyb_pkcs8_prefix[HYB_PREFIX_LEN] = {
    0x30, 0x3e, 0x02, 0x01, 0x00, 0x30, 0x15, 0x06, 0x13, 0x69, 0x97, 0xd0, 0xef, 0x96, 0xe1, 0xcb,
    0xda, 0x8f, 0xcb, 0xa1, 0x88, 0xa3, 0xf6, 0x8e, 0x82, 0xde, 0xeb, 0x29, 0x04, 0x22, 0x04, 0x20,
};

/* Written once by `hyb_init_once` before any provider function can run. */
static pthread_once_t g_hyb_once = PTHREAD_ONCE_INIT;
static OSSL_LIB_CTX *g_hyb_libctx = NULL;
static int g_hyb_ready = 0;
static OSSL_FUNC_BIO_read_ex_fn *g_hyb_bio_read_ex = NULL;

/* -------------------------------------------------------------------------- */
/* Keys: immutable and reference counted once built                           */
/* -------------------------------------------------------------------------- */

typedef struct {
    _Atomic uint32_t refs;
    int has_private;
    EVP_PKEY *ed448;
    EVP_PKEY *mldsa;
    uint8_t pub[HYB_PUB_LEN];
} hyb_key;

static void hyb_key_free(void *vkey) {
    hyb_key *key = (hyb_key *)vkey;
    if (!key) return;
    if (atomic_fetch_sub_explicit(&key->refs, 1, memory_order_acq_rel) != 1) return;
    EVP_PKEY_free(key->ed448);
    EVP_PKEY_free(key->mldsa);
    free(key);
}

static hyb_key *hyb_key_retain(hyb_key *key) {
    if (key) atomic_fetch_add_explicit(&key->refs, 1, memory_order_relaxed);
    return key;
}

/*
 * Whether an Ed448 public key is one of the four small-order points (y = 0, 1 or p - 1, any sign
 * bit), which nobody needs a private key to sign for. OpenSSL loads all of them and its verifier
 * accepts such forgeries for y = 0.
 */
static int hyb_ed448_small_order(const uint8_t pk[HYB_ED448_LEN]) {
    uint8_t zero[HYB_ED448_LEN - 1u];
    uint8_t one[HYB_ED448_LEN - 1u];
    uint8_t minus_one[HYB_ED448_LEN - 1u];
    memset(zero, 0, sizeof(zero));
    memset(one, 0, sizeof(one));
    one[0] = 1;
    memset(minus_one, 0xff, sizeof(minus_one));
    minus_one[0] = 0xfe;
    minus_one[28] = 0xfe;
    return memcmp(pk, zero, sizeof(zero)) == 0 || memcmp(pk, one, sizeof(one)) == 0 ||
           memcmp(pk, minus_one, sizeof(minus_one)) == 0;
}

static hyb_key *hyb_key_from_public(const uint8_t pub[HYB_PUB_LEN]) {
    if (hyb_ed448_small_order(pub)) return NULL;
    hyb_key *key = (hyb_key *)calloc(1, sizeof(*key));
    if (!key) return NULL;
    atomic_init(&key->refs, 1);
    memcpy(key->pub, pub, HYB_PUB_LEN);
    key->ed448 = EVP_PKEY_new_raw_public_key_ex(g_hyb_libctx, "ED448", NULL, pub, HYB_ED448_LEN);
    key->mldsa = EVP_PKEY_new_raw_public_key_ex(
        g_hyb_libctx, "ML-DSA-44", NULL, pub + HYB_ED448_LEN, HYB_MLDSA_LEN);
    if (!key->ed448 || !key->mldsa) {
        hyb_key_free(key);
        return NULL;
    }
    return key;
}

/* SHAKE256(domain || seed), `out_len` bytes. */
static int hyb_derive(const char *domain, const uint8_t *seed, uint8_t *out, size_t out_len) {
    EVP_MD *md = EVP_MD_fetch(g_hyb_libctx, "SHAKE256", NULL);
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    int ok = md && mctx && EVP_DigestInit_ex2(mctx, md, NULL) == 1 &&
             EVP_DigestUpdate(mctx, domain, strlen(domain)) == 1 &&
             EVP_DigestUpdate(mctx, seed, HYB_SEED_LEN) == 1 &&
             EVP_DigestFinalXOF(mctx, out, out_len) == 1;
    EVP_MD_CTX_free(mctx);
    EVP_MD_free(md);
    return ok;
}

static EVP_PKEY *hyb_mldsa_from_seed(uint8_t xi[HYB_SEED_LEN]) {
    OSSL_PARAM params[2] = {
        OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, xi, HYB_SEED_LEN),
        OSSL_PARAM_construct_end(),
    };
    EVP_PKEY *pkey = NULL;
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(g_hyb_libctx, "ML-DSA-44", NULL);
    if (pctx && EVP_PKEY_fromdata_init(pctx) == 1 &&
        EVP_PKEY_fromdata(pctx, &pkey, EVP_PKEY_KEYPAIR, params) != 1) {
        pkey = NULL;
    }
    EVP_PKEY_CTX_free(pctx);
    return pkey;
}

static int hyb_raw_public(const EVP_PKEY *pkey, uint8_t *out, size_t want) {
    size_t len = want;
    return pkey && EVP_PKEY_get_raw_public_key(pkey, out, &len) == 1 && len == want;
}

static hyb_key *hyb_key_from_seed(const uint8_t seed[HYB_SEED_LEN]) {
    uint8_t ed448[HYB_ED448_LEN];
    uint8_t xi[HYB_SEED_LEN];
    uint8_t x448[HYB_X448_LEN];
    EVP_PKEY *x448_key = NULL;
    int ok = 0;
    hyb_key *key = (hyb_key *)calloc(1, sizeof(*key));
    if (!key) return NULL;
    atomic_init(&key->refs, 1);
    key->has_private = 1;
    if (hyb_derive("stencil-node-key-v2 ed448", seed, ed448, sizeof(ed448)) &&
        hyb_derive("stencil-node-key-v2 ml-dsa-44", seed, xi, sizeof(xi)) &&
        hyb_derive("stencil-node-key-v2 x448", seed, x448, sizeof(x448))) {
        key->ed448 = EVP_PKEY_new_raw_private_key_ex(g_hyb_libctx, "ED448", NULL, ed448, sizeof(ed448));
        key->mldsa = hyb_mldsa_from_seed(xi);
        x448_key = EVP_PKEY_new_raw_private_key_ex(g_hyb_libctx, "X448", NULL, x448, sizeof(x448));
        ok = hyb_raw_public(key->ed448, key->pub, HYB_ED448_LEN) &&
             hyb_raw_public(key->mldsa, key->pub + HYB_ED448_LEN, HYB_MLDSA_LEN) &&
             hyb_raw_public(x448_key, key->pub + HYB_ED448_LEN + HYB_MLDSA_LEN, HYB_X448_LEN);
    }
    EVP_PKEY_free(x448_key);
    OPENSSL_cleanse(ed448, sizeof(ed448));
    OPENSSL_cleanse(xi, sizeof(xi));
    OPENSSL_cleanse(x448, sizeof(x448));
    if (!ok) {
        hyb_key_free(key);
        return NULL;
    }
    return key;
}

/* -------------------------------------------------------------------------- */
/* OSSL_OP_KEYMGMT                                                            */
/* -------------------------------------------------------------------------- */

/* Takes the key a decoder passed by reference, leaving NULL behind so the decoder drops nothing. */
static void *hyb_keymgmt_load(const void *reference, size_t reference_sz) {
    if (!reference || reference_sz != sizeof(hyb_key *)) return NULL;
    hyb_key **slot = (hyb_key **)(uintptr_t)reference;
    hyb_key *key = *slot;
    *slot = NULL;
    return key;
}

static void *hyb_keymgmt_dup(const void *vkey, int selection) {
    (void)selection;
    return hyb_key_retain((hyb_key *)(uintptr_t)vkey);
}

static int hyb_keymgmt_has(const void *vkey, int selection) {
    const hyb_key *key = (const hyb_key *)vkey;
    if (!key) return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0 && !key->has_private) return 0;
    return 1;
}

/* The public part determines the seed's keys, so it decides equality for every selection. */
static int hyb_keymgmt_match(const void *va, const void *vb, int selection) {
    const hyb_key *a = (const hyb_key *)va;
    const hyb_key *b = (const hyb_key *)vb;
    if (!a || !b) return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0) return 1;
    return CRYPTO_memcmp(a->pub, b->pub, HYB_PUB_LEN) == 0;
}

static const OSSL_PARAM *hyb_keymgmt_gettable_params(void *provctx) {
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_int(OSSL_PKEY_PARAM_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_SECURITY_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_MAX_SIZE, NULL),
        OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_MANDATORY_DIGEST, NULL, 0),
        OSSL_PARAM_END,
    };
    (void)provctx;
    return params;
}

static int hyb_keymgmt_get_params(void *vkey, OSSL_PARAM params[]) {
    OSSL_PARAM *p;
    (void)vkey;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_BITS)) &&
        !OSSL_PARAM_set_int(p, (int)(HYB_PUB_LEN * 8u))) return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_SECURITY_BITS)) &&
        !OSSL_PARAM_set_int(p, (int)HYB_SECURITY_BITS)) return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_MAX_SIZE)) &&
        !OSSL_PARAM_set_int(p, (int)HYB_SIG_LEN)) return 0;
    /* An empty mandatory digest means messages are signed whole. */
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_MANDATORY_DIGEST)) &&
        !OSSL_PARAM_set_utf8_string(p, "")) return 0;
    return 1;
}

static const OSSL_DISPATCH hyb_keymgmt_functions[] = {
    { OSSL_FUNC_KEYMGMT_LOAD, (void (*)(void))hyb_keymgmt_load },
    { OSSL_FUNC_KEYMGMT_FREE, (void (*)(void))hyb_key_free },
    { OSSL_FUNC_KEYMGMT_DUP, (void (*)(void))hyb_keymgmt_dup },
    { OSSL_FUNC_KEYMGMT_HAS, (void (*)(void))hyb_keymgmt_has },
    { OSSL_FUNC_KEYMGMT_MATCH, (void (*)(void))hyb_keymgmt_match },
    { OSSL_FUNC_KEYMGMT_GET_PARAMS, (void (*)(void))hyb_keymgmt_get_params },
    { OSSL_FUNC_KEYMGMT_GETTABLE_PARAMS, (void (*)(void))hyb_keymgmt_gettable_params },
    OSSL_DISPATCH_END,
};

/* -------------------------------------------------------------------------- */
/* OSSL_OP_SIGNATURE: one-shot EVP_DigestSign / EVP_DigestVerify              */
/* -------------------------------------------------------------------------- */

typedef struct {
    hyb_key *key;
} hyb_sig_ctx;

static void *hyb_sig_newctx(void *provctx, const char *propq) {
    (void)provctx;
    (void)propq;
    return calloc(1, sizeof(hyb_sig_ctx));
}

static void hyb_sig_freectx(void *vctx) {
    hyb_sig_ctx *ctx = (hyb_sig_ctx *)vctx;
    if (!ctx) return;
    hyb_key_free(ctx->key);
    free(ctx);
}

static void *hyb_sig_dupctx(void *vctx) {
    const hyb_sig_ctx *ctx = (const hyb_sig_ctx *)vctx;
    hyb_sig_ctx *copy = ctx ? (hyb_sig_ctx *)calloc(1, sizeof(*copy)) : NULL;
    if (copy) copy->key = hyb_key_retain(ctx->key);
    return copy;
}

/* A NULL `vkey` keeps the current key: EVP re-initializes a context that way. */
static int hyb_sig_set_key(hyb_sig_ctx *ctx, const char *mdname, void *vkey, int need_private) {
    if (!ctx || (mdname && mdname[0] != '\0')) return 0;
    if (vkey) {
        hyb_key *key = hyb_key_retain((hyb_key *)vkey);
        hyb_key_free(ctx->key);
        ctx->key = key;
    }
    return ctx->key && (!need_private || ctx->key->has_private);
}

static int hyb_sig_sign_init(void *vctx, const char *mdname, void *vkey, const OSSL_PARAM params[]) {
    (void)params;
    return hyb_sig_set_key((hyb_sig_ctx *)vctx, mdname, vkey, 1);
}

static int hyb_sig_verify_init(void *vctx, const char *mdname, void *vkey, const OSSL_PARAM params[]) {
    (void)params;
    return hyb_sig_set_key((hyb_sig_ctx *)vctx, mdname, vkey, 0);
}

/* The context string both halves use; ML-DSA additionally signs deterministically. */
static void hyb_half_params(OSSL_PARAM params[3], int *deterministic) {
    size_t n = 0;
    params[n++] = OSSL_PARAM_construct_octet_string(
        OSSL_SIGNATURE_PARAM_CONTEXT_STRING, (void *)(uintptr_t)HYB_CONTEXT, sizeof(HYB_CONTEXT) - 1u);
    if (deterministic) {
        params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_DETERMINISTIC, deterministic);
    }
    params[n] = OSSL_PARAM_construct_end();
}

static int hyb_half_sign(
    EVP_PKEY *pkey, int *deterministic, uint8_t *sig, size_t want, const uint8_t *tbs, size_t tbs_len
) {
    OSSL_PARAM params[3];
    size_t len = want;
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    hyb_half_params(params, deterministic);
    int ok = mctx && EVP_DigestSignInit_ex(mctx, NULL, NULL, g_hyb_libctx, NULL, pkey, params) == 1 &&
             EVP_DigestSign(mctx, sig, &len, tbs, tbs_len) == 1 && len == want;
    EVP_MD_CTX_free(mctx);
    return ok;
}

static int hyb_half_verify(
    EVP_PKEY *pkey, const uint8_t *sig, size_t sig_len, const uint8_t *tbs, size_t tbs_len
) {
    OSSL_PARAM params[3];
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    hyb_half_params(params, NULL);
    int ok = mctx && EVP_DigestVerifyInit_ex(mctx, NULL, NULL, g_hyb_libctx, NULL, pkey, params) == 1 &&
             EVP_DigestVerify(mctx, sig, sig_len, tbs, tbs_len) == 1;
    EVP_MD_CTX_free(mctx);
    return ok;
}

static int hyb_sig_sign(
    void *vctx, unsigned char *sig, size_t *sig_len, size_t sig_cap,
    const unsigned char *tbs, size_t tbs_len
) {
    const hyb_sig_ctx *ctx = (const hyb_sig_ctx *)vctx;
    int deterministic = 1;
    if (!ctx || !ctx->key || !ctx->key->has_private || !sig_len) return 0;
    if (!sig) {
        *sig_len = HYB_SIG_LEN;
        return 1;
    }
    if (sig_cap < HYB_SIG_LEN) return 0;
    if (!hyb_half_sign(ctx->key->ed448, NULL, sig, HYB_ED448_SIG_LEN, tbs, tbs_len) ||
        !hyb_half_sign(ctx->key->mldsa, &deterministic, sig + HYB_ED448_SIG_LEN, HYB_MLDSA_SIG_LEN,
                       tbs, tbs_len)) {
        OPENSSL_cleanse(sig, HYB_SIG_LEN);
        return 0;
    }
    *sig_len = HYB_SIG_LEN;
    return 1;
}

static int hyb_sig_verify(
    void *vctx, const unsigned char *sig, size_t sig_len, const unsigned char *tbs, size_t tbs_len
) {
    const hyb_sig_ctx *ctx = (const hyb_sig_ctx *)vctx;
    if (!ctx || !ctx->key || !sig || sig_len != HYB_SIG_LEN) return 0;
    return hyb_half_verify(ctx->key->ed448, sig, HYB_ED448_SIG_LEN, tbs, tbs_len) &&
           hyb_half_verify(ctx->key->mldsa, sig + HYB_ED448_SIG_LEN, HYB_MLDSA_SIG_LEN, tbs, tbs_len);
}

static const OSSL_DISPATCH hyb_signature_functions[] = {
    { OSSL_FUNC_SIGNATURE_NEWCTX, (void (*)(void))hyb_sig_newctx },
    { OSSL_FUNC_SIGNATURE_FREECTX, (void (*)(void))hyb_sig_freectx },
    { OSSL_FUNC_SIGNATURE_DUPCTX, (void (*)(void))hyb_sig_dupctx },
    { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_INIT, (void (*)(void))hyb_sig_sign_init },
    { OSSL_FUNC_SIGNATURE_DIGEST_SIGN, (void (*)(void))hyb_sig_sign },
    { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_INIT, (void (*)(void))hyb_sig_verify_init },
    { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY, (void (*)(void))hyb_sig_verify },
    OSSL_DISPATCH_END,
};

/* -------------------------------------------------------------------------- */
/* OSSL_OP_DECODER: DER SubjectPublicKeyInfo and PKCS#8 to key                */
/* -------------------------------------------------------------------------- */

/* Decoders keep no state, but OpenSSL requires a non-NULL context. */
static void *hyb_decoder_newctx(void *provctx) {
    return provctx;
}

static void hyb_decoder_freectx(void *vctx) {
    (void)vctx;
}

/* Reads at most `cap` bytes; reaching `cap` means the input is longer than any encoding wanted. */
static size_t hyb_read_all(OSSL_CORE_BIO *in, uint8_t *buf, size_t cap) {
    size_t len = 0;
    while (len < cap) {
        size_t got = 0;
        if (!g_hyb_bio_read_ex(in, buf + len, cap - len, &got) || got == 0) break;
        len += got;
    }
    return len;
}

/* Hands `key` to OpenSSL, which takes it through `hyb_keymgmt_load`. Consumes `key`. */
static int hyb_decoder_emit(hyb_key *key, OSSL_CALLBACK *data_cb, void *data_cbarg) {
    int object_type = OSSL_OBJECT_PKEY;
    if (!key) return 0;
    OSSL_PARAM params[4] = {
        OSSL_PARAM_construct_int(OSSL_OBJECT_PARAM_TYPE, &object_type),
        OSSL_PARAM_construct_utf8_string(
            OSSL_OBJECT_PARAM_DATA_TYPE, (char *)(uintptr_t)HYB_NAME, 0),
        OSSL_PARAM_construct_octet_string(OSSL_OBJECT_PARAM_REFERENCE, &key, sizeof(key)),
        OSSL_PARAM_construct_end(),
    };
    int ok = data_cb(params, data_cbarg);
    hyb_key_free(key);
    return ok;
}

/*
 * Input that is not this algorithm's encoding returns 1 without calling back, which lets OpenSSL
 * try other decoders; a hybrid encoding of an invalid key is an error.
 */
static int hyb_decode_spki(
    void *vctx, OSSL_CORE_BIO *in, int selection, OSSL_CALLBACK *data_cb, void *data_cbarg,
    OSSL_PASSPHRASE_CALLBACK *pw_cb, void *pw_cbarg
) {
    uint8_t der[HYB_SPKI_LEN + 1u];
    (void)vctx;
    (void)pw_cb;
    (void)pw_cbarg;
    if (selection != 0 && (selection & OSSL_KEYMGMT_SELECT_PUBLIC_KEY) == 0) return 1;
    if (hyb_read_all(in, der, sizeof(der)) != HYB_SPKI_LEN ||
        memcmp(der, hyb_spki_prefix, HYB_PREFIX_LEN) != 0) return 1;
    return hyb_decoder_emit(hyb_key_from_public(der + HYB_PREFIX_LEN), data_cb, data_cbarg);
}

static int hyb_decode_pkcs8(
    void *vctx, OSSL_CORE_BIO *in, int selection, OSSL_CALLBACK *data_cb, void *data_cbarg,
    OSSL_PASSPHRASE_CALLBACK *pw_cb, void *pw_cbarg
) {
    uint8_t der[HYB_PKCS8_LEN + 1u];
    int ok = 1;
    (void)vctx;
    (void)pw_cb;
    (void)pw_cbarg;
    if (selection != 0 && (selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) == 0) return 1;
    if (hyb_read_all(in, der, sizeof(der)) == HYB_PKCS8_LEN &&
        memcmp(der, hyb_pkcs8_prefix, HYB_PREFIX_LEN) == 0) {
        ok = hyb_decoder_emit(hyb_key_from_seed(der + HYB_PREFIX_LEN), data_cb, data_cbarg);
    }
    OPENSSL_cleanse(der, sizeof(der));
    return ok;
}

static int hyb_spki_does_selection(void *provctx, int selection) {
    (void)provctx;
    return selection == 0 || ((selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) == 0 &&
                              (selection & OSSL_KEYMGMT_SELECT_PUBLIC_KEY) != 0);
}

static int hyb_pkcs8_does_selection(void *provctx, int selection) {
    (void)provctx;
    return selection == 0 || (selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0;
}

static const OSSL_DISPATCH hyb_spki_decoder_functions[] = {
    { OSSL_FUNC_DECODER_NEWCTX, (void (*)(void))hyb_decoder_newctx },
    { OSSL_FUNC_DECODER_FREECTX, (void (*)(void))hyb_decoder_freectx },
    { OSSL_FUNC_DECODER_DOES_SELECTION, (void (*)(void))hyb_spki_does_selection },
    { OSSL_FUNC_DECODER_DECODE, (void (*)(void))hyb_decode_spki },
    OSSL_DISPATCH_END,
};

static const OSSL_DISPATCH hyb_pkcs8_decoder_functions[] = {
    { OSSL_FUNC_DECODER_NEWCTX, (void (*)(void))hyb_decoder_newctx },
    { OSSL_FUNC_DECODER_FREECTX, (void (*)(void))hyb_decoder_freectx },
    { OSSL_FUNC_DECODER_DOES_SELECTION, (void (*)(void))hyb_pkcs8_does_selection },
    { OSSL_FUNC_DECODER_DECODE, (void (*)(void))hyb_decode_pkcs8 },
    OSSL_DISPATCH_END,
};

/* -------------------------------------------------------------------------- */
/* Provider                                                                   */
/* -------------------------------------------------------------------------- */

static const OSSL_ALGORITHM hyb_keymgmt_algs[] = {
    { HYB_NAMES, HYB_PROPS, hyb_keymgmt_functions, "Ed448 + ML-DSA-44 hybrid keys" },
    { NULL, NULL, NULL, NULL },
};

static const OSSL_ALGORITHM hyb_signature_algs[] = {
    { HYB_NAMES, HYB_PROPS, hyb_signature_functions, "Ed448 + ML-DSA-44 hybrid signatures" },
    { NULL, NULL, NULL, NULL },
};

static const OSSL_ALGORITHM hyb_decoder_algs[] = {
    { HYB_NAMES, HYB_PROPS ",input=der,structure=SubjectPublicKeyInfo", hyb_spki_decoder_functions,
      "Ed448 + ML-DSA-44 hybrid public keys" },
    { HYB_NAMES, HYB_PROPS ",input=der,structure=PrivateKeyInfo", hyb_pkcs8_decoder_functions,
      "Ed448 + ML-DSA-44 hybrid private keys" },
    { NULL, NULL, NULL, NULL },
};

static const OSSL_ALGORITHM *hyb_query_operation(void *provctx, int operation_id, int *no_cache) {
    (void)provctx;
    *no_cache = 0;
    switch (operation_id) {
    case OSSL_OP_KEYMGMT: return hyb_keymgmt_algs;
    case OSSL_OP_SIGNATURE: return hyb_signature_algs;
    case OSSL_OP_DECODER: return hyb_decoder_algs;
    default: return NULL;
    }
}

/* Offers the scheme for TLS 1.3 and later, never for earlier TLS or any DTLS version. */
static int hyb_get_capabilities(
    void *provctx, const char *capability, OSSL_CALLBACK *cb, void *arg
) {
    unsigned int code_point = HYB_CODE_POINT;
    unsigned int security_bits = HYB_SECURITY_BITS;
    int min_tls = TLS1_3_VERSION;
    int max_tls = 0;
    int no_dtls = -1;
    (void)provctx;
    if (OPENSSL_strcasecmp(capability, "TLS-SIGALG") != 0) return 1;
    const OSSL_PARAM params[] = {
        OSSL_PARAM_utf8_string(OSSL_CAPABILITY_TLS_SIGALG_IANA_NAME, (char *)(uintptr_t)HYB_NAME,
                               sizeof(HYB_NAME)),
        OSSL_PARAM_utf8_string(OSSL_CAPABILITY_TLS_SIGALG_NAME, (char *)(uintptr_t)HYB_NAME,
                               sizeof(HYB_NAME)),
        OSSL_PARAM_utf8_string(OSSL_CAPABILITY_TLS_SIGALG_OID, (char *)(uintptr_t)HYB_OID,
                               sizeof(HYB_OID)),
        OSSL_PARAM_uint(OSSL_CAPABILITY_TLS_SIGALG_CODE_POINT, &code_point),
        OSSL_PARAM_uint(OSSL_CAPABILITY_TLS_SIGALG_SECURITY_BITS, &security_bits),
        OSSL_PARAM_int(OSSL_CAPABILITY_TLS_SIGALG_MIN_TLS, &min_tls),
        OSSL_PARAM_int(OSSL_CAPABILITY_TLS_SIGALG_MAX_TLS, &max_tls),
        OSSL_PARAM_int(OSSL_CAPABILITY_TLS_SIGALG_MIN_DTLS, &no_dtls),
        OSSL_PARAM_int(OSSL_CAPABILITY_TLS_SIGALG_MAX_DTLS, &no_dtls),
        OSSL_PARAM_END,
    };
    return cb(params, arg);
}

static const OSSL_DISPATCH hyb_provider_functions[] = {
    { OSSL_FUNC_PROVIDER_QUERY_OPERATION, (void (*)(void))hyb_query_operation },
    { OSSL_FUNC_PROVIDER_GET_CAPABILITIES, (void (*)(void))hyb_get_capabilities },
    OSSL_DISPATCH_END,
};

static int hyb_provider_init(
    const OSSL_CORE_HANDLE *handle, const OSSL_DISPATCH *in, const OSSL_DISPATCH **out, void **provctx
) {
    for (; in->function_id != 0; in++) {
        if (in->function_id == OSSL_FUNC_BIO_READ_EX) g_hyb_bio_read_ex = OSSL_FUNC_BIO_read_ex(in);
    }
    if (!g_hyb_bio_read_ex) return 0;
    *out = hyb_provider_functions;
    /* The provider keeps no per-instance state; the handle is a non-NULL placeholder. */
    *provctx = (void *)(uintptr_t)handle;
    return 1;
}

static void hyb_init_once(void) {
    g_hyb_libctx = OSSL_LIB_CTX_new();
    g_hyb_ready = g_hyb_libctx && OSSL_PROVIDER_load(g_hyb_libctx, "default") &&
                  OSSL_PROVIDER_add_builtin(g_hyb_libctx, HYB_PROVIDER, hyb_provider_init) == 1 &&
                  OSSL_PROVIDER_load(g_hyb_libctx, HYB_PROVIDER);
}

OSSL_LIB_CTX *bq_hybrid_libctx(void) {
    if (pthread_once(&g_hyb_once, hyb_init_once) != 0) return NULL;
    return g_hyb_ready ? g_hyb_libctx : NULL;
}
