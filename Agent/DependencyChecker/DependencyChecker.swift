import Foundation
import FoundationModels

struct DependencyStatus {
    let xcodeTools: Bool
    let clang: Bool
    let appleIntelligence: Bool
    let appleIntelligenceStatus: String

    var allGood: Bool { xcodeTools && clang }
}

struct DependencyChecker {
    static func check() -> DependencyStatus {
        let fm = FileManager.default
        let xcodeTools = fm.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/clang")
        let clang = fm.fileExists(atPath: "/usr/bin/clang")
        let (aiAvailable, aiStatus) = checkAppleIntelligence()
        return DependencyStatus(xcodeTools: xcodeTools, clang: clang, appleIntelligence: aiAvailable, appleIntelligenceStatus: aiStatus)
    }

    /// Check if Apple Intelligence is installed and ready via the Foundation Models framework
    static func checkAppleIntelligence() -> (Bool, String) {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        guard #available(macOS 26.0, *) else {
            return (false, "Requires macOS 26.0+ (currently \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion))")
        }
        switch SystemLanguageModel.default.availability {
        case .available:
            return (true, "Installed")
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled:
                return (false, "Not enabled — turn on in System Settings")
            case .deviceNotEligible:
                return (false, "Device not eligible (requires Apple Silicon)")
            case .modelNotReady:
                return (false, "Model downloading or not ready")
            @unknown default:
                return (false, "Not installed")
            }
        }
    }

    /// Launch the Xcode Command Line Tools installer via xcode-select --install
    static func installCommandLineTools() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["--install"]
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        try? process.run()
    }
}
