defmodule Zeroconf.Avahi.Server do
  @moduledoc """
  Layer 2 OTP `GenServer` coordinating `org.freedesktop.Avahi.Server2`
  `*Prepare` -> signal match -> `Start()` lifecycle, independent `EntryGroup`
  registrations, and D-Bus signal routing over an injected `Zeroconf.Avahi.DBus`
  transport module.

  All browser and resolver creation enforces strict three-phase ordering:

    1. Invoke the `Server2.*Prepare` method to obtain the Avahi object path.
    2. Attach the D-Bus signal match rule for that object path and interface.
    3. Invoke `Start()` on the prepared object.

  If attaching the match rule or calling `Start()` fails, any created Avahi
  object and match rule are immediately cleaned up so no handles or daemon
  resources leak.
  """

  use GenServer

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec, Zeroconf.Avahi.Machine, Zeroconf.Avahi.DBus],
    exports: :all

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.DBus
  alias Zeroconf.Avahi.Machine.EntryGroup

  @default_call_timeout 5_000
  @call_timeout_grace 1_000
  @default_max_retries 5
  @max_i32 2_147_483_647
  @max_u16 65_535
  @max_u32 4_294_967_295
  @dbus_service "org.freedesktop.DBus"
  @dbus_path "/org/freedesktop/DBus"
  @dbus_interface "org.freedesktop.DBus"

  @type handle_id :: pos_integer()

  @type deadline :: integer() | :infinity

  @type handle_kind ::
          :entry_group
          | :service_browser
          | :service_type_browser
          | :domain_browser
          | :record_browser
          | :host_name_resolver
          | :service_resolver

  @type waiter :: GenServer.from() | {:async, pid(), term()} | nil

  @type handle_timer :: {reference(), reference()} | nil

  @type last_update :: {term(), EntryGroup.record_spec()} | nil

  @type deferred_record_update :: %{
          rdata: binary(),
          ttl: pos_integer(),
          deadline: deadline(),
          waiter: waiter(),
          token: term(),
          timer_ref: handle_timer()
        }

  @type record_update_state :: %{
          phase: :updating | :rolling_back,
          old_spec: EntryGroup.record_spec(),
          new_spec: EntryGroup.record_spec(),
          failure_reason: term() | nil
        }

  @type handle_entry :: %{
          id: handle_id(),
          token: term() | nil,
          kind: handle_kind(),
          path: String.t(),
          interface: String.t(),
          match_ref: DBus.match_ref() | nil,
          sink: pid() | nil,
          waiter: waiter(),
          timer_ref: handle_timer(),
          deadline: deadline(),
          machine: EntryGroup.t() | nil,
          record_update: record_update_state() | nil,
          last_update: last_update(),
          deferred_update: deferred_record_update() | nil,
          txt_version: non_neg_integer()
        }

  @type pending_call_entry :: %{
          id: term(),
          call_ref: DBus.call_ref() | nil,
          worker_pid: pid() | nil,
          worker_mon: reference() | nil,
          waiter: waiter(),
          timer_ref: reference() | nil,
          deadline: deadline()
        }

  @type t :: %__MODULE__{
          dbus: module(),
          conn: DBus.conn() | nil,
          sink: pid() | nil,
          connected?: boolean(),
          call_timeout: timeout(),
          max_retries: non_neg_integer(),
          next_id: handle_id(),
          handles: %{optional(handle_id()) => handle_entry()},
          by_match_ref: %{optional(DBus.match_ref()) => handle_id()},
          by_path: %{optional(String.t()) => handle_id()},
          by_token: %{optional(term()) => handle_id()},
          handle_order: [handle_id()],
          pending_calls: %{optional(term()) => pending_call_entry()},
          pending_call_order: [term()],
          sync_call_monitors: %{optional(reference()) => term()},
          server_state_match: DBus.match_ref() | nil,
          name_owner_match: DBus.match_ref() | nil,
          service_resolver_match: DBus.match_ref() | nil
        }

  defstruct [
    :dbus,
    :conn,
    :sink,
    connected?: false,
    call_timeout: @default_call_timeout,
    max_retries: @default_max_retries,
    next_id: 1,
    handles: %{},
    by_match_ref: %{},
    by_path: %{},
    by_token: %{},
    handle_order: [],
    pending_calls: %{},
    pending_call_order: [],
    sync_call_monitors: %{},
    server_state_match: nil,
    name_owner_match: nil,
    service_resolver_match: nil
  ]

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------

  @doc """
  Starts a `Zeroconf.Avahi.Server` process.

  ## Options

    * `:dbus` (required) — module implementing `Zeroconf.Avahi.DBus`.
    * `:dbus_opts` (optional, default `[]`) — keyword list forwarded to `dbus.connect/1`.
    * `:sink` (optional, default `nil`) — PID receiving `{:avahi_event, id, event}`
      and `{:avahi_disconnected, reason}` notifications. When `nil`, per-handle
      events route to each operation's calling process.
    * `:call_timeout` (optional, default `5_000`) — timeout for D-Bus calls and
      default registration/resolution timeouts (`:infinity` or non-negative integer).
    * `:max_retries` (optional, default `5`) — default `auto_rename` retry cap.
    * `:watch_daemon` (optional, default `true`) — subscribe to `Server2.StateChanged`
      and `org.freedesktop.DBus.NameOwnerChanged` for `org.freedesktop.Avahi`.
    * `:name` (optional) — `GenServer` registration name.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case parse_init_opts(opts) do
      {:ok, _cfg} ->
        case get_opt(opts, :name, nil) do
          nil -> GenServer.start_link(__MODULE__, opts)
          name -> GenServer.start_link(__MODULE__, opts, name: name)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Stops the server cleanly, freeing all active Avahi objects and closing D-Bus."
  @spec stop(GenServer.server(), timeout()) :: :ok
  def stop(server, timeout \\ @default_call_timeout) do
    GenServer.stop(server, :normal, timeout)
  end

  @doc "Registers a DNS-SD service in its own `EntryGroup` and waits until established."
  @spec register_service(
          GenServer.server(),
          EntryGroup.service_spec(),
          keyword(),
          timeout() | nil
        ) ::
          {:ok, handle_id(), EntryGroup.registration()} | {:error, term()}
  def register_service(server, spec, opts \\ [], call_timeout \\ nil)
      when is_map(spec) and is_list(opts) do
    sync_register(server, :service, spec, opts, call_timeout)
  end

  @doc "Updates the TXT record of an established service `EntryGroup` in place."
  @spec update_service_txt(
          GenServer.server(),
          handle_id(),
          [Messages.txt_input()],
          timeout(),
          deadline()
        ) :: :ok | {:error, term()}
  def update_service_txt(
        server,
        handle_id,
        txt,
        call_timeout \\ @default_call_timeout,
        deadline \\ :infinity
      ) do
    effective_deadline = resolve_sync_deadline(deadline, call_timeout)
    sync_call(server, {:update_service_txt, handle_id, txt, effective_deadline}, call_timeout)
  end

  @doc false
  @spec update_service_txt_versioned(
          GenServer.server(),
          handle_id(),
          [Messages.txt_input()],
          timeout(),
          deadline()
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def update_service_txt_versioned(
        server,
        handle_id,
        txt,
        call_timeout \\ @default_call_timeout,
        deadline \\ :infinity
      ) do
    effective_deadline = resolve_sync_deadline(deadline, call_timeout)

    sync_call(
      server,
      {:update_service_txt_versioned, handle_id, txt, effective_deadline},
      call_timeout
    )
  end

  @doc "Registers a `.local` host alias in its own `EntryGroup` and waits until established."
  @spec register_alias(
          GenServer.server(),
          EntryGroup.alias_spec(),
          keyword(),
          timeout() | nil
        ) ::
          {:ok, handle_id(), EntryGroup.registration()} | {:error, term()}
  def register_alias(server, spec, opts \\ [], call_timeout \\ nil)
      when is_map(spec) and is_list(opts) do
    sync_register(server, :alias, spec, opts, call_timeout)
  end

  @doc "Registers a raw DNS resource record in its own `EntryGroup` and waits until established."
  @spec register_record(
          GenServer.server(),
          EntryGroup.record_spec(),
          keyword(),
          timeout() | nil
        ) ::
          {:ok, handle_id(), EntryGroup.registration()} | {:error, term()}
  def register_record(server, spec, opts \\ [], call_timeout \\ nil)
      when is_map(spec) and is_list(opts) do
    sync_register(server, :record, spec, opts, call_timeout)
  end

  @doc """
  Updates the `rdata` and `ttl` of an established raw record `EntryGroup` by
  resetting, re-adding with its original publish flags, and re-committing,
  rolling back to the previous record on collision or failure.
  """
  @spec update_record(
          GenServer.server(),
          handle_id(),
          binary(),
          pos_integer(),
          timeout(),
          deadline()
        ) :: :ok | {:error, term()}
  def update_record(
        server,
        handle_id,
        rdata,
        ttl,
        call_timeout \\ @default_call_timeout,
        deadline \\ :infinity
      ) do
    effective_deadline = resolve_sync_deadline(deadline, call_timeout)
    sync_call(server, {:update_record, handle_id, rdata, ttl, effective_deadline}, call_timeout)
  end

  @doc "Starts an Avahi `ServiceBrowser` using `Prepare` -> match rule -> `Start()`."
  @spec browse_services(GenServer.server(), map(), timeout()) ::
          {:ok, handle_id()} | {:error, term()}
  def browse_services(server, params, call_timeout \\ @default_call_timeout)
      when is_map(params) do
    sync_watcher_call(server, :browse_services, params, call_timeout)
  end

  @doc "Starts an Avahi `ServiceTypeBrowser` using `Prepare` -> match rule -> `Start()`."
  @spec browse_service_types(GenServer.server(), map(), timeout()) ::
          {:ok, handle_id()} | {:error, term()}
  def browse_service_types(server, params, call_timeout \\ @default_call_timeout)
      when is_map(params) do
    sync_watcher_call(server, :browse_service_types, params, call_timeout)
  end

  @doc "Starts an Avahi `DomainBrowser` using `Prepare` -> match rule -> `Start()`."
  @spec browse_domains(GenServer.server(), map(), timeout()) ::
          {:ok, handle_id()} | {:error, term()}
  def browse_domains(server, params, call_timeout \\ @default_call_timeout) when is_map(params) do
    sync_watcher_call(server, :browse_domains, params, call_timeout)
  end

  @doc "Starts an Avahi `RecordBrowser` using `Prepare` -> match rule -> `Start()`."
  @spec watch_record(GenServer.server(), map(), timeout()) ::
          {:ok, handle_id()} | {:error, term()}
  def watch_record(server, params, call_timeout \\ @default_call_timeout) when is_map(params) do
    sync_watcher_call(server, :watch_record, params, call_timeout)
  end

  @doc "Starts an Avahi `HostNameResolver` using `Prepare` -> match rule -> `Start()`."
  @spec watch_host(GenServer.server(), map(), timeout()) ::
          {:ok, handle_id()} | {:error, term()}
  def watch_host(server, params, call_timeout \\ @default_call_timeout) when is_map(params) do
    sync_watcher_call(server, :watch_host, params, call_timeout)
  end

  @doc "Resolves SRV + TXT metadata via `ServiceResolverPrepare` -> match rule -> `Start()`."
  @spec resolve_service_meta(GenServer.server(), map(), timeout() | nil) ::
          {:ok, map()} | {:error, term()}
  def resolve_service_meta(server, params, call_timeout \\ nil) when is_map(params) do
    sync_resolve_call(server, :resolve_service_meta, params, call_timeout)
  end

  @doc "Performs a synchronous `Server2.ResolveAddress` reverse lookup."
  @spec resolve_address(GenServer.server(), map(), timeout() | nil) ::
          {:ok, map()} | {:error, term()}
  def resolve_address(server, params, call_timeout \\ nil) when is_map(params) do
    sync_resolve_call(server, :resolve_address, params, call_timeout)
  end

  @doc "Enqueues a non-blocking service registration for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_register_service(
          GenServer.server(),
          term(),
          EntryGroup.service_spec(),
          keyword()
        ) :: :ok
  def start_register_service(server, token, spec, opts \\ [])
      when is_map(spec) and is_list(opts) do
    GenServer.cast(server, {:start_register, token, {:service, spec}, opts, self()})
  end

  @doc "Enqueues a non-blocking host alias registration for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_register_alias(
          GenServer.server(),
          term(),
          EntryGroup.alias_spec(),
          keyword()
        ) :: :ok
  def start_register_alias(server, token, spec, opts \\ [])
      when is_map(spec) and is_list(opts) do
    GenServer.cast(server, {:start_register, token, {:alias, spec}, opts, self()})
  end

  @doc "Enqueues a non-blocking raw record registration for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_register_record(
          GenServer.server(),
          term(),
          EntryGroup.record_spec(),
          keyword()
        ) :: :ok
  def start_register_record(server, token, spec, opts \\ [])
      when is_map(spec) and is_list(opts) do
    GenServer.cast(server, {:start_register, token, {:record, spec}, opts, self()})
  end

  @doc "Enqueues a non-blocking record update for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_update_record(
          GenServer.server(),
          term(),
          handle_id(),
          binary(),
          pos_integer(),
          deadline()
        ) :: :ok
  def start_update_record(server, token, handle_id, rdata, ttl, deadline \\ :infinity) do
    GenServer.cast(
      server,
      {:start_update_record, token, handle_id, rdata, ttl, deadline, self()}
    )
  end

  @doc """
  Asynchronously rolls back a just-completed record update identified by
  `handle_id` and `token` (idempotent no-op if the handle was already
  rolled back, updated again, or cancelled).
  """
  @spec rollback_update_async(GenServer.server(), handle_id(), term()) :: :ok
  def rollback_update_async(server, handle_id, token) do
    GenServer.cast(server, {:rollback_update, handle_id, token})
  end

  @doc "Enqueues a non-blocking browser/watcher start for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_watcher(GenServer.server(), term(), handle_kind(), map()) :: :ok
  def start_watcher(server, token, kind, params) when is_map(params) do
    GenServer.cast(server, {:start_watcher, token, kind, params, self()})
  end

  @doc "Enqueues a non-blocking `ServiceResolver` for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_resolve_service_meta(GenServer.server(), term(), map()) :: :ok
  def start_resolve_service_meta(server, token, params) when is_map(params) do
    GenServer.cast(server, {:start_resolve_service_meta, token, params, self()})
  end

  @doc "Enqueues a non-blocking `Server2.ResolveAddress` lookup for `token` and delivers `{:avahi_pending_reply, token, result}` to sink."
  @spec start_resolve_address(GenServer.server(), term(), map()) :: :ok
  def start_resolve_address(server, token, params) when is_map(params) do
    GenServer.cast(server, {:start_resolve_address, token, params, self()})
  end

  @doc """
  Cancels an in-flight asynchronous request started with `start_*/3`, freeing
  any underlying Avahi resolver, `EntryGroup`, or in-flight D-Bus call.

  Idempotent: unknown or already-completed tokens return `:ok`.
  """
  @spec cancel_pending(GenServer.server(), term(), timeout()) :: :ok
  def cancel_pending(server, token, call_timeout \\ @default_call_timeout) do
    GenServer.call(server, {:cancel_pending, token}, call_timeout)
  end

  @doc "Asynchronously cancels an in-flight request identified by `token` without blocking the caller."
  @spec cancel_pending_async(GenServer.server(), term()) :: :ok
  def cancel_pending_async(server, token) do
    GenServer.cast(server, {:cancel_pending, token})
  end

  @doc """
  Cancels an active handle, removing its signal match rule and calling `Free()`.

  Returns `:ok` on the first cancellation and `{:error, :not_found}` if the
  handle does not exist or was already cancelled.
  """
  @spec cancel(GenServer.server(), handle_id(), timeout()) :: :ok | {:error, :not_found}
  def cancel(server, handle_id, call_timeout \\ @default_call_timeout) do
    GenServer.call(server, {:cancel, handle_id}, call_timeout)
  end

  @doc "Asynchronously cancels an active handle without blocking the caller."
  @spec cancel_async(GenServer.server(), handle_id()) :: :ok
  def cancel_async(server, handle_id) do
    GenServer.cast(server, {:cancel, handle_id})
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    case parse_init_opts(opts) do
      {:ok, cfg} ->
        connect_and_subscribe(cfg)

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp parse_init_opts(opts) do
    with :ok <- validate_keyword_list(opts, :opts),
         dbus = get_opt(opts, :dbus, nil),
         dbus_opts = get_opt(opts, :dbus_opts, []),
         sink = get_opt(opts, :sink, nil),
         call_timeout = get_opt(opts, :call_timeout, @default_call_timeout),
         max_retries = get_opt(opts, :max_retries, @default_max_retries),
         watch_daemon = get_opt(opts, :watch_daemon, true),
         :ok <- validate_dbus_module(dbus),
         :ok <- validate_keyword_list(dbus_opts, :dbus_opts),
         :ok <- validate_sink(sink),
         :ok <- validate_timeout(call_timeout, :call_timeout),
         :ok <- validate_non_neg_integer(max_retries, :max_retries),
         :ok <- validate_boolean(watch_daemon, :watch_daemon) do
      {:ok,
       %{
         dbus: dbus,
         dbus_opts: dbus_opts,
         sink: sink,
         call_timeout: call_timeout,
         max_retries: max_retries,
         watch_daemon: watch_daemon
       }}
    end
  end

  defp connect_and_subscribe(cfg) do
    case cfg.dbus.connect(cfg.dbus_opts) do
      {:ok, conn} ->
        base = %__MODULE__{
          dbus: cfg.dbus,
          conn: conn,
          sink: cfg.sink,
          connected?: true,
          call_timeout: cfg.call_timeout,
          max_retries: cfg.max_retries
        }

        if cfg.watch_daemon do
          subscribe_daemon_watches(base)
        else
          {:ok, base}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp subscribe_daemon_watches(state) do
    server_rule = %{
      sender: Messages.destination(),
      path: Messages.server_path(),
      interface: Messages.server2_interface(),
      member: "StateChanged"
    }

    owner_rule = %{
      sender: @dbus_service,
      path: @dbus_path,
      interface: @dbus_interface,
      member: "NameOwnerChanged",
      args: %{0 => Messages.destination()}
    }

    case state.dbus.add_match(state.conn, server_rule) do
      {:ok, server_ref} ->
        case state.dbus.add_match(state.conn, owner_rule) do
          {:ok, owner_ref} ->
            {:ok, %{state | server_state_match: server_ref, name_owner_match: owner_ref}}

          {:error, reason} ->
            _ = state.dbus.remove_match(state.conn, server_ref)
            :ok = state.dbus.close(state.conn)
            {:stop, reason}
        end

      {:error, reason} ->
        :ok = state.dbus.close(state.conn)
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call({:cancel, handle_id}, _from, state) do
    case Map.fetch(state.handles, handle_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, entry} ->
        next_state = cancel_handle_entry(state, entry, true)
        {:reply, :ok, next_state}
    end
  end

  def handle_call({:cancel_pending, token}, _from, state) do
    {:reply, :ok, do_cancel_pending(state, token)}
  end

  def handle_call(_request, _from, %__MODULE__{connected?: false} = state) do
    {:reply, {:error, :disconnected}, state}
  end

  def handle_call({:register, registration, opts}, {caller_pid, _tag} = from, state) do
    handle_register(state, registration, opts, from, caller_pid, nil)
  end

  def handle_call({:update_service_txt, handle_id, txt}, _from, state) do
    handle_entry_group_update(state, handle_id, {:update_txt, txt}, :infinity, false)
  end

  def handle_call({:update_service_txt, handle_id, txt, deadline}, _from, state) do
    handle_entry_group_update(state, handle_id, {:update_txt, txt}, deadline, false)
  end

  def handle_call({:update_service_txt_versioned, handle_id, txt, deadline}, _from, state) do
    handle_entry_group_update(state, handle_id, {:update_txt, txt}, deadline, true)
  end

  def handle_call({:update_record, handle_id, rdata, ttl}, from, state) do
    handle_record_update(state, handle_id, rdata, ttl, :infinity, from, nil)
  end

  def handle_call({:update_record, handle_id, rdata, ttl, deadline}, from, state) do
    handle_record_update(state, handle_id, rdata, ttl, deadline, from, nil)
  end

  def handle_call({:browse_services, params}, {caller_pid, _tag}, state) do
    with {:ok, deadline} <- extract_params_deadline(params, state.call_timeout),
         {:ok, prepare} <- build_browse_services_prepare(params) do
      reply_prepared(
        state,
        :service_browser,
        prepare,
        Messages.service_browser_interface(),
        effective_sink(state, caller_pid),
        deadline
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:browse_service_types, params}, {caller_pid, _tag}, state) do
    with {:ok, deadline} <- extract_params_deadline(params, state.call_timeout),
         {:ok, prepare} <- build_browse_service_types_prepare(params) do
      reply_prepared(
        state,
        :service_type_browser,
        prepare,
        Messages.service_type_browser_interface(),
        effective_sink(state, caller_pid),
        deadline
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:browse_domains, params}, {caller_pid, _tag}, state) do
    with {:ok, deadline} <- extract_params_deadline(params, state.call_timeout),
         {:ok, prepare} <- build_browse_domains_prepare(params) do
      reply_prepared(
        state,
        :domain_browser,
        prepare,
        Messages.domain_browser_interface(),
        effective_sink(state, caller_pid),
        deadline
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:watch_record, params}, {caller_pid, _tag}, state) do
    with {:ok, deadline} <- extract_params_deadline(params, state.call_timeout),
         {:ok, prepare} <- build_watch_record_prepare(params) do
      reply_prepared(
        state,
        :record_browser,
        prepare,
        Messages.record_browser_interface(),
        effective_sink(state, caller_pid),
        deadline
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:watch_host, params}, {caller_pid, _tag}, state) do
    with {:ok, deadline} <- extract_params_deadline(params, state.call_timeout),
         {:ok, prepare} <- build_watch_host_prepare(params) do
      reply_prepared(
        state,
        :host_name_resolver,
        prepare,
        Messages.host_name_resolver_interface(),
        effective_sink(state, caller_pid),
        deadline
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:resolve_service_meta, params}, from, state) do
    handle_resolve_service_meta(state, params, from, nil)
  end

  def handle_call({:resolve_address, params}, from, state) do
    call_key = {:sync_call, state.next_id}
    handle_resolve_address(%{state | next_id: state.next_id + 1}, params, from, call_key, nil)
  end

  def handle_call(request, _from, state) do
    {:reply, {:error, {:invalid_request, request}}, state}
  end

  @impl GenServer
  def handle_cast({:cancel, handle_id}, state) do
    case Map.fetch(state.handles, handle_id) do
      :error -> {:noreply, state}
      {:ok, entry} -> {:noreply, cancel_handle_entry(state, entry, true)}
    end
  end

  def handle_cast({:cancel_pending, token}, state) do
    {:noreply, do_cancel_pending(state, token)}
  end

  def handle_cast({:rollback_update, _handle_id, _token}, %__MODULE__{connected?: false} = state) do
    {:noreply, state}
  end

  def handle_cast({:rollback_update, handle_id, token}, state) do
    {:noreply, do_rollback_completed_update(state, handle_id, token)}
  end

  def handle_cast(
        {:start_register, token, _registration, _opts, caller_pid},
        %__MODULE__{connected?: false} = state
      ) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    reply_pending_terminal(waiter, token, {:error, :disconnected})
    {:noreply, state}
  end

  def handle_cast(
        {:start_update_record, token, _handle_id, _rdata, _ttl, _deadline, caller_pid},
        %__MODULE__{connected?: false} = state
      ) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    reply_pending_terminal(waiter, token, {:error, :disconnected})
    {:noreply, state}
  end

  def handle_cast(
        {:start_watcher, token, _kind, _params, caller_pid},
        %__MODULE__{connected?: false} = state
      ) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    reply_pending_terminal(waiter, token, {:error, :disconnected})
    {:noreply, state}
  end

  def handle_cast(
        {:start_resolve_service_meta, token, _params, caller_pid},
        %__MODULE__{connected?: false} = state
      ) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    reply_pending_terminal(waiter, token, {:error, :disconnected})
    {:noreply, state}
  end

  def handle_cast(
        {:start_resolve_address, token, _params, caller_pid},
        %__MODULE__{connected?: false} = state
      ) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    reply_pending_terminal(waiter, token, {:error, :disconnected})
    {:noreply, state}
  end

  def handle_cast({:start_register, token, registration, opts, caller_pid}, state) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    handle_register(state, registration, opts, waiter, caller_pid, token)
  end

  def handle_cast(
        {:start_update_record, token, handle_id, rdata, ttl, deadline, caller_pid},
        state
      ) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    handle_record_update(state, handle_id, rdata, ttl, deadline, waiter, token)
  end

  def handle_cast({:start_watcher, token, kind, params, caller_pid}, state) do
    sink = effective_sink(state, caller_pid)
    waiter = {:async, sink, token}
    {:noreply, start_async_watcher(state, kind, params, sink, waiter, token)}
  end

  def handle_cast({:start_resolve_service_meta, token, params, caller_pid}, state) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    handle_resolve_service_meta(state, params, waiter, token)
  end

  def handle_cast({:start_resolve_address, token, params, caller_pid}, state) do
    waiter = {:async, effective_sink(state, caller_pid), token}
    handle_resolve_address(state, params, waiter, token, token)
  end

  def handle_cast(_msg, state) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:handle_timeout, handle_id, timer_tag}, state) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{timer_ref: {^timer_tag, _ref}, record_update: upd} = entry} when upd != nil ->
        {:noreply, timeout_record_update(state, entry, upd)}

      {:ok, %{timer_ref: {^timer_tag, _ref}, waiter: waiter} = entry} when waiter != nil ->
        next_state = timeout_handle_entry(state, entry)
        {:noreply, next_state}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:deferred_update_timeout, handle_id, timer_tag}, state) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{deferred_update: %{timer_ref: {^timer_tag, _ref}} = def_upd} = entry} ->
        reply_pending_terminal(def_upd.waiter, def_upd.token, {:error, :timeout})
        cleared = delete_token_key(state, def_upd.token)
        {:noreply, put_entry(cleared, %{entry | deferred_update: nil})}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:pending_call_timeout, token}, state) do
    case :maps.take(token, state.pending_calls) do
      :error ->
        {:noreply, state}

      {entry, next_calls} ->
        next_order = remove_id(state.pending_call_order, token)
        next_mons = stop_pending_call_transport(state, entry)
        reply_pending_terminal(entry.waiter, waiter_token(entry.waiter), {:error, :timeout})

        {:noreply,
         %{
           state
           | pending_calls: next_calls,
             pending_call_order: next_order,
             sync_call_monitors: next_mons
         }}
    end
  end

  def handle_info({:avahi_sync_call_reply, token, raw_reply}, state) do
    {:noreply, handle_call_reply(state, token, raw_reply)}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, reason} = msg, state) do
    case :maps.take(mon_ref, state.sync_call_monitors) do
      :error ->
        handle_dbus_info(msg, state)

      {token, next_mons} ->
        next_state = %{state | sync_call_monitors: next_mons}
        {:noreply, handle_sync_worker_down(next_state, token, reason)}
    end
  end

  def handle_info(msg, state) do
    handle_dbus_info(msg, state)
  end

  defp handle_dbus_info(_msg, %__MODULE__{connected?: false} = state) do
    {:noreply, state}
  end

  defp handle_dbus_info(msg, state) do
    case state.dbus.handle_msg(state.conn, msg) do
      {:signal, match_ref, signal} ->
        {:noreply, dispatch_signal(state, match_ref, signal)}

      {:call_reply, token, raw_reply} ->
        {:noreply, handle_call_reply(state, token, raw_reply)}

      {:disconnected, reason} ->
        {:noreply, disconnect_state(state, reason, false)}

      :ignore ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, %__MODULE__{connected?: false}), do: :ok

  def terminate(_reason, %__MODULE__{conn: nil}), do: :ok

  def terminate(_reason, state) do
    cancel_all_pending_calls(state, state.pending_call_order, false)
    state = free_all_handles_on_bus(state, state.handle_order)
    remove_daemon_watches(state)
    :ok = state.dbus.close(state.conn)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Prepared object lifecycle (*Prepare -> add_match -> Start)
  # ---------------------------------------------------------------------------

  defp reply_prepared(state, kind, prepare_call, interface, sink, deadline) do
    entry_opts = %{
      sink: sink,
      waiter: nil,
      machine: nil,
      token: nil,
      setup_token: nil,
      setup_deadline: deadline,
      wait_deadline: :infinity,
      start_timer?: false
    }

    case start_prepared_handle(state, kind, prepare_call, interface, entry_opts) do
      {:ok, handle_id, next_state} ->
        {:reply, {:ok, handle_id}, next_state}

      {:aborted, :timeout, next_state} ->
        {:reply, {:error, :timeout}, next_state}

      {:aborted, :cancelled, next_state} ->
        {:reply, {:error, :cancelled}, next_state}

      {:error, reason, next_state} ->
        {:reply, {:error, reason}, next_state}
    end
  end

  defp start_async_watcher(state, kind, params, sink, waiter, token) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        state

      :none ->
        do_start_async_watcher(state, kind, params, sink, waiter, token)
    end
  end

  defp do_start_async_watcher(state, kind, params, sink, waiter, token) do
    with {:ok, deadline} <- extract_params_deadline(params, state.call_timeout),
         {:ok, prepare_call, interface} <- build_watcher_prepare(kind, params) do
      entry_opts = %{
        sink: sink,
        waiter: nil,
        machine: nil,
        token: nil,
        setup_token: token,
        setup_deadline: deadline,
        wait_deadline: :infinity,
        start_timer?: false
      }

      case start_prepared_handle(state, kind, prepare_call, interface, entry_opts) do
        {:ok, handle_id, next_state} ->
          reply_waiter(waiter, {:ok, handle_id})
          next_state

        {:aborted, :cancelled, next_state} ->
          next_state

        {:aborted, :timeout, next_state} ->
          reply_pending_terminal(waiter, token, {:error, :timeout})
          next_state

        {:error, reason, next_state} ->
          reply_pending_terminal(waiter, token, {:error, reason})
          next_state
      end
    else
      {:error, reason} ->
        reply_pending_terminal(waiter, token, {:error, reason})
        state
    end
  end

  defp build_watcher_prepare(:service_browser, params) do
    with {:ok, prepare} <- build_browse_services_prepare(params) do
      {:ok, prepare, Messages.service_browser_interface()}
    end
  end

  defp build_watcher_prepare(:service_type_browser, params) do
    with {:ok, prepare} <- build_browse_service_types_prepare(params) do
      {:ok, prepare, Messages.service_type_browser_interface()}
    end
  end

  defp build_watcher_prepare(:domain_browser, params) do
    with {:ok, prepare} <- build_browse_domains_prepare(params) do
      {:ok, prepare, Messages.domain_browser_interface()}
    end
  end

  defp build_watcher_prepare(:record_browser, params) do
    with {:ok, prepare} <- build_watch_record_prepare(params) do
      {:ok, prepare, Messages.record_browser_interface()}
    end
  end

  defp build_watcher_prepare(:host_name_resolver, params) do
    with {:ok, prepare} <- build_watch_host_prepare(params) do
      {:ok, prepare, Messages.host_name_resolver_interface()}
    end
  end

  defp build_watcher_prepare(other, _params) do
    {:error, {:invalid_option, {:watcher, other}}}
  end

  defp handle_resolve_service_meta(state, params, waiter, token) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :none ->
        case build_resolve_service_meta_prepare(params, state.call_timeout) do
          {:ok, prepare, deadline} ->
            start_service_resolver(state, prepare, deadline, waiter, token)

          {:error, reason} ->
            reply_pending_terminal(waiter, token, {:error, reason})
            {:noreply, state}
        end
    end
  end

  defp start_service_resolver(state, prepare, deadline, waiter, token) do
    case check_setup_aborted(token, deadline) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :timeout ->
        reply_pending_terminal(waiter, token, {:error, :timeout})
        {:noreply, state}

      :ok ->
        ensure_and_start_service_resolver(state, prepare, deadline, waiter, token)
    end
  end

  defp ensure_and_start_service_resolver(state, prepare, deadline, waiter, token) do
    case ensure_service_resolver_match(state) do
      {:ok, matched_state} ->
        start_matched_service_resolver(matched_state, prepare, deadline, waiter, token)

      {:error, reason, next_state} ->
        finish_async_setup_error(next_state, token, waiter, reason)
    end
  end

  defp start_matched_service_resolver(matched_state, prepare, deadline, waiter, token) do
    entry_opts = %{
      sink: nil,
      waiter: waiter,
      machine: nil,
      token: token,
      setup_token: token,
      setup_deadline: deadline,
      wait_deadline: deadline,
      start_timer?: true
    }

    case start_prepared_handle(
           matched_state,
           :service_resolver,
           prepare,
           Messages.service_resolver_interface(),
           entry_opts
         ) do
      {:ok, _handle_id, next_state} ->
        {:noreply, next_state}

      {:aborted, :cancelled, next_state} ->
        {:noreply, next_state}

      {:aborted, :timeout, next_state} ->
        reply_pending_terminal(waiter, token, {:error, :timeout})
        {:noreply, next_state}

      {:error, reason, next_state} ->
        reply_pending_terminal(waiter, token, {:error, reason})
        {:noreply, next_state}
    end
  end

  # In Avahi 0.8 (Ubuntu 22.04 / Debian 12), `ServiceResolverPrepare` eagerly
  # starts internal record browsers and can emit a directed `Found` signal
  # before the client attaches a per-object path match rule or calls `Start()`.
  # Installing a connection-scoped interface match rule once before calling
  # `ServiceResolverPrepare` ensures those early directed signals are queued
  # and dispatched by `signal.path` once the handle is registered.
  defp ensure_service_resolver_match(%__MODULE__{service_resolver_match: ref} = state)
       when ref != nil do
    {:ok, state}
  end

  defp ensure_service_resolver_match(state) do
    rule = %{
      sender: Messages.destination(),
      interface: Messages.service_resolver_interface()
    }

    case state.dbus.add_match(state.conn, rule) do
      {:ok, match_ref} ->
        {:ok, %{state | service_resolver_match: match_ref}}

      {:error, :disconnected} ->
        {:error, :disconnected, disconnect_state(state, :disconnected, false)}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp handle_resolve_address(state, params, waiter, call_key, cancel_token) do
    case consume_pending_cancel(cancel_token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :none ->
        case build_resolve_address_call(params, state.call_timeout) do
          {:ok, call, deadline} ->
            maybe_execute_resolve_address(state, call_key, cancel_token, call, deadline, waiter)

          {:error, reason} ->
            reply_pending_terminal(waiter, cancel_token, {:error, reason})
            {:noreply, state}
        end
    end
  end

  defp maybe_execute_resolve_address(state, call_key, cancel_token, call, deadline, waiter) do
    case check_setup_aborted(cancel_token, deadline) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :timeout ->
        reply_pending_terminal(waiter, cancel_token, {:error, :timeout})
        {:noreply, state}

      :ok ->
        execute_resolve_address(state, call_key, cancel_token, call, deadline, waiter)
    end
  end

  defp execute_resolve_address(state, call_key, cancel_token, call, deadline, waiter) do
    if function_exported?(state.dbus, :start_call, 4) do
      execute_async_resolve_address(state, call_key, cancel_token, call, deadline, waiter)
    else
      execute_sync_resolve_address(state, call_key, call, deadline, waiter)
    end
  end

  defp execute_async_resolve_address(state, call_key, cancel_token, call, deadline, waiter) do
    timeout = remaining_ms(deadline)

    case state.dbus.start_call(state.conn, call, timeout, call_key) do
      {:ok, call_ref} ->
        finish_async_resolve_address(state, call_key, cancel_token, call_ref, deadline, waiter)

      {:error, :disconnected} ->
        disconnected = disconnect_state(state, :disconnected, false)
        finish_async_setup_error(disconnected, cancel_token, waiter, :disconnected)

      {:error, reason} ->
        finish_async_setup_error(state, cancel_token, waiter, reason)
    end
  end

  defp finish_async_resolve_address(state, call_key, cancel_token, call_ref, deadline, waiter) do
    case check_setup_aborted(cancel_token, deadline) do
      {:cancelled, froms} ->
        cancel_call_safe(state, call_ref)
        ack_cancel_froms(froms)
        drain_and_ack_cancels(cancel_token)
        {:noreply, state}

      :timeout ->
        cancel_call_safe(state, call_ref)
        reply_pending_terminal(waiter, cancel_token, {:error, :timeout})
        {:noreply, state}

      :ok ->
        timer_ref = maybe_start_call_timer(call_key, remaining_ms(deadline))

        entry = %{
          id: call_key,
          call_ref: call_ref,
          worker_pid: nil,
          worker_mon: nil,
          waiter: waiter,
          timer_ref: timer_ref,
          deadline: deadline
        }

        next_state = %{
          state
          | pending_calls: Map.put(state.pending_calls, call_key, entry),
            pending_call_order: [call_key | state.pending_call_order]
        }

        {:noreply, next_state}
    end
  end

  defp execute_sync_resolve_address(state, token, call, deadline, waiter) do
    timeout = remaining_ms(deadline)
    server_pid = self()
    dbus = state.dbus
    conn = state.conn

    {worker_pid, worker_mon} =
      :erlang.spawn_monitor(fn ->
        result = dbus.call(conn, call, timeout)
        Kernel.send(server_pid, {:avahi_sync_call_reply, token, result})
      end)

    timer_ref = maybe_start_call_timer(token, timeout)

    entry = %{
      id: token,
      call_ref: nil,
      worker_pid: worker_pid,
      worker_mon: worker_mon,
      waiter: waiter,
      timer_ref: timer_ref,
      deadline: deadline
    }

    next_state = %{
      state
      | pending_calls: Map.put(state.pending_calls, token, entry),
        pending_call_order: [token | state.pending_call_order],
        sync_call_monitors: Map.put(state.sync_call_monitors, worker_mon, token)
    }

    {:noreply, next_state}
  end

  defp handle_call_reply(state, token, raw_reply) do
    case :maps.take(token, state.pending_calls) do
      :error ->
        state

      {entry, next_calls} ->
        cancel_timer_safe(entry.timer_ref)
        next_mons = demonitor_sync_worker(state.sync_call_monitors, entry.worker_mon)
        next_order = remove_id(state.pending_call_order, token)

        cleaned = %{
          state
          | pending_calls: next_calls,
            pending_call_order: next_order,
            sync_call_monitors: next_mons
        }

        case raw_reply do
          {:ok, body} ->
            result = decode_resolve_address_within_deadline(body, entry.deadline)
            reply_pending_terminal(entry.waiter, waiter_token(entry.waiter), result)
            cleaned

          {:error, :disconnected} ->
            disconnected = disconnect_state(cleaned, :disconnected, false)

            reply_pending_terminal(
              entry.waiter,
              waiter_token(entry.waiter),
              {:error, :disconnected}
            )

            disconnected

          {:error, reason} ->
            reply_pending_terminal(entry.waiter, waiter_token(entry.waiter), {:error, reason})
            cleaned
        end
    end
  end

  defp decode_resolve_address_within_deadline(body, deadline) do
    if deadline_expired?(deadline) do
      {:error, :timeout}
    else
      Messages.decode_resolve_address_reply(body)
    end
  end

  defp handle_sync_worker_down(state, token, reason) do
    case :maps.take(token, state.pending_calls) do
      :error ->
        state

      {entry, next_calls} ->
        cancel_timer_safe(entry.timer_ref)
        next_order = remove_id(state.pending_call_order, token)

        reply_pending_terminal(
          entry.waiter,
          waiter_token(entry.waiter),
          {:error, {:dbus_error, reason}}
        )

        %{state | pending_calls: next_calls, pending_call_order: next_order}
    end
  end

  defp start_prepared_handle(state, kind, prepare_call, interface, entry_opts) do
    case check_setup_aborted(entry_opts.setup_token, entry_opts.setup_deadline) do
      :ok ->
        # Never shorten object-creation transport calls below state.call_timeout;
        # Rebus discards late replies after a transport timeout, which would
        # leave an Avahi object without a known path to Free().
        case state.dbus.call(state.conn, prepare_call, state.call_timeout) do
          {:ok, reply_body} ->
            decode_and_attach_prepared(state, kind, reply_body, interface, entry_opts)

          {:error, :timeout} ->
            disconnected =
              disconnect_state(state, {:creation_timeout, prepare_call.member}, false)

            finish_setup_failure(disconnected, entry_opts.setup_token, :timeout)

          {:error, :disconnected} ->
            disconnected = disconnect_state(state, :disconnected, false)
            finish_setup_failure(disconnected, entry_opts.setup_token, :disconnected)

          {:error, reason} ->
            finish_setup_failure(state, entry_opts.setup_token, reason)
        end

      abort_reason ->
        abort_setup(state, abort_reason)
    end
  end

  defp decode_and_attach_prepared(state, kind, reply_body, interface, entry_opts) do
    case Messages.decode_object_path_reply(reply_body) do
      {:ok, path} ->
        case check_setup_aborted(entry_opts.setup_token, entry_opts.setup_deadline) do
          :ok ->
            attach_and_start_prepared(state, kind, path, interface, entry_opts)

          abort_reason ->
            abort_prepared(state, interface, path, nil, entry_opts.setup_token, abort_reason)
        end

      {:error, reason} ->
        finish_setup_failure(state, entry_opts.setup_token, reason)
    end
  end

  defp attach_and_start_prepared(state, kind, path, interface, entry_opts) do
    rule = object_match_rule(path, interface)

    case state.dbus.add_match(state.conn, rule) do
      {:ok, match_ref} ->
        case check_setup_aborted(entry_opts.setup_token, entry_opts.setup_deadline) do
          :ok ->
            start_prepared_object(state, kind, path, interface, match_ref, entry_opts)

          abort_reason ->
            abort_prepared(
              state,
              interface,
              path,
              match_ref,
              entry_opts.setup_token,
              abort_reason
            )
        end

      {:error, :disconnected} ->
        disconnected = disconnect_state(state, :disconnected, false)
        finish_setup_failure(disconnected, entry_opts.setup_token, :disconnected)

      {:error, reason} ->
        fail_prepared(state, interface, path, nil, entry_opts.setup_token, reason)
    end
  end

  defp start_prepared_object(state, kind, path, interface, match_ref, entry_opts) do
    call_timeout = bounded_call_timeout(state.call_timeout, entry_opts.setup_deadline)

    case state.dbus.call(state.conn, Messages.start(interface, path), call_timeout) do
      {:ok, _reply} ->
        finalize_prepared_object(state, kind, path, interface, match_ref, entry_opts)

      {:error, :disconnected} ->
        disconnected = disconnect_state(state, :disconnected, false)
        finish_setup_failure(disconnected, entry_opts.setup_token, :disconnected)

      {:error, reason} ->
        fail_prepared(state, interface, path, match_ref, entry_opts.setup_token, reason)
    end
  end

  defp finalize_prepared_object(state, kind, path, interface, match_ref, entry_opts) do
    case check_setup_aborted(entry_opts.setup_token, entry_opts.setup_deadline) do
      :ok ->
        {handle_id, next_state} =
          insert_handle(state, kind, path, interface, match_ref, entry_opts)

        {:ok, handle_id, next_state}

      abort_reason ->
        abort_prepared(state, interface, path, match_ref, entry_opts.setup_token, abort_reason)
    end
  end

  # ---------------------------------------------------------------------------
  # EntryGroup registration & updates
  # ---------------------------------------------------------------------------

  defp handle_register(state, registration, opts, waiter, caller_pid, token) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :none ->
        case parse_register_opts(state, registration, opts, waiter, caller_pid, token) do
          {:ok, reg_ctx} ->
            create_entry_group(state, reg_ctx)

          {:error, reason} ->
            reply_pending_terminal(waiter, token, {:error, reason})
            {:noreply, state}
        end
    end
  end

  defp parse_register_opts(state, registration, opts, waiter, caller_pid, token) do
    with :ok <- validate_keyword_list(opts, :opts),
         auto_rename = get_opt(opts, :auto_rename, false),
         max_retries = get_opt(opts, :max_retries, state.max_retries),
         :ok <- validate_boolean(auto_rename, :auto_rename),
         :ok <- validate_non_neg_integer(max_retries, :max_retries),
         {:ok, deadline} <- extract_opts_deadline(opts, state.call_timeout) do
      {:ok,
       %{
         registration: registration,
         auto_rename: auto_rename,
         max_retries: max_retries,
         deadline: deadline,
         waiter: waiter,
         token: token,
         sink: effective_sink(state, caller_pid)
       }}
    end
  end

  defp create_entry_group(state, reg_ctx) do
    case check_setup_aborted(reg_ctx.token, reg_ctx.deadline) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :timeout ->
        reply_pending_terminal(reg_ctx.waiter, reg_ctx.token, {:error, :timeout})
        {:noreply, state}

      :ok ->
        # Never shorten EntryGroupNew transport calls below state.call_timeout;
        # a genuine transport timeout closes the connection so Avahi reclaims
        # any object whose path reply was lost.
        case state.dbus.call(state.conn, Messages.entry_group_new(), state.call_timeout) do
          {:ok, reply_body} ->
            decode_and_attach_entry_group(state, reply_body, reg_ctx)

          {:error, :timeout} ->
            disconnected = disconnect_state(state, {:creation_timeout, "EntryGroupNew"}, false)
            finish_async_setup_error(disconnected, reg_ctx.token, reg_ctx.waiter, :timeout)

          {:error, :disconnected} ->
            disconnected = disconnect_state(state, :disconnected, false)
            finish_async_setup_error(disconnected, reg_ctx.token, reg_ctx.waiter, :disconnected)

          {:error, reason} ->
            finish_async_setup_error(state, reg_ctx.token, reg_ctx.waiter, reason)
        end
    end
  end

  defp decode_and_attach_entry_group(state, reply_body, reg_ctx) do
    case Messages.decode_object_path_reply(reply_body) do
      {:ok, path} ->
        case check_setup_aborted(reg_ctx.token, reg_ctx.deadline) do
          :ok ->
            attach_and_commit_entry_group(state, path, reg_ctx)

          abort_reason ->
            finish_aborted_entry_group(
              state,
              Messages.entry_group_interface(),
              path,
              nil,
              reg_ctx.token,
              abort_reason,
              reg_ctx.waiter
            )
        end

      {:error, reason} ->
        finish_async_setup_error(state, reg_ctx.token, reg_ctx.waiter, reason)
    end
  end

  defp attach_and_commit_entry_group(state, path, reg_ctx) do
    interface = Messages.entry_group_interface()
    rule = object_match_rule(path, interface)

    case state.dbus.add_match(state.conn, rule) do
      {:ok, match_ref} ->
        case check_setup_aborted(reg_ctx.token, reg_ctx.deadline) do
          :ok ->
            eg0 =
              EntryGroup.new(path,
                auto_rename: reg_ctx.auto_rename,
                max_retries: reg_ctx.max_retries
              )

            {eg1, actions} = EntryGroup.step(eg0, {:register, reg_ctx.registration})
            commit_entry_group_step(state, path, interface, match_ref, eg1, actions, reg_ctx)

          abort_reason ->
            finish_aborted_entry_group(
              state,
              interface,
              path,
              match_ref,
              reg_ctx.token,
              abort_reason,
              reg_ctx.waiter
            )
        end

      {:error, :disconnected} ->
        disconnected = disconnect_state(state, :disconnected, false)
        finish_async_setup_error(disconnected, reg_ctx.token, reg_ctx.waiter, :disconnected)

      {:error, reason} ->
        next_state = rollback_prepared(state, interface, path, nil)
        finish_async_setup_error(next_state, reg_ctx.token, reg_ctx.waiter, reason)
    end
  end

  defp commit_entry_group_step(
         state,
         path,
         interface,
         match_ref,
         _eg1,
         [{:reply, {:error, reason}}],
         reg_ctx
       ) do
    next_state = rollback_prepared(state, interface, path, match_ref)
    finish_async_setup_error(next_state, reg_ctx.token, reg_ctx.waiter, reason)
  end

  defp commit_entry_group_step(state, path, interface, match_ref, eg1, actions, reg_ctx) do
    entry_opts = %{
      sink: reg_ctx.sink,
      waiter: reg_ctx.waiter,
      machine: eg1,
      token: reg_ctx.token,
      setup_token: reg_ctx.token,
      setup_deadline: reg_ctx.deadline,
      wait_deadline: reg_ctx.deadline,
      start_timer?: false
    }

    {handle_id, inserted_state} =
      insert_handle(state, :entry_group, path, interface, match_ref, entry_opts)

    after_actions = run_entry_group_actions(inserted_state, handle_id, actions)
    next_state = arm_entry_group_timer(after_actions, handle_id)
    {:noreply, next_state}
  end

  defp arm_entry_group_timer(state, handle_id) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{waiter: waiter} = entry} when waiter != nil ->
        case check_setup_aborted(entry.token, entry.deadline) do
          {:cancelled, froms} ->
            next_state = cancel_handle_entry(state, entry, false)
            ack_cancel_froms(froms)
            drain_and_ack_cancels(entry.token)
            next_state

          :timeout ->
            timeout_handle_entry(state, entry)

          :ok ->
            timer_ref = maybe_start_timer(handle_id, remaining_ms(entry.deadline))
            put_entry(state, %{entry | timer_ref: timer_ref})
        end

      _other ->
        state
    end
  end

  defp handle_entry_group_update(state, handle_id, event, deadline, return_version?) do
    case validate_deadline(deadline, :deadline) do
      :ok ->
        if deadline_expired?(deadline) do
          {:reply, {:error, :timeout}, state}
        else
          do_handle_entry_group_update(state, handle_id, event, deadline, return_version?)
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp do_handle_entry_group_update(state, handle_id, event, deadline, return_version?) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{kind: :entry_group, machine: machine} = entry} ->
        case EntryGroup.step(machine, event) do
          {next_machine, [{:dbus_call, call}]} ->
            execute_in_place_update(
              state,
              entry,
              event,
              next_machine,
              call,
              deadline,
              return_version?
            )

          {_unchanged, [{:reply, {:error, reason}}]} ->
            {:reply, {:error, reason}, state}

          {_unchanged, _other} ->
            {:reply, {:error, :invalid_update}, state}
        end

      {:ok, _other_kind} ->
        {:reply, {:error, :not_an_entry_group}, state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp execute_in_place_update(state, entry, event, next_machine, call, deadline, return_version?) do
    call_timeout = bounded_call_timeout(state.call_timeout, deadline)

    case state.dbus.call(state.conn, call, call_timeout) do
      {:ok, _reply} ->
        commit_in_place_update(state, entry, event, next_machine, deadline, return_version?)

      {:error, :disconnected} ->
        {:reply, {:error, :disconnected}, disconnect_state(state, :disconnected, false)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp commit_in_place_update(state, entry, event, next_machine, deadline, return_version?) do
    if deadline_expired?(deadline) do
      {:reply, {:error, :timeout}, state}
    else
      next_ver = next_txt_version(entry.txt_version, event)
      updated = %{entry | machine: next_machine, txt_version: next_ver}
      reply = update_reply(return_version?, next_ver)
      {:reply, reply, put_entry(state, updated)}
    end
  end

  defp update_reply(true, ver), do: {:ok, ver}
  defp update_reply(false, _ver), do: :ok

  defp next_txt_version(ver, {:update_txt, _txt}), do: ver + 1

  defp handle_record_update(state, handle_id, rdata, ttl, deadline, waiter, token) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :none ->
        start_validated_record_update(state, handle_id, rdata, ttl, deadline, waiter, token)
    end
  end

  defp start_validated_record_update(state, handle_id, rdata, ttl, deadline, waiter, token) do
    with :ok <- validate_deadline(deadline, :deadline),
         :ok <- check_not_expired(deadline) do
      case fetch_updatable_record(state, handle_id, rdata, ttl, token) do
        {:ok, entry, old_spec, new_spec} ->
          execute_record_update(state, entry, old_spec, new_spec, deadline, waiter, token)

        {:defer, entry} ->
          defer_record_update(state, entry, rdata, ttl, deadline, waiter, token)

        {:error, reason} ->
          reply_pending_terminal(waiter, token, {:error, reason})
          {:noreply, state}
      end
    else
      {:error, reason} ->
        reply_pending_terminal(waiter, token, {:error, reason})
        {:noreply, state}
    end
  end

  defp check_not_expired(deadline) do
    if deadline_expired?(deadline), do: {:error, :timeout}, else: :ok
  end

  defp fetch_updatable_record(state, handle_id, rdata, ttl, token) do
    case Map.fetch(state.handles, handle_id) do
      {:ok,
       %{
         kind: :entry_group,
         record_update: %{phase: :rolling_back},
         waiter: nil,
         deferred_update: nil
       } = entry}
      when token != nil ->
        if valid_record_update_args?(rdata, ttl) do
          {:defer, entry}
        else
          {:error, :invalid_update}
        end

      {:ok, %{kind: :entry_group, record_update: upd}} when upd != nil ->
        {:error, :not_established}

      {:ok, %{kind: :entry_group, machine: machine} = entry} ->
        validate_record_update_machine(entry, machine, rdata, ttl)

      {:ok, _other_kind} ->
        {:error, :not_an_entry_group}

      :error ->
        {:error, :not_found}
    end
  end

  defp valid_record_update_args?(rdata, ttl) do
    is_binary(rdata) and is_integer(ttl) and ttl >= 1 and ttl <= @max_u32
  end

  defp defer_record_update(state, entry, rdata, ttl, deadline, waiter, token) do
    timer_ref = maybe_start_deferred_timer(entry.id, remaining_ms(deadline))

    def_upd = %{
      rdata: rdata,
      ttl: ttl,
      deadline: deadline,
      waiter: waiter,
      token: token,
      timer_ref: timer_ref
    }

    updated_entry = %{entry | deferred_update: def_upd}
    next_state = state |> put_entry(updated_entry) |> put_entry_token(token, entry.id)
    {:noreply, next_state}
  end

  defp validate_record_update_machine(_entry, %EntryGroup{phase: :freed}, _rdata, _ttl) do
    {:error, :freed}
  end

  defp validate_record_update_machine(
         entry,
         %EntryGroup{phase: :established, registration: {:record, old_spec}},
         rdata,
         ttl
       ) do
    if is_binary(rdata) and is_integer(ttl) and ttl >= 1 and ttl <= @max_u32 do
      {:ok, entry, old_spec, %{old_spec | rdata: rdata, ttl: ttl}}
    else
      {:error, :invalid_update}
    end
  end

  defp validate_record_update_machine(_entry, %EntryGroup{phase: :established}, _rdata, _ttl) do
    {:error, :not_a_record}
  end

  defp validate_record_update_machine(_entry, _machine, _rdata, _ttl) do
    {:error, :not_established}
  end

  defp execute_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    case check_setup_aborted(token, deadline) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:noreply, state}

      :timeout ->
        reply_pending_terminal(waiter, token, {:error, :timeout})
        {:noreply, state}

      :ok ->
        reset_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token)
    end
  end

  defp reset_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    cleared_entry = %{entry | last_update: nil}
    cleared_state = put_entry(state, cleared_entry)
    call_timeout = bounded_call_timeout(cleared_state.call_timeout, deadline)

    case cleared_state.dbus.call(
           cleared_state.conn,
           Messages.entry_group_reset(cleared_entry.path),
           call_timeout
         ) do
      {:ok, _reply} ->
        add_for_record_update(
          cleared_state,
          cleared_entry,
          old_spec,
          new_spec,
          deadline,
          waiter,
          token
        )

      {:error, :disconnected} ->
        disconnect_and_reply(cleared_state, waiter, token)

      {:error, :timeout} ->
        # Reset() timed out ambiguously: Avahi may still execute Reset() and
        # leave the EntryGroup :uncommitted. Reply :timeout immediately and
        # recover old_spec on a fresh EntryGroup.
        reply_pending_terminal(waiter, token, {:error, :timeout})

        {:noreply,
         begin_record_update_rollback(
           cleared_state,
           cleared_entry,
           old_spec,
           new_spec,
           nil,
           nil,
           nil
         )}

      {:error, reason} ->
        reply_pending_terminal(waiter, token, {:error, normalize_update_error(reason)})
        {:noreply, cleared_state}
    end
  end

  defp add_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    case check_setup_aborted(token, deadline) do
      :ok ->
        do_add_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token)

      abort_reason ->
        abort_record_update_to_rollback(
          state,
          entry,
          old_spec,
          new_spec,
          waiter,
          token,
          abort_reason
        )
    end
  end

  defp do_add_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    call_timeout = bounded_call_timeout(state.call_timeout, deadline)
    add_call = Messages.add_record(entry.path, new_spec)

    case state.dbus.call(state.conn, add_call, call_timeout) do
      {:ok, _reply} ->
        commit_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token)

      {:error, :disconnected} ->
        disconnect_and_reply(state, waiter, token)

      {:error, :timeout} ->
        reply_pending_terminal(waiter, token, {:error, :timeout})
        {:noreply, begin_record_update_rollback(state, entry, old_spec, new_spec, nil, nil, nil)}

      {:error, reason} ->
        next_state =
          begin_record_update_rollback(
            state,
            entry,
            old_spec,
            new_spec,
            normalize_update_error(reason),
            waiter,
            token
          )

        {:noreply, next_state}
    end
  end

  defp commit_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    case check_setup_aborted(token, deadline) do
      :ok ->
        do_commit_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token)

      abort_reason ->
        abort_record_update_to_rollback(
          state,
          entry,
          old_spec,
          new_spec,
          waiter,
          token,
          abort_reason
        )
    end
  end

  defp do_commit_for_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    call_timeout = bounded_call_timeout(state.call_timeout, deadline)
    commit_call = Messages.entry_group_commit(entry.path)

    case state.dbus.call(state.conn, commit_call, call_timeout) do
      {:ok, _reply} ->
        arm_record_update(state, entry, old_spec, new_spec, deadline, waiter, token)

      {:error, :disconnected} ->
        disconnect_and_reply(state, waiter, token)

      {:error, :timeout} ->
        reply_pending_terminal(waiter, token, {:error, :timeout})
        {:noreply, begin_record_update_rollback(state, entry, old_spec, new_spec, nil, nil, nil)}

      {:error, reason} ->
        next_state =
          begin_record_update_rollback(
            state,
            entry,
            old_spec,
            new_spec,
            normalize_update_error(reason),
            waiter,
            token
          )

        {:noreply, next_state}
    end
  end

  defp arm_record_update(state, entry, old_spec, new_spec, deadline, waiter, token) do
    case check_setup_aborted(token, deadline) do
      :ok ->
        timer_ref = maybe_start_timer(entry.id, remaining_ms(deadline))

        upd = %{
          phase: :updating,
          old_spec: old_spec,
          new_spec: new_spec,
          failure_reason: nil
        }

        updated_entry = %{
          entry
          | waiter: waiter,
            token: token,
            timer_ref: timer_ref,
            deadline: deadline,
            record_update: upd
        }

        next_state = state |> put_entry(updated_entry) |> put_entry_token(token, entry.id)
        {:noreply, next_state}

      abort_reason ->
        abort_record_update_to_rollback(
          state,
          entry,
          old_spec,
          new_spec,
          waiter,
          token,
          abort_reason
        )
    end
  end

  defp abort_record_update_to_rollback(
         state,
         entry,
         old_spec,
         new_spec,
         _waiter,
         token,
         {:cancelled, froms}
       ) do
    ack_cancel_froms(froms)
    drain_and_ack_cancels(token)
    {:noreply, begin_record_update_rollback(state, entry, old_spec, new_spec, nil, nil, nil)}
  end

  defp abort_record_update_to_rollback(state, entry, old_spec, new_spec, waiter, token, :timeout) do
    reply_pending_terminal(waiter, token, {:error, :timeout})
    {:noreply, begin_record_update_rollback(state, entry, old_spec, new_spec, nil, nil, nil)}
  end

  defp apply_record_update_signal(state, entry, %{phase: :updating} = upd, :established, _error) do
    cancel_timer_safe(entry.timer_ref)

    case check_setup_aborted(entry.token, entry.deadline) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        drain_and_ack_cancels(entry.token)
        begin_record_update_rollback(state, entry, upd.old_spec, upd.new_spec, nil, nil, nil)

      :timeout ->
        reply_pending_terminal(entry.waiter, entry.token, {:error, :timeout})
        begin_record_update_rollback(state, entry, upd.old_spec, upd.new_spec, nil, nil, nil)

      :ok ->
        reply_waiter(entry.waiter, :ok)

        next_machine = %{
          entry.machine
          | phase: :established,
            registration: {:record, upd.new_spec}
        }

        last_update =
          if entry.token == nil, do: nil, else: {entry.token, upd.old_spec}

        cleared = clear_entry_token(state, entry)

        put_entry(cleared, %{
          entry
          | machine: next_machine,
            waiter: nil,
            timer_ref: nil,
            token: nil,
            deadline: :infinity,
            record_update: nil,
            last_update: last_update
        })
    end
  end

  defp apply_record_update_signal(state, entry, %{phase: :updating} = upd, :collision, _error) do
    cancel_timer_safe(entry.timer_ref)

    begin_record_update_rollback(
      state,
      entry,
      upd.old_spec,
      upd.new_spec,
      :collision,
      entry.waiter,
      entry.token
    )
  end

  defp apply_record_update_signal(state, entry, %{phase: :updating} = upd, :failure, error) do
    cancel_timer_safe(entry.timer_ref)

    begin_record_update_rollback(
      state,
      entry,
      upd.old_spec,
      upd.new_spec,
      {:avahi_failure, error},
      entry.waiter,
      entry.token
    )
  end

  defp apply_record_update_signal(
         state,
         entry,
         %{phase: :rolling_back} = upd,
         :established,
         _error
       ) do
    cancel_timer_safe(entry.timer_ref)

    if entry.waiter != nil do
      reply_pending_terminal(entry.waiter, entry.token, {:error, upd.failure_reason})
    end

    restored_machine = %{
      entry.machine
      | phase: :established,
        registration: {:record, upd.old_spec}
    }

    cleared = clear_entry_token(state, entry)

    restored_state =
      put_entry(cleared, %{
        entry
        | machine: restored_machine,
          waiter: nil,
          timer_ref: nil,
          token: nil,
          deadline: :infinity,
          record_update: nil,
          last_update: nil,
          deferred_update: nil
      })

    run_deferred_update(restored_state, entry.id, entry.deferred_update)
  end

  defp apply_record_update_signal(
         state,
         entry,
         %{phase: :rolling_back} = upd,
         eg_state,
         error
       )
       when eg_state in [:collision, :failure] do
    rollback_err =
      if eg_state == :collision, do: :collision, else: {:avahi_failure, error}

    fail_unrecoverable_rollback(state, entry, upd.failure_reason, rollback_err)
  end

  defp apply_record_update_signal(state, _entry, _upd, _eg_state, _error), do: state

  defp run_deferred_update(state, _handle_id, nil), do: state

  defp run_deferred_update(state, handle_id, def_upd) do
    cancel_timer_safe(def_upd.timer_ref)
    cleared = delete_token_key(state, def_upd.token)

    {:noreply, next_state} =
      handle_record_update(
        cleared,
        handle_id,
        def_upd.rdata,
        def_upd.ttl,
        def_upd.deadline,
        def_upd.waiter,
        def_upd.token
      )

    next_state
  end

  defp begin_record_update_rollback(
         state,
         entry,
         old_spec,
         new_spec,
         failure_reason,
         waiter,
         token
       ) do
    cancel_timer_safe(entry.timer_ref)
    cleared = clear_entry_token(state, entry)

    old_path = entry.path
    old_match = entry.match_ref

    detached_entry = %{
      entry
      | path: "",
        match_ref: nil,
        waiter: nil,
        timer_ref: nil,
        token: nil,
        deadline: :infinity,
        record_update: nil,
        last_update: nil
    }

    detached_state =
      cleared
      |> remove_old_entry_routing(old_path, old_match)
      |> put_entry(detached_entry)

    rb_ctx = %{
      old_spec: old_spec,
      new_spec: new_spec,
      failure_reason: failure_reason,
      waiter: waiter,
      token: token
    }

    # Free the previous EntryGroup and remove its match rule before allocating a
    # fresh EntryGroup so no late signals from the aborted update can ever match
    # or be misattributed to this rollback.
    case teardown_old_entry_group(detached_state, old_path, old_match) do
      {:ok, clean_state} ->
        recreate_rollback_entry_group(clean_state, detached_entry, rb_ctx)

      {:disconnected, reason, disc_state} ->
        reply_pending_terminal(waiter, token, {:error, failure_reason || :disconnected})
        disconnect_state(disc_state, reason, false)
    end
  end

  defp remove_old_entry_routing(state, old_path, old_match) do
    next_by_match =
      if old_match == nil, do: state.by_match_ref, else: Map.delete(state.by_match_ref, old_match)

    %{
      state
      | by_match_ref: next_by_match,
        by_path: Map.delete(state.by_path, old_path)
    }
  end

  defp teardown_old_entry_group(%__MODULE__{connected?: false} = state, _path, _match),
    do: {:disconnected, :disconnected, state}

  defp teardown_old_entry_group(state, old_path, old_match) do
    with :ok <- teardown_old_match(state, old_match),
         :ok <- teardown_old_free(state, old_path) do
      {:ok, state}
    else
      {:disconnected, reason} -> {:disconnected, reason, state}
    end
  end

  defp teardown_old_match(_state, nil), do: :ok

  defp teardown_old_match(state, match_ref) do
    case state.dbus.remove_match(state.conn, match_ref) do
      :ok -> :ok
      {:error, :disconnected} -> {:disconnected, :disconnected}
      {:error, reason} -> {:disconnected, {:cleanup_failed, {:remove_match, reason}}}
    end
  end

  defp teardown_old_free(state, old_path) do
    case state.dbus.call(state.conn, Messages.entry_group_free(old_path), state.call_timeout) do
      {:ok, _reply} ->
        :ok

      {:error, :disconnected} ->
        {:disconnected, :disconnected}

      {:error, reason} ->
        if benign_free_error?(reason) do
          :ok
        else
          {:disconnected, {:cleanup_failed, {:free, reason}}}
        end
    end
  end

  defp recreate_rollback_entry_group(state, detached_entry, rb_ctx) do
    case state.dbus.call(state.conn, Messages.entry_group_new(), state.call_timeout) do
      {:ok, reply_body} ->
        attach_rollback_entry_group(state, detached_entry, reply_body, rb_ctx)

      {:error, :timeout} ->
        reply_pending_terminal(
          rb_ctx.waiter,
          rb_ctx.token,
          {:error, rb_ctx.failure_reason || :disconnected}
        )

        disconnect_state(state, {:creation_timeout, "EntryGroupNew"}, false)

      {:error, :disconnected} ->
        reply_pending_terminal(rb_ctx.waiter, rb_ctx.token, {:error, :disconnected})
        disconnect_state(state, :disconnected, false)

      {:error, reason} ->
        retire_detached_rollback(state, detached_entry, normalize_update_error(reason), rb_ctx)
    end
  end

  defp attach_rollback_entry_group(state, detached_entry, reply_body, rb_ctx) do
    case Messages.decode_object_path_reply(reply_body) do
      {:ok, new_path} ->
        rule = object_match_rule(new_path, detached_entry.interface)

        case state.dbus.add_match(state.conn, rule) do
          {:ok, new_match_ref} ->
            commit_rollback_entry_group(state, detached_entry, new_path, new_match_ref, rb_ctx)

          {:error, :disconnected} ->
            reply_pending_terminal(rb_ctx.waiter, rb_ctx.token, {:error, :disconnected})
            disconnect_state(state, :disconnected, false)

          {:error, reason} ->
            after_free = best_effort_free(state, detached_entry.interface, new_path)

            retire_detached_rollback(
              after_free,
              detached_entry,
              normalize_update_error(reason),
              rb_ctx
            )
        end

      {:error, reason} ->
        retire_detached_rollback(state, detached_entry, reason, rb_ctx)
    end
  end

  defp commit_rollback_entry_group(state, detached_entry, new_path, new_match_ref, rb_ctx) do
    case run_fresh_rollback_calls(state, new_path, rb_ctx.old_spec) do
      :ok ->
        arm_record_update_rollback(state, detached_entry, new_path, new_match_ref, rb_ctx)

      {:error, :disconnected} ->
        reply_pending_terminal(rb_ctx.waiter, rb_ctx.token, {:error, :disconnected})
        disconnect_state(state, :disconnected, false)

      {:error, reason} ->
        cleaned = rollback_prepared(state, detached_entry.interface, new_path, new_match_ref)

        retire_detached_rollback(
          cleaned,
          detached_entry,
          normalize_update_error(reason),
          rb_ctx
        )
    end
  end

  defp run_fresh_rollback_calls(state, path, old_spec) do
    with {:ok, _} <-
           state.dbus.call(state.conn, Messages.add_record(path, old_spec), state.call_timeout),
         {:ok, _} <-
           state.dbus.call(state.conn, Messages.entry_group_commit(path), state.call_timeout) do
      :ok
    end
  end

  defp arm_record_update_rollback(state, detached_entry, new_path, new_match_ref, rb_ctx) do
    {eff_waiter, eff_token} =
      case consume_pending_cancel(rb_ctx.token) do
        {:cancelled, froms} ->
          ack_cancel_froms(froms)
          {nil, nil}

        :none ->
          {rb_ctx.waiter, rb_ctx.token}
      end

    timer_ref = maybe_start_timer(detached_entry.id, state.call_timeout)

    upd = %{
      phase: :rolling_back,
      old_spec: rb_ctx.old_spec,
      new_spec: rb_ctx.new_spec,
      failure_reason: rb_ctx.failure_reason
    }

    next_machine = %{
      detached_entry.machine
      | path: new_path,
        phase: :established,
        registration: {:record, rb_ctx.old_spec}
    }

    updated_entry = %{
      detached_entry
      | path: new_path,
        match_ref: new_match_ref,
        machine: next_machine,
        waiter: eff_waiter,
        token: eff_token,
        timer_ref: timer_ref,
        deadline: :infinity,
        record_update: upd,
        last_update: nil
    }

    %{
      state
      | handles: Map.put(state.handles, detached_entry.id, updated_entry),
        by_path: Map.put(state.by_path, new_path, detached_entry.id),
        by_match_ref: Map.put(state.by_match_ref, new_match_ref, detached_entry.id)
    }
    |> put_entry_token(eff_token, detached_entry.id)
  end

  defp retire_detached_rollback(state, entry, rollback_err, rb_ctx) do
    if rb_ctx.waiter != nil do
      reply_pending_terminal(
        rb_ctx.waiter,
        rb_ctx.token,
        {:error, rb_ctx.failure_reason || rollback_err}
      )
    end

    if state.connected? do
      deleted = %{
        state
        | handles: Map.delete(state.handles, entry.id),
          handle_order: remove_id(state.handle_order, entry.id)
      }

      if entry.sink != nil do
        Kernel.send(entry.sink, {:avahi_event, entry.id, {:error, rollback_err}})
      end

      deleted
    else
      state
    end
  end

  defp do_rollback_completed_update(state, handle_id, token) do
    case Map.fetch(state.handles, handle_id) do
      {:ok,
       %{
         kind: :entry_group,
         record_update: nil,
         last_update: {^token, old_spec},
         machine: %EntryGroup{phase: :established, registration: {:record, current_spec}}
       } = entry} ->
        begin_record_update_rollback(
          state,
          %{entry | last_update: nil},
          old_spec,
          current_spec,
          nil,
          nil,
          nil
        )

      _other ->
        state
    end
  end

  defp rollback_last_update_by_token(state, [], _token), do: state

  defp rollback_last_update_by_token(state, [handle_id | rest], token) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{last_update: {^token, _old_spec}}} ->
        do_rollback_completed_update(state, handle_id, token)

      _other ->
        rollback_last_update_by_token(state, rest, token)
    end
  end

  defp timeout_record_update(state, entry, %{phase: :updating} = upd) do
    reply_pending_terminal(entry.waiter, entry.token, {:error, :timeout})
    begin_record_update_rollback(state, entry, upd.old_spec, upd.new_spec, nil, nil, nil)
  end

  defp timeout_record_update(state, entry, %{phase: :rolling_back} = upd) do
    fail_unrecoverable_rollback(state, entry, upd.failure_reason, :timeout)
  end

  defp cancel_pending_record_update(state, entry, %{phase: :updating} = upd) do
    begin_record_update_rollback(state, entry, upd.old_spec, upd.new_spec, nil, nil, nil)
  end

  defp cancel_pending_record_update(state, entry, %{phase: :rolling_back}) do
    put_entry(state, %{entry | waiter: nil, token: nil})
  end

  defp fail_unrecoverable_rollback(state, entry, failure_reason, rollback_err) do
    cancel_timer_safe(entry.timer_ref)
    cleared = clear_entry_token(state, entry)
    cleared_def = fail_deferred_update(cleared, entry.deferred_update, rollback_err)

    if entry.waiter != nil do
      reply_pending_terminal(entry.waiter, entry.token, {:error, failure_reason || rollback_err})
    end

    freed =
      free_handle_on_cancel(cleared_def, %{
        entry
        | waiter: nil,
          token: nil,
          timer_ref: nil,
          record_update: nil,
          deferred_update: nil
      })

    if entry.sink != nil do
      Kernel.send(entry.sink, {:avahi_event, entry.id, {:error, rollback_err}})
    end

    freed
  end

  defp fail_deferred_update(state, nil, _reason), do: state

  defp fail_deferred_update(state, def_upd, reason) do
    cancel_timer_safe(def_upd.timer_ref)
    reply_pending_terminal(def_upd.waiter, def_upd.token, {:error, reason})
    delete_token_key(state, def_upd.token)
  end

  defp delete_token_key(state, nil), do: state

  defp delete_token_key(state, token) do
    %{state | by_token: Map.delete(state.by_token, token)}
  end

  defp disconnect_and_reply(state, waiter, token) do
    disconnected = disconnect_state(state, :disconnected, false)
    reply_pending_terminal(waiter, token, {:error, :disconnected})
    {:noreply, disconnected}
  end

  defp normalize_update_error({:dbus_error, inner} = reason) do
    if Messages.collision_error?(inner), do: :collision, else: reason
  end

  defp normalize_update_error(reason) do
    if Messages.collision_error?(reason), do: :collision, else: reason
  end

  defp put_entry_token(state, nil, _handle_id), do: state

  defp put_entry_token(state, token, handle_id) do
    %{state | by_token: Map.put(state.by_token, token, handle_id)}
  end

  defp run_entry_group_actions(%__MODULE__{connected?: false} = state, _handle_id, _actions) do
    state
  end

  defp run_entry_group_actions(state, handle_id, []) do
    cleanup_if_freed(state, handle_id)
  end

  defp run_entry_group_actions(state, handle_id, [action | rest]) do
    case action do
      {:dbus_call, %{member: "Free"} = call} ->
        run_free_action(state, handle_id, call, rest)

      {:dbus_call, %{member: "Reset"} = call} ->
        run_reset_action(state, handle_id, call)

      {:dbus_call, %{member: "GetAlternativeServiceName"} = call} ->
        run_alt_name_action(state, handle_id, call)

      {:dbus_call, call} ->
        run_mutate_action(state, handle_id, call, rest)

      {:notify, {:established, registration}} ->
        next_state = notify_established(state, handle_id, registration)
        run_entry_group_actions(next_state, handle_id, rest)

      {:notify, {:error, reason}} ->
        next_state = notify_error(state, handle_id, reason)
        run_entry_group_actions(next_state, handle_id, rest)

      {:reply, _reply} ->
        run_entry_group_actions(state, handle_id, rest)
    end
  end

  defp run_free_action(state, handle_id, call, rest) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, entry} ->
        state_no_match = detach_match_ref(state, entry)
        execute_free_action(state_no_match, handle_id, call, rest)

      :error ->
        run_entry_group_actions(state, handle_id, rest)
    end
  end

  defp execute_free_action(%__MODULE__{connected?: false} = state, _handle_id, _call, _rest),
    do: state

  defp execute_free_action(state, handle_id, call, rest) do
    case state.dbus.call(state.conn, call, state.call_timeout) do
      {:ok, _reply} ->
        run_entry_group_actions(state, handle_id, rest)

      {:error, :disconnected} ->
        disconnect_state(state, :disconnected, false)

      {:error, reason} ->
        if benign_free_error?(reason) do
          run_entry_group_actions(state, handle_id, rest)
        else
          disconnect_state(state, {:cleanup_failed, {:free, reason}}, false)
        end
    end
  end

  defp run_reset_action(state, handle_id, call) do
    case entry_group_call_guard(state, handle_id) do
      {:ok, call_timeout} ->
        case state.dbus.call(state.conn, call, call_timeout) do
          {:ok, _reply} ->
            step_and_run_entry_group(state, handle_id, :reset_ok)

          {:error, :disconnected} ->
            disconnect_state(state, :disconnected, false)

          {:error, {:dbus_error, err}} ->
            step_and_run_entry_group(state, handle_id, {:reset_error, err})

          {:error, reason} ->
            step_and_run_entry_group(state, handle_id, {:reset_error, reason})
        end

      {:aborted, next_state} ->
        next_state
    end
  end

  defp run_alt_name_action(state, handle_id, call) do
    case entry_group_call_guard(state, handle_id) do
      {:ok, call_timeout} ->
        case state.dbus.call(state.conn, call, call_timeout) do
          {:ok, body} ->
            handle_alt_name_reply(state, handle_id, body)

          {:error, :disconnected} ->
            disconnect_state(state, :disconnected, false)

          {:error, {:dbus_error, err}} ->
            step_and_run_entry_group(state, handle_id, {:alternative_name_error, err})

          {:error, reason} ->
            step_and_run_entry_group(state, handle_id, {:alternative_name_error, reason})
        end

      {:aborted, next_state} ->
        next_state
    end
  end

  defp handle_alt_name_reply(state, handle_id, body) do
    case Messages.decode_alternative_service_name_reply(body) do
      {:ok, alt_name} ->
        step_and_run_entry_group(state, handle_id, {:alternative_name, alt_name})

      {:error, reason} ->
        step_and_run_entry_group(state, handle_id, {:alternative_name_error, reason})
    end
  end

  defp run_mutate_action(state, handle_id, call, rest) do
    case entry_group_call_guard(state, handle_id) do
      {:ok, call_timeout} ->
        case state.dbus.call(state.conn, call, call_timeout) do
          {:ok, _reply} ->
            run_entry_group_actions(state, handle_id, rest)

          {:error, :disconnected} ->
            disconnect_state(state, :disconnected, false)

          {:error, {:dbus_error, err}} ->
            step_and_run_entry_group(state, handle_id, {:dbus_error, err})

          {:error, reason} ->
            step_and_run_entry_group(state, handle_id, {:dbus_error, reason})
        end

      {:aborted, next_state} ->
        next_state
    end
  end

  defp entry_group_call_guard(state, handle_id) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{waiter: waiter} = entry} when waiter != nil ->
        case check_setup_aborted(entry.token, entry.deadline) do
          {:cancelled, froms} ->
            next_state = cancel_handle_entry(state, entry, false)
            ack_cancel_froms(froms)
            drain_and_ack_cancels(entry.token)
            {:aborted, next_state}

          :timeout ->
            {:aborted, timeout_handle_entry(state, entry)}

          :ok ->
            {:ok, bounded_call_timeout(state.call_timeout, entry.deadline)}
        end

      _other ->
        {:ok, state.call_timeout}
    end
  end

  defp step_and_run_entry_group(state, handle_id, event) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{kind: :entry_group, machine: machine} = entry} ->
        {next_machine, actions} = EntryGroup.step(machine, event)
        next_state = put_entry(state, %{entry | machine: next_machine})
        run_entry_group_actions(next_state, handle_id, actions)

      _other ->
        state
    end
  end

  defp notify_established(state, handle_id, registration) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{waiter: waiter} = entry} when waiter != nil ->
        case check_setup_aborted(entry.token, entry.deadline) do
          {:cancelled, froms} ->
            next_state = cancel_handle_entry(state, entry, false)
            ack_cancel_froms(froms)
            drain_and_ack_cancels(entry.token)
            next_state

          :timeout ->
            timeout_handle_entry(state, entry)

          :ok ->
            promote_established(state, entry, handle_id, registration)
        end

      {:ok, entry} ->
        notify_reestablished(state, entry, handle_id, registration)

      :error ->
        state
    end
  end

  defp promote_established(state, entry, handle_id, registration) do
    cancel_timer_safe(entry.timer_ref)
    reply_waiter(entry.waiter, {:ok, handle_id, registration})
    cleared = clear_entry_token(state, entry)

    put_entry(cleared, %{entry | waiter: nil, timer_ref: nil, token: nil, deadline: :infinity})
  end

  defp notify_reestablished(
         state,
         %{sink: sink, txt_version: txt_version},
         handle_id,
         {:service, spec}
       )
       when sink != nil do
    Kernel.send(sink, {:avahi_event, handle_id, {:service_renamed, spec, txt_version}})
    state
  end

  defp notify_reestablished(state, _entry, _handle_id, _registration), do: state

  defp notify_error(state, handle_id, reason) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, entry} ->
        cancel_timer_safe(entry.timer_ref)
        dispatch_entry_group_error(entry, handle_id, reason)
        cleared = clear_entry_token(state, entry)

        put_entry(cleared, %{entry | waiter: nil, timer_ref: nil, token: nil, deadline: :infinity})

      :error ->
        state
    end
  end

  defp dispatch_entry_group_error(%{waiter: waiter, token: token}, _handle_id, reason)
       when waiter != nil do
    reply_pending_terminal(waiter, token, {:error, reason})
  end

  defp dispatch_entry_group_error(%{sink: sink}, handle_id, reason) when sink != nil do
    Kernel.send(sink, {:avahi_event, handle_id, {:error, reason}})
    :ok
  end

  defp dispatch_entry_group_error(_entry, _handle_id, _reason), do: :ok

  defp cleanup_if_freed(state, handle_id) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, %{machine: %EntryGroup{phase: :freed}} = entry} ->
        cancel_timer_safe(entry.timer_ref)

        if entry.waiter != nil do
          reply_pending_terminal(entry.waiter, entry.token, {:error, :cancelled})
        end

        delete_handle(state, entry)

      _other ->
        state
    end
  end

  # ---------------------------------------------------------------------------
  # Signal dispatch
  # ---------------------------------------------------------------------------

  defp dispatch_signal(state, match_ref, signal) do
    cond do
      state.name_owner_match != nil and match_ref === state.name_owner_match ->
        handle_name_owner_signal(state, signal)

      state.server_state_match != nil and match_ref === state.server_state_match ->
        handle_server_state_signal(state, signal)

      state.service_resolver_match != nil and match_ref === state.service_resolver_match ->
        dispatch_service_resolver_signal(state, signal)

      true ->
        dispatch_handle_signal(state, match_ref, signal)
    end
  end

  defp dispatch_service_resolver_signal(state, %{path: path} = signal) do
    case Map.fetch(state.by_path, path) do
      {:ok, handle_id} ->
        case Map.fetch(state.handles, handle_id) do
          {:ok, %{kind: :service_resolver} = entry} ->
            route_entry_signal(state, entry, signal)

          _other ->
            state
        end

      :error ->
        state
    end
  end

  defp dispatch_service_resolver_signal(state, _signal), do: state

  defp handle_name_owner_signal(state, %{
         interface: @dbus_interface,
         member: "NameOwnerChanged",
         body: [name, old_owner, new_owner]
       }) do
    avahi = Messages.destination()

    if name === avahi and is_binary(old_owner) and is_binary(new_owner) and old_owner != "" and
         new_owner != old_owner do
      disconnect_state(state, {:avahi_daemon_restarted, new_owner}, false)
    else
      state
    end
  end

  defp handle_name_owner_signal(state, _signal), do: state

  defp handle_server_state_signal(state, signal) do
    case Messages.decode_signal(signal.interface, signal.member, signal.body) do
      {:ok, {:server_state_changed, :failure, err}} ->
        disconnect_state(state, {:avahi_server_failure, err}, true)

      _other ->
        state
    end
  end

  defp dispatch_handle_signal(state, match_ref, signal) do
    case Map.fetch(state.by_match_ref, match_ref) do
      {:ok, handle_id} ->
        case Map.fetch(state.handles, handle_id) do
          {:ok, entry} ->
            route_entry_signal(state, entry, signal)

          :error ->
            state
        end

      :error ->
        state
    end
  end

  defp route_entry_signal(state, entry, signal) do
    case Messages.decode_signal(signal.interface, signal.member, signal.body) do
      {:ok, decoded} ->
        apply_decoded_signal(state, entry, decoded)

      {:error, _reason} ->
        state
    end
  end

  defp apply_decoded_signal(
         state,
         %{kind: :entry_group, record_update: upd} = entry,
         {:state_changed, eg_state, error}
       )
       when upd != nil do
    apply_record_update_signal(state, entry, upd, eg_state, error)
  end

  defp apply_decoded_signal(
         state,
         %{kind: :entry_group, id: handle_id},
         {:state_changed, eg_state, error}
       ) do
    step_and_run_entry_group(state, handle_id, {:state_changed, eg_state, error})
  end

  defp apply_decoded_signal(
         state,
         %{kind: :service_resolver} = entry,
         {:found, found}
       ) do
    finish_service_resolver(state, entry, {:ok, found})
  end

  defp apply_decoded_signal(
         state,
         %{kind: :service_resolver} = entry,
         {:failure, error}
       ) do
    finish_service_resolver(state, entry, {:error, {:avahi_failure, error}})
  end

  defp apply_decoded_signal(state, %{kind: kind} = entry, {:failure, error})
       when kind in [
              :service_browser,
              :service_type_browser,
              :domain_browser,
              :record_browser,
              :host_name_resolver
            ] do
    next_state = free_and_delete_handle(state, entry)

    if entry.sink != nil do
      Kernel.send(entry.sink, {:avahi_event, entry.id, {:error, {:avahi_failure, error}}})
    end

    next_state
  end

  defp apply_decoded_signal(state, %{kind: kind} = entry, event)
       when kind in [
              :service_browser,
              :service_type_browser,
              :domain_browser,
              :record_browser,
              :host_name_resolver
            ] do
    if entry.sink != nil do
      Kernel.send(entry.sink, {:avahi_event, entry.id, event})
    end

    state
  end

  defp apply_decoded_signal(state, _entry, _event), do: state

  defp finish_service_resolver(state, entry, reply) do
    cancel_timer_safe(entry.timer_ref)
    next_state = free_and_delete_handle(state, entry)

    final_reply =
      if match?({:ok, _}, reply) and deadline_expired?(entry.deadline) do
        {:error, :timeout}
      else
        reply
      end

    reply_pending_terminal(entry.waiter, entry.token, final_reply)
    next_state
  end

  # ---------------------------------------------------------------------------
  # Cancellation, timeout & disconnect cleanup
  # ---------------------------------------------------------------------------

  defp do_cancel_pending(state, token) do
    case :maps.take(token, state.pending_calls) do
      {entry, next_calls} ->
        cancel_timer_safe(entry.timer_ref)
        next_mons = stop_pending_call_transport(state, entry)
        next_order = remove_id(state.pending_call_order, token)

        %{
          state
          | pending_calls: next_calls,
            pending_call_order: next_order,
            sync_call_monitors: next_mons
        }

      :error ->
        cancel_pending_handle_by_token(state, token)
    end
  end

  defp cancel_pending_handle_by_token(state, token) do
    case :maps.take(token, state.by_token) do
      {handle_id, next_by_token} ->
        state_no_tok = %{state | by_token: next_by_token}

        case Map.fetch(state_no_tok.handles, handle_id) do
          {:ok, %{deferred_update: %{token: ^token} = def_upd} = entry} ->
            cancel_timer_safe(def_upd.timer_ref)
            put_entry(state_no_tok, %{entry | deferred_update: nil})

          {:ok, %{record_update: upd} = entry} when upd != nil ->
            cancel_pending_record_update(state_no_tok, %{entry | token: nil}, upd)

          {:ok, entry} ->
            cancel_handle_entry(state_no_tok, %{entry | token: nil}, false)

          :error ->
            state_no_tok
        end

      :error ->
        rollback_last_update_by_token(state, state.handle_order, token)
    end
  end

  defp cancel_handle_entry(state, entry, notify_waiter?) do
    cancel_timer_safe(entry.timer_ref)
    cancel_deferred_timer(entry.deferred_update)
    next_state = free_handle_on_cancel(state, entry)

    if notify_waiter? do
      reply_pending_terminal(entry.waiter, entry.token, {:error, :cancelled})

      if entry.deferred_update != nil do
        reply_pending_terminal(
          entry.deferred_update.waiter,
          entry.deferred_update.token,
          {:error, :cancelled}
        )
      end
    end

    next_state
  end

  defp cancel_deferred_timer(nil), do: :ok
  defp cancel_deferred_timer(%{timer_ref: timer_ref}), do: cancel_timer_safe(timer_ref)

  defp notify_deferred_disconnected(nil), do: :ok

  defp notify_deferred_disconnected(def_upd) do
    cancel_timer_safe(def_upd.timer_ref)
    reply_pending_terminal(def_upd.waiter, def_upd.token, {:error, :disconnected})
  end

  defp timeout_handle_entry(state, entry) do
    cancel_timer_safe(entry.timer_ref)
    next_state = free_handle_on_cancel(state, entry)
    reply_pending_terminal(entry.waiter, entry.token, {:error, :timeout})
    next_state
  end

  defp free_handle_on_cancel(state, %{kind: :entry_group, machine: machine} = entry)
       when machine != nil do
    case EntryGroup.step(machine, :cancel) do
      {_freed, []} -> delete_handle(state, entry)
      {_freed, _actions} -> free_and_delete_handle(state, entry)
    end
  end

  defp free_handle_on_cancel(state, entry) do
    free_and_delete_handle(state, entry)
  end

  defp free_and_delete_handle(state, entry) do
    deleted = delete_handle(state, entry)
    rollback_prepared(deleted, entry.interface, entry.path, entry.match_ref)
  end

  defp disconnect_state(%__MODULE__{connected?: false} = state, _reason, _free_on_bus?),
    do: state

  defp disconnect_state(state, reason, free_on_bus?) do
    cancel_all_pending_calls(state, state.pending_call_order, false)

    state_after_bus =
      if free_on_bus? do
        free_all_handles_on_bus(state, state.handle_order)
      else
        state
      end

    if free_on_bus? do
      remove_daemon_watches(state_after_bus)
    end

    if state_after_bus.conn != nil do
      :ok = state_after_bus.dbus.close(state_after_bus.conn)
    end

    notify_pending_calls_disconnected(state, state.pending_call_order)
    notify_handles_disconnected(state_after_bus, state_after_bus.handle_order)

    if state_after_bus.sink != nil do
      Kernel.send(state_after_bus.sink, {:avahi_disconnected, reason})
    end

    %{
      state_after_bus
      | conn: nil,
        connected?: false,
        handles: %{},
        by_match_ref: %{},
        by_path: %{},
        by_token: %{},
        handle_order: [],
        pending_calls: %{},
        pending_call_order: [],
        sync_call_monitors: %{},
        server_state_match: nil,
        name_owner_match: nil,
        service_resolver_match: nil
    }
  end

  defp cancel_all_pending_calls(_state, [], _notify?), do: :ok

  defp cancel_all_pending_calls(state, [token | rest], notify?) do
    case Map.fetch(state.pending_calls, token) do
      {:ok, entry} ->
        cancel_timer_safe(entry.timer_ref)
        _ = stop_pending_call_transport(state, entry)

        if notify? do
          reply_pending_terminal(
            entry.waiter,
            waiter_token(entry.waiter),
            {:error, :disconnected}
          )
        end

      :error ->
        :ok
    end

    cancel_all_pending_calls(state, rest, notify?)
  end

  defp notify_pending_calls_disconnected(_state, []), do: :ok

  defp notify_pending_calls_disconnected(state, [token | rest]) do
    case Map.fetch(state.pending_calls, token) do
      {:ok, entry} ->
        reply_pending_terminal(entry.waiter, waiter_token(entry.waiter), {:error, :disconnected})

      :error ->
        :ok
    end

    notify_pending_calls_disconnected(state, rest)
  end

  defp stop_pending_call_transport(state, %{call_ref: call_ref}) when call_ref != nil do
    cancel_call_safe(state, call_ref)
    state.sync_call_monitors
  end

  defp stop_pending_call_transport(state, %{worker_pid: worker_pid, worker_mon: worker_mon})
       when is_pid(worker_pid) do
    next_mons = demonitor_sync_worker(state.sync_call_monitors, worker_mon)
    Process.exit(worker_pid, :kill)
    next_mons
  end

  defp stop_pending_call_transport(state, _entry), do: state.sync_call_monitors

  defp demonitor_sync_worker(sync_call_monitors, nil), do: sync_call_monitors

  defp demonitor_sync_worker(sync_call_monitors, mon_ref) do
    Process.demonitor(mon_ref, [:flush])
    Map.delete(sync_call_monitors, mon_ref)
  end

  defp cancel_call_safe(state, call_ref) do
    if state.conn != nil and function_exported?(state.dbus, :cancel_call, 2) do
      :ok = state.dbus.cancel_call(state.conn, call_ref)
    end

    :ok
  end

  defp notify_handles_disconnected(_state, []), do: :ok

  defp notify_handles_disconnected(state, [handle_id | rest]) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, entry} ->
        cancel_timer_safe(entry.timer_ref)
        notify_deferred_disconnected(entry.deferred_update)

        if entry.kind == :entry_group and entry.machine != nil do
          _ = EntryGroup.step(entry.machine, :disconnected)
        end

        cond do
          entry.waiter != nil ->
            reply_pending_terminal(entry.waiter, entry.token, {:error, :disconnected})

          entry.sink != nil and entry.sink != state.sink ->
            Kernel.send(entry.sink, {:avahi_event, handle_id, {:error, :disconnected}})

          true ->
            :ok
        end

      :error ->
        :ok
    end

    notify_handles_disconnected(state, rest)
  end

  defp free_all_handles_on_bus(state, []), do: state

  defp free_all_handles_on_bus(state, [handle_id | rest]) do
    case Map.fetch(state.handles, handle_id) do
      {:ok, entry} ->
        cancel_timer_safe(entry.timer_ref)

        if entry.match_ref != nil do
          _ = state.dbus.remove_match(state.conn, entry.match_ref)
        end

        _ =
          state.dbus.call(
            state.conn,
            Messages.free(entry.interface, entry.path),
            state.call_timeout
          )

        free_all_handles_on_bus(state, rest)

      :error ->
        free_all_handles_on_bus(state, rest)
    end
  end

  defp remove_daemon_watches(state) do
    if state.server_state_match != nil do
      _ = state.dbus.remove_match(state.conn, state.server_state_match)
    end

    if state.name_owner_match != nil do
      _ = state.dbus.remove_match(state.conn, state.name_owner_match)
    end

    if state.service_resolver_match != nil do
      _ = state.dbus.remove_match(state.conn, state.service_resolver_match)
    end

    :ok
  end

  defp best_effort_free(%__MODULE__{connected?: false} = state, _interface, _path), do: state

  defp best_effort_free(state, interface, path) do
    case state.dbus.call(state.conn, Messages.free(interface, path), state.call_timeout) do
      {:ok, _reply} ->
        state

      {:error, :disconnected} ->
        disconnect_state(state, :disconnected, false)

      {:error, reason} ->
        if benign_free_error?(reason) do
          state
        else
          disconnect_state(state, {:cleanup_failed, {:free, reason}}, false)
        end
    end
  end

  defp benign_free_error?({:dbus_error, {name, _msg}})
       when name in [
              "org.freedesktop.DBus.Error.UnknownObject",
              "org.freedesktop.Avahi.InvalidObjectError"
            ],
       do: true

  defp benign_free_error?(_other), do: false

  # ---------------------------------------------------------------------------
  # Parameter builders & validation (plain recursion; Lynx-friendly)
  # ---------------------------------------------------------------------------

  defp build_browse_services_prepare(params) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    type = Map.get(params, :type)
    domain = Map.get(params, :domain, "")
    flags = Map.get(params, :flags, 0)

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_non_empty_binary(type, :type),
         :ok <- validate_optional_binary(domain, :domain) do
      {:ok, Messages.service_browser_prepare(interface, protocol, type, domain || "", flags)}
    end
  end

  defp build_browse_services_prepare(other), do: {:error, {:invalid_option, {:params, other}}}

  defp build_browse_service_types_prepare(params) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    domain = Map.get(params, :domain, "")
    flags = Map.get(params, :flags, 0)

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_optional_binary(domain, :domain) do
      {:ok, Messages.service_type_browser_prepare(interface, protocol, domain || "", flags)}
    end
  end

  defp build_browse_service_types_prepare(other),
    do: {:error, {:invalid_option, {:params, other}}}

  defp build_browse_domains_prepare(params) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    domain = Map.get(params, :domain, "")
    btype = Map.get(params, :browser_type, Flags.domain_browser_browse())
    flags = Map.get(params, :flags, 0)

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_optional_binary(domain, :domain),
         :ok <- validate_domain_browser_type(btype) do
      {:ok, Messages.domain_browser_prepare(interface, protocol, domain || "", btype, flags)}
    end
  end

  defp build_browse_domains_prepare(other), do: {:error, {:invalid_option, {:params, other}}}

  defp build_watch_record_prepare(params) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    name = Map.get(params, :name)
    clazz = Map.get(params, :class, Flags.dns_class_in())
    type = Map.get(params, :type)
    flags = Map.get(params, :flags, 0)

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_u16(clazz, :class),
         :ok <- validate_u16(type, :type) do
      {:ok, Messages.record_browser_prepare(interface, protocol, name, clazz, type, flags)}
    end
  end

  defp build_watch_record_prepare(other), do: {:error, {:invalid_option, {:params, other}}}

  defp build_watch_host_prepare(params) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    name = Map.get(params, :name)
    aprotocol = Map.get(params, :aprotocol, Flags.proto_unspec())
    flags = Map.get(params, :flags, 0)

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_protocol(aprotocol, :aprotocol) do
      {:ok, Messages.host_name_resolver_prepare(interface, protocol, name, aprotocol, flags)}
    end
  end

  defp build_watch_host_prepare(other), do: {:error, {:invalid_option, {:params, other}}}

  defp build_resolve_service_meta_prepare(params, default_timeout) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    name = Map.get(params, :name)
    type = Map.get(params, :type)
    domain = Map.get(params, :domain, "")
    aprotocol = Map.get(params, :aprotocol, Flags.proto_unspec())
    flags = Map.get(params, :flags, Flags.lookup_flags(no_address: true))

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_non_empty_binary(type, :type),
         :ok <- validate_optional_binary(domain, :domain),
         :ok <- validate_protocol(aprotocol, :aprotocol),
         {:ok, deadline} <- extract_params_deadline(params, default_timeout) do
      prepare =
        Messages.service_resolver_prepare(
          interface,
          protocol,
          name,
          type,
          domain || "",
          aprotocol,
          flags
        )

      {:ok, prepare, deadline}
    end
  end

  defp build_resolve_service_meta_prepare(other, _default_timeout),
    do: {:error, {:invalid_option, {:params, other}}}

  defp build_resolve_address_call(params, default_timeout) when is_map(params) do
    interface = Map.get(params, :interface, Flags.if_unspec())
    protocol = Map.get(params, :protocol, Flags.proto_unspec())
    address = Map.get(params, :address)
    flags = Map.get(params, :flags, 0)

    with :ok <- validate_if_proto_flags(interface, protocol, flags),
         :ok <- validate_non_empty_binary(address, :address),
         {:ok, deadline} <- extract_params_deadline(params, default_timeout) do
      {:ok, Messages.resolve_address(interface, protocol, address, flags), deadline}
    end
  end

  defp build_resolve_address_call(other, _default_timeout),
    do: {:error, {:invalid_option, {:params, other}}}

  defp extract_params_deadline(params, default_timeout) when is_map(params) do
    client_deadline = Map.get(params, :client_deadline, :infinity)

    with :ok <- validate_deadline(client_deadline, :client_deadline) do
      resolve_explicit_or_timeout_deadline(
        Map.get(params, :deadline, :unset),
        Map.get(params, :timeout, default_timeout),
        client_deadline
      )
    end
  end

  defp extract_params_deadline(other, _default_timeout),
    do: {:error, {:invalid_option, {:params, other}}}

  defp extract_opts_deadline(opts, default_timeout) do
    client_deadline = get_opt(opts, :client_deadline, :infinity)

    with :ok <- validate_deadline(client_deadline, :client_deadline) do
      resolve_explicit_or_timeout_deadline(
        get_opt(opts, :deadline, :unset),
        get_opt(opts, :timeout, default_timeout),
        client_deadline
      )
    end
  end

  defp resolve_explicit_or_timeout_deadline(:unset, timeout, client_deadline) do
    with :ok <- validate_timeout(timeout, :timeout) do
      {:ok, min_deadline(deadline_for_timeout(timeout), client_deadline)}
    end
  end

  defp resolve_explicit_or_timeout_deadline(deadline, _timeout, client_deadline) do
    with :ok <- validate_deadline(deadline, :deadline) do
      {:ok, min_deadline(deadline, client_deadline)}
    end
  end

  defp validate_keyword_list(opts, key), do: do_validate_keyword_list(opts, opts, key)

  defp do_validate_keyword_list([], _orig, _key), do: :ok

  defp do_validate_keyword_list([{k, _v} | rest], orig, key) when is_atom(k) do
    do_validate_keyword_list(rest, orig, key)
  end

  defp do_validate_keyword_list(_invalid, orig, key) do
    {:error, {:invalid_option, {key, orig}}}
  end

  defp validate_dbus_module(mod) when is_atom(mod) and mod != nil, do: :ok
  defp validate_dbus_module(other), do: {:error, {:invalid_option, {:dbus, other}}}

  defp validate_sink(nil), do: :ok
  defp validate_sink(pid) when is_pid(pid), do: :ok
  defp validate_sink(other), do: {:error, {:invalid_option, {:sink, other}}}

  defp validate_timeout(:infinity, _key), do: :ok
  defp validate_timeout(ms, _key) when is_integer(ms) and ms >= 0, do: :ok
  defp validate_timeout(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_deadline(:infinity, _key), do: :ok
  defp validate_deadline(ms, _key) when is_integer(ms), do: :ok
  defp validate_deadline(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_non_neg_integer(n, _key) when is_integer(n) and n >= 0, do: :ok
  defp validate_non_neg_integer(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_boolean(b, _key) when is_boolean(b), do: :ok
  defp validate_boolean(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_non_empty_binary(s, _key) when is_binary(s) and byte_size(s) > 0, do: :ok
  defp validate_non_empty_binary(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_optional_binary(nil, _key), do: :ok
  defp validate_optional_binary(s, _key) when is_binary(s), do: :ok
  defp validate_optional_binary(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_u16(n, _key) when is_integer(n) and n >= 0 and n <= @max_u16, do: :ok
  defp validate_u16(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_protocol(p, _key) when p in [-1, 0, 1], do: :ok
  defp validate_protocol(other, key), do: {:error, {:invalid_option, {key, other}}}

  defp validate_domain_browser_type(t) when is_integer(t) and t >= 0 and t <= 4, do: :ok

  defp validate_domain_browser_type(other),
    do: {:error, {:invalid_option, {:browser_type, other}}}

  defp validate_if_proto_flags(interface, protocol, flags) do
    cond do
      not (is_integer(interface) and interface >= -1 and interface <= @max_i32) ->
        {:error, {:invalid_option, {:interface, interface}}}

      protocol not in [-1, 0, 1] ->
        {:error, {:invalid_option, {:protocol, protocol}}}

      not (is_integer(flags) and flags >= 0 and flags <= @max_u32) ->
        {:error, {:invalid_option, {:flags, flags}}}

      true ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Handle table & pure helpers (plain recursion; Lynx-friendly)
  # ---------------------------------------------------------------------------

  defp insert_handle(state, kind, path, interface, match_ref, entry_opts) do
    handle_id = state.next_id

    timer_ref =
      if entry_opts.start_timer? do
        maybe_start_timer(handle_id, remaining_ms(entry_opts.wait_deadline))
      else
        nil
      end

    token = entry_opts.token

    entry = %{
      id: handle_id,
      token: token,
      kind: kind,
      path: path,
      interface: interface,
      match_ref: match_ref,
      sink: entry_opts.sink,
      waiter: entry_opts.waiter,
      timer_ref: timer_ref,
      deadline: entry_opts.wait_deadline,
      machine: entry_opts.machine,
      record_update: nil,
      last_update: nil,
      deferred_update: nil,
      txt_version: 0
    }

    next_by_token =
      if token == nil do
        state.by_token
      else
        Map.put(state.by_token, token, handle_id)
      end

    next_state = %{
      state
      | next_id: handle_id + 1,
        handles: Map.put(state.handles, handle_id, entry),
        by_match_ref: Map.put(state.by_match_ref, match_ref, handle_id),
        by_path: Map.put(state.by_path, path, handle_id),
        by_token: next_by_token,
        handle_order: [handle_id | state.handle_order]
    }

    {handle_id, next_state}
  end

  defp clear_entry_token(state, %{token: nil}), do: state

  defp clear_entry_token(state, %{token: token}) do
    %{state | by_token: Map.delete(state.by_token, token)}
  end

  defp put_entry(state, %{id: id} = entry) do
    %{state | handles: Map.put(state.handles, id, entry)}
  end

  defp detach_match_ref(state, %{match_ref: nil}), do: state

  defp detach_match_ref(state, %{id: id, match_ref: match_ref} = entry) do
    updated_entry = %{entry | match_ref: nil}

    next_state = %{
      state
      | handles: Map.put(state.handles, id, updated_entry),
        by_match_ref: Map.delete(state.by_match_ref, match_ref)
    }

    if next_state.connected? and next_state.conn != nil do
      case next_state.dbus.remove_match(next_state.conn, match_ref) do
        :ok ->
          next_state

        {:error, :disconnected} ->
          disconnect_state(next_state, :disconnected, false)

        {:error, reason} ->
          disconnect_state(next_state, {:cleanup_failed, {:remove_match, reason}}, false)
      end
    else
      next_state
    end
  end

  defp delete_handle(state, %{
         id: id,
         path: path,
         match_ref: match_ref,
         token: token,
         deferred_update: deferred_update
       }) do
    next_by_match =
      if match_ref == nil do
        state.by_match_ref
      else
        Map.delete(state.by_match_ref, match_ref)
      end

    next_by_token =
      state.by_token
      |> delete_optional_key(token)
      |> delete_optional_key(deferred_token(deferred_update))

    %{
      state
      | handles: Map.delete(state.handles, id),
        by_match_ref: next_by_match,
        by_path: Map.delete(state.by_path, path),
        by_token: next_by_token,
        handle_order: remove_id(state.handle_order, id)
    }
  end

  defp deferred_token(nil), do: nil
  defp deferred_token(%{token: token}), do: token

  defp delete_optional_key(map, nil), do: map
  defp delete_optional_key(map, key), do: Map.delete(map, key)

  defp remove_id([], _target), do: []
  defp remove_id([head | rest], target) when head === target, do: remove_id(rest, target)
  defp remove_id([head | rest], target), do: [head | remove_id(rest, target)]

  defp object_match_rule(path, interface) do
    %{
      sender: Messages.destination(),
      path: path,
      interface: interface
    }
  end

  defp effective_sink(%__MODULE__{sink: nil}, caller_pid), do: caller_pid
  defp effective_sink(%__MODULE__{sink: sink}, _caller_pid), do: sink

  defp maybe_start_timer(_handle_id, :infinity), do: nil

  defp maybe_start_timer(handle_id, ms) when is_integer(ms) and ms >= 0 do
    tag = make_ref()
    ref = Process.send_after(self(), {:handle_timeout, handle_id, tag}, ms)
    {tag, ref}
  end

  defp maybe_start_timer(_handle_id, _other), do: nil

  defp maybe_start_deferred_timer(_handle_id, :infinity), do: nil

  defp maybe_start_deferred_timer(handle_id, ms) when is_integer(ms) and ms >= 0 do
    tag = make_ref()
    ref = Process.send_after(self(), {:deferred_update_timeout, handle_id, tag}, ms)
    {tag, ref}
  end

  defp maybe_start_deferred_timer(_handle_id, _other), do: nil

  defp maybe_start_call_timer(_token, :infinity), do: nil

  defp maybe_start_call_timer(token, ms) when is_integer(ms) and ms >= 0 do
    Process.send_after(self(), {:pending_call_timeout, token}, ms)
  end

  defp maybe_start_call_timer(_token, _other), do: nil

  defp reply_waiter(nil, _reply), do: :ok

  defp reply_waiter({:async, pid, token}, reply) do
    Kernel.send(pid, {:avahi_pending_reply, token, reply})
    :ok
  end

  defp reply_waiter(from, reply) do
    GenServer.reply(from, reply)
    :ok
  end

  defp cancel_timer_safe(nil), do: :ok
  defp cancel_timer_safe({_tag, timer_ref}), do: cancel_timer_safe(timer_ref)

  defp cancel_timer_safe(timer_ref) do
    _ = Process.cancel_timer(timer_ref, info: false)
    :ok
  end

  defp sync_register(server, kind, spec, opts, call_timeout) do
    gen_timeout = resolve_call_timeout(call_timeout, call_timeout_from_opts(opts))
    opts_with_deadline = put_client_opt_deadline(opts, call_timeout, gen_timeout)
    sync_call(server, {:register, {kind, spec}, opts_with_deadline}, gen_timeout)
  end

  defp sync_watcher_call(server, tag, params, call_timeout) do
    params_with_deadline = put_client_param_deadline(params, call_timeout, call_timeout, false)
    sync_call(server, {tag, params_with_deadline}, call_timeout)
  end

  defp sync_resolve_call(server, tag, params, call_timeout) do
    gen_timeout = resolve_call_timeout(call_timeout, call_timeout_from_params(params))
    params_with_deadline = put_client_param_deadline(params, call_timeout, gen_timeout, true)
    sync_call(server, {tag, params_with_deadline}, gen_timeout)
  end

  defp sync_call(server, request, :infinity) do
    GenServer.call(server, request, :infinity)
  end

  defp sync_call(server, request, call_timeout) do
    GenServer.call(server, request, call_timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  defp resolve_sync_deadline(deadline, call_timeout) do
    if is_integer(deadline) or deadline == :infinity do
      min_deadline(deadline, safe_deadline_for_timeout(call_timeout))
    else
      deadline
    end
  end

  defp put_client_opt_deadline(opts, call_timeout, gen_timeout) do
    deadline =
      if get_opt(opts, :deadline, :unset) != :unset do
        safe_deadline_for_timeout(gen_timeout)
      else
        client_deadline_for_opts(opts, call_timeout)
      end

    if deadline == :infinity, do: opts, else: [{:client_deadline, deadline} | opts]
  end

  defp client_deadline_for_opts(opts, explicit_call_timeout) do
    case get_opt(opts, :timeout, :unset) do
      :unset ->
        if explicit_call_timeout == nil do
          safe_deadline_for_timeout(@default_call_timeout)
        else
          safe_deadline_for_timeout(explicit_call_timeout)
        end

      opt_timeout ->
        min_deadline(
          safe_deadline_for_timeout(opt_timeout),
          safe_deadline_for_timeout(explicit_call_timeout)
        )
    end
  end

  defp put_client_param_deadline(params, call_timeout, gen_timeout, use_param_timeout?) do
    deadline =
      if Map.has_key?(params, :deadline) do
        safe_deadline_for_timeout(gen_timeout)
      else
        client_deadline_for_params(params, call_timeout, use_param_timeout?)
      end

    if deadline == :infinity, do: params, else: Map.put(params, :client_deadline, deadline)
  end

  defp client_deadline_for_params(params, explicit_call_timeout, true) do
    case Map.fetch(params, :timeout) do
      :error ->
        if explicit_call_timeout == nil do
          safe_deadline_for_timeout(@default_call_timeout)
        else
          safe_deadline_for_timeout(explicit_call_timeout)
        end

      {:ok, param_timeout} ->
        min_deadline(
          safe_deadline_for_timeout(param_timeout),
          safe_deadline_for_timeout(explicit_call_timeout)
        )
    end
  end

  defp client_deadline_for_params(_params, call_timeout, false) do
    safe_deadline_for_timeout(call_timeout)
  end

  defp safe_deadline_for_timeout(ms) when is_integer(ms) and ms >= 0, do: deadline_for_timeout(ms)
  defp safe_deadline_for_timeout(_other), do: :infinity

  defp resolve_call_timeout(nil, derived), do: derived
  defp resolve_call_timeout(explicit, _derived), do: explicit

  defp call_timeout_from_opts(opts) do
    opts
    |> get_opt(:timeout, @default_call_timeout)
    |> add_timeout_grace()
  end

  defp call_timeout_from_params(params) do
    params
    |> Map.get(:timeout, @default_call_timeout)
    |> add_timeout_grace()
  end

  defp add_timeout_grace(:infinity), do: :infinity
  defp add_timeout_grace(ms) when is_integer(ms) and ms >= 0, do: ms + @call_timeout_grace
  defp add_timeout_grace(_other), do: @default_call_timeout + @call_timeout_grace

  defp now_ms, do: :erlang.monotonic_time(:millisecond)

  defp deadline_for_timeout(:infinity), do: :infinity
  defp deadline_for_timeout(ms) when is_integer(ms) and ms >= 0, do: now_ms() + ms

  defp min_deadline(:infinity, deadline), do: deadline
  defp min_deadline(deadline, :infinity), do: deadline

  defp min_deadline(a, b) when is_integer(a) and is_integer(b) do
    if a < b, do: a, else: b
  end

  defp deadline_expired?(:infinity), do: false
  defp deadline_expired?(deadline) when is_integer(deadline), do: now_ms() >= deadline

  defp remaining_ms(:infinity), do: :infinity

  defp remaining_ms(deadline) when is_integer(deadline) do
    rem = deadline - now_ms()
    if rem > 0, do: rem, else: 0
  end

  defp bounded_call_timeout(call_timeout, :infinity), do: call_timeout

  defp bounded_call_timeout(:infinity, deadline) when is_integer(deadline) do
    remaining_ms(deadline)
  end

  defp bounded_call_timeout(call_timeout, deadline)
       when is_integer(call_timeout) and is_integer(deadline) do
    rem = remaining_ms(deadline)
    if rem < call_timeout, do: rem, else: call_timeout
  end

  defp check_setup_aborted(token, deadline) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        {:cancelled, froms}

      :none ->
        if deadline_expired?(deadline), do: :timeout, else: :ok
    end
  end

  defp consume_pending_cancel(nil), do: :none

  defp consume_pending_cancel(token) do
    case drain_pending_cancels(token, false, []) do
      {false, _froms} -> :none
      {true, froms} -> {:cancelled, froms}
    end
  end

  defp drain_pending_cancels(token, seen?, froms) do
    receive do
      {:"$gen_cast", {:cancel_pending, ^token}} ->
        drain_pending_cancels(token, true, froms)

      {:"$gen_call", from, {:cancel_pending, ^token}} ->
        drain_pending_cancels(token, true, [from | froms])
    after
      0 ->
        {seen?, froms}
    end
  end

  defp ack_cancel_froms([]), do: :ok

  defp ack_cancel_froms([from | rest]) do
    GenServer.reply(from, :ok)
    ack_cancel_froms(rest)
  end

  defp drain_and_ack_cancels(token) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} -> ack_cancel_froms(froms)
      :none -> :ok
    end
  end

  defp reply_pending_terminal(waiter, token, reply) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)

      :none ->
        reply_waiter(waiter, reply)
    end
  end

  defp waiter_token({:async, _pid, token}), do: token
  defp waiter_token(_other), do: nil

  defp rollback_prepared(state, interface, path, match_ref) do
    state_after_match = remove_match_for_rollback(state, match_ref)

    if state_after_match.connected? and state_after_match.conn != nil do
      best_effort_free(state_after_match, interface, path)
    else
      state_after_match
    end
  end

  defp remove_match_for_rollback(state, nil), do: state
  defp remove_match_for_rollback(%__MODULE__{connected?: false} = state, _match_ref), do: state
  defp remove_match_for_rollback(%__MODULE__{conn: nil} = state, _match_ref), do: state

  defp remove_match_for_rollback(state, match_ref) do
    case state.dbus.remove_match(state.conn, match_ref) do
      :ok ->
        state

      {:error, :disconnected} ->
        disconnect_state(state, :disconnected, false)

      {:error, reason} ->
        disconnect_state(state, {:cleanup_failed, {:remove_match, reason}}, false)
    end
  end

  defp abort_setup(state, {:cancelled, froms}) do
    ack_cancel_froms(froms)
    {:aborted, :cancelled, state}
  end

  defp abort_setup(state, :timeout) do
    {:aborted, :timeout, state}
  end

  defp abort_prepared(state, interface, path, match_ref, token, {:cancelled, froms}) do
    next_state = rollback_prepared(state, interface, path, match_ref)
    ack_cancel_froms(froms)
    drain_and_ack_cancels(token)
    {:aborted, :cancelled, next_state}
  end

  defp abort_prepared(state, interface, path, match_ref, token, :timeout) do
    next_state = rollback_prepared(state, interface, path, match_ref)

    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:aborted, :cancelled, next_state}

      :none ->
        {:aborted, :timeout, next_state}
    end
  end

  defp fail_prepared(state, interface, path, match_ref, token, reason) do
    next_state = rollback_prepared(state, interface, path, match_ref)
    finish_setup_failure(next_state, token, reason)
  end

  defp finish_setup_failure(state, token, reason) do
    case consume_pending_cancel(token) do
      {:cancelled, froms} ->
        ack_cancel_froms(froms)
        {:aborted, :cancelled, state}

      :none ->
        {:error, reason, state}
    end
  end

  defp finish_async_setup_error(state, token, waiter, reason) do
    reply_pending_terminal(waiter, token, {:error, reason})
    {:noreply, state}
  end

  defp finish_aborted_entry_group(
         state,
         interface,
         path,
         match_ref,
         token,
         {:cancelled, froms},
         _waiter
       ) do
    next_state = rollback_prepared(state, interface, path, match_ref)
    ack_cancel_froms(froms)
    drain_and_ack_cancels(token)
    {:noreply, next_state}
  end

  defp finish_aborted_entry_group(state, interface, path, match_ref, token, :timeout, waiter) do
    next_state = rollback_prepared(state, interface, path, match_ref)
    reply_pending_terminal(waiter, token, {:error, :timeout})
    {:noreply, next_state}
  end

  defp get_opt([], _key, default), do: default
  defp get_opt([{key, val} | _rest], key, _default), do: val
  defp get_opt([_other | rest], key, default), do: get_opt(rest, key, default)
  defp get_opt(_improper, _key, default), do: default
end
