# frozen_string_literal: true

require "strscan"

module JDogo
  # The document reader. It works on byte offsets: every structural character is ASCII, so tokens
  # always start and end on character boundaries.
  #
  # @api private
  class Decoder
    ABSENT = Shared::ABSENT

    COMMA = 44
    NL = 10
    CR = 13
    SP = 32
    TAB = 9
    QUOTE = 34
    BACKSLASH = 92
    LBRACKET = 91
    RBRACKET = 93
    LBRACE = 123
    RBRACE = 125
    LPAREN = 40
    RPAREN = 41
    COLON = 58
    SEMI = 59
    TILDE = 126
    CARET = 94
    AT = 64
    EQ = 61
    QMARK = 63
    PLUS = 43
    DOLLAR = 36

    TOKEN = /[^,\n\r\[\]{}:;]*/
    TOKEN_WRAP = /[^,\n\r\[\]{}:;()]*/
    VALUE_TOKEN = /[^,\n\r\]};]*/
    VALUE_TOKEN_WRAP = /[^,\n\r\]};)]*/
    SPEC_NAME = /[^{\[?=@+^$,}\n\r]*/
    PREFIX_TEXT = /[^+,}\n\r;$]*/
    SUFFIX_TEXT = /[^+,}\n\r;^]*/
    KEY_TEXT = /[^:]*/
    QUOTE_STOP = /["\\]/
    HEX_BYTES = "0123456789abcdefABCDEF".bytes.freeze
    DIGITS = /\A[0-9]+\z/
    ESCAPES = { QUOTE => '"', BACKSLASH => "\\", 47 => "/", 98 => "\b", 102 => "\f", 110 => "\n",
                114 => "\r", 116 => "\t" }.freeze

    # decode reads a document (any JSON text is one). Empty or whitespace-only text reads as nil.
    def self.decode(text, max_depth, max_collection, max_expansion = MAX_EXPANSION)
      text = Text.valid_text(text)
      text = text.byteslice(3, text.bytesize - 3) if text.start_with?("\uFEFF") # not part of the document
      s = text.end_with?("\n", "\r") ? text.sub(/[\r\n]+\z/, "") : text
      return nil if s.match?(/\A[ \t\r\n]*\z/)

      new(s, max_depth, max_collection, max_expansion).document
    end

    def initialize(s, max_depth, max_collection, max_expansion = MAX_EXPANSION)
      @s = s
      @n = s.bytesize
      @p = 0
      @ss = StringScanner.new(s)
      @depth = 0
      @max_depth = max_depth
      @max_collection = max_collection
      @max_expansion = max_expansion
      @expansion = 0
    end

    # copy counts a copied value (spec 2.3.2 rule 8.1) and fails past the expansion limit (rule 8.2).
    def copy(size)
      @expansion += size
      return if @expansion <= @max_expansion

      raise LimitError, "Maximum expansion exceeded: more than #{@max_expansion} characters copied by " \
                        "constants, dictionaries, prefixes, suffixes and '^' cells"
    end

    # written_size is the byte length of @s[start, finish) without the spaces and tabs at its end
    # (rule 8.1: the text as written).
    def written_size(start, finish)
      finish -= 1 while finish > start && ((c = @s.getbyte(finish - 1)) == SP || c == TAB)
      finish - start
    end

    # ---------------------------------------------------------------- cursor

    def eof? = @p >= @n
    def peek = @s.getbyte(@p)
    def at?(ch) = @s.getbyte(@p) == ch

    def fail!(msg)
      raise ParseError.new(@p, msg)
    end

    def expect(ch)
      @p += 1 if ch == NL && @s.getbyte(@p) == CR && @s.getbyte(@p + 1) == NL # Windows line endings
      fail!("expected '#{ch.chr}'") unless at?(ch)
      @p += 1
    end

    def enter
      @depth += 1
      return if @depth <= @max_depth

      raise LimitError, "Maximum deserialization depth exceeded: #{@depth} > #{@max_depth}"
    end

    def leave
      @depth -= 1
    end

    def check_size(n)
      raise LimitError, "Maximum collection size exceeded" if n >= @max_collection
    end

    # skip_ws skips spaces and tabs, and line breaks too when newlines (inside brackets), as JSON does.
    def skip_ws(newlines)
      while @p < @n
        ch = @s.getbyte(@p)
        break unless ch == SP || ch == TAB || (newlines && (ch == NL || ch == CR))

        @p += 1
      end
    end

    # scan_span moves past the longest run matching re (a negated class) and returns its start.
    def scan_span(re)
      start = @p
      @ss.pos = @p
      @p += @ss.skip(re)
      start
    end

    # trimmed returns the text from start to the cursor without trailing spaces and tabs.
    def trimmed(start)
      stop = @p
      stop -= 1 while stop > start && ((c = @s.getbyte(stop - 1)) == SP || c == TAB)
      @s.byteslice(start, stop - start)
    end

    # ---------------------------------------------------------------- tokens

    def parse_quoted
      expect(QUOTE)
      out = +""
      loop do
        @ss.pos = @p
        len = @ss.skip_until(QUOTE_STOP)
        unless len
          @p = @n
          fail!("unterminated quoted string")
        end
        out << @s.byteslice(@p, len - 1) if len > 1 # raw control characters are allowed, as in Java
        @p += len
        return out if @s.getbyte(@p - 1) == QUOTE

        fail!("unterminated string escape") if eof?
        esc = @s.getbyte(@p)
        @p += 1
        if esc == 117 # 'u'
          out << unicode_escape
        elsif (r = ESCAPES[esc])
          out << r
        else
          fail!("invalid escape \\#{esc < 128 ? esc.chr : format('x%02x', esc)}") # only JSON escapes
        end
      end
    end

    # unicode_escape reads the 4 hex digits after '\u', joining a surrogate pair. A lone surrogate,
    # which valid UTF-8 cannot hold, becomes U+FFFD.
    def unicode_escape
      r = hex4
      if r >= 0xD800 && r < 0xDC00 && @s.getbyte(@p) == BACKSLASH && @s.getbyte(@p + 1) == 117
        save = @p
        @p += 2
        lo = hex4
        return (0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)).chr(Text::UTF8) if lo >= 0xDC00 && lo <= 0xDFFF

        @p = save
      end
      return Text::REPLACEMENT if r >= 0xD800 && r <= 0xDFFF

      r.chr(Text::UTF8)
    end

    def hex4
      fail!("invalid unicode escape") unless @p + 4 <= @n && (0..3).all? { |i| HEX_BYTES.include?(@s.getbyte(@p + i)) }
      @p += 4
      @s.byteslice(@p - 4, 4).to_i(16)
    end

    # parse_token reads up to a structural character (a dictionary index or difference cell).
    def parse_token(in_wrap) = trimmed(scan_span(in_wrap ? TOKEN_WRAP : TOKEN))

    # parse_value_token reads a bare value: it runs to the next ',', ']', '}', ';' or line end (and ')'
    # inside a wrap), as in Java; ':' and brackets inside it are text (timestamps, URLs).
    def parse_value_token(in_wrap) = trimmed(scan_span(in_wrap ? VALUE_TOKEN_WRAP : VALUE_TOKEN))

    def ends_value?(ch, in_wrap)
      ch == COMMA || ch == NL || ch == CR || ch == RBRACKET || ch == RBRACE || ch == SEMI ||
        (in_wrap && ch == RPAREN)
    end

    # ---------------------------------------------------------------- inline values

    # parse_value reads one value with the whitespace around it skipped (line breaks too when newlines).
    def parse_value(in_wrap, newlines)
      skip_ws(newlines)
      v = parse_value_raw(in_wrap)
      skip_ws(newlines) unless ABSENT.equal?(v)
      v
    end

    def parse_value_raw(in_wrap)
      return ABSENT if eof? || ends_value?(peek, in_wrap)

      case peek
      when QUOTE then parse_quoted
      when LBRACKET then parse_list(in_wrap)
      when LBRACE then parse_object(in_wrap)
      else scalar(parse_value_token(in_wrap))
      end
    end

    def parse_list(in_wrap)
      enter
      @p += 1
      list = []
      skip_ws(true)
      while !eof? && peek != RBRACKET
        check_size(list.size)
        v = parse_value_raw(in_wrap)
        fail!("empty array element") if ABSENT.equal?(v) # as Java: never invent a null
        list << v
        skip_ws(true)
        break unless at?(SEMI) || at?(COMMA)

        @p += 1
        skip_ws(true)
        fail!("empty array element") if at?(RBRACKET) # a trailing comma, as Java rejects it
      end
      expect(RBRACKET)
      leave
      list
    end

    def parse_object(in_wrap)
      enter
      @p += 1
      obj = {}
      skip_ws(true)
      while !eof? && peek != RBRACE
        if peek == QUOTE
          key = parse_quoted
          skip_ws(true)
        else
          start = scan_span(KEY_TEXT) # as Java: an unquoted key runs to the ':'
          stop = @p
          stop -= 1 while stop > start && [SP, TAB, CR, NL].include?(@s.getbyte(stop - 1))
          key = @s.byteslice(start, stop - start)
        end
        expect(COLON)
        skip_ws(true)
        v = parse_value_raw(in_wrap)
        fail!("empty object value") if ABSENT.equal?(v) # as Java: never invent a null
        obj[key] = v
        skip_ws(true)
        break unless at?(COMMA)

        @p += 1
        skip_ws(true)
        fail!("trailing comma in object") if at?(RBRACE)
      end
      expect(RBRACE)
      leave
      obj
    end

    # scalar reads a bare token: '~' and 'null' are null, 'true' and 'false' booleans, a number (spec
    # 2.1 rule 5) an Integer or Float, and anything else text.
    def scalar(tok)
      case tok
      when "~", "null" then nil
      when "true" then true
      when "false" then false
      else Text.looks_numeric?(tok) ? number(tok) : tok
      end
    end

    def number(tok)
      return Integer(tok, 10) if Num::INTEGER_TOKEN.match?(tok)

      # too large for a 64-bit float: an error, not Infinity (spec 2.1 rule 5.5)
      Num.parse_float(tok) || fail!("number out of range: #{tok[0, 40]}")
    rescue ArgumentError
      fail!("invalid number: #{tok[0, 40]}")
    end

    # ---------------------------------------------------------------- the header

    def parse_specs
      enter
      fields = []
      loop do
        fields << parse_spec
        break unless at?(COMMA)

        @p += 1
      end
      leave
      fields
    end

    def parse_spec
      skip_ws(false)
      if at?(QUOTE)
        name = parse_quoted
        skip_ws(false)
      else
        name = trimmed(scan_span(SPEC_NAME))
        fail!("expected a field name") if name.empty? # an empty name is written as ""
      end
      f = Field.new(name)
      return f if eof?

      case peek
      when LBRACE
        @p += 1
        f.kind = :obj
        f.sub = parse_specs
        expect(RBRACE)
      when QMARK
        @p += 1
        expect(LBRACE)
        f.kind = :obj
        f.wrapped = true
        f.sub = parse_specs
        expect(RBRACE)
      when LBRACKET
        @p += 1
        expect(RBRACKET)
        if at?(QMARK)
          @p += 1
          f.wrapped = true
        end
        expect(LBRACE)
        f.kind = :arr
        f.sub = parse_specs
        expect(RBRACE)
      when EQ
        @p += 1
        skip_ws(false)
        start = @p
        v = parse_value_raw(false)
        fail!("empty constant") if ABSENT.equal?(v)
        f.const_size = written_size(start, @p)
        skip_ws(false)
        f.kind = :const
        f.const_val = v
      when AT
        @p += 1
        f.kind = :dict
        f.dict = []
        f.dict_sizes = []
        loop do
          # Read like Java's readRaw: up to , ] } ; or the line end; ':' and brackets are text.
          start = @p
          f.dict << (at?(QUOTE) ? parse_quoted : parse_value_token(false))
          f.dict_sizes << written_size(start, @p)
          break unless at?(SEMI)

          @p += 1
        end
      when CARET, DOLLAR, PLUS
        parse_modifiers(f)
      end
      f
    end

    def modifier?(ch) = ch == CARET || ch == DOLLAR || ch == PLUS

    # parse_modifiers reads ^prefix, $suffix and + (differences) in any order, or '+t' / '+t3' alone.
    def parse_modifiers(f)
      while !eof? && modifier?(peek)
        mod = peek
        @p += 1
        if mod == PLUS
          if at?(116) # 't'
            fail!("'+t' cannot follow a prefix or suffix") if f.kind == :affix
            @p += 1
            f.time_unit = TimeColumn::SECONDS
            if at?(51) # '3'
              @p += 1
              f.time_unit = TimeColumn::MILLIS
            end
            f.kind = :time
            f.delta = true
            fail!("'+t' takes no other modifier") if !eof? && modifier?(peek)
            return
          end
          f.kind = :delta unless f.kind == :affix
          f.delta = true
          next
        end
        f.kind = :affix
        stop = mod == CARET ? PREFIX_TEXT : SUFFIX_TEXT
        start = @p
        val = at?(QUOTE) ? parse_quoted : trimmed(scan_span(stop))
        f.affix_size += written_size(start, @p)
        if mod == CARET
          f.prefix = val
        else
          f.suffix = val
        end
      end
    end

    # ---------------------------------------------------------------- rows

    def at_cell_end?
      ch = @s.getbyte(@p)
      ch.nil? || ch == COMMA || ch == NL || ch == CR
    end

    # parse_fields reads one row's cells into target; started says whether a cell came before on this
    # line. It returns the new started.
    def parse_fields(fields, target, started, in_wrap)
      fields.each do |f|
        if f.kind == :const
          copy(f.const_size)
          target[f.name] = copy_value(f.const_val) # each row gets its own copy of a list or object
          next
        end
        if f.kind == :obj && !f.wrapped
          # An unwrapped object writes no separator of its own: its fields are cells of this row.
          sub = {}
          started = parse_fields(f.sub, sub, started, in_wrap)
          target[f.name] = sub
          next
        end
        if started
          skip_ws(false)
          expect(COMMA) # every cell after the first needs its ',', so a cut-off row is an error
        end
        started = true
        skip_ws(false)
        case f.kind
        when :obj
          next if at_cell_end?

          if peek == TILDE
            @p += 1
            target[f.name] = nil
          elsif peek == LPAREN
            @p += 1
            sub = {}
            parse_fields(f.sub, sub, false, true)
            expect(RPAREN)
            target[f.name] = sub
          end
        when :arr
          next if at_cell_end?

          if peek == TILDE
            @p += 1
            target[f.name] = nil
          elsif peek == LBRACKET
            @p += 1
            target[f.name] = parse_items(f, in_wrap)
          end
        else
          # An empty cell (field absent) ends at ',' or the line, or at ';' / ']' inside a list item and
          # ')' inside a wrap.
          next if at_cell_end? || peek == SEMI || peek == RBRACKET || (in_wrap && peek == RPAREN)

          v = parse_leaf(f, in_wrap)
          target[f.name] = v unless ABSENT.equal?(v)
        end
      end
      skip_ws(false)
      started
    end

    # parse_items reads a list-of-objects cell after its '[': '[]' is empty; otherwise one item per ';'.
    # A wrapped item is '(...)' or '~'; an unwrapped item may be empty.
    def parse_items(f, in_wrap)
      list = []
      if at?(RBRACKET)
        @p += 1
        return list
      end
      loop do
        check_size(list.size)
        if f.wrapped && at?(TILDE)
          @p += 1
          list << nil
        elsif f.wrapped
          expect(LPAREN)
          sub = {}
          parse_fields(f.sub, sub, false, true)
          expect(RPAREN)
          list << sub
        else
          sub = {}
          parse_fields(f.sub, sub, false, in_wrap)
          list << sub
        end
        if at?(SEMI)
          @p += 1
          next
        end
        expect(RBRACKET)
        return list
      end
    end

    DITTO_END = [COMMA, RBRACKET, RBRACE, SEMI, NL, CR].freeze

    def parse_leaf(f, in_wrap)
      case f.kind
      when :dict
        tok = parse_token(in_wrap)
        idx = DIGITS.match?(tok) ? tok.to_i : nil
        fail!("dictionary index out of range: #{tok.inspect}") if idx.nil? || idx >= f.dict.size # an error, as in Java
        copy(f.dict_sizes[idx])
        return f.dict[idx]
      when :affix
        if at?(TILDE)
          @p += 1
          return nil
        end
        copy(f.affix_size)
        return "#{f.prefix}#{running_value(f, in_wrap)}#{f.suffix}" if f.delta

        mid = at?(QUOTE) ? parse_quoted : parse_value_token(in_wrap)
        return f.prefix + mid + f.suffix
      when :delta
        return running_value(f, in_wrap)
      when :time
        cur = delta_sum(f, in_wrap)
        text = TimeColumn.format(f.time_unit, cur) || fail!("timestamp out of range")
        f.prev = cur
        f.has_prev = true
        return text
      end
      if !in_wrap && peek == CARET
        q = @p + 1
        q += 1 while q < @n && ((c = @s.getbyte(q)) == SP || c == TAB)
        if q >= @n || DITTO_END.include?(@s.getbyte(q))
          @p += 1
          copy(f.prev_size)
          return copy_value(f.prev_val)
        end
      end
      start = @p
      v = parse_value_raw(in_wrap) # parse_fields has skipped the spaces before the cell
      unless ABSENT.equal?(v)
        f.prev_val = v
        f.prev_size = written_size(start, @p)
        skip_ws(false)
      end
      v
    end

    # running_value reads a difference cell and returns the new running value.
    def running_value(f, in_wrap)
      cur = delta_sum(f, in_wrap)
      f.prev = cur
      f.has_prev = true
      cur
    end

    # delta_sum reads a difference ('-'? and ASCII digits, as Java reads it) and adds it to the running
    # value; outside 64 bits is an error.
    def delta_sum(f, in_wrap)
      tok = parse_token(in_wrap)
      fail!("expected integer, got #{tok.inspect}") unless Num::INTEGER_TOKEN.match?(tok)
      diff = tok.to_i
      fail!("integer out of range") unless Num.int64?(diff)
      return diff unless f.has_prev

      cur = f.prev + diff
      fail!("integer out of range") unless Num.int64?(cur)
      cur
    end

    # copy_value copies lists and objects, so rows never share a constant or ditto value.
    def copy_value(v)
      case v
      when Array then v.map { |e| copy_value(e) }
      when Hash then v.transform_values { |e| copy_value(e) }
      else v
      end
    end

    # ---------------------------------------------------------------- record lines ('@:')

    def read_hybrid_scalar(dense_cell)
      fail!("missing value") if eof?
      ch = peek
      return parse_quoted if ch == QUOTE
      # spec 2.3.1 rule 7.1: the space after the bracket separates the next field, so it is not skipped
      return parse_value_raw(false) if !dense_cell && (ch == LBRACE || ch == LBRACKET)

      start = @p
      while @p < @n
        x = @s.getbyte(@p)
        break if x == SP || x == NL || (dense_cell && x == COMMA)

        @p += 1
      end
      tok = @s.byteslice(start, @p - start)
      case tok
      when "" then fail!("empty value")
      when "~" then nil
      when "true" then true
      when "false" then false
      else ReadableEncoder::NUMBER_TOKEN.match?(tok) ? number(tok) : tok
      end
    end

    def decode_hybrid
      @p = 2
      dense = []
      while !eof? && peek != NL
        start = @p
        @p += 1 while @p < @n && (c = @s.getbyte(@p)) != COMMA && c != NL
        dense << @s.byteslice(start, @p - start)
        @p += 1 if at?(COMMA)
      end
      rows = []
      until eof?
        expect(NL)
        check_size(rows.size)
        row = {}
        dense.each_with_index do |name, i|
          expect(COMMA) if i.positive?
          row[name] = read_hybrid_scalar(true)
        end
        first = dense.empty?
        while !eof? && peek != NL
          expect(SP) unless first
          first = false
          start = @p
          @p += 1 while @p < @n && (c = @s.getbyte(@p)) != EQ && c != SP && c != NL
          key = @s.byteslice(start, @p - start)
          fail!("empty field name") if key.empty?
          expect(EQ)
          row[key] = read_hybrid_scalar(false)
        end
        rows << row
      end
      rows
    end

    # ---------------------------------------------------------------- documents

    def document
      unless header?
        v = parse_value(false, true)
        fail!("empty value") if ABSENT.equal?(v)
        fail!("unexpected trailing data") unless eof?
        return v
      end
      @p = 1
      if @s.byteslice(1, 1) == ":"
        decode_hybrid
      elsif @s.byteslice(1, 2) == "[]"
        decode_matrix
      elsif @s.byteslice(1, 1) == "="
        @p = 2
        fields = parse_specs
        fail!("a single-object document ('@=') needs its row") if eof? # '{}' is written inline
        expect(NL)
        obj = {}
        parse_fields(fields, obj, false, false)
        fail!("unexpected trailing data") unless eof? # nothing may follow the one row
        obj
      elsif @s.byteslice(1, 2) == "{}"
        @p = 3
        fields = parse_specs
        out = {}
        until eof?
          expect(NL)
          check_size(out.size)
          skip_ws(false)
          key = at?(QUOTE) ? parse_quoted : parse_value_token(false) # like Java readRaw: ':' is text
          row = {}
          parse_fields(fields, row, true, false)
          out[key] = row
        end
        out
      else
        fields = parse_specs
        rows = []
        until eof?
          expect(NL)
          check_size(rows.size)
          row = {}
          parse_fields(fields, row, false, false)
          rows << row
        end
        rows
      end
    end

    def decode_matrix
      @p = 3
      rows = []
      until eof?
        expect(NL)
        check_size(rows.size)
        row = []
        loop do
          v = parse_value(false, false)
          fail!("empty matrix cell") if ABSENT.equal?(v)
          row << v
          break unless at?(COMMA)

          @p += 1
        end
        rows << row
      end
      rows
    end

    # header?: whether the first character that is not whitespace is '@'.
    def header?
      i = 0
      while i < @n
        c = @s.getbyte(i)
        return c == AT unless c == SP || c == TAB || c == NL || c == CR

        i += 1
      end
      false
    end
  end
end
