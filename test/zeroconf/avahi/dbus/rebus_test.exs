defmodule Zeroconf.Avahi.DBus.RebusTest do
  use ExUnit.Case, async: true

  alias Zeroconf.Avahi.Codec.Messages
  alias Zeroconf.Avahi.DBus.Rebus, as: RebusAdapter

  describe "handle_msg/2" do
    test "decodes inbound Rebus signal messages" do
      conn = %{pid: self(), mon_ref: make_ref(), match_timeout: 5_000}
      sub_ref = make_ref()

      msg =
        Rebus.Message.new!(:signal,
          path: "/Client0/ServiceBrowser1",
          interface: "org.freedesktop.Avahi.ServiceBrowser",
          member: "AllForNow"
        )

      assert {:signal, ^sub_ref,
              %{
                path: "/Client0/ServiceBrowser1",
                interface: "org.freedesktop.Avahi.ServiceBrowser",
                member: "AllForNow",
                body: []
              }} = RebusAdapter.handle_msg(conn, {sub_ref, msg})
    end

    test "classifies connection :DOWN as {:disconnected, reason}" do
      pid = spawn(fn -> :ok end)
      mon_ref = make_ref()
      conn = %{pid: pid, mon_ref: mon_ref, match_timeout: 5_000}

      assert {:disconnected, :closed} =
               RebusAdapter.handle_msg(conn, {:DOWN, mon_ref, :process, pid, :closed})
    end

    test "classifies :rebus_match_uncertain as {:disconnected, :match_rule_uncertain}" do
      pid = self()
      conn = %{pid: pid, mon_ref: make_ref(), match_timeout: 5_000}
      rule = Rebus.MatchRule.new!(interface: "org.freedesktop.Avahi.EntryGroup")

      assert {:disconnected, :match_rule_uncertain} =
               RebusAdapter.handle_msg(conn, {:rebus_match_uncertain, pid, nil, rule})
    end

    test "ignores unrelated messages and non-signal Rebus messages" do
      conn = %{pid: self(), mon_ref: make_ref(), match_timeout: 5_000}
      other_mon = make_ref()

      assert :ignore ==
               RebusAdapter.handle_msg(conn, {:DOWN, other_mon, :process, self(), :normal})

      assert :ignore == RebusAdapter.handle_msg(conn, :unrelated)
    end
  end

  describe "build_method_call/1" do
    test "omits SIGNATURE header field on empty-body calls" do
      {:ok, msg} = RebusAdapter.build_method_call(Messages.entry_group_new())
      refute Map.has_key?(msg.header_fields, :signature)
      assert msg.body == []
    end

    test "includes SIGNATURE header field on non-empty calls" do
      {:ok, msg} =
        RebusAdapter.build_method_call(Messages.get_alternative_service_name("My App"))

      assert msg.header_fields.signature == "s"
      assert msg.body == ["My App"]
    end
  end

  describe "resolve_rule_sender/4" do
    test "synchronously resolves well-known Avahi sender to its unique bus name" do
      rule = %{
        sender: "org.freedesktop.Avahi",
        path: "/Client0/ServiceBrowser1",
        interface: "org.freedesktop.Avahi.ServiceBrowser"
      }

      caller = fn %Rebus.Message{header_fields: headers, body: body}, _timeout ->
        assert headers.destination == "org.freedesktop.DBus"
        assert headers.member == "GetNameOwner"
        assert body == ["org.freedesktop.Avahi"]

        reply =
          Rebus.Message.new!(:method_return,
            reply_serial: 1,
            signature: "s",
            body: [":1.42"]
          )

        {:ok, reply}
      end

      assert {:ok, %{sender: ":1.42", path: "/Client0/ServiceBrowser1"}} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, caller)
    end

    test "keeps well-known sender on NameHasNoOwner (pre-activation broadcast watch)" do
      rule = %{
        sender: "org.freedesktop.Avahi",
        path: "/",
        interface: "org.freedesktop.Avahi.Server2",
        member: "StateChanged"
      }

      caller = fn _msg, _timeout ->
        err =
          Rebus.Message.new!(:error,
            error_name: "org.freedesktop.DBus.Error.NameHasNoOwner",
            reply_serial: 1,
            signature: "s",
            body: ["Could not get owner of name 'org.freedesktop.Avahi'"]
          )

        {:error, {:dbus_error, err}}
      end

      assert {:ok, ^rule} = RebusAdapter.resolve_rule_sender(self(), rule, 5_000, caller)
    end

    test "auto-activates Avahi via Server2.GetState and retries GetNameOwner on NameHasNoOwner for ServiceResolver" do
      rule = %{
        sender: "org.freedesktop.Avahi",
        interface: "org.freedesktop.Avahi.ServiceResolver"
      }

      {:ok, agent} = Agent.start_link(fn -> [] end)

      caller = fn %Rebus.Message{header_fields: headers, body: body}, _timeout ->
        step =
          Agent.get_and_update(agent, fn calls ->
            next = calls ++ [{headers.destination, headers.interface, headers.member, body}]
            {length(next), next}
          end)

        case step do
          1 ->
            err =
              Rebus.Message.new!(:error,
                error_name: "org.freedesktop.DBus.Error.NameHasNoOwner",
                reply_serial: 1,
                signature: "s",
                body: ["Could not get owner of name 'org.freedesktop.Avahi'"]
              )

            {:error, {:dbus_error, err}}

          2 ->
            assert headers.destination == "org.freedesktop.Avahi"
            assert headers.path == "/"
            assert headers.interface == "org.freedesktop.Avahi.Server2"
            assert headers.member == "GetState"
            assert body == []

            reply =
              Rebus.Message.new!(:method_return,
                reply_serial: 2,
                signature: "i",
                body: [2]
              )

            {:ok, reply}

          3 ->
            assert headers.destination == "org.freedesktop.DBus"
            assert headers.member == "GetNameOwner"
            assert body == ["org.freedesktop.Avahi"]

            reply =
              Rebus.Message.new!(:method_return,
                reply_serial: 3,
                signature: "s",
                body: [":1.77"]
              )

            {:ok, reply}
        end
      end

      assert {:ok, %{sender: ":1.77", interface: "org.freedesktop.Avahi.ServiceResolver"}} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, caller)

      assert Agent.get(agent, & &1) == [
               {"org.freedesktop.DBus", "org.freedesktop.DBus", "GetNameOwner",
                ["org.freedesktop.Avahi"]},
               {"org.freedesktop.Avahi", "org.freedesktop.Avahi.Server2", "GetState", []},
               {"org.freedesktop.DBus", "org.freedesktop.DBus", "GetNameOwner",
                ["org.freedesktop.Avahi"]}
             ]

      Agent.stop(agent)
    end

    test "returns error instead of well-known sender when ServiceResolver activation or retry fails" do
      rule = %{
        sender: "org.freedesktop.Avahi",
        interface: "org.freedesktop.Avahi.ServiceResolver"
      }

      name_has_no_owner =
        Rebus.Message.new!(:error,
          error_name: "org.freedesktop.DBus.Error.NameHasNoOwner",
          reply_serial: 1,
          signature: "s",
          body: ["no owner"]
        )

      # Case 1: activation call (GetState) fails
      activation_fail_caller = fn %Rebus.Message{header_fields: headers}, _timeout ->
        case headers.member do
          "GetNameOwner" ->
            {:error, {:dbus_error, name_has_no_owner}}

          "GetState" ->
            err =
              Rebus.Message.new!(:error,
                error_name: "org.freedesktop.DBus.Error.ServiceUnknown",
                reply_serial: 2,
                signature: "s",
                body: ["not activatable"]
              )

            {:error, {:dbus_error, err}}
        end
      end

      assert {:error,
              {:dbus_error, {"org.freedesktop.DBus.Error.ServiceUnknown", "not activatable"}}} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, activation_fail_caller)

      # Case 2: activation succeeds, but retry GetNameOwner still returns NameHasNoOwner
      retry_no_owner_caller = fn %Rebus.Message{header_fields: headers}, _timeout ->
        case headers.member do
          "GetNameOwner" ->
            {:error, {:dbus_error, name_has_no_owner}}

          "GetState" ->
            {:ok, Rebus.Message.new!(:method_return, reply_serial: 2, signature: "i", body: [2])}
        end
      end

      assert {:error, {:dbus_error, {"org.freedesktop.DBus.Error.NameHasNoOwner", "no owner"}}} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, retry_no_owner_caller)

      # Case 3: activation succeeds, but retry GetNameOwner returns a non-unique name
      retry_non_unique_caller = fn %Rebus.Message{header_fields: headers}, _timeout ->
        case headers.member do
          "GetNameOwner" ->
            {:ok,
             Rebus.Message.new!(:method_return,
               reply_serial: 3,
               signature: "s",
               body: ["org.freedesktop.Avahi"]
             )}

          "GetState" ->
            {:ok, Rebus.Message.new!(:method_return, reply_serial: 2, signature: "i", body: [2])}
        end
      end

      assert {:error, :invalid_bus_reply} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, retry_non_unique_caller)
    end

    test "propagates other D-Bus and transport errors cleanly" do
      rule = %{sender: "org.freedesktop.Avahi", path: "/Client0/Obj1"}

      err_caller = fn _msg, _timeout ->
        err =
          Rebus.Message.new!(:error,
            error_name: "org.freedesktop.DBus.Error.AccessDenied",
            reply_serial: 1,
            signature: "s",
            body: ["denied"]
          )

        {:error, {:dbus_error, err}}
      end

      assert {:error, {:dbus_error, {"org.freedesktop.DBus.Error.AccessDenied", "denied"}}} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, err_caller)

      assert {:error, :timeout} =
               RebusAdapter.resolve_rule_sender(self(), rule, 5_000, fn _, _ ->
                 {:error, :timeout}
               end)
    end

    test "skips GetNameOwner for org.freedesktop.DBus and unique bus names" do
      fail_caller = fn _msg, _timeout -> flunk("GetNameOwner should not be called") end

      dbus_rule = %{sender: "org.freedesktop.DBus", member: "NameOwnerChanged"}
      unique_rule = %{sender: ":1.99", path: "/Client0/Obj1"}

      assert {:ok, ^dbus_rule} =
               RebusAdapter.resolve_rule_sender(self(), dbus_rule, 5_000, fail_caller)

      assert {:ok, ^unique_rule} =
               RebusAdapter.resolve_rule_sender(self(), unique_rule, 5_000, fail_caller)
    end
  end

  describe "connect/1" do
    test "returns an error cleanly when target Unix socket does not exist and normalizes :infinity match_timeout" do
      missing = %{
        family: :local,
        path: "/tmp/zeroconf_avahi_missing_#{System.unique_integer()}.sock"
      }

      assert {:error, _reason} =
               RebusAdapter.connect(address: missing, timeout: 100, match_timeout: :infinity)
    end
  end

  describe "async call message classification and cancellation" do
    test "classifies {:rebus_call_reply, token, result} and cancels worker pids cleanly" do
      conn = %{pid: self(), mon_ref: make_ref(), match_timeout: 5_000}

      assert {:call_reply, 42, {:ok, ["host.local"]}} =
               RebusAdapter.handle_msg(conn, {:rebus_call_reply, 42, {:ok, ["host.local"]}})

      worker = spawn(fn -> Process.sleep(:infinity) end)
      mon = Process.monitor(worker)
      assert :ok = RebusAdapter.cancel_call(conn, worker)
      assert_receive {:DOWN, ^mon, :process, ^worker, :killed}
      assert :ok = RebusAdapter.cancel_call(conn, :not_a_pid)
    end
  end
end
