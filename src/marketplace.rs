//! Blockle Market — a lawful Minnesota adult-use cannabis delivery / pickup
//! marketplace surface.
//!
//! Adult-use cannabis is legal in Minnesota. This module is *lawful commerce*
//! software and is built to carry the guardrails the law requires, NOT to
//! evade them. See `COMPLIANCE.md` for the full regulatory map.
//!
//! The hard, non-optional guardrails enforced here:
//!
//! 1. **21+ gate** (`agegate`): browsing the catalog and placing an order are
//!    blocked until the visitor completes a wallet-signed, server-issued
//!    age/identity challenge. An unverified session cannot obtain an order
//!    quote. The gate is **fail-closed**: with no server secret configured,
//!    verification is unavailable and every order is refused.
//! 2. **Licensed-dispensary-only** (`directory`): every listing carries a
//!    Minnesota OCM license number and a verification status. Only dispensaries
//!    whose license is `Verified` are ever shown or allowed to sell.
//! 3. **Delivery / pickup** (`Fulfillment`): hand-delivery (Postmates-style,
//!    21+ recipient, ID check on handoff) or in-store pickup, with the delivery
//!    option gated per Minnesota delivery rules.
//! 4. **Server-side pricing + 10% platform fee** (`quote`): prices are resolved
//!    **server-side** from the dispensary catalog. A client NEVER asserts a
//!    price — the quote endpoint ignores any client-supplied amount. This is a
//!    deliberate guard against the client-asserted-price bug class. The platform
//!    fee is a fixed 10% (1000 bps), computed in base units with integer math,
//!    and settled through the wallet Send flow / Blockle Pay request layer
//!    (non-custodial — the platform never holds funds).
//!
//! Money paths are **gated** behind `mainnet_enabled` (default `false`): a quote
//! produces an *unsigned payment intent* for the wallet to sign and send; this
//! module never moves funds itself.

use std::fs;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

// ---------------------------------------------------------------------------
// Constants (configurable knobs documented in COMPLIANCE.md)
// ---------------------------------------------------------------------------

/// Platform fee, in basis points (1 bps = 0.01%). 1000 bps = 10%.
pub const PLATFORM_FEE_BPS: u64 = 1000;
pub const BPS_DENOM: u64 = 10_000;

/// Flat-rate platform fee for **non-cannabis** categories: 10%.
pub const GENERAL_FEE_BPS: u64 = 1000;

/// Flat monthly subscription, in US cents, that a cannabis dispensary may pay
/// INSTEAD of a per-order percentage fee ($100 / month). Billed out of band —
/// a dispensary on the subscription pays **0%** per order. This is the ONLY
/// compliant plan in states where a percentage-of-sales platform fee is
/// prohibited (see [`cannabis_per_order_fee_bps`]).
pub const CANNABIS_SUBSCRIPTION_CENTS_MONTHLY: u64 = 10_000;

// ---------------------------------------------------------------------------
// Per-state cannabis policy (legality + max platform fee).
//
// The authority for each row is tracked in COMPLIANCE.md. Two things matter
// here and both are enforced fail-closed:
//
//   * `legal_adult_use` — the cannabis category is ONLY offered where adult-use
//     is legal. Everywhere else (illegal, medical-only, or unknown code) the
//     category is hidden and no cannabis order can be quoted.
//   * `max_platform_fee_pct` — the largest percentage platform fee this module
//     will charge per order in that state. `0` means a percentage-of-sales fee
//     is PROHIBITED (CA: 4 CCR § 15415.1; MA: 935 CMR 500.050): in those states
//     the ONLY compliant plan is the flat monthly subscription, so a per-order
//     percentage quote is refused unless the dispensary is on the subscription.
// ---------------------------------------------------------------------------

/// Cannabis policy for a US state/territory code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StateCannabisPolicy {
    pub legal_adult_use: bool,
    /// Max per-order platform fee, in whole percent. `0` ⇒ percentage fee
    /// prohibited (subscription-only state).
    pub max_platform_fee_pct: u32,
}

/// Look up the cannabis policy for a 2-letter state/territory code
/// (case-insensitive). Unknown codes ⇒ `None` (fail-closed: no cannabis).
pub fn state_policy(code: &str) -> Option<StateCannabisPolicy> {
    let c = code.trim().to_ascii_uppercase();
    // (legal_adult_use, max_pct). Derived from the per-state table in the spec.
    let (legal, pct): (bool, u32) = match c.as_str() {
        "AK" | "AZ" => (true, 10),
        "CA" => (true, 0), // percentage prohibited → subscription only
        "CO" | "CT" | "DE" => (true, 10),
        "IL" => (true, 10),
        "ME" | "MD" => (true, 10),
        "MA" => (true, 0), // revenue-share banned → subscription only
        "MI" | "MN" | "MO" | "MT" => (true, 10),
        "NV" | "NJ" | "NM" | "NY" => (true, 10),
        "OH" | "OR" => (true, 10),
        "RI" => (true, 10),
        "VT" | "VA" | "WA" => (true, 10),
        // Explicitly NOT legal for adult-use (medical-only, illegal, or no
        // operable retail market). Fee column is moot but kept at the default.
        "AL" | "AR" | "FL" | "GA" | "HI" | "ID" | "IN" | "IA" | "KS" | "KY"
        | "LA" | "MS" | "NE" | "NH" | "NC" | "ND" | "OK" | "PA" | "SC" | "SD"
        | "TN" | "TX" | "UT" | "WV" | "WI" | "WY" | "DC" => (false, 10),
        _ => return None,
    };
    Some(StateCannabisPolicy { legal_adult_use: legal, max_platform_fee_pct: pct })
}

/// Whether the cannabis category may be shown/sold in a given state. Coarse
/// device region is enough; unknown/illegal ⇒ hidden (fail-closed).
pub fn cannabis_allowed_in(code: &str) -> bool {
    state_policy(code).map(|p| p.legal_adult_use).unwrap_or(false)
}

/// Why a cannabis per-order fee cannot be charged as a percentage.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FeePlanError {
    /// Adult-use cannabis is not legal in this state (or the code is unknown).
    NotLegal,
    /// This state prohibits a percentage-of-sales platform fee; the dispensary
    /// MUST be on the flat monthly subscription to transact here.
    SubscriptionRequired,
}

impl FeePlanError {
    pub fn code(&self) -> &'static str {
        match self {
            FeePlanError::NotLegal => "cannabis_not_legal_in_state",
            FeePlanError::SubscriptionRequired => "subscription_required",
        }
    }
    pub fn message(&self) -> &'static str {
        match self {
            FeePlanError::NotLegal => {
                "Adult-use cannabis is not available for sale in this state."
            }
            FeePlanError::SubscriptionRequired => {
                "This state prohibits a percentage platform fee; the dispensary must be on the flat monthly plan."
            }
        }
    }
}

/// Resolve the **per-order** cannabis platform fee, in basis points, for a
/// dispensary in `state`. `on_subscription` ⇒ the dispensary pays the flat
/// $100/month plan instead, so the per-order fee is `0`.
///
/// Fail-closed:
///   * not legal / unknown state → `Err(NotLegal)`
///   * on subscription           → `Ok(0)`
///   * percentage prohibited      → `Err(SubscriptionRequired)` (must subscribe)
///   * otherwise                  → `Ok(max_pct * 100)` bps
pub fn cannabis_per_order_fee_bps(
    state: &str,
    on_subscription: bool,
) -> Result<u64, FeePlanError> {
    let p = state_policy(state).ok_or(FeePlanError::NotLegal)?;
    if !p.legal_adult_use {
        return Err(FeePlanError::NotLegal);
    }
    if on_subscription {
        return Ok(0);
    }
    if p.max_platform_fee_pct == 0 {
        return Err(FeePlanError::SubscriptionRequired);
    }
    Ok(p.max_platform_fee_pct as u64 * 100)
}

/// Minimum purchase age (years). Minnesota adult-use: 21+.
pub const MIN_AGE_YEARS: u32 = 21;

/// Age-challenge time-to-live, seconds. A signed attestation must be presented
/// within this window of issuance (replay / stale-session guard).
pub const CHALLENGE_TTL_SECS: u64 = 15 * 60;
/// Reject any attestation whose claimed `expires - issued` exceeds this — a
/// client cannot mint itself a long-lived challenge.
pub const CHALLENGE_MAX_TTL_SECS: u64 = CHALLENGE_TTL_SECS;

/// Minnesota single-transaction adult-use possession/purchase limits.
/// These mirror the statutory caps and are **configurable, not sacred** — an
/// operator MUST keep them current with Minn. Stat. ch. 342 and OCM rules.
///   * flower: 2 oz  ≈ 56.7 g   → 56_700 mg of product weight
///   * concentrate: 8 g         → 8_000 mg of product weight
///   * edibles: 800 mg total THC
pub const MAX_FLOWER_MG: u64 = 56_700;
pub const MAX_CONCENTRATE_MG: u64 = 8_000;
pub const MAX_EDIBLE_THC_MG: u64 = 800;

/// On-disk dispensary directory (operator-curated). Empty / missing = the site
/// renders an honest empty state rather than fabricating listings.
fn directory_path() -> String {
    std::env::var("BLOCKLE_MARKETPLACE_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "/var/lib/blockle-biz/dispensaries.json".to_string())
}

/// Age-gate signing secret. Loaded from env or on-disk file, **never**
/// hardcoded, committed, or logged. Absent ⇒ the gate is unavailable and every
/// order is refused (fail-closed).
pub fn agegate_secret() -> Option<Vec<u8>> {
    if let Ok(s) = std::env::var("BLOCKLE_MARKETPLACE_SECRET") {
        let s = s.trim().to_string();
        if !s.is_empty() {
            return Some(s.into_bytes());
        }
    }
    fs::read_to_string("/var/lib/blockle-biz/marketplace-secret")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(|s| s.into_bytes())
}

// ---------------------------------------------------------------------------
// HTML escaping — defense in depth. Mirrors biz.rs's XSS posture (the client
// renderer also escapes). Used for every merchant-supplied string that could
// reach HTML. Escapes the full set &<>"' so attribute and text contexts are
// both safe; never build HTML from raw merchant input.
// ---------------------------------------------------------------------------
pub fn esc_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        if c.is_control() && c != '\n' && c != '\t' {
            continue;
        }
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(c),
        }
    }
    out
}

/// Strip angle brackets + control chars from a stored field on ingestion
/// (matches biz.rs `clean()` posture), then cap length.
fn clean_field(s: &str, max: usize) -> String {
    s.chars()
        .filter(|c| !c.is_control() && *c != '<' && *c != '>')
        .take(max)
        .collect()
}

// ---------------------------------------------------------------------------
// HMAC-SHA256 (RFC 2104). Mirrors biz.rs's implementation so the module stays
// self-contained (sha2 is already a crate dependency).
// ---------------------------------------------------------------------------
fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut block = [0u8; 64];
    if key.len() > 64 {
        block[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= block[i];
        opad[i] ^= block[i];
    }
    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(msg);
    let inner_digest = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_digest);
    let mut out = [0u8; 32];
    out.copy_from_slice(&outer.finalize());
    out
}

