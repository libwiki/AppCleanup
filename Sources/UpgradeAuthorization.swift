import Foundation
import Security

enum UpgradeAuthorization {
    static func shouldShow(version: String, hasExistingState: Bool, defaults: UserDefaults = .standard) -> Bool {
        let versionKey = "authorization.lastBuild"
        let requirementKey = "authorization.lastSigningRequirement"
        let previousVersion = defaults.string(forKey: versionKey)
        let previousRequirement = defaults.string(forKey: requirementKey)
        var code: SecCode?
        var staticCode: SecStaticCode?
        var currentRequirement: SecRequirement?
        var currentText: CFString?

        var show = previousVersion.map { $0 != version } ?? hasExistingState
        if SecCodeCopySelf([], &code) == errSecSuccess, let code,
           SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
           SecCodeCopyDesignatedRequirement(staticCode, [], &currentRequirement) == errSecSuccess,
           let currentRequirement,
           SecRequirementCopyString(currentRequirement, [], &currentText) == errSecSuccess {
            if let previousRequirement {
                var requirement: SecRequirement?
                if SecRequirementCreateWithString(previousRequirement as CFString, [], &requirement) == errSecSuccess,
                   let requirement {
                    show = SecCodeCheckValidity(code, [], requirement) != errSecSuccess
                }
            }
            defaults.set(currentText as String?, forKey: requirementKey)
        }
        defaults.set(version, forKey: versionKey)
        return show
    }
}
