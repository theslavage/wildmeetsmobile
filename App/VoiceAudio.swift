import AVFoundation
import Combine
import Foundation
import LiveKit

enum VoiceLanguage: String, CaseIterable, Identifiable {
    case ru, en
    var id: String { rawValue }
    var display: String { self == .ru ? "Русский → English" : "English → Русский" }
}

struct VoiceSettings: Equatable {
    var enabled = false
    var language: VoiceLanguage = .ru
    var original = 0.0
    var translated = 1.0
}

struct VoiceLine: Identifiable {
    let id = UUID()
    let original: String
    let translated: String
}

/// WebRTC stores Float samples on the signed PCM16 scale. Keep that scale in
/// the mixer and convert only when interfacing with AVAudioEngine or the wire.
final class VoiceMixer: @unchecked Sendable {
    private let lock = NSLock()
    private var settings = VoiceSettings()
    private var continuation: AsyncStream<Data>.Continuation?
    private var inputPhase = 0
    private var inputSum: Float = 0
    private var inputCount = 0
    private var packet = Data()
    private var output: [Int16] = []
    private var readPosition = 0.0

    func configure(_ settings: VoiceSettings) {
        lock.lock()
        defer { lock.unlock() }
        self.settings = settings
    }

    func streamPackets() -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(4))
        lock.lock()
        self.continuation?.finish()
        self.continuation = continuation
        lock.unlock()
        return stream
    }

    func flush() {
        lock.lock()
        defer { lock.unlock() }
        continuation?.finish()
        continuation = nil
        inputPhase = 0
        inputSum = 0
        inputCount = 0
        packet.removeAll(keepingCapacity: true)
        output.removeAll(keepingCapacity: true)
        readPosition = 0
    }

    func append(_ data: Data) {
        guard !data.isEmpty, data.count.isMultiple(of: 2), data.count <= 512_000 else { return }
        let samples = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 2).map {
                Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))
            }
        }
        lock.lock()
        defer { lock.unlock() }
        let consumed = min(Int(readPosition), output.count)
        guard output.count - consumed < 64_000 else { return }
        if consumed > 0 {
            output.removeFirst(consumed)
            readPosition -= Double(consumed)
        }
        output.append(contentsOf: samples)
    }

    func process(
        rate: Int, frames: Int, channels: Int, normalized: Bool = false,
        pointer: (Int) -> UnsafeMutablePointer<Float>
    ) {
        guard rate >= 8_000, frames > 0, channels > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard settings.enabled else { return }
        let scale: Float = normalized ? 32_768 : 1
        let originalGain = Float(settings.original)
        let translatedGain = Float(settings.translated)
        let outputStep = 16_000.0 / Double(rate)
        let mic = pointer(0)
        for index in 0..<frames {
            if continuation != nil {
                inputSum += mic[index] * scale
                inputCount += 1
                inputPhase += 16_000
                while inputPhase >= rate {
                    inputPhase -= rate
                    let averaged = inputCount > 0 ? inputSum / Float(inputCount) : mic[index] * scale
                    var value = Int16(clamping: Int(clamp(averaged))).littleEndian
                    packet.append(Data(bytes: &value, count: 2))
                    inputSum = 0
                    inputCount = 0
                    if packet.count == 2_560 {
                        continuation?.yield(packet)
                        packet.removeAll(keepingCapacity: true)
                    }
                }
            }
            let offset = Int(readPosition)
            var spoken: Float = 0
            if offset < output.count {
                let a = Float(output[offset])
                let b = Float(output[min(offset + 1, output.count - 1)])
                spoken = a + (b - a) * Float(readPosition - Double(offset))
                readPosition += outputStep
            }
            for channel in 0..<channels {
                let samples = pointer(channel)
                samples[index] = clamp(samples[index] * scale * originalGain + spoken * translatedGain) / scale
            }
        }
    }

    private func clamp(_ sample: Float) -> Float {
        sample.isFinite ? max(-32_768, min(32_767, sample)) : 0
    }
}

final class OutgoingAudio: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {
    let mixer: VoiceMixer
    init(mixer: VoiceMixer) { self.mixer = mixer }

