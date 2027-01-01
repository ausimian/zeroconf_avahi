defmodule Zeroconf.Avahi.Codec.MessagesTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}

  defp assert_rebus_roundtrip(call) do
    assert {:ok, msg} =
             Rebus.Message.new(:method_call,
               destination: call.destination,
               path: call.path,
               interface: call.interface,
               member: call.member,
               signature: call.signature,
               body: call.args
             )

    assert {:ok, iodata} = Rebus.Message.encode(msg)
    assert {:ok, decoded} = Rebus.Message.decode(IO.iodata_to_binary(iodata))
    assert decoded.header_fields.destination == call.destination
    assert decoded.header_fields.path == call.path
    assert decoded.header_fields.interface == call.interface
    assert decoded.header_fields.member == call.member
    assert Rebus.Message.signature(decoded) == call.signature
    assert decoded.body == call.args
  end

  describe "Server2 method call builders (Rebus wire-verified)" do
    test "EntryGroupNew" do
      call = Messages.entry_group_new()
      assert call.interface == "org.freedesktop.Avahi.Server2"
      assert call.path == "/"
      assert call.member == "EntryGroupNew"
      assert call.signature == ""
      assert call.args == []
      assert_rebus_roundtrip(call)
    end

    test "Prepare methods" do
      calls = [
        {Messages.service_browser_prepare(-1, -1, "_http._tcp", "local", 0),
         "ServiceBrowserPrepare", "iissu"},
        {Messages.service_type_browser_prepare(-1, -1, "local", 0), "ServiceTypeBrowserPrepare",
         "iisu"},
        {Messages.domain_browser_prepare(-1, -1, "", Flags.domain_browser_browse(), 0),
         "DomainBrowserPrepare", "iisiu"},
        {Messages.service_resolver_prepare(-1, -1, "My App", "_http._tcp", "local", -1, 0),
         "ServiceResolverPrepare", "iisssiu"},
        {Messages.host_name_resolver_prepare(-1, -1, "myhost.local", 0, 0),
         "HostNameResolverPrepare", "iisiu"},
        {Messages.record_browser_prepare(-1, -1, "myhost.local", 1, 16, 0),
         "RecordBrowserPrepare", "iisqqu"}
      ]

      for {call, member, sig} <- calls do
        assert call.destination == "org.freedesktop.Avahi"
        assert call.path == "/"
        assert call.interface == "org.freedesktop.Avahi.Server2"
        assert call.member == member
        assert call.signature == sig
        assert_rebus_roundtrip(call)
      end
    end

    test "GetAlternativeServiceName and ResolveAddress" do
      alt = Messages.get_alternative_service_name("My App")
      assert alt.member == "GetAlternativeServiceName"
      assert alt.signature == "s"
      assert alt.args == ["My App"]
      assert_rebus_roundtrip(alt)

      rev = Messages.resolve_address(-1, 0, "192.168.1.50", 0)
      assert rev.member == "ResolveAddress"
      assert rev.signature == "iisu"
      assert rev.args == [-1, 0, "192.168.1.50", 0]
      assert_rebus_roundtrip(rev)
    end
  end

  describe "EntryGroup method call builders (Rebus wire-verified)" do
    @group_path "/Client0/EntryGroup1"

    test "AddService, AddServiceSubtype, UpdateServiceTxt" do
      add_svc =
        Messages.add_service(@group_path, %{
          interface: -1,
          protocol: -1,
          flags: 0,
          name: "My App",
          type: "_http._tcp",
          domain: "local",
          host: nil,
          port: 4000,
          txt: [{"version", "1"}, "tls"]
        })

      assert add_svc.interface == "org.freedesktop.Avahi.EntryGroup"
      assert add_svc.member == "AddService"
      assert add_svc.signature == "iiussssqaay"

      assert add_svc.args == [
               -1,
               -1,
               0,
               "My App",
               "_http._tcp",
               "local",
               "",
               4000,
               [~c"version=1", ~c"tls"]
             ]

      assert_rebus_roundtrip(add_svc)

      add_sub =
        Messages.add_service_subtype(@group_path, %{
          interface: -1,
          protocol: -1,
          flags: 0,
          name: "My App",
          type: "_http._tcp",
          domain: "local",
          subtype: "_admin._sub._http._tcp"
        })

      assert add_sub.signature == "iiussss"
      assert_rebus_roundtrip(add_sub)

      upd_txt =
        Messages.update_service_txt(@group_path, %{
          interface: -1,
          protocol: -1,
          flags: 0,
          name: "My App",
          type: "_http._tcp",
          domain: "local",
          txt: [{"version", "2"}]
        })

      assert upd_txt.signature == "iiusssaay"
      assert_rebus_roundtrip(upd_txt)
    end

    test "AddAddress always sets AVAHI_PUBLISH_NO_REVERSE" do
      call =
        Messages.add_address(@group_path, %{
          interface: 4,
          protocol: 0,
          flags: 0,
          name: "alias.local",
          address: "192.168.1.50"
        })

      assert call.member == "AddAddress"
      assert call.signature == "iiuss"
      [_if, _proto, flags, "alias.local", "192.168.1.50"] = call.args
      assert band(flags, Flags.publish_no_reverse()) == Flags.publish_no_reverse()
      assert_rebus_roundtrip(call)
    end

    test "AddRecord encodes binary rdata as Rebus byte list" do
      call =
        Messages.add_record(@group_path, %{
          interface: -1,
          protocol: -1,
          flags: Flags.publish_unique(),
          name: "myalias.local",
          class: 1,
          type: 16,
          ttl: 120,
          rdata: <<3, "foo">>
        })

      assert call.member == "AddRecord"
      assert call.signature == "iiusqquay"
      assert List.last(call.args) == [3, ?f, ?o, ?o]
      assert_rebus_roundtrip(call)
    end

    test "Commit, Reset, Free, GetState, and Browser/Resolver Start/Free" do
      for call <- [
            Messages.entry_group_commit(@group_path),
            Messages.entry_group_reset(@group_path),
            Messages.entry_group_free(@group_path),
            Messages.entry_group_get_state(@group_path),
            Messages.start(Messages.service_browser_interface(), "/Client0/ServiceBrowser1"),
            Messages.free(Messages.service_browser_interface(), "/Client0/ServiceBrowser1")
          ] do
        assert call.signature == ""
        assert call.args == []
        assert_rebus_roundtrip(call)
      end
    end
  end

  describe "reply decoders" do
    test "decodes valid replies and rejects malformed payloads" do
      assert Messages.decode_object_path_reply(["/Client0/EntryGroup1"]) ==
               {:ok, "/Client0/EntryGroup1"}

      assert Messages.decode_object_path_reply([""]) == {:error, :malformed_reply}
      assert Messages.decode_object_path_reply([]) == {:error, :malformed_reply}
      assert Messages.decode_object_path_reply(:bad) == {:error, :malformed_reply}

      assert Messages.decode_alternative_service_name_reply(["My App #2"]) == {:ok, "My App #2"}
      assert Messages.decode_alternative_service_name_reply([""]) == {:error, :malformed_reply}
      assert Messages.decode_alternative_service_name_reply([123]) == {:error, :malformed_reply}

      assert Messages.decode_entry_group_state_reply([2]) == {:ok, :established}
      assert Messages.decode_entry_group_state_reply([99]) == {:error, :malformed_reply}
      assert Messages.decode_entry_group_state_reply([]) == {:error, :malformed_reply}

      assert Messages.decode_resolve_address_reply([2, 0, 0, "192.168.1.50", "host.local", 4]) ==
               {:ok,
                %{
                  interface: 2,
                  protocol: 0,
                  aprotocol: 0,
                  address: "192.168.1.50",
                  name: "host.local",
                  flags: 4
                }}

      assert Messages.decode_resolve_address_reply([2, 0, 0, "192.168.1.50", "host.local", -1]) ==
               {:error, :malformed_reply}

      assert Messages.decode_resolve_address_reply([-2, 0, 0, "192.168.1.50", "host.local", 4]) ==
               {:error, :malformed_reply}

      assert Messages.decode_resolve_address_reply([
               2_147_483_648,
               0,
               0,
               "192.168.1.50",
               "host.local",
               4
             ]) == {:error, :malformed_reply}

      assert Messages.decode_resolve_address_reply([2, 2, 0, "192.168.1.50", "host.local", 4]) ==
               {:error, :malformed_reply}

      assert Messages.decode_resolve_address_reply([2, 0, 2, "192.168.1.50", "host.local", 4]) ==
               {:error, :malformed_reply}

      assert Messages.decode_resolve_address_reply(:bad) == {:error, :malformed_reply}
    end
  end

  describe "signal decoding" do
    test "EntryGroup and Server2 StateChanged signals" do
      assert Messages.decode_signal(Messages.entry_group_interface(), "StateChanged", [2, ""]) ==
               {:ok, {:state_changed, :established, ""}}

      assert Messages.decode_signal(Messages.entry_group_interface(), "StateChanged", [
               3,
               "org.freedesktop.Avahi.CollisionError"
             ]) == {:ok, {:state_changed, :collision, "org.freedesktop.Avahi.CollisionError"}}

      assert Messages.decode_signal(Messages.entry_group_interface(), "StateChanged", [99, ""]) ==
               {:error, :malformed_signal}

      assert Messages.decode_signal(Messages.server2_interface(), "StateChanged", [2, ""]) ==
               {:ok, {:server_state_changed, :running, ""}}

      assert Messages.decode_signal("org.freedesktop.Avahi.Server", "StateChanged", [1, ""]) ==
               {:ok, {:server_state_changed, :registering, ""}}
    end

    test "ServiceBrowser, ServiceTypeBrowser, DomainBrowser, RecordBrowser signals" do
      assert Messages.decode_signal(Messages.service_browser_interface(), "ItemNew", [
               2,
               0,
               "My App",
               "_http._tcp",
               "local",
               4
             ]) ==
               {:ok,
                {:item_new,
                 %{
                   interface: 2,
                   protocol: 0,
                   name: "My App",
                   type: "_http._tcp",
                   domain: "local",
                   flags: 4
                 }}}

      assert Messages.decode_signal(Messages.service_browser_interface(), "ItemRemove", [
               2,
               0,
               "My App",
               "_http._tcp",
               "local",
               4
             ]) ==
               {:ok,
                {:item_remove,
                 %{
                   interface: 2,
                   protocol: 0,
                   name: "My App",
                   type: "_http._tcp",
                   domain: "local",
                   flags: 4
                 }}}

      assert Messages.decode_signal(Messages.service_browser_interface(), "AllForNow", []) ==
               {:ok, :all_for_now}

      assert Messages.decode_signal(Messages.service_browser_interface(), "CacheExhausted", []) ==
               {:ok, :cache_exhausted}

      assert Messages.decode_signal(Messages.service_browser_interface(), "Failure", ["boom"]) ==
               {:ok, {:failure, "boom"}}

      assert Messages.decode_signal(Messages.service_type_browser_interface(), "ItemNew", [
               2,
               0,
               "_http._tcp",
               "local",
               4
             ]) ==
               {:ok,
                {:item_new,
                 %{interface: 2, protocol: 0, type: "_http._tcp", domain: "local", flags: 4}}}

      assert Messages.decode_signal(Messages.domain_browser_interface(), "ItemNew", [
               2,
               0,
               "local",
               4
             ]) == {:ok, {:item_new, %{interface: 2, protocol: 0, domain: "local", flags: 4}}}

      assert Messages.decode_signal(Messages.record_browser_interface(), "ItemNew", [
               2,
               0,
               "alias.local",
               1,
               1,
               [192, 168, 1, 50],
               4
             ]) ==
               {:ok,
                {:item_new,
                 %{
                   interface: 2,
                   protocol: 0,
                   name: "alias.local",
                   class: 1,
                   type: 1,
                   rdata: <<192, 168, 1, 50>>,
                   flags: 4
                 }}}

      # Rejects out-of-range byte in rdata without raising
      assert Messages.decode_signal(Messages.record_browser_interface(), "ItemNew", [
               2,
               0,
               "alias.local",
               1,
               1,
               [256],
               4
             ]) == {:error, :malformed_signal}
    end

    test "ServiceResolver and HostNameResolver signals" do
      assert Messages.decode_signal(Messages.service_resolver_interface(), "Found", [
               2,
               0,
               "My App",
               "_http._tcp",
               "local",
               "myhost.local",
               0,
               "192.168.1.50",
               4000,
               [~c"version=1", ~c"tls"],
               4
             ]) ==
               {:ok,
                {:found,
                 %{
                   interface: 2,
                   protocol: 0,
                   name: "My App",
                   type: "_http._tcp",
                   domain: "local",
                   host: "myhost.local",
                   aprotocol: 0,
                   address: "192.168.1.50",
                   port: 4000,
                   txt: ["version=1", "tls"],
                   flags: 4
                 }}}

      assert Messages.decode_signal(Messages.host_name_resolver_interface(), "Found", [
               2,
               0,
               "myhost.local",
               0,
               "192.168.1.50",
               4
             ]) ==
               {:ok,
                {:found,
                 %{
                   interface: 2,
                   protocol: 0,
                   name: "myhost.local",
                   aprotocol: 0,
                   address: "192.168.1.50",
                   flags: 4
                 }}}

      assert Messages.decode_signal(Messages.service_resolver_interface(), "Failure", ["timeout"]) ==
               {:ok, {:failure, "timeout"}}
    end

    test "rejects out-of-range Avahi interface and protocol values in signals" do
      # interface < -1 and interface > max_i32
      assert Messages.decode_signal(Messages.service_browser_interface(), "ItemNew", [
               -2,
               0,
               "My App",
               "_http._tcp",
               "local",
               4
             ]) == {:error, :malformed_signal}

      assert Messages.decode_signal(Messages.service_browser_interface(), "ItemNew", [
               2_147_483_648,
               0,
               "My App",
               "_http._tcp",
               "local",
               4
             ]) == {:error, :malformed_signal}

      # protocol outside [-1, 0, 1]
      assert Messages.decode_signal(Messages.service_browser_interface(), "ItemNew", [
               2,
               2,
               "My App",
               "_http._tcp",
               "local",
               4
             ]) == {:error, :malformed_signal}

      # aprotocol outside [-1, 0, 1]
      assert Messages.decode_signal(Messages.host_name_resolver_interface(), "Found", [
               2,
               0,
               "myhost.local",
               99,
               "192.168.1.50",
               4
             ]) == {:error, :malformed_signal}

      assert Messages.decode_signal(Messages.service_resolver_interface(), "Found", [
               2,
               0,
               "My App",
               "_http._tcp",
               "local",
               "myhost.local",
               -2,
               "192.168.1.50",
               4000,
               [],
               4
             ]) == {:error, :malformed_signal}

      # Valid boundary values (-1 interface, -1/0/1 protocol) pass into Flags without raising
      {:ok, {:item_new, item}} =
        Messages.decode_signal(Messages.service_browser_interface(), "ItemNew", [
          -1,
          -1,
          "My App",
          "_http._tcp",
          "local",
          4
        ])

      assert Flags.index_from_interface(item.interface) == 0
      assert Flags.family_from_proto(item.protocol) == {:ok, :any}
    end

    test "malformed and unknown signals never raise" do
      for iface <- [nil, :bad, 123, "org.unknown", Messages.service_resolver_interface()],
          member <- [nil, :bad, "Unknown", "Found", "AllForNow", "ItemNew"],
          body <- [nil, :bad, 1, [], ["x"], [1, 2, 3], [1 | 2]] do
        result = Messages.decode_signal(iface, member, body)

        assert match?({:ok, _}, result) or
                 result in [{:error, :unknown_signal}, {:error, :malformed_signal}]
      end
    end
  end

  describe "byte-array and subtype helpers" do
    test "binary_to_bytes/1 and bytes_to_binary/1 round-trip" do
      for bin <- [<<>>, "hello", <<0, 127, 128, 255>>] do
        bytes = Messages.binary_to_bytes(bin)
        assert Messages.bytes_to_binary(bytes) == {:ok, bin}
      end

      assert Messages.bytes_to_binary([-1]) == {:error, :invalid_bytes}
      assert Messages.bytes_to_binary([256]) == {:error, :invalid_bytes}
      assert Messages.bytes_to_binary([:a]) == {:error, :invalid_bytes}
      assert Messages.bytes_to_binary([1 | 2]) == {:error, :invalid_bytes}
      assert Messages.bytes_to_binary(:not_a_list) == {:error, :invalid_bytes}
    end

    test "encode_txt/1 and decode_txt/1 round-trip" do
      encoded = Messages.encode_txt([{"k", "v"}, "flag", {"bin", <<0, 255>>}])
      assert Messages.decode_txt(encoded) == {:ok, ["k=v", "flag", <<"bin=", 0, 255>>]}
      assert Messages.decode_txt([[:bad]]) == {:error, :malformed_txt}
      assert Messages.decode_txt(:bad) == {:error, :malformed_txt}
    end

    test "format_service_subtype/2 formats short labels and is idempotent" do
      assert Messages.format_service_subtype("_admin", "_http._tcp") == "_admin._sub._http._tcp"

      assert Messages.format_service_subtype("_admin._sub._http._tcp", "_http._tcp") ==
               "_admin._sub._http._tcp"
    end

    test "collision_error/0 and collision_error?/1 match Avahi collision error forms" do
      assert Messages.collision_error() == "org.freedesktop.Avahi.CollisionError"
      assert Messages.collision_error?(:collision)
      assert Messages.collision_error?("org.freedesktop.Avahi.CollisionError")

      assert Messages.collision_error?(
               {"org.freedesktop.Avahi.CollisionError", "Local collision"}
             )

      refute Messages.collision_error?("org.freedesktop.Avahi.InvalidHostNameError")
      refute Messages.collision_error?({"org.freedesktop.Avahi.TimeoutError", "timeout"})
      refute Messages.collision_error?(:timeout)
      refute Messages.collision_error?(nil)
    end
  end
end
