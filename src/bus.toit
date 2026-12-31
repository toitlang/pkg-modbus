// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import log
import monitor
import rs485
import net.tcp

import .exception
import .framer
import .protocol
import .protocol as protocol
import .station
import .transport
import .tcp
import .rs485

/**
Shared functionality of the Modbus buses.

Represents the physical line. Use $station to talk to servers on the bus.

See $Modbus and $SynchronousModbus.
*/
abstract class ModbusBase:
  static DEFAULT-TIMEOUT ::= Duration --ms=1_500

  logger_/log.Logger
  timeout_/Duration

  constructor --logger/log.Logger --timeout/Duration:
    logger_ = logger
    timeout_ = timeout

  /** Whether this bus is closed. */
  abstract is-closed -> bool

  /**
  Closes the bus.

  May be called multiple times.
  */
  abstract close -> none

  /**
  Creates a station object representing a device on the bus.

  A station (aka server or slave) is identified by the $unit-id. The "unit id" is also known as "station address" or
    "server address". For Modbus TCP, it should almost always be equal to $Station.IGNORED-UNIT-ID (the default).
    For Modbus RTU or Modbus ASCII, it needs to be set to the id of the server.

  If the id is 0 (the $Station.BROADCAST-UNIT-ID), then the station is assumed to be used for broadcast
    messages. In that case messages don't expect a response and "read" functions will fail. Use the
    $force-non-broadcast flag to use a station with id 0 as a regular station.
  */
  station -> Station
      unit-id/int=Station.IGNORED-UNIT-ID
      --logger/log.Logger=logger_
      --force-non-broadcast/bool=false:
    is-broadcast := unit-id == Station.BROADCAST-UNIT-ID and not force-non-broadcast
    return Station.from-bus_ this unit-id --logger=logger --is-broadcast=is-broadcast

  broadcast-station --logger/log.Logger -> Station:
    return Station.from-bus_ this Station.BROADCAST-UNIT-ID --logger=logger --is-broadcast

  abstract send_ --unit-id/int request/Request [deserialize-response] --is-broadcast/bool -> protocol.Response?

/**
The Modbus bus.

A read task processes incoming frames and pairs them with pending requests. Transports that support it
  can have multiple requests in flight.
*/
class Modbus extends ModbusBase:
  static DEFAULT-MAX-CONCURRENT-TRANSACTIONS ::= 16
  static DEFAULT-TIMEOUT ::= ModbusBase.DEFAULT-TIMEOUT

  transactions_/TransactionManager_ ::= ?

  /**
  Creates a Modbus bus.

  The $transport encapsulates the physical layer and the framing.
  The $max-concurrent-transactions specifies how many transactions can be in progress at the same time. For
    transports that don't support concurrent transactions (like RS-485), this parameter is ignored. If none
    is provided, uses $DEFAULT-MAX-CONCURRENT-TRANSACTIONS.

  The $auto-run parameter specifies whether the bus should start its read task automatically. This is the default,
    and there are few reasons why users would want to change this. If the $auto-run is false, users need to call
    $run explicitly.

  The $timeout is how long a request waits for its response.

  A $TransactionTransport needs a $SynchronousModbus.
  */
  constructor transport/Transport
      --auto-run=true
      --max-concurrent-transactions/int?=null
      --timeout/Duration=DEFAULT-TIMEOUT
      --logger/log.Logger=(log.default.with-name "modbus"):
    if transport is TransactionTransport: throw "INVALID_ARGUMENT"
    if not transport.supports-parallel-sessions:
      max-concurrent-transactions = 1
    else if not max-concurrent-transactions:
      max-concurrent-transactions = DEFAULT-MAX-CONCURRENT-TRANSACTIONS
    transactions_ = TransactionManager_ transport
        --logger=logger
        --max-concurrent-transactions=max-concurrent-transactions
        --auto-run=auto-run
    super --logger=logger --timeout=timeout

  /**
  Variant of $Modbus.constructor.
  Convenience constructor for creating a new TCP Modbus Client.
  */
  constructor.tcp socket/tcp.Socket
      --framer/Framer=TcpFramer
      --max-concurrent-transactions/int?=null
      --auto-run=true
      --timeout/Duration=DEFAULT-TIMEOUT:
    return Modbus
        TcpTransport socket --framer=framer
        --auto-run=auto-run
        --max-concurrent-transactions=max-concurrent-transactions
        --timeout=timeout

  /**
  Variant of $Modbus.constructor.
  Convenience constructor for creating a new RTU Modbus Client.
  */
  constructor.rtu rs485-bus/rs485.Rs485
      --framer/Framer=(RtuFramer --baud-rate=rs485-bus.baud-rate)
      --auto-run=true
      --timeout/Duration=DEFAULT-TIMEOUT:
    return Modbus
      Rs485Transport rs485-bus --framer=framer
      --auto-run=auto-run
      --timeout=timeout

  /**
  Variant of $Modbus.constructor.
  Convenience constructor for creating a new RTU Modbus Client.

  Deprecated. Use the constructor without `--baud_rate` instead.
  */
  constructor.rtu rs485-bus/rs485.Rs485
      --baud-rate/int
      --framer/Framer=(RtuFramer --baud-rate=baud-rate)
      --auto-run=true:
    return Modbus
      Rs485Transport rs485-bus --framer=framer
      --auto-run=auto-run

  is-closed -> bool:
    return transactions_.is-closed

  close -> none:
    transactions_.close

  send_ --unit-id/int request/Request [deserialize-response] --is-broadcast/bool -> protocol.Response?:
    if is-closed: throw "BUS_CLOSED"
    id := transactions_.enter
    try:
      frame := Frame --transaction-id=id --unit-id=unit-id --function-code=request.function-code --data=request.to-byte-array
      transactions_.write id frame
      response-frame/Frame? := null
      if is-broadcast: return null
      with-timeout timeout_:
        response-frame = transactions_.read id
      return deserialize-response.call response-frame
    finally:
      transactions_.leave id

  /**
  Runs the read loop.

  If the bus was created with the `--auto_run` flag set to true, then it's not necessary to call this function.

  The main reason to run this function would be to keep track of created tasks, or to handle errors better.
  */
  run:
    transactions_.run

