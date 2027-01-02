defmodule Zeroconf.Avahi.DBus do
  @moduledoc """
  Behaviour seam wrapping System D-Bus transport operations for injection into
  Layer 2 (`Zeroconf.Avahi.Server`).

  Production runtime uses `Zeroconf.Avahi.DBus.Rebus`. ExUnit tests and Lynx
  `server_law` suites inject deterministic fake implementations via `dynamic`
  registration without `cutoff`.
  """

  # Covers only the `Zeroconf.Avahi.DBus` behaviour seam. Concrete Layer 3
  # adapters (`Zeroconf.Avahi.DBus.Rebus`) declare their own `top_level?: true`
  # boundary so they remain outside this lower behaviour boundary.
  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec, Zeroconf.Avahi.Machine],
    exports: []

  alias Zeroconf.Avahi.Codec.Messages

  @typedoc "Opaque D-Bus connection handle returned by `c:connect/1`."
  @type conn :: term()

  @typedoc "Opaque match-rule subscription reference returned by `c:add_match/2`."
  @type match_ref :: term()

  @typedoc "Opaque in-flight asynchronous method call reference returned by `c:start_call/4`."
  @type call_ref :: term()

  @typedoc """
  Structured D-Bus signal match rule criteria.

  Keys correspond directly to `Rebus.MatchRule.new/1` options without coupling
  Layer 2 to `Rebus` structs.
  """
  @type match_rule :: %{
          optional(:sender) => String.t(),
          optional(:interface) => String.t(),
          optional(:member) => String.t(),
          optional(:path) => String.t(),
          optional(:args) => %{non_neg_integer() => String.t()}
        }

  @typedoc "Decoded inbound D-Bus signal header metadata and body arguments."
  @type signal :: %{
          path: String.t(),
          interface: String.t(),
          member: String.t(),
          body: [term()]
        }

  @typedoc "Structured D-Bus error reply `{error_name, detail}`."
  @type dbus_error :: {error_name :: String.t(), detail :: String.t()}

  @typedoc "Error returned by `c:call/3`."
  @type call_error :: {:dbus_error, dbus_error()} | :disconnected | :timeout | term()

  @typedoc "Result of classifying an inbound process message with `c:handle_msg/2`."
  @type message_event ::
          {:signal, match_ref(), signal()}
          | {:call_reply, token :: term(), {:ok, [term()]} | {:error, call_error()}}
          | {:disconnected, reason :: term()}
          | :ignore

  @doc """
  Connects to the D-Bus endpoint and binds monitoring/ownership to the calling
  process.
  """
  @callback connect(opts :: keyword()) :: {:ok, conn()} | {:error, term()}

  @doc """
  Closes the D-Bus connection and releases any local monitor resources.
  """
  @callback close(conn()) :: :ok

  @doc """
  Invokes a D-Bus method call built by `Zeroconf.Avahi.Codec.Messages` and
  returns the reply body arguments.
  """
  @callback call(conn(), Messages.method_call(), timeout()) ::
              {:ok, [term()]} | {:error, call_error()}

  @doc """
  Installs a D-Bus signal match rule for the calling process.
  """
  @callback add_match(conn(), match_rule()) :: {:ok, match_ref()} | {:error, term()}

  @doc """
  Removes a previously installed D-Bus signal match rule.
  """
  @callback remove_match(conn(), match_ref()) :: :ok | {:error, term()}

  @doc """
  Classifies an inbound process message delivered to the connection owner as a
  subscribed signal, an asynchronous call reply, a fatal disconnect, or an
  unrelated message (`:ignore`).
  """
  @callback handle_msg(conn(), msg :: term()) :: message_event()

  @doc """
  Optional callback starting an asynchronous D-Bus method call without blocking
  the calling process.

  When the call completes, the transport delivers a message to the calling
  process that `c:handle_msg/2` classifies as `{:call_reply, token, result}`.
  """
  @callback start_call(conn(), Messages.method_call(), timeout(), token :: term()) ::
              {:ok, call_ref()} | {:error, term()}

  @doc """
  Optional callback cancelling an in-flight asynchronous D-Bus method call
  previously started with `c:start_call/4`.
  """
  @callback cancel_call(conn(), call_ref()) :: :ok

  @optional_callbacks start_call: 4, cancel_call: 2
end
