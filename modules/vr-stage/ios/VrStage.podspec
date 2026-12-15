Pod::Spec.new do |s|
  s.name           = 'VrStage'
  s.version        = '0.1.0'
  s.summary        = 'Stereo ARKit view with Vision hand gestures for a cardboard VR game'
  s.description    = 'ARKit world tracking, left and right eye SceneKit views, Vision hand pose spells.'
  s.author         = ''
  s.homepage       = 'https://docs.expo.dev/modules/'
  s.platforms      = { :ios => '15.1' }
  s.source         = { git: '' }
  s.static_framework = true
  s.swift_version  = '5.9'

  s.dependency 'ExpoModulesCore'
  s.frameworks = 'ARKit', 'SceneKit', 'SpriteKit', 'Vision', 'CoreImage', 'AVFoundation', 'Photos'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'SWIFT_COMPILATION_MODE' => 'wholemodule'
  }

  s.source_files = "**/*.{h,m,mm,swift,hpp,cpp}"
end
