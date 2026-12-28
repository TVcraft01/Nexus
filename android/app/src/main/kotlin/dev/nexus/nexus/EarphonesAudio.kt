package dev.nexus.nexus

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper

/// Reads which audio output routes the phone is using, so the app can tell
/// when earphones are in (wired, USB-C, or Bluetooth).
///
/// Android reports the route, as plain names; what counts as "earphones" is
/// the Dart side's rule, which keeps it testable without an audio stack.
object EarphonesAudio {
    private var callback: AudioDeviceCallback? = null
    private var watcher: ((List<String>) -> Unit)? = null

    /// Names of the phone's current audio output routes.
    fun route(context: Context): List<String> {
        val am = context.applicationContext
            .getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return emptyList()
        val names = LinkedHashSet<String>()
        for (device in am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            names.add(nameOf(device.type))
        }
        return names.toList()
    }

    private fun nameOf(type: Int): String = when (type) {
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired_headset"
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired_headphones"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "usb_headset"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth_sco"
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetooth_a2dp"
        AudioDeviceInfo.TYPE_BLE_HEADSET -> "ble_headset"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
        else -> "other"
    }

    /// Starts reporting route changes: emits the current route at once, then
    /// again whenever an audio device is added or removed (wired plug, USB-C,
    /// Bluetooth connect or disconnect). Replaces any earlier watcher.
    fun start(context: Context, onChange: (List<String>) -> Unit) {
        stop(context)
        val app = context.applicationContext
        watcher = onChange
        val am = app
            .getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return
        val cb = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                watcher?.invoke(route(app))
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                watcher?.invoke(route(app))
            }
        }
        callback = cb
        am.registerAudioDeviceCallback(cb, Handler(Looper.getMainLooper()))
        onChange(route(app))
    }

    /// Stops reporting route changes. Safe to call when not started.
    fun stop(context: Context) {
        val cb = callback
        callback = null
        watcher = null
        if (cb == null) return
        val am = context.applicationContext
            .getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        runCatching { am?.unregisterAudioDeviceCallback(cb) }
    }
}
