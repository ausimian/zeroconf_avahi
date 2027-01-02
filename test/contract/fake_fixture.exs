defmodule Zeroconf.Avahi.Contract.FakeFixture do
  @moduledoc """
  `Zeroconf.Contract.Fixture` adapter running the shared deterministic contract
  suite against `Zeroconf.Avahi` backed by `Zeroconf.Avahi.Test.FakeDBus`.
  """

  @behaviour Zeroconf.Contract.Fixture

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.Test.FakeDBus
  alias Zeroconf.Codec.{Rdata, Txt}
  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Instance, Record}

  @impl Zeroconf.Contract.Fixture
  def capabilities do
    %{
      reconfirm_record: false,
      supervision_restart: true,
      stall_registration: true,
      stall_resolve_address: true,
      supports_stalled_lookup: true,
      supports_stalled_registration_late_reply: true,
      tracks_server_abandoned_pending: false,
      dual_stack_coalescing: true,
      async_update_record_errors: false,
      observed_record_ttl: nil,
      validate_backend_opts: true,
      conflicting_reverse_ptr: true
    }
  end

  @impl Zeroconf.Contract.Fixture
  def start_server(opts) do
    {:ok, scripts} = Agent.start_link(fn -> %{} end)
    auto_establish? = Keyword.get(opts, :auto_establish, true)
    {:ok, bus} = FakeDBus.start_link(auto_establish?: auto_establish?)
    install_scripts(bus, scripts)

    extra_backend_opts = Keyword.get(opts, :extra_backend_opts, [])

    backend_opts =
      ([dbus: FakeDBus, dbus_opts: [bus: bus]] ++ extra_backend_opts)
      |> maybe_put_timeout(opts)

    if Keyword.get(opts, :supervised, false) do
      children = [{Zeroconf, backend: Zeroconf.Avahi, backend_opts: backend_opts}]
      {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
      [{_, zc, :worker, _}] = Supervisor.which_children(sup)
      {:ok, %{zc: zc, supervisor: sup, bus: bus, scripts: scripts}}
    else
      case Zeroconf.start_link(backend: Zeroconf.Avahi, backend_opts: backend_opts) do
        {:ok, zc} ->
          {:ok, %{zc: zc, supervisor: nil, bus: bus, scripts: scripts}}

        {:error, reason} ->
          Helpers.stop_safely(bus)
          Helpers.stop_safely(scripts)
          {:error, reason}
      end
    end
  end

  @impl Zeroconf.Contract.Fixture
  def stop_server(%{zc: zc, supervisor: sup, bus: bus, scripts: scripts}) do
    if is_pid(sup), do: Helpers.stop_safely(sup), else: Helpers.stop_safely(zc)
    Helpers.stop_safely(bus)
    Helpers.stop_safely(scripts)
  end

  @impl Zeroconf.Contract.Fixture
  def resource_counts(%{zc: zc, bus: bus}) do
    %{backend_state: bs} = :sys.get_state(zc)
    %{handles: server_handles} = :sys.get_state(bs.server)

    pending_ops =
      map_size(bs.pending) +
        map_size(bs.pending_child_tokens) +
        map_size(bs.pending_host_handles) +
        map_size(FakeDBus.active_calls(bus))

    %{
      backend_handles: max(map_size(bs.active_handles), map_size(server_handles)),
      daemon_handles: map_size(FakeDBus.active_objects(bus)),
      pending_ops: pending_ops
    }
  end

  @impl Zeroconf.Contract.Fixture
  def baseline_monitor_pids(_zc), do: []

  @impl Zeroconf.Contract.Fixture
  def capture_handle(%{zc: zc}, ref) when is_reference(ref) do
    {path, interface} = lookup_avahi_object!(zc, ref)
    {:captured, path, interface}
  end

  @impl Zeroconf.Contract.Fixture
  def script_service_collision(%{scripts: scripts}, name) do
    put_script(scripts, {:service_collision, name}, true)
  end

  @impl Zeroconf.Contract.Fixture
  def script_record_collision(%{scripts: scripts}, name) do
    put_script(scripts, {:record_collision, name}, true)
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_service(%{bus: bus}, %Instance{} = inst, response) do
    signals = encode_service_resolver_signals(inst, response)

    FakeDBus.set_script(bus, {:on_start, Messages.service_resolver_interface()}, [
      {:signals, signals}
    ])
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_host(%{bus: bus}, hostname, :stall) do
    FakeDBus.set_script(bus, {:on_start, Messages.record_browser_interface()}, {:signals, []})
    _ = hostname
    :ok
  end

  def script_resolve_host(%{bus: bus}, hostname, events) when is_list(events) do
    signals = Enum.map(events, &encode_host_record_event(hostname, &1))

    FakeDBus.set_script(
      bus,
      {:on_start, Messages.record_browser_interface()},
      {:signals, signals}
    )
  end

  @impl Zeroconf.Contract.Fixture
  def script_query_record(%{bus: bus}, _name, _rr_type, :stall) do
    FakeDBus.set_script(bus, {:on_start, Messages.record_browser_interface()}, {:signals, []})
  end

  def script_query_record(%{bus: bus}, _name, _rr_type, events) when is_list(events) do
    signals = Enum.map(events, &encode_record_event/1)

    FakeDBus.set_script(
      bus,
      {:on_start, Messages.record_browser_interface()},
      {:signals, signals}
    )
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_address(%{scripts: scripts}, ip, response) do
    put_script(scripts, {:resolve_address, format_ip(ip)}, response)
  end

  @impl Zeroconf.Contract.Fixture
  def script_conflicting_reverse_address(%{scripts: scripts}, ip, multicast_host, unicast_host) do
    put_script(
      scripts,
      {:resolve_address, format_ip(ip)},
      {:conflict, multicast_host, unicast_host}
    )
  end

  @impl Zeroconf.Contract.Fixture
  def script_stalled_resolve_service(
        %{bus: bus, scripts: scripts},
        %Instance{} = inst,
        notify_pid
      ) do
    put_script(scripts, {:stall_service_resolver, inst.name, inst.type}, {notify_pid, inst})
    FakeDBus.set_script(bus, {:on_start, Messages.service_resolver_interface()}, [{:signals, []}])
  end

  @impl Zeroconf.Contract.Fixture
  def release_stalled_lookup(%{bus: bus}, {:avahi_stall, path, inst}, response) do
    signals = encode_service_resolver_signals(inst, response)

    Enum.each(signals, fn {member, body} ->
      FakeDBus.emit_signal(bus, path, Messages.service_resolver_interface(), member, body)
    end)

    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def script_stalled_register_service(%{scripts: scripts}, name, notify_pid) do
    put_script(scripts, {:stall_register_service, name}, notify_pid)
  end

  @impl Zeroconf.Contract.Fixture
  def release_stalled_registration(%{bus: bus}, {:avahi_reg_stall, path}) do
    FakeDBus.emit_signal(
      bus,
      path,
      Messages.entry_group_interface(),
      "StateChanged",
      [Flags.entry_group_established(), ""]
    )
  end

  @impl Zeroconf.Contract.Fixture
  def script_update_record_error(%{zc: zc, scripts: scripts}, ref, reason) do
    {path, _interface} = lookup_avahi_object!(zc, ref)
    put_script(scripts, {:update_record_error, path}, reason)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_event(%{bus: bus}, {:captured, path, interface}, event) do
    {member, body} = encode_discovery_signal(interface, event)
    FakeDBus.emit_signal(bus, path, interface, member, body)
  end

  def emit_event(%{zc: zc, bus: bus}, ref, event) when is_reference(ref) do
    {path, interface} = lookup_avahi_object!(zc, ref)
    {member, body} = encode_discovery_signal(interface, event)
    FakeDBus.emit_signal(bus, path, interface, member, body)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_subtype_service_event(%{zc: zc, bus: bus}, ref, direction, subtype, %Instance{} = inst) do
    {path, interface} = lookup_avahi_object!(zc, ref)
    member = if direction == :added, do: "ItemNew", else: "ItemRemove"
    wire_type = "#{subtype}._sub.#{String.trim_trailing(inst.type, ".")}"

    body = [
      Flags.interface_from_index(inst.interface_index),
      Flags.proto_inet(),
      inst.name,
      wire_type,
      inst.domain,
      0
    ]

    FakeDBus.emit_signal(bus, path, interface, member, body)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_dual_stack_service_event(
        %{zc: zc, bus: bus},
        ref,
        protocol,
        direction,
        %Instance{} = inst
      ) do
    {path, interface} = lookup_avahi_object!(zc, ref)
    member = if direction == :added, do: "ItemNew", else: "ItemRemove"
    proto = if protocol == :inet, do: Flags.proto_inet(), else: Flags.proto_inet6()

    body = [
      Flags.interface_from_index(inst.interface_index),
      proto,
      inst.name,
      inst.type,
      inst.domain,
      0
    ]

    FakeDBus.emit_signal(bus, path, interface, member, body)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_batch_marker(%{zc: zc, bus: bus}, ref, marker) do
    {path, interface} = lookup_avahi_object!(zc, ref)
    member = if marker == :all_for_now, do: "AllForNow", else: "CacheExhausted"
    FakeDBus.emit_signal(bus, path, interface, member, [])
  end

  @impl Zeroconf.Contract.Fixture
  def inject_handle_error(%{zc: zc, bus: bus}, ref, reason) do
    {path, interface} = lookup_avahi_object!(zc, ref)

    {member, body} =
      if interface == Messages.entry_group_interface() do
        state_code =
          case reason do
            :collision -> Flags.entry_group_collision()
            _other -> Flags.entry_group_failure()
          end

        {"StateChanged", [state_code, "injected #{reason}"]}
      else
        {"Failure", ["injected #{reason}"]}
      end

    FakeDBus.emit_signal(bus, path, interface, member, body)
  end

  @impl Zeroconf.Contract.Fixture
  def inject_service_late_collision(%{zc: zc, bus: bus}, ref, _auto_rename) do
    {path, interface} = lookup_avahi_object!(zc, ref)

    FakeDBus.emit_signal(
      bus,
      path,
      interface,
      "StateChanged",
      [Flags.entry_group_collision(), "injected late collision"]
    )
  end

  @impl Zeroconf.Contract.Fixture
  def disconnect(%{bus: bus}, reason) do
    FakeDBus.disconnect(bus, reason)
  end

  # ---------------------------------------------------------------------------
  # Internal helpers
  # ---------------------------------------------------------------------------

  defp install_scripts(bus, scripts) do
    FakeDBus.set_script(bus, "AddService", {:callback, &handle_add_service(scripts, &1, &2)})
    FakeDBus.set_script(bus, "AddRecord", {:callback, &handle_add_record(scripts, &1, &2)})
    FakeDBus.set_script(bus, "Commit", {:callback, &handle_commit(scripts, &1, &2)})

    FakeDBus.set_script(
      bus,
      "ServiceResolverPrepare",
      {:callback, &handle_service_resolver_prepare(scripts, &1, &2)}
    )

    FakeDBus.set_script(
      bus,
      "ResolveAddress",
      {:callback, &handle_resolve_address(scripts, &1, &2)}
    )
  end

  defp handle_add_service(
         scripts,
         %{path: path, args: [_if, _proto, _flags, name | _rest]},
         state
       ) do
    case pop_script(scripts, {:stall_register_service, name}) do
      {:ok, notify_pid} ->
        put_script(scripts, {:stall_commit_path, path}, notify_pid)
        {{:ok, []}, state}

      :default ->
        check_service_collision(scripts, name, state)
    end
  end

  defp check_service_collision(scripts, name, state) do
    case pop_script(scripts, {:service_collision, name}) do
      {:ok, true} ->
        {{:error, {:dbus_error, {Messages.collision_error(), "collision"}}}, state}

      :default ->
        {{:ok, []}, state}
    end
  end

  defp handle_commit(scripts, %{path: path}, state) do
    case pop_script(scripts, {:stall_commit_path, path}) do
      {:ok, notify_pid} ->
        send(notify_pid, {:stalled_registration, {:avahi_reg_stall, path}})
        {{:ok, []}, state}

      :default ->
        if state.auto_establish? do
          deliver_state_changed(state, path, Flags.entry_group_established(), "")
        end

        {{:ok, []}, state}
    end
  end

  defp deliver_state_changed(state, path, state_code, msg) do
    interface = Messages.entry_group_interface()
    signal = %{path: path, interface: interface, member: "StateChanged", body: [state_code, msg]}

    Enum.each(state.matches, fn {ref, %{conn_id: conn_id, owner: owner, rule: rule}} ->
      if Map.get(rule, :path) in [nil, path] and Map.get(rule, :interface) in [nil, interface] do
        send(owner, {:fake_dbus_signal, conn_id, ref, signal})
      end
    end)
  end

  defp handle_add_record(scripts, %{path: path, args: [_if, _proto, flags, name | _rest]}, state) do
    case pop_script(scripts, {:update_record_error, path}) do
      {:ok, reason} ->
        {{:error, {:dbus_error, {"org.freedesktop.Avahi.InvalidRecordError", to_string(reason)}}},
         state}

      :default ->
        check_record_collision(scripts, flags, name, state)
    end
  end

  defp check_record_collision(scripts, flags, name, state) do
    shared? = band(flags, Flags.publish_allow_multiple()) != 0

    case pop_script(scripts, {:record_collision, name}) do
      {:ok, true} when not shared? ->
        {{:error, {:dbus_error, {Messages.collision_error(), "collision"}}}, state}

      _other ->
        {{:ok, []}, state}
    end
  end

  defp handle_service_resolver_prepare(
         scripts,
         %{args: [_if, _proto, name, type | _rest]},
         state
       ) do
    id = state.next_obj_id
    path = "/Client0/ServiceResolver#{id}"
    conn_id = state.connections |> Map.keys() |> List.first(1)

    obj = %{
      conn_id: conn_id,
      interface: Messages.service_resolver_interface(),
      started?: false
    }

    updated = %{state | next_obj_id: id + 1, objects: Map.put(state.objects, path, obj)}

    case pop_script(scripts, {:stall_service_resolver, name, type}) do
      {:ok, {notify_pid, inst}} ->
        send(notify_pid, {:stalled_lookup, {:avahi_stall, path, inst}})

      :default ->
        :ok
    end

    {{:ok, [path]}, updated}
  end

  defp handle_resolve_address(scripts, %{args: [iface, proto, addr, flags]}, state) do
    case pop_script(scripts, {:resolve_address, addr}) do
      {:ok, {:ok, hostname}} ->
        {{:ok, [iface, proto, proto, addr, hostname, flags]}, state}

      {:ok, {:conflict, multicast_host, unicast_host}} ->
        use_multicast? = band(flags, Flags.lookup_flags(use_multicast: true)) != 0
        chosen = if use_multicast?, do: multicast_host, else: unicast_host
        {{:ok, [iface, proto, proto, addr, chosen, flags]}, state}

      {:ok, {:error, reason}} ->
        {{:error, reason}, state}

      {:ok, :stall} ->
        {{:error, :timeout}, state}

      :default ->
        {{:ok, [iface, proto, proto, addr, "resolved.local", flags]}, state}
    end
  end

  defp encode_service_resolver_signals(%Instance{} = inst, response) do
    case response do
      {:ok, spec} ->
        ifi = Map.get(spec, :interface_index, inst.interface_index)
        {:ok, encoded_txt} = Txt.encode_entries(spec.txt)

        # Avahi stores TXT in AvahiStringList in reverse order and reverses back at the adapter boundary (A13).
        txt_bytes = encoded_txt |> Enum.map(&:binary.bin_to_list/1) |> Enum.reverse()

        [
          {"Found",
           [
             Flags.interface_from_index(ifi),
             0,
             inst.name,
             inst.type,
             inst.domain,
             spec.host,
             0,
             "",
             spec.port,
             txt_bytes,
             0
           ]}
        ]

      {:error, reason} ->
        [{"Failure", [to_string(reason)]}]

      :stall ->
        []
    end
  end

  defp put_script(scripts, key, value) do
    Agent.update(scripts, &Map.put(&1, key, value))
  end

  defp pop_script(scripts, key) do
    Agent.get_and_update(scripts, fn map ->
      case Map.pop(map, key) do
        {nil, next} -> {:default, next}
        {val, next} -> {{:ok, val}, next}
      end
    end)
  end

  defp lookup_avahi_object!(zc, ref) do
    {:ok, handle_id} = Helpers.backend_ref_for(zc, ref)
    %{backend_state: %{server: avahi_server}} = :sys.get_state(zc)
    %{handles: handles} = :sys.get_state(avahi_server)
    %{path: path, interface: interface} = Map.fetch!(handles, handle_id)
    {path, interface}
  end

  defp encode_discovery_signal(interface, {:service_added, %Instance{} = inst}) do
    if interface == Messages.service_browser_interface() do
      {"ItemNew",
       [Flags.interface_from_index(inst.interface_index), 0, inst.name, inst.type, inst.domain, 0]}
    else
      raise "unexpected interface #{inspect(interface)} for :service_added"
    end
  end

  defp encode_discovery_signal(_interface, {:service_removed, %Instance{} = inst}) do
    {"ItemRemove",
     [Flags.interface_from_index(inst.interface_index), 0, inst.name, inst.type, inst.domain, 0]}
  end

  defp encode_discovery_signal(_interface, {:service_type_added, type, domain, ifi}) do
    {"ItemNew", [Flags.interface_from_index(ifi), 0, type, domain, 0]}
  end

  defp encode_discovery_signal(_interface, {:service_type_removed, type, domain, ifi}) do
    {"ItemRemove", [Flags.interface_from_index(ifi), 0, type, domain, 0]}
  end

  defp encode_discovery_signal(_interface, {:domain_added, domain, ifi}) do
    {"ItemNew", [Flags.interface_from_index(ifi), 0, domain, 0]}
  end

  defp encode_discovery_signal(_interface, {:domain_removed, domain, ifi}) do
    {"ItemRemove", [Flags.interface_from_index(ifi), 0, domain, 0]}
  end

  defp encode_discovery_signal(_interface, {:record_added, %Record{} = rec}) do
    encode_record_event({:record_added, rec})
  end

  defp encode_discovery_signal(_interface, {:record_removed, %Record{} = rec}) do
    encode_record_event({:record_removed, rec})
  end

  defp encode_record_event({:record_added, %Record{} = rec}) do
    {"ItemNew", record_signal_args(rec)}
  end

  defp encode_record_event({:record_removed, %Record{} = rec}) do
    {"ItemRemove", record_signal_args(rec)}
  end

  defp encode_record_event({:error, reason}), do: {"Failure", [to_string(reason)]}

  defp record_signal_args(%Record{} = rec) do
    {:ok, rr_class} = Record.rr_class_to_code(rec.class)
    {:ok, rr_type} = Record.rr_type_to_code(rec.type)

    [
      Flags.interface_from_index(rec.interface_index),
      0,
      rec.name,
      rr_class,
      rr_type,
      :binary.bin_to_list(rec.rdata),
      0
    ]
  end

  defp encode_host_record_event(hostname, {:address_added, ip, ifi}) do
    {:ok, rr_type_atom, rdata} = Rdata.encode_ip(ip)
    rr_type = if rr_type_atom == :a, do: Flags.dns_type_a(), else: Flags.dns_type_aaaa()
    proto = ip_proto(ip)

    {"ItemNew",
     [
       Flags.interface_from_index(ifi),
       proto,
       hostname,
       Flags.dns_class_in(),
       rr_type,
       :binary.bin_to_list(rdata),
       0
     ]}
  end

  defp encode_host_record_event(_hostname, {:error, reason}), do: {"Failure", [to_string(reason)]}

  defp ip_proto({_, _, _, _}), do: Flags.proto_inet()
  defp ip_proto({_, _, _, _, _, _, _, _}), do: Flags.proto_inet6()

  defp format_ip(ip), do: ip |> :inet.ntoa() |> List.to_string()

  defp maybe_put_timeout(backend_opts, opts) do
    case Keyword.get(opts, :call_timeout) || Keyword.get(opts, :register_timeout) do
      nil -> backend_opts
      timeout -> Keyword.put(backend_opts, :call_timeout, timeout)
    end
  end
end
