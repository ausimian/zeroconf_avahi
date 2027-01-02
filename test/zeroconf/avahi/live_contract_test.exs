Code.require_file("../../contract/loader.exs", __DIR__)

defmodule Zeroconf.Avahi.LiveContractTest do
  use ExUnit.Case, async: false

  @moduletag :avahi

  use Zeroconf.Contract.LiveSuite, fixture: Zeroconf.Avahi.Contract.LiveFixture
end