/// Constant-time byte comparison (avoids leaking MAC prefix length via timing).
fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..a.len() {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

// ===========================================================================
// Data models
// ===========================================================================

/// Licensing/verification state of a dispensary. Only `Verified` retailers are
/// surfaced or allowed to transact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LicenseStatus {
    /// License number on file, OCM status confirmed. Sellable.
    Verified,
    /// Submitted, not yet confirmed against the OCM registry. Not sellable.
    Pending,
    /// Suspended / revoked / failed verification. Not sellable.
    Rejected,
}

impl Default for LicenseStatus {
    fn default() -> Self {
        LicenseStatus::Pending
    }
}

/// Fulfillment modes a dispensary offers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Fulfillment {
    /// Hand-delivered to a 21+ recipient; ID verified at handoff.
    Delivery,
    /// In-store pickup; ID verified at the counter.
    Pickup,
}

/// Product potency category — drives which statutory limit applies.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Category {
    Flower,
    Preroll,
    Concentrate,
    Edible,
    Topical,
    Other,
}

impl Category {
    fn as_str(&self) -> &'static str {
        match self {
            Category::Flower => "flower",
            Category::Preroll => "preroll",
            Category::Concentrate => "concentrate",
            Category::Edible => "edible",
            Category::Topical => "topical",
            Category::Other => "other",
        }
    }
}

/// A single product in a dispensary catalog. **Prices are the source of truth**
/// for the server-side quote; a client never supplies a price.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Product {
    pub id: String,
    pub name: String,
    pub category: Category,
    /// Unit price in BLOCK base units (1 BLOCK = 1e8). `None` ⇒ not sold in BLOCK.
    #[serde(default)]
    pub price_block: Option<u64>,
    /// Unit price in ZKAS base units. `None` ⇒ not sold in ZKAS.
    #[serde(default)]
    pub price_zkas: Option<u64>,
    /// Unit price in ZEC (shielded Zcash) base units. `None` ⇒ not sold in ZEC.
    #[serde(default)]
    pub price_zec: Option<u64>,
    /// THC per unit, milligrams (lab-reported).
    #[serde(default)]
    pub thc_mg: u64,
    /// CBD per unit, milligrams (lab-reported).
    #[serde(default)]
    pub cbd_mg: u64,
    /// Net cannabis weight per unit, milligrams (for flower/concentrate limits).
    #[serde(default)]
    pub net_weight_mg: u64,
    /// COA / lab-test on file. Products without a lab test are not sellable.
    #[serde(default)]
    pub lab_tested: bool,
}

/// A licensed dispensary and its catalog.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Dispensary {
    pub id: String,
    pub name: String,
    /// Minnesota OCM license number (e.g. "MN-OCM-XXXXXX"). Required.
    pub ocm_license: String,
    #[serde(default)]
    pub license_status: LicenseStatus,
    pub city: String,
    /// 2-letter US state code the dispensary is licensed in. Drives the
    /// per-state fee and the legality gate. Defaults to Minnesota.
    #[serde(default = "default_state")]
    pub state: String,
    /// `true` ⇒ the dispensary pays the flat $100/month subscription instead of
    /// a per-order percentage fee (the only compliant plan in CA/MA).
    #[serde(default)]
    pub on_subscription: bool,
    #[serde(default)]
    pub lat: f64,
    #[serde(default)]
    pub lng: f64,
    /// Delivery radius in miles (0 ⇒ pickup only).
    #[serde(default)]
    pub delivery_radius_mi: f64,
    #[serde(default)]
    pub fulfillment: Vec<Fulfillment>,
    /// Payout address the buyer's Send legs settle to (non-custodial).
    #[serde(default)]
    pub payout_block: String,
    #[serde(default)]
    pub products: Vec<Product>,
}

fn default_state() -> String {
    "MN".to_string()
}

impl Dispensary {
    /// Sellable ⇔ license verified AND a non-empty OCM number on file AND
    /// adult-use cannabis is legal in the dispensary's state (fail-closed).
    pub fn sellable(&self) -> bool {
        self.license_status == LicenseStatus::Verified
            && !self.ocm_license.trim().is_empty()
            && cannabis_allowed_in(&self.state)
    }

    /// The shielded currencies this dispensary actually prices products in
    /// (for the "filter by accepted crypto" browse filter).
    pub fn accepted_currencies(&self) -> Vec<Currency> {
        let mut out = Vec::new();
        for c in [Currency::Zkas, Currency::Zec, Currency::Block] {
            if !c.is_shielded() {
                continue; // cannabis is shielded-only
            }
            if self.products.iter().any(|p| c.price_of(p).is_some()) {
                out.push(c);
            }
        }
        out
    }
}

/// A driver available for hand-delivery. 21+ and background/handler-permit
/// checked out of band (tracked here, not performed here).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Driver {
    pub id: String,
    pub name: String,
    /// Handler permit / badge number on file.
    pub permit: String,
    #[serde(default)]
    pub active: bool,
}

/// A driver assigned to a delivery order.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DriverAssignment {
    pub order_id: String,
    pub driver_id: String,
    pub assigned_at: u64,
}

// ===========================================================================
// Age gate (verify-by-signing)
// ===========================================================================

/// A server-issued age/identity challenge. The wallet signs the `challenge`
/// string with its ML-DSA key; the server re-derives the MAC to prove the
/// challenge is one it issued, fresh, and bound to this address.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgeChallenge {
    pub address: String,
    pub nonce: String,
    pub issued: u64,
    pub expires: u64,
    /// HMAC over (address|nonce|issued|expires) with the server secret.
    pub mac: String,
    /// The exact string the wallet must sign.
    pub challenge: String,
}

/// Outcome of verifying an age attestation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AgeVerdict {
    Verified,
    Unavailable,       // no server secret configured (fail-closed)
    BadMac,            // challenge not issued by us / tampered
    Expired,           // past `expires`
    TtlTooLong,        // claimed window exceeds the max
    AddressMismatch,   // signed address != challenge address
    NotAttested21Plus, // over_21 claim missing / false
    MissingSignature,  // no wallet signature presented
    Malformed,         // missing/invalid fields
}

impl AgeVerdict {
    pub fn is_verified(&self) -> bool {
        matches!(self, AgeVerdict::Verified)
    }
    pub fn code(&self) -> &'static str {
        match self {
            AgeVerdict::Verified => "verified",
            AgeVerdict::Unavailable => "unavailable",
            AgeVerdict::BadMac => "bad_mac",
            AgeVerdict::Expired => "expired",
            AgeVerdict::TtlTooLong => "ttl_too_long",
            AgeVerdict::AddressMismatch => "address_mismatch",
            AgeVerdict::NotAttested21Plus => "not_21_plus",
            AgeVerdict::MissingSignature => "missing_signature",
            AgeVerdict::Malformed => "malformed",
        }
    }
    pub fn message(&self) -> &'static str {
        match self {
            AgeVerdict::Verified => "Age verified (21+).",
            AgeVerdict::Unavailable => {
                "Age verification is not available on this server (fail-closed)."
            }
            AgeVerdict::BadMac => "Challenge was not issued by this server or has been tampered with.",
            AgeVerdict::Expired => "Challenge has expired — request a new one.",
            AgeVerdict::TtlTooLong => "Challenge validity window is too long.",
            AgeVerdict::AddressMismatch => "Signed address does not match the challenge.",
            AgeVerdict::NotAttested21Plus => "You must attest you are 21 or older.",
            AgeVerdict::MissingSignature => "A wallet signature is required.",
            AgeVerdict::Malformed => "Malformed verification request.",
        }
    }
}

/// The exact string a wallet signs for an age challenge.
fn challenge_string(address: &str, nonce: &str, issued: u64, expires: u64) -> String {
    format!(
        "blockle-market:age21\naddress={address}\nnonce={nonce}\nissued={issued}\nexpires={expires}"
    )
}

fn mac_hex(secret: &[u8], address: &str, nonce: &str, issued: u64, expires: u64) -> String {
    let msg = format!("{address}|{nonce}|{issued}|{expires}");
    hex::encode(hmac_sha256(secret, msg.as_bytes()))
}

/// Issue a fresh age challenge bound to `address`. `nonce` must be a
/// caller-provided random value (so this stays pure/testable).
pub fn issue_challenge(secret: &[u8], address: &str, nonce: &str, now: u64) -> AgeChallenge {
    let issued = now;
    let expires = now + CHALLENGE_TTL_SECS;
    let mac = mac_hex(secret, address, nonce, issued, expires);
    AgeChallenge {
        address: address.to_string(),
        nonce: nonce.to_string(),
        issued,
        expires,
        mac,
        challenge: challenge_string(address, nonce, issued, expires),
    }
}

/// An age attestation presented by a client: the echoed challenge fields plus
/// the wallet's signature and an explicit 21+ attestation.
#[derive(Debug, Clone, Deserialize)]
pub struct AgeAttestation {
    #[serde(default)]
    pub address: String,
    #[serde(default)]
    pub nonce: String,
    #[serde(default)]
    pub issued: u64,
    #[serde(default)]
    pub expires: u64,
    #[serde(default)]
    pub mac: String,
    /// Wallet (ML-DSA) signature over `challenge_string(...)`. Its cryptographic
    /// verification is delegated to the wallet signer / verifier boundary; here
    /// we require it to be present and non-empty.
    #[serde(default)]
    pub signature: String,
    /// The address the signature was produced by (must match the challenge).
    #[serde(default)]
    pub signed_address: String,
    #[serde(default)]
    pub over_21: bool,
}

/// Verify an age attestation. **Fail-closed**: anything short of a fresh,
/// server-issued, address-bound, signed, 21+ attestation is refused.
///
/// NOTE: the ML-DSA signature's *cryptographic* check is delegated to the
/// wallet signer/verifier (biz.rs has no ML-DSA dependency). The MAC check here
/// fully verifies that the challenge was server-issued, fresh, and bound to the
/// address, which already defeats a client that forges its own "verified" flag.
pub fn verify_attestation(secret: Option<&[u8]>, att: &AgeAttestation, now: u64) -> AgeVerdict {
    let secret = match secret {
        Some(s) if !s.is_empty() => s,
        _ => return AgeVerdict::Unavailable,
    };
    if att.address.trim().is_empty() || att.nonce.trim().is_empty() || att.mac.trim().is_empty() {
        return AgeVerdict::Malformed;
    }
    if att.expires <= att.issued {
        return AgeVerdict::Malformed;
    }
    if att.expires - att.issued > CHALLENGE_MAX_TTL_SECS {
        return AgeVerdict::TtlTooLong;
    }
    // MAC must match what we would have issued for these exact fields.
    let expect = mac_hex(secret, &att.address, &att.nonce, att.issued, att.expires);
    let got = match hex::decode(att.mac.trim()) {
        Ok(b) => b,
        Err(_) => return AgeVerdict::BadMac,
    };
    let expect_b = hex::decode(&expect).unwrap_or_default();
    if !ct_eq(&expect_b, &got) {
        return AgeVerdict::BadMac;
    }
    if now > att.expires {
        return AgeVerdict::Expired;
    }
    if att.signature.trim().is_empty() {
        return AgeVerdict::MissingSignature;
    }
    if !att.signed_address.trim().is_empty() && att.signed_address.trim() != att.address.trim() {
        return AgeVerdict::AddressMismatch;
    }
    if !att.over_21 {
        return AgeVerdict::NotAttested21Plus;
    }
    AgeVerdict::Verified
}

