import SwiftUI
import AppKit
import Combine
import Network
import ServiceManagement
import CryptoKit

// MARK: - Model

struct ScriptItem: Identifiable {
    let id: String
    let title: String
    let fileName: String
    let longRunning: Bool   // stays running until stopped (e.g. the volume watcher)
    let info: String
}

struct NASUnit: Identifiable {
    var id: String
    var label: String
    var checkURL: String   // HTTPS :5001, used for health checks and SYNO_URLS env
    var openURL: String    // DSM web UI or QuickConnect URL
    var mountPoint: String // /Volumes/...
    var mountSource: String = ""   // optional mount URL (afp://… or smb://…) for the NAS Refresh script
    var suppressSpaceAlert: Bool = false   // exempt from the disk-space Prowl alert
}

struct LocalVolume: Identifiable {
    var id: String
    var label: String
    var mountPoint: String
    var suppressSpaceAlert: Bool = false   // drives expected to stay full: no orange light / alert over threshold
}

/// Why one light (service, NAS unit or volume) isn't green, in words a user can
/// act on. `key` identifies the cause, so lights failing for the same reason (one
/// DNS outage takes out every NAS at once) collapse into a single line.
struct LightCause: Equatable {
    /// `relaunch` and `openSettings` are offered only in the server app; the others are run routes
    /// (`runPath`) that the web and Remote can also trigger.
    enum Action: String {
        case none, mount, resumeDownloads, resumeBlocking, relaunch, openSettings
        var label: String {
            switch self {
            case .none: return ""
            case .mount: return "Run NAS Refresh"
            case .resumeDownloads: return "Resume Downloads"
            case .resumeBlocking: return "Resume Ad Blocking"
            case .relaunch: return "Relaunch"
            case .openSettings: return "Open Settings"
            }
        }
        var runPath: String {
            switch self {
            case .mount: return "/run/mount"
            case .resumeDownloads: return "/run/resume-downloads"
            case .resumeBlocking: return "/run/resume-blocking"
            case .none, .relaunch, .openSettings: return ""
            }
        }
    }
    let key: String
    let what: String          // short: reads after "Music: "
    let fix: String           // what it means and what to do about it
    var target: String = ""   // host that was checked, when there is one
    var action: Action = .none
    var link: String = ""     // the app's own help page for this problem

    // MARK: Failed checks

    /// A failed DSM health check. `mounted` only changes the reassurance: a
    /// mounted share is still usable, only the check is failing.
    static func unreachable(_ error: Error?, host: String, certRefused: Bool, mounted: Bool) -> LightCause {
        let c = connection(error, host: host, certRefused: certRefused, settings: "Settings → Storage")
        return LightCause(key: "nas-\(c.key)-\(mounted)", what: c.what,
                          fix: (mounted ? "The share is still mounted, so its files are available; only the status check is failing.\n\n"
                                        : "The share isn't mounted either.\n\n") + c.fix,
                          target: host)
    }

    /// A failed service health check. An app on this Mac that refuses the
    /// connection simply isn't running, which is worth saying outright.
    static func serviceDown(_ error: Error?, host: String, port: Int?, certRefused: Bool, canRelaunch: Bool) -> LightCause {
        let local = ["127.0.0.1", "localhost", "::1", "0.0.0.0"].contains(host.lowercased())
        let target = port.map { "\(host):\($0)" } ?? host
        let action: Action = local && canRelaunch ? .relaunch : .none
        if local, !certRefused {
            if (error as? URLError)?.code == .timedOut {
                return LightCause(key: "svc-hung", what: "running but not responding",
                                  fix: "Something is listening on this Mac but didn't answer in time. It may be busy or still starting. If this lasts more than a few minutes, quit and reopen it.",
                                  target: target, action: action)
            }
            if (error as? URLError)?.code == .cannotConnectToHost {
                return LightCause(key: "svc-stopped", what: "not running",
                                  fix: "Nothing is answering on this Mac at the address below. Relaunch it. If it is already open, its port may have changed: update the Health URL in Settings → Services.",
                                  target: target, action: action)
            }
        }
        let c = connection(error, host: host, certRefused: certRefused, settings: "Settings → Services")
        return LightCause(key: "svc-\(c.key)", what: c.what, fix: c.fix, target: target, action: action)
    }

