defmodule Zeroconf.Avahi.Codec.FlagsTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.Flags

  describe "Avahi C header constants" do
    test "interface and protocol constants match avahi-common/address.h" do
      assert Flags.if_unspec() == -1
      assert Flags.proto_inet() == 0
      assert Flags.proto_inet6() == 1
      assert Flags.proto_unspec() == -1
    end

    test "publish flag constants match avahi-common/defs.h" do
      assert Flags.publish_unique() == 1
      assert Flags.publish_no_probe() == 2
      assert Flags.publish_no_announce() == 4
      assert Flags.publish_allow_multiple() == 8
      assert Flags.publish_no_reverse() == 16
      assert Flags.publish_no_cookie() == 32
      assert Flags.publish_update() == 64
      assert Flags.publish_use_wide_area() == 128
      assert Flags.publish_use_multicast() == 256
    end

    test "lookup and lookup result flag constants match avahi-common/defs.h" do
      assert Flags.lookup_use_wide_area() == 1
      assert Flags.lookup_use_multicast() == 2
      assert Flags.lookup_no_txt() == 4
      assert Flags.lookup_no_address() == 8

      assert Flags.lookup_result_cached() == 1
      assert Flags.lookup_result_wide_area() == 2
      assert Flags.lookup_result_multicast() == 4
      assert Flags.lookup_result_local() == 8
      assert Flags.lookup_result_our_own() == 16
      assert Flags.lookup_result_static() == 32
    end

    test "entry group, server, browser, resolver, and domain browser constants" do
      assert Flags.entry_group_uncommitted() == 0
      assert Flags.entry_group_registering() == 1
      assert Flags.entry_group_established() == 2
      assert Flags.entry_group_collision() == 3
      assert Flags.entry_group_failure() == 4

      assert Flags.server_invalid() == 0
      assert Flags.server_registering() == 1
      assert Flags.server_running() == 2
      assert Flags.server_collision() == 3
      assert Flags.server_failure() == 4

      assert Flags.browser_new() == 0
      assert Flags.browser_remove() == 1
      assert Flags.browser_cache_exhausted() == 2
      assert Flags.browser_all_for_now() == 3
      assert Flags.browser_failure() == 4

      assert Flags.resolver_found() == 0
      assert Flags.resolver_failure() == 1

      assert Flags.domain_browser_browse() == 0
      assert Flags.domain_browser_browse_default() == 1
      assert Flags.domain_browser_register() == 2
      assert Flags.domain_browser_register_default() == 3
      assert Flags.domain_browser_browse_legacy() == 4
    end

    test "DNS class, type, and default TTL constants match avahi-common/defs.h" do
      assert Flags.dns_class_in() == 1
      assert Flags.dns_type_a() == 1
      assert Flags.dns_type_ns() == 2
      assert Flags.dns_type_cname() == 5
      assert Flags.dns_type_soa() == 6
      assert Flags.dns_type_ptr() == 12
      assert Flags.dns_type_hinfo() == 13
      assert Flags.dns_type_mx() == 15
      assert Flags.dns_type_txt() == 16
      assert Flags.dns_type_aaaa() == 28
      assert Flags.dns_type_srv() == 33
      assert Flags.default_ttl_host_name() == 120
      assert Flags.default_ttl() == 4500
    end
  end

  describe "interface and protocol conversions" do
    test "interface_from_index/1 and index_from_interface/1 round-trip" do
      assert Flags.interface_from_index(0) == -1
      assert Flags.interface_from_index(1) == 1
      assert Flags.interface_from_index(42) == 42

      assert Flags.index_from_interface(-1) == 0
      assert Flags.index_from_interface(0) == 0
      assert Flags.index_from_interface(42) == 42
    end

    test "family and protocol conversions" do
      assert Flags.proto_from_family(:inet) == 0
      assert Flags.proto_from_family(:inet6) == 1
      assert Flags.proto_from_family(:any) == -1

      assert Flags.family_to_proto(:inet) == 0
      assert Flags.family_to_proto(:inet6) == 1
      assert Flags.family_to_proto(:any) == -1

      assert Flags.family_from_proto(0) == {:ok, :inet}
      assert Flags.family_from_proto(1) == {:ok, :inet6}
      assert Flags.family_from_proto(-1) == {:ok, :any}
      assert Flags.family_from_proto(2) == {:error, :invalid_protocol}
      assert Flags.family_from_proto(:bad) == {:error, :invalid_protocol}
    end
  end

  describe "state and DNS RR conversions" do
    test "entry group state encode/decode round-trip" do
      for {atom, code} <- [
            uncommitted: 0,
            registering: 1,
            established: 2,
            collision: 3,
            failure: 4
          ] do
        assert Flags.encode_entry_group_state(atom) == code
        assert Flags.decode_entry_group_state(code) == {:ok, atom}
      end

      assert Flags.decode_entry_group_state(-1) == {:error, :unknown_entry_group_state}
      assert Flags.decode_entry_group_state(5) == {:error, :unknown_entry_group_state}
      assert Flags.decode_entry_group_state("2") == {:error, :unknown_entry_group_state}
    end

    test "server state decode" do
      assert Flags.decode_server_state(0) == {:ok, :invalid}
      assert Flags.decode_server_state(1) == {:ok, :registering}
      assert Flags.decode_server_state(2) == {:ok, :running}
      assert Flags.decode_server_state(3) == {:ok, :collision}
      assert Flags.decode_server_state(4) == {:ok, :failure}
      assert Flags.decode_server_state(99) == {:error, :unknown_server_state}
    end

    test "domain browser type encoding" do
      assert Flags.encode_domain_browser_type(:browse) == 0
      assert Flags.encode_domain_browser_type(:browse_default) == 1
      assert Flags.encode_domain_browser_type(:register) == 2
      assert Flags.encode_domain_browser_type(:register_default) == 3
      assert Flags.encode_domain_browser_type(:browse_legacy) == 4
    end

    test "DNS class and type encode/decode" do
      assert Flags.encode_rr_class(:in) == {:ok, 1}
      assert Flags.encode_rr_class(255) == {:ok, 255}
      assert Flags.encode_rr_class(-1) == {:error, :invalid_rr_class}
      assert Flags.encode_rr_class(65_536) == {:error, :invalid_rr_class}
      assert Flags.encode_rr_class(:bad) == {:error, :invalid_rr_class}

      assert Flags.decode_rr_class(1) == :in
      assert Flags.decode_rr_class(3) == 3

      for {atom, code} <- [
            a: 1,
            ns: 2,
            cname: 5,
            soa: 6,
            ptr: 12,
            hinfo: 13,
            mx: 15,
            txt: 16,
            aaaa: 28,
            srv: 33
          ] do
        assert Flags.encode_rr_type(atom) == {:ok, code}
        assert Flags.decode_rr_type(code) == atom
      end

      assert Flags.encode_rr_type(99) == {:ok, 99}
      assert Flags.decode_rr_type(99) == 99
      assert Flags.encode_rr_type(:unknown) == {:error, :invalid_rr_type}
      assert Flags.encode_rr_type(70_000) == {:error, :invalid_rr_type}
    end
  end

  describe "publish and lookup flag encoders/decoders" do
    test "publish_flags/1 encodes options and resolves transport conflict" do
      assert Flags.publish_flags() == 0
      assert Flags.publish_flags(unique: true, no_reverse: true) == 17
      assert Flags.publish_flags(shared: true) == Flags.publish_allow_multiple()
      assert Flags.publish_flags(shared: false) == 0
      assert Flags.publish_flags(use_wide_area: true) == Flags.publish_use_wide_area()
      assert Flags.publish_flags(use_multicast: true) == Flags.publish_use_multicast()
      assert Flags.publish_flags(use_wide_area: true, use_multicast: true) == 0

      # First duplicate key wins like Keyword.get/3
      assert Flags.publish_flags(shared: false, shared: true) == 0
      assert Flags.publish_flags(shared: true, shared: false) == Flags.publish_allow_multiple()
    end

    test "alias_publish_flags/1 always sets AVAHI_PUBLISH_NO_REVERSE and never sets invalid bits" do
      assert Flags.alias_publish_flags() == Flags.publish_no_reverse()
      assert Flags.alias_publish_flags(no_reverse: false) == Flags.publish_no_reverse()
      assert Flags.alias_publish_flags(shared: true) == Flags.publish_no_reverse()

      flags = Flags.alias_publish_flags(no_probe: true, update: true, use_multicast: true)
      assert band(flags, Flags.publish_no_reverse()) == Flags.publish_no_reverse()
      assert band(flags, Flags.publish_no_probe()) == Flags.publish_no_probe()
      assert band(flags, Flags.publish_update()) == Flags.publish_update()
      assert band(flags, Flags.publish_use_multicast()) == Flags.publish_use_multicast()
      assert band(flags, Flags.publish_unique()) == 0
      assert band(flags, Flags.publish_allow_multiple()) == 0
    end

    test "record_publish_flags/1 distinguishes shared: true vs shared: false" do
      assert Flags.record_publish_flags() == Flags.publish_unique()
      assert Flags.record_publish_flags(shared: false) == Flags.publish_unique()
      assert Flags.record_publish_flags(shared: true) == Flags.publish_allow_multiple()

      updated_shared = Flags.record_publish_flags(shared: true, update: true)
      assert updated_shared == Flags.publish_allow_multiple() + Flags.publish_update()
    end

    test "service_publish_flags/1 only emits AddService-valid bits" do
      assert Flags.service_publish_flags() == 0

      flags =
        Flags.service_publish_flags(
          no_cookie: true,
          update: true,
          unique: true,
          no_reverse: true,
          use_multicast: true
        )

      assert flags ==
               Flags.publish_no_cookie() + Flags.publish_update() + Flags.publish_use_multicast()
    end

    test "subtype_publish_flags/1 and update_txt_publish_flags/1 mask to valid subsets" do
      all = 511
      assert Flags.subtype_publish_flags(all) == 384
      assert Flags.update_txt_publish_flags(all) == 416
    end

    test "lookup_flags/1 encodes options and clears conflicting transport flags" do
      assert Flags.lookup_flags() == 0
      assert Flags.lookup_flags(no_txt: true, no_address: true) == 12
      assert Flags.lookup_flags(use_wide_area: true) == 1
      assert Flags.lookup_flags(use_multicast: true) == 2
      assert Flags.lookup_flags(use_wide_area: true, use_multicast: true, no_txt: true) == 4
    end

    test "decode_publish_flags/1, decode_lookup_flags/1, decode_lookup_result_flags/1" do
      assert Flags.decode_publish_flags(0) == []
      assert Flags.decode_publish_flags(-1) == []
      assert Flags.decode_publish_flags(:bad) == []

      assert Flags.decode_publish_flags(511) == [
               :unique,
               :no_probe,
               :no_announce,
               :allow_multiple,
               :no_reverse,
               :no_cookie,
               :update,
               :use_wide_area,
               :use_multicast
             ]

      assert Flags.decode_lookup_flags(15) == [
               :use_wide_area,
               :use_multicast,
               :no_txt,
               :no_address
             ]

      assert Flags.decode_lookup_flags(:bad) == []

      assert Flags.decode_lookup_result_flags(63) == [
               :cached,
               :wide_area,
               :multicast,
               :local,
               :our_own,
               :static
             ]

      assert Flags.decode_lookup_result_flags(:bad) == []
    end
  end
end
