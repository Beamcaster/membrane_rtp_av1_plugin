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

  describe "a first fragment in a packet that gives W as the element count" do
    property "follows the whole OBUs before it and is completed by later packets" do
      check all(
              unit <- Generators.obus_then_fragmented_obu(length_prefix_first: false),
              max_runs: 500
            ) do
        assert DepayloaderRunner.run(unit.packets).payloads == [unit.expected]
      end
    end
  end

  # RFC 9628 section 4.4: with W=0 every OBU element has a length field, also
  # a last element that is a fragment continued in the next packet (Y=1).
  describe "a first fragment in a W=0 packet" do
    @describetag :known_bug

    test "is joined with its continuation" do
      frame = %{type: 6, extension: nil, has_size?: false, payload: <<1, 2, 3, 4>>}

      packets =
        [
          %{
            fragments: Packetizer.fragment(Packetizer.serialize_obu(frame), [3]),
            new_packet_after?: true
          }
        ]
        |> Packetizer.group()
        |> Packetizer.build(length_prefix_all: [true, false])

      assert Enum.map(packets, & &1.payload) == [<<0x40, 3, 0x30, 1, 2>>, <<0x90, 3, 4>>]

      assert DepayloaderRunner.run(packets).payloads == [<<0x12, 0x00, 0x32, 4, 1, 2, 3, 4>>]
    end

    property "is joined with its continuation, whatever precedes it in the packet" do
      check all(unit <- Generators.obus_then_fragmented_obu(), max_runs: 500) do
        assert DepayloaderRunner.run(unit.packets).payloads == [unit.expected]
      end
    end
  end

  describe "any valid packing" do
    @tag :known_bug
    property "yields every temporal unit as it went in" do
      check all(units <- Generators.stream(), max_runs: 500) do
        packets = Enum.flat_map(units, & &1.packets)

        assert DepayloaderRunner.run(packets).payloads == Enum.map(units, & &1.expected)
      end
    end

    property "yields every temporal unit when neither failing packet shape occurs" do
      check all(units <- Generators.stream(every_packet: &handled_shape?/1), max_runs: 500) do
        packets = Enum.flat_map(units, & &1.packets)

        assert DepayloaderRunner.run(packets).payloads == Enum.map(units, & &1.expected)
      end
    end
  end

  defp handled_shape?(packet) do
    not continuation_with_length_or_more_elements?(packet) and
      not length_prefixed_first_fragment?(packet)
  end

  defp continuation_with_length_or_more_elements?(packet), do: packet.z == 1 and packet.w != 1

  defp length_prefixed_first_fragment?(packet) do
    packet.z == 0 and packet.y == 1 and packet.w == 0
  end
end