// ===========================================================================
// Order quote + fee math (server-side pricing)
// ===========================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Currency {
    Block,
    Zkas,
    Zec,
}

impl Currency {
    pub fn parse(s: &str) -> Option<Currency> {
        match s.trim().to_ascii_uppercase().as_str() {
            "BLOCK" => Some(Currency::Block),
            "ZKAS" => Some(Currency::Zkas),
            "ZEC" => Some(Currency::Zec),
            _ => None,
        }
    }
    fn as_str(&self) -> &'static str {
        match self {
            Currency::Block => "BLOCK",
            Currency::Zkas => "ZKAS",
            Currency::Zec => "ZEC",
        }
    }
    /// The per-chain treasury key this currency sweeps its platform fee to
    /// (matches the keys in `services/escrow-swap/treasury.json`).
    fn treasury_chain(&self) -> &'static str {
        match self {
            Currency::Block => "block",
            Currency::Zkas => "zkas",
            Currency::Zec => "zec",
        }
    }
    /// Shielded (privacy-preserving) assets. Cannabis purchases are restricted
    /// to shielded payment. Transparent BLOCK is NOT shielded — a shielded
    /// BLOCK pool is required before BLOCK can pay for cannabis.
    pub fn is_shielded(&self) -> bool {
        match self {
            Currency::Zkas | Currency::Zec => true,
            Currency::Block => false, // transparent; shielded-BLOCK not yet wired
        }
    }
    fn price_of(&self, p: &Product) -> Option<u64> {
        match self {
            Currency::Block => p.price_block,
            Currency::Zkas => p.price_zkas,
            Currency::Zec => p.price_zec,
        }
    }
}