    func audioProcessingInitialize(sampleRate: Int, channels: Int) {}
    func audioProcessingRelease() {}
    func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        // The WebRTC APM hands the delegate a 10-ms frame on each invocation.
        mixer.process(rate: audioBuffer.frames * 100, frames: audioBuffer.frames, channels: audioBuffer.channels) {
            audioBuffer.rawBuffer(forChannel: $0)
        }
    }
}

final class AudioPreview: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let audioSession = AVAudioSession.sharedInstance()
    private let scheduleLock = NSLock()
    private var queued = 0
    private var accepting = false
    private var installed = false

    func start(mixer: VoiceMixer) throws {
        try audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        try audioSession.setActive(true)
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw WildMeetsError.message("Микрофон недоступен.")
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        input.installTap(onBus: 0, bufferSize: 480, format: format) { [weak self] buffer, _ in
            guard let self, let channels = buffer.floatChannelData else { return }
            mixer.process(rate: Int(format.sampleRate), frames: Int(buffer.frameLength),
                          channels: Int(format.channelCount), normalized: true) { channels[$0] }
            self.enqueue(buffer)
        }
        installed = true
        scheduleLock.lock()
        accepting = true
        scheduleLock.unlock()
        try engine.start()
        player.play()
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer) {
        scheduleLock.lock()
        defer { scheduleLock.unlock() }
        guard accepting, queued < 4,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let source = buffer.floatChannelData, let target = copy.floatChannelData else { return }
        copy.frameLength = buffer.frameLength
        for channel in 0..<Int(buffer.format.channelCount) {
            target[channel].update(from: source[channel], count: Int(buffer.frameLength))
        }
        queued += 1
        player.scheduleBuffer(copy, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.scheduleLock.lock()
            self.queued -= 1
            self.scheduleLock.unlock()
        }
    }

    func stop() {
        scheduleLock.lock()
        accepting = false
        scheduleLock.unlock()
        if installed { engine.inputNode.removeTap(onBus: 0); installed = false }
        player.stop()
        engine.stop()
        try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
    }
}

@MainActor
final class VoiceConnection: ObservableObject {
    @Published private(set) var status = "Выключен"
    @Published private(set) var lines: [VoiceLine] = []
    let mixer = VoiceMixer()
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var generation = UUID()

    private struct Reply: Decodable {
        let ready: Bool?
        let text: String?
        let translation: String?
    }

    func start(api: WildMeetsAPI, slug: String, source: VoiceLanguage) {
        stop()
        status = "Загрузка OmniVoice…"
        let current = generation
        receiver = Task {
            do {
                let ticket: WildMeetsAPI.Ticket = try await api.request(
                    "rooms/\(slug)/voice-translator", method: "POST", body: ["source": source.rawValue]
                )
                try Task.checkCancellation()
                var request = URLRequest(url: api.address.socketURL(path: "/translator/socket"))
                request.setValue(api.address.origin, forHTTPHeaderField: "Origin")
                let socket = api.session.webSocketTask(with: request)
                socket.maximumMessageSize = 512_000
                self.socket = socket
                socket.resume()
                let hello = try JSONSerialization.data(withJSONObject: ["ticket": ticket.ticket])
                try await socket.send(.string(String(decoding: hello, as: UTF8.self)))
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard generation == current else { return }
                    switch message {
                    case let .string(text):
                        let reply = try JSONDecoder().decode(Reply.self, from: Data(text.utf8))
                        if reply.ready == true, sender == nil {
                            status = "Слушает"
                            let stream = mixer.streamPackets()
                            sender = Task {
                                do {
                                    for await packet in stream { try await socket.send(.data(packet)) }
                                } catch {
                                    if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) }
                                }
                            }
                        }
                        if let original = reply.text, let translated = reply.translation {
                            lines = Array((lines + [.init(original: original, translated: translated)]).suffix(4))
                        }
                    case let .data(data): mixer.append(data)
                    @unknown default: break
                    }
                }
            } catch {
                guard generation == current, !Task.isCancelled else { return }
                let busy = socket?.closeCode.rawValue == 1013
                stop(clearLines: false)
                status = busy ? "OmniVoice занят. Попробуйте снова." : "Связь с OmniVoice прервалась."
            }
        }
    }

    func stop(clearLines: Bool = true) {
        generation = UUID()
        receiver?.cancel()
        sender?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        receiver = nil
        sender = nil
        socket = nil
        mixer.flush()
        status = "Выключен"
        if clearLines { lines = [] }
    }
}
