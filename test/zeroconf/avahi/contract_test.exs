Code.require_file("../../contract/loader.exs", __DIR__)

defmodule Zeroconf.Avahi.ContractTest do
  use ExUnit.Case, async: true

  use Zeroconf.Contract.FakeSuite, fixture: Zeroconf.Avahi.Contract.FakeFixture
end
