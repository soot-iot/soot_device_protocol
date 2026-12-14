# soot_device_protocol

Imperative device-side runtime for the [Soot](https://github.com/soot-iot/soot)
framework: enrollment, contract refresh, MQTT, shadow sync, commands and
telemetry upload. Pure Elixir; built to run on Nerves.

Each component is a supervised GenServer with a documented API and a
swappable behaviour under it. The declarative
[`soot_device`](https://github.com/soot-iot/soot_device) DSL sits on top of
this layer and starts the same processes.

| Component | Module |
| --- | --- |
| Identity: bootstrap cert + token → operational certificate, device id, tenant id | `SootDeviceProtocol.Enrollment`, `SootDeviceProtocol.Identity` |
| Contract bundle fetch, signature check, change notification | `SootDeviceProtocol.Contract.Refresh`, `SootDeviceProtocol.Contract.Bundle` |
| Trust anchors: the firmware's, plus those a verified bundle introduces | `SootDeviceProtocol.Trust` |
| MQTT 5 client with reconnect (emqtt, or the in-memory test transport) | `SootDeviceProtocol.MQTT.Client` |
| TLS options: chain and host name verification, in-memory client identity | `SootDeviceProtocol.TLS` |
| Shadow desired/delta/reported/get, on the bundle's topics | `SootDeviceProtocol.Shadow.Sync` |
| Commands from the backend, answered on the MQTT 5 response topic | `SootDeviceProtocol.Commands.Dispatcher` |
| Calls to backend-served actions | `SootDeviceProtocol.Actions` |
| Plain declared topics: publish and subscribe by name | `SootDeviceProtocol.Topics` |
| Payload formats: json, cbor, arrow_ipc, opaque, empty | `SootDeviceProtocol.Payload` |
| Telemetry upload as Arrow IPC | `SootDeviceProtocol.Telemetry.Pipeline` |
| Key/value persistence (file system or ETS) | `SootDeviceProtocol.Storage` |

## Installation

Not on Hex yet:

```elixir
{:soot_device_protocol, github: "soot-iot/soot_device_protocol", branch: "main"}
```

It brings in [Mobius](https://github.com/mobius-home/mobius) and
[arrow](https://github.com/lawik/arrow) (both pure Elixir, from GitHub).
`cbor` is optional: add `{:cbor, "~> 1.0"}` when the backend declares a
command, action or shadow with `payload_format: :cbor`.
`emqtt`, the MQTT client, comes with it. It is built without its QUIC
transport (`BUILD_WITHOUT_QUIC`, set in this library's `mix.exs`), so nothing
is compiled from C and it cross-compiles for every Nerves target; MQTT runs
over TLS on TCP. Mix still fetches `quicer`, the QUIC NIF emqtt's package
lists, but does not compile it and it is not part of a release.

## Usage

```elixir
storage = SootDeviceProtocol.Storage.Local.open!("/data/soot")
trust = [File.read!("/data/pki/trust_chain.pem")]

streams = [
  {"environment",
   %{
     mode: :batch,
     interval_ms: 300_000,
     resolution_s: 60,
     metrics: [
       %{field: "temperature_c", metric: "sensor.environment.temperature_c", type: :last_value}
     ]
   }},
  {"door", %{mode: :immediate}}
]

children = [
  # Mobius is the on-device store. The host starts it, with the metrics the
  # streams bind (mobius_metrics/1 adds the report counters that tell a fresh
  # last value from a stale one).
  {Mobius,
   metrics: SootDeviceProtocol.Telemetry.Pipeline.mobius_metrics(streams),
   persistence_dir: "/data",
   autosave_interval: 900,
   clock: SootDeviceProtocol.Telemetry.Clock},
  {SootDeviceProtocol.Supervisor,
   storage: storage,
   enrollment: [
     enroll_url: "https://soot.example.com/enroll",
     enrollment_token: System.fetch_env!("SOOT_ENROLL_TOKEN"),
     bootstrap_cert: File.read!("/data/pki/bootstrap.pem"),
     bootstrap_key: File.read!("/data/pki/bootstrap.key"),
     trust_pems: trust
   ],
   # the broker's address comes from the contract bundle
   mqtt: [transport_opts: [trust_pems: trust]],
   contract_refresh: [
     url: "https://soot.example.com/.well-known/soot/contract",
     trust_pems: trust
   ],
   # handlers by name; topics, formats and QoS come from the contract bundle
   shadow: [handlers: %{led: fn value, _meta -> MyApp.Led.set(value) end}],
   commands: [handlers: %{"reboot" => fn _payload, _meta -> MyApp.reboot() end}],
   actions: [],
   topics: [handlers: %{"notices" => fn payload, _meta -> MyApp.notice(payload) end}],
   telemetry: [
     base_url: "https://soot.example.com",
     trust_pems: trust,
     # Mobius has a clock, so it re-stamps what it recorded before time sync
     pre_sync: :keep,
     streams: streams
   ]}
]

Supervisor.start_link(children, strategy: :rest_for_one)

# values reach Mobius as ordinary telemetry events
:telemetry.execute([:sensor, :environment], %{temperature_c: 21.4})

# an immediate stream is reported row by row
SootDeviceProtocol.Telemetry.Pipeline.report("door", %{open: true})

# an action the backend serves over MQTT
{:ok, config} = SootDeviceProtocol.Actions.call("claim_config", %{slot: 1})

# a plain topic the backend declared `direction: :outbound`
:ok = SootDeviceProtocol.Topics.publish("events", %{door: "open"})
```

Contract refresh, the telemetry pipeline and the MQTT client present the
operational identity that enrollment stored; no certificate needs to be passed
to them, and the private key is handed to `:ssl` in memory, never written to a
file.

Under the supervisor, contract refresh and telemetry upload wait for
enrollment: until there is an operational certificate they make no request
(`require_identity: true`; a refresh answers `{:error, :not_enrolled}`, rows
stay queued), and the contract is fetched as soon as enrollment succeeds. The
backend serves both endpoints only to a client with an operational
certificate. Pass `require_identity: false` to a component whose endpoint is
open. Started on their own, the two components default to `false`.

## Identity

Enrollment sends a CSR (only its public key matters; the backend ignores the
subject) and gets back the operational certificate and who the device is:
`device_id` and `tenant_id`, the backend's UUIDs, stored in lower case
(`SootDeviceProtocol.Enrollment.read_identity/1`). The certificate says the
same: subject `/O=<tenant_id>/CN=<device_id>` and the URI subject alternative
name `urn:soot:tenant:<tenant_id>:device:<device_id>`.

A device enrolled by an earlier version has no tenant id in storage. It is read
from the certificate (the URI, else a UUID-shaped `/O=/CN=` subject) and written
back when `Enrollment` starts. If the certificate does not name the tenant the
device stays enrolled for HTTP but cannot use MQTT until it is enrolled again.

## TLS and trust

Every outbound connection (HTTP and MQTT) verifies the server's chain against
the trusted CA certificates and its certificate against the host being
connected to (`SootDeviceProtocol.TLS`). There is no switch to relax this. A
server reached by IP address needs an `iPAddress` subject alternative name; an
`https` request without trust certificates is refused before it is made.

A TLS connection belongs to the client certificate it was opened with. The
default HTTP client (`SootDeviceProtocol.HTTPClient.HTTPC`) keeps connections
alive, but only reuses one for requests with the same client certificate and
trust certificates: a request made after enrollment, or after the stored
certificate was replaced, opens a new connection as the new identity. Another
`SootDeviceProtocol.HTTPClient` implementation has to give the same guarantee.

Trusted are (`SootDeviceProtocol.Trust`):

* the `:trust_pems` each component is started with, the anchors burned into
  the firmware. They stay trusted whatever a bundle says.
* the CA certificates in `pki/trust_chain.pem` of the last contract bundle the
  device verified. A bundle is verified against what was trusted before it
  arrived, so one signed by an unknown CA is rejected and teaches nothing,
  while a trusted CA can introduce its successor: publish a bundle signed by
  the old CA that lists both, then sign with the new one. A device that was
  offline for the whole overlap cannot follow.

Certificate revocation is not checked. `pki/crl_url.txt` is readable through
`Contract.Bundle.crl_urls/1`, but no CRL is fetched: a check that soft-fails
when the CRL cannot be had adds little, one that hard-fails takes the device
offline with the CRL server, and a device's bootstrap anchor could not be
revoked this way anyway. A compromised issuing CA is rotated out of the
bundle's trust chain; a compromised bootstrap anchor needs new firmware.

## MQTT

`SootDeviceProtocol.MQTT.Client` connects as the enrolled device: MQTT 5, the
operational certificate, client id = device id, username = tenant id. Those are
not options; the broker checks the pair against the certificate, and the
backend's ACLs are written in terms of them. The broker's host, port and
whether to use TLS come from `broker.json` of the contract bundle; `:host`,
`:port` and `:tls` in `:transport_opts` override it key by key (and are the
only source when the bundle has no `broker.json`).

The client keeps the connection up: a failed or lost connection is retried
with capped, jittered exponential backoff, and every subscription is made again
on reconnect. It starts even when the device is not enrolled or no bundle has
named a broker yet, and connects when both are there. `publish/4` returns
`{:error, :not_connected}` while offline; nothing is queued. When the
certificate in storage is replaced (a renewal) or a new bundle names another
broker, the client reconnects.

A subscription or a QoS 1/2 publish the broker's ACL denies comes back as
`{:error, {:subscribe_refused, code}}` / `{:error, {:publish_refused, code}}`.

### Topics come from the contract bundle

There are no default topics. Shadow, commands, actions and plain topics take
theirs from `shadow.json`, `commands.json`, `actions.json` and `topics.json`,
fill the `:tenant_id` and
`:device_id` placeholders with the enrolled identity, and use the declared QoS,
retain flags and payload formats. Without a bundle entry nothing is subscribed
or published. Each component reads the cached bundle at start and is handed
every new one by the supervisor; it then unsubscribes what is gone and
subscribes what is new.

* **Commands** (`Commands.Dispatcher`): handlers are registered by command
  name. A handler without a command in the bundle, and a bundle command without
  a handler, are logged as warnings. The payload is decoded in the declared
  `payload_format`; for a `reply: true` command the handler's result is
  published to the request's MQTT 5 response topic with its correlation data,
  in `reply_format`, including errors (see the module documentation for the
  reply conventions).
* **Shadow** (`Shadow.Sync`): subscribes to `desired` and `delta`, publishes
  `reported`, and publishes `get` on every (re)connect to be sent the desired
  state. Keys outside the declared `desired_attributes` are ignored, keys
  outside `reported_attributes` are refused by `report/3`.
* **Actions** (`Actions.call/4`): publishes the request and, for a
  `reply: true` action, waits for the answer on `<topic>/reply/<id>` up to the
  declared timeout.

* **Plain topics** (`Topics`): `publish/4` to a topic declared `:outbound` or
  `:bidirectional`, `subscribe/3` (or `handlers:` at start) to one declared
  `:inbound` or `:bidirectional`, by the declaration's `as` name, with its
  QoS, retain flag and payload format. A name the bundle does not list is
  `{:error, :unknown_topic}`; the wrong direction is
  `{:error, {:not_publishable | :not_subscribable, direction}}`. Publishing on
  a pattern with a wildcard takes the concrete topic as `topic:`.

A command, action, topic or shadow in a format this build cannot handle (`cbor`
without the `:cbor` dependency) is not set up, and an error says so when the
bundle is applied.

## Telemetry

The backend ingests `POST /ingest/<stream>` bodies as ClickHouse
`ArrowStream`, so every batch is an Arrow IPC stream whose columns follow the
stream's schema descriptor from the contract bundle
(`SootDeviceProtocol.Telemetry.Encoder.Arrow`). A stream uploads nothing until
the bundle has supplied its fingerprint and descriptor; a 409 fingerprint
mismatch triggers a contract refresh.

Mobius is the store for numeric data. A stream is in one of two modes:

* **batch** binds schema fields to Mobius metrics. On each interval the
  pipeline reads Mobius history from a persisted cursor, builds one row per
  resolution window, and uploads. The cursor and sequence number advance only
  when the backend accepts the batch.
* **immediate** uploads each reported row at once. A small bounded in-memory
  outbox with backoff covers transient failures and is lost on restart.

### Retries

A batch is fixed before it is first sent: its rows and sequence range are
persisted as the stream's pending batch, and every retry, including after a
restart, sends exactly those bytes. Newer data waits for the next batch. The
backend acknowledges an identical retry of a batch it already stored without
storing it again, so a lost acknowledgement does not duplicate rows. A batch
the backend rejects as invalid (`400 invalid_body`, `413`) is dropped rather
than retried for ever.

### Stale values

Mobius holds a last value until it is replaced. To keep a sensor that stopped
reporting from showing up as a flat line, a `:last_value` field is filled only
if the metric was reported within `max_age_s` before the window's end
(default: within the window). Otherwise the field is null, and a window
missing a `required` field is skipped. Set `max_age_s: :infinity` on a binding
for state that really does hold. This relies on a Mobius counter per
last-value metric; `Pipeline.mobius_metrics/1` returns the definitions.

### Before the clock is set

Nothing is uploaded while the clock is not synchronised
(`SootDeviceProtocol.Telemetry.Clock`; NervesTime is used when it is running,
without being a dependency). Afterwards, immediate rows reported in the
meantime go up with their real time, reconstructed from the monotonic clock.
Batch windows recorded before the sync are, by default, dropped: a Mobius
instance without a clock stamped them with the wrong time and they cannot be
re-dated. Start Mobius with `clock: SootDeviceProtocol.Telemetry.Clock` and
the pipeline with `pre_sync: :keep` and they are kept instead: Mobius then
holds back its pre-sync snapshots (the last 100) and re-stamps them once the
time is known.

### Flash wear

* A batch stream writes storage twice per uploaded batch (default every five
  minutes).
* An immediate stream does not write per row: it reserves sequence numbers in
  blocks (`sequence_block`, default 100) and writes once per block. After a
  crash the stream skips the rest of its block, so sequence numbers have gaps
  but never repeat.
* Mobius writes its whole history on every autosave. `autosave_interval: 900`
  above is 96 writes a day; what is at stake is the batch backlog not yet
  uploaded when power is cut, which is normally one upload interval and only
  grows during an outage. Mobius's own default is no autosave (history saved
  on clean shutdown only).

### What survives an outage

Batch streams buffer nothing themselves; the backlog is whatever Mobius still
holds. With Mobius's default tiers that is per-second snapshots for 2 minutes,
per-minute for 2 hours, hourly for 2 days and daily for 60 days. So a stream
with a one-minute resolution catches up with full one-minute rows after an
outage of up to 2 hours; a longer outage is filled in with one row per hour,
then one per day, and nothing older than 60 days. In those coarser rows,
counter and sum increases and summary statistics are still exact for the
stretch each row covers; last-value columns hold only the value at each
retained snapshot. A resolution finer than a minute only holds for Mobius's
per-second tier (2 minutes by default; size it with `Mobius.RRD.new/1`).
Mobius history survives a reboot as far as it was saved: on clean shutdown,
and every `:autosave_interval` seconds if set.

See `SootDeviceProtocol.Telemetry.Pipeline` for the options, the response
handling and the stream configuration, and
`SootDeviceProtocol.Telemetry.Windows` for how rows are derived.

## Testing a device

`SootDeviceProtocol.Test.*` ships in `lib/` for downstream suites:
`PKI` (ephemeral CA, device certificates, signed contract bundles), `FakeHTTP`
(stubbed responses), `Ingest` (a plug that behaves like the backend's ingest
endpoint and decodes what it received), `Backend` (a plug that enrolls, serves
a signed contract bundle and ingests: enough backend to boot a device against)
and `PlugHTTP` (an HTTP client that calls a plug in-process).

They speak the real contract: `PKI.build_bundle/2` writes `topics.json`,
`commands.json`, `actions.json`, `shadow.json`, `broker.json` and the `pki/`
assets in the shapes `soot_contracts` publishes, and `Backend`'s `/enroll`
answers like `SootCore.Plug.Enroll` (a new device UUID, the tenant UUID, the
serial, a certificate with the `/O=<tenant>/CN=<device>` subject and identity
URI). `PKI.enroll/4` puts such an identity into storage without running
enrollment.

`mix test` includes `test/integration/backend_ingest_test.exs`, which runs the
pipeline against the backend's real ingest endpoint, `SootTelemetry.Plug.Ingest`
(soot_telemetry `main`, a test-only dependency): body validation against the
schema, server-set columns, and the retry and replay rules. It excludes three
tagged integration suites:

* `mix test --only emqx` boots a whole device against EMQX with the rules and
  the certificate check `ash_mqtt` (a test-only dependency) generates: the
  ACL file for a resource with commands, actions and a shadow, deny by
  default, and the HTTP authenticator that binds client id and username to the
  client certificate. The test plays the backend with `AshMqtt.Runtime` as a
  backend user: the device answers a command, syncs its shadow, calls an
  action, and is refused when it subscribes or publishes on another device's
  topics or connects under another identity. Enrollment and the contract
  endpoint are `Test.Backend`; the endpoint the authenticator calls is a
  stand-in with the contract of `SootCore.Plug.BrokerAuth`. It needs Docker
  and starts and removes its own container
  (`test/integration/emqx_acl_test.exs`). CI runs it.

* `mix test --only mqtt_broker` runs the MQTT client, shadow and commands
  against Mosquitto with client certificates required. It needs Docker and
  starts and removes its own container (`test/integration/mqtt_broker_test.exs`).
  CI runs it.
* `mix test --only clickhouse` needs a ClickHouse server (the test files say
  how to start one). `clickhouse_arrow_test.exs` inserts an encoded batch of
  every field type; `backend_clickhouse_test.exs` runs the whole path with
  nothing imitated: the pipeline uploads to the backend's ingest plug, its
  ClickHouse writer inserts into a table created from the backend's DDL, and
  the rows are read back with SQL.

`Test.PKI.issue/3` takes `san:` (DNS names and IP tuples), since clients check
the host name.

## Installer

```bash
mix igniter.install soot_device_protocol
```

generates a `<App>.SootDeviceConfig` helper that reads runtime config from
the application environment and seeds `config/config.exs` with env-overridable
placeholders for the URLs, credentials, trust chain, broker and storage
paths, and adds Mobius and `SootDeviceProtocol.Supervisor` to the supervision
tree. Enrollment and contract refresh run as generated; MQTT starts when
`mqtt` is true (the broker comes from the contract bundle; `mqtt_host` /
`mqtt_port` override it), telemetry when `telemetry_streams` is configured.
Shadow, command and action handlers are yours to add to `protocol_opts/1`
(there is a commented example). For the declarative DSL use
`mix igniter.install soot_device` instead; the two installers are
alternatives.
