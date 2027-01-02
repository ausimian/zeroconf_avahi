defmodule Zeroconf.Avahi.Machine.EntryGroupTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.Machine.EntryGroup

  @path "/Client0/EntryGroup1"

  @service_spec %{
    name: "My App",
    type: "_http._tcp",
    port: 4000,
    domain: "local",
    txt: [{"version", "1"}, "tls"],
    subtypes: ["_admin", "_v2._sub._http._tcp"],
    flags: Flags.service_publish_flags(no_cookie: true)
  }

  @alias_spec %{
    name: "myalias.local",
    address: "192.168.1.50",
    interface: 4,
    protocol: Flags.proto_inet(),
    flags: 0
  }

  @record_spec %{
    name: "myalias.local",
    class: Flags.dns_class_in(),
    type: Flags.dns_type_txt(),
    ttl: 120,
    rdata: <<4, "k=v1">>,
    flags: Flags.record_publish_flags(shared: false)
  }

  describe "service registration lifecycle" do
    test "emits AddService, masked AddServiceSubtype, and Commit, then establishes" do
      g0 = EntryGroup.new(@path)
      refute EntryGroup.committed?(g0)
      refute EntryGroup.freed?(g0)

      {g1, actions1} = EntryGroup.step(g0, {:register, {:service, @service_spec}})
      assert g1.phase == :registering
      assert EntryGroup.committed?(g1)

      assert [
               {:dbus_call, %{member: "AddService", args: svc_args}},
               {:dbus_call, %{member: "AddServiceSubtype", args: sub1_args}},
               {:dbus_call, %{member: "AddServiceSubtype", args: sub2_args}},
               {:dbus_call, %{member: "Commit", args: []}}
             ] = actions1

      assert Enum.at(svc_args, 2) == Flags.publish_no_cookie()
      assert Enum.at(svc_args, 3) == "My App"
      # Subtypes must mask out NO_COOKIE (invalid on AddServiceSubtype in Avahi)
      assert Enum.at(sub1_args, 2) == 0
      assert Enum.at(sub1_args, 6) == "_admin._sub._http._tcp"
      assert Enum.at(sub2_args, 6) == "_v2._sub._http._tcp"

      # Registering signal is a no-op
      assert {^g1, []} = EntryGroup.step(g1, {:state_changed, :registering, ""})

      # Established notifies caller with registration
      {g2, actions2} = EntryGroup.step(g1, {:state_changed, :established, ""})
      assert g2.phase == :established
      assert [{:notify, {:established, {:service, %{name: "My App"}}}}] = actions2
    end

    test "rejects re-registration on a committed group without emitting D-Bus calls" do
      {g1, _} = EntryGroup.step(EntryGroup.new(@path), {:register, {:service, @service_spec}})

      assert {^g1, [{:reply, {:error, :already_committed}}]} =
               EntryGroup.step(g1, {:register, {:service, @service_spec}})

      {g2, _} = EntryGroup.step(g1, {:state_changed, :established, ""})

      assert {^g2, [{:reply, {:error, :already_committed}}]} =
               EntryGroup.step(g2, {:register, {:alias, @alias_spec}})
    end
  end

  describe "alias and record registration lifecycle" do
    test "alias registration always forces AVAHI_PUBLISH_NO_REVERSE" do
      {g1, actions} = EntryGroup.step(EntryGroup.new(@path), {:register, {:alias, @alias_spec}})
      assert g1.phase == :registering

      assert [
               {:dbus_call,
                %{member: "AddAddress", args: [4, 0, flags, "myalias.local", "192.168.1.50"]}},
               {:dbus_call, %{member: "Commit"}}
             ] = actions

      assert band(flags, Flags.publish_no_reverse()) == Flags.publish_no_reverse()
    end

    test "raw record registration and in-place update with AVAHI_PUBLISH_UPDATE" do
      {g1, actions1} =
        EntryGroup.step(EntryGroup.new(@path), {:register, {:record, @record_spec}})

      assert [{:dbus_call, %{member: "AddRecord"}}, {:dbus_call, %{member: "Commit"}}] = actions1

      # Update before established is rejected with no D-Bus calls
      assert {^g1, [{:reply, {:error, :not_established}}]} =
               EntryGroup.step(g1, {:update_record, <<4, "k=v2">>, 60})

      {g2, _} = EntryGroup.step(g1, {:state_changed, :established, ""})

      {g3, [{:dbus_call, %{member: "AddRecord", args: args}}]} =
        EntryGroup.step(g2, {:update_record, <<4, "k=v2">>, 60})

      assert g3.phase == :established
      assert band(Enum.at(args, 2), Flags.publish_update()) == Flags.publish_update()
      assert Enum.at(args, 6) == 60
      assert Enum.at(args, 7) == [4, ?k, ?=, ?v, ?2]

      # Calling update_txt on a record is rejected
      assert {^g3, [{:reply, {:error, :not_a_service}}]} =
               EntryGroup.step(g3, {:update_txt, ["foo"]})
    end
  end

  describe "in-place TXT updates" do
    test "emits UpdateServiceTxt when established and rejects otherwise" do
      g0 = EntryGroup.new(@path)

      assert {^g0, [{:reply, {:error, :not_established}}]} =
               EntryGroup.step(g0, {:update_txt, []})

      {g1, _} = EntryGroup.step(g0, {:register, {:service, @service_spec}})

      assert {^g1, [{:reply, {:error, :not_established}}]} =
               EntryGroup.step(g1, {:update_txt, []})

      {g2, _} = EntryGroup.step(g1, {:state_changed, :established, ""})

      {g3, [{:dbus_call, %{member: "UpdateServiceTxt", args: args}}]} =
        EntryGroup.step(g2, {:update_txt, [{"version", "2"}]})

      assert g3.phase == :established
      assert Enum.at(args, 6) == [~c"version=2"]

      # Calling update_record on a service is rejected
      assert {^g3, [{:reply, {:error, :not_a_record}}]} =
               EntryGroup.step(g3, {:update_record, <<1>>, 60})
    end
  end

  describe "collision handling" do
    test "auto_rename: false immediately fails with :collision and frees" do
      {g1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: false),
          {:register, {:service, @service_spec}}
        )

      {g2, actions} = EntryGroup.step(g1, {:state_changed, :collision, "collision"})
      assert g2.phase == :freed

      assert [
               {:dbus_call, %{member: "Free", path: @path}},
               {:notify, {:error, :collision}}
             ] = actions
    end

    test "auto_rename: true resets, requests alternative name, re-adds with subtypes, and commits" do
      {g1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true, max_retries: 2),
          {:register, {:service, @service_spec}}
        )

      {g2, [{:dbus_call, %{member: "Reset", path: @path}}]} =
        EntryGroup.step(g1, {:state_changed, :collision, ""})

      assert g2.phase == :resetting
      assert g2.retries == 1

      # Uncommitted signal during reset is ignored
      assert {^g2, []} = EntryGroup.step(g2, {:state_changed, :uncommitted, ""})

      {g3, [{:dbus_call, %{member: "GetAlternativeServiceName", args: ["My App"]}}]} =
        EntryGroup.step(g2, :reset_ok)

      assert g3.phase == :renaming

      {g4, actions4} = EntryGroup.step(g3, {:alternative_name, "My App #2"})
      assert g4.phase == :registering

      assert [
               {:dbus_call, %{member: "AddService", args: svc_args}},
               {:dbus_call, %{member: "AddServiceSubtype", args: sub1_args}},
               {:dbus_call, %{member: "AddServiceSubtype", args: sub2_args}},
               {:dbus_call, %{member: "Commit"}}
             ] = actions4

      assert Enum.at(svc_args, 3) == "My App #2"
      assert Enum.at(sub1_args, 3) == "My App #2"
      assert Enum.at(sub2_args, 3) == "My App #2"

      {g5, [{:notify, {:established, {:service, %{name: "My App #2"}}}}]} =
        EntryGroup.step(g4, {:state_changed, :established, ""})

      assert g5.phase == :established
      assert g5.retries == 0
    end

    test "late post-establishment collision resets retries on establish and preserves updated TXT" do
      {g1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true, max_retries: 1),
          {:register, {:service, @service_spec}}
        )

      # Initial collision uses 1 retry and establishes as "My App #2" (resets retries to 0)
      {g2, _} = EntryGroup.step(g1, {:state_changed, :collision, ""})
      {g3, _} = EntryGroup.step(g2, :reset_ok)
      {g4, _} = EntryGroup.step(g3, {:alternative_name, "My App #2"})
      {g5, _} = EntryGroup.step(g4, {:state_changed, :established, ""})
      assert g5.phase == :established
      assert g5.retries == 0

      # In-place TXT update while established
      {g6, [{:dbus_call, %{member: "UpdateServiceTxt", args: txt_args}}]} =
        EntryGroup.step(g5, {:update_txt, [{"version", "2"}]})

      assert Enum.at(txt_args, 3) == "My App #2"

      # Late collision still gets its full max_retries budget and re-adds with updated TXT
      {g7, [{:dbus_call, %{member: "Reset"}}]} =
        EntryGroup.step(g6, {:state_changed, :collision, "late conflict"})

      assert g7.phase == :resetting
      assert g7.retries == 1

      {g8, [{:dbus_call, %{member: "GetAlternativeServiceName", args: ["My App #2"]}}]} =
        EntryGroup.step(g7, :reset_ok)

      {g9,
       [
         {:dbus_call, %{member: "AddService", args: add_args}},
         {:dbus_call, %{member: "AddServiceSubtype", args: sub1_args}},
         {:dbus_call, %{member: "AddServiceSubtype", args: sub2_args}},
         {:dbus_call, %{member: "Commit"}}
       ]} = EntryGroup.step(g8, {:alternative_name, "My App #3"})

      assert Enum.at(add_args, 3) == "My App #3"
      assert Enum.at(add_args, 8) == [~c"version=2"]
      assert Enum.at(sub1_args, 3) == "My App #3"
      assert Enum.at(sub2_args, 3) == "My App #3"

      {g10,
       [{:notify, {:established, {:service, %{name: "My App #3", txt: [{"version", "2"}]}}}}]} =
        EntryGroup.step(g9, {:state_changed, :established, ""})

      assert g10.phase == :established
      assert g10.retries == 0
    end

    test "auto_rename: true terminates cleanly when max_retries is exhausted" do
      {g1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true, max_retries: 1),
          {:register, {:service, @service_spec}}
        )

      # Retry 1
      {g2, [{:dbus_call, %{member: "Reset"}}]} =
        EntryGroup.step(g1, {:state_changed, :collision, ""})

      {g3, [{:dbus_call, %{member: "GetAlternativeServiceName"}}]} =
        EntryGroup.step(g2, :reset_ok)

      {g4, _} = EntryGroup.step(g3, {:alternative_name, "My App #2"})
      assert g4.retries == 1

      # Retry exhausted -> Free + {:error, :collision}
      {g5, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, :collision}}]} =
        EntryGroup.step(g4, {:state_changed, :collision, ""})

      assert g5.phase == :freed
    end

    test "collision on alias or record always frees even if auto_rename: true" do
      {g1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true, max_retries: 3),
          {:register, {:alias, @alias_spec}}
        )

      {g2, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, :collision}}]} =
        EntryGroup.step(g1, {:state_changed, :collision, ""})

      assert g2.phase == :freed
    end

    test "synchronous D-Bus CollisionError on AddService with auto_rename: false frees with :collision" do
      for reason <- [
            :collision,
            Messages.collision_error(),
            {Messages.collision_error(), "Local name collision"}
          ] do
        {g1, _} =
          EntryGroup.step(
            EntryGroup.new(@path, auto_rename: false),
            {:register, {:service, @service_spec}}
          )

        {g2, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, :collision}}]} =
          EntryGroup.step(g1, {:dbus_error, reason})

        assert g2.phase == :freed
      end
    end

    test "synchronous D-Bus CollisionError on AddService with auto_rename: true resets, renames, and re-adds" do
      {g1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true, max_retries: 2),
          {:register, {:service, @service_spec}}
        )

      {g2, [{:dbus_call, %{member: "Reset"}}]} =
        EntryGroup.step(g1, {:dbus_error, {Messages.collision_error(), "Local name collision"}})

      assert g2.phase == :resetting
      assert g2.retries == 1

      {g3, [{:dbus_call, %{member: "GetAlternativeServiceName", args: ["My App"]}}]} =
        EntryGroup.step(g2, :reset_ok)

      assert g3.phase == :renaming

      {g4,
       [
         {:dbus_call, %{member: "AddService", args: add_args}},
         {:dbus_call, %{member: "AddServiceSubtype"}},
         {:dbus_call, %{member: "AddServiceSubtype"}},
         {:dbus_call, %{member: "Commit"}}
       ]} = EntryGroup.step(g3, {:alternative_name, "My App #2"})

      assert g4.phase == :registering
      assert Enum.at(add_args, 3) == "My App #2"

      # Second local collision still within retry budget (retries 1 -> 2)
      {g5, [{:dbus_call, %{member: "Reset"}}]} =
        EntryGroup.step(g4, {:dbus_error, Messages.collision_error()})

      assert g5.phase == :resetting
      assert g5.retries == 2

      {g6, _} = EntryGroup.step(g5, :reset_ok)
      {g7, _} = EntryGroup.step(g6, {:alternative_name, "My App #3"})

      # Third local collision exhausts max_retries -> Free + {:error, :collision}
      {g8, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, :collision}}]} =
        EntryGroup.step(g7, {:dbus_error, Messages.collision_error()})

      assert g8.phase == :freed
    end

    test "synchronous D-Bus CollisionError on record or non-registering active phase normalizes to :collision" do
      # Local record collision even with auto_rename: true
      {r1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true, max_retries: 3),
          {:register, {:record, @record_spec}}
        )

      {r2, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, :collision}}]} =
        EntryGroup.step(r1, {:dbus_error, Messages.collision_error()})

      assert r2.phase == :freed

      # Active non-registering phase (:established) normalizes D-Bus CollisionError to :collision
      {est, _} = EntryGroup.step(r1, {:state_changed, :established, ""})

      {est_freed, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, :collision}}]} =
        EntryGroup.step(est, {:dbus_error, {Messages.collision_error(), "Update collision"}})

      assert est_freed.phase == :freed
    end
  end

  describe "Avahi interface, protocol, and TTL validation" do
    test "rejects out-of-range interface and protocol on registration" do
      g0 = EntryGroup.new(@path)

      for bad_spec <- [
            Map.put(@service_spec, :interface, -2),
            Map.put(@service_spec, :interface, 2_147_483_648),
            Map.put(@service_spec, :protocol, 2),
            Map.put(@service_spec, :protocol, -2)
          ] do
        assert {^g0, [{:reply, {:error, :invalid_registration}}]} =
                 EntryGroup.step(g0, {:register, {:service, bad_spec}})
      end

      assert {^g0, [{:reply, {:error, :invalid_registration}}]} =
               EntryGroup.step(g0, {:register, {:alias, Map.put(@alias_spec, :protocol, 99)}})

      assert {^g0, [{:reply, {:error, :invalid_registration}}]} =
               EntryGroup.step(g0, {:register, {:record, Map.put(@record_spec, :interface, -2)}})
    end

    test "rejects ttl == 0 on record registration and update_record" do
      g0 = EntryGroup.new(@path)

      assert {^g0, [{:reply, {:error, :invalid_registration}}]} =
               EntryGroup.step(g0, {:register, {:record, Map.put(@record_spec, :ttl, 0)}})

      {g1, _} = EntryGroup.step(g0, {:register, {:record, @record_spec}})
      {g2, _} = EntryGroup.step(g1, {:state_changed, :established, ""})

      assert {^g2, [{:reply, {:error, :invalid_update}}]} =
               EntryGroup.step(g2, {:update_record, <<1, 2, 3, 4>>, 0})
    end
  end

  describe "cancellation, failures, and terminal :freed behavior" do
    test "cancellation during any active phase emits Free once and ignores subsequent events" do
      # Uncommitted
      {f0, [{:dbus_call, %{member: "Free"}}]} = EntryGroup.step(EntryGroup.new(@path), :cancel)
      assert f0.phase == :freed

      # Registering
      {r1, _} =
        EntryGroup.step(
          EntryGroup.new(@path, auto_rename: true),
          {:register, {:service, @service_spec}}
        )

      {f1, [{:dbus_call, %{member: "Free"}}]} = EntryGroup.step(r1, :cancel)
      assert f1.phase == :freed

      # Resetting
      {rst, _} = EntryGroup.step(r1, {:state_changed, :collision, ""})
      assert rst.phase == :resetting
      {f2, [{:dbus_call, %{member: "Free"}}]} = EntryGroup.step(rst, :cancel)
      assert f2.phase == :freed

      # Renaming
      {ren, _} = EntryGroup.step(rst, :reset_ok)
      assert ren.phase == :renaming
      {f3, [{:dbus_call, %{member: "Free"}}]} = EntryGroup.step(ren, :cancel)
      assert f3.phase == :freed

      # Once freed, no event emits D-Bus calls or leaves :freed
      for event <- [
            :cancel,
            :reset_ok,
            {:alternative_name, "My App #3"},
            {:state_changed, :established, ""},
            {:state_changed, :collision, ""},
            {:state_changed, :failure, "err"},
            {:dbus_error, :timeout},
            :disconnected
          ] do
        assert {^f3, []} = EntryGroup.step(f3, event)
      end

      assert {^f3, [{:reply, {:error, :freed}}]} =
               EntryGroup.step(f3, {:register, {:service, @service_spec}})

      assert {^f3, [{:reply, {:error, :freed}}]} = EntryGroup.step(f3, {:update_txt, []})

      assert {^f3, [{:reply, {:error, :freed}}]} =
               EntryGroup.step(f3, {:update_record, <<>>, 10})
    end

    test "failure and disconnect transitions" do
      {g1, _} = EntryGroup.step(EntryGroup.new(@path), {:register, {:service, @service_spec}})

      {gf, [{:dbus_call, %{member: "Free"}}, {:notify, {:error, {:avahi_failure, "daemon"}}}]} =
        EntryGroup.step(g1, {:state_changed, :failure, "daemon"})

      assert gf.phase == :freed

      {gd, [{:notify, {:error, :disconnected}}]} = EntryGroup.step(g1, :disconnected)
      assert gd.phase == :freed
    end
  end
end
