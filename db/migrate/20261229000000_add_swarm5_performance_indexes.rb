# frozen_string_literal: true

class AddSwarm5PerformanceIndexes < ActiveRecord::Migration[8.0]
  def change
    add_index :risk_alerts, %i[last_attempt_at dispatch_attempts],
              where: "status = 'failed'",
              name: "risk_alerts_failed_retry_idx",
              if_not_exists: true

    add_index :ingestion_sources, :source_system,
              where: "is_enabled = true",
              name: "ingestion_sources_enabled_system_idx",
              if_not_exists: true

    add_index :vendor_aliases, %i[tenant_id created_at],
              order: { created_at: :desc },
              where: "is_confirmed = false",
              name: "vendor_aliases_pending_created_idx",
              if_not_exists: true
  end
end
