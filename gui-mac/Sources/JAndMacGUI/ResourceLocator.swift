import Foundation

/// Where the GUI finds the host helper, the Android APK and adb.
/// Inside JAndMac.app everything is bundled under Contents/Resources. When running from source
/// (`swift run` or an Xcode build of the package) it falls back to the repository's build outputs
/// and the Android SDK.
struct AppResources {
    let hostBinary: URL?
    let apk: URL?
    let adb: URL?
    let root: URL?
    let bundled: Bool

    var isReady: Bool { hostBinary != nil && apk != nil && adb != nil }

    var problems: [String] {
        var list: [String] = []
        if hostBinary == nil { list.append("缺少 Host 可执行文件，请先运行 scripts/build-all.sh") }
        if apk == nil { list.append("缺少 JAndMac.apk，请先运行 scripts/build-all.sh") }
        if adb == nil { list.append("未找到 adb，请安装 Android SDK platform-tools") }
        return list
    }
}

enum ResourceLocator {
    static func locate() -> AppResources {
        let fm = FileManager.default
        let resources = Bundle.main.resourceURL
        var host: URL?
        var apk: URL?
        var adb: URL?
        var root: URL?

        // 1. Bundled layout: JAndMac.app/Contents/Resources/{host,adb,JAndMac.apk}
        if let resources {
            let hostURL = resources.appendingPathComponent("host/JAndMacHost.app/Contents/MacOS/jandmac")
            if fm.isExecutableFile(atPath: hostURL.path) { host = hostURL }
            let apkURL = resources.appendingPathComponent("JAndMac.apk")
            if fm.isReadableFile(atPath: apkURL.path) { apk = apkURL }
            let adbURL = resources.appendingPathComponent("adb/adb")
            if fm.isExecutableFile(atPath: adbURL.path) { adb = adbURL }
            if host != nil, apk != nil, adb != nil {
                return AppResources(hostBinary: host, apk: apk, adb: adb, root: nil, bundled: true)
            }
        }

        // 2. Development layout: walk up from cwd / executable / this source file to the repo root.
        root = findRepoRoot()
        if let root {
            if host == nil {
                let built = root.appendingPathComponent("host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac")
                let debug = root.appendingPathComponent("host-mac/.build/release/jandmac")
                if fm.isExecutableFile(atPath: built.path) { host = built }
                else if fm.isExecutableFile(atPath: debug.path) { host = debug }
            }
            if apk == nil {
                let candidates = [
                    root.appendingPathComponent("client-android/app/build/outputs/apk/release/app-release.apk"),
                    root.appendingPathComponent("build/JAndMac.apk"),
                    root.appendingPathComponent("assets/JAndMac.apk"),
                ]
                apk = candidates.first { fm.isReadableFile(atPath: $0.path) }
            }
        }
        if adb == nil { adb = findAdb() }
        return AppResources(hostBinary: host, apk: apk, adb: adb, root: root, bundled: false)
    }

    private static func findRepoRoot() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["JANDMAC_ROOT"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        candidates.append(Bundle.main.bundleURL)
        candidates.append(URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent())
        candidates.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())
        for start in candidates {
            var dir = start.standardizedFileURL
            for _ in 0..<8 {
                let marker = dir.appendingPathComponent("host-mac/Package.swift")
                if fm.fileExists(atPath: marker.path) { return dir }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }

    private static func findAdb() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let explicit = ProcessInfo.processInfo.environment["JANDMAC_ADB"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        let env = ProcessInfo.processInfo.environment
        if let sdk = env["ANDROID_HOME"] { candidates.append(sdk + "/platform-tools/adb") }
        if let sdk = env["ANDROID_SDK_ROOT"] { candidates.append(sdk + "/platform-tools/adb") }
        candidates.append(NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb")
        candidates.append("/opt/homebrew/bin/adb")
        candidates.append("/usr/local/bin/adb")
        if let path = env["PATH"] {
            for dir in path.split(separator: ":") {
                candidates.append(String(dir) + "/adb")
            }
        }
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }
}
