module

public import Lynx
public import Erlang.lists
public import Elixir.Map
public import Elixir.Zeroconf.Avahi.Codec.Flags
public import Elixir.Zeroconf.Avahi.Codec.Messages
public import Elixir.Zeroconf.Avahi.Machine.EntryGroup
public import Elixir.Zeroconf.Avahi.EntryGroupLawsTest

@[expose] public section

namespace EntryGroupProofs

set_option linter.unusedSimpArgs false

private theorem nat_or_and_self (x y : Nat) : (x ||| y) &&& y = y := by
  apply Nat.eq_of_testBit_eq
  intro i
  simp [Nat.testBit_and, Nat.testBit_or]
  cases y.testBit i <;> simp

private theorem byteArray_size_pos_of_ne_empty {b : ByteArray} (h : b ≠ ByteArray.empty) :
    0 < b.size := by
  rcases b with ⟨⟨xs⟩⟩
  cases xs with
  | nil => exact absurd rfl h
  | cons _ _ => simp [ByteArray.size]

private theorem reverse_list_total (xs : List Lynx.Term) :
    ∃ out, Erlang.lists.«reverse/1» (Lynx.Term.list xs) = .ok out := by
  cases xs with
  | nil => exact ⟨.nil, rfl⟩
  | cons a rest =>
    cases rest with
    | nil => exact ⟨.cons a .nil, rfl⟩
    | cons b rest2 =>
      cases rest2 with
      | nil => exact ⟨Lynx.Term.list [b, a], rfl⟩
      | cons c rest3 =>
        exact ⟨_, Erlang.lists.«reverse/2_list» (c :: rest3) (Lynx.Term.list [b, a])⟩

private theorem binary_to_bytes_total (rb : ByteArray) (rv : Lynx.Term.Bitstring.Valid rb 0) :
    ∃ bs, Elixir.Zeroconf.Avahi.Codec.Messages.«binary_to_bytes/1» (.bitstring rb 0 rv) = .ok bs := by
  have hloop : ∀ (rem : ByteArray) (v : Lynx.Term.Bitstring.Valid rem 0) (acc : List Lynx.Term),
      ∃ bs, Elixir.Zeroconf.Avahi.Codec.Messages.«do_binary_to_bytes/2»
        (.bitstring rem 0 v) (Lynx.Term.list acc) = .ok bs := by
    intro rem
    induction hsz : rem.size generalizing rem with
    | zero =>
      intro v acc
      have hempty : rem = ByteArray.empty := by
        rcases rem with ⟨arr⟩
        rcases arr with ⟨xs⟩
        cases xs with
        | nil => rfl
        | cons _ _ => simp [ByteArray.size] at hsz
      subst hempty
      rw [Elixir.Zeroconf.Avahi.Codec.Messages.«do_binary_to_bytes/2»]
      have hme : Lynx.Term.Bitstring.matchEnd (.bitstring ByteArray.empty 0 v) = true := rfl
      simp only [hme]
      exact reverse_list_total acc
    | succ n ih =>
      intro v acc
      rcases rem with ⟨⟨xs⟩⟩
      cases xs with
      | nil => simp [ByteArray.size] at hsz
      | cons b rest =>
        have hrest : (ByteArray.mk rest.toArray).size = n := by
          simp [ByteArray.size] at hsz ⊢; omega
        obtain ⟨bs, hbs⟩ := ih ⟨rest.toArray⟩ hrest (Lynx.Term.Bitstring.valid_aligned _) (.integer b.toNat :: acc)
        refine ⟨bs, ?_⟩
        rw [Elixir.Zeroconf.Avahi.Codec.Messages.«do_binary_to_bytes/2»]
        have hmi := Lynx.Term.Bitstring.matchInteger_byte b rest v
        have hme : Lynx.Term.Bitstring.matchEnd (.bitstring ⟨⟨b :: rest⟩⟩ 0 v) = false := by
          simp [Lynx.Term.Bitstring.matchEnd, Lynx.Term.Bitstring.bitSize, ByteArray.size]
        have hmt :
            Lynx.Term.Bitstring.matchTail
              (.bitstring ⟨rest.toArray⟩ 0 (Lynx.Term.Bitstring.valid_aligned _))
              (.atom "all") 8 = true := by
          by_cases h0 : ({ data := rest.toArray } : ByteArray) = ByteArray.empty <;>
            simp [Lynx.Term.Bitstring.matchTail, Lynx.Term.Bitstring.bitSize, h0]
        simp only [hme, hmi, Lynx.Term.Bitstring.extract, hmt]
        exact hbs
  exact hloop rb rv []

private theorem collision_error_atom :
    Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error?/1» (.atom "collision") =
      .ok (.atom "true") := rfl

private theorem collision_error_self :
    Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error?/1»
      Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_rfoenm3l = .ok (.atom "true") := rfl

