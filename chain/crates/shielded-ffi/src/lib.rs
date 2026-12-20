//! C-ABI FFI over `blockle-shielded-wallet` for the Flutter mobile wallet.
//!
//! Boundary contract (matches the libzkas_mobile_ffi style the app already
//! loads): every entry point takes null-terminated UTF-8 C strings (hex, except
//! plain integers) and RETURNS a heap `char*` holding a small JSON object the
//! caller MUST free with [`blockle_shielded_free`]. Output JSON is either
//! `{"ok":true,...}` or `{"ok":false,"error":"..."}`; it is hand-built (flat,
//! hex values only) so the crate needs no JSON dependency and the Dart side can
//! parse it with the standard `dart:convert`.
//!
//! This exposes exactly the chain-state-independent + proving operations: there
//! is deliberately NO network or storage here — the Dart layer supplies the
//! note leaves (from a synced feed) and persists the `dk` secret.

use std::os::raw::c_char;
use std::ffi::{CStr, CString};

use blockle_shielded_wallet as sw;

// ---- C-string helpers ------------------------------------------------------

/// Turn a Rust `String` into an owned C string pointer for the caller.
fn to_c(s: String) -> *mut c_char {
    // Interior NULs can't occur (we only emit hex + JSON punctuation), but guard
    // anyway so we never panic across the FFI boundary.
    CString::new(s).unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"encoding\"}").unwrap()).into_raw()
}

fn err_json(msg: &str) -> *mut c_char {
    to_c(format!("{{\"ok\":false,\"error\":\"{}\"}}", escape(msg)))
}

/// Minimal JSON string escaping for the error field.
fn escape(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', " ")
}

/// Read a borrowed `&str` from a C pointer; returns None on null / bad UTF-8.
unsafe fn cstr<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    CStr::from_ptr(p).to_str().ok()
}

fn hex32(s: &str) -> Option<[u8; 32]> {
    let v = hex::decode(s).ok()?;
    v.try_into().ok()
}

fn hex16(s: &str) -> Option<[u8; 16]> {
    let v = hex::decode(s).ok()?;
    v.try_into().ok()
}

// ---- exported entry points -------------------------------------------------

/// Free a `char*` returned by any function in this library. Passing null is a
/// no-op; passing anything not returned by this library is undefined behavior.
///
/// # Safety
/// `ptr` must have been returned by one of this library's functions and not
/// already freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

/// Generate a fresh shielded keypair. Returns
/// `{"ok":true,"address":"zblockpk…","ek":hex,"dk":hex}`. The caller MUST
/// persist `dk` encrypted (it is spend-critical secret material).
///
/// # Safety
/// The returned pointer must be freed with [`blockle_shielded_free`].
#[no_mangle]
pub extern "C" fn blockle_shielded_keygen() -> *mut c_char {
    match sw::keygen() {
        Ok((ek, dk)) => to_c(format!(
            "{{\"ok\":true,\"address\":\"{}\",\"ek\":\"{}\",\"dk\":\"{}\"}}",
            sw::encode_address(&ek),
            hex::encode(&ek),
            hex::encode(&dk)
        )),
        Err(e) => err_json(&e.to_string()),
    }
}

/// Deterministically derive the shielded keypair from the wallet's root seed
/// (`root_hex`). Same return shape as [`blockle_shielded_keygen`]:
/// `{"ok":true,"address":"zblockpk…","ek":hex,"dk":hex}`. This is what a
/// non-custodial wallet uses — the mnemonic always reproduces the same address
/// and `dk`, so shielded funds are recoverable from the seed phrase alone.
///
/// # Safety
/// `root_hex` must be a valid C string; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_keygen_from_root(
    root_hex: *const c_char,
) -> *mut c_char {
    let Some(root_hex) = cstr(root_hex) else { return err_json("null root") };
    let Ok(root) = hex::decode(root_hex) else { return err_json("bad root hex") };
    match sw::keygen_from_root(&root) {
        Ok((ek, dk)) => to_c(format!(
            "{{\"ok\":true,\"address\":\"{}\",\"ek\":\"{}\",\"dk\":\"{}\"}}",
            sw::encode_address(&ek),
            hex::encode(&ek),
            hex::encode(&dk)
        )),
        Err(e) => err_json(&e.to_string()),
    }
}