/// One line of an order request. **No price field** — the server resolves the
/// unit price from the catalog. Any client-supplied price is ignored by design.
#[derive(Debug, Clone)]
pub struct LineRequest {
    pub product_id: String,
    pub qty: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum QuoteError {
    AgeNotVerified,
    DispensaryNotFound,
    DispensaryNotSellable,
    UnknownCurrency,
    EmptyOrder,
    ProductNotFound(String),
    ProductNotPriced(String),
    ProductNotLabTested(String),
    FulfillmentUnavailable,
    /// (category, requested, limit) — a statutory single-transaction cap.
    OverLimit(String, u64, u64),
    Overflow,
    /// Cannabis must be paid for with a shielded asset (ZKAS / ZEC / shielded
    /// BLOCK). A transparent currency was selected.
    NonShieldedCurrency,
    /// Adult-use cannabis is not legal in the dispensary's state.
    CannabisNotLegal,
    /// The state prohibits a percentage fee; dispensary must be on subscription.
    SubscriptionRequired,
    /// Fail-closed: no treasury fee-sweep address is configured for the chain of
    /// the selected currency, so the platform refuses to route a fee anywhere.
    NoTreasury,
}

impl QuoteError {
    pub fn code(&self) -> &'static str {
        match self {
            QuoteError::AgeNotVerified => "age_not_verified",
            QuoteError::DispensaryNotFound => "dispensary_not_found",
            QuoteError::DispensaryNotSellable => "dispensary_not_sellable",
            QuoteError::UnknownCurrency => "unknown_currency",
            QuoteError::EmptyOrder => "empty_order",
            QuoteError::ProductNotFound(_) => "product_not_found",
            QuoteError::ProductNotPriced(_) => "product_not_priced",
            QuoteError::ProductNotLabTested(_) => "product_not_lab_tested",
            QuoteError::FulfillmentUnavailable => "fulfillment_unavailable",
            QuoteError::OverLimit(_, _, _) => "over_statutory_limit",
            QuoteError::Overflow => "overflow",
            QuoteError::NonShieldedCurrency => "non_shielded_currency",
            QuoteError::CannabisNotLegal => "cannabis_not_legal_in_state",
            QuoteError::SubscriptionRequired => "subscription_required",
            QuoteError::NoTreasury => "no_treasury",
        }
    }
    pub fn message(&self) -> String {
        match self {
            QuoteError::AgeNotVerified => "You must complete 21+ verification before ordering.".into(),
            QuoteError::DispensaryNotFound => "No such dispensary.".into(),
            QuoteError::DispensaryNotSellable => {
                "This dispensary is not a verified-licensed retailer.".into()
            }
            QuoteError::UnknownCurrency => "Payment currency must be BLOCK or ZKAS.".into(),
            QuoteError::EmptyOrder => "Your order is empty.".into(),
            QuoteError::ProductNotFound(id) => format!("Product {id} is not in this catalog."),
            QuoteError::ProductNotPriced(id) => {
                format!("Product {id} is not sold in the selected currency.")
            }
            QuoteError::ProductNotLabTested(id) => {
                format!("Product {id} has no lab test on file and cannot be sold.")
            }
            QuoteError::FulfillmentUnavailable => {
                "This dispensary does not offer the selected fulfillment option.".into()
            }
            QuoteError::OverLimit(cat, req, lim) => format!(
                "Order exceeds the single-transaction {cat} limit ({req} > {lim})."
            ),
            QuoteError::Overflow => "Order total is too large.".into(),
            QuoteError::NonShieldedCurrency => {
                "Cannabis purchases must be paid with a shielded asset (ZKAS or ZEC).".into()
            }
            QuoteError::CannabisNotLegal => {
                "Adult-use cannabis is not available for sale in this state.".into()
            }
            QuoteError::SubscriptionRequired => {
                "This state prohibits a percentage platform fee; the dispensary must be on the flat monthly plan.".into()
            }
            QuoteError::NoTreasury => {
                "Payment is temporarily unavailable for the selected currency.".into()
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct QuoteLine {
    pub product_id: String,
    pub name: String,
    pub category: Category,
    pub qty: u64,
    pub unit_price: u64,
    pub line_total: u64,
}

/// A fully-resolved, server-priced quote. All amounts are base units of
/// `currency`. `platform_fee` is 10% of `subtotal`; the buyer pays
/// `buyer_total = subtotal + platform_fee`; the dispensary receives `subtotal`.
#[derive(Debug, Clone)]
pub struct Quote {
    pub dispensary_id: String,
    pub currency: Currency,
    pub fulfillment: Fulfillment,
    pub lines: Vec<QuoteLine>,
    pub subtotal: u64,
    /// The basis-point rate actually applied (per-state for cannabis; 10% for
    /// general categories; 0 when the dispensary is on the flat subscription).
    pub fee_bps: u64,
    pub platform_fee: u64,
    pub buyer_total: u64,
    pub dispensary_receives: u64,
    pub total_thc_mg: u64,
}

/// Compute the platform fee for a subtotal at the default 10% rate (integer
/// math, floors). Kept for callers/tests that want the flat rate.
pub fn platform_fee(subtotal: u64) -> u64 {
    platform_fee_bps(subtotal, PLATFORM_FEE_BPS)
}

/// Compute the platform fee for a subtotal at an arbitrary bps rate (integer
/// math, floors, widened to u128 to avoid overflow at large subtotals).
pub fn platform_fee_bps(subtotal: u64, bps: u64) -> u64 {
    ((subtotal as u128 * bps as u128) / BPS_DENOM as u128) as u64
}

/// Build a priced quote at the default 10% flat fee with no shielded-payment
/// requirement. Thin wrapper over [`build_quote_ex`]; used by general
/// (non-cannabis) flows and the existing test-suite.
pub fn build_quote(
    disp: &Dispensary,
    currency: Currency,
    fulfillment: Fulfillment,
    lines: &[LineRequest],
    age_verified: bool,
) -> Result<Quote, QuoteError> {
    build_quote_ex(disp, currency, fulfillment, lines, age_verified, PLATFORM_FEE_BPS, false)
}

/// Build a priced quote. `age_verified` MUST be the result of
/// [`verify_attestation`] — the caller cannot skip it. Prices come only from
/// `disp`'s catalog; `lines` carry no prices. `fee_bps` is the server-resolved
/// platform rate (per-state for cannabis). `require_shielded` ⇒ reject a
/// transparent payment currency (the cannabis guardrail).
#[allow(clippy::too_many_arguments)]
pub fn build_quote_ex(
    disp: &Dispensary,
    currency: Currency,
    fulfillment: Fulfillment,
    lines: &[LineRequest],
    age_verified: bool,
    fee_bps: u64,
    require_shielded: bool,
) -> Result<Quote, QuoteError> {
    if !age_verified {
        return Err(QuoteError::AgeNotVerified);
    }
    if require_shielded && !currency.is_shielded() {
        return Err(QuoteError::NonShieldedCurrency);
    }
    if !disp.sellable() {
        return Err(QuoteError::DispensaryNotSellable);
    }
    if !disp.fulfillment.contains(&fulfillment) {
        return Err(QuoteError::FulfillmentUnavailable);
    }
    if lines.is_empty() {
        return Err(QuoteError::EmptyOrder);
    }

    let mut out_lines = Vec::with_capacity(lines.len());
    let mut subtotal: u64 = 0;
    let (mut flower_mg, mut conc_mg, mut edible_thc, mut total_thc): (u64, u64, u64, u64) =
        (0, 0, 0, 0);

    for l in lines {
        if l.qty == 0 {
            continue;
        }
        let p = disp
            .products
            .iter()
            .find(|p| p.id == l.product_id)
            .ok_or_else(|| QuoteError::ProductNotFound(l.product_id.clone()))?;
        if !p.lab_tested {
            return Err(QuoteError::ProductNotLabTested(p.id.clone()));
        }
        let unit = currency
            .price_of(p)
            .ok_or_else(|| QuoteError::ProductNotPriced(p.id.clone()))?;

        let line_total = unit
            .checked_mul(l.qty)
            .ok_or(QuoteError::Overflow)?;
        subtotal = subtotal.checked_add(line_total).ok_or(QuoteError::Overflow)?;

        // Aggregate statutory quantities.
        let add_wt = p.net_weight_mg.checked_mul(l.qty).ok_or(QuoteError::Overflow)?;
        let add_thc = p.thc_mg.checked_mul(l.qty).ok_or(QuoteError::Overflow)?;
        total_thc = total_thc.checked_add(add_thc).ok_or(QuoteError::Overflow)?;
        match p.category {
            Category::Flower | Category::Preroll => {
                flower_mg = flower_mg.checked_add(add_wt).ok_or(QuoteError::Overflow)?
            }
            Category::Concentrate => {
                conc_mg = conc_mg.checked_add(add_wt).ok_or(QuoteError::Overflow)?
            }
            Category::Edible => {
                edible_thc = edible_thc.checked_add(add_thc).ok_or(QuoteError::Overflow)?
            }
            _ => {}
        }

        out_lines.push(QuoteLine {
            product_id: p.id.clone(),
            name: p.name.clone(),
            category: p.category,
            qty: l.qty,
            unit_price: unit,
            line_total,
        });
    }

    if out_lines.is_empty() {
        return Err(QuoteError::EmptyOrder);
    }

    // Enforce Minnesota single-transaction limits.
    if flower_mg > MAX_FLOWER_MG {
        return Err(QuoteError::OverLimit("flower".into(), flower_mg, MAX_FLOWER_MG));
    }
    if conc_mg > MAX_CONCENTRATE_MG {
        return Err(QuoteError::OverLimit(
            "concentrate".into(),
            conc_mg,
            MAX_CONCENTRATE_MG,
        ));
    }
    if edible_thc > MAX_EDIBLE_THC_MG {
        return Err(QuoteError::OverLimit(
            "edible-THC".into(),
            edible_thc,
            MAX_EDIBLE_THC_MG,
        ));
    }

    let fee = platform_fee_bps(subtotal, fee_bps);
    let buyer_total = subtotal.checked_add(fee).ok_or(QuoteError::Overflow)?;

    Ok(Quote {
        dispensary_id: disp.id.clone(),
        currency,
        fulfillment,
        lines: out_lines,
        subtotal,
        fee_bps,
        platform_fee: fee,
        buyer_total,
        dispensary_receives: subtotal,
        total_thc_mg: total_thc,
    })
}

impl Quote {
    /// Serialize as a non-custodial, **unsigned** payment intent: two Send legs
    /// (dispensary + platform fee) for the wallet to sign and submit. This
    /// module never holds funds and never moves them; `mainnet_enabled` gates
    /// whether the wallet will actually broadcast.
    pub fn to_payment_intent(&self, platform_payout: &str, dispensary_payout: &str) -> Value {
        json!({
            "kind": "blockle-pay-request",
            "currency": self.currency.as_str(),
            "mainnet_enabled": false,
            "custodial": false,
            "legs": [
                { "to": dispensary_payout, "amount": self.dispensary_receives, "memo": "dispensary" },
                { "to": platform_payout, "amount": self.platform_fee,
                  "memo": format!("platform-fee-{}bps", self.fee_bps) }
            ],
            "buyer_total": self.buyer_total
        })
    }

    pub fn to_json(&self) -> Value {
        json!({
            "dispensaryId": self.dispensary_id,
            "currency": self.currency.as_str(),
            "fulfillment": match self.fulfillment { Fulfillment::Delivery => "delivery", Fulfillment::Pickup => "pickup" },
            "lines": self.lines.iter().map(|l| json!({
                "productId": l.product_id,
                "name": l.name,
                "category": l.category.as_str(),
                "qty": l.qty,
                "unitPrice": l.unit_price,
                "lineTotal": l.line_total,
            })).collect::<Vec<_>>(),
            "subtotal": self.subtotal,
            "platformFeeBps": self.fee_bps,
            "platformFee": self.platform_fee,
            "buyerTotal": self.buyer_total,
            "dispensaryReceives": self.dispensary_receives,
            "totalThcMg": self.total_thc_mg,
        })
    }
}

// ===========================================================================
// Directory loading + local discovery
// ===========================================================================

/// Load the operator-curated directory from disk. Missing/invalid ⇒ empty.
/// Every stored string field is sanitized on load (defense in depth).
pub fn load_directory() -> Vec<Dispensary> {
    let raw = match fs::read_to_string(directory_path()) {
        Ok(s) => s,
        Err(_) => return demo_directory(), // demo only when env-enabled; see below
    };
    let mut list: Vec<Dispensary> = serde_json::from_str(&raw).unwrap_or_default();
    for d in &mut list {
        sanitize_dispensary(d);
    }
    list
}

fn sanitize_dispensary(d: &mut Dispensary) {
    d.name = clean_field(&d.name, 120);
    d.ocm_license = clean_field(&d.ocm_license, 64);
    d.city = clean_field(&d.city, 80);
    d.state = clean_field(&d.state, 2).to_ascii_uppercase();
    if d.state.is_empty() {
        d.state = default_state();
    }
    d.payout_block = clean_field(&d.payout_block, 128);
    for p in &mut d.products {
        p.name = clean_field(&p.name, 120);
    }
}

// ---------------------------------------------------------------------------
// Fee-sweep treasury (shared with the non-custodial swap). The per-chain
// platform-fee destination is the SAME committed map the escrow swap uses:
// `services/escrow-swap/treasury.json`. The platform never holds the fee — the
// payment intent routes it straight to the chain's treasury address. Absent /
// unparseable ⇒ no address ⇒ the quote fails closed (no placeholder payout).
// Override with BLOCKLE_MARKET_TREASURY (inline JSON) or
// BLOCKLE_MARKET_TREASURY_FILE / ESCROW_TREASURY_FILE (path).
// ---------------------------------------------------------------------------
pub fn treasury_map() -> serde_json::Map<String, Value> {
    if let Ok(inline) = std::env::var("BLOCKLE_MARKET_TREASURY") {
        if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(&inline) {
            return m;
        }
    }
    let candidates = [
        std::env::var("BLOCKLE_MARKET_TREASURY_FILE").ok(),
        std::env::var("ESCROW_TREASURY_FILE").ok(),
        Some("services/escrow-swap/treasury.json".to_string()),
        Some("/opt/blockle/escrow-swap/treasury.json".to_string()),
    ];
    for c in candidates.into_iter().flatten() {
        if c.trim().is_empty() {
            continue;
        }
        if let Ok(s) = fs::read_to_string(&c) {
            if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(&s) {
                return m;
            }
        }
    }
    serde_json::Map::new()
}

/// The platform fee-sweep address for a currency's chain, from [`treasury_map`].
/// `None` ⇒ no configured destination (caller must fail closed).
pub fn treasury_address(currency: Currency) -> Option<String> {
    treasury_map()
        .get(currency.treasury_chain())
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// A clearly-labeled SAMPLE directory, returned ONLY when
/// `BLOCKLE_MARKETPLACE_DEMO=1` and no real directory file exists. Keeps the
/// public default an honest empty state while letting the UI be demonstrated
/// locally. The OCM numbers below are obviously-fake placeholders.
pub fn demo_directory() -> Vec<Dispensary> {
    if std::env::var("BLOCKLE_MARKETPLACE_DEMO").ok().as_deref() != Some("1") {
        return Vec::new();
    }
    vec![
        Dispensary {
            id: "sample-northstar".into(),
            name: "SAMPLE — North Star Dispensary".into(),
            ocm_license: "MN-OCM-SAMPLE-0001".into(),
            license_status: LicenseStatus::Verified,
            city: "Minneapolis".into(),
            state: "MN".into(),
            on_subscription: false,
            lat: 44.9778,
            lng: -93.2650,
            delivery_radius_mi: 12.0,
            fulfillment: vec![Fulfillment::Delivery, Fulfillment::Pickup],
            payout_block: "block1sampledispensarypayoutaddressnorthstar".into(),
            products: vec![
                Product {
                    id: "ns-flower-1".into(),
                    name: "Sunrise OG — 3.5g".into(),
                    category: Category::Flower,
                    price_block: Some(4_200_000_000),
                    price_zkas: Some(1_800_000_000),
                    price_zec: None,
                    thc_mg: 735,
                    cbd_mg: 12,
                    net_weight_mg: 3_500,
                    lab_tested: true,
                },
                Product {
                    id: "ns-edible-1".into(),
                    name: "Citrus Gummies — 10 × 5mg".into(),
                    category: Category::Edible,
                    price_block: Some(1_500_000_000),
                    price_zkas: Some(640_000_000),
                    price_zec: Some(120_000_000),
                    thc_mg: 50,
                    cbd_mg: 0,
                    net_weight_mg: 20_000,
                    lab_tested: true,
                },
            ],
        },
        Dispensary {
            id: "sample-lakeside".into(),
            name: "SAMPLE — Lakeside Cannabis Co.".into(),
            ocm_license: "MN-OCM-SAMPLE-0002".into(),
            license_status: LicenseStatus::Verified,
            city: "Saint Paul".into(),
            state: "MN".into(),
            on_subscription: false,
            lat: 44.9537,
            lng: -93.0900,
            delivery_radius_mi: 8.0,
            fulfillment: vec![Fulfillment::Pickup],
            payout_block: "block1sampledispensarypayoutaddresslakeside".into(),
            products: vec![Product {
                id: "lk-conc-1".into(),
                name: "Live Rosin — 1g".into(),
                category: Category::Concentrate,
                price_block: Some(6_000_000_000),
                price_zkas: Some(2_560_000_000),
                price_zec: None,
                thc_mg: 780,
                cbd_mg: 5,
                net_weight_mg: 1_000,
                lab_tested: true,
            }],
        },
    ]
}

/// Haversine distance in miles between two lat/lng points.
pub fn distance_mi(lat1: f64, lng1: f64, lat2: f64, lng2: f64) -> f64 {
    let r = 3958.8_f64; // earth radius, miles
    let (p1, p2) = (lat1.to_radians(), lat2.to_radians());
    let dlat = (lat2 - lat1).to_radians();
    let dlng = (lng2 - lng1).to_radians();
    let a = (dlat / 2.0).sin().powi(2) + p1.cos() * p2.cos() * (dlng / 2.0).sin().powi(2);
    2.0 * r * a.sqrt().atan2((1.0 - a).sqrt())
}

/// Whether a dispensary's own delivery-radius circle covers a point — i.e. the
/// store's staff will hand-deliver to that address. Radius is capped at
/// [`MAX_DELIVERY_RADIUS_MI`]; a `0` radius (pickup-only) never covers.
pub fn covers_address(d: &Dispensary, lat: f64, lng: f64) -> bool {
    let radius = d.delivery_radius_mi.min(MAX_DELIVERY_RADIUS_MI);
    radius > 0.0 && distance_mi(lat, lng, d.lat, d.lng) <= radius
}

/// Maximum store-provided delivery radius, miles. Deliveries are the licensed
/// dispensary's OWN staff (no third-party / gig drivers), so the radius is
/// capped to a realistic same-staff service area.
pub const MAX_DELIVERY_RADIUS_MI: f64 = 30.0;

/// Filters for the public directory view.
#[derive(Debug, Clone, Default)]
pub struct DirectoryFilter {
    /// `(lat, lng, user_radius_mi)`. `user_radius_mi == 0` ⇒ no user cap.
    pub near: Option<(f64, f64, f64)>,
    /// When set with `near`, keep ONLY stores whose own delivery radius covers
    /// the point ("SHOP LOCAL" — stores that can deliver to this address).
    pub cover_only: bool,
    /// When set, keep ONLY stores that price products in this shielded currency
    /// ("filter by accepted crypto").
    pub accept: Option<Currency>,
}

/// Public directory view: verified-licensed, legal-state only. Honors the
/// local-discovery, delivery-coverage, and accepted-crypto filters. Prices /
/// potency come from the server catalog. Nothing un-sellable is ever emitted.
pub fn directory_json(near: Option<(f64, f64, f64)>) -> Value {
    directory_json_filtered(&DirectoryFilter { near, ..Default::default() })
}

pub fn directory_json_filtered(f: &DirectoryFilter) -> Value {
    let list = load_directory();
    let mut out: Vec<Value> = Vec::new();
    for d in &list {
        if !d.sellable() {
            continue; // licensed-only + legal-state guardrail
        }
        if let Some(cur) = f.accept {
            if !d.accepted_currencies().contains(&cur) {
                continue; // accepted-crypto filter
            }
        }
        let dist = f.near.map(|(lat, lng, _)| distance_mi(lat, lng, d.lat, d.lng));
        if let Some((lat, lng, radius)) = f.near {
            let dm = dist.unwrap_or(f64::MAX);
            if radius > 0.0 && dm > radius {
                continue; // outside the shopper's chosen radius
            }
            if f.cover_only && !covers_address(d, lat, lng) {
                continue; // store does not deliver to this address
            }
        }
        let accepted: Vec<&str> = d
            .accepted_currencies()
            .iter()
            .map(|c| c.as_str())
            .collect();
        let covers = match f.near {
            Some((lat, lng, _)) => Some(covers_address(d, lat, lng)),
            None => None,
        };
        out.push(json!({
            "id": d.id,
            "name": d.name,
            "ocmLicense": d.ocm_license,
            "licensed": true,
            "city": d.city,
            "state": d.state,
            "category": "cannabis",
            "lat": d.lat,
            "lng": d.lng,
            "distanceMi": dist,
            "deliveryRadiusMi": d.delivery_radius_mi.min(MAX_DELIVERY_RADIUS_MI),
            "coversAddress": covers,
            "acceptedCrypto": accepted,
            "fulfillment": d.fulfillment.iter().map(|f| match f {
                Fulfillment::Delivery => "delivery",
                Fulfillment::Pickup => "pickup",
            }).collect::<Vec<_>>(),
            "products": d.products.iter().map(|p| json!({
                "id": p.id,
                "name": p.name,
                "category": p.category.as_str(),
                "priceBlock": p.price_block,
                "priceZkas": p.price_zkas,
                "priceZec": p.price_zec,
                "thcMg": p.thc_mg,
                "cbdMg": p.cbd_mg,
                "netWeightMg": p.net_weight_mg,
                "labTested": p.lab_tested,
            })).collect::<Vec<_>>(),
        }));
    }
    // sort nearest-first when a location was given
    if f.near.is_some() {
        out.sort_by(|a, b| {
            let da = a.get("distanceMi").and_then(|v| v.as_f64()).unwrap_or(f64::MAX);
            let db = b.get("distanceMi").and_then(|v| v.as_f64()).unwrap_or(f64::MAX);
            da.partial_cmp(&db).unwrap_or(std::cmp::Ordering::Equal)
        });
    }
    json!({ "count": out.len(), "dispensaries": out })
}

// ===========================================================================
// JSON API glue (called from biz.rs route())
// ===========================================================================

fn parse_lines(body: &Value) -> Vec<LineRequest> {
    body.get("items")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|it| {
                    // NOTE: we deliberately read ONLY product id + qty. Any
                    // price/amount a client puts here is ignored.
                    let id = it.get("productId").and_then(|v| v.as_str())?.to_string();
                    let qty = it.get("qty").and_then(|v| v.as_u64()).unwrap_or(0);
                    Some(LineRequest { product_id: id, qty })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// POST /api/market/quote → server-priced quote or a typed error.
/// `age_verified` is derived by the caller from a verified attestation.
pub fn quote_response(body: &Value, age_verified: bool) -> (u16, Value) {
    let disp_id = body.get("dispensaryId").and_then(|v| v.as_str()).unwrap_or("");
    let currency = match Currency::parse(body.get("currency").and_then(|v| v.as_str()).unwrap_or("")) {
        Some(c) => c,
        None => {
            let e = QuoteError::UnknownCurrency;
            return (400, json!({ "error": e.code(), "message": e.message() }));
        }
    };
    let fulfillment = match body.get("fulfillment").and_then(|v| v.as_str()).unwrap_or("") {
        "delivery" => Fulfillment::Delivery,
        "pickup" => Fulfillment::Pickup,
        _ => {
            return (
                400,
                json!({ "error": "bad_fulfillment", "message": "fulfillment must be 'delivery' or 'pickup'" }),
            )
        }
    };
    let dir = load_directory();
    let disp = match dir.iter().find(|d| d.id == disp_id) {
        Some(d) => d,
        None => {
            let e = QuoteError::DispensaryNotFound;
            return (404, json!({ "error": e.code(), "message": e.message() }));
        }
    };
    // Cannabis is shielded-only; the per-order fee is resolved server-side from
    // the dispensary's state (+ subscription), never asserted by the client.
    let fee_bps = match cannabis_per_order_fee_bps(&disp.state, disp.on_subscription) {
        Ok(bps) => bps,
        Err(FeePlanError::NotLegal) => {
            let e = QuoteError::CannabisNotLegal;
            return (403, json!({ "error": e.code(), "message": e.message() }));
        }
        Err(FeePlanError::SubscriptionRequired) => {
            let e = QuoteError::SubscriptionRequired;
            return (403, json!({ "error": e.code(), "message": e.message() }));
        }
    };
    // Fail-closed: refuse to quote a fee we cannot sweep to a real treasury.
    let platform_payout = match treasury_address(currency) {
        Some(a) => a,
        None => {
            let e = QuoteError::NoTreasury;
            return (503, json!({ "error": e.code(), "message": e.message() }));
        }
    };
    let lines = parse_lines(body);
    match build_quote_ex(disp, currency, fulfillment, &lines, age_verified, fee_bps, true) {
        Ok(q) => {
            let intent = q.to_payment_intent(&platform_payout, &disp.payout_block);
            let mut v = q.to_json();
            v["paymentIntent"] = intent;
            v["state"] = json!(disp.state);
            (200, v)
        }
        Err(e) => {
            let code = match e {
                QuoteError::AgeNotVerified => 403,
                QuoteError::DispensaryNotFound => 404,
                _ => 400,
            };
            (code, json!({ "error": e.code(), "message": e.message() }))
        }
    }
}

/// GET /api/market/state/{code} → whether the cannabis category may be shown in
/// a state and the resolved platform-fee model. The client uses this for the
/// device-state gate (fail-closed: unknown ⇒ not available).
pub fn state_info_json(code: &str) -> Value {
    match state_policy(code) {
        None => json!({
            "state": code.trim().to_ascii_uppercase(),
            "cannabisAvailable": false,
            "known": false,
        }),
        Some(p) => json!({
            "state": code.trim().to_ascii_uppercase(),
            "known": true,
            "cannabisAvailable": p.legal_adult_use,
            "maxPlatformFeePct": p.max_platform_fee_pct,
            "subscriptionOnly": p.legal_adult_use && p.max_platform_fee_pct == 0,
            "subscriptionUsdMonthly": CANNABIS_SUBSCRIPTION_CENTS_MONTHLY / 100,
        }),
    }
}

// ===========================================================================
// Page rendering (server-side HTML — wrapped by biz.rs page_shell_seo)
// ===========================================================================

pub const PAGE_TITLE: &str = "Cannabis Marketplace";
pub const PAGE_DESC: &str =
    "Blockle Market — a licensed adult-use cannabis delivery & pickup marketplace, shown only where adult-use is legal. 21+ only. Pay privately in a shielded asset (ZKAS or ZEC).";

/// The page body (inner HTML). biz.rs wraps this in the site shell.
pub fn page_body() -> String {
    // Static, trusted markup only. All dynamic/merchant content is fetched from
    // the JSON API and rendered client-side through esc() (never innerHTML raw).
    format!(
        r##"
<style>
  .mkt-wrap{{max-width:1000px}}
  .mkt-gate{{position:fixed;inset:0;z-index:200;background:rgba(6,7,10,.86);
    backdrop-filter:blur(8px);display:flex;align-items:center;justify-content:center;padding:1rem}}
  .mkt-gate .box{{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);
    max-width:460px;width:100%;padding:1.8rem 1.6rem;box-shadow:0 24px 70px rgba(0,0,0,.5)}}
  .mkt-gate h2{{margin:.2rem 0 .6rem;border:none;padding:0;font-size:1.3rem}}
  .mkt-gate .lede{{color:var(--ink2);font-size:.92rem;margin:0 0 1rem}}
  .mkt-gate label{{display:flex;gap:.55rem;align-items:flex-start;font-size:.88rem;color:var(--ink2);margin:.9rem 0}}
  .mkt-gate .err{{color:var(--crit);font-size:.85rem;min-height:1.1em;margin-top:.5rem}}
  .mkt-gate .fine{{color:var(--muted);font-size:.74rem;margin-top:1rem;line-height:1.5}}
  .mkt-hidden{{display:none !important}}
  .disp-grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(280px,1fr));gap:1rem;margin:1.2rem 0}}
  .disp{{background:var(--surface);border:1px solid var(--border);border-radius:var(--r);padding:1.1rem 1.2rem}}
  .disp h3{{margin:.1rem 0 .3rem;font-size:1.05rem}}
  .disp .lic{{font-family:var(--mono);font-size:.74rem;color:var(--muted)}}
  .prod{{display:flex;justify-content:space-between;gap:.6rem;align-items:baseline;
    padding:.5rem 0;border-top:1px solid var(--border)}}
  .prod .nm{{font-size:.9rem}}
  .prod .pot{{color:var(--muted);font-size:.74rem}}
  .prod .pr{{font-family:var(--mono);font-size:.82rem;white-space:nowrap}}
  .qty{{width:3.4rem;text-align:right}}
  .cart-bar{{position:sticky;bottom:0;background:var(--surface2);border:1px solid var(--border);
    border-radius:var(--r);padding:1rem 1.2rem;margin-top:1.4rem;display:flex;flex-wrap:wrap;
    gap:1rem;align-items:center;justify-content:space-between}}
  .cart-bar .totals{{font-size:.86rem;color:var(--ink2)}}
  .cart-bar .totals b{{color:var(--ink)}}
  .empty{{text-align:center;color:var(--muted);padding:3rem 1rem;border:1px dashed var(--border2);
    border-radius:var(--r);margin:1.4rem 0}}
</style>

<!-- 21+ age / identity gate — blocks the page until verified. -->
<div class="mkt-gate" id="mkt-gate" role="dialog" aria-modal="true" aria-labelledby="mkt-gate-h">
  <div class="box">
    <h2 id="mkt-gate-h">Verify you are 21 or older</h2>
    <p class="lede">Adult-use cannabis is legal in Minnesota for adults <b>21 and older</b>.
      To browse or order you must verify your age by signing a challenge with your Blockle
      wallet. You cannot order until this is complete.</p>
    <label><input type="checkbox" id="chk-21">
      <span>I am 21 years of age or older and the information I provide is truthful.</span></label>
    <label><input type="checkbox" id="chk-mn">
      <span>I am located in Minnesota and will take delivery or pickup in Minnesota.</span></label>
    <div style="margin-top:1rem;display:flex;gap:.6rem;flex-wrap:wrap">
      <input id="gate-addr" placeholder="Your Blockle address (block1…)" style="flex:1;min-width:14rem">
      <button class="btn primary" id="gate-go" type="button">Sign &amp; verify</button>
    </div>
    <div class="err" id="gate-err" role="alert"></div>
    <p class="fine">Verification signs a one-time, server-issued challenge with your wallet key —
      it proves key ownership and freshness. We do not take custody of funds. Government ID may be
      required at delivery/pickup handoff. This is consumer financial privacy for a lawful purchase,
      not a tool to conceal unlawful activity.</p>
  </div>
</div>

<main-marker class="mkt-wrap mkt-hidden" id="mkt-main">
<div class="hero" style="padding:2rem 0 1rem">
  <span class="badge">Adult-use · 21+ · shielded pay</span>
  <h1 style="margin-top:.6rem">Cannabis, <span class="grad">delivered or ready for pickup</span></h1>
  <p class="lede">Browse <b>licensed</b> dispensaries, order for the store's own hand-delivery or
    in-store pickup, and pay privately in a <b>shielded</b> asset (<b>ZKAS</b> or <b>ZEC</b>).
    Every retailer carries a verified state cannabis license. The platform fee is set by your
    state's rules and is shown before you pay.</p>
</div>

<!-- Category filter — cannabis is ONE category, shown only where adult-use is
     legal in your region (resolved server-side, fail-closed to hidden). -->
<div class="filters" id="cat-row" style="margin-bottom:.4rem" aria-label="categories">
  <span class="sub" style="font-size:.82rem">Category</span>
  <label class="pill ver" style="cursor:pointer"><i></i>
    <input type="radio" name="mkt-cat" value="cannabis" checked
      style="margin:0 .4rem 0 0;width:auto"> Cannabis</label>
  <span class="sub" id="cat-note" style="font-size:.78rem"></span>
</div>

<form class="filters" id="near-form" onsubmit="return false">
  <label class="pill ver" style="cursor:pointer"><i></i>
    <input type="checkbox" id="use-loc" style="margin:0 .4rem 0 0;width:auto"> Near me</label>
  <input id="radius" class="qty" type="number" min="1" max="30" value="15" aria-label="radius miles"
    style="width:5rem"> <span class="sub" style="font-size:.82rem">mi radius</span>
  <label class="pill" style="cursor:pointer">
    <input type="checkbox" id="cover" style="margin:0 .4rem 0 0;width:auto"> Shop local — delivers to me</label>
  <select id="acc-filter" aria-label="filter by accepted crypto">
    <option value="">Accepts any crypto</option>
    <option value="ZKAS">Accepts ZKAS</option>
    <option value="ZEC">Accepts ZEC</option>
  </select>
  <select id="currency" aria-label="payment currency">
    <option value="ZKAS">Pay in ZKAS</option>
    <option value="ZEC">Pay in ZEC</option>
  </select>
</form>

<div id="disp-list" class="disp-grid" aria-live="polite"></div>
<div id="disp-empty" class="empty mkt-hidden">
  <h3 style="margin:0 0 .4rem">No verified dispensaries yet</h3>
  <p style="margin:0">No licensed retailers have been onboarded for these filters yet.
    Only dispensaries with a verified state cannabis license in an adult-use-legal state are listed.</p>
</div>

<div class="cart-bar" id="cart-bar">
  <div class="totals" id="cart-totals">Select products to see a server-priced quote.</div>
  <button class="btn primary" id="checkout" type="button" disabled>Get quote</button>
</div>

<div class="note" style="margin-top:1.6rem">
  <b>Compliance:</b> sales are limited to verified-licensed dispensaries in states where adult-use
  cannabis is legal, and to adults 21+. Deliveries are the dispensary's <b>own staff</b> (no
  third-party drivers) or in-store pickup. Single-transaction limits (2&nbsp;oz flower /
  8&nbsp;g concentrate / 800&nbsp;mg edible THC) are enforced server-side at quote time. The
  platform fee is set by your state's rules (a per-order percentage, or a flat monthly plan where a
  percentage fee is prohibited) and is resolved server-side. Payment is <b>shielded-only</b> and
  non-custodial — the platform never holds your funds and the fee sweeps directly to the chain
  treasury. See <a href="/cannabis/compliance">compliance details</a>.
</div>
</main-marker>

<script>
(function(){{
  var esc=function(s){{return String(s==null?'':s).replace(/[&<>"']/g,function(c){{
    return {{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}}[c];}});}};
  var gate=document.getElementById('mkt-gate');
  var mainEl=document.getElementById('mkt-main');
  var errEl=document.getElementById('gate-err');
  var verified=null;      // {{attestation}} once verified
  var cart={{}};          // productId -> {{qty, disp, product}}
  var catalog=[];

  function fmtAmt(base, cur){{
    if(base==null) return '—';
    var whole=base/1e8;
    return whole.toLocaleString(undefined,{{maximumFractionDigits:4}})+' '+cur;
  }}

  // ---- age gate ----
  async function doVerify(){{
    errEl.textContent='';
    var addr=(document.getElementById('gate-addr').value||'').trim();
    if(!document.getElementById('chk-21').checked||!document.getElementById('chk-mn').checked){{
      errEl.textContent='Please confirm both statements.';return;}}
    if(!addr){{errEl.textContent='Enter your Blockle address.';return;}}
    try{{
      var ch=await fetch('/api/market/challenge',{{method:'POST',headers:{{'content-type':'application/json'}},
        body:JSON.stringify({{address:addr}})}}).then(function(r){{return r.json();}});
      if(ch.error){{errEl.textContent=ch.message||'Verification unavailable.';return;}}
      // Sign the challenge with the wallet. The wallet bridge (window.blockle)
      // performs the ML-DSA signature; we never see the key.
      var sig='';
      if(window.blockle&&window.blockle.signMessage){{
        sig=await window.blockle.signMessage(ch.challenge);
      }}
      if(!sig){{errEl.textContent='A connected Blockle wallet is required to sign the challenge.';return;}}
      var att={{address:ch.address,nonce:ch.nonce,issued:ch.issued,expires:ch.expires,mac:ch.mac,
        signature:sig,signed_address:addr,over_21:true}};
      var res=await fetch('/api/market/verify',{{method:'POST',headers:{{'content-type':'application/json'}},
        body:JSON.stringify(att)}}).then(function(r){{return r.json();}});
      if(!res.verified){{errEl.textContent=res.message||'Verification failed.';return;}}
      verified=att;
      gate.classList.add('mkt-hidden');
      mainEl.classList.remove('mkt-hidden');
      loadDirectory();
    }}catch(e){{errEl.textContent='Verification error — please try again.';}}
  }}
  document.getElementById('gate-go').addEventListener('click',doVerify);

  function priceOf(p, cur){{
    if(cur==='ZEC') return p.priceZec;
    if(cur==='ZKAS') return p.priceZkas;
    return p.priceBlock;
  }}

  // ---- directory ----
  async function loadDirectory(){{
    var params=[];
    var acc=document.getElementById('acc-filter').value;
    if(acc) params.push('accept='+encodeURIComponent(acc));
    var useLoc=document.getElementById('use-loc').checked;
    var cover=document.getElementById('cover').checked;
    if((useLoc||cover)&&navigator.geolocation){{
      await new Promise(function(resolve){{
        navigator.geolocation.getCurrentPosition(function(pos){{
          params.push('lat='+pos.coords.latitude,'lng='+pos.coords.longitude);
          if(useLoc) params.push('radius='+(document.getElementById('radius').value||15));
          if(cover) params.push('cover=1');
          resolve();
        }},function(){{resolve();}},{{timeout:6000}});
      }});
    }}
    var url='/api/market/directory'+(params.length?('?'+params.join('&')):'');
    var data=await fetch(url).then(function(r){{return r.json();}}).catch(function(){{return {{dispensaries:[]}};}});
    catalog=data.dispensaries||[];
    // Category note reflects the states these verified-licensed stores operate
    // in — the server only ever returns stores from adult-use-legal states.
    var note=document.getElementById('cat-note');
    var states={{}};catalog.forEach(function(d){{if(d.state)states[d.state]=1;}});
    var keys=Object.keys(states);
    note.textContent=keys.length?('Legal in '+keys.join(', ')):'';
    render();
  }}
  document.getElementById('use-loc').addEventListener('change',loadDirectory);
  document.getElementById('cover').addEventListener('change',loadDirectory);
  document.getElementById('acc-filter').addEventListener('change',loadDirectory);
  document.getElementById('radius').addEventListener('change',function(){{
    if(document.getElementById('use-loc').checked)loadDirectory();}});

  function render(){{
    var list=document.getElementById('disp-list');
    var empty=document.getElementById('disp-empty');
    list.innerHTML='';
    if(!catalog.length){{empty.classList.remove('mkt-hidden');updateCart();return;}}
    empty.classList.add('mkt-hidden');
    var cur=document.getElementById('currency').value;
    catalog.forEach(function(d){{
      var card=document.createElement('div');card.className='disp';
      var ff=(d.fulfillment||[]).map(function(f){{return f==='delivery'?'Delivery':'Pickup';}}).join(' · ');
      var dist=d.distanceMi!=null?(' · '+d.distanceMi.toFixed(1)+' mi'):'';
      var deliv=d.coversAddress===true?' · <span style="color:var(--acc,#4d8bff)">delivers to you</span>':'';
      var acc=(d.acceptedCrypto||[]).join(' · ');
      var h='<h3>'+esc(d.name)+'</h3>'
        +'<div class="lic">'+esc(d.state||'')+' OCM '+esc(d.ocmLicense)+'</div>'
        +'<div class="sub" style="font-size:.8rem;margin:.3rem 0 .3rem">'+esc(d.city)+dist+' · '+esc(ff)+deliv+'</div>'
        +'<div class="sub" style="font-size:.74rem;margin:0 0 .6rem;color:var(--muted)">Accepts '+esc(acc||'—')+'</div>';
      (d.products||[]).forEach(function(p){{
        var price=priceOf(p,cur);
        var key=d.id+'::'+p.id;
        h+='<div class="prod"><div><div class="nm">'+esc(p.name)+'</div>'
          +'<div class="pot">'+esc(p.category)+' · THC '+(p.thcMg||0)+'mg · CBD '+(p.cbdMg||0)+'mg'
          +(p.labTested?' · lab-tested':' · <span style="color:var(--crit)">no COA</span>')+'</div></div>'
          +'<div style="text-align:right"><div class="pr">'+fmtAmt(price,cur)+'</div>'
          +'<input class="qty" type="number" min="0" max="99" value="0" data-key="'+esc(key)+'" '
          +(price==null||!p.labTested?'disabled ':'')+'aria-label="quantity '+esc(p.name)+'"></div></div>';
      }});
      list.appendChild(card);card.innerHTML=h;
      card.querySelectorAll('input.qty').forEach(function(inp){{
        inp.addEventListener('input',function(){{
          var key=inp.getAttribute('data-key');
          var q=Math.max(0,Math.min(99,parseInt(inp.value||'0',10)||0));
          var parts=key.split('::');
          if(q>0){{cart[key]={{dispId:parts[0],productId:parts[1],qty:q}};}}else{{delete cart[key];}}
          updateCart();
        }});
      }});
    }});
    updateCart();
  }}
  document.getElementById('currency').addEventListener('change',render);

  // ---- cart / quote (server-priced) ----
  function groupByDisp(){{
    var g={{}};Object.keys(cart).forEach(function(k){{var c=cart[k];(g[c.dispId]=g[c.dispId]||[]).push(c);}});return g;}}
  function updateCart(){{
    var btn=document.getElementById('checkout');
    var n=Object.keys(cart).length;
    var g=groupByDisp();
    var multi=Object.keys(g).length>1;
    btn.disabled=(n===0||multi);
    var t=document.getElementById('cart-totals');
    if(n===0){{t.textContent='Select products to see a server-priced quote.';return;}}
    if(multi){{t.innerHTML='<span style="color:var(--warn)">One dispensary per order — remove items from the others.</span>';return;}}
    t.textContent=n+' item type'+(n>1?'s':'')+' selected — get a server-priced quote with the 10% fee.';
  }}
  document.getElementById('checkout').addEventListener('click',async function(){{
    var g=groupByDisp();var dispId=Object.keys(g)[0];if(!dispId)return;
    var items=g[dispId].map(function(c){{return {{productId:c.productId,qty:c.qty}};}});
    var disp=catalog.find(function(d){{return d.id===dispId;}})||{{}};
    var ff=(disp.fulfillment||[]).indexOf('delivery')>=0?'delivery':'pickup';
    var payload={{dispensaryId:dispId,currency:document.getElementById('currency').value,
      fulfillment:ff,items:items,attestation:verified}};
    var res=await fetch('/api/market/quote',{{method:'POST',headers:{{'content-type':'application/json'}},
      body:JSON.stringify(payload)}}).then(function(r){{return r.json();}}).catch(function(){{return {{error:'network'}};}});
    var t=document.getElementById('cart-totals');
    if(res.error){{t.innerHTML='<span style="color:var(--crit)">'+esc(res.message||res.error)+'</span>';return;}}
    var cur=res.currency;
    var pct=((res.platformFeeBps||0)/100);
    var feeLbl=pct>0?('platform fee ('+pct+'%)'):'platform fee (subscription plan — 0% per order)';
    t.innerHTML='Subtotal <b>'+fmtAmt(res.subtotal,cur)+'</b> · '+feeLbl+' <b>'
      +fmtAmt(res.platformFee,cur)+'</b> · <b>you pay '+fmtAmt(res.buyerTotal,cur)+'</b>'
      +' <span class="sub" style="font-size:.78rem">(total THC '+(res.totalThcMg||0)+'mg)</span>';
    // A real checkout would hand res.paymentIntent to the wallet Send flow here.
  }});
}})();
</script>
"##
    )
    .replace("<main-marker", "<div")
    .replace("</main-marker>", "</div>")
}

