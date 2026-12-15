// CodeIdentity — who signed a running program, as a `Signer` for the gate.
//
// Code signing is how macOS knows who made a program: Apple's own, a
// developer Apple has registered (Developer ID or App Store), or nobody.
// The kernel checks signatures as pages load, so a valid answer here cannot
// be faked by an ordinary process.
//
// GOTCHA: looking a process up by pid can race with the pid being reused.
// Only Network Extension (not used, docs/08 §6) would give the flow's audit
// token, which names one exact process (docs/09, G15).

import Foundation
import Security

public enum CodeIdentity {
    /// nil if the process is gone or cannot be inspected.
    public static func signer(pid: pid_t) -> Signer? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return nil }
        return signer(of: code)
    }

    /// A bundle's designated requirement, after a strict check that nothing
    /// in it changed since it was signed. For an ad-hoc app this is its exact
    /// code hash; for a Developer ID app, its identifier and team.
    public static func designatedRequirement(ofBundle path: String) throws -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { throw PfctlError("\(path) is not a signed bundle") }
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let validity = SecStaticCodeCheckValidity(code, strict, nil)
        guard validity == errSecSuccess else {
            throw PfctlError("\(path) fails its signature check (\(validity)): modified since it was signed?")
        }
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else {
            throw PfctlError("\(path) has no designated requirement")
        }
        return text as String
    }

    /// This process's own designated requirement: for an ad-hoc app, the
    /// code hash of what the kernel is running right now. The menu app hands
    /// it to root to pin, so what gets pinned is the app the user clicked,
    /// not whatever sits at a path by the time root looks (docs/09, M2).
    public static func ownRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { return nil }
        return text as String
    }

    /// A bundle that passes the strict check AND meets `requirement`.
    public static func bundle(_ path: String, meets requirementText: String) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess
        else { throw PfctlError("not a code-signing requirement: \(requirementText)") }
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { throw PfctlError("\(path) is not a signed bundle") }
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let validity = SecStaticCodeCheckValidity(code, strict, requirement)
        guard validity == errSecSuccess else {
            throw PfctlError("\(path) is not the app that asked (\(validity)): changed since it was opened?")
        }
    }

    static func signer(of code: SecCode) -> Signer {
        let information = signingInformation(code)
        let identifier = information[kSecCodeInfoIdentifier as String] as? String
            ?? (information[kSecCodeInfoMainExecutable as String] as? URL)?.path
            ?? "unknown"

        guard satisfies(code, nil) else { return .unvouched(identifier: identifier) }
        // "anchor apple": signed by Apple itself.
        if satisfies(code, "anchor apple") { return .apple(identifier: identifier) }
        // "anchor apple generic" plus a team: a Developer ID or App Store
        // signature, issued by Apple to an identified developer. Ad-hoc
        // signatures have no team and fail the anchor.
        if let team = information[kSecCodeInfoTeamIdentifier as String] as? String,
           satisfies(code, "anchor apple generic") {
            return .developer(team: team, identifier: identifier)
        }
        return .unvouched(identifier: identifier)
    }

    /// Valid signature, and (if given) meets a code-signing requirement.
    private static func satisfies(_ code: SecCode, _ requirementText: String?) -> Bool {
        var requirement: SecRequirement?
        if let requirementText {
            guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
                    == errSecSuccess else { return false }
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func signingInformation(_ code: SecCode) -> [String: Any] {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return [:] }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess
        else { return [:] }
        return (information as? [String: Any]) ?? [:]
    }
}
