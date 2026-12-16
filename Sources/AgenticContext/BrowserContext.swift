import Foundation

/// What the browser extension saw in a call (Browser/, written by BrowserBridge): who was
/// in it, who spoke when, and the screen someone shared. Once a call is transcribed, the
/// extension's sessions that overlap it in time name its "others" segments and put the
/// screenshots in its folder. Where the extension heard nobody, or what it heard does not
/// line up with the voices in the recording, the transcript says "Others", as without it.
enum BrowserContext {
    /// A person's stretch of speech, in seconds (since 1970 as read; into the recording once
    /// placed). `exact`: timed by their own audio stream; otherwise by the service's voice
    /// activity flag, which starts and stops a second or more late.
    struct Turn {
        var person: String
        var start: Double
        var end: Double
        var exact: Bool
    }

    struct Shot {
        var time: Double
        var file: URL
        var presenter: String?
    }

    struct Session {
        var directory: URL
        var service: String
        var started: Double
        var ended: Double = 0
        var names: [String: String] = [:]
        var me: Set<String> = []
        /// Shared screens: participants of their own, with their presenter as parent.
        var shares: Set<String> = []
        var turns: [Turn] = []
        var shots: [Shot] = []
    }

    static let services = ["meet": "Google Meet", "telemost": "Yandex Telemost", "teams": "Microsoft Teams"]

    // MARK: Reading

    private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    private static func text(_ value: Any?) -> String? { value as? String ?? (value as? NSNumber)?.stringValue }

    /// A session's folder: session.json and events.jsonl (see Extension/core.js for the
    /// events; the first trial's, 0.2, named people by "deviceId" and "device").
    static func read(_ directory: URL) -> Session? {
        guard let lines = try? String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8) else { return nil }
        let about = (try? Data(contentsOf: directory.appendingPathComponent("session.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var session = Session(directory: directory, service: about["service"] as? String ?? "", started: (number(about["started"]) ?? 0) / 1000)
        var streams: [String: String] = [:]
        var speech: [(person: String?, stream: String?, start: Double, end: Double, exact: Bool)] = []
        for line in lines.split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = event["type"] as? String
            else { continue }
            if let t = number(event["t"]) {
                session.ended = max(session.ended, t / 1000)
                if session.started == 0 { session.started = t / 1000 }
            }
            switch type {
            case "person":
                guard let id = text(event["id"] ?? event["deviceId"]) else { continue }
                if let name = event["name"] as? String, !name.isEmpty { session.names[id] = name }
                if event["me"] as? Bool == true { session.me.insert(id) }
                if event["parent"] is String { session.shares.insert(id) }
            case "output":
                guard event["media"] as? String == "audio", let id = text(event["person"]), let stream = text(event["streamId"]) else { continue }
                streams[stream] = id
            case "speech":
                guard let start = number(event["start"]), let end = number(event["end"]), end > start else { continue }
                speech.append((text(event["person"] ?? event["device"]), text(event["stream"]), start / 1000, end / 1000, event["via"] as? String != "slots"))
            case "shot":
                guard let file = event["file"] as? String, let t = number(event["t"]) else { continue }
                session.shots.append(Shot(time: t / 1000, file: directory.appendingPathComponent(file), presenter: event["presenter"] as? String))
            default:
                continue
            }
        }
        // a turn heard before its stream was named belongs to whoever the stream turned out
        // to be (Telemost's are learned during the call); the user's own voice is the microphone
        for turn in speech {
            guard let person = turn.person ?? turn.stream.flatMap({ streams[$0] }), !session.me.contains(person) else { continue }
            session.turns.append(Turn(person: person, start: turn.start, end: turn.end, exact: turn.exact))
        }
        return session.ended > 0 ? session : nil
    }

    private static let folderStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter
    }()

