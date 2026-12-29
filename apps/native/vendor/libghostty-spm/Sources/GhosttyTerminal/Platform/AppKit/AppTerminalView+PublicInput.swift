//
//  AppTerminalView+PublicInput.swift
//  libghostty-spm
//
//  Public wrappers around `TerminalSurface` write paths so hosts can
//  inject bytes into the pty without reaching for internal API.
//

#if canImport(AppKit) && !canImport(UIKit)
    import AppKit

    extension AppTerminalView {
        /// Send raw UTF-8 text directly to the underlying pty (bypassing
        /// key translation). Use this for synthetic input like `\x1b[Z`
        /// (Shift+Tab / CSI Z) or multi-line paste-style injections.
        /// No-op when the surface has not been created yet.
        public func sendText(_ text: String) {
            surface?.sendText(text)
        }

        /// juancode patch (oracle-cpg): the word under a window-space point, as
        /// Ghostty's own word selection bounds it, so the host can resolve a
        /// ⌘-clicked id. Nil when the surface has not been created yet.
        public func word(atWindowPoint windowPoint: NSPoint) -> String? {
            let point = convert(windowPoint, from: nil)
            surface?.sendMousePos(x: point.x, y: bounds.height - point.y,
                                  mods: TerminalInputModifiers(from: []).ghosttyMods)
            guard let word = surface?.quicklookWord()?.word, !word.isEmpty else { return nil }
            return word
        }

        /// juancode patch (juancode-givn.7): the viewport row holding the word under a
        /// window-space point, and that word's first cell, so the host can read the
        /// `path:line` around it (word selection stops at the colon).
        public func wordRow(atWindowPoint windowPoint: NSPoint) -> (text: String, column: Int)? {
            guard word(atWindowPoint: windowPoint) != nil, let hit = surface?.quicklookWord(),
                  let columns = surface?.size()?.columns, columns > 0 else { return nil }
            let offset = Int(hit.offsetStart)
            guard let text = surface?.viewportRow(offset / Int(columns), columns: Int(columns))
            else { return nil }
            return (text, offset % Int(columns))
        }

        /// Invoke a named Ghostty binding action (e.g. "copy_to_clipboard",
        /// "clear_screen"). Returns true when the action dispatched.
        @discardableResult
        public func performBindingAction(_ action: String) -> Bool {
            surface?.performBindingAction(action) ?? false
        }

        /// Jump the viewport by a number of shell prompts.
        ///
        /// Negative offsets move toward older prompts and positive offsets move
        /// toward newer prompts. Prompt navigation requires shell integration.
        @discardableResult
        public func jumpToPrompt(by offset: Int16) -> Bool {
            surface?.jumpToPrompt(by: offset) ?? false
        }

        /// Reveal an absolute scrollback row, where zero is the first row.
        @discardableResult
        public func scrollToRow(_ row: UInt) -> Bool {
            surface?.scrollToRow(row) ?? false
        }
    }
#endif
