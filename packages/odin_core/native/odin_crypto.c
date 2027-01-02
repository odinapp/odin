#define __STDC_WANT_LIB_EXT1__ 1

#include "odin_crypto.h"

#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#endif

#if defined(_MSC_VER)
#include <intrin.h>
#else
#include <stdatomic.h>
#endif

#if defined(__aarch64__) || defined(_M_ARM64)
#define ODIN_ARCH_ARM64 1
#if defined(_MSC_VER)
#include <arm64_neon.h>
#else
#include <arm_acle.h>
#include <arm_neon.h>
#endif
#if (defined(__linux__) || defined(__ANDROID__)) && !defined(__APPLE__)
#include <sys/auxv.h>
#ifndef AT_HWCAP
#define AT_HWCAP 16
#endif
#ifndef HWCAP_AES
#define HWCAP_AES (1UL << 3)
#endif
#ifndef HWCAP_PMULL
#define HWCAP_PMULL (1UL << 4)
#endif
#ifndef HWCAP_CRC32
#define HWCAP_CRC32 (1UL << 7)
#endif
#endif
#elif defined(__x86_64__) || defined(_M_X64)
#define ODIN_ARCH_X64 1
#include <immintrin.h>
#include <smmintrin.h>
#include <tmmintrin.h>
#include <wmmintrin.h>
#if !defined(_MSC_VER)
#include <cpuid.h>
#endif
#endif

/* =========================================================================
 * Common Helpers (endianness, rotations, secure zero, constant-time compare)
 * ========================================================================= */

static inline uint32_t load_le32(const uint8_t *p) {
  return ((uint32_t)p[0]) |
         ((uint32_t)p[1] << 8) |
         ((uint32_t)p[2] << 16) |
         ((uint32_t)p[3] << 24);
}

static inline void store_le32(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v);
  p[1] = (uint8_t)(v >> 8);
  p[2] = (uint8_t)(v >> 16);
  p[3] = (uint8_t)(v >> 24);
}

static inline void store_be32(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v >> 24);
  p[1] = (uint8_t)(v >> 16);
  p[2] = (uint8_t)(v >> 8);
  p[3] = (uint8_t)(v);
}

static inline uint64_t load_le64(const uint8_t *p) {
  return ((uint64_t)p[0]) |
         ((uint64_t)p[1] << 8) |
         ((uint64_t)p[2] << 16) |
         ((uint64_t)p[3] << 24) |
         ((uint64_t)p[4] << 32) |
         ((uint64_t)p[5] << 40) |
         ((uint64_t)p[6] << 48) |
         ((uint64_t)p[7] << 56);
}

static inline void store_le64(uint8_t *p, uint64_t v) {
  p[0] = (uint8_t)(v);
  p[1] = (uint8_t)(v >> 8);
  p[2] = (uint8_t)(v >> 16);
  p[3] = (uint8_t)(v >> 24);
  p[4] = (uint8_t)(v >> 32);
  p[5] = (uint8_t)(v >> 40);
  p[6] = (uint8_t)(v >> 48);
  p[7] = (uint8_t)(v >> 56);
}

static inline uint64_t load_be64(const uint8_t *p) {
  return ((uint64_t)p[0] << 56) |
         ((uint64_t)p[1] << 48) |
         ((uint64_t)p[2] << 40) |
         ((uint64_t)p[3] << 32) |
         ((uint64_t)p[4] << 24) |
         ((uint64_t)p[5] << 16) |
         ((uint64_t)p[6] << 8) |
         ((uint64_t)p[7]);
}

static inline void store_be64(uint8_t *p, uint64_t v) {
  p[0] = (uint8_t)(v >> 56);
  p[1] = (uint8_t)(v >> 48);
  p[2] = (uint8_t)(v >> 40);
  p[3] = (uint8_t)(v >> 32);
  p[4] = (uint8_t)(v >> 24);
  p[5] = (uint8_t)(v >> 16);
  p[6] = (uint8_t)(v >> 8);
  p[7] = (uint8_t)(v);
}

static inline uint64_t rotr64(uint64_t x, unsigned int n) {
  return (x >> n) | (x << (64u - n));
}

#if defined(ODIN_ARCH_ARM64) || defined(ODIN_ARCH_X64)
static inline uint32_t bswap32(uint32_t x) {
#if defined(_MSC_VER)
  return _byteswap_ulong(x);
#elif defined(__GNUC__) || defined(__clang__)
  return __builtin_bswap32(x);
#else
  return ((x & 0x000000FFu) << 24) |
         ((x & 0x0000FF00u) << 8) |
         ((x & 0x00FF0000u) >> 8) |
         ((x & 0xFF000000u) >> 24);
#endif
}
#endif

/* NIST SP 800-38D max plaintext length for 96-bit IV: (2^32 - 2) * 16 bytes. */
#define ODIN_AES_GCM_MAX_PLAIN_LEN 0xFFFFFFFE0ULL

static inline int odin_gcm_plain_len_valid(size_t len) {
  if (len > SIZE_MAX - 16u) return 0;
#if SIZE_MAX > 0xFFFFFFFFULL
  if ((uint64_t)len > ODIN_AES_GCM_MAX_PLAIN_LEN) return 0;
#endif
  return 1;
}

static void odin_secure_zero(void *ptr, size_t len) {
  if (ptr == NULL || len == 0) return;
#if defined(_WIN32)
  SecureZeroMemory(ptr, len);
#elif defined(__APPLE__)
  (void)memset_s(ptr, len, 0, len);
#elif defined(__GNUC__) || defined(__clang__)
  memset(ptr, 0, len);
  __asm__ __volatile__("" : : "r"(ptr) : "memory");
#else
  volatile uint8_t *p = (volatile uint8_t *)ptr;
  while (len > 0 && (((uintptr_t)p) & (sizeof(uint64_t) - 1u)) != 0) {
    *p++ = 0;
    len--;
  }
  volatile uint64_t *w = (volatile uint64_t *)p;
  while (len >= sizeof(uint64_t)) {
    *w++ = 0;
    len -= sizeof(uint64_t);
  }
  p = (volatile uint8_t *)w;
  while (len--) {
    *p++ = 0;
  }
#endif
}

static int odin_ct_equal(const uint8_t *a, const uint8_t *b, size_t len) {
  uint8_t diff = 0;
  for (size_t i = 0; i < len; i++) {
    diff |= (uint8_t)(a[i] ^ b[i]);
  }
  return diff == 0;
}

/* =========================================================================
 * Runtime CPU Feature Detection (cached atomically)
 * ========================================================================= */

#define ODIN_CPU_FEAT_INITIALIZED (1u << 31)

#if defined(_MSC_VER)
static volatile LONG g_cpu_features = 0;
#else
static _Atomic uint32_t g_cpu_features = 0;
#endif

#if defined(ODIN_USE_APPLE_CRYPTOKIT)
extern int32_t odin_apple_aes256_gcm_seal(
    const uint8_t *key,
    const uint8_t *nonce,
    const uint8_t *plain,
    size_t len,
    uint8_t *out);
extern int32_t odin_apple_aes256_gcm_open(
    const uint8_t *key,
    const uint8_t *nonce,
    const uint8_t *ct_and_tag,
    size_t ct_len,
    uint8_t *plain_out);
#endif

static uint32_t detect_cpu_features_uncached(void) {
  uint32_t feats = 0;
#if defined(ODIN_USE_APPLE_CRYPTOKIT)
  feats |= ODIN_CPU_FEAT_APPLE_CRYPTOKIT;
#endif
#if defined(ODIN_ARCH_ARM64)
#if defined(__APPLE__)
  /* All Apple Silicon / iOS arm64 CPUs support ARMv8 Crypto (AES+PMULL) and CRC32. */
  feats |= ODIN_CPU_FEAT_HW_AES_GCM | ODIN_CPU_FEAT_HW_CRC32;
#elif defined(__linux__) || defined(__ANDROID__)
  unsigned long hwcap = getauxval(AT_HWCAP);
  if ((hwcap & (HWCAP_AES | HWCAP_PMULL)) == (HWCAP_AES | HWCAP_PMULL)) {
    feats |= ODIN_CPU_FEAT_HW_AES_GCM;
  }
  if ((hwcap & HWCAP_CRC32) != 0) {
    feats |= ODIN_CPU_FEAT_HW_CRC32;
  }
#elif defined(_WIN32)
  if (IsProcessorFeaturePresent(PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE)) {
    feats |= ODIN_CPU_FEAT_HW_AES_GCM;
  }
  if (IsProcessorFeaturePresent(PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE)) {
    feats |= ODIN_CPU_FEAT_HW_CRC32;
  }
#endif
#elif defined(ODIN_ARCH_X64)
  uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
#if defined(_MSC_VER)
  int regs[4] = {0, 0, 0, 0};
  __cpuid(regs, 1);
  eax = (uint32_t)regs[0];
  ebx = (uint32_t)regs[1];
  ecx = (uint32_t)regs[2];
  edx = (uint32_t)regs[3];
#else
  if (__get_cpuid(1, &eax, &ebx, &ecx, &edx) == 0) {
    ecx = 0;
  }
#endif
  (void)eax;
  (void)ebx;
  (void)edx;
  /* Require PCLMULQDQ (bit 1), SSSE3 (bit 9), SSE4.1 (bit 19), AES-NI (bit 25). */
  const uint32_t want = (1u << 1) | (1u << 9) | (1u << 19) | (1u << 25);
  if ((ecx & want) == want) {
    feats |= ODIN_CPU_FEAT_HW_AES_GCM;
  }
#endif
  return feats;
}

static inline uint32_t get_cpu_features(void) {
#if defined(_MSC_VER)
  LONG v = InterlockedCompareExchange(&g_cpu_features, 0, 0);
  if ((v & (LONG)ODIN_CPU_FEAT_INITIALIZED) == 0) {
    uint32_t detected = detect_cpu_features_uncached() | ODIN_CPU_FEAT_INITIALIZED;
    InterlockedExchange(&g_cpu_features, (LONG)detected);
    v = (LONG)detected;
  }
  return ((uint32_t)v) & ~ODIN_CPU_FEAT_INITIALIZED;
#else
  uint32_t v = atomic_load_explicit(&g_cpu_features, memory_order_relaxed);
  if ((v & ODIN_CPU_FEAT_INITIALIZED) == 0) {
    v = detect_cpu_features_uncached() | ODIN_CPU_FEAT_INITIALIZED;
    atomic_store_explicit(&g_cpu_features, v, memory_order_relaxed);
  }
  return v & ~ODIN_CPU_FEAT_INITIALIZED;
#endif
}

ODIN_EXPORT uint32_t odin_crypto_cpu_features(void) {
  return get_cpu_features();
}

/* =========================================================================
 * Portable Constant-Time AES-256 (64-bit Bitsliced, 4 blocks in parallel)
 * + Constant-Time 64-bit GHASH (zero lookup tables, side-channel safe)
 * ========================================================================= */

/*
 * Bitslice layout: 4 AES blocks (b = 0..3), 4 columns (c = 0..3), 4 rows (r = 0..3).
 * AES state byte index for (r, c) is 4*c + r.
 * Bit position in uint64_t q[bit_plane] is: pos = 16*r + 4*c + b.
 *   - Row r occupies bits [16*r .. 16*r + 15].
 *   - Within a row, column c occupies bits [4*c .. 4*c + 3] (one bit per block).
 */