private theorem collision_error_tuple (detail : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error?/1»
      (.tuple #[Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_rfoenm3l, detail]) =
      .ok (.atom "true") := rfl

private theorem collision_error_is_bool (r : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error?/1» r = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error?/1» r = .ok (.atom "false") := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error?/1»
  cases r with
  | atom s =>
    by_cases h : s = "collision"
    · left; subst h; rfl
    · right; simp [h]
  | bitstring b t v =>
    rcases t with ⟨tn, hlt⟩
    cases tn with
    | succ _ => right; rfl
    | zero =>
      change Erlang.erlang.«=:=/2» (.bitstring b 0 v)
          Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_rfoenm3l = .ok (.atom "true") ∨
        Erlang.erlang.«=:=/2» (.bitstring b 0 v)
          Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_rfoenm3l = .ok (.atom "false")
      unfold Erlang.erlang.«=:=/2»
      cases Lynx.Term.equalExact _ _ _
      · right; rfl
      · left; rfl
  | tuple elems =>
    rcases elems with ⟨xs⟩
    cases xs with
    | cons h rest =>
      cases rest with
      | cons d rest2 =>
        cases rest2 with
        | nil =>
          cases h with
          | bitstring b t v =>
            rcases t with ⟨tn, hlt⟩
            cases tn with
            | succ _ => right; rfl
            | zero =>
              change Erlang.erlang.«=:=/2» (.bitstring b 0 v)
                  Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_rfoenm3l = .ok (.atom "true") ∨
                Erlang.erlang.«=:=/2» (.bitstring b 0 v)
                  Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_rfoenm3l = .ok (.atom "false")
              unfold Erlang.erlang.«=:=/2»
              cases Lynx.Term.equalExact _ _ _
              · right; rfl
              · left; rfl
          | _ => right; simp
        | _ => right; simp
      | _ => right; simp
    | _ => right; simp
  | _ => right; rfl

private theorem valid_ttl_is_bool (x : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_ttl?/1» x = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_ttl?/1» x = .ok (.atom "false") := by
  cases x with
  | integer n =>
    unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_ttl?/1»
    by_cases h1 : (1 : Int) ≤ n <;> by_cases h2 : n ≤ 4294967295 <;>
      simp [h1, h2, Lynx.Except.andAlso]
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_ttl?/1», Lynx.Except.andAlso]

private theorem append_aligned_binaries
    (b1 : ByteArray) (v1 : Lynx.Term.Bitstring.Valid b1 0)
    (b2 : ByteArray) (v2 : Lynx.Term.Bitstring.Valid b2 0) :
    ∃ out outV,
      (Except.bind (Lynx.Term.Bitstring.binarySegment (.bitstring b1 0 v1) (.atom "all") 8)
        (fun s1 =>
          Except.bind
            (Except.bind
              (Lynx.Term.Bitstring.integerSegment (.integer 61) (.integer 8) 1 Bool.false)
              (fun seq =>
                Except.bind
                  (Lynx.Term.Bitstring.binarySegment (.bitstring b2 0 v2) (.atom "all") 8)
                  (fun s2 => Lynx.Term.Bitstring.append seq s2)))
            (fun tail => Lynx.Term.Bitstring.append s1 tail))) =
        .ok (.bitstring out 0 outV) := by
  have hd1 : Lynx.Term.Bitstring.bitSize b1 0 % 8 = 0 := by
    simp only [Lynx.Term.Bitstring.bitSize]; by_cases h : b1 = ByteArray.empty <;> simp [h]
  have hd2 : Lynx.Term.Bitstring.bitSize b2 0 % 8 = 0 := by
    simp only [Lynx.Term.Bitstring.bitSize]; by_cases h : b2 = ByteArray.empty <;> simp [h]
  let h1 := Lynx.Term.Bitstring.toBits b1 0
  let heq := Lynx.Term.Bitstring.integerBits 61 8 Bool.false
  let h2 := Lynx.Term.Bitstring.toBits b2 0
  have hl1 : h1.length = b1.size * 8 := Lynx.Term.Bitstring.toBits_length_aligned b1
  have hleq : heq.length = 8 := by simp [heq]
  have hl2 : h2.length = b2.size * 8 := Lynx.Term.Bitstring.toBits_length_aligned b2
  have hof1 : Lynx.Term.Bitstring.ofBits h1 = .bitstring b1 0 v1 :=
    Lynx.Term.Bitstring.ofBits_toBits_aligned b1
  have hof2 : Lynx.Term.Bitstring.ofBits h2 = .bitstring b2 0 v2 :=
    Lynx.Term.Bitstring.ofBits_toBits_aligned b2
  have happ2 : Lynx.Term.Bitstring.append (Lynx.Term.Bitstring.ofBits heq) (.bitstring b2 0 v2) =
      .ok (Lynx.Term.Bitstring.ofBits (heq ++ h2)) := by
    rw [← hof2]; exact Lynx.Term.Bitstring.append_bits heq h2
  have happ1 : Lynx.Term.Bitstring.append (.bitstring b1 0 v1)
      (Lynx.Term.Bitstring.ofBits (heq ++ h2)) =
      .ok (Lynx.Term.Bitstring.ofBits (h1 ++ (heq ++ h2))) := by
    rw [← hof1]; exact Lynx.Term.Bitstring.append_bits h1 (heq ++ h2)
  have hmod : (h1 ++ (heq ++ h2)).length % 8 = 0 := by
    simp [List.length_append, hl1, hleq, hl2]
  have hof_out : Lynx.Term.Bitstring.ofBits (h1 ++ (heq ++ h2)) =
      .bitstring (Lynx.Term.Bitstring.pack (h1 ++ (heq ++ h2))) 0
        (Lynx.Term.Bitstring.valid_aligned _) := by
    unfold Lynx.Term.Bitstring.ofBits
    have hfin : (⟨(h1 ++ (heq ++ h2)).length % 8, Nat.mod_lt _ (by decide)⟩ : Fin 8) = 0 :=
      Fin.ext hmod
    congr 1
  refine ⟨Lynx.Term.Bitstring.pack (h1 ++ (heq ++ h2)), Lynx.Term.Bitstring.valid_aligned _, ?_⟩
  simp [Lynx.Term.Bitstring.binarySegment, Lynx.Term.Bitstring.integerSegment,
    hd1, hd2, Except.bind]
  rw [show Lynx.Term.Bitstring.integerBits 61 8 false = heq from rfl, happ2]
  exact happ1.trans (congrArg Except.ok hof_out)

private theorem valid_txt_list_and_encode (xs : Lynx.Term) :
    (Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_txt_list?/1» xs = .ok (.atom "true") ∧
      ∃ enc, Elixir.Zeroconf.Avahi.Codec.Messages.«encode_txt/1» xs = .ok enc) ∨
      Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_txt_list?/1» xs = .ok (.atom "false") := by
  induction xs with
  | nil =>
    left; exact ⟨rfl, .nil, rfl⟩
  | cons head tail _ ih =>
    unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_txt_list?/1»
    cases head with
    | bitstring hb ht hv =>
      rcases ht with ⟨htn, _⟩
      cases htn with
      | succ _ => right; simp [Erlang.erlang.«is_binary/1»]
      | zero =>
        rcases ih with ⟨hvalid, enc, henc⟩ | hfalse
        · left
          obtain ⟨bs, hbs⟩ := binary_to_bytes_total hb hv
          refine ⟨by simpa [Erlang.erlang.«is_binary/1»] using hvalid, .cons bs enc, ?_⟩
          unfold Elixir.Zeroconf.Avahi.Codec.Messages.«encode_txt/1»
          simp [Erlang.erlang.«is_binary/1», hbs, henc]
        · right; simpa [Erlang.erlang.«is_binary/1»] using hfalse
    | tuple elems =>
      rcases elems with ⟨ys⟩
      cases ys with
      | cons k rest =>
        cases rest with
        | cons val rest2 =>
          cases rest2 with
          | nil =>
            cases k with
            | bitstring kb kt kv =>
              rcases kt with ⟨ktn, _⟩
              cases ktn with
              | succ _ => right; simp [Erlang.erlang.«is_binary/1»]
              | zero =>
                cases val with
                | bitstring vb vt vv =>
                  rcases vt with ⟨vtn, _⟩
                  cases vtn with
                  | succ _ => right; simp [Erlang.erlang.«is_binary/1»]
                  | zero =>
                    rcases ih with ⟨hvalid, enc, henc⟩ | hfalse
                    · left
                      obtain ⟨out, outV, hout⟩ := append_aligned_binaries kb kv vb vv
                      obtain ⟨bs, hbs⟩ := binary_to_bytes_total out outV
                      refine ⟨by simpa [Erlang.erlang.«is_binary/1»] using hvalid, .cons bs enc, ?_⟩
                      unfold Elixir.Zeroconf.Avahi.Codec.Messages.«encode_txt/1»
                      simp only [Erlang.erlang.«is_binary/1», Lynx.Except.guard, Lynx.Except.andAlso]
                      change (do
                        let _5 ←
                          Except.bind (Lynx.Term.Bitstring.binarySegment (.bitstring kb 0 kv) (.atom "all") 8)
                            (fun s1 =>
                              Except.bind
                                (Except.bind
                                  (Lynx.Term.Bitstring.integerSegment (.integer 61) (.integer 8) 1 Bool.false)
                                  (fun seq =>
                                    Except.bind
                                      (Lynx.Term.Bitstring.binarySegment (.bitstring vb 0 vv) (.atom "all") 8)
                                      (fun s2 => Lynx.Term.Bitstring.append seq s2)))
                                (fun tail => Lynx.Term.Bitstring.append s1 tail))
                        let _6 ← Elixir.Zeroconf.Avahi.Codec.Messages.«binary_to_bytes/1» _5
                        let _4 ← Elixir.Zeroconf.Avahi.Codec.Messages.«encode_txt/1» tail
                        pure (Lynx.Term.cons _6 _4)) = _
                      rw [hout]
                      simp [hbs, henc]
                    · right; simpa [Erlang.erlang.«is_binary/1»] using hfalse
                | _ => right; simp [Erlang.erlang.«is_binary/1»]
            | _ => right; simp [Erlang.erlang.«is_binary/1»]
          | _ => right; simp [Erlang.erlang.«is_binary/1»]
        | _ => right; simp [Erlang.erlang.«is_binary/1»]
      | _ => right; simp [Erlang.erlang.«is_binary/1»]
    | _ => right; simp [Erlang.erlang.«is_binary/1»]
  | _ => right; rfl

macro "eg_step" : tactic =>
  `(tactic|
    (rw [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step/2»];
     simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«cancel/1»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«disconnect/1»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_freed/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_uncommitted/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_registering/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_established/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_resetting/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_renaming/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_dbus_error/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«update_txt_established/3»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«update_record_established/4»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«handle_collision/1»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«service_add_and_commit_calls/2»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«build_subtype_calls/4»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«valid_ttl?/1»,
       Elixir.Zeroconf.Avahi.Machine.EntryGroup.«u32?/1»,
       Elixir.Zeroconf.Avahi.Codec.Flags.«subtype_publish_flags/1»,
       Elixir.Zeroconf.Avahi.Codec.Flags.«update_txt_publish_flags/1»,
       Elixir.Zeroconf.Avahi.Codec.Flags.«publish_update/0»,
       Elixir.Zeroconf.Avahi.Codec.Flags.«if_unspec/0»,
       Elixir.Zeroconf.Avahi.Codec.Flags.«proto_unspec/0»,
       Elixir.Zeroconf.Avahi.Codec.Flags.«publish_unique/0»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error/0»,
       collision_error_atom, collision_error_self, collision_error_tuple,
       Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_free/1»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_reset/1»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_commit/1»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«get_alternative_service_name/1»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«add_service/2»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«update_service_txt/2»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«add_record/2»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«encode_txt/1»,
       Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
       Elixir.Map.«get/2», Elixir.Map.«get/3»,
       Erlang.maps.«put/3»,
       Erlang.maps.«update/3», Erlang.erlang.«map_get/2»,
       Erlang.erlang.«band/2», Erlang.erlang.«=:=/2», Erlang.erlang.«==/2»,
       Erlang.erlang.«++/2»,
       Lynx.Term.getMapKeys, Lynx.Term.mapPut, Lynx.Term.mapLookup,
       Lynx.Term.binary_compareExact_eq]))

private theorem no_unreset_add_nil :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» .nil = .ok Lynx.Term.true :=
  rfl

private theorem no_unreset_add_reply (reason : Lynx.Term) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
      (.cons (.tuple #[.atom "reply", reason]) .nil) = .ok Lynx.Term.true := rfl

private theorem no_unreset_add_notify (msg : Lynx.Term) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
      (.cons (.tuple #[.atom "notify", msg]) .nil) = .ok Lynx.Term.true := rfl

private theorem no_unreset_add_reset (path : Lynx.Term) :
    (do
      let c ← Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_reset/1» path
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
        (.cons (.tuple #[.atom "dbus_call", c]) .nil)) = .ok Lynx.Term.true := rfl

private theorem no_unreset_add_free (path : Lynx.Term) :
    (do
      let c ← Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_free/1» path
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
        (.cons (.tuple #[.atom "dbus_call", c]) .nil)) = .ok Lynx.Term.true := rfl

private theorem no_unreset_add_free_notify (path reason : Lynx.Term) :
    (do
      let c ← Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_free/1» path
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
        (.cons (.tuple #[.atom "dbus_call", c])
          (.cons (.tuple #[.atom "notify", .tuple #[.atom "error", reason]]) .nil))) =
      .ok Lynx.Term.true := rfl

private theorem no_unreset_add_update_txt (path iface args : Lynx.Term) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
      (.cons (.tuple #[.atom "dbus_call",
        .map [
          (.atom "destination",
            .bitstring
              ⟨#[111, 114, 103, 46, 102, 114, 101, 101, 100, 101, 115, 107, 116, 111, 112,
                46, 65, 118, 97, 104, 105]⟩
              0 (Lynx.Term.Bitstring.valid_aligned _)),
          (.atom "path", path),
          (.atom "interface", iface),
          (.atom "member",
            .bitstring
              ⟨#[85, 112, 100, 97, 116, 101, 83, 101, 114, 118, 105, 99, 101, 84, 120, 116]⟩
              0 (Lynx.Term.Bitstring.valid_aligned _)),
          (.atom "signature",
            .bitstring ⟨#[105, 105, 117, 115, 115, 115, 97, 97, 121]⟩
              0 (Lynx.Term.Bitstring.valid_aligned _)),
          (.atom "args", args)
        ]]) .nil) = .ok Lynx.Term.true := rfl

private theorem no_unreset_add_record_update (path iface a1 a2 rest : Lynx.Term) (f : Nat) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»
      (.cons (.tuple #[.atom "dbus_call",
        .map [
          (.atom "destination",
            .bitstring
              ⟨#[111, 114, 103, 46, 102, 114, 101, 101, 100, 101, 115, 107, 116, 111, 112,
                46, 65, 118, 97, 104, 105]⟩
              0 (Lynx.Term.Bitstring.valid_aligned _)),
          (.atom "path", path),
          (.atom "interface", iface),
          (.atom "member",
            .bitstring ⟨#[65, 100, 100, 82, 101, 99, 111, 114, 100]⟩
              0 (Lynx.Term.Bitstring.valid_aligned _)),
          (.atom "signature",
            .bitstring ⟨#[105, 105, 117, 115, 113, 113, 117, 97, 121]⟩
              0 (Lynx.Term.Bitstring.valid_aligned _)),
          (.atom "args", .cons a1 (.cons a2 (.cons (.integer ((f ||| 64 : Nat) : Int)) rest)))
        ]]) .nil) = .ok Lynx.Term.true := by
  have hmem :
      Lynx.Term.isMember
        (.bitstring ⟨#[65, 100, 100, 82, 101, 99, 111, 114, 100]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _))
        [.bitstring ⟨#[65, 100, 100, 83, 101, 114, 118, 105, 99, 101]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _),
         .bitstring ⟨#[65, 100, 100, 83, 101, 114, 118, 105, 99, 101, 83, 117, 98, 116, 121, 112, 101]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)] =
      .atom "false" := rfl
  have hne :
      Erlang.erlang.«=:=/2»
        (.bitstring ⟨#[65, 100, 100, 82, 101, 99, 111, 114, 100]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _))
        (.bitstring ⟨#[65, 100, 100, 65, 100, 100, 114, 101, 115, 115]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)) =
      .ok (.atom "false") := rfl
  have heq :
      Erlang.erlang.«=:=/2»
        (.bitstring ⟨#[65, 100, 100, 82, 101, 99, 111, 114, 100]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _))
        (.bitstring ⟨#[65, 100, 100, 82, 101, 99, 111, 114, 100]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)) =
      .ok (.atom "true") := rfl
  have hband :
      Erlang.erlang.«band/2» (.integer ((f ||| 64 : Nat) : Int)) (.integer 64) =
        .ok (.integer 64) := by
    change Except.ok (Lynx.Term.integer (((f ||| 64) &&& 64 : Nat) : Int)) = .ok (Lynx.Term.integer 64)
    rw [nat_or_and_self f 64]; rfl
  have h64 : Erlang.erlang.«=:=/2» (.integer 64) (.integer 64) = .ok (.atom "true") := rfl
  simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1»,
    no_unreset_add_nil, hmem, hne, heq, hband, h64,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_update/0»,
    Lynx.Except.orElse, Lynx.Except.andAlso, Lynx.Term.getMapKeys]

private theorem handle_collision_no_unreset_add
    (path phase reg auto_rename : Lynx.Term) (r m : Int) :
    let state : Lynx.Term :=
      .map [
        (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
        (.atom "path", path),
        (.atom "phase", phase),
        (.atom "registration", reg),
        (.atom "auto_rename", auto_rename),
        (.atom "retries", .integer r),
        (.atom "max_retries", .integer m)
      ]
    (do
      let res ← Elixir.Zeroconf.Avahi.Machine.EntryGroup.«handle_collision/1» state
      match res with
      | .tuple ⟨[_, actions]⟩ =>
        Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions
      | x => Except.error (.error (.tuple #[.atom "badmatch", x]))) = .ok Lynx.Term.true := by
  dsimp only
  unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«handle_collision/1»
  cases auto_rename with
  | atom s =>
    by_cases hs : s = "true"
    · subst hs
      cases reg with
      | tuple elems =>
        rcases elems with ⟨xs⟩
        cases xs with
        | cons tag rest =>
          cases tag with
          | atom t =>
            by_cases ht : t = "service"
            · subst ht
              cases rest with
              | cons _ rest2 =>
                cases rest2 with
                | nil =>
                  by_cases hlt : r < m
                  · simp [hlt, no_unreset_add_reset,
                      Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
                  · simp [hlt, Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
                      no_unreset_add_free_notify,
                      Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
                | _ =>
                  simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
                    no_unreset_add_free_notify,
                    Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
              | _ =>
                simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
                  no_unreset_add_free_notify,
                  Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
            · simp [ht, Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
                no_unreset_add_free_notify,
                Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
          | _ =>
            simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
              no_unreset_add_free_notify,
              Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
        | _ =>
          simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
            no_unreset_add_free_notify,
            Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
      | _ =>
        simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
          no_unreset_add_free_notify,
          Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
    · simp [hs, Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
        no_unreset_add_free_notify,
        Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
  | _ =>
    simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
      no_unreset_add_free_notify,
      Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]

private theorem update_txt_established_safe
    (path reg auto_rename new_txt : Lynx.Term) (r m : Int) :
    let state : Lynx.Term :=
      .map [
        (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
        (.atom "path", path),
        (.atom "phase", .atom "established"),
        (.atom "registration", reg),
        (.atom "auto_rename", auto_rename),
        (.atom "retries", .integer r),
        (.atom "max_retries", .integer m)
      ]
    (do
      let res ← Elixir.Zeroconf.Avahi.Machine.EntryGroup.«update_txt_established/3» state reg new_txt
      match res with
      | .tuple ⟨[_, actions]⟩ =>
        Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions
      | x => Except.error (.error (.tuple #[.atom "badmatch", x]))) = .ok Lynx.Term.true := by
  dsimp only
  unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«update_txt_established/3»
  cases reg with
  | tuple elems =>
    rcases elems with ⟨xs⟩
    cases xs with
    | cons tag rest =>
      cases tag with
      | atom t =>
        by_cases ht : t = "service"
        · subst ht
          cases rest with
          | cons spec rest2 =>
            cases rest2 with
            | nil =>
              cases hkeys : Lynx.Term.getMapKeys
                  [.atom "domain", .atom "flags", .atom "interface", .atom "name",
                    .atom "protocol", .atom "txt", .atom "type"] spec with
              | cons d k1 =>
                cases k1 with
                | cons f k2 =>
                  cases k2 with
                  | cons iface k3 =>
                    cases k3 with
                    | cons nm k4 =>
                      cases k4 with
                      | cons proto k5 =>
                        cases k5 with
                        | cons oldtxt k6 =>
                          cases k6 with
                          | cons tp k7 =>
                            cases k7 with
                            | nil =>
                              cases f with
                              | integer fn =>
                                by_cases hfn : (0 : Int) ≤ fn
                                · obtain ⟨f_nat, rfl⟩ := Int.eq_ofNat_of_zero_le hfn
                                  rcases valid_txt_list_and_encode new_txt with ⟨hvt, enc, henc⟩ | hvf
                                  · cases spec with
                                    | map kvs =>
                                      simp only [hkeys]
                                      simp [hfn, hvt, henc, no_unreset_add_update_txt,
                                        Erlang.maps.«put/3»,
                                        Elixir.Zeroconf.Avahi.Codec.Flags.«update_txt_publish_flags/1»,
                                        Elixir.Zeroconf.Avahi.Codec.Flags.«if_unspec/0»,
                                        Elixir.Zeroconf.Avahi.Codec.Flags.«proto_unspec/0»,
                                        Elixir.Zeroconf.Avahi.Codec.Messages.«update_service_txt/2»,
                                        Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
                                        Elixir.Map.«get/2», Elixir.Map.«get/3»,
                                        Erlang.maps.«update/3», Erlang.erlang.«map_get/2»,
                                        Erlang.erlang.«band/2»,
                                        Lynx.Term.getMapKeys, Lynx.Term.mapPut, Lynx.Term.mapLookup]
                                      split <;> rfl
                                    | _ => simp [Lynx.Term.getMapKeys] at hkeys
                                  · simp [hkeys, hfn, hvf, no_unreset_add_reply]
                                · simp [hkeys, hfn, no_unreset_add_reply]
                              | _ => simp [hkeys, no_unreset_add_reply]
                            | _ => simp [hkeys, no_unreset_add_reply]
                          | _ => simp [hkeys, no_unreset_add_reply]
                        | _ => simp [hkeys, no_unreset_add_reply]
                      | _ => simp [hkeys, no_unreset_add_reply]
                    | _ => simp [hkeys, no_unreset_add_reply]
                  | _ => simp [hkeys, no_unreset_add_reply]
                | _ => simp [hkeys, no_unreset_add_reply]
              | _ => simp [hkeys, no_unreset_add_reply]
            | _ => simp [no_unreset_add_reply]
          | _ => simp [no_unreset_add_reply]
        · simp [ht, no_unreset_add_reply]
      | _ => simp [no_unreset_add_reply]
    | _ => simp [no_unreset_add_reply]
  | _ => simp [no_unreset_add_reply]

private theorem update_record_established_safe
    (path reg auto_rename new_rdata new_ttl : Lynx.Term) (r m : Int) :
    let state : Lynx.Term :=
      .map [
        (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
        (.atom "path", path),
        (.atom "phase", .atom "established"),
        (.atom "registration", reg),
        (.atom "auto_rename", auto_rename),
        (.atom "retries", .integer r),
        (.atom "max_retries", .integer m)
      ]
    (do
      let res ← Elixir.Zeroconf.Avahi.Machine.EntryGroup.«update_record_established/4»
        state reg new_rdata new_ttl
      match res with
      | .tuple ⟨[_, actions]⟩ =>
        Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions
      | x => Except.error (.error (.tuple #[.atom "badmatch", x]))) = .ok Lynx.Term.true := by
  dsimp only
  unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«update_record_established/4»
  cases reg with
  | tuple elems =>
    rcases elems with ⟨xs⟩
    cases xs with
    | cons tag rest =>
      cases tag with
      | atom t =>
        by_cases ht : t = "record"
        · subst ht
          cases rest with
          | cons spec rest2 =>
            cases rest2 with
            | nil =>
              cases hkeys : Lynx.Term.getMapKeys
                  [.atom "class", .atom "flags", .atom "interface", .atom "name",
                    .atom "protocol", .atom "rdata", .atom "ttl", .atom "type"] spec with
              | cons cl k1 =>
                cases k1 with
                | cons f k2 =>
                  cases k2 with
                  | cons iface k3 =>
                    cases k3 with
                    | cons nm k4 =>
                      cases k4 with
                      | cons proto k5 =>
                        cases k5 with
                        | cons oldrd k6 =>
                          cases k6 with
                          | cons oldttl k7 =>
                            cases k7 with
                            | cons tp k8 =>
                              cases k8 with
                              | nil =>
                                cases f with
                                | integer fn =>
                                  by_cases hfn : (0 : Int) ≤ fn
                                  · obtain ⟨f_nat, rfl⟩ := Int.eq_ofNat_of_zero_le hfn
                                    cases new_rdata with
                                    | bitstring rb rt rv =>
                                      rcases rt with ⟨rtn, _⟩
                                      cases rtn with
                                      | succ _ => simp [hkeys, hfn, Erlang.erlang.«is_binary/1», no_unreset_add_reply]
                                      | zero =>
                                        rcases valid_ttl_is_bool new_ttl with httl | httl
                                        · cases spec with
                                          | map kvs =>
                                            obtain ⟨bs, hbs⟩ := binary_to_bytes_total rb rv
                                            simp only [hkeys]
                                            simp [hfn, httl, hbs, no_unreset_add_record_update,
                                              Erlang.erlang.«is_binary/1»,
                                              Erlang.maps.«put/3»,
                                              Elixir.Zeroconf.Avahi.Codec.Flags.«publish_update/0»,
                                              Elixir.Zeroconf.Avahi.Codec.Flags.«if_unspec/0»,
                                              Elixir.Zeroconf.Avahi.Codec.Flags.«proto_unspec/0»,
                                              Elixir.Zeroconf.Avahi.Codec.Flags.«publish_unique/0»,
                                              Elixir.Zeroconf.Avahi.Codec.Messages.«add_record/2»,
                                              Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
                                              Elixir.Map.«get/2», Elixir.Map.«get/3»,
                                              Erlang.maps.«update/3», Erlang.erlang.«map_get/2»,
                                              Erlang.erlang.«bor/2»,
                                              Lynx.Term.getMapKeys, Lynx.Term.mapPut, Lynx.Term.mapLookup]
                                          | _ => simp [Lynx.Term.getMapKeys] at hkeys
                                        · simp [hkeys, hfn, httl, Erlang.erlang.«is_binary/1», no_unreset_add_reply]
                                    | _ => simp [hkeys, hfn, Erlang.erlang.«is_binary/1», no_unreset_add_reply]
                                  · simp [hkeys, hfn, no_unreset_add_reply]
                                | _ => simp [hkeys, no_unreset_add_reply]
                              | _ => simp [hkeys, no_unreset_add_reply]
                            | _ => simp [hkeys, no_unreset_add_reply]
                          | _ => simp [hkeys, no_unreset_add_reply]
                        | _ => simp [hkeys, no_unreset_add_reply]
                      | _ => simp [hkeys, no_unreset_add_reply]
                    | _ => simp [hkeys, no_unreset_add_reply]
                  | _ => simp [hkeys, no_unreset_add_reply]
                | _ => simp [hkeys, no_unreset_add_reply]
              | _ => simp [hkeys, no_unreset_add_reply]
            | _ => simp [no_unreset_add_reply]
          | _ => simp [no_unreset_add_reply]
        · simp [ht, no_unreset_add_reply]
      | _ => simp [no_unreset_add_reply]
    | _ => simp [no_unreset_add_reply]
  | _ => simp [no_unreset_add_reply]

private theorem step_registering_safe (path reg auto_rename event : Lynx.Term) (r m : Int) :
    let state : Lynx.Term :=
      .map [
        (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
        (.atom "path", path),
        (.atom "phase", .atom "registering"),
        (.atom "registration", reg),
        (.atom "auto_rename", auto_rename),
        (.atom "retries", .integer r),
        (.atom "max_retries", .integer m)
      ]
    (do
      let res ← Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_registering/2» state event
      match res with
      | .tuple ⟨[_, actions]⟩ =>
        Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions
      | x => Except.error (.error (.tuple #[.atom "badmatch", x]))) = .ok Lynx.Term.true := by
  dsimp only
  unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_registering/2»
  cases event with
  | tuple elems =>
    rcases elems with ⟨xs⟩
    cases xs with
    | cons tag rest =>
      cases tag with
      | atom a =>
        by_cases hde : a = "dbus_error"
        · subst hde
          cases rest with
          | cons reason rest2 =>
            cases rest2 with
            | nil =>
              rcases collision_error_is_bool reason with hcol | hcol
              · simpa [hcol] using
                  handle_collision_no_unreset_add path (.atom "registering") reg auto_rename r m
              · simp [hcol, Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
                  no_unreset_add_free_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
            | _ => simp [no_unreset_add_nil]
          | _ => simp [no_unreset_add_nil]
        · by_cases hreg : a = "register"
          · subst hreg
            cases rest with
            | cons _ rest2 => cases rest2 with | nil => simp [no_unreset_add_reply] | _ => simp [no_unreset_add_nil]
            | _ => simp [no_unreset_add_nil]
          · by_cases hsc : a = "state_changed"
            · subst hsc
              cases rest with
              | cons st rest2 =>
                cases rest2 with
                | cons err rest3 =>
                  cases rest3 with
                  | nil =>
                    cases st with
                    | atom sa =>
                      by_cases he : sa = "established"
                      · subst he; simp [no_unreset_add_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
                      · by_cases hco : sa = "collision"
                        · subst hco
                          simpa using
                            handle_collision_no_unreset_add path (.atom "registering") reg auto_rename r m
                        · by_cases hf : sa = "failure"
                          · subst hf; simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2», no_unreset_add_free_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
                          · simp [he, hco, hf, no_unreset_add_nil]
                    | _ => simp [no_unreset_add_nil]
                  | _ => simp [no_unreset_add_nil]
                | _ => simp [no_unreset_add_nil]
              | _ => simp [no_unreset_add_nil]
            · by_cases hut : a = "update_txt"
              · subst hut
                cases rest with
                | cons _ rest2 => cases rest2 with | nil => simp [no_unreset_add_reply] | _ => simp [no_unreset_add_nil]
                | _ => simp [no_unreset_add_nil]
              · by_cases hur : a = "update_record"
                · subst hur
                  cases rest with
                  | cons _ rest2 =>
                    cases rest2 with
                    | cons _ rest3 => cases rest3 with | nil => simp [no_unreset_add_reply] | _ => simp [no_unreset_add_nil]
                    | _ => simp [no_unreset_add_nil]
                  | _ => simp [no_unreset_add_nil]
                · simp [hde, hreg, hsc, hut, hur, no_unreset_add_nil]
      | _ => simp [no_unreset_add_nil]
    | nil => simp [no_unreset_add_nil]
  | _ => simp [no_unreset_add_nil]

private theorem step_established_safe (path reg auto_rename event : Lynx.Term) (r m : Int) :
    let state : Lynx.Term :=
      .map [
        (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
        (.atom "path", path),
        (.atom "phase", .atom "established"),
        (.atom "registration", reg),
        (.atom "auto_rename", auto_rename),
        (.atom "retries", .integer r),
        (.atom "max_retries", .integer m)
      ]
    (do
      let res ← Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_established/2» state event
      match res with
      | .tuple ⟨[_, actions]⟩ =>
        Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions
      | x => Except.error (.error (.tuple #[.atom "badmatch", x]))) = .ok Lynx.Term.true := by
  dsimp only
  unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step_established/2»
  cases event with
  | tuple elems =>
    rcases elems with ⟨xs⟩
    cases xs with
    | cons tag rest =>
      cases tag with
      | atom a =>
        by_cases hde : a = "dbus_error"
        · subst hde
          cases rest with
          | cons reason rest2 =>
            cases rest2 with
            | nil =>
              unfold Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_dbus_error/2»
              rcases collision_error_is_bool reason with hcol | hcol <;>
                simp [hcol, Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2»,
                  no_unreset_add_free_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
            | _ => simp [no_unreset_add_nil]
          | _ => simp [no_unreset_add_nil]
        · by_cases hreg : a = "register"
          · subst hreg
            cases rest with
            | cons _ rest2 => cases rest2 with | nil => simp [no_unreset_add_reply] | _ => simp [no_unreset_add_nil]
            | _ => simp [no_unreset_add_nil]
          · by_cases hsc : a = "state_changed"
            · subst hsc
              cases rest with
              | cons st rest2 =>
                cases rest2 with
                | cons err rest3 =>
                  cases rest3 with
                  | nil =>
                    cases st with
                    | atom sa =>
                      by_cases hco : sa = "collision"
                      · subst hco
                        simpa using
                          handle_collision_no_unreset_add path (.atom "established") reg auto_rename r m
                      · by_cases hf : sa = "failure"
                        · subst hf; simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«fail_and_free/2», no_unreset_add_free_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
                        · simp [hco, hf, no_unreset_add_nil]
                    | _ => simp [no_unreset_add_nil]
                  | _ => simp [no_unreset_add_nil]
                | _ => simp [no_unreset_add_nil]
              | _ => simp [no_unreset_add_nil]
            · by_cases hut : a = "update_txt"
              · subst hut
                cases rest with
                | cons new_txt rest2 =>
                  cases rest2 with
                  | nil =>
                    simpa [Lynx.Term.getMapKeys] using
                      update_txt_established_safe path reg auto_rename new_txt r m
                  | _ => simp [no_unreset_add_nil]
                | _ => simp [no_unreset_add_nil]
              · by_cases hur : a = "update_record"
                · subst hur
                  cases rest with
                  | cons new_rdata rest2 =>
                    cases rest2 with
                    | cons new_ttl rest3 =>
                      cases rest3 with
                      | nil =>
                        simpa [Lynx.Term.getMapKeys] using
                          update_record_established_safe path reg auto_rename new_rdata new_ttl r m
                      | _ => simp [no_unreset_add_nil]
                    | _ => simp [no_unreset_add_nil]
                  | _ => simp [no_unreset_add_nil]
                · simp [hde, hreg, hsc, hut, hur, no_unreset_add_nil]
      | _ => simp [no_unreset_add_nil]
    | nil => simp [no_unreset_add_nil]
  | _ => simp [no_unreset_add_nil]

private theorem unpack_safe {res : Except Lynx.Exception Lynx.Term}
    (h : (do
      let r ← res
      match r with
      | .tuple ⟨[_, actions]⟩ =>
        Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions
      | x => Except.error (.error (.tuple #[.atom "badmatch", x]))) = .ok Lynx.Term.true) :
    ∃ next actions,
      res = .ok (.tuple #[next, actions]) ∧
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«no_unreset_add_calls?/1» actions =
        .ok Lynx.Term.true := by
  cases res with
  | error e => simp at h
  | ok v =>
    cases v with
    | tuple elems =>
      rcases elems with ⟨xs⟩
      cases xs with
      | cons n rest =>
        cases rest with
        | cons a rest2 =>
          cases rest2 with
          | nil => exact ⟨n, a, rfl, by simpa using h⟩
          | cons _ _ => simp at h
        | nil => simp at h
      | nil => simp at h
    | _ => simp at h

theorem committed_group_never_adds_without_reset
    (path phase reg auto_rename retries max_retries event : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«committed_group_never_adds_without_reset:requires/7»
        path phase reg auto_rename retries max_retries event = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«committed_group_never_adds_without_reset:ensures/7»
      path phase reg auto_rename retries max_retries event = .ok Lynx.Term.true := by
  cases phase <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«committed_group_never_adds_without_reset:requires/7»] at requires
  rename_i s
  cases retries <;> simp at requires
  cases max_retries <;> simp at requires
  rename_i r m
  have hphase : s = "registering" ∨ s = "established" := by
    by_cases h1 : s = "registering"
    · exact Or.inl h1
    · exact Or.inr (requires h1)
  rcases hphase with rfl | rfl
  · obtain ⟨next, actions, hres, hsafe⟩ :=
      unpack_safe (step_registering_safe path reg auto_rename event r m)
    simp only [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«committed_group_never_adds_without_reset:ensures/7»,
      pure, Except.pure, bind, Except.bind]
    rw [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step/2»]
    cases event with
    | atom a =>
      by_cases hc : a = "cancel"
      · subst hc
        simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«cancel/1»,
          Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_free/1»,
          Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
          Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
        rfl
      · by_cases hd : a = "disconnected"
        · subst hd; simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«disconnect/1», no_unreset_add_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
        · simp [hc, hd, hres, hsafe, Lynx.Term.getMapKeys]
    | _ =>
      simp [hres, hsafe, Lynx.Term.getMapKeys]
  · obtain ⟨next, actions, hres, hsafe⟩ :=
      unpack_safe (step_established_safe path reg auto_rename event r m)
    simp only [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«committed_group_never_adds_without_reset:ensures/7»,
      pure, Except.pure, bind, Except.bind]
    rw [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«step/2»]
    cases event with
    | atom a =>
      by_cases hc : a = "cancel"
      · subst hc
        simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«cancel/1»,
          Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_free/1»,
          Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
          Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
        rfl
      · by_cases hd : a = "disconnected"
        · subst hd; simp [Elixir.Zeroconf.Avahi.Machine.EntryGroup.«disconnect/1», no_unreset_add_notify, Erlang.maps.«update/3», Lynx.Term.getMapKeys, Lynx.Term.mapPut]
        · simp [hc, hd, hres, hsafe, Lynx.Term.getMapKeys]
    | _ =>
      simp [hres, hsafe, Lynx.Term.getMapKeys]

theorem collision_without_auto_rename_frees_immediately
    (path phase reg retries max_retries err : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_without_auto_rename_frees_immediately:requires/6»
        path phase reg retries max_retries err = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_without_auto_rename_frees_immediately:ensures/6»
      path phase reg retries max_retries err = .ok Lynx.Term.true := by
  cases phase <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_without_auto_rename_frees_immediately:requires/6»] at requires
  rename_i s
  by_cases h1 : s = "registering"
  · subst h1
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_without_auto_rename_frees_immediately:ensures/6»]
    repeat eg_step
  · have h2 := requires h1
    subst h2
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_without_auto_rename_frees_immediately:ensures/6»]
    repeat eg_step

theorem collision_with_auto_rename_resets_renames_readds_commits
    (path name alt_name type port retries max_retries err : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_with_auto_rename_resets_renames_readds_commits:requires/8»
        path name alt_name type port retries max_retries err = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_with_auto_rename_resets_renames_readds_commits:ensures/8»
      path name alt_name type port retries max_retries err = .ok Lynx.Term.true := by
  cases path <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_with_auto_rename_resets_renames_readds_commits:requires/8»,
      Erlang.erlang.«is_binary/1»] at requires
  rename_i pb pt pv; rcases pt with ⟨ptn, _⟩; cases ptn with | succ _ => simp at requires | zero =>
  cases name <;> simp [Erlang.erlang.«is_binary/1»] at requires
  rename_i nb nt nv; rcases nt with ⟨ntn, _⟩; cases ntn with | succ _ => simp at requires | zero =>
  cases alt_name <;> simp [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»] at requires
  rename_i ab at_ av; rcases at_ with ⟨atn, _⟩; cases atn with | succ _ => simp at requires | zero =>
  cases type <;> simp [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»] at requires
  rename_i tb tt tv; rcases tt with ⟨ttn, _⟩; cases ttn with | succ _ => simp at requires | zero =>
  cases port <;> simp [Erlang.erlang.«byte_size/1»] at requires
  cases retries <;> simp at requires
  cases max_retries <;> simp at requires
  rename_i p r m
  simp only [and_assoc] at requires
  obtain ⟨hnb, hab, htb, hp0, hp1, hr0, hlt⟩ := requires
  have hab_pos : 0 < ab.size := byteArray_size_pos_of_ne_empty hab
  simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«collision_with_auto_rename_resets_renames_readds_commits:ensures/8»]
  eg_step
  simp [hlt]
  eg_step
  eg_step
  simp [hab_pos, Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«add_service/2»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_commit/1»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_reset/1»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«get_alternative_service_name/1»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«encode_txt/1»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«if_unspec/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«proto_unspec/0»,
    Elixir.Map.«get/2», Elixir.Map.«get/3»,
    Erlang.erlang.«map_get/2», Lynx.Term.mapLookup,
    Lynx.Term.binary_compareExact_eq]

theorem dbus_collision_error_handled_like_collision
    (path name alt_name type port retries max_retries detail : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«dbus_collision_error_handled_like_collision:requires/8»
        path name alt_name type port retries max_retries detail = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«dbus_collision_error_handled_like_collision:ensures/8»
      path name alt_name type port retries max_retries detail = .ok Lynx.Term.true := by
  cases path <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«dbus_collision_error_handled_like_collision:requires/8»,
      Erlang.erlang.«is_binary/1»] at requires
  rename_i pb pt pv; rcases pt with ⟨ptn, _⟩; cases ptn with | succ _ => simp at requires | zero =>
  cases name <;> simp [Erlang.erlang.«is_binary/1»] at requires
  rename_i nb nt nv; rcases nt with ⟨ntn, _⟩; cases ntn with | succ _ => simp at requires | zero =>
  cases alt_name <;> simp [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»] at requires
  rename_i ab at_ av; rcases at_ with ⟨atn, _⟩; cases atn with | succ _ => simp at requires | zero =>
  cases type <;> simp [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»] at requires
  rename_i tb tt tv; rcases tt with ⟨ttn, _⟩; cases ttn with | succ _ => simp at requires | zero =>
  cases port <;> simp [Erlang.erlang.«byte_size/1»] at requires
  cases retries <;> simp at requires
  cases max_retries <;> simp at requires
  rename_i p r m
  simp only [and_assoc] at requires
  obtain ⟨hnb, hab, htb, hp0, hp1, hr0, hlt⟩ := requires
  have hab_pos : 0 < ab.size := byteArray_size_pos_of_ne_empty hab
  simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«dbus_collision_error_handled_like_collision:ensures/8»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«collision_error/0»,
    Erlang.maps.«update/3», Lynx.Term.mapPut]
  eg_step
  simp [hlt, Erlang.erlang.«is_binary/1»]
  eg_step
  eg_step
  simp [hab_pos, Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»]
  eg_step
  simp [hlt, Erlang.erlang.«is_binary/1»]
  eg_step
  eg_step
  eg_step

private theorem drive_collisions_loop
    (path : Lynx.Term)
    (nb : ByteArray) (nv : Lynx.Term.Bitstring.Valid nb 0)
    (ab : ByteArray) (av : Lynx.Term.Bitstring.Valid ab 0) (hab : 0 < ab.size)
    (type port : Lynx.Term) (r : Int) (k : Nat) :
    let spec : Lynx.Term :=
      .map [
        (.atom "interface", .integer (-1)),
        (.atom "protocol", .integer (-1)),
        (.atom "flags", .integer 0),
        (.atom "name", .bitstring nb 0 nv),
        (.atom "type", type),
        (.atom "domain", .bitstring ⟨#[]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)),
        (.atom "host", .bitstring ⟨#[]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)),
        (.atom "port", port),
        (.atom "txt", .nil),
        (.atom "subtypes", .nil)
      ]
    let state : Lynx.Term :=
      .map [
        (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
        (.atom "path", path),
        (.atom "phase", .atom "registering"),
        (.atom "registration", .tuple #[.atom "service", spec]),
        (.atom "auto_rename", .atom "true"),
        (.atom "retries", .integer r),
        (.atom "max_retries", .integer (r + k))
      ]
    ∃ finalReg,
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«drive_persistent_collisions/2»
          state (.bitstring ab 0 av) =
        .ok (.tuple #[
          .map [
            (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Machine.EntryGroup"),
            (.atom "path", path),
            (.atom "phase", .atom "freed"),
            (.atom "registration", finalReg),
            (.atom "auto_rename", .atom "true"),
            (.atom "retries", .integer (r + k)),
            (.atom "max_retries", .integer (r + k))
          ],
          Lynx.Term.list [
            .tuple #[.atom "dbus_call",
              .map [
                (.atom "destination",
                  .bitstring
                    ⟨#[111, 114, 103, 46, 102, 114, 101, 101, 100, 101, 115, 107, 116, 111, 112,
                      46, 65, 118, 97, 104, 105]⟩
                    0 (Lynx.Term.Bitstring.valid_aligned _)),
                (.atom "path", path),
                (.atom "interface", Elixir.Zeroconf.Avahi.Codec.Messages.lynx_literal_ahznbgdz),
                (.atom "member", .bitstring ⟨#[70, 114, 101, 101]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)),
                (.atom "signature", .bitstring ⟨#[]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _)),
                (.atom "args", .nil)
              ]],
            .tuple #[.atom "notify", .tuple #[.atom "error", .atom "collision"]]
          ]]) := by
  induction k generalizing nb nv r with
  | zero =>
    dsimp only
    rw [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«drive_persistent_collisions/2»]
    eg_step
  | succ k' ih =>
    dsimp only
    rw [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«drive_persistent_collisions/2»]
    have hlt1 : r < r + ((k' : Int) + 1) := by omega
    have hlt2 : r < r + (k' : Int) + 1 := by omega
    have hlt3 : r < r + ((k' + 1 : Nat) : Int) := by omega
    have hadd : (r + 1) + (k' : Int) = r + ((k' + 1 : Nat) : Int) := by omega
    obtain ⟨finalReg, hrec⟩ := ih ab av (r + 1)
    rw [hadd] at hrec
    refine ⟨finalReg, ?_⟩
    eg_step
    simp [hlt1, hlt2, hlt3]
    eg_step
    eg_step
    have hgt : (0 : Int) < ab.size := Int.ofNat_lt.mpr hab
    simp [hab, hgt, Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»]
    exact hrec

theorem persistent_collisions_terminate_under_retry_cap
    (path name alt_name type port retries max_retries : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«persistent_collisions_terminate_under_retry_cap:requires/7»
        path name alt_name type port retries max_retries = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«persistent_collisions_terminate_under_retry_cap:ensures/7»
      path name alt_name type port retries max_retries = .ok Lynx.Term.true := by
  cases path <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«persistent_collisions_terminate_under_retry_cap:requires/7»,
      Erlang.erlang.«is_binary/1»] at requires
  rename_i pb pt pv; rcases pt with ⟨ptn, _⟩; cases ptn with | succ _ => simp at requires | zero =>
  cases name <;> simp [Erlang.erlang.«is_binary/1»] at requires
  rename_i nb nt nv; rcases nt with ⟨ntn, _⟩; cases ntn with | succ _ => simp at requires | zero =>
  cases alt_name <;> simp [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»] at requires
  rename_i ab at_ av; rcases at_ with ⟨atn, _⟩; cases atn with | succ _ => simp at requires | zero =>
  cases type <;> simp [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1»] at requires
  rename_i tb tt tv; rcases tt with ⟨ttn, _⟩; cases ttn with | succ _ => simp at requires | zero =>
  cases port <;> simp [Erlang.erlang.«byte_size/1»] at requires
  cases retries <;> simp at requires
  cases max_retries <;> simp at requires
  rename_i p r m
  simp only [and_assoc] at requires
  obtain ⟨hnb, hab, htb, hp0, hp1, hr0, hle⟩ := requires
  have hab_pos : 0 < ab.size := byteArray_size_pos_of_ne_empty hab
  obtain ⟨k, hk⟩ := Int.eq_ofNat_of_zero_le (show (0 : Int) ≤ m - r by omega)
  have hm : m = r + k := by omega
  subst hm
  obtain ⟨finalReg, hloop⟩ :=
    drive_collisions_loop (.bitstring pb 0 pv) nb nv ab av hab_pos (.bitstring tb 0 tv) (.integer p) r k
  simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«persistent_collisions_terminate_under_retry_cap:ensures/7»,
    hloop, Elixir.Zeroconf.Avahi.Codec.Messages.«entry_group_free/1»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
    Lynx.Term.getMapKeys, Erlang.erlang.«=:=/2»]

theorem cancel_frees_and_blocks_all_further_mutations
    (path phase reg auto_rename retries max_retries next_event : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«cancel_frees_and_blocks_all_further_mutations:requires/7»
        path phase reg auto_rename retries max_retries next_event = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«cancel_frees_and_blocks_all_further_mutations:ensures/7»
      path phase reg auto_rename retries max_retries next_event = .ok Lynx.Term.true := by
  cases phase <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«cancel_frees_and_blocks_all_further_mutations:requires/7»] at requires
  rename_i s
  have hphase : s = "uncommitted" ∨ s = "registering" ∨ s = "established" ∨
      s = "resetting" ∨ s = "renaming" := by
    by_cases h1 : s = "uncommitted"
    · exact Or.inl h1
    · by_cases h2 : s = "registering"
      · exact Or.inr (Or.inl h2)
      · by_cases h3 : s = "established"
        · exact Or.inr (Or.inr (Or.inl h3))
        · by_cases h4 : s = "resetting"
          · exact Or.inr (Or.inr (Or.inr (Or.inl h4)))
          · exact Or.inr (Or.inr (Or.inr (Or.inr (requires h1 h2 h3 h4))))
  rcases hphase with rfl | rfl | rfl | rfl | rfl <;>
    (simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«cancel_frees_and_blocks_all_further_mutations:ensures/7»]
     eg_step
     cases next_event with
     | tuple elems =>
       rcases elems with ⟨xs⟩
       cases xs with
       | nil => eg_step
       | cons tag rest =>
         cases tag with
         | atom a =>
           by_cases h1 : a = "register"
           · subst h1; cases rest with | nil => eg_step | cons _ rest2 => cases rest2 <;> eg_step
           · by_cases h2 : a = "update_txt"
             · subst h2; cases rest with | nil => eg_step | cons _ rest2 => cases rest2 <;> eg_step
             · by_cases h3 : a = "update_record"
               · subst h3
                 cases rest with
                 | nil => eg_step
                 | cons _ rest2 =>
                   cases rest2 with
                   | nil => eg_step
                   | cons _ rest3 => cases rest3 <;> eg_step
               · eg_step; simp [h1, h2, h3]
         | _ => eg_step
     | _ => eg_step)

theorem update_record_sets_publish_update_when_established
    (path name clazz type old_ttl old_rdata flags new_rdata new_ttl : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«update_record_sets_publish_update_when_established:requires/9»
        path name clazz type old_ttl old_rdata flags new_rdata new_ttl = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«update_record_sets_publish_update_when_established:ensures/9»
      path name clazz type old_ttl old_rdata flags new_rdata new_ttl = .ok Lynx.Term.true := by
  cases path <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«update_record_sets_publish_update_when_established:requires/9»,
      Erlang.erlang.«is_binary/1»] at requires
  rename_i pb pt pv; rcases pt with ⟨ptn, _⟩; cases ptn with | succ _ => simp at requires | zero =>
  cases name <;> simp [Erlang.erlang.«is_binary/1»] at requires
  rename_i nb nt nv; rcases nt with ⟨ntn, _⟩; cases ntn with | succ _ => simp at requires | zero =>
  cases clazz <;> simp at requires
  cases type <;> simp at requires
  cases flags <;> simp at requires
  rename_i c t f
  cases new_rdata with
  | bitstring rb rt rv =>
    rcases rt with ⟨rtn, _⟩
    cases rtn with
    | succ _ => simp [Erlang.erlang.«is_binary/1»] at requires
    | zero =>
      cases new_ttl <;> simp [Erlang.erlang.«is_binary/1»] at requires
      rename_i ttl
      simp only [and_assoc] at requires
      obtain ⟨hc0, hc1, ht0, ht1, hf0, httl0, httl1⟩ := requires
      obtain ⟨fn, rfl⟩ := Int.eq_ofNat_of_zero_le hf0
      obtain ⟨bs, hbs⟩ := binary_to_bytes_total rb rv
      simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«update_record_sets_publish_update_when_established:ensures/9»]
      eg_step
      simp [httl0, httl1, hbs, Erlang.erlang.«is_binary/1»,
        Erlang.maps.«put/3»,
        Erlang.erlang.«bor/2», Erlang.erlang.«band/2», nat_or_and_self]
  | _ => simp [Erlang.erlang.«is_binary/1»] at requires

theorem non_established_updates_never_emit_dbus_calls
    (path phase reg auto_rename retries max_retries txt rdata ttl : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«non_established_updates_never_emit_dbus_calls:requires/9»
        path phase reg auto_rename retries max_retries txt rdata ttl = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«non_established_updates_never_emit_dbus_calls:ensures/9»
      path phase reg auto_rename retries max_retries txt rdata ttl = .ok Lynx.Term.true := by
  cases phase <;>
    simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«non_established_updates_never_emit_dbus_calls:requires/9»] at requires
  rename_i s
  have hphase : s = "uncommitted" ∨ s = "registering" ∨ s = "resetting" ∨
      s = "renaming" ∨ s = "freed" := by
    by_cases h1 : s = "uncommitted"
    · exact Or.inl h1
    · by_cases h2 : s = "registering"
      · exact Or.inr (Or.inl h2)
      · by_cases h3 : s = "resetting"
        · exact Or.inr (Or.inr (Or.inl h3))
        · by_cases h4 : s = "renaming"
          · exact Or.inr (Or.inr (Or.inr (Or.inl h4)))
          · exact Or.inr (Or.inr (Or.inr (Or.inr (requires h1 h2 h3 h4))))
  rcases hphase with rfl | rfl | rfl | rfl | rfl <;>
    (simp [Elixir.Zeroconf.Avahi.EntryGroupLawsTest.«non_established_updates_never_emit_dbus_calls:ensures/9»]
     repeat eg_step)

end EntryGroupProofs
