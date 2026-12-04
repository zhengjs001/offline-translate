package com.kunjing.yileme

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OnnxTensorLike
import ai.onnxruntime.OnnxValue
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.util.concurrent.Executors
import kotlin.math.min
import org.json.JSONArray
import org.json.JSONObject

/**
 * MOSS-TTS-Nano（int8 ONNX）原生推理桥（TTS 方案 B）。
 *
 * 为什么推理循环必须在原生侧：`decode_step` 是自回归逐帧图，每一步都要把整个
 * KV cache 作为**输入**喂回去。提示词 270 个位置时 KV 约 20 MB，一句 36 帧就是
 * 700 MB 的拷贝量；如果按「Dart 侧建张量 → 通道传输 → 跑 → 传回」的方式做，
 * 光序列化就比推理本身慢一个数量级。这里沿用官方 Android 示例的做法：
 * 上一轮的 `OrtSession.Result` 直接当作下一轮输入（ORT 内部零拷贝），
 * 只有文本 ids 进、PCM 出两次跨语言传递。
 *
 * 分工：
 * - 分词在 Dart 侧（纯 Dart SentencePiece，与官方 `sp.encode` 逐 id 对齐）；
 * - 采样交给模型里的 `local_fixed_sampled_frame` 图，本类只提供均匀随机数；
 * - 输出 48 kHz 双声道，这里做下混单声道（手机外放本来也是单声道，
 *   下行链路却是双份 PCM，缓冲和延迟都翻倍）。
 */
class MossTtsBridge(
    private val messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "yileme/moss")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    private var engine: MossEngine? = null
    private var loading = false

    fun attach() {
        channel.setMethodCallHandler { call, result -> handle(call, result) }
    }

    fun detach() {
        channel.setMethodCallHandler(null)
        worker.execute {
            engine?.close()
            engine = null
            loading = false
        }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ensureLoaded" -> {
                val dir = call.argument<String>("dir")
                if (dir.isNullOrEmpty()) {
                    result.success(false)
                    return
                }
                val threads = (call.argument<Number>("threads") ?: 4).toInt()
                ensureLoaded(File(dir), threads, result)
            }
            "synthesize" -> {
                val ids = call.argument<List<Number>>("ids")
                if (ids.isNullOrEmpty()) {
                    err(result, "bad_args", "text token ids empty")
                    return
                }
                val voice = call.argument<String>("voice") ?: "Xiaoyu"
                val maxFrames = (call.argument<Number>("maxFrames") ?: 375).toInt()
                val seed = (call.argument<Number>("seed") ?: 1234L).toLong()
                synthesize(IntArray(ids.size) { ids[it].toInt() }, voice, maxFrames, seed, result)
            }
            "unload" -> worker.execute {
                engine?.close()
                engine = null
                ok(result, true)
            }
            // 打断：只置标志，让生成循环在下一帧退出。不 join —— 调用方在
            // UI 线程上，等一帧（约 20~60 ms）可以接受，等整句不行。
            "cancel" -> {
                engine?.requestCancel()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun ensureLoaded(dir: File, threads: Int, result: MethodChannel.Result) {
        worker.execute {
            val current = engine
            if (current != null && current.modelDir == dir) {
                ok(result, true)
                return@execute
            }
            if (loading) {
                ok(result, false)
                return@execute
            }
            loading = true
            try {
                current?.close()
                engine = null
                engine = MossEngine(dir, threads)
                ok(result, true)
            } catch (e: Throwable) {
                engine = null
                err(result, "load_failed", e.message ?: e.javaClass.simpleName)
            } finally {
                loading = false
            }
        }
    }

    private fun synthesize(
        ids: IntArray,
        voice: String,
        maxFrames: Int,
        seed: Long,
        result: MethodChannel.Result,
    ) {
        worker.execute {
            val eng = engine
            if (eng == null) {
                err(result, "not_loaded", "engine not loaded")
                return@execute
            }
            try {
                val out = eng.synthesize(ids, voice, maxFrames, seed)
                val payload = HashMap<String, Any>()
                payload["pcm"] = out.pcm
                payload["sampleRate"] = out.sampleRate
                payload["frames"] = out.frames
                payload["prefillMs"] = out.prefillMs
                payload["decodeMs"] = out.decodeMs
                payload["codecMs"] = out.codecMs
                payload["cancelled"] = out.cancelled
                ok(result, payload)
            } catch (e: Throwable) {
                err(result, "synth_failed", e.message ?: e.javaClass.simpleName)
            }
        }
    }

    /// MethodChannel.Result 必须在主线程回调；推理全在 worker 上跑，
    /// 所以成功和失败都要 post 回来，否则在部分 ROM 上会静默丢结果
    /// （表现为 Dart 侧 Future 永不完成，界面一直转圈）。
    private fun ok(result: MethodChannel.Result, value: Any?) {
        main.post { result.success(value) }
    }

    private fun err(result: MethodChannel.Result, code: String, message: String) {
        main.post { result.error(code, message, null) }
    }
}

