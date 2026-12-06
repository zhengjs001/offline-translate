package com.kunjingai.offlinetranslate.plugin

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * 「宿主 App」相关的小工具。
 *
 * 为什么必须单独抽出来：SDK 打进客户 App 之后，当前 App 不再是译了么。
 * 两处硬编码会把 SDK 变成不可用：
 *   * 通知标题写死「译了么」→ 客户 App 的通知栏挂着我们的牌子；
 *   * 通知点击意图写死 `MainActivity::class.java` → 客户 App 里没有这个类，
 *     点通知直接 `ClassNotFoundException` 崩掉（而且是用户点出来的，必现）。
 *
 * 正确做法只有一条：一切「宿主」信息都从 PackageManager 现场取。
 */
internal object HostApp {

    /**
     * 宿主 App 的显示名（manifest 的 `android:label`）。
     *
     * 取不到（极少见，label 直接引用了不存在的资源）时给中性兜底，不要吐
     * 空字符串 —— 通知标题为空在部分 ROM 上会整条通知不显示。
     */
    fun label(ctx: Context, fallback: String = "离线翻译"): String = try {
        ctx.applicationInfo.loadLabel(ctx.packageManager).toString().trim().ifEmpty { fallback }
    } catch (_: Exception) {
        fallback
    }

    /**
     * 宿主 App 的启动意图（点通知回到客户 App 的主界面）。
     *
     * 拿不到时返回 null，调用方应当**干脆不设 contentIntent**：
     * 点了没反应比崩掉要好，而且纯后台型宿主（车载、机顶盒）本来就没有主界面。
     */
    fun launchIntent(ctx: Context): Intent? = try {
        ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
    } catch (_: Exception) {
        null
    }

    /**
     * 包一层 PendingIntent。`route` 非空时带上「点通知该落到 SDK 的哪一页」，
     * SDK 的 Dart 侧（`DownloadForeground.onOpenRoute`）会取走它。
     */
    fun pendingLaunch(ctx: Context, route: String? = null): PendingIntent? {
        val base = launchIntent(ctx) ?: return null
        val i = Intent(base).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (route != null) putExtra(EXTRA_ROUTE, route)
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        return PendingIntent.getActivity(ctx, 0, i, flags)
    }

    /** 点通知要落到哪一页。与 Dart 侧 `DownloadForeground` 的 key 一致。 */
    const val EXTRA_ROUTE = "route"

    /** 点通知默认回资源页 —— App 内没有任何常驻下载指示，通知是唯一入口。 */
    const val ROUTE_RESOURCES = "resources"
}
