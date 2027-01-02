defmodule Zeroconf.Avahi.ServerTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.Server
  alias Zeroconf.Avahi.Test.FakeDBus

  @service_spec %{
    name: "My App",
    type: "_http._tcp",
    port: 4000,
    domain: "local",
    txt: [{"version", "1"}, "tls"],
    subtypes: ["_admin"]
  }

  defp start_server(opts \\ []) do
    bus_opts = Keyword.get(opts, :bus_opts, [])
    {:ok, bus} = FakeDBus.start_link(bus_opts)

    server_opts =
      opts
      |> Keyword.drop([:bus_opts])
      |> Keyword.put(:dbus, FakeDBus)
      |> Keyword.put(:dbus_opts, bus: bus)

    {:ok, server} = Server.start_link(server_opts)
    {bus, server}
  end

  describe "*Prepare -> add_match -> Start() ordering" do
    test "attaches match rule before calling Start() and never drops initial signals" do
      initial_item = [2, 0, "Printer", "_ipp._tcp", "local", 4]

      {bus, server} =
        start_server(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_browser_interface()} => [
                {:signals, [{"ItemNew", initial_item}, {"AllForNow", []}]}
              ]
            }
          ]
        )

      {:ok, id} = Server.browse_services(server, %{type: "_ipp._tcp", domain: "local"})

      # Initial signals emitted during Start() must arrive in order
      assert_receive {:avahi_event, ^id, {:item_new, %{name: "Printer", type: "_ipp._tcp"}}}
      assert_receive {:avahi_event, ^id, :all_for_now}

      refute FakeDBus.state(bus).start_before_match?

      trace = FakeDBus.trace(bus)

      prepare_idx =
        Enum.find_index(trace, &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1))

      match_idx =
        Enum.find_index(trace, fn
          {:add_match, %{interface: "org.freedesktop.Avahi.ServiceBrowser"}} -> true
          _ -> false
        end)

      start_idx =
        Enum.find_index(
          trace,
          &match?(
            {:call, %{member: "Start", interface: "org.freedesktop.Avahi.ServiceBrowser"}},
            &1
          )
        )

      assert is_integer(prepare_idx) and is_integer(match_idx) and is_integer(start_idx)
      assert prepare_idx < match_idx and match_idx < start_idx

      assert :ok = Server.cancel(server, id)
      assert {:error, :not_found} = Server.cancel(server, id)
      assert FakeDBus.active_objects(bus) == %{}

      # Late signals after cancel are dropped
      FakeDBus.emit_signal(
        bus,
        "/Client0/ServiceBrowser1",
        Messages.service_browser_interface(),
        "ItemRemove",
        initial_item
      )

      refute_receive {:avahi_event, ^id, _}, 50
      :ok = Server.stop(server)
      assert FakeDBus.active_matches(bus) == %{}
    end

    test "frees prepared object when add_match fails" do
      {bus, server} = start_server(watch_daemon: false)
      FakeDBus.set_script(bus, :add_match, [{:error, :match_limit}])

      assert {:error, :match_limit} = Server.browse_services(server, %{type: "_http._tcp"})
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}

      trace = FakeDBus.trace(bus)
      assert Enum.any?(trace, &match?({:call, %{member: "Free"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "Start"}}, &1))
      :ok = Server.stop(server)
    end

    test "removes match rule and frees object when Start() fails" do
      {bus, server} = start_server(watch_daemon: false)

      FakeDBus.set_script(bus, "Start", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "start failed"}}}}
      ])

      assert {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "start failed"}}} =
               Server.browse_service_types(server, %{domain: "local"})

      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}

      trace = FakeDBus.trace(bus)
      assert Enum.any?(trace, &match?({:remove_match, _}, &1))
      assert Enum.any?(trace, &match?({:call, %{member: "Free"}}, &1))
      :ok = Server.stop(server)
    end
  end

  describe "EntryGroup publishing, collisions, and updates" do
    test "uses one independent EntryGroup per registration and updates TXT in place" do
      {bus, server} = start_server()

      assert {:ok, id1, {:service, %{name: "My App"}}} =
               Server.register_service(server, @service_spec)

      assert {:ok, id2, {:service, %{name: "Other"}}} =
               Server.register_service(server, %{@service_spec | name: "Other"})

      assert id1 != id2
      assert map_size(FakeDBus.active_objects(bus)) == 2

      assert :ok = Server.update_service_txt(server, id1, [{"version", "2"}])

      # Cancelling service 1 leaves service 2 intact
      assert :ok = Server.cancel(server, id1)
      assert map_size(FakeDBus.active_objects(bus)) == 1

      # Updating cancelled handle returns :not_found
      assert {:error, :not_found} = Server.update_service_txt(server, id1, [])

      # Stopping server frees remaining service 2
      assert :ok = Server.stop(server)
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
    end

    test "synchronous CollisionError with auto_rename: false frees and returns :collision" do
      {bus, server} = start_server()

      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "Local name collision"}}}}
      ])

      assert {:error, :collision} =
               Server.register_service(server, @service_spec, auto_rename: false)

      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "synchronous CollisionError with auto_rename: true resets, renames, re-adds, and establishes" do
      {bus, server} = start_server()

      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "Local name collision"}}}}
      ])

      assert {:ok, _id, {:service, %{name: "My App #2"}}} =
               Server.register_service(server, @service_spec, auto_rename: true)

      trace = FakeDBus.trace(bus)
      members = for {:call, %{member: m}} <- trace, do: m

      assert "Reset" in members
      assert "GetAlternativeServiceName" in members
      assert Enum.count(members, &(&1 == "AddService")) == 2
      :ok = Server.stop(server)
    end

    test "async StateChanged(:collision) with auto_rename: true retries and respects max_retries" do
      {bus, server} = start_server(bus_opts: [auto_establish?: false], max_retries: 2)

      # First two commits collide asynchronously; third establishes
      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "collision 1")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "collision 2")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end}
      ])

      assert {:ok, _id, {:service, %{name: "My App #3"}}} =
               Server.register_service(server, @service_spec, auto_rename: true)

      # Now exhaust max_retries (2 retries = 3 collisions)
      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "c1")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "c2")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "c3")
           {{:ok, []}, st}
         end}
      ])

      assert {:error, :collision} =
               Server.register_service(server, @service_spec, auto_rename: true)

      assert map_size(FakeDBus.active_objects(bus)) == 1
      :ok = Server.stop(server)
    end

    test "register_alias sets AVAHI_PUBLISH_NO_REVERSE and update_record resets, re-adds without UPDATE, and commits" do
      {bus, server} = start_server()

      assert {:ok, alias_id, {:alias, %{name: "alias.local"}}} =
               Server.register_alias(server, %{
                 name: "alias.local",
                 address: "192.168.1.50",
                 interface: 4,
                 flags: 0
               })

      assert {:ok, rec_id, {:record, _}} =
               Server.register_record(server, %{
                 name: "alias.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_txt(),
                 ttl: 120,
                 rdata: <<3, "a=1">>
               })

      assert :ok = Server.update_record(server, rec_id, <<3, "a=2">>, 60)

      trace = FakeDBus.trace(bus)

      assert Enum.any?(trace, fn
               {:call,
                %{member: "AddAddress", args: [4, -1, flags, "alias.local", "192.168.1.50"]}} ->
                 band(flags, Flags.publish_no_reverse()) == Flags.publish_no_reverse()

               _ ->
                 false
             end)

      unique_flag = Flags.publish_unique()

      assert Enum.any?(trace, fn
               {:call,
                %{
                  member: "AddRecord",
                  args: [-1, -1, ^unique_flag, "alias.local", 1, 16, 60, [3, ?a, ?=, ?2]]
                }} ->
                 true

               _ ->
                 false
             end)

      refute Enum.any?(trace, fn
               {:call, %{member: "AddRecord", args: [_, _, flags | _]}} ->
                 band(flags, Flags.publish_update()) == Flags.publish_update()

               _ ->
                 false
             end)

      assert Enum.any?(trace, &match?({:call, %{member: "Reset"}}, &1))

      assert :ok = Server.cancel(server, alias_id)
      assert :ok = Server.cancel(server, rec_id)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "update_record rolls back on sync CollisionError or async StateChanged(:collision) and preserves handle" do
      {bus, server} = start_server()

      assert {:ok, rec_id, {:record, _}} =
               Server.register_record(server, %{
                 name: "u.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 1>>
               })

      # 1. Synchronous CollisionError on AddRecord triggers rollback to <<192, 0, 2, 1>>, ttl: 120
      FakeDBus.set_script(bus, "AddRecord", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "Local name collision"}}}}
      ])

      assert {:error, :collision} = Server.update_record(server, rec_id, <<192, 0, 2, 2>>, 60)

      # Handle remains active with the original spec restored
      assert map_size(FakeDBus.active_objects(bus)) == 1

      assert :sys.get_state(server).handles[rec_id].machine.registration ==
               {:record,
                %{
                  interface: -1,
                  protocol: -1,
                  flags: Flags.publish_unique(),
                  name: "u.local",
                  class: 1,
                  type: 1,
                  ttl: 120,
                  rdata: <<192, 0, 2, 1>>
                }}

      # 2. Asynchronous StateChanged(:collision) after Commit also rolls back and preserves handle
      FakeDBus.set_script(bus, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "network conflict")
           {{:ok, []}, st}
         end}
      ])

      assert {:error, :collision} = Server.update_record(server, rec_id, <<192, 0, 2, 3>>, 90)
      assert map_size(FakeDBus.active_objects(bus)) == 1

      assert :sys.get_state(server).handles[rec_id].machine.registration
             |> elem(1)
             |> Map.get(:rdata) ==
               <<192, 0, 2, 1>>

      # Subsequent valid update still succeeds on the preserved handle
      assert :ok = Server.update_record(server, rec_id, <<192, 0, 2, 4>>, 45)

      assert :sys.get_state(server).handles[rec_id].machine.registration
             |> elem(1)
             |> Map.get(:rdata) ==
               <<192, 0, 2, 4>>

      assert :ok = Server.cancel(server, rec_id)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "update_record rollback failure frees EntryGroup and notifies sink" do
      {bus, server} = start_server(sink: self())

      assert {:ok, rec_id, {:record, _}} =
               Server.register_record(server, %{
                 name: "unrec.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 1>>
               })

      # Both the update AddRecord and the rollback AddRecord fail with CollisionError
      FakeDBus.set_script(bus, "AddRecord", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "update conflict"}}}},
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "rollback conflict"}}}}
      ])

      assert {:error, :collision} = Server.update_record(server, rec_id, <<192, 0, 2, 2>>, 60)
      assert_receive {:avahi_event, ^rec_id, {:error, :collision}}
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "ambiguous Reset() timeout recovers old_spec on a fresh EntryGroup, retires on recovery failure, or disconnects on uncertain Free()" do
      # 1. Reset() timeout recovers old_spec on a brand-new EntryGroup path
      {bus1, server1} = start_server(sink: self())

      assert {:ok, rec_id1, {:record, _}} =
               Server.register_record(server1, %{
                 name: "reset-recover.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 10>>
               })

      [old_path1] = Map.keys(FakeDBus.active_objects(bus1))
      FakeDBus.set_script(bus1, "Reset", [{:reply, {:error, :timeout}}])

      assert {:error, :timeout} = Server.update_record(server1, rec_id1, <<192, 0, 2, 11>>, 60)

      # Wait for the fresh rollback EntryGroup's StateChanged(:established) to process
      wait_until(fn ->
        match?(%{record_update: nil}, :sys.get_state(server1).handles[rec_id1])
      end)

      st1 = :sys.get_state(server1)
      entry1 = st1.handles[rec_id1]
      assert entry1.path != old_path1
      assert entry1.record_update == nil
      assert entry1.machine.path == entry1.path
      assert entry1.machine.registration |> elem(1) |> Map.get(:rdata) == <<192, 0, 2, 10>>
      assert Map.keys(FakeDBus.active_objects(bus1)) == [entry1.path]

      assert :ok = Server.cancel(server1, rec_id1)
      assert FakeDBus.active_objects(bus1) == %{}
      :ok = Server.stop(server1)

      # 2. Reset() timeout + rollback AddRecord failure retires handle cleanly with terminal error
      {bus2, server2} = start_server(sink: self())

      assert {:ok, rec_id2, {:record, _}} =
               Server.register_record(server2, %{
                 name: "reset-retire.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 20>>
               })

      FakeDBus.set_script(bus2, "Reset", [{:reply, {:error, :timeout}}])

      FakeDBus.set_script(bus2, "AddRecord", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "stolen during reset"}}}}
      ])

      assert {:error, :timeout} = Server.update_record(server2, rec_id2, <<192, 0, 2, 21>>, 60)
      assert_receive {:avahi_event, ^rec_id2, {:error, :collision}}
      assert :sys.get_state(server2).handles == %{}
      assert FakeDBus.active_objects(bus2) == %{}
      :ok = Server.stop(server2)

      # 3. Reset() timeout + uncertain Free() failure disconnects D-Bus cleanly
      {bus3, server3} = start_server(sink: self())

      assert {:ok, rec_id3, {:record, _}} =
               Server.register_record(server3, %{
                 name: "reset-free-fail.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 30>>
               })

      FakeDBus.set_script(bus3, "Reset", [{:reply, {:error, :timeout}}])
      FakeDBus.set_script(bus3, "Free", [{:reply, {:error, :timeout}}])

      assert {:error, :timeout} = Server.update_record(server3, rec_id3, <<192, 0, 2, 31>>, 60)
      assert_receive {:avahi_disconnected, {:cleanup_failed, {:free, :timeout}}}
      refute :sys.get_state(server3).connected?
      :ok = Server.stop(server3)
    end

    test "stale update timer and late signals on old EntryGroup path do not corrupt fresh-group rollback" do
      {bus, server} = start_server(bus_opts: [auto_establish?: false], call_timeout: 5_000)

      # Establish initial record
      reg_task =
        Task.async(fn ->
          Server.register_record(server, %{
            name: "race.local",
            class: Flags.dns_class_in(),
            type: Flags.dns_type_a(),
            ttl: 120,
            rdata: <<192, 0, 2, 40>>
          })
        end)

      wait_until(fn -> map_size(FakeDBus.active_objects(bus)) == 1 end)
      [old_path] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.emit_signal(
        bus,
        old_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      assert {:ok, rec_id, {:record, _}} = Task.await(reg_task, 2_000)

      # Start update (stays in :updating while auto_establish?: false)
      upd_task =
        Task.async(fn ->
          Server.update_record(server, rec_id, <<192, 0, 2, 41>>, 60)
        end)

      wait_until(fn ->
        match?(%{record_update: %{phase: :updating}}, :sys.get_state(server).handles[rec_id])
      end)

      {old_timer_tag, _os_ref} = :sys.get_state(server).handles[rec_id].timer_ref

      # Trigger async collision -> frees old_path, allocates new_path in :rolling_back with new timer tag
      FakeDBus.emit_signal(
        bus,
        old_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "network conflict"]
      )

      wait_until(fn ->
        match?(%{record_update: %{phase: :rolling_back}}, :sys.get_state(server).handles[rec_id])
      end)

      rb_entry = :sys.get_state(server).handles[rec_id]
      new_path = rb_entry.path
      {new_timer_tag, _new_os_ref} = rb_entry.timer_ref
      assert new_path != old_path
      assert new_timer_tag != old_timer_tag
      assert Map.keys(FakeDBus.active_objects(bus)) == [new_path]

      # 1. Inject stale update timer message -> must be ignored (does NOT kill rollback)
      send(server, {:handle_timeout, rec_id, old_timer_tag})

      # 2. Emit late StateChanged(:established) and StateChanged(:collision) on OLD path -> must be ignored
      FakeDBus.emit_signal(
        bus,
        old_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      FakeDBus.emit_signal(
        bus,
        old_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "stale conflict"]
      )

      # Still rolling back on new_path; concurrent updates rejected until rollback establishes
      assert {:error, :not_established} =
               Server.update_record(server, rec_id, <<192, 0, 2, 42>>, 60)

      assert match?(
               %{path: ^new_path, record_update: %{phase: :rolling_back}},
               :sys.get_state(server).handles[rec_id]
             )

      assert Map.keys(FakeDBus.active_objects(bus)) == [new_path]

      # 3. Now establish the NEW rollback EntryGroup -> caller gets :collision and old_spec is restored
      FakeDBus.emit_signal(
        bus,
        new_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      assert {:error, :collision} = Task.await(upd_task, 2_000)

      final_entry = :sys.get_state(server).handles[rec_id]
      assert final_entry.path == new_path
      assert final_entry.record_update == nil
      assert final_entry.machine.registration |> elem(1) |> Map.get(:rdata) == <<192, 0, 2, 40>>

      assert :ok = Server.cancel(server, rec_id)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "async start_update_record during background rollback defers until original record restores" do
      {bus, server} = start_server(bus_opts: [auto_establish?: false], sink: self())

      reg_task =
        Task.async(fn ->
          Server.register_record(server, %{
            name: "defer.local",
            class: Flags.dns_class_in(),
            type: Flags.dns_type_a(),
            ttl: 120,
            rdata: <<192, 0, 2, 1>>
          })
        end)

      wait_until(fn -> map_size(FakeDBus.active_objects(bus)) == 1 end)
      [path1] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.emit_signal(
        bus,
        path1,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      assert {:ok, rec_id, {:record, _}} = Task.await(reg_task, 2_000)

      tok_a = make_ref()
      :ok = Server.start_update_record(server, tok_a, rec_id, <<192, 0, 2, 2>>, 61, :infinity)

      wait_until(fn ->
        match?(%{record_update: %{phase: :updating}}, :sys.get_state(server).handles[rec_id])
      end)

      assert :ok = Server.cancel_pending(server, tok_a)

      wait_until(fn ->
        match?(
          %{record_update: %{phase: :rolling_back}, waiter: nil},
          :sys.get_state(server).handles[rec_id]
        )
      end)

      rb_path = :sys.get_state(server).handles[rec_id].path
      assert rb_path != path1

      tok_b = make_ref()
      :ok = Server.start_update_record(server, tok_b, rec_id, <<192, 0, 2, 3>>, 62, :infinity)

      wait_until(fn ->
        match?(%{deferred_update: %{token: ^tok_b}}, :sys.get_state(server).handles[rec_id])
      end)

      FakeDBus.emit_signal(
        bus,
        rb_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      wait_until(fn ->
        match?(
          %{
            deferred_update: nil,
            record_update: %{
              phase: :updating,
              old_spec: %{rdata: <<192, 0, 2, 1>>, ttl: 120},
              new_spec: %{rdata: <<192, 0, 2, 3>>, ttl: 62}
            }
          },
          :sys.get_state(server).handles[rec_id]
        )
      end)

      FakeDBus.emit_signal(
        bus,
        rb_path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "Update B collision"]
      )

      wait_until(fn ->
        match?(
          %{record_update: %{phase: :rolling_back}},
          :sys.get_state(server).handles[rec_id]
        )
      end)

      rb_path_b = :sys.get_state(server).handles[rec_id].path
      assert rb_path_b != rb_path

      FakeDBus.emit_signal(
        bus,
        rb_path_b,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )

      assert_receive {:avahi_pending_reply, ^tok_b, {:error, :collision}}, 2_000
      final_spec = :sys.get_state(server).handles[rec_id].machine.registration |> elem(1)
      assert final_spec.rdata == <<192, 0, 2, 1>>
      assert final_spec.ttl == 120

      assert :ok = Server.cancel(server, rec_id)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "cancelling or expiring mid-Reset skips replacement AddRecord and Commit and restores original record" do
      parent = self()

      # 1. Cancelled via cancel_pending while blocked in Reset()
      {bus1, server1} = start_server(sink: self(), call_timeout: 5_000)

      assert {:ok, rec_id1, {:record, _}} =
               Server.register_record(server1, %{
                 name: "mid-reset-cancel.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 1>>
               })

      [orig_path1] = Map.keys(FakeDBus.active_objects(bus1))

      FakeDBus.set_script(bus1, "Reset", [
        {:callback,
         fn _call, st ->
           send(parent, {:reset_entered_1, self()})

           receive do
             :proceed_reset_1 -> :ok
           end

           {{:ok, []}, st}
         end}
      ])

      tok1 = make_ref()
      :ok = Server.start_update_record(server1, tok1, rec_id1, <<192, 0, 2, 2>>, 61, :infinity)
      assert_receive {:reset_entered_1, bus_pid1}

      # Enqueue cancel_pending while server1 is blocked in Reset(), then release Reset().
      :ok = Server.cancel_pending_async(server1, tok1)
      send(bus_pid1, :proceed_reset_1)

      wait_until(fn ->
        case :sys.get_state(server1).handles[rec_id1] do
          %{path: path, record_update: nil, machine: m} when path != orig_path1 ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 1>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      trace1 = FakeDBus.trace(bus1)

      refute Enum.any?(trace1, fn
               {:call, %{member: "AddRecord", args: [_, _, _, _, _, _, _, [192, 0, 2, 2]]}} ->
                 true

               _ ->
                 false
             end)

      # Only the initial registration Commit touched orig_path1; no replacement Commit was sent.
      assert Enum.count(trace1, &match?({:call, %{member: "Commit", path: ^orig_path1}}, &1)) == 1
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50

      assert :ok = Server.cancel(server1, rec_id1)
      assert FakeDBus.active_objects(bus1) == %{}
      :ok = Server.stop(server1)

      # 2. Deadline expires while blocked in Reset()
      {bus2, server2} = start_server(sink: self(), call_timeout: 5_000)

      assert {:ok, rec_id2, {:record, _}} =
               Server.register_record(server2, %{
                 name: "mid-reset-expire.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 1>>
               })

      [orig_path2] = Map.keys(FakeDBus.active_objects(bus2))

      FakeDBus.set_script(bus2, "Reset", [
        {:callback,
         fn _call, st ->
           send(parent, {:reset_entered_2, self()})

           receive do
             :proceed_reset_2 -> :ok
           end

           {{:ok, []}, st}
         end}
      ])

      tok2 = make_ref()
      deadline2 = System.monotonic_time(:millisecond) + 30
      :ok = Server.start_update_record(server2, tok2, rec_id2, <<192, 0, 2, 2>>, 61, deadline2)
      assert_receive {:reset_entered_2, bus_pid2}

      Process.sleep(50)
      send(bus_pid2, :proceed_reset_2)

      assert_receive {:avahi_pending_reply, ^tok2, {:error, :timeout}}, 2_000

      wait_until(fn ->
        case :sys.get_state(server2).handles[rec_id2] do
          %{path: path, record_update: nil, machine: m} when path != orig_path2 ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 1>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      trace2 = FakeDBus.trace(bus2)

      refute Enum.any?(trace2, fn
               {:call, %{member: "AddRecord", args: [_, _, _, _, _, _, _, [192, 0, 2, 2]]}} ->
                 true

               _ ->
                 false
             end)

      assert Enum.count(trace2, &match?({:call, %{member: "Commit", path: ^orig_path2}}, &1)) == 1

      assert :ok = Server.cancel(server2, rec_id2)
      assert FakeDBus.active_objects(bus2) == %{}
      :ok = Server.stop(server2)
    end

    test "cancelling or expiring mid-AddRecord skips replacement Commit and restores original record" do
      parent = self()

      # 1. Cancelled via cancel_pending while blocked in AddRecord()
      {bus1, server1} = start_server(sink: self(), call_timeout: 5_000)

      assert {:ok, rec_id1, {:record, _}} =
               Server.register_record(server1, %{
                 name: "mid-add-cancel.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 1>>
               })

      [orig_path1] = Map.keys(FakeDBus.active_objects(bus1))

      FakeDBus.set_script(bus1, "AddRecord", [
        {:callback,
         fn _call, st ->
           send(parent, {:add_entered_1, self()})

           receive do
             :proceed_add_1 -> :ok
           end

           {{:ok, []}, st}
         end}
      ])

      tok1 = make_ref()
      :ok = Server.start_update_record(server1, tok1, rec_id1, <<192, 0, 2, 2>>, 61, :infinity)
      assert_receive {:add_entered_1, bus_pid1}

      :ok = Server.cancel_pending_async(server1, tok1)
      send(bus_pid1, :proceed_add_1)

      wait_until(fn ->
        case :sys.get_state(server1).handles[rec_id1] do
          %{path: path, record_update: nil, machine: m} when path != orig_path1 ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 1>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      new_path1 = :sys.get_state(server1).handles[rec_id1].path
      trace1 = FakeDBus.trace(bus1)

      # Replacement Commit on orig_path1 was NEVER sent; only rollback Commit on new_path1 ran.
      assert Enum.count(trace1, &match?({:call, %{member: "Commit", path: ^orig_path1}}, &1)) == 1
      assert Enum.count(trace1, &match?({:call, %{member: "Commit", path: ^new_path1}}, &1)) == 1
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50

      assert :ok = Server.cancel(server1, rec_id1)
      assert FakeDBus.active_objects(bus1) == %{}
      :ok = Server.stop(server1)

      # 2. Deadline expires while blocked in AddRecord()
      {bus2, server2} = start_server(sink: self(), call_timeout: 5_000)

      assert {:ok, rec_id2, {:record, _}} =
               Server.register_record(server2, %{
                 name: "mid-add-expire.local",
                 class: Flags.dns_class_in(),
                 type: Flags.dns_type_a(),
                 ttl: 120,
                 rdata: <<192, 0, 2, 1>>
               })

      [orig_path2] = Map.keys(FakeDBus.active_objects(bus2))

      FakeDBus.set_script(bus2, "AddRecord", [
        {:callback,
         fn _call, st ->
           send(parent, {:add_entered_2, self()})

           receive do
             :proceed_add_2 -> :ok
           end

           {{:ok, []}, st}
         end}
      ])

      tok2 = make_ref()
      deadline2 = System.monotonic_time(:millisecond) + 30
      :ok = Server.start_update_record(server2, tok2, rec_id2, <<192, 0, 2, 2>>, 61, deadline2)
      assert_receive {:add_entered_2, bus_pid2}

      Process.sleep(50)
      send(bus_pid2, :proceed_add_2)

      assert_receive {:avahi_pending_reply, ^tok2, {:error, :timeout}}, 2_000

      wait_until(fn ->
        case :sys.get_state(server2).handles[rec_id2] do
          %{path: path, record_update: nil, machine: m} when path != orig_path2 ->
            spec = elem(m.registration, 1)
            spec.rdata == <<192, 0, 2, 1>> and spec.ttl == 120

          _ ->
            false
        end
      end)

      new_path2 = :sys.get_state(server2).handles[rec_id2].path
      trace2 = FakeDBus.trace(bus2)

      assert Enum.count(trace2, &match?({:call, %{member: "Commit", path: ^orig_path2}}, &1)) == 1
      assert Enum.count(trace2, &match?({:call, %{member: "Commit", path: ^new_path2}}, &1)) == 1

      assert :ok = Server.cancel(server2, rec_id2)
      assert FakeDBus.active_objects(bus2) == %{}
      :ok = Server.stop(server2)
    end

    test "stalled commit times out cleanly under default opts and frees EntryGroup" do
      {bus, server} = start_server(bus_opts: [auto_establish?: false], call_timeout: 30)

      assert {:error, :timeout} = Server.register_service(server, @service_spec)
      assert FakeDBus.active_objects(bus) == %{}

      # Only the 2 daemon watches should remain
      assert map_size(FakeDBus.active_matches(bus)) == 2
      :ok = Server.stop(server)
      assert FakeDBus.active_matches(bus) == %{}
    end

    test "post-establishment EntryGroup failure and collision notify sink and free handle" do
      {bus, server} = start_server()

      assert {:ok, id1, {:service, _}} = Server.register_service(server, @service_spec)

      assert {:ok, id2, {:alias, _}} =
               Server.register_alias(server, %{name: "alias.local", address: "192.168.1.50"})

      [path1, path2] = FakeDBus.active_objects(bus) |> Map.keys() |> Enum.sort()

      # Late StateChanged(:failure) on established service
      FakeDBus.emit_signal(
        bus,
        path1,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_failure(), "daemon failure"]
      )

      assert_receive {:avahi_event, ^id1, {:error, {:avahi_failure, "daemon failure"}}}
      refute Map.has_key?(FakeDBus.active_objects(bus), path1)

      # Late StateChanged(:collision) on established alias
      FakeDBus.emit_signal(
        bus,
        path2,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:avahi_event, ^id2, {:error, :collision}}
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "post-establishment collision with auto_rename: true renames, preserves TXT, supports subsequent TXT updates and repeated renames" do
      {bus, server} = start_server(sink: self())

      # Initial collision with auto_rename: true completes registration without emitting :service_renamed
      FakeDBus.set_script(bus, "AddService", [
        {:reply, {:error, {:dbus_error, {Messages.collision_error(), "initial collision"}}}}
      ])

      assert {:ok, id, {:service, %{name: "My App #2", txt: [{"version", "1"}, "tls"]}}} =
               Server.register_service(server, @service_spec, auto_rename: true)

      refute_receive {:avahi_event, ^id, {:service_renamed, _, _}}, 50

      [path] = Map.keys(FakeDBus.active_objects(bus))

      # Successful TXT update updates the stored snapshot
      assert :ok = Server.update_service_txt(server, id, [{"version", "2"}])

      # Failed TXT update must NOT contaminate stored TXT
      FakeDBus.set_script(bus, "UpdateServiceTxt", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "txt error"}}}}
      ])

      assert {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "txt error"}}} =
               Server.update_service_txt(server, id, [{"version", "contaminated"}])

      # First late collision -> Reset -> GetAlternativeServiceName -> AddService + Subtype + Commit -> Established
      FakeDBus.emit_signal(
        bus,
        path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict 1"]
      )

      assert_receive {:avahi_event, ^id,
                      {:service_renamed,
                       %{
                         name: "My App #3",
                         type: "_http._tcp",
                         port: 4000,
                         txt: [{"version", "2"}],
                         subtypes: ["_admin"]
                       }, 1}}

      # Handle remains active and UpdateServiceTxt uses the new name "My App #3"
      assert :ok = Server.update_service_txt(server, id, [{"version", "3"}, "ready"])

      trace = FakeDBus.trace(bus)

      assert Enum.any?(trace, fn
               {:call,
                %{
                  member: "UpdateServiceTxt",
                  args: [_, _, _, "My App #3", "_http._tcp", "local", [~c"version=3", ~c"ready"]]
                }} ->
                 true

               _ ->
                 false
             end)

      # Second late collision -> renames again with latest TXT
      FakeDBus.emit_signal(
        bus,
        path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict 2"]
      )

      assert_receive {:avahi_event, ^id,
                      {:service_renamed,
                       %{
                         name: "My App #4",
                         txt: [{"version", "3"}, "ready"],
                         subtypes: ["_admin"]
                       }, 2}}

      assert :ok = Server.cancel(server, id)
      assert {:error, :not_found} = Server.cancel(server, id)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "post-establishment collision with auto_rename: false frees handle and emits :collision" do
      {bus, server} = start_server(sink: self())

      assert {:ok, id, {:service, %{name: "My App"}}} =
               Server.register_service(server, @service_spec, auto_rename: false)

      [path] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.emit_signal(
        bus,
        path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:avahi_event, ^id, {:error, :collision}}
      assert FakeDBus.active_objects(bus) == %{}
      assert {:error, :not_found} = Server.cancel(server, id)
      :ok = Server.stop(server)
    end

    test "post-establishment collision with auto_rename: true retires handle when recovery fails" do
      # 1. GetAlternativeServiceName error
      {bus1, server1} = start_server(sink: self())

      assert {:ok, id1, {:service, %{name: "My App"}}} =
               Server.register_service(server1, @service_spec, auto_rename: true)

      [path1] = Map.keys(FakeDBus.active_objects(bus1))

      FakeDBus.set_script(bus1, "GetAlternativeServiceName", [
        {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "alt name failed"}}}}
      ])

      FakeDBus.emit_signal(
        bus1,
        path1,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:avahi_event, ^id1,
                      {:error, {"org.freedesktop.Avahi.Failure", "alt name failed"}}}

      assert FakeDBus.active_objects(bus1) == %{}
      assert {:error, :not_found} = Server.cancel(server1, id1)
      :ok = Server.stop(server1)

      # 2. Max retries exceeded during late recovery
      {bus2, server2} =
        start_server(sink: self(), bus_opts: [auto_establish?: false], max_retries: 1)

      FakeDBus.set_script(bus2, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_collision(), "still colliding")
           {{:ok, []}, st}
         end}
      ])

      assert {:ok, id2, {:service, %{name: "My App"}}} =
               Server.register_service(server2, @service_spec, auto_rename: true)

      [path2] = Map.keys(FakeDBus.active_objects(bus2))

      FakeDBus.emit_signal(
        bus2,
        path2,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:avahi_event, ^id2, {:error, :collision}}
      assert FakeDBus.active_objects(bus2) == %{}
      assert {:error, :not_found} = Server.cancel(server2, id2)
      :ok = Server.stop(server2)

      # 3. EntryGroup :failure during late re-establishment
      {bus3, server3} = start_server(sink: self(), bus_opts: [auto_establish?: false])

      FakeDBus.set_script(bus3, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end},
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_failure(), "re-establish failed")
           {{:ok, []}, st}
         end}
      ])

      assert {:ok, id3, {:service, %{name: "My App"}}} =
               Server.register_service(server3, @service_spec, auto_rename: true)

      [path3] = Map.keys(FakeDBus.active_objects(bus3))

      FakeDBus.emit_signal(
        bus3,
        path3,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:avahi_event, ^id3, {:error, {:avahi_failure, "re-establish failed"}}}
      assert FakeDBus.active_objects(bus3) == %{}
      assert {:error, :not_found} = Server.cancel(server3, id3)
      :ok = Server.stop(server3)
    end

    test "update_service_txt whose deadline expires mid-call returns :timeout and preserves machine TXT" do
      parent = self()
      {bus, server} = start_server(sink: self())

      assert {:ok, id, {:service, %{name: "My App", txt: [{"version", "1"}, "tls"]}}} =
               Server.register_service(server, @service_spec, auto_rename: true)

      [path] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.set_script(bus, "UpdateServiceTxt", [
        {:callback,
         fn _call, st ->
           send(parent, {:update_txt_entered, self()})

           receive do
             :finish_update_txt -> {{:ok, []}, st}
           end
         end}
      ])

      deadline = System.monotonic_time(:millisecond) + 30

      t_upd =
        Task.async(fn ->
          Server.update_service_txt(server, id, [{"version", "stale"}], 1_000, deadline)
        end)

      assert_receive {:update_txt_entered, bus_pid}
      wait_until(fn -> System.monotonic_time(:millisecond) >= deadline end)
      send(bus_pid, :finish_update_txt)

      assert {:error, :timeout} = Task.await(t_upd, 1_000)

      assert %{
               handles: %{
                 ^id => %{machine: %{registration: {:service, %{txt: [{"version", "1"}, "tls"]}}}}
               }
             } =
               :sys.get_state(server)

      # Subsequent late collision re-adds and reports the original TXT, not the timed-out TXT.
      FakeDBus.emit_signal(
        bus,
        path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_collision(), "late conflict"]
      )

      assert_receive {:avahi_event, ^id,
                      {:service_renamed, %{name: "My App #2", txt: [{"version", "1"}, "tls"]}, 0}}

      assert :ok = Server.cancel(server, id)
      :ok = Server.stop(server)
    end
  end

  describe "option and parameter validation" do
    test "rejects invalid Server.start_link/1 options without crashing" do
      {:ok, bus} = FakeDBus.start_link()

      assert {:error, {:invalid_option, {:opts, :bad}}} = Server.start_link(:bad)

      assert {:error, {:invalid_option, {:opts, _}}} =
               Server.start_link([{:dbus, FakeDBus} | :tail])

      for bad_opts <- [
            [dbus: nil],
            [dbus: FakeDBus, dbus_opts: :not_a_list],
            [dbus: FakeDBus, dbus_opts: [bus: bus], call_timeout: -1],
            [dbus: FakeDBus, dbus_opts: [bus: bus], max_retries: -1],
            [dbus: FakeDBus, dbus_opts: [bus: bus], watch_daemon: :yes],
            [dbus: FakeDBus, dbus_opts: [bus: bus], sink: :not_a_pid]
          ] do
        assert {:error, {:invalid_option, _}} = Server.start_link(bad_opts)
      end
    end

    test "rejects missing or invalid browser/resolver params without crashing active server" do
      {bus, server} = start_server()
      {:ok, keep_id} = Server.browse_services(server, %{type: "_http._tcp"})

      assert {:error, {:invalid_option, {:type, nil}}} = Server.browse_services(server, %{})
      assert {:error, {:invalid_option, {:name, nil}}} = Server.watch_record(server, %{type: 16})
      assert {:error, {:invalid_option, {:type, nil}}} = Server.watch_record(server, %{name: "a"})
      assert {:error, {:invalid_option, {:name, nil}}} = Server.watch_host(server, %{})

      assert {:error, {:invalid_option, {:name, nil}}} =
               Server.resolve_service_meta(server, %{type: "_http._tcp"})

      assert {:error, {:invalid_option, {:address, nil}}} = Server.resolve_address(server, %{})

      assert {:error, {:invalid_option, {:timeout, -1}}} =
               Server.register_service(server, @service_spec, timeout: -1)

      # Existing handle and server remain completely healthy
      assert Process.alive?(server)
      assert map_size(FakeDBus.active_objects(bus)) == 1
      assert :ok = Server.cancel(server, keep_id)
      :ok = Server.stop(server)
    end
  end

  describe "resolvers and browsers" do
    test "resolve_service_meta waits for Found, decodes TXT, and frees resolver" do
      found_body = [
        3,
        0,
        "Web",
        "_http._tcp",
        "local",
        "web.local",
        0,
        "",
        8080,
        [~c"version=1", ~c"tls"],
        4
      ]

      {bus, server} =
        start_server(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_resolver_interface()} => [
                {:signals, [{"Found", found_body}]}
              ]
            }
          ]
        )

      assert {:ok, %{name: "Web", host: "web.local", port: 8080, txt: ["version=1", "tls"]}} =
               Server.resolve_service_meta(server, %{
                 name: "Web",
                 type: "_http._tcp",
                 domain: "local"
               })

      refute FakeDBus.state(bus).start_before_match?
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
      assert FakeDBus.active_matches(bus) == %{}
    end

    test "resolve_service_meta captures early Found signal emitted during ServiceResolverPrepare before Start()" do
      found_body = [
        11,
        0,
        "Early",
        "_http._tcp",
        "local",
        "early.local",
        0,
        "",
        8081,
        [~c"k=v"],
        13
      ]

      {bus, server} = start_server(watch_daemon: false)

      FakeDBus.set_script(bus, "ServiceResolverPrepare", [
        {:callback,
         fn _call, st ->
           id = st.next_obj_id
           path = "/Client0/ServiceResolver#{id}"
           [{conn_id, _owner}] = Map.to_list(st.connections)
           iface = Messages.service_resolver_interface()

           obj = %{conn_id: conn_id, interface: iface, started?: false}
           updated = %{st | next_obj_id: id + 1, objects: Map.put(st.objects, path, obj)}

           # Simulate Avahi 0.8 firing Found immediately upon Prepare, before
           # per-object add_match(path) or Start() runs.
           signal = %{path: path, interface: iface, member: "Found", body: found_body}

           Enum.each(updated.matches, fn {ref, %{conn_id: cid, owner: owner, rule: rule}} ->
             if Map.get(rule, :interface) == iface and not Map.has_key?(rule, :path) do
               send(owner, {:fake_dbus_signal, cid, ref, signal})
             end
           end)

           {{:ok, [path]}, updated}
         end}
      ])

      assert {:ok, %{name: "Early", host: "early.local", port: 8081, txt: ["k=v"]}} =
               Server.resolve_service_meta(server, %{
                 name: "Early",
                 type: "_http._tcp",
                 domain: "local"
               })

      refute FakeDBus.state(bus).start_before_match?
      assert FakeDBus.active_objects(bus) == %{}

      # Second resolve reuses the single connection-scoped ServiceResolver match rule
      FakeDBus.set_script(bus, {:on_start, Messages.service_resolver_interface()}, [
        {:signals, [{"Found", found_body}]}
      ])

      assert {:ok, %{name: "Early", port: 8081}} =
               Server.resolve_service_meta(server, %{
                 name: "Early",
                 type: "_http._tcp",
                 domain: "local"
               })

      iface_matches =
        FakeDBus.trace(bus)
        |> Enum.count(fn
          {:add_match, %{interface: "org.freedesktop.Avahi.ServiceResolver"} = rule} ->
            not Map.has_key?(rule, :path)

          _ ->
            false
        end)

      assert iface_matches == 1

      :ok = Server.stop(server)
      assert FakeDBus.active_matches(bus) == %{}
    end

    test "resolve_service_meta frees resolver on Failure and on timeout" do
      {bus, server} =
        start_server(
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_resolver_interface()} => [
                {:signals, [{"Failure", ["Timeout reached"]}]}
              ]
            }
          ]
        )

      assert {:error, {:avahi_failure, "Timeout reached"}} =
               Server.resolve_service_meta(server, %{name: "Gone", type: "_http._tcp"})

      assert FakeDBus.active_objects(bus) == %{}

      # Now test internal timer expiration (no signal sent)
      assert {:error, :timeout} =
               Server.resolve_service_meta(server, %{
                 name: "Silent",
                 type: "_http._tcp",
                 timeout: 20
               })

      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "resolve_address calls Server2.ResolveAddress directly" do
      {_bus, server} = start_server()

      assert {:ok, %{name: "resolved.local", address: "192.168.1.50"}} =
               Server.resolve_address(server, %{
                 interface: Flags.if_unspec(),
                 protocol: Flags.proto_inet(),
                 address: "192.168.1.50"
               })

      :ok = Server.stop(server)
    end

    test "cancel_pending with a retired integer token does not cancel an unrelated active browser with the same handle_id" do
      {bus, server} = start_server(sink: self())

      # Complete an async ResolveAddress keyed by integer token 1.
      :ok =
        Server.start_resolve_address(server, 1, %{
          interface: Flags.if_unspec(),
          protocol: Flags.proto_inet(),
          address: "192.168.1.50"
        })

      assert_receive {:avahi_pending_reply, 1, {:ok, %{name: "resolved.local"}}}

      # Start an unrelated active browser that gets handle_id 1.
      assert {:ok, 1} = Server.browse_services(server, %{type: "_http._tcp"})
      assert map_size(FakeDBus.active_objects(bus)) == 1

      # Cancelling retired token 1 MUST NOT cancel active browser handle_id 1.
      assert :ok = Server.cancel_pending(server, 1)
      assert map_size(FakeDBus.active_objects(bus)) == 1

      [path] = Map.keys(FakeDBus.active_objects(bus))

      FakeDBus.emit_signal(
        bus,
        path,
        Messages.service_browser_interface(),
        "ItemNew",
        [2, 0, "StillAlive", "_http._tcp", "local", 4]
      )

      assert_receive {:avahi_event, 1, {:item_new, %{name: "StillAlive"}}}
      assert :ok = Server.cancel(server, 1)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "cancel_pending during watcher and EntryGroup setup with infinite deadline frees objects and emits no reply" do
      parent = self()
      {bus, server} = start_server(sink: self(), watch_daemon: false, call_timeout: :infinity)

      # 1. Cancel watcher mid-ServiceBrowserPrepare while deadline is :infinity.
      FakeDBus.set_script(bus, "ServiceBrowserPrepare", [
        {:callback,
         fn _call, st ->
           send(parent, {:prepare_entered, self()})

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

      tok1 = make_ref()

      :ok =
        Server.start_watcher(server, tok1, :service_browser, %{
          type: "_http._tcp",
          deadline: :infinity
        })

      assert_receive {:prepare_entered, bus_pid1}
      :ok = Server.cancel_pending_async(server, tok1)
      send(bus_pid1, :continue)

      st1 = :sys.get_state(server)
      assert st1.handles == %{}
      assert st1.by_path == %{}
      assert st1.by_token == %{}
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50

      # 2. Cancel registration mid-AddService while deadline is :infinity.
      FakeDBus.set_script(bus, "AddService", [
        {:callback,
         fn _call, st ->
           send(parent, {:add_service_entered, self()})

           receive do
             :continue -> :ok
           end

           {{:ok, []}, st}
         end}
      ])

      tok2 = make_ref()
      :ok = Server.start_register_service(server, tok2, @service_spec, deadline: :infinity)

      assert_receive {:add_service_entered, bus_pid2}
      :ok = Server.cancel_pending_async(server, tok2)
      send(bus_pid2, :continue)

      st2 = :sys.get_state(server)
      assert st2.handles == %{}
      assert st2.by_path == %{}
      assert st2.by_token == %{}
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
      refute Enum.any?(FakeDBus.trace(bus), &match?({:call, %{member: "Commit"}}, &1))
      refute_receive {:avahi_pending_reply, ^tok2, _}, 50

      :ok = Server.stop(server)
    end

    test "object-creation calls never clip transport timeout below call_timeout and disconnect on genuine transport timeout" do
      defmodule TimeoutEnforcingDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts) do
          with {:ok, inner} <- FakeDBus.connect(opts) do
            {:ok, %{inner: inner, delays: Keyword.get(opts, :delays, %{})}}
          end
        end

        @impl true
        def close(%{inner: inner}), do: FakeDBus.close(inner)

        @impl true
        def call(%{inner: inner, delays: delays}, %{member: member} = method_call, timeout) do
          delay = Map.get(delays, member, 0)
          parent = self()
          ref = make_ref()

          spawn(fn ->
            if delay > 0, do: Process.sleep(delay)
            res = FakeDBus.call(inner, method_call, :infinity)
            send(parent, {ref, res})
          end)

          receive do
            {^ref, res} -> res
          after
            timeout -> {:error, :timeout}
          end
        end

        @impl true
        def add_match(%{inner: inner}, rule), do: FakeDBus.add_match(inner, rule)
        @impl true
        def remove_match(%{inner: inner}, ref), do: FakeDBus.remove_match(inner, ref)
        @impl true
        def handle_msg(%{inner: inner}, msg), do: FakeDBus.handle_msg(inner, msg)
      end

      # 1. Tight remaining deadline (15ms) with healthy call_timeout (500ms) while
      #    ServiceBrowserPrepare / EntryGroupNew take 40ms: transport gets full call_timeout,
      #    learns the path, immediately calls Free(), keeps connection alive, and leaks nothing.
      {:ok, bus1} = FakeDBus.start_link()

      {:ok, server1} =
        Server.start_link(
          dbus: TimeoutEnforcingDBus,
          dbus_opts: [
            bus: bus1,
            delays: %{"ServiceBrowserPrepare" => 40, "EntryGroupNew" => 40}
          ],
          sink: self(),
          call_timeout: 500,
          watch_daemon: false
        )

      tok_b = make_ref()
      deadline_b = System.monotonic_time(:millisecond) + 15

      :ok =
        Server.start_watcher(server1, tok_b, :service_browser, %{
          type: "_http._tcp",
          deadline: deadline_b
        })

      assert_receive {:avahi_pending_reply, ^tok_b, {:error, :timeout}}, 500
      assert :sys.get_state(server1).connected?
      assert FakeDBus.active_objects(bus1) == %{}
      assert FakeDBus.active_matches(bus1) == %{}

      tok_r = make_ref()
      deadline_r = System.monotonic_time(:millisecond) + 15
      :ok = Server.start_register_service(server1, tok_r, @service_spec, deadline: deadline_r)

      assert_receive {:avahi_pending_reply, ^tok_r, {:error, :timeout}}, 500
      assert :sys.get_state(server1).connected?
      assert FakeDBus.active_objects(bus1) == %{}
      assert FakeDBus.active_matches(bus1) == %{}
      :ok = Server.stop(server1)

      # 2. Genuine transport timeout on ServiceBrowserPrepare (delay > call_timeout):
      #    Server closes D-Bus connection so Avahi reclaims any potentially orphaned object.
      {:ok, bus2} = FakeDBus.start_link()

      {:ok, server2} =
        Server.start_link(
          dbus: TimeoutEnforcingDBus,
          dbus_opts: [bus: bus2, delays: %{"ServiceBrowserPrepare" => 80}],
          sink: self(),
          call_timeout: 25,
          watch_daemon: false
        )

      tok_t1 = make_ref()
      :ok = Server.start_watcher(server2, tok_t1, :service_browser, %{type: "_http._tcp"})

      assert_receive {:avahi_disconnected, {:creation_timeout, "ServiceBrowserPrepare"}}, 500
      assert_receive {:avahi_pending_reply, ^tok_t1, {:error, :timeout}}, 500
      refute :sys.get_state(server2).connected?
      Process.sleep(100)
      assert FakeDBus.active_objects(bus2) == %{}
      assert FakeDBus.active_matches(bus2) == %{}
      :ok = Server.stop(server2)

      # 3. Genuine transport timeout on EntryGroupNew (delay > call_timeout):
      #    Server closes D-Bus connection and leaves zero orphaned EntryGroups.
      {:ok, bus3} = FakeDBus.start_link()

      {:ok, server3} =
        Server.start_link(
          dbus: TimeoutEnforcingDBus,
          dbus_opts: [bus: bus3, delays: %{"EntryGroupNew" => 80}],
          sink: self(),
          call_timeout: 25,
          watch_daemon: false
        )

      tok_t2 = make_ref()
      :ok = Server.start_register_service(server3, tok_t2, @service_spec)

      assert_receive {:avahi_disconnected, {:creation_timeout, "EntryGroupNew"}}, 500
      assert_receive {:avahi_pending_reply, ^tok_t2, {:error, :timeout}}, 500
      refute :sys.get_state(server3).connected?
      Process.sleep(100)
      assert FakeDBus.active_objects(bus3) == %{}
      assert FakeDBus.active_matches(bus3) == %{}
      :ok = Server.stop(server3)
    end

    test "direct synchronous calls with finite timeout reject expired queued requests on resume without leaking" do
      {bus, server} =
        start_server(
          watch_daemon: false,
          bus_opts: [
            scripts: %{
              {:on_start, Messages.service_browser_interface()} => [
                {:signals, [{"AllForNow", []}]}
              ]
            }
          ]
        )

      :sys.suspend(server)

      try do
        assert {:error, :timeout} = Server.browse_services(server, %{type: "_http._tcp"}, 10)
        assert {:error, :timeout} = Server.register_service(server, @service_spec, [], 10)

        assert {:error, :timeout} =
                 Server.resolve_service_meta(
                   server,
                   %{name: "Web", type: "_http._tcp", domain: "local"},
                   10
                 )

        Process.sleep(30)
      after
        :sys.resume(server)
      end

      st = :sys.get_state(server)
      assert st.handles == %{}
      assert st.by_path == %{}
      assert st.by_match_ref == %{}
      assert st.by_token == %{}
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}

      trace = FakeDBus.trace(bus)
      refute Enum.any?(trace, &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "EntryGroupNew"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "ServiceResolverPrepare"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "Start"}}, &1))
      refute_receive {:avahi_event, _, _}, 50

      :ok = Server.stop(server)
    end

    test "synchronous cancel_pending/3 waits for Free() rollback and cancelled Start() failures emit no pending reply" do
      parent = self()
      {bus, server} = start_server(sink: self(), watch_daemon: false, call_timeout: :infinity)

      # 1. Synchronous cancel_pending/3 must NOT return :ok until Free() completes.
      FakeDBus.set_script(bus, "ServiceBrowserPrepare", [
        {:callback,
         fn _call, st ->
           send(parent, {:prepare_entered, self()})

           receive do
             :continue_prepare -> :ok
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

      FakeDBus.set_script(bus, "Free", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:free_entered, self()})

           receive do
             :continue_free -> :ok
           end

           {{:ok, []}, %{st | objects: Map.delete(st.objects, path)}}
         end}
      ])

      tok1 = make_ref()

      :ok =
        Server.start_watcher(server, tok1, :service_browser, %{
          type: "_http._tcp",
          deadline: :infinity
        })

      assert_receive {:prepare_entered, bus_pid1}
      cancel_task = Task.async(fn -> Server.cancel_pending(server, tok1, 5_000) end)

      # Give the sync cancel call a moment to queue in Avahi.Server's mailbox, then release Prepare.
      Process.sleep(15)
      send(bus_pid1, :continue_prepare)

      assert_receive {:free_entered, bus_pid_free}
      cancel_ref = cancel_task.ref
      refute_receive {^cancel_ref, :ok}, 50

      send(bus_pid_free, :continue_free)
      assert :ok = Task.await(cancel_task, 1_000)
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50

      # 2. Cancellation during a failing Start() suppresses {:avahi_pending_reply, token, {:error, _}}.
      FakeDBus.set_script(bus, "Start", [
        {:callback,
         fn _call, st ->
           send(parent, {:start_entered, self()})

           receive do
             :continue_start -> :ok
           end

           {{:error, :timeout}, st}
         end}
      ])

      tok2 = make_ref()

      :ok =
        Server.start_watcher(server, tok2, :service_browser, %{
          type: "_http._tcp",
          deadline: :infinity
        })

      assert_receive {:start_entered, bus_pid2}
      cancel_task2 = Task.async(fn -> Server.cancel_pending(server, tok2, 5_000) end)
      Process.sleep(15)
      send(bus_pid2, :continue_start)

      assert :ok = Task.await(cancel_task2, 1_000)
      st = :sys.get_state(server)
      assert st.handles == %{}
      assert st.by_path == %{}
      assert st.by_match_ref == %{}
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
      refute_receive {:avahi_pending_reply, ^tok2, _}, 50

      :ok = Server.stop(server)
    end

    test "failed rollback Free() or remove_match disconnects D-Bus so no orphaned Avahi object survives" do
      # 1. Start() completes past expiry and rollback Free() times out (without deleting object).
      {bus1, server1} = start_server(sink: self(), watch_daemon: false)

      FakeDBus.set_script(bus1, "Start", [
        {:callback,
         fn _call, st ->
           Process.sleep(30)
           {{:ok, []}, st}
         end}
      ])

      FakeDBus.set_script(bus1, "Free", [{:reply, {:error, :timeout}}])

      tok1 = make_ref()

      :ok =
        Server.start_watcher(server1, tok1, :service_browser, %{
          type: "_http._tcp",
          deadline: System.monotonic_time(:millisecond) + 10
        })

      assert_receive {:avahi_disconnected, {:cleanup_failed, {:free, :timeout}}}, 500
      assert_receive {:avahi_pending_reply, ^tok1, {:error, :timeout}}, 500
      refute :sys.get_state(server1).connected?
      assert FakeDBus.active_objects(bus1) == %{}
      assert FakeDBus.active_matches(bus1) == %{}
      :ok = Server.stop(server1)

      # 2. EntryGroup timeout rollback whose Free() times out also disconnects D-Bus.
      {bus2, server2} =
        start_server(
          sink: self(),
          watch_daemon: false,
          bus_opts: [auto_establish?: false],
          call_timeout: 25
        )

      FakeDBus.set_script(bus2, "Free", [{:reply, {:error, :timeout}}])

      tok2 = make_ref()
      :ok = Server.start_register_service(server2, tok2, @service_spec)

      assert_receive {:avahi_disconnected, {:cleanup_failed, {:free, :timeout}}}, 500
      assert_receive {:avahi_pending_reply, ^tok2, {:error, :timeout}}, 500
      refute :sys.get_state(server2).connected?
      assert FakeDBus.active_objects(bus2) == %{}
      assert FakeDBus.active_matches(bus2) == %{}
      :ok = Server.stop(server2)

      # 3. Rollback remove_match failure on a live connection also disconnects D-Bus.
      defmodule FailRemoveMatchDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts), do: FakeDBus.connect(opts)
        @impl true
        def close(conn), do: FakeDBus.close(conn)
        @impl true
        def call(conn, call, timeout), do: FakeDBus.call(conn, call, timeout)
        @impl true
        def add_match(conn, rule), do: FakeDBus.add_match(conn, rule)
        @impl true
        def remove_match(_conn, _ref), do: {:error, :remove_failed}
        @impl true
        def handle_msg(conn, msg), do: FakeDBus.handle_msg(conn, msg)
      end

      {:ok, bus3} = FakeDBus.start_link()

      {:ok, server3} =
        Server.start_link(
          dbus: FailRemoveMatchDBus,
          dbus_opts: [bus: bus3],
          sink: self(),
          watch_daemon: false
        )

      FakeDBus.set_script(bus3, "Start", [{:reply, {:error, :start_failed}}])
      tok3 = make_ref()
      :ok = Server.start_watcher(server3, tok3, :service_browser, %{type: "_http._tcp"})

      assert_receive {:avahi_disconnected, {:cleanup_failed, {:remove_match, :remove_failed}}},
                     500

      assert_receive {:avahi_pending_reply, ^tok3, {:error, :start_failed}}, 500
      refute :sys.get_state(server3).connected?
      assert FakeDBus.active_objects(bus3) == %{}
      assert FakeDBus.active_matches(bus3) == %{}
      :ok = Server.stop(server3)
    end

    test "explicit :deadline is intersected with finite synchronous call budgets on suspended server" do
      {bus, server} = start_server(watch_daemon: false)

      assert {:ok, reg_id, {:service, _}} = Server.register_service(server, @service_spec)
      far_future = System.monotonic_time(:millisecond) + 60_000

      :sys.suspend(server)

      try do
        assert {:error, :timeout} =
                 Server.browse_services(server, %{type: "_http._tcp", deadline: :infinity}, 10)

        assert {:error, :timeout} =
                 Server.browse_services(server, %{type: "_http._tcp", deadline: far_future}, 10)

        assert {:error, :timeout} =
                 Server.register_service(server, @service_spec, [deadline: :infinity], 10)

        assert {:error, :timeout} =
                 Server.resolve_service_meta(
                   server,
                   %{name: "Web", type: "_http._tcp", domain: "local", deadline: :infinity},
                   10
                 )

        assert {:error, :timeout} =
                 Server.update_service_txt(server, reg_id, [{"stale", "1"}], 10, far_future)

        Process.sleep(30)
      after
        :sys.resume(server)
      end

      st = :sys.get_state(server)
      assert Map.keys(st.handles) == [reg_id]
      assert map_size(FakeDBus.active_objects(bus)) == 1
      assert map_size(FakeDBus.active_matches(bus)) == 1

      trace = FakeDBus.trace(bus)
      refute Enum.any?(trace, &match?({:call, %{member: "ServiceBrowserPrepare"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "ServiceResolverPrepare"}}, &1))
      refute Enum.any?(trace, &match?({:call, %{member: "UpdateServiceTxt"}}, &1))
      assert Enum.count(trace, &match?({:call, %{member: "EntryGroupNew"}}, &1)) == 1

      assert :ok = Server.cancel(server, reg_id)
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end

    test "queued ESTABLISHED signal processed after deadline expiry rolls back EntryGroup cleanly" do
      {bus, server} =
        start_server(
          sink: self(),
          watch_daemon: false,
          bus_opts: [auto_establish?: false]
        )

      tok = make_ref()
      deadline = System.monotonic_time(:millisecond) + 40
      :ok = Server.start_register_service(server, tok, @service_spec, deadline: deadline)

      wait_until(fn -> map_size(FakeDBus.active_objects(bus)) == 1 end)
      [eg_path] = Map.keys(FakeDBus.active_objects(bus))

      :sys.suspend(server)

      try do
        # Queue ESTABLISHED before the deadline expires, then wait past expiry before resuming.
        FakeDBus.emit_signal(
          bus,
          eg_path,
          Messages.entry_group_interface(),
          "StateChanged",
          [Flags.entry_group_established(), ""]
        )

        Process.sleep(60)
      after
        :sys.resume(server)
      end

      assert_receive {:avahi_pending_reply, ^tok, {:error, :timeout}}, 500
      st = :sys.get_state(server)
      assert st.handles == %{}
      assert st.by_path == %{}
      assert st.by_token == %{}
      assert st.by_match_ref == %{}
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
      assert Enum.any?(FakeDBus.trace(bus), &match?({:call, %{member: "Free"}}, &1))
      refute_receive {:avahi_pending_reply, ^tok, _}, 50

      :ok = Server.stop(server)
    end

    test "synchronous cancel_pending/3 during timeout Free() rollback or disconnected AddService emits zero stray error replies" do
      parent = self()

      # 1. Cancellation queued during timeout rollback in Free() suppresses {:error, :timeout}.
      {bus1, server1} = start_server(sink: self(), watch_daemon: false)

      FakeDBus.set_script(bus1, "Start", [
        {:callback,
         fn _call, st ->
           Process.sleep(30)
           {{:ok, []}, st}
         end}
      ])

      FakeDBus.set_script(bus1, "Free", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:timeout_free_entered, self()})

           receive do
             :continue_free -> :ok
           end

           {{:ok, []}, %{st | objects: Map.delete(st.objects, path)}}
         end}
      ])

      tok1 = make_ref()

      :ok =
        Server.start_watcher(server1, tok1, :service_browser, %{
          type: "_http._tcp",
          deadline: System.monotonic_time(:millisecond) + 10
        })

      assert_receive {:timeout_free_entered, bus_pid1}, 500
      cancel_task1 = Task.async(fn -> Server.cancel_pending(server1, tok1, 5_000) end)
      cancel_ref1 = cancel_task1.ref
      refute_receive {^cancel_ref1, :ok}, 40

      send(bus_pid1, :continue_free)
      assert :ok = Task.await(cancel_task1, 1_000)
      assert FakeDBus.active_objects(bus1) == %{}
      assert FakeDBus.active_matches(bus1) == %{}
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50
      :ok = Server.stop(server1)

      # 2. Cancellation queued during disconnected AddService suppresses {:error, :disconnected}.
      {bus2, server2} =
        start_server(sink: self(), watch_daemon: false, call_timeout: :infinity)

      FakeDBus.set_script(bus2, "AddService", [
        {:callback,
         fn _call, st ->
           send(parent, {:add_service_entered, self()})

           receive do
             :continue_disconnect -> :ok
           end

           {{:error, :disconnected}, st}
         end}
      ])

      tok2 = make_ref()
      :ok = Server.start_register_service(server2, tok2, @service_spec, deadline: :infinity)

      assert_receive {:add_service_entered, bus_pid2}, 500
      cancel_task2 = Task.async(fn -> Server.cancel_pending(server2, tok2, 5_000) end)
      Process.sleep(15)
      send(bus_pid2, :continue_disconnect)

      assert :ok = Task.await(cancel_task2, 1_000)
      assert_receive {:avahi_disconnected, :disconnected}, 500
      refute :sys.get_state(server2).connected?
      assert FakeDBus.active_objects(bus2) == %{}
      assert FakeDBus.active_matches(bus2) == %{}
      refute_receive {:avahi_pending_reply, ^tok2, _}, 50
      :ok = Server.stop(server2)
    end

    test "EntryGroup timeout cleanup with sync cancel_pending/3 queued during blocked Free() emits no stray timeout" do
      parent = self()

      {bus, server} =
        start_server(
          sink: self(),
          watch_daemon: false,
          bus_opts: [auto_establish?: false]
        )

      FakeDBus.set_script(bus, "Free", [
        {:callback,
         fn %{path: path}, st ->
           send(parent, {:eg_timeout_free_entered, self()})

           receive do
             :continue_free -> :ok
           end

           {{:ok, []}, %{st | objects: Map.delete(st.objects, path)}}
         end}
      ])

      tok = make_ref()
      deadline = System.monotonic_time(:millisecond) + 25
      :ok = Server.start_register_service(server, tok, @service_spec, deadline: deadline)

      assert_receive {:eg_timeout_free_entered, bus_pid}, 500
      cancel_task = Task.async(fn -> Server.cancel_pending(server, tok, 5_000) end)
      cancel_ref = cancel_task.ref
      refute_receive {^cancel_ref, :ok}, 40

      send(bus_pid, :continue_free)
      assert :ok = Task.await(cancel_task, 1_000)
      assert FakeDBus.active_objects(bus) == %{}
      assert FakeDBus.active_matches(bus) == %{}
      refute_receive {:avahi_pending_reply, ^tok, _}, 50
      :ok = Server.stop(server)
    end

    test "resolver remove_match failure during explicit cancel or timeout emits zero duplicate or cancelled replies" do
      defmodule FailResolverRemoveMatchDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts), do: FakeDBus.connect(opts)
        @impl true
        def close(conn), do: FakeDBus.close(conn)
        @impl true
        def call(conn, call, timeout), do: FakeDBus.call(conn, call, timeout)
        @impl true
        def add_match(conn, rule), do: FakeDBus.add_match(conn, rule)
        @impl true
        def remove_match(_conn, _ref), do: {:error, :remove_match_failed}
        @impl true
        def handle_msg(conn, msg), do: FakeDBus.handle_msg(conn, msg)
      end

      # 1. Explicit cancel_pending/3 on active ServiceResolver with failing remove_match:
      #    disconnects cleanly, returns :ok, and emits ZERO stray {:error, :disconnected}.
      {:ok, bus1} = FakeDBus.start_link()

      {:ok, server1} =
        Server.start_link(
          dbus: FailResolverRemoveMatchDBus,
          dbus_opts: [bus: bus1],
          sink: self(),
          watch_daemon: false
        )

      tok1 = make_ref()

      :ok =
        Server.start_resolve_service_meta(server1, tok1, %{
          name: "Web",
          type: "_http._tcp",
          domain: "local",
          deadline: :infinity
        })

      wait_until(fn -> map_size(FakeDBus.active_objects(bus1)) == 1 end)

      assert :ok = Server.cancel_pending(server1, tok1, 5_000)

      assert_receive {:avahi_disconnected,
                      {:cleanup_failed, {:remove_match, :remove_match_failed}}},
                     500

      refute :sys.get_state(server1).connected?
      assert FakeDBus.active_objects(bus1) == %{}
      assert FakeDBus.active_matches(bus1) == %{}
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50
      :ok = Server.stop(server1)

      # 2. ServiceResolver timeout with failing remove_match:
      #    disconnects cleanly and emits ONLY {:error, :timeout} (no duplicate :disconnected).
      {:ok, bus2} = FakeDBus.start_link()

      {:ok, server2} =
        Server.start_link(
          dbus: FailResolverRemoveMatchDBus,
          dbus_opts: [bus: bus2],
          sink: self(),
          watch_daemon: false
        )

      tok2 = make_ref()

      :ok =
        Server.start_resolve_service_meta(server2, tok2, %{
          name: "Web",
          type: "_http._tcp",
          domain: "local",
          deadline: System.monotonic_time(:millisecond) + 25
        })

      assert_receive {:avahi_disconnected,
                      {:cleanup_failed, {:remove_match, :remove_match_failed}}},
                     500

      assert_receive {:avahi_pending_reply, ^tok2, {:error, :timeout}}, 500
      refute_receive {:avahi_pending_reply, ^tok2, _}, 50
      refute :sys.get_state(server2).connected?
      assert FakeDBus.active_objects(bus2) == %{}
      assert FakeDBus.active_matches(bus2) == %{}
      :ok = Server.stop(server2)
    end

    test "cancelled queued start_watcher after disconnect and cancelled ResolveAddress timeout emit zero stray replies" do
      parent = self()

      # 1. Queued start_watcher arriving after disconnect with cancel_pending/3 queued behind it.
      {bus1, server1} = start_server(sink: self(), watch_daemon: false)
      FakeDBus.disconnect(bus1, :closed)
      assert_receive {:avahi_disconnected, :closed}, 500
      refute :sys.get_state(server1).connected?

      tok1 = make_ref()
      :sys.suspend(server1)
      :ok = Server.start_watcher(server1, tok1, :service_browser, %{type: "_http._tcp"})
      cancel_task1 = Task.async(fn -> Server.cancel_pending(server1, tok1, 5_000) end)
      Process.sleep(15)
      :sys.resume(server1)

      assert :ok = Task.await(cancel_task1, 1_000)
      refute_receive {:avahi_pending_reply, ^tok1, _}, 50
      :ok = Server.stop(server1)

      # 2. ResolveAddress expiring during start_call with blocking cancel_call and sync cancel_pending/3.
      defmodule BlockingCancelCallDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts) do
          with {:ok, inner} <- FakeDBus.connect(opts) do
            {:ok, %{inner: inner, test_pid: Keyword.fetch!(opts, :test_pid)}}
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
        def handle_msg(%{inner: inner}, msg), do: FakeDBus.handle_msg(inner, msg)

        @impl true
        def start_call(%{inner: inner}, call, timeout, tok) do
          Process.sleep(30)
          FakeDBus.start_call(inner, call, timeout, tok)
        end

        @impl true
        def cancel_call(%{inner: inner, test_pid: test_pid}, ref) do
          send(test_pid, {:cancel_call_entered, self()})

          receive do
            :continue_cancel_call -> :ok
          end

          FakeDBus.cancel_call(inner, ref)
        end
      end

      {:ok, bus2} = FakeDBus.start_link()
      FakeDBus.set_script(bus2, "ResolveAddress", [{:stall, parent}])

      {:ok, server2} =
        Server.start_link(
          dbus: BlockingCancelCallDBus,
          dbus_opts: [bus: bus2, test_pid: parent],
          sink: self(),
          watch_daemon: false
        )

      tok2 = make_ref()

      :ok =
        Server.start_resolve_address(server2, tok2, %{
          address: "192.168.1.50",
          deadline: System.monotonic_time(:millisecond) + 10
        })

      assert_receive {:cancel_call_entered, worker_pid}, 500
      cancel_task2 = Task.async(fn -> Server.cancel_pending(server2, tok2, 5_000) end)
      cancel_ref2 = cancel_task2.ref
      refute_receive {^cancel_ref2, :ok}, 40

      send(worker_pid, :continue_cancel_call)
      assert :ok = Task.await(cancel_task2, 1_000)
      assert FakeDBus.active_calls(bus2) == %{}
      refute_receive {:avahi_pending_reply, ^tok2, _}, 50
      :ok = Server.stop(server2)
    end

    test "queued ResolveAddress success processed after deadline expiry returns :timeout instead of :ok" do
      parent = self()

      # 1. Async start_call/4 transport path: 200ms deadline, 2_000ms call budget.
      {bus1, server1} = start_server(sink: self(), watch_daemon: false)
      FakeDBus.set_script(bus1, "ResolveAddress", [{:stall, parent}])

      deadline1 = System.monotonic_time(:millisecond) + 200

      task1 =
        Task.async(fn ->
          Server.resolve_address(
            server1,
            %{address: "192.168.1.50", deadline: deadline1},
            2_000
          )
        end)

      assert_receive {:fake_dbus_stalled_call, call_ref, _cid, _pid, _tok}, 500

      :sys.suspend(server1)

      try do
        assert :ok =
                 FakeDBus.reply_call(
                   bus1,
                   call_ref,
                   {:ok, [-1, -1, 0, "192.168.1.50", "late.local", 0]}
                 )

        Process.sleep(230)
      after
        :sys.resume(server1)
      end

      assert {:error, :timeout} = Task.await(task1, 2_000)
      assert :sys.get_state(server1).pending_calls == %{}
      :ok = Server.stop(server1)

      # 2. Sync-only transport path (without start_call/4): same expiry check on queued worker reply.
      defmodule DelayedSyncResolveDBus do
        @behaviour Zeroconf.Avahi.DBus
        alias Zeroconf.Avahi.Test.FakeDBus

        @impl true
        def connect(opts), do: FakeDBus.connect(opts)
        @impl true
        def close(conn), do: FakeDBus.close(conn)

        @impl true
        def call(conn, %{member: "ResolveAddress"} = call, timeout) do
          FakeDBus.call(conn, call, timeout)
        end

        def call(conn, call, timeout), do: FakeDBus.call(conn, call, timeout)

        @impl true
        def add_match(conn, rule), do: FakeDBus.add_match(conn, rule)
        @impl true
        def remove_match(conn, ref), do: FakeDBus.remove_match(conn, ref)
        @impl true
        def handle_msg(conn, msg), do: FakeDBus.handle_msg(conn, msg)
      end

      {:ok, bus2} = FakeDBus.start_link()

      FakeDBus.set_script(bus2, "ResolveAddress", [
        {:callback,
         fn %{args: [iface, proto, addr, flags]}, st ->
           send(parent, {:sync_resolve_entered, self()})

           receive do
             :continue_sync_resolve -> :ok
           end

           {{:ok, [iface, proto, proto, addr, "late-sync.local", flags]}, st}
         end}
      ])

      {:ok, server2} =
        Server.start_link(
          dbus: DelayedSyncResolveDBus,
          dbus_opts: [bus: bus2],
          sink: self(),
          watch_daemon: false
        )

      deadline2 = System.monotonic_time(:millisecond) + 200

      task2 =
        Task.async(fn ->
          Server.resolve_address(
            server2,
            %{address: "192.168.1.51", deadline: deadline2},
            2_000
          )
        end)

      assert_receive {:sync_resolve_entered, bus_pid2}, 500
      :sys.suspend(server2)

      try do
        send(bus_pid2, :continue_sync_resolve)
        Process.sleep(230)
      after
        :sys.resume(server2)
      end

      assert {:error, :timeout} = Task.await(task2, 2_000)
      assert :sys.get_state(server2).pending_calls == %{}
      :ok = Server.stop(server2)
    end

    test "failed cleanup of unpublished EntryGroup with default sink emits no stray avahi_event while preserving established handle notifications" do
      # 1. Pending EntryGroup cancellation with failed Free() (default sink: nil):
      #    cancel_pending/3 returns :ok, existing established handle gets {:error, :disconnected},
      #    and caller receives ZERO {:avahi_event, unpublished_id, _} messages.
      {bus1, server1} =
        start_server(watch_daemon: false, bus_opts: [auto_establish?: false])

      FakeDBus.set_script(bus1, "Commit", [
        {:callback,
         fn %{path: path}, st ->
           send_state(st, path, Flags.entry_group_established(), "")
           {{:ok, []}, st}
         end}
      ])

      assert {:ok, est_id, {:service, _}} =
               Server.register_service(server1, %{@service_spec | name: "Established"})

      # Start an unpublished pending EntryGroup owned by self() and make its Free() time out.
      tok = make_ref()

      :ok =
        Server.start_register_service(
          server1,
          tok,
          %{@service_spec | name: "Unpublished"},
          deadline: :infinity
        )

      wait_until(fn -> map_size(FakeDBus.active_objects(bus1)) == 2 end)
      FakeDBus.set_script(bus1, "Free", [{:reply, {:error, :timeout}}])

      assert :ok = Server.cancel_pending(server1, tok, 5_000)
      assert_receive {:avahi_event, ^est_id, {:error, :disconnected}}, 500
      refute_receive {:avahi_event, _, _}, 50
      refute_receive {:avahi_pending_reply, ^tok, _}, 50
      refute :sys.get_state(server1).connected?
      assert FakeDBus.active_objects(bus1) == %{}
      assert FakeDBus.active_matches(bus1) == %{}
      :ok = Server.stop(server1)

      # 2. Pending synchronous EntryGroup registration timeout with failed Free() (default sink: nil):
      #    caller receives {:error, :timeout} and ZERO {:avahi_event, unpublished_id, _} messages.
      {bus2, server2} =
        start_server(
          watch_daemon: false,
          bus_opts: [auto_establish?: false],
          call_timeout: 25
        )

      FakeDBus.set_script(bus2, "Free", [{:reply, {:error, :timeout}}])

      assert {:error, :timeout} = Server.register_service(server2, @service_spec)
      refute_receive {:avahi_event, _, _}, 50
      refute :sys.get_state(server2).connected?
      assert FakeDBus.active_objects(bus2) == %{}
      assert FakeDBus.active_matches(bus2) == %{}
      :ok = Server.stop(server2)
    end

    test "ignores malformed signals and frees browser on Failure signal" do
      {bus, server} = start_server()
      {:ok, id} = Server.browse_domains(server, %{browser_type: Flags.domain_browser_browse()})
      [path] = Map.keys(FakeDBus.active_objects(bus))

      # Malformed body must not crash server
      FakeDBus.emit_signal(bus, path, Messages.domain_browser_interface(), "ItemNew", ["bad"])

      # Valid signal still works
      FakeDBus.emit_signal(
        bus,
        path,
        Messages.domain_browser_interface(),
        "ItemNew",
        [0, 0, "local", 4]
      )

      assert_receive {:avahi_event, ^id, {:item_new, %{domain: "local"}}}

      # Failure frees the browser automatically
      FakeDBus.emit_signal(
        bus,
        path,
        Messages.domain_browser_interface(),
        "Failure",
        ["daemon error"]
      )

      assert_receive {:avahi_event, ^id, {:error, {:avahi_failure, "daemon error"}}}
      assert FakeDBus.active_objects(bus) == %{}
      :ok = Server.stop(server)
    end
  end

  describe "disconnect and daemon restart handling" do
    test "D-Bus disconnect notifies pending waiters, sinks, and clears all handles" do
      {bus, server} = start_server(sink: self(), bus_opts: [auto_establish?: false])
      {:ok, _browser_id} = Server.browse_services(server, %{type: "_http._tcp"})

      # Start an async pending registration
      task = Task.async(fn -> Server.register_service(server, @service_spec) end)

      # Wait until EntryGroup is created on FakeDBus
      wait_until(fn -> map_size(FakeDBus.active_objects(bus)) == 2 end)

      FakeDBus.disconnect(bus, :socket_closed)

      assert {:error, :disconnected} = Task.await(task)
      assert_receive {:avahi_disconnected, :socket_closed}

      # Subsequent calls fail cleanly with :disconnected
      assert {:error, :disconnected} = Server.browse_services(server, %{type: "_http._tcp"})
      :ok = Server.stop(server)
    end

    test "NameOwnerChanged for org.freedesktop.Avahi triggers disconnect" do
      {bus, server} = start_server(sink: self())
      {:ok, _id} = Server.browse_services(server, %{type: "_http._tcp"})

      FakeDBus.emit_signal(
        bus,
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameOwnerChanged",
        ["org.freedesktop.Avahi", ":1.10", ":1.11"]
      )

      assert_receive {:avahi_disconnected, {:avahi_daemon_restarted, ":1.11"}}
      assert {:error, :disconnected} = Server.browse_services(server, %{type: "_http._tcp"})
      :ok = Server.stop(server)
    end

    test "Server2 StateChanged(:failure) frees objects on bus and triggers disconnect" do
      {bus, server} = start_server(sink: self())
      {:ok, _id} = Server.browse_services(server, %{type: "_http._tcp"})

      FakeDBus.emit_signal(
        bus,
        "/",
        Messages.server2_interface(),
        "StateChanged",
        [Flags.server_failure(), "daemon failure"]
      )

      assert_receive {:avahi_disconnected, {:avahi_server_failure, "daemon failure"}}
      assert FakeDBus.active_objects(bus) == %{}
      trace = FakeDBus.trace(bus)
      assert Enum.any?(trace, &match?({:call, %{member: "Free"}}, &1))
      :ok = Server.stop(server)
    end
  end

  defp send_state(bus_state, path, eg_state, error) do
    signal = %{
      path: path,
      interface: Messages.entry_group_interface(),
      member: "StateChanged",
      body: [eg_state, error]
    }

    Enum.each(bus_state.matches, fn {ref, %{conn_id: conn_id, owner: owner, rule: rule}} ->
      if Map.get(rule, :path) == path and
           Map.get(rule, :interface) == Messages.entry_group_interface() do
        send(owner, {:fake_dbus_signal, conn_id, ref, signal})
      end
    end)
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
