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
    MASK = SqlMask::PLACEHOLDER
    FILTERED = ExportFilter::FILTERED

    # An object's inspect output holds its data, so only its class is kept in
    # either mode: #<TCPSocket:0x0001> -> #<TCPSocket>. A ">" inside a quoted
    # value doesn't end it, and one that never closes runs to the end.
    CONSTANT = /(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*/
    INSPECT = /#<(#{CONSTANT})(?:"(?:[^"\\]|\\.)*+"|'(?:[^'\\]|\\.)*+'|[^>])*+(?:>|\z)/m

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
    QUOTED_OR_ASSIGNED = /#{ASSIGNED}|#{LEGACY_QUOTED}|#{QUOTED}/
    ANY_QUOTED = /#{LEGACY_QUOTED}|#{QUOTED}/
    KEPT_WORDS = [PLAIN_WORD, CONSTANT_PATH, SYMBOL, KEPT_INSPECT, PUNCTUATION].freeze
    # The name NameError and NoMethodError give, when it reads as code.
    CODE_NAME = /\A(?:[A-Za-z_]\w*[?!=]?|#{CONSTANT})\z/
    MAX_CODE_NAME = 100

    # Filtered: Postgres puts a row's values in parentheses
    # ("Key (email)=(...)", "Failing row contains (...)"), and in the query
    # it quotes on a LINE line.
    ROW_VALUES = /(?:(?<=\)=)|(?<=Failing row contains ))\((?m:.*)\)/
    SQL_LINE = /^(LINE \d+: )(.*)$/
    JWT = /\beyJ[\w-]{4,}\.[\w-]{4,}\.[\w-]*/
    SECRET_PREFIX = /(?<![\w-])(?:(?:sk|pk|rk)_(?:live|test)_|gh[pousr]_|github_pat_|glpat-|xox[abposr]-|AKIA|ASIA)[\w-]{8,}/
    EMAIL = /(?<![\w.+%-])[\w.+%-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/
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

    # The message of an exception, cleaned the way mode says. Anything but
    # :filtered is treated as :strict.
    def from(exception, mode)
      message = exception.message
      return filtered(message) if mode == :filtered

      name = code_name(exception)
      quoted = name && ["'#{name}'", "`#{name}'"].find { |candidate| message.include?(candidate) }
      return strict(message) unless quoted

      before, after = message.split(quoted, 2)
      "#{strict(before)}'#{name}'#{strict(after)}"
    end

    def filtered(message)
      text = prepared(message).gsub(ROW_VALUES, FILTERED)
      text = text.gsub(SQL_LINE) { "#{$1}#{SqlMask.mask($2)}" }
      text = ExportFilter.current.name(text)
      text = text.gsub(JWT, FILTERED).gsub(SECRET_PREFIX, FILTERED).gsub(EMAIL, FILTERED)
        .gsub(SSN, FILTERED).gsub(PHONE, FILTERED)
      text = text.gsub(CARD) { |found| luhn?(found.delete(" -")) ? FILTERED : found }
      text = text.gsub(IPV4) { |found| public_ip?(found) ? FILTERED : found }
      text = text.gsub(WORD_LIKE) { |found| token?(found) ? FILTERED : found }
      text.gsub(ANY_QUOTED) { |found| found.match?(/\s/) ? FILTERED : found }
    end

    def strict(message)
      prepared(message).gsub(QUOTED_OR_ASSIGNED, MASK).gsub(/\S+/) do |token|
        token.split(/(=)/).map { |part| part == "=" ? part : strict_word(part) }.join
      end
    end

    # A word with its punctuation: kept when plain, code or already masked.
    def strict_word(word)
      lead = word[LEADING]
      rest = word.delete_prefix(lead)
      trail = rest[TRAILING]
      core = rest.delete_suffix(trail)
      return word if core.empty? || core == MASK || KEPT_WORDS.any? { |pattern| core.match?(pattern) }

      "#{lead}#{MASK}#{trail}"
    end

    def code_name(exception)
      return unless exception.is_a?(NameError)

      # A name can come from input (send(params[:x])), so one that looks like
      # a secret is masked like any other value.
      name = exception.name.to_s
      name if name.length <= MAX_CODE_NAME && name.match?(CODE_NAME) && !name.match?(SECRET_PREFIX) && !token?(name)
    rescue StandardError
      nil
    end

    # Capped, with inspect output cut down to its class.
    def prepared(message)
      text = UTF8.scrub(message.to_s)
      text = "#{text.byteslice(0, MAX_BYTES).scrub("")}#{SqlMask::TRUNCATED}" if text.bytesize > MAX_BYTES
      text.gsub(INSPECT, '#<\1>')
    end

    LUHN_DOUBLED = [0, 2, 4, 6, 8, 1, 3, 5, 7, 9].freeze

    def luhn?(digits)
      sum = digits.reverse.each_char.with_index.sum { |char, index| index.even? ? char.to_i : LUHN_DOUBLED[char.to_i] }
      (sum % 10).zero?
    end

    def public_ip?(text)
      address = IPAddr.new(text)
      !(address.private? || address.loopback? || address.link_local?)
    rescue IPAddr::Error
      false
    end

    def token?(word)
      return false if word.match?(HEX_ADDRESS)

      word.scan(RUN).any? do |run|
        next false unless run.match?(/\d/) && run.match?(/[A-Za-z]/)

        changes = run.scan(/\d+|[A-Z]+|[a-z]+/).size - 1
        changes >= (run.length - 1) * TOKEN_CHANGES
      end
    end
  end
end
