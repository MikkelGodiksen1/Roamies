// Voice helper for Roamies (macOS). Watches ⌃⌥, captures the mic and transcribes on-device with
// Apple's SpeechAnalyzer (macOS 26+, works with Siri and Dictation off; SFSpeechRecognizer before that).
// A session never ends while ⌃⌥ is held: it ends on release (push-to-talk), or for hands-free
// (quick tap) on a pause or the next press-and-release. Hold ⌃⌥ = push-to-talk (release sends). Quick tap = hands-free
// (ends on a pause or another tap). JSON lines on stdout; exits when stdin closes.
// Modifier state is read with CGEventSource, which needs no Input Monitoring permission.
// While ⌃⌥ is held, moving the cursor draws on the screen (ink.swift); the marked area goes out with what was said.
// While listening, a small voice-bar pill rides beside the cursor (wave.swift) instead of a transcript bubble.
// With the wake word on, it also listens quietly for "Hey Roamies" and starts a hands-free take on hearing it.
import AVFoundation
import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import Speech

setvbuf(stdout, nil, _IOLBF, 0)

func emit(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj), let line = String(data: data, encoding: .utf8) else { return }
    print(line)
}

/// Whether a click does something that changes what's on screen: a button, link, tab, menu item, pop-up or search
/// field, or a double-click that opens a row or icon in a list. Roles run from the clicked element up to its window.
enum ClickTarget {
    static let acting: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXComboBox",
                                      "AXSearchField", "AXRadioButton", "AXTab", "AXDisclosureTriangle", "AXIncrementor", "AXColorWell",
                                      "AXDockItem", "AXSegmentedControl"]
    // Where climbing stops: a click on the empty part of one of these does nothing, but a double-click in a list opens.
    static let containers: Set<String> = ["AXWebArea", "AXScrollArea", "AXSplitGroup", "AXApplication", "AXLayoutArea", "AXWindow",
                                          "AXList", "AXTable", "AXOutline", "AXBrowser"]
    static let opensOnDouble: Set<String> = ["AXList", "AXTable", "AXOutline", "AXBrowser"]
    static func acts(roles: [String], count: Int) -> Bool {
        for r in roles {
            if acting.contains(r) { return true }
            if containers.contains(r) { return count >= 2 && opensOnDouble.contains(r) }
        }
        return false
    }
    /// The roles under a point and its app (empty when it can't be read); nil for Roamies' own windows.
    static func at(_ p: CGPoint) -> (roles: [String], app: String)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &hit) == .success, var e = hit else { return ([], "") }
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        if pid == getpid() || pid == getppid() { return nil }
        var roles: [String] = []
        for _ in 0 ..< 10 {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v) == .success, let r = v as? String { roles.append(r) }
            var up: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &up) == .success, let u = up, CFGetTypeID(u) == AXUIElementGetTypeID() else { break }
            e = u as! AXUIElement
        }
        return (roles, NSRunningApplication(processIdentifier: pid)?.localizedName ?? "")
    }
}

func log(_ s: String) {
    FileHandle.standardError.write(Data("[voice] \(s)\n".utf8))
}

// Wake lines carry the time, so a missed "Hey Roamies" can be matched to when it was said.
private let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
func wakeLog(_ s: String) { log("wake \(clock.string(from: Date())): \(s)") }

let dryRun = ProcessInfo.processInfo.environment["ROAMIES_VOICE_DRYRUN"] == "1"

// --test-live <wav>: the recording stands in for the room, played in real time to whatever is listening (wake or a
// take), with the wake word on and nothing muted. Runs the real paths end to end; exits 15 s after the recording ends.
enum LiveTest {
    static let url: URL? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--test-live"), i + 1 < a.count else { return nil }
        return URL(fileURLWithPath: a[i + 1])
    }()
    static var sink: ((AVAudioPCMBuffer) -> Void)?
    private static var timer: DispatchSourceTimer?

    static func start() {
        guard let url, let file = try? AVAudioFile(forReading: url),
              let all = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: all)) != nil else { log("test-live: can't read the recording"); exit(2) }
        let fmt = all.format, chunk: AVAudioFrameCount = 1024
        var pos: AVAudioFrameCount = 0, silent = 0
        let t = DispatchSource.makeTimerSource(queue: .global())
        t.schedule(deadline: .now(), repeating: Double(chunk) / fmt.sampleRate)
        t.setEventHandler {
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else { return }
            buf.frameLength = chunk
            for c in 0 ..< Int(fmt.channelCount) {
                let dst = buf.floatChannelData![c]
                for k in 0 ..< Int(chunk) { dst[k] = pos + AVAudioFrameCount(k) < all.frameLength ? all.floatChannelData![c][Int(pos) + k] : 0 }
            }
            if pos < all.frameLength { pos += chunk; if pos >= all.frameLength { log("test-live: recording ended") } }
            else { silent += 1; if Double(silent * Int(chunk)) / fmt.sampleRate > 15 { DispatchQueue.main.async { exit(0) } } }
            DispatchQueue.main.async { sink?(buf) }
        }
        t.resume()
        timer = t
    }
}
func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

// One recognition session. Callbacks always arrive on the main queue.
protocol Recognizer: AnyObject {
    func append(_ buffer: AVAudioPCMBuffer)
    func end()
    func cancel()
}
struct RecognizerCallbacks {
    let onText: (String) -> Void
    let onDone: () -> Void
    let onError: (Error) -> Void
}

// Locale.current is limited to the bundle's localizations (none ship), so it is always English:
// follow the user's own language list instead, which also honours a per-app language in System Settings.
func speechLocaleCandidates() -> [Locale] {
    Locale.preferredLanguages.map { Locale(identifier: $0) } + [Locale.current, Locale(identifier: "en-US")]
}

// The older recogniser wants an exact supported locale: take the first of the user's languages it has,
// in that language's main region when the user's region isn't offered (en-BR → en-US).
func legacySpeechLocale() -> Locale? {
    let supported = SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
    for want in speechLocaleCandidates() {
        if let hit = supported.first(where: { speechKey($0.identifier) == speechKey(want.identifier) }) { return hit }
        let lang = speechKey(want.identifier).split(separator: "_").first.map(String.init) ?? ""
        let same = supported.filter { speechKey($0.identifier).split(separator: "_").first.map(String.init) == lang }
        if same.isEmpty { continue }
        if #available(macOS 13, *), let region = Locale.Language(identifier: lang).maximalIdentifier.split(separator: "-").last,
           let main = same.first(where: { speechKey($0.identifier) == "\(lang)_\(region.lowercased())" }) { return main }
        return same.first
    }
    return nil
}

// Compares locale ids loosely: "ar-SA", "ar_sa" and "AR-sa" are the same.
func speechKey(_ id: String) -> String { id.replacingOccurrences(of: "-", with: "_").lowercased() }

// The speech models to try, in order: each language once, and English last for the automatic choice, so a language
// Apple lists but won't install (Danish, #227) falls through to one it will instead of failing every take.
func speechFallbacks(_ ids: [String], automatic: Bool) -> [String] {
    var seen = Set<String>(), out: [String] = []
    for id in ids + (automatic || ids.isEmpty ? ["en_US"] : []) where seen.insert(speechKey(id)).inserted { out.append(id) }
    return out
}

// The older recogniser's locale for an explicit speech language such as "ar-SA": the same id, else the first
// offered locale in that language (ar → ar_SA or whichever Apple lists first). nil when none is offered.
func legacyLocale(for id: String) -> Locale? {
    let supported = SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
    let want = speechKey(id)
    if let hit = supported.first(where: { speechKey($0.identifier) == want }) { return hit }
    let lang = want.split(separator: "_").first.map(String.init) ?? ""
    return supported.first(where: { speechKey($0.identifier).split(separator: "_").first.map(String.init) == lang })
}

// macOS 26+: SpeechAnalyzer + SpeechTranscriber. Model assets are shared system-wide and
// downloaded on first use; the locale and audio format are resolved once and reused.
@available(macOS 26, *)
final class AnalyzerRecognizer: Recognizer {
    // One prepared task per locale (nil: the user's own languages, as before).
    private static var prepared: [String: Task<(Locale, AVAudioFormat?), Error>] = [:]
    static func prepare(locale given: Locale? = nil) -> Task<(Locale, AVAudioFormat?), Error> {
        let cacheKey = given?.identifier ?? ""
        if let p = prepared[cacheKey] { return p }
        let t = Task { () throws -> (Locale, AVAudioFormat?) in
            var found: [String] = []
            for want in given.map({ [$0] }) ?? speechLocaleCandidates() {
                if let l = await SpeechTranscriber.supportedLocale(equivalentTo: want) { found.append(l.identifier) }
            }
            var lastError: Error?
            for id in speechFallbacks(found, automatic: given == nil) {
                let resolved = Locale(identifier: id)
                let probe = SpeechTranscriber(locale: resolved, preset: .progressiveTranscription)
                do {
                    if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                        log("downloading speech model for \(resolved.identifier)")
                        try await req.downloadAndInstall()
                    }
                } catch {
                    log("speech model for \(resolved.identifier) unavailable: \(error.localizedDescription)")
                    lastError = error
                    continue
                }
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe])
                log("speech analyzer ready: \(resolved.identifier) \(format.map { "\($0.sampleRate)Hz" } ?? "native")")
                return (resolved, format)
            }
            throw lastError ?? CancellationError()
        }
        prepared[cacheKey] = t
        return t
    }

    private let raw: AsyncStream<AVAudioPCMBuffer>.Continuation
    private var work: Task<Void, Never>?
    private var finalized = "", volatile = ""

    init(_ cb: RecognizerCallbacks, locale: Locale? = nil) {
        let (stream, cont) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        raw = cont
        let wanted = locale
        work = Task { [weak self] in
            var analyzer: SpeechAnalyzer?, reader: Task<Void, Error>?
            do {
                let (locale, format) = try await Self.prepare(locale: wanted).value
                let tr = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
                let a = SpeechAnalyzer(modules: [tr])
                analyzer = a
                // Lean toward the app's names, as contextualStrings does for the older recogniser ("Hey Roamies").
                let context = AnalysisContext()
                context.contextualStrings[.general] = WakeWord.hints
                try? await a.setContext(context)
                var converter: AVAudioConverter?
                let inputs = AsyncStream<AnalyzerInput> { out in
                    Task {
                        for await buf in stream {
                            if let format, buf.format != format {
                                if converter == nil || converter?.inputFormat != buf.format { converter = AVAudioConverter(from: buf.format, to: format) }
                                if let c = converter, let conv = Self.convert(buf, with: c, to: format) { out.yield(AnalyzerInput(buffer: conv)) }
                            } else {
                                out.yield(AnalyzerInput(buffer: buf))
                            }
                        }
                        out.finish()
                    }
                }
                try await a.start(inputSequence: inputs)
                reader = Task {
                    for try await r in tr.results {
                        let text = String(r.text.characters)
                        guard let self else { return }
                        if r.isFinal { self.finalized = Self.join(self.finalized, text); self.volatile = "" } else { self.volatile = text }
                        let shown = Self.join(self.finalized, self.volatile).trimmingCharacters(in: .whitespaces)
                        DispatchQueue.main.async { cb.onText(shown) }
                    }
                }
                // Hold until the user stops talking (end()), then flush what's left.
                await self?.waitForEnd()
                // Cancelled (Esc, or the wake recogniser's refresh): stop now, so this analyzer is let go at once and
                // can't hold up the next one.
                if Task.isCancelled { reader?.cancel(); await a.cancelAndFinishNow(); return }
                try await a.finalizeAndFinishThroughEndOfInput()
                try await reader?.value
                DispatchQueue.main.async { cb.onDone() }
            } catch is CancellationError {
                reader?.cancel(); await analyzer?.cancelAndFinishNow()
            } catch {
                reader?.cancel(); await analyzer?.cancelAndFinishNow()
                DispatchQueue.main.async { cb.onError(error) }
            }
        }
    }

    private var ended = false, endWaiters: [CheckedContinuation<Void, Never>] = []
    private func waitForEnd() async {
        await withCheckedContinuation { c in
            DispatchQueue.main.async { if self.ended { c.resume() } else { self.endWaiters.append(c) } }
        }
    }

    private static func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a.hasSuffix(" ") || b.hasPrefix(" ") ? a + b : a + " " + b
    }

    private static func convert(_ buf: AVAudioPCMBuffer, with c: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let cap = AVAudioFrameCount(Double(buf.frameLength) * format.sampleRate / buf.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        c.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        return err == nil && out.frameLength > 0 ? out : nil
    }

    func append(_ buffer: AVAudioPCMBuffer) { raw.yield(buffer) }
    func end() {
        raw.finish()
        DispatchQueue.main.async { self.ended = true; self.endWaiters.forEach { $0.resume() }; self.endWaiters = [] }
    }
    func cancel() {
        raw.finish()
        work?.cancel()
        DispatchQueue.main.async { self.ended = true; self.endWaiters.forEach { $0.resume() }; self.endWaiters = [] }
    }
}

