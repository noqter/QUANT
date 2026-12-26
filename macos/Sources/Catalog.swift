import AppKit
import SwiftUI

enum MacPanel: String, CaseIterable {
    case media, images, text, colors, utilities, paper, files, screen, recording, mic
    case online, phone, bridge, system, mixer, recovery, privacy

    static func forID(_ id: String) -> MacPanel? {
        switch id {
        case "mega", "frame", "gif", "mute", "compress", "speed", "fps", "vsize", "turn", "vcrop", "repeat", "mp4",
             "fit", "reframe", "volume", "extract", "normalize", "denoise", "mono", "tempo", "bass", "fade", "silence", "voicesplit": .media
        case "imageinfo", "rotate", "cutout", "convert", "resize", "crop", "effects", "blur", "jpeg", "pixel", "sharpen", "avatar", "border": .images
        case "count", "case", "lines", "json", "b64", "urlencode", "password", "uuid", "epoch": .text
        case "finder", "palette", "contrast", "shades", "gradient", "color": .colors
        case "units", "percent", "watch", "countdown", "draw", "symbols", "qr": .utilities
        case "paper": .paper
        case "disk", "duplicate", "sorter": .files
        case "screenshot", "ocr", "translate": .screen
        case "capture", "clipping": .recording
        case "microphone", "narration", "voice": .mic
        case "ytvideo", "ytaudio", "tiktokvideo", "tiktokaudio", "twitchvideo", "twitchaudio",
             "kickvideo", "kickaudio", "instagramvideo", "instagramaudio", "streamablevideo", "streamableaudio",
             "dailymotionvideo", "dailymotionaudio", "twittervideo", "twitteraudio": .online
        case "phone", "filelink", "clipboard": .phone
        case "wificam", "wifimic", "touchpad", "second", "speaker": .bridge
        case "netcheck", "clicker", "display": .system
        case "mixer": .mixer
        case "uninstall", "restore": .recovery
        case "limiter", "antiscreenshare": .privacy
        default: nil
        }
    }
}

struct MacTool: Identifiable, Decodable, Hashable {
    let id: String
    var title: String
    var sub: String
    let type: String
    let tags: String?
    let category: String
    let group: String
    let disabled: Bool?

    var panel: MacPanel? { MacPanel.forID(id) }
    var info: String? { Self.differences[id] }
    private static let differences: [String: String] = [
        "display": "Apply colour changes temporarily to compatible displays.",
        "filelink": "Share a temporary link on a trusted local network. No relay server is used.",
        "clipboard": "Transfer text manually. The app does not monitor the clipboard in the background.",
        "voice": "Effects run on this Mac. AI processing requires your own local w-okada server.",
        "uninstall": "Inspect apps and their associated files. Protected apps cannot be removed.",
        "restore": "Use Finder to put items back or copy files from a readable backup.",
        "limiter": "Limit the speed of a direct download started here. Traffic in other apps is unaffected.",
        "antiscreenshare": "A visible cover hides this display locally as well. A window shared separately may remain visible."
    ]

    mutating func adapt() {
        switch id {
        case "mega": sub = "Convert files in batches"
        case "clicker": sub = "Set clicks per second or minute"
        case "voice": title = "Voice Changer"; sub = "Effects and optional local AI"
        case "wifimic": title = "Phone Microphone"; sub = "Play phone audio on your Mac"
        case "wificam": sub = "Phone camera for OBS"
        case "second": title = "Mirror Display"; sub = "Stream a screen to your phone"
        case "speaker": sub = "Play Mac audio on your phone"
        case "touchpad": sub = "Control your Mac from your phone"
        case "clipboard": title = "Shared Clipboard"; sub = "Exchange text on your network"
        case "filelink": sub = "One-time local download link"
        case "translate": sub = "Translate with Apple Translation"
        case "disk": sub = "Map space used by a folder"
        case "uninstall": title = "App Inspector"; sub = "Inspect apps and related files"
        case "restore": title = "Restore files"; sub = "Use the Trash or a backup"
        case "display": title = "Display colour"; sub = "Preview and apply display colours"
        case "antiscreenshare": title = "Privacy Cover"; sub = "Temporarily cover a display"
        case "limiter": title = "Download Limiter"; sub = "Limit a single file download"
        case "paper": sub = "Export, merge, scan and shrink"
        case "netcheck": sub = "Download, upload and latency"
        case "capture": sub = "Screen, window and audio"
        case "clipping": sub = "Save the last seconds of a replay"
        default: break
        }
    }

