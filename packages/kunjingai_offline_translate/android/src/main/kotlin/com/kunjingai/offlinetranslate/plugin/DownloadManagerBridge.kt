package com.kunjingai.offlinetranslate.plugin

import android.app.DownloadManager
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Environment
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executors

/**
 * 安卓侧的「字节搬运」：交给系统 `DownloadManager`（L3）。
 *
 * **为什么不能继续用 Dart 的 HttpClient**：24 小时反复断网的场景里，前 6 小时
 * 靠 `dataSync` 前台服务扛得住，之后配额触顶、进程被冻结，Dart 写的重试与
 * `NetworkCallback` 全都不会再跑。`DownloadManager` 活在系统进程，不受 App
 * 前台服务配额限制、不受 App 进程存活影响，断网自动等、恢复自动续、进程被杀
 * 也能自己完成 —— 这是安卓上唯一能跨过那条线的形态。
 *
 * 与 iOS `BgSession` 的分工一致：**系统搬字节，Dart 只做清单、SHA、解压、状态机**。
 *
 * 三个不显然的约束：
 *   1. `DownloadManager` **不能写 App 内部目录**（`/data/user/0/<pkg>/...`），
 *      所以先落到 `externalCacheDir/kunjing-dl/`，完成后由 [copyTo] 搬到目标路径。
 *      峰值因此是「单文件 + 单文件」≈ 最大文件体积的两倍，空间不足必须报错而不是静默失败。
 *   2. id ↔ nid 的映射必须落盘（SharedPreferences）：进程重启后系统里那些任务还在，
 *      没有映射就对不上号，界面会显示 0%。
 *   3. 完成回调只能靠广播（`ACTION_DOWNLOAD_COMPLETE`），且 Android 14 起
 *      `registerReceiver` 必须显式给导出标志。
 */
object DownloadManagerBridge {
    private const val PREFS = "kunjing_dm"
    private const val KEY_MAP = "nid_to_download_id"
    private const val TMP_DIR = "kunjing-dl"

    /** copy 大文件（最大 568 MB）不能占主线程，也不能和日志抢同一个线程。 */
    private val io = Executors.newSingleThreadExecutor { r ->
        Thread(r, "kunjing-dm").apply { isDaemon = true }
    }

    private fun dm(ctx: Context) =
        ctx.getSystemService(Context.DOWNLOAD_SERVICE) as? DownloadManager

    private fun prefs(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun loadMap(ctx: Context): MutableMap<String, Long> {
        val raw = prefs(ctx).getString(KEY_MAP, null) ?: return mutableMapOf()
        return raw.split('\n').mapNotNull { line ->
            val i = line.indexOf('=')
            if (i <= 0) null else line.substring(0, i) to
                (line.substring(i + 1).toLongOrNull() ?: return@mapNotNull null)
        }.toMap().toMutableMap()
    }

    private fun saveMap(ctx: Context, map: Map<String, Long>) {
        prefs(ctx).edit()
            .putString(KEY_MAP, map.entries.joinToString("\n") { "${it.key}=${it.value}" })
            .apply()
    }

    /** nid 里有 `|` 和 `/`，不能直接当文件名。 */
    private fun tmpName(nid: String): String {
        val d = MessageDigest.getInstance("MD5").digest(nid.toByteArray())
        return d.joinToString("") { "%02x".format(it) }
    }

    private fun tmpDir(ctx: Context): File {
        val base = ctx.externalCacheDir ?: ctx.cacheDir
        return File(base, TMP_DIR).apply { mkdirs() }
    }

    /**
     * 批量投递。返回 `{accepted: n, skipped: n}`。
     *
     * 已存在且非空的目标文件直接跳过（续传语义在 Dart 侧已经按文件粒度判断过，
     * 这里只防「重复 enqueue 同一路径」）。
     */
    fun enqueue(
        ctx: Context,
        files: List<Map<String, String>>,
        onEvent: (Map<String, Any>) -> Unit,
    ): Map<String, Any> {
        val manager = dm(ctx) ?: return mapOf("accepted" to 0, "skipped" to 0)
        val map = loadMap(ctx)
        var accepted = 0
        var skipped = 0
        for (f in files) {
            val nid = f["id"] ?: continue
            val url = f["url"] ?: continue
            val dest = f["dest"] ?: continue
            val existing = File(dest)
            if (existing.exists() && existing.length() > 0) {
                skipped++
                onEvent(
                    mapOf(
                        "id" to nid, "done" to existing.length(), "total" to existing.length(),
                        "state" to "done", "error" to "",
                    )
                )
                continue
            }
            val tmp = File(tmpDir(ctx), tmpName(nid))
            if (tmp.exists()) tmp.delete() // 旧残片：DownloadManager 不会续一个来路不明的文件

            val req = DownloadManager.Request(Uri.parse(url))
                .setDestinationInExternalFilesDir(ctx, Environment.DIRECTORY_DOWNLOADS, "$TMP_DIR/${tmp.name}")
                // 静默：进度由我们自己的前台服务通知呈现，系统那条会和它打架。
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_HIDDEN)
                .setAllowedOverMetered(true)   // Q-5：移动数据也自动续
                .setAllowedOverRoaming(false)  // 漫游费不该被「自动续」带出来
            runCatching {
                val id = manager.enqueue(req)
                map[nid] = id
                accepted++
            }.onFailure {
                DiagLog.write(ctx, "[dm] enqueue 失败 $nid：$it", false)
                onEvent(
                    mapOf(
                        "id" to nid, "done" to 0, "total" to 0,
                        "state" to "failed", "error" to "dm_enqueue",
                    )
                )
            }
        }
        saveMap(ctx, map)
        DiagLog.write(ctx, "[dm] 投递 $accepted 个、跳过 $skipped 个", false)
        return mapOf("accepted" to accepted, "skipped" to skipped)
    }

