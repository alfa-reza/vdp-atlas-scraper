# frozen_string_literal: true

require "json"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Scrapes public programs from whitehub.net (Vietnam).
    class WhiteHub
      def self.platform_name
        "whitehub"
      end

      def self.schema_version
        2
      end

      SLUG_RE = /href="(?:https:\/\/whitehub\.net)?(?:\/en)?\/programs\/([a-z0-9][a-z0-9\-]*)(?:[?#][^"]*)?"/
      PAGE_RE = /href="((?:https:\/\/whitehub\.net)?(?:\/en)?\/programs\?page=\d+(?:&amp;[^"]*)?)"/
      TITLE_RE = /<title[^>]*>(.*?)<\/title>/im
      LD_JSON_RE = %r{<script\b[^>]*type=["']application/ld\+json["'][^>]*>(.*?)</script>}im
      SCRIPT_RE = /<script\b[^>]*>.*?<\/script>/im
      STYLE_RE = /<style\b[^>]*>.*?<\/style>/im
      TAG_RE = /<[^>]+>/
      PAUSED_RE = /^\s*(paused|tạm dừng|program paused|chương trình tạm dừng)\s*\.?\s*$/i
      PAUSED_PHRASE_RE = /\b(chương trình đã tạm dừng|program (is|has been) paused)\b/i
      CLOSED_RE = /^\s*(closed|ended|inactive|đã kết thúc|đã đóng|program closed|program ended|chương trình đã kết thúc)\s*\.?\s*$/i
      ENDED_PHRASE_RE = /\b((this|the) program (is|has been) (closed|ended)|program has (ended|closed)|chương trình đã (kết thúc|đóng))\b/i
      AMT_CURR_RE = /([0-9]+(?:[.,][0-9]+)*)\s*(USD|VND)\b/i
      CURR_AMT_RE = /\b(USD|VND)\s*([0-9]+(?:[.,][0-9]+)*)/i
      RANGE_RE = /([0-9]+(?:[.,][0-9]+)*)\s*[-–—]\s*([0-9]+(?:[.,][0-9]+)*)\s*(USD|VND)\b/i
      URL_RE = %r{https?://[^\s<>"{}|\^`\[\]]+}
      DOMAIN_TEXT_RE = /\b(\*\.)?[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+/i
      PACKAGE_TEXT_RE = /[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+/
      BARE_DOMAIN_RE = /\A(\*\.)?([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}\z/i
      MOBILE_LABEL_RE = /\b(android|ios|mobile|package|bundle)\b/i
      THOUSAND_DOT_RE = /\A\d+(\.\d{3})+\z/

      attr_reader :failed_ids, :scopes_by_id

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @listing_meta = {}
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []

        slugs = directory
        slugs.each do |slug|
          program = begin
            fetch_program(slug, today)
          rescue StandardError => e
            @failed_ids << Model.slugify("wh-#{slug}")
            warn "whitehub: skipping #{slug}: #{e.class}: #{e.message}"
            next
          end
          next if program.nil?

          programs << program
          return programs if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      # Fetches the programs directory (and its /en twin) plus any
      # pagination pages linked from them, returning deduplicated slugs
      # in first-seen order and collecting ld+json ItemList metadata.
      def directory
        queue = [
          "https://whitehub.net/programs",
          "https://whitehub.net/en/programs"
        ]
        visited = {}
        seen_slug = {}
        slugs = []

        idx = 0
        while idx < queue.length
          break if visited.length >= 40

          page_url = queue[idx]
          idx += 1
          next if visited[page_url]

          visited[page_url] = true
          begin
            body, status = fetch(page_url)
          rescue StandardError => e
            raise "whitehub: incomplete directory fetch #{page_url}: #{e.message}"
          end
          raise "whitehub: incomplete directory fetch #{page_url}: status #{status}" unless status == 200

          extract_listing_ld_json(body)

          body.scan(SLUG_RE) do |m|
            slug = m[0].to_s.strip.downcase
            next if slug.empty? || seen_slug[slug]

            seen_slug[slug] = true
            slugs << slug
          end
          body.scan(PAGE_RE) do |m|
            href = html_unescape(m[0].to_s.strip)
            next if href.empty?

            resolved = href.start_with?("http") ? href : "https://whitehub.net#{href}"
            queue << resolved unless visited[resolved]
          end
        end

        slugs
      end

      def extract_listing_ld_json(html)
        @listing_meta ||= {}
        each_ld_json_node(html) do |node|
          next unless node["@type"] == "ItemList" && node["itemListElement"].is_a?(Array)

          node["itemListElement"].each do |item|
            next unless item.is_a?(Hash)

            url = item["url"].to_s.strip
            next unless (sm = url.match(%r{/programs/([a-z0-9][a-z0-9-]*)(?:[/?#]|$)}i))

            slug = sm[1].downcase
            pos = item["position"].is_a?(Integer) && item["position"].positive? ? item["position"] : nil
            name = item["name"].to_s.strip
            name = nil if name.empty?
            existing = @listing_meta[slug]
            # Prefer /en/ listing metadata when both locales expose the item.
            if existing.nil? || (url.include?("/en/") && !existing[:url].to_s.include?("/en/"))
              @listing_meta[slug] = {
                position: pos,
                name: name,
                url: url.empty? ? nil : url
              }
            end
          end
        end
      end

      def extract_detail_ld_json(html)
        language = nil
        logo_url = nil
        each_ld_json_node(html) do |node|
          next unless node["@type"] == "WebPage"

          lang = node["inLanguage"].to_s.strip
          language ||= lang unless lang.empty?
          img = node["primaryImageOfPage"]
          if img.is_a?(Hash)
            u = img["url"].to_s.strip
            logo_url ||= u if valid_http_url?(u)
          end
        end
        { language: language, logo_url: logo_url }
      end

      def each_ld_json_node(html)
        html.to_s.scan(LD_JSON_RE) do |match|
          parsed = begin
            JSON.parse(match[0])
          rescue JSON::ParserError
            nil
          end
          next if parsed.nil?

          nodes = []
          if parsed.is_a?(Hash) && parsed["@graph"].is_a?(Array)
            nodes.concat(parsed["@graph"])
          elsif parsed.is_a?(Array)
            nodes.concat(parsed)
          elsif parsed.is_a?(Hash)
            nodes << parsed
          end
          nodes.each { |n| yield n if n.is_a?(Hash) }
        end
      end

      # Fetches one program; returns nil only for programs intentionally
      # excluded (closed/ended/inactive). HTTP/parse/enrichment failures raise
      # so scrape records them in failed_ids.
      def fetch_program(slug, _today)
        @scopes_by_id ||= {}
        @listing_meta ||= {}

        detail_url = "https://whitehub.net/programs/#{slug}"
        en_detail_url = "https://whitehub.net/en/programs/#{slug}"
        begin
          body, status = fetch(en_detail_url)
        rescue StandardError => e
          raise "fetch program #{slug}: #{e.message}"
        end
        raise "fetch program #{slug}: status #{status}" unless status == 200

        name = name_from_title(title_text(body))
        raise "missing program name for #{slug}" if name.empty?

        lines = visible_lines(body)
        return nil if closed?(lines)

        header = extract_detail_header(body)
        if header[:status_label]&.match?(/\A(?:closed|ended|inactive|đã\s+kết\s+thúc|đã\s+đóng)\z/i)
          return nil
        end

        submission_state = if header[:status_label]&.match?(/\A(?:paused|tạm\s+dừng)\z/i) || paused?(lines)
                             "paused"
                           else
                             "open"
                           end

        ld_detail = extract_detail_ld_json(body)

        scope_in = []
        scope_out = []
        # The structured targets table is the authoritative scope source.
        # When it is absent (including a redirect back to the detail page or
        # a 404) and the page does not explicitly say there are no targets,
        # scope is unknown: counts stay null and no sidecar entry is
        # recorded, rather than claiming zero targets. An explicit
        # "No targets listed" page is a known empty scope (counts 0).
        targets_known = false
        targets_url = "https://whitehub.net/en/programs/#{slug}/targets"
        begin
          tbody, tstatus = fetch(targets_url)
        rescue StandardError => e
          raise "fetch targets #{slug}: #{e.message}"
        end
        if tstatus == 200
          scope_in, scope_out, targets_known = parse_targets_html(tbody)
          unless targets_known
            scope_in, scope_out, targets_known = parse_targets_table(visible_lines(tbody))
          end
          targets_known ||= no_targets_listed?(tbody)
        elsif tstatus != 404
          raise "fetch targets #{slug}: status #{tstatus}"
        end
        if targets_known
          pol_in, pol_out = policy_scope(lines)
          scope_in = merge_assets(scope_in, pol_in, scope_out)
          scope_out = merge_assets(scope_out, pol_out, scope_in)
        end

        reward_tiers = []
        bounty_url = "https://whitehub.net/en/programs/#{slug}/bounty"
        begin
          bbody, bstatus = fetch(bounty_url)
        rescue StandardError => e
          raise "fetch bounty #{slug}: #{e.message}"
        end
        if bstatus == 200
          reward_tiers = parse_bounty_table_html(bbody)
          bounty_min, bounty_max, bounty_curr, bounty_ok = reward_range_from_bounty_text(visible_lines(bbody))
        elsif bstatus != 404
          raise "fetch bounty #{slug}: status #{bstatus}"
        else
          bounty_min = bounty_max = nil
          bounty_curr = ""
          bounty_ok = false
        end

        reward_min, reward_max, reward_currency, offers = derive_rewards(
          reward_tiers: reward_tiers,
          bounty_fallback: [bounty_min, bounty_max, bounty_curr, bounty_ok],
          detail_text: visible_text(lines)
        )

        targets = scope_in.map { |a| a["target"] }
        website = derive_website(scope_in)
        country_code = Country.derive(targets, website: website)
        country_basis = "domain"
        if country_code == "GLOBAL"
          country_code = "VN"
          country_basis = "platform"
        end

        pid = "wh-#{slug}"
        listing = @listing_meta[slug] || {}

        if targets_known
          Model.record_scope(@scopes_by_id, pid, scope_in, scope_out, has_reward_max: !reward_max.nil?)
        end

        platform_data = {
          "slug" => slug,
          "company_name" => header[:company_name],
          "visibility" => header[:visibility],
          "status_label" => header[:status_label],
          "managed_by_whitehub" => header[:managed_by_whitehub],
          "reward_range_label" => header[:reward_range_label],
          "accepted_reports" => header[:accepted_reports],
          "rewarded_reports" => header[:rewarded_reports],
          "listing_position" => listing[:position],
          "listing_name" => listing[:name],
          "listing_url" => listing[:url],
          "language" => ld_detail[:language],
          "logo_url" => ld_detail[:logo_url],
          "reward_tiers" => reward_tiers
        }

        Model.program(
          id: pid,
          platform: "whitehub",
          name: name,
          program_url: detail_url,
          website: website,
          country_code: country_code,
          country_basis: country_basis,
          org_type: OrgType.derive(targets, website: website),
          offers_bounties: offers,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: targets_known ? scope_in.length : nil,
          scope_out_count: targets_known ? scope_out.length : nil,
          submission_state: submission_state,
          managed: !!header[:managed_by_whitehub],
          platform_data: platform_data
        )
      end

      def extract_detail_header(html)
        body_idx = html.index(/<body\b/i)
        body = body_idx ? html[body_idx..] : html

        company_m = body.match(/class="program-company"[^>]*>(.*?)<\/div>/m)
        company_name = company_m ? clean_inline(company_m[1]) : nil

        visibility = nil
        status_label = nil
        managed_by_whitehub = nil
        badges_m = body.match(/class="program-badges-row"[^>]*>(.*?)<\/div>/m)
        if badges_m
          managed_by_whitehub = false
          badge_texts = badges_m[1].scan(/<span[^>]*class="[^"]*\bbadge-(?:label|brand)\b[^"]*"[^>]*>(.*?)<\/span>/m).map { |m| clean_inline(m[0]) }.compact
          if badge_texts.empty?
            badge_texts = badges_m[1].scan(/<span[^>]*>(.*?)<\/span>/m).map { |m| clean_inline(m[0]) }.compact
          end
          badge_texts.each do |txt|
            if txt.match?(/\A(?:managed\s+by\s+whitehub|quản\s+lý\s+bởi\s+whitehub)\z/i)
              managed_by_whitehub = true
            elsif txt.match?(/\A(?:public|private|invite[- ]?only|công\s+khai|riêng\s+tư)\z/i)
              visibility ||= txt
            elsif txt.match?(/\A(?:paused|ended|closed|inactive|tạm\s+dừng|đã\s+kết\s+thúc|đã\s+đóng)\z/i)
              status_label ||= txt
            end
          end
        end

        reward_range_label = nil
        accepted_reports = nil
        rewarded_reports = nil
        body.scan(/class="stat-line"[^>]*>.*?class="stat-label"[^>]*>(.*?)<\/span>\s*<span[^>]*class="stat-val"[^>]*>(.*?)<\/span>/m) do |lbl_raw, val_raw|
          lbl = clean_inline(lbl_raw).to_s.downcase
          val = clean_inline(val_raw)
          next if val.nil?

          if lbl.include?("reward range") || lbl.include?("trao thưởng") && !lbl.include?("báo cáo")
            reward_range_label = val
          elsif lbl.include?("accepted reports") || lbl.include?("báo cáo được chấp nhận")
            digits = val.gsub(/[^0-9]/, "")
            accepted_reports = digits.to_i unless digits.empty?
          elsif lbl.include?("rewarded reports") || lbl.include?("báo cáo được trao thưởng")
            digits = val.gsub(/[^0-9]/, "")
            rewarded_reports = digits.to_i unless digits.empty?
          end
        end

        {
          company_name: company_name,
          visibility: visibility,
          status_label: status_label,
          managed_by_whitehub: managed_by_whitehub,
          reward_range_label: reward_range_label,
          accepted_reports: accepted_reports,
          rewarded_reports: rewarded_reports
        }
      end

      def parse_bounty_table_html(html)
        tbl_m = html.match(/<table[^>]*class="[^"]*\bbounty-table\b[^"]*"[^>]*>(.*?)<\/table>/m)
        return [] unless tbl_m

        tbody_m = tbl_m[1].match(/<tbody[^>]*>(.*?)<\/tbody>/m)
        return [] unless tbody_m

        tiers = []
        tbody_m[1].scan(/<tr[^>]*>(.*?)<\/tr>/m) do |tr_inner|
          row = tr_inner[0]
          tds = row.scan(/<td[^>]*>(.*?)<\/td>/m).map { |m| m[0] }
          sev_m = row.match(/class="[^"]*\bseverity-badge\b[^"]*"[^>]*>(.*?)<\/span>/m)
          severity = sev_m ? clean_inline(sev_m[1]) : (tds[0] ? clean_inline(tds[0]) : nil)
          next if severity.nil? || severity.empty?

          reward_cell = tds[1] || row
          points = nil
          if (pt_m = reward_cell.match(/class="point-num"[^>]*>(.*?)<\/strong>/m))
            p_val, p_ok = parse_amount(clean_inline(pt_m[1]))
            points = normalize_number(p_val) if p_ok
          end

          reward_min = nil
          reward_max = nil
          currency = nil
          money_idx = reward_cell.index(/class="reward-money-item"/m)
          if money_idx
            mhtml = reward_cell[money_idx..]
            nums = mhtml.scan(/class="money-num"[^>]*>(.*?)<\/strong>/m).filter_map do |nm|
              v, ok = parse_amount(clean_inline(nm[0]))
              ok ? normalize_number(v) : nil
            end
            curr_m = mhtml.match(/class="currency-label"[^>]*>(.*?)<\/span>/m)
            currency = curr_m ? clean_inline(curr_m[1])&.upcase : nil
            if nums.length >= 2
              reward_min = nums.min
              reward_max = nums.max
            elsif nums.length == 1
              reward_min = nums[0]
              reward_max = nums[0]
            end
          end

          tiers << {
            "severity" => severity,
            "points" => points,
            "reward_min" => reward_min,
            "reward_max" => reward_max,
            "currency" => currency
          }
        end
        tiers
      end

      # Returns [in_scope, out_scope, targets_known]. targets_known is
      # false when no targets table is present, so callers can emit null
      # counts instead of a fabricated zero.
      def parse_targets_html(html)
        tbl_m = html.match(/<table[^>]*class="[^"]*\btargets-table\b[^"]*"[^>]*>(.*?)<\/table>/m)
        return [[], [], false] unless tbl_m

        tbody_m = tbl_m[1].match(/<tbody[^>]*>(.*?)<\/tbody>/m)
        return [[], [], false] unless tbody_m

        in_scope = []
        out_scope = []
        seen_in = {}
        seen_out = {}
        data_rows = 0

        tbody_m[1].scan(/<tr[^>]*>(.*?)<\/tr>/m) do |tr_inner|
          tds = tr_inner[0].scan(/<td[^>]*>(.*?)<\/td>/m).map { |m| m[0] }
          next if tds.length < 3

          data_rows += 1

          name_cell = tds[0]
          type_label = clean_inline(tds[1])
          scope_label = norm_line(clean_inline(tds[2]).to_s)
          is_in = scope_label == "in scope" || scope_label == "trong phạm vi"
          is_out = scope_label == "out of scope" || scope_label == "ngoài phạm vi"
          next unless is_in || is_out

          href_m = name_cell.match(/href="([^"]+)"/i)
          href = href_m ? html_unescape(href_m[1]).strip : nil
          display_name = clean_inline(name_cell)
          next if display_name.nil? && href.nil?

          candidate = href && valid_http_url?(href) ? href : display_name
          asset = classify_target(candidate, type_label, name: display_name)
          next unless asset

          key = "#{asset['target']}\x00#{asset['type']}"
          if is_in && !seen_in[key]
            seen_in[key] = true
            in_scope << asset
          elsif is_out && !seen_out[key]
            seen_out[key] = true
            out_scope << asset
          end
        end

        # A table whose data rows all failed to parse is not evidence of
        # an empty scope.
        known = data_rows.zero? || !(in_scope.empty? && out_scope.empty?)
        [in_scope, out_scope, known]
      end

      def no_targets_listed?(html)
        visible_lines(html).any? { |ln| ln.match?(/\Ano targets(?: listed)?\.?\z/i) }
      end

      def derive_rewards(reward_tiers:, bounty_fallback:, detail_text:)
        cash_tiers = reward_tiers.select { |t| t["reward_max"]&.positive? && !t["currency"].to_s.empty? }
        unless cash_tiers.empty?
          max_tier = cash_tiers.max_by { |t| t["reward_max"] }
          curr = max_tier["currency"]
          same_curr = cash_tiers.select { |t| t["currency"] == curr }
          mins = same_curr.filter_map { |t| t["reward_min"] if t["reward_min"]&.positive? }
          maxs = same_curr.filter_map { |t| t["reward_max"] if t["reward_max"]&.positive? }
          return [mins.min, maxs.max, curr, true]
        end

        b_min, b_max, b_curr, b_ok = bounty_fallback
        if b_ok && b_max&.positive?
          return [b_min ? normalize_number(b_min) : nil, normalize_number(b_max), b_curr, true]
        end

        d_max, d_curr, d_ok = reward_from_text(detail_text)
        if d_ok && d_max.positive?
          return [nil, normalize_number(d_max), d_curr, true]
        end

        [nil, nil, nil, false]
      end

      # Minimal HTML entity unescape (stdlib-only constraint excludes the
      # cgi library): named amp/lt/gt/quot/apos/nbsp plus numeric
      # decimal/hex character references.
      def html_unescape(s)
        s.to_s.gsub(/&(#[xX][0-9a-fA-F]+|#\d+|[a-zA-Z][a-zA-Z0-9]*);/) do
          entity = Regexp.last_match(1)
          case entity.downcase
          when "amp" then "&"
          when "lt" then "<"
          when "gt" then ">"
          when "quot" then '"'
          when "apos" then "'"
          when "nbsp" then " "
          else
            if entity.start_with?("#x", "#X")
              codepoint_to_char(entity[2..].to_i(16))
            elsif entity.start_with?("#")
              codepoint_to_char(entity[1..].to_i(10))
            else
              "&#{entity};"
            end
          end
        end
      end

      def codepoint_to_char(cp)
        return "" if cp.zero? || cp > 0x10FFFF || (0xD800..0xDFFF).include?(cp)

        cp.chr(Encoding::UTF_8)
      rescue RangeError
        ""
      end

      def clean_inline(html_fragment)
        s = html_unescape(html_fragment.to_s.gsub(TAG_RE, " "))
        s = s.tr("\u00A0", " ").split.join(" ").strip
        s.empty? ? nil : s
      end

      def valid_http_url?(u)
        u = u.to_s.strip
        return false unless u.start_with?("http://", "https://")

        !Country.raw_host_of(u).empty?
      end

      def title_text(html_str)
        m = TITLE_RE.match(html_str.to_s)
        return "" unless m

        s = m[1].gsub(TAG_RE, " ")
        s = html_unescape(s)
        s.split.join(" ")
      end

      def visible_lines(html_str)
        s = html_str.to_s.gsub(SCRIPT_RE, "")
        s = s.gsub(STYLE_RE, "")
        s = s.gsub(TAG_RE, "\n")
        s = html_unescape(s)
        lines = []
        s.split("\n").each do |ln|
          ln = ln.split.join(" ")
          lines << ln unless ln.empty?
        end
        lines
      end

      def visible_text(lines)
        lines.join("\n")
      end

      def name_from_title(title)
        t = html_unescape(title.to_s.strip).split.join(" ")
        return "" if t.empty?

        idx = t.index(" | ")
        t = t[0...idx].strip if idx

        lower = t.downcase
        ["mức thưởng bug bounty ", "phạm vi kiểm thử bug bounty ", "phạm vi kiểm thử "].each do |prefix|
          if lower.start_with?(prefix)
            t = t[prefix.length..].strip
            lower = t.downcase
            break
          end
        end

        if lower.start_with?("bug bounty")
          rest = t["bug bounty".length..].strip
          rest = rest.sub(/\A[\s:\-–—]+/, "")
          t = rest.strip
          lower = t.downcase
        end

        ["’s bug bounty", "'s bug bounty"].each do |sep|
          i = lower.index(sep)
          if i && i.positive?
            t = t[0...i].strip
            lower = t.downcase
            break
          end
        end
        if (i = lower.index(" bug bounty")) && i.positive?
          t = t[0...i].strip
        end

        if (i = t.index(": ")) && i.positive?
          suffix = t[(i + 2)..].strip.downcase
          ["phạm vi", "mức thưởng", "scope", "reward", "bounty"].each do |kw|
            if suffix.include?(kw)
              t = t[0...i].strip
              break
            end
          end
        end
        t = t.strip.sub(/\A[\s:\-–—.]+/, "").sub(/[\s:\-–—.]+$/, "")
        return "" if t.empty? || t.casecmp("whitehub").zero?

        t
      end

      def closed?(lines)
        lines.any? { |ln| ln.match?(CLOSED_RE) || ln.match?(ENDED_PHRASE_RE) }
      end

      def paused?(lines)
        lines.any? { |ln| ln.match?(PAUSED_RE) || ln.match?(PAUSED_PHRASE_RE) }
      end

      def reward_from_text(text)
        best = 0.0
        currency = ""
        text.scan(AMT_CURR_RE) do |amt_s, curr|
          amt, ok = parse_amount(amt_s)
          if ok && amt > best
            best = amt
            currency = curr.upcase
          end
        end
        text.scan(CURR_AMT_RE) do |curr, amt_s|
          amt, ok = parse_amount(amt_s)
          if ok && amt > best
            best = amt
            currency = curr.upcase
          end
        end
        return [best, currency, true] if best.positive? && !currency.empty?

        [0.0, "", false]
      end

      def reward_range_from_bounty_text(lines)
        text = lines.join(" ")
        best_hi = 0.0
        best_lo = nil
        currency = ""
        text.scan(RANGE_RE) do |lo_s, hi_s, curr|
          hi, hi_ok = parse_amount(hi_s)
          lo, lo_ok = parse_amount(lo_s)
          if hi_ok && hi > best_hi
            best_hi = hi
            best_lo = lo_ok ? lo : nil
            currency = curr.upcase
          end
        end
        return [best_lo, best_hi, currency, true] if best_hi.positive? && !currency.empty?

        hi, curr, ok = reward_from_text(text)
        ok ? [nil, hi, curr, true] : [nil, nil, "", false]
      end

      def reward_from_bounty_text(lines)
        _lo, hi, curr, ok = reward_range_from_bounty_text(lines)
        ok ? [hi, curr, true] : [0.0, "", false]
      end

      def normalize_number(n)
        n == n.truncate ? n.to_i : n
      end

      def parse_amount(s)
        s = s.to_s.strip.gsub(",", "")
        return [0.0, false] if s.empty?

        s = s.gsub(".", "") if s.match?(THOUSAND_DOT_RE)
        begin
          n = Float(s)
        rescue ArgumentError, TypeError
          return [0.0, false]
        end
        return [0.0, false] unless n.positive?

        [n, true]
      end

      def parse_targets_table(lines)
        in_scope = []
        out_scope = []
        start = -1
        (0...(lines.length - 2)).each do |i|
          name_hdr = norm_line(lines[i]) == "name" || norm_line(lines[i]) == "tên"
          type_hdr = norm_line(lines[i + 1]) == "type" || norm_line(lines[i + 1]) == "kiểu"
          scope_hdr = norm_line(lines[i + 2]) == "scope" || norm_line(lines[i + 2]) == "phạm vi"
          if name_hdr && type_hdr && scope_hdr
            start = i + 3
            break
          end
        end
        return [in_scope, out_scope, false] if start.negative?

        seen_in = {}
        seen_out = {}
        data_rows = 0
        i = start
        while i + 2 < lines.length
          status = norm_line(lines[i + 2])
          is_in = status == "in scope" || status == "trong phạm vi"
          is_out = status == "out of scope" || status == "ngoài phạm vi"
          unless is_in || is_out
            i += 1
            next
          end
          data_rows += 1
          asset = classify_target(lines[i], lines[i + 1], name: lines[i])
          if asset
            key = "#{asset['target']}\x00#{asset['type']}"
            if is_in && !seen_in[key]
              seen_in[key] = true
              in_scope << asset
            end
            if is_out && !seen_out[key]
              seen_out[key] = true
              out_scope << asset
            end
          end
          i += 3
        end
        known = data_rows.zero? || !(in_scope.empty? && out_scope.empty?)
        [in_scope, out_scope, known]
      end

      # Maps WhiteHub's explicit Type column onto the emitted asset type.
      # Returns nil for an absent or unrecognized label, and "web" for
      # website-like labels (refined to "domain" for bare domains below).
      def explicit_asset_type(type_label)
        label = type_label.to_s.strip.downcase.split.join(" ")
        return nil if label.empty?

        case label
        when "website", "web", "url", "domain", "wildcard" then "web"
        when "android", "android app" then "android"
        when "ios", "ios app" then "ios"
        when "desktop", "desktop app", "desktop software", "extension" then "desktop"
        when "source code", "sourcecode", "source", "code", "repository" then "source_code"
        when "api" then "api"
        when "mobile", "mobile app", "package", "bundle" then "mobile"
        when "other" then "other"
        else
          if label.match?(/\bandroid\b/) then "android"
          elsif label.match?(/\bios\b/) then "ios"
          elsif label.match?(/source\s*code/) then "source_code"
          elsif label.match?(/\bdesktop\b/) then "desktop"
          elsif label.match?(/\bapi\b/) then "api"
          elsif label.match?(/website|\bweb\b/) then "web"
          elsif label.match?(MOBILE_LABEL_RE) then "mobile"
          elsif label.match?(/\bother\b/) then "other"
          end
        end
      end

      # Every structured targets-table row is preserved, including
      # non-HTTP entries such as "Desktop Software" or "Testing
      # WhiteHub". The explicit Type column wins over URL shape, so a
      # store or repository link typed Android/iOS/Desktop/Source Code
      # is not flattened to "web".
      def classify_target(target, type_label, name: nil)
        t = target.to_s.strip.sub(/[.,;:]+\z/, "")
        return nil if t.empty?

        tl = type_label.to_s.strip
        tl = nil if tl.empty?
        nm = name.to_s.strip
        nm = t if nm.empty?

        explicit = explicit_asset_type(tl)
        lower = t.downcase
        is_url = lower.start_with?("http://") || lower.start_with?("https://")
        valid_url = is_url && !Country.raw_host_of(clean_url(t)).empty?
        mobile_package = tl.to_s.match?(MOBILE_LABEL_RE) && looks_like_package_id?(t)
        bare_domain = !is_url && t.match?(BARE_DOMAIN_RE) && !mobile_package

        # A malformed URL keeps its display name as the target instead of
        # dropping the row. Package/bundle ids keep their original case.
        target_value = if valid_url
                         clean_url(t)
                       elsif is_url
                         nm
                       elsif bare_domain && (explicit.nil? || explicit == "web")
                         t.downcase
                       else
                         t
                       end

        type = explicit
        if type.nil? || type == "web"
          type = if valid_url
                   "web"
                 elsif mobile_package
                   "mobile"
                 elsif bare_domain
                   "domain"
                 elsif explicit == "web"
                   "web"
                 else
                   "other"
                 end
        end

        Model.asset(target_value, type, name: nm, type_label: tl)
      end

      def policy_scope(lines)
        in_scope = []
        out_scope = []
        lines.each_with_index do |line, i|
          kind = scope_heading_kind(line)
          next if kind.zero?

          j = i + 1
          while j < lines.length && j <= i + 30
            break if stop_heading?(lines[j])

            extract_assets_from_line(lines[j]).each do |asset|
              if kind == 2
                out_scope = append_asset(out_scope, asset)
              else
                in_scope = append_asset(in_scope, asset)
              end
            end
            j += 1
          end
        end
        [in_scope, out_scope]
      end

      def scope_heading_kind(line)
        n = trim_one_suffix(norm_line(line), ":")
        case n
        when "out of scope", "out-of-scope", "out of scope items", "ngoài phạm vi", "ngoài phạm vi chương trình"
          2
        when "scope", "in scope", "in-scope", "program scope", "program targets",
             "phạm vi", "phạm vi chương trình",
             "program policy", "chính sách chương trình"
          1
        else
          0
        end
      end

      def stop_heading?(line)
        return true unless scope_heading_kind(line).zero?

        n = trim_one_suffix(norm_line(line), ":")
        case n
        when "required policies", "qualifying vulnerabilities", "overview",
             "chính sách bắt buộc", "các lỗ hổng cần tập trung",
             "các lỗi không hợp lệ", "các lỗi hợp lệ", "phần mềm bên thứ ba",
             "nhà nghiên cứu", "tổng quan", "cách hoạt động",
             "nguyên tắc hoạt động", "đối tượng của chương trình"
          true
        else
          false
        end
      end

      def extract_assets_from_line(line)
        assets = []
        line.scan(URL_RE) do |u|
          cleaned = clean_url(u)
          next if cleaned.empty? || Country.raw_host_of(cleaned).empty?

          assets = append_asset(assets, Model.asset(cleaned, "web", name: cleaned, type_label: nil))
        end
        rest = line.gsub(URL_RE, " ")

        if line.match?(MOBILE_LABEL_RE)
          rest.scan(PACKAGE_TEXT_RE) do |_m|
            tok = Regexp.last_match(0)
            next unless looks_like_package_id?(tok)

            assets = append_asset(assets, Model.asset(tok, "mobile", name: tok, type_label: nil))
            rest = rest.split(tok).join(" ")
          end
        end

        rest.scan(DOMAIN_TEXT_RE) do |_m|
          tok = Regexp.last_match(0)
          tok = tok.to_s.strip.sub(/[.,;:]+\z/, "")
          next unless tok.match?(BARE_DOMAIN_RE)

          assets = append_asset(assets, Model.asset(tok.downcase, "domain", name: tok.downcase, type_label: nil))
        end
        assets
      end

      def merge_assets(base, extra, other)
        base = base ? base.dup : []
        seen = {}
        base.each { |a| seen[a["target"]] = true }
        other.each { |a| seen[a["target"]] = true }
        extra.each do |a|
          next if seen[a["target"]]

          seen[a["target"]] = true
          base << a
        end
        base
      end

      def append_asset(assets, asset)
        return assets if assets.any? { |a| a["target"] == asset["target"] && a["type"] == asset["type"] }

        assets << asset
        assets
      end

      def clean_url(u)
        u = u.to_s.strip.sub(/[.,;:]+\z/, "")
        u = u[0...-1] if u.end_with?(")") && !u.include?("(")
        u = u[0...-1] if u.end_with?("]") && !u.include?("[")
        u
      end

      def looks_like_package_id?(s)
        return false if s.count(".") < 2 || s.match?(/[ \t\/]/)

        m = PACKAGE_TEXT_RE.match(s)
        !m.nil? && m[0].length == s.length
      end

      def derive_website(scope_in)
        scope_in.each do |a|
          next unless %w[web domain].include?(a["type"])

          lower = a["target"].to_s.strip.downcase
          next unless lower.start_with?("http://") || lower.start_with?("https://")

          host = host_of(a["target"])
          return "https://#{host}" unless host.empty?
        end
        nil
      end

      def host_of(s)
        Country.host_of(s)
      end

      def norm_line(s)
        s = s.to_s.strip
        s = trim_one_suffix(s, ".")
        s.strip.downcase.split.join(" ")
      end

      def trim_one_suffix(s, suffix)
        s.end_with?(suffix) ? s[0...-suffix.length] : s
      end

      def fetch(url)
        resp = @http.get(url)
        body = resp.body.to_s.dup
        body.force_encoding("UTF-8")
        body = body.scrub unless body.valid_encoding?
        [body, resp.status]
      end
    end

    register(WhiteHub)
  end
end
