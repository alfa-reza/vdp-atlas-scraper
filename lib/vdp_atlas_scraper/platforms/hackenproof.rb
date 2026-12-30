# frozen_string_literal: true

require "date"
require "json"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Hackenproof scrapes public bug bounty (non-audit) and VDP programs
    # from hackenproof.com/programs-api.
    class Hackenproof
      BASE_URL = "https://hackenproof.com/programs-api"
      PER_PAGE = 100

      SOURCES = [
        {
          kind: :bounty,
          path: "programs",
          query: "not_audits=true",
          web_prefix: "https://hackenproof.com/programs"
        },
        {
          kind: :vdp,
          path: "vdp_programs",
          query: nil,
          web_prefix: "https://hackenproof.com/vdp-programs"
        }
      ].freeze

      def self.platform_name
        "hackenproof"
      end

      def self.schema_version
        2
      end

      EXCLUDED_STATES = %w[completed finished ended closed disabled archived].freeze
      EXCLUDED_TYPES = %w[audit audits hackathon challenge competition contest].freeze

      attr_reader :failed_ids, :scopes_by_id

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @http = HttpClient.new(pacing: 0.5)
        @companies = {}
        programs = []
        seen = {}

        SOURCES.each do |src|
          page = 1
          loop do
            url = list_url(src, page)
            body, status = begin
              fetch(url)
            rescue StandardError => e
              raise "hackenproof: fetch #{src[:path]} page #{page}: #{e.message}"
            end
            raise "hackenproof: fetch #{src[:path]} page #{page}: status #{status}" unless status == 200

            dir = begin
              JSON.parse(body)
            rescue JSON::ParserError => e
              raise "hackenproof: decode #{src[:path]} page #{page}: #{e.message}"
            end

            items = dir["programs"] || []
            break if items.empty?

            items.each do |item|
              next unless item.is_a?(Hash)
              next if excluded_program?(item)

              slug = item["slug"].to_s.strip
              next if slug.empty? || seen[slug]

              seen[slug] = true
              program = begin
                fetch_program(src, item, slug)
              rescue StandardError => e
                @failed_ids << Model.slugify("hp-#{slug}")
                warn "hackenproof: skipping #{slug}: #{e.class}: #{e.message}"
                next
              end
              next if program == :excluded

              if program.nil?
                @failed_ids << Model.slugify("hp-#{slug}")
                warn "hackenproof: skipping #{slug}: unavailable or forbidden"
                next
              end

              programs << program
              return programs if limit.positive? && programs.length >= limit
            end

            next_page = dir["next_page"]
            break if next_page.nil? || next_page.to_i <= page

            page = next_page.to_i
          end
        end

        programs
      end

      private

      def list_url(src, page)
        params = []
        params << src[:query] if src[:query]
        params << "page=#{page}"
        params << "per_page=#{PER_PAGE}"
        "#{BASE_URL}/#{src[:path]}?#{params.join('&')}"
      end

      def fetch_program(src, item, slug)
        detail_url = "#{BASE_URL}/#{src[:path]}/#{URI.encode_www_form_component(slug)}"
        body, status = fetch(detail_url)
        return nil if status == 403

        raise "fetch #{detail_url}: status #{status}" unless status == 200

        detail = JSON.parse(body)
        raise "unexpected detail payload for #{slug}" unless detail.is_a?(Hash)
        return :excluded if excluded_program?(item, detail)

        map_program(src, item, detail, slug)
      end

      def map_program(src, item, detail, slug)
        domains = []
        scope_in = []
        scope_out = []

        Array(detail["scopes"]).each do |s|
          next unless s.is_a?(Hash)

          target = s["target"].to_s.strip
          next if target.empty?

          stype = presence(s["title"]) || "other"
          asset = Model.asset(
            target, stype,
            criticality: presence(s["criticality"]),
            id: presence(s["id"]),
            position: int_or_nil(s["position"]),
            target_description: presence(s["target_description"])
          )
          if s["out_of_scope"]
            scope_out << asset
          else
            scope_in << asset
            domains << target
          end
        end
        scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        scope_out.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }

        company = detail["company"].is_a?(Hash) ? detail["company"] : {}
        company_slug = presence(company["slug"])
        company_name = presence(company["company_name"])
        company_data = company_slug ? fetch_company(company_slug) : {}
        website = company_data["website"]

        is_vdp = src[:kind] == :vdp || detail["program_type"].to_s.strip.downcase == "vdp"
        offers_bounties, reward_min, reward_max, reward_currency = bounty_info(item, detail, is_vdp)

        name = (detail["title"] || item["title"]).to_s.strip
        name = slug if name.empty?

        managed_by_raw = presence(pick(detail, item, "managed_by_company_name"))
        managed = managed_by_raw.to_s.downcase.start_with?("hacken")

        pid = "hp-#{slug}"
        Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)

        Model.program(
          id: pid,
          platform: "hackenproof",
          name: name,
          program_url: "#{src[:web_prefix]}/#{slug}",
          website: website,
          country_code: Country.derive(domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(domains, website: website),
          offers_bounties: offers_bounties,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          submission_state: derive_submission_state(item, detail),
          managed: managed,
          platform_data: build_platform_data(item, detail, slug, company_slug, company_name, managed_by_raw, company_data)
        )
      end

      def build_platform_data(item, detail, slug, company_slug, company_name, managed_by_raw, company_data)
        {
          "slug" => slug,
          "company_slug" => company_slug,
          "company_name" => company_name,
          "company_twitter_link" => company_data["company_twitter_link"],
          "company_telegram_link" => company_data["company_telegram_link"],
          "company_discord_link" => company_data["company_discord_link"],
          "company_linkedin_link" => company_data["company_linkedin_link"],
          "company_contact_us_link" => company_data["company_contact_us_link"],
          "company_bounty_programs_count" => company_data["company_bounty_programs_count"],
          "company_vdp_programs_count" => company_data["company_vdp_programs_count"],
          "company_submissions" => company_data["company_submissions"],
          "company_tvl" => company_data["company_tvl"],
          "company_kyc" => company_data["company_kyc"],
          "company_max_bounty" => company_data["company_max_bounty"],
          "company_created_at" => company_data["company_created_at"],
          "company_last_program_published_at" => company_data["company_last_program_published_at"],
          "program_type" => presence(pick(detail, item, "program_type")),
          "state" => presence(pick(detail, item, "state")),
          "status_name" => status_name(detail, item),
          "audit_program" => bool_or_nil(pick(detail, item, "audit_program")),
          "deposit" => bool_or_nil(pick(detail, item, "deposit")),
          "hai_reward" => num_or_nil(pick(detail, item, "hai_reward")),
          "hacker_ranks_count" => nonneg_int_or_nil(pick(detail, item, "hacker_ranks_count")),
          "new_program" => bool_or_nil(pick(detail, item, "new_program")),
          "program_of_the_week" => bool_or_nil(pick(detail, item, "program_of_the_week")),
          "logo_url" => normalize_logo_url(pick(detail, item, "logo")),
          "focus_area" => presence(pick(detail, item, "focus_area")),
          "private" => bool_or_nil(pick(detail, item, "private")),
          "managed_by_company_name" => managed_by_raw,
          "kyc_required" => bool_or_nil(pick(detail, item, "kyc_required")),
          "kyc_required_for_payment" => bool_or_nil(pick(detail, item, "kyc_required_for_payment")),
          "poc_required" => bool_or_nil(pick(detail, item, "poc_required")),
          "dual_defence" => bool_or_nil(pick(detail, item, "dual_defence")),
          "submission_cost" => num_or_nil(pick(detail, item, "submission_cost")),
          "min_reputation_points" => num_or_nil(pick(detail, item, "min_reputation_points")),
          "start_date" => normalize_date(pick(detail, item, "start_date")),
          "end_date" => normalize_date(pick(detail, item, "end_date")),
          "published_date" => normalize_date(pick(detail, item, "published_date")),
          "updated_at" => normalize_date(pick(detail, item, "updated_at")),
          "unending_program" => bool_or_nil(pick(detail, item, "unending_program")),
          "total_rewards" => num_or_nil(pick(detail, item, "total_rewards")),
          "rewards" => map_rewards(detail["rewards"]),
          "sla" => map_sla(detail["sla"]),
          "labels" => map_labels(pick(detail, item, "labels")),
          "repo_url" => normalize_website(pick(detail, item, "repo_url")),
          "pool_url" => normalize_website(pick(detail, item, "pool_url")),
          "final_report_url" => normalize_website(pick(detail, item, "final_report_url")),
          "submitted_reports" => nonneg_int_or_nil(pick(detail, item, "submitted_reports")),
          "valid_reports_count" => nonneg_int_or_nil(pick(detail, item, "valid_reports_count")),
          "views_count" => nonneg_int_or_nil(pick(detail, item, "views_count"))
        }
      end

      def pick(detail, item, key)
        return detail[key] if detail.key?(key) && !detail[key].nil?

        item[key]
      end

      def status_name(detail, item)
        detail_status = detail["status"].is_a?(Hash) ? detail["status"]["name"] : nil
        item_status = item["status"].is_a?(Hash) ? item["status"]["name"] : nil
        presence(detail_status) || presence(item_status)
      end

      def map_rewards(raw)
        return nil unless raw.is_a?(Hash)

        {
          "low_min" => num_or_nil(raw["low_min"]),
          "low_max" => num_or_nil(raw["low_max"]),
          "medium_min" => num_or_nil(raw["medium_min"]),
          "medium_max" => num_or_nil(raw["medium_max"]),
          "high_min" => num_or_nil(raw["high_min"]),
          "high_max" => num_or_nil(raw["high_max"]),
          "critical_min" => num_or_nil(raw["critical_min"]),
          "critical_max" => num_or_nil(raw["critical_max"])
        }
      end

      def map_sla(raw)
        return nil unless raw.is_a?(Hash)

        {
          "first_response" => int_or_nil(raw["first_response"]),
          "resolution_time" => int_or_nil(raw["resolution_time"]),
          "time_to_reward" => int_or_nil(raw["time_to_reward"]),
          "time_to_triage" => int_or_nil(raw["time_to_triage"])
        }
      end

      def map_labels(raw)
        return nil unless raw.is_a?(Hash)

        {
          "types" => string_array(raw["types"]),
          "languages" => string_array(raw["languages"]),
          "platforms" => string_array(raw["platforms"]),
          "project_types" => string_array(raw["project_types"])
        }
      end

      def presence(value)
        return nil if value.nil?

        s = value.to_s.strip
        s.empty? ? nil : s
      end

      def bool_or_nil(value)
        [true, false].include?(value) ? value : nil
      end

      def string_array(value)
        Array(value).filter_map { |v| presence(v) }
      end

      def num_or_nil(val)
        return nil if val.nil?

        num = case val
              when Numeric
                val
              when String
                s = val.strip
                return nil if s.empty?

                Float(s, exception: false)
              end
        return nil if num.nil? || (num.is_a?(Float) && !num.finite?)

        num.is_a?(Float) && num == num.truncate ? num.to_i : num
      end

      def int_or_nil(val)
        return val if val.is_a?(Integer)
        return val.to_i if val.is_a?(Float) && val.finite? && val == val.truncate
        return nil unless val.is_a?(String)

        s = val.strip
        s.match?(/\A-?\d+\z/) ? s.to_i : nil
      end

      def nonneg_int_or_nil(val)
        i = int_or_nil(val)
        i && i >= 0 ? i : nil
      end

      def normalize_date(val)
        str = presence(val)
        return nil if str.nil?

        Date.parse(str).strftime("%Y-%m-%d")
      rescue Date::Error, ArgumentError
        nil
      end

      def bounty_info(item, detail, is_vdp)
        return [false, nil, nil, nil] if is_vdp

        r_min = positive_amount(detail["min_bounty"]) || positive_amount(item["min_bounty"])
        r_max = positive_amount(detail["max_bounty"]) || positive_amount(item["max_bounty"])

        if r_max.nil? && detail["rewards"].is_a?(Hash)
          vals = detail["rewards"].values.filter_map { |v| positive_amount(v) }
          unless vals.empty?
            r_max = vals.max
            r_min ||= vals.min
          end
        end

        currency = (r_min || r_max) ? "USD" : nil
        [true, r_min, r_max, currency]
      end

      def excluded_program?(item, detail = nil)
        src = detail || item
        state = (detail&.dig("state") || item["state"]).to_s.strip.downcase
        status_name = (detail&.dig("status", "name") || item.dig("status", "name")).to_s.strip.downcase
        ptype = (detail&.dig("program_type") || item["program_type"]).to_s.strip.downcase
        archived = src["archived"] == true || item["archived"] == true

        archived ||
          EXCLUDED_STATES.include?(state) ||
          EXCLUDED_STATES.include?(status_name) ||
          EXCLUDED_TYPES.include?(ptype)
      end

      def derive_submission_state(item, detail)
        is_private = detail["private"].nil? ? item["private"] : detail["private"]
        return "invite_only" if is_private

        state = (detail["state"] || item["state"]).to_s.strip.downcase
        status_name = (detail.dig("status", "name") || item.dig("status", "name")).to_s.strip.downcase

        return "paused" if state == "paused" || status_name == "paused"

        "open"
      end

      # The company payload is already fetched for the website; keep its
      # structured metadata instead of discarding it. A 404 company yields
      # an empty hash, so every company_* field (and website) is null.
      def fetch_company(company_slug)
        return @companies[company_slug] if @companies.key?(company_slug)

        url = "#{BASE_URL}/companies/#{URI.encode_www_form_component(company_slug)}"
        body, status = fetch(url)
        if status == 404
          @companies[company_slug] = {}
          return {}
        end
        raise "fetch company #{company_slug}: status #{status}" unless status == 200

        data = JSON.parse(body)
        raise "unexpected company payload for #{company_slug}" unless data.is_a?(Hash)

        @companies[company_slug] = {
          "website" => normalize_website(data["website_link"]),
          "company_twitter_link" => normalize_website(data["twitter_link"]),
          "company_telegram_link" => normalize_website(data["telegram_link"]),
          "company_discord_link" => normalize_website(data["discord_link"]),
          "company_linkedin_link" => normalize_website(data["linkedin_link"]),
          "company_contact_us_link" => normalize_website(data["contact_us_link"]),
          "company_bounty_programs_count" => nonneg_int_or_nil(data["bounty_programs_count"]),
          "company_vdp_programs_count" => nonneg_int_or_nil(data["vdp_programs_count"]),
          "company_submissions" => nonneg_int_or_nil(data["submissions"]),
          "company_tvl" => num_or_nil(data["tvl"]),
          "company_kyc" => bool_or_nil(data["kyc"]),
          "company_max_bounty" => num_or_nil(data["max_bounty"]),
          "company_created_at" => normalize_date(data["created_at"]),
          "company_last_program_published_at" => normalize_date(data["last_program_published_at"])
        }
      end

      def normalize_logo_url(raw)
        val = presence(raw)
        return nil if val.nil?

        unless val.match?(%r{\Ahttps?://}i)
          val = "https://hackenproof.com/#{val.sub(%r{\A/+}, '')}"
        end
        normalize_website(val)
      end

      def normalize_website(raw)
        val = raw.to_s.strip
        return nil if val.empty? || val.match?(/\s/)

        val = "https://#{val}" unless val.match?(%r{\Ahttps?://}i)
        uri = URI.parse(val)
        return nil unless %w[http https].include?(uri.scheme&.downcase)
        return nil if uri.userinfo && !uri.userinfo.empty?

        host = uri.host.to_s
        return nil if host.empty? || !host.include?(".")

        val
      rescue URI::InvalidURIError
        nil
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

      def fetch(url)
        resp = @http.get(url, headers: { "Accept" => "application/json" })
        [resp.body, resp.status]
      end
    end

    VdpAtlasScraper::Platforms.register(Hackenproof)
  end
end
