# Cannabis Marketplace — Per-US-State Fee Model

**Status:** research input for the dispensary marketplace fee engine. Not legal advice.
**Last researched:** 2026-12-17 (WebSearch + primary regulations where reachable).

## What this is

Every licensed dispensary on the marketplace pays **one of two things**:

1. **The state maximum platform fee %** (a percentage of the sale the marketplace is
   allowed to keep under that state's cannabis rules), **OR**
2. **A flat `$100 / month` subscription** (no per-sale percentage).

Adult-use legality is surfaced in the product **as a filter option**, not as a hard gate
— the `legal_adult_use` boolean below feeds that filter.

## The single most important finding (read before trusting any number)

**No US state publishes an explicit "a third-party marketplace may charge a dispensary at
most X%" cap.** We searched state cannabis codes and regulator guidance and did not find one.
What states actually regulate is *different*, and in two ways that matter more than a cap:

1. **Revenue-share / percentage-of-sales prohibitions.** Some states forbid a dispensary
   from paying an unlicensed technology platform **any** percentage of cannabis sales or a
   share of profits. Under these rules the compliant structure is a **flat fee / subscription**,
   not a percentage — so the effective "max %" is **0** and the `$100/month` subscription is the
   only lawful option. **California is the clearest example** (Cal. Code Regs. tit. 4 § 15415.1).
   Massachusetts bars delivery licensees from sharing sales with a platform and requires
   arm's-length contracts (935 CMR 500.050).

2. **"True party of interest" (TPI) / financial-interest thresholds.** Other states don't cap
   the fee but say that once a service provider's compensation crosses a threshold, it becomes a
   regulated owner/party of interest subject to disclosure and vetting. **New York** is the
   anchor: a goods-and-services provider becomes a TPI once yearly compensation exceeds the
   **greater of 10% of the licensee's gross revenue, 50% of net profit, or $250,000**
   (9 NYCRR Part 124; OCM Goods-and-Services-Agreements guidance). Staying **at or under 10% of
   gross revenue** keeps the marketplace below NY's TPI line — which is where the "NY ~10%" anchor
   comes from. It is a *threshold to stay under*, not a published fee cap.

**Consequence for the fee engine:** `10` is used below as a **conservative default where a state
publishes no explicit cap** (the task's instruction). It is a product/business choice, not a
regulatory number. For states with a revenue-share ban we use **0** (subscription-only). Because
of the TPI-style rules, a marketplace that takes a high percentage of a dispensary's sales can be
pulled into ownership/disclosure regimes in many states — so staying conservative (≤10% and/or the
flat subscription) is the safe posture everywhere.

## Per-state table

Legal = adult-use (recreational) commercial framework. "Max %" = the percentage the fee engine may
charge before the flat `$100/mo` subscription becomes the better/only option; `0` means a
percentage of sales to the platform is prohibited (subscription-only). Default `10` = **no explicit
state cap found**, product default.

| State | Adult-use legal | Max % | Basis / source |
|---|---|---|---|
| AL Alabama | No (medical only) | 10 (default) | No explicit platform-fee cap; adult-use not legal |
| AK Alaska | Yes | 10 (default) | No explicit cap found; 3 AAC 306 financial-interest disclosure applies |
| AZ Arizona | Yes | 10 (default) | No explicit cap found; A.R.S. Title 36 Ch. 28.2 |
| AR Arkansas | No (medical only) | 10 (default) | Adult-use not legal (2022 ballot measure failed) |
| CA California | Yes | **0 (percentage prohibited)** | **Cal. Code Regs. tit. 4 § 15415.1** — retailer may not pay a tech platform a percentage/portion of sales or share profits → **$100/mo subscription only** |
| CO Colorado | Yes | 10 (default) | No explicit cap found; CCR 212-3 financial-interest/owner rules |
| CT Connecticut | Yes | 10 (default) | No explicit cap found; RCSA / backer & financial-interest disclosure |
| DE Delaware | Yes | 10 (default) | No explicit cap found; market standing up under 4 Del.C. Ch. 13 |
| FL Florida | No (medical only) | 10 (default) | Adult-use not legal (Amendment 3 failed 2024) |
| GA Georgia | No (low-THC medical) | 10 (default) | Adult-use not legal |
| HI Hawaii | No (medical only) | 10 (default) | Adult-use not legal |
| ID Idaho | No | 10 (default) | Cannabis fully illegal |
| IL Illinois | Yes | 10 (default) | No explicit cap found; 410 ILCS 705 / financial-interest disclosure |
| IN Indiana | No | 10 (default) | Cannabis illegal (no comprehensive program) |
| IA Iowa | No (low-THC medical) | 10 (default) | Adult-use not legal |
| KS Kansas | No | 10 (default) | Cannabis illegal |
| KY Kentucky | No (medical only) | 10 (default) | Adult-use not legal |
| LA Louisiana | No (medical only) | 10 (default) | Adult-use not legal |
| ME Maine | Yes | 10 (default) | No explicit cap found; 28-B MRS / OCP rules |
| MD Maryland | Yes | 10 (default) | No explicit cap found; COMAR 14.17 — see finance-package / TPI disclosure |
| MA Massachusetts | Yes | **0 (revenue-share banned, delivery)** | **935 CMR 500.050** — delivery licensees may not give a platform a share of sales; arm's-length contracts required → treat as **subscription-only** |
| MI Michigan | Yes | 10 (default) | No explicit cap found; MRTMA / CRA financial-interest rules |
| MN Minnesota | Yes | 10 (default) | **No explicit platform-fee cap found** in Minn. Stat. ch. 342 or Rules ch. 9810; "~10%" is a business assumption, not a regulation — TPI/FPOR disclosure applies |
| MS Mississippi | No (medical only) | 10 (default) | Adult-use not legal |
| MO Missouri | Yes | 10 (default) | No explicit cap found; 19 CSR 100 / Art. XIV |
| MT Montana | Yes | 10 (default) | No explicit cap found; ARM 42.39 |
| NE Nebraska | No | 10 (default) | Adult-use not legal (medical measures in flux) |
| NV Nevada | Yes | 10 (default) | No explicit cap found; NCCR / CCB financial-interest rules |
| NH New Hampshire | No (medical only) | 10 (default) | Adult-use not legal (bills failed) |
| NJ New Jersey | Yes | 10 (default) | No explicit cap found; N.J.A.C. 17:30 — financial-interest disclosure |
| NM New Mexico | Yes | 10 (default) | No explicit cap found; 16.8 NMAC |
| NY New York | Yes | **10 (TPI threshold)** | **9 NYCRR Part 124** / OCM Goods-and-Services guidance — provider becomes a true party of interest above the greater of **10% gross revenue**, 50% net profit, or $250,000; stay **≤10%** |
| NC North Carolina | No | 10 (default) | Adult-use not legal |
| ND North Dakota | No (medical only) | 10 (default) | Adult-use not legal (measures failed) |
| OH Ohio | Yes | 10 (default) | No explicit cap found; ORC 3780 / OCC rules (2026 limits added) |
| OK Oklahoma | No (medical only) | 10 (default) | Adult-use not legal (SQ 820 failed 2023) |
| OR Oregon | Yes | 10 (default) | No explicit cap found; OAR 845-025 / OLCC financial-interest rules |
| PA Pennsylvania | No (medical only) | 10 (default) | Adult-use not legal (pending) |
| RI Rhode Island | Yes | 10 (default) | No explicit cap found; R.I. Gen. Laws 21-28.11 |
| SC South Carolina | No | 10 (default) | Cannabis illegal |
| SD South Dakota | No (medical only) | 10 (default) | Adult-use not legal (2020 measure struck down) |
| TN Tennessee | No | 10 (default) | Cannabis illegal |
| TX Texas | No (low-THC medical) | 10 (default) | Adult-use not legal |
| UT Utah | No (medical only) | 10 (default) | Adult-use not legal |
| VT Vermont | Yes | 10 (default) | No explicit cap found; CCB Rule 2 / financial-interest disclosure |
| VA Virginia | Yes (possession) | 10 (default) | Possession legal but **no commercial adult-use retail market yet**; no explicit platform-fee cap |
| WA Washington | Yes | 10 (default) | No explicit cap found; WAC 314-55 / true-party-of-interest rules |
| WV West Virginia | No (medical only) | 10 (default) | Adult-use not legal |
| WI Wisconsin | No | 10 (default) | Cannabis illegal |
| WY Wyoming | No | 10 (default) | Cannabis illegal |
| DC (Washington, D.C.) | Possession legal, no commercial sales | 10 (default) | Not a state; Initiative 71 allows possession/gifting, no licensed adult-use retail — marketplace not applicable |

## The anchors we were asked to confirm

- **CA — confirmed and *corrected*.** The business note said "$100/month subscription option." That
  is not merely an option in California — it is effectively the **only** compliant structure, because
  § 15415.1 prohibits paying a technology platform a percentage or portion of cannabis sales. Max % = **0**.
- **NY — confirmed with nuance.** "~10%" is real but it is the **true-party-of-interest threshold**
  (10% of gross revenue), not a published fee cap. Keep the fee at or under 10% of gross revenue to
  avoid TPI classification.
- **MN — could NOT confirm.** We found **no** Minnesota regulation setting a 10% (or any) platform-fee
  cap. Minn. Stat. ch. 342 and Rules ch. 9810 regulate delivery licensing, a $5,000-per-route limit,
  and true-party/financial-interest disclosure — but not a marketplace fee percentage. The "MN ~10%"
  anchor appears to be a business assumption. Treated as the **default 10** with this caveat flagged.
- **MA — added.** Delivery licensees may not share sales with a platform (935 CMR 500.050); arm's-length
  contracts required. Treated as subscription-only (0%).

## Caveats (honest statement of uncertainty)

- **This is not legal advice** and must be reviewed by cannabis counsel in each operating state before
  any money path is enabled. The compliance-review gate (`mainnet_enabled`) in `AGENTS.md` applies.
- **No explicit per-state percentage cap exists** that we could find. The `10` values are a **product
  default**, not law. The only state-specific numbers with a regulatory basis are CA (0, § 15415.1),
  MA (0, 935 CMR 500.050), and NY (10, TPI threshold in 9 NYCRR 124).
- **TPI/financial-interest rules are the real risk, not fee caps.** In NY, WA, and many other states, a
  marketplace that collects a large share of a dispensary's revenue can be reclassified as an owner or
  true party of interest, triggering disclosure, vetting, and tier-stacking prohibitions. This can bite
  *below* any "fee cap" we might assume. Prefer the flat subscription where revenue-share is sensitive.
- **Adult-use legality changes frequently.** The 24-state + DC list reflects spring–fall 2026 sources
  (Pew, USAFacts, LA City cannabis office). Re-verify at onboarding time. VA has adult-use possession but
  no retail market; DC has possession but no commercial sales.
- **Medical-only states** (legal_adult_use = false) may still host a *medical* dispensary marketplace
  under separate rules we did not survey here; the `10` default and caveats apply equally and need
  per-state review.
- **"Delivery platform" vs "listing/marketing marketplace" vs "aggregator"** are treated differently by
  regulators. CA/MA rules above are framed around delivery/technology platforms; a pure listing site may
  be analyzed differently. Counsel should map our exact product to each state's definition.
- We could not reach a couple of primary-source URLs directly (one CDN host failed DNS; one state PDF was
  binary-encoded). Where that happened we relied on regulator guidance and secondary legal summaries and
  said so; those rows are marked "(default)" or carry an explicit source note.

## Sources

- California — Cal. Code Regs. tit. 4 § 15415.1 (DCC), deliveries facilitated by technology platforms;
  DCC regulations (cannabis.ca.gov): <https://cannabis.ca.gov/> ; summary:
  <https://cannabislaw.report/?p=28003>
- New York — 9 NYCRR Part 124 and OCM "Goods and Services Agreements" FAQ / True Parties of Interest Hub:
  <https://cannabis.ny.gov/tpi-hub> ,
  <https://cannabis.ny.gov/system/files/documents/2023/09/goods-and-services-agreements-faq_0.pdf> ,
  <https://regulations.justia.com/states/new-york/title-9/subtitle-b/chapter-ii/part-124/section-124-4>
- Massachusetts — 935 CMR 500.050 (Marijuana Establishments / delivery, revenue-share ban, arm's-length):
  <https://www.law.cornell.edu/regulations/massachusetts/935-CMR-500-050>
- Minnesota — Minn. Stat. ch. 342 (incl. 342.41) and Minn. Rules ch. 9810:
  <https://www.revisor.mn.gov/statutes/2025/2025-10-19%2013:12:57+00:00/cite/342.41/pdf> ,
  <https://www.revisor.mn.gov/rules/9810.2600/> (no platform-fee cap located)
- Adult-use legality (24 states + DC, 2026): Pew Research
  <https://www.pewresearch.org/chart/nearly-half-of-states-have-legalized-recreational-marijuana-use/> ;
  USAFacts <https://usafacts.org/articles/how-marijuana-laws-are-different-between-states/> ;
  LA City cannabis office <https://cannabis.lacity.gov/articles/divided-states-cannabis>