static void aes_bs_sbox(uint64_t q[8]) {
  /* Boyar-Peralta 2010 constant-time AES S-box (115 gates). */
  uint64_t x0 = q[7], x1 = q[6], x2 = q[5], x3 = q[4];
  uint64_t x4 = q[3], x5 = q[2], x6 = q[1], x7 = q[0];

  uint64_t y14 = x3 ^ x5;
  uint64_t y13 = x0 ^ x6;
  uint64_t y9  = x0 ^ x3;
  uint64_t y8  = x0 ^ x5;
  uint64_t t0  = x1 ^ x2;
  uint64_t y1  = t0 ^ x7;
  uint64_t y4  = y1 ^ x3;
  uint64_t y12 = y13 ^ y14;
  uint64_t y2  = y1 ^ x0;
  uint64_t y5  = y1 ^ x6;
  uint64_t y3  = y5 ^ y8;
  uint64_t t1  = x4 ^ y12;
  uint64_t y15 = t1 ^ x5;
  uint64_t y20 = t1 ^ x1;
  uint64_t y6  = y15 ^ x7;
  uint64_t y10 = y15 ^ t0;
  uint64_t y11 = y20 ^ y9;
  uint64_t y7  = x7 ^ y11;
  uint64_t y17 = y10 ^ y11;
  uint64_t y19 = y10 ^ y8;
  uint64_t y16 = t0 ^ y11;
  uint64_t y21 = y13 ^ y16;
  uint64_t y18 = x0 ^ y16;

  uint64_t t2  = y12 & y15;
  uint64_t t3  = y3  & y6;
  uint64_t t4  = t3  ^ t2;
  uint64_t t5  = y4  & x7;
  uint64_t t6  = t5  ^ t2;
  uint64_t t7  = y13 & y16;
  uint64_t t8  = y5  & y1;
  uint64_t t9  = t8  ^ t7;
  uint64_t t10 = y2  & y7;
  uint64_t t11 = t10 ^ t7;
  uint64_t t12 = y9  & y11;
  uint64_t t13 = y14 & y17;
  uint64_t t14 = t13 ^ t12;
  uint64_t t15 = y8  & y10;
  uint64_t t16 = t15 ^ t12;
  uint64_t t17 = t4  ^ t14;
  uint64_t t18 = t6  ^ t16;
  uint64_t t19 = t9  ^ t14;
  uint64_t t20 = t11 ^ t16;
  uint64_t t21 = t17 ^ y20;
  uint64_t t22 = t18 ^ y19;
  uint64_t t23 = t19 ^ y21;
  uint64_t t24 = t20 ^ y18;

  uint64_t t25 = t21 ^ t22;
  uint64_t t26 = t21 & t23;
  uint64_t t27 = t24 ^ t26;
  uint64_t t28 = t25 & t27;
  uint64_t t29 = t28 ^ t22;
  uint64_t t30 = t23 ^ t24;
  uint64_t t31 = t22 ^ t26;
  uint64_t t32 = t31 & t30;
  uint64_t t33 = t32 ^ t24;
  uint64_t t34 = t23 ^ t33;
  uint64_t t35 = t27 ^ t33;
  uint64_t t36 = t24 & t35;
  uint64_t t37 = t36 ^ t34;
  uint64_t t38 = t27 ^ t36;
  uint64_t t39 = t29 & t38;
  uint64_t t40 = t25 ^ t39;

  uint64_t t41 = t40 ^ t37;
  uint64_t t42 = t29 ^ t33;
  uint64_t t43 = t29 ^ t40;
  uint64_t t44 = t33 ^ t37;
  uint64_t t45 = t42 ^ t41;
  uint64_t z0  = t44 & y15;
  uint64_t z1  = t37 & y6;
  uint64_t z2  = t33 & x7;
  uint64_t z3  = t43 & y16;
  uint64_t z4  = t40 & y1;
  uint64_t z5  = t29 & y7;
  uint64_t z6  = t42 & y11;
  uint64_t z7  = t45 & y17;
  uint64_t z8  = t41 & y10;
  uint64_t z9  = t44 & y12;
  uint64_t z10 = t37 & y3;
  uint64_t z11 = t33 & y4;
  uint64_t z12 = t43 & y13;
  uint64_t z13 = t40 & y5;
  uint64_t z14 = t29 & y2;
  uint64_t z15 = t42 & y9;
  uint64_t z16 = t45 & y14;
  uint64_t z17 = t41 & y8;

  uint64_t t46 = z15 ^ z16;
  uint64_t t47 = z10 ^ z11;
  uint64_t t48 = z5  ^ z13;
  uint64_t t49 = z9  ^ z10;
  uint64_t t50 = z2  ^ z12;
  uint64_t t51 = z2  ^ z5;
  uint64_t t52 = z7  ^ z8;
  uint64_t t53 = z0  ^ z3;
  uint64_t t54 = z6  ^ z7;
  uint64_t t55 = z16 ^ z17;
  uint64_t t56 = z12 ^ t48;
  uint64_t t57 = t50 ^ t53;
  uint64_t t58 = z4  ^ t46;
  uint64_t t59 = z3  ^ t54;
  uint64_t t60 = t46 ^ t57;
  uint64_t t61 = z14 ^ t57;
  uint64_t t62 = t52 ^ t58;
  uint64_t t63 = t49 ^ t58;
  uint64_t t64 = z4  ^ t59;
  uint64_t t65 = t61 ^ t62;
  uint64_t t66 = z1  ^ t63;
  uint64_t s0  = t59 ^ t63;
  uint64_t s6  = t56 ^ ~t62;
  uint64_t s7  = t48 ^ ~t60;
  uint64_t t67 = t64 ^ t65;
  uint64_t s3  = t53 ^ t66;
  uint64_t s4  = t51 ^ t66;
  uint64_t s5  = t47 ^ t65;
  uint64_t s1  = t64 ^ ~s3;
  uint64_t s2  = t55 ^ ~t67;

  q[7] = s0;
  q[6] = s1;
  q[5] = s2;
  q[4] = s3;
  q[3] = s4;
  q[2] = s5;
  q[1] = s6;
  q[0] = s7;
}

static uint32_t aes_subword_ct(uint32_t w) {
  uint64_t q[8] = {0, 0, 0, 0, 0, 0, 0, 0};
  for (unsigned int i = 0; i < 4; i++) {
    uint8_t b = (uint8_t)(w >> (8u * i));
    for (unsigned int bit = 0; bit < 8; bit++) {
      q[bit] |= ((uint64_t)((b >> bit) & 1u)) << i;
    }
  }
  aes_bs_sbox(q);
  uint32_t out = 0;
  for (unsigned int i = 0; i < 4; i++) {
    uint32_t b = 0;
    for (unsigned int bit = 0; bit < 8; bit++) {
      b |= (uint32_t)(((q[bit] >> i) & 1u) << bit);
    }
    out |= b << (8u * i);
  }
  return out;
}

static void aes256_key_schedule_bytes(const uint8_t key[32], uint8_t rk[15][16]) {
  static const uint8_t rcon[7] = {0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40};
  uint32_t w[60];
  for (unsigned int i = 0; i < 8; i++) {
    w[i] = load_le32(key + 4u * i);
  }
  for (unsigned int i = 8; i < 60; i++) {
    uint32_t t = w[i - 1];
    if ((i & 7u) == 0) {
      t = (t >> 8) | (t << 24);
      t = aes_subword_ct(t) ^ (uint32_t)rcon[(i / 8u) - 1u];
    } else if ((i & 7u) == 4) {
      t = aes_subword_ct(t);
    }
    w[i] = w[i - 8] ^ t;
  }
  for (unsigned int r = 0; r < 15; r++) {
    for (unsigned int c = 0; c < 4; c++) {
      store_le32(rk[r] + 4u * c, w[4u * r + c]);
    }
  }
  odin_secure_zero(w, sizeof(w));
}

static void aes_bs_shift_rows(uint64_t q[8]) {
  for (unsigned int i = 0; i < 8; i++) {
    uint64_t x = q[i];
    uint64_t r0 = x & 0x000000000000FFFFULL;
    uint64_t r1 = (x >> 16) & 0xFFFFULL;
    uint64_t r2 = (x >> 32) & 0xFFFFULL;
    uint64_t r3 = (x >> 48) & 0xFFFFULL;
    r1 = ((r1 >> 4) | (r1 << 12)) & 0xFFFFULL;
    r2 = ((r2 >> 8) | (r2 << 8)) & 0xFFFFULL;
    r3 = ((r3 >> 12) | (r3 << 4)) & 0xFFFFULL;
    q[i] = r0 | (r1 << 16) | (r2 << 32) | (r3 << 48);
  }
}

static void aes_bs_mix_columns(uint64_t q[8]) {
  uint64_t s1[8], s2[8], s3[8], d[8];
  for (unsigned int i = 0; i < 8; i++) {
    s1[i] = rotr64(q[i], 16);
    s2[i] = rotr64(q[i], 32);
    s3[i] = rotr64(q[i], 48);
    d[i] = q[i] ^ s1[i];
  }
  q[0] = d[7] ^ s1[0] ^ s2[0] ^ s3[0];
  q[1] = d[0] ^ d[7] ^ s1[1] ^ s2[1] ^ s3[1];
  q[2] = d[1] ^ s1[2] ^ s2[2] ^ s3[2];
  q[3] = d[2] ^ d[7] ^ s1[3] ^ s2[3] ^ s3[3];
  q[4] = d[3] ^ d[7] ^ s1[4] ^ s2[4] ^ s3[4];
  q[5] = d[4] ^ s1[5] ^ s2[5] ^ s3[5];
  q[6] = d[5] ^ s1[6] ^ s2[6] ^ s3[6];
  q[7] = d[6] ^ s1[7] ^ s2[7] ^ s3[7];
}

static void aes_bs_expand_keys(const uint8_t rk_bytes[15][16], uint64_t rk_bs[15][8]) {
  for (unsigned int round = 0; round < 15; round++) {
    for (unsigned int bit = 0; bit < 8; bit++) {
      uint64_t w = 0;
      for (unsigned int r = 0; r < 4; r++) {
        for (unsigned int c = 0; c < 4; c++) {
          uint8_t byte = rk_bytes[round][4u * c + r];
          if ((byte >> bit) & 1u) {
            w |= 0xFULL << (16u * r + 4u * c);
          }
        }
      }
      rk_bs[round][bit] = w;
    }
  }
}

