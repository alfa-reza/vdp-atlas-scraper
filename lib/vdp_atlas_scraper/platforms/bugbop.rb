# frozen_string_literal: true

require "cgi"
require "strscan"
require "uri"

module VdpAtlasScraper
  module Platforms
    # Bugbop (bugbop.com/public-programs). Both the directory listing and public/
    # restricted program detail pages are server-rendered HTML, so scraping works
    # directly over HTTP without an API token or Firecrawl.
    class Bugbop
      class ParseError < StandardError; end

      def self.platform_name
        "bugbop"
      end

      def self.schema_version
        2
      end

      BASE_URL = "https://bugbop.com"
      LIST_URL = "#{BASE_URL}/public-programs"
      # Bugbop's built-in sandbox/test program listed in the public directory.
      SKIP_UUIDS = ["555f7538-f1de-486c-b0d3-8c9b1ba79eac"].freeze

      UUID_RE = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
      CARD_RE = %r{<li\s+class="relative\b[^>]*>.*?</li>}m
      BLOCK_RE = %r{<(h[1-6]|p|ul|ol|blockquote)\b[^>]*>(.*?)</\1>|<hr\b[^>]*/?>}m

      NON_ASSET_HEADING_RE = /\A(?:vulnerabilities(?:\s+we(?:'|’)?re\s+interested\s+in|\s+out[- ]?of[- ]?scope)?|priority\s+findings|ineligible\s+findings|excluded\s+findings|out[- ]?of[- ]?scope\s+activities(?:\s+and\s+findings)?|known\s+issues|trust\s+model|rewards?|submission\s+guidelines|rate\s+limits?(?:\s*(?:&|and)\s*testing\s+constraints?)?|testing\s+rules|our\s+commitment|disclosure(?:\s+policy)?|legal\s+safe\s+harbou?r|safe\s+harbou?r|reporting(?:\s+and\s+response|\s+a\s+vulnerability|\s+guidelines)?|before\s+you\s+(?:start|test)|test\s+accounts|platform\s+overview|award\s+eligibility|research\s+guidelines|discretion|additional\s+permissions|agent\s+skills|policy\s+updates|welcome|exclusions)\z/i

      ASSET_IN_HEADING_RE = /\A(?:in[- ]?scope(?:\s+assets?)?|testing\s+scope|where\s+to\s+test)\b/i
      ASSET_OUT_HEADING_RE = /\A(?:out[- ]?of[- ]?scope\s+assets?|out\s+of\s+scope|excluded\s+systems(?:\s+and\s+code)?)\z/i
      MIXED_OUT_HEADING_RE = /\Aout[- ]?of[- ]?scope\b/i

      SUB_IN_LABEL_RE = /\Ain\s+scope\z/i
      SUB_OUT_LABEL_RE = /\A(?:out\s+of\s+scope|additional\s+exclusions)\z/i

      MIXED_ASSET_HOST_RE = %r{(?:https?://[^\s<>"')]+|(?:\*\.)?[a-z0-9-]+\.[a-z]{2,}(?:\.[a-z]{2,})*)}i
      SUBDOMAIN_EXCLUSION_RE = /\A(?:non[- ]critical\s+)?subdomains?\.?\z/i
      URL_OR_HOST_RE = %r{https?://[^\s<>"')]+|(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)+}i
      BOUNTIES_PAID_RE = /\A(\d[\d,]*)(?:\s*\(\s*avg:\s*\$([\d,]+(?:\.\d+)?)\s*\))?\z/i

      attr_reader :failed_ids, :scopes_by_id

      def initialize(http: VdpAtlasScraper::HttpClient.new)
        @http = http
        @scopes_by_id = {}
      end

      def scrape(limit: 0)
        @failed_ids = []
        @scopes_by_id = {}
        list_html, status = fetch(LIST_URL)
        raise "bugbop: HTTP #{status} from #{LIST_URL}" unless status == 200

        cards = parse_cards(list_html)
        raise "bugbop: no public programs found at #{LIST_URL}" if cards.empty?

        programs = []
        cards.each do |card|
          next if SKIP_UUIDS.include?(card[:uuid])

          pid = program_id(card[:uuid])
          prog = begin
            build_program(card)
          rescue StandardError => e
            @failed_ids << pid
            warn "bugbop: skipping #{card[:name] || card[:uuid]}: #{e.class}: #{e.message}"
            next
          end
          programs << prog
          break if limit.positive? && programs.length >= limit
        end
        programs
      end

      private

      def fetch(url)
        resp = @http.get(url)
        body = resp.body.to_s.dup.force_encoding("UTF-8").scrub
        [body, resp.status]
      end

      def program_id(uuid)
        "bugbop-#{uuid.downcase}"
      end

      def parse_cards(html)
        seen = {}
        cards = []
        html = html.to_s.dup.force_encoding("UTF-8").scrub
        html.scan(CARD_RE) do |li|
          href_m = li.match(%r{href="/programs/(#{UUID_RE})"}i)
          next unless href_m

          uuid = href_m[1].downcase
          next if seen[uuid]

          seen[uuid] = true
          name_m = li.match(%r{<h2[^>]*>.*?<a[^>]*>.*?</span>\s*(.*?)\s*</a>}m)
          site_m = li.match(%r{<a[^>]*\brel="noopener noreferrer"[^>]*href="([^"]+)"})
          cards << {
            uuid: uuid,
            name: name_m ? clean_text(name_m[1]) : nil,
            website: site_m ? normalize_website(CGI.unescapeHTML(site_m[1])) : nil
          }
        end
        cards
      end

      def build_program(card)
        url = "#{BASE_URL}/programs/#{card[:uuid]}"
        html, status = fetch(url)
        raise ParseError, "HTTP #{status}" unless status == 200

        parse_detail(card, url, html)
      end

      def parse_detail(card, url, html)
        @scopes_by_id ||= {}
        html = html.to_s.dup.force_encoding("UTF-8").scrub
        name = extract_detail_name(html) || card[:name]
        raise ParseError, "missing program name" if name.nil? || name.empty?

        website = extract_detail_website(html) || card[:website]
        access_label, submission_cta, submission_state = derive_submission_state(html)
        bounty_label, bounty_status, offers_bounties, reward_min, reward_max, reward_currency = derive_bounty_info(html)
        bounties_paid = parse_bounties_paid(html)

        desc_html = extract_lexxy_content(html)
        raise ParseError, "missing program description block" if desc_html.nil? || desc_html.strip.empty?

        scope = parse_scope(desc_html)
        in_assets = build_scope_assets(scope[:in_items])
        out_assets = build_scope_assets(scope[:out_items])

        scope_in_count = scope[:has_in_section] && !in_assets.empty? ? in_assets.length : nil
        scope_out_count = scope[:has_out_section] && !out_assets.empty? ? out_assets.length : nil

        domains = extract_scope_domains(scope[:in_items] + scope[:in_domain_hints])

        # Validate required non-default fields before Model.program so parse failures
        # never silently fall back to false / 0 / "open".
        validate_parsed_fields!(
          name: name,
          offers_bounties: offers_bounties,
          submission_state: submission_state,
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count
        )

        pid = program_id(card[:uuid])
        if !scope_in_count.nil? || !scope_out_count.nil?
          Model.record_scope(
            @scopes_by_id,
            pid,
            scope_in_count.nil? ? [] : in_assets,
            scope_out_count.nil? ? [] : out_assets,
            has_reward_max: !reward_max.nil?
          )
        end

        platform_data = {
          "native_id" => card[:uuid].downcase,
          "access_label" => access_label,
          "submission_cta" => submission_cta,
          "bounty_label" => bounty_label,
          "bounty_status" => bounty_status,
          "bounties_paid_label" => bounties_paid[:label],
          "bounties_paid_count" => bounties_paid[:count],
          "bounties_paid_avg" => bounties_paid[:avg],
          "bounties_paid_currency" => bounties_paid[:currency]
        }

        # Legal Safe Harbor is rendered only as a prose heading inside lexxy-content,
        # not as a structured badge or field, so safe_harbor stays "unknown".
        Model.program(
          preserve_nil: true,
          id: pid,
          platform: self.class.platform_name,
          name: name,
          program_url: url,
          website: website,
          country_code: Country.derive(domains, website: website),
          country_basis: "domain",
          org_type: OrgType.derive(domains, website: website),
          offers_bounties: offers_bounties,
          reward_min: reward_min,
          reward_max: reward_max,
          reward_currency: reward_currency,
          safe_harbor: "unknown",
          scope_in_count: scope_in_count,
          scope_out_count: scope_out_count,
          submission_state: submission_state,
          managed: false,
          platform_data: platform_data
        )
      end

      def validate_parsed_fields!(fields)
        raise ParseError, "invalid name" if fields[:name].to_s.empty?
        unless [true, false].include?(fields[:offers_bounties])
          raise ParseError, "indeterminate offers_bounties"
        end
        unless %w[open paused closed invite_only].include?(fields[:submission_state])
          raise ParseError, "indeterminate submission_state"
        end
        unless fields[:scope_in_count].nil? || (fields[:scope_in_count].is_a?(Integer) && fields[:scope_in_count] >= 0)
          raise ParseError, "indeterminate scope_in_count"
        end
        return if fields[:scope_out_count].nil? || (fields[:scope_out_count].is_a?(Integer) && fields[:scope_out_count] >= 0)

        raise ParseError, "indeterminate scope_out_count"
      end

      def extract_detail_name(html)
        # The program name is the page header <h1>; the <title> appends a
        # " Bug Bounty | Bugbop" style suffix. Prefer the styled header
        # <h1> so an <h1> inside the program description cannot win, then
        # the legacy styled <p>, then the first <h1> on the page.
        m = html.match(%r{<h1 class="[^"]*text-xl font-bold text-gray-900[^"]*">(.*?)</h1>}m) ||
            html.match(%r{<p class="text-xl font-bold text-gray-900[^"]*">(.*?)</p>}m) ||
            html.match(%r{<h1[^>]*>(.*?)</h1>}m)
        if m
          txt = clean_text(m[1])
          return txt unless txt.empty?
        end

        title_m = html.match(%r{<title>(.*?)</title>}m)
        return nil unless title_m

        txt = clean_text(title_m[1]).sub(/\s*\|\s*Bugbop\z/i, "").strip
        txt.empty? ? nil : txt
      end

      def extract_detail_website(html)
        m = html.match(%r{<a class="relative truncate hover:underline"[^>]*href="([^"]+)"})
        return nil unless m

        normalize_website(CGI.unescapeHTML(m[1]))
      end

      def extract_stat_text(html, label)
        m = html.match(%r{<span[^>]*>\s*#{Regexp.escape(label)}\s*</span>\s*<span[^>]*>(.*?)</div>}m)
        m ? clean_text(m[1]) : nil
      end

      # Separate program access / submission path from bounty payout state:
      # "Bounty: Paused" pauses payouts, while "Report Bug" / "Request Access"
      # remains active for vulnerability submissions.
      def derive_submission_state(html)
        access_raw = extract_stat_text(html, "Access")
        access = access_raw&.downcase
        raise ParseError, "missing Access stat" if access.nil? || access.empty?

        has_report_cta = html.match?(%r{>Report Bug</a>}i)
        has_request_cta = html.match?(%r{>Request Access</a>}i)
        cta = has_report_cta ? "report_bug" : (has_request_cta ? "request_access" : nil)

        state = case access
                when "public"
                  if has_report_cta
                    "open"
                  elsif has_request_cta
                    "invite_only"
                  else
                    raise ParseError, "public program missing submission CTA"
                  end
                when "restricted"
                  if has_request_cta || has_report_cta
                    "invite_only"
                  else
                    raise ParseError, "restricted program missing access CTA"
                  end
                when "paused"
                  "paused"
                when "closed"
                  "closed"
                else
                  raise ParseError, "unrecognized Access value #{access.inspect}"
                end

        [access_raw, cta, state]
      end

      def derive_bounty_info(html)
        bounty = extract_stat_text(html, "Bounty")
        raise ParseError, "missing Bounty stat" if bounty.nil? || bounty.empty?

        case bounty
        when /\Apaused\z/i
          [bounty, "paused", false, nil, nil, nil]
        when /\Anone\z/i
          [bounty, "none", false, nil, nil, nil]
        when /\Aswag(?:\s+or\s+store\s+credit)?\z/i
          [bounty, "swag_or_store_credit", false, nil, nil, nil]
        when /\A\$([\d,]+(?:\.\d+)?)\s*-\s*\$([\d,]+(?:\.\d+)?)\z/
          r_min = parse_number(Regexp.last_match(1))
          r_max = parse_number(Regexp.last_match(2))
          [bounty, "cash", true, r_min, r_max, "USD"]
        when /\A\$([\d,]+(?:\.\d+)?)\+?\z/
          r_max = parse_number(Regexp.last_match(1))
          [bounty, "cash", true, nil, r_max, "USD"]
        else
          raise ParseError, "unrecognized Bounty value #{bounty.inspect}"
        end
      end

      def parse_bounties_paid(html)
        raw = extract_stat_text(html, "Bounties Paid")
        return { label: nil, count: nil, avg: nil, currency: nil } if raw.nil? || raw.empty?
        return { label: raw, count: nil, avg: nil, currency: nil } if raw.match?(/\Anone\z/i)

        if (m = BOUNTIES_PAID_RE.match(raw))
          count = m[1].delete(",").to_i
          avg = m[2] ? parse_number(m[2]) : nil
          curr = avg ? "USD" : nil
          return { label: raw, count: count, avg: avg, currency: curr }
        end

        { label: raw, count: nil, avg: nil, currency: nil }
      end

      def build_scope_assets(items)
        assets = []
        items.each do |raw|
          target = raw.to_s.strip
          next if target.empty?

          type = if target.match?(%r{play\.google\.com|apps\.apple\.com}i)
                   "mobile"
                 elsif target.match?(URL_OR_HOST_RE)
                   "web"
                 else
                   "other"
                 end
          assets << Model.asset(target, type)
        end
        assets
      end

      def parse_number(str)
        val = Float(str.delete(","))
        val == val.truncate ? val.to_i : val
      end

      def extract_lexxy_content(html)
        start_m = html.match(/<div\b[^>]*class="[^"]*\blexxy-content\b[^"]*"[^>]*>/i)
        return nil unless start_m

        scanner = StringScanner.new(html)
        scanner.pos = start_m.end(0)
        depth = 1
        content_start = scanner.pos

        while depth.positive? && !scanner.eos?
          return nil unless scanner.scan_until(%r{<(/?)div\b[^>]*>}i)

          if scanner[1] == "/"
            depth -= 1
            return html[content_start...(scanner.pos - scanner.matched_size)] if depth.zero?
          else
            depth += 1
          end
        end
        nil
      end

      def parse_scope(desc_html)
        mode = :none
        suppress_colon_sublabels = false
        in_items = []
        in_domain_hints = []
        out_list_items = []
        out_paragraph_items = []
        saw_out_heading = false
        saw_in_heading = false

        desc_html.scan(BLOCK_RE) do |tag, inner|
          if tag.nil?
            # <hr> resets implicit continuation unless a heading follows.
            mode = :none
            next
          end

          if tag.start_with?("h")
            raw_plain = clean_text(inner)
            label = normalize_heading(inner)
            mode, suppress_colon_sublabels, in_hit, out_hit = classify_section_heading(label, raw_plain)
            saw_in_heading ||= in_hit
            saw_out_heading ||= out_hit
            next
          end

          if tag == "p"
            sub, is_colon_only = parse_paragraph_label(inner)
            if sub && !(is_colon_only && suppress_colon_sublabels)
              next_mode, in_hit, out_hit, disable_colon_subs = classify_paragraph_label(sub, mode)
              if next_mode
                mode = next_mode
                saw_in_heading ||= in_hit
                saw_out_heading ||= out_hit
                suppress_colon_sublabels = disable_colon_subs
                next
              end
            end

            plain = clean_text(inner)
            next if plain.empty?

            in_domain_hints << plain if mode == :assets_in
            out_paragraph_items << plain if mode == :assets_out
            next
          end

          next unless tag == "ul" || tag == "ol"

          items = extract_list_items(inner)
          case mode
          when :assets_in
            in_items.concat(items)
          when :assets_out
            out_list_items.concat(items)
          when :mixed_out
            out_list_items.concat(items.select { |it| asset_exclusion_item?(it) })
          end
        end

        out_items = if !out_list_items.empty?
                      out_list_items
                    elsif saw_out_heading
                      out_paragraph_items
                    else
                      []
                    end

        {
          has_in_section: saw_in_heading,
          has_out_section: saw_out_heading,
          in_items: in_items,
          in_domain_hints: in_domain_hints,
          out_items: out_items
        }
      end

      def classify_section_heading(label, raw_plain = label)
        return [:none, true, false, false] if label.empty? || label.match?(NON_ASSET_HEADING_RE)
        if label.match?(ASSET_OUT_HEADING_RE)
          return raw_plain.match?(/\([^)]*(?:not\s+be\s+paid|disqualif|exclude)/i) ? [:mixed_out, false, false, true] : [:assets_out, false, false, true]
        end
        return [:mixed_out, false, false, true] if label.match?(MIXED_OUT_HEADING_RE)
        if label.match?(ASSET_IN_HEADING_RE) && !label.match?(/\b(?:out[- ]?of|not in)\b/i)
          # "Testing scope" holds an "In scope:" sub-label rather than listing assets directly.
          return label.match?(/\Atesting\s+scope\z/i) ? [:none, false, false, false] : [:assets_in, false, true, false]
        end

        [:none, false, false, false]
      end

      def asset_exclusion_item?(text)
        return true if text.match?(SUBDOMAIN_EXCLUSION_RE)

        text.scan(MIXED_ASSET_HOST_RE).any? do |token|
          cleaned = token.sub(/\A\*\./, "").sub(/[.,:;)]+\z/, "")
          candidate = cleaned.match?(%r{\Ahttps?://}i) ? cleaned : "https://#{cleaned}"
          !Country.raw_host_of(candidate).empty?
        end
      end

      def classify_paragraph_label(sub, current_mode)
        return [:none, false, false, false] if sub.match?(NON_ASSET_HEADING_RE)
        return [:assets_out, false, true, false] if sub.match?(ASSET_OUT_HEADING_RE)
        if sub.match?(ASSET_IN_HEADING_RE) && !sub.match?(/\b(?:out[- ]?of|not in)\b/i)
          return [:assets_in, true, false, false]
        end
        return [:assets_in, true, false, false] if sub.match?(SUB_IN_LABEL_RE)
        if sub.match?(SUB_OUT_LABEL_RE) && (sub != "additional exclusions" || current_mode == :assets_out)
          return [:assets_out, false, true, false]
        end

        [nil, false, false, false]
      end

      def parse_paragraph_label(inner)
        plain = clean_text(inner)
        return [nil, false] if plain.empty? || plain.length > 80

        stripped_html = inner.gsub(/<br\s*\/?>|&nbsp;/i, " ").strip
        is_bold = stripped_html.match?(%r{\A<strong>(.*?)</strong>:?\s*\z}im)
        is_colon_label = plain.end_with?(":")
        heading = normalize_heading(plain)

        return [heading, true] if !is_bold && is_colon_label
        if is_bold || heading.match?(ASSET_IN_HEADING_RE) || heading.match?(ASSET_OUT_HEADING_RE) || heading.match?(NON_ASSET_HEADING_RE)
          return [heading, false]
        end

        [nil, false]
      end

      def normalize_heading(html_fragment)
        txt = clean_text(html_fragment)
        txt = txt.gsub(/\([^)]*\)/, " ")
        txt = txt.gsub(/[^\p{Alnum}\s'-]+/, " ")
        txt.gsub(/\s+/, " ").strip.sub(/:\z/, "")
      end

      def extract_list_items(list_html)
        list_html.scan(%r{<li\b[^>]*>(.*?)</li>}m).filter_map do |m|
          txt = clean_text(m[0])
          txt.empty? ? nil : txt
        end
      end

      def extract_scope_domains(texts)
        hosts = []
        seen = {}
        texts.each do |txt|
          txt.to_s.scan(URL_OR_HOST_RE) do |token|
            cleaned = token.sub(/\A\*\./, "").sub(/[.,:;)]+\z/, "")
            candidate = cleaned.match?(%r{\Ahttps?://}i) ? cleaned : "https://#{cleaned}"
            host = Country.host_of(candidate)
            next if host.empty? || seen[host]

            seen[host] = true
            hosts << host
          end
        end
        hosts
      end

      def normalize_website(raw)
        val = raw.to_s.strip
        return nil if val.empty? || val.match?(/\s/)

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

      def clean_text(html_fragment)
        no_tags = html_fragment.to_s.dup.force_encoding("UTF-8").scrub.gsub(/<[^>]+>/, "")
        txt = CGI.unescapeHTML(no_tags.gsub(/&nbsp;/i, " "))
        txt.tr("\u00A0", " ").gsub(/\s+/, " ").strip
      end
    end

    VdpAtlasScraper::Platforms.register(Bugbop)
  end
end
