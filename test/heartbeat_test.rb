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

  def with_transport(*codes)
    codes = ["204"] if codes.empty?
    transport = Object.new
    requests = @requests
    transport.define_singleton_method(:post) do |url, body, headers, timeout:|
      requests << [url, JSON.parse(body), headers, timeout]
      code = codes.size > 1 ? codes.shift : codes.first
      raise code if code.is_a?(Class)
      Flare::HttpTransport::Response.new(code: code)
    end
    @sleeps = []
    sleeps = @sleeps
    Flare.stub(:configuration, @config) do
      Flare.stub(:sleep, ->(seconds) { sleeps << seconds }) do
        Flare::HttpTransport.stub(:new, transport) { yield }
      end
    end
  end

  def test_reports_how_long_the_block_took_and_returns_result
    with_transport do
      result = Flare.heartbeat("Backup", every_minutes: 60, grace_minutes: 2) do
        assert_empty @requests
        :done
      end
      assert_equal :done, result
      url, data, headers, timeout = @requests.sole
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

  def guarded_job(ready)
    Flare.heartbeat("Guarded") do
      return :skipped unless ready
      :ran
    end
  end

  def test_an_early_return_from_the_block_still_ends_the_run
    with_transport do
      assert_equal :skipped, guarded_job(false)
      assert_equal [nil], @requests.map { |request| request[1]["status"] }
      assert_kind_of Integer, @requests.last[1]["duration_ms"]
      assert_equal :ran, guarded_job(true)
      assert_equal 2, @requests.size
    end
  end

  def test_an_interrupt_sends_no_beat
    with_transport do
      assert_raises(Interrupt) { Flare.heartbeat("Backup") { raise Interrupt } }
      assert_empty @requests
    end
  end

  def test_a_killed_thread_sends_no_beat
    with_transport do
      entered = Queue.new
      thread = Thread.new { Flare.heartbeat("Backup") { entered << true; sleep } }
      entered.pop
      thread.kill.join
      assert_empty @requests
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

  def test_retries_a_final_beat_after_a_5xx_or_connection_error
    with_transport("503", IOError, "204") do
      assert Flare.heartbeat("Backup")
      assert_equal 3, @requests.size
      assert_equal 2, @sleeps.size
      assert @sleeps.all? { |seconds| seconds.between?(0.4, 1.2) }
    end
  end

  def test_gives_up_after_two_retries_and_never_retries_a_4xx
    with_transport("503") do
      assert_equal :done, Flare.heartbeat("Backup") { :done }
      assert_equal [nil, nil, nil], @requests.map { |request| request[1]["status"] }
    end
    @requests.clear
    with_transport("422") do
      _, message = capture_io { refute Flare.heartbeat("Backup") }
      assert_includes message, "422"
      assert_equal 1, @requests.size
    end
  end

  def test_does_not_retry_a_redirect_or_a_beat_that_cannot_be_encoded
    with_transport("308") do
      refute Flare.heartbeat("Backup")
      assert_equal 1, @requests.size
    end
    @requests.clear
    with_transport do
      refute Flare.heartbeat("Backup\xFF".b.force_encoding("UTF-8"))
      assert_empty @requests
      assert_empty @sleeps
    end
  end

  def test_a_broken_configuration_still_runs_the_job
    @config.key = 123
    with_transport do
      assert_equal 42, Flare.heartbeat("Backup") { 42 }
      assert_empty @requests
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
      data = @requests.sole[1]
      assert_kind_of Integer, data.delete("duration_ms")
      assert_equal({"name" => "Backup", "status" => "fail", "message" => "ArgumentError: bad input"}, data)
    end
  end

  def test_a_failure_with_invalid_utf8_in_its_message_still_beats
    with_transport do
      assert_raises(RuntimeError) { Flare.heartbeat("Backup") { raise "bad byte: \xFF".dup.force_encoding("UTF-8") } }
      assert_equal "fail", @requests.sole[1]["status"]
    end
  end

  def test_a_binary_message_with_an_invalid_byte_still_sends_a_fail_beat
    with_transport do
      assert_raises(ArgumentError) { Flare.heartbeat("Import") { raise ArgumentError, "bad \xFF byte".b } }
      data = @requests.sole[1]
      assert_equal "fail", data["status"]
      assert_equal "ArgumentError: bad \uFFFD byte", data["message"]
    end
  end

  def test_the_failure_message_is_cleaned_as_error_messages_says
    message = "charge failed for jane@example.com card 4111 1111 1111 1111 token " + "sk_" + "live_" + "a" * 24
    {
      filtered: "ArgumentError: charge failed for [FILTERED] card [FILTERED] token [FILTERED]",
      strict: "ArgumentError: charge failed for ? card ? ? ? ? token ?",
    }.each do |mode, expected|
      @config.error_messages = mode
      @requests.clear
      with_transport do
        assert_raises(ArgumentError) { Flare.heartbeat("Billing") { raise ArgumentError, message } }
        assert_equal expected, @requests.sole[1]["message"]
      end
    end
  end

  def test_a_strict_failure_message_in_another_encoding_keeps_its_text
    @config.error_messages = :strict
    with_transport do
      assert_raises(ArgumentError) { Flare.heartbeat("Import") { raise ArgumentError, "caf\xE9 row skipped".dup.force_encoding(Encoding::ISO_8859_1) } }
      assert_equal "ArgumentError: café row skipped", @requests.sole[1]["message"]
    end
  end

  def test_a_long_failure_message_is_capped_at_255_characters
    with_transport do
      assert_raises(ArgumentError) { Flare.heartbeat("Backup") { raise ArgumentError, "é" * 300 } }
      message = @requests.sole[1]["message"]
      assert_equal 255, message.length
      assert message.start_with?("ArgumentError: éé")
    end
  end

  class UnreadableError < StandardError
    def message
      raise "no message"
    end
  end

  def test_a_message_that_cannot_be_read_still_sends_the_class_and_reraises_the_job_error
    with_transport do
      assert_raises(UnreadableError) { Flare.heartbeat("Backup") { raise UnreadableError } }
      assert_equal ["fail", "HeartbeatTest::UnreadableError"], @requests.sole[1].values_at("status", "message")
    end
  end

  def test_disabled_and_transport_failures_leave_the_job_alone
    with_transport do
      @config.metrics_enabled = false
      assert_equal 42, Flare.heartbeat("Backup") { 42 }
      assert_empty @requests
    end
    @config.metrics_enabled = true
    with_transport(IOError) do
      refute Flare.heartbeat("Backup")
      assert_equal 42, Flare.heartbeat("Backup") { 42 }
    end
  end
end
