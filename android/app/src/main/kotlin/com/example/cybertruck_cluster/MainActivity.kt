package com.example.cybertruck_cluster

import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.net.Uri
import android.os.Build
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.sin

class MainActivity : FlutterActivity() {
    private val CHANNEL = "cybertruck/native"
    private var methodChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)

        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "playIgnition" -> {
                    playIgnitionSound()
                    result.success(null)
                }
                "playRelay" -> {
                    val high = call.argument<Boolean>("high") ?: true
                    playRelaySound(high)
                    result.success(null)
                }
                "getVersionCode" -> {
                    result.success(getAppVersionCode())
                }
                "installApk" -> {
                    val path = call.argument<String>("path") ?: ""
                    if (path.isNotEmpty()) {
                        installApk(path)
                        result.success(true)
                    } else {
                        result.error("INVALID_PATH", "Caminho do APK vazio", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun getAppVersionCode(): Long {
        val pInfo = packageManager.getPackageInfo(packageName, 0)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            pInfo.versionCode.toLong()
        }
    }

    private fun installApk(filePath: String) {
        val file = File(filePath)
        if (!file.exists()) return
        val uri: Uri = FileProvider.getUriForFile(
            this,
            "${applicationContext.packageName}.fileprovider",
            file
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(intent)
    }

    private fun isGamepadDevice(device: InputDevice?): Boolean {
        if (device == null) return false
        val name = device.name ?: ""
        if (name.contains("Touchpad", ignoreCase = true)) return false

        val sources = device.sources
        val hasGamepad = (sources and InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD
        val hasJoystick = (sources and InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK
        return hasGamepad || hasJoystick
    }

    private fun cleanDeviceName(device: InputDevice?): String {
        val raw = device?.name ?: "Controle PS4/PS5"
        return raw.replace("Touchpad", "", ignoreCase = true).trim().ifEmpty { "Controle PS4/PS5" }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (isGamepadDevice(event.device)) {
            val down = event.action == KeyEvent.ACTION_DOWN
            val up = event.action == KeyEvent.ACTION_UP
            if ((down && event.repeatCount == 0) || up) {
                methodChannel?.invokeMethod("onGamepadKey", mapOf(
                    "keyCode" to event.keyCode,
                    "down" to down,
                    "name" to cleanDeviceName(event.device)
                ))
            }
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        if (isGamepadDevice(event.device) && event.action == MotionEvent.ACTION_MOVE) {
            var rx = event.getAxisValue(MotionEvent.AXIS_Z)
            if (abs(rx) < 0.01f) rx = event.getAxisValue(MotionEvent.AXIS_RX)

            var l2 = event.getAxisValue(MotionEvent.AXIS_LTRIGGER)
            if (l2 < 0.01f) l2 = event.getAxisValue(MotionEvent.AXIS_BRAKE)

            var r2 = event.getAxisValue(MotionEvent.AXIS_RTRIGGER)
            if (r2 < 0.01f) r2 = event.getAxisValue(MotionEvent.AXIS_GAS)

            val hatY = event.getAxisValue(MotionEvent.AXIS_HAT_Y)

            methodChannel?.invokeMethod("onGamepadMotion", mapOf(
                "rx" to rx.toDouble(),
                "l2" to l2.toDouble(),
                "r2" to r2.toDouble(),
                "hatY" to hatY.toDouble(),
                "name" to cleanDeviceName(event.device)
            ))
            return true
        }
        return super.dispatchGenericMotionEvent(event)
    }

    private fun playIgnitionSound() {
        Thread {
            try {
                val sampleRate = 22050
                val durationSec = 1.15
                val numSamples = (sampleRate * durationSec).toInt()
                val buffer = ShortArray(numSamples)

                for (i in 0 until numSamples) {
                    val t = i.toDouble() / sampleRate
                    val progress = t / durationSec
                    val freq = 110.0 + 480.0 * (progress * progress)
                    val harmonic = sin(2.0 * PI * freq * t) * 0.55 +
                                   sin(2.0 * PI * (freq * 1.5) * t) * 0.25 +
                                   sin(2.0 * PI * (freq * 2.0) * t) * 0.15
                    val env = sin(PI * progress).coerceIn(0.0, 1.0)
                    buffer[i] = (harmonic * env * 14000).toInt().coerceIn(-32767, 32767).toShort()
                }
                playPcmBuffer(buffer, sampleRate)
            } catch (_: Exception) {}
        }.start()
    }

    private fun playRelaySound(high: Boolean) {
        Thread {
            try {
                val sampleRate = 22050
                val numSamples = (sampleRate * 0.022).toInt()
                val buffer = ShortArray(numSamples)
                val baseFreq = if (high) 920.0 else 680.0

                for (i in 0 until numSamples) {
                    val t = i.toDouble() / sampleRate
                    val decay = exp(-t * 160.0)
                    val wave = sin(2.0 * PI * baseFreq * t) + 0.5 * sin(2.0 * PI * (baseFreq * 2.3) * t)
                    buffer[i] = (wave * decay * 11000).toInt().coerceIn(-32767, 32767).toShort()
                }
                playPcmBuffer(buffer, sampleRate)
            } catch (_: Exception) {}
        }.start()
    }

    private fun playPcmBuffer(buffer: ShortArray, sampleRate: Int) {
        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_GAME)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(buffer.size * 2)
            .setTransferMode(AudioTrack.MODE_STATIC)
            .build()

        track.write(buffer, 0, buffer.size)
        track.play()
        Thread.sleep((buffer.size * 1000L / sampleRate) + 40L)
        track.release()
    }
}
