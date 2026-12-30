//  WatermarkSelectionState.swift — shared selection semantics for every watermark canvas.
//
//  A selected placement and visible editor chrome are deliberately separate. A blank tap hides only
//  the chrome; it never clears data or forgets which placement the next tap may restore.

import Foundation

struct WatermarkSelectionState: Equatable, Sendable {
    var placementID: UUID?
    var controlsVisible = false

    mutating func select(_ id: UUID) {
        placementID = id
        controlsVisible = true
    }

    mutating func hideControls() {
        if placementID != nil { controlsVisible = false }
    }

    mutating func remove(_ id: UUID) {
        if placementID == id {
            placementID = nil
            controlsVisible = false
        }
    }

    mutating func clear() {
        placementID = nil
        controlsVisible = false
    }
}
