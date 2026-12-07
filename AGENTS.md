# soot_device_protocol

Imperative device-side runtime for Soot (enrollment, contract refresh, MQTT,
shadow, commands, telemetry upload). Runs on Nerves: keep it pure Elixir, no
NIFs, no heavy dependencies.

## Layout

- `lib/soot_device_protocol/telemetry/` — `Pipeline` (batch and immediate
  uploads, pending batches, sequence blocks, clock handling), `Windows` (pure:
  Mobius samples to rows, staleness of last values), `MobiusReader`,
  `Encoder.Arrow`, `Descriptor`, `Outbox`, `Clock`.
- `lib/soot_device_protocol/tls.ex` — the one place `:ssl` client options are
  built, for HTTP and MQTT. Chain and host name are always verified.
- `lib/soot_device_protocol/mqtt/` — `Client` (owns reconnect, subscriptions
  and connection watchers) and the transports. The emqtt transport reads the
  enrolled identity and the bundle's `broker.json` from storage on every
  connect.
- `lib/soot_device_protocol/contract/` — bundle parsing/verification and the
  refresher. `Bundle.streams/1` is what feeds stream schemas to the pipeline;
  `commands/1`, `actions/1`, `shadows/1`, `broker/1` feed the MQTT components.
- `identity.ex`, `trust.ex`, `payload.ex` — who the device is (device id,
  tenant id), which CAs it trusts (bootstrap + learned from verified bundles),
  and the payload codecs of the bundle's formats.
- `commands/dispatcher.ex`, `shadow/sync.ex`, `actions.ex` — the three MQTT
  components. Same pattern in each: `sync/1` computes what the cached bundle
  and the enrolled identity call for, diffs it against the current
  subscriptions, and runs at start, on `apply_contract/2`, on `refresh/1`
  (enrollment finished) and on every MQTT connect.
- `lib/soot_device_protocol/test/` — fixtures shipped for downstream suites
  (`PKI`, `FakeHTTP`, `Ingest`, `Backend`, `PlugHTTP`). They are part of the
  public API; `soot_device`'s installer generates tests that use them.
- `lib/mix/tasks/` — the Igniter installer.

## Rules of the road

- Mobius is the only store for numeric data. The pipeline reads it through
  `Mobius.Data`; do not add another buffer or database.
- The wire format is fixed by the backend (`soot_telemetry` ingest plug):
  Arrow IPC stream, headers `x-stream`, `x-schema-fingerprint`,
  `x-sequence-start`, `x-sequence-end`. Columns follow the contract
  descriptor; `server_set` fields are never sent. A batch is retried
  unchanged (same rows, same sequence range) until the backend answers; keep
  `Test.Ingest` in step with `SootTelemetry.Ingest.Sequence`.
  `test/integration/backend_ingest_test.exs` runs against the real plug
  (soot_telemetry is a test-only dependency): if it fails after a
  `mix deps.update soot_telemetry`, the backend changed and the pipeline has
  to follow.
- The MQTT contract is the backend's, not ours: topics, QoS, retain, formats
  come from the contract bundle (`soot_contracts` README, "Bundle layout"),
  client id = device id and username = tenant id (`ash_mqtt`'s ACLs and
  `SootCore.Plug.BrokerAuth` depend on it). Do not add default topics or an
  option to set the client id. `soot_contracts` has a seam test against this
  repo's `main` (`test/soot_contracts/device_seam_test.exs`); before pushing a
  change to bundle parsing, the test PKI or the refresher, run it from a
  scratch copy of soot_contracts with the dependency pointed at this tree.
- A TLS connection is tied to the client certificate it was opened with.
  `HTTPClient.HTTPC` picks its `:httpc` profile from a hash of the TLS options
  (`HTTPC.Profiles`); never route two identities through one profile.
  `test/soot_device_protocol/http_client/identity_change_test.exs` checks it
  against a keep-alive TLS server.
- `Test.PKI.build_bundle/2` and `Test.Backend` must keep producing the real
  asset shapes and enroll response; `test/soot_device_protocol/test/pki_bundle_test.exs`
  pins them.
