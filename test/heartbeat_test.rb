# frozen_string_literal: true

require_relative "test_helper"
require "rails"
require "flare"
require "minitest/mock"

class HeartbeatTest < Minitest::Test
  def setup
    @config = Flare::Configuration.new
    @config.enabled = @config.metrics_enabled = true
    @config.url = "https://example.test/"
    @config.key = "test-key"
    @requests = []
  end

  def with_transport(code = "204")
    transport = Object.new
    requests = @requests
    transport.define_singleton_method(:post) do |url, body, headers, timeout:|
      requests << [url, JSON.parse(body), headers, timeout]
      Flare::HttpTransport::Response.new(code: code)
    end
    Flare.stub(:configuration, @config) do
      Flare::HttpTransport.stub(:new, transport) { yield }
    end
  end

  def test_reports_the_start_and_how_long_the_block_took_and_returns_result
    with_transport do
      result = Flare.heartbeat("Backup", every_minutes: 60, grace_minutes: 2) do
        assert_equal ["start"], @requests.map { |request| request[1]["status"] }
        :done
      end
      assert_equal :done, result
      url, data, headers, timeout = @requests.fetch(1)
      assert_equal "https://example.test/api/heartbeats", url
      assert_kind_of Integer, data.delete("duration_ms")
      assert_equal({"name" => "Backup", "every_minutes" => 60, "grace_minutes" => 2}, data)
      assert_equal "Bearer test-key", headers.fetch("Authorization")
      assert_equal Flare.rails_env_name, headers.fetch("Flare-Environment")
      assert_equal Flare.service_name_for_app, headers.fetch("Flare-Project")
      assert_equal 2, timeout
      assert Flare.heartbeat("Backup")
    end
  end

  def test_rejected_cron_reports_status_without_sensitive_values
    with_transport("422") do
      _, message = capture_io do
        refute Flare.heartbeat("Digest", cron: "0 9 * * *", time_zone: "UTC")
      end
      assert_includes message, "422"
      refute_includes message, @config.key
      assert_equal ["0 9 * * *", "UTC"], @requests.first[1].values_at("cron", "time_zone")
    end
  end

  def test_skips_disabled_and_unconfigured_clients
    with_transport do
      @config.enabled = false
      refute Flare.heartbeat("Backup")
      @config.enabled = true
      @config.key = nil
      refute Flare.heartbeat("Backup")
      assert_empty @requests
    end
  end

  def test_job_failure_reports_a_failure_and_propagates
    with_transport do
      assert_raises(ArgumentError) { Flare.heartbeat("Backup") { raise ArgumentError, "bad input" } }
      assert_equal [
        {"name" => "Backup", "status" => "start"},
        {"name" => "Backup", "status" => "fail", "message" => "ArgumentError: bad input"}
      ], @requests.map { |request| request[1] }
    end
  end

  def test_disabled_and_transport_failures_leave_the_job_alone
    with_transport do
      @config.metrics_enabled = false
      assert_equal 42, Flare.heartbeat("Backup") { 42 }
      assert_empty @requests
    end
    @config.metrics_enabled = true
    Flare.stub(:configuration, @config) do
      Flare::HttpTransport.stub(:new, -> { raise IOError }) do
        refute Flare.heartbeat("Backup")
        assert_equal 42, Flare.heartbeat("Backup") { 42 }
      end
    end
  end
end
