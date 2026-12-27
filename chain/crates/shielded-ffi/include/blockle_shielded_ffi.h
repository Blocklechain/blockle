/* blockle_shielded_ffi.h — C ABI for the mobile shielded-BLOCK engine.
 *
 * Hand-written to match chain/crates/shielded-ffi/src/lib.rs exactly. Every
 * entry point takes null-terminated UTF-8 C strings (hex, except the plain u64
 * `value`) and RETURNS a heap `char*` holding a small flat JSON object the
 * caller MUST free with blockle_shielded_free(). Output JSON is either
 * {"ok":true,...} or {"ok":false,"error":"..."}.
 *
 * There is deliberately NO network or storage here: the Dart layer supplies the
 * note leaves (from the /shielded/sync feed) and persists the `dk` secret.
 */
#ifndef BLOCKLE_SHIELDED_FFI_H
#define BLOCKLE_SHIELDED_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Free a char* returned by any function here. NULL is a no-op. */
void blockle_shielded_free(char *ptr);

/* Fresh keypair -> {"ok":true,"address":"zblockpk…","ek":hex,"dk":hex}.
 * The caller MUST persist `dk` encrypted (spend-critical secret). */
char *blockle_shielded_keygen(void);

/* Deterministically derive the shielded keypair from the wallet root seed
 * (root_hex). Same shape as keygen; the mnemonic always reproduces the same
 * address + dk, so shielded funds are recoverable from the seed phrase alone. */
char *blockle_shielded_keygen_from_root(const char *root_hex);

/* Encode an encapsulation key (ek_hex) as a zblockpk… address. */
char *blockle_shielded_address(const char *ek_hex);

/* Encrypt a note of `value` base units to a recipient address ->
 * {"ok":true,"memo":hex,"commitment":hex,"nullifier":hex,"blinding":hex,"value":N}.
 * `memo` is what goes on-chain; the rest is the note the RECIPIENT derives. */
char *blockle_shielded_encrypt_note(const char *address, uint64_t value);

/* Trial-decrypt one on-chain memo with this wallet's dk_hex, given the note
 * commitment_hex -> {"ok":true,"found":true,…note…} or {"ok":true,"found":false}. */
char *blockle_shielded_try_decrypt(const char *dk_hex,
                                   const char *memo_hex,
                                   const char *commitment_hex);

/* Build a STARK spend proof for a note. leaves_hex is the concatenated 32-byte
 * commitments of the current note tree (64 hex chars each); sighash_hex binds
 * the proof to the transaction ->
 * {"ok":true,"anchor":hex,"nullifier":hex,"value":N,"proof":hex}. */
char *blockle_shielded_prove_spend(const char *nullifier_hex,
                                   const char *blinding_hex,
                                   const char *commitment_hex,
                                   uint64_t value,
                                   const char *leaves_hex,
                                   const char *sighash_hex);

/* Assemble a complete hidden-amount shielded transfer, ready to submit. Spends
 * the note (nullifier/blinding/commitment/value) into a pay_value payment to
 * `recipient` (zblockpk…) + change to the sender, paying public `fee`.
 * leaves_hex is the current note tree (concatenated 32-byte commitments) ->
 * {"ok":true,"txHex":hex,"txid":hex,"payCommitment":hex,"change":{…note…}}.
 * Submit txHex verbatim via submitrawtransaction. Proving is CPU-heavy. */
char *blockle_shielded_build_transfer(const char *nullifier_hex,
                                      const char *blinding_hex,
                                      const char *commitment_hex,
                                      uint64_t value,
                                      const char *recipient,
                                      uint64_t pay_value,
                                      uint64_t fee,
                                      const char *leaves_hex,
                                      const char *dk_hex,
                                      uint64_t change_index);

char *blockle_shielded_build_unshield(const char *nullifier_hex,
                                      const char *blinding_hex,
                                      const char *commitment_hex,
                                      uint64_t value,
                                      const char *recipient,
                                      uint64_t amount,
                                      uint64_t fee,
                                      const char *leaves_hex,
                                      const char *dk_hex,
                                      uint64_t change_index);

/* Deterministically derive a self-owned note (shield-to-self output or change)
 * from dk_hex + a per-note `index` ->
 * {"ok":true,"commitment":hex,"nullifier":hex,"blinding":hex,"value":N}.
 * Reproducible from the seed: persist only (index, value) to rebuild + spend. */
char *blockle_shielded_self_note(const char *dk_hex,
                                 uint64_t index,
                                 uint64_t value);

#ifdef __cplusplus
}
#endif

#endif /* BLOCKLE_SHIELDED_FFI_H */
