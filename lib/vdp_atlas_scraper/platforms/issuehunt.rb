# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # IssueHunt (issuehunt.io).
    # Fetches the public directory REST API directly without Firecrawl or auth.
    class Issuehunt
      class ParseError < StandardError; end

      def self.platform_name
        "issuehunt"
      end

      def self.schema_version
        2
      end

      WEB_BASE = "https://issuehunt.io"
      API_BASE = "https://api.issuehunt.io"
      LIST_API_URL = "#{API_BASE}/programs"
      PER_PAGE = 200

      ALLOWED_VISIBILITIES = %w[public application].freeze
      PAID_TIERS = %w[low medium high critical].freeze
      SINGLE_ASSET_TOKEN_RE = %r{\A(?:https?://[^\s<>"',;]+|(?:\*\.?)?[a-z0-9-]+(?:\.[a-z0-9-]+)+(?:[/:][^\s<>"',;]*)?)\z}i
      URL_OR_HOST_RE = %r{https?://[^\s<>"'),;]+|(?:\*\.?)?[a-z0-9-]+(?:\.[a-z0-9-]+)+}i

      attr_reader :failed_ids, :scopes_by_id

      def initialize(http: VdpAtlasScraper::HttpClient.new)
        @http = http
      end

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}

        items = fetch_directory_listing
        raise "issuehunt: no programs found" if items.empty?

        programs = []
        seen_pids = {}

        items.each do |item|
          visibility = item["visibility"].to_s.strip.downcase
          next unless ALLOWED_VISIBILITIES.include?(visibility)
          next if item["deleted"] == true

          raw_key = item["id"].to_s.strip
          raw_key = item["slug"].to_s.strip if raw_key.empty?
          if raw_key.empty?
            @failed_ids << "issuehunt-unknown"
            warn "issuehunt: skipping program with missing id and slug"
            next
          end

          pid = "issuehunt-#{VdpAtlasScraper::Model.slugify(raw_key)}"
          next if seen_pids[pid]

          prog = begin
            build_program(item, pid)
          rescue StandardError => e
            @failed_ids << pid
            warn "issuehunt: skipping #{item['slug'] || pid}: #{e.class}: #{e.message}"
            next
          end

          seen_pids[pid] = true
          programs << prog
          break if limit.positive? && programs.length >= limit
        end

        programs
      end

      private

      def fetch_directory_listing
        items_by_id = {}
        page = 1

        loop do
          url = "#{LIST_API_URL}?page=#{page}&perPage=#{PER_PAGE}"
          body, status = fetch_json_text(url)
          raise "issuehunt: HTTP #{status} from #{url}" unless status == 200

          data = JSON.parse(body)
          raise "issuehunt: invalid directory payload from #{url}" unless data.is_a?(Hash) && data["data"].is_a?(Array)

          page_items = data["data"]
          break if page_items.empty?

          added = 0
          page_items.each do |item|
            next unless item.is_a?(Hash)

            key = item["id"].to_s.strip.downcase
            key = item["slug"].to_s.strip.downcase if key.empty?
            next if key.empty? || items_by_id.key?(key)

            items_by_id[key] = item
            added += 1
          end

          total = data["total"].to_i
          resp_per_page = data["perPage"].to_i
          effective_per_page = resp_per_page.positive? ? resp_per_page : page_items.length

          if total.positive? && effective_per_page.positive?
            total_pages = (total.to_f / effective_per_page).ceil
            break if page >= total_pages
          elsif added.zero?
            break
          end

          page += 1
        end

        items_by_id.values
      end

      def build_program(item, pid)
        slug = item["slug"].to_s.strip
        slug = item["id"].to_s.strip if slug.empty?
        raise ParseError, "missing program slug" if slug.empty?

        program_url = "#{WEB_BASE}/programs/#{URI.encode_www_form_component(slug)}"
        name = derive_name(item)
        submission_state = derive_submission_state(item)
        offers_bounties, reward_min, reward_max, reward_currency = derive_bounty_info(item)

        in_assets = extract_in_scope_assets(item["scopeGroups"])
        in_assets.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        domains = extract_domains(in_assets.map { |a| a["target"] })
        scope_in_count = in_assets.empty? ? nil : in_assets.length
        # Source scopeGroups expose no structured out-of-scope distinction.
        scope_out_count = nil

        validate_parsed_fields!(
          name: name,
          offers_bounties: offers_bounties,
          submission_state: submission_state
        )

        unless in_assets.empty?
          Model.record_scope(@scopes_by_id, pid, in_assets, [], has_reward_max: !reward_max.nil?)
        end

        Model.program(
          id: pid,
          platform: self.class.platform_name,
          name: name,
          program_url: program_url,
          website: nil,
          country_code: Country.derive(domains, website: nil),
          country_basis: "domain",
          org_type: OrgType.derive(domains, website: nil),
          offers_bounties: offers_bounties,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: submission_state,
          managed: false,
          platform_data: build_platform_data(item, slug)
        )
      end

      def build_platform_data(item, slug)
        org = item["organization"].is_a?(Hash) ? item["organization"] : {}
        native_id = presence(item["id"]) || slug

        {
          "slug" => slug,
          "native_id" => native_id,
          "organization_id" => presence(org["id"]),
          "organization_name" => presence(org["name"]),
          "organization_bounty_approved" => bool_or_nil(org["bountyApproved"]),
          "organization_icon" => normalize_url(org["icon"]),
          "languages" => map_languages(item["contents"]),
          "test_forms" => map_test_forms(item["testForms"]),
          "program_type" => item["type"].to_s.strip.downcase,
          "visibility" => item["visibility"].to_s.strip.downcase,
          "activated" => bool_or_nil(item["activated"]),
          "frozen" => bool_or_nil(item["frozen"]),
          "first_activated_at" => normalize_iso_utc(item["firstActivated"]),
          "cvss_version" => presence(item["cvssVersion"]),
          "reply_speed" => nonneg_int_or_nil(item["replySpeed"]),
          "new_reports_count" => nonneg_int_or_nil(item["newReportsNb"]),
          "credit_system" => presence(item["creditSystem"]),
          "rewards" => map_rewards(item["rewards"]),
          "scope_groups" => map_scope_groups(item["scopeGroups"])
        }
      end

      def map_rewards(raw)
        return nil unless raw.is_a?(Hash)

        crit = {}
        if raw["criticalityRewards"].is_a?(Hash)
          raw["criticalityRewards"].each do |tier, entry|
            next unless entry.is_a?(Hash)

            crit[tier.to_s] = {
              "from" => num_or_nil(entry["from"]),
              "to" => num_or_nil(entry["to"])
            }
          end
        end

        vrts = Array(raw["vrts"]).filter_map do |entry|
          next unless entry.is_a?(Hash)

          {
            "criticality" => presence(entry["criticality"]),
            "from" => num_or_nil(entry["from"]),
            "to" => num_or_nil(entry["to"])
          }
        end

        {
          "criticality_rewards" => crit,
          "vrts" => vrts
        }
      end

      def map_scope_groups(raw)
        Array(raw).filter_map do |group|
          next unless group.is_a?(Hash)

          scopes = Array(group["scopes"]).filter_map do |sc|
            next unless sc.is_a?(Hash)

            {
              "id" => presence(sc["id"]),
              "criticality" => presence(sc["criticality"]),
              "vrt_id" => presence(sc["vrtId"])
            }
          end

          {
            "id" => presence(group["id"]),
            "description" => presence(group["description"]),
            "types" => Array(group["type"]).filter_map { |t| presence(t) },
            "identifier" => presence(group["identifier"]),
            "scopes" => scopes
          }
        end
      end

      # Available content languages only; the description/guidelines prose
      # in contents[] is not emitted. First-seen order, deduplicated.
      def map_languages(raw)
        Array(raw).filter_map do |c|
          presence(c["language"]) if c.is_a?(Hash)
        end.uniq
      end

      # Test-form metadata only; the description prose is not emitted.
      def map_test_forms(raw)
        Array(raw).filter_map do |t|
          next unless t.is_a?(Hash)

          {
            "id" => presence(t["id"]),
            "title" => presence(t["title"])
          }
        end
      end

      def normalize_url(raw)
        val = presence(raw)
        return nil if val.nil? || val.match?(/\s/)

        uri = URI.parse(val)
        return nil unless %w[http https].include?(uri.scheme&.downcase)
        return nil if uri.host.to_s.empty?

        val
      rescue URI::InvalidURIError
        nil
      end

      def presence(value)
        return nil if value.nil?

        s = value.to_s.strip
        s.empty? ? nil : s
      end

      def bool_or_nil(value)
        [true, false].include?(value) ? value : nil
      end

      def num_or_nil(value)
        return nil unless value.is_a?(Numeric)
        return nil if value.is_a?(Float) && !value.finite?

        value.is_a?(Float) && value == value.truncate ? value.to_i : value
      end

      def nonneg_int_or_nil(value)
        value.is_a?(Integer) && value >= 0 ? value : nil
      end

      def normalize_iso_utc(val)
        str = presence(val)
        return nil if str.nil?

        # Normalize JS Date strings like "Thu Jul 06 2023 08:47:16 GMT+0000 (Coordinated Universal Time)"
        # because Ruby's Time.parse drops the offset after "GMT" and falls back to local TZ.
        cleaned = str.sub(/\s*\([^)]*\)\s*\z/, "").sub(/\bGMT([+-]\d{2}):?(\d{2})\b/, '\1:\2')
        Time.parse(cleaned).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      def derive_name(item)
        org_name = item.dig("organization", "name").to_s.strip
        prog_name = item["name"].to_s.strip

        return prog_name if org_name.empty?
        return org_name if prog_name.empty?

        org_core = org_name.gsub(/,?\s*(?:co\.,?\s*ltd\.?|inc\.?|ltd\.?|corporation|corp\.?|holdings?)(?=\s|$|,)/i, "").strip
        prog_down = prog_name.downcase
        if prog_down.include?(org_name.downcase) || (!org_core.empty? && org_core.ascii_only? && org_core.length >= 3 && prog_down.include?(org_core.downcase))
          return prog_name
        end
        return org_name if org_name.downcase.include?(prog_down)

        "#{org_name} - #{prog_name}"
      end

      def derive_submission_state(item)
        return "closed" if item["deleted"] == true
        return "paused" if item["frozen"] == true || item["activated"] == false

        visibility = item["visibility"].to_s.strip.downcase
        return "invite_only" if %w[application invite].include?(visibility)
        return "open" if visibility == "public"

        raise ParseError, "indeterminate submission_state (#{visibility.inspect})"
      end

      def derive_bounty_info(item)
        type = item["type"].to_s.strip.downcase
        raise ParseError, "unknown program type: #{type.inspect}" unless %w[bounty vdp].include?(type)

        return [false, nil, nil, nil] if type == "vdp"

        credit_system = item["creditSystem"].to_s.strip.downcase
        # Points are non-monetary credits and must not be mapped to currency fields.
        return [false, nil, nil, nil] if credit_system == "point"

        rewards = item["rewards"]
        return [true, nil, nil, nil] if rewards.nil?
        raise ParseError, "invalid rewards payload" unless rewards.is_a?(Hash)

        min_candidates = []
        max_candidates = []

        crit = rewards["criticalityRewards"]
        if crit.is_a?(Hash)
          PAID_TIERS.each do |tier|
            entry = crit[tier]
            next unless entry.is_a?(Hash)

            collect_tier_bounds(entry, min_candidates, max_candidates)
          end
        end

        vrts = rewards["vrts"]
        if vrts.is_a?(Array)
          vrts.each do |entry|
            next unless entry.is_a?(Hash)
            next if entry["criticality"].to_s.strip.downcase == "informational"

            collect_tier_bounds(entry, min_candidates, max_candidates)
          end
        end

        reward_min = min_candidates.min
        reward_max = max_candidates.max
        currency = (reward_min || reward_max) ? "JPY" : nil

        [true, reward_min, reward_max, currency]
      end

      def collect_tier_bounds(entry, min_candidates, max_candidates)
        from_val = positive_amount(entry["from"])
        to_val = positive_amount(entry["to"])
        min_candidates << from_val if from_val
        max_candidates << to_val if to_val
      end

      # Count scope targets from scopeGroups[].identifier rather than
      # scopeGroups[].scopes, which holds VRT/severity rule entries.
      def extract_in_scope_assets(scope_groups)
        return [] unless scope_groups.is_a?(Array)

        assets = []
        seen = {}
        scope_groups.each do |group|
          next unless group.is_a?(Hash)

          ident = group["identifier"].to_s.gsub("\u00a0", " ").strip
          next if ident.empty?

          asset_type = Array(group["type"]).filter_map { |t| presence(t) }.first || "other"
          group_id = presence(group["id"])

          expanded = expand_identifier_tokens(ident)
          expanded.each do |asset|
            next if seen[asset]

            seen[asset] = true
            assets << Model.asset(asset, asset_type, scope_group_id: group_id)
          end
        end
        assets
      end

      def expand_identifier_tokens(ident)
        parts = ident.split(/[\s,;]+/).reject(&:empty?)
        if parts.length >= 2 && parts.all? { |part| SINGLE_ASSET_TOKEN_RE.match?(part) }
          return parts
        end

        [ident]
      end

      def extract_domains(assets)
        domains = []
        seen = {}
        assets.each do |asset|
          asset.scan(URL_OR_HOST_RE) do |token|
            normalized = token.sub(/\A\*\.?/, "")
            host = Country.host_of(normalized)
            next if host.empty?
            next if seen[host]

            seen[host] = true
            domains << host
          end
        end
        domains
      end

      def validate_parsed_fields!(fields)
        raise ParseError, "invalid name" if fields[:name].to_s.empty?
        unless [true, false].include?(fields[:offers_bounties])
          raise ParseError, "indeterminate offers_bounties"
        end
        unless %w[open paused closed invite_only].include?(fields[:submission_state])
          raise ParseError, "indeterminate submission_state"
        end
      end

      def positive_amount(val)
        return nil if val.nil?

        num = case val
              when Numeric
                val.to_f
              when String
                s = val.strip
                return nil if s.empty?

                Float(s, exception: false)
              end
        return nil if num.nil? || !num.finite? || num <= 0

        num
      end

      def fetch_json_text(url)
        resp = @http.get(url, headers: { "Accept" => "application/json, text/plain, */*" })
        [resp.body.to_s.dup.force_encoding("UTF-8").scrub, resp.status]
      end
    end

    register(Issuehunt)
  end
end
