//
//  ClaudeCodeToolResults.swift
//  osaurus
//
//  Reads what a Claude Code tool call gave back: the text Claude got, and for
//  edits the diff in the tool's structured output (`tool_use_result`; its
//  shapes are in the Agent SDK reference, Tool Output Types).
//

import Foundation

enum ClaudeCodeToolResults {
    static let editTools: Set<String> = ["Edit", "Write", "NotebookEdit"]
    /// The most bytes of one text handed on, far above what is kept.
    static let maxTextBytes = 1024 * 1024

    static func editedPath(name: String, input: [String: Any]) -> String? {
        guard editTools.contains(name) else { return nil }
        return input["file_path"] as? String ?? input["notebook_path"] as? String
    }

    /// `structured` is the message's `tool_use_result`, `path` the file an
    /// edit was asked to change.
    static func result(
        callId: String,
        name: String,
        isError: Bool,
        content: Any?,
        structured: Any?,
        path: String?
    ) -> HarnessToolResult {
        var result = HarnessToolResult(callId: callId, isError: isError, output: text(of: content))
        let fields = structured as? [String: Any]
        // The content stays in the file.
        if name == "Read", !isError { result.output = readSummary(fields, text: result.output) }
        if !isError, editTools.contains(name), let change = change(fields, path: path) { result.changes = [change] }
        result.output = result.output.map(capped)
        return result
    }

    private static func capped(_ text: String) -> String { ChatsAPI.cappedText(text, to: maxTextBytes).text }

    private static func text(of content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else { return nil }
        return blocks.compactMap { block -> String? in
            switch block["type"] as? String {
            case "text": return block["text"] as? String
            // What ToolSearch found.
            case "tool_reference": return block["tool_name"] as? String
            case let type?: return "[\(type)]"
            case nil: return nil
            }
        }.joined(separator: "\n")
    }

    private static func readSummary(_ fields: [String: Any]?, text: String?) -> String {
        switch fields?["type"] as? String {
        case "image": return "[image]"
        case "pdf", "parts": return "Read a PDF"
        case "notebook": return "Read a notebook"
        default: break
        }
        guard let lines = (fields?["file"] as? [String: Any])?["numLines"] as? Int else {
            return text == "[image]" ? "[image]" : "Read the file"
        }
        return lines == 1 ? "Read 1 line" : "Read \(lines) lines"
    }

    private static func change(_ fields: [String: Any]?, path: String?) -> HarnessToolResult.FileChange? {
        guard let path = fields?["filePath"] as? String ?? fields?["notebook_path"] as? String ?? path else {
            return nil
        }
        var change = HarnessToolResult.FileChange(path: path, isNew: false)
        guard let fields else { return change }
        // `Write` names the kind; `Edit` creates a file by replacing nothing.
        let hadContent = fields["originalFile"] as? String ?? ""
        change.isNew =
            fields["type"] as? String == "create"
            || (hadContent.isEmpty && fields["oldString"] as? String == "")
        let hunks = fields["structuredPatch"] as? [[String: Any]] ?? []
        if hunks.isEmpty {
            // A new file has no patch: every line is new.
            guard change.isNew, let content = fields["content"] as? String ?? fields["newString"] as? String else {
                return change
            }
            var lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.last?.isEmpty == true { lines.removeLast() }
            (change.added, change.removed) = (lines.count, 0)
            let header = "@@ -0,0 +\(lines.isEmpty ? 0 : 1),\(lines.count) @@"
            change.diff = capped(([header] + lines.map { "+\($0)" }).joined(separator: "\n"))
            return change
        }
        var (added, removed, diff) = (0, 0, [String]())
        for hunk in hunks {
            func number(_ key: String) -> Int { hunk[key] as? Int ?? 0 }
            let lines = hunk["lines"] as? [String] ?? []
            added += lines.count { $0.hasPrefix("+") }
            removed += lines.count { $0.hasPrefix("-") }
            diff.append(
                "@@ -\(number("oldStart")),\(number("oldLines")) +\(number("newStart")),\(number("newLines")) @@"
            )
            diff += lines
        }
        (change.added, change.removed, change.diff) = (added, removed, capped(diff.joined(separator: "\n")))
        return change
    }
}
