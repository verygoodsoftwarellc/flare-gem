# frozen_string_literal: true

require "ipaddr"

require_relative "export_filter"
require_relative "sql_mask"
require_relative "utf8"

module Flare
  # The message of an error sample, cleaned one of two ways
  # (config.error_messages):
  #
  # :filtered (default) keeps the message and takes out what looks like a
  # secret or personal data: logins and filtered query values in URLs, auth
  # headers, pairs named in filter_parameters, emails, phone numbers, card
  # numbers, SSNs, public IPs, tokens, and quoted text with a space in it (a
  # name like 'Jane Smith'). Plain values like "HTTP 502" or 'Subscribe' stay.
  # A name that isn't quoted can still get through, as it can in other error
  # trackers.
  #
  # :strict keeps only plain words and code (constants, symbols, the missing
  # method's name) and masks every other token, so no value goes out.
  module ErrorMessage
    MAX_BYTES = 4_096
    MASK = "?"
    FILTERED = ExportFilter::FILTERED
    MODES = %i[filtered strict].freeze

    # An object's inspect output holds its data, so only its class is kept in
    # either mode: #<TCPSocket:0x0001> -> #<TCPSocket>.
    CONSTANT = /(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*/
    INSPECT = /#<(#{CONSTANT})[^>]*>/

    # A quote right after a letter is an apostrophe ("Couldn't"). One that
    # never closes (or was cut off) runs to the end; a lone backslash at the
    # end counts as part of it.
    QUOTED = /(?<!\w)(?:"(?:[^"\\]|\\.?)*+(?:"|\z)|'(?:[^'\\]|\\.?)*+(?:'|\z)|`(?:[^`\\]|\\.?)*+(?:`|\z))/m
    # Ruby before 3.4 quoted names `like_this'.
    LEGACY_QUOTED = /`[^`'\s]*'/

    # Strict: plain words are letters (with _ and inner apostrophes or
    # hyphens), plus sentence punctuation around them.
    PLAIN_WORD = /\A[\p{L}_]+(?:['’-][\p{L}_]+)*\z/
    CONSTANT_PATH = /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)+\z/
    SYMBOL = /\A:[A-Za-z_]\w*\z/
    KEPT_INSPECT = /\A#<#{CONSTANT}>\z/
    PUNCTUATION = /\A[^\p{L}\p{N}]+\z/
    LEADING = /\A[(\[{]*/
    TRAILING = /[.,;:!?)\]}]*\z/
    # Whatever follows "=": Postgres' "Key (email)=(jane smith)", "token = abc".
    # A parenthesized value runs to the last ")" in the message (the value can
    # hold one or span lines), or to the end.
    ASSIGNED = /(?<==)[ \t]*(?:#{QUOTED}[^\s,;)\]}]*|\((?m:.*)\)|\((?m:.*)|[^\s,;)\]}]+)/
    QUOTED_OR_ASSIGNED = /#{ASSIGNED}|#{QUOTED}/
    # The name NameError and NoMethodError give, when it reads as code.
    CODE_NAME = /\A(?:[A-Za-z_]\w*[?!=]?|#{CONSTANT})\z/

    # Filtered: Postgres puts a row's values in parentheses
    # ("Key (email)=(...)", "Failing row contains (...)"), and in the query
    # it quotes on a LINE line.
    ROW_VALUES = /(?:(?<=\)=)|(?<=Failing row contains ))\((?m:.*)\)/
    SQL_LINE = /^(LINE \d+: )(.*)$/
    JWT = /\beyJ[\w-]{4,}\.[\w-]{4,}\.[\w-]*/
    SECRET_PREFIX = /(?<![\w-])(?:(?:sk|pk|rk)_(?:live|test)_|gh[pousr]_|github_pat_|glpat-|xox[abposr]-|AKIA|ASIA)[\w-]{8,}/
    EMAIL = /[\w.+%-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/
    SSN = /(?<![\w-])\d{3}-\d{2}-\d{4}(?![\w-])/
    PHONE = /(?<![\w+])(?:\+\d{1,3}[ .-]?)?(?:\(\d{3}\)|\d{3})[ .-]\d{3}[ .-]\d{4}(?![\w-])|(?<![\w+])\+\d{10,15}(?!\w)/
    CARD = /(?<![\w-])\d(?:[ -]?\d){12,18}(?![\w-])/
    IPV4 = /(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.])/
    # A token is a long run of letters and digits that changes between upper,
    # lower and digit often, like 9f86d081884c7d65 or sk3Jx9Qm2Lp7Vt5RwB8n,
    # and unlike OAuth2AuthorizationCode.
    WORD_LIKE = /(?<![\w+=-])[\w+=-]{16,}(?![\w+=-])/
    RUN = /[A-Za-z0-9]{16,}/
    TOKEN_CHANGES = 0.4
    HEX_ADDRESS = /\A0x\h+\z/

    module_function

    # The message of an exception, cleaned the way mode says. An unknown mode
    # is treated as :strict.
    def from(exception, mode)
      message = exception.message
      return filtered(message) if mode.to_s == "filtered"

      name = code_name(exception)
      quoted = name && ["'#{name}'", "`#{name}'"].find { |candidate| message.include?(candidate) }
      return strict(message) unless quoted

      before, after = message.split(quoted, 2)
      "#{strict(before)}'#{name}'#{strict(after)}"
    end

    def filtered(message)
      text = capped(message).gsub(INSPECT, '#<\1>').gsub(ROW_VALUES, FILTERED)
      text = text.gsub(SQL_LINE) { "#{$1}#{SqlMask.mask($2)}" }
      text = ExportFilter.current.name(text)
      text = text.gsub(JWT, FILTERED).gsub(SECRET_PREFIX, FILTERED).gsub(EMAIL, FILTERED)
        .gsub(SSN, FILTERED).gsub(PHONE, FILTERED)
      text = text.gsub(CARD) { |found| luhn?(found.delete(" -")) ? FILTERED : found }
      text = text.gsub(IPV4) { |found| public_ip?(found) ? FILTERED : found }
      text = text.gsub(WORD_LIKE) { |found| token?(found) ? FILTERED : found }
      text.gsub(/#{LEGACY_QUOTED}|#{QUOTED}/) { |found| found.match?(/\s/) ? FILTERED : found }
    end

    def strict(message)
      text = capped(message).gsub(INSPECT, '#<\1>')
      text.gsub(QUOTED_OR_ASSIGNED, MASK).gsub(/\S+/) do |token|
        token.split(/(=)/).map { |part| part == "=" ? part : strict_word(part) }.join
      end
    end

    # A word with its punctuation: kept when plain, code or already masked.
    def strict_word(word)
      lead = word[LEADING]
      rest = word.delete_prefix(lead)
      trail = rest[TRAILING]
      core = rest.delete_suffix(trail)
      return word if core.empty? || core == MASK || kept_word?(core)

      "#{lead}#{MASK}#{trail}"
    end

    def kept_word?(core)
      [PLAIN_WORD, CONSTANT_PATH, SYMBOL, KEPT_INSPECT, PUNCTUATION].any? { |pattern| core.match?(pattern) }
    end

    def code_name(exception)
      return unless exception.is_a?(NameError)

      name = exception.name.to_s
      name if name.match?(CODE_NAME)
    rescue StandardError
      nil
    end

    def capped(message)
      text = UTF8.scrub(message.to_s)
      return text if text.bytesize <= MAX_BYTES

      "#{text.byteslice(0, MAX_BYTES).scrub("")} ..."
    end

    def luhn?(digits)
      sum = digits.reverse.each_char.with_index.sum do |char, index|
        digit = char.to_i
        next digit if index.even?

        digit * 2 > 9 ? digit * 2 - 9 : digit * 2
      end
      (sum % 10).zero?
    end

    def public_ip?(text)
      return false unless text.split(".").all? { |part| part.to_i <= 255 }

      address = IPAddr.new(text)
      !(address.private? || address.loopback? || address.link_local?)
    rescue IPAddr::Error
      false
    end

    def token?(word)
      return false if word.match?(HEX_ADDRESS)

      word.scan(RUN).any? do |run|
        next false unless run.match?(/\d/) && run.match?(/[A-Za-z]/)

        kinds = run.each_char.map { |char| char.match?(/\d/) ? 0 : (char.match?(/[A-Z]/) ? 1 : 2) }
        changes = kinds.each_cons(2).count { |a, b| a != b }
        changes >= (run.length - 1) * TOKEN_CHANGES
      end
    end
  end
end
