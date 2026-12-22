//
//  HookFileGuard.swift
//  osaurus
//
//  hooks.json names commands Osaurus runs as the user, outside any sandbox.
//  An agent that can write files but has no shell must never gain command
//  execution by writing it, so every agent write path refuses the hooks
//  file and any folder above it (replacing the config folder would replace
//  the file). Only the person edits hooks.json, outside Osaurus.
//

import Foundation

struct HookFileProtectedError: LocalizedError, Equatable {
    static let message = "hooks.json can only be edited by you, outside Osaurus."
    var errorDescription: String? { Self.message }
}

enum HookFileGuard {
    /// Every hooks file this process could read: the active one (a test's
    /// override included) and the Default Instance's.
    static func protectedFiles() -> [URL] {
        var files = [HookService.runtime.configURL, HookService.defaultConfigURL()]
        files.append(
            OsaurusPaths.defaultInstanceRoot()
                .appendingPathComponent("config", isDirectory: true)
                .appendingPathComponent("hooks.json")
        )
        return files
    }

    /// Absolute, `..`-free, symlink-resolved, lower-cased path. The deepest
    /// existing ancestor is resolved and the rest appended, so a path that
    /// does not exist yet (or a symlink pointing at one) still compares
    /// correctly. APFS is case-insensitive by default, so case is ignored.
    static func canonicalPath(_ url: URL) -> String {
        realPath(url).lowercased()
    }

    /// Absolute, `..`-free path with symlinks resolved by POSIX `realpath`
    /// in its deepest existing ancestor and the missing tail appended as
    /// written. Kept as a plain string: Foundation's URL standardizing would
    /// turn `/private/var` back into `/var`, which Seatbelt never matches.
    static func realPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL.path
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing) {
            let parent = (existing as NSString).deletingLastPathComponent
            if parent == existing || parent.isEmpty { break }
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = parent
        }
        var resolved = ShellSandboxProfile.realPath(of: existing)
        for component in missing { resolved = (resolved as NSString).appendingPathComponent(component) }
        return resolved
    }

    /// True when writing, moving onto, copying onto or deleting `url` would
    /// change a hooks file: `url` is the file, or a folder that holds it.
    static func isProtected(_ url: URL) -> Bool {
        let target = canonicalPath(url)
        return protectedFiles().contains { file in
            let protected = canonicalPath(file)
            return target == protected || protected.hasPrefix(target.hasSuffix("/") ? target : target + "/")
        }
    }

    /// Throws for an agent write that would change a hooks file.
    static func checkWrite(_ url: URL) throws {
        if isProtected(url) { throw HookFileProtectedError() }
    }

    /// Real (symlink-resolved, case kept) paths Seatbelt must refuse to
    /// write: each hooks file and every folder above it. A `literal` deny on
    /// a folder blocks renaming or deleting that folder but still lets the
    /// shell create and change other files inside it.
    static func kernelProtectedPaths() -> [String] {
        var paths: [String] = []
        for file in protectedFiles() {
            var current = realPath(file)
            while true {
                if !paths.contains(current) { paths.append(current) }
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current || parent.isEmpty { break }
                current = parent
            }
        }
        return paths
    }

    /// Early, readable refusal for a shell command an agent asks to run (the
    /// Seatbelt rules from `kernelProtectedPaths` are the real enforcement).
    /// Refuses any word that resolves (from `workingDirectory`, with `~` and
    /// `$HOME` expanded and redirections split off) to the hooks file or to
    /// the folders right above it (the config folder and the data root).
    /// Folders higher up, such as the home folder, are left to the kernel
    /// rules so ordinary commands keep working.
    static func shellRefusal(command: String, workingDirectory: URL) -> String? {
        let files = protectedFiles().map(canonicalPath)
        let folders = protectedFiles().flatMap { file -> [String] in
            let config = file.deletingLastPathComponent()
            return [canonicalPath(config), canonicalPath(config.deletingLastPathComponent())]
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for word in shellWords(command) {
            var path = word
            if path == "~" || path.hasPrefix("~/") { path = home + path.dropFirst() }
            for variable in ["${HOME}", "$HOME"] where path.hasPrefix(variable) {
                path = home + path.dropFirst(variable.count)
            }
            guard !path.isEmpty, !path.hasPrefix("-") else { continue }
            let url =
                path.hasPrefix("/")
                ? URL(fileURLWithPath: path) : workingDirectory.appendingPathComponent(path)
            var canonical = canonicalPath(url)
            while canonical.count > 1, canonical.hasSuffix("/") { canonical.removeLast() }
            if files.contains(canonical) || folders.contains(canonical) { return HookFileProtectedError.message }
        }
        return nil
    }

    /// Splits on whitespace, quotes and shell operators so `>hooks`, `a;b`
    /// and `"x y"` each yield their path words.
    static func shellWords(_ command: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        for character in command {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
            case " ", "\t", "\n", ";", "|", "&", ">", "<", "(", ")", "`":
                if !current.isEmpty { words.append(current) }
                current = ""
            default:
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        // `2>file` leaves a bare descriptor number; `name=value` may carry a path.
        return words.flatMap { word -> [String] in
            if let equals = word.firstIndex(of: "="), !word.hasPrefix("-") {
                return [word, String(word[word.index(after: equals)...])]
            }
            return [word]
        }
    }
}
