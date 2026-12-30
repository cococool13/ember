import AppKit
import Foundation

enum ColorApps {
    static let bundleIDs: Set<String> = [
        "com.apple.Photos",
        "com.apple.Preview",
        "com.apple.ColorSyncUtility",
        "com.apple.DigitalColorMeter",
        "com.apple.FinalCut",
        "com.apple.motionapp",
        "com.bohemiancoding.sketch3",
        "com.figma.Desktop",
        "com.adobe.Photoshop",
        "com.adobe.LightroomClassicCC7",
        "com.adobe.Lightroom",
        "com.adobe.illustrator",
        "com.adobe.PremierePro",
        "com.adobe.AfterEffects",
        "com.blackmagic-design.DaVinciResolve",
        "com.pixelmatorteam.pixelmator.x",
        "com.pixelmatorteam.pixelmator",
        "com.seriflabs.affinityphoto2",
        "com.seriflabs.affinitydesigner2",
        "com.seriflabs.affinitypublisher2",
        "com.captureone.captureone",
        "com.cohen.lumen",
    ]

    /// Capture One keeps a new bundle id each year (`captureone16`, `captureone23`, …).
    static let bundlePrefixes = ["com.captureone.captureone"]

    static func isBuiltIn(_ bundleID: String) -> Bool {
        bundleIDs.contains(bundleID) || bundlePrefixes.contains { bundleID.hasPrefix($0) }
    }
}

/// The light an app gets while it is in front.
enum AppLight: Codable, Equatable, Sendable {
    case trueColor
    /// The same as everything else. Takes a photo or design app off the built-in list.
    case schedule
    case warmth(Double)
}

/// An app somebody gave its own light.
struct AppException: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var light: AppLight
}
