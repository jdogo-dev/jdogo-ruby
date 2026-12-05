# frozen_string_literal: true

module JDogo
  # Text rules shared by the encoders. Column choices count UTF-16 code units and classify one unit at
  # a time, as Java and TypeScript strings do (spec 2.3 rule 2.5): a character outside the Basic
  # Multilingual Plane is two units, neither of them a letter, digit or space.
  #
  # @api private
  module Text
    module_function

    UTF8 = Encoding::UTF_8
    REPLACEMENT = "\uFFFD"

    # valid_text returns s as valid UTF-8: invalid bytes become U+FFFD, as the other SDKs do, since
    # JDogo text is UTF-8 (spec 2.1 section 4). A valid UTF-8 string is returned as it is.
    def valid_text(s)
      enc = s.encoding
      if enc == UTF8
        return s if s.valid_encoding?

        return s.scrub(REPLACEMENT)
      end
      if enc == Encoding::BINARY || enc == Encoding::US_ASCII
        t = s.dup.force_encoding(UTF8)
        return t.valid_encoding? ? t : t.scrub(REPLACEMENT)
      end
      s.encode(UTF8, invalid: :replace, undef: :replace, replace: REPLACEMENT)
    end

    # len16 is the length of s in UTF-16 code units.
    def len16(s)
      return s.bytesize if s.ascii_only?

      s.length + s.b.count(ASTRAL_LEADS) # a 4-byte UTF-8 sequence is two UTF-16 units
    end

    ASTRAL_LEADS = "\xF0-\xF4".b.freeze

    # units returns the UTF-16 code units of s.
    def units(s)
      return s.bytes if s.ascii_only?

      s.encode(Encoding::UTF_16LE).unpack("v*")
    end

    # from_units turns UTF-16 code units back into a UTF-8 string.
    def from_units(us)
      return us.pack("C*").force_encoding(UTF8) if us.all? { |u| u < 0x80 }

      us.pack("v*").force_encoding(Encoding::UTF_16LE)
        .encode(UTF8, invalid: :replace, undef: :replace, replace: REPLACEMENT)
    end

    # ---------------------------------------------------------------- character classes

    LETTER = 1
    DIGIT = 2
    SPACE = 4
    LETTER_RE = /\A\p{L}\z/
    DIGIT_RE = /\A\p{Nd}\z/
    SPACE_RE = /\A[\p{Zs}\p{Zl}\p{Zp}]\z/
    CLASSES = Array.new(0x10000)

    def compute_class(u)
      return 0 if u >= 0xD800 && u <= 0xDFFF

      ch = u.chr(UTF8)
      m = 0
      m |= LETTER if LETTER_RE.match?(ch)
      m |= DIGIT if DIGIT_RE.match?(ch)
      case u
      when 0x09..0x0D, 0x1C..0x1F then m |= SPACE
      when 0x00A0, 0x2007, 0x202F then nil # non-breaking spaces are not whitespace in Java
      else m |= SPACE if SPACE_RE.match?(ch)
      end
      m
    end

    # char_class: Java's Character.isLetter (1), isDigit (2) and isWhitespace (4) for one UTF-16 unit,
    # as a bit mask. A code point outside the BMP is none of them.
    def char_class(u)
      return 0 if u > 0xFFFF

      CLASSES[u] || (CLASSES[u] = compute_class(u))
    end

    (0..0x7F).each { |u| CLASSES[u] = compute_class(u) }

    def letter?(u) = char_class(u).anybits?(LETTER)
    def digit?(u) = char_class(u).anybits?(DIGIT)
    def letter_or_digit?(u) = char_class(u).anybits?(LETTER | DIGIT)

    # ---------------------------------------------------------------- quoting

    RAW_UNSAFE = /[,\[\]{}"\\;\x00-\x1f]/
    RAW_UNSAFE_WRAP = /[,\[\]{}"\\;()\x00-\x1f]/
    AFFIX_UNSAFE = /[,\[\]{}"\\;+$^\x00-\x1f]/
    KEY_UNSAFE = /[,\[\]{}()"\\;=:@?+^$\x00-\x1f]/
    NUMERIC = /\A-?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/
    SPECIAL_TOKENS = %w[~ ^ true false null].freeze

    # edge_space?: a leading or trailing space or tab, which readers would drop around bare text.
    def edge_space?(s)
      a = s.getbyte(0)
      b = s.getbyte(s.bytesize - 1)
      a == 32 || a == 9 || b == 32 || b == 9
    end

    # needs_quote_raw?: whether a dictionary entry, affix or row key must be quoted. An affix (prefix
    # true) with '+', '$' or '^' is quoted too, since the header reads a prefix up to '$' and a suffix
    # up to '^'.
    def needs_quote_raw?(s, in_wrap, prefix: false)
      return true if s.empty? || edge_space?(s)

      re = if prefix
             AFFIX_UNSAFE
           else
             (in_wrap ? RAW_UNSAFE_WRAP : RAW_UNSAFE)
           end
      re.match?(s)
    end

    # needs_quote_value?: whether a string value must be quoted so it reads back as the same string.
    def needs_quote_value?(s, in_wrap, top)
      return true if s.empty? || edge_space?(s)
      # '@' starts a document; spec 2.3.1 rule 7.3: readers drop a leading U+FEFF and take '!JDOGO/' for typed JDogo
      return true if top && (s.getbyte(0) == 64 || s.start_with?("\uFEFF", "!JDOGO/"))
      return true if (in_wrap ? RAW_UNSAFE_WRAP : RAW_UNSAFE).match?(s)
      return true if SPECIAL_TOKENS.include?(s)

      looks_numeric?(s)
    end

    # looks_numeric?: '-'?, ASCII digits, optional '.digits', at least one digit, optional exponent
    # (Java DocEscaper.looksNumeric). '.5' and '007' are numbers.
    def looks_numeric?(s) = NUMERIC.match?(s)

    QUOTE_RE = /["\\\x00-\x1f]/
    QUOTE_MAP = (0..0x1f).to_h { |c| [c.chr, format("\\u%04x", c)] }.merge(
      '"' => '\\"', "\\" => "\\\\", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\b" => "\\b", "\f" => "\\f"
    ).freeze

    # quote writes s as a JSON string literal: '\b' and '\f' by name, other control characters as
    # lowercase '\u00xx', everything else as it is (spec 2.3 rule 1.4).
    def quote(s)
      return "\"#{s}\"" unless QUOTE_RE.match?(s)

      "\"#{s.gsub(QUOTE_RE, QUOTE_MAP)}\""
    end

    def write_raw_string(s, in_wrap) = needs_quote_raw?(s, in_wrap) ? quote(s) : s
    def write_string(s, in_wrap, top) = needs_quote_value?(s, in_wrap, top) ? quote(s) : s
    def write_affix(s) = needs_quote_raw?(s, false, prefix: true) ? quote(s) : s

    def write_key(k)
      return quote(k) if k.empty? || edge_space?(k) || KEY_UNSAFE.match?(k)

      k
    end

    # ---------------------------------------------------------------- token estimate

    # token_estimate is the Java codec's calibrated token estimate over UTF-16 units: a run of ASCII
    # digits costs 1 per 3, a run of letters 1 per 4 (at least 1), whitespace nothing, any other unit 1;
    # a non-empty value costs at least 1 in all.
    def token_estimate(s)
      return 0 if s.empty?

      cps = s.codepoints
      n = cps.size
      tokens = 0
      i = 0
      while i < n
        c = cps[i]
        if c >= 48 && c <= 57
          j = i + 1
          j += 1 while j < n && cps[j] >= 48 && cps[j] <= 57
          tokens += (j - i + 2) / 3
          i = j
        elsif c > 0xFFFF # two surrogate units: two symbols
          tokens += 2
          i += 1
        else
          cl = char_class(c)
          if cl.anybits?(LETTER)
            j = i + 1
            j += 1 while j < n && char_class(cps[j]).anybits?(LETTER)
            run = (j - i + 2) / 4
            tokens += run < 1 ? 1 : run
            i = j
          else
            tokens += 1 unless cl.anybits?(SPACE)
            i += 1
          end
        end
      end
      tokens < 1 ? 1 : tokens # as Java: a non-empty value costs at least one token (a lone space too)
    end

    # ---------------------------------------------------------------- affixes

    BOUNDARY = "_-:/.@#".bytes.freeze

    def boundary?(u) = u < 0x80 && BOUNDARY.include?(u)

    # snap_prefix is the Java codec's snapPrefix: the common prefix of every value, cut after its last
    # separator, or after a letter that every value follows with a digit ('ORD-' in 'ORD-1', 'v' in
    # 'v12').
    def snap_prefix(strs)
      return "" if strs.empty?

      us = strs.map { |s| units(s) }
      lcp = us[0]
      us.drop(1).each do |s|
        k = 0
        m = [lcp.size, s.size].min
        k += 1 while k < m && lcp[k] == s[k]
        return "" if k.zero?

        lcp = lcp[0, k]
      end
      best = 0
      lcp.each_with_index do |c, i|
        if boundary?(c)
          best = i + 1
        elsif letter?(c) && us.all? { |s| s.size > i + 1 && digit?(s[i + 1]) }
          best = i + 1
        end
      end
      best -= 1 if best.positive? && lcp[best - 1] >= 0xD800 && lcp[best - 1] <= 0xDBFF # never split a pair
      from_units(lcp[0, best])
    end

    # snap_suffix is the Java codec's snapSuffix: the longest common suffix after the prefix, cut so that
    # it starts at a separator ('@company.internal', '/END'), never inside a word or number. pfx_len is
    # in UTF-16 units.
    def snap_suffix(strs, pfx_len)
      return "" if strs.empty?

      first = units(strs[0])
      return "" if first.size <= pfx_len

      s0 = first[pfx_len..]
      common = s0.size
      strs.drop(1).each do |v|
        u = units(v)
        return "" if u.size <= pfx_len

        cur = u[pfx_len..]
        k = 0
        m = [common, cur.size].min
        k += 1 while k < m && s0[s0.size - 1 - k] == cur[cur.size - 1 - k]
        common = k
        return "" if common.zero?
      end
      tail = s0[(s0.size - common)..]
      tail.each_with_index { |c, i| return from_units(tail[i..]) if boundary?(c) }
      ""
    end

    # strip_affix removes a prefix and suffix (counted in UTF-16 units) from s; nil when they overlap.
    def strip_affix(s, pfx, sfx)
      if s.ascii_only? && pfx.ascii_only? && sfx.ascii_only?
        len = s.bytesize - pfx.bytesize - sfx.bytesize
        return len.negative? ? nil : s.byteslice(pfx.bytesize, len)
      end
      u = units(s)
      start = len16(pfx)
      stop = u.size - len16(sfx)
      return nil if start > stop

      from_units(u[start...stop])
    end

    # middle: s without a prefix and suffix that it is known to have (byte lengths, as Go slices).
    def middle(s, pfx, sfx)
      s.byteslice(pfx.bytesize, s.bytesize - pfx.bytesize - sfx.bytesize)
    end
  end
end
