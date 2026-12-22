# frozen_string_literal: true

require "json"

module Flare
  module SystemMetrics
    # flare-cli agent, on this machine and reporting to the same place,
    # rewrites a file each minute it delivers: the host name it reports and
    # the disks it covers. While that file is fresh, the app leaves host
    # metrics to the agent, so the box shows once, under the agent's name,
    # and sends only disks the agent doesn't cover, under that same name.
    #
    # Only the agent and root can write in /run/flare-agent. An app in a
    # container has its own /run, so it keeps reporting the container. An
    # agent that stops delivering, or stops, goes stale within FRESH seconds
    # and the app picks the host back up.
    class AgentHandoff
      DIR = "/run/flare-agent"
      FRESH = 150 # two of the agent's minutes, and some slack
      MAX_BYTES = 64 * 1024

      Agent = Struct.new(:hostname, :disks)

      def initialize(name, dir: DIR)
        @path = File.join(dir, "flare-system-metrics-#{name}.json")
      end

      # The agent reporting this host, or nil when the app should.
      def agent(now: Time.now)
        stat = File.stat(@path)
        return unless stat.file? && (now - stat.mtime).abs <= FRESH

        data = JSON.parse(File.read(@path, MAX_BYTES))
        hostname = data["hostname"] if data.is_a?(Hash)
        return unless hostname.is_a?(String) && !hostname.empty?

        Agent.new(hostname, Array(data["disks"]).grep(String))
      rescue SystemCallError, IOError, JSON::ParserError
        nil
      end
    end
  end
end
