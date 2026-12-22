defmodule Membrane.RTP.AV1.Depayloader.ReorderPropertyTest do
  @moduledoc """
  Checks what the depayloader does with packets that arrive out of order.

  The depayloader does not reorder. A packet that arrives late is dropped and
  the temporal unit it belongs to is not output.

  The first packet of a stream is never one of the swapped ones. Nothing tells
  a receiver that the first packet it sees came late.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators}

  @moduletag :capture_log

  setup do
    Logger.put_process_level(self(), :error)
  end

  property "two swapped packets cost the temporal unit they belong to and no other" do
    check all(scenario <- Generators.stream_with_adjacent_swap(), max_runs: 500) do
      result = DepayloaderRunner.run(scenario.received)

      expected =
        scenario.units
        |> List.delete_at(scenario.swapped_unit)
        |> Enum.map(& &1.expected)

      assert result.payloads == expected
      assert :packet_loss in result.loss_signals
    end
  end

  property "a packet that arrives twice changes nothing" do
    check all(
            units <- Generators.stream(),
            packets = Enum.flat_map(units, & &1.packets),
            index <- integer(0..(length(packets) - 1)),
            max_runs: 500
          ) do
      {before, [repeated | rest]} = Enum.split(packets, index)
      result = DepayloaderRunner.run(before ++ [repeated, repeated | rest])

      assert result.payloads == Enum.map(units, & &1.expected)
      assert result.loss_signals == []
    end
  end
end