/**
A Modbus bus without a read task.

Each request writes its frame and then reads the response in the caller's task, one request at a time.
  Nothing reads from the transport between requests, so the transport can share its line with other
  users. Mostly useful for transports that don't support parallel sessions (like RS-485).

If the transport is a $TransactionTransport, then its $TransactionTransport.do-transaction is called
  around each request and its response.
*/
class SynchronousModbus extends ModbusBase:
  static MAX-LATE-RESPONSES_ ::= 8

  transport_/Transport
  mutex_ ::= monitor.Mutex
  next-transaction-id_/int := 0
  // Whether a request didn't get its response, which might thus still arrive.
  is-missing-response_/bool := false
  is-closed_/bool := false

  /**
  Creates a synchronous Modbus bus.

  The transport encapsulates the physical layer and the framing.
  The $timeout is how long a request waits for its response.
  */
  constructor .transport_
      --timeout/Duration=ModbusBase.DEFAULT-TIMEOUT
      --logger/log.Logger=(log.default.with-name "modbus"):
    super --logger=logger --timeout=timeout

  is-closed -> bool:
    return is-closed_

  close -> none:
    if is-closed_: return
    is-closed_ = true
    transport_.close

  send_ --unit-id/int request/Request [deserialize-response] --is-broadcast/bool -> protocol.Response?:
    mutex_.do:
      if is-closed: throw "BUS_CLOSED"
      id := next-transaction-id_
      next-transaction-id_ = (id + 1) & Frame.TRANSACTION-ID-MASK
      frame := Frame --transaction-id=id --unit-id=unit-id --function-code=request.function-code --data=request.to-byte-array
      response-frame/Frame? := null
      exchange := :
        if is-missing-response_ and not transport_.supports-parallel-sessions:
          discard-late-responses_
        is-missing-response_ = not is-broadcast
        transport_.write frame
        if not is-broadcast:
          with-timeout timeout_:
            response-frame = read-response_ frame
          is-missing-response_ = false
      if transport_ is TransactionTransport:
        (transport_ as TransactionTransport).do-transaction exchange
      else:
        exchange.call
      if is-broadcast: return null
      return deserialize-response.call response-frame
    unreachable

  read-response_ request/Frame -> Frame:
    while true:
      frame := transport_.read
      if not frame: throw CLOSED-ERROR
      if frame.is-response-to_ request: return frame
      logger_.warn "unpaired response" --tags={
        "expected": request.transaction-id,
        "received": frame.transaction-id,
        "expected-unit-id": request.unit-id,
        "received-unit-id": frame.unit-id,
      }

  /**
  Discards the responses that arrived after their requests timed out.

  Nobody reads between the requests. Without a transaction id, the late response would be
    taken for the response of the next request. The response of that one would then be late
    again, and so on.
  */
  discard-late-responses_ -> none:
    MAX-LATE-RESPONSES_.repeat:
      exception := catch --unwind=(: it is not ModbusException and it != DEADLINE-EXCEEDED-ERROR):
        with-timeout --ms=2:
          if not transport_.read: return
      if exception == DEADLINE-EXCEEDED-ERROR: return

/**
A signal synchronization primitive.

This class is a partial copy of the 'Signal' class from the 'monitor' library. Older
  versions of Toit don't have that class yet, and for backwards compatilibity we thus
  copied it here.
*/
monitor Signal_:
  /** Waits until the $condition is satisfied. */
  wait [condition] -> none:
    await: condition.call

  /** Raises the signal, making waiters evaluate their condition. */
  raise -> none:


