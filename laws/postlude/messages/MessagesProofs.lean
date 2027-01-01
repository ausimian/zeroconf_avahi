module

public import Lynx
public import Erlang.lists
public import Elixir.Map
public import Elixir.Zeroconf.Avahi.Codec.Flags
public import Elixir.Zeroconf.Avahi.Codec.Messages
public import Elixir.Zeroconf.Avahi.CodecLawsTest

@[expose] public section

namespace MessagesProofs

set_option linter.unusedSimpArgs false

private theorem nat_or_and_self (x y : Nat) : (x ||| y) &&& y = y := by
  apply Nat.eq_of_testBit_eq
  intro i
  simp [Nat.testBit_and, Nat.testBit_or]
  cases y.testBit i <;> simp

private theorem eq_exact_is_bool (a b : Lynx.Term) :
    Erlang.erlang.«=:=/2» a b = .ok (.atom "true") ∨
      Erlang.erlang.«=:=/2» a b = .ok (.atom "false") := by
  unfold Erlang.erlang.«=:=/2»
  cases Lynx.Term.equalExact (a.fuel b) a b
  · right; rfl
  · left; rfl

private theorem valid_interface_is_bool (x : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«valid_interface?/1» x = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«valid_interface?/1» x = .ok (.atom "false") := by
  cases x with
  | integer n =>
    unfold Elixir.Zeroconf.Avahi.Codec.Messages.«valid_interface?/1»
    by_cases h1 : (-1 : Int) ≤ n <;> by_cases h2 : n ≤ 2147483647 <;>
      simp [h1, h2, Lynx.Except.andAlso]
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Codec.Messages.«valid_interface?/1», Lynx.Except.andAlso]

