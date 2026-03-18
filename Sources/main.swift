import Foundation
import RealmSwift

// MARK: - Defaults

let defaultRealmPath = "\(NSHomeDirectory())/Library/Containers/com.reederapp.5.macOS/Data/Library/Application Support/default.realm"

// MARK: - Argument parsing

func printUsage() {
    print("""
    Usage: export-reeder-starred [options]

    Options:
      -f, --format <json|csv>   Output format (default: json)
      -o, --output <path>       Write to file instead of stdout
      -r, --realm <path>        Realm file (default: Reeder 5 on current user)
      -h, --help                Show this help
    """)
}

var format = "json"
var outputPath: String? = nil
var realmPath = defaultRealmPath

var i = 1
while i < CommandLine.arguments.count {
    let arg = CommandLine.arguments[i]
    switch arg {
    case "-f", "--format":
        i += 1
        guard i < CommandLine.arguments.count else { fputs("Missing value for \(arg)\n", stderr); exit(1) }
        format = CommandLine.arguments[i]
    case "-o", "--output":
        i += 1
        guard i < CommandLine.arguments.count else { fputs("Missing value for \(arg)\n", stderr); exit(1) }
        outputPath = CommandLine.arguments[i]
    case "-r", "--realm":
        i += 1
        guard i < CommandLine.arguments.count else { fputs("Missing value for \(arg)\n", stderr); exit(1) }
        realmPath = CommandLine.arguments[i]
    case "-h", "--help":
        printUsage()
        exit(0)
    default:
        fputs("Unknown argument: \(arg)\n", stderr)
        printUsage()
        exit(1)
    }
    i += 1
}

guard ["json", "csv"].contains(format) else {
    fputs("Unknown format '\(format)'. Use json or csv.\n", stderr)
    exit(1)
}

// MARK: - Model classes
//
// Matches Reeder 5's actual Realm schema (verified 2025-03). Only the fields
// needed for export are declared; the migration block handles everything else.
// Key surprises vs. what you'd expect:
//   starred    → stored as Int (0/1), not Bool
//   starredDate → stored as Double (Unix timestamp), not Date
//   Feed.title  → doesn't exist; feed URL is the best identifier we have

class Feed: Object {
    @Persisted(primaryKey: true) var id: String = ""
    @Persisted var extId: String = ""
    @Persisted var url: String? = nil   // optional in the file
    @Persisted var reader: Bool = false  // stored as bool in the file
    // data, user: exist in the file but not needed; migration block handles their removal
}

class Item: Object {
    @Persisted(primaryKey: true) var id: String = ""
    @Persisted var extId: String = ""
    @Persisted var title: String = ""
    @Persisted var link: String? = nil
    @Persisted var author: String = ""
    @Persisted var summary: String = ""
    @Persisted var starred: Int = 0          // stored as int, not bool
    @Persisted var starredDate: Double = 0   // stored as Unix timestamp double
    @Persisted var feed: Feed?
    // Many other properties exist in the file but aren't needed; migration handles removal
}

// MARK: - Open Realm (on a dedicated thread to avoid CLI-context deadlocks)
//
// We copy the file to a temp location so Realm can upgrade the format (9→22)
// without touching Reeder's live database.

guard FileManager.default.fileExists(atPath: realmPath) else {
    fputs("Realm file not found: \(realmPath)\n", stderr)
    exit(1)
}

let fm = FileManager.default
let tmpDir = fm.temporaryDirectory.appendingPathComponent("export-reeder-\(ProcessInfo.processInfo.processIdentifier)")
let tmpRealm = tmpDir.appendingPathComponent("copy.realm")

do {
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    try fm.copyItem(at: URL(fileURLWithPath: realmPath), to: tmpRealm)
    // .management/ contains named pipes; Realm recreates coordination files automatically.
} catch {
    fputs("Error copying Realm file: \(error)\n", stderr)
    exit(1)
}

// MARK: - Data collection

struct Article {
    let title: String
    let link: String
    let author: String
    let feedUrl: String
    let starredDate: String
    let summary: String
}

let sema = DispatchSemaphore(value: 0)
var articles = [Article]()
var exitCode: Int32 = 0

let thread = Thread {
    defer {
        try? fm.removeItem(at: tmpDir)
        sema.signal()
    }

    let config = Realm.Configuration(
        fileURL: tmpRealm,
        schemaVersion: 2,  // must be > file's stored version (1) to trigger migration
        migrationBlock: { _, _ in },  // no-op: removals are handled automatically
        objectTypes: [Item.self, Feed.self]
        // Note: other classes in the file (Tag, Folder, etc.) are ignored; Realm
        // removes them from the temp copy, which is fine since we don't need them.
    )

    let realm: Realm
    do {
        realm = try Realm(configuration: config)
    } catch {
        fputs("Error opening Realm: \(error)\n", stderr)
        exitCode = 1
        return
    }

    let isoFormatter = ISO8601DateFormatter()
    let items = realm.objects(Item.self).filter("starred != 0")

    for item in items {
        let date = item.starredDate > 0
            ? isoFormatter.string(from: Date(timeIntervalSince1970: item.starredDate))
            : ""
        articles.append(Article(
            title: item.title,
            link: item.link ?? "",
            author: item.author,
            feedUrl: item.feed?.url ?? "",  // Feed has no title field; URL is the identifier
            starredDate: date,
            summary: item.summary
        ))
    }
}

// Give the thread a RunLoop so Realm's internal scheduler can dispatch events.
thread.start()

// Spin the main RunLoop while waiting (handles any main-thread callbacks).
while sema.wait(timeout: .now()) == .timedOut {
    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
}

if exitCode != 0 { exit(exitCode) }

// Sort newest-starred first
articles.sort { $0.starredDate > $1.starredDate }

// MARK: - Render output

let outputString: String

if format == "csv" {
    func esc(_ s: String) -> String { "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\"" }
    var lines = ["title,link,author,feedUrl,starredDate,summary"]
    for a in articles {
        lines.append([esc(a.title), esc(a.link), esc(a.author),
                      esc(a.feedUrl), esc(a.starredDate), esc(a.summary)].joined(separator: ","))
    }
    outputString = lines.joined(separator: "\n") + "\n"
} else {
    let jsonArray: [[String: String]] = articles.map { a in
        ["title": a.title, "link": a.link, "author": a.author,
         "feedUrl": a.feedUrl, "starredDate": a.starredDate, "summary": a.summary]
    }
    let data = try! JSONSerialization.data(withJSONObject: jsonArray, options: [.prettyPrinted, .sortedKeys])
    outputString = String(data: data, encoding: .utf8)! + "\n"
}

// MARK: - Write output

if let path = outputPath {
    do {
        try outputString.write(toFile: path, atomically: true, encoding: .utf8)
        fputs("Exported \(articles.count) starred items to \(path)\n", stderr)
    } catch {
        fputs("Error writing to \(path): \(error)\n", stderr)
        exit(1)
    }
} else {
    print(outputString, terminator: "")
}
