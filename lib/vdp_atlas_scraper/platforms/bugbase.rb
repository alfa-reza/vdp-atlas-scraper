# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Scrapes public programs from bugbase.ai using structured Next.js RSC
    # JSON payloads and the public get-program-assets endpoint.
    # Discovery stays scoped to the SSR /programs listing (20 programs) because
    # later pages of /api/hacktivity contain placeholder/test submissions.
    class Bugbase
      def self.platform_name
        "bugbase"
      end

      def self.schema_version
        2
      end

      PROGRAM_JSON_RE = /\{"_id"\s*:\s*"/
      DETAIL_JSON_RE = /\{"data"\s*:\s*\{"pid"\s*:\s*"/
      RSC_CHUNK_RE = /self\.__next_f\.push\(\[1\s*,\s*"((?:[^"\\]|\\.)*)"\]\)/
      LIST_URL = "https://bugbase.ai/programs"
      ASSETS_API_BASE = "https://bugbase.ai/api/hacktivity/get-program-assets"
      ASSETS_PER_PAGE = 100
      MAX_ASSET_PAGES = 50
      TIER_KEYS = %w[low medium high critical].freeze

      attr_reader :failed_ids, :scopes_by_id

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @http = HttpClient.new
        programs = []
        seen_ids = {}

        body, status = begin
          fetch(LIST_URL)
        rescue StandardError => e
          raise "bugbase: fetch programs list: #{e.message}"
        end
        raise "bugbase: fetch programs list: status #{status}" unless status == 200

        blob = begin
          rsc_blob(body)
        rescue StandardError => e
          raise "bugbase: parse programs list blob: #{e.message}"
        end

        find_program_objects(blob).each do |raw|
          list_obj = parse_json_object(raw)
          next unless list_obj

          prog, ok = normalize_list_program(list_obj)
          next unless ok

          id = if prog[:username].empty?
                 "bugbase-#{prog[:native_id]}"
               else
                 "bugbase-#{prog[:username]}"
               end
          norm_id = Model.slugify(id)
          next if seen_ids[norm_id]

          seen_ids[norm_id] = true

          program = begin
            build_program(prog, id)
          rescue StandardError => e
            @failed_ids << norm_id
            warn "bugbase: skipping #{prog[:username]}: #{e.class}: #{e.message}"
            next
          end
          programs << program
          return programs if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def normalize_list_program(obj)
        native_id = presence(obj["_id"])
        name = presence(obj["programName"])
        username = presence(obj["programUsername"])
        program_type = presence(obj["programType"])
        return [nil, false] if native_id.nil? || name.nil? || username.nil? || program_type.nil?
        return [nil, false] if obj["isPrivate"] == true

        [
          {
            native_id: native_id,
            name: name,
            username: username,
            program_type: program_type,
            raw: obj
          },
          true
        ]
      end

      def build_program(prog, id)
        username = prog[:username]
        list_obj = prog[:raw]
        detail_url = "https://bugbase.ai/programs/#{URI.encode_www_form_component(username)}"

        detail_body, detail_status = fetch(detail_url)
        raise "bugbase: fetch program #{username}: status #{detail_status}" unless detail_status == 200

        detail_blob = rsc_blob(detail_body)
        detail_data = extract_detail_data(detail_blob)
        raise "bugbase: missing structured detail payload for #{username}" unless detail_data

        raw_assets = fetch_program_assets(username)
        scope_groups = detail_data["scopeGroups"].is_a?(Array) ? detail_data["scopeGroups"] : Array(list_obj["scopeGroups"])
        scope_in, scope_out, total_refs = resolve_scope_assets(scope_groups, raw_assets)

        # Keep scope counts honest: if scopeGroups reference asset IDs but none
        # resolve via the public assets API, emit null counts and omit sidecar.
        if total_refs.positive? && scope_in.empty? && scope_out.empty?
          scope_in_count = nil
          scope_out_count = nil
        else
          scope_in_count = scope_in.length
          scope_out_count = scope_out.length
        end

        public_currency = presence(detail_data["publicCurrency"])
        offers, reward_min, reward_max, currency = bounty_info(list_obj, detail_data, scope_groups, public_currency)

        if !scope_in_count.nil? || !scope_out_count.nil?
          Model.record_scope(@scopes_by_id, id, scope_in, scope_out, has_reward_max: !reward_max.nil?)
        end

        domains = scope_host_candidates(scope_in)
        website = normalize_website(detail_data["programWebsite"]) || derive_website(scope_in)

        country_code = Country.derive(domains, website: website)
        country_basis = "domain"
        if country_code == "GLOBAL"
          country_code = "IN"
          country_basis = "platform"
        end

        is_accepting = pick_bool(detail_data, list_obj, "isAcceptingBugs")
        submission_state = case is_accepting
                           when false then "paused"
                           when true then "open"
                           end
        is_managed = pick_bool(detail_data, list_obj, "isManaged")

        Model.program(
          id: id,
          platform: "bugbase",
          name: prog[:name],
          program_url: detail_url,
          website: website,
          country_code: country_code,
          country_basis: country_basis,
          org_type: OrgType.derive(domains, website: website),
          offers_bounties: offers,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: submission_state,
          managed: !!is_managed,
          platform_data: build_platform_data(prog, list_obj, detail_data, scope_groups, public_currency)
        )
      end

      def build_platform_data(prog, list_obj, detail_data, scope_groups, public_currency)
        {
          "native_id" => prog[:native_id],
          "username" => prog[:username],
          "program_type" => prog[:program_type],
          "is_private" => bool_or_nil(list_obj["isPrivate"]),
          "is_managed" => pick_bool(detail_data, list_obj, "isManaged"),
          "is_visible" => bool_or_nil(list_obj["isVisible"]),
          "is_accepting_bugs" => pick_bool(detail_data, list_obj, "isAcceptingBugs"),
          "is_accepting_drafts" => bool_or_nil(detail_data["isAcceptingDrafts"]),
          "is_blacklisted" => bool_or_nil(detail_data["isBlacklisted"]),
          "non_target" => bool_or_nil(detail_data["nonTarget"]),
          "campaign_active" => bool_or_nil(list_obj["campaignActive"]),
          "labels" => string_array(list_obj["labels"]),
          "created_at" => normalize_iso_utc(list_obj["createdAt"]),
          "public_currency" => public_currency,
          "min_bounty" => num_or_nil(list_obj["minBounty"]),
          "max_bounty" => num_or_nil(list_obj["maxBounty"]),
          "avg_bounty" => num_or_nil(list_obj["avgBounty"]),
          "bounty_vals" => map_bounty_vals(detail_data["bountyVals"] || list_obj["bountyVals"]),
          "additional_data" => map_additional_data(detail_data["programAdditionalData"]),
          "scope_groups" => map_scope_groups(scope_groups),
          # Detail payload carries these as arrays of asset/campaign ids
          # (live: requireWhitelist ["<asset-id>"], the rest empty lists),
          # not booleans. Logo falls back to the listing payload.
          "require_whitelist" => id_string_array(detail_data["requireWhitelist"]),
          "active_campaigns" => id_string_array(detail_data["activeCampaigns"]),
          "vault_enabled" => id_string_array(detail_data["vaultEnabled"]),
          "vpn_enabled" => id_string_array(detail_data["vpnEnabled"]),
          "logo_url" => normalize_logo_url(presence(detail_data["programProfileImage"]) || list_obj["programProfileImage"])
        }
      end

      def map_bounty_vals(raw)
        return nil unless raw.is_a?(Hash)

        out = {}
        TIER_KEYS.each do |tier|
          out[tier] = num_or_nil(raw[tier])
        end
        out
      end

      def map_bounty_range(raw)
        return nil unless raw.is_a?(Hash)

        out = {}
        TIER_KEYS.each do |tier|
          entry = raw[tier]
          out[tier] = if entry.is_a?(Hash)
                        {
                          "lower" => num_or_nil(entry["lower"]),
                          "upper" => num_or_nil(entry["upper"])
                        }
                      end
        end
        out
      end

      def map_additional_data(raw)
        return {} unless raw.is_a?(Array)

        out = {}
        raw.each do |entry|
          next unless entry.is_a?(Hash)

          key = presence(entry["key"])
          next if key.nil?

          out[key] = string_array(entry["value"])
        end
        out
      end

      def map_scope_groups(scope_groups)
        Array(scope_groups).filter_map do |group|
          next unless group.is_a?(Hash)

          {
            "id" => presence(group["_id"]),
            "group_name" => presence(group["groupName"]),
            "is_in_scope" => bool_or_nil(group["isInScope"]),
            "group_labels" => string_array(group["groupLabels"]),
            "rewards" => string_array(group["rewards"]),
            "display" => presence(group["display"]),
            "asset_count" => Array(group["assets"]).length,
            "bounty_vals" => map_bounty_vals(group["bountyVals"]),
            "bounty_range" => map_bounty_range(group["bountyRange"])
          }
        end
      end

      def fetch_program_assets(username)
        assets_by_id = {}
        page = 1
        encoded = URI.encode_www_form_component(username)

        while page <= MAX_ASSET_PAGES
          url = "#{ASSETS_API_BASE}/#{encoded}?current_page=#{page}&limit=#{ASSETS_PER_PAGE}&search_term="
          body, status = fetch(url, headers: { "Accept" => "application/json" })
          raise "bugbase: fetch assets for #{username} page #{page}: status #{status}" unless status == 200

          payload = JSON.parse(body)
          raise "bugbase: invalid assets payload for #{username} page #{page}" unless payload.is_a?(Hash)

          page_assets = Array(payload["assets"])
          break if page_assets.empty?

          added = 0
          page_assets.each do |asset|
            next unless asset.is_a?(Hash)

            aid = presence(asset["_id"])
            next if aid.nil? || assets_by_id.key?(aid)

            assets_by_id[aid] = asset
            added += 1
          end

          next_page = payload.dig("info", "next_page")
          break if next_page.nil? || next_page.to_i <= page || added.zero?

          page = next_page.to_i
        end

        assets_by_id
      end

      def resolve_scope_assets(scope_groups, assets_by_id)
        in_raw = []
        out_raw = []
        total_refs = 0

        Array(scope_groups).each do |group|
          next unless group.is_a?(Hash)

          group_id = presence(group["_id"])
          is_in_scope = group["isInScope"] != false
          asset_ids = Array(group["assets"])
          total_refs += asset_ids.length

          asset_ids.each do |aid|
            raw_asset = assets_by_id[aid.to_s.strip]
            next unless raw_asset

            target = presence(raw_asset["url"])
            next if target.nil?

            asset_type = presence(raw_asset["assetType"]) || "other"
            entry = Model.asset(target, asset_type, scope_group_id: group_id, **asset_metadata(raw_asset))
            if is_in_scope
              in_raw << entry
            else
              out_raw << entry
            end
          end
        end

        # Explicit exclusion wins if a target appears in both in-scope and out-of-scope groups.
        # Duplicate targets keep the entry with richer asset metadata, so a
        # bare duplicate cannot shadow a fully populated one by ordering.
        scope_out = dedupe_assets(out_raw)
        out_seen = {}
        scope_out.each { |asset| out_seen[asset["target"]] = true }
        scope_in = dedupe_assets(in_raw.reject { |asset| out_seen[asset["target"]] })

        scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        scope_out.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        [scope_in, scope_out, total_refs]
      end

      def dedupe_assets(assets)
        by_target = {}
        assets.each do |asset|
          existing = by_target[asset["target"]]
          if existing.nil? || asset_metadata_score(asset) > asset_metadata_score(existing)
            by_target[asset["target"]] = asset
          end
        end
        by_target.values
      end

      def asset_metadata_score(asset)
        asset.count { |k, v| !%w[target type].include?(k) && !v.nil? && v != [] }
      end

      # Structured per-asset metadata from get-program-assets. Keys are
      # always emitted; fields the endpoint omits for an asset stay null
      # (whitelist_requirements keeps the absent-vs-empty distinction).
      def asset_metadata(raw_asset)
        {
          asset_name: presence(raw_asset["assetName"]),
          labels: strict_string_array(raw_asset["labels"]),
          status: presence(raw_asset["status"]),
          updated_at: normalize_iso_utc(raw_asset["updatedAt"]),
          resolved_bugs_count: int_or_nil(raw_asset["resolvedBugsCount"]),
          resolved_bugs_percentage: num_or_nil(raw_asset["resolvedBugsPercentage"]),
          total_submissions: int_or_nil(raw_asset["totalSubmissions"]),
          whitelist_requirements: nullable_string_array(raw_asset["whitelistRequirements"]),
          custom_whitelist_description: presence(raw_asset["customWhitelistDescription"])
        }
      end

      # Id lists from the detail payload: string ids pass through, object
      # entries keep their id, anything else is dropped.
      def id_string_array(value)
        return [] unless value.is_a?(Array)

        value.filter_map do |entry|
          case entry
          when String then presence(entry)
          when Hash then presence(entry["_id"] || entry["id"])
          end
        end
      end

      def strict_string_array(value)
        return [] unless value.is_a?(Array)

        value.filter_map { |entry| entry.is_a?(String) ? presence(entry) : nil }
      end

      def nullable_string_array(value)
        return nil unless value.is_a?(Array)

        strict_string_array(value)
      end

      def int_or_nil(value)
        num = num_or_nil(value)
        return nil if num.nil?

        num == num.to_i ? num.to_i : nil
      end

      def normalize_logo_url(raw)
        val = presence(raw)
        return nil if val.nil? || !val.match?(%r{\Ahttps?://\S+\z}i)

        val
      end

      def bounty_info(list_obj, detail_data, scope_groups, public_currency)
        program_type = presence(detail_data["programType"]) || presence(list_obj["programType"])
        offers = program_type == "bugbounty"
        positives = []

        %w[minBounty maxBounty].each do |key|
          val = positive_num(list_obj[key])
          next unless val

          positives << val
          offers = true
        end

        Array(scope_groups).each do |group|
          next unless group.is_a?(Hash) && group["isInScope"] != false

          if Array(group["rewards"]).any? { |r| r.to_s.strip.casecmp("bounty").zero? }
            offers = true
          end

          if group["bountyVals"].is_a?(Hash)
            TIER_KEYS.each do |tier|
              val = positive_num(group["bountyVals"][tier])
              next unless val

              positives << val
              offers = true
            end
          end

          if group["bountyRange"].is_a?(Hash)
            TIER_KEYS.each do |tier|
              entry = group["bountyRange"][tier]
              next unless entry.is_a?(Hash)

              %w[lower upper].each do |bound|
                val = positive_num(entry[bound])
                next unless val

                positives << val
                offers = true
              end
            end
          end
        end

        if offers && positives.empty?
          bvals = detail_data["bountyVals"].is_a?(Hash) ? detail_data["bountyVals"] : list_obj["bountyVals"]
          if bvals.is_a?(Hash)
            TIER_KEYS.each do |tier|
              val = positive_num(bvals[tier])
              positives << val if val
            end
          end
        end

        return [offers, nil, nil, nil] if positives.empty?

        currency = public_currency || "USD"
        [offers, normalize_number(positives.min), normalize_number(positives.max), currency]
      end

      def normalize_number(n)
        n.is_a?(Float) && n == n.truncate ? n.to_i : n
      end

      # Concatenates RSC flight chunks and JSON-unescapes the payload
      # strings to recover the embedded data blob.
      def rsc_blob(html_str)
        chunks = []
        html_str.to_s.scan(RSC_CHUNK_RE) do |m|
          s = m[0].to_s.strip
          next if s.empty?

          s = json_unescape(s)
          chunks << s unless s.empty?
        end
        raise "bugbase: no RSC flight chunks found" if chunks.empty?

        chunks.join("")
      end

      def extract_detail_data(blob)
        m = DETAIL_JSON_RE.match(blob.to_s)
        return nil unless m

        chars = blob.chars
        finish = find_object_end(chars, m.begin(0))
        return nil if finish.negative?

        parsed = parse_json_object(chars[m.begin(0)...finish].join)
        return nil unless parsed && parsed["data"].is_a?(Hash)

        parsed["data"]
      end

      def parse_json_object(raw)
        parsed = JSON.parse(raw)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError
        nil
      end

      def json_unescape(s)
        out = +""
        chars = s.chars
        i = 0
        while i < chars.length
          b = chars[i]
          if b != "\\"
            out << b
            i += 1
            next
          end
          i += 1
          break if i >= chars.length

          case chars[i]
          when '"', "\\", "/"
            out << chars[i]
          when "b"
            out << "\b"
          when "f"
            out << "\f"
          when "n"
            out << "\n"
          when "r"
            out << "\r"
          when "t"
            out << "\t"
          when "u"
            if i + 4 < chars.length
              hex = chars[(i + 1)..(i + 4)].join
              if hex.match?(/\A[0-9a-fA-F]{4}\z/)
                r = hex.to_i(16)
                if (0xD800..0xDFFF).include?(r) || r > 0x10FFFF
                  out << "\uFFFD"
                else
                  begin
                    out << r.chr(Encoding::UTF_8)
                  rescue RangeError
                    out << "\uFFFD"
                  end
                end
              end
              i += 4
            end
          else
            out << chars[i]
          end
          i += 1
        end
        out
      end

      # Returns raw JSON object substrings for each program object in blob.
      def find_program_objects(blob)
        idxs = []
        blob.scan(PROGRAM_JSON_RE) { idxs << Regexp.last_match.begin(0) }
        out = []
        seen = {}
        chars = blob.chars
        idxs.each do |start|
          finish = find_object_end(chars, start)
          next if finish.negative?

          obj = chars[start...finish].join.strip
          next if obj.empty? || seen[obj]

          seen[obj] = true
          out << obj
        end
        out
      end

      def find_object_end(chars, start)
        depth = 0
        in_string = false
        escape = false
        i = start
        while i < chars.length
          b = chars[i]
          if in_string
            if escape
              escape = false
            elsif b == "\\"
              escape = true
            elsif b == '"'
              in_string = false
            end
          else
            case b
            when '"'
              in_string = true
            when "{"
              depth += 1
            when "}"
              depth -= 1
              return i + 1 if depth.zero?
            end
          end
          i += 1
        end
        -1
      end

      def scope_host_candidates(scope_in)
        hosts = []
        seen = {}
        scope_in.each do |a|
          h = host_of_url(a["target"])
          next if h.empty? || seen[h]

          seen[h] = true
          hosts << h
        end
        hosts
      end

      def derive_website(scope_in)
        candidates = scope_in.select { |a| a["target"].start_with?("http://", "https://") }
        candidates.each do |cand|
          host = host_of_url(cand["target"])
          next if host.empty? || host == "bugbase.ai" || host.end_with?(".bugbase.ai")

          return "https://#{host}"
        end
        nil
      end

      def normalize_website(raw)
        val = presence(raw)
        return nil if val.nil? || val.match?(/\s/)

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

      def host_of_url(s)
        Country.host_of(s)
      end

      def presence(value)
        return nil if value.nil?

        s = value.to_s.strip
        s.empty? ? nil : s
      end

      def bool_or_nil(value)
        [true, false].include?(value) ? value : nil
      end

      def pick_bool(primary, secondary, key)
        val = bool_or_nil(primary[key])
        return val unless val.nil?

        bool_or_nil(secondary[key])
      end

      def string_array(value)
        Array(value).filter_map { |v| presence(v) }
      end

      def num_or_nil(value)
        return nil if value.nil? || value == true || value == false

        num = case value
              when Numeric
                value
              when String
                s = value.strip
                return nil if s.empty?

                Float(s, exception: false)
              end
        return nil if num.nil? || (num.is_a?(Float) && !num.finite?)

        normalize_number(num)
      end

      def positive_num(value)
        num = num_or_nil(value)
        num && num.positive? ? num : nil
      end

      def normalize_iso_utc(val)
        str = presence(val)
        return nil if str.nil?

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      def fetch(url, headers: {})
        resp = @http.get(url, headers: headers)
        body = resp.body.to_s.dup
        body.force_encoding("UTF-8")
        body = body.scrub unless body.valid_encoding?
        [body, resp.status]
      end
    end

    register(Bugbase)
  end
end