private theorem valid_protocol_is_bool (x : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«valid_protocol?/1» x = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«valid_protocol?/1» x = .ok (.atom "false") := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«valid_protocol?/1»
  cases x with
  | integer n =>
    by_cases h1 : n = -1
    · left; subst h1; rfl
    · by_cases h2 : n = 0
      · left; subst h2; rfl
      · by_cases h3 : n = 1
        · left; subst h3; rfl
        · right; simp [h1, h2, h3, Lynx.Except.orElse, Erlang.erlang.«=:=/2»]
  | _ =>
    right; simp [Lynx.Except.orElse, Erlang.erlang.«=:=/2»]

private theorem u16_is_bool (x : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«u16?/1» x = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«u16?/1» x = .ok (.atom "false") := by
  cases x with
  | integer n =>
    unfold Elixir.Zeroconf.Avahi.Codec.Messages.«u16?/1»
    by_cases h1 : (0 : Int) ≤ n <;> by_cases h2 : n ≤ 65535 <;>
      simp [h1, h2, Lynx.Except.andAlso]
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Codec.Messages.«u16?/1», Lynx.Except.andAlso]

private theorem u32_is_bool (x : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«u32?/1» x = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«u32?/1» x = .ok (.atom "false") := by
  cases x with
  | integer n =>
    unfold Elixir.Zeroconf.Avahi.Codec.Messages.«u32?/1»
    by_cases h1 : (0 : Int) ≤ n <;> by_cases h2 : n ≤ 4294967295 <;>
      simp [h1, h2, Lynx.Except.andAlso]
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Codec.Messages.«u32?/1», Lynx.Except.andAlso]

private theorem valid_if_proto_flags_is_bool (i p f : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«valid_if_proto_flags?/3» i p f = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«valid_if_proto_flags?/3» i p f = .ok (.atom "false") := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«valid_if_proto_flags?/3»
  rcases valid_interface_is_bool i with h1 | h1 <;>
    rcases valid_protocol_is_bool p with h2 | h2 <;>
    rcases u32_is_bool f with h3 | h3 <;>
    simp [h1, h2, h3, Lynx.Except.andAlso]

private theorem is_binary_is_bool (x : Lynx.Term) :
    Erlang.erlang.«is_binary/1» x = .ok (.atom "true") ∨
      Erlang.erlang.«is_binary/1» x = .ok (.atom "false") := by
  cases x with
  | bitstring bytes trailing valid =>
    rcases trailing with ⟨t, ht⟩
    cases t with
    | zero => left; rfl
    | succ _ => right; rfl
  | _ => right; rfl

private theorem all_binaries_is_bool (xs : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«all_binaries?/1» xs = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«all_binaries?/1» xs = .ok (.atom "false") := by
  induction xs with
  | nil => left; rfl
  | cons head tail _ ih =>
    unfold Elixir.Zeroconf.Avahi.Codec.Messages.«all_binaries?/1»
    cases head with
    | bitstring bytes trailing valid =>
      rcases trailing with ⟨t, ht⟩
      cases t with
      | zero => exact ih
      | succ _ => right; rfl
    | _ => right; rfl
  | _ => right; rfl

private theorem valid_record_header_is_bool (i p n c t f : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«valid_record_header?/6» i p n c t f = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«valid_record_header?/6» i p n c t f = .ok (.atom "false") := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«valid_record_header?/6»
  rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
    rcases is_binary_is_bool n with h2 | h2 <;>
    rcases u16_is_bool c with h3 | h3 <;>
    rcases u16_is_bool t with h4 | h4 <;>
    simp [h1, h2, h3, h4, Lynx.Except.andAlso]

private theorem valid_service_resolver_fields_is_bool (i p ap port f ss : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Messages.«valid_service_resolver_fields?/6» i p ap port f ss =
        .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«valid_service_resolver_fields?/6» i p ap port f ss =
        .ok (.atom "false") := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«valid_service_resolver_fields?/6»
  rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
    rcases valid_protocol_is_bool ap with h2 | h2 <;>
    rcases u16_is_bool port with h3 | h3 <;>
    rcases all_binaries_is_bool ss with h4 | h4 <;>
    simp [h1, h2, h3, h4, Lynx.Except.andAlso]

private theorem append_aligned_byte (bytes : ByteArray) (valid : Lynx.Term.Bitstring.Valid bytes 0)
    (b : Int) :
    ∃ outBytes outValid,
      (Except.bind
        (Lynx.Term.Bitstring.binarySegment (.bitstring bytes 0 valid) (.atom "all") 8)
        (fun seg =>
          Except.bind
            (Lynx.Term.Bitstring.integerSegment (.integer b) (.integer 8) 1 Bool.false)
            (fun tail => Lynx.Term.Bitstring.append seg tail))) =
        .ok (.bitstring outBytes 0 outValid) := by
  have hbit_div : Lynx.Term.Bitstring.bitSize bytes 0 % 8 = 0 := by
    simp only [Lynx.Term.Bitstring.bitSize]
    by_cases h : bytes = ByteArray.empty <;> simp [h]
  let head := Lynx.Term.Bitstring.toBits bytes 0
  let tail := Lynx.Term.Bitstring.integerBits b 8 Bool.false
  have hhead_len : head.length = bytes.size * 8 :=
    Lynx.Term.Bitstring.toBits_length_aligned bytes
  have htail_len : tail.length = 8 := by simp [tail]
  have hof : Lynx.Term.Bitstring.ofBits head = .bitstring bytes 0 valid :=
    Lynx.Term.Bitstring.ofBits_toBits_aligned bytes
  have happ : Lynx.Term.Bitstring.append (.bitstring bytes 0 valid) (Lynx.Term.Bitstring.ofBits tail) =
      .ok (Lynx.Term.Bitstring.ofBits (head ++ tail)) := by
    rw [← hof]
    exact Lynx.Term.Bitstring.append_bits head tail
  have hlen_mod : (head ++ tail).length % 8 = 0 := by
    rw [List.length_append, hhead_len, htail_len]
    omega
  have hof_eq : Lynx.Term.Bitstring.ofBits (head ++ tail) =
      .bitstring (Lynx.Term.Bitstring.pack (head ++ tail)) 0
        (Lynx.Term.Bitstring.valid_aligned _) := by
    unfold Lynx.Term.Bitstring.ofBits
    have hfin : (⟨(head ++ tail).length % 8, Nat.mod_lt _ (by decide)⟩ : Fin 8) = 0 :=
      Fin.ext hlen_mod
    congr 1
  refine ⟨Lynx.Term.Bitstring.pack (head ++ tail), Lynx.Term.Bitstring.valid_aligned _, ?_⟩
  simp only [Lynx.Term.Bitstring.binarySegment, Lynx.Term.Bitstring.integerSegment,
    hbit_div, ↓reduceIte, Except.bind]
  change Lynx.Term.Bitstring.append (.bitstring bytes 0 valid) (Lynx.Term.Bitstring.ofBits tail) = _
  rw [happ, hof_eq]

private theorem do_bytes_to_binary_total (xs : Lynx.Term) (bytes : ByteArray)
    (valid : Lynx.Term.Bitstring.Valid bytes 0) :
    (∃ out, Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2» xs
        (.bitstring bytes 0 valid) = .ok (.tuple #[.atom "ok", out])) ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2» xs
        (.bitstring bytes 0 valid) = .ok (.tuple #[.atom "error", .atom "invalid_bytes"]) := by
  induction xs generalizing bytes valid with
  | nil =>
    left
    exact ⟨.bitstring bytes 0 valid, rfl⟩
  | cons head tail _ ih =>
    unfold Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2»
    cases head with
    | integer n =>
      by_cases h1 : (0 : Int) ≤ n
      · by_cases h2 : n ≤ 255
        · obtain ⟨outBytes, outValid, hstep⟩ := append_aligned_byte bytes valid n
          have hguard :
              Lynx.Except.andAlso (Erlang.erlang.«is_integer/1» (.integer n))
                (Lynx.Except.andAlso (Erlang.erlang.«>=/2» (.integer n) (.integer 0))
                  (Erlang.erlang.«=</2» (.integer n) (.integer 255))) = .ok (.atom "true") := by
            simp [h1, h2]
          simp only [Lynx.Except.guard, hguard, Lynx.Except.tryWith]
          have hrew :
              (do
                let _7 ←
                  Except.bind (Lynx.Term.Bitstring.binarySegment (.bitstring bytes 0 valid) (.atom "all") 8)
                    (fun lynxBinarySegment =>
                      Except.bind
                        (Lynx.Term.Bitstring.integerSegment (.integer n) (.integer 8) 1 Bool.false)
                        (fun lynxBinaryTail =>
                          Lynx.Term.Bitstring.append lynxBinarySegment lynxBinaryTail))
                Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2» tail _7) =
              Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2» tail
                (.bitstring outBytes 0 outValid) := by
            rw [hstep]; rfl
          simpa only [hrew] using ih outBytes outValid
        · right
          simp [Lynx.Except.guard, Lynx.Except.andAlso, h1, h2]
      · right
        simp [Lynx.Except.guard, Lynx.Except.andAlso, h1]
    | _ =>
      right
      simp [Lynx.Except.guard, Lynx.Except.andAlso]
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2»]

private theorem reverse1_list (xs : List Lynx.Term) :
    Erlang.lists.«reverse/1» (Lynx.Term.list xs) = .ok (Lynx.Term.list xs.reverse) := by
  cases xs with
  | nil => rfl
  | cons a xs1 =>
    cases xs1 with
    | nil => rfl
    | cons b xs2 =>
      cases xs2 with
      | nil => rfl
      | cons c xs3 =>
        change Erlang.lists.«reverse/2» (Lynx.Term.list (c :: xs3)) (Lynx.Term.list [b, a]) = _
        rw [Erlang.lists.«reverse/2_lists»]
        simp [List.reverse_cons, List.append_assoc]

private theorem do_decode_txt_total (xs : Lynx.Term) (acc : List Lynx.Term) :
    (∃ out, Elixir.Zeroconf.Avahi.Codec.Messages.«do_decode_txt/2» xs (Lynx.Term.list acc) =
        .ok (.tuple #[.atom "ok", out])) ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«do_decode_txt/2» xs (Lynx.Term.list acc) =
        .ok (.tuple #[.atom "error", .atom "malformed_txt"]) := by
  induction xs generalizing acc with
  | nil =>
    left
    refine ⟨Lynx.Term.list acc.reverse, ?_⟩
    simp [Elixir.Zeroconf.Avahi.Codec.Messages.«do_decode_txt/2», reverse1_list]
  | cons head tail _ ih =>
    unfold Elixir.Zeroconf.Avahi.Codec.Messages.«do_decode_txt/2»
    cases head with
    | bitstring bytes trailing valid =>
      rcases trailing with ⟨t, ht⟩
      cases t with
      | zero =>
        exact ih (.bitstring bytes 0 valid :: acc)
      | succ _ =>
        right
        simp [Lynx.Except.guard]
    | nil =>
      simp only [Lynx.Except.guard, Erlang.erlang.«is_list/1»,
        Elixir.Zeroconf.Avahi.Codec.Messages.«do_bytes_to_binary/2»]
      exact ih (.bitstring ⟨#[]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _) :: acc)
    | cons h t =>
      simp only [Lynx.Except.guard, Erlang.erlang.«is_list/1»]
      rcases do_bytes_to_binary_total (.cons h t) ⟨#[]⟩ (Lynx.Term.Bitstring.valid_aligned _) with
        ⟨bin, hbin⟩ | herr
      · simp only [bind, Except.bind, hbin]
        exact ih (bin :: acc)
      · right
        simp [bind, Except.bind, herr]
    | _ =>
      right
      simp [Lynx.Except.guard]
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Codec.Messages.«do_decode_txt/2»]

private theorem decode_txt_total (xs : Lynx.Term) :
    (∃ out, Elixir.Zeroconf.Avahi.Codec.Messages.«decode_txt/1» xs =
        .ok (.tuple #[.atom "ok", out])) ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«decode_txt/1» xs =
        .ok (.tuple #[.atom "error", .atom "malformed_txt"]) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_txt/1»
  cases xs with
  | nil =>
    simpa [Lynx.Except.guard] using do_decode_txt_total .nil []
  | cons h t =>
    simpa [Lynx.Except.guard] using do_decode_txt_total (.cons h t) []
  | _ =>
    right
    simp [Lynx.Except.guard]

private theorem decode_rdata_payload_total (rdata : Lynx.Term) :
    (∃ out, Elixir.Zeroconf.Avahi.Codec.Messages.«decode_rdata_payload/1» rdata =
        .ok (.tuple #[.atom "ok", out])) ∨
      Elixir.Zeroconf.Avahi.Codec.Messages.«decode_rdata_payload/1» rdata = .ok (.atom "error") := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_rdata_payload/1»
  cases rdata with
  | bitstring bytes trailing valid =>
    rcases trailing with ⟨t, ht⟩
    cases t with
    | zero => left; exact ⟨.bitstring bytes 0 valid, rfl⟩
    | succ _ => right; simp [Lynx.Except.guard]
  | nil =>
    left
    exact ⟨.bitstring ⟨#[]⟩ 0 (Lynx.Term.Bitstring.valid_aligned _), rfl⟩
  | cons h t =>
    simp only [Lynx.Except.guard, Erlang.erlang.«is_list/1»]
    rcases do_bytes_to_binary_total (.cons h t) ⟨#[]⟩ (Lynx.Term.Bitstring.valid_aligned _) with
      ⟨bin, hbin⟩ | herr
    · left; refine ⟨bin, ?_⟩; simp [bind, Except.bind, hbin]
    · right; simp [bind, Except.bind, herr]
  | _ =>
    right
    simp [Lynx.Except.guard]

private def isSignalResult (res : Except Lynx.Exception Lynx.Term) : Prop :=
  (∃ ev, res = .ok (.tuple #[.atom "ok", ev])) ∨
    res = .ok (.tuple #[.atom "error", .atom "unknown_signal"]) ∨
    res = .ok (.tuple #[.atom "error", .atom "malformed_signal"])

private theorem decode_entry_group_state_changed_total (body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_entry_group_state_changed/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_entry_group_state_changed/1»
  cases body with
  | cons st rest =>
    cases rest with
    | cons err rest2 =>
      cases err with
      | bitstring bytes trailing valid =>
        rcases trailing with ⟨t, ht⟩
        cases t with
        | zero =>
          cases rest2 with
          | nil =>
            cases st with
            | integer n =>
              unfold Elixir.Zeroconf.Avahi.Codec.Flags.«decode_entry_group_state/1»
              match n with
              | 0 | 1 | 2 | 3 | 4 => left; exact ⟨_, rfl⟩
              | .ofNat (n + 5) => right; right; rfl
              | .negSucc _ => right; right; rfl
            | _ => right; right; rfl
          | _ => right; right; rfl
        | succ _ => right; right; rfl
      | _ => right; right; rfl
    | _ => right; right; rfl
  | _ => right; right; rfl

private theorem decode_server_state_changed_total (body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_server_state_changed/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_server_state_changed/1»
  cases body with
  | cons st rest =>
    cases rest with
    | cons err rest2 =>
      cases err with
      | bitstring bytes trailing valid =>
        rcases trailing with ⟨t, ht⟩
        cases t with
        | zero =>
          cases rest2 with
          | nil =>
            cases st with
            | integer n =>
              unfold Elixir.Zeroconf.Avahi.Codec.Flags.«decode_server_state/1»
              match n with
              | 0 | 1 | 2 | 3 | 4 => left; exact ⟨_, rfl⟩
              | .ofNat (n + 5) => right; right; rfl
              | .negSucc _ => right; right; rfl
            | _ => right; right; rfl
          | _ => right; right; rfl
        | succ _ => right; right; rfl
      | _ => right; right; rfl
    | _ => right; right; rfl
  | _ => right; right; rfl

private theorem decode_failure_total (body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_failure/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_failure/1»
  cases body with
  | cons err rest =>
    cases err with
    | bitstring bytes trailing valid =>
      rcases trailing with ⟨t, ht⟩
      cases t with
      | zero =>
        cases rest with
        | nil => left; exact ⟨_, rfl⟩
        | _ => right; right; rfl
      | succ _ => right; right; rfl
    | _ => right; right; rfl
  | _ => right; right; rfl

private theorem decode_empty_signal_total (tag body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_empty_signal/2» tag body) := by
  cases body with
  | nil => left; exact ⟨tag, rfl⟩
  | _ => right; right; rfl

private theorem decode_service_browser_item_total (tag body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_browser_item/2» tag body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_browser_item/2»
  split
  · rename_i i p n t d f
    rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
      rcases all_binaries_is_bool (Lynx.Term.list [n, t, d]) with h2 | h2
    · left; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
  · right; right; rfl

private theorem decode_service_type_browser_item_total (tag body : Lynx.Term) :
    isSignalResult
      (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_type_browser_item/2» tag body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_type_browser_item/2»
  split
  · rename_i i p t d f
    rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
      rcases all_binaries_is_bool (Lynx.Term.list [t, d]) with h2 | h2
    · left; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
  · right; right; rfl

private theorem decode_domain_browser_item_total (tag body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_domain_browser_item/2» tag body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_domain_browser_item/2»
  split
  · rename_i i p d f
    rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
      rcases is_binary_is_bool d with h2 | h2
    · left; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
    · right; right; simp [h1, h2, Lynx.Except.andAlso, Lynx.Except.guard]
  · right; right; rfl

private theorem decode_record_browser_item_total (tag body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_record_browser_item/2» tag body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_record_browser_item/2»
  split
  · rename_i i p n c t rd f
    rcases valid_record_header_is_bool i p n c t f with h1 | h1
    · rcases decode_rdata_payload_total rd with ⟨bin, hbin⟩ | herr
      · left; simp [h1, hbin, Lynx.Except.guard]
      · right; right; simp [h1, herr, Lynx.Except.guard]
    · right; right; simp [h1, Lynx.Except.guard]
  · right; right; rfl

private theorem decode_service_resolver_found_total (body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_resolver_found/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_resolver_found/1»
  split
  · rename_i i p n t d h ap a port txt f
    rcases valid_service_resolver_fields_is_bool i p ap port f (Lynx.Term.list [n, t, d, h, a]) with
      h1 | h1
    · rcases decode_txt_total txt with ⟨entries, hent⟩ | herr
      · left; simp [h1, hent, Lynx.Except.guard]
      · right; right; simp [h1, herr, Lynx.Except.guard]
    · right; right; simp [h1, Lynx.Except.guard]
  · right; right; rfl

private theorem decode_host_name_resolver_found_total (body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_host_name_resolver_found/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_host_name_resolver_found/1»
  split
  · rename_i i p n ap a f
    rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
      rcases valid_protocol_is_bool ap with h2 | h2 <;>
      rcases all_binaries_is_bool (Lynx.Term.list [n, a]) with h3 | h3
    · left; simp [h1, h2, h3, Lynx.Except.andAlso, Lynx.Except.guard]
    all_goals (right; right; simp [h1, h2, h3, Lynx.Except.andAlso, Lynx.Except.guard])
  · right; right; rfl

private theorem bind_eq_tf {a b : Lynx.Term} {t f : Except Lynx.Exception Lynx.Term}
    {rest : Lynx.Term → Except Lynx.Exception Lynx.Term}
    (ht : isSignalResult t) (hf : isSignalResult f) :
    isSignalResult (do
      let v ← Erlang.erlang.«=:=/2» a b
      match v with
      | .atom "true" => t
      | .atom "false" => f
      | other => rest other) := by
  rcases eq_exact_is_bool a b with h | h
  · simpa [h] using ht
  · simpa [h] using hf

private theorem bind_eq_ft {a b : Lynx.Term} {f t : Except Lynx.Exception Lynx.Term}
    {rest : Lynx.Term → Except Lynx.Exception Lynx.Term}
    (hf : isSignalResult f) (ht : isSignalResult t) :
    isSignalResult (do
      let v ← Erlang.erlang.«=:=/2» a b
      match v with
      | .atom "false" => f
      | .atom "true" => t
      | other => rest other) := by
  rcases eq_exact_is_bool a b with h | h
  · simpa [h] using ht
  · simpa [h] using hf

private theorem isMember_is_bool (x : Lynx.Term) (xs : List Lynx.Term) :
    Lynx.Term.isMember x xs = .atom "true" ∨ Lynx.Term.isMember x xs = .atom "false" := by
  induction xs with
  | nil => right; rfl
  | cons h t ih =>
    simp only [Lynx.Term.isMember]
    cases Lynx.Term.equalExact (x.fuel h) x h
    · exact ih
    · left; rfl

private theorem bind_isMember_tf {x : Lynx.Term} {xs : List Lynx.Term}
    {t f : Except Lynx.Exception Lynx.Term} {rest : Lynx.Term → Except Lynx.Exception Lynx.Term}
    (ht : isSignalResult t) (hf : isSignalResult f) :
    isSignalResult (do
      let v ← Except.ok (Lynx.Term.isMember x xs)
      match v with
      | .atom "true" => t
      | .atom "false" => f
      | other => rest other) := by
  rcases isMember_is_bool x xs with h | h
  · simpa [h] using ht
  · simpa [h] using hf

private theorem decode_common_browser_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_common_browser_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_common_browser_signal/2»
  apply bind_eq_tf
  · exact decode_empty_signal_total _ body
  · apply bind_eq_tf
    · exact decode_empty_signal_total _ body
    · apply bind_eq_tf
      · exact decode_failure_total body
      · right; left; rfl

private theorem decode_entry_group_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_entry_group_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_entry_group_signal/2»
  apply bind_eq_ft
  · right; left; rfl
  · exact decode_entry_group_state_changed_total body

private theorem decode_server_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_server_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_server_signal/2»
  apply bind_eq_ft
  · right; left; rfl
  · exact decode_server_state_changed_total body

private theorem decode_service_browser_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_browser_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_browser_signal/2»
  apply bind_eq_tf
  · exact decode_service_browser_item_total _ body
  · apply bind_eq_tf
    · exact decode_service_browser_item_total _ body
    · exact decode_common_browser_signal_total member body

private theorem decode_service_type_browser_signal_total (member body : Lynx.Term) :
    isSignalResult
      (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_type_browser_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_type_browser_signal/2»
  apply bind_eq_tf
  · exact decode_service_type_browser_item_total _ body
  · apply bind_eq_tf
    · exact decode_service_type_browser_item_total _ body
    · exact decode_common_browser_signal_total member body

private theorem decode_domain_browser_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_domain_browser_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_domain_browser_signal/2»
  apply bind_eq_tf
  · exact decode_domain_browser_item_total _ body
  · apply bind_eq_tf
    · exact decode_domain_browser_item_total _ body
    · exact decode_common_browser_signal_total member body

private theorem decode_record_browser_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_record_browser_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_record_browser_signal/2»
  apply bind_eq_tf
  · exact decode_record_browser_item_total _ body
  · apply bind_eq_tf
    · exact decode_record_browser_item_total _ body
    · exact decode_common_browser_signal_total member body

private theorem decode_service_resolver_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_resolver_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_service_resolver_signal/2»
  apply bind_eq_tf
  · exact decode_service_resolver_found_total body
  · apply bind_eq_tf
    · exact decode_failure_total body
    · right; left; rfl

private theorem decode_host_name_resolver_signal_total (member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_host_name_resolver_signal/2» member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_host_name_resolver_signal/2»
  apply bind_eq_tf
  · exact decode_host_name_resolver_found_total body
  · apply bind_eq_tf
    · exact decode_failure_total body
    · right; left; rfl

private theorem decode_browser_or_resolver_signal_total (interface member body : Lynx.Term) :
    isSignalResult
      (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_browser_or_resolver_signal/3»
        interface member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_browser_or_resolver_signal/3»
  apply bind_eq_tf
  · exact decode_service_browser_signal_total member body
  · apply bind_eq_tf
    · exact decode_service_type_browser_signal_total member body
    · apply bind_eq_tf
      · exact decode_domain_browser_signal_total member body
      · apply bind_eq_tf
        · exact decode_record_browser_signal_total member body
        · apply bind_eq_tf
          · exact decode_service_resolver_signal_total member body
          · apply bind_eq_tf
            · exact decode_host_name_resolver_signal_total member body
            · right; left; rfl

private theorem decode_signal_result (interface member body : Lynx.Term) :
    isSignalResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_signal/3» interface member body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_signal/3»
  apply bind_eq_tf
  · exact decode_entry_group_signal_total member body
  · apply bind_isMember_tf
    · exact decode_server_signal_total member body
    · exact decode_browser_or_resolver_signal_total interface member body

theorem decode_signal_total (interface member body : Lynx.Term) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«decode_signal_total:ensures/3» interface member body =
      .ok Lynx.Term.true := by
  unfold Elixir.Zeroconf.Avahi.CodecLawsTest.«decode_signal_total:ensures/3»
  rcases decode_signal_result interface member body with ⟨ev, h⟩ | h | h <;>
    simp [h]

private def isReplyResult (res : Except Lynx.Exception Lynx.Term) : Prop :=
  (∃ val, res = .ok (.tuple #[.atom "ok", val])) ∨
    res = .ok (.tuple #[.atom "error", .atom "malformed_reply"])

private theorem decode_object_path_reply_total (body : Lynx.Term) :
    isReplyResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_object_path_reply/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_object_path_reply/1»
  cases body with
  | cons p rest =>
    cases rest with
    | nil =>
      cases p with
      | bitstring bytes trailing valid =>
        rcases trailing with ⟨t, ht⟩
        cases t with
        | zero =>
          by_cases hgt : 0 < bytes.size
          · left
            simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»,
              Erlang.erlang.«byte_size/1», hgt]
          · right
            simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»,
              Erlang.erlang.«byte_size/1», hgt]
        | succ _ => right; simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»]
      | _ => right; simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»]
    | _ => right; rfl
  | _ => right; rfl

private theorem decode_alternative_service_name_reply_total (body : Lynx.Term) :
    isReplyResult
      (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_alternative_service_name_reply/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_alternative_service_name_reply/1»
  cases body with
  | cons p rest =>
    cases rest with
    | nil =>
      cases p with
      | bitstring bytes trailing valid =>
        rcases trailing with ⟨t, ht⟩
        cases t with
        | zero =>
          by_cases hgt : 0 < bytes.size
          · left
            simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»,
              Erlang.erlang.«byte_size/1», hgt]
          · right
            simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»,
              Erlang.erlang.«byte_size/1», hgt]
        | succ _ => right; simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»]
      | _ => right; simp [Lynx.Except.guard, Lynx.Except.andAlso, Erlang.erlang.«is_binary/1»]
    | _ => right; rfl
  | _ => right; rfl

private theorem decode_entry_group_state_reply_total (body : Lynx.Term) :
    isReplyResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_entry_group_state_reply/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_entry_group_state_reply/1»
  cases body with
  | cons st rest =>
    cases rest with
    | nil =>
      cases st with
      | integer n =>
        unfold Elixir.Zeroconf.Avahi.Codec.Flags.«decode_entry_group_state/1»
        match n with
        | 0 | 1 | 2 | 3 | 4 => left; exact ⟨_, rfl⟩
        | .ofNat (n + 5) => right; rfl
        | .negSucc _ => right; rfl
      | _ => right; rfl
    | _ => right; rfl
  | _ => right; rfl

private theorem decode_resolve_address_reply_total (body : Lynx.Term) :
    isReplyResult (Elixir.Zeroconf.Avahi.Codec.Messages.«decode_resolve_address_reply/1» body) := by
  unfold Elixir.Zeroconf.Avahi.Codec.Messages.«decode_resolve_address_reply/1»
  split
  · rename_i i p ap a n f
    rcases valid_if_proto_flags_is_bool i p f with h1 | h1 <;>
      rcases valid_protocol_is_bool ap with h2 | h2 <;>
      rcases is_binary_is_bool a with h3 | h3 <;>
      rcases is_binary_is_bool n with h4 | h4
    · left; simp [h1, h2, h3, h4, Lynx.Except.andAlso, Lynx.Except.guard]
    all_goals (right; simp [h1, h2, h3, h4, Lynx.Except.andAlso, Lynx.Except.guard])
  · right; rfl

theorem decode_replies_total (body : Lynx.Term) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«decode_replies_total:ensures/1» body =
      .ok Lynx.Term.true := by
  unfold Elixir.Zeroconf.Avahi.CodecLawsTest.«decode_replies_total:ensures/1»
  rcases decode_object_path_reply_total body with ⟨v1, h1⟩ | h1 <;>
    rcases decode_alternative_service_name_reply_total body with ⟨v2, h2⟩ | h2 <;>
    rcases decode_entry_group_state_reply_total body with ⟨v3, h3⟩ | h3 <;>
    rcases decode_resolve_address_reply_total body with ⟨v4, h4⟩ | h4 <;>
    simp [h1, h2, h3, h4,
      Elixir.Zeroconf.Avahi.CodecLawsTest.«ok_or_malformed_reply?/1»,
      Lynx.Except.andAlso]

theorem add_address_always_sets_no_reverse (path interface protocol flags name address : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.CodecLawsTest.«add_address_always_sets_no_reverse:requires/6»
        path interface protocol flags name address = .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«add_address_always_sets_no_reverse:ensures/6»
      path interface protocol flags name address = .ok Lynx.Term.true := by
  cases flags <;>
    simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«add_address_always_sets_no_reverse:requires/6»] at requires
  rename_i n
  obtain ⟨m, rfl⟩ := Int.eq_ofNat_of_zero_le requires
  simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«add_address_always_sets_no_reverse:ensures/6»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«add_address/2»,
    Elixir.Zeroconf.Avahi.Codec.Messages.«call/5»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_no_reverse/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«if_unspec/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«proto_unspec/0»,
    Elixir.Map.«get/3», Erlang.erlang.«map_get/2»,
    Erlang.erlang.«bor/2», Erlang.erlang.«band/2»,
    Erlang.erlang.«and/2», Erlang.erlang.«=:=/2»,
    Lynx.Except.tryWith, Lynx.Term.getMapKeys, Lynx.Term.mapLookup,
    nat_or_and_self]

end MessagesProofs
