# Changelog

## 0.2.0

### Breaking changes

- Removed the `max_reorder_buffer` option of `Membrane.RTP.AV1.Depayloader`.
  It was never read. The depayloader does not reorder packets and expects a
  jitter buffer upstream. Callers that pass the option have to remove it.
- After a gap in RTP sequence numbers the depayloader discards the temporal
  unit of the next packet, unless that packet has N=1. With
  `require_sequence_header: true` it then waits for a keyframe, as it already
  did for the fragment losses it could detect.
- A packet whose OBU element lengths do not fit its payload is dropped together
  with its temporal unit. Before, the available bytes were used.

### Fixed

- A packet with Z=1 that also carries a length field or further OBU elements is
  split correctly. Before, the whole payload was appended to the fragmented OBU.
- A first fragment in a W=0 packet is joined with its continuation. Before, it
  was output as a complete OBU and its continuation was dropped.
- A lost middle fragment no longer yields an OBU joined from the fragments on
  both sides of the gap.
- A temporal unit that lost a packet of whole OBUs is no longer output.
- A loss after the first keyframe sends one keyframe request at once. Before,
  the depayloader waited for a keyframe without requesting it.
- Packets that arrive late or twice are dropped.
- Compilation warnings on Elixir 1.20.

### Added

- `[:membrane_rtp_av1, :depayloader, :packet_loss]` telemetry event.
- Property tests for the depayloader, based on a reference packetizer in
  `test/support`.
- `.tool-versions` with Elixir 1.20.5 and OTP 29.
