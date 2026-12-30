import Foundation
import UIKit
import AVFoundation
import Speech
import SwiftUI
import Translation
import Capacitor

// ShadowNative: local Capacitor plugin for Shadowing ألماني v1.
// - transcribeFile: SFSpeechRecognizer de-DE (on-device when supported),
//   returns word segments with timestamps for sentence cutting + scoring.
// - translateBatch: iOS Translation framework de -> ar (on-device).
// - recordStart/recordStop: microphone recording (m4a) returned as base64.
// - fetchText: generic GET (Wiktionary) without CORS limits.
// - downloadFile: direct audio/podcast link -> base64 for IndexedDB storage.
// Everything is free and on-device; no API key, no server.

@objc(ShadowNativePlugin)
public class ShadowNativePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "ShadowNativePlugin"
    public let jsName = "ShadowNative"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "transcribeFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "translateBatch", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "recordStart", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "recordStop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "fetchText", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "fetchJSON", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "downloadFile", returnType: CAPPluginReturnPromise)
    ]

    private var translationModel: ShadowTranslationModel?
    private var translationHost: UIViewController?
    private var speechTask: SFSpeechRecognitionTask?
    private var micRecorder: AVAudioRecorder?
    private var micFileURL: URL?
    private var micStartedAt = Date()

    // MARK: - Transcription (Speech framework, de-DE)

    @objc func transcribeFile(_ call: CAPPluginCall) {
        guard let base64 = call.getString("base64"),
              let data = Data(base64Encoded: base64), !data.isEmpty else {
            call.reject("لا يوجد ملف صوت للتفريغ. / No audio data to transcribe.")
            return
        }
        let ext = (call.getString("ext") ?? "m4a").lowercased()
        let safeExt = ["mp3", "m4a", "wav", "aac", "mp4", "mov", "caf", "aiff"].contains(ext) ? ext : "m4a"
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("shadow-transcribe-\(UUID().uuidString)")
            .appendingPathExtension(safeExt)
        do {
            try data.write(to: file)
        } catch {
            call.reject("تعذّر حفظ الملف مؤقتًا. / Could not save temporary file.")
            return
        }

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard let self = self else { return }
            guard status == .authorized else {
                try? FileManager.default.removeItem(at: file)
                call.reject("التعرف على الكلام مش مسموح. فعّله من إعدادات iOS. / Speech recognition not authorized. Please allow it in iOS Settings.")
                return
            }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE")), recognizer.isAvailable else {
                try? FileManager.default.removeItem(at: file)
                call.reject("التعرف على الألماني مش متاح على الجهاز ده. / German speech recognition is not available on this device.")
                return
            }
            let request = SFSpeechURLRecognitionRequest(url: file)
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }

            var segmentsByTime: [Int: [String: Any]] = [:]
            var finished = false
            let lock = NSLock()

            func finish(_ errorMessage: String?) {
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                let segments = segmentsByTime.values.sorted {
                    (($0["start"] as? Double) ?? 0) < (($1["start"] as? Double) ?? 0)
                }
                lock.unlock()
                self.speechTask?.cancel()
                self.speechTask = nil
                try? FileManager.default.removeItem(at: file)
                if segments.isEmpty {
                    call.reject(errorMessage ?? "ما سمعتش كلام ألماني في الملف. جرّب ملف فيه كلام واضح. / No German speech recognized. Try a file with clear speech.")
                } else {
                    call.resolve([
                        "segments": segments,
                        "onDevice": recognizer.supportsOnDeviceRecognition,
                        "warning": errorMessage ?? ""
                    ])
                }
            }

            let asset = AVURLAsset(url: file)
            Task {
                var seconds = 0.0
                if let duration = try? await asset.load(.duration) {
                    seconds = CMTimeGetSeconds(duration)
                }
                let timeout = min(900.0, max(90.0, seconds * 2.0 + 30.0))
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    finish("التفريغ خد وقت طويل ووقف. جرّب ملف أقصر. / Transcription timed out. Try a shorter file.")
                }
            }

            self.speechTask = recognizer.recognitionTask(with: request) { result, error in
                if let result = result {
                    lock.lock()
                    for segment in result.bestTranscription.segments {
                        let key = Int((segment.timestamp * 100).rounded())
                        segmentsByTime[key] = [
                            "text": segment.substring,
                            "start": segment.timestamp,
                            "duration": segment.duration
                        ]
                    }
                    lock.unlock()
                    if result.isFinal {
                        finish(nil)
                        return
                    }
                }
                if let error = error {
                    finish("التفريغ فشل: \(error.localizedDescription) / Transcription failed.")
                }
            }
        }
    }

    // MARK: - Translation (Translation framework, de -> ar, on-device)

    @objc func translateBatch(_ call: CAPPluginCall) {
        let texts = call.getArray("texts", String.self) ?? []
        if texts.isEmpty {
            call.resolve(["translations": [String]()])
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let presenter = self.bridge?.viewController else {
                call.reject("الترجمة مش متاحة دلوقتي. / Translation unavailable.")
                return
            }
            let model = ShadowTranslationModel(texts: texts) { [weak self] translations, errorMessage in
                DispatchQueue.main.async {
                    self?.translationHost?.dismiss(animated: true)
                    self?.translationHost = nil
                    self?.translationModel = nil
                    if let translations = translations {
                        call.resolve(["translations": translations])
                    } else {
                        call.reject(errorMessage ?? "الترجمة فشلت. / Translation failed.")
                    }
                }
            }
            let host = UIHostingController(rootView: ShadowTranslationHostView(model: model))
            host.modalPresentationStyle = .formSheet
            host.isModalInPresentation = true
            self.translationModel = model
            self.translationHost = host
            presenter.present(host, animated: true) {
                model.configuration = TranslationSession.Configuration(
                    source: Locale.Language(identifier: "de"),
                    target: Locale.Language(identifier: "ar")
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak model] in
                model?.finish(nil, "الترجمة خدت وقت طويل. نزّل حزم اللغة الألماني والعربي وجرّب تاني. / Translation timed out. Please download the language packs and try again.")
            }
        }
    }

    // MARK: - Microphone recording

    @objc func recordStart(_ call: CAPPluginCall) {
        guard micRecorder == nil else {
            call.reject("التسجيل شغال أصلًا. / Recording already in progress.")
            return
        }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard granted else {
                    call.reject("الميكروفون مش مسموح. فعّله من إعدادات iOS. / Microphone not authorized. Please allow it in iOS Settings.")
                    return
                }
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                    try session.setActive(true)
                    let file = FileManager.default.temporaryDirectory
                        .appendingPathComponent("shadow-rec-\(UUID().uuidString)")
                        .appendingPathExtension("m4a")
                    let settings: [String: Any] = [
                        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                        AVSampleRateKey: 44100.0,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
                    ]
                    let recorder = try AVAudioRecorder(url: file, settings: settings)
                    recorder.isMeteringEnabled = true
                    guard recorder.record() else {
                        call.reject("تعذّر بدء التسجيل. / Could not start recording.")
                        return
                    }
                    self.micRecorder = recorder
                    self.micFileURL = file
                    self.micStartedAt = Date()
                    call.resolve(["recording": true])
                } catch {
                    call.reject("تعذّر بدء التسجيل: \(error.localizedDescription) / Could not start recording.")
                }
            }
        }
    }

    @objc func recordStop(_ call: CAPPluginCall) {
        guard let recorder = micRecorder, let file = micFileURL else {
            call.reject("مفيش تسجيل شغال. / No recording in progress.")
            return
        }
        recorder.stop()
        micRecorder = nil
        micFileURL = nil
        let duration = Date().timeIntervalSince(micStartedAt)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard let data = try? Data(contentsOf: file), !data.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            call.reject("التسجيل فاضي. جرّب تاني. / Recording is empty. Please try again.")
            return
        }
        try? FileManager.default.removeItem(at: file)
        call.resolve([
            "base64": data.base64EncodedString(),
            "mime": "audio/mp4",
            "ext": "m4a",
            "durationSec": duration,
            "sizeBytes": data.count
        ])
    }

    // MARK: - Generic fetch (Wiktionary) and direct-audio download

    @objc func fetchText(_ call: CAPPluginCall) {
        guard let urlString = call.getString("url"), let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            call.reject("لينك مش صالح. / Invalid URL.")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Deutschawy/1.1 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                call.reject("الجلب فشل: \(error.localizedDescription) / Fetch failed.")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var body = ""
            if let data = data {
                body = String(data: data.prefix(2 * 1024 * 1024), encoding: .utf8) ?? ""
            }
            call.resolve(["status": status, "body": body])
        }.resume()
    }


    // POST JSON (YouTube Innertube player API for caption tracks).
    @objc func fetchJSON(_ call: CAPPluginCall) {
        guard let urlString = call.getString("url"), let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            call.reject("Ungültiger Link. / Invalid URL.")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let ua = call.getString("userAgent") ?? ""
        request.setValue(ua.isEmpty ? "Deutschawy/1.1 (iOS)" : ua, forHTTPHeaderField: "User-Agent")
        if let body = call.getString("body") {
            request.httpBody = body.data(using: .utf8)
        }
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                call.reject("Anfrage fehlgeschlagen: \(error.localizedDescription) / Request failed.")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var body = ""
            if let data = data {
                body = String(data: data.prefix(4 * 1024 * 1024), encoding: .utf8) ?? ""
            }
            call.resolve(["status": status, "body": body])
        }.resume()
    }

    @objc func downloadFile(_ call: CAPPluginCall) {
        guard let urlString = call.getString("url"), let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            call.reject("لينك مش صالح. / Invalid URL.")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue("Deutschawy/1.1 (iOS)", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        session.downloadTask(with: request) { tempURL, response, error in
            defer { session.finishTasksAndInvalidate() }
            if let error = error {
                call.reject("التنزيل فشل: \(error.localizedDescription) / Download failed.")
                return
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            guard (200...299).contains(status), let tempURL = tempURL else {
                call.reject("اللينك رد بخطأ \(status). / Link returned error \(status).")
                return
            }
            guard let data = try? Data(contentsOf: tempURL), !data.isEmpty else {
                call.reject("الملف المنزّل فاضي. / Downloaded file is empty.")
                return
            }
            guard data.count <= 120 * 1024 * 1024 else {
                call.reject("الملف أكبر من 120 ميجا. نزّل جزء أقصر. / File larger than 120 MB.")
                return
            }
            let mime = (http?.mimeType ?? "").lowercased()
            let fileName = http?.suggestedFilename ?? url.lastPathComponent
            call.resolve([
                "base64": data.base64EncodedString(),
                "mime": mime,
                "fileName": fileName,
                "sizeBytes": data.count
            ])
        }.resume()
    }
}

// MARK: - Translation hosting (SwiftUI .translationTask bridge for UIKit)

private final class ShadowTranslationModel: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?
    private let texts: [String]
    private let completion: ([String]?, String?) -> Void
    private var done = false
    private let lock = NSLock()

    init(texts: [String], completion: @escaping ([String]?, String?) -> Void) {
        self.texts = texts
        self.completion = completion
    }

    func finish(_ translations: [String]?, _ errorMessage: String?) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        completion(translations, errorMessage)
    }

    func run(_ session: TranslationSession) async {
        do {
            try await session.prepareTranslation()
            let requests = texts.enumerated().map { index, text in
                TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
            }
            var output = [String](repeating: "", count: texts.count)
            for try await response in session.translate(batch: requests) {
                if let id = response.clientIdentifier, let index = Int(id), output.indices.contains(index) {
                    output[index] = response.targetText
                }
            }
            finish(output, nil)
        } catch {
            finish(nil, "الترجمة فشلت: \(error.localizedDescription) / Translation failed. If asked, please download the German and Arabic language packs.")
        }
    }
}

private struct ShadowTranslationHostView: View {
    @ObservedObject var model: ShadowTranslationModel

    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("بترجم للعربي…")
                .font(.headline)
            Text("Translating to Arabic… لو iOS طلب تنزيل حزم اللغة، وافق عليها.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .padding(24)
        .translationTask(model.configuration) { session in
            await model.run(session)
        }
    }
}
