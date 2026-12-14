package com.kunjingai.offlinetranslate.plugin

import android.app.DownloadManager
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import java.io.File
import java.security.MessageDigest
import java.util.Collections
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
 * 四个不显然的约束：
 *   1. `DownloadManager` **不能写 App 内部目录**（`/data/user/0/<pkg>/...`），
 *      所以先落到 `externalFilesDir/Download/kunjing-dl/`，完成后由 [finish]
 *      搬到目标路径。峰值因此是「单文件 + 单文件」≈ 最大文件体积的两倍。
 *   2. id ↔ nid 的映射必须落盘（SharedPreferences）：进程重启后系统里那些任务还在，
 *      没有映射就对不上号，界面会显示 0%。
 *   3. 完成回调只能靠广播（`ACTION_DOWNLOAD_COMPLETE`），且 Android 14 起
 *      `registerReceiver` 必须显式给导出标志。**进程被杀时广播收不到** ——
 *      所以 [snapshot] 必须在回前台时补做搬运，这是唯一的兜底。
 *   4. 「系统说下完了」≠「Dart 能校验了」。系统把文件放在自己的目录里，
 *      要等我们 copy 到 dest 才算数。**在这之前 [snapshot] 一律报 `running`**，
 *      否则 Dart 会拿着一个还不存在的 dest 去 stat，判成 `io` 失败并删档重下
 *      （一晚上白下几轮，这正是 24 小时实验最容易踩的坑）。
 */
object DownloadManagerBridge {
    private const val PREFS = "kunjing_dm"
    private const val KEY_MAP = "nid_to_download_id"
    private const val KEY_DEST = "nid_to_dest"
    private const val TMP_DIR = "kunjing-dl"
    private const val PART_SUFFIX = ".dmpart"

    /**
     * 暂停时保留下来的前缀字节数。
     *
     * **这是「暂停不清零」的唯一依据**：`manager.remove()` 会把系统那份文件一起删掉，
     * 系统侧没有任何「暂停但保留文件」的 API。所以暂停前必须把已下到的字节拷成
     * `*.keep`，续传时按 `Range: bytes=<前缀长度>-` 只取后半段。
     */
    private const val KEY_OFF = "nid_off"

    /** 续传段 `*.seg` 补齐后要校验的字节数（拼错了宁可从 0 重下，也不能交付坏文件）。 */
    private const val KEY_EXPECT = "nid_expect"

    /** copy 大文件（最大 568 MB）不能占主线程，也不能和日志抢同一个线程。 */
    private val io = Executors.newSingleThreadExecutor { r ->
        Thread(r, "kunjing-dm").apply { isDaemon = true }
    }

