defmodule Zeroconf.Avahi.DBus.Rebus do
  @moduledoc """
  Layer 3 `Zeroconf.Avahi.DBus` transport adapter over `Rebus` on the Linux
  System D-Bus.

  Uses pure Elixir/OTP `Rebus` connections without enabling any NIFs, allowing
  clean compilation on both Linux and macOS.
  """

  @behaviour Zeroconf.Avahi.DBus

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec, Zeroconf.Avahi.DBus],
    exports: []

  alias Zeroconf.Avahi.Codec.Messages

  @dbus_service "org.freedesktop.DBus"
  @dbus_path "/org/freedesktop/DBus"
  @dbus_interface "org.freedesktop.DBus"
  @name_has_no_owner "org.freedesktop.DBus.Error.NameHasNoOwner"

  @default_match_timeout 5_000
  @infinity_call_timeout 60_000
  @match_rule_keys [:sender, :interface, :member, :path, :args]

  @type conn :: %{
          pid: pid(),
          mon_ref: reference(),
          match_timeout: non_neg_integer()
        }

  @impl Zeroconf.Avahi.DBus
  def connect(opts \\ []) when is_list(opts) do
    address = Keyword.get(opts, :address, :system)
    match_timeout = normalize_timeout(Keyword.get(opts, :match_timeout, @default_match_timeout))

    connect_opts =
      opts
      |> Keyword.drop([:address, :match_timeout])
      |> Keyword.put_new(:owner, self())

    case Rebus.connect(address, connect_opts) do
      {:ok, pid} ->
        mon_ref = Process.monitor(pid)
        {:ok, %{pid: pid, mon_ref: mon_ref, match_timeout: match_timeout}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl Zeroconf.Avahi.DBus
  def close(%{pid: pid, mon_ref: mon_ref}) do
    Process.demonitor(mon_ref, [:flush])
    _ = Rebus.close(pid)
    :ok
  end

  @impl Zeroconf.Avahi.DBus
  def call(%{pid: pid}, method_call, timeout) when is_map(method_call) do
    ms = normalize_timeout(timeout)

    with {:ok, message} <- build_method_call(method_call) do
      case Rebus.call(pid, message, ms) do
        {:ok, %Rebus.Message{type: :method_return, body: body}} ->
          {:ok, body}

        {:error, {:dbus_error, %Rebus.Message{header_fields: headers, body: body}}} ->
          {:error, format_dbus_error(headers, body)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl Zeroconf.Avahi.DBus
  def start_call(%{pid: pid}, method_call, timeout, token) when is_map(method_call) do
    ms = normalize_timeout(timeout)
    caller = self()

    with {:ok, message} <- build_method_call(method_call) do
      worker =
        spawn(fn ->
          reply =
            try do
              case Rebus.call(pid, message, ms) do
                {:ok, %Rebus.Message{type: :method_return, body: body}} ->
                  {:ok, body}

                {:error, {:dbus_error, %Rebus.Message{header_fields: headers, body: body}}} ->
                  {:error, format_dbus_error(headers, body)}

                {:error, reason} ->
                  {:error, reason}
              end
            catch
              :exit, _reason -> {:error, :disconnected}
            end

          send(caller, {:rebus_call_reply, token, reply})
        end)

      {:ok, worker}
    end
  end

  @impl Zeroconf.Avahi.DBus
  def cancel_call(_conn, worker) when is_pid(worker) do
    Process.exit(worker, :kill)
    :ok
  end

  def cancel_call(_conn, _other), do: :ok

  @impl Zeroconf.Avahi.DBus
  def add_match(%{pid: pid, match_timeout: timeout}, rule_map) when is_map(rule_map) do
    ms = normalize_timeout(timeout)
    deadline = System.monotonic_time(:millisecond) + ms

    with {:ok, resolved_rule} <- resolve_rule_sender(pid, rule_map, ms),
         {:ok, rule} <- Rebus.MatchRule.new(map_to_rule_opts(resolved_rule)),
         {:ok, remaining} <- remaining_budget(deadline, ms) do
      Rebus.add_match(pid, rule, remaining)
    end
  end

  @impl Zeroconf.Avahi.DBus
  def remove_match(%{pid: pid, match_timeout: timeout}, match_ref) do
    Rebus.remove_match(pid, match_ref, normalize_timeout(timeout))
  end

  @impl Zeroconf.Avahi.DBus
  def handle_msg(%{pid: pid, mon_ref: mon_ref}, {:DOWN, mon_ref, :process, pid, reason}) do
    {:disconnected, reason}
  end

  def handle_msg(%{pid: pid}, {:rebus_match_uncertain, pid, _ref, _rule}) do
    {:disconnected, :match_rule_uncertain}
  end

  def handle_msg(
        _conn,
        {ref, %Rebus.Message{type: :signal, header_fields: headers, body: body}}
      )
      when is_reference(ref) do
    {:signal, ref,
     %{
       path: Map.get(headers, :path, ""),
       interface: Map.get(headers, :interface, ""),
       member: Map.get(headers, :member, ""),
       body: body
     }}
  end

  def handle_msg(_conn, {:rebus_call_reply, token, result}) do
    {:call_reply, token, result}
  end

  def handle_msg(_conn, _msg), do: :ignore

  # ---------------------------------------------------------------------------
  # Internal helpers (exposed @doc false for unit testing)
  # ---------------------------------------------------------------------------

  @doc false
  @spec build_method_call(map()) :: {:ok, Rebus.Message.t()} | {:error, term()}
  def build_method_call(%{
        destination: destination,
        path: path,
        interface: interface,
        member: member,
        signature: "",
        args: []
      }) do
    Rebus.Message.new(:method_call,
      destination: destination,
      path: path,
      interface: interface,
      member: member
    )
  end

  def build_method_call(%{
        destination: destination,
        path: path,
        interface: interface,
        member: member,
        signature: signature,
        args: args
      }) do
    Rebus.Message.new(:method_call,
      destination: destination,
      path: path,
      interface: interface,
      member: member,
      signature: signature,
      body: args
    )
  end

  @doc false
  @spec resolve_rule_sender(
          pid(),
          map(),
          non_neg_integer(),
          (Rebus.Message.t(), non_neg_integer() -> term()) | nil
        ) ::
          {:ok, map()} | {:error, term()}
  def resolve_rule_sender(pid, rule_map, timeout, caller \\ nil) do
    case Map.fetch(rule_map, :sender) do
      {:ok, sender} when is_binary(sender) ->
        maybe_resolve_well_known_sender(pid, rule_map, sender, timeout, caller)

      _other ->
        {:ok, rule_map}
    end
  end

  defp maybe_resolve_well_known_sender(pid, rule_map, sender, timeout, caller) do
    if well_known_external_sender?(sender) do
      ctx = %{
        pid: pid,
        rule_map: rule_map,
        sender: sender,
        deadline: System.monotonic_time(:millisecond) + timeout,
        initial_timeout: timeout,
        caller: caller
      }

      call_get_name_owner(ctx, timeout, true)
    else
      {:ok, rule_map}
    end
  end

  defp well_known_external_sender?(sender) do
    sender != @dbus_service and not String.starts_with?(sender, ":")
  end

  # Synchronously resolve a well-known sender (such as `org.freedesktop.Avahi`)
  # to its unique bus name (`:1.x`) before calling `Rebus.add_match/3`.
  # Avahi emits per-object signals as directed (unicast) D-Bus signals; Rebus
  # resolves well-known senders asynchronously after `add_match/3` returns,
  # which would drop initial directed signals emitted during `Start()` / `Commit()`.
  # Using the unique bus name matches synchronously in `Rebus.MatchRule`.
  #
  # When `GetNameOwner` returns `NameHasNoOwner` for a non-`Server2` Avahi rule
  # (e.g., the connection-scoped `ServiceResolver` watch installed before the
  # first `ServiceResolverPrepare`), bus-activate `avahi-daemon` via
  # `Server2.GetState` and retry `GetNameOwner` once so directed-signal rules
  # never fall back to a well-known sender.
  defp call_get_name_owner(ctx, call_timeout, allow_activate?) do
    with {:ok, msg} <-
           Rebus.Message.new(:method_call,
             destination: @dbus_service,
             path: @dbus_path,
             interface: @dbus_interface,
             member: "GetNameOwner",
             signature: "s",
             body: [ctx.sender]
           ) do
      ctx
      |> invoke_call(msg, call_timeout)
      |> handle_name_owner_reply(ctx, allow_activate?)
    end
  end

  defp invoke_call(%{caller: caller}, msg, timeout) when is_function(caller, 2) do
    caller.(msg, timeout)
  end

  defp invoke_call(%{pid: pid}, msg, timeout) do
    Rebus.call(pid, msg, timeout)
  end

  defp handle_name_owner_reply(
         {:ok,
          %Rebus.Message{type: :method_return, body: [<<":", rest::binary>> = unique_owner]}},
         %{rule_map: rule_map},
         _allow_activate?
       )
       when byte_size(rest) > 0 do
    {:ok, Map.put(rule_map, :sender, unique_owner)}
  end

  defp handle_name_owner_reply(
         {:error,
          {:dbus_error,
           %Rebus.Message{header_fields: %{error_name: @name_has_no_owner} = headers, body: body}}},
         ctx,
         allow_activate?
       ) do
    handle_name_has_no_owner(ctx, allow_activate?, headers, body)
  end

  defp handle_name_owner_reply(
         {:error, {:dbus_error, %Rebus.Message{header_fields: headers, body: body}}},
         _ctx,
         _allow_activate?
       ) do
    {:error, format_dbus_error(headers, body)}
  end

  defp handle_name_owner_reply({:error, reason}, _ctx, _allow_activate?), do: {:error, reason}

  defp handle_name_owner_reply(_unexpected, _ctx, _allow_activate?),
    do: {:error, :invalid_bus_reply}

  defp handle_name_has_no_owner(%{rule_map: rule_map} = ctx, allow_activate?, headers, body) do
    cond do
      pre_activation_broadcast_watch?(rule_map) ->
        # Only reachable before bus activation for `Server2` broadcast watches
        # installed in `init/1`. Never keep a well-known sender on directed-signal
        # interfaces such as `ServiceResolver`.
        {:ok, rule_map}

      allow_activate? and ctx.sender == Messages.destination() ->
        activate_and_retry_name_owner(ctx)

      true ->
        {:error, format_dbus_error(headers, body)}
    end
  end

  defp pre_activation_broadcast_watch?(rule_map) do
    Map.get(rule_map, :interface) == Messages.server2_interface()
  end

  defp activate_and_retry_name_owner(ctx) do
    with {:ok, activate_ms} <- remaining_budget(ctx.deadline, ctx.initial_timeout),
         :ok <- activate_avahi(ctx, activate_ms),
         {:ok, retry_ms} <- remaining_budget(ctx.deadline, ctx.initial_timeout) do
      call_get_name_owner(ctx, retry_ms, false)
    end
  end

  defp activate_avahi(ctx, timeout) do
    with {:ok, msg} <-
           Rebus.Message.new(:method_call,
             destination: Messages.destination(),
             path: Messages.server_path(),
             interface: Messages.server2_interface(),
             member: "GetState"
           ) do
      case invoke_call(ctx, msg, timeout) do
        {:ok, %Rebus.Message{type: :method_return}} ->
          :ok

        {:error, {:dbus_error, %Rebus.Message{header_fields: headers, body: body}}} ->
          {:error, format_dbus_error(headers, body)}

        {:error, reason} ->
          {:error, reason}

        _unexpected ->
          {:error, :invalid_bus_reply}
      end
    end
  end

  defp remaining_budget(_deadline, 0), do: {:ok, 0}

  defp remaining_budget(deadline, _initial) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining > 0, do: {:ok, remaining}, else: {:error, :timeout}
  end

  defp map_to_rule_opts(rule_map) do
    Enum.reduce(@match_rule_keys, [], fn key, acc ->
      case Map.fetch(rule_map, key) do
        {:ok, value} -> [{key, value} | acc]
        :error -> acc
      end
    end)
  end

  defp format_dbus_error(headers, body) do
    error_name = Map.get(headers, :error_name, "org.freedesktop.DBus.Error.Failed")
    {:dbus_error, {error_name, extract_error_detail(body)}}
  end

  defp normalize_timeout(:infinity), do: @infinity_call_timeout
  defp normalize_timeout(ms) when is_integer(ms) and ms >= 0, do: ms
  defp normalize_timeout(_other), do: @default_match_timeout

  defp extract_error_detail([detail | _rest]) when is_binary(detail), do: detail
  defp extract_error_detail(_body), do: ""
end
