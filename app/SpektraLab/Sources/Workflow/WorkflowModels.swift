//  WorkflowModels.swift — durable, product-neutral core records for the intelligent photography workflow.
//
//  These records intentionally identify source photos by opaque references. Batch one never opens,
//  changes or deletes a LibraryFrame; later adapters validate and apply approved proposals.

import Foundation

/// A persisted string enum that reports future raw values separately from malformed payloads.
protocol WorkflowPersistedStringEnum: RawRepresentable, Codable where RawValue == String {}

extension WorkflowPersistedStringEnum {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let value = Self(rawValue: rawValue) else {
            throw WorkflowError.unsupportedData(type: String(describing: Self.self), rawValue: rawValue)
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum WorkflowProjectKind: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case event, product
}

enum WorkflowProductKind: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case standardProduct, creativeStillLife, food
}

enum WorkflowStage: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case created, imported, cullingReady, cullingReview, selectionConfirmed, styleReview
    case batchReady, batchProcessing, exceptionReview, exportReview, exporting, delivered

    var shownTitle: String {
        switch self {
        case .created: L(shown: "已创建")
        case .imported: L(shown: "已导入")
        case .cullingReady: L(shown: "待分析选片")
        case .cullingReview: L(shown: "选片复核")
        case .selectionConfirmed: L(shown: "已确认选片")
        case .styleReview: L(shown: "风格确认")
        case .batchReady: L(shown: "待批量修图")
        case .batchProcessing: L(shown: "批量修图中")
        case .exceptionReview: L(shown: "异常复核")
        case .exportReview: L(shown: "待确认导出")
        case .exporting: L(shown: "导出中")
        case .delivered: L(shown: "已交付")
        }
    }

    var requiresHumanConfirmation: Bool {
        switch self {
        case .selectionConfirmed, .batchReady, .exporting: true
        default: false
        }
    }
}

enum WorkflowRunStatus: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case notStarted, running, awaitingApproval, paused, completed, failed, cancelled, interrupted
    var isActive: Bool { self == .running }
    var isRecoverable: Bool { self == .paused || self == .interrupted || self == .failed }
}

enum WorkflowItemState: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case pending, running, completed, failed, cancelled
}

enum WorkflowFailureKind: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case sourceUnavailable, versionConflict, stepFailed, storage, cancelled, unknown
}

enum WorkflowActorKind: String, WorkflowPersistedStringEnum, CaseIterable, Sendable {
    case user, agent, system
}

enum WorkflowError: Error, Equatable, CustomStringConvertible, Sendable {
    case newerSchema(found: Int, known: Int)
    case corruptDatabase(String)
    case unsupportedData(type: String, rawValue: String)
    case sqlite(String)
    case notFound(String)
    case invalidTransition(from: WorkflowStage, to: WorkflowStage)
    case humanConfirmationRequired(WorkflowStage)
    case invalidRunTransition(from: WorkflowRunStatus, to: WorkflowRunStatus)
    case projectBusy(UUID)
    case versionConflict(expected: Int, actual: Int)
    case idempotencyConflict(String)
    case checkpointConflict
    case injectedFailure(String)

    var description: String {
        switch self {
        case let .newerSchema(found, known): "workflow schema \(found) is newer than this build's \(known)"
        case let .corruptDatabase(message): "workflow database is corrupt: \(message)"
        case let .unsupportedData(type, rawValue): "workflow data contains unsupported \(type) raw value: \(rawValue)"
        case let .sqlite(message): "workflow SQLite: \(message)"
        case let .notFound(value): "workflow record not found: \(value)"
        case let .invalidTransition(from, to): "workflow stage cannot move from \(from.rawValue) to \(to.rawValue)"
        case let .humanConfirmationRequired(stage): "workflow stage \(stage.rawValue) requires human confirmation"
        case let .invalidRunTransition(from, to): "workflow run cannot move from \(from.rawValue) to \(to.rawValue)"
        case let .projectBusy(id): "workflow project \(id.uuidString) already has a running task"
        case let .versionConflict(expected, actual): "workflow version conflict: expected \(expected), found \(actual)"
        case let .idempotencyConflict(key): "workflow idempotency key conflicts: \(key)"
        case .checkpointConflict: "workflow checkpoint conflicts with the current run"
        case let .injectedFailure(point): "workflow injected failure: \(point)"
        }
    }
}

struct WorkflowPhotoSnapshot: Codable, Equatable, Sendable, Hashable {
    var reference: String
    var sourceFingerprint: String
    var capturedAt: Date?
    var metadata: [String: String]

    init(reference: String, sourceFingerprint: String, capturedAt: Date? = nil, metadata: [String: String] = [:]) {
        self.reference = reference; self.sourceFingerprint = sourceFingerprint; self.capturedAt = capturedAt; self.metadata = metadata
    }
}

struct WorkflowProject: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var title: String
    var kind: WorkflowProjectKind
    var productKind: WorkflowProductKind?
    var stage: WorkflowStage
    var sourceID: String
    var photoSnapshot: [WorkflowPhotoSnapshot]
    var confirmedPhotoReferences: [String]?
    var templateVersion: String
    var privacyMode: String
    var version: Int
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID = UUID(), title: String, kind: WorkflowProjectKind, productKind: WorkflowProductKind? = nil,
         sourceID: String, photoSnapshot: [WorkflowPhotoSnapshot], templateVersion: String = "phase1",
         privacyMode: String = "local", version: Int = 0, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.title = title; self.kind = kind; self.productKind = productKind
        self.stage = .created; self.sourceID = sourceID; self.photoSnapshot = photoSnapshot
        self.confirmedPhotoReferences = nil
        self.templateVersion = templateVersion; self.privacyMode = privacyMode; self.version = version
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

