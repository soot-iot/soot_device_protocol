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
| Identity: bootstrap cert + token → operational mTLS identity | `SootDeviceProtocol.Enrollment` |
| Contract bundle fetch, signature check, change notification | `SootDeviceProtocol.Contract.Refresh` |
| MQTT 5 client with reconnect (emqtt, optional dep, or the in-memory test transport) | `SootDeviceProtocol.MQTT.Client` |
| TLS options: chain and host name verification, in-memory client identity | `SootDeviceProtocol.TLS` |
| Shadow desired/reported reconciliation | `SootDeviceProtocol.Shadow.Sync` |
| Command dispatch with correlation replies | `SootDeviceProtocol.Commands.Dispatcher` |
| Telemetry upload as Arrow IPC | `SootDeviceProtocol.Telemetry.Pipeline` |
| Key/value persistence (file system or ETS) | `SootDeviceProtocol.Storage` |

## Installation

Not on Hex yet:

```elixir
{:soot_device_protocol, github: "soot-iot/soot_device_protocol", branch: "main"}
```

It brings in [Mobius](https://github.com/mobius-home/mobius) and
[arrow](https://github.com/lawik/arrow) (both pure Elixir, from GitHub).
`emqtt` is optional and only needed for the real MQTT transport. Building it
compiles the `quicer` NIF from source (needs `cmake` and a C toolchain); with
emqtt 1.16 / quicer 0.2.15 that works with GCC 13 and fails with GCC 15,
which is why CI runs on `ubuntu-24.04`.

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
     trust_pems: trust,
     subject: "/CN=ACME-EU-WIDGET-0001-000001"
   ],
   mqtt: [transport_opts: [host: "mqtt.example.com", port: 8883, trust_pems: trust]],
   contract_refresh: [
     url: "https://soot.example.com/.well-known/soot/contract",
     trust_pems: trust
   ],
   shadow: [
     base_topic: "tenants/acme/devices/ACME-EU-WIDGET-0001-000001/shadow",
     mqtt_client: SootDeviceProtocol.MQTT.Client,
     handlers: %{led: fn value, _meta -> MyApp.Led.set(value) end}
   ],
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
```

Contract refresh, the telemetry pipeline and the MQTT client present the
operational identity that enrollment stored; no certificate needs to be passed
to them, and the private key is handed to `:ssl` in memory, never written to a
file.

## TLS

Every outbound connection (HTTP and MQTT) verifies the server's chain against
`:trust_pems` and its certificate against the host being connected to
(`SootDeviceProtocol.TLS`). There is no switch to relax this. A server reached
by IP address needs an `iPAddress` subject alternative name; an `https` request
without trust certificates is refused before it is made.

## MQTT

`SootDeviceProtocol.MQTT.Client` connects with the enrolled certificate, and
keeps the connection up: a failed or lost connection is retried with capped,
jittered exponential backoff, every subscription is made again on reconnect,
and `Shadow.Sync` publishes its reported state again. The client starts even
when the broker is unreachable or the device is not enrolled yet. `publish/4`
returns `{:error, :not_connected}` while offline; nothing is queued. When the
certificate in storage is replaced (a renewal), the client notices within
`:stale_check_ms` (default 60 s) and reconnects with the new one.

The contract bundle does not carry the broker's address, so the host and port
are configuration.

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
`PKI` (ephemeral CA, signed contract bundles), `FakeHTTP` (stubbed
responses), `Ingest` (a plug that behaves like the backend's ingest endpoint
and decodes what it received), `Backend` (a plug that enrolls, serves a signed
contract bundle and ingests: enough backend to boot a device against) and
`PlugHTTP` (an HTTP client that calls a plug in-process).

`mix test` includes `test/integration/backend_ingest_test.exs`, which runs the
pipeline against the backend's real ingest endpoint, `SootTelemetry.Plug.Ingest`
(soot_telemetry `main`, a test-only dependency): body validation against the
schema, server-set columns, and the retry and replay rules. It excludes two
tagged integration suites:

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
placeholders for the URLs, serial, credentials, trust chain, broker and storage
paths, and adds Mobius and `SootDeviceProtocol.Supervisor` to the supervision
tree. Enrollment and contract refresh run as generated; MQTT starts when
`mqtt_host` is set, telemetry when `telemetry_streams` is configured.
Shadow and commands handlers are yours to add to `protocol_opts/1` (there is a
commented example). For the declarative DSL use
`mix igniter.install soot_device` instead; the two installers are
alternatives.
