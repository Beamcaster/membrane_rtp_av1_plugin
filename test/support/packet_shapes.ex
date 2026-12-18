defmodule Membrane.RTP.AV1.TestSupport.PacketShapes do
  @moduledoc """
  Names for the packet layouts that tests select or avoid.

  All of them are legal under RFC 9628 section 4.4.
  """

  alias Membrane.RTP.AV1.TestSupport.Packetizer

  @doc """
  The packet starts with the continuation of an OBU and holds a length field
  or further OBU elements as well.
  """
  @spec continuation_with_length_or_more_elements?(Packetizer.packet()) :: boolean()
  def continuation_with_length_or_more_elements?(packet), do: packet.z == 1 and packet.w != 1

  @doc """
  The packet ends with the first fragment of an OBU and gives every element a
  length field.
  """
  @spec length_prefixed_first_fragment?(Packetizer.packet()) :: boolean()
  def length_prefixed_first_fragment?(packet) do
    packet.z == 0 and packet.y == 1 and packet.w == 0
  end

  @doc """
  The packet has neither of the two layouts above.
  """
  @spec plain?(Packetizer.packet()) :: boolean()
  def plain?(packet) do
    not continuation_with_length_or_more_elements?(packet) and
      not length_prefixed_first_fragment?(packet)
  end

  @doc """
  The packet holds complete OBUs and no fragment.
  """
  @spec whole_obus_only?(Packetizer.packet()) :: boolean()
  def whole_obus_only?(packet), do: packet.z == 0 and packet.y == 0

  @doc """
  The packet continues an OBU from the previous packet and leaves it
  unfinished for the next one.
  """
  @spec middle_fragment?(Packetizer.packet()) :: boolean()
  def middle_fragment?(packet), do: packet.z == 1 and packet.y == 1
end