    /// The sessions in Browser/ that overlap [start, end] (seconds since 1970). A folder's
    /// name starts with when its session started, so most are passed over unread.
    static func sessions(overlapping start: Double, _ end: Double) -> [Session] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: BrowserBridge.folder.resolvingSymlinksInPath(), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return folders.compactMap { folder in
            let name = folder.lastPathComponent
            guard name.count >= 19, let begun = folderStamp.date(from: String(name.prefix(19)))?.timeIntervalSince1970,
                  begun <= end + 60, begun >= start - 12 * 3600,
                  let session = read(folder), session.started < end, session.ended > start
            else { return nil }
            return session
        }
    }

    // MARK: Naming

    /// How far two sets of stretches overlap, in seconds; `pad` widens each turn.
    private static func overlap(_ segments: [TranscriptSegment], _ turns: [Turn], shift: Double = 0, pad: Double = 0) -> Double {
        var total = 0.0
        for segment in segments {
            for turn in turns where turn.start + shift - pad < segment.end && turn.end + shift + pad > segment.start {
                total += min(segment.end, turn.end + shift + pad) - max(segment.start, turn.start + shift - pad)
            }
        }
        return total
    }

    /// The constant shift (seconds) that lines the turns up best with the voices in the
    /// recording: none with a call's exact clock, up to a second and a half with an older
    /// call's whole second (or a bias of Whisper's times). Taken only when it is clearly
    /// better than none.
    static func bestShift(_ turns: [Turn], _ segments: [TranscriptSegment]) -> Double {
        guard !turns.isEmpty, !segments.isEmpty else { return 0 }
        let none = overlap(segments, turns)
        var best = (shift: 0.0, overlap: none)
        for step in -30...30 where step != 0 {
            let shift = Double(step) * 0.05
            let value = overlap(segments, turns, shift: shift)
            if value > best.overlap { best = (shift, value) }
        }
        return best.overlap > none * 1.05 ? best.shift : 0
    }

    /// Whose voice a segment is: the person whose turns cover most of it (a turn timed by
    /// the service's flag counts less), when they cover a quarter of it and most of what
    /// any turn covers.
    static func speaker(of segment: TranscriptSegment, among turns: [Turn]) -> String? {
        let length = max(0.3, segment.end - segment.start)
        var score: [String: Double] = [:]
        for turn in turns where turn.start - 0.25 < segment.end && turn.end + 0.25 > segment.start {
            let covered = min(segment.end, turn.end + 0.25) - max(segment.start, turn.start - 0.25)
            score[turn.person, default: 0] += covered * (turn.exact ? 1 : 0.4)
        }
        guard let best = score.max(by: { $0.value < $1.value }) else { return nil }
        let total = score.values.reduce(0, +)
        // a quarter of the segment; for a long one, three quarters of a second will do:
        // Whisper gives a short "Here we go." four seconds
        return best.value >= min(0.25 * length, 0.75) && best.value >= 0.6 * total ? best.key : nil
    }

    // MARK: A call

    /// The sessions that speak for the call: one after another they add up (a page
    /// reloaded is a session of its own); at the same time (the call open in two tabs, or two
    /// calls), the one whose turns lie best on the others' voices.
    static func choose(_ found: [Session], begin: Double, others: [TranscriptSegment]) -> [Session] {
        let scored = found.map { session -> (session: Session, score: Double) in
            let turns = session.turns.map { Turn(person: $0.person, start: $0.start - begin, end: $0.end - begin, exact: $0.exact) }
            return (session, overlap(others, turns) + Double(session.turns.count) * 0.001 + Double(session.shots.count) * 0.0001)
        }.sorted { $0.score > $1.score }
        var chosen: [Session] = []
        for (session, _) in scored {
            let concurrent = chosen.contains { min($0.ended, session.ended) - max($0.started, session.started) > 30 }
            if !concurrent { chosen.append(session) }
        }
        return chosen.sorted { $0.started < $1.started }
    }

    /// Names the others' segments, puts the screenshots in shots/ and the participants in
    /// meta.json, from the sessions that overlap the call. Run again, it starts over.
    static func apply(to transcript: inout Transcript, meta: inout CallMeta, in directory: URL) {
        let begin = meta.clock ?? meta.started.timeIntervalSince1970
        let length = meta.duration ?? transcript.duration
        let others = transcript.segments.filter { $0.speaker == "others" }
        let found = choose(sessions(overlapping: begin, begin + length), begin: begin, others: others)
        guard !found.isEmpty else { return }
        for index in transcript.segments.indices { transcript.segments[index].name = nil }

        var names: [String: String] = [:]
        var me = Set<String>(), shares = Set<String>()
        var turns: [Turn] = [], shots: [Shot] = []
        for session in found {
            names.merge(session.names) { _, new in new }
            me.formUnion(session.me)
            shares.formUnion(session.shares)
            turns += session.turns
            shots += session.shots
        }
        let service = Dictionary(grouping: found.map(\.service), by: { $0 }).max { $0.value.count < $1.value.count }?.key ?? ""
        meta.meeting = services[service] ?? (service.isEmpty ? nil : service)

        // seconds into the recording, lined up with the voices in it
        turns = turns.filter { !me.contains($0.person) && !shares.contains($0.person) }
            .map { Turn(person: $0.person, start: $0.start - begin, end: $0.end - begin, exact: $0.exact) }
        let shift = bestShift(turns.filter(\.exact), others)
        turns = turns.map { Turn(person: $0.person, start: $0.start + shift, end: $0.end + shift, exact: $0.exact) }

        // the names only when the turns are where the voices are: a quarter of a minute of
        // the others' speech, and not a third of it under anyone's turn, is a clock or a
        // stream gone wrong, and "Others" is better than a wrong name
        let heard = others.reduce(0) { $0 + ($1.end - $1.start) }
        let covered = others.reduce(0) { total, segment in total + min(segment.end - segment.start, overlap([segment], turns)) }
        var named = 0
        if heard >= 15, covered / heard < 0.3 {
            log("context: \(meta.id): the extension's turns cover \(Int(covered / heard * 100))% of the others' speech; the transcript keeps \"Others\"")
        } else {
            for index in transcript.segments.indices where transcript.segments[index].speaker == "others" {
                guard let person = speaker(of: transcript.segments[index], among: turns), let name = names[person] else { continue }
                transcript.segments[index].name = name
                named += 1
            }
        }

        // the others, the most heard first, then the ones who said nothing
        var talk: [String: Double] = [:]
        for turn in turns { talk[turn.person, default: 0] += turn.end - turn.start }
        let people = names.keys.filter { !me.contains($0) && !shares.contains($0) }
            .sorted { (talk[$0] ?? 0, names[$1] ?? "") > (talk[$1] ?? 0, names[$0] ?? "") }
        var seen = Set<String>()
        meta.participants = people.compactMap { names[$0] }.filter { seen.insert($0).inserted }

        transcript.shots = place(shots, in: directory, begin: begin - shift, length: length)
        log("context: \(meta.id): \(meta.meeting ?? "a call in the browser") (\(found.map(\.directory.lastPathComponent).joined(separator: ", "))): \(meta.participants?.count ?? 0) others, \(named) of \(others.count) segments named, the turns shifted \(String(format: "%+.2f", shift)) s, \(transcript.shots?.count ?? 0) screenshots")
    }

    /// The screenshots taken during the call, copied into its shots/ (named by when in the
    /// call they were taken: "12-03.jpg").
    private static func place(_ shots: [Shot], in directory: URL, begin: Double, length: Double) -> [TranscriptShot]? {
        let files = FileManager.default
        let folder = directory.appendingPathComponent("shots", isDirectory: true)
        try? files.removeItem(at: folder)
        var placed: [TranscriptShot] = []
        for shot in shots.sorted(by: { $0.time < $1.time }) {
            let at = max(0, shot.time - begin)
            guard shot.time - begin >= -5, at <= length + 5, files.fileExists(atPath: shot.file.path) else { continue }
            let name = clock(at).replacingOccurrences(of: ":", with: "-")
            var target = folder.appendingPathComponent("\(name).jpg")
            var number = 2
            while files.fileExists(atPath: target.path) {
                target = folder.appendingPathComponent("\(name) \(number).jpg")
                number += 1
            }
            do {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                try files.copyItem(at: shot.file, to: target)
                placed.append(TranscriptShot(at: (at * 100).rounded() / 100, file: "shots/\(target.lastPathComponent)", presenter: shot.presenter))
            } catch {
                log("context: could not copy \(shot.file.lastPathComponent) (\(error))")
            }
        }
        return placed.isEmpty ? nil : placed
    }
}
