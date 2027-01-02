//  WorkflowStore.swift — independent SQLite persistence for workflow projects and recoverable runs.

import Foundation
import SQLite3

actor WorkflowStore {
    static let schema: Int32 = 4
    static func file(in root: URL) -> URL { root.appendingPathComponent("Workflow", isDirectory: true).appendingPathComponent("workflow.sqlite") }

    enum FaultPoint: String, Sendable { case state, audit, checkpoint, migrationFirstColumn, migrationSecondColumn, migrationVersion }
    let url: URL
    private let cleanupDirectory: URL?
    private var db: OpaquePointer?
    private var refusal: WorkflowError?
    private var faults = Set<FaultPoint>()

    init(url: URL, cleanupDirectory: URL? = nil) {
        self.url = url
        self.cleanupDirectory = cleanupDirectory
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
        if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
    }

    func injectFailure(_ point: FaultPoint?) { faults = point.map { [$0] } ?? [] }

    private func database() throws -> OpaquePointer {
        if let db { return db }
        if let refusal { throw refusal }
        do { let opened = try open(); db = opened; return opened }
        catch let error as WorkflowError { refusal = error; throw error }
    }

    private func open() throws -> OpaquePointer {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            var readOnly: OpaquePointer?
            guard sqlite3_open_v2(url.path, &readOnly, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let readOnly else {
                let message = readOnly.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
                sqlite3_close_v2(readOnly); throw WorkflowError.corruptDatabase(message)
            }
            let found = try { () throws -> Int32 in
                defer { sqlite3_close_v2(readOnly) }
                return try Self.version(readOnly)
            }()
            if found > Self.schema { throw WorkflowError.newerSchema(found: Int(found), known: Int(Self.schema)) }
        } else { try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close_v2(handle); throw WorkflowError.sqlite(message)
        }
        do {
            sqlite3_busy_timeout(handle, 2000)
            try Self.exec(handle, "PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL")
            let found = try Self.version(handle)
            if found > Self.schema { throw WorkflowError.newerSchema(found: Int(found), known: Int(Self.schema)) }
            if found < Self.schema {
                try Self.exec(handle, "BEGIN IMMEDIATE")
                try Self.exec(handle, """
                    CREATE TABLE IF NOT EXISTS workflow_project(
                      id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, stage TEXT NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL);
                    CREATE TABLE IF NOT EXISTS workflow_item(
                      id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                      photo_reference TEXT NOT NULL, state TEXT NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL,
                      UNIQUE(project_id, photo_reference));
                    CREATE TABLE IF NOT EXISTS workflow_run(
                      id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                      status TEXT NOT NULL, idempotency_key TEXT NOT NULL, payload BLOB NOT NULL,
                      UNIQUE(project_id, idempotency_key));
                    CREATE TABLE IF NOT EXISTS workflow_checkpoint(
                      id TEXT PRIMARY KEY NOT NULL, run_id TEXT NOT NULL REFERENCES workflow_run(id) ON DELETE CASCADE,
                      sequence INTEGER NOT NULL, payload BLOB NOT NULL, UNIQUE(run_id, sequence));
                    CREATE TABLE IF NOT EXISTS workflow_audit(
                      id INTEGER PRIMARY KEY AUTOINCREMENT, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                      run_id TEXT REFERENCES workflow_run(id) ON DELETE SET NULL, old_stage TEXT, new_stage TEXT,
                      old_run_status TEXT, new_run_status TEXT, reason TEXT NOT NULL, actor TEXT NOT NULL, created_at REAL NOT NULL);
                    CREATE TABLE IF NOT EXISTS delivery_manifest(
                      id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                      run_id TEXT REFERENCES workflow_run(id) ON DELETE SET NULL, payload BLOB NOT NULL);
                    CREATE TABLE IF NOT EXISTS workflow_culling(
                      id TEXT PRIMARY KEY NOT NULL,
                      project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                      item_id TEXT NOT NULL REFERENCES workflow_item(id) ON DELETE CASCADE,
                      group_key TEXT NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL,
                      UNIQUE(project_id, item_id));
                    CREATE TABLE IF NOT EXISTS workflow_combination_scope(
                      preset_id TEXT PRIMARY KEY NOT NULL,
                      project_kind TEXT NOT NULL,
                      product_kind TEXT,
                      payload BLOB NOT NULL);
                    """)
                if found == 1 {
                    try Self.exec(handle, "ALTER TABLE workflow_audit ADD COLUMN old_run_status TEXT;")
                    try fault(.migrationFirstColumn)
                    try Self.exec(handle, "ALTER TABLE workflow_audit ADD COLUMN new_run_status TEXT;")
                    try fault(.migrationSecondColumn)
                }
                try fault(.migrationVersion)
                try Self.exec(handle, "PRAGMA user_version = \(Self.schema)")
                try Self.exec(handle, "COMMIT")
            }
        } catch let error as WorkflowError {
            try? Self.exec(handle, "ROLLBACK")
            sqlite3_close_v2(handle)
            throw error
        } catch {
            try? Self.exec(handle, "ROLLBACK")
            sqlite3_close_v2(handle)
            throw error
        }
        return handle
    }

    private static func sqliteError(_ db: OpaquePointer, code: Int32? = nil, message: String? = nil) -> WorkflowError {
        let resultCode = code ?? sqlite3_errcode(db)
        let primaryCode = resultCode & 0xFF
        let detail = message ?? String(cString: sqlite3_errmsg(db))
        if primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB {
            return .corruptDatabase(detail)
        }
        return .sqlite(detail)
    }

    private static func version(_ db: OpaquePointer) throws -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let prepared = sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw sqliteError(db, code: prepared) }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else { throw sqliteError(db, code: step) }
        return sqlite3_column_int(stmt, 0)
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(db, sql, nil, nil, &error)
        guard code == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(error)
            throw sqliteError(db, code: code, message: message)
        }
    }
    private func transaction<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let db = try database(); try Self.exec(db, "BEGIN IMMEDIATE")
        do { let result = try body(db); try Self.exec(db, "COMMIT"); return result }
        catch { try? Self.exec(db, "ROLLBACK"); throw error }
    }

    private func fault(_ point: FaultPoint) throws { if faults.contains(point) { throw WorkflowError.injectedFailure(point.rawValue) } }
    private static func data<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }
    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch let error as WorkflowError { throw error }
        catch { throw WorkflowError.corruptDatabase(String(describing: error)) }
    }
    private static func blob(_ stmt: OpaquePointer, _ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
    }
    private func run(_ db: OpaquePointer, _ sql: String, _ values: [Any] = []) throws {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let value as String: sqlite3_bind_text(stmt, index, value, -1, transient)
            case let value as Int: sqlite3_bind_int64(stmt, index, Int64(value))
            case let value as Double: sqlite3_bind_double(stmt, index, value)
            case let value as Data: _ = value.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient) }
            default: sqlite3_bind_null(stmt, index)
            }
        }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
    }

    private static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(stmt, column).map { String(cString: $0) }
    }

    private static func requiredUUID(_ stmt: OpaquePointer, _ column: Int32, table: String, field: String) throws -> UUID {
        guard let raw = text(stmt, column), let value = UUID(uuidString: raw) else {
            throw WorkflowError.corruptDatabase("\(table) \(field) is invalid")
        }
        return value
    }

    private static func projectRow(_ stmt: OpaquePointer) throws -> WorkflowProject {
        let id = try requiredUUID(stmt, 0, table: "workflow_project", field: "id")
        guard let title = text(stmt, 1),
              let stage = try persistedEnum(WorkflowStage.self, rawValue: text(stmt, 2)) else {
            throw WorkflowError.corruptDatabase("workflow_project required scalar is null")
        }
        let version = Int(sqlite3_column_int64(stmt, 3))
        let value = try decode(WorkflowProject.self, blob(stmt, 4))
        guard value.id == id, value.title == title, value.stage == stage, value.version == version else {
            throw WorkflowError.corruptDatabase("workflow_project scalar columns disagree with payload")
        }
        return value
    }

    private static func itemRow(_ stmt: OpaquePointer) throws -> WorkflowItem {
        let id = try requiredUUID(stmt, 0, table: "workflow_item", field: "id")
        let projectID = try requiredUUID(stmt, 1, table: "workflow_item", field: "project_id")
        guard let photoReference = text(stmt, 2),
              let state = try persistedEnum(WorkflowItemState.self, rawValue: text(stmt, 3)) else {
            throw WorkflowError.corruptDatabase("workflow_item required scalar is null")
        }
        let version = Int(sqlite3_column_int64(stmt, 4))
        let value = try decode(WorkflowItem.self, blob(stmt, 5))
        guard value.id == id, value.projectID == projectID, value.photo.reference == photoReference,
              value.state == state, value.version == version else {
            throw WorkflowError.corruptDatabase("workflow_item scalar columns disagree with payload")
        }
        return value
    }

    private static func runRow(_ stmt: OpaquePointer) throws -> WorkflowRun {
        let id = try requiredUUID(stmt, 0, table: "workflow_run", field: "id")
        let projectID = try requiredUUID(stmt, 1, table: "workflow_run", field: "project_id")
        guard let status = try persistedEnum(WorkflowRunStatus.self, rawValue: text(stmt, 2)),
              let idempotencyKey = text(stmt, 3) else {
            throw WorkflowError.corruptDatabase("workflow_run required scalar is null")
        }
        let value = try decode(WorkflowRun.self, blob(stmt, 4))
        guard value.id == id, value.projectID == projectID, value.status == status,
              value.idempotencyKey == idempotencyKey else {
            throw WorkflowError.corruptDatabase("workflow_run scalar columns disagree with payload")
        }
        return value
    }

    private static func checkpointRow(_ stmt: OpaquePointer) throws -> WorkflowCheckpoint {
        let id = try requiredUUID(stmt, 0, table: "workflow_checkpoint", field: "id")
        let runID = try requiredUUID(stmt, 1, table: "workflow_checkpoint", field: "run_id")
        let sequence = Int(sqlite3_column_int64(stmt, 2))
        let value = try decode(WorkflowCheckpoint.self, blob(stmt, 3))
        guard value.id == id, value.runID == runID, value.sequence == sequence else {
            throw WorkflowError.corruptDatabase("workflow_checkpoint scalar columns disagree with payload")
        }
        return value
    }

    private static func manifestRow(_ stmt: OpaquePointer) throws -> DeliveryManifest {
        let id = try requiredUUID(stmt, 0, table: "delivery_manifest", field: "id")
        let projectID = try requiredUUID(stmt, 1, table: "delivery_manifest", field: "project_id")
        let runID: UUID?
        if let raw = text(stmt, 2) {
            guard let parsed = UUID(uuidString: raw) else { throw WorkflowError.corruptDatabase("delivery_manifest run_id is invalid") }
            runID = parsed
        } else {
            runID = nil
        }
        let value = try decode(DeliveryManifest.self, blob(stmt, 3))
        guard value.id == id, value.projectID == projectID, value.runID == runID else {
            throw WorkflowError.corruptDatabase("delivery_manifest scalar columns disagree with payload")
        }
        return value
    }

    private static func cullingRow(_ stmt: OpaquePointer) throws -> WorkflowCullingRecord {
        let id = try requiredUUID(stmt, 0, table: "workflow_culling", field: "id")
        let projectID = try requiredUUID(stmt, 1, table: "workflow_culling", field: "project_id")
        let itemID = try requiredUUID(stmt, 2, table: "workflow_culling", field: "item_id")
        guard let groupKey = text(stmt, 3) else { throw WorkflowError.corruptDatabase("workflow_culling group_key is null") }
        let version = Int(sqlite3_column_int64(stmt, 4))
        let value = try decode(WorkflowCullingRecord.self, blob(stmt, 5))
        guard value.id == id, value.projectID == projectID, value.itemID == itemID,
              value.groupKey == groupKey, value.version == version else {
            throw WorkflowError.corruptDatabase("workflow_culling scalar columns disagree with payload")
        }
        return value
    }

    private static func combinationScopeRow(_ stmt: OpaquePointer) throws -> WorkflowCombinationScope {
        let presetID = try requiredUUID(stmt, 0, table: "workflow_combination_scope", field: "preset_id")
        guard let projectKind = try persistedEnum(WorkflowProjectKind.self, rawValue: text(stmt, 1)) else {
            throw WorkflowError.corruptDatabase("workflow_combination_scope project_kind is null")
        }
        let productKind = try persistedEnum(WorkflowProductKind.self, rawValue: text(stmt, 2))
        let value = try decode(WorkflowCombinationScope.self, blob(stmt, 3))
        guard value.presetID == presetID, value.projectKind == projectKind, value.productKind == productKind else {
            throw WorkflowError.corruptDatabase("workflow_combination_scope scalar columns disagree with payload")
        }
        return value
    }

    private func one<T>(_ db: OpaquePointer, _ sql: String, _ values: [Any] = [], _ transform: (OpaquePointer) throws -> T) throws -> T? {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            if let value = value as? String { sqlite3_bind_text(stmt, index, value, -1, transient) }
            else if let value = value as? Int { sqlite3_bind_int64(stmt, index, Int64(value)) }
        }
        let step = sqlite3_step(stmt)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw Self.sqliteError(db, code: step) }
        return try transform(stmt)
    }

    func create(_ project: WorkflowProject, items: [WorkflowItem], actor: WorkflowActorKind = .user, reason: String = "created") throws -> WorkflowProject {
        guard project.kind == .event ? project.productKind == nil : project.productKind != nil else { throw WorkflowError.corruptDatabase("project kind and product subtype disagree") }
        return try transaction { db in
            try run(db, "INSERT INTO workflow_project(id,title,stage,version,payload) VALUES(?,?,?,?,?)", [project.id.uuidString, project.title, project.stage.rawValue, project.version, try Self.data(project)])
            for item in items {
                guard item.projectID == project.id else { throw WorkflowError.corruptDatabase("item belongs to another project") }
                try run(db, "INSERT INTO workflow_item(id,project_id,photo_reference,state,version,payload) VALUES(?,?,?,?,?,?)", [item.id.uuidString, project.id.uuidString, item.photo.reference, item.state.rawValue, item.version, try Self.data(item)])
            }
            try audit(db, projectID: project.id, runID: nil, old: nil, new: .created, reason: reason, actor: actor)
            return project
        }
    }

    func project(_ id: UUID) throws -> WorkflowProject? {
        try one(try database(), "SELECT id,title,stage,version,payload FROM workflow_project WHERE id=?", [id.uuidString]) {
            try Self.projectRow($0)
        }
    }
    func projects() throws -> [WorkflowProject] {
        let db = try database(); var output: [WorkflowProject] = []; var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT id,title,stage,version,payload FROM workflow_project ORDER BY rowid", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            output.append(try Self.projectRow(stmt))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return output
    }
    func items(projectID: UUID) throws -> [WorkflowItem] {
        let db = try database(); var output: [WorkflowItem] = []; var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT id,project_id,photo_reference,state,version,payload FROM workflow_item WHERE project_id=? ORDER BY rowid", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            output.append(try Self.itemRow(stmt))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return output
    }
    func delete(projectID: UUID) throws { try transaction { db in try run(db, "DELETE FROM workflow_project WHERE id=?", [projectID.uuidString]) } }

    func transition(projectID: UUID, expectedVersion: Int, to next: WorkflowStage, actor: WorkflowActorKind, reason: String, runID: UUID? = nil) throws -> WorkflowProject {
        try transaction { db in
            guard var project = try one(db, "SELECT id,title,stage,version,payload FROM workflow_project WHERE id=?", [projectID.uuidString], { try Self.projectRow($0) }) else { throw WorkflowError.notFound(projectID.uuidString) }
            guard project.version == expectedVersion else { throw WorkflowError.versionConflict(expected: expectedVersion, actual: project.version) }
            try WorkflowStateMachine.permits(project.stage, next, actor: actor)
            let old = project.stage; project.stage = next; project.version += 1; project.updatedAt = Date()
            try fault(.state); try run(db, "UPDATE workflow_project SET stage=?,version=?,payload=? WHERE id=?", [project.stage.rawValue, project.version, try Self.data(project), project.id.uuidString])
            try audit(db, projectID: project.id, runID: runID, old: old, new: next, reason: reason, actor: actor)
            return project
        }
    }

    /// Advances every internal stage of one user action atomically; no intermediate stage is externally visible.
    func advance(projectID: UUID, expectedVersion: Int, steps: [WorkflowStageAdvance],
                 confirmedPhotoReferences: [String]? = nil, runID: UUID? = nil) throws -> WorkflowProject {
        guard !steps.isEmpty else { throw WorkflowError.corruptDatabase("workflow stage advance is empty") }
        return try transaction { db in
            guard var project = try one(db, "SELECT id,title,stage,version,payload FROM workflow_project WHERE id=?", [projectID.uuidString], { try Self.projectRow($0) }) else {
                throw WorkflowError.notFound(projectID.uuidString)
            }
            guard project.version == expectedVersion else {
                throw WorkflowError.versionConflict(expected: expectedVersion, actual: project.version)
            }
            var audits: [(WorkflowStage, WorkflowStageAdvance)] = []
            for step in steps {
                try WorkflowStateMachine.permits(project.stage, step.stage, actor: step.actor)
                audits.append((project.stage, step))
                project.stage = step.stage
                project.version += 1
            }
            if let confirmedPhotoReferences {
                let frozen = Set(project.photoSnapshot.map(\.reference))
                guard !confirmedPhotoReferences.isEmpty,
                      Set(confirmedPhotoReferences).isSubset(of: frozen),
                      Set(confirmedPhotoReferences).count == confirmedPhotoReferences.count else {
                    throw WorkflowError.corruptDatabase("confirmed photo scope disagrees with the project")
                }
                project.confirmedPhotoReferences = confirmedPhotoReferences
            }
            project.updatedAt = Date()
            try fault(.state)
            try run(db, "UPDATE workflow_project SET stage=?,version=?,payload=? WHERE id=?",
                    [project.stage.rawValue, project.version, try Self.data(project), project.id.uuidString])
            for (old, step) in audits {
                try audit(db, projectID: project.id, runID: runID, old: old, new: step.stage,
                          reason: step.reason, actor: step.actor)
            }
            return project
        }
    }

    func createRun(projectID: UUID, operation: String, inputSnapshot: Data, idempotencyKey: String) throws -> WorkflowRun {
        try transaction { db in
            if let existing = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE project_id=? AND idempotency_key=?", [projectID.uuidString, idempotencyKey], { try Self.runRow($0) }) {
                guard existing.operation == operation, existing.inputSnapshot == inputSnapshot else {
                    throw WorkflowError.idempotencyConflict(idempotencyKey)
                }
                return existing
            }
            guard try project(projectID) != nil else { throw WorkflowError.notFound(projectID.uuidString) }
            let versions = Dictionary(uniqueKeysWithValues: try items(projectID: projectID).map { ($0.id, $0.version) })
            let runValue = WorkflowRun(projectID: projectID, operation: operation, inputSnapshot: inputSnapshot,
                                       itemVersions: versions, idempotencyKey: idempotencyKey)
            try run(db, "INSERT INTO workflow_run(id,project_id,status,idempotency_key,payload) VALUES(?,?,?,?,?)",
                    [runValue.id.uuidString, projectID.uuidString, runValue.status.rawValue,
                     idempotencyKey, try Self.data(runValue)])
            try audit(db, projectID: projectID, runID: runValue.id, old: nil, new: nil,
                      reason: L(shown: "run created: \(operation)"), actor: .system)
            return runValue
        }
    }

    /// Atomically advances one approved action and creates its running record with the approved input snapshot.
    func beginApprovedRun(projectID: UUID, expectedProjectVersion: Int, steps: [WorkflowStageAdvance],
                          operation: String, inputSnapshot: Data, idempotencyKey: String,
                          itemIDs: Set<UUID>? = nil) throws -> (WorkflowProject, WorkflowRun) {
        guard !steps.isEmpty else { throw WorkflowError.corruptDatabase("approved run stage advance is empty") }
        return try transaction { db in
            guard var project = try one(db, "SELECT id,title,stage,version,payload FROM workflow_project WHERE id=?", [projectID.uuidString], { try Self.projectRow($0) }) else {
                throw WorkflowError.notFound(projectID.uuidString)
            }
            guard project.version == expectedProjectVersion else {
                throw WorkflowError.versionConflict(expected: expectedProjectVersion, actual: project.version)
            }
            if let existing = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE project_id=? AND idempotency_key=?", [projectID.uuidString, idempotencyKey], { try Self.runRow($0) }) {
                guard existing.operation == operation, existing.inputSnapshot == inputSnapshot else {
                    throw WorkflowError.idempotencyConflict(idempotencyKey)
                }
                throw WorkflowError.projectBusy(existing.projectID)
            }
            if try one(db, "SELECT id FROM workflow_run WHERE project_id=? AND status='running' LIMIT 1", [projectID.uuidString], { Self.text($0, 0) }) != nil {
                throw WorkflowError.projectBusy(projectID)
            }
            var stageAudits: [(WorkflowStage, WorkflowStageAdvance)] = []
            for step in steps {
                try WorkflowStateMachine.permits(project.stage, step.stage, actor: step.actor)
                stageAudits.append((project.stage, step))
                project.stage = step.stage
                project.version += 1
            }
            project.updatedAt = Date()
            let allItems = try items(projectID: projectID)
            let selectedItems: [WorkflowItem]
            if let itemIDs {
                selectedItems = allItems.filter { itemIDs.contains($0.id) }
                guard selectedItems.count == itemIDs.count, !selectedItems.isEmpty else {
                    throw WorkflowError.corruptDatabase("approved run item scope disagrees with the project")
                }
            } else {
                selectedItems = allItems
            }
            let versions = Dictionary(uniqueKeysWithValues: selectedItems.map { ($0.id, $0.version) })
            var runValue = WorkflowRun(projectID: projectID, operation: operation, inputSnapshot: inputSnapshot,
                                       itemVersions: versions, idempotencyKey: idempotencyKey)
            runValue.status = .running
            runValue.startedAt = Date()
            try fault(.state)
            try run(db, "UPDATE workflow_project SET stage=?,version=?,payload=? WHERE id=?",
                    [project.stage.rawValue, project.version, try Self.data(project), project.id.uuidString])
            try run(db, "INSERT INTO workflow_run(id,project_id,status,idempotency_key,payload) VALUES(?,?,?,?,?)",
                    [runValue.id.uuidString, projectID.uuidString, runValue.status.rawValue,
                     idempotencyKey, try Self.data(runValue)])
            for (old, step) in stageAudits {
                try audit(db, projectID: projectID, runID: runValue.id, old: old, new: step.stage,
                          reason: step.reason, actor: step.actor)
            }
            try audit(db, projectID: projectID, runID: runValue.id, old: nil, new: nil,
                      reason: L(shown: "approved run started"), actor: .system,
                      oldRun: .notStarted, newRun: .running)
            return (project, runValue)
        }
    }

    /// Atomically lands a successful combination run and exposes the next user-operable export review stage.
    func finalizeCombination(runID: UUID, expectedProjectVersion: Int) throws -> WorkflowProject {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }) else {
                throw WorkflowError.notFound(runID.uuidString)
            }
            guard runValue.operation == "apply-combination", runValue.status == .running else {
                throw WorkflowError.invalidRunTransition(from: runValue.status, to: .completed)
            }
            guard var project = try one(db, "SELECT id,title,stage,version,payload FROM workflow_project WHERE id=?", [runValue.projectID.uuidString], { try Self.projectRow($0) }) else {
                throw WorkflowError.notFound(runValue.projectID.uuidString)
            }
            guard project.version == expectedProjectVersion else {
                throw WorkflowError.versionConflict(expected: expectedProjectVersion, actual: project.version)
            }
            guard project.stage == .batchProcessing else {
                throw WorkflowError.invalidTransition(from: project.stage, to: .exceptionReview)
            }
            let currentItems = try items(projectID: project.id)
            let selectedItems = currentItems.filter { runValue.itemVersions[$0.id] != nil }
            guard !selectedItems.isEmpty, selectedItems.count == runValue.itemVersions.count else { throw WorkflowError.checkpointConflict }
            for var item in selectedItems {
                guard runValue.itemVersions[item.id] == item.version else {
                    throw WorkflowError.versionConflict(expected: runValue.itemVersions[item.id] ?? -1, actual: item.version)
                }
                if item.state != .completed {
                    item.state = .completed
                    item.failure = nil
                    item.version += 1
                    item.updatedAt = Date()
                    try run(db, "UPDATE workflow_item SET state=?,version=?,payload=? WHERE id=?",
                            [item.state.rawValue, item.version, try Self.data(item), item.id.uuidString])
                }
                runValue.itemVersions[item.id] = item.version
            }
            let oldRun = runValue.status
            runValue.status = .completed
            runValue.failure = nil
            runValue.endedAt = Date()
            let firstStage = project.stage
            try WorkflowStateMachine.permits(project.stage, .exceptionReview, actor: .system)
            project.stage = .exceptionReview
            project.version += 1
            try WorkflowStateMachine.permits(project.stage, .exportReview, actor: .user)
            let secondStage = project.stage
            project.stage = .exportReview
            project.version += 1
            project.updatedAt = Date()
            try fault(.state)
            try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?",
                    [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            try run(db, "UPDATE workflow_project SET stage=?,version=?,payload=? WHERE id=?",
                    [project.stage.rawValue, project.version, try Self.data(project), project.id.uuidString])
            try audit(db, projectID: project.id, runID: runID, old: nil, new: nil,
                      reason: L(shown: "combination run completed"), actor: .system,
                      oldRun: oldRun, newRun: .completed)
            try audit(db, projectID: project.id, runID: runID, old: firstStage, new: .exceptionReview,
                      reason: L(shown: "batch edit completed"), actor: .system)
            try audit(db, projectID: project.id, runID: runID, old: secondStage, new: .exportReview,
                      reason: L(shown: "photographer accepted edit result"), actor: .user)
            return project
        }
    }

    func run(id: UUID) throws -> WorkflowRun? { try one(try database(), "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [id.uuidString]) { try Self.runRow($0) } }
    func latestRun(projectID: UUID, operation: String) throws -> WorkflowRun? {
        let db = try database()
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE project_id=? ORDER BY rowid DESC", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            let value = try Self.runRow(stmt)
            if value.operation == operation { return value }
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return nil
    }
    func latestCheckpoint(runID: UUID) throws -> WorkflowCheckpoint? {
        try one(try database(), "SELECT id,run_id,sequence,payload FROM workflow_checkpoint WHERE run_id=? ORDER BY sequence DESC LIMIT 1", [runID.uuidString]) {
            try Self.checkpointRow($0)
        }
    }

    /// Validates that a run still owns its project snapshot before mutating shared project items.
    private func validatedItemsForExclusiveMutation(_ db: OpaquePointer, runValue: WorkflowRun) throws -> [WorkflowItem] {
        if let other = try one(db, "SELECT id FROM workflow_run WHERE project_id=? AND status='running' AND id<>? LIMIT 1", [runValue.projectID.uuidString, runValue.id.uuidString], { String(cString: sqlite3_column_text($0, 0)) }), !other.isEmpty {
            throw WorkflowError.projectBusy(runValue.projectID)
        }
        let currentItems = try items(projectID: runValue.projectID)
        let selected = currentItems.filter { runValue.itemVersions[$0.id] != nil }
        guard selected.count == runValue.itemVersions.count else { throw WorkflowError.checkpointConflict }
        for item in selected {
            guard let expected = runValue.itemVersions[item.id], expected == item.version else {
                throw WorkflowError.versionConflict(expected: runValue.itemVersions[item.id] ?? -1, actual: item.version)
            }
        }
        return selected
    }

    func setRun(_ id: UUID, to next: WorkflowRunStatus, failure: WorkflowFailureKind? = nil, retry: Bool = false, reason: String) throws -> WorkflowRun {
        try transaction { db in
            guard var value = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [id.uuidString], { try Self.runRow($0) }) else { throw WorkflowError.notFound(id.uuidString) }
            if next == .running {
                _ = try validatedItemsForExclusiveMutation(db, runValue: value)
            }
            let previousStatus = value.status
            try WorkflowStateMachine.permits(previousStatus, next)
            value.status = next; value.failure = failure
            if retry { value.retryCount += 1 }
            if next == .running { value.startedAt = value.startedAt ?? Date(); value.endedAt = nil }
            if [.completed, .failed, .cancelled].contains(next) { value.endedAt = Date() }
            try fault(.state); try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [value.status.rawValue, try Self.data(value), value.id.uuidString])
            try audit(db, projectID: value.projectID, runID: value.id, old: nil, new: nil, reason: reason, actor: .system, oldRun: previousStatus, newRun: next)
            return value
        }
    }

    func save(_ checkpoint: WorkflowCheckpoint) throws {
        try transaction { db in
            guard let current = try run(id: checkpoint.runID), current.status == .running else { throw WorkflowError.checkpointConflict }
            try fault(.checkpoint)
            try run(db, "INSERT INTO workflow_checkpoint(id,run_id,sequence,payload) VALUES(?,?,?,?)", [checkpoint.id.uuidString, checkpoint.runID.uuidString, checkpoint.sequence, try Self.data(checkpoint)])
            try audit(db, projectID: current.projectID, runID: current.id, old: nil, new: nil, reason: L(shown: "checkpoint \(checkpoint.sequence)"), actor: .system)
        }
    }

    /// Applies a user or library-side item change outside a running workflow.
    /// Paused or interrupted runs deliberately retain their old snapshot so resume detects the conflict.
    func updateItemOutsideRun(_ item: WorkflowItem, expectedVersion: Int, reason: String) throws -> WorkflowItem {
        try transaction { db in
            if try one(db, "SELECT id FROM workflow_run WHERE project_id=? AND status='running' LIMIT 1", [item.projectID.uuidString], { Self.text($0, 0) }) != nil {
                throw WorkflowError.projectBusy(item.projectID)
            }
            guard var current = try one(db, "SELECT id,project_id,photo_reference,state,version,payload FROM workflow_item WHERE id=?", [item.id.uuidString], { try Self.itemRow($0) }) else {
                throw WorkflowError.notFound(item.id.uuidString)
            }
            guard current.projectID == item.projectID else { throw WorkflowError.notFound(item.id.uuidString) }
            guard current.version == expectedVersion else {
                throw WorkflowError.versionConflict(expected: expectedVersion, actual: current.version)
            }
            current.state = item.state
            current.failure = item.failure
            current.retryCount = item.retryCount
            current.version += 1
            current.updatedAt = Date()
            try run(db, "UPDATE workflow_item SET state=?,version=?,payload=? WHERE id=?", [current.state.rawValue, current.version, try Self.data(current), current.id.uuidString])
            try audit(db, projectID: current.projectID, runID: nil, old: nil, new: nil, reason: reason, actor: .user)
            return current
        }
    }

    func completeItem(runID: UUID, itemID: UUID, expectedVersion: Int, reason: String) throws -> WorkflowItem {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }), runValue.status == .running else { throw WorkflowError.invalidRunTransition(from: (try run(id: runID))?.status ?? .notStarted, to: .completed) }
            guard var item = try one(db, "SELECT id,project_id,photo_reference,state,version,payload FROM workflow_item WHERE id=?", [itemID.uuidString], { try Self.itemRow($0) }), item.projectID == runValue.projectID else { throw WorkflowError.notFound(itemID.uuidString) }
            guard item.version == expectedVersion, runValue.itemVersions[itemID] == expectedVersion else { throw WorkflowError.versionConflict(expected: runValue.itemVersions[itemID] ?? -1, actual: item.version) }
            item.state = .completed; item.failure = nil; item.version += 1; item.updatedAt = Date()
            try fault(.state); try run(db, "UPDATE workflow_item SET state=?,version=?,payload=? WHERE id=?", [item.state.rawValue, item.version, try Self.data(item), item.id.uuidString])
            runValue.itemVersions[item.id] = item.version
            try run(db, "UPDATE workflow_run SET payload=? WHERE id=?", [try Self.data(runValue), runValue.id.uuidString])
            try audit(db, projectID: runValue.projectID, runID: runValue.id, old: nil, new: nil, reason: reason, actor: .system)
            return item
        }
    }

    /// Completes a running workflow only after every item in its frozen scope is complete and version-aligned.
    func completeRun(runID: UUID, reason: String) throws -> WorkflowRun {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }) else {
                throw WorkflowError.notFound(runID.uuidString)
            }
            guard runValue.status == .running else {
                throw WorkflowError.invalidRunTransition(from: runValue.status, to: .completed)
            }
            let currentItems = try items(projectID: runValue.projectID)
            let selectedItems = currentItems.filter { runValue.itemVersions[$0.id] != nil }
            guard !selectedItems.isEmpty, selectedItems.count == runValue.itemVersions.count else { throw WorkflowError.checkpointConflict }
            for item in selectedItems {
                guard runValue.itemVersions[item.id] == item.version else {
                    throw WorkflowError.versionConflict(expected: runValue.itemVersions[item.id] ?? -1, actual: item.version)
                }
                guard item.state == .completed else { throw WorkflowError.checkpointConflict }
            }
            let old = runValue.status
            runValue.status = .completed
            runValue.failure = nil
            runValue.endedAt = Date()
            try fault(.state)
            try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            try audit(db, projectID: runValue.projectID, runID: runValue.id, old: nil, new: nil,
                      reason: reason, actor: .system, oldRun: old, newRun: .completed)
            return runValue
        }
    }

    func failItemAndRun(runID: UUID, itemID: UUID, expectedVersion: Int, kind: WorkflowFailureKind, reason: String) throws {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }), runValue.status == .running else { throw WorkflowError.notFound(runID.uuidString) }
            guard var item = try one(db, "SELECT id,project_id,photo_reference,state,version,payload FROM workflow_item WHERE id=?", [itemID.uuidString], { try Self.itemRow($0) }), item.projectID == runValue.projectID else { throw WorkflowError.notFound(itemID.uuidString) }
            guard item.version == expectedVersion, runValue.itemVersions[itemID] == expectedVersion else { throw WorkflowError.versionConflict(expected: runValue.itemVersions[itemID] ?? -1, actual: item.version) }
            item.state = .failed; item.failure = kind; item.retryCount += 1; item.version += 1; item.updatedAt = Date()
            try fault(.state); try run(db, "UPDATE workflow_item SET state=?,version=?,payload=? WHERE id=?", [item.state.rawValue, item.version, try Self.data(item), item.id.uuidString])
            runValue.itemVersions[item.id] = item.version; let old = runValue.status; runValue.status = .failed; runValue.failure = kind; runValue.endedAt = Date()
            try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            try audit(db, projectID: runValue.projectID, runID: runValue.id, old: nil, new: nil, reason: reason, actor: .system, oldRun: old, newRun: .failed)
        }
    }

    func saveCheckpointAndPause(runID: UUID, payload: Data) throws {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }), runValue.status == .running else { throw WorkflowError.checkpointConflict }
            let current = try items(projectID: runValue.projectID); let completed = Set(current.filter { $0.state == .completed }.map(\.id))
            let prior = try one(db, "SELECT MAX(sequence) FROM workflow_checkpoint WHERE run_id=?", [runID.uuidString], { Int(sqlite3_column_int64($0, 0)) }) ?? 0
            let checkpoint = WorkflowCheckpoint(runID: runID, sequence: prior + 1, completedItemIDs: completed, payload: payload)
            try fault(.checkpoint); try run(db, "INSERT INTO workflow_checkpoint(id,run_id,sequence,payload) VALUES(?,?,?,?)", [checkpoint.id.uuidString, checkpoint.runID.uuidString, checkpoint.sequence, try Self.data(checkpoint)])
            let old = runValue.status; runValue.status = .paused
            try fault(.state); try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            try audit(db, projectID: runValue.projectID, runID: runValue.id, old: nil, new: nil, reason: L(shown: "paused"), actor: .system, oldRun: old, newRun: .paused)
        }
    }

    /// Cancelling preserves completed and failed items; pending/running items become cancelled in the same transaction.
    func cancelRunAndItems(runID: UUID, reason: String) throws {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }) else { throw WorkflowError.notFound(runID.uuidString) }
            let itemsNow = try validatedItemsForExclusiveMutation(db, runValue: runValue)
            for var item in itemsNow where item.state == .pending || item.state == .running {
                item.state = .cancelled; item.version += 1; item.updatedAt = Date(); runValue.itemVersions[item.id] = item.version
                try run(db, "UPDATE workflow_item SET state=?,version=?,payload=? WHERE id=?", [item.state.rawValue, item.version, try Self.data(item), item.id.uuidString])
            }
            let old = runValue.status; try WorkflowStateMachine.permits(old, .cancelled); runValue.status = .cancelled; runValue.endedAt = Date()
            try fault(.state); try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            try audit(db, projectID: runValue.projectID, runID: runValue.id, old: nil, new: nil, reason: reason, actor: .system, oldRun: old, newRun: .cancelled)
        }
    }

    /// retryAll resets every non-completed item; completed items are deliberately never re-run by default.
    func retryRun(runID: UUID, failedOnly: Bool, reason: String) throws -> WorkflowRun {
        try transaction { db in
            guard var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }) else { throw WorkflowError.notFound(runID.uuidString) }
            guard runValue.status == .failed || runValue.status == .cancelled || runValue.status == .interrupted else { throw WorkflowError.invalidRunTransition(from: runValue.status, to: .running) }
            let itemsNow = try validatedItemsForExclusiveMutation(db, runValue: runValue)
            for var item in itemsNow where item.state != .completed && (!failedOnly || item.state == .failed) {
                item.state = .pending; item.failure = nil; item.version += 1; item.updatedAt = Date(); runValue.itemVersions[item.id] = item.version
                try run(db, "UPDATE workflow_item SET state=?,version=?,payload=? WHERE id=?", [item.state.rawValue, item.version, try Self.data(item), item.id.uuidString])
            }
            let old = runValue.status; runValue.status = .running; runValue.failure = nil; runValue.retryCount += 1; runValue.endedAt = nil
            try fault(.state); try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            try audit(db, projectID: runValue.projectID, runID: runValue.id, old: nil, new: nil, reason: reason, actor: .system, oldRun: old, newRun: .running)
            return runValue
        }
    }

    func recoverInterruptedRuns() throws -> [WorkflowRun] {
        try transaction { db in
            var runs: [WorkflowRun] = []
            var stmt: OpaquePointer?
            let prepared = sqlite3_prepare_v2(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE status='running' ORDER BY rowid", -1, &stmt, nil)
            guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
            defer { sqlite3_finalize(stmt) }
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                runs.append(try Self.runRow(stmt))
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }

            var recovered: [WorkflowRun] = []
            for var value in runs {
                let old = value.status
                try WorkflowStateMachine.permits(old, .interrupted)
                value.status = .interrupted
                value.endedAt = nil
                try fault(.state)
                try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?", [value.status.rawValue, try Self.data(value), value.id.uuidString])
                try audit(db, projectID: value.projectID, runID: value.id, old: nil, new: nil,
                          reason: L(shown: "interrupted by restart"), actor: .system,
                          oldRun: old, newRun: .interrupted)
                recovered.append(value)
            }
            return recovered
        }
    }

    private static func persistedEnum<T: RawRepresentable>(_ type: T.Type, rawValue: String?) throws -> T? where T.RawValue == String {
        guard let rawValue else { return nil }
        guard let value = T(rawValue: rawValue) else {
            throw WorkflowError.unsupportedData(type: String(describing: T.self), rawValue: rawValue)
        }
        return value
    }

    func setCombinationScope(_ scope: WorkflowCombinationScope, actor: WorkflowActorKind = .user) throws {
        guard actor == .user else { throw WorkflowError.humanConfirmationRequired(.batchReady) }
        guard scope.projectKind == .event ? scope.productKind == nil : scope.productKind != nil else {
            throw WorkflowError.corruptDatabase("combination scope kind and product subtype disagree")
        }
        try transaction { db in
            try run(db, "INSERT INTO workflow_combination_scope(preset_id,project_kind,product_kind,payload) VALUES(?,?,?,?) ON CONFLICT(preset_id) DO UPDATE SET project_kind=excluded.project_kind,product_kind=excluded.product_kind,payload=excluded.payload",
                    [scope.presetID.uuidString, scope.projectKind.rawValue,
                     scope.productKind?.rawValue as Any, try Self.data(scope)])
        }
    }

    func combinationScope(presetID: UUID) throws -> WorkflowCombinationScope? {
        try one(try database(), "SELECT preset_id,project_kind,product_kind,payload FROM workflow_combination_scope WHERE preset_id=?", [presetID.uuidString]) {
            try Self.combinationScopeRow($0)
        }
    }

    func combinationScopes() throws -> [WorkflowCombinationScope] {
        let db = try database()
        var output: [WorkflowCombinationScope] = []
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT preset_id,project_kind,product_kind,payload FROM workflow_combination_scope ORDER BY rowid", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            output.append(try Self.combinationScopeRow(stmt))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return output
    }

    func audits(projectID: UUID) throws -> [WorkflowAuditEntry] {
        let db = try database(); var rows: [WorkflowAuditEntry] = []; var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT id,project_id,run_id,old_stage,new_stage,old_run_status,new_run_status,reason,actor,created_at FROM workflow_audit WHERE project_id=? ORDER BY id", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            let text: (Int32) -> String? = { sqlite3_column_text(stmt, $0).map { String(cString: $0) } }
            guard let projectText = text(1), let rowProjectID = UUID(uuidString: projectText) else {
                throw WorkflowError.corruptDatabase("invalid audit project identifier")
            }
            let runID: UUID?
            if let runText = text(2) {

                guard let parsed = UUID(uuidString: runText) else { throw WorkflowError.corruptDatabase("invalid audit run identifier") }
                runID = parsed
            } else {
                runID = nil
            }
            guard let reason = text(7), let actorRawValue = text(8),
                  let actor = try Self.persistedEnum(WorkflowActorKind.self, rawValue: actorRawValue) else {
                throw WorkflowError.corruptDatabase("audit required value is null")
            }
            rows.append(.init(
                id: sqlite3_column_int64(stmt, 0), projectID: rowProjectID, runID: runID,
                oldStage: try Self.persistedEnum(WorkflowStage.self, rawValue: text(3)),
                newStage: try Self.persistedEnum(WorkflowStage.self, rawValue: text(4)),
                oldRunStatus: try Self.persistedEnum(WorkflowRunStatus.self, rawValue: text(5)),
                newRunStatus: try Self.persistedEnum(WorkflowRunStatus.self, rawValue: text(6)),
                reason: reason, actor: actor, createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return rows
    }

    private func cullingRecords(_ db: OpaquePointer, projectID: UUID) throws -> [WorkflowCullingRecord] {
        var output: [WorkflowCullingRecord] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id,project_id,item_id,group_key,version,payload FROM workflow_culling WHERE project_id=? ORDER BY group_key,version,rowid"
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            output.append(try Self.cullingRow(stmt))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return output
    }

    func cullingRecords(projectID: UUID) throws -> [WorkflowCullingRecord] {
        try cullingRecords(try database(), projectID: projectID)
    }

    /// Replaces one complete deterministic analysis while preserving every photographer decision.
    func replaceCulling(projectID: UUID, records: [WorkflowCullingRecord]) throws -> [WorkflowCullingRecord] {
        try transaction { db in
            let itemsNow = try items(projectID: projectID)
            let itemIDs = Set(itemsNow.map(\.id))
            guard records.count == itemsNow.count, Set(records.map(\.itemID)) == itemIDs,
                  records.allSatisfy({ $0.projectID == projectID }) else {
                throw WorkflowError.corruptDatabase("culling analysis does not cover the frozen project scope")
            }
            let prior = Dictionary(uniqueKeysWithValues: try cullingRecords(db, projectID: projectID).map { ($0.itemID, $0) })
            try run(db, "DELETE FROM workflow_culling WHERE project_id=?", [projectID.uuidString])
            var saved: [WorkflowCullingRecord] = []
            for proposed in records {
                var value = proposed
                if let old = prior[value.itemID] {
                    value.id = old.id
                    value.decision = old.decision
                    value.version = old.version + 1
                }
                value.updatedAt = Date()
                try run(db, "INSERT INTO workflow_culling(id,project_id,item_id,group_key,version,payload) VALUES(?,?,?,?,?,?)",
                        [value.id.uuidString, projectID.uuidString, value.itemID.uuidString,
                         value.groupKey, value.version, try Self.data(value)])
                saved.append(value)
            }
            try audit(db, projectID: projectID, runID: nil, old: nil, new: nil,
                      reason: L(shown: "culling suggestions updated"), actor: .system)
            return saved.sorted { ($0.groupKey, $0.position) < ($1.groupKey, $1.position) }
        }
    }

    func decideCulling(recordID: UUID, expectedVersion: Int, decision: WorkflowCullingDecision,
                       actor: WorkflowActorKind = .user) throws -> WorkflowCullingRecord {
        try transaction { db in
            guard var value = try one(db, "SELECT id,project_id,item_id,group_key,version,payload FROM workflow_culling WHERE id=?", [recordID.uuidString], { try Self.cullingRow($0) }) else {
                throw WorkflowError.notFound(recordID.uuidString)
            }
            guard value.version == expectedVersion else {
                throw WorkflowError.versionConflict(expected: expectedVersion, actual: value.version)
            }
            guard actor == .user else { throw WorkflowError.humanConfirmationRequired(.selectionConfirmed) }
            value.decision = decision
            value.version += 1
            value.updatedAt = Date()
            try run(db, "UPDATE workflow_culling SET version=?,payload=? WHERE id=?",
                    [value.version, try Self.data(value), value.id.uuidString])
            try audit(db, projectID: value.projectID, runID: nil, old: nil, new: nil,
                      reason: L(shown: "photographer changed culling decision to \(decision.rawValue)"), actor: actor)
            return value
        }
    }

    func acceptCullingSuggestions(projectID: UUID) throws -> [WorkflowCullingRecord] {
        try transaction { db in
            let records = try cullingRecords(db, projectID: projectID)
            guard !records.isEmpty else { throw WorkflowError.notFound(projectID.uuidString) }
            var saved: [WorkflowCullingRecord] = []
            for var value in records {
                value.decision = value.effectiveDecision
                value.version += 1
                value.updatedAt = Date()
                try run(db, "UPDATE workflow_culling SET version=?,payload=? WHERE id=?",
                        [value.version, try Self.data(value), value.id.uuidString])
                saved.append(value)
            }
            try audit(db, projectID: projectID, runID: nil, old: nil, new: nil,
                      reason: L(shown: "photographer accepted culling suggestions"), actor: .user)
            return saved
        }
    }

    func clearCullingDecision(recordID: UUID, expectedVersion: Int) throws -> WorkflowCullingRecord {
        try transaction { db in
            guard var value = try one(db, "SELECT id,project_id,item_id,group_key,version,payload FROM workflow_culling WHERE id=?", [recordID.uuidString], { try Self.cullingRow($0) }) else {
                throw WorkflowError.notFound(recordID.uuidString)
            }
            guard value.version == expectedVersion else {
                throw WorkflowError.versionConflict(expected: expectedVersion, actual: value.version)
            }
            value.decision = nil
            value.version += 1
            value.updatedAt = Date()
            try run(db, "UPDATE workflow_culling SET version=?,payload=? WHERE id=?",
                    [value.version, try Self.data(value), value.id.uuidString])
            try audit(db, projectID: value.projectID, runID: nil, old: nil, new: nil,
                      reason: L(shown: "photographer restored culling suggestion"), actor: .user)
            return value
        }
    }

    func save(_ manifest: DeliveryManifest) throws {
        try transaction { db in

            if let runID = manifest.runID {
                guard let runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }) else {
                    throw WorkflowError.notFound(runID.uuidString)
                }
                guard runValue.projectID == manifest.projectID else {
                    throw WorkflowError.corruptDatabase("delivery manifest project disagrees with its run")
                }
            }
            try run(db, "INSERT INTO delivery_manifest(id,project_id,run_id,payload) VALUES(?,?,?,?)",
                    [manifest.id.uuidString, manifest.projectID.uuidString, manifest.runID?.uuidString as Any, try Self.data(manifest)])
        }
    }

    /// Saves the manifest, completes its run and advances the project to delivered in one transaction.
    func finalizeDelivery(_ manifest: DeliveryManifest, expectedProjectVersion: Int, reason: String) throws -> (WorkflowProject, WorkflowRun) {
        try transaction { db in
            guard let runID = manifest.runID,
                  var runValue = try one(db, "SELECT id,project_id,status,idempotency_key,payload FROM workflow_run WHERE id=?", [runID.uuidString], { try Self.runRow($0) }),
                  runValue.projectID == manifest.projectID else {
                throw WorkflowError.notFound(manifest.runID?.uuidString ?? manifest.id.uuidString)
            }
            guard runValue.status == .running else {
                throw WorkflowError.invalidRunTransition(from: runValue.status, to: .completed)
            }
            let currentItems = try items(projectID: runValue.projectID)
            let selectedItems = currentItems.filter { runValue.itemVersions[$0.id] != nil }
            guard !selectedItems.isEmpty, selectedItems.count == runValue.itemVersions.count else { throw WorkflowError.checkpointConflict }
            for item in selectedItems {
                guard runValue.itemVersions[item.id] == item.version else {
                    throw WorkflowError.versionConflict(expected: runValue.itemVersions[item.id] ?? -1, actual: item.version)
                }
                guard item.state == .completed else { throw WorkflowError.checkpointConflict }
            }
            guard var project = try one(db, "SELECT id,title,stage,version,payload FROM workflow_project WHERE id=?", [manifest.projectID.uuidString], { try Self.projectRow($0) }) else {
                throw WorkflowError.notFound(manifest.projectID.uuidString)
            }
            guard project.version == expectedProjectVersion else {
                throw WorkflowError.versionConflict(expected: expectedProjectVersion, actual: project.version)
            }
            try WorkflowStateMachine.permits(project.stage, .delivered, actor: .system)

            try run(db, "INSERT INTO delivery_manifest(id,project_id,run_id,payload) VALUES(?,?,?,?)",
                    [manifest.id.uuidString, manifest.projectID.uuidString, runID.uuidString, try Self.data(manifest)])
            let oldRun = runValue.status
            runValue.status = .completed
            runValue.failure = nil
            runValue.endedAt = Date()

            try run(db, "UPDATE workflow_run SET status=?,payload=? WHERE id=?",
                    [runValue.status.rawValue, try Self.data(runValue), runValue.id.uuidString])
            let oldStage = project.stage
            project.stage = .delivered
            project.version += 1
            project.updatedAt = Date()
            try run(db, "UPDATE workflow_project SET stage=?,version=?,payload=? WHERE id=?",
                    [project.stage.rawValue, project.version, try Self.data(project), project.id.uuidString])
            try audit(db, projectID: project.id, runID: runID, old: nil, new: nil,
                      reason: L(shown: "delivery run completed"), actor: .system,
                      oldRun: oldRun, newRun: .completed)
            try audit(db, projectID: project.id, runID: runID, old: oldStage, new: .delivered,
                      reason: reason, actor: .system)
            return (project, runValue)
        }
    }

    func manifests(projectID: UUID) throws -> [DeliveryManifest] {
        let db = try database()
        var output: [DeliveryManifest] = []
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT id,project_id,run_id,payload FROM delivery_manifest WHERE project_id=? ORDER BY rowid", -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else { throw Self.sqliteError(db, code: prepared) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, projectID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            output.append(try Self.manifestRow(stmt))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw Self.sqliteError(db, code: step) }
        return output
    }

    private func audit(_ db: OpaquePointer, projectID: UUID, runID: UUID?, old: WorkflowStage?, new: WorkflowStage?, reason: String, actor: WorkflowActorKind,
                       oldRun: WorkflowRunStatus? = nil, newRun: WorkflowRunStatus? = nil) throws {
        try fault(.audit)
        try run(db, "INSERT INTO workflow_audit(project_id,run_id,old_stage,new_stage,old_run_status,new_run_status,reason,actor,created_at) VALUES(?,?,?,?,?,?,?,?,?)", [projectID.uuidString, runID?.uuidString as Any, old?.rawValue as Any, new?.rawValue as Any, oldRun?.rawValue as Any, newRun?.rawValue as Any, reason, actor.rawValue, Date().timeIntervalSince1970])
    }
}
