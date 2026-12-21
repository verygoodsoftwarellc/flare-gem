# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "flare/system_metrics/host_lock"

class SystemMetricsHostLockTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("flare-host-lock")
    @agent_dir = Dir.mktmpdir("flare-agent")
  end

  def teardown
    FileUtils.rm_rf(@dir)
    FileUtils.rm_rf(@agent_dir)
  end

  def test_one_holder_per_name
    first = lock("a")
    second = lock("a")

    assert first.held?
    refute second.held?
    assert lock("b").held?
  end

  def test_released_lock_is_taken_by_the_next_asker
    first = lock("a")
    second = lock("a")
    assert first.held?

    first.release

    assert second.held?
  end

  def test_forked_child_does_not_hold_its_parents_lock
    parent = lock("a")
    assert parent.held?

    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(parent.held? ? "held" : "not held")
      writer.close
      exit!(0)
    end
    writer.close
    result = reader.read
    Process.wait(pid)

    assert_equal "not held", result
    assert parent.held?, "the child closing its copy must not unlock the parent"
    refute lock("a").held?
  end

  def test_deleted_lock_file_is_locked_again
    first = lock("a")
    assert first.held?
    File.delete(Dir[File.join(@dir, "*.lock")].first)

    assert first.held?
    refute lock("a").held?, "the holder relocks the new file, so nobody else takes it"
  end

  def test_no_writable_tmp_dir_never_raises_and_reports
    Dir.stub(:tmpdir, -> { raise ArgumentError, "could not find a temporary directory" }) do
      assert Flare::SystemMetrics::HostLock.new("a").held?
    end
  end

  def test_a_fifo_at_the_path_does_not_hang
    File.mkfifo(File.join(@dir, "flare-system-metrics-a.lock"))

    assert lock("a").held?
  end

  def test_the_lock_file_is_owner_only
    lock("a").held?

    assert_equal 0o600, File.stat(File.join(@dir, "flare-system-metrics-a.lock")).mode & 0o777
  end

  def test_lock_that_cannot_be_made_lets_the_process_report
    assert Flare::SystemMetrics::HostLock.new("a", dir: File.join(@dir, "missing")).held?
  end

  def test_steps_back_while_the_agent_holds_its_lock_and_picks_up_after
    reporter = lock("a")
    agent = File.open(File.join(@agent_dir, "flare-system-metrics-a.lock"), File::RDONLY | File::CREAT)
    agent.flock(File::LOCK_EX)

    refute reporter.held?
    refute lock("a").held?, "the app's other processes still wait on the app's own lock"
    assert lock("b").held?, "an agent reporting somewhere else changes nothing"

    agent.close

    assert reporter.held?
  end

  def test_an_agent_lock_file_nobody_holds_changes_nothing
    File.write(File.join(@agent_dir, "flare-system-metrics-a.lock"), "")

    assert lock("a").held?
  end

  private

  def lock(name)
    Flare::SystemMetrics::HostLock.new(name, dir: @dir, agent_dir: @agent_dir)
  end
end
