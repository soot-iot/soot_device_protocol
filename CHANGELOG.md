# Changelog

## v0.1.0 — Unreleased

Initial public release. Imperative device-side runtime for the Soot
framework.

### Added

* `SootDeviceProtocol.Storage` behavior with `Memory` (ETS) and `Local`
  (file-system) implementations.
* `SootDeviceProtocol.Enrollment` GenServer: bootstrap-cert + token →
  operational mTLS identity via CSR against `/enroll`.
* `SootDeviceProtocol.Contract.{Bundle, CanonicalJSON, Refresh}`:
  manifest+asset fetch, signature verification against trust PEMs,
  fingerprint-based no-op detection, persisted state.
* `SootDeviceProtocol.HTTPClient` behavior + `:httpc` implementation
  with mTLS.
* `SootDeviceProtocol.MQTT.{Client, Message, Transport}` behavior with
  `EMQTT` (production, optional dep) and in-memory `Test` transports;
  MQTT-5 publish / invoke (correlation roundtrip) / dispatch with
  topic-filter wildcard matching.
* `SootDeviceProtocol.TLS`: one set of `:ssl` client options for HTTP
  and MQTT. Chain and host name are always verified (SNI for DNS names,
  `iPAddress` SANs for IPs); the client identity is passed as DER in
  memory.
* MQTT: the emqtt transport authenticates with the enrolled operational
  certificate from storage (`host:`, `port:`, `trust_pems:` options);
  the client reconnects with backoff, restores subscriptions, starts
  without a broker, reconnects when the stored certificate is renewed,
  and the shadow republishes reported state after a reconnect. Tested
  against Mosquitto with `require_certificate true`
  (`mix test --only mqtt_broker`).
* `SootDeviceProtocol.Shadow.Sync`: desired/delta/reported reconciliation
  with handler dispatch and persistence.
* `SootDeviceProtocol.Commands.Dispatcher`: routes command messages to
  handlers, validates payload format, publishes correlation replies.
* `SootDeviceProtocol.Telemetry.Pipeline`: uploads telemetry as Arrow
  IPC batches. Mobius is the on-device store; a *batch* stream binds
  schema fields to Mobius metrics and uploads one row per resolution
  window from a persisted cursor, an *immediate* stream uploads each
  reported row at once through a bounded in-memory
  `Telemetry.Outbox`. Per-stream sequence persistence, capped
  exponential backoff, 409 → contract refresh, 409 sequence regression
  recovery, 410/423 and 429 handling.
* Telemetry retries are exact: a batch (rows and sequence range) is
  persisted before its first attempt and resent unchanged until the
  backend answers, across restarts; `400 invalid_body` and `413` drop
  the batch. Verified against the real `SootTelemetry.Plug.Ingest`
  (test-only dependency). `Test.Ingest` follows the backend's replay rules
  (identical retry acknowledged, overlap is 409).
* Stale last values: a `:last_value` field is null (or its window
  skipped, when required) unless the metric was reported within
  `max_age_s`; `Pipeline.mobius_metrics/1` returns the Mobius metrics
  including the report counters this needs.
* Unset clock: no uploads until the clock is synchronised
  (`Telemetry.Clock`, NervesTime detected at runtime); immediate rows
  are re-dated from the monotonic clock, pre-sync batch windows are
  dropped.
* Flash wear: immediate streams reserve sequence numbers in blocks
  (`:sequence_block`) instead of writing storage per row.
* `SootDeviceProtocol.Telemetry.Encoder.Arrow`: contract descriptor +
  rows → Arrow IPC stream (pure-Elixir `arrow`), covering every field
  type the backend allows; verified against ClickHouse `ArrowStream`.
* `SootDeviceProtocol.Telemetry.{Descriptor, Windows, MobiusReader}`:
  schema normalisation, window building and the Mobius read.
* `Contract.Bundle.streams/1`; the supervisor feeds each new bundle's
  stream fingerprints and descriptors to the pipeline, and the pipeline
  asks for a refresh when it has no schema or gets a mismatch.
* Contract refresh and telemetry uploads present the enrolled
  operational identity from storage (`Enrollment.client_identity/3`).
* `SootDeviceProtocol.Supervisor`: `:rest_for_one` wiring of all of the
  above so users compose a working device with a single supervisor
  child.
* `SootDeviceProtocol.Test.{Backend, FakeHTTP, Ingest, PKI, PlugHTTP}` fixtures shipped in
  `lib/` for downstream test suites — supersedes the now-dissolved
  `soot_device_test` library.

### Fixed (before release)

* The HTTP client disabled SNI, which also disabled the host name check:
  any certificate from a trusted CA was accepted for any host.
* The emqtt transport passed MQTT 5 properties with string keys, which
  emqtt rejects (`{:bad_property, "Correlation-Data"}`): command replies
  and anything with a content type or response topic crashed the client.
* A lost MQTT connection was only logged.
* Shadow handlers passed at start under atom keys (as the `soot_device`
  DSL passes them) were never called; desired values were accepted
  unchecked.

### Removed (before release)

* The embedded-database telemetry buffer and its dependency, the `Buffer`
  behaviour, and the NDJSON encoder (the backend never accepted NDJSON).
  `Pipeline.write/4` is replaced by `Pipeline.report/3` for immediate
  streams; batch streams take their data from Mobius.

### Requirements

* Elixir `~> 1.18`; developed and tested on Elixir 1.20.5 / OTP 29.1.3.