/// Encode an encapsulation key (`ek_hex`) as a `zblockpk…` address.
/// Returns `{"ok":true,"address":"…"}`.
///
/// # Safety
/// `ek_hex` must be a valid C string; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_address(ek_hex: *const c_char) -> *mut c_char {
    let Some(ek_hex) = cstr(ek_hex) else { return err_json("null ek") };
    let Ok(ek) = hex::decode(ek_hex) else { return err_json("bad ek hex") };
    to_c(format!("{{\"ok\":true,\"address\":\"{}\"}}", sw::encode_address(&ek)))
}

/// Encrypt a note of `value` base units to a recipient address (`address`,
/// `zblockpk…`). Returns
/// `{"ok":true,"memo":hex,"commitment":hex,"nullifier":hex,"blinding":hex,"value":N}`.
/// The memo is what goes on-chain; the rest is the note the RECIPIENT derives.
///
/// # Safety
/// `address` must be a valid C string; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_encrypt_note(
    address: *const c_char,
    value: u64,
) -> *mut c_char {
    let Some(address) = cstr(address) else { return err_json("null address") };
    let ek = match sw::decode_address(address) {
        Ok(ek) => ek,
        Err(e) => return err_json(&e.to_string()),
    };
    match sw::encrypt_note_to(&ek, value) {
        Ok((memo, n)) => to_c(format!(
            "{{\"ok\":true,\"memo\":\"{}\",\"commitment\":\"{}\",\"nullifier\":\"{}\",\"blinding\":\"{}\",\"value\":{}}}",
            hex::encode(&memo),
            hex::encode(n.commitment),
            hex::encode(n.nullifier),
            hex::encode(n.blinding),
            n.value
        )),
        Err(e) => err_json(&e.to_string()),
    }
}

/// Trial-decrypt one on-chain memo with this wallet's `dk` (hex), given the
/// note `commitment` (hex). Returns `{"ok":true,"found":true,...note…}` when the
/// memo was addressed to us, `{"ok":true,"found":false}` when it was not.
///
/// # Safety
/// All string args must be valid C strings; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_try_decrypt(
    dk_hex: *const c_char,
    memo_hex: *const c_char,
    commitment_hex: *const c_char,
) -> *mut c_char {
    let (Some(dk_hex), Some(memo_hex), Some(commitment_hex)) =
        (cstr(dk_hex), cstr(memo_hex), cstr(commitment_hex))
    else {
        return err_json("null arg");
    };
    let (Ok(dk), Ok(memo)) = (hex::decode(dk_hex), hex::decode(memo_hex)) else {
        return err_json("bad hex");
    };
    let Some(commitment) = hex32(commitment_hex) else { return err_json("bad commitment") };
    match sw::try_decrypt_memo(&dk, &memo, &commitment) {
        Some(n) => to_c(format!(
            "{{\"ok\":true,\"found\":true,\"commitment\":\"{}\",\"nullifier\":\"{}\",\"blinding\":\"{}\",\"value\":{}}}",
            hex::encode(n.commitment),
            hex::encode(n.nullifier),
            hex::encode(n.blinding),
            n.value
        )),
        None => to_c("{\"ok\":true,\"found\":false}".to_string()),
    }
}

