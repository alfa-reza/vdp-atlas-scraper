# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Immunefi: scrapes public bug bounty programs from its public
    # JSON catalog (single request, no authentication).
    class Immunefi
      def self.platform_name
        "immunefi"
      end

      def self.schema_version
        2
      end

      CATALOG_URL = "https://immunefi.com/public-api/bounties.json"

      attr_reader :scopes_by_id

      def scrape(limit: 0)
        @scopes_by_id = {}
        http = HttpClient.new
        catalog = http.get_json(CATALOG_URL)
        raise "immunefi: catalog response is not an array" unless catalog.is_a?(Array)

        programs = []
        now = Time.now.utc
        catalog.each do |p|
          next unless p.is_a?(Hash)

          slug = p["slug"].to_s.strip
          project = p["project"].to_s.strip
          next if slug.empty? || project.empty?

          end_date_raw = p["endDate"].to_s
          unless end_date_raw.empty?
            begin
              end_time = Time.parse(end_date_raw)
              next if end_time < now
            rescue ArgumentError
              # Ignore unparseable dates (only skip when parsed end date is before now).
            end
          end

          scope_in = []
          targets = []
          Array(p["assets"]).each do |a|
            next unless a.is_a?(Hash)

            asset_url = a["url"].to_s
            next if asset_url.empty?

            t = a["type"].to_s
            t = "other" if t.empty?
            scope_in << Model.asset(asset_url, t, is_primacy_of_impact: bool_or_nil(a["isPrimacyOfImpact"]))
            targets << asset_url
          end
          scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }

          website = nil
          if p["websiteUrl"].to_s != ""
            website = p["websiteUrl"].to_s
            targets << website
          end

          state = if p["inviteOnly"]
                    "invite_only"
                  elsif p["isPaused"]
                    "paused"
                  else
                    "open"
                  end

          max_bounty = p["maxBounty"].is_a?(Numeric) ? p["maxBounty"] : 0
          max_bounty = max_bounty.to_i if max_bounty.is_a?(Float) && max_bounty.finite? && max_bounty == max_bounty.truncate
          reward_max = nil
          currency = nil
          if max_bounty.positive?
            reward_max = max_bounty
            currency = "USD"
          end

          pid = "im-#{slug}"
          Model.record_scope(@scopes_by_id, pid, scope_in, [], has_reward_max: !reward_max.nil?)

          programs << Model.program(
            id: pid,
            platform: "immunefi",
            name: project,
            program_url: "https://immunefi.com/bug-bounty/#{slug}/information/",
            website: website,
            country_code: Country.derive(targets, website: website),
            country_basis: "domain",
            org_type: OrgType.derive(targets, website: website),
            offers_bounties: max_bounty.positive?,
            reward_min: nil,
            reward_max: reward_max,
            reward_currency: currency,
            safe_harbor: "unknown",
            submission_state: state,
            managed: true,
            scope_in_count: scope_in.length,
            scope_out_count: nil,
            platform_data: build_platform_data(p, slug)
          )
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def build_platform_data(p, slug)
        {
          "slug" => slug,
          "launch_date" => normalize_iso_utc(p["launchDate"]),
          "end_date" => normalize_iso_utc(p["endDate"]),
          "updated_date" => normalize_iso_utc(p["updatedDate"]),
          "paused_at" => normalize_iso_utc(p["pausedAt"]),
          "evaluation_end_date" => normalize_iso_utc(p["evaluationEndDate"]),
          "kyc" => bool_or_nil(p["kyc"]),
          "invite_only" => bool_or_nil(p["inviteOnly"]),
          "is_paused" => bool_or_nil(p["isPaused"]),
          "hide_assets_in_scope" => bool_or_nil(p["hideAssetsInScope"]),
          "ecosystem" => string_array(p["ecosystem"]),
          "product_type" => string_array(p["productType"]),
          "program_type" => string_array(p["programType"]),
          "project_type" => string_array(p["projectType"]),
          "rewards_token" => presence(p["rewardsToken"]),
          "github_url" => normalize_url(p["githubUrl"]),
          "language" => string_array(p["language"]),
          "features" => string_array(p["features"]),
          "immunefi_standard" => bool_or_nil(p["immunefiStandard"]),
          "responsible_publication_category" => presence(p["responsiblePublicationCategory"]),
          "ten_percent_economic_rule" => bool_or_nil(p["tenPercentEconomicRule"]),
          "rewards" => map_rewards(p["rewards"])
        }
      end

      def map_rewards(raw)
        Array(raw).filter_map do |r|
          next unless r.is_a?(Hash)

          {
            "severity" => presence(r["severity"]),
            "asset_type" => presence(r["assetType"]),
            "reward_model" => presence(r["rewardModel"]),
            "min_reward" => num_or_nil(r["minReward"]),
            "max_reward" => num_or_nil(r["maxReward"]),
            "fixed_reward" => num_or_nil(r["fixedReward"]),
            "other_impact_max_reward" => num_or_nil(r["otherImpactMaxReward"]),
            "reward_calculation_percentage" => num_or_nil(r["rewardCalculationPercentage"]),
            "poc_required" => bool_or_nil(r["pocRequired"]),
            "primacy" => presence(r["primacy"]),
            "level" => presence(r["level"]),
            "payout" => presence(r["payout"])
          }
        end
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

      def string_array(value)
        Array(value).filter_map { |v| presence(v) }
      end

      def normalize_iso_utc(val)
        str = presence(val)
        return nil if str.nil?

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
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
    end

    VdpAtlasScraper::Platforms.register(Immunefi)
  end
end
