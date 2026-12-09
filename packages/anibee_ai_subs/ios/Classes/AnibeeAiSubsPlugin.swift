import Flutter
import UIKit

/// MethodChannel bridge for AiSubsCore (channel `anibee/ai_subs`).
public class AnibeeAiSubsPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "anibee/ai_subs", binaryMessenger: registrar.messenger())
    let instance = AnibeeAiSubsPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    func reply(_ value: Any?) {
      DispatchQueue.main.async { result(value) }
    }
    func fail(_ error: Error) {
      let code = (error as? AiSubsError)?.code ?? "error"
      DispatchQueue.main.async {
        result(
          FlutterError(code: code, message: error.localizedDescription, details: nil))
      }
    }
    switch call.method {
    case "capabilities":
      let target = args["target"] as? String ?? "en"
      Task {
        reply(await AiSubsCore.capabilities(target: target))
      }
    case "respond":
      let instructions = args["instructions"] as? String ?? ""
      let prompt = args["prompt"] as? String ?? ""
      let maxTokens = args["maxTokens"] as? Int ?? 800
      Task {
        do {
          reply(
            try await AiSubsCore.respond(
              instructions: instructions, prompt: prompt, maxTokens: maxTokens))
        } catch {
          fail(error)
        }
      }
    case "translationStatus":
      let source = args["source"] as? String ?? "en"
      let target = args["target"] as? String ?? "en"
      Task {
        reply(await AiSubsCore.translationStatus(source: source, target: target))
      }
    case "appleTranslate":
      let lines = args["lines"] as? [String] ?? []
      let source = args["source"] as? String ?? "en"
      let target = args["target"] as? String ?? "en"
      Task { @MainActor in
        do {
          reply(
            try await AiSubsCore.appleTranslate(lines: lines, source: source, target: target))
        } catch {
          fail(error)
        }
      }
    case "speechPrepare":
      let locale = args["locale"] as? String ?? "ja-JP"
      Task {
        reply(await AiSubsCore.speechPrepare(locale: locale))
      }
    case "transcribe":
      let path = args["path"] as? String ?? ""
      let locale = args["locale"] as? String ?? "ja-JP"
      let hints = args["hints"] as? [String] ?? []
      let engine = args["engine"] as? String ?? "speechAnalyzer"
      Task {
        do {
          let pieces = try await AiSubsCore.transcribe(
            path: path, locale: locale, hints: hints, engine: engine)
          reply(
            pieces.map { piece -> [String: Any] in
              [
                "start": Int(piece.start * 1000),
                "end": Int(piece.end * 1000),
                "text": piece.text,
              ]
            })
        } catch {
          fail(error)
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
