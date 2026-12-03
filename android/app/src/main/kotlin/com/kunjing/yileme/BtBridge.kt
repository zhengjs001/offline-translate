package com.kunjing.yileme

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 蓝牙状态桥（二期 W10）。
 *
 * 为什么自己写而不是引插件：本项目要的是「经典蓝牙」的连接状态与电量，
 * `flutter_blue_plus` 只覆盖 BLE，`flutter_bluetooth_serial` 早已停更且不带电量。
 * 需要的三个系统能力（广播、profile 代理、设置页跳转）都是十几行原生代码，
 * 引一个长期没人维护的插件反而更贵。
 *
 * 三条 Android 硬限制，直接决定了能做什么：
 * 1. Android 12+ 读设备名 / 地址 / 连接态都要 `BLUETOOTH_CONNECT` 运行时权限，
 *    没授权时 `getName()` 会直接抛 SecurityException（不是返回 null）。
 * 2. 已连接设备没有同步 API：`getConnectedDevices` 挂在 profile 代理上，必须
 *    异步等 `onServiceConnected`。所以这里「先回缓存、再异步补一次」。
 * 3. A2DP / HEADSET 的 `connect()` 是 @hide，App 无法主动重连。要重连只能靠
 *    系统或引导用户去设置页 —— 这也是 W10 不做「强制重连」的原因。
 *
 * 电量走两条路，缺一不可：
 * 1. 广播 `ACTION_BATTERY_LEVEL_CHANGED`（@hide 常量，但字符串广播对 App 可用），
 *    负责「运行中的变化」。它不是所有耳机都会发：取决于固件有没有 HFP 的
 *    AT+IPHONEACCEV。
 * 2. 主动读 `BluetoothDevice.getBatteryLevel()`（反射，见 [readBatteryLevel]），
 *    负责「启动时已经连着」——广播只报变化，不会补发，只靠它永远等不到第一次。
 *
 * 两条都拿不到才一直是 -1，UI 据此隐藏电量条，不猜。
 */
class BtBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {

    companion object {
        private const val CHANNEL = "yileme/bt"

        /** @hide 常量，但广播字符串本身对所有 App 可见。 */
        private const val ACTION_BATTERY =
            "android.bluetooth.device.action.BATTERY_LEVEL_CHANGED"
        private const val EXTRA_BATTERY =
            "android.bluetooth.device.extra.BATTERY_LEVEL"

        const val PERM_REQUEST = 0x0B7

        /** 一轮 profile 查询的兜底上限。代理正常几十毫秒就回，1.5s 已经非常宽。 */
        private const val QUERY_TIMEOUT_MS = 1500L

        /**
         * 连上设备后补读电量的延迟。
         *
         * HFP 建链比 A2DP 慢：ACL 刚连上那一刻，系统里往往还没有电量，直接读
         * 只能拿到 -1。隔两秒 HFP 的 AT 交互走完，系统缓存里就有了。
         */
        private const val BATTERY_RETRY_MS = 2000L
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    /**
     * 已连接设备缓存。广播更新它，[statusNow] 直接读 ——
     * 没有它的话，每次查状态都要等 profile 代理回调，首页卡片会先闪一下「未连接」。
     */
    private var devName: String? = null
    private var devMac: String? = null
    private var battery: Int = -1

    private var receiver: BroadcastReceiver? = null

    fun attach() {
        channel.setMethodCallHandler(this)
        registerReceiver()
        // 冷启动时系统不会补发 ACL_CONNECTED（那是连接那一刻才发的），
        // 所以进来先异步补一次，否则「已连着耳机启动 App」会显示未连接。
        refreshConnectedDevices()
    }

    fun detach() {
        channel.setMethodCallHandler(null)
        receiver?.let { runCatching { activity.unregisterReceiver(it) } }
        receiver = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> {
                result.success(statusNow())
                // 缓存可能是空的（刚启动 / 广播被 ROM 吞了）：补一次，回来再推事件。
                refreshConnectedDevices()
            }
            "openSettings" -> {
                val ok = runCatching {
                    activity.startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
                }.isSuccess
                result.success(ok)
            }
            "audioOut" -> {
                // 有线 / USB-C 耳机不在蓝牙体系里，只看 BtService.connected 会把
                // 「戴着耳机」判成「外放」，自动播报就被关掉了。
                result.success(externalAudioOut())
            }
            "requestPerms" -> {
                requestConnectPermission()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != PERM_REQUEST) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        // 授权结果无论成败都推一次状态：Dart 侧据此决定是「显示设备」还是
        // 「提示去授权」，不用自己轮询。
        pushState(granted)
        if (granted) refreshConnectedDevices()
    }

    // ---------------------------------------------------------------- 状态

    private fun adapter(): BluetoothAdapter? =
        (activity.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    /** 12+ 没拿到 BLUETOOTH_CONNECT 时，读名字 / 地址 / 连接态都会抛。 */
    private fun canConnect(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            activity.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * 当前是否有外接音频输出（有线耳机 / USB 耳机 / 蓝牙耳机 / 助听器）。
     *
     * 为什么不复用 [statusNow] 的 connected：那一路只管经典蓝牙，有线耳机、
     * USB-C 耳机根本不出现在 BluetoothAdapter 里。自动播报要靠这个判断「用户
     * 戴了耳机」，用蓝牙状态代替就会让有线用户永远拿不到播报。
     *
     * 只读当前路由，不改任何会话状态 —— 播报前问一次是安全的。
     */
    private fun externalAudioOut(): Boolean {
        val am = activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return false
        val kinds = setOf(
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_HEARING_AID,
        )
        return runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type in kinds }
            } else {
                @Suppress("DEPRECATION")
                am.isWiredHeadsetOn || am.isBluetoothA2dpOn || am.isBluetoothScoOn
            }
        }.getOrDefault(false)
    }

