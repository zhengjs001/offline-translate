package com.kunjing.yileme

import android.os.Handler
import android.os.Looper
import com.k2fsa.sherpa.onnx.OfflineTts
import com.k2fsa.sherpa.onnx.OfflineTtsConfig
import com.k2fsa.sherpa.onnx.OfflineTtsModelConfig
import com.k2fsa.sherpa.onnx.OfflineTtsVitsModelConfig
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
    private val channel = MethodChannel(messenger, "yileme/melo")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    private var tts: OfflineTts? = null
    private var loadedDir: String? = null

    /** 置位后下一个回调返回 0，sherpa 会中断本次生成。 */
    @Volatile
    private var cancelled = false

    fun attach() {
        channel.setMethodCallHandler { call, result -> handle(call, result) }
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

            "unload" -> worker.execute {
                release()
                post { result.success(true) }
            }

            else -> result.notImplemented()
        }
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

        val config = OfflineTtsConfig(
            model = OfflineTtsModelConfig(
                vits = OfflineTtsVitsModelConfig(
                    model = model.absolutePath,
                    lexicon = lexicon.absolutePath,
                    tokens = tokens.absolutePath,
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
        // 回调返回 0 表示停止；这里只做「用户点了停」这一种中断。
        val audio = engine.generateWithCallback(
            text = text,
            sid = 0,
            speed = if (speed <= 0f) 1.0f else speed,
        ) { _ -> if (cancelled) 0 else 1 }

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
