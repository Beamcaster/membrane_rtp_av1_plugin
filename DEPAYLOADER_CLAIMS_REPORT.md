# Depayloader claims: test report

Date: 2026-12-18. Code under test: `lib/membrane/rtp/av1/depayloader.ex` at
commit `6129ee1` (`main` of Beamcaster/membrane_rtp_av1_plugin).

Two claims about `Membrane.RTP.AV1.Depayloader` were checked with tests. Both
are confirmed. The tests also found one bug the claims did not mention and one
further consequence of the second claim.

The findings below describe the depayloader as it was at that commit, and the
line numbers refer to it. The section "Status after the fixes" says what has
changed since.

## Status after the fixes

| Finding | Status | Fixed by |
|---|---|---|
| Claim 1: a Z=1 packet is taken as one fragment | Fixed | Reassembly commit |
| A first fragment in a W=0 packet is taken as a complete OBU | Fixed | Reassembly commit |
| Claim 2a: a lost middle fragment yields a corrupt OBU | Fixed | Loss commit |
| A unit that lost a packet of whole OBUs is output anyway | Fixed | Loss commit |
| Claim 2b: `max_reorder_buffer` is never used | Option removed | Option commit |

- The reassembly commit, "Split RTP payloads into OBU elements before applying
  Z and Y", splits the payload into OBU elements by W alone, then applies Z to
  the first element and Y to the last. A packet whose element lengths do not
  fit its payload is dropped.
- The loss commit, "Track RTP sequence numbers and drop temporal units damaged
  by loss", tracks RTP sequence numbers. After a gap the temporal unit of the
  next packet is discarded, unless its first packet has N=1. A packet that
  arrives late or twice is dropped. A new `packet_loss` telemetry event reports
  the gap, and the existing keyframe handling for packet loss applies.
- All tests pass and none is tagged `:known_bug` any more. The loss tests now
  state the exact output for any valid packing.
- The option commit, "Remove the unused max_reorder_buffer option", removes
  the `max_reorder_buffer` option. The depayloader does not
  reorder: it relies on a jitter buffer upstream and drops late packets.
  Callers that pass the option have to stop doing so.

Two limits remain by design:

- When the last packet of a unit is lost, the following unit is dropped too,
  unless it starts with N=1. Nothing in the packets tells a receiver whether
  that unit lost its first packets.
- A loss before the first packet the depayloader ever sees cannot be noticed.

## Summary

| Finding | Verdict | Cause |
|---|---|---|
| Claim 1: a Z=1 packet is taken as one fragment | Confirmed | `depayloader.ex:317-318` |
| A first fragment in a W=0 packet is taken as a complete OBU | New | `depayloader.ex:395-397`, `:413` |
| Claim 2a: a lost middle fragment yields a corrupt OBU with no error | Confirmed | `depayloader.ex:195-196`, `:687-691`, `:713-715` |
| A unit that lost a packet of whole OBUs is output anyway | New, same cause as 2a | `depayloader.ex:195-196` |
| Claim 2b: `max_reorder_buffer` is never used | Confirmed | `depayloader.ex:91`, `:173` |

## How the tests work

- `test/support/packetizer.ex` is a reference packetizer written from RFC 9628
  section 4. It shares no code with `lib/`. It also computes the expected
  output: a temporal delimiter followed by each OBU with its size field set.
- `test/support/generators.ex` generates OBUs and valid packings of them.
- `test/support/depayloader_runner.ex` feeds packets into
  `Depayloader.handle_buffer/4` without a pipeline and records the output and
  the loss signals (`fragment_dropped` and `keyframe_requested` telemetry).
- `test/reference_packetizer_test.exs` checks the packetizer against bytes
  worked out by hand.

Before the fixes, tests that asserted the correct behaviour and failed were
tagged `:known_bug`: 11 of 192 tests failed, all of them tagged.

A calibration property passes: without fragmentation, every temporal unit
comes out unchanged for any W. So the failures below are not caused by the
harness or by plain aggregation.

## Claim 1: Z=1 packets

Claim: the whole payload of a Z=1 packet is treated as one fragment, so
complete OBUs after the fragment are glued onto it with their length fields.

Confirmed. `extract_obus_from_rtp_payload` returns `{:fragment, payload}` for
every Z=1 packet without looking at W (`depayloader.ex:317-318`).

Smallest example: the frame `<<0x30, 1, 2, 3, 4>>` split after 3 bytes,
followed by the frame header `<<0x18, 9>>` in the packet of the tail.

- Packet A: `<<0x50, 0x30, 1, 2>>` (Z=0 Y=1 W=1)
- Packet B: `<<0xA0, 2, 3, 4, 0x18, 9>>` (Z=1 Y=0 W=2, marker)
- Expected: `<<0x12, 0, 0x32, 4, 1, 2, 3, 4, 0x1A, 1, 9>>`
- Actual: `<<0x12, 0, 0x32, 7, 1, 2, 2, 3, 4, 0x18, 9>>`

The output is one 7-byte OBU that holds the head, the length byte `2`, the
tail and all of the second OBU.

The same cause covers two more layouts: a Z=1 packet with W=0 and a single
element (the length field ends up inside the OBU), and a Z=1 Y=1 packet with
more than one element.

Control: the same fragmentation passes when each fragment is alone in a W=1
packet.

## New: first fragment in a W=0 packet

With W=0 every OBU element has a length field, including a last element that
is a fragment (Y=1). The depayloader reads that length, sees that it fits the
packet, and takes the fragment for a complete OBU (`depayloader.ex:413`,
`:395-397`). Reassembly never starts. The continuation packet is then dropped
as "last OBU fragment without matching first fragment" (`depayloader.ex:700`).

