# frozen_string_literal: true

require "concurrent/map"
require_relative "metric_counter"

module Flare
  # Thread-safe storage for metric aggregation.
  # Uses Concurrent::Map for lock-free reads and writes.
  class MetricStorage
    def initialize
      @storage = Concurrent::Map.new
      @pid = $$
    end

    def increment(key, duration_ms:, error: false, slow: false)
      detect_forking
      counter_for(key).increment(duration_ms: duration_ms, error: error, slow: slow)
    end

    def add(key, count:, sum_ms:, error_count: 0, slow_count: 0, latency_buckets: nil, max_ms: nil)
      detect_forking
      counter_for(key).add(count: count, sum_ms: sum_ms, error_count: error_count, slow_count: slow_count,
                           latency_buckets: latency_buckets, max_ms: max_ms)
    end

    # Atomically retrieves and clears all metrics.
    # Returns a frozen hash of MetricKey => counter data.
    def drain
      detect_forking
      result = {}
      @storage.keys.each do |key|
        counter = @storage.delete(key)
        result[key] = counter.to_h if counter
      end
      result.freeze
    end

    def size
      detect_forking
      @storage.size
    end

    def empty?
      detect_forking
      @storage.empty?
    end

    def [](key)
      detect_forking
      @storage[key]
    end

    def after_fork
      return if @pid == $$

      @pid = $$
      @storage = Concurrent::Map.new
    end

    private

    def detect_forking
      after_fork
    end

    # Web and job counters also count latency buckets.
    def counter_for(key)
      @storage.compute_if_absent(key) do
        MetricCounter.new(latency: MetricCounter::LATENCY_NAMESPACES.include?(key.namespace))
      end
    end
  end
end
