import Engine
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  // Retained for the app's lifetime; the handler below is the only native
  // surface of the Go torrent engine. Dart talks HTTP to 127.0.0.1:<port>
  // after "start" returns the port.
  private var torrentEngineChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // 2.4.9: torrent streaming holds a capped RAM window; on an
  // iOS memory warning Dart forwards this to the engine, which
  // halves its window caps and evicts before jetsam kills us.
  override func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
    super.applicationDidReceiveMemoryWarning(application)
    torrentEngineChannel?.invokeMethod("memoryPressure", arguments: nil)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: "anibee/torrent_engine",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    torrentEngineChannel = channel
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "start":
        let args = call.arguments as? [String: Any]
        guard let dataDir = args?["dataDir"] as? String, !dataDir.isEmpty else {
          result(
            FlutterError(
              code: "invalid_args",
              message: "start requires a non-empty dataDir string",
              details: nil
            ))
          return
        }
        // EngineStart may block briefly while the Go engine and its
        // loopback HTTP server come up; keep it off the main thread.
        // gomobile emits plain C functions: the (int64, error) Go
        // return comes back through out-pointers (port, then
        // NSErrorPointer), not Swift throws. Signature verified
        // against CI's generated header (0.2.39 first bind).
        DispatchQueue.global(qos: .userInitiated).async {
          var error: NSError?
          var port: Int64 = 0
          EngineStart(dataDir, &port, &error)
          DispatchQueue.main.async {
            if let error = error {
              result(
                FlutterError(
                  code: "engine_start_failed",
                  message: error.localizedDescription,
                  details: nil
                ))
            } else if port <= 0 {
              result(
                FlutterError(
                  code: "engine_start_failed",
                  message: "EngineStart returned invalid port \(port)",
                  details: nil
                ))
            } else {
              result(NSNumber(value: port))
            }
          }
        }
      case "stop":
        DispatchQueue.global(qos: .userInitiated).async {
          EngineStop()
          DispatchQueue.main.async {
            result(nil)
          }
        }
      case "version":
        result(EngineVersion())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
