# frozen_string_literal: true

require "date"
require "json"
require "time"

module VdpAtlasScraper
  module Platforms
    # SignalFisher scrapes public engagements from Bug Bounty CH (slug "bugbountych").
    # Public SignalFisher API endpoints do not expose structured scope assets:
    # /public/engagements/list reports scopesCount: 0 for all VDPs,
    # /public/engagements?id=<id> returns scopes: [], and
    # /public/engagements/public/list and /public/engagements/public?id=<id> omit scopes.
    # Consequently, scope_in_count and scope_out_count stay null and scopes_by_id stays empty.
    # Programs are managed: SignalFisher develops and manages its testing
    # programs (including expert-led triage) rather than offering a
    # self-serve listing, so both the JSON and Firecrawl paths emit
    # managed: true.
    class SignalFisher
      def self.platform_name
        "bugbountych"
      end

      def self.schema_version
        2
      end

      LIST_URL = "https://app.signalfisher.com/public/engagement/list"
      VDP_LIST_API = "https://api-hacker.signalfisher.com/public/engagements/list"
      BUG_BOUNTY_LIST_API = "https://api-hacker.signalfisher.com/public/engagements/public/list"

      attr_reader :enrichment_skipped, :scopes_by_id

      # Fetches public VDP engagements page by page (up to 100 pages) and
      # public bug bounty programs from the unauthenticated JSON endpoint,
      # falling back to Firecrawl markdown parsing only if the JSON endpoint fails.
      def scrape(limit: 0)
        @enrichment_skipped = false
        @scopes_by_id = {}
        @http = HttpClient.new
        today = Time.now.utc.strftime("%Y-%m-%d")
        programs = []
        seen_ids = {}

        seen_first = {}
        (1..100).each do |page|
          url = "#{VDP_LIST_API}?page=#{page}"
          body, status = begin
            fetch(url)
          rescue StandardError => e
            raise "bugbountych: fetch engagements page #{page}: #{e.message}"
          end
          raise "bugbountych: fetch engagements page #{page}: status #{status}" unless status == 200

          dir = begin
            JSON.parse(body)
          rescue JSON::ParserError => e
            raise "bugbountych: decode engagements page #{page}: #{e.message}"
          end

          engagements = dir["engagements"] || []
          break if engagements.empty?

          first = engagements[0]
          first_id = first.is_a?(Hash) ? first["id"].to_s : ""
          break if seen_first[first_id]

          seen_first[first_id] = true
          engagements.each do |eng|
            program = map_engagement(eng)
            next if program.nil?

            norm_id = Model.slugify(program["id"])
            next if seen_ids[norm_id]

            seen_ids[norm_id] = true
            programs << program
            return programs if limit.positive? && programs.length >= limit
          end
        end

        remaining = limit.positive? ? [limit - programs.length, 0].max : 0
        if !limit.positive? || remaining.positive?
          bb_programs = fetch_public_bug_bounty_programs(remaining, seen_ids)
          if bb_programs.nil?
            bb_programs = firecrawl_bug_bounty_programs(today, remaining)
          end
          bb_programs.each do |program|
            norm_id = Model.slugify(program["id"])
            next if seen_ids[norm_id]

            seen_ids[norm_id] = true
            programs << program
            break if limit.positive? && programs.length >= limit
          end
        end
        programs
      end

      # Fallback parser for the rendered public list page when the public
      # bug bounty JSON endpoint is unavailable and FIRECRAWL_API_KEY is set.
      def firecrawl_bug_bounty_programs(_today, limit)
        key = ENV["FIRECRAWL_API_KEY"].to_s.strip
        if key.empty?
          @enrichment_skipped = true
          return []
        end

        require "firecrawl"
        client = Firecrawl::Client.from_env
        options = Firecrawl::Models::ScrapeOptions.new(
          formats: ["markdown"], wait_for: 5000, proxy: "stealth"
        )
        doc = client.scrape(LIST_URL, options)
        md = doc.markdown.to_s
        if md.empty?
          @enrichment_skipped = true
          return []
        end

        programs = parse_firecrawl_bug_bounty_cards(md)
        programs = programs.first(limit) if limit.positive?
        if programs.empty?
          warn "bugbountych: firecrawl markdown did not match any bug bounty cards; preserving prior enriched records"
          @enrichment_skipped = true
        end
        programs
      rescue StandardError => e
        warn "bugbountych: firecrawl enrichment failed (#{e.class}: #{e.message}); preserving prior enriched records"
        @enrichment_skipped = true
        []
      end

      def parse_firecrawl_bug_bounty_cards(md)
        return [] unless md.to_s.include?("## Bug Bounty Programs")

        section = md.to_s.split("## Bug Bounty Programs", 2).last.to_s
        section = section.split("## Vulnerability Disclosure Programs", 2).first.to_s
        blocks = section.split(/\n{2,}/).map(&:strip).reject(&:empty?)

        programs = []
        i = 0
        while i + 5 < blocks.length
          title = blocks[i]
          status = blocks[i + 1]
          if status != "Active"
            i += 1
            next
          end

          j = i + 2
          j += 1 if blocks[j] == "Details"
          if j + 1 < blocks.length && blocks[j] == title && blocks[j + 1] == status
            j += 2
            j += 1 if blocks[j] == "Details"
          end

          org_name = nil
          launch_raw = nil
          end_raw = nil

          while j < blocks.length
            label = blocks[j]
            break if label == title

            case label
            when "Organization"
              org_name = presence(blocks[j + 1])
              j += 2
            when "Launch date"
              launch_raw = presence(blocks[j + 1])
              j += 2
            when "End date"
              end_raw = presence(blocks[j + 1])
              j += 2
            else
              break
            end
          end

          if org_name || launch_raw || end_raw
            native_id = Model.slugify(title)
            programs << Model.program(
              id: "bbch-#{native_id}",
              platform: "bugbountych",
              name: title,
              program_url: LIST_URL,
              website: nil,
              country_code: "CH",
              country_basis: "platform",
              org_type: "unknown",
              offers_bounties: true,
              reward_min: nil,
              reward_max: nil,
              reward_currency: nil,
              safe_harbor: "unknown",
              scope_in_count: nil,
              scope_out_count: nil,
              submission_state: "open",
              managed: true,
              platform_data: {
                "native_id" => native_id,
                "organization_name" => org_name,
                "state" => 1,
                "type" => 0,
                "start_date_time" => parse_card_date(launch_raw),
                "end_date_time" => parse_card_date(end_raw),
                "scopes_count" => nil
              }
            )
            i = j
          else
            i += 1
          end
        end
        programs
      end

      private

      def fetch_public_bug_bounty_programs(limit, seen_ids)
        body, status = fetch(BUG_BOUNTY_LIST_API)
        unless status == 200
          warn "bugbountych: public bug bounty list returned status #{status}"
          return nil
        end

        dir = JSON.parse(body)
        unless dir.is_a?(Hash) && dir["engagements"].is_a?(Array)
          warn "bugbountych: unexpected public bug bounty list payload"
          return nil
        end

        programs = []
        dir["engagements"].each do |eng|
          program = map_engagement(eng)
          next if program.nil?

          norm_id = Model.slugify(program["id"])
          next if seen_ids[norm_id]

          programs << program
          break if limit.positive? && programs.length >= limit
        end
        programs
      rescue StandardError => e
        warn "bugbountych: public bug bounty list fetch failed (#{e.class}: #{e.message})"
        nil
      end

      # Maps one engagement onto a Model.program hash, or nil when the
      # engagement should be skipped (e.g. ended in the past or inactive).
      def map_engagement(eng)
        return nil unless eng.is_a?(Hash)

        end_date_time = eng["endDateTime"].to_s
        if end_date_time != ""
          begin
            end_time = Time.iso8601(end_date_time)
          rescue ArgumentError
            end_time = nil
          end
          return nil if end_time && end_time.utc < Time.now.utc
        end

        return nil unless eng["state"] == 1

        id = presence(eng["id"])
        return nil if id.nil?

        org = eng["organization"].is_a?(Hash) ? eng["organization"] : {}
        scopes_count = eng["scopesCount"].is_a?(Integer) && eng["scopesCount"] >= 0 ? eng["scopesCount"] : nil

        Model.program(
          id: "bbch-#{id}",
          platform: "bugbountych",
          name: eng["title"].to_s.strip,
          program_url: LIST_URL,
          website: nil,
          country_code: "CH",
          country_basis: "platform",
          org_type: "unknown",
          offers_bounties: eng["type"] != 10,
          reward_min: nil,
          reward_max: nil,
          reward_currency: nil,
          safe_harbor: "unknown",
          scope_in_count: nil,
          scope_out_count: nil,
          submission_state: submission_state_of(eng["state"]),
          managed: true,
          platform_data: {
            "native_id" => id,
            "organization_name" => presence(org["name"]),
            "state" => eng["state"].is_a?(Integer) ? eng["state"] : nil,
            "type" => eng["type"].is_a?(Integer) ? eng["type"] : nil,
            "start_date_time" => normalize_iso_utc(eng["startDateTime"]),
            "end_date_time" => normalize_iso_utc(eng["endDateTime"]),
            "scopes_count" => scopes_count
          }
        )
      end

      def submission_state_of(state)
        state == 1 ? "open" : "closed"
      end

      def normalize_iso_utc(val)
        str = presence(val)
        return nil if str.nil?

        Time.iso8601(str).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      rescue ArgumentError
        nil
      end

      def parse_card_date(raw)
        str = presence(raw)
        return nil if str.nil? || str.casecmp("open ended").zero?

        if (m = str.match(/\A(\d{2})-(\d{2})-(\d{4})\z/))
          Date.new(m[3].to_i, m[2].to_i, m[1].to_i).strftime("%Y-%m-%dT00:00:00Z")
        else
          normalize_iso_utc(str)
        end
      rescue Date::Error, ArgumentError
        nil
      end

      def presence(value)
        return nil if value.nil?

        s = value.to_s.strip
        s.empty? ? nil : s
      end

      # GETs url through the paced client and returns [body, status];
      # the caller decides how to treat non-200 statuses.
      def fetch(url)
        resp = @http.get(url, headers: { "Accept" => "application/json" })
        [resp.body, resp.status]
      end
    end

    VdpAtlasScraper::Platforms.register(SignalFisher)
  end
end
