/*
 * cc-wired-hook.m  –  v6 "provider-queue-injection"
 *
 * DYLD_INSERT_LIBRARIES hook for ContinuityCaptureAgent.
 *
 * Phase 1: Swizzle wired/usable → YES on transport devices.
 * Phase 2: Hook shouldReportDevice: → YES so rapportd never filters.
 * Phase 3: Hook initWithQueue: on DiscoverySession to capture the singleton.
 * Phase 4: USB poll → provider-queue device injection:
 *   - Build RPRemoteDisplayDevice + transport device
 *   - Insert into DiscoverySession._availableClientDeviceByIdentifiers
 *   - Trigger KVO + provider.updateState on the PROVIDER queue
 *   - Fallback: createCompositeDeviceWithTransportDevice: on provider queue
 *
 * KEY INSIGHT: The discovery queue (com.apple.continuitycapture.discoverysession)
 * is permanently blocked on rapportd XPC. The provider queue IS active.
 *
 * Compile:
 *   clang -arch x86_64 -dynamiclib -fno-objc-arc \
 *         -framework Foundation -framework IOKit \
 *         -o cc-wired-hook.dylib cc-wired-hook.m
 */

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <IOKit/IOKitLib.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#include <mach/mach_time.h>

typedef struct {
    long long major;
    long long minor;
    long long patch;
} CCHookVersion;

#pragma mark ─── globals ───

static id g_discoverySession = nil;   /* CMContinuityCaptureDiscoverySession */
static id g_provider         = nil;   /* CMContinuityCaptureProvider         */
static BOOL g_deviceInjected = NO;
static dispatch_source_t g_pollTimer = nil;
static NSMutableSet *_dumpedClasses  = nil;

/* ─── Frame pump globals ─── */
static dispatch_source_t g_framePumpTimer = nil;
static id g_publishedStream = nil;  /* CMIOExtensionStream used by the provider */
static BOOL g_framePumpRunning = NO;

#pragma mark ─── helpers ───

static void hlog(NSString *msg) {
    NSLog(@"[cc-wired-hook] %@", msg);
}

static id ensure_transport_active_stream(id transport, long long entity);
static id bind_video_stream_to_transport(id stream);
static id find_provider(void);

/* Read an object ivar by name. Returns nil if ivar not found. */
static id get_ivar_obj(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

/* Write an object ivar by name (MRC: caller must manage retain). */
static BOOL set_ivar_obj(id obj, const char *name, id value) {
    if (!obj) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return NO;
    object_setIvar(obj, iv, value);
    return YES;
}

/* Write a BOOL (char-typed) ivar by name. */
static BOOL set_ivar_bool(id obj, const char *name, BOOL value) {
    if (!obj) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return NO;
    ptrdiff_t off = ivar_getOffset(iv);
    *((char *)(__bridge void *)obj + off) = value ? 1 : 0;
    return YES;
}

/* Write a uint64_t (Q-typed) ivar by name. */
static BOOL set_ivar_uint64(id obj, const char *name, uint64_t value) {
    if (!obj) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return NO;
    ptrdiff_t off = ivar_getOffset(iv);
    *((uint64_t *)((char *)(__bridge void *)obj + off)) = value;
    return YES;
}

static id create_control(NSString *name, id value, long long entity, CCHookVersion version) {
    Class controlCls = objc_getClass("CMContinuityCaptureControl");
    SEL initSel = @selector(initWithName:attributes:entity:minimumSupportedVersion:value:);
    if (!controlCls || ![controlCls instancesRespondToSelector:initSel]) return nil;

    id control = nil;
    @try {
        control = ((id(*)(id, SEL, id, id, long long, CCHookVersion, id))objc_msgSend)(
            [controlCls alloc], initSel, name, @{}, entity, version, value);
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[inject] control init for %@ threw: %@", name, e]);
    }

    if (control) {
        set_ivar_obj(control, "_class", NSStringFromClass([value class]));
    }
    return control;
}

/* Dump every method, property and ivar of a class (once per class). */
static void dump_class(Class cls) {
    if (!cls) return;
    if (!_dumpedClasses) _dumpedClasses = [[NSMutableSet alloc] init];
    NSString *name = NSStringFromClass(cls);
    if ([_dumpedClasses containsObject:name]) return;
    [_dumpedClasses addObject:name];

    hlog([NSString stringWithFormat:@"=== class dump: %@ ===", name]);

    unsigned int mc = 0;
    Method *methods = class_copyMethodList(cls, &mc);
    for (unsigned int i = 0; i < mc; i++) {
        SEL s = method_getName(methods[i]);
        const char *enc = method_getTypeEncoding(methods[i]);
        hlog([NSString stringWithFormat:@"  method: %s  (%s)", sel_getName(s), enc ?: "?"]);
    }
    free(methods);

    unsigned int pc = 0;
    objc_property_t *props = class_copyPropertyList(cls, &pc);
    for (unsigned int i = 0; i < pc; i++) {
        hlog([NSString stringWithFormat:@"  prop : %s  (%s)",
              property_getName(props[i]), property_getAttributes(props[i]) ?: "?"]);
    }
    free(props);

    unsigned int ic = 0;
    Ivar *ivars = class_copyIvarList(cls, &ic);
    for (unsigned int i = 0; i < ic; i++) {
        hlog([NSString stringWithFormat:@"  ivar : %s  (%s)",
              ivar_getName(ivars[i]) ?: "?", ivar_getTypeEncoding(ivars[i]) ?: "?"]);
    }
    free(ivars);
    hlog([NSString stringWithFormat:@"=== end %@ (%u methods, %u props, %u ivars) ===",
          name, mc, pc, ic]);
}

#pragma mark ─── Phase 1: wired / usable swizzle ───

static BOOL hooked_return_yes(id self, SEL _cmd) { return YES; }
static void hooked_return_void(id self, SEL _cmd) {
    hlog([NSString stringWithFormat:@"Swallowed -%s", sel_getName(_cmd)]);
}

static void hooked_return_void_bool(id self, SEL _cmd, BOOL arg) {
    hlog([NSString stringWithFormat:@"Swallowed -%s arg=%d", sel_getName(_cmd), arg]);
}

static void swizzle_to_yes(Class cls, SEL sel, const char *label) {
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        method_setImplementation(m, (IMP)hooked_return_yes);
        hlog([NSString stringWithFormat:@"Swizzled -%s → YES", label]);
    }
}

static void swizzle_to_void(Class cls, SEL sel, const char *label) {
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        method_setImplementation(m, (IMP)hooked_return_void);
        hlog([NSString stringWithFormat:@"Swizzled -%s → no-op", label]);
    }
}

static void swizzle_to_void_bool(Class cls, SEL sel, const char *label) {
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        method_setImplementation(m, (IMP)hooked_return_void_bool);
        hlog([NSString stringWithFormat:@"Swizzled -%s → no-op", label]);
    }
}

#pragma mark ─── Phase 2: shouldReportDevice: → YES ───

static BOOL hooked_shouldReportDevice(id self, SEL _cmd, id device) {
    hlog([NSString stringWithFormat:@"[shouldReport] device=%@ → forced YES",
          device ? [device description] : @"nil"]);
    return YES;
}

#pragma mark ─── Phase 3: instance-capture hooks ───

static IMP g_origDiscoverySessionInit = NULL;
static IMP g_origStartSession = NULL;
static IMP g_origStartSessionPrivate = NULL;
static IMP g_origVideoStreamSetupControls = NULL;
static IMP g_origVideoStreamSetupProprietaryDefaultsHandlers = NULL;
static IMP g_origVideoStreamSetValueForControl = NULL;
static IMP g_origVideoStreamSetStreamProperties = NULL;
static IMP g_origVideoStreamSetStreamPropertiesPrivate = NULL;
static IMP g_origVideoDeviceSetValueForControl = NULL;
static IMP g_origVideoStreamInit = NULL;
static IMP g_origVideoStreamCreateFormatToPublish = NULL;
static IMP g_origTransportSetValueForControl = NULL;
static IMP g_origTransportStartStream = NULL;
static IMP g_origTransportStartStreamPrivate = NULL;
static IMP g_origTransportActiveStreamForIdentifier = NULL;

static id hooked_discoverySessionInit(id self, SEL _cmd, id queue) {
    /* Call original initWithQueue: */
    self = ((id(*)(id, SEL, id))g_origDiscoverySessionInit)(self, _cmd, queue);
    if (self) {
        g_discoverySession = self;  /* NOT retained — singleton lives forever */
        hlog([NSString stringWithFormat:
              @"[capture] DiscoverySession captured: %p", self]);
    }
    return self;
}

