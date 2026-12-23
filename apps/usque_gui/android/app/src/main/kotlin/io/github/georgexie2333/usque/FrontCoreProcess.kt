package io.github.georgexie2333.usque

import android.content.Context
import java.io.File

/**
 * Mono 前置核心（sing-box / Xray）安卓进程持有者。
 *
 * 核心二进制由 CI 以 jniLibs 可执行文件形式打包（libsingbox.so /
 * libxray.so，useLegacyPackaging=true 解压到 nativeLibraryDir 后可直接
 * exec）。配置写应用私有目录，进程输出保留尾部用于报错回传 Dart。
 * 与桌面端 _FrontCoreProcess 行为对齐：启动后等 700ms，秒退当场报。
 */
object FrontCoreProcess {
    private var process: Process? = null
    private var coreName: String? = null
    private var outputTail: String = ""

    val running: Boolean
        get() = process?.isAlive == true

    @Synchronized
    fun start(context: Context, core: String, configJson: String): Map<String, Any?> {
        stopLocked()
        val binaryName = when (core) {
            "singBox" -> "libsingbox.so"
            "xray" -> "libxray.so"
            else -> return failure("核心未启动：未知核心 $core")
        }
        val binary = File(context.applicationInfo.nativeLibraryDir, binaryName)
        if (!binary.exists()) {
            return failure(
                "核心未启动：找不到核心文件 ${binary.absolutePath}（安装包可能不完整）",
            )
        }
        val configFile = File(context.filesDir, "mono_front_core.json")
        try {
            configFile.writeText(configJson)
        } catch (error: Exception) {
            return failure("核心未启动：写配置失败（${error.message}）")
        }
        val started = try {
            ProcessBuilder(
                binary.absolutePath,
                "run",
                if (core == "singBox") "-c" else "-config",
                configFile.absolutePath,
            )
                .directory(context.filesDir)
                .redirectErrorStream(true)
                .apply {
                    // NaïveProxy 的 cronet 库与核心同在 nativeLibraryDir；
                    // sing-box 官方安卓包若带 libcronet.so 也解压在那里。
                    environment()["LD_LIBRARY_PATH"] =
                        context.applicationInfo.nativeLibraryDir
                    environment()["HOME"] = context.filesDir.absolutePath
                }
                .start()
        } catch (error: Exception) {
            return failure("核心未启动：进程拉起失败（${error.message}）")
        }
        process = started
        coreName = core
        outputTail = ""
        Thread {
            try {
                started.inputStream.bufferedReader().forEachLine { line ->
                    synchronized(this) {
                        outputTail = (outputTail + line + "\n").takeLast(2000)
                    }
                }
            } catch (_: Exception) {
                // 进程被杀时读流抛错属正常，状态由 exitValue 判定。
            }
        }.apply {
            isDaemon = true
            name = "mono-front-core-output"
            start()
        }
        // 给核心一点时间绑端口/校验配置，秒退就能当场报出来。
        Thread.sleep(900)
        if (!started.isAlive) {
            val code = try {
                started.exitValue()
            } catch (_: IllegalThreadStateException) {
                -1
            }
            val tail = synchronized(this) { outputTail.trim() }
            process = null
            coreName = null
            return failure(
                "核心已退出（退出码 $code）" +
                    if (tail.isEmpty()) "" else "：${tail.lines().takeLast(3).joinToString(" | ")}",
            )
        }
        return mapOf(
            "running" to true,
            "message" to "核心运行中（安卓进程），本地 SOCKS 127.0.0.1:2080（UDP 开）",
        )
    }

    @Synchronized
    fun stop(): Map<String, Any?> {
        val wasRunning = running
        stopLocked()
        return mapOf(
            "running" to false,
            "message" to if (wasRunning) "核心已停止" else "核心未启动",
        )
    }

    @Synchronized
    fun status(): Map<String, Any?> {
        val current = process
        if (current != null && !current.isAlive) {
            val code = try {
                current.exitValue()
            } catch (_: IllegalThreadStateException) {
                -1
            }
            val tail = outputTail.trim()
            process = null
            coreName = null
            return failure(
                "核心已退出（退出码 $code）" +
                    if (tail.isEmpty()) "" else "：${tail.lines().takeLast(3).joinToString(" | ")}",
            )
        }
        return mapOf(
            "running" to (current != null),
            "message" to if (current != null) {
                "核心运行中（安卓进程），本地 SOCKS 127.0.0.1:2080（UDP 开）"
            } else {
                "核心未启动"
            },
        )
    }

    private fun stopLocked() {
        val current = process ?: return
        process = null
        coreName = null
        current.destroy()
        try {
            if (!current.waitFor(500, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                current.destroyForcibly()
            }
        } catch (_: InterruptedException) {
            current.destroyForcibly()
            Thread.currentThread().interrupt()
        }
    }

    private fun failure(message: String): Map<String, Any?> =
        mapOf("running" to false, "message" to message)
}
