import Foundation
import InodePortalCore

/// Read-only importer for the profile stored by the official iNodeClient.
enum LegacyConfig {
    private static let profileDirectory = "/Applications/iNodeClient/clientfiles/5020"

    static func readDefaultPortalProfile() -> LegacyPortalProfile? {
        let directory = URL(fileURLWithPath: profileDirectory, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        let profiles = files
            .filter { $0.pathExtension.lowercased() == "icnf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in profiles {
            guard let data = try? Data(contentsOf: file) else { continue }
            if let parsed = LegacyProfileParser.parse(data: data) {
                return parsed
            }
        }
        return nil
    }
}
