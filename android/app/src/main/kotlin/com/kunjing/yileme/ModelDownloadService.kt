package com.kunjing.yileme

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/**
 * 资源包下载的前台服务（Foreground Service）。
 *
 * 为什么必须有它：App 一进后台，进程就被系统降级成 cached。Android 12 起
 * 系统会直接**冻结** cached 进程（Cached Apps Freezer），CPU 全线停摆，
 * Dart isolate 里的 `HttpClient` 读不到任何字节 —— 表现就是「切到别的应用
 * 下载就不动了」。国产 ROM 更狠，MIUI / EMUI 在进程降级后还会直接切断后台
 * 网络。前台服务把进程优先级从 cached（adj≈900）提到 foreground service
 * （adj≈200），既不会被冻结，也不会被后台网络策略拦。
 *
 * 只负责「保活 + 通知」，真正的下载仍在 Dart 层跑。这样做的原因：
 * 把下载搬到原生等于重写 Range 续传 / SHA256 / manifest 一整套，风险远大于
 * 收益；而保活只需要一个空壳服务 + 一条常驻通知。
 *
 * dataSync 类型：Android 14（API 34）起前台服务必须声明类型，下载属 dataSync。
 * 该类型自带 6 小时/天 的配额上限，对 1.1 GB 的模型包绰绰有余。
 */
class ModelDownloadService : Service() {

    companion object {
        const val CHANNEL_ID = "yileme_download"
        const val NOTIF_ID = 0x5D1

        const val ACTION_START = "com.kunjing.yileme.DL_START"
        const val ACTION_UPDATE = "com.kunjing.yileme.DL_UPDATE"
        const val ACTION_STOP = "com.kunjing.yileme.DL_STOP"
        const val ACTION_FINISH = "com.kunjing.yileme.DL_FINISH"

        /** 每次 notify 都带这三个 extra：文案、已完成字节、总字节（-1 未知）。 */
        const val EXTRA_TEXT = "text"
        const val EXTRA_DONE = "done"
        const val EXTRA_TOTAL = "total"

        /** 点通知要落到哪个页面。 */
        const val EXTRA_ROUTE = "route"

        /** 点通知默认回资源页 —— App 内没有任何下载指示，通知是唯一入口。 */
        const val ROUTE_RESOURCES = "resources"

        /**
         * 拉起前台服务。Android 12+ 在应用处于后台时调 startForegroundService
         * 会抛 ForegroundServiceStartNotAllowedException，调用方必须自己兜住
         * （这里吞掉并返回 false，让 Dart 侧知道「保活没起来」，不影响下载本身）。
         */
        fun start(ctx: Context, text: String, done: Long, total: Long): Boolean = try {
            val i = Intent(ctx, ModelDownloadService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_DONE, done)
                putExtra(EXTRA_TOTAL, total)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ctx.startForegroundService(i)
            } else {
                ctx.startService(i)
            }
            true
        } catch (_: Exception) {
            false
        }

        /**
         * 刷新进度。服务已在跑，直接改通知即可 —— **不要**再 startService：
         * 部分 ROM 对后台 startService 的限制同样会抛异常，而 notify 永远安全。
         */
        fun update(ctx: Context, text: String, done: Long, total: Long) {
            if (!isRunning) return
            try {
                val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
                nm.notify(NOTIF_ID, build(ctx, text, done, total))
            } catch (_: Exception) {
            }
        }

        /**
         * 全部下好了：通知**不撤**，换成「已下载完成」留在通知栏。
         *
         * 与 [stop] 的区别就是这条「留不留」：App 内不再显示任何进度，用户
         * 切出去之后唯一的凭据就是通知栏。安静下完就消失，他回来只会看到
         * 一堆「已下载」，根本不知道刚才有没有在跑。
         */
        fun finish(ctx: Context, text: String) {
            if (isRunning) {
                try {
                    val i = Intent(ctx, ModelDownloadService::class.java).apply {
                        action = ACTION_FINISH
                        putExtra(EXTRA_TEXT, text)
                    }
                    ctx.startService(i)
                    return
                } catch (_: Exception) {
                    isRunning = false
                }
            }
            // 服务已经没了（极短期下载 / 被系统回收）：直接发一条完成通知。
            try {
                val nm = ctx.getSystemService(NotificationManager::class.java)
                nm?.notify(NOTIF_ID, buildDone(ctx, text))
            } catch (_: Exception) {
            }
        }

        fun stop(ctx: Context) {
            if (!isRunning) return
            try {
                val i = Intent(ctx, ModelDownloadService::class.java).apply { action = ACTION_STOP }
                ctx.startService(i)
            } catch (_: Exception) {
                // 极端情况下 startService 被拒，至少把通知撤掉。
                isRunning = false
                try {
                    (ctx.getSystemService(NotificationManager::class.java))?.cancel(NOTIF_ID)
                } catch (_: Exception) {
                }
            }
        }

        /** 服务是否在跑。Dart 侧可能在服务没起来时发 update，用这个挡住。 */
        @Volatile
        var isRunning: Boolean = false
            private set

