<p align="center">
  <a href="https://jdogo.dev">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://jdogo.dev/assets/readme/hero-dark.svg">
      <source media="(prefers-color-scheme: light)" srcset="https://jdogo.dev/assets/readme/hero-light.svg">
      <img alt="JDogo: 67 tokens vs TOON 83 and JSON 121 for the same five records" src="https://jdogo.dev/assets/readme/hero.svg" width="100%">
    </picture>
  </a>
</p>

<p align="center">
  <a href="https://rubygems.org/gems/jdogo"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/rubygems.svg" alt="RubyGems v3.1.1"></a>
  <a href="https://www.ruby-lang.org"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/ruby-ver.svg" alt="Ruby 3.1+"></a>
  <a href="https://github.com/jdogo-dev/jdogo-spec"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/spec.svg" alt="Spec 2.3.2"></a>
  <a href="https://www.apache.org/licenses/LICENSE-2.0"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/license.svg" alt="Apache-2.0"></a>
  <a href="https://jdogo.dev/docs/sdk/ruby"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/docs.svg" alt="Docs"></a>
  <a href="https://youtu.be/r4_eN3yPzdk"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/youtube.svg" alt="Watch Official Film"></a>
</p>

<p align="center">
  <strong>JDogo for Ruby</strong> — Zero-dependency Spec 2.3.2 codec for Rails, Sidekiq, APIs, and LLM prompts.<br>
  Half the LLM tokens, smaller than gzipped Avro, 100% lossless · Byte-identical across 11 languages · Ruby 3.1+.
</p>

<p align="center">
  <a href="https://jdogo.dev/playground"><strong>Playground</strong></a> ·
  <a href="https://jdogo.dev/docs/sdk/ruby">Ruby Docs</a> ·
  <a href="https://jdogo.dev/benchmarks">Benchmarks</a> ·
  <a href="https://jdogo.dev/docs/sdks">All 11 Languages</a>
</p>


<p align="center">
  <a href="https://youtu.be/r4_eN3yPzdk">
    <img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/launch-film-thumb.jpg" alt="Watch JDogo 3.0 Official Launch Film on YouTube (−53.6% tokens, smaller than Avro, zero code changes)" width="85%">
  </a><br>
  <sub><a href="https://youtu.be/r4_eN3yPzdk">▶ Watch the official JDogo 3.0 launch film on YouTube (1:47)</a></sub>
</p>

---

## Install & Quick Start

```bash
gem install jdogo
# Or in Gemfile: gem "jdogo", "~> 3.0"
```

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

`JDogo.dump` and `JDogo.load` alias `encode` and `decode` in the style of `JSON` and `Marshal`. `Time` and `Date` encode as ISO-8601 automatically.

---

## Why Ruby apps use JDogo

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://jdogo.dev/assets/readme/tokens-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://jdogo.dev/assets/readme/tokens-light.svg">
    <img alt="Prompt tokens across 60 production payloads: JDogo 111,674 vs TOON 161,677 vs JSON 240,541" src="https://jdogo.dev/assets/readme/tokens.svg" width="100%">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://jdogo.dev/assets/readme/wire-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://jdogo.dev/assets/readme/wire-light.svg">
    <img alt="Wire size after gzip across 200 payloads: JDogo 332 KB vs Avro 417 KB vs JSON 480 KB" src="https://jdogo.dev/assets/readme/wire.svg" width="100%">
  </picture>
</p>

- **−53.6% LLM prompt tokens** vs. minified JSON and **−30.9%** vs. TOON 4.4 (`o200k`).
- **30.8% smaller than gzipped JSON** and **20.5% smaller than gzipped Avro**, with **no schema registry**.
- **200/200 lossless round trips** (preserving arbitrary-size Ruby `Integer` and exact key order).
- **Byte-identical** to Python, TypeScript, Java, Go, Rust, C#, Dart, Swift, and PHP.

---

## Modes, timestamps & security limits

```ruby
# Readable mode or delta-encoded UTC timestamps (+t / +t3):
logs = JDogo.encode(events, time_deltas: true)
readable = JDogo.encode(events, mode: :readable)

# Safe by default (Spec 2.3.2): depth <= 64, collection <= 100k, expansion <= 50M chars
data = JDogo.decode(untrusted, max_expansion: 50_000_000)
```

## Compute: exact answers about a table

`JDogo::Compute` lets a model answer with a short query expression instead of a number, and evaluates it exactly over your rows. Model text is parsed, never executed.

```ruby
rows = [{ "status" => "SHIPPED", "amount" => 0.1 }, { "status" => "OPEN", "amount" => 0.2 }]
prompt = JDogo::Compute.format_compute_prompt("What is the total amount?", rows) # schema card, no rows
# view: :full sends the rows themselves as JDogo instead of the schema card
expr = JDogo::Compute.parse_compute_answer(model_reply)  # => "sum(amount)", or nil for NEED_ROWS / no expression
res = JDogo::Compute.run_compute(expr, rows)              # => { ok: true, value: 0.3, matched_rows: 2, ... }
JDogo::Compute.verify_result(expr, rows, res[:value])     # => "passed" (an independent recount)
```

Sums are exact (0.1 + 0.2 is 0.3; a total no Float holds comes back as an Integer or a digit String), and `verify_result` gives `mismatch` for a rounded total. The results match the Python, TypeScript and Java SDKs on every shared vector.

Full API & examples: **[jdogo.dev/docs/sdk/ruby](https://jdogo.dev/docs/sdk/ruby)**.

---

## Not in this release

This gem is the codec and compute (with both compute prompt views). The other AI helpers of the other SDKs (`ask()`, the optimizer, MCP, context sync), the streaming reader and writer, and writing JDogo 1.x text are not included.

<details>
<summary><strong>Values and type mapping</strong></summary>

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

</details>

<details>
<summary><strong>Development & testing</strong></summary>

```bash
git clone --recurse-submodules https://github.com/jdogo-dev/jdogo-ruby
cd jdogo-ruby
bundle exec rake test
```

</details>

## More from JDogo

This package is one part of JDogo. Around the same format:

- **MCP proxy, no code changes.** [`@jdogo/mcp-proxy`](https://github.com/jdogo-dev/jdogo-mcp-proxy) sits in front of any MCP server in Claude Code, Cursor or Codex: smaller tool results, big tables kept as handles the agent asks exact questions of, only the changes on later calls, exported files as handles (`lens`), and opt-in fresh answers in long sessions. Start with `npx -y @jdogo/mcp-proxy init --client codex` (or `claude`, `cursor`).
- **Exact answers.** The compute in this SDK is the same computation and check the proxy's `jdogo_ctx` and `lens` use: the model writes a query, JDogo computes it over every row and checks the result. See [grounded compute](https://jdogo.dev/docs/grounded-compute). Known issue in proxy 4.4.0: arithmetic between columns (`price * qty`) is done in floating point and can be off while the answer says checked; the fix is [in review](https://github.com/jdogo-dev/jdogo-mcp-proxy/pull/34).
- **Measured in long agent sessions.** With data that changed every turn, agents using the proxy's handles and refresh policy answered 316 of 432 questions correctly against 182 with raw JSON (Claude Haiku) and 90 of 96 against 76 (Codex); simulated workloads, limits on the [benchmarks page](https://jdogo.dev/benchmarks#lsTitle).
- **Try it** in the [playground](https://jdogo.dev/playground), or read the [docs](https://jdogo.dev/docs).

## License

[Apache-2.0](LICENSE)
