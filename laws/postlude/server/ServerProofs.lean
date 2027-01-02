module

public import Lynx
public import Lynx.Runner.Elab
public import Erlang.program
public import Elixir.Zeroconf.Avahi.Server
public import Elixir.Zeroconf.Avahi.ServerLawsTest

@[expose] public section

namespace ServerProofs

section Tactic
open Lean Elab Tactic

/-- Reusable tactic proof for `Zeroconf.Avahi.Server` bounded `server_law`
checks at call depth 24, falling back to `lynx_counterexample` on failure. -/
elab "avahi_server_check" : tactic => do
  let depthId := Lean.mkIdent `depth
  evalTactic (← `(tactic|
    first | lynx_check ($depthId:ident := 24) | lynx_counterexample ($depthId:ident := 24)))

end Tactic

open Lynx

/-- Any pure `Result.ok v` computation terminates immediately with `.ok v`. -/
private theorem concurrent_ok (v : Term) :
    Lynx.concurrent (Result.ok v) (.ok v) := by
  refine Lynx.concurrent_of_invariant (Result.ok v)
    (fun cfg => ∃ elapsed, cfg = Concurrent.Config.start {} (Result.ok v) elapsed)
    (fun elapsed => ⟨elapsed, rfl⟩)
    (fun first event next hinv hstep => by
      rcases hinv with ⟨elapsed, rfl⟩
      cases hstep)
    (fun config result hinv hterm => by
      rcases hinv with ⟨elapsed, rfl⟩
      cases hterm
      rfl)

def serverStruct
    (dbus conn sink connected? handles by_match_ref handle_order : Term) : Term :=
  .map [
    (.atom "__struct__", .atom "Elixir.Zeroconf.Avahi.Server"),
    (.atom "by_path", .map []),
    (.atom "by_token", .map []),
    (.atom "call_timeout", .integer 5000),
    (.atom "max_retries", .integer 5),
    (.atom "name_owner_match", .atom "nil"),
    (.atom "next_id", .integer 1),
    (.atom "pending_call_order", .nil),
    (.atom "pending_calls", .map []),
    (.atom "server_state_match", .atom "nil"),
    (.atom "service_resolver_match", .atom "nil"),
    (.atom "sync_call_monitors", .map []),
    (.atom "dbus", dbus),
    (.atom "conn", conn),
    (.atom "sink", sink),
    (.atom "connected?", connected?),
    (.atom "handles", handles),
    (.atom "by_match_ref", by_match_ref),
    (.atom "handle_order", handle_order)
  ]

theorem handle_call_cancel_unknown_no_mutation
    (dispatcher : Dispatcher)
    (dbus conn sink connected? by_match_ref handle_order caller handle_id : Term)
    (hEntries : List (Term × Term))
    (h_none : Term.mapLookup hEntries handle_id = none) :
    Elixir.Zeroconf.Avahi.Server.«handle_call/3» dispatcher
      (.tuple #[.atom "cancel", handle_id]) caller
      (serverStruct dbus conn sink connected? (.map hEntries) by_match_ref handle_order) =
      Result.ok
        (.tuple #[.atom "reply", .tuple #[.atom "error", .atom "not_found"],
          serverStruct dbus conn sink connected? (.map hEntries) by_match_ref handle_order]) := by
  have h_keys :
      Term.getMapKeys [.atom "handles"]
        (serverStruct dbus conn sink connected? (.map hEntries) by_match_ref handle_order) =
        [.map hEntries] := rfl
  simp only [Elixir.Zeroconf.Avahi.Server.«handle_call/3», h_keys, Erlang.maps.«find/2», h_none,
    Lynx.Result.ofExcept, pure_bind]
  rfl

