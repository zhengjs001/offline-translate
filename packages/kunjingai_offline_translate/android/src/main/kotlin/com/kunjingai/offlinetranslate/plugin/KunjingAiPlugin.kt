package com.kunjingai.offlinetranslate.plugin

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.DownloadManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import android.view.WindowManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File

/**
 * 昆靖 AI 离线翻译 SDK 的原生桥。
 *
 * 为什么必须是 FlutterPlugin 而不是「照抄宿主 MainActivity 里的 MethodChannel」：
 * 宿主的 `configureFlutterEngine` 只有自家 App 有，客户 App 里没有这段代码。
 * 通道若不随插件注册，客户集成后**编译期毫无提示、运行期全部调用落空**，
 * 表现为「点了没反应」「一直转圈」。所以通道必须由 AAR 自己注册。
 *
 * 通道名前缀从 `yileme/` 改成 `kunjingai/`，因为交付面不能出现 yileme 关键字。
 * **Dart 侧与这里必须同一份提交一起改**，改名漏一半的后果同样是静默失效。
 *
 * 生命周期：本类实现 [ActivityAware]，因为「存图到相册」在 Android 9 及以下
 * 需要运行时申请 WRITE_EXTERNAL_STORAGE；[PluginRegistry.RequestPermissionsResultListener]
 * 负责接收结果。没有 Activity 附着时（后台 isolate / headless）退化成返回
 * `denied`，不会崩。
 *
 * 当前注册的通道：
 *   * `kunjingai/system` —— 机型 / 网络 / 相册落图（本类直接处理）
 *   * `kunjingai/bg`     —— 下载保活前台服务（[ModelDownloadService]）
 *   * `kunjingai/mic`    —— 录音保活前台服务（[MicCaptureService]）
 *
 * `kunjingai/melo` 已随 MeloTTS 一起移除：中文播报改由 Dart 侧的
 * `KokoroTtsEngine`（flutter_onnxruntime）承担，原生不再需要 TTS 运行时。
 */
