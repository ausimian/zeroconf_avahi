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

  ## Host Address Resolution (`watch_host/3`)

  `watch_host/3` uses Avahi `RecordBrowser` objects instead of
  `HostNameResolver` so that every matching address record on each interface is
  enumerated rather than a single daemon-selected address:

    * `family: :inet` opens one `RecordBrowser` for `IN` `A` records.
    * `family: :inet6` opens one `RecordBrowser` for `IN` `AAAA` records.
    * `family: :any` coordinates two `RecordBrowser`s (`A` and `AAAA`) under a
      single handle, emitting `:all_for_now` only once both browsers have
      reported `AllForNow`, retiring both on terminal failure, and freeing both
      on cancellation, timeout, or owner exit.

  ## Host Alias Registration (`register_alias/4`)

  `register_alias/4` publishes forward `IN` `A` (4-byte IPv4) or `IN` `AAAA`
  (16-byte IPv6) records via `EntryGroup.AddRecord` rather than `AddAddress`:

    * `shared: false` (default) sets `AVAHI_PUBLISH_UNIQUE` so conflicting
      registrations for the same alias hostname and record type return
      `{:error, :collision}`.
    * `shared: true` sets `AVAHI_PUBLISH_ALLOW_MULTIPLE` so multiple addresses
      can be published under the same alias hostname.
    * `:ttl` (default `120`, range `1..0xFFFF_FFFF`) is passed directly to
      `AddRecord`.
    * Alias handles support updates via `update_record/4`, which resets,
      re-adds the record with its original publish flags, and re-commits the
      handle's `EntryGroup` (rolling back to the previous record on collision
      or failure) so shared withdrawals and unique collision checks are
      enforced reliably on Avahi 0.8.
    * Because `AddRecord` only publishes the forward `A` or `AAAA` record, it
      never creates or overwrites reverse PTR entries for the IP address.

  ## Dual-Stack Event Coalescing

  On dual-stack interfaces, `avahi-daemon` emits separate `ItemNew` and
  `ItemRemove` signals for IPv4 (`AVAHI_PROTO_INET`) and IPv6
  (`AVAHI_PROTO_INET6`) on the same interface. All browser handles
  (`browse_services/3`, `browse_service_types/2`, `browse_domains/2`,
  `watch_record/4`, and `watch_host/3`) track contributing protocols per handle
  and public item identity (preserving distinct `interface_index` values):

    * `*_added` is emitted only when an item transitions from no contributing
      protocols to at least one.
    * `*_removed` is emitted only when the last contributing protocol for that
      item is removed.

  ## Discovery Delivery Modes

  Public continuous discovery functions (`Zeroconf.browse_services/3`,
  `Zeroconf.browse_service_types/2`, `Zeroconf.browse_domains/2`, and
  `Zeroconf.watch_record/4`) default to lazy event-payload streams and opt into
  immediate `{ref, event}` message subscriptions with `into: pid`. Both modes
  accept `timeout: :infinity` (default) or a finite millisecond budget
  (`0..0xFFFF_FFFF`):

      # Bounded lazy stream (opens the Avahi browser on enumeration, ends normally
      # after 3 seconds without a sentinel, and frees the browser)
      Zeroconf.browse_services(zc, "_http._tcp", timeout: 3_000)
      |> Enum.to_list()

      # Bounded message subscription owned by the `:into` recipient (releases the
      # browser and delivers `{^ref, :timeout}` once on expiry)
      {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 3_000)

      receive do
        {^ref, :timeout} -> :done
      end

  Internal daemon batch markers (`:all_for_now` and `:done`) are not emitted on
  public continuous discovery handles; Avahi's `AllForNow` signal is ignored on
  service, service-type, and domain browsers without closing or interrupting
  them, and is preserved internally only on `RecordBrowser` and `watch_host/3`
  for finite `Zeroconf.query_record/4` and `Zeroconf.resolve_host/3` queries.

  On public discovery functions, `:into` designates the recipient and monitored
  owner (`:owner` is rejected). Publishing functions
  (`Zeroconf.register_service/2`, `Zeroconf.register_alias/4`, and
  `Zeroconf.register_record/3`) retain `:owner` for registration ownership.

  ## Subtype Browsing (`browse_services/3`)

  Pass the base service type (for example `"_http._tcp"`) together with the
  portable `:subtype` option (for example `subtype: "_admin"`). `Zeroconf.Avahi`
  validates both via `Zeroconf.Options`, encodes the Avahi D-Bus
  `ServiceBrowserPrepare` type argument as `"\#{subtype}._sub.\#{base_type}"`
  (trimming any trailing `"."` on `base_type`), and normalises every emitted
  `%Zeroconf.Instance{}` on `ItemNew` / `ItemRemove` back to the base service
  `type` so instances pass directly to `Zeroconf.resolve_service/3`.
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
  alias Zeroconf.Codec.{Rdata, Txt}
  alias Zeroconf.{Error, Instance, Options, Record, Service}

  @init_opt_keys [:dbus, :dbus_opts, :call_timeout, :max_retries, :watch_daemon]
  @default_call_timeout 5_000
  @default_max_retries 5
  @call_timeout_grace 1_000
  @pending_timeout_grace 25
  @max_u16 65_535
  @max_u32 0xFFFF_FFFF

  @type deadline :: integer() | :infinity

  @type host_rr_type :: :a | :aaaa

  @type host_watch_group :: %{
          children: %{optional(Server.handle_id()) => host_rr_type()},
          pending_all_for_now: MapSet.t(Server.handle_id())
        }

  @type pending_host_watch :: %{
          pending_children: %{optional(pending_token()) => host_rr_type()},
          started_children: %{optional(Server.handle_id()) => host_rr_type()},
          buffered_events: [{Server.handle_id(), term()}]
        }

  @type watcher_kind ::
          :service_browser
          | :service_type_browser
          | :domain_browser
          | :record_browser

  @type handle_kind ::
          {:service, Service.t(), non_neg_integer()}
          | :record
          | watcher_kind()
          | {:host_watch, host_watch_group()}

  @type pending_token :: reference()

  @type pending_kind ::
          {:register_service, String.t()}
          | :register_record
          | {:update_record, Server.handle_id()}
          | {:queued_update_record, Server.handle_id()}
          | {:watcher, watcher_kind()}
          | {:host_watch, pending_host_watch()}
          | :resolve_service_meta
          | :resolve_address

  @type queued_update :: {pending_token(), binary(), pos_integer(), deadline()}

  @type pending_entry :: %{
          kind: pending_kind(),
          deadline: deadline(),
          timer_ref: reference() | nil
        }

  @type tracked_item_key ::
          Instance.t()
          | {String.t(), String.t(), non_neg_integer()}
          | {String.t(), non_neg_integer()}
          | Record.t()
          | {:inet.ip_address(), non_neg_integer()}

  @type tracked_items :: %{optional(tracked_item_key()) => MapSet.t(Flags.avahi_protocol())}

  @type state :: %__MODULE__{
          server: pid(),
          call_timeout: timeout(),
          active_handles: %{optional(Server.handle_id()) => handle_kind()},
          host_children: %{optional(Server.handle_id()) => Server.handle_id()},
          tracked_items: %{optional(Server.handle_id()) => tracked_items()},
          pending: %{optional(pending_token()) => pending_entry()},
          pending_child_tokens: %{optional(pending_token()) => pending_token()},
          pending_host_handles: %{optional(Server.handle_id()) => pending_token()},
          active_updates: %{optional(Server.handle_id()) => pending_token()},
          update_queues: %{optional(Server.handle_id()) => [queued_update()]},
          recent_update_tokens: %{optional(pending_token()) => Server.handle_id()}
        }

  defstruct [
    :server,
    call_timeout: @default_call_timeout,
    active_handles: %{},
    host_children: %{},
    tracked_items: %{},
    pending: %{},
    pending_child_tokens: %{},
    pending_host_handles: %{},
    active_updates: %{},
    update_queues: %{},
    recent_update_tokens: %{}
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
    gen_timeout = remaining_ms_with_grace(deadline, @pending_timeout_grace)

    case safe_call(fn ->
           Server.update_service_txt_versioned(
             state.server,
             handle_id,
             txt,
             gen_timeout,
             deadline
           )
         end) do
      {:ok, ver} -> {:ok, update_service_handle_txt(state, handle_id, txt, ver)}
      {:error, reason} -> {:error, to_error(reason), state}
    end
  end

  defp update_service_handle_txt(state, handle_id, txt, ver) do
    case Map.fetch(state.active_handles, handle_id) do
      {:ok, {:service, %Service{} = service, current_ver}} when ver > current_ver ->
        put_handle(state, handle_id, {:service, %{service | txt: txt}, ver})

      _other ->
        state
    end
  end

  @impl Zeroconf.Backend
  def register_alias(hostname, ip, opts, %__MODULE__{} = state) do
    if_idx = Keyword.get(opts, :interface_index, 0)
    ttl = Keyword.get(opts, :ttl, Flags.default_ttl_host_name())
    shared = Keyword.get(opts, :shared, false)

    with :ok <- Options.validate_non_empty_binary(hostname, :hostname),
         :ok <- Options.validate_interface_index(if_idx),
         :ok <- Options.validate_publish_ttl(ttl),
         :ok <- validate_boolean(shared, :shared),
         {:ok, rr_type, rdata} <- Rdata.encode_ip(ip) do
      spec = %{
        interface: Flags.interface_from_index(if_idx),
        protocol: Flags.proto_unspec(),
        flags: Flags.record_publish_flags(shared: shared),
        name: hostname,
        class: Flags.dns_class_in(),
        type: host_rr_type_code(rr_type),
        ttl: ttl,
        rdata: rdata
      }

      do_register_record(state, spec, call_deadline(opts, state.call_timeout))
    else
      {:error, reason} ->
        {:error, to_error(reason), state}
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
         :ok <- Options.validate_publish_ttl(ttl) do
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
      token = make_ref()

      if Map.has_key?(state.active_updates, handle_id) do
        item = {token, rdata, ttl, deadline}

        queued_state = %{
          state
          | update_queues: Map.update(state.update_queues, handle_id, [item], &(&1 ++ [item]))
        }

        {:pending, token,
         put_pending(
           queued_state,
           token,
           {:queued_update_record, handle_id},
           deadline,
           @pending_timeout_grace
         )}
      else
        :ok = Server.start_update_record(state.server, token, handle_id, rdata, ttl, deadline)

        active_state = %{
          state
          | active_updates: Map.put(state.active_updates, handle_id, token)
        }

        {:pending, token,
         put_pending(
           active_state,
           token,
           {:update_record, handle_id},
           deadline,
           @pending_timeout_grace
         )}
      end
    end
  end

  @impl Zeroconf.Backend
  def browse_services(type, opts, %__MODULE__{} = state) do
    with :ok <- Options.validate_keyword_list(opts),
         :ok <- Options.validate_browse_service_type(type),
         {:ok, subtype} <- fetch_browse_subtype(opts),
         :ok <- validate_browse_subtype_pair(type, subtype) do
      params = %{
        interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
        protocol: Flags.proto_unspec(),
        type: encode_browse_service_type(type, subtype),
        domain: Keyword.get(opts, :domain, ""),
        flags: 0
      }

      start_watcher(state, :service_browser, params, opts)
    else
      {:error, %Error{} = err} ->
        {:error, err, state}
    end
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
    deadline = call_deadline(opts, state.call_timeout)

    case host_watch_rr_types(family) do
      {:ok, rr_types} ->
        do_watch_host(state, hostname, opts, rr_types, deadline)

      {:error, reason} ->
        {:error, to_error(reason), state}
    end
  end

  defp do_watch_host(state, hostname, opts, rr_types, deadline) do
    if deadline_expired?(deadline) do
      {:error, to_error(:timeout), state}
    else
      base_params = %{
        interface: Flags.interface_from_index(Keyword.get(opts, :interface_index, 0)),
        protocol: Flags.proto_unspec(),
        name: hostname,
        class: Flags.dns_class_in(),
        flags: 0,
        deadline: deadline
      }

      start_host_watch(state, rr_types, base_params, deadline)
    end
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
    case Map.fetch(state.active_handles, handle_id) do
      {:ok, {:host_watch, %{children: children}}} ->
        Enum.each(Map.keys(children), fn child_id ->
          :ok = Server.cancel_async(state.server, child_id)
        end)

        {:ok, delete_host_watch(state, handle_id, children)}

      _other ->
        gen_timeout = call_timeout_with_grace(state.call_timeout)
        _ = safe_call(fn -> Server.cancel(state.server, handle_id, gen_timeout) end)
        {:ok, delete_handle(state, handle_id)}
    end
  end

  @impl Zeroconf.Backend
  def cancel_pending(token, %__MODULE__{} = state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        cancel_recent_update_token(state, token)

      {entry, next_pending} ->
        cancel_timer_safe(entry.timer_ref)
        next_state = cancel_pending_entry(%{state | pending: next_pending}, token, entry)
        {:retired, next_state}
    end
  end

  defp cancel_recent_update_token(state, token) do
    case Map.pop(state.recent_update_tokens, token) do
      {nil, _recent} ->
        {:retired, state}

      {handle_id, next_recent} ->
        :ok = Server.rollback_update_async(state.server, handle_id, token)
        {:retired, %{state | recent_update_tokens: next_recent}}
    end
  end

  @impl Zeroconf.Backend
  def handle_info({:avahi_disconnected, reason}, %__MODULE__{} = state) do
    cancel_all_pending_timers(state.pending)
    events = disconnect_events(state.active_handles, reason)
    {:stop, {:disconnected, reason}, events, clear_all_state(state)}
  end

  def handle_info({:EXIT, server_pid, reason}, %__MODULE__{server: server_pid} = state) do
    cancel_all_pending_timers(state.pending)
    events = disconnect_events(state.active_handles, reason)
    {:stop, {:disconnected, reason}, events, clear_all_state(state)}
  end

  def handle_info({:avahi_pending_timeout, token}, %__MODULE__{} = state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        {:ok, [], state}

      {entry, next_pending} ->
        next_state = cancel_pending_entry(%{state | pending: next_pending}, token, entry)
        {:ok, [{:pending_reply, token, {:error, to_error(:timeout)}}], next_state}
    end
  end

  def handle_info({:avahi_pending_reply, token, raw_result}, %__MODULE__{} = state) do
    case Map.pop(state.pending_child_tokens, token) do
      {public_token, next_child_tokens} when public_token != nil ->
        handle_host_watch_child_reply(
          %{state | pending_child_tokens: next_child_tokens},
          public_token,
          token,
          raw_result
        )

      {nil, _child_tokens} ->
        handle_direct_pending_reply(state, token, raw_result)
    end
  end

  def handle_info({:avahi_drain_update_queue, handle_id, completed_token}, %__MODULE__{} = state) do
    next_state = %{
      state
      | recent_update_tokens: Map.delete(state.recent_update_tokens, completed_token)
    }

    if Map.get(next_state.active_updates, handle_id) == completed_token do
      drain_next_update(
        %{next_state | active_updates: Map.delete(next_state.active_updates, handle_id)},
        handle_id,
        []
      )
    else
      {:ok, [], next_state}
    end
  end

  def handle_info({:avahi_event, handle_id, raw_event}, %__MODULE__{} = state) do
    handle_avahi_event(state, handle_id, raw_event)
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
    service = build_registered_service(est, domain)

    {:ok, [{:pending_reply, token, {:service_registered, handle_id, service}}],
     put_handle(state, handle_id, {:service, service, 0})}
  end

  defp translate_pending_reply(state, token, :register_record, {:ok, handle_id, {:record, _est}}) do
    {:ok, [{:pending_reply, token, {:handle, handle_id}}], put_handle(state, handle_id, :record)}
  end

  defp translate_pending_reply(state, token, {:update_record, handle_id}, :ok) do
    schedule_drain_update_queue(handle_id, token)

    next_state = %{
      state
      | recent_update_tokens: Map.put(state.recent_update_tokens, token, handle_id)
    }

    {:ok, [{:pending_reply, token, :ok}], next_state}
  end

  defp translate_pending_reply(state, token, {:update_record, handle_id}, {:error, reason}) do
    schedule_drain_update_queue(handle_id, token)
    {:ok, [{:pending_reply, token, {:error, to_error(reason)}}], state}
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
       when kind == :register_record or elem(kind, 0) == :register_service do
    {:ok, [{:pending_reply, token, {:error, :collision}}], state}
  end

  defp translate_pending_reply(state, token, _kind, {:error, reason}) do
    {:ok, [{:pending_reply, token, {:error, to_error(reason)}}], state}
  end

  defp handle_direct_pending_reply(state, token, raw_result) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        if raw_result == :ok do
          :ok = Server.cancel_pending_async(state.server, token)
        else
          maybe_cancel_late_handle(state, raw_result)
        end

        {:ok, [], state}

      {entry, next_pending} ->
        cancel_timer_safe(entry.timer_ref)
        next_state = %{state | pending: next_pending}

        if not match?({:error, _}, raw_result) and deadline_expired?(entry.deadline) do
          cleanup_expired_direct_reply(next_state, token, entry.kind, raw_result)
          {:ok, [{:pending_reply, token, {:error, to_error(:timeout)}}], next_state}
        else
          translate_pending_reply(next_state, token, entry.kind, raw_result)
        end
    end
  end

  defp cleanup_expired_direct_reply(state, token, {:update_record, handle_id}, :ok) do
    :ok = Server.rollback_update_async(state.server, handle_id, token)
    schedule_drain_update_queue(handle_id, token)
  end

  defp cleanup_expired_direct_reply(state, _token, _kind, raw_result) do
    maybe_cancel_late_handle(state, raw_result)
  end

  defp handle_host_watch_child_reply(state, public_token, child_token, raw_result) do
    case Map.fetch(state.pending, public_token) do
      {:ok, %{kind: {:host_watch, hw}} = entry} ->
        {rr_type, remaining_pending} = Map.pop!(hw.pending_children, child_token)
        next_hw = %{hw | pending_children: remaining_pending}
        apply_host_watch_child_reply(state, public_token, entry, next_hw, rr_type, raw_result)

      :error ->
        maybe_cancel_late_handle(state, raw_result)
        {:ok, [], state}
    end
  end

  defp apply_host_watch_child_reply(state, public_token, entry, hw, _rr_type, {:error, reason}) do
    cancel_timer_safe(entry.timer_ref)

    next_state =
      %{state | pending: Map.delete(state.pending, public_token)}
      |> cleanup_pending_host_watch(hw)

    {:ok, [{:pending_reply, public_token, {:error, to_error(reason)}}], next_state}
  end

  defp apply_host_watch_child_reply(
         state,
         public_token,
         entry,
         hw,
         rr_type,
         {:ok, child_handle_id}
       ) do
    if deadline_expired?(entry.deadline) do
      cancel_timer_safe(entry.timer_ref)
      :ok = Server.cancel_async(state.server, child_handle_id)

      next_state =
        %{state | pending: Map.delete(state.pending, public_token)}
        |> cleanup_pending_host_watch(hw)

      {:ok, [{:pending_reply, public_token, {:error, to_error(:timeout)}}], next_state}
    else
      started_children = Map.put(hw.started_children, child_handle_id, rr_type)

      if map_size(hw.pending_children) > 0 do
        next_entry = %{entry | kind: {:host_watch, %{hw | started_children: started_children}}}

        next_state = %{
          state
          | pending: Map.put(state.pending, public_token, next_entry),
            pending_host_handles:
              Map.put(state.pending_host_handles, child_handle_id, public_token)
        }

        {:ok, [], next_state}
      else
        activate_host_watch(state, public_token, entry, started_children, hw.buffered_events)
      end
    end
  end

  defp activate_host_watch(state, public_token, entry, started_children, buffered_events) do
    cancel_timer_safe(entry.timer_ref)
    child_ids = Map.keys(started_children)
    public_handle_id = Enum.min(child_ids)

    group = %{
      children: started_children,
      pending_all_for_now: MapSet.new(child_ids)
    }

    next_host_children =
      Enum.reduce(child_ids, state.host_children, fn id, acc ->
        Map.put(acc, id, public_handle_id)
      end)

    activated_state = %{
      state
      | pending: Map.delete(state.pending, public_token),
        pending_host_handles: Map.drop(state.pending_host_handles, child_ids),
        active_handles: Map.put(state.active_handles, public_handle_id, {:host_watch, group}),
        host_children: next_host_children
    }

    {replayed_events, final_state} =
      replay_host_watch_events(activated_state, Enum.reverse(buffered_events))

    {:ok, [{:pending_reply, public_token, {:handle, public_handle_id}} | replayed_events],
     final_state}
  end

  defp replay_host_watch_events(state, []), do: {[], state}

  defp replay_host_watch_events(state, events) do
    {rev_out, final_state} =
      Enum.reduce(events, {[], state}, fn {child_id, raw_event}, {acc, st} ->
        {:ok, emitted, next_st} = handle_avahi_event(st, child_id, raw_event)
        {Enum.reverse(emitted, acc), next_st}
      end)

    {Enum.reverse(rev_out), final_state}
  end

  defp maybe_cancel_late_handle(state, {:ok, handle_id, _registration}) do
    cancel_inactive_handle(state, handle_id)
  end

  defp maybe_cancel_late_handle(state, {:ok, handle_id}) do
    cancel_inactive_handle(state, handle_id)
  end

  defp maybe_cancel_late_handle(_state, _other), do: :ok

  defp cancel_inactive_handle(state, handle_id) do
    if not active_server_handle?(state, handle_id) do
      :ok = Server.cancel_async(state.server, handle_id)
    end

    :ok
  end

  defp active_server_handle?(state, handle_id) do
    Map.has_key?(state.active_handles, handle_id) or
      Map.has_key?(state.host_children, handle_id) or
      Map.has_key?(state.pending_host_handles, handle_id)
  end

  defp cancel_pending_entry(state, _token, %{kind: {:host_watch, hw}}) do
    cleanup_pending_host_watch(state, hw)
  end

  defp cancel_pending_entry(state, token, %{kind: {:queued_update_record, handle_id}}) do
    remove_queued_update(state, handle_id, token)
  end

  defp cancel_pending_entry(state, token, %{kind: {:update_record, handle_id}}) do
    :ok = Server.cancel_pending_async(state.server, token)
    schedule_drain_update_queue(handle_id, token)
    state
  end

  defp cancel_pending_entry(state, token, _entry) do
    :ok = Server.cancel_pending_async(state.server, token)
    state
  end

  defp schedule_drain_update_queue(handle_id, token) do
    send(self(), {:avahi_drain_update_queue, handle_id, token})
    :ok
  end

  defp remove_queued_update(state, handle_id, token) do
    case Map.fetch(state.update_queues, handle_id) do
      :error ->
        state

      {:ok, queue} ->
        remaining = Enum.reject(queue, fn {q_token, _, _, _} -> q_token == token end)
        put_update_queue(state, handle_id, remaining)
    end
  end

  defp put_update_queue(state, handle_id, []) do
    %{state | update_queues: Map.delete(state.update_queues, handle_id)}
  end

  defp put_update_queue(state, handle_id, queue) do
    %{state | update_queues: Map.put(state.update_queues, handle_id, queue)}
  end

  defp drain_next_update(state, handle_id, rev_events) do
    case Map.get(state.update_queues, handle_id, []) do
      [] ->
        {:ok, Enum.reverse(rev_events), put_update_queue(state, handle_id, [])}

      [{q_token, q_rdata, q_ttl, q_deadline} | rest] ->
        next_state = put_update_queue(state, handle_id, rest)

        dispatch_queued_update(
          next_state,
          handle_id,
          q_token,
          q_rdata,
          q_ttl,
          q_deadline,
          rev_events
        )
    end
  end

  defp dispatch_queued_update(state, handle_id, q_token, q_rdata, q_ttl, q_deadline, rev_events) do
    case Map.fetch(state.pending, q_token) do
      :error ->
        drain_next_update(state, handle_id, rev_events)

      {:ok, q_entry} ->
        if deadline_expired?(q_deadline) do
          cancel_timer_safe(q_entry.timer_ref)
          popped = %{state | pending: Map.delete(state.pending, q_token)}
          ev = {:pending_reply, q_token, {:error, to_error(:timeout)}}
          drain_next_update(popped, handle_id, [ev | rev_events])
        else
          promoted_entry = %{q_entry | kind: {:update_record, handle_id}}

          :ok =
            Server.start_update_record(
              state.server,
              q_token,
              handle_id,
              q_rdata,
              q_ttl,
              q_deadline
            )

          dispatched = %{
            state
            | pending: Map.put(state.pending, q_token, promoted_entry),
              active_updates: Map.put(state.active_updates, handle_id, q_token)
          }

          {:ok, Enum.reverse(rev_events), dispatched}
        end
    end
  end

  defp cleanup_pending_host_watch(state, hw) do
    pending_tokens = Map.keys(hw.pending_children)
    started_ids = Map.keys(hw.started_children)

    Enum.each(pending_tokens, fn child_token ->
      :ok = Server.cancel_pending_async(state.server, child_token)
    end)

    Enum.each(started_ids, fn child_id ->
      :ok = Server.cancel_async(state.server, child_id)
    end)

    %{
      state
      | pending_child_tokens: Map.drop(state.pending_child_tokens, pending_tokens),
        pending_host_handles: Map.drop(state.pending_host_handles, started_ids)
    }
  end

  defp clear_all_state(state) do
    %{
      state
      | active_handles: %{},
        host_children: %{},
        tracked_items: %{},
        pending: %{},
        pending_child_tokens: %{},
        pending_host_handles: %{},
        active_updates: %{},
        update_queues: %{},
        recent_update_tokens: %{}
    }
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

  defp handle_avahi_event(state, handle_id, raw_event) do
    cond do
      Map.has_key?(state.host_children, handle_id) ->
        public_handle_id = Map.fetch!(state.host_children, handle_id)
        {:host_watch, group} = Map.fetch!(state.active_handles, public_handle_id)
        translate_host_watch_event(state, public_handle_id, handle_id, group, raw_event)

      Map.has_key?(state.pending_host_handles, handle_id) ->
        public_token = Map.fetch!(state.pending_host_handles, handle_id)
        handle_pending_host_watch_event(state, public_token, handle_id, raw_event)

      Map.has_key?(state.active_handles, handle_id) ->
        kind = Map.fetch!(state.active_handles, handle_id)
        translate_handle_event(state, handle_id, kind, raw_event)

      true ->
        {:ok, [], state}
    end
  end

  defp handle_pending_host_watch_event(state, public_token, child_id, {:error, reason}) do
    case Map.pop(state.pending, public_token) do
      {%{kind: {:host_watch, hw}} = entry, next_pending} ->
        cancel_timer_safe(entry.timer_ref)
        remaining_hw = %{hw | started_children: Map.delete(hw.started_children, child_id)}

        next_state =
          %{
            state
            | pending: next_pending,
              pending_host_handles: Map.delete(state.pending_host_handles, child_id)
          }
          |> cleanup_pending_host_watch(remaining_hw)

        {:ok, [{:pending_reply, public_token, {:error, to_error(reason)}}], next_state}

      {nil, _pending} ->
        {:ok, [], state}
    end
  end

  defp handle_pending_host_watch_event(state, public_token, child_id, {:item_new, _} = raw_event) do
    buffer_pending_host_event(state, public_token, child_id, raw_event)
  end

  defp handle_pending_host_watch_event(
         state,
         public_token,
         child_id,
         {:item_remove, _} = raw_event
       ) do
    buffer_pending_host_event(state, public_token, child_id, raw_event)
  end

  defp handle_pending_host_watch_event(state, public_token, child_id, :all_for_now) do
    buffer_pending_host_event(state, public_token, child_id, :all_for_now)
  end

  defp handle_pending_host_watch_event(state, _public_token, _child_id, _ignored) do
    {:ok, [], state}
  end

  defp buffer_pending_host_event(state, public_token, child_id, raw_event) do
    case Map.fetch(state.pending, public_token) do
      {:ok, %{kind: {:host_watch, hw}} = entry} ->
        next_hw = %{hw | buffered_events: [{child_id, raw_event} | hw.buffered_events]}
        next_entry = %{entry | kind: {:host_watch, next_hw}}
        {:ok, [], %{state | pending: Map.put(state.pending, public_token, next_entry)}}

      :error ->
        {:ok, [], state}
    end
  end

  defp translate_host_watch_event(state, public_handle_id, child_id, group, {:error, reason}) do
    Enum.each(Map.keys(group.children), fn other_id ->
      if other_id != child_id do
        :ok = Server.cancel_async(state.server, other_id)
      end
    end)

    err = to_error(reason)
    next_state = delete_host_watch(state, public_handle_id, group.children)
    {:ok, [{:terminal_event, public_handle_id, {:error, err}}], next_state}
  end

  defp translate_host_watch_event(state, public_handle_id, child_id, group, {:item_new, item}) do
    emit_host_address_event(state, public_handle_id, child_id, group, :item_new, item)
  end

  defp translate_host_watch_event(state, public_handle_id, child_id, group, {:item_remove, item}) do
    emit_host_address_event(state, public_handle_id, child_id, group, :item_remove, item)
  end

  defp translate_host_watch_event(state, public_handle_id, child_id, group, :all_for_now) do
    if MapSet.member?(group.pending_all_for_now, child_id) do
      remaining = MapSet.delete(group.pending_all_for_now, child_id)
      next_group = %{group | pending_all_for_now: remaining}
      next_state = put_handle(state, public_handle_id, {:host_watch, next_group})

      if MapSet.size(remaining) == 0 do
        {:ok, [{:event, public_handle_id, :all_for_now}], next_state}
      else
        {:ok, [], next_state}
      end
    else
      {:ok, [], state}
    end
  end

  defp translate_host_watch_event(state, _public_handle_id, _child_id, _group, _ignored) do
    {:ok, [], state}
  end

  defp emit_host_address_event(state, public_handle_id, child_id, group, direction, item) do
    rr_type = Map.fetch!(group.children, child_id)

    case decode_host_address(rr_type, item) do
      {:ok, ip} ->
        if_idx = Flags.index_from_interface(item.interface)
        key = {ip, if_idx}

        case direction do
          :item_new ->
            track_item_new(
              state,
              public_handle_id,
              key,
              item.protocol,
              {:address_added, ip, if_idx}
            )

          :item_remove ->
            track_item_remove(
              state,
              public_handle_id,
              key,
              item.protocol,
              {:address_removed, ip, if_idx}
            )
        end

      :error ->
        {:ok, [], state}
    end
  end

  defp translate_handle_event(state, handle_id, _kind, {:error, reason}) do
    err = to_error(reason)
    {:ok, [{:terminal_event, handle_id, {:error, err}}], delete_handle(state, handle_id)}
  end

  defp translate_handle_event(
         state,
         handle_id,
         {:service, %Service{} = service, current_ver},
         {:service_renamed, est, ver}
       ) do
    {next_txt, next_ver} =
      if ver >= current_ver do
        {est.txt, ver}
      else
        {service.txt, current_ver}
      end

    updated = %{
      service
      | name: est.name,
        type: est.type,
        domain: normalize_domain(est.domain, service.domain),
        subtypes: est.subtypes,
        host: empty_to_nil(est.host),
        port: est.port,
        txt: next_txt,
        interface_index: Flags.index_from_interface(est.interface)
    }

    {:ok, [{:event, handle_id, {:service_renamed, updated}}],
     put_handle(state, handle_id, {:service, updated, next_ver})}
  end

  defp translate_handle_event(state, handle_id, :service_browser, {:item_new, item}) do
    instance = build_instance(item)
    track_item_new(state, handle_id, instance, item.protocol, {:service_added, instance})
  end

  defp translate_handle_event(state, handle_id, :service_browser, {:item_remove, item}) do
    instance = build_instance(item)
    track_item_remove(state, handle_id, instance, item.protocol, {:service_removed, instance})
  end

  defp translate_handle_event(state, handle_id, :service_type_browser, {:item_new, item}) do
    if_idx = Flags.index_from_interface(item.interface)
    key = {item.type, item.domain, if_idx}

    track_item_new(
      state,
      handle_id,
      key,
      item.protocol,
      {:service_type_added, item.type, item.domain, if_idx}
    )
  end

  defp translate_handle_event(state, handle_id, :service_type_browser, {:item_remove, item}) do
    if_idx = Flags.index_from_interface(item.interface)
    key = {item.type, item.domain, if_idx}

    track_item_remove(
      state,
      handle_id,
      key,
      item.protocol,
      {:service_type_removed, item.type, item.domain, if_idx}
    )
  end

  defp translate_handle_event(state, handle_id, :domain_browser, {:item_new, item}) do
    if_idx = Flags.index_from_interface(item.interface)
    key = {item.domain, if_idx}
    track_item_new(state, handle_id, key, item.protocol, {:domain_added, item.domain, if_idx})
  end

  defp translate_handle_event(state, handle_id, :domain_browser, {:item_remove, item}) do
    if_idx = Flags.index_from_interface(item.interface)
    key = {item.domain, if_idx}

    track_item_remove(
      state,
      handle_id,
      key,
      item.protocol,
      {:domain_removed, item.domain, if_idx}
    )
  end

  defp translate_handle_event(state, handle_id, :record_browser, {:item_new, item}) do
    case build_record(item) do
      {:ok, record} ->
        track_item_new(state, handle_id, record, item.protocol, {:record_added, record})

      :error ->
        {:ok, [], state}
    end
  end

  defp translate_handle_event(state, handle_id, :record_browser, {:item_remove, item}) do
    case build_record(item) do
      {:ok, record} ->
        track_item_remove(state, handle_id, record, item.protocol, {:record_removed, record})

      :error ->
        {:ok, [], state}
    end
  end

  defp translate_handle_event(state, handle_id, :record_browser, :all_for_now) do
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

  defp start_host_watch(state, rr_types, base_params, deadline) do
    public_token = make_ref()

    {pending_children, next_child_tokens} =
      Enum.reduce(rr_types, {%{}, state.pending_child_tokens}, fn rr_type,
                                                                  {children, child_map} ->
        child_token = make_ref()
        params = Map.put(base_params, :type, host_rr_type_code(rr_type))
        :ok = Server.start_watcher(state.server, child_token, :record_browser, params)
        {Map.put(children, child_token, rr_type), Map.put(child_map, child_token, public_token)}
      end)

    hw = %{
      pending_children: pending_children,
      started_children: %{},
      buffered_events: []
    }

    next_state =
      %{state | pending_child_tokens: next_child_tokens}
      |> put_pending(public_token, {:host_watch, hw}, deadline, 0)

    {:pending, public_token, next_state}
  end

  defp host_watch_rr_types(:inet), do: {:ok, [:a]}
  defp host_watch_rr_types(:inet6), do: {:ok, [:aaaa]}
  defp host_watch_rr_types(:any), do: {:ok, [:a, :aaaa]}
  defp host_watch_rr_types(other), do: {:error, {:invalid_option, {:family, other}}}

  defp host_rr_type_code(:a), do: Flags.dns_type_a()
  defp host_rr_type_code(:aaaa), do: Flags.dns_type_aaaa()

  defp decode_host_address(:a, %{class: 1, type: 1, rdata: rdata}) do
    case Rdata.decode_a(rdata) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp decode_host_address(:aaaa, %{class: 1, type: 28, rdata: rdata}) do
    case Rdata.decode_aaaa(rdata) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp decode_host_address(_rr_type, _item), do: :error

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

  defp remaining_ms(deadline) when is_integer(deadline), do: max(deadline - now_ms(), 0)

  defp remaining_ms_with_grace(:infinity, _grace), do: :infinity

  defp remaining_ms_with_grace(deadline, grace)
       when is_integer(deadline) and is_integer(grace) and grace >= 0 do
    remaining_ms(deadline) + grace
  end

  defp track_item_new(state, handle_id, key, protocol, event) do
    handle_items = Map.get(state.tracked_items, handle_id, %{})

    case Map.fetch(handle_items, key) do
      :error ->
        next_handle_items = Map.put(handle_items, key, MapSet.new([protocol]))

        {:ok, [{:event, handle_id, event}],
         put_tracked_items(state, handle_id, next_handle_items)}

      {:ok, protocols} ->
        if MapSet.member?(protocols, protocol) do
          {:ok, [], state}
        else
          next_handle_items = Map.put(handle_items, key, MapSet.put(protocols, protocol))
          {:ok, [], put_tracked_items(state, handle_id, next_handle_items)}
        end
    end
  end

  defp track_item_remove(state, handle_id, key, protocol, event) do
    with {:ok, handle_items} <- Map.fetch(state.tracked_items, handle_id),
         {:ok, protocols} <- Map.fetch(handle_items, key),
         true <- MapSet.member?(protocols, protocol) do
      remaining = MapSet.delete(protocols, protocol)

      if MapSet.size(remaining) == 0 do
        next_handle_items = Map.delete(handle_items, key)

        {:ok, [{:event, handle_id, event}],
         put_tracked_items(state, handle_id, next_handle_items)}
      else
        next_handle_items = Map.put(handle_items, key, remaining)
        {:ok, [], put_tracked_items(state, handle_id, next_handle_items)}
      end
    else
      _ -> {:ok, [], state}
    end
  end

  defp put_tracked_items(state, handle_id, handle_items) when map_size(handle_items) == 0 do
    %{state | tracked_items: Map.delete(state.tracked_items, handle_id)}
  end

  defp put_tracked_items(state, handle_id, handle_items) do
    %{state | tracked_items: Map.put(state.tracked_items, handle_id, handle_items)}
  end

  defp put_handle(state, handle_id, kind) do
    %{state | active_handles: Map.put(state.active_handles, handle_id, kind)}
  end

  defp delete_handle(state, handle_id) do
    {queued, next_queues} = Map.pop(state.update_queues, handle_id, [])

    Enum.each(queued, fn {q_token, _rdata, _ttl, _deadline} ->
      send(self(), {:avahi_pending_reply, q_token, {:error, :not_found}})
    end)

    next_recent =
      state.recent_update_tokens
      |> Enum.reject(fn {_tok, hid} -> hid == handle_id end)
      |> Map.new()

    %{
      state
      | active_handles: Map.delete(state.active_handles, handle_id),
        tracked_items: Map.delete(state.tracked_items, handle_id),
        active_updates: Map.delete(state.active_updates, handle_id),
        update_queues: next_queues,
        recent_update_tokens: next_recent
    }
  end

  defp delete_host_watch(state, public_handle_id, children) do
    %{
      state
      | active_handles: Map.delete(state.active_handles, public_handle_id),
        host_children: Map.drop(state.host_children, Map.keys(children)),
        tracked_items: Map.delete(state.tracked_items, public_handle_id)
    }
  end

  defp disconnect_events(active_handles, reason) do
    err = Error.new(:disconnected, reason)

    active_handles
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(&{:terminal_event, &1, {:error, err}})
  end

  defp build_registered_service(est, fallback_domain) do
    %Service{
      name: est.name,
      type: est.type,
      domain: normalize_domain(est.domain, fallback_domain),
      subtypes: est.subtypes,
      host: empty_to_nil(est.host),
      port: est.port,
      txt: est.txt,
      interface_index: Flags.index_from_interface(est.interface)
    }
  end

  defp build_instance(item) do
    %Instance{
      name: item.name,
      type: normalize_browse_instance_type(item.type),
      domain: item.domain,
      interface_index: Flags.index_from_interface(item.interface)
    }
  end

  defp fetch_browse_subtype(opts) do
    case Keyword.get_values(opts, :subtype) do
      [] ->
        {:ok, nil}

      [subtype] ->
        with :ok <- Options.validate_subtype(subtype) do
          {:ok, subtype}
        end

      [_first, _second | _rest] ->
        {:error, Error.new(:invalid_option, {:duplicate_option, :subtype})}
    end
  end

  defp validate_browse_subtype_pair(_type, nil), do: :ok

  defp validate_browse_subtype_pair(type, subtype) do
    Options.validate_browse_service_subtype_pair(type, subtype: subtype)
  end

  defp encode_browse_service_type(type, nil), do: type

  defp encode_browse_service_type(type, subtype) do
    base_type = String.trim_trailing(type, ".")
    "#{subtype}._sub.#{base_type}"
  end

  defp normalize_browse_instance_type(type) when is_binary(type) do
    stripped =
      case String.split(type, ".", parts: 3) do
        [label1, sub_label, base_type]
        when byte_size(label1) > 0 and byte_size(base_type) > 0 ->
          if String.downcase(sub_label) == "_sub", do: base_type, else: type

        _other ->
          type
      end

    String.trim_trailing(stripped, ".")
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