// ===========================================================================
// Tests — fee math, statutory limits, and the 21+ age gate.
// ===========================================================================
#[cfg(test)]
mod tests {
    use super::*;

    const SECRET: &[u8] = b"test-secret-not-a-real-key";

    fn product(id: &str, cat: Category, price: u64, thc: u64, wt: u64) -> Product {
        Product {
            id: id.into(),
            name: format!("Product {id}"),
            category: cat,
            price_block: Some(price),
            price_zkas: Some(price / 2),
            price_zec: Some(price / 4),
            thc_mg: thc,
            cbd_mg: 0,
            net_weight_mg: wt,
            lab_tested: true,
        }
    }

    fn disp_with(products: Vec<Product>) -> Dispensary {
        Dispensary {
            id: "d1".into(),
            name: "Test Dispensary".into(),
            ocm_license: "MN-OCM-000123".into(),
            license_status: LicenseStatus::Verified,
            city: "Minneapolis".into(),
            state: "MN".into(),
            on_subscription: false,
            lat: 44.98,
            lng: -93.27,
            delivery_radius_mi: 10.0,
            fulfillment: vec![Fulfillment::Delivery, Fulfillment::Pickup],
            payout_block: "block1payout".into(),
            products,
        }
    }

    // ---- fee math ----

    #[test]
    fn fee_is_ten_percent() {
        assert_eq!(platform_fee(1000), 100);
        assert_eq!(platform_fee(0), 0);
        assert_eq!(platform_fee(100_000_000), 10_000_000); // 1 BLOCK -> 0.1 BLOCK
    }

