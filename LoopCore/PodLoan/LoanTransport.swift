//
//  LoanTransport.swift
//  LoopCore
//
//  How a loan message crosses between phone and watch: JSON of a `LoanEnvelope` under one
//  WatchConnectivity key. Unknown kinds and versions throw, and undecodable messages are nacked.
//

import Foundation
import HealthKit
import LoopKit

/// Wire constants shared by both apps.
public enum LoanProtocol {
    /// Bumped only for a change the other side could not survive. The apps are installed together, so a
    /// new field is required, not optional.
    public static let version = 1

    public static let userInfoKey = "podLoan"

    /// A large message's envelope travels zlib-compressed under this key instead (`compressAbove`), so a
    /// grant with slow retrospective correction's 72 h fits the urgent channel. Small ones stay plain JSON.
    public static let compressedUserInfoKey = "podLoanZ"
    static let compressAbove = 16 * 1024

    /// Whether a payload on the channel is loan traffic, in either form.
    public static func isLoanTransport(_ userInfo: [String: Any]) -> Bool {
        userInfo[userInfoKey] != nil || userInfo[compressedUserInfoKey] != nil
    }

    /// The envelope's JSON, from either form; nil when the payload is not ours.
    public static func envelopeData(fromTransport userInfo: [String: Any]) throws -> Data? {
        if let data = userInfo[userInfoKey] as? Data { return data }
        guard let compressed = userInfo[compressedUserInfoKey] as? Data else { return nil }
        do {
            return try (compressed as NSData).decompressed(using: .zlib) as Data
        } catch {
            throw LoanProtocolError.undecodable(seenVersion: nil)
        }
    }

    /// Dates as whole milliseconds since 1970.
    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        }
        return e
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let milliseconds = try decoder.singleValueContainer().decode(Int64.self)
            return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        }
        return d
    }
}

/// `seenVersion` is nil when the payload was not an envelope at all.
public enum LoanProtocolError: Error {
    case undecodable(seenVersion: Int?)
}

/// Every message the two apps exchange during a loan, in roughly the order a session uses them.
public enum LoanMessage: Equatable {
    case request(LoanRequest)
    case grant(LoanGrant)
    case takeoverComplete(TakeoverComplete)
    case takeoverFailed(TakeoverFailed)
    case doseRecordBatch(DoseRecordBatch)
    case handbackOffer(HandbackOffer)
    case handbackAck(HandbackAck)
    case revoke(Revoke)
    case statusQuery(StatusQuery)
    case statusReport(StatusReport)
    case nack(ProtocolNack)
    case denied(LoanDenied)
    // The phone has the Start request and is working on it.
    case requestReceived(RequestReceived)

    /// The watch's standing copy, outside any session.
    case dormantGrant(DormantGrant)
}

/// The version is checked before anything else is decoded.
public struct LoanEnvelope: Codable {
    public let protocolVersion: Int
    public let message: LoanMessage

    public init(message: LoanMessage) {
        self.protocolVersion = LoanProtocol.version
        self.message = message
    }

    private enum CodingKeys: String, CodingKey { case protocolVersion, kind, body }