class KunjingAiPlugin : FlutterPlugin, ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.RequestPermissionsResultListener,
    PluginRegistry.NewIntentListener {

    companion object {
        /**
         * 原生通道名。Dart 侧见 `lib/core/network_probe.dart` 等 8 处
         * `MethodChannel('kunjingai/...')`，两边必须一致。
         */
        const val CH_SYSTEM = "kunjingai/system"
        const val CH_DOWNLOAD = "kunjingai/bg"
        const val CH_BG_EVENTS = "kunjingai/bg/events"
        const val CH_MIC = "kunjingai/mic"

        /** 存图权限请求码。宿主自己的请求码请避开 4001/4002。 */
        private const val REQ_WRITE_STORAGE = 4001

        /** Android 13+ 通知权限请求码。 */
        private const val REQ_NOTIFICATION = 4002
    }

    private lateinit var appContext: Context
    private var activity: Activity? = null
    private var binding: ActivityPluginBinding? = null

    private var systemChannel: MethodChannel? = null
    private var downloadChannel: MethodChannel? = null
    private var bgEventsChannel: MethodChannel? = null
    private var micChannel: MethodChannel? = null

    /**
     * 默认网络回调（L2）。
     *
     * 为什么必须有：Android 上「断网 → 恢复」不会有任何事件通知 Dart。
     * 断网那一刻 Dart 的重试链跑完 31 秒就归位成 paused，之后就只剩
     * 「等用户解锁打开 App」这一条路 —— 而用户要的是「24 小时内反复断网
     * 也要下完，人不用一直开着」。系统回调是唯一能在不解锁的情况下叫醒下载的入口。
     *
     * 不用 `connectivity_plus`：仓库没这个依赖，自带 40 行更轻，也不用担心
     * 它与 `NetworkProbe.isOnline()` 的口径不一致（两边都用 INTERNET 能力）。
     */
    private var netCallback: ConnectivityManager.NetworkCallback? = null

    /** 通知点击带来的目标路由。Dart 侧起来后会主动取一次（`takePendingRoute`）。 */
    private var pendingRoute: String? = null

    /// Android 9 及以下存图时先申请权限，结果回来再续上这次 call。
    private var pendingSave: Pair<File, MethodChannel.Result>? = null

    // ------------------------------------------------------------------
    // FlutterPlugin
    // ------------------------------------------------------------------

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        val messenger = binding.binaryMessenger

        systemChannel = MethodChannel(messenger, CH_SYSTEM).also {
            it.setMethodCallHandler(this)
        }
        downloadChannel = MethodChannel(messenger, CH_DOWNLOAD).also {
            it.setMethodCallHandler { call, result -> onDownloadCall(call, result) }
        }
        micChannel = MethodChannel(messenger, CH_MIC).also {
            it.setMethodCallHandler { call, result -> onMicCall(call, result) }
        }
        // L3：下载完成事件从原生推给 Dart。单独一条通道，不复用 kunjingai/bg ——
        // 那条通道的两个方向都在用（Dart→原生调用、原生→Dart 的通知点击路由），
        // 混在一起迟早互相顶掉。
        bgEventsChannel = MethodChannel(messenger, CH_BG_EVENTS)
        registerDmReceiver()
        // L2：网络恢复要能在不解锁的情况下把下载叫起来。
        startNetworkWatch()
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        systemChannel?.setMethodCallHandler(null)
        downloadChannel?.setMethodCallHandler(null)
        bgEventsChannel?.setMethodCallHandler(null)
        micChannel?.setMethodCallHandler(null)
        systemChannel = null
        downloadChannel = null
        bgEventsChannel = null
        micChannel = null
        pendingSave = null
        pendingRoute = null
        stopNetworkWatch()
        unregisterDmReceiver()
        // 轮询会每秒 query 一次系统下载库，引擎没了就该停。
        DownloadManagerBridge.stopTicker()
    }

    // ------------------------------------------------------------------
    // ActivityAware
    // ------------------------------------------------------------------

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        this.binding = binding
        activity = binding.activity
        binding.addRequestPermissionsResultListener(this)
        binding.addOnNewIntentListener(this)
        // 冷启动时 Dart 还没装好处理函数，先把启动意图里的路由存下来，
        // 等它来取（`takePendingRoute`）。热启动走 onNewIntent。
        captureLaunchRoute(binding.activity)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        onDetachedFromActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        binding?.removeRequestPermissionsResultListener(this)
        binding?.removeOnNewIntentListener(this)
        binding = null
        activity = null
        // Activity 没了，挂着的那次存图请求永远等不到回调 —— 必须现在就结掉，
        // 否则 Dart 侧的 Future 会悬着，界面卡在「保存中」。
        pendingSave?.second?.success("failed")
        pendingSave = null
    }

    // ------------------------------------------------------------------
    // 通知权限（Android 13+）
    // ------------------------------------------------------------------

    /**
     * Android 13（API 33）+ 的 POST_NOTIFICATIONS。
     *
     * 不申请也能起前台服务，但通知会被系统隐藏：用户切出去看不到任何下载迹象，
     * 回来发现「没动」会以为卡死。这里在首次下载 / 首次录音时弹一次，结果不用
     * 回传 —— Dart 侧每 800ms 会 notify 一次，用户一允许，下一次刷新通知就可见了。
     */
    private fun ensureNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val act = activity ?: return
        if (act.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        try {
            act.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIFICATION)
        } catch (_: Exception) {
        }
    }

    // ------------------------------------------------------------------
    // kunjingai/bg —— 下载保活
    // ------------------------------------------------------------------

    private fun onDownloadCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                ensureNotificationPermission()
                val ok = ModelDownloadService.start(
                    appContext,
                    call.argument<String>("text") ?: "正在下载资源包",
                    (call.argument<Number>("done") ?: -1).toLong(),
                    (call.argument<Number>("total") ?: -1).toLong(),
                )
                result.success(ok)
            }
            "update" -> {
                ModelDownloadService.update(
                    appContext,
                    call.argument<String>("text") ?: "正在下载资源包",
                    (call.argument<Number>("done") ?: -1).toLong(),
                    (call.argument<Number>("total") ?: -1).toLong(),
                )
                result.success(null)
            }
            "stop" -> {
                ModelDownloadService.stop(appContext)
                result.success(null)
            }
            "finish" -> {
                ModelDownloadService.finish(
                    appContext,
                    call.argument<String>("text") ?: "资源已下载完成",
                )
                result.success(null)
            }
            // 冷启动时 Dart 还没装好处理函数，路由先存在原生侧，等它来拿。
            "takePendingRoute" -> {
                val r = pendingRoute
                pendingRoute = null
                result.success(r)
            }
            // ---- L3：DownloadManager 搬字节（Dart 侧见 NativeBgTransfer）----
            "bgEnqueue" -> {
                val files = mutableListOf<Map<String, String>>()
                for (raw in (call.argument<List<*>>("files") ?: emptyList<Any>())) {
                    val m = raw as? Map<*, *> ?: continue
                    val item = mutableMapOf<String, String>()
                    for ((k, v) in m) {
                        if (k is String && v != null) item[k] = "$v"
                    }
                    files.add(item)
                }
                // 目标路径落盘：完成广播只给 downloadId，拿不到 Dart 当初传的 dest。
                for (f in files) {
                    val nid = f["id"] ?: continue
                    val dest = f["dest"] ?: continue
                    DownloadManagerBridge.rememberDest(appContext, nid, dest)
                }
                result.success(DownloadManagerBridge.enqueue(appContext, files) { emitBgEvent(it) })
                // DownloadManager 中间不发进度事件，靠自己轮询补上（否则界面停在 0%）。
                DownloadManagerBridge.ensureTicker(appContext) { emitBgEvent(it) }
            }
            "bgCancel" -> {
                val ids = ((call.argument<List<*>>("ids")) ?: emptyList<Any>())
                    .map { "$it" }
                DownloadManagerBridge.cancel(appContext, ids)
                result.success(null)
            }
            // 暂停：保前缀、停系统任务。拷贝在 io 线程，结果切回主线程再回 Dart
            // （MethodChannel.Result 只能在主线程用）。
            "bgPause" -> {
                val ids = ((call.argument<List<*>>("ids")) ?: emptyList<Any>())
                    .map { "$it" }
                val main = android.os.Handler(android.os.Looper.getMainLooper())
                DownloadManagerBridge.pauseAsync(appContext, ids) { kept ->
                    main.post { result.success(kept) }
                }
            }
            // 续传基线：哪些文件还留着前缀、各多少字节。
            "bgOffsets" -> result.success(DownloadManagerBridge.offsets(appContext))
            // 前缀移交给 Dart 续传（`Range` 在 DM 上不生效，见 takePrefix 注释）。
            "bgTakePrefix" -> {
                val items = mutableMapOf<String, String>()
                val raw = call.argument<Map<*, *>>("items") ?: emptyMap<Any, Any>()
                for ((k, v) in raw) {
                    if (k is String && v != null) items[k] = "$v"
                }
                result.success(DownloadManagerBridge.takePrefix(appContext, items))
            }
            "bgState" -> {
                result.success(
                    DownloadManagerBridge.snapshot(appContext) { emitBgEvent(it) },
                )
                // 回前台也要把轮询接回来：后台期间它可能因为进程冻结停过一轮。
                DownloadManagerBridge.ensureTicker(appContext) { emitBgEvent(it) }
            }
            else -> result.notImplemented()
        }
    }

    // ------------------------------------------------------------------
    // DownloadManager 完成广播（L3）
    // ------------------------------------------------------------------

    private var dmReceiver: android.content.BroadcastReceiver? = null

    /**
     * 系统下完只会发一条广播，没有别的通知途径。
     *
     * `registerReceiver` 在 Android 14 起必须显式声明导出标志；系统广播用
     * `RECEIVER_NOT_EXPORTED` 收得到，且不会把我们的接收器暴露给其它 App。
     */
    private fun registerDmReceiver() {
        if (dmReceiver != null) return
        val r = object : android.content.BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != DownloadManager.ACTION_DOWNLOAD_COMPLETE) return
                val id = intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1L)
                if (id <= 0) return
                DownloadManagerBridge.onComplete(appContext, id) { emitBgEvent(it) }
            }
        }
        try {
            val filter = android.content.IntentFilter(DownloadManager.ACTION_DOWNLOAD_COMPLETE)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(r, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                appContext.registerReceiver(r, filter)
            }
            dmReceiver = r
        } catch (e: Exception) {
            DiagLog.write(appContext, "[dm] 注册完成广播失败：$e", false)
        }
    }

    private fun unregisterDmReceiver() {
        val r = dmReceiver ?: return
        dmReceiver = null
        runCatching { appContext.unregisterReceiver(r) }
    }

    /** 通道必须在主线程调用；`finish` 的搬运在后台线程，所以统一 post 一下。 */
    private fun emitBgEvent(payload: Map<String, Any>) {
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            runCatching { bgEventsChannel?.invokeMethod("file", payload) }
        }
    }

    // ------------------------------------------------------------------
    // kunjingai/mic —— 录音保活
    // ------------------------------------------------------------------
    // 与下载分开是刻意的：microphone 类型的前台服务在 Android 14 只允许应用可见时
    // 启动，生命周期也和下载完全不同（跟随一次翻译会话），混在一个通道里迟早
    // 会互相踩。

    private fun onMicCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                // 通知权限被拒时前台服务照样能跑（进程保活不受影响），只是通知
                // 不可见 —— 所以不阻塞录音。
                ensureNotificationPermission()
                val ok = MicCaptureService.start(
                    appContext,
                    call.argument<String>("text") ?: "正在同声传译",
                )
                result.success(ok)
            }
            "update" -> {
                MicCaptureService.update(
                    appContext,
                    call.argument<String>("text") ?: "正在同声传译",
                )
                result.success(null)
            }
            "stop" -> {
                MicCaptureService.stop(appContext)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // ------------------------------------------------------------------
    // 通知点击 → 打开 SDK 对应页面
    // ------------------------------------------------------------------

    /** 冷启动：启动意图里带了 route 就记下来（点通知把 App 从冷态拉起）。 */
    private fun captureLaunchRoute(activity: Activity) {
        val intent = activity.intent ?: return
        val route = intent.getStringExtra(HostApp.EXTRA_ROUTE) ?: return
        intent.removeExtra(HostApp.EXTRA_ROUTE)
        pendingRoute = route
    }

    /**
     * 热启动：用户点通知时 Activity 已存在，走 onNewIntent。
     *
     * 先存一份兜底（Dart 侧可能还没装 handler），再主动推一次。
     */
    override fun onNewIntent(intent: Intent): Boolean {
        val route = intent.getStringExtra(HostApp.EXTRA_ROUTE) ?: return false
        intent.removeExtra(HostApp.EXTRA_ROUTE)
        pendingRoute = route
        return try {
            downloadChannel?.invokeMethod("openRoute", mapOf("route" to route))
            true
        } catch (_: Exception) {
            // 通道已 detach（界面销毁中）时推不出去，靠 pendingRoute 兜底。
            false
        }
    }

    // ------------------------------------------------------------------
    // MethodCallHandler（kunjingai/system）
    // ------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasGms" -> result.success(hasGms())
            "totalRamMb" -> result.success(totalRamMb())
            "memInfo" -> result.success(memInfo())
            "rxBytes" -> result.success(TrafficStats.getTotalRxBytes())
            "freeBytes" -> result.success(freeBytes())
            "online" -> result.success(isOnline())
            // 系统层录音开关（运行时权限 + AppOps）：见 isMicAllowed 注释。
            "micAllowed" -> result.success(isMicAllowed())
            // 当前有没有接耳机 / 外接音频输出：自动播报前问一次，没有耳机只上屏不出声。
            "audioOut" -> result.success(hasExternalAudioOut())
            // 诊断日志（23 号问题 A 的取证手段）：安卓 release 包原本一行都留不下来，
            // 现场只能靠猜。写到外部私有目录，用户能直接拷出来发给我们。
            "appendDiagLog" -> {
                DiagLog.write(
                    appContext,
                    call.argument<String>("text") ?: "",
                    call.argument<Boolean>("sync") ?: false,
                )
                result.success(null)
            }
            "keepScreenOn" -> result.success(setKeepScreenOn(call.argument<Boolean>("on") ?: false))
            "saveImageToGallery" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrEmpty()) {
                    result.success("failed")
                } else {
                    saveImageToGallery(File(path), result)
                }
            }
            else -> result.notImplemented()
        }
    }

    // ------------------------------------------------------------------
    // 机型与网络探测
    // ------------------------------------------------------------------

    /**
     * 设备上有没有 Google 服务。
     *
     * 为什么需要：ML Kit 的模型管理器在无 GMS 机型上**不会抛异常**，
     * `isModelDownloaded` 只是返回 false，Dart 侧无法据此判断「引擎不可用」。
     * 结果是要等真正调用 `translateText` 才挂死，最后落到超时分支，提示成
     * 「设备性能不足」—— 既慢（约 12s）又误导用户。
     * 用 PackageManager 直接查包名：纯系统 API，零依赖，毫秒级返回。
     */
    /**
     * 有没有外接音频输出（有线耳机 / USB 耳机 / 蓝牙耳机 / 助听器）。
     *
     * 自动播报门控：没接耳机就不念（外放会被同一台手机的麦克风录进下一句）。
     * 只看当前输出设备，不改音频会话；蓝牙与否都要算上，否则有线用户永远拿不到播报。
     */
    private fun hasExternalAudioOut(): Boolean {
        val am = appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return false
        val kinds = mutableSetOf(
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_HEARING_AID,
        )
        // 蓝牙 LE Audio 耳机（Android 12+）：只出现在新路由里，不补会漏判。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            kinds.add(AudioDeviceInfo.TYPE_BLE_HEADSET)
        }
        return runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type in kinds }
            } else {
                @Suppress("DEPRECATION")
                am.isWiredHeadsetOn || am.isBluetoothA2dpOn || am.isBluetoothScoOn
            }
        }.getOrDefault(false)
    }

    private fun hasGms(): Boolean = try {
        appContext.packageManager.getPackageInfo("com.google.android.gms", 0)
        true
    } catch (_: PackageManager.NameNotFoundException) {
        false
    }

    /**
     * 物理内存总量（MB），用于机型档位判定：4GB 机装得了 ASR/TTS 也跑不动
     * ORT 推理，要在下载前就拦住。
     *
     * `totalMem` 是系统上报的物理内存，比标称略小（kernel 预留），
     * 与 index 里 4500/6000 的门槛同一量纲。
     */
    private fun totalRamMb(): Int {
        val am = appContext.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        return (info.totalMem / (1024 * 1024)).toInt()
    }

    /**
     * 整机可用内存与 LMK 阈值（MB），给 TTS 的「还剩多少」判定用。
     *
     * iOS 那边问的是 `phys_footprint`（我用了多少），安卓没有等价物：
     * `Debug.MemoryInfo.totalPss` 只算已触碰的页，mmap 进来还没落页的模型文件
     * 不算，于是「模型装下了但一跑就被杀」这种失败它预测不到。真正决定会不会
     * 被杀的是 kernel 自己：`availMem` 逼近 `threshold` 就触发 LMK。
     *
     * **`availMem` 是全系统的，不是本进程的** —— 其它 App 占得多，本 App 的预算
     * 就小，这正是我们要的语义（和 iOS 的整机比例门槛同一个思路）。
     *
     * 返回 null 表示读不到；Dart 侧按「放行」处理，不锁死功能。
     */
    private fun memInfo(): Map<String, Int>? = try {
        val am = appContext.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        mapOf(
            "totalMb" to (info.totalMem / (1024 * 1024)).toInt(),
            "availMb" to (info.availMem / (1024 * 1024)).toInt(),
            "thresholdMb" to (info.threshold / (1024 * 1024)).toInt(),
            "lowMemory" to if (info.lowMemory) 1 else 0,
        )
    } catch (_: Exception) {
        null
    }

    /**
     * data 分区可用字节数。
     *
     * 语种模型由 GMS 落在 /data 下，和 App 私有目录同一分区，量这一个就够。
     * 用 `availableBytes`（对普通 App 可用的额度）而不是 `freeBytes`（含系统预留），
     * 否则会把「其实写不进去」判成「还有空间」。失败返回 -1：
     * Dart 侧据此跳过存储预检，不要因为量不到就拦下载。
     */
    private fun freeBytes(): Long = try {
        StatFs(Environment.getDataDirectory().absolutePath).availableBytes
    } catch (_: Exception) {
        -1L
    }

    /**
     * 设备当前有没有「可用的互联网连接」（飞行模式 / 关 WiFi 且无蜂窝时为 false）。
     * Dart 侧据此在**点下载前**拦截并提示，避免用户盯着永远不动的进度条。
     *
     * 判据只用 NET_CAPABILITY_INTERNET，**不能用 NET_CAPABILITY_VALIDATED**。
     * VALIDATED 要系统拿 captive-portal 探测地址（connectivitycheck.gstatic.com）
     * 打通后才置位；国内网络基本打不通，于是 WiFi 明明能上网、VALIDATED 却长期为
     * false（真机 OPPO PCHM00 实测 everValidated=false，同时 ping 魔搭 23ms 通）。
     * 曾因此出现「点下载弹『当前无网络』」，把整个资源下载堵死。
     * 宁放过不误杀 —— 真断网由下载引擎 failed 态与 30s 观察窗兜底。
     */
    private fun isOnline(): Boolean = try {
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val network = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(network) ?: return false
        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    } catch (_: Exception) {
        false
    }

    /**
     * 系统层是否真的允许录音（运行时权限 + AppOps）。
     *
     * 只看运行时权限不够：安卓上 `RECORD_AUDIO` 可以显示 `granted=true`，
     * 但 AppOps 仍是 `ignore`（权限管理里被禁或被系统隐私策略拦下）。这时
     * AudioRecord 会被 AudioPolicy 以 `recording not allowed for uid ...`
     * 直接拒绝，record 插件报 `PCM reader failed to initialize.`；Dart 侧若
     * 只当成普通开麦失败，就会提示「录音或识别失败」，用户根本想不到是权限。
     *
     * MODE_FOREGROUND 也算允许：仅前台可录，而语音页正在前台。
     * 取不到 AppOps（个别 ROM）时返回 true，不拦，交给开麦时自然判断。
     */
    private fun isMicAllowed(): Boolean {
        if (appContext.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        return try {
            val ops = appContext.getSystemService(Context.APP_OPS_SERVICE) as? android.app.AppOpsManager
                ?: return true
            val mode = ops.checkOpNoThrow(
                android.app.AppOpsManager.OPSTR_RECORD_AUDIO,
                android.os.Process.myUid(),
                appContext.packageName,
            )
            mode == android.app.AppOpsManager.MODE_ALLOWED ||
                mode == android.app.AppOpsManager.MODE_FOREGROUND
        } catch (_: Exception) {
            true
        }
    }

    // ------------------------------------------------------------------
    // 网络变化回调（L2）
    // ------------------------------------------------------------------

    /**
     * 注册默认网络回调。
     *
     * 只做一件事：可用性变化时把 `netChanged` 推给 Dart。**不做去重** ——
     * `onCapabilitiesChanged` 会很频繁，但 Dart 侧收到 true 后走的
     * `resumeInterruptedDownloads()` 本身幂等（真在跑的任务 `start()` 直接返回），
     * 在这里维护「上次是什么状态」只会多一处可能出错的状态。
     */
    private fun startNetworkWatch() {
        if (netCallback != null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = push(isOnline())

            override fun onLost(network: Network) = push(isOnline())

            override fun onCapabilitiesChanged(
                network: Network,
                caps: NetworkCapabilities,
            ) = push(caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET))

            private fun push(online: Boolean) {
                runCatching { systemChannel?.invokeMethod("netChanged", online) }
            }
        }
        try {
            cm.registerDefaultNetworkCallback(cb)
            netCallback = cb
            DiagLog.write(appContext, "[net] 网络回调已注册", false)
        } catch (e: Exception) {
            // 个别 ROM 会拒绝注册。退化成「只能靠回前台续传」，其它功能不受影响，
            // 但要在日志里留一笔，免得下次又当成「网络回调没生效」重新查一遍。
            DiagLog.write(appContext, "[net] 注册网络回调失败：$e", false)
        }
    }

    private fun stopNetworkWatch() {
        val cb = netCallback ?: return
        netCallback = null
        runCatching {
            val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE)
                as? ConnectivityManager
            cm?.unregisterNetworkCallback(cb)
        }
    }

    // ------------------------------------------------------------------
    // 屏幕常亮
    // ------------------------------------------------------------------

    /**
     * 屏幕常亮开关（问题 F）。
     *
     * 用 `FLAG_KEEP_SCREEN_ON` 而不是 PowerManager 的 WakeLock：
     *   * 这个 flag 只影响**当前 Activity 窗口**，页面销毁 / 退到后台自动失效，
     *     不存在「忘记 release 导致永久耗电」的经典 WakeLock 事故；
     *   * **不需要任何权限**（WakeLock 要 `WAKE_LOCK`，虽然已声明给下载服务用了，
     *     但为一个开关再借一次权限没必要）。
     *
     * 返回 false 表示没有 Activity 附着（冷启动 / headless）：Dart 侧静默忽略，
     * 最多不常亮，绝不能让页面进不去。
     */
    private fun setKeepScreenOn(on: Boolean): Boolean {
        val act = activity ?: return false
        return try {
            if (on) {
                act.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                act.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    // ------------------------------------------------------------------
    // 存图到系统相册
    // ------------------------------------------------------------------
    // 之前「保存图片」只把文件写进 App 私有目录就提示「已保存到相册」，相册里
    // 根本看不到 —— 因为压根没碰过 MediaStore。这里补上真正的落库：
    //
    // * Android 10(Q)+：走 MediaStore.Images 插入，配 RELATIVE_PATH，
    //   **不需要任何存储权限**；写完把 IS_PENDING 置 0 相册才会扫到。
    // * Android 9 及以下：MediaStore 仍要 WRITE_EXTERNAL_STORAGE 才能写，
    //   所以先申请运行时权限，再落到公共 Pictures/<应用名> 并通知媒体扫描。
    //
    // 返回值统一成字符串，Dart 侧好区分「没权限」和「写失败」：
    // ok / denied / failed。
    // ------------------------------------------------------------------

    private fun saveImageToGallery(file: File, result: MethodChannel.Result) {
        if (!file.exists()) {
            result.success("failed")
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            result.success(saveViaMediaStore(file))
            return
        }
        val act = activity
        if (act == null) {
            // 没有 Activity 就没法走运行时授权。老系统上老实返回 denied，
            // 让 Dart 侧提示用户去设置里授权，而不是假装成功。
            result.success("denied")
            return
        }
        if (act.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingSave = file to result
            act.requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQ_WRITE_STORAGE,
            )
            return
        }
        result.success(legacySave(file))
    }

    private fun saveViaMediaStore(file: File): String = try {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, file.name)
            put(MediaStore.Images.Media.MIME_TYPE, mimeOf(file.name))
            put(
                MediaStore.Images.Media.RELATIVE_PATH,
                "${Environment.DIRECTORY_PICTURES}/$galleryAlbum",
            )
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val resolver = appContext.contentResolver
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
        if (uri == null) {
            "failed"
        } else {
            val copied = try {
                resolver.openOutputStream(uri)?.use { out ->
                    file.inputStream().use { it.copyTo(out) }
                } != null
            } catch (_: Exception) {
                false
            }
            if (!copied) {
                // 半截文件不能留在相册里。
                resolver.delete(uri, null, null)
                "failed"
            } else {
                val done = ContentValues().apply {
                    put(MediaStore.Images.Media.IS_PENDING, 0)
                }
                resolver.update(uri, done, null, null)
                "ok"
            }
        }
    } catch (_: Exception) {
        "failed"
    }

    private fun legacySave(file: File): String = try {
        @Suppress("DEPRECATION")
        val pictures =
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
        val dir = File(pictures, galleryAlbum)
        if (!dir.exists() && !dir.mkdirs()) return "failed"
        val dest = File(dir, file.name)
        file.copyTo(dest, overwrite = true)
        // 老系统写完必须主动通知扫描，否则相册里要过很久才出现。
        MediaScannerConnection.scanFile(
            appContext, arrayOf(dest.absolutePath), arrayOf(mimeOf(file.name)), null,
        )
        "ok"
    } catch (_: Exception) {
        "failed"
    }

    private fun mimeOf(name: String): String =
        if (name.endsWith(".png", ignoreCase = true)) "image/png" else "image/jpeg"

    /**
     * 相册里的二级目录名用**宿主 App 的名字**（客户品牌），不是 SDK 名字。
     * 取不到就用中性兜底，不要吐空字符串（会建出 `Pictures/` 根目录下的散图）。
     */
    private val galleryAlbum: String
        get() = HostApp.label(appContext)

    // ------------------------------------------------------------------
    // 权限结果
    // ------------------------------------------------------------------

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQ_WRITE_STORAGE) return false
        val pending = pendingSave ?: return false
        pendingSave = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pending.second.success(if (granted) legacySave(pending.first) else "denied")
        return true
    }
}