/// Build a STARK spend proof for a note. Inputs: the note's `nullifier_hex`
/// (32B), `blinding_hex` (16B), `commitment_hex` (32B) and `value`; the current
/// note tree as `leaves_hex` (concatenated 32-byte commitments, i.e. 64 hex
/// chars each); and the transaction `sighash_hex` (32B) to bind the proof to.
/// Returns `{"ok":true,"anchor":hex,"nullifier":hex,"value":N,"proof":hex}`.
///
/// # Safety
/// All string args must be valid C strings; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_prove_spend(
    nullifier_hex: *const c_char,
    blinding_hex: *const c_char,
    commitment_hex: *const c_char,
    value: u64,
    leaves_hex: *const c_char,
    sighash_hex: *const c_char,
) -> *mut c_char {
    let (Some(nf), Some(bl), Some(cm), Some(lv), Some(sh)) = (
        cstr(nullifier_hex),
        cstr(blinding_hex),
        cstr(commitment_hex),
        cstr(leaves_hex),
        cstr(sighash_hex),
    ) else {
        return err_json("null arg");
    };
    let (Some(nullifier), Some(blinding), Some(commitment), Some(sighash)) =
        (hex32(nf), hex16(bl), hex32(cm), hex32(sh))
    else {
        return err_json("bad fixed-width hex");
    };
    // Parse the leaves blob into 32-byte commitments.
    let Ok(leaf_bytes) = hex::decode(lv) else { return err_json("bad leaves hex") };
    if leaf_bytes.len() % 32 != 0 {
        return err_json("leaves not a multiple of 32 bytes");
    }
    let leaves: Vec<[u8; 32]> = leaf_bytes
        .chunks_exact(32)
        .map(|c| {
            let mut a = [0u8; 32];
            a.copy_from_slice(c);
            a
        })
        .collect();
    let note = sw::NoteSecret { commitment, nullifier, blinding, value };
    match sw::prove_note_spend(&note, &leaves, &sighash) {
        Ok(sp) => to_c(format!(
            "{{\"ok\":true,\"anchor\":\"{}\",\"nullifier\":\"{}\",\"value\":{},\"proof\":\"{}\"}}",
            hex::encode(sp.anchor),
            hex::encode(sp.nullifier),
            sp.value,
            hex::encode(&sp.proof)
        )),
        Err(e) => err_json(&e.to_string()),
    }
}

/// Assemble a complete hidden-amount shielded transfer, ready to submit. Spends
/// the note (`nullifier_hex`/`blinding_hex`/`commitment_hex`/`value`) into a
/// payment of `pay_value` to `recipient` (a `zblockpk…` address) plus change
/// back to the sender, paying public `fee`. `leaves_hex` is the current note
/// tree (concatenated 32-byte commitments). Returns
/// `{"ok":true,"txHex":hex,"txid":hex,"payCommitment":hex,"change":{...note…}}`
/// where `change` is the sender's new note to persist. Submit `txHex` verbatim
/// via `submitrawtransaction`.
///
/// Proving is CPU-heavy — call this off the UI isolate.
///
/// # Safety
/// All string args must be valid C strings; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_build_transfer(
    nullifier_hex: *const c_char,
    blinding_hex: *const c_char,
    commitment_hex: *const c_char,
    value: u64,
    recipient: *const c_char,
    pay_value: u64,
    fee: u64,
    leaves_hex: *const c_char,
    dk_hex: *const c_char,
    change_index: u64,
) -> *mut c_char {
    let (Some(nf), Some(bl), Some(cm), Some(rcpt), Some(lv), Some(dkh)) = (
        cstr(nullifier_hex),
        cstr(blinding_hex),
        cstr(commitment_hex),
        cstr(recipient),
        cstr(leaves_hex),
        cstr(dk_hex),
    ) else {
        return err_json("null arg");
    };
    let (Some(nullifier), Some(blinding), Some(commitment)) =
        (hex32(nf), hex16(bl), hex32(cm))
    else {
        return err_json("bad fixed-width hex");
    };
    let Ok(dk) = hex::decode(dkh) else { return err_json("bad dk hex") };
    let recipient_ek = match sw::decode_address(rcpt) {
        Ok(ek) => ek,
        Err(e) => return err_json(&e.to_string()),
    };
    let Ok(leaf_bytes) = hex::decode(lv) else { return err_json("bad leaves hex") };
    if leaf_bytes.len() % 32 != 0 {
        return err_json("leaves not a multiple of 32 bytes");
    }
    let leaves: Vec<[u8; 32]> = leaf_bytes
        .chunks_exact(32)
        .map(|c| {
            let mut a = [0u8; 32];
            a.copy_from_slice(c);
            a
        })
        .collect();
    let spend = sw::NoteSecret { commitment, nullifier, blinding, value };
    match sw::build_transfer(&spend, &recipient_ek, pay_value, fee, &leaves, &dk, change_index) {
        Ok(b) => to_c(format!(
            "{{\"ok\":true,\"txHex\":\"{}\",\"txid\":\"{}\",\"payCommitment\":\"{}\",\"change\":{{\"commitment\":\"{}\",\"nullifier\":\"{}\",\"blinding\":\"{}\",\"value\":{}}}}}",
            b.tx_hex,
            hex::encode(b.txid),
            hex::encode(b.pay_commitment),
            hex::encode(b.change_note.commitment),
            hex::encode(b.change_note.nullifier),
            hex::encode(b.change_note.blinding),
            b.change_note.value
        )),
        Err(e) => err_json(&e.to_string()),
    }
}

