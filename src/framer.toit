// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io

class Frame:
  static NO-TRANSACTION-ID ::= -1

  /** The bits that transports have for the transaction id. Ids wrap around. */
  static TRANSACTION-ID-MASK ::= 0xFFFF

  /**
  The transaction id of the frame.

  This id is not strictly part of the specification and only used in some transports.
  However, it is convenient to store it together with the frame.

  In cases where no transaction ID is used, the value is ignored.
  */
  transaction-id/int

  /**
  The unit id (aka "station address" or "server address").
  Can be 0 for broadcast, and 255 if it should be ignored (typically for Modbus TCP).
  */
  unit-id/int

  /**
  The function code of the transaction.

  See Modbus Application Protocol V1.1b3, Section 6.
  */
  function-code/int

  /** The data. */
  data/ByteArray

  constructor --.transaction-id --.unit-id --.function-code --.data:

  /** Whether this frame can be the response to the given $request. */
  is-response-to_ request/Frame -> bool:
    if transaction-id != NO-TRANSACTION-ID: return transaction-id == request.transaction-id
    // Without transaction ids, only the unit id tells whether this is the late response of
    // another station.
    // A request for one of the special ids can be answered by any station.
    if request.unit-id == 0 or request.unit-id == 255: return true
    return unit-id == request.unit-id

interface Framer:
  read reader/io.Reader -> Frame?
  write frame/Frame writer

