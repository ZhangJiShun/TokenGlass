import AppKit

/// 菜单栏面板（无标题栏、`nonactivatingPanel`）与模态弹窗共用的文本编辑快捷键工具。
/// 独立成文件只依赖 AppKit，方便 Swift 回归检查直接编译验证。
enum PanelEditShortcuts {
    /// 给 `.accessory` 菜单栏应用挂一份最小主菜单（含「编辑」子菜单），
    /// 让 `NSAlert` 弹窗与普通窗口内的 `⌘V / ⌘C / ⌘X / ⌘A / ⌘Z / ⇧⌘Z` 走标准响应链。
    static func buildStandardMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appSubmenu = NSMenu()
        appSubmenu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appSubmenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")

        let undoItem = NSMenuItem(title: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(undoItem)

        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)

        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        return mainMenu
    }

    /// 在不抢焦点的 `NSPanel` 里直接把 `⌘V / ⌘C / ⌘X / ⌘A / ⌘Z / ⇧⌘Z` 转发给当前 `NSTextView`。
    @discardableResult
    static func handleEditKeyEquivalent(_ event: NSEvent, responder: NSResponder?) -> Bool {
        guard event.type == .keyDown,
              let editor = responder as? NSTextView,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags == .command {
            switch key {
            case "v":
                guard editor.isEditable else { return false }
                editor.paste(nil)
                return true
            case "c":
                editor.copy(nil)
                return true
            case "x":
                guard editor.isEditable else { return false }
                editor.cut(nil)
                return true
            case "a":
                editor.selectAll(nil)
                return true
            case "z":
                guard editor.isEditable else { return false }
                if let um = editor.undoManager, um.canUndo {
                    um.undo()
                }
                return true
            default:
                return false
            }
        }

        if flags == [.command, .shift], key == "z" {
            guard editor.isEditable else { return false }
            if let um = editor.undoManager, um.canRedo {
                um.redo()
            }
            return true
        }

        return false
    }
}
