package com.kunjing.yileme

import android.app.ActivityManager
import android.content.Context
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * 原生能力桥（二期 W7 / W8）。
 *
 * 为什么需要 hasGms：ML Kit 的模型管理器在无 GMS 机型上**不会抛异常**，
 * 查询 isModelDownloaded 只是返回 false，Dart 侧无法据此判断「引擎不可用」。
 * 结果是要等到真正调用 translateText 才挂死，最后落到超时分支，
 * 提示成「设备性能不足」——既慢（~12s）又误导。
 *
 * 这里用 PackageManager 直接查 com.google.android.gms 是否存在：纯系统 API，
 * 不需要额外依赖，毫秒级返回。
 *
 * totalRamMb 用于机型档位判定（03 §7.2）：4GB 机装得了 ASR/TTS 也跑不动
 * ORT 推理，得在下载前就拦住。ActivityManager.totalMem 是系统上报的物理
 * 总内存，比标称略小（kernel 预留），与 index 里 4500/6000 的门槛同一量纲。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "yileme/system"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasGms" -> result.success(hasGms())
                    "totalRamMb" -> result.success(totalRamMb())
                    else -> result.notImplemented()
                }
            }
    }

    private fun hasGms(): Boolean = try {
        packageManager.getPackageInfo("com.google.android.gms", 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    }

    private fun totalRamMb(): Int {
        val am = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        return (info.totalMem / (1024 * 1024)).toInt()
    }
}