    private static let aliases = [
        "capture":"aufnahme bildschirmaufnahme aufzeichnen", "clipping":"clips aufnahme aufzeichnen",
        "paper":"dokumente drucken seiten zusammenfügen komprimieren scannen", "mixer":"lautstärke lautsprecher",
        "ocr":"texterkennung bildschirmtext", "translate":"übersetzer übersetzen übersetzung sprache",
        "cutout":"hintergrund entfernen freistellen", "phone":"handy dateien teilen", "disk":"speicherplatz festplatte",
        "screenshot":"bildschirmfoto", "narration":"sprache aufnehmen mikrofon", "clicker":"autoklicker auto klicker maus klicken klicks wiederholen",
        "sorter":"sortieren ordner", "duplicate":"doppelte dateien duplikate", "qr":"qr code erstellen",
        "limiter":"begrenzen", "watch":"stoppuhr", "countdown":"timer", "password":"passwort", "units":"größen umrechnen",
        "uninstall":"uninstaller deinstallieren", "antiscreenshare":"anti screen share bildschirm schwärzen",
        "touchpad":"fernbedienung maus handy touchpad trackpad iphone fernsteuern",
        "speaker":"wifi speaker wlan lautsprecher handy iphone ton systemton audio",
        "display":"display color bildschirmfarben farben monitor einstellen gamma wärme",
        "restore":"wiederherstellen papierkorb gelöscht retten gelöschte dateien zurücklegen", "netcheck":"geschwindigkeit internet speedtest",
        "voice":"stimme effekte", "wifimic":"virtual microphone mikrofon handy handymikrofon iphone android smartphone",
        "wificam":"handykamera handy-kamera handy als webcam iphone android smartphone wlan-kamera",
        "second":"virtual display spiegeln monitor bildschirm", "fps":"bildrate bildfrequenz bilder pro sekunde",
        "clipboard":"universal clipboard zwischenablage", "compress":"komprimieren dateigröße",
        "resize":"größe bildgröße kleiner verkleinern",
        "fit":"dateigröße komprimieren", "finder":"farbe finden", "shades":"farbtöne", "rotate":"drehen spiegeln",
        "convert":"bild konvertieren umwandeln", "mega":"konvertieren umwandeln", "count":"zeichen wörter zählen"
    ]
    func matches(_ query: String) -> Bool {
        let terms = [title, sub, id, type, tags ?? "", group, category, Self.aliases[id] ?? ""].joined(separator: " ")
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
            terms.localizedStandardContains(String($0))
        }
    }

    var tint: Color {
        switch group {
        case "video": Color(red: 0.48, green: 0.72, blue: 1)
        case "audio": Color(red: 1, green: 0.69, blue: 0.39)
        case "photo": Color(red: 0.99, green: 0.56, blue: 0.73)
        case "utils": Color(red: 0.34, green: 0.9, blue: 0.66)
        default: Color(red: 0.72, green: 0.65, blue: 1)
        }
    }
}

struct MacCatalog {
    private static let preferred = [
        "capture", "clipping", "mega", "paper", "narration", "voice", "screenshot", "ocr", "phone", "clipboard",
        "wifimic", "wificam", "mixer", "translate", "touchpad", "second", "speaker", "microphone", "disk", "duplicate",
        "sorter", "filelink", "clicker", "display", "netcheck", "uninstall", "restore", "limiter", "antiscreenshare"
    ]
    let tools: [MacTool]
    let icons: [String: String]
    static func read(from root: URL) throws -> MacCatalog {
        let decoder = JSONDecoder()
        let items = try decoder.decode([MacTool].self, from: Data(contentsOf: root.appendingPathComponent("en.json")))
        let icons = try decoder.decode([String: String].self, from: Data(contentsOf: root.appendingPathComponent("icons.json")))
        let active = items.filter { $0.disabled != true }
        guard !active.isEmpty, Set(active.map(\.id)).count == active.count else {
            throw QError("The QUANT tool catalog is missing or contains duplicate IDs.")
        }
        let order = Dictionary(uniqueKeysWithValues: preferred.enumerated().map { ($0.element, $0.offset) })
        let list = active.sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }.map {
            var tool = $0
            tool.adapt()
            return tool
        }
        return MacCatalog(tools: list, icons: icons)
    }
    static let bundled: Result<Self, Error> = Result {
        guard let ui = Bundle.main.resourceURL?.appendingPathComponent("ui") else { throw QError("Missing app resources.") }
        return try read(from: ui)
    }
}

@MainActor
enum ToolArtwork {
    private static var icons: [String: NSImage] = [:]
    static func icon(_ id: String) -> NSImage? {
        if let art = icons[id] { return art }
        guard case let .success(catalog) = MacCatalog.bundled,
              let source = catalog.icons[id] else { return nil }
        let body = source.replacingOccurrences(of: "currentColor", with: "#000000")
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 24 24" fill="none" stroke="#000000" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">\(body)</svg>
        """
        guard let icon = NSImage(data: Data(svg.utf8)) else { return nil }
        icon.isTemplate = true
        icons[id] = icon
        return icon
    }
}
