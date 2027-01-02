//  WorkflowCulling.swift — deterministic event grouping and culling suggestions for phase-one workflows.
//
//  Suggestions never delete, trash or mutate a source photograph. A photographer's decision is kept
//  separately and always wins over a later rerun of the same versioned rules.

import Foundation

enum WorkflowCullingSuggestion: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case keep, review, suggestReject
}

enum WorkflowCullingDecision: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case keep, review, reject
}

enum WorkflowCullingReason: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case groupRepresentative
    case existingHighRating
    case severeExposure
    case unreadableSource
    case duplicateSequence
    case missingCaptureTime
}

struct WorkflowCullingRecord: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var projectID: UUID
    var itemID: UUID
    var groupKey: String
    var position: Int
    var suggestion: WorkflowCullingSuggestion
    var reasons: [WorkflowCullingReason]
    var decision: WorkflowCullingDecision?
    var ruleVersion: String
    var version: Int
    var updatedAt: Date

    init(id: UUID = UUID(), projectID: UUID, itemID: UUID, groupKey: String, position: Int,
         suggestion: WorkflowCullingSuggestion, reasons: [WorkflowCullingReason],
         decision: WorkflowCullingDecision? = nil, ruleVersion: String,
         version: Int = 0, updatedAt: Date = Date()) {
        self.id = id
        self.projectID = projectID
        self.itemID = itemID
        self.groupKey = groupKey
        self.position = position
        self.suggestion = suggestion
        self.reasons = reasons
        self.decision = decision
        self.ruleVersion = ruleVersion
        self.version = version
        self.updatedAt = updatedAt
    }

    var effectiveDecision: WorkflowCullingDecision {
        if let decision { return decision }
        switch suggestion {
        case .keep: return .keep
        case .review: return .review
        case .suggestReject: return .reject
        }
    }
}

struct WorkflowEventCullingPolicy: Codable, Equatable, Sendable {
    var version = "event-v1"
    var burstGapSeconds = 3.0
    var highRating = 3
}

struct WorkflowCullingInput: Equatable, Sendable {
    var item: WorkflowItem
    var rating: Int
    var camera: String?
    var severeExposure: Bool
    var unreadable: Bool

    init(item: WorkflowItem) {
        self.item = item
        rating = Int(item.photo.metadata["rating"] ?? "") ?? 0
        camera = item.photo.metadata["cameraModel"]
        severeExposure = item.photo.metadata["severeExposure"] == "true"
        unreadable = item.photo.metadata["unreadable"] == "true"
    }
}

enum WorkflowCullingError: Error, Equatable, Sendable {
    case wrongProjectKind
}

enum WorkflowEventCullingRules {
    static func analyze(project: WorkflowProject, items: [WorkflowItem],
                        policy: WorkflowEventCullingPolicy = .init()) throws -> [WorkflowCullingRecord] {
        guard project.kind == .event else { throw WorkflowCullingError.wrongProjectKind }
        let inputs = items.map(WorkflowCullingInput.init).sorted(by: ordered)
        var groups: [[WorkflowCullingInput]] = []
        for input in inputs {
            if let last = groups.last?.last, sameGroup(last, input, gap: policy.burstGapSeconds) {
                groups[groups.count - 1].append(input)
            } else {
                groups.append([input])
            }
        }

        var output: [WorkflowCullingRecord] = []
        for (groupIndex, group) in groups.enumerated() {
            guard let representative = group.indices.max(by: { candidateScore(group[$0], highRating: policy.highRating)
                                                               < candidateScore(group[$1], highRating: policy.highRating) }) else { continue }
            let key = String(format: "%06d-%@", groupIndex, stableGroupKey(group.first!.item.photo))
            for (position, input) in group.enumerated() {
                var reasons: [WorkflowCullingReason] = []
                let suggestion: WorkflowCullingSuggestion
                if position == representative {
                    suggestion = input.unreadable ? .review : .keep
                    reasons.append(input.rating >= policy.highRating ? .existingHighRating : .groupRepresentative)
                    if input.unreadable { reasons.append(.unreadableSource) }
                    if input.item.photo.capturedAt == nil { reasons.append(.missingCaptureTime) }
                } else if input.unreadable {
                    suggestion = .suggestReject
                    reasons.append(.unreadableSource)
                } else if input.severeExposure {
                    suggestion = .suggestReject
                    reasons.append(.severeExposure)
                } else {
                    suggestion = .review
                    reasons.append(.duplicateSequence)
                }
                output.append(WorkflowCullingRecord(projectID: project.id, itemID: input.item.id,
                                                    groupKey: key, position: position,
                                                    suggestion: suggestion, reasons: reasons,
                                                    ruleVersion: policy.version))
            }
        }
        return output
    }

    private static func ordered(_ lhs: WorkflowCullingInput, _ rhs: WorkflowCullingInput) -> Bool {
        switch (lhs.item.photo.capturedAt, rhs.item.photo.capturedAt) {
        case let (a?, b?) where a != b: return a < b
        case (nil, _?): return false
        case (_?, nil): return true
        default:
            if lhs.item.photo.reference != rhs.item.photo.reference {
                return lhs.item.photo.reference < rhs.item.photo.reference
            }
            return lhs.item.id.uuidString < rhs.item.id.uuidString
        }
    }

    private static func sameGroup(_ lhs: WorkflowCullingInput, _ rhs: WorkflowCullingInput, gap: Double) -> Bool {
        guard lhs.camera == rhs.camera, let a = lhs.item.photo.capturedAt, let b = rhs.item.photo.capturedAt else { return false }
        return b.timeIntervalSince(a) >= 0 && b.timeIntervalSince(a) <= gap
    }

    private static func candidateScore(_ input: WorkflowCullingInput, highRating: Int) -> Int {
        (input.unreadable ? 0 : 1_000)
            + (input.severeExposure ? 0 : 100)
            + (input.rating >= highRating ? input.rating + 10 : input.rating)
    }

    private static func stableGroupKey(_ photo: WorkflowPhotoSnapshot) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in Data((photo.sourceFingerprint + "|" + photo.reference).utf8) {
            value = (value ^ UInt64(byte)) &* 0x100000001b3
        }
        return String(value, radix: 16)
    }
}