/**
A transaction manager.

Depending on the underlying transport and framing a different number of transactions are allowed to
  the server.
The transpaction manager keeps track of started transactions and assigns received responses to the
  correct transaction.
*/
class TransactionManager_:
  transport_/Transport
  logger_/log.Logger
  max-concurrent-transactions_/int?

  transactions_/Map ::= {:}
  signal_/Signal_ ::= Signal_

  run-task_ := null
  next-id_ := 0
  // The request of the most recent transaction. Null, if it hasn't been written yet, or is done.
  last-request_/Frame? := null
  closed_/bool := false
  read-loop-is-running_ := false

  constructor .transport_/Transport --logger/log.Logger --auto-run/bool --max-concurrent-transactions/int:
    logger_ = logger
    max-concurrent-transactions_ = max-concurrent-transactions

    // Run the read task, processing incoming data.
    if auto-run:
      run-task_ = task --background::
        e := catch: run
        try:
          if not closed_ and e and e != CLOSED-ERROR:
            logger_.error "error processing transport" --tags={"error": e}
        finally:
          run-task_ = null

  /**
  Starts a new transaction.
  */
  enter -> int:
    signal_.wait: transactions_.size < max-concurrent-transactions_
    // After a wrap-around the next ID could still be in use by a slow request.
    while transactions_.contains next-id_:
      next-id_ = (next-id_ + 1) & Frame.TRANSACTION-ID-MASK
    id := next-id_
    next-id_ = (id + 1) & Frame.TRANSACTION-ID-MASK
    transactions_[id] = null
    return id

  /**
  Ends the transaction with the given $id.

  If the manager later receives a message for this transaction it will be treated as an error.
  */
  leave id:
    last-request_ = null
    transactions_.remove id
    // Allow new transactions to start and error out transactions that are stuck in $get_frame.
    signal_.raise

  /**
  Reads a frame for the transaction with the given $id.
  */
  read id -> Frame:
    response := null
    signal_.wait:
      response = transactions_.get id --if-absent=: throw TRANSACTION-CLOSED-ERROR
      response != null
    if transactions_.contains id: transactions_[id] = null
    if response is not Frame: throw response
    return response

  /**
  Writes a frame for the transaction with the given $id.
  */
  write id/int frame/Frame -> none:
    assert: frame.transaction-id == id
    last-request_ = frame
    transport_.write frame

  dispatch_ frame-or-exception -> bool:
    transaction-id := ?
    if frame-or-exception is Frame:
      transaction-id = (frame-or-exception as Frame).transaction-id
    else if frame-or-exception is ModbusException:
      transaction-id = (frame-or-exception as ModbusException).transaction-id
    else:
      unreachable

    if transaction-id == Frame.NO-TRANSACTION-ID:
      // We are using a framer that doesn't support transactions.
      // That also means that there must be at most one transaction at a time.
      if transactions_.size > 1: throw "INVALID_STATE"
      if transactions_.is-empty:
        // Nobody is waiting anymore.
        return false
      if frame-or-exception is Frame:
        // Drop late responses, for example from a different station.
        if not last-request_ or not frame-or-exception.is-response-to_ last-request_: return false
      transaction-id = transactions_.keys.first

    // There should never be more than one response frame for a given transaction.
    if (transactions_.get transaction-id) != null: return false
    transactions_.update transaction-id --if-absent=(:return false): frame-or-exception
    signal_.raise
    return true

  /** Whether the transaction manager is closed. */
  is-closed -> bool:
    return closed_

  /**
  Closes the transaction manager.

  If there are existing transactions pending they are aborted with a $CLOSED-ERROR.
  */
  close:
    if closed_: return
    closed_ = true
    critical-do:
      // TODO(florian): should we close the transport even if we didn't create it?
      transport_.close
      // Terminate non-completed sessions with an closed error.
      transactions_.map --in-place: | _ frame |
        frame ? frame : CLOSED-ERROR
      signal_.raise
      if run-task_: run-task_.cancel

  run:
    if read-loop-is-running_: throw "RUN_ALREADY_RUNNING"
    if closed_: throw "BUS_CLOSED"
    read-loop-is-running_ = true
    try:
      while true:
        frame := null
        exception := catch --unwind=(: it is not ModbusException):
          frame = transport_.read
        if exception:
          if not dispatch_ exception:
            logger_.warn "exception: $exception"
        else if not frame:
          // Stop if transport was closed.
          logger_.debug "underlying transport closed the connection"
          return
        else if not dispatch_ frame:
          logger_.warn "unpaired response or multiple responses"
    finally:
      read-loop-is-running_ = false
      close

