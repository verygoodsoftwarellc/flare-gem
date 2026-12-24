# frozen_string_literal: true

require "etc"

module Flare
  module SystemMetrics
    # Reads what the machine this process runs on is using, from procfs and
    # cgroup files under `root` (tests point it at a fixture tree). Under a
    # CPU or memory limit (a container) the numbers are against that limit,
    # since that's what the process gets throttled or OOM-killed at. A
    # container without one reports its own use of the host's cores and
    # memory, as docker stats does, not the whole host's: six apps on one box
    # would otherwise each show, and alert on, the same box. On a plain host
    # they're the whole host's. Anything it can't read is left out, never
    # raised.
    class Reader
      Cpu = Struct.new(:busy, :total, :cores, :periods, :throttled, keyword_init: true)
      Usage = Struct.new(:used, :total, keyword_init: true)
      Disk = Struct.new(:mount, :used, :total, keyword_init: true)

      # cgroup v1 says "no limit" with the largest page-aligned int64.
      UNLIMITED = 2**62
      DF_TIMEOUT = 2

      # host_cpu: false where /proc/stat is a host shared with strangers
      # (Heroku), so only a cgroup quota gives a CPU number worth sending.
      def initialize(root: "/", disk_paths: ["/"], host_cpu: true, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) })
        @root = root
        @disk_paths = disk_paths
        @host_cpu = host_cpu
        @clock = clock
        @v2 = File.exist?(File.join(root, "sys/fs/cgroup/cgroup.controllers"))
        # Every group but the root has cgroup.type, so it's there when the
        # mount is a container's own group and missing on a plain host. A
        # systemd unit can get its own group mounted too
        # (ProtectControlGroups=private), so a container runtime has to say so.
        @container = @v2 && File.exist?(File.join(root, "sys/fs/cgroup/cgroup.type")) && container_runtime?
        @df_hung = false
      end

      # Cumulative busy and total CPU time. One reading means nothing alone;
      # Reporter compares two.
      def cpu
        cgroup_cpu || (host_cpu if @host_cpu)
      end

      # [memory, swap] from one read of each file. Swap is nil without any,
      # which is most containers.
      def memory_and_swap
        meminfo = self.meminfo
        if (memory = cgroup_memory(meminfo["MemTotal"]))
          swap = cgroup_swap(meminfo["SwapTotal"])
        else
          memory = host_memory(meminfo)
          swap = host_swap(meminfo)
        end
        [memory, swap]
      end

      def disks
        @df_hung ? [] : without_full_images(df(@disk_paths))
      end

      private

      # Docker, Podman, systemd-nspawn and Kubernetes each leave a mark;
      # systemd units don't.
      def container_runtime?
        %w[.dockerenv run/.containerenv run/systemd/container].any? { |path| File.exist?(File.join(@root, path)) } ||
          ENV.key?("KUBERNETES_SERVICE_HOST") || ENV.key?("container")
      end

      # Under a quota (cpu.max, cfs_quota_us) or a cpuset smaller than the
      # host, the cgroup's own usage over its share is what matters. Usage is
      # microseconds, so total is wall-clock microseconds times cores.
      def cgroup_cpu
        if @v2
          stat = stat_values(v2_file("cpu.stat"))
          usage = stat["usage_usec"]
          cores = v2_cpu_limit
        else
          stat = stat_values(v1_file("cpu", "cpu.stat"))
          usage_ns = read_int(v1_file("cpuacct", "cpuacct.usage"))
          usage = usage_ns / 1000 if usage_ns
          cores = v1_cpu_limit
        end
        unless cores&.positive? && cores < host_cores
          return unless @container && @host_cpu

          cores = host_cores
        end
        return unless usage

        Cpu.new(busy: usage, total: (@clock.call * cores).to_i, cores: cores,
          periods: stat["nr_periods"], throttled: stat["nr_throttled"])
      end

      # The tighter of the quota and the cpuset: a 4-core quota on a 2-core
      # cpuset only ever gets 2.
      def v2_cpu_limit
        quota, period = read(v2_file("cpu.max"))&.split
        quota_cores = quota.to_f / period.to_f if quota && quota != "max" && period.to_f.positive?
        [quota_cores, cpuset_cores(read(v2_file("cpuset.cpus.effective")))].compact.min
      end

      # cfs_quota_us is -1 without a quota.
      def v1_cpu_limit
        quota = read_int(v1_file("cpu", "cpu.cfs_quota_us"))
        period = read_int(v1_file("cpu", "cpu.cfs_period_us"))
        quota_cores = quota.to_f / period if quota&.positive? && period&.positive?
        cpuset = cpuset_cores(read(v1_file("cpuset", "cpuset.effective_cpus")) || read(v1_file("cpuset", "cpuset.cpus")))
        [quota_cores, cpuset].compact.min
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
        line = first_line("proc/stat")
        return unless line&.start_with?("cpu ")

        fields = line.split.drop(1).first(8).map(&:to_i)
        Cpu.new(busy: fields.sum - fields[3].to_i - fields[4].to_i, total: fields.sum, cores: host_cores)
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
      # memory isn't a limit; without one a container's use is against the
      # host's memory, and a plain host reads none of this.
      def cgroup_memory(host_total)
        limit_file, current_file, stat_file, inactive_key = if @v2
          [v2_file("memory.max"), v2_file("memory.current"), v2_file("memory.stat"), "inactive_file"]
        else
          [v1_file("memory", "memory.limit_in_bytes"), v1_file("memory", "memory.usage_in_bytes"), v1_file("memory", "memory.stat"), "total_inactive_file"]
        end
        limit = read_int(limit_file)
        limit = nil unless limit&.positive? && limit < UNLIMITED && !(host_total && limit >= host_total)
        total = limit || (host_total if @container)
        return unless total

        current = read_int(current_file)
        Usage.new(used: current - stat_values(stat_file).fetch(inactive_key, 0), total: total) if current
      end

      # MemAvailable counts reclaimable cache as free. MemTotal - MemFree
      # calls a healthy box with a warm page cache full.
      def host_memory(meminfo)
        total = meminfo["MemTotal"]
        return unless total&.positive?

        available = meminfo["MemAvailable"] || (meminfo["MemFree"].to_i + meminfo["Buffers"].to_i + meminfo["Cached"].to_i)
        Usage.new(used: total - available, total: total)
      end

      def cgroup_swap(host_total)
        if @v2
          used = read_int(v2_file("memory.swap.current"))
          limit = read_int(v2_file("memory.swap.max"))
          return if limit&.zero?
        else
          memsw = read_int(v1_file("memory", "memory.memsw.usage_in_bytes"))
          usage = read_int(v1_file("memory", "memory.usage_in_bytes"))
          used = memsw - usage if memsw && usage
          memsw_limit = read_int(v1_file("memory", "memory.memsw.limit_in_bytes"))
          memory_limit = read_int(v1_file("memory", "memory.limit_in_bytes"))
          limit = memsw_limit - memory_limit if memsw_limit && memory_limit && memsw_limit < UNLIMITED
        end
        total = [limit, host_total].compact.select(&:positive?).min
        Usage.new(used: used, total: total) if used && total
      end

      def host_swap(meminfo)
        total = meminfo["SwapTotal"]
        Usage.new(used: total - meminfo["SwapFree"].to_i, total: total) if total&.positive?
      end

      # /proc/meminfo in bytes ("MemTotal:  16384 kB").
      def meminfo
        stat_values("proc/meminfo", separator: ":").transform_values { |kb| kb * 1024 }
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

      # "name value" lines (cpu.stat, memory.stat) as { name => Integer }.
      def stat_values(path, separator: " ")
        (read(path) || "").each_line.with_object({}) do |line, values|
          name, value = line.split(separator, 2)
          values[name] = value.to_i if value
        end
      end

      # Used against used + available, the way df's Capacity is: blocks
      # reserved for root are neither, so used / size never reaches 100% on a
      # disk that's full for the app.
      def df(paths)
        paths = paths.map(&:to_s).reject(&:empty?).uniq
        return [] if paths.empty?

        (run(["df", "-Pk", *paths]) || "").lines.drop(1).filter_map do |line|
          fields = line.split
          next if fields.size < 6

          used = fields[2].to_i * 1024
          available = fields[3].to_i * 1024
          Disk.new(mount: fields[5..].join(" "), used: used, total: used + available) if (used + available).positive?
        end.uniq(&:mount)
      end

      # Leaves out read-only filesystems with nothing free, like the system
      # image Heroku mounts at /: built full, so always 100% used. One with
      # space left is a disk the kernel stopped writing to after an error. Goes
      # by the filesystem's options (the last field), not the mount's: a docker
      # run --read-only root is still the host's disk, which fills up.
      def without_full_images(disks)
        read_only = (read("proc/self/mountinfo") || "").lines.to_h do |line|
          fields = line.split
          [fields[4], fields.last.split(",").include?("ro")]
        end
        disks.reject { |disk| disk.used == disk.total && read_only[disk.mount] }
      end

      # df hangs as long as a dead network mount does, even through SIGKILL,
      # so after a timeout it's left to finish on its own and never run
      # again. Its output for a few paths fits the pipe, so it never blocks
      # writing while we wait.
      def run(command)
        reader, writer = IO.pipe
        pid = Process.spawn(*command, out: writer, err: File::NULL, in: File::NULL)
        writer.close
        unless Process.detach(pid).join(DF_TIMEOUT)
          @df_hung = true
          Process.kill("KILL", pid)
          return
        end
        reader.read
      rescue SystemCallError, IOError
        nil
      ensure
        reader&.close
        writer&.close unless writer.nil? || writer.closed?
      end

      def read(path)
        return unless path

        File.binread(File.join(@root, path)).strip
      rescue SystemCallError, IOError
        nil
      end

      def first_line(path)
        File.open(File.join(@root, path), &:gets)
      rescue SystemCallError, IOError
        nil
      end

      # nil for a missing file, "max" or anything else that isn't a number.
      def read_int(path)
        value = read(path)
        Integer(value, 10, exception: false) if value
      end
    end
  end
end
