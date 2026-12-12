package com.kunjingai.offlinetranslate.plugin

import android.content.Context
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * 安卓侧诊断日志：`<外部私有目录>/DiagLog.txt`。
 *
 * **为什么需要**：iOS 早就有 `DiagLog.swift`，安卓 release 包却一行现场都不留
 * （`debugPrint` 只有 `--console` 附加时才可见）。23 号问题 A 的排查因此只能靠
 * 「看代码 + 猜」——锁屏 5 分钟回来下载失败，是进程被冻结、被切网、还是服务
 * 没起来？三者表现一样，没有日志就无法定性。
 *
 * 落盘位置选外部私有目录（`Android/data/<pkg>/files`），而不是内部 `filesDir`：
 * 用户能用文件管理器直接拷出来发给我们，不必连 adb。
 *
 * 轮转：单文件超过 [MAX_BYTES] 就改名成 `DiagLog.1.txt`（只保留一代）。24 小时
 * 长跑会写出不少字节，但一轮 2 MB 足够覆盖「从下载开始到失败」这段。
 */
object DiagLog {
    private const val FILE_NAME = "DiagLog.txt"
    private const val ROTATED_NAME = "DiagLog.1.txt"
    private const val MAX_BYTES = 2L * 1024 * 1024

    /** 单线程串行写：多线程 append 同一个文件会互相截断。 */
    private val io = Executors.newSingleThreadExecutor { r ->
        Thread(r, "kunjing-diag").apply { isDaemon = true }
    }

    private val fmt = SimpleDateFormat("MM-dd HH:mm:ss.SSS", Locale.US)

    fun fileOf(ctx: Context): File {
        val dir = ctx.getExternalFilesDir(null) ?: ctx.filesDir
        return File(dir, FILE_NAME)
    }

    /**
     * @param sync true 时写完才返回。用在「下一条日志可能永远写不出来」的时刻
     *   （大模型 mmap 前、可疑的强杀前）。
     */
    fun write(ctx: Context, text: String, sync: Boolean) {
        val app = ctx.applicationContext
        val line = "${fmt.format(Date())} $text\n"
        if (sync) {
            runCatching { append(app, line) }
            return
        }
        io.execute { runCatching { append(app, line) } }
    }

    private fun append(ctx: Context, line: String) {
        val f = fileOf(ctx)
        if (f.exists() && f.length() > MAX_BYTES) {
            val old = File(f.parentFile, ROTATED_NAME)
            runCatching { old.delete() }
            runCatching { f.renameTo(old) }
        }
        f.appendText(line)
    }
}
