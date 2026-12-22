# frozen_string_literal: true

require_relative "test_helper"
require "flare/system_metrics/agent_handoff"

class SystemMetricsAgentHandoffTest < Minitest::Test
  NOW = Time.utc(2026, 12, 21, 12, 0, 0)

  def setup
    @dir = Dir.mktmpdir("flare-agent")
    @path = File.join(@dir, "flare-system-metrics-a.json")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_a_fresh_file_names_the_agent_and_what_it_sent
    write('{"hostname":"db-1","targets":["cpu","memory","disk:/"]}', at: NOW - 70)

    agent = handoff.agent(now: NOW)

    assert_equal "db-1", agent.hostname
    assert_equal ["cpu", "memory", "disk:/"], agent.targets
  end

  def test_a_stale_file_means_the_app_reports
    write('{"hostname":"db-1","targets":[]}', at: NOW - 151)

    assert_nil handoff.agent(now: NOW)
  end

  def test_no_file_means_the_app_reports
    assert_nil handoff.agent(now: NOW)
  end

  def test_a_file_it_cannot_read_means_the_app_reports
    write("not json", at: NOW)
    assert_nil handoff.agent(now: NOW)

    write('{"targets":["cpu"]}', at: NOW)
    assert_nil handoff.agent(now: NOW)

    write('["db-1"]', at: NOW)
    assert_nil handoff.agent(now: NOW)
  end

  def test_a_directory_at_the_path_means_the_app_reports
    Dir.mkdir(@path)

    assert_nil handoff.agent(now: Time.now)
  end

  private

  def handoff
    Flare::SystemMetrics::AgentHandoff.new("a", dir: @dir)
  end

  def write(content, at:)
    File.write(@path, content)
    File.utime(at, at, @path)
  end
end