// Before macOS 26: SFSpeechRecognizer. Needs Siri or Dictation turned on in System Settings.
final class LegacyRecognizer: Recognizer {
    private let req = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?

    /// onDeviceOnly: nil rather than sending audio to Apple's servers (wake listening, which hears everything).
    /// locale: the explicit speech language's locale; nil keeps the automatic choice (the user's own languages).
    init?(_ cb: RecognizerCallbacks, onDeviceOnly: Bool = false, locale: Locale? = nil) {
        let explicit = locale.flatMap { SFSpeechRecognizer(locale: $0) }
        guard let rec = explicit ?? legacySpeechLocale().flatMap({ SFSpeechRecognizer(locale: $0) }) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")), rec.isAvailable else { return nil }
        if onDeviceOnly && !rec.supportsOnDeviceRecognition { return nil }
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        if #available(macOS 13, *) { req.addsPunctuation = true }
        req.taskHint = .dictation
        req.contextualStrings = WakeWord.hints
        task = rec.recognitionTask(with: req) { result, error in
            DispatchQueue.main.async {
                if let result {
                    cb.onText(result.bestTranscription.formattedString)
                    if result.isFinal { cb.onDone() }
                }
                if let error { cb.onError(error) }
            }
        }
    }
    func append(_ buffer: AVAudioPCMBuffer) { req.append(buffer) }
    func end() { req.endAudio() }
    func cancel() { task?.cancel(); task = nil }
}

// The user's own Groq key ({"cmd":"groq_key"}). Never logged or sent anywhere but Groq.
struct GroqError: LocalizedError {
    let code: String, detail: String
    var errorDescription: String? { detail }
}

enum Groq {
    static var key: String?
    static var url = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!

    /// Each way a request can fail gets its own error code, so the app can say which (no net, busy, Groq down, slow).
    static func errorCode(status: Int, urlError: Int?) -> String {
        if let e = urlError {
            if e == NSURLErrorTimedOut { return "groq_timeout" }
            if [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed, NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed].contains(e) { return "groq_offline" }
            return "groq_failed"
        }
        if status == 401 || status == 403 { return "groq_key_invalid" }
        if status == 429 { return "groq_rate_limited" }
        if status >= 500 { return "groq_server" }
        return "groq_failed"
    }

    /// Whether takes in this speech language go to Groq: Danish, which Apple won't install (#227), chosen or automatic.
    static func wanted(_ lang: String, preferred: [String]) -> Bool {
        let id = lang == "auto" ? preferred.first ?? "" : lang
        return speechKey(id).split(separator: "_").first == "da"
    }

    // Whisper invents these on silence or noise (subtitle credits, outros), as in glasses-relay/stt.ts.
    private static let hallucinations: [NSRegularExpression] = [
        #"^\s*(danske\s+)?(under)?tekster\s+(af|ved)\b[^.!?]*[.!?]?\s*$"#,
        #"^\s*tak\s+fordi\s+(du|i)\s+(så|lyttede|kiggede)\s+med\b[^.!?]*[.!?]?\s*$"#,
        #"^\s*(subtitles|captions)\s+by\b[^.!?]*[.!?]?\s*$"#,
        #"^\s*thanks?\s+(you\s+)?for\s+watching\b[^.!?]*[.!?]?\s*$"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    static func isHallucination(_ text: String) -> Bool {
        hallucinations.contains { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    }

    /// 16 kHz mono s16le with enough speech in it: 20 ms frames at RMS 300 (about -40 dBFS) or more, adding up to 250 ms.
    static func hasSpeech(_ pcm: [Int16], speechRms: Double = 300, minMs: Int = 250) -> Bool {
        let frame = 320
        var loud = 0, off = 0
        while off + frame <= pcm.count {
            var sum = 0.0
            for i in off ..< off + frame { let v = Double(pcm[i]); sum += v * v }
            if (sum / Double(frame)).squareRoot() >= speechRms { loud += 1 }
            off += frame
        }
        return loud * 20 >= minMs
    }

    static func wav(_ pcm: [Int16], sampleRate: UInt32 = 16000) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataLen = UInt32(pcm.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataLen); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataLen)
        pcm.forEach { u16(UInt16(bitPattern: $0)) }
        return d
    }

    static func multipart(_ wav: Data, language: String, boundary: String) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n".utf8))
        field("model", "whisper-large-v3")
        field("language", language)
        field("response_format", "json")
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }
}

// Danish: the take is recorded (16 kHz mono) and sent to Groq's Whisper when it ends. No words until then.
final class GroqRecognizer: Recognizer {
    static let timeout = 20.0
    private static let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private let cb: RecognizerCallbacks, key: String, language: String
    private let lock = NSLock()
    private var pcm: [Int16] = [], converter: AVAudioConverter?, done = false
    private var task: URLSessionDataTask?

    init(_ cb: RecognizerCallbacks, key: String, language: String = "da") {
        self.cb = cb; self.key = key; self.language = language
    }

    // Runs on the audio thread.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !done, buffer.frameLength > 0 else { return }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.target)
            converter?.downmix = true
        }
        guard let c = converter else { return }
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: cap) else { return }
        var fed = false, err: NSError?
        c.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard err == nil, let p = out.int16ChannelData?[0] else { return }
        pcm.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
    }

    func end() {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let audio = pcm
        lock.unlock()
        let cb = cb
        guard Groq.hasSpeech(audio) else {
            log("groq: no speech in \(String(format: "%.1f", Double(audio.count) / 16000)) s, not sent")
            DispatchQueue.main.async { cb.onDone() }
            return
        }
        let boundary = "roamies-\(UUID().uuidString)"
        var req = URLRequest(url: Groq.url, timeoutInterval: Self.timeout)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = Groq.multipart(Groq.wav(audio), language: language, boundary: boundary)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = Self.timeout; cfg.timeoutIntervalForResource = Self.timeout
        let started = uptime()
        let t = URLSession(configuration: cfg).dataTask(with: req) { [weak self] data, resp, error in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var text = "", failure: GroqError?
            if let error {
                failure = GroqError(code: Groq.errorCode(status: 0, urlError: (error as NSError).domain == NSURLErrorDomain ? (error as NSError).code : -1), detail: error.localizedDescription)
            } else if status == 200, let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                text = (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if Groq.isHallucination(text) { log("groq: dropped a Whisper filler line"); text = "" }
            } else {
                let body = data.flatMap { String(data: $0, encoding: .utf8) }.map { String($0.prefix(200)) } ?? ""
                failure = GroqError(code: Groq.errorCode(status: status, urlError: nil), detail: "Groq HTTP \(status): \(body)")
            }
            log("groq: \(failure.map { "failed (\($0.code))" } ?? "\(text.count) chars") in \(String(format: "%.1f", uptime() - started)) s")
            DispatchQueue.main.async {
                guard let self, self.task != nil else { return } // cancelled
                self.task = nil
                if let failure { cb.onError(failure); return }
                if !text.isEmpty { cb.onText(text) }
                cb.onDone()
            }
        }
        DispatchQueue.main.async { self.task = t; t.resume() }
    }

    func cancel() {
        lock.lock(); done = true; pcm = []; lock.unlock()
        DispatchQueue.main.async { self.task?.cancel(); self.task = nil }
    }
}

// Mutes the default output while you talk so music or videos don't drown you out (or end up in the
// transcript), then puts it back. Only ever un-mutes what it muted itself.
enum OutputMute {
    private static var device: AudioDeviceID?
    static var enabled = true

    private static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func defaultOutput() -> AudioDeviceID? {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr && id != 0 ? id : nil
    }
    private static func muted(_ dev: AudioDeviceID) -> Bool? {
        var a = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(dev, &a) else { return nil }
        var v = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr ? v != 0 : nil
    }
    private static func set(_ dev: AudioDeviceID, _ on: Bool) -> Bool {
        var a = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var v: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
    }

    static func begin() {
        guard enabled, device == nil, let dev = defaultOutput(), muted(dev) == false else { return }
        if set(dev, true) { device = dev; log("output muted while listening") }
    }
    /// Unmute for a moment (a cue that must be heard while listening), then mute again if still listening.
    static func lift(for seconds: Double) {
        guard let dev = device, set(dev, false) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if device == dev, muted(dev) == false { _ = set(dev, true) }
        }
    }
    static func end() {
        guard let dev = device else { return }
        device = nil
        // Unmute only if it's still muted: the user may have unmuted by hand meanwhile.
        if muted(dev) == true, set(dev, false) { log("output restored") }
    }
}

// Where the mic's buffers go: swapped on the main thread while the audio thread feeds it, so wake listening can
// start a fresh recogniser without reopening the mic.
final class Feed {
    private let lock = NSLock()
    private var target: Recognizer?
    func set(_ r: Recognizer?) { lock.lock(); target = r; lock.unlock() }
    func append(_ buffer: AVAudioPCMBuffer) { lock.lock(); let t = target; lock.unlock(); t?.append(buffer) }
}

// Wake listening keeps the mic open. On a Bluetooth headset that drops it (AirPods too) to call-quality sound for as
// long as it's on, so it listens on the built-in mic instead. A mic picked in the panel is used for everything.
enum InputDevice {
    private static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func defaultInput() -> AudioDeviceID? {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = addr(kAudioHardwarePropertyDefaultInputDevice)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr && id != 0 ? id : nil
    }
    private static func transport(_ dev: AudioDeviceID) -> UInt32? {
        var v = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        var a = addr(kAudioDevicePropertyTransportType)
        return AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr ? v : nil
    }
    private static func hasInput(_ dev: AudioDeviceID) -> Bool {
        var size = UInt32(0)
        var a = addr(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        return AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr && size > 0
    }
    private static func all() -> [AudioDeviceID] {
        var size = UInt32(0)
        var a = addr(kAudioHardwarePropertyDevices)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr ? ids : []
    }
    private static func text(_ dev: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
        var v: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var a = addr(sel)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr, let s = v?.takeRetainedValue() else { return nil }
        return s as String
    }
    /// The mic picked in the panel, by its UID (the same across replugs); nil is automatic.
    static var chosen: String?
    /// The picked mic while it's plugged in; nil means automatic.
    static func picked() -> AudioDeviceID? {
        guard let uid = chosen else { return nil }
        return all().first { hasInput($0) && text($0, kAudioDevicePropertyDeviceUID) == uid }
    }
    /// Wake listening's mic: the picked one, else the built-in one while the default is Bluetooth; nil is the default.
    static func forListening() -> AudioDeviceID? { picked() ?? forWake() }
    /// {"type":"mics"} for the panel's picker: every input [{id: UID, name}], the default's UID, and what automatic uses.
    static func list() -> [String: Any] {
        let mics = all().filter(hasInput).compactMap { d -> [String: String]? in
            guard let uid = text(d, kAudioDevicePropertyDeviceUID) else { return nil }
            return ["id": uid, "name": text(d, kAudioObjectPropertyName) ?? uid]
        }
        let uid = { (d: AudioDeviceID?) in d.flatMap { text($0, kAudioDevicePropertyDeviceUID) } ?? "" }
        return ["type": "mics", "list": mics, "default": uid(defaultInput()), "auto": uid(forWake() ?? defaultInput()), "chosen": chosen ?? ""]
    }
    /// The built-in mic when the default input is Bluetooth; nil means use the default.
    static func forWake() -> AudioDeviceID? {
        guard let dev = defaultInput(), let t = transport(dev), t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE else { return nil }
        return all().first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasInput($0) }
    }
    /// The default input as this process sees it now, if it's a live mic.
    static func current() -> AudioDeviceID? { defaultInput().flatMap { hasInput($0) ? $0 : nil } }
    static func builtIn() -> AudioDeviceID? { all().first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasInput($0) } }
    /// The mics a take tries, in order. AVAudioEngine's input unit is shared by the whole process, and once it's stuck
    /// on a mic that went away (an iPhone's Continuity mic dropping out) every new engine fails on it until a restart;
    /// naming a live mic unsticks it. Automatic tries the system's choice, then the default by name, then the built-in.
    static func tries(picked: AudioDeviceID?, current: AudioDeviceID?, builtIn: AudioDeviceID?) -> [AudioDeviceID?] {
        if picked != nil { return [picked] }
        var out: [AudioDeviceID?] = [nil]
        for d in [current, builtIn] { if let d, !out.contains(d) { out.append(d) } }
        return out
    }
    static func use(_ dev: AudioDeviceID, on input: AVAudioInputNode) -> Bool {
        guard let unit = input.audioUnit else { return false }
        var id = dev
        return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
    }
}

