# frozen_string_literal: true

module JDogo
  # The data block of a JDogo query prompt, used by the full view of Compute.format_compute_prompt: the
  # readable JDogo text of the data under a plain-language instruction naming only the header features it
  # uses, with the row count in the data label ("Data (3 rows):") and numbered rows from 20 rows. A port of
  # Python's instruction_for and layout_counted (_legible.py) and Java's JDogoAI.instructionFor: the text is
  # byte for byte theirs.
  module DataPrompt
    CONCISE = "JDogo: '@' header (^P prefix, $S suffix), rows newline-separated, '~' null."
    DICT = "JDogo: '@' header (dictionary '@v1;v2' indexed 0,1..), rows newline-separated, '~' null."
    CONST_NOTE = "'col=V' means every row has value V; that column is not repeated in the rows."
    NUMBER_ROWS_FROM = 20
    ROW_NUMBER_NOTE = "Rows are numbered 1., 2., ... to help counting; the numbers are not part of the data, " \
                      "and answers should not quote rows."

    # A column of a table header.
    Spec = Struct.new(:raw, :name, :prefix, :suffix, :const, :kind, :wrapped, :sub)

    class HeaderError < StandardError; end

    module_function

    # Python's format_query_prompt("", data, mode="auto") without its trailing "Question: " line.
    def data_block(data)
      body = data.is_a?(Array) || data.is_a?(Hash) ? JDogo.encode_readable(data, question: "") : Compute.py_str(data)
      prompt = layout_counted(instruction_for(body), body, "")
      Compute.strip(prompt.split("\n\nQuestion:", 2)[0])
    end

    def instruction_for(payload)
      return CONCISE if payload.empty? || payload[0] != "@"

      if payload.start_with?("@:")
        nl0 = payload.index("\n")
        cols = nl0.nil? ? payload[2..] : payload[2...nl0]
        rows = payload.count("\n")
        lead = if cols.empty? then "Each row lists"
               else
                 "Each row starts with #{cols.gsub(',', ', ')} (comma-separated), then lists"
               end
        return "Data has #{count_text(rows)}, one per line after the '@:' header line. #{lead}" \
               " only the other fields it has, as name=value separated by spaces; a field not listed is missing" \
               " from that row.#{" '~' is null." if payload.include?("=~") || payload.include?(",~")}"
      end
      nl = payload.index("\n")
      header = nl.nil? ? payload[1..] : payload[1...nl]
      body = nl.nil? ? "" : payload[(nl + 1)..]
      return header.include?(";") ? DICT : CONCISE if header.include?(";") || header.include?("+")

      keyed = header.start_with?("{}")
      header = header[2..] if keyed
      begin
        specs = parse_header(header)
      rescue HeaderError
        return CONCISE
      end
      nulls = body.start_with?("~,") || body.include?(",~,") || body.include?(",~\n") || body.include?("\n~,") ||
              body.end_with?(",~")
      lines = body.split("\n", -1)
      rows = lines.count { |line| !line.empty? }
      empty = lines.any? { |line| line.start_with?(",") || line.end_with?(",") || line.include?(",,") }
      cells = []
      notes = []
      nested = describe(specs, cells, notes, "", "")
      rows_text = count_text(rows)
      out = if nested
              +"Data is a table of #{rows_text}, one per line after the '@' header line. Each row's cells, in " \
               "order: #{'key, ' if keyed}#{cells.join(', ')}."
            else
              s = +"Data is a CSV table of #{rows_text}: the first line (after '@') names the columns, then one " \
                   "row per line."
              s << " '@{}': each row starts with its key name." if keyed
              s
            end
      notes.each { |n| out << " " << n }
      out << " '~' is null." if nulls
      out << " An empty cell means the row does not have that field." if empty
      out
    end

    # "all N rows (the complete result...)": told only "N rows", a model that cannot count the lines by eye
    # takes the table for a summary or a cut-off page and fetches again.
    def count_text(rows)
      return "#{rows} #{rows == 1 ? 'row' : 'rows'}" if rows < 2

      "all #{rows} rows (the complete result; nothing was left out)"
    end

    def describe(specs, cells, notes, rel, abs)
      nested = false
      specs.each do |s|
        unless s.const.nil?
          notes << CONST_NOTE unless notes.include?(CONST_NOTE)
          next
        end
        if s.kind == 1 && !s.wrapped
          nested = true
          describe(s.sub, cells, notes, "#{rel}#{s.name}.", "#{abs}#{s.name}.")
          next
        end
        path = abs + s.name
        name = rel + s.name
        cells << (name.include?(",") ? "\"#{name}\"" : name)
        if [1, 2].include?(s.kind)
          nested = true
          sub = []
          inner = []
          describe(s.sub, sub, inner, "", "#{path}.")
          notes << if s.kind == 1
                     "#{path} is written as (#{sub.join(',')}), left empty when missing."
                   else
                     "#{path} is a list in [ ] with one entry per ';'; each entry is " \
                       "#{s.wrapped ? "(#{sub.join(',')}) or ~" : sub.join(',')}."
                   end
          inner.each { |n| notes << n if n != CONST_NOTE || !notes.include?(n) }
        elsif !s.prefix.nil? || !s.suffix.nil?
          what = if !s.prefix.nil? && !s.suffix.nil? then "starts with '#{s.prefix}' and ends with '#{s.suffix}'"
                 elsif !s.prefix.nil? then "starts with '#{s.prefix}'"
                 else
                   "ends with '#{s.suffix}'"
                 end
          notes << "In column #{path} (header '#{s.raw}'), every value #{what}; the rows leave that part out."
        end
      end
      nested
    end

    def scan_header_value(h, pos, stops)
      depth = 0
      while pos < h.length
        c = h[pos]
        if c == '"'
          pos += 1
          while pos < h.length && h[pos] != '"'
            pos += 1 if h[pos] == "\\"
            pos += 1
          end
          pos += 1
          next
        end
        if "[{(".include?(c)
          return pos if depth.zero? && stops.include?(c)

          depth += 1
        elsif "]})".include?(c)
          return pos if depth.zero?

          depth -= 1
        elsif depth.zero? && stops.include?(c)
          return pos
        end
        pos += 1
      end
      pos
    end

    def unquote_header(s)
      return s[1...-1].gsub('\\"', '"').gsub("\\\\", "\\") if s.length >= 2 && s[0] == '"' && s[-1] == '"'

      s
    end

    def parse_header(h)
      p = [0]
      out = parse_specs(h, p, false)
      raise HeaderError, "unbalanced header" if p[0] != h.length

      out
    end

    def parse_specs(h, p, inner)
      out = []
      while p[0] < h.length
        s = Spec.new("", "", nil, nil, nil, 0, false, [])
        start = p[0]
        e = scan_header_value(h, p[0], "{[?^$=,")
        s.name = unquote_header(h[p[0]...e])
        p[0] = e
        if p[0] < h.length && (h[p[0]] == "{" || h[p[0], 2] == "?{")
          s.kind = 1
          s.wrapped = h[p[0]] == "?"
          p[0] += s.wrapped ? 2 : 1
          s.sub = parse_specs(h, p, true)
        elsif h[p[0], 2] == "[]"
          s.kind = 2
          p[0] += 2
          if p[0] < h.length && h[p[0]] == "?"
            s.wrapped = true
            p[0] += 1
          end
          raise HeaderError, "list spec without fields" if p[0] >= h.length || h[p[0]] != "{"

          p[0] += 1
          s.sub = parse_specs(h, p, true)
        else
          if p[0] < h.length && h[p[0]] == "="
            e = scan_header_value(h, p[0] + 1, ",")
            s.const = unquote_header(h[(p[0] + 1)...e])
            p[0] = e
          end
          if p[0] < h.length && h[p[0]] == "^"
            e = scan_header_value(h, p[0] + 1, "$,")
            s.prefix = unquote_header(h[(p[0] + 1)...e])
            p[0] = e
          end
          if p[0] < h.length && h[p[0]] == "$"
            e = scan_header_value(h, p[0] + 1, ",")
            s.suffix = unquote_header(h[(p[0] + 1)...e])
            p[0] = e
          end
        end
        s.raw = h[start...p[0]]
        out << s
        break if p[0] >= h.length

        c = h[p[0]]
        if c == ","
          p[0] += 1
          next
        end
        if c == "}" && inner
          p[0] += 1
          return out
        end
        raise HeaderError, "unexpected '#{c}' in header"
      end
      raise HeaderError, "missing '}' in header" if inner

      out
    end

    # Data rows of a JDogo table payload (lines after the '@' header), or -1 when it is not a row table.
    def table_rows(data)
      return -1 if data.length < 2 || data[0] != "@" || data.start_with?("@=")

      nl = data.index("\n")
      return -1 if nl.nil?

      data[(nl + 1)..].split("\n", -1).count { |line| !line.empty? }
    end

    def layout_counted(instruction, data, question)
      rows = table_rows(data)
      head = instruction.empty? ? "" : "#{instruction}\n\n"
      return "#{head}Data:\n#{data}\n\nQuestion: #{question}" if rows.negative?

      if rows >= NUMBER_ROWS_FROM
        lines = data.split("\n", -1)
        data = lines[0] + lines[1..].each_with_index.map { |line, i| "\n#{i + 1}. #{line}" }.join
        head = "#{instruction.empty? ? '' : "#{instruction} "}#{ROW_NUMBER_NOTE}\n\n"
      end
      "#{head}Data (#{rows} #{rows == 1 ? 'row' : 'rows'}):\n#{data}\n\nQuestion: #{question}"
    end
  end
  private_constant :DataPrompt
end
