# Cannabis Marketplace — COMPLIANCE

**Scope:** the Blockle cannabis delivery/pickup marketplace surface
(`src/marketplace.rs`, routes `/cannabis`, `/cannabis/compliance`,
`/api/market/*` in `src/biz.rs`).

> Adult-use cannabis is **legal in Minnesota** for adults 21 and older. This is
> lawful commerce software and is built to carry the guardrails the law
> requires. **Nothing here is designed to evade any law.** The
> ZKAS/private-BLOCK payment option is lawful **consumer financial privacy** for
> a legal purchase, not a tool for concealment, structuring, or sanctions/AML
> evasion.

This document is **prominent and authoritative**. If the code and this document
disagree, that is a bug — fix the code or the doc so they match.

---

## 0. Multi-category marketplace & per-state model

Cannabis is **one category** of a multi-category marketplace, surfaced as a
**filter option**. The cannabis category is only shown where adult-use cannabis
is legal; every other guardrail below applies on top of that.

- **Device-state gating (fail-closed to hidden).** `state_policy(code)` is the
  single source of truth for legality and the fee cap per US state/territory.
  `cannabis_allowed_in(code)` returns `false` for any medical-only, illegal, or
  unknown code — so an unknown region never shows cannabis. `GET
  /api/market/state/{code}` exposes this to the client for the category gate.
  The server is authoritative regardless of the client: `Dispensary::sellable()`
  also requires `cannabis_allowed_in(dispensary.state)`, and the directory only
  ever emits stores from adult-use-legal states.
