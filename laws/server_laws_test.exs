defmodule Zeroconf.Avahi.ServerLawDBus do
  @moduledoc false
  @behaviour Zeroconf.Avahi.DBus

  use Lynx.Recorder
  use GenServer

  alias Zeroconf.Avahi.Codec.{Flags, Messages}

  # ---------------------------------------------------------------------------
  # Zeroconf.Avahi.DBus callbacks
  # ---------------------------------------------------------------------------

  @impl Zeroconf.Avahi.DBus
  def connect(opts) do
    bus = get_opt(opts, :bus, nil)

    case GenServer.call(bus, {:connect, self()}, :infinity) do
      {:ok, conn_id} -> {:ok, %{bus: bus, conn_id: conn_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl Zeroconf.Avahi.DBus
  def close(%{bus: bus, conn_id: conn_id}) do
    GenServer.call(bus, {:close, conn_id}, :infinity)
  end

  @impl Zeroconf.Avahi.DBus
  def call(%{bus: bus, conn_id: conn_id}, method_call, _timeout) do
    GenServer.call(bus, {:call, conn_id, method_call}, :infinity)
  end

  @impl Zeroconf.Avahi.DBus
  def add_match(%{bus: bus, conn_id: conn_id}, rule) do
    GenServer.call(bus, {:add_match, conn_id, self(), rule}, :infinity)
  end

  @impl Zeroconf.Avahi.DBus
  def remove_match(%{bus: bus, conn_id: conn_id}, match_ref) do
    GenServer.call(bus, {:remove_match, conn_id, match_ref}, :infinity)
  end

  @impl Zeroconf.Avahi.DBus
  def handle_msg(%{conn_id: conn_id}, {:law_dbus_signal, conn_id, match_ref, signal}) do
    {:signal, match_ref, signal}
  end

  def handle_msg(%{conn_id: conn_id}, {:law_dbus_disconnected, conn_id, reason}) do
    {:disconnected, reason}
  end

  def handle_msg(_conn, _msg), do: :ignore

  # ---------------------------------------------------------------------------
  # Driver control helpers
  # ---------------------------------------------------------------------------

  def emit_signal(bus, path, interface, member, body) do
    GenServer.call(bus, {:emit_signal, path, interface, member, body}, :infinity)
  end

  def disconnect(bus, reason) do
    GenServer.call(bus, {:disconnect, reason}, :infinity)
  end

  def fail_next(bus, what) do
    GenServer.call(bus, {:fail_next, what}, :infinity)
  end

  # ---------------------------------------------------------------------------
  # GenServer implementation (pure list recursion; no Enum/Keyword/map iteration)
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       conn_id: nil,
       owner: nil,
       next_conn_id: 1,
       next_obj_id: 1,
       next_match_id: 1,
       objects: [],
       matches: [],
       created_count: 0,
       free_count: 0,
       start_before_match?: false,
       add_before_match?: false,
       double_free?: false,
       double_remove_match?: false,
       disconnected?: false,
       emit_on_start?: get_opt(opts, :emit_on_start?, false),
       collide_once?: get_opt(opts, :collide_once?, false),
       fail_next_add_match?: false,
       fail_next_start?: false
     }}
  end

  @impl GenServer
  def handle_call({:connect, owner_pid}, _from, state) do
    cid = state.next_conn_id

    next = %{
      state
      | conn_id: cid,
        owner: owner_pid,
        next_conn_id: cid + 1,
        disconnected?: false
    }

    {:reply, {:ok, cid}, next}
  end

  def handle_call({:close, conn_id}, _from, %{conn_id: conn_id} = state) do
    {:reply, :ok, %{state | conn_id: nil, owner: nil, objects: [], matches: []}}
  end

  def handle_call({:close, _other_cid}, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call({:fail_next, :add_match}, _from, state) do
    {:reply, :ok, %{state | fail_next_add_match?: true}}
  end

  def handle_call({:fail_next, :start}, _from, state) do
    {:reply, :ok, %{state | fail_next_start?: true}}
  end

  def handle_call({:fail_next, :collide_once}, _from, state) do
    {:reply, :ok, %{state | collide_once?: true}}
  end

  def handle_call({:add_match, conn_id, owner_pid, rule}, _from, %{conn_id: conn_id} = state) do
    if state.fail_next_add_match? do
      {:reply, {:error, :match_failed}, %{state | fail_next_add_match?: false}}
    else
      mid = state.next_match_id

      entry = %{
        id: mid,
        conn_id: conn_id,
        owner: owner_pid,
        path: Map.get(rule, :path, nil),
        interface: Map.get(rule, :interface, ""),
        member: Map.get(rule, :member, nil)
      }

      next = %{state | next_match_id: mid + 1, matches: [entry | state.matches]}
      {:reply, {:ok, mid}, next}
    end
  end

  def handle_call({:add_match, _other_cid, _owner, _rule}, _from, state) do
    {:reply, {:error, :disconnected}, state}
  end

  def handle_call({:remove_match, conn_id, mid}, _from, %{conn_id: conn_id} = state) do
    if has_match_id?(state.matches, mid) do
      {:reply, :ok, %{state | matches: remove_match_id(state.matches, mid)}}
    else
      {:reply, :ok, %{state | double_remove_match?: true}}
    end
  end

  def handle_call({:remove_match, _other_cid, _mid}, _from, state) do
    {:reply, {:error, :disconnected}, state}
  end

  def handle_call({:call, conn_id, method_call}, _from, %{conn_id: conn_id} = state) do
    handle_dbus_call(method_call, state)
  end

  def handle_call({:call, _other_cid, _method_call}, _from, state) do
    {:reply, {:error, :disconnected}, state}
  end

  def handle_call({:emit_signal, path, interface, member, body}, _from, state) do
    deliver_signals(state.matches, path, interface, member, body)
    {:reply, :ok, state}
  end

  def handle_call({:disconnect, reason}, _from, state) do
    if state.owner != nil and state.conn_id != nil do
      Kernel.send(state.owner, {:law_dbus_disconnected, state.conn_id, reason})
    end

    next = %{
      state
      | conn_id: nil,
        owner: nil,
        objects: [],
        matches: [],
        disconnected?: true
    }

    {:reply, :ok, next}
  end

  # ---------------------------------------------------------------------------
  # Method call handlers
  # ---------------------------------------------------------------------------

  defp handle_dbus_call(%{member: "EntryGroupNew"}, state) do
    alloc_obj(Messages.entry_group_interface(), state)
  end

  defp handle_dbus_call(%{member: "ServiceBrowserPrepare"}, state) do
    alloc_obj(Messages.service_browser_interface(), state)
  end

  defp handle_dbus_call(%{member: "HostNameResolverPrepare"}, state) do
    alloc_obj(Messages.host_name_resolver_interface(), state)
  end

  defp handle_dbus_call(%{member: "ServiceResolverPrepare"}, state) do
    alloc_obj(Messages.service_resolver_interface(), state)
  end

  defp handle_dbus_call(%{member: "Start", path: path, interface: interface}, state) do
    matched? = has_match_for?(state.matches, path, interface)
    bad_order? = state.start_before_match? or not matched?

    if state.fail_next_start? do
      next = %{state | start_before_match?: bad_order?, fail_next_start?: false}
      {:reply, {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "start"}}}, next}
    else
      next = %{
        state
        | start_before_match?: bad_order?,
          objects: mark_started(state.objects, path)
      }

      if next.emit_on_start? do
        emit_initial_start_signal(next.matches, path, interface)
      end

      {:reply, {:ok, []}, next}
    end
  end

  defp handle_dbus_call(%{member: "Free", path: path}, state) do
    if has_object_path?(state.objects, path) do
      next = %{
        state
        | objects: remove_object_path(state.objects, path),
          free_count: state.free_count + 1
      }

      {:reply, {:ok, []}, next}
    else
      {:reply, {:ok, []}, %{state | double_free?: true}}
    end
  end

  defp handle_dbus_call(%{member: "AddService", path: path}, state) do
    matched? = has_match_for?(state.matches, path, Messages.entry_group_interface())
    bad_order? = state.add_before_match? or not matched?

    if state.collide_once? do
      next = %{state | add_before_match?: bad_order?, collide_once?: false}

      {:reply, {:error, {:dbus_error, {Messages.collision_error(), "local collision"}}}, next}
    else
      {:reply, {:ok, []}, %{state | add_before_match?: bad_order?}}
    end
  end

  defp handle_dbus_call(%{member: "Commit", path: path}, state) do
    matched? = has_match_for?(state.matches, path, Messages.entry_group_interface())
    bad_order? = state.add_before_match? or not matched?
    next = %{state | add_before_match?: bad_order?}

    deliver_signals(
      next.matches,
      path,
      Messages.entry_group_interface(),
      "StateChanged",
      [Flags.entry_group_established(), ""]
    )

    {:reply, {:ok, []}, next}
  end

  defp handle_dbus_call(%{member: "GetAlternativeServiceName", args: [name]}, state) do
    alt = if name === "App", do: "App #2", else: "App #3"
    {:reply, {:ok, [alt]}, state}
  end

  defp handle_dbus_call(_other, state) do
    {:reply, {:ok, []}, state}
  end

  defp alloc_obj(interface, state) do
    id = state.next_obj_id
    path = object_path(id)
    obj = %{id: id, path: path, interface: interface, started?: false}

    next = %{
      state
      | next_obj_id: id + 1,
        objects: [obj | state.objects],
        created_count: state.created_count + 1
    }

    {:reply, {:ok, [path]}, next}
  end

  defp emit_initial_start_signal(matches, path, interface) do
    cond do
      interface === Messages.service_browser_interface() ->
        deliver_signals(matches, path, interface, "ItemNew", [
          2,
          0,
          "Web",
          "_http._tcp",
          "local",
          4
        ])

      interface === Messages.service_resolver_interface() ->
        deliver_signals(matches, path, interface, "Found", [
          2,
          0,
          "Web",
          "_http._tcp",
          "local",
          "web.local",
          0,
          "",
          8080,
          [],
          4
        ])

      true ->
        :ok
    end
  end

  defp object_path(1), do: "/Client0/Obj1"
  defp object_path(2), do: "/Client0/Obj2"
  defp object_path(3), do: "/Client0/Obj3"
  defp object_path(4), do: "/Client0/Obj4"
  defp object_path(_), do: "/Client0/ObjN"

  defp deliver_signals([], _path, _interface, _member, _body), do: :ok

  defp deliver_signals([m | rest], path, interface, member, body) do
    path_ok? = m.path == nil or m.path === path
    member_ok? = m.member == nil or m.member === member

    if path_ok? and m.interface === interface and member_ok? do
      signal = %{path: path, interface: interface, member: member, body: body}
      Kernel.send(m.owner, {:law_dbus_signal, m.conn_id, m.id, signal})
    end

    deliver_signals(rest, path, interface, member, body)
  end

  defp has_match_for?([], _path, _interface), do: false

  defp has_match_for?([m | _rest], path, interface)
       when m.path === path and m.interface === interface,
       do: true

  defp has_match_for?([_m | rest], path, interface), do: has_match_for?(rest, path, interface)

  defp has_match_id?([], _mid), do: false
  defp has_match_id?([%{id: mid} | _rest], mid), do: true
  defp has_match_id?([_m | rest], mid), do: has_match_id?(rest, mid)

  defp remove_match_id([], _mid), do: []
  defp remove_match_id([%{id: mid} | rest], mid), do: remove_match_id(rest, mid)
  defp remove_match_id([m | rest], mid), do: [m | remove_match_id(rest, mid)]

  defp has_object_path?([], _path), do: false
  defp has_object_path?([%{path: path} | _rest], path), do: true
  defp has_object_path?([_o | rest], path), do: has_object_path?(rest, path)

  defp remove_object_path([], _path), do: []
  defp remove_object_path([%{path: path} | rest], path), do: remove_object_path(rest, path)
  defp remove_object_path([o | rest], path), do: [o | remove_object_path(rest, path)]

  defp mark_started([], _path), do: []

  defp mark_started([%{path: path} = o | rest], path),
    do: [%{o | started?: true} | mark_started(rest, path)]

  defp mark_started([o | rest], path), do: [o | mark_started(rest, path)]

  defp get_opt([], _key, default), do: default
  defp get_opt([{key, val} | _rest], key, _default), do: val
  defp get_opt([_other | rest], key, default), do: get_opt(rest, key, default)
