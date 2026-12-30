import SwiftUI

struct ExportWatermarkSessionControls: View {
    @Binding var target: ExportWatermarkEditTarget
    let hasCurrent: Bool
    let currentState: ExportWatermarkFrameState?
    let originalNote: String?
    let canUndo: Bool
    let canRedo: Bool
    let canSync: Bool
    let hasOverrides: Bool
    let enabled: Bool
    let undo: () -> Void
    let redo: () -> Void
    let restoreFollow: () -> Void
    let disable: () -> Void
    let sync: () -> Void
    let overwrite: () -> Void
    @State private var confirmsOverwrite = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("Editing range")).font(Theme.Font.ui(12, .semibold)).foregroundStyle(Theme.text)
                Spacer()
                Button(action: undo) { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!enabled || !canUndo)
                    .accessibilityLabel(L("Undo Watermark Adjustment"))
                    .accessibilityIdentifier("export.watermark.undo")
                Button(action: redo) { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!enabled || !canRedo)
                    .accessibilityLabel(L("Redo Watermark Adjustment"))
                    .accessibilityIdentifier("export.watermark.redo")
            }
            if hasCurrent {
                SegmentedSwitch(options: ExportWatermarkEditTarget.allCases, selection: $target,
                                title: \.title, height: 30, track: Theme.card)
                    .accessibilityIdentifier("export.watermark.target")
            } else {
                Text(L("Batch default")).font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
            }
            if let currentState, hasCurrent {
                Label(currentState.title, systemImage: currentState.symbol)
                    .font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("export.watermark.current.state")
                HStack(spacing: 10) {
                    Button(L("Restore Following Recipe"), action: restoreFollow)
                        .disabled(!enabled || currentState == .followRecipe)
                        .accessibilityIdentifier("export.watermark.follow")
                    Button(L("Skip Export Watermark"), action: disable)
                        .disabled(!enabled || currentState == .disabled)
                        .accessibilityIdentifier("export.watermark.skip")
                }
                .buttonStyle(.plain).font(Theme.Font.ui(11.5, .semibold)).foregroundStyle(Theme.accent)
            }
            if let originalNote, hasCurrent {
                Text(originalNote).font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.watermark.original.note")
            }
            HStack(spacing: 10) {
                Button(L("Sync This Adjustment to All"), action: sync)
                    .disabled(!enabled || !canSync)
                    .accessibilityIdentifier("export.watermark.sync")
                Button(L("Overwrite All Single-Picture Adjustments…")) { confirmsOverwrite = true }
                    .disabled(!enabled || !hasOverrides)
                    .accessibilityIdentifier("export.watermark.overwrite")
            }
            .buttonStyle(.plain).font(Theme.Font.ui(11.5, .semibold)).foregroundStyle(Theme.accent)
            Text(L("Canvas gestures adjust only the current picture. Pictures following the recipe use the batch default."))
                .font(Theme.Font.ui(11, .regular)).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alert(L("Overwrite all single-picture adjustments?"), isPresented: $confirmsOverwrite) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Overwrite All"), role: .destructive, action: overwrite)
        } message: {
            Text(L("This clears every current custom and skipped state, then uses the batch default on those pictures. Original pictures are not changed."))
        }
    }
}

struct ExportWatermarkPreflightView: View {
    let affectedCount: Int
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("Watermark preflight: \(affectedCount) affected frames"))
                .font(Theme.Font.ui(11.5, .semibold)).foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("export.watermark.preflight.count")
            ForEach(Array(lines.prefix(6).enumerated()), id: \.offset) { _, line in
                Text(line).font(Theme.Font.ui(11, .regular)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.watermark.preflight.frame")
            }
            if lines.count > 6 {
                Text(L("\(lines.count - 6) more affected frames"))
                    .font(Theme.Font.ui(11, .regular)).foregroundStyle(Theme.danger)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ExportWatermarkFrameBadge: View {
    let state: ExportWatermarkFrameState

    var body: some View {
        Label(state.title, systemImage: state.symbol)
            .font(Theme.Font.ui(10.5, .semibold))
            .foregroundStyle(state == .disabled ? Theme.secondaryText : Theme.text)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Capsule().fill(Theme.card.opacity(0.94)))
            .accessibilityHidden(true)
    }
}
