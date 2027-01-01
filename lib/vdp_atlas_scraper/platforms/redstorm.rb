# frozen_string_literal: true

module VdpAtlasScraper
  module Platforms
    # Scrapes public programs from redstorm.io (Indonesia).
    #
    # The site sits behind a Cloudflare bot check that blocks datacenter
    # egress, so pages are fetched through the Firecrawl scrape API with
    # its stealth proxy when FIRECRAWL_API_KEY is set. Without a key the
    # module falls back to a direct fetch, which the bot check will
    # usually reject.
    class RedStorm
      def self.platform_name
        "redstorm"
      end

      def self.schema_version
        2
      end

      CARD_RE = /\*\*([^*]+)\*\*[\s\\]*Rp([0-9.]+)\s*[-~]\s*Rp([0-9.]+)/
      CARD_BLOCK_RE = /\[!\[[^\]]*\]\((https?:\/\/[^)]+)\).*?\*\*([^*]+)\*\*.*?\]\((https?:\/\/www\.redstorm\.io\/program\/([a-z0-9]+))\)/m
      LINK_RE = %r{redstorm\.io/program/([a-z0-9]+)}
      DETAIL_RANGE_RE = /(Rp[0-9.]+\s*[-~]\s*Rp[0-9.]+)/
      URL_RE = %r{https?://[^\s)\]]+}
      DOMAIN_RE = /(?:\*\.)?[a-z0-9-]+\.[a-z0-9.-]+\.[a-z]{2,}/
      APP_RE = /id=([a-z][a-z0-9._]+)/
      SEVERITY_LABEL_RE = /\A-\s*(P\d)\s*[-–—]\s*(.+)\z/
      POINTS_LINE_RE = /\A-\s*(P\d)\s*[-–—]\s*(\d+)\s*\z/
      PRIZE_AMOUNT_RE = /\b(IDR|Rp\.?)\s*([0-9][0-9.,]*)/i

      attr_reader :failed_ids, :scopes_by_id

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @http = HttpClient.new
        list_md = fetch_markdown("https://www.redstorm.io/program")
        slugs = list_md.scan(LINK_RE).flatten.uniq
        cards_by_slug, cards_by_name = parse_listing_cards(list_md)

        programs = []
        slugs.each do |slug|
          program_url = "https://www.redstorm.io/program/#{slug}"
          program = begin
            md = fetch_markdown(program_url)
            card = cards_by_slug[slug] || {}
            map_program(slug, program_url, md, card: card, cards_by_name: cards_by_name)
          rescue StandardError => e
            @failed_ids << Model.slugify("redstorm-#{slug}")
            warn "redstorm: skipping #{slug}: #{e.class}: #{e.message}"
            next
          end
          programs << program
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def parse_listing_cards(list_md)
        by_slug = {}
        by_name = {}
        list_md.scan(CARD_BLOCK_RE) do |logo_url, name, _url, slug|
          chunk = Regexp.last_match(0)
          range_m = chunk.match(DETAIL_RANGE_RE)
          managed_m = chunk.match(/(Managed by [^\n\\\]]+)/i)
          lo = hi = nil
          if range_m && (rm = range_m[1].match(/Rp([0-9.]+)\s*[-~]\s*Rp([0-9.]+)/))
            lo = rm[1].delete(".").to_i
            hi = rm[2].delete(".").to_i
          end
          info = {
            name: name.strip,
            logo_url: logo_url.strip,
            managed_by: managed_m ? managed_m[1].strip : nil,
            reward_range_label: range_m ? range_m[1].strip : nil,
            reward_min: lo,
            reward_max: hi
          }
          by_slug[slug.downcase] = info
          by_name[name.strip] = info
        end

        list_md.scan(CARD_RE) do |name, lo_s, hi_s|
          nm = name.strip
          lo = lo_s.delete(".").to_i
          hi = hi_s.delete(".").to_i
          by_name[nm] ||= {
            name: nm,
            logo_url: nil,
            managed_by: nil,
            reward_range_label: "Rp#{lo_s} - Rp#{hi_s}",
            reward_min: lo,
            reward_max: hi
          }
        end
        [by_slug, by_name]
      end

      def map_program(slug, program_url, md, card: {}, cards_by_name: {})
        @scopes_by_id ||= {}
        name = slug
        company_name = nil
        lines = md.to_s.lines.map(&:strip)
        lines.each_with_index do |line, idx|
          next unless (m = line.match(/^####\s+(.+)$/))

          name = m[1].strip
          # Look for the company line right below the program heading.
          ((idx + 1)...[idx + 5, lines.length].min).each do |j|
            cand = lines[j]
            next if cand.empty? || cand.start_with?("!", "#", "Rp")

            company_name = cand
            break
          end
          break
        end

        matched_card = card.empty? ? (cards_by_name[name] || {}) : card
        detail_range_m = md.to_s.match(DETAIL_RANGE_RE)
        reward_range_label = matched_card[:reward_range_label] || (detail_range_m ? detail_range_m[1].strip : nil)

        reward_min = matched_card[:reward_min]
        reward_max = matched_card[:reward_max]
        if reward_max.nil? && reward_range_label && (rm = reward_range_label.match(/Rp([0-9.]+)\s*[-~]\s*Rp([0-9.]+)/))
          reward_min = rm[1].delete(".").to_i
          reward_max = rm[2].delete(".").to_i
        end

        reward_tiers = parse_reward_tiers(md)
        offers_bounties = !reward_max.nil? && reward_max.positive?
        reward_currency = offers_bounties ? "IDR" : nil
        reward_min = nil unless offers_bounties
        reward_max = nil unless offers_bounties

        scope_in = assets(section(md, ["### In-Scope", "# SCOPE", "### Scope"]))
        scope_out = assets(section(md, ["### Out-of-Scope", "### Out of Scope"]))
        targets = scope_in.map { |a| a["target"] }
        website = targets.find { |t| t.start_with?("http") }
        cc = Country.derive(targets, website: website)
        basis = "domain"
        if cc == "GLOBAL"
          cc = "ID"
          basis = "platform"
        end

        pid = "redstorm-#{slug}"
        Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)

        platform_data = {
          "slug" => slug,
          "company_name" => company_name,
          "managed_by" => matched_card[:managed_by],
          "logo_url" => matched_card[:logo_url],
          "reward_range_label" => reward_range_label,
          "reward_tiers" => reward_tiers
        }

        Model.program(
          id: pid,
          platform: "redstorm",
          name: name,
          program_url: program_url,
          website: website,
          country_code: cc,
          country_basis: basis,
          org_type: OrgType.derive(targets, website: website),
          offers_bounties: offers_bounties,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in.length,
          scope_out_count: scope_out.length,
          submission_state: "open",
          managed: !matched_card[:managed_by].nil?,
          platform_data: platform_data
        )
      end

      def parse_reward_tiers(md)
        rule_sec = section(md, ["# RULE OF THE GAME", "# ATURAN MAIN (RULE OF THE GAME)"])
        return [] if rule_sec.empty?

        labels = {}
        points = {}
        prizes = {}
        order = []

        rule_sec.each_line do |raw_line|
          line = raw_line.strip
          if (pm = POINTS_LINE_RE.match(line))
            sev = pm[1]
            points[sev] = pm[2].to_i
            order << sev unless order.include?(sev)
          elsif (lm = SEVERITY_LABEL_RE.match(line))
            sev = lm[1]
            rest = lm[2].strip
            if rest.match?(PRIZE_AMOUNT_RE) || rest.match?(/\b(?:points?|poin|t-shirt|swag)\b/i)
              prizes[sev] = rest
            else
              labels[sev] ||= rest
            end
            order << sev unless order.include?(sev)
          end
        end

        order.map do |sev|
          raw_reward = prizes[sev]
          amount = nil
          curr = nil
          if raw_reward && (am = PRIZE_AMOUNT_RE.match(raw_reward))
            raw_num = am[2].gsub(",", "")
            raw_num = raw_num.delete(".") if raw_num.match?(/\A\d+(?:\.\d{3})+\z/)
            val = Float(raw_num)
            amount = val == val.truncate ? val.to_i : val
            curr = "IDR"
          end
          {
            "severity" => sev,
            "label" => labels[sev],
            "points" => points[sev],
            "reward_amount" => amount,
            "currency" => curr,
            "raw_reward" => raw_reward
          }
        end
      end

      def section(md, headings)
        headings.each do |h|
          idx = md.index(h)
          next unless idx

          rest = md[(idx + h.length)..]
          ["\n### ", "\n# ", "\n## "].each do |stop|
            j = rest.index(stop)
            rest = rest[0...j] if j&.positive?
          end
          return rest
        end
        ""
      end

      def assets(text)
        result = []
        seen = {}
        add = lambda do |target, type|
          target = target.sub(/[.,;\/]+\z/, "")
          next if target.empty? || seen[target]

          seen[target] = true
          result << Model.asset(target, type)
        end
        text.scan(URL_RE) do |url|
          if url.include?("play.google.com") && (m = url.match(APP_RE))
            add.call(m[1], "mobile")
          else
            add.call(url, "web")
          end
        end
        text.each_line do |line|
          line = line.strip.sub(/\A- /, "")
          add.call(line, "domain") if line.start_with?("*.") || (line.match?(DOMAIN_RE) && !line.include?(" ") && !line.start_with?("["))
        end
        result
      end

      def fetch_markdown(url)
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        return firecrawl_markdown(url) unless key.empty?

        resp = @http.get(url)
        unless resp.status == 200
          raise "redstorm: status #{resp.status} (set FIRECRAWL_API_KEY to fetch through Firecrawl stealth proxy)"
        end

        resp.body
      end

      def firecrawl_markdown(url)
        require "firecrawl"
        client = (@firecrawl_client ||= Firecrawl::Client.from_env)
        options = Firecrawl::Models::ScrapeOptions.new(
          formats: ["markdown"], wait_for: 8000, proxy: "stealth"
        )
        doc = client.scrape(url, options)
        md = doc.markdown
        raise "redstorm: firecrawl returned no markdown for #{url}" if md.nil? || md.empty?

        md
      end
    end

    register(RedStorm)
  end
end