static void aes_bs_encrypt4(const uint64_t rk_bs[15][8],
                            const uint8_t in[4][16],
                            uint8_t out[4][16]) {
  uint64_t q[8] = {0, 0, 0, 0, 0, 0, 0, 0};
  for (unsigned int b = 0; b < 4; b++) {
    for (unsigned int c = 0; c < 4; c++) {
      for (unsigned int r = 0; r < 4; r++) {
        uint8_t byte = in[b][4u * c + r];
        unsigned int pos = 16u * r + 4u * c + b;
        q[0] |= ((uint64_t)((byte >> 0) & 1u)) << pos;
        q[1] |= ((uint64_t)((byte >> 1) & 1u)) << pos;
        q[2] |= ((uint64_t)((byte >> 2) & 1u)) << pos;
        q[3] |= ((uint64_t)((byte >> 3) & 1u)) << pos;
        q[4] |= ((uint64_t)((byte >> 4) & 1u)) << pos;
        q[5] |= ((uint64_t)((byte >> 5) & 1u)) << pos;
        q[6] |= ((uint64_t)((byte >> 6) & 1u)) << pos;
        q[7] |= ((uint64_t)((byte >> 7) & 1u)) << pos;
      }
    }
  }

  for (unsigned int i = 0; i < 8; i++) q[i] ^= rk_bs[0][i];
  for (unsigned int round = 1; round <= 13; round++) {
    aes_bs_sbox(q);
    aes_bs_shift_rows(q);
    aes_bs_mix_columns(q);
    for (unsigned int i = 0; i < 8; i++) q[i] ^= rk_bs[round][i];
  }
  aes_bs_sbox(q);
  aes_bs_shift_rows(q);
  for (unsigned int i = 0; i < 8; i++) q[i] ^= rk_bs[14][i];

  for (unsigned int b = 0; b < 4; b++) {
    for (unsigned int c = 0; c < 4; c++) {
      for (unsigned int r = 0; r < 4; r++) {
        unsigned int pos = 16u * r + 4u * c + b;
        uint8_t byte =
            (uint8_t)((((q[0] >> pos) & 1u) << 0) |
                      (((q[1] >> pos) & 1u) << 1) |
                      (((q[2] >> pos) & 1u) << 2) |
                      (((q[3] >> pos) & 1u) << 3) |
                      (((q[4] >> pos) & 1u) << 4) |
                      (((q[5] >> pos) & 1u) << 5) |
                      (((q[6] >> pos) & 1u) << 6) |
                      (((q[7] >> pos) & 1u) << 7));
        out[b][4u * c + r] = byte;
      }
    }
  }
}

/* Constant-time 32x32->64 carry-less multiply (BearSSL bmul trick). */
static inline uint64_t bmul32(uint32_t x, uint32_t y) {
  uint32_t x0 = x & 0x11111111u;
  uint32_t x1 = x & 0x22222222u;
  uint32_t x2 = x & 0x44444444u;
  uint32_t x3 = x & 0x88888888u;
  uint32_t y0 = y & 0x11111111u;
  uint32_t y1 = y & 0x22222222u;
  uint32_t y2 = y & 0x44444444u;
  uint32_t y3 = y & 0x88888888u;

  uint64_t z0 = ((uint64_t)x0 * y0) ^ ((uint64_t)x1 * y3) ^
                ((uint64_t)x2 * y2) ^ ((uint64_t)x3 * y1);
  uint64_t z1 = ((uint64_t)x0 * y1) ^ ((uint64_t)x1 * y0) ^
                ((uint64_t)x2 * y3) ^ ((uint64_t)x3 * y2);
  uint64_t z2 = ((uint64_t)x0 * y2) ^ ((uint64_t)x1 * y1) ^
                ((uint64_t)x2 * y0) ^ ((uint64_t)x3 * y3);
  uint64_t z3 = ((uint64_t)x0 * y3) ^ ((uint64_t)x1 * y2) ^
                ((uint64_t)x2 * y1) ^ ((uint64_t)x3 * y0);

  return (z0 & 0x1111111111111111ULL) |
         (z1 & 0x2222222222222222ULL) |
         (z2 & 0x4444444444444444ULL) |
         (z3 & 0x8888888888888888ULL);
}

/* Constant-time 64x64->128 carry-less multiply via Karatsuba. */
static inline void bmul64(uint64_t x, uint64_t y, uint64_t *hi, uint64_t *lo) {
  uint32_t xl = (uint32_t)x;
  uint32_t xh = (uint32_t)(x >> 32);
  uint32_t yl = (uint32_t)y;
  uint32_t yh = (uint32_t)(y >> 32);

  uint64_t z0 = bmul32(xl, yl);
  uint64_t z2 = bmul32(xh, yh);
  uint64_t z1 = bmul32(xl ^ xh, yl ^ yh) ^ z0 ^ z2;

  *lo = z0 ^ (z1 << 32);
  *hi = z2 ^ (z1 >> 32);
}

typedef struct {
  uint64_t hi;
  uint64_t lo;
} ghash_u128;

static inline ghash_u128 ghash_load_block(const uint8_t b[16]) {
  ghash_u128 v;
  v.hi = load_be64(b);
  v.lo = load_be64(b + 8);
  return v;
}

static inline void ghash_store_block(uint8_t b[16], ghash_u128 v) {
  store_be64(b, v.hi);
  store_be64(b + 8, v.lo);
}

/* Pre-shift H by x mod P_rev in reflected domain: H' = (H << 1) ^ (msb ? (0xC2<<56, 1) : 0). */
static inline ghash_u128 ghash_shift1_portable(ghash_u128 h) {
  uint64_t mask = (uint64_t)(-(int64_t)(h.hi >> 63));
  ghash_u128 out;
  out.hi = (h.hi << 1) | (h.lo >> 63);
  out.lo = h.lo << 1;
  out.hi ^= mask & 0xC200000000000000ULL;
  out.lo ^= mask & 0x0000000000000001ULL;
  return out;
}

static inline ghash_u128 ghash_mul_portable(ghash_u128 a, ghash_u128 h1) {
  uint64_t lo_hi, lo_lo, hi_hi, hi_lo, mid_hi, mid_lo;
  bmul64(a.lo, h1.lo, &lo_hi, &lo_lo);
  bmul64(a.hi, h1.hi, &hi_hi, &hi_lo);
  bmul64(a.lo ^ a.hi, h1.lo ^ h1.hi, &mid_hi, &mid_lo);
  mid_lo ^= lo_lo ^ hi_lo;
  mid_hi ^= lo_hi ^ hi_hi;

  uint64_t d0 = lo_lo;
  uint64_t d1 = lo_hi ^ mid_lo;
  uint64_t d2 = hi_lo ^ mid_hi;
  uint64_t d3 = hi_hi;

  /* 2-step reflected reduction with q = x^63 + x^62 + x^57 (0xC200000000000000). */
  uint64_t p_lo = (d0 << 63) ^ (d0 << 62) ^ (d0 << 57);
  uint64_t p_hi = (d0 >> 1) ^ (d0 >> 2) ^ (d0 >> 7);
  d1 ^= p_lo;
  d2 ^= d0 ^ p_hi;

  uint64_t r_lo = (d1 << 63) ^ (d1 << 62) ^ (d1 << 57);
  uint64_t r_hi = (d1 >> 1) ^ (d1 >> 2) ^ (d1 >> 7);

  ghash_u128 res;
  res.lo = d2 ^ r_lo;
  res.hi = d3 ^ d1 ^ r_hi;
  return res;
}

static void gcm_portable_core(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *in,
    size_t len,
    uint8_t *out,
    uint8_t tag_out[16],
    int encrypt) {
  uint8_t rk_bytes[15][16];
  uint64_t rk_bs[15][8];
  aes256_key_schedule_bytes(key, rk_bytes);
  aes_bs_expand_keys(rk_bytes, rk_bs);

  /* Compute H = E_K(0^128) and J0_enc = E_K(nonce || 0x00000001) together. */
  uint8_t init_in[4][16];
  uint8_t init_out[4][16];
  memset(init_in, 0, sizeof(init_in));
  memcpy(init_in[1], nonce, 12);
  store_be32(init_in[1] + 12, 1u);
  aes_bs_encrypt4(rk_bs, init_in, init_out);

  ghash_u128 h_rev = ghash_load_block(init_out[0]);
  ghash_u128 h1 = ghash_shift1_portable(h_rev);
  uint8_t j0_enc[16];
  memcpy(j0_enc, init_out[1], 16);

  ghash_u128 acc = {0, 0};
  uint32_t ctr = 2u;
  uint8_t ctr_blks[4][16];
  uint8_t ks[4][16];
  for (unsigned int b = 0; b < 4; b++) {
    memcpy(ctr_blks[b], nonce, 12);
  }

  size_t off = 0;
  while (len - off >= 64) {
    for (unsigned int b = 0; b < 4; b++) {
      store_be32(ctr_blks[b] + 12, ctr++);
    }
    aes_bs_encrypt4(rk_bs, ctr_blks, ks);
    for (unsigned int b = 0; b < 4; b++) {
      uint8_t ct_blk[16];
      const uint8_t *src = in + off + 16u * b;
      uint8_t *dst = out + off + 16u * b;
      if (encrypt) {
        for (unsigned int j = 0; j < 16; j++) ct_blk[j] = src[j] ^ ks[b][j];
        memcpy(dst, ct_blk, 16);
      } else {
        memcpy(ct_blk, src, 16);
        for (unsigned int j = 0; j < 16; j++) dst[j] = ct_blk[j] ^ ks[b][j];
      }
      ghash_u128 c = ghash_load_block(ct_blk);
      acc.hi ^= c.hi;
      acc.lo ^= c.lo;
      acc = ghash_mul_portable(acc, h1);
    }
    off += 64;
  }

  if (off < len) {
    for (unsigned int b = 0; b < 4; b++) {
      store_be32(ctr_blks[b] + 12, ctr++);
    }
    aes_bs_encrypt4(rk_bs, ctr_blks, ks);
    unsigned int b = 0;
    while (len - off >= 16) {
      uint8_t ct_blk[16];
      const uint8_t *src = in + off;
      uint8_t *dst = out + off;
      if (encrypt) {
        for (unsigned int j = 0; j < 16; j++) ct_blk[j] = src[j] ^ ks[b][j];
        memcpy(dst, ct_blk, 16);
      } else {
        memcpy(ct_blk, src, 16);
        for (unsigned int j = 0; j < 16; j++) dst[j] = ct_blk[j] ^ ks[b][j];
      }
      ghash_u128 c = ghash_load_block(ct_blk);
      acc.hi ^= c.hi;
      acc.lo ^= c.lo;
      acc = ghash_mul_portable(acc, h1);
      off += 16;
      b++;
    }
    if (off < len) {
      size_t rem = len - off;
      uint8_t ct_blk[16];
      memset(ct_blk, 0, sizeof(ct_blk));
      const uint8_t *src = in + off;
      uint8_t *dst = out + off;
      if (encrypt) {
        for (size_t j = 0; j < rem; j++) ct_blk[j] = src[j] ^ ks[b][j];
        memcpy(dst, ct_blk, rem);
      } else {
        memcpy(ct_blk, src, rem);
        for (size_t j = 0; j < rem; j++) dst[j] = ct_blk[j] ^ ks[b][j];
      }
      ghash_u128 c = ghash_load_block(ct_blk);
      acc.hi ^= c.hi;
      acc.lo ^= c.lo;
      acc = ghash_mul_portable(acc, h1);
    }
  }

  /* Final length block: [0 (64-bit AAD bitlen)] || [len * 8 (64-bit CT bitlen)]. */
  acc.lo ^= (uint64_t)len * 8ULL;
  acc = ghash_mul_portable(acc, h1);

  uint8_t ghash_bytes[16];
  ghash_store_block(ghash_bytes, acc);
  for (unsigned int i = 0; i < 16; i++) {
    tag_out[i] = ghash_bytes[i] ^ j0_enc[i];
  }

  odin_secure_zero(rk_bytes, sizeof(rk_bytes));
  odin_secure_zero(rk_bs, sizeof(rk_bs));
  odin_secure_zero(init_out, sizeof(init_out));
  odin_secure_zero(j0_enc, sizeof(j0_enc));
  odin_secure_zero(ks, sizeof(ks));
}