- **Per-state platform fee.** For cannabis the fee is resolved **server-side**
  from the dispensary's state via `cannabis_per_order_fee_bps(state,
  on_subscription)`: the state's max percentage per order, **or** `0%` per order
  when the dispensary is on the flat **$100/month subscription**
  (`CANNABIS_SUBSCRIPTION_CENTS_MONTHLY`). In states where a
  percentage-of-sales platform fee is **prohibited** (CA — 4 CCR § 15415.1; MA —
  935 CMR 500.050, `max_platform_fee_pct == 0`) the per-order percentage is
  refused (`SubscriptionRequired`); the subscription is the only compliant plan.
  Non-cannabis categories use a flat 10% (`GENERAL_FEE_BPS`).
- **Store-provided delivery only.** Delivery is the licensed dispensary's **own
  staff** — there is no gig/third-party driver layer. A store offers delivery
  only if it staffs it (`Fulfillment::Delivery` in its `fulfillment` list) and
  its `delivery_radius_mi` (capped at `MAX_DELIVERY_RADIUS_MI` = 30mi) is its own
  service area. `covers_address()` / the `?cover=1` directory filter ("shop
  local") keep only stores whose radius covers the shopper's address.
- **Shielded-only payment.** Cannabis orders must be paid with a **shielded**
  asset (`Currency::is_shielded()`): ZKAS or ZEC today. Transparent BLOCK is
  rejected (`NonShieldedCurrency`); a shielded-BLOCK pool must be wired before
  BLOCK can pay for cannabis.
- **Fee sweep to the shared treasury.** The platform fee routes, in the
  non-custodial payment intent, straight to the **same per-chain treasury
  addresses the swap uses** (`services/escrow-swap/treasury.json`, via
  `treasury_address()`). If there is no treasury address for the selected
  currency's chain the quote **fails closed** (`NoTreasury`) rather than route a
  fee to a placeholder.

---

## 1. State OCM licensing (dispensaries)

- Every dispensary listing carries a Minnesota **Office of Cannabis Management
  (OCM) license number** (`Dispensary.ocm_license`) and a verification status
  (`LicenseStatus`: `Verified` / `Pending` / `Rejected`).
- **Only `Verified` retailers are ever shown or allowed to transact.**
  - `Dispensary::sellable()` ⇔ `license_status == Verified` **and** a non-empty
    OCM number on file.
  - `directory_json()` filters out everything not `sellable()` before emitting.
  - `build_quote()` refuses (`DispensaryNotSellable`) if the dispensary is not
    `sellable()`, so a non-public id cannot be quoted by guessing it.
- The operator curates the directory file
  (`/var/lib/blockle-biz/dispensaries.json`, overridable with
  `BLOCKLE_MARKETPLACE_DIR`). An empty/missing file renders an **honest empty
  state** — the site never fabricates listings.
- **NOT yet implemented:** a live automated check against the OCM public license
  registry. Today `Verified` is an operator assertion recorded in the directory
  file. Before production, wire a registry verification step and re-verify on a
  schedule (suspended/revoked licenses must drop out automatically).

## 2. 21+ age / identity verification (buyers)

- Browsing the catalog and placing an order are **blocked behind a 21+ gate**
  (`src/marketplace.rs` `agegate` + the front-end modal in `page_body()`).
- The gate is **verify-by-signing**, reusing Blockle's wallet-signature idea:
  1. `POST /api/market/challenge` issues a server-signed, address-bound, fresh
     challenge. The **nonce is generated server-side** (`random_token()`), never
     taken from the client. A keyed MAC (`HMAC-SHA256` with the server secret)
     proves the challenge was issued here, is fresh, and is bound to the address.
  2. The wallet signs the challenge string (ML-DSA) and echoes it with an
     explicit 21+ attestation to `POST /api/market/verify`.
  3. `verify_attestation()` checks the MAC, freshness (`CHALLENGE_TTL_SECS`),
     a max window (`CHALLENGE_MAX_TTL_SECS`, defeats self-minted long-lived
     challenges), address match, presence of a wallet signature, and the
     explicit 21+ claim.
- **Fail-closed.** With no server secret configured
  (`BLOCKLE_MARKETPLACE_SECRET` / `/var/lib/blockle-biz/marketplace-secret`)
  the gate is `Unavailable` and **every order is refused**.
- The order quote endpoint **re-verifies the attestation server-side** — a
  client cannot assert `verified: true`. An unverified session gets `403
  age_not_verified` from `build_quote()`/`quote_response()`.
- Government ID may be required at the delivery/pickup **handoff**.
- **NOT yet implemented:**
  - The **cryptographic ML-DSA signature verification** is delegated to the
    wallet signer / verifier boundary. `biz.rs` has no ML-DSA dependency, so the
    server currently requires the signature field to be present and the
    challenge MAC to be valid (which already defeats a client that forges its
    own "verified" flag), but does not itself re-check the ML-DSA signature over
    the challenge. Production must verify the signature against the address at
    the signer/verifier service (or add an ML-DSA verify path to the node's
    aux-http and call it here).
  - Real **identity / document verification** (scan + liveness) for jurisdictions
    or operators that require more than a wallet-key attestation. The gate is
    structured to accept a verification-scan result in place of (or in addition
    to) the signed challenge.

## 3. Product & single-transaction limits

- Products carry lab-reported **THC/CBD potency** (`thc_mg`, `cbd_mg`), a net
  cannabis weight (`net_weight_mg`), a category, and a `lab_tested` flag.
- **Products without a lab test (COA) on file are not sellable**
  (`ProductNotLabTested`).
- Minnesota **single-transaction limits** are enforced **server-side at quote
  time** (`build_quote()`), aggregated across the whole order:

  | Category | Limit | Constant |
  |---|---|---|
  | Flower / preroll (product weight) | 2 oz ≈ 56.7 g | `MAX_FLOWER_MG = 56_700` |
  | Concentrate (product weight) | 8 g | `MAX_CONCENTRATE_MG = 8_000` |
  | Edibles (total THC) | 800 mg | `MAX_EDIBLE_THC_MG = 800` |

  Over-limit orders are refused with `OverLimit(category, requested, limit)`.
- **These caps are configuration, not sacred constants.** An operator **MUST**
  keep them current with Minn. Stat. ch. 342 and OCM rulemaking, which change.
- **NOT yet implemented:** per-customer rolling purchase limits across orders
  (requires a persistent per-identity ledger), potency caps per product form,
  and local THC-beverage/edible packaging rules.

## 4. Delivery & pickup

- Each dispensary declares `Fulfillment::Delivery` and/or `Fulfillment::Pickup`
  and a `delivery_radius_mi`.
- `build_quote()` refuses a fulfillment mode the dispensary does not offer
  (`FulfillmentUnavailable`).
- **Delivery** is hand-delivery (Postmates-style) to a **21+ recipient with ID
  checked at handoff**, within the stated radius. Local discovery
  (`?lat=&lng=&radius=`) filters and sorts dispensaries by distance
  (`distance_mi()`), so a buyer sees who can actually serve them.
- `Driver` / `DriverAssignment` model the courier leg (handler permit on file,
  active flag, per-order assignment).
- **NOT yet implemented:** per-municipality delivery-rule enforcement (some
  Minnesota cities/counties restrict or prohibit delivery), delivery hours,
  manifest generation, driver background/handler-permit **verification** (the
  fields exist; the checks are out of band), and real-time driver dispatch.

## 5. Payment, custody & AML

- Payment is in **BLOCK or ZKAS** with a **10% platform fee**
  (`PLATFORM_FEE_BPS = 1000`), computed in base units with integer math
  (`platform_fee()`), floors on fractional base units, and widened to `u128`
  internally to avoid overflow.
  - Buyer pays `subtotal + 10%`; the dispensary receives `subtotal`; the
    platform receives the fee.
- **Prices are resolved server-side only.** The quote request carries **product
  id + quantity, never a price** (`LineRequest` has no price field; `parse_lines`
  reads only `productId`/`qty`). This is a deliberate guard against the
  client-asserted-price bug class (a client-asserted price once minted 49,918
  BLOCK from a dust input — see `docs/`/memory). A regression test
  (`parse_lines_reads_only_id_and_qty_ignoring_client_price`) locks this in.
- **Non-custodial.** A quote produces an **unsigned payment intent**
  (`Quote::to_payment_intent`) with two Send legs (dispensary + platform fee)
  for the wallet to sign and submit through the wallet Send flow / Blockle Pay
  request layer. **This module never holds or moves funds.**
- **Mainnet is gated.** The payment intent is marked `mainnet_enabled: false`.
  Consistent with the repo-wide rule, **no money path may be enabled on mainnet
  without a recorded legal/compliance sign-off** in configuration.
- **Federal illegality & AML note.** Cannabis remains a Schedule I controlled
  substance under **federal** U.S. law. Even where state-legal, cannabis
  commerce carries heightened banking, money-services, and **AML/BSA**
  obligations (FinCEN's 2014 cannabis guidance, SAR/CTR-style reporting, OFAC
  sanctions screening). Any operator turning on a real money path **MUST**:
  - obtain the required money-transmitter / MSB posture and legal review,
  - keep **KYC / geo-screening hooks** enabled at every fiat/custody boundary
    (the repo ships these pluggable and no-op in dev — they are **not** no-ops in
    production),
  - record the sign-off that flips `mainnet_enabled`.
- **NOT yet implemented:** tax collection (MN cannabis gross-receipts tax +
  state/local sales tax), the KYC/geo hook wiring for this specific surface,
  transaction monitoring/SAR tooling, and OCM-required recordkeeping/reporting
  exports.

## 6. Security / XSS posture

- All merchant/user-supplied content rendered into HTML is escaped. The page
  body is **static trusted markup**; every dynamic value (dispensary name, OCM
  number, product name, city, error messages) is fetched from `/api/market/*`
  and rendered **client-side through `esc()`** — never `innerHTML` with raw
  input. The server additionally `esc_html()`s the address on challenge issue
  and sanitizes (`clean_field`) every stored directory field on load, matching
  `biz.rs`'s stored-XSS fix posture.

## 7. What is NOT yet implemented (summary)

- Live OCM license-registry verification + scheduled re-verification.
- Cryptographic ML-DSA signature check at the age-gate (currently delegated to
  the wallet signer / verifier boundary; MAC + presence are checked here).
- Document/identity (scan + liveness) verification path.
- Per-customer rolling purchase limits (needs a persistent per-identity ledger).
- Per-municipality delivery rules, delivery hours, manifests, dispatch, and
  driver background/permit verification.
- Tax collection and OCM recordkeeping/reporting exports.
- KYC/geo-screening hook wiring, transaction monitoring/SAR tooling for this
  surface.
- On-chain settlement execution (the wallet signs/sends the intent; mainnet is
  gated off by default).

---

### Configuration knobs

| Setting | Env / file | Default | Notes |
|---|---|---|---|
| Directory | `BLOCKLE_MARKETPLACE_DIR` / `/var/lib/blockle-biz/dispensaries.json` | empty | operator-curated; empty ⇒ honest empty state |
| Age-gate secret | `BLOCKLE_MARKETPLACE_SECRET` / `/var/lib/blockle-biz/marketplace-secret` | **unset ⇒ gate fail-closed** | never committed/logged |
| Platform payout | `BLOCKLE_MARKET_PAYOUT` | placeholder | fee leg recipient |
| Demo listings | `BLOCKLE_MARKETPLACE_DEMO=1` | off | clearly-labeled SAMPLE data for local UI only |
| Fee | `PLATFORM_FEE_BPS` | 1000 (10%) | code constant |
| MN limits | `MAX_FLOWER_MG` / `MAX_CONCENTRATE_MG` / `MAX_EDIBLE_THC_MG` | 56 700 / 8 000 / 800 | keep current with statute |
