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

  # 拍照翻译的 OCR 模型（Latin 文字识别）放在 OCRVendor/ 下，**但不在这里装**。
  #
  # 上游 `google_mlkit_text_recognition` 1.0.x 迁到 SPM 后不再带模型：它包里那几个
  # `*OCRResources.bundle` 没在 `Package.swift` 的 target 声明 `resources:`，SPM 不拷；
  # Google 的 `MLKitTextRecognition.xcframework`（9.0.x）本身也不含
  # `LatinOCRResources.bundle`。缺模型的后果不是"识别不出"，而是创建识别器时
  # `+[NSException raise:format:]`（`MLKTextRecognizerInternalErrorCreationFailure`
  # / `Invalid model path.`），异常穿过 Dart 平台通道回调无人接住 →
  # std::terminate → abort()，整机秒退。现场：build 24 的两份 .ips，
  # Runner +0x1dae408 处抛出。
  #
  # ⚠️ **不要**改回 `s.resource_bundles`：宿主 `use_frameworks!` 时 CocoaPods 会把
  # bundle 装进 `Frameworks/kunjingai_offline_translate.framework/` 里面，而 MLKit
  # 的代码是静态链进 Runner 的（`Frameworks/MLKit*.framework` 全是 51 KB 空壳），
  # 只在**主包根**找 `LatinOCRResources.bundle` —— build 25 这么试过，照样崩。
  #
  # 真正的安装动作在宿主的 `ios/Podfile` post_install 里：构建阶段把 OCRVendor 下的
  # bundle `ditto` 到 `${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}`，
  # 赶在代码签名之前落到 `Runner.app/LatinOCRResources.bundle`。客户接入 SDK 时
  # 也要抄同一段（见包内 README）。
  #
  # ⚠️ 中文/日文/韩文识别器在当前插件版本里**没有链接**（二进制里没有
  # ChineseTextRecognizerOptions，插件走 #else 回落 Latin），故此处只带 Latin 模型。
end
