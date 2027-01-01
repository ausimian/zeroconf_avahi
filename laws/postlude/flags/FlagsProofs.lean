module

public import Lynx
public import Elixir.Zeroconf.Avahi.Codec.Flags
public import Elixir.Zeroconf.Avahi.CodecLawsTest

@[expose] public section

namespace FlagsProofs

set_option linter.unusedSimpArgs false

private theorem opt_true_is_bool (opts key : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts key = .ok (.atom "true") ∨
      Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts key = .ok (.atom "false") := by
  induction opts with
  | cons head tail _ ih =>
    unfold Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2»
    cases head with
    | tuple elems =>
      rcases elems with ⟨xs⟩
      cases xs with
      | nil => simpa using ih
      | cons k rest =>
        cases rest with
        | nil => simpa using ih
        | cons v rest2 =>
          cases rest2 with
          | nil =>
            cases v with
            | atom s =>
              by_cases hs : s = "true"
              · subst hs
                by_cases hk : Lynx.Term.compareExact (key.fuel k) key k = Ordering.eq
                · left
                  simp [Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», hk]
                · simp [Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», hk]
                  exact ih
              · by_cases hk : Lynx.Term.compareExact (key.fuel k) key k = Ordering.eq
                · right
                  simp [Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», hs, hk]
                · simp [Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», hs, hk]
                  exact ih
            | _ =>
              by_cases hk : Lynx.Term.compareExact (key.fuel k) key k = Ordering.eq
              · right
                simp [Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», hk]
              · simp [Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», hk]
                exact ih
          | cons _ _ => simpa using ih
    | _ => simpa using ih
  | _ =>
    right
    simp [Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2»]

private theorem opt_true_cons_same_true (k : String) (rest : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2»
      (.cons (.tuple #[.atom k, .atom "true"]) rest) (.atom k) = .ok (.atom "true") := by
  simp [Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2», Lynx.Except.guard,
    Erlang.erlang.«=:=/2»]

private theorem opt_true_cons_same_false (k : String) (rest : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2»
      (.cons (.tuple #[.atom k, .atom "false"]) rest) (.atom k) = .ok (.atom "false") := by
  simp [Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2», Lynx.Except.guard,
    Erlang.erlang.«=:=/2»]

private theorem opt_true_cons_diff (k1 k2 : String) (v rest : Lynx.Term)
    (hcmp : Erlang.erlang.«=:=/2» (.atom k2) (.atom k1) = .ok (.atom "false")) :
    Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2»
      (.cons (.tuple #[.atom k1, v]) rest) (.atom k2) =
      Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» rest (.atom k2) := by
  conv => lhs; unfold Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2»
  cases v with
  | atom s =>
    by_cases hs : s = "true"
    · subst hs
      simp [Lynx.Except.guard, Lynx.Except.tryWith, hcmp]
    · simp [Lynx.Except.guard, Lynx.Except.tryWith, hs, hcmp]
  | _ =>
    simp [Lynx.Except.guard, Lynx.Except.tryWith, hcmp]

private theorem bit_lt7_of_lt128 {n i : Nat} (hn : n < 128) (hi : 7 ≤ i) :
    n.testBit i = false := by
  apply Nat.testBit_lt_two_pow
  calc
    n < 128 := hn
    _ = 2 ^ 7 := by decide
    _ ≤ 2 ^ i := Nat.pow_le_pow_right (by decide) hi

private theorem bit128_lt7 {i : Nat} (hi : i < 7) : (128 : Nat).testBit i = false := by
  match i with
  | 0 | 1 | 2 | 3 | 4 | 5 | 6 => decide
  | _ + 7 => omega

private theorem bit256_lt7 {i : Nat} (hi : i < 7) : (256 : Nat).testBit i = false := by
  match i with
  | 0 | 1 | 2 | 3 | 4 | 5 | 6 => decide
  | _ + 7 => omega

private theorem bit384_lt7 {i : Nat} (hi : i < 7) : (384 : Nat).testBit i = false := by
  match i with
  | 0 | 1 | 2 | 3 | 4 | 5 | 6 => decide
  | _ + 7 => omega

private theorem natCast_0 : ((0 : Nat) : Int) = 0 := rfl
private theorem natCast_1 : ((1 : Nat) : Int) = 1 := rfl
private theorem natCast_2 : ((2 : Nat) : Int) = 2 := rfl
private theorem natCast_4 : ((4 : Nat) : Int) = 4 := rfl
private theorem natCast_8 : ((8 : Nat) : Int) = 8 := rfl
private theorem natCast_16 : ((16 : Nat) : Int) = 16 := rfl
private theorem natCast_32 : ((32 : Nat) : Int) = 32 := rfl
private theorem natCast_64 : ((64 : Nat) : Int) = 64 := rfl
private theorem natCast_384 : ((384 : Nat) : Int) = 384 := rfl

private theorem band_nat_1 (x : Nat) :
    Erlang.erlang.«band/2» (.integer (x : Int)) (.integer 1) =
      .ok (.integer ((x &&& 1 : Nat) : Int)) := rfl

private theorem band_nat_8 (x : Nat) :
    Erlang.erlang.«band/2» (.integer (x : Int)) (.integer 8) =
      .ok (.integer ((x &&& 8 : Nat) : Int)) := rfl

private theorem band_nat_16 (x : Nat) :
    Erlang.erlang.«band/2» (.integer (x : Int)) (.integer 16) =
      .ok (.integer ((x &&& 16 : Nat) : Int)) := rfl

private theorem band_nat_32 (x : Nat) :
    Erlang.erlang.«band/2» (.integer (x : Int)) (.integer 32) =
      .ok (.integer ((x &&& 32 : Nat) : Int)) := rfl

private theorem band_nat_384 (x : Nat) :
    Erlang.erlang.«band/2» (.integer (x : Int)) (.integer 384) =
      .ok (.integer ((x &&& 384 : Nat) : Int)) := rfl

private theorem maybe_bit_true_8 (acc : Nat) :
    Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_bit/3» (.integer (acc : Int)) (.atom "true") (.integer 8) =
      .ok (.integer ((acc ||| 8 : Nat) : Int)) := rfl

private theorem maybe_bit_true_0_1 :
    Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_bit/3» (.integer 0) (.atom "true") (.integer 1) =
      .ok (.integer 1) := rfl

private theorem maybe_bit_false (acc bit : Lynx.Term) :
    Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_bit/3» acc (.atom "false") bit = .ok acc := rfl

private theorem maybe_bit_lt128 (acc bit : Nat) (opts key : Lynx.Term)
    (hacc : acc < 128) (hbit : bit < 128) :
    ∃ (b : Lynx.Term) (v : Nat),
      Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts key = .ok b ∧
      Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_bit/3» (.integer acc) b (.integer bit) =
        .ok (.integer v) ∧
      v < 128 ∧
      (∀ m : Nat, acc &&& m = m → v &&& m = m) ∧
      (∀ m : Nat, acc &&& m = 0 → bit &&& m = 0 → v &&& m = 0) := by
  rcases opt_true_is_bool opts key with h | h
  · refine ⟨.atom "true", acc ||| bit, h, ?_, ?_, ?_, ?_⟩
    · simp [Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_bit/3», Erlang.erlang.«bor/2»]
    · exact Nat.or_lt_two_pow (n := 7) hacc hbit
    · intro m hm
      apply Nat.eq_of_testBit_eq
      intro i
      have hmi : (acc &&& m).testBit i = m.testBit i := congrArg (fun n => n.testBit i) hm
      simp [Nat.testBit_and, Nat.testBit_or] at hmi ⊢
      cases hmv : m.testBit i
      · simp
      · simp [hmv] at hmi ⊢; left; exact hmi
    · intro m hm1 hm2
      apply Nat.eq_of_testBit_eq
      intro i
      have h1 : (acc &&& m).testBit i = false := by
        simpa using congrArg (fun n => n.testBit i) hm1
      have h2 : (bit &&& m).testBit i = false := by
        simpa using congrArg (fun n => n.testBit i) hm2
      simp [Nat.testBit_and, Nat.testBit_or] at h1 h2 ⊢
      cases hmv : m.testBit i
      · simp
      · simp [hmv] at h1 h2 ⊢; exact ⟨h1, h2⟩
  · refine ⟨.atom "false", acc, h, rfl, hacc, fun _ hm => hm, fun _ hm _ => hm⟩

private theorem maybe_transport_128_256 (acc : Nat) (opts : Lynx.Term) (hacc : acc < 128) :
    ∃ (wa mc : Lynx.Term) (v : Nat),
      Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts (.atom "use_wide_area") = .ok wa ∧
      Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts (.atom "use_multicast") = .ok mc ∧
      Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_transport_bits/5»
          (.integer acc) wa mc (.integer 128) (.integer 256) = .ok (.integer v) ∧
      v &&& 384 ≠ 384 ∧
      (∀ m : Nat, m < 128 → v &&& m = acc &&& m) := by
  have hacc384 : acc &&& 384 = 0 := by
    apply Nat.eq_of_testBit_eq; intro i
    simp only [Nat.testBit_and, Nat.zero_testBit, Bool.and_eq_false_iff]
    by_cases hi : i < 7
    · right; exact bit384_lt7 hi
    · left; exact bit_lt7_of_lt128 hacc (Nat.le_of_not_lt hi)
  rcases opt_true_is_bool opts (.atom "use_wide_area") with hwa | hwa <;>
    rcases opt_true_is_bool opts (.atom "use_multicast") with hmc | hmc
  · refine ⟨.atom "true", .atom "true", acc, hwa, hmc, rfl, ?_, fun _ _ => rfl⟩
    omega
  · refine ⟨.atom "true", .atom "false", acc ||| 128, hwa, hmc, ?_, ?_, ?_⟩
    · simp [Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_transport_bits/5», Erlang.erlang.«bor/2»]
    · intro heq
      have h8 := congrArg (fun n => n.testBit 8) heq
      have ha8 : acc.testBit 8 = false := bit_lt7_of_lt128 hacc (by omega)
      have h128_8 : (128 : Nat).testBit 8 = false := by decide
      have h384_8 : (384 : Nat).testBit 8 = true := by decide
      simp [Nat.testBit_and, Nat.testBit_or, ha8, h128_8, h384_8] at h8
    · intro m hm
      apply Nat.eq_of_testBit_eq; intro i
      simp only [Nat.testBit_and, Nat.testBit_or]
      by_cases hi : i < 7
      · simp [bit128_lt7 hi]
      · simp [bit_lt7_of_lt128 hm (Nat.le_of_not_lt hi)]
  · refine ⟨.atom "false", .atom "true", acc ||| 256, hwa, hmc, ?_, ?_, ?_⟩
    · simp [Elixir.Zeroconf.Avahi.Codec.Flags.«maybe_transport_bits/5», Erlang.erlang.«bor/2»]
    · intro heq
      have h7 := congrArg (fun n => n.testBit 7) heq
      have ha7 : acc.testBit 7 = false := bit_lt7_of_lt128 hacc (by omega)
      have h256_7 : (256 : Nat).testBit 7 = false := by decide
      have h384_7 : (384 : Nat).testBit 7 = true := by decide
      simp [Nat.testBit_and, Nat.testBit_or, ha7, h256_7, h384_7] at h7
    · intro m hm
      apply Nat.eq_of_testBit_eq; intro i
      simp only [Nat.testBit_and, Nat.testBit_or]
      by_cases hi : i < 7
      · simp [bit256_lt7 hi]
      · simp [bit_lt7_of_lt128 hm (Nat.le_of_not_lt hi)]
  · refine ⟨.atom "false", .atom "false", acc, hwa, hmc, rfl, ?_, fun _ _ => rfl⟩
    omega

theorem alias_publish_flags_always_sets_no_reverse (opts : Lynx.Term) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«alias_publish_flags_always_sets_no_reverse:ensures/1» opts =
      .ok Lynx.Term.true := by
  obtain ⟨b1, v1, hb1, hv1, hlt1, hset1, hclr1⟩ := maybe_bit_lt128 16 2 opts (.atom "no_probe") (by omega) (by omega)
  obtain ⟨b2, v2, hb2, hv2, hlt2, hset2, hclr2⟩ := maybe_bit_lt128 v1 4 opts (.atom "no_announce") hlt1 (by omega)
  obtain ⟨b3, v3, hb3, hv3, hlt3, hset3, hclr3⟩ := maybe_bit_lt128 v2 64 opts (.atom "update") hlt2 (by omega)
  obtain ⟨wa, mc, v4, hwa, hmc, hv4, h384, hlow⟩ := maybe_transport_128_256 v3 opts hlt3
  have h16 : v4 &&& 16 = 16 := by
    rw [hlow 16 (by omega)]
    exact hset3 16 (hset2 16 (hset1 16 (by decide)))
  have h1 : v4 &&& 1 = 0 := by
    rw [hlow 1 (by omega)]
    exact hclr3 1 (hclr2 1 (hclr1 1 (by decide) (by decide)) (by decide)) (by decide)
  have h8 : v4 &&& 8 = 0 := by
    rw [hlow 8 (by omega)]
    exact hclr3 8 (hclr2 8 (hclr1 8 (by decide) (by decide)) (by decide)) (by decide)
  have h32 : v4 &&& 32 = 0 := by
    rw [hlow 32 (by omega)]
    exact hclr3 32 (hclr2 32 (hclr1 32 (by decide) (by decide)) (by decide)) (by decide)
  have hflags : Elixir.Zeroconf.Avahi.Codec.Flags.«alias_publish_flags/1» opts = .ok (.integer v4) := by
    unfold Elixir.Zeroconf.Avahi.Codec.Flags.«alias_publish_flags/1»
    simp only [natCast_16, natCast_2, natCast_4, natCast_64] at hv1 hv2 hv3
    simp [hb1, hv1, hb2, hv2, hb3, hv3, hwa, hmc, hv4]
  have h384' : ((v4 &&& 384 : Nat) : Int) ≠ 384 := by omega
  simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«alias_publish_flags_always_sets_no_reverse:ensures/1»,
    hflags, Elixir.Zeroconf.Avahi.Codec.Flags.«publish_no_reverse/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_unique/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_allow_multiple/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_no_cookie/0»,
    band_nat_1, band_nat_8, band_nat_16, band_nat_32, band_nat_384,
    h16, h1, h8, h32, h384', natCast_0, natCast_16]

private theorem record_publish_flags_spec (opts : Lynx.Term) :
    ∃ (v : Nat) (shared : Bool),
      Elixir.Zeroconf.Avahi.Codec.Flags.«record_publish_flags/1» opts = .ok (.integer v) ∧
      Lynx.Except.orElse
          (Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts (.atom "shared"))
          (Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts (.atom "allow_multiple")) true =
        .ok (.atom (if shared then "true" else "false")) ∧
      (if shared then v &&& 8 = 8 ∧ v &&& 1 = 0 else v &&& 1 = 1 ∧ v &&& 8 = 0) ∧
      v &&& 16 = 0 ∧ v &&& 32 = 0 ∧ v &&& 384 ≠ 384 := by
  have hor :
      ∃ sh : Bool,
        Lynx.Except.orElse
            (Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts (.atom "shared"))
            (Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» opts (.atom "allow_multiple")) true =
          .ok (.atom (if sh then "true" else "false")) := by
    rcases opt_true_is_bool opts (.atom "shared") with h1 | h1 <;>
      rcases opt_true_is_bool opts (.atom "allow_multiple") with h2 | h2
    · exact ⟨true, by simp [h1, Lynx.Except.orElse]⟩
    · exact ⟨true, by simp [h1, Lynx.Except.orElse]⟩
    · exact ⟨true, by simp [h1, h2, Lynx.Except.orElse]⟩
    · exact ⟨false, by simp [h1, h2, Lynx.Except.orElse]⟩
  obtain ⟨sh, hsh⟩ := hor
  cases sh with
  | true =>
    obtain ⟨b1, v1, hb1, hv1, hlt1, _, hclr1⟩ := maybe_bit_lt128 0 2 opts (.atom "no_probe") (by omega) (by omega)
    obtain ⟨b2, v2, hb2, hv2, hlt2, _, hclr2⟩ := maybe_bit_lt128 v1 4 opts (.atom "no_announce") hlt1 (by omega)
    have hlt3 : (v2 ||| 8) < 128 := Nat.or_lt_two_pow (n := 7) hlt2 (by omega)
    obtain ⟨b4, v4, hb4, hv4, hlt4, hset4, hclr4⟩ := maybe_bit_lt128 (v2 ||| 8) 64 opts (.atom "update") hlt3 (by omega)
    obtain ⟨wa, mc, v5, hwa, hmc, hv5, h384, hlow⟩ := maybe_transport_128_256 v4 opts hlt4
    have h8_v3 : (v2 ||| 8) &&& 8 = 8 := by
      apply Nat.eq_of_testBit_eq; intro i; simp [Nat.testBit_and, Nat.testBit_or]; cases (8 : Nat).testBit i <;> simp
    have hclr_v2 : ∀ m, (0 &&& m = 0) → (2 &&& m = 0) → (4 &&& m = 0) → v2 &&& m = 0 :=
      fun m h0 h2 h4 => hclr2 m (hclr1 m h0 h2) h4
    have hclr_v3 : ∀ m, (0 &&& m = 0) → (2 &&& m = 0) → (4 &&& m = 0) → (8 &&& m = 0) → (v2 ||| 8) &&& m = 0 := by
      intro m h0 h2 h4 h8m
      have hv2m := hclr_v2 m h0 h2 h4
      apply Nat.eq_of_testBit_eq; intro i
      have a := congrArg (fun n => n.testBit i) hv2m
      have b := congrArg (fun n => n.testBit i) h8m
      simp [Nat.testBit_and, Nat.testBit_or] at a b ⊢
      cases hmv : m.testBit i
      · simp
      · simp [hmv] at a b ⊢; exact ⟨a, b⟩
    refine ⟨v5, true, ?_, hsh, ⟨?_, ?_⟩, ?_, ?_, h384⟩
    · unfold Elixir.Zeroconf.Avahi.Codec.Flags.«record_publish_flags/1»
      simp only [natCast_0, natCast_2, natCast_4, natCast_64] at hv1 hv2 hv4
      simp [hsh, Erlang.erlang.«not/1», maybe_bit_false, maybe_bit_true_8,
        hb1, hv1, hb2, hv2, hb4, hv4, hwa, hmc, hv5]
    · rw [hlow 8 (by omega)]; exact hset4 8 h8_v3
    · rw [hlow 1 (by omega)]; exact hclr4 1 (hclr_v3 1 (by decide) (by decide) (by decide) (by decide)) (by decide)
    · rw [hlow 16 (by omega)]; exact hclr4 16 (hclr_v3 16 (by decide) (by decide) (by decide) (by decide)) (by decide)
    · rw [hlow 32 (by omega)]; exact hclr4 32 (hclr_v3 32 (by decide) (by decide) (by decide) (by decide)) (by decide)
  | false =>
    obtain ⟨b1, v1, hb1, hv1, hlt1, hset1, hclr1⟩ := maybe_bit_lt128 1 2 opts (.atom "no_probe") (by omega) (by omega)
    obtain ⟨b2, v2, hb2, hv2, hlt2, hset2, hclr2⟩ := maybe_bit_lt128 v1 4 opts (.atom "no_announce") hlt1 (by omega)
    obtain ⟨b4, v4, hb4, hv4, hlt4, hset4, hclr4⟩ := maybe_bit_lt128 v2 64 opts (.atom "update") hlt2 (by omega)
    obtain ⟨wa, mc, v5, hwa, hmc, hv5, h384, hlow⟩ := maybe_transport_128_256 v4 opts hlt4
    refine ⟨v5, false, ?_, hsh, ⟨?_, ?_⟩, ?_, ?_, h384⟩
    · unfold Elixir.Zeroconf.Avahi.Codec.Flags.«record_publish_flags/1»
      simp only [natCast_1, natCast_2, natCast_4, natCast_64] at hv1 hv2 hv4
      simp [hsh, Erlang.erlang.«not/1», maybe_bit_true_0_1, maybe_bit_false,
        hb1, hv1, hb2, hv2, hb4, hv4, hwa, hmc, hv5]
    · rw [hlow 1 (by omega)]; exact hset4 1 (hset2 1 (hset1 1 (by decide)))
    · rw [hlow 8 (by omega)]; exact hclr4 8 (hclr2 8 (hclr1 8 (by decide) (by decide)) (by decide)) (by decide)
    · rw [hlow 16 (by omega)]; exact hclr4 16 (hclr2 16 (hclr1 16 (by decide) (by decide)) (by decide)) (by decide)
    · rw [hlow 32 (by omega)]; exact hclr4 32 (hclr2 32 (hclr1 32 (by decide) (by decide)) (by decide)) (by decide)

theorem record_publish_flags_shared_semantics (opts : Lynx.Term) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«record_publish_flags_shared_semantics:ensures/1» opts =
      .ok Lynx.Term.true := by
  obtain ⟨v_sh, sh_b, hv_sh, hor_sh, hbit_sh, _, _, _⟩ :=
    record_publish_flags_spec (.cons (.tuple #[.atom "shared", .atom "true"]) opts)
  have hsh_true : sh_b = true := by
    rw [opt_true_cons_same_true] at hor_sh
    cases sh_b <;> simp [Lynx.Except.orElse] at hor_sh ⊢
  subst hsh_true
  obtain ⟨v_un, un_b, hv_un, hor_un, hbit_un, _, _, _⟩ :=
    record_publish_flags_spec
      (.cons (.tuple #[.atom "shared", .atom "false"])
        (.cons (.tuple #[.atom "allow_multiple", .atom "false"]) opts))
  have hun_false : un_b = false := by
    rw [opt_true_cons_same_false,
      opt_true_cons_diff _ _ _ _ rfl,
      opt_true_cons_same_false] at hor_un
    cases un_b <;> simp [Lynx.Except.orElse] at hor_un ⊢
  subst hun_false
  obtain ⟨v_any, _, hv_any, _, _, h16_any, h32_any, h384_any⟩ := record_publish_flags_spec opts
  have h384_any' : ((v_any &&& 384 : Nat) : Int) ≠ 384 := by omega
  simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«record_publish_flags_shared_semantics:ensures/1»,
    hv_sh, hv_un, hv_any,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_allow_multiple/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_unique/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_no_reverse/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«publish_no_cookie/0»,
    band_nat_1, band_nat_8, band_nat_16, band_nat_32, band_nat_384,
    hbit_sh.1, hbit_sh.2, hbit_un.1, hbit_un.2,
    h16_any, h32_any, h384_any', natCast_0, natCast_1, natCast_8]

theorem publish_flags_shared_sets_allow_multiple (opts : Lynx.Term) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«publish_flags_shared_sets_allow_multiple:ensures/1» opts =
      .ok Lynx.Term.true := by
  let full := Lynx.Term.cons (.tuple #[.atom "shared", .atom "true"]) opts
  have hor :
      Lynx.Except.orElse
          (Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» full (.atom "allow_multiple"))
          (Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» full (.atom "shared")) true =
        .ok (.atom "true") := by
    have hs : Elixir.Zeroconf.Avahi.Codec.Flags.«opt_true?/2» full (.atom "shared") = .ok (.atom "true") :=
      opt_true_cons_same_true "shared" opts
    rcases opt_true_is_bool full (.atom "allow_multiple") with ha | ha <;>
      simp [ha, hs, Lynx.Except.orElse]
  obtain ⟨b1, v1, hb1, hv1, hlt1, _, _⟩ := maybe_bit_lt128 0 1 full (.atom "unique") (by omega) (by omega)
  obtain ⟨b2, v2, hb2, hv2, hlt2, _, _⟩ := maybe_bit_lt128 v1 2 full (.atom "no_probe") hlt1 (by omega)
  obtain ⟨b3, v3, hb3, hv3, hlt3, _, _⟩ := maybe_bit_lt128 v2 4 full (.atom "no_announce") hlt2 (by omega)
  have hlt4 : (v3 ||| 8) < 128 := Nat.or_lt_two_pow (n := 7) hlt3 (by omega)
  obtain ⟨b5, v5, hb5, hv5, hlt5, hset5, _⟩ := maybe_bit_lt128 (v3 ||| 8) 16 full (.atom "no_reverse") hlt4 (by omega)
  obtain ⟨b6, v6, hb6, hv6, hlt6, hset6, _⟩ := maybe_bit_lt128 v5 32 full (.atom "no_cookie") hlt5 (by omega)
  obtain ⟨b7, v7, hb7, hv7, hlt7, hset7, _⟩ := maybe_bit_lt128 v6 64 full (.atom "update") hlt6 (by omega)
  obtain ⟨wa, mc, v8, hwa, hmc, hv8, h384, hlow⟩ := maybe_transport_128_256 v7 full hlt7
  have h8_v4 : (v3 ||| 8) &&& 8 = 8 := by
    apply Nat.eq_of_testBit_eq; intro i; simp [Nat.testBit_and, Nat.testBit_or]; cases (8 : Nat).testBit i <;> simp
  have h8 : v8 &&& 8 = 8 := by
    rw [hlow 8 (by omega)]; exact hset7 8 (hset6 8 (hset5 8 h8_v4))
  have hflags :
      Elixir.Zeroconf.Avahi.Codec.Flags.«publish_flags/1»
        (.cons (.tuple #[.atom "shared", .atom "true"]) opts) = .ok (.integer v8) := by
    change Elixir.Zeroconf.Avahi.Codec.Flags.«publish_flags/1» full = .ok (.integer v8)
    unfold Elixir.Zeroconf.Avahi.Codec.Flags.«publish_flags/1»
    simp only [natCast_0, natCast_1, natCast_2, natCast_4, natCast_16, natCast_32, natCast_64] at hv1 hv2 hv3 hv5 hv6 hv7
    simp [hor, maybe_bit_true_8,
      hb1, hv1, hb2, hv2, hb3, hv3, hb5, hv5, hb6, hv6, hb7, hv7, hwa, hmc, hv8]
  have h384' : ((v8 &&& 384 : Nat) : Int) ≠ 384 := by omega
  simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«publish_flags_shared_sets_allow_multiple:ensures/1»,
    hflags, Elixir.Zeroconf.Avahi.Codec.Flags.«publish_allow_multiple/0»,
    band_nat_8, band_nat_384, h8, h384', natCast_8]

theorem lookup_flags_valid_and_respects_options (opts : Lynx.Term) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«lookup_flags_valid_and_respects_options:ensures/1» opts =
      .ok Lynx.Term.true := by
  simp only [Elixir.Zeroconf.Avahi.CodecLawsTest.«lookup_flags_valid_and_respects_options:ensures/1»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«lookup_flags/1»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«lookup_no_txt/0»,
    Elixir.Zeroconf.Avahi.Codec.Flags.«lookup_no_address/0»,
    opt_true_cons_same_true,
    opt_true_cons_diff "no_txt" "use_wide_area" _ _ rfl,
    opt_true_cons_diff "no_txt" "use_multicast" _ _ rfl,
    opt_true_cons_diff "no_txt" "no_address" _ _ rfl,
    opt_true_cons_diff "no_address" "use_wide_area" _ _ rfl,
    opt_true_cons_diff "no_address" "use_multicast" _ _ rfl,
    opt_true_cons_diff "no_address" "no_txt" _ _ rfl]
  rcases opt_true_is_bool opts (.atom "use_wide_area") with h1 | h1 <;>
    rcases opt_true_is_bool opts (.atom "use_multicast") with h2 | h2 <;>
    rcases opt_true_is_bool opts (.atom "no_txt") with h3 | h3 <;>
    rcases opt_true_is_bool opts (.atom "no_address") with h4 | h4 <;>
    (simp only [h1, h2, h3, h4, bind, Except.bind]; rfl)

theorem interface_index_roundtrip (index : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.CodecLawsTest.«interface_index_roundtrip:requires/1» index =
        .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«interface_index_roundtrip:ensures/1» index =
      .ok Lynx.Term.true := by
  cases index <;>
    simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«interface_index_roundtrip:requires/1»] at requires
  rename_i n
  by_cases h0 : n = 0
  · subst h0
    simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«interface_index_roundtrip:ensures/1»,
      Elixir.Zeroconf.Avahi.Codec.Flags.«interface_from_index/1»,
      Elixir.Zeroconf.Avahi.Codec.Flags.«index_from_interface/1»]
  · have hpos : (0 : Int) < n := by omega
    have hne : n ≠ -1 := by omega
    simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«interface_index_roundtrip:ensures/1»,
      Elixir.Zeroconf.Avahi.Codec.Flags.«interface_from_index/1»,
      Elixir.Zeroconf.Avahi.Codec.Flags.«index_from_interface/1»,
      h0, hpos, hne, requires]

theorem family_proto_roundtrip (family : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.CodecLawsTest.«family_proto_roundtrip:requires/1» family =
        .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«family_proto_roundtrip:ensures/1» family =
      .ok Lynx.Term.true := by
  cases family <;>
    simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«family_proto_roundtrip:requires/1»] at requires
  rename_i s
  by_cases h1 : s = "inet"
  · subst h1; rfl
  · by_cases h2 : s = "inet6"
    · subst h2; rfl
    · have h3 := requires h1 h2; subst h3; rfl

theorem entry_group_state_roundtrip (state : Lynx.Term)
    (requires :
      Elixir.Zeroconf.Avahi.CodecLawsTest.«entry_group_state_roundtrip:requires/1» state =
        .ok Lynx.Term.true) :
    Elixir.Zeroconf.Avahi.CodecLawsTest.«entry_group_state_roundtrip:ensures/1» state =
      .ok Lynx.Term.true := by
  cases state <;>
    simp [Elixir.Zeroconf.Avahi.CodecLawsTest.«entry_group_state_roundtrip:requires/1»] at requires
  rename_i s
  by_cases h1 : s = "uncommitted"
  · subst h1; rfl
  · by_cases h2 : s = "registering"
    · subst h2; rfl
    · by_cases h3 : s = "established"
      · subst h3; rfl
      · by_cases h4 : s = "collision"
        · subst h4; rfl
        · have h5 := requires h1 h2 h3 h4; subst h5; rfl

end FlagsProofs
