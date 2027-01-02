// workflow_culling_selftest.swift — deterministic event grouping and suggestion invariants.

import Foundation

private struct CullingCheck {
    var passed = 0, failed = 0
    mutating func expect(_ value: Bool, _ message: String) {
        if value { passed += 1 } else { failed += 1; print("  FAILED: \(message)") }
    }
}

@main
struct WorkflowCullingSelfTest {
    static func main() {
        var check = CullingCheck()
        let base = Date(timeIntervalSince1970: 1_000)
        let project = WorkflowProject(title: "Event", kind: .event, sourceID: "catalog", photoSnapshot: [])
        func item(_ name: String, seconds: Double?, rating: Int = 0,
                  severe: Bool = false, unreadable: Bool = false, camera: String = "A") -> WorkflowItem {
            var metadata = ["fileName": name, "rating": String(rating), "cameraModel": camera]
            if severe { metadata["severeExposure"] = "true" }
            if unreadable { metadata["unreadable"] = "true" }
            let photo = WorkflowPhotoSnapshot(reference: name, sourceFingerprint: "sha-\(name)",
                                               capturedAt: seconds.map { base.addingTimeInterval($0) }, metadata: metadata)
            return WorkflowItem(projectID: project.id, photo: photo)
        }
        let items = [
            item("A-1", seconds: 0, rating: 1),
            item("A-2", seconds: 1, rating: 5),
            item("A-3", seconds: 2, severe: true),
            item("B-1", seconds: 20, unreadable: true),
            item("B-2", seconds: 21),
            item("No-Time", seconds: nil)
        ]
        do {
            let first = try WorkflowEventCullingRules.analyze(project: project, items: items)
            let second = try WorkflowEventCullingRules.analyze(project: project, items: items.reversed())
            let signature: ([WorkflowCullingRecord]) -> [String] = { records in
                records.map { "\($0.itemID.uuidString)|\($0.groupKey)|\($0.position)|\($0.suggestion.rawValue)|\($0.reasons.map(\.rawValue).joined(separator: ","))" }
            }
            check.expect(signature(first) == signature(second),
                         "same input produces deterministic groups and suggestions")
            let grouped = Dictionary(grouping: first, by: \.groupKey)
            check.expect(grouped.count == 3, "time gaps and missing capture time form three groups")
            check.expect(grouped.values.allSatisfy { $0.contains { $0.suggestion == .keep } },
                         "every event group keeps at least one candidate")
            let high = first.first { $0.itemID == items[1].id }
            check.expect(high?.suggestion == .keep && high?.reasons.contains(.existingHighRating) == true,
                         "existing high rating wins its burst group")
            let severe = first.first { $0.itemID == items[2].id }
            check.expect(severe?.suggestion == .suggestReject && severe?.reasons == [.severeExposure],
                         "severe exposure is an explainable reject suggestion")
            let unreadableGroup = grouped.values.first { $0.contains { $0.itemID == items[3].id } } ?? []
            check.expect(unreadableGroup.contains { $0.itemID == items[4].id && $0.suggestion == .keep },
                         "an unreadable frame cannot remove the group's readable candidate")
            var decided = first[0]
            decided.decision = .keep
            decided.suggestion = .suggestReject
            check.expect(decided.effectiveDecision == .keep, "photographer decision always wins over a suggestion")
            check.expect(first.allSatisfy { $0.ruleVersion == "event-v1" }, "every suggestion records its rule version")
        } catch {
            print("  FAILED: culling rules threw \(error)")
            check.failed += 1
        }
        do {
            let product = WorkflowProject(title: "Product", kind: .product, productKind: .standardProduct,
                                          sourceID: "catalog", photoSnapshot: [])
            _ = try WorkflowEventCullingRules.analyze(project: product, items: [])
            check.expect(false, "event rules reject a product project")
        } catch WorkflowCullingError.wrongProjectKind {
            check.expect(true, "event rules reject a product project")
        } catch {
            check.expect(false, "event rules return their own wrong-kind error")
        }
        print("workflow culling checks: \(check.passed) passed, \(check.failed) failed")
        exit(check.failed == 0 ? 0 : 1)
    }
}
