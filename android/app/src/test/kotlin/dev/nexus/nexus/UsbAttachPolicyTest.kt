package dev.nexus.nexus

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UsbAttachPolicyTest {
    @Test
    fun `crafted composite attach with generic interfaces only is rejected`() {
        // Right FTDI IDs, composite with a CDC communications interface (0x02),
        // a CDC data interface (0x0A) and a mass-storage interface (0x08),
        // but no vendor-specific serial interface.
        assertFalse(
            UsbAttachPolicy.isAllowed(
                vendorId = 1027,
                productId = 24577,
                interfaceClasses = listOf(0x02, 0x0A, 0x08),
            ),
        )
        // A vendor-specific class alone with the wrong device ID is rejected.
        assertFalse(
            UsbAttachPolicy.isAllowed(
                vendorId = 0x1234,
                productId = 0x5678,
                interfaceClasses = listOf(0xFF),
            ),
        )
    }

    @Test
    fun `real serial attach with a vendor-specific interface is accepted`() {
        assertTrue(UsbAttachPolicy.isAllowed(6790, 29987, listOf(0xFF)))
        assertTrue(UsbAttachPolicy.isAllowed(4292, 60000, listOf(0xFF)))
        assertTrue(UsbAttachPolicy.isAllowed(1027, 24577, listOf(0xFF)))
        assertTrue(UsbAttachPolicy.isAllowed(1659, 8963, listOf(0xFF)))
        // A composite device with another interface is accepted because it
        // exposes the allowed serial ID on a vendor-specific interface.
        assertTrue(UsbAttachPolicy.isAllowed(1027, 24577, listOf(0xFF, 0x02, 0x0A)))
    }
}