end

defmodule Zeroconf.Avahi.ServerLawLauncher do
  @moduledoc false
  use Lynx.Recorder
  use GenServer

  alias Zeroconf.Avahi.Server

  @impl GenServer
  def init(_arg) do
    Process.flag(:trap_exit, true)
    {:ok, %{worker: nil, abnormal_exit?: false, active_workers: 0}}
  end

  def ensure_server(launcher, opts) do
    GenServer.call(launcher, {:ensure_server, opts}, :infinity)
  end

  @impl GenServer
  def handle_call({:ensure_server, _opts}, _from, %{worker: worker} = state)
      when worker != nil do
    {:reply, {:ok, worker}, state}
  end

  def handle_call({:ensure_server, opts}, _from, state) do
    case GenServer.start_link(Server, opts) do
      {:ok, pid} ->
        {:reply, {:ok, pid}, %{state | worker: pid, active_workers: state.active_workers + 1}}

      other ->
        {:reply, other, state}
    end
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, :normal}, state) do
    {:noreply, %{state | worker: nil, active_workers: state.active_workers - 1}}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply,
     %{state | worker: nil, abnormal_exit?: true, active_workers: state.active_workers - 1}}
  end

  def handle_info(_other, state) do
    {:noreply, state}
  end
end

defmodule Zeroconf.Avahi.ServerLawReachClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.Avahi.Codec.Messages
  alias Zeroconf.Avahi.{Server, ServerLawDBus, ServerLawLauncher}

  @service_spec %{
    name: "App",
    type: "_http._tcp",
    port: 4000,
    domain: "local",
    txt: [],
    subtypes: []
  }

  @impl Lynx.Client
  def init(%{bus: bus, launcher: launcher}, _arg) do
    {:ok, server} =
      ServerLawLauncher.ensure_server(launcher,
        dbus: ServerLawDBus,
        dbus_opts: [bus: bus],
        call_timeout: :infinity,
        watch_daemon: false
      )

    %{bus: bus, server: server, outcome: :none}
  end

  @impl Lynx.Client
  def turn(%{bus: bus, server: server} = state) do
    # 1. Browse services: *Prepare -> add_match -> Start() emits initial ItemNew
    {:ok, b_id} = Server.browse_services(server, %{type: "_http._tcp"}, :infinity)

    :ok =
      receive do
        {:avahi_event, ^b_id, {:item_new, %{name: "Web"}}} -> :ok
      end

    # 2. Cancel returns :ok; second cancel returns {:error, :not_found}
    :ok = Server.cancel(server, b_id, :infinity)
    {:error, :not_found} = Server.cancel(server, b_id, :infinity)

    # 3. Late signal for cancelled object must not arrive (verified via FIFO barrier)
    :ok =
      ServerLawDBus.emit_signal(
        bus,
        "/Client0/Obj1",
        Messages.service_browser_interface(),
        "AllForNow",
        []
      )

    {:error, :not_found} = Server.cancel(server, 999, :infinity)

    outcome =
      receive do
        {:avahi_event, ^b_id, _} -> :failed
      after
        0 -> :ok
      end

    # 4. resolve_service_meta emits Found inside Start() and auto-frees
    {:ok, %{name: "Web", port: 8080}} =
      Server.resolve_service_meta(
        server,
        %{name: "Web", type: "_http._tcp", domain: "local", timeout: :infinity},
        :infinity
      )

    # 5. register_service establishes and cancels cleanly
    {:ok, reg_id, {:service, %{name: "App"}}} =
      Server.register_service(server, @service_spec, [timeout: :infinity], :infinity)

    :ok = Server.cancel(server, reg_id, :infinity)
    :ok = Server.stop(server, :infinity)

    {:stop, :normal, %{state | outcome: outcome}}
  end
