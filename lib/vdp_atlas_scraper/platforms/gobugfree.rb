# frozen_string_literal: true

require "uri"

module VdpAtlasScraper
  module Platforms
    # GoBugFree scrapes public programs from gobugfree.com.
    class GoBugFree
      def self.platform_name
        "gobugfree"
      end

      def self.schema_version
        2
      end

      # Extracts engagement links from the programs directory HTML.
      LIST_RE = %r{href="((?:https?://)?app\.gobugfree\.com/public/engagements/[^"]+)"}
      # Extracts the page title before the first " | " separator.
      TITLE_RE = /<title>([^<]*?)\s*\|\s*/
      # Matches the active state marker in legacy visible text.
      ACTIVE_RE = /^\s*active\s*$/i
      # Matches a max bounty text like "CHF 5,000 Max Bounty".
      BOUNTY_RE = /(CHF|EUR|USD)\s*([0-9][0-9,]*)\s*(?:max|maximum)?\s*bounty/i
      # Splits the legacy document into labelled sections by header text.
      SECTION_RE = /^\s*(scope|in\s*scope|out\s*of\s*scope|out\s*of\s*scope\s*items)\s*[:.\-]?\s*$/i
      # Extracts http(s) URLs from text.
      URL_RE = %r{https?://[^\s<>"{}|\^`\[\]]+}
      # Removes <script> and <style> blocks and their content.
      SCRIPT_RE = /<script\b[^>]*>.*?<\/script>/m
      STYLE_RE = /<style\b[^>]*>.*?<\/style>/m
      TAG_RE = /<[^>]+>/
      # Splits a legacy in-scope / out-of-scope entry line like:
      #   Web MyAsset - this is a description
      ENTRY_RE = %r{^\s*([A-Za-z][A-Za-z0-9 /&-&]*?)\s*[-:]\s*(.+)$}
      # Extracts Launch URL - https://... patterns.
      LAUNCH_URL_RE = %r{launch\s*url\s*[-:]\s*(https?://\S+)}i
      BARE_DOMAIN_RE = /\A(?:\*\.)?[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\z/i
      AMOUNT_RANGE_RE = /(CHF|EUR|USD)\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*[–—-]\s*(?:(?:CHF|EUR|USD)\s*)?([0-9][0-9,]*(?:\.[0-9]+)?)/i
      SINGLE_AMOUNT_RE = /(CHF|EUR|USD)\s*([0-9][0-9,]*(?:\.[0-9]+)?)/i

      attr_reader :failed_ids, :scopes_by_id

      # Fetches the programs directory, then each engagement page.
      # It stops after limit programs when limit > 0.
      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []

        # 1. Fetch the directory page and extract engagement links.
        list_url = "https://gobugfree.com/programs"
        begin
          body, status = fetch(list_url)
        rescue StandardError => e
          raise "gobugfree: fetch programs list: #{e.message}"
        end
        raise "gobugfree: fetch programs list: status #{status}" unless status == 200

        links = extract_links(body)
        return programs if links.empty?

        links.each do |link|
          u = link.strip
          next if u.empty?

          begin
            program = fetch_program(u, today)
          rescue StandardError => e
            if (raw_id = id_from_url(u))
              @failed_ids << Model.slugify("gbf-#{raw_id}")
            end
            warn "gobugfree: skipping #{u}: #{e.class}: #{e.message}"
            next
          end
          next if program.nil?

          programs << program
          return programs if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      # Fetches one engagement page and maps it onto the schema.
      # Returns nil when the page is skipped (closed/ended or unparseable).
      def fetch_program(url, today)
        body, status = fetch(url)
        raise "gobugfree: fetch #{url}: status #{status}" unless status == 200

        map_program(body, url, today)
      end

      # Parses server-rendered HTML and maps it to a program record plus sidecar entry.
      def map_program(html_str, url, _today)
        @scopes_by_id ||= {}
        raw_html = html_str.to_s

        # Title before " | " (read from raw HTML before tags are stripped).
        m = TITLE_RE.match(raw_html)
        title = m ? html_unescape(m[1]).strip : ""
        raise "gobugfree: missing title for #{url}" if title.empty?

        text = visible_text(raw_html)
        has_structured = raw_html.include?("data-public-engagement=") || raw_html.include?("data-program-scope")

        meta = extract_hero_metadata(raw_html)
        status_label = meta[:status]
        submission_state = derive_submission_state(status_label, text, has_structured)
        return nil if submission_state.nil?

        bounty_currency_attr, bounty_table = parse_bounty_table(raw_html)
        reward_min, reward_max, reward_currency, bounty_offers = derive_rewards(
          bounty_table: bounty_table,
          bounty_currency_attr: bounty_currency_attr,
          max_bounty_label: meta[:max_bounty_label],
          text: text
        )

        if has_structured
          in_scope, out_scope, in_domains, scope_groups = parse_structured_scope(raw_html)
        else
          sections = section_split(text)
          in_scope, in_domains = parse_scope(sections["inscope"], true)
          out_scope, _out_domains = parse_scope(sections["outscope"], false)
          scope_groups = []
          scope_groups << { "name" => "In Scope", "is_in_scope" => true, "asset_count" => in_scope.length } unless in_scope.empty?
          scope_groups << { "name" => "Out of Scope", "is_in_scope" => false, "asset_count" => out_scope.length } unless out_scope.empty?
        end

        website = nil
        unless in_domains.empty?
          host = host_of_url(in_domains[0])
          website = "https://#{host}" unless host.empty?
        end

        company_slug, program_slug = slugs_from_engagement(meta[:engagement_path], url)
        return nil if company_slug.nil? || program_slug.nil?

        engagement_path = meta[:engagement_path] || "#{company_slug}/#{program_slug}"
        pid = Model.slugify("gbf-#{company_slug}-#{program_slug}")
        country_code = derive_country(in_domains)

        platform_data = {
          "engagement_path" => engagement_path,
          "company_slug" => company_slug,
          "program_slug" => program_slug,
          "company_name" => meta[:company_name],
          "status" => status_label,
          "program_type" => meta[:program_type],
          "visibility" => meta[:visibility],
          "verification_level" => meta[:verification_level],
          "verification_label" => meta[:verification_label],
          "assets_in_scope_stat" => meta[:assets_in_scope_stat],
          "max_bounty_label" => meta[:max_bounty_label],
          "bounty_currency" => bounty_currency_attr || reward_currency,
          "bounty_table" => bounty_table,
          "scope_groups" => scope_groups
        }

        Model.record_scope(@scopes_by_id, pid, in_scope, out_scope, has_reward_max: !reward_max.nil?)

        # GoBugFree renders "Legal Safe Harbor" as a prose section heading without
        # a structured badge or boolean field, so safe_harbor stays "unknown".
        Model.program(
          id: pid,
          platform: "gobugfree",
          name: title,
          program_url: url,
          website: website,
          country_code: country_code,
          country_basis: country_basis(country_code),
          org_type: OrgType.derive(in_scope.map { |a| a["target"] }, website: website),
          offers_bounties: bounty_offers,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: in_scope.length,
          scope_out_count: out_scope.length,
          submission_state: submission_state,
          managed: true,
          platform_data: platform_data
        )
      end

      def derive_submission_state(status_label, text, has_structured)
        if status_label && !status_label.empty?
          case status_label.strip.downcase
          when "active", "open" then return "open"
          when "paused" then return "paused"
          when "closed", "ended", "archived" then return nil
          else return nil
          end
        end
        return nil if has_structured

        ACTIVE_RE.match?(text) ? "open" : nil
      end

      def extract_hero_metadata(html)
        eng_m = html.match(/data-public-engagement="([^"]+)"/)
        badge_m = html.match(/class="gbf-badge[^"]*"[^>]*>(.*?)<\/span>/m)
        status = badge_m ? clean_inline(badge_m[1]) : nil

        company_name = nil
        program_type = nil
        visibility = nil
        verification_label = nil
        verification_level = nil

        tags_m = html.match(/<div\s+class="gbf-program-hero-tags"[^>]*>(.*?)<\/div>/m)
        if tags_m
          tags_html = tags_m[1]
          tags_html.scan(/<span\s+class="gbf-program-hero-tag"([^>]*)>(.*?)<\/span>/m) do |attrs, inner|
            val = clean_inline(inner)
            next if val.nil? || val.empty?

            if (lm = attrs.match(/data-level-tag="([^"]+)"/))
              verification_level = lm[1].strip
              verification_label = val
            elsif val.match?(/\A(?:Bug Bounty|VDP|Vulnerability Disclosure(?: Program)?)\z/i)
              program_type ||= val
            elsif val.match?(/\A(?:Public|Private|Invite[- ]?Only)\z/i)
              visibility ||= val
            else
              company_name ||= val
            end
          end
        end

        assets_stat = nil
        max_bounty_label = nil
        html.scan(/class="gbf-program-hero-stat-value"[^>]*>(.*?)<\/div>\s*<div[^>]*class="gbf-program-hero-stat-label"[^>]*>(.*?)<\/div>/m) do |val_raw, lbl_raw|
          lbl = clean_inline(lbl_raw).to_s.downcase
          val = clean_inline(val_raw)
          next if val.nil?

          if lbl.include?("assets in scope")
            digits = val.gsub(/[^0-9]/, "")
            assets_stat = digits.to_i unless digits.empty?
          elsif lbl.include?("max bounty") || lbl.include?("bounty")
            max_bounty_label = val unless val == "–" || val == "-"
          end
        end

        {
          engagement_path: eng_m ? clean_inline(eng_m[1]) : nil,
          status: status,
          company_name: company_name,
          program_type: program_type,
          visibility: visibility,
          verification_level: verification_level,
          verification_label: verification_label,
          assets_in_scope_stat: assets_stat,
          max_bounty_label: max_bounty_label
        }
      end

      def parse_bounty_table(html)
        tbl_m = html.match(/<div[^>]*data-bounty-table="([^"]*)"[^>]*>(.*?)<\/table>/m)
        return [nil, []] unless tbl_m

        currency_attr = clean_inline(tbl_m[1])
        currency_attr = nil if currency_attr && currency_attr.empty?
        tbody_m = tbl_m[2].match(/<tbody[^>]*>(.*?)<\/tbody>/m)
        return [currency_attr, []] unless tbody_m

        rows = []
        tbody_m[1].scan(/<tr[^>]*>(.*?)<\/tr>/m) do |tr_inner|
          cells = tr_inner[0].scan(/<td[^>]*>(.*?)<\/td>/m).map { |c| clean_inline(c[0]) }
          next if cells.empty? || cells[0].to_s.empty?

          severity = cells[0]
          cvss_range = cells.length >= 3 ? cells[1] : nil
          reward_label = cells.length >= 3 ? cells[2] : cells[1]
          r_min, r_max, r_curr = parse_reward_label(reward_label, currency_attr)
          rows << {
            "severity" => severity,
            "cvss_range" => cvss_range,
            "reward_min" => r_min,
            "reward_max" => r_max,
            "reward_currency" => r_curr,
            "reward_label" => reward_label
          }
        end
        [currency_attr, rows]
      end

      def parse_reward_label(label, fallback_currency)
        return [nil, nil, fallback_currency] if label.nil? || label.empty?

        if (rm = AMOUNT_RANGE_RE.match(label))
          curr = rm[1].upcase
          lo = normalize_number(rm[2].delete(",").to_f)
          hi = normalize_number(rm[3].delete(",").to_f)
          return [lo, hi, curr]
        end
        if (sm = SINGLE_AMOUNT_RE.match(label))
          curr = sm[1].upcase
          val = normalize_number(sm[2].delete(",").to_f)
          return [val, val, curr]
        end
        [nil, nil, fallback_currency]
      end

      def derive_rewards(bounty_table:, bounty_currency_attr:, max_bounty_label:, text:)
        table_mins = bounty_table.filter_map { |r| r["reward_min"] if r["reward_min"]&.positive? }
        table_maxs = bounty_table.filter_map { |r| r["reward_max"] if r["reward_max"]&.positive? }
        unless table_maxs.empty?
          curr = bounty_currency_attr || bounty_table.filter_map { |r| r["reward_currency"] }.first
          return [table_mins.min, table_maxs.max, curr, true]
        end

        if max_bounty_label && !max_bounty_label.match?(/\bno bounty\b/i)
          if (sm = SINGLE_AMOUNT_RE.match(max_bounty_label))
            val = normalize_number(sm[2].delete(",").to_f)
            return [nil, val, sm[1].upcase, true] if val.positive?
          end
        end

        if (bm = BOUNTY_RE.match(text))
          code = bm[1].upcase
          amount = begin
            Float(bm[2].delete(","))
          rescue ArgumentError, TypeError
            0.0
          end
          return [nil, normalize_number(amount), code, true] if amount.positive?
        end

        [nil, nil, nil, false]
      end

      def parse_structured_scope(html)
        sec_m = html.match(/<section[^>]*data-program-scope[^>]*>(.*?)<\/section>/m)
        return [[], [], [], []] unless sec_m

        scope_html = sec_m[1]
        in_scope = []
        out_scope = []
        in_domains = []
        scope_groups = []
        seen_in = {}
        seen_out = {}

        # Extract scope notes ("Not in scope" block) when present.
        notes_m = scope_html.match(/<div[^>]*data-program-scope-notes[^>]*>(.*?)<\/div>\s*(?:<div|<\/div>)/m)
        if notes_m
          note_assets = parse_scope_notes_out(notes_m[1])
          note_assets.each do |a|
            key = "#{a['target']}\x00#{a['type']}"
            next if seen_out[key]

            seen_out[key] = true
            out_scope << a
          end
          scope_groups << { "name" => "Not in scope", "is_in_scope" => false, "asset_count" => note_assets.length } unless note_assets.empty?
        end

        # Extract structured asset blocks split by <h3> headings.
        chunks = scope_html.split(/(?=<h3\b)/i)
        chunks.each do |chunk|
          h3_m = chunk.match(/<h3[^>]*>(.*?)<\/h3>/m)
          next unless h3_m

          group_name = clean_inline(h3_m[1]).to_s
          is_out = group_name.match?(/\b(?:out[- ]?of[- ]?scope|not in scope|excluded)\b/i)
          is_in = !is_out && group_name.match?(/\bin[- ]?scope\b/i)
          is_in_flag = is_out ? false : (is_in ? true : nil)

          group_count = 0
          asset_blocks = chunk.split(/(?=<div[^>]*data-scope-asset=")/i)
          asset_blocks.each do |blk|
            am = blk.match(/data-scope-asset="([^"]*)"/)
            next unless am

            raw_target = html_unescape(am[1]).strip
            next if raw_target.empty?

            tag_m = blk.match(/<span\s+class="gbf-tag[^"]*"[^>]*>(.*?)<\/span>/m)
            label = tag_m ? clean_inline(tag_m[1]) : nil

            desc_m = blk.match(/<div[^>]*data-scope-asset-description[^>]*>(.*?)<\/div>\s*<\/div>/m)
            description = desc_m ? clean_inline(desc_m[1]) : nil

            target, type = normalize_structured_asset(raw_target, label)
            asset = Model.asset(target, type, label: label, description: description)
            key = "#{target}\x00#{type}"

            if is_out
              next if seen_out[key]

              seen_out[key] = true
              out_scope << asset
              group_count += 1
            else
              next if seen_in[key]

              seen_in[key] = true
              in_scope << asset
              group_count += 1
              extract_urls(raw_target).each do |u|
                h = host_of_url(u)
                in_domains << h if !h.empty? && !in_domains.include?(h)
              end
              if in_domains.empty? || !raw_target.match?(URL_RE)
                h = host_of_url(raw_target)
                in_domains << h if !h.empty? && !in_domains.include?(h)
              end
            end
          end

          scope_groups << { "name" => group_name, "is_in_scope" => is_in_flag, "asset_count" => group_count } unless group_name.empty?
        end

        [in_scope, out_scope, in_domains, scope_groups]
      end

      def parse_scope_notes_out(notes_html)
        return [] unless notes_html.match?(/\b(?:not in scope|out[- ]?of[- ]?scope)\b/i)

        assets = []
        seen = {}
        add_item = lambda do |raw|
          txt = clean_inline(raw)
          return if txt.nil? || txt.empty?
          return if txt.match?(/\A(?:not in scope|out[- ]?of[- ]?scope)\s*:?\z/i)

          target = txt
          type = if asset_url?(txt)
                   "web"
                 elsif txt.match?(BARE_DOMAIN_RE)
                   "domain"
                 else
                   "other"
                 end
          key = "#{target}\x00#{type}"
          return if seen[key]

          seen[key] = true
          assets << Model.asset(target, type, label: nil, description: nil)
        end

        li_items = notes_html.scan(/<li\b[^>]*>(.*?)<\/li>/m)
        if !li_items.empty?
          li_items.each { |m| add_item.call(m[0]) }
          return assets
        end

        notes_html.scan(/<p\b[^>]*>(.*?)<\/p>/m).each do |pm|
          plain = html_unescape(pm[0].gsub(TAG_RE, "\n"))
          plain.split("\n").each do |ln|
            s = ln.strip
            next if s.empty?
            next if s.match?(/\A(?:not in scope|out[- ]?of[- ]?scope)\s*:?\z/i)

            if asset_url?(s) || s.match?(BARE_DOMAIN_RE)
              add_item.call(s)
            elsif s.length <= 160 && !s.match?(/\Aall\s+\(sub\)\s*domains/i)
              add_item.call(s)
            end
          end
        end
        assets
      end

      def normalize_structured_asset(raw_target, label)
        type = case label.to_s.strip.downcase
               when "web", "website" then "web"
               when "api" then "api"
               when "mobile", "android", "ios" then "mobile"
               when "desktop", "thick client" then "desktop"
               when "source code", "code" then "code"
               when "network", "infrastructure" then "network"
               else
                 asset_url?(raw_target) ? "web" : "other"
               end
        [raw_target, type]
      end

      def slugs_from_engagement(engagement_path, raw_url)
        if engagement_path && engagement_path.include?("/")
          parts = engagement_path.split("/").reject(&:empty?)
          return [parts[-2].downcase, parts[-1].downcase] if parts.length >= 2
        end
        u = raw_url.to_s.strip
        return [nil, nil] if u.empty?

        trimmed = u.sub(/\Ahttps:\/\//, "").sub(/\Ahttp:\/\//, "")
        trimmed = trim_one_suffix(trimmed, "/")
        parts = trimmed.split("/", -1)
        return [nil, nil] if parts.length < 5

        company = parts[-2].to_s.strip.downcase
        program = parts[-1].to_s.strip.downcase
        return [nil, nil] if company.empty? || program.empty?

        [company, program]
      end

      def id_from_url(raw_url)
        company, program = slugs_from_engagement(nil, raw_url)
        return nil if company.nil? || program.nil?

        "#{company}-#{program}"
      end

      # Extracts engagement links from directory HTML.
      def extract_links(html_str)
        text = strip_scripts(html_str)
        out = []
        seen = {}
        text.scan(LIST_RE) do |match|
          u = match[0].to_s.strip
          next if u.empty?

          u = "https://#{u}" unless u.start_with?("http")
          next if seen[u]

          seen[u] = true
          out << u
        end
        out
      end

      # Removes <script> and <style> blocks and their content.
      def strip_scripts(html_str)
        html_str.to_s.gsub(SCRIPT_RE, "").gsub(STYLE_RE, "")
      end

      # Returns the page text with scripts, styles and tags removed and
      # entities unescaped, whitespace normalized.
      def visible_text(html_str)
        s = strip_scripts(html_str).gsub(TAG_RE, "\n")
        s = html_unescape(s)
        s.split("\n", -1).map { |ln| ln.split.join(" ") }.join("\n")
      end

      def clean_inline(html_fragment)
        s = html_unescape(html_fragment.to_s.gsub(TAG_RE, " "))
        s = s.tr("\u00A0", " ").split.join(" ").strip
        s.empty? ? nil : s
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

      # Splits text into labelled sections (legacy fallback layout).
      def section_split(text)
        matches = []
        offset = 0
        while (m = SECTION_RE.match(text, offset))
          matches << [m.begin(0), m.end(0), m.begin(1), m.end(1), m[1]]
          offset = m.end(0)
          offset += 1 if m.end(0) == m.begin(0)
          break if offset > text.length
        end
        return { "inscope" => text, "outscope" => "" } if matches.empty?

        out = {}
        matches.each_with_index do |(_whole_begin, whole_end, cap_begin, cap_end, _cap), i|
          label = normalize_section_label(text[cap_begin...cap_end].to_s.strip.downcase)
          fin = i + 1 < matches.length ? matches[i + 1][0] : text.length
          chunk = text[whole_end...fin].to_s.strip
          next if chunk.empty?

          if out.key?(label)
            out["#{label}_2"] = chunk
          else
            out[label] = chunk
          end
        end
        if out["inscope"].to_s.empty? && out["inscope_2"].to_s.empty?
          out["inscope"] = !out["scope"].to_s.empty? ? out["scope"] : text
        end
        out
      end

      def normalize_section_label(label)
        label = label.split.join(" ")
        case label
        when "in scope" then "inscope"
        when "out of scope", "out of scope items" then "outscope"
        when "scope" then "scope"
        else label
        end
      end

      # Parses a legacy in-scope or out-of-scope section and returns
      # [assets, derived domains], preserving non-HTTP out-of-scope items.
      def parse_scope(section, _in_scope)
        section = section.to_s
        return [[], []] if section.empty?

        pending_list = []
        section.split("\n", -1).each do |line|
          l = line.strip
          next if l.empty?

          if (m = ENTRY_RE.match(l))
            name = m[1].strip
            desc = m[2].strip
            next if name.empty?

            pending_list << { name: name, lines: [desc] }
            next
          end
          pending_list[-1][:lines] << l unless pending_list.empty?
        end

        assets = []
        domains = []
        seen = {}
        pending_list.each do |p|
          full = p[:lines].join("\n")
          label = p[:name].strip
          desc = full.split.join(" ").strip
          desc = nil if desc.empty?

          # Look for "Launch URL - https://..." patterns first.
          if (lm = LAUNCH_URL_RE.match(full))
            u = trim_one_suffix(lm[1], ".").strip
            if !u.empty? && asset_url?(u)
              key = "#{u}\x00web"
              unless seen[key]
                seen[key] = true
                assets << Model.asset(u, "web", label: label, description: desc)
              end
              h = host_of_url(u)
              domains << h if !h.empty? && !contains_string?(domains, h)
              next
            end
          end

          urls = extract_urls(full)
          if !urls.empty?
            urls.each do |u|
              tgt = trim_one_suffix(u, ".").strip
              next if tgt.empty?

              if asset_url?(tgt)
                key = "#{tgt}\x00web"
                unless seen[key]
                  seen[key] = true
                  assets << Model.asset(tgt, "web", label: label, description: desc)
                end
                h = host_of_url(tgt)
                domains << h if !h.empty? && !contains_string?(domains, h)
                break
              end
            end
            next
          end

          next if label.empty?

          h = host_of_url(label)
          unless h.empty?
            tgt = "https://#{h}"
            key = "#{tgt}\x00web"
            unless seen[key]
              seen[key] = true
              assets << Model.asset(tgt, "web", label: label, description: desc)
            end
            domains << h unless contains_string?(domains, h)
            next
          end

          key = "#{label}\x00other"
          unless seen[key]
            seen[key] = true
            assets << Model.asset(label, "other", label: label, description: desc)
          end
        end

        [assets, domains]
      end

      def extract_urls(text)
        out = []
        seen = {}
        text.to_s.scan(URL_RE) do |u0|
          u = trim_one_suffix(u0, ".").strip
          next if u.empty? || seen[u]

          seen[u] = true
          out << u
        end
        out
      end

      def asset_url?(s)
        s.start_with?("http://") || s.start_with?("https://")
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url)
        resp = @http.get(url)
        body = resp.body.to_s.dup
        body.force_encoding("UTF-8")
        body = body.scrub unless body.valid_encoding?
        [body, resp.status]
      end

      def host_of_url(s)
        Country.host_of(s)
      end

      def contains_string?(ss, s)
        ss.include?(s)
      end

      def derive_country(domains)
        code = Country.derive(domains)
        return "CH" if code == "GLOBAL"

        code
      end

      def country_basis(code)
        code == "CH" ? "platform" : "domain"
      end

      def trim_one_suffix(s, suffix)
        s = s.to_s
        s.end_with?(suffix) ? s[0...-suffix.length] : s
      end

      def normalize_number(n)
        n == n.truncate ? n.to_i : n
      end
    end

    VdpAtlasScraper::Platforms.register(GoBugFree)
  end
end