ODIN_EXPORT int32_t odin_aes256_gcm_seal_portable(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *plain,
    size_t len,
    uint8_t *out) {
  if (key == NULL || nonce == NULL || out == NULL ||
      (len > 0 && plain == NULL) || !odin_gcm_plain_len_valid(len)) {
    return -1;
  }
  uint8_t tag[16];
  gcm_portable_core(key, nonce, plain, len, out, tag, 1);
  memcpy(out + len, tag, 16);
  odin_secure_zero(tag, sizeof(tag));
  return 0;
}

ODIN_EXPORT int32_t odin_aes256_gcm_open_portable(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *ct_and_tag,
    size_t ct_len,
    uint8_t *plain_out) {
  if (key == NULL || nonce == NULL || ct_and_tag == NULL || ct_len < 16) {
    return -1;
  }
  size_t plain_len = ct_len - 16;
  if ((plain_len > 0 && plain_out == NULL) ||
      !odin_gcm_plain_len_valid(plain_len)) {
    return -1;
  }
  uint8_t expected_tag[16];
  memcpy(expected_tag, ct_and_tag + plain_len, 16);
  uint8_t computed_tag[16];
  gcm_portable_core(key, nonce, ct_and_tag, plain_len, plain_out, computed_tag, 0);
  int ok = odin_ct_equal(expected_tag, computed_tag, 16);
  odin_secure_zero(expected_tag, sizeof(expected_tag));
  odin_secure_zero(computed_tag, sizeof(computed_tag));
  if (!ok) {
    if (plain_len > 0) {
      odin_secure_zero(plain_out, plain_len);
    }
    return -2;
  }
  return 0;
}

/* =========================================================================
 * ARM64 Hardware AES-256-GCM (4-way Stitched ARMv8 AES + 4-way PMULL GHASH)
 * ========================================================================= */

#if defined(ODIN_ARCH_ARM64)

#if defined(_MSC_VER)
#define ODIN_TARGET_ARM64_CRYPTO
#define ODIN_TARGET_ARM64_CRC
#elif defined(__GNUC__) && !defined(__clang__)
#define ODIN_TARGET_ARM64_CRYPTO __attribute__((target("+crypto")))
#define ODIN_TARGET_ARM64_CRC    __attribute__((target("+crc")))
#else
#define ODIN_TARGET_ARM64_CRYPTO __attribute__((target("crypto")))
#define ODIN_TARGET_ARM64_CRC    __attribute__((target("crc")))
#endif

static inline uint8x16_t arm64_rev_bytes16(uint8x16_t x) {
  x = vrev64q_u8(x);
  return vextq_u8(x, x, 8);
}

ODIN_TARGET_ARM64_CRYPTO
static inline uint8x16_t arm64_aes_encrypt_block(uint8x16_t b, const uint8x16_t rk[15]) {
  b = vaesmcq_u8(vaeseq_u8(b, rk[0]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[1]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[2]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[3]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[4]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[5]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[6]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[7]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[8]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[9]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[10]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[11]));
  b = vaesmcq_u8(vaeseq_u8(b, rk[12]));
  b = vaeseq_u8(b, rk[13]);
  return veorq_u8(b, rk[14]);
}

ODIN_TARGET_ARM64_CRYPTO
static inline uint64x2_t arm64_pmull64(uint64_t a, uint64_t b) {
  return vreinterpretq_u64_p128(vmull_p64((poly64_t)a, (poly64_t)b));
}

ODIN_TARGET_ARM64_CRYPTO
static inline uint64x2_t arm64_ghash_shift1(uint64x2_t h) {
  uint64_t lo = vgetq_lane_u64(h, 0);
  uint64_t hi = vgetq_lane_u64(h, 1);
  uint64_t mask = (uint64_t)(-(int64_t)(hi >> 63));
  uint64_t out_hi = ((hi << 1) | (lo >> 63)) ^ (mask & 0xC200000000000000ULL);
  uint64_t out_lo = (lo << 1) ^ (mask & 0x0000000000000001ULL);
  return vcombine_u64(vcreate_u64(out_lo), vcreate_u64(out_hi));
}

ODIN_TARGET_ARM64_CRYPTO
static inline uint64x2_t arm64_ghash_reduce(uint64x2_t lo, uint64x2_t mid, uint64x2_t hi) {
  /* Combine Karatsuba terms into (d3:d2 : d1:d0) as two 128-bit lanes (t_lo, t_hi). */
  uint64x2_t zero = vdupq_n_u64(0);
  uint64x2_t t_lo = veorq_u64(lo, vextq_u64(zero, mid, 1));
  uint64x2_t t_hi = veorq_u64(hi, vextq_u64(mid, zero, 1));

  /* 2-step reflected reduction with q = 0xC200000000000000. */
  const uint64_t q = 0xC200000000000000ULL;
  uint64_t d0 = vgetq_lane_u64(t_lo, 0);
  uint64x2_t p = arm64_pmull64(d0, q);
  /* d1 ^= p_lo; d2 ^= d0 ^ p_hi */
  uint64_t d1 = vgetq_lane_u64(t_lo, 1) ^ vgetq_lane_u64(p, 0);
  uint64_t d2 = vgetq_lane_u64(t_hi, 0) ^ d0 ^ vgetq_lane_u64(p, 1);
  uint64_t d3 = vgetq_lane_u64(t_hi, 1);

  uint64x2_t r = arm64_pmull64(d1, q);
  uint64_t r_lo = d2 ^ vgetq_lane_u64(r, 0);
  uint64_t r_hi = d3 ^ d1 ^ vgetq_lane_u64(r, 1);
  return vcombine_u64(vcreate_u64(r_lo), vcreate_u64(r_hi));
}

ODIN_TARGET_ARM64_CRYPTO
static inline uint64x2_t arm64_ghash_mul(uint64x2_t a, uint64x2_t h1) {
  uint64_t a0 = vgetq_lane_u64(a, 0);
  uint64_t a1 = vgetq_lane_u64(a, 1);
  uint64_t h0 = vgetq_lane_u64(h1, 0);
  uint64_t h1_hi = vgetq_lane_u64(h1, 1);

  uint64x2_t lo = arm64_pmull64(a0, h0);
  uint64x2_t hi = arm64_pmull64(a1, h1_hi);
  uint64x2_t mid = veorq_u64(veorq_u64(arm64_pmull64(a0 ^ a1, h0 ^ h1_hi), lo), hi);
  return arm64_ghash_reduce(lo, mid, hi);
}

