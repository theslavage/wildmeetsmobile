import LiveKit
import SwiftUI

@main
@MainActor
struct WildMeetsApp: App {
    @StateObject private var model = MeetingModel()

    var body: some Scene {
        WindowGroup {
            MeetingScreen(model: model)
                .tint(Color(red: 0.04, green: 0.36, blue: 1))
                .onOpenURL { url in
                    guard model.stage == .home else { return }
                    model.inviteText = url.absoluteString
                    Task { await model.openInvitation() }
                }
        }
    }
}

private struct MeetingScreen: View {
    @ObservedObject var model: MeetingModel
    @State private var showAccount = false
    @State private var showVoice = false
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""

    var body: some View {
        NavigationStack {
            Group {
                if model.stage == .call, let room = model.room {
                    CallScreen(model: model, room: room, showVoice: $showVoice)
                } else {
                    Form {
                        switch model.stage {
                        case .home: home
                        case .check: soundCheck
                        case .waiting: waiting
                        case .call: EmptyView()
                        }
                        if model.busy { ProgressView().accessibilityLabel("Подключаемся") }
                    }
                    .disabled(model.busy)
                }
            }
            .navigationTitle(model.stage == .home ? "WildMeets" : model.title)
            .navigationBarTitleDisplayMode(model.stage == .home ? .large : .inline)
            .toolbar {
                if model.stage == .check {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Назад", systemImage: "chevron.left", action: model.home).disabled(model.busy)
                    }
                }
                if model.stage == .call, let link = model.inviteURL {
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: link) {
                            Label("Пригласить", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .sheet(isPresented: $showAccount, onDismiss: { password = ""; code = "" }) { accountSheet }
            .sheet(isPresented: $showVoice) {
                NavigationStack {
                    Form {
                        VoiceControls(settings: $model.settings)
                        VoiceTranscript(voice: model.voice)
                    }
                    .navigationTitle("Перевод речи")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { showVoice = false }
                        }
                    }
                }
            }
            .alert("WildMeets", isPresented: Binding(
                get: { model.error != nil },
                set: { if !$0 { model.error = nil } }
            )) {
                Button("OK", role: .cancel) { model.error = nil }
            } message: { Text(model.error ?? "") }
            .onChange(of: model.settings) { _, _ in model.refreshVoice() }
            .onChange(of: model.speaker) { _, _ in model.updateSpeaker() }
            .onChange(of: model.stage) { _, stage in
                if stage != .call { showVoice = false }
            }
        }
    }

