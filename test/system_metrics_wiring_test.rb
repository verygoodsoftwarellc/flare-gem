# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

# A real app only does `require "flare"`, so the reporter has to load from
# there, not just from the tests that require it directly.
class SystemMetricsWiringTest < Minitest::Test
  def test_flare_builds_the_reporter_from_a_plain_require
    assert_equal "Flare::SystemMetrics::Reporter", reporter_class
  end

  def test_a_one_off_dyno_gets_no_reporter
    assert_equal "Flare::SystemMetrics::Reporter", reporter_class("DYNO" => "web.1")
    assert_equal "NilClass", reporter_class("DYNO" => "scheduler.1605")
    assert_equal "NilClass", reporter_class("DYNO" => "scheduler.1605", "FLARE_HOSTNAME" => "jobs")
  end

  private

  def reporter_class(env = {})
    script = 'require "flare"; reporter = Flare.send(:system_metrics_reporter); print reporter.class'
    out, err, status = Open3.capture3({ "FLARE_KEY" => "test", "DYNO" => nil }.merge(env), RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)

    assert status.success?, err
    out
  end
end
