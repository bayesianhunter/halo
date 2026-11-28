// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// When the clip queue's shelf shows. The tag stands for a run from its second copy until the run is used up, so a
/// single copy and ⌘V never bring it up; a shelf pinned open closes once the run it was opened for is pasted out.
public struct ShelfState {
    public enum Presentation { case collapsed, preview, pinned }

    /// The batch the tag stands for.
    private var activeBatch: Int?
    /// How many were left to paste at the last update.
    private var lastPending = 0

    public init() {}

    /// Called whenever the queue or the presentation changes, with the batch of the next copy to paste. Returns whether
    /// the shelf shows; a pinned shelf whose run is pasted out goes back to collapsed.
    public mutating func update(nextBatch: Int?, pending: Int, entries: Int, presentation: inout Presentation) -> Bool {
        if pending >= 2 { activeBatch = nextBatch }
        let active = activeBatch != nil && nextBatch == activeBatch
        if !active { activeBatch = nil }
        if presentation == .pinned, lastPending > 0, pending == 0 { presentation = .collapsed }
        lastPending = pending
        // Opened from the menu it shows whatever is there; otherwise only a run, or the shelf under the pointer.
        return active || presentation == .pinned || (presentation == .preview && entries > 0)
    }
}
