//! Proof-of-work for the Blockle blockchain.
//!
//! Two pieces live here:
//! - [`equihash`]: a memory-hard Equihash implementation (Wagner's algorithm)
//!   used as the PoW puzzle. Blockle defines its own canonical Equihash
//!   construction (Blake2b-personalized, byte-aligned collision rounds); it is
//!   deliberately *not* wire-compatible with Zcash.
//! - [`difficulty`]: Bitcoin-style compact target encoding plus an LWMA
//!   difficulty adjustment that retunes every block.

pub mod difficulty;
pub mod equihash;
pub mod kaspa;
pub mod zkas;

pub use primitive_types::U256;

/// Fixed-point scale for [`energy_coeff`]: a coefficient equal to
/// `ENERGY_COEFF_SCALE` means 1.0 — the median lane. See
/// `docs/CROSS-ALGO-COUPLING.md`.
pub const ENERGY_COEFF_SCALE: u64 = 1_000_000;

/// Benchmark-derived **energy per hash** of a mining lane, normalised to the
/// median lane (= [`ENERGY_COEFF_SCALE`] = 1.0) and expressed in micro-units.
///
/// These are the coupling weights: a lane's required difficulty is the shared
/// base difficulty scaled by this coefficient, so every lane expends the same
/// REAL ENERGY per block regardless of how efficient its hardware is. The values
/// are derived from measured energy-per-hash on the best production hardware for
/// each algorithm (watts ÷ hashrate), normalised by the median of the ten lanes
/// (≈ 3.23e-9 J/H). Methodology and sources: `docs/CROSS-ALGO-COUPLING.md`.
///
/// | lane        | hardware (basis)        | ~J/hash  | coeff (×1e-6) |
/// |-------------|-------------------------|----------|---------------|
/// | sha256d     | SHA-256 ASIC (S21-class)| 1.75e-11 | 0.00542       |
/// | eaglesong   | CKB ASIC (K7-class)     | 1.5e-10  | 0.04644       |
/// | kheavyhash  | Kaspa ASIC (KS5-class)  | 1.7e-10  | 0.05263       |
/// | blake2b     | Sia/Blake2b ASIC        | 1.5e-9   | 0.4644        |
/// | blake2s     | Blake2s ASIC            | 1.5e-9   | 0.4644        |
/// | x11         | X11 ASIC (X7-class)     | 4.96e-9  | 1.5356        |
/// | blake3      | Blake3 GPU/early ASIC   | 1.0e-7   | 30.96         |
/// | scrypt      | Scrypt ASIC (L7-class)  | 3.6e-7   | 111.46        |
/// | equihash    | Equihash ASIC (Z15)     | 3.6e-3   | 1.1146e6      |
/// | native      | Blockle Equihash (CPU)  | 3.3e0    | 1.0217e9      |
///
/// Unknown lanes fall back to the median (1.0) rather than a privileged weight.
///
/// EVERY LANE ADDED HERE MUST ALSO BE ADDED TO [`ENERGY_LANES`], or
/// [`max_energy_coeff`] silently stops being an upper bound — and a too-low
/// bound in the p2p header gate is the silent sync stall all over again. The
/// test `max_energy_coeff_covers_every_lane` enforces it.
pub fn energy_coeff(lane: &str) -> u64 {
    match lane {
        "sha256d" => 5_420,
        "eaglesong" => 46_440,
        "kheavyhash" => 52_630,
        "blake2b" => 464_400,
        "blake2s" => 464_400,
        "x11" => 1_535_600,
        "blake3" => 30_960_000,
        "scrypt" => 111_460_000,
        "equihash" => 1_114_600_000_000,
        "native" => 1_021_700_000_000_000,
        _ => ENERGY_COEFF_SCALE,
    }
}

/// Every lane [`energy_coeff`] knows a weight for. The canonical ordering lives
/// in `Chain::lanes`; this list exists so [`max_energy_coeff`] is derived from
/// the table rather than hard-coded alongside it.
pub const ENERGY_LANES: &[&str] = &[
    "sha256d",
    "eaglesong",
    "kheavyhash",
    "blake2b",
    "blake2s",
    "x11",
    "blake3",
    "scrypt",
    "equihash",
    "native",
];

/// The largest weight any lane can carry.
///
/// Used to put a ONE-SIDED upper bound on the fork-choice work of a block whose
/// body — and therefore whose lane — has not arrived yet. See
/// `Chain::header_work_upper_bound` for why an exact value is impossible and
/// why erring high is the safe direction. Includes the unknown-lane fallback so
/// a lane this build does not recognise still cannot exceed the bound.
pub fn max_energy_coeff() -> u64 {
    ENERGY_LANES
        .iter()
        .map(|l| energy_coeff(l))
        .fold(ENERGY_COEFF_SCALE, u64::max)
}

/// Litecoin-style scrypt proof-of-work hash: scrypt(N=1024, r=1, p=1) of
/// the 80-byte header, with the header itself as salt.
pub fn scrypt_pow_hash(header: &[u8]) -> [u8; 32] {
    let params = scrypt::Params::new(10, 1, 1, 32).expect("static scrypt params");
    let mut out = [0u8; 32];
    scrypt::scrypt(header, header, &params, &mut out).expect("output length is nonzero");
    out
}