    private static func connection(_ error: Error?, host: String, certRefused: Bool,
                                   settings: String) -> (key: String, what: String, fix: String) {
        if certRefused {
            return ("cert", "certificate refused",
                    "It is presenting a different TLS certificate than the one Charopos remembers, so the connection was blocked. If you replaced the certificate, or the device regenerated its own, accept it in Settings → Services → Certificates.")
        }
        let code = (error as? URLError)?.code
        switch code {
        case .cannotFindHost?, .dnsLookupFailed?:
            if host.lowercased().hasSuffix(".ts.net") {
                return ("dns-tailscale", "Tailscale name not found (DNS)",
                        "This Mac can't look up Tailscale (.ts.net) names. Check that Tailscale is connected and that \u{201C}Use Tailscale DNS\u{201D} is on in its settings. Or change the Health URL in \(settings) to the device's IP address.")
            }
            return ("dns", "name not found (DNS)",
                    "This Mac can't look up the name. Check your DNS server, and check the name in the Health URL in \(settings). An IP address works there too.")
        case .timedOut?:
            return ("timeout", "not responding",
                    "The status check timed out. Check that the device is powered on, awake and on the network. If its address changed, update the Health URL in \(settings).")
        case .cannotConnectToHost?:
            return ("refused", "connection refused",
                    "Nothing accepted the connection. The device may be off or restarting, or the port may be wrong. Check the Health URL in \(settings).")
        case .notConnectedToInternet?, .networkConnectionLost?:
            return ("network", "network connection lost", "The connection dropped. Check this Mac's own network connection.")
        default:
            return ("other-\(code?.rawValue ?? 0)", "status check failed",
                    (error?.localizedDescription ?? "No response.") + " Check the Health URL in \(settings).")
        }
    }

    // MARK: Rejected credentials
    //
    // Being locked out has to show: Charopos then can't see an app's warnings, and
    // a green light would claim everything is fine when it simply doesn't know.

    static func keyRejected(_ id: String, whereToFind: String) -> LightCause {
        LightCause(key: "key-\(id)", what: "API key rejected",
                   fix: "It is running, but refused the API key Charopos has, so its warnings and queue can't be read. Copy the current key from \(whereToFind) and paste it into Settings → Services.",
                   action: .openSettings)
    }

    /// SABnzbd's refusal says which check failed; only some are about the key.
    static func sabRefused(status: Int, body: String) -> LightCause? {
        let said = redact(body)
        if body.count < 500, body.lowercased().contains("api key") {
            return keyRejected("sab", whereToFind: "SABnzbd → Config → General (the API Key, not the NZB Key)")
        }
        guard status == 401 || status == 403 else { return nil }
        return LightCause(key: "sab-refused", what: "refused Charopos's request",
                          fix: "SABnzbd answered: \u{201C}\(said.isEmpty ? "HTTP \(status)" : said)\u{201D}\n\nCheck the access and hostname settings in SABnzbd → Config.")
    }

    static let plexRefused = LightCause(
        key: "plex-token", what: "refused Charopos's access",
        fix: "Plex is running, but rejected the local access token it keeps on this Mac, so active streams can't be shown. Relaunching Plex renews the token.",
        action: .relaunch)

    static let plexTokenBlocked = LightCause(
        key: "plex-blocked", what: "macOS is blocking access to Plex's data",
        fix: "Plex is running, but Charopos can't read the token Plex keeps on this Mac, so active streams can't be shown. macOS asks about this after each Charopos update: look for a permission prompt on this Mac's screen and click Allow. If there isn't one, quit and reopen Charopos to be asked again.")

    /// Pi-hole v6 `/auth`. 429 (rate limit, or too many sessions) isn't a verdict on
    /// the password, so it says nothing.
    static func piholeRefused(status: Int) -> LightCause? {
        guard status == 400 || status == 401 else { return nil }
        return LightCause(key: "pihole-login", what: "password rejected",
                          fix: "Pi-hole is running, but refused the password Charopos has, so it can't tell whether blocking is on. Enter the right one in Settings → Services → PiHole. If Pi-hole uses two-factor sign-in, create an app password there and use that. Charopos tries again every 3 minutes.",
                          action: .openSettings)
    }

