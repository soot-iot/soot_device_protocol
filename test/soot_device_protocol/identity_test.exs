defmodule SootDeviceProtocol.IdentityTest do
  use ExUnit.Case, async: true
  doctest SootDeviceProtocol.Identity

  alias SootDeviceProtocol.Identity
  alias SootDeviceProtocol.Test.PKI

  @tenant "0b1e7c5e-0000-4000-8000-00000000aaaa"
  @device "0b1e7c5e-0000-4000-8000-00000000dddd"

  test "uri/2 and parse_uri/1 are inverses; ids come back in lower case" do
    uri = Identity.uri(@tenant, @device)
    assert uri == "urn:soot:tenant:#{@tenant}:device:#{@device}"
    assert {:ok, %{tenant_id: @tenant, device_id: @device}} = Identity.parse_uri(uri)

    assert {:ok, %{tenant_id: @tenant, device_id: @device}} =
             Identity.parse_uri(Identity.uri(String.upcase(@tenant), String.upcase(@device)))

    assert :error = Identity.parse_uri("urn:soot:tenant::device:x")
    assert :error = Identity.parse_uri("urn:soot:tenant:t")
  end

  test "from_certificate/1 reads the identity URI" do
    ca = PKI.build_ca()
    issued = PKI.issue_device(ca, @tenant, @device)

    assert {:ok, %{tenant_id: @tenant, device_id: @device}} =
             Identity.from_certificate(issued.cert_pem)
  end

  test "from_certificate/1 falls back to an /O=<uuid>/CN=<uuid> subject" do
    ca = PKI.build_ca()
    issued = PKI.issue(ca, "/O=#{@tenant}/CN=#{@device}", san: ["host.example"])

    assert {:ok, %{tenant_id: @tenant, device_id: @device}} =
             Identity.from_certificate(issued.cert_pem)
  end

  test "a subject that merely has an O and a CN is not an identity" do
    ca = PKI.build_ca()
    assert :error = Identity.from_certificate(PKI.issue(ca, "/O=Acme/CN=ACME-0001").cert_pem)
    assert :error = Identity.from_certificate(PKI.issue(ca, "/CN=#{@device}").cert_pem)
    assert :error = Identity.from_certificate("not a certificate")
  end
end
