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

  # 拍照翻译的 OCR 模型（Latin 文字识别）。
  #
  # **为什么由我们出**：google_mlkit_text_recognition 1.0.x 迁到 SPM 后，插件包里
  # 带着 Latin/Chinese/Japanese/Korean/DevanagariOCRResources.bundle，但 Package.swift
  # 的 target 没写 `resources:`，SPM 不会拷贝 → App 主包里一个都没有。MLKit 创建
  # 识别器时找不到 `LatinOCRResources`，直接 `+[NSException raise:format:]`
  # （"MLKTextRecognizerInternalErrorCreationFailure" / "Invalid model path."），
  # 异常穿过 Dart 平台通道回调无人接住 → std::terminate → abort()，整机秒退。
  # 现场：build 24 的两份 .ips，Runner +0x1dae408 处抛出。
  #
  # **为什么放主包根**：MLKit 的代码是静态链进 Runner 的（Frameworks/ 下那几个
  # MLKit*.framework 只有 51 KB 空壳，没有任何类），所以它的 bundle 查找落到
  # 主 bundle；老的 CocoaPods 版插件正是用 `resource_bundles` 把
  # `Runner.app/LatinOCRResources.bundle` 铺在主包根（那几个 bundle 的
  # CFBundleIdentifier 还写着 org.cocoapods.LatinOCRResources）。这里复刻同一行为。
  #
  # ⚠️ 上游修好后（Package.swift 声明 resources）要删掉这段，否则两个来源会
  # 同时产出 `LatinOCRResources.bundle`，Xcode 报 Multiple commands produce。
  # ⚠️ 中文/日文/韩文识别器在当前插件版本里**没有链接**（二进制里没有
  # ChineseTextRecognizerOptions，插件走 #else 回落 Latin），故此处只带 Latin 模型。
  s.resource_bundles = {
    'LatinOCRResources' => [
      'OCRVendor/LatinOCRResources.bundle/*.tflite',
      'OCRVendor/LatinOCRResources.bundle/*.bincfg',
      'OCRVendor/LatinOCRResources.bundle/*.class_lst',
      'OCRVendor/LatinOCRResources.bundle/*.conv_model',
      'OCRVendor/LatinOCRResources.bundle/*.lstm_model'
    ]
  }
end
