defmodule Zeroconf.Avahi.EntryGroupLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}
  alias Zeroconf.Avahi.Machine.EntryGroup

  @doc false
  def no_unreset_add_calls?([]), do: true

  def no_unreset_add_calls?([{:dbus_call, %{member: member, args: args}} | rest]) do
    safe? =
      cond do
        member === "AddService" or member === "AddServiceSubtype" or member === "AddAddress" ->
          false

        member === "AddRecord" ->
          case args do
            [_, _, flags | _] when is_integer(flags) ->
              band(flags, Flags.publish_update()) === Flags.publish_update()

            _ ->
              false
          end

        true ->
          true
      end

    safe? and no_unreset_add_calls?(rest)
  end

  def no_unreset_add_calls?([_other | rest]), do: no_unreset_add_calls?(rest)

  @doc false
  def drive_persistent_collisions(state, alt_name) do
    case EntryGroup.step(state, {:state_changed, :collision, "collision"}) do
      {%EntryGroup{phase: :freed} = freed, actions} ->
        {freed, actions}

      {%EntryGroup{phase: :resetting} = resetting, _actions1} ->
        {renaming, _actions2} = EntryGroup.step(resetting, :reset_ok)
        {registering, _actions3} = EntryGroup.step(renaming, {:alternative_name, alt_name})
        drive_persistent_collisions(registering, alt_name)
    end
  end

  laws "Machine.EntryGroup" do
    postlude "postlude/entry_group"

    termination_suffix &Zeroconf.Avahi.EntryGroupLawsTest.drive_persistent_collisions/2,
                       ~LEAN"partial_fixpoint"

    law committed_group_never_adds_without_reset(
          path,
          phase,
          reg,
          auto_rename,
          retries,
          max_retries,
          event
        ),
        requires:
          phase in [:registering, :established] and
            is_integer(retries) and is_integer(max_retries),
        ensures:
          (
            state = %EntryGroup{
              path: path,
              phase: phase,
              registration: reg,
              auto_rename: auto_rename,
              retries: retries,
              max_retries: max_retries
            }

            {_next, actions} = EntryGroup.step(state, event)
            Zeroconf.Avahi.EntryGroupLawsTest.no_unreset_add_calls?(actions)
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.committed_group_never_adds_without_reset path phase reg auto_rename retries max_retries event requires
        """

    law collision_without_auto_rename_frees_immediately(
          path,
          phase,
          reg,
          retries,
          max_retries,
          err
        ),
        requires: phase in [:registering, :established],
        ensures:
          (
            state = %EntryGroup{
              path: path,
              phase: phase,
              registration: reg,
              auto_rename: false,
              retries: retries,
              max_retries: max_retries
            }

            EntryGroup.step(state, {:state_changed, :collision, err}) ===
              {%{state | phase: :freed},
               [
                 {:dbus_call, Messages.entry_group_free(path)},
                 {:notify, {:error, :collision}}
               ]}
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.collision_without_auto_rename_frees_immediately path phase reg retries max_retries err requires
        """

    law collision_with_auto_rename_resets_renames_readds_commits(
          path,
          name,
          alt_name,
          type,
          port,
          retries,
          max_retries,
          err
        ),
        requires:
          is_binary(path) and
            is_binary(name) and byte_size(name) > 0 and
            is_binary(alt_name) and byte_size(alt_name) > 0 and
            is_binary(type) and byte_size(type) > 0 and
            is_integer(port) and port >= 0 and port <= 65_535 and
            is_integer(retries) and retries >= 0 and
            is_integer(max_retries) and retries < max_retries,
        ensures:
          (
            spec = %{
              interface: -1,
              protocol: -1,
              flags: 0,
              name: name,
              type: type,
              domain: "",
              host: "",
              port: port,
              txt: [],
              subtypes: []
            }

            state = %EntryGroup{
              path: path,
              phase: :registering,
              registration: {:service, spec},
              auto_rename: true,
              retries: retries,
              max_retries: max_retries
            }

            {s1, a1} = EntryGroup.step(state, {:state_changed, :collision, err})
            {s2, a2} = EntryGroup.step(s1, :reset_ok)
            {s3, a3} = EntryGroup.step(s2, {:alternative_name, alt_name})

            updated = %{spec | name: alt_name}

            s1.phase === :resetting and
              s1.retries === retries + 1 and
              a1 === [{:dbus_call, Messages.entry_group_reset(path)}] and
              s2.phase === :renaming and
              a2 === [{:dbus_call, Messages.get_alternative_service_name(name)}] and
              s3.phase === :registering and
              s3.registration === {:service, updated} and
              a3 === [
                {:dbus_call, Messages.add_service(path, updated)},
                {:dbus_call, Messages.entry_group_commit(path)}
              ]
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.collision_with_auto_rename_resets_renames_readds_commits path name alt_name type port retries max_retries err requires
        """

    law dbus_collision_error_handled_like_collision(
          path,
          name,
          alt_name,
          type,
          port,
          retries,
          max_retries,
          detail
        ),
        requires:
          is_binary(path) and
            is_binary(name) and byte_size(name) > 0 and
            is_binary(alt_name) and byte_size(alt_name) > 0 and
            is_binary(type) and byte_size(type) > 0 and
            is_integer(port) and port >= 0 and port <= 65_535 and
            is_integer(retries) and retries >= 0 and
            is_integer(max_retries) and retries < max_retries,
        ensures:
          (
            spec = %{
              interface: -1,
              protocol: -1,
              flags: 0,
              name: name,
              type: type,
              domain: "",
              host: "",
              port: port,
              txt: [],
              subtypes: []
            }

            no_rename = %EntryGroup{
              path: path,
              phase: :registering,
              registration: {:service, spec},
              auto_rename: false,
              retries: retries,
              max_retries: max_retries
            }

            expected_freed =
              {%{no_rename | phase: :freed},
               [
                 {:dbus_call, Messages.entry_group_free(path)},
                 {:notify, {:error, :collision}}
               ]}

            with_rename = %{no_rename | auto_rename: true}
            tuple_err = {:dbus_error, {Messages.collision_error(), detail}}

            {s1, a1} = EntryGroup.step(with_rename, {:dbus_error, Messages.collision_error()})
            {s2, a2} = EntryGroup.step(s1, :reset_ok)
            {s3, a3} = EntryGroup.step(s2, {:alternative_name, alt_name})
            {ts1, ta1} = EntryGroup.step(with_rename, tuple_err)
            updated = %{spec | name: alt_name}

            EntryGroup.step(no_rename, {:dbus_error, :collision}) === expected_freed and
              EntryGroup.step(no_rename, {:dbus_error, Messages.collision_error()}) ===
                expected_freed and
              EntryGroup.step(no_rename, tuple_err) === expected_freed and
              s1.phase === :resetting and
              s1.retries === retries + 1 and
              a1 === [{:dbus_call, Messages.entry_group_reset(path)}] and
              ts1 === s1 and
              ta1 === a1 and
              s2.phase === :renaming and
              a2 === [{:dbus_call, Messages.get_alternative_service_name(name)}] and
              s3.phase === :registering and
              s3.registration === {:service, updated} and
              a3 === [
                {:dbus_call, Messages.add_service(path, updated)},
                {:dbus_call, Messages.entry_group_commit(path)}
              ]
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.dbus_collision_error_handled_like_collision path name alt_name type port retries max_retries detail requires
        """

    law persistent_collisions_terminate_under_retry_cap(
          path,
          name,
          alt_name,
          type,
          port,
          retries,
          max_retries
        ),
        requires:
          is_binary(path) and
            is_binary(name) and byte_size(name) > 0 and
            is_binary(alt_name) and byte_size(alt_name) > 0 and
            is_binary(type) and byte_size(type) > 0 and
            is_integer(port) and port >= 0 and port <= 65_535 and
            is_integer(retries) and retries >= 0 and
            is_integer(max_retries) and retries <= max_retries,
        ensures:
          (
            spec = %{
              interface: -1,
              protocol: -1,
              flags: 0,
              name: name,
              type: type,
              domain: "",
              host: "",
              port: port,
              txt: [],
              subtypes: []
            }

            state = %EntryGroup{
              path: path,
              phase: :registering,
              registration: {:service, spec},
              auto_rename: true,
              retries: retries,
              max_retries: max_retries
            }

            {final_state, final_actions} =
              Zeroconf.Avahi.EntryGroupLawsTest.drive_persistent_collisions(state, alt_name)

            final_state.phase === :freed and
              final_state.retries === max_retries and
              final_actions === [
                {:dbus_call, Messages.entry_group_free(path)},
                {:notify, {:error, :collision}}
              ]
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.persistent_collisions_terminate_under_retry_cap path name alt_name type port retries max_retries requires
        """

    law cancel_frees_and_blocks_all_further_mutations(
          path,
          phase,
          reg,
          auto_rename,
          retries,
          max_retries,
          next_event
        ),
        requires: phase in [:uncommitted, :registering, :established, :resetting, :renaming],
        ensures:
          (
            state = %EntryGroup{
              path: path,
              phase: phase,
              registration: reg,
              auto_rename: auto_rename,
              retries: retries,
              max_retries: max_retries
            }

            {freed, cancel_actions} = EntryGroup.step(state, :cancel)
            {after_state, after_actions} = EntryGroup.step(freed, next_event)

            no_dbus_calls? =
              case after_actions do
                [] -> true
                [{:reply, {:error, :freed}}] -> true
                _ -> false
              end

            freed.phase === :freed and
              cancel_actions === [{:dbus_call, Messages.entry_group_free(path)}] and
              after_state === freed and
              no_dbus_calls?
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.cancel_frees_and_blocks_all_further_mutations path phase reg auto_rename retries max_retries next_event requires
        """

    law update_record_sets_publish_update_when_established(
          path,
          name,
          clazz,
          type,
          old_ttl,
          old_rdata,
          flags,
          new_rdata,
          new_ttl
        ),
        requires:
          is_binary(path) and is_binary(name) and
            is_integer(clazz) and clazz >= 0 and clazz <= 65_535 and
            is_integer(type) and type >= 0 and type <= 65_535 and
            is_integer(flags) and flags >= 0 and
            is_binary(new_rdata) and
            is_integer(new_ttl) and new_ttl >= 1 and new_ttl <= 4_294_967_295,
        ensures:
          (
            spec = %{
              interface: -1,
              protocol: -1,
              flags: flags,
              name: name,
              class: clazz,
              type: type,
              ttl: old_ttl,
              rdata: old_rdata
            }

            state = %EntryGroup{
              path: path,
              phase: :established,
              registration: {:record, spec},
              auto_rename: false,
              retries: 0,
              max_retries: 5
            }

            case EntryGroup.step(state, {:update_record, new_rdata, new_ttl}) do
              {%EntryGroup{phase: :established},
               [
                 {:dbus_call,
                  %{member: "AddRecord", signature: "iiusqquay", args: [_, _, out_flags | _]}}
               ]} ->
                band(out_flags, Flags.publish_update()) === Flags.publish_update()

              _ ->
                false
            end
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.update_record_sets_publish_update_when_established path name clazz type old_ttl old_rdata flags new_rdata new_ttl requires
        """

    law non_established_updates_never_emit_dbus_calls(
          path,
          phase,
          reg,
          auto_rename,
          retries,
          max_retries,
          txt,
          rdata,
          ttl
        ),
        requires: phase in [:uncommitted, :registering, :resetting, :renaming, :freed],
        ensures:
          (
            state = %EntryGroup{
              path: path,
              phase: phase,
              registration: reg,
              auto_rename: auto_rename,
              retries: retries,
              max_retries: max_retries
            }

            expected_reason = if phase === :freed, do: :freed, else: :not_established
            expected = {state, [{:reply, {:error, expected_reason}}]}

            EntryGroup.step(state, {:update_txt, txt}) === expected and
              EntryGroup.step(state, {:update_record, rdata, ttl}) === expected
          ),
        proof: ~LEAN"""
        exact EntryGroupProofs.non_established_updates_never_emit_dbus_calls path phase reg auto_rename retries max_retries txt rdata ttl requires
        """
  end
end
