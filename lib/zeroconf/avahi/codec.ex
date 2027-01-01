defmodule Zeroconf.Avahi.Codec do
  @moduledoc """
  Layer 1 pure Avahi D-Bus flag and message codecs (`Flags` and `Messages`).
  """

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [],
    exports: :all
end
