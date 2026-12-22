# frozen_string_literal: true

require "digest"

require_relative "../metric_key"
require_relative "agent_handoff"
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
    #   total_bytes  the limit or size it's out of (memory, swap, disk)
    #   millicores   CPU it may use (1_500 is 1.5 cores)
    #   throttled_pct  share of CPU quota periods the container was held
    #                  back in, in hundredths (containers with a quota only)
    class Reporter
      NAMESPACE = "system"

      # Ingest rejects a whole flush over one service past 100 characters or
      # a target past 255, request metrics and all, so long names are cut,
      # ending in a digest of the whole name so two that differ late stay two.
      MAX_HOSTNAME = 100
      MAX_TARGET = 255

      def self.fit(name, max)
        name.length > max ? "#{name[0, max - 9]}~#{Digest::SHA256.hexdigest(name)[0, 8]}" : name
      end

      # Flare's normalization of project and environment keys.
      def self.normalize_key(key)
        key.to_s.strip.downcase.gsub(/[^a-z0-9_-]/, "-").squeeze("-").delete_suffix("-")
      end

      # Where metrics go: the key, project and environment, as Flare stores
      # them. Two apps sharing a key and a host each get their own reporter,
      # and flare-cli agent names its handoff file the same way.
      def self.destination_digest(api_key, project, environment)
        Digest::SHA256.hexdigest("#{api_key}\0#{normalize_key(project)}/#{normalize_key(environment)}")[0, 16]
      end

      def initialize(api_key:, hostname:, project: nil, environment: nil, reader: Reader.new, lock: nil, handoff: nil)
        @hostname = hostname.to_s.empty? ? "unknown" : self.class.fit(hostname.to_s, MAX_HOSTNAME)
        @reader = reader
        digest = self.class.destination_digest(api_key, project, environment)
        @lock = lock || HostLock.new(digest)
        @handoff = handoff || AgentHandoff.new(digest)
        @previous_cpu = nil
        @mutex = Mutex.new
      end

      # A forked child never holds its parent's lock (HostLock), so it starts
      # over at a lock check; CPU counters are machine-wide, so a reading
      # from before a fork still compares.
      def record(storage, bucket: Time.now.utc)
        @mutex.synchronize do
          unless @lock.held?
            @previous_cpu = nil
            return
          end

          bucket = Time.utc(bucket.year, bucket.month, bucket.day, bucket.hour, bucket.min, 0)
          # While an agent reports this host, send only what it didn't (a
          # disk only the app watches, say), under its name.
          agent = @handoff.agent
          hostname = agent ? self.class.fit(agent.hostname, MAX_HOSTNAME) : @hostname
          sent = agent ? agent.targets : []

          if sent.include?("cpu")
            # Kept current, so CPU is back on the first flush after the agent stops.
            @previous_cpu = @reader.cpu
          else
            record_cpu(storage, bucket, hostname)
          end
          memory, swap = @reader.memory_and_swap
          record_usage(storage, bucket, hostname, "memory", memory) unless sent.include?("memory")
          record_usage(storage, bucket, hostname, "swap", swap) unless sent.include?("swap")
          @reader.disks.each do |disk|
            target = self.class.fit("disk:#{disk.mount}", MAX_TARGET)
            record_usage(storage, bucket, hostname, target, disk) unless sent.include?(target)
          end
        end
      end

      private

      # Share of the CPU time available since the last flush. The first
      # flush (and the first after taking over the lock) has nothing to
      # compare with. A cgroup can burst past its quota for a moment, so
      # it's capped at 100%.
      def record_cpu(storage, bucket, hostname)
        cpu = @reader.cpu
        previous = @previous_cpu
        @previous_cpu = cpu
        return unless cpu && previous && previous.cores == cpu.cores

        total = cpu.total - previous.total
        busy = cpu.busy - previous.busy
        return unless total.positive? && busy >= 0

        gauge(storage, bucket, hostname, "cpu", "used_pct", [busy * 10_000 / total, 10_000].min)
        gauge(storage, bucket, hostname, "cpu", "millicores", (cpu.cores * 1000).round)

        periods = cpu.periods.to_i - previous.periods.to_i
        throttled = cpu.throttled.to_i - previous.throttled.to_i
        gauge(storage, bucket, hostname, "cpu", "throttled_pct", [throttled * 10_000 / periods, 10_000].min) if cpu.periods && periods.positive? && throttled >= 0
      end

      def record_usage(storage, bucket, hostname, target, usage)
        return unless usage && usage.total.to_i.positive?

        used = usage.used.clamp(0, usage.total)
        gauge(storage, bucket, hostname, target, "used_pct", used * 10_000 / usage.total)
        gauge(storage, bucket, hostname, target, "total_bytes", usage.total)
      end

      def gauge(storage, bucket, hostname, target, operation, value)
        key = MetricKey.new(bucket: bucket, namespace: NAMESPACE, service: hostname, target: self.class.fit(target, MAX_TARGET), operation: operation)
        storage.add(key, count: 1, sum_ms: value.to_i)
      end
    end
  end
end
