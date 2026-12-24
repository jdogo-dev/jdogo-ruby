# frozen_string_literal: true

module JDogo
  # Compute mode: a model answers a question about a table with a short query expression
  # ("count where status = \"SHIPPED\"", "sum(amount)", "top group by team with sum(points)") instead of
  # the number, and this module evaluates it exactly over the data. Model text is parsed by a small
  # recursive descent parser and never executed.
  #
  #   rows = [{ "status" => "SHIPPED", "amount" => 0.1 }, { "status" => "OPEN", "amount" => 0.2 }]
  #   prompt = JDogo::Compute.format_compute_prompt("What is the total amount?", rows) # send to a model
  #   expr = JDogo::Compute.parse_compute_answer(reply)                                # "sum(amount)"
  #   JDogo::Compute.run_compute(expr, rows)[:value]                                  # => 0.3
  #   JDogo::Compute.verify_result(expr, rows, 0.3)                                   # => "passed"
  #
  # A port of the Python, TypeScript and Java compute modules: every SDK gives the same results on the
  # shared vectors (spec fixtures/compute_vectors.json).
  module Compute
    COMPUTE_INSTRUCTION =
      "Write a query expression to answer the question: count | count distinct(col) | sum(col) | avg(col) | " \
      "min(col) | max(col) | [top|bottom] group by col with count|sum(col)|avg(col).\n" \
      "Operators: = != < <= > >= in [..] and or not. is null (null or missing) / is not null / is missing " \
      "(no such field) / is present (field there, even if null)\n" \
      "min(col) and max(col) also work on text and timestamps. Nested fields: write customer.city.\n" \
      "For lists items[], write items.sku or items.length. Use double quotes for strings.\n" \
      "Examples:\n  " \
      "count where status = \"SHIPPED\"\n  " \
      "count distinct(city)\n  " \
      "group by team with sum(points)\n  " \
      "count where items.length >= 3\n" \
      "Always answer with an expression, even when the schema already shows the number.\n" \
      "Answer with one line: the expression only."

    COMPUTE_ROUTING_INSTRUCTION =
      "Write a query expression to answer the question: count | count distinct(col) | sum(col) | avg(col) | " \
      "min(col) | max(col).\n" \
      "Operators: = != < <= > >= in [..] and or not. is null (null or missing) / is not null / is missing " \
      "(no such field) / is present (field there, even if null)\n" \
      "min(col) and max(col) also work on text and timestamps. Nested fields: write customer.city.\n" \
      "For lists items[], write items.sku or items.length. Use double quotes for strings.\n" \
      "Examples:\n  " \
      "count where status = \"SHIPPED\"\n  " \
      "count distinct(city)\n  " \
      "count where items.length >= 3\n" \
      "If the question asks to list records, retrieve specific fields, look up an entity, or perform operations " \
      "not supported by the grammar (such as group-by, percentage/ratios, or row arithmetic like price * qty), " \
      "answer: NEED_ROWS.\n" \
      "Always answer with an expression when the grammar can express the question, even when the schema already " \
      "shows the number.\n" \
      "Answer with one line: the expression only, or NEED_ROWS."

    MAX_EXPRESSION = 2000
    MAX_NESTING = 32
    MAX_DATASET_ROWS = 1_000_000
    ROW_REFS_CAP = 1000

    # An expression that breaks the compute grammar.
    class ExpressionError < StandardError; end

    # A type or path error while evaluating an expression.
    class EvalError < StandardError; end

    class NotCheckable < StandardError; end
    private_constant :NotCheckable

    # ------------------------------------------------------------------ syntax tree

    Agg = Struct.new(:name, :path) do
      def to_s
        return "count distinct(#{path.join('.')})" if name == "count_distinct" && path
        return "#{name}(#{path.join('.')})" if path

        name
      end
    end

    # Groups rows by a key and scores each group with count, sum or avg. limit nil or 1: the single best
    # group (a tie is an error); limit N > 1: the N best, best first (a tie at the cut is an error);
    # rank_all: every group, best first; having: every group whose score passes [op, number].
    GroupBy = Struct.new(:group_path, :agg, :order, :limit, :rank_all, :having) do
      def name = "group_by"

      def to_s
        lead = if rank_all then "rank "
               elsif limit && limit > 1 then "#{order} #{limit} "
               elsif order == "bottom" then "bottom "
               else
                 ""
               end
        tail = having ? " having #{having[0]} #{Compute.py_str(having[1])}" : ""
        "#{lead}group by #{group_path.join('.')} with #{agg}#{tail}"
      end
    end

    # ratio(A, B) = A / B; percent(A) = 100 * A / row count; percent(A, B) = 100 * A / B.
    Ratio = Struct.new(:num, :den, :percent) do
      def name = percent ? "percent" : "ratio"
      def to_s = "#{name}(#{num}#{", #{den}" unless den.nil?})"
    end

    Or = Struct.new(:left, :right) do
      def to_s = "(#{left} or #{right})"
    end

    And = Struct.new(:left, :right) do
      def to_s = "(#{left} and #{right})"
    end

    Not = Struct.new(:inner) do
      def to_s = "not #{inner}"
    end

    Compare = Struct.new(:path, :op, :value) do
      def to_s = "#{path.join('.')} #{op} #{Compute.literal(value)}"
    end

    In = Struct.new(:path, :choices) do
      def to_s = "#{path.join('.')} in [#{choices.map { |v| Compute.literal(v) }.join(', ')}]"
    end

    IsNull = Struct.new(:path) do
      def to_s = "#{path.join('.')} is null"
    end

    IsNotNull = Struct.new(:path) do
      def to_s = "#{path.join('.')} is not null"
    end

    # The field is not there at all (a null value is not missing).
    IsMissing = Struct.new(:path) do
      def to_s = "#{path.join('.')} is missing"
    end

    # The field is there, whatever its value (null included).
    IsPresent = Struct.new(:path) do
      def to_s = "#{path.join('.')} is present"
    end

    Query = Struct.new(:agg, :cond) do
      def to_s = cond ? "#{agg} where #{cond}" : agg.to_s
    end

    PATH_CONDS = [Compare, In, IsNull, IsNotNull, IsMissing, IsPresent].freeze

    # ------------------------------------------------------------------ lexer

    KEYWORDS = %w[count sum avg min max where or and not in is null true false distinct group by with top
                  bottom].freeze
    IDENT_KEYWORDS = %w[GROUP BY TOP BOTTOM WITH DISTINCT].freeze
    SINGLE = { "(" => "LPAREN", ")" => "RPAREN", "[" => "LBRACKET", "]" => "RBRACKET", "," => "COMMA",
               "." => "DOT", "=" => "OP" }.freeze

    module_function

    # Tokens as [type, value, position].
    def tokenize(s)
      tokens = []
      i = 0
      n = s.length
      while i < n
        c = s[i]
        if c.match?(/[[:space:]]/)
          i += 1
        elsif SINGLE.key?(c)
          tokens << [SINGLE[c], c, i]
          i += 1
        elsif c == "!"
          raise ExpressionError, "Unexpected character '!' at pos #{i}" unless s[i + 1] == "="

          tokens << ["OP", "!=", i]
          i += 2
        elsif c == "<" || c == ">"
          if s[i + 1] == "="
            tokens << ["OP", "#{c}=", i]
            i += 2
          else
            tokens << ["OP", c, i]
            i += 1
          end
        elsif c == '"' || c == "'"
          start = i
          i += 1
          chars = +""
          while i < n && s[i] != c
            i += 1 if s[i] == "\\" && i + 1 < n
            chars << s[i]
            i += 1
          end
          raise ExpressionError, "Unterminated string literal at pos #{start}" if i >= n

          i += 1
          tokens << ["STRING", chars, start]
        elsif digit?(c) || (c == "-" && i + 1 < n && digit?(s[i + 1]))
          start = i
          i += 1
          i += 1 while i < n && (digit?(s[i]) || s[i] == ".")
          tokens << ["NUMBER", number(s[start...i]), start]
        elsif c.match?(/[[:alpha:]_]/)
          start = i
          i += 1 while i < n && s[i].match?(/[[:alnum:]_]/)
          word = s[start...i]
          lower = word.downcase
          tokens << (KEYWORDS.include?(lower) ? [lower.upcase, lower, start] : ["IDENT", word, start])
        else
          raise ExpressionError, "Unexpected character '#{c}' at pos #{i}"
        end
      end
      tokens << ["EOF", "", n]
    end

    def digit?(c) = c.ord.between?(48, 57)

    def number(text)
      return Integer(text, 10) unless text.include?(".")
      raise ExpressionError, "could not convert string to float: '#{text}'" if text.count(".") > 1

      Float(text.end_with?(".") ? "#{text}0" : text)
    end

    # ------------------------------------------------------------------ parser

    class Parser
      def initialize(tokens)
        @tokens = tokens
        @pos = 0
        @depth = 0
      end

      def current = @tokens[@pos]

      def peek_type(offset = 0)
        @tokens[[@pos + offset, @tokens.length - 1].min][0]
      end

      def consume(expected = nil)
        tok = current
        if expected && tok[0] != expected
          raise ExpressionError,
                "Expected #{expected} but got #{tok[0]} at pos #{tok[2]}"
        end

        @pos += 1
        tok
      end

      def consume_ident
        tok = current
        if tok[0] == "IDENT" || IDENT_KEYWORDS.include?(tok[0])
          @pos += 1
          return tok
        end
        raise ExpressionError, "Expected identifier but got #{tok[0]} at pos #{tok[2]}"
      end

      def parse_path
        parts = [consume_ident[1]]
        skip_brackets
        while peek_type == "DOT"
          consume("DOT")
          parts << consume_ident[1]
          skip_brackets
        end
        parts
      end

      def skip_brackets
        return unless peek_type == "LBRACKET"

        consume("LBRACKET")
        consume("RBRACKET")
      end

      def parse_value
        tok = current
        case tok[0]
        when "STRING", "NUMBER" then consume[1]
        when "TRUE" then consume && true
        when "FALSE"
          consume
          false
        else raise ExpressionError, "Expected value literal but got #{tok[0]} at pos #{tok[2]}"
        end
      end

      def parse_ratio
        percent = consume[1].to_s.downcase == "percent"
        consume("LPAREN")
        num = parse_simple_query
        den = nil
        if peek_type == "COMMA"
          consume("COMMA")
          den = parse_simple_query
        elsif !percent
          raise ExpressionError, "ratio needs two aggregates: ratio(A, B)"
        end
        consume("RPAREN")
        if peek_type != "EOF"
          tok = current
          raise ExpressionError,
                "Unexpected token #{tok[0]} after #{percent ? 'percent' : 'ratio'}(...) at pos #{tok[2]}"
        end
        Query.new(Ratio.new(num, den, percent), nil)
      end

      def parse_simple_query
        agg = parse_agg
        cond = nil
        if peek_type == "WHERE"
          consume("WHERE")
          cond = parse_cond
        end
        Query.new(agg, cond)
      end

      def parse_having
        tok = current
        return nil unless tok[0] == "IDENT" && tok[1].to_s.downcase == "having"

        consume
        op = current
        raise ExpressionError, "having needs a comparison such as '> 10' at pos #{op[2]}" if op[0] != "OP"

        consume
        num = current
        raise ExpressionError, "having compares the group score with a number, at pos #{num[2]}" if num[0] != "NUMBER"

        consume
        [op[1], num[1]]
      end

      def word?(tok, *words) = tok[0] == "IDENT" && words.include?(tok[1].to_s.downcase)

      def check_group_agg(sub_agg)
        return if %w[count sum avg].include?(sub_agg.name)

        raise ExpressionError, "group by only supports count, sum, avg; got #{sub_agg.name}"
      end

      def parse_query
        tok = current
        # 'ratio', 'percent' and 'rank' are not reserved: they only start a query in these positions.
        return parse_ratio if word?(tok, "ratio", "percent") && peek_type(1) == "LPAREN"

        rank_all = false
        if word?(tok, "rank") && peek_type(1) == "GROUP"
          consume
          rank_all = true
          tok = current
        end
        order = "top"
        has_order = false
        limit = nil
        if %w[TOP BOTTOM].include?(tok[0]) && !rank_all
          order = consume[1].downcase
          has_order = true
          if peek_type == "NUMBER"
            n = consume[1]
            unless n.is_a?(Integer) && n >= 1
              raise ExpressionError, "#{order} needs a whole number of groups, got #{Compute.py_str(n)}"
            end

            limit = n
          end
        end

        cond = nil
        if current[0] == "GROUP"
          consume("GROUP")
          consume("BY")
          group_path = parse_path
          consume("WITH")
          sub_agg = parse_agg
          check_group_agg(sub_agg)
          having = parse_having
          if peek_type == "WHERE"
            consume("WHERE")
            cond = parse_cond
          end
          having ||= parse_having
          agg = GroupBy.new(group_path, sub_agg, order, limit, rank_all, having)
        else
          agg = parse_agg
          if peek_type == "WHERE"
            consume("WHERE")
            cond = parse_cond
          end
          if peek_type == "GROUP"
            consume("GROUP")
            consume("BY")
            group_path = parse_path
            if peek_type == "WITH"
              consume("WITH")
              sub_agg = parse_agg
            else
              sub_agg = agg
            end
            check_group_agg(sub_agg)
            having = parse_having
            if peek_type == "WHERE"
              consume("WHERE")
              c2 = parse_cond
              cond = cond ? And.new(cond, c2) : c2
            end
            having ||= parse_having
            agg = GroupBy.new(group_path, sub_agg, order, limit, rank_all, having)
          elsif has_order || rank_all
            raise ExpressionError, "#{rank_all ? 'rank' : order} only supported with group by"
          end
        end

        if peek_type != "EOF"
          tok = current
          raise ExpressionError, "Unexpected token #{tok[0]} after query at pos #{tok[2]}"
        end
        Query.new(agg, cond)
      end

      def parse_agg
        tok = current
        if tok[0] == "COUNT"
          consume("COUNT")
          if peek_type == "DISTINCT"
            consume("DISTINCT")
            consume("LPAREN")
            path = parse_path
            consume("RPAREN")
            return Agg.new("count_distinct", path)
          elsif peek_type == "LPAREN"
            consume("LPAREN")
            if peek_type == "DISTINCT"
              consume("DISTINCT")
              path = parse_path
              consume("RPAREN")
              return Agg.new("count_distinct", path)
            elsif peek_type == "RPAREN"
              consume("RPAREN")
              return Agg.new("count", nil)
            else
              path = parse_path
              consume("RPAREN")
              return Agg.new("count", path)
            end
          end
          Agg.new("count", nil)
        elsif word?(tok, "median") && peek_type(1) == "LPAREN"
          # 'median' is not a reserved word: it is an aggregate only when followed by '('.
          consume
          consume("LPAREN")
          path = parse_path
          consume("RPAREN")
          Agg.new("median", path)
        elsif %w[SUM AVG MIN MAX].include?(tok[0])
          name = consume[1].downcase
          consume("LPAREN")
          raise ExpressionError, "distinct is only supported with count" if peek_type == "DISTINCT"

          path = parse_path
          consume("RPAREN")
          Agg.new(name, path)
        else
          raise ExpressionError, "Expected aggregate function at pos #{tok[2]}"
        end
      end

      def parse_cond
        left = parse_term
        while peek_type == "OR"
          consume("OR")
          left = Or.new(left, parse_term)
        end
        left
      end

      def parse_term
        left = parse_factor
        while peek_type == "AND"
          consume("AND")
          left = And.new(left, parse_factor)
        end
        left
      end

      def parse_factor
        if peek_type == "NOT"
          consume("NOT")
          nest { Not.new(parse_factor) }
        elsif peek_type == "LPAREN"
          consume("LPAREN")
          nest do
            inner = parse_cond
            consume("RPAREN")
            inner
          end
        else
          parse_compare
        end
      end

      def nest
        @depth += 1
        raise ExpressionError, "Expression nested too deeply" if @depth > MAX_NESTING

        result = yield
        @depth -= 1
        result
      end

      def parse_compare
        path = parse_path
        tok = current
        case tok[0]
        when "IS"
          consume("IS")
          nxt = current
          if word?(nxt, "missing", "present")
            # 'missing' and 'present' are not reserved words; they only mean this after 'is'
            consume
            return nxt[1].to_s.downcase == "missing" ? IsMissing.new(path) : IsPresent.new(path)
          end
          if peek_type == "NOT"
            consume("NOT")
            consume("NULL")
            return IsNotNull.new(path)
          end
          consume("NULL")
          IsNull.new(path)
        when "IN"
          consume("IN")
          consume("LBRACKET")
          values = [parse_value]
          while peek_type == "COMMA"
            consume("COMMA")
            values << parse_value
          end
          consume("RBRACKET")
          In.new(path, values)
        when "OP"
          op = consume("OP")[1]
          Compare.new(path, op, parse_value)
        else
          raise ExpressionError, "Expected comparison operator at pos #{tok[2]}"
        end
      end
    end

    # Parses a query expression; raises ExpressionError when it breaks the grammar.
    def parse_expression(expr)
      raise ExpressionError, "Expression too long" if expr.length > MAX_EXPRESSION

      Parser.new(tokenize(expr)).parse_query
    end

    # True for group-by and the other forms that have not been validated in a live routing test (ranked or
    # filtered groups, ratio, percent, median).
    def group_by_query?(expr)
      return false unless expr.is_a?(String) && !expr.empty?

      q = parse_expression(expr)
      q.agg.is_a?(GroupBy) || q.agg.is_a?(Ratio) || q.agg.name == "median"
    rescue StandardError
      false
    end

    NEED_ROWS = /\bNEED_ROWS\b/i

    # True if a model reply says the question needs the rows (NEED_ROWS).
    def need_rows?(text)
      text.is_a?(String) && NEED_ROWS.match?(text)
    end

    # ------------------------------------------------------------------ evaluator

    def num?(v) = v.is_a?(Integer) || v.is_a?(Float)

    def length_word?(s) = %w[length size].include?(s.downcase)

    # A leaf name that is not a top-level column but sits under exactly one nested object or list (city for
    # customer.city) is completed in place. Anything else is left for validation.
    def resolve_path(path, rows)
      return if path.nil? || path.empty? || rows.empty?

      head = path[0]
      sample = rows.first(200).grep(Hash)
      return if sample.any? { |r| r.key?(head) } || length_word?(head)

      parents = {}
      sample.each do |r|
        r.each do |k, v|
          if v.is_a?(Hash) && v.key?(head)
            parents[k] = true
          elsif v.is_a?(Array) && v.any? { |i| i.is_a?(Hash) && i.key?(head) }
            parents[k] = true
          end
        end
      end
      path.unshift(parents.keys[0]) if parents.size == 1
    end

    def resolve_query(q, rows)
      case q
      when Query
        resolve_query(q.agg, rows)
        cond_paths(q.cond).each { |p| resolve_path(p, rows) } if q.cond
      when Ratio
        resolve_query(q.num, rows)
        resolve_query(q.den, rows) if q.den
      when GroupBy
        resolve_path(q.group_path, rows)
        resolve_query(q.agg, rows)
      when Agg
        resolve_path(q.path, rows)
      end
    end

    def validate_path(path, rows)
      return if path.nil? || path.empty? || rows.empty?

      level = rows
      path.each do |curr|
        nxt = []
        found = false
        level.each do |obj|
          if obj.is_a?(Hash)
            if obj.key?(curr)
              found = true
              nxt << obj[curr]
            end
          elsif obj.is_a?(Array)
            found = true if length_word?(curr)
            obj.each do |item|
              if item.is_a?(Hash) && item.key?(curr)
                found = true
                nxt << item[curr]
              end
            end
          end
        end
        raise EvalError, "Unknown column '#{curr}'" unless found

        level = nxt
      end
    end

    # The leaf values path leads to in obj; a missing key gives [nil].
    def path_values(obj, path)
      return [nil] if obj.nil?
      return [obj] if path.empty?

      curr = path[0]
      if obj.is_a?(Hash)
        return [nil] unless obj.key?(curr)

        val = obj[curr]
        return [val] if path.length == 1

        path_values(val, path.drop(1))
      elsif obj.is_a?(Array)
        return [obj.length] if path.length == 1 && length_word?(curr) && !(obj[0].is_a?(Hash) && obj[0].key?(curr))

        obj.flat_map { |item| path_values(item, path) }
      else
        raise EvalError, "Cannot traverse path '#{curr}' on non-object #{py_type(obj)}"
      end
    end

    # For each place path leads to, whether its last field is there (null counts as there).
    def field_present(obj, path)
      return [true] if path.empty?
      return obj.flat_map { |item| field_present(item, path) } if obj.is_a?(Array)
      return [false] unless obj.is_a?(Hash) && obj.key?(path[0])
      return [true] if path.length == 1

      nxt = obj[path[0]]
      return [false] if nxt.nil?

      field_present(nxt, path.drop(1))
    end

    def bool?(v) = v == true || v == false

    def compare_values(a, op, b)
      if a.nil? || b.nil?
        return a.nil? && b.nil? if op == "="
        return !(a.nil? && b.nil?) if op == "!="

        return false
      end

      a_num = num?(a)
      b_num = num?(b)
      raise EvalError, "Type mismatch: cannot compare #{py_type(a)} with #{py_type(b)}" if a_num != b_num

      if bool?(a) || bool?(b)
        raise EvalError, "Type mismatch: cannot compare boolean with #{py_type(b)}" unless bool?(a) && bool?(b)
        return a == b if op == "="
        return a != b if op == "!="

        raise EvalError, "Unsupported operator '#{op}' for booleans"
      end

      if (a.is_a?(String) && b.is_a?(String)) || (a_num && b_num)
        case op
        when "=" then return a == b
        when "!=" then return a != b
        when "<" then return a < b
        when "<=" then return a <= b
        when ">" then return a > b
        when ">=" then return a >= b
        end
      end
      raise EvalError, "Unsupported comparison between #{py_type(a)} and #{py_type(b)}"
    end

    def cond_paths(c)
      case c
      when *PATH_CONDS then [c.path]
      when And, Or then cond_paths(c.left) + cond_paths(c.right)
      when Not then cond_paths(c.inner)
      else []
      end
    end

    def flatten_and(c) = c.is_a?(And) ? flatten_and(c.left) + flatten_and(c.right) : [c]

    def item_cond?(c, list_name)
      paths = cond_paths(c)
      return false if paths.empty?

      paths.all? do |p|
        p[0] == list_name && p.length >= 2 && !(p.length == 2 && %w[length size].include?(p[1]))
      end
    end

    def eval_cond(cond, row)
      case cond
      when Or then eval_cond(cond.left, row) || eval_cond(cond.right, row)
      when And
        conjuncts = flatten_and(cond)
        list_keys = row.is_a?(Hash) ? row.select { |_k, v| v.is_a?(Array) }.keys : []
        handled = {}.compare_by_identity
        list_keys.each do |lk|
          item_conds = conjuncts.select { |c| item_cond?(c, lk) }
          next unless item_conds.length > 1

          matched = row[lk].any? do |item|
            sub = { lk => [item] }
            item_conds.all? { |c| eval_cond(c, sub) }
          end
          return false unless matched

          item_conds.each { |c| handled[c] = true }
        end
        conjuncts.all? { |c| handled.key?(c) || eval_cond(c, row) }
      when Not then !eval_cond(cond.inner, row)
      when Compare then path_values(row, cond.path).any? { |v| compare_values(v, cond.op, cond.value) }
      when In
        path_values(row, cond.path).any? do |v|
          !v.nil? && cond.choices.any? { |t| compare_values(v, "=", t) }
        end
      when IsNull then path_values(row, cond.path).any?(&:nil?)
      when IsNotNull then path_values(row, cond.path).any? { |v| !v.nil? }
      when IsMissing then field_present(row, cond.path).none?
      when IsPresent then field_present(row, cond.path).any?
      else raise EvalError, "Unknown condition type: #{cond.class}"
      end
    end

    # The values of an aggregate in a row. When the path goes through a list of objects, only the items that
    # meet the item-level conditions of cond count.
    def aggregate_values(row, agg_path, cond)
      top = agg_path[0]
      return path_values(row, agg_path) unless row.is_a?(Hash) && row[top].is_a?(Array)

      sub_path = agg_path.drop(1)
      row[top].flat_map do |item|
        matches = true
        if cond
          begin
            matches = eval_cond(cond, { top => [item] })
          rescue EvalError
            matches = true # the condition reads fields outside this item
          end
        end
        matches ? path_values(item, sub_path) : []
      end
    end

    # Finds (or checks) the top-level column whose values identify each row: id, *_id or *Id, never empty and
    # all different. Raises ArgumentError for an id_column the data does not have.
    def find_id_column(data, id_column = nil)
      unless data.is_a?(Array) && !data.empty? && data[0].is_a?(Hash)
        raise ArgumentError, "id_column '#{id_column}' not found in data" unless id_column.nil?

        return nil
      end
      cols = data[0].keys
      unless id_column.nil?
        raise ArgumentError, "id_column '#{id_column}' not found in data" unless cols.include?(id_column)

        return id_column
      end
      cols.each do |c|
        lower = c.to_s.downcase
        next unless lower == "id" || lower.end_with?("_id") || c.to_s.end_with?("Id")

        vals = data.map { |row| row.is_a?(Hash) ? row[c] : raise(EvalError, "a row is not an object") }
        next if vals.any? { |v| v.nil? || v == "" || (v.is_a?(Float) && v.nan?) }
        return c if vals.map { |v| py_str(v) }.uniq.length == data.length
      end
      nil
    end

    # A number as the decimal it prints as: 0.1 is 1/10 and 1e308 is 10**308 (not the float's binary value).
    def as_written(x) = x.is_a?(Integer) ? x : Rational(x.to_s)

    # Plain decimal digits of a Rational whose denominator is a product of 2s and 5s: no exponent, no
    # trailing zeros.
    def plain(r)
      return r.to_i.to_s if r.denominator == 1

      places = 0
      places += 1 until (r * (10**places)).denominator == 1
      digits = (r.abs * (10**places)).to_i.to_s.rjust(places + 1, "0")
      text = "#{digits[0...-places]}.#{digits[-places..]}".sub(/0+\z/, "").chomp(".")
      r.negative? ? "-#{text}" : text
    end

    # A sum without floating-point drift: each value adds as the decimal it is written as, so 0.1 + 0.2 is
    # 0.3. The result is a Float when a Float holds the total exactly, else an Integer for a whole total, else
    # its decimal digits as a String ("10000000000000000.5"), as in the other SDKs.
    def exact_sum(values)
      return values.sum if values.all?(Integer)

      total = values.sum(Rational(0)) { |v| as_written(v) }
      f = total.to_f
      return f if f.finite? && Rational(f.to_s) == total
      return total.to_i if total.denominator == 1

      plain(total)
    end

    # The mean of the exact total, rounded once.
    def exact_avg(values)
      (values.sum(Rational(0)) { |v| as_written(v) } / values.length).to_f
    end

    def success(value, matched, refs, capped)
      { ok: true, value: value, matched_rows: matched, row_refs: refs, row_refs_capped: capped, error: nil }
    end

    def failure(error)
      { ok: false, value: nil, matched_rows: 0, row_refs: [], row_refs_capped: false, error: error }
    end

    # Parses expr and evaluates it over data (an Array of Hashes with String keys, or one Hash). Returns
    # { ok:, value:, matched_rows:, row_refs:, row_refs_capped:, error: }. Never raises: a bad expression or
    # data gives ok: false and an error message.
    #
    # row_refs (the ID, or else the index, of up to 1,000 rows that passed the filter) is filled only when
    # with_refs is true: finding the ID column costs a pass over the data.
    def run_compute(expr, data, with_refs: false)
      unless data.is_a?(Array)
        return failure("Data must be a list of records") unless data.is_a?(Hash)

        data = [data]
      end
      return failure("Dataset exceeds maximum limit of 1,000,000 rows") if data.length > MAX_DATASET_ROWS
      return failure("Expression too long") if !expr.is_a?(String) || expr.length > MAX_EXPRESSION

      begin
        query = parse_expression(expr)
      rescue ExpressionError => e
        return failure(e.message) if ["Expression too long", "Expression nested too deeply"].include?(e.message)

        return failure("Parse error: #{e.message}")
      rescue StandardError => e
        return failure("Parse error: #{e.message}")
      end
      resolve_query(query, data)
      evaluate(query, data, with_refs: with_refs)
    end

    def evaluate(query, data, with_refs: false)
      return evaluate_ratio(query.agg, data, with_refs) if query.agg.is_a?(Ratio)

      agg = query.agg
      name = agg.name
      if data.empty?
        return success(0, 0, [], false) if %w[count count_distinct sum].include?(name)
        return success(nil, 0, [], false) if %w[avg min max median].include?(name)

        many = agg.rank_all || !agg.having.nil? || (agg.limit || 1) > 1
        return success(many ? [] : nil, 0, [], false)
      end

      paths = []
      if agg.is_a?(GroupBy)
        paths << agg.group_path
        paths << agg.agg.path if agg.agg.path
      elsif agg.path
        paths << agg.path
      end
      paths.concat(cond_paths(query.cond)) if query.cond
      paths.each { |p| validate_path(p, data) }

      rows = query.cond.nil? ? data : data.select { |row| eval_cond(query.cond, row) }
      matched = rows.length
      refs = []
      if with_refs
        id_col = find_id_column(data)
        data.each_with_index do |row, idx|
          break if refs.length >= ROW_REFS_CAP
          next unless query.cond.nil? || eval_cond(query.cond, row)

          refs << (!id_col.nil? && row.is_a?(Hash) && row.key?(id_col) ? row[id_col] : idx)
        end
      end
      capped = with_refs && matched > ROW_REFS_CAP
      ok = ->(value) { success(value, matched, refs, capped) }

      return ok.call(matched) if name == "count"

      if name == "count_distinct"
        seen = {}
        rows.each do |r|
          aggregate_values(r, agg.path, query.cond).each do |v|
            next if v.nil?

            raise TypeError, "unhashable type: '#{py_type(v)}'" if v.is_a?(Array) || v.is_a?(Hash)

            v = v.to_i if v.is_a?(Float) && v.finite? && v == v.floor
            seen[[py_type(v), v]] = true
          end
        end
        return ok.call(seen.size)
      end

      return evaluate_group_by(agg, query.cond, rows, ok) if agg.is_a?(GroupBy)

      values = []
      rows.each do |r|
        aggregate_values(r, agg.path, query.cond).each do |v|
          next if v.nil?

          if v.is_a?(String) && %w[min max].include?(name)
            values << v # text and ISO timestamps compare as text
            next
          end
          return failure("Non-numeric value in #{name}: #{py_str(v)}") unless num?(v)

          values << v
        end
      end
      if !values.empty? && %w[min max].include?(name)
        n_text = values.count { |v| v.is_a?(String) }
        return failure("Mixed text and numbers in #{name}") if n_text.positive? && n_text < values.length
      end
      if values.any? { |v| v.is_a?(Float) && !v.finite? }
        return failure("Value out of range in #{name}: a value is not a finite number")
      end

      case name
      when "sum" then ok.call(values.empty? ? 0 : exact_sum(values))
      when "avg"
        return ok.call(nil) if values.empty?

        avg = exact_avg(values)
        return failure("Value out of range in avg: the result is not a finite number") unless avg.finite?

        ok.call(avg)
      when "min" then ok.call(values.empty? ? nil : first_extreme(values) { |a, b| a < b })
      when "max" then ok.call(values.empty? ? nil : first_extreme(values) { |a, b| a > b })
      when "median"
        return ok.call(nil) if values.empty?

        sorted = values.sort
        mid = sorted.length / 2
        ok.call(sorted.length.odd? ? sorted[mid] : sorted[mid - 1].fdiv(2) + sorted[mid].fdiv(2))
      else failure("Unknown aggregate #{name}")
      end
    rescue EvalError => e
      failure(e.message)
    rescue StandardError => e
      failure("Evaluation error: #{e.message}")
    end

    # The first value that no later value beats (as Python's min and max pick).
    def first_extreme(values)
      best = values[0]
      values.each { |v| best = v if yield(v, best) }
      best
    end

    # Groups compare as Python dict keys do: 1, 1.0 and true are one key.
    def group_key(v)
      raise TypeError, "unhashable type: '#{py_type(v)}'" if v.is_a?(Array) || v.is_a?(Hash)
      return 1 if v == true
      return 0 if v == false
      return v.to_i if v.is_a?(Float) && v.finite? && v == v.floor

      v
    end

    def evaluate_group_by(g, cond, rows, ok)
      groups = {}
      rows.each do |r|
        path_values(r, g.group_path).each do |v|
          next if v.nil?

          (groups[group_key(v)] ||= [v, []])[1] << r
        end
      end
      return ok.call(nil) if groups.empty?

      sub = g.agg
      scores = [] # [score, index, key]
      groups.values.each_with_index do |(key, group_rows), idx|
        if sub.name == "count"
          score = group_rows.length.to_f
        else
          vals = []
          group_rows.each do |r|
            aggregate_values(r, sub.path, cond).each do |v|
              next if v.nil?
              return failure("Non-numeric value in #{sub.name}: #{py_str(v)}") unless num?(v)

              vals << v
            end
          end
          score = if vals.empty? then sub.name == "sum" ? 0.0 : nil
                  elsif vals.any? { |v| v.is_a?(Float) && !v.finite? }
                    total = vals.inject(0.0) { |a, v| a + v.to_f }
                    sub.name == "sum" ? total : total / vals.length
                  else
                    # the exact total, rounded once: groups rank by the totals they report
                    total = vals.sum(Rational(0)) { |v| as_written(v) }
                    (sub.name == "sum" ? total : total / vals.length).to_f
                  end
        end
        scores << [score, idx, key] unless score.nil?
      end

      unless g.having.nil?
        op, bound = g.having
        return ok.call(scores.select { |s, _i, _k| compare_values(s, op, bound) }.map { |e| e[2] })
      end
      return ok.call(scores.sort_by { |s, i, _k| [-s, i] }.map { |e| e[2] }) if g.rank_all

      if g.limit && g.limit > 1
        sign = g.order == "top" ? -1 : 1
        ordered = scores.sort_by { |s, i, _k| [sign * s, i] }
        if ordered.length > g.limit && ordered[g.limit - 1][0] == ordered[g.limit][0]
          cut = ordered[g.limit - 1][0]
          tied = ordered.select { |s, _i, _k| s == cut }.map { |e| py_str(e[2]) }
          return failure("Tie at position #{g.limit} between groups: #{tied.join(', ')}")
        end
        return ok.call(ordered.first(g.limit).map { |e| e[2] })
      end
      return ok.call(nil) if scores.empty?

      ordered = scores.sort_by { |s, i, _k| [g.order == "top" ? -s : s, i] }
      best = ordered[0][0]
      tied = ordered.select { |s, _i, _k| s == best }
      if tied.length > 1
        return failure("Tie between groups: #{tied.sort_by { |e| e[1] }.map { |e| py_str(e[2]) }.join(', ')}")
      end

      ok.call(ordered[0][2])
    end

    def evaluate_ratio(r, data, with_refs)
      if r.den.nil? && r.num.agg.name != "count"
        # percent(A) divides by the row count, which only makes sense when A counts rows
        return failure("#{r.name} of #{r.num.agg} needs a denominator, for example " \
                       "#{r.name}(#{r.num}, #{r.num.agg})")
      end
      num = evaluate(r.num, data, with_refs: with_refs)
      return num unless num[:ok]

      if r.den.nil?
        den_value = data.length
      else
        den = evaluate(r.den, data)
        return den unless den[:ok]

        den_value = den[:value]
      end
      num_value = num[:value]
      [num_value, den_value].each do |v|
        return failure("#{r.name} needs numeric parts, got #{py_repr(v)}") unless num?(v)
      end
      return failure("#{r.name}: the denominator is 0") if den_value.zero?

      value = num_value.fdiv(den_value)
      success(r.percent ? value * 100 : value, num[:matched_rows], num[:row_refs], num[:row_refs_capped])
    end

    # ------------------------------------------------------------------ independent check
    #
    # A second, deliberately simple evaluator. It shares only the parser with run_compute: conditions and
    # aggregates are recomputed with plain loops over plain top-level fields. Anything it cannot recompute
    # exactly (nested paths, list fields, group-by, values of mixed types) is "not checked", never "passed".

    def flat(row, path)
      raise NotCheckable, "nested path" if path.length != 1 || !row.is_a?(Hash)

      v = row[path[0]]
      raise NotCheckable, "list or object field" if v.is_a?(Array) || v.is_a?(Hash)

      v
    end

    def same_kind?(a, b) = (num?(a) && num?(b)) || py_type(a) == py_type(b)

    def holds(c, row)
      case c
      when And then holds(c.left, row) && holds(c.right, row)
      when Or then holds(c.left, row) || holds(c.right, row)
      when Not then !holds(c.inner, row)
      when IsNull then flat(row, c.path).nil?
      when IsNotNull then !flat(row, c.path).nil?
      when IsMissing, IsPresent
        raise NotCheckable, "nested path" if c.path.length != 1 || !row.is_a?(Hash)

        row.key?(c.path[0]) == c.is_a?(IsPresent)
      when In
        v = flat(row, c.path)
        return false if v.nil?

        c.choices.each do |t|
          raise NotCheckable, "mixed types" if !t.nil? && !same_kind?(v, t)
          return true if v == t
        end
        false
      when Compare
        v = flat(row, c.path)
        t = c.value
        if v.nil? || t.nil?
          return v.nil? && t.nil? if c.op == "="
          return !(v.nil? && t.nil?) if c.op == "!="

          return false
        end
        raise NotCheckable, "mixed types" if !same_kind?(v, t) || (bool?(v) && !["=", "!="].include?(c.op))

        case c.op
        when "=" then v == t
        when "!=" then v != t
        when "<" then v < t
        when "<=" then v <= t
        when ">" then v > t
        else v >= t
        end
      else raise NotCheckable, c.class.name.split("::").last
      end
    end

    # The exact total of the values as written (0.001 + 1e14 - 1e14 is 0.001), kept apart from exact_sum.
    def written_total(values) = values.sum(Rational(0)) { |v| v.is_a?(Integer) ? v : Rational(v.to_s) }

    def whole?(v) = v.is_a?(Integer) || (v.is_a?(Float) && v.finite? && v == v.floor)

    def recompute(q, data)
      agg = q.agg
      if agg.is_a?(Ratio)
        num = recompute(agg.num, data)
        den = agg.den.nil? ? data.length : recompute(agg.den, data)
        raise NotCheckable, "ratio part is not a number" if !num?(num) || !num?(den) || den.zero?

        return num.fdiv(den) * (agg.percent ? 100 : 1)
      end
      raise NotCheckable, "group-by" unless agg.is_a?(Agg)

      rows = data.select { |r| q.cond.nil? || holds(q.cond, r) }
      return rows.length if agg.name == "count"

      values = rows.map { |r| flat(r, agg.path) }.compact
      if agg.name == "count_distinct"
        raise NotCheckable, "mixed types" if values.any? { |v| bool?(v) } && values.any? { |v| num?(v) }

        return values.map { |v| num?(v) ? ["n", v.to_f] : [py_type(v), v] }.uniq.length
      end
      if %w[min max].include?(agg.name) && !values.empty? && values.all?(String)
        return agg.name == "min" ? values.min : values.max
      end
      raise NotCheckable, "non-numeric values" unless values.all? { |v| num?(v) }
      raise NotCheckable, "value out of range" if values.any? { |v| v.is_a?(Float) && !v.finite? }

      if agg.name == "sum"
        # whole numbers are recounted exactly (a float whole number as the integer it prints as), so a total
        # past 2**53 cannot agree with a rounded one
        return values.sum { |v| v.is_a?(Integer) ? v : Rational(v.to_s).to_i } if values.all? { |v| whole?(v) }

        return written_total(values).to_f
      end
      return nil if values.empty?

      case agg.name
      when "avg" then (written_total(values) / values.length).to_f
      when "min" then first_extreme(values) { |a, b| a < b }
      when "max" then first_extreme(values) { |a, b| a > b }
      when "median"
        s = values.sort
        m = s.length / 2
        s.length.odd? ? s[m] : (s[m - 1] + s[m]).fdiv(2)
      else raise NotCheckable, agg.name
      end
    end

    WHOLE = /\A-?\d+\z/
    DECIMAL = /\A-?\d+(\.\d+)?\z/

    def close?(a, b)
      return a.nil? && b.nil? if a.nil? || b.nil?
      return a == b if a.is_a?(String) && b.is_a?(String)

      if a.is_a?(String) || b.is_a?(String)
        # an exact total given as digits against a number: whole numbers must match exactly, decimals within
        # tolerance
        text, n = a.is_a?(String) ? [a, b] : [b, a]
        return whole?(n) && n.to_i == text.to_i if WHOLE.match?(text)
        return false unless DECIMAL.match?(text)

        a = Float(text)
        b = n
      end
      return a == b if a.is_a?(Integer) && b.is_a?(Integer)

      if a.is_a?(Integer) != b.is_a?(Integer) && (a.abs > 2**53 || b.abs > 2**53)
        x, y = a.is_a?(Integer) ? [a, b] : [b, a]
        return y.is_a?(Float) && whole?(y) && x == y.to_i
      end
      (a - b).abs <= 1e-9 * [1.0, a.abs, b.abs].max
    end

    # Recomputes expr over data independently of run_compute. Returns "passed", "mismatch: ..." or
    # "not checked: <reason>" (for queries outside the simple evaluator: nested paths, list fields, group-by,
    # mixed types). Never raises.
    def verify_result(expr, data, value)
      begin
        rows = if data.is_a?(Array) then data
               elsif data.is_a?(Hash) then [data]
               end
        return "not checked: data is not a list of records" if rows.nil?

        q = parse_expression(expr)
        resolve_query(q, rows)
        expected = recompute(q, rows)
      rescue NotCheckable => e
        return "not checked: #{e.message}"
      rescue StandardError => e
        return "not checked: #{e.class.name.split('::').last}"
      end
      return "not checked: non-numeric result" if bool?(value) || !(value.nil? || num?(value) || value.is_a?(String))

      close?(value, expected) ? "passed" : "mismatch: compute=#{py_repr(value)}, recount=#{py_repr(expected)}"
    rescue StandardError => e
      "not checked: #{e.class.name.split('::').last}"
    end

    # ------------------------------------------------------------------ schema card

    ISO_TS = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})\n?\z/

    def explore(obj, prefix = "")
      return [] unless obj.is_a?(Hash)

      obj.flat_map do |k, v|
        p = prefix.empty? ? k.to_s : "#{prefix}.#{k}"
        if v.is_a?(Hash)
          explore(v, p)
        elsif v.is_a?(Array)
          ["#{p}[]"] + (v[0].is_a?(Hash) ? explore(v[0], "#{p}[]") : [])
        else
          [p]
        end
      end
    end

    def card_single(r, parts)
      return r if r.nil? || parts.empty?

      curr = parts[0].delete_suffix("[]")
      r.is_a?(Hash) ? card_single(r[curr], parts.drop(1)) : nil
    end

    def card_values(r, parts)
      return [] if r.nil? || parts.empty?

      curr = parts[0]
      rest = parts.drop(1)
      return [] unless r.is_a?(Hash)

      if curr.end_with?("[]")
        v = r[curr.delete_suffix("[]")]
        return [] unless v.is_a?(Array)

        v.flat_map { |item| rest.empty? ? [item] : card_values(item, rest) }
      else
        val = r[curr]
        return val.nil? ? [] : [val] if rest.empty?

        card_values(val, rest)
      end
    end

    def card_number(n) = n.to_i == n ? n.to_i.to_s : py_str(n)

    # A short description of a table for a compute prompt: the row count and, per column, its type, nulls
    # and a range or examples. The same bytes in every SDK.
    def generate_schema_card(data)
      return "Table: 0 rows\nColumns:" unless data.is_a?(Array) && !data.empty?

      lines = ["Table: #{data.length} rows", "Columns:"]
      cols = []
      data.first(50).each { |r| explore(r).each { |p| cols << p unless cols.include?(p) } }

      cols.each do |col|
        missing = 0
        if col.end_with?("[]")
          base = col.delete_suffix("[]").split(".")
          lens = []
          nulls = 0
          data.each do |r|
            v = card_single(r, base)
            v.is_a?(Array) ? lens << v.length : nulls += 1
          end
          type = "list of #{lens.min || 0}..#{lens.max || 0}"
          type += ", nulls: #{nulls}" if nulls.positive?
          lines << "- #{col} (#{type})"
          next
        end

        parts = col.split(".")
        vals = data.flat_map { |r| card_values(r, parts) }
        nulls = 0
        if col.include?("[]")
          idx = col.index("[]")
          list_parts = col[0...idx].split(".")
          sub_parts = idx + 3 < col.length ? col[(idx + 3)..].split(".") : []
          data.each do |r|
            objs = [r]
            list_parts.each { |p| objs = objs.select { |o| o.is_a?(Hash) && o.key?(p) }.map { |o| o[p] } }
            objs.each do |o|
              next unless o.is_a?(Array)

              o.each do |item|
                item_vals = card_values(item, sub_parts)
                nulls += 1 if item_vals.empty? || item_vals.any?(&:nil?)
              end
            end
          end
        else
          data.each do |r|
            unless field_present(r, parts).any?
              missing += 1 # the field is not there at all
              next
            end
            row_vals = card_values(r, parts)
            nulls += 1 if row_vals.empty? || row_vals.any?(&:nil?)
          end
        end

        present = vals.compact
        if present.empty?
          type = "null"
          desc = "null [all null]"
        elsif present.all? { |v| bool?(v) }
          type = "boolean"
          desc = "[#{[false, true].select { |b| present.include?(b) }.join(', ')}]"
        elsif present.all? { |v| num?(v) }
          type = "number"
          examples = []
          present.each do |v|
            f = card_number(v)
            examples << f unless examples.include?(f)
            break if examples.length == 3
          end
          desc = "#{card_number(first_extreme(present) { |a, b| a < b })}.." \
                 "#{card_number(first_extreme(present) { |a, b| a > b })} [e.g. #{examples.join(', ')}]"
        else
          type = "string"
          distinct = present.map { |v| py_str(v) }.uniq
          desc = if distinct.length <= 30
                   "[#{distinct.sort.map { |s| json_string(s) }.join(', ')}]"
                 elsif distinct.all? { |v| ISO_TS.match?(v) }
                   "#{distinct.length} timestamps, #{distinct.min}..#{distinct.max}"
                 else
                   "#{distinct.length} values [e.g. #{distinct.first(3).map { |s| json_string(s) }.join(', ')}]"
                 end
        end
        type += ", nulls: #{nulls}" if nulls.positive?
        type += ", missing: #{missing}" if !col.include?("[]") && missing.positive?
        lines << "- #{col} (#{type}): #{desc}"
      end
      lines.join("\n")
    end

    # ------------------------------------------------------------------ prompts and answers

    ANSWER_FORMAT = /[[:space:]]*(?:Respond|Reply|Answer) (?:with )?only[^.?!]*[.?!]?[[:space:]]*\z/i
    SPACE = "[[:space:]\u001c-\u001f]"
    LINE_BREAK = /\r\n|[\n\r\v\f\u001c-\u001e\u0085\u2028\u2029]/

    def strip(s) = s.gsub(/\A#{SPACE}+|#{SPACE}+\z/o, "")

    # The question without a trailing answer-format sentence ("Respond with only the number."): the compute
    # prompt asks for an expression, and models obey the last instruction they read.
    def question_for_compute(question)
      q = question ? strip(question.to_s) : ""
      stripped = strip(q.sub(ANSWER_FORMAT, ""))
      stripped.empty? ? q : stripped
    end

    # The prompt that asks a model for a query expression. view: :schema (default) sends the schema card of
    # data, no rows; view: :full sends the data itself as a JDogo AUTO data block (the instruction, "Data (N
    # rows):" and the readable JDogo text, as in the other SDKs' query prompt). Any other view raises
    # ArgumentError.
    def format_compute_prompt(question, data, view: :schema)
      q = question_for_compute(question)
      case view.to_s
      when "schema" then "#{COMPUTE_INSTRUCTION}\n\nSchema:\n#{generate_schema_card(data)}\n\nQuestion: #{q}"
      when "full" then "#{COMPUTE_INSTRUCTION}\n\n#{DataPrompt.data_block(data)}\n\nQuestion: #{q}"
      else raise ArgumentError, "Unknown view: #{view}. Expected 'schema' or 'full'."
      end
    end

    # The routing prompt: an expression when the grammar can answer the question, else NEED_ROWS.
    def format_routing_prompt(question, data)
      "#{COMPUTE_ROUTING_INSTRUCTION}\n\n#{generate_schema_card(data)}\n\nQuestion: #{question_for_compute(question)}"
    end

    # The query expression in a model reply, or nil (for NEED_ROWS, or when no whole line parses). Code
    # fences, a leading label ("Expression:", "Query:", "Answer:", "Compute:"), backticks and a trailing period
    # are stripped first.
    def parse_compute_answer(text)
      return nil if text.nil? || text.empty? || need_rows?(text)

      cleaned = strip(text)
      fence = cleaned.match(/```(?:[a-zA-Z0-9_]*\n)?(.*?)```/m)
      cleaned = strip(fence[1]) if fence
      cleaned.split(LINE_BREAK).each do |raw|
        line = strip(raw)
        next if line.empty?

        line = strip(line.sub(/\A(?:expression|query|answer|compute)#{SPACE}*:#{SPACE}*/io, ""))
        line = strip(line[1...-1]) if line.length >= 2 && line.start_with?("`") && line.end_with?("`")
        line = strip(line[0...-1]) if line.end_with?(".")
        line = strip(line[1...-1]) if line.length >= 2 && line.start_with?("`") && line.end_with?("`")
        next if line.empty?

        begin
          parse_expression(line)
          return line
        rescue ExpressionError
          next
        end
      end
      nil
    end

    # ------------------------------------------------------------------ Python-compatible text
    # Messages and schema cards print values as the Python reference does, so every SDK writes the same text.

    def py_type(v)
      case v
      when nil then "NoneType"
      when true, false then "bool"
      when Integer then "int"
      when Float then "float"
      when String then "str"
      when Array then "list"
      when Hash then "dict"
      else v.class.name
      end
    end

    def py_str(v)
      case v
      when String then v
      when Float then py_float(v)
      when nil, true, false, Integer, Array, Hash then py_repr(v)
      else v.to_s
      end
    end

    def py_repr(v)
      case v
      when nil then "None"
      when true then "True"
      when false then "False"
      when Float then py_float(v)
      when String
        q = v.include?("'") && !v.include?('"') ? '"' : "'"
        body = v.gsub("\\", "\\\\\\\\").gsub("\n", "\\n").gsub("\r", "\\r").gsub("\t", "\\t")
        "#{q}#{q == "'" ? body.gsub("'", "\\\\'") : body}#{q}"
      when Array then "[#{v.map { |x| py_repr(x) }.join(', ')}]"
      when Hash then "{#{v.map { |k, x| "#{py_repr(k)}: #{py_repr(x)}" }.join(', ')}}"
      else v.to_s
      end
    end

    # A Float as Python's repr writes it: shortest digits, fixed notation from 1e-4 up to 1e16.
    def py_float(f)
      return "nan" if f.nan?
      return f.positive? ? "inf" : "-inf" if f.infinite?

      sign = f.negative? || (f.zero? && (1.0 / f).negative?) ? "-" : ""
      text = f.abs.to_s
      mantissa, exp = text.split("e")
      int_part, frac_part = mantissa.split(".")
      digits = "#{int_part}#{frac_part}"
      point = int_part.length + exp.to_i
      lead = digits[/\A0*/].length
      digits = digits[lead..].sub(/0+\z/, "")
      point -= lead
      return "#{sign}0.0" if digits.empty?

      if point > -4 && point <= 16
        body = if point <= 0 then "0.#{'0' * -point}#{digits}"
               elsif point >= digits.length then "#{digits}#{'0' * (point - digits.length)}.0"
               else
                 "#{digits[0...point]}.#{digits[point..]}"
               end
        return "#{sign}#{body}"
      end
      e = point - 1
      "#{sign}#{digits[0]}#{".#{digits[1..]}" if digits.length > 1}e#{e.negative? ? '-' : '+'}" \
        "#{e.abs.to_s.rjust(2, '0')}"
    end

    # A JSON string with every non-ASCII character escaped (Python's json.dumps).
    def json_string(s)
      out = +"\""
      s.each_char do |c|
        o = c.ord
        out << case c
               when '"' then "\\\""
               when "\\" then "\\\\"
               when "\n" then "\\n"
               when "\r" then "\\r"
               when "\t" then "\\t"
               when "\b" then "\\b"
               when "\f" then "\\f"
               else
                 if o < 0x20 || (o > 0x7f && o <= 0xffff) then format("\\u%04x", o)
                 elsif o > 0xffff
                   o -= 0x10000
                   format("\\u%04x\\u%04x", 0xd800 + (o >> 10), 0xdc00 + (o & 0x3ff))
                 else
                   c
                 end
               end
      end
      out << "\""
    end

    # A literal in an expression: strings as JSON, other values as Python prints them.
    def literal(v) = v.is_a?(String) ? json_string(v) : py_str(v)
  end
end
