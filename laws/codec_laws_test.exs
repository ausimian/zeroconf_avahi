defmodule Zeroconf.Avahi.CodecLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  import Bitwise, only: [band: 2]

  alias Zeroconf.Avahi.Codec.{Flags, Messages}

  defp ok_or_malformed_reply?({:ok, _}), do: true
  defp ok_or_malformed_reply?({:error, :malformed_reply}), do: true
  defp ok_or_malformed_reply?(_), do: false

  laws "Codec.Flags" do
    postlude "postlude/flags"

    law alias_publish_flags_always_sets_no_reverse(opts),
      ensures:
        (
          flags = Flags.alias_publish_flags(opts)

          is_integer(flags) and
            band(flags, Flags.publish_no_reverse()) === Flags.publish_no_reverse() and
            band(flags, Flags.publish_unique()) === 0 and
            band(flags, Flags.publish_allow_multiple()) === 0 and
            band(flags, Flags.publish_no_cookie()) === 0 and
            band(flags, 384) !== 384
        ),
      proof: ~LEAN"""
      exact FlagsProofs.alias_publish_flags_always_sets_no_reverse opts
      """

    law record_publish_flags_shared_semantics(opts),
      ensures:
        (
          shared = Flags.record_publish_flags([{:shared, true} | opts])
          unique = Flags.record_publish_flags([{:shared, false}, {:allow_multiple, false} | opts])
          any = Flags.record_publish_flags(opts)

          band(shared, Flags.publish_allow_multiple()) === Flags.publish_allow_multiple() and
            band(shared, Flags.publish_unique()) === 0 and
            band(unique, Flags.publish_unique()) === Flags.publish_unique() and
            band(unique, Flags.publish_allow_multiple()) === 0 and
            band(any, Flags.publish_no_reverse()) === 0 and
            band(any, Flags.publish_no_cookie()) === 0 and
            band(any, 384) !== 384
        ),
      proof: ~LEAN"""
      exact FlagsProofs.record_publish_flags_shared_semantics opts
      """

    law publish_flags_shared_sets_allow_multiple(opts),
      ensures:
        (
          flags = Flags.publish_flags([{:shared, true} | opts])

          is_integer(flags) and
            band(flags, Flags.publish_allow_multiple()) === Flags.publish_allow_multiple() and
            band(flags, 384) !== 384
        ),
      proof: ~LEAN"""
      exact FlagsProofs.publish_flags_shared_sets_allow_multiple opts
      """

    law lookup_flags_valid_and_respects_options(opts),
      ensures:
        (
          flags = Flags.lookup_flags(opts)
          no_txt = Flags.lookup_flags([{:no_txt, true} | opts])
          no_addr = Flags.lookup_flags([{:no_address, true} | opts])

          is_integer(flags) and flags >= 0 and flags <= 15 and
            band(flags, 3) !== 3 and
            band(no_txt, Flags.lookup_no_txt()) === Flags.lookup_no_txt() and
            band(no_addr, Flags.lookup_no_address()) === Flags.lookup_no_address()
        ),
      proof: ~LEAN"""
      exact FlagsProofs.lookup_flags_valid_and_respects_options opts
      """

    law interface_index_roundtrip(index),
      requires: is_integer(index) and index >= 0,
      ensures: Flags.index_from_interface(Flags.interface_from_index(index)) === index,
      proof: ~LEAN"""
      exact FlagsProofs.interface_index_roundtrip index requires
      """

    law family_proto_roundtrip(family),
      requires: family in [:inet, :inet6, :any],
      ensures:
        Flags.family_from_proto(Flags.proto_from_family(family)) === {:ok, family} and
          Flags.family_to_proto(family) === Flags.proto_from_family(family),
      proof: ~LEAN"""
      exact FlagsProofs.family_proto_roundtrip family requires
      """

    law entry_group_state_roundtrip(state),
      requires: state in [:uncommitted, :registering, :established, :collision, :failure],
      ensures:
        Flags.decode_entry_group_state(Flags.encode_entry_group_state(state)) === {:ok, state},
      proof: ~LEAN"""
      exact FlagsProofs.entry_group_state_roundtrip state requires
      """
  end

  laws "Codec.Messages" do
    postlude "postlude/messages"

    law decode_signal_total(interface, member, body),
      ensures:
        (case Messages.decode_signal(interface, member, body) do
           {:ok, _event} -> true
           {:error, :unknown_signal} -> true
           {:error, :malformed_signal} -> true
           _ -> false
         end),
      proof: ~LEAN"""
      exact MessagesProofs.decode_signal_total interface member body
      """

    law decode_replies_total(body),
      ensures:
        ok_or_malformed_reply?(Messages.decode_object_path_reply(body)) and
          ok_or_malformed_reply?(Messages.decode_alternative_service_name_reply(body)) and
          ok_or_malformed_reply?(Messages.decode_entry_group_state_reply(body)) and
          ok_or_malformed_reply?(Messages.decode_resolve_address_reply(body)),
      proof: ~LEAN"""
      exact MessagesProofs.decode_replies_total body
      """

    law add_address_always_sets_no_reverse(path, interface, protocol, flags, name, address),
      requires: is_integer(flags) and flags >= 0,
      ensures:
        (
          call =
            Messages.add_address(path, %{
              interface: interface,
              protocol: protocol,
              flags: flags,
              name: name,
              address: address
            })

          case call do
            %{
              member: "AddAddress",
              signature: "iiuss",
              args: [^interface, ^protocol, out_flags, ^name, ^address]
            } ->
              band(out_flags, Flags.publish_no_reverse()) === Flags.publish_no_reverse()

            _ ->
              false
          end
        ),
      proof: ~LEAN"""
      exact MessagesProofs.add_address_always_sets_no_reverse path interface protocol flags name address requires
      """
  end
end
