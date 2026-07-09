#ifndef BridgingHeader_h
#define BridgingHeader_h

#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/IOKitLib.h>

// ---------------------------------------------------------------------------
// PRIVATE API declarations.
//
// None of these are App Store-safe. All call sites are gated on runtime
// dlsym() probes (see PrivateFrameworks.swift) so a missing symbol on some
// future macOS degrades to software dimming instead of crashing.
// ---------------------------------------------------------------------------

// DisplayServices.framework (private) — brightness for built-in panels and
// Apple external displays (Studio Display, Pro Display XDR, LG UltraFine).
// Same technique as MonitorControl. Returns 0 on success; brightness is 0.0–1.0.
extern int DisplayServicesGetBrightness(CGDirectDisplayID display, float *brightness);
extern int DisplayServicesSetBrightness(CGDirectDisplayID display, float brightness);
extern bool DisplayServicesCanChangeBrightness(CGDirectDisplayID display);
// Notifies the system so Control Center / System Settings sliders stay in sync.
extern void DisplayServicesBrightnessChanged(CGDirectDisplayID display, double brightness);

// CoreDisplay.framework — display metadata (EDID-derived info, IODisplayLocation).
// Used to match DCPAVServiceProxy IORegistry nodes to CGDirectDisplayIDs.
extern CFDictionaryRef CoreDisplay_DisplayCreateInfoDictionary(CGDirectDisplayID display);

// IOAVService (private, Apple Silicon) — raw DDC/CI I2C access to external
// monitors through DCPAVServiceProxy registry nodes.
typedef CFTypeRef IOAVService;
extern IOAVService IOAVServiceCreate(CFAllocatorRef allocator);
extern IOAVService IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(IOAVService service, uint32_t chipAddress, uint32_t offset,
                                   void *outputBuffer, uint32_t outputBufferSize);
extern IOReturn IOAVServiceWriteI2C(IOAVService service, uint32_t chipAddress, uint32_t dataAddress,
                                    void *inputBuffer, uint32_t inputBufferSize);

#endif /* BridgingHeader_h */
