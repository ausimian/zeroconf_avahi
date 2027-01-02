Code.require_file("../../contract/loader.exs", __DIR__)

defmodule Zeroconf.Avahi.ContractTest do
  use ExUnit.Case, async: true

  use Zeroconf.Contract.FakeSuite, fixture: Zeroconf.Avahi.Contract.FakeFixture

  alias Zeroconf.Avahi.Contract.FakeFixture
  alias Zeroconf.Avahi.Test.FakeDBus
  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record}

  describe "Avahi contract fixture regressions" do
    test "abandoned registration release delivers a real handle-bearing completion and frees it" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      :ok = FakeFixture.script_stalled_register_service(ctx, "LateHandleSvc", self())

      caller =
        spawn(fn ->
          Zeroconf.register_service(ctx.zc,
            name: "LateHandleSvc",
            type: "_http._tcp",
            port: 4120
          )
        end)

      mon = Process.monitor(caller)
      assert_receive {:stalled_registration, stall_token}, 2_000

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^mon, :process, ^caller, :killed}, 1_000

      Helpers.wait_until(fn -> Helpers.registry_stats(ctx.zc).pending == 0 end)
      trace_before = FakeDBus.trace(ctx.bus)

      :ok = FakeFixture.release_stalled_registration(ctx, stall_token)

      new_trace = Enum.drop(FakeDBus.trace(ctx.bus), length(trace_before))
      assert Enum.any?(new_trace, &match?({:call, %{member: "EntryGroupNew"}}, &1))
      assert Enum.any?(new_trace, &match?({:call, %{member: "Free"}}, &1))
      Helpers.assert_clean_state(FakeFixture, ctx)
    end

    test "stalled resolve_address uses real deadline expiry and cancels pending D-Bus call" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      :ok = FakeFixture.script_resolve_address(ctx, {192, 0, 2, 77}, :stall)

      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_address(ctx.zc, {192, 0, 2, 77}, timeout: 60)

      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed >= 45
      assert Enum.any?(FakeDBus.trace(ctx.bus), &match?({:cancel_call, _}, &1))
      Helpers.assert_clean_state(FakeFixture, ctx)
    end

    test "lookup scripts are isolated by request identity, consumed once, and handle :address_removed" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      # Host script for one.local must not answer two.local or persist to a second one.local lookup.
      :ok =
        FakeFixture.script_resolve_host(ctx, "one.local", [
          {:address_added, {192, 0, 2, 1}, 2},
          {:address_removed, {192, 0, 2, 1}, 2},
          {:address_added, {0xFD00, 0, 0, 0, 0, 0, 0, 1}, 2}
        ])

      assert [] =
               ctx.zc
               |> Zeroconf.resolve_host("two.local", family: :any, timeout: 40)
               |> Enum.to_list()

      resolved =
        ctx.zc
        |> Zeroconf.resolve_host("one.local", family: :any, timeout: 80)
        |> Enum.to_list()

      assert {192, 0, 2, 1} in resolved
      assert {0xFD00, 0, 0, 0, 0, 0, 0, 1} in resolved

      assert [] =
               ctx.zc
               |> Zeroconf.resolve_host("one.local", family: :any, timeout: 40)
               |> Enum.to_list()

      # Record script for box.local TXT must not answer other.local A.
      rec = %Record{
        name: "box.local",
        type: :txt,
        class: :in,
        rdata: <<3, "a=1">>,
        ttl: nil,
        interface_index: 2
      }

      :ok = FakeFixture.script_query_record(ctx, "box.local", :txt, [{:record_added, rec}])

      assert [] =
               ctx.zc
               |> Zeroconf.query_record("other.local", :a, timeout: 40)
               |> Enum.to_list()

      assert [^rec] =
               ctx.zc
               |> Zeroconf.query_record("box.local", :txt, timeout: 80)
               |> Enum.take(1)

      # Service resolve script for Late must not answer Early.
      late_inst = %Instance{name: "Late", type: "_http._tcp", domain: "local", interface_index: 2}

      early_inst = %Instance{
        name: "Early",
        type: "_http._tcp",
        domain: "local",
        interface_index: 2
      }

      :ok =
        FakeFixture.script_resolve_service(
          ctx,
          late_inst,
          {:ok, %{host: "late.local", port: 8080, txt: []}}
        )

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_service(ctx.zc, early_inst, timeout: 40)

      assert {:ok, %Zeroconf.Service{name: "Late", host: "late.local"}} =
               Zeroconf.resolve_service(ctx.zc, late_inst, timeout: 500)

      Helpers.assert_clean_state(FakeFixture, ctx)
    end

    test "captured browser signal reaches Avahi.Server after cancel and is discarded cleanly" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      assert {:ok, ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self())
      token = FakeFixture.capture_handle(ctx, ref)
      {:captured, avahi_server, _conn_id, match_ref, _path, _iface} = token

      assert is_pid(avahi_server)
      assert is_reference(match_ref)
      assert :ok = Zeroconf.cancel(ctx.zc, ref)

      inst = %Instance{name: "Ghost", type: "_http._tcp", domain: "local", interface_index: 2}
      :ok = FakeFixture.emit_event(ctx, token, {:service_added, inst})

      refute_receive {^ref, _}, 50
      assert Process.alive?(avahi_server)
      assert Process.alive?(ctx.zc)
      Helpers.assert_clean_state(FakeFixture, ctx)
    end
  end
end