- Trust: a bundle is verified against `Trust.pems/2` as it was before the
  bundle arrived, and only then may its trust chain replace the learned
  anchors. The bootstrap `:trust_pems` are never dropped.
- Never weaken TLS verification to make a test pass. `Test.PKI.issue/3` takes
  `san:` for host names and IP addresses.
- Storage writes cost flash. Do not add a write per row or per tick; see
  "Flash wear" in the README for the current budget.
- mobius and arrow are tracked from GitHub `main`. Read their source under
  `deps/` before relying on an API.
- Everything CI runs must pass with no warnings: `mix deps.unlock
  --check-unused`, `mix deps.audit`, `mix format --check-formatted`,
  `mix compile --warnings-as-errors`, `mix credo --strict`, `mix sobelow`,
  `mix test`, `mix dialyzer`.
- `mix test --only mqtt_broker` starts its own Mosquitto container with client
  certificates required (needs Docker; CI runs it).
  `mix test --only emqx` starts its own EMQX container and loads it with the
  ACL rules and the certificate authenticator `ash_mqtt` generates (a
  test-only dependency, tracking its `main`); if it fails after a
  `mix deps.update ash_mqtt`, the backend's side changed.
  `mix test --only clickhouse` needs a ClickHouse server; see
  `test/integration/clickhouse_arrow_test.exs`.
- A shell pipeline hides a failing check's exit status: run each check on its
  own (or with `set -o pipefail`) before pushing.

<!-- usage-rules-start -->
<!-- igniter-start -->
## igniter usage
_A code generation and project patching framework_

# Rules for working with Igniter

## Understanding Igniter

Igniter is a code generation and project patching framework that enables semantic manipulation of Elixir codebases. It provides tools for creating intelligent generators that can both create new files and modify existing ones safely. Igniter works with AST (Abstract Syntax Trees) through Sourceror.Zipper to make precise, context-aware changes to your code.

## Available Modules

### Project-Level Modules (`Igniter.Project.*`)

- **`Igniter.Project.Application`** - Working with Application modules and application configuration
- **`Igniter.Project.Config`** - Modifying Elixir config files (config.exs, runtime.exs, etc.)
- **`Igniter.Project.Deps`** - Managing dependencies declared in mix.exs
- **`Igniter.Project.Formatter`** - Interacting with .formatter.exs files
- **`Igniter.Project.IgniterConfig`** - Managing .igniter.exs configuration files
- **`Igniter.Project.MixProject`** - Updating project configuration in mix.exs
- **`Igniter.Project.Module`** - Creating and managing modules with proper file placement
- **`Igniter.Project.TaskAliases`** - Managing task aliases in mix.exs
- **`Igniter.Project.Test`** - Working with test and test support files

### Code-Level Modules (`Igniter.Code.*`)

- **`Igniter.Code.Common`** - General purpose utilities for working with Sourceror.Zipper
- **`Igniter.Code.Function`** - Working with function definitions and calls
- **`Igniter.Code.Keyword`** - Manipulating keyword lists
- **`Igniter.Code.List`** - Working with lists in AST
- **`Igniter.Code.Map`** - Manipulating maps
- **`Igniter.Code.Module`** - Working with module definitions and usage
- **`Igniter.Code.String`** - Utilities for string literals
- **`Igniter.Code.Tuple`** - Working with tuples

<!-- igniter-end -->
<!-- usage_rules-start -->
## usage_rules usage
_A config-driven dev tool for Elixir projects to manage AGENTS.md files and agent skills from dependencies_

## Using Usage Rules

Many packages have usage rules, which you should *thoroughly* consult before taking any
action. These usage rules contain guidelines and rules *directly from the package authors*.
They are your best source of knowledge for making decisions.

## Modules & functions in the current app and dependencies

When looking for docs for modules & functions that are dependencies of the current project,
or for Elixir itself, use `mix usage_rules.docs`

```
# Search a whole module
mix usage_rules.docs Enum

# Search a specific function
mix usage_rules.docs Enum.zip

# Search a specific function & arity
mix usage_rules.docs Enum.zip/1
```


## Searching Documentation

You should also consult the documentation of any tools you are using, early and often. The best 
way to accomplish this is to use the `usage_rules.search_docs` mix task. Once you have
found what you are looking for, use the links in the search results to get more detail. For example:

```
# Search docs for all packages in the current application, including Elixir
mix usage_rules.search_docs Enum.zip

# Search docs for specific packages
mix usage_rules.search_docs Req.get -p req

# Search docs for multi-word queries
mix usage_rules.search_docs "making requests" -p req

# Search only in titles (useful for finding specific functions/modules)
mix usage_rules.search_docs "Enum.zip" --query-by title
```


<!-- usage_rules-end -->
<!-- usage_rules:elixir-start -->
## usage_rules:elixir usage
# Elixir Core Usage Rules

## Pattern Matching
- Use pattern matching over conditional logic when possible
- Prefer to match on function heads instead of using `if`/`else` or `case` in function bodies
- `%{}` matches ANY map, not just empty maps. Use `map_size(map) == 0` guard to check for truly empty maps

## Error Handling
- Use `{:ok, result}` and `{:error, reason}` tuples for operations that can fail
- Avoid raising exceptions for control flow
- Use `with` for chaining operations that return `{:ok, _}` or `{:error, _}`

## Common Mistakes to Avoid
- Elixir has no `return` statement, nor early returns. The last expression in a block is always returned.
- Don't use `Enum` functions on large collections when `Stream` is more appropriate
- Avoid nested `case` statements - refactor to a single `case`, `with` or separate functions
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Lists and enumerables cannot be indexed with brackets. Use pattern matching or `Enum` functions
- Prefer `Enum` functions like `Enum.reduce` over recursion
- When recursion is necessary, prefer to use pattern matching in function heads for base case detection
- Using the process dictionary is typically a sign of unidiomatic code
- Only use macros if explicitly requested
- There are many useful standard library functions, prefer to use them where possible

## Function Design
- Use guard clauses: `when is_binary(name) and byte_size(name) > 0`
- Prefer multiple function clauses over complex conditional logic
- Name functions descriptively: `calculate_total_price/2` not `calc/2`
- Predicate function names should not start with `is` and should end in a question mark.
- Names like `is_thing` should be reserved for guards

## Data Structures
- Use structs over maps when the shape is known: `defstruct [:name, :age]`
- Prefer keyword lists for options: `[timeout: 5000, retries: 3]`
- Use maps for dynamic key-value data
- Prefer to prepend to lists `[new | list]` not `list ++ [new]`

## Mix Tasks

- Use `mix help` to list available mix tasks
- Use `mix help task_name` to get docs for an individual task
- Read the docs and options fully before using tasks

## Testing
- Run tests in a specific file with `mix test test/my_test.exs` and a specific test with the line number `mix test path/to/test.exs:123`
- Limit the number of failed tests with `mix test --max-failures n`
- Use `@tag` to tag specific tests, and `mix test --only tag` to run only those tests
- Use `assert_raise` for testing expected exceptions: `assert_raise ArgumentError, fn -> invalid_function() end`
- Use `mix help test` to for full documentation on running tests

## Debugging

- Use `dbg/1` to print values while debugging. This will display the formatted value and other relevant information in the console.

<!-- usage_rules:elixir-end -->
<!-- usage_rules:otp-start -->
## usage_rules:otp usage
# OTP Usage Rules

## GenServer Best Practices
- Keep state simple and serializable
- Handle all expected messages explicitly
- Use `handle_continue/2` for post-init work
- Implement proper cleanup in `terminate/2` when necessary

## Process Communication
- Use `GenServer.call/3` for synchronous requests expecting replies
- Use `GenServer.cast/2` for fire-and-forget messages.
- When in doubt, use `call` over `cast`, to ensure back-pressure
- Set appropriate timeouts for `call/3` operations

## Fault Tolerance
- Set up processes such that they can handle crashing and being restarted by supervisors
- Use `:max_restarts` and `:max_seconds` to prevent restart loops

## Task and Async
- Use `Task.Supervisor` for better fault tolerance
- Handle task failures with `Task.yield/2` or `Task.shutdown/2`
- Set appropriate task timeouts
- Use `Task.async_stream/3` for concurrent enumeration with back-pressure

<!-- usage_rules:otp-end -->
<!-- usage-rules-end -->