end

defmodule Zeroconf.Avahi.ServerLawRollbackClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.Avahi.{Server, ServerLawDBus, ServerLawLauncher}

  @impl Lynx.Client
  def init(%{bus: bus, launcher: launcher}, _arg) do
    {:ok, server} =
      ServerLawLauncher.ensure_server(launcher,
        dbus: ServerLawDBus,
        dbus_opts: [bus: bus],
        call_timeout: :infinity,
        watch_daemon: false
      )

    %{bus: bus, server: server, outcome: :none}
  end

  @impl Lynx.Client
  def turn(%{bus: bus, server: server} = state) do
    choices do
      :fail_add_match ->
        :ok = ServerLawDBus.fail_next(bus, :add_match)
        {:error, :match_failed} = Server.browse_services(server, %{type: "_http._tcp"}, :infinity)
        :ok = Server.stop(server, :infinity)
        {:stop, :normal, %{state | outcome: :rollback_match_ok}}

      :fail_start ->
        :ok = ServerLawDBus.fail_next(bus, :start)

        {:error, {:dbus_error, {"org.freedesktop.Avahi.Failure", "start"}}} =
          Server.browse_services(server, %{type: "_http._tcp"}, :infinity)

        :ok = Server.stop(server, :infinity)
        {:stop, :normal, %{state | outcome: :rollback_start_ok}}
    end
  end
