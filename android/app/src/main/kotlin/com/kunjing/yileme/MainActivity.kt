package com.kunjing.yileme

import android.Manifest
import android.app.ActivityManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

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
 *
 * rxBytes 用于「语种模型到底下没下」的快速判定。ML Kit 没有下载进度回调，
 * 而国内实测的失败形态是：TCP 连不上 CDN 节点，插件既不报错也不返回，
 * 界面要干等到 180s 超时才回滚。这里用 TrafficStats 采设备累计接收字节，
 * 观察窗口内有没有数据真的流进来 —— 直接看业务本身，不去猜域名可达性
 * （实测 gvt1-cn.com 主域 443 通、但真实 rr4 节点超时，域名判据必误判）。
 *
 * 注意取的是 getTotalRxBytes 而不是 getUidRxBytes：模型下载由 GMS /
 * DownloadProvider 发起，不记在本进程 UID 上，按 UID 采会永远采到 0。
 *
 * online 判断设备当前有没有「可用的互联网连接」（飞行模式 / 关 WiFi 且无蜂窝
 * 时为 false）。Dart 侧据此在**点下载前**拦截并提示，避免用户盯着永远不动的
 * 进度条。注意：这里只回答「有没有网」，不保证「魔搭可达」；后者仍由下载引擎
 * 的 failed 态兜底提示（本进程请求失败码 io / http_*）。
 *
 * 判据只用 NET_CAPABILITY_INTERNET，**不能用 NET_CAPABILITY_VALIDATED**。
 * VALIDATED 是系统拿 captive-portal 探测地址（connectivitycheck.gstatic.com）
 * 打通后才置位的；国内网络基本打不通，于是 WiFi 明明能上网、VALIDATED 却长期
 * 为 false（真机 OPPO PCHM00 实测 everValidated=false，同时 ping 魔搭 23ms 通）。
 * 曾因此出现「点下载弹『当前无网络』」，把整个资源下载堵死；而且手握
 * VALIDATED 的下载中途掉网轮询也会误报。宁放过不误杀 —— 真断网由下面两层兜底：
 * 下载引擎 failed 态、以及 Dart 侧 30s 观察窗的掉网轮询。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "yileme/system"

    /// 蓝牙状态桥（W10）。attach 在 configureFlutterEngine，detach 在 onDestroy，
    /// 否则 Activity 重建时旧 receiver 会挂在已销毁的 context 上。
    private var btBridge: BtBridge? = null

    /// MeloTTS（中英 VITS）原生推理桥。为什么走 sherpa-onnx、为什么用静态
    /// 链接 ORT 的 AAR，见 MeloTtsBridge 类头注释。
    private var meloBridge: MeloTtsBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        captureLaunchRoute()
        btBridge = BtBridge(this, flutterEngine.dartExecutor.binaryMessenger).also { it.attach() }
        meloBridge = MeloTtsBridge(flutterEngine.dartExecutor.binaryMessenger).also { it.attach() }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasGms" -> result.success(hasGms())
                    "totalRamMb" -> result.success(totalRamMb())
                    "rxBytes" -> result.success(TrafficStats.getTotalRxBytes())
                    "freeBytes" -> result.success(freeBytes())
                    "online" -> result.success(isOnline())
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

        // 下载保活通道（与 yileme/system 分开：这里是「长驻状态」，system 是「查一次」）。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yileme/bg")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        // 通知权限在 Android 13+ 要运行时申请。即使被拒，前台服务
                        // 仍能起（进程照样保活），只是通知不可见 —— 所以不阻塞下载。
                        ensureNotificationPermission()
                        val ok = ModelDownloadService.start(
                            this,
                            call.argument<String>("text") ?: "正在下载资源包",
                            (call.argument<Number>("done") ?: -1).toLong(),
                            (call.argument<Number>("total") ?: -1).toLong(),
                        )
                        result.success(ok)
                    }
                    "update" -> {
                        ModelDownloadService.update(
                            this,
                            call.argument<String>("text") ?: "正在下载资源包",
                            (call.argument<Number>("done") ?: -1).toLong(),
                            (call.argument<Number>("total") ?: -1).toLong(),
                        )
                        result.success(null)
                    }
                    "stop" -> {
                        ModelDownloadService.stop(this)
                        result.success(null)
                    }
                    "finish" -> {
                        ModelDownloadService.finish(
                            this,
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
                    else -> result.notImplemented()
                }
            }

        // 同声传译保活通道。与下载分开是刻意的：microphone 类型的前台服务在
        // Android 14 只允许应用可见时启动，生命周期也和下载完全不同（跟随一次
        // 翻译会话），混在一个通道里迟早会互相踩。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yileme/mic")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        // 通知权限被拒时前台服务照样能跑（进程保活不受影响），
                        // 只是通知不可见 —— 所以不阻塞录音。
                        ensureNotificationPermission()
                        val ok = MicCaptureService.start(
                            this,
                            call.argument<String>("text") ?: "正在同声传译",
                        )
                        result.success(ok)
                    }
                    "update" -> {
                        MicCaptureService.update(
                            this,
                            call.argument<String>("text") ?: "正在同声传译",
                        )
                        result.success(null)
                    }
                    "stop" -> {
                        MicCaptureService.stop(this)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /// 通知点击带来的目标路由。Dart 侧起来后会主动取一次。
    private var pendingRoute: String? = null

    /// 热启动：用户点通知时 Activity 已存在，走 onNewIntent。
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val route = intent.getStringExtra(ModelDownloadService.EXTRA_ROUTE) ?: return
        intent.removeExtra(ModelDownloadService.EXTRA_ROUTE)
        // 先存一份：万一 Dart 侧此刻没装 handler，还有 takePendingRoute 兜底。
        pendingRoute = route
        try {
            MethodChannel(flutterEngine!!.dartExecutor.binaryMessenger, "yileme/bg")
                .invokeMethod("openRoute", mapOf("route" to route))
        } catch (_: Exception) {
        }
    }

    private fun captureLaunchRoute() {
        val intent = intent ?: return
        val route = intent.getStringExtra(ModelDownloadService.EXTRA_ROUTE) ?: return
        intent.removeExtra(ModelDownloadService.EXTRA_ROUTE)
        pendingRoute = route
    }

    private val notifRequest = 4002

    /**
     * Android 13（API 33）+ 的 POST_NOTIFICATIONS。
     *
     * 不申请也能起前台服务，但通知会被系统隐藏：用户切出去看不到任何下载迹象，
     * 回来发现「没动」会以为卡死。这里在首次下载时弹一次，结果不用回传 ——
     * Dart 侧每 800ms 会 notify 一次，用户一允许，下一次刷新通知就可见了。
     */
    private fun ensureNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        try {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), notifRequest)
        } catch (_: Exception) {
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

    /**
     * data 分区的可用字节数。
     *
     * 语种模型由 GMS 落在 /data 下，和 App 私有目录同一个分区，所以量这一个
     * 就够。用 availableBytes（对普通 App 可用的额度）而不是 freeBytes
     * （含系统预留），否则会把「其实写不进去」判成「还有空间」。
     *
     * 失败返回 -1：Dart 侧据此跳过存储预检，不要因为量不到就拦下载。
     */
    private fun freeBytes(): Long = try {
        StatFs(Environment.getDataDirectory().absolutePath).availableBytes
    } catch (_: Exception) {
        -1L
    }

    private fun isOnline(): Boolean = try {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val network = cm.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            // 只要求 INTERNET（见类头注释：VALIDATED 在国内长期为 false，会误杀）。
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        } else {
            @Suppress("DEPRECATION")
            cm.activeNetworkInfo?.isConnectedOrConnecting == true
        }
    } catch (_: Exception) {
        false
    }

    // ---------------------------------------------------------------------
    // 存图到系统相册
    //
    // 之前「保存图片」只把文件写进 App 私有目录就提示「已保存到相册」，相册里
    // 根本看不到 —— 因为压根没碰过 MediaStore。这里补上真正的落库：
    //
    // * Android 10(Q)+：走 MediaStore.Images 插入，配 RELATIVE_PATH，
    //   **不需要任何存储权限**；写完把 IS_PENDING 置 0 相册才会扫到。
    // * Android 9 及以下：MediaStore 还是要 WRITE_EXTERNAL_STORAGE 才能写，
    //   所以先申请运行时权限，再落到公共 Pictures/<应用名> 并通知媒体扫描。
    //
    // 返回值统一成字符串，Dart 侧好区分「没权限」和「写失败」：
    // ok / denied / failed。
    // ---------------------------------------------------------------------

    private val writeStorageRequest = 4001
    private var pendingSave: Pair<File, MethodChannel.Result>? = null

    private fun saveImageToGallery(file: File, result: MethodChannel.Result) {
        if (!file.exists()) {
            result.success("failed")
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            result.success(saveViaMediaStore(file))
            return
        }
        // Q 以下：没有权限就先申请，结果在 onRequestPermissionsResult 里续上。
        if (checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingSave = file to result
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                writeStorageRequest,
            )
            return
        }
        result.success(legacySave(file))
    }

    private fun saveViaMediaStore(file: File): String = try {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, file.name)
            put(MediaStore.Images.Media.MIME_TYPE, mimeOf(file.name))
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/$galleryAlbum")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val resolver = contentResolver
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
        if (uri == null) {
            "failed"
        } else {
            val copied = try {
                resolver.openOutputStream(uri)?.use { out ->
                    file.inputStream().use { it.copyTo(out) }
                } != null
            } catch (e: Exception) {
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
        val pictures = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
        val dir = File(pictures, galleryAlbum)
        if (!dir.exists() && !dir.mkdirs()) return "failed"
        val dest = File(dir, file.name)
        file.copyTo(dest, overwrite = true)
        // 老系统写完必须主动通知扫描，否则相册里要过很久才出现。
        MediaScannerConnection.scanFile(
            this, arrayOf(dest.absolutePath), arrayOf(mimeOf(file.name)), null,
        )
        "ok"
    } catch (_: Exception) {
        "failed"
    }

    private fun mimeOf(name: String): String =
        if (name.endsWith(".png", ignoreCase = true)) "image/png" else "image/jpeg"

    private val galleryAlbum: String
        // 相册里的二级目录用应用名（译了么）。没有 strings.xml，直接从
        // PackageManager 取 manifest 的 android:label，跟桌面图标名一致。
        get() = applicationInfo.loadLabel(packageManager).toString().ifEmpty { "yileme" }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        // 蓝牙授权走 ActivityCompat 发起的请求，结果要转给桥自己处理，
        // 不能混进下面相册那条分支。
        if (requestCode == BtBridge.PERM_REQUEST) {
            btBridge?.onPermissionResult(requestCode, grantResults)
            return
        }
        if (requestCode != writeStorageRequest) return
        val pending = pendingSave ?: return
        pendingSave = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pending.second.success(if (granted) legacySave(pending.first) else "denied")
    }

    override fun onDestroy() {
        btBridge?.detach()
        btBridge = null
        meloBridge?.detach()
        meloBridge = null
        super.onDestroy()
    }
}