    #[test]
    fn fee_floors_fractional_base_units() {
        // 95 * 1000 / 10000 = 9.5 -> floors to 9
        assert_eq!(platform_fee(95), 9);
        // 199 * 0.10 = 19.9 -> 19
        assert_eq!(platform_fee(199), 19);
    }

    #[test]
    fn fee_no_overflow_at_large_subtotal() {
        let big = u64::MAX / 2;
        // Must not panic; widened to u128 internally.
        let f = platform_fee(big);
        assert_eq!(f, ((big as u128 * 1000) / 10_000) as u64);
    }

    #[test]
    fn quote_totals_add_up() {
        let d = disp_with(vec![
            product("a", Category::Edible, 1_500_000_000, 50, 20_000),
            product("b", Category::Topical, 500_000_000, 0, 0),
        ]);
        let lines = vec![
            LineRequest { product_id: "a".into(), qty: 2 }, // 3_000_000_000
            LineRequest { product_id: "b".into(), qty: 1 }, //   500_000_000
        ];
        let q = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).unwrap();
        assert_eq!(q.subtotal, 3_500_000_000);
        assert_eq!(q.platform_fee, 350_000_000); // 10%
        assert_eq!(q.buyer_total, 3_850_000_000);
        assert_eq!(q.dispensary_receives, q.subtotal);
        assert_eq!(q.buyer_total, q.subtotal + q.platform_fee);
        assert_eq!(q.total_thc_mg, 100); // 2 x 50mg
    }

    #[test]
    fn quote_uses_server_price_only_qty_and_id_from_request() {
        // The LineRequest type has no price field; a client cannot inject one.
        // Confirm the quote reflects the catalog price, not any client value.
        let d = disp_with(vec![product("a", Category::Flower, 4_200_000_000, 100, 1_000)]);
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        let q = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).unwrap();
        assert_eq!(q.subtotal, 4_200_000_000);
    }

    #[test]
    fn quote_zkas_uses_zkas_price() {
        let d = disp_with(vec![product("a", Category::Flower, 4_000_000_000, 100, 1_000)]);
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        let q = build_quote(&d, Currency::Zkas, Fulfillment::Pickup, &lines, true).unwrap();
        assert_eq!(q.subtotal, 2_000_000_000); // price_zkas = price/2 in helper
    }

    // ---- client-asserted price is ignored (money-safety regression guard) ----

    #[test]
    fn parse_lines_reads_only_id_and_qty_ignoring_client_price() {
        // A malicious client includes "price"/"unitPrice"/"lineTotal". The
        // parser must read ONLY productId + qty. This is the 49,918-BLOCK bug
        // class (a client-asserted price) — do not regress.
        let body = serde_json::json!({
            "items": [{ "productId": "p1", "qty": 2, "price": 1, "unitPrice": 1, "lineTotal": 1 }]
        });
        let lines = parse_lines(&body);
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0].product_id, "p1");
        assert_eq!(lines[0].qty, 2);
        // LineRequest has no price field at all — there is nothing to inject.
    }

    // ---- statutory limits ----

    #[test]
    fn rejects_over_flower_limit() {
        // 20g per unit x 3 = 60g > 56.7g cap
        let d = disp_with(vec![product("f", Category::Flower, 1, 0, 20_000)]);
        let lines = vec![LineRequest { product_id: "f".into(), qty: 3 }];
        let err = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).unwrap_err();
        assert!(matches!(err, QuoteError::OverLimit(ref c, _, _) if c == "flower"));
    }

    #[test]
    fn rejects_over_edible_thc_limit() {
        let d = disp_with(vec![product("e", Category::Edible, 1, 500, 0)]);
        let lines = vec![LineRequest { product_id: "e".into(), qty: 2 }]; // 1000mg > 800
        let err = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).unwrap_err();
        assert!(matches!(err, QuoteError::OverLimit(ref c, _, _) if c == "edible-THC"));
    }

    #[test]
    fn allows_at_exactly_the_limit() {
        let d = disp_with(vec![product("e", Category::Edible, 100, MAX_EDIBLE_THC_MG, 0)]);
        let lines = vec![LineRequest { product_id: "e".into(), qty: 1 }];
        assert!(build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).is_ok());
    }

    #[test]
    fn rejects_unlabeled_product() {
        let mut p = product("x", Category::Flower, 100, 0, 100);
        p.lab_tested = false;
        let d = disp_with(vec![p]);
        let lines = vec![LineRequest { product_id: "x".into(), qty: 1 }];
        let err = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).unwrap_err();
        assert!(matches!(err, QuoteError::ProductNotLabTested(_)));
    }

    #[test]
    fn rejects_unlicensed_dispensary() {
        let mut d = disp_with(vec![product("a", Category::Flower, 100, 0, 100)]);
        d.license_status = LicenseStatus::Pending;
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        let err = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, true).unwrap_err();
        assert_eq!(err, QuoteError::DispensaryNotSellable);
    }

    #[test]
    fn rejects_unavailable_fulfillment() {
        let mut d = disp_with(vec![product("a", Category::Flower, 100, 0, 100)]);
        d.fulfillment = vec![Fulfillment::Pickup];
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        let err = build_quote(&d, Currency::Block, Fulfillment::Delivery, &lines, true).unwrap_err();
        assert_eq!(err, QuoteError::FulfillmentUnavailable);
    }

    // ---- age gate ----

    #[test]
    fn age_gate_blocks_order_when_unverified() {
        let d = disp_with(vec![product("a", Category::Flower, 100, 0, 100)]);
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        // age_verified = false must refuse BEFORE anything else.
        let err = build_quote(&d, Currency::Block, Fulfillment::Pickup, &lines, false).unwrap_err();
        assert_eq!(err, QuoteError::AgeNotVerified);
    }

    fn attest_from(ch: &AgeChallenge, sig: &str, over21: bool) -> AgeAttestation {
        AgeAttestation {
            address: ch.address.clone(),
            nonce: ch.nonce.clone(),
            issued: ch.issued,
            expires: ch.expires,
            mac: ch.mac.clone(),
            signature: sig.into(),
            signed_address: ch.address.clone(),
            over_21: over21,
        }
    }

    #[test]
    fn age_gate_accepts_valid_fresh_attestation() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "nonce-123", now);
        let att = attest_from(&ch, "deadbeefsig", true);
        assert_eq!(
            verify_attestation(Some(SECRET), &att, now + 60),
            AgeVerdict::Verified
        );
    }

    #[test]
    fn age_gate_fail_closed_without_secret() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let att = attest_from(&ch, "sig", true);
        assert_eq!(verify_attestation(None, &att, now), AgeVerdict::Unavailable);
        assert_eq!(verify_attestation(Some(&[]), &att, now), AgeVerdict::Unavailable);
    }

    #[test]
    fn age_gate_rejects_tampered_mac() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let mut att = attest_from(&ch, "sig", true);
        // Flip the claimed address but keep the old mac.
        att.address = "block1evil".into();
        att.signed_address = "block1evil".into();
        assert_eq!(verify_attestation(Some(SECRET), &att, now), AgeVerdict::BadMac);
    }

    #[test]
    fn age_gate_rejects_wrong_secret() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let att = attest_from(&ch, "sig", true);
        assert_eq!(
            verify_attestation(Some(b"different-secret"), &att, now),
            AgeVerdict::BadMac
        );
    }

    #[test]
    fn age_gate_rejects_expired() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let att = attest_from(&ch, "sig", true);
        let later = now + CHALLENGE_TTL_SECS + 1;
        assert_eq!(verify_attestation(Some(SECRET), &att, later), AgeVerdict::Expired);
    }

    #[test]
    fn age_gate_rejects_overlong_window() {
        let now = 1_700_000_000u64;
        // Hand-craft a challenge with a too-long TTL but a valid mac for it.
        let issued = now;
        let expires = now + CHALLENGE_MAX_TTL_SECS + 100;
        let mac = mac_hex(SECRET, "block1abc", "n", issued, expires);
        let att = AgeAttestation {
            address: "block1abc".into(),
            nonce: "n".into(),
            issued,
            expires,
            mac,
            signature: "sig".into(),
            signed_address: "block1abc".into(),
            over_21: true,
        };
        assert_eq!(verify_attestation(Some(SECRET), &att, now), AgeVerdict::TtlTooLong);
    }

    #[test]
    fn age_gate_rejects_missing_signature() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let att = attest_from(&ch, "", true);
        assert_eq!(
            verify_attestation(Some(SECRET), &att, now),
            AgeVerdict::MissingSignature
        );
    }

    #[test]
    fn age_gate_rejects_not_21_claim() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let att = attest_from(&ch, "sig", false);
        assert_eq!(
            verify_attestation(Some(SECRET), &att, now),
            AgeVerdict::NotAttested21Plus
        );
    }

    #[test]
    fn age_gate_rejects_address_mismatch() {
        let now = 1_700_000_000u64;
        let ch = issue_challenge(SECRET, "block1abc", "n", now);
        let mut att = attest_from(&ch, "sig", true);
        att.signed_address = "block1someoneelse".into();
        assert_eq!(
            verify_attestation(Some(SECRET), &att, now),
            AgeVerdict::AddressMismatch
        );
    }

    // ---- directory / discovery ----

    #[test]
    fn distance_is_reasonable() {
        // Minneapolis to Saint Paul ~ 9-11 miles.
        let d = distance_mi(44.9778, -93.2650, 44.9537, -93.0900);
        assert!(d > 7.0 && d < 13.0, "got {d}");
    }

    #[test]
    fn esc_html_escapes_all_dangerous_chars() {
        assert_eq!(
            esc_html("<script>alert('x')&\"y\""),
            "&lt;script&gt;alert(&#39;x&#39;)&amp;&quot;y&quot;"
        );
    }

    // ---- per-state cannabis fee + legality ----

    #[test]
    fn state_policy_known_and_unknown() {
        assert!(cannabis_allowed_in("MN"));
        assert!(cannabis_allowed_in("mn")); // case-insensitive
        assert!(cannabis_allowed_in("CA"));
        assert!(!cannabis_allowed_in("TX")); // medical-only
        assert!(!cannabis_allowed_in("ID")); // illegal
        assert!(!cannabis_allowed_in("DC")); // no licensed adult-use retail
        assert!(!cannabis_allowed_in("ZZ")); // unknown ⇒ fail-closed hidden
        assert!(!cannabis_allowed_in("")); // empty ⇒ fail-closed
    }

    #[test]
    fn default_state_ten_percent_fee() {
        // A "default 10" legal state charges 10% = 1000 bps per order.
        assert_eq!(cannabis_per_order_fee_bps("MN", false), Ok(1000));
        assert_eq!(cannabis_per_order_fee_bps("IL", false), Ok(1000));
        assert_eq!(cannabis_per_order_fee_bps("NY", false), Ok(1000));
    }

    #[test]
    fn california_and_mass_are_subscription_only() {
        // Percentage prohibited ⇒ cannot charge a per-order % without subscribing.
        assert_eq!(
            cannabis_per_order_fee_bps("CA", false),
            Err(FeePlanError::SubscriptionRequired)
        );
        assert_eq!(
            cannabis_per_order_fee_bps("MA", false),
            Err(FeePlanError::SubscriptionRequired)
        );
        // On the flat subscription, the per-order fee is 0 — the compliant path.
        assert_eq!(cannabis_per_order_fee_bps("CA", true), Ok(0));
        assert_eq!(cannabis_per_order_fee_bps("MA", true), Ok(0));
    }

    #[test]
    fn subscription_zeroes_per_order_fee_everywhere() {
        assert_eq!(cannabis_per_order_fee_bps("MN", true), Ok(0));
        assert_eq!(cannabis_per_order_fee_bps("CO", true), Ok(0));
    }

    #[test]
    fn illegal_or_unknown_state_has_no_fee_plan() {
        assert_eq!(cannabis_per_order_fee_bps("TX", false), Err(FeePlanError::NotLegal));
        assert_eq!(cannabis_per_order_fee_bps("TX", true), Err(FeePlanError::NotLegal));
        assert_eq!(cannabis_per_order_fee_bps("ZZ", false), Err(FeePlanError::NotLegal));
    }

    #[test]
    fn non_cannabis_flat_ten_percent_constant() {
        // General (non-cannabis) categories: flat 10%.
        assert_eq!(GENERAL_FEE_BPS, 1000);
        assert_eq!(platform_fee_bps(5_000_000_000, GENERAL_FEE_BPS), 500_000_000);
    }

    #[test]
    fn quote_applies_per_state_fee_bps() {
        // At a non-default rate (e.g. a hypothetical 5% cap state) the fee math
        // must follow fee_bps, not the 10% constant.
        let d = disp_with(vec![product("a", Category::Edible, 2_000_000_000, 10, 0)]);
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        let q = build_quote_ex(&d, Currency::Zkas, Fulfillment::Pickup, &lines, true, 500, true)
            .unwrap();
        assert_eq!(q.fee_bps, 500);
        assert_eq!(q.subtotal, 1_000_000_000); // zkas price = price/2
        assert_eq!(q.platform_fee, 50_000_000); // 5% of 1 BLOCK-equiv
    }

    // ---- shielded-only payment guardrail ----

    #[test]
    fn cannabis_requires_shielded_currency() {
        let d = disp_with(vec![product("a", Category::Edible, 1_000_000_000, 10, 0)]);
        let lines = vec![LineRequest { product_id: "a".into(), qty: 1 }];
        // Transparent BLOCK rejected when shielded is required.
        let err = build_quote_ex(&d, Currency::Block, Fulfillment::Pickup, &lines, true, 1000, true)
            .unwrap_err();
        assert_eq!(err, QuoteError::NonShieldedCurrency);
        // ZKAS and ZEC accepted.
        assert!(build_quote_ex(&d, Currency::Zkas, Fulfillment::Pickup, &lines, true, 1000, true).is_ok());
        assert!(build_quote_ex(&d, Currency::Zec, Fulfillment::Pickup, &lines, true, 1000, true).is_ok());
    }

    #[test]
    fn currency_shielded_classification() {
        assert!(Currency::Zkas.is_shielded());
        assert!(Currency::Zec.is_shielded());
        assert!(!Currency::Block.is_shielded()); // transparent until shielded pool wired
    }

    #[test]
    fn accepted_currencies_lists_only_shielded_priced() {
        // Helper product prices BLOCK + ZKAS + ZEC; only the shielded two surface.
        let d = disp_with(vec![product("a", Category::Flower, 1_000, 0, 10)]);
        let acc = d.accepted_currencies();
        assert!(acc.contains(&Currency::Zkas));
        assert!(acc.contains(&Currency::Zec));
        assert!(!acc.contains(&Currency::Block));
    }

    // ---- delivery coverage (store-provided delivery radius) ----

    #[test]
    fn covers_address_within_and_outside_radius() {
        let mut d = disp_with(vec![]);
        d.lat = 44.9778;
        d.lng = -93.2650; // Minneapolis
        d.delivery_radius_mi = 10.0;
        // Saint Paul (~9-10 mi) is on the edge; a point 2 mi away is covered.
        assert!(covers_address(&d, 44.9778, -93.2300)); // ~1.7 mi east
        // Rochester MN (~75 mi) is not covered.
        assert!(!covers_address(&d, 44.0121, -92.4802));
    }

    #[test]
    fn covers_address_pickup_only_store_never_covers() {
        let mut d = disp_with(vec![]);
        d.delivery_radius_mi = 0.0; // pickup only
        assert!(!covers_address(&d, d.lat, d.lng)); // even at its own location
    }

    #[test]
    fn delivery_radius_capped_at_30mi() {
        let mut d = disp_with(vec![]);
        d.lat = 44.9778;
        d.lng = -93.2650;
        d.delivery_radius_mi = 500.0; // over-broad claim
        // A point 40 mi away must NOT be covered despite the inflated radius.
        // (0.6 deg lat ~ 41 mi.)
        assert!(!covers_address(&d, 45.57, -93.2650));
    }

    // ---- treasury fee-sweep resolution ----

    #[test]
    fn treasury_address_resolves_from_inline_env() {
        // Use the inline-JSON override so the test is hermetic.
        std::env::set_var(
            "BLOCKLE_MARKET_TREASURY",
            r#"{"zkas":"zkas:treasurytest","block":"block1treasurytest"}"#,
        );
        assert_eq!(
            treasury_address(Currency::Zkas).as_deref(),
            Some("zkas:treasurytest")
        );
        assert_eq!(
            treasury_address(Currency::Block).as_deref(),
            Some("block1treasurytest")
        );
        // ZEC has no entry ⇒ None ⇒ caller must fail closed.
        assert_eq!(treasury_address(Currency::Zec), None);
        std::env::remove_var("BLOCKLE_MARKET_TREASURY");
    }

    #[test]
    fn state_info_json_fail_closed_for_unknown() {
        let v = state_info_json("ZZ");
        assert_eq!(v["cannabisAvailable"], serde_json::json!(false));
        assert_eq!(v["known"], serde_json::json!(false));
        let ca = state_info_json("CA");
        assert_eq!(ca["cannabisAvailable"], serde_json::json!(true));
        assert_eq!(ca["subscriptionOnly"], serde_json::json!(true));
    }
}
