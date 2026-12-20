import Foundation
import LoopKit

public class UnfinalizedDose {
    public typealias RawValue = [String: Any]

    private let logger = MedtrumLogger(category: "UnfinalizedDose")

    public let type: DoseType
    public let startDate: Date
    public let estimatedEndDate: Date
    public let value: Double
    public let insulinType: InsulinType?
    public let automatic: Bool
    public var decisionId: UUID?

    public enum FinishReason: String {
        /// The patch reported the bolus complete, with what it delivered - or the temp basal ran its course
        case completed
        /// Stopped on our request: a cancelled bolus, a temp basal cancelled, replaced or suspended
        case cancelled
        /// The bolus was over by the time we heard from the patch again, and we never saw how it ended
        case completionNotSeen
        /// The patch session ended under it. Its record is unreachable, so it is finalized at once.
        case interrupted
    }

    public enum Confirmation: String {
        case confirmed
        /// Its command went out and no usable answer came back: the patch may or may not be delivering it. Never sent
        /// again. A bolus is reported running, counted in full, until a notification shows it delivering or its
        /// deadline passes. A temp basal is kept unreported (`MedtrumPumpState.unconfirmedTempBasal`) until a status
        /// or its record shows it ran, or every record the patch told of long enough after it ended at the latest was
        /// read.
        case uncertain
    }

    /// A running bolus's end is estimated, and an end we never saw extrapolated, at this rate. Patches were seen
    /// delivering at 0.77–1.67 U/min, so on a slow patch the estimated end is early: 3 U ran about 55 s past it at
    /// 0.77 U/min. Deadlines go by `deadlineBolusUnitsPerMinute`, not this.
    static let observedBolusUnitsPerMinute = 1.0

    /// What a bolus's deadline assumes the patch delivers at least - slow patches reach 0.77 U/min - plus
    /// `deliveryGrace`. Only matters once the link was lost: a late deadline costs nothing in insulin.
    static let deadlineBolusUnitsPerMinute = 0.5
    static let deliveryGrace: TimeInterval = .minutes(2)

    public struct RecordedPart: Equatable {
        public let sequence: Int
        public let patchId: UInt64
        public let start: Date
        public let end: Date
        public let delivered: Double

        public init(sequence: Int, patchId: UInt64, start: Date, end: Date, delivered: Double) {
            self.sequence = sequence
            self.patchId = patchId
            self.start = start
            self.end = end
            self.delivered = delivered
        }

        init?(rawValue: [String: Any]) {
            guard let sequence = rawValue["sequence"] as? Int, let patchId = rawValue["patchId"] as? Int,
                  let start = rawValue["start"] as? Date, let end = rawValue["end"] as? Date,
                  let delivered = rawValue["delivered"] as? Double
            else {
                return nil
            }
            self.init(sequence: sequence, patchId: UInt64(patchId), start: start, end: end, delivered: delivered)
        }

        var rawValue: [String: Any] {
            ["sequence": sequence, "patchId": Int(patchId & 0xFFFF), "start": start, "end": end, "delivered": delivered]
        }
    }

