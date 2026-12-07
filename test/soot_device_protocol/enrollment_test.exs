defmodule SootDeviceProtocol.EnrollmentTest do
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.{Enrollment, Storage}
  alias SootDeviceProtocol.Storage.Memory
  alias SootDeviceProtocol.Test.{FakeHTTP, PKI}

  @url "https://example.test/enroll"

  setup do
    {:ok, http} = FakeHTTP.start_link()
    {:ok, storage} = Memory.open()

    ca = PKI.build_ca("/CN=Enrollment CA")
    bootstrap = PKI.issue(ca, "/CN=bootstrap")

    %{
      http: http,
      storage: storage,
      ca: ca,
      bootstrap: bootstrap
    }
  end

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"

  defp response(ctx, issued, overrides \\ %{}) do
    Map.merge(
      %{
        "certificate_pem" => issued.cert_pem,
        "chain_pem" => issued.cert_pem <> ctx.ca.cert_pem,
        "device_id" => @device,
        "tenant_id" => @tenant,
        "serial" => "ACME-0001",
        "identity_uri" => "urn:soot:tenant:#{@tenant}:device:#{@device}",
        "state" => "operational"
      },
      overrides
    )
  end

  defp start(ctx, extra \\ []) do
    Enrollment.start_link(
      [
        storage: ctx.storage,
        enroll_url: @url,
        enrollment_token: "TOKEN",
        bootstrap_cert: ctx.bootstrap.cert_pem,
        bootstrap_key: ctx.bootstrap.key_pem,
        trust_pems: [ctx.ca.cert_pem],
        http_client: FakeHTTP,
        http_opts: [agent: ctx.http],
        auto_enroll: false,
        name: nil
      ] ++ extra
    )
  end

  test "enrolls and persists operational identity", ctx do
    issued = PKI.issue_device(ctx.ca, @tenant, @device)
    response = response(ctx, issued)

    FakeHTTP.stub(ctx.http, :post, @url, {200, [], Jason.encode!(response)})

    {:ok, pid} =
      Enrollment.start_link(
        storage: ctx.storage,
        enroll_url: @url,
        enrollment_token: "TOKEN",
        bootstrap_cert: ctx.bootstrap.cert_pem,
        bootstrap_key: ctx.bootstrap.key_pem,
        trust_pems: [ctx.ca.cert_pem],
        http_client: FakeHTTP,
        http_opts: [agent: ctx.http],
        auto_enroll: false,
        name: nil
      )

    refute Enrollment.enrolled?(pid)
    assert {:ok, :enrolled} = Enrollment.ensure_enrolled(pid)
    assert Enrollment.enrolled?(pid)

    assert {:ok, identity} = Enrollment.operational_identity(pid)
    assert identity.cert_pem == issued.cert_pem
    assert identity.device_id == @device
    assert identity.tenant_id == @tenant
    refute identity.key_pem == nil

    assert {:ok, @tenant} = Storage.get(ctx.storage, :tenant_id)
    assert {:ok, @device} = Storage.get(ctx.storage, :device_id)
    assert {:ok, "ACME-0001"} = Storage.get(ctx.storage, :serial)

    [request] = FakeHTTP.requests(ctx.http)
    assert request.method == :post
    assert request.url == @url
    body = Jason.decode!(request.body)
    assert body["token"] == "TOKEN"
    assert body["csr_pem"] =~ "CERTIFICATE REQUEST"

    # the CSR carries the key only; the backend decides the subject
    csr = X509.CSR.from_pem!(body["csr_pem"])
    assert X509.CSR.valid?(csr)
    assert X509.RDNSequence.to_string(X509.CSR.subject(csr)) == "/CN=soot-device"
  end

  test "ids are stored in lower case", ctx do
    issued = PKI.issue_device(ctx.ca, @tenant, @device)

    response =
      response(ctx, issued, %{
        "device_id" => String.upcase(@device),
        "tenant_id" => String.upcase(@tenant)
      })

    FakeHTTP.stub(ctx.http, :post, @url, {200, [], Jason.encode!(response)})
    {:ok, pid} = start(ctx)
    assert {:ok, :enrolled} = Enrollment.ensure_enrolled(pid)

    assert {:ok, %{device_id: @device, tenant_id: @tenant}} =
             Enrollment.read_identity(ctx.storage)
  end

  test "a response without tenant_id takes the tenant from the certificate", ctx do
    issued = PKI.issue_device(ctx.ca, @tenant, @device)
    response = ctx |> response(issued) |> Map.drop(["tenant_id", "identity_uri", "serial"])
    FakeHTTP.stub(ctx.http, :post, @url, {200, [], Jason.encode!(response)})

    {:ok, pid} = start(ctx)
    assert {:ok, :enrolled} = Enrollment.ensure_enrolled(pid)
    assert {:ok, @tenant} = Storage.get(ctx.storage, :tenant_id)
    assert :error = Storage.get(ctx.storage, :serial)
  end

  test "a response that names no tenant anywhere is refused", ctx do
    issued = PKI.issue(ctx.ca, "/CN=op")
    response = ctx |> response(issued) |> Map.delete("tenant_id")
    FakeHTTP.stub(ctx.http, :post, @url, {200, [], Jason.encode!(response)})

    {:ok, pid} = start(ctx)
    assert {:error, :enroll_response_without_tenant} = Enrollment.ensure_enrolled(pid)
    refute Enrollment.enrolled?(pid)
    assert :error = Enrollment.read_identity(ctx.storage)
  end

  describe "a device enrolled before the tenant id was stored" do
    defp legacy(ctx, issued, device_id) do
      Storage.put(ctx.storage, :operational_cert_pem, issued.cert_pem)
      Storage.put(ctx.storage, :operational_chain_pem, issued.cert_pem)
      Storage.put(ctx.storage, :operational_key_pem, issued.key_pem)
      Storage.put(ctx.storage, :device_id, device_id)
    end

    test "gets its tenant from the certificate's identity URI, written back at start", ctx do
      # subject as the device chose it then; only the SAN names the identity
      private = X509.PrivateKey.new_ec(:secp256r1)

      cert =
        X509.Certificate.new(
          X509.PublicKey.derive(private),
          "/CN=ACME-0001",
          ctx.ca.cert,
          ctx.ca.private,
          template: :server,
          extensions: [
            subject_alt_name:
              X509.Certificate.Extension.subject_alt_name([
                {:uniformResourceIdentifier, ~c"urn:soot:tenant:#{@tenant}:device:#{@device}"}
              ])
          ]
        )

      issued = %{
        cert_pem: X509.Certificate.to_pem(cert),
        key_pem: X509.PrivateKey.to_pem(private)
      }

      legacy(ctx, issued, @device)

      assert {:ok, %{tenant_id: @tenant, device_id: @device}} =
               Enrollment.read_identity(ctx.storage)

      assert :error = Storage.get(ctx.storage, :tenant_id)

      {:ok, pid} = start(ctx)
      assert Enrollment.enrolled?(pid)
      assert {:ok, @tenant} = Storage.get(ctx.storage, :tenant_id)
      assert FakeHTTP.requests(ctx.http) == []
    end

    test "gets it from an /O=<tenant>/CN=<device> subject when there is no URI", ctx do
      issued = PKI.issue(ctx.ca, "/O=#{@tenant}/CN=#{@device}", san: ["x.example"])
      legacy(ctx, issued, @device)

      assert {:ok, %{tenant_id: @tenant, device_id: @device}} =
               Enrollment.read_identity(ctx.storage)
    end

    test "stays enrolled without a tenant when the certificate names none", ctx do
      issued = PKI.issue(ctx.ca, "/O=Acme Corp/CN=ACME-0001")
      legacy(ctx, issued, "device-existing")

      assert {:ok, %{tenant_id: nil, device_id: "device-existing"}} =
               Enrollment.read_identity(ctx.storage)

      {:ok, pid} = start(ctx)
      assert Enrollment.enrolled?(pid)
      assert :error = Storage.get(ctx.storage, :tenant_id)
    end
  end

  test "boots into :enrolled when storage already has identity", ctx do
    issued = PKI.issue(ctx.ca, "/CN=op")
    Storage.put(ctx.storage, :operational_cert_pem, issued.cert_pem)
    Storage.put(ctx.storage, :operational_chain_pem, issued.cert_pem)
    Storage.put(ctx.storage, :operational_key_pem, issued.key_pem)
    Storage.put(ctx.storage, :device_id, "device-existing")

    {:ok, pid} =
      Enrollment.start_link(
        storage: ctx.storage,
        enroll_url: @url,
        http_client: FakeHTTP,
        http_opts: [agent: ctx.http],
        auto_enroll: false,
        name: nil
      )

    assert Enrollment.enrolled?(pid)
    assert {:ok, _} = Enrollment.operational_identity(pid)
    assert FakeHTTP.requests(ctx.http) == []
  end

  test "fails on backend HTTP error", ctx do
    FakeHTTP.stub(ctx.http, :post, @url, {403, [], Jason.encode!(%{error: "invalid_token"})})

    {:ok, pid} =
      Enrollment.start_link(
        storage: ctx.storage,
        enroll_url: @url,
        enrollment_token: "BAD",
        bootstrap_cert: ctx.bootstrap.cert_pem,
        bootstrap_key: ctx.bootstrap.key_pem,
        trust_pems: [ctx.ca.cert_pem],
        http_client: FakeHTTP,
        http_opts: [agent: ctx.http],
        auto_enroll: false,
        name: nil
      )

    assert {:error, {:enroll_http_error, 403, _}} = Enrollment.ensure_enrolled(pid)
    refute Enrollment.enrolled?(pid)
  end

  test "fails when required inputs are missing", ctx do
    {:ok, pid} =
      Enrollment.start_link(
        storage: ctx.storage,
        enroll_url: @url,
        http_client: FakeHTTP,
        http_opts: [agent: ctx.http],
        auto_enroll: false,
        name: nil
      )

    assert {:error, :missing_enrollment_token} = Enrollment.ensure_enrolled(pid)
  end

  test "auto-enrolls on start when storage is empty", ctx do
    issued = PKI.issue_device(ctx.ca, @tenant, @device)
    response = response(ctx, issued)

    FakeHTTP.stub(ctx.http, :post, @url, {200, [], Jason.encode!(response)})

    {:ok, pid} =
      Enrollment.start_link(
        storage: ctx.storage,
        enroll_url: @url,
        enrollment_token: "TOK",
        bootstrap_cert: ctx.bootstrap.cert_pem,
        bootstrap_key: ctx.bootstrap.key_pem,
        trust_pems: [ctx.ca.cert_pem],
        http_client: FakeHTTP,
        http_opts: [agent: ctx.http],
        name: nil
      )

    # The continue runs synchronously after init, so by the time enrolled?/1
    # returns we should already be enrolled.
    Process.sleep(20)
    assert Enrollment.enrolled?(pid)
  end
end
