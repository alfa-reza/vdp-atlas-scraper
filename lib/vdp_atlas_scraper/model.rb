# frozen_string_literal: true

module VdpAtlasScraper
  # Normalized platform program record matching VDP Atlas compact schema
  # (schema/platforms.schema.json) and per-platform schemas
  # (schema/platforms/<platform>.schema.json).
  module Model
    FIELDS = %w[
      id platform name program_url website country_code country_basis org_type
      offers_bounties reward_min reward_max reward_currency safe_harbor
      scope_in_count scope_out_count submission_state managed
    ].freeze

    EXTERNAL_FIELDS = %w[
      id platform name program_url website country_code country_basis org_type
    ].freeze

    OPTIONAL_FIELDS = %w[policy_url disclosure_url contact_email].freeze

    def self.program(preserve_nil: true, platform_data: nil, **attrs)
      record = {}
      FIELDS.each { |f| record[f] = attrs[f.to_sym] }
      OPTIONAL_FIELDS.each do |f|
        val = attrs[f.to_sym]
        record[f] = val unless val.nil?
      end

      record["managed"] = !!record["managed"]
      record["org_type"] ||= "unknown"
      record["safe_harbor"] ||= "unknown"

      if preserve_nil
        record["offers_bounties"] = !!record["offers_bounties"] unless record["offers_bounties"].nil?
        record["scope_in_count"] = record["scope_in_count"].to_i unless record["scope_in_count"].nil?
        record["scope_out_count"] = record["scope_out_count"].to_i unless record["scope_out_count"].nil?
      else
        record["offers_bounties"] = !!record["offers_bounties"]
        record["submission_state"] ||= "open"
        record["scope_in_count"] = (record["scope_in_count"] || 0).to_i
        record["scope_out_count"] = (record["scope_out_count"] || 0).to_i
      end

      %w[reward_min reward_max].each do |k|
        v = record[k]
        record[k] = v.to_i if v.is_a?(Float) && v == v.to_i
      end
      record["platform_data"] = platform_data unless platform_data.nil?
      record
    end

    # Minimal external directory reference record (e.g. hackerone-external)
    # omitting platform-only fields that are always null or constant.
    def self.external_program(platform_data:, **attrs)
      record = {}
      EXTERNAL_FIELDS.each { |f| record[f] = attrs[f.to_sym] }
      OPTIONAL_FIELDS.each do |f|
        val = attrs[f.to_sym]
        record[f] = val unless val.nil?
      end
      record["org_type"] ||= "unknown"
      record["platform_data"] = platform_data
      record
    end

    def self.asset(target, type, **extra)
      out = { "target" => target, "type" => type }
      extra.each { |k, v| out[k.to_s] = v }
      out
    end

    # Records scope assets for a slugified program id using the same duplicate
    # tie-breaker as bin/vdp-atlas-scraper (prefer more total scope assets,
    # then presence of reward_max) so programs and sidecars never desync.
    def self.record_scope(scopes_by_id, pid, in_scope, out_scope, has_reward_max: false)
      norm_id = slugify(pid)
      new_rank = [in_scope.length + out_scope.length, has_reward_max ? 1 : 0]
      existing = scopes_by_id[norm_id]
      if existing
        old_rank = [existing["in_scope"].length + existing["out_of_scope"].length, existing["_has_reward_max"] ? 1 : 0]
        return if (new_rank <=> old_rank) <= 0
      end
      scopes_by_id[norm_id] = {
        "in_scope" => in_scope,
        "out_of_scope" => out_scope,
        "_has_reward_max" => !!has_reward_max
      }
    end

    # Strips internal ranking metadata before serializing a scope sidecar entry.
    def self.clean_scope_entry(entry)
      {
        "in_scope" => entry["in_scope"],
        "out_of_scope" => entry["out_of_scope"]
      }
    end

    # Normalize an ID to lowercase slug form [a-z0-9-].
    def self.slugify(id)
      id.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
    end
  end
end
