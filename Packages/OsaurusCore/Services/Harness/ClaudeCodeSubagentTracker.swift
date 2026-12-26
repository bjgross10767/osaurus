//
//  ClaudeCodeSubagentTracker.swift
//  osaurus
//
//  How many subagents a Claude Code process is running, from its
//  stream-json frames. A background agent is in the
//  `background_tasks_changed` set; a foreground one is an `Agent` (older:
//  `Task`) tool call with no result yet. A background agent is briefly
//  both, and `task_started` names the call that launched it. Shell
//  commands and other background jobs are not agents.
//

import Foundation

struct ClaudeCodeSubagentTracker: Equatable, Sendable {
    static let toolNames: Set<String> = ["Agent", "Task"]
    static let taskTypes: Set<String> = ["local_agent", "remote_agent"]

    /// Agent tasks in the last `background_tasks_changed` set.
    private var backgroundTasks: Set<String> = []
    /// The reply's own Agent calls that have no result yet.
    private var openCalls: Set<String> = []
    /// Task id to the tool call that launched it.
    private var callIds: [String: String] = [:]

    var runningCount: Int {
        let launched = Set(backgroundTasks.compactMap { callIds[$0] })
        let known = backgroundTasks.filter { callIds[$0] != nil }.count
        // A task whose call isn't known yet is taken to be one of the open
        // calls, so it never counts twice.
        return known + max(backgroundTasks.count - known, openCalls.subtracting(launched).count)
    }

    mutating func note(type: String, frame: [String: Any]) {
        switch type {
        case "stream_event":
            // A subagent's own calls carry its parent's id.
            guard (frame["parent_tool_use_id"] as? String ?? "").isEmpty,
                let event = frame["event"] as? [String: Any],
                event["type"] as? String == "content_block_start",
                let block = event["content_block"] as? [String: Any],
                block["type"] as? String == "tool_use",
                let name = block["name"] as? String, Self.toolNames.contains(name),
                let id = block["id"] as? String
            else { return }
            openCalls.insert(id)
        case "user":
            guard let message = frame["message"] as? [String: Any],
                let blocks = message["content"] as? [[String: Any]]
            else { return }
            for block in blocks where block["type"] as? String == "tool_result" {
                if let id = block["tool_use_id"] as? String { openCalls.remove(id) }
            }
        case "result":
            endForegroundCalls()
        case "system":
            noteSystem(frame)
        default:
            break
        }
    }

    /// A reply ended or was stopped: its foreground agents are gone.
    mutating func endForegroundCalls() {
        openCalls = []
    }

    private mutating func noteSystem(_ frame: [String: Any]) {
        switch frame["subtype"] as? String {
        case "background_tasks_changed":
            guard let tasks = frame["tasks"] as? [[String: Any]] else { return }
            backgroundTasks = Set(
                tasks.compactMap { task -> String? in
                    guard (task["ambient"] as? Bool) != true,
                        let type = task["task_type"] as? String, Self.taskTypes.contains(type)
                    else { return nil }
                    return task["task_id"] as? String
                }
            )
        case "task_started":
            guard let taskId = frame["task_id"] as? String, let callId = frame["tool_use_id"] as? String
            else { return }
            callIds[taskId] = callId
        default:
            break
        }
    }
}
