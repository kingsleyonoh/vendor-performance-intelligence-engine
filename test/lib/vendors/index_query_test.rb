# frozen_string_literal: true

require "test_helper"

module Vendors
  class IndexQueryTest < ActiveSupport::TestCase
    setup do
      @tenant = tenants(:acme_gmbh_de)
    end

    def default_filters(overrides = {})
      {
        band: [],
        category: [],
        status: [],
        search: "",
        min_spend: nil,
        max_spend: nil,
        sort: "canonical_name",
        direction: "asc",
        page: 1
      }.merge(overrides)
    end

    test "escapes LIKE wildcards in search filter" do
      literal = Vendor.create!(tenant: @tenant, canonical_name: "Literal 100% Corp")
      other   = Vendor.create!(tenant: @tenant, canonical_name: "Literal 1000 Corp")

      vendors, = Vendors::IndexQuery.call(tenant_id: @tenant.id, filters: default_filters(search: "100%"))
      ids = vendors.map(&:id)
      assert_includes ids, literal.id
      refute_includes ids, other.id
    end

    test "ignores invalid band values without malformed SQL array errors" do
      vendors, = Vendors::IndexQuery.call(
        tenant_id: @tenant.id,
        filters: default_filters(band: ["low},critical", "not_a_band"])
      )
      assert_equal [], vendors
    end

    test "sanitizes unexpected sort direction" do
      vendors, = Vendors::IndexQuery.call(
        tenant_id: @tenant.id,
        filters: default_filters(sort: "canonical_name", direction: "ASC; DROP TABLE vendors;--")
      )
      assert_kind_of Array, vendors
    end

    test "caps per_page at MAX_PER_PAGE" do
      assert_equal 200, Vendors::IndexQuery::MAX_PER_PAGE
      vendors, = Vendors::IndexQuery.call(tenant_id: @tenant.id, filters: default_filters, per_page: 10_000)
      assert_operator vendors.size, :<=, 200
    end
  end
end
