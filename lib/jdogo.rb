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

# JDogo reads and writes JDogo, a compact, lossless text format for JSON-like data, aimed at LLM
# prompts and APIs. It implements JDogo spec 2.3.0 and writes the same bytes as the Java, Python,
# TypeScript, Go, Dart and Swift SDKs on every shared conformance vector.
#
# A list of objects becomes a table whose structure appears once, in a header:
#
#   rows = [{ "id" => 1, "name" => "Ana", "city" => "Paris" },
#           { "id" => 2, "name" => "Bo", "city" => "Oslo" }]
#   text = JDogo.encode(rows) # => "@id,name,city\n1,Ana,Paris\n2,Bo,Oslo"
#   JDogo.read(text)          # => the same rows
#
# Decoded values are plain Ruby: nil, true, false, String, Integer (any size), Float, Array and Hash
# (String keys, in the order they were written). The encoders also accept Symbols, Hashes with Symbol
# keys, other Numerics and objects that respond to as_json or to_h.
module JDogo
  # The JDogo specification this library implements.
  SPEC_VERSION = "2.3.0"

  # Default limits of the readers, the same in every SDK: documents nested deeper than 64 levels or
  # holding more than 100,000 items in one list are refused. The encoders refuse values nested deeper
  # than MAX_DEPTH, so they never write text a reader would reject.
  MAX_DEPTH = 64
  MAX_COLLECTION = 100_000

  module_function

  # ---------------------------------------------------------------- writing

  # Returns the compact JDogo document for value: the lossless default format, the same bytes the other
  # SDKs write. JDogo.read or JDogo.decode gives the value back.
  #
  # time_deltas: writes columns of canonical UTC timestamps ('2026-11-01T08:05:51Z', or with exactly
  # three fraction digits) as '+t' / '+t3' differences (spec 2.2). Readers that only know spec 2.1
  # reject such documents, so turn it on once every reader is on 2.2.
  def encode(value, time_deltas: false)
    Encoder.encode_compact(Value.normalize(value), time_deltas)
  end

  # Returns typed JDogo: the line '!JDOGO/2 @doc' followed by the compact document. nil is written as
  # '!JDOGO/2 @mode TYPED' and a line 'null', as Java writes it.
  def encode_typed(value, time_deltas: false)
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

  # Reads a JDogo document, which includes any JSON text. Empty or whitespace-only text reads as nil.
  # Text that is not a valid document raises JDogo::ParseError (JDogo::LimitError past the limits);
  # decode never falls back to a looser reading. Use JDogo.read to also accept typed JDogo and text
  # written by JDogo 1.x.
  def decode(text, max_depth: MAX_DEPTH, max_collection: MAX_COLLECTION)
    Decoder.decode(text_arg(text), max_depth, max_collection)
  end

  # The default reader (spec 2.1 section 10): it ignores a byte-order mark, reads typed JDogo
  # ('!JDOGO/2') and documents, and reads text as JDogo 1.x only when it is not a valid document and
  # carries a 1.x marker. Anything else that does not parse raises the document reader's error.
  def read(text, max_depth: MAX_DEPTH, max_collection: MAX_COLLECTION)
    text = Text.valid_text(text_arg(text)).delete_prefix("﻿")
    legacy = Legacy.new(max_depth, max_collection)
    return legacy.decode_typed(text) if Legacy.trim_space(text).start_with?("!JDOGO/2")

    begin
      Decoder.decode(text, max_depth, max_collection)
    rescue Error
      raise unless Legacy.looks_v1?(text)

      legacy.decode_v1(text)
    end
  end

  # Ruby-style names: JDogo.dump writes compact JDogo, JDogo.load reads any JDogo text.
  def dump(value, time_deltas: false) = encode(value, time_deltas: time_deltas)

  def load(text, max_depth: MAX_DEPTH, max_collection: MAX_COLLECTION)
    read(text, max_depth: max_depth, max_collection: max_collection)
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