static BOOL hooked_startSession(id self, SEL _cmd, id device,
                                long long transportType,
                                BOOL validateTransport,
                                BOOL initiatedOnCommunalDevice,
                                id *outError) {
    hlog([NSString stringWithFormat:
          @"[startSession] forcing validateTransport NO for %@", device ?: @"nil"]);
    return ((BOOL(*)(id, SEL, id, long long, BOOL, BOOL, id *))g_origStartSession)(
        self, _cmd, device, transportType, NO, initiatedOnCommunalDevice, outError);
}

static BOOL hooked_startSessionPrivate(id self, SEL _cmd, id device,
                                       long long transportType,
                                       BOOL validateTransport,
                                       BOOL initiatedOnCommunalDevice,
                                       id *outError) {
    hlog([NSString stringWithFormat:
          @"[_startSession] forcing validateTransport NO for %@", device ?: @"nil"]);
    return ((BOOL(*)(id, SEL, id, long long, BOOL, BOOL, id *))g_origStartSessionPrivate)(
        self, _cmd, device, transportType, NO, initiatedOnCommunalDevice, outError);
}

static void ensure_manual_framing_stream_control(id stream) {
    if (!stream) return;

    id controlMap = get_ivar_obj(stream, "_cmControlByName");
    NSMutableDictionary *mutableControlMap = nil;
    if ([controlMap isKindOfClass:[NSMutableDictionary class]]) {
        mutableControlMap = (NSMutableDictionary *)controlMap;
    } else if (controlMap) {
        mutableControlMap = [controlMap mutableCopy];
        set_ivar_obj(stream, "_cmControlByName", mutableControlMap);
    } else {
        mutableControlMap = [[NSMutableDictionary alloc] init];
        set_ivar_obj(stream, "_cmControlByName", mutableControlMap);
    }

    NSString *controlName = @"CMContinuityCaptureControlNameManualFramingDeviceType";
    if ([mutableControlMap objectForKey:controlName]) return;

    id device = get_ivar_obj(stream, "_device");
    long long entity = 1;
    if (device && [device respondsToSelector:@selector(entity)]) {
        @try {
            entity = ((long long(*)(id, SEL))objc_msgSend)(device, @selector(entity));
        } @catch (NSException *e) {}
    }

    CCHookVersion version = {1, 0, 0};
    id control = create_control(controlName, @0, entity, version);
    if (control) {
        [mutableControlMap setObject:control forKey:controlName];
        hlog(@"[stream] inserted ManualFramingDeviceType into _cmControlByName");
    }
}

static void hooked_videoStreamSetupControls(id self, SEL _cmd) {
    ((void(*)(id, SEL))g_origVideoStreamSetupControls)(self, _cmd);
    ensure_manual_framing_stream_control(self);
}

static id create_cmio_stream_format(id continuityFormat);

static id hooked_videoStreamInit(id self, SEL _cmd, id device, id streamFormats, id deviceID, id queue) {
    self = ((id(*)(id, SEL, id, id, id, id))g_origVideoStreamInit)(self, _cmd, device, streamFormats, deviceID, queue);
    if (device) {
        set_ivar_bool(device, "_ignoreSendingInvalidFrames", YES);
    }

    if ([streamFormats respondsToSelector:@selector(count)]) {
        NSMutableArray *extensionStreamFormats = [NSMutableArray array];
        for (id continuityFormat in streamFormats) {
            id publishedFormat = create_cmio_stream_format(continuityFormat);
            if (publishedFormat) {
                [extensionStreamFormats addObject:publishedFormat];
            }
        }
        if ([extensionStreamFormats count] > 0) {
            set_ivar_obj(self, "_extensionStreamFormats", extensionStreamFormats);
        }
    }
    ensure_manual_framing_stream_control(self);
    return self;
}

static id create_cmio_stream_format(id continuityFormat) {
    if (!continuityFormat) return nil;

    Class cmioStreamFormatCls = objc_getClass("CMIOExtensionStreamFormat");
    SEL initSel = @selector(initWithFormatDescription:maxFrameDuration:minFrameDuration:validFrameDurations:);
    if (!cmioStreamFormatCls || ![cmioStreamFormatCls instancesRespondToSelector:initSel]) {
        return nil;
    }

    CMFormatDescriptionRef formatDescription = NULL;
    unsigned int minFrameRate = 0;
    unsigned int maxFrameRate = 0;

    @try {
        if ([continuityFormat respondsToSelector:@selector(formatDescription)]) {
            formatDescription = ((CMFormatDescriptionRef(*)(id, SEL))objc_msgSend)(continuityFormat, @selector(formatDescription));
        }
        if ([continuityFormat respondsToSelector:@selector(minFrameRate)]) {
            minFrameRate = ((unsigned int(*)(id, SEL))objc_msgSend)(continuityFormat, @selector(minFrameRate));
        }
        if ([continuityFormat respondsToSelector:@selector(maxFrameRate)]) {
            maxFrameRate = ((unsigned int(*)(id, SEL))objc_msgSend)(continuityFormat, @selector(maxFrameRate));
        }
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[video-stream] format bridge probe threw: %@", e]);
        return nil;
    }

    if (!formatDescription) return nil;

    if (minFrameRate == 0) minFrameRate = maxFrameRate ?: 30U;
    if (maxFrameRate == 0) maxFrameRate = minFrameRate ?: 30U;

    CMTime maxFrameDuration = CMTimeMake(1, (int32_t)minFrameRate);
    CMTime minFrameDuration = CMTimeMake(1, (int32_t)maxFrameRate);

    id publishedFormat = nil;
    @try {
        publishedFormat = ((id(*)(id, SEL, CMFormatDescriptionRef, CMTime, CMTime, id))objc_msgSend)(
            [cmioStreamFormatCls alloc], initSel,
            formatDescription,
            maxFrameDuration,
            minFrameDuration,
            nil);
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[video-stream] CMIO format bridge threw: %@", e]);
    }

    return publishedFormat;
}

static id property_value_for_name(NSDictionary *properties, NSString *wantedName) {
    if (![properties isKindOfClass:[NSDictionary class]] || !wantedName) return nil;

    id directValue = [properties objectForKey:wantedName];
    if (directValue) return directValue;

    for (id key in properties) {
        NSString *keyName = nil;
        @try {
            keyName = [key isKindOfClass:[NSString class]] ? (NSString *)key : [key description];
        } @catch (NSException *e) {}
        if ([keyName isEqualToString:wantedName]) {
            return [properties objectForKey:key];
        }
    }

    return nil;
}

static id bind_video_stream_to_transport(id stream) {
    if (!stream) return nil;

    id device = get_ivar_obj(stream, "_device");
    if (!device) return nil;

    id transport = get_ivar_obj(device, "_transportDevice");
    if (!transport && [device respondsToSelector:@selector(transportDevice)]) {
        @try {
            transport = ((id(*)(id, SEL))objc_msgSend)(device, @selector(transportDevice));
        } @catch (NSException *e) {}
    }
    if (!transport) return nil;

    long long entity = 1;
    if ([device respondsToSelector:@selector(entity)]) {
        @try {
            entity = ((long long(*)(id, SEL))objc_msgSend)(device, @selector(entity));
        } @catch (NSException *e) {}
    }

    id transportStream = ensure_transport_active_stream(transport, entity);
    if (transportStream) {
        set_ivar_obj(device, "_transportStream", transportStream);
        set_ivar_bool(device, "_hasStreamIntent", YES);
        set_ivar_bool(transport, "_streamIntent", YES);
        hlog([NSString stringWithFormat:@"[video-stream] bound device=%@ to transportStream=%@",
              device, transportStream]);
    }

    return transportStream;
}

static id hooked_videoStreamCreateFormatToPublish(id self, SEL _cmd, id continuityFormat) {
    id publishedFormat = create_cmio_stream_format(continuityFormat);
    if (publishedFormat) {
        hlog([NSString stringWithFormat:@"[video-stream] bridged %@ to %@",
              continuityFormat, publishedFormat]);
        return publishedFormat;
    }

    return ((id(*)(id, SEL, id))g_origVideoStreamCreateFormatToPublish)(self, _cmd, continuityFormat);
}

static BOOL video_stream_apply_properties(id self, NSDictionary *properties) {
    if (![properties isKindOfClass:[NSDictionary class]]) return NO;

    BOOL handled = NO;
    NSNumber *activeFormatIndex = property_value_for_name(properties, @"CMIOExtensionPropertyStreamActiveFormatIndex");
    if ([activeFormatIndex respondsToSelector:@selector(unsignedLongLongValue)]) {
        uint64_t index = [activeFormatIndex unsignedLongLongValue];
        set_ivar_uint64(self, "_activeFormatIndex", index);
        bind_video_stream_to_transport(self);
        handled = YES;
        hlog([NSString stringWithFormat:@"[video-stream] applied activeFormatIndex=%llu", index]);
    }

    id maxFrameDuration = property_value_for_name(properties, @"CMIOExtensionPropertyStreamMaxFrameDuration");
    if (maxFrameDuration) {
        bind_video_stream_to_transport(self);
        handled = YES;
        hlog([NSString stringWithFormat:@"[video-stream] accepted maxFrameDuration=%@", maxFrameDuration]);
    }

    return handled;
}