ODIN_TARGET_ARM64_CRYPTO
static void gcm_arm64_core(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *in,
    size_t len,
    uint8_t *out,
    uint8_t tag_out[16],
    int encrypt) {
  uint8_t rk_bytes[15][16];
  uint8x16_t rk[15];
  aes256_key_schedule_bytes(key, rk_bytes);
  for (unsigned int i = 0; i < 15; i++) {
    rk[i] = vld1q_u8(rk_bytes[i]);
  }

  /* H = E_K(0^128), J0_enc = E_K(nonce || 1). */
  uint8x16_t h_blk = arm64_aes_encrypt_block(vdupq_n_u8(0), rk);
  uint64x2_t h_rev = vreinterpretq_u64_u8(arm64_rev_bytes16(h_blk));
  uint64x2_t h1 = arm64_ghash_shift1(h_rev);

  uint8_t ctr_init[16];
  memcpy(ctr_init, nonce, 12);
  store_be32(ctr_init + 12, 1u);
  uint32x4_t ctr_base = vreinterpretq_u32_u8(vld1q_u8(ctr_init));
  uint8x16_t j0_enc = arm64_aes_encrypt_block(vreinterpretq_u8_u32(ctr_base), rk);

  /* Precompute H2, H3, H4 for 4-way aggregated GHASH when len >= 64. */
  uint64x2_t h2 = h1, h3 = h1, h4 = h1;
  uint64_t h1_0 = vgetq_lane_u64(h1, 0), h1_1 = vgetq_lane_u64(h1, 1), h1_x = h1_0 ^ h1_1;
  uint64_t h2_0 = 0, h2_1 = 0, h2_x = 0;
  uint64_t h3_0 = 0, h3_1 = 0, h3_x = 0;
  uint64_t h4_0 = 0, h4_1 = 0, h4_x = 0;
  if (len >= 64) {
    uint64x2_t h2_raw = arm64_ghash_mul(h_rev, h1);
    h2 = arm64_ghash_shift1(h2_raw);
    uint64x2_t h3_raw = arm64_ghash_mul(h2_raw, h1);
    h3 = arm64_ghash_shift1(h3_raw);
    uint64x2_t h4_raw = arm64_ghash_mul(h3_raw, h1);
    h4 = arm64_ghash_shift1(h4_raw);

    h2_0 = vgetq_lane_u64(h2, 0); h2_1 = vgetq_lane_u64(h2, 1); h2_x = h2_0 ^ h2_1;
    h3_0 = vgetq_lane_u64(h3, 0); h3_1 = vgetq_lane_u64(h3, 1); h3_x = h3_0 ^ h3_1;
    h4_0 = vgetq_lane_u64(h4, 0); h4_1 = vgetq_lane_u64(h4, 1); h4_x = h4_0 ^ h4_1;
  }

  uint64x2_t acc = vdupq_n_u64(0);
  uint32_t ctr = 2u;
  size_t off = 0;

  /* 4-way stitched AES-256-CTR + 4-way Karatsuba PMULL GHASH. */
  while (len - off >= 64) {
    uint8x16_t b0 = vreinterpretq_u8_u32(vsetq_lane_u32(bswap32(ctr), ctr_base, 3));
    uint8x16_t b1 = vreinterpretq_u8_u32(vsetq_lane_u32(bswap32(ctr + 1u), ctr_base, 3));
    uint8x16_t b2 = vreinterpretq_u8_u32(vsetq_lane_u32(bswap32(ctr + 2u), ctr_base, 3));
    uint8x16_t b3 = vreinterpretq_u8_u32(vsetq_lane_u32(bswap32(ctr + 3u), ctr_base, 3));
    ctr += 4u;

    for (unsigned int r = 0; r < 13; r++) {
      uint8x16_t k = rk[r];
      b0 = vaesmcq_u8(vaeseq_u8(b0, k));
      b1 = vaesmcq_u8(vaeseq_u8(b1, k));
      b2 = vaesmcq_u8(vaeseq_u8(b2, k));
      b3 = vaesmcq_u8(vaeseq_u8(b3, k));
    }
    uint8x16_t k13 = rk[13], k14 = rk[14];
    b0 = veorq_u8(vaeseq_u8(b0, k13), k14);
    b1 = veorq_u8(vaeseq_u8(b1, k13), k14);
    b2 = veorq_u8(vaeseq_u8(b2, k13), k14);
    b3 = veorq_u8(vaeseq_u8(b3, k13), k14);

    uint8x16_t in0 = vld1q_u8(in + off);
    uint8x16_t in1 = vld1q_u8(in + off + 16);
    uint8x16_t in2 = vld1q_u8(in + off + 32);
    uint8x16_t in3 = vld1q_u8(in + off + 48);

    uint8x16_t out0 = veorq_u8(in0, b0);
    uint8x16_t out1 = veorq_u8(in1, b1);
    uint8x16_t out2 = veorq_u8(in2, b2);
    uint8x16_t out3 = veorq_u8(in3, b3);

    vst1q_u8(out + off, out0);
    vst1q_u8(out + off + 16, out1);
    vst1q_u8(out + off + 32, out2);
    vst1q_u8(out + off + 48, out3);

    uint64x2_t c0 = veorq_u64(acc, vreinterpretq_u64_u8(arm64_rev_bytes16(encrypt ? out0 : in0)));
    uint64x2_t c1 = vreinterpretq_u64_u8(arm64_rev_bytes16(encrypt ? out1 : in1));
    uint64x2_t c2 = vreinterpretq_u64_u8(arm64_rev_bytes16(encrypt ? out2 : in2));
    uint64x2_t c3 = vreinterpretq_u64_u8(arm64_rev_bytes16(encrypt ? out3 : in3));

    uint64_t c0_0 = vgetq_lane_u64(c0, 0), c0_1 = vgetq_lane_u64(c0, 1);
    uint64_t c1_0 = vgetq_lane_u64(c1, 0), c1_1 = vgetq_lane_u64(c1, 1);
    uint64_t c2_0 = vgetq_lane_u64(c2, 0), c2_1 = vgetq_lane_u64(c2, 1);
    uint64_t c3_0 = vgetq_lane_u64(c3, 0), c3_1 = vgetq_lane_u64(c3, 1);

    uint64x2_t lo = veorq_u64(
        veorq_u64(arm64_pmull64(c0_0, h4_0), arm64_pmull64(c1_0, h3_0)),
        veorq_u64(arm64_pmull64(c2_0, h2_0), arm64_pmull64(c3_0, h1_0)));
    uint64x2_t hi = veorq_u64(
        veorq_u64(arm64_pmull64(c0_1, h4_1), arm64_pmull64(c1_1, h3_1)),
        veorq_u64(arm64_pmull64(c2_1, h2_1), arm64_pmull64(c3_1, h1_1)));
    uint64x2_t mid = veorq_u64(
        veorq_u64(arm64_pmull64(c0_0 ^ c0_1, h4_x), arm64_pmull64(c1_0 ^ c1_1, h3_x)),
        veorq_u64(arm64_pmull64(c2_0 ^ c2_1, h2_x), arm64_pmull64(c3_0 ^ c3_1, h1_x)));
    mid = veorq_u64(veorq_u64(mid, lo), hi);

    acc = arm64_ghash_reduce(lo, mid, hi);
    off += 64;
  }

  /* Remaining full 16-byte blocks. */
  while (len - off >= 16) {
    uint8x16_t ks = arm64_aes_encrypt_block(
        vreinterpretq_u8_u32(vsetq_lane_u32(bswap32(ctr++), ctr_base, 3)), rk);
    uint8x16_t in0 = vld1q_u8(in + off);
    uint8x16_t out0 = veorq_u8(in0, ks);
    vst1q_u8(out + off, out0);
    uint64x2_t c0 = vreinterpretq_u64_u8(arm64_rev_bytes16(encrypt ? out0 : in0));
    acc = arm64_ghash_mul(veorq_u64(acc, c0), h1);
    off += 16;
  }

  /* Final partial block (if any). */
  if (off < len) {
    size_t rem = len - off;
    uint8x16_t ks_v = arm64_aes_encrypt_block(
        vreinterpretq_u8_u32(vsetq_lane_u32(bswap32(ctr++), ctr_base, 3)), rk);
    uint8_t ks[16];
    vst1q_u8(ks, ks_v);
    uint8_t ct_blk[16];
    memset(ct_blk, 0, sizeof(ct_blk));
    const uint8_t *src = in + off;
    uint8_t *dst = out + off;
    if (encrypt) {
      for (size_t j = 0; j < rem; j++) ct_blk[j] = src[j] ^ ks[j];
      memcpy(dst, ct_blk, rem);
    } else {
      memcpy(ct_blk, src, rem);
      for (size_t j = 0; j < rem; j++) dst[j] = ct_blk[j] ^ ks[j];
    }
    uint64x2_t c0 = vreinterpretq_u64_u8(arm64_rev_bytes16(vld1q_u8(ct_blk)));
    acc = arm64_ghash_mul(veorq_u64(acc, c0), h1);
    odin_secure_zero(ks, sizeof(ks));
  }

  /* Final length block: [0 (AAD bitlen)] || [len * 8 (CT bitlen)]. */
  uint64x2_t len_blk = vcombine_u64(vcreate_u64((uint64_t)len * 8ULL), vcreate_u64(0));
  acc = arm64_ghash_mul(veorq_u64(acc, len_blk), h1);

  uint8x16_t tag_v = veorq_u8(arm64_rev_bytes16(vreinterpretq_u8_u64(acc)), j0_enc);
  vst1q_u8(tag_out, tag_v);

  odin_secure_zero(rk_bytes, sizeof(rk_bytes));
  odin_secure_zero(rk, sizeof(rk));
}

#endif /* ODIN_ARCH_ARM64 */

/* =========================================================================
 * x86_64 Hardware AES-256-GCM (4-way Stitched AES-NI + 4-way PCLMULQDQ GHASH)
 * ========================================================================= */

#if defined(ODIN_ARCH_X64)

#if defined(_MSC_VER)
#define ODIN_TARGET_X64_AES
#else
#define ODIN_TARGET_X64_AES __attribute__((target("aes,pclmul,ssse3,sse4.1")))
#endif

ODIN_TARGET_X64_AES
static inline __m128i x64_aes_encrypt_block(__m128i b, const __m128i rk[15]) {
  b = _mm_xor_si128(b, rk[0]);
  b = _mm_aesenc_si128(b, rk[1]);
  b = _mm_aesenc_si128(b, rk[2]);
  b = _mm_aesenc_si128(b, rk[3]);
  b = _mm_aesenc_si128(b, rk[4]);
  b = _mm_aesenc_si128(b, rk[5]);
  b = _mm_aesenc_si128(b, rk[6]);
  b = _mm_aesenc_si128(b, rk[7]);
  b = _mm_aesenc_si128(b, rk[8]);
  b = _mm_aesenc_si128(b, rk[9]);
  b = _mm_aesenc_si128(b, rk[10]);
  b = _mm_aesenc_si128(b, rk[11]);
  b = _mm_aesenc_si128(b, rk[12]);
  b = _mm_aesenc_si128(b, rk[13]);
  return _mm_aesenclast_si128(b, rk[14]);
}

ODIN_TARGET_X64_AES
static inline __m128i x64_ghash_shift1(__m128i h) {
  uint64_t lo = (uint64_t)_mm_cvtsi128_si64(h);
  uint64_t hi = (uint64_t)_mm_extract_epi64(h, 1);
  uint64_t mask = (uint64_t)(-(int64_t)(hi >> 63));
  uint64_t out_hi = ((hi << 1) | (lo >> 63)) ^ (mask & 0xC200000000000000ULL);
  uint64_t out_lo = (lo << 1) ^ (mask & 0x0000000000000001ULL);
  return _mm_set_epi64x((long long)out_hi, (long long)out_lo);
}

ODIN_TARGET_X64_AES
static inline __m128i x64_ghash_reduce(__m128i lo, __m128i mid, __m128i hi) {
  __m128i t_lo = _mm_xor_si128(lo, _mm_slli_si128(mid, 8));
  __m128i t_hi = _mm_xor_si128(hi, _mm_srli_si128(mid, 8));

  __m128i poly = _mm_set_epi64x((long long)0xC200000000000000ULL, 0);
  /* Step 1: p = clmul(d0, q) */
  __m128i p = _mm_clmulepi64_si128(t_lo, poly, 0x10);
  /* d1' = d1 ^ p_lo; d2' = d2 ^ d0 ^ p_hi */
  __m128i t_lo1 = _mm_xor_si128(t_lo, _mm_slli_si128(p, 8));
  __m128i t_hi1 = _mm_xor_si128(
      _mm_xor_si128(t_hi, _mm_srli_si128(p, 8)),
      _mm_and_si128(t_lo, _mm_set_epi64x(0, -1LL)));
  /* Step 2: r = clmul(d1', q) */
  __m128i r = _mm_clmulepi64_si128(t_lo1, poly, 0x11);
  /* R_lo = d2' ^ r_lo; R_hi = d3 ^ d1' ^ r_hi */
  return _mm_xor_si128(
      _mm_xor_si128(t_hi1, r),
      _mm_and_si128(t_lo1, _mm_set_epi64x(-1LL, 0)));
}

ODIN_TARGET_X64_AES
static inline __m128i x64_ghash_mul(__m128i a, __m128i h1) {
  __m128i lo = _mm_clmulepi64_si128(a, h1, 0x00);
  __m128i hi = _mm_clmulepi64_si128(a, h1, 0x11);
  __m128i a_x = _mm_xor_si128(a, _mm_srli_si128(a, 8));
  __m128i h_x = _mm_xor_si128(h1, _mm_srli_si128(h1, 8));
  __m128i mid = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(a_x, h_x, 0x00), lo), hi);
  return x64_ghash_reduce(lo, mid, hi);
}

