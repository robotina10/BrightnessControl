// Intel DDC/CI — intentionally not implemented in the MVP (this project
// currently targets Apple Silicon, where the IOAVService path applies).
//
// On Intel Macs, DDC goes through the framebuffer stack instead:
//   1. Find the IOFramebuffer service for the display — via the private
//      CGSServiceForDisplayNumber(), or by iterating IOFRAMEBUFFER_CONFORMSTO
//      services and matching vendor/product/serial from EDID.
//   2. IOFBGetI2CInterfaceCount / IOFBCopyI2CInterfaceForBus
//   3. IOI2CInterfaceOpen → IOI2CSendRequest → IOI2CInterfaceClose
//      preferring kIOI2CDDCciReplyTransactionType.
//   4. Same DDC byte protocol as Arm64DDC (write [0x51, 0x84, 0x03, vcp, hi,
//      lo, chk] style messages, XOR checksums).
//
// Reference implementations: MonitorControl `Support/IntelDDC.swift`,
// kfix/ddcctl. To add support, implement a controller conforming to
// `BrightnessController` and extend `ControllerResolver.resolve` behind an
// `#if arch(x86_64)` check.