    @ViewBuilder private var home: some View {
        Section("Подключиться к встрече") {
            TextField("Ссылка или код встречи", text: $model.inviteText)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("Открыть приглашение", systemImage: "arrow.right.circle.fill") {
                Task { await model.openInvitation() }
            }
            .disabled(model.inviteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Section("Организовать встречу") {
            if let account = model.account {
                LabeledContent("Аккаунт", value: account.user.name)
                if account.workspaces.count > 1 {
                    Menu("Создать встречу", systemImage: "video.badge.plus") {
                        ForEach(account.workspaces) { workspace in
                            Button(workspace.name) { Task { await model.createMeeting(workspace: workspace) } }
                        }
                    }
                } else {
                    Button("Создать встречу", systemImage: "video.badge.plus") {
                        Task { await model.createMeeting(workspace: account.workspaces.first) }
                    }
                }
                Button("Выйти из аккаунта", role: .destructive) { Task { await model.signOut() } }
            } else {
                Button("Войти в аккаунт", systemImage: "person.crop.circle") { showAccount = true }
            }
        }
        Section {
            TextField("HTTPS-адрес", text: $model.addressText)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
        } header: {
            Text("Сервер")
        } footer: {
            Text("Подключите iPhone и компьютер с WildMeets к одной Wi‑Fi сети.")
        }
    }

    private var accountSheet: some View {
        NavigationStack {
            Form {
                if model.needsCode {
                    TextField("Код из приложения-аутентификатора", text: $code)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    Button("Подтвердить") {
                        Task {
                            await model.verifyCode(code)
                            if model.account != nil { showAccount = false }
                        }
                    }.disabled(code.count != 6)
                } else {
                    TextField("Рабочая почта", text: $email)
                        .keyboardType(.emailAddress).textContentType(.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Пароль", text: $password).textContentType(.password)
                    Button("Войти") {
                        Task {
                            await model.signIn(email: email, password: password)
                            password = ""
                            if model.account != nil { showAccount = false }
                        }
                    }.disabled(email.isEmpty || password.isEmpty)
                }
                if model.busy { ProgressView() }
                if let error = model.error { Text(error).foregroundStyle(.red) }
            }
            .disabled(model.busy)
            .navigationTitle("Вход в WildMeets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { showAccount = false }.disabled(model.busy)
                }
            }
        }
    }

    @ViewBuilder private var soundCheck: some View {
        Section("Перед входом") {
            TextField("Ваше имя", text: $model.name).textContentType(.name)
            Toggle("Микрофон при входе", isOn: $model.useMic)
            Toggle("Камера при входе", isOn: $model.useCamera)
        }
        if model.translatorAvailable {
            VoiceControls(settings: $model.settings)
            Section {
                Button(model.testing ? "Остановить проверку" : "Проверить и послушать",
                       systemImage: model.testing ? "stop.circle" : "headphones") {
                    Task { await model.togglePreview() }
                }
            } footer: {
                Text("Для прослушивания оригинала используйте наушники.")
            }
            if model.testing || !model.voice.lines.isEmpty { VoiceTranscript(voice: model.voice) }
        }
        Section {
            Button(model.info?.room.waitingRoom == true && model.info?.canManage == false ? "Запросить вход" : "Присоединиться",
                   systemImage: "phone.fill") { Task { await model.join() } }
                .disabled(model.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder private var waiting: some View {
        Section("Зал ожидания") {
            Label("Ждём разрешения организатора", systemImage: "clock")
            Button("Отменить запрос", role: .cancel) { Task { await model.cancelWaiting() } }
        }
    }
}

private struct VoiceControls: View {
    @Binding var settings: VoiceSettings

    var body: some View {
        Section {
            Toggle("Переводить мой микрофон", isOn: $settings.enabled)
            LabeledContent("Озвучивание", value: "OmniVoice · Клон голоса")
            Picker("Направление", selection: $settings.language) {
                ForEach(VoiceLanguage.allCases) { Text($0.display).tag($0) }
            }
            volume("Оригинальный голос", value: $settings.original)
            volume("Голос перевода", value: $settings.translated)
        } header: {
            Text("Перевод речи")
        } footer: {
            Text("При оригинале 0% собеседники слышат только перевод. Когда перевод выключен, в звонок идёт обычный звук микрофона.")
        }
    }

    private func volume(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent(title, value: value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
            Slider(value: value, in: 0...1, step: 0.01).accessibilityLabel(title)
        }
    }
}

private struct VoiceTranscript: View {
    @ObservedObject var voice: VoiceConnection

    var body: some View {
        Section("Расшифровка и перевод") {
            Text(voice.status).font(.footnote).foregroundStyle(.secondary)
            ForEach(voice.lines) { line in
                VStack(alignment: .leading, spacing: 4) {
                    Text(line.original).font(.subheadline).foregroundStyle(.secondary)
                    Text(line.translated)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}

private struct CallScreen: View {
    @ObservedObject var model: MeetingModel
    @ObservedObject var room: Room
    @Binding var showVoice: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label(room.connectionState == .connected ? "В звонке" : "Восстанавливаем связь",
                          systemImage: "waveform")
                    Spacer()
                    Text("Участники: \(room.remoteParticipants.count + 1)")
                }.font(.subheadline).foregroundStyle(.secondary)
                ForEach(Array(room.remoteParticipants.values).sorted { ($0.name ?? "") < ($1.name ?? "") }, id: \.identity) {
                    ParticipantTile(participant: $0, local: false)
                }
                ParticipantTile(participant: room.localParticipant, local: true)
                if room.remoteParticipants.isEmpty {
                    Text("Ожидаем собеседника").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(model.requests) { request in
                    VStack(alignment: .leading, spacing: 8) {
                        Label(request.name, systemImage: "person.crop.circle.badge.clock")
                        HStack {
                            Button("Разрешить") { Task { await model.decide(request, admit: true) } }
                            Button("Отклонить", role: .destructive) { Task { await model.decide(request, admit: false) } }
                        }.buttonStyle(.bordered)
                    }
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) {
                    HStack { microphone; camera }
                    HStack { speaker; translator; leave }
                }
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity).background(.bar)
        }
        .onChange(of: room.connectionState) { _, state in
            if state == .disconnected { Task { await model.leave() } }
        }
    }

    @ViewBuilder private var actions: some View {
        microphone; camera; speaker; translator; leave
    }

    private var microphone: some View {
        Button {
            Task { await model.toggleMicrophone() }
        } label: { actionLabel("Микрофон", model.useMic ? "mic.fill" : "mic.slash") }
        .disabled(model.changingAudio)
        .accessibilityValue(model.useMic ? "Включён" : "Выключен")
    }

    private var camera: some View {
        Button {
            Task { await model.toggleCamera() }
        } label: { actionLabel("Камера", model.useCamera ? "video.fill" : "video.slash") }
        .disabled(model.changingVideo)
        .accessibilityValue(model.useCamera ? "Включена" : "Выключена")
    }

    private var speaker: some View {
        Button { model.speaker.toggle() } label: {
            actionLabel("Динамик", model.speaker ? "speaker.wave.2.fill" : "speaker.wave.1")
        }.accessibilityValue(model.speaker ? "Предпочтителен" : "Системный маршрут")
    }

    private var translator: some View {
        Button { showVoice = true } label: {
            actionLabel("Перевод", model.settings.enabled ? "waveform.circle.fill" : "waveform.circle")
        }.disabled(!model.translatorAvailable)
    }

    private var leave: some View {
        Button(role: .destructive) { Task { await model.leave() } } label: {
            actionLabel("Выйти", "phone.down.fill")
        }
    }

    private func actionLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.body)
            Text(title).font(.caption2).fixedSize()
        }.frame(minHeight: 44).accessibilityElement(children: .ignore).accessibilityLabel(title)
    }
}

private struct ParticipantTile: View {
    @ObservedObject var participant: Participant
    let local: Bool

    var body: some View {
        let name = (participant.name?.isEmpty == false ? participant.name : nil) ?? "Участник"
        let publication = participant.videoTracks.first { !$0.isMuted && $0.track is VideoTrack }
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemGroupedBackground))
            if let track = publication?.track as? VideoTrack {
                SwiftUIVideoView(track, layoutMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 46)).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
            Text(local ? "\(name) · Вы" : name)
                .font(.subheadline.weight(.semibold))
                .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(10)
        }.aspectRatio(16/9, contentMode: .fit).accessibilityElement(children: .combine)
    }
}
