# frozen_string_literal: true

require "minitest/autorun"
require "vdp_atlas_scraper"

class TestScraperRegressions < Minitest::Test
  def test_country_and_org_type_classifiers
    assert_equal "GLOBAL", VdpAtlasScraper::Country.derive(["sub.example.de"], website: "https://example.com")
    assert_equal "GLOBAL", VdpAtlasScraper::Country.derive(["example.io"])
    assert_equal "ID", VdpAtlasScraper::Country.derive(["example.co.id"])
    assert_equal "GLOBAL", VdpAtlasScraper::Country.derive(["com.trendyol.go"])
    assert_equal "government", VdpAtlasScraper::OrgType.derive([], website: "https://kominfo.go.id")
    assert_equal "government", VdpAtlasScraper::OrgType.derive([], website: "https://www.admin.ch")
    assert_equal "government", VdpAtlasScraper::OrgType.derive([], website: "https://gov.il")
    assert_equal "education", VdpAtlasScraper::OrgType.derive([], website: "https://ugm.ac.id")
    assert_equal "unknown", VdpAtlasScraper::OrgType.derive([], website: "https://easy.ac")
  end

  def test_raw_host_of_vs_country_host_of
    assert_equal "bugcrowd.com", VdpAtlasScraper::Country.raw_host_of("https://bugcrowd.com/example/brief")
    assert_equal "", VdpAtlasScraper::Country.host_of("https://bugcrowd.com/example/brief")

    assert_equal "play.google.com", VdpAtlasScraper::Country.raw_host_of("https://play.google.com/store/apps/details?id=com.example")
    assert_equal "", VdpAtlasScraper::Country.host_of("https://play.google.com/store/apps/details?id=com.example")

    assert_equal "apps.apple.com", VdpAtlasScraper::Country.raw_host_of("https://apps.apple.com/app/id123")
    assert_equal "github.com", VdpAtlasScraper::Country.raw_host_of("https://github.com/org/repo")
    assert_equal "", VdpAtlasScraper::Country.raw_host_of("https://bugcrowd.com:443@other.example/example/brief")
  end

  def test_bugcrowd_absolute_brief_document_url
    bc = VdpAtlasScraper::Platforms::Bugcrowd.new
    assert_equal(
      "https://bugcrowd.com/example/brief.json",
      bc.send(:brief_document_url, "https://bugcrowd.com/example/brief")
    )
    assert_raises(RuntimeError) do
      bc.send(:brief_document_url, "https://evil.example/brief")
    end
    assert_raises(RuntimeError) do
      bc.send(:brief_document_url, "https://bugcrowd.com:443@other.example/brief")
    end
  end

  def test_bugcrowd_records_failed_id_when_fetch_program_returns_nil
    bc = VdpAtlasScraper::Platforms::Bugcrowd.new
    pages = {
      "https://bugcrowd.com/engagements.json?category=bug_bounty&sort_by=promoted&sort_direction=desc&page=1" => [
        { "engagements" => [{ "briefUrl" => "/engagements/forbidden-prog" }] }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements.json?category=bug_bounty&sort_by=promoted&sort_direction=desc&page=2" => [
        { "engagements" => [] }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements.json?category=vdp&sort_by=promoted&sort_direction=desc&page=1" => [
        { "engagements" => [] }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements/forbidden-prog" => ["Forbidden", 403]
    }
    bc.define_singleton_method(:fetch) { |url, _ctx = nil| pages.fetch(url) }

    programs = bc.scrape
    assert_equal [], programs
    assert_equal ["bc-forbidden-prog"], bc.failed_ids
  end

  def test_whitehub_accepts_store_and_github_urls_and_parses_dotted_vnd
    wh = VdpAtlasScraper::Platforms::WhiteHub.new

    play_asset = wh.send(:classify_target, "https://play.google.com/store/apps/details?id=vn.example.app", "Android")
    assert_equal "android", play_asset["type"]
    assert_equal "https://play.google.com/store/apps/details?id=vn.example.app", play_asset["target"]

    apple_asset = wh.send(:classify_target, "https://apps.apple.com/vn/app/example/id123456", "iOS")
    assert_equal "ios", apple_asset["type"]
    assert_equal "https://apps.apple.com/vn/app/example/id123456", apple_asset["target"]

    gh_asset = wh.send(:classify_target, "https://github.com/example/repo", "Source")
    assert_equal "source_code", gh_asset["type"]
    assert_equal "https://github.com/example/repo", gh_asset["target"]

    policy_assets = wh.send(:extract_assets_from_line, "Mobile: https://play.google.com/store/apps/details?id=vn.example.app and https://github.com/example/repo")
    assert_equal(
      ["https://play.google.com/store/apps/details?id=vn.example.app", "https://github.com/example/repo"],
      policy_assets.map { |a| a["target"] }
    )

    amt1, cur1, ok1 = wh.send(:reward_from_text, "Up to 1.500.000 VND")
    assert ok1
    assert_equal 1_500_000.0, amt1
    assert_equal "VND", cur1

    amt2, cur2, ok2 = wh.send(:reward_from_text, "Reward: VND 1.500.000")
    assert ok2
    assert_equal 1_500_000.0, amt2
    assert_equal "VND", cur2

    amt3, cur3, ok3 = wh.send(:reward_from_text, "10.000.000 VND")
    assert ok3
    assert_equal 10_000_000.0, amt3
    assert_equal "VND", cur3
  end

  def test_whitehub_preserves_non_http_rows_and_honors_type_column
    wh = VdpAtlasScraper::Platforms::WhiteHub.new
    targets_html = <<~HTML
      <table class="targets-table"><tbody>
        <tr><td>*.cystack.net</td><td>Website</td><td>In scope</td></tr>
        <tr><td>Desktop Software</td><td>Desktop</td><td>In scope</td></tr>
        <tr><td>Android App</td><td>Android</td><td>In scope</td></tr>
        <tr><td>iOS App</td><td>iOS</td><td>In scope</td></tr>
        <tr><td>Testing WhiteHub</td><td>Other</td><td>In scope</td></tr>
        <tr><td><a href="https://chrome.google.com/webstore/detail/example/abc">Extension</a></td><td>Desktop</td><td>In scope</td></tr>
        <tr><td><a href="https://github.com/example/repo">Source code</a></td><td>Source Code</td><td>Out of scope</td></tr>
        <tr><td>Legacy Client</td><td>Desktop</td><td>Out of scope</td></tr>
      </tbody></table>
    HTML
    in_scope, out_scope, known = wh.send(:parse_targets_html, targets_html)
    assert_equal true, known
    assert_equal(
      [
        ["*.cystack.net", "domain"],
        ["Desktop Software", "desktop"],
        ["Android App", "android"],
        ["iOS App", "ios"],
        ["Testing WhiteHub", "other"],
        ["https://chrome.google.com/webstore/detail/example/abc", "desktop"]
      ],
      in_scope.map { |a| [a["target"], a["type"]] }
    )
    assert_equal(
      [["https://github.com/example/repo", "source_code"], ["Legacy Client", "desktop"]],
      out_scope.map { |a| [a["target"], a["type"]] }
    )
    assert_equal "Desktop", in_scope[1]["type_label"]
    assert_equal "Other", in_scope[4]["type_label"]
  end

  def test_whitehub_missing_targets_table_is_unknown_not_zero
    wh = VdpAtlasScraper::Platforms::WhiteHub.new
    detail = lambda do |name|
      "<html><head><title>#{name} | WhiteHub</title></head><body><p>100 USD</p></body></html>"
    end
    pages = {
      "https://whitehub.net/programs" => [
        '<a href="/programs/missing-prog">Missing</a><a href="/programs/empty-prog">Empty</a>' \
        '<a href="/programs/gone-prog">Gone</a>',
        200
      ],
      "https://whitehub.net/en/programs" => ["", 200],
      "https://whitehub.net/en/programs/missing-prog" => [detail.call("Missing Prog"), 200],
      # No targets table and no explicit empty statement (the live
      # one-mount targets URL redirects back to the detail page).
      "https://whitehub.net/en/programs/missing-prog/targets" => [detail.call("Missing Prog"), 200],
      "https://whitehub.net/en/programs/missing-prog/bounty" => ["", 404],
      "https://whitehub.net/en/programs/empty-prog" => [detail.call("Empty Prog"), 200],
      "https://whitehub.net/en/programs/empty-prog/targets" => [
        "<html><body><div>No targets listed.</div></body></html>", 200
      ],
      "https://whitehub.net/en/programs/empty-prog/bounty" => ["", 404],
      "https://whitehub.net/en/programs/gone-prog" => [detail.call("Gone Prog"), 200],
      "https://whitehub.net/en/programs/gone-prog/targets" => ["", 404],
      "https://whitehub.net/en/programs/gone-prog/bounty" => ["", 404]
    }
    wh.define_singleton_method(:fetch) { |url| pages.fetch(url) }

    programs = wh.scrape
    assert_equal 3, programs.length

    missing = programs.find { |prog| prog["id"] == "wh-missing-prog" }
    assert_nil missing["scope_in_count"]
    assert_nil missing["scope_out_count"]
    refute wh.scopes_by_id.key?("wh-missing-prog")

    gone = programs.find { |prog| prog["id"] == "wh-gone-prog" }
    assert_nil gone["scope_in_count"]
    assert_nil gone["scope_out_count"]
    refute wh.scopes_by_id.key?("wh-gone-prog")

    empty = programs.find { |prog| prog["id"] == "wh-empty-prog" }
    assert_equal 0, empty["scope_in_count"]
    assert_equal 0, empty["scope_out_count"]
    assert_equal({ "in_scope" => [], "out_of_scope" => [] },
                 wh.scopes_by_id["wh-empty-prog"].slice("in_scope", "out_of_scope"))
  end

  def test_bugbop_where_to_test_heading_and_h1_name
    bb = VdpAtlasScraper::Platforms::Bugbop.new
    list_html = <<~HTML
      <ol>
        <li class="relative card"><h2><a href="/programs/11111111-1111-4111-8111-111111111111"><span></span>Kurodyne</a></h2><a rel="noopener noreferrer" href="https://kurodyne.example">https://kurodyne.example</a></li>
      </ol>
    HTML
    detail_html = <<~HTML
      <html><head><title>Kurodyne Bug Bounty | Bugbop</title></head><body>
      <h1 class="scroll-m-20 text-xl font-bold text-gray-900 sm:text-2xl wrap-anywhere">Kurodyne</h1>
      <a class="relative truncate hover:underline" href="https://kurodyne.example">https://kurodyne.example</a>
      <a href="/programs/11111111-1111-4111-8111-111111111111/reports/new">Report Bug</a>
      <div><span>Access</span><span><span>Public</span></span></div>
      <div><span>Bounty</span><span>$50 - $1200</span></div>
      <div class="lexxy-content">
        <h1>Description Heading Must Not Win</h1>
        <h3>Where to Test</h3>
        <p>Only these systems are in scope:</p>
        <ul><li><code>kurodyne.example</code> and <code>mcp.kurodyne.example</code></li><li>api.kurodyne.example</li></ul>
        <h3>Rules for Testing</h3>
        <ul><li>Use only accounts you own on accounts.kurodyne.example</li></ul>
      </div>
      </body></html>
    HTML
    pages = {
      "https://bugbop.com/public-programs" => [list_html, 200],
      "https://bugbop.com/programs/11111111-1111-4111-8111-111111111111" => [detail_html, 200]
    }
    bb.define_singleton_method(:fetch) { |url| pages.fetch(url) }

    programs = bb.scrape
    assert_equal 1, programs.length
    prog = programs[0]
    assert_equal "Kurodyne", prog["name"]
    assert_equal 2, prog["scope_in_count"]
    assert_nil prog["scope_out_count"]
    assert_equal(
      ["kurodyne.example and mcp.kurodyne.example", "api.kurodyne.example"],
      bb.scopes_by_id[prog["id"]]["in_scope"].map { |a| a["target"] }
    )

    # Title fallback strips the platform suffix.
    assert_equal "Acme Bug Bounty",
                 bb.send(:extract_detail_name, "<html><head><title>Acme Bug Bounty | Bugbop</title></head></html>")
  end

  def test_bugbase_structured_scope_exclusion_and_bounty_info
    bb = VdpAtlasScraper::Platforms::Bugbase.new

    scope_groups = [
      {
        "_id" => "sg-in",
        "groupName" => "In Scope",
        "isInScope" => true,
        "assets" => %w[a_dup a2 a1]
      },
      {
        "_id" => "sg-out",
        "groupName" => "Out of Scope",
        "isInScope" => false,
        "assets" => %w[a2 a3]
      }
    ]
    assets_by_id = {
      "a1" => {
        "_id" => "a1", "url" => "https://example.com", "assetType" => "web",
        "assetName" => "Example Web", "labels" => %w[Production Marketing],
        "status" => "active", "updatedAt" => "2025-01-01T09:43:34.163Z",
        "resolvedBugsCount" => 9, "resolvedBugsPercentage" => 90,
        "totalSubmissions" => 10, "whitelistRequirements" => %w[email phone],
        "customWhitelistDescription" => "TestFlight ID"
      },
      "a2" => {
        "_id" => "a2", "url" => "https://excluded.example.com", "assetType" => "web",
        "assetName" => "Excluded", "labels" => [], "status" => "active",
        "updatedAt" => "2022-09-19T14:27:45.000Z",
        "resolvedBugsCount" => 0, "resolvedBugsPercentage" => 0,
        "whitelistRequirements" => []
      },
      "a_dup" => { "_id" => "a_dup", "url" => "https://example.com", "assetType" => "web" },
      "a3" => { "_id" => "a3", "url" => "https://admin.example.com", "assetType" => "api" }
    }

    scope_in, scope_out, total_refs = bb.send(:resolve_scope_assets, scope_groups, assets_by_id)
    assert_equal 5, total_refs
    assert_equal(
      [{
        "target" => "https://example.com", "type" => "web", "scope_group_id" => "sg-in",
        "asset_name" => "Example Web", "labels" => %w[Production Marketing],
        "status" => "active", "updated_at" => "2025-01-01T09:43:34Z",
        "resolved_bugs_count" => 9, "resolved_bugs_percentage" => 90,
        "total_submissions" => 10, "whitelist_requirements" => %w[email phone],
        "custom_whitelist_description" => "TestFlight ID"
      }],
      scope_in
    )
    assert_equal(
      [
        {
          "target" => "https://admin.example.com", "type" => "api", "scope_group_id" => "sg-out",
          "asset_name" => nil, "labels" => [], "status" => nil, "updated_at" => nil,
          "resolved_bugs_count" => nil, "resolved_bugs_percentage" => nil,
          "total_submissions" => nil, "whitelist_requirements" => nil,
          "custom_whitelist_description" => nil
        },
        {
          "target" => "https://excluded.example.com", "type" => "web", "scope_group_id" => "sg-out",
          "asset_name" => "Excluded", "labels" => [], "status" => "active",
          "updated_at" => "2022-09-19T14:27:45Z",
          "resolved_bugs_count" => 0, "resolved_bugs_percentage" => 0,
          "total_submissions" => nil, "whitelist_requirements" => [],
          "custom_whitelist_description" => nil
        }
      ],
      scope_out
    )

    offers, r_min, r_max, cur = bb.send(
      :bounty_info,
      { "programType" => "bugbounty", "minBounty" => 0, "maxBounty" => 0 },
      {},
      [],
      nil
    )
    assert_equal true, offers
    assert_nil r_min
    assert_nil r_max
    assert_nil cur

    # Stale top-level bountyVals on a VDP with zeroed scopeGroups must not advertise bounties
    vdp_offers, vdp_min, vdp_max, vdp_cur = bb.send(
      :bounty_info,
      {
        "programType" => "vdp",
        "minBounty" => 0,
        "maxBounty" => 0,
        "bountyVals" => { "low" => "2.14", "medium" => "4.29", "high" => "6.73", "critical" => "11.02" }
      },
      { "programType" => "vdp" },
      [
        {
          "isInScope" => true,
          "rewards" => [],
          "bountyVals" => { "low" => "0", "medium" => "0", "high" => "0", "critical" => "0" }
        }
      ],
      "USD"
    )
    assert_equal false, vdp_offers
    assert_nil vdp_min
    assert_nil vdp_max
    assert_nil vdp_cur
  end

  def test_secuna_scope_sections
    sec = VdpAtlasScraper::Platforms::Secuna.new
    md = <<~MD
      # Program Policy
      Reference: https://policy-ref.example.org

      ## In Scope
      ### Websites
      app.example.com

      ## Out of Scope
      legacy.example.com

      ## Rules
      Do not attack other.example.net
    MD

    in_domains, out_domains = sec.send(:parse_scope_domains, md)
    assert_equal ["app.example.com"], in_domains
    assert_equal ["legacy.example.com"], out_domains
  end

  def test_intigriti_ignores_out_of_scope_domains_for_metadata
    ig = VdpAtlasScraper::Platforms::Intigriti.new
    h = {
      "companyHandle" => "acme",
      "handle" => "prog",
      "name" => "Acme Program",
      "minBounty" => { "value" => 100, "currency" => "EUR" },
      "maxBounty" => { "value" => 1000, "currency" => "EUR" }
    }
    sp = {
      "assetsCollection" => [
        {
          "createdAt" => 1,
          "content" => {
            "assetsAndGroups" => [
              { "name" => "company.de", "typeId" => 1, "bountyTierId" => 2 },
              { "name" => "agency.gov.uk", "typeId" => 1, "bountyTierId" => 5 },
              { "name" => "council.gov.uk", "typeId" => 1, "bountyTierId" => 5 }
            ]
          }
        }
      ]
    }

    prog = ig.send(:map_program, h, sp)
    assert_equal "DE", prog["country_code"]
    assert_equal "unknown", prog["org_type"]
    assert_equal 1, prog["scope_in_count"]
    assert_equal 2, prog["scope_out_count"]
  end

  def test_signalfisher_marks_enrichment_skipped_without_api_key
    prev = ENV["FIRECRAWL_API_KEY"]
    ENV["FIRECRAWL_API_KEY"] = ""
    sf = VdpAtlasScraper::Platforms::SignalFisher.new
    sf.instance_variable_set(:@enrichment_skipped, false)
    res = sf.firecrawl_bug_bounty_programs("2026-12-12", 0)
    assert_equal [], res
    assert_equal true, sf.enrichment_skipped
  ensure
    ENV["FIRECRAWL_API_KEY"] = prev
  end

  def test_hackenproof_scrapes_bounty_and_vdp_with_caches_and_failed_ids
    hp = VdpAtlasScraper::Platforms::Hackenproof.new
    company_calls = 0
    responses = {
      "https://hackenproof.com/programs-api/programs?not_audits=true&page=1&per_page=100" => [
        {
          "programs" => [
            { "slug" => "acme-bounty", "title" => "Acme Bounty", "state" => "published", "status" => { "name" => "Active" }, "min_bounty" => "100.0", "max_bounty" => "50000.0", "managed_by_company_name" => "HackenProof" },
            { "slug" => "forbidden-prog", "title" => "Forbidden Prog" }
          ],
          "next_page" => 2
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/programs?not_audits=true&page=2&per_page=100" => [
        {
          "programs" => [
            { "slug" => "acme-closed", "title" => "Acme Closed", "state" => "published", "status" => { "name" => "Completed" }, "min_bounty" => "0.0", "max_bounty" => "0.0", "managed_by_company_name" => "Acme" }
          ],
          "next_page" => nil
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/vdp_programs?page=1&per_page=100" => [
        {
          "programs" => [
            { "slug" => "uni-vdp", "title" => "Uni VDP", "program_type" => "vdp", "state" => "paused", "status" => { "name" => nil }, "managed_by_company_name" => "Hacken" }
          ],
          "next_page" => nil
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/programs/acme-bounty" => [
        {
          "slug" => "acme-bounty",
          "title" => "Acme Bounty",
          "company" => { "slug" => "acme" },
          "min_bounty" => "100.0",
          "max_bounty" => "50000.0",
          "state" => "published",
          "status" => { "name" => "Active" },
          "audit_program" => false,
          "deposit" => true,
          "hai_reward" => 25,
          "hacker_ranks_count" => 37,
          "new_program" => true,
          "program_of_the_week" => false,
          "logo" => "/uploads/bounty_program/logo/abc/logo.png?timestamp=123",
          "focus_area" => "Web app focus",
          "managed_by_company_name" => "HackenProof",
          "scopes" => [
            { "id" => "scope-1", "position" => 0, "target" => "app.acme.de", "title" => "Web", "criticality" => "Critical", "target_description" => "Main app", "out_of_scope" => false },
            { "id" => "scope-2", "position" => 1, "target" => "excluded.gov.uk", "title" => "Web", "criticality" => "None", "target_description" => "", "out_of_scope" => true }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/programs/forbidden-prog" => ["Forbidden", 403],
      "https://hackenproof.com/programs-api/programs/acme-closed" => [
        {
          "slug" => "acme-closed",
          "title" => "Acme Closed",
          "company" => { "slug" => "acme" },
          "min_bounty" => "0.0",
          "max_bounty" => "0.0",
          "state" => "published",
          "status" => { "name" => "Completed" },
          "managed_by_company_name" => "",
          "scopes" => [
            { "target" => "legacy.acme.de", "out_of_scope" => false }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/vdp_programs/uni-vdp" => [
        {
          "slug" => "uni-vdp",
          "title" => "Uni VDP",
          "program_type" => "vdp",
          "company" => { "slug" => "uni" },
          "state" => "paused",
          "status" => { "name" => nil },
          "managed_by_company_name" => "Hacken",
          "scopes" => [
            { "target" => "https://portal.uni.ac.id", "out_of_scope" => false },
            { "target" => "excluded.gov.uk", "out_of_scope" => true }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/companies/acme" => [
        {
          "website_link" => "https://acme.example.com/",
          "twitter_link" => "https://x.com/acme",
          "telegram_link" => "https://t.me/acme",
          "discord_link" => "",
          "linkedin_link" => "https://www.linkedin.com/company/acme",
          "contact_us_link" => "https://acme.example.com/contact",
          "bounty_programs_count" => 4,
          "vdp_programs_count" => 1,
          "submissions" => 342,
          "tvl" => 0,
          "kyc" => false,
          "max_bounty" => 250_000,
          "created_at" => "May 14, 2025",
          "last_program_published_at" => "November 27, 2026"
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/companies/uni" => [
        { "website_link" => "" }.to_json,
        200
      ]
    }
    hp.define_singleton_method(:fetch) do |url|
      company_calls += 1 if url == "https://hackenproof.com/programs-api/companies/acme"
      responses.fetch(url)
    end

    programs = hp.scrape
    assert_equal ["hp-forbidden-prog"], hp.failed_ids
    assert_equal 1, company_calls
    assert_equal 2, programs.length

    bounty, vdp = programs
    assert_equal "hp-acme-bounty", bounty["id"]
    assert_equal "hackenproof", bounty["platform"]
    assert_equal "https://hackenproof.com/programs/acme-bounty", bounty["program_url"]
    assert_equal "https://acme.example.com/", bounty["website"]
    assert_equal "GLOBAL", bounty["country_code"]
    assert_equal "unknown", bounty["org_type"]
    assert_equal true, bounty["offers_bounties"]
    assert_equal 100.0, bounty["reward_min"]
    assert_equal 50_000.0, bounty["reward_max"]
    assert_equal "USD", bounty["reward_currency"]
    assert_equal 1, bounty["scope_in_count"]
    assert_equal 1, bounty["scope_out_count"]
    assert_equal "open", bounty["submission_state"]
    assert_equal true, bounty["managed"]
    bounty_pd = bounty["platform_data"]
    assert_equal "https://x.com/acme", bounty_pd["company_twitter_link"]
    assert_equal "https://t.me/acme", bounty_pd["company_telegram_link"]
    assert_nil bounty_pd["company_discord_link"]
    assert_equal "https://www.linkedin.com/company/acme", bounty_pd["company_linkedin_link"]
    assert_equal "https://acme.example.com/contact", bounty_pd["company_contact_us_link"]
    assert_equal 4, bounty_pd["company_bounty_programs_count"]
    assert_equal 1, bounty_pd["company_vdp_programs_count"]
    assert_equal 342, bounty_pd["company_submissions"]
    assert_equal 0, bounty_pd["company_tvl"]
    assert_equal false, bounty_pd["company_kyc"]
    assert_equal 250_000, bounty_pd["company_max_bounty"]
    assert_equal "2025-05-14", bounty_pd["company_created_at"]
    assert_equal "2026-11-27", bounty_pd["company_last_program_published_at"]
    assert_equal "published", bounty_pd["state"]
    assert_equal "Active", bounty_pd["status_name"]
    assert_equal false, bounty_pd["audit_program"]
    assert_equal true, bounty_pd["deposit"]
    assert_equal 25, bounty_pd["hai_reward"]
    assert_equal 37, bounty_pd["hacker_ranks_count"]
    assert_equal true, bounty_pd["new_program"]
    assert_equal false, bounty_pd["program_of_the_week"]
    assert_equal "https://hackenproof.com/uploads/bounty_program/logo/abc/logo.png?timestamp=123", bounty_pd["logo_url"]
    assert_equal "Web app focus", bounty_pd["focus_area"]
    assert_equal(
      [{ "target" => "app.acme.de", "type" => "Web", "criticality" => "Critical", "id" => "scope-1", "position" => 0, "target_description" => "Main app" }],
      hp.scopes_by_id["hp-acme-bounty"]["in_scope"]
    )
    assert_equal(
      [{ "target" => "excluded.gov.uk", "type" => "Web", "criticality" => "None", "id" => "scope-2", "position" => 1, "target_description" => nil }],
      hp.scopes_by_id["hp-acme-bounty"]["out_of_scope"]
    )

    assert_equal "hp-uni-vdp", vdp["id"]
    assert_equal "paused", vdp["submission_state"]
    assert_equal true, vdp["managed"]
    assert_equal "https://hackenproof.com/vdp-programs/uni-vdp", vdp["program_url"]
    assert_nil vdp["website"]
    assert_equal "ID", vdp["country_code"]
    assert_equal "education", vdp["org_type"]
    assert_equal false, vdp["offers_bounties"]
    assert_nil vdp["reward_max"]
    assert_equal "paused", vdp["submission_state"]
    assert_equal true, vdp["managed"]
    # VDP detail/company payloads without the new fields emit honest nulls.
    assert_equal "paused", vdp["platform_data"]["state"]
    assert_nil vdp["platform_data"]["status_name"]
    assert_nil vdp["platform_data"]["audit_program"]
    assert_nil vdp["platform_data"]["deposit"]
    assert_nil vdp["platform_data"]["hai_reward"]
    assert_nil vdp["platform_data"]["logo_url"]
    assert_nil vdp["platform_data"]["focus_area"]
    assert_nil vdp["platform_data"]["company_twitter_link"]
    assert_nil vdp["platform_data"]["company_created_at"]
    assert_nil vdp["platform_data"]["company_max_bounty"]

    assert_nil hp.send(:normalize_website, "bad url with space")
    assert_nil hp.send(:normalize_website, "https://user:pass@example.com")
    assert_equal "https://example.org", hp.send(:normalize_website, "example.org")
  end

  def test_bugbop_scrapes_status_scopes_and_holds_back_unparsed_programs
    bb = VdpAtlasScraper::Platforms::Bugbop.new
    list_html = <<~HTML
      <ol>
        <li class="relative card"><a href="/programs/555f7538-f1de-486c-b0d3-8c9b1ba79eac"><span></span>Bugbop Test Program</a></li>
        <li class="relative card"><h2><a href="/programs/11111111-1111-4111-8111-111111111111"><span></span>Public Paused Corp</a></h2><a rel="noopener noreferrer" href="https://acme.co.id">https://acme.co.id</a></li>
        <li class="relative card"><h2><a href="/programs/22222222-2222-4222-8222-222222222222"><span></span>Restricted Tuple Style</a></h2><a rel="noopener noreferrer" href="https://tuple.example">https://tuple.example</a></li>
        <li class="relative card"><h2><a href="/programs/33333333-3333-4333-8333-333333333333"><span></span>Swag Sync Style</a></h2><a rel="noopener noreferrer" href="https://swag.example">https://swag.example</a></li>
        <li class="relative card"><h2><a href="/programs/44444444-4444-4444-8444-444444444444"><span></span>Policy Only Missing Scope</a></h2><a rel="noopener noreferrer" href="https://policyonly.example">https://policyonly.example</a></li>
        <li class="relative card"><h2><a href="/programs/55555555-5555-4555-8555-555555555555"><span></span>Broken Bounty Card</a></h2><a rel="noopener noreferrer" href="https://broken.example">https://broken.example</a></li>
      </ol>
    HTML

    public_paused_detail = <<~HTML
      <html><head><title>Public Paused Corp</title></head><body>
      <div class="bg-white p-6">
        <p class="text-xl font-bold text-gray-900 sm:text-2xl">Public Paused Corp</p>
        <a class="relative truncate hover:underline" target="_blank" rel="noopener noreferrer" href="https://acme.co.id">https://acme.co.id</a>
        <a href="/programs/11111111-1111-4111-8111-111111111111/reports/new">Report Bug</a>
        <div><span>Access</span><span><span>Public</span></span></div>
        <div><span>Bounty</span><span><span>Paused</span></span></div>
      </div>
      <div class="lexxy-content">
        <p><br>&nbsp;<strong>In-Scope Assets</strong></p>
        <ul><li>Main App: https://app.acme.co.id</li><li>API: api.acme.co.id</li></ul>
        <p><br>&nbsp;<strong>Out-of-Scope Assets</strong></p>
        <ul><li>Third-party vendors</li></ul>
        <p><br>&nbsp;<strong>Vulnerabilities We're Interested In</strong></p>
        <ul><li>XSS</li><li>SQLi</li></ul>
        <p><br>&nbsp;<strong>Vulnerabilities Out-of-Scope</strong></p>
        <ul><li>SPF/DMARC</li></ul>
        <p><strong>Legal Safe Harbor</strong></p>
        <p>We authorize good-faith research and will not initiate legal action.</p>
      </div></body></html>
    HTML

    restricted_tuple_detail = <<~HTML
      <html><head><title>Restricted Tuple Style</title></head><body>
      <div class="bg-white p-6">
        <p class="text-xl font-bold text-gray-900 sm:text-2xl">Restricted Tuple Style</p>
        <a class="relative truncate hover:underline" target="_blank" rel="noopener noreferrer" href="https://tuple.example">https://tuple.example</a>
        <a href="/users/sign_in">Request Access</a>
        <div><span>Access</span><span><span>Restricted</span></span></div>
        <div><span>Bounty</span><span>$50 - $25,000</span></div>
      </div>
      <div class="lexxy-content">
        <h3>Testing scope</h3>
        <p>In scope:</p>
        <ul><li>staging.tuple.example</li><li>CLI client</li><li>Desktop client</li></ul>
        <h4>Excluded systems and code</h4>
        <p>Do not test production.tuple.example.</p>
        <p>Legacy desktop client is out of scope.</p>
        <h4>Excluded findings</h4>
        <p>Out of scope:</p>
        <ul><li>Missing headers</li></ul>
        <h4>Trust model</h4>
        <p>In scope:</p>
        <ul><li>Joining a call uninvited</li></ul>
      </div></body></html>
    HTML

    swag_sync_detail = <<~HTML
      <html><head><title>Swag Sync Style</title></head><body>
      <div class="bg-white p-6">
        <p class="text-xl font-bold text-gray-900 sm:text-2xl">Swag Sync Style</p>
        <a class="relative truncate hover:underline" target="_blank" rel="noopener noreferrer" href="https://swag.example">https://swag.example</a>
        <a href="/programs/33333333-3333-4333-8333-333333333333/reports/new">Report Bug</a>
        <div><span>Access</span><span><span>Public</span></span></div>
        <div><span>Bounty</span><span>Swag or Store Credit</span></div>
      </div>
      <div class="lexxy-content">
        <h3>✅ IN SCOPE (the ONLY thing we pay bounties for)</h3>
        <ul><li>https://portal.swag.example</li></ul>
        <h3>❌ OUT OF SCOPE (you will NOT be paid for any of these)</h3>
        <ul>
          <li>swag.example marketing WordPress site</li>
          <li>Non-critical subdomains.</li>
          <li>Typos and cosmetic issues.</li>
          <li>Email SPF, DKIM, DMARC records.</li>
        </ul>
      </div></body></html>
    HTML

    policy_only_detail = <<~HTML
      <html><head><title>Policy Only Missing Scope</title></head><body>
      <div class="bg-white p-6">
        <p class="text-xl font-bold text-gray-900 sm:text-2xl">Policy Only Missing Scope</p>
        <a class="relative truncate hover:underline" target="_blank" rel="noopener noreferrer" href="https://policyonly.example">https://policyonly.example</a>
        <a href="/users/sign_in">Request Access</a>
        <div><span>Access</span><span><span>Restricted</span></span></div>
        <div><span>Bounty</span><span>$0 - $1200</span></div>
      </div>
      <div class="lexxy-content">
        <h1>Disclosure Policy</h1><p>Report bugs responsibly.</p>
        <h1>Exclusions</h1><ul><li>Denial of service</li></ul>
      </div></body></html>
    HTML

    broken_bounty_detail = <<~HTML
      <html><head><title>Broken Bounty Card</title></head><body>
      <div class="bg-white p-6">
        <p class="text-xl font-bold text-gray-900 sm:text-2xl">Broken Bounty Card</p>
        <a href="/programs/55555555-5555-4555-8555-555555555555/reports/new">Report Bug</a>
        <div><span>Access</span><span><span>Public</span></span></div>
        <div><span>Bounty</span><span>TBD Later</span></div>
      </div>
      <div class="lexxy-content">
        <p>In-Scope Assets</p><ul><li>https://broken.example</li></ul>
      </div></body></html>
    HTML

    pages = {
      "https://bugbop.com/public-programs" => [list_html, 200],
      "https://bugbop.com/programs/11111111-1111-4111-8111-111111111111" => [public_paused_detail, 200],
      "https://bugbop.com/programs/22222222-2222-4222-8222-222222222222" => [restricted_tuple_detail, 200],
      "https://bugbop.com/programs/33333333-3333-4333-8333-333333333333" => [swag_sync_detail, 200],
      "https://bugbop.com/programs/44444444-4444-4444-8444-444444444444" => [policy_only_detail, 200],
      "https://bugbop.com/programs/55555555-5555-4555-8555-555555555555" => [broken_bounty_detail, 200]
    }
    bb.define_singleton_method(:fetch) do |url|
      raise "should not fetch skipped test program" if url.include?("555f7538-f1de-486c-b0d3-8c9b1ba79eac")

      pages.fetch(url)
    end

    programs = bb.scrape
    assert_equal 4, programs.length
    assert_equal(
      [
        "bugbop-55555555-5555-4555-8555-555555555555"
      ],
      bb.failed_ids
    )

    p4 = programs.find { |p| p["id"] == "bugbop-44444444-4444-4444-8444-444444444444" }
    refute_nil p4
    assert_nil p4["scope_in_count"]
    assert_nil p4["scope_out_count"]
    assert_equal "unknown", p4["safe_harbor"]

    p1 = programs.find { |p| p["id"] == "bugbop-11111111-1111-4111-8111-111111111111" }
    assert_equal "open", p1["submission_state"]
    assert_equal false, p1["offers_bounties"]
    assert_nil p1["reward_min"]
    assert_nil p1["reward_max"]
    assert_nil p1["reward_currency"]
    assert_equal "unknown", p1["safe_harbor"]
    assert_equal "ID", p1["country_code"]
    assert_equal 2, p1["scope_in_count"]
    assert_equal 1, p1["scope_out_count"]

    p2 = programs.find { |p| p["id"] == "bugbop-22222222-2222-4222-8222-222222222222" }
    assert_equal "invite_only", p2["submission_state"]
    assert_equal true, p2["offers_bounties"]
    assert_equal 50, p2["reward_min"]
    assert_equal 25_000, p2["reward_max"]
    assert_equal "USD", p2["reward_currency"]
    assert_equal "unknown", p2["safe_harbor"]
    assert_equal 3, p2["scope_in_count"]
    assert_equal 2, p2["scope_out_count"]

    p3 = programs.find { |p| p["id"] == "bugbop-33333333-3333-4333-8333-333333333333" }
    assert_equal "open", p3["submission_state"]
    assert_equal false, p3["offers_bounties"]
    assert_nil p3["reward_max"]
    assert_equal 1, p3["scope_in_count"]
    assert_equal 2, p3["scope_out_count"]
  end

  def test_standoff365_scrapes_api_and_ssr_with_json_fixtures
    stub_http = Object.new
    dynamic_build_id = "testBuild123"
    rotated_build_id = "rotatedBuild456"

    page1_json = {
      "items" => [
        {
          "id" => 414, "slug" => "flowwow", "name" => "Flowwow RU",
          "status" => "published", "terms" => "only_vuln",
          "visibility" => "public", "withConfirmation" => false,
          "needsConfirmation" => false, "finished" => false,
          "archivedAt" => nil, "reportsForbidden" => false,
          "rewardKind" => "money", "standoffTriage" => false,
          "triageType" => "full", "hasTriagers" => true,
          "firstResponseTargetSeconds" => nil, "decisionTargetSeconds" => nil,
          "payoutTargetSeconds" => nil,
          "createdAt" => "2022-05-18T16:27:20.055122Z",
          "updatedAt" => "2026-10-15T11:01:58.017650Z",
          "contractType" => "agency", "withContract" => true,
          "participationFormat" => "solo", "canShareRewards" => true,
          "duplicateRules" => false, "enableVpn" => false,
          "triageEnabled" => true, "needsKyc" => false,
          "personalEntrepreneursAllowed" => false,
          "participantsCount" => nil, "isExternalPartnerProgram" => false
        },
        {
          "id" => 86, "slug" => "gov_portal", "name" => "Gov Portal RU",
          "status" => "published", "terms" => "only_vuln",
          "visibility" => "public", "withConfirmation" => false,
          "needsConfirmation" => false, "finished" => false,
          "archivedAt" => nil, "reportsForbidden" => false,
          "rewardKind" => "money", "standoffTriage" => false,
          "triageType" => "no", "hasTriagers" => nil
        },
        {
          "id" => 683, "slug" => "wildberries_ns", "name" => "Wildberries NTE",
          "status" => "published", "terms" => "only_risks",
          "visibility" => "public", "withConfirmation" => false,
          "rewardKind" => "money"
        }
      ],
      "page" => 1, "total" => 2, "totalEntries" => 5
    }.to_json

    page2_json = {
      "items" => [
        {
          "id" => 689, "slug" => "metascan", "name" => "METASCAN",
          "status" => "published", "terms" => "only_vuln",
          "visibility" => "public", "withConfirmation" => true,
          "needsConfirmation" => true, "finished" => false,
          "archivedAt" => nil, "reportsForbidden" => false,
          "rewardKind" => "money", "standoffTriage" => false,
          "triageType" => "no", "hasTriagers" => nil
        },
        {
          "id" => 999, "slug" => "broken_prog", "name" => "Broken Scope",
          "status" => "published", "terms" => "only_vuln",
          "visibility" => "public", "withConfirmation" => false,
          "finished" => false, "archivedAt" => nil,
          "reportsForbidden" => false, "rewardKind" => "money"
        },
        {
          "id" => 17, "slug" => "old_archived", "name" => "Old Archived",
          "status" => "archived", "terms" => "only_vuln",
          "visibility" => "public", "withConfirmation" => false,
          "finished" => true, "archivedAt" => "2024-08-09T14:03:53Z"
        }
      ],
      "page" => 2, "total" => 2, "totalEntries" => 5
    }.to_json

    programs_html = %(<html lang="en-US"><script id="__NEXT_DATA__" type="application/json">#{
      { "buildId" => dynamic_build_id, "props" => { "pageProps" => {} } }.to_json
    }</script></html>)

    flowwow_ssr = {
      "pageProps" => {
        "program" => {
          "id" => 414, "name" => "Flowwow",
          # Detail carries SLA targets the listing leaves null; detail
          # isExternalPartnerProgram is null and must fall back to listing.
          "firstResponseTargetSeconds" => 864_000,
          "decisionTargetSeconds" => 1_728_000,
          "payoutTargetSeconds" => 3_456_000,
          "isExternalPartnerProgram" => nil,
          "vendor" => {
            "id" => 2, "name" => "Flowwow Vendor", "shortName" => "flowwow",
            "status" => "active", "partnerName" => nil, "partnerId" => 1,
            "created" => "2022-05-18T16:27:06.783592Z",
            "lastModified" => "2026-12-21T06:24:57.660580Z",
            "publishedAt" => "2022-05-18T16:27:06.783592Z",
            "description" => "do not emit"
          }
        },
        "reward" => {
          "currency" => "rub",
          "onlyMaxPayment" => false,
          "none" => { "minReward" => 0, "maxReward" => 5000 },
          "low" => { "minReward" => 5000, "maxReward" => 10_000 },
          "medium" => { "minReward" => 10_000, "maxReward" => 20_000 },
          "high" => { "minReward" => 20_000, "maxReward" => 50_000 },
          "critical" => { "minReward" => 50_000, "maxReward" => 70_000 }
        }
      }
    }.to_json

    gov_ssr_html = %(<html lang="en-US"><script id="__NEXT_DATA__" type="application/json">#{
      {
        "buildId" => rotated_build_id,
        "props" => {
          "pageProps" => {
            "program" => { "id" => 86, "name" => "Portal Services" },
            "reward" => {
              "currency" => "rub",
              "onlyMaxPayment" => true,
              "none" => { "minReward" => 0, "maxReward" => 0 },
              "low" => { "minReward" => 0, "maxReward" => 0 },
              "critical" => { "minReward" => 0, "maxReward" => 250_000 }
            }
          }
        }
      }.to_json
    }</script></html>)

    metascan_ssr = {
      "pageProps" => {
        "program" => { "id" => 689, "name" => "METASCAN" },
        "reward" => {
          "currency" => "rub",
          "onlyMaxPayment" => false,
          "none" => { "minReward" => 0, "maxReward" => 0 },
          "low" => { "minReward" => 0, "maxReward" => 30_000 },
          "critical" => { "minReward" => 250_000, "maxReward" => 500_000 }
        }
      }
    }.to_json

    broken_ssr = {
      "pageProps" => {
        "program" => { "id" => 999, "name" => "Broken Scope" },
        "reward" => {
          "currency" => "rub",
          "onlyMaxPayment" => false,
          "low" => { "minReward" => 1000, "maxReward" => 5000 }
        }
      }
    }.to_json

    flowwow_scopes = [
      {
        "id" => 41, "appTypeId" => 2,
        "programId" => 414,
        "severity" => "none",
        "appTypeName" => "Domain",
        "scope" => "https://flowwow.com/\napis.flowwow.com"
      },
      {
        "id" => 42, "appTypeId" => 5,
        "programId" => 414,
        "severity" => "none",
        "appTypeName" => "Android: Play Store",
        "scope" => "https://play.google.com/store/apps/details?id=com.flowwow"
      }
    ].to_json

    gov_scopes = [
      {
        "programId" => 86,
        "severity" => "critical",
        "appTypeName" => "Domain",
        "scope" => "portal.gov.ru\napi.gov.ru"
      },
      {
        "programId" => 86,
        "severity" => "none",
        "appTypeName" => "Wildcard",
        "scope" => "Out-of-Scope\n\\*-legacy.gov.ru\nstandoff365 note https://bugbounty.standoff365.com/programs/other"
      }
    ].to_json

    responses = {
      "https://api.standoff365.com/api/bug-bounty/program?page=1" => [200, page1_json],
      "https://api.standoff365.com/api/bug-bounty/program?page=2" => [200, page2_json],
      "https://bugbounty.standoff365.com/en-US/programs" => [200, programs_html],
      "https://bugbounty.standoff365.com/_next/data/#{dynamic_build_id}/en-US/programs/flowwow.json" => [200, flowwow_ssr],
      "https://api.standoff365.com/api/bug-bounty/program/scope?program_id=414&sort=severity" => [200, flowwow_scopes],
      "https://bugbounty.standoff365.com/_next/data/#{dynamic_build_id}/en-US/programs/gov_portal.json" => [404, "Not Found"],
      "https://bugbounty.standoff365.com/en-US/programs/gov_portal" => [200, gov_ssr_html],
      "https://api.standoff365.com/api/bug-bounty/program/scope?program_id=86&sort=severity" => [200, gov_scopes],
      "https://bugbounty.standoff365.com/_next/data/#{rotated_build_id}/en-US/programs/metascan.json" => [200, metascan_ssr],
      "https://bugbounty.standoff365.com/_next/data/#{rotated_build_id}/en-US/programs/broken_prog.json" => [200, broken_ssr],
      "https://api.standoff365.com/api/bug-bounty/program/scope?program_id=999&sort=severity" => [500, "Server Error"]
    }

    stub_http.define_singleton_method(:get) do |url, headers: {}|
      raise "should not request restricted scope for confirmation program" if url.include?("program_id=689")
      raise "should not request NTE details under current schema" if url.include?("wildberries_ns") || url.include?("program_id=683")
      raise "should not request archived program" if url.include?("old_archived")

      status, body = responses.fetch(url) { raise "unexpected URL: #{url}" }
      VdpAtlasScraper::HttpClient::Response.new(status, body, {})
    end

    scraper = VdpAtlasScraper::Platforms::Standoff365.new(http: stub_http)
    programs = scraper.scrape

    assert_equal 3, programs.length
    assert_equal ["standoff365-999"], scraper.failed_ids

    p1 = programs.find { |p| p["id"] == "standoff365-414" }
    assert_equal "standoff365", p1["platform"]
    assert_equal "Flowwow", p1["name"]
    assert_nil p1["website"]
    assert_equal "GLOBAL", p1["country_code"]
    assert_equal "unknown", p1["safe_harbor"]
    assert_equal true, p1["offers_bounties"]
    assert_equal 5000, p1["reward_min"]
    assert_equal 70_000, p1["reward_max"]
    assert_equal "RUB", p1["reward_currency"]
    assert_equal 3, p1["scope_in_count"]
    assert_equal 0, p1["scope_out_count"]
    assert_equal "open", p1["submission_state"]
    assert_equal true, p1["managed"]
    p1_pd = p1["platform_data"]
    assert_equal 864_000, p1_pd["first_response_target_seconds"]
    assert_equal 1_728_000, p1_pd["decision_target_seconds"]
    assert_equal 3_456_000, p1_pd["payout_target_seconds"]
    assert_equal false, p1_pd["reports_forbidden"]
    assert_equal true, p1_pd["has_triagers"]
    assert_equal false, p1_pd["finished"]
    assert_equal "2022-05-18T16:27:20Z", p1_pd["created_at"]
    assert_equal "2026-10-15T11:01:58Z", p1_pd["updated_at"]
    assert_equal "agency", p1_pd["contract_type"]
    assert_equal true, p1_pd["with_contract"]
    assert_equal "solo", p1_pd["participation_format"]
    assert_equal true, p1_pd["can_share_rewards"]
    assert_equal false, p1_pd["duplicate_rules"]
    assert_equal false, p1_pd["enable_vpn"]
    assert_equal true, p1_pd["triage_enabled"]
    assert_equal false, p1_pd["needs_kyc"]
    assert_equal false, p1_pd["personal_entrepreneurs_allowed"]
    assert_nil p1_pd["participants_count"]
    assert_equal false, p1_pd["is_external_partner_program"]
    assert_equal "2022-05-18T16:27:06Z", p1_pd["vendor"]["created"]
    assert_equal "2026-12-21T06:24:57Z", p1_pd["vendor"]["last_modified"]
    assert_equal "2022-05-18T16:27:06Z", p1_pd["vendor"]["published_at"]
    refute p1_pd["vendor"].key?("description")
    flowwow_assets = scraper.scopes_by_id["standoff365-414"]["in_scope"]
    assert_equal [41, 41, 42], flowwow_assets.map { |a| a["id"] }.sort
    assert_equal [2, 2, 5], flowwow_assets.map { |a| a["app_type_id"] }.sort

    p2 = programs.find { |p| p["id"] == "standoff365-86" }
    assert_equal "Portal Services", p2["name"]
    assert_nil p2["website"]
    assert_equal "RU", p2["country_code"]
    assert_equal "government", p2["org_type"]
    assert_nil p2["reward_min"]
    assert_equal 250_000, p2["reward_max"]
    assert_equal "RUB", p2["reward_currency"]
    assert_equal 2, p2["scope_in_count"]
    assert_equal 2, p2["scope_out_count"]
    assert_equal "open", p2["submission_state"]
    assert_equal false, p2["managed"]

    p3 = programs.find { |p| p["id"] == "standoff365-689" }
    assert_equal "METASCAN", p3["name"]
    assert_nil p3["website"]
    assert_equal "GLOBAL", p3["country_code"]
    assert_equal "unknown", p3["safe_harbor"]
    assert_equal true, p3["offers_bounties"]
    assert_nil p3["reward_min"]
    assert_equal 500_000, p3["reward_max"]
    assert_equal "RUB", p3["reward_currency"]
    assert_equal "invite_only", p3["submission_state"]
    assert_equal false, p3["platform_data"]["finished"]
    assert_equal false, p3["platform_data"]["reports_forbidden"]
    assert_nil p3["platform_data"]["has_triagers"]
    assert_nil p3["platform_data"]["first_response_target_seconds"]
    assert_nil p3["platform_data"]["created_at"]
  end

  def test_issuehunt_scrapes_directory_api_with_json_fixtures
    stub_http = Object.new

    bounty_id = "11111111-1111-4111-8111-111111111111"
    app_id = "22222222-2222-4222-8222-222222222222"
    points_id = "33333333-3333-4333-8333-333333333333"
    vdp_frozen_id = "44444444-4444-4444-8444-444444444444"
    invite_id = "55555555-5555-4555-8555-555555555555"
    deleted_id = "66666666-6666-4666-8666-666666666666"
    broken_id = "77777777-7777-4777-8777-777777777777"

    vrt_entries = Array.new(30) do |i|
      { "id" => "vrt-#{i}", "criticality" => "high", "vrtId" => "rule_#{i}" }
    end

    page1_json = {
      "page" => 1,
      "perPage" => 4,
      "total" => 8,
      "data" => [
        {
          "id" => bounty_id,
          "slug" => "bitFlyer",
          "name" => "Public Bug Bounty Program",
          "type" => "bounty",
          "visibility" => "public",
          "activated" => true,
          "frozen" => false,
          "deleted" => false,
          "creditSystem" => nil,
          "organization" => { "id" => "org-1", "name" => "bitFlyer" },
          "rewards" => {
            "criticalityRewards" => {
              "informational" => { "from" => 100, "to" => 500 },
              "low" => { "from" => 0, "to" => 1000 },
              "medium" => { "from" => 0, "to" => 10_000 },
              "high" => { "from" => 5000, "to" => 30_000 }
            },
            "vrts" => []
          },
          "scopeGroups" => [
            {
              "id" => "sg-1",
              "type" => %w[domain],
              "identifier" => "app.example.co.jp, api.example.co.jp",
              "scopes" => vrt_entries
            }
          ],
          "contents" => [
            {
              "language" => "en",
              "guidelines" => "# Notice of Temporary Suspension\n\nOut of Scope: legacy.gov.jp"
            }
          ]
        },
        {
          "id" => app_id,
          "slug" => "finatext-App",
          "name" => "Finatext Holdings Bug Bounty Program",
          "type" => "bounty",
          "visibility" => "application",
          "activated" => true,
          "frozen" => false,
          "deleted" => false,
          "creditSystem" => nil,
          "organization" => { "id" => "org-2", "name" => "Finatext Holdings Ltd." },
          "rewards" => nil,
          "scopeGroups" => []
        },
        {
          "id" => invite_id,
          "slug" => "private-invite",
          "name" => "Invite Program",
          "type" => "bounty",
          "visibility" => "invite",
          "activated" => true,
          "frozen" => false,
          "deleted" => false,
          "scopeGroups" => []
        },
        {
          "id" => deleted_id,
          "slug" => "removed-prog",
          "name" => "Deleted Program",
          "type" => "vdp",
          "visibility" => "public",
          "activated" => true,
          "frozen" => false,
          "deleted" => true,
          "scopeGroups" => []
        }
      ]
    }.to_json

    page2_json = {
      "page" => 2,
      "perPage" => 4,
      "total" => 8,
      "data" => [
        {
          "id" => bounty_id,
          "slug" => "bitFlyer",
          "name" => "Duplicate Cross-Page Entry",
          "type" => "bounty",
          "visibility" => "public",
          "activated" => true,
          "frozen" => false,
          "deleted" => false,
          "scopeGroups" => []
        },
        {
          "id" => points_id,
          "slug" => "PointsOnly",
          "name" => "Points Program",
          "type" => "bounty",
          "visibility" => "public",
          "activated" => true,
          "frozen" => false,
          "deleted" => false,
          "creditSystem" => "point",
          "organization" => { "id" => "org-3", "name" => "UniOrg" },
          "rewards" => {
            "criticalityRewards" => {
              "low" => { "from" => 100, "to" => 500 }
            },
            "vrts" => []
          },
          "scopeGroups" => [
            {
              "id" => "sg-2",
              "type" => %w[domain],
              "identifier" => "*uni.ac.jp portal.uni.ac.jp",
              "scopes" => [{ "id" => "s1", "criticality" => "flex" }]
            }
          ]
        },
        {
          "id" => vdp_frozen_id,
          "slug" => "GovVDP",
          "name" => "Vulnerability Disclosure Program",
          "type" => "vdp",
          "visibility" => "public",
          "activated" => false,
          "frozen" => true,
          "deleted" => false,
          "organization" => { "id" => "org-4", "name" => "Agency Japan" },
          "rewards" => nil,
          "scopeGroups" => [
            {
              "id" => "sg-3",
              "type" => %w[other],
              "identifier" => "Public portal (portal.city.lg.jp)",
              "scopes" => [{ "id" => "s2", "criticality" => "flex" }]
            },
            {
              "id" => "sg-empty",
              "type" => %w[domain],
              "identifier" => "   ",
              "scopes" => [{ "id" => "s3", "criticality" => "flex" }]
            }
          ]
        },
        {
          "id" => broken_id,
          "slug" => "broken-rewards",
          "name" => "Broken Rewards",
          "type" => "bounty",
          "visibility" => "public",
          "activated" => true,
          "frozen" => false,
          "deleted" => false,
          "rewards" => "not-a-hash",
          "scopeGroups" => []
        }
      ]
    }.to_json

    responses = {
      "https://api.issuehunt.io/programs?page=1&perPage=200" => [200, page1_json],
      "https://api.issuehunt.io/programs?page=2&perPage=200" => [200, page2_json]
    }

    stub_http.define_singleton_method(:get) do |url, headers: {}|
      status, body = responses.fetch(url) { raise "unexpected URL: #{url}" }
      VdpAtlasScraper::HttpClient::Response.new(status, body, {})
    end

    scraper = VdpAtlasScraper::Platforms::Issuehunt.new(http: stub_http)
    programs = scraper.scrape

    assert_equal 4, programs.length
    assert_equal ["issuehunt-#{broken_id}"], scraper.failed_ids

    p1 = programs.find { |p| p["id"] == "issuehunt-#{bounty_id}" }
    assert_equal "issuehunt", p1["platform"]
    assert_equal "bitFlyer - Public Bug Bounty Program", p1["name"]
    assert_equal "https://issuehunt.io/programs/bitFlyer", p1["program_url"]
    assert_nil p1["website"]
    assert_equal "JP", p1["country_code"]
    assert_equal "unknown", p1["org_type"]
    assert_equal "unknown", p1["safe_harbor"]
    assert_equal true, p1["offers_bounties"]
    assert_equal 5000, p1["reward_min"]
    assert_equal 30_000, p1["reward_max"]
    assert_equal "JPY", p1["reward_currency"]
    # 2 expanded host targets, not 30 VRT entries; unknown out-of-scope stays nil.
    assert_equal 2, p1["scope_in_count"]
    assert_nil p1["scope_out_count"]
    assert_equal "open", p1["submission_state"]

    p2 = programs.find { |p| p["id"] == "issuehunt-#{app_id}" }
    assert_equal "Finatext Holdings Bug Bounty Program", p2["name"]
    assert_equal "https://issuehunt.io/programs/finatext-App", p2["program_url"]
    assert_equal true, p2["offers_bounties"]
    assert_nil p2["reward_min"]
    assert_nil p2["reward_max"]
    assert_nil p2["reward_currency"]
    assert_equal "invite_only", p2["submission_state"]

    p3 = programs.find { |p| p["id"] == "issuehunt-#{points_id}" }
    assert_equal false, p3["offers_bounties"]
    assert_nil p3["reward_min"]
    assert_nil p3["reward_max"]
    assert_nil p3["reward_currency"]
    assert_equal "JP", p3["country_code"]
    assert_equal "education", p3["org_type"]
    assert_equal 2, p3["scope_in_count"]

    p4 = programs.find { |p| p["id"] == "issuehunt-#{vdp_frozen_id}" }
    assert_equal "Agency Japan - Vulnerability Disclosure Program", p4["name"]
    assert_equal "JP", p4["country_code"]
    assert_equal "government", p4["org_type"]
    assert_equal false, p4["offers_bounties"]
    assert_equal 1, p4["scope_in_count"]
    assert_equal "paused", p4["submission_state"]

    # Partial page failure must raise rather than returning a truncated list.
    failing_http = Object.new
    failing_http.define_singleton_method(:get) do |url, headers: {}|
      if url.include?("page=1")
        VdpAtlasScraper::HttpClient::Response.new(200, page1_json, {})
      else
        VdpAtlasScraper::HttpClient::Response.new(500, "upstream error", {})
      end
    end
    assert_raises(RuntimeError) do
      VdpAtlasScraper::Platforms::Issuehunt.new(http: failing_http).scrape
    end
  end

  def test_hackerone_platform_includes_open_and_paused_and_excludes_external_disabled
    stub_http = Object.new
    dir_html = '<meta name="csrf-token" content="test-csrf">'

    gid_open = "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpCdWdCb3VudHlQcm9ncmFtLzEwMQ=="
    gid_paused = "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpWdWxuZXJhYmlsaXR5RGlzY2xvc3VyZVByb2dyYW0vMTAy"
    gid_disabled = "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpMZWdhY3kvMTAz"
    gid_broken = "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpMZWdhY3kvMTA0"
    gid_ext = "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpMZWdhY3kvMTA1"

    dir_payload = {
      "data" => {
        "teams" => {
          "pageInfo" => { "endCursor" => nil, "hasNextPage" => false },
          "nodes" => [
            {
              "handle" => "acme",
              "id" => gid_open,
              "name" => "Acme Bounty",
              "offers_bounties" => true,
              "submission_state" => "open",
              "state" => "public_mode",
              "triage_active" => true,
              "url" => "https://hackerone.com/acme",
              "website" => "https://acme.example.com",
              "base_bounty" => 500,
              "currency" => "USD",
              "external_program" => nil,
              "bounty_table" => {
                "bounty_table_rows" => {
                  "nodes" => [{ "low" => 500, "medium" => 1500, "high" => 5000, "critical" => 10_000 }]
                }
              }
            },
            {
              "handle" => "paused_gov",
              "id" => gid_paused,
              "name" => "Paused Gov VDP",
              "offers_bounties" => false,
              "submission_state" => "paused",
              "state" => "public_mode",
              "triage_active" => false,
              "url" => "https://hackerone.com/paused_gov",
              "website" => "https://security.agency.gov",
              "base_bounty" => nil,
              "currency" => nil,
              "external_program" => nil,
              "bounty_table" => nil
            },
            {
              "handle" => "disabled_prog",
              "id" => gid_disabled,
              "name" => "Disabled Program",
              "offers_bounties" => false,
              "submission_state" => "disabled",
              "state" => "public_mode",
              "external_program" => nil
            },
            {
              "handle" => "soft_prog",
              "id" => "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpMZWdhY3kvMTA2",
              "name" => "Soft Launched",
              "offers_bounties" => nil,
              "submission_state" => nil,
              "state" => "soft_launched",
              "external_program" => nil
            },
            {
              "handle" => "ext_leak",
              "id" => gid_ext,
              "name" => "External Leak",
              "submission_state" => "open",
              "state" => "public_mode",
              "external_program" => { "id" => "ext-1" }
            },
            {
              "handle" => "broken_scope",
              "id" => gid_broken,
              "name" => "Broken Scope Program",
              "offers_bounties" => false,
              "submission_state" => "open",
              "state" => "public_mode",
              "triage_active" => false,
              "url" => "https://hackerone.com/broken_scope",
              "website" => "https://broken.example",
              "external_program" => nil
            }
          ]
        }
      }
    }.to_json

    acme_scopes = {
      "data" => {
        "team" => {
          "structured_scopes" => {
            "pageInfo" => { "endCursor" => nil, "hasNextPage" => false },
            "nodes" => [
              { "asset_identifier" => "app.acme.example.com", "asset_type" => "URL", "eligible_for_submission" => true },
              { "asset_identifier" => "legacy.acme.example.com", "asset_type" => "URL", "eligible_for_submission" => false }
            ]
          }
        }
      }
    }.to_json

    paused_scopes = {
      "data" => {
        "team" => {
          "structured_scopes" => {
            "pageInfo" => { "endCursor" => nil, "hasNextPage" => false },
            "nodes" => [
              { "asset_identifier" => "portal.agency.gov", "asset_type" => "URL", "eligible_for_submission" => true }
            ]
          }
        }
      }
    }.to_json

    stub_http.define_singleton_method(:get) do |url|
      raise "unexpected GET #{url}" unless url == "https://hackerone.com/directory/programs"

      VdpAtlasScraper::HttpClient::Response.new(200, dir_html, {})
    end

    queries = []
    stub_http.define_singleton_method(:post_json) do |_url, payload, headers: {}|
      raise "missing csrf" unless headers["X-Csrf-Token"] == "test-csrf"

      query = payload["query"].to_s
      queries << query
      vars = payload["variables"] || {}
      if query.include?("teams(")
        VdpAtlasScraper::HttpClient::Response.new(200, dir_payload, {})
      else
        case vars["handle"]
        when "acme"
          VdpAtlasScraper::HttpClient::Response.new(200, acme_scopes, {})
        when "paused_gov"
          VdpAtlasScraper::HttpClient::Response.new(200, paused_scopes, {})
        when "broken_scope"
          VdpAtlasScraper::HttpClient::Response.new(500, "err", {})
        else
          raise "should not query scopes for excluded handle #{vars['handle']}"
        end
      end
    end

    scraper = VdpAtlasScraper::Platforms::HackerOnePlatform.new(http: stub_http)
    programs = scraper.scrape

    assert_includes queries.first, "_not: { external_program: {} }"
    assert_includes queries.first, "_eq: paused"
    assert_equal 2, programs.length
    assert_equal ["h1-platform-104"], scraper.failed_ids

    p_open = programs.find { |p| p["id"] == "h1-platform-101" }
    assert_equal "hackerone-platform", p_open["platform"]
    assert_equal "open", p_open["submission_state"]
    assert_equal true, p_open["offers_bounties"]
    assert_equal 500, p_open["reward_min"]
    assert_equal 10_000, p_open["reward_max"]
    assert_equal "USD", p_open["reward_currency"]
    assert_equal 1, p_open["scope_in_count"]
    assert_equal 1, p_open["scope_out_count"]
    assert_equal true, p_open["managed"]

    p_paused = programs.find { |p| p["id"] == "h1-platform-102" }
    assert_equal "paused", p_paused["submission_state"]
    assert_equal "government", p_paused["org_type"]
    assert_equal false, p_paused["offers_bounties"]
    assert_equal 1, p_paused["scope_in_count"]
  end

  def test_hackerone_external_collects_directory_metadata_without_scopes_or_guessing
    stub_http = Object.new
    dir_html = '<meta name="csrf-token" content="ext-csrf">'

    page1 = {
      "data" => {
        "teams" => {
          "pageInfo" => { "endCursor" => "cursor-1", "hasNextPage" => true },
          "nodes" => [
            {
              "handle" => "a1-telekom-austria-ag",
              "id" => "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpMZWdhY3kvODk2Ng==",
              "name" => "A1 Telekom Dash",
              "url" => "https://hackerone.com/a1-telekom-austria-ag",
              "website" => "https://www.a1.at",
              "external_program" => {
                "id" => "Z2lkOi8vaGFja2Vyb25lL0V4dGVybmFsUHJvZ3JhbS80ODM0",
                "_id" => "4834",
                "handle" => "a1-telekom-austria-ag",
                "name" => "A1 Telekom Austria AG",
                "disclosure_url" => "https://www.a1.at/security-report",
                "disclosure_email" => "security@a1.at",
                "policy_url" => "https://www.a1.at/security-policy"
              }
            }
          ]
        }
      }
    }.to_json

    page2 = {
      "data" => {
        "teams" => {
          "pageInfo" => { "endCursor" => nil, "hasNextPage" => false },
          "nodes" => [
            {
              "handle" => "a1_telekom_austria_ag",
              "id" => "Z2lkOi8vaGFja2Vyb25lL0VuZ2FnZW1lbnRzOjpMZWdhY3kvOTg0Ng==",
              "name" => "A1 Telekom Underscore",
              "url" => "https://hackerone.com/a1_telekom_austria_ag",
              "website" => "",
              "external_program" => {
                "id" => "Z2lkOi8vaGFja2Vyb25lL0V4dGVybmFsUHJvZ3JhbS81MzI4",
                "_id" => "5328",
                "handle" => "a1_telekom_austria_ag",
                "name" => "A1 Underscore Program",
                "disclosure_url" => "invalid url with spaces",
                "disclosure_email" => "",
                "policy_url" => ""
              }
            }
          ]
        }
      }
    }.to_json

    stub_http.define_singleton_method(:get) do |url|
      raise "must not fetch external website or unknown URL: #{url}" unless url == "https://hackerone.com/directory/programs"

      VdpAtlasScraper::HttpClient::Response.new(200, dir_html, {})
    end

    ext_queries = []
    stub_http.define_singleton_method(:post_json) do |_url, payload, headers: {}|
      raise "missing csrf" unless headers["X-Csrf-Token"] == "ext-csrf"

      query = payload["query"].to_s
      ext_queries << query
      after = payload.dig("variables", "after")
      body = after.nil? ? page1 : page2
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end

    scraper = VdpAtlasScraper::Platforms::HackerOneExternal.new(http: stub_http)
    programs = scraper.scrape

    refute_empty ext_queries
    ext_queries.each do |q|
      refute_includes q, "structured_scopes"
      refute_includes q, "submission_state: { _eq: open }"
    end
    assert_equal 2, programs.length
    assert_equal [], scraper.failed_ids

    p1 = programs.find { |p| p["id"] == "h1-ext-4834" }
    p2 = programs.find { |p| p["id"] == "h1-ext-5328" }
    refute_nil p1
    refute_nil p2

    assert_equal "hackerone-external", p1["platform"]
    assert_equal "A1 Telekom Austria AG", p1["name"]
    assert_equal "https://hackerone.com/a1-telekom-austria-ag", p1["program_url"]
    assert_equal "https://www.a1.at", p1["website"]
    assert_equal "https://www.a1.at/security-policy", p1["policy_url"]
    assert_equal "https://www.a1.at/security-report", p1["disclosure_url"]
    assert_equal "security@a1.at", p1["contact_email"]
    assert_equal "AT", p1["country_code"]
    %w[
      offers_bounties reward_min reward_max reward_currency
      safe_harbor scope_in_count scope_out_count submission_state managed
    ].each do |dead_key|
      refute p1.key?(dead_key), "hackerone-external per-platform record should omit #{dead_key}"
    end
    assert_equal "4834", p1.dig("platform_data", "external_program_id")
    assert_equal "a1-telekom-austria-ag", p1.dig("platform_data", "external_program_handle")
    assert_equal "A1 Telekom Austria AG", p1.dig("platform_data", "external_program_name")
    assert_equal "a1-telekom-austria-ag", p1.dig("platform_data", "team_handle")

    assert_nil p2["website"]
    assert_nil p2["disclosure_url"]
    assert_nil p2["policy_url"]
    assert_nil p2["contact_email"]
    assert_equal "GLOBAL", p2["country_code"]
    assert_equal "5328", p2.dig("platform_data", "external_program_id")
  end

  def test_model_preserves_null_fields_by_default
    rec = VdpAtlasScraper::Model.program(
      id: "test-1",
      platform: "issuehunt",
      name: "Test",
      program_url: "https://issuehunt.io/programs/test",
      offers_bounties: nil,
      scope_in_count: nil,
      scope_out_count: nil,
      submission_state: nil,
      managed: false
    )
    assert_nil rec["offers_bounties"]
    assert_nil rec["scope_in_count"]
    assert_nil rec["scope_out_count"]
    assert_nil rec["submission_state"]
    assert_equal "unknown", rec["safe_harbor"]
  end

  def test_hackerone_pagination_rejects_missing_page_info_and_repeated_cursor
    stub_http = Object.new
    stub_http.define_singleton_method(:get) do |_url, **_opts|
      VdpAtlasScraper::HttpClient::Response.new(200, '<meta name="csrf-token" content="tok">', {})
    end
    stub_http.define_singleton_method(:post_json) do |_url, _payload, **_opts|
      VdpAtlasScraper::HttpClient::Response.new(
        200,
        { "data" => { "teams" => { "nodes" => [{ "id" => "1" }] } } }.to_json,
        {}
      )
    end

    scraper = VdpAtlasScraper::Platforms::HackerOneExternal.new(http: stub_http)
    err = assert_raises(RuntimeError) { scraper.scrape }
    assert_includes err.message, "missing pageInfo"

    stub_http.define_singleton_method(:post_json) do |_url, _payload, **_opts|
      VdpAtlasScraper::HttpClient::Response.new(
        200,
        {
          "data" => {
            "teams" => {
              "pageInfo" => { "hasNextPage" => true, "endCursor" => "same-cursor" },
              "nodes" => [{ "id" => "1" }]
            }
          }
        }.to_json,
        {}
      )
    end
    err2 = assert_raises(RuntimeError) { scraper.scrape }
    assert_includes err2.message, "repeated cursor"
  end

  def test_hackerone_platform_records_failed_id_on_graphql_error_or_missing_structured_scopes
    calls = 0
    stub_http = Object.new
    stub_http.define_singleton_method(:get) do |_url, **_opts|
      VdpAtlasScraper::HttpClient::Response.new(200, '<meta name="csrf-token" content="tok">', {})
    end
    stub_http.define_singleton_method(:post_json) do |_url, payload, **_opts|
      calls += 1
      q = payload["query"]
      if q.include?("teams(")
        VdpAtlasScraper::HttpClient::Response.new(
          200,
          {
            "data" => {
              "teams" => {
                "pageInfo" => { "hasNextPage" => false, "endCursor" => nil },
                "nodes" => [
                  { "handle" => "errprog", "id" => "Z2lkOi8vaGFja2Vyb25lL1RlYW0vMTAx", "name" => "Err Prog", "submission_state" => "open", "state" => "public_mode", "offers_bounties" => false, "triage_active" => false },
                  { "handle" => "noscope", "id" => "Z2lkOi8vaGFja2Vyb25lL1RlYW0vMTAy", "name" => "No Scope", "submission_state" => "open", "state" => "public_mode", "offers_bounties" => false, "triage_active" => false }
                ]
              }
            }
          }.to_json,
          {}
        )
      elsif payload.dig("variables", "handle") == "errprog"
        VdpAtlasScraper::HttpClient::Response.new(200, { "errors" => [{ "message" => "boom" }] }.to_json, {})
      else
        VdpAtlasScraper::HttpClient::Response.new(200, { "data" => { "team" => {} } }.to_json, {})
      end
    end

    scraper = VdpAtlasScraper::Platforms::HackerOnePlatform.new(http: stub_http)
    programs = scraper.scrape
    assert_equal [], programs
    assert_equal %w[h1-platform-101 h1-platform-102], scraper.failed_ids.sort
  end

  def test_yeswehack_excludes_disabled_programs
    ywh = VdpAtlasScraper::Platforms::YesWeHack.new
    responses = {
      "https://api.yeswehack.com/programs?page=1" => [
        {
          "items" => [
            { "slug" => "disabled-prog", "title" => "Disabled", "disabled" => true, "bounty_reward_max" => 1000 },
            { "slug" => "active-prog", "title" => "Active", "disabled" => false, "bounty_reward_min" => 100, "bounty_reward_max" => 2000, "managed" => true }
          ],
          "pagination" => { "results_per_page" => 50 }
        }.to_json,
        200
      ],
      "https://api.yeswehack.com/programs/active-prog" => [
        {
          "disabled" => false,
          "scopes" => [{ "scope" => "https://active.example.fr" }],
          "out_of_scope" => []
        }.to_json,
        200
      ]
    }
    ywh.define_singleton_method(:fetch) do |url|
      raise "should not fetch disabled program" if url.include?("disabled-prog")

      responses.fetch(url)
    end

    programs = ywh.scrape
    assert_equal 1, programs.length
    assert_equal "ywh-active-prog", programs[0]["id"]
    assert_equal "open", programs[0]["submission_state"]
  end

  def test_whitehub_records_failed_ids_and_distinguishes_paused_vs_closed
    wh = VdpAtlasScraper::Platforms::WhiteHub.new
    pages = {
      "https://whitehub.net/programs" => ['<a href="/programs/good-prog">Good</a><a href="/programs/paused-prog">Paused</a><a href="/programs/closed-prog">Closed</a><a href="/programs/bad-prog">Bad</a>', 200],
      "https://whitehub.net/en/programs" => ["", 200],
      "https://whitehub.net/en/programs/good-prog" => ["<html><title>Good Prog | WhiteHub</title><body><p>1.000.000 VND</p></body></html>", 200],
      "https://whitehub.net/en/programs/good-prog/targets" => ["<html><body></body></html>", 200],
      "https://whitehub.net/en/programs/good-prog/bounty" => ["", 404],
      "https://whitehub.net/en/programs/paused-prog" => ["<html><title>Paused Prog | WhiteHub</title><body><p>program paused</p><p>1.000.000 VND</p></body></html>", 200],
      "https://whitehub.net/en/programs/paused-prog/targets" => ["<html><body></body></html>", 200],
      "https://whitehub.net/en/programs/paused-prog/bounty" => ["", 404],
      "https://whitehub.net/en/programs/closed-prog" => ["<html><title>Closed Prog | WhiteHub</title><body><p>program closed</p></body></html>", 200],
      "https://whitehub.net/en/programs/bad-prog" => ["Forbidden", 403]
    }
    wh.define_singleton_method(:fetch) { |url| pages.fetch(url) }

    programs = wh.scrape
    assert_equal ["wh-bad-prog"], wh.failed_ids
    assert_equal 2, programs.length
    assert_equal "open", programs.find { |p| p["id"] == "wh-good-prog" }["submission_state"]
    assert_equal "paused", programs.find { |p| p["id"] == "wh-paused-prog" }["submission_state"]
  end

  def test_http_client_retry_after_and_redirect_security
    client = VdpAtlasScraper::HttpClient.new(pacing: 0, max_retry_wait: 10)
    resp_class = Struct.new(:code, :body) do
      def [](k)
        k.downcase == "retry-after" ? "2" : nil
      end

      def get_fields(_k)
        nil
      end

      def each_header
        {}.each
      end
    end

    delay = client.send(:retry_delay, resp_class.new("429", ""), 1)
    assert_equal 2.0, delay

    too_long = Struct.new(:code, :body) do
      def [](k)
        k.downcase == "retry-after" ? "3600" : nil
      end
    end
    assert_nil client.send(:retry_delay, too_long.new("429", ""), 1)

    # HTTPS -> HTTP downgrade must raise
    err = assert_raises(RuntimeError) do
      client.send(:resolve_redirect_uri, URI.parse("https://example.com/a"), "http://example.com/b")
    end
    assert_includes err.message, "refusing HTTPS to HTTP redirect"

    # Cross-origin redirect must strip sensitive headers
    stripped = client.send(
      :strip_sensitive_headers,
      { "Authorization" => "Bearer x", "Cookie" => "a=b", "X-Csrf-Token" => "t", "Accept" => "application/json" }
    )
    assert_equal({ "Accept" => "application/json" }, stripped)
  end

  def test_bugcrowd_fallback_excludes_confirmed_dummies_and_forces_safe_harbor_unknown
    bc = VdpAtlasScraper::Platforms::Bugcrowd.new
    responses = {
      "https://bugcrowd.com/engagements.json?category=bug_bounty&sort_by=promoted&sort_direction=desc&page=1" => [
        {
          "engagements" => [
            { "name" => "Dyson Demo VDP Engagement", "briefUrl" => "/engagements/dyson-demo-vdp-engagement" },
            { "name" => "Hidden Brief Prog", "briefUrl" => "/engagements/hidden-brief-prog" }
          ]
        }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements.json?category=bug_bounty&sort_by=promoted&sort_direction=desc&page=2" => [{ "engagements" => [] }.to_json, 200],
      "https://bugcrowd.com/engagements.json?category=vdp&sort_by=promoted&sort_direction=desc&page=1" => [{ "engagements" => [] }.to_json, 200],
      "https://bugcrowd.com/engagements/hidden-brief-prog" => ["Forbidden", 403]
    }
    bc.define_singleton_method(:fetch) do |url, _ctx|
      raise "should not fetch demo engagement" if url.include?("dyson-demo-vdp-engagement")

      responses.fetch(url)
    end

    programs = bc.scrape
    assert_equal ["bc-hidden-brief-prog"], bc.failed_ids
    assert_equal 1, programs.length
    p1 = programs[0]
    assert_equal "bc-hidden-brief-prog", p1["id"]
    assert_equal "Hidden Brief Prog", p1["name"]
    assert_equal "unknown", p1["safe_harbor"]
    assert_nil p1["offers_bounties"]
    assert_nil p1["scope_in_count"]
    assert_nil p1["submission_state"]
    assert_equal true, p1.dig("platform_data", "catalog_fallback")
    assert_equal "bug_bounty", p1.dig("platform_data", "category")
    assert_equal "hidden-brief-prog", p1.dig("platform_data", "slug")
    assert_equal({}, bc.scopes_by_id)
  end

  def test_initial_per_platform_data_and_scopes
    # 1. HackerOne Platform: reconciled public GraphQL metadata + bounty_table minimums + scope asset metadata
    h1_http = Object.new
    h1_http.define_singleton_method(:get) do |_url, **_kw|
      VdpAtlasScraper::HttpClient::Response.new(200, '<meta name="csrf-token" content="tok">', {})
    end
    h1_http.define_singleton_method(:post_json) do |_url, payload, **_kw|
      if payload["query"].include?("structured_scopes")
        body = {
          "data" => {
            "team" => {
              "structured_scopes" => {
                "pageInfo" => { "hasNextPage" => false, "endCursor" => nil },
                "nodes" => [
                  {
                    "id" => ["gid://hackerone/StructuredScope/101"].pack("m0"),
                    "asset_identifier" => "app.example.com",
                    "asset_type" => "URL",
                    "eligible_for_submission" => true,
                    "eligible_for_bounty" => true,
                    "max_severity" => "critical",
                    "confidentiality_requirement" => "high",
                    "integrity_requirement" => "high",
                    "availability_requirement" => "medium",
                    "created_at" => "2026-01-01T00:00:00.000Z",
                    "updated_at" => "2026-02-01T12:30:00.000Z"
                  },
                  {
                    "id" => ["gid://hackerone/StructuredScope/102"].pack("m0"),
                    "asset_identifier" => "docs.example.com",
                    "asset_type" => "URL",
                    "eligible_for_submission" => false,
                    "eligible_for_bounty" => false,
                    "max_severity" => "none",
                    "confidentiality_requirement" => nil,
                    "integrity_requirement" => nil,
                    "availability_requirement" => nil,
                    "created_at" => "2026-01-03T00:00:00.000Z",
                    "updated_at" => "2026-01-04T00:00:00.000Z"
                  }
                ]
              }
            }
          }
        }.to_json
      else
        body = {
          "data" => {
            "teams" => {
              "pageInfo" => { "hasNextPage" => false, "endCursor" => nil },
              "nodes" => [
                {
                  "id" => ["gid://hackerone/Engagements::Legacy/42"].pack("m0"),
                  "handle" => "acme",
                  "name" => "Acme Security",
                  "offers_bounties" => true,
                  "submission_state" => "open",
                  "state" => "public_mode",
                  "triage_active" => true,
                  "url" => "https://hackerone.com/acme",
                  "website" => "https://example.com",
                  "base_bounty" => 250,
                  "currency" => "usd",
                  "started_accepting_at" => "2025-10-01T00:00:00.000Z",
                  "launched_at" => "2025-10-02T00:00:00.000Z",
                  "response_efficiency_percentage" => 95,
                  "response_efficiency_indicator" => "ok",
                  "resolved_report_count" => 12,
                  "allows_bounty_splitting" => true,
                  "allows_private_disclosure" => false,
                  "offers_swag" => true,
                  "top_bounty_lower_amount" => 5000,
                  "top_bounty_upper_amount" => 15000,
                  "minimum_bounty_table_value" => 100,
                  "maximum_bounty_table_value" => 15000,
                  "profile_picture" => "https://profile-photos.hackerone-user-content.com/acme.png",
                  "external_program" => nil,
                  "bounty_table" => {
                    "use_range" => true,
                    "updated_at" => "2026-06-01T00:00:00.000Z",
                    "bounty_table_rows" => {
                      "nodes" => [
                        {
                          "id" => ["gid://hackerone/BountyTableRow/9"].pack("m0"),
                          "low_minimum" => 100, "low" => 250,
                          "medium_minimum" => 500, "medium" => 1000,
                          "high_minimum" => 2500, "high" => 5000,
                          "critical_minimum" => 7500, "critical" => 15000
                        }
                      ]
                    }
                  }
                }
              ]
            }
          }
        }.to_json
      end
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end

    h1 = VdpAtlasScraper::Platforms::HackerOnePlatform.new(http: h1_http)
    h1_progs = h1.scrape
    assert_equal 3, VdpAtlasScraper::Platforms::HackerOnePlatform.schema_version
    assert_equal 1, h1_progs.length
    assert_equal 100, h1_progs[0]["reward_min"]
    assert_equal 15000, h1_progs[0]["reward_max"]
    assert_equal "USD", h1_progs[0].dig("platform_data", "currency")
    assert_equal "acme", h1_progs[0].dig("platform_data", "handle")
    assert_equal "42", h1_progs[0].dig("platform_data", "native_id")
    assert_equal "public_mode", h1_progs[0].dig("platform_data", "team_state")
    assert_equal 250, h1_progs[0].dig("platform_data", "base_bounty")
    assert_equal 95, h1_progs[0].dig("platform_data", "response_efficiency_percentage")
    assert_equal true, h1_progs[0].dig("platform_data", "bounty_table_use_range")
    assert_equal "2026-06-01T00:00:00Z", h1_progs[0].dig("platform_data", "bounty_table_updated_at")
    assert_equal "https://profile-photos.hackerone-user-content.com/acme.png", h1_progs[0].dig("platform_data", "logo_url")
    assert_equal [{
      "id" => "9",
      "low_minimum" => 100, "low" => 250,
      "medium_minimum" => 500, "medium" => 1000,
      "high_minimum" => 2500, "high" => 5000,
      "critical_minimum" => 7500, "critical" => 15000
    }], h1_progs[0].dig("platform_data", "bounty_table")
    assert_equal "101", h1.scopes_by_id["h1-platform-42"]["in_scope"][0]["id"]
    assert_equal "critical", h1.scopes_by_id["h1-platform-42"]["in_scope"][0]["max_severity"]
    assert_equal "high", h1.scopes_by_id["h1-platform-42"]["in_scope"][0]["confidentiality_requirement"]
    assert_equal "2026-02-01T12:30:00Z", h1.scopes_by_id["h1-platform-42"]["in_scope"][0]["updated_at"]

    # 1b. HackerOne External: offers_rewards, thanks_url, and logo_url (placeholder stripped)
    h1_ext_http = Object.new
    h1_ext_http.define_singleton_method(:get) do |_url, **_kw|
      VdpAtlasScraper::HttpClient::Response.new(200, '<meta name="csrf-token" content="tok">', {})
    end
    h1_ext_http.define_singleton_method(:post_json) do |_url, _payload, **_kw|
      body = {
        "data" => {
          "teams" => {
            "pageInfo" => { "hasNextPage" => false, "endCursor" => nil },
            "nodes" => [
              {
                "id" => ["gid://hackerone/Engagements::Legacy/77"].pack("m0"),
                "handle" => "ext-acme",
                "name" => "Ext Acme",
                "url" => "https://hackerone.com/ext-acme",
                "website" => "https://ext.example",
                "external_program" => {
                  "id" => ["gid://hackerone/ExternalProgram/11"].pack("m0"),
                  "_id" => "11",
                  "handle" => "ext-acme",
                  "name" => "Ext Acme",
                  "policy_url" => "https://ext.example/security",
                  "disclosure_url" => "https://ext.example/report",
                  "disclosure_email" => "security@ext.example",
                  "offers_rewards" => true,
                  "thanks_url" => "https://ext.example/thanks",
                  "profile_picture" => "/assets/global-elements/add-team-placeholder.png"
                }
              }
            ]
          }
        }
      }.to_json
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end
    h1_ext = VdpAtlasScraper::Platforms::HackerOneExternal.new(http: h1_ext_http)
    h1_ext_progs = h1_ext.scrape
    assert_equal 3, VdpAtlasScraper::Platforms::HackerOneExternal.schema_version
    assert_equal true, h1_ext_progs[0].dig("platform_data", "offers_rewards")
    assert_equal "https://ext.example/thanks", h1_ext_progs[0].dig("platform_data", "thanks_url")
    assert_nil h1_ext_progs[0].dig("platform_data", "logo_url")

    # 2. Intigriti: safe_harbor from rulesOfEngagements, bounty_tables, payouts, submissions, testing_requirements, required_skills, source
    ig = VdpAtlasScraper::Platforms::Intigriti.new
    hit = {
      "programId" => "prog-uuid-1",
      "companyHandle" => "acme",
      "companyName" => "Acme NV",
      "companySustainable" => true,
      "handle" => "web",
      "name" => "Acme Web",
      "status" => 3,
      "confidentialityLevel" => 4,
      "tacRequired" => false,
      "twoFactorRequired" => false,
      "industry" => "software",
      "industryName" => "Software",
      "programType" => "Bug bounty program",
      "createdAt" => 1700000000,
      "lastSubmissionAt" => 1700000100,
      "lastUpdatedAt" => 1700000200,
      "minBounty" => { "value" => 50, "currency" => "EUR" },
      "maxBounty" => { "value" => 5000, "currency" => "EUR" }
    }
    sp = {
      "allowCollaboration" => true,
      "skipTriage" => false,
      "awardRep" => true,
      "hasUpdates" => true,
      "averagePayout" => { "value" => 500.0, "currency" => "EUR" },
      "totalPayout" => { "value" => 10000.0, "currency" => "EUR" },
      "acceptedSubmissionCount" => 15,
      "submissionCount" => 80,
      "rulesOfEngagements" => [
        {
          "createdAt" => 1700000000,
          "content" => {
            "content" => {
              "safeHarbour" => true,
              "testingRequirements" => {
                "automatedTooling" => 5,
                "intigritiMe" => true,
                "requestHeader" => "X-Intigriti-Username:{Username}",
                "userAgent" => ""
              }
            }
          }
        }
      ],
      "bountyTables" => [
        {
          "createdAt" => 1700000000,
          "content" => {
            "currency" => "EUR",
            "bountyRows" => [
              {
                "bountyTierId" => 3,
                "bountyRanges" => [
                  {
                    "minScore" => 0.1, "maxScore" => 3.9,
                    "minBounty" => { "value" => 50.0, "currency" => "EUR" },
                    "maxBounty" => { "value" => 500.0, "currency" => "EUR" }
                  }
                ]
              }
            ]
          }
        }
      ],
      "assetsMetadata" => [
        {
          "assetId" => "ca-1",
          "requiredSkills" => %w[web_hacking api],
          "source" => "https://play.google.com/store/apps/details?id=eu.acme.app"
        }
      ],
      "assetsCollection" => [
        {
          "createdAt" => 1700000000,
          "content" => {
            "assetsAndGroups" => [
              { "id" => "a-1", "companyAssetId" => "ca-1", "name" => "app.acme.eu", "typeId" => 1, "bountyTierId" => 4 },
              { "id" => "a-2", "companyAssetId" => "ca-2", "name" => "tier4.acme.eu", "typeId" => 1, "bountyTierId" => 6 },
              { "id" => "a-3", "companyAssetId" => "ca-3", "name" => "tier5.acme.eu", "typeId" => 1, "bountyTierId" => 7 },
              { "id" => "a-4", "companyAssetId" => "ca-4", "name" => "staging.acme.eu", "typeId" => 1, "bountyTierId" => 5 }
            ]
          }
        }
      ]
    }
    ig_prog = ig.send(:map_program, hit, sp)
    assert_equal 3, VdpAtlasScraper::Platforms::Intigriti.schema_version
    assert_equal "stated", ig_prog["safe_harbor"]
    assert_equal "Acme NV", ig_prog.dig("platform_data", "company_name")
    assert_equal true, ig_prog.dig("platform_data", "company_sustainable")
    assert_equal "Software", ig_prog.dig("platform_data", "industry_name")
    assert_equal "Bug bounty program", ig_prog.dig("platform_data", "program_type")
    assert_equal({ "value" => 500, "currency" => "EUR" }, ig_prog.dig("platform_data", "average_payout"))
    assert_equal({ "value" => 10000, "currency" => "EUR" }, ig_prog.dig("platform_data", "total_payout"))
    assert_equal 15, ig_prog.dig("platform_data", "accepted_submission_count")
    assert_equal 80, ig_prog.dig("platform_data", "submission_count")
    assert_equal({
      "automated_tooling" => 5,
      "intigriti_me" => true,
      "request_header" => "X-Intigriti-Username:{Username}",
      "user_agent" => nil
    }, ig_prog.dig("platform_data", "testing_requirements"))
    assert_equal 1, ig_prog.dig("platform_data", "bounty_tables").length
    assert_equal "Tier 2", ig_prog.dig("platform_data", "bounty_tables", 0, "bounty_tier")
    assert_equal %w[api web_hacking], ig.scopes_by_id["ig-acme-web"]["in_scope"][0]["required_skills"]
    assert_equal "https://play.google.com/store/apps/details?id=eu.acme.app", ig.scopes_by_id["ig-acme-web"]["in_scope"][0]["source"]
    assert_equal "Out of scope", ig.scopes_by_id["ig-acme-web"]["out_of_scope"][0]["bounty_tier"]

    # 3. YesWeHack: bounty/vdp list fallback, response time, languages, stats, reward_grid, asset linkage
    ywh = VdpAtlasScraper::Platforms::YesWeHack.new
    ywh_responses = {
      "https://api.yeswehack.com/programs?page=1" => [
        {
          "items" => [
            {
              "slug" => "acme-ywh", "title" => "Acme YWH", "disabled" => false,
              "managed" => true, "country" => "US", "activity_area" => "Tech",
              "bounty" => true, "vdp" => false, "type" => "bug-bounty",
              "average_first_response_time" => 1, "hunter_audience" => "verified",
              "bounty_reward_min" => 100, "bounty_reward_max" => 3000
            },
            {
              "slug" => "gov-vdp", "title" => "Gov VDP", "disabled" => false,
              "managed" => true, "country" => "SG", "activity_area" => "Gov",
              "bounty" => false, "vdp" => true, "type" => "vdp-in-app",
              "average_first_response_time" => 2
            }
          ],
          "pagination" => { "results_per_page" => 20 }
        }.to_json,
        200
      ],
      "https://api.yeswehack.com/programs/acme-ywh" => [
        {
          "disabled" => false,
          "bounty" => true,
          "vdp" => false,
          "gift" => false,
          "hall_of_fame" => true,
          "last_update_at" => "2026-12-28T11:00:00+01:00",
          "supported_languages" => %w[GB FR],
          "report_collaboration_active" => true,
          "report_count_per_scope" => false,
          "report_submission_cost" => 2,
          "scopes_count" => 1,
          "systemic_issue_rule_enabled" => false,
          "leakage_rule_enabled" => true,
          "user_agent" => "Acme-YWH",
          "qualifying_vulnerability" => ["SQLi"],
          "non_qualifying_vulnerability" => ["Clickjacking"],
          "thumbnail" => { "url" => "https://cdn-yeswehack.com/program/thumbnail/acme" },
          "stats" => {
            "average_first_time_response" => 1,
            "average_reward" => 75000,
            "max_reward" => 300000,
            "total_reports" => 120,
            "total_reports_current_month" => 10,
            "total_reports_last24_hours" => 1,
            "total_reports_last7_days" => 4
          },
          "reward_grid_high" => { "bounty_low" => 100, "bounty_medium" => 300, "bounty_high" => 1000, "bounty_critical" => 3000 },
          "business_unit" => { "name" => "Acme Corp", "slug" => "acme-corp", "currency" => "USD" },
          "scopes" => [{ "scope" => "api.acme.fr", "scope_type" => "api", "scope_type_name" => "API", "asset_value" => "HIGH" }],
          "out_of_scope" => ["blog.acme.fr"]
        }.to_json,
        200
      ],
      "https://api.yeswehack.com/programs/gov-vdp" => [
        {
          "disabled" => false,
          "bounty" => nil,
          "vdp" => nil,
          "business_unit" => { "name" => "Gov", "slug" => "gov", "currency" => "USD" },
          "scopes" => [{ "scope" => "portal.gov.sg", "scope_type" => "web-application", "scope_type_name" => "Web application", "asset_value" => "CRITICAL" }],
          "out_of_scope" => []
        }.to_json,
        200
      ]
    }
    ywh.define_singleton_method(:fetch) { |url| ywh_responses.fetch(url) }
    ywh_progs = ywh.scrape
    assert_equal 3, VdpAtlasScraper::Platforms::YesWeHack.schema_version
    assert_equal "USD", ywh_progs[0]["reward_currency"]
    assert_equal "US", ywh_progs[0]["country_code"]
    assert_equal "platform", ywh_progs[0]["country_basis"]
    assert_equal true, ywh_progs[0].dig("platform_data", "bounty")
    assert_equal false, ywh_progs[0].dig("platform_data", "vdp")
    assert_equal %w[GB FR], ywh_progs[0].dig("platform_data", "supported_languages")
    assert_equal "HIGH", ywh.scopes_by_id["ywh-acme-ywh"]["in_scope"][0]["asset_value"]
    assert_equal "API", ywh.scopes_by_id["ywh-acme-ywh"]["in_scope"][0]["scope_type_name"]
    assert_nil ywh.scopes_by_id["ywh-acme-ywh"]["out_of_scope"][0]["asset_value"]
    assert_equal 1000, ywh_progs[0].dig("platform_data", "reward_grid", "high", "bounty_high")
    assert_equal false, ywh_progs[1]["offers_bounties"]
    assert_equal false, ywh_progs[1].dig("platform_data", "bounty")
    assert_equal true, ywh_progs[1].dig("platform_data", "vdp")
    assert_equal "vdp-in-app", ywh_progs[1].dig("platform_data", "program_type")

    # 3a. YesWeHack unsupported platform country code (e.g. IM) falls back to domain derivation
    ywh_im = VdpAtlasScraper::Platforms::YesWeHack.new
    ywh_im_responses = {
      "https://api.yeswehack.com/programs?page=1" => [
        {
          "items" => [{ "slug" => "im-prog", "title" => "IM Prog", "disabled" => false, "managed" => true, "country" => "IM", "bounty_reward_min" => 50, "bounty_reward_max" => 500 }],
          "pagination" => { "results_per_page" => 20 }
        }.to_json,
        200
      ],
      "https://api.yeswehack.com/programs/im-prog" => [
        {
          "disabled" => false,
          "business_unit" => { "currency" => "USD" },
          "scopes" => [{ "scope" => "web.example.fr", "scope_type" => "web-application" }],
          "out_of_scope" => []
        }.to_json,
        200
      ]
    }
    ywh_im.define_singleton_method(:fetch) { |url| ywh_im_responses.fetch(url) }
    ywh_im_progs = ywh_im.scrape
    assert_equal "FR", ywh_im_progs[0]["country_code"]
    assert_equal "domain", ywh_im_progs[0]["country_basis"]
    assert_equal "IM", ywh_im_progs[0].dig("platform_data", "country")

    # 3b. Bugcrowd: serviceLevel -> managed, engagement/catalog metadata, target identity fields & tags
    bc_brief = {
      "data" => {
        "brief" => {
          "id" => "brief-uuid-1",
          "name" => "Acme BC",
          "collaborationEnabled" => true,
          "industryTagId" => "ind-uuid-1",
          "safeHarborStatus" => { "status" => "partial", "label" => "Partial safe harbor" }
        },
        "engagement" => {
          "id" => "eng-uuid-1",
          "bountyId" => "bnty-uuid-1",
          "code" => "acme-bc",
          "startsAt" => "2026-01-01T00:00:00Z",
          "endsAt" => nil,
          "state" => "in_progress_paused"
        },
        "engagementConfiguration" => {
          "participation" => "open",
          "crowdSelectionStrategy" => "none"
        },
        "scope" => [
          {
            "id" => "grp-uuid-1",
            "name" => "Web Apps",
            "inScope" => true,
            "rewardRangeData" => { "1" => { "min" => 1000, "max" => 5000 }, "programMax" => 5000 },
            "targets" => [
              {
                "id" => "tgt-uuid-1",
                "uri" => "https://app.acme.example",
                "name" => "Acme App",
                "ipAddress" => "192.0.2.10",
                "category" => "website",
                "tags" => [{ "name" => "API Testing" }, { "name" => "OWASP" }]
              }
            ]
          }
        ]
      }
    }.to_json
    bc_html = '<div data-api-endpoints="{&quot;engagementBriefApi&quot;:{&quot;getBriefVersionDocument&quot;:&quot;/engagements/acme-bc/changelog/v1&quot;}}" data-react-class="ResearcherEngagementBrief"></div>'
    bc = VdpAtlasScraper::Platforms::Bugcrowd.new
    bc_responses = {
      "https://bugcrowd.com/engagements/acme-bc" => [bc_html, 200],
      "https://bugcrowd.com/engagements/acme-bc/changelog/v1.json" => [bc_brief, 200]
    }
    bc.define_singleton_method(:fetch) { |url, _ctx| bc_responses.fetch(url) }
    catalog_entry = {
      "industryName" => "Software",
      "isDemo" => false,
      "scopeRank" => 3,
      "serviceLevel" => "Self-managed",
      "accessStatus" => "open",
      "logoUrl" => "https://logos.bugcrowdusercontent.com/acme.png",
      "productEngagementType" => { "label" => "Bug Bounty", "iconVariant" => "bug-bounty" },
      "rewardSummary" => { "summary" => "Points - $5,000", "minReward" => "Points", "maxReward" => "$5,000" }
    }
    bc_prog = bc.send(:fetch_program, "/engagements/acme-bc", "2026-12-30", category: "bug_bounty", catalog_entry: catalog_entry)
    assert_equal 3, VdpAtlasScraper::Platforms::Bugcrowd.schema_version
    assert_equal false, bc_prog["managed"]
    assert_equal "partial", bc_prog["safe_harbor"]
    assert_equal "paused", bc_prog["submission_state"]
    assert_equal "Self-managed", bc_prog.dig("platform_data", "service_level")
    assert_equal "Points", bc_prog.dig("platform_data", "reward_summary", "min_reward")
    assert_equal "grp-uuid-1", bc_prog.dig("platform_data", "reward_ranges", 0, "group_id")
    assert_equal "Web Apps", bc_prog.dig("platform_data", "reward_ranges", 0, "group_name")
    assert_equal [{
      "target" => "https://app.acme.example",
      "type" => "website",
      "group_index" => 0,
      "id" => "tgt-uuid-1",
      "uri" => "https://app.acme.example",
      "name" => "Acme App",
      "ip_address" => "192.0.2.10",
      "tags" => ["API Testing", "OWASP"]
    }], bc.scopes_by_id["bc-acme-bc"]["in_scope"]
    assert_equal "open", bc.send(:submission_state_of, "in_progress")
    assert_equal "paused", bc.send(:submission_state_of, "in_progress_paused")
    assert_nil bc.send(:submission_state_of, "unexpected_state")

    # 4. Duplicate scope selection keeps the richer record's scope entry
    scopes_map = {}
    VdpAtlasScraper::Model.record_scope(
      scopes_map, "dup-prog",
      [{ "target" => "a.example", "type" => "web" }, { "target" => "b.example", "type" => "web" }],
      [], has_reward_max: true
    )
    VdpAtlasScraper::Model.record_scope(
      scopes_map, "dup-prog",
      [{ "target" => "only-one.example", "type" => "web" }],
      [], has_reward_max: false
    )
    assert_equal 2, scopes_map["dup-prog"]["in_scope"].length
    assert_equal({ "in_scope" => [{ "target" => "a.example", "type" => "web" }, { "target" => "b.example", "type" => "web" }], "out_of_scope" => [] }, VdpAtlasScraper::Model.clean_scope_entry(scopes_map["dup-prog"]))

    # 5. Cross-repo validation against companion vdp-atlas validate_platforms.py
    validator = File.expand_path("../../vdp-atlas/scripts/validate_platforms.py", __dir__)
    if File.exist?(validator)
      require "tmpdir"
      require "fileutils"
      Dir.mktmpdir do |tmp|
        plat_dir = File.join(tmp, "data", "platforms")
        scopes_dir = File.join(plat_dir, "scopes")
        FileUtils.mkdir_p(scopes_dir)
        synced_at = "2026-12-30"
        {
          "hackerone-platform" => [h1_progs, h1.scopes_by_id],
          "hackerone-external" => [h1_ext_progs, nil],
          "bugcrowd" => [[bc_prog], bc.scopes_by_id],
          "intigriti" => [[ig_prog], ig.scopes_by_id],
          "yeswehack" => [ywh_progs, ywh.scopes_by_id]
        }.each do |plat, (progs, smap)|
          File.write(
            File.join(plat_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 3, "platform" => plat, "synced_at" => synced_at, "programs" => progs }) + "\n"
          )
          next if smap.nil?

          clean = smap.transform_values { |v| VdpAtlasScraper::Model.clean_scope_entry(v) }
          File.write(
            File.join(scopes_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 3, "platform" => plat, "synced_at" => synced_at, "scopes" => clean }) + "\n"
          )
        end
        countries_src = File.expand_path("../../vdp-atlas/data/countries.json", __dir__)
        FileUtils.cp(countries_src, File.join(tmp, "data", "countries.json")) if File.exist?(countries_src)
        out = `python3 #{validator} #{File.join(tmp, "data")} 2>&1`
        assert $?.success?, "validate_platforms.py failed:\n#{out}"
      end
    end
  end

  def test_intigriti_uses_researcher_api_with_pat_and_maps_fields
    prev = ENV["INTIGRITI_PAT"]
    ENV["INTIGRITI_PAT"] = "test-pat"
    list_url = "https://api.intigriti.com/external/researcher/v1/programs?limit=500&offset=0"
    list_payload = {
      "maxCount" => 4,
      "records" => [
        {
          "id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          "handle" => "Acme-App",
          "name" => "Acme App",
          "minBounty" => { "value" => 100, "currency" => "EUR" },
          "maxBounty" => { "value" => 1000.0, "currency" => "EUR" },
          "confidentialityLevel" => { "id" => 4, "value" => "Public" },
          "status" => { "id" => 3, "value" => "Open" },
          "webLinks" => { "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/acme/Acme-App/detail" }
        },
        {
          "id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "handle" => "invite",
          "name" => "Invite Only",
          "confidentialityLevel" => { "id" => 1, "value" => "Invite only" },
          "status" => { "id" => 3, "value" => "Open" },
          "webLinks" => { "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/acme/invite/detail" }
        },
        {
          "id" => "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
          "handle" => "beta",
          "name" => "Beta Prog",
          "minBounty" => { "value" => 0, "currency" => "USD" },
          "maxBounty" => { "value" => 0, "currency" => "USD" },
          "confidentialityLevel" => { "id" => 4, "value" => "Public" },
          "status" => { "id" => 3, "value" => "Open" },
          "webLinks" => { "detail" => "https://www.intigriti.com/programs/beta-org/beta/detail" }
        },
        {
          "id" => "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
          "handle" => "tac",
          "name" => "TAC Prog",
          "confidentialityLevel" => { "id" => 4, "value" => "Public" },
          "status" => { "id" => 3, "value" => "Open" },
          "webLinks" => { "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/acme/tac/detail" }
        }
      ]
    }.to_json
    detail_payloads = {
      "https://api.intigriti.com/external/researcher/v1/programs/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" => {
        "domains" => {
          "id" => "v1", "createdAt" => 1,
          "content" => [
            {
              "id" => "d1", "type" => { "id" => 1, "value" => "URL" },
              "endpoint" => "web.acme.de", "tier" => { "id" => 2, "value" => "Tier 2" },
              "description" => "", "requiredSkills" => []
            },
            {
              "id" => "d2", "type" => { "id" => 1, "value" => "URL" },
              "endpoint" => "legacy.acme.gov.uk", "tier" => { "id" => 5, "value" => "Out of scope" },
              "description" => "", "requiredSkills" => []
            }
          ]
        },
        "rulesOfEngagement" => {
          "id" => "r1", "createdAt" => 1,
          "content" => {
            "description" => "", "testingRequirements" => {},
            "safeHarbour" => true
          }
        }
      }.to_json,
      "https://api.intigriti.com/external/researcher/v1/programs/cccccccc-cccc-4ccc-8ccc-cccccccccccc" => {
        "domains" => { "id" => "v2", "createdAt" => 2, "content" => [] },
        "rulesOfEngagement" => nil
      }.to_json
    }
    auth_headers = []
    stub_http = Object.new
    stub_http.define_singleton_method(:post_json) do |_url, _payload, headers: {}|
      body = {
        "results" => [
          {
            "hits" => [
              {
                "programId" => "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
                "tacRequired" => false,
                "twoFactorRequired" => false
              },
              {
                "programId" => "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
                "tacRequired" => true,
                "twoFactorRequired" => false
              }
            ]
          }
        ]
      }.to_json
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end
    stub_http.define_singleton_method(:get) do |url, headers: {}|
      auth_headers << headers["Authorization"]
      body = if url == list_url
               list_payload
             else
               detail_payloads.fetch(url)
             end
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end

    ig = VdpAtlasScraper::Platforms::Intigriti.new(http: stub_http)
    programs = ig.scrape
    assert_equal 2, programs.length
    assert_equal [], ig.failed_ids
    assert_equal ["Bearer test-pat", "Bearer test-pat", "Bearer test-pat"], auth_headers

    p1 = programs.find { |p| p["id"] == "ig-acme-acme-app" }
    refute_nil p1
    assert_equal "Acme App", p1["name"]
    assert_equal "https://www.intigriti.com/programs/acme/Acme-App/detail", p1["program_url"]
    assert_equal "DE", p1["country_code"]
    assert_equal "unknown", p1["org_type"]
    assert_equal true, p1["offers_bounties"]
    assert_equal 100, p1["reward_min"]
    assert_equal 1000, p1["reward_max"]
    assert_equal "EUR", p1["reward_currency"]
    assert_equal "stated", p1["safe_harbor"]
    assert_equal 1, p1["scope_in_count"]
    assert_equal 1, p1["scope_out_count"]
    assert_equal "acme", p1.dig("platform_data", "company_handle")
    assert_equal "Acme-App", p1.dig("platform_data", "handle")
    assert_equal "open", p1.dig("platform_data", "status")
    assert_equal "public", p1.dig("platform_data", "confidentiality_level")
    assert_nil p1.dig("platform_data", "tac_required")
    assert_nil p1.dig("platform_data", "two_factor_required")
    assert_equal 1, ig.scopes_by_id["ig-acme-acme-app"]["in_scope"].length
    assert_equal 1, ig.scopes_by_id["ig-acme-acme-app"]["out_of_scope"].length

    p2 = programs.find { |p| p["id"] == "ig-beta-org-beta" }
    refute_nil p2
    assert_equal "unknown", p2["safe_harbor"]
    assert_equal false, p2["offers_bounties"]
    assert_nil p2["reward_max"]
    assert_equal 0, p2["scope_in_count"]
    assert_equal false, p2.dig("platform_data", "tac_required")
    assert_equal false, p2.dig("platform_data", "two_factor_required")
  ensure
    ENV["INTIGRITI_PAT"] = prev
  end

  def test_intigriti_falls_back_to_legacy_when_researcher_api_list_fails
    prev = ENV["INTIGRITI_PAT"]
    ENV["INTIGRITI_PAT"] = "expired-pat"
    calls = []
    stub_http = Object.new
    stub_http.define_singleton_method(:get) do |url, headers: {}|
      calls << url
      VdpAtlasScraper::HttpClient::Response.new(401, "", {})
    end
    stub_http.define_singleton_method(:post_json) do |url, _payload, headers: {}|
      calls << url
      body = {
        "results" => [
          {
            "hits" => [
              {
                "companyHandle" => "acme", "handle" => "prog", "name" => "Legacy Prog",
                "status" => 3, "confidentialityLevel" => 4,
                "tacRequired" => false, "twoFactorRequired" => false,
                "minBounty" => { "value" => 50, "currency" => "USD" },
                "maxBounty" => { "value" => 500, "currency" => "USD" }
              }
            ]
          }
        ]
      }.to_json
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end
    stub_http.define_singleton_method(:get_json) do |url, headers: {}|
      calls << url
      {
        "assetsCollection" => [
          {
            "createdAt" => 1,
            "content" => {
              "assetsAndGroups" => [
                { "name" => "portal.acme.co.id", "typeId" => 1, "bountyTierId" => 2 }
              ]
            }
          }
        ]
      }
    end

    ig = VdpAtlasScraper::Platforms::Intigriti.new(http: stub_http)
    programs = ig.scrape
    assert_equal 1, programs.length
    assert_equal [], ig.failed_ids
    assert_includes calls, "https://api.intigriti.com/external/researcher/v1/programs?limit=500&offset=0"
    assert_includes calls, "https://app.intigriti.com/api/core/public/programs/acme/prog"
    assert_equal "ig-acme-prog", programs[0]["id"]
    assert_equal "ID", programs[0]["country_code"]
    assert_equal "unknown", programs[0]["safe_harbor"]
    assert_equal 1, programs[0]["scope_in_count"]
  ensure
    ENV["INTIGRITI_PAT"] = prev
  end

  def test_intigriti_falls_back_per_program_then_records_failed_id
    prev = ENV["INTIGRITI_PAT"]
    ENV["INTIGRITI_PAT"] = "test-pat"
    list_url = "https://api.intigriti.com/external/researcher/v1/programs?limit=500&offset=0"
    list_payload = {
      "maxCount" => 2,
      "records" => [
        {
          "id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          "handle" => "ok", "name" => "OK Prog",
          "minBounty" => { "value" => 100, "currency" => "USD" },
          "maxBounty" => { "value" => 1000, "currency" => "USD" },
          "confidentialityLevel" => { "id" => 4, "value" => "Public" },
          "status" => { "id" => 3, "value" => "Open" },
          "webLinks" => { "detail" => "https://www.intigriti.com/programs/acme/ok/detail" }
        },
        {
          "id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "handle" => "bad", "name" => "Bad Prog",
          "minBounty" => { "value" => 0, "currency" => "USD" },
          "maxBounty" => { "value" => 0, "currency" => "USD" },
          "confidentialityLevel" => { "id" => 4, "value" => "Public" },
          "status" => { "id" => 3, "value" => "Open" },
          "webLinks" => { "detail" => "https://www.intigriti.com/programs/acme/bad/detail" }
        }
      ]
    }.to_json
    stub_http = Object.new
    stub_http.define_singleton_method(:post_json) do |_url, _payload, headers: {}|
      VdpAtlasScraper::HttpClient::Response.new(200, { "results" => [{ "hits" => [] }] }.to_json, {})
    end
    stub_http.define_singleton_method(:get) do |url, headers: {}|
      if url == list_url
        VdpAtlasScraper::HttpClient::Response.new(200, list_payload, {})
      else
        VdpAtlasScraper::HttpClient::Response.new(403, "Forbidden", {})
      end
    end
    stub_http.define_singleton_method(:get_json) do |url, headers: {}|
      if url.end_with?("/acme/ok")
        {
          "assetsCollection" => [
            {
              "createdAt" => 1,
              "content" => {
                "assetsAndGroups" => [
                  { "name" => "portal.acme.co.id", "typeId" => 1, "bountyTierId" => 2 }
                ]
              }
            }
          ]
        }
      else
        raise "GET #{url}: status 403"
      end
    end

    ig = VdpAtlasScraper::Platforms::Intigriti.new(http: stub_http)
    programs = ig.scrape
    assert_equal 1, programs.length
    assert_equal ["ig-acme-bad"], ig.failed_ids
    p1 = programs[0]
    assert_equal "ig-acme-ok", p1["id"]
    assert_equal "unknown", p1["safe_harbor"]
    assert_equal 100, p1["reward_min"]
    assert_equal 1000, p1["reward_max"]
    assert_equal 1, p1["scope_in_count"]
  ensure
    ENV["INTIGRITI_PAT"] = prev
  end

  def test_intigriti_researcher_api_paginates_with_short_page
    prev = ENV["INTIGRITI_PAT"]
    ENV["INTIGRITI_PAT"] = "test-pat"
    list_url = "https://api.intigriti.com/external/researcher/v1/programs?limit=500&offset="
    records = (1..3).map do |i|
      {
        "id" => format("aaaaaaaa-aaaa-4aaa-8aaa-%012d", i),
        "handle" => "prog#{i}",
        "name" => "Prog #{i}",
        "confidentialityLevel" => { "id" => 4, "value" => "Public" },
        "status" => { "id" => 3, "value" => "Open" },
        "webLinks" => { "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/acme/prog#{i}/detail" }
      }
    end
    pages = {
      "#{list_url}0" => { "maxCount" => 3, "records" => records[0, 2] }.to_json,
      "#{list_url}2" => { "maxCount" => 3, "records" => records[2, 1] }.to_json
    }
    requested = []
    stub_http = Object.new
    stub_http.define_singleton_method(:post_json) do |_url, _payload, headers: {}|
      VdpAtlasScraper::HttpClient::Response.new(200, { "results" => [{ "hits" => [] }] }.to_json, {})
    end
    stub_http.define_singleton_method(:get) do |url, headers: {}|
      requested << url
      body = if pages.key?(url)
               pages[url]
             else
               { "domains" => { "content" => [] }, "rulesOfEngagement" => nil }.to_json
             end
      VdpAtlasScraper::HttpClient::Response.new(200, body, {})
    end

    ig = VdpAtlasScraper::Platforms::Intigriti.new(http: stub_http)
    programs = ig.scrape
    assert_equal 3, programs.length
    assert_equal [], ig.failed_ids
    assert_includes requested, "#{list_url}0"
    assert_includes requested, "#{list_url}2"
  ensure
    ENV["INTIGRITI_PAT"] = prev
  end

  def test_intigriti_retries_with_basic_auth_on_bearer_401
    prev = ENV["INTIGRITI_PAT"]
    ENV["INTIGRITI_PAT"] = "test-pat"
    list_url = "https://api.intigriti.com/external/researcher/v1/programs?limit=500&offset=0"
    record = {
      "id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "handle" => "ok",
      "name" => "OK Prog",
      "confidentialityLevel" => { "id" => 4, "value" => "Public" },
      "status" => { "id" => 3, "value" => "Open" },
      "webLinks" => { "detail" => "https://www.intigriti.com/programs/acme/ok/detail" }
    }
    auth_headers = []
    stub_http = Object.new
    stub_http.define_singleton_method(:post_json) do |_url, _payload, headers: {}|
      VdpAtlasScraper::HttpClient::Response.new(200, { "results" => [{ "hits" => [] }] }.to_json, {})
    end
    stub_http.define_singleton_method(:get) do |url, headers: {}|
      auth_headers << headers["Authorization"]
      body = if url == list_url
               if headers["Authorization"] == "Bearer test-pat"
                 nil
               else
                 { "maxCount" => 1, "records" => [record] }.to_json
               end
             else
               { "domains" => { "content" => [] }, "rulesOfEngagement" => nil }.to_json
             end
      if url == list_url && body.nil?
        VdpAtlasScraper::HttpClient::Response.new(401, "", {})
      else
        VdpAtlasScraper::HttpClient::Response.new(200, body, {})
      end
    end

    ig = VdpAtlasScraper::Platforms::Intigriti.new(http: stub_http)
    programs = ig.scrape
    basic = "Basic #{["test-pat:test-pat"].pack('m0')}"
    assert_equal 1, programs.length
    assert_equal [], ig.failed_ids
    assert_equal ["Bearer test-pat", basic, basic], auth_headers
  ensure
    ENV["INTIGRITI_PAT"] = prev
  end

  def test_intigriti_parses_company_handle_from_redirect_links
    ig = VdpAtlasScraper::Platforms::Intigriti.new
    assert_equal(
      "uz leuven",
      ig.send(:api_company_handle, {
        "webLinks" => {
          "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/uz leuven/ehealthhub%26meta-hubvznkul/detail"
        }
      })
    )
    assert_equal(
      "nestlé",
      ig.send(:api_company_handle, {
        "webLinks" => {
          "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/nestlé/nestl%c3%a9vdp/detail"
        }
      })
    )
    assert_equal(
      "encoded-org",
      ig.send(:api_company_handle, {
        "webLinks" => {
          "detail" => "https://app.intigriti.com/auth/dashboard?redirect=%2Fprograms%2Fencoded-org%2Fprog%2Fdetail"
        }
      })
    )
    assert_equal(
      "acme+co",
      ig.send(:api_company_handle, {
        "webLinks" => {
          "detail" => "https://app.intigriti.com/auth/dashboard?redirect=/programs/acme+co/prog/detail"
        }
      })
    )
  end

  def test_batch1_per_platform_data_and_scopes
    require "tmpdir"
    require "fileutils"

    # 1. Immunefi: structured platform_data, duplicate assets preserved,
    # eligibility/poc/wallet/logo/audits/known_issues emitted, rewardsPool/isSafeHarbor omitted,
    # hidden scope -> null count + no sidecar, reward_min from min/fixed rewards
    im_catalog = [
      {
        "slug" => "demo-defi",
        "project" => "Demo DeFi",
        "websiteUrl" => "https://demo.example/",
        "launchDate" => "2025-01-10T05:00:00.000Z",
        "endDate" => nil,
        "updatedDate" => "2026-12-28T11:29:46.044Z",
        "pausedAt" => nil,
        "evaluationEndDate" => nil,
        "kyc" => true,
        "inviteOnly" => false,
        "isPaused" => false,
        "hideAssetsInScope" => nil,
        "ecosystem" => ["ETH"],
        "productType" => ["DEX"],
        "programType" => ["Smart Contract"],
        "projectType" => ["Defi"],
        "rewardsToken" => "USDC",
        "rewardsPool" => 0,
        "primaryPaymentWallet" => "EVM",
        "githubUrl" => "https://github.com/demo/contracts",
        "language" => ["Solidity"],
        "features" => ["Payout Flow"],
        "immunefiStandard" => true,
        "responsiblePublicationCategory" => "category_3",
        "tenPercentEconomicRule" => true,
        "eligibilityCriteria" => ["no_ofac_sdn", "no_employee"],
        "pocPerTypeAndSeverity" => ["smart_contract - critical", "smart_contract - low"],
        "logo" => "https://cdn.example/demo.webp",
        "audits" => [
          { "id" => "db_abc", "url" => "https://github.com/demo/audits", "auditor" => "All audits", "date" => "2026-06-10T00:00:00.000Z" }
        ],
        "knownIssues" => [
          { "id" => 1489, "link" => "https://github.com/demo/issues", "description" => "Known issue note",
            "lastUpdatedAt" => "2026-03-30T22:00:00.000Z", "relatedImpactInScope" => "smart_contract" }
        ],
        "maxBounty" => 500_000,
        "rewards" => [
          {
            "id" => 1,
            "severity" => "critical",
            "assetType" => "smart_contract",
            "rewardModel" => "range",
            "minReward" => 30_000,
            "maxReward" => 500_000,
            "rewardCalculationPercentage" => 10,
            "pocRequired" => true,
            "primacy" => nil
          }
        ],
        "assets" => [
          { "id" => "99596", "url" => "https://etherscan.io/address/0xabc", "type" => "smart_contract",
            "isPrimacyOfImpact" => true, "isSafeHarbor" => false,
            "addedAt" => "2026-05-04T09:39:08.649Z", "revision" => 0, "description" => "Demo Vault" },
          { "id" => "1HWax05ZGVCUGhWL0sNHQM", "url" => "https://etherscan.io/address/0xabc", "type" => "smart_contract",
            "isPrimacyOfImpact" => false, "isSafeHarbor" => false,
            "addedAt" => "2026-05-05T00:00:00.000Z", "revision" => 2, "description" => nil }
        ]
      },
      {
        # Hidden scope: count must be null and no sidecar entry recorded,
        # even though the payload still lists assets.
        "slug" => "hidden-defi", "project" => "Hidden DeFi",
        "websiteUrl" => "https://hidden.example/", "hideAssetsInScope" => true,
        "maxBounty" => 2000,
        "rewards" => [{ "severity" => "critical", "assetType" => "smart_contract", "rewardModel" => "range", "maxReward" => 2000 }],
        "assets" => [{ "id" => "1", "url" => "https://etherscan.io/address/0xdef", "type" => "smart_contract", "isPrimacyOfImpact" => false }]
      },
      {
        # Fixed-model rows only: reward_min is the smallest fixedReward,
        # ignoring null/zero floors.
        "slug" => "fixed-defi", "project" => "Fixed DeFi",
        "websiteUrl" => "https://fixed.example/", "hideAssetsInScope" => false,
        "maxBounty" => 10_000,
        "rewards" => [
          { "severity" => "critical", "rewardModel" => "fixed", "fixedReward" => 5000 },
          { "severity" => "low", "rewardModel" => "fixed", "fixedReward" => 250, "minReward" => 0 },
          { "severity" => "medium", "rewardModel" => "range", "minReward" => nil, "maxReward" => 1000 }
        ],
        "assets" => []
      },
      {
        # Inconsistent source: derived floor above maxBounty -> honest null.
        "slug" => "inverted-defi", "project" => "Inverted DeFi",
        "websiteUrl" => "https://inverted.example/", "hideAssetsInScope" => false,
        "maxBounty" => 100,
        "rewards" => [{ "severity" => "low", "rewardModel" => "range", "minReward" => 500, "maxReward" => 100 }],
        "assets" => []
      }
    ]
    im_http = Object.new
    im_http.define_singleton_method(:get_json) { |_url| im_catalog }
    prev_http_new = VdpAtlasScraper::HttpClient.method(:new)
    VdpAtlasScraper::HttpClient.define_singleton_method(:new) { |**_kw| im_http }
    im = VdpAtlasScraper::Platforms::Immunefi.new
    im_progs = im.scrape
    VdpAtlasScraper::HttpClient.define_singleton_method(:new, prev_http_new)

    assert_equal 2, VdpAtlasScraper::Platforms::Immunefi.schema_version
    assert_equal 4, im_progs.length
    im_pd = im_progs[0]["platform_data"]
    assert_equal "demo-defi", im_pd["slug"]
    assert_equal "2025-01-10T05:00:00Z", im_pd["launch_date"]
    assert_equal "2026-12-28T11:29:46Z", im_pd["updated_date"]
    assert_equal true, im_pd["kyc"]
    assert_equal "USDC", im_pd["rewards_token"]
    assert_equal "https://github.com/demo/contracts", im_pd["github_url"]
    assert_equal "category_3", im_pd["responsible_publication_category"]
    assert_equal true, im_pd["ten_percent_economic_rule"]
    assert_equal "EVM", im_pd["primary_payment_wallet"]
    assert_equal %w[no_ofac_sdn no_employee], im_pd["eligibility_criteria"]
    assert_equal ["smart_contract - critical", "smart_contract - low"], im_pd["poc_per_type_and_severity"]
    assert_equal "https://cdn.example/demo.webp", im_pd["logo_url"]
    assert_equal(
      [{ "id" => "db_abc", "url" => "https://github.com/demo/audits", "auditor" => "All audits", "date" => "2026-06-10T00:00:00Z" }],
      im_pd["audits"]
    )
    assert_equal(
      [{ "id" => 1489, "link" => "https://github.com/demo/issues", "description" => "Known issue note",
         "last_updated_at" => "2026-03-30T22:00:00Z", "related_impact_in_scope" => "smart_contract" }],
      im_pd["known_issues"]
    )
    refute im_pd.key?("rewards_pool")
    assert_equal 1, im_pd["rewards"].length
    assert_equal "critical", im_pd["rewards"][0]["severity"]
    assert_equal "unknown", im_progs[0]["safe_harbor"]
    assert_equal 30_000, im_progs[0]["reward_min"]
    assert_equal 500_000, im_progs[0]["reward_max"]
    assert_equal "USD", im_progs[0]["reward_currency"]
    assert_equal 2, im_progs[0]["scope_in_count"]
    assert_nil im_progs[0]["scope_out_count"]
    assert_equal 2, im.scopes_by_id["immunefi-demo-defi"]["in_scope"].length
    assert_equal [], im.scopes_by_id["immunefi-demo-defi"]["out_of_scope"]
    refute im.scopes_by_id["immunefi-demo-defi"]["in_scope"][0].key?("is_safe_harbor")
    assert_includes [true, false], im.scopes_by_id["immunefi-demo-defi"]["in_scope"][0]["is_primacy_of_impact"]
    im_asset = im.scopes_by_id["immunefi-demo-defi"]["in_scope"].find { |a| a["id"] == "99596" }
    assert_equal "2026-05-04T09:39:08Z", im_asset["added_at"]
    assert_equal 0, im_asset["revision"]
    assert_equal "Demo Vault", im_asset["description"]
    im_asset2 = im.scopes_by_id["immunefi-demo-defi"]["in_scope"].find { |a| a["id"] == "1HWax05ZGVCUGhWL0sNHQM" }
    assert_equal 2, im_asset2["revision"]
    assert_nil im_asset2["description"]

    im_hidden = im_progs.find { |pr| pr["id"] == "immunefi-hidden-defi" }
    assert_nil im_hidden["scope_in_count"]
    assert_nil im_hidden["scope_out_count"]
    refute im.scopes_by_id.key?("immunefi-hidden-defi")
    assert_equal true, im_hidden.dig("platform_data", "hide_assets_in_scope")
    assert_equal [], im_hidden.dig("platform_data", "eligibility_criteria")
    assert_equal [], im_hidden.dig("platform_data", "poc_per_type_and_severity")
    assert_nil im_hidden.dig("platform_data", "primary_payment_wallet")
    assert_nil im_hidden.dig("platform_data", "logo_url")
    assert_equal [], im_hidden.dig("platform_data", "audits")
    assert_equal [], im_hidden.dig("platform_data", "known_issues")
    assert_nil im_hidden["reward_min"]

    im_fixed = im_progs.find { |pr| pr["id"] == "immunefi-fixed-defi" }
    assert_equal 250, im_fixed["reward_min"]
    assert_equal 0, im_fixed["scope_in_count"]
    assert_equal [], im.scopes_by_id["immunefi-fixed-defi"]["in_scope"]

    im_inverted = im_progs.find { |pr| pr["id"] == "immunefi-inverted-defi" }
    assert_nil im_inverted["reward_min"]
    assert_equal 100, im_inverted["reward_max"]

    # 2. HackenProof: structured platform_data, Private strings -> nil, company/detail fields and scope metadata preserved
    hp = VdpAtlasScraper::Platforms::Hackenproof.new
    hp_responses = {
      "https://hackenproof.com/programs-api/programs?not_audits=true&page=1&per_page=100" => [
        {
          "programs" => [
            {
              "slug" => "private-stats",
              "title" => "Private Stats",
              "state" => "published",
              "status" => { "name" => "Active" },
              "min_bounty" => "100.0",
              "max_bounty" => "10000.0",
              "managed_by_company_name" => "HackenProof",
              "total_rewards" => "Private",
              "submitted_reports" => "Private",
              "published_date" => "09 Dec 2026"
            }
          ],
          "next_page" => nil
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/vdp_programs?page=1&per_page=100" => [{ "programs" => [], "next_page" => nil }.to_json, 200],
      "https://hackenproof.com/programs-api/programs/private-stats" => [
        {
          "slug" => "private-stats",
          "title" => "Private Stats",
          "company" => { "slug" => "pco", "company_name" => "Private Co" },
          "private" => false,
          "managed_by_company_name" => "HackenProof",
          "kyc_required" => false,
          "kyc_required_for_payment" => true,
          "poc_required" => true,
          "dual_defence" => false,
          "submission_cost" => 1,
          "min_reputation_points" => 100,
          "start_date" => "09 Dec 2026",
          "end_date" => nil,
          "published_date" => "09 Dec 2026",
          "updated_at" => "16 Dec 2026",
          "unending_program" => true,
          "total_rewards" => "Private",
          "submitted_reports" => "Private",
          "valid_reports_count" => 4,
          "views_count" => 2500,
          "min_bounty" => "100.0",
          "max_bounty" => "10000.0",
          "state" => "published",
          "status" => { "name" => "Active" },
          "focus_area" => "## Long markdown policy prose",
          "audit_program" => false, "deposit" => false, "hai_reward" => 0,
          "hacker_ranks_count" => 12, "new_program" => false,
          "program_of_the_week" => true,
          "logo" => "/uploads/bounty_program/logo/pco/logo.png",
          "rewards" => {
            "low_min" => 100, "low_max" => 500,
            "medium_min" => 500, "medium_max" => 2000,
            "high_min" => 2000, "high_max" => 5000,
            "critical_min" => 5000, "critical_max" => 10_000
          },
          "sla" => { "first_response" => 3, "resolution_time" => 14, "time_to_reward" => 7, "time_to_triage" => 3 },
          "labels" => { "types" => ["Web"], "languages" => ["Solidity"], "platforms" => [], "project_types" => ["DeFi"] },
          "repo_url" => "",
          "pool_url" => "https://github.com/pco/pool",
          "final_report_url" => "",
          "scopes" => [
            { "id" => "pco-1", "position" => 0, "target" => "https://app.pco.example", "title" => "Web", "criticality" => "Critical", "out_of_scope" => false, "target_description" => "markdown prose" },
            { "id" => "pco-2", "position" => 1, "target" => "https://docs.pco.example", "title" => "Web", "criticality" => "None", "out_of_scope" => true, "target_description" => "" }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/companies/pco" => [{
        "website_link" => "https://pco.example",
        "twitter_link" => "https://x.com/pco", "telegram_link" => "",
        "discord_link" => "https://discord.gg/pco", "linkedin_link" => "",
        "contact_us_link" => "", "bounty_programs_count" => 2,
        "vdp_programs_count" => 0, "submissions" => 82, "tvl" => 1000,
        "kyc" => true, "max_bounty" => 50_000,
        "created_at" => "November  4, 2026", "last_program_published_at" => nil
      }.to_json, 200]
    }
    hp.define_singleton_method(:fetch) { |url| hp_responses.fetch(url) }
    hp_progs = hp.scrape

    assert_equal 2, VdpAtlasScraper::Platforms::Hackenproof.schema_version
    hp_pd = hp_progs[0]["platform_data"]
    assert_equal "pco", hp_pd["company_slug"]
    assert_equal "Private Co", hp_pd["company_name"]
    assert_equal "2026-12-09", hp_pd["published_date"]
    assert_equal "2026-12-16", hp_pd["updated_at"]
    assert_nil hp_pd["total_rewards"]
    assert_nil hp_pd["submitted_reports"]
    assert_equal 4, hp_pd["valid_reports_count"]
    assert_equal 2500, hp_pd["views_count"]
    assert_equal "https://github.com/pco/pool", hp_pd["pool_url"]
    assert_nil hp_pd["repo_url"]
    assert_equal "## Long markdown policy prose", hp_pd["focus_area"]
    assert_equal "published", hp_pd["state"]
    assert_equal "Active", hp_pd["status_name"]
    assert_equal false, hp_pd["audit_program"]
    assert_equal 0, hp_pd["hai_reward"]
    assert_equal 12, hp_pd["hacker_ranks_count"]
    assert_equal true, hp_pd["program_of_the_week"]
    assert_equal "https://hackenproof.com/uploads/bounty_program/logo/pco/logo.png", hp_pd["logo_url"]
    assert_equal "https://x.com/pco", hp_pd["company_twitter_link"]
    assert_nil hp_pd["company_telegram_link"]
    assert_equal 2, hp_pd["company_bounty_programs_count"]
    assert_equal 82, hp_pd["company_submissions"]
    assert_equal true, hp_pd["company_kyc"]
    assert_equal "2026-11-04", hp_pd["company_created_at"]
    assert_nil hp_pd["company_last_program_published_at"]
    assert_equal [{ "target" => "https://app.pco.example", "type" => "Web", "criticality" => "Critical", "id" => "pco-1", "position" => 0, "target_description" => "markdown prose" }], hp.scopes_by_id["hp-private-stats"]["in_scope"]
    assert_equal [{ "target" => "https://docs.pco.example", "type" => "Web", "criticality" => "None", "id" => "pco-2", "position" => 1, "target_description" => nil }], hp.scopes_by_id["hp-private-stats"]["out_of_scope"]

    # 3. Standoff365: reward tiers, vendor, rating, statistics, scope severity, confirmation-gated omitted from sidecar
    so_http = Object.new
    so_build = "b1"
    so_responses = {
      "https://api.standoff365.com/api/bug-bounty/program?page=1" => [
        200,
        {
          "items" => [
            {
              "id" => 10, "slug" => "demo-so", "name" => "Demo SO",
              "status" => "published", "terms" => "only_vuln",
              "visibility" => "public", "withConfirmation" => false,
              "needsConfirmation" => false, "finished" => false,
              "archivedAt" => nil, "publishedAt" => "2024-01-01T00:00:00.123456Z",
              "finishedAt" => nil, "reportsForbidden" => false,
              "rewardKind" => "money", "standoffTriage" => true,
              "triageType" => "full", "hasTriagers" => true,
              "allowedCountries" => [643], "ageRestriction" => 18,
              "kycRequired" => false
            },
            {
              "id" => 11, "slug" => "gated-so", "name" => "Gated SO",
              "status" => "published", "terms" => "only_vuln",
              "visibility" => "public", "withConfirmation" => true,
              "needsConfirmation" => true, "finished" => false,
              "archivedAt" => nil, "reportsForbidden" => false,
              "rewardKind" => "money", "standoffTriage" => false,
              "triageType" => "no", "hasTriagers" => nil
            }
          ],
          "page" => 1, "total" => 1
        }.to_json
      ],
      "https://bugbounty.standoff365.com/en-US/programs" => [
        200,
        %(<script id="__NEXT_DATA__" type="application/json">#{{ "buildId" => so_build, "props" => { "pageProps" => {} } }.to_json}</script>)
      ],
      "https://bugbounty.standoff365.com/_next/data/#{so_build}/en-US/programs/demo-so.json" => [
        200,
        {
          "pageProps" => {
            "program" => {
              "id" => 10, "name" => "Demo SO",
              "firstResponseTargetSeconds" => 3600, "decisionTargetSeconds" => 7200,
              "payoutTargetSeconds" => nil,
              "createdAt" => "2024-01-01T00:00:00.123456Z",
              "updatedAt" => "2026-12-01T00:00:00Z",
              "contractType" => "competitive", "withContract" => false,
              "participationFormat" => "team", "canShareRewards" => false,
              "duplicateRules" => true, "enableVpn" => true,
              "triageEnabled" => false, "needsKyc" => true,
              "personalEntrepreneursAllowed" => true,
              "participantsCount" => 17, "isExternalPartnerProgram" => true,
              "vendor" => { "id" => 99, "name" => "Demo Vendor", "shortName" => "dv", "status" => "active", "partnerName" => nil, "partnerId" => 1, "created" => "2023-06-01T10:00:00.999Z", "lastModified" => "2026-11-01T10:00:00Z", "publishedAt" => nil, "description" => "do not emit" },
              "rating" => { "status" => "visible", "value" => 4.8 },
              "statistics" => {
                "reportsAccepted" => 5, "reportsTotal" => 10, "reportsInProgress" => nil,
                "lastAcceptedReportDate" => "2026-12-01T12:00:00.500Z",
                "avgFirstResponseSeconds" => 3600.5, "avgDecisionSeconds" => 86_400.0,
                "avgRewardAssignmentSeconds" => nil,
                "rewards" => { "rub" => { "min" => 5000, "max" => 100_000, "totalBounties" => 250_000, "averageBounty" => 50_000, "sumLastPeriod" => 50_000 } }
              }
            },
            "reward" => {
              "currency" => "rub", "onlyMaxPayment" => false,
              "none" => { "minReward" => 0, "maxReward" => 0 },
              "low" => { "minReward" => 5000, "maxReward" => 10_000 },
              "medium" => { "minReward" => 10_000, "maxReward" => 30_000 },
              "high" => { "minReward" => 30_000, "maxReward" => 60_000 },
              "critical" => { "minReward" => 60_000, "maxReward" => 100_000 }
            }
          }
        }.to_json
      ],
      "https://api.standoff365.com/api/bug-bounty/program/scope?program_id=10&sort=severity" => [
        200,
        [{ "id" => 7, "appTypeId" => 2, "programId" => 10, "severity" => "critical", "appTypeName" => "Domain", "scope" => "demo.example" }].to_json
      ],
      "https://bugbounty.standoff365.com/_next/data/#{so_build}/en-US/programs/gated-so.json" => [
        200,
        {
          "pageProps" => {
            "program" => { "id" => 11, "name" => "Gated SO" },
            "reward" => { "currency" => "rub", "onlyMaxPayment" => true, "critical" => { "minReward" => 0, "maxReward" => 50_000 } }
          }
        }.to_json
      ]
    }
    so_http.define_singleton_method(:get) do |url, headers: {}|
      st, body = so_responses.fetch(url) { raise "unexpected URL: #{url}" }
      VdpAtlasScraper::HttpClient::Response.new(st, body, {})
    end
    so = VdpAtlasScraper::Platforms::Standoff365.new(http: so_http)
    so_progs = so.scrape
    assert_equal 2, VdpAtlasScraper::Platforms::Standoff365.schema_version
    so_open = so_progs.find { |p| p["id"] == "standoff365-10" }
    assert_equal "2024-01-01T00:00:00Z", so_open.dig("platform_data", "published_at")
    assert_equal [643], so_open.dig("platform_data", "allowed_countries")
    assert_equal 4.8, so_open.dig("platform_data", "rating", "value")
    refute so_open.dig("platform_data", "vendor").key?("description")
    assert_equal 3600.5, so_open.dig("platform_data", "statistics", "avg_first_response_seconds")
    so_pd = so_open["platform_data"]
    assert_equal 3600, so_pd["first_response_target_seconds"]
    assert_equal 7200, so_pd["decision_target_seconds"]
    assert_nil so_pd["payout_target_seconds"]
    assert_equal false, so_pd["reports_forbidden"]
    assert_equal true, so_pd["has_triagers"]
    assert_equal false, so_pd["finished"]
    assert_equal "2024-01-01T00:00:00Z", so_pd["created_at"]
    assert_equal "2026-12-01T00:00:00Z", so_pd["updated_at"]
    assert_equal "competitive", so_pd["contract_type"]
    assert_equal false, so_pd["with_contract"]
    assert_equal "team", so_pd["participation_format"]
    assert_equal true, so_pd["duplicate_rules"]
    assert_equal true, so_pd["enable_vpn"]
    assert_equal true, so_pd["needs_kyc"]
    assert_equal 17, so_pd["participants_count"]
    assert_equal true, so_pd["is_external_partner_program"]
    assert_equal "2023-06-01T10:00:00Z", so_pd["vendor"]["created"]
    assert_equal "2026-11-01T10:00:00Z", so_pd["vendor"]["last_modified"]
    assert_nil so_pd["vendor"]["published_at"]
    assert_equal [{ "target" => "demo.example", "type" => "Domain", "severity" => "critical", "id" => 7, "app_type_id" => 2 }], so.scopes_by_id["standoff365-10"]["in_scope"]
    refute so.scopes_by_id.key?("standoff365-11")

    # 4. IssueHunt: platform_data, firstActivated normalized, vrts preserved, scope_group_id in sidecar, empty scope omitted,
    # scope group description, languages (no prose), organization icon, test form metadata
    ih_http = Object.new
    ih_payload = {
      "page" => 1, "perPage" => 200, "total" => 2,
      "data" => [
        {
          "id" => "aaaa-1111", "slug" => "demo-ih", "name" => "Bug Bounty",
          "type" => "bounty", "visibility" => "public",
          "activated" => true, "frozen" => false, "deleted" => false,
          "firstActivated" => "Thu Jul 06 2023 08:47:16 GMT+0000 (Coordinated Universal Time)",
          "cvssVersion" => "v3.1", "replySpeed" => 86_400, "newReportsNb" => 2,
          "creditSystem" => nil,
          "organization" => { "id" => "org-1", "name" => "DemoCo", "bountyApproved" => true,
                              "icon" => "https://api.issuehunt.io/organizations/org-1/avatar" },
          "contents" => [
            { "language" => "jp", "description" => "prose jp", "guidelines" => "guide jp" },
            { "language" => "en", "description" => "prose en", "guidelines" => "guide en" },
            { "language" => "en", "description" => "dup", "guidelines" => "dup" }
          ],
          "testForms" => [
            { "id" => "tf-1", "title" => "Testing Guidelines for User Accounts", "description" => "## prose", "program" => "aaaa-1111" }
          ],
          "rewards" => {
            "criticalityRewards" => { "high" => { "from" => 5000, "to" => 30_000 } },
            "vrts" => [{ "criticality" => "medium", "from" => 1000, "to" => 5000 }]
          },
          "scopeGroups" => [
            {
              "id" => "sg-1", "description" => "Demo Access Control", "type" => ["domain"], "identifier" => "app.demo.jp",
              "scopes" => [{ "id" => "s-1", "criticality" => "flex", "vrtId" => nil }]
            }
          ]
        },
        {
          "id" => "bbbb-2222", "slug" => "empty-ih", "name" => "Empty VDP",
          "type" => "vdp", "visibility" => "application",
          "activated" => true, "frozen" => false, "deleted" => false,
          "firstActivated" => nil, "cvssVersion" => "v4", "replySpeed" => nil, "newReportsNb" => 0,
          "creditSystem" => nil,
          "organization" => { "id" => "org-2", "name" => "EmptyCo", "bountyApproved" => false },
          "rewards" => nil,
          "scopeGroups" => []
        }
      ]
    }.to_json
    ih_http.define_singleton_method(:get) { |_url, headers: {}| VdpAtlasScraper::HttpClient::Response.new(200, ih_payload, {}) }
    ih = VdpAtlasScraper::Platforms::Issuehunt.new(http: ih_http)
    ih_progs = ih.scrape
    assert_equal 2, VdpAtlasScraper::Platforms::Issuehunt.schema_version
    ih_p1 = ih_progs.find { |p| p["id"] == "issuehunt-aaaa-1111" }
    assert_equal "2023-07-06T08:47:16Z", ih_p1.dig("platform_data", "first_activated_at")
    assert_equal 86_400, ih_p1.dig("platform_data", "reply_speed")
    assert_equal 2, ih_p1.dig("platform_data", "new_reports_count")
    assert_equal true, ih_p1.dig("platform_data", "organization_bounty_approved")
    assert_equal [{ "criticality" => "medium", "from" => 1000, "to" => 5000 }], ih_p1.dig("platform_data", "rewards", "vrts")
    assert_equal [{ "target" => "app.demo.jp", "type" => "domain", "scope_group_id" => "sg-1" }], ih.scopes_by_id["issuehunt-aaaa-1111"]["in_scope"]
    refute ih.scopes_by_id.key?("issuehunt-bbbb-2222")
    assert_equal "Demo Access Control", ih_p1.dig("platform_data", "scope_groups", 0, "description")
    assert_equal %w[jp en], ih_p1.dig("platform_data", "languages")
    assert_equal "https://api.issuehunt.io/organizations/org-1/avatar", ih_p1.dig("platform_data", "organization_icon")
    assert_equal [{ "id" => "tf-1", "title" => "Testing Guidelines for User Accounts" }], ih_p1.dig("platform_data", "test_forms")
    ih_p2 = ih_progs.find { |pr| pr["id"] == "issuehunt-bbbb-2222" }
    assert_equal [], ih_p2.dig("platform_data", "languages")
    assert_equal [], ih_p2.dig("platform_data", "test_forms")
    assert_nil ih_p2.dig("platform_data", "organization_icon")

    # Cross-repo validation against vdp-atlas validate_platforms.py when checkout is available
    atlas_dir = ENV["ATLAS_REPO_DIR"] || File.expand_path("../../vdp-atlas", __dir__)
    validator = File.join(atlas_dir, "scripts", "validate_platforms.py")
    if File.file?(validator)
      Dir.mktmpdir do |tmp|
        plat_dir = File.join(tmp, "platforms")
        scopes_dir = File.join(plat_dir, "scopes")
        FileUtils.mkdir_p(scopes_dir)
        countries = File.join(atlas_dir, "data", "countries.json")
        FileUtils.cp(countries, File.join(tmp, "countries.json")) if File.file?(countries)
        synced_at = "2026-12-29"
        {
          "immunefi" => [im_progs, im.scopes_by_id],
          "hackenproof" => [hp_progs, hp.scopes_by_id],
          "standoff365" => [so_progs, so.scopes_by_id],
          "issuehunt" => [ih_progs, ih.scopes_by_id]
        }.each do |plat, (progs, sby)|
          File.write(
            File.join(plat_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 2, "platform" => plat, "synced_at" => synced_at, "programs" => progs }) + "\n"
          )
          clean_scopes = {}
          progs.each do |pr|
            pid = pr["id"]
            next if pr["scope_in_count"].nil? && pr["scope_out_count"].nil?

            clean_scopes[pid] = VdpAtlasScraper::Model.clean_scope_entry(sby.fetch(pid))
          end
          File.write(
            File.join(scopes_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 2, "platform" => plat, "synced_at" => synced_at, "scopes" => clean_scopes }) + "\n"
          )
        end
        ok = system("python3", validator, tmp)
        assert ok, "vdp-atlas validate_platforms.py failed on batch 1 adapter fixtures"
      end
    end
  end

  def test_bugbase_and_signalfisher_emit_structured_data_and_validate_cross_repo
    # --- BugBase ---
    bb_list_item = {
      "_id" => "6233757ccab0b23f48677544",
      "programName" => "Demo Bounty",
      "programUsername" => "demo-bounty",
      "programType" => "bugbounty",
      "isPrivate" => false,
      "isManaged" => true,
      "isVisible" => true,
      "isAcceptingBugs" => true,
      "campaignActive" => false,
      "labels" => ["managed"],
      "createdAt" => "2022-03-17T17:53:00.742Z",
      "minBounty" => 100,
      "maxBounty" => 500,
      "avgBounty" => 212.5,
      "bountyVals" => { "low" => "0", "medium" => "100", "high" => "250", "critical" => "500" },
      "scopeGroups" => []
    }
    bb_unresolved_item = {
      "_id" => "6233757ccab0b23f48677599",
      "programName" => "Unresolved VDP",
      "programUsername" => "unresolved-vdp",
      "programType" => "vdp",
      "isPrivate" => false,
      "isManaged" => false,
      "isVisible" => true,
      "isAcceptingBugs" => false,
      "campaignActive" => false,
      "labels" => %w[upcoming self-managed],
      "createdAt" => "2024-01-01T00:00:00.000Z",
      "minBounty" => 0,
      "maxBounty" => 0,
      "avgBounty" => 0,
      "bountyVals" => { "low" => "0", "medium" => "0", "high" => "0", "critical" => "0" },
      "scopeGroups" => []
    }
    bb_private_item = bb_list_item.merge("_id" => "priv1", "programUsername" => "priv-prog", "isPrivate" => true)

    list_payload = [bb_list_item, bb_unresolved_item, bb_private_item].map(&:to_json).join(",")
    bb_list_html = %(<script>self.__next_f.push([1,#{list_payload.to_json}])</script>)

    bb_detail_1 = {
      "data" => {
        "pid" => "6233757ccab0b23f48677544",
        "programName" => "Demo Bounty",
        "programUsername" => "demo-bounty",
        "programWebsite" => "https://demo.example.in",
        "programType" => "bugbounty",
        "programPolicy" => "Prose policy that must never be emitted",
        "publicCurrency" => "USD",
        "isManaged" => true,
        "isAcceptingBugs" => true,
        "isAcceptingDrafts" => true,
        "isBlacklisted" => false,
        "nonTarget" => false,
        "requireWhitelist" => ["asset-in"],
        # Object form is defensive only; live activeCampaigns was always [].
        "activeCampaigns" => [{ "_id" => "camp-1" }],
        "vaultEnabled" => ["asset-in"],
        "vpnEnabled" => [],
        "programProfileImage" => "https://cdn.example.in/logo.png",
        "bountyVals" => { "low" => "0", "medium" => "100", "high" => "250", "critical" => "500" },
        "programAdditionalData" => [
          { "key" => "allowCollab", "value" => ["false"] },
          { "key" => "assetEnvironments", "value" => ["AWS"] }
        ],
        "scopeGroups" => [
          {
            "_id" => "sg-1",
            "groupName" => "In Scope Targets",
            "isInScope" => true,
            "groupLabels" => ["Production"],
            "rewards" => ["bounty"],
            "display" => "range",
            "bountyVals" => { "low" => "0", "medium" => "100", "high" => "250", "critical" => "500" },
            "bountyRange" => {
              "low" => { "lower" => 0, "upper" => 0 },
              "medium" => { "lower" => 100, "upper" => 200 },
              "high" => { "lower" => 250, "upper" => 400 },
              "critical" => { "lower" => 400, "upper" => 500 }
            },
            "assets" => %w[asset-in asset-missing]
          },
          {
            "_id" => "sg-2",
            "groupName" => "Out Of Scope Targets",
            "isInScope" => false,
            "groupLabels" => [],
            "rewards" => [],
            "display" => "value",
            "assets" => ["asset-out"]
          }
        ]
      }
    }
    bb_detail_2 = {
      "data" => {
        "pid" => "6233757ccab0b23f48677599",
        "programName" => "Unresolved VDP",
        "programUsername" => "unresolved-vdp",
        "programWebsite" => "",
        "programType" => "vdp",
        "publicCurrency" => "USD",
        "isManaged" => false,
        "isAcceptingBugs" => false,
        "isAcceptingDrafts" => true,
        "isBlacklisted" => false,
        "nonTarget" => true,
        "bountyVals" => { "low" => "0", "medium" => "0", "high" => "0", "critical" => "0" },
        "programAdditionalData" => [],
        "scopeGroups" => [
          {
            "_id" => "sg-unres",
            "groupName" => "Targets",
            "isInScope" => true,
            "groupLabels" => [],
            "rewards" => [],
            "display" => nil,
            "assets" => %w[gone-1 gone-2]
          }
        ]
      }
    }

    bb_pages = {
      "https://bugbase.ai/programs" => [bb_list_html, 200],
      "https://bugbase.ai/programs/demo-bounty" => [%(<script>self.__next_f.push([1,#{bb_detail_1.to_json.to_json}])</script>), 200],
      "https://bugbase.ai/programs/unresolved-vdp" => [%(<script>self.__next_f.push([1,#{bb_detail_2.to_json.to_json}])</script>), 200],
      "https://bugbase.ai/api/hacktivity/get-program-assets/demo-bounty?current_page=1&limit=100&search_term=" => [
        {
          "assets" => [
            {
              "_id" => "asset-in", "url" => "https://app.demo.example.in", "assetType" => "web",
              "assetName" => "Demo App", "labels" => ["Production"], "status" => "active",
              "updatedAt" => "2025-01-02T04:21:27.280Z", "resolvedBugsCount" => 2,
              "resolvedBugsPercentage" => 66.67, "totalSubmissions" => 3,
              "whitelistRequirements" => %w[email phone],
              "customWhitelistDescription" => "TestFlight ID"
            },
            { "_id" => "asset-out", "url" => "https://admin.demo.example.in", "assetType" => "api" }
          ],
          "info" => { "next_page" => -1, "total_items" => 2, "total_pages" => 1 }
        }.to_json,
        200
      ],
      "https://bugbase.ai/api/hacktivity/get-program-assets/unresolved-vdp?current_page=1&limit=100&search_term=" => [
        { "assets" => [], "info" => { "next_page" => -1, "total_items" => 0, "total_pages" => 0 } }.to_json,
        200
      ]
    }

    bb = VdpAtlasScraper::Platforms::Bugbase.new
    bb.define_singleton_method(:fetch) { |url, **_kw| bb_pages.fetch(url) }
    bb_progs = bb.scrape
    assert_equal 2, bb_progs.length
    assert_equal [], bb.failed_ids

    bb_p1 = bb_progs.find { |p| p["id"] == "bugbase-demo-bounty" }
    bb_p2 = bb_progs.find { |p| p["id"] == "bugbase-unresolved-vdp" }
    assert_equal "IN", bb_p1["country_code"]
    assert_equal "domain", bb_p1["country_basis"]
    assert_equal true, bb_p1["offers_bounties"]
    assert_equal 100, bb_p1["reward_min"]
    assert_equal 500, bb_p1["reward_max"]
    assert_equal "USD", bb_p1["reward_currency"]
    assert_equal 1, bb_p1["scope_in_count"]
    assert_equal 1, bb_p1["scope_out_count"]
    assert_equal "open", bb_p1["submission_state"]
    assert_equal "2022-03-17T17:53:00Z", bb_p1.dig("platform_data", "created_at")
    assert_equal({ "allowCollab" => ["false"], "assetEnvironments" => ["AWS"] }, bb_p1.dig("platform_data", "additional_data"))
    assert_equal 2, bb_p1.dig("platform_data", "scope_groups", 0, "asset_count")
    refute bb_p1["platform_data"].key?("program_policy")
    assert_equal ["asset-in"], bb_p1.dig("platform_data", "require_whitelist")
    assert_equal ["camp-1"], bb_p1.dig("platform_data", "active_campaigns")
    assert_equal ["asset-in"], bb_p1.dig("platform_data", "vault_enabled")
    assert_equal [], bb_p1.dig("platform_data", "vpn_enabled")
    assert_equal "https://cdn.example.in/logo.png", bb_p1.dig("platform_data", "logo_url")
    assert_equal(
      [{
        "target" => "https://app.demo.example.in", "type" => "web", "scope_group_id" => "sg-1",
        "asset_name" => "Demo App", "labels" => ["Production"], "status" => "active",
        "updated_at" => "2025-01-02T04:21:27Z", "resolved_bugs_count" => 2,
        "resolved_bugs_percentage" => 66.67, "total_submissions" => 3,
        "whitelist_requirements" => %w[email phone],
        "custom_whitelist_description" => "TestFlight ID"
      }],
      bb.scopes_by_id["bugbase-demo-bounty"]["in_scope"]
    )
    assert_equal(
      [{
        "target" => "https://admin.demo.example.in", "type" => "api", "scope_group_id" => "sg-2",
        "asset_name" => nil, "labels" => [], "status" => nil, "updated_at" => nil,
        "resolved_bugs_count" => nil, "resolved_bugs_percentage" => nil,
        "total_submissions" => nil, "whitelist_requirements" => nil,
        "custom_whitelist_description" => nil
      }],
      bb.scopes_by_id["bugbase-demo-bounty"]["out_of_scope"]
    )
    # Detail payload without the new keys: empty id lists, null logo
    assert_equal [], bb_p2.dig("platform_data", "require_whitelist")
    assert_equal [], bb_p2.dig("platform_data", "active_campaigns")
    assert_equal [], bb_p2.dig("platform_data", "vault_enabled")
    assert_equal [], bb_p2.dig("platform_data", "vpn_enabled")
    assert_nil bb_p2.dig("platform_data", "logo_url")

    assert_equal "paused", bb_p2["submission_state"]
    assert_nil bb_p2["scope_in_count"]
    assert_nil bb_p2["scope_out_count"]
    refute bb.scopes_by_id.key?("bugbase-unresolved-vdp")

    # --- SignalFisher (bugbountych) ---
    sf_pages = {
      "https://api-hacker.signalfisher.com/public/engagements/list?page=1" => [
        {
          "engagements" => [
            {
              "id" => "11111111-1111-1111-1111-111111111111",
              "title" => "Demo VDP",
              "state" => 1,
              "type" => 10,
              "startDateTime" => "2025-03-07T07:53:00+00:00",
              "endDateTime" => nil,
              "organization" => { "name" => "Demo Org" },
              "scopesCount" => 0
            },
            {
              "id" => "99999999-9999-9999-9999-999999999999",
              "title" => "Ended VDP",
              "state" => 1,
              "type" => 10,
              "startDateTime" => "2020-01-01T00:00:00+00:00",
              "endDateTime" => "2021-01-01T00:00:00+00:00",
              "organization" => { "name" => "Old Org" },
              "scopesCount" => 0
            }
          ]
        }.to_json,
        200
      ],
      "https://api-hacker.signalfisher.com/public/engagements/list?page=2" => [
        { "engagements" => [] }.to_json,
        200
      ],
      "https://api-hacker.signalfisher.com/public/engagements/public/list" => [
        {
          "engagements" => [
            {
              "id" => "22222222-2222-2222-2222-222222222222",
              "title" => "Demo Bug Bounty",
              "description" => "{\"ops\":[]}",
              "state" => 1,
              "type" => 0,
              "startDateTime" => "2025-12-08T06:01:00+00:00",
              "endDateTime" => nil,
              "organization" => { "name" => "Swiss Org" }
            },
            {
              "id" => "11111111-1111-1111-1111-111111111111",
              "title" => "Duplicate VDP",
              "state" => 1,
              "type" => 10,
              "startDateTime" => "2025-03-07T07:53:00+00:00",
              "endDateTime" => nil,
              "organization" => { "name" => "Demo Org" }
            }
          ]
        }.to_json,
        200
      ]
    }

    sf = VdpAtlasScraper::Platforms::SignalFisher.new
    sf.define_singleton_method(:fetch) { |url| sf_pages.fetch(url) }
    sf_progs = sf.scrape
    assert_equal 2, sf_progs.length
    assert_equal false, sf.enrichment_skipped
    assert_equal({}, sf.scopes_by_id)

    sf_vdp = sf_progs.find { |p| p["id"] == "bbch-11111111-1111-1111-1111-111111111111" }
    sf_bb = sf_progs.find { |p| p["id"] == "bbch-22222222-2222-2222-2222-222222222222" }
    assert_equal false, sf_vdp["offers_bounties"]
    assert_nil sf_vdp["scope_in_count"]
    assert_nil sf_vdp["scope_out_count"]
    assert_equal 0, sf_vdp.dig("platform_data", "scopes_count")
    assert_equal "2025-03-07T07:53:00Z", sf_vdp.dig("platform_data", "start_date_time")
    assert_equal true, sf_vdp["managed"]
    assert_equal true, sf_bb["managed"]
    assert_equal true, sf_bb["offers_bounties"]
    assert_equal "Swiss Org", sf_bb.dig("platform_data", "organization_name")
    assert_nil sf_bb.dig("platform_data", "scopes_count")

    # Verify updated Firecrawl fallback markdown parser handles live format (no Details line)
    sample_md = <<~MD
      # Public Programs

      ## Bug Bounty Programs

      VOTING E-Collecting

      Active

      VOTING E-Collecting

      Active

      Organization

      Abraxas

      Launch date

      08-12-2025

      End date

      Open ended

      E-Login

      Active

      E-Login

      Active

      Organization

      Kanton St.Gallen

      Launch date

      08-12-2025

      End date

      31-12-2027

      ## Vulnerability Disclosure Programs

      Ignored VDP

      Active
    MD
    parsed_cards = sf.parse_firecrawl_bug_bounty_cards(sample_md)
    assert_equal 2, parsed_cards.length
    assert_equal "VOTING E-Collecting", parsed_cards[0]["name"]
    assert_equal "Abraxas", parsed_cards[0].dig("platform_data", "organization_name")
    assert_equal "2025-12-08T00:00:00Z", parsed_cards[0].dig("platform_data", "start_date_time")
    assert_nil parsed_cards[0].dig("platform_data", "end_date_time")
    assert_equal "2027-12-31T00:00:00Z", parsed_cards[1].dig("platform_data", "end_date_time")
    assert_equal [true, true], parsed_cards.map { |c| c["managed"] }

    # Cross-repo validation against vdp-atlas validate_platforms.py
    atlas_dir = ENV["ATLAS_REPO_DIR"] || File.expand_path("../../vdp-atlas", __dir__)
    validator = File.join(atlas_dir, "scripts", "validate_platforms.py")
    if File.file?(validator)
      Dir.mktmpdir do |tmp|
        plat_dir = File.join(tmp, "platforms")
        scopes_dir = File.join(plat_dir, "scopes")
        FileUtils.mkdir_p(scopes_dir)
        countries = File.join(atlas_dir, "data", "countries.json")
        FileUtils.cp(countries, File.join(tmp, "countries.json")) if File.file?(countries)
        synced_at = "2026-12-29"
        {
          "bugbase" => [bb_progs, bb.scopes_by_id],
          "bugbountych" => [sf_progs, sf.scopes_by_id]
        }.each do |plat, (progs, sby)|
          File.write(
            File.join(plat_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 2, "platform" => plat, "synced_at" => synced_at, "programs" => progs }) + "\n"
          )
          clean_scopes = {}
          progs.each do |pr|
            pid = pr["id"]
            next if pr["scope_in_count"].nil? && pr["scope_out_count"].nil?

            clean_scopes[pid] = VdpAtlasScraper::Model.clean_scope_entry(sby.fetch(pid))
          end
          File.write(
            File.join(scopes_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 2, "platform" => plat, "synced_at" => synced_at, "scopes" => clean_scopes }) + "\n"
          )
        end
        ok = system("python3", validator, tmp)
        assert ok, "vdp-atlas validate_platforms.py failed on bugbase/bugbountych adapter fixtures"
      end
    end
  end

  def test_final_batch_emit_structured_data_and_validate_cross_repo
    # --- GoBugFree ---
    gbf = VdpAtlasScraper::Platforms::GoBugFree.new
    gbf_list = <<~HTML
      <a href="https://app.gobugfree.com/public/engagements/acme/main">Acme</a>
      <a href="https://app.gobugfree.com/public/engagements/acme/paused">Paused</a>
      <a href="https://app.gobugfree.com/public/engagements/acme/closed">Closed</a>
    HTML
    gbf_main = <<~HTML
      <html><head><title>Acme Switzerland | Acme | GObugfree.com</title></head>
      <body data-public-engagement="acme/main">
        <span class="gbf-badge gbf-badge-customer">Active</span>
        <div class="gbf-program-hero-tags">
          <span class="gbf-program-hero-tag">Acme AG</span>
          <span class="gbf-program-hero-tag">Bug Bounty</span>
          <span class="gbf-program-hero-tag">Public</span>
          <span class="gbf-program-hero-tag" data-level-tag="identity">Requires: ID verification</span>
        </div>
        <div class="gbf-program-hero-stats">
          <div><div class="gbf-program-hero-stat-value">1</div><div class="gbf-program-hero-stat-label">Assets in Scope</div></div>
          <div><div class="gbf-program-hero-stat-value">CHF 3,000</div><div class="gbf-program-hero-stat-label">Max Bounty</div></div>
        </div>
        <section data-program-scope>
          <div data-program-scope-notes><div class="gbf-prose"><p><strong>Not in scope</strong></p><ul><li>Third-party vendors such as Gmail</li></ul></div></div>
          <div>
            <h3>In Scope</h3>
            <div data-scope-asset="https://portal.acme.ch">
              <span class="gbf-tag">Web</span>
              <div data-scope-asset-description><div class="gbf-prose"><p>Customer portal</p></div></div>
            </div>
          </div>
        </section>
        <div data-bounty-table="CHF"><table><tbody>
          <tr><td>Critical</td><td>9.0 - 10.0</td><td>CHF 2,000 - 3,000</td></tr>
          <tr><td>Low</td><td>0.1 - 3.9</td><td>CHF 100 - 500</td></tr>
        </tbody></table></div>
        <section><h2>Legal Safe Harbor</h2><p>Good faith research is authorized.</p></section>
      </body></html>
    HTML
    gbf_paused = gbf_main.sub("acme/main", "acme/paused").sub("Active", "Paused")
    gbf_closed = gbf_main.sub("acme/main", "acme/closed").sub("Active", "Closed")
    gbf_pages = {
      "https://gobugfree.com/programs" => [gbf_list, 200],
      "https://app.gobugfree.com/public/engagements/acme/main" => [gbf_main, 200],
      "https://app.gobugfree.com/public/engagements/acme/paused" => [gbf_paused, 200],
      "https://app.gobugfree.com/public/engagements/acme/closed" => [gbf_closed, 200]
    }
    gbf.define_singleton_method(:fetch) { |url| gbf_pages.fetch(url) }
    gbf_progs = gbf.scrape
    assert_equal 2, gbf_progs.length
    gm = gbf_progs.find { |p| p["id"] == "gbf-acme-main" }
    assert_equal "open", gm["submission_state"]
    assert_equal "unknown", gm["safe_harbor"]
    assert_equal 100, gm["reward_min"]
    assert_equal 3000, gm["reward_max"]
    assert_equal "CHF", gm["reward_currency"]
    assert_equal 1, gm["scope_in_count"]
    assert_equal 1, gm["scope_out_count"]
    assert_equal "Bug Bounty", gm.dig("platform_data", "program_type")
    assert_equal "identity", gm.dig("platform_data", "verification_level")
    assert_equal "Third-party vendors such as Gmail", gbf.scopes_by_id["gbf-acme-main"]["out_of_scope"][0]["target"]
    assert_equal "Customer portal", gbf.scopes_by_id["gbf-acme-main"]["in_scope"][0]["description"]
    assert_equal "paused", gbf_progs.find { |p| p["id"] == "gbf-acme-paused" }["submission_state"]

    # Legacy fallback retains non-HTTP out-of-scope entries
    legacy_out, = gbf.send(:parse_scope, "ThirdParty - External SaaS vendor\nWeb - https://excluded.acme.ch", false)
    assert_equal ["ThirdParty", "https://excluded.acme.ch"], legacy_out.map { |a| a["target"] }

    # --- Bugbop ---
    bb = VdpAtlasScraper::Platforms::Bugbop.new
    bb_list = <<~HTML
      <ol>
        <li class="relative card"><h2><a href="/programs/11111111-1111-4111-8111-111111111111"><span></span>Alpha Corp</a></h2><a rel="noopener noreferrer" href="https://alpha.example">https://alpha.example</a></li>
        <li class="relative card"><h2><a href="/programs/22222222-2222-4222-8222-222222222222"><span></span>Paused Bounty</a></h2><a rel="noopener noreferrer" href="https://paused.example">https://paused.example</a></li>
      </ol>
    HTML
    bb_d1 = <<~HTML
      <html><head><title>Alpha Corp</title></head><body>
      <p class="text-xl font-bold text-gray-900">Alpha Corp</p>
      <a class="relative truncate hover:underline" href="https://alpha.example">https://alpha.example</a>
      <a href="/programs/11111111-1111-4111-8111-111111111111/reports/new">Report Bug</a>
      <div><span>Access</span><span><span>Public</span></span></div>
      <div><span>Bounty</span><span>$50 - $1200</span></div>
      <div><span>Bounties Paid</span><span>6 (avg: $82)</span></div>
      <div class="lexxy-content"><h3>In-Scope Assets</h3><ul><li>https://app.alpha.example</li></ul><h3>Out-of-Scope Assets</h3><ul><li>Third-party vendors</li></ul></div>
      </body></html>
    HTML
    bb_d2 = <<~HTML
      <html><head><title>Paused Bounty</title></head><body>
      <p class="text-xl font-bold text-gray-900">Paused Bounty</p>
      <a class="relative truncate hover:underline" href="https://paused.example">https://paused.example</a>
      <a href="/users/sign_in">Request Access</a>
      <div><span>Access</span><span><span>Restricted</span></span></div>
      <div><span>Bounty</span><span>Paused</span></div>
      <div><span>Bounties Paid</span><span>None</span></div>
      <div class="lexxy-content"><h3>In-Scope Assets</h3><ul><li>https://app.paused.example</li></ul></div>
      </body></html>
    HTML
    bb_pages = {
      "https://bugbop.com/public-programs" => [bb_list, 200],
      "https://bugbop.com/programs/11111111-1111-4111-8111-111111111111" => [bb_d1, 200],
      "https://bugbop.com/programs/22222222-2222-4222-8222-222222222222" => [bb_d2, 200]
    }
    bb.define_singleton_method(:fetch) { |url| bb_pages.fetch(url) }
    bb_progs = bb.scrape
    assert_equal 2, bb_progs.length
    bp1 = bb_progs.find { |p| p["id"] == "bugbop-11111111-1111-4111-8111-111111111111" }
    assert_equal "$50 - $1200", bp1.dig("platform_data", "bounty_label")
    assert_equal "cash", bp1.dig("platform_data", "bounty_status")
    assert_equal 6, bp1.dig("platform_data", "bounties_paid_count")
    assert_equal 82, bp1.dig("platform_data", "bounties_paid_avg")
    assert_equal "USD", bp1.dig("platform_data", "bounties_paid_currency")
    bp2 = bb_progs.find { |p| p["id"] == "bugbop-22222222-2222-4222-8222-222222222222" }
    assert_equal "Paused", bp2.dig("platform_data", "bounty_label")
    assert_equal "paused", bp2.dig("platform_data", "bounty_status")
    assert_equal "Restricted", bp2.dig("platform_data", "access_label")
    assert_equal "None", bp2.dig("platform_data", "bounties_paid_label")
    assert_nil bp2.dig("platform_data", "bounties_paid_count")
    assert_equal [], bb.scopes_by_id["bugbop-22222222-2222-4222-8222-222222222222"]["out_of_scope"]

    # --- WhiteHub ---
    wh = VdpAtlasScraper::Platforms::WhiteHub.new
    wh_list = <<~HTML
      <html><head><script type="application/ld+json">
      {"@context":"https://schema.org","@graph":[{"@type":"ItemList","itemListElement":[
        {"@type":"ListItem","position":2,"url":"https://whitehub.net/en/programs/locker","name":"Locker Password Manager"}
      ]}]}
      </script></head><body><a href="/en/programs/locker">Locker</a></body></html>
    HTML
    wh_detail = <<~HTML
      <html><head><title>Locker Password Manager | WhiteHub</title>
      <script type="application/ld+json">
      {"@context":"https://schema.org","@graph":[{"@type":"WebPage","inLanguage":"en","primaryImageOfPage":{"url":"https://s.cystack.net/org/x/logo.png"}}]}
      </script></head><body>
      <div class="program-company">CyStack</div>
      <div class="program-badges-row"><span class="badge-pill"><span class="badge-label">Public</span></span><span class="badge-pill badge-brand"><span>Managed by WhiteHub</span></span></div>
      <div class="stat-line"><span class="stat-label">Reward range</span><span class="stat-val">Points - 100 USD</span></div>
      <div class="stat-line"><span class="stat-label">Accepted reports</span><span class="stat-val">116</span></div>
      <div class="stat-line"><span class="stat-label">Rewarded reports</span><span class="stat-val">23</span></div>
      </body></html>
    HTML
    wh_targets = <<~HTML
      <table class="targets-table"><tbody>
        <tr><td>*.locker.io</td><td>Website</td><td>In scope</td></tr>
        <tr><td><a href="https://play.google.com/store/apps/details?id=com.cystack.locker">Android App</a></td><td>Android</td><td>In scope</td></tr>
      </tbody></table>
    HTML
    wh_bounty = <<~HTML
      <table class="bounty-table"><tbody>
        <tr><td><span class="severity-badge">Critical</span></td><td><strong class="point-num">4</strong><div class="reward-money-item"><strong class="money-num">50</strong>-<strong class="money-num">100</strong><span class="currency-label">USD</span></div></td></tr>
        <tr><td><span class="severity-badge">High</span></td><td><strong class="point-num">3</strong><div class="reward-money-item"><strong class="money-num">25</strong><span class="currency-label">USD</span></div></td></tr>
      </tbody></table>
    HTML
    wh_pages = {
      "https://whitehub.net/programs" => ["", 200],
      "https://whitehub.net/en/programs" => [wh_list, 200],
      "https://whitehub.net/en/programs/locker" => [wh_detail, 200],
      "https://whitehub.net/en/programs/locker/targets" => [wh_targets, 200],
      "https://whitehub.net/en/programs/locker/bounty" => [wh_bounty, 200]
    }
    wh.define_singleton_method(:fetch) { |url| wh_pages.fetch(url) }
    wh_progs = wh.scrape
    assert_equal 1, wh_progs.length
    wp = wh_progs[0]
    assert_equal 25, wp["reward_min"]
    assert_equal 100, wp["reward_max"]
    assert_equal "USD", wp["reward_currency"]
    assert_equal true, wp["managed"]
    assert_equal "CyStack", wp.dig("platform_data", "company_name")
    assert_equal 2, wp.dig("platform_data", "listing_position")
    assert_equal 116, wp.dig("platform_data", "accepted_reports")
    assert_equal 23, wp.dig("platform_data", "rewarded_reports")
    assert_equal 2, wp["scope_in_count"]
    assert_equal "Android App", wh.scopes_by_id["wh-locker"]["in_scope"][1]["name"]
    assert_equal "android", wh.scopes_by_id["wh-locker"]["in_scope"][1]["type"]
    assert_equal "https://play.google.com/store/apps/details?id=com.cystack.locker", wh.scopes_by_id["wh-locker"]["in_scope"][1]["target"]

    # --- RedStorm ---
    rs = VdpAtlasScraper::Platforms::RedStorm.new
    rs_list = <<~MD
      # Public Program
      [![](https://www.redstorm.io/customer/program/rswebapppltf/logo/v2)\\
      **Bug Bounty RedStorm Web Application**\\
      Rp0 - Rp2.000.000\\
      Managed by RedStorm](https://www.redstorm.io/program/rswebapppltf)
    MD
    rs_detail = <<~MD
      #### Bug Bounty RedStorm Web Application
      RedStorm Information Security
      Rp0 ~ Rp2.000.000Total reward
      # SCOPE
      Web: [https://www.redstorm.io](https://www.redstorm.io/).
      # RULE OF THE GAME
      - P1 - Critical
      - P2 - High
      - P1 - 100
      - P2 - 50
      - P1 - IDR 2,000,000 (+Points +T-Shirt)
      - P2 - IDR 1,000,000 (+Points +T-Shirt)
    MD
    rs_mds = {
      "https://www.redstorm.io/program" => rs_list,
      "https://www.redstorm.io/program/rswebapppltf" => rs_detail
    }
    rs.define_singleton_method(:fetch_markdown) { |url| rs_mds.fetch(url) }
    rs_progs = rs.scrape
    assert_equal 1, rs_progs.length
    rp = rs_progs[0]
    assert_equal 0, rp["reward_min"]
    assert_equal 2_000_000, rp["reward_max"]
    assert_equal "IDR", rp["reward_currency"]
    assert_equal "RedStorm Information Security", rp.dig("platform_data", "company_name")
    assert_equal "Managed by RedStorm", rp.dig("platform_data", "managed_by")
    assert_equal 2, rp.dig("platform_data", "reward_tiers").length

    # Verify RedStorm fails clearly without FIRECRAWL_API_KEY
    prev_key = ENV["FIRECRAWL_API_KEY"]
    ENV["FIRECRAWL_API_KEY"] = ""
    begin
      rs_nokey = VdpAtlasScraper::Platforms::RedStorm.new
      fake_http = Object.new
      fake_http.define_singleton_method(:get) { |_u| Struct.new(:status, :body).new(403, "blocked") }
      rs_nokey.instance_variable_set(:@http, fake_http)
      err = assert_raises(RuntimeError) { rs_nokey.send(:fetch_markdown, "https://www.redstorm.io/program") }
      assert_includes err.message, "FIRECRAWL_API_KEY"
    ensure
      ENV["FIRECRAWL_API_KEY"] = prev_key
    end

    # --- Secuna ---
    sec = VdpAtlasScraper::Platforms::Secuna.new
    sec_list = <<~MD
      [Active\\
      Secuna Sandbox![](https://platform.secuna.io/static/media/SecunaResponseChip.svg)\\
      Public Program\\
      Launched on Jul 27, 2026 9:06 AM\\
      Open to All\\
      Assets: CustomCMSAPI](https://platform.secuna.io/programs/e66b8aca-e96f-410a-85c6-47378d2b4a69)

      [Active\\
      Coins.ph Bug Bounty![](https://platform.secuna.io/static/media/SecunaHuntChip.svg)\\
      Public Program\\
      Launched on Aug 14, 2025 12:00 AM\\
      Bounty Range: $10 - $5000\\
      Open to All\\
      Assets: AndroidiOSCustom](https://platform.secuna.io/programs/2e0268bb-33c6-4fca-968c-06eec165e372)

      [Ended\\
      BBP#d2b4d4f2![](https://platform.secuna.io/static/media/SecunaHuntChip.svg)\\
      Protected Program\\
      Launched on Invalid Date NaN, NaN 12:NaN AM\\
      Bounty Range: $NaN - $NaN\\
      Eligibility Rules Apply\\
      Assets:](https://platform.secuna.io/programs/d2b4d4f2-65a0-4b7b-8dff-804bbe7ea66e)
    MD
    sec_detail = <<~MD
      Coins.ph Bug BountySecuna Hunt
      4
      Total Reports Resolved
      334
      Hunters Joined
      29
      Hunters Participating
      Open to AllAndroidiOSCustom Web App
      | Technical Severity | Reward |
      | --- | --- |
      | Low (0.1 - 3.9) | $10.00 |
      | Critical (9.0 - 10.0) | $5000.00 |
      Safe Harbor
      Prose section only.
      Last updated on
    MD
    cards = sec.send(:parse_cards, sec_list)
    assert_equal 3, cards.length
    assert_nil cards[2][:launched_at]
    assert_nil cards[2][:bounty_range_label]
    sec_prog = sec.send(:map_program, cards[1], "https://platform.secuna.io/programs/#{cards[1][:uuid]}", sec_detail)
    assert_equal "open", sec_prog["submission_state"]
    assert_equal "unknown", sec_prog["safe_harbor"]
    assert_nil sec_prog["scope_in_count"]
    assert_nil sec_prog["scope_out_count"]
    assert_equal "2025-08-14", sec_prog.dig("platform_data", "launched_at")
    assert_equal "Secuna Hunt", sec_prog.dig("platform_data", "program_type_badge")
    assert_equal 4, sec_prog.dig("platform_data", "total_reports_resolved")
    assert_equal 334, sec_prog.dig("platform_data", "hunters_joined")
    assert_equal 29, sec_prog.dig("platform_data", "hunters_participating")
    assert_equal 2, sec_prog.dig("platform_data", "reward_tiers").length
    assert_equal ["Custom Web App", "Android", "iOS"], sec_prog.dig("platform_data", "asset_types")

    # Cross-repo validation against vdp-atlas validate_platforms.py
    atlas_dir = ENV["ATLAS_REPO_DIR"] || File.expand_path("../../vdp-atlas", __dir__)
    validator = File.join(atlas_dir, "scripts", "validate_platforms.py")
    if File.file?(validator)
      Dir.mktmpdir do |tmp|
        plat_dir = File.join(tmp, "platforms")
        scopes_dir = File.join(plat_dir, "scopes")
        FileUtils.mkdir_p(scopes_dir)
        countries = File.join(atlas_dir, "data", "countries.json")
        FileUtils.cp(countries, File.join(tmp, "countries.json")) if File.file?(countries)
        synced_at = "2026-12-29"
        {
          "gobugfree" => [gbf_progs, gbf.scopes_by_id],
          "bugbop" => [bb_progs, bb.scopes_by_id],
          "whitehub" => [wh_progs, wh.scopes_by_id],
          "redstorm" => [rs_progs, rs.scopes_by_id],
          "secuna" => [[sec_prog], sec.scopes_by_id]
        }.each do |plat, (progs, sby)|
          File.write(
            File.join(plat_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 2, "platform" => plat, "synced_at" => synced_at, "programs" => progs }) + "\n"
          )
          clean_scopes = {}
          progs.each do |pr|
            pid = pr["id"]
            next if pr["scope_in_count"].nil? && pr["scope_out_count"].nil?

            clean_scopes[pid] = VdpAtlasScraper::Model.clean_scope_entry(sby.fetch(pid))
          end
          File.write(
            File.join(scopes_dir, "#{plat}.json"),
            JSON.pretty_generate({ "schema_version" => 2, "platform" => plat, "synced_at" => synced_at, "scopes" => clean_scopes }) + "\n"
          )
        end
        ok = system("python3", validator, tmp)
        assert ok, "vdp-atlas validate_platforms.py failed on final batch adapter fixtures"
      end
    end
  end
end