ODIN_TARGET_X64_AES
static void gcm_x64_core(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *in,
    size_t len,
    uint8_t *out,
    uint8_t tag_out[16],
    int encrypt) {
  uint8_t rk_bytes[15][16];
  __m128i rk[15];
  aes256_key_schedule_bytes(key, rk_bytes);
  for (unsigned int i = 0; i < 15; i++) {
    rk[i] = _mm_loadu_si128((const __m128i *)rk_bytes[i]);
  }

  const __m128i bswap = _mm_set_epi8(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15);
  __m128i h_blk = x64_aes_encrypt_block(_mm_setzero_si128(), rk);
  __m128i h_rev = _mm_shuffle_epi8(h_blk, bswap);
  __m128i h1 = x64_ghash_shift1(h_rev);

  uint8_t ctr_init[16];
  memcpy(ctr_init, nonce, 12);
  store_be32(ctr_init + 12, 1u);
  __m128i ctr_base = _mm_loadu_si128((const __m128i *)ctr_init);
  __m128i j0_enc = x64_aes_encrypt_block(ctr_base, rk);

  __m128i h2 = h1, h3 = h1, h4 = h1;
  __m128i h1_x = _mm_xor_si128(h1, _mm_srli_si128(h1, 8));
  __m128i h2_x = h1_x, h3_x = h1_x, h4_x = h1_x;
  if (len >= 64) {
    __m128i h2_raw = x64_ghash_mul(h_rev, h1);
    h2 = x64_ghash_shift1(h2_raw);
    __m128i h3_raw = x64_ghash_mul(h2_raw, h1);
    h3 = x64_ghash_shift1(h3_raw);
    __m128i h4_raw = x64_ghash_mul(h3_raw, h1);
    h4 = x64_ghash_shift1(h4_raw);
    h2_x = _mm_xor_si128(h2, _mm_srli_si128(h2, 8));
    h3_x = _mm_xor_si128(h3, _mm_srli_si128(h3, 8));
    h4_x = _mm_xor_si128(h4, _mm_srli_si128(h4, 8));
  }

  __m128i acc = _mm_setzero_si128();
  uint32_t ctr = 2u;
  size_t off = 0;

  while (len - off >= 64) {
    __m128i b0 = _mm_insert_epi32(ctr_base, (int)bswap32(ctr), 3);
    __m128i b1 = _mm_insert_epi32(ctr_base, (int)bswap32(ctr + 1u), 3);
    __m128i b2 = _mm_insert_epi32(ctr_base, (int)bswap32(ctr + 2u), 3);
    __m128i b3 = _mm_insert_epi32(ctr_base, (int)bswap32(ctr + 3u), 3);
    ctr += 4u;

    __m128i k0 = rk[0];
    b0 = _mm_xor_si128(b0, k0);
    b1 = _mm_xor_si128(b1, k0);
    b2 = _mm_xor_si128(b2, k0);
    b3 = _mm_xor_si128(b3, k0);
    for (unsigned int r = 1; r <= 13; r++) {
      __m128i kr = rk[r];
      b0 = _mm_aesenc_si128(b0, kr);
      b1 = _mm_aesenc_si128(b1, kr);
      b2 = _mm_aesenc_si128(b2, kr);
      b3 = _mm_aesenc_si128(b3, kr);
    }
    __m128i k14 = rk[14];
    b0 = _mm_aesenclast_si128(b0, k14);
    b1 = _mm_aesenclast_si128(b1, k14);
    b2 = _mm_aesenclast_si128(b2, k14);
    b3 = _mm_aesenclast_si128(b3, k14);

    __m128i in0 = _mm_loadu_si128((const __m128i *)(in + off));
    __m128i in1 = _mm_loadu_si128((const __m128i *)(in + off + 16));
    __m128i in2 = _mm_loadu_si128((const __m128i *)(in + off + 32));
    __m128i in3 = _mm_loadu_si128((const __m128i *)(in + off + 48));

    __m128i out0 = _mm_xor_si128(in0, b0);
    __m128i out1 = _mm_xor_si128(in1, b1);
    __m128i out2 = _mm_xor_si128(in2, b2);
    __m128i out3 = _mm_xor_si128(in3, b3);

    _mm_storeu_si128((__m128i *)(out + off), out0);
    _mm_storeu_si128((__m128i *)(out + off + 16), out1);
    _mm_storeu_si128((__m128i *)(out + off + 32), out2);
    _mm_storeu_si128((__m128i *)(out + off + 48), out3);

    __m128i c0 = _mm_xor_si128(acc, _mm_shuffle_epi8(encrypt ? out0 : in0, bswap));
    __m128i c1 = _mm_shuffle_epi8(encrypt ? out1 : in1, bswap);
    __m128i c2 = _mm_shuffle_epi8(encrypt ? out2 : in2, bswap);
    __m128i c3 = _mm_shuffle_epi8(encrypt ? out3 : in3, bswap);

    __m128i c0_x = _mm_xor_si128(c0, _mm_srli_si128(c0, 8));
    __m128i c1_x = _mm_xor_si128(c1, _mm_srli_si128(c1, 8));
    __m128i c2_x = _mm_xor_si128(c2, _mm_srli_si128(c2, 8));
    __m128i c3_x = _mm_xor_si128(c3, _mm_srli_si128(c3, 8));

    __m128i lo = _mm_xor_si128(
        _mm_xor_si128(_mm_clmulepi64_si128(c0, h4, 0x00), _mm_clmulepi64_si128(c1, h3, 0x00)),
        _mm_xor_si128(_mm_clmulepi64_si128(c2, h2, 0x00), _mm_clmulepi64_si128(c3, h1, 0x00)));
    __m128i hi = _mm_xor_si128(
        _mm_xor_si128(_mm_clmulepi64_si128(c0, h4, 0x11), _mm_clmulepi64_si128(c1, h3, 0x11)),
        _mm_xor_si128(_mm_clmulepi64_si128(c2, h2, 0x11), _mm_clmulepi64_si128(c3, h1, 0x11)));
    __m128i mid = _mm_xor_si128(
        _mm_xor_si128(_mm_clmulepi64_si128(c0_x, h4_x, 0x00), _mm_clmulepi64_si128(c1_x, h3_x, 0x00)),
        _mm_xor_si128(_mm_clmulepi64_si128(c2_x, h2_x, 0x00), _mm_clmulepi64_si128(c3_x, h1_x, 0x00)));
    mid = _mm_xor_si128(_mm_xor_si128(mid, lo), hi);

    acc = x64_ghash_reduce(lo, mid, hi);
    off += 64;
  }

  while (len - off >= 16) {
    __m128i ks = x64_aes_encrypt_block(_mm_insert_epi32(ctr_base, (int)bswap32(ctr++), 3), rk);
    __m128i in0 = _mm_loadu_si128((const __m128i *)(in + off));
    __m128i out0 = _mm_xor_si128(in0, ks);
    _mm_storeu_si128((__m128i *)(out + off), out0);
    __m128i c0 = _mm_shuffle_epi8(encrypt ? out0 : in0, bswap);
    acc = x64_ghash_mul(_mm_xor_si128(acc, c0), h1);
    off += 16;
  }

  if (off < len) {
    size_t rem = len - off;
    __m128i ks_v = x64_aes_encrypt_block(_mm_insert_epi32(ctr_base, (int)bswap32(ctr++), 3), rk);
    uint8_t ks[16];
    _mm_storeu_si128((__m128i *)ks, ks_v);
    uint8_t ct_blk[16];
    memset(ct_blk, 0, sizeof(ct_blk));
    const uint8_t *src = in + off;
    uint8_t *dst = out + off;
    if (encrypt) {
      for (size_t j = 0; j < rem; j++) ct_blk[j] = src[j] ^ ks[j];
      memcpy(dst, ct_blk, rem);
    } else {
      memcpy(ct_blk, src, rem);
      for (size_t j = 0; j < rem; j++) dst[j] = ct_blk[j] ^ ks[j];
    }
    __m128i c0 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)ct_blk), bswap);
    acc = x64_ghash_mul(_mm_xor_si128(acc, c0), h1);
    odin_secure_zero(ks, sizeof(ks));
  }

  __m128i len_blk = _mm_set_epi64x(0, (long long)((uint64_t)len * 8ULL));
  acc = x64_ghash_mul(_mm_xor_si128(acc, len_blk), h1);
  __m128i tag_v = _mm_xor_si128(_mm_shuffle_epi8(acc, bswap), j0_enc);
  _mm_storeu_si128((__m128i *)tag_out, tag_v);

  odin_secure_zero(rk_bytes, sizeof(rk_bytes));
  odin_secure_zero(rk, sizeof(rk));
}

#endif /* ODIN_ARCH_X64 */

/* =========================================================================
 * Public AES-256-GCM Entry Points (with runtime CPU dispatch)
 * ========================================================================= */

ODIN_EXPORT int32_t odin_aes256_gcm_seal(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *plain,
    size_t len,
    uint8_t *out) {
  if (key == NULL || nonce == NULL || out == NULL ||
      (len > 0 && plain == NULL) || !odin_gcm_plain_len_valid(len)) {
    return -1;
  }
#if defined(ODIN_USE_APPLE_CRYPTOKIT)
  return odin_apple_aes256_gcm_seal(key, nonce, plain, len, out);
#else
  uint8_t tag[16];
#if defined(ODIN_ARCH_ARM64)
  if ((get_cpu_features() & ODIN_CPU_FEAT_HW_AES_GCM) != 0) {
    gcm_arm64_core(key, nonce, plain, len, out, tag, 1);
  } else {
    gcm_portable_core(key, nonce, plain, len, out, tag, 1);
  }
#elif defined(ODIN_ARCH_X64)
  if ((get_cpu_features() & ODIN_CPU_FEAT_HW_AES_GCM) != 0) {
    gcm_x64_core(key, nonce, plain, len, out, tag, 1);
  } else {
    gcm_portable_core(key, nonce, plain, len, out, tag, 1);
  }
#else
  gcm_portable_core(key, nonce, plain, len, out, tag, 1);
#endif
  memcpy(out + len, tag, 16);
  odin_secure_zero(tag, sizeof(tag));
  return 0;
#endif
}

ODIN_EXPORT int32_t odin_aes256_gcm_open(
    const uint8_t key[32],
    const uint8_t nonce[12],
    const uint8_t *ct_and_tag,
    size_t ct_len,
    uint8_t *plain_out) {
  if (key == NULL || nonce == NULL || ct_and_tag == NULL || ct_len < 16) {
    return -1;
  }
  size_t plain_len = ct_len - 16;
  if ((plain_len > 0 && plain_out == NULL) ||
      !odin_gcm_plain_len_valid(plain_len)) {
    return -1;
  }
#if defined(ODIN_USE_APPLE_CRYPTOKIT)
  return odin_apple_aes256_gcm_open(key, nonce, ct_and_tag, ct_len, plain_out);
#else
  uint8_t expected_tag[16];
  memcpy(expected_tag, ct_and_tag + plain_len, 16);
  uint8_t computed_tag[16];
#if defined(ODIN_ARCH_ARM64)
  if ((get_cpu_features() & ODIN_CPU_FEAT_HW_AES_GCM) != 0) {
    gcm_arm64_core(key, nonce, ct_and_tag, plain_len, plain_out, computed_tag, 0);
  } else {
    gcm_portable_core(key, nonce, ct_and_tag, plain_len, plain_out, computed_tag, 0);
  }
#elif defined(ODIN_ARCH_X64)
  if ((get_cpu_features() & ODIN_CPU_FEAT_HW_AES_GCM) != 0) {
    gcm_x64_core(key, nonce, ct_and_tag, plain_len, plain_out, computed_tag, 0);
  } else {
    gcm_portable_core(key, nonce, ct_and_tag, plain_len, plain_out, computed_tag, 0);
  }
#else
  gcm_portable_core(key, nonce, ct_and_tag, plain_len, plain_out, computed_tag, 0);
#endif
  int ok = odin_ct_equal(expected_tag, computed_tag, 16);
  odin_secure_zero(expected_tag, sizeof(expected_tag));
  odin_secure_zero(computed_tag, sizeof(computed_tag));
  if (!ok) {
    if (plain_len > 0) {
      odin_secure_zero(plain_out, plain_len);
    }
    return -2;
  }
  return 0;
#endif
}

/* =========================================================================
 * BLAKE2b (RFC 7693) + RFC 9106 Argon2id (version 0x13, type 2)
 * ========================================================================= */

static const uint64_t BLAKE2B_IV[8] = {
    0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL,
    0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
    0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL,
    0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL
};

static const uint8_t BLAKE2B_SIGMA[12][16] = {
    { 0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15},
    {14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3},
    {11,  8, 12,  0,  5,  2, 15, 13, 10, 14,  3,  6,  7,  1,  9,  4},
    { 7,  9,  3,  1, 13, 12, 11, 14,  2,  6,  5, 10,  4,  0, 15,  8},
    { 9,  0,  5,  7,  2,  4, 10, 15, 14,  1, 11, 12,  6,  8,  3, 13},
    { 2, 12,  6, 10,  0, 11,  8,  3,  4, 13,  7,  5, 15, 14,  1,  9},
    {12,  5,  1, 15, 14, 13,  4, 10,  0,  7,  6,  3,  9,  2,  8, 11},
    {13, 11,  7, 14, 12,  1,  3,  9,  5,  0, 15,  4,  8,  6,  2, 10},
    { 6, 15, 14,  9, 11,  3,  0,  8, 12,  2, 13,  7,  1,  4, 10,  5},
    {10,  2,  8,  4,  7,  6,  1,  5, 15, 11,  9, 14,  3, 12, 13,  0},
    { 0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15},
    {14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3}
};

