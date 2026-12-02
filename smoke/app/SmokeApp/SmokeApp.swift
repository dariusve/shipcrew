import SwiftUI

@main
struct SmokeApp: App {
    private let info = LaunchInfo.record()
    var body: some Scene {
        WindowGroup { ContentView(info: info) }
    }
}

struct LaunchInfo {
    let marker: String
    let launches: Int
    let seed: String
    let args: [String]

    // Records each launch in Documents/last-run.txt so a script can check
    // which build ran, whether data survived, and what arguments arrived.
    static func record() -> LaunchInfo {
        let args = Array(ProcessInfo.processInfo.arguments.dropFirst())
        if args.contains("-crash") { fatalError("asked to crash") }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let counter = docs.appendingPathComponent("launches.txt")
        let launches = (Int((try? String(contentsOf: counter, encoding: .utf8)) ?? "") ?? 0) + 1
        try? String(launches).write(to: counter, atomically: true, encoding: .utf8)
        let seed = (try? String(contentsOf: docs.appendingPathComponent("seed.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "none"
        let info = LaunchInfo(marker: BuildMarker.value, launches: launches, seed: seed, args: args)
        let lines = ["marker=\(info.marker)", "launches=\(launches)", "seed=\(seed)"] + args.map { "arg=\($0)" }
        try? lines.joined(separator: "\n").write(to: docs.appendingPathComponent("last-run.txt"),
                                                 atomically: true, encoding: .utf8)
        return info
    }
}

struct ContentView: View {
    let info: LaunchInfo
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Build \(info.marker)").font(.system(size: 56, weight: .bold))
            Text("Launch #\(info.launches)").font(.title)
            Text("Seed: \(info.seed)").font(.title2)
            ForEach(Array(info.args.enumerated()), id: \.offset) { _, arg in
                Text("arg: [\(arg)]").font(.body.monospaced())
            }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