static BOOL hooked_videoStreamSetStreamProperties(id self, SEL _cmd, id properties, id *outError) {
    if (video_stream_apply_properties(self, properties)) {
        if (outError) *outError = nil;
        return YES;
    }
    return ((BOOL(*)(id, SEL, id, id *))g_origVideoStreamSetStreamProperties)(self, _cmd, properties, outError);
}

static BOOL hooked_videoStreamSetStreamPropertiesPrivate(id self, SEL _cmd, id properties, id *outError) {
    if (video_stream_apply_properties(self, properties)) {
        if (outError) *outError = nil;
        return YES;
    }
    return ((BOOL(*)(id, SEL, id, id *))g_origVideoStreamSetStreamPropertiesPrivate)(self, _cmd, properties, outError);
}

static void hooked_videoStreamSetupProprietaryDefaultsHandlers(id self, SEL _cmd, id deviceID) {
    hlog(@"[video-stream] skipping setupProprietaryDefaultsHandlersWithDeviceID:");
    ensure_manual_framing_stream_control(self);
}

static void hooked_videoStreamSetValueForControl(id self, SEL _cmd, id control, id completion) {
    NSString *name = nil;
    @try {
        if (control && [control respondsToSelector:@selector(name)]) {
            name = ((id(*)(id, SEL))objc_msgSend)(control, @selector(name));
        }
    } @catch (NSException *e) {}

    if ([name isEqualToString:@"CMContinuityCaptureControlNameManualFramingDeviceType"]) {
        ensure_manual_framing_stream_control(self);

        id controlMap = get_ivar_obj(self, "_cmControlByName");
        id existingControl = [controlMap objectForKey:name];
        if (existingControl && [existingControl respondsToSelector:@selector(setValue:)]) {
            @try {
                id value = ((id(*)(id, SEL))objc_msgSend)(control, @selector(value));
                ((void(*)(id, SEL, id))objc_msgSend)(existingControl, @selector(setValue:), value);
                hlog([NSString stringWithFormat:@"[video-stream] applied ManualFramingDeviceType=%@", value]);
            } @catch (NSException *e) {
                hlog([NSString stringWithFormat:@"[video-stream] manual framing setValue threw: %@", e]);
            }
        }

        if (completion) {
            @try {
                ((void(^)(id))completion)(nil);
            } @catch (NSException *e) {
                hlog([NSString stringWithFormat:@"[video-stream] manual framing completion threw: %@", e]);
            }
        }
        return;
    }

    ((void(*)(id, SEL, id, id))g_origVideoStreamSetValueForControl)(self, _cmd, control, completion);
}

static void hooked_videoDeviceSetValueForControl(id self, SEL _cmd, id control, id completion) {
    NSString *name = nil;
    @try {
        if (control && [control respondsToSelector:@selector(name)]) {
            name = ((id(*)(id, SEL))objc_msgSend)(control, @selector(name));
        }
    } @catch (NSException *e) {}

    if ([name isEqualToString:@"CMContinuityCaptureControlNameManualFramingDeviceType"]) {
        long long value = 0;
        @try {
            id controlValue = ((id(*)(id, SEL))objc_msgSend)(control, @selector(value));
            if ([controlValue respondsToSelector:@selector(longLongValue)]) {
                value = ((long long(*)(id, SEL))objc_msgSend)(controlValue, @selector(longLongValue));
            }
        } @catch (NSException *e) {}

        hlog([NSString stringWithFormat:@"[video-device] handling ManualFramingDeviceType=%lld", value]);
        @try {
            ((void(*)(id, SEL, long long))objc_msgSend)(self,
                                                        @selector(_handleManualFramingDeviceTypeUpdate:),
                                                        value);
        } @catch (NSException *e) {
            hlog([NSString stringWithFormat:@"[video-device] manual framing update threw: %@", e]);
        }

        if (completion) {
            @try {
                ((void(^)(id))completion)(nil);
            } @catch (NSException *e) {
                hlog([NSString stringWithFormat:@"[video-device] manual framing completion threw: %@", e]);
            }
        }
        return;
    }

    ((void(*)(id, SEL, id, id))g_origVideoDeviceSetValueForControl)(self, _cmd, control, completion);
}

#pragma mark ─── Frame pump ───

/*
 * Find the CMIOExtensionStream that the provider published.
 * Walk provider → devices → streams to find our injected stream.
 */
static id find_published_extension_stream(void) {
    if (g_publishedStream) return g_publishedStream;

    id provider = find_provider();
    if (!provider) return nil;

    /* provider._devices is an array of CMIOExtensionDevice */
    id devices = nil;
    @try {
        if ([provider respondsToSelector:@selector(devices)]) {
            devices = ((id(*)(id, SEL))objc_msgSend)(provider, @selector(devices));
        }
    } @catch (NSException *e) {}

    if (!devices) {
        devices = get_ivar_obj(provider, "_devices");
    }

    for (id device in devices) {
        id streams = nil;
        @try {
            if ([device respondsToSelector:@selector(streams)]) {
                streams = ((id(*)(id, SEL))objc_msgSend)(device, @selector(streams));
            }
        } @catch (NSException *e) {}
        if (!streams) streams = get_ivar_obj(device, "_streams");

        for (id stream in streams) {
            /* Check if this stream has our device UUID in its streamID */
            NSString *streamID = nil;
            @try {
                if ([stream respondsToSelector:@selector(streamID)]) {
                    streamID = ((id(*)(id, SEL))objc_msgSend)(stream, @selector(streamID));
                }
            } @catch (NSException *e) {}

            if (streamID) {
                hlog([NSString stringWithFormat:@"[frame-pump] found extension stream: %@ id=%@",
                      stream, streamID]);
                g_publishedStream = stream;
                return stream;
            }
        }
    }
    return nil;
}

/*
 * Generate a CVPixelBuffer with a solid green test pattern (NV12 format).
 */
static CVPixelBufferRef create_test_frame(int width, int height) {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVPixelBufferRef pixelBuffer = NULL;
    CVReturn status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width, height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,  /* NV12 = '420v' */
        (__bridge CFDictionaryRef)attrs,
        &pixelBuffer);

    if (status != kCVReturnSuccess || !pixelBuffer) {
        hlog([NSString stringWithFormat:@"[frame-pump] CVPixelBufferCreate failed: %d", status]);
        return NULL;
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, 0);

    /* Y plane: 149 = green in BT.601 */
    void *yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    size_t yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);
    memset(yBase, 149, yStride * yHeight);

    /* UV plane: U=43 V=21 for green */
    void *uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    size_t uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1);
    uint8_t *uvPtr = (uint8_t *)uvBase;
    for (size_t row = 0; row < uvHeight; row++) {
        for (size_t col = 0; col < uvStride; col += 2) {
            uvPtr[row * uvStride + col]     = 43;   /* Cb (U) */
            uvPtr[row * uvStride + col + 1] = 21;   /* Cr (V) */
        }
    }

    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
    return pixelBuffer;
}

