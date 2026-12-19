import LoopKit

public extension MedtrumPumpManager {
    @discardableResult internal func finalizeOverdueAwaitingDoses() -> Int {
        let checkedAt = now()

        return doseReportLock.withLock { () -> Int in
            var settled = 0

            if let pending = state.unconfirmedTempBasal, !mayHaveSkippedRecord(of: pending) {
                let end = unconfirmedTempBasalEnd(pending)
                if RecordSyncer.fallbackRule(since: end, caughtUp: isCaughtUp(after: end), now: checkedAt) == .noRecord {
                    if let shownFrom = pending.shownRunningFrom {
                        dropUnconfirmedTempBasalShownRunning(pending, from: shownFrom)
                    } else {
                        dropUnconfirmedTempBasal(
                            because: "no status showed it running and \(RecordSyncer.FallbackRule.noRecord.description) at the latest",
                            neverRan: true
                        )
                    }
                    settled += 1
                }
            }

            let open = settleOpenTempBasalEnds()

            let reading = pendingTempBasalEndStorage?.dose
            let overdue = state.awaitingRecord.compactMap { dose -> (dose: UnfinalizedDose, rule: RecordSyncer.FallbackRule)? in
                guard !dose.isFinalized, !dose.endedOpen, dose !== reading, let finishedAt = dose.finishedAt,
                      let rule = RecordSyncer.fallbackRule(since: finishedAt, caughtUp: isCaughtUp(after: finishedAt), now: checkedAt)
                else {
                    return nil
                }
                return (dose, rule)
            }

            guard !overdue.isEmpty || !open.isEmpty else {
                return settled
            }

            let events = open + finalizeFromEstimate(overdue.map(\.dose)) { dose in
                overdue.first { $0.dose === dose }?.rule.description ?? "-"
            }
            emitPumpEvents(events)
            return settled + open.count + overdue.count
        }
    }

    internal func finalizeAllAwaitingDoses(because reason: String) -> [NewPumpEvent] {
        finalizeFromEstimate(state.awaitingRecord.filter { !$0.isFinalized }) { _ in reason }
    }

    private func finalizeFromEstimate(_ doses: [UnfinalizedDose], because reason: (UnfinalizedDose) -> String) -> [NewPumpEvent] {
        var events: [NewPumpEvent] = []

        for dose in doses {
            if dose.type == .tempBasal {
                events.append(contentsOf: estimateFinal(dose, because: reason(dose)).map { [$0] } ?? [])
                continue
            }

            let neverRan = unansweredBolusNeverRan(dose)
            let endedUnseen = Self.isReleasedDriversBolus(dose) && dose.finishReason == .completionNotSeen &&
                dose.confirmation == .confirmed
            if endedUnseen {
                noteUncertainDelivery(.bolus, .endNotSeen, of: dose)
            }
            guard let event = finalize(dose, deliveredUnits: neverRan ? 0 : nil, neverRan ? .neverRan : .byEstimate) else {
                continue
            }
            if endedUnseen {
                pumpDelegate.notify { delegate in
                    delegate?.pumpManager(self, didError: .uncertainDelivery)
                }
            }

            log.warning(
                "Finalized the \(dose.type.rawValue) of \(dose.startDate) (\(dose.finishReason?.rawValue ?? "-")) " +
                    "without its record, \(reason(dose)): \(dose.finalDeliveredUnits ?? 0) U delivered, by our estimate"
            )

            if dose.type == .bolus, dose.confirmation == .uncertain, dose.countsInFull, !neverRan {
                emitAlert(alertType: .bolusCountedAsDelivered(units: dose.value))
            }

            events.append(event)
        }

        return events
    }

    internal var hasPendingRecordWork: Bool {
        if doseReportLock.withLock({ isUnconfirmedFinalsResendDue }) {
            return true
        }

        let checkedAt = now()
        if state.syncedSequenceNumber < state.currentSequenceNumber, !isRightAfterACommand(at: checkedAt) {
            return true
        }

        let waitingSince = recordWaits(at: checkedAt)
        guard !waitingSince.isEmpty else {
            return false
        }

        return state.syncedSequenceNumber < state.currentSequenceNumber || waitingSince.contains {
            RecordSyncer.fallbackRule(since: $0, caughtUp: isCaughtUp(after: $0), now: checkedAt) != nil
        }
    }

    internal var newestRecordNamedForAwaitingDose: Int? {
        doseReportLock.withLock {
            state.awaitingRecord.filter { !$0.isFinalized }.compactMap(\.recordSequence).max()
        }
    }

    internal var awaitsRecordsWritten: Bool {
        state.syncedSequenceNumber < state.currentSequenceNumber && !recordWaits(at: now()).isEmpty
    }