// Some mics (many USB, headset and webcam ones) deliver speech near -50 dBFS, too faint for Speech to make
// out words. Boost quiet speech toward ordinary level, at most +20 dB; normal and loud mics pass through as is.
// Only sounds well above the room's noise count as speech, so silence alone never raises the boost.
final class AutoGain {
    static let target: Float = 0.05 // about -26 dBFS RMS, ordinary speech
    static let maxGain: Float = 10
    private(set) var gain: Float = 1
    private var noise: Float = 0, speech: Float = 0

    /// Feed one buffer's RMS (before boosting); returns the boost for it.
    func next(_ rms: Float) -> Float {
        noise = noise == 0 ? max(rms, 1e-5) : rms < noise ? max(rms, 1e-5) : noise * 1.002
        if rms > noise * 3 && rms > 1e-4 { speech = max(speech, rms) } else { speech *= 0.998 }
        let want = speech > 0 ? min(Self.maxGain, max(1, Self.target / speech)) : 1
        // Down at once so a louder voice never clips; up gradually (about 0.5 s from 1x to 10x).
        gain = want < gain ? want : min(want, gain * 1.1)
        return gain
    }

    /// Boosts the buffer in place, ramping from the previous boost to avoid clicks.
    func apply(_ buffer: AVAudioPCMBuffer, rms: Float) {
        let from = gain, to = next(rms)
        guard let ch = buffer.floatChannelData, from != 1 || to != 1 else { return }
        let n = Int(buffer.frameLength), step = (to - from) / Float(max(n, 1))
        for c in 0 ..< Int(buffer.format.channelCount) {
            let x = ch[c]
            for i in 0 ..< n { x[i] = min(1, max(-1, x[i] * (from + step * Float(i + 1)))) }
        }
    }
}

// The wake phrase, "Hey Roamies": a greeting, then the name, at the start of something said (the text's start or
// after a sentence end). Near-misses the recogniser really writes count too ("Romies", "Roamie's", "Roomies").
// The name can be the user's own ("Hey Jarvis"); the greeting stays, so the name alone in a sentence never wakes it.
enum WakeWord {
    static let greetings: Set<String> = ["hey", "hi", "hay", "heya", "hiya"]
    static let defaultNames = ["roamies", "roamie"]
    // Set and read on the main thread.
    private(set) static var names = defaultNames
    /// The chosen name as a word for the recogniser's hints ("Jarvis"); nil for Roamies.
    private(set) static var custom: String?
    static var hints: [String] { ["Roamies", "Roamie", "JARVIS"] + (custom.map { [$0] } ?? []) }

    /// Sets the name after the greeting; nil, "" or Roamies goes back to Roamies. Letters only, 4 to 20 of them;
    /// anything else is refused (returns false) and the name stays as it was.
    @discardableResult static func setName(_ raw: String?) -> Bool {
        let w = (raw ?? "").lowercased().filter { $0.isLetter }
        if w.isEmpty || defaultNames.contains(w) { names = defaultNames; custom = nil; return true }
        guard w.count >= 4, w.count <= 20 else { return false }
        names = [w]
        custom = w.prefix(1).uppercased() + w.dropFirst()
        return true
    }

    /// Whether a heard word (within the allowed edits) is shaped like the name. Roamies keeps its own tuned rule.
    static func plausible(_ heard: String) -> Bool {
        guard custom != nil, let n = names.first else { return heard.hasPrefix("r") && heard.contains("m") && heard.count >= 5 }
        return heard.first == n.first && heard.count >= n.count - 1
    }

    /// Edits allowed for the next word, and one fewer for two words joined ("Roam ies"). A short name of the user's own
    /// must be heard exactly ("Nova" mustn't take "Nora"); 6 or 7 letters allow one edit, longer ones two.
    static var allowedEdits: Int {
        guard custom != nil else { return 2 }
        let n = names.first?.count ?? 0
        return n >= 8 ? 2 : n >= 6 ? 1 : 0
    }

    /// What was said after the phrase ("" if nothing yet), or nil when the phrase isn't there.
    static func match(_ text: String) -> String? { scan(text).rest }

    /// What follows the first n words of the text: the wake phrase as first heard, once a later reading of it no
    /// longer matches ("Hey Romies" revised to "Hey Romy is"), so it still isn't sent as part of the request.
    static func dropping(_ n: Int, from text: String) -> String {
        let words = tokens(text)
        guard n > 0 else { return text }
        guard words.count > n else { return "" }
        return String(text[words[n].range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The match, plus the closest name's edit distance after a greeting (nil if no greeting), and when there's no match
    /// but it looks like a try, why it missed (for the log: never the words themselves).
    static func scan(_ text: String) -> (rest: String?, distance: Int?, miss: String?) {
        let words = tokens(text)
        var closest: Int?, late = false
        for (i, w) in words.enumerated() where greetings.contains(w.word) && i + 1 < words.count {
            let before = text[(i == 0 ? text.startIndex : words[i - 1].range.upperBound) ..< w.range.lowerBound]
            // Up to two stray words may come first ("um", "okay", a cough heard as "the"); live text rarely has a full stop.
            let atStart = i <= 2 || before.contains(where: { ".?!".contains($0) })
            // Only spaces or a comma between greeting and name ("Hey, Roamies").
            guard text[w.range.upperBound ..< words[i + 1].range.lowerBound].allSatisfy({ $0 == " " || $0 == "," }) else { continue }
            var candidates = [(words[i + 1].word, words[i + 1].range.upperBound, allowedEdits)]
            // Split in two ("Roam ies"): joined, it must be a closer match.
            if i + 2 < words.count { candidates.append((words[i + 1].word + words[i + 2].word, words[i + 2].range.upperBound, allowedEdits - 1)) }
            for (name, end, allowed) in candidates {
                let d = distance(name)
                closest = min(closest ?? d, d)
                if d <= allowed && plausible(name) {
                    guard atStart else { late = true; continue }
                    let rest = text[end...].drop(while: { !$0.isLetter && !$0.isNumber })
                    return (String(rest).trimmingCharacters(in: .whitespacesAndNewlines), d, nil)
                }
            }
        }
        if late { return (nil, closest, "the phrase came after other words") }
        if let c = closest, c <= 4 { return (nil, closest, "a greeting, then a name \(c) letters off") }
        let initial = names.first?.first ?? "r"
        if words.contains(where: { $0.word.first == initial && distance($0.word) <= 2 }) { return (nil, closest, "the name without a greeting") }
        return (nil, closest, nil)
    }

    /// Lowercased words without apostrophes ("Roamie's" -> "roamies"), with where each sits in the text.
    static func tokens(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        var out: [(word: String, range: Range<String.Index>)] = []
        var start: String.Index?
        var i = text.startIndex
        while true {
            let c: Character? = i == text.endIndex ? nil : text[i]
            let inWord = c.map { $0.isLetter || $0.isNumber || (($0 == "'" || $0 == "\u{2019}") && start != nil) } ?? false
            if inWord { if start == nil { start = i } }
            else if let s = start {
                let w = text[s ..< i].lowercased().filter { $0 != "'" && $0 != "\u{2019}" }
                if !w.isEmpty { out.append((w, s ..< i)) }
                start = nil
            }
            if c == nil { break }
            i = text.index(after: i)
        }
        return out
    }

    static func distance(_ word: String) -> Int { names.map { edits(word, $0) }.min() ?? Int.max }

    static func edits(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var prev = Array(0 ... b.count), cur = prev
        for i in 1 ... a.count {
            cur[0] = i
            for j in 1 ... b.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)) }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}

final class Voice {
    // wake: listening quietly for "Hey Roamies" (no pill, nothing muted); hearing it turns into a hands-free take.
    enum Phase { case idle, wake, armed, holding, handsFree, finishing }

    private var phase = Phase.idle
    // How long a hands-free take waits for words before giving up (auto-listen's setting; 8 s otherwise).
    private var nothingWait = 8.0
    private var chordAt = 0.0, listenAt = 0.0, heardAt = 0.0, voiceAt = 0.0, levelAt = 0.0, releasedAt: Double?
    // When talking ended and what finished the words (the recogniser, its 2.5 s cap): sent with them, for timing.
    private var finishedAt = 0.0, endedVia = ""
    private var blocked = false, prevChord = false, authorizing = false, reportEmpty = false, failed = false
    // The keys already reading down when the chord went down: they can't be part of its shortcut (isShortcut).
    private var heldAtArm = Set<CGKeyCode>()
    private var engine: AVAudioEngine?
    // Kept across sessions (same mic, usually), so later takes start at the right boost.
    private let autoGain = AutoGain()
    private var rec: Recognizer?
    private var best = ""
    private var finishTimer: Timer?
    private let feed = Feed()
    private var configObserver: NSObjectProtocol?
    // Wake word: on in settings; held off while Roamies answers and speaks; resting just after a take.
    private var wakeOn = false
    var wakeHold = false {
        didSet { if wakeOn && wakeHold != oldValue { wakeLog(wakeHold ? "paused while Roamies answers" : "resumed") } }
    }
    private var wakeLoud = 0.0, wakeLevelAt = 0.0 // seconds loud enough to be speech in this wake window
    private var wakeCooldownUntil = 0.0, wakeRetryAt = 0.0, wakeAt = 0.0
    private var wakeStartedAt = 0.0, wakeDrops = 0 // wake listening that keeps stopping soon after it starts (backOffWake)
    private var engineRestarted = false // this engine was restarted once after a device change
    // The mic the open engine listens on (nil: the default input). With the wake word on, the engine stays open between
    // takes: closing and reopening it reconfigures the audio devices, which briefly drops what's playing.
    private var engineDevice: AudioDeviceID?
    private var wakeText = "", woke = false, wakeMiss: String?
    private var wakeWords = 0 // how many words the wake phrase took, in the take it started
    private var useAnalyzer: Bool { if #available(macOS 26, *) { return SpeechTranscriber.isAvailable } else { return false } }

    // The speech language for takes: "auto" follows the Mac's language list; otherwise a locale id such as "ar-SA" ({"cmd":"lang"}).
    var speechLang = "auto"
    // Whether SpeechAnalyzer has speechLang (macOS 26+); nil until checked. Only read while speechLang is explicit.
    private var langOnAnalyzer: Bool?

    /// Which recogniser a take uses. Wake listening always takes the automatic choice, as before. An explicit speech
    /// language goes to SpeechAnalyzer when it has it, else to SFSpeechRecognizer with that exact locale. The automatic
    /// choice has a nil locale, which keeps each recogniser's own default.
    /// Danish (chosen, or automatic on a Mac whose first language is Danish) goes to Groq instead; wake listening never does.
    func takeEngine() -> (analyzer: Bool, locale: Locale?, groq: Bool) {
        let automatic = (analyzer: useAnalyzer, locale: nil as Locale?, groq: false)
        guard phase != .wake else { return automatic }
        if groqLang { return (false, nil, true) }
        guard speechLang != "auto" else { return automatic }
        if langOnAnalyzer == true { return (true, Locale(identifier: speechLang), false) }
        if langOnAnalyzer == false, let loc = legacyLocale(for: speechLang) { return (false, loc, false) }
        return automatic
    }
    private var groqLang: Bool { Groq.wanted(speechLang, preferred: Locale.preferredLanguages) }
    // This take records for Groq: no words come back until it ends, so hands-free ends on the mic level.
    private var groqTake = false
    // Seconds loud enough to be speech in this take: a click or a cough alone mustn't end a Groq take.
    private var takeLoud = 0.0, takeLevelAt = 0.0, takeVoiceAt = 0.0
    // The take's noise floor (boosted level): drops at once, creeps up slowly, so steady room sound isn't speech.
    private var takeFloor = 1.0

    /// {"cmd":"lang"}: sets the speech language ("auto" or "" = the Mac's own languages) and tells the app which engine has it.
    func setSpeechLang(_ id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        speechLang = trimmed.isEmpty ? "auto" : trimmed
        langOnAnalyzer = nil
        let asked = speechLang
        guard asked != "auto", !groqLang else { return resolveLang() }
        if #available(macOS 26, *), SpeechTranscriber.isAvailable {
            let want = Locale(identifier: asked)
            Task {
                let ok = await SpeechTranscriber.supportedLocale(equivalentTo: want) != nil
                DispatchQueue.main.async {
                    guard self.speechLang == asked else { return } // changed again while this was checked
                    self.langOnAnalyzer = ok
                    if ok { _ = AnalyzerRecognizer.prepare(locale: want) } // fetch the model now, not on the first take
                    self.resolveLang()
                }
            }
        } else {
            langOnAnalyzer = false
            resolveLang()
        }
    }

    /// The Groq key came or went: tell the app again, when Danish is in use.
    func langChanged() { if groqLang { resolveLang() } }

    // Logs and tells the app which engine the current speech language uses, and whether that engine sends audio to Apple.
    private func resolveLang() {
        let id = speechLang
        var engine = "none"
        var locale: Locale?
        if groqLang {
            engine = "groq"
        } else if id == "auto" {
            engine = useAnalyzer ? "analyzer" : "sfspeech"
        } else if langOnAnalyzer == true {
            engine = "analyzer"
        } else if let loc = legacyLocale(for: id) {
            engine = "sfspeech"
            locale = loc
        } else {
            log("speech language \(id) isn't offered by either recogniser; using automatic")
        }
        var online = engine == "groq"
        if engine == "sfspeech" {
            let rec = SFSpeechRecognizer(locale: locale ?? legacySpeechLocale() ?? Locale(identifier: "en-US"))
            online = rec?.supportsOnDeviceRecognition != true
        }
        log("speech language \(id): \(engine)")
        emit(["type": "lang", "id": id, "engine": engine, "online": online, "groqKey": Groq.key != nil])
    }

    init() {
        // Resolve the locale and fetch the model up front so the first ⌃⌥ is instant.
        if #available(macOS 26, *), SpeechTranscriber.isAvailable { _ = AnalyzerRecognizer.prepare() }
    }

    // The talk chord: any two of ⌃ ⌥ ⌘ ⇧ (default ⌃⌥). Set with --chord or {"cmd":"chord"}.
    private static let allMods: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
    private var chordMask: CGEventFlags = [.maskControl, .maskAlternate]
    static func mask(_ names: [String]) -> CGEventFlags? {
        var m: CGEventFlags = []
        for n in names {
            switch n.lowercased() {
            case "control", "ctrl": m.insert(.maskControl)
            case "option", "alt": m.insert(.maskAlternate)
            case "command", "cmd": m.insert(.maskCommand)
            case "shift": m.insert(.maskShift)
            default: return nil
            }
        }
        return names.count == 2 && m.rawValue.nonzeroBitCount == 2 ? m : nil
    }
    func setChord(_ names: [String]) {
        guard let m = Self.mask(names) else { return log("ignored chord \(names)") }
        if phase == .wake { stopWake() } else if phase != .idle { cancel() }
        chordMask = m; blocked = true
        log("talk chord: \(names.joined(separator: "+"))")
    }

    private static let modifierKeys: Set<CGKeyCode> = [0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F]
    private static let tapLimit = 0.25
    // A release must last this long to count, so one glitchy frame of key state can't end a session.
    private static let releaseDebounce = 0.09
    private static let pauseEnds = 1.5
    private static let wordsEnd = 2.5 // hands-free: no new words for this long ends it, even with background sound
    private static let maxSession = 60.0
    private static let groqSpeech = 0.3 // hands-free Groq take: this much speech before a pause can end it
    /// A Groq take's speech: loud enough, and clearly above the room's own sound.
    static func isSpeech(_ level: Double, floor: Double) -> Bool { level > max(0.2, floor + 0.15) }
    private static let wakeRecycle = 30.0 // a fresh wake recogniser this often, so memory stays bounded
    private static let wakePause = 1.2 // words stopped this long without the phrase: start fresh for the next thing said
    private static let wakeCooldown = 2.0

    var engineName: String { useAnalyzer ? "speechanalyzer" : "sfspeech" }

    // ---------- hotkey ----------

    private func keysDown() -> Set<CGKeyCode> {
        Set((CGKeyCode(0) ..< 0x80).filter { !Self.modifierKeys.contains($0) && CGEventSource.keyState(.combinedSessionState, key: $0) })
    }

    /// At the chord's first moment: an extra ⇧ or ⌘, or a key pressed since the chord went down, makes it a shortcut
    /// (⌃⌥S), not a talk. A key that already read as down then doesn't count: macOS can report a key as held that
    /// isn't (seen: one key code reading down at almost every press, which a real press of it didn't clear), and that
    /// turned nearly every talk into a "shortcut".
    static func isShortcut(extra: Bool, heldAtArm: Set<CGKeyCode>, now: Set<CGKeyCode>) -> Bool {
        extra || !now.subtracting(heldAtArm).isEmpty
    }

    let ink = Ink()
    let wave = Wave()
    let buddy = Buddy()
    // ⌘ alone (no other modifier, no key): the sidekick stands still so the cursor can reach its bubble (buddy.swift).
    // Keys already reading down when ⌘ went down don't count (macOS can report one held that isn't; see isShortcut).
    private var prevCmd = false, prevCmdOnly = false, heldAtCmd = Set<CGKeyCode>()
    static func cmdAlone(_ f: CGEventFlags, heldAtCmd: Set<CGKeyCode>, keys: Set<CGKeyCode>) -> Bool {
        f == .maskCommand && !isShortcut(extra: false, heldAtArm: heldAtCmd, now: keys)
    }

    // ---------- clicks under a drawing ----------
    // Only while the sidekick has a drawing on a window (it says so): each click on another app is reported, with
    // whether it's on something that does something, so the drawing goes with the screen it was about. A global
    // monitor, not the button state, so a tap-to-click (shorter than a frame) isn't missed.
    private var clickMonitor: Any?
    private let clickQueue = DispatchQueue(label: "roamies.voice.clicks")
    var watchClicks = false {
        didSet {
            guard watchClicks != oldValue else { return }
            if watchClicks { clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] e in self?.clicked(count: e.clickCount) } }
            else if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        }
    }
    private func clicked(count: Int) {
        let m = NSEvent.mouseLocation, top = NSScreen.screens.first?.frame.maxY ?? 0, p = CGPoint(x: m.x, y: top - m.y)
        clickQueue.async {
            guard let hit = ClickTarget.at(p) else { return }
            let acts = ClickTarget.acts(roles: hit.roles, count: count)
            DispatchQueue.main.async { emit(["type": "click", "x": Int(p.x.rounded()), "y": Int(p.y.rounded()), "role": hit.roles.first ?? "", "app": hit.app, "acts": acts]) }
        }
    }

