defmodule Membrane.RTP.AV1.Depayloader.LossPropertyTest do
  @moduledoc """
  Checks what the depayloader outputs when one packet of a stream never arrives.

  Two requirements are checked. Every OBU in the output must be one of the
  OBUs that were sent, so fragments with a gap between them must not be joined.
  And a temporal unit must not be output when a packet with some of its OBUs
  was lost.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators, PacketShapes, Packetizer}

  @moduletag :capture_log

  setup do
    Logger.put_process_level(self(), :error)
  end

  describe "one lost packet that is not a middle fragment" do
    property "never yields an OBU that was not sent" do
      check all(
              scenario <-
                Generators.stream_with_one_loss(
                  every_packet: &PacketShapes.plain?/1,
                  lose: &(not PacketShapes.middle_fragment?(&1))
                ),
              max_runs: 500
            ) do
        result = DepayloaderRunner.run(scenario.received)

        assert with_unsent_obus(result.payloads, scenario.units) == []
      end
    end
  end

  describe "a lost middle fragment" do
    @describetag :known_bug

    test "yields no temporal unit built from the fragments around the gap" do
      sequence_header = %{type: 1, extension: nil, has_size?: false, payload: <<0, 0, 0, 0, 0>>}
      key_frame = %{type: 6, extension: nil, has_size?: false, payload: <<10, 11, 12>>}

      inter_frame = %{
        type: 6,
        extension: nil,
        has_size?: false,
        payload: <<1, 2, 3, 4, 5, 6, 7, 8>>
      }

      key_frame_packets =
        [sequence_header, key_frame]
        |> Enum.map(&%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: false})
        |> Packetizer.group()
        |> Packetizer.build(n: 1, timestamp: 0, first_sequence_number: 0)

      [first, _lost_middle, last] =
        [
          %{
            fragments: Packetizer.fragment(Packetizer.serialize_obu(inter_frame), [3, 6]),
            new_packet_after?: true
          }
        ]
        |> Packetizer.group()
        |> Packetizer.build(timestamp: 3000, first_sequence_number: 1)

      received = key_frame_packets ++ [first, last]

      assert Enum.map(received, & &1.sequence_number) == [0, 1, 3]
      assert Enum.map([first, last], & &1.payload) == [<<0x50, 0x30, 1, 2>>, <<0x90, 6, 7, 8>>]

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [Packetizer.expected_temporal_unit([sequence_header, key_frame])]
    end

    property "never yields an OBU that was not sent" do
      check all(
              scenario <-
                Generators.stream_with_one_loss(
                  every_packet: &PacketShapes.plain?/1,
                  lose: &PacketShapes.middle_fragment?/1
                ),
              max_runs: 500
            ) do
        result = DepayloaderRunner.run(scenario.received)

        assert with_unsent_obus(result.payloads, scenario.units) == []
      end
    end
  end

  describe "a lost packet that held whole OBUs" do
    @describetag :known_bug

    test "keeps its temporal unit from being output" do
      sequence_header = %{type: 1, extension: nil, has_size?: false, payload: <<0, 0, 0, 0, 0>>}
      key_frame = %{type: 6, extension: nil, has_size?: false, payload: <<10, 11, 12>>}
      frame_header = %{type: 3, extension: nil, has_size?: false, payload: <<7>>}
      first_tile_group = %{type: 4, extension: nil, has_size?: false, payload: <<1, 2, 3>>}
      second_tile_group = %{type: 4, extension: nil, has_size?: false, payload: <<4, 5, 6>>}

      key_frame_packets =
        [sequence_header, key_frame]
        |> Enum.map(&%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: false})
        |> Packetizer.group()
        |> Packetizer.build(n: 1, timestamp: 0, first_sequence_number: 0)

      [first, _lost_tile_group, last] =
        [frame_header, first_tile_group, second_tile_group]
        |> Enum.map(&%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: true})
        |> Packetizer.group()
        |> Packetizer.build(timestamp: 3000, first_sequence_number: 1)

      received = key_frame_packets ++ [first, last]

      assert Enum.map(received, & &1.sequence_number) == [0, 1, 3]
      assert Enum.map([first, last], & &1.payload) == [<<0x10, 0x18, 7>>, <<0x10, 0x20, 4, 5, 6>>]

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [Packetizer.expected_temporal_unit([sequence_header, key_frame])]
    end

    property "keeps its temporal unit from being output" do
      check all(
              scenario <-
                Generators.stream_with_one_loss(
                  every_packet: &PacketShapes.plain?/1,
                  lose: &PacketShapes.whole_obus_only?/1
                ),
              max_runs: 500
            ) do
        result = DepayloaderRunner.run(scenario.received)

        assert result.payloads -- Enum.map(scenario.units, & &1.expected) == []
      end
    end
  end

  describe "any one lost packet" do
    @tag :known_bug
    property "never yields an OBU that was not sent" do
      check all(
              scenario <- Generators.stream_with_one_loss(every_packet: &PacketShapes.plain?/1),
              max_runs: 500
            ) do
        result = DepayloaderRunner.run(scenario.received)

        assert with_unsent_obus(result.payloads, scenario.units) == []
      end
    end
  end

  defp with_unsent_obus(payloads, units) do
    acceptable =
      for unit <- units, obus <- subsequences(unit.obus), into: MapSet.new() do
        Packetizer.expected_temporal_unit(obus)
      end

    Enum.reject(payloads, &MapSet.member?(acceptable, &1))
  end

  defp subsequences(list) do
    Enum.reduce(list, [[]], fn item, acc -> acc ++ Enum.map(acc, &(&1 ++ [item])) end)
  end
end
