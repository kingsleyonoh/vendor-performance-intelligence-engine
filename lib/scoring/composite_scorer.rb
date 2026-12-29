# frozen_string_literal: true

module Scoring
  # Scoring::CompositeScorer — PRD §5.4. Given a vendor_id (scoped to the
  # caller's tenant), compose all in-window signals + the active scoring_rule
  # into a single deterministic `vendor_scores` row.
  #
  # Invariant 3: scores are derived from signals — never patched. A fresh
  # row is inserted every call; history is preserved.
  # Invariant 4: every score row decomposes into `top_contributors` (at
  # most 5 entries, stable shape).
  # Invariant 5: the rolling window is `scoring_rule.window_days`.
  # Invariant 6: weights live on the scoring_rule row; no ML.
  #
  # Pipeline (per PRD §5.4):
  #   1. Load active scoring_rule for tenant (or use the provided one, for
  #      the preview endpoint).
  #   2. Query `vendor_signals` in window, status IN (normalized, scored),
  #      limited by SCORER_MAX_SIGNALS_PER_COMPUTE (safety cap).
  #   3. If no signals → return nil (do NOT insert an empty score).
  #   4. For each signal: build a per-signal contribution record (scale →
  #      decay → weight) — see `#contribution_for`.
  #   5. Delegate aggregation to `Scoring::Aggregator`:
  #         category_scores + composite_score + top_contributors.
  #   6. Classify band via `BandClassifier`.
  #   7. Compute trend against previous score (±5 threshold per PRD §5.4).
  #   8. Insert vendor_scores row (atomic), return it.
  #
  # Band-crossing detection is exposed via `detect_band_crossing` — the
  # alert router (Phase 2) wires this into the band-change hook. The
  # scorer itself never fires alerts or enqueues jobs.
  class CompositeScorer
    TREND_DELTA = 5.0
    SCORE_PRECISION = 3
    DEFAULT_MAX_SIGNALS = 10_000

    # Public API.
    #
    # @param vendor_id [String] UUID
    # @param tenant [Tenant]
    # @param scoring_rule [ScoringRule, nil] overrides the active rule
    #        (for scoring-rule preview); nil → load active rule from DB
    # @param persist [Boolean] when false, returns a Hash without inserting
    #        a `vendor_scores` row. Used by the scoring-rule preview endpoint
    #        to simulate band changes without polluting history.
    # @return [VendorScore, Hash, nil] nil iff no signals in window; Hash when
    #         persist: false; VendorScore otherwise.
    def self.call(vendor_id:, tenant:, scoring_rule: nil, persist: true, signal_definitions: nil, skip_trend: false)
      new(
        vendor_id: vendor_id,
        tenant: tenant,
        scoring_rule: scoring_rule,
        persist: persist,
        signal_definitions: signal_definitions,
        skip_trend: skip_trend
      ).call
    end

    # Band-crossing detector. Returns a frozen hash or nil.
    #
    # @param previous_band [String, Symbol, nil]
    # @param new_band [String, Symbol]
    # @return [Hash, nil] {from:, to:, direction: :worsening | :improving}
    def self.detect_band_crossing(previous_band:, new_band:)
      return nil if previous_band.nil? || previous_band.to_s.empty?

      prev = previous_band.to_s
      curr = new_band.to_s
      return nil if prev == curr

      prev_idx = VendorScore::BANDS.index(prev)
      curr_idx = VendorScore::BANDS.index(curr)
      return nil if prev_idx.nil? || curr_idx.nil?

      { from: prev, to: curr, direction: curr_idx > prev_idx ? :worsening : :improving }
    end

    def initialize(vendor_id:, tenant:, scoring_rule: nil, persist: true, signal_definitions: nil, skip_trend: false)
      raise ArgumentError, "vendor_id is required" if vendor_id.nil?
      raise ArgumentError, "tenant is required" if tenant.nil?

      @vendor_id = vendor_id
      @tenant = tenant
      @scoring_rule = scoring_rule
      @persist = persist
      @signal_definitions_cache = signal_definitions
      @skip_trend = skip_trend
    end

    def call
      rule = resolve_rule!
      signals = load_signals(rule.window_days)
      return nil if signals.empty?

      contributions = signals.filter_map { |s| contribution_for(s, rule) }
      return nil if contributions.empty?

      aggregated = Scoring::Aggregator.call(
        contributions: contributions,
        category_weights: rule.category_weights
      )
      composite_score = aggregated[:composite_score]
      band = Scoring::BandClassifier.classify(
        composite_score: composite_score,
        band_thresholds: rule.band_thresholds
      ).to_s
      trend = @skip_trend ? "new" : compute_trend(composite_score)

      attrs = {
        tenant_id: @tenant.id,
        vendor_id: @vendor_id,
        scoring_rule: rule,
        composite_score: composite_score,
        band: band,
        trend: trend,
        category_scores: aggregated[:category_scores],
        top_contributors: aggregated[:top_contributors],
        window_days: rule.window_days,
        signals_considered_count: signals.length,
        computed_at: Time.now.utc
      }

      return attrs.merge(scoring_rules_id: rule.id).except(:scoring_rule) unless @persist

      VendorScore.create!(attrs)
    end

    # ------------------------------------------------------------------

    private

    def resolve_rule!
      return @scoring_rule if @scoring_rule

      ScoringRule.where(tenant_id: @tenant.id, is_active: true).first!
    end

    def load_signals(window_days)
      cutoff = Time.now.utc - window_days.to_i.days
      VendorSignal
        .where(tenant_id: @tenant.id, vendor_id: @vendor_id)
        .where(status: %w[normalized scored])
        .where("recorded_at >= ?", cutoff)
        .order(recorded_at: :desc)
        .limit(max_signals_cap)
        .to_a
    end

    def max_signals_cap
      ENV.fetch("SCORER_MAX_SIGNALS_PER_COMPUTE", DEFAULT_MAX_SIGNALS.to_s).to_i
    end

    # Build a per-signal contribution record; nil if the signal cannot be
    # scored (unknown code, XOR-missing value). Defensive — ingestion
    # should have pre-rejected these, but we never crash the whole vendor
    # score because one signal is malformed.
    def contribution_for(signal, rule)
      definition = signal_definitions_cache[signal.signal_code]
      return nil unless definition

      raw_value = signal.value_numeric.nil? ? signal.value_boolean : signal.value_numeric.to_f
      return nil if raw_value.nil? && definition.value_type != "boolean"

      scaled = Scoring::SignalScalers.scale(
        value: raw_value,
        value_type: definition.value_type,
        direction: definition.direction,
        min_value: signal_bounds_for(definition, :min),
        max_value: signal_bounds_for(definition, :max)
      )

      age_days = (Time.now.utc - signal.recorded_at.to_time) / 1.day
      decay_weight = Scoring::TimeDecay.weight(
        age_days: age_days,
        half_life_days: rule.time_decay_half_life_days
      )

      signal_weight = signal_weight_for(definition, rule)
      contribution_value = scaled * decay_weight * signal_weight

      {
        signal_id: signal.id,
        signal_code: signal.signal_code,
        category: definition.category,
        scaled_value: scaled,
        decay_weight: decay_weight,
        signal_weight: signal_weight,
        contribution: contribution_value,
        raw_value: signal.value_numeric.nil? ? signal.value_boolean : signal.value_numeric.to_f
      }
    end

    # Trend: compare against the most-recent prior VendorScore for this
    # (tenant, vendor). No prior → :new. Otherwise ±TREND_DELTA gives
    # stable/improving/degrading per PRD §5.4 step 8.
    def compute_trend(new_composite)
      prev = VendorScore
               .where(tenant_id: @tenant.id, vendor_id: @vendor_id)
               .order(computed_at: :desc)
               .first
      return "new" unless prev

      delta = new_composite - prev.composite_score.to_f
      return "stable" if delta.abs < TREND_DELTA

      delta.positive? ? "degrading" : "improving"
    end

    def signal_definitions_cache
      @signal_definitions_cache ||= SignalDefinition.all.index_by(&:code)
    end

    # SignalDefinition rows in this project don't carry per-signal
    # min/max bounds (the catalog is code + category + value_type +
    # direction only). For range-based value_types we still need bounds;
    # pull sane defaults from the signal_code so SignalScalers can
    # normalize. This keeps the scorer deterministic without requiring
    # every ingestion caller to embed bounds.
    SIGNAL_BOUNDS = {
      "count" => { min: 0, max: 100 },
      "duration_seconds" => { min: 0, max: 90 * 86_400 },  # up to 90 days
      "money_cents" => { min: 0, max: 10_000_000_00 }       # up to 10M currency-units
    }.freeze

    def signal_bounds_for(definition, which)
      return nil unless SIGNAL_BOUNDS.key?(definition.value_type)

      SIGNAL_BOUNDS.dig(definition.value_type, which)
    end

    def signal_weight_for(definition, rule)
      overrides = (rule.signal_weight_overrides || {}).transform_keys(&:to_s)
      if overrides.key?(definition.code)
        overrides[definition.code].to_f
      else
        definition.default_weight.to_f
      end
    end
  end
end
