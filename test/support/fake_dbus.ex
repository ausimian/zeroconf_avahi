defmodule Zeroconf.Avahi.Test.FakeDBus do
  @moduledoc """
  Controllable fake `Zeroconf.Avahi.DBus` implementation for ExUnit tests.

  Records every D-Bus method call and match-rule operation in strict order,
  tracks live Avahi objects and match subscriptions, verifies
  `*Prepare` -> `add_match` -> `Start()` ordering, and allows tests to emit
  signals, inject synchronous D-Bus errors (including `CollisionError`), and
  simulate D-Bus disconnects.
  """

  @behaviour Zeroconf.Avahi.DBus

  use GenServer

  alias Zeroconf.Avahi.Codec.{Flags, Messages}

  # ---------------------------------------------------------------------------
  # Test control API
  # ---------------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  def trace(bus), do: GenServer.call(bus, :trace)
  def active_objects(bus), do: GenServer.call(bus, :active_objects)
  def active_matches(bus), do: GenServer.call(bus, :active_matches)
  def active_calls(bus), do: GenServer.call(bus, :active_calls)
  def state(bus), do: GenServer.call(bus, :state)

  def reply_call(bus, call_ref, reply) do
    GenServer.call(bus, {:reply_call, call_ref, reply})
  end

  def send_late_call_reply(_bus, conn_id, owner_pid, token, reply) do
    send(owner_pid, {:fake_dbus_call_reply, conn_id, token, reply})
    :ok
  end

  def send_late_signal(_bus, conn_id, owner_pid, match_ref, signal) do
    send(owner_pid, {:fake_dbus_signal, conn_id, match_ref, signal})
    :ok
  end

  def set_script(bus, key, value) do
    GenServer.call(bus, {:set_script, key, value})
  end

  def emit_signal(bus, path, interface, member, body) do
    GenServer.call(bus, {:emit_signal, path, interface, member, body})
  end

  def disconnect(bus, reason \\ :closed) do
    GenServer.call(bus, {:disconnect, reason})
  end

  # ---------------------------------------------------------------------------
  # Zeroconf.Avahi.DBus callbacks
  # ---------------------------------------------------------------------------

  @impl Zeroconf.Avahi.DBus
  def connect(opts) do
    bus = Keyword.fetch!(opts, :bus)

    case GenServer.call(bus, {:connect, self()}) do
      {:ok, conn_id} -> {:ok, %{bus: bus, conn_id: conn_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl Zeroconf.Avahi.DBus
  def close(%{bus: bus, conn_id: conn_id}) do
    GenServer.call(bus, {:close, conn_id})
  catch
    :exit, _reason -> :ok
  end

  @impl Zeroconf.Avahi.DBus
  def call(%{bus: bus, conn_id: conn_id}, method_call, timeout) do
    GenServer.call(bus, {:call, conn_id, method_call, timeout})
  catch
    :exit, _reason -> {:error, :disconnected}
  end

  @impl Zeroconf.Avahi.DBus
  def start_call(%{bus: bus, conn_id: conn_id}, method_call, timeout, token) do
    GenServer.call(bus, {:start_call, conn_id, self(), method_call, timeout, token})
  catch
    :exit, _reason -> {:error, :disconnected}
  end

  @impl Zeroconf.Avahi.DBus
  def cancel_call(%{bus: bus, conn_id: conn_id}, call_ref) do
    GenServer.call(bus, {:cancel_call, conn_id, call_ref})
  catch
    :exit, _reason -> :ok
  end

  @impl Zeroconf.Avahi.DBus
  def add_match(%{bus: bus, conn_id: conn_id}, rule) do
    GenServer.call(bus, {:add_match, conn_id, self(), rule})
  catch
    :exit, _reason -> {:error, :disconnected}
  end

  @impl Zeroconf.Avahi.DBus
  def remove_match(%{bus: bus, conn_id: conn_id}, match_ref) do
    GenServer.call(bus, {:remove_match, conn_id, match_ref})
  catch
    :exit, _reason -> {:error, :disconnected}
  end

  @impl Zeroconf.Avahi.DBus
  def handle_msg(%{conn_id: conn_id}, {:fake_dbus_signal, conn_id, match_ref, signal}) do
    {:signal, match_ref, signal}
  end

  def handle_msg(%{conn_id: conn_id}, {:fake_dbus_call_reply, conn_id, token, reply}) do
    {:call_reply, token, reply}
  end

  def handle_msg(%{conn_id: conn_id}, {:fake_dbus_disconnected, conn_id, reason}) do
    {:disconnected, reason}
  end

  def handle_msg(_conn, _msg), do: :ignore

  # ---------------------------------------------------------------------------
  # GenServer implementation
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       next_conn_id: 1,
       next_obj_id: 1,
       connections: %{},
       objects: %{},
       matches: %{},
       pending_calls: %{},
       trace: [],
       scripts: Keyword.get(opts, :scripts, %{}),
       auto_establish?: Keyword.get(opts, :auto_establish?, true),
       start_before_match?: false
     }}
  end

  @impl GenServer
  def handle_call(:trace, _from, state) do
    {:reply, Enum.reverse(state.trace), state}
  end

  def handle_call(:active_objects, _from, state) do
    {:reply, state.objects, state}
  end

  def handle_call(:active_matches, _from, state) do
    {:reply, state.matches, state}
  end

  def handle_call(:active_calls, _from, state) do
    {:reply, state.pending_calls, state}
  end

  def handle_call(:state, _from, state) do
    {:reply, state, state}
  end

  def handle_call({:set_script, key, value}, _from, state) do
    {:reply, :ok, %{state | scripts: Map.put(state.scripts, key, value)}}
  end

  def handle_call({:connect, owner_pid}, _from, state) do
    case pop_script(state, :connect) do
      {{:error, reason}, next_state} ->
        {:reply, {:error, reason}, next_state}

      {:default, next_state} ->
        conn_id = next_state.next_conn_id

        updated = %{
          next_state
          | next_conn_id: conn_id + 1,
            connections: Map.put(next_state.connections, conn_id, owner_pid),
            trace: [{:connect, conn_id} | next_state.trace]
        }

        {:reply, {:ok, conn_id}, updated}
    end
  end

  def handle_call({:close, conn_id}, _from, state) do
    next_matches =
      state.matches
      |> Enum.reject(fn {_ref, entry} -> entry.conn_id == conn_id end)
      |> Map.new()

    next_objects =
      state.objects
      |> Enum.reject(fn {_path, entry} -> entry.conn_id == conn_id end)
      |> Map.new()

    next_calls =
      state.pending_calls
      |> Enum.reject(fn {_ref, entry} -> entry.conn_id == conn_id end)
      |> Map.new()

    updated = %{
      state
      | connections: Map.delete(state.connections, conn_id),
        matches: next_matches,
        objects: next_objects,
        pending_calls: next_calls,
        trace: [{:close, conn_id} | state.trace]
    }

    {:reply, :ok, updated}
  end

  def handle_call({:add_match, conn_id, owner_pid, rule}, _from, state) do
    if Map.has_key?(state.connections, conn_id) do
      case pop_script(state, :add_match) do
        {{:error, reason}, next_state} ->
          {:reply, {:error, reason},
           %{next_state | trace: [{:add_match_error, rule, reason} | next_state.trace]}}

        {:default, next_state} ->
          ref = make_ref()
          entry = %{conn_id: conn_id, owner: owner_pid, rule: rule}

          updated = %{
            next_state
            | matches: Map.put(next_state.matches, ref, entry),
              trace: [{:add_match, rule} | next_state.trace]
          }

          {:reply, {:ok, ref}, updated}
      end
    else
      {:reply, {:error, :disconnected}, state}
    end
  end

  def handle_call({:remove_match, conn_id, match_ref}, _from, state) do
    if Map.has_key?(state.connections, conn_id) do
      updated = %{
        state
        | matches: Map.delete(state.matches, match_ref),
          trace: [{:remove_match, match_ref} | state.trace]
      }

      {:reply, :ok, updated}
    else
      {:reply, {:error, :disconnected}, state}
    end
  end

  def handle_call({:call, conn_id, method_call, _timeout}, _from, state) do
    if Map.has_key?(state.connections, conn_id) do
      handle_method_call(conn_id, method_call, state)
    else
      {:reply, {:error, :disconnected}, state}
    end
  end

  def handle_call({:start_call, conn_id, owner_pid, method_call, _timeout, token}, _from, state) do
    if Map.has_key?(state.connections, conn_id) do
      handle_async_method_call(conn_id, owner_pid, method_call, token, state)
    else
      {:reply, {:error, :disconnected}, state}
    end
  end

  def handle_call({:cancel_call, conn_id, call_ref}, _from, state) do
    if Map.has_key?(state.connections, conn_id) do
      updated = %{
        state
        | pending_calls: Map.delete(state.pending_calls, call_ref),
          trace: [{:cancel_call, call_ref} | state.trace]
      }

      {:reply, :ok, updated}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:reply_call, call_ref, reply}, _from, state) do
    case Map.pop(state.pending_calls, call_ref) do
      {nil, _calls} ->
        {:reply, {:error, :not_found}, state}

      {entry, next_calls} ->
        send(entry.owner, {:fake_dbus_call_reply, entry.conn_id, entry.token, reply})
        {:reply, :ok, %{state | pending_calls: next_calls}}
    end
  end

  def handle_call({:emit_signal, path, interface, member, body}, _from, state) do
    deliver_matching_signals(state, path, interface, member, body)
    {:reply, :ok, state}
  end

  def handle_call({:disconnect, reason}, _from, state) do
    Enum.each(state.connections, fn {conn_id, owner_pid} ->
      send(owner_pid, {:fake_dbus_disconnected, conn_id, reason})
    end)

    updated = %{
      state
      | connections: %{},
        objects: %{},
        matches: %{},
        pending_calls: %{},
        trace: [{:disconnected, reason} | state.trace]
    }

    {:reply, :ok, updated}
  end

  # ---------------------------------------------------------------------------
  # Method call handlers
  # ---------------------------------------------------------------------------

  defp handle_async_method_call(conn_id, owner_pid, %{member: member} = call, token, state) do
    state = %{state | trace: [{:call, call} | state.trace]}
    call_ref = make_ref()

    case pop_script(state, member) do
      {{:stall, notify_pid}, next_state} ->
        stall_async_call(call_ref, conn_id, owner_pid, token, call, notify_pid, next_state)

      {{:reply, reply}, next_state} ->
        send(owner_pid, {:fake_dbus_call_reply, conn_id, token, reply})
        {:reply, {:ok, call_ref}, next_state}

      {{:callback, fun}, next_state} when is_function(fun, 2) ->
        case fun.(call, next_state) do
          {:stall, notify_pid, updated_state} ->
            stall_async_call(call_ref, conn_id, owner_pid, token, call, notify_pid, updated_state)

          {reply, updated_state} ->
            send(owner_pid, {:fake_dbus_call_reply, conn_id, token, reply})
            {:reply, {:ok, call_ref}, updated_state}
        end

      {:default, next_state} ->
        {:reply, reply, updated_state} = default_method_reply(conn_id, call, next_state)
        send(owner_pid, {:fake_dbus_call_reply, conn_id, token, reply})
        {:reply, {:ok, call_ref}, updated_state}
    end
  end

  defp stall_async_call(call_ref, conn_id, owner_pid, token, call, notify_pid, state) do
    entry = %{conn_id: conn_id, owner: owner_pid, token: token, call: call}

    updated = %{
      state
      | pending_calls: Map.put(state.pending_calls, call_ref, entry)
    }

    if is_pid(notify_pid) do
      send(notify_pid, {:fake_dbus_stalled_call, call_ref, conn_id, owner_pid, token})
    end

    {:reply, {:ok, call_ref}, updated}
  end

  defp handle_method_call(conn_id, %{member: member} = call, state) do
    state = %{state | trace: [{:call, call} | state.trace]}

    case pop_script(state, member) do
      {{:reply, reply}, next_state} ->
        {:reply, reply, next_state}

      {{:callback, fun}, next_state} when is_function(fun, 2) ->
        {reply, updated_state} = fun.(call, next_state)
        {:reply, reply, updated_state}

      {:default, next_state} ->
        default_method_reply(conn_id, call, next_state)
    end
  end

  defp default_method_reply(conn_id, %{member: "EntryGroupNew"}, state) do
    allocate_object(conn_id, "EntryGroup", Messages.entry_group_interface(), state)
  end

  defp default_method_reply(conn_id, %{member: "ServiceBrowserPrepare"}, state) do
    allocate_object(conn_id, "ServiceBrowser", Messages.service_browser_interface(), state)
  end

  defp default_method_reply(conn_id, %{member: "ServiceTypeBrowserPrepare"}, state) do
    allocate_object(
      conn_id,
      "ServiceTypeBrowser",
      Messages.service_type_browser_interface(),
      state
    )
  end

  defp default_method_reply(conn_id, %{member: "DomainBrowserPrepare"}, state) do
    allocate_object(conn_id, "DomainBrowser", Messages.domain_browser_interface(), state)
  end

  defp default_method_reply(conn_id, %{member: "RecordBrowserPrepare"}, state) do
    allocate_object(conn_id, "RecordBrowser", Messages.record_browser_interface(), state)
  end

  defp default_method_reply(conn_id, %{member: "HostNameResolverPrepare"}, state) do
    allocate_object(conn_id, "HostNameResolver", Messages.host_name_resolver_interface(), state)
  end

  defp default_method_reply(conn_id, %{member: "ServiceResolverPrepare"}, state) do
    allocate_object(conn_id, "ServiceResolver", Messages.service_resolver_interface(), state)
  end

  defp default_method_reply(_conn_id, %{member: "Start", path: path, interface: interface}, state) do
    matched? = has_match_for?(state.matches, path, interface)
    start_before_match? = state.start_before_match? or not matched?

    objects =
      Map.update(state.objects, path, %{started?: true}, fn obj ->
        %{obj | started?: true}
      end)

    next_state = %{state | objects: objects, start_before_match?: start_before_match?}

    case pop_script(next_state, {:on_start, interface}) do
      {{:signals, signals}, updated} ->
        Enum.each(signals, fn {member, body} ->
          deliver_matching_signals(updated, path, interface, member, body)
        end)

        {:reply, {:ok, []}, updated}

      {:default, updated} ->
        {:reply, {:ok, []}, updated}
    end
  end

  defp default_method_reply(_conn_id, %{member: "Free", path: path}, state) do
    {:reply, {:ok, []}, %{state | objects: Map.delete(state.objects, path)}}
  end

  defp default_method_reply(_conn_id, %{member: "Commit", path: path}, state) do
    if state.auto_establish? do
      deliver_matching_signals(
        state,
        path,
        Messages.entry_group_interface(),
        "StateChanged",
        [Flags.entry_group_established(), ""]
      )
    end

    {:reply, {:ok, []}, state}
  end

  defp default_method_reply(_conn_id, %{member: "GetAlternativeServiceName", args: [name]}, state) do
    {:reply, {:ok, [next_alt_name(name)]}, state}
  end

  defp default_method_reply(
         _conn_id,
         %{member: "ResolveAddress", args: [interface, protocol, address, flags]},
         state
       ) do
    {:reply, {:ok, [interface, protocol, protocol, address, "resolved.local", flags]}, state}
  end

  defp default_method_reply(_conn_id, _call, state) do
    {:reply, {:ok, []}, state}
  end

  defp allocate_object(conn_id, prefix, interface, state) do
    id = state.next_obj_id
    path = "/Client0/#{prefix}#{id}"

    obj = %{
      conn_id: conn_id,
      interface: interface,
      started?: false
    }

    updated = %{
      state
      | next_obj_id: id + 1,
        objects: Map.put(state.objects, path, obj)
    }

    {:reply, {:ok, [path]}, updated}
  end

  defp has_match_for?(matches, path, interface) do
    Enum.any?(matches, fn {_ref, %{rule: rule}} ->
      Map.get(rule, :path) == path and Map.get(rule, :interface) == interface
    end)
  end

  defp deliver_matching_signals(state, path, interface, member, body) do
    signal = %{path: path, interface: interface, member: member, body: body}

    Enum.each(state.matches, fn {ref, %{conn_id: conn_id, owner: owner, rule: rule}} ->
      if rule_matches?(rule, path, interface, member, body) do
        send(owner, {:fake_dbus_signal, conn_id, ref, signal})
      end
    end)
  end

  defp rule_matches?(rule, path, interface, member, body) do
    matches_opt?(rule, :path, path) and
      matches_opt?(rule, :interface, interface) and
      matches_opt?(rule, :member, member) and
      matches_args?(Map.get(rule, :args, %{}), body)
  end

  defp matches_opt?(rule, key, value) do
    case Map.fetch(rule, key) do
      :error -> true
      {:ok, expected} -> expected == value
    end
  end

  defp matches_args?(args, body) when map_size(args) == 0 and is_list(body), do: true

  defp matches_args?(args, body) when is_list(body) do
    Enum.all?(args, fn {idx, expected} -> Enum.at(body, idx) == expected end)
  end

  defp pop_script(state, key) do
    case Map.fetch(state.scripts, key) do
      :error ->
        {:default, state}

      {:ok, []} ->
        {:default, %{state | scripts: Map.delete(state.scripts, key)}}

      {:ok, [item | rest]} ->
        next_scripts =
          if rest == [],
            do: Map.delete(state.scripts, key),
            else: Map.put(state.scripts, key, rest)

        {item, %{state | scripts: next_scripts}}

      {:ok, single} ->
        {single, state}
    end
  end

  defp next_alt_name(name) do
    case Regex.run(~r/^(.*) #(\d+)$/, name) do
      [_, base, n] -> "#{base} ##{String.to_integer(n) + 1}"
      nil -> "#{name} #2"
    end
  end
end
