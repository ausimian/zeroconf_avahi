defmodule Zeroconf.Avahi do
  @moduledoc """
  Linux Avahi D-Bus backend for `Zeroconf`, communicating with `avahi-daemon`
  over System D-Bus (`org.freedesktop.Avahi.Server2`) via `Rebus`.

  Implements `Zeroconf.Backend` (omitting optional `reconfirm_record/2`, which
  Avahi does not expose, so `Zeroconf.reconfirm_record/2` returns
  `{:error, %Zeroconf.Error{reason: :unsupported}}`).

  ## Backend Options (`:backend_opts`)

    * `:dbus` — module implementing `Zeroconf.Avahi.DBus`
      (default `Zeroconf.Avahi.DBus.Rebus`).
    * `:dbus_opts` — keyword options forwarded to `dbus.connect/1` (default `[]`).
    * `:call_timeout` — D-Bus call timeout in milliseconds (default `5_000`).
    * `:max_retries` — `auto_rename: true` collision retry cap (default `5`).
    * `:watch_daemon` — watch `Server2.StateChanged` and `NameOwnerChanged` for
      `org.freedesktop.Avahi` (default `true`).

  Unknown or duplicate keys in `:backend_opts` are rejected with
  `{:error, %Zeroconf.Error{reason: :invalid_option, detail: {:unknown_option, key}}}`
  or `{:duplicate_option, key}`.

  ## Reverse Lookup Policy (`resolve_address/3`)

  `resolve_address/3` mirrors `zeroconf_bonjour`'s reverse-lookup flag policy
  when calling `org.freedesktop.Avahi.Server2.ResolveAddress`:

    * **Ordinary LAN and global addresses** (any IPv4 or IPv6 address outside
      loopback and link-local ranges) set
      `Flags.lookup_flags(use_multicast: true)` (`AVAHI_LOOKUP_USE_MULTICAST = 2`).
      This ensures reverse lookups resolve via mDNS instead of being shadowed by
      a conflicting unicast PTR when `enable-wide-area=yes` (for example,
      Docker's embedded DNS on a user-defined bridge network).
    * **Loopback** (`127.0.0.0/8`, `::1`) and **link-local**
      (`169.254.0.0/16`, `fe80::/10`) addresses pass `flags = 0`. RFC 6762 §4
      defines link-local reverse mapping (`254.169.in-addr.arpa` and
      `fe80::/10` under `ip6.arpa`) over mDNS (and `fe80::1` on macOS `lo0`
      requires `flags = 0`). Passing `flags = 0` for loopback is a
      `zeroconf_bonjour` compatibility decision rather than an RFC 6762 §3
      requirement.

  > #### Note on `avahi-daemon` with `enable-wide-area=yes`
  >
  > Unlike macOS `mDNSResponder`, `avahi-daemon` with `enable-wide-area=yes`
  > still consults wide-area unicast DNS for `flags = 0` reverse queries even
  > on loopback (`127.0.0.1`, `::1`, returning e.g. `"localhost"` with
  > `AVAHI_LOOKUP_RESULT_WIDE_AREA`) and unassigned link-local addresses. With
  > `enable-wide-area=no`, both `flags = 0` and `flags = 2` resolve loopback via
  > mDNS only when loopback is published and not excluded by daemon interface
  > filters (such as `allow-interfaces`).
  """

  @behaviour Zeroconf.Backend

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Avahi.Codec,
      Zeroconf.Avahi.Machine,
      Zeroconf.Avahi.DBus,
      Zeroconf.Avahi.Server,
      Zeroconf.Avahi.DBus.Rebus
    ],
    exports: :all

  alias Zeroconf.Avahi.Codec.Flags
  alias Zeroconf.Avahi.DBus.Rebus, as: RebusTransport
  alias Zeroconf.Avahi.Server
  alias Zeroconf.Codec.Txt
  alias Zeroconf.{Error, Instance, Record, Service}

  @init_opt_keys [:dbus, :dbus_opts, :call_timeout, :max_retries, :watch_daemon]
  @default_call_timeout 5_000
  @default_max_retries 5
  @call_timeout_grace 1_000
  @pending_timeout_grace 25
  @max_u16 65_535
  @max_u32 0xFFFF_FFFF

  @type deadline :: integer() | :infinity

  @type handle_kind ::
          :service
          | :alias
          | :record
          | :service_browser
          | :service_type_browser
          | :domain_browser
          | :record_browser
          | :host_name_resolver

  @type pending_token :: reference()

  @type pending_kind ::
          {:register_service, String.t()}
          | :register_alias
          | :register_record
          | {:watcher, handle_kind()}
          | :resolve_service_meta
          | :resolve_address

  @type pending_entry :: %{
          kind: pending_kind(),
          deadline: deadline(),
          timer_ref: reference() | nil
        }

  @type state :: %__MODULE__{
          server: pid(),
          call_timeout: timeout(),
          active_handles: %{optional(Server.handle_id()) => handle_kind()},
          pending: %{optional(pending_token()) => pending_entry()}
        }

  defstruct [
    :server,
    call_timeout: @default_call_timeout,
    active_handles: %{},
    pending: %{}
  ]

  # ---------------------------------------------------------------------------
  # Zeroconf.Backend callbacks
  # ---------------------------------------------------------------------------

  @impl Zeroconf.Backend
  def init(opts) do
    case parse_init_opts(opts) do
      {:ok, server_opts, call_timeout} ->
        case Server.start_link(server_opts) do
          {:ok, pid} ->
            {:ok, %__MODULE__{server: pid, call_timeout: call_timeout, active_handles: %{}}}

          {:error, reason} ->
            {:error, to_error(reason)}
        end

      {:error, %Error{} = err} ->
        {:error, err}
    end
  end

  defp parse_init_opts(opts) do
    with {:ok, map} <- parse_known_init_opts(opts),
         dbus = Map.get(map, :dbus, RebusTransport),
         dbus_opts = Map.get(map, :dbus_opts, []),
         call_timeout = Map.get(map, :call_timeout, @default_call_timeout),
         max_retries = Map.get(map, :max_retries, @default_max_retries),
         watch_daemon = Map.get(map, :watch_daemon, true),
         :ok <- validate_dbus_module(dbus),
         :ok <- validate_keyword_list(dbus_opts, :dbus_opts),
         :ok <- validate_timeout(call_timeout, :call_timeout),
         :ok <- validate_non_neg_integer(max_retries, :max_retries),
         :ok <- validate_boolean(watch_daemon, :watch_daemon) do
      server_opts = [
        dbus: dbus,
        dbus_opts: dbus_opts,
        sink: self(),
        call_timeout: call_timeout,
        max_retries: max_retries,
        watch_daemon: watch_daemon
      ]

      {:ok, server_opts, call_timeout}
    end
  end

  defp parse_known_init_opts(opts) do
    with :ok <- validate_keyword_list(opts, :opts) do
      collect_init_opts(opts, %{})
    end
  end

  defp collect_init_opts([], acc), do: {:ok, acc}

  defp collect_init_opts([{key, val} | rest], acc) do
    cond do
      key not in @init_opt_keys ->
        {:error, Error.new(:invalid_option, {:unknown_option, key})}

      Map.has_key?(acc, key) ->
        {:error, Error.new(:invalid_option, {:duplicate_option, key})}

      true ->
        collect_init_opts(rest, Map.put(acc, key, val))
    end
  end

  @impl Zeroconf.Backend
  def register_service(opts, %__MODULE__{} = state) do
    domain = Keyword.get(opts, :domain, "local")
    host = Keyword.get(opts, :host, nil)
    if_idx = Keyword.get(opts, :interface_index, 0)
    auto_rename = Keyword.get(opts, :auto_rename, false)
    deadline = call_deadline(opts, state.call_timeout)

    spec = %{
      interface: Flags.interface_from_index(if_idx),
      protocol: Flags.proto_unspec(),
      flags: Flags.service_publish_flags(),
      name: Keyword.fetch!(opts, :name),
      type: Keyword.fetch!(opts, :type),
      domain: domain || "",
      host: host || "",
      port: Keyword.fetch!(opts, :port),
      txt: Keyword.get(opts, :txt, []),
      subtypes: Keyword.get(opts, :subtypes, [])
    }

    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      reg_opts = [auto_rename: auto_rename, deadline: deadline]
      token = make_ref()
      :ok = Server.start_register_service(state.server, token, spec, reg_opts)

      {:pending, token,
       put_pending(state, token, {:register_service, domain}, deadline, @pending_timeout_grace)}
    end
  end

  @impl Zeroconf.Backend
  def update_service_txt(handle_id, txt, %__MODULE__{} = state) do
    deadline = deadline_for_timeout(state.call_timeout)

    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      do_update_service_txt(state, handle_id, txt, deadline)
    end
  end

  defp do_update_service_txt(state, handle_id, txt, deadline) do
    gen_timeout = remaining_ms(deadline)

    case safe_call(fn ->
           Server.update_service_txt(state.server, handle_id, txt, gen_timeout, deadline)
         end) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, to_error(reason), state}
    end
  end

  @impl Zeroconf.Backend
  def register_alias(hostname, ip, opts, %__MODULE__{} = state) do
    if_idx = Keyword.get(opts, :interface_index, 0)
    deadline = call_deadline(opts, state.call_timeout)

    spec = %{
      interface: Flags.interface_from_index(if_idx),
      protocol: Flags.proto_unspec(),
      flags: Flags.alias_publish_flags(),
      name: hostname,
      address: format_ip(ip)
    }

    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      reg_opts = [deadline: deadline]
      token = make_ref()
      :ok = Server.start_register_alias(state.server, token, spec, reg_opts)

      {:pending, token,
       put_pending(state, token, :register_alias, deadline, @pending_timeout_grace)}
    end
  end

  @impl Zeroconf.Backend
  def register_record(%Record{} = record, opts, %__MODULE__{} = state) do
    shared = Keyword.get(opts, :shared, false)

    with :ok <- validate_avahi_ttl(record.ttl),
         :ok <- validate_rdata(record.rdata),
         {:ok, rr_class} <- encode_rr_class(record.class),
         {:ok, rr_type} <- encode_rr_type(record.type) do
      spec = %{
        interface: Flags.interface_from_index(record.interface_index),
        protocol: Flags.proto_unspec(),
        flags: Flags.record_publish_flags(shared: shared),
        name: record.name,
        class: rr_class,
        type: rr_type,
        ttl: record.ttl,
        rdata: record.rdata
      }

      do_register_record(state, spec, call_deadline(opts, state.call_timeout))
    else
      {:error, reason} ->
        {:error, to_error(reason), state}
    end
  end

  defp do_register_record(state, spec, deadline) do
    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      reg_opts = [deadline: deadline]
      token = make_ref()
      :ok = Server.start_register_record(state.server, token, spec, reg_opts)

      {:pending, token,
       put_pending(state, token, :register_record, deadline, @pending_timeout_grace)}
    end
  end

  @impl Zeroconf.Backend
  def update_record(handle_id, rdata, opts, %__MODULE__{} = state) do
    ttl = Keyword.get(opts, :ttl, Flags.default_ttl_host_name())

    with :ok <- validate_rdata(rdata),
         :ok <- validate_avahi_ttl(ttl) do
      do_update_record(state, handle_id, rdata, ttl, call_deadline(opts, state.call_timeout))
    else
      {:error, reason} ->
        {:error, to_error(reason), state}
    end
  end

  defp do_update_record(state, handle_id, rdata, ttl, deadline) do
    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      call_update_record(state, handle_id, rdata, ttl, deadline)
    end
  end

  defp call_update_record(state, handle_id, rdata, ttl, deadline) do
    gen_timeout = remaining_ms(deadline)

    case safe_call(fn ->
           Server.update_record(state.server, handle_id, rdata, ttl, gen_timeout, deadline)
         end) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, to_error(reason), state}
    end
  end

  @impl Zeroconf.Backend
  def browse_services(type, opts, %__MODULE__{} = state) do
    params = %{
      interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
      protocol: Flags.proto_unspec(),
      type: type,
      domain: Keyword.get(opts, :domain, ""),
      flags: 0
    }

    start_watcher(state, :service_browser, params, opts)
  end

  @impl Zeroconf.Backend
  def browse_service_types(opts, %__MODULE__{} = state) do
    params = %{
      interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
      protocol: Flags.proto_unspec(),
      domain: Keyword.get(opts, :domain, ""),
      flags: 0
    }

    start_watcher(state, :service_type_browser, params, opts)
  end

  @impl Zeroconf.Backend
  def browse_domains(opts, %__MODULE__{} = state) do
    btype = Flags.encode_domain_browser_type(Keyword.get(opts, :type, :browse))

    params = %{
      interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
      protocol: Flags.proto_unspec(),
      domain: "",
      browser_type: btype,
      flags: 0
    }

    start_watcher(state, :domain_browser, params, opts)
  end

  @impl Zeroconf.Backend
  def watch_record(name, rr_type, opts, %__MODULE__{} = state) do
    with {:ok, rr_class} <- encode_rr_class(Keyword.get(opts, :class, :in)),
         {:ok, encoded_type} <- encode_rr_type(rr_type) do
      params = %{
        interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
        protocol: Flags.proto_unspec(),
        name: name,
        class: rr_class,
        type: encoded_type,
        flags: 0
      }

      start_watcher(state, :record_browser, params, opts)
    else
      {:error, reason} ->
        {:error, to_error(reason), state}
    end
  end

  @impl Zeroconf.Backend
  def watch_host(hostname, opts, %__MODULE__{} = state) do
    family = Keyword.get(opts, :family, :any)

    params = %{
      interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
      protocol: Flags.proto_unspec(),
      name: hostname,
      aprotocol: Flags.proto_from_family(family),
      flags: 0
    }

    start_watcher(state, :host_name_resolver, params, opts)
  end

  @impl Zeroconf.Backend
  def resolve_service_meta(%Instance{} = instance, opts, %__MODULE__{} = state) do
    deadline = resolve_deadline(opts, state.call_timeout)
    family = Keyword.get(opts, :family, :any)

    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      params = %{
        interface: Flags.interface_from_index(instance.interface_index),
        protocol: Flags.proto_unspec(),
        name: instance.name,
        type: instance.type,
        domain: instance.domain || "",
        aprotocol: Flags.proto_from_family(family),
        flags: Flags.lookup_flags(no_address: true),
        deadline: deadline
      }

      token = make_ref()
      :ok = Server.start_resolve_service_meta(state.server, token, params)

      {:pending, token,
       put_pending(state, token, :resolve_service_meta, deadline, @pending_timeout_grace)}
    end
  end

  @impl Zeroconf.Backend
  def resolve_address(ip, opts, %__MODULE__{} = state) do
    deadline = resolve_deadline(opts, state.call_timeout)
    if_idx = Keyword.get(opts, :interface_index, 0)

    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      params = %{
        interface: Flags.interface_from_index(if_idx),
        protocol: Flags.proto_unspec(),
        address: format_ip(ip),
        flags: reverse_lookup_flags(ip),
        deadline: deadline
      }

      token = make_ref()
      :ok = Server.start_resolve_address(state.server, token, params)

      {:pending, token,
       put_pending(state, token, :resolve_address, deadline, @pending_timeout_grace)}
    end
  end

  @impl Zeroconf.Backend
  def cancel(handle_id, %__MODULE__{} = state) do
    gen_timeout = call_timeout_with_grace(state.call_timeout)
    _ = safe_call(fn -> Server.cancel(state.server, handle_id, gen_timeout) end)
    {:ok, delete_handle(state, handle_id)}
  end

  @impl Zeroconf.Backend
  def cancel_pending(token, %__MODULE__{} = state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        {:retired, state}

      {entry, next_pending} ->
        cancel_timer_safe(entry.timer_ref)
        :ok = Server.cancel_pending_async(state.server, token)
        {:retired, %{state | pending: next_pending}}
    end
  end

  @impl Zeroconf.Backend
  def handle_info({:avahi_disconnected, reason}, %__MODULE__{} = state) do
    cancel_all_pending_timers(state.pending)
    events = disconnect_events(state.active_handles, reason)
    {:stop, {:disconnected, reason}, events, %{state | active_handles: %{}, pending: %{}}}
  end

  def handle_info({:EXIT, server_pid, reason}, %__MODULE__{server: server_pid} = state) do
    cancel_all_pending_timers(state.pending)
    events = disconnect_events(state.active_handles, reason)
    {:stop, {:disconnected, reason}, events, %{state | active_handles: %{}, pending: %{}}}
  end

  def handle_info({:avahi_pending_timeout, token}, %__MODULE__{} = state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        {:ok, [], state}

      {_entry, next_pending} ->
        :ok = Server.cancel_pending_async(state.server, token)

        {:ok, [{:pending_reply, token, {:error, to_error(:timeout)}}],
         %{state | pending: next_pending}}
    end
  end

  def handle_info({:avahi_pending_reply, token, raw_result}, %__MODULE__{} = state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        maybe_cancel_late_handle(state, raw_result)
        {:ok, [], state}

      {entry, next_pending} ->
        cancel_timer_safe(entry.timer_ref)
        next_state = %{state | pending: next_pending}

        if not match?({:error, _}, raw_result) and deadline_expired?(entry.deadline) do
          maybe_cancel_late_handle(next_state, raw_result)
          {:ok, [{:pending_reply, token, {:error, to_error(:timeout)}}], next_state}
        else
          translate_pending_reply(next_state, token, entry.kind, raw_result)
        end
    end
  end

  def handle_info({:avahi_event, handle_id, raw_event}, %__MODULE__{} = state) do
    case Map.fetch(state.active_handles, handle_id) do
      {:ok, kind} ->
        translate_handle_event(state, handle_id, kind, raw_event)

      :error ->
        {:ok, [], state}
    end
  end

  def handle_info(_msg, %__MODULE__{} = state) do
    {:ok, [], state}
  end

  @impl Zeroconf.Backend
  def terminate(_reason, %__MODULE__{server: server}) when is_pid(server) do
    Server.stop(server)
  catch
    :exit, _reason -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # ---------------------------------------------------------------------------
  # Pending reply & event translation
  # ---------------------------------------------------------------------------

  defp translate_pending_reply(
         state,
         token,
         {:register_service, domain},
         {:ok, handle_id, {:service, est}}
       ) do
    service = %Service{
      name: est.name,
      type: est.type,
      domain: normalize_domain(est.domain, domain),
      subtypes: est.subtypes,
      host: empty_to_nil(est.host),
      port: est.port,
      txt: est.txt,
      interface_index: Flags.index_from_interface(est.interface)
    }

    {:ok, [{:pending_reply, token, {:service_registered, handle_id, service}}],
     put_handle(state, handle_id, :service)}
  end

  defp translate_pending_reply(state, token, :register_alias, {:ok, handle_id, {:alias, _est}}) do
    {:ok, [{:pending_reply, token, {:handle, handle_id}}], put_handle(state, handle_id, :alias)}
  end

  defp translate_pending_reply(state, token, :register_record, {:ok, handle_id, {:record, _est}}) do
    {:ok, [{:pending_reply, token, {:handle, handle_id}}], put_handle(state, handle_id, :record)}
  end

  defp translate_pending_reply(state, token, {:watcher, kind}, {:ok, handle_id}) do
    {:ok, [{:pending_reply, token, {:handle, handle_id}}], put_handle(state, handle_id, kind)}
  end

  defp translate_pending_reply(state, token, :resolve_service_meta, {:ok, found}) do
    result =
      case found.txt |> normalize_found_txt() |> Txt.decode_entries() do
        {:ok, txt} ->
          service = %Service{
            name: found.name,
            type: found.type,
            domain: found.domain,
            host: empty_to_nil(found.host),
            port: found.port,
            txt: txt,
            interface_index: Flags.index_from_interface(found.interface)
          }

          {:value, service}

        {:error, %Error{} = err} ->
          {:error, err}
      end

    {:ok, [{:pending_reply, token, result}], state}
  end

  defp translate_pending_reply(state, token, :resolve_address, {:ok, %{name: hostname}}) do
    {:ok, [{:pending_reply, token, {:value, hostname}}], state}
  end

  defp translate_pending_reply(state, token, kind, {:error, :collision})
       when kind in [:register_alias, :register_record] or elem(kind, 0) == :register_service do
    {:ok, [{:pending_reply, token, {:error, :collision}}], state}
  end

  defp translate_pending_reply(state, token, _kind, {:error, reason}) do
    {:ok, [{:pending_reply, token, {:error, to_error(reason)}}], state}
  end

  defp maybe_cancel_late_handle(state, {:ok, handle_id, _registration}) do
    cancel_inactive_handle(state, handle_id)
  end

  defp maybe_cancel_late_handle(state, {:ok, handle_id}) do
    cancel_inactive_handle(state, handle_id)
  end

  defp maybe_cancel_late_handle(_state, _other), do: :ok

  defp cancel_inactive_handle(state, handle_id) do
    if not Map.has_key?(state.active_handles, handle_id) do
      :ok = Server.cancel_async(state.server, handle_id)
    end

    :ok
  end

  defp put_pending(state, token, kind, deadline, timer_grace) do
    timer_ref = maybe_start_pending_timer(token, deadline, timer_grace)
    entry = %{kind: kind, deadline: deadline, timer_ref: timer_ref}
    %{state | pending: Map.put(state.pending, token, entry)}
  end

  defp maybe_start_pending_timer(_token, :infinity, _grace), do: nil

  defp maybe_start_pending_timer(token, deadline, grace)
       when is_integer(deadline) and is_integer(grace) and grace >= 0 do
    Process.send_after(self(), {:avahi_pending_timeout, token}, remaining_ms(deadline) + grace)
  end

  defp cancel_timer_safe(nil), do: :ok

  defp cancel_timer_safe(timer_ref) do
    _ = Process.cancel_timer(timer_ref, info: false)
    :ok
  end

  defp cancel_all_pending_timers(pending) do
    Enum.each(pending, fn {_token, entry} -> cancel_timer_safe(entry.timer_ref) end)
  end

  defp translate_handle_event(state, handle_id, _kind, {:error, reason}) do
    err = to_error(reason)
    {:ok, [{:terminal_event, handle_id, {:error, err}}], delete_handle(state, handle_id)}
  end

  defp translate_handle_event(state, handle_id, :service_browser, {:item_new, item}) do
    instance = %Instance{
      name: item.name,
      type: item.type,
      domain: item.domain,
      interface_index: Flags.index_from_interface(item.interface)
    }

    {:ok, [{:event, handle_id, {:service_added, instance}}], state}
  end

  defp translate_handle_event(state, handle_id, :service_browser, {:item_remove, item}) do
    instance = %Instance{
      name: item.name,
      type: item.type,
      domain: item.domain,
      interface_index: Flags.index_from_interface(item.interface)
    }

    {:ok, [{:event, handle_id, {:service_removed, instance}}], state}
  end

  defp translate_handle_event(state, handle_id, :service_type_browser, {:item_new, item}) do
    event =
      {:service_type_added, item.type, item.domain, Flags.index_from_interface(item.interface)}

    {:ok, [{:event, handle_id, event}], state}
  end

  defp translate_handle_event(state, handle_id, :service_type_browser, {:item_remove, item}) do
    event =
      {:service_type_removed, item.type, item.domain, Flags.index_from_interface(item.interface)}

    {:ok, [{:event, handle_id, event}], state}
  end

  defp translate_handle_event(state, handle_id, :domain_browser, {:item_new, item}) do
    event = {:domain_added, item.domain, Flags.index_from_interface(item.interface)}
    {:ok, [{:event, handle_id, event}], state}
  end

  defp translate_handle_event(state, handle_id, :domain_browser, {:item_remove, item}) do
    event = {:domain_removed, item.domain, Flags.index_from_interface(item.interface)}
    {:ok, [{:event, handle_id, event}], state}
  end

  defp translate_handle_event(state, handle_id, :record_browser, {:item_new, item}) do
    case build_record(item) do
      {:ok, record} -> {:ok, [{:event, handle_id, {:record_added, record}}], state}
      :error -> {:ok, [], state}
    end
  end

  defp translate_handle_event(state, handle_id, :record_browser, {:item_remove, item}) do
    case build_record(item) do
      {:ok, record} -> {:ok, [{:event, handle_id, {:record_removed, record}}], state}
      :error -> {:ok, [], state}
    end
  end

  defp translate_handle_event(state, handle_id, :host_name_resolver, {:found, found}) do
    case parse_ip(found.address) do
      {:ok, ip} ->
        event = {:address_added, ip, Flags.index_from_interface(found.interface)}
        {:ok, [{:event, handle_id, event}], state}

      :error ->
        {:ok, [], state}
    end
  end

  defp translate_handle_event(state, handle_id, _kind, :all_for_now) do
    {:ok, [{:event, handle_id, :all_for_now}], state}
  end

  defp translate_handle_event(state, _handle_id, _kind, _ignored) do
    {:ok, [], state}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp start_watcher(state, kind, params, opts) do
    deadline = call_deadline(opts, state.call_timeout)

    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      token = make_ref()
      :ok = Server.start_watcher(state.server, token, kind, Map.put(params, :deadline, deadline))
      {:pending, token, put_pending(state, token, {:watcher, kind}, deadline, 0)}
    end
  end

  defp now_ms, do: :erlang.monotonic_time(:millisecond)

  defp call_deadline(opts, call_timeout) do
    min_deadline(opt_deadline(opts), deadline_for_timeout(call_timeout))
  end

  defp resolve_deadline(opts, call_timeout) do
    case Keyword.fetch(opts, :deadline) do
      {:ok, :infinity} ->
        :infinity

      {:ok, deadline} when is_integer(deadline) ->
        deadline

      _other ->
        opts
        |> Keyword.get(:timeout, call_timeout)
        |> deadline_for_timeout()
    end
  end

  defp opt_deadline(opts) do
    case Keyword.get(opts, :deadline) do
      :infinity -> :infinity
      deadline when is_integer(deadline) -> deadline
      _other -> :infinity
    end
  end

  defp deadline_for_timeout(:infinity), do: :infinity
  defp deadline_for_timeout(ms) when is_integer(ms) and ms >= 0, do: now_ms() + ms

  defp min_deadline(:infinity, deadline), do: deadline
  defp min_deadline(deadline, :infinity), do: deadline
  defp min_deadline(a, b) when is_integer(a) and is_integer(b), do: min(a, b)

  defp deadline_expired?(:infinity), do: false
  defp deadline_expired?(deadline) when is_integer(deadline), do: now_ms() >= deadline

  defp remaining_ms(:infinity), do: :infinity
  defp remaining_ms(deadline) when is_integer(deadline), do: max(deadline - now_ms(), 0)

  defp put_handle(state, handle_id, kind) do
    %{state | active_handles: Map.put(state.active_handles, handle_id, kind)}
  end

  defp delete_handle(state, handle_id) do
    %{state | active_handles: Map.delete(state.active_handles, handle_id)}
  end

  defp disconnect_events(active_handles, reason) do
    err = Error.new(:disconnected, reason)

    active_handles
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(&{:terminal_event, &1, {:error, err}})
  end

  defp build_record(item) do
    with {:ok, rr_type} <- Record.code_to_rr_type(item.type),
         {:ok, rr_class} <- Record.code_to_rr_class(item.class) do
      {:ok,
       %Record{
         name: item.name,
         type: rr_type,
         class: rr_class,
         rdata: item.rdata,
         ttl: nil,
         interface_index: Flags.index_from_interface(item.interface)
       }}
    end
  end

  defp encode_rr_class(rr_class) do
    case Record.rr_class_to_code(rr_class) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:invalid_option, {:class, rr_class}}}
    end
  end

  defp encode_rr_type(rr_type) do
    case Record.rr_type_to_code(rr_type) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:invalid_option, {:type, rr_type}}}
    end
  end

  defp safe_call(fun) do
    fun.()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :disconnected}
  end

  defp call_timeout_with_grace(:infinity), do: :infinity
  defp call_timeout_with_grace(ms) when is_integer(ms) and ms >= 0, do: ms + @call_timeout_grace

  defp validate_avahi_ttl(ttl) when is_integer(ttl) and ttl >= 1 and ttl <= @max_u32, do: :ok
  defp validate_avahi_ttl(ttl), do: {:error, {:invalid_option, {:ttl, ttl}}}

  defp validate_rdata(rdata) when is_binary(rdata) and byte_size(rdata) <= @max_u16, do: :ok

  defp validate_rdata(rdata) when is_binary(rdata),
    do: {:error, {:invalid_option, {:rdata, :too_long}}}

  defp validate_rdata(other), do: {:error, {:invalid_option, {:rdata, other}}}

  defp format_ip(ip), do: ip |> :inet.ntoa() |> List.to_string()

  # Mirror zeroconf_bonjour's reverse-lookup policy: pass flags = 0 for
  # loopback (127.0.0.0/8, ::1) and link-local (169.254.0.0/16, fe80::/10), and
  # force AVAHI_LOOKUP_USE_MULTICAST (2) for ordinary LAN/global addresses so
  # mDNS takes precedence over conflicting unicast PTRs when wide-area DNS is
  # enabled.
  defp reverse_lookup_flags({127, _, _, _}), do: 0
  defp reverse_lookup_flags({169, 254, _, _}), do: 0
  defp reverse_lookup_flags({0, 0, 0, 0, 0, 0, 0, 1}), do: 0
  defp reverse_lookup_flags({h1, _, _, _, _, _, _, _}) when h1 in 0xFE80..0xFEBF, do: 0
  defp reverse_lookup_flags(_ip), do: Flags.lookup_flags(use_multicast: true)

  defp parse_ip(addr) when is_binary(addr) do
    case :inet.parse_strict_address(String.to_charlist(addr)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp parse_ip(_other), do: :error

  defp validate_keyword_list(opts, key) do
    if Keyword.keyword?(opts),
      do: :ok,
      else: {:error, Error.new(:invalid_option, {key, opts})}
  end

  defp validate_dbus_module(mod) when is_atom(mod) and mod != nil and not is_boolean(mod),
    do: :ok

  defp validate_dbus_module(other), do: {:error, Error.new(:invalid_option, {:dbus, other})}

  defp validate_timeout(:infinity, _key), do: :ok
  defp validate_timeout(ms, _key) when is_integer(ms) and ms >= 0 and ms <= @max_u32, do: :ok
  defp validate_timeout(other, key), do: {:error, Error.new(:invalid_option, {key, other})}

  defp validate_non_neg_integer(n, _key) when is_integer(n) and n >= 0, do: :ok

  defp validate_non_neg_integer(other, key),
    do: {:error, Error.new(:invalid_option, {key, other})}

  defp validate_boolean(b, _key) when is_boolean(b), do: :ok
  defp validate_boolean(other, key), do: {:error, Error.new(:invalid_option, {key, other})}

  defp normalize_domain("", default) when is_binary(default) and byte_size(default) > 0,
    do: default

  defp normalize_domain("", _default), do: "local"
  defp normalize_domain(domain, _default), do: domain

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value

  # Avahi stores TXT records in AvahiStringList in reverse order (appending
  # prepends to the linked list), and ServiceResolver.Found serializes that list
  # head-to-tail via avahi_dbus_append_string_list. Reverse the Found payload at
  # the adapter boundary to restore DNS TXT wire order.
  defp normalize_found_txt(entries) when is_list(entries), do: Enum.reverse(entries)

  defp to_error(%Error{} = err), do: err
  defp to_error(:collision), do: Error.new(:collision)
  defp to_error(:timeout), do: Error.new(:timeout)
  defp to_error(:disconnected), do: Error.new(:disconnected)
  defp to_error(:not_found), do: Error.new(:not_found)
  defp to_error({:invalid_option, detail}), do: Error.new(:invalid_option, detail)
  defp to_error(:invalid_registration), do: Error.new(:invalid_option, :registration)
  defp to_error(:invalid_update), do: Error.new(:invalid_option, :update)
  defp to_error(:not_established), do: Error.new(:invalid_state, :not_established)
  defp to_error(:not_a_service), do: Error.new(:invalid_state, :not_a_service)
  defp to_error(:not_a_record), do: Error.new(:invalid_state, :not_a_record)
  defp to_error(:not_an_entry_group), do: Error.new(:invalid_state, :not_an_entry_group)
  defp to_error(:freed), do: Error.new(:invalid_state, :freed)
  defp to_error({:avahi_failure, detail}), do: Error.new(:daemon_error, detail)
  defp to_error({:dbus_error, detail}), do: Error.new(:daemon_error, detail)
  defp to_error(other), do: Error.new(:daemon_error, other)
end
