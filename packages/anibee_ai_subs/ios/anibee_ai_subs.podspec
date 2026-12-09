Pod::Spec.new do |s|
  s.name             = 'anibee_ai_subs'
  s.version          = '0.0.1'
  s.summary          = 'On-device subtitle AI for AniBee.'
  s.description      = 'Apple Foundation Models (iOS 26), Apple Translation (iOS 18) and on-device Japanese speech recognition, bridged to Flutter.'
  s.homepage         = 'https://github.com/TatHow/anibee'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = { 'AniBee' => 'dev@anibee.app' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.6'
  s.swift_version    = '5.0'
  # Newer than the deployment target: link weakly so iOS 15-25 still
  # launch (every use is behind #available).
  s.weak_frameworks  = ['FoundationModels', 'Translation']
  s.frameworks       = ['Speech', 'AVFoundation', 'SwiftUI']
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.static_framework = true
end
