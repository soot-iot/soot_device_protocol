import Config

config :logger, level: :warning

# For test/integration/backend_ingest_test.exs, which runs the real
# backend ingest plug (soot_telemetry, a test-only dependency).
config :ash, default_string_length_count: :codepoints
config :soot_telemetry, ash_domains: [SootTelemetry.Domain]