private class MossEngine(val modelDir: File, cpuThreads: Int) : Closeable {
    private val env: OrtEnvironment = OrtEnvironment.getEnvironment()
    private val manifest = MossJsonModel.fromJson(readJson(File(modelDir, "browser_poc_manifest.json")))
    private val ttsMetaFile = File(modelDir, manifest.modelFiles.ttsMeta)
    private val ttsMeta = MossTtsMeta.fromJson(readJson(ttsMetaFile))
    private val ttsDir = ttsMetaFile.parentFile ?: modelDir
    // 发布包里 codec 与 LLM 同包，位于 codec/ 子目录。manifest 里那条
    // `../MOSS-Audio-Tokenizer-Nano-ONNX/...` 是上游仓库的相邻目录写法
    // （官方示例要求两个仓库并列摆放），按它解析必然 404，所以先试包内。
    private val codecMetaFile: File = run {
        val inner = File(modelDir, "codec/codec_browser_onnx_meta.json")
        if (inner.isFile) inner else File(modelDir, manifest.modelFiles.codecMeta)
    }
    private val codecMeta = MossCodecMeta.fromJson(readJson(codecMetaFile))
    private val codecDir = codecMetaFile.parentFile ?: modelDir

    private val sessionOptions = OrtSession.SessionOptions().apply {
        setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
        setIntraOpNumThreads(cpuThreads.coerceIn(1, 8))
        setInterOpNumThreads(1)
    }

    private val prefillSession = createSession(File(ttsDir, ttsMeta.files.prefill))
    private val decodeSession = createSession(File(ttsDir, ttsMeta.files.decodeStep))
    private val localFrameSession = createSession(File(ttsDir, ttsMeta.files.localFixedSampledFrame))
    private val codecSession = createSession(File(codecDir, codecMeta.files.decodeFull))

    @Volatile
    private var cancelRequested = false

    fun requestCancel() {
        cancelRequested = true
    }

    private fun createSession(file: File): OrtSession {
        require(file.isFile) { "缺少模型文件: ${file.absolutePath}" }
        return env.createSession(file.absolutePath, sessionOptions)
    }

    fun synthesize(
        textIds: IntArray,
        voice: String,
        maxFrames: Int,
        seed: Long,
    ): MossSynthResult {
        cancelRequested = false
        rng = java.util.Random(seed)
        val rows = buildRows(textIds, voice)
        val t0 = System.currentTimeMillis()
        val prefill = runPrefill(rows)
        val t1 = System.currentTimeMillis()
        val frames = ArrayList<IntArray>()
        var cancelled = false
        try {
            cancelled = runDecode(prefill, frames, maxFrames.coerceAtMost(manifest.generation.maxNewFrames), seed)
        } finally {
            prefill.globalHidden.close()
            prefill.pastResult.close()
        }
        val t2 = System.currentTimeMillis()
        val pcm = decodeFrames(frames)
        val t3 = System.currentTimeMillis()
        return MossSynthResult(
            pcm = pcm,
            sampleRate = codecMeta.codecConfig.sampleRate,
            frames = frames.size,
            prefillMs = t1 - t0,
            decodeMs = t2 - t1,
            codecMs = t3 - t2,
            cancelled = cancelled,
        )
    }

    override fun close() {
        runCatching { codecSession.close() }
        runCatching { localFrameSession.close() }
        runCatching { decodeSession.close() }
        runCatching { prefillSession.close() }
        runCatching { sessionOptions.close() }
    }

    // ---------------------------------------------------------------- 请求构造

