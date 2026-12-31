// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the TESTS_LICENSE file.

import expect show *
import io
import modbus
import modbus.framer as modbus
import modbus.transport as modbus
import monitor

/** A transport to a station with holding registers. */
class FakeTransport implements modbus.Transport:
  registers/List ::= List 32 0xffff
  responses_ ::= monitor.Channel 4

  supports-parallel-sessions -> bool: return false

  write frame/modbus.Frame -> none:
    address := io.BIG-ENDIAN.uint16 frame.data 0
    count := io.BIG-ENDIAN.uint16 frame.data 2
    data/ByteArray := ?
    if frame.function-code == 16:
      count.repeat: registers[address + it] = io.BIG-ENDIAN.uint16 frame.data (5 + it * 2)
      data = frame.data[..4]
    else:
      expect-equals 3 frame.function-code
      data = ByteArray 1 + count * 2
      data[0] = count * 2
      count.repeat: io.BIG-ENDIAN.put-uint16 data (1 + it * 2) registers[address + it]
    responses_.send (modbus.Frame
        --transaction-id=modbus.Frame.NO-TRANSACTION-ID
        --unit-id=frame.unit-id
        --function-code=frame.function-code
        --data=data)

  read -> modbus.Frame?: return responses_.receive

  close -> none:

main:
  transport := FakeTransport
  bus := modbus.Modbus transport
  holding := (bus.station 1).holding-registers

  ["t", "to", "toi", "toit"].do: | str/string |
    holding.write-string --address=1 str
    expect-equals str (holding.read-string --address=1 --character-count=str.size)
    bytes := str.to-byte-array
    holding.write-byte-array --address=8 bytes
    expect-equals bytes (holding.read-byte-array --address=8 --byte-count=bytes.size)

  holding.write-string --address=1 "toi"
  expect-equals [0xffff, 't' << 8 | 'o', 'i' << 8] transport.registers[..3]

  // Unsigned values with the most-significant bit set.
  holding.write-uint32 --address=1 0xffff_fffe
  expect-equals 0xffff_fffe (holding.read-uint32 --address=1)
  expect-equals -2 (holding.read-int32 --address=1)

  bus.close
