package com.kunjing.yileme

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * 「译了么」自己的 Activity —— 现在只剩蓝牙桥一件事。
 *
 * 这里曾经挂着四个 MethodChannel：`yileme/system`（机型 / 网络 / 相册）、
 * `yileme/bg`（下载保活）、`yileme/mic`（录音保活）、`yileme/melo`（中文播报）。
 * 它们连同两个前台服务和 MeloTTS 桥一起搬进了
 * `packages/kunjingai_offline_translate`，改由 `KunjingAiPlugin`（FlutterPlugin）
 * 自己注册、通道名换成 `kunjingai/` 前缀 —— 客户 App 里没有我们的
 * `configureFlutterEngine`，通道不随插件注册的话，客户集成后编译期毫无提示、
 * 运行期全部调用落空。
 * （`kunjingai/melo` 后来又随 MeloTTS 退役被删掉了，中文播报改走 Dart 侧 Kokoro。）
 *
 * **蓝牙为什么不搬**：SDK 交付面只有翻译六页，蓝牙外设（耳机 / 手表 / 眼镜）
 * 是译了么自己 App 的能力，客户不该被要求配蓝牙权限。所以 `yileme/bt` 通道和
 * `bt_service.dart` 都留在宿主侧，MainActivity 也因此没有被删掉。
 *
 * 注意权限回调：本类重写了 `onRequestPermissionsResult`，**必须先调 super** ——
 * FlutterActivity 的 super 才会把结果分发给插件的
 * `RequestPermissionsResultListener`（SDK 的存图授权走的就是那条路）。
 */
class MainActivity : FlutterActivity() {

    /// 蓝牙状态桥。attach 在 configureFlutterEngine，detach 在 onDestroy，
    /// 否则 Activity 重建时旧 receiver 会挂在已销毁的 context 上。
    private var btBridge: BtBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 插件（KunjingAiPlugin）由 GeneratedPluginRegistrant 在 super 调用内部注册，
        // 这里不要再手动注册任何 kunjingai/ 开头的通道，否则会覆盖插件的 handler。
        btBridge = BtBridge(this, flutterEngine.dartExecutor.binaryMessenger).also { it.attach() }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        // 蓝牙授权走 ActivityCompat 发起的请求，结果要转给桥自己处理。
        if (requestCode == BtBridge.PERM_REQUEST) {
            btBridge?.onPermissionResult(requestCode, grantResults)
        }
    }

    override fun onDestroy() {
        btBridge?.detach()
        btBridge = null
        super.onDestroy()
    }
}