static void start_frame_pump(void) {
    if (g_framePumpRunning) return;
    g_framePumpRunning = YES;

    hlog(@"[frame-pump] Starting frame pump — generating test frames at 30 fps");

    dispatch_queue_t pumpQueue = dispatch_queue_create("com.hook.frame-pump", DISPATCH_QUEUE_SERIAL);
    g_framePumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, pumpQueue);

    /* 30 fps = ~33.3ms interval */
    dispatch_source_set_timer(g_framePumpTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(NSEC_PER_SEC / 30),
                              (uint64_t)(NSEC_PER_MSEC));

    __block uint64_t frameCount = 0;

    dispatch_source_set_event_handler(g_framePumpTimer, ^{
        @autoreleasepool {
            id stream = find_published_extension_stream();
            if (!stream) {
                if (frameCount == 0) {
                    hlog(@"[frame-pump] No published stream found yet, waiting...");
                }
                return;
            }

            /* Use sendSampleBuffer:discontinuity:hostTimeInNanoseconds: */
            SEL sendSel = @selector(sendSampleBuffer:discontinuity:hostTimeInNanoseconds:);
            if (![stream respondsToSelector:sendSel]) {
                if (frameCount == 0) {
                    hlog([NSString stringWithFormat:@"[frame-pump] Stream %@ does not respond to sendSampleBuffer",
                          [stream class]]);
                }
                return;
            }

            /* Create test frame — use 1280x720 */
            CVPixelBufferRef pixelBuffer = create_test_frame(1280, 720);
            if (!pixelBuffer) return;

            /* Create CMSampleBuffer from CVPixelBuffer */
            CMVideoFormatDescriptionRef formatDesc = NULL;
            OSStatus fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                kCFAllocatorDefault, pixelBuffer, &formatDesc);
            if (fmtStatus != noErr || !formatDesc) {
                hlog([NSString stringWithFormat:@"[frame-pump] format desc failed: %d", (int)fmtStatus]);
                CVPixelBufferRelease(pixelBuffer);
                return;
            }

            uint64_t hostTimeNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

            CMSampleTimingInfo timing = {
                .duration = CMTimeMake(1, 30),
                .presentationTimeStamp = CMTimeMake(frameCount, 30),
                .decodeTimeStamp = kCMTimeInvalid,
            };

            CMSampleBufferRef sampleBuffer = NULL;
            OSStatus sbStatus = CMSampleBufferCreateForImageBuffer(
                kCFAllocatorDefault,
                pixelBuffer,
                true,   /* dataReady */
                NULL,   /* makeDataReadyCallback */
                NULL,   /* makeDataReadyRefcon */
                formatDesc,
                &timing,
                &sampleBuffer);

            CFRelease(formatDesc);
            CVPixelBufferRelease(pixelBuffer);

            if (sbStatus != noErr || !sampleBuffer) {
                hlog([NSString stringWithFormat:@"[frame-pump] CMSampleBuffer failed: %d", (int)sbStatus]);
                return;
            }

            /* Push the frame */
            @try {
                /* discontinuity flags: 1 = time discontinuity, 0 = none */
                uint64_t discontinuity = (frameCount == 0) ? 1 : 0;
                ((void(*)(id, SEL, CMSampleBufferRef, uint64_t, uint64_t))
                    objc_msgSend)(stream, sendSel, sampleBuffer, discontinuity, hostTimeNs);
            } @catch (NSException *e) {
                if (frameCount < 5) {
                    hlog([NSString stringWithFormat:@"[frame-pump] sendSampleBuffer threw: %@", e]);
                }
            }

            CFRelease(sampleBuffer);
            frameCount++;

            if (frameCount == 1) {
                hlog(@"[frame-pump] First frame sent!");
            } else if (frameCount % 300 == 0) {
                hlog([NSString stringWithFormat:@"[frame-pump] %llu frames sent", frameCount]);
            }
        }
    });

    dispatch_resume(g_framePumpTimer);
}

static void hooked_videoDevicePostAction(id self, SEL _cmd,
                                         unsigned long long actionType,
                                         id event,
                                         unsigned long long option) {
    hlog([NSString stringWithFormat:@"[video-device] postAction type=%llu option=%llu event=%@",
          actionType, option, event ?: @"nil"]);

    /* If this is a start-stream event, start the frame pump */
    if (event && [[event description] containsString:@"StartStream"]) {
        start_frame_pump();
    }
}

static void hooked_transportSetValueForControl(id self, SEL _cmd, id control, id completion) {
    NSString *name = nil;
    @try {
        if (control && [control respondsToSelector:@selector(name)]) {
            name = ((id(*)(id, SEL))objc_msgSend)(control, @selector(name));
        }
    } @catch (NSException *e) {}

    hlog([NSString stringWithFormat:@"[transport] swallowing control %@", name ?: @"<unknown>"]);
    if (completion) {
        @try {
            ((void(^)(id))completion)(nil);
        } @catch (NSException *e) {
            hlog([NSString stringWithFormat:@"[transport] control completion threw: %@", e]);
        }
    }
}

static id create_synthetic_transport_stream(id transport, long long entity) {
    Class rpStreamSessionCls = objc_getClass("RPStreamSession");
    Class rapportStreamCls = objc_getClass("CMContinuityCaptureTransportDeviceRapportStream");
    if (!rpStreamSessionCls || !rapportStreamCls) return nil;

    id session = nil;
    @try {
        session = [[rpStreamSessionCls alloc] init];
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[transport] RPStreamSession init threw: %@", e]);
        return nil;
    }

    NSUUID *streamUUID = [NSUUID UUID];
    NSString *deviceID = nil;
    id deviceUUID = get_ivar_obj(transport, "_deviceUUID");
    if ([deviceUUID isKindOfClass:[NSUUID class]]) {
        deviceID = [(NSUUID *)deviceUUID UUIDString];
    }
    if (!deviceID) deviceID = @"synthetic-device";

    NSString *streamID = [NSString stringWithFormat:@"%@-entity-%lld", deviceID, entity];
    id queue = get_ivar_obj(transport, "_queue");
    if (!queue) queue = dispatch_queue_create("com.hook.synthetic-rpstream", DISPATCH_QUEUE_SERIAL);

    @try {
        if ([session respondsToSelector:@selector(setStreamID:)]) {
            ((void(*)(id, SEL, id))objc_msgSend)(session, @selector(setStreamID:), streamID);
        }
        if ([session respondsToSelector:@selector(setServiceType:)]) {
            ((void(*)(id, SEL, id))objc_msgSend)(session, @selector(setServiceType:), @"com.apple.continuitycapture.synthetic");
        }
        if ([session respondsToSelector:@selector(setDispatchQueue:)]) {
            ((void(*)(id, SEL, id))objc_msgSend)(session, @selector(setDispatchQueue:), queue);
        }
        if ([session respondsToSelector:@selector(setNwClientID:)]) {
            ((void(*)(id, SEL, id))objc_msgSend)(session, @selector(setNwClientID:), streamUUID);
        }
        if ([session respondsToSelector:@selector(setServerMode:)]) {
            ((void(*)(id, SEL, BOOL))objc_msgSend)(session, @selector(setServerMode:), NO);
        }
        if ([session respondsToSelector:@selector(setStreamType:)]) {
            ((void(*)(id, SEL, int))objc_msgSend)(session, @selector(setStreamType:), 1);
        }
        if ([session respondsToSelector:@selector(setStreamFlags:)]) {
            ((void(*)(id, SEL, unsigned int))objc_msgSend)(session, @selector(setStreamFlags:), 0);
        }
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[transport] RPStreamSession setup threw: %@", e]);
    }

    id transportStream = nil;
    @try {
        transportStream = ((id(*)(id, SEL, id))objc_msgSend)(
            [rapportStreamCls alloc], @selector(initWithRapportStream:), session);
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[transport] rapport stream init threw: %@", e]);
        return nil;
    }

    if (transportStream) {
        set_ivar_uint64(transportStream, "_entity", (uint64_t)entity);
        hlog([NSString stringWithFormat:@"[transport] created synthetic active stream id=%@ uuid=%@ entity=%lld",
              streamID, streamUUID, entity]);
    }
    return transportStream;
}

static id ensure_transport_active_stream(id transport, long long entity) {
    if (!transport) return nil;

    id activeStreams = get_ivar_obj(transport, "_activeStreams");
    NSMutableDictionary *mutableActiveStreams = nil;
    if ([activeStreams isKindOfClass:[NSMutableDictionary class]]) {
        mutableActiveStreams = (NSMutableDictionary *)activeStreams;
    } else if (activeStreams) {
        mutableActiveStreams = [activeStreams mutableCopy];
        set_ivar_obj(transport, "_activeStreams", mutableActiveStreams);
    } else {
        mutableActiveStreams = [[NSMutableDictionary alloc] init];
        set_ivar_obj(transport, "_activeStreams", mutableActiveStreams);
    }

    NSNumber *key = @(entity);
    id stream = [mutableActiveStreams objectForKey:key];
    if (stream) return stream;

    stream = create_synthetic_transport_stream(transport, entity);
    if (!stream) return nil;

    [mutableActiveStreams setObject:stream forKey:key];
    @try {
        if ([stream respondsToSelector:@selector(streamIdentifier)]) {
            id streamIdentifier = ((id(*)(id, SEL))objc_msgSend)(stream, @selector(streamIdentifier));
            if (streamIdentifier) [mutableActiveStreams setObject:stream forKey:streamIdentifier];
        }
        if ([stream respondsToSelector:@selector(streamUUID)]) {
            id streamUUID = ((id(*)(id, SEL))objc_msgSend)(stream, @selector(streamUUID));
            if (streamUUID) {
                [mutableActiveStreams setObject:stream forKey:streamUUID];
                if ([streamUUID respondsToSelector:@selector(UUIDString)]) {
                    id uuidString = ((id(*)(id, SEL))objc_msgSend)(streamUUID, @selector(UUIDString));
                    if (uuidString) [mutableActiveStreams setObject:stream forKey:uuidString];
                }
            }
        }
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[transport] failed to index synthetic stream: %@", e]);
    }

    @try {
        if ([transport respondsToSelector:@selector(addStream:)]) {
            ((void(*)(id, SEL, id))objc_msgSend)(transport, @selector(addStream:), stream);
        }
    } @catch (NSException *e) {
        hlog([NSString stringWithFormat:@"[transport] addStream threw: %@", e]);
    }
    return stream;
}