    func tick() {
        // Drawing follows the keys: only while ⌃⌥ is down for a talk.
        defer { ink.setArmed(phase == .armed || phase == .holding); ink.follow(); wave.tick(); buddy.tick() }
        let now = uptime()
        let f = CGEventSource.flagsState(.combinedSessionState).intersection(Self.allMods)
        let held = f.intersection(chordMask)
        let down = held == chordMask // once talking, a stray extra modifier doesn't count as letting go
        let extra = !f.subtracting(chordMask).isEmpty
        let chord = down && !extra
        defer { prevChord = chord }
        if held.isEmpty { blocked = false }
        if f == .maskCommand && !prevCmdOnly { heldAtCmd = keysDown() }
        prevCmdOnly = f == .maskCommand
        let cmdAlone = Self.cmdAlone(f, heldAtCmd: heldAtCmd, keys: f == .maskCommand ? keysDown() : [])
        if cmdAlone != prevCmd { prevCmd = cmdAlone; buddy.setCmd(cmdAlone); emit(["type": "buddy", "state": "freeze", "on": cmdAlone]) }

        // Debounced release: true only once ⌃⌥ has been up for releaseDebounce.
        let released: Bool = {
            if down { releasedAt = nil; return false }
            if releasedAt == nil { releasedAt = now }
            return now - (releasedAt ?? now) >= Self.releaseDebounce
        }()

        switch phase {
        case .idle:
            if chord && !prevChord && !blocked { arm(now) }
            else if wakeAllowed(now) { startWake(now) }
        case .wake:
            if chord && !prevChord && !blocked { stopWake(); arm(now); return }
            if !wakeOn || wakeHold { stopWake(); return } // while Roamies answers, the mic stays open but unheard
            let paused = !wakeText.isEmpty && now - heardAt > Self.wakePause && now - voiceAt > Self.wakePause / 2
            // The 30 s refresh waits for a quiet moment, so it can't split "Hey" from "Roamies".
            let quiet = now - voiceAt > Self.wakePause / 2 && now - heardAt > Self.wakePause
            if paused || (now - wakeAt > Self.wakeRecycle && quiet) || now - wakeAt > Self.wakeRecycle * 2 { recycleWake(now) }
        case .armed:
            // Only the first moment decides shortcut vs. talk: ⌃⌥ plus a key pressed since, ⇧ or ⌘ is a shortcut.
            if down && Self.isShortcut(extra: extra, heldAtArm: heldAtArm, now: keysDown()) { log("not a talk: ⌃⌥ was part of a shortcut"); cancel(); blocked = true; return }
            if released { phase = .handsFree; showListening("handsfree", now); return }
            if down && now - chordAt >= Self.tapLimit { phase = .holding; showListening("hold", now) }
        case .holding:
            if released { end("released"); finish(); return }
            if now - listenAt > Self.maxSession { end("max length"); finish() }
        case .handsFree:
            // Pressing again switches to push-to-talk; letting go then sends.
            if chord && !prevChord && !blocked { phase = .holding; releasedAt = nil; return }
            if groqTake {
                let spoke = takeLoud >= Self.groqSpeech
                if spoke && now - takeVoiceAt > Self.pauseEnds { end("pause"); finish() }
                else if !spoke && now - listenAt > nothingWait { end("nothing heard"); cancel() }
                else if now - listenAt > Self.maxSession { end("max length"); finish() }
                return
            }
            let quiet = now - max(heardAt, voiceAt)
            // Steady sound in the room (a fan, music) keeps the level up, so words that stopped coming end it too.
            if !best.isEmpty && (quiet > Self.pauseEnds || now - heardAt > Self.wordsEnd) { end(quiet > Self.pauseEnds ? "pause" : "no new words"); finish() }
            else if best.isEmpty && now - listenAt > nothingWait { end("nothing heard"); cancel() }
            else if now - listenAt > Self.maxSession { end("max length"); finish() }
        case .finishing:
            break
        }
    }

    private func end(_ why: String) { log("session end: \(why) after \(String(format: "%.1f", uptime() - listenAt))s, mic boost \(String(format: "%.1f", autoGain.gain))x") }

    // ---------- session ----------

    private func arm(_ now: Double) {
        phase = .armed
        nothingWait = 8
        chordAt = now
        heldAtArm = keysDown()
        if !heldAtArm.isEmpty { log("chord: keys already down don't count toward a shortcut: \(heldAtArm.sorted())") }
        best = ""
        woke = false
        // The drawing layer first: starting the mic below holds this thread for a moment (longer with Bluetooth),
        // and a drag begun in that moment would otherwise land in the app underneath.
        ink.setArmed(true)
        // ROAMIES_VOICE_DRYRUN_TEXT: what a dry run "hears", to test what goes out with the words (like pen marks).
        if dryRun { best = ProcessInfo.processInfo.environment["ROAMIES_VOICE_DRYRUN_TEXT"] ?? ""; return }
        // Already allowed: start the mic now so the first word isn't lost. Otherwise wait until
        // the press is clearly a talk (hold or tap), so shortcuts like ⌃⌥S never trigger a prompt.
        if authorized() { startAudio(device: InputDevice.picked()) }
    }

    // Whether the recogniser needs Speech Recognition permission: a take's (its speech language decides), or the wake word's.
    private func needsSpeechPermission(wake: Bool = false) -> Bool {
        if wake { return !useAnalyzer }
        let e = takeEngine()
        return !e.groq && !e.analyzer
    }

    private func authorized(wake: Bool = false) -> Bool {
        LiveTest.url != nil || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && (!needsSpeechPermission(wake: wake) || SFSpeechRecognizer.authorizationStatus() == .authorized)
    }