    public private(set) var deliveredUnits: Double = 0
    public private(set) var pumpStartTime: Date?
    public private(set) var finishReason: FinishReason?
    public private(set) var finishedAt: Date?
    public private(set) var observedEndDate: Date?
    public private(set) var lastProgressAt: Date?
    public private(set) var lastProgressUnits: Double?
    public private(set) var lastProgressUptime: TimeInterval?
    public private(set) var recordMatchDisabled = false
    public private(set) var statusDelivery: Double?
    public private(set) var statusDeliveryReceivedAt: Date?
    public private(set) var recordedParts: [RecordedPart] = []
    public private(set) var endedOpen = false
    public private(set) var endRecord: Int?
    public private(set) var patchEndTime: Date?
    public private(set) var endReadLastRecord: Int?
    public private(set) var endReadPatchEnd: Date?
    public private(set) var endReadAwaitsRecord = false
    public private(set) var finalDeliveredUnits: Double?
    public private(set) var finalEndDate: Date?
    public private(set) var finalizedAt: Date?
    public private(set) var confirmation: Confirmation = .confirmed
    public private(set) var uncertaintyReported = false
    public private(set) var sessionEndAlertPending = false
    public private(set) var sentAt: Date?
    public private(set) var sentUptime: TimeInterval?
    public private(set) var writtenAt: Date?
    public private(set) var writtenUptime: TimeInterval?
    public private(set) var sequenceAtSend: Int?
    public private(set) var sequencePatchId: Int?
    public private(set) var recordSequence: Int?
    public private(set) var answeredRecordTaken = false
    public private(set) var recordsReadThrough: Int?
    public private(set) var possibleRecord: Int?
    public private(set) var priorSegmentStart: Date?
    public private(set) var laterSegmentStart: Date?
    public private(set) var shownRunningFrom: Date?
    public private(set) var stopUnansweredAt: Date?
    public private(set) var basalBefore: Date?
    public private(set) var basalBeforeOnPatch: Date?
    public private(set) var firstSegmentUncertain = false

    public var isFinished: Bool {
        finishedAt != nil
    }

    public var isFinalized: Bool {
        finalEndDate != nil
    }

    /// Serialises transitions and `rawValue`; single-property reads are not locked.
    private let lock = NSLock()

    public init(
        units: Double,
        duration: TimeInterval,
        activationType: BolusActivationType,
        insulinType: InsulinType?,
        confirmation: Confirmation = .confirmed,
        startDate: Date = Date.now
    ) {
        type = .bolus
        value = units
        self.startDate = startDate
        estimatedEndDate = startDate.addingTimeInterval(duration)
        self.insulinType = insulinType
        automatic = activationType.isAutomatic

        self.confirmation = confirmation
    }

    public init(basalRate: Double, insulinType: InsulinType?, startDate: Date = Date.now) {
        type = .basal
        value = basalRate
        self.startDate = startDate
        estimatedEndDate = startDate
        self.insulinType = insulinType
        automatic = false
    }

    public init(
        tempRate: Double,
        duration: TimeInterval,
        insulinType: InsulinType?,
        automatic: Bool,
        confirmation: Confirmation = .confirmed,
        startDate: Date = Date.now
    ) {
        type = .tempBasal
        value = tempRate
        self.startDate = startDate
        self.insulinType = insulinType
        estimatedEndDate = startDate.addingTimeInterval(duration)
        self.automatic = automatic

        self.confirmation = confirmation
    }

    public init(suspendStartTime: Date) {
        type = .suspend
        value = 0
        startDate = suspendStartTime
        estimatedEndDate = startDate
        automatic = false
        insulinType = nil
    }

    public init(resumeStartTime: Date, insulinType: InsulinType?) {
        type = .resume
        value = 0
        startDate = resumeStartTime
        estimatedEndDate = startDate
        self.insulinType = insulinType
        automatic = false
    }

