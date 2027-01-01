defmodule Zeroconf.Avahi.Test do
  @moduledoc false

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Avahi,
      Zeroconf.Avahi.Codec,
      Zeroconf.Avahi.Machine,
      Zeroconf.Avahi.DBus,
      Zeroconf.Avahi.Server,
      Zeroconf.Avahi.DBus.Rebus
    ],
    exports: []
end
