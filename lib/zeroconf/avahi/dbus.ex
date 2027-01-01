defmodule Zeroconf.Avahi.DBus do
  @moduledoc """
  Behaviour seam wrapping System D-Bus transport operations for injection into
  Layer 2 (`Zeroconf.Avahi.Server`).
  """

  # Covers only the `Zeroconf.Avahi.DBus` behaviour seam. Concrete Layer 3
  # adapters (`Zeroconf.Avahi.DBus.Rebus`) declare their own `top_level?: true`
  # boundary so they remain outside this lower behaviour boundary.
  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec, Zeroconf.Avahi.Machine],
    exports: []
end
