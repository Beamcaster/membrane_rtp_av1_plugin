defmodule Membrane.RTP.AV1.Depayloader.ReassemblyPropertyTest do
  @moduledoc """
  Checks the depayloader against the reference packetizer: for any valid
  packing of a temporal unit, the output must be that temporal unit.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators}

  @moduletag :capture_log

  describe "without fragmentation" do
    property "every temporal unit comes out as it went in" do
      check all(units <- Generators.stream(fragmentation: :none), max_runs: 500) do
        packets = Enum.flat_map(units, & &1.packets)

        assert DepayloaderRunner.run(packets).payloads == Enum.map(units, & &1.expected)
      end
    end
  end
end
