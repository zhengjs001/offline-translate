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
 * 录音保活的前台服务（foregroundServiceType = microphone）。
 *
 * 为什么必须有它 —— 两条独立的系统限制，缺一个都录不成：
 *
 * 1. **后台麦克风封禁**：Android 9（API 28）起，处于后台的应用不允许访问麦克风。
 *    锁屏后 Activity 走 onStop，进程立刻变「后台」，此时 `AudioRecord` 要么抛
 *    `IllegalStateException`，要么更阴的 —— **启动成功但回调里全是静音样本**。
 *    后者最难查：界面显示「录音中」、计时在走，ASR 却一个字节都识别不出来。
 *    唯一豁免路径就是带 microphone 类型的前台服务。
 *
 * 2. **Cached Apps Freezer**：Android 12 起系统会冻结 cached 进程，CPU 全线停摆，
 *    Dart isolate 和 ONNX 推理一起停。前台服务把进程从 adj≈900 提到 adj≈200，
 *    才不被冻。
 *
 * 只有 Android 需要这套东西；iOS 走 UIBackgroundModes=audio，见 Info.plist。
 *
 * **启动时机很关键**：microphone 类型的前台服务在 Android 14(API 34)+ 只允许
 * 应用**可见时**启动，切到后台再拉会抛 `ForegroundServiceStartNotAllowedException`。
 * 所以必须点「开始翻译」那一瞬间（App 还在前台）就起来，不能等切后台再补。
 */
class MicCaptureService : Service() {

    companion object {
        const val CHANNEL_ID = "yileme_mic"
        const val NOTIF_ID = 0x5D2

        const val ACTION_START = "com.kunjing.yileme.MIC_START"
        const val ACTION_UPDATE = "com.kunjing.yileme.MIC_UPDATE"
        const val ACTION_STOP = "com.kunjing.yileme.MIC_STOP"

        const val EXTRA_TEXT = "text"

        /**
         * 拉起前台服务。返回 false 表示这次没起来（Android 12+ 后台启动限制、
         * 或 ROM 拒绝）——调用方按「保活没开」处理即可，录音本身在前台照常。
         */
        fun start(ctx: Context, text: String): Boolean = try {
            val i = Intent(ctx, MicCaptureService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_TEXT, text)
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
         * 改通知文案（暂停 / 继续 / 已识别 N 句）。
         *
         * 服务已在跑时**不要**再 startService：后台调用同样受 startService 限制，
         * 而 notify 永远安全。
         */
        fun update(ctx: Context, text: String) {
            if (!isRunning) return
            try {
                val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
                nm.notify(NOTIF_ID, build(ctx, text))
            } catch (_: Exception) {
            }
        }

        fun stop(ctx: Context) {
            if (!isRunning) return
            try {
                val i = Intent(ctx, MicCaptureService::class.java).apply { action = ACTION_STOP }
                ctx.startService(i)
            } catch (_: Exception) {
                isRunning = false
                try {
                    ctx.getSystemService(NotificationManager::class.java)?.cancel(NOTIF_ID)
                } catch (_: Exception) {
                }
            }
        }

        /** Dart 侧可能在服务没起来时发 update，用这个挡住。 */
        @Volatile
        var isRunning: Boolean = false
            private set

        private fun build(ctx: Context, text: String): Notification {
            val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            b.setContentTitle("译了么")
                .setContentText(text)
                // Android 要求通知小图标是纯白剪影，用 launcher 会糊成白块。
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setContentIntent(pending(ctx))
            return b.build()
        }

        private fun pending(ctx: Context): PendingIntent {
            val i = Intent(ctx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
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
            ACTION_UPDATE -> {
                val text = intent.getStringExtra(EXTRA_TEXT) ?: "正在同声传译"
                if (isRunning) update(this, text) else goForeground(text)
            }
            else -> {
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: "正在同声传译"
                goForeground(text)
                acquireWake()
            }
        }
        // 进程被系统杀掉时 Dart 侧早没了，重启一个空服务只会留一条撤不掉的
        // 假通知「正在翻译」，反而误导用户。
        return START_NOT_STICKY
    }

    private fun goForeground(text: String) {
        val n = build(this, text)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIF_ID, n)
            }
            isRunning = true
        } catch (e: Exception) {
            // Android 14 要求 manifest 里声明过该类型且应用可见，个别 ROM 校验更严。
            // 退化成无类型前台服务：进程优先级还在，麦克风可能仍被拦 ——
            // 聊胜于无，且不阻断录音本身。
            try {
                @Suppress("DEPRECATION")
                startForeground(NOTIF_ID, n)
                isRunning = true
            } catch (_: Exception) {
                isRunning = false
            }
        }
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
     * 用户从最近任务划掉 App：Dart 侧已经没了，没人再 update 这条通知。
     * 留着只会是一条永远「正在翻译」的假通知，直接收。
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
            "同声传译",
            NotificationManager.IMPORTANCE_LOW, // LOW：不发声、不弹横幅，只占通知栏
        ).apply {
            description = "同声听译时保持麦克风与识别在后台运行"
            setShowBadge(false)
            enableVibration(false)
            setSound(null, null)
        }
        nm.createNotificationChannel(ch)
    }

    /**
     * 持 PARTIAL_WAKE_LOCK。
     *
     * 前台服务能免于 cached 冻结，但**不保证熄屏后 CPU 不睡**：锁屏静止一会儿
     * 系统进 Doze，CPU 核被挂起，AudioRecord 的回调线程和 ONNX 推理就一起停了 ——
     * 表现是「锁屏后录的音频全是断的」。这里拿一把部分唤醒锁顶住。
     *
     * 2 小时超时是兜底：万一 Dart 侧异常没调 stop，锁不会永久泄漏（耗电）。
     */
    private fun acquireWake() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yileme:mic").apply {
                setReferenceCounted(false)
                acquire(2 * 60 * 60 * 1000L)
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
