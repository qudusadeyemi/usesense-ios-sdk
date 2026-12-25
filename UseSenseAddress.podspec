Pod::Spec.new do |s|
  s.name             = 'UseSenseAddress'
  s.version          = '4.14.1'
  s.summary          = 'Optional Human at Address module for UseSenseSDK.'
  s.description      = <<-DESC
    Human at Address for UseSenseSDK: address capture with region pickers
    and map search, the here-now location burst, check-ins, door photos,
    agent visits and background residency observation, plus the progress
    screen, reminders and prompt links. Optional: an app that does not
    verify addresses never adds it, and UseSenseSDK then announces none of
    these steps. Call AddressCheck.register() (or AddressCheck.configure)
    once at launch.
  DESC

  s.homepage         = 'https://github.com/qudusadeyemi/usesense-ios-sdk'
  s.license          = { :type => 'Proprietary', :file => 'LICENSE' }
  s.author           = { 'UseSense' => 'support@usesense.ai' }
  s.source           = { :git => 'https://github.com/qudusadeyemi/usesense-ios-sdk.git', :tag => "v#{s.version}" }

  s.ios.deployment_target = '15.0'
  s.swift_version    = '5.9'

  s.source_files     = 'Sources/UseSenseAddress/**/*.swift'
  s.resource_bundles = {
    'UseSenseAddress' => ['Sources/UseSenseAddress/Resources/**/*.xcprivacy']
  }

  # CoreLocation, MapKit, BackgroundTasks and UserNotifications stay out of
  # UseSenseSDK: only this pod links them.
  s.frameworks       = 'CoreLocation', 'MapKit', 'BackgroundTasks', 'UserNotifications', 'CoreMotion', 'AVFoundation', 'SwiftUI', 'UIKit'
  s.weak_frameworks  = 'NetworkExtension', 'CryptoKit', 'DeviceCheck'
  s.libraries        = 'sqlite3'

  s.dependency 'UseSenseSDK', "#{s.version}"

  # UseSenseSDK is a static framework; this pod follows it.
  s.static_framework = true
end