    public init?(rawValue: RawValue) {
        if let rawType = rawValue["type"] as? DoseType.RawValue, let type = DoseType(rawValue: rawType) {
            self.type = type
        } else {
            logger.warning("Couldn't convert type")
            return nil
        }

        if let value = rawValue["value"] as? Double {
            self.value = value
        } else {
            logger.warning("Couldn't convert value")
            return nil
        }

        if let rawStartDate = rawValue["startDate"] as? Date {
            startDate = rawStartDate
        } else {
            logger.warning("Couldn't convert startDate")
            return nil
        }

        if let rawEstimatedEndDate = rawValue["estimatedEndDate"] as? Date {
            estimatedEndDate = rawEstimatedEndDate
        } else {
            logger.warning("Couldn't convert estimatedEndDate")
            return nil
        }

        if let rawDeliveredUnits = rawValue["deliveredUnits"] as? Double {
            self.deliveredUnits = rawDeliveredUnits
        } else {
            logger.warning("Couldn't convert deliveredUnits")
            return nil
        }

        if let rawInsulinType = rawValue["insulinType"] as? InsulinType.RawValue,
           let insulinType = InsulinType(rawValue: rawInsulinType)
        {
            self.insulinType = insulinType
        } else {
            insulinType = nil
        }

        if let rawAutomatic = rawValue["automatic"] as? Bool {
            automatic = rawAutomatic
        } else {
            logger.warning("Couldn't convert automatic")
            return nil
        }

        decisionId = (rawValue["decisionId"] as? String).flatMap(UUID.init(uuidString:))
        self.pumpStartTime = rawValue["pumpStartTime"] as? Date
        self.finishReason = (rawValue["finishReason"] as? FinishReason.RawValue).flatMap(FinishReason.init(rawValue:))
        self.finishedAt = rawValue["finishedAt"] as? Date
        self.observedEndDate = rawValue["observedEndDate"] as? Date
        self.lastProgressAt = rawValue["lastProgressAt"] as? Date
        self.lastProgressUnits = rawValue["lastProgressUnits"] as? Double
        self.recordMatchDisabled = rawValue["recordMatchDisabled"] as? Bool ?? false
        if let statusDeliveryReceivedAt = rawValue["statusDeliveryReceivedAt"] as? Date,
           let statusDelivery = rawValue["statusDelivery"] as? Double
        {
            self.statusDelivery = statusDelivery
            self.statusDeliveryReceivedAt = statusDeliveryReceivedAt
        }

        self.recordedParts = (rawValue["recordedParts"] as? [[String: Any]])?.compactMap(RecordedPart.init(rawValue:)) ?? []
        self.endedOpen = rawValue["endedOpen"] as? Bool ?? false
        self.endRecord = rawValue["endRecord"] as? Int
        self.patchEndTime = rawValue["patchEndTime"] as? Date
        self.endReadLastRecord = rawValue["endReadLastRecord"] as? Int
        self.endReadPatchEnd = rawValue["endReadPatchEnd"] as? Date
        self.endReadAwaitsRecord = rawValue["endReadAwaitsRecord"] as? Bool ?? false

        if let finalEndDate = rawValue["finalEndDate"] as? Date {
            self.finalEndDate = finalEndDate
            self.finalDeliveredUnits = rawValue["finalDeliveredUnits"] as? Double
            self.finalizedAt = rawValue["finalizedAt"] as? Date
        }

        self.confirmation = (rawValue["confirmation"] as? Confirmation.RawValue).flatMap(Confirmation.init(rawValue:)) ??
            .confirmed
        self.uncertaintyReported = rawValue["uncertaintyReported"] as? Bool ?? false
        self.sessionEndAlertPending = rawValue["sessionEndAlertPending"] as? Bool ?? false
        self.sentAt = rawValue["sentAt"] as? Date ?? (type == .bolus ? startDate : nil)
        self.writtenAt = rawValue["writtenAt"] as? Date
        self.sequenceAtSend = rawValue["sequenceAtSend"] as? Int
        self.sequencePatchId = rawValue["sequencePatchId"] as? Int
        self.recordSequence = rawValue["recordSequence"] as? Int
        self.answeredRecordTaken = rawValue["answeredRecordTaken"] as? Bool ?? false
        self.recordsReadThrough = rawValue["recordsReadThrough"] as? Int
        self.possibleRecord = rawValue["possibleRecord"] as? Int
        self.priorSegmentStart = rawValue["priorSegmentStart"] as? Date
        self.laterSegmentStart = rawValue["laterSegmentStart"] as? Date
        self.shownRunningFrom = rawValue["shownRunningFrom"] as? Date
        self.stopUnansweredAt = rawValue["stopUnansweredAt"] as? Date
        self.basalBefore = rawValue["basalBefore"] as? Date
        self.basalBeforeOnPatch = rawValue["basalBeforeOnPatch"] as? Date
        self.firstSegmentUncertain = rawValue["firstSegmentUncertain"] as? Bool ?? false
    }