    private enum Kind: String, Codable {
        case request, grant, takeoverComplete, takeoverFailed, doseRecordBatch
        case handbackOffer, handbackAck, revoke, statusQuery, statusReport, nack, denied
        case dormantGrant
        case requestReceived
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .protocolVersion)
        self.protocolVersion = version
        guard version == LoanProtocol.version else {
            throw LoanProtocolError.undecodable(seenVersion: version)
        }
        guard let kindString = try? c.decode(String.self, forKey: .kind),
              let kind = Kind(rawValue: kindString) else {
            throw LoanProtocolError.undecodable(seenVersion: version)
        }
        switch kind {
        case .request: self.message = .request(try c.decode(LoanRequest.self, forKey: .body))
        case .grant: self.message = .grant(try c.decode(LoanGrant.self, forKey: .body))
        case .takeoverComplete: self.message = .takeoverComplete(try c.decode(TakeoverComplete.self, forKey: .body))
        case .takeoverFailed: self.message = .takeoverFailed(try c.decode(TakeoverFailed.self, forKey: .body))
        case .doseRecordBatch: self.message = .doseRecordBatch(try c.decode(DoseRecordBatch.self, forKey: .body))
        case .handbackOffer: self.message = .handbackOffer(try c.decode(HandbackOffer.self, forKey: .body))
        case .handbackAck: self.message = .handbackAck(try c.decode(HandbackAck.self, forKey: .body))
        case .revoke: self.message = .revoke(try c.decode(Revoke.self, forKey: .body))
        case .statusQuery: self.message = .statusQuery(try c.decode(StatusQuery.self, forKey: .body))
        case .statusReport: self.message = .statusReport(try c.decode(StatusReport.self, forKey: .body))
        case .nack: self.message = .nack(try c.decode(ProtocolNack.self, forKey: .body))
        case .denied: self.message = .denied(try c.decode(LoanDenied.self, forKey: .body))
        case .dormantGrant: self.message = .dormantGrant(try c.decode(DormantGrant.self, forKey: .body))
        case .requestReceived: self.message = .requestReceived(try c.decode(RequestReceived.self, forKey: .body))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(protocolVersion, forKey: .protocolVersion)
        switch message {
        case .request(let m): try c.encode(Kind.request, forKey: .kind); try c.encode(m, forKey: .body)
        case .grant(let m): try c.encode(Kind.grant, forKey: .kind); try c.encode(m, forKey: .body)
        case .takeoverComplete(let m): try c.encode(Kind.takeoverComplete, forKey: .kind); try c.encode(m, forKey: .body)
        case .takeoverFailed(let m): try c.encode(Kind.takeoverFailed, forKey: .kind); try c.encode(m, forKey: .body)
        case .doseRecordBatch(let m): try c.encode(Kind.doseRecordBatch, forKey: .kind); try c.encode(m, forKey: .body)
        case .handbackOffer(let m): try c.encode(Kind.handbackOffer, forKey: .kind); try c.encode(m, forKey: .body)
        case .handbackAck(let m): try c.encode(Kind.handbackAck, forKey: .kind); try c.encode(m, forKey: .body)
        case .revoke(let m): try c.encode(Kind.revoke, forKey: .kind); try c.encode(m, forKey: .body)
        case .statusQuery(let m): try c.encode(Kind.statusQuery, forKey: .kind); try c.encode(m, forKey: .body)
        case .statusReport(let m): try c.encode(Kind.statusReport, forKey: .kind); try c.encode(m, forKey: .body)
        case .nack(let m): try c.encode(Kind.nack, forKey: .kind); try c.encode(m, forKey: .body)
        case .denied(let m): try c.encode(Kind.denied, forKey: .kind); try c.encode(m, forKey: .body)
        case .dormantGrant(let m): try c.encode(Kind.dormantGrant, forKey: .kind); try c.encode(m, forKey: .body)
        case .requestReceived(let m): try c.encode(Kind.requestReceived, forKey: .kind); try c.encode(m, forKey: .body)
        }
    }
}

extension LoanMessage {
    public func transportDictionary() throws -> [String: Any] {
        let data = try LoanProtocol.encoder.encode(LoanEnvelope(message: self))
        guard data.count > LoanProtocol.compressAbove else { return [LoanProtocol.userInfoKey: data] }
        return [LoanProtocol.compressedUserInfoKey: try (data as NSData).compressed(using: .zlib) as Data]
    }

    /// Urgent (`sendMessage`) for anything a person or a query is waiting through; bookkeeping stays
    /// queued (`transferUserInfo`), which survives a relaunch. A query and its answer are urgent: sent
    /// only queued, a watch back from off could wait out its query while the phone was reachable.
    public var isInteractiveHandshake: Bool {
        switch self {
        case .request, .grant, .denied, .nack, .revoke, .handbackOffer, .handbackAck,
             .takeoverComplete, .statusQuery, .statusReport, .requestReceived:
            return true
        case .takeoverFailed, .doseRecordBatch, .dormantGrant:
            return false
        }
    }

