# frozen_string_literal: true

require_relative "output"
require_relative "project"
require_relative "../configuration"
require_relative "../system_metrics/reader"

module Flare
  class DoctorCommand
    include CLI::Output
    include CLI::Project

    def run
      puts bold("Flare Doctor")
      puts

      results = []
      results << check_initializer
      results << check_key
      results << check_gitignore
      results << check_database if spans_expected?
      show_system_metrics

      puts
      if results.all?
        puts green("Everything looks good!")
      else
        puts "Run #{bold("flare setup")} to fix issues."
      end
    end

    private

    # What this machine would send as system metrics with default settings
    # (the doctor doesn't load the app's initializer), so a run on a server
    # shows it's readable there. Informational: it never fails the doctor.
    def show_system_metrics
      config = Configuration.new
      return puts("  #{warn_mark} System metrics are off (FLARE_SYSTEM_METRICS=0)") unless config.system_metrics_enabled
      return puts("  #{checkmark} System metrics: not sent from one-off dynos like this one") if config.one_off_dyno?

      reader = SystemMetrics::Reader.new(disk_paths: config.system_metrics_disks)
      parts = []
      memory, = reader.memory_and_swap
      parts << "memory #{usage_percent(memory)} of #{size_label(memory.total)}" if memory
      reader.disks.each { |disk| parts << "disk #{disk.mount} #{usage_percent(disk)}" }

      if parts.empty?
        puts "  #{warn_mark} System metrics: nothing readable on this machine"
      else
        puts "  #{checkmark} System metrics for #{config.hostname}: #{parts.join(", ")} (default settings)"
      end
    rescue StandardError
      puts "  #{warn_mark} System metrics: couldn't read this machine"
    end

    def usage_percent(usage)
      "#{(usage.used * 100.0 / usage.total).round}%"
    end

    # "512 MB", "1.5 GB".
    def size_label(bytes)
      return "#{(bytes / 1024.0**2).round} MB" if bytes < 1024**3

      "#{(bytes / 1024.0**3).round(1).to_s.delete_suffix(".0")} GB"
    end

    def check_initializer
      path = File.join(Dir.pwd, "config/initializers/flare.rb")
      if File.exist?(path)
        puts "  #{checkmark} Initializer exists"
        true
      else
        puts "  #{xmark} Initializer not found"
        puts "    Run #{bold("flare setup")} to create one"
        false
      end
    end

    def check_key
      if key_configured?
        puts "  #{checkmark} FLARE_KEY configured"
        true
      elsif credentials_exist?
        puts "  #{checkmark} FLARE_KEY not in ENV or .env (may be in Rails credentials)"
        true
      else
        puts "  #{xmark} FLARE_KEY not found"
        puts "    Run #{bold("flare setup")} to authenticate"
        false
      end
    end

    def check_gitignore
      gitignore_path = File.join(Dir.pwd, ".gitignore")

      unless File.exist?(gitignore_path)
        puts "  #{warn_mark} No .gitignore file found"
        return true
      end

      contents = File.binread(gitignore_path)
      missing = []
      missing << ".env" if key_in_dotenv? && !env_ignored?(contents)
      missing << "flare.sqlite3*" unless contents.include?("flare.sqlite3")

      if missing.empty?
        puts "  #{checkmark} .gitignore entries present"
        true
      else
        puts "  #{warn_mark} .gitignore missing: #{missing.join(", ")}"
        puts "    Run #{bold("flare setup")} to add them"
        false
      end
    end

    def check_database
      db_path = File.join(Dir.pwd, "db", "flare.sqlite3")
      db_dir = File.dirname(db_path)

      if File.exist?(db_path)
        if File.writable?(db_path)
          puts "  #{checkmark} Database exists and is writable"
          true
        else
          puts "  #{xmark} Database exists but is not writable"
          puts "    Check file permissions on #{db_path}"
          false
        end
      elsif File.exist?(db_dir) && File.writable?(db_dir)
        puts "  #{checkmark} Database directory is writable (will be created on first request)"
        true
      else
        puts "  #{warn_mark} Database directory #{db_dir} does not exist"
        puts "    It will be created when you start your Rails server"
        true
      end
    end

    def key_configured?
      (ENV["FLARE_KEY"] && !ENV["FLARE_KEY"].empty?) || key_in_dotenv?
    end

    def spans_expected?
      # In production, spans are off by default — skip database check
      env = ENV.fetch("RAILS_ENV", "development")
      return false if env == "production"

      # If explicitly disabled in the initializer, skip database check
      init_path = File.join(Dir.pwd, "config/initializers/flare.rb")
      if File.exist?(init_path)
        content = File.binread(init_path)
        return false if content.match?(/^\s*config\.spans_enabled\s*=\s*false/)
      end

      true
    end
  end
end
