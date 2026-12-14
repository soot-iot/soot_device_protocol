# Changelog

## v0.1.0 — Unreleased

Initial public release. Imperative device-side runtime for the Soot
framework.

### A restarted device keeps its contract

* `Storage.Local.get/2` could not read a stored contract bundle right
  after boot: values are decoded with `:safe`, firmware runs in
  interactive mode, and nothing had loaded the `Contract.Bundle` struct
  yet. A restarted device therefore came up without its contract and,
  as long as the backend served the same bundle, never applied one:
  no telemetry upload after a reboot. Found on `qemu_aarch64` firmware.
  A value that does not decode is now tried again with this library's
  modules loaded.
* `Storage.Local.put/3` syncs the file to the disk. A device powered
  off within seconds of enrolling used to come back without its
  identity, and with its enrollment token used up it could not enroll
  again. Found by restarting the `qemu_aarch64` VM right after
  enrollment.
* `Contract.Refresh` no longer reports `:unchanged` when it holds only
  the fingerprint of the current bundle and not the bundle; it fetches
  and applies it.

### MQTT is part of the library

* `emqtt` is a dependency, no longer an optional one a device project
  had to add. It is built without its QUIC transport
  (`BUILD_WITHOUT_QUIC`), and `quicer`, the NIF behind that transport,
  is fetched but neither compiled nor shipped, so firmware for any
  Nerves target builds without `cmake`. `MQTT.Transport.EMQTT.connect/2`
  no longer returns `{:error, :emqtt_not_available}`.
* `mix soot_device_protocol.install`: `:mqtt` is on unless
  `<APP>_MQTT=false`.
* emqtt logs every packet at `:debug`; its log level is raised to
  `:info` before the first connect (`config :soot_device_protocol,
  emqtt_log_level: ...` changes that).
* Enrollment and each MQTT connect are logged at `:info`.

### One TLS connection, one identity

* `HTTPClient.HTTPC` no longer reuses a kept-alive connection across a
  change of client certificate (or of trust certificates). It used one
  `:httpc` profile for everything, so a connection the contract
  refresher opened before enrollment, without a certificate, carried
  every later request and the backend answered them all 403. Each
  combination of client certificate and trust set now has its own
  profile, derived from `:profile`
  (`SootDeviceProtocol.HTTPClient.HTTPC.Profiles`, started by the new
  `SootDeviceProtocol.Application`); idle connections close after 30
  seconds, unused profiles are stopped after ten minutes. Tested
  against a keep-alive TLS server that records the peer certificate of
  every request.
* `Contract.Refresh` and `Telemetry.Pipeline` take `:require_identity`:
  no request while the device has no client certificate
  (`{:error, :not_enrolled}`, `{:retry, :not_enrolled}`).
  `SootDeviceProtocol.Supervisor` sets it to `true` for both (override
  per component) and asks for the contract as soon as enrollment
  succeeds.

### Plain topics

* `SootDeviceProtocol.Topics` (supervisor option `:topics`):
  `publish/4`, `subscribe/3`, `unsubscribe/2` and `list/1` for the
  `topic` declarations of `topics.json`, by their `as` name, with the
  declared direction, QoS, retain flag and payload format, the pattern
  filled with the device's identity. Names that are not in the bundle
  are refused. Covered against a real EMQX in
  `test/integration/emqx_acl_test.exs`.

### Device and backend speak the same MQTT contract

* Enrollment stores `tenant_id` (and `serial`) next to `device_id`, in
  lower case, from the enroll response. A device enrolled before that
  gets its tenant from the operational certificate (identity URI, else a
  UUID-shaped `/O=/CN=` subject), written back at start
  (`SootDeviceProtocol.Identity`). The CSR subject is no longer
  configurable (`:subject` is gone): the backend ignores it.
* MQTT: client id = device id, username = tenant id, always. The
  transport's `:client_id` option is gone. Host, port and TLS come from
  the bundle's `broker.json`, with `:host` / `:port` / `:tls` as
  overrides; the client reconnects when a new bundle names another
  broker (`MQTT.Client.refresh/1`). Refused subscriptions and QoS 1/2
  publishes are errors (`{:subscribe_refused, code}`,
  `{:publish_refused, code}`).
* `Contract.Bundle` reads `topics.json`, `commands.json`,
  `actions.json`, `shadow.json`, `broker.json`, `pki/trust_chain.pem`
  and `pki/crl_url.txt` in the shapes `soot_contracts` publishes, and
  `render/2` fills `:tenant_id` / `:device_id`.
* `Commands.Dispatcher`, `Shadow.Sync` and the new `Actions` take their
  topics, QoS, retain flags and payload formats from the bundle and
  re-apply them on every contract refresh. The
  `tenants/_/devices/<serial>/...` defaults and the `:topic`,
  `:base_topic`, `:qos`, `:retain`, `:payload_format` options are gone:
  without a bundle entry there is no topic. Commands are registered as
  `handlers: %{name => fun}`; a handler returns `:ok`, `{:reply, term}`
  or `{:error, reason}` and replies (errors included) are encoded in the
  declared `reply_format`. The shadow publishes `get` on (re)connect
  and enforces the declared attribute lists. `Actions.call/4` calls a
  backend-served action and waits for its reply.
* `SootDeviceProtocol.Payload`: json, cbor (optional `:cbor`
  dependency), arrow_ipc, opaque, empty.
* `SootDeviceProtocol.Trust`: bundles and TLS servers are verified
  against the bootstrap anchors plus the CA certificates of the last
  verified bundle's trust chain, so a trusted CA can introduce its
  successor; a bundle signed by an untrusted CA teaches nothing and the
  bootstrap anchors cannot be removed. CRLs are not checked (documented).
* `Test.PKI.build_bundle/2` and `Test.Backend` produce the real bundle
  shapes and the real enroll response; `PKI.sign_csr/3`,
  `PKI.issue_device/3`, `PKI.enroll/4`, `Backend.devices/1`,
  `Backend.put_bundle/2`.
* `test/integration/emqx_acl_test.exs` (`mix test --only emqx`): a whole
  device against EMQX with the ACL rules and the certificate
  authenticator generated by `ash_mqtt`.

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
