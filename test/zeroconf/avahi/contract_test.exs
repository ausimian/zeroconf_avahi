Code.require_file("../../contract/loader.exs", __DIR__)

defmodule Zeroconf.Avahi.ContractTest do
  # Shared contract suite runs 100ms deadline-window tests sensitive to CI CPU contention.
  use ExUnit.Case, async: false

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

      Helpers.wait_until(fn ->
        Enum.any?(FakeDBus.trace(ctx.bus), &match?({:cancel_call, _}, &1))
      end)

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

    test "service resolve and stall scripts isolate by interface_index and domain" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      inst_if2 = %Instance{name: "Dup", type: "_http._tcp", domain: "local", interface_index: 2}
      inst_if5 = %Instance{name: "Dup", type: "_http._tcp", domain: "local", interface_index: 5}

      inst_corp = %Instance{
        name: "Dup",
        type: "_http._tcp",
        domain: "corp.local",
        interface_index: 2
      }

      :ok =
        FakeFixture.script_resolve_service(
          ctx,
          inst_if2,
          {:ok, %{host: "if2.local", port: 8002, txt: [], interface_index: 2}}
        )

      # Different interface and different domain must not steal interface 2's script.
      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_service(ctx.zc, inst_if5, timeout: 40)

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_service(ctx.zc, inst_corp, timeout: 40)

      assert {:ok, %Zeroconf.Service{host: "if2.local", port: 8002, interface_index: 2}} =
               Zeroconf.resolve_service(ctx.zc, inst_if2, timeout: 500)

      # Stalled service script for local must not be consumed by corp.local.
      :ok = FakeFixture.script_stalled_resolve_service(ctx, inst_if2, self())

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_service(ctx.zc, inst_corp, timeout: 40)

      refute_receive {:stalled_lookup, _}, 30

      task = Task.async(fn -> Zeroconf.resolve_service(ctx.zc, inst_if2, timeout: 2_000) end)
      assert_receive {:stalled_lookup, stall_token}, 1_000

      :ok =
        FakeFixture.release_stalled_lookup(
          ctx,
          stall_token,
          {:ok, %{host: "stalled.local", port: 8080, txt: [], interface_index: 2}}
        )

      assert {:ok, %Zeroconf.Service{host: "stalled.local"}} = Task.await(task, 2_000)
      Helpers.assert_clean_state(FakeFixture, ctx)
    end

    test "host and raw record scripts stay isolated and single-family resolve_host retires unused family" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      v4 = {192, 0, 2, 40}
      v6 = {0xFD00, 0, 0, 0, 0, 0, 0, 40}

      # (a) query_record(:a) must not consume a script_resolve_host script.
      :ok = FakeFixture.script_resolve_host(ctx, "web.local", [{:address_added, v4, 2}])

      assert [] =
               ctx.zc
               |> Zeroconf.query_record("web.local", :a, timeout: 40)
               |> Enum.to_list()

      assert [^v4] =
               ctx.zc
               |> Zeroconf.resolve_host("web.local", family: :inet, timeout: 200)
               |> Enum.take(1)

      # (b) IPv6-only resolve_host must retire the unused IPv4 portion of a mixed A+AAAA script.
      :ok =
        FakeFixture.script_resolve_host(ctx, "web.local", [
          {:address_added, v4, 2},
          {:address_added, v6, 2}
        ])

      assert [^v6] =
               ctx.zc
               |> Zeroconf.resolve_host("web.local", family: :inet6, timeout: 200)
               |> Enum.take(1)

      assert [] =
               ctx.zc
               |> Zeroconf.resolve_host("web.local", family: :inet, timeout: 50)
               |> Enum.to_list()

      Helpers.assert_clean_state(FakeFixture, ctx)
    end

    test "exact-interface service response takes precedence over wildcard interface-0 stall" do
      {:ok, ctx} = FakeFixture.start_server([])
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      inst_any = %Instance{name: "Pref", type: "_http._tcp", domain: "local", interface_index: 0}
      inst_if2 = %Instance{name: "Pref", type: "_http._tcp", domain: "local", interface_index: 2}
      inst_if5 = %Instance{name: "Pref", type: "_http._tcp", domain: "local", interface_index: 5}

      :ok = FakeFixture.script_stalled_resolve_service(ctx, inst_any, self())

      :ok =
        FakeFixture.script_resolve_service(
          ctx,
          inst_if2,
          {:ok, %{host: "exact-if2.local", port: 8002, txt: [], interface_index: 2}}
        )

      # Interface 2 must resolve via its exact script without consuming the wildcard stall.
      assert {:ok, %Zeroconf.Service{host: "exact-if2.local", port: 8002, interface_index: 2}} =
               Zeroconf.resolve_service(ctx.zc, inst_if2, timeout: 500)

      refute_receive {:stalled_lookup, _}, 30

      # Interface 5 still hits the preserved wildcard stall.
      task = Task.async(fn -> Zeroconf.resolve_service(ctx.zc, inst_if5, timeout: 2_000) end)
      assert_receive {:stalled_lookup, stall_token}, 1_000

      :ok =
        FakeFixture.release_stalled_lookup(
          ctx,
          stall_token,
          {:ok, %{host: "wildcard.local", port: 8005, txt: [], interface_index: 5}}
        )

      assert {:ok, %Zeroconf.Service{host: "wildcard.local", port: 8005}} =
               Task.await(task, 2_000)

      Helpers.assert_clean_state(FakeFixture, ctx)
    end

    @tag :capture_log
    test "early-cancelled dual-stack lookup retires sibling entries and never leaks across restart" do
      {:ok, ctx} = FakeFixture.start_server(supervised: true)
      on_exit(fn -> FakeFixture.stop_server(ctx) end)

      v4 = {192, 0, 2, 60}
      v6 = {0xFD00, 0, 0, 0, 0, 0, 0, 60}

      :ok =
        FakeFixture.script_resolve_host(ctx, "dual-cancel.local", [
          {:address_added, v4, 2},
          {:address_added, v6, 2}
        ])

      assert [^v4] =
               ctx.zc
               |> Zeroconf.resolve_host("dual-cancel.local", family: :any, timeout: 500)
               |> Enum.take(1)

      Helpers.wait_until(fn ->
        Agent.get(ctx.scripts, fn map ->
          not Enum.any?(Map.keys(map), &match?({:host_watch_sibling, _, _, _, _}, &1))
        end)
      end)

      :ok = FakeFixture.disconnect(ctx, :connection_lost)

      Helpers.wait_until(fn ->
        case Supervisor.which_children(ctx.supervisor) do
          [{_, pid, :worker, _}] when is_pid(pid) and pid != ctx.zc -> Process.alive?(pid)
          _other -> false
        end
      end)

      [{_, new_zc, :worker, _}] = Supervisor.which_children(ctx.supervisor)

      assert [] =
               new_zc
               |> Zeroconf.resolve_host("dual-cancel.local", family: :any, timeout: 60)
               |> Enum.to_list()

      Helpers.assert_clean_state(FakeFixture, %{ctx | zc: new_zc})
    end
  end
end
