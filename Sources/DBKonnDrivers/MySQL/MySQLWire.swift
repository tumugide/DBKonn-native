import DBKonnCore
import Foundation
import MySQLNIO
import NIOCore

// MySQLNIO's own query commands lose what a database browser needs: column
// metadata for an empty result, and the OK packet's affected-row count and
// status flags. Its OK-packet decoder also reads the trailing info string
// using the *server's* capabilities rather than the negotiated ones, so an
// UPDATE's "Rows matched: …" can fail to decode. These two commands speak
// COM_QUERY and COM_STMT_PREPARE/EXECUTE directly and run through
// MySQLNIO's public command pipeline, reusing its handshake, TLS, and
// authentication.

/// One statement's outcome, still in wire form.
struct MySQLRawResult {
    var columns: [MySQLProtocol.ColumnDefinition41] = []
    var rows: [[ByteBuffer?]] = []
    var format: MySQLData.Format
    var affectedRows: UInt64?
    var status: MySQLProtocol.StatusFlags = []
    /// Whether any result set (even one with zero rows) came back.
    var hasResultSet = false
    /// The row cap was reached; rows past it were dropped unread.
    var truncated = false
    /// The server aborted the statement (after the cap, `KILL QUERY`), so
    /// `status` was never delivered.
    var interrupted = false
}

enum MySQLWire {
    /// The fields of an OK packet (or a `0xFE`-headed one ending a result
    /// set under `CLIENT_DEPRECATE_EOF`) that DBKonn uses. The info string
    /// after them is deliberately not read.
    static func readOK(_ packet: inout MySQLPacket) throws -> (affectedRows: UInt64, status: MySQLProtocol.StatusFlags) {
        _ = packet.payload.readInteger(as: UInt8.self)
        guard let affected = readLengthEncoded(&packet.payload),
              readLengthEncoded(&packet.payload) != nil,  // last insert id
              let status = packet.payload.readInteger(endianness: .little, as: UInt16.self)
        else { throw DBKonnError.driver("Malformed OK packet from the MySQL server") }
        return (affected, MySQLProtocol.StatusFlags(rawValue: status))
    }

    static func readLengthEncoded(_ buffer: inout ByteBuffer) -> UInt64? {
        switch buffer.readInteger(as: UInt8.self) {
        case .none: nil
        case 0xFC?: buffer.readInteger(endianness: .little, as: UInt16.self).map(UInt64.init)
        case 0xFD?: buffer.readBytes(length: 3).map { $0.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        case 0xFE?: buffer.readInteger(endianness: .little, as: UInt64.self)
        case let byte?: UInt64(byte)
        }
    }

    static func writeLengthEncoded(_ value: UInt64, into buffer: inout ByteBuffer) {
        switch value {
        case ..<251: buffer.writeInteger(UInt8(value))
        case ..<(1 << 16):
            buffer.writeInteger(UInt8(0xFC))
            buffer.writeInteger(UInt16(value), endianness: .little)
        case ..<(1 << 24):
            buffer.writeInteger(UInt8(0xFD))
            buffer.writeBytes([UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF)])
        default:
            buffer.writeInteger(UInt8(0xFE))
            buffer.writeInteger(value, endianness: .little)
        }
    }

    static func serverError(_ packet: inout MySQLPacket, _ capabilities: MySQLProtocol.CapabilityFlags) -> DBKonnError {
        guard let error = try? packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: capabilities) else {
            return .driver("The MySQL server returned an unreadable error")
        }
        var message = error.errorMessage
        message += " (MySQL \(error.errorCode.rawValue)"
        if let state = error.sqlState { message += ", SQLSTATE \(state)" }
        message += ")"
        // 1317 = ER_QUERY_INTERRUPTED, what KILL QUERY produces.
        return error.errorCode.rawValue == 1317 ? .query("Query cancelled") : .query(message)
    }

    /// Whether an ERR packet is ER_QUERY_INTERRUPTED (1317).
    static func isQueryInterrupted(_ packet: MySQLPacket, _ capabilities: MySQLProtocol.CapabilityFlags) -> Bool {
        var copy = packet
        let error = try? copy.decode(MySQLProtocol.ERR_Packet.self, capabilities: capabilities)
        return error?.errorCode.rawValue == 1317
    }

    static func packet(_ build: (inout ByteBuffer) -> Void) -> MySQLPacket {
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        build(&buffer)
        return MySQLPacket(payload: buffer)
    }

    /// `0xFE` with a short payload ends a result set; a data row can begin
    /// with `0xFE` only when it is at least 16 MiB.
    static func isEndOfRows(_ packet: MySQLPacket) -> Bool {
        packet.isEOF && packet.payload.readableBytes < 0xFF_FFFF
    }
}

