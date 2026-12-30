import AppKit

/// 不触碰系统剪贴板（NSPasteboard.general）的记录型 NSTextView，验证快捷键转发行为。
final class RecordingTextView: NSTextView {
    var calls: [String] = []

    override func paste(_ sender: Any?) { calls.append("paste") }
    override func copy(_ sender: Any?) { calls.append("copy") }
    override func cut(_ sender: Any?) { calls.append("cut") }
    override func selectAll(_ sender: Any?) { calls.append("selectAll") }
}

final class FakeUndoManager: UndoManager {
    var recordedUndoCalls = 0
    var recordedRedoCalls = 0
    var fakeCanUndo = true
    var fakeCanRedo = true

    override var canUndo: Bool { fakeCanUndo }
    override var canRedo: Bool { fakeCanRedo }
    override func undo() { recordedUndoCalls += 1 }
    override func redo() { recordedRedoCalls += 1 }
}

@main
struct PanelEditShortcutsCheck {
    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fail(message)
        }
    }

    static func makeKeyEvent(key: String, flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0) -> NSEvent {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: key,
            charactersIgnoringModifiers: key,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            fail("cannot build NSEvent for key \(key)")
        }
        return event
    }

    static func main() {
        // 1. Standard main menu contains Edit actions
        let menu = PanelEditShortcuts.buildStandardMainMenu()
        expect(menu.items.count >= 2, "main menu should contain app + edit items")
        guard let editMenu = menu.items.first(where: { $0.submenu?.title == "编辑" })?.submenu else {
            fail("missing Edit submenu")
        }
        let actions = Set(editMenu.items.compactMap { $0.action.map(NSStringFromSelector) })
        for required in ["paste:", "copy:", "cut:", "selectAll:", "undo:", "redo:"] {
            expect(actions.contains(required), "Edit menu missing action \(required)")
        }

        // 2. Editable NSTextView receives Cmd+V/C/X/A/Z and Shift+Cmd+Z
        let editor = RecordingTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        editor.isEditable = true
        editor.allowsUndo = true
        let fakeUndo = FakeUndoManager()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let customDelegate = UndoProvider(manager: fakeUndo)
        window.delegate = customDelegate
        editor.delegate = customDelegate
        window.contentView = editor
        expect(editor.undoManager === fakeUndo, "editor.undoManager should resolve to fakeUndo")

        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "v", flags: .command), responder: editor), "Cmd+V should be handled")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "c", flags: .command), responder: editor), "Cmd+C should be handled")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "x", flags: .command), responder: editor), "Cmd+X should be handled")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "a", flags: .command), responder: editor), "Cmd+A should be handled")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "z", flags: .command), responder: editor), "Cmd+Z should be handled")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "z", flags: [.command, .shift]), responder: editor), "Shift+Cmd+Z should be handled")
        expect(editor.calls == ["paste", "copy", "cut", "selectAll"], "unexpected calls: \(editor.calls)")
        expect(fakeUndo.recordedUndoCalls == 1 && fakeUndo.recordedRedoCalls == 1, "undo/redo counts mismatch: \(fakeUndo.recordedUndoCalls)/\(fakeUndo.recordedRedoCalls)")

        // 3. Cmd+Return is NOT hijacked by edit shortcuts
        expect(!PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "\r", flags: .command, keyCode: 36), responder: editor), "Cmd+Return must pass through")

        // 4. Read-only NSTextView rejects mutating shortcuts but still allows copy/selectAll
        editor.calls.removeAll()
        editor.isEditable = false
        expect(!PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "v", flags: .command), responder: editor), "readonly should reject Cmd+V")
        expect(!PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "x", flags: .command), responder: editor), "readonly should reject Cmd+X")
        expect(!PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "z", flags: .command), responder: editor), "readonly should reject Cmd+Z")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "c", flags: .command), responder: editor), "readonly should allow Cmd+C")
        expect(PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "a", flags: .command), responder: editor), "readonly should allow Cmd+A")
        expect(editor.calls == ["copy", "selectAll"], "unexpected readonly calls: \(editor.calls)")

        // 5. Non-NSTextView responder ignored
        let view = NSView()
        expect(!PanelEditShortcuts.handleEditKeyEquivalent(makeKeyEvent(key: "v", flags: .command), responder: view), "plain NSView must be ignored")

        // 6. Plain NSTextView inserts literal newline on insertNewline(nil)
        let multiline = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        multiline.isRichText = false
        multiline.isEditable = true
        multiline.isFieldEditor = false
        multiline.string = "第一行"
        multiline.setSelectedRange(NSRange(location: multiline.string.utf16.count, length: 0))
        multiline.insertNewline(nil)
        multiline.insertText("第二行", replacementRange: multiline.selectedRange())
        expect(multiline.string == "第一行\n第二行", "expected literal newline, got: \(multiline.string.debugDescription)")

        print("panel edit shortcuts checks passed")
    }
}

final class UndoProvider: NSObject, NSTextViewDelegate, NSWindowDelegate {
    let manager: UndoManager
    init(manager: UndoManager) { self.manager = manager }
    func undoManager(for view: NSTextView) -> UndoManager? { manager }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { manager }
}
