defmodule SootDeviceProtocol.Contract.TrustTest do
  @moduledoc """
  What a contract bundle may and may not do to the device's trust
  anchors (`SootDeviceProtocol.Trust`), through the refresher.
  """
  use ExUnit.Case, async: true

  alias SootDeviceProtocol.Contract.{Bundle, Refresh}
  alias SootDeviceProtocol.{Storage, TLS, Trust}
  alias SootDeviceProtocol.Test.{FakeHTTP, PKI}

  @url "https://example.test/.well-known/soot/contract"

  setup do
    {:ok, http} = FakeHTTP.start_link()
    {:ok, storage} = Storage.Memory.open()

    %{
      http: http,
      storage: storage,
      # burned into the firmware image
      old: PKI.build_ca("/CN=Old CA"),
      # introduced later by a bundle
      new: PKI.build_ca("/CN=New CA"),
      # an attacker's
      rogue: PKI.build_ca("/CN=Rogue CA")
    }
  end

  defp refresher(ctx, extra \\ []) do
    {:ok, pid} =
      Refresh.start_link(
        [
          url: @url,
          storage: ctx.storage,
          trust_pems: [ctx.old.cert_pem],
          http_client: FakeHTTP,
          http_opts: [agent: ctx.http],
          auto_refresh: false,
          name: nil
        ] ++ extra
      )

    pid
  end

  # Publish a bundle signed by `signer` whose trust chain lists `chain`.
  # `tag` only makes the bundle differ from the previous one.
  defp publish(ctx, signer, chain, tag) do
    fixture =
      PKI.build_bundle(signer,
        trust_pem: Enum.map_join(chain, & &1.cert_pem),
        topics: [%{pattern: "bundle/#{tag}"}]
      )

    FakeHTTP.stub(ctx.http, :get, @url, {200, [], fixture.manifest_json})

    for {path, body} <- fixture.assets do
      FakeHTTP.stub(ctx.http, :get, "#{@url}/#{fixture.fingerprint}/#{path}", {200, [], body})
    end

    fixture
  end

  defp ders(cas), do: Enum.flat_map(cas, &TLS.decode_certs(&1.cert_pem))
  defp learned(ctx), do: ctx.storage |> Trust.learned() |> Enum.flat_map(&TLS.decode_certs/1)

  defp trusted(ctx),
    do: ctx.storage |> Trust.pems([ctx.old.cert_pem]) |> Enum.flat_map(&TLS.decode_certs/1)

  describe "CA rotation" do
    test "a bundle signed by a trusted CA introduces the next one", ctx do
      refresher = refresher(ctx)

      # 1. the old CA announces the new one
      publish(ctx, ctx.old, [ctx.old, ctx.new], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert learned(ctx) == ders([ctx.old, ctx.new])

      # 2. the new CA signs, and stops listing the old one
      second = publish(ctx, ctx.new, [ctx.new], 2)
      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert {:ok, %Bundle{fingerprint: fingerprint}} = Refresh.current(refresher)
      assert fingerprint == second.fingerprint
      assert learned(ctx) == ders([ctx.new])

      # the bootstrap anchor is still trusted, whatever the bundle said
      assert trusted(ctx) == ders([ctx.old, ctx.new])
      publish(ctx, ctx.old, [ctx.new], 3)
      assert {:ok, :updated} = Refresh.refresh(refresher)
    end

    test "the learned anchor is used for TLS as well: contract fetches carry it", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.old, [ctx.old, ctx.new], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)

      first = hd(FakeHTTP.requests(ctx.http))
      assert Enum.flat_map(first.opts[:trust_pems], &TLS.decode_certs/1) == ders([ctx.old])

      assert {:ok, :unchanged} = Refresh.refresh(refresher)
      last = List.last(FakeHTTP.requests(ctx.http))

      assert Enum.flat_map(last.opts[:trust_pems], &TLS.decode_certs/1) ==
               ders([ctx.old, ctx.old, ctx.new])
    end

    test "what was learned survives a restart", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.old, [ctx.old, ctx.new], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)
      GenServer.stop(refresher)

      publish(ctx, ctx.new, [ctx.new], 2)
      assert {:ok, :updated} = Refresh.refresh(refresher(ctx))
    end

    test "a device that never saw the announcement cannot follow", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.new, [ctx.new], 1)
      assert {:error, :signature_verification_failed} = Refresh.refresh(refresher)
      assert learned(ctx) == []
    end
  end

  describe "a bundle signed by a CA the device does not trust" do
    test "is rejected and teaches the device nothing", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.old, [ctx.old], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)
      {:ok, good} = Refresh.current(refresher)

      # signed by the attacker, listing the attacker (and, to look
      # plausible, the real CA) as trust chain
      publish(ctx, ctx.rogue, [ctx.rogue, ctx.old], 2)
      assert {:error, :signature_verification_failed} = Refresh.refresh(refresher)

      assert learned(ctx) == ders([ctx.old])
      refute hd(ders([ctx.rogue])) in trusted(ctx)
      assert {:ok, ^good} = Refresh.current(refresher)
      assert {:ok, good.fingerprint} == Storage.get(ctx.storage, :contract_fingerprint)

      # and again: the first attempt did not make the second one pass
      publish(ctx, ctx.rogue, [ctx.rogue], 3)
      assert {:error, :signature_verification_failed} = Refresh.refresh(refresher)
      assert learned(ctx) == ders([ctx.old])
    end

    test "is rejected on a device with no bundle yet", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.rogue, [ctx.rogue], 1)

      assert {:error, :signature_verification_failed} = Refresh.refresh(refresher)
      assert :error = Refresh.current(refresher)
      assert Trust.learned(ctx.storage) == []
    end

    test "cannot remove the bootstrap anchor by being signed with a learned one", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.old, [ctx.old, ctx.new], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)

      # the learned CA drops the bootstrap CA from the chain...
      publish(ctx, ctx.new, [ctx.new], 2)
      assert {:ok, :updated} = Refresh.refresh(refresher)

      # ...and the bootstrap CA can still take the learned one out again
      publish(ctx, ctx.old, [ctx.old], 3)
      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert learned(ctx) == ders([ctx.old])

      publish(ctx, ctx.new, [ctx.new], 4)
      assert {:error, :signature_verification_failed} = Refresh.refresh(refresher)
    end
  end

  describe "what is learned" do
    test "only CA certificates", ctx do
      leaf = PKI.issue(ctx.old, "/CN=server.example")
      refresher = refresher(ctx)

      publish(ctx, ctx.old, [ctx.old, leaf, ctx.new], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert learned(ctx) == ders([ctx.old, ctx.new])
    end

    test "a bundle without a trust chain leaves the learned set alone", ctx do
      refresher = refresher(ctx)
      publish(ctx, ctx.old, [ctx.old, ctx.new], 1)
      assert {:ok, :updated} = Refresh.refresh(refresher)

      fixture = PKI.build_signed_bundle(ctx.old)
      FakeHTTP.stub(ctx.http, :get, @url, {200, [], fixture.manifest_json})

      for {path, body} <- fixture.assets do
        FakeHTTP.stub(ctx.http, :get, "#{@url}/#{fixture.fingerprint}/#{path}", {200, [], body})
      end

      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert learned(ctx) == ders([ctx.old, ctx.new])
    end
  end
end