    /// qBittorrent answers a wrong login with "Fails." and bans the address after
    /// repeated failures (403).
    static func qbitRefused(status: Int, body: String) -> LightCause? {
        if status == 403 {
            return LightCause(key: "qbit-banned", what: "blocking sign-ins from this Mac",
                              fix: "qBittorrent bans an address for a while after several failed sign-ins. Check the username and password in Settings → Services, then restart qBittorrent or wait for the ban to end.",
                              action: .openSettings)
        }
        guard status == 401 || body == "Fails." else { return nil }
        return LightCause(key: "qbit-login", what: "username or password rejected",
                          fix: "qBittorrent is running, but refused the sign-in, so its downloads can't be read. Check the WebUI username and password in Settings → Services. Charopos tries again every 15 minutes.",
                          action: .openSettings)
    }

    /// `ssh` run with BatchMode against the UniFi console. nil = not about identity.
    static func unifiSSHRefused(_ stderr: String) -> LightCause? {
        if stderr.contains("HOST IDENTIFICATION HAS CHANGED") {
            return LightCause(key: "unifi-hostkey", what: "SSH identity changed",
                              fix: "The console is presenting a different SSH host key than this Mac remembers, so the update check was blocked. That is expected after a factory reset or replacement. If neither happened, find out why first. To accept the new key, run ssh-keygen -R followed by the console's address in Terminal.")
        }
        guard stderr.contains("Permission denied") else { return nil }
        return LightCause(key: "unifi-ssh", what: "SSH key rejected",
                          fix: "The console is running, but refused Charopos's SSH key, so updates can't be checked. UniFi updates can remove installed keys. Add the public key to the console again, and check the SSH Key Path in Settings → Services → UniFi.",
                          action: .openSettings)
    }

    /// DSM `SYNO.API.Auth` error codes that need someone to act; others (busy,
    /// internal) are left to the next try. A NAS signs in per unit, but units that
    /// fail alike share a line.
    static func dsmRefused(code: Int) -> LightCause? {
        let retry = " Charopos tries again every 10 minutes, so it won't trip DSM's auto-block."
        let blind = "The unit is online, but Charopos can't sign in to DSM, so it can't see crashed volumes or DSM updates. "
        func cause(_ what: String, _ fix: String, _ action: Action = .openSettings) -> LightCause {
            LightCause(key: "dsm-login-\(code)", what: what, fix: blind + fix + retry, action: action)
        }
        switch code {
        case 400: return cause("DSM username or password rejected", "Check them in Settings → Services → Synology.")
        case 401: return cause("DSM account is disabled", "Enable it in DSM → Control Panel → User & Group, or use another account.")
        case 402: return cause("DSM account lacks permission", "Give the account access to DSM in Control Panel → User & Group → Applications.")
        case 403, 404, 406: return cause("DSM wants two-factor sign-in", "Charopos can't enter codes. Use an account without two-factor sign-in, with only the access it needs.")
        case 407: return cause("DSM has blocked this Mac's address", "Remove it from the block list in DSM → Control Panel → Security → Protection, and check the password in Settings → Services → Synology.")
        case 408, 409, 410: return cause("DSM password has expired", "Sign in to DSM to set a new password, then update it in Settings → Services → Synology.")
        default: return nil
        }
    }

    // MARK: Warnings an app reports about itself

    /// Sonarr / Radarr / Lidarr / Prowlarr `/health` items → a cause, or nil when
    /// nothing needs attention. "Update available" is left out: the blue pill
    /// already says it. Apps reporting identical problems share a key.
    static func arrHealth(_ items: [[String: Any]]) -> LightCause? {
        let problems = items.filter {
            let t = $0["type"] as? String ?? ""
            guard t == "warning" || t == "error" else { return false }
            let msg = ($0["message"] as? String ?? "").lowercased()
            return ($0["source"] as? String) != "UpdateCheck" && !msg.contains("update is available")
        }
        guard !problems.isEmpty else { return nil }
        let messages = problems.map { redact($0["message"] as? String ?? "Unspecified problem") }
        // Only the apps' own wiki: the link comes from a service response.
        let link = problems.compactMap { $0["wikiUrl"] as? String }.first {
            guard let u = URL(string: $0) else { return false }
            return u.scheme == "https" && u.host == "wiki.servarr.com"
        } ?? ""
        return warning(messages, key: "arr", noun: "problem",
                       advice: "This is the app's own report. Open it and go to System → Status for details. The light clears by itself once the problem is gone.",
                       link: link)
    }

