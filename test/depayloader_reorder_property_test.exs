defmodule Membrane.RTP.AV1.Depayloader.ReorderPropertyTest do
  @moduledoc """
  Records that the `max_reorder_buffer` option has no effect: the depayloader
  handles packets in arrival order whatever its value.

  The test says nothing about whether the depayloader should reorder packets.
  It has to be removed or rewritten once the option is used or dropped.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Membrane.RTP.AV1.TestSupport.{DepayloaderRunner, Generators}

  @moduletag :capture_log

  setup do
    Logger.put_process_level(self(), :error)
  end

  property "the result for swapped packets is the same for every max_reorder_buffer" do
    check all(scenario <- Generators.stream_with_adjacent_swap(), max_runs: 500) do
      [small, medium, large] =
        for size <- [1, 10, 100] do
          scenario.received
          |> DepayloaderRunner.run(max_reorder_buffer: size)
          |> without_option()
        end

      assert medium == small
      assert large == small
    end
  end

  defp without_option(result) do
    %{result | state: %{result.state | max_reorder_buffer: nil}}
  end
end
