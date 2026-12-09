// On-device subtitle AI for AniBee (2.6.0).
//
// Three Apple frameworks, each behind #available so the app still
// launches on iOS 15.6 (FoundationModels and Translation are weak-linked
// in the podspec):
//
//  - FoundationModels (iOS 26, Apple Intelligence devices): the on-device
//    language model. Dart builds the prompt (glossary + nearby lines) and
//    parses the answer; this file only runs it. The permissive guardrail
//    mode is used because anime dialogue is often violent, and that mode
//    only applies to plain String output, so no guided generation here.
//  - Translation (iOS 18): Apple's translator, the fallback for phones
//    without Apple Intelligence or for languages the model lacks. A
//    TranslationSession only comes from SwiftUI's .translationTask, so a
//    1x1 hosting view is parked in the window while translating; that view
//    also lets iOS show its "download language" sheet.
//  - Speech: SpeechTranscriber (iOS 26) transcribes Japanese audio chunks,
//    SFSpeechRecognizer (on-device where supported) on older systems.
//
// No Flutter import here: the plugin file bridges it to the channel.

import AVFoundation
import Foundation
import Speech
import SwiftUI
import UIKit

#if canImport(FoundationModels)
  import FoundationModels
#endif
#if canImport(Translation)
  import Translation
#endif

/// A transcribed stretch of audio, in seconds from the start of the file.
struct AiSpeechPiece: Sendable {
  let start: Double
  let end: Double
  let text: String
}

struct AiSubsError: Error, LocalizedError {
  let code: String
  let message: String
  var errorDescription: String? { message }
}

enum AiSubsCore {

  // MARK: Capabilities

  static func capabilities(target: String) async -> [String: Any] {
    let os = await MainActor.run { UIDevice.current.systemVersion }
    var out: [String: Any] = [
      "os": os,
      "foundationModels": "unsupportedOS",
      "fmSupportsTarget": false,
      "fmSupportsJapanese": false,
      "fmSupportsEnglish": false,
      "appleTranslate": false,
      "speechAnalyzer": false,
      "sfSpeech": SFSpeechRecognizer(locale: Locale(identifier: "ja-JP")) != nil,
      "sfSpeechOnDevice":
        SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))?.supportsOnDeviceRecognition
        ?? false,
    ]
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        out["foundationModels"] = FMRunner.availability()
        out["fmSupportsTarget"] = FMRunner.supports(target)
        out["fmSupportsJapanese"] = FMRunner.supports("ja")
        out["fmSupportsEnglish"] = FMRunner.supports("en")
      }
    #endif
    #if canImport(Translation)
      if #available(iOS 18.0, *) {
        out["appleTranslate"] = true
      }
    #endif
    if #available(iOS 26.0, *) {
      out["speechAnalyzer"] = true
    }
    return out
  }

  // MARK: Foundation Models

  static func respond(
    instructions: String,
    prompt: String,
    maxTokens: Int
  ) async throws -> String {
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        return try await FMRunner.respond(
          instructions: instructions, prompt: prompt, maxTokens: maxTokens)
      }
    #endif
    throw AiSubsError(
      code: "fm_unavailable", message: "Apple Intelligence needs iOS 26 on a supported iPhone.")
  }

  // MARK: Apple Translation

  static func translationStatus(source: String, target: String) async -> String {
    #if canImport(Translation)
      if #available(iOS 18.0, *) {
        let status = await LanguageAvailability().status(
          from: Locale.Language(identifier: source),
          to: Locale.Language(identifier: target))
        switch status {
        case .installed: return "installed"
        case .supported: return "supported"
        case .unsupported: return "unsupported"
        @unknown default: return "unknown"
        }
      }
    #endif
    return "unavailable"
  }

  static func appleTranslate(lines: [String], source: String, target: String) async throws
    -> [String]
  {
    #if canImport(Translation)
      if #available(iOS 18.0, *) {
        return try await AppleTranslateHost.shared.translate(
          lines: lines, source: source, target: target)
      }
    #endif
    throw AiSubsError(
      code: "translate_unavailable", message: "Apple Translate needs iOS 18 or newer.")
  }

  // MARK: Speech

  /// Get the recognizer ready: on iOS 26 download the SpeechTranscriber
  /// model for [locale]; otherwise ask for speech-recognition permission.
  /// Returns "ready", "denied", "unsupported" or an error text.
  static func speechPrepare(locale: String) async -> [String: Any] {
    if #available(iOS 26.0, *) {
      do {
        let state = try await ModernSpeech.prepare(localeId: locale)
        if state == "ready" { return ["status": "ready", "engine": "speechAnalyzer"] }
      } catch {
        // Fall through to the classic recognizer.
      }
    }
    let auth = await requestSpeechAuthorization()
    guard auth == .authorized else { return ["status": "denied", "engine": "sfSpeech"] }
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: locale)) else {
      return ["status": "unsupported", "engine": "sfSpeech"]
    }
    return [
      "status": "ready", "engine": "sfSpeech",
      "onDevice": rec.supportsOnDeviceRecognition,
    ]
  }

  static func transcribe(path: String, locale: String, hints: [String], engine: String)
    async throws -> [AiSpeechPiece]
  {
    let url = URL(fileURLWithPath: path)
    if engine != "sfSpeech", #available(iOS 26.0, *) {
      return try await ModernSpeech.transcribe(url: url, localeId: locale)
    }
    return try await ClassicSpeech.transcribe(url: url, localeId: locale, hints: hints)
  }

  private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
    let current = SFSpeechRecognizer.authorizationStatus()
    if current != .notDetermined { return current }
    return await withCheckedContinuation { cont in
      SFSpeechRecognizer.requestAuthorization { status in cont.resume(returning: status) }
    }
  }
}

