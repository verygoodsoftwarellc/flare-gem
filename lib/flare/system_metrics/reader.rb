# frozen_string_literal: true

require "etc"

module Flare
  module SystemMetrics
    # Reads what the machine this process runs on is using, from procfs and
    # cgroup files under `root` (tests point it at a fixture tree). Under a
    # CPU or memory limit (a container, a systemd MemoryMax=) the numbers are
    # against that limit, since that's what the process gets throttled or
    # OOM-killed at; otherwise they're the whole host's. Anything it can't
    # read is left out, never raised.
    class Reader
      Cpu = Struct.new(:busy, :total, :cores, :periods, :throttled, keyword_init: true)
      Usage = Struct.new(:used, :total, keyword_init: true)
      Disk = Struct.new(:mount, :used, :total, keyword_init: true)

      # cgroup v1 says "no limit" with the largest page-aligned int64.
      UNLIMITED = 2**62
      DF_TIMEOUT = 2

      # On Heroku /proc/stat is a host shared with other customers' dynos,
      # so without a cgroup quota there's no CPU number worth sending.
      def initialize(root: "/", disk_paths: ["/"], host_cpu: !ENV.key?("DYNO"), clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) })
        @root = root
        @disk_paths = disk_paths
        @host_cpu = host_cpu
        @clock = clock
        @df_hung = false
      end

      # Cumulative busy and total CPU time. One reading means nothing alone;
      # Reporter compares two.
      def cpu
        cgroup_cpu || (host_cpu if @host_cpu)
      end

      def memory
        meminfo = self.meminfo
        cgroup_memory(meminfo["MemTotal"]) || host_memory(meminfo)
      end

      # nil without swap, which is most containers.
      def swap
        meminfo = self.meminfo
        usage = (cgroup_swap(meminfo) if cgroup_memory(meminfo["MemTotal"])) || host_swap(meminfo)
        usage if usage&.total.to_i.positive?
      end

      def disks
        return [] if @df_hung

        df(@disk_paths)
      end

      private

      # Under a quota (cpu.max, cfs_quota_us) or a cpuset smaller than the
      # host, the cgroup's own usage over its share is what matters. Usage is
      # microseconds, so total is wall-clock microseconds times cores.
      def cgroup_cpu
        if v2?
          stat = v2_file("cpu.stat")
          usage = stat_value(stat, "usage_usec")
          cores = v2_cpu_limit
        else
          stat = v1_file("cpu", "cpu.stat")
          usage_ns = read_int(v1_file("cpuacct", "cpuacct.usage"))
          usage = usage_ns / 1000 if usage_ns
          cores = v1_cpu_limit
        end
        return unless usage && cores&.positive? && cores < host_cores

        Cpu.new(busy: usage, total: (@clock.call * cores).to_i, cores: cores,
          periods: stat_value(stat, "nr_periods"), throttled: stat_value(stat, "nr_throttled"))
      end

      def v2_cpu_limit
        quota, period = read(v2_file("cpu.max"))&.split
        return quota.to_f / period.to_f if quota && quota != "max" && period.to_f.positive?

        cpuset_cores(read(v2_file("cpuset.cpus.effective")))
      end

      def v1_cpu_limit
        quota = read_signed_int(v1_file("cpu", "cpu.cfs_quota_us"))
        period = read_int(v1_file("cpu", "cpu.cfs_period_us"))
        return quota.to_f / period if quota&.positive? && period&.positive?

        cpuset_cores(read(v1_file("cpuset", "cpuset.effective_cpus")) || read(v1_file("cpuset", "cpuset.cpus")))
      end

      # "0-3,8" is 5 cores.
      def cpuset_cores(list)
        return if list.nil? || list.empty?

        list.split(",").sum do |range|
          first, last = range.split("-").map(&:to_i)
          last ? last - first + 1 : 1
        end
      end

      # Jiffies from the first line of /proc/stat. guest and guest_nice are
      # already counted in user and nice, so they're left out. iowait is
      # idle (the CPU was free to run something else); steal is busy (the
      # hypervisor gave it to someone else).
      def host_cpu
        line = read("proc/stat")&.lines&.first
        return unless line&.start_with?("cpu ")

        fields = line.split.drop(1).first(8).map(&:to_i)
        idle = fields[3].to_i + fields[4].to_i
        total = fields.sum
        Cpu.new(busy: total - idle, total: total, cores: host_cores)
      end

      def host_cores
        @host_cores ||= begin
          count = read("proc/stat")&.lines&.count { |line| line.match?(/\Acpu\d/) }
          count&.positive? ? count : Etc.nprocessors
        end
      end

      # Usage minus inactive file cache: the working set Kubernetes and
      # docker stats show. Cache the kernel can drop isn't what gets a
      # container OOM-killed, and counting it reads near 100% on any
      # container that writes logs or files. A limit at or above the host's
      # memory isn't a limit.
      def cgroup_memory(host_total)
        if v2?
          limit = read_int(v2_file("memory.max"))
          current = read_int(v2_file("memory.current"))
          inactive = stat_value(v2_file("memory.stat"), "inactive_file")
        else
          limit = read_int(v1_file("memory", "memory.limit_in_bytes"))
          current = read_int(v1_file("memory", "memory.usage_in_bytes"))
          inactive = stat_value(v1_file("memory", "memory.stat"), "total_inactive_file")
        end
        return unless limit&.positive? && current && limit < UNLIMITED
        return if host_total && limit >= host_total

        Usage.new(used: [current - inactive.to_i, 0].max, total: limit)
      end

      # MemAvailable counts reclaimable cache as free. MemTotal - MemFree
      # calls a healthy box with a warm page cache full.
      def host_memory(meminfo)
        total = meminfo["MemTotal"]
        return unless total&.positive?

        available = meminfo["MemAvailable"] || (meminfo["MemFree"].to_i + meminfo["Buffers"].to_i + meminfo["Cached"].to_i)
        Usage.new(used: [total - available, 0].max, total: total)
      end

      def cgroup_swap(meminfo)
        host_total = meminfo["SwapTotal"]
        if v2?
          used = read_int(v2_file("memory.swap.current"))
          limit = read_int(v2_file("memory.swap.max"))
        else
          memsw = read_int(v1_file("memory", "memory.memsw.usage_in_bytes"))
          usage = read_int(v1_file("memory", "memory.usage_in_bytes"))
          used = [memsw - usage, 0].max if memsw && usage
          memsw_limit = read_int(v1_file("memory", "memory.memsw.limit_in_bytes"))
          memory_limit = read_int(v1_file("memory", "memory.limit_in_bytes"))
          limit = memsw_limit - memory_limit if memsw_limit && memory_limit && memsw_limit < UNLIMITED
        end
        return unless used

        Usage.new(used: used, total: [limit, host_total].compact.select(&:positive?).min)
      end

      def host_swap(meminfo)
        total = meminfo["SwapTotal"]
        Usage.new(used: [total - meminfo["SwapFree"].to_i, 0].max, total: total) if total
      end

      # /proc/meminfo in bytes ("MemTotal:  16384 kB").
      def meminfo
        (read("proc/meminfo") || "").each_line.with_object({}) do |line, values|
          name, value = line.split(":", 2)
          values[name] = value.to_i * 1024 if value
        end
      end

      def v2?
        return @v2 if defined?(@v2)

        @v2 = File.exist?(File.join(@root, "sys/fs/cgroup/cgroup.controllers"))
      end

      # The top of the cgroup mount: inside a container that's the
      # container's own group (a cgroup namespace on v2, docker's bind mount
      # on v1), and on a plain host it's the whole machine. Not this
      # process's own group: two systemd units on one host would then report
      # different things under the same host name.
      def v2_file(name)
        "sys/fs/cgroup/#{name}"
      end

      def v1_file(controller, name)
        mounts = [controller]
        mounts += ["cpu,cpuacct", "cpuacct,cpu"] if %w[cpu cpuacct].include?(controller)
        mounts.map { |mount| "sys/fs/cgroup/#{mount}/#{name}" }.find { |path| File.exist?(File.join(@root, path)) }
      end

      def stat_value(path, name)
        read(path)&.[](/^#{name} (\d+)/, 1)&.to_i
      end

      # Used against used + available, the way df's Capacity is: blocks
      # reserved for root are neither, so used / size never reaches 100% on a
      # disk that's full for the app.
      def df(paths)
        paths = paths.map(&:to_s).reject(&:empty?).uniq
        return [] if paths.empty?

        output = run(["df", "-Pk", *paths])
        return [] unless output

        output.lines.drop(1).filter_map do |line|
          fields = line.split
          next if fields.size < 6

          used = fields[2].to_i * 1024
          available = fields[3].to_i * 1024
          Disk.new(mount: fields[5..].join(" "), used: used, total: used + available) if (used + available).positive?
        end.uniq(&:mount)
      end

      # df hangs as long as a dead network mount does, even through SIGKILL,
      # so after a timeout it's left to finish on its own and never run again.
      def run(command)
        reader, writer = IO.pipe
        pid = Process.spawn(*command, out: writer, err: File::NULL, in: File::NULL)
        writer.close
        output = +""
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DF_TIMEOUT
        loop do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          unless remaining.positive? && reader.wait_readable(remaining)
            @df_hung = true
            begin
              Process.kill("KILL", pid)
            rescue SystemCallError
              nil
            end
            Process.detach(pid)
            return
          end
          chunk = reader.read_nonblock(4096, exception: false)
          break if chunk.nil?

          output << chunk if chunk.is_a?(String)
        end
        Process.wait(pid)
        output if $?.success? || !output.empty?
      rescue SystemCallError, IOError
        nil
      ensure
        reader&.close
        writer&.close unless writer&.closed?
      end

      def read(path)
        return unless path

        File.read(File.join(@root, path)).strip
      rescue SystemCallError, IOError
        nil
      end

      def read_int(path)
        value = read(path)
        Integer(value, 10) if value&.match?(/\A\d+\z/)
      end

      # cfs_quota_us is -1 without a quota.
      def read_signed_int(path)
        value = read(path)
        Integer(value, 10) if value&.match?(/\A-?\d+\z/)
      end
    end
  end
end
