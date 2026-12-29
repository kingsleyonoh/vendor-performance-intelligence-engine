# frozen_string_literal: true

require "test_helper"

module Dashboard
  class BandChangeTrackerTest < ActiveSupport::TestCase
    setup do
      @tenant = tenants(:acme_gmbh_de)
      @other_tenant = tenants(:globex_inc_us)
      @rule = ScoringRule.where(tenant_id: @tenant.id, is_active: true).first ||
              ScoringRule.create!(
                tenant: @tenant, name: "Tracker Test Rule", is_active: true,
                category_weights: { "financial" => 0.25, "contractual" => 0.25, "integration" => 0.25, "transactional" => 0.25 },
                band_thresholds: { "low" => 25, "medium" => 50, "high" => 75, "critical" => 100 },
                window_days: 90, time_decay_half_life_days: 45
              )
    end

    test "returns band changes in single SQL query without N+1 vendor lookups" do
      vendor_a = Vendor.create!(tenant: @tenant, canonical_name: "Tracker Vendor A")
      vendor_b = Vendor.create!(tenant: @tenant, canonical_name: "Tracker Vendor B")

      create_score(vendor: vendor_a, composite: 20.0, band: "low", computed_at: 10.days.ago)
      create_score(vendor: vendor_a, composite: 82.5, band: "critical", computed_at: 1.day.ago)

      # Unchanged band — must be excluded.
      create_score(vendor: vendor_b, composite: 10.0, band: "low", computed_at: 10.days.ago)
      create_score(vendor: vendor_b, composite: 22.0, band: "low", computed_at: 1.day.ago)

      queries = []
      callback = ->(_name, _start, _finish, _id, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        results = Dashboard::BandChangeTracker.call(tenant_id: @tenant.id, since: 7.days.ago)
        match = results.find { |r| r[:vendor_id] == vendor_a.id }
        assert match, "expected vendor_a band change"
        assert_equal "Tracker Vendor A", match[:vendor_name]
        assert_equal "low", match[:previous_band]
        assert_equal "critical", match[:current_band]
        assert_in_delta 62.5, match[:delta], 0.01
        refute results.any? { |r| r[:vendor_id] == vendor_b.id }
      end

      assert_equal 1, queries.size, "Expected single SQL query, got #{queries.size}: #{queries.inspect}"
    end

    test "ignores band changes outside window and enforces LIMIT 5 ordered by abs delta" do
      vendors = 6.times.map do |i|
        v = Vendor.create!(tenant: @tenant, canonical_name: "Limit Vendor #{i}")
        create_score(vendor: v, composite: 10.0, band: "low", computed_at: 10.days.ago)
        create_score(vendor: v, composite: 50.0 + (i * 8), band: "high", computed_at: 1.day.ago)
        v
      end

      old_vendor = Vendor.create!(tenant: @tenant, canonical_name: "Old Change Vendor")
      create_score(vendor: old_vendor, composite: 10.0, band: "low", computed_at: 20.days.ago)
      create_score(vendor: old_vendor, composite: 99.0, band: "critical", computed_at: 14.days.ago)

      results = Dashboard::BandChangeTracker.call(tenant_id: @tenant.id, since: 7.days.ago)
      assert_equal 5, results.size
      refute results.any? { |r| r[:vendor_id] == old_vendor.id }
      deltas = results.map { |r| r[:delta].abs }
      assert_equal deltas.sort.reverse, deltas
      assert_equal vendors.last.id, results.first[:vendor_id]
    end

    private

    def create_score(vendor:, composite:, band:, computed_at:)
      VendorScore.create!(
        tenant: @tenant, vendor: vendor, scoring_rule: @rule,
        composite_score: composite, band: band, trend: "new",
        category_scores: { "financial" => composite, "contractual" => composite, "integration" => composite, "transactional" => composite, "operational" => composite },
        top_contributors: [], window_days: 90, signals_considered_count: 1,
        computed_at: computed_at
      )
    end
  end
end
