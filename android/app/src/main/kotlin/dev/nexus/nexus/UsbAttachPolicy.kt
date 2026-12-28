package dev.nexus.nexus

/// The USB attach rule shared by MainActivity and its JVM tests.
///
/// A device must have one of the four supported bridge vendor/product IDs and
/// expose at least one vendor-specific interface (class 0xFF). Composite
/// devices are accepted only when that vendor-specific serial interface is
/// present; a generic interface alone never opens Nexus.
object UsbAttachPolicy {
    private val allowedDevices: Set<Pair<Int, Int>> = setOf(
        6790 to 29987,   // CH340/CH341
        4292 to 60000,   // CP2102/CP2104
        1027 to 24577,   // FTDI FT232R
        1659 to 8963,    // PL2303
    )

    fun isAllowed(
        vendorId: Int,
        productId: Int,
        interfaceClasses: List<Int>,
    ): Boolean {
        if (!allowedDevices.contains(vendorId to productId)) return false
        return interfaceClasses.any { it == 0xFF }
    }
}
