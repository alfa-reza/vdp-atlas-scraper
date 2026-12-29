# Raw-Data Audit (All 16 Platform Datasets)

Date: `2026-12-29`
Purpose: Ground the per-platform schema migration (`alfa-reza/vdp-atlas#83` / `#85`, `alfa-reza/vdp-atlas-scraper#7` / `#8`) in **live, publicly accessible raw responses** (plus Intigriti's official Researcher API via `INTIGRITI_PAT` and Firecrawl-backed paths via `FIRECRAWL_API_KEY`), without storing full raw payloads in Atlas.

All measurements below were collected read-only against live endpoints on `2026-12-29`. Credentials (`INTIGRITI_PAT`: HTTP 200 Bearer; `FIRECRAWL_API_KEY`: HTTP 200) were verified active and never logged. Baseline counts come from `vdp-atlas/data/platforms/*.json`.

---

## 1. Live-Measured Scope Sidecar Sizes

| Platform | Programs Measured | In-Scope | Out-of-Scope | Total Assets | Pretty JSON | Compact JSON | Gzip (Compact) | Bytes/Asset (Pretty / Compact) | Coverage |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `hackerone-hosted` | 286 / 590 | 11,515 | 1,353 | 12,868 | 1,756,278 B (~1.67 MB) | 1,050,619 B (~1.00 MB) | 105,427 B (~103 KB) | 136.5 / 81.6 | Partial sample (rate-limited after 286 under 10 concurrent workers). Extrapolated to 49,428 baseline assets: **~6.75 MB pretty / ~4.03 MB compact / ~405 KB gzip**. |
| `bugcrowd` (no group link) | 487 / 515 | 5,449 | 1,503 | 6,952 | 840,683 B (~821 KB) | 530,819 B (~518 KB) | 72,808 B (~71 KB) | 120.9 / 76.4 | Full live catalog run (487 ok, 23 no-brief, 3 HTML fetch error, 2 brief fetch error). |
| `bugcrowd` (+ `group_index`) | 487 / 515 | 5,449 | 1,503 | 6,952 | 1,035,447 B (~1.01 MB) | 642,159 B (~627 KB) | 76,301 B (~75 KB) | 148.9 / 92.4 | Full live run (+3.5 KB gzip to join every asset to `reward_ranges[]`). |
| `immunefi` | 150 / 150 | 5,544 | 0 | 5,544 | 908,403 B (~887 KB) | 670,442 B (~655 KB) | 114,350 B (~112 KB) | 163.9 / 120.9 | Full live catalog run (compact schema today; measured for migration planning). |
| `intigriti` (Researcher API) | 118 / 118 | 1,730 | 266 | 1,996 | 271,271 B (~265 KB) | 159,084 B (~155 KB) | 20,389 B (~20 KB) | 135.9 / 79.7 | Full live run of all eligible public+open non-TAC/2FA programs. |
| `intigriti` (legacy public) | 118 / 118 | 1,712 | 266 | 1,978 | 266,755 B (~261 KB) | 155,540 B (~152 KB) | 17,823 B (~17 KB) | 134.9 / 78.6 | Full live run of all eligible Algolia hits. |
| `yeswehack` | 46 / 47 | 629 | 212 | 841 | 103,786 B (~101 KB) | 66,558 B (~65 KB) | 12,277 B (~12 KB) | 123.4 / 79.1 | Full live run (1 of 47 detail requests failed). |
| `hackerone-external` | 5,583 | 0 | 0 | 0 | none | none | none | — | No scope endpoint queried by design. |

> **Note:** Sidecar layout remains justified for all hosted platforms with scope lists (`hackerone-hosted` is ~4–6.75 MB raw JSON, `bugcrowd` ~0.64–1.0 MB, `immunefi` ~0.67–0.91 MB). All four initial hosted sidecars compress to under ~600 KB gzip combined.

---

## 2. Stage-by-Stage Program & Scope Counts (All 16 Datasets)

| Platform | Source Path | Raw Listed | Filtered Out (Reason) | Live Eligible / OK | Atlas Baseline (`synced_at`) | Baseline Scope In / Out |
|---|---|---:|---|---:|---|---|
| `hackerone-hosted` | GraphQL `teams` + `structured_scopes` | 590 | Excluded external, sandboxed, soft_launched, non-open/paused in query | 590 dir (286/590 scopes before RL) | 591 (`2026-12-27`) | 46,155 / 3,273 |
| `hackerone-external` | GraphQL `teams(external_program:{})` | 5,583 | none | 5,583 (`total_count`) | 5,583 (`2026-12-12`) | 0 / 0 (omitted) |
| `bugcrowd` | `engagements.json` + HTML + brief JSON | 518 (296 BB, 222 VDP) | 3 dummy slugs skipped | 487 briefs OK (23 no_ep, 5 err) | 515 (`2026-12-25`) | 5,542 / 1,504 (13 null) |
| `intigriti` (API) | Researcher API `/v1/programs` + `/v1/programs/{id}` | 237 (160 Open, 77 Suspended; 180 Public, 35 Reg, 22 App) | 106 non-public/non-open; 13 TAC/2FA (3/3 sampled → HTTP 403) | 118 OK (0×403) | 122 (`2026-12-27`) | 1,714 / 273 |
| `intigriti` (legacy) | Algolia `programs_prod` + `/api/core/public/programs/...` | 202 (143 Open, 59 Suspended; 180 Public, 22 App) | 71 non-public/non-open; 13 TAC/2FA | 118 OK | 122 (`2026-12-27`) | 1,714 / 273 |
| `yeswehack` | `api.yeswehack.com/programs` + `/{slug}` | 47 | 0 disabled | 46 OK (1 detail failed) | 47 (`2026-12-24`) | 631 / 213 |
| `bugbase` | `bugbase.ai/programs` (Next.js RSC) | 20 objects | none | 20 parsed | 20 (`2026-12-13`) | 14 / 93 |
| `bugbop` | `bugbop.com/public-programs` (SSR HTML) | 13 UUIDs | 1 built-in sandbox UUID | 12 expected | 12 (`2026-12-24`) | 36 / 42 (1 null) |
| `bugbountych` | `api-hacker.signalfisher.com` + Firecrawl list | 35 API (all `state=1, type=10`) + Firecrawl HTTP 200 | Firecrawl regex matched **0** BB cards | 35 API (0 FC enriched) | 45 (`2026-12-13`) | null / null (45) |
| `gobugfree` | `gobugfree.com/programs` (SSR HTML) | 29 links | inactive/closed filtered on detail | 29 links (sample 200) | 28 (`2026-12-22`) | 157 / 0 |
| `hackenproof` | `programs-api/programs` + `vdp_programs` + `/companies` | 337 (334 bounty, 3 VDP) | 145 archived/ended/audit/hackathon | 192 active (25 detail sampled) | 192 (`2026-12-21`) | 1,049 / 160 |
| `immunefi` | `public-api/bounties.json` | 216 | 66 past `endDate` | 150 | 150 (`2026-12-23`) | 5,541 / null (150) |
| `issuehunt` | `api.issuehunt.io/programs` | 26 (25 public, 1 app; 14 BB, 12 VDP) | 0 deleted | 26 | 26 (`2026-12-13`) | 85 / null (26) |
| `redstorm` | `redstorm.io/program` (CF 403 → Firecrawl 200) | 1 slug (FC 270 B) | none | 1 | 1 (`2026-12-13`) | 1 / 0 |
| `secuna` | `platform.secuna.io/programs` (JS shell → Firecrawl 200) | 8 cards (5 Active, 3 Ended) | 3 Ended, 1 sandbox | 4 active | 4 (`2026-12-13`) | null / null (4) |
| `standoff365` | `api.standoff365.com/api/bug-bounty/program` + `/scope` + `__NEXT_DATA__` | 79 published active | 4 `terms: "only_risks"` (NTE) skipped | 75 non-NTE | 75 (`2026-12-25`) | 449 / 5 |
| `whitehub` | `whitehub.net/en/programs` + `/targets` + `/bounty` | 12 slugs (p1) | closed/ended filtered on detail | 12 (sample 200) | 10 (`2026-12-13`) | 13 / 0 |

---

## 3. Initial Five Per-Platform Schemas — Key Audit Findings & Reconciliations

### 3.1 `hackerone-hosted`
- **Introspection available**: `Team` has **348** fields, `StructuredScope` has **40** fields.
- **Currently retained**: `handle`, `native_id`, `team_state`, `triage_active`, `base_bounty`, `bounty_table` (`low/medium/high/critical`); sidecar asset `{target, type, eligible_for_bounty}`.
- **Discovered accessible public fields not yet queried**:
  - `Team`: `started_accepting_at`, `launched_at`, `response_efficiency_percentage`, `response_efficiency_indicator`, `resolved_report_count`, `allows_bounty_splitting`, `allows_private_disclosure`, `offers_swag`, `top_bounty_lower_amount`, `top_bounty_upper_amount`, `minimum_bounty_table_value`, `maximum_bounty_table_value`, `bounty_table.use_range`.
  - `StructuredScope`: `max_severity`, `confidentiality_requirement`, `integrity_requirement`, `availability_requirement`.
  - Unavailable/non-existent on `Team`: `fast_payments`, `gold_standard_safe_harbor`, `ibb`, `avg_bounty_lower_amount`, `avg_bounty_upper_amount`, `last_program_activity_at`, `default_currency`.
- **Latent bug fixed**: `normalize_number` called `val.trunc` (undefined in Ruby); fixed to `val.truncate`.
- **Reconciliation decision**: Keep `hackerone-hosted` schema minimal & stable in this PR; follow-up can add the newly verified public `Team` and `StructuredScope` metadata after deciding which metrics belong in core vs `platform_data`.

### 3.2 `hackerone-external`
- **Introspection available**: `ExternalProgram` has **13** fields: `_id`, `about`, `disclosure_email`, `disclosure_url`, `handle`, `id`, `name`, `offers_rewards`, `policy`, `policy_url`, `profile_picture`, `team`, `thanks_url`.
- **Discarded non-prose structured fields**: `offers_rewards`, `thanks_url` (and `profile_picture` URL). `about` and `policy` are prose and intentionally excluded per guardrails.
- **Reconciliation decision**: Keep minimal `external_core` omitting the 9 hosted-only fields; `offers_rewards` and `thanks_url` are candidates for follow-up expansion.

### 3.3 `bugcrowd` (MAJOR findings)
- **Live structure across all 487 briefs**:
  - `data.brief.safeHarborStatus`: **453 / 487** non-null structured object `{ status: "full" | "partial", label: "Safe harbor" | "Partial safe harbor", description }`. **Previously discarded (hardcoded `"unknown"`).**
  - `data.engagement.state`: **487 / 487** (`"in_progress"` or **`"in_progress_paused"`**). **Previously discarded (hardcoded `"open"`).**
  - `data.engagement.{id, bountyId, code, startsAt (486/487), endsAt (3/487)}` and `data.brief.collaborationEnabled` (487/487).
  - `data.scope[].id` (**934/934** stable UUID) and `data.scope[].name` (**934/934**, 100% present even without priced tiers!).
  - `data.scope[].rewardRangeData`: tier keys `1..5` (464× each); the only non-object key observed was `programMax: int` (36×).
  - `data.scope[].targets[]`: **3,925 / 6,953 (56.4%)** carry 2+ identity fields (`uri`, `name`, `ipAddress`) simultaneously; `id` present on 6,953/6,953; `tags` present on 4,509/6,953.
  - Catalog extra fields: `industryName` (466/518), `isDemo`, `scopeRank` (298/518), `serviceLevel` (518/518), `productEngagementType.label` (518/518), `rewardSummary.{minReward,maxReward}` (includes `"Points"`).
- **Latent bug fixed**: `normalize_reward_num` called `val.trunc`; fixed to `val.truncate`.
- **Currency note**: Neither `engagements.json` nor the brief JSON exposes a currency field (checked all catalog and brief keys in the live audit). `reward_currency: "USD"` remains an unverified platform default until Bugcrowd publishes a structured currency value.
- **Reconciled in this PR**:
  - Map structured `data.brief.safeHarborStatus.status` (`full` → `stated`, `partial` → `partial`, else `unknown`).
  - Map structured `data.engagement.state` (`in_progress` → `open`, `in_progress_paused` → `paused`, unknown → `null`).
  - Add `group_id` (`data.scope[].id`) to `reward_ranges[]` entries alongside `group_index` and `group_name`.
  - Add `group_index` to Bugcrowd scope sidecar assets (`{target, type, group_index}`) so every reward range joins cleanly back to its assets (+3.5 KB gzip).
  - Deferred for follow-up PR: separate `uri` / `name` / `ip_address` fields, `engagement.*` timestamps/IDs, `collaborationEnabled`, and catalog metadata (`industryName`, `scopeRank`, `serviceLevel`, `productEngagementType.label`).

### 3.4 `intigriti` (ALL 3 sources live-audited, PR #6 merged!)
- **Official Researcher API (`INTIGRITI_PAT` active)**:
  - `237` listed → `131` public+open → `13` excluded by Algolia `tacRequired`/`twoFactorRequired` (3/3 sampled returned **HTTP 403**) → **118/118 detail OK**.
  - `rulesOfEngagement.content.safeHarbour`: **111 `true`** (`stated`), **7 `false`** (`unknown`).
  - `rulesOfEngagement.content.testingRequirements`: `automatedTooling` (89/118), `intigritiMe` (118/118), `requestHeader` (53/118), `userAgent` (27/118).
  - `domains.content[]`: `id`, `endpoint`, `type.{id,value}`, `tier.{id,value}`, `requiredSkills[].{id,name}`.
  - **`domains.createdAt`**: always `int` (118/118).
  - **`bounties`**: NOT present on Researcher API detail (118/118 `null`).
  - **Extra tier IDs discovered**: `6 => "Tier 4"`, `7 => "Tier 5"`! Previously `TIER_NAMES` stopped at index `5` (`Out of scope`), silently dropping Tier 4 / Tier 5 names on the legacy path.
- **Public scope endpoint (`118/118` OK)**:
  - Contains `bountyTables[]` (118/118 full CVSS-scored reward ranges including `bountyTierId` `6` & `7`), `averagePayout` (33/118), `totalPayout` (29/118), `acceptedSubmissionCount` (118/118), `submissionCount` (118/118), `allowCollaboration` (118/118), `skipTriage`, `awardRep`, `companyName`, `industry`.
- **Algolia index (`202` hits)**:
  - Contains `companyHandle`, `companyName`, `companySustainable`, `industry`, `industryName`, `programType`, `createdAt`, `lastSubmissionAt`, `lastUpdatedAt`, `tacRequired`, `twoFactorRequired`.
- **Constant-field finding**: Under current filtering (`public`, `open`, `!tacRequired`, `!twoFactorRequired`), `status` and `confidentiality_level` are **constant on every emitted record**; `tac_required` and `two_factor_required` are `false` whenever the source metadata is available and `null` when it is not (in Researcher API mode they are read from the Algolia index metadata, not returned by the API). Left in schema for compatibility pending maintainer decision on whether to drop them or widen eligibility.
- **Reconciled in this PR**:
  - Merged PR #6 into PR #8 so **both** Researcher API and legacy paths emit `platform_data` and `scopes_by_id` (with `bounty_tier` and UTC ISO-8601 `scope_updated_at`).
  - On the Researcher API path, `tac_required` and `two_factor_required` now come from the Algolia index metadata when available and emit `null` (unknown) when Algolia fails or a program is absent from the index.
  - Extended `TIER_NAMES` to include index `6 => "Tier 4"` and `7 => "Tier 5"`; unknown positive tier IDs warn once per ID and emit `null`.
  - Fixed `v.trunc` → `v.truncate` (via PR #6).
- **Decisions on additional audited fields**:
  - **Deferred (follow-up PR)**: `bountyTables[]` (public scope only, full CVSS reward tables), `averagePayout` / `totalPayout`, `acceptedSubmissionCount` / `submissionCount`, `allowCollaboration`, `skipTriage`, `awardRep`, `companyName`, `companySustainable`, `industry` / `industryName`, `programType`, `createdAt` / `lastSubmissionAt` / `lastUpdatedAt`, `testingRequirements` (`automatedTooling`, `intigritiMe`, `requestHeader`, `userAgent`), and `domains.content[].requiredSkills[]`.
  - **Open maintainer decision**: whether to keep or drop the four constant fields (`status`, `confidentiality_level`, `tac_required`, `two_factor_required`) or widen eligibility.

### 3.5 `yeswehack` (CRITICAL currency bug found!)
- **Current emit**: `platform_data` held only `{ "slug": slug }`.
- **Critical bug discovered**: `yeswehack.rb` hardcoded `reward_currency: "EUR"`, yet `detail.business_unit.currency` was present on every program fetched (46/46 in the concurrent audit pass where 1 detail timed out; **47/47** in the dedicated currency check):
  - **`EUR`: 30 programs**
  - **`USD`: 17 programs (36% of catalog, previously mislabeled EUR)** (e.g., Pine Labs, VFS Global, Tencent, ExpressVPN, DANA, GovTech SG, Harman, CyberGhost, PIA, Paddle, Maya, Ooredoo, Québec Gov).
- **Rich structured fields verified live (non-constant, non-null)**:
  - List: `country` (47/47 ISO-2 codes; note `IM` is absent from `vdp-atlas/data/countries.json`, so core `country_code` uses `Country::VALID_CODES` with `country_basis: "platform"` and falls back to domain derivation for unsupported codes while `platform_data.country` keeps the raw ISO-2 value), `activity_area` (47/47), `average_first_response_time` (47/47), `hunter_audience` (1/47).
  - Detail: `business_unit.{name,slug,currency}` (46/46 in main pass), `bounty` (46/46), `vdp` (46/46), `gift` (46/46), `hall_of_fame` (46/46), `last_update_at` (46/46), `supported_languages` (46/46), `stats.{average_first_time_response,average_reward,max_reward,total_reports,...}` (46/46), **`reward_grid_{default,very_low,low,medium,high,critical}`** (45/46).
  - Scope assets: `scopes[].{scope, scope_type, scope_type_name, asset_value}` (629/629 — `asset_value` joins directly to `reward_grid_<asset_value>`!); `out_of_scope[]` (212 plain strings).
- **Constant / always-null fields intentionally omitted**: `archived`, `hacktivity`, `secured`, `public`, `vpn_active`, `type`, `status` (constant on all 46); `sla_enabled`, `sla_grid`, `tags`, `triaged`, `id`, `pid`, `report_count`, `disclose_bounty_*` (null on all 46).
- **Reconciled in this PR**:
  - Use `detail.dig("business_unit", "currency")` (fallback `"EUR"` only if absent/empty) for `reward_currency`.
  - Use `item["country"]` for core `country_code` (`country_basis: "platform"`) when present in `Country::VALID_CODES`, replacing domain-derived `GLOBAL` on up to 33 of 47 baseline programs; unsupported codes such as `IM` fall back to domain derivation, which may remain `GLOBAL`, so every emitted record stays valid against `countries.json`.
  - Populate `yeswehack` `platform_data` with verified non-constant structured metadata: `slug`, `business_unit_name`, `business_unit_slug`, `business_unit_currency`, `country`, `activity_area`, `gift`, `hall_of_fame`, `last_update_at`.
- **Decisions on additional audited fields**:
  - **Deferred (follow-up PR)**: `reward_grid_*` matrix and `scopes[].asset_value` / `scope_type_name` linkage, `bounty` / `vdp` booleans (core `offers_bounties` currently stays derived from `bounty_reward_max > 0` for cross-platform consistency pending maintainer review of whether `bounty: true` with null max should count as offering bounties), `average_first_response_time`, `supported_languages`, `hunter_audience`, and `stats.*`.

---

## 4. Remaining 11 Compact-Schema Platforms — Parsed-but-Dropped & Raw Field Summary

| Platform | Structured Raw Data Available & Currently Dropped | Notable Bug / Gap / Unverifiable Item |
|---|---|---|
| `bugbase` | **Major**: Next.js RSC contains structured JSON `scopeGroups[]` (`groupName`, `isInScope`, `assets`, `bountyRange.{low..critical}.{lower,upper}`, `bountyVals`, `rewards`), plus `avgBounty`, `minBounty`, `maxBounty`, `isAcceptingBugs`, `campaignActive`, `labels`, `createdAt`. | Regex prose scraper currently extracts only 14 in / 93 out across 20 programs; switching to JSON `scopeGroups[]` will replace fragile regex parsing. |
| `bugbop` | HTML stat `Bounties Paid` on detail page; full parsed in/out scope list items. | Pure SSR HTML; no JSON/API endpoint discovered. |
| `bugbountych` | API returns `organization.name`, `startDateTime`, `endDateTime` (3/35 non-null). (`scopesCount` is `0` on all 35.) | **Bug**: Firecrawl list page returns HTTP 200 (5,411 B) with both `## Bug Bounty Programs` and `## Vulnerability Disclosure Programs`, but current card regex matches **0** cards. |
| `gobugfree` | Full parsed in/out scope lists (`Web`, URLs). | Pure SSR HTML (no `__NEXT_DATA__`, `__next_f`, or `application/ld+json`). |
| `hackenproof` | `company.{slug,company_name,...}`, `program_type`, `private`, `managed_by_company_name`, `kyc_required`, `kyc_required_for_payment`, `poc_required`, `dual_defence`, `submission_cost`, `min_reputation_points`, `start_date`, `end_date`, `unending_program`, `published_date`, `updated_at`, `total_rewards`, `rewards`, `sla`, `focus_area`, `labels`, `repo_url`, `pool_url`, `final_report_url`, `submitted_reports`, `valid_reports_count`, `views_count`, full `scopes[]`. | 25/192 details and 5 company records sampled (unsampled tail not exhaustively checked). |
| `immunefi` | `launchDate`, `endDate`, `updatedDate`, `pausedAt`, `evaluationEndDate`, `kyc`, `ecosystem`, `productType`, `programType`, `projectType`, `rewards`, `rewardsPool`, `rewardsToken`, `primaryPaymentWallet`, `githubUrl`, `language`, `features`, `immunefiStandard`, `responsiblePublicationCategory`, `tenPercentEconomicRule`, full `assets[]` (5,544 assets). | Measured sidecar: **908,403 B pretty / 114,350 B gzip**. |
| `issuehunt` | `organization.{name,...}`, `type`, `visibility`, `activated`, `frozen`, `firstActivated`, `cvssVersion`, `replySpeed`, `newReportsNb`, `rewards.{criticalityRewards,vrts}`, full `scopeGroups[]`. | All 26 live programs have `creditSystem: null` and `deleted: false`. |
| `redstorm` | Full parsed in/out scope lists from markdown. | Direct HTTP 403 (Cloudflare); Firecrawl HTTP 200 (270 B, 1 slug). Only 1 active program; detail markdown not re-scraped to conserve credits. |
| `secuna` | Full parsed in/out scope domain lists; `protected` / `Ended` flags. | Direct HTTP 200 is a 1,837 B JS shell; Firecrawl HTTP 200 returns 8 cards (5 Active, 3 Ended; 4 non-sandbox). Detail pages not re-scraped to conserve credits. |
| `standoff365` | `reward.{none,low,medium,high,critical}.{minReward,maxReward}`, `onlyMaxPayment`, `program.vendor.*`, `program.statistics.*`, `allowedCountries`, `ageRestriction`, `kycRequired`, `terms`, `withConfirmation`, `needsConfirmation`, `rewardKind`, `visibility`, `publishedAt`, `archivedAt`, `finishedAt`, `standoffTriage`, `triageType`, `rating`, SLA target seconds, full `scopes[]`. | 4 `only_risks`/NTE programs currently skipped; 10/75 scopes & SSR pages sampled. |
| `whitehub` | Full parsed in/out scope tables (`/targets`) and bounty tables (`/bounty`); `application/ld+json` present on listing page. | `ld+json` structure not yet inspected across detail pages. |

---

## 5. Unverifiable / Rate-Limited Items

- `hackerone-hosted`: Full 590-program scope fetch hit rate limiting at program 286 under 10 concurrent workers; byte size for 49,428 assets is extrapolated from the measured 286-program density (`136.5 B/asset pretty`, `81.6 B/asset compact`). Re-run paced sequentially to confirm exact final byte count.
- `hackerone-external`: Individual `ExternalProgram` fields verified via introspection + `total_count: 5,583`; per-field non-null rates across all 5,583 records were not re-scanned after the hosted burst.
- `hackenproof` / `standoff365` / `redstorm` / `secuna` detail pages: Sampled rather than exhaustively crawled (to stay polite / conserve Firecrawl credits).
- `whitehub` `application/ld+json`: Presence confirmed; payload keys not yet inventoried.
