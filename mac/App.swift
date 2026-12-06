import AppKit
import AVFoundation
import SwiftUI

struct Edition: Identifiable {
    let id: Int
    let title: String
    let detail: String
}

struct AlbumTrack: Identifiable {
    let id: Int
    let title: String
    let duration: String
    let file: URL?
    var saved: Bool
    var imported: Bool
    var lyrics: Bool
}

final class Ripper: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playbackTrack: Int?
    @Published private(set) var playing = false
    @Published private(set) var waitingForTrack: Int?
    @Published private(set) var playbackError: String?
    private var player: AVAudioPlayer?
    @Published var running = false
    @Published var canScan = false
    @Published var ejectTarget: String?
    var canEject: Bool { !checking && !stopping && (!running || (canScan && ejectTarget != nil)) }
    @Published var stopping = false
    @Published var checking = false
    @Published var phase = "Ready when you are"
    @Published var detail = "Start watching, then insert a CD."
    @Published var album = "Your CDs, beautifully archived."
    @Published var artist = "Apple Lossless · Artwork · Lyrics"
    @Published var fraction: Double = 0
    @Published private(set) var ripTimeRemaining: String?
    @Published var track = 0
    @Published var encodingTrack = 0
    @Published var total = 0
    @Published var cover: NSImage?
    @Published var tracks: [AlbumTrack] = []
    @Published var releaseDetail = ""
    @Published var showSettings = false
    @Published var audioComplete = false
    var canResume: Bool { folder != nil && !audioComplete && !tracks.isEmpty }
    @Published var editions: [Edition] = []
    @Published var editionCountdown = 0
    @Published var logs: [String] = []
    @Published var showLog = false
    @Published var addToMusic = true
    @Published var fetchLyrics = true
    @Published var audioFormat = "alac"
    @Published var aacBitrate = 256
    @Published var albumFormat = "Apple Lossless"
    @Published var albumQuality = "16-bit / 44.1 kHz"
    @Published var output = URL(fileURLWithPath: NSHomeDirectory() + "/Music/CD Rip", isDirectory: true)
    var process: Process?
    var input: Pipe?
    var folder: URL? {
        didSet { if folder != oldValue { stopPlayback() } }
    }
    var partial: URL?
    var expected: Double = 0
    private var trackBytes: [Double] = []
    private var readSamples: [(time: TimeInterval, remaining: Double)] = []
    var timer: Timer?
    var quitWhenDone = false
    private var editionTimer: Timer?
    private var lineBuffer = Data()
    private var config: [String: String] = [:]

    override init() {
        super.init()
        if let url = Bundle.main.url(forResource: "config", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let values = try? JSONDecoder().decode([String: String].self, from: data) {
            config = values
        }
        let saved = UserDefaults.standard.string(forKey: "archive")
        output = URL(fileURLWithPath: saved ?? config["archive"] ?? output.path, isDirectory: true)
        addToMusic = UserDefaults.standard.object(forKey: "music") as? Bool ?? true
        fetchLyrics = UserDefaults.standard.object(forKey: "lyrics") as? Bool ?? true
        let savedFormat = UserDefaults.standard.string(forKey: "format") ?? "alac"
        audioFormat = ["alac", "aac", "flac", "wav"].contains(savedFormat) ? savedFormat : "alac"
        let savedBitrate = UserDefaults.standard.integer(forKey: "aacBitrate")
        aacBitrate = [128, 192, 256, 320].contains(savedBitrate) ? savedBitrate : 256
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateProgress()
        }
    }

    func updateProgress() {
        refreshAlbum()
        if let partial, expected > 0 {
            let values = try? partial.resourceValues(forKeys: [.fileSizeKey])
            let bytes = min(expected, max(0, Double(values?.fileSize ?? 0) - 44))
            let current = min(0.99, bytes / expected)
            fraction = (Double(max(0, track - 1)) + current) / Double(max(1, total))
            updateRipTime(bytesRead: bytes)
        }
        if cover == nil, let folder = folder {
            cover = NSImage(contentsOf: folder.appendingPathComponent("cover.jpg"))
        }
    }

    private func updateRipTime(bytesRead: Double) {
        guard track > 0, track <= total, trackBytes.count == total else { return }
        let remaining = expected - bytesRead + trackBytes.dropFirst(track).reduce(0, +)
        let now = ProcessInfo.processInfo.systemUptime
        // Measure only recent reads on this disc. A fresh or resumed session
        // starts at its current position, regardless of how many tracks are saved.
        readSamples.removeAll { now - $0.time > 20 }
        if let last = readSamples.last, remaining > last.remaining { readSamples.removeAll() }
        readSamples.append((now, remaining))
        guard let first = readSamples.first, now - first.time >= 4, first.remaining > remaining else {
            ripTimeRemaining = nil
            return
        }
        let seconds = remaining * (now - first.time) / (first.remaining - remaining)
        ripTimeRemaining = seconds < 60 ? "Less than a minute left to rip"
            : "About \(Int(ceil(seconds / 60))) min left to rip"
    }

    func restoreLatestAlbum() {
        let archive = output
        DispatchQueue.global(qos: .userInitiated).async {
            let urls = (try? FileManager.default.contentsOfDirectory(at: archive,
                            includingPropertiesForKeys: nil)) ?? []
            let latest = urls.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("job.json").path) }
                .max { left, right in
                    let a = try? left.appendingPathComponent("job.json").resourceValues(forKeys: [.contentModificationDateKey])
                    let b = try? right.appendingPathComponent("job.json").resourceValues(forKeys: [.contentModificationDateKey])
                    return (a?.contentModificationDate ?? .distantPast) < (b?.contentModificationDate ?? .distantPast)
                }
            DispatchQueue.main.async {
                guard !self.running else { return }
                self.folder = latest
                self.refreshAlbum()
                if !self.tracks.isEmpty {
                    self.fraction = self.audioComplete ? 1 : Double(self.tracks.filter { $0.saved }.count) / Double(self.tracks.count)
                    self.phase = self.audioComplete ? "Album saved" : "Incomplete rip"
                    self.detail = self.tracks.allSatisfy { $0.imported } ? "All \(self.tracks.count) tracks added to Music." : "Saved in your archive."
                    if let folder = self.folder, let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
                       let job = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = (job["rip_error"] ?? job["postprocess_error"]) as? String { self.fail(error) }
                }
            }
        }
    }

    func refreshAlbum() {
        guard let folder = folder,
              let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
              let job = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = job["metadata"] as? [String: Any],
              let titles = meta["tracks"] as? [[String: Any]] else { return }
        let toc = job["toc"] as? [String: Any] ?? [:]
        let times = toc["tracks"] as? [[String: Any]] ?? []
        trackBytes = times.compactMap { ($0["sectors"] as? Double).map { $0 * 2352 } }
        let files = job["files"] as? [[String: Any]] ?? []
        album = meta["album"] as? String ?? "Unknown album"
        artist = meta["artist"] as? String ?? "Unknown artist"
        audioComplete = job["audio_complete"] as? Bool ?? false
        let format = job["format"] as? String ?? "alac"
        albumFormat = ["alac": "Apple Lossless", "aac": "AAC", "flac": "FLAC", "wav": "WAV"][format] ?? format
        albumQuality = format == "aac" ? "\(job["aac_bitrate"] as? Int ?? 256) kbps / 44.1 kHz" : "16-bit / 44.1 kHz"
        total = titles.count
        releaseDetail = [meta["date"], meta["country"], meta["label"], meta["catalogue"]]
            .compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: " · ")
        tracks = titles.enumerated().map { index, item in
            let seconds = index < times.count ? Int((times[index]["sectors"] as? Double ?? 0) / 75) : 0
            let name = index < files.count ? files[index]["name"] as? String : nil
            let file = name.flatMap { name -> URL? in
                guard !name.isEmpty, name == (name as NSString).lastPathComponent,
                      ["m4a", "flac", "wav"].contains((name as NSString).pathExtension.lowercased()) else { return nil }
                return folder.appendingPathComponent(name)
            }
            return AlbumTrack(id: index + 1, title: item["title"] as? String ?? "Track \(index + 1)",
                duration: String(format: "%d:%02d", seconds / 60, seconds % 60),
                file: file, saved: index < files.count,
                imported: index < files.count && (files[index]["imported"] as? Bool ?? false),
                lyrics: FileManager.default.fileExists(atPath: folder.appendingPathComponent(String(format: "%02d.lyrics.txt", index + 1)).path))
        }
        if let next = waitingForTrack, let item = tracks.first(where: { $0.id == next }), item.file != nil {
            play(item)
        }
        if cover == nil { cover = NSImage(contentsOf: folder.appendingPathComponent("cover.jpg")) }
    }

    func stopPlayback() {
        player?.delegate = nil
        player?.stop()
        player = nil
        playbackTrack = nil
        playing = false
        waitingForTrack = nil
        playbackError = nil
    }

    func togglePlayback(_ item: AlbumTrack) {
        if playbackTrack == item.id, let player {
            if playing {
                player.pause()
                playing = false
            } else if player.play() {
                playing = true
            } else {
                playbackFailed(item.title)
            }
        } else {
            play(item)
        }
    }

    private func play(_ item: AlbumTrack) {
        guard let file = item.file else { return }
        stopPlayback()
        do {
            let audio = try AVAudioPlayer(contentsOf: file)
            audio.delegate = self
            player = audio
            guard audio.play() else { playbackFailed(item.title); return }
            playbackTrack = item.id
            playing = true
        } catch {
            playbackFailed(item.title, error)
        }
    }

    private func playbackFailed(_ title: String, _ error: Error? = nil) {
        stopPlayback()
        playbackError = "Couldn’t play “\(title)”." + (error.map { " " + $0.localizedDescription } ?? "")
    }

    func audioPlayerDidFinishPlaying(_ audio: AVAudioPlayer, successfully flag: Bool) {
        guard audio === player, let id = playbackTrack else { return }
        guard flag else { playbackFailed(tracks.first { $0.id == id }?.title ?? "track"); return }
        stopPlayback()
        guard let next = tracks.first(where: { $0.id == id + 1 }) else { return }
        if next.file != nil {
            play(next)
        } else if running {
            waitingForTrack = next.id
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ audio: AVAudioPlayer, error: Error?) {
        guard player === audio, let id = playbackTrack else { return }
        playbackFailed(tracks.first { $0.id == id }?.title ?? "track", error)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = output
        panel.prompt = "Use this folder"
        if panel.runModal() == .OK, let url = panel.url {
            output = url
            UserDefaults.standard.set(url.path, forKey: "archive")
            folder = nil; cover = nil; tracks = []; total = 0; fraction = 0; releaseDetail = ""
            restoreLatestAlbum()
        }
    }

    func openLibrary() {
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            NSWorkspace.shared.open(output)
        } catch { fail(error.localizedDescription) }
    }

    func log(_ text: String) {
        logs.append(text)
        if logs.count > 250 { logs.removeFirst(logs.count - 250) }
    }

    func fail(_ message: String) {
        partial = nil
        encodingTrack = 0
        refreshAlbum()
        fraction = Double(tracks.filter { $0.saved }.count) / Double(max(1, total))
        phase = "Needs attention"
        detail = message
        log(message)
    }

    func launch(_ command: String) {
        guard !running && !checking else { return }
        let engine = Bundle.main.resourceURL!.appendingPathComponent("engine/cd-rip-engine")
        guard FileManager.default.isExecutableFile(atPath: engine.path) else {
            fail("The ripping engine is missing. Rebuild CD Rip.app.")
            return
        }
        let child = Process()
        child.executableURL = engine
        child.arguments = [command]
        if command == "rip" || command == "watch" {
            child.arguments! += ["--output", output.path]
            child.arguments! += ["--format", audioFormat, "--aac-bitrate", String(aacBitrate)]
            if !addToMusic || audioFormat == "flac" { child.arguments!.append("--no-music") }
            if !fetchLyrics { child.arguments!.append("--no-lyrics") }
        }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["CD_RIP_GUI"] = "1"
        env["CD_RIP_REGION"] = Locale.current.region?.identifier ?? ""
        env["PYTHONUNBUFFERED"] = "1"
        if let legacy = config["legacy_lock"] { env["CD_RIP_LEGACY_LOCK"] = legacy }
        child.environment = env
        let stdout = Pipe(), stdin = Pipe()
        child.standardOutput = stdout
        child.standardError = stdout
        child.standardInput = stdin
        input = stdin
        process = child
        lineBuffer = Data()
        stopping = false
        canScan = false
        ejectTarget = nil
        checking = command == "doctor" || command == "eject"
        running = !checking
        phase = command == "eject" ? "Ejecting CD…" : (checking ? "Checking setup…" : "Starting…")
        detail = command == "eject" ? "Waiting for the drive." : checking ? "No drive access is needed."
            : (command == "watch" ? "Checking for newly inserted CDs." : "Reading the inserted CD.")
        UserDefaults.standard.set(addToMusic, forKey: "music")
        UserDefaults.standard.set(fetchLyrics, forKey: "lyrics")
        UserDefaults.standard.set(audioFormat, forKey: "format")
        UserDefaults.standard.set(aacBitrate, forKey: "aacBitrate")
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.receive(data) }
        }
        child.terminationHandler = { [weak self] task in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self = self else { return }
                if self.waitingForTrack != nil { self.stopPlayback() }
                self.running = false
                self.checking = false
                self.stopping = false
                self.canScan = false
                self.editions = []
                self.cancelEditionCountdown()
                self.partial = nil
                self.process = nil
                self.input = nil
                if task.terminationStatus == 0 {
                    if command == "doctor" {
                        self.phase = "Setup is ready"
                        self.detail = "Your Mac has everything needed to rip CDs."
                    } else if command == "eject" {
                        self.showEjected()
                    } else if self.phase != "Needs attention" && self.phase != "Already ripped" {
                        self.phase = "Ready when you are"
                        self.detail = "The watcher has stopped. Your saved tracks are safe."
                    }
                } else if self.phase != "Needs attention" {
                    self.fail("The ripper exited (\(task.terminationStatus)). Open the activity log for details.")
                }
                if self.quitWhenDone { NSApp.terminate(nil) }
            }
        }
        do { try child.run() }
        catch {
            running = false; checking = false; process = nil; input = nil
            fail(error.localizedDescription)
        }
    }

    func send(_ message: [String: Any]) {
        guard let pipe = input, let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        do { try pipe.fileHandleForWriting.write(contentsOf: data + Data([10])) }
        catch { fail("Couldn't send the control to the ripper: \(error.localizedDescription)") }
    }

    func stop() {
        guard running else { return }
        cancelEditionCountdown()
        stopping = true
        detail = "Finishing this CD, then stopping."
        send(["command": "stop"])
    }

    func scan() {
        guard running && canScan && !stopping else { return }
        canScan = false
        phase = "Scanning for a CD…"
        detail = "Checking the connected optical drive."
        send(["command": "scan"])
    }

    func eject() {
        guard canEject else { return }
        if running, let target = ejectTarget {
            canScan = false
            phase = "Ejecting CD…"
            detail = "Waiting for the drive."
            send(["command": "eject", "target": target])
        } else {
            launch("eject")
        }
    }

    private func showEjected() {
        phase = "CD ejected"
        detail = running ? "Insert the next CD whenever you're ready." : "The drive is ready for another CD."
    }

    func resumeRip() {
        guard canResume && !checking && !stopping else { return }
        if running {
            scan()
        } else {
            // Resume in the original archive format even if Settings changed.
            if let folder, let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
               let job = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                audioFormat = job["format"] as? String ?? "alac"
                aacBitrate = job["aac_bitrate"] as? Int ?? 256
            }
            launch("rip")
        }
    }

    func pauseRip() {
        guard running && partial != nil else { return }
        detail = "Pausing the current read. Completed tracks will be kept."
        send(["command": "pause_read"])
    }

    func choose(_ choice: Int?) {
        cancelEditionCountdown()
        send(["command": "choose", "choice": choice.map(String.init) ?? ""])
        editions = []
        phase = "Identifying album…"
    }

    func startEditionCountdown() {
        editionTimer?.invalidate()
        editionCountdown = 10
        editionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard !self.editions.isEmpty else { self.cancelEditionCountdown(); return }
            if self.editionCountdown <= 1 {
                let recommended = self.editions.first?.id
                self.cancelEditionCountdown()
                if let recommended { self.choose(recommended) }
            } else {
                self.editionCountdown -= 1
            }
        }
    }

    func cancelEditionCountdown() {
        editionTimer?.invalidate()
        editionTimer = nil
        editionCountdown = 0
    }

    func importTrack(_ path: String) {
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        let source = """
        set audioFile to POSIX file "\(escaped)" as alias
        with timeout of 300 seconds
            tell application "Music"
                activate
                set addedTrack to add audioFile
                return persistent ID of addedTrack
            end tell
        end timeout
        """
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            let script = NSAppleScript(source: source)
            let result = script?.executeAndReturnError(&error)
            let ok = error == nil && !(result?.stringValue ?? "").isEmpty
            let message = error?[NSAppleScript.errorMessage] as? String
                ?? "Music did not confirm the import. Check Music before retrying."
            DispatchQueue.main.async {
                self.send(["command": "import_result", "path": path, "ok": ok,
                           "error": ok ? "" : message])
            }
        }
    }

    func receive(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 10) {
            let line = lineBuffer[..<newline]
            lineBuffer.removeSubrange(...newline)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                if let text = String(data: line, encoding: .utf8), !text.isEmpty { log(text) }
                continue
            }
            switch event["event"] as? String {
            case "log":
                let message = event["message"] as? String ?? ""
                log(message)
                if message.hasPrefix("Error:") { fail(message) }
            case "ejected":
                showEjected()
            case "waiting":
                canScan = true
                ejectTarget = event["eject_target"] as? String
                if !stopping && phase != "Needs attention" {
                    let present = event["disc_present"] as? Bool ?? false
                    if (present && phase == "Already ripped") || (!present && phase == "CD ejected") { break }
                    phase = "Watching for CDs"
                    detail = present
                        ? "A CD is inserted. Choose Scan for CD to process it."
                        : "Insert the next CD whenever you're ready."
                }
            case "scanning":
                canScan = false
                phase = "Scanning for a CD…"
                detail = "Checking the connected optical drive."
            case "choices":
                let values = event["releases"] as? [[String: Any]] ?? []
                editions = values.enumerated().map { i, item in
                    Edition(id: i + 1, title: item["album"] as? String ?? "Album",
                            detail: [item["artist"], item["date"], item["country"], item["label"], item["catalogue"], item["disambiguation"]]
                                .compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: " · "))
                }
                if let candidate = values.first {
                    album = candidate["album"] as? String ?? "Inserted CD"
                    artist = candidate["artist"] as? String ?? "Choose an edition"
                    let candidateTracks = candidate["tracks"] as? [[String: Any]] ?? []
                    total = candidateTracks.count
                    tracks = []
                    fraction = 0
                    folder = nil
                    cover = nil
                    releaseDetail = "Select the edition that matches your CD."
                }
                phase = "Choose your edition"
                detail = "Several releases match this disc."
                startEditionCountdown()
                NSApp.activate(ignoringOtherApps: true)
                (NSApp.delegate as? AppDelegate)?.showWindow()
            case "album", "archived":
                canScan = false
                partial = nil
                readSamples.removeAll()
                ripTimeRemaining = nil
                trackBytes = []
                encodingTrack = 0
                let meta = event["metadata"] as? [String: Any] ?? [:]
                album = meta["album"] as? String ?? "Unknown album"
                artist = meta["artist"] as? String ?? "Unknown artist"
                folder = (event["folder"] as? String).map { URL(fileURLWithPath: $0) }
                cover = nil; fraction = 0; track = 0; total = 0
                audioComplete = false
                refreshAlbum()
                if event["event"] as? String == "archived" {
                    partial = nil
                    fraction = 1
                    phase = "Already ripped"
                    detail = "\(tracks.count) tracks saved · \(tracks.filter { $0.imported }.count) marked as added to Music."
                }
            case "track":
                track = event["number"] as? Int ?? 0
                total = event["total"] as? Int ?? 0
                phase = "Ripping track \(track) of \(total)"
                detail = event["title"] as? String ?? ""
                partial = (event["partial"] as? String).map { URL(fileURLWithPath: $0) }
                expected = event["expected"] as? Double ?? 0
            case "encoding":
                encodingTrack = event["number"] as? Int ?? 0
            case "track_saved":
                encodingTrack = 0
                refreshAlbum()
            case "verifying":
                partial = nil
                phase = "Verifying the final track"
                detail = "Keeping the CD inserted until all audio is safely saved."
            case "enriching":
                encodingTrack = 0
                partial = nil; fraction = 1
                phase = "Adding the finishing touches"
                detail = "Finishing artwork and lyrics, then adding to Music."
            case "attention": fail(event["message"] as? String ?? "Check the activity log.")
            case "importing":
                phase = "Adding to Music"
                detail = event["name"] as? String ?? "Check for an Automation permission prompt."
            case "import_request":
                if let path = event["path"] as? String { importTrack(path) }
            case "complete":
                partial = nil; fraction = 1
                if let error = event["error"] as? String {
                    fail(error)
                    break
                }
                if phase == "Needs attention" { break }
                let warnings = event["warnings"] as? [String] ?? []
                let imported = event["imported"] as? Int ?? 0
                phase = "Album saved"
                let importedToMusic = event["music_requested"] as? Bool ?? true
                detail = (importedToMusic ? "\(imported) tracks added to Music" : "Saved to your archive")
                    + (warnings.isEmpty ? "." : " · \(warnings.count) metadata notices in the log.")
                updateProgress()
            default: break
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: Ripper

    var body: some View {
        VStack(spacing: 0) {
            albumHeader
            Divider()
            if !model.editions.isEmpty {
                editionPicker
            } else if model.tracks.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "opticaldisc").font(.system(size: 48, weight: .ultraLight))
                        .foregroundStyle(.secondary)
                    Text("A home for your CD collection").font(.title3.weight(.semibold))
                    Text("Insert a CD to see its artwork, tracks and ripping progress.")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                trackTable
                if let next = model.waitingForTrack {
                    HStack {
                        Text("Playback will continue when track \(next) is saved.")
                        Button("Cancel Playback") { model.stopPlayback() }
                    }.font(.callout).padding(8)
                } else if let error = model.playbackError {
                    Text(error).font(.callout).foregroundStyle(.secondary).padding(8)
                }
            }
            Divider()
            progressFooter
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 720, minHeight: 640)
        .sheet(isPresented: $model.showSettings) { settings }
        .sheet(isPresented: $model.showLog) { activity }
    }

    private var albumHeader: some View {
        HStack(alignment: .center, spacing: 28) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor))
                if let image = model.cover {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "opticaldisc").font(.system(size: 70, weight: .ultraLight))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 184, height: 184)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
            .accessibilityLabel(model.cover == nil ? "Artwork not yet available" : "Album artwork")
            VStack(alignment: .leading, spacing: 10) {
                Text(model.tracks.isEmpty ? "Ready for your next CD" : model.album)
                    .font(.system(size: 27, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(model.tracks.isEmpty ? "An album at a time. Nothing lost." : model.artist)
                    .font(.title3).foregroundStyle(.secondary).textSelection(.enabled)
                if !model.releaseDetail.isEmpty {
                    Text(model.releaseDetail).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 14) {
                    Label(model.albumFormat, systemImage: "waveform")
                    Text(model.albumQuality)
                    if !model.tracks.isEmpty { Text("\(model.tracks.count) tracks") }
                }.font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                if !model.tracks.isEmpty {
                    HStack(spacing: 14) {
                        Label(model.cover == nil ? "Finding artwork" : "Artwork saved",
                              systemImage: model.cover == nil ? "photo" : "checkmark.circle.fill")
                        Label("\(model.tracks.filter { $0.lyrics }.count) with lyrics", systemImage: "text.quote")
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(28)
    }

    private var trackTable: some View {
        Table(model.tracks) {
            TableColumn("#") { item in
                Text("\(item.id)").monospacedDigit().foregroundStyle(.secondary)
            }.width(28)
            TableColumn("Title") { item in
                HStack(spacing: 6) {
                    let isPlaying = model.playbackTrack == item.id && model.playing
                    Button {
                        model.togglePlayback(item)
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .disabled(item.file == nil)
                    .accessibilityLabel("\(isPlaying ? "Pause" : "Play") \(item.title)")
                    .help(item.file == nil ? "Available once this track is saved" : (isPlaying ? "Pause playback" : "Play saved track"))
                    Text(item.title).fontWeight(item.id == model.track && model.partial != nil ? .semibold : .regular)
                        .lineLimit(1).help(item.title)
                }
            }
            TableColumn("Time") { item in
                Text(item.duration).monospacedDigit().foregroundStyle(.secondary)
            }.width(48)
            TableColumn("Status") { item in
                if item.imported {
                    Label("In Music", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if item.saved {
                    Label("Ripped", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else if item.id == model.encodingTrack && model.running {
                    Text("Verifying").foregroundStyle(Color.accentColor)
                } else if item.id == model.track && model.partial != nil {
                    HStack(spacing: 7) {
                        ProgressView(value: min(1, max(0, model.fraction * Double(model.total) - Double(item.id - 1))))
                            .frame(width: 42)
                        Text("Ripping").foregroundStyle(Color.accentColor)
                    }.accessibilityLabel("Ripping track \(item.id)")
                } else {
                    Text("Waiting").foregroundStyle(.tertiary)
                }
            }.width(112)
            TableColumn("Lyrics") { item in
                Image(systemName: item.lyrics ? "text.quote" : "minus")
                    .foregroundStyle(item.lyrics ? Color.secondary : Color.secondary.opacity(0.4))
                    .accessibilityLabel(item.lyrics ? "Lyrics saved" : "No lyrics saved")
            }.width(42)
        }.tableStyle(.inset(alternatesRowBackgrounds: true))
    }

    private var progressFooter: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .firstTextBaseline) {
                Label(model.stopping ? "Stopping after this CD" : model.phase,
                      systemImage: model.phase == "Needs attention" ? "exclamationmark.triangle.fill" :
                        (model.audioComplete ? "checkmark.circle.fill" : "opticaldisc"))
                    .font(.headline)
                    .foregroundStyle(model.phase == "Needs attention" ? Color.orange : Color.primary)
                Spacer()
                if model.total > 0 {
                    Text("\(model.tracks.filter { $0.saved }.count) of \(model.total) tracks ripped")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if model.total > 0 {
                ProgressView(value: model.fraction).accessibilityLabel("Audio extraction progress")
            }
            if model.partial != nil {
                Text(model.ripTimeRemaining ?? "Estimating rip time…")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(model.detail).font(.callout).foregroundStyle(.secondary)
                .lineLimit(3).textSelection(.enabled)
            HStack(spacing: 10) {
                if model.running {
                    Button(model.stopping ? "Finishing…" : "Stop After This CD") { model.stop() }
                        .disabled(model.stopping)
                    if model.canResume && model.canScan {
                        Button("Resume Rip") { model.resumeRip() }
                            .buttonStyle(.borderedProminent).disabled(model.stopping)
                    } else if model.partial != nil {
                        Button("Pause Rip") { model.pauseRip() }.disabled(model.stopping)
                    } else {
                        Button("Scan for CD") { model.scan() }
                            .disabled(model.stopping || !model.canScan)
                    }
                } else {
                    Button("Start Watching") { model.launch("watch") }
                        .buttonStyle(.borderedProminent).disabled(model.checking)
                    if model.canResume {
                        Button("Resume Rip") { model.resumeRip() }.disabled(model.checking)
                    } else {
                        Button("Rip Inserted CD") { model.launch("rip") }.disabled(model.checking)
                    }
                }
                Button { model.eject() } label: {
                    Label("Eject CD", systemImage: "eject")
                }.disabled(!model.canEject)
                Spacer()
                Button("Show in Finder") {
                    if let folder = model.folder { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) }
                    else { model.openLibrary() }
                }.disabled(model.folder == nil)
            }.controlSize(.large)
        }.padding(24)
    }

    private var editionPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose Your Edition").font(.title3.bold())
            Text("Match the date, country and catalogue number on your CD.")
                .foregroundStyle(.secondary)
            if model.editionCountdown > 0 {
                Text("Using the recommended edition in \(model.editionCountdown) seconds.")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(model.editions) { edition in
                        Button { model.choose(edition.id) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(edition.title).fontWeight(.semibold)
                                    Text(edition.detail).font(.callout).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if edition.id == model.editions.first?.id {
                                    Text("Recommended").font(.caption.bold()).foregroundStyle(Color.accentColor)
                                }
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.bordered)
                    }
                }
            }.frame(minHeight: 130)
            HStack {
                Button("Identify Later") { model.choose(nil) }
                if model.editionCountdown > 0 {
                    Button("Pause Countdown") { model.cancelEditionCountdown() }
                }
            }
        }.padding(24).frame(maxHeight: .infinity)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Settings").font(.title2.bold())
            GroupBox {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Format", selection: $model.audioFormat) {
                        Text("Apple Lossless (ALAC)").tag("alac")
                        Text("AAC").tag("aac")
                        Text("FLAC").tag("flac")
                        Text("WAV").tag("wav")
                    }
                    if model.audioFormat == "aac" {
                        Picker("Quality", selection: $model.aacBitrate) {
                            ForEach([128, 192, 256, 320], id: \.self) { rate in
                                Text("\(rate) kbps").tag(rate)
                            }
                        }
                        Text("Smaller files using lossy compression.").font(.caption).foregroundStyle(.secondary)
                    }
                    if model.audioFormat == "flac" {
                        Text("FLAC is lossless. Music import is unavailable for this format.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if model.audioFormat == "wav" {
                        Text("Uncompressed audio. Artwork and lyrics in WAV aren't supported by every player.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Add finished albums to Music", isOn: Binding(
                        get: { model.addToMusic && model.audioFormat != "flac" },
                        set: { model.addToMusic = $0 })).disabled(model.audioFormat == "flac")
                    Toggle("Fetch available lyrics", isOn: $model.fetchLyrics)
                    Divider()
                    Text("Archive folder").font(.headline)
                    HStack {
                        Text(model.output.path).font(.caption).textSelection(.enabled)
                        Spacer()
                        Button("Choose…") { model.chooseFolder() }
                    }
                }.padding(12)
            }.disabled(model.running || model.checking)
            Text("In Music settings, set CD insertion to Show CD so only one app controls the drive.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Check Setup") { model.launch("doctor") }.disabled(model.running || model.checking)
                Spacer()
                Button("Done") { model.showSettings = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 460)
        .onChange(of: model.audioFormat) { UserDefaults.standard.set($0, forKey: "format") }
        .onChange(of: model.aacBitrate) { UserDefaults.standard.set($0, forKey: "aacBitrate") }
        .onChange(of: model.addToMusic) { UserDefaults.standard.set($0, forKey: "music") }
        .onChange(of: model.fetchLyrics) { UserDefaults.standard.set($0, forKey: "lyrics") }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Activity").font(.title2.bold())
            ScrollView {
                Text(model.logs.isEmpty ? "No activity this session." : model.logs.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 320)
            HStack { Spacer(); Button("Done") { model.showLog = false }.keyboardShortcut(.defaultAction) }
        }.padding(26).frame(width: 600)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate {
    let model = Ripper()
    var item: NSStatusItem!
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "opticaldisc", accessibilityDescription: "CD Rip")
        item.button?.target = self
        item.button?.action = #selector(toggleWindow)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 790),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "CD Rip"
        window.minSize = NSSize(width: 720, height: 680)
        window.setFrameAutosaveName("CDRipMainWindowV2")
        let toolbar = NSToolbar(identifier: "CDRipToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: ContentView(model: model))
        window.center()
        let menu = NSMenu()
        let root = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Show CD Rip", action: #selector(showWindow), keyEquivalent: "0")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit CD Rip", action: #selector(requestQuit), keyEquivalent: "q")
        root.submenu = appMenu
        menu.addItem(root)
        NSApp.mainMenu = menu
        showWindow()
        DispatchQueue.main.async { self.model.restoreLatestAlbum() }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, NSToolbarItem.Identifier("archive"), NSToolbarItem.Identifier("activity"), NSToolbarItem.Identifier("settings")]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let values: (String, String, Selector)
        switch identifier.rawValue {
        case "archive": values = ("Open Archive", "folder", #selector(openArchive))
        case "activity": values = ("Activity", "list.bullet.rectangle", #selector(showActivity))
        case "settings": values = ("Settings", "gearshape", #selector(showSettings))
        default: return nil
        }
        item.label = values.0
        item.toolTip = values.0
        item.image = NSImage(systemSymbolName: values.1, accessibilityDescription: values.0)
        item.target = self
        item.action = values.2
        return item
    }
    @objc func openArchive() { model.openLibrary() }
    @objc func showActivity() { model.showLog = true }
    @objc func showSettings() { model.showSettings = true }

    @objc func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func toggleWindow() {
        if window.isVisible { window.orderOut(nil) } else { showWindow() }
    }
    @objc func requestQuit() {
        if model.running {
            model.quitWhenDone = true
            model.stop()
        } else { NSApp.terminate(nil) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.running {
            model.quitWhenDone = true
            model.stop()
            return .terminateCancel
        }
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