    private func recordWaits(at checkedAt: Date) -> [Date] {
        var waitingSince = state.awaitingRecord.compactMap { dose -> Date? in
            return dose.isFinalized || awaitsItsReadAfterTheCommand(dose, at: checkedAt) ? nil : dose.finishedAt
        }
        if let pending = state.unconfirmedTempBasal {
            waitingSince.append(unconfirmedTempBasalEnd(pending))
        }
        return waitingSince
    }

    internal func isCaughtUp(after end: Date, readThrough: Int? = nil) -> Bool {
        guard let confirmedAt = state.sequenceConfirmedAt else {
            return false
        }
        return (readThrough ?? state.syncedSequenceNumber) >= state.currentSequenceNumber && confirmedAt > end
    }

    internal var bolusesWithoutTheirAnsweredRecord: [UnfinalizedDose] {
        ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).filter { dose in
            return dose.type == .bolus && dose.recordSequence == nil && !dose.isFinalized
        }
    }

    internal var unansweredBoluses: [UnfinalizedDose] {
        ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).filter { dose in
            return dose.type == .bolus && dose.confirmation == .uncertain && dose.recordSequence == nil &&
                !dose.isFinalized
        }
    }

    internal func noteRecordRead(_ sequence: Int, requested: Int, isOurs: Bool) {
        guard isOurs, sequence == requested else {
            return
        }
        doseReportLock.withLock {
            for dose in unansweredBoluses where isNumberedOnThisPatch(dose) {
                dose.noteRecordRead(sequence)
            }
        }
    }

    private func unansweredBolusNeverRan(_ dose: UnfinalizedDose) -> Bool {
        guard dose.type == .bolus, dose.confirmation == .uncertain, dose.recordSequence == nil else {
            return false
        }

        let deadline = dose.deliveryDeadline
        let mayHaveRun: String
        if dose.finishReason != .completionNotSeen {
            mayHaveRun = "it was \(dose.finishReason?.rawValue ?? "not ended")"
        } else if dose.sequenceAtSend == nil {
            mayHaveRun = "the record known when it went out was not kept"
        } else if !isNumberedOnThisPatch(dose) {
            mayHaveRun = "the record known when it went out, #\(dose.sequenceAtSend ?? 0), is " +
                (dose.sequencePatchId.map { "patch \($0)'s, not this one's" } ?? "of no patch known, and no session runs")
        } else if now() < deadline {
            mayHaveRun = "it is not past its deadline"
        } else if !sequenceConfirmed(after: deadline, of: dose) {
            mayHaveRun = "the patch has not told its newest record since its deadline"
        } else if let sequenceAtSend = dose.sequenceAtSend, sequenceAtSend > state.currentSequenceNumber {
            mayHaveRun = "the record known when it went out, #\(sequenceAtSend), is past the patch's newest - another patch's"
        } else if let through = dose.recordsReadThrough ?? dose.sequenceAtSend, through < state.currentSequenceNumber {
            mayHaveRun = "records \(through + 1)...\(state.currentSequenceNumber) were not all read in order, it may be one of them"
        } else if let possible = dose.possibleRecord {
            mayHaveRun = "record \(possible) could be its"
        } else {
            log.warning(
                "The bolus of \(dose.startDate) whose command went unanswered never ran: no record past " +
                    "\(dose.sequenceAtSend.map(String.init) ?? "-") up to \(state.currentSequenceNumber) is its - 0 U"
            )
            return true
        }

        log.warning("The bolus of \(dose.startDate) whose command went unanswered may have run, \(mayHaveRun): counted in full")
        return false
    }

    private func sequenceConfirmed(after deadline: Date, of dose: UnfinalizedDose) -> Bool {
        guard let confirmed = state.sequenceConfirmedInThisRun else {
            return false
        }
        if let sentUptime = dose.sentUptime, let sentAt = dose.sentAt {
            return confirmed.uptime > sentUptime + deadline.timeIntervalSince(sentAt)
        }
        return confirmed.at > deadline
    }

    internal func isNumberedOnThisPatch(_ dose: UnfinalizedDose) -> Bool {
        guard !state.patchSessionEnded else {
            return false
        }
        guard let patchId = dose.sequencePatchId else {
            return true
        }
        return state.recordNumbersPatchId == patchId
    }

    internal func noteSkippedRecord(_ sequence: Int) {
        doseReportLock.withLock {
            guard let pending = state.unconfirmedTempBasal, sequence > pending.sequenceAtSend ?? 0 else {
                return
            }
            log.warning("Record \(sequence) was skipped, and could be that of the temp basal whose command went unanswered")
            state.skippedRecordSequences.append(sequence)
        }
    }

    private func mayHaveSkippedRecord(of pending: UnfinalizedDose) -> Bool {
        let sequenceAtSend = pending.sequenceAtSend ?? 0
        return state.skippedRecordSequences.contains { $0 > sequenceAtSend }
    }
}
