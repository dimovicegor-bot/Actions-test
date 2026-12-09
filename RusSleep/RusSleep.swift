import SwiftUI
import AVFoundation
import UserNotifications
import UIKit

private let accent = Color(red: 0.62, green: 0.35, blue: 1)
private let surface = Color(red: 0.09, green: 0.09, blue: 0.15)
private let bg = Color(red: 0.045, green: 0.045, blue: 0.08)
private func clock(_ t: Double) -> String {
    let n = Int(max(0, t.isFinite ? t : 0))
    return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
}
private func minutes(_ t: Double) -> String {
    let n = Int(max(0, t.isFinite ? t : 0)) / 60
    return "\(n / 60) ч \(n % 60) мин"
}
struct Clip: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var start: Double
    var end: Double
    var peak: Double
}
struct Night: Codable, Identifiable, Sendable {
    var id = UUID()
    var start: Date
    var finish: Date?
    var duration: Double = 0
    var clips: [Clip] = []
    var analyzed = false
}
enum Disk {
    static var folder: URL {
        var url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("RusSleep", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }
    static var index: URL { folder.appendingPathComponent("nights.json") }
    static func audio(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".m4a") }
    static func scan(_ id: UUID, threshold: Double) throws -> (Double, [Clip]) {
        let f = try AVAudioFile(forReading: audio(id), commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = f.processingFormat.sampleRate
        let duration = Double(f.length) / rate
        let chunk = AVAudioFrameCount(max(1, Int(rate * 0.25)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: chunk) else { throw CocoaError(.fileReadUnknown) }
        var events: [Clip] = []
        var start: Double? = nil
        var last: Double = 0
        var peak: Double = -100
        func close() {
            if let s = start, last - s >= 0.45 {
                let left = max(0, s - 0.75), right = min(duration, last + 1)
                if let p = events.last, left <= p.end {
                    events[events.count - 1] = Clip(start: p.start, end: max(p.end, right), peak: max(p.peak, peak))
                } else { events.append(Clip(start: left, end: right, peak: peak)) }
            }
            start = nil
            peak = -100
        }
        while f.framePosition < f.length {
            let time = Double(f.framePosition) / rate
            try f.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(chunk), f.length - f.framePosition)))
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            guard let samples = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
            var sum = 0.0
            let channels = Int(buffer.format.channelCount)
            for c in 0..<channels {
                for i in 0..<count { let x = Double(samples[c][i]); sum += x*x }
            }
            let db = max(-100, 20 * log10(max(0.00001, sqrt(sum / Double(count * channels)))))
            if db >= threshold {
                if start == nil { start = time }
                last = time + Double(count)/rate
                peak = max(peak, db)
            } else if start != nil && time - last > 1.5 { close() }
        }
        close()
        return (duration, events)
    }
    static func export(_ id: UUID, clip: Clip) throws -> URL {
        let f = try AVAudioFile(forReading: audio(id), commonFormat: .pcmFormatFloat32, interleaved: false)
        let fmt = f.processingFormat
        let first = min(f.length, max(0, Int64(clip.start * fmt.sampleRate)))
        let last = min(f.length, max(first, Int64(clip.end * fmt.sampleRate)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RusSleep-" + clip.id.uuidString + ".caf")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let output = try AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32768) else { throw CocoaError(.fileWriteUnknown) }
        f.framePosition = first
        while f.framePosition < last {
            try f.read(into: b, frameCount: AVAudioFrameCount(min(Int64(32768), last - f.framePosition)))
            if b.frameLength == 0 { break }
            try output.write(from: b)
        }
        return url
    }
}
@MainActor final class SleepStore: ObservableObject {
    @Published var nights: [Night] = []
    @Published var active: Night?
    @Published var elapsed: Double = 0
    @Published var meter: Double = 0
    @Published var analyzing: Set<UUID> = []
    @Published var error: String?
    @Published var playing: UUID?
    @Published var position: Double = 0
    @Published var ambient: String?
    @Published var threshold: Double = -36 { didSet { UserDefaults.standard.set(threshold, forKey: "threshold") } }
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var noisePlayer: AVAudioPlayer?
    private var timer: Timer?
    private var playbackTimer: Timer?
    private var playbackEnd = 0.0
    init() {
        if let data = try? Data(contentsOf: Disk.index), let saved = try? JSONDecoder().decode([Night].self, from: data) { nights = saved }
        if let value = UserDefaults.standard.object(forKey: "threshold") as? Double { threshold = value }
        for i in nights.indices where nights[i].finish == nil { nights[i].finish = Date() }
        persist()
    }
    private func persist() {
        do { try JSONEncoder().encode(nights).write(to: Disk.index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch { self.error = "Не удалось сохранить историю: " + error.localizedDescription }
    }
    func begin() {
        guard active == nil else { return }
        AVAudioApplication.requestRecordPermission { allowed in
            Task { @MainActor in
                guard allowed else { self.error = "Разреши доступ к микрофону в настройках iPhone."; return }
                self.startRecording()
            }
        }
    }
    private func startRecording() {
        guard active == nil else { return }
        stopPlayback()
        stopNoise()
        let night = Night(start: Date())
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000]
            let rec = try AVAudioRecorder(url: Disk.audio(night.id), settings: settings)
            rec.isMeteringEnabled = true
            guard rec.prepareToRecord(), rec.record() else { throw CocoaError(.fileWriteUnknown) }
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: Disk.audio(night.id).path)
            recorder = rec
            active = night
            nights.insert(night, at: 0)
            elapsed = 0
            persist()
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        } catch { self.error = "Не удалось начать запись: " + error.localizedDescription; try? AVAudioSession.sharedInstance().setActive(false) }
    }
    private func tick() {
        guard let rec = recorder, let night = active else { return }
        if !rec.isRecording { stop(); error = "Запись прервана системой. Проверь сохранённую часть в журнале."; return }
        elapsed = Date().timeIntervalSince(night.start)
        rec.updateMeters()
        meter = max(0, min(1, (Double(rec.averagePower(forChannel: 0)) + 60)/60))
    }
    func stop() {
        guard var night = active else { return }
        timer?.invalidate(); timer = nil
        recorder?.stop(); recorder = nil
        active = nil
        meter = 0
        night.finish = Date()
        night.duration = max(0, Date().timeIntervalSince(night.start))
        if let i = nights.firstIndex(where: { $0.id == night.id }) { nights[i] = night }
        persist()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        analyze(night.id)
    }
    func analyze(_ id: UUID) {
        guard active?.id != id, !analyzing.contains(id) else { return }
        analyzing.insert(id)
        let db = threshold
        Task {
            defer { analyzing.remove(id) }
            do {
                let result = try await Task.detached(priority: .utility) { try Disk.scan(id, threshold: db) }.value
                if let i = nights.firstIndex(where: { $0.id == id }) {
                    nights[i].duration = result.0; nights[i].clips = result.1; nights[i].analyzed = true; persist()
                }
            } catch { self.error = "Не удалось проанализировать запись: " + error.localizedDescription }
        }
    }
    func play(_ night: Night, clip: Clip? = nil) {
        guard active == nil else { error = "Сначала останови запись."; return }
        let key = clip?.id ?? night.id
        if playing == key { stopPlayback(); return }
        stopNoise(); stopPlayback()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: Disk.audio(night.id))
            p.currentTime = clip?.start ?? 0
            playbackEnd = clip?.end ?? p.duration
            guard p.play() else { throw CocoaError(.fileReadUnknown) }
            player = p; playing = key; position = p.currentTime
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let p = self.player else { return }
                    self.position = p.currentTime
                    if p.currentTime >= self.playbackEnd || !p.isPlaying { self.stopPlayback() }
                }
            }
        } catch { self.error = "Не удалось воспроизвести: " + error.localizedDescription }
    }
    func stopPlayback() {
        playbackTimer?.invalidate(); playbackTimer = nil
        player?.stop(); player = nil; playing = nil; position = 0
        if active == nil && ambient == nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
    func remove(_ night: Night) {
        guard active?.id != night.id, !analyzing.contains(night.id) else { return }
        stopPlayback()
        do {
            if FileManager.default.fileExists(atPath: Disk.audio(night.id).path) { try FileManager.default.removeItem(at: Disk.audio(night.id)) }
            nights.removeAll { $0.id == night.id }; persist()
        } catch { self.error = error.localizedDescription }
    }
    func share(_ night: Night, _ clip: Clip) {
        Task {
            do {
                let url = try await Task.detached(priority: .utility) { try Disk.export(night.id, clip: clip) }.value
                presentShare(url)
            } catch { self.error = error.localizedDescription }
        }
    }
    func presentShare(_ url: URL) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first(where: {$0.activationState == .foregroundActive}),
              var top = scene.windows.first(where: {$0.isKeyWindow})?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top.view
        top.present(vc, animated: true)
    }
    func noise(_ kind: String) {
        if ambient == kind { stopNoise(); return }
        guard active == nil else { error = "Звуки отключены во время записи, чтобы не искажать анализ."; return }
        stopPlayback(); stopNoise()
        do {
            let rate = 22050.0
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 220500),
                  let samples = b.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
            b.frameLength = b.frameCapacity
            var low: Float = 0
            for i in 0..<Int(b.frameLength) {
                let white = Float.random(in: -1...1)
                low = low * 0.98 + white * 0.02
                let t = Double(i)/rate
                let fade = Float(min(1, min(t, 10-t)*8))
                var sample: Float
                switch kind {
                case "Белый шум": sample = white * 0.13
                case "Дождь": sample = (white * 0.12 + low * 0.65)
                case "Океан": sample = low * Float(0.5 + 0.4 * sin(t * .pi / 5)) * 2
                default: sample = low * 2.2
                }
                samples[0][i] = sample * fade
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ambient.caf")
            try? FileManager.default.removeItem(at: url)
            do { let f = try AVAudioFile(forWriting: url, settings: fmt.settings); try f.write(from: b) }
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.numberOfLoops = -1; p.volume = 0.7
            guard p.play() else { throw CocoaError(.fileReadUnknown) }
            noisePlayer = p; ambient = kind
        } catch { self.error = error.localizedDescription }
    }
    func stopNoise() {
        noisePlayer?.stop(); noisePlayer = nil; ambient = nil
        if active == nil && playing == nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
    func alarm(hour: Int, minute: Int, enabled: Bool) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["russleep-alarm"])
        guard enabled else { return }
        Task {
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else { error = "Включи уведомления RusSleep в настройках."; return }
                let c = UNMutableNotificationContent()
                c.title = "Доброе утро"; c.body = "Пора просыпаться"; c.sound = .default
                let trigger = UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: hour, minute: minute), repeats: true)
                try await center.add(UNNotificationRequest(identifier: "russleep-alarm", content: c, trigger: trigger))
            } catch { self.error = error.localizedDescription }
        }
    }
}
struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { content.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(surface, in: RoundedRectangle(cornerRadius: 22)) }
}
struct Wave: View {
    let clips: [Clip]
    let duration: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08)).frame(height: 4)
                ForEach(clips) { clip in
                    let x = CGFloat(clip.start / max(1, duration)) * geo.size.width
                    let w = max(2, CGFloat((clip.end - clip.start) / max(1, duration)) * geo.size.width)
                    let h = CGFloat(max(0.12, min(1, (clip.peak + 55)/55))) * geo.size.height
                    RoundedRectangle(cornerRadius: 2).fill(accent.gradient).frame(width: min(w, max(0, geo.size.width-x)), height: h).offset(x: x)
                }
            }
        }.frame(height: 56).accessibilityLabel("Звуковые события за ночь")
    }
}
struct Dial: View {
    var bed: Int
    var wake: Int
    var recording: Bool
    var elapsed: Double
    var meter: Double
    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let portion = Double((wake - bed + 1440) % 1440) / 1440
            ZStack {
                Circle().fill(Color(red: 0.08, green: 0.09, blue: 0.15))
                Circle().strokeBorder(.white.opacity(0.06), lineWidth: 17)
                ForEach(0..<48, id: \.self) { i in
                    Capsule().fill(.white.opacity(i % 12 == 0 ? 0.75 : 0.16)).frame(width: i % 12 == 0 ? 2 : 1, height: i % 12 == 0 ? 11 : 5).offset(y: -size*0.42).rotationEffect(.degrees(Double(i)*7.5))
                }
                Circle().trim(from: 0, to: recording ? max(0.02, min(1,meter)) : max(0.01,portion))
                    .stroke(AngularGradient(colors: [Color.purple, accent, Color.blue, accent], center: .center), style: StrokeStyle(lineWidth: 13, lineCap: .round))
                    .rotationEffect(.degrees(recording ? -90 : Double(bed)*0.25 - 90)).padding(8)
                if recording {
                    VStack(spacing: 8) { Image(systemName: "mic.fill").font(.title2).foregroundStyle(accent); Text(clock(elapsed)).font(.system(size: 36, weight: .semibold, design: .rounded)).monospacedDigit(); Text("Идёт запись").font(.caption).foregroundStyle(.secondary) }
                } else {
                    ForEach([0,6,12,18], id: \.self) { h in
                        Text("\(h)").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.8)).offset(x: CGFloat(sin(Double(h)*Double.pi/12))*size*0.31, y: -CGFloat(cos(Double(h)*Double.pi/12))*size*0.31)
                    }
                    VStack(spacing: 7) { Image(systemName: "moon.stars.fill").font(.system(size: 26)).foregroundStyle(accent); Text(minutes(portion*86400)).font(.title3.bold()); Text("Цель сна").font(.caption).foregroundStyle(.secondary) }
                }
            }.frame(width: size, height: size).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.aspectRatio(1, contentMode: .fit)
    }
}
struct RootView: View {
    @StateObject private var store = SleepStore()
    @AppStorage("bed") private var bed = 23*60+30
    @AppStorage("wake") private var wake = 7*60+20
    @AppStorage("alarm") private var alarm = false
    @AppStorage("routine") private var routine = 0
    @State private var tab = 0
    @State private var statistics = false
    @State private var selected: UUID?
    @State private var editTime: String?
    @State private var confirmStop = false
    @State private var deleting: Night?
    private let tabs = ["Сон", "Звуки", "Программа", "Журнал", "Профиль"]
    private let icons = ["bed.double.fill", "waveform", "sparkles", "chart.bar.xaxis", "person.crop.circle"]
    private var finished: [Night] { store.nights.filter { $0.id != store.active?.id } }
    private var night: Night? { finished.first(where: {$0.id == selected}) ?? finished.first }
    private func time(_ m: Int) -> String { String(format:"%02d:%02d",m/60,m%60) }
    private func dateBinding(_ isBed: Bool) -> Binding<Date> {
        Binding(get: {
            let m = isBed ? bed : wake
            return Calendar.current.date(bySettingHour: m/60, minute: m%60, second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour,.minute], from:d)
            let m = (c.hour ?? 0)*60+(c.minute ?? 0)
            if isBed { bed = m } else { wake = m; store.alarm(hour: wake/60, minute: wake%60, enabled: alarm) }
        })
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch tab {
                    case 0: home
                    case 1: sounds
                    case 2: program
                    case 3: journal
                    default: profile
                    }
                }.padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 24)
            }.defaultScrollAnchor(.top)
            HStack(spacing: 0) {
                ForEach(0..<5, id: \.self) { i in
                    Button { tab = i } label: {
                        VStack(spacing: 5) { Image(systemName: icons[i]).font(.system(size: 19, weight: .semibold)); Text(tabs[i]).font(.system(size: 10, weight: .medium)) }
                            .frame(maxWidth: .infinity).padding(.vertical, 11).foregroundStyle(tab == i ? accent : .white.opacity(0.55))
                    }.buttonStyle(.plain)
                }
            }.background(.ultraThinMaterial, in: Capsule()).padding(.horizontal, 12).padding(.bottom, 5)
        }.background {
            LinearGradient(colors: [Color(red:0.075,green:0.13,blue:0.24), bg, bg], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
        }.preferredColorScheme(.dark)
        .alert("RusSleep", isPresented: Binding(get: {store.error != nil}, set: {if !$0 {store.error = nil}})) { Button("OK") {store.error = nil} } message: {Text(store.error ?? "")}
        .confirmationDialog("Завершить запись сна?", isPresented: $confirmStop, titleVisibility: .visible) { Button("Завершить и сохранить") {store.stop(); selected = nil; tab = 3}; Button("Продолжить запись", role: .cancel) {} }
        .confirmationDialog("Удалить запись без возможности восстановления?", isPresented: Binding(get: {deleting != nil}, set: {if !$0 {deleting = nil}}), titleVisibility: .visible) { Button("Удалить", role:.destructive) {if let n = deleting {store.remove(n)}; deleting = nil}; Button("Отмена", role:.cancel) {deleting = nil} }
        .sheet(isPresented: Binding(get: {editTime != nil}, set: {if !$0 {editTime = nil}})) {
            VStack(spacing: 24) {
                Text(editTime == "bed" ? "Время отхода ко сну" : "Будильник").font(.title2.bold())
                DatePicker("", selection: dateBinding(editTime == "bed"), displayedComponents: .hourAndMinute).datePickerStyle(.wheel).labelsHidden()
                if editTime != "bed" { Toggle("Уведомление о пробуждении", isOn: $alarm).onChange(of: alarm) { _, value in store.alarm(hour: wake/60, minute: wake%60, enabled: value) }.tint(accent) }
                Button {editTime = nil} label: { Text("Сохранить").fontWeight(.semibold).frame(maxWidth:.infinity).padding(16).background(.white, in: Capsule()).foregroundStyle(.black) }
                Spacer()
            }.padding(24).presentationDetents([.medium,.large]).preferredColorScheme(.dark)
        }
    }
    private var home: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack { VStack(alignment: .leading, spacing: 4) {Text("Трекер сна").font(.title2.bold()); Text("RusSleep").font(.caption).foregroundStyle(.secondary)}; Spacer(); Image(systemName:"moon.stars.fill").font(.title).foregroundStyle(accent) }
            Dial(bed: bed,wake: wake,recording: store.active != nil,elapsed:store.elapsed,meter:store.meter).padding(.horizontal, 7)
            if store.active != nil {
                Panel { VStack(alignment: .leading, spacing: 10) { Label("Микрофон активен", systemImage:"mic.fill").foregroundStyle(accent); ProgressView(value: store.meter).tint(accent); Text("Можно заблокировать экран. Не закрывай приложение принудительно.").font(.footnote).foregroundStyle(.secondary) } }
            } else {
                timeRow("Время отхода ко сну", value: time(bed), kind:"bed")
                timeRow("Будильник", value:alarm ? time(wake) : "\(time(wake)) · выкл.", kind:"wake")
            }
            Button {if store.active == nil {store.begin()} else {confirmStop = true}} label: {
                Text(store.active == nil ? "Засыпайте сейчас" : "Завершить запись").font(.system(size: 17,weight:.bold)).frame(maxWidth:.infinity).padding(18).background(.white,in:Capsule()).foregroundStyle(.black)
            }.buttonStyle(.plain)
            Text("Без подписок. Все записи доступны в журнале.").font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity)
        }
    }
    private func timeRow(_ title: String, value: String, kind: String) -> some View {
        Button {editTime = kind} label: {HStack {Text(title).foregroundStyle(.white.opacity(0.8));Spacer(); Text(value).fontWeight(.semibold);Image(systemName:"pencil").font(.caption).foregroundStyle(.secondary)}.font(.subheadline).padding(.vertical,9)}.buttonStyle(.plain)
    }
    private var sounds: some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Звуки сна").font(.largeTitle.bold())
            Panel { VStack(alignment:.leading,spacing:10) {Image(systemName:"moon.haze.fill").font(.largeTitle).foregroundStyle(accent); Text("Время расслабиться").font(.title2.bold()); Text("Звуки генерируются на устройстве.").font(.subheadline).foregroundStyle(.secondary)} }
            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:12) {
                ForEach(["Дождь","Океан","Белый шум","Мягкий шум"],id:\.self) { name in
                    Button {store.noise(name)} label: {
                        VStack(alignment:.leading,spacing:14) {
                            Image(systemName:name == "Дождь" ? "cloud.rain.fill" : name == "Океан" ? "water.waves" : "waveform").font(.system(size:32)).foregroundStyle(accent)
                            Spacer(minLength:12)
                            HStack {Text(name).font(.subheadline.bold());Spacer();Image(systemName:store.ambient == name ? "pause.circle.fill" : "play.circle.fill").font(.title2)}
                        }.padding(16).frame(height:138).frame(maxWidth:.infinity,alignment:.leading).background(LinearGradient(colors:[accent.opacity(0.25),surface],startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:20))
                    }.buttonStyle(.plain)
                }
            }
            if let name = store.ambient {Panel {HStack {Text(name);Spacer();Button("Остановить") {store.stopNoise()}.foregroundStyle(accent)}}}
        }
    }
    private var program: some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Программа").font(.largeTitle.bold())
            Panel {VStack(alignment:.leading,spacing:12) {Image(systemName:"moon.stars").font(.largeTitle).foregroundStyle(accent);Text("Вечерний ритуал").font(.title2.bold());Text("Небольшая последовательность для подготовки ко сну.").foregroundStyle(.secondary);ProgressView(value:Double(routine.nonzeroBitCount),total:4).tint(accent)}}
            ForEach(Array(["Приглушить свет","Подготовить спальню","Отложить телефон","Начать запись сна"].enumerated()),id:\.offset) { i,item in
                Button {routine ^= (1<<i)} label: {Panel {HStack {Image(systemName:routine & (1<<i) != 0 ? "checkmark.circle.fill":"circle").foregroundStyle(accent);Text(item);Spacer()}}}.buttonStyle(.plain)
            }
            Button("Сбросить") {routine=0}.foregroundStyle(accent)
        }
    }
    private var journal: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(spacing:18) {Button {statistics=false} label:{Text("Журнал").font(.title2.bold()).foregroundStyle(statistics ? Color.secondary : Color.white)};Button {statistics=true} label:{Text("Статистика").font(.title3.bold()).foregroundStyle(statistics ? Color.white : Color.secondary)};Spacer()}
            if statistics {stats} else {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:10) {
                        ForEach(finished) { n in
                            Button {selected=n.id;store.stopPlayback()} label: {
                                VStack(spacing:6) {Text(n.start.formatted(.dateTime.weekday(.abbreviated))).font(.caption2);Text(n.start.formatted(.dateTime.day())).font(.headline)}
                                    .frame(width:47,height:60).background(night?.id == n.id ? accent.opacity(0.65):surface,in:RoundedRectangle(cornerRadius:16))
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if let n=night {nightDetails(n)} else {Panel {VStack(alignment:.leading,spacing:8) {Image(systemName:"moon.zzz").font(.largeTitle).foregroundStyle(accent);Text("Пока нет записей").font(.title2.bold());Text("Начни первую сессию сна на главном экране.").foregroundStyle(.secondary)}}}
            }
        }
    }
    private func nightDetails(_ n: Night) -> some View {
        VStack(alignment:.leading,spacing:16) {
            VStack(alignment:.leading,spacing:12) {
                Text(n.start.formatted(date:.abbreviated,time:.omitted)).font(.subheadline)
                Text(minutes(n.duration)).font(.system(size:42,weight:.bold,design:.rounded))
                Text("Продолжительность записи").font(.subheadline)
                HStack {Label(n.start.formatted(date:.omitted,time:.shortened),systemImage:"moon");Spacer();Label(n.finish?.formatted(date:.omitted,time:.shortened) ?? "—",systemImage:"sun.max")}
            }.padding(20).frame(maxWidth:.infinity,alignment:.leading).background(LinearGradient(colors:[Color.blue.opacity(0.7),accent.opacity(0.65),surface],startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:24))
            Panel {VStack(alignment:.leading,spacing:10) {Text("Звуки за ночь").font(.headline);Wave(clips:n.clips,duration:n.duration);HStack {Text("Начало");Spacer();Text("Конец")}.font(.caption2).foregroundStyle(.secondary);Text("График обнаруженных звуков, не медицинские фазы сна.").font(.caption).foregroundStyle(.secondary)}}
            HStack {Text("Фрагменты").font(.title3.bold());Spacer();Text("\(n.clips.count) · без лимита").font(.caption).foregroundStyle(accent)}
            if store.analyzing.contains(n.id) {HStack {ProgressView().tint(accent);Text("Анализ аудио…").font(.subheadline)}.padding()}
            else if !n.analyzed {Button("Проанализировать запись") {store.analyze(n.id)}.foregroundStyle(accent)}
            else if n.clips.isEmpty {Text("Громких фрагментов не обнаружено. Можно прослушать всю запись.").foregroundStyle(.secondary).font(.subheadline)}
            ForEach(n.clips) { c in
                Panel {HStack(spacing:12) {
                    Button {store.play(n,clip:c)} label:{Image(systemName:store.playing==c.id ? "pause.circle.fill":"play.circle.fill").font(.system(size:34)).foregroundStyle(accent)}.buttonStyle(.plain)
                    VStack(alignment:.leading,spacing:6) {
                        Text("Звуковой фрагмент").font(.subheadline.bold())
                        Text("\(clock(c.start)) · \(Int(c.end-c.start)) сек").font(.caption).foregroundStyle(.secondary)
                        if store.playing == c.id {ProgressView(value:max(0,min(1,(store.position-c.start)/max(0.1,c.end-c.start)))).tint(accent)}
                        else {Wave(clips:[Clip(start:0,end:max(1,c.end-c.start),peak:c.peak)],duration:max(1,c.end-c.start)).frame(height:10)}
                    }
                    Spacer(minLength:0)
                    Button {store.share(n,c)} label:{Image(systemName:"square.and.arrow.up").foregroundStyle(.secondary)}.buttonStyle(.plain)
                }}
            }
            Panel {VStack(spacing:16) {
                Button {store.play(n)} label:{HStack {Label(store.playing==n.id ? "Остановить запись":"Вся запись",systemImage:store.playing==n.id ? "pause.fill":"play.fill");Spacer();Text(clock(n.duration)).font(.caption)}}.foregroundStyle(accent)
                if store.playing==n.id {ProgressView(value:max(0,min(1,store.position/max(1,n.duration)))).tint(accent)}
                Button {store.presentShare(Disk.audio(n.id))} label:{Label("Экспорт всей записи",systemImage:"square.and.arrow.up").frame(maxWidth:.infinity,alignment:.leading)}.foregroundStyle(.white)
                Button(role:.destructive) {deleting=n} label:{Label("Удалить ночь",systemImage:"trash").frame(maxWidth:.infinity,alignment:.leading)}
            }}
        }
    }
    private var stats: some View {
        VStack(alignment:.leading,spacing:18) {
            let records=finished.filter{$0.analyzed}
            let average=records.isEmpty ? 0:records.reduce(0){$0+$1.duration}/Double(records.count)
            Panel {VStack(alignment:.leading,spacing:8){Text("Средняя длительность записи").foregroundStyle(.secondary);Text(minutes(average)).font(.largeTitle.bold());Text("\(records.count) проанализированных ночей").font(.caption)}}
            Panel {VStack(alignment:.leading,spacing:12){Text("Последние 7 ночей").font(.headline)
                ForEach(Array(records.prefix(7))) { n in
                    HStack {Text(n.start.formatted(.dateTime.day().month())).font(.caption).frame(width:55,alignment:.leading);GeometryReader {g in Capsule().fill(accent.gradient).frame(width:max(2,min(g.size.width,g.size.width*CGFloat(n.duration/36000))))}.frame(height:12);Text(minutes(n.duration)).font(.caption).frame(width:80,alignment:.trailing)}
                }
                if records.isEmpty {Text("Данных пока нет").foregroundStyle(.secondary)}
            }}
            Panel {VStack(alignment:.leading,spacing:8){Text("Звуковые события").foregroundStyle(.secondary);Text("\(records.reduce(0){$0+$1.clips.count})").font(.largeTitle.bold());Text("Количество обнаруженных звуков, без определения медицинских показателей.").font(.caption).foregroundStyle(.secondary)}}
        }
    }
    private var profile: some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Профиль").font(.largeTitle.bold())
            Panel {HStack {Image(systemName:"moon.stars.circle.fill").font(.system(size:54)).foregroundStyle(accent);VStack(alignment:.leading){Text("RusSleep").font(.title2.bold());Text("Все функции бесплатны").font(.caption).foregroundStyle(.secondary)};Spacer()}}
            Panel {VStack(alignment:.leading,spacing:16){Text("Настройки сна").font(.headline);timeRow("Отход ко сну",value:time(bed),kind:"bed");timeRow("Будильник",value:time(wake),kind:"wake");Toggle("Уведомление о пробуждении",isOn:$alarm).tint(accent).onChange(of:alarm){_,v in store.alarm(hour:wake/60,minute:wake%60,enabled:v)};Text("Будильник работает как обычное уведомление iOS; звук зависит от настроек телефона.").font(.caption).foregroundStyle(.secondary)}}
            Panel {VStack(alignment:.leading,spacing:12){Text("Чувствительность записи").font(.headline);Slider(value:$store.threshold,in:-55 ... -20,step:1).tint(accent);HStack{Text("Больше звуков");Spacer();Text("Меньше звуков")}.font(.caption).foregroundStyle(.secondary);Text("Порог: \(Int(store.threshold)) dBFS").font(.caption);Text("Настройка влияет на следующий анализ, исходное аудио не изменяется.").font(.caption).foregroundStyle(.secondary)}}
            Panel {VStack(alignment:.leading,spacing:8){Text("Конфиденциальность").font(.headline);Text("Записи остаются на устройстве. Приложение не отправляет их на сервер. Анализ по громкости не является медицинской диагностикой.").font(.subheadline).foregroundStyle(.secondary)}}
        }
    }
}
@main struct RusSleepApp: App {
    var body: some Scene {WindowGroup {RootView()}}
}
