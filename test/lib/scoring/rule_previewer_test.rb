# frozen_string_literal: true

require "test_helper"

module Scoring
  class RulePreviewerTest < ActiveSupport::TestCase
    setup do
      @tenant = tenants(:acme_gmbh_de)
      @rule = ScoringRule.where(tenant_id: @tenant.id, is_active: true).first
      unless SignalDefinition.exists?(code: "invoice.late_ratio_30d")
        YAML.load_file(Rails.root.join("db/seeds/signal_definitions.yml")).each do |row|
          SignalDefinition.find_or_create_by!(code: row["code"]) { |sd| sd.assign_attributes(row) }
        end
      end
      @sig_def = SignalDefinition.find_by!(code: "invoice.late_ratio_30d")
    end

    test "previews multiple vendors without N+1 VendorScore or SignalDefinition queries" do
      vendors = 3.times.map do |i|
        v = Vendor.create!(tenant: @tenant, canonical_name: "Preview Vendor #{i}")
        VendorSignal.create!(
          tenant: @tenant, vendor: v, signal_code: @sig_def.code,
          source_system: "invoice_recon", source_event_id: "prev-#{i}-#{SecureRandom.hex(4)}",
          value_numeric: 0.4, status: "normalized", recorded_at: 1.day.ago
        )
        v
      end

      score_queries = []
      sig_def_queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql]
        next if payload[:name] == "SCHEMA"

        sig_def_queries << sql if sql.include?("FROM \"signal_definitions\"")
        score_queries << sql if sql.include?("vendor_scores")
      end

      result = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        result = Scoring::RulePreviewer.call(
          tenant: @tenant,
          scoring_rule: @rule,
          vendor_ids: vendors.map(&:id)
        )
      end

      assert_equal 3, result[:summary][:total_previewed]
      assert_equal 1, sig_def_queries.size, "Expected 1 SignalDefinition preload query, got #{sig_def_queries.size}"
      assert_equal 1, score_queries.size, "Expected 1 batched latest-score query (no per-vendor trend queries), got #{score_queries.size}"
    end
  end
end
