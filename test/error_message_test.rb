# frozen_string_literal: true

require_relative "test_helper"
require "flare/error_message"

class ErrorMessageTest < Minitest::Test
  F = "[FILTERED]"

  # filtered

  def test_filtered_keeps_plain_values
    assert_equal "Hyper returned HTTP 502", filtered("Hyper returned HTTP 502")
    assert_equal "Expected eventName to be 'Subscribe', got 'Unsubscribe'",
                 filtered("Expected eventName to be 'Subscribe', got 'Unsubscribe'")
    assert_equal "Couldn't find User with 'id'=123", filtered("Couldn't find User with 'id'=123")
    assert_equal "upload 550e8400-e29b-41d4-a716-446655440000 missing",
                 filtered("upload 550e8400-e29b-41d4-a716-446655440000 missing")
    assert_equal "PG::StringDataRightTruncation: ERROR:  value too long for type character varying(255)",
                 filtered("PG::StringDataRightTruncation: ERROR:  value too long for type character varying(255)")
    assert_equal "Connection reset by peer - SSL_connect", filtered("Connection reset by peer - SSL_connect")
    assert_equal "order 1234567890123 and OAuth2AuthorizationCodeFlow", filtered("order 1234567890123 and OAuth2AuthorizationCodeFlow")
  end

  def test_filtered_keeps_urls_without_logins_or_filtered_query_values
    assert_equal "Errno::ECONNRESET for https://cdn.example.com/rosters/123.jpg?token=#{F}&size=2",
                 filtered("Errno::ECONNRESET for https://user:pw@cdn.example.com/rosters/123.jpg?token=abc&size=2")
    assert_equal "404, https://s3.amazonaws.com/bucket/graphics/42.png, Not Found",
                 filtered("404, https://s3.amazonaws.com/bucket/graphics/42.png, Not Found")
  end

  def test_filtered_keeps_a_missing_template_message
    message = %(Missing template errors/show with {locale: [:en], formats: [:xml], variants: [], handlers: [:raw, :erb]}. ) +
              %(Searched in:\n  * "/app/app/views")
    assert_equal message, filtered(message)
  end

  def test_filtered_takes_out_personal_data
    assert_equal "no account for #{F}, call #{F} or #{F}",
                 filtered("no account for jane.doe+x@example.com, call (555) 123-4567 or +15551234567")
    assert_equal "card #{F} declined", filtered("card 4242 4242 4242 4242 declined")
    assert_equal "ssn #{F} on file", filtered("ssn 123-45-6789 on file")
    assert_equal "Failed to open TCP connection to 10.0.0.5:5432 from #{F}",
                 filtered("Failed to open TCP connection to 10.0.0.5:5432 from 8.8.8.8")
  end

  def test_filtered_catches_what_sits_next_to_personal_data
    assert_equal "#{F}#{F}", filtered("a@b.co+jane@example.com")
    assert_equal "card #{F}/29 x", filtered("card 4242 4242 4242 4242 12/29 x")
    assert_equal "card #{F}", filtered("card 4242 4242 4242 4242 2029")
    assert_equal "ref #{F}", filtered("ref 1234 4242 4242 4242 4242 5678")
    assert_equal "Access denied from #{F}.", filtered("Access denied from 8.8.8.8.")
    assert_equal "from #{F} and ::1 at 12:30:45 Foo::Bar", filtered("from 2001:4860:4860::8888 and ::1 at 12:30:45 Foo::Bar")
    assert_equal "DETAIL:  Failing row contains #{F}", filtered("DETAIL:  Failing row contains (1, Jane Smith, jane")
  end

  def test_filtered_takes_out_public_ipv6_addresses_next_to_a_port_or_colon
    assert_equal "to #{F}:443 (execution expired)", filtered("to 2606:2800:220:1:248:1893:25c8:1946:443 (execution expired)")
    assert_equal "from #{F}:54321 closed", filtered("from 2001:4860:4860::8888:54321 closed")
    assert_equal "to #{F}: timed out", filtered("to 2001:4860:4860::8888: timed out")
    assert_equal "to #{F}:443: timed out", filtered("to 2606:2800:220:1:248:1893:25c8:1946:443: timed out")
    assert_equal "to #{F}:443 failed", filtered("to 2606:4700:::443 failed")
    assert_equal "to [#{F}]:443 failed", filtered("to [2606:4700::1]:443 failed")
    assert_equal "to #{F} or #{F} failed", filtered("to 64:ff9b::5db8:d822 or ::ffff:5db8:d822 failed")
    assert_equal "#{F}:443::timeout", filtered("2606:2800:220:1:248:1893:25c8:1946:443::timeout")
    assert_equal "peer #{F}:timeout, #{F}:failed", filtered("peer 2606:4700::1:timeout, 2606:4700::1:failed")
  end

  def test_filtered_keeps_colons_that_are_not_a_public_ipv6_address
    [
      "bind to :::3000",
      "on ::1:3000, ::ffff:a00:1, ::1:54321 and ::1: refused, fd00::1:54321, fe80::1: down",
      "at 12:30:45: late, 12:30:45:123 and 00:1b:44:11:3a:b7: down",
      "E2E::Login or B2B::Feed: cache miss B2B::Feed:latest",
      "fingerprint ab:12:cd:34:ef:56:78:90:ab:12:cd:34:ef:56:78:90",
    ].each { |message| assert_equal message, filtered(message) }
  end

  def test_filtered_takes_out_quoted_text_with_a_space
    assert_equal "Duplicate entry #{F} for key 'users.index_users_on_name'",
                 filtered("Duplicate entry 'Jane Smith' for key 'users.index_users_on_name'")
    assert_equal "bad value #{F}", filtered("bad value 'hunter2 and more")
  end

  def test_filtered_takes_out_postgres_row_values
    assert_equal "DETAIL:  Key (email)=#{F} already exists.", filtered("DETAIL:  Key (email)=(Jane Smith) already exists.")
    assert_equal "DETAIL:  Failing row contains #{F}.", filtered("DETAIL:  Failing row contains (1, Jane Smith, null).")
    assert_equal "LINE 1: SELECT * FROM users WHERE name = ?", filtered("LINE 1: SELECT * FROM users WHERE name = 'Jane'")
  end

  def test_filtered_takes_out_secrets
    assert_equal "Stripe key #{F} bad", filtered("Stripe key sk_live_51H8abcXYZ123456 bad")
    assert_equal "jwt #{F} rejected", filtered("jwt eyJhbGciOi.eyJzdWIiOiIx.sig rejected")
    assert_equal "digest #{F} bad", filtered("digest 9f86d081884c7d65aa bad")
    assert_equal "Authorization: #{F}", filtered("Authorization: Bearer abc.def.ghi failed")
    assert_equal "login failed token=#{F}", filtered("login failed token=abcXYZ for user")
  end

  def test_filtered_uses_filter_parameters
    Flare::ExportFilter.stub(:current, Flare::ExportFilter.new([:team_code])) do
      assert_equal "join failed team_code=#{F}", filtered("join failed team_code=sunrise")
    end
  end

  # strict

  def test_strict_masks_values
    assert_equal "Couldn't find User with ?=?", strict("Couldn't find User with 'id'=123")
    assert_equal "no account for ?", strict("no account for jane.doe+x@example.com")
    assert_equal "token ? expired at ?", strict(%(token "abc def" expired at 1700000000))
    assert_equal "upload ? missing", strict("upload 550e8400-e29b-41d4-a716-446655440000 missing")
    assert_equal "digest ? bad", strict("digest 9f86d081884c7d65 bad")
    assert_equal "Hyper returned HTTP ?", strict("Hyper returned HTTP 502")
    assert_equal "Expected eventName to be ?, got ?", strict("Expected eventName to be 'Subscribe', got 'Unsubscribe'")
  end

  def test_strict_masks_unterminated_and_assigned_values
    assert_equal "bad value ?", strict("bad value 'hunter2 and more")
    assert_equal "Key (email)=? already exists.", strict("Key (email)=(jane smith) already exists.")
    assert_equal "login failed token=? for user", strict("login failed token=abcXYZ for user")
    assert_equal "bad value ?", strict("bad value 'hunter2\\")
    assert_equal "Key (a, b)=? already exists.", strict("Key (a, b)=(1, x) y) already exists.")
    assert_equal "password =? rejected", strict("password = hunter2 rejected")
    assert_equal "password =? rejected", strict(%(password = "hunter two" rejected))
    assert_equal "token=? rejected", strict(%(token="abc"def rejected))
    assert_equal "Key (a)=? already exists.", strict("Key (a)=(first line\nsecret) already exists.")
    assert_equal "Key (a)=?", strict("Key (a)=(first line\nsecret")

    cut = strict("#{"x" * 4_000} 'secret #{"y" * 200}' tail")
    refute_includes cut, "y"
  end

  def test_strict_keeps_plain_words
    assert_equal "Validation failed: Email has already been taken", strict("Validation failed: Email has already been taken")
    assert_equal "nil? called on (thing), don't retry!", strict("nil? called on (thing), don't retry!")
    assert_equal "charge failed for card ? owned by ? via ?=?",
                 strict("charge failed for card 4242424242424242 owned by bob@example.com via https://x.test/a?b=c")
    assert_equal "file ? missing for ?", strict("file /tmp/report-7.csv missing for v2")
    assert_equal "line one\n? two", strict("line one\nacct#9 two")
  end

  def test_strict_keeps_code
    assert_equal "uninitialized constant Foo::Bar", strict("uninitialized constant Foo::Bar")
    assert_equal "ActionController::UnknownFormat", strict("ActionController::UnknownFormat")
    assert_equal "uncaught throw :warden", strict("uncaught throw :warden")
    assert_equal "{locale: [:en], formats: [:xml]}", strict("{locale: [:en], formats: [:xml]}")
    assert_equal "PG::StringDataRightTruncation: ERROR:", strict("PG::StringDataRightTruncation: ERROR:")
    assert_equal "Connection reset by peer - SSL_connect", strict("Connection reset by peer - SSL_connect")
    assert_equal "undefined method ? for nil", strict("undefined method 'full_name' for nil")
    assert_equal "wrong value ? for bar", strict("wrong value `foo' for bar")
    assert_equal "fetch ? and :en ?", strict("fetch :ghp_abcdefghij1234567890 and :en ghp_abcdefghijkl")
  end

  # either mode

  def test_inspect_output_keeps_only_the_class
    %i[filtered strict].each do |mode|
      assert_equal "Net::ReadTimeout with #<TCPSocket>", clean("Net::ReadTimeout with #<TCPSocket:0x0000000122d96f48>", mode)
      assert_equal "bad #<User> here", clean(%(bad #<User id: 1, name: "Jane Smith"> here), mode)
      assert_equal "bad #<User> here", clean(%(bad #<User name: "a>b", email: "jane@example.com"> here), mode)
      assert_equal "cut #<User>", clean(%(cut #<User name: "Jane Smith", email: "jane@exa), mode)
      assert_equal "#<Order> ok", clean("#<Order @c=#<User id: 1> @customer_number=987654321> ok", mode)
      assert_equal "#<Point> #<?>", clean("#<struct Point x=1> #<#<Class:0x1>>", mode)
    end
  end

  def test_from_keeps_the_missing_method_name
    error = NoMethodError.new("undefined method 'video?' for nil", :video?)
    assert_equal "undefined method 'video?' for nil", Flare::ErrorMessage.from(error, :strict)
    assert_equal "undefined method 'video?' for nil", Flare::ErrorMessage.from(error, :filtered)
  end

  def test_from_keeps_the_name_ruby_raises_with
    # Wording differs by Ruby version, so only the name is checked.
    error = begin
      nil.video?
    rescue NoMethodError => e
      e
    end

    %i[strict filtered].each do |mode|
      assert_match(/\Aundefined method .video\?' for /, Flare::ErrorMessage.from(error, mode))
    end
  end

  def test_from_keeps_a_legacy_quoted_name
    error = NameError.new("undefined local variable or method `full_name' for main:Object", :full_name)
    assert_equal "undefined local variable or method 'full_name' for ?", Flare::ErrorMessage.from(error, :strict)
  end

  def test_from_masks_a_name_that_is_not_code
    error = NoMethodError.new("undefined method 'jane smith' for nil", :"jane smith")
    assert_equal "undefined method ? for nil", Flare::ErrorMessage.from(error, :strict)
  end

  def test_from_treats_anything_but_filtered_as_strict
    error = RuntimeError.new("HTTP 502")
    assert_equal "HTTP ?", Flare::ErrorMessage.from(error, :nonsense)
    assert_equal "HTTP 502", Flare::ErrorMessage.from(error, :filtered)
  end

  def test_from_keeps_the_name_after_a_missing_super
    error = NoMethodError.new("super: no superclass method 'save' for an instance of User", :save)
    assert_equal "super: no superclass method 'save' for an instance of User", Flare::ErrorMessage.from(error, :strict)
  end

  def test_from_handles_invalid_utf8
    error = NoMethodError.new("undefined method 'save' for \xff".b.force_encoding(Encoding::UTF_8), :save)
    assert_equal "undefined method 'save' for \uFFFD", Flare::ErrorMessage.from(error, :strict)
  end

  def test_from_reads_a_message_in_another_encoding
    error = RuntimeError.new("caf\xE9 menu for 'Ren\xE9e Dupont' not found".dup.force_encoding(Encoding::ISO_8859_1))

    assert_equal "café menu for ? not found", Flare::ErrorMessage.from(error, :strict)
    assert_equal "café menu for #{F} not found", Flare::ErrorMessage.from(error, :filtered)
    assert_equal Encoding::UTF_8, Flare::ErrorMessage.from(error, :filtered).encoding
    assert_equal "café row 12", Flare::ErrorMessage.from(RuntimeError.new("café row 12".encode(Encoding::UTF_16LE)), :filtered)
  end

  def test_from_sends_nothing_of_a_message_in_a_stateful_encoding
    assert_equal "?", Flare::ErrorMessage.from(RuntimeError.new("jane@example.com のエラー".encode(Encoding::ISO_2022_JP)), :filtered)
    assert_equal "?", Flare::ErrorMessage.from(RuntimeError.new("email jane@example.com".encode(Encoding::UTF_16BE).force_encoding(Encoding::UTF_16)), :filtered)
    assert_equal "?", Flare::ErrorMessage.from(RuntimeError.new("+AGEA-".dup.force_encoding(Encoding::UTF_7)), :strict)
  end

  def test_filtered_takes_out_quoted_text_with_a_no_break_space
    assert_equal "user #{F} missing", filtered("user 'Jane\u00A0Smith' missing")
    assert_equal "user #{F} missing", Flare::ErrorMessage.from(RuntimeError.new("user 'Jane\xA0Smith' missing".dup.force_encoding(Encoding::Windows_1252)), :filtered)
  end

  def test_from_keeps_the_name_only_where_ruby_puts_it
    error = NoMethodError.new(%(bad "one 'foo' private customer text" in context), :foo)
    assert_equal "bad ? in context", Flare::ErrorMessage.from(error, :strict)
  end

  def test_from_masks_a_name_that_looks_like_a_secret
    error = NoMethodError.new("undefined method 'sk_live_51H8abcXYZ123456' for nil", :sk_live_51H8abcXYZ123456)
    assert_equal "undefined method ? for nil", Flare::ErrorMessage.from(error, :strict)
  end

  def test_the_word_cut_by_the_cap_is_dropped
    message = "#{"x " * 2_045}jane.doe@example.com tail"
    %i[filtered strict].each do |mode|
      cleaned = clean(message, mode)
      refute_includes cleaned, "jane"
      assert cleaned.end_with?(" ...")
    end
  end

  def test_a_card_the_cap_cuts_through_is_still_filtered
    card = "4242 4242 4242 4242"
    %w[0 4 9 12].map(&:to_i).each do |past|
      message = "#{"x" * (4_096 - card.bytesize + past)} #{card} tail #{"y " * 600}"
      refute_includes filtered(message), "4242", "card ending #{past} bytes past the cap"
    end
  end

  def test_a_url_login_the_cap_cuts_through_is_dropped
    message = "#{"x " * 2_040}fetch https://#{"p" * 2_000}@example.com/a failed"
    cleaned = filtered(message)
    refute_includes cleaned, "https://p"
    assert cleaned.end_with?("fetch  ...")
  end

  def test_multibyte_text_at_the_cap_is_cut_on_a_word
    %i[filtered strict].each do |mode|
      word_across = "#{"é " * 1_365}x#{"é" * 600} done #{"z " * 600}"
      cleaned = clean(word_across, mode)
      assert cleaned.valid_encoding?
      assert cleaned.end_with?("é  ..."), cleaned[-12..]
    end
  end

  def test_deep_inspect_nesting_is_masked
    message = "#{"#<A x=" * 40}1#{">" * 40} after"
    assert_equal "#<?>", filtered(message)
  end

  def test_long_messages_are_cut
    %i[filtered strict].each do |mode|
      assert_operator clean("x " * 10_000, mode).bytesize, :<=, Flare::ErrorMessage::MAX_BYTES + 4
    end
  end

  private

  def filtered(message) = Flare::ErrorMessage.filtered(message)
  def strict(message) = Flare::ErrorMessage.strict(message)
  def clean(message, mode) = Flare::ErrorMessage.public_send(mode, message)
end
