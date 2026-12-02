import AVFoundation
import Combine
import Foundation
import LiveKit

@MainActor
final class MeetingModel: ObservableObject {
    enum Stage { case home, check, waiting, call }
    @Published var addressText = UserDefaults.standard.string(forKey: "server") ?? "https://192.168.1.226:3544"
    @Published var inviteText = ""
    @Published var name = UserDefaults.standard.string(forKey: "meetingName") ?? ""
    @Published var settings = VoiceSettings()
    @Published var useMic = true
    @Published var useCamera = false
    @Published var speaker = true
    @Published private(set) var stage: Stage = .home
    @Published private(set) var info: RoomInfo?
    @Published private(set) var account: Account?
    @Published private(set) var needsCode = false
    @Published private(set) var translatorAvailable = false
    @Published private(set) var room: Room?
    @Published private(set) var testing = false
    @Published private(set) var requests: [WaitingRequest] = []
    @Published private(set) var busy = false
    @Published private(set) var changingAudio = false
    @Published private(set) var changingVideo = false
    @Published var error: String?

    let voice = VoiceConnection()
    private let outgoing: OutgoingAudio
    private var api: WildMeetsAPI?
    private var slug = ""
    private var grant: MeetingGrant?
    private var waitingToken: String?
    private var waitingTask: Task<Void, Never>?
    private var hostTask: Task<Void, Never>?
    private var preview: AudioPreview?
    private var activeSource: VoiceLanguage?

    init() {
        outgoing = OutgoingAudio(mixer: voice.mixer)
    }

    var title: String { info?.room.title ?? "Встреча" }
    var inviteURL: URL? { slug.isEmpty ? nil : api?.address.invite(slug) }

    private func client() throws -> WildMeetsAPI {
        let address = try ServerAddress(addressText)
        if let api, api.address == address { return api }
        account = nil
        needsCode = false
        let current = WildMeetsAPI(address: address)
        api = current
        UserDefaults.standard.set(address.origin, forKey: "server")
        return current
    }

