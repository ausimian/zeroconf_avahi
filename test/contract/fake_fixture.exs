defmodule Zeroconf.Avahi.Contract.FakeFixture do
  @moduledoc """
  `Zeroconf.Contract.Fixture` adapter running the shared deterministic contract
  suite against `Zeroconf.Avahi` backed by `Zeroconf.Avahi.Test.FakeDBus`.
  """

  @behaviour Zeroconf.Contract.Fixture

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.Test.FakeDBus
  alias Zeroconf.Codec.Txt
  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Instance, Record}

  @impl Zeroconf.Contract.Fixture
  def capabilities do
    %{
      reconfirm_record: false,
      supervision_restart: true,
      stall_registration: true,
      stall_resolve_address: true
    }
  end

  @impl Zeroconf.Contract.Fixture
  def start_server(opts) do
    {:ok, scripts} = Agent.start_link(fn -> %{} end)
    auto_establish? = Keyword.get(opts, :auto_establish, true)
    {:ok, bus} = FakeDBus.start_link(auto_establish?: auto_establish?)
    install_scripts(bus, scripts)

    backend_opts =
      [dbus: FakeDBus, dbus_opts: [bus: bus]]
      |> maybe_put_timeout(opts)

    if Keyword.get(opts, :supervised, false) do
      children = [{Zeroconf, backend: Zeroconf.Avahi, backend_opts: backend_opts}]
      {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
      [{_, zc, :worker, _}] = Supervisor.which_children(sup)
      {:ok, %{zc: zc, supervisor: sup, bus: bus, scripts: scripts}}
    else
      {:ok, zc} = Zeroconf.start_link(backend: Zeroconf.Avahi, backend_opts: backend_opts)
      {:ok, %{zc: zc, supervisor: nil, bus: bus, scripts: scripts}}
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
    %{backend_state: %{active_handles: active_handles, server: avahi_server}} = :sys.get_state(zc)
    %{handles: server_handles} = :sys.get_state(avahi_server)

    %{
      backend_handles: max(map_size(active_handles), map_size(server_handles)),
      daemon_handles: map_size(FakeDBus.active_objects(bus))
    }
  end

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
    signals =
      case response do
        {:ok, spec} ->
          ifi = Map.get(spec, :interface_index, inst.interface_index)
          {:ok, encoded_txt} = Txt.encode_entries(spec.txt)
          txt_bytes = Enum.map(encoded_txt, &:binary.bin_to_list/1)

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

    FakeDBus.set_script(bus, {:on_start, Messages.service_resolver_interface()}, [
      {:signals, signals}
    ])
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_host(%{bus: bus}, hostname, :stall) do
    FakeDBus.set_script(bus, {:on_start, Messages.host_name_resolver_interface()}, [
      {:signals, []}
    ])

    _ = hostname
    :ok
  end

  def script_resolve_host(%{bus: bus}, hostname, events) when is_list(events) do
    signals = Enum.map(events, &encode_host_event(hostname, &1))

    FakeDBus.set_script(bus, {:on_start, Messages.host_name_resolver_interface()}, [
      {:signals, signals}
    ])
  end

  @impl Zeroconf.Contract.Fixture
  def script_query_record(%{bus: bus}, _name, _rr_type, :stall) do
    FakeDBus.set_script(bus, {:on_start, Messages.record_browser_interface()}, [{:signals, []}])
  end

  def script_query_record(%{bus: bus}, _name, _rr_type, events) when is_list(events) do
    signals = Enum.map(events, &encode_record_event/1)

    FakeDBus.set_script(bus, {:on_start, Messages.record_browser_interface()}, [
      {:signals, signals}
    ])
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_address(%{scripts: scripts}, ip, response) do
    put_script(scripts, {:resolve_address, format_ip(ip)}, response)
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
  def disconnect(%{bus: bus}, reason) do
    FakeDBus.disconnect(bus, reason)
  end

  # ---------------------------------------------------------------------------
  # Internal helpers
  # ---------------------------------------------------------------------------

  defp install_scripts(bus, scripts) do
    FakeDBus.set_script(bus, "AddService", {:callback, &handle_add_service(scripts, &1, &2)})
    FakeDBus.set_script(bus, "AddAddress", {:callback, &handle_add_address(scripts, &1, &2)})
    FakeDBus.set_script(bus, "AddRecord", {:callback, &handle_add_record(scripts, &1, &2)})

    FakeDBus.set_script(
      bus,
      "ResolveAddress",
      {:callback, &handle_resolve_address(scripts, &1, &2)}
    )
  end

  defp handle_add_service(scripts, %{args: [_if, _proto, _flags, name | _rest]}, state) do
    case pop_script(scripts, {:service_collision, name}) do
      {:ok, true} ->
        {{:error, {:dbus_error, {Messages.collision_error(), "collision"}}}, state}

      :default ->
        {{:ok, []}, state}
    end
  end

  defp handle_add_address(scripts, %{args: [_if, _proto, _flags, name, _addr]}, state) do
    case pop_script(scripts, {:record_collision, name}) do
      {:ok, true} ->
        {{:error, {:dbus_error, {Messages.collision_error(), "collision"}}}, state}

      :default ->
        {{:ok, []}, state}
    end
  end

  defp handle_add_record(scripts, %{args: [_if, _proto, _flags, name | _rest]}, state) do
    case pop_script(scripts, {:record_collision, name}) do
      {:ok, true} ->
        {{:error, {:dbus_error, {Messages.collision_error(), "collision"}}}, state}

      :default ->
        {{:ok, []}, state}
    end
  end

  defp handle_resolve_address(scripts, %{args: [iface, proto, addr, flags]}, state) do
    case pop_script(scripts, {:resolve_address, addr}) do
      {:ok, {:ok, hostname}} ->
        {{:ok, [iface, proto, proto, addr, hostname, flags]}, state}

      {:ok, {:error, reason}} ->
        {{:error, reason}, state}

      {:ok, :stall} ->
        {{:error, :timeout}, state}

      :default ->
        {{:ok, [iface, proto, proto, addr, "resolved.local", flags]}, state}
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

  defp encode_discovery_signal(_interface, :all_for_now), do: {"AllForNow", []}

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
    {:ok, rr_class} = Flags.encode_rr_class(rec.class)
    {:ok, rr_type} = Flags.encode_rr_type(rec.type)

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

  defp encode_host_event(hostname, {:address_added, ip, ifi}) do
    proto = ip_proto(ip)
    {"Found", [Flags.interface_from_index(ifi), proto, hostname, proto, format_ip(ip), 0]}
  end

  defp encode_host_event(_hostname, {:error, reason}), do: {"Failure", [to_string(reason)]}

  defp ip_proto({_, _, _, _}), do: 0
  defp ip_proto({_, _, _, _, _, _, _, _}), do: 1

  defp format_ip(ip), do: ip |> :inet.ntoa() |> List.to_string()

  defp maybe_put_timeout(backend_opts, opts) do
    case Keyword.get(opts, :call_timeout) || Keyword.get(opts, :register_timeout) do
      nil -> backend_opts
      timeout -> Keyword.put(backend_opts, :call_timeout, timeout)
    end
  end
end