    private fun buildRows(textIds: IntArray, voice: String): Array<IntArray> {
        val cfg = manifest.ttsConfig
        val width = cfg.nVq + 1
        val codes = selectVoice(voice)
        val prefix = intArrayOf(*manifest.templates.userPromptPrefix, cfg.audioStartId)
        val suffix = intArrayOf(cfg.audioEndId) +
            manifest.templates.userPromptAfterReference +
            textIds +
            manifest.templates.assistantPromptPrefix +
            intArrayOf(cfg.audioStartId)

        val rows = ArrayList<IntArray>(prefix.size + codes.size + suffix.size)
        for (t in prefix) rows.add(textRow(t, cfg, width))
        for (code in codes) {
            val row = IntArray(width) { cfg.audioPadId }
            row[0] = cfg.audioUserSlotId
            for (i in 0 until min(code.size, cfg.nVq)) row[i + 1] = code[i]
            rows.add(row)
        }
        for (t in suffix) rows.add(textRow(t, cfg, width))
        return rows.toTypedArray()
    }

    private fun textRow(token: Int, cfg: MossTtsConfig, width: Int): IntArray =
        IntArray(width) { if (it == 0) token else cfg.audioPadId }

    private fun selectVoice(voice: String): List<IntArray> {
        val exact = manifest.voices.firstOrNull { it.voice == voice && it.codes.isNotEmpty() }
        val fallback = manifest.voices.firstOrNull { it.codes.isNotEmpty() }
        return (exact ?: fallback ?: error("音色表为空：manifest 里没有 prompt_audio_codes")).codes
    }

    // ------------------------------------------------------------------ 推理

    private inner class PrefillResult(
        val globalHidden: OnnxTensor,
        val pastValidLengths: Int,
        val pastResult: OrtSession.Result,
    )

    private fun runPrefill(rows: Array<IntArray>): PrefillResult {
        val seq = rows.size
        val width = rows[0].size
        val flat = IntArray(seq * width)
        var off = 0
        for (row in rows) for (v in row) flat[off++] = v
        val mask = IntArray(seq) { 1 }
        OnnxTensor.createTensor(env, IntBuffer.wrap(flat), longArrayOf(1, seq.toLong(), width.toLong()))
            .use { idsTensor ->
                OnnxTensor.createTensor(env, IntBuffer.wrap(mask), longArrayOf(1, seq.toLong()))
                    .use { maskTensor ->
                        val outs = prefillSession.run(
                            mapOf("input_ids" to idsTensor, "attention_mask" to maskTensor),
                        )
                        return PrefillResult(
                            globalHidden = lastHidden(outs.requiredTensor("global_hidden")),
                            pastValidLengths = seq,
                            pastResult = outs,
                        )
                    }
            }
    }

    /** @return true 表示被 cancel 打断 */
    private fun runDecode(
        prefill: PrefillResult,
        out: MutableList<IntArray>,
        maxFrames: Int,
        seed: Long,
    ): Boolean {
        val cfg = manifest.ttsConfig
        val width = cfg.nVq + 1
        // 重复惩罚掩码按「已出现过的 token」累积，不能在每帧重扫全部历史：
        // 375 帧时那样是 O(n²)，仅掩码拷贝就 20 MB/帧。
        val seen = IntArray(cfg.nVq * cfg.codebookSize)
        val pastInputs = ttsMeta.onnx.decodeInputNames.drop(2)
        val presentOutputs = ttsMeta.onnx.decodeOutputNames.drop(1)
        var hidden = prefill.globalHidden
        // prefill 的 global_hidden 归调用方所有，这里只在把 hidden 换成自己
        // 新建的那份之后才有权 close —— 否则第一帧就把它关掉了，
        // 调用方 finally 再 close 一次（ORT 虽幂等，但语义上不能这么写）。
        var ownsHidden = false
        var pastValid = prefill.pastValidLengths
        var past: OrtSession.Result? = prefill.pastResult
        var ownsPast = false

        try {
            for (step in 0 until maxFrames) {
                if (cancelRequested) return true
                val (cont, frame) = sampleFrame(hidden, seen)
                if (!cont) break
                val row = IntArray(width) { if (it == 0) cfg.audioAssistantSlotId else cfg.audioPadId }
                for (q in 0 until cfg.nVq) {
                    row[q + 1] = frame[q]
                    val t = frame[q]
                    if (t in 0 until cfg.codebookSize) seen[q * cfg.codebookSize + t] = 1
                }
                out.add(frame)

                OnnxTensor.createTensor(env, IntBuffer.wrap(row), longArrayOf(1, 1, width.toLong()))
                    .use { idsTensor ->
                        OnnxTensor.createTensor(env, IntBuffer.wrap(intArrayOf(pastValid)), longArrayOf(1))
                            .use { lenTensor ->
                                val feeds = LinkedHashMap<String, OnnxTensorLike>(pastInputs.size + 2)
                                feeds["input_ids"] = idsTensor
                                feeds["past_valid_lengths"] = lenTensor
                                val prev = past ?: error("KV cache 丢失")
                                for (i in pastInputs.indices) {
                                    feeds[pastInputs[i]] = prev.requiredTensor(presentOutputs[i])
                                }
                                val next = decodeSession.run(feeds)
                                val nextHidden = lastHidden(next.requiredTensor("global_hidden"))
                                if (ownsHidden) hidden.close()
                                // 上一轮的 KV 只有在不再被引用后才能释放；新结果
                                // 已经持有 ORT 内存，close 掉旧的不会影响它。
                                if (ownsPast) prev.close()
                                past = next
                                ownsPast = true
                                hidden = nextHidden
                                ownsHidden = true
                                pastValid += 1
                            }
                    }
            }
        } finally {
            // prefill 的 global_hidden / Result 由调用方 close，这里只收自己这半边。
            if (ownsHidden) hidden.close()
            if (ownsPast) past?.close()
        }
        return false
    }

