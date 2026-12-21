# frozen_string_literal: true

require "tmpdir"

module Flare
  module SystemMetrics
    # One process per host reports its system metrics: whichever holds an
    # flock on a file in the tmp dir. The kernel drops the lock when that
    # process exits, however it exits, and the next process to ask takes over.
    #
    # The file name is a digest of where the metrics go (key, project,
    # environment), so two apps sharing a host each report to their own
    # environment. Containers have their own tmp dir, so each reports itself.
    #
    # flare-cli agent, installed on the same machine, holds a file of the same
    # name in its runtime dir. While it does, the app leaves host metrics to
    # it, so the box shows once, under the agent's name. A container has its
    # own /run, so an app in one keeps reporting the container.
    class HostLock
      AGENT_DIR = "/run/flare-agent"

      def initialize(name, dir: nil, agent_dir: AGENT_DIR)
        @name = name
        @dir = dir
        @agent_dir = agent_dir
        @pid = Process.pid
        @file = nil
      end

      # Whether this process reports: it holds the lock and no agent is
      # reporting this host to the same place.
      def held?
        detect_fork
        locked? && !agent_reporting?
      end

      def release
        @file&.close
        @file = nil
      end

      private

      # Takes the lock if it's free. A lock that can't be made (no writable
      # tmp dir, a file someone else owns) lets every process report: the
      # server averages samples, so that costs requests, not correctness.
      #
      # Owner-only and opened non-blocking, so another local user can't hold
      # it to silence us, and a FIFO left at the path can't hang the flush.
      def locked?
        return true if @file && still_ours?

        file = File.open(path, File::RDONLY | File::CREAT | File::NONBLOCK, 0o600)
        return file.close || true unless file.stat.file?

        if file.flock(File::LOCK_EX | File::LOCK_NB)
          @file = file
          true
        else
          file.close
          false
        end
      rescue SystemCallError, IOError, ArgumentError
        true
      end

      # The agent holds its file exclusively, so a shared lock that can't be
      # had means it's running. Only root can make /run/flare-agent, so
      # another local user can't fake one.
      def agent_reporting?
        File.open(File.join(@agent_dir, file_name), File::RDONLY | File::NONBLOCK) do |file|
          file.stat.file? && !file.flock(File::LOCK_SH | File::LOCK_NB)
        end
      rescue SystemCallError, IOError
        false
      end

      def file_name
        "flare-system-metrics-#{@name}.lock"
      end

      # A tmp cleaner that deletes the file leaves this process locking a
      # file nobody else can find, so a second process would lock a new one
      # and both would report.
      # Dir.tmpdir raises without a writable tmp dir, so it's asked here,
      # inside locked?'s rescue, never while the app boots.
      def path
        @path ||= File.join(@dir || Dir.tmpdir, file_name)
      end

      def still_ours?
        return true if File.stat(path).ino == @file.stat.ino

        release
        false
      rescue SystemCallError, IOError
        release
        false
      end

      # A forked child shares its parent's open file, and with it the lock.
      # Closing the child's copy leaves the parent holding it; unlocking
      # would release it for both.
      def detect_fork
        return if @pid == Process.pid

        @pid = Process.pid
        release
      end
    end
  end
end
