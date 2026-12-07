import Foundation

struct IslandExternalMedia: Sendable, Equatable {
    let source: String
    let title: String
    let artist: String
    let position: Double
    let duration: Double
    let playing: Bool
    let tab: String
    let mediaKey: String
    var sourceName: String { source == "com.apple.Music" ? "Music" : source == "com.spotify.client" ? "Spotify" : "Chrome" }
}

/// Public Apple Events only. Reads local player metadata; no server, private frameworks or credentials.
enum IslandMediaBridge {
    static let sources = ["com.apple.Music", "com.spotify.client", "com.google.Chrome"]
    struct PollResult: Sendable { let media: IslandExternalMedia?; let blocked: [String] }
    private struct Reply { let output: String; let success: Bool; var blocked = false }
    private struct BrowserInfo: Decodable {
        let title: String; let artist: String; let position: Double; let duration: Double; let playing: Bool; let key: String
    }
    private static func run(_ script: String, _ args: [String] = []) -> Reply {
        let process = Process(), pipe = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script] + args
        process.standardOutput = pipe; process.standardError = errors
        do { try process.run() } catch { return Reply(output: "", success: false) }
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate(); return Reply(output: "", success: false, blocked: true) }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = (String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "").lowercased()
        return Reply(output: output.trimmingCharacters(in: .newlines), success: process.terminationStatus == 0, blocked: error.contains("-1743") || error.contains("-1744") || error.contains("javascript from apple events") || error.contains("javascript through applescript") || error.contains("-2700"))
    }
    static func poll(_ running: [String], previous: String?) -> PollResult {
        var candidates = [IslandExternalMedia](), blocked = [String]()
        for source in running where sources.contains(source) {
            let reply: Reply
            if source == "com.google.Chrome" {
                reply = run(browserRead, [readJS])
            } else {
                reply = run("""
                if application id "\(source)" is not running then return ""
                with timeout of 5 seconds
                    tell application id "\(source)"
                        if player state is stopped then return ""
                        set st to player state as text
                        set nm to name of current track as text
                        set ar to artist of current track as text
                        set pos to player position as text
                        set dur to duration of current track as text
                        return st & linefeed & pos & linefeed & dur & linefeed & nm & linefeed & ar
                    end tell
                end timeout
                """)
            }
            guard reply.success else { if reply.blocked { blocked.append(source) }; continue }
            guard !reply.output.isEmpty else { continue }
            if source == "com.google.Chrome" {
                let parts = reply.output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, let data = parts[1].data(using: .utf8), let info = try? JSONDecoder().decode(BrowserInfo.self, from: data) else { continue }
                candidates.append(IslandExternalMedia(source: source, title: info.title, artist: info.artist, position: info.position, duration: info.duration, playing: info.playing, tab: String(parts[0]), mediaKey: info.key))
            } else {
                let parts = reply.output.components(separatedBy: "\n")
                guard parts.count >= 5 else { continue }
                let pos = Double(parts[1].replacingOccurrences(of: ",", with: ".")) ?? 0
                let rawDuration = Double(parts[2].replacingOccurrences(of: ",", with: ".")) ?? 0
                let duration = source == "com.spotify.client" ? rawDuration / 1000 : rawDuration
                candidates.append(IslandExternalMedia(source: source, title: parts[3], artist: parts[4], position: pos.isFinite ? max(0, pos) : 0, duration: duration.isFinite ? max(0, duration) : 0, playing: parts[0] == "playing", tab: "", mediaKey: ""))
            }
        }
        let selected = candidates.first { $0.playing && $0.source == previous } ?? candidates.first { $0.playing } ?? candidates.first { $0.source == previous }
        return PollResult(media: selected, blocked: blocked)
    }
    static func control(_ media: IslandExternalMedia, command: String) -> Bool {
        guard sources.contains(media.source), ["toggle", "previous", "next"].contains(command) else { return false }
        if media.source == "com.google.Chrome" {
            // Pass the captured media identity as JSON rather than interpolating page-controlled strings into JavaScript.
            guard let keyData = try? JSONEncoder().encode(media.mediaKey), let key = String(data: keyData, encoding: .utf8) else { return false }
            let action = command == "toggle" ? "if(m.paused){m.play().catch(()=>{});}else{m.pause();}" : "m.currentTime=Math.max(0,Math.min(Number.isFinite(m.duration)?m.duration:Infinity,m.currentTime+\(command == "previous" ? -10 : 10)));"
            let js = "(()=>{const hash=s=>{let h=2166136261;for(let i=0;i<s.length;i++)h=Math.imul(h^s.charCodeAt(i),16777619);return String(h>>>0);};const m=[...document.querySelectorAll('video,audio')].find((e,i)=>hash(location.href+'|'+e.currentSrc+'|'+i)===\(key));if(!m)return 'missing';\(action)return 'ok';})()"
            let reply = run(browserControl, [media.tab, js]); return reply.success && reply.output == "ok"
        }
        let verb = command == "toggle" ? "playpause" : command == "previous" ? "previous track" : "next track"
        let reply = run("""
        if application id "\(media.source)" is not running then return ""
        with timeout of 5 seconds
            tell application id "\(media.source)" to \(verb)
        end timeout
        return "ok"
        """)
        return reply.success && reply.output == "ok"
    }
    private static let browserRead = """
    on run argv
        if application id "com.google.Chrome" is not running then return ""
        with timeout of 5 seconds
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then return ""
                set t to active tab of front window
                set tid to id of t as text
                set v to execute t javascript (item 1 of argv)
                if v is missing value then return ""
                return tid & linefeed & v
            end tell
        end timeout
    end run
    """
    private static let browserControl = """
    on run argv
        if application id "com.google.Chrome" is not running then return ""
        with timeout of 5 seconds
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then return ""
                set t to active tab of front window
                if (id of t as text) is not (item 1 of argv) then return ""
                return execute t javascript (item 2 of argv)
            end tell
        end timeout
    end run
    """
    private static let readJS = """
    (()=>{const hash=s=>{let h=2166136261;for(let i=0;i<s.length;i++)h=Math.imul(h^s.charCodeAt(i),16777619);return String(h>>>0);};const elements=[...document.querySelectorAll('video,audio')];const all=elements.filter(e=>e.readyState>0&&e.currentSrc);const m=all.find(e=>!e.paused&&!e.ended)||all.find(e=>e.currentTime>0&&!e.ended);if(!m)return '';const md=navigator.mediaSession&&navigator.mediaSession.metadata;return JSON.stringify({title:String(md?.title||document.title||'Browser media').slice(0,200),artist:String(md?.artist||'Chrome').slice(0,120),position:Number.isFinite(m.currentTime)?m.currentTime:0,duration:Number.isFinite(m.duration)?m.duration:0,playing:!m.paused&&!m.ended,key:hash(location.href+'|'+m.currentSrc+'|'+elements.indexOf(m))});})()
    """
}
