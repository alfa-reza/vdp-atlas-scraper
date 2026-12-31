# frozen_string_literal: true

require "json"
require "time"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Bugcrowd scrapes public bug-bounty and VDP engagements from bugcrowd.com.
    class Bugcrowd
      # The ResearcherEngagementBrief div carries data-api-endpoints before
      # data-react-class, so match the whole opening tag first and extract
      # the attribute from within it regardless of attribute order.
      RESEARCHER_TAG_RE = /<div\b[^>]*data-react-class="ResearcherEngagementBrief"[^>]*>/
      ENDPOINTS_ATTR_RE = /data-api-endpoints="([^"]*)"/
      HTML_ENTITY_RE = /&(#x[0-9a-fA-F]+|#\d+|[A-Za-z]+);/
      HTML_ENTITIES = {
        "quot" => '"',
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "apos" => "'",
        "nbsp" => "\u00a0"
      }.freeze

      SKIP_SLUGS = %w[
        dyson-demo-vdp-engagement
        testing-vdp-pro
        umbrella-demo-vdp-pro
      ].freeze

      def self.platform_name
        "bugcrowd"
      end

      def self.schema_version
        3
      end

      attr_reader :failed_ids, :scopes_by_id

      # Fetches every bug-bounty engagement, stopping after limit
      # programs when limit > 0. Programs whose pages or brief documents
      # respond 403 or lack a brief record a catalog fallback when identity
      # is available and are tracked in failed_ids so prior full snapshots
      # are preserved.
      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []
        seen = {}

        # Both public categories: paid bug bounty engagements and unpaid
        # vulnerability disclosure engagements.
        %w[bug_bounty vdp].each do |category|
          page = 1
          loop do
            url = "https://bugcrowd.com/engagements.json?category=#{category}&sort_by=promoted&sort_direction=desc&page=#{page}"
            body, status = fetch(url, "bugcrowd: fetch #{category} engagements page #{page}")
            raise "bugcrowd: fetch #{category} engagements page #{page}: status #{status}" unless status == 200

            begin
              dir = JSON.parse(body)
            rescue JSON::ParserError => e
              raise "bugcrowd: decode #{category} engagements page #{page}: #{e.message}"
            end
            engagements = dir["engagements"] || []
            break if engagements.empty?

            engagements.each do |eng|
              brief_url = eng["briefUrl"].to_s.strip
              next if brief_url.empty? || seen[brief_url]

              seen[brief_url] = true
              slug = slug_of(brief_url)
              next if SKIP_SLUGS.include?(slug)

              pid = Model.slugify("bc-#{slug}")
              program = begin
                fetch_program(brief_url, today, category: category, catalog_entry: eng)
              rescue StandardError => e
                @failed_ids << pid
                warn "bugcrowd: skipping #{brief_url}: #{e.class}: #{e.message}"
                next
              end
              if program.nil?
                @failed_ids << pid
                fallback = catalog_fallback(eng, brief_url, category: category)
                if fallback
                  warn "bugcrowd: using catalog fallback for #{brief_url} (403/missing brief)"
                  programs << fallback
                  return programs if limit.positive? && programs.length >= limit
                else
                  warn "bugcrowd: skipping #{brief_url}: incomplete or forbidden (403/missing brief)"
                end
                next
              end

              programs << program
              return programs if limit.positive? && programs.length >= limit
            end
            page += 1
          end
        end
        programs
      end

      private

      def catalog_fallback(eng, brief_url, category: nil)
        name = eng["name"].to_s.strip
        slug = slug_of(brief_url)
        return nil if name.empty? || slug.empty?

        program_url = brief_url.start_with?("/") ? "https://bugcrowd.com#{brief_url}" : "https://bugcrowd.com/#{brief_url}"
        Model.program(
          preserve_nil: true,
          id: "bc-#{slug}",
          platform: "bugcrowd",
          name: name,
          program_url: program_url,
          website: nil,
          country_code: "GLOBAL",
          country_basis: "domain",
          org_type: "unknown",
          offers_bounties: nil,
          reward_min: nil,
          reward_max: nil,
          reward_currency: nil,
          safe_harbor: "unknown",
          scope_in_count: nil,
          scope_out_count: nil,
          submission_state: nil,
          managed: managed_from_service_level(eng["serviceLevel"]),
          platform_data: build_platform_data(
            slug: slug,
            brief_url: brief_url,
            category: category,
            catalog_fallback: true,
            catalog_entry: eng,
            brief_obj: {},
            eng_obj: {},
            eng_config: {},
            reward_ranges: []
          )
        )
      end

      # Fetches one engagement page and its brief document and maps it onto
      # the normalized schema. Returns nil when either request answered
      # 403, or when the engagement renders without a brief document.
      def fetch_program(brief_url, today, category: nil, catalog_entry: {})
        program_url =
          if brief_url.start_with?("/")
            "https://bugcrowd.com#{brief_url}"
          else
            "https://bugcrowd.com/#{brief_url}"
          end

        body, status = fetch(program_url, "bugcrowd: fetch program #{program_url}")
        return nil if status == 403
        raise "bugcrowd: fetch program #{program_url}: status #{status}" unless status == 200

        endpoint = brief_endpoint(body)
        # Some engagements render without a brief document; skip them.
        return nil if endpoint.nil?

        brief_url_json = brief_document_url(endpoint)

        body, status = fetch(brief_url_json, "bugcrowd: fetch brief #{brief_url_json}")
        return nil if status == 403
        raise "bugcrowd: fetch brief #{brief_url_json}: status #{status}" unless status == 200

        begin
          brief = JSON.parse(body)
        rescue JSON::ParserError => e
          raise "bugcrowd: decode brief #{brief_url_json}: #{e.message}"
        end

        data = brief["data"] || {}
        brief_obj = data["brief"] || {}
        eng_obj = data["engagement"] || {}
        eng_config = data["engagementConfiguration"] || {}
        cat_entry = catalog_entry.is_a?(Hash) ? catalog_entry : {}
        safe_harbor = safe_harbor_of(brief_obj["safeHarborStatus"])
        submission_state = submission_state_of(eng_obj["state"])

        slug = slug_of(brief_url)
        scope_in = []
        scope_out = []
        domains = []
        reward_min = nil
        reward_max = nil
        offers = false
        reward_ranges = []
        (data["scope"] || []).each_with_index do |group, gidx|
          in_scope = group["inScope"] ? true : false
          if in_scope
            r_min, r_max, tiers = reward_range_details_of(group)
            unless tiers.empty?
              raw_gname = group["name"].to_s.strip
              raw_gid = group["id"].to_s.strip
              reward_ranges << {
                "group_index" => gidx,
                "group_id" => raw_gid.empty? ? nil : raw_gid,
                "group_name" => raw_gname.empty? ? nil : raw_gname,
                "tiers" => tiers
              }
            end
            if r_min
              reward_min = r_min if reward_min.nil? || r_min < reward_min
              offers = true if r_min.positive?
            end
            if r_max
              reward_max = r_max if reward_max.nil? || r_max > reward_max
              offers = true if r_max.positive?
            end
          end
          (group["targets"] || []).each do |t|
            uri_val = presence(t["uri"])
            name_val = presence(t["name"])
            ip_val = presence(t["ipAddress"])
            target = uri_val || name_val || ip_val
            next if target.nil?

            cat = t["category"].to_s.strip.downcase
            cat = "other" if cat.empty?
            tags = extract_target_tags(t["tags"])
            asset = Model.asset(
              target,
              cat,
              group_index: gidx,
              id: presence(t["id"]),
              uri: uri_val,
              name: name_val,
              ip_address: ip_val,
              tags: tags
            )
            if in_scope
              scope_in << asset
              domains << target
            else
              scope_out << asset
            end
          end
        end

        scope_in.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        scope_out.sort_by! { |a| [a["target"].to_s, a["type"].to_s] }
        pid = Model.slugify("bc-#{slug}")
        @scopes_by_id ||= {}
        Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)

        Model.program(
          id: "bc-#{slug}",
          platform: "bugcrowd",
          name: brief_obj["name"].to_s,
          program_url: program_url,
          website: nil,
          country_code: Country.derive(domains),
          country_basis: "domain",
          org_type: OrgType.derive(domains),
          offers_bounties: offers,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: (reward_min.nil? && reward_max.nil?) ? nil : "USD",
          safe_harbor: safe_harbor,
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          submission_state: submission_state,
          managed: managed_from_service_level(cat_entry["serviceLevel"]),
          platform_data: build_platform_data(
            slug: slug,
            brief_url: brief_url,
            category: category,
            catalog_fallback: false,
            catalog_entry: cat_entry,
            brief_obj: brief_obj,
            eng_obj: eng_obj,
            eng_config: eng_config,
            reward_ranges: reward_ranges
          )
        )
      end

      def build_platform_data(
        slug:, brief_url:, category:, catalog_fallback:,
        catalog_entry:, brief_obj:, eng_obj:, eng_config:, reward_ranges:
      )
        cat = catalog_entry.is_a?(Hash) ? catalog_entry : {}
        b = brief_obj.is_a?(Hash) ? brief_obj : {}
        e = eng_obj.is_a?(Hash) ? eng_obj : {}
        cfg = eng_config.is_a?(Hash) ? eng_config : {}
        pet = cat["productEngagementType"].is_a?(Hash) ? cat["productEngagementType"] : {}
        sh = b["safeHarborStatus"].is_a?(Hash) ? b["safeHarborStatus"] : {}
        rsum = build_reward_summary(cat["rewardSummary"])

        {
          "slug" => slug,
          "brief_url" => brief_url,
          "category" => category,
          "catalog_fallback" => catalog_fallback,
          "brief_id" => presence(b["id"]),
          "engagement_id" => presence(e["id"]),
          "bounty_id" => presence(e["bountyId"]),
          "engagement_code" => presence(e["code"]),
          "starts_at" => normalize_iso_utc(e["startsAt"]),
          "ends_at" => normalize_iso_utc(e["endsAt"] || cat["endsAt"]),
          "collaboration_enabled" => bool_or_nil(b["collaborationEnabled"]),
          "safe_harbor_label" => presence(sh["label"]),
          "industry_name" => presence(cat["industryName"]),
          "industry_tag_id" => presence(b["industryTagId"]),
          "is_demo" => bool_or_nil(cat["isDemo"]),
          "scope_rank" => nonneg_int_or_nil(cat["scopeRank"]),
          "service_level" => presence(cat["serviceLevel"]),
          "engagement_type_label" => presence(pet["label"]),
          "engagement_type_icon" => presence(pet["iconVariant"]),
          "access_status" => presence(cat["accessStatus"]),
          "logo_url" => normalize_http_url(cat["logoUrl"]),
          "participation" => presence(cfg["participation"]),
          "crowd_selection_strategy" => presence(cfg["crowdSelectionStrategy"]),
          "reward_summary" => rsum,
          "reward_ranges" => reward_ranges
        }
      end

      def build_reward_summary(raw)
        return nil unless raw.is_a?(Hash)

        {
          "summary" => presence(raw["summary"]),
          "min_reward" => presence(raw["minReward"]),
          "max_reward" => presence(raw["maxReward"]),
          "hint" => presence(raw["hint"]),
          "compensation_summary" => presence(raw["compensationSummary"])
        }
      end

      def extract_target_tags(raw)
        return [] unless raw.is_a?(Array)

        raw.filter_map do |tag|
          if tag.is_a?(Hash)
            presence(tag["name"])
          elsif tag.is_a?(String)
            presence(tag)
          end
        end.uniq.sort
      end

      def managed_from_service_level(service_level)
        sl = presence(service_level)
        # Core `managed` is a non-null boolean; preserve prior default when absent.
        return true if sl.nil?

        !sl.casecmp?("Self-managed")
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
        str = presence(val)
        return nil if str.nil?

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      # Extracts engagementBriefApi.getBriefVersionDocument from the
      # ResearcherEngagementBrief div's data-api-endpoints attribute.
      # Returns nil on any failure (Go returns an error and the caller
      # skips the engagement).
      def brief_endpoint(html_str)
        tag = html_str.to_s[RESEARCHER_TAG_RE]
        return nil if tag.nil?

        attr = tag[ENDPOINTS_ATTR_RE, 1]
        return nil if attr.nil?

        begin
          endpoints = JSON.parse(html_unescape(attr))
        rescue JSON::ParserError
          return nil
        end
        doc = ((endpoints["engagementBriefApi"] || {})["getBriefVersionDocument"]).to_s
        return nil if doc.strip.empty?

        doc
      end

      # Builds the brief JSON URL from the endpoint path, which is returned
      # with a leading slash and without the .json suffix.
      def brief_document_url(endpoint)
        if endpoint.start_with?("http://", "https://")
          host = Country.raw_host_of(endpoint)
          unless host == "bugcrowd.com" || host.end_with?(".bugcrowd.com")
            raise "bugcrowd: refusing brief endpoint on unexpected host: #{host}"
          end

          https = endpoint.sub(%r{\Ahttp://}, "https://")
          return https if https.end_with?(".json")

          return "#{https}.json"
        end
        p = endpoint.start_with?("/") ? endpoint[1..] : endpoint
        p = p[0...-5] if p.end_with?(".json")
        "https://bugcrowd.com/#{p}.json"
      end

      # path.Base(strings.TrimSuffix(briefURL, "/")) in Go.
      def slug_of(brief_url)
        s = brief_url.end_with?("/") ? brief_url[0...-1] : brief_url
        return "." if s.empty?

        s = s.sub(%r{/+\z}, "")
        return "/" if s.empty?

        s.split("/").last
      end

      # Extracts [min, max] payouts across all numeric tier hashes in
      # rewardRangeData (ignoring non-object entries such as "programMax").
      def reward_range_of(group)
        r_min, r_max, _tiers = reward_range_details_of(group)
        [r_min, r_max]
      end

      # Extracts [min, max, tiers] where tiers maps tier key -> {"min", "max"}.
      def reward_range_details_of(group)
        data = group["rewardRangeData"]
        return [nil, nil, {}] unless data.is_a?(Hash)

        mins = []
        maxs = []
        tiers = {}
        data.keys.map(&:to_s).sort.each do |k|
          raw = data[k]
          next unless raw.is_a?(Hash)

          mn = raw["min"]
          mx = raw["max"]
          mn_val = mn.is_a?(Numeric) && mn.positive? ? normalize_reward_num(mn) : nil
          mx_val = mx.is_a?(Numeric) && mx.positive? ? normalize_reward_num(mx) : nil
          next if mn_val.nil? && mx_val.nil?

          mins << mn_val if mn_val
          maxs << mx_val if mx_val
          tiers[k] = { "min" => mn_val, "max" => mx_val }
        end
        [mins.min, maxs.max, tiers]
      end

      def safe_harbor_of(sh)
        return "unknown" unless sh.is_a?(Hash)

        case sh["status"].to_s.strip.downcase
        when "full" then "stated"
        when "partial" then "partial"
        else "unknown"
        end
      end

      def submission_state_of(raw_state)
        case raw_state.to_s.strip
        when "in_progress" then "open"
        when "in_progress_paused" then "paused"
        else nil
        end
      end

      def normalize_reward_num(val)
        if val.is_a?(Float) && val.finite? && val == val.truncate
          val.to_i
        else
          val
        end
      end

      # Single-pass HTML entity unescape, mirroring Go's
      # html.UnescapeString for the entities that occur in the
      # HTML-escaped JSON attribute (&quot;, &amp;, numeric refs, ...).
      def html_unescape(s)
        s.gsub(HTML_ENTITY_RE) do |matched|
          ent = Regexp.last_match(1)
          if ent.start_with?("#x", "#X")
            codepoint_char(ent[2..].to_i(16), matched)
          elsif ent.start_with?("#")
            codepoint_char(ent[1..].to_i(10), matched)
          else
            HTML_ENTITIES.fetch(ent, matched)
          end
        end
      end

      def codepoint_char(n, fallback)
        return fallback if n <= 0 || n > 0x10FFFF

        n.chr(Encoding::UTF_8)
      rescue RangeError
        fallback
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url, error_prefix)
        resp = @http.get(url, headers: { "Accept" => "application/json, text/html;q=0.9" })
        [resp.body, resp.status]
      rescue StandardError => e
        raise "#{error_prefix}: #{e.message}"
      end
    end

    VdpAtlasScraper::Platforms.register(Bugcrowd)
  end
end
