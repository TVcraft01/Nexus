package dev.nexus.nexus

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.util.Log
import kotlin.math.sin

/// The short, soft listening chime. Shared by the visible app and the
/// background wake service so both play the same two-note cue.
object WakeCue {
    private const val TAG = "NexusWake"

    fun play(onPlayed: (() -> Unit)? = null) {
        Thread({
            var track: AudioTrack? = null
            try {
                val sampleRate = 16000
                val ms = 180
                val frames = sampleRate * ms / 1000
                val pcm = ShortArray(frames)
                for (i in 0 until frames) {
                    val t = i.toDouble() / sampleRate
                    val u = i.toDouble() / frames
                    // Tiny fading envelope so neither end clicks.
                    val env = if (u < 0.15) u / 0.15 else if (u > 0.6) (1.0 - u) / 0.4 else 1.0
                    val hz = if (u < 0.5) 587.0 else 784.0
                    val fade = env.coerceIn(0.0, 1.0) * (1.0 - (u * 0.45))
                    pcm[i] = (sin(2.0 * Math.PI * hz * t) * 0.09 * fade * Short.MAX_VALUE)
                        .toInt()
                        .toShort()
                }
                val bytes = ByteArray(pcm.size * 2)
                for (i in pcm.indices) {
                    val v = pcm[i].toInt()
                    bytes[i * 2] = (v and 0xff).toByte()
                    bytes[i * 2 + 1] = ((v shr 8) and 0xff).toByte()
                }
                val minBuf = AudioTrack.getMinBufferSize(
                    sampleRate,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val builder = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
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
                    .setBufferSizeInBytes(maxOf(minBuf * 2, bytes.size))
                    .setTransferMode(AudioTrack.MODE_STATIC)
                    .build()
                track = builder
                builder.write(bytes, 0, bytes.size)
                builder.play()
                Thread.sleep(ms.toLong())
                onPlayed?.invoke()
            } catch (e: Exception) {
                Log.w(TAG, "speech: cue failed" + " ($e.javaClass.simpleName)")
            } finally {
                runCatching { track?.stop() }
                runCatching { track?.release() }
            }
        }, "nexus-cue").start()
    }
}