    /// Read under the lock, so a stored dose is never half-way through a transition.
    public var rawValue: RawValue {
        transition { encoded }
    }

    private var encoded: RawValue {
        var raw: RawValue = [:]

        raw["type"] = type.rawValue
        raw["value"] = value
        raw["startDate"] = startDate
        raw["estimatedEndDate"] = estimatedEndDate
        raw["deliveredUnits"] = self.deliveredUnits
        raw["insulinType"] = insulinType?.rawValue
        raw["automatic"] = automatic
        raw["decisionId"] = decisionId?.uuidString
        raw["pumpStartTime"] = self.pumpStartTime
        raw["finishReason"] = self.finishReason?.rawValue
        raw["finishedAt"] = self.finishedAt
        raw["observedEndDate"] = self.observedEndDate
        raw["lastProgressAt"] = self.lastProgressAt
        raw["lastProgressUnits"] = self.lastProgressUnits
        if self.recordMatchDisabled {
            raw["recordMatchDisabled"] = true
        }
        raw["statusDelivery"] = self.statusDelivery
        raw["statusDeliveryReceivedAt"] = self.statusDeliveryReceivedAt
        if !self.recordedParts.isEmpty {
            raw["recordedParts"] = self.recordedParts.map(\.rawValue)
        }
        if self.endedOpen {
            raw["endedOpen"] = true
        }
        raw["endRecord"] = self.endRecord
        raw["patchEndTime"] = self.patchEndTime
        raw["endReadLastRecord"] = self.endReadLastRecord
        raw["endReadPatchEnd"] = self.endReadPatchEnd
        if self.endReadAwaitsRecord {
            raw["endReadAwaitsRecord"] = true
        }
        raw["finalDeliveredUnits"] = self.finalDeliveredUnits
        raw["finalEndDate"] = self.finalEndDate
        raw["finalizedAt"] = self.finalizedAt
        if self.confirmation != .confirmed {
            raw["confirmation"] = self.confirmation.rawValue
        }
        if self.uncertaintyReported {
            raw["uncertaintyReported"] = true
        }
        if self.sessionEndAlertPending {
            raw["sessionEndAlertPending"] = true
        }
        raw["sentAt"] = self.sentAt
        raw["writtenAt"] = self.writtenAt
        raw["sequenceAtSend"] = self.sequenceAtSend
        raw["sequencePatchId"] = self.sequencePatchId
        raw["recordSequence"] = self.recordSequence
        if self.answeredRecordTaken {
            raw["answeredRecordTaken"] = true
        }
        raw["recordsReadThrough"] = self.recordsReadThrough
        raw["possibleRecord"] = self.possibleRecord
        raw["priorSegmentStart"] = self.priorSegmentStart
        raw["laterSegmentStart"] = self.laterSegmentStart
        raw["shownRunningFrom"] = self.shownRunningFrom
        raw["stopUnansweredAt"] = self.stopUnansweredAt
        raw["basalBefore"] = self.basalBefore
        raw["basalBeforeOnPatch"] = self.basalBeforeOnPatch
        if self.firstSegmentUncertain {
            raw["firstSegmentUncertain"] = true
        }

        return raw
    }

    func isSameDose(as other: UnfinalizedDose) -> Bool {
        type == other.type && startDate == other.startDate
    }

    // MARK: - Transitions