    private fun sampleFrame(hidden: OnnxTensor, mask: IntArray): Pair<Boolean, IntArray> {
        val cfg = manifest.ttsConfig
        val bookSize = cfg.codebookSize
        // 官方 fixed 模式：assistant 一个 u、每个码本一个 u，按顺序取。
        val assistantU = floatArrayOf(randU())
        val audioU = FloatArray(cfg.nVq) { randU() }
        OnnxTensor.createTensor(env, IntBuffer.wrap(mask), longArrayOf(1, cfg.nVq.toLong(), bookSize.toLong()))
            .use { maskTensor ->
                OnnxTensor.createTensor(env, FloatBuffer.wrap(assistantU), longArrayOf(1)).use { aTensor ->
                    OnnxTensor.createTensor(env, FloatBuffer.wrap(audioU), longArrayOf(1, cfg.nVq.toLong()))
                        .use { uTensor ->
                            localFrameSession.run(
                                mapOf(
                                    "global_hidden" to hidden,
                                    "repetition_seen_mask" to maskTensor,
                                    "assistant_random_u" to aTensor,
                                    "audio_random_u" to uTensor,
                                ),
                            ).use { outs ->
                                val cont = outs.requiredTensor("should_continue").scalarInt() > 0
                                return cont to outs.requiredTensor("frame_token_ids").intArray()
                            }
                        }
                }
            }
    }

    /** 采样用随机数：每句按 seed 重置，保证「同一句同一 seed → 同一音频」可回归。 */
    private var rng = java.util.Random(1234L)

    private fun randU(): Float = rng.nextDouble().coerceIn(1e-6, 1.0 - 1e-6).toFloat()

    // ------------------------------------------------------------------ 解码

    /** codec 解码 + 下混单声道 + 转 16 bit LE，直接给 Dart 侧拼 WAV 头。 */
    private fun decodeFrames(frames: List<IntArray>): ByteArray {
        if (frames.isEmpty()) return ByteArray(0)
        val cfg = manifest.ttsConfig
        val n = frames.size
        val flat = IntArray(n * cfg.nVq)
        var off = 0
        for (f in frames) for (q in 0 until cfg.nVq) flat[off++] = f[q]
        OnnxTensor.createTensor(env, IntBuffer.wrap(flat), longArrayOf(1, n.toLong(), cfg.nVq.toLong()))
            .use { codes ->
                OnnxTensor.createTensor(env, IntBuffer.wrap(intArrayOf(n)), longArrayOf(1)).use { lens ->
                    codecSession.run(mapOf("audio_codes" to codes, "audio_code_lengths" to lens)).use { outs ->
                        val audio = outs.requiredTensor("audio").value as Array<*>
                        val batch = audio[0] as Array<*>
                        val channels = batch.map { it as FloatArray }
                        val reported = outs.requiredTensor("audio_lengths").scalarInt()
                        val count = min(reported, channels.minOfOrNull { it.size } ?: 0)
                        // 传 float32 而不是 int16：Dart 侧要和 Kokoro 共用同一套
                        // 响度归一 + WAV 编码（toWav 吃 Float32List），在原生侧
                        // 先量化成 16 bit 会把归一化的余量丢掉。
                        val buf = ByteBuffer.allocate(count * 4).order(ByteOrder.LITTLE_ENDIAN)
                        val ch = channels.size.coerceAtLeast(1)
                        for (i in 0 until count) {
                            var sum = 0f
                            for (c in channels) sum += c[i]
                            buf.putFloat(sum / ch)
                        }
                        return buf.array()
                    }
                }
            }
    }

