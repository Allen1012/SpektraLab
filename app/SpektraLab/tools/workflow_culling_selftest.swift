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
    static func main() async {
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
            let edgeItems = [
                item("A0", seconds: 0, rating: 5, severe: true, camera: "A"),
                item("A3", seconds: 3, rating: 0, camera: "A"),
                item("A3001", seconds: 6.001, camera: "A"),
                item("B3001", seconds: 6.001, camera: "B"),
                item("U1", seconds: 10, unreadable: true, camera: ""),
                item("U2", seconds: 11, unreadable: true, camera: "")
            ]
            let edge = try WorkflowEventCullingRules.analyze(project: project, items: edgeItems)
            let groups = Dictionary(grouping: edge, by: \.groupKey)
            check.expect(groups.count == 4, "exact gap groups together, larger gap and another camera split groups")
            let firstGroup = groups.values.first { $0.contains { $0.itemID == edgeItems[0].id } } ?? []
            check.expect(firstGroup.first { $0.itemID == edgeItems[1].id }?.suggestion == .keep,
                         "readable normal frame wins over severe-exposure high rating")
            let unreadable = groups.values.first { $0.contains { $0.itemID == edgeItems[4].id } } ?? []
            check.expect(unreadable.contains { $0.suggestion == .review } && !unreadable.contains { $0.suggestion == .keep },
                         "all-unreadable group forces explicit photographer review")
            let sameTime = [item("same-b", seconds: 30), item("same-a", seconds: 30)]
            let ordered = try WorkflowEventCullingRules.analyze(project: project, items: sameTime)
            check.expect(ordered.map { $0.itemID } == sameTime.sorted { $0.photo.reference < $1.photo.reference }.map { $0.id },
                         "same timestamp ordering is stable by photo reference")
        } catch {
            print("  FAILED: culling edge rules threw \(error)")
            check.failed += 1
        }

        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("workflow-culling-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = WorkflowStore(url: root.appendingPathComponent("workflow.sqlite"), cleanupDirectory: root)
            let storedProject = WorkflowProject(id: project.id, title: project.title, kind: .event,
                                                sourceID: "catalog", photoSnapshot: items.map(\.photo))
            _ = try await store.create(storedProject, items: items)
            let proposed = try WorkflowEventCullingRules.analyze(project: storedProject, items: items)
            let saved = try await store.replaceCulling(projectID: storedProject.id, records: proposed)
            let persistedCount = try await store.cullingRecords(projectID: storedProject.id).count
            check.expect(saved.count == items.count && persistedCount == items.count,
                         "complete deterministic analysis is persisted")
            let target = saved.first!
            let decided = try await store.decideCulling(recordID: target.id, expectedVersion: target.version, decision: .keep)
            check.expect(decided.decision == .keep && decided.version == target.version + 1,
                         "photographer decision is versioned")
            let rerun = try await store.replaceCulling(projectID: storedProject.id, records: proposed)
            let kept = rerun.first { $0.itemID == target.itemID }
            check.expect(kept?.decision == .keep && kept?.version == decided.version + 1,
                         "rule rerun preserves the photographer decision")
            do {
                _ = try await store.decideCulling(recordID: target.id, expectedVersion: target.version, decision: .reject)
                check.expect(false, "stale culling decision cannot overwrite a newer decision")
            } catch WorkflowError.versionConflict {
                check.expect(true, "stale culling decision cannot overwrite a newer decision")
            }
            try await store.delete(projectID: storedProject.id)
            let remaining = try await store.cullingRecords(projectID: storedProject.id)
            check.expect(remaining.isEmpty,
                         "deleting a workflow project cascades only its culling records")
        } catch {
            print("  FAILED: culling persistence threw \(error)")
            check.failed += 1
        }

        do {
            let productPhotos = [
                WorkflowPhotoSnapshot(reference: "P1-front", sourceFingerprint: "p1-front",
                                      metadata: ["fileName": "P1_front.nef", "productCode": "P1", "rating": "5"]),
                WorkflowPhotoSnapshot(reference: "P1-side", sourceFingerprint: "p1-side",
                                      metadata: ["fileName": "P1_side.nef", "productCode": "P1", "highlightRisk": "true"]),
                WorkflowPhotoSnapshot(reference: "P2-food", sourceFingerprint: "p2-food",
                                      metadata: ["fileName": "P2_food.nef", "productCode": "P2",
                                                 "foodColourRisk": "true", "foodTextureRisk": "true"])
            ]
            let product = WorkflowProject(title: "Food", kind: .product, productKind: .food,
                                          sourceID: "catalog", photoSnapshot: productPhotos)
            let productItems = productPhotos.map { WorkflowItem(projectID: product.id, photo: $0) }
            let records = try WorkflowProductCullingRules.analyze(project: product, items: productItems)
            let groups = Dictionary(grouping: records, by: \.groupKey)
            check.expect(groups.count == 2, "product code creates two explicit product groups")
            let p1Group = groups.values.first { $0.contains { $0.itemID == productItems[0].id } } ?? []
            check.expect(p1Group.contains { $0.suggestion == .keep }, "healthy product group has a keep representative")
            let highlight = records.first { $0.itemID == productItems[1].id }
            check.expect(highlight?.suggestion == .suggestReject && highlight?.reasons.contains(.highlightRisk) == true,
                         "product highlight risk is explainable")
            let food = records.first { $0.itemID == productItems[2].id }
            check.expect(food?.suggestion == .review && food?.reasons.contains(.foodColourRisk) == true
                         && food?.reasons.contains(.foodTextureRisk) == true,
                         "food risk representative requires review with independent colour and texture reasons")
            check.expect(records.allSatisfy { $0.ruleVersion == "product-v1-food" },
                         "product subtype is frozen in the rule version")

            let still = WorkflowProject(title: "Still", kind: .product, productKind: .creativeStillLife,
                                        sourceID: "catalog", photoSnapshot: productPhotos)
            let stillItems = productPhotos.map { WorkflowItem(projectID: still.id, photo: $0) }
            let stillRecords = try WorkflowProductCullingRules.analyze(project: still, items: stillItems)
            check.expect(stillRecords.allSatisfy { !$0.reasons.contains(.foodColourRisk) && !$0.reasons.contains(.foodTextureRisk) },
                         "creative still-life template never applies food-only reasons")

            let fallbackPhotos = [
                WorkflowPhotoSnapshot(reference: "one", sourceFingerprint: "/shoot/a/IMG_0001.NEF",
                                      metadata: ["fileName": "IMG_0001.NEF", "parentFolder": "/shoot/a"]),
                WorkflowPhotoSnapshot(reference: "two", sourceFingerprint: "/shoot/a/IMG_0002.NEF",
                                      metadata: ["fileName": "IMG_0002.NEF", "parentFolder": "/shoot/a", "productCode": "   "]),
                WorkflowPhotoSnapshot(reference: "three", sourceFingerprint: "/other/a/IMG_0001.NEF",
                                      metadata: ["fileName": "IMG_0001.NEF", "parentFolder": "/other/a"])
            ]
            let fallbackProject = WorkflowProject(title: "Fallback", kind: .product, productKind: .standardProduct,
                                                  sourceID: "catalog", photoSnapshot: fallbackPhotos)
            let fallbackItems = fallbackPhotos.map { WorkflowItem(projectID: fallbackProject.id, photo: $0) }
            let fallback = try WorkflowProductCullingRules.analyze(project: fallbackProject, items: fallbackItems)
            check.expect(Set(fallback.map(\.groupKey)).count == 3,
                         "generic IMG names and equal leaf folders do not imply one product")
            check.expect(fallback.allSatisfy { $0.reasons.contains(.missingProductCode) },
                         "missing and blank product codes are explained")
            var folderPhotos = fallbackPhotos
            for index in folderPhotos.indices {
                folderPhotos[index].metadata["parentFolder"] = "/shoot/a"
                folderPhotos[index].metadata["groupByFolder"] = "true"
            }
            let folderProject = WorkflowProject(title: "Folder", kind: .product, productKind: .standardProduct,
                                                sourceID: "catalog", photoSnapshot: folderPhotos)
            let folderItems = folderPhotos.map { WorkflowItem(projectID: folderProject.id, photo: $0) }
            let folderGrouped = try WorkflowProductCullingRules.analyze(project: folderProject, items: folderItems)
            check.expect(Set(folderGrouped.map(\.groupKey)).count == 1,
                         "explicit folder grouping uses the full standardized folder path")
        } catch {
            print("  FAILED: product culling rules threw \(error)")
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
