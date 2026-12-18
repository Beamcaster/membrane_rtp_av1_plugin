defmodule Membrane.RTP.AV1.TestSupport.Packetizer do
  @moduledoc """
  Reference AV1 RTP packetizer used as a test oracle for the depayloader.

  Written from RFC 9628 section 4 and AV1 spec section 5.3. It shares no code
  with `lib/`, so a mistake there cannot hide behind the same mistake here.

  An OBU is described by a map and turned into bytes by `serialize_obu/1`.
  A temporal unit is packed in two stages: `group/1` decides which OBU
  elements share a packet, and `build/2` writes the aggregation header,
  the length fields and the RTP attributes.

  ## References

  - [RFC 9628](https://datatracker.ietf.org/doc/rfc9628/)
  - [AV1 Bitstream Spec](https://aomediacodec.github.io/av1-spec/)
  """

  import Bitwise

  alias Membrane.Buffer

  @typedoc """
  Description of one OBU.

  Fields:
  - `type` - obu_type
  - `extension` - `{temporal_id, spatial_id}` or `nil` when there is no extension byte
  - `has_size?` - whether obu_has_size_field is set
  - `payload` - bytes after the header, the extension and the size field
  """
  @type obu :: %{
          type: 0..15,
          extension: {0..7, 0..3} | nil,
          has_size?: boolean(),
          payload: binary()
        }

  @typedoc """
  One OBU cut into the pieces it travels in, and whether the packet is closed after it.
  """
  @type entry :: %{fragments: [binary(), ...], new_packet_after?: boolean()}

  @type draft :: %{elements: [binary(), ...], z: 0 | 1, y: 0 | 1}

  @type packet :: %{
          payload: binary(),
          elements: [binary(), ...],
          z: 0 | 1,
          y: 0 | 1,
          w: 0..3,
          n: 0 | 1,
          marker: boolean(),
          timestamp: non_neg_integer(),
          sequence_number: 0..65_535,
          pts: Membrane.Time.t() | nil
        }

  @temporal_delimiter <<0x12, 0x00>>
  @sequence_number_range 65_536

  @spec serialize_obu(obu()) :: binary()
  def serialize_obu(%{type: type, extension: extension, has_size?: has_size?, payload: payload}) do
    <<0::1, type::4, flag(extension != nil)::1, flag(has_size?)::1, 0::1,
      extension_byte(extension)::binary, size_field(has_size?, payload)::binary, payload::binary>>
  end

  @spec leb128(non_neg_integer()) :: binary()
  def leb128(value) when value in 0..0x7F, do: <<value>>
  def leb128(value) when value > 0x7F, do: <<1::1, value::7, leb128(value >>> 7)::binary>>

  @doc """
  Cuts `data` at the given byte offsets, which must be ascending and strictly inside it.
  """
  @spec fragment(binary(), [pos_integer()]) :: [binary(), ...]
  def fragment(data, cuts) do
    ([0 | cuts] ++ [byte_size(data)])
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [from, to] -> binary_part(data, from, to - from) end)
  end

  @doc """
  Distributes OBU elements over packets.

  A packet is closed after an entry with `new_packet_after?: true` and after
  every fragment that continues in the next packet.
  """
  @spec group([entry(), ...]) :: [draft(), ...]
  def group(entries) do
    entries
    |> Enum.flat_map(&pieces/1)
    |> Enum.chunk_while(
      [],
      fn
        %{closes_packet?: true} = piece, acc -> {:cont, Enum.reverse([piece | acc]), []}
        piece, acc -> {:cont, [piece | acc]}
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, Enum.reverse(acc), []}
      end
    )
    |> Enum.map(fn pieces ->
      %{
        elements: Enum.map(pieces, & &1.data),
        z: flag(hd(pieces).continuation?),
        y: flag(List.last(pieces).continued?)
      }
    end)
  end

  @doc """
  Turns packet drafts into the packets of one temporal unit.

  ## Options

  - `:timestamp` - RTP timestamp shared by all packets, default `0`
  - `:first_sequence_number` - sequence number of the first packet, default `0`
  - `:n` - N bit of the first packet, default `0`
  - `:marker` - marker bit of the last packet, default `true`
  - `:length_prefix_all` - one boolean per packet; `true` selects W=0, default `false`
  - `:pts` - presentation timestamp put on every buffer, default `nil`
  """
  @spec build([draft(), ...], keyword()) :: [packet(), ...]
  def build(drafts, opts \\ []) do
    timestamp = Keyword.get(opts, :timestamp, 0)
    first_sequence_number = Keyword.get(opts, :first_sequence_number, 0)
    first_n = Keyword.get(opts, :n, 0)
    last_marker = Keyword.get(opts, :marker, true)
    length_prefix_all = Keyword.get(opts, :length_prefix_all, [])
    last_index = length(drafts) - 1

    drafts
    |> Enum.with_index()
    |> Enum.map(fn {%{elements: elements, z: z, y: y}, index} ->
      w = w_field(length(elements), Enum.at(length_prefix_all, index, false))
      n = if index == 0, do: first_n, else: 0

      %{
        payload: <<z::1, y::1, w::2, n::1, 0::3, pack_elements(elements, w)::binary>>,
        elements: elements,
        z: z,
        y: y,
        w: w,
        n: n,
        marker: last_marker and index == last_index,
        timestamp: timestamp,
        sequence_number: rem(first_sequence_number + index, @sequence_number_range),
        pts: Keyword.get(opts, :pts)
      }
    end)
  end

  @spec to_buffer(packet()) :: Buffer.t()
  def to_buffer(packet) do
    %Buffer{
      payload: packet.payload,
      pts: packet.pts,
      metadata: %{
        rtp: %{
          timestamp: packet.timestamp,
          marker: packet.marker,
          sequence_number: packet.sequence_number,
          ssrc: 0x1234_5678,
          payload_type: 96
        }
      }
    }
  end

  @doc """
  The temporal unit a depayloader should output for the given OBUs.

  AV1 spec section 5.2: the low-overhead bitstream format starts a temporal
  unit with a temporal delimiter and requires obu_has_size_field in every OBU.
  """
  @spec expected_temporal_unit([obu()]) :: binary()
  def expected_temporal_unit(obus) do
    IO.iodata_to_binary([
      @temporal_delimiter | Enum.map(obus, &serialize_obu(%{&1 | has_size?: true}))
    ])
  end

  defp pieces(%{fragments: fragments, new_packet_after?: new_packet_after?}) do
    last_index = length(fragments) - 1

    fragments
    |> Enum.with_index()
    |> Enum.map(fn {data, index} ->
      continued? = index < last_index

      %{
        data: data,
        continuation?: index > 0,
        continued?: continued?,
        closes_packet?: continued? or new_packet_after?
      }
    end)
  end

  # RFC 9628 section 4.4: W counts the OBU elements; with W=0 every element
  # carries a length field, otherwise the last one does not.
  defp w_field(count, length_prefix_all?) when count > 3 or length_prefix_all?, do: 0
  defp w_field(count, _length_prefix_all?), do: count

  defp pack_elements(elements, 0) do
    elements |> Enum.map(&with_length/1) |> IO.iodata_to_binary()
  end

  defp pack_elements(elements, _w) do
    {prefixed, [last]} = Enum.split(elements, -1)
    IO.iodata_to_binary([Enum.map(prefixed, &with_length/1), last])
  end

  defp with_length(element), do: [leb128(byte_size(element)), element]

  defp extension_byte(nil), do: <<>>
  defp extension_byte({temporal_id, spatial_id}), do: <<temporal_id::3, spatial_id::2, 0::3>>

  defp size_field(true, payload), do: leb128(byte_size(payload))
  defp size_field(false, _payload), do: <<>>

  defp flag(true), do: 1
  defp flag(false), do: 0
end
