Pod::Spec.new do |s|
  s.name             = 'kunjingai_offline_translate'
  s.version          = '0.1.1'
  s.summary          = 'Kunjing AI offline translation SDK (ASR / TTS / MT).'
  s.description      = <<-DESC
离线翻译 SDK：同声听译、面对面翻译、文字翻译、拍照翻译。
全部推理在端侧完成，不上传原文与译文。
                       DESC
  s.homepage         = 'https://github.com/zhengjs001/offline-translate'
  s.license          = { :type => 'Proprietary', :text => 'Copyright (c) Kunjing AI. All rights reserved.' }
  s.author           = { 'Kunjing AI' => 'dev@kunjing.ai' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform         = :ios, '16.0'
  s.swift_version    = '5.0'
  # DEFINES_MODULE 是 Flutter 插件的硬性要求；i386 早已淘汰，排除掉避免新版 Xcode 报错。
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386'
  }
end