    /// Sent by the immediate path, and queued as well: a grant, its confirmation, a query and its answers,
    /// the report and the stop. An immediate message is lost if the sending app goes inactive before it
    /// is delivered: a lost query reads as silence, a lost stop leaves a watch looping beside the phone,
    /// and a lost confirmation lets the phone take back, after the lease, a pod the watch holds; the
    /// queued copy survives that. Nothing drops the later copy: a status report names the question it
    /// answers, so a late copy of an old answer cannot settle a newer question.
    public var ridesBothChannels: Bool {
        switch self {
        case .grant, .takeoverComplete, .statusQuery, .statusReport, .revoke:
            return true
        default:
            return false
        }
    }

    /// A queued message that carries everything an older queued one does replaces it. The watch's
    /// records go as the whole unacknowledged list each time, and an End's offer carries that list too,
    /// so only the newest needs to arrive. Without this, a watch out of the phone's reach for hours
    /// queues one copy per cycle, and when they meet again the phone works through them one at a time,
    /// with the End's offer queued behind them (loan of 2026-11-13: 80 queued, the End took 2 min 47 s).
    /// Records leave the watch's journal only when the phone acknowledges them, so a cancelled copy loses
    /// nothing. A queued offer replaces any older queued offer, as before.
    public func supersedesQueued(_ older: LoanMessage) -> Bool {
        switch (self, older) {
        case (.handbackOffer, .handbackOffer):
            return true
        case (.handbackOffer(let newer), .doseRecordBatch(let older)):
            return newer.epoch == older.epoch
        case (.doseRecordBatch(let newer), .doseRecordBatch(let older)):
            return newer.epoch == older.epoch
        default:
            return false
        }
    }

    public static func ridesBothChannels(transport userInfo: [String: Any]) -> Bool {
        (try? decode(fromTransport: userInfo))?.ridesBothChannels ?? false
    }

    /// The kind without decoding the body.
    public static func peekKind(transport userInfo: [String: Any]) -> String? {
        guard let data = try? LoanProtocol.envelopeData(fromTransport: userInfo) else { return nil }
        struct Peek: Decodable { let kind: String }
        return (try? JSONDecoder().decode(Peek.self, from: data))?.kind
    }

    /// Also applies the size limit: above 60 KB goes queued, since the urgent channel silently
    /// refuses payloads near 65 KB.
    public static func isInteractiveHandshake(transport userInfo: [String: Any]) -> Bool {
        if let data = (userInfo[LoanProtocol.userInfoKey] ?? userInfo[LoanProtocol.compressedUserInfoKey]) as? Data, data.count > 60_000 {
            return false
        }

        guard let message = try? decode(fromTransport: userInfo) else { return false }
        return message.isInteractiveHandshake
    }

    /// nil: not ours (the channel also carries stock traffic). Throws: ours but unreadable.
    public static func decode(fromTransport userInfo: [String: Any]) throws -> LoanMessage? {
        guard let data = try LoanProtocol.envelopeData(fromTransport: userInfo) else { return nil }
        do {
            return try LoanProtocol.decoder.decode(LoanEnvelope.self, from: data).message
        } catch let error as LoanProtocolError {
            throw error
        } catch {
            throw LoanProtocolError.undecodable(seenVersion: nil)
        }
    }
}

/// A loan message sent by Apple push, for a watch that started a loan without the phone and has
/// its own internet. The token is the phone's offline-start credential: it proves the message
/// comes from a loan grown from this phone's own standing copy.
public struct LoanPush: Equatable {
    public static let payloadKey = "sportMode"

    /// A push older than this changes nothing: by then the loan may be over.
    public static let maxAge: TimeInterval = .minutes(10)

