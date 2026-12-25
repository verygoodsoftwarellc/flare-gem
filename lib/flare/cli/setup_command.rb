# frozen_string_literal: true

require "securerandom"
require "digest"
require "base64"
require "socket"
require "net/http"
require "uri"
require "json"
require "fileutils"
require "timeout"
require_relative "output"
require_relative "project"
require_relative "ai_clients_setup"

module Flare
  class SetupCommand
    include CLI::Output
    include CLI::Project

    DEFAULT_HOST = AIClientsSetup::DEFAULT_HOST
    TIMEOUT_SECONDS = 300 # 5 minutes
    CLIENT_READ_TIMEOUT = 1
    EXCHANGE_OPEN_TIMEOUT = 10
    EXCHANGE_READ_TIMEOUT = 30

    class AuthorizationDenied < StandardError; end

    INITIALIZER_CONTENT = <<~RUBY
      # frozen_string_literal: true

      Flare.configure do |config|
        # ── Spans (local development dashboard) ────────────────────────────
        # Spans capture detailed trace data and are stored in a local SQLite
        # database. Enabled by default in development only. Visit /flare in
        # your browser to see the dashboard.

        # Enable or disable spans (default: true in development)
        # config.spans_enabled = true

        # How long to keep spans in hours (default: 24)
        # config.retention_hours = 24

        # Maximum number of spans to store (default: 10000)
        # config.max_spans = 10000

        # Path to the SQLite database (default: db/flare.sqlite3)
        # config.database_path = Rails.root.join("db", "flare.sqlite3").to_s

        # Ignore specific requests (receives a Rack::Request, return true to ignore)
        # config.ignore_request = ->(request) {
        #   request.path.start_with?("/health")
        # }

        # Exceptions (and subclasses) Flare ignores: they don't count as
        # failures in metrics and don't become errors. The defaults cover
        # routing errors, missing records, bad tokens and the like.
        # config.ignore_errors << "MyApp::RetryLaterError"
        # config.ignore_errors.delete("ActiveRecord::RecordNotFound")

        # Files of yours that call Flare.report for the rest of the app. An
        # error that was never raised is placed at the code that called them.
        # config.error_wrapper_files << "app/models/error_reporter.rb"

        # Error messages keep values like status codes and URLs, with secrets
        # and personal data (emails, tokens, card numbers...) taken out.
        # :strict keeps only plain words and code instead.
        # config.error_messages = :strict

        # ── Metrics (remote monitoring) ────────────────────────────────────
        # Metrics aggregate span data into counts, durations, and error rates.
        # Enabled by default in development and production (disabled in test).
        # Sent to flare.am when FLARE_KEY is configured.

        # Enable or disable metrics (default: true except in test)
        # config.metrics_enabled = true

        # How often to flush metrics in seconds (default: 60)
        # config.metrics_flush_interval = 60

        # ── Custom Instrumentation ─────────────────────────────────────────
        # Subscribe to additional notification prefixes (default: ["app."])
        # config.subscribe_patterns << "mycompany."
      end

      # ════════════════════════════════════════════════════════════════════════
      # Custom Instrumentation
      # ════════════════════════════════════════════════════════════════════════
      #
      # Use ActiveSupport::Notifications.instrument with an "app." prefix
      # anywhere in your code. Flare captures these in development and
      # displays them in the dashboard.
      #
      #   ActiveSupport::Notifications.instrument("app.geocoding", address: address) do
      #     geocoder.lookup(address)
      #   end
      #
      #   ActiveSupport::Notifications.instrument("app.stripe.charge", amount: 1000) do
      #     Stripe::Charge.create(amount: 1000, currency: "usd")
      #   end
    RUBY

    def initialize(force: false, ai_clients: AIClientsSetup.new)
      @force = force
      @ai_clients = ai_clients
    end

    def run
      authenticate
      create_initializer
      add_gitignore_entries
      @ai_clients.run

      puts
      puts "#{green("Setup complete!")}"
      puts
      puts bold("What's next:")
      puts "  1. Start your Rails server (#{dim("bin/rails server")})"
      puts "  2. Make a few requests to your app"
      puts "  3. Visit #{bold("/flare")} to see the dashboard"
      puts
      puts dim("  The dashboard auto-mounts at /flare in development.")
      puts dim("  Metrics are sent to flare.am when FLARE_KEY is configured.")
      puts
      puts "  Run #{bold("flare doctor")} to verify your setup."
      puts "  Run #{bold("flare status")} to see your configuration."
    rescue Interrupt
      puts
      puts "Setup cancelled."
      exit 1
    end

    private

    # --- Auth ---

    def authenticate
      if !@force && key_in_dotenv?
        puts "#{checkmark} FLARE_KEY already set in .env, skipping auth."
        puts "  Run with --force to re-authenticate."
        return
      end

      server = nil
      state = SecureRandom.hex(32)
      code_verifier = SecureRandom.urlsafe_base64(32)
      code_challenge = Base64.urlsafe_encode64(
        Digest::SHA256.digest(code_verifier),
        padding: false
      )

      server = TCPServer.new("127.0.0.1", 0)
      port = server.addr[1]

      host = ENV.fetch("FLARE_HOST", DEFAULT_HOST)
      authorize_url = "#{host}/cli/authorize?state=#{state}&port=#{port}&code_challenge=#{code_challenge}"

      puts "Opening browser to authorize Flare..."
      open_browser(authorize_url)
      puts
      puts "If the browser didn't open, visit:"
      puts "  #{authorize_url}"
      puts
      puts "Waiting for authorization (up to 5 minutes)..."

      begin
        auth_code = wait_for_callback(server, state, TIMEOUT_SECONDS)
      rescue AuthorizationDenied => e
        puts "Authorization failed: #{e.message}"
        exit 1
      end

      unless auth_code
        puts "Timed out waiting for authorization."
        exit 1
      end

      token = exchange_code(auth_code, code_verifier)
      save_token(token)
    ensure
      server&.close
    end

    # Waits for flare-web to redirect the browser back with a code. Anything
    # else that reaches the port (a stray request, a wrong or missing state,
    # a connection that never sends a request) gets a response and is
    # skipped, so only a matching callback ends the wait.
    def wait_for_callback(server, expected_state, timeout)
      deadline = Time.now + timeout

      while Time.now < deadline
        next unless IO.select([server], nil, nil, 1)

        code = handle_callback(server.accept, expected_state)
        return code if code
      end

      nil
    end

    # Returns the code, nil to keep waiting, or raises AuthorizationDenied
    # when flare-web reports an error for this state.
    def handle_callback(client, expected_state)
      request_line = Timeout.timeout(CLIENT_READ_TIMEOUT) do
        client.gets.tap do
          # Read remaining headers (required by HTTP spec)
          while (header = client.gets) && header != "\r\n"; end
        end
      end

      unless request_line&.start_with?("GET /callback")
        client.print "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"
        return nil
      end

      params = parse_query_string(request_line)
      code = params["code"]
      error = params["error"]

      if params["state"] != expected_state
        client.print http_response(error_page("State mismatch. Please try again."))
        nil
      elsif error
        client.print http_response(error_page(error))
        raise AuthorizationDenied, error
      elsif code.nil? || code.empty?
        client.print http_response(error_page("No authorization code received."))
        nil
      else
        client.print http_response(success_page)
        code
      end
    rescue Timeout::Error, IOError, SystemCallError
      nil
    ensure
      client.close
    end

    def parse_query_string(request_line)
      return {} unless request_line
      path = request_line.split(" ")[1]
      return {} unless path
      query = URI(path).query
      return {} unless query
      URI.decode_www_form(query).to_h
    rescue URI::InvalidURIError, ArgumentError
      {}
    end

    def http_response(body)
      "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    end

    # The browser step's code works once, so when this fails, setup has to
    # start over. Say so, instead of printing a backtrace.
    def exchange_code(auth_code, code_verifier)
      host = ENV.fetch("FLARE_HOST", DEFAULT_HOST)
      uri = URI("#{host}/api/cli/exchange")
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = EXCHANGE_OPEN_TIMEOUT
      http.read_timeout = EXCHANGE_READ_TIMEOUT
      http.write_timeout = EXCHANGE_READ_TIMEOUT

      request = Net::HTTP::Post.new(uri.path)
      request["Content-Type"] = "application/x-www-form-urlencoded"
      request.set_form_data(code: auth_code, code_verifier: code_verifier)

      response = http.request(request)

      unless response.is_a?(Net::HTTPSuccess)
        $stderr.puts "Failed to exchange code for token: #{response.code} #{response.message}"
        $stderr.puts response.body if response.body
        exit 1
      end

      data = JSON.parse(response.body)
      token = data["token"] if data.is_a?(Hash)

      if !token.is_a?(String) || token.empty?
        $stderr.puts "No token received from server."
        exit 1
      end

      token
    rescue Timeout::Error
      exchange_failed("Flare didn't answer in time")
    rescue JSON::ParserError, IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError => e
      exchange_failed(e.message)
    end

    def exchange_failed(reason)
      $stderr.puts "Couldn't finish signing in to Flare: #{reason}"
      $stderr.puts "Run #{bold("flare setup")} again."
      exit 1
    end

    # --- Token storage ---

    def save_token(token)
      puts
      puts "Where would you like to save the token?"
      puts "  1. .env file"
      puts "  2. Rails credentials"
      puts "  3. Print token"
      print "Choose (1/2/3): "

      case $stdin.gets&.strip
      when nil
        # Closed stdin (a script, CI, a coding agent) can't answer. Asking again
        # would never end and lose the token we just got, so show it.
        puts
        print_token(token)
      when "1"
        @saved_to_dotenv = true
        save_to_dotenv(token)
      when "2"
        print_credentials_instructions(token)
      when "3"
        print_token(token)
      else
        puts "Invalid choice."
        save_token(token)
      end
    end

    def save_to_dotenv(token)
      env_path = File.join(Dir.pwd, ".env")

      if File.exist?(env_path)
        contents = File.binread(env_path)
        key_entry = "FLARE_KEY=#{token}".b
        if contents.match?(DOTENV_KEY_LINE)
          contents = contents.gsub(DOTENV_KEY_LINE) { $~[:prefix] + key_entry }
        else
          contents = contents.chomp + "\n#{key_entry}\n"
        end
        File.binwrite(env_path, contents)
        puts "  Token saved to .env"
      else
        print "  .env file not found. Create it? (y/n): "
        answer = $stdin.gets&.strip&.downcase
        if answer == "y" || answer == "yes"
          File.write(env_path, "FLARE_KEY=#{token}\n")
          puts "  Created .env with FLARE_KEY"
        else
          print_dotenv_instructions(token)
        end
      end
    end

    def print_dotenv_instructions(token)
      puts
      puts "Add the following to your .env file:"
      puts
      puts "  FLARE_KEY=#{token}"
      puts
      puts "Make sure .env is loaded in your app, for example with the dotenv gem:"
      puts
      puts "  # Gemfile"
      puts "  gem \"dotenv-rails\", groups: [:development, :test]"
    end

    def print_credentials_instructions(token)
      puts
      puts "Add the following to your Rails credentials:"
      puts
      puts "  bin/rails credentials:edit"
      puts
      puts "  flare:"
      puts "    key: #{token}"
      puts
      puts "Or for a specific environment:"
      puts
      puts "  bin/rails credentials:edit --environment production"
      puts
      puts "  flare:"
      puts "    key: #{token}"
      puts
    end

    def print_token(token)
      puts
      puts "  FLARE_KEY=#{token}"
    end

    # --- Project setup ---

    def create_initializer
      path = File.join(Dir.pwd, "config/initializers/flare.rb")
      existed = File.exist?(path)

      if existed && !@force
        puts "#{checkmark} config/initializers/flare.rb already exists"
        puts "  Run with --force to overwrite."
        return
      end

      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, INITIALIZER_CONTENT)

      if existed
        puts "#{checkmark} Overwrote config/initializers/flare.rb"
      else
        puts "#{checkmark} Created config/initializers/flare.rb"
      end
    end

    def add_gitignore_entries
      gitignore_path = File.join(Dir.pwd, ".gitignore")
      return unless File.exist?(gitignore_path)

      contents = File.binread(gitignore_path)
      entries_to_add = []

      entries_to_add << ".env" if (@saved_to_dotenv || key_in_dotenv?) && !env_ignored?(contents)
      entries_to_add << "flare.sqlite3*" unless contents.include?("flare.sqlite3*")

      return if entries_to_add.empty?

      File.open(gitignore_path, "a") do |f|
        f.puts "" unless contents.end_with?("\n")
        entries_to_add.each { |entry| f.puts entry }
      end

      puts "#{checkmark} Added #{entries_to_add.join(", ")} to .gitignore"
    end

    # --- Browser ---

    def open_browser(url)
      case RUBY_PLATFORM
      when /darwin/ then system("open", url)
      when /linux/ then system("xdg-open", url)
      when /mingw|mswin/ then system("start", url)
      end
    end

    def success_page
      page_shell("Authorized!", "You can close this window.")
    end

    def error_page(message)
      escaped = message.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
      page_shell("Error", escaped)
    end

    def page_shell(title, subtitle)
      <<~HTML
        <!DOCTYPE html>
        <html>
        <head><title>Flare</title></head>
        <body style="font-family: system-ui, -apple-system, sans-serif; display: flex; justify-content: center; align-items: center; height: 100vh; margin: 0; background-color: #f5f3ef;">
          <div style="text-align: center; background: #fff; border-radius: 16px; padding: 48px 56px; box-shadow: 0 1px 3px rgba(0,0,0,0.04), 0 4px 12px rgba(0,0,0,0.04);">
            <h1 style="color: #3d3529; font-size: 28px; font-weight: 700; margin: 0 0 8px;">#{title}</h1>
            <p style="color: #8a8078; font-size: 15px; margin: 0;">#{subtitle}</p>
          </div>
        </body>
        </html>
      HTML
    end
  end
end