// MARK: - Foundation Models

#if canImport(FoundationModels)
  @available(iOS 26.0, *)
  enum FMRunner {
    static func availability() -> String {
      switch SystemLanguageModel.default.availability {
      case .available:
        return "available"
      case .unavailable(let reason):
        switch reason {
        case .deviceNotEligible: return "deviceNotEligible"
        case .appleIntelligenceNotEnabled: return "appleIntelligenceNotEnabled"
        case .modelNotReady: return "modelNotReady"
        @unknown default: return "unavailable"
        }
      @unknown default:
        return "unavailable"
      }
    }

    static func supports(_ identifier: String) -> Bool {
      SystemLanguageModel.default.supportsLocale(Locale(identifier: identifier))
    }

    static func respond(instructions: String, prompt: String, maxTokens: Int) async throws
      -> String
    {
      let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
      let session = LanguageModelSession(model: model, instructions: instructions)
      let options = GenerationOptions(
        sampling: .greedy, maximumResponseTokens: maxTokens)
      do {
        let response = try await session.respond(to: prompt, options: options)
        return response.content
      } catch let error as LanguageModelSession.GenerationError {
        let text = String(describing: error)
        let code: String
        if text.contains("exceededContextWindowSize") {
          code = "context_too_long"
        } else if text.contains("guardrail") {
          code = "guardrail"
        } else if text.contains("unsupportedLanguage") {
          code = "unsupported_language"
        } else if text.contains("rateLimited") {
          code = "rate_limited"
        } else if text.contains("assetsUnavailable") {
          code = "model_not_ready"
        } else if text.contains("refusal") {
          code = "refusal"
        } else {
          code = "fm_error"
        }
        throw AiSubsError(code: code, message: text)
      }
    }
  }
#endif

// MARK: - Apple Translation host

#if canImport(Translation)
  @available(iOS 18.0, *)
  struct AppleTranslateJob: Sendable {
    let lines: [String]
    let continuation: CheckedContinuation<[String], Error>
  }

  @available(iOS 18.0, *)
  struct AppleTranslateHostView: View {
    let configuration: TranslationSession.Configuration
    let jobs: AsyncStream<AppleTranslateJob>
    let onEnded: @MainActor () -> Void

    var body: some View {
      Color.clear
        .frame(width: 1, height: 1)
        .translationTask(configuration) { session in
          var prepared = false
          for await job in jobs {
            do {
              if !prepared {
                // Shows the system download sheet when the language
                // pair is supported but not yet on the phone.
                try await session.prepareTranslation()
                prepared = true
              }
              var requests: [TranslationSession.Request] = []
              for (index, line) in job.lines.enumerated() {
                requests.append(
                  TranslationSession.Request(sourceText: line, clientIdentifier: String(index)))
              }
              let responses = try await session.translations(from: requests)
              var out = job.lines
              for response in responses {
                if let id = response.clientIdentifier, let index = Int(id), index < out.count {
                  out[index] = response.targetText
                }
              }
              job.continuation.resume(returning: out)
            } catch {
              job.continuation.resume(throwing: error)
            }
          }
          onEnded()
        }
    }
  }

  @available(iOS 18.0, *)
  @MainActor
  final class AppleTranslateHost {
    static let shared = AppleTranslateHost()

    private var host: UIViewController?
    private var key = ""
    private var feed: AsyncStream<AppleTranslateJob>.Continuation?

    func translate(lines: [String], source: String, target: String) async throws -> [String] {
      let wanted = "\(source)>\(target)"
      if host == nil || key != wanted {
        try start(source: source, target: target)
        key = wanted
      }
      guard let feed else {
        throw AiSubsError(code: "translate_unavailable", message: "Translator did not start.")
      }
      return try await withCheckedThrowingContinuation { cont in
        feed.yield(AppleTranslateJob(lines: lines, continuation: cont))
      }
    }

    private func stop() {
      feed?.finish()
      feed = nil
      if let host {
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
      }
      host = nil
      key = ""
    }

    private func start(source: String, target: String) throws {
      stop()
      guard let parent = Self.topViewController() else {
        throw AiSubsError(code: "translate_unavailable", message: "No window to host the translator.")
      }
      let (stream, continuation) = AsyncStream.makeStream(of: AppleTranslateJob.self)
      let configuration = TranslationSession.Configuration(
        source: Locale.Language(identifier: source),
        target: Locale.Language(identifier: target))
      let view = AppleTranslateHostView(
        configuration: configuration,
        jobs: stream,
        onEnded: { [weak self] in
          // The SwiftUI task ended (view gone): start fresh next time.
          self?.host = nil
          self?.feed = nil
          self?.key = ""
        })
      let controller = UIHostingController(rootView: view)
      controller.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
      controller.view.alpha = 0.011
      controller.view.isUserInteractionEnabled = false
      controller.view.backgroundColor = .clear
      parent.addChild(controller)
      parent.view.addSubview(controller.view)
      controller.didMove(toParent: parent)
      host = controller
      feed = continuation
    }

    private static func topViewController() -> UIViewController? {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let windows = scenes.flatMap { $0.windows }
      let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
      var top = window?.rootViewController
      while let presented = top?.presentedViewController {
        top = presented
      }
      return top
    }
  }
