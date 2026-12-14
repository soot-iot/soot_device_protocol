# The suite writes to temporary directories hundreds of times; syncing
# each write to the disk slows it down for nothing (local_test.exs
# turns it back on for its own check).
Application.put_env(:soot_device_protocol, :storage_sync, false)

ExUnit.start(capture_log: true, exclude: [:clickhouse, :mqtt_broker, :emqx])
