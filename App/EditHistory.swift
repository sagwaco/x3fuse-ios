struct EditHistory {
    private var past: [EditSettings] = []
    private var future: [EditSettings] = []
    private var dragging = false
    private var recordedDrag = false

    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    mutating func groupSliderEdits(_ editing: Bool) {
        dragging = editing
        recordedDrag = false
    }

    mutating func record(_ previous: EditSettings) {
        future.removeAll()
        guard !dragging || !recordedDrag else { return }
        past.append(previous)
        if past.count > 32 { past.removeFirst() }
        recordedDrag = dragging
    }

    mutating func undo(current: EditSettings) -> EditSettings? {
        guard let value = past.popLast() else { return nil }
        groupSliderEdits(false)
        future.append(current)
        return value
    }

    mutating func redo(current: EditSettings) -> EditSettings? {
        guard let value = future.popLast() else { return nil }
        groupSliderEdits(false)
        past.append(current)
        return value
    }
}