    static func sabnzbd(paused: Bool, warningCount: Int, messages: [String]) -> LightCause? {
        guard paused || warningCount > 0 else { return nil }
        let action: Action = paused ? .resumeDownloads : .none
        let pausedText = "Downloads are paused. Resume them here or in SABnzbd."
        guard warningCount > 0 else {
            return LightCause(key: "sab-paused", what: "downloads are paused", fix: pausedText, action: action)
        }
        let advice = "Open SABnzbd and look at its Warnings list. Once you've dealt with them, clear the list there to turn this light green."
        var c = messages.isEmpty
            ? LightCause(key: "sab-warn", what: "\(warningCount) warning\(warningCount == 1 ? "" : "s")", fix: advice)
            : warning(messages.map(redact), key: "sab", noun: "warning", advice: advice)
        if paused {
            c = LightCause(key: c.key + "-paused", what: "paused, " + c.what, fix: pausedText + "\n\n" + c.fix, action: action)
        }
        return c
    }

    /// `mode=warnings` rows: objects in current SABnzbd, "date\ntype\ntext"
    /// strings in old ones. Newest first, duplicates dropped.
    static func sabWarningTexts(_ raw: Any?) -> [String] {
        var seen = Set<String>()
        return ((raw as? [Any]) ?? []).reversed().compactMap { row in
            if let d = row as? [String: Any] { return d["text"] as? String }
            return (row as? String)?.components(separatedBy: "\n").dropFirst(2).joined(separator: " ")
        }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func piholeDisabled(onTimer: Bool) -> LightCause {
        LightCause(key: "pihole-off", what: "ad blocking is turned off",
                   fix: "DNS still works, but nothing is being blocked. " + (onTimer
                        ? "It is on a timer and will turn itself back on, or you can resume it now."
                        : "It stays off until you resume it."), action: .resumeBlocking)
    }

    static let tailscaleDown = LightCause(
        key: "tailscale-down", what: "not connected",
        fix: "This Mac has no Tailscale address, so it can't reach your other devices through Tailscale and they can't reach it. Relaunch to reconnect. If that doesn't work, open Tailscale and sign in.",
        action: .relaunch)

    private static func warning(_ messages: [String], key: String, noun: String, advice: String, link: String = "") -> LightCause {
        let shown = messages.prefix(5).map { messages.count == 1 ? $0 : "• " + $0 }.joined(separator: "\n")
        let more = messages.count > 5 ? "\n…and \(messages.count - 5) more" : ""
        return LightCause(key: key + ":" + messages.sorted().joined(separator: "|"),
                          what: messages.count == 1 ? messages[0] : "\(messages.count) \(noun)s reported",
                          fix: shown + more + "\n\n" + advice, link: link)
    }

    /// These messages reach the log, the API and alerts, and can quote a request
    /// URL. Strip credentials, flatten to one line, bound the length.
    static func redact(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"(?i)\b(api_?key|pass(word|key|wd)?|token|auth|secret|r)=[^&\s"']+"#,
                                       with: "$1=***", options: .regularExpression)
        t = t.replacingOccurrences(of: #"://[^/\s@]+@"#, with: "://***@", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return t.count > 300 ? String(t.prefix(300)) + "…" : t
    }
}

/// A Synology package with a newer version in Package Center.
struct NASPackageUpdate: Equatable {
    let name, installed, available: String

