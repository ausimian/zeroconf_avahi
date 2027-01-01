# Zeroconf.Avahi — Architecture & Lynx Verification Plan

Architecture and formal verification plan for **`zeroconf_avahi`**, the Linux
Avahi D-Bus backend for [`zeroconf`](https://github.com/ausimian/zeroconf),
following Cordial's conventions: strictly acyclic layers enforced by
`boundary`, a dedicated `:laws` Mix environment, and Lean 4 formal proofs via
**Lynx** (`~> 0.3.0`, Lean `leanprover/lean4:v4.36.0`).

---

## 1. Layered Module Layout

Dependencies flow strictly downward (`Codec / Machine` → `Server` → `DBus`):

```text
lib/zeroconf/
├── avahi.ex                  # Layer 3: @behaviour Zeroconf.Backend facade
└── avahi/
    ├── codec/                # Layer 1: Pure D-Bus argument & flag codecs (Lynx `law`)
    │   ├── flags.ex          # AVAHI_PUBLISH_*, AVAHI_LOOKUP_*, AVAHI_PROTO_*
    │   └── messages.ex       # Method call builders & signal parsers for Server2 / EntryGroup / Browsers / Resolvers
    │
    ├── machine/              # Layer 1: Pure Sans-I/O state machines (Lynx `law`)
    │   └── entry_group.ex    # UNCOMMITTED -> REGISTERING -> ESTABLISHED / COLLISION -> bounded auto_rename retry
    │
    ├── dbus.ex               # Behaviour seam wrapping Rebus (injected via `dynamic` in Lynx laws)
    │
    ├── server.ex             # Layer 2: GenServer coordinating Server2 Prepare/Start, EntryGroups & signals (Lynx `server_law`)
    │
    └── dbus/                 # Layer 3: Thin Rebus transport adapter (ExUnit / Linux integration tests)
        └── rebus.ex          # Rebus.connect(:system) + D-Bus signal subscriptions
```

---

## 2. Lynx Verification Targets (`laws/`)

- **`laws/codec_laws_test.exs` (`pure`)**:
  - Publish/lookup flag encoding (including ensuring `register_alias` always
    sets `AVAHI_PUBLISH_NO_REVERSE`, and `shared: true` sets
    `AVAHI_PUBLISH_ALLOW_MULTIPLE`).
  - Signal payload decoding totality: malformed or unexpected D-Bus signal
    bodies never crash the parser.
- **`laws/entry_group_laws_test.exs` (`pure`)**:
  - Never emits `AddService` / `AddAddress` / `AddRecord` on a committed
    `EntryGroup` without first resetting it.
  - With `auto_rename: false`, `COLLISION` transitions immediately to
    `{:error, :collision}` and emits `Free`.
  - With `auto_rename: true`, `COLLISION` emits `Reset` →
    `GetAlternativeServiceName` → re-add → `Commit`, and terminates cleanly
    under a bounded retry cap on persistent collisions.
  - Cancellation during `REGISTERING` or mid-collision-retry transitions
    cleanly to `:freed` with no further D-Bus mutations.
- **`laws/server_laws_test.exs` (`server_law`)**:
  - `org.freedesktop.Avahi.Server2` `*Prepare` → attach signal match →
    `Start()` ordering guarantees no dropped initial signals and clean `Free()`
    on cancellation or D-Bus disconnect.
- **`laws/layer_dependencies_laws_test.exs`**: Enforces acyclic `boundary`
  rules.

---

## 3. Mix Tooling Conventions

- `mix precommit` (`:test`): `compile --warnings-as-errors`,
  `format --check-formatted`, `credo --strict`, `test`.
- `mix test.laws` / `mix laws.ide` (`:laws`): runs Lynx law suites separately
  from ExUnit.
- `lynx` is `only: :laws`; `boundary` is `only: [:test, :laws], runtime: false`.