    /**
     * 正在搬运的 downloadId。
     *
     * 广播和 [snapshot] 会同时命中同一条已完成任务（广播先到、回前台又扫一次），
     * 两个 copy 并行写同一个 dest 会互相截断 —— 表现是「文件下完了但校验不过」。
     */
    private val moving: MutableSet<Long> = Collections.synchronizedSet(mutableSetOf())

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
        if (map.isEmpty()) {
            prefs(ctx).edit().remove(KEY_MAP).apply()
            return
        }
        prefs(ctx).edit()
            .putString(KEY_MAP, map.entries.joinToString("\n") { "${it.key}=${it.value}" })
            .apply()
    }

    /**
     * `KEY_MAP` 的读改写互斥。
     *
     * **这是 2026-12-14「TTS 卡校验中」的第二根因**：`finish()` 在 io 线程摘掉一条
     * 映射后落盘，而 `snapshot()` 用的是**它自己开局那一份副本**，末尾无条件
     * `saveMap(ctx, map)` —— 旧副本把刚删掉的条目写回来，于是
     * `asr_encoder` / `vocab` / `mt` 那几条每 3 秒复活一次，日志连续刷
     * 「任务消失」60 多轮。表被写脏之后，幽灵判定又会去删 tmp，把正在搬运的
     * 文件一起删掉，形成「越修越坏」的死循环。
     */
    private val mapLock = Any()

    /**
     * 原子摘除一条映射：`load → remove → save` 全程持锁。
     *
     * 所有「删除」都必须走这里，禁止 `loadMap` + `saveMap` 手写两步 ——
     * 两步之间任何一次并发写都会被旧副本覆盖。
     */
    private fun removeFromMap(ctx: Context, nid: String) {
        synchronized(mapLock) {
            val m = loadMap(ctx)
            if (m.remove(nid) == null) return
            saveMap(ctx, m)
        }
    }

    /** nid 里有 `|` 和 `/`，不能直接当文件名。 */
    private fun tmpName(nid: String): String {
        val d = MessageDigest.getInstance("MD5").digest(nid.toByteArray())
        return d.joinToString("") { "%02x".format(it) }
    }

    /**
     * 系统临时目录。**必须与 `setDestinationInExternalFilesDir` 的落点一致**。
     *
     * 原来这里用 `externalCacheDir`，而投递用的是 `externalFilesDir/Download`，
     * 两个路径根本不是同一个 —— 搬运永远找不到那份临时文件，只能退回
     * `getUriForDownloadedFile` 全量再拷一遍（慢，而且系统条目一被清就彻底丢）。
     */
    private fun tmpDir(ctx: Context): File {
        val base = ctx.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: ctx.filesDir
        return File(base, TMP_DIR).apply { mkdirs() }
    }

    private fun tmpFile(ctx: Context, nid: String) = File(tmpDir(ctx), tmpName(nid))

    /** 续传时系统写的那一段（**不含** `*.keep` 里的前缀）。 */
    private fun segFile(ctx: Context, nid: String) =
        File(tmpDir(ctx), tmpName(nid) + ".seg")

    /** 暂停时从系统那份里拷出来的前缀。 */
    private fun keepFile(ctx: Context, nid: String) =
        File(tmpDir(ctx), tmpName(nid) + ".keep")

    /**
     * 只拷前 [bytes] 个字节。
     *
     * 系统那份在拷贝期间还会继续增长，所以**不能按 `src.length()` 全拷**：
     * 长度必须在开始那一刻定死，否则拷进来的可能是「一半旧数据 + 一半新数据」，
     * 越界部分还会把续传的偏移算错。
     *
     * @return 实际写入的字节数（小于 [bytes] 说明源被提前删了，调用方要当失败处理）。
     */
    private fun copyPrefix(src: File, dst: File, bytes: Long): Long {
        if (bytes <= 0 || !src.exists()) return 0
        var left = minOf(bytes, src.length())
        val want = left
        dst.outputStream().use { output ->
            src.inputStream().use { input ->
                val buf = ByteArray(64 * 1024)
                while (left > 0) {
                    val n = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (n <= 0) break
                    output.write(buf, 0, n)
                    left -= n
                }
            }
        }
        return want - left
    }

    /**
     * 系统下载器的通知可见性。
     *
     * **唯一不能用的就是 `VISIBILITY_HIDDEN`（值 2）**：它要求 signature 级权限
     * `android.permission.DOWNLOAD_WITHOUT_NOTIFICATION`，普通应用即使写进 manifest
     * 也拿不到授权，系统会在 `enqueue` 那一刻直接抛
     * `SecurityException: Invalid value for visibility: 2` —— 而且这是**每个文件都抛**，
     * 结果是「一个字节都没投出去，包归位 paused」。（2026-12-12 K80 / Android 14 实测）
     *
     * 所以只能退到噪声最小的合法值：API 29+ 用「仅完成时通知」，更低版本用「下载中可见」。
     * 这条通知不常驻：搬运成功后我们 `manager.remove`，系统会把通知一并撤掉。
     */
    private fun notifyVisibility(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_ONLY_COMPLETION
        } else {
            DownloadManager.Request.VISIBILITY_VISIBLE
        }

    /** 一条系统下载记录的三个关键列。 */
    private data class Row(val status: Int, val done: Long, val total: Long)

    private fun rowOf(manager: DownloadManager, id: Long): Row? = runCatching {
        manager.query(DownloadManager.Query().setFilterById(id)).use { c ->
            if (c != null && c.moveToFirst()) {
                Row(
                    c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)),
                )
            } else {
                null
            }
        }
    }.getOrNull()

    private fun destOf(ctx: Context, nid: String): String? =
        prefs(ctx).getString("$KEY_DEST:$nid", null)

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
        // 只记「本次真动过的条目」，末尾按增量合并回磁盘。
        // 直接 `saveMap(ctx, map)` 是拿开局副本整体覆盖 —— 循环期间若别的任务
        // 已完成并被 [finish] 摘掉，会被这条旧副本复活（12-14 的刷屏就是这个）。
        val added = mutableMapOf<String, Long>()
        val removed = mutableListOf<String>()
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
            // 这一条系统里可能还在跑、或者已经下完还没搬。**不能重投**：
            // 重投要先删 tmp、再 remove 旧 id，那 568 MB 就白下了 —— 而这恰好是
            // 「App 被杀 → 系统下完 → 用户重新打开」最常见的形态。
            // 报 running，让 Dart 接着等；完成由广播 / snapshot 里的 finish 推。
            val oldId = map[nid]
            if (oldId != null) {
                val row = rowOf(manager, oldId)
                if (row != null && row.status != DownloadManager.STATUS_FAILED) {
                    skipped++
                    onEvent(
                        mapOf(
                            "id" to nid, "done" to row.done, "total" to row.total,
                            "state" to "running", "error" to "",
                        )
                    )
                    continue
                }
                // 旧任务确实失败了 / 系统里已经没了：清掉再投。
                runCatching { manager.remove(oldId) }
                map.remove(nid)
                removed.add(nid)
            }

            val tmp = tmpFile(ctx, nid)
            val seg = segFile(ctx, nid)
            val keep = keepFile(ctx, nid)
            // 暂停留下的前缀：有它才能从断点续，没有就是全新一轮。
            val off = if (keep.exists() && keep.length() > 0) {
                prefs(ctx).getLong("$KEY_OFF:$nid", keep.length())
            } else {
                0L
            }
            // 清单体积：续传拼接后要按它校验。系统的 `TOTAL_SIZE_BYTES` 在 Range
            // 请求下可能只报「这一段」的大小，靠它校验会把好文件判成坏文件。
            val expectPref = f["size"]?.toLongOrNull() ?: 0L
            if (expectPref > 0) {
                prefs(ctx).edit().putLong("$KEY_EXPECT:$nid", expectPref).apply()
            }
            if (seg.exists()) seg.delete() // 上一轮没拼完的半截，宁可丢
            if (off <= 0) {
                // 旧残片：DownloadManager 不会续一个来路不明的文件
                if (tmp.exists()) tmp.delete()
                if (keep.exists()) keep.delete()
            }

            val req = DownloadManager.Request(Uri.parse(url))
            if (off > 0) {
                DiagLog.write(
                    ctx,
                    "[dm] 续传投递 $nid off=$off keep=${keep.length()}",
                    false,
                )
                // 续传：只要前缀之后那一段，落到 .seg，完成时由 [finish] 拼接。
                // `addRequestHeader` 在个别 ROM 上会抛，包一层；服务端若不支持 Range
                // 会回 200 全量，那时 .seg 就是整包，长度校验会把这种情况挡下来。
                runCatching { req.addRequestHeader("Range", "bytes=$off-") }
                req.setDestinationInExternalFilesDir(
                    ctx, Environment.DIRECTORY_DOWNLOADS, "$TMP_DIR/${seg.name}",
                )
            } else {
                req.setDestinationInExternalFilesDir(
                    ctx, Environment.DIRECTORY_DOWNLOADS, "$TMP_DIR/${tmp.name}",
                )
            }
            req.setNotificationVisibility(notifyVisibility())
                // 系统必然要发这条通知（见 notifyVisibility 的注释），那就让内容有用一点：
                // 我们在搬运完成后会 manager.remove，通知随之消失，不会常驻。
                .setTitle(nid.substringAfter('|', nid))
                .setDescription("译了么 · 离线资源包")
                .setAllowedOverMetered(true)   // Q-5：移动数据也自动续
                .setAllowedOverRoaming(false)  // 漫游费不该被「自动续」带出来
            runCatching {
                val id = manager.enqueue(req)
                map[nid] = id
                added[nid] = id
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
        // 增量合并：先摘掉本次作废的旧 id，再写入本次新投递的 id。
        // 其它 nid 一律以磁盘上的现状为准，绝不回写开局副本。
        synchronized(mapLock) {
            val cur = loadMap(ctx)
            for (nid in removed) cur.remove(nid)
            cur.putAll(added)
            saveMap(ctx, cur)
        }
        DiagLog.write(ctx, "[dm] 投递 $accepted 个、跳过 $skipped 个", false)
        return mapOf("accepted" to accepted, "skipped" to skipped)
    }

    fun cancel(ctx: Context, nids: List<String>) {
        val manager = dm(ctx) ?: return
        val map = loadMap(ctx)
        val sp = prefs(ctx)
        val p = sp.edit()
        // P24：暂停时 finish() 会把 nid 从 map 里摘掉（只留 KEY_OFF 记账 + .keep）。
        // 旧代码 `val id = map.remove(nid) ?: continue` 会把这类 nid **整段跳过**：
        // .keep / .seg / KEY_OFF 全部残留，取消后再点下载就从旧前缀中间续。
        // 21:20 真机复现：暂停 3 个 .keep（20+6.4+16.6 MB），取消 12 s 后仍全在。
        //
        // 另外 nids 为空（全局清理）时也要覆盖「已暂停」那批 —— 它们同样不在 map，
        // 只存在 KEY_OFF 里。
        val parked = sp.all.keys.mapNotNull { key ->
            if (key.startsWith("$KEY_OFF:")) key.removePrefix("$KEY_OFF:") else null
        }
        val targets = if (nids.isEmpty()) (map.keys + parked).toSet().toList() else nids
        for (nid in targets) {
            val id = map.remove(nid)
            // 只有还在系统队列里的才需要 manager.remove；已 finish 的 id 为 null，
            // 但它的 .keep / 记账同样必须清。
            if (id != null) runCatching { manager.remove(id) }
            runCatching { tmpFile(ctx, nid).delete() }
            runCatching { segFile(ctx, nid).delete() }
            // 取消是「不要了」，前缀也得删；否则下次投递会莫名其妙从中间续。
            runCatching { keepFile(ctx, nid).delete() }
            p.remove("$KEY_DEST:$nid")
            p.remove("$KEY_OFF:$nid")
            p.remove("$KEY_EXPECT:$nid")
        }
        p.apply()
        saveMap(ctx, map)
        DiagLog.write(ctx, "[dm] 取消 ${targets.size} 个", false)
    }

    /**
     * 暂停：把系统那份里**已经下到的字节拷成前缀**，再停系统任务。
     *
     * 为什么必须拷出来：`manager.remove()` 会把系统那份一起删掉 —— 2026-12-12
     * K80 实测，暂停后 `kunjing-dl` 目录直接空掉，73 MB 白下、界面从 11% 掉回 0%。
     * 而系统没有「暂停但保留文件」的 API，能留住字节的只有我们自己手里这份。
     *
     * 拷贝在 [io] 上做（单个文件最大 568 MB，主线程会 ANR），调用方等 Future 回来
     * 再认为「暂停完成」；`enqueue` 在拿到前缀前不会重投同一个 nid。
     *
     * @return `{nid: 保留字节数}`，Dart 用它把界面停在真实进度上。
     */
    fun pause(ctx: Context, nids: List<String>): Map<String, Any> {
        val manager = dm(ctx) ?: return emptyMap()
        val map = loadMap(ctx)
        val p = prefs(ctx).edit()
        val kept = mutableMapOf<String, Any>()
        var total = 0L
        for (nid in nids) {
            val id = map.remove(nid) ?: continue
            // 以系统报的已下字节为准，不看文件长度：部分 ROM 会预分配整文件大小。
            val done = rowOf(manager, id)?.done ?: 0L
            val src = tmpFile(ctx, nid)
            val keep = keepFile(ctx, nid)
            val n = if (done > 0) {
                runCatching { copyPrefix(src, keep, done) }.getOrDefault(0L)
            } else {
                0L
            }
            // 拷完再 remove。顺序反了就是「两边都没了」。
            runCatching { manager.remove(id) }
            runCatching { if (src.exists()) src.delete() }
            runCatching { if (segFile(ctx, nid).exists()) segFile(ctx, nid).delete() }
            if (n > 0) {
                p.putLong("$KEY_OFF:$nid", n)
                kept[nid] = n
                total += n
            } else {
                runCatching { if (keep.exists()) keep.delete() }
                p.remove("$KEY_OFF:$nid")
            }
        }
        p.apply()
        saveMap(ctx, map)
        DiagLog.write(ctx, "[dm] 暂停 ${nids.size} 个、保留 $total 字节", false)
        return kept
    }

    /**
     * [pause] 的异步入口：拷贝可能上千毫秒，不能占主线程（会 ANR）。
     * 回调仍在 [io] 线程，调用方负责切回主线程。
     */
    fun pauseAsync(ctx: Context, nids: List<String>, onResult: (Map<String, Any>) -> Unit) {
        io.execute {
            val kept = runCatching { pause(ctx, nids) }.getOrElse { emptyMap() }
            onResult(kept)
        }
    }

    /**
     * 把保留的前缀 `*.keep` 交给 Dart（搬到它指定的路径），并清掉续传记账。
     *
     * 为什么要移交、而不是让 DM 自己带着 `Range` 续：**`DownloadManager` 不接受
     * 自定义 `Range` 头**（2026-12-12 K16 实测：`续传投递 off=…` 打了，但 `*.seg`
     * 从未生成，最终仍是整文件重下、拼接分支一次没进）。Dart 的 `HttpClient`
     * 那条路是**真的**按 `Range` 续的（单文件包一直在用），所以把前缀交给它。
     *
     * 路径由 nid 的 MD5 决定，这套命名规则不该让 Dart 复制一份，所以在这里搬。
     */
    fun takePrefix(ctx: Context, items: Map<String, String>): Int {
        var n = 0
        for ((nid, dest) in items) {
            val keep = keepFile(ctx, nid)
            if (!keep.exists() || keep.length() <= 0) continue
            val out = File(dest)
            out.parentFile?.mkdirs()
            runCatching {
                if (out.exists()) out.delete()
                if (!keep.renameTo(out)) {
                    keep.inputStream().use { i ->
                        out.outputStream().use { o -> i.copyTo(o) }
                    }
                    keep.delete()
                }
                prefs(ctx).edit().remove("$KEY_OFF:$nid").remove("$KEY_EXPECT:$nid").apply()
                n++
            }
        }
        if (n > 0) DiagLog.write(ctx, "[dm] 前缀移交 $n 个给 Dart 续传", false)
        return n
    }

    /** 当前所有「已暂停但保留着前缀」的 nid → 字节数。Dart 续传时用它接上进度。 */
    fun offsets(ctx: Context): Map<String, Any> {
        val all = prefs(ctx).all
        val out = mutableMapOf<String, Any>()
        for ((k, v) in all) {
            if (!k.startsWith("$KEY_OFF:")) continue
            val nid = k.removePrefix("$KEY_OFF:")
            val n = (v as? Long) ?: continue
            if (n > 0 && keepFile(ctx, nid).exists()) out[nid] = n
        }
        return out
    }

    /**
     * 拉一次真值。
     *
     * 对应 Dart 的 `bgState`。**必须包含系统里所有还在跑 / 已完成待搬的任务**：
     * Dart 回前台时靠它把「后台早已下完」补上，否则任务会永远停在 downloading。
     *
     * 报 `done` 的唯一条件是 **dest 已经就绪**（存在且非空）。系统侧状态是
     * `STATUS_SUCCESSFUL` 但还没搬过来的，报 `running` 并异步触发 [finish]，
     * 搬完由 [finish] 推终态 —— 那条事件才是 Dart 校验的起点。
     */
    fun snapshot(ctx: Context, onEvent: (Map<String, Any>) -> Unit): Map<String, Any> {
        val manager = dm(ctx) ?: return mapOf("nativeTasks" to emptyList<Any>())
        val map = loadMap(ctx)
        if (map.isEmpty()) return mapOf("nativeTasks" to emptyList<Any>())

        val tasks = mutableListOf<Map<String, Any>>()
        val seen = mutableSetOf<Long>()
        // 本轮要清账的 nid。查询结束后逐条走 [removeFromMap]（持锁），
        // 不再在本函数末尾拿开局副本整体 `saveMap` —— 那会把并发 [finish]
        // 刚摘掉的条目写回来（12-14「任务消失」刷屏的根因之一）。
        val cleared = mutableListOf<String>()
        runCatching {
            manager.query(DownloadManager.Query().setFilterById(*map.values.toLongArray()))
                .use { c ->
                    while (c != null && c.moveToNext()) {
                        val id = c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_ID))
                        val nid = map.entries.firstOrNull { it.value == id }?.key ?: continue
                        seen.add(id)
                        val done = c.getLong(
                            c.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)
                        )
                        val total =
                            c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
                        val status = c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
                        val reason = c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON))

                        when (status) {
                            DownloadManager.STATUS_SUCCESSFUL -> {
                                val dest = destOf(ctx, nid)?.let { File(it) }
                                val ready = dest != null && dest.exists() && dest.length() > 0
                                if (ready) {
                                    // 上一轮已经搬好了（进程在收尾那几毫秒被杀），只差清账。
                                    tasks.add(
                                        mapOf(
                                            "id" to nid, "done" to dest.length(),
                                            "total" to dest.length(),
                                            "state" to "done", "error" to "",
                                        )
                                    )
                                    runCatching { manager.remove(id) }
                                    map.remove(nid)
                                    cleared.add(nid)
                                    prefs(ctx).edit().remove("$KEY_DEST:$nid").apply()
                                } else {
                                    // 关键：别报 done。dest 还不存在，Dart 一 stat 就会判失败。
                                    tasks.add(
                                        mapOf(
                                            "id" to nid, "done" to done, "total" to total,
                                            "state" to "running", "error" to "",
                                        )
                                    )
                                    finish(ctx, manager, id, nid, onEvent)
                                }
                            }
                            DownloadManager.STATUS_FAILED -> {
                                tasks.add(
                                    mapOf(
                                        "id" to nid, "done" to done, "total" to total,
                                        "state" to "failed", "error" to reasonCode(reason),
                                    )
                                )
                                runCatching { manager.remove(id) }
                                map.remove(nid)
                                cleared.add(nid)
                                prefs(ctx).edit().remove("$KEY_DEST:$nid").apply()
                            }
                            // PENDING / RUNNING / PAUSED（等网或等重试）对 Dart 都是「还在跑」。
                            // 断网一小时期间就是 PAUSED，绝不能被误报成失败。
                            else -> tasks.add(
                                mapOf(
                                    "id" to nid, "done" to done, "total" to total,
                                    "state" to "running", "error" to "",
                                )
                            )
                        }
                    }
                }
            for (nid in cleared) removeFromMap(ctx, nid)
        }.onFailure {
            DiagLog.write(ctx, "[dm] snapshot 查询失败：$it", false)
            return mapOf("nativeTasks" to tasks)
        }

        // 幽灵：映射里还在、系统里查不到（用户清了下载 / ROM 清了数据）。
        // 不报出来 Dart 就会一直等一个永远不会来的事件，界面卡在某个百分比不动。
        // 先收集再删，别在遍历 map 的同时改它。
        val ghosts = map.filter { it.value !in seen }.keys.toList()
        for (nid in ghosts) {
            // 正在搬运的不算幽灵：`finish` 已经把系统条目 remove 掉了，查询自然
            // 查不到，这期间删 tmp 就是把人家正拷着的那份删掉（154 MB 白下）。
            if ((map[nid] ?: -1L) in moving) continue
            runCatching { tmpFile(ctx, nid).delete() }
            prefs(ctx).edit().remove("$KEY_DEST:$nid").apply()
            map.remove(nid)
            removeFromMap(ctx, nid)
            tasks.add(
                mapOf(
                    "id" to nid, "done" to 0, "total" to 0,
                    "state" to "failed", "error" to "dm_lost",
                )
            )
        }

        // 冷启动对账的唯一证据链：报了几条、其中几条是「下完待搬」。
        DiagLog.write(
            ctx,
            "[dm] snapshot 映射 ${map.size + ghosts.size} 个 → 报 ${tasks.size} 条" +
                if (ghosts.isEmpty()) "" else "（幽灵 ${ghosts.size}）",
            false,
        )
        return mapOf("nativeTasks" to tasks)
    }

    /** 广播入口：某个 downloadId 结束了。 */
    fun onComplete(ctx: Context, downloadId: Long, onEvent: (Map<String, Any>) -> Unit) {
        val manager = dm(ctx) ?: return
        val map = loadMap(ctx)
        val nid = map.entries.firstOrNull { it.value == downloadId }?.key ?: return
        DiagLog.write(ctx, "[dm] 广播完成 id=$downloadId nid=$nid", false)
        finish(ctx, manager, downloadId, nid, onEvent)
    }

    /**
     * 把系统临时文件搬到 Dart 指定的目标路径，然后推终态事件。
     *
     * 三个要点：
     *   * 先写 `dest.dmpart` 再 rename —— 进程在 copy 中途被杀时，目标目录里
     *     不会出现一个「大小看着对、内容其实半截」的文件（那会让下一轮扫描
     *     因为「长度恰好等于清单」而误判成已完成）；
     *   * 只有 copy 成功后才 `manager.remove` —— remove 会把系统侧那份一起删掉；
     *   * 最大单文件 568 MB，整个动作放后台线程，主线程 copy 会 ANR。
     */
    private fun finish(
        ctx: Context,
        manager: DownloadManager,
        downloadId: Long,
        nid: String,
        onEvent: (Map<String, Any>) -> Unit,
    ) {
        if (!moving.add(downloadId)) return
        // **暂停 / 取消之后到达的完成广播必须直接丢弃。**
        // 2026-12-12 实测：暂停那一刻恰好有个文件下完，广播晚到 45 ms，
        // 这条 finish 找不到 tmp（已被 pause 删），走进「按 id 再找一次」的分支，
        // 抛出「临时文件不存在」，然后 catch 把刚拷好的 `.keep` 当残片删掉 ——
        // 154 MB 前缀当场消失，暂停白按。
        // 判据：还在 `nid → downloadId` 映射里的才是「下完待搬」，否则归 pause/cancel 管。
        if (!loadMap(ctx).containsKey(nid)) {
            moving.remove(downloadId)
            return
        }
        val destPath = destOf(ctx, nid)
        DiagLog.write(
            ctx,
            "[dm] finish 入口 $nid id=$downloadId status=${rowOf(manager, downloadId)?.status} " +
                "tmp=${tmpFile(ctx, nid).exists()} seg=${segFile(ctx, nid).exists()} " +
                "keep=${keepFile(ctx, nid).exists()}",
            false,
        )
        if (destPath == null) {
            moving.remove(downloadId)
            onEvent(
                mapOf(
                    "id" to nid, "done" to 0, "total" to 0,
                    "state" to "failed", "error" to "dm_no_dest",
                ),
            )
            return
        }
        val tmp = tmpFile(ctx, nid)
        val dest = File(destPath)
        val part = File(destPath + PART_SUFFIX)

        val seg = segFile(ctx, nid)
        val keep = keepFile(ctx, nid)

        io.execute {
            // **守卫必须在执行时刻再判一次**：上面那次是在主线程判的，
            // 而 `pause` 的「删映射」是在 io 线程里做的 —— 广播先到、pause 后跑，
            // 主线程那次判据就是过期的（2026-12-12 实测：暂停后 40 ms 仍判了一次失败，
            // 把 205 MB 前缀删了）。
            if (!loadMap(ctx).containsKey(nid)) {
                moving.remove(downloadId)
                return@execute
            }
            // 以清单体积为准（见 `enqueue` 里 KEY_EXPECT 的注释）；没有清单才退回系统值。
            val expectPref = prefs(ctx).getLong("$KEY_EXPECT:$nid", 0L)
            val expect = if (expectPref > 0) {
                expectPref
            } else {
                rowOf(manager, downloadId)?.total ?: -1L
            }
            try {
                if (seg.exists()) {
                    // 续传段：先与前缀拼成整文件，再走下面的搬运。
                    // 服务端若无视 Range 回了 200 全量，这里拼出来会超出 expect，
                    // 由下面的长度校验挡掉（宁可从 0 重下，也不交付坏文件）。
                    val payload = if (keep.exists() && keep.length() > 0) {
                        // **必须 append 追加**：`keep.outputStream()` 是写模式，
                        // 会先把前缀截成 0 再写，拼出来只剩后半段 —— 大小刚好对不上
                        // 清单，然后被长度校验判成坏文件，白下一次。
                        java.io.FileOutputStream(keep, true).use { out ->
                            seg.inputStream().use { input -> input.copyTo(out) }
                        }
                        runCatching { seg.delete() }
                        keep
                    } else {
                        seg
                    }
                    runCatching { manager.remove(downloadId) }
                    dest.parentFile?.mkdirs()
                    if (part.exists()) part.delete()
                    payload.inputStream().use { input ->
                        part.outputStream().use { output -> input.copyTo(output) }
                    }
                    runCatching { payload.delete() }
                    DiagLog.write(
                        ctx,
                        "[dm] 拼接续传段 $nid → ${part.length()}/$expect",
                        false,
                    )
                } else if (!tmp.exists()) {
                    // 系统可能已把文件移到它自己的目录（部分 ROM 行为），按 id 再找一次。
                    val uri = manager.getUriForDownloadedFile(downloadId)
                        ?: throw IllegalStateException("临时文件不存在")
                    dest.parentFile?.mkdirs()
                    if (part.exists()) part.delete()
                    ctx.contentResolver.openInputStream(uri)?.use { input ->
                        part.outputStream().use { output -> input.copyTo(output) }
                    } ?: throw IllegalStateException("无法打开系统下载文件")
                    runCatching { manager.remove(downloadId) }
                } else {
                    dest.parentFile?.mkdirs()
                    if (part.exists()) part.delete()
                    tmp.inputStream().use { input ->
                        part.outputStream().use { output -> input.copyTo(output) }
                    }
                    // copy 成功才删系统那份；顺序反了就是「两边都没了」。
                    runCatching { manager.remove(downloadId) }
                    runCatching { tmp.delete() }
                }

                if (part.length() <= 0) throw IllegalStateException("搬运得到 0 字节")
                if (expect > 0 && part.length() != expect) {
                    throw IllegalStateException("搬运长度不符 ${part.length()}/$expect")
                }

                if (dest.exists()) dest.delete()
                if (!part.renameTo(dest)) {
                    part.inputStream().use { input ->
                        dest.outputStream().use { output -> input.copyTo(output) }
                    }
                    part.delete()
                }

                // 原子摘除。**不再 `loadMap` + `saveMap` 两步走**：
                // 两步之间 `enqueue` 可能刚写进新任务，旧副本会把它们抹掉。
                removeFromMap(ctx, nid)
                moveFail.remove(downloadId)
                prefs(ctx).edit()
                    .remove("$KEY_DEST:$nid")
                    .remove("$KEY_OFF:$nid")
                    .remove("$KEY_EXPECT:$nid")
                    .apply()
                DiagLog.write(ctx, "[dm] 完成搬运 $nid → $destPath", false)
                onEvent(
                    mapOf(
                        "id" to nid, "done" to dest.length(), "total" to dest.length(),
                        "state" to "done", "error" to "",
                    ),
                )
            } catch (e: Exception) {
                runCatching { if (part.exists()) part.delete() }
                // 续传失败一律丢掉前缀：留着它下一轮还会拼出同样的长度，
                // 变成「永远差几字节」的死循环。宁可重下，也不能卡住。
                runCatching { if (seg.exists()) seg.delete() }
                runCatching { if (keep.exists()) keep.delete() }
                runCatching { if (tmp.exists()) tmp.delete() }
                prefs(ctx).edit().remove("$KEY_OFF:$nid").remove("$KEY_EXPECT:$nid").apply()
                DiagLog.write(ctx, "[dm] 搬运失败 $nid：$e", false)
                onEvent(
                    mapOf(
                        "id" to nid, "done" to 0, "total" to 0,
                        "state" to "failed", "error" to "dm_move",
                    ),
                )
            } finally {
                moving.remove(downloadId)
            }
        }
    }

    /**
     * `COLUMN_REASON` → Dart 侧错误码。
     *
     * 只翻「用户能听懂、且我们真能分开处理」的几类；其余一律 `dm_<reason>`，
     * 让日志里有原始值可查，界面走通用文案。
     */
    private fun reasonCode(reason: Int): String = when (reason) {
        DownloadManager.ERROR_INSUFFICIENT_SPACE -> "space"
        // 不用 "io"：那个码在 Dart 侧代表「连接中途断了」，会显示成「网络连接中断」。
        // 系统侧的写盘失败与网络无关，混进去只会误导用户。
        DownloadManager.ERROR_FILE_ALREADY_EXISTS,
        DownloadManager.ERROR_FILE_ERROR -> "dm_file"
        DownloadManager.ERROR_HTTP_DATA_ERROR,
        DownloadManager.ERROR_UNHANDLED_HTTP_CODE -> "http"
        DownloadManager.ERROR_TOO_MANY_REDIRECTS -> "redirect"
        DownloadManager.ERROR_CANNOT_RESUME -> "dm_cannot_resume"
        else -> "dm_$reason"
    }

    /** 目标路径要落盘：`snapshot` 与广播都拿不到 Dart 的 dest 参数。 */
    fun rememberDest(ctx: Context, nid: String, dest: String) {
        prefs(ctx).edit().putString("$KEY_DEST:$nid", dest).apply()
    }

    // ------------------------------------------------------------------
    // 进度推送
    //
    // `DownloadManager` **只在完成时发一条广播**，中间没有任何进度回调。
    // 不补这个轮询，界面会从 0% 一直停到 100% 才跳一下 —— 用户看到的就是
    // 「点了没反应」。iOS 那边不用补，`didWriteData` 本来就一直在报。
    //
    // 只在 `done` 真的涨了才推，语义与 iOS 的 `didWriteData` 对齐：
    // Dart 的停滞看门狗靠「有没有事件」判断系统是否还活着，空推会把它喂傻。
    // ------------------------------------------------------------------

    private val main = Handler(Looper.getMainLooper())
    private var ticker: Runnable? = null
    private val lastPushed = mutableMapOf<String, Long>()

    /** 每个 nid 连续「查不到」的次数。见 [ensureTicker] 里的消失判定。 */
    private val missing = mutableMapOf<String, Int>()

    /**
     * 每个 downloadId「系统说下完了、搬运却失败」的次数。
     *
     * ticker 兜底搬运不能变成每秒重试：坏掉的 tmp 会一直失败，1 秒一条
     * 「搬运失败」事件刷给 Dart，比卡住更难查。超过 [MOVE_FAIL_LIMIT] 次就
     * 清账并把任务交回 Dart 重排（重新投递会走完整下载，能自愈）。
     */
    private val moveFail = mutableMapOf<Long, Int>()
    private const val MOVE_FAIL_LIMIT = 3

    fun ensureTicker(ctx: Context, onEvent: (Map<String, Any>) -> Unit) {
        if (ticker != null) return
        val app = ctx.applicationContext
        val r = object : Runnable {
            override fun run() {
                val manager = dm(app)
                val map = loadMap(app)
                if (manager == null || map.isEmpty()) {
                    ticker = null
                    lastPushed.clear()
                    missing.clear()
                    return
                }
                val seen = mutableSetOf<Long>()
                runCatching {
                    manager.query(DownloadManager.Query().setFilterById(*map.values.toLongArray()))
                        .use { c ->
                            while (c != null && c.moveToNext()) {
                                val id = c.getLong(
                                    c.getColumnIndexOrThrow(DownloadManager.COLUMN_ID)
                                )
                                seen.add(id)
                                val nid = map.entries.firstOrNull { it.value == id }?.key
                                    ?: continue
                                val status = c.getInt(
                                    c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)
                                )
                                // **完成状态必须由 ticker 自己兜底搬运。**
                                // 2026-12-14 实测（K80 · TTS 430 MB）：完成广播
                                // `onComplete` 在后台被 ROM/Doze 吞掉，`snapshot` 又
                                // 只在冷启动 / 回前台调一次，而 Dart 侧「进度停滞→主动
                                // 对账」的前提是**进度还没满格** —— 一旦按事件口径满格，
                                // 它就再也不会要快照了。三者叠加 →
                                // `onnx/vector_estimator.onnx.xz`（227 MB，清单 52.8%）
                                // 永远躺在系统目录里搬不出来，界面卡在「校验中」。
                                // 原来这里对 SUCCESSFUL 直接 `continue`，正好漏了这一格。
                                if (status == DownloadManager.STATUS_SUCCESSFUL) {
                                    // 正在搬（copy 227 MB 要几秒）就跳过，别重复触发，
                                    // 也别把它算进「搬运失败」次数。
                                    if (id in moving) continue
                                    val fails = (moveFail[id] ?: 0)
                                    if (fails >= MOVE_FAIL_LIMIT) {
                                        // 连续失败：清账、把系统条目删掉，
                                        // 让 Dart 收到 failed 后重新排一轮完整下载。
                                        moveFail.remove(id)
                                        lastPushed.remove(nid)
                                        runCatching { manager.remove(id) }
                                        runCatching { tmpFile(app, nid).delete() }
                                        runCatching { segFile(app, nid).delete() }
                                        prefs(app).edit()
                                            .remove("$KEY_DEST:$nid")
                                            .remove("$KEY_OFF:$nid")
                                            .remove("$KEY_EXPECT:$nid")
                                            .apply()
                                        removeFromMap(app, nid)
                                        DiagLog.write(
                                            app,
                                            "[dm] 放弃搬运 $nid（连续 $fails 次失败）",
                                            false,
                                        )
                                        onEvent(
                                            mapOf(
                                                "id" to nid, "done" to 0, "total" to 0,
                                                "state" to "failed", "error" to "dm_move",
                                            ),
                                        )
                                    } else {
                                        moveFail[id] = fails + 1
                                        DiagLog.write(
                                            app,
                                            "[dm] ticker 兜底搬运 $nid（第 ${fails + 1} 次）",
                                            false,
                                        )
                                        finish(app, manager, id, nid, onEvent)
                                    }
                                    continue
                                }
                                if (status == DownloadManager.STATUS_FAILED) continue
                                val done = c.getLong(
                                    c.getColumnIndexOrThrow(
                                        DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR
                                    )
                                )
                                if (done <= (lastPushed[nid] ?: -1L)) continue
                                lastPushed[nid] = done
                                onEvent(
                                    mapOf(
                                        "id" to nid, "done" to done,
                                        "total" to c.getLong(
                                            c.getColumnIndexOrThrow(
                                                DownloadManager.COLUMN_TOTAL_SIZE_BYTES
                                            )
                                        ),
                                        "state" to "running", "error" to "",
                                    ),
                                )
                            }
                        }
                }
                // **任务在系统里消失要当场报，不能等冷启动。**
                // 2026-12-12 实测：`pm clear com.android.providers.downloads` 之后
                // 我们的映射还在、系统里一条都没有，界面就永远停在 12%、
                // 按钮还是「暂停」—— 用户看到的就是「卡住」。原来只有 snapshot
                // 做幽灵检测，而 snapshot 只在冷启动 / 回前台调一次。
                // 连查 5 次（约 5 秒）都没有才判，避免刚投递 / 正在搬运那一瞬间误伤。
                for (nid in map.keys.toList()) {
                    val did = map[nid] ?: continue
                    if (did in seen) {
                        missing.remove(nid)
                        continue
                    }
                    // **正在搬运的不算「消失」**：`finish` 一开始就把系统条目
                    // `manager.remove` 掉了，这期间查询必然查不到它。放在这里
                    // 判死会去删 tmp —— 而 tmp 正是 `finish` 正在拷的那一份
                    // （12-12 实测：暂停后 40 ms 仍判了一次失败，205 MB 前缀当场没了）。
                    if (did in moving) {
                        missing.remove(nid)
                        continue
                    }
                    val n = (missing[nid] ?: 0) + 1
                    missing[nid] = n
                    // 5 秒宽限（原 3 秒）：一次搬运 + 一次查询就可能占满 3 个 tick，
                    // 太紧会把「正在收尾」误判成幽灵。宽限只延后判死，不放过真幽灵。
                    if (n < 5) continue
                    missing.remove(nid)
                    lastPushed.remove(nid)
                    map.remove(nid)
                    runCatching { tmpFile(app, nid).delete() }
                    runCatching { segFile(app, nid).delete() }
                    runCatching { keepFile(app, nid).delete() }
                    prefs(app).edit()
                        .remove("$KEY_DEST:$nid")
                        .remove("$KEY_OFF:$nid")
                        .remove("$KEY_EXPECT:$nid")
                        .apply()
                    // 持锁原子摘除；原来只在「表全空」时 `saveMap`，删了等于没删，
                    // 下一个 tick 又把它从旧副本里读回来，于是每 3 秒报一次「任务消失」。
                    removeFromMap(app, nid)
                    DiagLog.write(app, "[dm] 任务消失 $nid（连续 $n 次查不到）", false)
                    onEvent(
                        mapOf(
                            "id" to nid, "done" to 0, "total" to 0,
                            "state" to "failed", "error" to "dm_lost",
                        ),
                    )
                }
                // `this` 就是本 Runnable：`val r = object : Runnable` 的初始化器里
                // 看不到 `r` 自己（Kotlin 不允许自引用），写 `r` 会编译不过。
                ticker = this
                main.postDelayed(this, 1000)
            }
        }
        ticker = r
        main.postDelayed(r, 1000)
    }

    /** 引擎销毁 / App 退后台时停掉，别每秒醒一次白白耗电。 */
    fun stopTicker() {
        ticker?.let { main.removeCallbacks(it) }
        ticker = null
        lastPushed.clear()
        missing.clear()
        moveFail.clear()
    }
}
