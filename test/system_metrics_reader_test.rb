# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "flare/system_metrics/reader"

class SystemMetricsReaderTest < Minitest::Test
  GIB = 1024**3

  def setup
    @root = Dir.mktmpdir("flare-system-metrics")
    @now = 0
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def test_host_cpu_leaves_guest_out_and_counts_iowait_as_idle
    write "proc/stat", <<~STAT
      cpu  100 10 50 800 40 0 0 5 30 0
      cpu0 50 5 25 400 20 0 0 2 15 0
      cpu1 50 5 25 400 20 0 0 3 15 0
    STAT

    cpu = reader.cpu

    assert_equal 1005, cpu.total
    assert_equal 165, cpu.busy
    assert_equal 2, cpu.cores
  end

  def test_no_host_cpu_where_the_host_is_shared
    host_cpus 2

    assert_nil Flare::SystemMetrics::Reader.new(root: @root, disk_paths: [], host_cpu: false).cpu
  end

  def test_host_memory_uses_mem_available
    meminfo total: 16 * GIB, free: 1 * GIB, available: 12 * GIB

    memory = reader.memory_and_swap.first

    assert_equal 16 * GIB, memory.total
    assert_equal 4 * GIB, memory.used
  end

  def test_host_memory_without_mem_available_counts_cache_as_free
    write "proc/meminfo", "MemTotal: #{16 * 1024 * 1024} kB\nMemFree: #{1024 * 1024} kB\nBuffers: #{1024 * 1024} kB\nCached: #{2 * 1024 * 1024} kB\n"

    assert_equal 12 * GIB, reader.memory_and_swap.first.used
  end

  def test_cgroup_v2_memory_against_the_limit_without_inactive_file
    meminfo total: 64 * GIB, available: 60 * GIB
    cgroup_v2
    write "sys/fs/cgroup/memory.max", (2 * GIB).to_s
    write "sys/fs/cgroup/memory.current", (1.5 * GIB).to_i.to_s
    write "sys/fs/cgroup/memory.stat", "anon 100\ninactive_file #{(0.5 * GIB).to_i}\nactive_file 10\n"

    memory = reader.memory_and_swap.first

    assert_equal 2 * GIB, memory.total
    assert_equal 1 * GIB, memory.used
  end

  def test_cgroup_v2_memory_max_on_a_plain_host_is_the_host
    meminfo total: 64 * GIB, available: 60 * GIB
    cgroup_v2

    memory = reader.memory_and_swap.first

    assert_equal 64 * GIB, memory.total
    assert_equal 4 * GIB, memory.used
  end

  def test_a_container_without_a_memory_limit_is_its_own_use_of_the_host
    meminfo total: 8 * GIB, available: 2 * GIB, swap_total: 2 * GIB, swap_free: GIB
    container_v2
    write "sys/fs/cgroup/memory.max", "max"
    write "sys/fs/cgroup/memory.current", (GIB / 2).to_s
    write "sys/fs/cgroup/memory.stat", "inactive_file #{GIB / 4}\n"
    write "sys/fs/cgroup/memory.swap.current", (GIB / 8).to_s
    write "sys/fs/cgroup/memory.swap.max", "max"

    memory, swap = reader.memory_and_swap

    assert_equal 8 * GIB, memory.total
    assert_equal GIB / 4, memory.used
    assert_equal 2 * GIB, swap.total
    assert_equal GIB / 8, swap.used
  end

  def test_cgroup_v1_memory_unlimited_means_host_memory
    meminfo total: 64 * GIB, available: 60 * GIB
    write "sys/fs/cgroup/memory/memory.limit_in_bytes", "9223372036854771712"
    write "sys/fs/cgroup/memory/memory.usage_in_bytes", GIB.to_s

    assert_equal 64 * GIB, reader.memory_and_swap.first.total
  end

  def test_cgroup_v1_memory_limit_like_heroku
    meminfo total: 64 * GIB, available: 60 * GIB
    write "sys/fs/cgroup/memory/memory.limit_in_bytes", (512 * 1024 * 1024).to_s
    write "sys/fs/cgroup/memory/memory.usage_in_bytes", (400 * 1024 * 1024).to_s
    write "sys/fs/cgroup/memory/memory.stat", "cache 1\ntotal_inactive_file #{100 * 1024 * 1024}\n"

    memory = reader.memory_and_swap.first

    assert_equal 512 * 1024 * 1024, memory.total
    assert_equal 300 * 1024 * 1024, memory.used
  end

  def test_a_systemd_unit_with_its_own_group_mounted_is_still_the_host
    meminfo total: 8 * GIB, available: 2 * GIB
    cgroup_v2
    write "sys/fs/cgroup/cgroup.type", "domain"
    write "sys/fs/cgroup/memory.max", "max"
    write "sys/fs/cgroup/memory.current", GIB.to_s
    saved = %w[KUBERNETES_SERVICE_HOST container].to_h { |name| [name, ENV.delete(name)] }

    assert_equal 6 * GIB, reader.memory_and_swap.first.used
  ensure
    saved&.each { |name, value| ENV[name] = value if value }
  end

  def test_a_container_that_cannot_swap_sends_no_swap
    meminfo total: 8 * GIB, available: 2 * GIB, swap_total: 2 * GIB, swap_free: GIB
    container_v2
    write "sys/fs/cgroup/memory.max", "max"
    write "sys/fs/cgroup/memory.current", GIB.to_s
    write "sys/fs/cgroup/memory.swap.current", "0"
    write "sys/fs/cgroup/memory.swap.max", "0"

    assert_nil reader.memory_and_swap.last
  end

  def test_cgroup_limit_above_host_memory_is_no_limit
    meminfo total: 8 * GIB, available: 4 * GIB
    container_v2
    write "sys/fs/cgroup/memory.max", (16 * GIB).to_s
    write "sys/fs/cgroup/memory.current", GIB.to_s

    memory = reader.memory_and_swap.first

    assert_equal 8 * GIB, memory.total
    assert_equal GIB, memory.used
  end

  def test_cgroup_v2_cpu_quota
    host_cpus 8
    cgroup_v2
    write "sys/fs/cgroup/cpu.max", "150000 100000"
    write "sys/fs/cgroup/cpu.stat", "usage_usec 3000000\nuser_usec 2000000\nnr_periods 50\nnr_throttled 5\n"
    @now = 10_000_000

    cpu = reader.cpu

    assert_equal 50, cpu.periods
    assert_equal 5, cpu.throttled
    assert_in_delta 1.5, cpu.cores
    assert_equal 3_000_000, cpu.busy
    assert_equal 15_000_000, cpu.total
  end

  def test_cgroup_v2_cpu_without_quota_uses_a_smaller_cpuset
    host_cpus 8
    cgroup_v2
    write "sys/fs/cgroup/cpu.max", "max 100000"
    write "sys/fs/cgroup/cpuset.cpus.effective", "0-1,4"
    write "sys/fs/cgroup/cpu.stat", "usage_usec 10\n"

    assert_equal 3, reader.cpu.cores
  end

  def test_cgroup_v2_a_cpuset_tighter_than_the_quota_wins
    host_cpus 8
    cgroup_v2
    write "sys/fs/cgroup/cpu.max", "400000 100000"
    write "sys/fs/cgroup/cpuset.cpus.effective", "0-1"
    write "sys/fs/cgroup/cpu.stat", "usage_usec 10\n"

    assert_equal 2, reader.cpu.cores
  end

  def test_cgroup_v2_cpu_on_a_plain_host_is_the_host
    host_cpus 4
    cgroup_v2
    write "sys/fs/cgroup/cpu.stat", "usage_usec 10\n"

    cpu = reader.cpu

    assert_equal 4, cpu.cores
    refute_equal 10, cpu.busy
  end

  def test_a_container_without_a_cpu_limit_is_its_own_use_of_the_host_cores
    @now = 1_000_000
    host_cpus 4
    container_v2
    write "sys/fs/cgroup/cpu.max", "max 100000"
    write "sys/fs/cgroup/cpuset.cpus.effective", "0-3"
    write "sys/fs/cgroup/cpu.stat", "usage_usec 10\nnr_periods 0\nnr_throttled 0\n"

    cpu = reader.cpu

    assert_equal 4, cpu.cores
    assert_equal 10, cpu.busy
    assert_equal @now * 4, cpu.total
  end

  def test_a_container_on_a_shared_host_sends_no_cpu_without_a_quota
    host_cpus 4
    container_v2
    write "sys/fs/cgroup/cpu.max", "max 100000"
    write "sys/fs/cgroup/cpu.stat", "usage_usec 10\n"

    assert_nil Flare::SystemMetrics::Reader.new(root: @root, disk_paths: [], host_cpu: false, clock: -> { @now }).cpu
  end

  def test_cgroup_v1_cpu_quota
    host_cpus 8
    write "sys/fs/cgroup/cpu,cpuacct/cpu.cfs_quota_us", "200000"
    write "sys/fs/cgroup/cpu,cpuacct/cpu.cfs_period_us", "100000"
    write "sys/fs/cgroup/cpu,cpuacct/cpuacct.usage", "5000000000"
    @now = 1_000_000

    cpu = reader.cpu

    assert_in_delta 2.0, cpu.cores
    assert_equal 5_000_000, cpu.busy
  end

  def test_cgroup_v1_cpu_quota_of_minus_one_is_no_limit
    host_cpus 2
    write "sys/fs/cgroup/cpu,cpuacct/cpu.cfs_quota_us", "-1"
    write "sys/fs/cgroup/cpu,cpuacct/cpu.cfs_period_us", "100000"
    write "sys/fs/cgroup/cpu,cpuacct/cpuacct.usage", "5000000000"

    assert_equal 2, reader.cpu.cores
  end

  def test_host_swap
    write "proc/meminfo", "MemTotal: 1024 kB\nMemAvailable: 512 kB\nSwapTotal: 2048 kB\nSwapFree: 1024 kB\n"

    swap = reader.memory_and_swap.last

    assert_equal 2048 * 1024, swap.total
    assert_equal 1024 * 1024, swap.used
  end

  def test_no_swap_is_nil
    write "proc/meminfo", "MemTotal: 1024 kB\nMemAvailable: 512 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n"

    assert_nil reader.memory_and_swap.last
  end

  def test_cgroup_v2_swap_under_a_memory_limit
    meminfo total: 64 * GIB, available: 60 * GIB, swap_total: 8 * GIB, swap_free: 2 * GIB
    cgroup_v2
    write "sys/fs/cgroup/memory.max", GIB.to_s
    write "sys/fs/cgroup/memory.current", "1"
    write "sys/fs/cgroup/memory.swap.current", (256 * 1024 * 1024).to_s
    write "sys/fs/cgroup/memory.swap.max", GIB.to_s

    swap = reader.memory_and_swap.last

    assert_equal 256 * 1024 * 1024, swap.used
    assert_equal GIB, swap.total
  end

  def test_nothing_readable_is_nil_not_an_error
    assert_nil reader.cpu
    assert_nil reader.memory_and_swap.first
    assert_nil reader.memory_and_swap.last
  end

  def test_disks_use_used_plus_available
    disks = Flare::SystemMetrics::Reader.new(root: @root, disk_paths: [Dir.tmpdir]).disks

    assert_equal 1, disks.size
    disk = disks.first
    assert disk.total.positive?
    assert_operator disk.used, :<=, disk.total
  end

  def test_disks_missing_path_is_left_out
    assert_equal [], Flare::SystemMetrics::Reader.new(root: @root, disk_paths: ["/definitely/not/here"]).disks
  end

  def test_disks_leave_out_a_full_read_only_filesystem
    mountinfo "ro,nosuid - ext4 /dev/loop10 ro"

    assert_empty root_disks(available: 0)
  end

  def test_disks_keep_a_read_only_filesystem_with_space_left
    mountinfo "ro - ext4 /dev/sda1 ro,errors=remount-ro"

    assert_equal ["/"], root_disks(available: 1).map(&:mount)
  end

  def test_disks_keep_a_read_only_mount_of_a_full_writable_filesystem
    mountinfo "ro,relatime - overlay overlay rw,lowerdir=/var/lib/docker"

    assert_equal ["/"], root_disks(available: 0).map(&:mount)
  end

  def test_disks_go_by_the_last_filesystem_mounted_there
    mountinfo "ro - ext4 /dev/loop10 ro", "rw - ext4 /dev/sda1 rw"

    assert_equal ["/"], root_disks(available: 0).map(&:mount)
  end

  def test_disks_with_a_mount_whose_name_is_not_valid_text
    mountinfo "ro - ext4 /dev/loop10 ro", at: "/caf\xE9"

    assert_equal ["/"], root_disks(available: 0).map(&:mount)
  end

  private

  def root_disks(available:)
    reader = Flare::SystemMetrics::Reader.new(root: @root, disk_paths: ["/"])
    df = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/loop10 697792 676560 #{available} 100% /\n"
    reader.stub(:run, df) { reader.disks }
  end

  def mountinfo(*mounts, at: "/")
    write "proc/self/mountinfo", mounts.map { |mount| "2559 616 7:10 / #{at} #{mount}\n" }.join
  end

  def reader
    Flare::SystemMetrics::Reader.new(root: @root, disk_paths: [], clock: -> { @now })
  end

  def write(path, content)
    full = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  def cgroup_v2
    write "sys/fs/cgroup/cgroup.controllers", "cpu memory"
  end

  # A container's own group, which unlike the root has cgroup.type.
  def container_v2
    cgroup_v2
    write "sys/fs/cgroup/cgroup.type", "domain"
    write ".dockerenv", ""
  end

  def host_cpus(count)
    lines = ["cpu  100 0 100 800 0 0 0 0 0 0"]
    count.times { |i| lines << "cpu#{i} 10 0 10 80 0 0 0 0 0 0" }
    write "proc/stat", lines.join("\n") + "\n"
  end

  def meminfo(total:, available:, free: nil, swap_total: 0, swap_free: 0)
    kb = ->(bytes) { bytes / 1024 }
    lines = ["MemTotal: #{kb.(total)} kB", "MemFree: #{kb.(free || available)} kB", "MemAvailable: #{kb.(available)} kB",
             "SwapTotal: #{kb.(swap_total)} kB", "SwapFree: #{kb.(swap_free)} kB"]
    write "proc/meminfo", lines.join("\n") + "\n"
  end
end
