# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "zlib"
require "flare/error_sample"

class ErrorSampleTest < Minitest::Test
  Frame = Flare::ErrorFingerprint::Frame


  def test_param_shapes_mask_keys_that_are_not_identifiers
    names, = Flare::ErrorSample.param_shapes(
      "jane@example.com" => "1", "12345" => "2", "9f86d081884c7d65" => "3",
      "user" => { "has space" => "x", "ok_key" => "y" }
    )
    assert_equal ["?", "?", "?", "user[?]", "user[ok_key]"], names
  end



  def test_trim_frames_keeps_every_app_frame_and_cuts_gem_frames_from_the_middle
    frames = Array.new(300) { |i| Frame.new(file: "f#{i}.rb", line: i, method: "m", app: (i % 10).zero?) }
    kept, omitted = Flare::ErrorSample.trim_frames(frames)

    assert_equal 200, kept.size
    assert_equal 100, omitted
    assert_equal 30, kept.count(&:app)
    assert_equal frames.first, kept.first
    assert_equal frames.last, kept.last
    assert_equal kept, kept.sort_by(&:line)
    # The cut is in the middle of the gem frames.
    refute_includes kept.map(&:line), 151
  end

  def test_trim_frames_with_more_app_frames_than_room
    frames = Array.new(250) { |i| Frame.new(file: "f#{i}.rb", line: i, method: "m", app: true) }
    kept, omitted = Flare::ErrorSample.trim_frames(frames)

    assert_equal 200, kept.size
    assert_equal 50, omitted
    assert_equal [0, 249], [kept.first.line, kept.last.line]
  end

  def test_param_shapes_names_skip_controller_and_action
    names, = Flare::ErrorSample.param_shapes(
      "controller" => "users", "action" => "update", "id" => "5",
      "user" => { "email" => "a@b.c", "tags" => ["x"], "address" => { "zip" => "12345" } }
    )

    assert_equal ["id", "user[email]", "user[tags][]", "user[address][zip]"], names
  end

  def test_param_shapes_give_each_name_a_type
    upload = Struct.new(:original_filename, :tempfile).new("secret-report.pdf", nil)
    names, types = Flare::ErrorSample.param_shapes(
      "controller" => "users", "action" => "update",
      "id" => "5", "price" => "9.99", "page" => 2, "ratio" => 0.5, "admin" => true, "draft" => false, "note" => nil,
      "token" => "[FILTERED]", "avatar" => upload, "when" => Time.utc(2026, 1, 1),
      "user" => { "email" => "a@b.c", "tags" => ["x", "y"] }
    )

    assert_equal %w[id price page ratio admin draft note token avatar when user[email] user[tags][]], names
    assert_equal({
      "id" => "string", "price" => "string", "page" => "integer", "ratio" => "float", "admin" => "boolean", "draft" => "boolean",
      "note" => "nil", "token" => "string", "avatar" => "file", "when" => "other",
      "user[email]" => "string", "user[tags][]" => "array(2)",
    }, types)
  end

  def test_param_shapes_cap_counts_at_twenty
    _, types = Flare::ErrorSample.param_shapes(
      "empty" => [], "twenty" => Array.new(20, "x"), "many" => Array.new(500, "x"),
      "a" => { "b" => { "c" => { "small" => { "k" => 1 }, "big" => (1..21).to_h { |i| ["k#{i}", i] } } } }
    )

    assert_equal "array(0)", types["empty[]"]
    assert_equal "array(20)", types["twenty[]"]
    assert_equal "array(20+)", types["many[]"]
    assert_equal "hash(1)", types["a[b][c][small]"]
    assert_equal "hash(20+)", types["a[b][c][big]"]
  end

  def test_param_shapes_stop_at_the_depth_cap
    names, types = Flare::ErrorSample.param_shapes("a" => { "b" => { "c" => { "d" => { "e" => "deep", "f" => "x" } } } })

    assert_equal ["a[b][c][d]"], names
    assert_equal({ "a[b][c][d]" => "hash(2)" }, types)
  end

  def test_param_shapes_mask_keys_and_stay_bounded
    names, types = Flare::ErrorSample.param_shapes("jane@example.com" => 1, "12345" => "2", "user" => { "has space" => [1] })
    assert_equal ["?", "?", "user[?][]"], names
    assert_equal({ "?" => "string", "user[?][]" => "array(1)" }, types)

    names, types = Flare::ErrorSample.param_shapes((1..150).to_h { |i| ["k#{i}", i] })
    assert_equal Flare::ErrorSample::MAX_PARAM_NAMES, names.size
    assert_equal Flare::ErrorSample::MAX_PARAM_NAMES, types.size
    assert_equal names, types.keys
  end

  def test_build_produces_json_with_the_sample_fields
    json = build(message: "Couldn't find User with 'id'=123")
    sample = JSON.parse(json)

    assert_equal "abcdefabcdefabcd", sample["fingerprint"]
    assert_equal "RuntimeError", sample["class"]
    assert_equal "Couldn't find User with 'id'=123", sample["message"]
    assert_equal false, sample["handled"]
    assert_equal "UsersController#show", sample["operation"]
    assert_equal "sha1", sample["revision"]
    assert_equal ["id"], sample["params"]
    assert_equal({ "id" => "string" }, sample["param_types"])
    assert_equal ["app/models/user.rb:save"], sample["frames"]
    assert_equal({ "file" => "app/models/user.rb", "line" => 10, "method" => "save", "app" => true }, sample["backtrace"].first)
  end

  def test_build_cleans_the_message_and_cause_the_configured_way
    error = begin
      begin
        raise "owner jane@example.com"
      rescue
        raise ArgumentError, "Expected 'Subscribe', got 'Jane Smith'"
      end
    rescue => e
      e
    end

    filtered = JSON.parse(build(exception: error))
    assert_equal "Expected 'Subscribe', got [FILTERED]", filtered["message"]
    assert_equal({ "class" => "RuntimeError", "message" => "owner [FILTERED]" }, filtered["cause"])

    strict = JSON.parse(build(exception: error, messages: :strict))
    assert_equal "Expected ?, got ?", strict["message"]
    assert_equal "owner ?", strict["cause"]["message"]
  end

  def test_build_json_carries_param_types_but_no_values
    secrets = { "email" => "jane@example.com", "password" => "hunter2", "card" => "4242424242424242",
                "notes" => "x" * 37, "file" => Struct.new(:original_filename).new("tax-return.pdf") }
    names, types = Flare::ErrorSample.param_shapes("user" => secrets, "ids" => %w[111 222])
    json = build(params: names, param_types: types)

    sample = JSON.parse(json)
    assert_equal names, sample["params"]
    assert_equal "array(2)", sample["param_types"]["ids[]"]
    assert_equal "file", sample["param_types"]["user[file]"]
    %w[jane@example.com hunter2 4242424242424242 xxxxx tax-return 111 222 37].each { |value| refute_includes json, value }
  end

  def test_build_drops_param_types_with_params_to_fit
    frames = Array.new(200) { |i| Frame.new(file: "app/#{"x" * 1_200}/f#{i}.rb", line: i, method: "m", app: true) }
    json = build(frames: frames)

    refute_nil json
    sample = JSON.parse(json)
    assert_equal [], sample["params"]
    assert_equal({}, sample["param_types"])
  end

  def test_build_stays_under_the_size_cap
    huge_frames = Array.new(200) { |i| Frame.new(file: "gems/#{"x" * 3_000}/f#{i}.rb", line: i, method: "m", app: i.zero?) }
    json = build(message: "y" * 100_000, frames: huge_frames)

    assert_operator json.bytesize, :<=, Flare::ErrorSample::MAX_BYTES
    sample = JSON.parse(json)
    assert sample["backtrace"].first["app"]
    assert_operator sample["omitted_frames"], :>, 0
  end

  def test_build_returns_nil_when_it_cannot_fit
    frames = Array.new(20) { |i| Frame.new(file: "a" * 30_000, line: i, method: "m", app: true) }
    assert_nil build(frames: frames)
  end

  def test_gzip_round_trips
    json = build
    assert_equal json, Zlib.gunzip(Flare::ErrorSample.gzip(json))
  end

  private

  def build(message: "boom", frames: nil, params: ["id"], param_types: { "id" => "string" }, exception: nil, messages: :filtered)
    frames ||= [Frame.new(file: "app/models/user.rb", line: 10, method: "save", app: true),
                Frame.new(file: "rack-3.0.0/lib/rack.rb", line: 1, method: "call", app: false)]
    Flare::ErrorSample.build(
      exception: exception || RuntimeError.new(message), class_name: "RuntimeError", fingerprint: "abcdefabcdefabcd",
      frames: frames, handled: false, operation: "UsersController#show", occurred_at: Time.utc(2026, 11, 25),
      revision: "sha1", host: "web-1", params: params, param_types: param_types, messages: messages
    )
  end
end
