# frozen_string_literal: true

require_relative "test_helper"
require "flare/metric_key"
require "flare/metric_storage"

class MetricStorageTest < Minitest::Test
  def setup
    @storage = Flare::MetricStorage.new
  end

  def test_empty_initially
    assert @storage.empty?
    assert_equal 0, @storage.size
  end

  def test_increment_creates_counter
    key = create_key("web", "rails", "UsersController", "show")
    @storage.increment(key, duration_ms: 100, error: false)

    refute @storage.empty?
    assert_equal 1, @storage.size
    assert_equal 1, @storage[key].count
  end

  def test_increment_same_key_accumulates
    key = create_key("web", "rails", "UsersController", "show")
    @storage.increment(key, duration_ms: 100, error: false)
    @storage.increment(key, duration_ms: 200, error: true)

    assert_equal 1, @storage.size
    assert_equal 2, @storage[key].count
    assert_equal 300, @storage[key].sum_ms
    assert_equal 1, @storage[key].error_count
  end

  def test_add_accumulates_raw_counter_values
    key = create_key("sdk", "flare-ruby", "tracing", "dropped_spans")

    @storage.add(key, count: 5, sum_ms: 0)
    @storage.add(key, count: 2, sum_ms: 10, error_count: 1)

    assert_equal 1, @storage.size
    assert_equal 7, @storage[key].count
    assert_equal 10, @storage[key].sum_ms
    assert_equal 1, @storage[key].error_count
  end

  def test_increment_different_keys
    key1 = create_key("web", "rails", "UsersController", "show")
    key2 = create_key("web", "rails", "UsersController", "index")

    @storage.increment(key1, duration_ms: 100, error: false)
    @storage.increment(key2, duration_ms: 200, error: false)

    assert_equal 2, @storage.size
    assert_equal 1, @storage[key1].count
    assert_equal 1, @storage[key2].count
  end

  def test_drain_returns_data_and_clears
    key1 = create_key("web", "rails", "UsersController", "show")
    key2 = create_key("db", "pg", "users", "SELECT")

    @storage.increment(key1, duration_ms: 100, error: false)
    @storage.increment(key2, duration_ms: 50, error: false)

    result = @storage.drain

    # Check result has the data
    assert_equal 2, result.size
    assert_equal({ count: 1, sum_ms: 100, error_count: 0, slow_count: 0, latency_buckets: [0, 0, 0, 0, 0, 0, 1], max_ms: 100 }, result[key1])
    assert_equal({ count: 1, sum_ms: 50, error_count: 0, slow_count: 0 }, result[key2])

    # Check storage is now empty
    assert @storage.empty?
  end

  def test_only_web_and_job_keys_count_latency_buckets
    %w[web job db http cache view sdk error].each do |namespace|
      @storage.increment(create_key(namespace, "svc", "target", "op"), duration_ms: 3)
    end

    with_buckets = @storage.drain.select { |_key, values| values.key?(:latency_buckets) || values.key?(:max_ms) }

    assert_equal %w[job web], with_buckets.keys.map(&:namespace).sort
    with_buckets.each_value do |values|
      assert_equal [0, 0, 1], values[:latency_buckets]
      assert_equal 3, values[:max_ms]
    end
  end

  def test_drained_metrics_add_back_with_their_latency
    key = create_key("web", "rails", "UsersController", "show")
    @storage.increment(key, duration_ms: 2)
    @storage.increment(key, duration_ms: 700, slow: true)
    drained = @storage.drain[key]

    @storage.increment(key, duration_ms: 0, error: true)
    @storage.add(key, **drained)

    assert_equal({ count: 3, sum_ms: 702, error_count: 1, slow_count: 1, latency_buckets: [1, 1, 0, 0, 0, 0, 0, 0, 0, 1], max_ms: 700 }, @storage.drain[key])
  end

  def test_adding_a_web_count_without_buckets_sends_the_count_without_buckets
    key = create_key("web", "rails", "UsersController", "show")
    @storage.increment(key, duration_ms: 10)
    @storage.add(key, count: 2, sum_ms: 30)

    assert_equal({ count: 3, sum_ms: 40, error_count: 0, slow_count: 0 }, @storage.drain[key])
  end

  def test_drains_racing_increments_send_buckets_that_add_up_to_count
    key = create_key("web", "rails", "UsersController", "show")
    running = true
    writers = 4.times.map do |i|
      Thread.new do
        n = 0
        loop do
          @storage.increment(key, duration_ms: (n += 1) % 400 + i)
          Thread.pass if (n % 50).zero?
          break unless running
        end
      end
    end

    drained = 200.times.filter_map do
      Thread.pass
      @storage.drain[key]
    end
    running = false
    writers.each(&:join)
    drained << @storage.drain[key] if @storage[key]

    refute_empty drained
    drained.each do |values|
      # A counter drained before its first increment lands sends no buckets.
      assert_equal values[:count], values.fetch(:latency_buckets, []).sum
    end
  end

  def test_drain_returns_frozen_hash
    key = create_key("web", "rails", "UsersController", "show")
    @storage.increment(key, duration_ms: 100, error: false)

    result = @storage.drain

    assert result.frozen?
  end

  def test_thread_safe_increments
    key = create_key("web", "rails", "UsersController", "show")
    threads = []

    10.times do
      threads << Thread.new do
        100.times do
          @storage.increment(key, duration_ms: 1, error: false)
        end
      end
    end

    threads.each(&:join)

    assert_equal 1000, @storage[key].count
  end

  def test_thread_safe_different_keys
    threads = []

    10.times do |i|
      threads << Thread.new do
        key = create_key("web", "rails", "Controller#{i}", "action")
        100.times do
          @storage.increment(key, duration_ms: 1, error: false)
        end
      end
    end

    threads.each(&:join)

    assert_equal 10, @storage.size
  end

  def test_forked_child_does_not_drain_inherited_metrics
    key = create_key("web", "rails", "UsersController", "show")
    @storage.increment(key, duration_ms: 100, error: false)
    reader, writer = IO.pipe

    pid = fork do
      reader.close
      writer.write(@storage.drain.size.to_s)
      writer.close
      exit!
    end
    writer.close
    Process.wait(pid)

    assert_equal "0", reader.read
    assert_equal 1, @storage.size
  ensure
    reader&.close
    writer&.close unless writer&.closed?
  end

  private

  def create_key(namespace, service, target, operation)
    Flare::MetricKey.new(
      bucket: Time.now,
      namespace: namespace,
      service: service,
      target: target,
      operation: operation
    )
  end
end
