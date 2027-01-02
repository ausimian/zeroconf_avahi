defmodule Zeroconf.Avahi.Machine.EntryGroup do
  @moduledoc """
  Pure Sans-I/O state machine modeling one Avahi `EntryGroup` lifecycle.

  Phases:
  - `:uncommitted` — fresh `EntryGroup` ready to accept a single registration
    (service, host alias, or raw record).
  - `:registering` — `Add*` and `Commit` have been emitted; waiting for Avahi's
    `StateChanged` signal (`:established`, `:collision`, or `:failure`).
  - `:established` — active on the network; permits in-place TXT updates
    (`UpdateServiceTxt`) and raw record updates (`AddRecord` with
    `AVAHI_PUBLISH_UPDATE`), as well as cancellation and late-collision handling.
  - `:resetting` — `Reset` has been emitted following a service name collision
    with `auto_rename: true`; waiting for `:reset_ok` before requesting an
    alternative service name.
  - `:renaming` — `Reset` completed and `GetAlternativeServiceName` has been
    emitted; waiting for `{:alternative_name, new_name}` before re-adding and
    committing.
  - `:freed` — terminal state; `Free` has been emitted (or the D-Bus connection
    was lost) and no further D-Bus mutations will ever be emitted.
  """

  import Bitwise, only: [bor: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}

  @default_max_retries 5
  @max_i32 2_147_483_647
  @max_u16 65_535
  @max_u32 4_294_967_295

  @type phase ::
          :uncommitted
          | :registering
          | :established
          | :resetting
          | :renaming
          | :freed

  @type service_spec :: %{
          required(:name) => String.t(),
          required(:type) => String.t(),
          required(:port) => 0..65_535,
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer(),
          optional(:domain) => String.t() | nil,
          optional(:host) => String.t() | nil,
          optional(:txt) => [Messages.txt_input()],
          optional(:subtypes) => [String.t()]
        }

  @type alias_spec :: %{
          required(:name) => String.t(),
          required(:address) => String.t(),
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer()
        }

  @type record_spec :: %{
          required(:name) => String.t(),
          required(:class) => 0..65_535,
          required(:type) => 0..65_535,
          required(:ttl) => pos_integer(),
          required(:rdata) => binary(),
          optional(:interface) => integer(),
          optional(:protocol) => integer(),
          optional(:flags) => non_neg_integer()
        }

  @type registration ::
          {:service, service_spec()}
          | {:alias, alias_spec()}
          | {:record, record_spec()}

  @type event ::
          {:register, registration()}
          | {:state_changed, Flags.entry_group_state(), String.t()}
          | :reset_ok
          | {:reset_error, term()}
          | {:alternative_name, String.t()}
          | {:alternative_name_error, term()}
          | {:update_txt, [Messages.txt_input()]}
          | {:update_record, binary(), pos_integer()}
          | :cancel
          | {:dbus_error, term()}
          | :disconnected

  @type action ::
          {:dbus_call, Messages.method_call()}
          | {:notify, {:established, registration()} | {:error, term()}}
          | {:reply,
             {:error,
              :freed
              | :already_committed
              | :not_established
              | :not_a_service
              | :not_a_record
              | :invalid_registration
              | :invalid_update}}

  @type t :: %__MODULE__{
          path: String.t(),
          phase: phase(),
          registration: registration() | nil,
          auto_rename: boolean(),
          retries: non_neg_integer(),
          max_retries: non_neg_integer()
        }

  defstruct path: "",
            phase: :uncommitted,
            registration: nil,
            auto_rename: false,
            retries: 0,
            max_retries: @default_max_retries

  @doc """
  Creates a new `EntryGroup` state machine for the given D-Bus object `path`.

  Options:
  - `:auto_rename` — boolean, defaults to `false`.
  - `:max_retries` — non-negative integer collision retry cap, defaults to `5`.
  """
  @spec new(String.t(), keyword()) :: t()
  def new(path, opts \\ []) when is_binary(path) do
    %__MODULE__{
      path: path,
      phase: :uncommitted,
      registration: nil,
      auto_rename: opt_boolean(opts, :auto_rename, false),
      retries: 0,
      max_retries: opt_non_neg_integer(opts, :max_retries, @default_max_retries)
    }
  end

  @doc "Returns `true` when the group is currently committed (`:registering` or `:established`)."
  @spec committed?(t()) :: boolean()
  def committed?(%__MODULE__{phase: phase}), do: phase in [:registering, :established]

  @doc "Returns `true` when the group has reached its terminal `:freed` state."
  @spec freed?(t()) :: boolean()
  def freed?(%__MODULE__{phase: phase}), do: phase == :freed

  @doc """
  Advances the `EntryGroup` state machine by one event, returning
  `{next_state, actions}`.
  """
  @spec step(t(), term()) :: {t(), [action()]}
  def step(%__MODULE__{phase: :freed} = state, event), do: step_freed(state, event)
  def step(%__MODULE__{} = state, :cancel), do: cancel(state)
  def step(%__MODULE__{} = state, :disconnected), do: disconnect(state)
  def step(%__MODULE__{phase: :uncommitted} = state, event), do: step_uncommitted(state, event)
  def step(%__MODULE__{phase: :registering} = state, event), do: step_registering(state, event)
  def step(%__MODULE__{phase: :established} = state, event), do: step_established(state, event)
  def step(%__MODULE__{phase: :resetting} = state, event), do: step_resetting(state, event)
  def step(%__MODULE__{phase: :renaming} = state, event), do: step_renaming(state, event)

  # ---------------------------------------------------------------------------
  # Per-phase transition handlers
  # ---------------------------------------------------------------------------

  defp cancel(%__MODULE__{} = state) do
    {%{state | phase: :freed}, [{:dbus_call, Messages.entry_group_free(state.path)}]}
  end

  defp disconnect(%__MODULE__{} = state) do
    {%{state | phase: :freed}, [{:notify, {:error, :disconnected}}]}
  end

  defp step_freed(state, {:register, _registration}), do: {state, [{:reply, {:error, :freed}}]}
  defp step_freed(state, {:update_txt, _txt}), do: {state, [{:reply, {:error, :freed}}]}

  defp step_freed(state, {:update_record, _rdata, _ttl}),
    do: {state, [{:reply, {:error, :freed}}]}

  defp step_freed(state, _event), do: {state, []}

  defp step_uncommitted(state, {:dbus_error, reason}), do: fail_dbus_error(state, reason)
  defp step_uncommitted(state, {:register, reg}), do: register_uncommitted(state, reg)

  defp step_uncommitted(state, {:state_changed, :failure, error}),
    do: fail_and_free(state, {:avahi_failure, error})

  defp step_uncommitted(state, {:update_txt, _txt}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_uncommitted(state, {:update_record, _rdata, _ttl}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_uncommitted(state, _other), do: {state, []}

  defp step_registering(state, {:dbus_error, reason}) do
    if Messages.collision_error?(reason) do
      handle_collision(state)
    else
      fail_and_free(state, reason)
    end
  end

  defp step_registering(state, {:register, _reg}),
    do: {state, [{:reply, {:error, :already_committed}}]}

  defp step_registering(state, {:state_changed, :established, _error}) do
    {%{state | phase: :established, retries: 0}, [{:notify, {:established, state.registration}}]}
  end

  defp step_registering(state, {:state_changed, :collision, _error}), do: handle_collision(state)

  defp step_registering(state, {:state_changed, :failure, error}),
    do: fail_and_free(state, {:avahi_failure, error})

  defp step_registering(state, {:update_txt, _txt}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_registering(state, {:update_record, _rdata, _ttl}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_registering(state, _other), do: {state, []}

  defp step_established(state, {:dbus_error, reason}), do: fail_dbus_error(state, reason)

  defp step_established(state, {:register, _reg}),
    do: {state, [{:reply, {:error, :already_committed}}]}

  defp step_established(state, {:state_changed, :collision, _error}), do: handle_collision(state)

  defp step_established(state, {:state_changed, :failure, error}),
    do: fail_and_free(state, {:avahi_failure, error})

  defp step_established(state, {:update_txt, new_txt}),
    do: update_txt_established(state, state.registration, new_txt)

  defp step_established(state, {:update_record, new_rdata, new_ttl}),
    do: update_record_established(state, state.registration, new_rdata, new_ttl)

  defp step_established(state, _other), do: {state, []}

  defp step_resetting(state, {:dbus_error, reason}), do: fail_dbus_error(state, reason)

  defp step_resetting(state, {:register, _reg}),
    do: {state, [{:reply, {:error, :already_committed}}]}

  defp step_resetting(state, {:state_changed, :failure, error}),
    do: fail_and_free(state, {:avahi_failure, error})

  defp step_resetting(%__MODULE__{registration: {:service, %{name: name}}} = state, :reset_ok) do
    next = %{state | phase: :renaming}
    {next, [{:dbus_call, Messages.get_alternative_service_name(name)}]}
  end

  defp step_resetting(state, {:reset_error, reason}), do: fail_and_free(state, reason)

  defp step_resetting(state, {:update_txt, _txt}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_resetting(state, {:update_record, _rdata, _ttl}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_resetting(state, _other), do: {state, []}

  defp step_renaming(state, {:dbus_error, reason}), do: fail_dbus_error(state, reason)

  defp step_renaming(state, {:register, _reg}),
    do: {state, [{:reply, {:error, :already_committed}}]}

  defp step_renaming(state, {:state_changed, :failure, error}),
    do: fail_and_free(state, {:avahi_failure, error})

  defp step_renaming(%__MODULE__{registration: {:service, spec}} = state, {
         :alternative_name,
         new_name
       })
       when is_binary(new_name) and byte_size(new_name) > 0 do
    updated = %{spec | name: new_name}
    next = %{state | phase: :registering, registration: {:service, updated}}
    {next, service_add_and_commit_calls(state.path, updated)}
  end

  defp step_renaming(state, {:alternative_name, _invalid}),
    do: fail_and_free(state, :invalid_alternative_name)

  defp step_renaming(state, {:alternative_name_error, reason}), do: fail_and_free(state, reason)

  defp step_renaming(state, {:update_txt, _txt}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_renaming(state, {:update_record, _rdata, _ttl}),
    do: {state, [{:reply, {:error, :not_established}}]}

  defp step_renaming(state, _other), do: {state, []}

  defp fail_dbus_error(state, reason) do
    if Messages.collision_error?(reason) do
      fail_and_free(state, :collision)
    else
      fail_and_free(state, reason)
    end
  end

  defp update_txt_established(
         state,
         {:service,
          %{
            interface: interface,
            protocol: protocol,
            flags: flags,
            name: name,
            type: type,
            domain: domain,
            txt: _
          } = spec},
         new_txt
       )
       when is_integer(flags) and flags >= 0 do
    if valid_txt_list?(new_txt) do
      updated = Map.put(spec, :txt, new_txt)
      next = %{state | registration: {:service, updated}}

      call =
        Messages.update_service_txt(state.path, %{
          interface: interface,
          protocol: protocol,
          flags: Flags.update_txt_publish_flags(flags),
          name: name,
          type: type,
          domain: domain,
          txt: new_txt
        })

      {next, [{:dbus_call, call}]}
    else
      {state, [{:reply, {:error, :invalid_update}}]}
    end
  end

  defp update_txt_established(state, _other_reg, _new_txt) do
    {state, [{:reply, {:error, :not_a_service}}]}
  end

  defp update_record_established(
         state,
         {:record,
          %{
            interface: interface,
            protocol: protocol,
            flags: flags,
            name: name,
            class: clazz,
            type: type,
            ttl: _,
            rdata: _
          } = spec},
         new_rdata,
         new_ttl
       )
       when is_integer(flags) and flags >= 0 do
    if is_binary(new_rdata) and valid_ttl?(new_ttl) do
      updated = spec |> Map.put(:rdata, new_rdata) |> Map.put(:ttl, new_ttl)
      next = %{state | registration: {:record, updated}}

      call =
        Messages.add_record(state.path, %{
          interface: interface,
          protocol: protocol,
          flags: bor(flags, Flags.publish_update()),
          name: name,
          class: clazz,
          type: type,
          ttl: new_ttl,
          rdata: new_rdata
        })

      {next, [{:dbus_call, call}]}
    else
      {state, [{:reply, {:error, :invalid_update}}]}
    end
  end

  defp update_record_established(state, _other_reg, _new_rdata, _new_ttl) do
    {state, [{:reply, {:error, :not_a_record}}]}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp register_uncommitted(state, {:service, spec}) when is_map(spec) do
    case normalize_service(spec) do
      {:ok, norm} ->
        next = %{state | phase: :registering, registration: {:service, norm}}
        {next, service_add_and_commit_calls(state.path, norm)}

      :error ->
        {state, [{:reply, {:error, :invalid_registration}}]}
    end
  end

  defp register_uncommitted(state, {:alias, spec}) when is_map(spec) do
    case normalize_alias(spec) do
      {:ok, norm} ->
        next = %{state | phase: :registering, registration: {:alias, norm}}
        {next, alias_add_and_commit_calls(state.path, norm)}

      :error ->
        {state, [{:reply, {:error, :invalid_registration}}]}
    end
  end

  defp register_uncommitted(state, {:record, spec}) when is_map(spec) do
    case normalize_record(spec) do
      {:ok, norm} ->
        next = %{state | phase: :registering, registration: {:record, norm}}
        {next, record_add_and_commit_calls(state.path, norm)}

      :error ->
        {state, [{:reply, {:error, :invalid_registration}}]}
    end
  end

  defp register_uncommitted(state, _other) do
    {state, [{:reply, {:error, :invalid_registration}}]}
  end

  defp handle_collision(
         %__MODULE__{
           registration: {:service, _spec},
           auto_rename: true,
           retries: retries,
           max_retries: max_retries
         } = state
       )
       when retries < max_retries do
    next = %{state | phase: :resetting, retries: retries + 1}
    {next, [{:dbus_call, Messages.entry_group_reset(state.path)}]}
  end

  defp handle_collision(%__MODULE__{} = state) do
    fail_and_free(state, :collision)
  end

  defp fail_and_free(%__MODULE__{} = state, reason) do
    {%{state | phase: :freed},
     [{:dbus_call, Messages.entry_group_free(state.path)}, {:notify, {:error, reason}}]}
  end

  defp service_add_and_commit_calls(path, spec) do
    add_call = {:dbus_call, Messages.add_service(path, spec)}
    sub_flags = Flags.subtype_publish_flags(spec.flags)
    subtype_calls = build_subtype_calls(path, spec, sub_flags, spec.subtypes)

    [add_call | subtype_calls ++ [{:dbus_call, Messages.entry_group_commit(path)}]]
  end

  defp build_subtype_calls(_path, _spec, _flags, []), do: []

  defp build_subtype_calls(path, spec, flags, [sub | rest]) do
    call =
      {:dbus_call,
       Messages.add_service_subtype(path, %{
         interface: spec.interface,
         protocol: spec.protocol,
         flags: flags,
         name: spec.name,
         type: spec.type,
         domain: spec.domain,
         subtype: Messages.format_service_subtype(sub, spec.type)
       })}

    [call | build_subtype_calls(path, spec, flags, rest)]
  end

  defp alias_add_and_commit_calls(path, spec) do
    [
      {:dbus_call, Messages.add_address(path, spec)},
      {:dbus_call, Messages.entry_group_commit(path)}
    ]
  end

  defp record_add_and_commit_calls(path, spec) do
    [
      {:dbus_call, Messages.add_record(path, spec)},
      {:dbus_call, Messages.entry_group_commit(path)}
    ]
  end

  defp normalize_service(spec) do
    name = Map.get(spec, :name)
    type = Map.get(spec, :type)
    port = Map.get(spec, :port)
    interface = Map.get(spec, :interface, Flags.if_unspec())
    protocol = Map.get(spec, :protocol, Flags.proto_unspec())
    flags = Map.get(spec, :flags, 0)
    domain = Map.get(spec, :domain, "")
    host = Map.get(spec, :host, "")
    txt = Map.get(spec, :txt, [])
    subtypes = Map.get(spec, :subtypes, [])

    if valid_service_fields?(name, type, port, interface, protocol, flags) and
         valid_service_extras?(domain, host, txt, subtypes) do
      {:ok,
       %{
         interface: interface,
         protocol: protocol,
         flags: flags,
         name: name,
         type: type,
         domain: domain || "",
         host: host || "",
         port: port,
         txt: txt,
         subtypes: subtypes
       }}
    else
      :error
    end
  end

  defp valid_service_fields?(name, type, port, interface, protocol, flags) do
    non_empty_binary?(name) and non_empty_binary?(type) and u16?(port) and
      valid_if_proto_flags?(interface, protocol, flags)
  end

  defp valid_service_extras?(domain, host, txt, subtypes) do
    optional_binary?(domain) and optional_binary?(host) and
      valid_txt_list?(txt) and valid_string_list?(subtypes)
  end

  defp normalize_alias(spec) do
    name = Map.get(spec, :name)
    address = Map.get(spec, :address)
    interface = Map.get(spec, :interface, Flags.if_unspec())
    protocol = Map.get(spec, :protocol, Flags.proto_unspec())
    flags = Map.get(spec, :flags, Flags.publish_no_reverse())

    if non_empty_binary?(name) and non_empty_binary?(address) and
         valid_if_proto_flags?(interface, protocol, flags) do
      {:ok,
       %{
         interface: interface,
         protocol: protocol,
         flags: bor(flags, Flags.publish_no_reverse()),
         name: name,
         address: address
       }}
    else
      :error
    end
  end

  defp normalize_record(spec) do
    name = Map.get(spec, :name)
    clazz = Map.get(spec, :class, Flags.dns_class_in())
    type = Map.get(spec, :type)
    ttl = Map.get(spec, :ttl, Flags.default_ttl())
    rdata = Map.get(spec, :rdata)
    interface = Map.get(spec, :interface, Flags.if_unspec())
    protocol = Map.get(spec, :protocol, Flags.proto_unspec())
    flags = Map.get(spec, :flags, Flags.publish_unique())

    if valid_record_fields?(name, clazz, type, ttl, rdata) and
         valid_if_proto_flags?(interface, protocol, flags) do
      {:ok,
       %{
         interface: interface,
         protocol: protocol,
         flags: flags,
         name: name,
         class: clazz,
         type: type,
         ttl: ttl,
         rdata: rdata
       }}
    else
      :error
    end
  end

  defp valid_record_fields?(name, clazz, type, ttl, rdata) do
    non_empty_binary?(name) and u16?(clazz) and u16?(type) and valid_ttl?(ttl) and
      is_binary(rdata)
  end

  defp non_empty_binary?(x), do: is_binary(x) and byte_size(x) > 0
  defp optional_binary?(x), do: is_nil(x) or is_binary(x)
  defp u16?(n), do: is_integer(n) and n >= 0 and n <= @max_u16
  defp u32?(n), do: is_integer(n) and n >= 0 and n <= @max_u32
  defp valid_ttl?(n), do: is_integer(n) and n >= 1 and n <= @max_u32
  defp valid_interface?(n), do: is_integer(n) and n >= -1 and n <= @max_i32
  defp valid_protocol?(n), do: n === -1 or n === 0 or n === 1

  defp valid_if_proto_flags?(interface, protocol, flags) do
    valid_interface?(interface) and valid_protocol?(protocol) and u32?(flags)
  end

  defp valid_txt_list?([]), do: true

  defp valid_txt_list?([{key, value} | rest]) when is_binary(key) and is_binary(value) do
    valid_txt_list?(rest)
  end

  defp valid_txt_list?([entry | rest]) when is_binary(entry), do: valid_txt_list?(rest)
  defp valid_txt_list?(_), do: false

  defp valid_string_list?([]), do: true

  defp valid_string_list?([item | rest]) when is_binary(item) and byte_size(item) > 0 do
    valid_string_list?(rest)
  end

  defp valid_string_list?(_), do: false

  defp opt_boolean([{key, val} | _rest], key, _default) when is_boolean(val), do: val
  defp opt_boolean([{key, _val} | _rest], key, default), do: default
  defp opt_boolean([_ | rest], key, default), do: opt_boolean(rest, key, default)
  defp opt_boolean(_, _key, default), do: default

  defp opt_non_neg_integer([{key, val} | _rest], key, _default)
       when is_integer(val) and val >= 0,
       do: val

  defp opt_non_neg_integer([{key, _val} | _rest], key, default), do: default
  defp opt_non_neg_integer([_ | rest], key, default), do: opt_non_neg_integer(rest, key, default)
  defp opt_non_neg_integer(_, _key, default), do: default
end