end

defmodule Zeroconf.Avahi.ServerLawCollisionClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.Avahi.{Server, ServerLawDBus, ServerLawLauncher}

  @service_spec %{
    name: "App",
    type: "_http._tcp",
    port: 4000,
    domain: "local",
    txt: [],
    subtypes: []
  }

  @impl Lynx.Client
  def init(%{bus: bus, launcher: launcher}, _arg) do
    {:ok, server} =
      ServerLawLauncher.ensure_server(launcher,
        dbus: ServerLawDBus,
        dbus_opts: [bus: bus],
        call_timeout: :infinity,
        watch_daemon: false
      )

    %{bus: bus, server: server, outcome: :none}
  end

  @impl Lynx.Client
  def turn(%{bus: bus, server: server} = state) do
    choices do
      :collision_no_rename ->
        :ok = ServerLawDBus.fail_next(bus, :collide_once)

        {:error, :collision} =
          Server.register_service(
            server,
            @service_spec,
            [auto_rename: false, timeout: :infinity],
            :infinity
          )

        :ok = Server.stop(server, :infinity)
        {:stop, :normal, %{state | outcome: :collision_freed}}

      :collision_auto_rename ->
        :ok = ServerLawDBus.fail_next(bus, :collide_once)

        {:ok, id, {:service, %{name: "App #2"}}} =
          Server.register_service(
            server,
            @service_spec,
            [auto_rename: true, timeout: :infinity],
            :infinity
          )

        :ok = Server.update_service_txt(server, id, [{"v", "2"}], :infinity)
        :ok = Server.cancel(server, id, :infinity)
        :ok = Server.stop(server, :infinity)
        {:stop, :normal, %{state | outcome: :renamed_ok}}
    end
  end
