#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

/**
 * Derive the mainnet `zkas:` shielded (Orchard) receiving address from a
 * 32-byte wallet seed.
 *
 * Returns a NUL-terminated C string (free with [`zkas_string_free`]), or
 * `null` if `seed` is null, `seed_len != 32`, or the seed is not a valid
 * Orchard spending key.
 *
 * # Safety
 * `seed` must point to at least `seed_len` readable bytes.
 */
char *zkas_address_from_seed(const uint8_t *seed, uintptr_t seed_len);

/**
 * Free a string previously returned by this library. Passing `null` is a
 * no-op.
 *
 * # Safety
 * `p` must be either null or a pointer this library returned and that has not
 * already been freed.
 */
void zkas_string_free(char *p);

/**
 * Derive the mainnet `zkas:` address from the wallet's BIP39 root seed
 * (Derivation A). This is the entry point the Blockle wallet uses — it passes
 * its existing root seed and never has to manage a separate ZKas seed.
 *
 * Returns a NUL-terminated C string (free with [`zkas_string_free`]), or
 * `null` on null/empty input.
 *
 * # Safety
 * `root` must point to at least `root_len` readable bytes.
 */
char *zkas_address_from_root_seed(const uint8_t *root, uintptr_t root_len);

/**
 * Derive the mainnet `kaspa:` (KAS) address from the wallet's BIP39 root seed.
 * Kaspa is transparent (no Halo 2); this is standard BIP32 secp256k1.
 *
 * Returns a NUL-terminated C string (free with [`zkas_string_free`]), or
 * `null` on null/empty input.
 *
 * # Safety
 * `root` must point to at least `root_len` readable bytes.
 */
char *zkas_kaspa_address_from_root_seed(const uint8_t *root, uintptr_t root_len);