Smallest example: the frame `<<0x30, 1, 2, 3, 4>>` split after 3 bytes.

- Packet A: `<<0x40, 3, 0x30, 1, 2>>` (Z=0 Y=1 W=0)
- Packet B: `<<0x90, 3, 4>>` (Z=1 Y=0 W=1, marker)
- Expected: `<<0x12, 0, 0x32, 4, 1, 2, 3, 4>>`
- Actual: `<<0x12, 0, 0x32, 2, 1, 2>>`

A truncated OBU is output and packet loss is reported where there was none.
W=0 is the only option for a packet with more than three elements.

Control: a first fragment in a packet that gives W as the element count
passes, with whole OBUs before it.

## These two are the only reassembly faults found

A property over any valid packing fails. A property over packings that contain
neither packet layout passes at 500 runs.

In a sample of 20000 generated temporal units, the output was wrong exactly
when one of the two layouts was present:

| Z=1 packet with W other than 1 | Z=0 Y=1 W=0 packet | Units | Output correct |
|---|---|---|---|
| no | no | 6795 | all |
| no | yes | 949 | none |
| yes | no | 8117 | none |
| yes | yes | 4139 | none |

2059 of the 6795 correct units contained a fragmented OBU. In 8000 streams of
several units, a wrongly handled unit never damaged the units around it.

## Claim 2a: packet loss

Claim: sequence numbers are never checked, so a lost middle fragment produces
a corrupt OBU with no error.

Confirmed. `handle_buffer` reads only the marker and the timestamp
(`depayloader.ex:195-196`). `sequence_number` does not occur in `lib/`. A
Z=1 packet is appended to the pending fragment whenever the timestamp matches
(`depayloader.ex:687-691`, `:713-715`).

Smallest example, in the default configuration: after a keyframe, the frame
`<<0x30, 1, 2, 3, 4, 5, 6, 7, 8>>` is sent as three fragments with sequence
numbers 1, 2, 3. Number 2 never arrives.

- Received: `<<0x50, 0x30, 1, 2>>` (seq 1) and `<<0x90, 6, 7, 8>>` (seq 3, marker)
- Expected: no output for this temporal unit
- Actual: `<<0x12, 0, 0x0A, 5, 0, 0, 0, 0, 0, 0x32, 5, 1, 2, 6, 7, 8>>`

The frame OBU has 5 bytes instead of 8. No `fragment_dropped` telemetry is
emitted, no keyframe is requested, and `keyframe_established` stays true.

One packet was dropped from each of 20000 generated streams. The streams avoid
the two layouts above, so the outcome is due to the loss alone.

| Lost packet | Scenarios | Corrupt OBU output | Loss signal | Unit output with whole OBUs missing |
|---|---|---|---|---|
| Middle fragment | 1652 | 1652 | 0 | 0 |
| First fragment | 2426 | 0 | 2426 | 1248 |
| Last fragment | 2465 | 0 | 1650 | 725 |
| Packet of whole OBUs | 13457 | 0 | 0 | 3482 |

A property confirms the first column for the other three rows: losing a packet
that is not a middle fragment never yields an OBU that was not sent.

## New: units output after losing whole OBUs

The last row of the table: when a packet of complete OBUs is lost, the unit is
often output without them and without any loss signal.

Smallest example, in the default configuration: after a keyframe, a frame is
sent as three packets (frame header, tile group, tile group) with sequence
numbers 1, 2, 3. Number 2 never arrives. The unit is output with the cached
sequence header, the frame header and the second tile group only.

Tests for this case are tagged `:known_bug`. Units that lose a first or last
fragment are also sometimes output incomplete; no test covers that.

## Claim 2b: `max_reorder_buffer`

Claim: the option is never used.

Confirmed. The option is declared and stored (`depayloader.ex:91`, `:173`) and
read nowhere. A property swaps two neighbouring packets of one temporal unit
and runs the depayloader with the option at 1, 10 and 100: actions and final
state are identical.

In a sample of 20000 such streams the result was identical for the three
values every time, and the output never equalled the in-order output. A loss
signal fired in 11006 cases.

This property recorded the behaviour at the time. It was removed together with
the option.

## Tests that failed before the fixes

`test/depayloader_reassembly_property_test.exs`:

- a Z=1 packet with a length field or further OBU elements (1 test, 2 properties)
- a first fragment in a W=0 packet (1 test, 1 property)
- any valid packing yields every temporal unit as it went in (1 property)

`test/depayloader_loss_property_test.exs`:

- a lost middle fragment (1 test, 1 property)
- a lost packet that held whole OBUs (1 test, 1 property)
- any one lost packet never yields an OBU that was not sent (1 property)

## Limits of this check

- The numbers in the tables come from one-off sample runs, not from the test
  suite. They vary slightly from run to run; the pattern does not.
- Generated units have at most 6 OBUs, payloads of at most 48 bytes and at most
  4 fragments per OBU. OBU types are 1, 3, 4, 5 and 6.
- The properties run with `require_sequence_header: false`, so that keyframe
  gating does not hide reassembly results. Only the fixed loss examples use the
  default configuration.
- Loss is one packet per stream. Reordering is one swap of neighbours.
- The depayloader is driven through its callbacks, not through a pipeline with
  a jitter buffer.
- The N bit is 0 in generated packets.
- The pin operator in bitstring sizes was compiled on Elixir 1.19.6 and 1.20.5
  only. `mix.exs` allows 1.15 and later; the 1.15 documentation shows the same
  form, and 1.16 to 1.18 were not tried.
