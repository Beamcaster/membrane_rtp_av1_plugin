defmodule Membrane.RTP.AV1.Depayloader.LossPropertyTest do
  @moduledoc """
  Checks what the depayloader outputs when one packet of a stream never arrives.

  Only complete temporal units may be output: no OBU joined from fragments
  with a gap between them, and no unit that lacks some of its OBUs.

  The first packet of a stream is never the lost one. Nothing tells a receiver
  that a packet came before the first one it sees.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators, Packetizer}

  @moduletag :capture_log

  @sequence_header %{type: 1, extension: nil, has_size?: false, payload: <<0, 0, 0, 0, 0>>}
  @key_frame %{type: 6, extension: nil, has_size?: false, payload: <<10, 11, 12>>}
  @inter_frame %{type: 6, extension: nil, has_size?: false, payload: <<1, 2, 3>>}

  setup do
    Logger.put_process_level(self(), :error)
  end

  describe "a lost middle fragment" do
    test "keeps its temporal unit from being output" do
      inter_frame = %{
        type: 6,
        extension: nil,
        has_size?: false,
        payload: <<1, 2, 3, 4, 5, 6, 7, 8>>
      }

      [first, _lost_middle, last] =
        [
          %{
            fragments: Packetizer.fragment(Packetizer.serialize_obu(inter_frame), [3, 6]),
            new_packet_after?: true
          }
        ]
        |> Packetizer.group()
        |> Packetizer.build(timestamp: 3000, first_sequence_number: 1)

      received = key_frame_packets(timestamp: 0, first_sequence_number: 0) ++ [first, last]

      assert Enum.map(received, & &1.sequence_number) == [0, 1, 3]
      assert Enum.map([first, last], & &1.payload) == [<<0x50, 0x30, 1, 2>>, <<0x90, 6, 7, 8>>]

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [key_frame_output()]
      assert :packet_loss in result.loss_signals
      assert result.state.waiting_for_keyframe
    end
  end

  describe "a lost packet that held whole OBUs" do
    test "keeps its temporal unit from being output" do
      frame_header = %{type: 3, extension: nil, has_size?: false, payload: <<7>>}
      first_tile_group = %{type: 4, extension: nil, has_size?: false, payload: <<1, 2, 3>>}
      second_tile_group = %{type: 4, extension: nil, has_size?: false, payload: <<4, 5, 6>>}

      [first, _lost_tile_group, last] =
        [frame_header, first_tile_group, second_tile_group]
        |> Enum.map(&%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: true})
        |> Packetizer.group()
        |> Packetizer.build(timestamp: 3000, first_sequence_number: 1)

      received = key_frame_packets(timestamp: 0, first_sequence_number: 0) ++ [first, last]

      assert Enum.map(received, & &1.sequence_number) == [0, 1, 3]
      assert Enum.map([first, last], & &1.payload) == [<<0x10, 0x18, 7>>, <<0x10, 0x20, 4, 5, 6>>]

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [key_frame_output()]
      assert :packet_loss in result.loss_signals
      assert result.state.waiting_for_keyframe
    end
  end

  describe "a temporal unit that follows a gap" do
    test "is output when its first packet has N=1" do
      inter_frame = %{type: 6, extension: nil, has_size?: false, payload: <<1, 2, 3>>}

      [inter_first, _lost_last] =
        [
          %{
            fragments: Packetizer.fragment(Packetizer.serialize_obu(inter_frame), [2]),
            new_packet_after?: true
          }
        ]
        |> Packetizer.group()
        |> Packetizer.build(timestamp: 3000, first_sequence_number: 1)

      received =
        key_frame_packets(timestamp: 0, first_sequence_number: 0) ++
          [inter_first] ++ key_frame_packets(timestamp: 6000, first_sequence_number: 3)

      assert Enum.map(received, & &1.sequence_number) == [0, 1, 3]

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [key_frame_output(), key_frame_output()]
      assert :packet_loss in result.loss_signals
      assert result.state.keyframe_established
    end

    property "is dropped when the gap may have taken its first packets" do
      check all(scenario <- Generators.stream_with_one_loss(), max_runs: 500) do
        result = DepayloaderRunner.run(scenario.received)

        assert result.payloads == Enum.map(units_untouched_by_loss(scenario), & &1.expected)
      end
    end
  end

  describe "keyframe requests after a loss" do
    test "one request is sent at once and is not repeated for the inter frames that follow" do
      received =
        key_frame_packets(timestamp: 0, first_sequence_number: 0) ++
          inter_frame_packets(timestamp: 3000, first_sequence_number: 2) ++
          inter_frame_packets(timestamp: 6000, first_sequence_number: 3) ++
          inter_frame_packets(timestamp: 9000, first_sequence_number: 4)

      result = run_from_start(received)

      assert result.payloads == [key_frame_output()]
      assert keyframe_requests(result) == 1
    end

    test "every outage gets its own request" do
      received =
        key_frame_packets(timestamp: 0, first_sequence_number: 0) ++
          inter_frame_packets(timestamp: 3000, first_sequence_number: 2) ++
          key_frame_packets(timestamp: 6000, first_sequence_number: 3) ++
          inter_frame_packets(timestamp: 9000, first_sequence_number: 5)

      result = run_from_start(received)

      assert result.payloads == [key_frame_output(), key_frame_output()]
      assert keyframe_requests(result) == 2
    end

    test "none is sent when the packet after the gap starts a keyframe" do
      received =
        key_frame_packets(timestamp: 0, first_sequence_number: 0) ++
          key_frame_packets(timestamp: 3000, first_sequence_number: 2)

      result = run_from_start(received)

      assert result.payloads == [key_frame_output(), key_frame_output()]
      assert keyframe_requests(result) == 0
    end
  end

  describe "a stream joined in the middle" do
    test "gets one keyframe request and then the stream format with the dimensions" do
      received =
        inter_frame_packets(timestamp: 0, first_sequence_number: 0) ++
          inter_frame_packets(timestamp: 3000, first_sequence_number: 1) ++
          key_frame_packets(timestamp: 6000, first_sequence_number: 2)

      result =
        DepayloaderRunner.run(received,
          require_sequence_header: true,
          stream_format_sent: false,
          waiting_for_keyframe: false
        )

      assert result.payloads == [key_frame_output()]
      assert keyframe_requests(result) == 1

      assert [%Membrane.AV1{width: width, height: height}] =
               for({:stream_format, {:output, format}} <- result.actions, do: format)

      assert is_integer(width) and is_integer(height)
    end
  end

  describe "a sequence number that jumps far back" do
    test "is followed as a restarted sequence" do
      received =
        key_frame_packets(timestamp: 0, first_sequence_number: 5000) ++
          key_frame_packets(timestamp: 3000, first_sequence_number: 10)

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [key_frame_output(), key_frame_output()]
      assert result.state.last_sequence_number == 10
    end
  end

  describe "a padding packet" do
    test "takes a sequence number without counting as a loss" do
      [first, last] =
        [@sequence_header, @key_frame]
        |> Enum.map(&%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: true})
        |> Packetizer.group()
        |> Packetizer.build(n: 1, first_sequence_number: 0)

      padding = %{first | payload: <<>>, sequence_number: 1}
      received = [first, padding, %{last | sequence_number: 2}]

      result = DepayloaderRunner.run(received, require_sequence_header: true)

      assert result.payloads == [key_frame_output()]
      assert result.loss_signals == []
    end
  end

  defp key_frame_packets(build_opts) do
    [@sequence_header, @key_frame]
    |> Enum.map(&%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: false})
    |> Packetizer.group()
    |> Packetizer.build([n: 1] ++ build_opts)
  end

  defp inter_frame_packets(build_opts) do
    [%{fragments: [Packetizer.serialize_obu(@inter_frame)], new_packet_after?: false}]
    |> Packetizer.group()
    |> Packetizer.build(build_opts)
  end

  defp run_from_start(packets), do: DepayloaderRunner.run(packets, require_sequence_header: true)

  defp keyframe_requests(result) do
    Enum.count(result.actions, &match?({:event, {:input, %Membrane.KeyframeRequestEvent{}}}, &1))
  end

  defp key_frame_output, do: Packetizer.expected_temporal_unit([@sequence_header, @key_frame])

  # The unit of the lost packet cannot be completed. When its last packet is
  # the lost one, the next packet to arrive belongs to the following unit,
  # which may have lost packets too as far as a receiver can tell.
  defp units_untouched_by_loss(%{units: units, lost: lost}) do
    damaged = Enum.find_index(units, &(lost in &1.packets))
    dropped = if lost.marker, do: [damaged, damaged + 1], else: [damaged]

    units
    |> Enum.with_index()
    |> Enum.reject(fn {_unit, index} -> index in dropped end)
    |> Enum.map(fn {unit, _index} -> unit end)
  end
end