end

defmodule Zeroconf.Avahi.ServerLawConcurrentActor do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.Avahi.{Server, ServerLawDBus, ServerLawLauncher}

  @impl Lynx.Client
  def init(%{bus: bus, launcher: launcher}, _arg) do
    {:ok, server} =
      ServerLawLauncher.ensure_server(launcher,
        dbus: ServerLawDBus,
        dbus_opts: [bus: bus],
        call_timeout: :infinity,
        watch_daemon: false
      )

    %{server: server, phase: :open, active_id: nil, cancelled_id: nil}
  end

  @impl Lynx.Client
  def turn(%{phase: :open, server: server} = state) do
    choices do
      :browse ->
        case Server.browse_services(server, %{type: "_http._tcp"}, :infinity) do
          {:ok, id} -> {:ok, %{state | phase: :active, active_id: id}}
          {:error, :disconnected} -> finish_stop(state)
        end

      :watch_host ->
        case Server.watch_host(server, %{name: "web.local"}, :infinity) do
          {:ok, id} -> {:ok, %{state | phase: :active, active_id: id}}
          {:error, :disconnected} -> finish_stop(state)
        end
    end
  end

  def turn(%{phase: :active, server: server, active_id: id} = state) do
    drain_events(state.cancelled_id)

    choices do
      :cancel ->
        _res = Server.cancel(server, id, :infinity)
        drain_events(state.cancelled_id)
        {:error, :not_found} = Server.cancel(server, id, :infinity)
        {:ok, %{state | phase: :closing, active_id: nil, cancelled_id: id}}

      :stop_while_active ->
        # Stopping the server while handles are still active must Free() all of them
        finish_stop(state)
    end
  end

  def turn(%{phase: :closing, server: server, cancelled_id: cancelled_id} = state) do
    # FIFO barrier ensures any late signal sent after cancel has been processed
    {:error, :not_found} = Server.cancel(server, 999, :infinity)
    drain_events(cancelled_id)
    finish_stop(state)
  end

  defp finish_stop(%{server: server, cancelled_id: cancelled_id} = state) do
    :ok = Server.stop(server, :infinity)
    drain_events(cancelled_id)
    {:stop, :normal, %{state | phase: :done, active_id: nil}}
  end

  defp drain_events(cancelled_id) do
    receive do
      {:avahi_event, id, _event} when cancelled_id != nil and id === cancelled_id ->
        :erlang.error({:post_cancel_avahi_event, id})

      {:avahi_event, _id, _event} ->
        drain_events(cancelled_id)
    after
      0 -> :ok
    end
  end
