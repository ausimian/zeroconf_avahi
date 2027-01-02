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

## Usage

Start `Zeroconf` in your supervision tree (on Linux it auto-selects
`Zeroconf.Avahi`). Public continuous discovery functions (`browse_services/3`,
`browse_service_types/2`, `browse_domains/2`, `watch_record/4`) return lazy
event-payload streams by default, or opt into immediate `{ref, event}` message
delivery with `into: pid`. Both modes accept `timeout: :infinity` (default) or
a finite duration in milliseconds:

```elixir
# Bounded lazy stream (opens the Avahi browser on enumeration and ends normally
# after 3 seconds without a sentinel); pass `subtype:` for portable subtype filtering
Zeroconf.browse_services(zc, "_http._tcp", subtype: "_admin", timeout: 3_000)
|> Enum.to_list()

# Immediate message subscription owned by the `:into` recipient (delivers
# `{^ref, :timeout}` once and frees the Avahi browser on expiry)
{:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 3_000)

receive do
  {^ref, :timeout} -> :done
end
```

Internal daemon batch markers (`:all_for_now` and `:done`) are not emitted on
public continuous discovery handles; finite queries (`resolve_service/3`,
`resolve_host/3`, `resolve_address/3`, and `query_record/4`) retain their
existing bounded resolution semantics. Discovery functions use `:into` to
designate the message recipient and monitored owner (rejecting `:owner`),
whereas publishing functions (`register_service/2`, `register_alias/4`,
`register_record/3`) retain `:owner` for registration ownership.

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
