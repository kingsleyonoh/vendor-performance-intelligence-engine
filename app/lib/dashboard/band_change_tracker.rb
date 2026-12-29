# frozen_string_literal: true

# Dashboard::BandChangeTracker — PRD §5b. Returns the top-5 largest
# band-change events in a rolling window (default last 7 days).
#
# Definition of "band change": the latest score row per vendor computed
# since `since`, compared against the prior score row (earliest-older).
# Sorted by absolute delta in composite_score descending.
#
# Returns an Array of Hashes:
#   { vendor_id:, vendor_name:, previous_band:, current_band:, delta: }
module Dashboard
  class BandChangeTracker
    LIMIT = 5

    def self.call(tenant_id:, since:)
      new(tenant_id: tenant_id, since: since).call
    end

    def initialize(tenant_id:, since:)
      @tenant_id = tenant_id
      @since = since
    end

    def call
      sql = ActiveRecord::Base.sanitize_sql_array([<<~SQL, @tenant_id, @since, @tenant_id, LIMIT])
        WITH ranked AS (
          SELECT
            vendor_id,
            band,
            composite_score,
            computed_at,
            ROW_NUMBER() OVER (PARTITION BY vendor_id ORDER BY computed_at DESC) AS rn
          FROM vendor_scores
          WHERE tenant_id = ?
        ),
        latest AS (
          SELECT vendor_id, band, composite_score, computed_at
          FROM ranked
          WHERE rn = 1 AND computed_at >= ?
        ),
        previous AS (
          SELECT vendor_id, band, composite_score
          FROM ranked
          WHERE rn = 2
        )
        SELECT
          latest.vendor_id,
          vendors.canonical_name AS vendor_name,
          previous.band AS previous_band,
          latest.band AS current_band,
          (latest.composite_score - previous.composite_score) AS delta
        FROM latest
        INNER JOIN previous ON previous.vendor_id = latest.vendor_id
        INNER JOIN vendors ON vendors.id = latest.vendor_id AND vendors.tenant_id = ?
        WHERE latest.band <> previous.band
        ORDER BY ABS(latest.composite_score - previous.composite_score) DESC
        LIMIT ?
      SQL

      VendorScore.connection.exec_query(sql, "BandChangeTracker").map do |row|
        {
          vendor_id: row["vendor_id"],
          vendor_name: row["vendor_name"],
          previous_band: row["previous_band"],
          current_band: row["current_band"],
          delta: row["delta"].to_f.round(2)
        }
      end
    end
  end
end
