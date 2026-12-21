# frozen_string_literal: true

require "digest"
require "socket"

require_relative "../metric_key"
require_relative "host_lock"
require_relative "reader"

module Flare
  module SystemMetrics
    # Records CPU, memory, swap and disk use into MetricStorage on each
    # metrics flush, from one process per host (HostLock).
    #
    # Rows are namespace "system", service the host name, target the
    # resource ("cpu", "memory", "swap", "disk:/"), operation the measure.
    # Each sample is count 1 with the value in sum_ms, so the server's
    # sum / count is the average for any minute however many samples (or
    # reporting processes) it got.
    #
    #   used_pct     percent used, in hundredths (8_550 is 85.5%)
    #   used_bytes   bytes used (memory, swap, disk)
    #   total_bytes  the limit or size those are out of
    #   millicores   CPU it may use (1_500 is 1.5 cores)
    #   throttled_pct  share of CPU quota periods the container was held
    #                  back in, in hundredths (containers with a quota only)
    class Reporter
      NAMESPACE = "system"

      def initialize(api_key:, hostname: nil, reader: Reader.new, lock: nil)
        @hostname = hostname || self.class.default_hostname
        @reader = reader
        @lock = lock || HostLock.new(Digest::SHA256.hexdigest(api_key.to_s)[0, 16])
        @previous_cpu = nil
        @pid = Process.pid
        @mutex = Mutex.new
      end

      # Heroku's hostname is a random id per dyno boot; DYNO ("web.1") is
      # the name people know and survives restarts. Render's is a pod name
      # that changes each deploy.
      HOSTNAME_VARIABLES = %w[DYNO RENDER_INSTANCE_ID].freeze

      def self.default_hostname
        HOSTNAME_VARIABLES.map { |name| ENV[name].to_s }.find { |value| !value.empty? } || Socket.gethostname
      rescue StandardError
        "unknown"
      end

      def record(storage, bucket: Time.now.utc)
        @mutex.synchronize do
          detect_fork
          unless @lock.held?
            @previous_cpu = nil
            return
          end

          bucket = Time.utc(bucket.year, bucket.month, bucket.day, bucket.hour, bucket.min, 0)
          record_cpu(storage, bucket)
          record_usage(storage, bucket, "memory", @reader.memory)
          record_usage(storage, bucket, "swap", @reader.swap)
          @reader.disks.each { |disk| record_usage(storage, bucket, "disk:#{disk.mount}", disk) }
        end
      end

      private

      # Share of the CPU time available since the last flush. The first
      # flush (and the first after taking over the lock) has nothing to
      # compare with. A cgroup can burst past its quota for a moment, so
      # it's capped at 100%.
      def record_cpu(storage, bucket)
        cpu = @reader.cpu
        previous = @previous_cpu
        @previous_cpu = cpu
        return unless cpu && previous && previous.cores == cpu.cores

        total = cpu.total - previous.total
        busy = cpu.busy - previous.busy
        return unless total.positive? && busy >= 0

        gauge(storage, bucket, "cpu", "used_pct", [busy * 10_000 / total, 10_000].min)
        gauge(storage, bucket, "cpu", "millicores", (cpu.cores * 1000).round)

        periods = cpu.periods.to_i - previous.periods.to_i
        throttled = cpu.throttled.to_i - previous.throttled.to_i
        gauge(storage, bucket, "cpu", "throttled_pct", [throttled * 10_000 / periods, 10_000].min) if cpu.periods && periods.positive? && throttled >= 0
      end

      def record_usage(storage, bucket, target, usage)
        return unless usage && usage.total.to_i.positive?

        used = usage.used.clamp(0, usage.total)
        gauge(storage, bucket, target, "used_pct", used * 10_000 / usage.total)
        gauge(storage, bucket, target, "used_bytes", used)
        gauge(storage, bucket, target, "total_bytes", usage.total)
      end

      def gauge(storage, bucket, target, operation, value)
        key = MetricKey.new(bucket: bucket, namespace: NAMESPACE, service: @hostname, target: target, operation: operation)
        storage.add(key, count: 1, sum_ms: value.to_i)
      end

      def detect_fork
        return if @pid == Process.pid

        @pid = Process.pid
        @previous_cpu = nil
      end
    end
  end
end