/-- Proof of the universally quantified Lean-kernel law
`cancel_unknown_handle_returns_not_found_without_mutation`. -/
theorem cancel_unknown_law
    (dbus conn sink connected? handles by_match_ref handle_order caller handle_id : Term)
    (requires :
      Elixir.Zeroconf.Avahi.ServerLawsTest.«cancel_unknown_handle_returns_not_found_without_mutation:requires/9»
          dbus conn sink connected? handles by_match_ref handle_order caller handle_id =
        .ok Term.true) :
    ∃ depth : Nat,
      Lynx.concurrent
        (Lynx.apply
          Elixir.Zeroconf.Avahi.ServerLawsTest.«cancel_unknown_handle_returns_not_found_without_mutation:ensures/9»
          Erlang.program.fun_table depth dbus conn sink connected? handles by_match_ref
          handle_order caller handle_id)
        (.ok Term.true) := by
  cases handles with
  | map hEntries =>
    have h_none : Term.mapLookup hEntries handle_id = none := by
      cases h_lk : Term.mapLookup hEntries handle_id with
      | none => rfl
      | some v =>
        simp [Elixir.Zeroconf.Avahi.ServerLawsTest.«cancel_unknown_handle_returns_not_found_without_mutation:requires/9»,
          Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2»,
          Erlang.erlang.«not/1», h_lk, Term.true, Term.false] at requires
    refine ⟨1, ?_⟩
    have h_ens :
        Lynx.apply
          Elixir.Zeroconf.Avahi.ServerLawsTest.«cancel_unknown_handle_returns_not_found_without_mutation:ensures/9»
          Erlang.program.fun_table 1 dbus conn sink connected? (.map hEntries) by_match_ref
          handle_order caller handle_id =
          Result.ok Term.true := by
      simp only [Lynx.apply,
        Elixir.Zeroconf.Avahi.ServerLawsTest.«cancel_unknown_handle_returns_not_found_without_mutation:ensures/9»,
        pure_bind]
      change
        (do
          let v ← Elixir.Zeroconf.Avahi.Server.«handle_call/3» _
            (.tuple #[.atom "cancel", handle_id]) caller
            (serverStruct dbus conn sink connected? (.map hEntries) by_match_ref handle_order)
          Result.ofExcept
            (Erlang.erlang.«=:=/2» v
              (.tuple #[.atom "reply", .tuple #[.atom "error", .atom "not_found"],
                serverStruct dbus conn sink connected? (.map hEntries) by_match_ref handle_order]))) =
          Result.ok Term.true
      rw [handle_call_cancel_unknown_no_mutation _ dbus conn sink connected? by_match_ref
        handle_order caller handle_id hEntries h_none]
      simp [Erlang.erlang.«=:=/2», Term.true, Lynx.Result.ofExcept]
    rw [h_ens]
    exact concurrent_ok Term.true
  | _ =>
    simp [Elixir.Zeroconf.Avahi.ServerLawsTest.«cancel_unknown_handle_returns_not_found_without_mutation:requires/9»,
      Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Term.true, Term.false] at requires

theorem handle_call_disconnected_rejects_no_mutation
    (dispatcher : Dispatcher)
    (dbus sink handles by_match_ref handle_order params caller : Term) :
    Elixir.Zeroconf.Avahi.Server.«handle_call/3» dispatcher
      (.tuple #[.atom "browse_services", params]) caller
      (serverStruct dbus (.atom "nil") sink Term.false handles by_match_ref handle_order) =
      Result.ok
        (.tuple #[.atom "reply", .tuple #[.atom "error", .atom "disconnected"],
          serverStruct dbus (.atom "nil") sink Term.false handles by_match_ref handle_order]) := by
  simp only [Elixir.Zeroconf.Avahi.Server.«handle_call/3», serverStruct]
  rfl

/-- Proof of the universally quantified Lean-kernel law
`disconnected_server_rejects_requests_without_mutation`. -/
theorem disconnected_rejects_law
    (dbus sink handles by_match_ref handle_order params caller : Term) :
    ∃ depth : Nat,
      Lynx.concurrent
        (Lynx.apply
          Elixir.Zeroconf.Avahi.ServerLawsTest.«disconnected_server_rejects_requests_without_mutation:ensures/7»
          Erlang.program.fun_table depth dbus sink handles by_match_ref handle_order params
          caller)
        (.ok Term.true) := by
  refine ⟨1, ?_⟩
  have h_ens :
      Lynx.apply
        Elixir.Zeroconf.Avahi.ServerLawsTest.«disconnected_server_rejects_requests_without_mutation:ensures/7»
        Erlang.program.fun_table 1 dbus sink handles by_match_ref handle_order params caller =
        Result.ok Term.true := by
    simp only [Lynx.apply,
      Elixir.Zeroconf.Avahi.ServerLawsTest.«disconnected_server_rejects_requests_without_mutation:ensures/7»,
      pure_bind]
    change
      (do
        let v ← Elixir.Zeroconf.Avahi.Server.«handle_call/3» _
          (.tuple #[.atom "browse_services", params]) caller
          (serverStruct dbus (.atom "nil") sink Term.false handles by_match_ref handle_order)
        Result.ofExcept
          (Erlang.erlang.«=:=/2» v
            (.tuple #[.atom "reply", .tuple #[.atom "error", .atom "disconnected"],
              serverStruct dbus (.atom "nil") sink Term.false handles by_match_ref handle_order]))) =
        Result.ok Term.true
    rw [handle_call_disconnected_rejects_no_mutation _ dbus sink handles by_match_ref handle_order
      params caller]
    simp [Erlang.erlang.«=:=/2», Term.true, Lynx.Result.ofExcept]
  rw [h_ens]
  exact concurrent_ok Term.true

end ServerProofs
