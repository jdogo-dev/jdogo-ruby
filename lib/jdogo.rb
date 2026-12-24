# frozen_string_literal: true

require_relative "jdogo/version"
require_relative "jdogo/text"
require_relative "jdogo/number"
require_relative "jdogo/time_column"
require_relative "jdogo/value"
require_relative "jdogo/encoder"
require_relative "jdogo/readable"
require_relative "jdogo/decoder"
require_relative "jdogo/legacy"
require_relative "jdogo/compute"
require_relative "jdogo/data_prompt"

# JDogo reads and writes JDogo, a compact, lossless text format for JSON-like data, aimed at LLM
# prompts and APIs. It implements JDogo spec 2.3.2 and writes the same bytes as the Java, Python,
# TypeScript, Go, Dart and Swift SDKs on every shared conformance vector.
#
# A list of objects becomes a table whose structure appears once, in a header:
#
#   rows = [{ "id" => 1, "name" => "Ana", "city" => "Paris" },
#           { "id" => 2, "name" => "Bo", "city" => "Oslo" }]
#   text = JDogo.encode(rows) # => "@id,name,city\n1,Ana,Paris\n2,Bo,Oslo"
#   JDogo.decode(text)        # => the same rows
#   JDogo.encode(rows, mode: :readable) # full keys and values, for logs
#
# Decoded values are plain Ruby: nil, true, false, String, Integer (any size), Float, Array and Hash
# (String keys, in the order they were written). The encoders also accept Symbols, Hashes with Symbol
# keys, other Numerics and objects that respond to as_json or to_h.
module JDogo
  # The JDogo specification this library implements.
  SPEC_VERSION = "2.3.2"

  # Default limits of the readers, the same in every SDK: documents nested deeper than 64 levels or
  # holding more than 100,000 items in one list are refused. The encoders refuse values nested deeper
  # than MAX_DEPTH, so they never write text a reader would reject.
  MAX_DEPTH = 64
  MAX_COLLECTION = 100_000
  # Characters a document may copy through column constants, dictionaries, prefixes, suffixes and '^'
  # cells (spec 2.3.2 section 8), counted in bytes.
  MAX_EXPANSION = 50_000_000

  # The forms JDogo.encode writes, the same three in every JDogo SDK.
  MODES = %i[compact readable typed].freeze

  module_function

  # ---------------------------------------------------------------- writing

  # Returns the JDogo text for value, by default the compact document: the lossless default format, the
  # same bytes the other SDKs write. JDogo.decode gives the value back.
  #
  # mode: :compact (default), :readable (full keys and values, for logs and prompts) or :typed (the
  # compact text after a '!JDOGO/2 @doc' line), as in every JDogo SDK; a String works too.
  # time_deltas: writes columns of canonical UTC timestamps ('2026-11-01T08:05:51Z', or with exactly
  # three fraction digits) as '+t' / '+t3' differences (spec 2.2), in :compact mode only. Readers that
  # only know spec 2.1 reject such documents, so turn it on once every reader is on 2.2.
  # Raises ArgumentError for an unknown mode, or time_deltas with a mode other than :compact.
  def encode(value, mode: :compact, time_deltas: false)
    mode = mode.to_s.to_sym if mode.is_a?(String)
    raise ArgumentError, "unknown mode #{mode.inspect}: use :compact, :readable or :typed" unless MODES.include?(mode)
    raise ArgumentError, "time_deltas works with mode :compact only" if time_deltas && mode != :compact

    normalized = Value.normalize(value)
    case mode
    when :readable then ReadableEncoder.encode(normalized, "", false)
    when :typed
      return "#{Legacy::TYPED_V1_HEADER}\nnull" if value.nil?

      "#{Legacy::TYPED_DOC_MARKER}\n#{Encoder.encode_compact(normalized, false)}"
    else Encoder.encode_compact(normalized, time_deltas)
    end
  end

  # Returns typed JDogo: the line '!JDOGO/2 @doc' followed by the compact document. nil is written as
  # '!JDOGO/2 @mode TYPED' and a line 'null', as Java writes it.
  #
  # Deprecated since 3.0: use JDogo.encode(value, mode: :typed). Kept until 3.1.
  def encode_typed(value, time_deltas: false)
    warn("JDogo.encode_typed is deprecated: use JDogo.encode(value, mode: :typed)", category: :deprecated, uplevel: 1)
    text = encode(value, time_deltas: time_deltas)
    return "#{Legacy::TYPED_V1_HEADER}\nnull" if value.nil?

    "#{Legacy::TYPED_DOC_MARKER}\n#{text}"
  end

  # Writes one value on one line, readable on its own (spec 2.1 section 2): a context value or a tool
  # payload. A string that would start a document, or read as another type, is quoted.
  def encode_value(value)
    Encoder.write_inline(Value.normalize(value), false, true)
  end

  # Returns readable JDogo: full key names and values, with no differences, dictionaries or ditto
  # marks. It is larger than encode's output but easy to read in logs and prompts, and every reader
  # decodes it. The output is the same as Java's DocCodec.encodeLegibleKeys, Python's encode_readable
  # and TypeScript's encodeReadable.
  #
  # question: keeps columns verbatim when the question quotes one of their values, so a model can match
  # the text it was asked about. dense_rows: keeps wide sparse rows as one table instead of '@:' record
  # lines.
  def encode_readable(value, question: nil, dense_rows: false)
    q = question.nil? ? "" : Text.valid_text(question.to_s)
    ReadableEncoder.encode(Value.normalize(value), q, dense_rows)
  end

  # ---------------------------------------------------------------- reading

  # Reads JDogo text, the same in every JDogo SDK: compact, readable and typed ('!JDOGO/2') text, any
  # JSON, and text written by JDogo 1.x when it is not a valid document and carries a 1.x marker (spec
  # 2.1 section 10). A byte-order mark is ignored and empty or whitespace-only text reads as nil.
  # Invalid text raises JDogo::ParseError, a limit JDogo::LimitError; decode never makes up values.
  #
  # document_only: reads compact and readable documents and JSON only, as decode did in 2.x: typed and
  # 1.x text raise JDogo::ParseError. For input that must be a document.
  def decode(text, max_depth: MAX_DEPTH, max_collection: MAX_COLLECTION, max_expansion: MAX_EXPANSION,
             document_only: false)
    return Decoder.decode(text_arg(text), max_depth, max_collection, max_expansion) if document_only

    text = Text.valid_text(text_arg(text)).delete_prefix("\uFEFF")
    legacy = Legacy.new(max_depth, max_collection, max_expansion)
    return legacy.decode_typed(text) if Legacy.trim_space(text).start_with?("!JDOGO/2")

    begin
      Decoder.decode(text, max_depth, max_collection, max_expansion)
    rescue ParseError # a limit is the answer, not a sign of 1.x text
      raise unless Legacy.looks_v1?(text)

      legacy.decode_v1(text)
    end
  end

  # JDogo.decode, under its 2.x name.
  #
  # Deprecated since 3.0: use JDogo.decode, which reads the same text. Kept until 3.1.
  def read(text, max_depth: MAX_DEPTH, max_collection: MAX_COLLECTION)
    warn("JDogo.read is deprecated: use JDogo.decode", category: :deprecated, uplevel: 1)
    decode(text, max_depth: max_depth, max_collection: max_collection)
  end

  # Ruby-style names: JDogo.dump writes compact JDogo, JDogo.load reads any JDogo text (JDogo.decode).
  def dump(value, time_deltas: false) = encode(value, time_deltas: time_deltas)

  def load(text, max_depth: MAX_DEPTH, max_collection: MAX_COLLECTION, max_expansion: MAX_EXPANSION)
    decode(text, max_depth: max_depth, max_collection: max_collection, max_expansion: max_expansion)
  end

  # ---------------------------------------------------------------- JSON and equality helpers

  # Reads JSON text into the value model: object keys in order, integers of any size kept exactly.
  def parse_json(text) = Value.parse_json(text_arg(text))

  # Writes a value as compact JSON, object keys in order; NaN and infinities as null.
  def generate_json(value) = Value.generate_json(value)

  # Whether a and b are the same JSON value: numbers compare by value (5 and 5.0 are equal, as spec 2.1
  # rule 5.2 says), objects by their keys in order and their values.
  def same_value?(a, b) = Value.same_json?(a, b)

  def text_arg(text)
    raise TypeError, "JDogo text must be a String, got #{text.class}" unless text.is_a?(String)

    text
  end
  private_class_method :text_arg
end
