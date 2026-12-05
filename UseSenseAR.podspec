Pod::Spec.new do |s|
  s.name             = 'UseSenseAR'
  s.version          = '4.14.1'
  s.summary          = 'Optional AR door scan for UseSenseSDK (Human at Address).'
  s.description      = <<-DESC
    The guided door scan for Human at Address: a short ARKit walk from the
    street or gate to the door, recorded as camera poses, sensor samples,
    three keyframes and a depth summary. Optional: without it
    UseSenseAddress takes frontage photos. This is the only UseSense pod that links ARKit.
    Call UseSenseAR.register() once at launch.
  DESC

  s.homepage         = 'https://github.com/qudusadeyemi/usesense-ios-sdk'
  s.license          = { :type => 'Proprietary', :file => 'LICENSE' }
  s.author           = { 'UseSense' => 'support@usesense.ai' }
  s.source           = { :git => 'https://github.com/qudusadeyemi/usesense-ios-sdk.git', :tag => "v#{s.version}" }

  s.ios.deployment_target = '15.0'
  s.swift_version    = '5.9'

  s.source_files     = 'Sources/UseSenseAR/**/*.swift'
  s.resource_bundles = {
    'UseSenseAR' => ['Sources/UseSenseAR/Resources/**/*.xcprivacy']
  }

  # ARKit stays out of UseSenseSDK (SDK-1, Phase 2b contract section 1).
  s.frameworks       = 'ARKit', 'SceneKit', 'AVFoundation', 'CoreLocation', 'CoreMotion', 'CoreImage', 'ImageIO', 'UIKit'
  s.weak_frameworks  = 'CryptoKit'

  s.dependency 'UseSenseSDK', "#{s.version}"
  s.dependency 'UseSenseAddress', "#{s.version}"

  # UseSenseSDK is a static framework; this pod follows it.
  s.static_framework = true
end
