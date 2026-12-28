# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Intigriti: enumerates public programs via the Algolia
    # programs_prod index, then fetches each program's public scope.
    class Intigriti
      def self.platform_name
        "intigriti"
      end

      def self.schema_version
        2
      end

      ALGOLIA_URL = "https://aazuksyar4-dsn.algolia.net/1/indexes/*/queries"
      ALGOLIA_API_KEY = "70d8a3400477311f27ce002ec953aeb0"
      ALGOLIA_APP_ID = "AAZUKSYAR4"

      STATUS_NAMES = ["_", "wizard", "draft", "open", "suspended", "closing", "closed", "archived"].freeze
      CONFIDENTIALITY_NAMES = ["_", "inviteonly", "application", "registered", "public"].freeze
      TYPE_NAMES = ["_", "url", "android", "ios", "iprange", "device", "other", "wildcard"].freeze
      TIER_NAMES = ["", "No Bounty", "Tier 3", "Tier 2", "Tier 1", "Out of scope"].freeze

      attr_reader :failed_ids, :scopes_by_id

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        http = HttpClient.new

        hits = fetch_algolia_programs(http)

        programs = []
        hits.each do |h|
          status_name = status_name_of(h["status"])
          conf_name = conf_name_of(h["confidentialityLevel"])
          # Keep only confidentiality public, status open, tacRequired
          # false, and twoFactorRequired false.
          next unless conf_name == "public" && status_name == "open" &&
                      !h["tacRequired"] && !h["twoFactorRequired"]

          prog = begin
            build_program(http, h)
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

      private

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
        collection = sp["assetsCollection"] || []
        latest = nil
        collection.each do |e|
          next unless e.is_a?(Hash)

          if latest.nil? || (e["createdAt"].to_i > latest["createdAt"].to_i)
            latest = e
          end
        end
        latest ||= {}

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
              aa = map_asset(a, bounty_tier: tier.empty? ? nil : tier)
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
            aa = map_single_asset(ag, bounty_tier: tier.empty? ? nil : tier)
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
        tac_req = [true, false].include?(h["tacRequired"]) ? h["tacRequired"] : nil
        tfa_req = [true, false].include?(h["twoFactorRequired"]) ? h["twoFactorRequired"] : nil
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
          safe_harbor: "unknown",
          submission_state: "open",
          managed: false,
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          platform_data: {
            "company_handle" => company_handle,
            "handle" => handle,
            "native_id" => native_id,
            "status" => status_name,
            "confidentiality_level" => conf_name,
            "tac_required" => tac_req,
            "two_factor_required" => tfa_req,
            "min_bounty_currency" => min_cur,
            "scope_updated_at" => scope_updated_at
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

      def map_asset(a, bounty_tier: nil)
        tname = type_name_of(a["typeId"].to_i).strip
        return nil if tname.empty? || tname == "_"

        target = a["name"].to_s.strip
        return nil if target.empty?

        Model.asset(target, tname, bounty_tier: bounty_tier)
      end

      def map_single_asset(ag, bounty_tier: nil)
        tid = ag["typeId"].to_i
        tid = 6 if tid.zero? # fallback "other"
        tname = type_name_of(tid)
        tname = "other" if tname.empty? || tname == "_"
        name = ag["name"].to_s
        name = ag["description"].to_s if name.empty?
        name = name.strip
        return nil if name.empty?

        Model.asset(name, tname, bounty_tier: bounty_tier)
      end

      def bounty_value(bounty)
        v = bounty.is_a?(Hash) ? bounty["value"] : nil
        return 0 unless v.is_a?(Numeric)

        # Emit whole-number rewards as integers without a trailing ".0".
        if v.is_a?(Float) && v.finite? && v == v.trunc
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
        return "" if id.to_i.negative? || id.to_i >= TIER_NAMES.length

        TIER_NAMES[id.to_i]
      end

      def host_of_asset_name(name)
        Country.host_of(name)
      end

      # Equivalent of Go's url.PathEscape (encodePathSegment): alphanumerics
      # and -_.~ pass through, as do $ & + : = @; / ; , ? and everything
      # else is %-escaped.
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