typedef struct {
  uint64_t h[8];
  uint64_t t[2];
  uint8_t buf[128];
  size_t buflen;
  size_t outlen;
} blake2b_ctx;

static void blake2b_compress(blake2b_ctx *S, const uint8_t block[128], int is_last) {
  uint64_t m[16];
  uint64_t v[16];
  for (unsigned int i = 0; i < 16; i++) {
    m[i] = load_le64(block + 8u * i);
  }
  for (unsigned int i = 0; i < 8; i++) {
    v[i] = S->h[i];
    v[i + 8] = BLAKE2B_IV[i];
  }
  v[12] ^= S->t[0];
  v[13] ^= S->t[1];
  if (is_last) {
    v[14] = ~v[14];
  }

#define B2_G(r, i, a, b, c, d) do {                                   \
  a = a + b + m[BLAKE2B_SIGMA[r][2 * (i) + 0]];                       \
  d = rotr64(d ^ a, 32);                                              \
  c = c + d;                                                          \
  b = rotr64(b ^ c, 24);                                              \
  a = a + b + m[BLAKE2B_SIGMA[r][2 * (i) + 1]];                       \
  d = rotr64(d ^ a, 16);                                              \
  c = c + d;                                                          \
  b = rotr64(b ^ c, 63);                                              \
} while (0)

  for (unsigned int r = 0; r < 12; r++) {
    B2_G(r, 0, v[0], v[4], v[8],  v[12]);
    B2_G(r, 1, v[1], v[5], v[9],  v[13]);
    B2_G(r, 2, v[2], v[6], v[10], v[14]);
    B2_G(r, 3, v[3], v[7], v[11], v[15]);
    B2_G(r, 4, v[0], v[5], v[10], v[15]);
    B2_G(r, 5, v[1], v[6], v[11], v[12]);
    B2_G(r, 6, v[2], v[7], v[8],  v[13]);
    B2_G(r, 7, v[3], v[4], v[9],  v[14]);
  }
#undef B2_G

  for (unsigned int i = 0; i < 8; i++) {
    S->h[i] ^= v[i] ^ v[i + 8];
  }
}

static void blake2b_init(blake2b_ctx *S, size_t outlen) {
  memset(S, 0, sizeof(*S));
  for (unsigned int i = 0; i < 8; i++) {
    S->h[i] = BLAKE2B_IV[i];
  }
  S->h[0] ^= 0x01010000ULL ^ (uint64_t)outlen;
  S->outlen = outlen;
}

static void blake2b_update(blake2b_ctx *S, const uint8_t *in, size_t inlen) {
  if (inlen == 0) return;
  size_t fill = 128 - S->buflen;
  if (inlen > fill) {
    memcpy(S->buf + S->buflen, in, fill);
    S->t[0] += 128;
    if (S->t[0] < 128) S->t[1]++;
    blake2b_compress(S, S->buf, 0);
    S->buflen = 0;
    in += fill;
    inlen -= fill;
    while (inlen > 128) {
      S->t[0] += 128;
      if (S->t[0] < 128) S->t[1]++;
      blake2b_compress(S, in, 0);
      in += 128;
      inlen -= 128;
    }
  }
  memcpy(S->buf + S->buflen, in, inlen);
  S->buflen += inlen;
}

static void blake2b_update_le32(blake2b_ctx *S, uint32_t v) {
  uint8_t tmp[4];
  store_le32(tmp, v);
  blake2b_update(S, tmp, 4);
}

static void blake2b_final(blake2b_ctx *S, uint8_t *out) {
  S->t[0] += (uint64_t)S->buflen;
  if (S->t[0] < (uint64_t)S->buflen) S->t[1]++;
  if (S->buflen < 128) {
    memset(S->buf + S->buflen, 0, 128 - S->buflen);
  }
  blake2b_compress(S, S->buf, 1);
  uint8_t full[64];
  for (unsigned int i = 0; i < 8; i++) {
    store_le64(full + 8u * i, S->h[i]);
  }
  memcpy(out, full, S->outlen);
  odin_secure_zero(full, sizeof(full));
}

/* Variable-length hash H'(in, outlen) per RFC 9106 Section 3.3. */
static void blake2b_long(uint8_t *out, size_t outlen, const uint8_t *in, size_t inlen) {
  uint8_t outlen_le[4];
  store_le32(outlen_le, (uint32_t)outlen);
  blake2b_ctx ctx;
  if (outlen <= 64) {
    blake2b_init(&ctx, outlen);
    blake2b_update(&ctx, outlen_le, 4);
    blake2b_update(&ctx, in, inlen);
    blake2b_final(&ctx, out);
  } else {
    uint8_t v_buf[64];
    blake2b_init(&ctx, 64);
    blake2b_update(&ctx, outlen_le, 4);
    blake2b_update(&ctx, in, inlen);
    blake2b_final(&ctx, v_buf);
    memcpy(out, v_buf, 32);
    out += 32;
    size_t toproduce = outlen - 32;
    while (toproduce > 64) {
      blake2b_init(&ctx, 64);
      blake2b_update(&ctx, v_buf, 64);
      blake2b_final(&ctx, v_buf);
      memcpy(out, v_buf, 32);
      out += 32;
      toproduce -= 32;
    }
    blake2b_init(&ctx, toproduce);
    blake2b_update(&ctx, v_buf, 64);
    blake2b_final(&ctx, out);
    odin_secure_zero(v_buf, sizeof(v_buf));
  }
  odin_secure_zero(&ctx, sizeof(ctx));
}

typedef struct {
  uint64_t v[128];
} argon2_block;

static inline uint64_t fblamka(uint64_t x, uint64_t y) {
  const uint64_t m = 0xFFFFFFFFULL;
  return x + y + 2ULL * (x & m) * (y & m);
}

#define ARGON2_GB(a, b, c, d) do { \
  a = fblamka(a, b);               \
  d = rotr64(d ^ a, 32);           \
  c = fblamka(c, d);               \
  b = rotr64(b ^ c, 24);           \
  a = fblamka(a, b);               \
  d = rotr64(d ^ a, 16);           \
  c = fblamka(c, d);               \
  b = rotr64(b ^ c, 63);           \
} while (0)

#define ARGON2_P(v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15) do { \
  ARGON2_GB(v0, v4, v8,  v12); \
  ARGON2_GB(v1, v5, v9,  v13); \
  ARGON2_GB(v2, v6, v10, v14); \
  ARGON2_GB(v3, v7, v11, v15); \
  ARGON2_GB(v0, v5, v10, v15); \
  ARGON2_GB(v1, v6, v11, v12); \
  ARGON2_GB(v2, v7, v8,  v13); \
  ARGON2_GB(v3, v4, v9,  v14); \
} while (0)

static void argon2_fill_block(
    const argon2_block *prev,
    const argon2_block *ref,
    argon2_block *next,
    int with_xor) {
  argon2_block r_blk, z_blk;
  for (unsigned int i = 0; i < 128; i++) {
    uint64_t x = prev->v[i] ^ ref->v[i];
    r_blk.v[i] = x;
    z_blk.v[i] = x;
  }

  /* Apply P row-wise on 8 rows of 16 uint64s. */
  for (unsigned int i = 0; i < 8; i++) {
    uint64_t *row = z_blk.v + 16u * i;
    ARGON2_P(row[0],  row[1],  row[2],  row[3],
             row[4],  row[5],  row[6],  row[7],
             row[8],  row[9],  row[10], row[11],
             row[12], row[13], row[14], row[15]);
  }

  /* Apply P column-wise on 8 columns of 8 pairs of uint64s. */
  for (unsigned int i = 0; i < 8; i++) {
    uint64_t *col = z_blk.v + 2u * i;
    ARGON2_P(col[0],   col[1],   col[16],  col[17],
             col[32],  col[33],  col[48],  col[49],
             col[64],  col[65],  col[80],  col[81],
             col[96],  col[97],  col[112], col[113]);
  }

  if (with_xor) {
    for (unsigned int i = 0; i < 128; i++) {
      next->v[i] ^= r_blk.v[i] ^ z_blk.v[i];
    }
  } else {
    for (unsigned int i = 0; i < 128; i++) {
      next->v[i] = r_blk.v[i] ^ z_blk.v[i];
    }
  }
}

static void argon2_next_addresses(
    argon2_block *addr_blk,
    argon2_block *input_blk,
    const argon2_block *zero_blk) {
  argon2_block tmp;
  input_blk->v[6]++;
  argon2_fill_block(zero_blk, input_blk, &tmp, 0);
  argon2_fill_block(zero_blk, &tmp, addr_blk, 0);
}

static uint32_t argon2_index_alpha(
    uint32_t pass,
    uint32_t slice,
    uint32_t index,
    uint32_t lane_length,
    uint32_t segment_length,
    uint32_t pseudo_rand,
    int same_lane) {
  uint32_t ref_area_size;
  if (pass == 0) {
    if (slice == 0) {
      ref_area_size = index - 1u;
    } else if (same_lane) {
      ref_area_size = slice * segment_length + index - 1u;
    } else {
      ref_area_size = slice * segment_length - (index == 0 ? 1u : 0u);
    }
  } else {
    if (same_lane) {
      ref_area_size = lane_length - segment_length + index - 1u;
    } else {
      ref_area_size = lane_length - segment_length - (index == 0 ? 1u : 0u);
    }
  }

  uint64_t rel_pos = (uint64_t)pseudo_rand;
  rel_pos = (rel_pos * rel_pos) >> 32;
  rel_pos = (uint64_t)ref_area_size - 1ULL - (((uint64_t)ref_area_size * rel_pos) >> 32);

  uint32_t start_pos = 0;
  if (pass != 0) {
    start_pos = (slice == 3u) ? 0u : (slice + 1u) * segment_length;
  }
  return (uint32_t)(((uint64_t)start_pos + rel_pos) % (uint64_t)lane_length);
}

static void argon2_load_block_le(argon2_block *dst, const uint8_t src[1024]) {
  for (unsigned int i = 0; i < 128; i++) {
    dst->v[i] = load_le64(src + 8u * i);
  }
}

static void argon2_store_block_le(uint8_t dst[1024], const argon2_block *src) {
  for (unsigned int i = 0; i < 128; i++) {
    store_le64(dst + 8u * i, src->v[i]);
  }
}

