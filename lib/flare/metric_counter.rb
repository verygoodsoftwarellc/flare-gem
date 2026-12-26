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
  # LATENCY_NAMESPACES counters (latency: true) also count each request in one of
  # LATENCY_BUCKETS latency buckets and keep the slowest duration. Their count
  # is the buckets' sum, so a drain that reads the counter while a request is
  # still being counted can't send buckets that disagree with count.
  class MetricCounter
    # Upper edges in ms. Bucket 0 holds d <= 1, bucket i holds
    # EDGES[i-1] < d <= EDGES[i], and the last bucket holds d > 300000.
    LATENCY_EDGES_MS = [1, 2.5, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000, 60000, 300000].freeze
    LATENCY_BUCKETS = LATENCY_EDGES_MS.size + 1
    LATENCY_NAMESPACES = %w[web job queue].freeze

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

      # One lock for the buckets and max, so to_h reads them together.
      @latency_lock = Mutex.new
      @latency_buckets = Array.new(LATENCY_BUCKETS, 0)
      @max_ms = 0
    end

    def increment(duration_ms:, error: false, slow: false)
      # A span that ends before it starts would make sum_ms negative, and the
      # Worker rejects the whole flush over one negative sum.
      duration_ms = [duration_ms.to_i, 0].max
      if @latency_buckets
        bucket = self.class.latency_bucket(duration_ms)
        @latency_lock.synchronize do
          @latency_buckets[bucket] += 1
          @max_ms = duration_ms if duration_ms > @max_ms
        end
      else
        @count.increment
      end
      @sum_ms.increment(duration_ms)
      @error_count.increment if error
      @slow_count.increment if slow
    end

    def add(count:, sum_ms:, error_count: 0, slow_count: 0)
      @count.increment(count.to_i)
      @sum_ms.increment(sum_ms.to_i)
      @error_count.increment(error_count.to_i)
      @slow_count.increment(slow_count.to_i)
    end

    def count
      to_h[:count]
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
      buckets, max_ms = @latency_lock.synchronize { [@latency_buckets.dup, @max_ms] } if @latency_buckets
      unbucketed = @count.value
      hash = {
        count: buckets ? unbucketed + buckets.sum : unbucketed,
        sum_ms: @sum_ms.value,
        error_count: @error_count.value,
        slow_count: @slow_count.value
      }

      if buckets && unbucketed.zero? && (last = buckets.rindex(&:positive?))
        hash[:latency_buckets] = buckets[0..last]
        hash[:max_ms] = max_ms
      end
      hash
    end
  end
end
