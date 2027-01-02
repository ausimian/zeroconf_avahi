defmodule Zeroconf.Avahi.IntegrationTest do
  use ExUnit.Case, async: false

  @moduletag :avahi

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.DBus.Rebus, as: RebusTransport
  alias Zeroconf.Codec.{Rdata, Txt}
  alias Zeroconf.{Error, Instance, Record, Service}

  @receive_timeout 5_000
  @resolve_timeout 5_000

  describe "Linux OS auto-detection" do
    test "Zeroconf.start_link/0 auto-selects Zeroconf.Avahi on Linux and operates against avahi-daemon" do
      assert {:unix, :linux} = :os.type()

      zc = start_zeroconf([])
      token = unique_token()
      svc_name = "zc-auto-#{token}"
      svc_type = unique_service_type(token)

      assert {:ok, reg_ref, %Service{name: ^svc_name, type: ^svc_type, port: 4100}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4100,
                 txt: [{"auto", "true"}]
               )

      assert {:ok, browse_ref} = Zeroconf.browse_services(zc, svc_type, into: self())
      instance = wait_for_service_added(browse_ref, svc_name, svc_type)

      assert {:ok, %Service{name: ^svc_name, port: 4100, host: host} = resolved} =
               Zeroconf.resolve_service(zc, instance, timeout: @resolve_timeout)

      assert is_binary(host) and String.ends_with?(host, ".local")
      assert [ip] = Enum.take(resolved.addresses, 1)
      assert valid_ip?(ip)

      assert :ok = Zeroconf.cancel(zc, browse_ref)
      assert :ok = Zeroconf.cancel(zc, reg_ref)
    end
  end

  describe "live avahi-daemon integration" do
    test "publishes a service, browses it (including subtype), and resolves SRV, TXT, and IP stream" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      svc_name = "zc-pub-#{token}"
      svc_type = unique_service_type(token)
      expected_txt = ["first", "flag", {"empty", ""}, {"bin", <<0, 1, 255>>}, {"version", "1"}]

      assert {:ok, reg_ref,
              %Service{name: ^svc_name, type: ^svc_type, domain: "local", port: 4321}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4321,
                 txt: expected_txt,
                 subtypes: ["_admin"]
               )

      assert {:ok, browse_ref} =
               Zeroconf.browse_services(zc, svc_type, domain: "local", into: self())

      instance = wait_for_service_added(browse_ref, svc_name, svc_type)
      refute_receive {^browse_ref, :all_for_now}, 100
      refute_receive {^browse_ref, :done}, 20

      assert %Instance{
               name: ^svc_name,
               type: ^svc_type,
               domain: "local",
               interface_index: if_idx
             } = instance

      assert if_idx > 0

      assert {:ok, sub_ref} =
               Zeroconf.browse_services(zc, svc_type,
                 domain: "local",
                 subtype: "_admin",
                 into: self()
               )

      assert %Instance{name: ^svc_name, type: ^svc_type, domain: "local"} =
               wait_for_service_added(sub_ref, svc_name, svc_type)

      assert {:ok, %Service{} = resolved} =
               Zeroconf.resolve_service(zc, instance, timeout: @resolve_timeout)

      assert resolved.name == svc_name
      assert resolved.type == svc_type
      assert resolved.domain == "local"
      assert resolved.port == 4321
      assert resolved.interface_index == if_idx
      assert is_binary(resolved.host) and String.ends_with?(resolved.host, ".local")
      assert strip_avahi_cookie(resolved.txt) == expected_txt

      fqdn = "#{svc_name}.#{svc_type}.local"
      raw_txt = wait_for_raw_txt(zc, fqdn, expected_txt)
      assert strip_avahi_cookie(resolved.txt) == raw_txt

      assert [ip] = Enum.take(resolved.addresses, 1)
      assert valid_ip?(ip)

      assert :ok = Zeroconf.cancel(zc, sub_ref)
      assert :ok = Zeroconf.cancel(zc, browse_ref)
      assert :ok = Zeroconf.cancel(zc, reg_ref)
    end

    test "updates service TXT in place and reflects the update in resolve_service/3 and query_record/4" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      svc_name = "zc-txt-#{token}"
      svc_type = unique_service_type(token)

      initial_txt = ["first", "initial", {"empty", ""}, {"bin", <<0, 1, 255>>}, {"version", "1"}]

      assert {:ok, reg_ref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4322,
                 txt: initial_txt
               )

      assert {:ok, browse_ref} = Zeroconf.browse_services(zc, svc_type, into: self())
      instance = wait_for_service_added(browse_ref, svc_name, svc_type)
      assert :ok = Zeroconf.cancel(zc, browse_ref)

      fqdn = "#{svc_name}.#{svc_type}.local"

      assert {:ok, %Service{txt: initial_resolved}} =
               Zeroconf.resolve_service(zc, instance, timeout: @resolve_timeout)

      initial_raw_txt = wait_for_raw_txt(zc, fqdn, initial_txt)
      assert strip_avahi_cookie(initial_resolved) == initial_raw_txt
      assert initial_raw_txt == initial_txt

      updated_txt = [{"version", "2"}, {"bin", <<255, 0, 42>>}, {"empty", ""}, "updated", "last"]
      assert :ok = Zeroconf.update_service_txt(zc, reg_ref, updated_txt)

      updated_resolved =
        eventually_value(fn -> resolve_matching_txt(zc, instance, updated_txt) end)

      updated_raw_txt = wait_for_raw_txt(zc, fqdn, updated_txt)
      assert strip_avahi_cookie(updated_resolved) == updated_raw_txt
      assert updated_raw_txt == updated_txt

      assert :ok = Zeroconf.cancel(zc, reg_ref)
    end

    test "registers IPv4 and IPv6 .local host aliases without overwriting reverse PTR mappings" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      static_alias4 = "zc-alias4-#{token}.local"
      static_ip4 = {192, 0, 2, 42}
      static_alias6 = "zc-alias6-#{token}.local"
      static_ip6 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0042}

      assert {:ok, alias4_ref} = Zeroconf.register_alias(zc, static_alias4, static_ip4, ttl: 180)
      assert {:ok, alias6_ref} = Zeroconf.register_alias(zc, static_alias6, static_ip6, ttl: 180)

      assert [^static_ip4] =
               zc
               |> Zeroconf.resolve_host(static_alias4, timeout: @resolve_timeout, family: :inet)
               |> Enum.take(1)

      assert [^static_ip6] =
               zc
               |> Zeroconf.resolve_host(static_alias6, timeout: @resolve_timeout, family: :inet6)
               |> Enum.take(1)

      # Also alias the daemon's own active local IPv4 (and any global IPv6) to verify
      # AddRecord publishes only forward A/AAAA and never creates or overwrites reverse PTRs.
      {host_name, host_ip4} = discover_local_host_ip(zc, token)
      host_alias4 = "zc-host-alias4-#{token}.local"

      assert {:ok, host_alias4_ref} = Zeroconf.register_alias(zc, host_alias4, host_ip4)

      assert [^host_ip4] =
               zc
               |> Zeroconf.resolve_host(host_alias4, timeout: @resolve_timeout, family: :inet)
               |> Enum.take(1)

      assert {:ok, reversed_host4} =
               Zeroconf.resolve_address(zc, host_ip4, timeout: @resolve_timeout)

      assert matches_host?(reversed_host4, host_name)
      refute String.downcase(reversed_host4) == String.downcase(host_alias4)

      host_alias6_refs =
        for {host_ip6, idx} <- Enum.with_index(discover_global_ipv6_ips(zc, host_name)) do
          host_alias6 = "zc-host-alias6-#{idx}-#{token}.local"
          assert {:ok, ref} = Zeroconf.register_alias(zc, host_alias6, host_ip6)

          assert [^host_ip6] =
                   zc
                   |> Zeroconf.resolve_host(host_alias6,
                     timeout: @resolve_timeout,
                     family: :inet6
                   )
                   |> Enum.take(1)

          assert {:ok, reversed_host6} =
                   Zeroconf.resolve_address(zc, host_ip6, timeout: @resolve_timeout)

          assert matches_host?(reversed_host6, host_name)
          refute String.downcase(reversed_host6) == String.downcase(host_alias6)
          ref
        end

      Enum.each(host_alias6_refs, &assert(:ok == Zeroconf.cancel(zc, &1)))
      assert :ok = Zeroconf.cancel(zc, host_alias4_ref)
      assert :ok = Zeroconf.cancel(zc, alias6_ref)
      assert :ok = Zeroconf.cancel(zc, alias4_ref)
    end

    test "register_alias honors unique collisions, shared multi-address, update_record, and cancellation for IPv4 and IPv6" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()

      # 1. IPv4 unique alias (default shared: false): collision, live update_record, and withdrawal
      u4_alias = "zc-u4-#{token}.local"
      ip4_1 = {192, 0, 2, 141}
      ip4_2 = {192, 0, 2, 142}
      {:ok, rdata4_1} = Rdata.encode_a(ip4_1)
      {:ok, rdata4_2} = Rdata.encode_a(ip4_2)

      assert {:ok, u4_ref} = Zeroconf.register_alias(zc, u4_alias, ip4_1, ttl: 180)
      assert {:error, :collision} = Zeroconf.register_alias(zc, u4_alias, ip4_2, ttl: 180)

      assert MapSet.new(Zeroconf.resolve_host(zc, u4_alias, family: :inet, timeout: 1_500)) ==
               MapSet.new([ip4_1])

      assert [%Record{name: ^u4_alias, type: :a, rdata: ^rdata4_1}] =
               zc
               |> Zeroconf.query_record(u4_alias, :a, timeout: 1_500)
               |> Enum.uniq_by(& &1.rdata)

      assert :ok = Zeroconf.update_record(zc, u4_ref, rdata4_2, ttl: 60)

      # Wait for RFC 6762 §10.1 1-second goodbye cache expiry to clear the old A record.
      eventually_value(fn ->
        ips = MapSet.new(Zeroconf.resolve_host(zc, u4_alias, family: :inet, timeout: 500))
        if ips == MapSet.new([ip4_2]), do: {:ok, ips}, else: :retry
      end)

      assert [%Record{name: ^u4_alias, type: :a, rdata: ^rdata4_2}] =
               zc
               |> Zeroconf.query_record(u4_alias, :a, timeout: 1_500)
               |> Enum.uniq_by(& &1.rdata)

      assert :ok = Zeroconf.cancel(zc, u4_ref)

      eventually_value(fn ->
        case Enum.to_list(Zeroconf.resolve_host(zc, u4_alias, family: :inet, timeout: 300)) do
          [] -> {:ok, :withdrawn}
          _still_cached -> :retry
        end
      end)

      # 2. IPv6 unique alias (default shared: false): collision, live update_record, and withdrawal
      u6_alias = "zc-u6-#{token}.local"
      ip6_1 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0141}
      ip6_2 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0142}
      {:ok, rdata6_1} = Rdata.encode_aaaa(ip6_1)
      {:ok, rdata6_2} = Rdata.encode_aaaa(ip6_2)

      assert {:ok, u6_ref} = Zeroconf.register_alias(zc, u6_alias, ip6_1, ttl: 180)
      assert {:error, :collision} = Zeroconf.register_alias(zc, u6_alias, ip6_2, ttl: 180)

      assert MapSet.new(Zeroconf.resolve_host(zc, u6_alias, family: :inet6, timeout: 1_500)) ==
               MapSet.new([ip6_1])

      assert [%Record{name: ^u6_alias, type: :aaaa, rdata: ^rdata6_1}] =
               zc
               |> Zeroconf.query_record(u6_alias, :aaaa, timeout: 1_500)
               |> Enum.uniq_by(& &1.rdata)

      assert :ok = Zeroconf.update_record(zc, u6_ref, rdata6_2, ttl: 90)

      eventually_value(fn ->
        ips = MapSet.new(Zeroconf.resolve_host(zc, u6_alias, family: :inet6, timeout: 500))
        if ips == MapSet.new([ip6_2]), do: {:ok, ips}, else: :retry
      end)

      assert [%Record{name: ^u6_alias, type: :aaaa, rdata: ^rdata6_2}] =
               zc
               |> Zeroconf.query_record(u6_alias, :aaaa, timeout: 1_500)
               |> Enum.uniq_by(& &1.rdata)

      assert :ok = Zeroconf.cancel(zc, u6_ref)

      eventually_value(fn ->
        case Enum.to_list(Zeroconf.resolve_host(zc, u6_alias, family: :inet6, timeout: 300)) do
          [] -> {:ok, :withdrawn}
          _still_cached -> :retry
        end
      end)

      # 3. Shared IPv4 and IPv6 aliases (shared: true): multiple addresses coexist and resolve
      s4_alias = "zc-s4-#{token}.local"
      ip4_a = {192, 0, 2, 151}
      ip4_b = {192, 0, 2, 152}
      {:ok, rdata4_a} = Rdata.encode_a(ip4_a)
      {:ok, rdata4_b} = Rdata.encode_a(ip4_b)

      assert {:ok, s4_ref1} =
               Zeroconf.register_alias(zc, s4_alias, ip4_a, shared: true, ttl: 150)

      assert {:ok, s4_ref2} =
               Zeroconf.register_alias(zc, s4_alias, ip4_b, shared: true, ttl: 150)

      assert MapSet.new(Zeroconf.resolve_host(zc, s4_alias, family: :inet, timeout: 1_500)) ==
               MapSet.new([ip4_a, ip4_b])

      assert zc
             |> Zeroconf.query_record(s4_alias, :a, timeout: 1_500)
             |> MapSet.new(& &1.rdata) == MapSet.new([rdata4_a, rdata4_b])

      s6_alias = "zc-s6-#{token}.local"
      ip6_a = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0151}
      ip6_b = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0152}
      {:ok, rdata6_a} = Rdata.encode_aaaa(ip6_a)
      {:ok, rdata6_b} = Rdata.encode_aaaa(ip6_b)

      assert {:ok, s6_ref1} =
               Zeroconf.register_alias(zc, s6_alias, ip6_a, shared: true, ttl: 150)

      assert {:ok, s6_ref2} =
               Zeroconf.register_alias(zc, s6_alias, ip6_b, shared: true, ttl: 150)

      assert MapSet.new(Zeroconf.resolve_host(zc, s6_alias, family: :inet6, timeout: 1_500)) ==
               MapSet.new([ip6_a, ip6_b])

      assert zc
             |> Zeroconf.query_record(s6_alias, :aaaa, timeout: 1_500)
             |> MapSet.new(& &1.rdata) == MapSet.new([rdata6_a, rdata6_b])

      assert :ok = Zeroconf.cancel(zc, s6_ref2)
      assert :ok = Zeroconf.cancel(zc, s6_ref1)
      assert :ok = Zeroconf.cancel(zc, s4_ref2)
      assert :ok = Zeroconf.cancel(zc, s4_ref1)

      assert_clean_live_handles(zc, avahi_server)
    end

    test "update_record on shared aliases withdraws old addresses without stale leftovers for IPv4 and IPv6" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()

      # 1. IPv4 shared alias: register .141 and .143, update .141 -> .142, cancel both -> []
      sh4_alias = "zc-shupd4-#{token}.local"
      ip4_141 = {192, 0, 2, 141}
      ip4_142 = {192, 0, 2, 142}
      ip4_143 = {192, 0, 2, 143}
      {:ok, rdata4_142} = Rdata.encode_a(ip4_142)

      assert {:ok, sh4_ref1} = Zeroconf.register_alias(zc, sh4_alias, ip4_141, shared: true)
      assert {:ok, sh4_ref2} = Zeroconf.register_alias(zc, sh4_alias, ip4_143, shared: true)

      assert MapSet.new(Zeroconf.resolve_host(zc, sh4_alias, family: :inet, timeout: 1_500)) ==
               MapSet.new([ip4_141, ip4_143])

      assert :ok = Zeroconf.update_record(zc, sh4_ref1, rdata4_142, ttl: 60)

      eventually_value(fn ->
        ips = MapSet.new(Zeroconf.resolve_host(zc, sh4_alias, family: :inet, timeout: 500))
        if ips == MapSet.new([ip4_142, ip4_143]), do: {:ok, ips}, else: :retry
      end)

      assert :ok = Zeroconf.cancel(zc, sh4_ref1)
      assert :ok = Zeroconf.cancel(zc, sh4_ref2)

      eventually_value(fn ->
        case Enum.to_list(Zeroconf.resolve_host(zc, sh4_alias, family: :inet, timeout: 300)) do
          [] -> {:ok, :empty}
          _still_cached -> :retry
        end
      end)

      # 2. IPv6 shared alias: register ::141 and ::143, update ::141 -> ::142, cancel both -> []
      sh6_alias = "zc-shupd6-#{token}.local"
      ip6_141 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0141}
      ip6_142 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0142}
      ip6_143 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0143}
      {:ok, rdata6_142} = Rdata.encode_aaaa(ip6_142)

      assert {:ok, sh6_ref1} = Zeroconf.register_alias(zc, sh6_alias, ip6_141, shared: true)
      assert {:ok, sh6_ref2} = Zeroconf.register_alias(zc, sh6_alias, ip6_143, shared: true)

      assert MapSet.new(Zeroconf.resolve_host(zc, sh6_alias, family: :inet6, timeout: 1_500)) ==
               MapSet.new([ip6_141, ip6_143])

      assert :ok = Zeroconf.update_record(zc, sh6_ref1, rdata6_142, ttl: 60)

      eventually_value(fn ->
        ips = MapSet.new(Zeroconf.resolve_host(zc, sh6_alias, family: :inet6, timeout: 500))
        if ips == MapSet.new([ip6_142, ip6_143]), do: {:ok, ips}, else: :retry
      end)

      assert :ok = Zeroconf.cancel(zc, sh6_ref1)
      assert :ok = Zeroconf.cancel(zc, sh6_ref2)

      eventually_value(fn ->
        case Enum.to_list(Zeroconf.resolve_host(zc, sh6_alias, family: :inet6, timeout: 300)) do
          [] -> {:ok, :empty}
          _still_cached -> :retry
        end
      end)

      assert_clean_live_handles(zc, avahi_server)
    end

    test "update_record on unique alias rejects conflicting IP with :collision and preserves original registration for IPv4 and IPv6" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()

      # 1. IPv4 unique alias: two identical registrations -> updating one to a conflicting IP collides and rolls back
      uq4_alias = "zc-uqcol4-#{token}.local"
      ip4_1 = {192, 0, 2, 161}
      ip4_2 = {192, 0, 2, 162}
      {:ok, rdata4_2} = Rdata.encode_a(ip4_2)

      assert {:ok, uq4_ref1} = Zeroconf.register_alias(zc, uq4_alias, ip4_1, ttl: 120)
      assert {:ok, uq4_ref2} = Zeroconf.register_alias(zc, uq4_alias, ip4_1, ttl: 120)

      assert {:error, %Error{reason: :collision}} =
               Zeroconf.update_record(zc, uq4_ref1, rdata4_2, ttl: 60)

      # Cancel handle 2 and verify handle 1's rolled-back original IP is still live (and ip4_2 is absent)
      assert :ok = Zeroconf.cancel(zc, uq4_ref2)
      Process.sleep(1_200)

      assert MapSet.new(Zeroconf.resolve_host(zc, uq4_alias, family: :inet, timeout: 1_500)) ==
               MapSet.new([ip4_1])

      assert :ok = Zeroconf.cancel(zc, uq4_ref1)

      eventually_value(fn ->
        case Enum.to_list(Zeroconf.resolve_host(zc, uq4_alias, family: :inet, timeout: 300)) do
          [] -> {:ok, :empty}
          _still_cached -> :retry
        end
      end)

      # 2. IPv6 unique alias: two identical registrations -> updating one to a conflicting IP collides and rolls back
      uq6_alias = "zc-uqcol6-#{token}.local"
      ip6_1 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0161}
      ip6_2 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0162}
      {:ok, rdata6_2} = Rdata.encode_aaaa(ip6_2)

      assert {:ok, uq6_ref1} = Zeroconf.register_alias(zc, uq6_alias, ip6_1, ttl: 120)
      assert {:ok, uq6_ref2} = Zeroconf.register_alias(zc, uq6_alias, ip6_1, ttl: 120)

      assert {:error, %Error{reason: :collision}} =
               Zeroconf.update_record(zc, uq6_ref1, rdata6_2, ttl: 60)

      assert :ok = Zeroconf.cancel(zc, uq6_ref2)
      Process.sleep(1_200)

      assert MapSet.new(Zeroconf.resolve_host(zc, uq6_alias, family: :inet6, timeout: 1_500)) ==
               MapSet.new([ip6_1])

      assert :ok = Zeroconf.cancel(zc, uq6_ref1)

      eventually_value(fn ->
        case Enum.to_list(Zeroconf.resolve_host(zc, uq6_alias, family: :inet6, timeout: 300)) do
          [] -> {:ok, :empty}
          _still_cached -> :retry
        end
      end)

      assert_clean_live_handles(zc, avahi_server)
    end

    test "returns {:error, :collision} when auto_rename: false and renames when auto_rename: true" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      svc_name = "zc-collide-#{token}"
      svc_type = unique_service_type(token)

      assert {:ok, ref1, %Service{name: ^svc_name}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4323
               )

      assert {:error, :collision} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4324,
                 auto_rename: false
               )

      assert {:ok, ref2, %Service{name: renamed_name}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4324,
                 auto_rename: true
               )

      assert renamed_name != svc_name
      assert String.starts_with?(renamed_name, svc_name)
      refute_receive {^ref2, {:service_renamed, _}}, 100
      assert :ok = Zeroconf.update_service_txt(zc, ref2, [{"renamed", "true"}])

      assert :ok = Zeroconf.cancel(zc, ref2)
      assert :ok = Zeroconf.cancel(zc, ref1)
    end

    test "browses service types and domains" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      svc_name = "zc-types-#{token}"
      svc_type = unique_service_type(token)

      assert {:ok, reg_ref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4325
               )

      assert {:ok, type_ref} = Zeroconf.browse_service_types(zc, domain: "local", into: self())
      wait_for_service_type_added(type_ref, svc_type)
      refute_receive {^type_ref, :all_for_now}, 100
      refute_receive {^type_ref, :done}, 20

      assert {:ok, browse_dom_ref} =
               Zeroconf.browse_domains(zc, type: :browse, into: self(), timeout: 500)

      wait_for_timeout_without_batch_markers(browse_dom_ref)

      assert {:ok, reg_dom_ref} =
               Zeroconf.browse_domains(zc, type: :register, into: self(), timeout: 500)

      wait_for_timeout_without_batch_markers(reg_dom_ref)

      assert {:error, :not_found} = Zeroconf.cancel(zc, reg_dom_ref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, browse_dom_ref)
      assert :ok = Zeroconf.cancel(zc, type_ref)
      assert :ok = Zeroconf.cancel(zc, reg_ref)
    end

    test "registers, watches, updates, and queries raw DNS records" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      rec_name = "zc-raw-#{token}.local"
      rdata_v1 = <<4, "k=v1">>
      rdata_v2 = <<4, "k=v2">>

      assert {:ok, watch_ref} = Zeroconf.watch_record(zc, rec_name, :txt, into: self())

      record = %Record{
        name: rec_name,
        type: :txt,
        class: :in,
        rdata: rdata_v1,
        ttl: 120
      }

      assert {:ok, rec_ref} = Zeroconf.register_record(zc, record)
      assert %Record{ttl: nil} = wait_for_record_added(watch_ref, rec_name, :txt, rdata_v1)

      assert :ok = Zeroconf.update_record(zc, rec_ref, rdata_v2, ttl: 60)
      assert %Record{ttl: nil} = wait_for_record_added(watch_ref, rec_name, :txt, rdata_v2)

      assert [%Record{name: ^rec_name, type: :txt, class: :in, rdata: ^rdata_v2, ttl: nil}] =
               zc
               |> Zeroconf.query_record(rec_name, :txt, timeout: @resolve_timeout)
               |> Stream.filter(&(&1.rdata == rdata_v2))
               |> Enum.take(1)

      assert :ok = Zeroconf.cancel(zc, watch_ref)
      assert :ok = Zeroconf.cancel(zc, rec_ref)
    end

    test "performs reverse lookup with resolve_address/3 and returns :unsupported for reconfirm_record/2" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      {host_name, host_ip} = discover_local_host_ip(zc, token)

      assert {:ok, reversed} = Zeroconf.resolve_address(zc, host_ip, timeout: @resolve_timeout)
      assert is_binary(reversed) and byte_size(reversed) > 0
      assert matches_host?(reversed, host_name)

      rec = %Record{name: host_name, type: :a, rdata: <<192, 0, 2, 42>>}
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(zc, rec)
    end

    test "prefers mDNS PTR over wide-area unicast PTR on LAN addresses and keeps flags = 0 for loopback" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      {host_name, host_ip} = discover_local_host_ip(zc, token)
      mc_flag = Flags.lookup_flags(use_multicast: true)

      # Verify ordinary LAN IPv4 (and any non-link-local IPv6 address for this host)
      # resolves to the mDNS hostname even when flags = 0 returns a conflicting
      # wide-area unicast PTR (e.g., Docker embedded DNS with enable-wide-area=yes).
      # Set ZEROCONF_AVAHI_EXPECT_UNICAST_CONFLICT=1 in wide-area conflict test
      # environments to fail if no tested LAN IP exposes a distinct unicast PTR.
      lan_ips =
        [host_ip | discover_global_ipv6_ips(zc, host_name)]
        |> Enum.uniq()

      saw_conflict? =
        Enum.reduce(lan_ips, false, fn ip, acc ->
          assert {:ok, mc_reply} = raw_resolve_address(ip, mc_flag)
          assert matches_host?(mc_reply.name, host_name)

          result_flags = Flags.decode_lookup_result_flags(mc_reply.flags)
          assert :multicast in result_flags

          assert {:ok, reversed} = Zeroconf.resolve_address(zc, ip, timeout: @resolve_timeout)
          assert matches_host?(reversed, host_name)

          conflict? = check_wide_area_conflict(ip, host_name, reversed)
          acc or conflict?
        end)

      if System.get_env("ZEROCONF_AVAHI_EXPECT_UNICAST_CONFLICT") in ["1", "true", "yes"] do
        assert saw_conflict?,
               "expected at least one LAN IP in #{inspect(lan_ips)} to return a distinct " <>
                 "wide-area unicast PTR under flags = 0"
      end

      # Loopback IPv4 uses flags = 0; compare against an independent raw flags = 0
      # D-Bus lookup so the test stays valid across wide-area and interface-filter
      # configurations (e.g., enable-wide-area=no with allow-interfaces=eth0).
      assert_loopback_matches_raw_lookup(zc, {127, 0, 0, 1})
    end

    test "explicit cancel/2 and owner-process crash both free EntryGroup resources for re-registration" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      svc_name = "zc-cleanup-#{token}"
      svc_type = unique_service_type(token)

      # 1. Explicit cancellation frees the EntryGroup immediately
      assert {:ok, ref1, %Service{name: ^svc_name}} =
               Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 4326)

      # Distinct port avoids RFC 6762 §8.2 identical-record deduplication in avahi-daemon
      assert {:error, :collision} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4336,
                 auto_rename: false
               )

      assert :ok = Zeroconf.cancel(zc, ref1)
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref1)

      assert {:ok, ref2, %Service{name: ^svc_name}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4336,
                 auto_rename: false
               )

      assert :ok = Zeroconf.cancel(zc, ref2)

      # 2. Owner process crash triggers automatic EntryGroup cleanup
      parent = self()

      owner =
        spawn(fn ->
          {:ok, ref, %Service{name: ^svc_name}} =
            Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 4327)

          send(parent, {:owner_registered, ref})

          receive do
            :never -> :ok
          end
        end)

      mon_ref = Process.monitor(owner)
      assert_receive {:owner_registered, _owner_ref}, @receive_timeout

      assert {:error, :collision} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4337,
                 auto_rename: false
               )

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^mon_ref, :process, ^owner, :killed}, @receive_timeout

      ref3 =
        eventually_value(fn ->
          case Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4337,
                 auto_rename: false
               ) do
            {:ok, ref, %Service{name: ^svc_name}} -> {:ok, ref}
            {:error, :collision} -> :retry
          end
        end)

      assert :ok = Zeroconf.cancel(zc, ref3)
    end

    test "resolve_host/3 with family: :any returns union of IPv4 and IPv6 matching raw query_record sets" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      {host_name, _host_ip, if_idx} = discover_local_host(zc, token)

      # 1. Verify the daemon's own host record on `if_idx` matches raw A ∪ AAAA query_record sets.
      host_raw_a = query_ip_set(zc, host_name, :a, if_idx)
      host_raw_aaaa = query_ip_set(zc, host_name, :aaaa, if_idx)

      host_resolved_any =
        zc
        |> Zeroconf.resolve_host(host_name,
          family: :any,
          interface_index: if_idx,
          timeout: 1_500
        )
        |> MapSet.new()

      assert MapSet.size(host_raw_a) >= 1
      assert host_resolved_any == MapSet.union(host_raw_a, host_raw_aaaa)

      # 2. Publish explicit dual-stack A + AAAA records on `if_idx` and verify :inet, :inet6,
      #    :any, watch_host :all_for_now, and resolve_service/3 all return the full union.
      dual_host = "zc-dual-#{token}.local"
      ip4 = {192, 0, 2, 101}
      ip6 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0101}
      {:ok, rdata4} = Rdata.encode_a(ip4)
      {:ok, rdata6} = Rdata.encode_aaaa(ip6)

      assert {:ok, ref_a} =
               Zeroconf.register_record(
                 zc,
                 %Record{
                   name: dual_host,
                   type: :a,
                   rdata: rdata4,
                   ttl: 120,
                   interface_index: if_idx
                 },
                 shared: true
               )

      assert {:ok, ref_aaaa} =
               Zeroconf.register_record(
                 zc,
                 %Record{
                   name: dual_host,
                   type: :aaaa,
                   rdata: rdata6,
                   ttl: 120,
                   interface_index: if_idx
                 },
                 shared: true
               )

      raw_a = query_ip_set(zc, dual_host, :a, if_idx)
      raw_aaaa = query_ip_set(zc, dual_host, :aaaa, if_idx)
      assert raw_a == MapSet.new([ip4])
      assert raw_aaaa == MapSet.new([ip6])

      assert MapSet.new(
               Zeroconf.resolve_host(zc, dual_host,
                 family: :inet,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == raw_a

      assert MapSet.new(
               Zeroconf.resolve_host(zc, dual_host,
                 family: :inet6,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == raw_aaaa

      assert MapSet.new(
               Zeroconf.resolve_host(zc, dual_host,
                 family: :any,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == MapSet.union(raw_a, raw_aaaa)

      # Also verify resolve_service/3 targeting `dual_host` returns both IPv4 and IPv6.
      svc_name = "zc-dualsvc-#{token}"
      svc_type = unique_service_type(token)

      assert {:ok, svc_reg_ref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 host: dual_host,
                 port: 4338,
                 interface_index: if_idx
               )

      assert {:ok, browse_ref} =
               Zeroconf.browse_services(zc, svc_type, interface_index: if_idx, into: self())

      instance = wait_for_service_added(browse_ref, svc_name, svc_type)
      assert :ok = Zeroconf.cancel(zc, browse_ref)

      assert {:ok, %Service{host: ^dual_host} = resolved_svc} =
               Zeroconf.resolve_service(zc, instance, timeout: 1_500, family: :any)

      assert MapSet.new(resolved_svc.addresses) == MapSet.new([ip4, ip6])

      assert :ok = Zeroconf.cancel(zc, svc_reg_ref)
      assert :ok = Zeroconf.cancel(zc, ref_aaaa)
      assert :ok = Zeroconf.cancel(zc, ref_a)
    end

    test "resolve_host/3 returns all matching A records and all matching AAAA records on one interface" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      token = unique_token()
      {_host_name, _host_ip, if_idx} = discover_local_host(zc, token)

      # 1. Two matching A records on one interface.
      multi_a_host = "zc-multia-#{token}.local"
      ip4_1 = {192, 0, 2, 111}
      ip4_2 = {192, 0, 2, 112}
      {:ok, rdata4_1} = Rdata.encode_a(ip4_1)
      {:ok, rdata4_2} = Rdata.encode_a(ip4_2)

      assert {:ok, a_ref1} =
               Zeroconf.register_record(
                 zc,
                 %Record{
                   name: multi_a_host,
                   type: :a,
                   rdata: rdata4_1,
                   ttl: 120,
                   interface_index: if_idx
                 },
                 shared: true
               )

      assert {:ok, a_ref2} =
               Zeroconf.register_record(
                 zc,
                 %Record{
                   name: multi_a_host,
                   type: :a,
                   rdata: rdata4_2,
                   ttl: 120,
                   interface_index: if_idx
                 },
                 shared: true
               )

      raw_a = query_ip_set(zc, multi_a_host, :a, if_idx)
      assert raw_a == MapSet.new([ip4_1, ip4_2])

      assert MapSet.new(
               Zeroconf.resolve_host(zc, multi_a_host,
                 family: :inet,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == raw_a

      assert MapSet.new(
               Zeroconf.resolve_host(zc, multi_a_host,
                 family: :any,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == raw_a

      # 2. Two matching AAAA records on one interface.
      multi_aaaa_host = "zc-multiaaaa-#{token}.local"
      ip6_1 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0201}
      ip6_2 = {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0x0202}
      {:ok, rdata6_1} = Rdata.encode_aaaa(ip6_1)
      {:ok, rdata6_2} = Rdata.encode_aaaa(ip6_2)

      assert {:ok, aaaa_ref1} =
               Zeroconf.register_record(
                 zc,
                 %Record{
                   name: multi_aaaa_host,
                   type: :aaaa,
                   rdata: rdata6_1,
                   ttl: 120,
                   interface_index: if_idx
                 },
                 shared: true
               )

      assert {:ok, aaaa_ref2} =
               Zeroconf.register_record(
                 zc,
                 %Record{
                   name: multi_aaaa_host,
                   type: :aaaa,
                   rdata: rdata6_2,
                   ttl: 120,
                   interface_index: if_idx
                 },
                 shared: true
               )

      raw_aaaa = query_ip_set(zc, multi_aaaa_host, :aaaa, if_idx)
      assert raw_aaaa == MapSet.new([ip6_1, ip6_2])

      assert MapSet.new(
               Zeroconf.resolve_host(zc, multi_aaaa_host,
                 family: :inet6,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == raw_aaaa

      assert MapSet.new(
               Zeroconf.resolve_host(zc, multi_aaaa_host,
                 family: :any,
                 interface_index: if_idx,
                 timeout: 1_500
               )
             ) == raw_aaaa

      assert :ok = Zeroconf.cancel(zc, aaaa_ref2)
      assert :ok = Zeroconf.cancel(zc, aaaa_ref1)
      assert :ok = Zeroconf.cancel(zc, a_ref2)
      assert :ok = Zeroconf.cancel(zc, a_ref1)
    end

    test "resolve_host/3 early halt, timeout, and watch_host cancel clean up all RecordBrowsers against avahi-daemon" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      {host_name, _host_ip, if_idx} = discover_local_host(zc, token)

      # 1. Early halt with Enum.take(1) frees both A and AAAA RecordBrowsers promptly.
      t0 = System.monotonic_time(:millisecond)

      assert [ip] =
               zc
               |> Zeroconf.resolve_host(host_name,
                 family: :any,
                 interface_index: if_idx,
                 timeout: @resolve_timeout
               )
               |> Enum.take(1)

      assert valid_ip?(ip)
      assert System.monotonic_time(:millisecond) - t0 < @resolve_timeout
      assert_clean_live_handles(zc, avahi_server)

      # 2. Timeout with no results returns [] and frees both RecordBrowsers.
      assert [] =
               zc
               |> Zeroconf.resolve_host("zc-missing-#{token}.local",
                 family: :any,
                 interface_index: if_idx,
                 timeout: 250
               )
               |> Enum.to_list()

      assert_clean_live_handles(zc, avahi_server)

      # 3. Direct watch_host(:any) delivers :all_for_now and explicit cancel frees both browsers.
      assert {:ok, watch_ref} =
               Zeroconf.Server.watch_host(zc, host_name,
                 family: :any,
                 interface_index: if_idx
               )

      assert map_size(:sys.get_state(avahi_server).handles) == 2
      wait_for_all_for_now(watch_ref)
      assert :ok = Zeroconf.cancel(zc, watch_ref)
      assert_clean_live_handles(zc, avahi_server)
    end

    test "browse_services coalesces dual-stack IPv4 and IPv6 events to one add and one remove per interface" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      svc_name = "zc-coalesce-#{token}"
      svc_type = unique_service_type(token)

      assert {:ok, reg_ref, %Service{name: ^svc_name, type: ^svc_type}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4339
               )

      assert {:ok, browse_ref} =
               Zeroconf.browse_services(zc, svc_type, domain: "local", into: self())

      # Collect all :service_added events for this service across a settle window so
      # any uncoalesced dual-stack duplicate or batch marker would be observed.
      added = collect_service_additions(browse_ref, svc_name, svc_type)

      assert added != []

      added_by_if = Enum.frequencies_by(added, & &1.interface_index)

      assert Enum.all?(added_by_if, fn {_if_idx, count} -> count == 1 end),
             "expected exactly one :service_added per interface_index, got: #{inspect(added)}"

      if System.get_env("ZEROCONF_AVAHI_EXPECT_DUAL_STACK") in ["1", "true", "yes"] do
        tracked = :sys.get_state(zc).backend_state.tracked_items

        dual_stack_seen? =
          Enum.any?(tracked, fn {_handle_id, items} ->
            Enum.any?(items, fn
              {%Instance{name: ^svc_name, type: ^svc_type}, protocols} ->
                MapSet.member?(protocols, Flags.proto_inet()) and
                  MapSet.member?(protocols, Flags.proto_inet6())

              _other ->
                false
            end)
          end)

        assert dual_stack_seen?,
               "expected avahi-daemon to emit both IPv4 and IPv6 ItemNew signals for " <>
                 "#{svc_name} (#{svc_type}), tracked_items=#{inspect(tracked)}"
      end

      expected_interfaces = MapSet.new(added, & &1.interface_index)

      # Cancel the service registration and verify exactly one :service_removed per interface.
      assert :ok = Zeroconf.cancel(zc, reg_ref)

      removed =
        collect_service_removals(browse_ref, svc_name, svc_type, expected_interfaces)

      removed_by_if = Enum.frequencies_by(removed, & &1.interface_index)

      assert Enum.all?(removed_by_if, fn {_if_idx, count} -> count == 1 end),
             "expected exactly one :service_removed per interface_index, got: #{inspect(removed)}"

      assert MapSet.new(removed, & &1.interface_index) == expected_interfaces

      assert :ok = Zeroconf.cancel(zc, browse_ref)
      assert_clean_live_handles(zc, avahi_server)
    end

    test "default lazy streams for browse_services and watch_record enumerate, re-enumerate, and clean up against avahi-daemon" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      svc_name = "zc-stream-#{token}"
      svc_type = unique_service_type(token)
      rec_name = "zc-stream-rec-#{token}.local"
      rdata = <<6, "mode=1">>

      # Lazy creation opens zero Avahi browsers until enumeration starts.
      browse_stream = Zeroconf.browse_services(zc, svc_type, domain: "local")
      record_stream = Zeroconf.watch_record(zc, rec_name, :txt)
      assert_clean_live_handles(zc, avahi_server)

      assert {:ok, svc_reg_ref, %Service{name: ^svc_name, type: ^svc_type}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4340
               )

      assert {:ok, rec_reg_ref} =
               Zeroconf.register_record(zc, %Record{
                 name: rec_name,
                 type: :txt,
                 class: :in,
                 rdata: rdata,
                 ttl: 120
               })

      # 1. Enumerate browse_services stream twice (re-enumeration) with early halt via Enum.take(1).
      for _round <- 1..2 do
        assert [{:service_added, %Instance{name: ^svc_name, type: ^svc_type}}] =
                 browse_stream
                 |> Stream.filter(fn
                   {:service_added, %Instance{name: ^svc_name, type: ^svc_type}} -> true
                   _other -> false
                 end)
                 |> Enum.take(1)

        # Only the two published registrations remain open on avahi_server.
        assert_live_handle_count(zc, avahi_server, 2)
      end

      # 2. Enumerate watch_record stream with early halt via Enum.take(1).
      assert [{:record_added, %Record{name: ^rec_name, type: :txt, rdata: ^rdata, ttl: nil}}] =
               record_stream
               |> Stream.filter(fn
                 {:record_added, %Record{name: ^rec_name, type: :txt, rdata: ^rdata}} -> true
                 _other -> false
               end)
               |> Enum.take(1)

      assert_live_handle_count(zc, avahi_server, 2)

      assert :ok = Zeroconf.cancel(zc, rec_reg_ref)
      assert :ok = Zeroconf.cancel(zc, svc_reg_ref)
      assert_clean_live_handles(zc, avahi_server)
    end

    test "browse_services with into: pid delivers {ref, event} to a distinct recipient and cleans up on cancel or exit" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      svc_name = "zc-into-#{token}"
      svc_type = unique_service_type(token)
      parent = self()

      assert {:ok, reg_ref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4341
               )

      recipient =
        spawn(fn ->
          receive do
            {ref, {:service_added, %Instance{name: ^svc_name, type: ^svc_type} = inst}} ->
              send(parent, {:recipient_added, ref, inst})
          end

          receive do
            :stop -> :ok
          end
        end)

      assert {:ok, browse_ref} =
               Zeroconf.browse_services(zc, svc_type, domain: "local", into: recipient)

      assert_receive {:recipient_added, ^browse_ref, %Instance{name: ^svc_name, type: ^svc_type}},
                     @receive_timeout

      refute_receive {^browse_ref, _}, 50

      assert :ok = Zeroconf.cancel(zc, browse_ref)
      assert_live_handle_count(zc, avahi_server, 1)
      send(recipient, :stop)

      # Recipient death cleans up the live Avahi browser automatically.
      ephemeral =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      mon = Process.monitor(ephemeral)

      assert {:ok, _ref2} =
               Zeroconf.browse_services(zc, svc_type, domain: "local", into: ephemeral)

      assert_live_handle_count(zc, avahi_server, 2)

      send(ephemeral, :die)
      assert_receive {:DOWN, ^mon, :process, ^ephemeral, :normal}, @receive_timeout

      eventually_value(fn ->
        _ = :sys.get_state(zc)
        _ = :sys.get_state(avahi_server)

        if map_size(:sys.get_state(avahi_server).handles) == 1 do
          {:ok, :cleaned}
        else
          :retry
        end
      end)

      assert :ok = Zeroconf.cancel(zc, reg_ref)
      assert_clean_live_handles(zc, avahi_server)
    end

    test "bounded browse_services stream with timeout: ms collects services, omits batch markers, and releases browser" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      svc_name = "zc-bounded-#{token}"
      svc_type = unique_service_type(token)

      # timeout: 0 returns [] without opening any Avahi browser.
      assert [] =
               Zeroconf.browse_services(zc, svc_type, domain: "local", timeout: 0)
               |> Enum.to_list()

      assert_clean_live_handles(zc, avahi_server)

      assert {:ok, reg_ref, %Service{name: ^svc_name, type: ^svc_type}} =
               Zeroconf.register_service(zc,
                 name: svc_name,
                 type: svc_type,
                 port: 4342
               )

      events =
        Zeroconf.browse_services(zc, svc_type, domain: "local", timeout: 1_000)
        |> Enum.to_list()

      assert Enum.any?(events, fn
               {:service_added, %Instance{name: ^svc_name, type: ^svc_type, domain: "local"}} ->
                 true

               _other ->
                 false
             end)

      refute :all_for_now in events
      refute :done in events
      refute :timeout in events

      # Only the published service registration remains open on avahi_server.
      assert_live_handle_count(zc, avahi_server, 1)

      assert :ok = Zeroconf.cancel(zc, reg_ref)
      assert_clean_live_handles(zc, avahi_server)
    end

    test "bounded into: pid discovery delivers {ref, :timeout}, omits batch markers, releases browser, and preserves query_record/4 + resolve_host/3" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      svc_name = "zc-into-to-#{token}"
      svc_type = unique_service_type(token)
      rec_name = "zc-into-rec-#{token}.local"
      rdata = <<6, "c21=ok">>
      alias_name = "zc-into-alias-#{token}.local"
      alias_ip = {192, 0, 2, 221}

      assert {:ok, svc_reg_ref, %Service{}} =
               Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 4343)

      assert {:ok, rec_reg_ref} =
               Zeroconf.register_record(zc, %Record{
                 name: rec_name,
                 type: :txt,
                 class: :in,
                 rdata: rdata,
                 ttl: 120
               })

      assert {:ok, alias_reg_ref} = Zeroconf.register_alias(zc, alias_name, alias_ip)

      assert {:ok, s_ref} =
               Zeroconf.browse_services(zc, svc_type, domain: "local", into: self(), timeout: 900)

      assert {:ok, r_ref} =
               Zeroconf.watch_record(zc, rec_name, :txt, into: self(), timeout: 900)

      s_events = collect_events_until_timeout(s_ref)
      r_events = collect_events_until_timeout(r_ref)

      assert Enum.any?(s_events, fn
               {:service_added, %Instance{name: ^svc_name, type: ^svc_type}} -> true
               _other -> false
             end)

      assert Enum.any?(r_events, fn
               {:record_added, %Record{name: ^rec_name, type: :txt, rdata: ^rdata, ttl: nil}} ->
                 true

               _other ->
                 false
             end)

      refute :all_for_now in s_events
      refute :done in s_events
      refute :all_for_now in r_events
      refute :done in r_events

      assert {:error, :not_found} = Zeroconf.cancel(zc, s_ref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, r_ref)
      refute_receive {^s_ref, _}, 100
      refute_receive {^r_ref, _}, 100

      # Only the three published registrations remain open on avahi_server.
      assert_live_handle_count(zc, avahi_server, 3)

      # Finite query_record/4 and resolve_host/3 still work via internal :all_for_now.
      assert [%Record{name: ^rec_name, type: :txt, rdata: ^rdata, ttl: nil}] =
               zc
               |> Zeroconf.query_record(rec_name, :txt, timeout: @resolve_timeout)
               |> Stream.filter(&(&1.rdata == rdata))
               |> Enum.take(1)

      assert [^alias_ip] =
               zc
               |> Zeroconf.resolve_host(alias_name, timeout: @resolve_timeout, family: :inet)
               |> Enum.take(1)

      assert_live_handle_count(zc, avahi_server, 3)

      assert :ok = Zeroconf.cancel(zc, alias_reg_ref)
      assert :ok = Zeroconf.cancel(zc, rec_reg_ref)
      assert :ok = Zeroconf.cancel(zc, svc_reg_ref)
      assert_clean_live_handles(zc, avahi_server)
    end

    test "portable subtype: filter isolates matching services in both lazy stream and into: pid modes" do
      zc = start_zeroconf(backend: Zeroconf.Avahi)
      avahi_server = :sys.get_state(zc).backend_state.server
      token = unique_token()
      base_type = unique_service_type(token)
      admin_name = "zc-sub-admin-#{token}"
      plain_name = "zc-sub-plain-#{token}"
      other_name = "zc-sub-other-#{token}"

      assert {:ok, admin_reg_ref, %Service{name: ^admin_name, type: ^base_type}} =
               Zeroconf.register_service(zc,
                 name: admin_name,
                 type: base_type,
                 port: 4344,
                 txt: [{"role", "admin"}],
                 subtypes: ["_admin"]
               )

      assert {:ok, plain_reg_ref, %Service{name: ^plain_name, type: ^base_type}} =
               Zeroconf.register_service(zc,
                 name: plain_name,
                 type: base_type,
                 port: 4345,
                 txt: [{"role", "plain"}]
               )

      assert {:ok, other_reg_ref, %Service{name: ^other_name, type: ^base_type}} =
               Zeroconf.register_service(zc,
                 name: other_name,
                 type: base_type,
                 port: 4346,
                 txt: [{"role", "other"}],
                 subtypes: ["_other"]
               )

      # Confirm all three sibling services are live and discoverable on the unfiltered base type.
      all_events =
        Zeroconf.browse_services(zc, base_type, domain: "local", timeout: 1_000)
        |> Enum.to_list()

      all_added_names =
        all_events
        |> Enum.flat_map(fn
          {:service_added, %Instance{name: name, type: ^base_type}} -> [name]
          _other -> []
        end)
        |> MapSet.new()

      assert MapSet.subset?(MapSet.new([admin_name, plain_name, other_name]), all_added_names)

      # 1. into: self() mode with portable subtype: "_admin"
      assert {:ok, sub_ref} =
               Zeroconf.browse_services(zc, base_type,
                 domain: "local",
                 subtype: "_admin",
                 into: self()
               )

      # Collect EVERY event from subscription start through the settle window so
      # any sibling delivered before or after admin_name would fail the test.
      into_events = collect_all_service_events_until(sub_ref, admin_name, base_type, 500)

      into_added =
        for {:service_added, %Instance{} = inst} <- into_events do
          assert inst.type == base_type
          assert inst.domain == "local"
          inst
        end

      assert into_added != []
      assert Enum.all?(into_added, &(&1.name == admin_name))

      refute Enum.any?(into_events, fn
               {_tag, %Instance{name: name}} -> name in [plain_name, other_name]
               _other -> false
             end)

      [admin_inst | _] = into_added

      assert {:ok, %Service{name: ^admin_name, type: ^base_type, port: 4344} = resolved_into} =
               Zeroconf.resolve_service(zc, admin_inst, timeout: @resolve_timeout)

      assert [ip_into] = Enum.take(resolved_into.addresses, 1)
      assert valid_ip?(ip_into)

      assert :ok = Zeroconf.cancel(zc, sub_ref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, sub_ref)
      assert_live_handle_count(zc, avahi_server, 3)

      # 2. Lazy stream mode with portable subtype: "_admin"
      stream_events =
        Zeroconf.browse_services(zc, base_type,
          domain: "local",
          subtype: "_admin",
          timeout: 1_000
        )
        |> Enum.to_list()

      stream_added =
        for {:service_added, %Instance{} = inst} <- stream_events do
          assert inst.type == base_type
          inst
        end

      assert stream_added != []
      assert Enum.all?(stream_added, &(&1.name == admin_name))
      refute Enum.any?(stream_added, &(&1.name in [plain_name, other_name]))

      [stream_admin_inst | _] = stream_added

      assert {:ok, %Service{name: ^admin_name, type: ^base_type, port: 4344} = resolved_stream} =
               Zeroconf.resolve_service(zc, stream_admin_inst, timeout: @resolve_timeout)

      assert [ip_stream] = Enum.take(resolved_stream.addresses, 1)
      assert valid_ip?(ip_stream)

      assert_live_handle_count(zc, avahi_server, 3)

      # Native Avahi subtype syntax in `type` is rejected before touching avahi-daemon.
      assert {:error, %Error{reason: :invalid_option}} =
               Zeroconf.browse_services(zc, "_admin._sub.#{base_type}",
                 domain: "local",
                 into: self()
               )

      assert :ok = Zeroconf.cancel(zc, other_reg_ref)
      assert :ok = Zeroconf.cancel(zc, plain_reg_ref)
      assert :ok = Zeroconf.cancel(zc, admin_reg_ref)
      assert_clean_live_handles(zc, avahi_server)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp start_zeroconf(opts) do
    {:ok, zc} = Zeroconf.start_link(opts)

    on_exit(fn ->
      stop_safely(zc)
    end)

    zc
  end

  defp stop_safely(pid) do
    if Process.alive?(pid) do
      GenServer.stop(pid, :normal, 5_000)
    end
  catch
    :exit, _reason -> :ok
  end

  defp unique_token do
    4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  # RFC 6335 limits DNS-SD service names to 15 ASCII characters; "_zc" + 8 hex = 10 chars.
  defp unique_service_type(token), do: "_zc#{token}._tcp"

  defp discover_local_host_ip(zc, token) do
    {host, ip, _if_idx} = discover_local_host(zc, token)
    {host, ip}
  end

  defp discover_local_host(zc, token) do
    svc_name = "zc-host-#{token}"
    svc_type = unique_service_type(token)

    assert {:ok, reg_ref, %Service{}} =
             Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 4328)

    assert {:ok, browse_ref} = Zeroconf.browse_services(zc, svc_type, into: self())
    instance = wait_for_service_added(browse_ref, svc_name, svc_type)
    assert :ok = Zeroconf.cancel(zc, browse_ref)

    assert {:ok, %Service{host: host, interface_index: if_idx} = resolved} =
             Zeroconf.resolve_service(zc, instance, timeout: @resolve_timeout, family: :inet)

    assert [ip] = Enum.take(resolved.addresses, 1)
    assert valid_ip?(ip)
    assert :ok = Zeroconf.cancel(zc, reg_ref)

    {host, ip, if_idx}
  end

  defp query_ip_set(zc, host_name, rr_type, if_idx) do
    zc
    |> Zeroconf.query_record(host_name, rr_type, interface_index: if_idx, timeout: 1_500)
    |> Enum.reduce(MapSet.new(), fn %Record{rdata: rdata}, acc ->
      decoder = if rr_type == :a, do: &Rdata.decode_a/1, else: &Rdata.decode_aaaa/1

      case decoder.(rdata) do
        {:ok, ip} -> MapSet.put(acc, ip)
        {:error, _} -> acc
      end
    end)
  end

  defp assert_clean_live_handles(zc, avahi_server) do
    _ = :sys.get_state(avahi_server)
    _ = :sys.get_state(zc)
    _ = :sys.get_state(avahi_server)

    zc_state = :sys.get_state(zc)
    server_state = :sys.get_state(avahi_server)

    assert zc_state.registry.refs == %{}
    assert zc_state.backend_state.active_handles == %{}
    assert zc_state.backend_state.host_children == %{}
    assert zc_state.backend_state.tracked_items == %{}
    assert zc_state.backend_state.pending == %{}
    assert zc_state.backend_state.pending_child_tokens == %{}
    assert zc_state.backend_state.pending_host_handles == %{}
    assert server_state.handles == %{}
  end

  defp assert_live_handle_count(zc, avahi_server, expected) do
    eventually_value(fn ->
      _ = :sys.get_state(avahi_server)
      _ = :sys.get_state(zc)
      _ = :sys.get_state(avahi_server)

      zc_state = :sys.get_state(zc)
      server_state = :sys.get_state(avahi_server)

      if map_size(zc_state.registry.refs) == expected and
           map_size(zc_state.backend_state.active_handles) == expected and
           map_size(server_state.handles) == expected do
        {:ok, :matched}
      else
        :retry
      end
    end)
  end

  defp discover_global_ipv6_ips(zc, host_name) do
    zc
    |> Zeroconf.resolve_host(host_name, timeout: @resolve_timeout, family: :inet6)
    |> Enum.filter(fn
      {0, 0, 0, 0, 0, 0, 0, 1} -> false
      {h1, _, _, _, _, _, _, _} when h1 in 0xFE80..0xFEBF -> false
      {_, _, _, _, _, _, _, _} -> true
      _other -> false
    end)
  end

  defp raw_resolve_address(ip, flags) do
    {:ok, conn} = RebusTransport.connect()
    addr = ip |> :inet.ntoa() |> List.to_string()
    call = Messages.resolve_address(Flags.if_unspec(), Flags.proto_unspec(), addr, flags)

    try do
      with {:ok, body} <- RebusTransport.call(conn, call, @resolve_timeout) do
        Messages.decode_resolve_address_reply(body)
      end
    after
      RebusTransport.close(conn)
    end
  end

  defp check_wide_area_conflict(ip, host_name, reversed) do
    case raw_resolve_address(ip, 0) do
      {:ok, default_reply} ->
        default_result_flags = Flags.decode_lookup_result_flags(default_reply.flags)

        if :wide_area in default_result_flags and
             not matches_host?(default_reply.name, host_name) do
          refute String.downcase(reversed) == String.downcase(default_reply.name)
          true
        else
          false
        end

      {:error, _reason} ->
        false
    end
  end

  defp assert_loopback_matches_raw_lookup(zc, ip) do
    case raw_resolve_address(ip, 0) do
      {:ok, raw_reply} ->
        assert {:ok, loopback} = Zeroconf.resolve_address(zc, ip, timeout: @resolve_timeout)
        assert String.downcase(loopback) == String.downcase(raw_reply.name)

      {:error, raw_reason} ->
        assert {:error, %Error{reason: err_reason}} =
                 Zeroconf.resolve_address(zc, ip, timeout: @resolve_timeout)

        if loopback_timeout_reason?(raw_reason) do
          assert err_reason in [:timeout, :daemon_error]
        else
          assert err_reason == :daemon_error
        end
    end
  end

  defp loopback_timeout_reason?(:timeout), do: true

  defp loopback_timeout_reason?({:dbus_error, {"org.freedesktop.Avahi.TimeoutError", _}}),
    do: true

  defp loopback_timeout_reason?(_other), do: false

  defp wait_for_service_added(ref, expected_name, expected_type) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    do_wait_for_service_added(ref, expected_name, expected_type, deadline)
  end

  defp do_wait_for_service_added(ref, expected_name, expected_type, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, {:service_added, %Instance{name: ^expected_name, type: ^expected_type} = instance}} ->
        instance

      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker on browse_services: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("browse_services failed: #{inspect(err)}")

      {^ref, _other} ->
        do_wait_for_service_added(ref, expected_name, expected_type, deadline)
    after
      remaining ->
        flunk("timed out waiting for service #{expected_name} (#{expected_type})")
    end
  end

  defp wait_for_service_type_added(ref, expected_type) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    do_wait_for_service_type_added(ref, expected_type, deadline)
  end

  defp do_wait_for_service_type_added(ref, expected_type, dl) do
    remaining = max(dl - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, {:service_type_added, ^expected_type, "local", if_idx}}
      when is_integer(if_idx) and if_idx >= 0 ->
        :ok

      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker on browse_service_types: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("browse_service_types failed: #{inspect(err)}")

      {^ref, _other} ->
        do_wait_for_service_type_added(ref, expected_type, dl)
    after
      remaining ->
        flunk("timed out waiting for service type #{expected_type}")
    end
  end

  defp wait_for_timeout_without_batch_markers(ref) do
    _events = collect_events_until_timeout(ref)
    :ok
  end

  defp collect_events_until_timeout(ref) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    do_collect_events_until_timeout(ref, [], deadline)
  end

  defp do_collect_events_until_timeout(ref, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, :timeout} ->
        Enum.reverse(acc)

      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker before :timeout: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("browser failed before :timeout: #{inspect(err)}")

      {^ref, event} ->
        do_collect_events_until_timeout(ref, [event | acc], deadline)
    after
      remaining ->
        flunk("timed out waiting for {ref, :timeout}; got #{inspect(Enum.reverse(acc))}")
    end
  end

  defp wait_for_record_added(ref, expected_name, expected_type, expected_rdata) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    do_wait_for_record_added(ref, expected_name, expected_type, expected_rdata, deadline)
  end

  defp do_wait_for_record_added(ref, expected_name, expected_type, expected_rdata, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref,
       {:record_added,
        %Record{name: ^expected_name, type: ^expected_type, rdata: ^expected_rdata} = record}} ->
        record

      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker on watch_record: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("watch_record failed: #{inspect(err)}")

      {^ref, _other} ->
        do_wait_for_record_added(ref, expected_name, expected_type, expected_rdata, deadline)
    after
      remaining ->
        flunk("timed out waiting for record #{expected_name} #{inspect(expected_type)}")
    end
  end

  defp wait_for_all_for_now(ref) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    do_wait_for_all_for_now(ref, deadline)
  end

  defp collect_service_additions(ref, expected_name, expected_type) do
    first = wait_for_service_added(ref, expected_name, expected_type)
    drain_matching_service_events(ref, :service_added, expected_name, expected_type, [first], 300)
  end

  defp collect_service_removals(ref, expected_name, expected_type, expected_interfaces) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout

    removed =
      do_collect_service_removals(
        ref,
        expected_name,
        expected_type,
        expected_interfaces,
        [],
        deadline
      )

    drain_matching_service_events(
      ref,
      :service_removed,
      expected_name,
      expected_type,
      removed,
      250
    )
  end

  defp do_collect_service_removals(ref, name, type, expected_interfaces, acc, deadline) do
    seen_interfaces = MapSet.new(acc, & &1.interface_index)

    if MapSet.subset?(expected_interfaces, seen_interfaces) do
      Enum.reverse(acc)
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {^ref, {:service_removed, %Instance{name: ^name, type: ^type} = instance}} ->
          do_collect_service_removals(
            ref,
            name,
            type,
            expected_interfaces,
            [instance | acc],
            deadline
          )

        {^ref, {:error, %Error{} = err}} ->
          flunk("browse_services failed during removal: #{inspect(err)}")

        {^ref, _other} ->
          do_collect_service_removals(ref, name, type, expected_interfaces, acc, deadline)
      after
        remaining ->
          flunk(
            "timed out waiting for :service_removed on interfaces #{inspect(expected_interfaces)} " <>
              "(got #{inspect(seen_interfaces)})"
          )
      end
    end
  end

  defp drain_matching_service_events(ref, tag, name, type, acc, settle_ms) do
    receive do
      {^ref, {^tag, %Instance{name: ^name, type: ^type} = instance}} ->
        drain_matching_service_events(ref, tag, name, type, acc ++ [instance], settle_ms)

      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker during settle window: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("browse_services failed during settle window: #{inspect(err)}")

      {^ref, _other} ->
        drain_matching_service_events(ref, tag, name, type, acc, settle_ms)
    after
      settle_ms ->
        acc
    end
  end

  defp collect_all_service_events_until(ref, expected_name, expected_type, settle_ms) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    acc = do_collect_all_until_service_added(ref, expected_name, expected_type, [], deadline)
    drain_all_service_events(ref, settle_ms, acc)
  end

  defp do_collect_all_until_service_added(ref, expected_name, expected_type, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, {:service_added, %Instance{name: ^expected_name, type: ^expected_type}} = event} ->
        [event | acc]

      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker on browse_services: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("browse_services failed: #{inspect(err)}")

      {^ref, event} ->
        do_collect_all_until_service_added(
          ref,
          expected_name,
          expected_type,
          [event | acc],
          deadline
        )
    after
      remaining ->
        flunk(
          "timed out waiting for service #{expected_name} (#{expected_type}); " <>
            "collected=#{inspect(Enum.reverse(acc))}"
        )
    end
  end

  defp drain_all_service_events(ref, settle_ms, acc) do
    receive do
      {^ref, marker} when marker in [:all_for_now, :done] ->
        flunk("unexpected public batch marker during settle window: #{inspect(marker)}")

      {^ref, {:error, %Error{} = err}} ->
        flunk("browse_services failed during settle window: #{inspect(err)}")

      {^ref, event} ->
        drain_all_service_events(ref, settle_ms, [event | acc])
    after
      settle_ms ->
        Enum.reverse(acc)
    end
  end

  defp do_wait_for_all_for_now(ref, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, :all_for_now} ->
        :ok

      {^ref, {:error, %Error{} = err}} ->
        flunk("browser failed before :all_for_now: #{inspect(err)}")

      {^ref, _other} ->
        do_wait_for_all_for_now(ref, deadline)
    after
      remaining ->
        flunk("timed out waiting for :all_for_now")
    end
  end

  defp resolve_matching_txt(zc, instance, expected_txt) do
    with {:ok, %Service{txt: txt}} <-
           Zeroconf.resolve_service(zc, instance, timeout: @resolve_timeout),
         true <- strip_avahi_cookie(txt) == expected_txt do
      {:ok, txt}
    else
      _other -> :retry
    end
  end

  defp wait_for_raw_txt(zc, fqdn, expected_txt) do
    eventually_value(fn ->
      zc
      |> Zeroconf.query_record(fqdn, :txt, timeout: 1_500)
      |> Enum.find_value(:retry, &decode_matching_txt(&1, expected_txt))
    end)
  end

  defp decode_matching_txt(%Record{rdata: rdata}, expected_txt) do
    with {:ok, entries} <- Txt.decode(rdata),
         stripped = strip_avahi_cookie(entries),
         true <- stripped == expected_txt do
      {:ok, stripped}
    else
      _other -> nil
    end
  end

  defp strip_avahi_cookie(entries) do
    Enum.reject(entries, &match?({"org.freedesktop.Avahi.cookie", _}, &1))
  end

  defp matches_host?(reversed, host_name) do
    rev = String.downcase(reversed)
    fqdn = String.downcase(host_name)
    bare = String.trim_trailing(fqdn, ".local")
    rev == fqdn or rev == bare
  end

  defp valid_ip?({a, b, c, d})
       when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
       do: true

  defp valid_ip?({a, b, c, d, e, f, g, h})
       when a in 0..65_535 and b in 0..65_535 and c in 0..65_535 and d in 0..65_535 and
              e in 0..65_535 and f in 0..65_535 and g in 0..65_535 and h in 0..65_535,
       do: true

  defp valid_ip?(_other), do: false

  defp eventually_value(fun, attempts \\ 30)
  defp eventually_value(_fun, 0), do: flunk("condition not met in time")

  defp eventually_value(fun, attempts) do
    case fun.() do
      {:ok, value} ->
        value

      :retry ->
        Process.sleep(100)
        eventually_value(fun, attempts - 1)
    end
  end
end
