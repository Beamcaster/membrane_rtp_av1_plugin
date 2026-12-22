defmodule Membrane.RTP.AV1.TestSupport.Generators do
  @moduledoc """
  StreamData generators for OBUs and for valid RTP packings of them.

  Every generated packing is legal under RFC 9628 section 4, so a depayloader
  must turn its packets back into the OBUs it was built from.

  OBU types are limited to sequence header, frame header, tile group, metadata
  and frame. Temporal delimiters and tile lists are left out because a
  payloader should not send them and the depayloader drops them.
  """

  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.Packetizer

  @obu_types [1, 3, 4, 5, 6]
  @build_options [:timestamp, :first_sequence_number, :n, :marker, :pts]
  @timestamp_step 3000
  @max_filter_attempts 500

  @typedoc """
  One temporal unit: the OBUs, the packets that carry them and the expected output.
  """
  @type temporal_unit :: %{
          obus: [Packetizer.obu()],
          packets: [Packetizer.packet()],
          expected: binary()
        }

  @doc """
  Generates an OBU description.

  ## Options

  - `:min_payload_size` - default `0`
  - `:max_payload_size` - default `48`
  """
  @spec obu(keyword()) :: StreamData.t(Packetizer.obu())
  def obu(opts \\ []) do
    min_size = Keyword.get(opts, :min_payload_size, 0)
    max_size = Keyword.get(opts, :max_payload_size, 48)

    fixed_map(%{
      type: member_of(@obu_types),
      extension: one_of([constant(nil), tuple({integer(0..7), integer(0..3)})]),
      has_size?: boolean(),
      payload: binary(min_length: min_size, max_length: max_size)
    })
  end

  @doc """
  Generates one temporal unit and a valid packing of it.

  ## Options

  - `:fragmentation` - `:any` (default) lets every OBU be cut into up to
    `:max_fragments` pieces, `:none` keeps every OBU whole
  - `:max_obus` - default `6`
  - `:max_fragments` - default `4`
  - `:every_packet` - a predicate; only packings whose packets all satisfy it are generated
  - the options of `obu/1` and of `Packetizer.build/2`
  """
  @spec temporal_unit(keyword()) :: StreamData.t(temporal_unit())
  def temporal_unit(opts \\ []) do
    build_opts = Keyword.take(opts, @build_options)
    map(packing(opts), &build(&1, build_opts))
  end

  @doc """
  Generates consecutive temporal units with increasing timestamps and one
  continuous run of sequence numbers.

  Takes the options of `temporal_unit/1` and `:max_temporal_units` (default `4`).
  """
  @spec stream(keyword()) :: StreamData.t([temporal_unit(), ...])
  def stream(opts \\ []) do
    max_temporal_units = Keyword.get(opts, :max_temporal_units, 4)

    gen all(
          packings <- list_of(packing(opts), min_length: 1, max_length: max_temporal_units),
          first_sequence_number <- integer(0..65_535)
        ) do
      {units, _next_sequence_number} =
        packings
        |> Enum.with_index()
        |> Enum.map_reduce(first_sequence_number, fn {packing, index}, sequence_number ->
          unit =
            build(packing,
              timestamp: index * @timestamp_step,
              first_sequence_number: sequence_number
            )

          {unit, sequence_number + length(unit.packets)}
        end)

      units
    end
  end

  @doc """
  Generates a stream from which one packet is missing.

  Returns the complete temporal units, the lost packet and the packets that
  arrive, in sending order.

  Takes the options of `stream/1` and `:lose`, a predicate that says which
  packets may be the lost one (default: any).
  """
  @spec stream_with_one_loss(keyword()) ::
          StreamData.t(%{
            units: [temporal_unit(), ...],
            lost: Packetizer.packet(),
            received: [Packetizer.packet()]
          })
  def stream_with_one_loss(opts \\ []) do
    may_be_lost? = Keyword.get(opts, :lose, fn _packet -> true end)
    all_packets = fn units -> Enum.flat_map(units, & &1.packets) end

    streams =
      filter(
        stream(opts),
        &Enum.any?(all_packets.(&1), may_be_lost?),
        @max_filter_attempts
      )

    gen all(
          units <- streams,
          packets = all_packets.(units),
          candidates =
            for({packet, index} <- Enum.with_index(packets), may_be_lost?.(packet), do: index),
          index <- member_of(candidates)
        ) do
      %{units: units, lost: Enum.at(packets, index), received: List.delete_at(packets, index)}
    end
  end

  @doc """
  Generates a stream in which two neighbouring packets of one temporal unit
  arrive in the wrong order.

  Returns the temporal units and the packets in arrival order. Takes the
  options of `stream/1`.
  """
  @spec stream_with_adjacent_swap(keyword()) ::
          StreamData.t(%{units: [temporal_unit(), ...], received: [Packetizer.packet()]})
  def stream_with_adjacent_swap(opts \\ []) do
    streams =
      filter(
        stream(opts),
        &Enum.any?(&1, fn unit -> length(unit.packets) >= 2 end),
        @max_filter_attempts
      )

    gen all(
          units <- streams,
          positions =
            for(
              {unit, unit_index} <- Enum.with_index(units),
              packet_index <- 0..(length(unit.packets) - 2)//1,
              do: {unit_index, packet_index}
            ),
          {swapped_unit, swapped_packet} <- member_of(positions)
        ) do
      received =
        units
        |> Enum.with_index()
        |> Enum.flat_map(fn
          {unit, ^swapped_unit} -> swap_with_next(unit.packets, swapped_packet)
          {unit, _unit_index} -> unit.packets
        end)

      %{units: units, received: received}
    end
  end

  @doc """
  Generates a temporal unit whose first OBU is fragmented, each fragment being
  the only element of a W=1 packet except the last one, which shares its
  packet with the whole OBUs that follow.

  ## Options

  - `:followers` - range for the number of OBUs after the fragmented one, default `1..2`
  - `:length_prefix_last` - whether the last packet uses W=0: `:sometimes` (default),
    `:always` or `:never`
  - `:max_fragments` - default `4`
  """
  @spec fragmented_obu_then_obus(keyword()) :: StreamData.t(temporal_unit())
  def fragmented_obu_then_obus(opts \\ []) do
    min_followers..max_followers//1 = Keyword.get(opts, :followers, 1..2)
    max_fragments = Keyword.get(opts, :max_fragments, 4)

    length_prefix_last =
      case Keyword.get(opts, :length_prefix_last, :sometimes) do
        :sometimes -> boolean()
        :always -> constant(true)
        :never -> constant(false)
      end

    gen all(
          fragmented <- obu(min_payload_size: 2),
          data = Packetizer.serialize_obu(fragmented),
          cuts <- cut_offsets(byte_size(data), max_fragments),
          followers <- list_of(obu(), min_length: min_followers, max_length: max_followers),
          length_prefix_last? <- length_prefix_last
        ) do
      entries = [
        %{fragments: Packetizer.fragment(data, cuts), new_packet_after?: false}
        | Enum.map(
            followers,
            &%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: false}
          )
      ]

      drafts = Packetizer.group(entries)

      build(
        %{
          obus: [fragmented | followers],
          drafts: drafts,
          length_prefix_all: List.duplicate(false, length(drafts) - 1) ++ [length_prefix_last?]
        },
        []
      )
    end
  end

  @doc """
  Generates a temporal unit whose last OBU is fragmented. Its first fragment
  shares a packet with the whole OBUs before it, and every later fragment is
  the only element of a W=1 packet.

  ## Options

  - `:leaders` - range for the number of OBUs before the fragmented one, default `0..2`
  - `:length_prefix_first` - whether the first packet uses W=0, default `true`
  - `:max_fragments` - default `4`
  """
  @spec obus_then_fragmented_obu(keyword()) :: StreamData.t(temporal_unit())
  def obus_then_fragmented_obu(opts \\ []) do
    min_leaders..max_leaders//1 = Keyword.get(opts, :leaders, 0..2)
    length_prefix_first? = Keyword.get(opts, :length_prefix_first, true)
    max_fragments = Keyword.get(opts, :max_fragments, 4)

    gen all(
          leaders <- list_of(obu(), min_length: min_leaders, max_length: max_leaders),
          fragmented <- obu(min_payload_size: 2),
          data = Packetizer.serialize_obu(fragmented),
          cuts <- cut_offsets(byte_size(data), max_fragments)
        ) do
      entries =
        Enum.map(
          leaders,
          &%{fragments: [Packetizer.serialize_obu(&1)], new_packet_after?: false}
        ) ++ [%{fragments: Packetizer.fragment(data, cuts), new_packet_after?: true}]

      build(
        %{
          obus: leaders ++ [fragmented],
          drafts: Packetizer.group(entries),
          length_prefix_all: [length_prefix_first?]
        },
        []
      )
    end
  end

  defp packing(opts) do
    fragmentation = Keyword.get(opts, :fragmentation, :any)
    max_obus = Keyword.get(opts, :max_obus, 6)
    max_fragments = Keyword.get(opts, :max_fragments, 4)

    generator =
      gen all(
            obus <- list_of(obu(opts), min_length: 1, max_length: max_obus),
            entries <- fixed_list(Enum.map(obus, &entry(&1, fragmentation, max_fragments))),
            drafts = Packetizer.group(entries),
            length_prefix_all <- list_of(weighted_boolean(1, 3), length: length(drafts))
          ) do
        %{obus: obus, drafts: drafts, length_prefix_all: length_prefix_all}
      end

    case Keyword.fetch(opts, :every_packet) do
      {:ok, predicate} ->
        filter(generator, &Enum.all?(build(&1, []).packets, predicate), @max_filter_attempts)

      :error ->
        generator
    end
  end

  defp build(%{obus: obus, drafts: drafts, length_prefix_all: length_prefix_all}, build_opts) do
    %{
      obus: obus,
      packets: Packetizer.build(drafts, [length_prefix_all: length_prefix_all] ++ build_opts),
      expected: Packetizer.expected_temporal_unit(obus)
    }
  end

  defp entry(obu, fragmentation, max_fragments) do
    data = Packetizer.serialize_obu(obu)

    gen all(
          cuts <- cuts(byte_size(data), fragmentation, max_fragments),
          new_packet_after? <- weighted_boolean(1, 2)
        ) do
      %{fragments: Packetizer.fragment(data, cuts), new_packet_after?: new_packet_after?}
    end
  end

  defp cuts(size, :any, max_fragments) when size >= 2 and max_fragments >= 2 do
    frequency([{3, constant([])}, {2, cut_offsets(size, max_fragments)}])
  end

  defp cuts(_size, _fragmentation, _max_fragments), do: constant([])

  defp cut_offsets(size, max_fragments) when size >= 2 and max_fragments >= 2 do
    bind(integer(1..(min(max_fragments, size) - 1)), fn count ->
      1..(size - 1)
      |> Enum.to_list()
      |> shuffle()
      |> map(&(&1 |> Enum.take(count) |> Enum.sort()))
    end)
  end

  defp swap_with_next(packets, index) do
    {before, [first, second | rest]} = Enum.split(packets, index)
    before ++ [second, first | rest]
  end

  defp weighted_boolean(true_weight, false_weight) do
    frequency([{false_weight, constant(false)}, {true_weight, constant(true)}])
  end
end
