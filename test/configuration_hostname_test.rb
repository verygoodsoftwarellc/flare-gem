# frozen_string_literal: true

require_relative "test_helper"

class ConfigurationHostnameTest < Minitest::Test
  VARIABLES = Flare::Configuration::HOSTNAME_VARIABLES

  def setup
    @saved = VARIABLES.to_h { |name| [name, ENV.delete(name)] }
  end

  def teardown
    @saved.each { |name, value| value ? ENV[name] = value : ENV.delete(name) }
  end

  def test_the_system_hostname_without_anything_else
    assert_equal Flare::ClientHeaders.hostname, Flare::Configuration.new.hostname
  end

  def test_heroku_dyno_name_over_its_random_hostname
    ENV["DYNO"] = "web.2"

    assert_equal "web.2", Flare::Configuration.new.hostname
  end

  def test_flare_hostname_over_platform_names_and_blank_ones_skipped
    ENV["DYNO"] = "web.2"
    ENV["FLARE_HOSTNAME"] = ""
    assert_equal "web.2", Flare::Configuration.new.hostname

    ENV["FLARE_HOSTNAME"] = "api-1"
    assert_equal "api-1", Flare::Configuration.new.hostname
  end

  def test_configured_hostname_wins
    ENV["FLARE_HOSTNAME"] = "api-1"
    config = Flare::Configuration.new
    config.hostname = "box-7"

    assert_equal "box-7", config.hostname
  end
end