static long long entity_from_stream_target(id target) {
    if (target && [target respondsToSelector:@selector(entity)]) {
        @try {
            return ((long long(*)(id, SEL))objc_msgSend)(target, @selector(entity));
        } @catch (NSException *e) {}
    }
    return 1;
}

static void hooked_transportStartStream(id self, SEL _cmd, id target, unsigned long long option, id completion) {
    long long entity = entity_from_stream_target(target);
    ensure_transport_active_stream(self, entity);
    hlog([NSString stringWithFormat:@"[transport] startStream target=%@ option=%llu entity=%lld active=%@",
          target, option, entity, get_ivar_obj(self, "_activeStreams")]);
    ((void(*)(id, SEL, id, unsigned long long, id))g_origTransportStartStream)(self, _cmd, target, option, completion);
}

static void hooked_transportStartStreamPrivate(id self, SEL _cmd, id target, unsigned long long option, id completion) {
    long long entity = entity_from_stream_target(target);
    ensure_transport_active_stream(self, entity);
    hlog([NSString stringWithFormat:@"[transport] _startStream target=%@ option=%llu entity=%lld active=%@",
          target, option, entity, get_ivar_obj(self, "_activeStreams")]);
    ((void(*)(id, SEL, id, unsigned long long, id))g_origTransportStartStreamPrivate)(self, _cmd, target, option, completion);
}

static id hooked_transportActiveStreamForIdentifier(id self, SEL _cmd, id identifier) {
    id stream = nil;
    if (g_origTransportActiveStreamForIdentifier) {
        stream = ((id(*)(id, SEL, id))g_origTransportActiveStreamForIdentifier)(self, _cmd, identifier);
    }
    if (stream) return stream;

    id activeStreams = get_ivar_obj(self, "_activeStreams");
    if ([activeStreams respondsToSelector:@selector(objectForKey:)]) {
        @try {
            stream = ((id(*)(id, SEL, id))objc_msgSend)(activeStreams, @selector(objectForKey:), identifier);
        } @catch (NSException *e) {}
        if (stream) {
            hlog([NSString stringWithFormat:@"[transport] resolved active stream directly for identifier=%@", identifier]);
            return stream;
        }
    }

    if ([activeStreams respondsToSelector:@selector(allValues)]) {
        @try {
            for (id candidate in ((id(*)(id, SEL))objc_msgSend)(activeStreams, @selector(allValues))) {
                id streamIdentifier = nil;
                id streamUUID = nil;
                @try {
                    if ([candidate respondsToSelector:@selector(streamIdentifier)]) {
                        streamIdentifier = ((id(*)(id, SEL))objc_msgSend)(candidate, @selector(streamIdentifier));
                    }
                    if ([candidate respondsToSelector:@selector(streamUUID)]) {
                        streamUUID = ((id(*)(id, SEL))objc_msgSend)(candidate, @selector(streamUUID));
                    }
                } @catch (NSException *e) {}

                if ((identifier && [identifier isEqual:streamIdentifier]) ||
                    (identifier && [identifier isEqual:streamUUID]) ||
                    ([identifier respondsToSelector:@selector(description)] &&
                     ((streamIdentifier && [[identifier description] isEqual:[streamIdentifier description]]) ||
                      (streamUUID && [[identifier description] isEqual:[streamUUID description]])))) {
                    hlog([NSString stringWithFormat:@"[transport] resolved active stream by scan for identifier=%@ -> %@",
                          identifier, candidate]);
                    return candidate;
                }
            }
        } @catch (NSException *e) {
            hlog([NSString stringWithFormat:@"[transport] active stream scan threw: %@", e]);
        }
    }

    hlog([NSString stringWithFormat:@"[transport] no active stream found for identifier=%@", identifier]);
    return nil;
}

static BOOL hooked_rapport_stream_isMediaStream(id self, SEL _cmd) {
    return YES;
}

#pragma mark ─── USB detection ───

static NSString *find_iphone_usb_serial_in_class(const char *serviceClass) {
    CFMutableDictionaryRef match = IOServiceMatching(serviceClass);
    if (!match) return nil;

    io_iterator_t iter = 0;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
    if (kr != KERN_SUCCESS) return nil;

    NSString *result = nil;
    io_service_t svc;
    while ((svc = IOIteratorNext(iter)) != 0) {
        CFNumberRef vid = IORegistryEntryCreateCFProperty(svc, CFSTR("idVendor"),
                                                          kCFAllocatorDefault, 0);
        CFNumberRef pid = IORegistryEntryCreateCFProperty(svc, CFSTR("idProduct"),
                                                          kCFAllocatorDefault, 0);
        CFNumberRef cfg = IORegistryEntryCreateCFProperty(svc, CFSTR("kUSBCurrentConfiguration"),
                                                          kCFAllocatorDefault, 0);
        CFStringRef serial = IORegistryEntryCreateCFProperty(svc, CFSTR("USB Serial Number"),
                                                             kCFAllocatorDefault, 0);
        if (vid && pid && serial) {
            int v = 0, p = 0, c = 0;
            CFNumberGetValue(vid, kCFNumberIntType, &v);
            CFNumberGetValue(pid, kCFNumberIntType, &p);
            if (cfg) CFNumberGetValue(cfg, kCFNumberIntType, &c);
            if (v == 0x05ac && p == 0x12a8 && (c == 4 || c == 5 || c == 0)) {
                result = [(__bridge NSString *)serial copy];
            }
        }
        if (vid)    CFRelease(vid);
        if (pid)    CFRelease(pid);
        if (cfg)    CFRelease(cfg);
        if (serial) CFRelease(serial);
        IOObjectRelease(svc);
        if (result) break;
    }
    IOObjectRelease(iter);
    return result;
}

static NSString *find_iphone_usb_serial(void) {
    NSString *serial = nil;

    serial = find_iphone_usb_serial_in_class("IOUSBHostDevice");
    if (serial) return serial;

    serial = find_iphone_usb_serial_in_class("IOUSBDevice");
    if (serial) return serial;

    serial = find_iphone_usb_serial_in_class("AppleUSBDevice");
    return serial;
}

#pragma mark ─── Phase 4: device injection ───

/*
 * Locate the CMContinuityCaptureProvider singleton.
 * Uses the +sharedProvider class method (confirmed to exist from v3 logs).
 */