end

defmodule Zeroconf.Avahi.ServerLawDaemonFailureClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.{Server, ServerLawDBus, ServerLawLauncher}

  @impl Lynx.Client
  def init(%{bus: bus, launcher: launcher}, _arg) do
    {:ok, server} =
      ServerLawLauncher.ensure_server(launcher,
        dbus: ServerLawDBus,
        dbus_opts: [bus: bus],
        sink: self(),
        call_timeout: :infinity,
        watch_daemon: true
      )

    %{bus: bus, server: server, outcome: :none}
  end

  @impl Lynx.Client
  def turn(%{bus: bus, server: server} = state) do
    {:ok, _b_id} = Server.browse_services(server, %{type: "_http._tcp"}, :infinity)

    :ok =
      ServerLawDBus.emit_signal(
        bus,
        Messages.server_path(),
        Messages.server2_interface(),
        "StateChanged",
        [Flags.server_failure(), "daemon failure"]
      )

    :ok =
      receive do
        {:avahi_disconnected, {:avahi_server_failure, "daemon failure"}} -> :ok
      end

    {:error, :disconnected} = Server.browse_services(server, %{type: "_http._tcp"}, :infinity)
    :ok = Server.stop(server, :infinity)
    {:stop, :normal, %{state | outcome: :daemon_failure_freed}}
  end
end

defmodule Zeroconf.Avahi.ServerLawConcurrentDriver do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.Avahi.Codec.Messages
  alias Zeroconf.Avahi.ServerLawDBus

  @impl Lynx.Client
  def init(%{bus: bus}, _arg) do
    %{bus: bus}
  end

  @impl Lynx.Client
  def turn(%{bus: bus} = state) do
    choices do
      :emit_signal ->
        :ok =
          ServerLawDBus.emit_signal(
            bus,
            "/Client0/Obj1",
            Messages.service_browser_interface(),
            "AllForNow",
            []
          )

        {:stop, :normal, state}

      :disconnect ->
        :ok = ServerLawDBus.disconnect(bus, :closed)
        {:stop, :normal, state}

      :noop ->
        {:stop, :normal, state}
    end
  end
end

