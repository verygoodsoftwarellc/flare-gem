# frozen_string_literal: true

require "concurrent/atomic/atomic_fixnum"

module Flare
  # Thread-safe counter for metric aggregation.
  # Uses atomic operations for lock-free increments.
  #
  # Note: Durations are stored as integer milliseconds. Sub-millisecond
  # durations are truncated to 0. For very fast operations (e.g., cache hits),
  # the sum_ms may undercount actual time spent.
  #
  # Web and job counters (latency: true) also count each request in one of
  # LATENCY_BUCKETS latency buckets and keep the slowest duration. Their count
  # is the buckets' sum, so a drain that reads the counter while a request is
  # still being counted can't send buckets that disagree with count.
  class MetricCounter
    # Upper edges in ms. Bucket 0 holds d <= 1, bucket i holds
    # EDGES[i-1] < d <= EDGES[i], and the last bucket holds d > 300000.
    LATENCY_EDGES_MS = [1, 2.5, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000, 60000, 300000].freeze
    LATENCY_BUCKETS = LATENCY_EDGES_MS.size + 1
    LATENCY_NAMESPACES = %w[web job].freeze

    def self.latency_bucket(duration_ms)
      LATENCY_EDGES_MS.bsearch_index { |edge| duration_ms <= edge } || LATENCY_EDGES_MS.size
    end

    def initialize(latency: false)
      # With latency on, @count only holds counts added without buckets.
      @count = Concurrent::AtomicFixnum.new(0)
      @sum_ms = Concurrent::AtomicFixnum.new(0)
      @error_count = Concurrent::AtomicFixnum.new(0)
      @slow_count = Concurrent::AtomicFixnum.new(0)
      return unless latency

      @latency_buckets = Array.new(LATENCY_BUCKETS) { Concurrent::AtomicFixnum.new(0) }
      @max_ms = Concurrent::AtomicFixnum.new(0)
    end

    def increment(duration_ms:, error: false, slow: false)
      duration_ms = duration_ms.to_i
      if @latency_buckets
        # Max before the bucket, and to_h reads them the other way round, so
        # max_ms is never below a request the buckets count.
        update_max(duration_ms)
        @latency_buckets[self.class.latency_bucket(duration_ms)].increment
      else
        @count.increment
      end
      @sum_ms.increment(duration_ms)
      @error_count.increment if error
      @slow_count.increment if slow
    end

    # Takes what to_h returns, so a drained metric can be added back. Buckets
    # are kept only when they add up to count. A count without them has no
    # latency breakdown, and this counter then sends none.
    def add(count:, sum_ms:, error_count: 0, slow_count: 0, latency_buckets: nil, max_ms: nil)
      count = count.to_i
      if @latency_buckets && latency_buckets && latency_buckets.size <= LATENCY_BUCKETS && latency_buckets.sum == count
        update_max(max_ms.to_i)
        latency_buckets.each_with_index { |n, i| @latency_buckets[i].increment(n) }
      else
        @count.increment(count)
      end
      @sum_ms.increment(sum_ms.to_i)
      @error_count.increment(error_count.to_i)
      @slow_count.increment(slow_count.to_i)
    end

    def count
      @latency_buckets ? @count.value + @latency_buckets.sum(&:value) : @count.value
    end

    def sum_ms
      @sum_ms.value
    end

    def error_count
      @error_count.value
    end

    def slow_count
      @slow_count.value
    end

    # latency_buckets drops trailing empty buckets and always adds up to
    # count. It and max_ms are left out for counters without latency, with
    # nothing counted, or with counts added without buckets.
    def to_h
      buckets = @latency_buckets&.map(&:value)
      unbucketed = @count.value
      hash = {
        count: buckets ? unbucketed + buckets.sum : unbucketed,
        sum_ms: @sum_ms.value,
        error_count: @error_count.value,
        slow_count: @slow_count.value
      }

      if buckets && unbucketed.zero? && (last = buckets.rindex(&:positive?))
        hash[:latency_buckets] = buckets[0..last]
        hash[:max_ms] = @max_ms.value
      end
      hash
    end

    private

    def update_max(duration_ms)
      @max_ms.update { |max| duration_ms > max ? duration_ms : max } if duration_ms > @max_ms.value
    end
  end
end