    /// Match installed packages against what Package Center offers this unit. Only
    /// a strictly newer, non-beta version counts: the lists also differ when the
    /// installed one is newer (a beta, or a manual install).
    static func find(installed: [[String: Any]], offered: [[String: Any]]) -> [NASPackageUpdate] {
        var newest: [String: (version: String, name: String)] = [:]
        for p in offered where p["beta"] as? Bool != true {
            guard let id = p["id"] as? String, let v = p["version"] as? String else { continue }
            if let seen = newest[id], !isNewer(v, than: seen.version) { continue }
            newest[id] = (v, p["dname"] as? String ?? "")
        }
        return installed.compactMap { p -> NASPackageUpdate? in
            guard let id = p["id"] as? String, let have = p["version"] as? String,
                  let offer = newest[id], isNewer(offer.version, than: have) else { return nil }
            let name = offer.name.isEmpty ? (p["name"] as? String ?? id) : offer.name
            return NASPackageUpdate(name: name, installed: have, available: offer.version)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// "4.0.4-27894" vs "4.0.3-27892": number by number. Unparseable → not newer.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func numbers(_ s: String) -> [Int] { s.split { !$0.isASCII || !$0.isNumber }.compactMap { Int($0) } }
        let x = numbers(a), y = numbers(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}

/// One line of the "what's wrong" banner: a cause plus everything it affects.
struct LightIssue: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let severe: Bool          // red rather than orange
    let action: LightCause.Action
    var link: String = ""
    var openLabel: String = ""    // "Open Sonarr" when it affects one thing with a web UI
    var openURL: String = ""
    var members: [String] = []    // ids affected, for relaunch
}

enum RunState: Equatable {
    case idle
    case running
    case finished(code: Int32, at: Date)
}

// MARK: - Log selection

enum LogChoice: String, CaseIterable, Identifiable {
    case auto, charopos, updater, mount, iperf, inventory
    case sonarr, radarr, lidarr, prowlarr, sab
    case jellyfin, bazarr, overseerr, tautulli, qbittorrent
    var id: String { rawValue }
    /// v4.52 service additions — their log locations vary by install, so these tabs
    /// only appear in the dropdown when Runner actually finds a log file (see
    /// `availableNewLogs`). Keeps the menu honest instead of showing dead tabs.
    var isNewServiceLog: Bool {
        switch self {
        case .jellyfin, .bazarr, .overseerr, .tautulli, .qbittorrent: return true
        default: return false
        }
    }
    var label: String {
        switch self {
        case .auto:      return "Latest"
        case .charopos:  return "Charopos"
        case .updater:   return "Updater"
        case .mount:     return "Volume Refresh"
        case .iperf:     return "iperf3 Server"
        case .inventory: return "NAS Inventory"
        case .sonarr:    return "Sonarr"
        case .radarr:    return "Radarr"
        case .lidarr:    return "Lidarr"
        case .prowlarr:  return "Prowlarr"
        case .sab:       return "SABnzbd"
        case .jellyfin:  return "Jellyfin"
        case .bazarr:    return "Bazarr"
        case .overseerr: return "Overseerr"
        case .tautulli:  return "Tautulli"
        case .qbittorrent: return "qBittorrent"
        }
    }
    var tabLabel: String {
        switch self {
        case .auto:      return "Latest"
        case .charopos:  return "Charopos"
        case .updater:   return "Updater"
        case .mount:     return "Mounts"
        case .iperf:     return "iperf3"
        case .inventory: return "Inventory"
        case .sonarr:    return "Sonarr"
        case .radarr:    return "Radarr"
        case .lidarr:    return "Lidarr"
        case .prowlarr:  return "Prowlarr"
        case .sab:       return "SABnzbd"
        case .jellyfin:  return "Jellyfin"
        case .bazarr:    return "Bazarr"
        case .overseerr: return "Overseerr"
        case .tautulli:  return "Tautulli"
        case .qbittorrent: return "qBit"
        }
    }
}

// MARK: - App event log

final class AppLog {
    static let shared = AppLog()
    private let url: URL = {
        let dir = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("charopos.log")
    }()
    private let maxBytes = 2 * 1024 * 1024
    private let q = DispatchQueue(label: "charopos.applog", qos: .utility)
    private let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    func write(_ msg: String) {
        q.async { [self] in
            let line = "[\(fmt.string(from: Date()))] \(msg)\n"
            guard let data = line.data(using: .utf8) else { return }
            if (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0 > maxBytes {
                let archive = url.deletingPathExtension().appendingPathExtension("log.1")
                try? FileManager.default.removeItem(at: archive)
                try? FileManager.default.moveItem(at: url, to: archive)
            }
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}

// MARK: - TLS certificate pinning (trust on first use)

/// Remembers the TLS identity of the local hosts Charopos talks to over HTTPS
/// (Synology DSM, Pi-hole, UniFi) so a certificate that changes underneath us is
/// treated as a fault instead of accepted silently.
///
/// Why this exists: these boxes serve self-signed certificates, so the system
/// trust store can't vouch for them, and the delegate this replaced accepted
/// *any* certificate. The DSM login carries the NAS admin account and password,
/// so "accept anything" meant anyone able to answer for the NAS on the LAN could
/// collect them. This is the TLS counterpart of the `accept-new` host-key policy
/// the SSH paths already use.
///
/// Two kinds of host are remembered:
///  - `system` — the chain validated against the system trust store (a real
///    certificate, e.g. DSM's Let's Encrypt). It keeps being validated that way,
///    so ordinary renewals don't trip the pin.
///  - `tofu` — self-signed or private CA. The public key seen on first contact
///    is authoritative; a different key is a mismatch.
///
/// Thread-safe: URLSession delegate callbacks arrive on a background queue.
final class CertPinStore {
    static let shared = CertPinStore()

    enum Verdict {
        case learned    // first contact — remembered, allowed
        case matched    // same identity as last time
        case upgraded   // a self-signed host now presents a system-trusted chain
        case mismatch   // identity changed — caller must refuse
    }

    private let defaultsKey = "certPins"
    private let lock = NSLock()
    /// Alert sink installed by Runner (log line + Prowl). Fired at most once per
    /// host/key pair per launch so a persistent mismatch can't spam.
    private var alertHandler: ((_ event: String, _ detail: String) -> Void)?
    private var alerted: Set<String> = []

    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// Abbreviated key fingerprint for logs and Settings.
    static func short(_ fingerprint: String) -> String {
        fingerprint.isEmpty ? "unknown" : String(fingerprint.prefix(12)) + "…"
    }

    /// Installed by Runner once the Prowl key is loaded.
    func onMismatch(_ handler: @escaping (String, String) -> Void) {
        lock.lock(); alertHandler = handler; lock.unlock()
    }

    // MARK: Persistence — UserDefaults:
    //   [host: ["mode": …, "fp": …, "seen": …,
    //           "badfp": …, "badseen": …]]   ← the last two only while refused

    private func loadPins() -> [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: String]] ?? [:]
    }
    private func savePins(_ pins: [String: [String: String]]) {
        UserDefaults.standard.set(pins, forKey: defaultsKey)
    }

    /// The hosts we currently remember, for the Settings list. `mismatchFP` is
    /// non-empty while a host is being refused: the key it is presenting now,
    /// recorded beside — never over — the pinned key it failed against.
    var summary: [(host: String, mode: String, firstSeen: String, fingerprint: String,
                   mismatchFP: String, mismatchSeen: String)] {
        lock.lock(); defer { lock.unlock() }
        return loadPins().map { (host: $0.key,
                                 mode: $0.value["mode"] ?? "tofu",
                                 firstSeen: $0.value["seen"] ?? "",
                                 fingerprint: $0.value["fp"] ?? "",
                                 mismatchFP: $0.value["badfp"] ?? "",
                                 mismatchSeen: $0.value["badseen"] ?? "") }
            .sorted { $0.host < $1.host }
    }

    /// Hosts whose health checks are currently being refused over a changed key.
    /// Read every poll tick, so it stays a plain dictionary lookup.
    var mismatchedHosts: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(loadPins().filter { !($0.value["badfp"] ?? "").isEmpty }.keys)
    }

    /// Accept the key `host` is presenting now, replacing the pin it failed
    /// against. Narrower than `forget`: this trusts the specific key already
    /// seen and refused, rather than whatever answers on the next connection.
    func trustPresented(_ host: String) {
        lock.lock()
        var pins = loadPins()
        guard let presented = pins[host]?["badfp"], !presented.isEmpty else { lock.unlock(); return }
        pins[host] = ["mode": "tofu", "fp": presented, "seen": Self.stamp.string(from: Date())]
        savePins(pins)
        alerted = alerted.filter { !$0.hasPrefix("\(host)|") }
        lock.unlock()
        AppLog.shared.write("Certificates: now trusting the certificate \(host) presents (key \(Self.short(presented)))")
    }

    /// Forget one host's certificate — the surgical version of `forgetAll`, for
    /// when a single box was rebuilt or re-issued and the other pins are still good.
    func forget(_ host: String) {
        lock.lock()
        var pins = loadPins()
        pins.removeValue(forKey: host)
        savePins(pins)
        alerted = alerted.filter { !$0.hasPrefix("\(host)|") }
        lock.unlock()
        AppLog.shared.write("Certificates: forgot the pinned certificate for \(host) — the next connection will trust what it presents")
    }

    /// Forget every remembered certificate; the next contact with each host
    /// trusts whatever it presents. For use after a deliberate certificate
    /// change, which is otherwise indistinguishable from an attack.
    func forgetAll() {
        lock.lock()
        savePins([:])
        alerted.removeAll()
        lock.unlock()
        AppLog.shared.write("Certificates: forgot all pinned certificates — the next connection to each host will trust what it presents")
    }

    /// Decide what to do about the certificate `fingerprint` just presented by
    /// `host`, recording the outcome. `systemTrusted` is the result of ordinary
    /// system trust evaluation.
    func verdict(host: String, systemTrusted: Bool, fingerprint: String) -> Verdict {
        lock.lock()
        var pins = loadPins()
        let today = Self.stamp.string(from: Date())
        let previousMode = pins[host]?["mode"]
        let previousFP   = pins[host]?["fp"] ?? ""
        let result: Verdict
        var mismatchReason: String? = nil

        switch previousMode {
        case nil:
            pins[host] = ["mode": systemTrusted ? "system" : "tofu", "fp": fingerprint, "seen": today]
            result = .learned
        case "system":
            if systemTrusted {
                // A renewal is expected on this path — track the current key.
                pins[host]?["fp"] = fingerprint
                result = .matched
            } else {
                result = .mismatch
                mismatchReason = "this host's certificate used to be trusted by the system and no longer is"
            }
        default:  // "tofu"
            if fingerprint == previousFP {
                result = .matched
            } else if systemTrusted {
                // The owner installed a real certificate — the normal trust
                // model can take over from here.
                pins[host] = ["mode": "system", "fp": fingerprint, "seen": today]
                result = .upgraded
            } else {
                result = .mismatch
                mismatchReason = "public key changed (was \(Self.short(previousFP)), now \(Self.short(fingerprint)))"
            }
        }
        if result == .mismatch {
            // The pinned key and mode are left exactly as they were — a refusal
            // must never quietly become the new pin. The refused key is filed
            // beside it so Settings can name what is standing and offer to
            // accept it deliberately, and so the light can say why it is amber.
            pins[host]?["badfp"]   = fingerprint
            pins[host]?["badseen"] = today
        } else {
            pins[host]?.removeValue(forKey: "badfp")
            pins[host]?.removeValue(forKey: "badseen")
        }
        savePins(pins)
        // Dedupe per host+key: a standing mismatch is re-derived every poll
        // (~2/10s per host), so both the alert *and* the log line fire once per
        // launch. The condition stays visible in Settings, not in the log tail.
        let shouldAlert = mismatchReason != nil && alerted.insert("\(host)|\(fingerprint)").inserted
        let handler = alertHandler
        lock.unlock()

        switch result {
        case .learned:
            AppLog.shared.write("Certificates: learned \(systemTrusted ? "system-trusted" : "self-signed") certificate for \(host) (key \(Self.short(fingerprint)))")
        case .upgraded:
            AppLog.shared.write("Certificates: \(host) now presents a system-trusted certificate — pin upgraded")
        case .matched:
            break
        case .mismatch:
            if shouldAlert {
                AppLog.shared.write("Certificates: REFUSED \(host) — \(mismatchReason ?? "identity changed"). It is marked REFUSED in Settings → Services → Certificates; accept the new key there if you replaced this host's certificate yourself.")
                handler?("Certificate Changed",
                         "\(host) presented a different TLS certificate, so Charopos blocked the connection rather than send credentials to a host it can't verify. It is marked REFUSED in Settings → Services → Certificates; accept the new key there if you replaced the certificate yourself.")
            }
        }
        return result
    }
}

/// URLSession delegate for Charopos's HTTPS traffic to local infrastructure.
/// Certificates are checked against `CertPinStore`; a host whose identity
/// changed is refused outright rather than handed DSM/Pi-hole credentials.
final class PinningTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = space.port == 443 ? space.host : "\(space.host):\(space.port)"
        let systemTrusted = SecTrustEvaluateWithError(trust, nil)
        guard let fingerprint = Self.publicKeyFingerprint(trust) else {
            // With no readable public key we can't tell this host from an
            // impostor, so treat it the way a changed certificate is treated.
            AppLog.shared.write("Certificates: REFUSED \(host) — could not read the server's public key")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        switch CertPinStore.shared.verdict(host: host, systemTrusted: systemTrusted, fingerprint: fingerprint) {
        case .learned, .matched, .upgraded:
            completionHandler(.useCredential, URLCredential(trust: trust))
        case .mismatch:
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// SHA-256 of the leaf's public key, base64. Pinning the *key* rather than
    /// the whole certificate means a re-issue that keeps the key — the common
    /// renewal path — doesn't read as a change.
    private static func publicKeyFingerprint(_ trust: SecTrust) -> String? {
        guard let key = SecTrustCopyKey(trust),
              let data = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }
}
