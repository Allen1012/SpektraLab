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
    case productRepresentative
    case missingProductCode
    case colourConsistencyRisk
    case highlightRisk
    case backgroundRisk
    case foodColourRisk
    case foodTextureRisk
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
struct WorkflowProductCullingPolicy: Codable, Equatable, Sendable {
    var version = "product-v1"
    var highRating = 3
}

enum WorkflowProductCullingRules {
    static func analyze(project: WorkflowProject, items: [WorkflowItem],
                        policy: WorkflowProductCullingPolicy = .init()) throws -> [WorkflowCullingRecord] {
        guard project.kind == .product, let subtype = project.productKind else { throw WorkflowCullingError.wrongProjectKind }
        let ordered = items.sorted { lhs, rhs in
            let a = productKey(lhs.photo), b = productKey(rhs.photo)
            if a != b { return a < b }
            if lhs.photo.reference != rhs.photo.reference { return lhs.photo.reference < rhs.photo.reference }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let groups = Dictionary(grouping: ordered, by: { productKey($0.photo) })
        var output: [WorkflowCullingRecord] = []
        for (groupIndex, key) in groups.keys.sorted().enumerated() {
            guard let group = groups[key], !group.isEmpty else { continue }
            let representative = group.indices.max { score(group[$0], highRating: policy.highRating)
                                                     < score(group[$1], highRating: policy.highRating) } ?? 0
            let groupKey = String(format: "%06d-%@", groupIndex, stableKey(key))
            for (position, item) in group.enumerated() {
                let metadata = item.photo.metadata
                let unreadable = metadata["unreadable"] == "true"
                let severe = metadata["severeExposure"] == "true"
                let highlight = metadata["highlightRisk"] == "true"
                let colourRisk = metadata["colourRisk"] == "true"
                let backgroundRisk = metadata["backgroundRisk"] == "true"
                let foodColourRisk = subtype == .food && metadata["foodColourRisk"] == "true"
                let foodTextureRisk = subtype == .food && metadata["foodTextureRisk"] == "true"
                let representativeRisk = unreadable || severe || highlight || colourRisk || backgroundRisk
                    || foodColourRisk || foodTextureRisk
                var reasons: [WorkflowCullingReason] = []
                let suggestion: WorkflowCullingSuggestion
                if position == representative {
                    suggestion = representativeRisk ? .review : .keep
                    reasons.append(.productRepresentative)
                } else if unreadable {
                    suggestion = .suggestReject
                } else if severe || highlight {
                    suggestion = .suggestReject
                } else {
                    suggestion = .review
                    reasons.append(.duplicateSequence)
                }
                if unreadable { reasons.append(.unreadableSource) }
                if severe { reasons.append(.severeExposure) }
                if highlight { reasons.append(.highlightRisk) }
                if normalizedProductCode(metadata["productCode"]) == nil { reasons.append(.missingProductCode) }
                if colourRisk { reasons.append(.colourConsistencyRisk) }
                if backgroundRisk { reasons.append(.backgroundRisk) }
                if foodColourRisk { reasons.append(.foodColourRisk) }
                if foodTextureRisk { reasons.append(.foodTextureRisk) }
                output.append(WorkflowCullingRecord(projectID: project.id, itemID: item.id,
                                                    groupKey: groupKey, position: position,
                                                    suggestion: suggestion, reasons: reasons,
                                                    ruleVersion: "\(policy.version)-\(subtype.rawValue)"))
            }
        }
        return output.sorted { ($0.groupKey, $0.position) < ($1.groupKey, $1.position) }
    }

    private static func productKey(_ photo: WorkflowPhotoSnapshot) -> String {
        if let code = normalizedProductCode(photo.metadata["productCode"]) {
            return "code:\(code.lowercased())"
        }
        if photo.metadata["groupByFolder"] == "true",
           let folder = photo.metadata["parentFolder"]?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            return "folder:\(URL(fileURLWithPath: folder).standardizedFileURL.path.lowercased())"
        }
        // Without a user/source-confirmed product identity, do not guess from camera file names.
        return "photo:\(photo.sourceFingerprint.lowercased())"
    }

    private static func normalizedProductCode(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func score(_ item: WorkflowItem, highRating: Int) -> Int {
        let metadata = item.photo.metadata
        let unreadable = metadata["unreadable"] == "true"
        let severe = metadata["severeExposure"] == "true" || metadata["highlightRisk"] == "true"
        let rating = Int(metadata["rating"] ?? "") ?? 0
        return (unreadable ? 0 : 1_000) + (severe ? 0 : 100)
            + (rating >= highRating ? rating + 10 : rating)
    }

    private static func stableKey(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in Data(value.utf8) { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}