    private func showListening(_ mode: String, _ now: Double) {
        listenAt = now; heardAt = now; voiceAt = now; takeLoud = 0; takeVoiceAt = now; takeFloor = 1
        if !dryRun && rec == nil {
            ensureAuthorized { [weak self] in
                guard let self, self.phase == .holding || self.phase == .handsFree, self.rec == nil else { return }
                self.startAudio(device: InputDevice.picked())
            }
        }
        if !dryRun { OutputMute.begin() }
        wave.show()
        // wave: the cursor shows the listening, so the app shows no listening bubble.
        emit(["type": "state", "state": "listening", "mode": mode, "wave": true])
        if !best.isEmpty { emit(["type": "partial", "text": best]) }
    }

    private func finish() {
        guard phase == .armed || phase == .holding || phase == .handsFree else { return }
        let shown = phase != .armed
        reportEmpty = shown && !failed
        phase = .finishing
        finishedAt = uptime(); endedVia = "recognizer"
        wave.think()
        wave.setHidden(true)
        ink.capture { [weak self] in self?.wave.setHidden(false) }
        if shown { emit(["type": "state", "state": "processing"]) }
        guard let r = rec, !failed else { stopAudio(); endedVia = "failed"; finalize(); return }
        // Keep the mic open a moment after release so a word said while letting go isn't clipped.
        let tail = Timer(timeInterval: 0.3, repeats: false) { [weak self] _ in
            guard let self, self.phase == .finishing, self.rec === r else { return }
            self.stopAudio()
            r.end()
            // Groq answers only once the take is sent: wait out its own 20 s timeout, which reports the failure.
            let t = Timer(timeInterval: self.groqTake ? GroqRecognizer.timeout + 1.5 : 2.5, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.endedVia = "cap"
                if self.groqTake && self.best.isEmpty { self.reportEmpty = false; emit(["type": "error", "code": "groq_timeout", "message": "no answer from Groq"]) }
                self.finalize()
            }
            RunLoop.main.add(t, forMode: .common)
            self.finishTimer = t
        }
        RunLoop.main.add(tail, forMode: .common)
        finishTimer = tail
    }

    private func finalize() {
        guard phase == .finishing else { return }
        // An error or final result can land before the tail timer fires; its stop must still happen.
        stopAudio()
        finishTimer?.invalidate(); finishTimer = nil
        rec?.cancel(); rec = nil
        phase = .idle
        woke = false; wakeCooldownUntil = uptime() + Self.wakeCooldown
        let text = best.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { wave.hide() } else { wave.awaitAnswer() }
        let empty = text.isEmpty && reportEmpty, spoke = voiceAt > listenAt + 0.05
        reportEmpty = false
        let rest = {
            emit(["type": "state", "state": "idle"])
            // Listened but got no words: say so instead of closing silently.
            if empty { emit(["type": "error", "code": "nothing_heard", "spoke": spoke]) }
        }
        if text.isEmpty {
            // Circled something but said nothing: drop it quietly and just go (no "I didn't hear you").
            ink.take { area in
                guard let file = area?["file"] as? String else { return rest() }
                try? FileManager.default.removeItem(atPath: file)
                log("nothing said, dropped the circled area")
                emit(["type": "state", "state": "idle"])
            }
            return
        }
        // What was marked on screen while talking rides along with the words.
        ink.take { area in
            var msg: [String: Any] = ["type": "final", "text": text, "ms": Int(((uptime() - self.finishedAt) * 1000).rounded()), "via": self.endedVia]
            if let area { msg["area"] = area }
            log("sent what was said\(area == nil ? "" : ", with the circled area")")
            emit(msg)
            rest()
        }
    }

    private func cancel() {
        stopAudio()
        rec?.cancel(); rec = nil
        finishTimer?.invalidate(); finishTimer = nil
        phase = .idle
        woke = false; wakeCooldownUntil = uptime() + Self.wakeCooldown
        reportEmpty = false
        ink.clear()
        wave.hide()
        emit(["type": "state", "state": "idle", "cancelled": true])
    }

    /// The shell saw ⌃⌥S: that ⌃⌥ was a shortcut, not a request to talk.
    /// Start listening hands-free without a key press (after an area snap). Ends on a pause or a tap.
    func listenNow(wait: Double? = nil) {
        if phase == .wake { stopWake() }
        guard phase == .idle else { return }
        arm(uptime())
        guard phase == .armed else { return } // couldn't start (a missing Groq key)
        nothingWait = min(15, max(3, wait ?? 8))
        phase = .handsFree
        blocked = true // the snap shortcut's keys may still be held: don't read them as a tap
        showListening("handsfree", uptime())
    }

    func externalCancel() {
        if phase == .armed || phase == .holding || phase == .handsFree { cancel() }
        blocked = true
    }

    // ---------- wake word ----------

    func setWake(_ on: Bool) {
        guard on != wakeOn else { return }
        wakeOn = on
        if on { wakeDrops = 0; wakeRetryAt = 0 }
        log("wake word \(on ? "on" : "off")")
        if !on { stopWake(); if phase == .idle { stopAudio(close: true) } }
    }

    // Never asks for permission: wake listening starts only once talking has been allowed.
    private func wakeAllowed(_ now: Double) -> Bool {
        wakeOn && !wakeHold && !dryRun && now >= wakeCooldownUntil && now >= wakeRetryAt && authorized(wake: true)
    }

    private func startWake(_ now: Double) {
        wakeRetryAt = now + 5 // if the mic won't open, try again in a moment rather than every frame
        wakeStartedAt = now
        phase = .wake
        best = ""; wakeText = ""; wakeMiss = nil; woke = false; wakeLoud = 0
        wakeAt = now; heardAt = now; voiceAt = now
        let device = InputDevice.forListening()
        startAudio(device: device)
        if phase == .wake { wakeLog("listening\(device == nil ? "" : InputDevice.picked() != nil ? " on the picked mic" : " on the built-in mic (the default input is Bluetooth)")") }
    }

    /// Another mic was picked: wake listening, or a mic kept open between takes, starts again on it next time.
    func micChanged() {
        if phase == .wake { stopWake() }
        if phase == .idle { stopAudio(close: true) }
    }

    // Wake listening that stops soon after starting, again and again: wait longer each time (5 s, 30 s, 2 min, 10 min),
    // so a mic that keeps reporting changes doesn't interrupt what's playing every few seconds.
    private func backOffWake(_ now: Double) {
        wakeDrops = now - wakeStartedAt < 20 ? wakeDrops + 1 : 1
        let wait = [5.0, 30, 120, 600][min(wakeDrops - 1, 3)]
        wakeRetryAt = now + wait
        if wakeDrops > 1 { wakeLog("stopped again soon after starting: next try in \(Int(wait)) s") }
    }

    private func stopWake() {
        guard phase == .wake else { return }
        logNearMiss()
        stopAudio()
        rec?.cancel(); rec = nil
        phase = .idle
        best = ""; wakeText = ""
    }

    // A fresh recogniser on the open mic: after a pause with no phrase (so it must start what's said next), or every 30 s.
    private func recycleWake(_ now: Double) {
        logNearMiss()
        feed.set(nil)
        rec?.cancel(); rec = nil
        guard let r = makeRecognizer() else { stopWake(); wakeRetryAt = now + 30; return }
        rec = r; feed.set(r)
        wakeAt = now; heardAt = now; wakeText = ""
    }

    // Only how close it came, never what was said.
    private func logNearMiss() {
        // How a window ended, never what was said: a near try, other words, or sound the recogniser made no words of.
        if let m = wakeMiss { wakeLog("missed (\(m))") }
        else if !wakeText.isEmpty { wakeLog("heard \(WakeWord.tokens(wakeText).count) words, not the phrase") }
        else if wakeLoud >= 0.5 { wakeLog("heard sound for \(String(format: "%.1f", wakeLoud)) s, but no words came back") }
        wakeMiss = nil; wakeLoud = 0
    }

    private func heardWhileWaiting(_ text: String) {
        guard text != wakeText else { return }
        let now = uptime()
        wakeText = text; heardAt = now
        let (rest, d, miss) = WakeWord.scan(text)
        guard let rest else { if let miss { wakeMiss = miss }; return }
        wakeLog("heard the phrase (distance \(d ?? 0))")
        wakeMiss = nil
        // Same mic, same recogniser: what follows the phrase is already the start of the take.
        woke = true
        wakeWords = max(0, WakeWord.tokens(text).count - WakeWord.tokens(rest).count)
        phase = .handsFree
        chordAt = now
        best = rest
        showListening("wake", now)
    }

    // ---------- permissions ----------

