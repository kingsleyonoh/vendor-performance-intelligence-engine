# frozen_string_literal: true

require "test_helper"
require "faraday"

class EcosystemSecurityHygieneTest < ActiveSupport::TestCase
  CLIENT_SPECS = [
    { klass: Ecosystem::HubClient, env: "NOTIFICATION_HUB_ENABLED", key_env: "NOTIFICATION_HUB_API_KEY", url_env: "NOTIFICATION_HUB_URL", call: ->(c) { c.send_event({ event: "x" }) }, method: :post, path: "/api/events" },
    { klass: Ecosystem::WorkflowClient, env: "WORKFLOW_ENGINE_ENABLED", key_env: "WORKFLOW_ENGINE_API_KEY", url_env: "WORKFLOW_ENGINE_URL", call: ->(c) { c.execute(workflow_id: "wf-1", payload: {}) }, method: :post, path: "/api/workflows/wf-1/execute" },
    { klass: Ecosystem::WebhookEngineClient, env: "WEBHOOK_ENGINE_ENABLED", key_env: "WEBHOOK_ENGINE_API_KEY", url_env: "WEBHOOK_ENGINE_URL", call: ->(c) { c.list_sources }, method: :get, path: "/api/sources" },
    { klass: Ecosystem::InvoiceReconClient, env: "INVOICE_RECON_ENABLED", key_env: "INVOICE_RECON_API_KEY", url_env: "INVOICE_RECON_URL", call: ->(c) { c.list_disputes }, method: :get, path: "/api/disputes" },
    { klass: Ecosystem::ContractEngineClient, env: "CONTRACT_ENGINE_ENABLED", key_env: "CONTRACT_ENGINE_API_KEY", url_env: "CONTRACT_ENGINE_URL", call: ->(c) { c.list_breaches }, method: :get, path: "/api/breaches" },
    { klass: Ecosystem::ReconEngineClient, env: "RECON_ENGINE_ENABLED", key_env: "RECON_ENGINE_API_KEY", url_env: "RECON_ENGINE_URL", call: ->(c) { c.list_discrepancies }, method: :get, path: "/api/v1/discrepancies" },
    { klass: Ecosystem::RagPlatformClient, env: "RAG_PLATFORM_ENABLED", key_env: "RAG_PLATFORM_API_KEY", url_env: "RAG_PLATFORM_URL", call: ->(c) { c.fetch_entities(name: "acme") }, method: :get, path: "/api/graph/entities" }
  ].freeze

  def with_env(overrides)
    saved = overrides.keys.to_h { |k| [k, ENV[k]] }
    overrides.each do |k, v|
      v.nil? ? ENV.delete(k) : ENV[k] = v
    end
    yield
  ensure
    saved.each do |k, v|
      v.nil? ? ENV.delete(k) : ENV[k] = v
    end
  end

  test "all ecosystem feature flags default strictly to false when unset" do
    CLIENT_SPECS.each do |spec|
      with_env(spec[:env] => nil) do
        client = spec[:klass].build(base_url: "http://example.test")
        refute client.enabled?, "#{spec[:klass]} must default to disabled when #{spec[:env]} is unset"
      end
    end

    with_env("NATS_ENABLED" => nil) do
      refute Ecosystem::NatsConnection.enabled?, "NatsConnection must default to disabled when NATS_ENABLED is unset"
    end
  end

  test "all ecosystem HTTP clients enforce finite timeouts" do
    CLIENT_SPECS.each do |spec|
      client = spec[:klass].build(base_url: "http://example.test")
      opts = client.connection.options
      assert_operator opts.open_timeout, :>, 0, "#{spec[:klass]} must set open_timeout"
      assert_operator opts.open_timeout, :<=, 15, "#{spec[:klass]} open_timeout should stay tight"
      assert_operator opts.timeout, :>, 0, "#{spec[:klass]} must set read timeout"
      assert_operator opts.timeout, :<=, 60, "#{spec[:klass]} read timeout should stay bounded"
    end
  end

  test "all ecosystem HTTP clients refuse 3xx redirects without following" do
    CLIENT_SPECS.each do |spec|
      with_env(spec[:env] => "true") do
        stubs = Faraday::Adapter::Test::Stubs.new
        stubs.public_send(spec[:method], spec[:path]) do |_env|
          [302, { "Location" => "http://evil.example.test/steal" }, ""]
        end

        client = spec[:klass].build(adapter: [:test, stubs], base_url: "http://example.test")
        result = spec[:call].call(client)

        assert_equal :failed, result[:status], "#{spec[:klass]} must fail on 302"
        assert_equal 302, result[:response_code], "#{spec[:klass]} must preserve 302 status"
        assert_match(/redirect/i, result[:error])
        stubs.verify_stubbed_calls
      end
    end
  end

  test "all ecosystem HTTP clients reject non-HTTP(S) base URLs" do
    CLIENT_SPECS.each do |spec|
      assert_raises(ArgumentError, "#{spec[:klass]} must reject file:// URL") do
        spec[:klass].build(base_url: "file:///etc/passwd")
      end
      assert_raises(ArgumentError, "#{spec[:klass]} must reject empty host URL") do
        spec[:klass].build(base_url: "http://")
      end
    end
  end

  test "all ecosystem HTTP clients do not fall back to hardcoded test-key" do
    CLIENT_SPECS.each do |spec|
      with_env(spec[:env] => "true", spec[:key_env] => nil) do
        captured_key = :unset
        stubs = Faraday::Adapter::Test::Stubs.new
        stubs.public_send(spec[:method], spec[:path]) do |env|
          captured_key = env.request_headers["X-API-Key"]
          [200, { "Content-Type" => "application/json" }, "{}"]
        end

        client = spec[:klass].build(adapter: [:test, stubs], base_url: "http://example.test")
        spec[:call].call(client)
        refute_equal "test-key", captured_key, "#{spec[:klass]} must not default X-API-Key to test-key"
      end
    end
  end

  test "WorkflowClient URL-encodes valid workflow_id and rejects invalid or traversal workflow_id" do
    with_env("WORKFLOW_ENGINE_ENABLED" => "true") do
      captured_path = nil
      stubs = Faraday::Adapter::Test::Stubs.new
      stubs.post("/api/workflows/wf_1.2-prod/execute") do |env|
        captured_path = env.url.path
        [200, { "Content-Type" => "application/json" }, '{"execution_id":"e-1"}']
      end

      client = Ecosystem::WorkflowClient.build(adapter: [:test, stubs], base_url: "http://example.test")
      result = client.execute(workflow_id: "wf_1.2-prod", payload: {})
      assert_equal :executed, result[:status]
      assert_equal "/api/workflows/wf_1.2-prod/execute", captured_path

      invalid_ids = [
        "",
        "   ",
        ".",
        "..",
        "../admin",
        "foo..bar",
        "foo/bar",
        "foo\\bar",
        "wf\nid",
        "wf\x00id",
        "-leading-dash",
        ".hidden",
        "a" * 129
      ]
      invalid_ids.each do |bad_id|
        assert_raises(ArgumentError, "Expected ArgumentError for workflow_id=#{bad_id.inspect}") do
          client.execute(workflow_id: bad_id, payload: {})
        end
      end

      stubs.verify_stubbed_calls
    end
  end
end