struct WorkflowItem: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var projectID: UUID
    var photo: WorkflowPhotoSnapshot
    var state: WorkflowItemState
    var version: Int
    var retryCount: Int
    var failure: WorkflowFailureKind?
    var updatedAt: Date

    init(id: UUID = UUID(), projectID: UUID, photo: WorkflowPhotoSnapshot, state: WorkflowItemState = .pending,
         version: Int = 0, retryCount: Int = 0, failure: WorkflowFailureKind? = nil, updatedAt: Date = Date()) {
        self.id = id; self.projectID = projectID; self.photo = photo; self.state = state
        self.version = version; self.retryCount = retryCount; self.failure = failure; self.updatedAt = updatedAt
    }
}

struct WorkflowRun: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var projectID: UUID
    var operation: String
    var status: WorkflowRunStatus
    var inputSnapshot: Data
    var itemVersions: [UUID: Int]
    var idempotencyKey: String
    var retryCount: Int
    var failure: WorkflowFailureKind?
    var createdAt: Date
    var startedAt: Date?
    var endedAt: Date?

    init(id: UUID = UUID(), projectID: UUID, operation: String, inputSnapshot: Data,
         itemVersions: [UUID: Int], idempotencyKey: String, status: WorkflowRunStatus = .notStarted,
         retryCount: Int = 0, failure: WorkflowFailureKind? = nil, createdAt: Date = Date(), startedAt: Date? = nil, endedAt: Date? = nil) {
        self.id = id; self.projectID = projectID; self.operation = operation; self.inputSnapshot = inputSnapshot
        self.itemVersions = itemVersions; self.idempotencyKey = idempotencyKey; self.status = status
        self.retryCount = retryCount; self.failure = failure; self.createdAt = createdAt; self.startedAt = startedAt; self.endedAt = endedAt
    }
}

struct WorkflowCheckpoint: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var runID: UUID
    var sequence: Int
    var completedItemIDs: Set<UUID>
    var payload: Data
    var createdAt: Date

    init(id: UUID = UUID(), runID: UUID, sequence: Int, completedItemIDs: Set<UUID>, payload: Data = Data(), createdAt: Date = Date()) {
        self.id = id; self.runID = runID; self.sequence = sequence; self.completedItemIDs = completedItemIDs; self.payload = payload; self.createdAt = createdAt
    }
}

struct WorkflowAuditEntry: Codable, Equatable, Sendable, Identifiable {
    var id: Int64
    var projectID: UUID
    var runID: UUID?
    var oldStage: WorkflowStage?
    var newStage: WorkflowStage?
    var oldRunStatus: WorkflowRunStatus?
    var newRunStatus: WorkflowRunStatus?
    var reason: String
    var actor: WorkflowActorKind
    var createdAt: Date
}

struct DeliveryManifest: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var projectID: UUID
    var runID: UUID?
    var outputSnapshot: Data
    var files: [String]
    var failures: [String]
    var createdAt: Date
}

struct WorkflowStageAdvance: Sendable, Equatable {
    var stage: WorkflowStage
    var actor: WorkflowActorKind
    var reason: String
}

struct WorkflowCombinationScope: Codable, Equatable, Sendable {
    var presetID: UUID
    var projectKind: WorkflowProjectKind
    var productKind: WorkflowProductKind?
    var updatedAt: Date

    init(presetID: UUID, projectKind: WorkflowProjectKind, productKind: WorkflowProductKind? = nil,
         updatedAt: Date = Date()) {
        self.presetID = presetID
        self.projectKind = projectKind
        self.productKind = productKind
        self.updatedAt = updatedAt
    }

    func matches(project: WorkflowProject) -> Bool {
        project.kind == projectKind && project.productKind == productKind
    }
}

enum WorkflowStateMachine {
    static func permits(_ from: WorkflowStage, _ to: WorkflowStage, actor: WorkflowActorKind) throws {
        let allowed: [WorkflowStage: Set<WorkflowStage>] = [
            .created: [.imported], .imported: [.cullingReady], .cullingReady: [.cullingReview],
            .cullingReview: [.selectionConfirmed], .selectionConfirmed: [.styleReview], .styleReview: [.batchReady],
            .batchReady: [.batchProcessing], .batchProcessing: [.exceptionReview], .exceptionReview: [.exportReview],
            .exportReview: [.exporting], .exporting: [.delivered]
        ]
        guard allowed[from]?.contains(to) == true else { throw WorkflowError.invalidTransition(from: from, to: to) }
        if to.requiresHumanConfirmation, actor != .user { throw WorkflowError.humanConfirmationRequired(to) }
    }

    static func permits(_ from: WorkflowRunStatus, _ to: WorkflowRunStatus) throws {
        let allowed: [WorkflowRunStatus: Set<WorkflowRunStatus>] = [
            .notStarted: [.running, .cancelled], .running: [.awaitingApproval, .paused, .completed, .failed, .cancelled, .interrupted],
            .awaitingApproval: [.running, .cancelled], .paused: [.running, .cancelled], .interrupted: [.running, .cancelled],
            .failed: [.running, .cancelled], .completed: [], .cancelled: []
        ]
        guard allowed[from]?.contains(to) == true else { throw WorkflowError.invalidRunTransition(from: from, to: to) }
    }
}