    companion object {
        private fun readJson(file: File): JSONObject {
            require(file.isFile) { "缺少配置: ${file.absolutePath}" }
            return JSONObject(file.readText(Charsets.UTF_8))
        }

        private fun lastHidden(tensor: OnnxTensor): OnnxTensor {
            val rank = tensor.info.shape.size
            val hidden: FloatArray = when (rank) {
                2 -> (tensor.value as Array<*>)[0] as FloatArray
                3 -> {
                    val batch = (tensor.value as Array<*>)[0] as Array<*>
                    batch[batch.size - 1] as FloatArray
                }
                else -> error("global_hidden 维度异常: $rank")
            }
            return OnnxTensor.createTensor(
                OrtEnvironment.getEnvironment(),
                FloatBuffer.wrap(hidden.copyOf()),
                longArrayOf(1, hidden.size.toLong()),
            )
        }

        private fun OrtSession.Result.requiredTensor(name: String): OnnxTensor {
            val v: OnnxValue = get(name).orElseThrow { IllegalStateException("缺少输出: $name") }
            return v as OnnxTensor
        }

        private fun OnnxTensor.scalarInt(): Int = flattenInt(value).firstOrNull() ?: 0

        private fun OnnxTensor.intArray(): IntArray {
            // frame_token_ids 是 [1,16]，ORT 可能给 flat 数组也可能给嵌套。
            return flattenInt(value)
        }

        private fun flattenInt(raw: Any?): IntArray {
            val out = ArrayList<Int>(32)
            fun walk(v: Any?) {
                when (v) {
                    is Int -> out.add(v)
                    is Long -> out.add(v.toInt())
                    is Short -> out.add(v.toInt())
                    is Byte -> out.add(v.toInt())
                    is IntArray -> v.forEach { out.add(it) }
                    is LongArray -> v.forEach { out.add(it.toInt()) }
                    is ShortArray -> v.forEach { out.add(it.toInt()) }
                    is ByteArray -> v.forEach { out.add(it.toInt()) }
                    is Array<*> -> v.forEach { walk(it) }
                    else -> Unit
                }
            }
            walk(raw)
            return out.toIntArray()
        }
    }
}

private data class MossSynthResult(
    val pcm: ByteArray,
    val sampleRate: Int,
    val frames: Int,
    val prefillMs: Long,
    val decodeMs: Long,
    val codecMs: Long,
    val cancelled: Boolean,
)

// ------------------------------------------------------------------ 配置模型

private data class MossTtsConfig(
    val nVq: Int,
    val audioPadId: Int,
    val audioStartId: Int,
    val audioEndId: Int,
    val audioUserSlotId: Int,
    val audioAssistantSlotId: Int,
    val codebookSize: Int,
) {
    companion object {
        fun fromJson(j: JSONObject): MossTtsConfig {
            val sizes = j.getJSONArray("audio_codebook_sizes")
            return MossTtsConfig(
                nVq = j.getInt("n_vq"),
                audioPadId = j.getInt("audio_pad_token_id"),
                audioStartId = j.getInt("audio_start_token_id"),
                audioEndId = j.getInt("audio_end_token_id"),
                audioUserSlotId = j.optInt("audio_user_slot_token_id", 8),
                audioAssistantSlotId = j.getInt("audio_assistant_slot_token_id"),
                codebookSize = if (sizes.length() > 0) sizes.getInt(0) else 1024,
            )
        }
    }
}

