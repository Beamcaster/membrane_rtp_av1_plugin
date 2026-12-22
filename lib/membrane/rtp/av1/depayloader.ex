defmodule Membrane.RTP.AV1.Depayloader do
  @moduledoc """
  RTP depayloader for AV1 video streams.

  This element reassembles AV1 temporal units from RTP packets according to
  [RFC 9628: RTP Payload Format for AV1](https://datatracker.ietf.org/doc/rfc9628/).

  ## Input/Output

  - **Input**: RTP packets (`Membrane.RTP` format)
  - **Output**: AV1 temporal units (`Membrane.RTP.AV1.Format`)

  ## Features

  - Handles OBU fragmentation via Z/Y bits (RFC 9628 §4.3.2)
  - Properly handles N bit for coded video sequence boundaries (RFC 9628 §4.4)
  - Assembles complete temporal units when marker bit is set (RFC 9628 §4.2)
  - Adds temporal delimiter OBU to output temporal units (AV1 Spec §5.3.1)
  - Caches and manages sequence headers across coded video sequences
  - Handles sequence header changes (resolution/profile changes mid-stream)
  - Compatible with OBS/SVT-AV1 continuous intra refresh streams

  ## Aggregation Header Format (RFC 9628 §4.4)

      0 1 2 3 4 5 6 7
      +-+-+-+-+-+-+-+-+
      |Z|Y| W |N|-|-|-|
      +-+-+-+-+-+-+-+-+

  - Z: First OBU element is continuation of previous packet's fragment (RFC 9628 §4.3.2)
  - Y: Last OBU element will continue in next packet (RFC 9628 §4.3.2)
  - W: Number of OBU elements (0 = use length fields, 1-3 = count, last has no length) (RFC 9628 §4.3)
  - N: First packet of a coded video sequence (new sequence header expected) (RFC 9628 §4.4)

  ## Telemetry Events

  This module emits the following telemetry events:

  - `[:membrane_rtp_av1, :depayloader, :temporal_unit_emitted]` - Emitted when a temporal unit is output
  - `[:membrane_rtp_av1, :depayloader, :sequence_header_cached]` - Emitted when sequence header is cached
  - `[:membrane_rtp_av1, :depayloader, :keyframe_requested]` - Emitted when PLI is sent upstream
  - `[:membrane_rtp_av1, :depayloader, :fragment_dropped]` - Emitted when fragment is dropped due to packet loss
  - `[:membrane_rtp_av1, :depayloader, :packet_loss]` - Emitted when a gap in RTP sequence numbers is seen

  ## Packet loss

  The depayloader expects packets in sequence number order, as a jitter buffer
  delivers them. After a gap it discards the temporal unit that the next packet
  belongs to, because packets of that unit may be among the lost ones. A unit
  whose first packet has N=1 is kept, since that packet is known to start it.
  A packet that arrives after a later one has been handled is dropped. A jump
  far back in sequence numbers is taken for a restarted sequence and followed.
  """

  use Membrane.Filter

  require Membrane.Logger

  alias Membrane.{Buffer, RTP}
  alias Membrane.AV1, as: Format
  alias Membrane.RTP.AV1.LEB128
  alias Membrane.RTP.AV1.SequenceHeader
  alias Membrane.RTP.AV1.ExWebRTC.Payload

  import Bitwise

  # =============================================================================
  # Telemetry Events
  # =============================================================================

  @telemetry_prefix [:membrane_rtp_av1, :depayloader]

  @sequence_number_range 65_536

  # RFC 3550 appendix A.1 uses this bound to tell a late packet from a restarted sequence
  @max_misorder 100

  # =============================================================================
  # OBU Type Constants (AV1 Spec Section 6.2.2)
  # =============================================================================

  @obu_sequence_header 1
  @obu_temporal_delimiter 2
  @obu_frame_header 3
  @obu_tile_group 4
  @obu_metadata 5
  @obu_frame 6
  @obu_redundant_frame_header 7
  @obu_tile_list 8
  @obu_padding 15

  # =============================================================================
  # Membrane Pad Definitions
  # =============================================================================

  def_input_pad(:input,
    accepted_format: RTP,
    flow_control: :auto
  )

  def_output_pad(:output,
    accepted_format: Format,
    flow_control: :auto
  )

  def_options(
    require_sequence_header: [
      spec: boolean(),
      default: true,
      description: """
      When true, cache and prepend sequence headers for AV1 decoder initialization.
      If a frame arrives without a cached sequence header, a keyframe request will be emitted.
      Enable this for decoders that require sequence header initialization (e.g., rav1d).
      """
    ]
  )

  # =============================================================================
  # State Definition
  # =============================================================================

  defmodule State do
    @moduledoc false

    @type t :: %__MODULE__{
            current_temporal_unit: binary() | nil,
            current_timestamp: non_neg_integer() | nil,
            current_pts: Membrane.Time.t() | nil,
            current_obu_fragment: binary() | nil,
            last_sequence_number: 0..65_535 | nil,
            sequence_gap?: boolean(),
            damaged_timestamp: non_neg_integer() | nil,
            require_sequence_header: boolean(),
            stream_format_sent: boolean(),
            cached_sequence_header: binary() | nil,
            cached_dimensions: %{width: pos_integer(), height: pos_integer()} | nil,
            sequence_header_generation: non_neg_integer(),
            waiting_for_keyframe: boolean(),
            keyframe_request_due?: boolean(),
            waiting_for_sequence_header: boolean(),
            last_n_bit_timestamp: non_neg_integer() | nil,
            frames_since_sequence_header: non_neg_integer(),
            # True after a keyframe (N=1) has been successfully output to decoder
            # Inter frames are dropped until this is true to prevent decoder crashes
            keyframe_established: boolean()
          }

    defstruct [
      # Current temporal unit being assembled (multiple OBUs)
      current_temporal_unit: nil,
      # RTP timestamp of current temporal unit
      current_timestamp: nil,
      # PTS of first packet in current temporal unit
      current_pts: nil,
      # OBU fragment being assembled across packets (Z/Y fragmentation)
      current_obu_fragment: nil,
      last_sequence_number: nil,
      sequence_gap?: false,
      damaged_timestamp: nil,
      # Configuration
      require_sequence_header: true,
      # Stream format tracking
      stream_format_sent: false,
      # Sequence header management
      cached_sequence_header: nil,
      # Dimensions parsed out of the cached sequence header. Populated when a
      # Sequence Header OBU is cached; required by downstream muxers (notably
      # MP4 ISOM, which serializes them into the tkhd box).
      cached_dimensions: nil,
      # Incremented each time sequence header changes (for debugging/tracking)
      sequence_header_generation: 0,
      # True when we've requested a keyframe and are waiting for it
      waiting_for_keyframe: false,
      # True when a loss was detected and its keyframe request is not sent yet
      keyframe_request_due?: false,
      # True when N=1 was seen but sequence header not yet received
      waiting_for_sequence_header: false,
      # Timestamp when we last saw N=1
      last_n_bit_timestamp: nil,
      # Count of frames output since last sequence header (for diagnostics)
      frames_since_sequence_header: 0,
      # True after a keyframe (N=1) has been successfully output to decoder
      # Inter frames are dropped until this is true to prevent decoder crashes
      # from missing reference frames
      keyframe_established: false,
      # Diagnostics for build_output/3 dimension-gate: count of temporal units
      # dropped because cached_dimensions is still nil, and a one-shot flag so
      # we only warn once per session when the count crosses the threshold.
      sh_drop_counter: 0,
      sh_drop_warned: false
    ]
  end

  @sh_drop_warn_threshold 30

  # =============================================================================
  # Membrane Callbacks
  # =============================================================================

  @impl true
  def handle_init(_ctx, opts) do
    state = %State{
      require_sequence_header: opts.require_sequence_header
    }

    {[], state}
  end

  @impl true
  def handle_stream_format(:input, _stream_format, _ctx, state) do
    # RTP Parser provides RemoteStream format
    # We'll send our own stream format on first output
    {[], state}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) do
    %Buffer{payload: payload, pts: pts, metadata: metadata} = buffer

    marker = get_in(metadata, [:rtp, :marker]) || false
    rtp_timestamp = get_in(metadata, [:rtp, :timestamp]) || 0

    case track_sequence_number(state, get_in(metadata, [:rtp, :sequence_number])) do
      {:ok, state} ->
        state
        |> handle_payload(payload, rtp_timestamp, marker, pts)
        |> send_due_keyframe_request()

      {:stale, state} ->
        {[], state}
    end
  end

  # Padding-only packets have no payload but still take a sequence number
  defp handle_payload(state, <<>>, _timestamp, _marker, _pts), do: {[], state}

  defp handle_payload(state, payload, timestamp, marker, pts) do
    with {:ok, av1_payload} <- Payload.parse(payload),
         {:ok, elements} <- split_obu_elements(av1_payload.payload, av1_payload.w) do
      state = resolve_sequence_gap(state, av1_payload, timestamp)

      if timestamp == state.damaged_timestamp do
        {[], state}
      else
        do_depayload(
          %{state | damaged_timestamp: nil},
          av1_payload,
          elements,
          timestamp,
          marker,
          pts
        )
      end
    else
      {:error, reason} ->
        Membrane.Logger.warning("""
        Couldn't parse AV1 payload, reason: #{inspect(reason)}.
        Dropping the temporal unit it belongs to.
        Payload (first 32 bytes): #{inspect(binary_part(payload, 0, min(32, byte_size(payload))))}
        """)

        {[], discard_temporal_unit(state, timestamp)}
    end
  end

  defp track_sequence_number(state, nil), do: {:ok, state}

  defp track_sequence_number(%State{last_sequence_number: nil} = state, sequence_number) do
    {:ok, %{state | last_sequence_number: sequence_number}}
  end

  defp track_sequence_number(state, sequence_number) do
    expected = rem(state.last_sequence_number + 1, @sequence_number_range)

    case Integer.mod(sequence_number - expected, @sequence_number_range) do
      0 ->
        {:ok, %{state | last_sequence_number: sequence_number}}

      lost_packets when lost_packets < div(@sequence_number_range, 2) ->
        Membrane.Logger.warning(
          "Lost #{lost_packets} RTP packet(s): expected sequence number #{expected}, got #{sequence_number}"
        )

        :telemetry.execute(
          @telemetry_prefix ++ [:packet_loss],
          %{lost_packets: lost_packets},
          %{expected_sequence_number: expected, sequence_number: sequence_number}
        )

        state = handle_packet_loss(state)
        {:ok, %{state | last_sequence_number: sequence_number, sequence_gap?: true}}

      behind when behind >= @sequence_number_range - @max_misorder ->
        Membrane.Logger.debug(
          "Dropping RTP packet #{sequence_number} that arrived after #{state.last_sequence_number}"
        )

        {:stale, state}

      _restarted ->
        Membrane.Logger.warning(
          "RTP sequence number jumped from #{state.last_sequence_number} to #{sequence_number}, following the new sequence"
        )

        state = handle_packet_loss(state)
        {:ok, %{state | last_sequence_number: sequence_number, sequence_gap?: true}}
    end
  end

  defp resolve_sequence_gap(%State{sequence_gap?: false} = state, _av1_payload, _timestamp),
    do: state

  # RFC 9628 section 4.4: N=1 is set on the first packet of a coded video
  # sequence only, so the temporal unit that starts with it has lost nothing.
  defp resolve_sequence_gap(state, %{n: 1}, _timestamp) do
    %{reset_depayloader(state) | sequence_gap?: false, keyframe_request_due?: false}
  end

  defp resolve_sequence_gap(state, _av1_payload, timestamp) do
    discard_temporal_unit(state, timestamp)
  end

  defp discard_temporal_unit(state, timestamp) do
    state = state |> handle_packet_loss() |> reset_depayloader()
    %{state | damaged_timestamp: timestamp, sequence_gap?: false}
  end

  # =============================================================================
  # Debug Logging
  # =============================================================================

  defp log_packet_debug(state, av1_payload, packet, timestamp, marker) do
    Membrane.Logger.debug("""
    RTP packet received:
    - Timestamp: #{timestamp}
    - Marker: #{marker}
    - Z=#{av1_payload.z}, Y=#{av1_payload.y}, W=#{av1_payload.w}, N=#{av1_payload.n}
    - OBU types: #{inspect(list_obu_types(packet))}
    - Cached seq header: #{state.cached_sequence_header != nil} (gen #{state.sequence_header_generation})
    - Waiting for keyframe: #{state.waiting_for_keyframe}
    - Waiting for seq header: #{state.waiting_for_sequence_header}
    """)

    # While stalled (no SH cached yet), surface OBU types at info level every
    # 30 packets so we can see what an upstream encoder is actually sending.
    # Drops to debug once SH is cached.
    if state.cached_sequence_header == nil and rem(state.sh_drop_counter + 1, 30) == 0 do
      Membrane.Logger.info(
        "[av1-depay-stalled] Z=#{av1_payload.z} Y=#{av1_payload.y} W=#{av1_payload.w} N=#{av1_payload.n} obus=#{inspect(list_obu_types(packet))} payload_size=#{byte_size(av1_payload.payload)}"
      )
    end
  end

  defp list_obu_types(packet) do
    continuation = if packet.continuation, do: ["CONTINUATION"], else: []
    fragment = if packet.fragment, do: ["FRAGMENT"], else: []
    obu_types = Enum.map(packet.obus, &(&1 |> get_obu_type_from_binary() |> obu_type_name()))

    continuation ++ obu_types ++ fragment
  end

  # Get OBU type from first byte of OBU binary
  defp get_obu_type_from_binary(<<_forbidden::1, obu_type::4, _rest_bits::3, _::binary>>),
    do: obu_type

  defp get_obu_type_from_binary(_), do: -1

  defp obu_type_name(@obu_sequence_header), do: "SEQUENCE_HEADER"
  defp obu_type_name(@obu_temporal_delimiter), do: "TEMPORAL_DELIMITER"
  defp obu_type_name(@obu_frame_header), do: "FRAME_HEADER"
  defp obu_type_name(@obu_tile_group), do: "TILE_GROUP"
  defp obu_type_name(@obu_metadata), do: "METADATA"
  defp obu_type_name(@obu_frame), do: "FRAME"
  defp obu_type_name(@obu_redundant_frame_header), do: "REDUNDANT_FRAME_HEADER"
  defp obu_type_name(@obu_tile_list), do: "TILE_LIST"
  defp obu_type_name(@obu_padding), do: "PADDING"
  defp obu_type_name(n), do: "TYPE_#{n}"

  # =============================================================================
  # Main Depayloading Logic
  # =============================================================================

  defp do_depayload(state, av1_payload, elements, timestamp, marker, pts) do
    packet = classify_obu_elements(elements, av1_payload)
    log_packet_debug(state, av1_payload, packet, timestamp, marker)

    {bootstrap_events, state} = maybe_bootstrap_keyframe_request(state)

    {emit_actions, state} =
      state
      |> handle_n_bit(av1_payload, packet.obus, timestamp)
      |> handle_continuation(packet, timestamp)
      |> append_obus(timestamp, packet.obus, pts)
      |> handle_trailing_fragment(packet, timestamp, pts)
      |> maybe_emit_temporal_unit(marker)

    {bootstrap_events ++ emit_actions, state}
  end

  # Some publishers (notably OBS + libaom) join mid-sequence: their first RTP
  # packet is a middle or last OBU fragment, so there is no sequence header and
  # no first fragment. Request a keyframe up front while nothing is cached.
  # Idempotent: once waiting_for_keyframe is set no more events are sent.
  defp maybe_bootstrap_keyframe_request(state) do
    if state.cached_sequence_header == nil and not state.waiting_for_keyframe do
      Membrane.Logger.info(
        "No cached sequence header on first usable packet — requesting keyframe (PLI) upstream"
      )

      emit_keyframe_requested_telemetry(:bootstrap_no_sequence_header)

      {[event: {:input, %Membrane.KeyframeRequestEvent{}}], %{state | waiting_for_keyframe: true}}
    else
      {[], state}
    end
  end

  # RFC 9628 section 4.4: W is the number of OBU elements in the packet. With W=0
  # every element is preceded by its length, otherwise the last one is not.
  defp split_obu_elements(payload, 0), do: split_length_prefixed_elements(payload, [])
  defp split_obu_elements(payload, w), do: split_counted_elements(payload, w, [])

  defp split_length_prefixed_elements(<<>>, elements), do: {:ok, Enum.reverse(elements)}

  defp split_length_prefixed_elements(data, elements) do
    with {:ok, element, rest} <- read_length_prefixed_element(data) do
      split_length_prefixed_elements(rest, [element | elements])
    end
  end

  defp split_counted_elements(data, 1, elements), do: {:ok, Enum.reverse([data | elements])}

  defp split_counted_elements(data, remaining, elements) do
    with {:ok, element, rest} <- read_length_prefixed_element(data) do
      split_counted_elements(rest, remaining - 1, [element | elements])
    end
  end

  defp read_length_prefixed_element(data) do
    with {:ok, leb_size, length} <- LEB128.read(data),
         <<_leb::binary-size(^leb_size), element::binary-size(^length), rest::binary>> <- data do
      {:ok, element, rest}
    else
      _other -> {:error, :invalid_obu_element_length}
    end
  end

  # RFC 9628 section 4.4: Z marks the first OBU element as the continuation of an
  # OBU from the previous packet, Y marks the last one as continued in the next.
  defp classify_obu_elements(elements, %{z: z, y: y}) do
    {continuation, elements} =
      case {z, elements} do
        {1, [first | rest]} -> {first, rest}
        _other -> {nil, elements}
      end

    {obus, fragment} =
      case {y, Enum.split(elements, -1)} do
        {1, {whole, [last]}} -> {whole, last}
        _other -> {elements, nil}
      end

    %{
      z: z,
      y: y,
      continuation: continuation,
      continuation_complete?: y == 0 or elements != [],
      obus: obus |> Enum.reject(&(&1 == <<>>)) |> ensure_obus_have_size_fields(),
      fragment: fragment
    }
  end

  # -----------------------------------------------------------------------------
  # N Bit Handling (Coded Video Sequence Boundaries)
  # -----------------------------------------------------------------------------

  defp handle_n_bit(state, %{n: 1}, obus, timestamp) do
    # N=1 indicates first packet of a new coded video sequence
    # Per spec: "MUST be set to 1 if the packet is the first packet of a coded video sequence"
    # A sequence header SHOULD be present in this temporal unit

    Membrane.Logger.debug("N=1: New coded video sequence starting at timestamp #{timestamp}")

    case find_sequence_header_in_list(obus) do
      nil ->
        # Sequence header not in this packet - might be in next packet of same TU
        # Or encoder might be sending it separately (less common)
        Membrane.Logger.debug(
          "N=1 packet without sequence header - may arrive in subsequent packet"
        )

        %{state | waiting_for_sequence_header: true, last_n_bit_timestamp: timestamp}

      seq_header ->
        handle_sequence_header_received(state, seq_header, timestamp)
    end
  end

  defp handle_n_bit(state, _av1_payload, _obus, _timestamp), do: state

  # Find sequence header in list of OBUs by checking OBU type byte
  # OBU header: 0|type(4)|extension(1)|has_size(1)|reserved(1)
  # Sequence header type = 1
  defp find_sequence_header_in_list([]), do: nil

  defp find_sequence_header_in_list([obu | rest]) do
    case obu do
      <<_forbidden::1, @obu_sequence_header::4, _rest_bits::3, _::binary>> ->
        obu

      _ ->
        find_sequence_header_in_list(rest)
    end
  end

  # Parse width/height from a complete Sequence Header OBU binary (header byte
  # included). Returns nil on parse failure rather than raising — downstream
  # already tolerates nil dimensions, and a malformed SH shouldn't crash the
  # depayloader.
  defp parse_dimensions(seq_header_obu) when is_binary(seq_header_obu) do
    case SequenceHeader.extract_from_obu_stream(seq_header_obu) do
      {:ok, %{width: _, height: _} = dims} ->
        dims

      :not_found ->
        prefix_size = min(32, byte_size(seq_header_obu))

        Membrane.Logger.warning(
          "AV1 SH parse failed sh_hex=#{Base.encode16(binary_part(seq_header_obu, 0, prefix_size))} size=#{byte_size(seq_header_obu)}"
        )

        nil
    end
  end

  defp handle_sequence_header_received(state, new_seq_header, timestamp) do
    cond do
      # First sequence header ever
      state.cached_sequence_header == nil ->
        dimensions = parse_dimensions(new_seq_header)

        Membrane.Logger.debug("""
        Initial sequence header received and cached
        - Size: #{byte_size(new_seq_header)} bytes
        - Timestamp: #{timestamp}
        - Dimensions: #{inspect(dimensions)}
        """)

        emit_sequence_header_telemetry(1, byte_size(new_seq_header), :initial)

        %{
          state
          | cached_sequence_header: new_seq_header,
            cached_dimensions: dimensions,
            sequence_header_generation: 1,
            waiting_for_keyframe: false,
            waiting_for_sequence_header: false,
            last_n_bit_timestamp: timestamp,
            frames_since_sequence_header: 0
        }

      # Sequence header changed (resolution change, profile change, etc.)
      new_seq_header != state.cached_sequence_header ->
        new_generation = state.sequence_header_generation + 1
        dimensions = parse_dimensions(new_seq_header) || state.cached_dimensions

        Membrane.Logger.debug("""
        Sequence header CHANGED - new coded video sequence
        - Previous size: #{byte_size(state.cached_sequence_header)} bytes
        - New size: #{byte_size(new_seq_header)} bytes
        - Generation: #{state.sequence_header_generation} -> #{new_generation}
        - Frames since last seq header: #{state.frames_since_sequence_header}
        - Dimensions: #{inspect(dimensions)}
        Note: Decoder may need reinitialization
        """)

        emit_sequence_header_telemetry(new_generation, byte_size(new_seq_header), :changed)

        %{
          state
          | cached_sequence_header: new_seq_header,
            cached_dimensions: dimensions,
            sequence_header_generation: new_generation,
            waiting_for_keyframe: false,
            waiting_for_sequence_header: false,
            last_n_bit_timestamp: timestamp,
            frames_since_sequence_header: 0
        }

      # Same sequence header (common case - keyframe with same params)
      true ->
        Membrane.Logger.debug(
          "Sequence header unchanged (generation #{state.sequence_header_generation})"
        )

        %{
          state
          | waiting_for_keyframe: false,
            waiting_for_sequence_header: false,
            last_n_bit_timestamp: timestamp,
            frames_since_sequence_header: 0
        }
    end
  end

  defp emit_sequence_header_telemetry(generation, size, reason) do
    :telemetry.execute(
      @telemetry_prefix ++ [:sequence_header_cached],
      %{generation: generation, size: size},
      %{reason: reason}
    )
  end

  # -----------------------------------------------------------------------------
  # OBU Fragment Handling (Z/Y Bits)
  # -----------------------------------------------------------------------------

  defp handle_continuation(%State{current_obu_fragment: nil} = state, %{continuation: nil}, _ts),
    do: state

  defp handle_continuation(state, %{continuation: nil} = packet, _timestamp) do
    Membrane.Logger.debug(
      "Received a packet with Z=0 while an OBU fragment was pending - dropping the fragment (packet loss)"
    )

    reason = if packet.fragment, do: :new_fragment_started, else: :incomplete_fragment_replaced
    emit_fragment_dropped_telemetry(reason, packet.z, packet.y)

    state
    |> handle_packet_loss()
    |> reset_obu_fragment()
  end

  defp handle_continuation(
         %State{current_obu_fragment: fragment, current_timestamp: timestamp} = state,
         %{continuation: continuation} = packet,
         timestamp
       )
       when fragment != nil do
    if packet.continuation_complete? do
      obu = ensure_obu_has_size_field(fragment <> continuation)

      state
      |> reset_obu_fragment()
      |> append_obus(timestamp, [obu], state.current_pts)
    else
      %{state | current_obu_fragment: fragment <> continuation}
    end
  end

  defp handle_continuation(state, packet, _timestamp) do
    if packet.y == 1 do
      Membrane.Logger.debug(
        "Received a middle OBU fragment without its first fragment - dropping (packet loss)"
      )
    else
      Membrane.Logger.warning(
        "Received the end of an OBU without its first fragment - dropping (packet loss)"
      )
    end

    emit_fragment_dropped_telemetry(:no_matching_first, packet.z, packet.y)

    state
    |> handle_packet_loss()
    |> reset_obu_fragment()
  end

  defp handle_trailing_fragment(state, %{fragment: nil}, _timestamp, _pts), do: state

  defp handle_trailing_fragment(state, %{fragment: fragment}, timestamp, pts) do
    start_obu_fragment(state, timestamp, fragment, pts)
  end

  # Handle packet loss by resetting keyframe state
  # This ensures decoder won't receive inter frames with stale references
  defp handle_packet_loss(state) do
    if state.keyframe_established do
      Membrane.Logger.warning("""
      Packet loss detected - resetting keyframe state
      Decoder will wait for next keyframe before accepting inter frames
      """)

      %{
        state
        | keyframe_established: false,
          waiting_for_keyframe: true,
          keyframe_request_due?: true
      }
    else
      state
    end
  end

  # waiting_for_keyframe suppresses the requests for dropped inter frames, so
  # the one request of an outage has to be sent when the loss is detected.
  defp send_due_keyframe_request(
         {actions, %State{keyframe_request_due?: true, waiting_for_keyframe: true} = state}
       ) do
    emit_keyframe_requested_telemetry(:packet_loss)

    {[{:event, {:input, %Membrane.KeyframeRequestEvent{}}} | actions],
     %{state | keyframe_request_due?: false}}
  end

  defp send_due_keyframe_request({actions, state}) do
    {actions, %{state | keyframe_request_due?: false}}
  end

  defp emit_fragment_dropped_telemetry(reason, z, y) do
    :telemetry.execute(
      @telemetry_prefix ++ [:fragment_dropped],
      %{count: 1},
      %{reason: reason, z_bit: z, y_bit: y}
    )
  end

  defp start_obu_fragment(state, timestamp, fragment, pts) do
    if state.current_temporal_unit != nil and timestamp != state.current_timestamp do
      Membrane.Logger.debug("""
      Starting OBU fragment with different timestamp - dropping incomplete temporal unit
      Old timestamp: #{state.current_timestamp}, New timestamp: #{timestamp}
      """)
    end

    # When starting a new temporal unit (different timestamp), capture PTS
    new_pts = if timestamp != state.current_timestamp, do: pts, else: state.current_pts

    %{
      state
      | current_obu_fragment: fragment,
        current_timestamp: timestamp,
        current_pts: new_pts,
        current_temporal_unit:
          if(timestamp != state.current_timestamp, do: nil, else: state.current_temporal_unit)
    }
  end

  defp reset_obu_fragment(state) do
    %{state | current_obu_fragment: nil}
  end

  # -----------------------------------------------------------------------------
  # OBU Accumulation
  # -----------------------------------------------------------------------------

  defp append_obus(state, timestamp, obu_list, pts) do
    # Strip temporal delimiters - we add a canonical one at output
    # Also strip tile list OBUs per spec: "SHOULD be removed when transmitted"
    filtered_list = strip_unwanted_obus_from_list(obu_list)

    if filtered_list == [] do
      state
    else
      # Concatenate filtered OBUs into binary
      filtered_data = IO.iodata_to_binary(filtered_list)

      # Check for sequence header in the OBUs (may arrive without N=1 in some edge cases)
      state = maybe_cache_sequence_header_opportunistic(state, filtered_list, timestamp)

      cond do
        # Starting new temporal unit - capture PTS from first packet
        state.current_temporal_unit == nil ->
          %{
            state
            | current_temporal_unit: filtered_data,
              current_timestamp: timestamp,
              current_pts: pts
          }

        # Different timestamp - new temporal unit (previous one incomplete)
        timestamp != state.current_timestamp ->
          Membrane.Logger.warning("""
          Received OBU with different timestamp without finishing previous temporal unit
          Old timestamp: #{state.current_timestamp}, New timestamp: #{timestamp}
          Dropping incomplete temporal unit
          """)

          %{
            state
            | current_temporal_unit: filtered_data,
              current_timestamp: timestamp,
              current_pts: pts
          }

        # Same timestamp - append to current temporal unit (keep existing PTS)
        true ->
          %{state | current_temporal_unit: state.current_temporal_unit <> filtered_data}
      end
    end
  end

  # Filter unwanted OBUs from list by checking type byte
  defp strip_unwanted_obus_from_list(obu_list) do
    Enum.reject(obu_list, fn obu ->
      case obu do
        <<_forbidden::1, obu_type::4, _rest::3, _::binary>> ->
          obu_type in [@obu_temporal_delimiter, @obu_tile_list]

        _ ->
          false
      end
    end)
  end

  # Opportunistically cache sequence header even if N bit wasn't set
  # This handles edge cases where sequence header arrives mid-stream
  # Accepts list of OBUs
  defp maybe_cache_sequence_header_opportunistic(state, obu_list, timestamp)
       when is_list(obu_list) do
    if state.require_sequence_header do
      case find_sequence_header_in_list(obu_list) do
        nil ->
          state

        seq_header when state.waiting_for_sequence_header ->
          # We were expecting this after N=1
          Membrane.Logger.debug("Found sequence header after N=1 (in subsequent packet)")
          handle_sequence_header_received(state, seq_header, timestamp)

        seq_header when state.cached_sequence_header == nil ->
          # First sequence header (even without N=1)
          Membrane.Logger.debug("Found sequence header without N=1 - caching opportunistically")
          handle_sequence_header_received(state, seq_header, timestamp)

        seq_header when seq_header != state.cached_sequence_header ->
          # Sequence header changed without N=1 (unusual but handle it)
          Membrane.Logger.warning("""
          Sequence header changed WITHOUT N=1 bit set - this is unusual
          Caching new sequence header anyway
          """)

          handle_sequence_header_received(state, seq_header, timestamp)

        _seq_header ->
          # Same sequence header, no change needed
          state
      end
    else
      state
    end
  end

  # -----------------------------------------------------------------------------
  # Temporal Unit Emission
  # -----------------------------------------------------------------------------

  defp maybe_emit_temporal_unit(state, marker) do
    case {state.current_temporal_unit, marker} do
      {nil, _} ->
        {[], state}

      {temporal_unit, true} ->
        # Marker bit set - temporal unit is complete
        # Use state.current_pts which was captured from the first packet of this temporal unit
        emit_temporal_unit(state, temporal_unit, state.current_pts)

      {_temporal_unit, false} ->
        # More packets expected for this temporal unit
        {[], state}
    end
  end

  defp emit_temporal_unit(state, temporal_unit, pts) do
    # Build the complete temporal unit with proper OBU ordering:
    # 1. Temporal Delimiter (required by some decoders)
    # 2. Sequence Header (if needed)
    # 3. Frame data

    {actions, new_state} = build_output(temporal_unit, pts, state)
    {actions, reset_depayloader(new_state)}
  end

  defp build_output(temporal_unit, pts, state) do
    # Send stream format on first output once dimensions are known. We defer
    # emission until a Sequence Header OBU has been parsed (cached_dimensions
    # is set) because downstream muxers like Membrane.MP4.Muxer.ISOM reject
    # subsequent stream-format changes — so the first emitted format must
    # carry width/height.
    #
    # While we wait for dimensions, we must also withhold buffers — emitting
    # buffers without a preceding stream_format is a Membrane protocol error.
    # In practice the SH OBU is always present in the same temporal unit that
    # carries the first keyframe (per AV1 spec), so this only drops content
    # from incomplete bootstrap windows where we never had a usable keyframe
    # anyway.
    cond do
      state.stream_format_sent ->
        emit_output(temporal_unit, pts, state, [])

      is_map(state.cached_dimensions) ->
        format = %Format{
          width: state.cached_dimensions.width,
          height: state.cached_dimensions.height
        }

        emit_output(temporal_unit, pts, %{state | stream_format_sent: true},
          stream_format: {:output, format}
        )

      true ->
        Membrane.Logger.debug(
          "Withholding temporal unit — Sequence Header OBU not yet parsed, no dimensions known"
        )

        new_counter = state.sh_drop_counter + 1

        sh_drop_warned =
          if new_counter >= @sh_drop_warn_threshold and not state.sh_drop_warned do
            Membrane.Logger.warning(
              "AV1 stream stalled: #{new_counter} temporal units dropped, no dimensions parsed (cached_sequence_header=#{state.cached_sequence_header != nil})"
            )

            true
          else
            state.sh_drop_warned
          end

        {[],
         %{
           state
           | frames_since_sequence_header: state.frames_since_sequence_header + 1,
             sh_drop_counter: new_counter,
             sh_drop_warned: sh_drop_warned
         }}
    end
  end

  defp emit_output(temporal_unit, pts, state, prepend_actions) do
    {buffer_actions, new_state} = build_output_with_sequence_header(temporal_unit, pts, state)

    analysis = analyze_temporal_unit(temporal_unit)
    emit_temporal_unit_telemetry(temporal_unit, analysis)

    new_state = %{
      new_state
      | frames_since_sequence_header: new_state.frames_since_sequence_header + 1
    }

    {prepend_actions ++ buffer_actions, new_state}
  end

  defp emit_temporal_unit_telemetry(temporal_unit, analysis) do
    :telemetry.execute(
      @telemetry_prefix ++ [:temporal_unit_emitted],
      %{
        size: byte_size(temporal_unit),
        has_sequence_header: analysis.sequence_header != nil,
        has_frame: analysis.has_frame,
        has_frame_header: analysis.has_frame_header,
        has_tile_group: analysis.has_tile_group
      },
      %{}
    )
  end

  defp build_output_with_sequence_header(temporal_unit, pts, state) do
    if not state.require_sequence_header do
      # Sequence header management disabled - output as-is with temporal delimiter
      output = prepend_temporal_delimiter(temporal_unit)
      is_keyframe = contains_sequence_header?(temporal_unit)
      buffer = build_buffer(output, pts, is_keyframe)
      {[buffer: {:output, buffer}], state}
    else
      build_output_with_managed_sequence_header(temporal_unit, pts, state)
    end
  end

  defp build_output_with_managed_sequence_header(temporal_unit, pts, state) do
    # Analyze what's in this temporal unit
    analysis = analyze_temporal_unit(temporal_unit)

    # Update state with any sequence header found
    state =
      if analysis.sequence_header != nil and
           (state.cached_sequence_header == nil or
              analysis.sequence_header != state.cached_sequence_header) do
        Membrane.Logger.info("Updating cached sequence header from temporal unit content")
        handle_sequence_header_received(state, analysis.sequence_header, state.current_timestamp)
      else
        state
      end

    # Frame data can be either OBU_FRAME or separate OBU_FRAME_HEADER + OBU_TILE_GROUP
    # OBS/SVT-AV1 may use either format depending on encoding settings
    has_frame_data =
      analysis.has_frame or (analysis.has_frame_header and analysis.has_tile_group)

    # Check if this is a keyframe (contains sequence header - indicates N=1 coded video sequence start)
    is_keyframe = analysis.sequence_header != nil

    cond do
      # No cached sequence header and we have frame data - can't decode, request keyframe
      state.cached_sequence_header == nil and has_frame_data ->
        maybe_request_keyframe(
          state,
          :no_sequence_header,
          """
          Cannot output frame - no sequence header available
          Requesting keyframe (PLI) via upstream event to get sequence header for decoder initialization
          """
        )

      # CRITICAL: Inter frame arrived before any keyframe was established
      # Decoder has no reference frames yet - outputting would crash decoder
      # This catches the case where we have cached seq header from a previous
      # session but decoder was reset/restarted
      not state.keyframe_established and not is_keyframe and has_frame_data ->
        maybe_request_keyframe(
          state,
          :no_keyframe_established,
          """
          Dropping inter frame - no keyframe has been established yet
          Decoder needs a keyframe first to initialize reference frames
          Requesting keyframe (PLI)
          """
        )

      # Keyframe (has sequence header) - output and mark keyframe as established
      is_keyframe and has_frame_data ->
        output = prepend_temporal_delimiter(temporal_unit)
        buffer = build_buffer(output, pts, true)

        Membrane.Logger.debug("Keyframe output - decoder reference frames will be established")

        {[buffer: {:output, buffer}],
         %{state | keyframe_established: true, waiting_for_keyframe: false}}

      # Have cached sequence header, keyframe established, but this frame doesn't include seq header - prepend it
      state.cached_sequence_header != nil and
        state.keyframe_established and
        analysis.sequence_header == nil and
          has_frame_data ->
        output =
          build_complete_temporal_unit(
            state.cached_sequence_header,
            temporal_unit
          )

        buffer = build_buffer(output, pts, false)
        {[buffer: {:output, buffer}], state}

      # Temporal unit already has sequence header or no frame data
      true ->
        output = prepend_temporal_delimiter(temporal_unit)
        buffer = build_buffer(output, pts, is_keyframe)
        {[buffer: {:output, buffer}], state}
    end
  end

  defp emit_keyframe_requested_telemetry(reason) do
    :telemetry.execute(
      @telemetry_prefix ++ [:keyframe_requested],
      %{count: 1},
      %{reason: reason}
    )
  end

  defp maybe_request_keyframe(state, reason, message) do
    if state.waiting_for_keyframe do
      Membrane.Logger.debug(
        "Skipping duplicate keyframe request while waiting for upstream keyframe"
      )

      {[], state}
    else
      Membrane.Logger.warning(message)
      emit_keyframe_requested_telemetry(reason)

      # Send KeyframeRequestEvent to :input pad to propagate upstream toward the source.
      {[event: {:input, %Membrane.KeyframeRequestEvent{}}], %{state | waiting_for_keyframe: true}}
    end
  end

  defp build_buffer(payload, pts, key_frame?) do
    %Buffer{
      payload: payload,
      pts: pts,
      metadata: %{
        av1: %{
          temporal_unit_size: byte_size(payload),
          key_frame?: key_frame?
        }
      }
    }
  end

  # Build complete temporal unit: TD + Sequence Header + Frame Data
  defp build_complete_temporal_unit(sequence_header, frame_data) do
    temporal_delimiter = create_temporal_delimiter()
    temporal_delimiter <> sequence_header <> frame_data
  end

  defp prepend_temporal_delimiter(data) do
    create_temporal_delimiter() <> data
  end

  # Creates a canonical temporal delimiter OBU
  # Format per AV1 spec section 5.3.1:
  # - obu_forbidden_bit = 0 (1 bit)
  # - obu_type = 2 (4 bits)
  # - obu_extension_flag = 0 (1 bit)
  # - obu_has_size_field = 1 (1 bit)
  # - obu_reserved_1bit = 0 (1 bit)
  # - obu_size = 0 (LEB128, 1 byte for value 0)
  defp create_temporal_delimiter do
    # Header byte: 0_0010_0_1_0 = 0x12
    # Size byte: 0 (LEB128 encoding of 0)
    <<0x12, 0x00>>
  end

  # -----------------------------------------------------------------------------
  # State Reset
  # -----------------------------------------------------------------------------

  defp reset_depayloader(state) do
    %{
      state
      | current_temporal_unit: nil,
        current_timestamp: nil,
        current_pts: nil,
        current_obu_fragment: nil
    }
  end

  # =============================================================================
  # OBU Parsing Utilities
  # =============================================================================

  @doc false
  # Parse OBU header and return structured information
  # Returns {:ok, info} or {:error, reason}
  def parse_obu_header(<<header::8, rest::binary>>) do
    # OBU header format (section 5.3.1):
    # - obu_forbidden_bit (1 bit) - must be 0
    # - obu_type (4 bits)
    # - obu_extension_flag (1 bit)
    # - obu_has_size_field (1 bit)
    # - obu_reserved_1bit (1 bit)

    forbidden_bit = header >>> 7
    obu_type = header >>> 3 &&& 0x0F
    has_extension = (header &&& 0x04) != 0
    has_size = (header &&& 0x02) != 0

    if forbidden_bit != 0 do
      {:error, :forbidden_bit_set}
    else
      # Handle extension header if present
      {rest_after_ext, extension_bytes, extension_header} =
        if has_extension do
          case rest do
            <<ext_header::8, r::binary>> ->
              temporal_id = ext_header >>> 5 &&& 0x07
              spatial_id = ext_header >>> 3 &&& 0x03
              {r, 1, %{temporal_id: temporal_id, spatial_id: spatial_id}}

            _ ->
              {rest, 0, nil}
          end
        else
          {rest, 0, nil}
        end

      {:ok,
       %{
         type: obu_type,
         has_size: has_size,
         has_extension: has_extension,
         extension: extension_header,
         header_bytes: 1 + extension_bytes,
         rest: rest_after_ext
       }}
    end
  end

  def parse_obu_header(<<>>), do: {:error, :empty_data}
  def parse_obu_header(_), do: {:error, :invalid_data}

  # -----------------------------------------------------------------------------
  # OBU Size Field Normalization
  # -----------------------------------------------------------------------------

  # Ensures an OBU has the obu_has_size_field set and includes a proper LEB128 size.
  # This is critical for correct parsing when OBUs are concatenated into temporal units.
  #
  # GStreamer sends OBUs without size fields (obu_has_size_field=0), which is valid
  # per RFC 9628. However, when these OBUs are concatenated, we lose boundary info
  # and the heuristic boundary scanning in analyze_temporal_unit can find false OBU
  # headers in frame data.
  #
  # By adding size fields during extraction, we ensure proper parsing later.
  defp ensure_obu_has_size_field(obu) when byte_size(obu) < 1, do: obu

  defp ensure_obu_has_size_field(<<header::8, rest::binary>> = obu) do
    has_extension = (header &&& 0x04) != 0
    has_size = (header &&& 0x02) != 0

    if has_size do
      # Already has size field, return as-is
      obu
    else
      # Need to add size field
      # Calculate payload size (everything after header and optional extension)
      {payload, ext_byte} =
        if has_extension and byte_size(rest) >= 1 do
          <<ext::binary-size(1), payload::binary>> = rest
          {payload, ext}
        else
          {rest, <<>>}
        end

      payload_size = byte_size(payload)
      size_leb = LEB128.encode(payload_size)

      # Set the has_size bit (bit 1) in the header
      new_header = header ||| 0x02

      # Reconstruct OBU: header + extension (if any) + size + payload
      <<new_header, ext_byte::binary, size_leb::binary, payload::binary>>
    end
  end

  defp ensure_obu_has_size_field(obu), do: obu

  # Apply size field normalization to a list of OBUs
  defp ensure_obus_have_size_fields(obus) when is_list(obus) do
    Enum.map(obus, &ensure_obu_has_size_field/1)
  end

  # Read OBU size using LEB128 encoding
  defp read_obu_size(data) do
    case LEB128.read(data) do
      {:ok, size_bytes, value} -> {:ok, value, size_bytes}
      {:error, reason} -> {:error, reason}
    end
  end

  # Get total OBU size (header + size field + payload)
  defp get_obu_total_size(data) do
    case parse_obu_header(data) do
      {:ok, obu_info} ->
        if obu_info.has_size do
          case read_obu_size(obu_info.rest) do
            {:ok, payload_size, size_bytes} ->
              {:ok, obu_info.header_bytes + size_bytes + payload_size}

            {:error, _} = err ->
              err
          end
        else
          # OBU without size field - special handling needed
          get_obu_size_without_field(obu_info, data)
        end

      {:error, _} = err ->
        err
    end
  end

  # Handle OBUs without size field
  # Per RTP spec: "obu_has_size_field flag SHOULD be set to zero in all OBUs"
  # For these, we need context about what type of OBU it is
  defp get_obu_size_without_field(obu_info, full_data) do
    case obu_info.type do
      # Temporal delimiter has no payload
      @obu_temporal_delimiter ->
        {:ok, obu_info.header_bytes}

      # For other types, try to find next OBU boundary
      # This is heuristic and works when OBUs are back-to-back
      _ ->
        case find_next_obu_boundary(full_data, obu_info.header_bytes) do
          {:found, offset} -> {:ok, offset}
          :not_found -> {:ok, byte_size(full_data)}
        end
    end
  end

  # Find the next OBU boundary by scanning for valid OBU headers
  defp find_next_obu_boundary(data, start_offset) do
    scan_for_obu_boundary(data, start_offset)
  end

  defp scan_for_obu_boundary(data, offset) when offset >= byte_size(data) do
    :not_found
  end

  defp scan_for_obu_boundary(data, offset) do
    <<_::binary-size(^offset), rest::binary>> = data

    case rest do
      <<header::8, _::binary>> ->
        forbidden_bit = header >>> 7
        obu_type = header >>> 3 &&& 0x0F

        # Valid OBU: forbidden bit = 0, type in valid range
        if (forbidden_bit == 0 and obu_type in 1..8) or obu_type == 15 do
          {:found, offset}
        else
          scan_for_obu_boundary(data, offset + 1)
        end

      _ ->
        :not_found
    end
  end

  # Quick check if temporal unit contains a sequence header (indicates keyframe)
  defp contains_sequence_header?(data) do
    analyze_temporal_unit(data).sequence_header != nil
  end

  # Analyze temporal unit for presence of key OBU types
  defp analyze_temporal_unit(data) do
    initial = %{
      has_frame: false,
      has_frame_header: false,
      has_tile_group: false,
      has_metadata: false,
      sequence_header: nil
    }

    iterate_obus_with_data(data, initial, fn obu_type, obu_data, acc ->
      case obu_type do
        @obu_sequence_header ->
          %{acc | sequence_header: obu_data}

        @obu_frame ->
          %{acc | has_frame: true}

        @obu_frame_header ->
          %{acc | has_frame_header: true}

        @obu_tile_group ->
          %{acc | has_tile_group: true}

        @obu_metadata ->
          %{acc | has_metadata: true}

        _ ->
          acc
      end
    end)
  end

  # Like iterate_obus but passes both type and full OBU data to callback
  defp iterate_obus_with_data(data, acc, fun), do: iterate_obus_with_data_impl(data, acc, fun)

  defp iterate_obus_with_data_impl(<<>>, acc, _fun), do: acc

  defp iterate_obus_with_data_impl(data, acc, fun) do
    case get_obu_total_size(data) do
      {:ok, total_size} when total_size > 0 and total_size <= byte_size(data) ->
        <<obu_data::binary-size(^total_size), rest::binary>> = data

        case parse_obu_header(obu_data) do
          {:ok, obu_info} ->
            acc = fun.(obu_info.type, obu_data, acc)
            iterate_obus_with_data_impl(rest, acc, fun)

          {:error, _} ->
            acc
        end

      _ ->
        acc
    end
  end
end