    private func ensureAuthorized(_ then: @escaping () -> Void) {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        let speech = SFSpeechRecognizer.authorizationStatus()
        let needsSpeech = needsSpeechPermission()
        if mic == .authorized && (!needsSpeech || speech == .authorized) { then(); return }
        if mic == .denied || mic == .restricted { return denied("microphone") }
        if needsSpeech && (speech == .denied || speech == .restricted) { return denied("speech") }
        if authorizing { return }
        authorizing = true
        AVCaptureDevice.requestAccess(for: .audio) { micOK in
            guard micOK else {
                DispatchQueue.main.async { self.authorizing = false; self.denied("microphone") }
                return
            }
            if !needsSpeech { DispatchQueue.main.async { self.authorizing = false; then() }; return }
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async {
                    self.authorizing = false
                    if status == .authorized { then() } else { self.denied("speech") }
                }
            }
        }
    }

    private func denied(_ what: String) {
        emit(["type": "error", "code": "permission", "what": what])
        cancel()
    }

    // ---------- audio + recognition ----------

    private func makeRecognizer() -> Recognizer? {
        var mine: Recognizer?
        let cb = RecognizerCallbacks(
            onText: { [weak self] text in guard let self, self.rec === mine else { return }; self.onText(text) },
            onDone: { [weak self] in
                guard let self, self.rec === mine else { return }
                if self.phase == .wake { self.recycleWake(uptime()) } else if self.phase == .finishing { self.finalize() }
            },
            onError: { [weak self] err in guard let self, self.rec === mine else { return }; self.onError(err) }
        )
        let engine = takeEngine()
        groqTake = phase != .wake && engine.groq
        if engine.groq {
            guard let key = Groq.key else { return nil }
            log("speech: groq da")
            mine = GroqRecognizer(cb, key: key)
            return mine
        }
        if phase != .wake { // one line per take, not per wake window
            let shown = engine.locale?.identifier ?? (engine.analyzer ? "auto" : legacySpeechLocale()?.identifier ?? "auto")
            log("speech: \(engine.analyzer ? "analyzer" : "sfspeech") \(shown)")
        }
        if #available(macOS 26, *), engine.analyzer { mine = AnalyzerRecognizer(cb, locale: engine.locale) } else { mine = LegacyRecognizer(cb, onDeviceOnly: phase == .wake, locale: engine.locale) }
        return mine
    }

    /// device: a particular mic instead of the default one (wake listening, when the default is Bluetooth).
    private func startAudio(device: AudioDeviceID? = nil) {
        failed = false
        if phase != .wake, takeEngine().groq, Groq.key == nil {
            log("speech: Danish needs a Groq key, none set")
            emit(["type": "error", "code": "groq_key_missing"])
            return cancel()
        }
        // The wake word's open mic, on the mic this session wants: just a fresh recogniser on it.
        if let eng = engine, eng.isRunning, engineDevice == device, LiveTest.url == nil, let r = makeRecognizer() {
            rec = r; feed.set(r)
            return
        }
        if engine != nil { stopAudio(close: true) }
        // Wake listening fails quietly and tries again later; a take tells the user.
        let fail = { (code: String, extra: [String: Any]) in
            if self.phase == .wake { self.phase = .idle; self.wakeRetryAt = uptime() + 30; wakeLog("couldn't start (\(code))") } else { emit(["type": "error", "code": code].merging(extra) { a, _ in a }); self.cancel() }
        }
        guard let r = makeRecognizer() else { return fail("unavailable", [:]) }
        let gain = autoGain, feed = feed
        let ingest = { [weak self] (buffer: AVAudioPCMBuffer) in
            guard let samples = buffer.floatChannelData?[0] else { feed.append(buffer); return }
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0 ..< n { sum += samples[i] * samples[i] }
            let rms = sqrt(sum / Float(max(n, 1)))
            gain.apply(buffer, rms: rms)
            feed.append(buffer)
            // Level and pause detection use the mic's own level, so boosted room noise can't hold a session open.
            let level = min(1, max(0, (Double(20 * log10(max(rms, 1e-7))) + 55) / 40))
            // A Groq take has no words to go by, so it hears speech in what is sent: the boosted level (a quiet mic).
            let boosted = min(1, max(0, (Double(20 * log10(max(rms * gain.gain, 1e-7))) + 55) / 40))
            DispatchQueue.main.async { self?.onLevel(level, boosted: boosted) }
        }
        if LiveTest.url != nil { feed.set(r); rec = r; LiveTest.sink = ingest; return }

        feed.set(r)
        var started: AVAudioEngine?, problem: String?
        for dev in InputDevice.tries(picked: device, current: InputDevice.current(), builtIn: InputDevice.builtIn()) {
            let eng = AVAudioEngine()
            let input = eng.inputNode
            if let dev, !InputDevice.use(dev, on: input) { log("couldn't switch to mic \(dev)"); continue }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { continue }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in ingest(buffer) }
            do {
                eng.prepare()
                try eng.start()
                if dev != device { log("mic opened on device \(dev ?? 0) after the default one failed") }
                started = eng
                break
            } catch {
                log("engine start failed\(dev.map { " on device \($0)" } ?? ""): \(error)")
                input.removeTap(onBus: 0)
                problem = "\(error)"
            }
        }
        guard let eng = started else {
            feed.set(nil)
            r.cancel()
            // A mic that's there but won't open isn't a missing mic.
            return fail("no_input", problem.map { ["reason": "failed", "message": $0] } ?? [:])
        }
        engine = eng
        engineDevice = device
        rec = r
        engineRestarted = false
        // A mic plugged in or out stops the engine: wake listening starts again on the new one.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main) { [weak self] _ in
            guard let self, self.engine === eng, self.phase == .wake else { return }
            // Switching to the built-in mic (the default input is Bluetooth) reports a change of its own: restart on that
            // mic once rather than stopping, which reopened the mic every 5 s and kept interrupting what was playing.
            if let device, !self.engineRestarted, InputDevice.forListening() == device {
                self.engineRestarted = true
                let input = eng.inputNode
                input.removeTap(onBus: 0)
                eng.stop()
                _ = InputDevice.use(device, on: input)
                let format = input.outputFormat(forBus: 0)
                if format.sampleRate > 0, format.channelCount > 0 {
                    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in ingest(buffer) }
                    eng.prepare()
                    do {
                        try eng.start()
                        wakeLog("restarted on the built-in mic after a device change")
                        self.recycleWake(uptime()) // a fresh recogniser for the restarted mic's format
                        return
                    } catch { wakeLog("restart on the built-in mic failed: \(error)") }
                }
            }
            wakeLog("audio devices changed")
            self.stopWake()
            self.backOffWake(uptime())
        }
    }

    /// With the wake word on, a running engine on the wake word's own mic stays open with its sound going nowhere (see
    /// engineDevice), unless close. Any other mic closes: an open Bluetooth mic would keep the headset at call quality.
    private func stopAudio(close: Bool = false) {
        OutputMute.end()
        feed.set(nil)
        if !close, wakeOn, LiveTest.url == nil, let eng = engine, eng.isRunning, engineDevice == InputDevice.forListening() { return }
        LiveTest.sink = nil
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        guard let eng = engine else { return }
        eng.inputNode.removeTap(onBus: 0)
        eng.stop()
        engine = nil
    }

    private func onLevel(_ v: Double, boosted: Double? = nil) {
        let now = uptime()
        if phase == .wake { if v > 0.2 { wakeLoud += min(0.2, now - wakeLevelAt) }; wakeLevelAt = now }
        if groqTake && (phase == .holding || phase == .handsFree) {
            let b = boosted ?? v
            takeFloor = min(b, takeFloor + 0.1 * min(0.2, now - takeLevelAt))
            if Self.isSpeech(b, floor: takeFloor) { takeLoud += min(0.2, now - takeLevelAt); takeVoiceAt = now }
            takeLevelAt = now
        }
        if v > 0.2 { voiceAt = now }
        if phase == .holding || phase == .handsFree { wave.setLevel(v) }
        guard phase == .holding || phase == .handsFree, now - levelAt >= 0.05 else { return }
        levelAt = now
        emit(["type": "level", "v": (v * 100).rounded() / 100])
    }

    private func onText(_ raw: String) {
        if phase == .wake { return heardWhileWaiting(raw) }
        // A take started by the wake phrase: the phrase itself isn't part of what was said.
        let text = woke ? (WakeWord.match(raw) ?? WakeWord.dropping(wakeWords, from: raw)) : raw
        guard text != best else { return }
        best = text
        heardAt = uptime()
        if phase != .armed && phase != .idle { emit(["type": "partial", "text": text]) }
    }

    private func onError(_ error: Error) {
        let msg = error.localizedDescription
        // Ending a request early reports "no speech"/cancel errors; only real failures reach the user.
        let ns = error as NSError
        let benign = ns.domain == "kAFAssistantErrorDomain" && [203, 216, 301, 1110].contains(ns.code)
        // Wake listening never bothers the user: start fresh, or rest a while after a real failure.
        if phase == .wake {
            if benign { recycleWake(uptime()) } else { wakeLog("recognition: \(msg)"); stopWake(); wakeRetryAt = uptime() + 30 }
            return
        }
        log("recognition: \(msg)")
        if let g = error as? GroqError {
            failed = true
            reportEmpty = false // the failure is what's said, not "nothing heard"
            emit(["type": "error", "code": g.code, "message": msg])
            if phase == .finishing { finalize() } else { end("groq error"); finish() }
            return
        }
        if !benign && best.isEmpty {
            failed = true
            let code = msg.localizedCaseInsensitiveContains("dictation") || msg.localizedCaseInsensitiveContains("siri") ? "dictation_off" : "recognition"
            emit(["type": "error", "code": code, "message": msg])
        }
        // A failed recognizer can't hear anything more, so end; otherwise keep listening while held.
        if phase == .finishing { finalize() }
        else if failed { end("recognition error"); finish() }
    }
}

