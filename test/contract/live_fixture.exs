defmodule Zeroconf.Avahi.Contract.LiveFixture do
  @moduledoc """
  `Zeroconf.Contract.LiveFixture` adapter for executing the shared live-daemon
  contract suite against `avahi-daemon` on Linux.
  """

  @behaviour Zeroconf.Contract.LiveFixture

  alias Zeroconf.Contract.Helpers

  @impl Zeroconf.Contract.LiveFixture
  def backend, do: Zeroconf.Avahi

  @impl Zeroconf.Contract.LiveFixture
  def expected_os, do: {:unix, :linux}

  @impl Zeroconf.Contract.LiveFixture
  def capabilities do
    %{
      reconfirm_record: false,
      exact_txt_order: true,
      observed_record_ttl: nil,
      strip_avahi_cookie_txt: true,
      check_avahi_dual_stack_env: true,
      strict_local_host_reverse_match: true,
      supports_multicast_ptr_registration: false
    }
  end

  @impl Zeroconf.Contract.LiveFixture
  def platform_exceptions do
    %{
      reconfirm_record:
        "Avahi D-Bus API does not expose cache reconfirmation; returns {:error, %Zeroconf.Error{reason: :unsupported}}.",
      observed_record_ttl:
        "Avahi D-Bus RecordBrowser does not report DNS record TTLs; observed %Zeroconf.Record{ttl: nil}.",
      multicast_ptr_registration:
        "avahi-daemon rejects publishing raw *.in-addr.arpa PTR records via EntryGroup.AddRecord with NotSupportedError."
    }
  end

  @impl Zeroconf.Contract.LiveFixture
  def start_server(opts) do
    Zeroconf.start_link(Keyword.put_new(opts, :backend, Zeroconf.Avahi))
  end

  @impl Zeroconf.Contract.LiveFixture
  def stop_server(zc), do: Helpers.stop_safely(zc)

  @impl Zeroconf.Contract.LiveFixture
  def live_handle_count(zc) do
    %{backend_state: %{active_handles: active_handles, server: avahi_server}} = :sys.get_state(zc)
    %{handles: server_handles} = :sys.get_state(avahi_server)
    max(map_size(active_handles), map_size(server_handles))
  end

  @impl Zeroconf.Contract.LiveFixture
  def baseline_monitor_pids(_zc), do: []

  @impl Zeroconf.Contract.LiveFixture
  def dual_stack_tracked_interfaces(zc, svc_name, svc_type) do
    case :sys.get_state(zc).backend_state do
      %{tracked_items: tracked} ->
        tracked
        |> Map.values()
        |> Enum.flat_map(&dual_stack_interfaces_in_items(&1, svc_name, svc_type))
        |> MapSet.new()

      _other ->
        MapSet.new()
    end
  end

  defp dual_stack_interfaces_in_items(items, svc_name, svc_type) do
    for {%Zeroconf.Instance{name: ^svc_name, type: ^svc_type, interface_index: if_idx}, protocols} <-
          items,
        MapSet.member?(protocols, 0) and MapSet.member?(protocols, 1) do
      if_idx
    end
  end
end