defmodule Zeroconf.Avahi.ServerLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  @moduletag timeout: 300_000

  alias Zeroconf.Avahi.{
    Server,
    ServerLawCollisionClient,
    ServerLawConcurrentActor,
    ServerLawConcurrentDriver,
    ServerLawDaemonFailureClient,
    ServerLawDBus,
    ServerLawLauncher,
    ServerLawReachClient,
    ServerLawRollbackClient
  }

  @doc false
  def bus_invariant?(bus_state) do
    not bus_state.start_before_match? and
      not bus_state.add_before_match? and
      not bus_state.double_free? and
      not bus_state.double_remove_match? and
      bus_state.free_count <= bus_state.created_count
  end

  @doc false
  def settled_cleanly?(servers) do
    case servers do
      %{
        bus: [%{state: bus}],
        launcher: [%{state: launcher}]
      } ->
        not launcher.abnormal_exit? and
          launcher.active_workers == 0 and
          bus_invariant?(bus) and
          bus.objects == [] and
          bus.matches == [] and
          (bus.disconnected? or bus.free_count == bus.created_count)

      _other ->
        false
    end
  end

  laws "Server" do
    postlude "postlude/server"

    cutoff &:erlang.monotonic_time/1

    dynamic &ServerLawDBus.connect/1
    dynamic &ServerLawDBus.close/1
    dynamic &ServerLawDBus.call/3
    dynamic &ServerLawDBus.add_match/2
    dynamic &ServerLawDBus.remove_match/2
    dynamic &ServerLawDBus.handle_msg/2

    # Universally quantified Lean-kernel theorem (no `trust: :native`):
    # Cancelling any unknown handle_id on any Zeroconf.Avahi.Server state
    # returns `{:reply, {:error, :not_found}, state}` without mutating state
    # or invoking any D-Bus transport callback.
    law cancel_unknown_handle_returns_not_found_without_mutation(
          dbus,
          conn,
          sink,
          connected?,
          handles,
          by_match_ref,
          handle_order,
          caller,
          handle_id
        ),
        requires: is_map(handles) and not Map.has_key?(handles, handle_id),
        ensures:
          (
            state = %Server{
              dbus: dbus,
              conn: conn,
              sink: sink,
              connected?: connected?,
              handles: handles,
              by_match_ref: by_match_ref,
              handle_order: handle_order
            }

            Server.handle_call({:cancel, handle_id}, caller, state) ===
              {:reply, {:error, :not_found}, state}
          ),
        proof: ~LEAN"""
        exact ServerProofs.cancel_unknown_law dbus conn sink connected? handles by_match_ref handle_order caller handle_id requires
        """

    # Universally quantified Lean-kernel theorem (no `trust: :native`):
    # When `connected?: false`, any non-cancel call (e.g. browse_services)
    # returns `{:reply, {:error, :disconnected}, state}` without mutating state
    # or invoking any D-Bus transport callback.
    law disconnected_server_rejects_requests_without_mutation(
          dbus,
          sink,
          handles,
          by_match_ref,
          handle_order,
          params,
          caller
        ),
        ensures:
          (
            state = %Server{
              dbus: dbus,
              conn: nil,
              sink: sink,
              connected?: false,
              handles: handles,
              by_match_ref: by_match_ref,
              handle_order: handle_order
            }

            Server.handle_call({:browse_services, params}, caller, state) ===
              {:reply, {:error, :disconnected}, state}
          ),
        proof: ~LEAN"""
        exact ServerProofs.disconnected_rejects_law dbus sink handles by_match_ref handle_order params caller
        """

    # Reachability, strict *Prepare -> add_match -> Start() ordering, zero
    # dropped initial signals, idempotent cancel, post-cancel late signal
    # suppression, ServiceResolver auto-free, and clean teardown.
    server_law server_prepare_match_start_and_initial_signal_delivery,
      servers: [
        bus: {ServerLawDBus, [emit_on_start?: true]},
        launcher: {ServerLawLauncher, []}
      ],
      clients: [
        client: {ServerLawReachClient, nil}
      ],
      bound: [turns: 1, instances: 1],
      invariants: [
        bus: bus_invariant?(state),
        launcher: not state.abnormal_exit?
      ],
      ensures:
        match?([%{state: %{outcome: :ok}}], clients.client) and
          settled_cleanly?(servers) and
          match?([%{state: %{created_count: 3, free_count: 3}}], servers.bus),
      trust: :native,
      proof: ~LEAN"""
      avahi_server_check
      """

    # Rollback on failure during *Prepare -> add_match -> Start():
    # - add_match failure immediately calls Free() and never calls Start()
    # - Start() failure immediately removes the match rule and calls Free()
    server_law server_prepare_failure_rollback_never_leaks,
      servers: [
        bus: {ServerLawDBus, []},
        launcher: {ServerLawLauncher, []}
      ],
      clients: [
        client: {ServerLawRollbackClient, nil}
      ],
      bound: [turns: 1, instances: 1],
      invariants: [
        bus: bus_invariant?(state),
        launcher: not state.abnormal_exit?
      ],
      ensures:
        settled_cleanly?(servers) and
          match?([%{state: %{created_count: 1, free_count: 1}}], servers.bus),
      trust: :native,
      proof: ~LEAN"""
      avahi_server_check
      """

    # EntryGroup collision handling over live Zeroconf.Avahi.Server:
    # - auto_rename: false frees immediately on CollisionError
    # - auto_rename: true resets, renames, re-adds, commits, updates TXT, and frees on cancel
    server_law server_entry_group_collision_auto_rename_and_cleanup,
      servers: [
        bus: {ServerLawDBus, []},
        launcher: {ServerLawLauncher, []}
      ],
      clients: [
        client: {ServerLawCollisionClient, nil}
      ],
      bound: [turns: 1, instances: 1],
      invariants: [
        bus: bus_invariant?(state),
        launcher: not state.abnormal_exit?
      ],
      ensures:
        settled_cleanly?(servers) and
          match?([%{state: %{created_count: 1, free_count: 1}}], servers.bus),
      trust: :native,
      proof: ~LEAN"""
      avahi_server_check
      """

    # Server2.StateChanged(:failure) with watch_daemon: true frees every active
    # Avahi object, removes all match rules (including daemon watches), closes
    # D-Bus, notifies sink, and rejects subsequent requests with :disconnected.
    server_law server_daemon_failure_frees_active_handles_and_closes,
      servers: [
        bus: {ServerLawDBus, []},
        launcher: {ServerLawLauncher, []}
      ],
      clients: [
        client: {ServerLawDaemonFailureClient, nil}
      ],
      bound: [turns: 1, instances: 1],
      invariants: [
        bus: bus_invariant?(state),
        launcher: not state.abnormal_exit?
      ],
      ensures:
        match?([%{state: %{outcome: :daemon_failure_freed}}], clients.client) and
          settled_cleanly?(servers) and
          match?([%{state: %{created_count: 1, free_count: 1}}], servers.bus),
      trust: :native,
      proof: ~LEAN"""
      avahi_server_check
      """

    # Concurrent interleavings of browse_services / watch_host with cancel,
    # stop-while-active (terminate/2 Free cleanup), inbound signals, and
    # D-Bus disconnect. Proves zero Start()-before-match, zero double Free(),
    # zero double remove_match, zero post-cancel signal delivery, and zero
    # leaked objects/matches/workers.
    server_law server_concurrent_cancel_and_disconnect_cleanup,
      servers: [
        bus: {ServerLawDBus, []},
        launcher: {ServerLawLauncher, []}
      ],
      clients: [
        actor: {ServerLawConcurrentActor, nil},
        driver: {ServerLawConcurrentDriver, nil}
      ],
      bound: [turns: 3, instances: 1],
      invariants: [
        bus: bus_invariant?(state),
        launcher: not state.abnormal_exit?
      ],
      ensures:
        match?([%{state: %{phase: :done}}], clients.actor) and
          settled_cleanly?(servers),
      trust: :native,
      proof: ~LEAN"""
      avahi_server_check
      """
  end
end
