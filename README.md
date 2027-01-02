# vdp-atlas-scraper

[![CircleCI](https://dl.circleci.com/status-badge/img/circleci/Vudu9MpoarwXHDeg4LDXw7/FFbjtPzXd3m2tACKMordgH/tree/main.svg?style=svg)](https://dl.circleci.com/status-badge/redirect/circleci/Vudu9MpoarwXHDeg4LDXw7/FFbjtPzXd3m2tACKMordgH/tree/main)
[![Platforms](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fapi.github.com%2Frepos%2Falfa-reza%2Fvdp-atlas-scraper%2Fcontents%2Flib%2Fvdp_atlas_scraper%2Fplatforms&query=%24.length&label=platforms&color=2563eb)](#supported-platforms)
[![Ruby](https://img.shields.io/badge/ruby-%3E%3D%203.2-CC342D?logo=ruby&logoColor=white)](Gemfile)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

Automated Ruby scraper for public bug bounty and vulnerability disclosure programs, powering [VDP Atlas](https://github.com/alfa-reza/vdp-atlas).

Collects public program metadata and produces normalized JSON datasets for automated synchronization.

> [!NOTE]
> Data is intended for program discovery only. Always verify current scope, rewards, eligibility, and policy terms directly on the host platform before testing.

## Supported Platforms

| Platform | CLI key | Firecrawl |
|---|---|---|
| [Bugbase](https://bugbase.ai/programs) | `bugbase` | — |
| [Bugbop](https://bugbop.com/public-programs) | `bugbop` | — |
| [Bugcrowd](https://bugcrowd.com/engagements) | `bugcrowd` | — |
| [Bug Bounty CH / SignalFisher](https://app.signalfisher.com/public/engagement/list) | `bugbountych` | Optional |
| [GoBugFree](https://gobugfree.com/programs) | `gobugfree` | — |
| [HackenProof](https://hackenproof.com/programs) | `hackenproof` | — |
| [HackerOne (External Directory)](https://hackerone.com/directory/programs) | `hackerone-external` | — |
| [HackerOne (Platform)](https://hackerone.com/directory/programs) | `hackerone-platform` | — |
| [Immunefi](https://immunefi.com/bug-bounty/) | `immunefi` | — |
| [Intigriti](https://www.intigriti.com/programs) | `intigriti` | — |
| [IssueHunt](https://issuehunt.io/programs) | `issuehunt` | — |
| [RedStorm](https://www.redstorm.io/program) | `redstorm` | Required when gated |
| [Secuna](https://platform.secuna.io/programs) | `secuna` | Required |
| [Standoff365](https://bugbounty.standoff365.com/en-US/programs) | `standoff365` | — |
| [WhiteHub](https://whitehub.net/programs) | `whitehub` | — |
| [YesWeHack](https://yeswehack.com/programs) | `yeswehack` | — |

> [!NOTE]
> The Firecrawl column only indicates whether Firecrawl is needed. Intigriti does not use Firecrawl; it optionally uses the official Researcher API when `INTIGRITI_PAT` is set.

## Usage

Install dependencies and run the CLI:

```sh
bundle install
bundle exec ruby bin/vdp-atlas-scraper --platform all --out data/platforms
bundle exec ruby bin/vdp-atlas-scraper --platform issuehunt --limit 5 --out tracks
```

CLI options:

- `-p`, `--platform NAME` — Platform key from the table above, or `all` (default: `all`)
- `-o`, `--out DIR` — Output directory (default: `.`)
- `-l`, `--limit N` — Maximum programs per platform, `0` for all (default: `0`)

> [!IMPORTANT]
> Use `--limit` for local testing only. Limited runs mark `<platform>.meta.json` with `"limited": true` and `"status": "partial"`, and are rejected by production synchronization.

Optional environment variables are documented in [`.env.example`](.env.example). They must be exported in the process environment or configured in the Atlas production CircleCI context (the CLI does not auto-load `.env`):

- `FIRECRAWL_API_KEY` — required by Firecrawl-backed platforms (`secuna`, `redstorm` when gated) and used for optional Bug Bounty CH / SignalFisher enrichment.
- `INTIGRITI_PAT` — optional Intigriti Researcher API personal access token. When set, Intigriti uses the official Researcher API and falls back to the legacy public scrape if the token is absent or the API fails.

## Output

Each successful scrape produces two files:

| File | Description |
|---|---|
| `<platform>.json` | Normalized program dataset |
| `<platform>.meta.json` | Scrape integrity metadata used during synchronization |

Datasets follow the VDP Atlas platform schema. HackerOne is split into `hackerone-platform` (open/paused programs officially listed on HackerOne; `managed: false` records are not managed by HackerOne) and `hackerone-external` (external directory references that are not official HackerOne program listings, without scope/reward verification). Unknown fields remain `null`, `safe_harbor` defaults to `"unknown"` (Intigriti's official API may emit `"stated"` when `rulesOfEngagement.content.safeHarbour` is true, and Bugcrowd emits `"stated"` or `"partial"` from `data.brief.safeHarborStatus.status`), and partial scrape metadata (`status`, `limited`, `sha256`, `failed_ids`) protects existing records during synchronization.

## Testing & CI

Run syntax checks and test suites locally:

```sh
for file in bin/vdp-atlas-scraper \
  lib/vdp_atlas_scraper.rb \
  lib/vdp_atlas_scraper/*.rb \
  lib/vdp_atlas_scraper/platforms/*.rb; do
  ruby -c "$file" || exit 1
done
bundle exec ruby -Ilib:test test/test_scraper_regressions.rb
python3 -m unittest discover -s test -p 'test_*.py' -v
```

CircleCI runs `lint-and-test` on pushes (and supported PRs) only; production synchronization is owned by [VDP Atlas CircleCI](https://github.com/alfa-reza/vdp-atlas). Atlas shallow-clones the latest reviewed `main`, records its SHA and applies the local metadata and sanity guards in `scripts/sync_to_atlas.py` before validating and publishing. No write or scraping credentials are needed for scraper CI ([`.circleci/config.yml`](.circleci/config.yml)).

## License

Apache-2.0. See [`NOTICE`](NOTICE) for third-party attributions and dependency notices.
