defmodule Membrane.RTP.AV1.Depayloader.ReassemblyPropertyTest do
  @moduledoc """
  Checks the depayloader against the reference packetizer: for any valid
  packing of a temporal unit, the output must be that temporal unit.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators, Packetizer}

  @moduletag :capture_log

  setup do
    Logger.put_process_level(self(), :warning)
  end

  describe "without fragmentation" do
    property "every temporal unit comes out as it went in" do
      check all(units <- Generators.stream(fragmentation: :none), max_runs: 500) do
        packets = Enum.flat_map(units, & &1.packets)

        assert DepayloaderRunner.run(packets).payloads == Enum.map(units, & &1.expected)
      end
    end
  end

  describe "an OBU fragmented over packets that carry nothing else" do
    property "comes out whole" do
      check all(
              unit <-
                Generators.fragmented_obu_then_obus(followers: 0..0, length_prefix_last: :never),
              max_runs: 500
            ) do
        assert DepayloaderRunner.run(unit.packets).payloads == [unit.expected]
      end
    end
  end

  # RFC 9628 section 4.4: Z describes the first OBU element only, and W gives
  # the number of OBU elements in the packet.
  describe "a Z=1 packet with a length field or further OBU elements" do
    @describetag :known_bug

    test "the end of one OBU and the OBU after it come out as two OBUs" do
      frame = %{type: 6, extension: nil, has_size?: false, payload: <<1, 2, 3, 4>>}
      frame_header = %{type: 3, extension: nil, has_size?: false, payload: <<9>>}

      packets =
        [
          %{
            fragments: Packetizer.fragment(Packetizer.serialize_obu(frame), [3]),
            new_packet_after?: false
          },
          %{fragments: [Packetizer.serialize_obu(frame_header)], new_packet_after?: true}
        ]
        |> Packetizer.group()
        |> Packetizer.build()

      assert Enum.map(packets, & &1.payload) == [
               <<0x50, 0x30, 1, 2>>,
               <<0xA0, 2, 3, 4, 0x18, 9>>
             ]

      assert DepayloaderRunner.run(packets).payloads == [
               <<0x12, 0x00, 0x32, 4, 1, 2, 3, 4, 0x1A, 1, 9>>
             ]
    end

    property "every OBU element of the packet comes out as its own OBU" do
      check all(unit <- Generators.fragmented_obu_then_obus(), max_runs: 500) do
        assert DepayloaderRunner.run(unit.packets).payloads == [unit.expected]
      end
    end

    property "a length field before the only element is not part of the OBU" do
      check all(
              unit <- Generators.fragmented_obu_then_obus(followers: 0..0),
              Enum.any?(unit.packets, &(&1.z == 1 and &1.w == 0)),
              max_runs: 500
            ) do
        assert DepayloaderRunner.run(unit.packets).payloads == [unit.expected]
      end
    end
  end
end
