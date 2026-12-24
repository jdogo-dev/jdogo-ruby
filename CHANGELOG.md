# Changelog

## v3.1.1 (2026-12-25)

All 11 JDogo SDKs are released together as 3.1.1, on jdogo-spec `471a217`. The only code change is in jdogo-js (TypeScript / JavaScript).

- No code changes in this SDK; it is released so every SDK keeps one version.
- README: the full-data compute prompt is in this gem (it was listed under "Not in this release"). The gemspec description says spec 2.3.2, as the README does.

## v3.1.0 (2026-12-24)

All 11 JDogo SDKs are released together as 3.1.0, on jdogo-spec `471a217` (218 shared compute cases).

- **Compute (`JDogo::Compute`)**, ported from the Python, TypeScript and Java SDKs: `run_compute` evaluates a model's query expression (count, count distinct, sum, avg, min, max, median, group by, ratio, percent, with `where` filters, nested fields and lists) over rows; `verify_result` recounts it independently; `generate_schema_card`, `format_compute_prompt`, `format_routing_prompt`, `parse_compute_answer`, `need_rows?` and the `COMPUTE_INSTRUCTION` / `COMPUTE_ROUTING_INSTRUCTION` text are byte for byte those of the other SDKs. Model text is parsed, never executed.
- **Exact sums:** `sum` adds each value as the decimal it is written as (0.1 + 0.2 is 0.3) and returns a Float when a Float holds the total exactly, an Integer for a larger whole total, else its digits as a String; `avg` divides the exact total; `median` takes the midpoint without overflow; Infinity or NaN in an aggregate is an error ("out of range"); `verify_result` recounts whole sums exactly, so a rounded total is a `mismatch`. No new gem dependency (Rational, not BigDecimal).
- **Exact group-by scores:** `top`/`bottom`/`rank` group by `sum` or `avg` rank groups by their exact totals (A with 1e14 + 0.001 - 1e14 beats B with 0.0005), and ties compare exactly; `verify_result` recounts decimal sums and averages from the values as written, so a total of 0.001 after cancellation is `passed`.
- The Ruby SDK has no `ask()`: compute is its own module.
- **Full data view:** `format_compute_prompt(question, data, view: :full)` sends the data itself instead of the schema card: the instruction, then a JDogo AUTO data block (a plain-language note on the header features the table uses, `Data (N rows):` and the readable JDogo text, rows numbered from 20 rows), then the question, byte for byte the Python, TypeScript and Java full view. `view: :schema` stays the default; any other view raises `ArgumentError`. Tests check 16 prompts made by the Python SDK (`test/compute_full_view_vectors.json`).
- Tests run all 218 shared compute vectors (`spec/fixtures/compute_vectors.json`) and the instruction vectors; the spec submodule moves to jdogo-spec `471a217`.
- The RubyGems page links to https://jdogo.dev; source and changelog links still go to GitHub.

## v3.0.2 (2026-12-08)

Spec 2.3.2. No output changes: every document is written with the same bytes as 3.0.1.

- No code changes.
- Tests run the shared vectors of spec commit `89e5317` (6 new API cases).

## v3.0.1 (2026-12-06)

Spec 2.3.2. No output changes for any value that encoded in 3.0.0.

- **Security: expansion limit (spec 2.3.2 section 8).** Column constants, dictionary entries, prefixes, suffixes and `^` cells let a short document stand for far more data: 0.3 MB could read as 10 GB, and each repeated list or object was copied. `JDogo.decode` now counts what these copy (in bytes) and raises `JDogo::LimitError` past 50,000,000 (`max_expansion:`, `JDogo::MAX_EXPANSION`).
- **`Time`, `DateTime` and `Date` encode as ISO 8601** (`2026-01-02T03:04:05.000Z`, `2026-01-02`), as Rails writes them; they raised `EncodeError` before.
- **`BigDecimal` is never rounded silently:** one a float holds exactly is written as before; any other (`BigDecimal("12345678901234567.891")`) raises `EncodeError` instead of being written as `12345678901234568`.
- A limit error is no longer retried as 1.x text.
## v3.0.0 (2026-12-05)

The first release, with the 3.0 names that every JDogo SDK shares. It implements spec 2.3.1 and writes the same bytes as the Java, Python, TypeScript, Go, Dart, Swift, Rust, C# and PHP SDKs.

- **`encode` takes a mode:** `JDogo.encode(v, mode: :readable)` or `mode: :typed` (a String works too); `:compact` is the default. An unknown mode, or `time_deltas` with another mode, raises `ArgumentError`.
- **`decode` reads everything** (typed JDogo, documents, any JSON, and JDogo 1.x when the text carries a 1.x marker), as `decode` does in every SDK; `JDogo.load` uses it. `JDogo.read` and `JDogo.encode_typed` remain, deprecated, until 3.1. `JDogo.decode(text, document_only: true)` keeps 2.x `decode`: documents and JSON only.
- `SPEC_VERSION` is `2.3.1` (it said 2.3.0). Tests run the shared 3.0 API vectors (`spec/fixtures/api_vectors.json`, 56 cases); the spec submodule moves to jdogo-spec 75f9119.
- CI reads the private `jdogo-spec` with the `SUBMODULES_TOKEN` secret.

Spec 2.3.1 (round trips), with Java, Python, TypeScript, Go, Dart and Swift:
- Record lines (`@:`) read a list or object followed by another field (`a=[1] b=2` failed), and write a fraction with its leading zero (`b=-0.25`; `-.25` read back as text).
- The readable encoder quotes a prefix/suffix middle that starts with `~` or `^` (it read back as null or a ditto mark).
- A top-level string that starts with U+FEFF or `!JDOGO/` is quoted (the BOM was dropped; `"!JDOGO/2 @mode TYPED"` read back as null).
- Tests run the spec's `round_trip_vectors.json`, and the random round-trip test no longer tolerates fractions read back as text.

The codec, built as v2.4.0 and never published:

- The codec for JDogo spec 2.3.0: `JDogo.encode` (compact, with `time_deltas: true` for spec 2.2 time columns), `encode_readable` (with `question:` and `dense_rows:`), `encode_typed`, `encode_value`, `decode` and `read` (typed JDogo and the JDogo 1.x reader as the spec requires), with `dump` and `load` as Ruby-style names.
- Plain Ruby values: Hashes keep key order, Integers of any size stay exact, `88` stays an integer and `88.0` a float. Symbols, Symbol keys, `Struct`, `Data` and objects with `as_json` or `to_h` are accepted when encoding.
- Passes every codec vector in jdogo-spec byte for byte: `conformance_encode_vectors` (206 values, 251 readable variants), `conformance_tests`, `conformance_wire_vectors`, `value_vectors`, `number_vectors`, `read_vectors`, `time_vectors` and `read_edge_cases` (63 cases), plus 17 reader cases where it follows Python, TypeScript and Go.
- `tools/fuzzbridge.rb` and `tools/bench.rb` for the cross-language fuzzers and benchmark in the jdogo hub.
