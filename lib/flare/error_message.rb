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
    # A long message is cleaned a little past the cap, so a value the cap cuts
    # through is still whole when the filters see it. See bounded.
    SLACK_BYTES = 1_024
    MASK = SqlMask::PLACEHOLDER
    FILTERED = ExportFilter::FILTERED

    # An object's inspect output holds its data, so only its class is kept in
    # either mode: #<TCPSocket:0x0001> -> #<TCPSocket>. Nested ones collapse
    # from the inside out, a ">" inside a quoted value doesn't end one, and
    # one that never closes runs to the end.
    CONSTANT = /(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*/
    INNER_INSPECT = /#<(?:struct )?(#{CONSTANT})?(?:"(?:[^"\\]|\\.)*+"|'(?:[^'\\]|\\.)*+'|(?!#<)[^>])*+(?:>|\z)/m
    INSPECT_OPEN = "\u0001"
    INSPECT_CLOSE = "\u0002"
    # Nesting deeper than this masks the rest of the message.
    MAX_INSPECT_DEPTH = 16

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
    # The name NameError and NoMethodError give, when it reads as code, and
    # the words Ruby puts before it.
    NAME_PREFIX = /\A(?:undefined (?:local variable or )?method|(?:private|protected) method|super: no superclass method) /
    CODE_NAME = /\A(?:[A-Za-z_]\w*[?!=]?|#{CONSTANT})\z/
    MAX_CODE_NAME = 100

    # Filtered: Postgres puts a row's values in parentheses
    # ("Key (email)=(...)", "Failing row contains (...)"), and in the query
    # it quotes on a LINE line.
    # A row cut off by the length cap runs to the end.
    ROW_VALUES = /(?:(?<=\)=)|(?<=Failing row contains ))\((?:(?m:.*)\)|(?m:.*))/
    SQL_LINE = /^(LINE \d+: )(.*)$/
    JWT = /\beyJ[\w-]{4,}\.[\w-]{4,}\.[\w-]*/
    SECRET_PREFIX = /(?<![\w-])(?:(?:sk|pk|rk)_(?:live|test)_|gh[pousr]_|github_pat_|glpat-|xox[abposr]-|AKIA|ASIA)[\w-]{8,}/
    EMAIL = /(?<![\w.+%-])[\w.+%-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/
    SSN = /(?<![\w-])\d{3}-\d{2}-\d{4}(?![\w-])/
    PHONE = /(?<![\w+])(?:\+\d{1,3}[ .-]?)?(?:\(\d{3}\)|\d{3})[ .-]\d{3}[ .-]\d{4}(?![\w-])|(?<![\w+])\+\d{10,15}(?!\w)/
    # A run of digits that may hold a card number, maybe next to an expiry or
    # another group. See card?.
    CARD = /(?<![\w-])\d(?:[ -]?\d){12,30}(?![\w-])/
    IPV4 = /(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?!\w|\.\d)/
    # A run of hex groups that may be an address with a port or a colon after
    # it, which only parsing can tell apart. See filter_ipv6.
    IPV6 = /(?<![\w:.])(?=[\h:]*\d)(?:\h{0,4}:){2}[\h:]*(?:(?<=:)|(?!\w))/
    # Global unicast, and NAT64, which wraps a public IPv4 address.
    PUBLIC_IPV6 = [IPAddr.new("2000::/3"), IPAddr.new("64:ff9b::/96")].freeze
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
      message = utf8(exception.message.to_s)
      return filtered(message) if mode == :filtered

      name = code_name(exception)
      prefix = name && message[NAME_PREFIX]
      quoted = prefix && ["'#{name}'", "`#{name}'"].find { |candidate| message[prefix.length, candidate.length] == candidate }
      return strict(message) unless quoted

      "#{prefix}'#{name}'#{strict(message[(prefix.length + quoted.length)..])}"
    end

    # A message in another encoding (a Latin-1 database error, a CSV read as
    # Windows-1252) is converted, so the UTF-8 patterns here can match it.
    # Only the part bounded reads is converted. Ruby cuts stateful encodings
    # (ISO-2022-JP, UTF-7) by byte, where a cut can't be judged, and a message
    # that can't be converted can't be cleaned, so none of those goes.
    def utf8(message)
      return MASK if message.encoding.dummy?
      return UTF8.scrub(message) if message.ascii_only? || !message.valid_encoding? || [Encoding::UTF_8, Encoding::BINARY].include?(message.encoding)

      message[0, MAX_BYTES + SLACK_BYTES].encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    rescue EncodingError
      MASK
    end

    def filtered(message)
      bounded(message) { |text| filter(text) }
    end

    def strict(message)
      bounded(message) do |text|
        text.gsub(QUOTED_OR_ASSIGNED, MASK).gsub(/\S+/) do |token|
          token.split(/(=)/).map { |part| part == "=" ? part : strict_word(part) }.join
        end
      end
    end

    def filter(text)
      text = text.gsub(ROW_VALUES, FILTERED)
      text = text.gsub(SQL_LINE) { "#{$1}#{SqlMask.mask($2)}" }
      text = ExportFilter.current.name(text)
      text = text.gsub(JWT, FILTERED).gsub(SECRET_PREFIX, FILTERED)
      # One email right after another ("a@b.co+jane@x.com") is only found once
      # the first is gone.
      text = text.gsub(EMAIL, FILTERED) while text.match?(EMAIL)
      text = text.gsub(SSN, FILTERED).gsub(PHONE, FILTERED)
      text = text.gsub(CARD) { |found| card?(found) ? FILTERED : found }
      text = text.gsub(IPV4) { |found| public_ip?(found) ? FILTERED : found }
      text = text.gsub(IPV6) { |found| filter_ipv6(found) }
      text = text.gsub(WORD_LIKE) { |found| token?(found) ? FILTERED : found }
      text.gsub(ANY_QUOTED) { |found| found.match?(/[[:space:]]/) ? FILTERED : found }
    end

    # A word with its punctuation: kept when plain, code or already masked.
    def strict_word(word)
      lead = word[LEADING]
      rest = word.delete_prefix(lead)
      trail = rest[TRAILING]
      core = rest.delete_suffix(trail)
      return word if core.empty? || core == MASK || (KEPT_WORDS.any? { |pattern| core.match?(pattern) } && !secret?(core))

      "#{lead}#{MASK}#{trail}"
    end

    def code_name(exception)
      return unless exception.is_a?(NameError)

      # A name can come from input (send(params[:x])), so one that looks like
      # a secret is masked like any other value.
      name = exception.name.to_s
      name if name.length <= MAX_CODE_NAME && name.match?(CODE_NAME) && !secret?(name)
    rescue StandardError
      nil
    end

    # Yields the message with inspect output cut down to its class, and caps
    # what the block returns. A long message is cleaned up to SLACK_BYTES past
    # the cap, so a value the cap cuts through is cleaned whole. Then the tail
    # of that slice that came through unchanged is dropped: it may end in half
    # a value no filter recognized. What's left is all cleaned text, so it can
    # be cut anywhere.
    def bounded(message)
      text = UTF8.scrub(message.to_s)
      return yield(collapse_inspect(text)) if text.bytesize <= MAX_BYTES

      slice = text.byteslice(0, MAX_BYTES + SLACK_BYTES).scrub("")
      tail = slice.byteslice(MAX_BYTES, SLACK_BYTES).scrub("")
      out = yield(collapse_inspect(slice))
      cut = out.bytesize - common_suffix_bytes(out, tail)
      # A word that runs on into the unchanged tail was judged on a part
      # (a URL whose "@" is further on), so it goes.
      if cut.positive? && cut < out.bytesize && !space_byte?(out.getbyte(cut)) && !space_byte?(out.getbyte(cut - 1))
        cut -= 1 while cut.positive? && !space_byte?(out.getbyte(cut - 1))
      end
      out = out.byteslice(0, cut).scrub("")
      out = out.byteslice(0, MAX_BYTES).scrub("") if out.bytesize > MAX_BYTES
      "#{out}#{SqlMask::TRUNCATED}"
    end

    SPACE_BYTES = " \t\n\v\f\r".bytes.freeze

    def space_byte?(byte)
      SPACE_BYTES.include?(byte)
    end

    def common_suffix_bytes(a, b)
      count = 0
      count += 1 while count < a.bytesize && count < b.bytesize && a.getbyte(-1 - count) == b.getbyte(-1 - count)
      count
    end

    def collapse_inspect(text)
      text = text.delete(INSPECT_OPEN + INSPECT_CLOSE)
      MAX_INSPECT_DEPTH.times do
        collapsed = text.gsub(INNER_INSPECT) { "#{INSPECT_OPEN}#{$1 || MASK}#{INSPECT_CLOSE}" }
        break if collapsed == text

        text = collapsed
      end
      text = text.sub(/#<(?m:.*)/, "#<#{MASK}>") if text.match?(INNER_INSPECT)
      text.gsub(INSPECT_OPEN, "#<").gsub(INSPECT_CLOSE, ">")
    end

    def secret?(word)
      word.match?(SECRET_PREFIX) || token?(word)
    end

    # Digit groups next to a card number ("4242 4242 4242 4242 12/29") would
    # spoil the check, so every run of whole groups is tried.
    def card?(found)
      groups = found.split(/[ -]/)
      (0...groups.size).any? do |first|
        digits = +""
        groups[first..].any? do |group|
          digits << group
          break false if digits.length > 19

          digits.length >= 13 && luhn?(digits)
        end
      end
    end

    LUHN_DOUBLED = [0, 2, 4, 6, 8, 1, 3, 5, 7, 9].freeze

    def luhn?(digits)
      sum = digits.reverse.each_char.with_index.sum { |char, index| index.even? ? char.to_i : LUHN_DOUBLED[char.to_i] }
      (sum % 10).zero?
    end

    def filter_ipv6(run)
      address = [run, run.chomp(":"), run.sub(/:\d{1,5}:*\z/, "")].find { |candidate| public_ip?(candidate) }
      address ? run.sub(address, FILTERED) : run
    end

    def public_ip?(text)
      address = IPAddr.new(text)
      address = address.native if address.ipv4_mapped?
      return PUBLIC_IPV6.any? { |range| range.include?(address) } if address.ipv6?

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
