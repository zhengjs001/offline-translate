package com.kunjingai.offlinetranslate.plugin

import android.os.Handler
import android.util.Log
import android.os.Looper
import com.k2fsa.sherpa.onnx.OfflineTts
import com.k2fsa.sherpa.onnx.OfflineTtsConfig
import com.k2fsa.sherpa.onnx.OfflineTtsModelConfig
import com.k2fsa.sherpa.onnx.OfflineTtsVitsModelConfig
import com.k2fsa.sherpa.onnx.VersionInfo
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors

/**
 * MeloTTS 中英 VITS 原生推理桥（替代 MOSS）。
 *
 * 为什么用 sherpa-onnx 而不是自己喂张量：
 * MeloTTS 的中文前端不是「音素拼一拼」那么简单 —— 词典是「字 → 声母/韵母 +
 * 每个音素的声调」，而声调在模型里是**独立一路输入** `tones`（[N, L] int64）。
 * 自己实现时分词、标点、声调对齐任一处错位，模型不会报错，只会吐静音或
 * 含糊的怪音（本地实测：直接喂 x/tones 得到的是 -60 dB 的空白波形）。
 * sherpa-onnx 是这套导出模型的官方运行时，数字/日期/多音字规则也一并内置。
 *
 * 为什么用 `sherpa-onnx-static-link-onnxruntime` 那个 AAR：
 * arm64-v8a 里只有一个 `libsherpa-onnx-jni.so`（ORT 静态链进去），不会和
 * flutter_onnxruntime 的 `libonnxruntime.so` 抢同名文件；换成普通 AAR 会在
 * 打包阶段直接撞 "2 files found with path 'lib/arm64-v8a/libonnxruntime.so'"。
 *
 * 线程模型：`generate` 是同步阻塞调用（一句话几百毫秒到数秒），必须放到
 * 单线程池里跑，且**同一时刻只允许一个** —— sherpa 的 OfflineTts 不是线程安全的，
 * 两句并发会踩同一份内部状态。
 */
class MeloTtsBridge(private val messenger: BinaryMessenger) {
    private companion object {
        const val TAG = "MeloTts"
    }

    // 通道名走 KunjingAiPlugin 的常量：交付面不能出现 yileme 关键字，且 Dart 侧
    // 的 MeloTtsEngine 用的是同一串，分散写死迟早会漏改一处。
    private val channel = MethodChannel(messenger, KunjingAiPlugin.CH_MELO)
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    private var tts: OfflineTts? = null
    private var loadedDir: String? = null

    /** 置位后下一个回调返回 0，sherpa 会中断本次生成。 */
    @Volatile
    private var cancelled = false

    /**
     * 给原生回调读的信号：1 继续、0 停。
     * 单独开方法而不是让回调直接摸 [cancelled]，是因为回调在 sherpa 的原生线程上跑，
     * 语义要明确（见 [TtsStopCallback]）。
     */
    internal fun stopSignal(): Int = if (cancelled) 0 else 1

    fun attach() {
        channel.setMethodCallHandler { call, result -> handle(call, result) }
        // 启动即把版本打进 logcat：jar/so 是手拆进仓库的，没人记得住跑的是哪版，
        // 而自检页要连点七次才进得去。放线程池异步跑，别在主线程 loadLibrary。
        worker.execute {
            val v = sherpaVersion()
            Log.i(
                TAG,
                "sherpa-onnx ${v["version"] ?: "?"} ort=${v["onnxruntime"] ?: "?"} " +
                    "sha=${v["gitSha1"] ?: "?"} err=${v["error"] ?: "-"}",
            )
        }
    }

    fun detach() {
        channel.setMethodCallHandler(null)
        worker.execute { release() }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ensureLoaded" -> {
                val dir = call.argument<String>("dir")
                val threads = (call.argument<Number>("threads") ?: 2).toInt()
                if (dir.isNullOrEmpty()) {
                    result.success(false)
                    return
                }
                worker.execute {
                    val ok = try {
                        load(dir, threads)
                    } catch (e: Throwable) {
                        false
                    }
                    post { result.success(ok) }
                }
            }

            "synthesize" -> {
                val text = call.argument<String>("text").orEmpty()
                val speed = (call.argument<Number>("speed") ?: 1.0).toFloat()
                if (text.isBlank()) {
                    result.success(null)
                    return
                }
                worker.execute {
                    val payload = try {
                        synth(text, speed)
                    } catch (e: Throwable) {
                        null
                    }
                    post {
                        if (payload == null) result.success(null) else result.success(payload)
                    }
                }
            }

            "cancel" -> {
                cancelled = true
                result.success(null)
            }

            // 版本自证。仓库里的 jar/so 是从官方 release **手拆**进 jniLibs 的，
            // 没有任何构建元数据记录版本号；TTS 出怪音时先看这一行，别猜。
            "version" -> result.success(sherpaVersion())

            "unload" -> worker.execute {
                release()
                post { result.success(true) }
            }