    fun cancel(ctx: Context, nids: List<String>) {
        val manager = dm(ctx) ?: return
        val map = loadMap(ctx)
        val targets = if (nids.isEmpty()) map.keys.toList() else nids
        for (nid in targets) {
            val id = map.remove(nid) ?: continue
            runCatching { manager.remove(id) }
            runCatching { File(tmpDir(ctx), tmpName(nid)).delete() }
        }
        saveMap(ctx, map)
    }

    /**
     * 拉一次真值。
     *
     * 对应 Dart 的 `bgState`。**必须包含系统里所有还在跑 / 已完成待搬的任务**：
     * Dart 回前台时靠它把「后台早已下完」补上，否则任务会永远停在 downloading。
     */
    fun snapshot(ctx: Context, onEvent: (Map<String, Any>) -> Unit): Map<String, Any> {
        val manager = dm(ctx) ?: return mapOf("nativeTasks" to emptyList<Any>())
        val map = loadMap(ctx)
        if (map.isEmpty()) return mapOf("nativeTasks" to emptyList<Any>())

        val tasks = mutableListOf<Map<String, Any>>()
        val q = DownloadManager.Query().setFilterById(*map.values.toLongArray())
        runCatching {
            manager.query(q).use { c ->
                while (c.moveToNext()) {
                    val id = c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_ID))
                    val nid = map.entries.firstOrNull { it.value == id }?.key ?: continue
                    val done =
                        c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR))
                    val total = c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
                    val status = c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
                    val reason =
                        c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON))
                    val t = when (status) {
                        DownloadManager.STATUS_SUCCESSFUL -> "done"
                        DownloadManager.STATUS_FAILED -> "failed"
                        DownloadManager.STATUS_PAUSED -> "running" // 等网：对 Dart 就是「还在跑」
                        else -> "running"
                    }
                    tasks.add(
                        mapOf(
                            "id" to nid, "done" to done, "total" to total,
                            "state" to t, "error" to if (t == "failed") "dm_$reason" else "",
                        ),
                    )
                    // 已经完成但还没搬过来的：顺手把事件推给 Dart，让它去校验。
                    if (t == "done") finish(ctx, manager, id, nid, onEvent)
                }
            }
        }
        return mapOf("nativeTasks" to tasks)
    }

    /** 广播入口：某个 downloadId 结束了。 */
    fun onComplete(ctx: Context, downloadId: Long, onEvent: (Map<String, Any>) -> Unit) {
        val manager = dm(ctx) ?: return
        val map = loadMap(ctx)
        val nid = map.entries.firstOrNull { it.value == downloadId }?.key ?: return
        finish(ctx, manager, downloadId, nid, onEvent)
    }

    /**
     * 把系统临时文件搬到 Dart 指定的目标路径，然后推终态事件。
     *
     * 搬运动作放到后台线程：最大单文件 568 MB，主线程 copy 会 ANR。
     */
    private fun finish(
        ctx: Context,
        manager: DownloadManager,
        downloadId: Long,
        nid: String,
        onEvent: (Map<String, Any>) -> Unit,
    ) {
        val map = loadMap(ctx)
        // 目标路径不在映射里 —— 由 snapshot 的调用方（插件）补；这里从 tmp 找。
        val tmp = File(tmpDir(ctx), tmpName(nid))
        val mapKey = "nid_to_dest"
        val destPath = prefs(ctx).getString("$mapKey:$nid", null)
        if (destPath == null) {
            // 没有目标路径就没法搬。报失败，别让 Dart 白等。
            onEvent(
                mapOf(
                    "id" to nid, "done" to 0, "total" to 0,
                    "state" to "failed", "error" to "dm_no_dest",
                ),
            )
            return
        }
        io.execute {
            try {
                val dest = File(destPath)
                dest.parentFile?.mkdirs()
                if (!tmp.exists()) {
                    // 系统可能已把文件移到它自己的目录（部分 ROM 行为）：按 id 再找一次。
                    val uri = manager.getUriForDownloadedFile(downloadId)
                    if (uri == null) throw IllegalStateException("临时文件不存在")
                    ctx.contentResolver.openInputStream(uri)?.use { input ->
                        dest.outputStream().use { output -> input.copyTo(output) }
                    } ?: throw IllegalStateException("无法打开系统下载文件")
                } else {
                    if (dest.exists()) dest.delete()
                    if (!tmp.renameTo(dest)) {
                        tmp.inputStream().use { input ->
                            dest.outputStream().use { output -> input.copyTo(output) }
                        }
                        tmp.delete()
                    }
                }
                manager.remove(downloadId)
                map.remove(nid)
                saveMap(ctx, map)
                prefs(ctx).edit().remove("$mapKey:$nid").apply()
                DiagLog.write(ctx, "[dm] 完成搬运 $nid → $destPath", false)
                onEvent(
                    mapOf(
                        "id" to nid, "done" to dest.length(), "total" to dest.length(),
                        "state" to "done", "error" to "",
                    ),
                )
            } catch (e: Exception) {
                DiagLog.write(ctx, "[dm] 搬运失败 $nid：$e", false)
                onEvent(
                    mapOf(
                        "id" to nid, "done" to 0, "total" to 0,
                        "state" to "failed", "error" to "dm_move",
                    ),
                )
            }
        }
    }

    /** 目标路径要落盘：`snapshot` 与广播都拿不到 Dart 的 dest 参数。 */
    fun rememberDest(ctx: Context, nid: String, dest: String) {
        prefs(ctx).edit().putString("nid_to_dest:$nid", dest).apply()
    }
}
