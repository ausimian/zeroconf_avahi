defmodule Zeroconf.Avahi do
  @moduledoc """
  Linux Avahi D-Bus backend for `Zeroconf`, communicating with `avahi-daemon`
  over System D-Bus (`org.freedesktop.Avahi.Server2`) via `Rebus`.
  """

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Avahi.Codec,
      Zeroconf.Avahi.Machine,
      Zeroconf.Avahi.DBus,
      Zeroconf.Avahi.Server,
      Zeroconf.Avahi.DBus.Rebus
    ],
    exports: :all
end