private data class MossVoice(val voice: String, val codes: List<IntArray>) {
    companion object {
        fun fromJson(j: JSONObject): MossVoice {
            val arr = j.optJSONArray("prompt_audio_codes")
            val codes = ArrayList<IntArray>(arr?.length() ?: 0)
            if (arr != null) {
                for (i in 0 until arr.length()) {
                    val row = arr.getJSONArray(i)
                    codes.add(IntArray(row.length()) { row.getInt(it) })
                }
            }
            return MossVoice(j.optString("voice", ""), codes)
        }
    }
}

private data class MossJsonModel(
    val modelFiles: MossModelFiles,
    val ttsConfig: MossTtsConfig,
    val templates: MossTemplates,
    val generation: MossGeneration,
    val voices: List<MossVoice>,
) {
    companion object {
        fun fromJson(j: JSONObject): MossJsonModel {
            val mf = j.getJSONObject("model_files")
            val voicesArr = j.optJSONArray("builtin_voices")
            val voices = ArrayList<MossVoice>(voicesArr?.length() ?: 0)
            if (voicesArr != null) {
                for (i in 0 until voicesArr.length()) voices.add(MossVoice.fromJson(voicesArr.getJSONObject(i)))
            }
            return MossJsonModel(
                modelFiles = MossModelFiles(
                    ttsMeta = mf.optString("tts_meta", "tts_browser_onnx_meta.json"),
                    codecMeta = mf.optString("codec_meta", "codec/codec_browser_onnx_meta.json"),
                ),
                ttsConfig = MossTtsConfig.fromJson(j.getJSONObject("tts_config")),
                templates = MossTemplates.fromJson(j.getJSONObject("prompt_templates")),
                generation = MossGeneration(
                    maxNewFrames = (j.optJSONObject("generation_defaults")
                        ?.optInt("max_new_frames", 375)) ?: 375,
                ),
                voices = voices,
            )
        }
    }
}

private data class MossModelFiles(val ttsMeta: String, val codecMeta: String)

private data class MossTemplates(
    val userPromptPrefix: IntArray,
    val userPromptAfterReference: IntArray,
    val assistantPromptPrefix: IntArray,
) {
    companion object {
        fun fromJson(j: JSONObject) = MossTemplates(
            userPromptPrefix = j.getJSONArray("user_prompt_prefix_token_ids").toIntArray(),
            userPromptAfterReference = j.getJSONArray("user_prompt_after_reference_token_ids").toIntArray(),
            assistantPromptPrefix = j.getJSONArray("assistant_prompt_prefix_token_ids").toIntArray(),
        )

        private fun JSONArray.toIntArray(): IntArray = IntArray(length()) { getInt(it) }
    }
}

private data class MossGeneration(val maxNewFrames: Int)

private data class MossTtsMeta(val files: MossTtsFiles, val onnx: MossOnnxNames) {
    companion object {
        fun fromJson(j: JSONObject): MossTtsMeta {
            val f = j.getJSONObject("files")
            val o = j.getJSONObject("onnx")
            return MossTtsMeta(
                files = MossTtsFiles(
                    prefill = f.getString("prefill"),
                    decodeStep = f.getString("decode_step"),
                    localFixedSampledFrame = f.getString("local_fixed_sampled_frame"),
                ),
                onnx = MossOnnxNames(
                    decodeInputNames = o.getJSONArray("decode_input_names").toStringList(),
                    decodeOutputNames = o.getJSONArray("decode_output_names").toStringList(),
                ),
            )
        }

        private fun JSONArray.toStringList(): List<String> = List(length()) { getString(it) }
    }
}

private data class MossTtsFiles(
    val prefill: String,
    val decodeStep: String,
    val localFixedSampledFrame: String,
)

private data class MossOnnxNames(
    val decodeInputNames: List<String>,
    val decodeOutputNames: List<String>,
)

private data class MossCodecMeta(val files: MossCodecFiles, val codecConfig: MossCodecConfig) {
    companion object {
        fun fromJson(j: JSONObject): MossCodecMeta = MossCodecMeta(
            files = MossCodecFiles(decodeFull = j.getJSONObject("files").getString("decode_full")),
            codecConfig = MossCodecConfig(sampleRate = j.getJSONObject("codec_config").getInt("sample_rate")),
        )
    }
}

private data class MossCodecFiles(val decodeFull: String)

private data class MossCodecConfig(val sampleRate: Int)
