# frozen_string_literal: true

require "time"

module VdpAtlasScraper
  module Platforms
    # HackerOne (Platform): programs officially listed on HackerOne with
    # open or paused submission state, whether or not HackerOne manages
    # triage (excluding disabled, sandboxed, soft-launched, and external
    # directory profiles, which are not official program listings).
    class HackerOnePlatform
      include VdpAtlasScraper::HackerOneBase

      DIRECTORY_QUERY = <<~GRAPHQL
        query($after: String) {
          teams(first: 50, after: $after, secure_order_by: {started_accepting_at: {_direction: DESC}}, where: {
            _and: [
              { _or: [{ submission_state: { _eq: open } }, { submission_state: { _eq: paused } }] },
              { _not: { external_program: {} } },
              { state: { _neq: sandboxed } },
              { state: { _neq: soft_launched } }
            ]
          }) {
            pageInfo { endCursor, hasNextPage },
            nodes {
              handle, id, name, offers_bounties, submission_state, state, triage_active, url, website,
              base_bounty, currency,
              started_accepting_at, launched_at,
              response_efficiency_percentage, response_efficiency_indicator,
              resolved_report_count, allows_bounty_splitting,
              allows_private_disclosure, offers_swag,
              top_bounty_lower_amount, top_bounty_upper_amount,
              minimum_bounty_table_value, maximum_bounty_table_value,
              profile_picture(size: medium),
              external_program { id },
              bounty_table {
                use_range, updated_at,
                bounty_table_rows {
                  nodes {
                    id, low_minimum, low, medium_minimum, medium,
                    high_minimum, high, critical_minimum, critical
                  }
                }
              }
            }
          }
        }
      GRAPHQL

      PROGRAM_QUERY = <<~GRAPHQL
        query($handle: String!, $after: String) {
          team(handle: $handle) {
            structured_scopes(first: 100, after: $after, archived: false) {
              pageInfo { endCursor, hasNextPage },
              nodes {
                id, asset_identifier, asset_type, eligible_for_bounty, eligible_for_submission,
                max_severity, confidentiality_requirement, integrity_requirement,
                availability_requirement, created_at, updated_at
              }
            }
          }
        }
      GRAPHQL

      ALLOWED_STATES = %w[open paused].freeze
      EXCLUDED_TEAM_STATES = %w[sandboxed soft_launched].freeze

      attr_reader :scopes_by_id

      def self.platform_name
        "hackerone-platform"
      end

      def self.schema_version
        3
      end

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        new_session
        teams = fetch_directory(DIRECTORY_QUERY)
        raise "hackerone-platform: no programs found" if teams.empty?

        programs = []
        seen_pids = {}

        teams.each do |t|
          next unless t.is_a?(Hash)
          next unless t["external_program"].nil?
          next if EXCLUDED_TEAM_STATES.include?(t["state"].to_s.strip.downcase)

          sub_state = t["submission_state"].to_s.strip.downcase
          next unless ALLOWED_STATES.include?(sub_state)

          handle = t["handle"].to_s.strip
          next if handle.empty?

          gid_num = numeric_gid(t["id"])
          pid = gid_num.positive? ? "h1-platform-#{gid_num}" : Model.slugify("h1-platform-#{handle}")
          next if seen_pids[pid]

          begin
            in_scope, out_scope = scopes(handle)
          rescue StandardError => e
            @failed_ids << pid
            warn "hackerone-platform: skipping #{handle}: #{e.class}: #{e.message}"
            next
          end

          seen_pids[pid] = true
          website = normalize_http_url(t["website"])
          domains = in_scope.map { |a| a["target"] }
          r_min, r_max, r_curr = extract_rewards(t)
          program_url = normalize_http_url(t["url"]) || "https://hackerone.com/#{handle}"
          Model.record_scope(@scopes_by_id, pid, in_scope, out_scope, has_reward_max: !r_max.nil?)

          programs << Model.program(
            id: pid,
            platform: self.class.platform_name,
            name: t["name"].to_s.strip.empty? ? handle : t["name"].to_s.strip,
            program_url: program_url,
            website: website,
            country_code: Country.derive(domains, website: website),
            country_basis: "domain",
            org_type: OrgType.derive(domains, website: website),
            offers_bounties: t["offers_bounties"],
            reward_min: r_min,
            reward_max: r_max,
            reward_currency: r_curr,
            safe_harbor: "unknown",
            scope_in_count: in_scope.length,
            scope_out_count: out_scope.length,
            submission_state: sub_state,
            managed: t["triage_active"],
            platform_data: build_platform_data(t, handle, gid_num)
          )

          break if limit.positive? && programs.length >= limit
        end

        programs
      end

      private

      def build_platform_data(team, handle, gid_num)
        native_id = decode_id(team["id"], gid_num)
        curr = presence(team["currency"])&.upcase
        bt = team["bounty_table"].is_a?(Hash) ? team["bounty_table"] : {}
        rows = bt.dig("bounty_table_rows", "nodes") || []
        bounty_table = rows.filter_map do |row|
          next unless row.is_a?(Hash)

          {
            "id" => decode_id(row["id"]),
            "low_minimum" => normalize_number(row["low_minimum"]),
            "low" => normalize_number(row["low"]),
            "medium_minimum" => normalize_number(row["medium_minimum"]),
            "medium" => normalize_number(row["medium"]),
            "high_minimum" => normalize_number(row["high_minimum"]),
            "high" => normalize_number(row["high"]),
            "critical_minimum" => normalize_number(row["critical_minimum"]),
            "critical" => normalize_number(row["critical"])
          }
        end

        {
          "handle" => handle,
          "native_id" => native_id,
          "team_state" => presence(team["state"]),
          "triage_active" => bool_or_nil(team["triage_active"]),
          "base_bounty" => normalize_number(team["base_bounty"]),
          "currency" => curr,
          "started_accepting_at" => normalize_iso_utc(team["started_accepting_at"]),
          "launched_at" => normalize_iso_utc(team["launched_at"]),
          "response_efficiency_percentage" => nonneg_int_or_nil(team["response_efficiency_percentage"]),
          "response_efficiency_indicator" => presence(team["response_efficiency_indicator"]),
          "resolved_report_count" => nonneg_int_or_nil(team["resolved_report_count"]),
          "allows_bounty_splitting" => bool_or_nil(team["allows_bounty_splitting"]),
          "allows_private_disclosure" => bool_or_nil(team["allows_private_disclosure"]),
          "offers_swag" => bool_or_nil(team["offers_swag"]),
          "top_bounty_lower_amount" => normalize_number(team["top_bounty_lower_amount"]),
          "top_bounty_upper_amount" => normalize_number(team["top_bounty_upper_amount"]),
          "minimum_bounty_table_value" => normalize_number(team["minimum_bounty_table_value"]),
          "maximum_bounty_table_value" => normalize_number(team["maximum_bounty_table_value"]),
          "bounty_table_use_range" => bool_or_nil(bt["use_range"]),
          "bounty_table_updated_at" => normalize_iso_utc(bt["updated_at"]),
          "logo_url" => normalize_http_url(team["profile_picture"]),
          "bounty_table" => bounty_table
        }
      end

      def decode_id(raw_gid, precomputed = nil)
        gid_num = precomputed.nil? ? numeric_gid(raw_gid) : precomputed
        return gid_num.to_s if gid_num.positive?

        presence(raw_gid)
      end

      def presence(val)
        s = val.to_s.strip
        s.empty? ? nil : s
      end

      def bool_or_nil(val)
        [true, false].include?(val) ? val : nil
      end

      def nonneg_int_or_nil(val)
        return nil unless val.is_a?(Numeric)
        return nil if val.is_a?(Float) && !val.finite?

        n = val.to_i
        n.negative? ? nil : n
      end

      def normalize_iso_utc(val)
        str = presence(val)
        return nil if str.nil?

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      def normalize_number(val)
        return nil unless val.is_a?(Numeric)
        return val.to_i if val.is_a?(Float) && val.finite? && val == val.truncate

        val
      end

      def extract_rewards(team)
        vals = []
        base = team["base_bounty"]
        vals << base if base.is_a?(Numeric) && base.positive?

        rows = team.dig("bounty_table", "bounty_table_rows", "nodes") || []
        rows.each do |row|
          next unless row.is_a?(Hash)

          %w[low_minimum low medium_minimum medium high_minimum high critical_minimum critical].each do |tier|
            v = row[tier]
            vals << v if v.is_a?(Numeric) && v.positive?
          end
        end

        return [nil, nil, nil] if vals.empty?

        curr = team["currency"].to_s.strip.upcase
        curr = "USD" if curr.empty?
        [vals.min, vals.max, curr]
      end

      def scopes(handle)
        in_scope = []
        out_scope = []
        seen = {}
        seen_cursors = {}
        after = nil
        loop do
          data = graphql(PROGRAM_QUERY, { "handle" => handle, "after" => after })
          team = data["team"]
          raise "#{self.class.platform_name}: structured_scopes(#{handle}): missing team" unless team.is_a?(Hash)

          nodes, next_cursor = validate_connection_page!(
            team["structured_scopes"],
            seen_cursors: seen_cursors,
            context: "structured_scopes(#{handle})"
          )
          nodes.each do |n|
            next unless n.is_a?(Hash)

            target = n["asset_identifier"].to_s.strip
            type = n["asset_type"].to_s.downcase.strip
            next if target.empty? || type.empty?

            asset = Model.asset(
              target,
              type,
              eligible_for_bounty: bool_or_nil(n["eligible_for_bounty"]),
              id: decode_id(n["id"]),
              max_severity: presence(n["max_severity"]),
              confidentiality_requirement: presence(n["confidentiality_requirement"]),
              integrity_requirement: presence(n["integrity_requirement"]),
              availability_requirement: presence(n["availability_requirement"]),
              created_at: normalize_iso_utc(n["created_at"]),
              updated_at: normalize_iso_utc(n["updated_at"])
            )
            key = [asset["target"], asset["type"]]
            next if seen[key]

            seen[key] = true
            if n["eligible_for_submission"]
              in_scope << asset
            else
              out_scope << asset
            end
          end
          break if next_cursor.nil?

          after = next_cursor
        end
        sort_assets(in_scope)
        sort_assets(out_scope)
        [in_scope, out_scope]
      end

      def sort_assets(assets)
        assets.sort! do |a, b|
          cmp = a["target"].to_s <=> b["target"].to_s
          cmp.zero? ? (a["type"].to_s <=> b["type"].to_s) : cmp
        end
      end
    end

    register(HackerOnePlatform)
  end
end