static id find_provider(void) {
    if (g_provider) return g_provider;
    Class cls = objc_getClass("CMContinuityCaptureProvider");
    if (!cls) return nil;
    if ([cls respondsToSelector:@selector(sharedProvider)]) {
        g_provider = ((id(*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedProvider));
    }
    return g_provider;
}

/*
 * Get the RPRemoteDisplayDiscovery from the captured DiscoverySession.
 */
static id get_rp_discovery(void) {
    if (!g_discoverySession) return nil;
    return get_ivar_obj(g_discoverySession, "_rpRemoteDisplayDiscovery");
}

static void attempt_device_injection(NSString *serial) {
    if (g_deviceInjected) return;

    /* ─── Resolve key singletons ─── */
    id provider    = find_provider();
    id rpDiscovery = get_rp_discovery();

    hlog([NSString stringWithFormat:
          @"[inject] provider=%@ session=%@ rpDiscovery=%@",
          provider     ? @"YES" : @"NO",
          g_discoverySession ? @"YES" : @"NO",
          rpDiscovery  ? @"YES" : @"NO"]);

    /* ─── Diagnostic dumps (once) ─── */
    Class rpDeviceCls = objc_getClass("RPRemoteDisplayDevice");
    Class capsCls     = objc_getClass("CMContinuityCaptureCapabilities");
    Class transportCls = objc_getClass("CMContinuityCaptureTransportRapportDevice");
    if (rpDeviceCls)  dump_class(rpDeviceCls);
    if (capsCls)      dump_class(capsCls);
    /* Dump superclass(es) of RPRemoteDisplayDevice to find identifier ivar */
    if (rpDeviceCls) {
        Class super1 = class_getSuperclass(rpDeviceCls);
        if (super1 && super1 != [NSObject class]) {
            dump_class(super1);
            Class super2 = class_getSuperclass(super1);
            if (super2 && super2 != [NSObject class]) dump_class(super2);
        }
    }
    /* Dump DiscoverySession and Provider to find update/notify methods */
    if (g_discoverySession) dump_class(object_getClass(g_discoverySession));
    if (provider)           dump_class(object_getClass(provider));
    if (rpDiscovery)        dump_class(object_getClass(rpDiscovery));

    /* ─── Build a stable NSUUID from the USB serial (deterministic) ─── */
    /* Use the CoreDevice tunnel UUID for this iPhone */
    NSUUID *deviceUUID = [[NSUUID alloc] initWithUUIDString:
                          @"36321634-1A63-5CFC-A5BA-AA95DF459EF6"];

    /* ==================================================================
     *  UNIFIED INJECTION STRATEGY
     *
     *  The discovery queue (com.apple.continuitycapture.discoverysession)
     *  is blocked on rapportd XPC — any async dispatch there hangs.
     *  The provider queue IS active (tested).
     *
     *  Strategy:
     *  1. Build proper RPRemoteDisplayDevice + transport device
     *  2. Insert into DiscoverySession._availableClientDeviceByIdentifiers
     *  3. On the PROVIDER queue: trigger KVO + call provider.updateState
     *  4. Fallback: createCompositeDeviceWithTransportDevice: on provider queue
     * ================================================================== */
    NSString *devID = @"36321634-1A63-5CFC-A5BA-AA95DF459EF6";

    /* --- 1. Build RPRemoteDisplayDevice --- */
    id fakeRPDevice = nil;
    if (rpDeviceCls) {
        SEL rpInitSel = @selector(initWithIdentifier:name:model:accountID:);
        if ([rpDeviceCls instancesRespondToSelector:rpInitSel]) {
            @try {
                fakeRPDevice = ((id(*)(id, SEL, id, id, id, id))objc_msgSend)(
                    [rpDeviceCls alloc], rpInitSel,
                    devID, @"Daniel\u2019s iPhone", @"iPhone16,1", @"");
            } @catch (NSException *e) {}
        }
        if (!fakeRPDevice) {
            @try { fakeRPDevice = [[rpDeviceCls alloc] init]; } @catch (NSException *e) {}
            if (!fakeRPDevice) fakeRPDevice = class_createInstance(rpDeviceCls, 0);
        }
        if (fakeRPDevice) {
            NSDictionary *camCaps = @{
                @"version"  : @{@"major": @1, @"minor": @0, @"patch": @0},
                @"features" : @[@"video"],
                @"deviceType" : @"iPhone",
                @"modelIdentifier" : @"iPhone16,1"
            };
            set_ivar_obj(fakeRPDevice, "_cameraCapabilities", camCaps);
            set_ivar_obj(fakeRPDevice, "_persistentIdentifier", devID);
            set_ivar_obj(fakeRPDevice, "_identifier", devID);
            set_ivar_obj(fakeRPDevice, "_name", @"Daniel\u2019s iPhone");
            set_ivar_obj(fakeRPDevice, "_model", @"iPhone16,1");
            set_ivar_obj(fakeRPDevice, "_accountID", @"");
            set_ivar_bool(fakeRPDevice, "_present", YES);
            set_ivar_bool(fakeRPDevice, "_inDiscoverySession", YES);
            hlog([NSString stringWithFormat:@"[inject] RPDevice ready, id=%@",
                  ((id(*)(id, SEL))objc_msgSend)(fakeRPDevice, @selector(identifier)) ?: @"nil"]);
        }
    }

    /* --- 2. Build transport device (CMContinuityCaptureTransportRapportDevice) --- */
    id transport = nil;
    if (transportCls && fakeRPDevice) {
        Class magicStateCls = objc_getClass("CMContinuityCaptureMagicStateMonitor");
        /* Build capabilities object */
        id stubCaps = nil;
        if (capsCls) {
            Class devCapsCls = objc_getClass("CMContinuityCaptureDeviceCapabilities");
            Class streamFmtCls = objc_getClass("CMContinuityCaptureStreamFormat");
            Class controlCls = objc_getClass("CMContinuityCaptureControl");
            NSMutableArray *deviceCapsArray = [NSMutableArray array];
            CCHookVersion capVersion = {1, 0, 0};

            if (devCapsCls && streamFmtCls && controlCls) {
                SEL sfInitSel = @selector(initWithName:width:height:pixelFormat:minFrameRate:maxFrameRate:entity:minimumSupportedVersion:);
                SEL dcInitSel = @selector(initWithEntityType:streamFormats:manualFramingSupportedStreamFormats:controls:);

                if ([streamFmtCls instancesRespondToSelector:sfInitSel] &&
                    [devCapsCls instancesRespondToSelector:dcInitSel]) {
                    @try {
                        /* Probe entity mapping: entity 1 may be the video path. */
                        long long videoEntity = 1;
                        id fmt1080 = ((id(*)(id, SEL, id, unsigned long long, unsigned long long,
                                             unsigned int, unsigned int, unsigned int,
                                             long long, CCHookVersion))objc_msgSend)(
                            [streamFmtCls alloc], sfInitSel,
                            @"1920x1080 NV12",
                            1920ULL, 1080ULL,
                            0x34323076U,
                            15U, 30U,
                            videoEntity,
                            capVersion);
                        id fmt720 = ((id(*)(id, SEL, id, unsigned long long, unsigned long long,
                                            unsigned int, unsigned int, unsigned int,
                                            long long, CCHookVersion))objc_msgSend)(
                            [streamFmtCls alloc], sfInitSel,
                            @"1280x720 NV12",
                            1280ULL, 720ULL,
                            0x34323076U,
                            15U, 60U,
                            videoEntity,
                            capVersion);

                        if (fmt1080) set_ivar_uint64(fmt1080, "_entity", (uint64_t)videoEntity);
                        if (fmt720)  set_ivar_uint64(fmt720,  "_entity", (uint64_t)videoEntity);

                        NSMutableArray *streamFormats = [NSMutableArray array];
                        if (fmt1080) [streamFormats addObject:fmt1080];
                        if (fmt720)  [streamFormats addObject:fmt720];
                        NSArray *manualFramingFormats = @[];

                        if ([streamFormats count] > 0) {
                            NSMutableArray *controls = [NSMutableArray array];
                            id manualFramingDeviceType = create_control(
                                @"CMContinuityCaptureControlNameManualFramingDeviceType",
                                @0,
                                videoEntity,
                                capVersion);
                            if (manualFramingDeviceType) [controls addObject:manualFramingDeviceType];

                            id videoCaps = ((id(*)(id, SEL, long long, id, id, id))objc_msgSend)(
                                [devCapsCls alloc], dcInitSel,
                                videoEntity,
                                streamFormats,
                                manualFramingFormats,
                                controls);
                            if (videoCaps) {
                                set_ivar_uint64(videoCaps, "_entityType", (uint64_t)videoEntity);
                                set_ivar_obj(videoCaps, "_streamFormats", streamFormats);
                                set_ivar_obj(videoCaps, "_manualFramingSupportedStreamFormats", manualFramingFormats);
                                set_ivar_obj(videoCaps, "_controls", controls);
                                [deviceCapsArray addObject:videoCaps];
                                hlog([NSString stringWithFormat:
                                      @"[inject] video controls=%lu manualFraming=%@",
                                      (unsigned long)[controls count],
                                      manualFramingDeviceType ? @"YES" : @"NO"]);
                            }
                        }
                    } @catch (NSException *e) {
                        hlog([NSString stringWithFormat:@"[inject] capabilities build threw: %@", e]);
                    }
                }
            }

            SEL capsInitSel = @selector(initWithCapabilitiesVersion:devicesCapabilities:userDisabled:);
            if ([capsCls instancesRespondToSelector:capsInitSel] && [deviceCapsArray count] > 0) {
                @try {
                    stubCaps = ((id(*)(id, SEL, CCHookVersion, id, BOOL))objc_msgSend)(
                        [capsCls alloc], capsInitSel,
                        capVersion,
                        deviceCapsArray,
                        NO);
                } @catch (NSException *e) {
                    hlog([NSString stringWithFormat:@"[inject] capabilities init threw: %@", e]);
                }
            }

            if (!stubCaps) {
                @try { stubCaps = [[capsCls alloc] init]; } @catch (NSException *e) {}
            }
            if (!stubCaps) stubCaps = class_createInstance(capsCls, 0);
        }

        /* Try designated init */
        SEL initSel = @selector(initWithRapportDevice:capabilities:remote:);
        if ([transportCls instancesRespondToSelector:initSel]) {
            @try {
                transport = ((id(*)(id, SEL, id, id, BOOL))objc_msgSend)(
                    [transportCls alloc], initSel, fakeRPDevice, stubCaps, NO);
            } @catch (NSException *e) {}
        }

        /* Fallback: raw alloc + manual ivars */
        if (!transport) {
            @try { transport = [[transportCls alloc] init]; } @catch (NSException *e) {}
            if (!transport) transport = class_createInstance(transportCls, 0);
            if (transport) {
                set_ivar_obj(transport, "_device",     fakeRPDevice);
                set_ivar_obj(transport, "_deviceUUID", deviceUUID);
                set_ivar_obj(transport, "_capabilities", stubCaps);
                set_ivar_bool(transport, "_remote",    NO);
                set_ivar_bool(transport, "_nearby",    YES);
                set_ivar_bool(transport, "_active",    YES);
                set_ivar_bool(transport, "_allFeaturesSupported", NO);
                set_ivar_uint64(transport, "_deviceMajorVersion", 19);
                set_ivar_uint64(transport, "_deviceMinorVersion", 0);
                set_ivar_obj(transport, "_activeStreams", [[NSMutableDictionary alloc] init]);
                set_ivar_obj(transport, "_queue",
                             dispatch_queue_create("com.hook.transport", DISPATCH_QUEUE_SERIAL));
                set_ivar_obj(transport, "_sidebandQueue",
                             dispatch_queue_create("com.hook.sideband", DISPATCH_QUEUE_SERIAL));
            }
        }

        if (transport && magicStateCls && !get_ivar_obj(transport, "_magicStateMonitor")) {
            id magicStateMonitor = nil;
            SEL magicInitSel = @selector(initWithDevice:);
            if ([magicStateCls instancesRespondToSelector:magicInitSel]) {
                @try {
                    magicStateMonitor = ((id(*)(id, SEL, id))objc_msgSend)(
                        [magicStateCls alloc], magicInitSel, transport);
                } @catch (NSException *e) {
                    hlog([NSString stringWithFormat:@"[inject] magic monitor init threw: %@", e]);
                }
            }
            if (!magicStateMonitor) {
                @try { magicStateMonitor = [[magicStateCls alloc] init]; } @catch (NSException *e) {}
                if (!magicStateMonitor) magicStateMonitor = class_createInstance(magicStateCls, 0);
                if (magicStateMonitor) {
                    set_ivar_obj(magicStateMonitor, "_device", transport);
                    set_ivar_obj(magicStateMonitor, "_queue",
                                 dispatch_queue_create("com.hook.magic-state", DISPATCH_QUEUE_SERIAL));
                    set_ivar_obj(magicStateMonitor, "_activeMagicStateAssertions", [[NSMutableSet alloc] init]);
                    set_ivar_obj(magicStateMonitor, "_activeNonMagicStateAssertions", [[NSMutableSet alloc] init]);
                }
            }
            if (magicStateMonitor) {
                set_ivar_obj(transport, "_magicStateMonitor", magicStateMonitor);
            }
        }
          @try {
            hlog([NSString stringWithFormat:
                @"[inject] transport state wired=%d active=%d wifi=%d nearby=%d usable=%d",
                ((BOOL(*)(id, SEL))objc_msgSend)(transport, @selector(wired)),
                ((BOOL(*)(id, SEL))objc_msgSend)(transport, @selector(active)),
                ((BOOL(*)(id, SEL))objc_msgSend)(transport, @selector(wifiP2pActive)),
                ((BOOL(*)(id, SEL))objc_msgSend)(transport, @selector(nearby)),
                ((BOOL(*)(id, SEL))objc_msgSend)(transport, @selector(usable))]);
          } @catch (NSException *e) {}
        hlog([NSString stringWithFormat:@"[inject] Transport: %@",
              transport ? [transport description] : @"FAILED"]);
    }

    /* --- 3. Get the provider queue (confirmed active) --- */
    id provQueue = nil;
    if (provider) {
        provQueue = get_ivar_obj(provider, "_queue");
        if (!provQueue) {
            @try { provQueue = ((id(*)(id, SEL))objc_msgSend)(provider, @selector(queue)); }
            @catch (NSException *e) {}
        }
        hlog([NSString stringWithFormat:@"[inject] Provider queue: %@",
              provQueue ? @"found" : @"nil"]);
    }

    /* --- 4. Insert into DiscoverySession dict + trigger via provider queue --- */
    if (transport && g_discoverySession && provQueue) {
        hlog(@"[inject] === Inserting into _availableClientDeviceByIdentifiers ===");

        /* Get or create the mutable dict */
        id dict = get_ivar_obj(g_discoverySession,
                               "_availableClientDeviceByIdentifiers");
        NSMutableDictionary *mdict = nil;
        if ([dict isKindOfClass:[NSMutableDictionary class]]) {
            mdict = (NSMutableDictionary *)dict;
        } else if (dict) {
            mdict = [dict mutableCopy];
            set_ivar_obj(g_discoverySession,
                         "_availableClientDeviceByIdentifiers", mdict);
        } else {
            mdict = [[NSMutableDictionary alloc] init];
            set_ivar_obj(g_discoverySession,
                         "_availableClientDeviceByIdentifiers", mdict);
        }

        NSString *key = [deviceUUID UUIDString];
        [mdict setObject:transport forKey:key];
        hlog([NSString stringWithFormat:@"[inject] Dict count=%lu",
              (unsigned long)[mdict count]]);

        /* Dispatch KVO + provider.updateState on the PROVIDER queue */
        [g_discoverySession retain];
        [provider retain];
        dispatch_async((dispatch_queue_t)provQueue, ^{
            @autoreleasepool {
                hlog(@"[inject] On provider queue — triggering KVO + updateState");

                /* Manual KVO notification for availableClientDevices */
                @try {
                    [g_discoverySession willChangeValueForKey:@"availableClientDevices"];
                    [g_discoverySession didChangeValueForKey:@"availableClientDevices"];
                    hlog(@"[inject] KVO triggered for availableClientDevices");
                } @catch (NSException *e) {
                    hlog([NSString stringWithFormat:@"[inject] KVO threw: %@", e]);
                }

                /* Call provider.updateState (on its own queue = safe) */
                @try {
                    ((void(*)(id, SEL))objc_msgSend)(provider, @selector(updateState));
                    hlog(@"[inject] provider.updateState called ✓");
                } @catch (NSException *e) {
                    hlog([NSString stringWithFormat:@"[inject] updateState threw: %@", e]);
                }

                /* Check result */
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                    dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                        @try {
                            id devs = ((id(*)(id, SEL))objc_msgSend)(
                                g_discoverySession, @selector(availableClientDevices));
                            hlog([NSString stringWithFormat:
                                  @"[inject] availableClientDevices = %@", devs]);

                            id provDevs = get_ivar_obj(provider,
                                "_availableCaptureDevicesByIdentifiers");
                            hlog([NSString stringWithFormat:
                                  @"[inject] Provider devices = %@",
                                  provDevs ? [NSString stringWithFormat:
                                      @"count=%lu", (unsigned long)[(NSDictionary *)provDevs count]]
                                  : @"nil"]);
                        } @catch (NSException *e) {}
                    });

                [g_discoverySession release];
                [provider release];
            }
        });

        g_deviceInjected = YES;  /* Mark to stop re-trying immediately */
        hlog(@"[inject] ✓ Injection dispatched — waiting for provider queue");
    }

    /* --- 5. Fallback: createCompositeDeviceWithTransportDevice: --- */
    if (!g_deviceInjected && transport && provider && provQueue) {
        hlog(@"[inject] === Fallback: createCompositeDeviceWithTransportDevice: ===");
        [transport retain];
        [provider retain];
        dispatch_async((dispatch_queue_t)provQueue, ^{
            @autoreleasepool {
                hlog(@"[inject] Fallback: executing on provider queue");
                @try {
                    ((void(*)(id, SEL, id))objc_msgSend)(
                        provider,
                        @selector(createCompositeDeviceWithTransportDevice:),
                        transport);
                    hlog(@"[inject] Fallback: createCompositeDevice ✓");
                } @catch (NSException *e) {
                    hlog([NSString stringWithFormat:@"[inject] Fallback threw: %@", e]);
                }
                [transport release];
                [provider release];
            }
        });
        g_deviceInjected = YES;
    }

    /* Note: deviceUUID is NOT released — transport holds a raw ivar pointer to it.
     * Acceptable leak (single NSUUID, happens once). */

    if (g_deviceInjected) {
        hlog(@"[inject] ✓ Device injection succeeded — stopping further attempts");
    } else {
        hlog(@"[inject] ✗ All paths failed — will retry on next poll");
    }
}

