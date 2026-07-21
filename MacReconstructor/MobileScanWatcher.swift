import Foundation
import RealityKit

// MARK: - Configuration

struct WatcherConfiguration {
    let downloadsDirectory: URL
    let watchedFolderPrefix: String
    let serverURL: URL
    let reconstructionDetail: PhotogrammetrySession.Request.Detail
    let pollIntervalSeconds: UInt64
    let stableChecksRequired: Int
    let minimumImageCount: Int
    let workingDirectory: URL

    static func fromCommandLine() throws -> WatcherConfiguration {
        let arguments = Array(CommandLine.arguments.dropFirst())

        if arguments.contains("--help") || arguments.contains("-h") {
            printUsageAndExit()
        }

        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
                return nil
            }
            return arguments[index + 1]
        }

        let rawServerURL = value(after: "--server")
            ?? ProcessInfo.processInfo.environment["SCAN_SERVER_URL"]
            ?? "http://127.0.0.1:8080"

        guard let baseServerURL = URL(string: rawServerURL) else {
            throw WatcherError.configuration("Ungültige Server-URL: \(rawServerURL)")
        }

        let serverURL: URL
        if baseServerURL.path.hasSuffix("/scan/process") {
            serverURL = baseServerURL
        } else {
            serverURL = baseServerURL
                .appendingPathComponent("scan")
                .appendingPathComponent("process")
        }

        let downloadsDirectory = value(after: "--downloads")
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!

        let reconstructionDetail = parseDetail(value(after: "--detail") ?? "medium")
        let pollSeconds = UInt64(value(after: "--poll") ?? "5") ?? 5
        let stableChecks = Int(value(after: "--stable-checks") ?? "3") ?? 3
        let minimumImageCount = Int(value(after: "--minimum-images") ?? "10") ?? 10

        let workingDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MobileScanWatcher", isDirectory: true)

        return WatcherConfiguration(
            downloadsDirectory: downloadsDirectory.standardizedFileURL,
            watchedFolderPrefix: value(after: "--folder-name") ?? "Mobile_Scan_",
            serverURL: serverURL,
            reconstructionDetail: reconstructionDetail,
            pollIntervalSeconds: max(2, pollSeconds),
            stableChecksRequired: max(2, stableChecks),
            minimumImageCount: max(1, minimumImageCount),
            workingDirectory: workingDirectory
        )
    }

    private static func parseDetail(_ raw: String) -> PhotogrammetrySession.Request.Detail {
        switch raw.lowercased() {
        case "preview": return .preview
        case "reduced": return .reduced
        case "full": return .full
        case "raw": return .raw
        default: return .medium
        }
    }

    private static func printUsageAndExit() -> Never {
        print("""
        MobileScanWatcher

        Überwacht dauerhaft den Downloads-Ordner. Beim Start vorhandene Scans werden ignoriert.
        Nur danach neu eintreffende Mobile_Scan_*.zip-Dateien werden automatisch entpackt,
        als USDZ rekonstruiert und ohne Konvertierung zum Windows-Server geladen.

        Start im lokalen Testbetrieb:
          ./MobileScanWatcher --server http://127.0.0.1:8080

        Start gegen einen Windows-Rechner im selben Netzwerk:
          ./MobileScanWatcher --server http://WINDOWS-IP:8080

        Optionen:
          --server URL             Server-Basis-URL oder vollständiger /scan/process-Endpunkt
          --downloads PFAD         Überwachter Ordner; Standard: ~/Downloads
          --folder-name PRÄFIX     Standard: Mobile_Scan_
          --detail DETAIL          preview, reduced, medium, full oder raw
          --poll SEKUNDEN          Standard: 5
          --stable-checks ANZAHL   Unveränderte Prüfungen vor Verarbeitung; Standard: 3
          --minimum-images ANZAHL  Standard: 10

        Umgebungsvariablen:
          SCAN_SERVER_URL          Alternative zu --server
        """)
        Foundation.exit(0)
    }
}

// MARK: - Errors and state

enum WatcherError: LocalizedError {
    case configuration(String)
    case reconstruction(String)
    case upload(String)

    var errorDescription: String? {
        switch self {
        case .configuration(let message),
             .reconstruction(let message),
             .upload(let message):
            return message
        }
    }
}

