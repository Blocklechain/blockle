#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

/**
 * A stateful shielded scanner: a seed-derived `WalletDb` that ingests blocks
 * (segments then pages, in order) and reports the confirmed balance in sompi.
 */
typedef struct Scanner Scanner;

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

/**
 * Create a scanner for a 32-byte seed. Returns an opaque handle (free with
 * `zkas_scanner_free`), or null on a bad seed.
 *
 * # Safety
 * `seed` must point to `seed_len` (==32) readable bytes.
 */
struct Scanner *zkas_scanner_new(const uint8_t *seed, uintptr_t seed_len);

/**
 * Create a scanner for the wallet whose ZKas address derives from `root` (the
 * BIP39 root seed) — the scanner's viewing key matches that address. This is
 * what the mobile wallet uses: it holds the root, never the derived Orchard
 * seed. Returns an opaque handle (free with `zkas_scanner_free`), or null.
 *
 * # Safety
 * `root` must point to `root_len` readable bytes.
 */
struct Scanner *zkas_scanner_new_from_root(const uint8_t *root, uintptr_t root_len);

/**
 * Ingest a hash-checked segment. Returns 0 on success, -1 on a null handle, or
 * -2 on a decode error.
 *
 * # Safety
 * `handle` must be a live scanner; `bytes` must point to `len` readable bytes.
 */
int32_t zkas_scanner_ingest_segment(struct Scanner *handle,
                                    const uint8_t *bytes,
                                    uintptr_t len,
                                    uint64_t index);

/**
 * Ingest a recent gateway page (skips blocks inside the reorg margin). Returns
 * 0 / -1 / -2 as above.
 *
 * # Safety
 * `handle` must be a live scanner; `bytes` must point to `len` readable bytes.
 */
int32_t zkas_scanner_ingest_page(struct Scanner *handle, const uint8_t *bytes, uintptr_t len);

/**
 * Confirmed balance in sompi (1 ZKAS = 100_000_000 sompi). 0 on a null handle.
 *
 * # Safety
 * `handle` must be a live scanner (or null).
 */
uint64_t zkas_scanner_balance(const struct Scanner *handle);

/**
 * Free a scanner. Passing null is a no-op.
 *
 * # Safety
 * `handle` must be a scanner from `zkas_scanner_new` not already freed, or null.
 */
void zkas_scanner_free(struct Scanner *handle);

/**
 * Restore a scanner for `root` from a checkpoint blob previously produced by
 * [`zkas_scanner_checkpoint`]. Returns an opaque handle (free with
 * `zkas_scanner_free`), or null if the root is invalid or the blob is malformed
 * / an incompatible format version — in which case the caller MUST do a full
 * rescan via `zkas_scanner_new_from_root` (never trust a partial result).
 *
 * # Safety
 * `root` must point to `root_len` readable bytes; `cp` to `cp_len` readable bytes.
 */
struct Scanner *zkas_scanner_new_from_root_checkpoint(const uint8_t *root,
                                                      uintptr_t root_len,
                                                      const uint8_t *cp,
                                                      uintptr_t cp_len);

/**
 * Serialize the scanner's full state to a self-contained checkpoint blob.
 * Writes the blob length to `*out_len` and returns a heap buffer the caller MUST
 * release with [`zkas_bytes_free`] (passing the same length back). Returns null
 * on a null handle/out_len.
 *
 * # Safety
 * `handle` must be a live scanner (or null); `out_len` must be writable.
 */
uint8_t *zkas_scanner_checkpoint(const struct Scanner *handle, uintptr_t *out_len);

/**
 * Serialize the scanner's recorded shielded history (see [`Scanner::history_blob`])
 * to a heap buffer: writes the length to `*out_len` and returns bytes the caller
 * MUST release with [`zkas_bytes_free`] (same length). Null handle/out_len → null.
 * A zero-length result (4-byte count == 0) is normal (no history this session).
 *
 * # Safety
 * `handle` must be a live scanner (or null); `out_len` must be writable.
 */
uint8_t *zkas_scanner_history(const struct Scanner *handle, uintptr_t *out_len);

/**
 * Free a buffer returned by [`zkas_scanner_checkpoint`] or [`zkas_scanner_history`].
 * `len` MUST be the value that call wrote to `*out_len`. Passing null is a no-op.
 *
 * # Safety
 * `p` must be null, or a pointer `zkas_scanner_checkpoint` returned with this
 * exact `len`, not already freed.
 */
void zkas_bytes_free(uint8_t *p, uintptr_t len);

/**
 * The note-commitment tree size (leaf count) folded in so far. Match this against
 * the manifest segment's `to.size` to verify a resumed checkpoint is positioned
 * where the caller expects. 0 on a null handle.
 *
 * # Safety
 * `handle` must be a live scanner (or null).
 */
