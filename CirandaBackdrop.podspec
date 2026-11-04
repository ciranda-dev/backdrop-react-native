require 'json'

package = JSON.parse(File.read(File.join(__dir__, 'package.json')))

Pod::Spec.new do |s|
  s.name           = 'CirandaBackdrop'
  s.version        = package['version']
  s.summary        = 'Background blur and replacement for a React Native app’s own camera frames, on the device'
  s.description    = package['description']
  s.license        = package['license']
  s.author         = 'Ciranda'
  s.homepage       = 'https://github.com/ciranda-dev/backdrop-react-native'
  s.platforms      = { :ios => '15.1' }
  s.swift_version  = '5.9'
  s.source         = { git: 'https://github.com/ciranda-dev/backdrop-react-native.git', tag: "v#{s.version}" }
  s.static_framework = true

  s.dependency 'ExpoModulesCore'

  # Vision's person segmentation and Core Image: the system's own, nothing downloaded or bundled
  s.frameworks = 'AVFoundation', 'CoreImage', 'CoreMedia', 'CoreVideo', 'ImageIO', 'Metal', 'Vision'
  s.source_files = 'ios/**/*.swift'
  s.resource_bundles = { 'CirandaBackdrop' => ['assets/backgrounds/*.webp'] }
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'SWIFT_COMPILATION_MODE' => 'wholemodule'
  }
end
