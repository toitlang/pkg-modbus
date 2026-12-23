// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the TESTS_LICENSE file.

import expect show *
import io
import log
import modbus
import modbus.framer as modbus
import modbus.tcp as modbus
import modbus.transport as modbus
import monitor

REQUEST-COUNT ::= 0x10000 + 10

/**
A transport that answers read-holding-registers requests itself.

Requests and responses go through the $modbus.TcpFramer, so they only have
  the 16 bits for the transaction ID that Modbus TCP has.
*/
class FakeTransport implements modbus.Transport:
  framer_ ::= modbus.TcpFramer
  responses_ ::= monitor.Channel 4

  supports-parallel-sessions -> bool: return true

  write frame/modbus.Frame -> none:
    buffer := io.Buffer
    framer_.write frame buffer
    request := framer_.read (io.Reader buffer.bytes)
    responses_.send (modbus.Frame
        --transaction-id=request.transaction-id
        --unit-id=request.unit-id
        --function-code=request.function-code
        --data=#[2, request.data[0], request.data[1]])

  read -> modbus.Frame?:
    return responses_.receive

  close -> none:

main:
  // The transaction ID has 16 bits. A device that sends one request per second
  // needs all of them within a day.
  logger := log.default.with-level log.INFO-LEVEL
  test (modbus.Modbus FakeTransport --logger=logger)
  test (modbus.SynchronousModbus FakeTransport --logger=logger)

test bus/modbus.ModbusBase:
  holding := bus.station.holding-registers
  REQUEST-COUNT.repeat:
    address := it & 0xffff
    expect-equals address (holding.read-single --address=address)
  bus.close