// MARK: - COM_QUERY

/// A text-protocol query: runs anything, including statements that cannot be
/// prepared (`USE`, `CREATE TRIGGER`, `LOCK TABLES`, …).
final class MySQLTextQuery: MySQLCommand, @unchecked Sendable {
    // Only touched on the connection's event loop, and read by the caller
    // after the command's future completes.
    private enum State { case awaitingResponse, columns(remaining: Int), rows, done }
    private var state = State.awaitingResponse
    private let sql: String
    private var capturing = true
    private var columnCount = 0
    private(set) var result = MySQLRawResult(format: .text)
    private let maxRows: Int?
    private let onTruncate: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - maxRows: keep at most this many rows of the first result set; the
    ///     rest are skipped undecoded.
    ///   - onTruncate: called once, on the event loop, when a row past the cap
    ///     arrives — the driver uses it to `KILL QUERY` so the server stops
    ///     producing rows. The resulting 1317 error then ends the command
    ///     successfully.
    init(sql: String, maxRows: Int? = nil, onTruncate: (@Sendable () -> Void)? = nil) {
        self.sql = sql
        self.maxRows = maxRows
        self.onTruncate = onTruncate
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        MySQLCommandState(response: [MySQLWire.packet {
            $0.writeInteger(UInt8(0x03))
            $0.writeString(sql)
        }])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        if packet.isError {
            state = .done
            if result.truncated, MySQLWire.isQueryInterrupted(packet, capabilities) {
                result.interrupted = true
                result.hasResultSet = true
                return MySQLCommandState(done: true)
            }
            throw MySQLWire.serverError(&packet, capabilities)
        }
        switch state {
        case .awaitingResponse:
            if packet.isOK {
                let ok = try MySQLWire.readOK(&packet)
                result.affectedRows = (result.affectedRows ?? 0) + ok.affectedRows
                return finish(ok.status)
            }
            guard let count = MySQLWire.readLengthEncoded(&packet.payload), count > 0 else {
                throw DBKonnError.driver("Malformed result set header from the MySQL server")
            }
            columnCount = Int(count)
            state = .columns(remaining: columnCount)
        case .columns(let remaining):
            let column = try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: capabilities)
            if capturing { result.columns.append(column) }
            state = remaining > 1 ? .columns(remaining: remaining - 1) : .rows
        case .rows:
            if MySQLWire.isEndOfRows(packet) {
                let ok = try MySQLWire.readOK(&packet)
                if capturing { result.hasResultSet = true }
                // Keep the first result set; later ones (from a procedure)
                // are drained so the connection stays in sync.
                capturing = false
                return finish(ok.status)
            }
            if capturing {
                if let maxRows, result.rows.count >= maxRows {
                    if !result.truncated {
                        result.truncated = true
                        onTruncate?()
                    }
                } else {
                    let row = try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: columnCount)
                    result.rows.append(row.values)
                }
            }
        case .done:
            throw DBKonnError.driver("Unexpected packet from the MySQL server")
        }
        return MySQLCommandState()
    }

    private func finish(_ status: MySQLProtocol.StatusFlags) -> MySQLCommandState {
        result.status = status
        if status.contains(.SERVER_MORE_RESULTS_EXISTS) {
            state = .awaitingResponse
            return MySQLCommandState()
        }
        state = .done
        return MySQLCommandState(done: true)
    }
}

// MARK: - COM_STMT_PREPARE / EXECUTE

/// A server-side prepared statement, so bound values never touch the SQL
/// text. Closes the statement whatever happens.
final class MySQLPreparedQuery: MySQLCommand, @unchecked Sendable {
    private enum State {
        case prepareResponse
        case prepareParams(remaining: Int)
        case prepareColumns(remaining: Int)
        case executeResponse
        case executeColumns(remaining: Int)
        case rows
        case done
    }

