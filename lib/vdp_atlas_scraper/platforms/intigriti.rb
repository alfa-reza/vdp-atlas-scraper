# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Intigriti: prefers the official Researcher REST API when
    # INTIGRITI_PAT is set, and falls back to the legacy public scrape
    # (Algolia programs_prod index + public program scope endpoint) when
    # the token is absent or the API fails.
    class Intigriti
      class ApiAuthError < StandardError; end

      def self.platform_name
        "intigriti"
      end

      def self.schema_version
        3
      end

      ALGOLIA_URL = "https://aazuksyar4-dsn.algolia.net/1/indexes/*/queries"
      ALGOLIA_API_KEY = "70d8a3400477311f27ce002ec953aeb0"
      ALGOLIA_APP_ID = "AAZUKSYAR4"

      RESEARCHER_API_BASE = "https://api.intigriti.com/external/researcher"
      RESEARCHER_PROGRAMS_URL = "#{RESEARCHER_API_BASE}/v1/programs"
      RESEARCHER_PROGRAMS_PAGE_SIZE = 500

      STATUS_NAMES = ["_", "wizard", "draft", "open", "suspended", "closing", "closed", "archived"].freeze
      CONFIDENTIALITY_NAMES = ["_", "inviteonly", "application", "registered", "public"].freeze
      TYPE_NAMES = ["_", "url", "android", "ios", "iprange", "device", "other", "wildcard"].freeze
      TIER_NAMES = ["", "No Bounty", "Tier 3", "Tier 2", "Tier 1", "Out of scope", "Tier 4", "Tier 5"].freeze

      attr_reader :failed_ids, :scopes_by_id

      def initialize(http: VdpAtlasScraper::HttpClient.new)
        @http = http
      end

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @legacy_excluded_program_ids = nil
        @legacy_algolia_metadata = {}
        @warned_tier_ids = {}
        token = ENV["INTIGRITI_PAT"].to_s.strip
        return scrape_legacy(limit: limit) if token.empty?

        begin
          scrape_via_api(token, limit: limit)
        rescue StandardError => e
          warn "intigriti: REST API failed (#{e.class}: #{e.message}); falling back to legacy"
          @failed_ids = []
          @scopes_by_id = {}
          scrape_legacy(limit: limit)
        end
      end

      private

      def scrape_via_api(token, limit: 0)
        headers = api_headers(token)
        records = begin
          fetch_api_programs(headers)
        rescue ApiAuthError => e
          warn "intigriti: REST API Bearer auth failed (#{e.message}); retrying with Basic auth"
          basic_headers = api_basic_headers(token)
          result = fetch_api_programs(basic_headers)
          headers = basic_headers
          result
        end
        programs = []
        seen_ids = {}
        excluded = legacy_excluded_program_ids

        records.each do |h|
          next unless api_program_eligible?(h)
          next if excluded[h["id"].to_s]

          company_handle = api_company_handle(h)
          handle = h["handle"].to_s.strip
          if company_handle.empty? || handle.empty?
            missing_id = handle.empty? ? "ig-#{h['id']}" : "ig-#{handle}"
            @failed_ids << Model.slugify(missing_id)
            warn "intigriti: skipping API program with missing handle/company: #{h['id']}"
            next
          end

          pid = Model.slugify("ig-#{company_handle.downcase}-#{handle.downcase}")
          next if seen_ids[pid]

          prog = begin
            build_api_program(h, company_handle, headers)
          rescue ApiAuthError
            raise
          rescue StandardError => e
            warn "intigriti: REST API program #{handle} failed (#{e.class}: #{e.message}); falling back to legacy for this program"
            legacy_fallback_for_api_program(h, company_handle)
          end

          if prog.nil?
            @failed_ids << pid
            next
          end

          seen_ids[pid] = true
          programs << prog
          break if limit.positive? && programs.length >= limit
        end

        raise "intigriti: REST API returned no programs" if programs.empty?

        programs
      end

      def scrape_legacy(limit: 0)
        @failed_ids ||= []
        hits = fetch_algolia_programs(@http)

        programs = []
        hits.each do |h|
          status_name = status_name_of(h["status"])
          conf_name = conf_name_of(h["confidentialityLevel"])
          # Keep only confidentiality public, status open, tacRequired
          # false, and twoFactorRequired false.
          next unless conf_name == "public" && status_name == "open" &&
                      !h["tacRequired"] && !h["twoFactorRequired"]

          prog = begin
            build_program(@http, h)
          rescue StandardError => e
            # One bad program should not break the whole batch; skip it,
            # record its id so sync preserves any prior record, and warn.
            @failed_ids << Model.slugify("ig-#{h['companyHandle'].to_s.downcase}-#{h['handle'].to_s.downcase}")
            warn "intigriti: skipping #{h["handle"]}: #{e.class}: #{e.message}"
            next
          end
          programs << prog
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      def api_headers(token)
        {
          "Authorization" => "Bearer #{token}",
          "Accept" => "application/json"
        }
      end

      def api_basic_headers(token)
        {
          "Authorization" => "Basic #{["#{token}:#{token}"].pack('m0')}",
          "Accept" => "application/json"
        }
      end

      def fetch_api_programs(headers)
        all_records = []
        offset = 0
        expected_total = nil

        loop do
          url = "#{RESEARCHER_PROGRAMS_URL}?limit=#{RESEARCHER_PROGRAMS_PAGE_SIZE}&offset=#{offset}"
          resp = @http.get(url, headers: headers)
          raise ApiAuthError, "intigriti: researcher API list: status #{resp.status}" if resp.status == 401
          raise "intigriti: researcher API list: status #{resp.status}" unless resp.status == 200

          payload = begin
            JSON.parse(resp.body)
          rescue JSON::ParserError => e
            raise "intigriti: researcher API list invalid JSON: #{e.message}"
          end
          raise "intigriti: researcher API list invalid payload" unless payload.is_a?(Hash) && payload["records"].is_a?(Array)

          records = payload["records"]
          max_count = payload["maxCount"].to_s.to_i
          expected_total = max_count if expected_total.nil? && max_count.positive?

          break if records.empty?

          records.each { |r| all_records << r if r.is_a?(Hash) }
          offset += records.length
          break if max_count.positive? && offset >= max_count
          break if max_count.zero? && records.length < RESEARCHER_PROGRAMS_PAGE_SIZE
        end

        if expected_total && all_records.length < expected_total
          raise "intigriti: researcher API list incomplete (#{all_records.length}/#{expected_total})"
        end

        all_records
      end

      def api_program_eligible?(h)
        return false unless h.is_a?(Hash)

        public_confidentiality?(h["confidentialityLevel"]) && open_status?(h["status"])
      end

      def public_confidentiality?(value)
        enum_value(value).casecmp?("public") || enum_id(value) == 4
      end

      def open_status?(value)
        enum_value(value).casecmp?("open") || enum_id(value) == 3
      end

      def enum_value(value)
        if value.is_a?(Hash)
          value["value"].to_s.strip
        elsif value.is_a?(String)
          value.strip
        else
          ""
        end
      end

      def enum_id(value)
        return nil unless value.is_a?(Hash)

        raw = value["id"]
        return raw if raw.is_a?(Integer)
        return raw.to_i if raw.to_s.match?(/\A\d+\z/)

        nil
      end

      def api_company_handle(h)
        explicit = h["companyHandle"].to_s.strip
        return explicit unless explicit.empty?

        web_links = h["webLinks"]
        detail = web_links.is_a?(Hash) ? web_links["detail"].to_s.strip : ""
        company_handle_from_link(detail)
      end

      def company_handle_from_link(detail)
        return "" if detail.empty?

        company = company_handle_from_program_path(detail)
        return company unless company.empty?

        query = detail.split("?", 2)[1].to_s
        query.split("&").each do |pair|
          key, value = pair.split("=", 2)
          next unless decode_link_component(key) == "redirect" && value

          target = decode_link_component(value)
          company = company_handle_from_program_path(target)
          return company unless company.empty?
        end
        ""
      rescue ArgumentError
        ""
      end

      def company_handle_from_program_path(value)
        match = value.to_s.match(%r{/programs/([^/?#&]+)/[^/?#&]+/detail(?:[?#]|\z)})
        return "" unless match

        decode_link_component(match[1]).strip
      rescue ArgumentError
        ""
      end

      def decode_link_component(value)
        URI.decode_uri_component(value.to_s)
      end

      # Programs requiring TAC acceptance or 2FA are excluded by the legacy
      # scrape too. The Researcher API list omits those flags and its detail
      # endpoint returns 403 for them, so reuse the public index metadata to
      # keep API-mode eligibility aligned with legacy behavior.
      def legacy_excluded_program_ids
        @legacy_excluded_program_ids ||= begin
          @legacy_algolia_metadata = {}
          fetch_algolia_programs(@http).each_with_object({}) do |h, excluded|
            next unless h.is_a?(Hash)

            id = h["programId"].to_s
            unless id.empty?
              @legacy_algolia_metadata[id] = extract_algolia_metadata(h)
            end
            next unless h["tacRequired"] || h["twoFactorRequired"]

            excluded[id] = true unless id.empty?
          end
        rescue StandardError => e
          @legacy_algolia_metadata = {}
          warn "intigriti: legacy eligibility metadata unavailable (#{e.class}: #{e.message}); continuing with API programs"
          {}
        end
      end

      def extract_algolia_metadata(h)
        {
          tac: bool_or_nil(h["tacRequired"]),
          tfa: bool_or_nil(h["twoFactorRequired"]),
          company_name: presence(h["companyName"]),
          company_sustainable: bool_or_nil(h["companySustainable"]),
          industry: presence(h["industry"]),
          industry_name: presence(h["industryName"]),
          program_type: presence(h["programType"]),
          created_at: normalize_iso_utc(h["createdAt"]),
          last_submission_at: normalize_iso_utc(h["lastSubmissionAt"]),
          last_updated_at: normalize_iso_utc(h["lastUpdatedAt"])
        }
      end

      def fetch_public_scope_best_effort(company_handle, handle)
        company_esc = path_escape(company_handle.to_s.strip)
        handle_esc = path_escape(handle.to_s.strip)
        scope_url = "https://app.intigriti.com/api/core/public/programs/#{company_esc}/#{handle_esc}"
        sp = @http.get_json(scope_url)
        sp.is_a?(Hash) ? sp : nil
      rescue StandardError
        nil
      end

      def build_api_program(h, company_handle, headers)
        program_id = h["id"].to_s.strip
        raise "intigriti: API program missing id for #{h['handle']}" if program_id.empty?

        url = "#{RESEARCHER_API_BASE}/v1/programs/#{path_escape(program_id)}"
        resp = @http.get(url, headers: headers)
        if resp.status == 401
          raise ApiAuthError, "intigriti: researcher API program #{h['handle']}: status 401"
        end
        raise "intigriti: researcher API program #{h['handle']}: status #{resp.status}" unless resp.status == 200

        detail = begin
          JSON.parse(resp.body)
        rescue JSON::ParserError => e
          raise "intigriti: researcher API program #{h['handle']} invalid JSON: #{e.message}"
        end
        raise "intigriti: researcher API program #{h['handle']} invalid payload" unless detail.is_a?(Hash)

        public_sp = fetch_public_scope_best_effort(company_handle, h["handle"])
        map_api_program(h, detail, company_handle, public_sp: public_sp)
      end

      def legacy_fallback_for_api_program(h, company_handle)
        algolia_meta = (@legacy_algolia_metadata || {})[h["id"].to_s] || {}
        hit = {
          "programId" => h["id"],
          "companyHandle" => company_handle,
          "handle" => h["handle"].to_s,
          "name" => h["name"].to_s,
          "status" => enum_id(h["status"]),
          "confidentialityLevel" => enum_id(h["confidentialityLevel"]),
          "minBounty" => h["minBounty"] || {},
          "maxBounty" => h["maxBounty"] || {},
          "companyName" => algolia_meta[:company_name],
          "companySustainable" => algolia_meta[:company_sustainable],
          "industry" => algolia_meta[:industry],
          "industryName" => algolia_meta[:industry_name],
          "programType" => algolia_meta[:program_type],
          "createdAt" => algolia_meta[:created_at],
          "lastSubmissionAt" => algolia_meta[:last_submission_at],
          "lastUpdatedAt" => algolia_meta[:last_updated_at],
          "tacRequired" => algolia_meta[:tac],
          "twoFactorRequired" => algolia_meta[:tfa]
        }
        build_program(@http, hit)
      rescue StandardError => e
        warn "intigriti: legacy fallback failed for #{h['handle']}: #{e.class}: #{e.message}"
        nil
      end

      def map_api_program(h, detail, company_handle, public_sp: nil)
        company = company_handle.to_s.strip
        handle = h["handle"].to_s.strip
        sp = public_sp.is_a?(Hash) ? public_sp : {}
        asset_meta_by_id = index_assets_metadata(sp)

        domains_version = detail["domains"]
        content = if domains_version.is_a?(Hash)
                    domains_version["content"]
                  elsif domains_version.is_a?(Array)
                    domains_version
                  else
                    []
                  end
        content = [] unless content.is_a?(Array)

        scope_in = []
        scope_out = []
        domains = []

        content.each do |d|
          next unless d.is_a?(Hash)
          next unless valid_api_domain_type?(d["type"])

          tname = api_domain_type_name(d["type"])
          tier = api_tier_name(d["tier"])
          asset_id = presence(d["id"])
          company_asset_id = presence(d["companyAssetId"])
          pub_meta = asset_meta_by_id[company_asset_id] || asset_meta_by_id[asset_id] || {}
          skills = extract_required_skills(d["requiredSkills"])
          skills = pub_meta[:required_skills] if skills.empty? && pub_meta[:required_skills]

          asset = Model.asset(
            d["endpoint"].to_s,
            tname,
            bounty_tier: tier,
            id: asset_id,
            company_asset_id: company_asset_id,
            required_skills: skills,
            source: pub_meta[:source]
          )
          if out_of_scope_tier?(d["tier"])
            scope_out << asset
          else
            scope_in << asset
            host = host_of_asset_name(asset["target"].to_s)
            domains << host unless host.empty?
          end
        end

        scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        scope_out.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }

        min_bounty = h["minBounty"] || {}
        max_bounty = h["maxBounty"] || {}
        min_value = bounty_value(min_bounty)
        max_value = bounty_value(max_bounty)

        reward_min = min_value.zero? ? nil : min_value
        reward_max = max_value.zero? ? nil : max_value
        reward_cur = nil
        if !max_value.zero? && max_bounty.is_a?(Hash) && max_bounty["currency"].to_s != ""
          reward_cur = max_bounty["currency"].to_s
        end

        pid = Model.slugify("ig-#{company.downcase}-#{handle.downcase}")
        @scopes_by_id ||= {}
        Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)

        native_id = (h["id"] || detail["id"]).to_s.strip
        native_id = nil if native_id.empty?
        status_name = api_enum_name(h["status"], STATUS_NAMES)
        conf_name = api_enum_name(h["confidentialityLevel"], CONFIDENTIALITY_NAMES)
        min_cur = min_bounty.is_a?(Hash) ? min_bounty["currency"].to_s.strip : ""
        min_cur = nil if min_cur.empty?
        scope_updated_at = domains_version.is_a?(Hash) ? normalize_iso_utc(domains_version["createdAt"]) : nil

        algolia_meta = (@legacy_algolia_metadata || {})[native_id] || {}
        safe_harbor = safe_harbor_from_detail(detail)
        safe_harbor = safe_harbor_from_public_scope(sp) if safe_harbor == "unknown" && !detail["rulesOfEngagement"].is_a?(Hash)
        testing_reqs = testing_requirements_from_roe_content(detail.dig("rulesOfEngagement", "content"))
        testing_reqs ||= testing_requirements_from_public_scope(sp)

        Model.program(
          id: "ig-#{company.downcase}-#{handle.downcase}",
          platform: "intigriti",
          name: h["name"].to_s,
          program_url: "https://www.intigriti.com/programs/#{path_escape(company)}/#{path_escape(handle)}/detail",
          website: nil,
          country_code: Country.derive(domains),
          country_basis: "domain",
          org_type: OrgType.derive(domains),
          offers_bounties: max_value.positive?,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_cur,
          safe_harbor: safe_harbor,
          submission_state: "open",
          managed: false,
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          platform_data: {
            "company_handle" => company,
            "company_name" => algolia_meta[:company_name] || presence(sp["companyName"]),
            "company_sustainable" => algolia_meta[:company_sustainable],
            "handle" => handle,
            "native_id" => native_id,
            "status" => status_name,
            "confidentiality_level" => conf_name,
            "tac_required" => algolia_meta[:tac],
            "two_factor_required" => algolia_meta[:tfa],
            "industry" => algolia_meta[:industry] || presence(sp["industry"]),
            "industry_name" => algolia_meta[:industry_name],
            "program_type" => algolia_meta[:program_type],
            "min_bounty_currency" => min_cur,
            "created_at" => algolia_meta[:created_at],
            "last_submission_at" => algolia_meta[:last_submission_at],
            "last_updated_at" => algolia_meta[:last_updated_at],
            "scope_updated_at" => scope_updated_at,
            "allow_collaboration" => bool_or_nil(sp["allowCollaboration"]),
            "skip_triage" => bool_or_nil(sp["skipTriage"]),
            "award_rep" => bool_or_nil(sp["awardRep"]),
            "has_updates" => bool_or_nil(sp["hasUpdates"]),
            "average_payout" => money_from_hash(sp["averagePayout"]),
            "total_payout" => money_from_hash(sp["totalPayout"]),
            "accepted_submission_count" => nonneg_int_or_nil(sp["acceptedSubmissionCount"]),
            "submission_count" => nonneg_int_or_nil(sp["submissionCount"]),
            "testing_requirements" => testing_reqs,
            "bounty_tables" => bounty_tables_from_public_scope(sp)
          }
        )
      end

      def api_enum_name(value, names)
        name = enum_value(value).downcase
        return name unless name.empty? || name == "_"

        id = enum_id(value)
        return nil if id.nil? || id.negative? || id >= names.length

        resolved = names[id]
        resolved == "_" ? nil : resolved
      end

      def api_tier_name(tier)
        id = enum_id(tier)
        if id && id.positive? && id < TIER_NAMES.length
          return TIER_NAMES[id]
        end

        val = enum_value(tier)
        val.empty? ? nil : val
      end

      def valid_api_domain_type?(type)
        return false if type.nil?

        value = enum_value(type)
        return false if value == "_"

        id = enum_id(type)
        return false if value.empty? && (id.nil? || id <= 0)

        true
      end

      def api_domain_type_name(type)
        name = enum_value(type).downcase
        name.empty? || name == "_" ? "other" : name
      end

      def out_of_scope_tier?(tier)
        value = enum_value(tier).downcase
        normalized = value.gsub(/[^a-z]+/, " ").strip
        return true if normalized.include?("out") && normalized.include?("scope")

        enum_id(tier) == 5
      end

      def safe_harbor_from_detail(detail)
        roe = detail["rulesOfEngagement"]
        content = roe.is_a?(Hash) ? roe["content"] : nil
        safe_harbor_from_roe_content(content)
      end

      def safe_harbor_from_roe_content(content)
        return "unknown" unless content.is_a?(Hash)

        flag = if content.key?("safeHarbour")
                 content["safeHarbour"]
               elsif content.key?("safeHarbor")
                 content["safeHarbor"]
               end
        flag == true ? "stated" : "unknown"
      end

      def latest_roe_content(sp)
        roes = sp["rulesOfEngagements"]
        return nil unless roes.is_a?(Array) && !roes.empty?

        latest = roes.select { |e| e.is_a?(Hash) }.max_by { |e| e["createdAt"].to_i }
        return nil unless latest

        inner = latest.dig("content", "content")
        inner.is_a?(Hash) ? inner : nil
      end

      def safe_harbor_from_public_scope(sp)
        safe_harbor_from_roe_content(latest_roe_content(sp))
      end

      def testing_requirements_from_roe_content(content)
        return nil unless content.is_a?(Hash)

        tr = content["testingRequirements"]
        return nil unless tr.is_a?(Hash)

        {
          "automated_tooling" => nonneg_int_or_nil(tr["automatedTooling"]),
          "intigriti_me" => bool_or_nil(tr["intigritiMe"]),
          "request_header" => presence(tr["requestHeader"]),
          "user_agent" => presence(tr["userAgent"])
        }
      end

      def testing_requirements_from_public_scope(sp)
        testing_requirements_from_roe_content(latest_roe_content(sp))
      end

      def bounty_tables_from_public_scope(sp)
        bts = sp["bountyTables"]
        return [] unless bts.is_a?(Array) && !bts.empty?

        latest = bts.select { |e| e.is_a?(Hash) }.max_by { |e| e["createdAt"].to_i }
        return [] unless latest

        content = latest["content"]
        return [] unless content.is_a?(Hash)

        table_currency = presence(content["currency"])
        rows = content["bountyRows"]
        return [] unless rows.is_a?(Array)

        rows.filter_map do |row|
          next unless row.is_a?(Hash)

          tid = row["bountyTierId"].is_a?(Numeric) ? row["bountyTierId"].to_i : nil
          tname = tid ? tier_name_of(tid) : ""
          raw_ranges = row["bountyRanges"].is_a?(Array) ? row["bountyRanges"] : []
          ranges = raw_ranges.filter_map do |rg|
            next unless rg.is_a?(Hash)

            min_b = rg["minBounty"].is_a?(Hash) ? rg["minBounty"] : {}
            max_b = rg["maxBounty"].is_a?(Hash) ? rg["maxBounty"] : {}
            {
              "min_score" => num_or_nil(rg["minScore"]),
              "max_score" => num_or_nil(rg["maxScore"]),
              "min_bounty" => num_or_nil(min_b["value"]),
              "max_bounty" => num_or_nil(max_b["value"]),
              "currency" => presence(max_b["currency"] || min_b["currency"] || table_currency)
            }
          end
          {
            "bounty_tier_id" => tid,
            "bounty_tier" => tname.empty? ? nil : tname,
            "currency" => table_currency,
            "ranges" => ranges
          }
        end
      end

      def index_assets_metadata(sp)
        raw = sp["assetsMetadata"]
        return {} unless raw.is_a?(Array)

        raw.each_with_object({}) do |entry, out|
          next unless entry.is_a?(Hash)

          aid = presence(entry["assetId"])
          next if aid.nil?

          out[aid] = {
            required_skills: extract_required_skills(entry["requiredSkills"]),
            source: normalize_http_url(entry["source"])
          }
        end
      end

      def extract_required_skills(raw)
        return [] unless raw.is_a?(Array)

        raw.filter_map do |skill|
          if skill.is_a?(Hash)
            presence(skill["name"] || skill["id"])
          elsif skill.is_a?(String)
            presence(skill)
          end
        end.uniq.sort
      end

      def money_from_hash(raw)
        return nil unless raw.is_a?(Hash)

        {
          "value" => num_or_nil(raw["value"]),
          "currency" => presence(raw["currency"])
        }
      end

      def fetch_algolia_programs(http)
        all_hits = []
        page = 0
        loop do
          body = {
            "requests" => [
              {
                "indexName" => "programs_prod",
                "hitsPerPage" => 24,
                "page" => page,
                "query" => ""
              }
            ]
          }
          resp = http.post_json(ALGOLIA_URL, body, headers: {
            "Referer" => "https://www.intigriti.com/",
            "x-algolia-api-key" => ALGOLIA_API_KEY,
            "x-algolia-application-id" => ALGOLIA_APP_ID
          })
          raise "intigriti: algolia query page #{page}: status #{resp.status}" unless resp.status == 200

          pg = JSON.parse(resp.body)
          results = pg["results"] || []
          results.each do |r|
            all_hits.concat(r["hits"] || [])
          end

          first_hits = results.empty? ? [] : (results[0]["hits"] || [])
          break if results.empty? || first_hits.length < 24

          page += 1
        end
        all_hits
      end

      def build_program(http, h)
        company_esc = path_escape(h["companyHandle"].to_s.strip)
        handle_esc = path_escape(h["handle"].to_s.strip)
        scope_url = "https://app.intigriti.com/api/core/public/programs/#{company_esc}/#{handle_esc}"
        sp = http.get_json(scope_url)
        map_program(h, sp || {})
      end

      def map_program(h, sp)
        sp = {} unless sp.is_a?(Hash)
        collection = sp["assetsCollection"] || []
        latest = nil
        collection.each do |e|
          next unless e.is_a?(Hash)

          if latest.nil? || (e["createdAt"].to_i > latest["createdAt"].to_i)
            latest = e
          end
        end
        latest ||= {}

        asset_meta_by_id = index_assets_metadata(sp)
        scope_in = []
        scope_out = []
        domains = []
        content = latest["content"] || {}
        (content["assetsAndGroups"] || []).each do |ag|
          next unless ag.is_a?(Hash)

          assets = ag["assets"]
          if assets && !assets.empty?
            assets.each do |a|
              tier = tier_name_of(a["bountyTierId"].to_i)
              aa = map_asset(a, bounty_tier: tier.empty? ? nil : tier, asset_meta_by_id: asset_meta_by_id)
              next unless aa

              if tier == "Out of scope"
                scope_out << aa
              else
                scope_in << aa
                d = host_of_asset_name(a["name"].to_s)
                domains << d unless d.empty?
              end
            end
          else
            tier = tier_name_of(ag["bountyTierId"].to_i)
            aa = map_single_asset(ag, bounty_tier: tier.empty? ? nil : tier, asset_meta_by_id: asset_meta_by_id)
            next unless aa

            if tier == "Out of scope"
              scope_out << aa
            else
              scope_in << aa
              d = host_of_asset_name(aa["target"].to_s)
              domains << d unless d.empty?
            end
          end
        end

        scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        scope_out.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }

        min_bounty = h["minBounty"] || {}
        max_bounty = h["maxBounty"] || {}
        min_value = bounty_value(min_bounty)
        max_value = bounty_value(max_bounty)

        reward_min = min_value.zero? ? nil : min_value
        reward_max = max_value.zero? ? nil : max_value
        reward_cur = nil
        if !max_value.zero? && max_bounty["currency"].to_s != ""
          reward_cur = max_bounty["currency"].to_s
        end

        company_handle = h["companyHandle"].to_s.strip
        handle = h["handle"].to_s.strip
        pid = Model.slugify("ig-#{company_handle.downcase}-#{handle.downcase}")
        @scopes_by_id ||= {}
        Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)

        native_id = (h["programId"] || h["id"]).to_s.strip
        native_id = nil if native_id.empty?
        status_name = status_name_of(h["status"])
        status_name = nil if status_name == "_"
        conf_name = conf_name_of(h["confidentialityLevel"])
        conf_name = nil if conf_name == "_"
        tac_req = bool_or_nil(h["tacRequired"])
        tfa_req = bool_or_nil(h["twoFactorRequired"])
        min_cur = min_bounty.is_a?(Hash) ? min_bounty["currency"].to_s.strip : ""
        min_cur = nil if min_cur.empty?
        scope_updated_at = normalize_iso_utc(latest["createdAt"])

        Model.program(
          id: "ig-#{h['companyHandle'].to_s.downcase}-#{h['handle'].to_s.downcase}",
          platform: "intigriti",
          name: h["name"].to_s,
          program_url: "https://www.intigriti.com/programs/#{path_escape(h['companyHandle'].to_s)}/#{path_escape(h['handle'].to_s)}/detail",
          website: nil,
          country_code: Country.derive(domains),
          country_basis: "domain",
          org_type: OrgType.derive(domains),
          offers_bounties: max_value.positive?,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_cur,
          safe_harbor: safe_harbor_from_public_scope(sp),
          submission_state: "open",
          managed: false,
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          platform_data: {
            "company_handle" => company_handle,
            "company_name" => presence(h["companyName"] || sp["companyName"]),
            "company_sustainable" => bool_or_nil(h["companySustainable"]),
            "handle" => handle,
            "native_id" => native_id,
            "status" => status_name,
            "confidentiality_level" => conf_name,
            "tac_required" => tac_req,
            "two_factor_required" => tfa_req,
            "industry" => presence(h["industry"] || sp["industry"]),
            "industry_name" => presence(h["industryName"]),
            "program_type" => presence(h["programType"]),
            "min_bounty_currency" => min_cur,
            "created_at" => normalize_iso_utc(h["createdAt"]),
            "last_submission_at" => normalize_iso_utc(h["lastSubmissionAt"]),
            "last_updated_at" => normalize_iso_utc(h["lastUpdatedAt"]),
            "scope_updated_at" => scope_updated_at,
            "allow_collaboration" => bool_or_nil(sp["allowCollaboration"]),
            "skip_triage" => bool_or_nil(sp["skipTriage"]),
            "award_rep" => bool_or_nil(sp["awardRep"]),
            "has_updates" => bool_or_nil(sp["hasUpdates"]),
            "average_payout" => money_from_hash(sp["averagePayout"]),
            "total_payout" => money_from_hash(sp["totalPayout"]),
            "accepted_submission_count" => nonneg_int_or_nil(sp["acceptedSubmissionCount"]),
            "submission_count" => nonneg_int_or_nil(sp["submissionCount"]),
            "testing_requirements" => testing_requirements_from_public_scope(sp),
            "bounty_tables" => bounty_tables_from_public_scope(sp)
          }
        )
      end

      def normalize_iso_utc(val)
        return nil if val.nil?
        return Time.at(val).utc.strftime("%Y-%m-%dT%H:%M:%SZ") if val.is_a?(Integer)

        str = val.to_s.strip
        return nil if str.empty?
        return Time.at(str.to_i).utc.strftime("%Y-%m-%dT%H:%M:%SZ") if str.match?(/\A\d+\z/)

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      def presence(val)
        s = val.to_s.strip
        s.empty? ? nil : s
      end

      def bool_or_nil(val)
        [true, false].include?(val) ? val : nil
      end

      def num_or_nil(val)
        return nil unless val.is_a?(Numeric)
        return val.to_i if val.is_a?(Float) && val.finite? && val == val.truncate

        val
      end

      def nonneg_int_or_nil(val)
        return nil unless val.is_a?(Numeric)
        return nil if val.is_a?(Float) && !val.finite?

        n = val.to_i
        n.negative? ? nil : n
      end

      def normalize_http_url(raw)
        val = presence(raw)
        return nil if val.nil? || val.match?(/\s/)

        uri = URI.parse(val)
        return nil unless %w[http https].include?(uri.scheme&.downcase) && !uri.host.to_s.empty?

        val
      rescue URI::InvalidURIError
        nil
      end

      def map_asset(a, bounty_tier: nil, asset_meta_by_id: {})
        tname = type_name_of(a["typeId"].to_i).strip
        return nil if tname.empty? || tname == "_"

        target = a["name"].to_s.strip
        return nil if target.empty?

        asset_id = presence(a["id"])
        company_asset_id = presence(a["companyAssetId"])
        meta = asset_meta_by_id[company_asset_id] || asset_meta_by_id[asset_id] || {}
        Model.asset(
          target,
          tname,
          bounty_tier: bounty_tier,
          id: asset_id,
          company_asset_id: company_asset_id,
          required_skills: meta[:required_skills] || [],
          source: meta[:source]
        )
      end

      def map_single_asset(ag, bounty_tier: nil, asset_meta_by_id: {})
        tid = ag["typeId"].to_i
        tid = 6 if tid.zero? # fallback "other"
        tname = type_name_of(tid)
        tname = "other" if tname.empty? || tname == "_"
        name = ag["name"].to_s
        name = ag["description"].to_s if name.empty?
        name = name.strip
        return nil if name.empty?

        asset_id = presence(ag["id"])
        company_asset_id = presence(ag["companyAssetId"])
        meta = asset_meta_by_id[company_asset_id] || asset_meta_by_id[asset_id] || {}
        Model.asset(
          name,
          tname,
          bounty_tier: bounty_tier,
          id: asset_id,
          company_asset_id: company_asset_id,
          required_skills: meta[:required_skills] || [],
          source: meta[:source]
        )
      end

      def bounty_value(bounty)
        v = bounty.is_a?(Hash) ? bounty["value"] : nil
        return 0 unless v.is_a?(Numeric)

        if v.is_a?(Float) && v.finite? && v == v.truncate
          v.to_i
        else
          v
        end
      end

      def status_name_of(s)
        return "_" if s.nil? || !s.is_a?(Numeric)
        return "_" if s.to_i.negative? || s.to_i >= STATUS_NAMES.length

        STATUS_NAMES[s.to_i]
      end

      def conf_name_of(l)
        return "_" if l.nil? || !l.is_a?(Numeric)
        return "_" if l.to_i.negative? || l.to_i >= CONFIDENTIALITY_NAMES.length

        CONFIDENTIALITY_NAMES[l.to_i]
      end

      def type_name_of(tid)
        return "_" if tid.nil? || !tid.is_a?(Numeric)
        return "_" if tid.to_i.negative? || tid.to_i >= TYPE_NAMES.length

        TYPE_NAMES[tid.to_i]
      end

      def tier_name_of(id)
        return "" if id.nil? || !id.is_a?(Numeric)

        idx = id.to_i
        return "" if idx <= 0

        if idx >= TIER_NAMES.length
          @warned_tier_ids ||= {}
          unless @warned_tier_ids[idx]
            @warned_tier_ids[idx] = true
            warn "intigriti: unknown bountyTierId #{idx}"
          end
          return ""
        end

        TIER_NAMES[idx]
      end

      def host_of_asset_name(name)
        Country.host_of(name)
      end

      def path_escape(s)
        s.to_s.encode(Encoding::UTF_8).bytes.map do |b|
          ch = b.chr
          if ch.match?(/[A-Za-z0-9\-._~$&+:=@]/)
            ch
          else
            format("%%%02X", b)
          end
        end.join
      end
    end

    VdpAtlasScraper::Platforms.register(Intigriti)
  end
end
