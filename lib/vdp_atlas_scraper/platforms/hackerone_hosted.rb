# frozen_string_literal: true

module VdpAtlasScraper
  module Platforms
    # HackerOne (Hosted): programs genuinely hosted on HackerOne with
    # open or paused submission state (excluding disabled, sandboxed,
    # soft-launched, and external directory profiles).
    class HackerOneHosted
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
              external_program { id },
              bounty_table {
                bounty_table_rows {
                  nodes { low, medium, high, critical }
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
                asset_identifier, asset_type, eligible_for_bounty, eligible_for_submission
              }
            }
          }
        }
      GRAPHQL

      ALLOWED_STATES = %w[open paused].freeze
      EXCLUDED_TEAM_STATES = %w[sandboxed soft_launched].freeze

      attr_reader :scopes_by_id

      def self.platform_name
        "hackerone-hosted"
      end

      def self.schema_version
        2
      end

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        new_session
        teams = fetch_directory(DIRECTORY_QUERY)
        raise "hackerone-hosted: no programs found" if teams.empty?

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
          pid = gid_num.positive? ? "h1-hosted-#{gid_num}" : Model.slugify("h1-hosted-#{handle}")
          next if seen_pids[pid]

          begin
            in_scope, out_scope = scopes(handle)
          rescue StandardError => e
            @failed_ids << pid
            warn "hackerone-hosted: skipping #{handle}: #{e.class}: #{e.message}"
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
        native_id = gid_num.positive? ? gid_num.to_s : (team["id"].to_s.strip.empty? ? nil : team["id"].to_s.strip)
        team_state = team["state"].to_s.strip
        team_state = nil if team_state.empty?
        triage = team["triage_active"]
        triage = nil unless [true, false].include?(triage)
        base = normalize_number(team["base_bounty"])

        rows = team.dig("bounty_table", "bounty_table_rows", "nodes") || []
        bounty_table = rows.filter_map do |row|
          next unless row.is_a?(Hash)

          {
            "low" => normalize_number(row["low"]),
            "medium" => normalize_number(row["medium"]),
            "high" => normalize_number(row["high"]),
            "critical" => normalize_number(row["critical"])
          }
        end

        {
          "handle" => handle,
          "native_id" => native_id,
          "team_state" => team_state,
          "triage_active" => triage,
          "base_bounty" => base,
          "bounty_table" => bounty_table
        }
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

          %w[low medium high critical].each do |tier|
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

            efb = n["eligible_for_bounty"]
            efb = nil unless [true, false].include?(efb)
            asset = Model.asset(target, type, eligible_for_bounty: efb)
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

    register(HackerOneHosted)
  end
end
