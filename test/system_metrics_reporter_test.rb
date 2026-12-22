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

    def memory_and_swap
      [memory, swap]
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

  class FakeHandoff
    attr_accessor :agent
  end

  def setup
    @storage = Flare::MetricStorage.new
    @reader = FakeReader.new
    @lock = FakeLock.new
    @handoff = FakeHandoff.new
    @reporter = Flare::SystemMetrics::Reporter.new(api_key: "key", hostname: "web.1", reader: @reader, lock: @lock, handoff: @handoff)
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

  def test_long_names_are_cut_to_what_ingest_takes
    reporter = Flare::SystemMetrics::Reporter.new(api_key: "key", hostname: "h" * 150, reader: @reader, lock: @lock)
    @reader.disks = [Reader::Disk.new(mount: "/" + "m" * 300, used: 1, total: 2)]

    reporter.record(@storage, bucket: BUCKET)

    key = @storage.drain.keys.first
    assert_equal 100, key.service.length
    assert_equal 255, key.target.length
  end

  def test_long_names_that_differ_late_stay_apart
    @reader.disks = [Reader::Disk.new(mount: "/" + "m" * 300 + "a", used: 1, total: 2),
                     Reader::Disk.new(mount: "/" + "m" * 300 + "b", used: 2, total: 2)]

    @reporter.record(@storage, bucket: BUCKET)

    assert_equal 2, @storage.drain.keys.map(&:target).uniq.size
  end

  def test_a_blank_hostname_is_unknown
    reporter = Flare::SystemMetrics::Reporter.new(api_key: "key", hostname: "", reader: @reader, lock: @lock)
    @reader.memory = Reader::Usage.new(used: 1, total: 2)

    reporter.record(@storage, bucket: BUCKET)

    assert_equal "unknown", @storage.drain.keys.first.service
  end

  def test_two_apps_sharing_a_key_on_one_host_each_report
    key = "shared-#{Process.pid}-#{rand(1_000_000)}"
    first = Flare::SystemMetrics::Reporter.new(api_key: key, hostname: "h", project: "shop", environment: "production", reader: @reader)
    second = Flare::SystemMetrics::Reporter.new(api_key: key, hostname: "h", project: "blog", environment: "production", reader: @reader)
    @reader.memory = Reader::Usage.new(used: 1, total: 2)
    first_storage = Flare::MetricStorage.new
    second_storage = Flare::MetricStorage.new

    first.record(first_storage, bucket: BUCKET)
    second.record(second_storage, bucket: BUCKET)

    refute first_storage.empty?
    refute second_storage.empty?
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

  def test_leaves_the_host_to_a_reporting_agent_but_not_disks_it_does_not_cover
    @handoff.agent = Flare::SystemMetrics::AgentHandoff::Agent.new("db-1", ["cpu", "memory", "disk:/"])
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1)
    @reader.memory = Reader::Usage.new(used: 1, total: 2)
    @reader.disks = [Reader::Disk.new(mount: "/", used: 1, total: 2), Reader::Disk.new(mount: "/data", used: 95, total: 100)]

    @reporter.record(@storage, bucket: BUCKET)

    assert_equal [["db-1", "disk:/data", "total_bytes"], ["db-1", "disk:/data", "used_pct"]],
      @storage.drain.keys.map { |key| [key.service, key.target, key.operation] }.sort
  end

  def test_sends_what_an_agent_could_not_read_under_its_name
    @handoff.agent = Flare::SystemMetrics::AgentHandoff::Agent.new("db-1", ["disk:/"])
    @reader.memory = Reader::Usage.new(used: 1, total: 4)
    @reader.disks = [Reader::Disk.new(mount: "/", used: 1, total: 2)]

    @reporter.record(@storage, bucket: BUCKET)

    assert_equal [["db-1", "memory", "total_bytes"], ["db-1", "memory", "used_pct"]],
      @storage.drain.keys.map { |key| [key.service, key.target, key.operation] }.sort
  end

  def test_cpu_is_back_on_the_first_flush_after_the_agent_stops
    @handoff.agent = Flare::SystemMetrics::AgentHandoff::Agent.new("db-1", ["cpu"])
    @reader.cpu = Reader::Cpu.new(busy: 0, total: 0, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)

    @handoff.agent = nil
    @reader.cpu = Reader::Cpu.new(busy: 25, total: 100, cores: 1)
    @reporter.record(@storage, bucket: BUCKET)

    assert_equal 2500, value("cpu", "used_pct")
  end

  def test_destination_matches_flares_keys_and_the_agents_handoff_name
    # flare-cli's TestHandoffNameMatchesTheGems pins the same digest.
    digest = Flare::SystemMetrics::Reporter.destination_digest("key", "acme-shop", "production")

    assert_equal "0316c1d5a10734c9", digest
    assert_equal digest, Flare::SystemMetrics::Reporter.destination_digest("key", "acme/shop", "production")
    assert_equal digest, Flare::SystemMetrics::Reporter.destination_digest("key", " Acme::Shop ", "Production")
  end

  private

  def key(target, operation)
    Flare::MetricKey.new(bucket: Time.utc(2026, 12, 21, 12, 34), namespace: "system", service: "web.1", target: target, operation: operation)
  end

  def value(target, operation)
    @storage[key(target, operation)]&.sum_ms
  end
end
