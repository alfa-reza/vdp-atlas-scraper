# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # YesWeHack scrapes public programs from api.yeswehack.com.
    class YesWeHack
      REWARD_GRID_KEYS = %w[default very_low low medium high critical].freeze
      REWARD_GRID_COLS = %w[bounty_low bounty_medium bounty_high bounty_critical].freeze

      def self.platform_name
        "yeswehack"
      end

      def self.schema_version
        3
      end

      attr_reader :failed_ids, :scopes_by_id

      # Fetches every public program, stopping after the last page
      # (items shorter than results_per_page) or after limit programs
      # when limit > 0.
      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @http = HttpClient.new
        programs = []

        page = 1
        loop do
          url = "https://api.yeswehack.com/programs?page=#{page}"
          begin
            body, status = fetch(url)
          rescue StandardError => e
            raise "yeswehack: fetch programs page #{page}: #{e.message}"
          end
          raise "yeswehack: fetch programs page #{page}: status #{status}" unless status == 200

          begin
            dir = JSON.parse(body)
          rescue JSON::ParserError => e
            raise "yeswehack: decode programs page #{page}: #{e.message}"
          end

          items = dir["items"] || []
          items.each do |item|
            next if item["disabled"] == true

            slug = item["slug"].to_s.strip
            next if slug.empty?

            detail = begin
              fetch_detail(slug)
            rescue StandardError => e
              @failed_ids << Model.slugify("ywh-#{slug}")
              warn "yeswehack: skipping #{slug}: #{e.class}: #{e.message}"
              next
            end
            next if detail["disabled"] == true

            submission_state = "open"
            reward_min = positive_or_nil(item["bounty_reward_min"])
            reward_max = positive_or_nil(item["bounty_reward_max"])
            bu = detail["business_unit"].is_a?(Hash) ? detail["business_unit"] : {}
            bu_currency = bu["currency"].to_s.strip.upcase
            bu_currency = nil if bu_currency.empty?
            reward_currency =
              if reward_min.nil? && reward_max.nil?
                nil
              else
                bu_currency || "EUR"
              end

            domains = []
            scope_in = []
            (detail["scopes"] || []).each do |s|
              next unless s.is_a?(Hash)

              target = s["scope"].to_s.strip
              next if target.empty?

              stype = s["scope_type"].to_s.strip.downcase
              stype = "other" if stype.empty?
              scope_in << Model.asset(
                target,
                stype,
                scope_type_name: presence(s["scope_type_name"]),
                asset_value: presence(s["asset_value"])
              )
              domains << target
            end
            scope_out = []
            (detail["out_of_scope"] || []).each do |s|
              target = s.to_s.strip
              next if target.empty?

              scope_out << Model.asset(
                target,
                "other",
                scope_type_name: nil,
                asset_value: nil
              )
            end

            scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
            scope_out.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }

            pid = Model.slugify("ywh-#{slug}")
            Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)

            platform_cc = presence(item["country"])&.upcase
            if platform_cc && Country::VALID_CODES[platform_cc]
              country_code = platform_cc
              country_basis = "platform"
            else
              country_code = Country.derive(domains)
              country_basis = "domain"
            end

            bounty_flag = prefer_bool(detail["bounty"], item["bounty"])
            vdp_flag = prefer_bool(detail["vdp"], item["vdp"])
            offers_bounties = bounty_flag.nil? ? positive?(item["bounty_reward_max"]) : bounty_flag

            program = Model.program(
              id: "ywh-#{slug}",
              platform: "yeswehack",
              name: item["title"].to_s,
              program_url: "https://yeswehack.com/programs/#{slug}",
              website: nil,
              country_code: country_code,
              country_basis: country_basis,
              org_type: OrgType.derive(domains),
              offers_bounties: offers_bounties,
              reward_min: reward_min,
              reward_max: reward_max,
              reward_currency: reward_currency,
              safe_harbor: "unknown",
              scope_in_count: scope_in.length,
              scope_out_count: scope_out.length,
              submission_state: submission_state,
              managed: item["managed"],
              platform_data: {
                "slug" => slug,
                "business_unit_name" => presence(bu["name"]),
                "business_unit_slug" => presence(bu["slug"]),
                "business_unit_currency" => bu_currency,
                "country" => presence(item["country"]),
                "activity_area" => presence(item["activity_area"]),
                "bounty" => bounty_flag,
                "vdp" => vdp_flag,
                "program_type" => presence(item["type"] || detail["type"]),
                "gift" => bool_or_nil(detail["gift"]),
                "hall_of_fame" => bool_or_nil(detail["hall_of_fame"]),
                "last_update_at" => normalize_iso_utc(detail["last_update_at"] || item["last_update_at"]),
                "average_first_response_time" => nonneg_num_or_nil(
                  item["average_first_response_time"].nil? ? detail.dig("stats", "average_first_time_response") : item["average_first_response_time"]
                ),
                "supported_languages" => string_list(detail["supported_languages"]),
                "hunter_audience" => presence(item["hunter_audience"] || detail["hunter_audience"]),
                "report_collaboration_active" => prefer_bool(detail["report_collaboration_active"], item["report_collaboration_active"]),
                "report_count_per_scope" => bool_or_nil(detail["report_count_per_scope"]),
                "report_submission_cost" => nonneg_int_or_nil(detail["report_submission_cost"].nil? ? item["report_submission_cost"] : detail["report_submission_cost"]),
                "scopes_count" => nonneg_int_or_nil(detail["scopes_count"].nil? ? item["scopes_count"] : detail["scopes_count"]),
                "systemic_issue_rule_enabled" => bool_or_nil(detail["systemic_issue_rule_enabled"]),
                "leakage_rule_enabled" => bool_or_nil(detail["leakage_rule_enabled"]),
                "user_agent" => presence(detail["user_agent"]),
                "qualifying_vulnerabilities" => string_list(detail["qualifying_vulnerability"]),
                "non_qualifying_vulnerabilities" => string_list(detail["non_qualifying_vulnerability"]),
                "logo_url" => normalize_http_url(detail.dig("thumbnail", "url") || item.dig("thumbnail", "url")),
                "stats" => build_stats(detail["stats"]),
                "reward_grid" => build_reward_grid(detail)
              }
            )

            programs << program
            return programs if limit.positive? && programs.length >= limit
          end

          results_per_page = (dir["pagination"] || {})["results_per_page"]
          break if results_per_page.nil? || results_per_page <= 0 || items.length < results_per_page

          page += 1
        end
        programs
      end

      private

      def build_stats(raw)
        return nil unless raw.is_a?(Hash)

        {
          "average_first_time_response" => nonneg_num_or_nil(raw["average_first_time_response"]),
          "average_reward" => nonneg_num_or_nil(raw["average_reward"]),
          "max_reward" => nonneg_num_or_nil(raw["max_reward"]),
          "total_reports" => nonneg_int_or_nil(raw["total_reports"]),
          "total_reports_current_month" => nonneg_int_or_nil(raw["total_reports_current_month"]),
          "total_reports_last24_hours" => nonneg_int_or_nil(raw["total_reports_last24_hours"]),
          "total_reports_last7_days" => nonneg_int_or_nil(raw["total_reports_last7_days"])
        }
      end

      def build_reward_grid(detail)
        any_present = REWARD_GRID_KEYS.any? { |k| detail["reward_grid_#{k}"].is_a?(Hash) }
        return nil unless any_present

        grid = {}
        REWARD_GRID_KEYS.each do |k|
          row = detail["reward_grid_#{k}"]
          if row.is_a?(Hash)
            grid[k] = REWARD_GRID_COLS.each_with_object({}) do |col, out|
              out[col] = num_or_nil(row[col])
            end
          else
            grid[k] = nil
          end
        end
        grid
      end

      def positive?(value)
        !value.nil? && value.is_a?(Numeric) && value.positive?
      end

      def positive_or_nil(value)
        positive?(value) ? value : nil
      end

      def num_or_nil(value)
        return nil unless value.is_a?(Numeric)
        return value.to_i if value.is_a?(Float) && value.finite? && value == value.truncate

        value
      end

      def nonneg_num_or_nil(value)
        n = num_or_nil(value)
        return nil if n.nil? || n.negative?

        n
      end

      def nonneg_int_or_nil(value)
        return nil unless value.is_a?(Numeric)
        return nil if value.is_a?(Float) && !value.finite?

        n = value.to_i
        n.negative? ? nil : n
      end

      def presence(value)
        s = value.to_s.strip
        s.empty? ? nil : s
      end

      def string_list(value)
        return [] unless value.is_a?(Array)

        value.filter_map { |v| presence(v) }
      end

      def bool_or_nil(value)
        [true, false].include?(value) ? value : nil
      end

      def prefer_bool(primary, fallback)
        return primary if [true, false].include?(primary)
        return fallback if [true, false].include?(fallback)

        nil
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

      def normalize_iso_utc(val)
        str = val.to_s.strip
        return nil if str.empty?

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      # GETs and decodes one program's scopes document.
      def fetch_detail(slug)
        url = "https://api.yeswehack.com/programs/#{URI.encode_www_form_component(slug)}"
        begin
          body, status = fetch(url)
        rescue StandardError => e
          raise "yeswehack: fetch program #{slug.inspect}: #{e.message}"
        end
        raise "yeswehack: fetch program #{slug.inspect}: status #{status}" unless status == 200

        begin
          JSON.parse(body)
        rescue JSON::ParserError => e
          raise "yeswehack: decode program #{slug.inspect}: #{e.message}"
        end
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url)
        resp = @http.get(url, headers: { "Accept" => "application/json" })
        [resp.body, resp.status]
      end
    end

    VdpAtlasScraper::Platforms.register(YesWeHack)
  end
end