    private fun statusNow(): Map<String, Any?> {
        val a = adapter()
        val map = mutableMapOf<String, Any?>(
            "supported" to (a != null),
            "enabled" to (a?.isEnabled == true),
            "permission" to canConnect(),
            "connected" to false,
            "name" to null,
            "mac" to null,
            "battery" to battery,
        )
        if (a == null || !canConnect()) return map
        val safe = runCatching {
            map["name"] = a.name
            map["mac"] = a.address
            if (!devMac.isNullOrEmpty()) {
                map["connected"] = true
                map["name"] = devName ?: a.name
                map["mac"] = devMac
            }
        }
        if (safe.isFailure) map["permission"] = false
        return map
    }

    private fun pushState(permission: Boolean? = null) {
        val map = statusNow().toMutableMap()
        if (permission != null) map["permission"] = permission
        main.post { channel.invokeMethod("state", map) }
    }

    // ---------------------------------------------------------------- 已连接设备

    private var pendingQueries = 0
    private var queried: BluetoothDevice? = null

    /**
     * 这一轮有没有 profile 真的回了「列表」（哪怕列表是空的）。
     *
     * 必须区分「没连设备」和「没查成」：代理回调的 `connectedDevices` 抛异常
     * （无权限 / binder 已死）时返回 null，如果和「列表为空」一样处理，
     * 一次抖动就会把首页的已连接卡片清成「添加设备」。
     */
    private var answered = false

    /** 查询序号。超时兜底和迟到的代理回调靠它判先后，避免旧结果覆盖新结果。 */
    private var querySeq = 0

    /**
     * 并发查 A2DP 与 HEADSET 两个代理，谁先给出设备就用谁。
     *
     * 只查一个不够：音乐耳机通常两个 profile 都在，但通话耳机可能只有 HEADSET；
     * 眼镜类产品有的只暴露 A2DP。查两个的代价只是多一次 binder 往返。
     */
    private fun refreshConnectedDevices() {
        val a = adapter() ?: return
        if (!canConnect()) return
        val seq = ++querySeq
        pendingQueries = 2
        queried = null
        answered = false
        for (profile in intArrayOf(BluetoothProfile.A2DP, BluetoothProfile.HEADSET)) {
            val ok = runCatching {
                a.getProfileProxy(activity, object : BluetoothProfile.ServiceListener {
                    override fun onServiceConnected(p: Int, proxy: BluetoothProfile?) {
                        if (p != profile) return
                        val list = runCatching { proxy?.connectedDevices }.getOrNull()
                        if (list != null) {
                            answered = true
                            if (list.isNotEmpty()) queried = list.first()
                        }
                        runCatching { a.closeProfileProxy(p, proxy) }
                        finishQuery()
                    }

                    override fun onServiceDisconnected(p: Int) {
                        // 代理断了说明蓝牙可能被关了：当成这次查询结束，
                        // 状态由 ACTION_STATE_CHANGED 广播再推一次。
                        if (p == profile) finishQuery()
                    }
                }, profile)
            }.isSuccess
            if (!ok) pendingQueries--
        }
        if (pendingQueries <= 0) {
            applyDevice(queried)
            return
        }
        // 代理回调不是必达的：Activity 在后台、ROM 延迟 binder、蓝牙栈正忙时，
        // onServiceConnected 可能一直不来，pendingQueries 就永远不归零 ——
        // 之后每次查询都被开头那句「还没查完」挡掉，状态等于冻死。
        // 给个上限，到点就用已经拿到的部分收尾（没答案就不动缓存）。
        main.postDelayed({
            if (seq == querySeq && pendingQueries > 0) {
                pendingQueries = 0
                applyDevice(queried)
            }
        }, QUERY_TIMEOUT_MS)
    }

    private fun finishQuery() {
        // 同一个 profile 可能先 onServiceConnected 再 onServiceDisconnected，
        // 计数不能减成负数，否则下一次查询直接当「全查完了」。
        if (pendingQueries <= 0) return
        pendingQueries--
        if (pendingQueries > 0) return
        applyDevice(queried)
    }

