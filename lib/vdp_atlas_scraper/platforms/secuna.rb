# frozen_string_literal: true

require "date"

module VdpAtlasScraper
  module Platforms
    # Secuna (platform.secuna.io). The program list and public program
    # pages are JS-rendered and the platform API requires authorization,
    # so pages are fetched through the Firecrawl Ruby SDK stealth proxy
    # when FIRECRAWL_API_KEY is set.
    class Secuna
      def self.platform_name
        "secuna"
      end

      def self.schema_version
        2
      end

      LIST_URL = "https://platform.secuna.io/programs"
      CARD_RE = /\[(Active|Ended)\\[\s\S]*?\]\(https:\/\/platform\.secuna\.io\/programs\/([0-9a-f-]{36})\)/
      DOMAIN_RE = %r{(?:https?://)?((?:[a-z0-9-]+\.)+(?:com|net|org|io|ph|asia|co|app|dev|me|info|biz|xyz|site|online|tech|ai|gg|to|cc|tv|ws|fm|ly|sh|am|be|de|uk|us|eu|id|sg|my|th|vn|jp|kr|in|au|ca|fr|nl|se|ch|es|it|pl|br|mx|ar|cl|pe|za|ng|ke|eg|ma|ae|sa|qa|kw|il|tr|ua|ru|cn|hk|tw|nz))\b}i
      KNOWN_ASSET_TYPES = [
        "Custom Web App", "Android", "iOS", "Custom", "CMS", "API",
        "Web", "Mobile", "Network", "Cloud", "Source Code", "Hardware", "Other"
      ].freeze

      attr_reader :failed_ids, :scopes_by_id

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        raise "secuna: set FIRECRAWL_API_KEY to fetch through Firecrawl stealth proxy" if key.empty?

        require "firecrawl"
        @client = Firecrawl::Client.from_env

        programs = []
        parse_cards(fetch_markdown(LIST_URL)).each do |card|
          next unless card[:status] == "Active"
          next if card[:name].match?(/sandbox/i)

          prog = begin
            build_program(card)
          rescue StandardError => e
            @failed_ids << Model.slugify("sec-#{card[:uuid][0, 8]}")
            warn "secuna: skipping #{card[:name]}: #{e.class}: #{e.message}"
            next
          end
          programs << prog
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def fetch_markdown(url)
        sleep 7 # Firecrawl free-tier rate limit is 10 requests/minute
        options = Firecrawl::Models::ScrapeOptions.new(
          formats: ["markdown"], wait_for: 6000, proxy: "stealth"
        )
        doc = @client.scrape(url, options)
        md = doc.markdown
        raise "secuna: firecrawl returned no markdown for #{url}" if md.nil? || md.empty?

        md
      end

      def parse_cards(md)
        cards = []
        md.scan(CARD_RE) do |status, uuid|
          chunk = Regexp.last_match(0)
          chip_badge = extract_chip_badge(chunk)
          lines = chunk.gsub("\\", "").lines.map(&:strip).reject(&:empty?)
          lines.reject! { |l| l.start_with?("![") }
          name = lines[1].to_s.gsub(/!\[[^\]]*\]\([^)]*\)/, "").strip

          protected_flag = chunk.include?("Protected Program")
          visibility = protected_flag ? "Protected Program" : (chunk.include?("Public Program") ? "Public Program" : nil)
          access_label = if chunk.include?("Open to All")
                           "Open to All"
                         elsif chunk.include?("Eligibility Rules Apply")
                           "Eligibility Rules Apply"
                         end

          launched_raw = nil
          launched_at = nil
          if (lm = chunk.gsub(/!\[[^\]]*\]\([^)]*\)/, "").match(/Launched on\s+([^\n\\]+)/i))
            cand = lm[1].strip
            unless cand.empty? || cand.match?(/Invalid Date|NaN/i)
              launched_raw = cand
              launched_at = parse_date_iso(cand)
            end
          end

          bounty_range_label = nil
          reward_min = nil
          reward_max = nil
          if (bm = chunk.match(/Bounty Range:\s*([^\n\\]+)/i))
            cand = bm[1].strip
            unless cand.empty? || cand.match?(/NaN/i)
              bounty_range_label = cand
              if (rm = cand.match(/\$([\d,]+(?:\.\d+)?)\s*-\s*\$([\d,]+(?:\.\d+)?)/))
                reward_min = parse_number(rm[1])
                reward_max = parse_number(rm[2])
              end
            end
          end

          asset_types = []
          if (am = chunk.gsub(/!\[[^\]]*\]\([^)]*\)/, "").match(/Assets:\s*([^\n\]]+)/i))
            asset_types = split_asset_types(am[1].strip)
          end

          cards << {
            status: status,
            uuid: uuid.downcase,
            name: name,
            program_type_badge: chip_badge,
            visibility: visibility,
            protected: protected_flag,
            access_label: access_label,
            launched_at: launched_at,
            launched_at_raw: launched_raw,
            bounty_range_label: bounty_range_label,
            reward_min: reward_min,
            reward_max: reward_max,
            asset_types: asset_types
          }
        end
        cards
      end

      def build_program(card)
        url = "https://platform.secuna.io/programs/#{card[:uuid]}"
        md = fetch_markdown(url)
        map_program(card, url, md)
      end

      def map_program(card, url, md)
        @scopes_by_id ||= {}
        clean_md = md.to_s.gsub(/!\[[^\]]*\]\([^)]*\)/, "")

        reward_tiers = parse_reward_tiers(clean_md)
        reward_min = card[:reward_min]
        reward_max = card[:reward_max]
        if reward_max.nil? && !reward_tiers.empty?
          tier_amounts = reward_tiers.filter_map { |t| t["reward_amount"] if t["reward_amount"]&.positive? }
          reward_max = tier_amounts.max
          reward_min = tier_amounts.min
        end
        if reward_max.nil?
          amounts = clean_md.scan(/\$([\d,]+(?:\.\d+)?)/).flatten.map { |a| parse_number(a) }
          reward_max = amounts.max
          reward_min = amounts.reject { |a| a.zero? }.min
        end

        in_domains, out_domains, has_in_section, has_out_section = parse_scope_domains(clean_md)
        scope_in = in_domains.map { |d| Model.asset(d, "domain") }
        scope_out = out_domains.map { |d| Model.asset(d, "domain") }
        website = in_domains.first ? "https://#{in_domains.first}" : nil

        scope_in_count = has_in_section && !scope_in.empty? ? scope_in.length : nil
        scope_out_count = has_out_section && !scope_out.empty? ? scope_out.length : nil

        pid = "sec-#{card[:uuid][0, 8]}"
        if !scope_in_count.nil? || !scope_out_count.nil?
          Model.record_scope(
            @scopes_by_id,
            pid,
            scope_in_count.nil? ? [] : scope_in,
            scope_out_count.nil? ? [] : scope_out,
            has_reward_max: !reward_max.nil?
          )
        end

        badge = card[:program_type_badge] || extract_detail_badge(clean_md)
        detail_assets = extract_detail_asset_types(clean_md)
        asset_types = !detail_assets.empty? ? detail_assets : Array(card[:asset_types])

        launched_at = card[:launched_at]
        launched_raw = card[:launched_at_raw]
        if launched_at.nil? && (lm = clean_md.match(/Launched on\s+([^\n]+)/i))
          cand = lm[1].strip
          unless cand.empty? || cand.match?(/Invalid Date|NaN/i)
            launched_raw ||= cand
            launched_at = parse_date_iso(cand)
          end
        end

        last_updated_at = nil
        if (um = clean_md.match(/Last updated on\s+([^\n]+)/i))
          cand = um[1].strip
          last_updated_at = parse_date_iso(cand) unless cand.empty? || cand.match?(/Invalid Date|NaN|Table of Contents/i)
        end

        platform_data = {
          "native_id" => card[:uuid].downcase,
          "status" => card[:status],
          "program_type_badge" => badge,
          "visibility" => card[:visibility],
          "protected" => !!card[:protected],
          "access_label" => card[:access_label],
          "launched_at" => launched_at,
          "launched_at_raw" => launched_raw,
          "last_updated_at" => last_updated_at,
          "bounty_range_label" => card[:bounty_range_label],
          "asset_types" => asset_types,
          "total_reports_resolved" => extract_stat_int(clean_md, "Total Reports Resolved"),
          "hunters_joined" => extract_stat_int(clean_md, "Hunters Joined"),
          "hunters_participating" => extract_stat_int(clean_md, "Hunters Participating"),
          "reward_tiers" => reward_tiers
        }

        # Safe Harbor appears only as a prose section heading on detail pages,
        # not as a structured badge or field, so safe_harbor stays "unknown".
        Model.program(
          id: pid,
          platform: "secuna",
          name: card[:name],
          program_url: url,
          website: website,
          country_code: Country.derive(in_domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(in_domains, website: website),
          offers_bounties: !reward_max.nil?,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_max.nil? ? nil : "USD",
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: card[:protected] ? "invite_only" : "open",
          managed: false,
          platform_data: platform_data
        )
      end

      def extract_chip_badge(chunk)
        return "Secuna Hunt" if chunk.include?("SecunaHuntChip") || chunk.include?("Secuna Hunt")
        return "Secuna Response" if chunk.include?("SecunaResponseChip") || chunk.include?("Secuna Response")

        nil
      end

      def extract_detail_badge(md)
        return "Secuna Hunt" if md.include?("Secuna Hunt")
        return "Secuna Response" if md.include?("Secuna Response")

        nil
      end

      def extract_stat_int(md, label)
        m = md.match(/(\d[\d,]*)\s*\n+\s*#{Regexp.escape(label)}\b/i)
        m ? m[1].delete(",").to_i : nil
      end

      def extract_detail_asset_types(md)
        m = md.match(/(?:Open to All|Eligibility Rules Apply)\s*([^\n]+)/i)
        return [] unless m

        split_asset_types(m[1].strip)
      end

      def split_asset_types(raw)
        s = raw.to_s.strip
        return [] if s.empty?

        out = []
        KNOWN_ASSET_TYPES.each do |tok|
          next unless s.include?(tok)

          out << tok unless out.include?(tok)
          s = s.gsub(tok, " ")
        end
        out
      end

      def parse_reward_tiers(md)
        tiers = []
        in_table = false
        md.to_s.each_line do |raw_line|
          line = raw_line.strip
          if line.match?(/\A\|\s*Technical Severity\s*\|\s*Reward\s*\|\z/i)
            in_table = true
            next
          end
          next unless in_table
          next if line.match?(/\A\|\s*-+\s*\|\s*-+\s*\|\z/)
          break unless line.start_with?("|")

          cols = line.split("|").map(&:strip).reject(&:empty?)
          next if cols.length < 2

          sev_raw = cols[0]
          rew_raw = cols[1]
          sev = sev_raw
          cvss = nil
          if (sm = sev_raw.match(/\A([^(]+?)\s*\(([^)]+)\)\z/))
            sev = sm[1].strip
            cvss = sm[2].strip
          end
          amount = nil
          curr = nil
          if (rm = rew_raw.match(/\$([\d,]+(?:\.\d+)?)/))
            amount = parse_number(rm[1])
            curr = "USD"
          end
          tiers << {
            "severity" => sev,
            "cvss_range" => cvss,
            "reward_amount" => amount,
            "currency" => curr
          }
        end
        tiers
      end

      def parse_date_iso(raw)
        s = raw.to_s.strip
        return nil if s.empty?

        date_part = s.sub(/\s+\d{1,2}:\d{2}\s*(?:AM|PM)\z/i, "").strip
        Date.parse(date_part).strftime("%Y-%m-%d")
      rescue Date::Error, ArgumentError
        nil
      end

      def parse_number(str)
        val = Float(str.to_s.delete(","))
        val == val.truncate ? val.to_i : val
      end

      def parse_scope_domains(md)
        in_lines = []
        out_lines = []
        mode = :none
        scope_level = 0
        has_in_section = false
        has_out_section = false

        md.to_s.each_line do |raw_line|
          line = raw_line.strip
          md_match = line.match(/\A(\#{1,6})\s+(.+)\z/)
          is_bold_heading = !md_match && line.match?(/\A\*\*[^*]+\*\*\s*:?\s*\z/)
          heading_text = (md_match ? md_match[2] : line).gsub(/[*_`]/, "").strip
          level = md_match ? md_match[1].length : (is_bold_heading ? 99 : 0)

          if level.positive? || heading_text.match?(/\A(in[- ]?scope|out[- ]?of[- ]?scope|not in scope)\s*:?\s*\z/i)
            effective_level = level.positive? ? level : 99
            case heading_text
            when /\A(out[- ]?of[- ]?scope|not in scope|excluded(?:\s+targets)?)\s*:?\z/i
              mode = :out
              scope_level = effective_level
              has_out_section = true
              next
            when /\A(in[- ]?scope|eligible\s+targets|scope|targets)\s*:?\z/i
              mode = :in
              scope_level = effective_level
              has_in_section = true
              next
            else
              if level.positive? && effective_level <= scope_level
                mode = :none
                scope_level = 0
              end
            end
          end

          in_lines << raw_line if mode == :in
          out_lines << raw_line if mode == :out
        end

        out_domains = extract_domains(out_lines.join)
        in_domains = extract_domains(in_lines.join) - out_domains
        [in_domains, out_domains, has_in_section, has_out_section]
      end

      def extract_domains(text)
        domains = text.scan(DOMAIN_RE).flatten.map(&:downcase).uniq
        domains.reject do |d|
          d.end_with?("secuna.io", "notion.site", "amazonaws.com", "stackexchange.com",
                      "wikipedia.org", "github.com", "google.com") ||
            d.include?("s3") ||
            d.match?(/\Aco\.[a-z]{2}\z/) # bare public suffix fragment, e.g. "*.co.th" examples
        end
      end
    end

    register(Secuna)
  end
end
