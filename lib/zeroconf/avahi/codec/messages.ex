defmodule Zeroconf.Avahi.Codec.Messages do
  @moduledoc """
  Pure D-Bus method call builders and reply/signal parsers for `avahi-daemon`.

  All method and signal signatures match Avahi's upstream D-Bus introspection
  XML (`org.freedesktop.Avahi.Server.xml`, `EntryGroup.xml`,
  `ServiceBrowser.xml`, `ServiceTypeBrowser.xml`, `DomainBrowser.xml`,
  `RecordBrowser.xml`, `ServiceResolver.xml`, `HostNameResolver.xml`).

  Argument lists are formatted directly for `Rebus.Message.new(:method_call, ...)`
  without depending on `Rebus` at Layer 1:
  - D-Bus `ay` (byte array, e.g. DNS `rdata`) is encoded as `[0..255]`.
  - D-Bus `aay` (array of byte arrays, e.g. TXT entries) is encoded as `[[0..255]]`.

  Signal and reply decoders are total: malformed or unexpected payloads never
  raise and always return `{:error, reason}`.
  """

  import Bitwise, only: [bor: 2]

  alias Zeroconf.Avahi.Codec.Flags

  @destination "org.freedesktop.Avahi"
  @server_path "/"

  @server_interface "org.freedesktop.Avahi.Server"
  @server2_interface "org.freedesktop.Avahi.Server2"
  @entry_group_interface "org.freedesktop.Avahi.EntryGroup"
  @service_browser_interface "org.freedesktop.Avahi.ServiceBrowser"
  @service_type_browser_interface "org.freedesktop.Avahi.ServiceTypeBrowser"
  @domain_browser_interface "org.freedesktop.Avahi.DomainBrowser"
  @record_browser_interface "org.freedesktop.Avahi.RecordBrowser"
  @service_resolver_interface "org.freedesktop.Avahi.ServiceResolver"
  @host_name_resolver_interface "org.freedesktop.Avahi.HostNameResolver"
  @collision_error "org.freedesktop.Avahi.CollisionError"

  @max_i32 2_147_483_647
  @max_u16 65_535
  @max_u32 4_294_967_295

  @type method_call :: %{
          destination: String.t(),
          path: String.t(),
          interface: String.t(),
          member: String.t(),
          signature: String.t(),
          args: [term()]
        }

  @type txt_input :: binary() | {binary(), binary()}

  @type add_service_params :: %{
          required(:name) => String.t(),
          required(:type) => String.t(),
          required(:port) => 0..65_535,
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer(),
          optional(:domain) => String.t() | nil,
          optional(:host) => String.t() | nil,
          optional(:txt) => [txt_input()],
          optional(:subtypes) => [String.t()]
        }

  @type add_service_subtype_params :: %{
          required(:name) => String.t(),
          required(:type) => String.t(),
          required(:subtype) => String.t(),
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer(),
          optional(:domain) => String.t() | nil
        }

  @type update_service_txt_params :: %{
          required(:name) => String.t(),
          required(:type) => String.t(),
          required(:txt) => [txt_input()],
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer(),
          optional(:domain) => String.t() | nil
        }

  @type add_address_params :: %{
          required(:name) => String.t(),
          required(:address) => String.t(),
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer()
        }

  @type add_record_params :: %{
          required(:name) => String.t(),
          required(:class) => 0..65_535,
          required(:type) => 0..65_535,
          required(:ttl) => non_neg_integer(),
          required(:rdata) => binary() | [byte()],
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer()
        }

  @type decoded_signal ::
          {:state_changed, Flags.entry_group_state(), String.t()}
          | {:server_state_changed, Flags.server_state(), String.t()}
          | {:item_new, map()}
          | {:item_remove, map()}
          | :all_for_now
          | :cache_exhausted
          | {:found, map()}
          | {:failure, String.t()}

  @type signal_error :: :unknown_signal | :malformed_signal

  # ---------------------------------------------------------------------------
  # D-Bus destination, path & interface constants
  # ---------------------------------------------------------------------------

  @doc "Avahi D-Bus well-known bus name (`org.freedesktop.Avahi`)."
  @spec destination() :: String.t()
  def destination, do: @destination

  @doc "Avahi server root object path (`/`)."
  @spec server_path() :: String.t()
  def server_path, do: @server_path

  @doc "`org.freedesktop.Avahi.Server2` interface name."
  @spec server2_interface() :: String.t()
  def server2_interface, do: @server2_interface

  @doc "`org.freedesktop.Avahi.EntryGroup` interface name."
  @spec entry_group_interface() :: String.t()
  def entry_group_interface, do: @entry_group_interface

  @doc "`org.freedesktop.Avahi.ServiceBrowser` interface name."
  @spec service_browser_interface() :: String.t()
  def service_browser_interface, do: @service_browser_interface

  @doc "`org.freedesktop.Avahi.ServiceTypeBrowser` interface name."
  @spec service_type_browser_interface() :: String.t()
  def service_type_browser_interface, do: @service_type_browser_interface

  @doc "`org.freedesktop.Avahi.DomainBrowser` interface name."
  @spec domain_browser_interface() :: String.t()
  def domain_browser_interface, do: @domain_browser_interface

  @doc "`org.freedesktop.Avahi.RecordBrowser` interface name."
  @spec record_browser_interface() :: String.t()
  def record_browser_interface, do: @record_browser_interface

  @doc "`org.freedesktop.Avahi.ServiceResolver` interface name."
  @spec service_resolver_interface() :: String.t()
  def service_resolver_interface, do: @service_resolver_interface

  @doc "`org.freedesktop.Avahi.HostNameResolver` interface name."
  @spec host_name_resolver_interface() :: String.t()
  def host_name_resolver_interface, do: @host_name_resolver_interface

  @doc "Avahi D-Bus collision error name (`org.freedesktop.Avahi.CollisionError`)."
  @spec collision_error() :: String.t()
  def collision_error, do: @collision_error

  @doc """
  Returns `true` when `reason` represents an Avahi collision error (either the
  normalized `:collision` atom, `"org.freedesktop.Avahi.CollisionError"`, or a
  `{"org.freedesktop.Avahi.CollisionError", detail}` tuple).
  """
  @spec collision_error?(term()) :: boolean()
  def collision_error?(:collision), do: true
  def collision_error?(name) when is_binary(name), do: name === @collision_error
  def collision_error?({name, _detail}) when is_binary(name), do: name === @collision_error
  def collision_error?(_), do: false

  # ---------------------------------------------------------------------------
  # Server2 method call builders
  # ---------------------------------------------------------------------------

  @doc "Builds `org.freedesktop.Avahi.Server2.EntryGroupNew()`."
  @spec entry_group_new() :: method_call()
  def entry_group_new do
    call(@server_path, @server2_interface, "EntryGroupNew", "", [])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.ServiceBrowserPrepare(iissu)`."
  @spec service_browser_prepare(integer(), integer(), String.t(), String.t(), non_neg_integer()) ::
          method_call()
  def service_browser_prepare(interface, protocol, type, domain, flags \\ 0) do
    call(@server_path, @server2_interface, "ServiceBrowserPrepare", "iissu", [
      interface,
      protocol,
      type,
      domain || "",
      flags
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.ServiceTypeBrowserPrepare(iisu)`."
  @spec service_type_browser_prepare(integer(), integer(), String.t(), non_neg_integer()) ::
          method_call()
  def service_type_browser_prepare(interface, protocol, domain, flags \\ 0) do
    call(@server_path, @server2_interface, "ServiceTypeBrowserPrepare", "iisu", [
      interface,
      protocol,
      domain || "",
      flags
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.DomainBrowserPrepare(iisiu)`."
  @spec domain_browser_prepare(integer(), integer(), String.t(), integer(), non_neg_integer()) ::
          method_call()
  def domain_browser_prepare(interface, protocol, domain, btype, flags \\ 0) do
    call(@server_path, @server2_interface, "DomainBrowserPrepare", "iisiu", [
      interface,
      protocol,
      domain || "",
      btype,
      flags
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.ServiceResolverPrepare(iisssiu)`."
  @spec service_resolver_prepare(
          integer(),
          integer(),
          String.t(),
          String.t(),
          String.t(),
          integer(),
          non_neg_integer()
        ) :: method_call()
  def service_resolver_prepare(interface, protocol, name, type, domain, aprotocol, flags \\ 0) do
    call(@server_path, @server2_interface, "ServiceResolverPrepare", "iisssiu", [
      interface,
      protocol,
      name,
      type,
      domain || "",
      aprotocol,
      flags
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.HostNameResolverPrepare(iisiu)`."
  @spec host_name_resolver_prepare(integer(), integer(), String.t(), integer(), non_neg_integer()) ::
          method_call()
  def host_name_resolver_prepare(interface, protocol, name, aprotocol, flags \\ 0) do
    call(@server_path, @server2_interface, "HostNameResolverPrepare", "iisiu", [
      interface,
      protocol,
      name,
      aprotocol,
      flags
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.RecordBrowserPrepare(iisqqu)`."
  @spec record_browser_prepare(
          integer(),
          integer(),
          String.t(),
          0..65_535,
          0..65_535,
          non_neg_integer()
        ) :: method_call()
  def record_browser_prepare(interface, protocol, name, clazz, type, flags \\ 0) do
    call(@server_path, @server2_interface, "RecordBrowserPrepare", "iisqqu", [
      interface,
      protocol,
      name,
      clazz,
      type,
      flags
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.GetAlternativeServiceName(s)`."
  @spec get_alternative_service_name(String.t()) :: method_call()
  def get_alternative_service_name(name) do
    call(@server_path, @server2_interface, "GetAlternativeServiceName", "s", [name])
  end

  @doc "Builds `org.freedesktop.Avahi.Server2.ResolveAddress(iisu)`."
  @spec resolve_address(integer(), integer(), String.t(), non_neg_integer()) :: method_call()
  def resolve_address(interface, protocol, address, flags \\ 0) do
    call(@server_path, @server2_interface, "ResolveAddress", "iisu", [
      interface,
      protocol,
      address,
      flags
    ])
  end

  # ---------------------------------------------------------------------------
  # EntryGroup method call builders
  # ---------------------------------------------------------------------------

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.AddService(iiussssqaay)`."
  @spec add_service(String.t(), add_service_params()) :: method_call()
  def add_service(path, params) when is_map(params) do
    call(path, @entry_group_interface, "AddService", "iiussssqaay", [
      Map.get(params, :interface, Flags.if_unspec()),
      Map.get(params, :protocol, Flags.proto_unspec()),
      Map.get(params, :flags, 0),
      Map.fetch!(params, :name),
      Map.fetch!(params, :type),
      Map.get(params, :domain) || "",
      Map.get(params, :host) || "",
      Map.fetch!(params, :port),
      encode_txt(Map.get(params, :txt, []))
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.AddServiceSubtype(iiussss)`."
  @spec add_service_subtype(String.t(), add_service_subtype_params()) :: method_call()
  def add_service_subtype(path, params) when is_map(params) do
    call(path, @entry_group_interface, "AddServiceSubtype", "iiussss", [
      Map.get(params, :interface, Flags.if_unspec()),
      Map.get(params, :protocol, Flags.proto_unspec()),
      Map.get(params, :flags, 0),
      Map.fetch!(params, :name),
      Map.fetch!(params, :type),
      Map.get(params, :domain) || "",
      Map.fetch!(params, :subtype)
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.UpdateServiceTxt(iiusssaay)`."
  @spec update_service_txt(String.t(), update_service_txt_params()) :: method_call()
  def update_service_txt(path, params) when is_map(params) do
    call(path, @entry_group_interface, "UpdateServiceTxt", "iiusssaay", [
      Map.get(params, :interface, Flags.if_unspec()),
      Map.get(params, :protocol, Flags.proto_unspec()),
      Map.get(params, :flags, 0),
      Map.fetch!(params, :name),
      Map.fetch!(params, :type),
      Map.get(params, :domain) || "",
      encode_txt(Map.fetch!(params, :txt))
    ])
  end

  @doc """
  Builds `org.freedesktop.Avahi.EntryGroup.AddAddress(iiuss)`.

  Always forces `AVAHI_PUBLISH_NO_REVERSE` (`16`) into `flags` so host alias
  registrations never overwrite reverse PTR records.
  """
  @spec add_address(String.t(), add_address_params()) :: method_call()
  def add_address(path, params) when is_map(params) do
    safe_flags = bor(Map.get(params, :flags, 0), Flags.publish_no_reverse())

    call(path, @entry_group_interface, "AddAddress", "iiuss", [
      Map.get(params, :interface, Flags.if_unspec()),
      Map.get(params, :protocol, Flags.proto_unspec()),
      safe_flags,
      Map.fetch!(params, :name),
      Map.fetch!(params, :address)
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.AddRecord(iiusqquay)`."
  @spec add_record(String.t(), add_record_params()) :: method_call()
  def add_record(path, params) when is_map(params) do
    rdata = Map.fetch!(params, :rdata)
    encoded_rdata = if is_binary(rdata), do: binary_to_bytes(rdata), else: rdata

    call(path, @entry_group_interface, "AddRecord", "iiusqquay", [
      Map.get(params, :interface, Flags.if_unspec()),
      Map.get(params, :protocol, Flags.proto_unspec()),
      Map.get(params, :flags, Flags.publish_unique()),
      Map.fetch!(params, :name),
      Map.fetch!(params, :class),
      Map.fetch!(params, :type),
      Map.fetch!(params, :ttl),
      encoded_rdata
    ])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.Commit()`."
  @spec entry_group_commit(String.t()) :: method_call()
  def entry_group_commit(path) do
    call(path, @entry_group_interface, "Commit", "", [])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.Reset()`."
  @spec entry_group_reset(String.t()) :: method_call()
  def entry_group_reset(path) do
    call(path, @entry_group_interface, "Reset", "", [])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.Free()`."
  @spec entry_group_free(String.t()) :: method_call()
  def entry_group_free(path) do
    call(path, @entry_group_interface, "Free", "", [])
  end

  @doc "Builds `org.freedesktop.Avahi.EntryGroup.GetState()`."
  @spec entry_group_get_state(String.t()) :: method_call()
  def entry_group_get_state(path) do
    call(path, @entry_group_interface, "GetState", "", [])
  end

  # ---------------------------------------------------------------------------
  # Browser & Resolver lifecycle call builders
  # ---------------------------------------------------------------------------

  @doc "Builds `Start()` for any Avahi browser or resolver object."
  @spec start(String.t(), String.t()) :: method_call()
  def start(interface, path) do
    call(path, interface, "Start", "", [])
  end

  @doc "Builds `Free()` for any Avahi browser, resolver, or entry group object."
  @spec free(String.t(), String.t()) :: method_call()
  def free(interface, path) do
    call(path, interface, "Free", "", [])
  end

  # ---------------------------------------------------------------------------
  # Method reply decoders (total)
  # ---------------------------------------------------------------------------

  @doc "Decodes a single-object-path D-Bus reply body `[path]`."
  @spec decode_object_path_reply(term()) :: {:ok, String.t()} | {:error, :malformed_reply}
  def decode_object_path_reply([path]) when is_binary(path) and byte_size(path) > 0 do
    {:ok, path}
  end

  def decode_object_path_reply(_), do: {:error, :malformed_reply}

  @doc "Decodes a `GetAlternativeServiceName` D-Bus reply body `[name]`."
  @spec decode_alternative_service_name_reply(term()) ::
          {:ok, String.t()} | {:error, :malformed_reply}
  def decode_alternative_service_name_reply([name])
      when is_binary(name) and byte_size(name) > 0 do
    {:ok, name}
  end

  def decode_alternative_service_name_reply(_), do: {:error, :malformed_reply}

  @doc "Decodes an `EntryGroup.GetState` D-Bus reply body `[state]`."
  @spec decode_entry_group_state_reply(term()) ::
          {:ok, Flags.entry_group_state()} | {:error, :malformed_reply}
  def decode_entry_group_state_reply([state]) do
    case Flags.decode_entry_group_state(state) do
      {:ok, atom} -> {:ok, atom}
      {:error, _} -> {:error, :malformed_reply}
    end
  end

  def decode_entry_group_state_reply(_), do: {:error, :malformed_reply}

  @doc "Decodes a `Server2.ResolveAddress` D-Bus reply body `[i, i, i, s, s, u]`."
  @spec decode_resolve_address_reply(term()) :: {:ok, map()} | {:error, :malformed_reply}
  def decode_resolve_address_reply([interface, protocol, aprotocol, address, name, flags]) do
    if valid_if_proto_flags?(interface, protocol, flags) and valid_protocol?(aprotocol) and
         is_binary(address) and is_binary(name) do
      {:ok,
       %{
         interface: interface,
         protocol: protocol,
         aprotocol: aprotocol,
         address: address,
         name: name,
         flags: flags
       }}
    else
      {:error, :malformed_reply}
    end
  end

  def decode_resolve_address_reply(_), do: {:error, :malformed_reply}

  # ---------------------------------------------------------------------------
  # Total signal decoder
  # ---------------------------------------------------------------------------

  @doc """
  Decodes an Avahi D-Bus signal `(interface, member, body)` into a tagged
  event tuple.

  Total over arbitrary inputs: malformed bodies return
  `{:error, :malformed_signal}` and unrecognized interface/member pairs return
  `{:error, :unknown_signal}`. Never raises.
  """
  @spec decode_signal(term(), term(), term()) ::
          {:ok, decoded_signal()} | {:error, signal_error()}
  def decode_signal(interface, member, body) do
    cond do
      interface === @entry_group_interface ->
        decode_entry_group_signal(member, body)

      interface === @server2_interface or interface === @server_interface ->
        decode_server_signal(member, body)

      true ->
        decode_browser_or_resolver_signal(interface, member, body)
    end
  end

  defp decode_browser_or_resolver_signal(interface, member, body) do
    cond do
      interface === @service_browser_interface ->
        decode_service_browser_signal(member, body)

      interface === @service_type_browser_interface ->
        decode_service_type_browser_signal(member, body)

      interface === @domain_browser_interface ->
        decode_domain_browser_signal(member, body)

      interface === @record_browser_interface ->
        decode_record_browser_signal(member, body)

      interface === @service_resolver_interface ->
        decode_service_resolver_signal(member, body)

      interface === @host_name_resolver_interface ->
        decode_host_name_resolver_signal(member, body)

      true ->
        {:error, :unknown_signal}
    end
  end

  defp decode_entry_group_signal(member, body) do
    if member === "StateChanged" do
      decode_entry_group_state_changed(body)
    else
      {:error, :unknown_signal}
    end
  end

  defp decode_server_signal(member, body) do
    if member === "StateChanged" do
      decode_server_state_changed(body)
    else
      {:error, :unknown_signal}
    end
  end

  defp decode_service_browser_signal(member, body) do
    cond do
      member === "ItemNew" -> decode_service_browser_item(:item_new, body)
      member === "ItemRemove" -> decode_service_browser_item(:item_remove, body)
      true -> decode_common_browser_signal(member, body)
    end
  end

  defp decode_service_type_browser_signal(member, body) do
    cond do
      member === "ItemNew" -> decode_service_type_browser_item(:item_new, body)
      member === "ItemRemove" -> decode_service_type_browser_item(:item_remove, body)
      true -> decode_common_browser_signal(member, body)
    end
  end

  defp decode_domain_browser_signal(member, body) do
    cond do
      member === "ItemNew" -> decode_domain_browser_item(:item_new, body)
      member === "ItemRemove" -> decode_domain_browser_item(:item_remove, body)
      true -> decode_common_browser_signal(member, body)
    end
  end

  defp decode_record_browser_signal(member, body) do
    cond do
      member === "ItemNew" -> decode_record_browser_item(:item_new, body)
      member === "ItemRemove" -> decode_record_browser_item(:item_remove, body)
      true -> decode_common_browser_signal(member, body)
    end
  end

  defp decode_common_browser_signal(member, body) do
    cond do
      member === "AllForNow" -> decode_empty_signal(:all_for_now, body)
      member === "CacheExhausted" -> decode_empty_signal(:cache_exhausted, body)
      member === "Failure" -> decode_failure(body)
      true -> {:error, :unknown_signal}
    end
  end

  defp decode_service_resolver_signal(member, body) do
    cond do
      member === "Found" -> decode_service_resolver_found(body)
      member === "Failure" -> decode_failure(body)
      true -> {:error, :unknown_signal}
    end
  end

  defp decode_host_name_resolver_signal(member, body) do
    cond do
      member === "Found" -> decode_host_name_resolver_found(body)
      member === "Failure" -> decode_failure(body)
      true -> {:error, :unknown_signal}
    end
  end

  defp decode_empty_signal(tag, []), do: {:ok, tag}
  defp decode_empty_signal(_tag, _body), do: {:error, :malformed_signal}

  # ---------------------------------------------------------------------------
  # Byte-array (ay / aay) & subtype helpers
  # ---------------------------------------------------------------------------

  @doc """
  Encodes a list of TXT entries (`"flag"` or `{"key", "value"}`) into Avahi's
  D-Bus `aay` representation (`[[byte()]]`) for `Rebus`.
  """
  @spec encode_txt([txt_input()]) :: [[byte()]]
  def encode_txt([]), do: []

  def encode_txt([{key, value} | rest]) when is_binary(key) and is_binary(value) do
    [binary_to_bytes(<<key::binary, "=", value::binary>>) | encode_txt(rest)]
  end

  def encode_txt([entry | rest]) when is_binary(entry) do
    [binary_to_bytes(entry) | encode_txt(rest)]
  end

  @doc """
  Decodes an Avahi D-Bus `aay` TXT payload (`[[byte()]]`) into `{:ok, [binary()]}`.

  Total over arbitrary inputs: returns `{:error, :malformed_txt}` on any
  non-list or out-of-range byte without raising.
  """
  @spec decode_txt(term()) :: {:ok, [binary()]} | {:error, :malformed_txt}
  def decode_txt(entries) when is_list(entries), do: do_decode_txt(entries, [])
  def decode_txt(_), do: {:error, :malformed_txt}

  @doc """
  Converts a binary to a list of bytes (`0..255`) for `Rebus` `ay` payloads.
  """
  @spec binary_to_bytes(binary()) :: [byte()]
  def binary_to_bytes(bin) when is_binary(bin), do: do_binary_to_bytes(bin, [])

  @doc """
  Converts a `Rebus` `ay` byte list (`[0..255]`) to a binary.

  Total over arbitrary inputs: returns `{:error, :invalid_bytes}` on any
  non-list, improper list, or element outside `0..255`.
  """
  @spec bytes_to_binary(term()) :: {:ok, binary()} | {:error, :invalid_bytes}
  def bytes_to_binary(bytes) when is_list(bytes), do: do_bytes_to_binary(bytes, <<>>)
  def bytes_to_binary(_), do: {:error, :invalid_bytes}

  @doc """
  Formats a subtype label (`"_admin"`) for a service type (`"_http._tcp"`) into
  Avahi's full subtype form (`"_admin._sub._http._tcp"`).

  If `subtype` already contains `"._sub."`, it is returned unchanged.
  """
  @spec format_service_subtype(String.t(), String.t()) :: String.t()
  def format_service_subtype(subtype, type) when is_binary(subtype) and is_binary(type) do
    if contains_sub?(subtype) do
      subtype
    else
      <<subtype::binary, "._sub.", type::binary>>
    end
  end

  # ---------------------------------------------------------------------------
  # Private decoders & helpers
  # ---------------------------------------------------------------------------

  defp call(path, interface, member, signature, args) do
    %{
      destination: @destination,
      path: path,
      interface: interface,
      member: member,
      signature: signature,
      args: args
    }
  end

  defp valid_interface?(n), do: is_integer(n) and n >= -1 and n <= @max_i32
  defp valid_protocol?(n), do: n === -1 or n === 0 or n === 1
  defp u16?(n), do: is_integer(n) and n >= 0 and n <= @max_u16
  defp u32?(n), do: is_integer(n) and n >= 0 and n <= @max_u32

  defp valid_if_proto_flags?(interface, protocol, flags) do
    valid_interface?(interface) and valid_protocol?(protocol) and u32?(flags)
  end

  defp all_binaries?([]), do: true
  defp all_binaries?([x | rest]) when is_binary(x), do: all_binaries?(rest)
  defp all_binaries?(_), do: false

  defp decode_entry_group_state_changed([state, error]) when is_binary(error) do
    case Flags.decode_entry_group_state(state) do
      {:ok, atom} -> {:ok, {:state_changed, atom, error}}
      {:error, _} -> {:error, :malformed_signal}
    end
  end

  defp decode_entry_group_state_changed(_), do: {:error, :malformed_signal}

  defp decode_server_state_changed([state, error]) when is_binary(error) do
    case Flags.decode_server_state(state) do
      {:ok, atom} -> {:ok, {:server_state_changed, atom, error}}
      {:error, _} -> {:error, :malformed_signal}
    end
  end

  defp decode_server_state_changed(_), do: {:error, :malformed_signal}

  defp decode_failure([error]) when is_binary(error), do: {:ok, {:failure, error}}
  defp decode_failure(_), do: {:error, :malformed_signal}

  defp decode_service_browser_item(tag, [interface, protocol, name, type, domain, flags]) do
    if valid_if_proto_flags?(interface, protocol, flags) and all_binaries?([name, type, domain]) do
      {:ok,
       {tag,
        %{
          interface: interface,
          protocol: protocol,
          name: name,
          type: type,
          domain: domain,
          flags: flags
        }}}
    else
      {:error, :malformed_signal}
    end
  end

  defp decode_service_browser_item(_tag, _), do: {:error, :malformed_signal}

  defp decode_service_type_browser_item(tag, [interface, protocol, type, domain, flags]) do
    if valid_if_proto_flags?(interface, protocol, flags) and all_binaries?([type, domain]) do
      {:ok,
       {tag,
        %{
          interface: interface,
          protocol: protocol,
          type: type,
          domain: domain,
          flags: flags
        }}}
    else
      {:error, :malformed_signal}
    end
  end

  defp decode_service_type_browser_item(_tag, _), do: {:error, :malformed_signal}

  defp decode_domain_browser_item(tag, [interface, protocol, domain, flags]) do
    if valid_if_proto_flags?(interface, protocol, flags) and is_binary(domain) do
      {:ok,
       {tag,
        %{
          interface: interface,
          protocol: protocol,
          domain: domain,
          flags: flags
        }}}
    else
      {:error, :malformed_signal}
    end
  end

  defp decode_domain_browser_item(_tag, _), do: {:error, :malformed_signal}

  defp decode_record_browser_item(tag, [interface, protocol, name, clazz, type, rdata, flags]) do
    if valid_record_header?(interface, protocol, name, clazz, type, flags) do
      case decode_rdata_payload(rdata) do
        {:ok, bin} ->
          {:ok,
           {tag,
            %{
              interface: interface,
              protocol: protocol,
              name: name,
              class: clazz,
              type: type,
              rdata: bin,
              flags: flags
            }}}

        :error ->
          {:error, :malformed_signal}
      end
    else
      {:error, :malformed_signal}
    end
  end

  defp decode_record_browser_item(_tag, _), do: {:error, :malformed_signal}

  defp valid_record_header?(interface, protocol, name, clazz, type, flags) do
    valid_if_proto_flags?(interface, protocol, flags) and is_binary(name) and u16?(clazz) and
      u16?(type)
  end

  defp decode_service_resolver_found([
         interface,
         protocol,
         name,
         type,
         domain,
         host,
         aprotocol,
         address,
         port,
         txt,
         flags
       ]) do
    if valid_service_resolver_fields?(
         interface,
         protocol,
         aprotocol,
         port,
         flags,
         [name, type, domain, host, address]
       ) do
      case decode_txt(txt) do
        {:ok, entries} ->
          {:ok,
           {:found,
            %{
              interface: interface,
              protocol: protocol,
              name: name,
              type: type,
              domain: domain,
              host: host,
              aprotocol: aprotocol,
              address: address,
              port: port,
              txt: entries,
              flags: flags
            }}}

        {:error, :malformed_txt} ->
          {:error, :malformed_signal}
      end
    else
      {:error, :malformed_signal}
    end
  end

  defp decode_service_resolver_found(_), do: {:error, :malformed_signal}

  defp valid_service_resolver_fields?(interface, protocol, aprotocol, port, flags, strings) do
    valid_if_proto_flags?(interface, protocol, flags) and valid_protocol?(aprotocol) and
      u16?(port) and all_binaries?(strings)
  end

  defp decode_host_name_resolver_found([interface, protocol, name, aprotocol, address, flags]) do
    if valid_if_proto_flags?(interface, protocol, flags) and valid_protocol?(aprotocol) and
         all_binaries?([name, address]) do
      {:ok,
       {:found,
        %{
          interface: interface,
          protocol: protocol,
          name: name,
          aprotocol: aprotocol,
          address: address,
          flags: flags
        }}}
    else
      {:error, :malformed_signal}
    end
  end

  defp decode_host_name_resolver_found(_), do: {:error, :malformed_signal}

  defp decode_rdata_payload(bin) when is_binary(bin), do: {:ok, bin}

  defp decode_rdata_payload(bytes) when is_list(bytes) do
    case do_bytes_to_binary(bytes, <<>>) do
      {:ok, bin} -> {:ok, bin}
      {:error, :invalid_bytes} -> :error
    end
  end

  defp decode_rdata_payload(_), do: :error

  defp do_decode_txt([], acc), do: {:ok, :lists.reverse(acc)}

  defp do_decode_txt([entry | rest], acc) when is_binary(entry) do
    do_decode_txt(rest, [entry | acc])
  end

  defp do_decode_txt([entry | rest], acc) when is_list(entry) do
    case do_bytes_to_binary(entry, <<>>) do
      {:ok, bin} -> do_decode_txt(rest, [bin | acc])
      {:error, :invalid_bytes} -> {:error, :malformed_txt}
    end
  end

  defp do_decode_txt(_, _acc), do: {:error, :malformed_txt}

  defp do_binary_to_bytes(<<>>, acc), do: :lists.reverse(acc)

  defp do_binary_to_bytes(<<byte::8, rest::binary>>, acc) do
    do_binary_to_bytes(rest, [byte | acc])
  end

  defp do_bytes_to_binary([], acc), do: {:ok, acc}

  defp do_bytes_to_binary([byte | rest], acc)
       when is_integer(byte) and byte >= 0 and byte <= 255 do
    do_bytes_to_binary(rest, <<acc::binary, byte::8>>)
  end

  defp do_bytes_to_binary(_, _acc), do: {:error, :invalid_bytes}

  defp contains_sub?(<<"._sub.", _rest::binary>>), do: true
  defp contains_sub?(<<_byte, rest::binary>>), do: contains_sub?(rest)
  defp contains_sub?(<<>>), do: false
end
