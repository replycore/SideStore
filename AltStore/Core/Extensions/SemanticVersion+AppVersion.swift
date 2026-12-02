//
//  SemanticVersion+AppVersion.swift
//  AltStore
//

import Foundation

import SemanticVersion

public extension SemanticVersion
{
    /// Parses a version string the way this app's own release builds are numbered.
    ///
    /// Release builds use four numeric components (e.g. "0.7.0.17",
    /// "3.8.14.321"), which strict SemVer cannot parse — it allows exactly
    /// three. For those, the fourth component is treated as the build
    /// number, so "0.7.0.17" parses as 0.7.0 with build "17": build
    /// metadata does not affect precedence, but callers that compare
    /// build numbers directly can still tell two such builds apart.
    /// Anything else defers to the strict SemVer parser unchanged.
    init?(appVersion string: String)
    {
        if let version = SemanticVersion(string)
        {
            self = version
            return
        }
        
        let components = string.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4,
              let major = Int(components[0]),
              let minor = Int(components[1]),
              let patch = Int(components[2]),
              Int(components[3]) != nil
        else { return nil }
        
        self = SemanticVersion(major, minor, patch, "", String(components[3]))
    }
}
