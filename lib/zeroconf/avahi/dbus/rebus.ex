defmodule Zeroconf.Avahi.DBus.Rebus do
  @moduledoc """
  Layer 3 `Zeroconf.Avahi.DBus` transport adapter over `Rebus` on the Linux
  System D-Bus.
  """

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec, Zeroconf.Avahi.DBus],
    exports: []
end
