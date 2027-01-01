defmodule Zeroconf.Avahi.Server do
  @moduledoc """
  Layer 2 OTP `GenServer` coordinating Avahi `Server2` `Prepare`/`Start`
  lifecycle, `EntryGroup` registrations, and D-Bus signals.
  """

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec, Zeroconf.Avahi.Machine, Zeroconf.Avahi.DBus],
    exports: :all
end