            else -> result.notImplemented()
        }
    }

    /**
     * sherpa-onnx 运行时版本，供自检页显示。
     *
     * 兜 `Throwable` 而不是 `Exception`：`VersionInfo` 的 companion init 里会
     * `System.loadLibrary("sherpa-onnx-jni")`，第一次读属性就可能抛
     * `UnsatisfiedLinkError`（so 没打进包、或某个 ABI 缺）。那是 Error 不是
     * Exception，但同样得兜住 —— 自检页的全部价值就是「出事时还能打开」。
     *
     * 方法名带 `2` 后缀是这个库的现状（`getVersionStr2` / `getGitSha12` /
     * `getOnnxruntimeVersionStr2`），照 1.x 文档写会 UnsatisfiedLinkError。
     */
    private fun sherpaVersion(): Map<String, Any?> = try {
        mapOf(
            "version" to VersionInfo.version,
            "gitSha1" to VersionInfo.gitSha1,
            "gitDate" to VersionInfo.gitDate,
            "onnxruntime" to VersionInfo.onnxruntimeVersion,
        )
    } catch (e: Throwable) {
        mapOf("error" to (e.message ?: e.javaClass.simpleName))
    }

    private fun post(block: () -> Unit) = main.post(block)

    /**
     * 建会话。三个文件缺一不可，缺了 sherpa 会 native crash（不是抛异常），
     * 所以这里先自己判一遍。
     */
    private fun load(dir: String, threads: Int): Boolean {
        val model = File(dir, "model.onnx")
        val lexicon = File(dir, "lexicon.txt")
        val tokens = File(dir, "tokens.txt")
        if (!model.exists() || !lexicon.exists() || !tokens.exists()) return false

        if (loadedDir == dir && tts != null) return true
        release()

        // 全部用**命名参数**，不要改成位置参数：sherpa 2.0 在
        // `OfflineTtsModelConfig` 的 kokoro 与 kitten **之间**插了 zipvoice /
        // pocket / supertonic 三个字段，位置传参会静默错位（vits 被当成 matcha），
        // 表现是「能装上、能出声、但音色/语种全错」。
        val config = OfflineTtsConfig(
            model = OfflineTtsModelConfig(
                vits = OfflineTtsVitsModelConfig(
                    model = model.absolutePath,
                    lexicon = lexicon.absolutePath,
                    tokens = tokens.absolutePath,
                    // VITS 内部有随机噪声注入，默认 0.667 偏大：实测句间停顿段的
                    // 底噪比 fp32 高 2.7 dB，听感就是「沙沙」。降到 0.40 后底噪
                    // 降到 -73.8 dBFS（与 fp32 持平），语调仍有自然起伏。
                    noiseScale = 0.40f,
                    // 时长抖动的噪声，默认 0.8 会让节奏发飘、边界更毛。0.6 更稳。
                    noiseScaleW = 0.60f,
                ),
                numThreads = threads,
                debug = false,
                provider = "cpu",
            ),
            // 1 = 一句话一次前向。Dart 侧本来就按气泡/句子送进来，
            // 这里再让 sherpa 自己长切反而会把中英混排切在半个词上。
            maxNumSentences = 1,
        )

        val engine = OfflineTts(assetManager = null, config = config)
        if (engine.sampleRate() <= 0) {
            runCatching { engine.free() }
            return false
        }
        tts = engine
        loadedDir = dir
        cancelled = false
        return true
    }

    /** 合成一句，返回 {pcm: float32 小端字节, sampleRate, elapsedMs, cancelled}。 */
    private fun synth(text: String, speed: Float): Map<String, Any?>? {
        val engine = tts ?: return null
        cancelled = false
        val started = System.currentTimeMillis()
        Log.d(TAG, "synth start len=${text.length} speed=$speed")
        // 不用 generateWithCallback：回调对象要过 JNI 的按名反射，release 包下
        // R8 一改名就 NoSuchMethodError / 卡死（两种都实测踩过）。这里走无回调的
        // generate，中断改由「上一句播完再判 cancelled」保证 —— Dart 侧本来就按
        // 句子送进来，粒度足够。
        val audio = engine.generate(
            text = text,
            sid = 0,
            speed = if (speed <= 0f) 1.0f else speed,
        )
        Log.d(TAG, "synth done in ${System.currentTimeMillis() - started}ms")

        val samples = audio.samples
        if (samples == null || samples.isEmpty()) return null

        val buf = ByteBuffer.allocate(samples.size * 4).order(ByteOrder.LITTLE_ENDIAN)
        buf.asFloatBuffer().put(samples)
        return mapOf(
            "pcm" to buf.array(),
            "sampleRate" to audio.sampleRate,
            "elapsedMs" to (System.currentTimeMillis() - started).toInt(),
            "cancelled" to cancelled,
        )
    }

    private fun release() {
        val engine = tts
        tts = null
        loadedDir = null
        cancelled = false
        // free() 会释放约 177 MB 权重；不调的话切语种后再回来会叠一份。
        runCatching { engine?.free() }
    }
}
