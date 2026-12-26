import AppKit
import SwiftUI

/// The Mac can observe samples entering the transport and the browser can
/// confirm its playback clock. Neither can observe the phone's loudspeaker.
struct BridgeSpeakerHealth {
    enum Phone: Equatable {
        case idle, stale, starting, waiting, silent, playing, interrupted, failed, stopped

        var label: String {
            switch self {
            case .idle: "Tap Play"
            case .stale: "No recent update"
            case .starting: "Starting playback…"
            case .waiting: "Waiting for audio"
            case .silent: "Receiving silence"
            case .playing: "Playing in browser"
            case .interrupted: "Playback interrupted"
            case .failed: "Playback failed"
            case .stopped: "Playback stopped"
            }
        }
    }

    private(set) var report: BridgeSpeakerReport?
    private var received: ContinuousClock.Instant?
    var canTest: Bool { [.silent, .playing, .waiting].contains(phone()) }

    mutating func receive(_ value: BridgeSpeakerReport, now: ContinuousClock.Instant = .now) {
        guard value.valid, value.seq > (report?.seq ?? 0) else { return }
        report = value
        received = now
    }

    func phone(now: ContinuousClock.Instant = .now) -> Phone {
        guard let report, let received else { return .idle }
        switch report.state {
        case .failed: return .failed
        case .interrupted: return .interrupted
        case .stopped: return .stopped
        default: break
        }
        guard now - received < .seconds(4) else { return .stale }
        switch report.state {
        case .starting: return .starting
        case .waiting: return .waiting
        case .silent: return .silent
        case .playing: return .playing
        default: return .stale
        }
    }

    static func guidance(_ mac: BridgeCapture.SpeakerStatus, _ phone: Phone) -> String {
        switch phone {
        case .idle, .stopped:
            return "Tap Play on your phone. Keep the page open and play audio in another Mac app."
        case .failed, .interrupted:
            return "Bring the page to the front and tap Play again. Try Test phone sound to check the phone’s output."
        case .stale:
            return "Bring the phone page to the front. If playback doesn’t resume, tap Stop on the phone and then Play."
        case .starting:
            return "Keep the phone page open while playback starts."
        default: break
        }

        switch mac {
        case .waiting:
            return "Start audio in another Mac app. If this stays here, check Screen & System Audio Recording for QUANT."
        case .decodeError:
            return "QUANT can’t read the current audio format. Try another Mac audio output, then reconnect."
        case .silent:
            return "Check the playing app’s volume or try another source. QUANT’s own sound is excluded."
        case .signal:
            if phone == .playing {
                return "Still quiet? Tap Test phone sound. Check media volume and the phone’s Bluetooth or AirPlay output."
            }
            return "Your Mac has sound. Keep the phone page open. If nothing arrives, tap Stop on the phone and then Play."
        }
    }
}

struct BridgeSpeakerPanel: View {
    @ObservedObject var session: BridgeSession

    static var settings: some View {
        Button("Open recording settings…", systemImage: "gearshape") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func signalName(_ status: BridgeCapture.SpeakerStatus) -> String {
        switch status {
        case .signal: "Audio detected"
        case .silent: "Silent"
        case .waiting: "Waiting for audio"
        case .decodeError: "Format unavailable"
        }
    }

    var body: some View {
        if session.sharing {
            TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                let mac = session.macSignal
                let health = session.speaker
                let phone = health.phone()
                let justSent = session.lastTestTone.map { ContinuousClock.now - $0 < .seconds(2) } ?? false
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent {
                        Text(signalName(mac)).foregroundStyle(mac == .signal ? Color.green : Color.secondary)
                    } label: { Label("Mac audio", systemImage: "waveform") }
                    LabeledContent {
                        Text(phone.label).foregroundStyle(phone == .playing ? Color.green : Color.primary)
                    } label: { Label("Phone playback", systemImage: "iphone") }
                    if phone == .playing, let report = health.report {
                        HStack(spacing: 12) {
                            ProgressView(value: Double(report.peak), total: 100).accessibilityLabel("Phone signal peak")
                            Text("Peak \(report.peak)% · Buffer \(report.bufferMs) ms").monospacedDigit()
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    if health.canTest {
                        HStack(spacing: 10) {
                            Button("Send test tone", systemImage: "speaker.wave.2", action: session.sendSpeakerTest)
                                .disabled(justSent)
                            Text(justSent ? "Listen on your phone." : "Briefly replaces Mac audio on your phone.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Text(justSent
                         ? "If you hear the tone, the connection works. If not, tap Test phone sound on the phone to check its output."
                         : BridgeSpeakerHealth.guidance(mac, phone)).fixedSize(horizontal: false, vertical: true)
                    if mac == .waiting && phone == .waiting { Self.settings }
                    Text("Stop on the Mac to end sharing, even when playback is paused.")
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ProgressView("Waiting for macOS audio sharing permission…").controlSize(.small)
        }
    }
}
