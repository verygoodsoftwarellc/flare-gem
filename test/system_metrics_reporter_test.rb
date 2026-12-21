# frozen_string_literal: true

require_relative "test_helper"
require "flare/metric_storage"
require "flare/system_metrics/reporter"

class SystemMetricsReporterTest < Minitest::Test
  Reader = Flare::SystemMetrics::Reader
  BUCKET = Time.utc(2026, 12, 21, 12, 34, 56)

  class FakeReader
    attr_accessor :cpu, :memory, :swap, :disks

    def initialize
      @disks = []
    end
  end

  class FakeLock
    attr_accessor :held

    def initialize(held = true)
      @held = held
    end

    def held?
      @held
    end
  end

  def setup
    @storage = Flare::MetricStorage.new
    @reader = FakeReader.new
    @lock = FakeLock.new
    @reporter = Flare::SystemMetrics::Reporter.new(api_key: "key", hostname: "web.1", reader: @reader, lock: @lock)
  end

  def test_cpu_needs_two_readings
    @reader.cpu = Reader::Cpu.new(busy: 100, total: 1000, cores: 2)
    @reporter.record(@storage, bucket: BUCKET)
    assert_nil value("cpu", "used_pct")

    @reader.cpu = Reader::Cpu.new(busy: 400, total: 2000, cores: 2)
    @reporter.record(@storage, bucket: BUCKET)

    assert_equal 3000, value("cpu", "used_pct")
    assert_equal 2000, value("cpu", "millicores")
  end

  def test_cpu_throttling_is_the_share_of_quota_periods_held_back
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1, periods: 100, throttled: 10)
    @reporter.record(@storage, bucket: BUCKET)
    @reader.cpu = Reader::Cpu.new(busy: 10, total: 100, cores: 1, periods: 700, throttled: 160)
    @reporter.record(@storage, bucket: BUCKET)

    assert_equal 2500, value("cpu", "throttled_pct")
  end

  def test_no_throttling_without_a_quota
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)
    @reader.cpu = Reader::Cpu.new(busy: 10, total: 100, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)

    assert_nil value("cpu", "throttled_pct")
  end

  def test_cpu_caps_at_100_percent
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)
    @reader.cpu = Reader::Cpu.new(busy: 1200, total: 1000, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)

    assert_equal 10_000, value("cpu", "used_pct")
  end

  def test_cpu_skips_a_reading_when_the_limit_changed
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)
    @reader.cpu = Reader::Cpu.new(busy: 10, total: 100, cores: 2)
    @reporter.record(@storage, bucket: BUCKET)

    assert_nil value("cpu", "used_pct")
  end

  def test_usage_gauges
    @reader.memory = Reader::Usage.new(used: 750, total: 1000)
    @reader.disks = [Reader::Disk.new(mount: "/", used: 95, total: 100)]

    @reporter.record(@storage, bucket: BUCKET)

    assert_equal 7500, value("memory", "used_pct")
    assert_equal 750, value("memory", "used_bytes")
    assert_equal 1000, value("memory", "total_bytes")
    assert_equal 9500, value("disk:/", "used_pct")
    assert_nil value("swap", "used_pct")
  end

  def test_samples_add_so_sum_over_count_is_the_average
    @reader.memory = Reader::Usage.new(used: 500, total: 1000)
    @reporter.record(@storage, bucket: BUCKET)
    @reader.memory = Reader::Usage.new(used: 700, total: 1000)
    @reporter.record(@storage, bucket: BUCKET)

    counter = @storage.drain[key("memory", "used_pct")]
    assert_equal 2, counter[:count]
    assert_equal 12_000, counter[:sum_ms]
  end

  def test_nothing_without_the_host_lock
    @lock.held = false
    @reader.memory = Reader::Usage.new(used: 1, total: 2)

    @reporter.record(@storage, bucket: BUCKET)

    assert @storage.empty?
  end

  def test_losing_the_lock_forgets_the_last_cpu_reading
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)
    @lock.held = false
    @reporter.record(@storage, bucket: BUCKET)
    @lock.held = true
    @reader.cpu = Reader::Cpu.new(busy: 10, total: 100, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)

    assert_nil value("cpu", "used_pct")
  end

  def test_heroku_dyno_name_is_the_hostname
    ENV["DYNO"] = "web.2"
    assert_equal "web.2", Flare::SystemMetrics::Reporter.default_hostname
  ensure
    ENV.delete("DYNO")
  end

  private

  def key(target, operation)
    Flare::MetricKey.new(bucket: Time.utc(2026, 12, 21, 12, 34), namespace: "system", service: "web.1", target: target, operation: operation)
  end

  def value(target, operation)
    @storage[key(target, operation)]&.sum_ms
  end
end