    func signIn(email: String, password: String) async {
        await action {
            let api = try client()
            let reply: WildMeetsAPI.Login = try await api.request(
                "auth/sign-in/email", method: "POST",
                body: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines), "password": password]
            )
            needsCode = reply.twoFactorRedirect == true
            if !needsCode { try await loadAccount(api) }
        }
    }

    func verifyCode(_ code: String) async {
        await action {
            let api = try client()
            let _: WildMeetsAPI.Empty = try await api.request(
                "auth/two-factor/verify-totp", method: "POST", body: ["code": code, "trustDevice": false]
            )
            try await loadAccount(api)
            needsCode = false
        }
    }

    func signOut() async {
        await action {
            let api = try client()
            let _: WildMeetsAPI.Empty = try await api.request("auth/sign-out", method: "POST", body: [:])
            account = nil
        }
    }

    private func loadAccount(_ api: WildMeetsAPI) async throws {
        let current: Account = try await api.request("me")
        account = current
        name = current.user.name
    }

    func openInvitation() async {
        await action {
            let api = try client()
            try await prepare(api, slug: api.address.slug(from: inviteText))
        }
    }

    func createMeeting(workspace: Workspace?) async {
        await action {
            let api = try client()
            guard let account else { throw WildMeetsError.message("Войдите, чтобы создать встречу.") }
            let target: Workspace
            if let workspace {
                target = workspace
            } else {
                let result: WildMeetsAPI.CreatedWorkspace = try await api.request(
                    "workspaces", method: "POST", body: ["name": account.user.name]
                )
                target = result.workspace
                try await loadAccount(api)
            }
            let created: WildMeetsAPI.CreatedRoom = try await api.request(
                "workspaces/\(target.id)/rooms", method: "POST",
                body: ["title": "Быстрая встреча", "allowGuests": true, "waitingRoom": true]
            )
            inviteText = api.address.invite(created.room.slug).absoluteString
            try await prepare(api, slug: created.room.slug)
        }
    }

    private func prepare(_ api: WildMeetsAPI, slug: String) async throws {
        async let meeting: RoomInfo = api.request("rooms/\(slug)")
        async let config: WildMeetsAPI.Config = api.request("config")
        let (info, configValue) = try await (meeting, config)
        guard info.room.status != "closed" else { throw WildMeetsError.message("Эта встреча завершена.") }
        self.slug = slug
        self.info = info
        translatorAvailable = configValue.voiceTranslatorConfigured == true
        if !translatorAvailable { settings.enabled = false }
        stage = .check
    }

    func togglePreview() async {
        if testing { stopPreview(); return }
        await action {
            guard await LiveKitSDK.ensureDeviceAccess(for: [.audio]) else {
                throw WildMeetsError.message("Включите доступ к микрофону в настройках iPhone.")
            }
            let preview = AudioPreview()
            self.preview = preview
            do {
                var testSettings = settings
                testSettings.enabled = true
                voice.mixer.configure(testSettings)
                try preview.start(mixer: voice.mixer)
                testing = true
                refreshVoice()
            } catch {
                stopPreview()
                throw error
            }
        }
    }

    func stopPreview() {
        guard preview != nil else { return }
        preview?.stop()
        preview = nil
        testing = false
        activeSource = nil
        voice.stop(clearLines: false)
    }

    func join() async {
        await action {
            guard let api else { return }
            let participant = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !participant.isEmpty, participant.count <= 100 else {
                throw WildMeetsError.message("Введите имя от 1 до 100 символов.")
            }
            UserDefaults.standard.set(participant, forKey: "meetingName")
            stopPreview()
            let joined: MeetingGrant = try await api.request(
                "rooms/\(slug)/join", method: "POST", body: ["name": participant]
            )
            if joined.status == "waiting", let token = joined.waitingToken {
                waitingToken = token
                stage = .waiting
                pollAdmission(api: api, slug: slug, token: token, name: participant)
            } else {
                try await connect(api: api, grant: joined)
            }
        }
    }

    private func pollAdmission(api: WildMeetsAPI, slug: String, token: String, name: String) {
        waitingTask?.cancel()
        waitingTask = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(2))
                    let state: WildMeetsAPI.WaitingStatus = try await api.request(
                        "rooms/\(slug)/waiting-status", method: "POST", body: ["waitingToken": token]
                    )
                    try Task.checkCancellation()
                    if state.status == "waiting" { continue }
                    guard state.status == "admitted" else {
                        throw WildMeetsError.message("Запрос на вход отклонён или истёк.")
                    }
                    self.busy = true
                    defer { self.busy = false }
                    let joined: MeetingGrant = try await api.request(
                        "rooms/\(slug)/join", method: "POST", body: ["name": name, "waitingToken": token]
                    )
                    try Task.checkCancellation()
                    waitingToken = nil
                    try await connect(api: api, grant: joined)
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                waitingToken = nil
                stage = .check
                report(error)
            }
        }
    }

    func cancelWaiting() async {
        waitingTask?.cancel()
        waitingTask = nil
        let token = waitingToken
        waitingToken = nil
        stage = .check
        if let token, let api {
            let _: WildMeetsAPI.Empty? = try? await api.request(
                "rooms/\(slug)/waiting", method: "DELETE", body: ["waitingToken": token]
            )
        }
    }

    private func connect(api: WildMeetsAPI, grant: MeetingGrant) async throws {
        guard grant.status == "joined", let token = grant.token, let endpoint = grant.serverUrl else {
            throw WildMeetsError.message("Сервер не выдал разрешение на звонок.")
        }
        let url = try api.address.mediaURL(for: endpoint)
        let room = Room()
        AudioManager.shared.isSpeakerOutputPreferred = speaker
        AudioManager.shared.capturePostProcessingDelegate = outgoing
        var initial = settings
        initial.enabled = settings.enabled && useMic && translatorAvailable
        voice.mixer.configure(initial)
        do {
            try await room.connect(url: url, token: token)
            try Task.checkCancellation()
        } catch {
            await room.disconnect()
            AudioManager.shared.capturePostProcessingDelegate = nil
            throw error
        }
        self.room = room
        self.grant = grant
        stage = .call

        if useMic {
            do { try await room.localParticipant.setMicrophone(enabled: true) }
            catch { useMic = false; report(error) }
        }
        if useCamera {
            do { try await room.localParticipant.setCamera(enabled: true) }
            catch { useCamera = false; report(error) }
        }
        refreshVoice()
        pollRequests()
    }

    func toggleMicrophone() async {
        guard let room, !changingAudio else { return }
        changingAudio = true
        defer { changingAudio = false }
        let enabled = !useMic
        if !enabled {
            voice.stop()
            activeSource = nil
        }
        do {
            try await room.localParticipant.setMicrophone(enabled: enabled)
            useMic = enabled
        } catch { report(error) }
        refreshVoice()
    }

    func toggleCamera() async {
        guard let room, !changingVideo else { return }
        changingVideo = true
        defer { changingVideo = false }
        do {
            try await room.localParticipant.setCamera(enabled: !useCamera)
            useCamera.toggle()
        } catch { report(error) }
    }

    func updateSpeaker() {
        AudioManager.shared.isSpeakerOutputPreferred = speaker
    }

    func refreshVoice() {
        var effective = settings
        effective.enabled = translatorAvailable && (testing || (stage == .call && useMic && settings.enabled))
        voice.mixer.configure(effective)
        let source = effective.enabled ? effective.language : nil
        guard source != activeSource else { return }
        activeSource = source
        if let source, let api {
            voice.start(api: api, slug: slug, source: source)
        } else {
            voice.stop()
        }
    }

    private var waitingPath: String? {
        guard grant?.canManage == true, let workspace = grant?.workspaceId,
              let room = grant?.roomId else { return nil }
        return "workspaces/\(workspace)/rooms/\(room)/waiting"
    }

    private func pollRequests() {
        guard let path = waitingPath, let api else { return }
        hostTask?.cancel()
        hostTask = Task {
            while !Task.isCancelled {
                if let list: WildMeetsAPI.WaitingList = try? await api.request(path), !Task.isCancelled {
                    requests = list.requests
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func decide(_ request: WaitingRequest, admit: Bool) async {
        guard let path = waitingPath, let api else { return }
        do {
            let _: WildMeetsAPI.Empty = try await api.request(
                "\(path)/\(request.id)", method: "PATCH", body: ["decision": admit ? "admitted" : "denied"]
            )
            requests.removeAll { $0.id == request.id }
        } catch { report(error) }
    }

    func leave() async {
        guard let room else { return }
        busy = true
        self.room = nil
        hostTask?.cancel()
        hostTask = nil
        requests = []
        grant = nil
        activeSource = nil
        voice.stop()
        await room.disconnect()
        AudioManager.shared.capturePostProcessingDelegate = nil
        busy = false
        stage = .check
    }

    func home() {
        stopPreview()
        stage = .home
        info = nil
        error = nil
    }

    private func action(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await work() }
        catch { if !Task.isCancelled { report(error) } }
    }

    private func report(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain,
           [NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed].contains(ns.code) {
            self.error = "iPhone не доверяет сертификату. Установите сертификат тестового сервера и включите полное доверие."
        } else {
            self.error = error.localizedDescription
        }
    }
}
