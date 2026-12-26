# frozen_string_literal: true

module Flare
  class Engine < ::Rails::Engine
    isolate_namespace Flare

    # Load secrets from Rails credentials if not already set via ENV
    initializer "flare.defaults", before: :load_config_initializers do |app|
      ENV["FLARE_KEY"] ||= app.credentials.dig(:flare, :key)
    end

    initializer "flare.sidekiq", before: :load_config_initializers do
      Flare::QueueTime::SidekiqMiddleware.install
    end

    # Serve static assets from the engine's public directory
    initializer "flare.static_assets" do |app|
      app.middleware.use(
        Rack::Static,
        urls: ["/flare-assets"],
        root: root.join("public"),
        cascade: true
      )
    end

    # Phase 1: Configure OTel SDK and instrumentations before middleware is
    # built so Rack/ActionPack can insert their middleware.
    initializer "flare.opentelemetry", before: :build_middleware_stack do
      Flare.configure_opentelemetry
    end

    initializer "flare.queue_time", after: "flare.opentelemetry", before: :build_middleware_stack do |app|
      app.middleware.insert_before(0, Flare::QueueTime::Middleware)
    end

    # Phase 2: Start background threads after all initializers have run
    # so user config (metrics_enabled, tracing_enabled, flush_interval,
    # tracing_poll_interval, subscribe_patterns, etc.) is applied.
    config.after_initialize do
      Flare.subscribe_to_custom_patterns
      Flare.start_rule_manager
      Flare.start_metrics_flusher
      Flare.start_queue_time
      Flare.subscribe_to_error_reporter
    end

    # Auto-mount routes in development/test
    initializer "flare.routes", before: :add_routing_paths do |app|
      if Rails.env.development? || Rails.env.test?
        app.routes.prepend do
          mount Flare::Engine => "/flare"
        end
      end
    end
  end
end
