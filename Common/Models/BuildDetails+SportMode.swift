//
//  BuildDetails+SportMode.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//
//  Sport Mode's build identity, shown on both devices and sent with a loan request.
//

import Foundation

extension BuildDetails {
    /// The workspace commit plus build date and time: the same on phone and watch when built
    /// together. CFBundleVersion is pinned, so it cannot tell builds apart.
    var codeIdentity: String {
        let sha = (dict["com-loopkit-Loop-commit-sha"] as? String)
            ?? (dict["com-loopkit-LoopWorkspace-git-revision"] as? String)
            ?? gitRevision
        guard let sha else { return "sha?" }
        // "Aug19 15:59Z": in UTC, so both devices write it the same wherever they are.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "MMMd HH:mm'Z'"
        let stamp = buildDate.map { " " + formatter.string(from: $0) } ?? ""
        return sha + stamp
    }
}
