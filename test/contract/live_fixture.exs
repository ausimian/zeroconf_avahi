defmodule Zeroconf.Avahi.Contract.LiveFixture do
  @moduledoc """
  `Zeroconf.Contract.LiveFixture` adapter for executing the shared live-daemon
  contract suite against `avahi-daemon` on Linux.
  """

  @behaviour Zeroconf.Contract.LiveFixture

  alias Zeroconf.Contract.Helpers

  @impl Zeroconf.Contract.LiveFixture
  def backend, do: Zeroconf.Avahi

  @impl Zeroconf.Contract.LiveFixture
  def expected_os, do: {:unix, :linux}

  @impl Zeroconf.Contract.LiveFixture
  def capabilities do
    %{
      reconfirm_record: false,
      # Phase 1 baseline: Avahi reverses TXT entries over D-Bus until A13 lands.
      exact_txt_order: false,
      strip_avahi_cookie_txt: true
    }
  end

  @impl Zeroconf.Contract.LiveFixture
  def platform_exceptions do
    %{
      reconfirm_record:
        "Avahi D-Bus API does not expose cache reconfirmation; returns {:error, %Zeroconf.Error{reason: :unsupported}}.",
      exact_txt_order:
        "Temporary Phase 1 exception until A13 preserves exact TXT order across Avahi D-Bus."
    }
  end

  @impl Zeroconf.Contract.LiveFixture
  def start_server(opts) do
    Zeroconf.start_link(Keyword.put_new(opts, :backend, Zeroconf.Avahi))
  end

  @impl Zeroconf.Contract.LiveFixture
  def stop_server(zc), do: Helpers.stop_safely(zc)
end
