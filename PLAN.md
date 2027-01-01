# Zeroconf.Avahi — Implementation Plan

Phased roadmap for **`zeroconf_avahi`**, implementing `Zeroconf.Backend` over
Linux System D-Bus (`org.freedesktop.Avahi.Server2`) using `rebus`.

---

## Phase 0 — Repository & Design Baseline (Complete)

- [x] Initialize bare repository + `main` worktree layout and public GitHub
      upstream (`ausimian/zeroconf_avahi`).
- [x] Document contributor rules (`AGENTS.md`), Lynx verification plan
      (`LYNX_PROOF_PLAN.md`), and roadmap (`PLAN.md`).

---

## Phase 1 — Mix Project Scaffold (Complete)

- [x] Create the Mix project following Cordial conventions:
  - `mix.exs` depending on `{:zeroconf, github: "ausimian/zeroconf"}` (during
    pre-0.1 development, switching to `{:zeroconf, "~> 0.1"}` upon initial
    publish) and `{:rebus, "~> 0.4"}`.
  - `precommit`, `test.laws`, `laws.ide`, `preferred_envs`, `boundary`, `lynx`,
    `credo --strict`, `dialyxir`, and `ex_doc`.
  - `.formatter.exs`, `.credo.exs`, and `laws/test_helper.exs`.
- [x] Do not create `RELEASE.md` until after the initial release.

---

## Phase 2 — Layer 1 (Flags, D-Bus Codecs & `EntryGroup` Machine) (Complete)

- [x] `Zeroconf.Avahi.Codec.Flags` — `AVAHI_PUBLISH_*`, `AVAHI_LOOKUP_*`,
      `AVAHI_PROTO_*`, `AVAHI_IF_UNSPEC`.
- [x] `Zeroconf.Avahi.Codec.Messages` — builders/parsers for
      `org.freedesktop.Avahi.Server2` (`EntryGroupNew`, `*Prepare`,
      `GetAlternativeServiceName`, `ResolveAddress`), `EntryGroup` (`AddService`,
      `AddServiceSubtype`, `UpdateServiceTxt`, `AddAddress` with
      `AVAHI_PUBLISH_NO_REVERSE`, `AddRecord`, `Commit`, `Reset`, `Free`,
      `StateChanged`), and browsers/resolvers (`Start`, `Free`, `ItemNew`,
      `ItemRemove`, `AllForNow`, `Found`, `Failure`).
- [x] `Zeroconf.Avahi.Machine.EntryGroup` — pure state machine covering
      registration, `auto_rename: false` collision errors, bounded
      `auto_rename: true` retries, in-place TXT/record updates, and cancellation.
- [x] ExUnit tests + Lynx `pure` laws (`codec_laws_test.exs`,
      `entry_group_laws_test.exs`).

---

## Phase 3 — Layer 2 & Layer 3 (`Server`, `Rebus` Adapter & Backend Facade) (Complete)

- [x] `Zeroconf.Avahi.DBus` behaviour seam + `Zeroconf.Avahi.DBus.Rebus` adapter
      connecting to `:system` bus via `Rebus`.
- [x] `Zeroconf.Avahi.Server` coordinating `Server2` `*Prepare` → match rule →
      `Start()`, one `EntryGroup` per independent registration, and address
      streaming for `watch_host` / `resolve_service_meta`.
- [x] `Zeroconf.Avahi` implementing `@behaviour Zeroconf.Backend`.
- [x] Unit tests with fake D-Bus transport + Lynx `server_law` suite
      (`server_laws_test.exs`, `layer_dependencies_laws_test.exs`).

---

## Phase 4 — Live Linux Integration Tests & CI (Complete)

- [x] Integration tests tagged `:avahi` running against a real `avahi-daemon` on
      Linux (publishing services, TXT updates, `.local` host aliases with
      `AVAHI_PUBLISH_NO_REVERSE`, collision vs `auto_rename: true`, browsing,
      resolving to `:inet.ip_address()` tuples, and reverse lookup).
- [x] GitHub Actions workflow: `mix precommit` on Ubuntu and macOS (verifying
      macOS compilation without NIFs), `dialyzer` + `docs --warnings-as-errors`,
      live `avahi-daemon` integration tests on Ubuntu, and `mix test.laws` in
      `MIX_ENV=laws`.