// ---------- one-shot permission modes (used by the setup guide) ----------
// --perms prints the current state; --request <mic|speech|screen> asks, then prints the state.
// Run as a child of Roamies, so macOS attributes the prompts and grants to Roamies.
func permStatus() -> [String: Any] {
    func av(_ s: AVAuthorizationStatus) -> String { s == .authorized ? "granted" : s == .notDetermined ? "unknown" : "denied" }
    func sp(_ s: SFSpeechRecognizerAuthorizationStatus) -> String { s == .authorized ? "granted" : s == .notDetermined ? "unknown" : "denied" }
    var analyzer = false
    if #available(macOS 26, *) { analyzer = SpeechTranscriber.isAvailable }
    return [
        "type": "perms",
        "mic": av(AVCaptureDevice.authorizationStatus(for: .audio)),
        // SpeechAnalyzer (macOS 26+) needs no speech-recognition permission.
        "speech": analyzer ? "granted" : sp(SFSpeechRecognizer.authorizationStatus()),
        "speechNeeded": !analyzer,
        "screen": CGPreflightScreenCaptureAccess() ? "granted" : "unknown",
    ]
}
let args = CommandLine.arguments
// --test-gain checks the quiet-mic boost with made-up levels; exits 1 on a failure.
if args.contains("--test-gain") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    func run(_ g: AutoGain, _ rms: Float, _ n: Int) { for _ in 0 ..< n { _ = g.next(rms) } }
    var g = AutoGain(); run(g, 0.001, 50); run(g, 0.06, 50)
    check("normal mic stays at 1x", g.gain == 1)
    g = AutoGain(); run(g, 0.0003, 50); run(g, 0.003, 30)
    check("quiet mic (-50 dB) boosted to 10x within 0.7 s", g.gain == AutoGain.maxGain)
    g = AutoGain(); run(g, 0.0003, 50); run(g, 0.01, 50)
    check("slightly quiet mic boosted just to ordinary level", abs(g.gain - 5) < 0.01)
    g = AutoGain(); run(g, 0.0005, 500)
    check("silence alone never boosted", g.gain == 1)
    g = AutoGain(); run(g, 0.0003, 50); run(g, 0.003, 50); _ = g.next(0.2)
    check("loud sound drops the boost at once", g.gain == 1)
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4)!
    buf.frameLength = 4
    for c in 0 ..< 2 { for i in 0 ..< 4 { buf.floatChannelData![c][i] = 0.5 } }
    g = AutoGain(); run(g, 0.0003, 50); run(g, 0.003, 50); g.apply(buf, rms: 0.003)
    check("boost applies to every channel and never clips", (0 ..< 2).allSatisfy { c in buf.floatChannelData![c][3] == 1 })
    exit(bad == 0 ? 0 : 1)
}
// --test-wake checks the wake phrase matcher on transcripts the recogniser could write; exits 1 on a failure.
if args.contains("--test-wake") {
    var bad = 0
    func check(_ text: String, _ want: String?) {
        let got = WakeWord.match(text)
        print("\(got == want ? "ok" : "FAIL") \"\(text)\" -> \(got.map { "\"\($0)\"" } ?? "no wake")")
        if got != want { bad += 1 }
    }
    check("Hey Roamies", "")
    check("Hey Roamies, open Safari.", "open Safari.")
    check("hey roamies open safari", "open safari")
    check("Hey, Roamies.", "")
    check("Hi Roamies what time is it?", "what time is it?")
    check("Hey Romies", "")
    check("Hey Roamie's, open Notes", "open Notes")
    check("Hey Roamie", "")
    check("Hey Roomies, play some music", "play some music")
    check("Hey Romi's", "")
    check("Hey, Romees.", "")
    check("Hey Romy's", nil) // three edits away
    check("Hey roam ies, hello", "hello")
    check("That's it. Hey Roamies, open Mail", "open Mail")
    check("HEY ROAMIES! What's on today?", "What's on today?")
    check("Hey Roamies\u{2019} open notes", "open notes")
    check("Hey Ronnie", nil)
    check("Hey Robbie, come here", nil)
    check("Hey Rome", nil)
    check("Hey rooms", nil)
    check("Hey ramen", nil)
    check("Hey Remy", nil)
    check("Hey rhymes", nil)
    check("Hey room is ready", nil)
    check("Roamies is great", nil)
    check("I told him hey Roamies", nil)
    check("Um hey Roamies, open Mail", "open Mail")
    check("Okay, hi Roamies", "")
    check("The hey Romies what time is it", "what time is it")
    check("So I said hey Roamies", nil)
    check("Hey there", nil)
    check("Hey", nil)
    check("Hey. Roamies", nil)
    check("", nil)
    // A later reading of the take that no longer matches the phrase: its words still come off.
    func dropped(_ n: Int, _ text: String, _ want: String) { let got = WakeWord.dropping(n, from: text); print("\(got == want ? "ok" : "FAIL") drop \(n) \"\(text)\" -> \"\(got)\""); if got != want { bad += 1 } }
    dropped(2, "Hey Romy's, what time is it?", "what time is it?")
    dropped(2, "Hey Romy's", "")
    dropped(3, "Um hey Romy's open Mail", "open Mail")
    dropped(0, "open Mail", "open Mail")
    // A name of the user's own.
    func named(_ ok: Bool, _ name: String) { let got = WakeWord.setName(name); print("\(got == ok ? "ok" : "FAIL") name \"\(name)\" \(ok ? "taken" : "refused")"); if got != ok { bad += 1 } }
    named(false, "Bob")
    named(false, "a really very long name for this")
    named(true, "Jarvis")
    check("Hey Jarvis", "")
    check("Hey Jarvis, open Safari.", "open Safari.")
    check("hi jarvis what time is it", "what time is it")
    check("Hey Jervis, open Notes", "open Notes")
    check("Hey Jar vis, hello", "hello")
    check("Hey Travis", nil)
    check("Hey Service", nil)
    check("Hey Roamies", nil)
    check("Jarvis is great", nil)
    check("I told him hey Jarvis", nil)
    named(true, "Nova")
    check("Hey Nova, play music", "play music")
    check("Hey Nora", nil) // a short name must be heard exactly
    named(true, "")
    check("Hey Roamies, open Mail", "open Mail")
    check("Hey Jarvis", nil)
    exit(bad == 0 ? 0 : 1)
}
// --test-snap checks which drawn paths count as a circled area; exits 1 on a failure.
if args.contains("--test-snap") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    func arc(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, turns: CGFloat, steps: Int = 80) -> [CGPoint] {
        (0 ... steps).map { k in let a = turns * 2 * .pi * CGFloat(k) / CGFloat(steps); return CGPoint(x: cx + r * cos(a), y: cy + r * sin(a)) }
    }
    let lead = (0 ..< 20).map { CGPoint(x: 100 + CGFloat($0) * 4, y: 300) }
    check("a full circle snaps", Loop.closing(arc(300, 300, 60, turns: 1)) != nil)
    check("a circle with a run-up and overshoot snaps from where the loop starts", Loop.closing(lead + arc(200, 300, 60, turns: 1.08)).map { $0 >= lead.count - 2 } == true)
    check("three-quarters of a circle doesn't", Loop.closing(arc(300, 300, 60, turns: 0.75)) == nil)
    check("three-quarters doesn't close even at the end", Loop.closing(arc(300, 300, 60, turns: 0.75), gap: Loop.closeGap * 1.8) == nil)
    check("a nearly closed circle closes with the looser gap at the end", Loop.closing(arc(300, 300, 60, turns: 0.93), gap: Loop.closeGap * 1.8) != nil)
    check("a straight line doesn't", Loop.closing((0 ..< 80).map { CGPoint(x: CGFloat($0) * 5, y: 200) }) == nil)
    let there = (0 ..< 40).map { CGPoint(x: CGFloat($0) * 5, y: 200) }
    check("a line drawn back over itself doesn't", Loop.closing(there + there.reversed().map { CGPoint(x: $0.x, y: $0.y + 3) }) == nil)
    check("a zigzag doesn't", Loop.closing((0 ..< 60).map { CGPoint(x: CGFloat($0) * 6, y: 200 + ($0 % 2 == 0 ? 0 : 30)) }) == nil)
    check("a tiny scribble doesn't", Loop.closing(arc(300, 300, 8, turns: 3)) == nil)
    var box: [CGPoint] = stride(from: CGFloat(0), through: 120, by: 6).map { CGPoint(x: $0, y: 0) }
    box += stride(from: CGFloat(0), through: 90, by: 6).map { CGPoint(x: 120, y: $0) }
    box += stride(from: CGFloat(120), through: 0, by: -6).map { CGPoint(x: $0, y: 90) }
    box += stride(from: CGFloat(90), through: 0, by: -6).map { CGPoint(x: 2, y: $0) }
    check("a rough box snaps", Loop.closing(box) != nil)
    exit(bad == 0 ? 0 : 1)
}
// --test-chord checks when the talk chord counts as part of a shortcut, with made-up key states; exits 1 on a failure.
// --test-locales checks the order speech models are tried in; exits 1 on a failure.
if args.contains("--test-locales") {
    var bad = 0
    func check(_ ids: [String], _ automatic: Bool, _ want: [String]) {
        let got = speechFallbacks(ids, automatic: automatic)
        print("\(got == want ? "ok" : "FAIL") \(ids) automatic=\(automatic) -> \(got)")
        if got != want { bad += 1 }
    }
    // Regression (#227): the Mac's first language had no installable model, and nothing else was tried.
    check(["da_DK"], true, ["da_DK", "en_US"])
    check(["da_DK", "da_DK", "de_DE"], true, ["da_DK", "de_DE", "en_US"])
    check(["en-US", "da_DK"], true, ["en-US", "da_DK"])
    check([], true, ["en_US"])
    check(["ar_SA"], false, ["ar_SA"])
    check([], false, ["en_US"])
    exit(bad == 0 ? 0 : 1)
}
// --test-groq: which speech languages go to Groq, how its failures are named, the WAV it sends and the filler filter.
if args.contains("--test-groq") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    check("Danish chosen goes to Groq", Groq.wanted("da-DK", preferred: ["en-US"]))
    check("automatic on a Danish Mac goes to Groq", Groq.wanted("auto", preferred: ["da-DK", "en-US"]))
    check("automatic on a Danish Mac without a region too", Groq.wanted("auto", preferred: ["da"]))
    check("automatic with Danish second stays on the Mac", !Groq.wanted("auto", preferred: ["en-US", "da-DK"]))
    check("another language stays on the Mac", !Groq.wanted("de-DE", preferred: ["da-DK"]))
    check("no internet", Groq.errorCode(status: 0, urlError: NSURLErrorNotConnectedToInternet) == "groq_offline")
    check("host not found", Groq.errorCode(status: 0, urlError: NSURLErrorCannotFindHost) == "groq_offline")
    check("20 s timeout", Groq.errorCode(status: 0, urlError: NSURLErrorTimedOut) == "groq_timeout")
    check("429", Groq.errorCode(status: 429, urlError: nil) == "groq_rate_limited")
    check("500", Groq.errorCode(status: 500, urlError: nil) == "groq_server")
    check("503", Groq.errorCode(status: 503, urlError: nil) == "groq_server")
    check("401 is a bad key", Groq.errorCode(status: 401, urlError: nil) == "groq_key_invalid")
    check("400 is a plain failure", Groq.errorCode(status: 400, urlError: nil) == "groq_failed")
    let w = Groq.wav([Int16](repeating: 1000, count: 16000))
    func u32(_ o: Int) -> UInt32 { w.subdata(in: o ..< o + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
    func u16(_ o: Int) -> UInt16 { w.subdata(in: o ..< o + 2).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) } }
    check("WAV: 44-byte header + 1 s of 16 kHz s16le", w.count == 44 + 32000 && String(decoding: w.prefix(4), as: UTF8.self) == "RIFF")
    check("WAV: PCM mono 16 kHz 16-bit", u16(20) == 1 && u16(22) == 1 && u32(24) == 16000 && u32(28) == 32000 && u16(34) == 16 && u32(40) == 32000)
    check("silence isn't sent", !Groq.hasSpeech([Int16](repeating: 20, count: 32000)))
    check("speech is", Groq.hasSpeech([Int16](repeating: 3000, count: 16000)))
    check("a click isn't speech", !Groq.hasSpeech([Int16](repeating: 3000, count: 1600) + [Int16](repeating: 0, count: 30000)))
    check("subtitle credits dropped", Groq.isHallucination("Undertekster af Nicolai Winther"))
    check("danske tekster dropped", Groq.isHallucination("Danske tekster ved Lasse."))
    check("outro dropped", Groq.isHallucination("Tak fordi du så med!"))
    check("real words kept", !Groq.isHallucination("Åbn Safari og find vejret i morgen"))
    // Regression: a quiet mic boosted 10x lifts room sound over the fixed threshold, and hands-free never ended.
    check("steady boosted room sound isn't speech", !Voice.isSpeech(0.38, floor: 0.37))
    check("speech over that room sound is", Voice.isSpeech(0.7, floor: 0.37))
    check("speech in a quiet room is", Voice.isSpeech(0.45, floor: 0.05))
    check("faint sound in a quiet room isn't", !Voice.isSpeech(0.15, floor: 0.0))
    exit(bad == 0 ? 0 : 1)
}
// --transcribe <wav>: a recording through GroqRecognizer, as a take would send it. The key is read from stdin (one
// line), never from the arguments. Prints only what Groq heard, or the error code. --groq-url points it elsewhere.
if let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count {
    let url = URL(fileURLWithPath: args[i + 1])
    if let j = args.firstIndex(of: "--groq-url"), j + 1 < args.count, let u = URL(string: args[j + 1]) { Groq.url = u }
    guard let key = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { log("transcribe: no key on stdin"); exit(2) }
    guard let file = try? AVAudioFile(forReading: url) else { log("transcribe: can't read \(url.path)"); exit(2) }
    var heard = ""
    let r = GroqRecognizer(RecognizerCallbacks(
        onText: { heard = $0 },
        onDone: { print(heard); exit(0) },
        onError: { e in print("error: \((e as? GroqError)?.code ?? "?"): \(e.localizedDescription)"); exit(1) }
    ), key: key)
    while let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096), (try? file.read(into: buf)) != nil, buf.frameLength > 0 { r.append(buf) }
    r.end()
    DispatchQueue.main.asyncAfter(deadline: .now() + GroqRecognizer.timeout + 5) { print("error: no answer"); exit(1) }
    dispatchMain()
}
if args.contains("--test-chord") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    check("the chord alone is a talk", !Voice.isShortcut(extra: false, heldAtArm: [], now: []))
    check("a key pressed with it is a shortcut (⌃⌥S)", Voice.isShortcut(extra: false, heldAtArm: [], now: [0x01]))
    check("an extra ⇧ or ⌘ is a shortcut", Voice.isShortcut(extra: true, heldAtArm: [], now: []))
    // Regression: key code 0 read as held at almost every press, though no key was, so nearly every talk was rejected.
    check("a key already down when the chord went down doesn't count", !Voice.isShortcut(extra: false, heldAtArm: [0x00], now: [0x00]))
    check("a key pressed after it still does", Voice.isShortcut(extra: false, heldAtArm: [0x00], now: [0x00, 0x01]))
    check("a held key let go isn't a key pressed", !Voice.isShortcut(extra: false, heldAtArm: [0x00], now: []))
    check("an extra ⇧ or ⌘ still counts with a key held", Voice.isShortcut(extra: true, heldAtArm: [0x00], now: [0x00]))
    exit(bad == 0 ? 0 : 1)
}
// --test-freeze checks when ⌘ freezes the native sidekick and when it lets go; exits 1 on a failure.
if args.contains("--test-freeze") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    check("⌘ alone freezes", Voice.cmdAlone(.maskCommand, heldAtCmd: [], keys: []))
    check("⌘ with a key (⌘C) doesn't", !Voice.cmdAlone(.maskCommand, heldAtCmd: [], keys: [0x08]))
    check("⌘⇧ doesn't", !Voice.cmdAlone([.maskCommand, .maskShift], heldAtCmd: [], keys: []))
    check("the talk chord ⌃⌥ doesn't", !Voice.cmdAlone([.maskControl, .maskAlternate], heldAtCmd: [], keys: []))
    check("nothing held doesn't", !Voice.cmdAlone([], heldAtCmd: [], keys: []))
    // Regression: macOS read E as held (it wasn't) right when ⌘ went down, so ⌘ never counted as alone.
    check("a key already reading down when ⌘ went down doesn't count", Voice.cmdAlone(.maskCommand, heldAtCmd: [0x0E], keys: [0x0E]))
    check("a key pressed after ⌘ went down still does", !Voice.cmdAlone(.maskCommand, heldAtCmd: [0x0E], keys: [0x0E, 0x08]))
    check("held: frozen wherever the cursor is", Buddy.freezeNext(false, cmd: true, over: false))
    check("let go over the body: stays frozen", Buddy.freezeNext(true, cmd: false, over: true))
    check("let go outside it: follows again", !Buddy.freezeNext(true, cmd: false, over: false))
    check("following, passing over it doesn't freeze it", !Buddy.freezeNext(false, cmd: false, over: true))
    exit(bad == 0 ? 0 : 1)
}
// --test-spaces checks when a shown panel the window server isn't drawing is built again; exits 1 on a failure.
if args.contains("--test-spaces") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    func step(_ stage: OnScreenStage, _ onScreen: [Bool?], screen: Bool = true) -> (line: String?, next: OnScreenNext) {
        onScreenStep("pill", stage, onScreen: onScreen, screenAttached: screen)
    }
    check("first look, on screen: done", step(.first, [true]) == (nil, .done))
    check("first look, off screen: a second look before anything else", step(.first, [false]) == (nil, .confirm))
    check("first look, no answer from the window server: done", step(.first, [nil]) == (nil, .done))
    check("no display attached (asleep): never built again", step(.first, [false], screen: false) == (nil, .done) && step(.confirm, [false], screen: false) == (nil, .done))
    check("no panel shown: nothing", step(.first, []) == (nil, .done))
    check("one panel of two off screen (the drawing layer has one per screen): a second look", step(.first, [true, false]).next == .confirm)
    // Regression: the pill faded to alpha 1 beside the cursor while the window server said it wasn't on screen.
    check("off at the second look too: built again, and said", step(.confirm, [false]) == ("pill: not on screen after being shown, building it again", .rebuild))
    check("on screen at the second look: left alone", step(.confirm, [true]) == (nil, .done))
    check("no answer at the second look: left alone", step(.confirm, [nil]) == (nil, .done))
    check("after the rebuild, on screen: said, not built again", step(.rebuilt, [true]) == ("pill: on screen after being built again", .done))
    check("after the rebuild, still off: said, not built again", step(.rebuilt, [false]) == ("pill: still not on screen after being built again", .done))
    check("after the rebuild, one on and one unknown: nothing", step(.rebuilt, [true, nil]) == (nil, .done))
    // The looks themselves, on a made-up clock with made-up window-server answers (no windows): when each look reads, in
    // ms after the call, and when the panel is built again. shownUntil: hidden from then on; replacedAt: another panel.
    var clock = 0.0, due: [(at: Double, run: () -> Void)] = []
    func later(_ d: Double, _ f: @escaping () -> Void) { due.append((clock + d, f)) }
    func runClock() { while let i = due.indices.min(by: { due[$0].at < due[$1].at }) { let d = due.remove(at: i); clock = d.at; d.run() } }
    func ms(_ t: [Double]) -> [Int] { t.map { Int(($0 * 1000).rounded()) } }
    func watch(_ name: String, _ answers: [Bool?], screen: Bool = true, shownUntil: Double = .infinity, replacedAt: Double = .infinity) -> (reads: [Int], rebuilds: [Int]) {
        clock = 0
        let a = NSObject(), b = NSObject()
        var reads: [Double] = [], rebuilds: [Double] = [], left = answers
        watchOnScreen(name, { clock >= shownUntil ? [] : [(ObjectIdentifier(clock >= replacedAt ? b : a), 1)] },
                      read: { _ in reads.append(clock); return left.isEmpty ? nil : left.removeFirst() },
                      screenAttached: { screen }, after: later) { rebuilds.append(clock) }
        runClock()
        return (ms(reads), ms(rebuilds))
    }
    // Regression: the drawing layer is armed just before the mic starts in the same turn; a turn held past 0.2 s put the
    // first look ahead of the order-in, and a panel that was fine was built again.
    check("off at the first look, on 0.1 s later (before the order-in): not built again", watch("race", [false, true]) == ([200, 300], []))
    check("off at both looks: built again once, at the second, then looked at once more", watch("off", [false, false, true]) == ([200, 300, 500], [300]))
    check("off, then no answer: not built again", watch("unknown", [false, nil]) == ([200, 300], []))
    check("still off after the rebuild: never built twice", watch("stuck", [false, false, false]) == ([200, 300, 500], [300]))
    check("on at the first look: one look only", watch("on", [true]) == ([200], []))
    check("hidden before the second look: it does nothing", watch("hidden", [false, false], shownUntil: 0.25) == ([200], []))
    check("replaced before the second look (a display-change rebuild): it does nothing", watch("replaced", [false, false], replacedAt: 0.25) == ([200], []))
    check("no display attached: one look, nothing built", watch("asleep", [false], screen: false) == ([200], []))
    clock = 0
    let shown = NSObject()
    var earlierReads = 0, earlierRebuilds = 0, newerRebuilds = 0
    watchOnScreen("again", { [(ObjectIdentifier(shown), 1)] }, read: { _ in earlierReads += 1; return false }, screenAttached: { true }, after: later) { earlierRebuilds += 1 }
    later(0.25) { watchOnScreen("again", { [(ObjectIdentifier(shown), 1)] }, read: { _ in true }, screenAttached: { true }, after: later) { newerRebuilds += 1 } }
    runClock()
    check("a newer show before the second look: the earlier show's look does nothing", earlierReads == 1 && earlierRebuilds == 0 && newerRebuilds == 0)
    check("window 0 is never a window: no answer", windowOnScreen(0) == nil)
    check("a negative number: no answer", windowOnScreen(-1) == nil)
    check("past a window id's range: no answer", windowOnScreen(Int(UInt32.max) + 1) == nil)
    check("a window number nobody has: no answer", windowOnScreen(0x7fff_fff0) == nil)
    exit(bad == 0 ? 0 : 1)
}
// --test-mics: which mics a take tries when the first won't open; exits 1 on a failure.
if args.contains("--test-mics") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    check("a picked mic is the only one tried", InputDevice.tries(picked: 7, current: 3, builtIn: 4) == [7])
    check("automatic: the system's choice, then the default by name, then the built-in", InputDevice.tries(picked: nil, current: 3, builtIn: 4) == [nil, 3, 4])
    check("the default is the built-in: tried once by name", InputDevice.tries(picked: nil, current: 4, builtIn: 4) == [nil, 4])
    check("no live default: straight to the built-in", InputDevice.tries(picked: nil, current: nil, builtIn: 4) == [nil, 4])
    check("nothing else to try", InputDevice.tries(picked: nil, current: nil, builtIn: nil) == [nil])
    exit(bad == 0 ? 0 : 1)
}
// --test-clicks: which clicks count as changing the screen, with made-up element roles; exits 1 on a failure.
if args.contains("--test-clicks") {
    var bad = 0
    func check(_ name: String, _ ok: Bool) { print("\(ok ? "ok" : "FAIL") \(name)"); if !ok { bad += 1 } }
    check("a link in a web page", ClickTarget.acts(roles: ["AXStaticText", "AXLink", "AXGroup", "AXWebArea"], count: 1))
    check("a button", ClickTarget.acts(roles: ["AXButton", "AXToolbar", "AXWindow"], count: 1))
    check("a menu item", ClickTarget.acts(roles: ["AXMenuItem", "AXMenu"], count: 1))
    check("a tab", ClickTarget.acts(roles: ["AXRadioButton", "AXTabGroup", "AXWindow"], count: 1))
    check("plain text in a page doesn't", !ClickTarget.acts(roles: ["AXStaticText", "AXGroup", "AXWebArea", "AXScrollArea"], count: 1))
    check("one click on a list row doesn't", !ClickTarget.acts(roles: ["AXStaticText", "AXCell", "AXRow", "AXOutline"], count: 1))
    check("a double-click on a list row opens it", ClickTarget.acts(roles: ["AXStaticText", "AXCell", "AXRow", "AXOutline"], count: 2))
    check("a double-click on page text doesn't (it selects a word)", !ClickTarget.acts(roles: ["AXStaticText", "AXWebArea"], count: 2))
    check("a link inside a list still counts", ClickTarget.acts(roles: ["AXLink", "AXCell", "AXRow", "AXTable"], count: 1))
    exit(bad == 0 ? 0 : 1)
}
// --wake-file <wav>: a recording through the real recogniser (with the mic boost) and the wake matcher, as live
// listening would hear it. Prints one JSON line: whether it woke, what followed the phrase, the closest name.
if let i = args.firstIndex(of: "--wake-file"), i + 1 < args.count {
    let url = URL(fileURLWithPath: args[i + 1])
    guard let file = try? AVAudioFile(forReading: url) else { emit(["type": "wake_file", "error": "can't read \(url.path)"]); exit(2) }
    var heard = "", woke = false, closest: Int?
    let report = {
        emit(["type": "wake_file", "file": url.lastPathComponent, "woke": woke, "rest": woke ? WakeWord.match(heard) ?? "" : "", "distance": closest ?? -1, "heard": heard])
        exit(0)
    }
    let cb = RecognizerCallbacks(
        onText: { text in
            heard = text
            let (rest, d, _) = WakeWord.scan(text)
            if rest != nil { woke = true }
            if let d { closest = min(closest ?? d, d) }
        },
        onDone: { report() },
        onError: { e in log("recognition: \(e.localizedDescription)"); report() }
    )
    var r: Recognizer?
    if #available(macOS 26, *), SpeechTranscriber.isAvailable { r = AnalyzerRecognizer(cb) } else { r = LegacyRecognizer(cb) }
    guard let r else { emit(["type": "wake_file", "error": "speech recognition unavailable"]); exit(2) }
    let gain = AutoGain()
    while let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024), (try? file.read(into: buf)) != nil, buf.frameLength > 0 {
        if let x = buf.floatChannelData?[0] {
            var sum: Float = 0
            for k in 0 ..< Int(buf.frameLength) { sum += x[k] * x[k] }
            gain.apply(buf, rms: sqrt(sum / Float(buf.frameLength)))
        }
        r.append(buf)
    }
    r.end()
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { report() }
    dispatchMain()
}
if args.contains("--perms") { emit(permStatus()); exit(0) }
if let i = args.firstIndex(of: "--request"), i + 1 < args.count {
    let done = DispatchSemaphore(value: 0)
    switch args[i + 1] {
    case "mic": AVCaptureDevice.requestAccess(for: .audio) { _ in done.signal() }; done.wait()
    case "speech": SFSpeechRecognizer.requestAuthorization { _ in done.signal() }; done.wait()
    case "screen": _ = CGRequestScreenCaptureAccess()
    default: break
    }
    emit(permStatus()); exit(0)
}

