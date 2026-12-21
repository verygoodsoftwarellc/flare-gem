# frozen_string_literal: true

require "tmpdir"

module Flare
  module SystemMetrics
    # One process per host reports its system metrics: whichever holds an
    # flock on a file in the tmp dir. The kernel drops the lock when that
    # process exits, however it exits, and the next process to ask takes over.
    #
    # The file name includes a digest of the API key, so two apps (or two
    # environments) sharing a host each report to their own environment.
    # Containers have their own tmp dir, so each reports itself.
    class HostLock
      def initialize(name, dir: Dir.tmpdir)
        @path = File.join(dir, "flare-system-metrics-#{name}.lock")
        @pid = Process.pid
        @file = nil
      end

      # Whether this process reports, taking the lock if it's free. A lock
      # that can't be made (read-only tmp) lets every process report: the
      # server averages samples, so that costs requests, not correctness.
      def held?
        detect_fork
        return true if @file && still_ours?

        file = File.open(@path, File::RDONLY | File::CREAT, 0o644)
        if file.flock(File::LOCK_EX | File::LOCK_NB)
          @file = file
          true
        else
          file.close
          false
        end
      rescue SystemCallError, IOError
        true
      end

      def release
        @file&.close
        @file = nil
      end

      private

      # A tmp cleaner that deletes the file leaves this process locking a
      # file nobody else can find, so a second process would lock a new one
      # and both would report.
      def still_ours?
        return true if File.stat(@path).ino == @file.stat.ino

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
