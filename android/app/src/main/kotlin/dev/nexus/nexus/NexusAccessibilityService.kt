package dev.nexus.nexus

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.graphics.Path
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/// Performs the phone's own swipes and Back action for spoken commands.
/// The service only dispatches gestures; it never reads the screen.
class NexusAccessibilityService : AccessibilityService() {
    companion object {
        private const val TAG = "NexusAccessibility"

        @Volatile
        private var instance: NexusAccessibilityService? = null

        fun isRunning(): Boolean = instance != null

        /// Package names / keywords of payment, banking and checkout apps.
        /// Another app's payment page is never touched by a spoken gesture.
        private val paymentWords = listOf(
            "pay", "bank", "wallet", "stripe", "checkout", "billing", "venmo",
            "cashapp", "revolut", "paypal", "vending", "purchase", "store",
        )

        fun isPaymentPackage(pkg: String, ownPackage: String): Boolean {
            if (pkg.isEmpty() || pkg == ownPackage) return false
            val lower = pkg.lowercase()
            return paymentWords.any { lower.contains(it) }
        }

        /// True when the active screen contains a real password field.
        fun containsPasswordField(node: AccessibilityNodeInfo?, depth: Int = 0): Boolean {
            if (node == null || depth > 40) return false
            try {
                if (node.isPassword) return true
                val editable = node.isEditable
                val inputType = node.inputType
                val variation = inputType and InputType.TYPE_MASK_VARIATION
                val classPassword = inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT &&
                    (variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
                        variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD ||
                        variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD)
                if (editable && classPassword) return true
                val cls = node.className?.toString()?.lowercase() ?: ""
                if (editable && cls.contains("password")) return true
                val count = minOf(node.childCount, 80)
                for (i in 0 until count) {
                    if (containsPasswordField(node.getChild(i), depth + 1)) return true
                }
            } catch (_: Exception) {
            }
            return false
        }

        /// Runs one gesture direction: up, down, left, right, top, bottom, back, home.
        /// Returns {ok, message} for the device channel, and logs every call.
        fun perform(context: Context, direction: String): Map<String, Any?> {
            val service = instance
            if (service == null) {
                Log.i(TAG, "gesture refused — accessibility service is off")
                return mapOf(
                    "ok" to false,
                    "message" to
                        "Turn on Nexus in Android accessibility settings so Nexus " +
                        "can swipe the screen.",
                )
            }
            val refusal = service.refusalReason()
            if (refusal != null) {
                Log.i(TAG, "gesture refused — $refusal")
                return mapOf(
                    "ok" to false,
                    "message" to "Nexus won't swipe on a $refusal. Do it yourself.",
                )
            }
            return service.runGesture(direction)
        }
    }

    /// Password fields anywhere and another app's payment page are refused
    /// before any back/home/swipe gesture is dispatched.
    private fun refusalReason(): String? {
        val root = rootInActiveWindow ?: return null
        val pkg = root.packageName?.toString() ?: ""
        if (isPaymentPackage(pkg, packageName)) return "payment page"
        if (containsPasswordField(root)) return "password field"
        return null
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        Log.i(TAG, "accessibility service connected")
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        Log.i(TAG, "accessibility service destroyed")
        super.onDestroy()
    }

    override fun onInterrupt() {}

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}

    private fun runGesture(direction: String): Map<String, Any?> {
        val key = direction.trim().lowercase()
        if (key == "back") {
            val ok = performGlobalAction(GLOBAL_ACTION_BACK)
            Log.i(TAG, if (ok) "gesture back ok" else "gesture back refused")
            return if (ok) {
                mapOf("ok" to true, "message" to "Went back.")
            } else {
                mapOf("ok" to false, "message" to "I couldn't go back on this screen.")
            }
        }
        if (key == "home") {
            val ok = performGlobalAction(GLOBAL_ACTION_HOME)
            Log.i(TAG, if (ok) "gesture home ok" else "gesture home refused")
            return if (ok) {
                mapOf("ok" to true, "message" to "Went home.")
            } else {
                mapOf("ok" to false, "message" to "I couldn't go home on this screen.")
            }
        }
        val metrics = resources.displayMetrics
        val w = metrics.widthPixels.toFloat()
        val h = metrics.heightPixels.toFloat()
        val cx = w / 2f
        val cy = h / 2f
        if (key == "top" || key == "bottom") {
            val up = key == "top"
            val main = Handler(Looper.getMainLooper())
            for (i in 0 until 3) {
                main.postDelayed({
                    val path = Path()
                    if (up) {
                        path.moveTo(cx, h * 0.25f)
                        path.lineTo(cx, h * 0.75f)
                    } else {
                        path.moveTo(cx, h * 0.75f)
                        path.lineTo(cx, h * 0.25f)
                    }
                    val stroke = GestureDescription.StrokeDescription(path, 0, 240)
                    val gesture = GestureDescription.Builder().addStroke(stroke).build()
                    dispatchGesture(gesture, null, null)
                }, i * 320L)
            }
            Log.i(TAG, "gesture scroll to $key ok")
            return mapOf(
                "ok" to true,
                "message" to if (up) "Scrolled to the top." else "Scrolled to the bottom.",
            )
        }
        val path = Path()
        when (key) {
            "up" -> {
                path.moveTo(cx, h * 0.72f)
                path.lineTo(cx, h * 0.28f)
            }
            "down" -> {
                path.moveTo(cx, h * 0.28f)
                path.lineTo(cx, h * 0.72f)
            }
            "left" -> {
                path.moveTo(w * 0.80f, cy)
                path.lineTo(w * 0.20f, cy)
            }
            "right" -> {
                path.moveTo(w * 0.20f, cy)
                path.lineTo(w * 0.80f, cy)
            }
            else -> return mapOf(
                "ok" to false,
                "message" to "I don't know how to swipe $direction.",
            )
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, 280)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        val ok = dispatchGesture(gesture, null, null)
        Log.i(TAG, if (ok) "gesture swipe $key ok" else "gesture swipe $key refused")
        if (!ok) {
            return mapOf("ok" to false, "message" to "I couldn't swipe the screen.")
        }
        return when (key) {
            "up" -> mapOf("ok" to true, "message" to "Scrolled down.")
            "down" -> mapOf("ok" to true, "message" to "Scrolled up.")
            "left" -> mapOf("ok" to true, "message" to "Swiped left.")
            else -> mapOf("ok" to true, "message" to "Swiped right.")
        }
    }
}