#pragma mark ─── Poll timer ───

static void start_usb_poll_timer(void) {
    if (g_pollTimer) return;

    g_pollTimer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));

    /* Fire after 5 s, repeat every 10 s */
    dispatch_source_set_timer(g_pollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                              10 * NSEC_PER_SEC,
                              2 * NSEC_PER_SEC);

    dispatch_source_set_event_handler(g_pollTimer, ^{
        @autoreleasepool {
            if (g_deviceInjected) return;
            NSString *serial = find_iphone_usb_serial();
            if (serial) {
                hlog([NSString stringWithFormat:
                      @"[poll] iPhone config 5 (serial %@) — injecting", serial]);
                attempt_device_injection(serial);
                [serial release];
            }
        }
    });

    dispatch_resume(g_pollTimer);
    hlog(@"[poll] USB poll timer started (5 s / 10 s)");
}

#pragma mark ─── Constructor ───

static void install_all_hooks(void) {
    /* Phase 1 — wired / usable → YES */
    Class transportCls = objc_getClass("CMContinuityCaptureTransportRapportDevice");
    if (transportCls) {
        swizzle_to_yes(transportCls, @selector(wired),  "wired");
        swizzle_to_yes(transportCls, @selector(usable), "usable");
        swizzle_to_yes(transportCls, @selector(active), "active");
        swizzle_to_yes(transportCls, @selector(nearby), "nearby");
        swizzle_to_yes(transportCls, @selector(wifiP2pActive), "wifiP2pActive");

        Method m = class_getInstanceMethod(transportCls, @selector(setValueForControl:completion:));
        if (m) {
            g_origTransportSetValueForControl = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_transportSetValueForControl);
            hlog(@"Hooked -[CMContinuityCaptureTransportRapportDevice setValueForControl:completion:]");
        }

        m = class_getInstanceMethod(transportCls, @selector(startStream:option:completion:));
        if (m) {
            g_origTransportStartStream = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_transportStartStream);
            hlog(@"Hooked -[CMContinuityCaptureTransportRapportDevice startStream:option:completion:]");
        }

        m = class_getInstanceMethod(transportCls, @selector(_startStream:option:completion:));
        if (m) {
            g_origTransportStartStreamPrivate = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_transportStartStreamPrivate);
            hlog(@"Hooked -[CMContinuityCaptureTransportRapportDevice _startStream:option:completion:]");
        }

        m = class_getInstanceMethod(transportCls, @selector(activeStreamForIdentifier:));
        if (m) {
            g_origTransportActiveStreamForIdentifier = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_transportActiveStreamForIdentifier);
            hlog(@"Hooked -[CMContinuityCaptureTransportRapportDevice activeStreamForIdentifier:]");
        }
    }

    Class rapportStreamCls = objc_getClass("CMContinuityCaptureTransportDeviceRapportStream");
    if (rapportStreamCls) {
        Method m = class_getInstanceMethod(rapportStreamCls, @selector(isMediaStream));
        if (m) {
            method_setImplementation(m, (IMP)hooked_rapport_stream_isMediaStream);
            hlog(@"Swizzled -[CMContinuityCaptureTransportDeviceRapportStream isMediaStream] → YES");
        }
    }

    Class deviceBaseCls = objc_getClass("CMContinuityCaptureDeviceBase");
    if (deviceBaseCls) {
        swizzle_to_void(deviceBaseCls, @selector(restartSendingInvalidFramesIfApplicable),
                        "restartSendingInvalidFramesIfApplicable");
        swizzle_to_void_bool(deviceBaseCls, @selector(scheduleInvalidFramesNotification:),
                             "scheduleInvalidFramesNotification:");
        swizzle_to_void_bool(deviceBaseCls, @selector(scheduleSendingInvalidFramesAfterTimeout:),
                             "scheduleSendingInvalidFramesAfterTimeout:");
        swizzle_to_void(deviceBaseCls, @selector(startSendingInvalidFrames),
                        "startSendingInvalidFrames");
        swizzle_to_void(deviceBaseCls, @selector(stopSendingInvalidFrames),
                        "stopSendingInvalidFrames");
    }

    Class videoStreamCls = objc_getClass("CMContinuityCaptureVideoStream");
    if (videoStreamCls) {
        Method m = class_getInstanceMethod(videoStreamCls, @selector(initWithDevice:streamFormats:deviceID:queue:));
        if (m) {
            g_origVideoStreamInit = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamInit);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream initWithDevice:streamFormats:deviceID:queue:]");
        }

        m = class_getInstanceMethod(videoStreamCls, @selector(createFormatToPublish:));
        if (m) {
            g_origVideoStreamCreateFormatToPublish = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamCreateFormatToPublish);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream createFormatToPublish:]");
        }

        m = class_getInstanceMethod(videoStreamCls, @selector(setupControls));
        if (m) {
            g_origVideoStreamSetupControls = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamSetupControls);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream setupControls]");
        }

        m = class_getInstanceMethod(videoStreamCls, @selector(setValueForControl:completion:));
        if (m) {
            g_origVideoStreamSetValueForControl = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamSetValueForControl);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream setValueForControl:completion:]");
        }

        m = class_getInstanceMethod(videoStreamCls, @selector(setStreamProperties:error:));
        if (m) {
            g_origVideoStreamSetStreamProperties = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamSetStreamProperties);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream setStreamProperties:error:]");
        }

        m = class_getInstanceMethod(videoStreamCls, @selector(_setStreamProperties:error:));
        if (m) {
            g_origVideoStreamSetStreamPropertiesPrivate = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamSetStreamPropertiesPrivate);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream _setStreamProperties:error:]");
        }

        m = class_getInstanceMethod(videoStreamCls, @selector(setupProprietaryDefaultsHandlersWithDeviceID:));
        if (m) {
            g_origVideoStreamSetupProprietaryDefaultsHandlers = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoStreamSetupProprietaryDefaultsHandlers);
            hlog(@"Hooked -[CMContinuityCaptureVideoStream setupProprietaryDefaultsHandlersWithDeviceID:]");
        }
    }

    Class videoDeviceCls = objc_getClass("CMContinuityCaptureVideoDevice");
    if (videoDeviceCls) {
        Method m = class_getInstanceMethod(videoDeviceCls, @selector(setValueForControl:completion:));
        if (m) {
            g_origVideoDeviceSetValueForControl = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_videoDeviceSetValueForControl);
            hlog(@"Hooked -[CMContinuityCaptureVideoDevice setValueForControl:completion:]");
        }

        m = class_getInstanceMethod(videoDeviceCls, @selector(postActionOfType:forEvent:option:));
        if (m) {
            method_setImplementation(m, (IMP)hooked_videoDevicePostAction);
            hlog(@"Hooked -[CMContinuityCaptureVideoDevice postActionOfType:forEvent:option:]");
        }
    }

    /* Phase 2 — shouldReportDevice: → YES */
    Class rprdCls = objc_getClass("RPRemoteDisplayDiscovery");
    if (rprdCls) {
        Method m = class_getInstanceMethod(rprdCls, @selector(shouldReportDevice:));
        if (m) {
            method_setImplementation(m, (IMP)hooked_shouldReportDevice);
            hlog(@"Swizzled -[RPRemoteDisplayDiscovery shouldReportDevice:] → YES");
        }
    }

    /* Phase 3 — capture DiscoverySession singleton via initWithQueue: hook */
    Class discoveryCls = objc_getClass("CMContinuityCaptureDiscoverySession");
    if (discoveryCls) {
        Method m = class_getInstanceMethod(discoveryCls, @selector(initWithQueue:));
        if (m) {
            g_origDiscoverySessionInit = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_discoverySessionInit);
            hlog(@"Hooked -[CMContinuityCaptureDiscoverySession initWithQueue:]");
        }
    }

    Class sessionMgrCls = objc_getClass("CMContinuityCaptureSessionStateManager");
    if (sessionMgrCls) {
        Method m = class_getInstanceMethod(
            sessionMgrCls,
            @selector(startSessionWithDevice:forTransportType:validateTransport:initiatedOnCommunalDevice:outError:));
        if (m) {
            g_origStartSession = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_startSession);
            hlog(@"Hooked -[CMContinuityCaptureSessionStateManager startSessionWithDevice:...]");
        }

        m = class_getInstanceMethod(
            sessionMgrCls,
            @selector(_startSessionWithDevice:forTransportType:validateTransport:initiatedOnCommunalDevice:outError:));
        if (m) {
            g_origStartSessionPrivate = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_startSessionPrivate);
            hlog(@"Hooked -[CMContinuityCaptureSessionStateManager _startSessionWithDevice:...]");
        }
    }

    /* Phase 4 — start poll timer */
    start_usb_poll_timer();
}

__attribute__((constructor))
static void cc_wired_hook_init(void) {
    @autoreleasepool {
        NSString *proc = [[NSProcessInfo processInfo] processName];
        if (![proc isEqualToString:@"ContinuityCaptureAgent"]) return;

        Class cls = objc_getClass("CMContinuityCaptureTransportRapportDevice");
        if (cls) {
            install_all_hooks();
        } else {
            hlog(@"Classes not loaded — deferring 1 s");
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    install_all_hooks();
                });
        }
    }
}