        /**
         * 完成态通知：可划掉、点击自动消失、点进去回资源页。
         *
         * 不复用 [build] 是因为那边写死了 `setOngoing(true)` 与进度条 ——
         * 一条永远划不掉的「已完成」比没有还烦人。
         */
        private fun buildDone(ctx: Context, text: String): Notification {
            val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            b.setContentTitle("译了么")
                .setContentText(text)
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setOngoing(false)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setContentIntent(pending(ctx))
            return b.build()
        }

        private fun build(ctx: Context, text: String, done: Long, total: Long): Notification {
            val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            b.setContentTitle("译了么")
                .setContentText(text)
                // 系统自带的下载图标：通知小图标必须是纯白剪影，用 launcher 会糊成白块。
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setContentIntent(pending(ctx))

            if (total > 0 && done >= 0) {
                val pct = ((done.toDouble() / total) * 1000).toInt().coerceIn(0, 1000)
                b.setProgress(1000, pct, false)
            } else {
                // 未知总量（还在拉 manifest）时给不确定态的流动条。
                b.setProgress(0, 0, true)
            }
            return b.build()
        }

        private fun pending(ctx: Context): PendingIntent {
            val i = Intent(ctx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra(EXTRA_ROUTE, ROUTE_RESOURCES)
            }
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            return PendingIntent.getActivity(ctx, 0, i, flags)
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                teardown()
                return START_NOT_STICKY
            }
            ACTION_FINISH -> {
                val text = intent.getStringExtra(EXTRA_TEXT) ?: "资源已下载完成"
                teardownKeepNotification(text)
                return START_NOT_STICKY
            }
            else -> {
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: "正在下载资源包"
                val done = intent?.getLongExtra(EXTRA_DONE, -1L) ?: -1L
                val total = intent?.getLongExtra(EXTRA_TOTAL, -1L) ?: -1L
                goForeground(text, done, total)
                acquireWake()
            }
        }
        // 不用 START_STICKY：进程被杀时 Dart 侧早没了，重启一个空服务毫无意义，
        // 反而留一条撤不掉的假通知。下次用户打开 App 由 Dart 侧重新拉起。
        return START_NOT_STICKY
    }

    private fun goForeground(text: String, done: Long, total: Long) {
        val n = build(this, text, done, total)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIF_ID, n)
            }
            isRunning = true
        } catch (e: Exception) {
            // Android 14 对 dataSync 类型有额外校验，个别 ROM 会拒；退化成无类型
            // 前台服务，至少保住进程优先级（保活是主要目的，进度条是附加）。
            try {
                @Suppress("DEPRECATION")
                startForeground(NOTIF_ID, n)
                isRunning = true
            } catch (_: Exception) {
                isRunning = false
            }
        }
    }

    /**
     * 收服务但**保留通知**，并把它换成完成态。
     *
     * `STOP_FOREGROUND_DETACH` 让通知脱离服务的生命周期 —— 用 REMOVE 会连同
     * 通知一起撤掉，那用户就什么都看不到了。
     */
    private fun teardownKeepNotification(text: String) {
        releaseWake()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_DETACH)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(false)
            }
        } catch (_: Exception) {
        }
        isRunning = false
        try {
            (getSystemService(NotificationManager::class.java))?.notify(NOTIF_ID, buildDone(this, text))
        } catch (_: Exception) {
        }
        stopSelf()
    }

    private fun teardown() {
        releaseWake()
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        isRunning = false
        stopSelf()
    }

    override fun onDestroy() {
        releaseWake()
        isRunning = false
        super.onDestroy()
    }

    /**
     * 用户从最近任务里划掉 App：Dart 侧已经没了，没人再更新这条通知。
     * 继续留着只会是一条永远停在某个百分比的假进度，直接收掉。
     */
    override fun onTaskRemoved(rootIntent: Intent?) {
        teardown()
        super.onTaskRemoved(rootIntent)
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(NotificationManager::class.java) ?: return
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val ch = NotificationChannel(
            CHANNEL_ID,
            "资源下载",
            NotificationManager.IMPORTANCE_LOW, // LOW：不发声、不弹横幅，只占通知栏
        ).apply {
            description = "下载语音识别、语音合成与翻译模型时显示进度"
            setShowBadge(false)
            enableVibration(false)
            setSound(null, null)
        }
        nm.createNotificationChannel(ch)
    }

    /**
     * 持 PARTIAL_WAKE_LOCK。
     *
     * 前台服务能免于 cached 冻结，但**不保证屏幕熄灭后 CPU 不睡**：熄屏静止
     * 一段时间系统进入 Doze，网络会被挂起。下载中途锁屏是很常见的操作，
     * 这里拿一把部分唤醒锁，任务结束即释放。
     *
     * 带 6 小时超时上限：万一 Dart 侧异常退出没调 stop，锁也不会永久泄漏。
     */
    private fun acquireWake() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yileme:download").apply {
                setReferenceCounted(false)
                acquire(6 * 60 * 60 * 1000L)
            }
        } catch (_: Exception) {
        }
    }

    private fun releaseWake() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {
        }
        wakeLock = null
    }
}