ODIN_EXPORT int32_t odin_argon2id(
    const uint8_t *pwd,
    size_t pwd_len,
    const uint8_t *salt,
    size_t salt_len,
    uint32_t t_cost,
    uint32_t m_cost_kib,
    uint32_t parallelism,
    uint8_t *out,
    size_t out_len) {
  if (out == NULL || out_len < 4 || (uint64_t)out_len > 0xFFFFFFFFULL) return -1;
  if ((uint64_t)pwd_len > 0xFFFFFFFFULL || (uint64_t)salt_len > 0xFFFFFFFFULL) return -1;
  if (pwd_len > 0 && pwd == NULL) return -1;
  if (salt_len > 0 && salt == NULL) return -1;
  if (t_cost < 1 || parallelism < 1 || parallelism > 0xFFFFFFu) return -1;
  if (m_cost_kib < 8u * parallelism) return -1;

  const uint32_t sync_points = 4u;
  uint32_t segment_length = m_cost_kib / (sync_points * parallelism);
  if (segment_length < 2u) segment_length = 2u;
  uint32_t lane_length = segment_length * sync_points;
  uint64_t memory_blocks_64 = (uint64_t)lane_length * (uint64_t)parallelism;
  if (memory_blocks_64 > (uint64_t)(SIZE_MAX / sizeof(argon2_block))) {
    return -2;
  }
  size_t memory_blocks = (size_t)memory_blocks_64;

  argon2_block *memory = (argon2_block *)malloc(memory_blocks * sizeof(argon2_block));
  if (memory == NULL) {
    return -3;
  }

  /* Compute H_0 = BLAKE2b-512(...). */
  uint8_t h0[72]; /* 64-byte H_0 + 4-byte block index + 4-byte lane index. */
  blake2b_ctx ctx;
  blake2b_init(&ctx, 64);
  blake2b_update_le32(&ctx, parallelism);
  blake2b_update_le32(&ctx, (uint32_t)out_len);
  blake2b_update_le32(&ctx, m_cost_kib);
  blake2b_update_le32(&ctx, t_cost);
  blake2b_update_le32(&ctx, 0x13u); /* Argon2 version 1.3 */
  blake2b_update_le32(&ctx, 2u);    /* Argon2id */
  blake2b_update_le32(&ctx, (uint32_t)pwd_len);
  if (pwd_len > 0) blake2b_update(&ctx, pwd, pwd_len);
  blake2b_update_le32(&ctx, (uint32_t)salt_len);
  if (salt_len > 0) blake2b_update(&ctx, salt, salt_len);
  blake2b_update_le32(&ctx, 0u); /* secret len = 0 */
  blake2b_update_le32(&ctx, 0u); /* ad len = 0 */
  blake2b_final(&ctx, h0);
  odin_secure_zero(&ctx, sizeof(ctx));

  /* Initialize B[lane][0] and B[lane][1] for every lane. */
  uint8_t block_bytes[1024];
  for (uint32_t lane = 0; lane < parallelism; lane++) {
    store_le32(h0 + 68, lane);

    store_le32(h0 + 64, 0u);
    blake2b_long(block_bytes, 1024, h0, 72);
    argon2_load_block_le(&memory[(size_t)lane * lane_length + 0], block_bytes);

    store_le32(h0 + 64, 1u);
    blake2b_long(block_bytes, 1024, h0, 72);
    argon2_load_block_le(&memory[(size_t)lane * lane_length + 1], block_bytes);
  }

  argon2_block zero_blk;
  memset(&zero_blk, 0, sizeof(zero_blk));
  argon2_block addr_blk, input_blk;

  for (uint32_t pass = 0; pass < t_cost; pass++) {
    for (uint32_t slice = 0; slice < sync_points; slice++) {
      int data_independent = (pass == 0 && slice < 2u);
      for (uint32_t lane = 0; lane < parallelism; lane++) {
        uint32_t starting_index = (pass == 0 && slice == 0) ? 2u : 0u;
        if (data_independent) {
          memset(&input_blk, 0, sizeof(input_blk));
          input_blk.v[0] = (uint64_t)pass;
          input_blk.v[1] = (uint64_t)lane;
          input_blk.v[2] = (uint64_t)slice;
          input_blk.v[3] = (uint64_t)memory_blocks;
          input_blk.v[4] = (uint64_t)t_cost;
          input_blk.v[5] = 2ULL; /* Argon2id */
          if (starting_index == 2u) {
            argon2_next_addresses(&addr_blk, &input_blk, &zero_blk);
          }
        }

        size_t lane_base = (size_t)lane * lane_length;
        uint32_t curr_offset = slice * segment_length + starting_index;
        uint32_t prev_offset = (curr_offset == 0) ? (lane_length - 1u) : (curr_offset - 1u);

        for (uint32_t idx = starting_index; idx < segment_length; idx++) {
          uint64_t pseudo_rand;
          if (data_independent) {
            if ((idx & 127u) == 0u) {
              argon2_next_addresses(&addr_blk, &input_blk, &zero_blk);
            }
            pseudo_rand = addr_blk.v[idx & 127u];
          } else {
            pseudo_rand = memory[lane_base + prev_offset].v[0];
          }

          uint32_t j1 = (uint32_t)pseudo_rand;
          uint32_t j2 = (uint32_t)(pseudo_rand >> 32);
          uint32_t ref_lane = (pass == 0 && slice == 0) ? lane : (j2 % parallelism);
          uint32_t ref_index = argon2_index_alpha(
              pass, slice, idx, lane_length, segment_length, j1, ref_lane == lane);

          const argon2_block *prev_ptr = &memory[lane_base + prev_offset];
          const argon2_block *ref_ptr = &memory[(size_t)ref_lane * lane_length + ref_index];
          argon2_block *curr_ptr = &memory[lane_base + curr_offset];

          argon2_fill_block(prev_ptr, ref_ptr, curr_ptr, pass > 0);

          prev_offset = curr_offset;
          curr_offset++;
        }
      }
    }
  }

  /* Final block C = XOR of last block in each lane. */
  argon2_block final_blk = memory[lane_length - 1u];
  for (uint32_t lane = 1; lane < parallelism; lane++) {
    const argon2_block *last = &memory[(size_t)lane * lane_length + (lane_length - 1u)];
    for (unsigned int i = 0; i < 128; i++) {
      final_blk.v[i] ^= last->v[i];
    }
  }
  argon2_store_block_le(block_bytes, &final_blk);
  blake2b_long(out, out_len, block_bytes, 1024);

  /* Wipe ALL sensitive working memory before freeing. */
  odin_secure_zero(memory, memory_blocks * sizeof(argon2_block));
  free(memory);
  odin_secure_zero(h0, sizeof(h0));
  odin_secure_zero(block_bytes, sizeof(block_bytes));
  odin_secure_zero(&final_blk, sizeof(final_blk));
  odin_secure_zero(&addr_blk, sizeof(addr_blk));
  odin_secure_zero(&input_blk, sizeof(input_blk));
  return 0;
}

/* =========================================================================
 * IEEE 802.3 CRC-32 (ARMv8 HW __crc32d + Portable Slice-by-8)
 * ========================================================================= */

static uint32_t g_crc32_tables[8][256];

#if defined(_MSC_VER)
static volatile LONG g_crc32_init_state = 0;
#else
static _Atomic uint32_t g_crc32_init_state = 0;
#endif

static void crc32_init_tables_once(void) {
#if defined(_MSC_VER)
  if (InterlockedCompareExchange(&g_crc32_init_state, 0, 0) == 2) return;
  while (InterlockedCompareExchange(&g_crc32_init_state, 1, 0) != 0) {
    if (InterlockedCompareExchange(&g_crc32_init_state, 0, 0) == 2) return;
  }
#else
  if (atomic_load_explicit(&g_crc32_init_state, memory_order_acquire) == 2u) return;
  uint32_t expected = 0u;
  if (!atomic_compare_exchange_strong_explicit(
          &g_crc32_init_state, &expected, 1u,
          memory_order_acq_rel, memory_order_acquire)) {
    while (atomic_load_explicit(&g_crc32_init_state, memory_order_acquire) != 2u) {
      /* Spin briefly while another thread finishes the ~2 us table init. */
    }
    return;
  }
#endif
  for (uint32_t i = 0; i < 256u; i++) {
    uint32_t c = i;
    for (unsigned int k = 0; k < 8; k++) {
      c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
    }
    g_crc32_tables[0][i] = c;
  }
  for (unsigned int t = 1; t < 8; t++) {
    for (uint32_t i = 0; i < 256u; i++) {
      uint32_t prev = g_crc32_tables[t - 1][i];
      g_crc32_tables[t][i] = g_crc32_tables[0][prev & 0xFFu] ^ (prev >> 8);
    }
  }
#if defined(_MSC_VER)
  InterlockedExchange(&g_crc32_init_state, 2);
#else
  atomic_store_explicit(&g_crc32_init_state, 2u, memory_order_release);
#endif
}

ODIN_EXPORT uint32_t odin_crc32_portable(
    uint32_t crc,
    const uint8_t *buf,
    size_t len) {
  if (buf == NULL || len == 0) return crc;
  crc32_init_tables_once();

  uint32_t c = crc ^ 0xFFFFFFFFu;
  const uint8_t *p = buf;

  while (len >= 8) {
    uint32_t lo = load_le32(p) ^ c;
    uint32_t hi = load_le32(p + 4);
    c = g_crc32_tables[7][lo & 0xFFu] ^
        g_crc32_tables[6][(lo >> 8) & 0xFFu] ^
        g_crc32_tables[5][(lo >> 16) & 0xFFu] ^
        g_crc32_tables[4][(lo >> 24) & 0xFFu] ^
        g_crc32_tables[3][hi & 0xFFu] ^
        g_crc32_tables[2][(hi >> 8) & 0xFFu] ^
        g_crc32_tables[1][(hi >> 16) & 0xFFu] ^
        g_crc32_tables[0][(hi >> 24) & 0xFFu];
    p += 8;
    len -= 8;
  }
  while (len--) {
    c = g_crc32_tables[0][(c ^ *p++) & 0xFFu] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFFu;
}

#if defined(ODIN_ARCH_ARM64)

ODIN_TARGET_ARM64_CRC
static uint32_t crc32_arm64_hw(uint32_t crc, const uint8_t *buf, size_t len) {
  uint32_t c = crc ^ 0xFFFFFFFFu;
  const uint8_t *p = buf;

  while (len >= 32) {
    uint64_t v0, v1, v2, v3;
    memcpy(&v0, p, 8);
    memcpy(&v1, p + 8, 8);
    memcpy(&v2, p + 16, 8);
    memcpy(&v3, p + 24, 8);
    c = __crc32d(c, v0);
    c = __crc32d(c, v1);
    c = __crc32d(c, v2);
    c = __crc32d(c, v3);
    p += 32;
    len -= 32;
  }
  while (len >= 8) {
    uint64_t v;
    memcpy(&v, p, 8);
    c = __crc32d(c, v);
    p += 8;
    len -= 8;
  }
  if (len >= 4) {
    uint32_t v;
    memcpy(&v, p, 4);
    c = __crc32w(c, v);
    p += 4;
    len -= 4;
  }
  if (len >= 2) {
    uint16_t v;
    memcpy(&v, p, 2);
    c = __crc32h(c, v);
    p += 2;
    len -= 2;
  }
  if (len == 1) {
    c = __crc32b(c, *p);
  }
  return c ^ 0xFFFFFFFFu;
}

#endif /* ODIN_ARCH_ARM64 */

ODIN_EXPORT uint32_t odin_crc32(uint32_t crc, const uint8_t *buf, size_t len) {
  if (buf == NULL || len == 0) return crc;
#if defined(ODIN_ARCH_ARM64)
  if ((get_cpu_features() & ODIN_CPU_FEAT_HW_CRC32) != 0) {
    return crc32_arm64_hw(crc, buf, len);
  }
#endif
  return odin_crc32_portable(crc, buf, len);
}
