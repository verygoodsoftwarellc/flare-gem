# frozen_string_literal: true

require_relative "test_helper"

class ConfigurationHostnameTest < Minitest::Test
  VARIABLES = Flare::Configuration::HOSTNAME_VARIABLES + %w[KAMAL_CONTAINER_NAME KAMAL_VERSION KAMAL_HOST FLY_MACHINE_ID FLY_PROCESS_GROUP]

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

  def test_one_off_dynos
    %w[run.4859 scheduler.1605 release.8058 dyno].each do |name|
      ENV["DYNO"] = name
      assert_predicate Flare::Configuration.new, :one_off_dyno?, name
    end

    %w[web.1 worker.12 scheduler.1 release.2 run.9 scheduler_worker.1234 myrun.1234].each do |name|
      ENV["DYNO"] = name
      refute_predicate Flare::Configuration.new, :one_off_dyno?, name
    end
  end

  def test_a_heroku_build_is_a_one_off_dyno_by_its_hostname
    refute_predicate Flare::Configuration.new, :one_off_dyno?

    Flare::ClientHeaders.stub(:hostname, "dyno") do
      assert_predicate Flare::Configuration.new, :one_off_dyno?

      ENV["DYNO"] = "web.1"
      refute_predicate Flare::Configuration.new, :one_off_dyno?
    end
  end

  def test_flare_hostname_over_platform_names_and_blank_ones_skipped
    ENV["DYNO"] = "web.2"
    ENV["FLARE_HOSTNAME"] = ""
    assert_equal "web.2", Flare::Configuration.new.hostname

    ENV["FLARE_HOSTNAME"] = "api-1"
    assert_equal "api-1", Flare::Configuration.new.hostname
  end

  def test_kamal_container_without_its_version_on_its_server
    ENV["KAMAL_CONTAINER_NAME"] = "shop-web-0cde85d2"
    ENV["KAMAL_VERSION"] = "0cde85d2"
    ENV["KAMAL_HOST"] = "203.0.113.10"

    assert_equal "shop-web@203.0.113.10", Flare::Configuration.new.hostname
  end

  def test_kamal_without_its_server_keeps_the_system_hostname
    ENV["KAMAL_CONTAINER_NAME"] = "shop-web-0cde85d2"
    ENV["KAMAL_VERSION"] = "0cde85d2"

    assert_equal Flare::ClientHeaders.hostname, Flare::Configuration.new.hostname
  end

  def test_fly_process_group_on_its_machine
    ENV["FLY_MACHINE_ID"] = "e784e9e7c64658"
    assert_equal "e784e9e7c64658", Flare::Configuration.new.hostname

    ENV["FLY_PROCESS_GROUP"] = "web"
    assert_equal "web@e784e9e7c64658", Flare::Configuration.new.hostname
  end

  def test_flare_hostname_over_kamal
    ENV["KAMAL_CONTAINER_NAME"] = "shop-web-0cde85d2"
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
