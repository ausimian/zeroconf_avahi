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
  @spec resolve_rule_sender(pid(), map(), non_neg_integer(), (Rebus.Message.t(),
                                                              non_neg_integer() ->
                                                                term())) ::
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
      call_get_name_owner(pid, rule_map, sender, timeout, caller)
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
  defp call_get_name_owner(pid, rule_map, sender, timeout, caller) do
    with {:ok, msg} <-
           Rebus.Message.new(:method_call,
             destination: @dbus_service,
             path: @dbus_path,
             interface: @dbus_interface,
             member: "GetNameOwner",
             signature: "s",
             body: [sender]
           ) do
      reply =
        if is_function(caller, 2),
          do: caller.(msg, timeout),
          else: Rebus.call(pid, msg, timeout)

      handle_name_owner_reply(reply, rule_map)
    end
  end

  defp handle_name_owner_reply(
         {:ok, %Rebus.Message{type: :method_return, body: [unique_owner]}},
         rule_map
       )
       when is_binary(unique_owner) and byte_size(unique_owner) > 0 do
    {:ok, Map.put(rule_map, :sender, unique_owner)}
  end

  defp handle_name_owner_reply(
         {:error,
          {:dbus_error, %Rebus.Message{header_fields: %{error_name: @name_has_no_owner}}}},
         rule_map
       ) do
    # Only reachable before bus activation (e.g. `Server2.StateChanged` watch in
    # `init/1`). Keep the well-known sender for broadcast daemon signals.
    {:ok, rule_map}
  end

  defp handle_name_owner_reply(
         {:error, {:dbus_error, %Rebus.Message{header_fields: headers, body: body}}},
         _rule_map
       ) do
    {:error, format_dbus_error(headers, body)}
  end

  defp handle_name_owner_reply({:error, reason}, _rule_map), do: {:error, reason}
  defp handle_name_owner_reply(_unexpected, _rule_map), do: {:error, :invalid_bus_reply}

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
