defmodule Membrane.RTP.AV1.TestSupport.DepayloaderRunner do
  @moduledoc """
  Feeds packets from the reference packetizer into the depayloader callbacks
  without starting a pipeline.
  """

  alias Membrane.Buffer
  alias Membrane.RTP.AV1.Depayloader
  alias Membrane.RTP.AV1.Depayloader.State
  alias Membrane.RTP.AV1.TestSupport.Packetizer

  @telemetry_prefix [:membrane_rtp_av1, :depayloader]
  @telemetry_events [:fragment_dropped, :keyframe_requested, :packet_loss]

  @reassembly_only [
    require_sequence_header: false,
    stream_format_sent: true,
    waiting_for_keyframe: true
  ]

  @typedoc """
  Outcome of a run.

  Fields:
  - `actions` - all actions returned by the depayloader, in order
  - `payloads` - payloads of the output buffers, in order
  - `loss_signals` - what the depayloader did to report a loss: the names of the
    `fragment_dropped`, `keyframe_requested` and `packet_loss` telemetry events it emitted
  - `state` - the depayloader state after the last packet
  """
  @type result :: %{
          actions: [tuple()],
          payloads: [binary()],
          loss_signals: [:fragment_dropped | :keyframe_requested | :packet_loss],
          state: State.t()
        }

  @doc """
  Runs the packets through `Depayloader.handle_buffer/4` in the given order.

  `state_fields` override fields of the initial state. By default sequence
  header management is off, the stream format counts as sent and a keyframe
  counts as requested. The output then depends on reassembly only: nothing is
  withheld for unknown dimensions and no keyframe is requested at the start.
  """
  @spec run([Packetizer.packet()], keyword()) :: result()
  def run(packets, state_fields \\ []) do
    state = struct!(State, Keyword.merge(@reassembly_only, state_fields))
    run_id = make_ref()

    :telemetry.attach_many(
      run_id,
      Enum.map(@telemetry_events, &(@telemetry_prefix ++ [&1])),
      &__MODULE__.forward_event/4,
      {self(), run_id}
    )

    {actions, state} =
      try do
        Enum.flat_map_reduce(packets, state, fn packet, state ->
          Depayloader.handle_buffer(:input, Packetizer.to_buffer(packet), %{}, state)
        end)
      after
        :telemetry.detach(run_id)
      end

    payloads = for {:buffer, {:output, %Buffer{payload: payload}}} <- actions, do: payload

    %{actions: actions, payloads: payloads, loss_signals: received_events(run_id), state: state}
  end

  @doc false
  # Telemetry handlers are global and run in the process that emits the event,
  # so events of depayloaders driven by other test processes are left out.
  def forward_event(event, _measurements, _metadata, {owner, run_id}) do
    if self() == owner, do: send(owner, {run_id, List.last(event)})
  end

  defp received_events(run_id) do
    receive do
      {^run_id, name} -> [name | received_events(run_id)]
    after
      0 -> []
    end
  end
end