/// Build an UNSHIELD (z→t): spend the note into `amount` base units to the
/// transparent `recipient` (a `block1…` address), keeping any remainder as a
/// private change note, paying `fee`. No transparent input / ML-DSA — the STARK
/// spend proof is the sole authorization. Returns
/// `{ok, txHex, txid, change{commitment,nullifier,blinding,value}}`.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_build_unshield(
    nullifier_hex: *const c_char,
    blinding_hex: *const c_char,
    commitment_hex: *const c_char,
    value: u64,
    recipient: *const c_char,
    amount: u64,
    fee: u64,
    leaves_hex: *const c_char,
    dk_hex: *const c_char,
    change_index: u64,
) -> *mut c_char {
    let (Some(nf), Some(bl), Some(cm), Some(rcpt), Some(lv), Some(dkh)) = (
        cstr(nullifier_hex),
        cstr(blinding_hex),
        cstr(commitment_hex),
        cstr(recipient),
        cstr(leaves_hex),
        cstr(dk_hex),
    ) else {
        return err_json("null arg");
    };
    let (Some(nullifier), Some(blinding), Some(commitment)) =
        (hex32(nf), hex16(bl), hex32(cm))
    else {
        return err_json("bad fixed-width hex");
    };
    let Ok(dk) = hex::decode(dkh) else { return err_json("bad dk hex") };
    let Ok(leaf_bytes) = hex::decode(lv) else { return err_json("bad leaves hex") };
    if leaf_bytes.len() % 32 != 0 {
        return err_json("leaves not a multiple of 32 bytes");
    }
    let leaves: Vec<[u8; 32]> = leaf_bytes
        .chunks_exact(32)
        .map(|c| {
            let mut a = [0u8; 32];
            a.copy_from_slice(c);
            a
        })
        .collect();
    let spend = sw::NoteSecret { commitment, nullifier, blinding, value };
    match sw::build_unshield(&spend, rcpt, amount, fee, &leaves, &dk, change_index) {
        Ok(b) => to_c(format!(
            "{{\"ok\":true,\"txHex\":\"{}\",\"txid\":\"{}\",\"change\":{{\"commitment\":\"{}\",\"nullifier\":\"{}\",\"blinding\":\"{}\",\"value\":{}}}}}",
            b.tx_hex,
            hex::encode(b.txid),
            hex::encode(b.change_note.commitment),
            hex::encode(b.change_note.nullifier),
            hex::encode(b.change_note.blinding),
            b.change_note.value
        )),
        Err(e) => err_json(&e.to_string()),
    }
}

