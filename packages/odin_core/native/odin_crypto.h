#ifndef ODIN_CRYPTO_H
#define ODIN_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#define ODIN_EXPORT __declspec(dllexport)
#else
#define ODIN_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* CPU feature bitmask returned by odin_crypto_cpu_features(). */
#define ODIN_CPU_FEAT_HW_AES_GCM      (1u << 0)
#define ODIN_CPU_FEAT_HW_CRC32        (1u << 1)
#define ODIN_CPU_FEAT_APPLE_CRYPTOKIT (1u << 2)

/*
 * AES-256-GCM authenticated encryption (empty AAD, 12-byte nonce, 16-byte tag).
 * Writes ciphertext (len bytes) followed immediately by the 16-byte GCM tag
 * into `out` (total len + 16 bytes).
 * Supports in-place encryption (`out == plain`, with capacity >= len + 16).
 * Returns 0 on success, non-zero on invalid arguments.
 */
ODIN_EXPORT int32_t odin_aes256_gcm_seal(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *plain,
    size_t len,
    uint8_t *out);

/*
 * AES-256-GCM authenticated decryption (empty AAD, 12-byte nonce, 16-byte tag).
 * `ct_and_tag` holds ciphertext followed by the 16-byte tag (`ct_len >= 16`).
 * Writes `ct_len - 16` plaintext bytes to `plain_out`.
 * Supports in-place decryption (`plain_out == ct_and_tag`).
 * Verifies tag in constant time; wipes `plain_out` on tag mismatch and returns
 * non-zero. Returns 0 on success.
 */
ODIN_EXPORT int32_t odin_aes256_gcm_open(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *ct_and_tag,
    size_t ct_len,
    uint8_t *plain_out);

/*
 * RFC 9106 Argon2id (version 0x13, type 2).
 * Wipes all working memory before freeing.
 * Returns 0 on success, non-zero on invalid parameters or OOM.
 */
ODIN_EXPORT int32_t odin_argon2id(
    const uint8_t *pwd,
    size_t pwd_len,
    const uint8_t *salt,
    size_t salt_len,
    uint32_t t_cost,
    uint32_t m_cost_kib,
    uint32_t parallelism,
    uint8_t *out,
    size_t out_len);

/*
 * Incremental IEEE 802.3 CRC-32 (polynomial 0xEDB88320).
 * Pass crc = 0 initially; matches package:archive's getCrc32().
 */
ODIN_EXPORT uint32_t odin_crc32(uint32_t crc, const uint8_t *buf, size_t len);

/*
 * Portable fallback entry points & CPU feature probe (used for parity tests).
 */
ODIN_EXPORT int32_t odin_aes256_gcm_seal_portable(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *plain,
    size_t len,
    uint8_t *out);

ODIN_EXPORT int32_t odin_aes256_gcm_open_portable(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *ct_and_tag,
    size_t ct_len,
    uint8_t *plain_out);

ODIN_EXPORT uint32_t odin_crc32_portable(
    uint32_t crc,
    const uint8_t *buf,
    size_t len);

ODIN_EXPORT uint32_t odin_crypto_cpu_features(void);

#ifdef __cplusplus
}
#endif

#endif /* ODIN_CRYPTO_H */
