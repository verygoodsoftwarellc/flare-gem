# frozen_string_literal: true

require_relative "test_helper"
require "flare/metric_counter"

class MetricCounterTest < Minitest::Test
  def test_initial_values
    counter = Flare::MetricCounter.new

    assert_equal 0, counter.count
    assert_equal 0, counter.sum_ms
    assert_equal 0, counter.error_count
  end

  def test_increment_without_error
    counter = Flare::MetricCounter.new
    counter.increment(duration_ms: 100, error: false)

    assert_equal 1, counter.count
    assert_equal 100, counter.sum_ms
    assert_equal 0, counter.error_count
  end

  def test_increment_with_error
    counter = Flare::MetricCounter.new
    counter.increment(duration_ms: 50, error: true)

    assert_equal 1, counter.count
    assert_equal 50, counter.sum_ms
    assert_equal 1, counter.error_count
  end

  def test_multiple_increments
    counter = Flare::MetricCounter.new
    counter.increment(duration_ms: 100, error: false)
    counter.increment(duration_ms: 200, error: true)
    counter.increment(duration_ms: 150, error: false)

    assert_equal 3, counter.count
    assert_equal 450, counter.sum_ms
    assert_equal 1, counter.error_count
  end

  def test_add_accumulates_raw_values
    counter = Flare::MetricCounter.new

    counter.add(count: 5, sum_ms: 20, error_count: 2)

    assert_equal 5, counter.count
    assert_equal 20, counter.sum_ms
    assert_equal 2, counter.error_count
  end

  def test_to_h
    counter = Flare::MetricCounter.new
    counter.increment(duration_ms: 100, error: false)
    counter.increment(duration_ms: 200, error: true)

    expected = {
      count: 2,
      sum_ms: 300,
      error_count: 1,
      slow_count: 0
    }

    assert_equal expected, counter.to_h
  end

  def test_latency_bucket_boundaries
    {
      0 => 0, 1 => 0, 2 => 1, 3 => 2, 5 => 2, 6 => 3, 10 => 3, 25 => 4, 50 => 5, 100 => 6, 250 => 7,
      500 => 8, 1000 => 9, 1001 => 10, 2500 => 10, 5000 => 11, 10_000 => 12, 30_000 => 13,
      60_000 => 14, 300_000 => 15, 300_001 => 16, 10_000_000 => 16
    }.each do |duration_ms, bucket|
      assert_equal bucket, Flare::MetricCounter.latency_bucket(duration_ms), "#{duration_ms}ms"
    end
  end

  def test_latency_counter_counts_buckets_and_max
    counter = Flare::MetricCounter.new(latency: true)
    [0, 1, 2, 3, 1000, 1001, 300_000, 300_001].each { |ms| counter.increment(duration_ms: ms) }

    hash = counter.to_h

    assert_equal 8, counter.count
    assert_equal 8, hash[:count]
    assert_equal [2, 1, 1, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 1, 1], hash[:latency_buckets]
    assert_equal 300_001, hash[:max_ms]
    assert_equal 602_008, hash[:sum_ms]
  end

  def test_latency_buckets_drop_trailing_empty_buckets
    counter = Flare::MetricCounter.new(latency: true)
    counter.increment(duration_ms: 1)
    counter.increment(duration_ms: 40)
    counter.increment(duration_ms: 12)

    assert_equal({ count: 3, sum_ms: 53, error_count: 0, slow_count: 0, latency_buckets: [1, 0, 0, 0, 1, 1], max_ms: 40 }, counter.to_h)
  end

  def test_latency_counter_with_nothing_counted_sends_no_buckets
    assert_equal({ count: 0, sum_ms: 0, error_count: 0, slow_count: 0 }, Flare::MetricCounter.new(latency: true).to_h)
  end

  def test_counter_without_latency_sends_no_buckets
    counter = Flare::MetricCounter.new
    counter.increment(duration_ms: 5)
    counter.add(count: 1, sum_ms: 5, latency_buckets: [0, 0, 1], max_ms: 5)

    assert_equal({ count: 2, sum_ms: 10, error_count: 0, slow_count: 0 }, counter.to_h)
  end

  def test_add_merges_latency_buckets_and_max
    counter = Flare::MetricCounter.new(latency: true)
    counter.increment(duration_ms: 3)
    counter.add(count: 3, sum_ms: 900, error_count: 1, slow_count: 1, latency_buckets: [1, 0, 0, 0, 0, 0, 0, 0, 2], max_ms: 450)

    assert_equal({ count: 4, sum_ms: 903, error_count: 1, slow_count: 1, latency_buckets: [1, 0, 1, 0, 0, 0, 0, 0, 2], max_ms: 450 }, counter.to_h)
  end

  def test_add_keeps_the_higher_max
    counter = Flare::MetricCounter.new(latency: true)
    counter.increment(duration_ms: 800)
    counter.add(count: 1, sum_ms: 4, latency_buckets: [0, 0, 1], max_ms: 4)

    assert_equal 800, counter.to_h[:max_ms]
  end

  # A count with no buckets, or buckets that don't add up to it, would make
  # the payload's buckets disagree with its count, so the buckets go.
  def test_add_without_matching_buckets_keeps_the_count_and_drops_the_buckets
    [nil, [1], [0, 0, 5], Array.new(18, 0).tap { |b| b[0] = 2 }].each do |buckets|
      counter = Flare::MetricCounter.new(latency: true)
      counter.increment(duration_ms: 3)
      counter.add(count: 2, sum_ms: 20, latency_buckets: buckets, max_ms: 10)

      assert_equal({ count: 3, sum_ms: 23, error_count: 0, slow_count: 0 }, counter.to_h, buckets.inspect)
      assert_equal 3, counter.count
    end
  end

  def test_latency_thread_safety
    counter = Flare::MetricCounter.new(latency: true)
    threads = 10.times.map do |i|
      Thread.new do
        100.times { |n| counter.increment(duration_ms: i * 100 + n) }
      end
    end
    threads.each(&:join)

    hash = counter.to_h
    assert_equal 1000, hash[:count]
    assert_equal 1000, hash[:latency_buckets].sum
    assert_equal 999, hash[:max_ms]
  end

  def test_thread_safety
    counter = Flare::MetricCounter.new
    threads = []

    10.times do
      threads << Thread.new do
        100.times do
          counter.increment(duration_ms: 1, error: false)
        end
      end
    end

    threads.each(&:join)

    assert_equal 1000, counter.count
    assert_equal 1000, counter.sum_ms
  end
end