/// Derive a self-owned note deterministically from the wallet's `dk_hex` and a
/// per-note `index` (shield-to-self output or transfer/unshield change). Returns
/// `{"ok":true,"commitment":hex,"nullifier":hex,"blinding":hex,"value":N}`. The
/// secrets are reproducible from the seed, so persisting only `(index, value)`
/// (both non-secret) is enough to rebuild and spend the note later.
///
/// # Safety
/// `dk_hex` must be a valid C string; the result must be freed.
#[no_mangle]
pub unsafe extern "C" fn blockle_shielded_self_note(
    dk_hex: *const c_char,
    index: u64,
    value: u64,
) -> *mut c_char {
    let Some(dk_hex) = cstr(dk_hex) else { return err_json("null dk") };
    let Ok(dk) = hex::decode(dk_hex) else { return err_json("bad dk hex") };
    let n = sw::self_note(&dk, index, value);
    to_c(format!(
        "{{\"ok\":true,\"commitment\":\"{}\",\"nullifier\":\"{}\",\"blinding\":\"{}\",\"value\":{}}}",
        hex::encode(n.commitment),
        hex::encode(n.nullifier),
        hex::encode(n.blinding),
        n.value
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    // Exercise the FFI exactly as the app will: C strings in, JSON out, free.
    unsafe fn take(ptr: *mut c_char) -> String {
        let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
        blockle_shielded_free(ptr);
        s
    }

    fn field<'a>(json: &'a str, key: &str) -> &'a str {
        // tiny extractor for "key":"value" or "key":N (test-only)
        let pat = format!("\"{key}\":");
        let i = json.find(&pat).unwrap() + pat.len();
        let rest = &json[i..];
        if rest.starts_with('"') {
            let rest = &rest[1..];
            &rest[..rest.find('"').unwrap()]
        } else {
            let end = rest.find([',', '}']).unwrap();
            &rest[..end]
        }
    }

    #[test]
    fn ffi_full_flow() {
        unsafe {
            // keygen -> address + dk
            let kg = take(blockle_shielded_keygen());
            assert!(kg.contains("\"ok\":true"));
            let addr = field(&kg, "address").to_string();
            let dk = field(&kg, "dk").to_string();
            assert!(addr.starts_with("zblockpk"));

            // encrypt a note to the address
            let caddr = CString::new(addr).unwrap();
            let enc = take(blockle_shielded_encrypt_note(caddr.as_ptr(), 777));
            assert!(enc.contains("\"ok\":true"));
            let memo = field(&enc, "memo").to_string();
            let commitment = field(&enc, "commitment").to_string();

            // scan: the holder of dk recovers it
            let (cdk, cmemo, ccom) = (
                CString::new(dk).unwrap(),
                CString::new(memo).unwrap(),
                CString::new(commitment.clone()).unwrap(),
            );
            let dec = take(blockle_shielded_try_decrypt(cdk.as_ptr(), cmemo.as_ptr(), ccom.as_ptr()));
            assert!(dec.contains("\"found\":true"), "scan should find the note: {dec}");
            assert_eq!(field(&dec, "value"), "777");
            let nullifier = field(&dec, "nullifier").to_string();
            let blinding = field(&dec, "blinding").to_string();

            // prove a spend of it (tree = just this note)
            let (cnf, cbl, ccm, clv, csh) = (
                CString::new(nullifier).unwrap(),
                CString::new(blinding).unwrap(),
                CString::new(commitment.clone()).unwrap(),
                CString::new(commitment).unwrap(), // leaves = one 32-byte commitment
                CString::new("07".repeat(32)).unwrap(),
            );
            let pr = take(blockle_shielded_prove_spend(
                cnf.as_ptr(), cbl.as_ptr(), ccm.as_ptr(), 777, clv.as_ptr(), csh.as_ptr(),
            ));
            assert!(pr.contains("\"ok\":true"), "prove should succeed: {pr}");
            assert!(!field(&pr, "proof").is_empty());
        }
    }
}
