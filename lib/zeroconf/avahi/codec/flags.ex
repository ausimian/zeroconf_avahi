defmodule Zeroconf.Avahi.Codec.Flags do
  @moduledoc """
  Pure Avahi C header constants and flag encoders/decoders.

  Constant values match upstream `avahi-common/defs.h` and
  `avahi-common/address.h` verbatim. Per-operation publish flag helpers
  (`service_publish_flags/1`, `alias_publish_flags/1`, `record_publish_flags/1`)
  only emit bits accepted by the corresponding `avahi-core` entry function so
  calls never fail with `AVAHI_ERR_INVALID_FLAGS`.
  """

  import Bitwise, only: [band: 2, bor: 2]

  @type family :: :any | :inet | :inet6
  @type avahi_protocol :: -1 | 0 | 1
  @type entry_group_state :: :uncommitted | :registering | :established | :collision | :failure
  @type server_state :: :invalid | :registering | :running | :collision | :failure
  @type domain_browser_type ::
          :browse | :browse_default | :register | :register_default | :browse_legacy

  @type publish_flag ::
          :unique
          | :no_probe
          | :no_announce
          | :allow_multiple
          | :no_reverse
          | :no_cookie
          | :update
          | :use_wide_area
          | :use_multicast

  @type lookup_flag :: :use_wide_area | :use_multicast | :no_txt | :no_address

  @type lookup_result_flag :: :cached | :wide_area | :multicast | :local | :our_own | :static

  @type rr_class :: :in | 0..65_535
  @type rr_type ::
          :a | :ns | :cname | :soa | :ptr | :hinfo | :mx | :txt | :aaaa | :srv | 0..65_535

  # ---------------------------------------------------------------------------
  # Interface & protocol constants (avahi-common/address.h)
  # ---------------------------------------------------------------------------

  @doc "Unspecified/all network interfaces (`AVAHI_IF_UNSPEC`)."
  @spec if_unspec() :: -1
  def if_unspec, do: -1

  @doc "IPv4 protocol family (`AVAHI_PROTO_INET`)."
  @spec proto_inet() :: 0
  def proto_inet, do: 0

  @doc "IPv6 protocol family (`AVAHI_PROTO_INET6`)."
  @spec proto_inet6() :: 1
  def proto_inet6, do: 1

  @doc "Unspecified/all protocol families (`AVAHI_PROTO_UNSPEC`)."
  @spec proto_unspec() :: -1
  def proto_unspec, do: -1

  # ---------------------------------------------------------------------------
  # Publish flags (AvahiPublishFlags in avahi-common/defs.h)
  # ---------------------------------------------------------------------------

  @doc "RRset is intended to be unique (`AVAHI_PUBLISH_UNIQUE`)."
  @spec publish_unique() :: 1
  def publish_unique, do: 1

  @doc "Do not probe before publishing (`AVAHI_PUBLISH_NO_PROBE`)."
  @spec publish_no_probe() :: 2
  def publish_no_probe, do: 2

  @doc "Do not announce to other hosts (`AVAHI_PUBLISH_NO_ANNOUNCE`)."
  @spec publish_no_announce() :: 4
  def publish_no_announce, do: 4

  @doc "Allow multiple local records of this type (`AVAHI_PUBLISH_ALLOW_MULTIPLE`)."
  @spec publish_allow_multiple() :: 8
  def publish_allow_multiple, do: 8

  @doc "Do not create a reverse PTR entry for an address (`AVAHI_PUBLISH_NO_REVERSE`)."
  @spec publish_no_reverse() :: 16
  def publish_no_reverse, do: 16

  @doc "Do not add the implicit Avahi service cookie to TXT (`AVAHI_PUBLISH_NO_COOKIE`)."
  @spec publish_no_cookie() :: 32
  def publish_no_cookie, do: 32

  @doc "Update existing records in place (`AVAHI_PUBLISH_UPDATE`)."
  @spec publish_update() :: 64
  def publish_update, do: 64

  @doc "Publish using wide-area DNS (`AVAHI_PUBLISH_USE_WIDE_AREA`)."
  @spec publish_use_wide_area() :: 128
  def publish_use_wide_area, do: 128

  @doc "Publish using multicast DNS (`AVAHI_PUBLISH_USE_MULTICAST`)."
  @spec publish_use_multicast() :: 256
  def publish_use_multicast, do: 256

  # ---------------------------------------------------------------------------
  # Lookup & lookup result flags (avahi-common/defs.h)
  # ---------------------------------------------------------------------------

  @doc "Force lookup via wide-area DNS (`AVAHI_LOOKUP_USE_WIDE_AREA`)."
  @spec lookup_use_wide_area() :: 1
  def lookup_use_wide_area, do: 1

  @doc "Force lookup via multicast DNS (`AVAHI_LOOKUP_USE_MULTICAST`)."
  @spec lookup_use_multicast() :: 2
  def lookup_use_multicast, do: 2

  @doc "Skip TXT record lookup when resolving (`AVAHI_LOOKUP_NO_TXT`)."
  @spec lookup_no_txt() :: 4
  def lookup_no_txt, do: 4

  @doc "Skip A/AAAA address lookup when resolving (`AVAHI_LOOKUP_NO_ADDRESS`)."
  @spec lookup_no_address() :: 8
  def lookup_no_address, do: 8

  @doc "Response originated from local cache (`AVAHI_LOOKUP_RESULT_CACHED`)."
  @spec lookup_result_cached() :: 1
  def lookup_result_cached, do: 1

  @doc "Response originated from wide-area DNS (`AVAHI_LOOKUP_RESULT_WIDE_AREA`)."
  @spec lookup_result_wide_area() :: 2
  def lookup_result_wide_area, do: 2

  @doc "Response originated from multicast DNS (`AVAHI_LOOKUP_RESULT_MULTICAST`)."
  @spec lookup_result_multicast() :: 4
  def lookup_result_multicast, do: 4

  @doc "Record resides on and was announced by this host (`AVAHI_LOOKUP_RESULT_LOCAL`)."
  @spec lookup_result_local() :: 8
  def lookup_result_local, do: 8

  @doc "Service belongs to the same local client (`AVAHI_LOOKUP_RESULT_OUR_OWN`)."
  @spec lookup_result_our_own() :: 16
  def lookup_result_our_own, do: 16

  @doc "Returned data was defined statically (`AVAHI_LOOKUP_RESULT_STATIC`)."
  @spec lookup_result_static() :: 32
  def lookup_result_static, do: 32

  # ---------------------------------------------------------------------------
  # EntryGroup, Server, Browser & Resolver enum constants (avahi-common/defs.h)
  # ---------------------------------------------------------------------------

  @doc "`AVAHI_ENTRY_GROUP_UNCOMMITED` (0)."
  @spec entry_group_uncommitted() :: 0
  def entry_group_uncommitted, do: 0

  @doc "`AVAHI_ENTRY_GROUP_REGISTERING` (1)."
  @spec entry_group_registering() :: 1
  def entry_group_registering, do: 1

  @doc "`AVAHI_ENTRY_GROUP_ESTABLISHED` (2)."
  @spec entry_group_established() :: 2
  def entry_group_established, do: 2

  @doc "`AVAHI_ENTRY_GROUP_COLLISION` (3)."
  @spec entry_group_collision() :: 3
  def entry_group_collision, do: 3

  @doc "`AVAHI_ENTRY_GROUP_FAILURE` (4)."
  @spec entry_group_failure() :: 4
  def entry_group_failure, do: 4

  @doc "`AVAHI_SERVER_INVALID` (0)."
  @spec server_invalid() :: 0
  def server_invalid, do: 0

  @doc "`AVAHI_SERVER_REGISTERING` (1)."
  @spec server_registering() :: 1
  def server_registering, do: 1

  @doc "`AVAHI_SERVER_RUNNING` (2)."
  @spec server_running() :: 2
  def server_running, do: 2

  @doc "`AVAHI_SERVER_COLLISION` (3)."
  @spec server_collision() :: 3
  def server_collision, do: 3

  @doc "`AVAHI_SERVER_FAILURE` (4)."
  @spec server_failure() :: 4
  def server_failure, do: 4

  @doc "`AVAHI_BROWSER_NEW` (0)."
  @spec browser_new() :: 0
  def browser_new, do: 0

  @doc "`AVAHI_BROWSER_REMOVE` (1)."
  @spec browser_remove() :: 1
  def browser_remove, do: 1

  @doc "`AVAHI_BROWSER_CACHE_EXHAUSTED` (2)."
  @spec browser_cache_exhausted() :: 2
  def browser_cache_exhausted, do: 2

  @doc "`AVAHI_BROWSER_ALL_FOR_NOW` (3)."
  @spec browser_all_for_now() :: 3
  def browser_all_for_now, do: 3

  @doc "`AVAHI_BROWSER_FAILURE` (4)."
  @spec browser_failure() :: 4
  def browser_failure, do: 4

  @doc "`AVAHI_RESOLVER_FOUND` (0)."
  @spec resolver_found() :: 0
  def resolver_found, do: 0

  @doc "`AVAHI_RESOLVER_FAILURE` (1)."
  @spec resolver_failure() :: 1
  def resolver_failure, do: 1

  @doc "`AVAHI_DOMAIN_BROWSER_BROWSE` (0)."
  @spec domain_browser_browse() :: 0
  def domain_browser_browse, do: 0

  @doc "`AVAHI_DOMAIN_BROWSER_BROWSE_DEFAULT` (1)."
  @spec domain_browser_browse_default() :: 1
  def domain_browser_browse_default, do: 1

  @doc "`AVAHI_DOMAIN_BROWSER_REGISTER` (2)."
  @spec domain_browser_register() :: 2
  def domain_browser_register, do: 2

  @doc "`AVAHI_DOMAIN_BROWSER_REGISTER_DEFAULT` (3)."
  @spec domain_browser_register_default() :: 3
  def domain_browser_register_default, do: 3

  @doc "`AVAHI_DOMAIN_BROWSER_BROWSE_LEGACY` (4)."
  @spec domain_browser_browse_legacy() :: 4
  def domain_browser_browse_legacy, do: 4

  # ---------------------------------------------------------------------------
  # DNS class, type & TTL constants (avahi-common/defs.h)
  # ---------------------------------------------------------------------------

  @doc "`AVAHI_DNS_CLASS_IN` (1)."
  @spec dns_class_in() :: 1
  def dns_class_in, do: 1

  @doc "`AVAHI_DNS_TYPE_A` (1)."
  @spec dns_type_a() :: 1
  def dns_type_a, do: 1

  @doc "`AVAHI_DNS_TYPE_NS` (2)."
  @spec dns_type_ns() :: 2
  def dns_type_ns, do: 2

  @doc "`AVAHI_DNS_TYPE_CNAME` (5)."
  @spec dns_type_cname() :: 5
  def dns_type_cname, do: 5

  @doc "`AVAHI_DNS_TYPE_SOA` (6)."
  @spec dns_type_soa() :: 6
  def dns_type_soa, do: 6

  @doc "`AVAHI_DNS_TYPE_PTR` (12)."
  @spec dns_type_ptr() :: 12
  def dns_type_ptr, do: 12

  @doc "`AVAHI_DNS_TYPE_HINFO` (13)."
  @spec dns_type_hinfo() :: 13
  def dns_type_hinfo, do: 13

  @doc "`AVAHI_DNS_TYPE_MX` (15)."
  @spec dns_type_mx() :: 15
  def dns_type_mx, do: 15

  @doc "`AVAHI_DNS_TYPE_TXT` (16)."
  @spec dns_type_txt() :: 16
  def dns_type_txt, do: 16

  @doc "`AVAHI_DNS_TYPE_AAAA` (28)."
  @spec dns_type_aaaa() :: 28
  def dns_type_aaaa, do: 28

  @doc "`AVAHI_DNS_TYPE_SRV` (33)."
  @spec dns_type_srv() :: 33
  def dns_type_srv, do: 33

  @doc "`AVAHI_DEFAULT_TTL_HOST_NAME` (120 seconds)."
  @spec default_ttl_host_name() :: 120
  def default_ttl_host_name, do: 120

  @doc "`AVAHI_DEFAULT_TTL` (4500 seconds = 75 minutes)."
  @spec default_ttl() :: 4500
  def default_ttl, do: 4500

  # ---------------------------------------------------------------------------
  # Interface index & protocol family conversions
  # ---------------------------------------------------------------------------

  @doc """
  Converts a `Zeroconf` interface index (`0` for all interfaces, `n > 0` for a
  specific interface) to an `AvahiIfIndex` (`-1` for all, `n` otherwise).
  """
  @spec interface_from_index(non_neg_integer()) :: integer()
  def interface_from_index(0), do: -1
  def interface_from_index(n) when is_integer(n) and n > 0, do: n

  @doc """
  Converts an `AvahiIfIndex` (`-1` or `0` for unspecified, `n > 0` for a
  specific interface) to a `Zeroconf` interface index (`0` or `n`).
  """
  @spec index_from_interface(integer()) :: non_neg_integer()
  def index_from_interface(-1), do: 0
  def index_from_interface(n) when is_integer(n) and n >= 0, do: n

  @doc """
  Converts a `Zeroconf` address family (`:inet`, `:inet6`, or `:any`) to an
  `AvahiProtocol` integer (`0`, `1`, or `-1`).
  """
  @spec proto_from_family(family()) :: avahi_protocol()
  def proto_from_family(:inet), do: 0
  def proto_from_family(:inet6), do: 1
  def proto_from_family(:any), do: -1

  @doc """
  Alias for `proto_from_family/1`.
  """
  @spec family_to_proto(family()) :: avahi_protocol()
  def family_to_proto(family), do: proto_from_family(family)

  @doc """
  Converts an `AvahiProtocol` integer (`0`, `1`, `-1`) to `{:ok, family}` or
  `{:error, :invalid_protocol}`.
  """
  @spec family_from_proto(term()) :: {:ok, family()} | {:error, :invalid_protocol}
  def family_from_proto(0), do: {:ok, :inet}
  def family_from_proto(1), do: {:ok, :inet6}
  def family_from_proto(-1), do: {:ok, :any}
  def family_from_proto(_), do: {:error, :invalid_protocol}

  # ---------------------------------------------------------------------------
  # State & domain browser enum conversions
  # ---------------------------------------------------------------------------

  @doc """
  Decodes an `AvahiEntryGroupState` integer (`0..4`) to an atom.
  """
  @spec decode_entry_group_state(term()) ::
          {:ok, entry_group_state()} | {:error, :unknown_entry_group_state}
  def decode_entry_group_state(0), do: {:ok, :uncommitted}
  def decode_entry_group_state(1), do: {:ok, :registering}
  def decode_entry_group_state(2), do: {:ok, :established}
  def decode_entry_group_state(3), do: {:ok, :collision}
  def decode_entry_group_state(4), do: {:ok, :failure}
  def decode_entry_group_state(_), do: {:error, :unknown_entry_group_state}

  @doc """
  Encodes an entry group state atom to its `AvahiEntryGroupState` integer.
  """
  @spec encode_entry_group_state(entry_group_state()) :: 0..4
  def encode_entry_group_state(:uncommitted), do: 0
  def encode_entry_group_state(:registering), do: 1
  def encode_entry_group_state(:established), do: 2
  def encode_entry_group_state(:collision), do: 3
  def encode_entry_group_state(:failure), do: 4

  @doc """
  Decodes an `AvahiServerState` integer (`0..4`) to an atom.
  """
  @spec decode_server_state(term()) :: {:ok, server_state()} | {:error, :unknown_server_state}
  def decode_server_state(0), do: {:ok, :invalid}
  def decode_server_state(1), do: {:ok, :registering}
  def decode_server_state(2), do: {:ok, :running}
  def decode_server_state(3), do: {:ok, :collision}
  def decode_server_state(4), do: {:ok, :failure}
  def decode_server_state(_), do: {:error, :unknown_server_state}

  @doc """
  Encodes a domain browser type atom to its `AvahiDomainBrowserType` integer.
  """
  @spec encode_domain_browser_type(domain_browser_type()) :: 0..4
  def encode_domain_browser_type(:browse), do: 0
  def encode_domain_browser_type(:browse_default), do: 1
  def encode_domain_browser_type(:register), do: 2
  def encode_domain_browser_type(:register_default), do: 3
  def encode_domain_browser_type(:browse_legacy), do: 4

  # ---------------------------------------------------------------------------
  # DNS RR class & type conversions
  # ---------------------------------------------------------------------------

  @doc """
  Encodes a `Zeroconf` DNS class (`:in` or `0..65_535`) to a `uint16`.
  """
  @spec encode_rr_class(term()) :: {:ok, 0..65_535} | {:error, :invalid_rr_class}
  def encode_rr_class(:in), do: {:ok, 1}
  def encode_rr_class(n) when is_integer(n) and n >= 0 and n <= 65_535, do: {:ok, n}
  def encode_rr_class(_), do: {:error, :invalid_rr_class}

  @doc """
  Decodes a DNS class `uint16` to `:in` or the raw integer.
  """
  @spec decode_rr_class(0..65_535) :: rr_class()
  def decode_rr_class(1), do: :in
  def decode_rr_class(n) when is_integer(n) and n >= 0 and n <= 65_535, do: n

  @doc """
  Encodes a `Zeroconf` DNS record type atom or `0..65_535` integer to a `uint16`.
  """
  @spec encode_rr_type(term()) :: {:ok, 0..65_535} | {:error, :invalid_rr_type}
  def encode_rr_type(:a), do: {:ok, 1}
  def encode_rr_type(:ns), do: {:ok, 2}
  def encode_rr_type(:cname), do: {:ok, 5}
  def encode_rr_type(:soa), do: {:ok, 6}
  def encode_rr_type(:ptr), do: {:ok, 12}
  def encode_rr_type(:hinfo), do: {:ok, 13}
  def encode_rr_type(:mx), do: {:ok, 15}
  def encode_rr_type(:txt), do: {:ok, 16}
  def encode_rr_type(:aaaa), do: {:ok, 28}
  def encode_rr_type(:srv), do: {:ok, 33}
  def encode_rr_type(n) when is_integer(n) and n >= 0 and n <= 65_535, do: {:ok, n}
  def encode_rr_type(_), do: {:error, :invalid_rr_type}

  @doc """
  Decodes a DNS record type `uint16` to a known atom or the raw integer.
  """
  @spec decode_rr_type(0..65_535) :: rr_type()
  def decode_rr_type(1), do: :a
  def decode_rr_type(2), do: :ns
  def decode_rr_type(5), do: :cname
  def decode_rr_type(6), do: :soa
  def decode_rr_type(12), do: :ptr
  def decode_rr_type(13), do: :hinfo
  def decode_rr_type(15), do: :mx
  def decode_rr_type(16), do: :txt
  def decode_rr_type(28), do: :aaaa
  def decode_rr_type(33), do: :srv
  def decode_rr_type(n) when is_integer(n) and n >= 0 and n <= 65_535, do: n

  # ---------------------------------------------------------------------------
  # Publish & lookup flag encoders / decoders
  # ---------------------------------------------------------------------------

  @doc """
  Encodes general `AvahiPublishFlags` from a keyword list of boolean options.

  Supported keys: `:unique`, `:no_probe`, `:no_announce`, `:allow_multiple`,
  `:shared` (alias for `:allow_multiple`), `:no_reverse`, `:no_cookie`,
  `:update`, `:use_wide_area`, `:use_multicast`.

  Because Avahi rejects setting both `AVAHI_PUBLISH_USE_WIDE_AREA` and
  `AVAHI_PUBLISH_USE_MULTICAST` together, setting both clears both so Avahi
  selects the transport automatically.
  """
  @spec publish_flags(keyword()) :: non_neg_integer()
  def publish_flags(opts \\ []) do
    allow_multiple? = opt_true?(opts, :allow_multiple) or opt_true?(opts, :shared)

    0
    |> maybe_bit(opt_true?(opts, :unique), 1)
    |> maybe_bit(opt_true?(opts, :no_probe), 2)
    |> maybe_bit(opt_true?(opts, :no_announce), 4)
    |> maybe_bit(allow_multiple?, 8)
    |> maybe_bit(opt_true?(opts, :no_reverse), 16)
    |> maybe_bit(opt_true?(opts, :no_cookie), 32)
    |> maybe_bit(opt_true?(opts, :update), 64)
    |> maybe_transport_bits(
      opt_true?(opts, :use_wide_area),
      opt_true?(opts, :use_multicast),
      128,
      256
    )
  end

  @doc """
  Encodes publish flags valid for `EntryGroup.AddService` (`NO_COOKIE`,
  `UPDATE`, `USE_WIDE_AREA`, `USE_MULTICAST`).
  """
  @spec service_publish_flags(keyword()) :: non_neg_integer()
  def service_publish_flags(opts \\ []) do
    0
    |> maybe_bit(opt_true?(opts, :no_cookie), 32)
    |> maybe_bit(opt_true?(opts, :update), 64)
    |> maybe_transport_bits(
      opt_true?(opts, :use_wide_area),
      opt_true?(opts, :use_multicast),
      128,
      256
    )
  end

  @doc """
  Encodes publish flags valid for `EntryGroup.AddAddress` (host alias
  registrations).

  Always sets `AVAHI_PUBLISH_NO_REVERSE` (`16`) so host aliases never
  overwrite the host's reverse PTR mapping.

  Only emits flags accepted by `avahi_server_add_address`: `NO_REVERSE`,
  `NO_PROBE`, `NO_ANNOUNCE`, `UPDATE`, `USE_WIDE_AREA`, `USE_MULTICAST`.
  In upstream `avahi-core/entry.c`, `avahi_server_add_address` rejects
  `AVAHI_PUBLISH_UNIQUE` and `AVAHI_PUBLISH_ALLOW_MULTIPLE` with
  `AVAHI_ERR_INVALID_FLAGS` and applies them internally.
  """
  @spec alias_publish_flags(keyword()) :: non_neg_integer()
  def alias_publish_flags(opts \\ []) do
    16
    |> maybe_bit(opt_true?(opts, :no_probe), 2)
    |> maybe_bit(opt_true?(opts, :no_announce), 4)
    |> maybe_bit(opt_true?(opts, :update), 64)
    |> maybe_transport_bits(
      opt_true?(opts, :use_wide_area),
      opt_true?(opts, :use_multicast),
      128,
      256
    )
  end

  @doc """
  Encodes publish flags valid for `EntryGroup.AddRecord` (raw DNS records).

  - `shared: true` sets `AVAHI_PUBLISH_ALLOW_MULTIPLE` (`8`) and omits
    `AVAHI_PUBLISH_UNIQUE` (`1`).
  - `shared: false` (default) sets `AVAHI_PUBLISH_UNIQUE` (`1`) and omits
    `AVAHI_PUBLISH_ALLOW_MULTIPLE` (`8`).
  - `update: true` sets `AVAHI_PUBLISH_UPDATE` (`64`).
  - Also supports `:no_probe`, `:no_announce`, `:use_wide_area`,
    `:use_multicast`.
  """
  @spec record_publish_flags(keyword()) :: non_neg_integer()
  def record_publish_flags(opts \\ []) do
    shared? = opt_true?(opts, :shared) or opt_true?(opts, :allow_multiple)

    0
    |> maybe_bit(not shared?, 1)
    |> maybe_bit(opt_true?(opts, :no_probe), 2)
    |> maybe_bit(opt_true?(opts, :no_announce), 4)
    |> maybe_bit(shared?, 8)
    |> maybe_bit(opt_true?(opts, :update), 64)
    |> maybe_transport_bits(
      opt_true?(opts, :use_wide_area),
      opt_true?(opts, :use_multicast),
      128,
      256
    )
  end

  @doc """
  Encodes `AvahiLookupFlags` from a keyword list of boolean options
  (`:use_wide_area`, `:use_multicast`, `:no_txt`, `:no_address`).

  Setting both `:use_wide_area` and `:use_multicast` clears both bits so
  Avahi selects the transport automatically instead of rejecting the mask.
  """
  @spec lookup_flags(keyword()) :: non_neg_integer()
  def lookup_flags(opts \\ []) do
    0
    |> maybe_transport_bits(
      opt_true?(opts, :use_wide_area),
      opt_true?(opts, :use_multicast),
      1,
      2
    )
    |> maybe_bit(opt_true?(opts, :no_txt), 4)
    |> maybe_bit(opt_true?(opts, :no_address), 8)
  end

  @doc """
  Decodes an `AvahiPublishFlags` integer bitmask into a list of flag atoms.
  """
  @spec decode_publish_flags(term()) :: [publish_flag()]
  def decode_publish_flags(mask) when is_integer(mask) and mask >= 0 do
    []
    |> maybe_prepend_flag(mask, 256, :use_multicast)
    |> maybe_prepend_flag(mask, 128, :use_wide_area)
    |> maybe_prepend_flag(mask, 64, :update)
    |> maybe_prepend_flag(mask, 32, :no_cookie)
    |> maybe_prepend_flag(mask, 16, :no_reverse)
    |> maybe_prepend_flag(mask, 8, :allow_multiple)
    |> maybe_prepend_flag(mask, 4, :no_announce)
    |> maybe_prepend_flag(mask, 2, :no_probe)
    |> maybe_prepend_flag(mask, 1, :unique)
  end

  def decode_publish_flags(_), do: []

  @doc """
  Decodes an `AvahiLookupFlags` integer bitmask into a list of flag atoms.
  """
  @spec decode_lookup_flags(term()) :: [lookup_flag()]
  def decode_lookup_flags(mask) when is_integer(mask) and mask >= 0 do
    []
    |> maybe_prepend_flag(mask, 8, :no_address)
    |> maybe_prepend_flag(mask, 4, :no_txt)
    |> maybe_prepend_flag(mask, 2, :use_multicast)
    |> maybe_prepend_flag(mask, 1, :use_wide_area)
  end

  def decode_lookup_flags(_), do: []

  @doc """
  Decodes an `AvahiLookupResultFlags` integer bitmask into a list of flag atoms.
  """
  @spec decode_lookup_result_flags(term()) :: [lookup_result_flag()]
  def decode_lookup_result_flags(mask) when is_integer(mask) and mask >= 0 do
    []
    |> maybe_prepend_flag(mask, 32, :static)
    |> maybe_prepend_flag(mask, 16, :our_own)
    |> maybe_prepend_flag(mask, 8, :local)
    |> maybe_prepend_flag(mask, 4, :multicast)
    |> maybe_prepend_flag(mask, 2, :wide_area)
    |> maybe_prepend_flag(mask, 1, :cached)
  end

  def decode_lookup_result_flags(_), do: []

  @doc """
  Masks publish flags to the subset valid for `EntryGroup.AddServiceSubtype`
  (`USE_WIDE_AREA | USE_MULTICAST`).
  """
  @spec subtype_publish_flags(non_neg_integer()) :: non_neg_integer()
  def subtype_publish_flags(flags) when is_integer(flags) and flags >= 0 do
    band(flags, 384)
  end

  @doc """
  Masks publish flags to the subset valid for `EntryGroup.UpdateServiceTxt`
  (`NO_COOKIE | USE_WIDE_AREA | USE_MULTICAST`).
  """
  @spec update_txt_publish_flags(non_neg_integer()) :: non_neg_integer()
  def update_txt_publish_flags(flags) when is_integer(flags) and flags >= 0 do
    band(flags, 416)
  end

  # ---------------------------------------------------------------------------
  # Pure internal helpers
  # ---------------------------------------------------------------------------

  defp opt_true?([{key, true} | _rest], key), do: true
  defp opt_true?([{key, _other} | _rest], key), do: false
  defp opt_true?([_pair | rest], key), do: opt_true?(rest, key)
  defp opt_true?(_, _key), do: false

  defp maybe_bit(acc, true, bit), do: bor(acc, bit)
  defp maybe_bit(acc, false, _bit), do: acc

  defp maybe_transport_bits(acc, true, true, _wa_bit, _mc_bit), do: acc
  defp maybe_transport_bits(acc, true, false, wa_bit, _mc_bit), do: bor(acc, wa_bit)
  defp maybe_transport_bits(acc, false, true, _wa_bit, mc_bit), do: bor(acc, mc_bit)
  defp maybe_transport_bits(acc, false, false, _wa_bit, _mc_bit), do: acc

  defp maybe_prepend_flag(acc, mask, bit, flag) do
    if band(mask, bit) == bit, do: [flag | acc], else: acc
  end
end
