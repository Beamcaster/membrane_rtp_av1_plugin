defmodule Membrane.RTP.AV1.TestSupport.PacketizerTest do
  @moduledoc """
  Checks the reference packetizer against bytes worked out by hand from
  RFC 9628 section 4, and checks that generated packings are valid.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators, Packetizer}

  @moduletag :capture_log

  @frame %{type: 6, extension: nil, has_size?: false, payload: <<1, 2, 3, 4>>}
  @frame_header %{type: 3, extension: nil, has_size?: false, payload: <<9>>}

  describe "serialize_obu/1" do
    test "writes the header only when there is no size field" do
      assert Packetizer.serialize_obu(@frame) == <<0x30, 1, 2, 3, 4>>
    end

    test "writes the size field after the header" do
      assert Packetizer.serialize_obu(%{@frame | has_size?: true}) == <<0x32, 4, 1, 2, 3, 4>>
    end

    test "writes the extension byte before the size field" do
      obu = %{type: 3, extension: {1, 2}, has_size?: true, payload: <<9>>}

      assert Packetizer.serialize_obu(obu) == <<0x1E, 0x30, 0x01, 0x09>>
    end
  end

  describe "leb128/1" do
    test "encodes values around the one-byte limit" do
      assert Packetizer.leb128(0) == <<0x00>>
      assert Packetizer.leb128(127) == <<0x7F>>
      assert Packetizer.leb128(128) == <<0x80, 0x01>>
      assert Packetizer.leb128(300) == <<0xAC, 0x02>>
    end
  end

  describe "group/1 and build/2" do
    setup do
      frame = Packetizer.serialize_obu(@frame)
      frame_header = Packetizer.serialize_obu(@frame_header)

      drafts =
        Packetizer.group([
          %{fragments: Packetizer.fragment(frame, [3]), new_packet_after?: false},
          %{fragments: [frame_header], new_packet_after?: true}
        ])

      %{drafts: drafts}
    end

    test "puts the tail of a fragmented OBU and the next OBU in one packet", %{drafts: drafts} do
      assert drafts == [
               %{elements: [<<0x30, 1, 2>>], z: 0, y: 1},
               %{elements: [<<3, 4>>, <<0x18, 9>>], z: 1, y: 0}
             ]
    end

    test "writes W as the element count and leaves the last element without length", %{
      drafts: drafts
    } do
      assert [first, second] = Packetizer.build(drafts)

      assert first.payload == <<0x50, 0x30, 1, 2>>
      assert second.payload == <<0xA0, 2, 3, 4, 0x18, 9>>
    end

    test "writes a length before every element when W=0", %{drafts: drafts} do
      assert [first, second] = Packetizer.build(drafts, length_prefix_all: [true, true])

      assert first.payload == <<0x40, 3, 0x30, 1, 2>>
      assert second.payload == <<0x80, 2, 3, 4, 2, 0x18, 9>>
    end

    test "sets N on the first packet only", %{drafts: drafts} do
      assert [first, second] = Packetizer.build(drafts, n: 1)

      assert first.payload == <<0x58, 0x30, 1, 2>>
      assert second.payload == <<0xA0, 2, 3, 4, 0x18, 9>>
    end

    test "sets the marker on the last packet and wraps sequence numbers", %{drafts: drafts} do
      packets = Packetizer.build(drafts, timestamp: 3000, first_sequence_number: 65_535)

      assert Enum.map(packets, & &1.marker) == [false, true]
      assert Enum.map(packets, & &1.sequence_number) == [65_535, 0]
      assert Enum.map(packets, & &1.timestamp) == [3000, 3000]
    end

    test "falls back to W=0 for more than three elements" do
      obu = Packetizer.serialize_obu(@frame_header)
      entries = List.duplicate(%{fragments: [obu], new_packet_after?: false}, 4)

      assert [packet] = entries |> Packetizer.group() |> Packetizer.build()
      assert packet.payload == <<0x00, 2, 0x18, 9, 2, 0x18, 9, 2, 0x18, 9, 2, 0x18, 9>>
    end
  end

  describe "expected_temporal_unit/1" do
    test "starts with a temporal delimiter and sets the size field of every OBU" do
      assert Packetizer.expected_temporal_unit([@frame, @frame_header]) ==
               <<0x12, 0x00, 0x32, 4, 1, 2, 3, 4, 0x1A, 1, 9>>
    end
  end

  describe "generated packings" do
    property "carry exactly the OBUs they were built from" do
      check all(unit <- Generators.temporal_unit()) do
        parsed = Enum.map(unit.packets, &parse_packet(&1.payload))

        assert reassemble(parsed) == Enum.map(unit.obus, &Packetizer.serialize_obu/1)
      end
    end

    property "keep Z, Y, N and the marker consistent across packets" do
      check all(unit <- Generators.temporal_unit()) do
        parsed = Enum.map(unit.packets, &parse_packet(&1.payload))

        assert hd(parsed).z == 0
        assert List.last(parsed).y == 0

        for [previous, next] <- Enum.chunk_every(parsed, 2, 1, :discard) do
          assert previous.y == next.z
        end

        assert Enum.all?(parsed, &(&1.n == 0))
        assert Enum.all?(parsed, fn packet -> Enum.all?(packet.elements, &(&1 != <<>>)) end)

        {body, [last]} = Enum.split(unit.packets, -1)
        assert last.marker
        refute Enum.any?(body, & &1.marker)
      end
    end

    property "number the packets of a stream without gaps" do
      check all(units <- Generators.stream()) do
        packets = Enum.flat_map(units, & &1.packets)

        for [previous, next] <- Enum.chunk_every(packets, 2, 1, :discard) do
          assert next.sequence_number == rem(previous.sequence_number + 1, 65_536)
          assert next.timestamp >= previous.timestamp
        end

        for unit <- units do
          assert unit.packets |> Enum.map(& &1.timestamp) |> Enum.uniq() |> length() == 1
        end
      end
    end
  end

  describe "DepayloaderRunner.run/2" do
    test "returns the output of the depayloader for one unfragmented packet" do
      obu = Packetizer.serialize_obu(@frame)

      packets =
        [%{fragments: [obu], new_packet_after?: true}]
        |> Packetizer.group()
        |> Packetizer.build()

      assert %{payloads: [payload]} = DepayloaderRunner.run(packets)
      assert payload == Packetizer.expected_temporal_unit([@frame])
    end
  end

  defp parse_packet(<<z::1, y::1, w::2, n::1, 0::3, rest::binary>>) do
    %{z: z, y: y, n: n, elements: parse_elements(rest, w)}
  end

  defp parse_elements(<<>>, 0), do: []
  defp parse_elements(data, 1), do: [data]

  defp parse_elements(data, w) do
    {size, rest} = read_leb128(data)
    element = binary_part(rest, 0, size)
    rest = binary_part(rest, size, byte_size(rest) - size)
    [element | parse_elements(rest, max(w - 1, 0))]
  end

  defp read_leb128(data, shift \\ 0, value \\ 0)

  defp read_leb128(<<0::1, group::7, rest::binary>>, shift, value) do
    {value ||| group <<< shift, rest}
  end

  defp read_leb128(<<1::1, group::7, rest::binary>>, shift, value) do
    read_leb128(rest, shift + 7, value ||| group <<< shift)
  end

  defp reassemble(parsed_packets) do
    {complete, nil} =
      Enum.reduce(parsed_packets, {[], nil}, fn packet, {complete, pending} ->
        elements =
          case {packet.z, pending} do
            {0, nil} ->
              packet.elements

            {1, pending} when is_binary(pending) ->
              [first | rest] = packet.elements
              [pending <> first | rest]
          end

        case packet.y do
          0 ->
            {complete ++ elements, nil}

          1 ->
            {whole, [fragment]} = Enum.split(elements, -1)
            {complete ++ whole, fragment}
        end
      end)

    complete
  end
end