struct FolderSnapshot: Equatable {
    let imageCount: Int
    let totalBytes: Int64
    let newestModificationTime: TimeInterval
    let fingerprint: String
}

struct CandidateState {
    var previousSnapshot: FolderSnapshot?
    var stableChecks = 0
    var lastCompletedFingerprint: String?
    var isProcessing = false
}

struct ArchiveSnapshot: Equatable {
    let fileSize: Int64
    let modificationTime: TimeInterval
}

struct ArchiveState {
    var previousSnapshot: ArchiveSnapshot?
    var stableChecks = 0
    var completedSnapshot: ArchiveSnapshot?
}

// MARK: - Watcher

@available(macOS 12.0, *)
final class MobileScanWatcher {
    private let configuration: WatcherConfiguration
    private let fileManager = FileManager.default
    private var candidateStates: [String: CandidateState] = [:]
    private var archiveStates: [String: ArchiveState] = [:]

    // Exclude matching archives and folders present at launch.
    private var ignoredInitialPaths: Set<String> = []

    private let supportedImageExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "png", "tif", "tiff"
    ]

    init(configuration: WatcherConfiguration) {
        self.configuration = configuration
    }

    func runForever() async {
        do {
            try fileManager.createDirectory(
                at: configuration.workingDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            print("❌ Arbeitsordner konnte nicht erstellt werden: \(error)")
            return
        }

        print("""

        ╔══════════════════════════════════════════════════╗
        ║ MobileScanWatcher läuft dauerhaft                ║
        ╚══════════════════════════════════════════════════╝
        Downloads : \(configuration.downloadsDirectory.path)
        Ordnerpräfix: \(configuration.watchedFolderPrefix)
        Server     : \(configuration.serverURL.absoluteString)
        Detail     : \(configuration.reconstructionDetail)
        Format     : USDZ (direkter RealityKit-Export)

        Zum Beenden Ctrl+C drücken.
        """)

        captureInitialPathsToIgnore()
        await testServerConnection()

        while !Task.isCancelled {
            prepareStableArchives()
            await scanOnce()
            try? await Task.sleep(nanoseconds: configuration.pollIntervalSeconds * 1_000_000_000)
        }
    }

    private func captureInitialPathsToIgnore() {
        do {
            let entries = try fileManager.contentsOfDirectory(
                at: configuration.downloadsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )

            for entry in entries {
                let values = try? entry.resourceValues(
                    forKeys: [.isDirectoryKey, .isRegularFileKey]
                )
                let isMatchingFolder = values?.isDirectory == true
                    && entry.lastPathComponent.hasPrefix(configuration.watchedFolderPrefix)
                let isMatchingArchive = values?.isRegularFile == true
                    && entry.pathExtension.lowercased() == "zip"
                    && entry.deletingPathExtension().lastPathComponent
                        .hasPrefix(configuration.watchedFolderPrefix)

                if isMatchingFolder || isMatchingArchive {
                    ignoredInitialPaths.insert(entry.standardizedFileURL.path)
                }
            }

            print("🚫 Ignoriere \(ignoredInitialPaths.count) bereits vorhandene Scan-ZIPs/-Ordner.")
            print("   Verarbeitet werden nur Einträge, die ab jetzt neu im Downloads-Ordner erscheinen.")
        } catch {
            // Stop if the initial state cannot be determined safely.
            print("❌ Startbestand im Downloads-Ordner konnte nicht gelesen werden: \(error.localizedDescription)")
            print("   Watcher wird beendet, damit keine alten Scans verarbeitet werden.")
            Foundation.exit(1)
        }
    }

    private func prepareStableArchives() {
        let archives: [URL]
        do {
            archives = try fileManager.contentsOfDirectory(
                at: configuration.downloadsDirectory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ).filter {
                $0.pathExtension.lowercased() == "zip" &&
                $0.deletingPathExtension().lastPathComponent.hasPrefix(configuration.watchedFolderPrefix) &&
                !ignoredInitialPaths.contains($0.standardizedFileURL.path)
            }
        } catch {
            print("⚠️ ZIP-Dateien konnten nicht geprüft werden: \(error.localizedDescription)")
            return
        }

        let currentPaths = Set(archives.map(\.path))
        archiveStates = archiveStates.filter { currentPaths.contains($0.key) }

        for archive in archives.sorted(by: { $0.path < $1.path }) {
            do {
                let values = try archive.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
                )
                guard values.isRegularFile == true else { continue }

                let snapshot = ArchiveSnapshot(
                    fileSize: Int64(values.fileSize ?? 0),
                    modificationTime: values.contentModificationDate?.timeIntervalSince1970 ?? 0
                )
                var state = archiveStates[archive.path] ?? ArchiveState()

                if snapshot == state.completedSnapshot {
                    archiveStates[archive.path] = state
                    continue
                }

                if snapshot == state.previousSnapshot {
                    state.stableChecks += 1
                } else {
                    state.previousSnapshot = snapshot
                    state.stableChecks = 0
                    print("📦 ZIP gefunden: \(archive.lastPathComponent) — warte, bis AirDrop fertig ist …")
                }

                guard snapshot.fileSize > 0,
                      state.stableChecks >= configuration.stableChecksRequired else {
                    archiveStates[archive.path] = state
                    continue
                }

                try extractArchive(archive)
                state.completedSnapshot = snapshot
                state.stableChecks = 0
                archiveStates[archive.path] = state
            } catch {
                print("❌ ZIP konnte nicht vorbereitet werden: \(archive.path): \(error.localizedDescription)")
            }
        }
    }

    private func extractArchive(_ archive: URL) throws {
        let destination = configuration.downloadsDirectory.appendingPathComponent(
            archive.deletingPathExtension().lastPathComponent,
            isDirectory: true
        )

        // Do not overwrite an existing extraction directory.
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            print("ℹ️ Zielordner existiert bereits: \(destination.path)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]

        let errorPipe = Pipe()
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8) ?? "Unbekannter ditto-Fehler"
            throw WatcherError.reconstruction("ZIP-Entpacken fehlgeschlagen: \(message)")
        }

        print("✅ ZIP entpackt: \(destination.path)")
    }

    private func scanOnce() async {
        let folders = findCandidateFolders()
        let currentPaths = Set(folders.map(\.path))

        // Remove states for deleted download folders.
        candidateStates = candidateStates.filter { currentPaths.contains($0.key) }

        for folder in folders.sorted(by: { $0.path < $1.path }) {
            let path = folder.path
            var state = candidateStates[path] ?? CandidateState()

            guard !state.isProcessing else { continue }

            do {
                let snapshot = try createSnapshot(for: folder)

                guard snapshot.imageCount >= configuration.minimumImageCount else {
                    if state.previousSnapshot?.imageCount != snapshot.imageCount {
                        print("⏳ \(path): \(snapshot.imageCount)/\(configuration.minimumImageCount) Bilder")
                    }
                    state.previousSnapshot = snapshot
                    state.stableChecks = 0
                    candidateStates[path] = state
                    continue
                }

                if snapshot == state.previousSnapshot {
                    state.stableChecks += 1
                } else {
                    state.previousSnapshot = snapshot
                    state.stableChecks = 0
                    print("👀 Gefunden: \(path) — warte, bis der Download vollständig ist …")
                }

                guard state.stableChecks >= configuration.stableChecksRequired else {
                    candidateStates[path] = state
                    continue
                }

                guard snapshot.fingerprint != state.lastCompletedFingerprint else {
                    candidateStates[path] = state
                    continue
                }

                state.isProcessing = true
                candidateStates[path] = state

                do {
                    try await process(folder: folder, snapshot: snapshot)
                    state.lastCompletedFingerprint = snapshot.fingerprint
                } catch {
                    print("❌ Verarbeitung fehlgeschlagen: \(error.localizedDescription)")
                    print("   Neuer Versuch erfolgt automatisch, solange der Ordner vorhanden ist.")
                }

                state.isProcessing = false
                state.stableChecks = 0
                candidateStates[path] = state
            } catch {
                print("⚠️ Ordner konnte nicht geprüft werden: \(path): \(error)")
            }
        }
    }

    private func findCandidateFolders() -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: configuration.downloadsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, error in
                print("⚠️ Zugriff auf \(url.path) fehlgeschlagen: \(error)")
                return true
            }
        ) else {
            return []
        }

        var result: [URL] = []
        for case let url as URL in enumerator {
            guard url.lastPathComponent.hasPrefix(configuration.watchedFolderPrefix) else { continue }
            guard !ignoredInitialPaths.contains(url.standardizedFileURL.path) else {
                enumerator.skipDescendants()
                continue
            }

            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
            if values?.isDirectory == true, values?.isSymbolicLink != true {
                result.append(url)
                enumerator.skipDescendants()
            }
        }

        return result
    }

    private func createSnapshot(for folder: URL) throws -> FolderSnapshot {
        guard let enumerator = fileManager.enumerator(
            at: folder,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey
            ],
            options: [.skipsHiddenFiles]
        ) else {
            throw WatcherError.reconstruction("Ordner kann nicht gelesen werden: \(folder.path)")
        }

        var records: [String] = []
        var totalBytes: Int64 = 0
        var newestModificationTime: TimeInterval = 0

        for case let fileURL as URL in enumerator {
            guard supportedImageExtensions.contains(fileURL.pathExtension.lowercased()) else {
                continue
            }

            let values = try fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            )
            guard values.isRegularFile == true else { continue }

            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            let relativePath = String(fileURL.path.dropFirst(folder.path.count))

            totalBytes += size
            newestModificationTime = max(newestModificationTime, modified)
            records.append("\(relativePath)|\(size)|\(Int64(modified))")
        }

        records.sort()
        // Build a deterministic FNV-1a fingerprint without dependencies.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in records.joined(separator: "\n").utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }

        return FolderSnapshot(
            imageCount: records.count,
            totalBytes: totalBytes,
            newestModificationTime: newestModificationTime,
            fingerprint: String(hash, radix: 16)
        )
    }

    private func process(folder: URL, snapshot: FolderSnapshot) async throws {
        let jobName = "\(safeName(folder.lastPathComponent))_\(snapshot.fingerprint)"
        let jobDirectory = configuration.workingDirectory.appendingPathComponent(jobName, isDirectory: true)
        let usdzURL = jobDirectory.appendingPathComponent("Mobile_Scan.usdz")
        let imageInputFolder = try reconstructionInputFolder(for: folder)

        try? fileManager.removeItem(at: jobDirectory)
        try fileManager.createDirectory(
            at: jobDirectory,
            withIntermediateDirectories: true
        )

        print("""

        🚀 Starte Verarbeitung
           Scan   : \(folder.path)
           Bilder : \(imageInputFolder.path)
           Anzahl : \(snapshot.imageCount)
           Größe  : \(formatBytes(snapshot.totalBytes))
        """)

        try await reconstructUSDZ(inputFolder: imageInputFolder, outputURL: usdzURL)
        try await uploadUSDZ(usdzURL)

        // Remove the temporary job directory after a successful upload.
        try? fileManager.removeItem(at: jobDirectory)
        print("✅ USDZ erzeugt und an den Windows-Server gesendet.\n")
    }

    private func reconstructionInputFolder(for captureFolder: URL) throws -> URL {
        // Prefer the standard Images subdirectory.
        let directImagesFolder = captureFolder.appendingPathComponent("Images", isDirectory: true)
        var isDirectory: ObjCBool = false

        if fileManager.fileExists(atPath: directImagesFolder.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return directImagesFolder
        }

        // Accept an Images directory nested by AirDrop or ZIP packaging.
        if let enumerator = fileManager.enumerator(
            at: captureFolder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            for case let url as URL in enumerator where url.lastPathComponent == "Images" {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
                if values?.isDirectory == true {
                    return url
                }
            }
        }

        // Fall back to images stored directly in the scan folder.
        let directImages = try fileManager.contentsOfDirectory(
            at: captureFolder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ).filter { supportedImageExtensions.contains($0.pathExtension.lowercased()) }

        guard !directImages.isEmpty else {
            throw WatcherError.reconstruction(
                "Kein Images-Unterordner und keine Bilder direkt in \(captureFolder.path) gefunden."
            )
        }

        return captureFolder
    }

    private func reconstructUSDZ(inputFolder: URL, outputURL: URL) async throws {
        var sessionConfiguration = PhotogrammetrySession.Configuration()
        sessionConfiguration.featureSensitivity = .normal
        sessionConfiguration.sampleOrdering = .sequential

        print("📸 Photogrammetrie → USDZ gestartet …")

        do {
            let session = try PhotogrammetrySession(
                input: inputFolder,
                configuration: sessionConfiguration
            )

            try session.process(requests: [
                .modelFile(url: outputURL, detail: configuration.reconstructionDetail)
            ])

            for try await output in session.outputs {
                switch output {
                case .inputComplete:
                    print("   Eingabebilder geladen.")
                case .requestProgress(_, let fraction):
                    print("   Rekonstruktion: \(Int(fraction * 100))%")
                case .requestComplete(_, let result):
                    if case .modelFile(let modelURL) = result {
                        print("   USDZ fertig: \(modelURL.lastPathComponent)")
                    }
                case .requestError(_, let error):
                    throw WatcherError.reconstruction("RealityKit-Fehler: \(error)")
                case .processingCancelled:
                    throw WatcherError.reconstruction("Rekonstruktion wurde abgebrochen.")
                case .processingComplete:
                    let fileSize = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard fileManager.fileExists(atPath: outputURL.path), fileSize > 0 else {
                        throw WatcherError.reconstruction(
                            "RealityKit meldet Abschluss, aber die USDZ-Datei fehlt oder ist leer."
                        )
                    }
                    print("✅ USDZ-Rekonstruktion abgeschlossen (\(formatBytes(Int64(fileSize)))).")
                    return

                default:
                    break
                }
            }
        } catch let error as WatcherError {
            throw error
        } catch {
            throw WatcherError.reconstruction("PhotogrammetrySession fehlgeschlagen: \(error)")
        }

        throw WatcherError.reconstruction("RealityKit wurde ohne USDZ-Ergebnis beendet.")
    }

    private func uploadUSDZ(_ usdzURL: URL) async throws {
        let data = try Data(contentsOf: usdzURL, options: [.mappedIfSafe])
        var request = URLRequest(url: configuration.serverURL)
        request.httpMethod = "POST"
        request.setValue("model/vnd.usdz+zip", forHTTPHeaderField: "Content-Type")
        request.setValue("usdz", forHTTPHeaderField: "X-Scan-Format")
        request.setValue(usdzURL.lastPathComponent, forHTTPHeaderField: "X-Scan-Filename")
        request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        request.timeoutInterval = 60 * 60
        request.httpBody = data

        print("📤 Sende USDZ (\(formatBytes(Int64(data.count)))) an \(configuration.serverURL.absoluteString) …")

        do {
            let (responseData, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw WatcherError.upload("Server lieferte keine HTTP-Antwort.")
            }

            let responseText = String(data: responseData, encoding: .utf8) ?? "<binäre Antwort>"
            guard (200...299).contains(httpResponse.statusCode) else {
                throw WatcherError.upload("HTTP \(httpResponse.statusCode): \(responseText)")
            }

            print("✅ Serverantwort HTTP \(httpResponse.statusCode): \(responseText)")
        } catch let error as WatcherError {
            throw error
        } catch {
            throw WatcherError.upload("Upload fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func testServerConnection() async {
        // Use /status only as an early connectivity check.
        guard var components = URLComponents(url: configuration.serverURL, resolvingAgainstBaseURL: false) else {
            return
        }
        components.path = "/status"
        components.query = nil
        guard let statusURL = components.url else { return }

        var request = URLRequest(url: statusURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 5

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse {
                print("🔌 Windows-Server erreichbar (Status-Test: HTTP \(httpResponse.statusCode)).")
            }
        } catch {
            print("⚠️ Windows-Server ist beim Start noch nicht erreichbar: \(error.localizedDescription)")
            print("   Der Watcher läuft weiter; Uploads werden automatisch erneut versucht.")
        }
    }

    // MARK: Helpers

    private func safeName(_ value: String) -> String {
        let allowedCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_.")
        )

        return value.unicodeScalars
            .map { allowedCharacters.contains($0) ? String($0) : "_" }
            .joined()
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Program entry point

// Use this file as main.swift in an Xcode Command Line Tool.

if #available(macOS 12.0, *) {
    do {
        let configuration = try WatcherConfiguration.fromCommandLine()
        let watcher = MobileScanWatcher(configuration: configuration)
        await watcher.runForever()
    } catch {
        print("❌ \(error.localizedDescription)")
        Foundation.exit(1)
    }
} else {
    print("❌ Benötigt macOS 12 oder neuer.")
    Foundation.exit(1)
}