    private fun applyDevice(dev: BluetoothDevice?) {
        if (dev == null) {
            // 「查到空」才清。answered=false 表示这轮压根没拿到答案（回调超时 /
            // 代理失败），此时保持原状 —— 宁可晚一拍断开，也不要误清。
            if (answered && devMac != null) clearDevice()
            return
        }
        val mac = runCatching { dev.address }.getOrNull()
        val name = runCatching { dev.alias ?: dev.name }.getOrNull()
        if (mac.isNullOrEmpty()) return
        val changed = mac != devMac
        devMac = mac
        devName = name
        // 换设备了，上一台的电量不能沿用。
        if (changed) battery = -1
        if (battery < 0) {
            val lv = readBatteryLevel(dev)
            if (lv in 0..100) battery = lv
        }
        pushState()
        // 还是读不到：多半是 HFP 还没建好。隔两秒再补一次，期间设备没换才认。
        if (battery < 0) {
            main.postDelayed({
                if (devMac == mac && battery < 0) {
                    val lv = readBatteryLevel(dev)
                    if (lv in 0..100) {
                        battery = lv
                        pushState()
                    }
                }
            }, BATTERY_RETRY_MS)
        }
    }

    /**
     * 主动读一次电量，读不到返回 -1。
     *
     * 为什么必须反射：`BluetoothDevice.getBatteryLevel()` 从 API 30 就有，系统把
     * HFP 上报的电量缓存在适配器里，这正是「设置 → 蓝牙」里那个百分比的来源。
     * 但它标了 `@SystemApi`，SDK 里点不出来。方法内部只校验 `BLUETOOTH_CONNECT`
     * （不是 privileged），所以普通应用反射调用能拿到值。
     *
     * 之前只监听广播，结果就是：App 启动时耳机已经连着 → 那次广播早在 App 注册
     * 接收器之前就发完了 → 首页永远没有电量。
     */
    private fun readBatteryLevel(dev: BluetoothDevice): Int {
        if (!canConnect()) return -1
        return runCatching {
            val m = BluetoothDevice::class.java.getMethod("getBatteryLevel")
            (m.invoke(dev) as? Int) ?: -1
        }.getOrDefault(-1)
    }

    private fun clearDevice() {
        devMac = null
        devName = null
        battery = -1
        pushState()
    }

    // ---------------------------------------------------------------- 广播

    private fun registerReceiver() {
        if (receiver != null) return
        val filter = IntentFilter().apply {
            addAction(BluetoothDevice.ACTION_ACL_CONNECTED)
            addAction(BluetoothDevice.ACTION_ACL_DISCONNECTED)
            addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
            addAction(ACTION_BATTERY)
        }
        val r = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                when (intent?.action) {
                    BluetoothDevice.ACTION_ACL_CONNECTED -> {
                        val dev = deviceOf(intent)
                        if (dev != null) applyDevice(dev)
                    }
                    BluetoothDevice.ACTION_ACL_DISCONNECTED -> {
                        val mac = deviceOf(intent)?.let { runCatching { it.address }.getOrNull() }
                        // 只处理「当前这台」掉了：多设备时别的设备断开不该清空首页卡片。
                        if (mac != null && mac == devMac) clearDevice()
                        // 断开事件之后补一次查询：缓存的 devMac 有可能来自 profile 查询
                        // 而和广播里的 mac 对不上（别名 / 双模设备），只靠 mac 比对会漏清。
                        refreshConnectedDevices()
                    }
                    BluetoothAdapter.ACTION_STATE_CHANGED -> {
                        val state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, -1)
                        if (state == BluetoothAdapter.STATE_OFF) clearDevice() else pushState()
                    }
                    ACTION_BATTERY -> {
                        val mac = deviceOf(intent)?.let { runCatching { it.address }.getOrNull() }
                        val level = intent.getIntExtra(EXTRA_BATTERY, -1)
                        // 有些 ROM 这条广播不带 EXTRA_DEVICE，取不到 mac。此时只要
                        // 手里确实有一台已连接设备就认下 —— App 只展示一台，串台
                        // 的概率极低，比「一直不显示」好。
                        val mine = if (mac != null) mac == devMac else devMac != null
                        if (mine && level in 0..100) {
                            battery = level
                            pushState()
                        }
                    }
                }
            }
        }
        // 必须是 RECEIVER_EXPORTED，这里踩过一个很隐蔽的坑：
        // 这些广播是 `com.android.bluetooth` 进程发的（uid 1002），不是 system(1000)。
        // RECEIVER_NOT_EXPORTED 的语义是「只收本 App 自己发的广播」，AMS 在投递时
        // 按 `callingUid != receiver.uid` 直接跳过 —— 于是 ACL 连接/断开、蓝牙开关、
        // 电量四条广播全部收不到，表现就是「连上耳机不更新、断开不还原、电量永远
        // 没有」。这四条都是系统蓝牙状态，本来就必须跨进程接收。
        val ok = runCatching {
            ContextCompat.registerReceiver(
                activity, r, filter, ContextCompat.RECEIVER_EXPORTED,
            )
        }.isSuccess
        if (ok) receiver = r
    }

    private fun deviceOf(intent: Intent): BluetoothDevice? {
        if (!canConnect()) return null
        return runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
            }
        }.getOrNull()
    }

    // ---------------------------------------------------------------- 权限

    private fun requestConnectPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        if (canConnect()) return
        runCatching {
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
                PERM_REQUEST,
            )
        }
    }
}