    private func transition<Outcome>(_ change: () -> Outcome) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        return change()
    }

    @discardableResult private func raiseDeliveredAfterEnd(to delivered: Double) -> Bool {
        guard isFinished, !isFinalized, delivered > deliveredUnits else {
            return false
        }
        deliveredUnits = delivered
        return true
    }

    func noteCommand(
        sentAt: Date,
        uptime: TimeInterval?,
        sequence: Int,
        patchId: Int? = nil,
        priorSegmentStart: Date? = nil,
        basalBefore: Date? = nil,
        basalBeforeOnPatch: Date? = nil
    ) {
        transition {
            self.basalBeforeOnPatch = basalBeforeOnPatch
            self.sentAt = sentAt
            self.sentUptime = uptime
            self.sequenceAtSend = sequence
            self.sequencePatchId = patchId
            self.priorSegmentStart = priorSegmentStart
            self.basalBefore = basalBefore
        }
    }

    func noteWritten(at: Date, uptime: TimeInterval?) {
        transition {
            self.writtenAt = at
            self.writtenUptime = uptime
        }
    }

    func noteAnswer(recordSequence: Int, pumpStartTime: Date? = nil) {
        transition {
            self.recordSequence = recordSequence
            self.pumpStartTime = pumpStartTime
        }
    }

    func noteAnsweredRecordTaken() -> Bool {
        transition {
            guard type == .bolus, !self.isFinalized, !self.answeredRecordTaken else {
                return false
            }
            self.answeredRecordTaken = true
            return true
        }
    }

    func noteRecordRead(_ sequence: Int) {
        transition {
            guard let sequenceAtSend = self.sequenceAtSend, sequence == (self.recordsReadThrough ?? sequenceAtSend) + 1 else {
                return
            }
            self.recordsReadThrough = sequence
        }
    }

    func notePossibleRecord(_ sequence: Int) {
        transition {
            self.possibleRecord = self.possibleRecord ?? sequence
        }
    }

    func noteLaterSegment(startingAt start: Date) {
        transition {
            self.laterSegmentStart = min(self.laterSegmentStart ?? start, start)
        }
    }

    func noteShownRunning(from start: Date) {
        transition {
            self.shownRunningFrom = self.shownRunningFrom ?? start
        }
    }

    @discardableResult func setPumpStartTime(_ time: Date) -> Bool {
        transition { () -> Bool in
            guard !self.isFinished, self.pumpStartTime == nil else {
                return false
            }
            self.pumpStartTime = time
            return true
        }
    }

    func forgetPumpStartTime() {
        transition {
            guard type != .tempBasal, type != .bolus else {
                return
            }
            self.pumpStartTime = nil
        }
    }

    @discardableResult func disableRecordMatch() -> Bool {
        transition { () -> Bool in
            guard !self.isFinished, !self.recordMatchDisabled else {
                return false
            }
            self.recordMatchDisabled = true
            return true
        }
    }

    @discardableResult func markStopUnanswered(at time: Date) -> Bool {
        transition { () -> Bool in
            guard type == .tempBasal, !self.isFinished else {
                return false
            }
            self.stopUnansweredAt = time
            return true
        }
    }

    @discardableResult func clearStopUnanswered() -> Bool {
        transition { () -> Bool in
            guard self.stopUnansweredAt != nil else {
                return false
            }
            self.stopUnansweredAt = nil
            return true
        }
    }

    @discardableResult func noteStatusDelivery(_ delivered: Double, receivedAt: Date) -> Bool {
        transition { () -> Bool in
            guard type == .tempBasal, !self.isFinished,
                  self.statusDeliveryReceivedAt.map({ receivedAt > $0 }) ?? true
            else {
                return false
            }
            self.statusDelivery = delivered
            self.statusDeliveryReceivedAt = receivedAt
            return true
        }
    }

    @discardableResult func keepRecordedPart(_ part: RecordedPart) -> Bool {
        transition { () -> Bool in
            guard type == .tempBasal, !self.isFinalized, !self.isFinished || self.endedOpen,
                  !self.recordedParts.contains(where: { $0.sequence == part.sequence })
            else {
                return false
            }
            self.recordedParts.append(part)
            return true
        }
    }

    func noteSessionEndAlertPending() {
        transition {
            self.sessionEndAlertPending = true
        }
    }

    func takeSessionEndAlert() -> Bool {
        transition { () -> Bool in
            guard self.sessionEndAlertPending else {
                return false
            }
            self.sessionEndAlertPending = false
            return true
        }
    }

    func noteUncertaintyReported() -> Bool {
        transition { () -> Bool in
            guard self.confirmation == .uncertain, !self.uncertaintyReported else {
                return false
            }
            self.uncertaintyReported = true
            return true
        }
    }

    @discardableResult func updateProgress(
        delivered: Double,
        at now: Date = Date.now,
        uptime: TimeInterval? = nil
    ) -> (taken: Bool, confirmed: Bool) {
        transition { () -> (taken: Bool, confirmed: Bool) in
            guard !self.isFinished else {
                raiseDeliveredAfterEnd(to: delivered)
                return (false, false)
            }
            guard delivered >= self.deliveredUnits else {
                return (false, false)
            }
            if delivered != self.lastProgressUnits {
                self.lastProgressAt = now
                self.lastProgressUnits = delivered
                self.lastProgressUptime = uptime
            }
            self.deliveredUnits = delivered
            let confirmed = self.confirmation != .confirmed
            self.confirmation = .confirmed
            return (true, confirmed)
        }
    }

    @discardableResult func finish(
        _ reason: FinishReason,
        deliveredUnits delivered: Double? = nil,
        endedAt: Date?,
        at now: Date = Date.now
    ) -> Bool {
        transition { () -> Bool in
            guard !self.isFinished, !self.isFinalized else {
                if let delivered {
                    raiseDeliveredAfterEnd(to: delivered)
                }
                return false
            }
            if let delivered, delivered > self.deliveredUnits {
                self.deliveredUnits = delivered
            }
            self.finishReason = reason
            self.finishedAt = now
            self.observedEndDate = endedAt
            if reason == .completed, type == .bolus {
                self.confirmation = .confirmed
            }
            return true
        }
    }

    func markFirstSegmentUncertain() {
        transition {
            self.firstSegmentUncertain = true
        }
    }

    func noteEndRecord(_ record: Int) {
        transition {
            guard !self.isFinished, !self.isFinalized else {
                return
            }
            self.endRecord = record
        }
    }

    @discardableResult func endOpen(at endedAt: Date, patchEnd: Date?, endRecord: Int?, at now: Date = Date.now) -> Bool {
        transition { () -> Bool in
            guard type == .tempBasal, !self.isFinished, !self.isFinalized else {
                return false
            }
            self.finishReason = endedAt >= estimatedEndDate ? .completed : .cancelled
            self.finishedAt = now
            self.observedEndDate = endedAt
            self.endedOpen = true
            self.endRecord = endRecord
            self.patchEndTime = patchEnd
            return true
        }
    }

    func noteEndRead(lastRecord: Int, patchEnd: Date?) {
        transition {
            guard type == .tempBasal, self.isFinished, !self.isFinalized, !self.endedOpen else {
                return
            }
            self.endReadLastRecord = lastRecord
            self.endReadPatchEnd = patchEnd
            self.endReadAwaitsRecord = false
        }
    }

    func noteEndAwaitsRecord(patchEnd: Date?) {
        transition {
            guard type == .tempBasal, self.isFinished, !self.isFinalized, !self.endedOpen else {
                return
            }
            self.endReadLastRecord = nil
            self.endReadPatchEnd = patchEnd
            self.endReadAwaitsRecord = true
        }
    }

    @discardableResult func raiseAfterEnd(to delivered: Double) -> Bool {
        transition { () -> Bool in
            raiseDeliveredAfterEnd(to: delivered)
        }
    }

    @discardableResult func confirmAfterEnd(delivered: Double) -> Bool {
        transition { () -> Bool in
            guard self.isFinished, !self.isFinalized else {
                return false
            }
            let raised = raiseDeliveredAfterEnd(to: delivered)
            let confirmed = self.confirmation != .confirmed
            self.confirmation = .confirmed
            return raised || confirmed
        }
    }

    @discardableResult func finalize(deliveredUnits delivered: Double?, endDate: Date? = nil, at now: Date = Date.now) -> Bool {
        transition { () -> Bool in
            guard !self.isFinalized else {
                return false
            }
            let entry = closingEntry(deliveredUnits: delivered ?? fallbackDeliveredUnits, endDate: endDate, now: now)
            self.finalDeliveredUnits = entry.deliveredUnits
            self.finalEndDate = entry.endDate
            self.finalizedAt = now
            self.recordedParts = []
            return true
        }
    }

    // MARK: - Reports

    public func toDoseEntry(isMutable: Bool = false, endDate: Date = Date.now) -> DoseEntry {
        switch type {
        case .bolus:
            guard isFinished else {
                return bolusDoseEntry(
                    isMutable: isMutable,
                    endDate: isMutable ? estimatedEndDate : endDate,
                    deliveredUnits: isMutable ? nil : deliveredUnits
                )
            }

            let delivered: Double? = isMutable && countsInFull ? nil : deliveredUnits
            return bolusDoseEntry(
                isMutable: isMutable,
                endDate: bolusEnd(delivered: delivered ?? value),
                deliveredUnits: delivered
            )

        case .basal:
            return DoseEntry(
                type: .basal,
                startDate: startDate,
                value: roundBasalRate(value),
                unit: .unitsPerHour,
                decisionId: decisionId,
                insulinType: insulinType
            )

        case .tempBasal:
            let actualEndDate: Date
            if isFinished {
                actualEndDate = tempBasalEnd()
            } else if isMutable {
                actualEndDate = estimatedEndDate
            } else {
                actualEndDate = min(endDate, estimatedEndDate)
            }

            return tempBasalDoseEntry(
                isMutable: isMutable,
                endDate: actualEndDate,
                deliveredUnits: isMutable ? nil : estimatedTempBasalDelivery(until: actualEndDate)
            )

        case .suspend:
            return DoseEntry(
                suspendDate: startDate,
                automatic: automatic
            )

        case .resume:
            return DoseEntry(
                resumeDate: startDate,
                insulinType: insulinType,
                automatic: automatic
            )
        }
    }

    private func closingEntry(deliveredUnits delivered: Double, endDate: Date?, now: Date) -> DoseEntry {
        switch type {
        case .bolus:
            return bolusDoseEntry(isMutable: false, endDate: bolusEnd(delivered: delivered, now: now), deliveredUnits: delivered)

        case .tempBasal:
            let end = endDate.map { min(max($0, startDate), estimatedEndDate) } ?? tempBasalEnd(now: now)
            return tempBasalDoseEntry(isMutable: false, endDate: end, deliveredUnits: delivered)

        case .basal,
             .resume,
             .suspend:
            return toDoseEntry()
        }
    }

    private var fixedFinalEntry: DoseEntry? {
        guard let finalEndDate else {
            return nil
        }

        switch type {
        case .bolus:
            return bolusDoseEntry(isMutable: false, endDate: finalEndDate, deliveredUnits: finalDeliveredUnits)
        case .tempBasal:
            return tempBasalDoseEntry(isMutable: false, endDate: finalEndDate, deliveredUnits: finalDeliveredUnits)
        case .basal,
             .resume,
             .suspend:
            return nil
        }
    }

    var finalEvent: NewPumpEvent? {
        fixedFinalEntry.flatMap { NewPumpEvent.finishedDose(self, entry: $0) }
    }

    var fallbackDeliveredUnits: Double {
        switch type {
        case .bolus:
            return countsInFull ? value : deliveredUnits

        case .tempBasal:
            return tempBasalEstimate(restarted: false).units

        case .basal,
             .resume,
             .suspend:
            return 0
        }
    }

    public enum TempBasalEstimateSource: String {
        /// The amount the last status of its segment showed, and its rate since
        case status
        case rateTimesDuration = "rate × duration"
    }

    func tempBasalEstimate(restarted: Bool, until: Date? = nil) -> (units: Double, source: TempBasalEstimateSource) {
        let end = until.map { max(min($0, tempBasalEnd()), startDate) } ?? tempBasalEnd()
        let rateTimesDuration = estimatedTempBasalDelivery(until: end)

        guard !restarted, !recordMatchDisabled, let delivered = statusDelivery,
              let receivedAt = statusDeliveryReceivedAt
        else {
            return (rateTimesDuration, .rateTimesDuration)
        }

        let since = value * max(0, end.timeIntervalSince(receivedAt)) / .hours(1)
        let estimate = max(delivered, min(delivered + since, value * max(0, end.timeIntervalSince(startDate)) / .hours(1)))
        return (((estimate / 0.05).rounded() * 0.05).rounded(toPlaces: 2), .status)
    }

    var countsInFull: Bool {
        guard type == .bolus else {
            return false
        }

        switch finishReason {
        case .completionNotSeen:
            return true
        case .cancelled,
             .interrupted:
            return confirmation != .confirmed
        case .completed,
             .none:
            return false
        }
    }

    var deliveryDeadline: Date {
        Self.deliveryDeadline(of: value, sentAt: sentAt ?? startDate)
    }

    static func deliveryDeadline(of units: Double, sentAt: Date) -> Date {
        sentAt.addingTimeInterval(.minutes(units / deadlineBolusUnitsPerMinute) + deliveryGrace)
    }

    private func bolusEnd(delivered: Double, now: Date = Date.now) -> Date {
        if let observedEndDate {
            return observedEndDate
        }

        let latest = finishedAt ?? now
        let from = lastProgressAt ?? startDate
        let remaining = max(0, delivered - (lastProgressUnits ?? 0))
        let end = from.addingTimeInterval(.minutes(remaining / Self.observedBolusUnitsPerMinute))

        return max(min(end, latest), startDate)
    }

    func tempBasalEnd(now: Date = Date.now) -> Date {
        let ended = observedEndDate ?? finishedAt ?? now
        return max(min(ended, estimatedEndDate), startDate)
    }

    private func estimatedTempBasalDelivery(until endDate: Date) -> Double {
        let units = value * (max(0, endDate.timeIntervalSince(startDate)) / .hours(1))
        return ((units / 0.05).rounded() * 0.05).rounded(toPlaces: 2)
    }

    private func bolusDoseEntry(isMutable: Bool, endDate: Date, deliveredUnits: Double?) -> DoseEntry {
        DoseEntry(
            type: .bolus,
            startDate: startDate,
            endDate: endDate,
            value: value.rounded(toPlaces: 2),
            unit: .units,
            decisionId: decisionId,
            deliveredUnits: deliveredUnits?.rounded(toPlaces: 2),
            insulinType: insulinType,
            automatic: automatic,
            isMutable: isMutable
        )
    }

    private func tempBasalDoseEntry(isMutable: Bool, endDate: Date, deliveredUnits: Double?) -> DoseEntry {
        DoseEntry(
            type: .tempBasal,
            startDate: startDate,
            endDate: endDate,
            value: value,
            unit: .unitsPerHour,
            decisionId: decisionId,
            deliveredUnits: deliveredUnits?.rounded(toPlaces: 2),
            insulinType: insulinType,
            automatic: automatic,
            isMutable: isMutable
        )
    }

    private func roundBasalRate(_ rate: Double) -> Double {
        UnfinalizedDose.roundBasalRate(rate)
    }

    static func roundBasalRate(_ rate: Double) -> Double {
        MedtrumPumpManager.onboardingSupportedBasalRates.last(where: { $0 <= rate + MedtrumPumpManager.stepNoise }) ?? 0
    }

    public static func defaultBasalDose(basalSchedule: BasalSchedule, insulineType: InsulinType?) -> UnfinalizedDose {
        let now = Date()
        let startOfDay = Calendar.current.startOfDay(for: now)
        let nowTimeInterval = now.timeIntervalSince(startOfDay)

        let currentRate = basalSchedule.entries.last(where: { $0.startTime <= nowTimeInterval })?.rate ?? 0
        return UnfinalizedDose(
            basalRate: currentRate,
            insulinType: insulineType,
            startDate: Date.now
        )
    }
}
