# Changelog

## v2.4.0 (unreleased)

First release, in step with JDogo 2.4.0 for Python, TypeScript, Go, Dart and Swift and 2.4.1 for Java.

- The codec for JDogo spec 2.3.0: `JDogo.encode` (compact, with `time_deltas: true` for spec 2.2 time columns), `encode_readable` (with `question:` and `dense_rows:`), `encode_typed`, `encode_value`, `decode` and `read` (typed JDogo and the JDogo 1.x reader as the spec requires), with `dump` and `load` as Ruby-style names.
- Plain Ruby values: Hashes keep key order, Integers of any size stay exact, `88` stays an integer and `88.0` a float. Symbols, Symbol keys, `Struct`, `Data` and objects with `as_json` or `to_h` are accepted when encoding.
- Passes every codec vector in jdogo-spec byte for byte: `conformance_encode_vectors` (206 values, 251 readable variants), `conformance_tests`, `conformance_wire_vectors`, `value_vectors`, `number_vectors`, `read_vectors`, `time_vectors` and `read_edge_cases` (63 cases), plus 17 reader cases where it follows Python, TypeScript and Go.
- `tools/fuzzbridge.rb` and `tools/bench.rb` for the cross-language fuzzers and benchmark in the jdogo hub.
