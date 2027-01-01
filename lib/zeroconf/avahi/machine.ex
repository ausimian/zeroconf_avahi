defmodule Zeroconf.Avahi.Machine do
  @moduledoc """
  Layer 1 pure Sans-I/O Avahi state machines (`EntryGroup`).
  """

  use Zeroconf.Avahi.Boundary,
    top_level?: true,
    deps: [Zeroconf.Avahi.Codec],
    exports: :all
end