#endif

// MARK: - Speech (iOS 26 SpeechTranscriber)

@available(iOS 26.0, *)
enum ModernSpeech {
  static func locale(for identifier: String) async -> Locale? {
    let wanted = Locale(identifier: identifier)
    let all = await SpeechTranscriber.supportedLocales
    if let exact = all.first(where: { $0.identifier(.bcp47) == wanted.identifier(.bcp47) }) {
      return exact
    }
    return all.first(where: { $0.language.languageCode == wanted.language.languageCode })
  }

  static func prepare(localeId: String) async throws -> String {
    guard let locale = await locale(for: localeId) else { return "unsupported" }
    let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
      try await request.downloadAndInstall()
    }
    return "ready"
  }

  static func transcribe(url: URL, localeId: String) async throws -> [AiSpeechPiece] {
    guard let locale = await locale(for: localeId) else {
      throw AiSubsError(code: "speech_unsupported", message: "No speech model for \(localeId).")
    }
    let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
      try await request.downloadAndInstall()
    }
    let file = try AVAudioFile(forReading: url)
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let collector = Task { () -> [AiSpeechPiece] in
      var pieces: [AiSpeechPiece] = []
      for try await result in transcriber.results {
        let text = String(result.text.characters)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { continue }
        let range = result.range
        pieces.append(
          AiSpeechPiece(
            start: range.start.seconds, end: range.end.seconds, text: text))
      }
      return pieces
    }
    if let last = try await analyzer.analyzeSequence(from: file) {
      try await analyzer.finalizeAndFinish(through: last)
    } else {
      await analyzer.cancelAndFinishNow()
    }
    return try await collector.value
  }
}

// MARK: - Speech (SFSpeechRecognizer, iOS 15+)

enum ClassicSpeech {
  static func transcribe(url: URL, localeId: String, hints: [String]) async throws
    -> [AiSpeechPiece]
  {
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)) else {
      throw AiSubsError(code: "speech_unsupported", message: "No recognizer for \(localeId).")
    }
    let request = SFSpeechURLRecognitionRequest(url: url)
    request.shouldReportPartialResults = false
    if recognizer.supportsOnDeviceRecognition {
      request.requiresOnDeviceRecognition = true
    }
    if #available(iOS 16.0, *) {
      request.addsPunctuation = true
    }
    request.contextualStrings = Array(hints.prefix(100))
    return try await withCheckedThrowingContinuation { cont in
      var finished = false
      let task = recognizer.recognitionTask(with: request) { result, error in
        if finished { return }
        if let result, result.isFinal {
          finished = true
          let pieces = result.bestTranscription.segments.map { seg in
            AiSpeechPiece(
              start: seg.timestamp, end: seg.timestamp + seg.duration, text: seg.substring)
          }
          cont.resume(returning: pieces)
        } else if let error {
          finished = true
          let ns = error as NSError
          // 1110 = "No speech detected": a quiet chunk, not a failure.
          if ns.code == 1110 || ns.code == 203 {
            cont.resume(returning: [])
          } else {
            cont.resume(throwing: error)
          }
        }
        _ = recognizer
      }
      _ = task
    }
  }
}
