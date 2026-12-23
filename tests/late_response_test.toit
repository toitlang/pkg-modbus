// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the TESTS_LICENSE file.

import expect show *
import io
import modbus
import modbus.framer as modbus
import modbus.tcp as modbus
import modbus.transport as modbus
import monitor

TIMEOUT ::= Duration --ms=50

/**
A serial line where each station answers with its own unit ID as register value,
  plus the address that was requested.
*/
class FakeLine implements modbus.Transport:
  responses_ ::= monitor.Channel 4
  /** The next response isn't sent, but stored in $late-response. */
  delay-next/bool := false
  late-response/modbus.Frame? := null

  supports-parallel-sessions -> bool: return false

  write frame/modbus.Frame -> none:
    response := modbus.Frame
        --transaction-id=modbus.Frame.NO-TRANSACTION-ID
        --unit-id=frame.unit-id
        --function-code=frame.function-code
        --data=#[2, frame.unit-id, frame.data[1]]
    if late-response:
      responses_.send late-response
      late-response = null
    if delay-next:
      delay-next = false
      late-response = response
    else:
      responses_.send response

  /** The late response arrives while nobody is waiting for a response. */
  send-late-response -> none:
    responses_.send late-response
    late-response = null
    // Give the read task, if there is one, time to handle it.
    sleep --ms=5

  read -> modbus.Frame?: return responses_.receive

  close -> none:

main:
  [
    :: modbus.Modbus it --timeout=TIMEOUT,
    :: modbus.SynchronousModbus it --timeout=TIMEOUT,
  ].do: | create/Lambda |
    test-late-response-between-requests create
    test-late-response-of-other-station create
  test-tcp-timeout-in-frame

test-late-response-between-requests create/Lambda:
  line := FakeLine
  bus/modbus.ModbusBase := create.call line
  holding := (bus.station 1).holding-registers

  line.delay-next = true
  expect-throw DEADLINE-EXCEEDED-ERROR: holding.read-single --address=1
  line.send-late-response
  expect-equals 0x102 (holding.read-single --address=2)
  expect-equals 0x103 (holding.read-single --address=3)
  bus.close

test-late-response-of-other-station create/Lambda:
  line := FakeLine
  bus/modbus.ModbusBase := create.call line

  line.delay-next = true
  expect-throw DEADLINE-EXCEEDED-ERROR:
    (bus.station 1).holding-registers.read-single --address=1
  // Station 1 answers when station 2 has already been asked.
  expect-equals 0x201 ((bus.station 2).holding-registers.read-single --address=1)
  expect-equals 0x202 ((bus.station 2).holding-registers.read-single --address=2)
  bus.close

class PartsReader extends io.Reader:
  parts_/Deque ::= Deque
  add part/ByteArray: parts_.add part
  read_ -> ByteArray?:
    while parts_.is-empty: sleep --ms=1
    return parts_.remove-first

/** A timeout in the middle of a frame doesn't affect the next frames. */
test-tcp-timeout-in-frame:
  bytes := #[0, 1, 0, 0, 0, 5, 1, 3, 2, 0x12, 0x34]
  framer := modbus.TcpFramer
  reader := PartsReader
  reader.add bytes[..9]
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=10: framer.read reader
  reader.add bytes[9..]
  frame := framer.read reader
  expect-equals 1 frame.transaction-id
  expect-equals 1 frame.unit-id
  expect-equals 3 frame.function-code
  expect-equals #[2, 0x12, 0x34] frame.data
