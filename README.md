# JDogo for Ruby

JDogo is a compact, lossless text format for JSON-like data, made for LLM prompts and APIs. A list of objects becomes a table whose structure appears once, in a header, and the rows hold only values:

```text
@id+,customer,status,total
1001,Customer 0,shipped,20
1,Customer 1,pending,25
1,Customer 2,shipped,30
```

`id+` stores each id as the difference from the one above.

This gem implements **JDogo spec 2.3.2**. It writes the same bytes as the [Java](https://github.com/jdogo-dev/jdogo-java), [Python](https://github.com/jdogo-dev/jdogo-python), [TypeScript](https://github.com/jdogo-dev/jdogo-js), [Go](https://github.com/jdogo-dev/jdogo-go), [Rust](https://github.com/jdogo-dev/jdogo-rust), [C#](https://github.com/jdogo-dev/jdogo-csharp), [Dart](https://github.com/jdogo-dev/jdogo-dart), [Swift](https://github.com/jdogo-dev/jdogo-swift) and [PHP](https://github.com/jdogo-dev/jdogo-php) SDKs on every shared vector in [jdogo-spec](https://github.com/jdogo-dev/jdogo-spec), and reads everything they write.

## Install

```bash
gem install jdogo
```

or in a Gemfile:

```ruby
gem "jdogo", "~> 3.0"
```

Ruby 3.1 or newer. No runtime dependencies.

## Quick start

```ruby
require "jdogo"

orders = [
  { id: 1001, status: "shipped", total: 20 },
  { id: 1002, status: "pending", total: 25.5 }
]

text = JDogo.encode(orders)
# => "@id,status,total\n1001,shipped,20\n1002,pending,25.5"

JDogo.decode(text)
# => [{"id"=>1001, "status"=>"shipped", "total"=>20}, {"id"=>1002, "status"=>"pending", "total"=>25.5}]
```

`JDogo.dump` and `JDogo.load` are the same as `encode` and `decode`, in the style of `JSON` and `Marshal`.

## Modes

| Method | Writes | Spec |
|---|---|---|
| `JDogo.encode(v)` | The compact document: column differences (`id+`), dictionaries (`status@a;b`), shared prefixes and suffixes (`email$@example.com`), constants (`n=42`), ditto marks (`^`). The default, lossless format. | 2.0, 2.3 |
| `JDogo.encode(v, time_deltas: true)` | The same, with columns of UTC timestamps stored as differences (`ts+t`, `ts+t3`). Readers on spec 2.1 reject them, so turn it on once every reader is on 2.2. | 2.2 |
| `JDogo.encode(v, mode: :readable)` | Readable JDogo: full keys and values, no differences or dictionaries; wide sparse rows as `@:` record lines. Larger, but easy to read in logs and prompts. `question:` and `dense_rows: true` match the other SDKs' prompt encoder. | 2.3 §3 |
| `JDogo.encode(v, mode: :typed)` | Typed JDogo: a line `!JDOGO/2 @doc`, then the compact document. | 2.0 §8 |
| `JDogo.encode_value(v)` | One value on one line, readable on its own (a context value, a tool payload). | 2.1 §2 |

| Method | Reads |
|---|---|
| `JDogo.decode(text)` | Everything, as in every JDogo SDK (spec 2.1 §10): ignores a byte-order mark, reads compact, readable and typed JDogo and any JSON, and falls back to the JDogo 1.x reader only when the text is not a valid document and carries a 1.x marker. |

The 3.0 names are the same in every JDogo SDK: `encode` with a `mode:` and `decode`. `JDogo.read` and `JDogo.encode_typed` still work but are deprecated until 3.1 (with `-W:deprecated`, Ruby prints a warning). In 2.x `decode` read documents and JSON only; it now also reads typed and 1.x text, and `JDogo.decode(text, document_only: true)` keeps the 2.x behaviour. `encode_readable(v, question: q, dense_rows: true)` stays for its options. An unknown mode, or `time_deltas` with a mode other than `:compact`, raises `ArgumentError`.

Malformed text raises `JDogo::ParseError`, whose `offset` is the byte offset; readers never invent values such as nulls for missing cells. Documents nested deeper than 64 levels or with more than 100,000 items in one list raise `JDogo::LimitError` (change the limits with `max_depth:` and `max_collection:`). The encoders refuse values nested deeper than 64 levels, so they never write text a reader would reject. Every error is a `JDogo::Error`.

## Values

Decoded values are plain Ruby:

| JSON | Ruby |
|---|---|
| null | `nil` |
| true, false | `true`, `false` |
| string | `String` (UTF-8) |
| integer | `Integer`, of any size (kept exactly) |
| other number | `Float` |
| list | `Array` |
| object | `Hash` with `String` keys, in the order they were written |

The encoders also take Symbols (written as strings), Hashes with Symbol or other keys (written with `to_s`), other `Numeric` values (as floats), and objects that respond to `as_json` or `to_h`, such as `Struct` and `Data` (members in order). Anything else raises `JDogo::EncodeError`. `JDogo.parse_json` and `JDogo.generate_json` convert between JSON text and these values with key order and big integers kept, and `JDogo.same_value?` compares two values (5 and 5.0 are equal, spec 2.1 rule 5.2).

Numbers follow the spec: an integer stays an integer (`88`) and a float a float (`88.0`); a whole float below 10^15 is written as an integer, other floats with the shortest digits in ECMAScript layout (`.5`, `1e-7`, `1e+21`), NaN and infinities as `null`, and a number too large for a 64-bit float (`1e999`) is a parse error. JDogo text is UTF-8: strings in other encodings are converted, and invalid bytes in strings or in text being read become U+FFFD.

## Not in this release

This gem is the codec. The AI helpers of the other SDKs (`ask()` and compute, the prompt builder and its instructions, the optimizer, MCP, context sync), the streaming reader and writer, and writing JDogo 1.x text are not included.

## Development

```bash
git submodule update --init   # the shared fixtures, in spec/
bundle install
bundle exec rake test         # every codec vector in spec/fixtures, byte for byte
bundle exec rubocop
COVERAGE=1 bundle exec rake test
```

`JDOGO_SPEC_DIR` points the tests at another checkout of jdogo-spec. `tools/bench.rb` and `tools/fuzzbridge.rb` are the Ruby sides of the cross-language benchmark (`scripts/bench_codecs.py`) and of the cross-language fuzzers in the jdogo hub (`scripts/fuzz_codecs.py`, `scripts/fuzz_malformed.py`):

```bash
ruby tools/fuzzbridge.rb decode in.json out.json
ruby tools/bench.rb spec/fixtures/conformance_encode_vectors.json out.json
```

## License

Apache 2.0