    public let token: UUID
    public let sentAt: Date
    public let message: LoanMessage

    public init(token: UUID, sentAt: Date, message: LoanMessage) {
        self.token = token
        self.sentAt = sentAt
        self.message = message
    }

    /// Silent: the app is woken, nothing is shown.
    public func apnsPayload() throws -> [String: Any] {
        let envelope = try LoanProtocol.encoder.encode(LoanEnvelope(message: message))
        return ["aps": ["content-available": 1],
                Self.payloadKey: ["token": token.uuidString,
                                  "sentAt": Int64((sentAt.timeIntervalSince1970 * 1000).rounded()),
                                  "envelope": envelope.base64EncodedString()]]
    }

    /// Whether a push is ours, readable or not; anything else goes to the services.
    public static func isLoanPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[payloadKey] != nil
    }

    /// nil when the payload is not a readable loan push.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let body = userInfo[Self.payloadKey] as? [String: Any],
              let tokenText = body["token"] as? String, let token = UUID(uuidString: tokenText),
              let sentAt = (body["sentAt"] as? NSNumber)?.int64Value,
              let encoded = body["envelope"] as? String, let data = Data(base64Encoded: encoded),
              let message = try? LoanMessage.decode(fromTransport: [LoanProtocol.userInfoKey: data]) else { return nil }
        self.init(token: token, sentAt: Date(timeIntervalSince1970: Double(sentAt) / 1000), message: message)
    }
}

/// What the watch recorded in stock's stores during one loan (its dosing decisions, alert
/// history and device log), sent home once when the loan closes as one background file (`transferFile`).
/// Outside the envelope on purpose: a phone that does not know the file kind ignores it, where an
/// unknown envelope kind would be nacked; a phone that does not know a field ignores the field.
public struct LoanHistory: Codable {
    /// The file's `metadata["kind"]`, named when the file held only decisions.
    public static let fileKind = "loan.history"

    /// The loan the records belong to.
    public let epoch: Int
    public let decisions: [StoredDosingDecision]
    /// `AlertStore`'s records, each under its own sync identifier. Absent from an older watch's file.
    public let alerts: [SyncAlertObject]?
    /// `PersistentDeviceLog`'s lines, oldest first. Absent from an older watch's file.
    public let deviceLog: [LoanDeviceLogEntry]?

    public init(epoch: Int, decisions: [StoredDosingDecision], alerts: [SyncAlertObject] = [],
                deviceLog: [LoanDeviceLogEntry] = []) {
        self.epoch = epoch
        self.decisions = decisions
        self.alerts = alerts
        self.deviceLog = deviceLog
    }

    public var fileMetadata: [String: Any] { ["kind": Self.fileKind, "epoch": epoch] }

    /// A binary property list, as `DosingDecisionStore` stores each decision.
    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> LoanHistory {
        try PropertyListDecoder().decode(LoanHistory.self, from: data)
    }
}

/// One line of `PersistentDeviceLog`, whose `StoredDeviceLogEntry` is not Codable. The log gives
/// a line no identity of its own, so the whole line is its identity: two equal lines are one.
public struct LoanDeviceLogEntry: Codable, Hashable {
    /// `DeviceLogEntryType`'s raw value.
    public let type: String
    public let managerIdentifier: String
    public let deviceIdentifier: String?
    public let message: String
    public let timestamp: Date

    public init(_ entry: StoredDeviceLogEntry) {
        type = entry.type.rawValue
        managerIdentifier = entry.managerIdentifier
        deviceIdentifier = entry.deviceIdentifier
        message = entry.message
        timestamp = entry.timestamp
    }

    /// nil for a type this side does not know.
    public var storedEntry: StoredDeviceLogEntry? {
        DeviceLogEntryType(rawValue: type).map {
            StoredDeviceLogEntry(type: $0, managerIdentifier: managerIdentifier, deviceIdentifier: deviceIdentifier,
                                 message: message, timestamp: timestamp)
        }
    }
}
