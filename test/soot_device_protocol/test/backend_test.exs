defmodule SootDeviceProtocol.Test.BackendTest do
  @moduledoc """
  The whole runtime against the in-process backend: enrollment, the
  contract reaching the pipeline, an upload as the enrolled device.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.{Contract, Enrollment, Storage}
  alias SootDeviceProtocol.Telemetry.Pipeline
  alias SootDeviceProtocol.Test.{Backend, Ingest, PKI, PlugHTTP}

  @door %{
    name: "door",
    schema: %{
      name: "door",
      fields: [
        %{name: "ts", type: "timestamp_us", required: true},
        %{name: "device_id", type: "string", required: true, server_set: true},
        %{name: "open", type: "bool", required: true},
        %{name: "sequence", type: "uint64", monotonic: true}
      ]
    }
  }

  setup do
    ca = PKI.build_ca()
    {:ok, backend} = Backend.start(ca: ca, streams: [@door], token: "letmein")
    {:ok, storage} = Storage.Memory.open()
    bootstrap = PKI.issue(ca, "/CN=bootstrap")
    http = [http_client: PlugHTTP, http_opts: [plug: {Backend, backend: backend}]]

    opts = [
      name: nil,
      storage: storage,
      enrollment:
        [
          name: :backend_test_enrollment,
          enroll_url: "https://backend.test/enroll",
          enrollment_token: "letmein",
          bootstrap_cert: bootstrap.cert_pem,
          bootstrap_key: bootstrap.key_pem,
          trust_pems: [ca.cert_pem],
          subject: "/CN=DEV-42",
          auto_enroll: false
        ] ++ http,
      contract_refresh:
        [
          name: :backend_test_contract,
          url: "https://backend.test/.well-known/soot/contract",
          trust_pems: [ca.cert_pem],
          auto_refresh: false
        ] ++ http,
      telemetry:
        [
          name: :backend_test_pipeline,
          base_url: "https://backend.test",
          trust_pems: [ca.cert_pem],
          auto_flush?: false,
          streams: [{"door", %{mode: :immediate, static: %{device_id: "DEV-42"}}}]
        ] ++ http
    ]

    %{backend: backend, storage: storage, opts: opts}
  end

  test "enroll, fetch the contract, upload", ctx do
    start_supervised!({SootDeviceProtocol.Supervisor, ctx.opts})

    assert {:ok, :enrolled} = Enrollment.ensure_enrolled(:backend_test_enrollment)
    assert Backend.enrolled(ctx.backend) == ["DEV-42"]
    assert {:ok, %{device_id: "DEV-42"}} = Enrollment.read_identity(ctx.storage)

    assert {:ok, :updated} = Contract.Refresh.refresh(:backend_test_contract)

    assert %{streams: %{"door" => %{contract?: true, fingerprint: "fp-door"}}} =
             Pipeline.stats(:backend_test_pipeline)

    assert {:ok, 1} = Pipeline.report(:backend_test_pipeline, "door", %{open: true})
    assert %{rows: 0} = Pipeline.stats(:backend_test_pipeline)

    assert [batch] = ctx.backend |> Backend.ingest() |> Ingest.accepted()
    assert [%{"open" => true, "sequence" => 1} = row] = Ingest.rows(batch)
    refute Map.has_key?(row, "device_id")
  end

  test "a wrong enrollment token is refused", ctx do
    opts = put_in(ctx.opts, [:enrollment, :enrollment_token], "wrong")
    start_supervised!({SootDeviceProtocol.Supervisor, opts})

    assert {:error, {:enroll_http_error, 403, %{"error" => "invalid_token"}}} =
             Enrollment.ensure_enrolled(:backend_test_enrollment)

    assert Backend.enrolled(ctx.backend) == []
  end

  test "put_streams/2 publishes a new bundle", ctx do
    start_supervised!({SootDeviceProtocol.Supervisor, ctx.opts})
    assert {:ok, :updated} = Contract.Refresh.refresh(:backend_test_contract)
    assert {:ok, :unchanged} = Contract.Refresh.refresh(:backend_test_contract)

    Backend.put_streams(ctx.backend, [Map.put(@door, :fingerprint, "fp-door-v2")])
    assert {:ok, :updated} = Contract.Refresh.refresh(:backend_test_contract)

    assert %{streams: %{"door" => %{fingerprint: "fp-door-v2"}}} =
             Pipeline.stats(:backend_test_pipeline)
  end
end
