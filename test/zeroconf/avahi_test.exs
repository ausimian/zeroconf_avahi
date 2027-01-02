defmodule Zeroconf.AvahiTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.Test.{FakeDBus, LayerDependencies}
  alias Zeroconf.{Error, Instance, Record, Service}

  @external_resource Boundary.Mix.manifest_path("boundary_references")
  @external_resource Boundary.Mix.manifest_path("boundary_modules")
  @external_resource Path.join(Mix.Project.manifest_path(), "compile.elixir")

  defp start_zeroconf(opts \\ []) do
    bus_opts = Keyword.get(opts, :bus_opts, [])
    {:ok, bus} = FakeDBus.start_link(bus_opts)

    backend_opts =
      opts
      |> Keyword.get(:backend_opts, [])
      |> Keyword.put(:dbus, FakeDBus)
      |> Keyword.put(:dbus_opts, bus: bus)

    {:ok, zc} = Zeroconf.start_link(backend: Zeroconf.Avahi, backend_opts: backend_opts)
    {bus, zc}
  end

  test "loads root module, omits optional reconfirm_record/2, and satisfies layer boundaries" do
    assert Code.ensure_loaded?(Zeroconf.Avahi)
    refute function_exported?(Zeroconf.Avahi, :reconfirm_record, 2)
    assert :ok == LayerDependencies.check_architecture()
  end

  describe "end-to-end Zeroconf API with Zeroconf.Avahi backend" do
    test "register_service, update_service_txt, auto_rename, collision, and cancel" do
      {bus, zc} = start_zeroconf()

      assert {:ok, ref, %Service{name: "Web", type: "_http._tcp", port: 4000, txt: [{"v", "1"}]}} =
               Zeroconf.register_service(zc,
                 name: "Web",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 subtypes: ["_admin"]
               )

      assert :ok = Zeroconf.update_service_txt(zc, ref, [{"v", "2"}, "tls"])

      # Synchronous collision with auto_rename: false returns {:error, :collision}
      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "collision"}}}}
      ])

      assert {:error, :collision} =
               Zeroconf.register_service(zc,
                 name: "Web",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      # Synchronous collision with auto_rename: true returns renamed service
      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "collision"}}}}
      ])

      assert {:ok, ref2, %Service{name: "Web #2"}} =
               Zeroconf.register_service(zc,
                 name: "Web",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      assert :ok = Zeroconf.cancel(zc, ref)
      assert :ok = Zeroconf.cancel(zc, ref2)
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert FakeDBus.active_objects(bus) == %{}
    end

    test "register_alias publishes A/AAAA via AddRecord honoring shared, ttl, collision, update_record, and cancel" do
      {bus, zc} = start_zeroconf()

      ipv4_bytes = [192, 168, 1, 50]
      ipv4_updated = <<192, 168, 1, 51>>
      ipv6_bytes = [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
      ipv6_updated = <<0x20, 0x01, 0x0D, 0xB8, 0::80, 0x00, 0x02>>

      # Default unique IPv4 alias (shared: false, default ttl: 120)
      assert {:ok, r4} =
               Zeroconf.register_alias(zc, "alias4.local", {192, 168, 1, 50}, interface_index: 4)

      # Shared IPv6 alias with explicit ttl: 300
      assert {:ok, r6} =
               Zeroconf.register_alias(zc, "alias6.local", {0xFE80, 0, 0, 0, 0, 0, 0, 1},
                 interface_index: 4,
                 shared: true,
                 ttl: 300
               )

      # In-place update_record/4 on both unique IPv4 and shared IPv6 alias handles
      assert :ok = Zeroconf.update_record(zc, r4, ipv4_updated, ttl: 60)
      assert :ok = Zeroconf.update_record(zc, r6, ipv6_updated, ttl: 90)

      # Synchronous collision on unique alias returns {:error, :collision} and frees EntryGroup
      FakeDBus.set_script(bus, "AddRecord", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "local collision"}}}}
      ])

      assert {:error, :collision} =
               Zeroconf.register_alias(zc, "alias4.local", {192, 168, 1, 52}, interface_index: 4)

      # Invalid IP and TTL rejected before any D-Bus call
      trace_before_invalid = FakeDBus.trace(bus)

      assert {:error, %Error{reason: :invalid_rdata}} =
               Zeroconf.register_alias(zc, "bad-ip.local", :not_an_ip)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0}}} =
               Zeroconf.register_alias(zc, "bad-ttl.local", {192, 168, 1, 50}, ttl: 0)

      assert FakeDBus.trace(bus) == trace_before_invalid

      trace = FakeDBus.trace(bus)

      # Must never invoke AddAddress or AVAHI_PUBLISH_UPDATE on AddRecord
      refute Enum.any?(trace, &match?({:call, %{member: "AddAddress"}}, &1))

      refute Enum.any?(trace, fn
               {:call, %{member: "AddRecord", args: [_, _, flags | _]}} ->
                 band(flags, Flags.publish_update()) == Flags.publish_update()

               _ ->
                 false
             end)

      unique_flag = Flags.publish_unique()
      shared_flag = Flags.publish_allow_multiple()

      assert Enum.any?(trace, fn
               {:call,
                %{
                  member: "AddRecord",
                  args: [4, -1, ^unique_flag, "alias4.local", 1, 1, 120, ^ipv4_bytes]
                }} ->
                 true

               _ ->
                 false
             end)

      assert Enum.any?(trace, fn
               {:call,
                %{
                  member: "AddRecord",
                  args: [4, -1, ^shared_flag, "alias6.local", 1, 28, 300, ^ipv6_bytes]
                }} ->
                 true

               _ ->
                 false
             end)

      assert Enum.any?(trace, fn
               {:call,
                %{
                  member: "AddRecord",
                  args: [
                    4,
                    -1,
                    ^unique_flag,
                    "alias4.local",
                    1,
                    1,
                    60,
                    [192, 168, 1, 51]
                  ]
                }} ->
                 true

               _ ->
                 false
             end)

      assert Enum.any?(trace, fn
               {:call,
                %{
                  member: "AddRecord",
                  args: [
                    4,
                    -1,
                    ^shared_flag,
                    "alias6.local",
                    1,
                    28,
                    90,
                    [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]
                  ]
                }} ->
                 true

               _ ->
                 false
             end)

      # Conflicting update_record/4 on a unique alias rolls back and returns %Error{reason: :collision}
      FakeDBus.set_script(bus, "AddRecord", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "Local name collision"}}}}
      ])

      assert {:error, %Error{reason: :collision}} =
               Zeroconf.update_record(zc, r4, <<192, 168, 1, 99>>, ttl: 30)

      # Rollback restored the previous record and kept the handle alive and cancellable
      assert Enum.any?(FakeDBus.trace(bus) |> Enum.take(-4), fn
               {:call,
                %{
                  member: "AddRecord",
                  args: [4, -1, ^unique_flag, "alias4.local", 1, 1, 60, [192, 168, 1, 51]]
                }} ->
                 true

               _ ->
                 false
             end)

      assert :ok = Zeroconf.cancel(zc, r4)
      assert :ok = Zeroconf.cancel(zc, r6)
      assert FakeDBus.active_objects(bus) == %{}
    end

    test "update_record racing with deadline expiry or cancel_pending rolls back to original alias IP" do
      # 1. Delayed Zeroconf.Server processing {:avahi_pending_reply, token, :ok} after deadline
      #    reports :timeout AND triggers async rollback to the original IP on a fresh EntryGroup.
      {bus1, zc1} = start_zeroconf(backend_opts: [call_timeout: 50])
      avahi_server1 = :sys.get_state(zc1).backend_state.server
      parent = self()

      assert {:ok, ref1} = Zeroconf.register_alias(zc1, "race1.local", {192, 0, 2, 50}, ttl: 120)
      [orig_path1] = Map.keys(FakeDBus.active_objects(bus1))

      FakeDBus.set_script(bus1, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:commit_entered, self()})

           receive do
             :proceed_commit -> :ok
           end

           # Establish the new address right before deadline while Zeroconf.Server is suspended
           signal = %{
             path: path,
             interface: Messages.entry_group_interface(),
             member: "StateChanged",
             body: [Flags.entry_group_established(), ""]
           }

           Enum.each(st.matches, fn {ref, %{conn_id: cid, owner: owner, rule: rule}} ->
             if Map.get(rule, :path) == path and
                  Map.get(rule, :interface) == Messages.entry_group_interface() do
               send(owner, {:fake_dbus_signal, cid, ref, signal})
             end
           end)

           {{:ok, []}, st}
         end}
      ])

      upd_task =
        Task.async(fn ->
          Zeroconf.update_record(zc1, ref1, <<192, 0, 2, 51>>, ttl: 60)
        end)

      assert_receive {:commit_entered, bus_pid}

      # Suspend zc1 BEFORE Commit establishes so avahi_server1 establishes the new IP
      # before deadline and delivers {:avahi_pending_reply, token, :ok} into zc1's mailbox.
      :sys.suspend(zc1)

      try do
        send(bus_pid, :proceed_commit)

        # Wait for avahi_server1 to finish establishing <<192, 0, 2, 51>>
        wait_until(fn ->
          case Map.values(:sys.get_state(avahi_server1).handles) do
            [%{record_update: nil, last_update: {_tok, _old}, machine: m}] ->
              elem(m.registration, 1).rdata == <<192, 0, 2, 51>>

            _ ->
              false
          end
        end)

        # Let the 50ms deadline expire while zc1 is still suspended
        Process.sleep(80)
      after
        :sys.resume(zc1)
      end

      assert {:error, %Error{reason: :timeout}} = Task.await(upd_task, 2_000)

      # Rollback MUST restore the original <<192, 0, 2, 50>>, ttl: 120 on a fresh EntryGroup
      wait_until(fn ->
        case Map.values(:sys.get_state(avahi_server1).handles) do
          [%{path: path, record_update: nil, machine: m}] when path != orig_path1 ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 50>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      assert :ok = Zeroconf.cancel(zc1, ref1)
      assert_clean_server_state(bus1, zc1, avahi_server1)

      # 2. cancel_pending racing immediately after Avahi.Server already established the update
      #    rolls back via last_update token and is idempotent on repeat calls.
      {bus2, zc2} = start_zeroconf()
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      assert {:ok, ref2} = Zeroconf.register_alias(zc2, "race2.local", {192, 0, 2, 60}, ttl: 120)
      [orig_path2] = Map.keys(FakeDBus.active_objects(bus2))

      assert :ok = Zeroconf.update_record(zc2, ref2, <<192, 0, 2, 61>>, ttl: 90)

      [%{last_update: {last_tok, _old_spec}}] = Map.values(:sys.get_state(avahi_server2).handles)
      assert is_reference(last_tok)

      # Simulate late cancel_pending(last_tok) arriving after establishment
      assert :ok = Zeroconf.Avahi.Server.cancel_pending(avahi_server2, last_tok)

      wait_until(fn ->
        case Map.values(:sys.get_state(avahi_server2).handles) do
          [%{path: path, record_update: nil, last_update: nil, machine: m}]
          when path != orig_path2 ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 60>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      # Repeated cancel_pending(last_tok) is an idempotent no-op
      [%{path: rolled_back_path}] = Map.values(:sys.get_state(avahi_server2).handles)
      assert :ok = Zeroconf.Avahi.Server.cancel_pending(avahi_server2, last_tok)
      assert [%{path: ^rolled_back_path}] = Map.values(:sys.get_state(avahi_server2).handles)

      assert :ok = Zeroconf.cancel(zc2, ref2)
      assert_clean_server_state(bus2, zc2, avahi_server2)
    end

    test "overlapping update_record calls serialize per handle so timed-out A + colliding B restore original record" do
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 5_000])
      avahi_server = :sys.get_state(zc).backend_state.server
      parent = self()

      assert {:ok, ref} = Zeroconf.register_alias(zc, "overlap.local", {192, 0, 2, 1}, ttl: 120)

      # Block Commit for Update A, and make AddRecord collide specifically on Update B (192.0.2.3).
      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:commit_a_entered, self()})

           receive do
             :proceed_commit_a -> :ok
           end

           signal = %{
             path: path,
             interface: Messages.entry_group_interface(),
             member: "StateChanged",
             body: [Flags.entry_group_established(), ""]
           }

           Enum.each(st.matches, fn {mref, %{conn_id: cid, owner: owner, rule: rule}} ->
             if Map.get(rule, :path) == path and
                  Map.get(rule, :interface) == Messages.entry_group_interface() do
               send(owner, {:fake_dbus_signal, cid, mref, signal})
             end
           end)

           {{:ok, []}, st}
         end}
      ])

      FakeDBus.set_script(
        bus,
        "AddRecord",
        {:callback,
         fn %{args: [_, _, _, _, _, _, _, rdata]} = _call, st ->
           if rdata == [192, 0, 2, 3] do
             {{:error, {:dbus_error, {Messages.collision_error(), "Update B collision"}}}, st}
           else
             {{:ok, []}, st}
           end
         end}
      )

      # Start Update A with a tight 50ms timeout so it expires while zc is suspended.
      task_a =
        Task.async(fn ->
          Zeroconf.Server.update_record(zc, ref, <<192, 0, 2, 2>>, [ttl: 61], 50)
        end)

      assert_receive {:commit_a_entered, bus_pid_a}

      # Start overlapping Update B while Update A is still pending -> must queue in Zeroconf.Avahi.
      task_b =
        Task.async(fn ->
          Zeroconf.Server.update_record(zc, ref, <<192, 0, 2, 3>>, [ttl: 62], 2_000)
        end)

      wait_until(fn ->
        :sys.get_state(zc).backend_state.update_queues != %{}
      end)

      # Suspend zc, let Avahi.Server establish Update A (192.0.2.2 TTL 61) and queue :ok in zc's
      # mailbox, let A's 50ms deadline expire, then resume zc.
      :sys.suspend(zc)

      try do
        send(bus_pid_a, :proceed_commit_a)

        wait_until(fn ->
          case Map.values(:sys.get_state(avahi_server).handles) do
            [%{record_update: nil, last_update: {_tok, _old}, machine: m}] ->
              elem(m.registration, 1).rdata == <<192, 0, 2, 2>>

            _ ->
              false
          end
        end)

        Process.sleep(80)
      after
        :sys.resume(zc)
      end

      assert {:error, %Error{reason: :timeout}} = Task.await(task_a, 2_000)
      assert {:error, %Error{reason: :collision}} = Task.await(task_b, 2_000)

      # Final published record MUST be the original 192.0.2.1 TTL 120 (NOT unaccepted 192.0.2.2!).
      wait_until(fn ->
        case Map.values(:sys.get_state(avahi_server).handles) do
          [%{record_update: nil, machine: m}] ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 1>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "core complete_pending/5 rejecting an adapter-accepted :ok triggers cancel_pending rollback" do
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 5_000])
      avahi_server = :sys.get_state(zc).backend_state.server
      parent = self()

      assert {:ok, ref} =
               Zeroconf.register_alias(zc, "core-reject.local", {192, 0, 2, 1}, ttl: 120)

      [orig_path] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:commit_entered, self()})

           receive do
             :proceed_commit -> :ok
           end

           signal = %{
             path: path,
             interface: Messages.entry_group_interface(),
             member: "StateChanged",
             body: [Flags.entry_group_established(), ""]
           }

           Enum.each(st.matches, fn {mref, %{conn_id: cid, owner: owner, rule: rule}} ->
             if Map.get(rule, :path) == path and
                  Map.get(rule, :interface) == Messages.entry_group_interface() do
               send(owner, {:fake_dbus_signal, cid, mref, signal})
             end
           end)

           {{:ok, []}, st}
         end}
      ])

      caller =
        spawn(fn ->
          Zeroconf.update_record(zc, ref, <<192, 0, 2, 2>>, ttl: 61)
        end)

      caller_mon = Process.monitor(caller)
      assert_receive {:commit_entered, bus_pid}

      # Suspend zc BEFORE Commit establishes, let Avahi.Server establish 192.0.2.2 and enqueue
      # {:avahi_pending_reply, token, :ok} into zc's mailbox BEFORE caller dies so the :ok reply
      # is processed ahead of :DOWN. Zeroconf.Avahi sees a non-expired deadline and emits
      # {:pending_reply, token, :ok}; core complete_pending/5 sees not alive_local?(caller) and
      # synchronously invokes Zeroconf.Avahi.cancel_pending/2, which must roll back via
      # recent_update_tokens!
      :sys.suspend(zc)

      try do
        send(bus_pid, :proceed_commit)

        wait_until(fn ->
          case Map.values(:sys.get_state(avahi_server).handles) do
            [%{record_update: nil, last_update: {_tok, _old}, machine: m}] ->
              elem(m.registration, 1).rdata == <<192, 0, 2, 2>>

            _ ->
              false
          end
        end)

        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}
      after
        :sys.resume(zc)
      end

      wait_until(fn ->
        case Map.values(:sys.get_state(avahi_server).handles) do
          [%{path: path, record_update: nil, machine: m}] when path != orig_path ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 1>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "register_alias async EntryGroup StateChanged collision returns {:error, :collision} and frees group" do
      {bus, zc} = start_zeroconf(bus_opts: [auto_establish?: false])

      task =
        Task.async(fn ->
          Zeroconf.register_alias(zc, "conflict.local", {192, 0, 2, 10})
        end)

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.entry_group_interface()
        end)
      end)

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "network conflict"]
      )

      assert {:error, :collision} = Task.await(task, 2_000)
      assert FakeDBus.active_objects(bus) == %{}
    end

    test "register_record and update_record encode shared/unique flags and reject ttl == 0" do
      {bus, zc} = start_zeroconf()

      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: 120}
      assert {:ok, ref} = Zeroconf.register_record(zc, rec, shared: true)
      assert :ok = Zeroconf.update_record(zc, ref, <<3, "k=2">>, ttl: 60)

      bad_rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: 0}
      assert {:error, %Error{reason: :invalid_option}} = Zeroconf.register_record(zc, bad_rec)

      assert {:error, %Error{reason: :invalid_option}} =
               Zeroconf.update_record(zc, ref, <<3, "k=3">>, ttl: 0)

      trace = FakeDBus.trace(bus)

      assert Enum.any?(trace, fn
               {:call, %{member: "AddRecord", args: [-1, -1, flags, "host.local", 1, 16, 120, _]}} ->
                 band(flags, Flags.publish_allow_multiple()) == Flags.publish_allow_multiple()

               _ ->
                 false
             end)

      assert :ok = Zeroconf.cancel(zc, ref)
    end

    test "browse_services, browse_service_types, browse_domains, and watch_record deliver typed events" do
      {bus, zc} = start_zeroconf()

      assert {:ok, s_ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      assert {:ok, t_ref} = Zeroconf.browse_service_types(zc, into: self())
      assert {:ok, d_ref} = Zeroconf.browse_domains(zc, type: :browse, into: self())
      assert {:ok, r_ref} = Zeroconf.watch_record(zc, "host.local", :txt, into: self())

      objs = FakeDBus.active_objects(bus)
      s_path = path_for(objs, Messages.service_browser_interface())
      t_path = path_for(objs, Messages.service_type_browser_interface())
      d_path = path_for(objs, Messages.domain_browser_interface())
      r_path = path_for(objs, Messages.record_browser_interface())

      FakeDBus.emit_signal(
        bus,
        s_path,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "Printer", "_http._tcp", "local", 4]
      )

      FakeDBus.emit_signal(bus, s_path, Messages.service_browser_interface(), "AllForNow", [])

      assert_receive {^s_ref,
                      {:service_added,
                       %Instance{
                         name: "Printer",
                         type: "_http._tcp",
                         domain: "local",
                         interface_index: 2
                       }}}

      refute_receive {^s_ref, :all_for_now}, 30
      refute_receive {^s_ref, :done}, 10

      FakeDBus.emit_signal(
        bus,
        t_path,
        Messages.service_type_browser_interface(),
        "ItemNew",
        [-1, 0, "_ssh._tcp", "local", 4]
      )

      FakeDBus.emit_signal(
        bus,
        t_path,
        Messages.service_type_browser_interface(),
        "AllForNow",
        []
      )

      assert_receive {^t_ref, {:service_type_added, "_ssh._tcp", "local", 0}}
      refute_receive {^t_ref, :all_for_now}, 20

      FakeDBus.emit_signal(
        bus,
        d_path,
        Messages.domain_browser_interface(),
        "ItemNew",
        [3, 0, "example.local", 4]
      )

      FakeDBus.emit_signal(bus, d_path, Messages.domain_browser_interface(), "AllForNow", [])

      assert_receive {^d_ref, {:domain_added, "example.local", 3}}
      refute_receive {^d_ref, :all_for_now}, 20

      FakeDBus.emit_signal(
        bus,
        r_path,
        Messages.record_browser_interface(),
        "ItemNew",
        [2, 0, "host.local", 1, 16, [3, ?a, ?=, ?1], 4]
      )

      FakeDBus.emit_signal(bus, r_path, Messages.record_browser_interface(), "AllForNow", [])

      assert_receive {^r_ref,
                      {:record_added,
                       %Record{
                         name: "host.local",
                         type: :txt,
                         class: :in,
                         rdata: <<3, "a=1">>,
                         ttl: nil,
                         interface_index: 2
                       }}}

      refute_receive {^r_ref, :all_for_now}, 20

      Enum.each([s_ref, t_ref, d_ref, r_ref], &assert(:ok == Zeroconf.cancel(zc, &1)))
      assert FakeDBus.active_objects(bus) == %{}
    end

    test "resolve_service streams IP tuples lazily and cancels RecordBrowsers on Enum.take(1)" do
      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_resolver_interface()} => [
                {:signals,
                 [
                   {"Found",
                    [
                      2,
                      0,
                      "Web",
                      "_http._tcp",
                      "local",
                      "web.local",
                      0,
                      "",
                      8080,
                      # Avahi emits ServiceResolver.Found TXT entries in reverse wire order.
                      [~c"tls", ~c"version=1"],
                      4
                    ]}
                 ]}
              ],
              {:on_start, Messages.record_browser_interface()} => [
                {:signals,
                 [
                   {"ItemNew", [2, 0, "web.local", 1, 1, [192, 168, 1, 50], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals,
                 [
                   {"ItemNew",
                    [
                      2,
                      1,
                      "web.local",
                      1,
                      28,
                      [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
                      4
                    ]},
                   {"AllForNow", []}
                 ]}
              ]
            }
          ]
        )

      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 2}

      assert {:ok, %Service{host: "web.local", port: 8080, txt: [{"version", "1"}, "tls"]} = svc} =
               Zeroconf.resolve_service(zc, inst, timeout: 100)

      # Stream is lazy: RecordBrowsers not started yet
      assert FakeDBus.active_objects(bus) == %{}

      # Enum.take(1) returns the first IP tuple and cancels both RecordBrowsers asynchronously
      assert [{192, 168, 1, 50}] = Enum.take(svc.addresses, 1)
      avahi_server = :sys.get_state(zc).backend_state.server
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "resolve_service restores TXT entry order from reversed Avahi Found payloads" do
      cases = [
        {[], []},
        {["first", "second", "third"], [~c"third", ~c"second", ~c"first"]},
        {["flag", {"empty", ""}, {"bin", <<0, 1, 255>>}, {"alpha", "1"}],
         [~c"alpha=1", [?b, ?i, ?n, ?=, 0, 1, 255], ~c"empty=", ~c"flag"]}
      ]

      inst = %Instance{name: "Ordered", type: "_http._tcp", domain: "local", interface_index: 2}

      for {expected_txt, avahi_found_txt} <- cases do
        {bus, zc} =
          start_zeroconf(
            bus_opts: [
              scripts: %{
                {:on_start, Messages.service_resolver_interface()} => [
                  {:signals,
                   [
                     {"Found",
                      [
                        2,
                        0,
                        "Ordered",
                        "_http._tcp",
                        "local",
                        "ordered.local",
                        0,
                        "",
                        8080,
                        avahi_found_txt,
                        4
                      ]}
                   ]}
                ]
              }
            ]
          )

        assert {:ok, %Service{txt: ^expected_txt}} =
                 Zeroconf.resolve_service(zc, inst, timeout: 100)

        assert FakeDBus.active_objects(bus) == %{}
        GenServer.stop(zc)
        GenServer.stop(bus)
      end
    end

    test "resolve_host collects IPv4/IPv6 tuples and returns [] on timeout" do
      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.record_browser_interface()} => [
                {:signals,
                 [
                   {"ItemNew", [2, 0, "web.local", 1, 1, [192, 168, 1, 50], 4]},
                   {"ItemNew", [2, 0, "web.local", 1, 1, [192, 168, 1, 50], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals,
                 [
                   {"ItemNew",
                    [
                      2,
                      1,
                      "web.local",
                      1,
                      28,
                      [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
                      4
                    ]},
                   {"AllForNow", []}
                 ]}
              ]
            }
          ]
        )

      avahi_server = :sys.get_state(zc).backend_state.server

      ips = Zeroconf.resolve_host(zc, "web.local", timeout: 30) |> Enum.to_list()
      assert ips == [{192, 168, 1, 50}, {0xFE80, 0, 0, 0, 0, 0, 0, 1}]
      assert_clean_server_state(bus, zc, avahi_server)

      # Timeout with no results yields empty list
      assert [] = Zeroconf.resolve_host(zc, "missing.local", timeout: 20) |> Enum.to_list()
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "resolve_address applies multicast flag policy with AVAHI_PROTO_UNSPEC and reconfirm_record returns :unsupported" do
      {bus, zc} = start_zeroconf()
      mc_flag = Flags.lookup_flags(use_multicast: true)

      cases = [
        # Ordinary LAN and global addresses force AVAHI_LOOKUP_USE_MULTICAST (2)
        {{192, 168, 1, 50}, "192.168.1.50", mc_flag},
        {{10, 0, 0, 2}, "10.0.0.2", mc_flag},
        {{172, 23, 0, 2}, "172.23.0.2", mc_flag},
        {{0xFD00, 0x0A10, 0, 0, 0, 0, 0, 2}, "fd00:a10::2", mc_flag},
        {{0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1}, "2001:db8::1", mc_flag},
        {{0xFE7F, 0, 0, 0, 0, 0, 0, 1}, "fe7f::1", mc_flag},
        {{0xFEC0, 0, 0, 0, 0, 0, 0, 1}, "fec0::1", mc_flag},
        # Loopback and link-local exceptions pass flags = 0
        {{127, 0, 0, 1}, "127.0.0.1", 0},
        {{127, 5, 6, 7}, "127.5.6.7", 0},
        {{0, 0, 0, 0, 0, 0, 0, 1}, "::1", 0},
        {{169, 254, 1, 2}, "169.254.1.2", 0},
        {{169, 254, 255, 254}, "169.254.255.254", 0},
        {{0xFE80, 0, 0, 0, 0, 0, 0, 1}, "fe80::1", 0},
        {{0xFEBF, 0xFFFF, 0, 0, 0, 0, 0, 1}, "febf:ffff::1", 0}
      ]

      for {ip, _addr, _flags} <- cases do
        assert {:ok, "resolved.local"} = Zeroconf.resolve_address(zc, ip)
      end

      trace = FakeDBus.trace(bus)

      for {_ip, addr, expected_flags} <- cases do
        assert Enum.any?(trace, fn
                 {:call, %{member: "ResolveAddress", args: [-1, -1, ^addr, ^expected_flags]}} ->
                   true

                 _ ->
                   false
               end),
               "expected ResolveAddress for #{addr} with flags #{expected_flags}"
      end

      rec = %Record{name: "host.local", type: :a, rdata: <<192, 168, 1, 50>>}
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(zc, rec)
    end

    test "resolve_address prefers mDNS PTR over distinct unicast PTR for LAN addresses" do
      mc_flag = Flags.lookup_flags(use_multicast: true)

      callback = fn %{args: [interface, protocol, address, flags]}, state ->
        {name, result_flags} =
          if flags == mc_flag do
            {"zcreview.local", Flags.lookup_result_multicast()}
          else
            {"unicast.example.internal", Flags.lookup_result_wide_area()}
          end

        {{:ok, [interface, protocol, protocol, address, name, result_flags]}, state}
      end

      {_bus, zc} =
        start_zeroconf(bus_opts: [scripts: %{"ResolveAddress" => {:callback, callback}}])

      # Ordinary LAN IPv4/IPv6 request flags = 2 and receive the mDNS PTR.
      assert {:ok, "zcreview.local"} = Zeroconf.resolve_address(zc, {172, 23, 0, 2})

      assert {:ok, "zcreview.local"} =
               Zeroconf.resolve_address(zc, {0xFD00, 0x0A10, 0, 0, 0, 0, 0, 2})

      # Loopback and link-local keep flags = 0.
      assert {:ok, "unicast.example.internal"} = Zeroconf.resolve_address(zc, {127, 0, 0, 1})

      assert {:ok, "unicast.example.internal"} =
               Zeroconf.resolve_address(zc, {0, 0, 0, 0, 0, 0, 0, 1})

      assert {:ok, "unicast.example.internal"} = Zeroconf.resolve_address(zc, {169, 254, 1, 2})

      assert {:ok, "unicast.example.internal"} =
               Zeroconf.resolve_address(zc, {0xFE80, 0, 0, 0, 0, 0, 0, 1})
    end

    test "watch_record preserves numeric RR types outside Zeroconf.Record.rr_type() atoms (e.g. HINFO=13)" do
      {bus, zc} = start_zeroconf()

      assert {:ok, ref} = Zeroconf.watch_record(zc, "host.local", 13, into: self())
      r_path = path_for(FakeDBus.active_objects(bus), Messages.record_browser_interface())

      FakeDBus.emit_signal(
        bus,
        r_path,
        Messages.record_browser_interface(),
        "ItemNew",
        [2, 0, "host.local", 1, 13, [3, ?C, ?P, ?U, 2, ?O, ?S], 4]
      )

      assert_receive {^ref,
                      {:record_added,
                       %Record{
                         name: "host.local",
                         type: 13,
                         class: :in,
                         ttl: nil,
                         interface_index: 2
                       } = rec}}

      # Returned struct passes Zeroconf.Server's own Record validation (e.g. reconfirm_record / register_record)
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(zc, rec)
      assert :ok = Zeroconf.cancel(zc, ref)
    end

    test "post-establishment EntryGroup failure and collision deliver error events to owner" do
      {bus, zc} = start_zeroconf()

      assert {:ok, s_ref, %Service{}} =
               Zeroconf.register_service(zc, name: "Web", type: "_http._tcp", port: 4000)

      assert {:ok, a_ref} = Zeroconf.register_alias(zc, "alias.local", {192, 168, 1, 50})

      [s_path, a_path] = FakeDBus.active_objects(bus) |> Map.keys() |> Enum.sort()

      FakeDBus.emit_signal(
        bus,
        s_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_failure(), "daemon error"]
      )

      assert_receive {^s_ref, {:error, %Error{reason: :daemon_error}}}

      FakeDBus.emit_signal(
        bus,
        a_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^a_ref, {:error, %Error{reason: :collision}}}
      assert FakeDBus.active_objects(bus) == %{}
    end

    test "stalled commit times out cleanly through Zeroconf.register_service without leaking EntryGroup" do
      {bus, zc} =
        start_zeroconf(bus_opts: [auto_establish?: false], backend_opts: [call_timeout: 30])

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.register_service(zc, name: "Stalled", type: "_http._tcp", port: 4000)

      assert FakeDBus.active_objects(bus) == %{}
    end

    test "invalid backend_opts return structured %Zeroconf.Error{reason: :invalid_option}" do
      Process.flag(:trap_exit, true)
      {:ok, bus} = FakeDBus.start_link()

      for bad_opts <- [
            [dbus: nil],
            [dbus: FakeDBus, dbus_opts: :bad],
            [dbus: FakeDBus, dbus_opts: [bus: bus], call_timeout: -1],
            [dbus: FakeDBus, dbus_opts: [bus: bus], max_retries: -1],
            [dbus: FakeDBus, dbus_opts: [bus: bus], watch_daemon: :bad]
          ] do
        assert {:error, %Error{reason: :invalid_option}} =
                 Zeroconf.start_link(backend: Zeroconf.Avahi, backend_opts: bad_opts)
      end
    end

    test "owner process crash automatically cancels and frees Avahi objects" do
      {bus, zc} = start_zeroconf()

      parent = self()

      owner =
        spawn(fn ->
          {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
          send(parent, {:started, ref})

          receive do
            :die -> :ok
          end
        end)

      assert_receive {:started, _ref}
      assert map_size(FakeDBus.active_objects(bus)) == 1

      send(owner, :die)

      # Wait for :DOWN cleanup to propagate
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end)
    end

    @tag :capture_log
    test "fatal D-Bus disconnect flushes error events to owners and stops Zeroconf cleanly under supervision" do
      {:ok, bus} = FakeDBus.start_link()

      sup_children = [
        {Zeroconf,
         name: nil, backend: Zeroconf.Avahi, backend_opts: [dbus: FakeDBus, dbus_opts: [bus: bus]]}
      ]

      {:ok, sup} = Supervisor.start_link(sup_children, strategy: :one_for_one)
      [{_, zc1, :worker, _}] = Supervisor.which_children(sup)
      mon = Process.monitor(zc1)

      {:ok, ref} = Zeroconf.browse_services(zc1, "_http._tcp", into: self())

      # Trigger fatal D-Bus disconnect
      FakeDBus.disconnect(bus, :connection_lost)

      # Active owner receives {:error, %Error{reason: :disconnected}} flushed before stop
      assert_receive {^ref, {:error, %Error{reason: :disconnected}}}
      assert_receive {:DOWN, ^mon, :process, ^zc1, {:disconnected, :connection_lost}}

      # Supervisor cleanly restarts Zeroconf with a brand-new live Avahi connection
      wait_until(fn ->
        case Supervisor.which_children(sup) do
          [{_, pid, :worker, _}] when is_pid(pid) and pid != zc1 -> true
          _ -> false
        end
      end)

      [{_, zc2, :worker, _}] = Supervisor.which_children(sup)
      assert {:ok, ref2} = Zeroconf.browse_services(zc2, "_http._tcp", into: self())
      assert :ok = Zeroconf.cancel(zc2, ref2)
      Supervisor.stop(sup)
    end
  end

  describe "late service rename notifications (C13)" do
    test "initial collision with auto_rename: false returns :collision and leaks no EntryGroup" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "local collision"}}}}
      ])

      assert {:error, :collision} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "initial collision with auto_rename: true returns renamed service without spurious :service_renamed" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "local collision"}}}}
      ])

      assert {:ok, ref, %Service{name: "R #2", type: "_http._tcp", port: 4000}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      refute_receive {^ref, {:service_renamed, _}}, 50
      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "late collision with auto_rename: true emits :service_renamed, preserves TXT, keeps ref active across TXT updates and repeated renames, and cancels cleanly" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref,
              %Service{
                name: "R",
                type: "_http._tcp",
                domain: "local",
                host: "box.local",
                port: 4000,
                txt: [{"v", "1"}],
                subtypes: ["_admin"],
                interface_index: 2
              }} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 domain: "local",
                 host: "box.local",
                 port: 4000,
                 txt: [{"v", "1"}],
                 subtypes: ["_admin"],
                 interface_index: 2,
                 auto_rename: true
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      # Valid TXT update updates stored snapshot
      assert :ok = Zeroconf.update_service_txt(zc, ref, [{"v", "2"}, "tls"])

      # Failed TXT update must NOT contaminate TXT reported on a subsequent late rename
      FakeDBus.set_script(bus, "UpdateServiceTxt", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "update rejected"}}}}
      ])

      assert {:error, %Error{reason: :daemon_error}} =
               Zeroconf.update_service_txt(zc, ref, [{"v", "rejected"}])

      # First late post-establishment collision -> "R #2" with current valid TXT
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict 1"]
      )

      assert_receive {^ref,
                      {:service_renamed,
                       %Service{
                         name: "R #2",
                         type: "_http._tcp",
                         domain: "local",
                         host: "box.local",
                         port: 4000,
                         txt: [{"v", "2"}, "tls"],
                         subtypes: ["_admin"],
                         interface_index: 2
                       }}}

      # Original ref remains active: update_service_txt uses the NEW name "R #2"
      assert :ok = Zeroconf.update_service_txt(zc, ref, [{"v", "3"}])

      assert Enum.any?(FakeDBus.trace(bus), fn
               {:call,
                %{
                  member: "UpdateServiceTxt",
                  args: [2, -1, _, "R #2", "_http._tcp", "local", [~c"v=3"]]
                }} ->
                 true

               _ ->
                 false
             end)

      # Second late post-establishment collision -> "R #3" with updated TXT
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict 2"]
      )

      assert_receive {^ref,
                      {:service_renamed,
                       %Service{
                         name: "R #3",
                         type: "_http._tcp",
                         domain: "local",
                         host: "box.local",
                         port: 4000,
                         txt: [{"v", "3"}],
                         subtypes: ["_admin"],
                         interface_index: 2
                       }}}

      # Original ref cancels cleanly and frees the EntryGroup
      assert :ok = Zeroconf.cancel(zc, ref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "late collision with auto_rename: false emits :collision error, retires ref, and frees EntryGroup" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref, %Service{name: "R"}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref, {:error, %Error{reason: :collision}}}
      refute_receive {^ref, _}, 50

      assert {:error, :not_found} = Zeroconf.update_service_txt(zc, ref, [{"v", "2"}])
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "late collision with auto_rename: true retires handle and frees EntryGroup when GetAlternativeServiceName fails" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref, %Service{name: "R"}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      FakeDBus.set_script(bus, "GetAlternativeServiceName", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "alt name error"}}}}
      ])

      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref, {:error, %Error{reason: :daemon_error}}}
      assert {:error, :not_found} = Zeroconf.update_service_txt(zc, ref, [{"v", "2"}])
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "late collision with auto_rename: true retires handle when max_retries is exceeded or EntryGroup fails during re-establishment" do
      # 1. Max retries exceeded during late recovery
      {bus1, zc1} =
        start_zeroconf(bus_opts: [auto_establish?: false], backend_opts: [max_retries: 1])

      avahi_server1 = :sys.get_state(zc1).backend_state.server

      send_eg_state = fn bus_state, path, eg_state, err ->
        sig = %{
          path: path,
          interface: Messages.entry_group_interface(),
          member: "StateChanged",
          body: [eg_state, err]
        }

        Enum.each(bus_state.matches, fn {mref, %{conn_id: cid, owner: owner, rule: rule}} ->
          if Map.get(rule, :path) == path and
               Map.get(rule, :interface) == Messages.entry_group_interface() do
            send(owner, {:fake_dbus_signal, cid, mref, sig})
          end
        end)
      end

      FakeDBus.set_script(bus1, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_eg_state.(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_eg_state.(st, path, Flags.entry_group_collision(), "persistent conflict")
           {{:ok, []}, st}
         end}
      ])

      assert {:ok, ref1, %Service{name: "R"}} =
               Zeroconf.register_service(zc1,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      eg_path1 = path_for(FakeDBus.active_objects(bus1), Messages.entry_group_interface())

      FakeDBus.emit_signal(
        bus1,
        eg_path1,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref1, {:error, %Error{reason: :collision}}}
      assert {:error, :not_found} = Zeroconf.cancel(zc1, ref1)
      assert_clean_server_state(bus1, zc1, avahi_server1)

      # 2. EntryGroup :failure during late re-establishment
      {bus2, zc2} = start_zeroconf(bus_opts: [auto_establish?: false])
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      FakeDBus.set_script(bus2, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_eg_state.(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_eg_state.(st, path, Flags.entry_group_failure(), "re-establish failure")
           {{:ok, []}, st}
         end}
      ])

      assert {:ok, ref2, %Service{name: "R"}} =
               Zeroconf.register_service(zc2,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      eg_path2 = path_for(FakeDBus.active_objects(bus2), Messages.entry_group_interface())

      FakeDBus.emit_signal(
        bus2,
        eg_path2,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref2,
                      {:error, %Error{reason: :daemon_error, detail: "re-establish failure"}}}

      assert {:error, :not_found} = Zeroconf.cancel(zc2, ref2)
      assert_clean_server_state(bus2, zc2, avahi_server2)
    end

    test "queued :service_renamed preserves newer TXT accepted by concurrent update_service_txt/3" do
      parent = self()
      {bus, zc} = start_zeroconf(bus_opts: [auto_establish?: false])
      avahi_server = :sys.get_state(zc).backend_state.server

      send_eg_state = fn bus_state, path, eg_state, err ->
        sig = %{
          path: path,
          interface: Messages.entry_group_interface(),
          member: "StateChanged",
          body: [eg_state, err]
        }

        Enum.each(bus_state.matches, fn {mref, %{conn_id: cid, owner: owner, rule: rule}} ->
          if Map.get(rule, :path) == path and
               Map.get(rule, :interface) == Messages.entry_group_interface() do
            send(owner, {:fake_dbus_signal, cid, mref, sig})
          end
        end)
      end

      # 1st Commit establishes initial registration ("R", v=1).
      # 2nd Commit (late rename recovery for "R #2", v=1) enqueues StateChanged(:established)
      # into avahi_server's mailbox and pauses so we can deterministically queue
      # update_service_txt("v=2") right behind it while zc is blocked in handle_call.
      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_eg_state.(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_eg_state.(st, path, Flags.entry_group_established(), "")
           send(parent, {:rename_commit_entered, self()})

           receive do
             :resume_commit -> {{:ok, []}, st}
           end
         end}
      ])

      assert {:ok, ref, %Service{name: "R", txt: [{"v", "1"}]}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 auto_rename: true
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      [{handle_id, {:service, _, 0}}] =
        Map.to_list(:sys.get_state(zc).backend_state.active_handles)

      # Trigger late collision -> enters 2nd Commit callback with StateChanged(:established)
      # already queued at the head of avahi_server's mailbox.
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:rename_commit_entered, bus_pid}

      # Start update_service_txt(v=2): zc enters handle_call and queues {:update_service_txt, ...}
      # behind StateChanged(:established) in avahi_server's mailbox.
      t_upd = Task.async(fn -> Zeroconf.update_service_txt(zc, ref, [{"v", "2"}]) end)

      wait_until(fn ->
        {:messages, msgs} = Process.info(avahi_server, :messages)

        Enum.any?(msgs, fn
          {:"$gen_call", _from,
           {:update_service_txt_versioned, ^handle_id, [{"v", "2"}], _deadline}} ->
            true

          _other ->
            false
        end)
      end)

      # Release Commit: avahi_server processes StateChanged(:established) first (queueing
      # {:avahi_event, handle_id, {:service_renamed, %{name: "R #2", txt: [{"v", "1"}]}}}
      # into zc while zc is still inside handle_call), then processes UpdateServiceTxt("R #2", v=2)
      # and replies :ok to zc before zc drains the queued :service_renamed event.
      send(bus_pid, :resume_commit)
      assert :ok = Task.await(t_upd, 1_000)

      assert_receive {^ref, {:service_renamed, %Service{name: "R #2", txt: [{"v", "2"}]}}}

      assert %{^handle_id => {:service, %Service{name: "R #2", txt: [{"v", "2"}]}, 1}} =
               :sys.get_state(zc).backend_state.active_handles

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "timed-out update_service_txt/3 does not contaminate recovery AddService or :service_renamed TXT" do
      parent = self()
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 40])
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref, %Service{name: "R", txt: [{"v", "1"}], subtypes: ["_admin"]}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 subtypes: ["_admin"],
                 auto_rename: true
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      [{handle_id, {:service, _, 0}}] =
        Map.to_list(:sys.get_state(zc).backend_state.active_handles)

      # Delay UpdateServiceTxt until after call_timeout expires, then return {:ok, []}.
      FakeDBus.set_script(bus, "UpdateServiceTxt", [
        {:callback,
         fn _call, st ->
           send(parent, {:update_txt_entered, self()})

           receive do
             :finish_update_txt -> {{:ok, []}, st}
           end
         end}
      ])

      t_upd = Task.async(fn -> Zeroconf.update_service_txt(zc, ref, [{"v", "timed_out"}]) end)
      assert_receive {:update_txt_entered, bus_pid}
      assert {:error, %Error{reason: :timeout}} = Task.await(t_upd, 1_000)

      # Release the late D-Bus reply after the deadline has expired.
      send(bus_pid, :finish_update_txt)

      # Synchronize both processes and verify neither committed the timed-out TXT.
      assert %{
               handles: %{
                 ^handle_id => %{machine: %{registration: {:service, %{txt: [{"v", "1"}]}}}}
               }
             } =
               :sys.get_state(avahi_server)

      assert %{^handle_id => {:service, %Service{name: "R", txt: [{"v", "1"}]}, 0}} =
               :sys.get_state(zc).backend_state.active_handles

      # Trigger a late collision and verify both recovery AddService and :service_renamed use v=1.
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref,
                      {:service_renamed,
                       %Service{name: "R #2", txt: [{"v", "1"}], subtypes: ["_admin"]}}}

      trace = FakeDBus.trace(bus)

      assert Enum.any?(trace, fn
               {:call,
                %{member: "AddService", args: [_, _, _, "R #2", "_http._tcp", _, _, _, [~c"v=1"]]}} ->
                 true

               _ ->
                 false
             end)

      refute Enum.any?(trace, fn
               {:call, %{member: "AddService", args: [_, _, _, _, _, _, _, _, [~c"v=timed_out"]]}} ->
                 true

               _ ->
                 false
             end)

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "update_service_txt/3 committed by Avahi.Server before deadline stays :ok and consistent even if zc resumes after deadline" do
      parent = self()
      call_timeout = 80
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: call_timeout])
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref, %Service{name: "R", txt: [{"v", "1"}], subtypes: ["_admin"]}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 subtypes: ["_admin"],
                 auto_rename: true
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      [{handle_id, {:service, _, 0}}] =
        Map.to_list(:sys.get_state(zc).backend_state.active_handles)

      FakeDBus.set_script(bus, "UpdateServiceTxt", [
        {:callback,
         fn _call, st ->
           send(parent, {:update_txt_entered, self()})

           receive do
             :finish_update_txt -> {{:ok, []}, st}
           end
         end}
      ])

      t_start = System.monotonic_time(:millisecond)
      t_upd = Task.async(fn -> Zeroconf.update_service_txt(zc, ref, [{"v", "2"}]) end)
      assert_receive {:update_txt_entered, bus_pid}

      # Suspend zc while it is blocked waiting for Server.update_service_txt's reply,
      # let Avahi.Server commit v=2 well before deadline, wait until after call_timeout
      # has elapsed, then resume zc to process the already-queued :ok reply.
      :erlang.suspend_process(zc)

      try do
        send(bus_pid, :finish_update_txt)

        assert %{
                 handles: %{
                   ^handle_id => %{machine: %{registration: {:service, %{txt: [{"v", "2"}]}}}}
                 }
               } = :sys.get_state(avahi_server)

        elapsed = System.monotonic_time(:millisecond) - t_start
        remaining_past_deadline = max(call_timeout + 10 - elapsed, 1)
        Process.sleep(remaining_past_deadline)
      after
        :erlang.resume_process(zc)
      end

      assert :ok = Task.await(t_upd, 1_000)

      assert %{^handle_id => {:service, %Service{name: "R", txt: [{"v", "2"}]}, 1}} =
               :sys.get_state(zc).backend_state.active_handles

      # Subsequent late collision recovery AddService and :service_renamed both report v=2.
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref,
                      {:service_renamed,
                       %Service{name: "R #2", txt: [{"v", "2"}], subtypes: ["_admin"]}}}

      assert Enum.any?(FakeDBus.trace(bus), fn
               {:call,
                %{member: "AddService", args: [_, _, _, "R #2", "_http._tcp", _, _, _, [~c"v=2"]]}} ->
                 true

               _ ->
                 false
             end)

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "late :service_renamed reconciles TXT when update_service_txt/3 timed out past grace after Avahi.Server committed" do
      parent = self()
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 40])
      real_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref, %Service{name: "R", txt: [{"v", "1"}], subtypes: ["_admin"]}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 subtypes: ["_admin"],
                 auto_rename: true
               )

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      [{handle_id, {:service, _, 0}}] =
        Map.to_list(:sys.get_state(zc).backend_state.active_handles)

      # Intercept only the update_service_txt_versioned call: forward it immediately to
      # real_server (which commits v=2 at txt_version=1 before deadline), then hold the
      # reply until Zeroconf.Avahi's GenServer.call exits :timeout past call_timeout + grace.
      proxy =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:update_service_txt_versioned, ^handle_id, [{"v", "2"}], dl}} ->
              reply =
                GenServer.call(
                  real_server,
                  {:update_service_txt_versioned, handle_id, [{"v", "2"}], dl},
                  1_000
                )

              send(parent, {:server_committed, reply})

              receive do
                :release_late_reply ->
                  GenServer.reply(from, reply)
              end
          end
        end)

      :sys.replace_state(zc, fn st ->
        %{st | backend_state: %{st.backend_state | server: proxy}}
      end)

      t_upd = Task.async(fn -> Zeroconf.update_service_txt(zc, ref, [{"v", "2"}]) end)
      assert_receive {:server_committed, {:ok, 1}}
      assert {:error, %Error{reason: :timeout}} = Task.await(t_upd, 1_000)

      send(proxy, :release_late_reply)

      :sys.replace_state(zc, fn st ->
        %{st | backend_state: %{st.backend_state | server: real_server}}
      end)

      # Before late rename: Avahi.Server is at v=2 (txt_version 1), Zeroconf.Avahi is at v=1 (0).
      assert %{
               handles: %{
                 ^handle_id => %{
                   txt_version: 1,
                   machine: %{registration: {:service, %{txt: [{"v", "2"}]}}}
                 }
               }
             } = :sys.get_state(real_server)

      assert %{^handle_id => {:service, %Service{name: "R", txt: [{"v", "1"}]}, 0}} =
               :sys.get_state(zc).backend_state.active_handles

      # Trigger late collision: recovery AddService, :service_renamed, and active snapshot
      # all reconcile to v=2 (txt_version 1).
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^ref,
                      {:service_renamed,
                       %Service{name: "R #2", txt: [{"v", "2"}], subtypes: ["_admin"]}}}

      assert %{^handle_id => {:service, %Service{name: "R #2", txt: [{"v", "2"}]}, 1}} =
               :sys.get_state(zc).backend_state.active_handles

      assert Enum.any?(FakeDBus.trace(bus), fn
               {:call,
                %{member: "AddService", args: [_, _, _, "R #2", "_http._tcp", _, _, _, [~c"v=2"]]}} ->
                 true

               _ ->
                 false
             end)

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, real_server)
    end
  end

  describe "non-blocking pending requests (C8)" do
    test "stalled infinite reverse lookup never blocks browse, events, cancel, or owner-death cleanup" do
      {bus, zc} = start_zeroconf()
      parent = self()

      FakeDBus.set_script(bus, "ResolveAddress", [{:stall, parent}])

      # 1. Start a browser in process A.
      owner_a =
        spawn(fn ->
          {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
          send(parent, {:browse_a_started, ref})

          receive do
            {^ref, event} -> send(parent, {:browse_a_event, event})
          end

          receive do
            :exit -> :ok
          end
        end)

      assert_receive {:browse_a_started, _ref_a}
      path_a = path_for(FakeDBus.active_objects(bus), Messages.service_browser_interface())

      # 2. Start an unanswered reverse lookup with timeout: :infinity in process B.
      caller_b =
        spawn(fn ->
          send(parent, :lookup_b_starting)
          res = Zeroconf.resolve_address(zc, {192, 168, 1, 50}, timeout: :infinity)
          send(parent, {:lookup_b_result, res})
        end)

      assert_receive :lookup_b_starting
      assert_receive {:fake_dbus_stalled_call, call_ref, conn_id, avahi_server_pid, tok}
      assert map_size(FakeDBus.active_calls(bus)) == 1

      # 3. While B is stalled, another owner can browse, receive events, and cancel.
      assert {:ok, ref_c} = Zeroconf.browse_services(zc, "_ssh._tcp", into: self())

      path_c =
        FakeDBus.active_objects(bus)
        |> Enum.find_value(fn {p, obj} ->
          if obj.interface == Messages.service_browser_interface() and p != path_a, do: p
        end)

      FakeDBus.emit_signal(
        bus,
        path_c,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "Box", "_ssh._tcp", "local", 4]
      )

      assert_receive {^ref_c, {:service_added, %Instance{name: "Box", type: "_ssh._tcp"}}}

      assert :ok = Zeroconf.cancel(zc, ref_c)
      refute Map.has_key?(FakeDBus.active_objects(bus), path_c)

      # Process A also receives events while B is stalled.
      FakeDBus.emit_signal(
        bus,
        path_a,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "Web", "_http._tcp", "local", 4]
      )

      assert_receive {:browse_a_event, {:service_added, %Instance{name: "Web"}}}

      # 4. Exit both B and A; both pending reverse lookup and browse clean up promptly.
      Process.exit(caller_b, :kill)
      Process.exit(owner_a, :kill)

      wait_until(fn ->
        FakeDBus.active_calls(bus) == %{} and FakeDBus.active_objects(bus) == %{}
      end)

      assert Enum.any?(FakeDBus.trace(bus), &match?({:cancel_call, ^call_ref}, &1))

      # Late D-Bus call reply after cancellation is harmless.
      FakeDBus.send_late_call_reply(
        bus,
        conn_id,
        avahi_server_pid,
        tok,
        {:ok, [-1, -1, 0, "192.168.1.50", "late.local", 0]}
      )

      # 5. A third call completes immediately without timing out.
      assert {:ok, "resolved.local"} = Zeroconf.resolve_address(zc, {192, 168, 1, 51})
      assert :sys.get_state(zc).pending == %{}
      assert :sys.get_state(zc).backend_state.pending == %{}
    end

    test "stalled infinite resolve_service frees ServiceResolver on caller death and ignores late Found" do
      {bus, zc} = start_zeroconf()
      parent = self()
      inst = %Instance{name: "Slow", type: "_http._tcp", domain: "local", interface_index: 2}

      caller =
        spawn(fn ->
          send(parent, :resolve_starting)
          Zeroconf.resolve_service(zc, inst, timeout: :infinity)
        end)

      assert_receive :resolve_starting

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.service_resolver_interface()
        end)
      end)

      resolver_path =
        path_for(FakeDBus.active_objects(bus), Messages.service_resolver_interface())

      # While ServiceResolver is stalled, another owner can browse and cancel.
      assert {:ok, browse_ref} = Zeroconf.browse_services(zc, "_ipp._tcp", into: self())
      assert :ok = Zeroconf.cancel(zc, browse_ref)

      # Kill caller -> ServiceResolver is freed cleanly.
      Process.exit(caller, :kill)
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end)

      # Late Found signal on the freed path is harmless.
      FakeDBus.emit_signal(
        bus,
        resolver_path,
        Messages.service_resolver_interface(),
        "Found",
        [2, 0, "Slow", "_http._tcp", "local", "slow.local", 0, "", 8080, [], 4]
      )

      assert {:ok, ref_after} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      assert :ok = Zeroconf.cancel(zc, ref_after)
      assert :sys.get_state(zc).pending == %{}
      assert :sys.get_state(zc).backend_state.pending == %{}
    end

    test "concurrent pending registrations and lookups complete out of order" do
      {bus, zc} = start_zeroconf(bus_opts: [auto_establish?: false])
      parent = self()
      owner = self()

      FakeDBus.set_script(bus, "ResolveAddress", [{:stall, parent}])

      t_reg =
        Task.async(fn ->
          Zeroconf.register_service(zc,
            name: "AsyncSvc",
            type: "_http._tcp",
            port: 4000,
            owner: owner
          )
        end)

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.entry_group_interface()
        end)
      end)

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      t_addr =
        Task.async(fn -> Zeroconf.resolve_address(zc, {192, 168, 1, 70}, timeout: 2_000) end)

      assert_receive {:fake_dbus_stalled_call, call_ref, _cid, _pid, _tok}

      # Complete ResolveAddress before EntryGroup establishes.
      assert :ok =
               FakeDBus.reply_call(
                 bus,
                 call_ref,
                 {:ok, [-1, -1, 0, "192.168.1.70", "fast.local", 0]}
               )

      assert {:ok, "fast.local"} = Task.await(t_addr, 2_000)

      # Now establish EntryGroup.
      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      assert {:ok, svc_ref, %Service{name: "AsyncSvc"}} = Task.await(t_reg, 2_000)
      assert :ok = Zeroconf.cancel(zc, svc_ref)
      assert FakeDBus.active_objects(bus) == %{}
    end

    test "finite resolve_address timeout cancels call and ignores late reply" do
      {bus, zc} = start_zeroconf()
      parent = self()

      FakeDBus.set_script(bus, "ResolveAddress", [{:stall, parent}])

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_address(zc, {192, 168, 1, 88}, timeout: 30)

      assert_receive {:fake_dbus_stalled_call, _call_ref, conn_id, avahi_server_pid, tok}
      wait_until(fn -> FakeDBus.active_calls(bus) == %{} end)

      # Late reply after timeout is ignored harmlessly.
      FakeDBus.send_late_call_reply(
        bus,
        conn_id,
        avahi_server_pid,
        tok,
        {:ok, [-1, -1, 0, "192.168.1.88", "late.local", 0]}
      )

      assert :sys.get_state(zc).pending == %{}
      assert :sys.get_state(zc).backend_state.pending == %{}
    end

    @tag :capture_log
    test "D-Bus disconnect retires all pending requests once with :disconnected" do
      Process.flag(:trap_exit, true)
      {bus, zc} = start_zeroconf(bus_opts: [auto_establish?: false])
      mon = Process.monitor(zc)
      parent = self()

      FakeDBus.set_script(bus, "ResolveAddress", [{:stall, parent}])

      t_addr =
        Task.async(fn -> Zeroconf.resolve_address(zc, {192, 168, 1, 50}, timeout: :infinity) end)

      assert_receive {:fake_dbus_stalled_call, _call_ref, _cid, _pid, _tok}

      t_reg =
        Task.async(fn ->
          Zeroconf.register_service(zc, name: "Drop", type: "_http._tcp", port: 4000)
        end)

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.entry_group_interface()
        end)
      end)

      inst = %Instance{name: "DropSvc", type: "_http._tcp", domain: "local", interface_index: 0}
      t_res = Task.async(fn -> Zeroconf.resolve_service(zc, inst, timeout: :infinity) end)

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.service_resolver_interface()
        end)
      end)

      FakeDBus.disconnect(bus, :connection_lost)

      assert {:error, %Error{reason: :disconnected}} = Task.await(t_addr, 2_000)
      assert {:error, %Error{reason: :disconnected}} = Task.await(t_reg, 2_000)
      assert {:error, %Error{reason: :disconnected}} = Task.await(t_res, 2_000)
      assert_receive {:DOWN, ^mon, :process, ^zc, {:disconnected, :connection_lost}}
    end

    test "delayed multi-step D-Bus setup does not block Zeroconf.Server or leak resolvers/EntryGroups" do
      defmodule DelayedSetupDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Codec.Messages
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts), do: FakeDBus.connect(opts)
        @impl true
        def close(conn), do: FakeDBus.close(conn)

        @impl true
        def call(conn, %{member: member} = method_call, timeout) do
          if member in [
               "ServiceResolverPrepare",
               "Start",
               "EntryGroupNew",
               "AddService",
               "Commit"
             ] do
            Process.sleep(40)
          end

          FakeDBus.call(conn, method_call, timeout)
        end

        @impl true
        def add_match(conn, rule) do
          if Map.get(rule, :interface) in [
               Messages.service_resolver_interface(),
               Messages.entry_group_interface()
             ] do
            Process.sleep(40)
          end

          FakeDBus.add_match(conn, rule)
        end

        @impl true
        def remove_match(conn, ref), do: FakeDBus.remove_match(conn, ref)
        @impl true
        def handle_msg(conn, msg), do: FakeDBus.handle_msg(conn, msg)
        @impl true
        def start_call(conn, call, timeout, tok),
          do: FakeDBus.start_call(conn, call, timeout, tok)

        @impl true
        def cancel_call(conn, ref), do: FakeDBus.cancel_call(conn, ref)
      end

      {:ok, bus} = FakeDBus.start_link(auto_establish?: false)

      {:ok, zc} =
        Zeroconf.start_link(
          backend: Zeroconf.Avahi,
          backend_opts: [dbus: DelayedSetupDBus, dbus_opts: [bus: bus], call_timeout: 500]
        )

      inst = %Instance{name: "SlowSetup", type: "_http._tcp", domain: "local", interface_index: 2}

      # 1. ServiceResolver setup takes ~160ms across 4 D-Bus ops, while caller times out in 40ms.
      t0 = System.monotonic_time(:millisecond)
      assert {:error, %Error{reason: :timeout}} = Zeroconf.resolve_service(zc, inst, timeout: 40)
      assert System.monotonic_time(:millisecond) - t0 < 150

      # Once delayed setup completes, the queued cancel_pending frees the ServiceResolver cleanly.
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end, 100)

      # 2. EntryGroup setup takes ~160ms across 4 D-Bus ops, while caller exits at 30ms.
      caller =
        spawn(fn ->
          Zeroconf.register_service(zc, name: "SlowReg", type: "_http._tcp", port: 4000)
        end)

      Process.sleep(30)
      Process.exit(caller, :kill)

      # Zeroconf.Server retires the pending entry immediately while setup is still running.
      wait_until(fn -> :sys.get_state(zc).pending == %{} end, 40)

      # Once delayed setup finishes, the queued cancel_pending frees the EntryGroup cleanly.
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end, 100)
      assert :sys.get_state(zc).backend_state.pending == %{}
    end

    test "sync-only DBus transport (without start_call/4) does not block concurrent browse during stalled infinite resolve_address" do
      defmodule SyncOnlyDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts), do: FakeDBus.connect(opts)
        @impl true
        def close(conn), do: FakeDBus.close(conn)

        @impl true
        def call(_conn, %{member: "ResolveAddress", args: [_, _, "192.168.1.99", _]}, _timeout) do
          Process.sleep(:infinity)
        end

        def call(conn, method_call, timeout), do: FakeDBus.call(conn, method_call, timeout)

        @impl true
        def add_match(conn, rule), do: FakeDBus.add_match(conn, rule)
        @impl true
        def remove_match(conn, ref), do: FakeDBus.remove_match(conn, ref)
        @impl true
        def handle_msg(conn, msg), do: FakeDBus.handle_msg(conn, msg)
      end

      refute function_exported?(SyncOnlyDBus, :start_call, 4)

      {:ok, bus} = FakeDBus.start_link()

      {:ok, zc} =
        Zeroconf.start_link(
          backend: Zeroconf.Avahi,
          backend_opts: [dbus: SyncOnlyDBus, dbus_opts: [bus: bus]]
        )

      avahi_server = :sys.get_state(zc).backend_state.server

      caller_b =
        spawn(fn ->
          Zeroconf.resolve_address(zc, {192, 168, 1, 99}, timeout: :infinity)
        end)

      wait_until(fn -> map_size(:sys.get_state(avahi_server).pending_calls) == 1 end)

      # While sync-only ResolveAddress is stalled forever, another owner browses, receives, and cancels.
      assert {:ok, browse_ref} = Zeroconf.browse_services(zc, "_ssh._tcp", into: self())

      path = path_for(FakeDBus.active_objects(bus), Messages.service_browser_interface())

      FakeDBus.emit_signal(
        bus,
        path,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "Box", "_ssh._tcp", "local", 4]
      )

      assert_receive {^browse_ref, {:service_added, %Instance{name: "Box", type: "_ssh._tcp"}}}

      assert :ok = Zeroconf.cancel(zc, browse_ref)

      # Killing caller B cancels the stalled sync-call worker cleanly.
      Process.exit(caller_b, :kill)

      wait_until(fn ->
        st = :sys.get_state(avahi_server)
        st.pending_calls == %{} and st.sync_call_monitors == %{}
      end)

      assert {:ok, "resolved.local"} = Zeroconf.resolve_address(zc, {192, 168, 1, 51})
    end

    test "replayed registration completion does not free an active registration, while abandoned late completion frees it" do
      {bus, zc} = start_zeroconf(bus_opts: [auto_establish?: false])
      owner = self()

      # 1. Normal registration completes and becomes active.
      reg_task =
        Task.async(fn ->
          Zeroconf.register_service(zc,
            name: "KeepAlive",
            type: "_http._tcp",
            port: 4000,
            owner: owner
          )
        end)

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.entry_group_interface()
        end)
      end)

      eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())

      FakeDBus.emit_signal(
        bus,
        eg_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      assert {:ok, svc_ref, %Service{name: "KeepAlive"}} = Task.await(reg_task, 2_000)

      [active_handle_id] = Map.keys(:sys.get_state(zc).backend_state.active_handles)

      # Replay a duplicate {:avahi_pending_reply, ...} for the already-active handle_id.
      send(
        zc,
        {:avahi_pending_reply, make_ref(),
         {:ok, active_handle_id,
          {:service,
           %{
             name: "KeepAlive",
             type: "_http._tcp",
             domain: "local",
             host: "",
             port: 4000,
             txt: [],
             subtypes: [],
             interface: -1
           }}}}
      )

      # Sync through both Zeroconf.Server and Avahi.Server; active handle & EntryGroup remain intact.
      _ = :sys.get_state(zc)
      _ = :sys.get_state(:sys.get_state(zc).backend_state.server)
      assert Map.has_key?(FakeDBus.active_objects(bus), eg_path)
      assert :ok = Zeroconf.update_service_txt(zc, svc_ref, [{"k", "v"}])

      # Explicit cancel frees it cleanly.
      assert :ok = Zeroconf.cancel(zc, svc_ref)
      assert FakeDBus.active_objects(bus) == %{}

      # 2. Abandoned registration whose late completion arrives after cancel_pending IS freed.
      avahi_server = :sys.get_state(zc).backend_state.server

      caller =
        spawn(fn ->
          Zeroconf.register_service(zc, name: "Abandon", type: "_http._tcp", port: 4001)
        end)

      wait_until(fn ->
        Enum.any?(FakeDBus.active_objects(bus), fn {_p, obj} ->
          obj.interface == Messages.entry_group_interface()
        end)
      end)

      abandoned_eg_path = path_for(FakeDBus.active_objects(bus), Messages.entry_group_interface())
      [abandoned_handle_id] = Map.keys(:sys.get_state(avahi_server).handles)

      # Suspend Avahi.Server while killing caller so EntryGroup establishes BEFORE cancel_pending runs.
      :sys.suspend(avahi_server)
      Process.exit(caller, :kill)
      wait_until(fn -> :sys.get_state(zc).pending == %{} end)
      :sys.resume(avahi_server)

      # Simulate a late registration completion arriving at Zeroconf.Avahi after token retirement.
      send(
        zc,
        {:avahi_pending_reply, make_ref(),
         {:ok, abandoned_handle_id, {:service, %{name: "Abandon"}}}}
      )

      wait_until(fn -> not Map.has_key?(FakeDBus.active_objects(bus), abandoned_eg_path) end)
      assert FakeDBus.active_objects(bus) == %{}
    end

    @tag :capture_log
    test "DBus connection :DOWN message triggers disconnect and fails pending infinite requests" do
      defmodule DownDisconnectingDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts) do
          with {:ok, inner} <- FakeDBus.connect(opts) do
            {:ok, %{inner: inner, conn_mon: Keyword.fetch!(opts, :conn_mon)}}
          end
        end

        @impl true
        def close(%{inner: inner}), do: FakeDBus.close(inner)
        @impl true
        def call(%{inner: inner}, call, timeout), do: FakeDBus.call(inner, call, timeout)
        @impl true
        def add_match(%{inner: inner}, rule), do: FakeDBus.add_match(inner, rule)
        @impl true
        def remove_match(%{inner: inner}, ref), do: FakeDBus.remove_match(inner, ref)

        @impl true
        def start_call(%{inner: inner}, call, timeout, tok),
          do: FakeDBus.start_call(inner, call, timeout, tok)

        @impl true
        def cancel_call(%{inner: inner}, ref), do: FakeDBus.cancel_call(inner, ref)

        @impl true
        def handle_msg(%{conn_mon: mon}, {:DOWN, mon, :process, _pid, reason}) do
          {:disconnected, {:dbus_down, reason}}
        end

        def handle_msg(%{inner: inner}, msg), do: FakeDBus.handle_msg(inner, msg)
      end

      Process.flag(:trap_exit, true)
      {:ok, bus} = FakeDBus.start_link()
      parent = self()
      FakeDBus.set_script(bus, "ResolveAddress", [{:stall, parent}])

      conn_mon = make_ref()

      {:ok, zc} =
        Zeroconf.start_link(
          backend: Zeroconf.Avahi,
          backend_opts: [
            dbus: DownDisconnectingDBus,
            dbus_opts: [bus: bus, conn_mon: conn_mon]
          ]
        )

      zc_mon = Process.monitor(zc)
      avahi_server = :sys.get_state(zc).backend_state.server

      t_addr =
        Task.async(fn -> Zeroconf.resolve_address(zc, {192, 168, 1, 50}, timeout: :infinity) end)

      assert_receive {:fake_dbus_stalled_call, _call_ref, _cid, _pid, _tok}

      # Deliver a transport-owned :DOWN (non-sync-worker monitor) directly to Avahi.Server.
      send(avahi_server, {:DOWN, conn_mon, :process, self(), :closed})

      assert {:error, %Error{reason: :disconnected}} = Task.await(t_addr, 2_000)

      assert_receive {:DOWN, ^zc_mon, :process, ^zc, {:disconnected, {:dbus_down, :closed}}},
                     2_000
    end

    test "concurrent browse_services with short timeout behind slow resolver setup leaks zero ServiceBrowsers" do
      defmodule SlowResolverSetupDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Codec.Messages
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts), do: FakeDBus.connect(opts)
        @impl true
        def close(conn), do: FakeDBus.close(conn)

        @impl true
        def call(conn, %{member: member} = method_call, timeout) do
          if member in ["ServiceResolverPrepare", "Start"] do
            Process.sleep(60)
          end

          FakeDBus.call(conn, method_call, timeout)
        end

        @impl true
        def add_match(conn, rule) do
          if Map.get(rule, :interface) == Messages.service_resolver_interface() do
            Process.sleep(60)
          end

          FakeDBus.add_match(conn, rule)
        end

        @impl true
        def remove_match(conn, ref), do: FakeDBus.remove_match(conn, ref)
        @impl true
        def handle_msg(conn, msg), do: FakeDBus.handle_msg(conn, msg)
        @impl true
        def start_call(conn, call, timeout, tok),
          do: FakeDBus.start_call(conn, call, timeout, tok)

        @impl true
        def cancel_call(conn, ref), do: FakeDBus.cancel_call(conn, ref)
      end

      {:ok, bus} = FakeDBus.start_link()

      {:ok, zc} =
        Zeroconf.start_link(
          backend: Zeroconf.Avahi,
          backend_opts: [dbus: SlowResolverSetupDBus, dbus_opts: [bus: bus], call_timeout: 500]
        )

      inst = %Instance{name: "SlowRes", type: "_http._tcp", domain: "local", interface_index: 2}

      # Start slow ServiceResolver setup (~180ms), then immediately issue a browse_services with a 30ms timeout.
      t_res = Task.async(fn -> Zeroconf.resolve_service(zc, inst, timeout: 40) end)
      Process.sleep(10)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Zeroconf.Server.browse_services(zc, "_http._tcp", [], 30)

      assert {:error, %Error{reason: :timeout}} = Task.await(t_res, 2_000)

      # Once Avahi.Server drains the delayed setup + late-handle cancel, ZERO browsers or resolvers leak!
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end, 100)
      state = :sys.get_state(zc)
      assert state.registry.refs == %{}
      assert state.pending == %{}
      assert state.backend_state.active_handles == %{}
      assert state.backend_state.pending == %{}
    end
  end

  describe "late cleanup & monotonic deadlines (A8)" do
    test "expired browser request while Avahi.Server is suspended leaves no D-Bus object, match, or handle on resume" do
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 50])
      avahi_server = :sys.get_state(zc).backend_state.server

      :sys.suspend(avahi_server)

      try do
        t0 = System.monotonic_time(:millisecond)

        assert {:error, %Error{reason: :timeout}} =
                 Zeroconf.browse_services(zc, "_http._tcp", into: self())

        elapsed = System.monotonic_time(:millisecond) - t0
        assert elapsed < 500

        Process.sleep(1_300)
      after
        :sys.resume(avahi_server)
      end

      assert_clean_server_state(bus, zc, avahi_server)

      trace = FakeDBus.trace(bus)
      refute Enum.any?(trace, &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "Start"}}, &1))
      refute_any_ref_event(50)
    end

    test "stalled default register_service/2 returns structured timeout without exiting caller and frees EntryGroup" do
      {bus, zc} = start_zeroconf(bus_opts: [auto_establish?: false])
      avahi_server = :sys.get_state(zc).backend_state.server

      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.register_service(zc,
                 name: "DefaultStalled",
                 type: "_http._tcp",
                 port: 4000
               )

      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed >= 4_800 and elapsed < 5_800

      assert_clean_server_state(bus, zc, avahi_server)
      assert Enum.any?(FakeDBus.trace(bus), &match?({:call, %{member: "Free"}}, &1))
      refute_any_ref_event(50)
    end

    test "single monotonic deadline covers both EntryGroup setup and establishment wait" do
      parent = self()

      FakeDBus.start_link(
        auto_establish?: false,
        scripts: %{
          "EntryGroupNew" => [
            {:callback,
             fn _call, st ->
               Process.sleep(60)
               id = st.next_obj_id
               path = "/Client0/EntryGroup#{id}"
               [{conn_id, _owner}] = Map.to_list(st.connections)

               obj = %{
                 conn_id: conn_id,
                 interface: Messages.entry_group_interface(),
                 started?: false
               }

               updated = %{st | next_obj_id: id + 1, objects: Map.put(st.objects, path, obj)}
               send(parent, :eg_created)
               {{:ok, [path]}, updated}
             end}
          ]
        }
      )
      |> then(fn {:ok, bus} ->
        {:ok, zc} =
          Zeroconf.start_link(
            backend: Zeroconf.Avahi,
            backend_opts: [dbus: FakeDBus, dbus_opts: [bus: bus], call_timeout: 120]
          )

        avahi_server = :sys.get_state(zc).backend_state.server
        t0 = System.monotonic_time(:millisecond)

        assert {:error, %Error{reason: :timeout}} =
                 Zeroconf.register_service(zc, name: "Budgeted", type: "_http._tcp", port: 4000)

        elapsed = System.monotonic_time(:millisecond) - t0
        assert_received :eg_created
        # Must time out around 120ms total (setup + wait), not 60ms + 120ms = 180ms.
        assert elapsed < 165

        assert_clean_server_state(bus, zc, avahi_server)
        refute_any_ref_event(50)
      end)
    end

    test "late ServiceBrowserPrepare success after timeout frees object without adding match or calling Start" do
      parent = self()
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 50])
      avahi_server = :sys.get_state(zc).backend_state.server

      FakeDBus.set_script(bus, "ServiceBrowserPrepare", [
        {:callback,
         fn _call, st ->
           send(parent, {:entered_prepare, self()})

           receive do
             :continue -> :ok
           end

           id = st.next_obj_id
           path = "/Client0/ServiceBrowser#{id}"
           [{conn_id, _owner}] = Map.to_list(st.connections)

           obj = %{
             conn_id: conn_id,
             interface: Messages.service_browser_interface(),
             started?: false
           }

           updated = %{st | next_obj_id: id + 1, objects: Map.put(st.objects, path, obj)}
           {{:ok, [path]}, updated}
         end}
      ])

      caller =
        Task.async(fn ->
          res = Zeroconf.browse_services(zc, "_http._tcp", into: self())
          send(parent, {:caller_done, res})
          # Stay alive while late setup finishes so any stray event would reach caller.
          receive do
            {ref, _} = stray when is_reference(ref) -> send(parent, {:stray_event, stray})
            :stop -> :ok
          end
        end)

      assert_receive {:entered_prepare, bus_pid}
      assert_receive {:caller_done, {:error, %Error{reason: :timeout}}}, 500

      send(bus_pid, :continue)
      assert_clean_server_state(bus, zc, avahi_server)

      trace = FakeDBus.trace(bus)
      assert Enum.any?(trace, &match?({:call, %{member: "Free"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "Start"}}, &1))

      send(caller.pid, :stop)
      Task.await(caller, 1_000)
      refute_receive {:stray_event, _}, 50
    end

    test "late Start() success with initial ItemNew after timeout removes match, frees browser, and delivers zero events" do
      parent = self()
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 50])
      avahi_server = :sys.get_state(zc).backend_state.server

      FakeDBus.set_script(bus, "Start", [
        {:callback,
         fn %{path: path, interface: interface}, st ->
           send(parent, {:entered_start, self()})

           receive do
             :continue -> :ok
           end

           signal = %{
             path: path,
             interface: interface,
             member: "ItemNew",
             body: [2, 0, "Ghost", "_http._tcp", "local", 4]
           }

           Enum.each(st.matches, fn {ref, %{conn_id: cid, owner: owner, rule: rule}} ->
             if Map.get(rule, :path) == path and Map.get(rule, :interface) == interface do
               send(owner, {:fake_dbus_signal, cid, ref, signal})
             end
           end)

           {{:ok, []}, st}
         end}
      ])

      caller =
        Task.async(fn ->
          res = Zeroconf.browse_services(zc, "_http._tcp", into: self())
          send(parent, {:caller_done, res})

          receive do
            {ref, _} = stray when is_reference(ref) -> send(parent, {:stray_event, stray})
            :stop -> :ok
          end
        end)

      assert_receive {:entered_start, bus_pid}
      assert_receive {:caller_done, {:error, %Error{reason: :timeout}}}, 500

      send(bus_pid, :continue)
      assert_clean_server_state(bus, zc, avahi_server)

      trace = FakeDBus.trace(bus)
      assert Enum.any?(trace, &match?({:remove_match, _}, &1))
      assert Enum.any?(trace, &match?({:call, %{member: "Free"}}, &1))

      send(caller.pid, :stop)
      Task.await(caller, 1_000)
      refute_receive {:stray_event, _}, 50
    end

    test "late EntryGroup Commit() establishment after timeout frees EntryGroup while caller stays alive" do
      parent = self()

      {bus, zc} =
        start_zeroconf(bus_opts: [auto_establish?: false], backend_opts: [call_timeout: 50])

      avahi_server = :sys.get_state(zc).backend_state.server

      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:entered_commit, self()})

           receive do
             :continue -> :ok
           end

           signal = %{
             path: path,
             interface: Messages.entry_group_interface(),
             member: "StateChanged",
             body: [Flags.entry_group_established(), ""]
           }

           Enum.each(st.matches, fn {ref, %{conn_id: cid, owner: owner, rule: rule}} ->
             if Map.get(rule, :path) == path and
                  Map.get(rule, :interface) == Messages.entry_group_interface() do
               send(owner, {:fake_dbus_signal, cid, ref, signal})
             end
           end)

           {{:ok, []}, st}
         end}
      ])

      caller =
        Task.async(fn ->
          res = Zeroconf.register_service(zc, name: "LateEst", type: "_http._tcp", port: 4000)
          send(parent, {:caller_done, res})

          receive do
            {ref, _} = stray when is_reference(ref) -> send(parent, {:stray_event, stray})
            :stop -> :ok
          end
        end)

      assert_receive {:entered_commit, bus_pid}
      assert_receive {:caller_done, {:error, %Error{reason: :timeout}}}, 500

      send(bus_pid, :continue)
      assert_clean_server_state(bus, zc, avahi_server)

      trace = FakeDBus.trace(bus)
      assert Enum.any?(trace, &match?({:remove_match, _}, &1))
      assert Enum.any?(trace, &match?({:call, %{member: "Free"}}, &1))

      send(caller.pid, :stop)
      Task.await(caller, 1_000)
      refute_receive {:stray_event, _}, 50
    end

    test "core :deadline opt is honored across callbacks and expired sync updates skip D-Bus mutation" do
      {:ok, bus} = FakeDBus.start_link()

      {:ok, backend_state} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus], call_timeout: 5_000)

      past = System.monotonic_time(:millisecond) - 10

      assert {:error, %Error{reason: :timeout}, ^backend_state} =
               Zeroconf.Avahi.browse_services("_http._tcp", [deadline: past], backend_state)

      assert {:error, %Error{reason: :timeout}, ^backend_state} =
               Zeroconf.Avahi.register_service(
                 [name: "Past", type: "_http._tcp", port: 4000, deadline: past],
                 backend_state
               )

      assert {:error, %Error{reason: :timeout}, ^backend_state} =
               Zeroconf.Avahi.resolve_address({192, 168, 1, 50}, [deadline: past], backend_state)

      assert FakeDBus.active_objects(bus) == %{}
      :ok = Zeroconf.Avahi.terminate(:normal, backend_state)

      # Suspended Avahi.Server during update_service_txt / update_record times out at call_timeout
      # and never mutates D-Bus after resume.
      {bus2, zc2} = start_zeroconf(backend_opts: [call_timeout: 50])
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: 120}

      assert {:ok, svc_ref, _} =
               Zeroconf.register_service(zc2, name: "Up", type: "_http._tcp", port: 4000)

      assert {:ok, rec_ref} = Zeroconf.register_record(zc2, rec)

      :sys.suspend(avahi_server2)

      try do
        assert {:error, %Error{reason: :timeout}} =
                 Zeroconf.update_service_txt(zc2, svc_ref, [{"stale", "1"}])

        assert {:error, %Error{reason: :timeout}} =
                 Zeroconf.update_record(zc2, rec_ref, <<3, "k=9">>, ttl: 60)

        Process.sleep(60)
      after
        :sys.resume(avahi_server2)
      end

      _ = :sys.get_state(avahi_server2)

      trace2 = FakeDBus.trace(bus2)
      refute Enum.any?(trace2, &match?({:call, %{member: "UpdateServiceTxt"}}, &1))

      refute Enum.any?(trace2, fn
               {:call, %{member: "AddRecord", args: [_, _, _, "host.local", 1, 16, 60, _]}} ->
                 true

               _ ->
                 false
             end)

      assert :ok = Zeroconf.cancel(zc2, svc_ref)
      assert :ok = Zeroconf.cancel(zc2, rec_ref)
      assert FakeDBus.active_objects(bus2) == %{}
    end

    test "C9+A8: resolve_host and query_record with short timeout under suspended Avahi.Server or Zeroconf.Server leak nothing on resume" do
      # 1. Suspended Zeroconf.Avahi.Server with default 5_000ms call_timeout and 10ms stream timeout
      #    (relies on C9 core propagating opts[:deadline] to Avahi and Avahi.Server).
      {bus1, zc1} = start_zeroconf()
      avahi_server1 = :sys.get_state(zc1).backend_state.server

      :sys.suspend(avahi_server1)

      try do
        t0 = System.monotonic_time(:millisecond)

        assert [] =
                 Zeroconf.resolve_host(zc1, "suspended-avahi.local", timeout: 10)
                 |> Enum.to_list()

        assert [] =
                 Zeroconf.query_record(zc1, "suspended-avahi.local", :txt, timeout: 10)
                 |> Enum.to_list()

        assert System.monotonic_time(:millisecond) - t0 < 500
        Process.sleep(30)
      after
        :sys.resume(avahi_server1)
      end

      assert_clean_server_state(bus1, zc1, avahi_server1)

      trace1 = FakeDBus.trace(bus1)
      refute Enum.any?(trace1, &match?({:call, %{member: "HostNameResolverPrepare"}}, &1))
      refute Enum.any?(trace1, &match?({:call, %{member: "RecordBrowserPrepare"}}, &1))
      refute Enum.any?(trace1, &match?({:call, %{member: "Start"}}, &1))
      refute_receive _, 50

      # 2. Suspended Zeroconf.Server with 10ms stream timeout.
      {bus2, zc2} = start_zeroconf()
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      :sys.suspend(zc2)

      try do
        t1 = System.monotonic_time(:millisecond)

        assert [] =
                 Zeroconf.resolve_host(zc2, "suspended-core.local", timeout: 10) |> Enum.to_list()

        assert [] =
                 Zeroconf.query_record(zc2, "suspended-core.local", :txt, timeout: 10)
                 |> Enum.to_list()

        assert System.monotonic_time(:millisecond) - t1 < 500
        Process.sleep(30)
      after
        :sys.resume(zc2)
      end

      assert_clean_server_state(bus2, zc2, avahi_server2)

      trace2 = FakeDBus.trace(bus2)
      refute Enum.any?(trace2, &match?({:call, %{member: "HostNameResolverPrepare"}}, &1))
      refute Enum.any?(trace2, &match?({:call, %{member: "RecordBrowserPrepare"}}, &1))
      refute Enum.any?(trace2, &match?({:call, %{member: "Start"}}, &1))
      refute_receive _, 50
    end
  end

  describe "terminal backend errors and handle retirement (C11)" do
    test "late EntryGroup FAILURE and collision retire handles, release owner monitor, skip Free() on cancel, and ignore late events" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      owner = self()

      assert {:ok, s_ref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: "Web",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      assert {:ok, a_ref} = Zeroconf.register_alias(zc, "alias.local", {192, 168, 1, 50})

      zc_state_before = :sys.get_state(zc)
      %{backend_ref: s_handle_id} = Map.fetch!(zc_state_before.registry.refs, s_ref)
      %{backend_ref: a_handle_id} = Map.fetch!(zc_state_before.registry.refs, a_ref)
      assert Process.info(zc, :monitors) == {:monitors, [{:process, owner}]}

      [s_path, a_path] = FakeDBus.active_objects(bus) |> Map.keys() |> Enum.sort()

      # 1. Late EntryGroup FAILURE retires service handle while keeping alias handle and owner monitor.
      FakeDBus.emit_signal(
        bus,
        s_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_failure(), "daemon error"]
      )

      assert_receive {^s_ref, {:error, %Error{reason: :daemon_error}}}
      refute_receive {^s_ref, _}, 50

      _ = :sys.get_state(avahi_server)
      zc_mid = :sys.get_state(zc)
      server_mid = :sys.get_state(avahi_server)

      refute Map.has_key?(zc_mid.registry.refs, s_ref)
      refute Map.has_key?(zc_mid.backend_state.active_handles, s_handle_id)
      refute Map.has_key?(server_mid.handles, s_handle_id)
      refute Map.has_key?(FakeDBus.active_objects(bus), s_path)
      assert Process.info(zc, :monitors) == {:monitors, [{:process, owner}]}

      free_count_after_failure = count_free_calls(bus)
      assert {:error, :not_found} = Zeroconf.cancel(zc, s_ref)
      assert {:error, :not_found} = Zeroconf.update_service_txt(zc, s_ref, [{"v", "2"}])
      assert count_free_calls(bus) == free_count_after_failure

      # Late signals and late {:avahi_event, ...} for the retired handle are ignored.
      FakeDBus.emit_signal(
        bus,
        s_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late duplicate"]
      )

      send(zc, {:avahi_event, s_handle_id, {:error, :collision}})
      _ = :sys.get_state(zc)
      refute_receive {^s_ref, _}, 50

      # 2. Late EntryGroup COLLISION retires the last handle and releases the owner monitor.
      FakeDBus.emit_signal(
        bus,
        a_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {^a_ref, {:error, %Error{reason: :collision}}}
      refute_receive {^a_ref, _}, 50

      assert_clean_server_state(bus, zc, avahi_server)
      assert Process.info(zc, :monitors) == {:monitors, []}

      free_count_after_collision = count_free_calls(bus)
      assert {:error, :not_found} = Zeroconf.cancel(zc, a_ref)
      assert count_free_calls(bus) == free_count_after_collision

      # Late signals and late backend events for the retired alias handle are ignored.
      FakeDBus.emit_signal(
        bus,
        a_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_failure(), "after retirement"]
      )

      send(zc, {:avahi_event, a_handle_id, {:error, {:avahi_failure, "late"}}})
      _ = :sys.get_state(zc)
      refute_receive {^a_ref, _}, 50
    end

    test "repeated terminal browser and watcher Failure signals under one long-lived owner leak zero handles or monitors" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      watchers = [
        fn -> Zeroconf.browse_services(zc, "_http._tcp", into: self()) end,
        fn -> Zeroconf.browse_service_types(zc, into: self()) end,
        fn -> Zeroconf.browse_domains(zc, type: :browse, into: self()) end,
        fn -> Zeroconf.watch_record(zc, "host.local", :txt, into: self()) end,
        fn -> Zeroconf.Server.watch_host(zc, "host.local") end
      ]

      handle_ids =
        for round <- 1..2, {start_fn, idx} <- Enum.with_index(watchers, 1) do
          assert {:ok, ref} = start_fn.()
          %{backend_ref: handle_id} = Map.fetch!(:sys.get_state(zc).registry.refs, ref)

          [{path, %{interface: iface}} | _rest] =
            FakeDBus.active_objects(bus) |> Enum.sort_by(&elem(&1, 0))

          detail = "failure-#{round}-#{idx}"

          FakeDBus.emit_signal(bus, path, iface, "Failure", [detail])

          assert_receive {^ref, {:error, %Error{reason: :daemon_error, detail: ^detail}}}

          refute_receive {^ref, _}, 20

          _ = :sys.get_state(avahi_server)
          free_count = count_free_calls(bus)
          assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
          assert count_free_calls(bus) == free_count

          handle_id
        end

      # Handle IDs are strictly monotonic and never reused within the server instance.
      assert handle_ids == Enum.sort(handle_ids)
      assert length(Enum.uniq(handle_ids)) == length(handle_ids)

      assert_clean_server_state(bus, zc, avahi_server)
      zc_state = :sys.get_state(zc)
      assert zc_state.registry.owners == %{}
      assert zc_state.registry.monitors == %{}
      assert zc_state.registry.backend_refs == %{}
      assert Process.info(zc, :monitors) == {:monitors, []}

      # The long-lived owner can still open and cancel fresh watchers afterwards.
      assert {:ok, fresh_ref} = Zeroconf.browse_services(zc, "_ssh._tcp", into: self())
      assert :ok = Zeroconf.cancel(zc, fresh_ref)
      assert_clean_server_state(bus, zc, avahi_server)
      assert Process.info(zc, :monitors) == {:monitors, []}
    end

    test "shared owner with surviving handle and terminally failing handle keeps surviving handle and single owner monitor intact" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      owner = self()

      assert {:ok, surviving_ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      assert {:ok, failing_ref} = Zeroconf.Server.watch_host(zc, "flaky.local")

      _ = :sys.get_state(zc)
      assert Process.info(zc, :monitors) == {:monitors, [{:process, owner}]}

      objs = FakeDBus.active_objects(bus)
      surviving_path = path_for(objs, Messages.service_browser_interface())
      failing_path = path_for(objs, Messages.record_browser_interface())

      FakeDBus.emit_signal(
        bus,
        failing_path,
        Messages.record_browser_interface(),
        "Failure",
        ["host record browser failed"]
      )

      assert_receive {^failing_ref,
                      {:error,
                       %Error{reason: :daemon_error, detail: "host record browser failed"}}}

      _ = :sys.get_state(avahi_server)
      free_count = count_free_calls(bus)
      assert {:error, :not_found} = Zeroconf.cancel(zc, failing_ref)
      assert count_free_calls(bus) == free_count

      # Surviving handle and the single shared owner monitor remain intact.
      _ = :sys.get_state(avahi_server)
      zc_state = :sys.get_state(zc)
      server_state = :sys.get_state(avahi_server)

      assert Map.keys(zc_state.registry.refs) == [surviving_ref]
      assert map_size(zc_state.backend_state.active_handles) == 1
      assert map_size(server_state.handles) == 1
      assert Process.info(zc, :monitors) == {:monitors, [{:process, owner}]}

      FakeDBus.emit_signal(
        bus,
        surviving_path,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "Printer", "_http._tcp", "local", 4]
      )

      assert_receive {^surviving_ref,
                      {:service_added, %Instance{name: "Printer", type: "_http._tcp"}}}

      assert :ok = Zeroconf.cancel(zc, surviving_ref)
      assert_clean_server_state(bus, zc, avahi_server)
      assert Process.info(zc, :monitors) == {:monitors, []}
    end

    @tag :capture_log
    test "fatal D-Bus and Avahi.Server disconnects emit terminal events for all active handles and release owner monitors" do
      # 1. Backend callback contract: both {:avahi_disconnected, _} and {:EXIT, server, _}
      #    emit {:terminal_event, handle_id, {:error, %Error{reason: :disconnected}}} and clear handles.
      {:ok, bus0} = FakeDBus.start_link()

      {:ok, bs0} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus0], watch_daemon: false)

      bs_with_handles = %{bs0 | active_handles: %{1 => :service, 2 => :service_browser}}

      assert {:stop, {:disconnected, :connection_lost},
              [
                {:terminal_event, 1,
                 {:error, %Error{reason: :disconnected, detail: :connection_lost}}},
                {:terminal_event, 2,
                 {:error, %Error{reason: :disconnected, detail: :connection_lost}}}
              ], %Zeroconf.Avahi{active_handles: %{}, pending: %{}}} =
               Zeroconf.Avahi.handle_info(
                 {:avahi_disconnected, :connection_lost},
                 bs_with_handles
               )

      server_pid = bs0.server

      assert {:stop, {:disconnected, :server_crash},
              [
                {:terminal_event, 1,
                 {:error, %Error{reason: :disconnected, detail: :server_crash}}},
                {:terminal_event, 2,
                 {:error, %Error{reason: :disconnected, detail: :server_crash}}}
              ], %Zeroconf.Avahi{active_handles: %{}, pending: %{}}} =
               Zeroconf.Avahi.handle_info({:EXIT, server_pid, :server_crash}, bs_with_handles)

      :ok = Zeroconf.Avahi.terminate(:normal, bs0)

      # 2. Direct {:avahi_event, handle_id, {:error, :disconnected}} retires handle & owner monitor.
      {_bus1, zc1} = start_zeroconf()
      assert {:ok, single_ref} = Zeroconf.browse_services(zc1, "_http._tcp", into: self())
      %{backend_ref: single_id} = Map.fetch!(:sys.get_state(zc1).registry.refs, single_ref)
      assert Process.info(zc1, :monitors) == {:monitors, [{:process, self()}]}

      send(zc1, {:avahi_event, single_id, {:error, :disconnected}})
      assert_receive {^single_ref, {:error, %Error{reason: :disconnected}}}

      zc1_state = :sys.get_state(zc1)
      assert zc1_state.registry.refs == %{}
      assert zc1_state.backend_state.active_handles == %{}
      assert Process.info(zc1, :monitors) == {:monitors, []}
      assert {:error, :not_found} = Zeroconf.cancel(zc1, single_ref)
      GenServer.stop(zc1)

      # 3. End-to-end fatal D-Bus disconnect retires all handles across owners and stops cleanly.
      Process.flag(:trap_exit, true)
      {bus2, zc2} = start_zeroconf()
      mon2 = Process.monitor(zc2)
      parent = self()

      other_owner =
        spawn(fn ->
          {:ok, ref} = Zeroconf.browse_services(zc2, "_ssh._tcp", into: self())
          send(parent, {:other_started, ref})

          receive do
            {^ref, event} -> send(parent, {:other_event, ref, event})
          end
        end)

      assert_receive {:other_started, other_ref}

      assert {:ok, svc_ref, %Service{}} =
               Zeroconf.register_service(zc2, name: "DropSvc", type: "_http._tcp", port: 4000)

      assert {:ok, browse_ref} = Zeroconf.browse_services(zc2, "_http._tcp", into: self())

      FakeDBus.disconnect(bus2, :connection_lost)

      assert_receive {^svc_ref, {:error, %Error{reason: :disconnected}}}
      assert_receive {^browse_ref, {:error, %Error{reason: :disconnected}}}
      assert_receive {:other_event, ^other_ref, {:error, %Error{reason: :disconnected}}}
      assert_receive {:DOWN, ^mon2, :process, ^zc2, {:disconnected, :connection_lost}}
      refute_any_ref_event(50)
      Process.exit(other_owner, :kill)

      # 4. End-to-end Avahi.Server crash ({:EXIT, server, :killed}) retires all handles and stops cleanly.
      {_bus3, zc3} = start_zeroconf()
      mon3 = Process.monitor(zc3)
      avahi_server3 = :sys.get_state(zc3).backend_state.server

      assert {:ok, ref3a} = Zeroconf.browse_services(zc3, "_http._tcp", into: self())
      assert {:ok, ref3b} = Zeroconf.Server.watch_host(zc3, "crash.local")

      Process.exit(avahi_server3, :kill)

      assert_receive {^ref3a, {:error, %Error{reason: :disconnected}}}
      assert_receive {^ref3b, {:error, %Error{reason: :disconnected}}}
      assert_receive {:DOWN, ^mon3, :process, ^zc3, {:disconnected, :killed}}
      refute_any_ref_event(50)
    end
  end

  describe "option validation and observed record TTL (C15)" do
    test "unknown and duplicate options are rejected before any D-Bus calls" do
      {bus, zc} = start_zeroconf()
      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 2}
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: 120}

      initial_trace = FakeDBus.trace(bus)

      # Misspelled / unknown keys across all public operations
      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Zeroconf.register_service(zc,
                 name: "Web",
                 type: "_http._tcp",
                 port: 4000,
                 subtype: "_admin"
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Zeroconf.register_alias(zc, "alias.local", {192, 168, 1, 50}, interfce_index: 4)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ownr}}} =
               Zeroconf.register_record(zc, rec, ownr: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Zeroconf.browse_services(zc, "_http._tcp", interfce_index: 4, into: self())

      assert_raise Error, fn ->
        Zeroconf.browse_services(zc, "_http._tcp", interfce_index: 4)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ownr}}} =
               Zeroconf.browse_service_types(zc, ownr: self(), into: self())

      assert_raise Error, fn ->
        Zeroconf.browse_service_types(zc, ownr: self())
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :deadline}}} =
               Zeroconf.browse_domains(zc, deadline: 100, into: self())

      assert_raise Error, fn ->
        Zeroconf.browse_domains(zc, deadline: 100)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Zeroconf.watch_record(zc, "host.local", :txt, interfce_index: 4, into: self())

      assert_raise Error, fn ->
        Zeroconf.watch_record(zc, "host.local", :txt, interfce_index: 4)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ownr}}} =
               Zeroconf.resolve_service(zc, inst, ownr: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Zeroconf.resolve_address(zc, {192, 168, 1, 50}, interfce_index: 4)

      assert_raise Error, fn ->
        Zeroconf.resolve_host(zc, "host.local", interfce_index: 4)
      end

      assert_raise Error, fn ->
        Zeroconf.query_record(zc, "host.local", :txt, interfce_index: 4)
      end

      # Duplicate option keys
      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :port}}} =
               Zeroconf.register_service(zc,
                 name: "Web",
                 type: "_http._tcp",
                 port: 4000,
                 port: 4001
               )

      assert {:error,
              %Error{reason: :invalid_option, detail: {:duplicate_option, :interface_index}}} =
               Zeroconf.register_alias(zc, "alias.local", {192, 168, 1, 50},
                 interface_index: 1,
                 interface_index: 2
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :domain}}} =
               Zeroconf.browse_services(zc, "_http._tcp",
                 domain: "local",
                 domain: "example",
                 into: self()
               )

      assert_raise Error, fn ->
        Zeroconf.browse_services(zc, "_http._tcp", domain: "local", domain: "example")
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :timeout}}} =
               Zeroconf.resolve_address(zc, {192, 168, 1, 50}, timeout: 100, timeout: 200)

      assert_raise Error, fn ->
        Zeroconf.resolve_host(zc, "host.local", family: :inet, family: :inet6)
      end

      assert_raise Error, fn ->
        Zeroconf.query_record(zc, "host.local", :txt, class: :in, class: :in)
      end

      # Zero D-Bus calls were issued for any of the rejected operations
      assert FakeDBus.trace(bus) == initial_trace
      assert FakeDBus.active_objects(bus) == %{}

      # Unknown and duplicate options on update_record also make zero D-Bus calls
      assert {:ok, ref} = Zeroconf.register_record(zc, rec)
      trace_after_register = FakeDBus.trace(bus)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :shared}}} =
               Zeroconf.update_record(zc, ref, <<3, "k=2">>, shared: true)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :ttl}}} =
               Zeroconf.update_record(zc, ref, <<3, "k=2">>, ttl: 60, ttl: 120)

      assert FakeDBus.trace(bus) == trace_after_register
      assert :ok = Zeroconf.cancel(zc, ref)
    end

    test "out-of-range TTL, oversized rdata, and zero RR type/class are rejected before D-Bus calls" do
      {bus, zc} = start_zeroconf()
      oversized_rdata = :binary.copy(<<0>>, 65_536)

      initial_trace = FakeDBus.trace(bus)

      # Invalid publication TTLs: 0, -1, 0x1_0000_0000, nil
      for bad_ttl <- [0, -1, 0x1_0000_0000, nil] do
        bad_rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: bad_ttl}

        assert {:error, %Error{reason: :invalid_option, detail: {:ttl, ^bad_ttl}}} =
                 Zeroconf.register_record(zc, bad_rec)

        assert {:error, %Error{reason: :invalid_option, detail: {:ttl, ^bad_ttl}}} =
                 Zeroconf.register_alias(zc, "alias.local", {192, 168, 1, 50}, ttl: bad_ttl)
      end

      # Oversized rdata
      oversized_rec = %Record{name: "host.local", type: :txt, rdata: oversized_rdata, ttl: 120}

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Zeroconf.register_record(zc, oversized_rec)

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Zeroconf.reconfirm_record(zc, oversized_rec)

      # Invalid RR type (0, > 65_535, non-portable atom) and RR class (0, > 65_535)
      for bad_type <- [0, 65_536, :hinfo] do
        bad_rec = %Record{name: "host.local", type: bad_type, rdata: <<1, 2>>, ttl: 120}

        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad_type}}} =
                 Zeroconf.register_record(zc, bad_rec)

        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad_type}}} =
                 Zeroconf.watch_record(zc, "host.local", bad_type, into: self())

        assert_raise Error, fn ->
          Zeroconf.watch_record(zc, "host.local", bad_type)
        end

        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad_type}}} =
                 Zeroconf.reconfirm_record(zc, bad_rec)

        assert_raise Error, fn ->
          Zeroconf.query_record(zc, "host.local", bad_type)
        end
      end

      for bad_class <- [0, 65_536, :ch] do
        bad_rec = %Record{
          name: "host.local",
          type: :txt,
          class: bad_class,
          rdata: <<1, 2>>,
          ttl: 120
        }

        assert {:error, %Error{reason: :invalid_option, detail: {:class, ^bad_class}}} =
                 Zeroconf.register_record(zc, bad_rec)

        assert {:error, %Error{reason: :invalid_option, detail: {:class, ^bad_class}}} =
                 Zeroconf.watch_record(zc, "host.local", :txt, class: bad_class, into: self())

        assert_raise Error, fn ->
          Zeroconf.watch_record(zc, "host.local", :txt, class: bad_class)
        end

        assert {:error, %Error{reason: :invalid_option, detail: {:class, ^bad_class}}} =
                 Zeroconf.reconfirm_record(zc, bad_rec)

        assert_raise Error, fn ->
          Zeroconf.query_record(zc, "host.local", :txt, class: bad_class)
        end
      end

      assert FakeDBus.trace(bus) == initial_trace
      assert FakeDBus.active_objects(bus) == %{}

      # update_record rejects invalid TTLs and oversized rdata before D-Bus calls
      valid_rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: 120}
      assert {:ok, ref} = Zeroconf.register_record(zc, valid_rec)
      trace_after_register = FakeDBus.trace(bus)

      for bad_ttl <- [0, -1, 0x1_0000_0000, nil] do
        assert {:error, %Error{reason: :invalid_option, detail: {:ttl, ^bad_ttl}}} =
                 Zeroconf.update_record(zc, ref, <<3, "k=2">>, ttl: bad_ttl)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Zeroconf.update_record(zc, ref, oversized_rdata, ttl: 60)

      assert FakeDBus.trace(bus) == trace_after_register
      assert :ok = Zeroconf.cancel(zc, ref)

      # Direct Zeroconf.Avahi backend callbacks enforce the same portable ranges
      {:ok, backend_state} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus], watch_daemon: false)

      trace_before_direct = FakeDBus.trace(bus)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0x1_0000_0000}},
              ^backend_state} =
               Zeroconf.Avahi.register_alias(
                 "alias.local",
                 {192, 168, 1, 50},
                 [ttl: 0x1_0000_0000],
                 backend_state
               )

      assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ip}, ^backend_state} =
               Zeroconf.Avahi.register_alias("alias.local", :bad_ip, [], backend_state)

      assert {:error, %Error{reason: :invalid_option, detail: {:shared, :yes}}, ^backend_state} =
               Zeroconf.Avahi.register_alias(
                 "alias.local",
                 {192, 168, 1, 50},
                 [shared: :yes],
                 backend_state
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0x1_0000_0000}},
              ^backend_state} =
               Zeroconf.Avahi.register_record(
                 %Record{name: "host.local", type: :txt, rdata: <<1, 2>>, ttl: 0x1_0000_0000},
                 [],
                 backend_state
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}},
              ^backend_state} =
               Zeroconf.Avahi.register_record(oversized_rec, [], backend_state)

      assert {:error, %Error{reason: :invalid_option, detail: {:type, 0}}, ^backend_state} =
               Zeroconf.Avahi.register_record(
                 %Record{name: "host.local", type: 0, rdata: <<1, 2>>, ttl: 120},
                 [],
                 backend_state
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:class, 0}}, ^backend_state} =
               Zeroconf.Avahi.watch_record("host.local", :txt, [class: 0], backend_state)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0x1_0000_0000}},
              ^backend_state} =
               Zeroconf.Avahi.update_record(1, <<1, 2>>, [ttl: 0x1_0000_0000], backend_state)

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}},
              ^backend_state} =
               Zeroconf.Avahi.update_record(1, oversized_rdata, [ttl: 60], backend_state)

      assert FakeDBus.trace(bus) == trace_before_direct
      :ok = Zeroconf.Avahi.terminate(:normal, backend_state)
    end

    test "observed records from watch_record and query_record report ttl: nil and drop wire code 0" do
      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.record_browser_interface()} => [
                {:signals,
                 [
                   {"ItemNew", [2, 0, "query.local", 1, 16, [3, ?q, ?=, ?1], 4]},
                   {"AllForNow", []}
                 ]}
              ]
            }
          ]
        )

      # query_record reports ttl: nil
      assert [
               %Record{
                 name: "query.local",
                 type: :txt,
                 class: :in,
                 rdata: <<3, "q=1">>,
                 ttl: nil,
                 interface_index: 2
               } = queried
             ] =
               zc
               |> Zeroconf.query_record("query.local", :txt, timeout: 100)
               |> Enum.take(1)

      # Observed ttl: nil is accepted by reconfirm_record (returns :unsupported on Avahi)
      # and rejected by register_record (publication requires positive TTL).
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(zc, queried)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, nil}}} =
               Zeroconf.register_record(zc, queried)

      # watch_record reports ttl: nil on both ItemNew and ItemRemove, and ignores wire type/class 0
      assert {:ok, ref} = Zeroconf.watch_record(zc, "watch.local", :txt, into: self())
      r_path = path_for(FakeDBus.active_objects(bus), Messages.record_browser_interface())

      FakeDBus.emit_signal(
        bus,
        r_path,
        Messages.record_browser_interface(),
        "ItemNew",
        [2, 0, "watch.local", 1, 0, [3, ?b, ?=, ?0], 4]
      )

      FakeDBus.emit_signal(
        bus,
        r_path,
        Messages.record_browser_interface(),
        "ItemNew",
        [2, 0, "watch.local", 0, 16, [3, ?b, ?=, ?0], 4]
      )

      FakeDBus.emit_signal(
        bus,
        r_path,
        Messages.record_browser_interface(),
        "ItemNew",
        [2, 0, "watch.local", 1, 16, [3, ?w, ?=, ?1], 4]
      )

      FakeDBus.emit_signal(
        bus,
        r_path,
        Messages.record_browser_interface(),
        "ItemRemove",
        [2, 0, "watch.local", 1, 16, [3, ?w, ?=, ?1], 4]
      )

      assert_receive {^ref,
                      {:record_added,
                       %Record{
                         name: "watch.local",
                         type: :txt,
                         class: :in,
                         rdata: <<3, "w=1">>,
                         ttl: nil,
                         interface_index: 2
                       }}}

      assert_receive {^ref,
                      {:record_removed,
                       %Record{
                         name: "watch.local",
                         type: :txt,
                         class: :in,
                         rdata: <<3, "w=1">>,
                         ttl: nil,
                         interface_index: 2
                       }}}

      refute_received {^ref, _}

      assert :ok = Zeroconf.cancel(zc, ref)
    end

    test "unknown and duplicate keys inside backend_opts are rejected cleanly without connecting" do
      Process.flag(:trap_exit, true)
      {:ok, bus} = FakeDBus.start_link()

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :call_timout}}} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [dbus: FakeDBus, dbus_opts: [bus: bus], call_timout: 100]
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :extra}}} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [dbus: FakeDBus, dbus_opts: [bus: bus], extra: true]
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :call_timeout}}} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [
                   dbus: FakeDBus,
                   dbus_opts: [bus: bus],
                   call_timeout: 100,
                   call_timeout: 200
                 ]
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :watch_daemon}}} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [
                   dbus: FakeDBus,
                   dbus_opts: [bus: bus],
                   watch_daemon: true,
                   watch_daemon: false
                 ]
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:dbus, true}}} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [dbus: true]
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:call_timeout, 0x1_0000_0000}}} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [
                   dbus: FakeDBus,
                   dbus_opts: [bus: bus],
                   call_timeout: 0x1_0000_0000
                 ]
               )

      # None of the invalid backend_opts opened a D-Bus connection
      assert FakeDBus.trace(bus) == []

      # All legitimate Avahi init options still succeed together
      assert {:ok, zc} =
               Zeroconf.start_link(
                 backend: Zeroconf.Avahi,
                 backend_opts: [
                   dbus: FakeDBus,
                   dbus_opts: [bus: bus],
                   call_timeout: 2_000,
                   max_retries: 3,
                   watch_daemon: false
                 ]
               )

      GenServer.stop(zc)
    end
  end

  describe "RecordBrowser-based watch_host and all-address resolution (A9)" do
    test "dual-stack :any enumerates union of IPv4 and IPv6, preserves interface_index, ignores malformed rdata, and gates :all_for_now on both browsers" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      iface = Messages.record_browser_interface()

      assert {:ok, ref} = Zeroconf.Server.watch_host(zc, "dual.local", family: :any)

      trace = FakeDBus.trace(bus)
      refute Enum.any?(trace, &match?({:call, %{member: "HostNameResolverPrepare"}}, &1))

      prepares =
        for {:call, %{member: "RecordBrowserPrepare", args: args}} <- trace, do: args

      assert prepares == [
               [-1, -1, "dual.local", 1, 1, 0],
               [-1, -1, "dual.local", 1, 28, 0]
             ]

      [path_a, path_aaaa] = FakeDBus.active_objects(bus) |> Map.keys() |> Enum.sort()

      # Malformed rdata lengths are safely ignored without interrupting valid records.
      FakeDBus.emit_signal(bus, path_a, iface, "ItemNew", [
        3,
        0,
        "dual.local",
        1,
        1,
        [10, 0, 1],
        4
      ])

      FakeDBus.emit_signal(
        bus,
        path_a,
        iface,
        "ItemNew",
        [3, 0, "dual.local", 1, 1, List.duplicate(1, 16), 4]
      )

      FakeDBus.emit_signal(
        bus,
        path_aaaa,
        iface,
        "ItemNew",
        [3, 1, "dual.local", 1, 28, [192, 168, 1, 1], 4]
      )

      # Emit IPv4 address + CacheExhausted + AllForNow on A browser first.
      FakeDBus.emit_signal(
        bus,
        path_a,
        iface,
        "ItemNew",
        [3, 0, "dual.local", 1, 1, [172, 20, 0, 10], 4]
      )

      FakeDBus.emit_signal(bus, path_a, iface, "CacheExhausted", [])
      FakeDBus.emit_signal(bus, path_a, iface, "AllForNow", [])

      assert_receive {^ref, {:address_added, {172, 20, 0, 10}, 3}}
      # None of the malformed ItemNew payloads above produced an event, and
      # :all_for_now must wait until the AAAA browser also finishes.
      refute_received {^ref, {:address_added, _, _}}
      refute_receive {^ref, :all_for_now}, 30

      # Emit IPv6 address (with interface -1 -> 0) and AllForNow on AAAA browser.
      ip6_bytes = [0xFD, 0x00, 0x0A, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]

      FakeDBus.emit_signal(bus, path_aaaa, iface, "ItemNew", [
        3,
        1,
        "dual.local",
        1,
        28,
        ip6_bytes,
        4
      ])

      FakeDBus.emit_signal(
        bus,
        path_aaaa,
        iface,
        "ItemNew",
        [-1, 1, "dual.local", 1, 28, [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1], 4]
      )

      FakeDBus.emit_signal(bus, path_aaaa, iface, "CacheExhausted", [])
      FakeDBus.emit_signal(bus, path_aaaa, iface, "AllForNow", [])

      assert_receive {^ref, {:address_added, {0xFD00, 0x0A10, 0, 0, 0, 0, 0, 2}, 3}}

      assert_receive {^ref, {:address_added, {0xFE80, 0, 0, 0, 0, 0, 0, 1}, 0}}
      assert_receive {^ref, :all_for_now}

      # Duplicate AllForNow on a child does not re-emit :all_for_now.
      FakeDBus.emit_signal(bus, path_a, iface, "AllForNow", [])
      refute_receive {^ref, :all_for_now}, 20

      # ItemRemove preserves interface_index for both IPv4 and IPv6 and ignores malformed rdata.
      FakeDBus.emit_signal(bus, path_a, iface, "ItemRemove", [
        3,
        0,
        "dual.local",
        1,
        1,
        [10, 0, 1],
        4
      ])

      FakeDBus.emit_signal(
        bus,
        path_a,
        iface,
        "ItemRemove",
        [3, 0, "dual.local", 1, 1, [172, 20, 0, 10], 4]
      )

      FakeDBus.emit_signal(
        bus,
        path_aaaa,
        iface,
        "ItemRemove",
        [3, 1, "dual.local", 1, 28, ip6_bytes, 4]
      )

      assert_receive {^ref, {:address_removed, {172, 20, 0, 10}, 3}}

      assert_receive {^ref, {:address_removed, {0xFD00, 0x0A10, 0, 0, 0, 0, 0, 2}, 3}}
      refute_received {^ref, {:address_added, _, _}}
      refute_received {^ref, {:address_removed, _, _}}

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "multiple A and AAAA records on one interface are all returned by resolve_host/3 and resolve_service/3" do
      ip4_a = {192, 168, 10, 1}
      ip4_b = {192, 168, 10, 2}
      ip6_a = {0xFD00, 0, 0, 0, 0, 0, 0, 1}
      ip6_b = {0xFD00, 0, 0, 0, 0, 0, 0, 2}

      ip6_a_bytes = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
      ip6_b_bytes = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]

      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.record_browser_interface()} => [
                # resolve_host(family: :any) -> A then AAAA
                {:signals,
                 [
                   {"ItemNew", [2, 0, "multi.local", 1, 1, [192, 168, 10, 1], 4]},
                   {"ItemNew", [2, 0, "multi.local", 1, 1, [192, 168, 10, 2], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals,
                 [
                   {"ItemNew", [2, 1, "multi.local", 1, 28, ip6_a_bytes, 4]},
                   {"ItemNew", [2, 1, "multi.local", 1, 28, ip6_b_bytes, 4]},
                   {"AllForNow", []}
                 ]},
                # resolve_service(family: :any) -> A then AAAA
                {:signals,
                 [
                   {"ItemNew", [2, 0, "multi.local", 1, 1, [192, 168, 10, 1], 4]},
                   {"ItemNew", [2, 0, "multi.local", 1, 1, [192, 168, 10, 2], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals,
                 [
                   {"ItemNew", [2, 1, "multi.local", 1, 28, ip6_a_bytes, 4]},
                   {"ItemNew", [2, 1, "multi.local", 1, 28, ip6_b_bytes, 4]},
                   {"AllForNow", []}
                 ]}
              ],
              {:on_start, Messages.service_resolver_interface()} => [
                {:signals,
                 [
                   {"Found",
                    [2, 0, "Multi", "_http._tcp", "local", "multi.local", 0, "", 8080, [], 4]}
                 ]}
              ]
            }
          ]
        )

      avahi_server = :sys.get_state(zc).backend_state.server

      ips = Zeroconf.resolve_host(zc, "multi.local", family: :any, timeout: 40) |> Enum.to_list()
      assert MapSet.new(ips) == MapSet.new([ip4_a, ip4_b, ip6_a, ip6_b])
      assert_clean_server_state(bus, zc, avahi_server)

      inst = %Instance{name: "Multi", type: "_http._tcp", domain: "local", interface_index: 2}
      assert {:ok, %Service{} = svc} = Zeroconf.resolve_service(zc, inst, timeout: 40)
      svc_ips = Enum.to_list(svc.addresses)
      assert MapSet.new(svc_ips) == MapSet.new([ip4_a, ip4_b, ip6_a, ip6_b])
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "family: :inet opens only an A RecordBrowser and family: :inet6 opens only an AAAA RecordBrowser" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      iface = Messages.record_browser_interface()

      assert {:ok, ref4} =
               Zeroconf.Server.watch_host(zc, "v4.local", family: :inet, interface_index: 5)

      assert map_size(FakeDBus.active_objects(bus)) == 1
      [path4] = Map.keys(FakeDBus.active_objects(bus))

      assert Enum.any?(FakeDBus.trace(bus), fn
               {:call, %{member: "RecordBrowserPrepare", args: [5, -1, "v4.local", 1, 1, 0]}} ->
                 true

               _ ->
                 false
             end)

      refute Enum.any?(FakeDBus.trace(bus), fn
               {:call, %{member: "RecordBrowserPrepare", args: [_, _, "v4.local", 1, 28, _]}} ->
                 true

               _ ->
                 false
             end)

      FakeDBus.emit_signal(bus, path4, iface, "ItemNew", [
        5,
        0,
        "v4.local",
        1,
        1,
        [10, 0, 0, 1],
        4
      ])

      FakeDBus.emit_signal(bus, path4, iface, "AllForNow", [])

      assert_receive {^ref4, {:address_added, {10, 0, 0, 1}, 5}}
      assert_receive {^ref4, :all_for_now}
      assert :ok = Zeroconf.cancel(zc, ref4)
      assert_clean_server_state(bus, zc, avahi_server)

      assert {:ok, ref6} =
               Zeroconf.Server.watch_host(zc, "v6.local", family: :inet6, interface_index: 6)

      assert map_size(FakeDBus.active_objects(bus)) == 1
      [path6] = Map.keys(FakeDBus.active_objects(bus))

      assert Enum.any?(FakeDBus.trace(bus), fn
               {:call, %{member: "RecordBrowserPrepare", args: [6, -1, "v6.local", 1, 28, 0]}} ->
                 true

               _ ->
                 false
             end)

      refute Enum.any?(FakeDBus.trace(bus), fn
               {:call, %{member: "RecordBrowserPrepare", args: [_, _, "v6.local", 1, 1, _]}} ->
                 true

               _ ->
                 false
             end)

      FakeDBus.emit_signal(
        bus,
        path6,
        iface,
        "ItemNew",
        [6, 1, "v6.local", 1, 28, [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9], 4]
      )

      FakeDBus.emit_signal(bus, path6, iface, "AllForNow", [])

      assert_receive {^ref6, {:address_added, {0xFD00, 0, 0, 0, 0, 0, 0, 9}, 6}}
      assert_receive {^ref6, :all_for_now}
      assert :ok = Zeroconf.cancel(zc, ref6)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "partial startup failure on :any frees already-opened sibling browser with zero leaks" do
      # 1. First (A) succeeds, second (AAAA) fails in RecordBrowserPrepare.
      {bus1, zc1} = start_zeroconf()
      avahi_server1 = :sys.get_state(zc1).backend_state.server

      FakeDBus.set_script(bus1, "RecordBrowserPrepare", [
        {:callback, fn _call, st -> allocate_record_browser(st) end},
        {:reply,
         {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "aaaa prepare failed"}}}}
      ])

      assert {:error, %Error{reason: :daemon_error}} =
               Zeroconf.Server.watch_host(zc1, "partial.local", family: :any)

      assert_clean_server_state(bus1, zc1, avahi_server1)
      assert count_free_calls(bus1) == 1

      # 2. First (A) fails while second (AAAA) is queued: second is cancelled/freed cleanly.
      {bus2, zc2} = start_zeroconf()
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      FakeDBus.set_script(bus2, "RecordBrowserPrepare", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "a prepare failed"}}}}
      ])

      assert {:error, %Error{reason: :daemon_error}} =
               Zeroconf.Server.watch_host(zc2, "first-fail.local", family: :any)

      assert_clean_server_state(bus2, zc2, avahi_server2)

      # 3. First (A) succeeds, second (AAAA) fails in Start(): both cleaned up.
      {bus3, zc3} = start_zeroconf()
      avahi_server3 = :sys.get_state(zc3).backend_state.server

      FakeDBus.set_script(bus3, "Start", [
        {:reply, {:ok, []}},
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "aaaa start failed"}}}}
      ])

      assert {:error, %Error{reason: :daemon_error}} =
               Zeroconf.Server.watch_host(zc3, "start-fail.local", family: :any)

      assert_clean_server_state(bus3, zc3, avahi_server3)
      assert count_free_calls(bus3) == 2
    end

    test "partial startup timeout or caller death during second RecordBrowserPrepare frees both browsers cleanly" do
      parent = self()

      # 1. Timeout while AAAA RecordBrowserPrepare is blocked after A already succeeded.
      {bus1, zc1} = start_zeroconf(backend_opts: [call_timeout: 50])
      avahi_server1 = :sys.get_state(zc1).backend_state.server

      FakeDBus.set_script(bus1, "RecordBrowserPrepare", [
        {:callback, fn _call, st -> allocate_record_browser(st) end},
        {:callback,
         fn _call, st ->
           send(parent, {:aaaa_prepare_blocked, self()})

           receive do
             :continue -> :ok
           end

           allocate_record_browser(st)
         end}
      ])

      caller1 =
        Task.async(fn ->
          res = Zeroconf.Server.watch_host(zc1, "slow-aaaa.local", family: :any)
          send(parent, {:caller1_done, res})

          receive do
            {ref, _} = stray when is_reference(ref) -> send(parent, {:stray, stray})
            :stop -> :ok
          end
        end)

      assert_receive {:aaaa_prepare_blocked, bus_pid1}
      assert_receive {:caller1_done, {:error, %Error{reason: :timeout}}}, 500
      send(bus_pid1, :continue)

      assert_clean_server_state(bus1, zc1, avahi_server1)
      assert count_free_calls(bus1) == 2
      send(caller1.pid, :stop)
      Task.await(caller1, 1_000)
      refute_receive {:stray, _}, 30

      # 2. Caller dies while AAAA RecordBrowserPrepare is blocked after A already succeeded.
      {bus2, zc2} = start_zeroconf()
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      FakeDBus.set_script(bus2, "RecordBrowserPrepare", [
        {:callback, fn _call, st -> allocate_record_browser(st) end},
        {:callback,
         fn _call, st ->
           send(parent, {:aaaa_prepare_blocked_2, self()})

           receive do
             :continue -> :ok
           end

           allocate_record_browser(st)
         end}
      ])

      caller2 =
        spawn(fn ->
          Zeroconf.Server.watch_host(zc2, "caller-dies.local", family: :any)
        end)

      assert_receive {:aaaa_prepare_blocked_2, bus_pid2}
      Process.exit(caller2, :kill)
      wait_until(fn -> :sys.get_state(zc2).pending == %{} end)
      send(bus_pid2, :continue)

      assert_clean_server_state(bus2, zc2, avahi_server2)
      assert count_free_calls(bus2) == 2
    end

    test "early events from first child before second child starts are buffered, and early failure aborts cleanly" do
      iface = Messages.record_browser_interface()

      # 1. A emits ItemNew + AllForNow before AAAA replies.
      {:ok, bus1} = FakeDBus.start_link()

      {:ok, bs1} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus1], watch_daemon: false)

      # Suspend Avahi.Server so we can drive exact message ordering deterministically.
      :sys.suspend(bs1.server)

      {:pending, pub_tok, bs1} =
        Zeroconf.Avahi.watch_host("buffered.local", [family: :any], bs1)

      [tok_a, tok_aaaa] =
        bs1.pending_child_tokens
        |> Enum.sort_by(fn {tok, _} ->
          {:host_watch, hw} = bs1.pending[pub_tok].kind
          hw.pending_children[tok]
        end)
        |> Enum.map(&elem(&1, 0))

      # First child starts (handle_id 10).
      assert {:ok, [], bs1} =
               Zeroconf.Avahi.handle_info({:avahi_pending_reply, tok_a, {:ok, 10}}, bs1)

      # Early ItemNew and AllForNow arrive for handle 10 before AAAA finishes starting.
      assert {:ok, [], bs1} =
               Zeroconf.Avahi.handle_info(
                 {:avahi_event, 10,
                  {:item_new,
                   %{
                     interface: 2,
                     protocol: 0,
                     name: "buffered.local",
                     class: 1,
                     type: 1,
                     rdata: <<10, 0, 0, 5>>,
                     flags: 4
                   }}},
                 bs1
               )

      assert {:ok, [], bs1} =
               Zeroconf.Avahi.handle_info({:avahi_event, 10, :all_for_now}, bs1)

      # Second child starts (handle_id 11): emits pending_reply FIRST, then buffered address_added,
      # and still holds :all_for_now until handle 11 reports :all_for_now.
      assert {:ok,
              [
                {:pending_reply, ^pub_tok, {:handle, 10}},
                {:event, 10, {:address_added, {10, 0, 0, 5}, 2}}
              ], bs1} =
               Zeroconf.Avahi.handle_info({:avahi_pending_reply, tok_aaaa, {:ok, 11}}, bs1)

      assert {:ok, [{:event, 10, :all_for_now}], bs1} =
               Zeroconf.Avahi.handle_info({:avahi_event, 11, :all_for_now}, bs1)

      :sys.resume(bs1.server)
      :ok = Zeroconf.Avahi.terminate(:normal, bs1)

      # 1b. Deterministic early Failure on first child before second child starts aborts pending watch.
      {:ok, bus1b} = FakeDBus.start_link()

      {:ok, bs1b} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus1b], watch_daemon: false)

      :sys.suspend(bs1b.server)

      {:pending, pub_tok_b, bs1b} =
        Zeroconf.Avahi.watch_host("early-fail-direct.local", [family: :any], bs1b)

      [tok_a_b, _tok_aaaa_b] =
        bs1b.pending_child_tokens
        |> Enum.sort_by(fn {tok, _} ->
          {:host_watch, hw} = bs1b.pending[pub_tok_b].kind
          hw.pending_children[tok]
        end)
        |> Enum.map(&elem(&1, 0))

      assert {:ok, [], bs1b} =
               Zeroconf.Avahi.handle_info({:avahi_pending_reply, tok_a_b, {:ok, 20}}, bs1b)

      assert {:ok,
              [
                {:pending_reply, ^pub_tok_b,
                 {:error, %Error{reason: :daemon_error, detail: "boom"}}}
              ], bs1b} =
               Zeroconf.Avahi.handle_info(
                 {:avahi_event, 20, {:error, {:avahi_failure, "boom"}}},
                 bs1b
               )

      assert bs1b.pending == %{}
      assert bs1b.pending_child_tokens == %{}
      assert bs1b.pending_host_handles == %{}
      :sys.resume(bs1b.server)
      :ok = Zeroconf.Avahi.terminate(:normal, bs1b)

      # 2. End-to-end: first child emits Failure during Start() while second child prepares.
      {bus2, zc2} = start_zeroconf()
      avahi_server2 = :sys.get_state(zc2).backend_state.server
      parent = self()

      FakeDBus.set_script(bus2, "RecordBrowserPrepare", [
        {:callback, fn _call, st -> allocate_record_browser(st) end},
        {:callback,
         fn _call, st ->
           send(parent, {:second_prepare_entered, self()})

           receive do
             :continue -> :ok
           end

           allocate_record_browser(st)
         end}
      ])

      FakeDBus.set_script(bus2, {:on_start, iface}, [
        {:signals, [{"Failure", ["early child failure"]}]}
      ])

      task =
        Task.async(fn ->
          Zeroconf.Server.watch_host(zc2, "early-fail.local", family: :any, owner: parent)
        end)

      assert_receive {:second_prepare_entered, bus_pid}
      send(bus_pid, :continue)

      # Either A's early Failure arrives during startup or immediately after activation;
      # either way both browsers end up retired with zero leaks.
      case Task.await(task, 1_000) do
        {:error, %Error{reason: :daemon_error, detail: "early child failure"}} ->
          :ok

        {:ok, ref} ->
          assert_receive {^ref,
                          {:error, %Error{reason: :daemon_error, detail: "early child failure"}}}
      end

      assert_clean_server_state(bus2, zc2, avahi_server2)
    end

    test "owner death and terminal failure on either child retire both browsers cleanly" do
      iface = Messages.record_browser_interface()

      # 1. Owner death frees BOTH A and AAAA browsers.
      {bus1, zc1} = start_zeroconf()
      avahi_server1 = :sys.get_state(zc1).backend_state.server
      parent = self()

      owner =
        spawn(fn ->
          {:ok, ref} = Zeroconf.Server.watch_host(zc1, "owner-die.local", family: :any)
          send(parent, {:started, ref})

          receive do
            :die -> :ok
          end
        end)

      assert_receive {:started, _ref}
      assert map_size(FakeDBus.active_objects(bus1)) == 2

      send(owner, :die)
      wait_until(fn -> FakeDBus.active_objects(bus1) == %{} end)
      assert_clean_server_state(bus1, zc1, avahi_server1)

      # 2. Terminal Failure on the SECOND (AAAA) browser retires the FIRST (A) browser too
      #    and emits a single terminal error event; late signals on A are ignored.
      {bus2, zc2} = start_zeroconf()
      avahi_server2 = :sys.get_state(zc2).backend_state.server

      assert {:ok, ref} = Zeroconf.Server.watch_host(zc2, "fail-second.local", family: :any)
      [path_a, path_aaaa] = FakeDBus.active_objects(bus2) |> Map.keys() |> Enum.sort()

      FakeDBus.emit_signal(bus2, path_aaaa, iface, "Failure", ["aaaa failed"])

      assert_receive {^ref, {:error, %Error{reason: :daemon_error, detail: "aaaa failed"}}}

      # Late signal on sibling A is dropped; no second error or address event.
      FakeDBus.emit_signal(
        bus2,
        path_a,
        iface,
        "ItemNew",
        [2, 0, "fail-second.local", 1, 1, [10, 0, 0, 1], 4]
      )

      FakeDBus.emit_signal(bus2, path_a, iface, "Failure", ["late sibling failure"])
      refute_receive {^ref, _}, 40

      assert_clean_server_state(bus2, zc2, avahi_server2)
      assert {:error, :not_found} = Zeroconf.cancel(zc2, ref)
    end

    test "cancelling a dual-stack :any watch returns immediately without accumulating per-child Free() waits" do
      {bus, zc} = start_zeroconf(backend_opts: [call_timeout: 500])
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref} = Zeroconf.Server.watch_host(zc, "slow-free.local", family: :any)
      assert map_size(FakeDBus.active_objects(bus)) == 2

      slow_free = fn %{path: path}, st ->
        Process.sleep(150)
        {{:ok, []}, %{st | objects: Map.delete(st.objects, path)}}
      end

      FakeDBus.set_script(bus, "Free", [{:callback, slow_free}, {:callback, slow_free}])

      t0 = System.monotonic_time(:millisecond)
      assert :ok = Zeroconf.cancel(zc, ref)
      elapsed = System.monotonic_time(:millisecond) - t0

      # Combined Free() time is ~300ms, yet Zeroconf.cancel/2 returns immediately via cancel_async.
      assert elapsed < 100
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)

      # Both RecordBrowsers finish freeing cleanly on Avahi.Server with zero leaked objects or matches.
      assert_clean_server_state(bus, zc, avahi_server)
      assert count_free_calls(bus) == 2
    end
  end

  describe "dual-stack protocol event coalescing (A12)" do
    test "browse_services coalesces IPv4 and IPv6 add/remove on one interface and handles duplicates idempotently" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      iface = Messages.service_browser_interface()

      assert {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      s_path = path_for(FakeDBus.active_objects(bus), iface)

      expected = %Instance{
        name: "Printer",
        type: "_http._tcp",
        domain: "local",
        interface_index: 2
      }

      # Unknown remove before any add is a safe no-op.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        0,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_removed, _}}, 20

      # add-v4 -> emits :service_added once.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [
        2,
        0,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      assert_receive {^ref, {:service_added, ^expected}}

      # Duplicate add-v4 and dual-stack add-v6 are idempotent and emit nothing.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [
        2,
        0,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [
        2,
        1,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_added, _}}, 20

      # remove-v4 while v6 still exists emits nothing; duplicate remove-v4 is also a no-op.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        0,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        0,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_removed, _}}, 20

      # Final remove-v6 emits :service_removed once and cleans up tracking state.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        1,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      assert_receive {^ref, {:service_removed, ^expected}}

      # Duplicate remove-v6 after full removal is a safe no-op.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        1,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_removed, _}}, 20
      assert :sys.get_state(zc).backend_state.tracked_items == %{}

      # Re-appearing on IPv6 after full removal emits a fresh :service_added.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [
        2,
        1,
        "Printer",
        "_http._tcp",
        "local",
        4
      ])

      assert_receive {^ref, {:service_added, ^expected}}

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "browse_services tracks independent interfaces separately" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      iface = Messages.service_browser_interface()

      assert {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      s_path = path_for(FakeDBus.active_objects(bus), iface)

      inst2 = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 2}
      inst3 = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 3}

      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [2, 0, "Web", "_http._tcp", "local", 4])
      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [2, 1, "Web", "_http._tcp", "local", 4])
      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [3, 0, "Web", "_http._tcp", "local", 4])
      FakeDBus.emit_signal(bus, s_path, iface, "ItemNew", [3, 1, "Web", "_http._tcp", "local", 4])

      assert_receive {^ref, {:service_added, ^inst2}}
      assert_receive {^ref, {:service_added, ^inst3}}
      refute_receive {^ref, {:service_added, _}}, 20

      # Removing both protocols on interface 2 removes only interface 2; interface 3 stays live.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        0,
        "Web",
        "_http._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_removed, _}}, 20

      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        2,
        1,
        "Web",
        "_http._tcp",
        "local",
        4
      ])

      assert_receive {^ref, {:service_removed, ^inst2}}
      refute_receive {^ref, {:service_removed, ^inst3}}, 20

      # Removing v4 on interface 3 keeps interface 3 live until v6 is removed.
      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        3,
        0,
        "Web",
        "_http._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_removed, ^inst3}}, 20

      FakeDBus.emit_signal(bus, s_path, iface, "ItemRemove", [
        3,
        1,
        "Web",
        "_http._tcp",
        "local",
        4
      ])

      assert_receive {^ref, {:service_removed, ^inst3}}
      refute_receive {^ref, _}, 20

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "browse_service_types, browse_domains, watch_record, and watch_host coalesce duplicate protocol signals" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, t_ref} = Zeroconf.browse_service_types(zc, into: self())
      assert {:ok, d_ref} = Zeroconf.browse_domains(zc, type: :browse, into: self())
      assert {:ok, r_ref} = Zeroconf.watch_record(zc, "host.local", :txt, into: self())
      assert {:ok, h_ref} = Zeroconf.Server.watch_host(zc, "host.local", family: :any)

      objs = FakeDBus.active_objects(bus)
      t_iface = Messages.service_type_browser_interface()
      d_iface = Messages.domain_browser_interface()
      r_iface = Messages.record_browser_interface()

      t_path = path_for(objs, t_iface)
      d_path = path_for(objs, d_iface)

      [r_path, h_path_a, h_path_aaaa] =
        objs
        |> Enum.filter(fn {_p, obj} -> obj.interface == r_iface end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      # 1. browse_service_types: coalesces v4/v6 on interface 2, preserves interface 3 independently.
      FakeDBus.emit_signal(bus, t_path, t_iface, "ItemNew", [2, 0, "_ssh._tcp", "local", 4])
      FakeDBus.emit_signal(bus, t_path, t_iface, "ItemNew", [2, 1, "_ssh._tcp", "local", 4])
      FakeDBus.emit_signal(bus, t_path, t_iface, "ItemNew", [3, 0, "_ssh._tcp", "local", 4])

      assert_receive {^t_ref, {:service_type_added, "_ssh._tcp", "local", 2}}
      assert_receive {^t_ref, {:service_type_added, "_ssh._tcp", "local", 3}}
      refute_receive {^t_ref, {:service_type_added, _, _, _}}, 20

      FakeDBus.emit_signal(bus, t_path, t_iface, "ItemRemove", [2, 0, "_ssh._tcp", "local", 4])
      refute_receive {^t_ref, {:service_type_removed, _, _, _}}, 20

      FakeDBus.emit_signal(bus, t_path, t_iface, "ItemRemove", [2, 1, "_ssh._tcp", "local", 4])
      assert_receive {^t_ref, {:service_type_removed, "_ssh._tcp", "local", 2}}
      refute_receive {^t_ref, {:service_type_removed, "_ssh._tcp", "local", 3}}, 20

      # 2. browse_domains: coalesces v4/v6 on interface 2, preserves interface 3 independently.
      FakeDBus.emit_signal(bus, d_path, d_iface, "ItemNew", [2, 0, "example.local", 4])
      FakeDBus.emit_signal(bus, d_path, d_iface, "ItemNew", [2, 1, "example.local", 4])
      FakeDBus.emit_signal(bus, d_path, d_iface, "ItemNew", [3, 1, "example.local", 4])

      assert_receive {^d_ref, {:domain_added, "example.local", 2}}
      assert_receive {^d_ref, {:domain_added, "example.local", 3}}
      refute_receive {^d_ref, {:domain_added, _, _}}, 20

      FakeDBus.emit_signal(bus, d_path, d_iface, "ItemRemove", [2, 1, "example.local", 4])
      refute_receive {^d_ref, {:domain_removed, _, _}}, 20

      FakeDBus.emit_signal(bus, d_path, d_iface, "ItemRemove", [2, 0, "example.local", 4])
      assert_receive {^d_ref, {:domain_removed, "example.local", 2}}
      refute_receive {^d_ref, {:domain_removed, "example.local", 3}}, 20

      # 3. watch_record: coalesces v4/v6 for identical %Record{}, preserves interface 3 independently.
      rec2 = %Record{
        name: "host.local",
        type: :txt,
        class: :in,
        rdata: <<3, "a=1">>,
        ttl: nil,
        interface_index: 2
      }

      rec3 = %{rec2 | interface_index: 3}

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?1],
        4
      ])

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemNew", [
        2,
        1,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?1],
        4
      ])

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemNew", [
        3,
        0,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?1],
        4
      ])

      assert_receive {^r_ref, {:record_added, ^rec2}}
      assert_receive {^r_ref, {:record_added, ^rec3}}
      refute_receive {^r_ref, {:record_added, _}}, 20

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemRemove", [
        2,
        0,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?1],
        4
      ])

      refute_receive {^r_ref, {:record_removed, _}}, 20

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemRemove", [
        2,
        1,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?1],
        4
      ])

      assert_receive {^r_ref, {:record_removed, ^rec2}}
      refute_receive {^r_ref, {:record_removed, ^rec3}}, 20

      # 4. watch_host: coalesces v4/v6 transport signals for both A and AAAA RecordBrowsers.
      ip4 = {192, 168, 1, 50}
      ip6 = {0xFD00, 0, 0, 0, 0, 0, 0, 1}
      ip6_bytes = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]

      FakeDBus.emit_signal(bus, h_path_a, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        1,
        [192, 168, 1, 50],
        4
      ])

      FakeDBus.emit_signal(bus, h_path_a, r_iface, "ItemNew", [
        2,
        1,
        "host.local",
        1,
        1,
        [192, 168, 1, 50],
        4
      ])

      FakeDBus.emit_signal(bus, h_path_aaaa, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        28,
        ip6_bytes,
        4
      ])

      FakeDBus.emit_signal(bus, h_path_aaaa, r_iface, "ItemNew", [
        2,
        1,
        "host.local",
        1,
        28,
        ip6_bytes,
        4
      ])

      assert_receive {^h_ref, {:address_added, ^ip4, 2}}
      assert_receive {^h_ref, {:address_added, ^ip6, 2}}
      refute_receive {^h_ref, {:address_added, _, _}}, 20

      FakeDBus.emit_signal(bus, h_path_a, r_iface, "ItemRemove", [
        2,
        0,
        "host.local",
        1,
        1,
        [192, 168, 1, 50],
        4
      ])

      FakeDBus.emit_signal(bus, h_path_aaaa, r_iface, "ItemRemove", [
        2,
        1,
        "host.local",
        1,
        28,
        ip6_bytes,
        4
      ])

      refute_receive {^h_ref, {:address_removed, _, _}}, 20

      FakeDBus.emit_signal(bus, h_path_a, r_iface, "ItemRemove", [
        2,
        1,
        "host.local",
        1,
        1,
        [192, 168, 1, 50],
        4
      ])

      FakeDBus.emit_signal(bus, h_path_aaaa, r_iface, "ItemRemove", [
        2,
        0,
        "host.local",
        1,
        28,
        ip6_bytes,
        4
      ])

      assert_receive {^h_ref, {:address_removed, ^ip4, 2}}
      assert_receive {^h_ref, {:address_removed, ^ip6, 2}}
      refute_receive {^h_ref, {:address_removed, _, _}}, 20

      Enum.each([t_ref, d_ref, r_ref, h_ref], &assert(:ok == Zeroconf.cancel(zc, &1)))
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "per-handle coalescing state is cleared on cancel, terminal failure, and disconnect" do
      s_iface = Messages.service_browser_interface()
      r_iface = Messages.record_browser_interface()

      # 1. Cancel clears only the cancelled handle's tracked_items.
      {bus1, zc1} = start_zeroconf()
      avahi_server1 = :sys.get_state(zc1).backend_state.server

      assert {:ok, ref_a} = Zeroconf.browse_services(zc1, "_http._tcp", into: self())
      assert {:ok, ref_b} = Zeroconf.browse_services(zc1, "_ssh._tcp", into: self())

      [path_a, path_b] = FakeDBus.active_objects(bus1) |> Map.keys() |> Enum.sort()

      FakeDBus.emit_signal(bus1, path_a, s_iface, "ItemNew", [
        2,
        0,
        "Web",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus1, path_b, s_iface, "ItemNew", [
        2,
        0,
        "Box",
        "_ssh._tcp",
        "local",
        4
      ])

      assert_receive {^ref_a, {:service_added, %Instance{name: "Web"}}}
      assert_receive {^ref_b, {:service_added, %Instance{name: "Box"}}}

      assert map_size(:sys.get_state(zc1).backend_state.tracked_items) == 2

      assert :ok = Zeroconf.cancel(zc1, ref_a)
      assert map_size(:sys.get_state(zc1).backend_state.tracked_items) == 1

      # 2. Terminal failure on remaining browser clears its tracked_items cleanly.
      FakeDBus.emit_signal(bus1, path_b, s_iface, "Failure", ["browser failed"])
      assert_receive {^ref_b, {:error, %Error{reason: :daemon_error}}}
      assert_clean_server_state(bus1, zc1, avahi_server1)

      # 3. Terminal failure on a watch_host child clears the host watch's tracked_items cleanly.
      assert {:ok, h_ref} = Zeroconf.Server.watch_host(zc1, "fail.local", family: :any)
      [h_path_a, h_path_aaaa] = FakeDBus.active_objects(bus1) |> Map.keys() |> Enum.sort()

      FakeDBus.emit_signal(bus1, h_path_a, r_iface, "ItemNew", [
        2,
        0,
        "fail.local",
        1,
        1,
        [10, 0, 0, 1],
        4
      ])

      assert_receive {^h_ref, {:address_added, {10, 0, 0, 1}, 2}}
      assert map_size(:sys.get_state(zc1).backend_state.tracked_items) == 1

      FakeDBus.emit_signal(bus1, h_path_aaaa, r_iface, "Failure", ["aaaa failed"])
      assert_receive {^h_ref, {:error, %Error{reason: :daemon_error}}}
      assert_clean_server_state(bus1, zc1, avahi_server1)

      # 4. Fatal disconnect and server EXIT both clear tracked_items.
      {:ok, bus2} = FakeDBus.start_link()

      {:ok, bs0} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus2], watch_daemon: false)

      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 2}

      bs_tracked = %{
        bs0
        | active_handles: %{1 => :service_browser},
          tracked_items: %{1 => %{inst => MapSet.new([0, 1])}}
      }

      assert {:stop, {:disconnected, :lost},
              [{:terminal_event, 1, {:error, %Error{reason: :disconnected}}}],
              %Zeroconf.Avahi{active_handles: %{}, tracked_items: %{}}} =
               Zeroconf.Avahi.handle_info({:avahi_disconnected, :lost}, bs_tracked)

      server_pid = bs0.server

      assert {:stop, {:disconnected, :crash},
              [{:terminal_event, 1, {:error, %Error{reason: :disconnected}}}],
              %Zeroconf.Avahi{active_handles: %{}, tracked_items: %{}}} =
               Zeroconf.Avahi.handle_info({:EXIT, server_pid, :crash}, bs_tracked)

      :ok = Zeroconf.Avahi.terminate(:normal, bs0)
    end
  end

  describe "public message format (C20)" do
    test "interleaves {ref, event} across concurrent subscriptions and cancels one independently" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      s_iface = Messages.service_browser_interface()

      assert {:ok, ref_a} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      [path_a] = FakeDBus.active_objects(bus) |> Map.keys()

      assert {:ok, ref_b} = Zeroconf.browse_services(zc, "_ssh._tcp", into: self())

      [path_b] =
        FakeDBus.active_objects(bus)
        |> Map.keys()
        |> Enum.reject(&(&1 == path_a))

      assert ref_a != ref_b

      web1 = %Instance{name: "Web1", type: "_http._tcp", domain: "local", interface_index: 2}
      box1 = %Instance{name: "Box1", type: "_ssh._tcp", domain: "local", interface_index: 2}
      box2 = %Instance{name: "Box2", type: "_ssh._tcp", domain: "local", interface_index: 2}
      box3 = %Instance{name: "Box3", type: "_ssh._tcp", domain: "local", interface_index: 2}

      FakeDBus.emit_signal(bus, path_a, s_iface, "ItemNew", [
        2,
        0,
        "Web1",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path_b, s_iface, "ItemNew", [
        2,
        0,
        "Box1",
        "_ssh._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path_a, s_iface, "AllForNow", [])

      FakeDBus.emit_signal(bus, path_b, s_iface, "ItemNew", [
        2,
        0,
        "Box2",
        "_ssh._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path_a, s_iface, "ItemRemove", [
        2,
        0,
        "Web1",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path_b, s_iface, "AllForNow", [])

      events = collect_ref_events([ref_a, ref_b], 4, [])

      assert events == [
               {ref_a, {:service_added, web1}},
               {ref_b, {:service_added, box1}},
               {ref_b, {:service_added, box2}},
               {ref_a, {:service_removed, web1}}
             ]

      refute_receive {^ref_a, :all_for_now}, 20
      refute_receive {^ref_b, :all_for_now}, 20

      # Cancel subscription A and verify subscription B stays active and undisturbed.
      assert :ok = Zeroconf.cancel(zc, ref_a)

      FakeDBus.emit_signal(bus, path_b, s_iface, "ItemNew", [
        2,
        0,
        "Box3",
        "_ssh._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path_b, s_iface, "ItemRemove", [
        2,
        0,
        "Box1",
        "_ssh._tcp",
        "local",
        4
      ])

      post_cancel_events = collect_ref_events([ref_a, ref_b], 2, [])

      assert post_cancel_events == [
               {ref_b, {:service_added, box3}},
               {ref_b, {:service_removed, box1}}
             ]

      refute_receive {^ref_a, _}, 50
      refute_any_ref_event(50)

      assert :ok = Zeroconf.cancel(zc, ref_b)
      assert_clean_server_state(bus, zc, avahi_server)
    end
  end

  describe "lazy discovery streams and into: pid opt-in (C19)" do
    test "lazy startup creates no Avahi browser objects until enumerated" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      initial_trace = FakeDBus.trace(bus)

      services_stream = Zeroconf.browse_services(zc, "_http._tcp")
      types_stream = Zeroconf.browse_service_types(zc)
      domains_stream = Zeroconf.browse_domains(zc, type: :browse)
      records_stream = Zeroconf.watch_record(zc, "host.local", :txt)

      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.trace(bus) == initial_trace

      # Enumerating each stream opens its Avahi browser and yields raw event payloads.
      FakeDBus.set_script(bus, {:on_start, Messages.service_browser_interface()}, [
        {:signals,
         [
           {"ItemNew", [2, 0, "Web", "_http._tcp", "local", 4]},
           {"AllForNow", []},
           {"ItemRemove", [2, 0, "Web", "_http._tcp", "local", 4]}
         ]}
      ])

      expected_inst = %Instance{
        name: "Web",
        type: "_http._tcp",
        domain: "local",
        interface_index: 2
      }

      assert [
               {:service_added, ^expected_inst},
               {:service_removed, ^expected_inst}
             ] = Enum.take(services_stream, 2)

      assert_clean_server_state(bus, zc, avahi_server)

      FakeDBus.set_script(bus, {:on_start, Messages.service_type_browser_interface()}, [
        {:signals,
         [
           {"ItemNew", [2, 0, "_ssh._tcp", "local", 4]},
           {"AllForNow", []},
           {"ItemRemove", [2, 0, "_ssh._tcp", "local", 4]}
         ]}
      ])

      assert [
               {:service_type_added, "_ssh._tcp", "local", 2},
               {:service_type_removed, "_ssh._tcp", "local", 2}
             ] = Enum.take(types_stream, 2)

      assert_clean_server_state(bus, zc, avahi_server)

      FakeDBus.set_script(bus, {:on_start, Messages.domain_browser_interface()}, [
        {:signals,
         [
           {"ItemNew", [3, 0, "example.local", 4]},
           {"AllForNow", []},
           {"ItemRemove", [3, 0, "example.local", 4]}
         ]}
      ])

      assert [
               {:domain_added, "example.local", 3},
               {:domain_removed, "example.local", 3}
             ] = Enum.take(domains_stream, 2)

      assert_clean_server_state(bus, zc, avahi_server)

      FakeDBus.set_script(bus, {:on_start, Messages.record_browser_interface()}, [
        {:signals,
         [
           {"ItemNew", [2, 0, "host.local", 1, 16, [3, ?a, ?=, ?1], 4]},
           {"AllForNow", []},
           {"ItemRemove", [2, 0, "host.local", 1, 16, [3, ?a, ?=, ?1], 4]}
         ]}
      ])

      expected_record = %Record{
        name: "host.local",
        type: :txt,
        class: :in,
        rdata: <<3, "a=1">>,
        ttl: nil,
        interface_index: 2
      }

      assert [
               {:record_added, ^expected_record},
               {:record_removed, ^expected_record}
             ] = Enum.take(records_stream, 2)

      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "re-enumerating the same stream opens two independent Avahi browsers and cleans up both" do
      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_browser_interface()} => [
                {:signals,
                 [
                   {"AllForNow", []},
                   {"ItemNew", [2, 0, "First", "_http._tcp", "local", 4]}
                 ]},
                {:signals,
                 [
                   {"AllForNow", []},
                   {"ItemNew", [2, 0, "Second", "_http._tcp", "local", 4]}
                 ]}
              ]
            }
          ]
        )

      avahi_server = :sys.get_state(zc).backend_state.server
      stream = Zeroconf.browse_services(zc, "_http._tcp")

      assert FakeDBus.active_objects(bus) == %{}

      assert [{:service_added, %Instance{name: "First"}}] = Enum.take(stream, 1)
      assert_clean_server_state(bus, zc, avahi_server)

      assert [{:service_added, %Instance{name: "Second"}}] = Enum.take(stream, 1)
      assert_clean_server_state(bus, zc, avahi_server)

      trace = FakeDBus.trace(bus)

      prepare_count =
        Enum.count(trace, &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1))

      free_paths =
        for {:call, %{member: "Free", path: path}} <- trace, do: path

      assert prepare_count == 2
      assert length(free_paths) == 2
      assert length(Enum.uniq(free_paths)) == 2
    end

    test "early halt, consumer exception, and enumerator exit release Avahi browsers cleanly without touching unrelated mailbox messages" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      # Queue an unrelated mailbox message and an independent active message subscription.
      assert {:ok, other_ref} = Zeroconf.browse_services(zc, "_ssh._tcp", into: self())
      [other_path] = Map.keys(FakeDBus.active_objects(bus))

      send(self(), :unrelated_mailbox_msg)

      FakeDBus.emit_signal(
        bus,
        other_path,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "KeepBox", "_ssh._tcp", "local", 4]
      )

      FakeDBus.set_script(bus, {:on_start, Messages.service_browser_interface()}, [
        {:signals,
         [
           {"ItemNew", [2, 0, "One", "_http._tcp", "local", 4]},
           {"ItemNew", [2, 0, "Two", "_http._tcp", "local", 4]},
           {"ItemNew", [2, 0, "Three", "_http._tcp", "local", 4]}
         ]},
        {:signals,
         [
           {"ItemNew", [2, 0, "CrashHere", "_http._tcp", "local", 4]},
           {"ItemNew", [2, 0, "AfterCrash", "_http._tcp", "local", 4]}
         ]}
      ])

      stream = Zeroconf.browse_services(zc, "_http._tcp")

      # 1. Early halt via Enum.take(1) frees the stream's browser while preserving mailbox & other_ref.
      assert [{:service_added, %Instance{name: "One"}}] = Enum.take(stream, 1)

      wait_until(fn -> Map.keys(FakeDBus.active_objects(bus)) == [other_path] end)

      assert_received :unrelated_mailbox_msg
      assert_received {^other_ref, {:service_added, %Instance{name: "KeepBox"}}}
      assert :ok = Zeroconf.cancel(zc, other_ref)
      assert_clean_server_state(bus, zc, avahi_server)

      # 2. Exception raised inside consumer cleans up browser and leaves unrelated messages intact.
      send(self(), :survives_exception)

      assert_raise RuntimeError, "consumer boom", fn ->
        Enum.each(stream, fn {:service_added, %Instance{name: "CrashHere"}} ->
          raise "consumer boom"
        end)
      end

      assert_clean_server_state(bus, zc, avahi_server)
      assert_received :survives_exception

      # 3. Enumerator process killed mid-enumeration cleans up the Avahi browser cleanly.
      parent = self()

      FakeDBus.set_script(bus, {:on_start, Messages.service_browser_interface()}, [
        {:signals, [{"ItemNew", [2, 0, "Alive", "_http._tcp", "local", 4]}]}
      ])

      enumerator =
        spawn(fn ->
          Enum.each(Zeroconf.browse_services(zc, "_http._tcp"), fn event ->
            send(parent, {:enumerator_got, event})
          end)
        end)

      assert_receive {:enumerator_got, {:service_added, %Instance{name: "Alive"}}}
      assert map_size(FakeDBus.active_objects(bus)) == 1

      Process.exit(enumerator, :kill)

      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    @tag :capture_log
    test "operational failure, runtime browser Failure, and D-Bus disconnect raise %Zeroconf.Error{} during stream enumeration" do
      # 1. Startup D-Bus error raises during enumeration (not stream creation).
      {bus1, zc1} = start_zeroconf()
      avahi_server1 = :sys.get_state(zc1).backend_state.server

      FakeDBus.set_script(bus1, "ServiceBrowserPrepare", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "prepare boom"}}}}
      ])

      stream1 = Zeroconf.browse_services(zc1, "_http._tcp")
      assert FakeDBus.active_objects(bus1) == %{}

      err1 =
        assert_raise Error, fn ->
          Enum.take(stream1, 1)
        end

      assert err1.reason == :daemon_error
      assert_clean_server_state(bus1, zc1, avahi_server1)

      # 2. Runtime Avahi browser Failure signal raises %Zeroconf.Error{reason: :daemon_error}.
      {bus2, zc2} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_browser_interface()} => [
                {:signals,
                 [
                   {"ItemNew", [2, 0, "BeforeFail", "_http._tcp", "local", 4]},
                   {"Failure", ["runtime browser failure"]}
                 ]}
              ]
            }
          ]
        )

      avahi_server2 = :sys.get_state(zc2).backend_state.server

      err2 =
        assert_raise Error, fn ->
          Zeroconf.browse_services(zc2, "_http._tcp") |> Enum.take(2)
        end

      assert err2.reason == :daemon_error
      assert err2.detail == "runtime browser failure"
      assert_clean_server_state(bus2, zc2, avahi_server2)

      # 3. Fatal D-Bus disconnect during active enumeration raises %Zeroconf.Error{reason: :disconnected}.
      Process.flag(:trap_exit, true)
      parent = self()

      {bus3, zc3} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_browser_interface()} => [
                {:signals, [{"ItemNew", [2, 0, "BeforeDisconnect", "_http._tcp", "local", 4]}]}
              ]
            }
          ]
        )

      mon3 = Process.monitor(zc3)

      task =
        Task.async(fn ->
          try do
            Enum.each(Zeroconf.browse_services(zc3, "_http._tcp"), fn event ->
              send(parent, {:disconnect_test_got, event})
            end)

            :unexpected_ok
          rescue
            e in Error -> {:raised, e}
          end
        end)

      assert_receive {:disconnect_test_got, {:service_added, %Instance{name: "BeforeDisconnect"}}}
      assert map_size(FakeDBus.active_objects(bus3)) == 1

      FakeDBus.disconnect(bus3, :connection_lost)

      assert {:raised, %Error{reason: :disconnected}} = Task.await(task, 2_000)
      assert_receive {:DOWN, ^mon3, :process, ^zc3, {:disconnected, :connection_lost}}
    end

    test "into: pid delivers {ref, event} to a distinct recipient, supports cancel/2, and cleans up on recipient exit" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      parent = self()
      s_iface = Messages.service_browser_interface()

      # Invalid :into values return {:error, %Error{reason: :invalid_option}} without D-Bus calls.
      initial_trace = FakeDBus.trace(bus)

      for bad_into <- [:not_a_pid, nil, 123] do
        assert {:error, %Error{reason: :invalid_option, detail: {:into, ^bad_into}}} =
                 Zeroconf.browse_services(zc, "_http._tcp", into: bad_into)
      end

      assert FakeDBus.trace(bus) == initial_trace

      # 1. Caller subscribes with into: recipient (caller != recipient); explicit cancel frees browser.
      recipient1 =
        spawn(fn ->
          receive do
            {ref, event} -> send(parent, {:recipient1_event, ref, event})
          end

          receive do
            :stop -> :ok
          end
        end)

      assert {:ok, ref1} = Zeroconf.browse_services(zc, "_http._tcp", into: recipient1)
      [path1] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.emit_signal(bus, path1, s_iface, "ItemNew", [
        2,
        0,
        "RemoteWeb",
        "_http._tcp",
        "local",
        4
      ])

      assert_receive {:recipient1_event, ^ref1, {:service_added, %Instance{name: "RemoteWeb"}}}
      refute_receive {^ref1, _}, 30

      assert :ok = Zeroconf.cancel(zc, ref1)
      assert_clean_server_state(bus, zc, avahi_server)
      send(recipient1, :stop)

      # 2. Recipient exit automatically cancels and frees the Avahi browser.
      recipient2 =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      assert {:ok, _ref2} = Zeroconf.browse_services(zc, "_ssh._tcp", into: recipient2)
      assert map_size(FakeDBus.active_objects(bus)) == 1

      send(recipient2, :die)
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "GenServer handles {^ref, event} in handle_info/2 with into: self() and cleans up on stop" do
      defmodule BrowseSubscriber do
        use GenServer

        def start_link(zc, type), do: GenServer.start_link(__MODULE__, {zc, type})
        def events(pid), do: GenServer.call(pid, :events)

        @impl GenServer
        def init({zc, type}) do
          {:ok, ref} = Zeroconf.browse_services(zc, type, into: self())
          {:ok, %{zc: zc, ref: ref, events: []}}
        end

        @impl GenServer
        def handle_call(:events, _from, state) do
          {:reply, Enum.reverse(state.events), state}
        end

        @impl GenServer
        def handle_info({ref, event}, %{ref: ref} = state) do
          {:noreply, %{state | events: [event | state.events]}}
        end

        @impl GenServer
        def terminate(_reason, %{zc: zc, ref: ref}) do
          _ = Zeroconf.cancel(zc, ref)
          :ok
        end
      end

      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      s_iface = Messages.service_browser_interface()

      {:ok, sub} = BrowseSubscriber.start_link(zc, "_http._tcp")
      [path] = Map.keys(FakeDBus.active_objects(bus))

      inst = %Instance{name: "App", type: "_http._tcp", domain: "local", interface_index: 2}

      FakeDBus.emit_signal(bus, path, s_iface, "ItemNew", [2, 0, "App", "_http._tcp", "local", 4])
      FakeDBus.emit_signal(bus, path, s_iface, "AllForNow", [])

      FakeDBus.emit_signal(bus, path, s_iface, "ItemRemove", [
        2,
        0,
        "App",
        "_http._tcp",
        "local",
        4
      ])

      wait_until(fn -> length(BrowseSubscriber.events(sub)) == 2 end)

      assert BrowseSubscriber.events(sub) == [
               {:service_added, inst},
               {:service_removed, inst}
             ]

      assert :ok = GenServer.stop(sub)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "rejects owner: pid on public discovery in both stream and into modes while preserving owner: pid on publishing" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      initial_trace = FakeDBus.trace(bus)

      # Public discovery rejects :owner in both stream mode (raises) and into: pid mode ({:error, _}).
      discovery_stream_calls = [
        fn -> Zeroconf.browse_services(zc, "_http._tcp", owner: self()) end,
        fn -> Zeroconf.browse_service_types(zc, owner: self()) end,
        fn -> Zeroconf.browse_domains(zc, owner: self()) end,
        fn -> Zeroconf.watch_record(zc, "host.local", :txt, owner: self()) end
      ]

      for call <- discovery_stream_calls do
        err = assert_raise Error, call
        assert err.reason == :invalid_option
        assert err.detail == {:unknown_option, :owner}
      end

      discovery_into_calls = [
        fn -> Zeroconf.browse_services(zc, "_http._tcp", owner: self(), into: self()) end,
        fn -> Zeroconf.browse_service_types(zc, owner: self(), into: self()) end,
        fn -> Zeroconf.browse_domains(zc, owner: self(), into: self()) end,
        fn -> Zeroconf.watch_record(zc, "host.local", :txt, owner: self(), into: self()) end
      ]

      for call <- discovery_into_calls do
        assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
                 call.()
      end

      assert FakeDBus.trace(bus) == initial_trace
      assert FakeDBus.active_objects(bus) == %{}

      # Publishing preserves owner: pid and frees EntryGroups when that owner exits.
      external_owner =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>, ttl: 120}

      assert {:ok, _s_ref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: "OwnedSvc",
                 type: "_http._tcp",
                 port: 4000,
                 owner: external_owner
               )

      assert {:ok, _a_ref} =
               Zeroconf.register_alias(zc, "owned.local", {192, 168, 1, 50},
                 owner: external_owner
               )

      assert {:ok, _r_ref} = Zeroconf.register_record(zc, rec, owner: external_owner)

      assert map_size(FakeDBus.active_objects(bus)) == 3

      send(external_owner, :die)
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end)
      assert_clean_server_state(bus, zc, avahi_server)
    end
  end

  describe "bounded continuous discovery timeouts and batch marker removal (C21)" do
    test "Avahi adapter omits :all_for_now on browse handles while preserving it on :record_browser and finite queries" do
      {:ok, bus} = FakeDBus.start_link()

      {:ok, bs} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: bus], watch_daemon: false)

      state = %{
        bs
        | active_handles: %{
            1 => :service_browser,
            2 => :service_type_browser,
            3 => :domain_browser,
            4 => :record_browser
          }
      }

      # Browse handles ignore :all_for_now without closing or dropping later events.
      for id <- [1, 2, 3] do
        assert {:ok, [], ^state} =
                 Zeroconf.Avahi.handle_info({:avahi_event, id, :all_for_now}, state)

        assert Map.has_key?(state.active_handles, id)
      end

      assert {:ok, [{:event, 1, {:service_added, %Instance{name: "AfterBatch"}}}], _next} =
               Zeroconf.Avahi.handle_info(
                 {:avahi_event, 1,
                  {:item_new,
                   %{
                     interface: 2,
                     protocol: 0,
                     name: "AfterBatch",
                     type: "_http._tcp",
                     domain: "local",
                     flags: 4
                   }}},
                 state
               )

      assert {:ok, [{:event, 2, {:service_type_added, "_ssh._tcp", "local", 2}}], _next} =
               Zeroconf.Avahi.handle_info(
                 {:avahi_event, 2,
                  {:item_new,
                   %{interface: 2, protocol: 0, type: "_ssh._tcp", domain: "local", flags: 4}}},
                 state
               )

      assert {:ok, [{:event, 3, {:domain_added, "corp.local", 2}}], _next} =
               Zeroconf.Avahi.handle_info(
                 {:avahi_event, 3,
                  {:item_new, %{interface: 2, protocol: 0, domain: "corp.local", flags: 4}}},
                 state
               )

      # :record_browser preserves :all_for_now for finite query_record/4.
      assert {:ok, [{:event, 4, :all_for_now}], ^state} =
               Zeroconf.Avahi.handle_info({:avahi_event, 4, :all_for_now}, state)

      :ok = Zeroconf.Avahi.terminate(:normal, bs)
      GenServer.stop(bus)

      # End-to-end finite query_record/4 and resolve_host/3 consume :all_for_now internally
      # without terminating enumeration early and collect records/addresses through their timeout.
      {bus2, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.record_browser_interface()} => [
                # query_record/4
                {:signals,
                 [
                   {"ItemNew", [2, 0, "host.local", 1, 16, [3, ?k, ?=, ?1], 4]},
                   {"AllForNow", []}
                 ]},
                # resolve_host/3 (A + AAAA)
                {:signals,
                 [
                   {"ItemNew", [2, 0, "host.local", 1, 1, [192, 168, 1, 10], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals,
                 [
                   {"AllForNow", []}
                 ]}
              ]
            }
          ]
        )

      avahi_server = :sys.get_state(zc).backend_state.server

      assert [%Record{name: "host.local", type: :txt, rdata: <<3, "k=1">>}] =
               Zeroconf.query_record(zc, "host.local", :txt, timeout: 40) |> Enum.to_list()

      assert [{192, 168, 1, 10}] =
               Zeroconf.resolve_host(zc, "host.local", timeout: 40) |> Enum.to_list()

      assert_clean_server_state(bus2, zc, avahi_server)
    end

    test "supports timeout: 0, finite timeout, and timeout: :infinity in lazy stream and into: pid modes across all 4 discovery functions" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      initial_trace = FakeDBus.trace(bus)

      # 1. Invalid :timeout rejected eagerly in both modes without D-Bus activity.
      for bad_timeout <- [-1, :bad, 0x1_0000_0000] do
        for stream_call <- [
              fn -> Zeroconf.browse_services(zc, "_http._tcp", timeout: bad_timeout) end,
              fn -> Zeroconf.browse_service_types(zc, timeout: bad_timeout) end,
              fn -> Zeroconf.browse_domains(zc, timeout: bad_timeout) end,
              fn -> Zeroconf.watch_record(zc, "host.local", :txt, timeout: bad_timeout) end
            ] do
          err = assert_raise Error, stream_call
          assert err.reason == :invalid_option
        end

        for into_call <- [
              fn ->
                Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: bad_timeout)
              end,
              fn -> Zeroconf.browse_service_types(zc, into: self(), timeout: bad_timeout) end,
              fn -> Zeroconf.browse_domains(zc, into: self(), timeout: bad_timeout) end,
              fn ->
                Zeroconf.watch_record(zc, "host.local", :txt, into: self(), timeout: bad_timeout)
              end
            ] do
          assert {:error, %Error{reason: :invalid_option}} = into_call.()
        end
      end

      assert FakeDBus.trace(bus) == initial_trace

      # 2. timeout: 0 in stream mode yields [] without opening any Avahi browser.
      assert [] = Zeroconf.browse_services(zc, "_http._tcp", timeout: 0) |> Enum.to_list()
      assert [] = Zeroconf.browse_service_types(zc, timeout: 0) |> Enum.to_list()
      assert [] = Zeroconf.browse_domains(zc, timeout: 0) |> Enum.to_list()
      assert [] = Zeroconf.watch_record(zc, "host.local", :txt, timeout: 0) |> Enum.to_list()
      assert FakeDBus.trace(bus) == initial_trace

      # 3. timeout: 0 in into: pid mode returns {:error, %Error{reason: :timeout}} without sending {ref, :timeout}.
      for into_zero <- [
            fn -> Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 0) end,
            fn -> Zeroconf.browse_service_types(zc, into: self(), timeout: 0) end,
            fn -> Zeroconf.browse_domains(zc, into: self(), timeout: 0) end,
            fn -> Zeroconf.watch_record(zc, "host.local", :txt, into: self(), timeout: 0) end
          ] do
        assert {:error, %Error{reason: :timeout}} = into_zero.()
      end

      refute_any_ref_event(40)
      assert_clean_server_state(bus, zc, avahi_server)

      # 4. Finite timeout on silent watches in stream mode ends cleanly with [] and frees browsers.
      assert [] = Zeroconf.browse_services(zc, "_http._tcp", timeout: 40) |> Enum.to_list()
      assert [] = Zeroconf.browse_service_types(zc, timeout: 40) |> Enum.to_list()
      assert [] = Zeroconf.browse_domains(zc, timeout: 40) |> Enum.to_list()
      assert [] = Zeroconf.watch_record(zc, "host.local", :txt, timeout: 40) |> Enum.to_list()
      refute_any_ref_event(40)
      assert_clean_server_state(bus, zc, avahi_server)

      # 5. Finite timeout on silent watches in into: pid mode delivers {ref, :timeout} once and frees browsers.
      into_calls = [
        fn -> Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 50) end,
        fn -> Zeroconf.browse_service_types(zc, into: self(), timeout: 50) end,
        fn -> Zeroconf.browse_domains(zc, into: self(), timeout: 50) end,
        fn -> Zeroconf.watch_record(zc, "host.local", :txt, into: self(), timeout: 50) end
      ]

      for call <- into_calls do
        assert {:ok, ref} = call.()
        assert_receive {^ref, :timeout}, 500
        assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
        refute_receive {^ref, _}, 40
        assert_clean_server_state(bus, zc, avahi_server)
      end

      # 6. timeout: :infinity stays active across quiet intervals until cancelled or halted.
      assert {:ok, inf_ref} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: :infinity)

      [inf_path] = Map.keys(FakeDBus.active_objects(bus))
      refute_receive {^inf_ref, :timeout}, 60

      FakeDBus.emit_signal(
        bus,
        inf_path,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "StillAlive", "_http._tcp", "local", 4]
      )

      assert_receive {^inf_ref, {:service_added, %Instance{name: "StillAlive"}}}
      assert :ok = Zeroconf.cancel(zc, inf_ref)
      assert_clean_server_state(bus, zc, avahi_server)

      FakeDBus.set_script(bus, {:on_start, Messages.service_browser_interface()}, [
        {:signals, [{"ItemNew", [2, 0, "InfStream", "_http._tcp", "local", 4]}]}
      ])

      assert [{:service_added, %Instance{name: "InfStream"}}] =
               Zeroconf.browse_services(zc, "_http._tcp", timeout: :infinity) |> Enum.take(1)

      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "busy watches across multiple AllForNow batches exclude :all_for_now and :done and deliver later discoveries" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      s_iface = Messages.service_browser_interface()
      r_iface = Messages.record_browser_interface()

      # 1. Lazy stream mode across two AllForNow batches on browse_services.
      stream_task =
        Task.async(fn ->
          Zeroconf.browse_services(zc, "_http._tcp", timeout: 140) |> Enum.to_list()
        end)

      s_path = wait_for_started_object(bus, zc, s_iface)

      FakeDBus.emit_signal(bus, s_path, s_iface, "ItemNew", [
        2,
        0,
        "Batch1",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path, s_iface, "AllForNow", [])
      Process.sleep(25)

      FakeDBus.emit_signal(bus, s_path, s_iface, "ItemNew", [
        2,
        0,
        "Batch2",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path, s_iface, "AllForNow", [])

      FakeDBus.emit_signal(bus, s_path, s_iface, "ItemRemove", [
        2,
        0,
        "Batch1",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path, s_iface, "AllForNow", [])

      stream_events = Task.await(stream_task, 1_000)

      batch1 = %Instance{name: "Batch1", type: "_http._tcp", domain: "local", interface_index: 2}
      batch2 = %Instance{name: "Batch2", type: "_http._tcp", domain: "local", interface_index: 2}

      assert stream_events == [
               {:service_added, batch1},
               {:service_added, batch2},
               {:service_removed, batch1}
             ]

      refute :all_for_now in stream_events
      refute :done in stream_events
      refute :timeout in stream_events
      assert_clean_server_state(bus, zc, avahi_server)

      # 2. Lazy stream mode across two AllForNow batches on watch_record (core suppresses :all_for_now).
      rec_stream_task =
        Task.async(fn ->
          Zeroconf.watch_record(zc, "host.local", :txt, timeout: 140) |> Enum.to_list()
        end)

      r_path = wait_for_started_object(bus, zc, r_iface)

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?1],
        4
      ])

      FakeDBus.emit_signal(bus, r_path, r_iface, "AllForNow", [])
      Process.sleep(25)

      FakeDBus.emit_signal(bus, r_path, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        16,
        [3, ?a, ?=, ?2],
        4
      ])

      FakeDBus.emit_signal(bus, r_path, r_iface, "AllForNow", [])

      rec_events = Task.await(rec_stream_task, 1_000)

      assert [
               {:record_added, %Record{rdata: <<3, "a=1">>}},
               {:record_added, %Record{rdata: <<3, "a=2">>}}
             ] = rec_events

      refute :all_for_now in rec_events
      refute :done in rec_events
      refute :timeout in rec_events
      assert_clean_server_state(bus, zc, avahi_server)

      # 3. into: pid mode across multiple AllForNow batches on both browse_services and watch_record:
      #    events do not reset the deadline, markers never appear, and {ref, :timeout} arrives once.
      assert {:ok, s_ref} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 120)

      assert {:ok, r_ref} =
               Zeroconf.watch_record(zc, "host.local", :txt, into: self(), timeout: 120)

      objs = FakeDBus.active_objects(bus)
      s_path2 = path_for(objs, s_iface)
      r_path2 = path_for(objs, r_iface)

      FakeDBus.emit_signal(bus, s_path2, s_iface, "ItemNew", [
        2,
        0,
        "Into1",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path2, s_iface, "AllForNow", [])

      FakeDBus.emit_signal(bus, r_path2, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        16,
        [3, ?b, ?=, ?1],
        4
      ])

      FakeDBus.emit_signal(bus, r_path2, r_iface, "AllForNow", [])
      Process.sleep(30)

      FakeDBus.emit_signal(bus, s_path2, s_iface, "ItemNew", [
        2,
        0,
        "Into2",
        "_http._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_path2, s_iface, "AllForNow", [])

      FakeDBus.emit_signal(bus, r_path2, r_iface, "ItemNew", [
        2,
        0,
        "host.local",
        1,
        16,
        [3, ?b, ?=, ?2],
        4
      ])

      FakeDBus.emit_signal(bus, r_path2, r_iface, "AllForNow", [])

      collected = collect_ref_events([s_ref, r_ref], 6, [])

      s_events = for {^s_ref, ev} <- collected, do: ev
      r_events = for {^r_ref, ev} <- collected, do: ev

      assert s_events == [
               {:service_added,
                %Instance{name: "Into1", type: "_http._tcp", domain: "local", interface_index: 2}},
               {:service_added,
                %Instance{name: "Into2", type: "_http._tcp", domain: "local", interface_index: 2}},
               :timeout
             ]

      assert [
               {:record_added, %Record{rdata: <<3, "b=1">>}},
               {:record_added, %Record{rdata: <<3, "b=2">>}},
               :timeout
             ] = r_events

      refute_receive {^s_ref, _}, 40
      refute_receive {^r_ref, _}, 40
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "slow stream consumer releases Avahi browser on expiry even while paused" do
      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_browser_interface()} => [
                {:signals, [{"ItemNew", [2, 0, "First", "_http._tcp", "local", 4]}]}
              ]
            }
          ]
        )

      avahi_server = :sys.get_state(zc).backend_state.server

      seen =
        Zeroconf.browse_services(zc, "_http._tcp", timeout: 80)
        |> Enum.map(fn event ->
          # While paused inside the consumer, the server-side expiry timer must still
          # release the Avahi D-Bus browser promptly without waiting for the next pull.
          assert map_size(FakeDBus.active_objects(bus)) == 1
          wait_until(fn -> FakeDBus.active_objects(bus) == %{} end, 100)
          event
        end)

      assert [{:service_added, %Instance{name: "First"}}] = seen
      refute_any_ref_event(40)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "explicit cancel, owner death, early halt, and terminal error cancel timeout timer and suppress later :timeout" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      s_iface = Messages.service_browser_interface()

      # 1. Explicit cancel before expiry cancels the server timer and prevents {ref, :timeout}.
      assert {:ok, cancel_ref} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 80)

      %{timer_ref: cancel_timer} = Map.fetch!(:sys.get_state(zc).handle_meta, cancel_ref)
      assert is_reference(cancel_timer)
      assert Process.read_timer(cancel_timer) != false

      assert :ok = Zeroconf.cancel(zc, cancel_ref)
      assert Process.read_timer(cancel_timer) == false
      assert :sys.get_state(zc).handle_meta == %{}
      assert_clean_server_state(bus, zc, avahi_server)
      refute_receive {^cancel_ref, :timeout}, 140

      # 2. Owner death before expiry releases browser and cancels timeout timer cleanly.
      owner =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      mon = Process.monitor(owner)

      assert {:ok, dead_ref} =
               Zeroconf.browse_services(zc, "_http._tcp", into: owner, timeout: 80)

      %{timer_ref: dead_timer} = Map.fetch!(:sys.get_state(zc).handle_meta, dead_ref)
      assert is_reference(dead_timer)
      assert Process.read_timer(dead_timer) != false

      assert map_size(FakeDBus.active_objects(bus)) == 1
      send(owner, :die)
      assert_receive {:DOWN, ^mon, :process, ^owner, :normal}, 500
      wait_until(fn -> FakeDBus.active_objects(bus) == %{} end)
      assert_clean_server_state(bus, zc, avahi_server)
      assert Process.read_timer(dead_timer) == false
      assert :sys.get_state(zc).handle_meta == %{}
      # Wait past original timeout to confirm no stale timer error or leak.
      Process.sleep(110)
      assert_clean_server_state(bus, zc, avahi_server)

      # 3. Early halt on a bounded stream terminates relay, frees browser, and leaves no stray :timeout.
      FakeDBus.set_script(bus, {:on_start, s_iface}, [
        {:signals,
         [
           {"ItemNew", [2, 0, "Quick", "_http._tcp", "local", 4]},
           {"ItemNew", [2, 0, "Extra", "_http._tcp", "local", 4]}
         ]}
      ])

      caller = self()

      assert [{:service_added, %Instance{name: "Quick"}}] =
               Zeroconf.browse_services(zc, "_http._tcp", timeout: 5_000)
               |> Stream.each(fn _event ->
                 [{_ref, %{owner: relay}}] = Map.to_list(:sys.get_state(zc).registry.refs)
                 send(caller, {:halt_relay, relay, Process.monitor(relay)})
               end)
               |> Enum.take(1)

      assert_receive {:halt_relay, halt_relay, halt_relay_mon}
      assert_receive {:DOWN, ^halt_relay_mon, :process, ^halt_relay, _reason}, 500
      assert_clean_server_state(bus, zc, avahi_server)
      assert :sys.get_state(zc).handle_meta == %{}
      refute_any_ref_event(130)

      # 4. Terminal Avahi Failure before expiry cancels timer, delivers error once, and suppresses :timeout.
      assert {:ok, err_ref} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 80)

      %{timer_ref: err_timer} = Map.fetch!(:sys.get_state(zc).handle_meta, err_ref)
      assert is_reference(err_timer)
      assert Process.read_timer(err_timer) != false

      [err_path] = Map.keys(FakeDBus.active_objects(bus))
      FakeDBus.emit_signal(bus, err_path, s_iface, "Failure", ["browse failed"])

      assert_receive {^err_ref, {:error, %Error{reason: :daemon_error, detail: "browse failed"}}}
      assert :sys.get_state(zc).handle_meta == %{}
      assert Process.read_timer(err_timer) == false
      assert {:error, :not_found} = Zeroconf.cancel(zc, err_ref)
      assert_clean_server_state(bus, zc, avahi_server)
      refute_receive {^err_ref, :timeout}, 130

      # 5. Terminal Avahi Failure on a bounded stream raises immediately, terminates
      #    the relay before the deadline while the enumerator stays alive, and leaves
      #    no stray events in the enumerator's mailbox.
      fail_enum =
        spawn(fn ->
          result =
            try do
              Zeroconf.browse_services(zc, "_http._tcp", timeout: 5_000) |> Enum.to_list()
              :unexpected_ok
            rescue
              e in Error -> {:raised, e}
            end

          send(caller, {:stream_failed, result})

          receive do
            :release ->
              {:messages, remaining} = Process.info(self(), :messages)
              send(caller, {:enum_mailbox, remaining})
          end
        end)

      fail_enum_mon = Process.monitor(fail_enum)
      fail_path = wait_for_started_object(bus, zc, s_iface)
      [{_ref, %{owner: fail_relay}}] = Map.to_list(:sys.get_state(zc).registry.refs)
      fail_relay_mon = Process.monitor(fail_relay)

      FakeDBus.emit_signal(bus, fail_path, s_iface, "Failure", ["stream browse failed"])

      assert_receive {:stream_failed,
                      {:raised, %Error{reason: :daemon_error, detail: "stream browse failed"}}},
                     1_000

      assert Process.alive?(fail_enum)
      assert_receive {:DOWN, ^fail_relay_mon, :process, ^fail_relay, _reason}, 500
      assert_clean_server_state(bus, zc, avahi_server)
      assert :sys.get_state(zc).handle_meta == %{}

      Process.sleep(100)
      send(fail_enum, :release)
      assert_receive {:enum_mailbox, []}, 500
      assert_receive {:DOWN, ^fail_enum_mon, :process, ^fail_enum, :normal}, 500
      refute_any_ref_event(50)
    end

    test "independent refs with different timeouts expire independently without disturbing each other" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server
      s_iface = Messages.service_browser_interface()

      assert {:ok, ref_short} =
               Zeroconf.browse_services(zc, "_short._tcp", into: self(), timeout: 60)

      [path_short] = Map.keys(FakeDBus.active_objects(bus))

      assert {:ok, ref_long} =
               Zeroconf.browse_services(zc, "_long._tcp", into: self(), timeout: 220)

      [path_long] =
        FakeDBus.active_objects(bus) |> Map.keys() |> Enum.reject(&(&1 == path_short))

      assert {:ok, ref_inf} =
               Zeroconf.browse_services(zc, "_inf._tcp", into: self(), timeout: :infinity)

      [path_inf] =
        FakeDBus.active_objects(bus)
        |> Map.keys()
        |> Enum.reject(&(&1 in [path_short, path_long]))

      # Short ref expires first; long and infinite refs remain active and continue receiving events.
      assert_receive {^ref_short, :timeout}, 500
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref_short)
      refute Map.has_key?(FakeDBus.active_objects(bus), path_short)
      assert Map.has_key?(FakeDBus.active_objects(bus), path_long)
      assert Map.has_key?(FakeDBus.active_objects(bus), path_inf)

      FakeDBus.emit_signal(bus, path_long, s_iface, "ItemNew", [
        2,
        0,
        "LongAlive",
        "_long._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path_inf, s_iface, "ItemNew", [
        2,
        0,
        "InfAlive1",
        "_inf._tcp",
        "local",
        4
      ])

      assert_receive {^ref_long, {:service_added, %Instance{name: "LongAlive"}}}
      assert_receive {^ref_inf, {:service_added, %Instance{name: "InfAlive1"}}}

      # Long ref expires next; infinite ref stays alive and unaffected.
      assert_receive {^ref_long, :timeout}, 600
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref_long)
      assert Map.keys(FakeDBus.active_objects(bus)) == [path_inf]

      FakeDBus.emit_signal(bus, path_inf, s_iface, "ItemNew", [
        2,
        0,
        "InfAlive2",
        "_inf._tcp",
        "local",
        4
      ])

      assert_receive {^ref_inf, {:service_added, %Instance{name: "InfAlive2"}}}
      refute_receive {^ref_short, _}, 30
      refute_receive {^ref_long, _}, 30
      refute_receive {^ref_inf, :timeout}, 30

      assert :ok = Zeroconf.cancel(zc, ref_inf)
      assert_clean_server_state(bus, zc, avahi_server)
    end
  end

  describe "portable subtype browsing (C12)" do
    test "encodes :subtype as Avahi <subtype>._sub.<base_type>, trims trailing dot, and passes base type unchanged when absent" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      assert {:ok, ref_sub} =
               Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_admin", into: self())

      assert {:ok, ref_sub_dot} =
               Zeroconf.browse_services(zc, "_zctest._tcp.", subtype: "_admin", into: self())

      assert {:ok, ref_plain} = Zeroconf.browse_services(zc, "_zctest._tcp", into: self())
      assert {:ok, ref_plain_dot} = Zeroconf.browse_services(zc, "_zctest._tcp.", into: self())

      assert {:ok, ref_sub_base} =
               Zeroconf.browse_services(zc, "_sub._tcp", subtype: "_admin", into: self())

      assert {:ok, ref_services_sub} =
               Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_services", into: self())

      prepare_types =
        bus
        |> FakeDBus.trace()
        |> Enum.flat_map(fn
          {:call, %{member: "ServiceBrowserPrepare", args: [-1, -1, wire_type, "local", 0]}} ->
            [wire_type]

          _other ->
            []
        end)

      assert prepare_types == [
               "_admin._sub._zctest._tcp",
               "_admin._sub._zctest._tcp",
               "_zctest._tcp",
               "_zctest._tcp.",
               "_admin._sub._sub._tcp",
               "_services._sub._zctest._tcp"
             ]

      for ref <- [
            ref_sub,
            ref_sub_dot,
            ref_plain,
            ref_plain_dot,
            ref_sub_base,
            ref_services_sub
          ] do
        assert :ok = Zeroconf.cancel(zc, ref)
      end

      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "normalizes Instance.type to base service type on ItemNew/ItemRemove and supports resolve_service/3 and cancel/2 in both into: pid and stream modes" do
      s_iface = Messages.service_browser_interface()
      sr_iface = Messages.service_resolver_interface()
      rb_iface = Messages.record_browser_interface()

      {bus, zc} =
        start_zeroconf(
          bus_opts: [
            scripts: %{
              {:on_start, sr_iface} => [
                {:signals,
                 [
                   {"Found",
                    [
                      2,
                      0,
                      "AdminSvc",
                      "_zctest._tcp",
                      "local",
                      "admin.local",
                      0,
                      "",
                      8443,
                      [~c"role=admin"],
                      4
                    ]}
                 ]},
                {:signals,
                 [
                   {"Found",
                    [
                      2,
                      0,
                      "StreamAdmin",
                      "_zctest._tcp",
                      "local",
                      "stream-admin.local",
                      0,
                      "",
                      8444,
                      [~c"role=stream"],
                      4
                    ]}
                 ]}
              ],
              {:on_start, rb_iface} => [
                {:signals,
                 [
                   {"ItemNew", [2, 0, "admin.local", 1, 1, [192, 168, 10, 1], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals, [{"AllForNow", []}]},
                {:signals,
                 [
                   {"ItemNew", [2, 0, "stream-admin.local", 1, 1, [192, 168, 10, 2], 4]},
                   {"AllForNow", []}
                 ]},
                {:signals, [{"AllForNow", []}]}
              ]
            }
          ]
        )

      avahi_server = :sys.get_state(zc).backend_state.server

      # 1. into: pid mode — ItemNew/ItemRemove echo subtype-qualified wire types across dual-stack
      assert {:ok, ref} =
               Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_admin", into: self())

      path = path_for(FakeDBus.active_objects(bus), s_iface)

      FakeDBus.emit_signal(bus, path, s_iface, "ItemNew", [
        2,
        0,
        "AdminSvc",
        "_admin._sub._zctest._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, path, s_iface, "ItemNew", [
        2,
        1,
        "AdminSvc",
        "_ADMIN._SUB._zctest._tcp.",
        "local",
        4
      ])

      assert_receive {^ref,
                      {:service_added,
                       %Instance{
                         name: "AdminSvc",
                         type: "_zctest._tcp",
                         domain: "local",
                         interface_index: 2
                       } = inst}}

      refute_receive {^ref, {:service_added, _}}, 30

      # Discovered instance resolves cleanly with base type via ordinary resolve_service/3
      assert {:ok, %Service{name: "AdminSvc", type: "_zctest._tcp", port: 8443} = resolved} =
               Zeroconf.resolve_service(zc, inst, timeout: 100)

      assert [{192, 168, 10, 1}] = Enum.to_list(resolved.addresses)

      assert Enum.any?(FakeDBus.trace(bus), fn
               {:call,
                %{
                  member: "ServiceResolverPrepare",
                  args: [2, -1, "AdminSvc", "_zctest._tcp", "local", -1, _]
                }} ->
                 true

               _other ->
                 false
             end)

      # Removal coalesces across IPv4 and IPv6 and emits normalized base type
      FakeDBus.emit_signal(bus, path, s_iface, "ItemRemove", [
        2,
        0,
        "AdminSvc",
        "_admin._sub._zctest._tcp",
        "local",
        4
      ])

      refute_receive {^ref, {:service_removed, _}}, 30

      FakeDBus.emit_signal(bus, path, s_iface, "ItemRemove", [
        2,
        1,
        "AdminSvc",
        "_admin._sub._zctest._tcp",
        "local",
        4
      ])

      assert_receive {^ref,
                      {:service_removed,
                       %Instance{
                         name: "AdminSvc",
                         type: "_zctest._tcp",
                         domain: "local",
                         interface_index: 2
                       }}}

      assert :ok = Zeroconf.cancel(zc, ref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert_clean_server_state(bus, zc, avahi_server)

      # Also verify base type "_sub._tcp" with subtype "_admin" normalizes to "_sub._tcp"
      assert {:ok, sub_base_ref} =
               Zeroconf.browse_services(zc, "_sub._tcp", subtype: "_admin", into: self())

      sub_base_path = path_for(FakeDBus.active_objects(bus), s_iface)

      FakeDBus.emit_signal(bus, sub_base_path, s_iface, "ItemNew", [
        2,
        0,
        "SubBaseSvc",
        "_admin._sub._sub._tcp",
        "local",
        4
      ])

      assert_receive {^sub_base_ref,
                      {:service_added,
                       %Instance{name: "SubBaseSvc", type: "_sub._tcp", domain: "local"}}}

      assert :ok = Zeroconf.cancel(zc, sub_base_ref)
      assert_clean_server_state(bus, zc, avahi_server)

      # 2. Default lazy stream mode
      FakeDBus.set_script(bus, {:on_start, s_iface}, [
        {:signals,
         [
           {"ItemNew", [2, 0, "StreamAdmin", "_admin._sub._zctest._tcp", "local", 4]},
           {"ItemRemove", [2, 0, "StreamAdmin", "_admin._sub._zctest._tcp", "local", 4]}
         ]}
      ])

      stream_events =
        Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_admin", timeout: 80)
        |> Enum.to_list()

      assert [
               {:service_added,
                %Instance{
                  name: "StreamAdmin",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                } = stream_inst},
               {:service_removed,
                %Instance{
                  name: "StreamAdmin",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                }}
             ] = stream_events

      assert {:ok,
              %Service{name: "StreamAdmin", type: "_zctest._tcp", port: 8444} = resolved_stream} =
               Zeroconf.resolve_service(zc, stream_inst, timeout: 100)

      assert [{192, 168, 10, 2}] = Enum.to_list(resolved_stream.addresses)
      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "concurrent filtered (_admin, _other) and unfiltered browsers isolate siblings in both into: pid and lazy stream modes" do
      s_iface = Messages.service_browser_interface()
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      # 1. Concurrent into: pid browsers on the same server
      assert {:ok, admin_ref} =
               Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_admin", into: self())

      admin_path = path_for_latest_object(bus, s_iface)

      assert {:ok, other_ref} =
               Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_other", into: self())

      other_path = path_for_latest_object(bus, s_iface)

      assert {:ok, all_ref} = Zeroconf.browse_services(zc, "_zctest._tcp", into: self())
      all_path = path_for_latest_object(bus, s_iface)

      assert length(Enum.uniq([admin_path, other_path, all_path])) == 3

      # Simulate daemon routing:
      # - AdminSvc (subtypes: ["_admin"]) -> admin_path and all_path
      # - OtherSvc (subtypes: ["_other"]) -> other_path and all_path
      # - PlainSvc (no subtypes) -> all_path only
      FakeDBus.emit_signal(bus, admin_path, s_iface, "ItemNew", [
        2,
        0,
        "AdminSvc",
        "_admin._sub._zctest._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, other_path, s_iface, "ItemNew", [
        2,
        0,
        "OtherSvc",
        "_other._sub._zctest._tcp",
        "local",
        4
      ])

      for name <- ["AdminSvc", "OtherSvc", "PlainSvc"] do
        FakeDBus.emit_signal(bus, all_path, s_iface, "ItemNew", [
          2,
          0,
          name,
          "_zctest._tcp",
          "local",
          4
        ])
      end

      collected = collect_ref_events([admin_ref, other_ref, all_ref], 5, [])
      admin_events = for {^admin_ref, ev} <- collected, do: ev
      other_events = for {^other_ref, ev} <- collected, do: ev
      all_events = for {^all_ref, ev} <- collected, do: ev

      assert admin_events == [
               {:service_added,
                %Instance{
                  name: "AdminSvc",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                }}
             ]

      assert other_events == [
               {:service_added,
                %Instance{
                  name: "OtherSvc",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                }}
             ]

      assert all_events == [
               {:service_added,
                %Instance{
                  name: "AdminSvc",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                }},
               {:service_added,
                %Instance{
                  name: "OtherSvc",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                }},
               {:service_added,
                %Instance{
                  name: "PlainSvc",
                  type: "_zctest._tcp",
                  domain: "local",
                  interface_index: 2
                }}
             ]

      refute_any_ref_event(30)

      for ref <- [admin_ref, other_ref, all_ref] do
        assert :ok = Zeroconf.cancel(zc, ref)
      end

      assert_clean_server_state(bus, zc, avahi_server)

      # 2. Concurrent lazy streams on the same server
      stream_admin =
        Task.async(fn ->
          Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_admin", timeout: 250)
          |> Enum.to_list()
        end)

      stream_other =
        Task.async(fn ->
          Zeroconf.browse_services(zc, "_zctest._tcp", subtype: "_other", timeout: 250)
          |> Enum.to_list()
        end)

      stream_all =
        Task.async(fn ->
          Zeroconf.browse_services(zc, "_zctest._tcp", timeout: 250)
          |> Enum.to_list()
        end)

      wait_until(fn ->
        started_count =
          FakeDBus.active_objects(bus)
          |> Enum.count(fn {_path, obj} -> obj.interface == s_iface and obj.started? end)

        started_count == 3 and map_size(:sys.get_state(zc).registry.refs) == 3
      end)

      # Match each started browser path back to the wire type requested in ServiceBrowserPrepare
      path_by_wire_type = active_service_browser_paths_by_type(bus)

      s_admin_path = Map.fetch!(path_by_wire_type, "_admin._sub._zctest._tcp")
      s_other_path = Map.fetch!(path_by_wire_type, "_other._sub._zctest._tcp")
      s_all_path = Map.fetch!(path_by_wire_type, "_zctest._tcp")

      FakeDBus.emit_signal(bus, s_admin_path, s_iface, "ItemNew", [
        2,
        0,
        "AdminSvc",
        "_admin._sub._zctest._tcp",
        "local",
        4
      ])

      FakeDBus.emit_signal(bus, s_other_path, s_iface, "ItemNew", [
        2,
        0,
        "OtherSvc",
        "_other._sub._zctest._tcp",
        "local",
        4
      ])

      for name <- ["AdminSvc", "OtherSvc", "PlainSvc"] do
        FakeDBus.emit_signal(bus, s_all_path, s_iface, "ItemNew", [
          2,
          0,
          name,
          "_zctest._tcp",
          "local",
          4
        ])
      end

      assert [
               {:service_added,
                %Instance{name: "AdminSvc", type: "_zctest._tcp", interface_index: 2}}
             ] = Task.await(stream_admin, 1_000)

      assert [
               {:service_added,
                %Instance{name: "OtherSvc", type: "_zctest._tcp", interface_index: 2}}
             ] = Task.await(stream_other, 1_000)

      assert [
               {:service_added,
                %Instance{name: "AdminSvc", type: "_zctest._tcp", interface_index: 2}},
               {:service_added,
                %Instance{name: "OtherSvc", type: "_zctest._tcp", interface_index: 2}},
               {:service_added,
                %Instance{name: "PlainSvc", type: "_zctest._tcp", interface_index: 2}}
             ] = Task.await(stream_all, 1_000)

      assert_clean_server_state(bus, zc, avahi_server)
    end

    test "rejects invalid :subtype, embedded native subtype syntax, and reserved (_dns-sd._udp, _services) before calling ServiceBrowserPrepare" do
      {bus, zc} = start_zeroconf()
      avahi_server = :sys.get_state(zc).backend_state.server

      invalid_cases = [
        # Embedded native subtype syntax or invalid base service types
        {"_admin._sub._zctest._tcp", []},
        {"_zctest._tcp,_admin", []},
        {"_admin._zctest._tcp", []},
        {"_zctest._sub", []},
        {"_zctest", []},
        {"", []},
        # Invalid :subtype values
        {"_zctest._tcp", [subtype: "admin"]},
        {"_zctest._tcp", [subtype: "_a"]},
        {"_zctest._tcp", [subtype: "_" <> String.duplicate("a", 63)]},
        {"_zctest._tcp", [subtype: "_admin._sub"]},
        {"_zctest._tcp", [subtype: "_admin,_other"]},
        {"_zctest._tcp", [subtype: "_admin\\x"]},
        {"_zctest._tcp", [subtype: "_admin test"]},
        {"_zctest._tcp", [subtype: nil]},
        {"_zctest._tcp", [subtype: :admin]},
        # Reserved Bonjour service-type enumeration pair
        {"_dns-sd._udp", [subtype: "_services"]},
        {"_DNS-SD._UDP.", [subtype: "_SERVICES"]}
      ]

      # 1. Public Zeroconf.browse_services/3 (lazy stream and into: pid modes)
      for {type, opts} <- invalid_cases do
        err =
          assert_raise Error, fn ->
            Zeroconf.browse_services(zc, type, opts)
          end

        assert err.reason == :invalid_option

        assert {:error, %Error{reason: :invalid_option}} =
                 Zeroconf.browse_services(zc, type, Keyword.put(opts, :into, self()))
      end

      refute Enum.any?(
               FakeDBus.trace(bus),
               &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1)
             )

      assert_clean_server_state(bus, zc, avahi_server)

      # 2. Direct Zeroconf.Avahi.browse_services/3 backend calls
      {:ok, direct_bus} = FakeDBus.start_link()

      {:ok, backend_state} =
        Zeroconf.Avahi.init(dbus: FakeDBus, dbus_opts: [bus: direct_bus])

      direct_invalid_cases =
        invalid_cases ++
          [
            {"_zctest._tcp", [subtype: "_admin", subtype: "_other"]},
            {"_zctest._tcp", :not_a_keyword_list}
          ]

      for {type, opts} <- direct_invalid_cases do
        assert {:error, %Error{reason: :invalid_option}, ^backend_state} =
                 Zeroconf.Avahi.browse_services(type, opts, backend_state)
      end

      refute Enum.any?(
               FakeDBus.trace(direct_bus),
               &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1)
             )

      assert FakeDBus.active_objects(direct_bus) == %{}
      assert :ok = Zeroconf.Avahi.terminate(:normal, backend_state)
      GenServer.stop(direct_bus)
    end
  end

  defp path_for_latest_object(bus, interface) do
    bus
    |> FakeDBus.active_objects()
    |> Enum.filter(fn {_path, obj} -> obj.interface == interface end)
    |> Enum.map(fn {path, _obj} -> path end)
    |> Enum.max_by(fn path ->
      [_, num] = Regex.run(~r/(\d+)$/, path)
      String.to_integer(num)
    end)
  end

  defp active_service_browser_paths_by_type(bus) do
    active_paths =
      bus
      |> FakeDBus.active_objects()
      |> Enum.filter(fn {_path, obj} -> obj.interface == Messages.service_browser_interface() end)
      |> Enum.map(fn {path, _obj} -> path end)
      |> Enum.sort_by(fn path ->
        [_, num] = Regex.run(~r/(\d+)$/, path)
        String.to_integer(num)
      end)

    wire_types =
      bus
      |> FakeDBus.trace()
      |> Enum.flat_map(fn
        {:call, %{member: "ServiceBrowserPrepare", args: [_, _, wire_type, _, _]}} ->
          [wire_type]

        _other ->
          []
      end)
      |> Enum.take(-length(active_paths))

    wire_types
    |> Enum.zip(active_paths)
    |> Map.new()
  end

  defp refute_any_ref_event(timeout) do
    receive do
      {ref, _} = msg when is_reference(ref) ->
        flunk("Unexpectedly received message matching {ref, _}: #{inspect(msg)}")
    after
      timeout -> :ok
    end
  end

  defp collect_ref_events(_refs, 0, acc), do: Enum.reverse(acc)

  defp collect_ref_events(refs, remaining, acc) do
    receive do
      {ref, event} when is_reference(ref) ->
        assert ref in refs
        collect_ref_events(refs, remaining - 1, [{ref, event} | acc])
    after
      500 ->
        flunk(
          "timed out waiting for #{remaining} more {ref, event} message(s); got #{inspect(Enum.reverse(acc))}"
        )
    end
  end

  defp allocate_record_browser(st) do
    id = st.next_obj_id
    path = "/Client0/RecordBrowser#{id}"
    [{conn_id, _owner}] = Map.to_list(st.connections)

    obj = %{
      conn_id: conn_id,
      interface: Messages.record_browser_interface(),
      started?: false
    }

    {{:ok, [path]}, %{st | next_obj_id: id + 1, objects: Map.put(st.objects, path, obj)}}
  end

  defp count_free_calls(bus) do
    bus
    |> FakeDBus.trace()
    |> Enum.count(&match?({:call, %{member: "Free"}}, &1))
  end

  defp assert_clean_server_state(bus, zc, avahi_server) do
    # Synchronize both processes so any in-flight casts or cleanup complete.
    _ = :sys.get_state(avahi_server)
    _ = :sys.get_state(zc)
    _ = :sys.get_state(avahi_server)

    zc_state = :sys.get_state(zc)
    server_state = :sys.get_state(avahi_server)

    assert zc_state.registry.refs == %{}
    assert zc_state.handle_meta == %{}
    assert zc_state.pending == %{}
    assert zc_state.backend_state.active_handles == %{}
    assert zc_state.backend_state.host_children == %{}
    assert zc_state.backend_state.tracked_items == %{}
    assert zc_state.backend_state.pending == %{}
    assert zc_state.backend_state.pending_child_tokens == %{}
    assert zc_state.backend_state.pending_host_handles == %{}
    assert zc_state.backend_state.active_updates == %{}
    assert zc_state.backend_state.update_queues == %{}
    assert zc_state.backend_state.recent_update_tokens == %{}

    assert server_state.handles == %{}
    assert server_state.by_path == %{}
    assert server_state.by_token == %{}
    assert server_state.by_match_ref == %{}

    assert FakeDBus.active_objects(bus) == %{}

    # Only connection-scoped watches (daemon watches + optional ServiceResolver match) remain.
    expected_matches =
      [
        server_state.server_state_match,
        server_state.name_owner_match,
        server_state.service_resolver_match
      ]
      |> Enum.count(&(&1 != nil))

    assert map_size(FakeDBus.active_matches(bus)) == expected_matches
  end

  defp wait_for_started_object(bus, zc, interface) do
    wait_until(fn ->
      started? =
        Enum.any?(FakeDBus.active_objects(bus), fn {_path, obj} ->
          obj.interface == interface and obj.started?
        end)

      started? and map_size(:sys.get_state(zc).registry.refs) == 1
    end)

    path_for(FakeDBus.active_objects(bus), interface)
  end

  defp path_for(objects, interface) do
    {path, _} = Enum.find(objects, fn {_path, obj} -> obj.interface == interface end)
    path
  end

  defp wait_until(pred, attempts \\ 50)
  defp wait_until(_pred, 0), do: flunk("condition not met in time")

  defp wait_until(pred, attempts) do
    if pred.() do
      :ok
    else
      Process.sleep(5)
      wait_until(pred, attempts - 1)
    end
  end
end
