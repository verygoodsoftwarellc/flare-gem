# frozen_string_literal: true

require_relative "test_helper"
require "flare/storage/sqlite"
require_relative "../app/helpers/flare/application_helper"

class ApplicationHelperTest < Minitest::Test
  include Flare::ApplicationHelper

  def test_span_category_marks_client_spans_with_a_request_method_as_http
    assert_equal "http", span_category(name: "GET", kind: "client", properties: { "http.request.method" => "GET", "url.path" => "/json" })
    assert_equal "http", span_category(name: "HTTP GET", kind: "client", properties: { "http.method" => "GET", "http.target" => "/json" })
    assert_equal "http", span_category(name: "GET /cache/{key}", kind: "client", properties: { "http.request.method" => "GET" })
    assert_equal "other", span_category(name: "GET", kind: "client", properties: { "db.system" => "redis", "db.statement" => "GET user:?" })
    assert_equal "other", span_category(name: "app.http_sync", kind: "internal", properties: {})
    assert_equal "sql", span_category(name: "sql.active_record", kind: "internal", properties: { "db.statement" => "SELECT 1" })
  end
end