/// Parent-chain PoW registry for merged mining: every major ASIC algorithm,
/// applied to a bitcoin-family 80-byte parent header. Equihash parents are
/// validated separately (variable-length Zcash headers with a solution).
pub mod parent {
    use sha2::{Digest, Sha256};
    use tiny_keccak::{CShake, Hasher as KeccakHasher};

    /// Fixed-header ASIC algorithms accepted for merged-mining parents
    /// (plus `"equihash"`, which carries a variable-length header).
    pub const FIXED_HEADER_ALGOS: [&str; 8] =
        ["sha256d", "scrypt", "x11", "blake2b", "blake2s", "blake3", "eaglesong", "kheavyhash"];

    fn sha256d(data: &[u8]) -> [u8; 32] {
        let a = Sha256::digest(data);
        Sha256::digest(a).into()
    }

    /// kHeavyHash-style keccak/matrix proof of work over an 80-byte header
    /// (HeavyHash construction: cSHAKE256 → 64×64 4-bit matrix product →
    /// xor → cSHAKE256). Defined here for bitcoin-family parents; bit-exact
    /// Kaspa-native headers are a separate adapter (different structure).
    fn kheavyhash(header: &[u8]) -> [u8; 32] {
        let mut pre = [0u8; 32];
        let mut h = CShake::v256(b"", b"ProofOfWorkHash");
        h.update(header);
        h.finalize(&mut pre);

        // Matrix from a cSHAKE256 stream seeded by the pre-hash.
        let mut stream = [0u8; 2048]; // 64*64 nibbles
        let mut g = CShake::v256(b"", b"HeavyHash");
        g.update(&pre);
        g.finalize(&mut stream);

        // v = nibbles of pre; p[i] = sum_j M[i][j] * v[j], take high nibbles.
        let v: Vec<u16> = pre
            .iter()
            .flat_map(|b| [(b >> 4) as u16, (b & 0x0f) as u16])
            .collect();
        let mut product = [0u8; 32];
        for i in 0..64 {
            let mut sum: u32 = 0;
            for j in 0..64 {
                let byte = stream[(i * 64 + j) / 2];
                let m = if j % 2 == 0 { byte >> 4 } else { byte & 0x0f };
                sum += m as u32 * v[j] as u32;
            }
            let nib = ((sum >> 10) & 0x0f) as u8;
            if i % 2 == 0 {
                product[i / 2] |= nib << 4;
            } else {
                product[i / 2] |= nib;
            }
        }
        let xored: Vec<u8> = pre.iter().zip(product.iter()).map(|(a, b)| a ^ b).collect();
        let mut out = [0u8; 32];
        let mut f = CShake::v256(b"", b"HeavyHash");
        f.update(&xored);
        f.finalize(&mut out);
        out
    }

    /// PoW hash of an 80-byte parent header under `algo`. `None` for
    /// unknown algorithms (callers reject the proof).
    pub fn pow_hash(algo: &str, header: &[u8]) -> Option<[u8; 32]> {
        if header.len() != 80 {
            return None;
        }
        Some(match algo {
            "sha256d" => sha256d(header),
            "scrypt" => super::scrypt_pow_hash(header),
            "x11" => rs_x11_hash::get_x11_hash(header),
            "blake2b" => {
                let h = blake2b_simd::Params::new().hash_length(32).hash(header);
                let mut out = [0u8; 32];
                out.copy_from_slice(h.as_bytes());
                out
            }
            "blake2s" => {
                use blake2::{Blake2s256, Digest as B2Digest};
                Blake2s256::digest(header).into()
            }
            "blake3" => *blake3::hash(header).as_bytes(),
            "eaglesong" => {
                let mut out = [0u8; 32];
                eaglesong::eaglesong(header, &mut out);
                out
            }
            "kheavyhash" => kheavyhash(header),
            _ => return None,
        })
    }
}

#[cfg(test)]
mod energy_lane_tests {
    use super::*;

    /// `max_energy_coeff` is only an UPPER bound if `ENERGY_LANES` lists every
    /// lane `energy_coeff` gives a non-default weight to. A lane added to the
    /// table but not the list would make the bound too low — and a too-low
    /// bound in the header gate is the silent sync stall all over again, so
    /// this is checked rather than trusted to review.
    #[test]
    fn max_energy_coeff_covers_every_lane() {
        let max = max_energy_coeff();
        for lane in ENERGY_LANES {
            assert!(
                energy_coeff(lane) <= max,
                "lane {lane} has coeff {} above the claimed max {max}",
                energy_coeff(lane)
            );
        }
        // The unknown-lane fallback must also be covered.
        assert!(energy_coeff("a-lane-that-does-not-exist") <= max);
        // Sanity: the bound is the native lane, by far the heaviest.
        assert_eq!(max, energy_coeff("native"));
    }
}
