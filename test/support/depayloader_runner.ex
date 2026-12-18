defmodule Membrane.RTP.AV1.TestSupport.DepayloaderRunner do
  @moduledoc """
  Feeds packets from the reference packetizer into the depayloader callbacks
  without starting a pipeline.
  """

  alias Membrane.Buffer
  alias Membrane.RTP.AV1.Depayloader
  alias Membrane.RTP.AV1.Depayloader.State
  alias Membrane.RTP.AV1.TestSupport.Packetizer

  @type result :: %{actions: [tuple()], payloads: [binary()], state: State.t()}

  @doc """
  Runs the packets through `Depayloader.handle_buffer/4` in the given order.

  `state_fields` override fields of the initial state. Sequence header
  management is off by default, so that the output depends on reassembly only.
  """
  @spec run([Packetizer.packet()], keyword()) :: result()
  def run(packets, state_fields \\ []) do
    state = struct!(State, Keyword.merge([require_sequence_header: false], state_fields))

    {actions, state} =
      Enum.flat_map_reduce(packets, state, fn packet, state ->
        Depayloader.handle_buffer(:input, Packetizer.to_buffer(packet), %{}, state)
      end)

    payloads = for {:buffer, {:output, %Buffer{payload: payload}}} <- actions, do: payload

    %{actions: actions, payloads: payloads, state: state}
  end
end