    private var state = State.prepareResponse
    private let sql: String
    private let binds: [RowValue]
    private var statementID: UInt32?
    private var preparedColumns = 0
    private var capturing = true
    private var currentColumns: [MySQLProtocol.ColumnDefinition41] = []
    /// A problem found at PREPARE_OK, reported once the server has finished
    /// sending the statement's metadata — replying early would desync.
    private var deferredError: DBKonnError?
    private(set) var result = MySQLRawResult(format: .binary)

    private let maxRows: Int?
    private let onTruncate: (@Sendable () -> Void)?

    /// `maxRows` and `onTruncate` work as in ``MySQLTextQuery``.
    init(sql: String, binds: [RowValue], maxRows: Int? = nil, onTruncate: (@Sendable () -> Void)? = nil) {
        self.sql = sql
        self.binds = binds
        self.maxRows = maxRows
        self.onTruncate = onTruncate
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        MySQLCommandState(response: [MySQLWire.packet {
            $0.writeInteger(UInt8(0x16))
            $0.writeString(sql)
        }])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        if packet.isError {
            if result.truncated, MySQLWire.isQueryInterrupted(packet, capabilities) {
                result.interrupted = true
                result.hasResultSet = true
                return close(error: nil)
            }
            return fail(MySQLWire.serverError(&packet, capabilities))
        }
        switch state {
        case .prepareResponse:
            let ok = try packet.decode(MySQLProtocol.COM_STMT_PREPARE_OK.self, capabilities: capabilities)
            statementID = ok.statementID
            if Int(ok.numParams) != binds.count {
                deferredError = .query(
                    "The statement has \(ok.numParams) placeholder(s) but \(binds.count) value(s) were bound")
            }
            preparedColumns = Int(ok.numColumns)
            if ok.numParams > 0 {
                state = .prepareParams(remaining: Int(ok.numParams))
            } else if ok.numColumns > 0 {
                state = .prepareColumns(remaining: Int(ok.numColumns))
            } else {
                return execute()
            }
        case .prepareParams(let remaining):
            if remaining > 1 {
                state = .prepareParams(remaining: remaining - 1)
            } else if preparedColumns > 0 {
                state = .prepareColumns(remaining: preparedColumns)
            } else {
                return execute()
            }
        case .prepareColumns(let remaining):
            if remaining > 1 {
                state = .prepareColumns(remaining: remaining - 1)
            } else {
                return execute()
            }
        case .executeResponse:
            if packet.isOK {
                let ok = try MySQLWire.readOK(&packet)
                result.affectedRows = (result.affectedRows ?? 0) + ok.affectedRows
                return finish(ok.status)
            }
            guard let count = MySQLWire.readLengthEncoded(&packet.payload), count > 0 else {
                return fail(.driver("Malformed result set header from the MySQL server"))
            }
            currentColumns = []
            state = .executeColumns(remaining: Int(count))
        case .executeColumns(let remaining):
            currentColumns.append(try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: capabilities))
            state = remaining > 1 ? .executeColumns(remaining: remaining - 1) : .rows
            if case .rows = state, capturing { result.columns = currentColumns }
        case .rows:
            if MySQLWire.isEndOfRows(packet) {
                let ok = try MySQLWire.readOK(&packet)
                if capturing { result.hasResultSet = true }
                capturing = false
                return finish(ok.status)
            }
            if capturing, let maxRows, result.rows.count >= maxRows {
                if !result.truncated {
                    result.truncated = true
                    onTruncate?()
                }
            } else {
                let row = try Self.decodeBinaryRow(&packet.payload, columns: currentColumns)
                if capturing { result.rows.append(row) }
            }
        case .done:
            throw DBKonnError.driver("Unexpected packet from the MySQL server")
        }
        return MySQLCommandState()
    }

    private func execute() -> MySQLCommandState {
        if let deferredError { return fail(deferredError) }
        state = .executeResponse
        let packet = MySQLWire.packet { buffer in
            buffer.writeInteger(UInt8(0x17))
            buffer.writeInteger(statementID ?? 0, endianness: .little)
            buffer.writeInteger(UInt8(0))  // CURSOR_TYPE_NO_CURSOR
            buffer.writeInteger(UInt32(1), endianness: .little)  // iteration count
            guard !binds.isEmpty else { return }
            var nullBitmap = [UInt8](repeating: 0, count: (binds.count + 7) / 8)
            for (i, value) in binds.enumerated() where value.isNull {
                nullBitmap[i / 8] |= 1 << (i % 8)
            }
            buffer.writeBytes(nullBitmap)
            buffer.writeInteger(UInt8(1))  // new-params-bound flag
            for value in binds {
                buffer.writeInteger(Self.typeCode(value))
                buffer.writeInteger(UInt8(0))  // signed
            }
            for value in binds { Self.writeValue(value, into: &buffer) }
        }
        return MySQLCommandState(response: [packet], resetSequence: true)
    }

    private func finish(_ status: MySQLProtocol.StatusFlags) -> MySQLCommandState {
        result.status = status
        if status.contains(.SERVER_MORE_RESULTS_EXISTS) {
            state = .executeResponse
            return MySQLCommandState()
        }
        return close(error: nil)
    }

    private func fail(_ error: DBKonnError) -> MySQLCommandState {
        close(error: error)
    }

    private func close(error: (any Error)?) -> MySQLCommandState {
        state = .done
        guard let statementID else { return MySQLCommandState(done: true, error: error) }
        self.statementID = nil
        let close = MySQLWire.packet {
            $0.writeInteger(UInt8(0x19))
            $0.writeInteger(statementID, endianness: .little)
        }
        // COM_STMT_CLOSE has no reply.
        return MySQLCommandState(response: [close], done: true, resetSequence: true, error: error)
    }

    // MARK: Binary protocol values

    private static func typeCode(_ value: RowValue) -> UInt8 {
        switch value {
        case .null: 0x06
        case .bool: 0x01  // TINY
        case .integer: 0x08  // LONGLONG
        case .float: 0x05  // DOUBLE
        case .text, .json: 0xFD  // VAR_STRING
        case .binary: 0xFC  // BLOB
        }
    }

    private static func writeValue(_ value: RowValue, into buffer: inout ByteBuffer) {
        switch value {
        case .null:
            break
        case .bool(let b):
            buffer.writeInteger(UInt8(b ? 1 : 0))
        case .integer(let i):
            buffer.writeInteger(i, endianness: .little)
        case .float(let f):
            buffer.writeInteger(f.bitPattern, endianness: .little)
        case .text, .json:
            let bytes = Array(value.displayText.utf8)
            MySQLWire.writeLengthEncoded(UInt64(bytes.count), into: &buffer)
            buffer.writeBytes(bytes)
        case .binary(let data):
            MySQLWire.writeLengthEncoded(UInt64(data.count), into: &buffer)
            buffer.writeBytes(data)
        }
    }

    /// A binary-protocol row: `0x00`, a NULL bitmap offset by two bits, then
    /// each non-NULL value in its type's encoding.
    static func decodeBinaryRow(
        _ buffer: inout ByteBuffer, columns: [MySQLProtocol.ColumnDefinition41]
    ) throws -> [ByteBuffer?] {
        let malformed = DBKonnError.driver("Malformed row from the MySQL server")
        guard buffer.readInteger(as: UInt8.self) == 0,
              let bitmap = buffer.readBytes(length: (columns.count + 9) / 8)
        else { throw malformed }
        return try columns.enumerated().map { i, column in
            let bit = i + 2
            if bitmap[bit / 8] & (1 << (bit % 8)) != 0 { return nil }
            let length: Int
            switch column.columnType {
            case .tiny: length = 1
            case .short, .year: length = 2
            case .long, .int24, .float: length = 4
            case .longlong, .double: length = 8
            case .date, .datetime, .timestamp, .time, .newdate, .timestamp2, .datetime2, .time2:
                guard let n = buffer.readInteger(as: UInt8.self) else { throw malformed }
                length = Int(n)
            default:
                guard let n = MySQLWire.readLengthEncoded(&buffer) else { throw malformed }
                length = Int(n)
            }
            guard let slice = buffer.readSlice(length: length) else { throw malformed }
            return slice
        }
    }
}