var signalSources: [DispatchSourceSignal] = []
let voice = Voice()
if args.contains("--no-mute") { OutputMute.enabled = false }
if let i = args.firstIndex(of: "--chord"), i + 1 < args.count { voice.setChord(args[i + 1].components(separatedBy: ",")) }
if LiveTest.url != nil { OutputMute.enabled = false; voice.setWake(true); LiveTest.start() }
let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in voice.tick() }
RunLoop.main.add(timer, forMode: .common)
Thread.detachNewThread {
    while let line = readLine() {
        guard let data = line.data(using: .utf8), let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
        switch msg["cmd"] as? String {
        case "cancel": DispatchQueue.main.async { voice.externalCancel() }
        case "listen": let wait = msg["wait"] as? Double; DispatchQueue.main.async { voice.listenNow(wait: wait) }
        // The sidekick is answering (it appears where the cursor is): the listening pill can go.
        case "handoff": DispatchQueue.main.async { voice.wave.handoff() }
        // The sidekick following the cursor in its cursor form, drawn here (buddy.swift) until the page takes it back.
        case "buddy": DispatchQueue.main.async { if msg["on"] as? Bool == true { voice.buddy.show(msg) } else { voice.buddy.hide() } }
        case "buddy_alpha": if let a = msg["a"] as? Double { DispatchQueue.main.async { voice.buddy.setHidden(a < 0.5) } }
        case "chord": if let mods = msg["mods"] as? [String] { DispatchQueue.main.async { voice.setChord(mods) } }
        case "watch_clicks": let on = msg["on"] as? Bool == true; DispatchQueue.main.async { voice.watchClicks = on }
        case "sound": if let on = msg["on"] as? Bool { DispatchQueue.main.async { SnapCue.soundOn = on } }
        // The listening pill beside the cursor: off while the notch capsule shows it instead.
        case "pill": if let on = msg["on"] as? Bool { DispatchQueue.main.async { voice.wave.off = !on; if !on { voice.wave.hide() } } }
        case "wake": if let on = msg["on"] as? Bool { DispatchQueue.main.async { voice.setWake(on) } }
        // The name after "Hey" (empty: Roamies). Only whether it's custom is logged, never the word.
        case "wake_name":
            let word = msg["word"] as? String ?? ""
            DispatchQueue.main.async { log(WakeWord.setName(word) ? "wake name: \(WakeWord.custom == nil ? "Roamies" : "custom")" : "wake name refused") }
        // Roamies is answering or speaking: don't listen for the phrase (it mustn't wake itself).
        case "wake_hold": let on = msg["on"] as? Bool == true; DispatchQueue.main.async { voice.wakeHold = on }
        case "mute": if let on = msg["on"] as? Bool { DispatchQueue.main.async { OutputMute.enabled = on; if !on { OutputMute.end() } } }
        // The speech language for takes: a locale id such as "ar-SA", or "auto" / "" for the Mac's own languages.
        case "lang": let id = msg["id"] as? String ?? ""; DispatchQueue.main.async { voice.setSpeechLang(id) }
        // The user's Groq key for Danish speech ("" clears it). Only whether one is set is logged.
        case "groq_key":
            let k = (msg["key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { Groq.key = k.isEmpty ? nil : k; log("groq key: \(k.isEmpty ? "none" : "set")"); voice.langChanged() }
        // The panel's mic picker: the list, and a pick (a UID from it; none or "" is automatic).
        case "mics": DispatchQueue.main.async { emit(InputDevice.list()) }
        case "mic":
            let id = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            DispatchQueue.main.async { if InputDevice.chosen != id { InputDevice.chosen = id; log("mic: \(id ?? "automatic")"); voice.micChanged() } }
        default: break
        }
    }
    // Roamies quit: never leave the Mac muted.
    DispatchQueue.main.sync { OutputMute.end() }
    exit(0)
}
// Killed (Quit, crash restart): restore output on the way out too.
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { OutputMute.end(); exit(0) }
    src.resume()
    signalSources.append(src)
}
emit(["type": "ready", "engine": voice.engineName, "dryRun": dryRun])
// An app run loop (no Dock icon) so the drawing panels get mouse events.
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