uint64_t zkas_scanner_tree_size(const struct Scanner *handle);

/**
 * Write the rightmost appended leaf (32 bytes) to `out` — match against the
 * manifest segment's `to.leaf` to verify a resumed checkpoint against the chain's
 * signed frontier (address-independent). Returns 0 on success, -1 on a null
 * handle/out, -2 if the tree is empty (nothing appended yet).
 *
 * # Safety
 * `handle` must be a live scanner (or null); `out` must point to 32 writable bytes.
 */
int32_t zkas_scanner_frontier_leaf(const struct Scanner *handle, uint8_t *out);

/**
 * Derive the wallet's 96-byte full viewing key from the BIP39 `root`, writing it
 * to `out` (must be 96 writable bytes). Returns 0 on success, -1 on null/short
 * input or a bad root. This is the only place the root is needed for background
 * sync; after this the wallet can scan from the FVK alone.
 *
 * # Safety
 * `root` must point to `root_len` readable bytes; `out` to 96 writable bytes.
 */
int32_t zkas_fvk_from_root(const uint8_t *root, uintptr_t root_len, uint8_t *out);

/**
 * Create a WATCH-ONLY scanner from a 96-byte full viewing key (see
 * [`zkas_fvk_from_root`]). Returns an opaque handle (free with
 * `zkas_scanner_free`), or null on null/short input or an invalid FVK.
 *
 * # Safety
 * `fvk` must point to `fvk_len` (==96) readable bytes.
 */
struct Scanner *zkas_scanner_new_from_fvk(const uint8_t *fvk, uintptr_t fvk_len);

/**
 * Resume a WATCH-ONLY scan from a 96-byte full viewing key + a checkpoint blob
 * (the FVK form of [`zkas_scanner_new_from_root_checkpoint`]). Returns a handle,
 * or null on bad input / an incompatible blob (caller → full watch-only rescan).
 *
 * # Safety
 * `fvk` must point to `fvk_len` (==96) readable bytes; `cp` to `cp_len` readable bytes.
 */
struct Scanner *zkas_scanner_new_from_fvk_checkpoint(const uint8_t *fvk,
                                                     uintptr_t fvk_len,
                                                     const uint8_t *cp,
                                                     uintptr_t cp_len);

/**
 * Build a scanner that STARTS at a wallet "birthday" frontier taken from the
 * signed chain manifest, so the device never downloads, trial-decrypts, or hashes
 * any history before it — the single biggest sync cost on a long chain. A
 * `size == 0` frontier is a full genesis scan (same as `zkas_scanner_new_from_root`).
 * Returns a handle (free with `zkas_scanner_free`), or null on bad input or an
 * inconsistent frontier — in which case the caller MUST do a full genesis scan
 * (never trust a wrong balance).
 *
 * # Safety
 * `root` points to `root_len` readable bytes; the frontier parts are as described
 * on [`frontier_from_raw`].
 */
struct Scanner *zkas_scanner_new_from_root_frontier(const uint8_t *root,
                                                    uintptr_t root_len,
                                                    uint64_t size,
                                                    const uint8_t *leaf,
                                                    const uint8_t *ommers,
                                                    uintptr_t ommers_count);

/**
 * Watch-only birthday start (FVK path, 96-byte key) — the background-sync form of
 * [`zkas_scanner_new_from_root_frontier`].
 *
 * # Safety
 * `fvk` points to `fvk_len` (==96) readable bytes; the frontier parts are as
 * described on [`frontier_from_raw`].
 */
struct Scanner *zkas_scanner_new_from_fvk_frontier(const uint8_t *fvk,
                                                   uintptr_t fvk_len,
                                                   uint64_t size,
                                                   const uint8_t *leaf,
                                                   const uint8_t *ommers,
                                                   uintptr_t ommers_count);

/**
 * Extract the LAST block's `(daa_score, timestamp_ms)` from a hash-checked
 * segment, writing them to `*out_daa` / `*out_ts_ms`. Returns 0 on success or
 * -1 on null/short input or a decode failure. The Dart layer reads two anchors
 * (segment 0 and the tip segment) to build an exact daa↔time line for mapping a
 * "funded since" date to a birthday start segment.
 *
 * # Safety
 * `bytes` must point to `len` readable bytes; `out_daa` and `out_ts_ms` must be
 * writable.
 */
int32_t zkas_segment_time_anchor(const uint8_t *bytes,
                                 uintptr_t len,
                                 uint64_t index,
                                 uint64_t *out_daa,
                                 uint64_t *out_ts_ms);
