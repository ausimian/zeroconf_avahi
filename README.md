# Zeroconf.Avahi (`zeroconf_avahi`)

Linux Avahi D-Bus backend for [`zeroconf`](https://github.com/ausimian/zeroconf),
communicating with `avahi-daemon` over System D-Bus
(`org.freedesktop.Avahi.Server2`) via [`rebus`](https://hex.pm/packages/rebus).
Pure Elixir/OTP with no NIFs required.

## Installation

Add `zeroconf_avahi` alongside `zeroconf`. Cross-platform applications can gate
its runtime inclusion by OS so macOS releases never bundle `zeroconf_avahi` or
`rebus` while keeping a single `mix.lock`:

```elixir
defp deps do
  [
    {:zeroconf, "~> 0.1"},
    {:zeroconf_avahi, "~> 0.1", runtime: match?({:unix, :linux}, :os.type())},
    {:zeroconf_bonjour, "~> 0.1", runtime: match?({:unix, :darwin}, :os.type())}
  ]
end
```

## Documentation

- [Implementation Plan](https://github.com/ausimian/zeroconf_avahi/blob/main/PLAN.md)
  — Phased roadmap for the Avahi D-Bus backend.
- [Lynx Verification Plan](LYNX_PROOF_PLAN.md) — Acyclic layer boundaries and
  Lean 4 formal verification targets via Lynx.
- [Contributor & Agent Instructions](https://github.com/ausimian/zeroconf_avahi/blob/main/AGENTS.md)
  — Workflow, commit attribution, verification commands, and repository
  conventions.
- [Core API Design](https://github.com/ausimian/zeroconf/blob/main/API_DESIGN.md)
  — Public `Zeroconf` API and `Zeroconf.Backend` contract.

## License

MIT — see [LICENSE.md](LICENSE.md).
