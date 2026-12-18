// micgainctl —— 查/设置 USB 麦克风（Samson Q2U）的输入音量
// 用法：
//   micgainctl probe       探测 IOUSBHost 框架：类/方法、IOServiceOpen 返回码
//   micgainctl list        CoreAudio HAL 设备
//   micgainctl uacget      用 UAC GET_CUR 读 Q2U 输入音量
//   micgainctl uacset <0-100>  用 UAC SET_CUR 设 Q2U 输入音量（-14dB..+22dB 映射百分比）

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <dispatch/dispatch.h>

typedef uint32_t io_obj_t;
typedef CFMutableDictionaryRef (*fn_IOServiceMatching)(const char *);
typedef uint32_t (*fn_IOServiceGetMatchingServices)(uint32_t, CFDictionaryRef, uint32_t *);
typedef uint32_t (*fn_IOIteratorNext)(uint32_t);
typedef uint32_t (*fn_IOObjectRelease)(uint32_t);
typedef CFTypeRef (*fn_IORegistryEntryCreateCFProperty)(uint32_t, CFStringRef, CFAllocatorRef, uint32_t);

typedef struct __attribute__((packed)) {
    uint8_t  bmRequestType;
    uint8_t  bRequest;
    uint16_t wValue;
    uint16_t wIndex;
    uint16_t wLength;
} MGUsbReq;

static void *gIOKit = NULL;
static fn_IOServiceMatching sMatching;
static fn_IOServiceGetMatchingServices sGetMatching;
static fn_IOIteratorNext sNext;
static fn_IOObjectRelease sRelease;
static fn_IORegistryEntryCreateCFProperty sProp;

static BOOL LoadIOKit(void) {
    if (gIOKit) return YES;
    gIOKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!gIOKit) return NO;
    sMatching = (fn_IOServiceMatching)dlsym(gIOKit, "IOServiceMatching");
    sGetMatching = (fn_IOServiceGetMatchingServices)dlsym(gIOKit, "IOServiceGetMatchingServices");
    sNext = (fn_IOIteratorNext)dlsym(gIOKit, "IOIteratorNext");
    sRelease = (fn_IOObjectRelease)dlsym(gIOKit, "IOObjectRelease");
    sProp = (fn_IORegistryEntryCreateCFProperty)dlsym(gIOKit, "IORegistryEntryCreateCFProperty");
    return sMatching && sGetMatching && sNext && sProp;
}

static uint32_t FindQ2UService(void) {
    if (!LoadIOKit()) return 0;
    CFDictionaryRef dict = sMatching("IOUSBHostDevice");
    uint32_t iter = 0;
    if (sGetMatching(0, dict, &iter) != 0) return 0;
    uint32_t serv = 0;
    uint32_t found = 0;
    while ((serv = sNext(iter)) != 0) {
        CFTypeRef r = sProp(serv, CFSTR("USB Product Name"), NULL, 0);
        NSString *name = r ? CFBridgingRelease(r) : nil;
        if (!found && name && [name rangeOfString:@"Q2U"].location != NSNotFound) found = serv;
        else if (sRelease) sRelease(serv);
    }
    return found;
}

// ---------- UAC 音量控制 ----------

static uint8_t gACInterface = 0xFF;
static uint8_t gFeatureUnit = 0;
static int gNumControls = 0;
static uint8_t gBma[16];

static void MGParseConfig(const uint8_t *p) {
    if (!p) { printf("config descriptor NULL\n"); return; }
    uint16_t total = (uint16_t)(p[2] | (p[3] << 8));
    printf("config wTotalLength=%u\n", total);
    int off = 0;
    while (off + 2 <= total) {
        uint8_t len = p[off];
        if (len == 0) break;
        uint8_t type = p[off + 1];
        if (type == 4 && len >= 9) {
            uint8_t ifnum = p[off + 2], alt = p[off + 3];
            uint8_t cls = p[off + 5], sub = p[off + 6];
            printf("  IFACE num=%u alt=%u cls=0x%02x sub=0x%02x\n", ifnum, alt, cls, sub);
            if (cls == 1 && sub == 1) gACInterface = ifnum;
        } else if (type == 0x24 && len >= 3) {
            uint8_t st = p[off + 2];
            if (st == 0x06 && len >= 5) {
                gFeatureUnit = p[off + 3];
                gNumControls = len - 4;
                if (gNumControls > 16) gNumControls = 16;
                for (int i = 0; i < gNumControls; i++) gBma[i] = p[off + 4 + i];
                printf("  FEATURE_UNIT bUnitID=%u src=%u controls=%d\n",
                       gFeatureUnit, p[off + 4], gNumControls);
                for (int i = 0; i < gNumControls; i++) {
                    printf("     bmaControls[%d]=0x%02x (mute=%d vol=%d)\n",
                           i, gBma[i], (gBma[i] & 1) ? 1 : 0, (gBma[i] & 2) ? 2 : 0);
                }
            } else {
                printf("  CS_INTERFACE subtype=0x%02x len=%u\n", st, len);
            }
        } else {
            printf("  desc type=0x%02x len=%u\n", type, len);
        }
        off += len;
    }
}

static id gDev = NULL;
static NSError *gErr = nil;

typedef id (*fn_init)(id, SEL, uint32_t, id, NSError **, id);
typedef BOOL (*fn_open)(id, SEL, uint64_t, NSError **);
typedef void (*fn_close)(id, SEL, uint32_t);
typedef const void *(*fn_cfg)(id, SEL);
typedef BOOL (*fn_send)(id, SEL, MGUsbReq, id, uint64_t *, NSError **);

static BOOL OpenQ2U(void) {
    if (gDev) return YES;
    void *h = dlopen("/System/Library/PrivateFrameworks/IOUSBHost.framework/IOUSBHost", RTLD_NOW);
    if (!h) { printf("dlopen IOUSBHost failed\n"); return NO; }
    Class devCls = objc_getClass("IOUSBHostDevice");
    if (!devCls) { printf("no IOUSBHostDevice class\n"); return NO; }
    uint32_t serv = FindQ2UService();
    if (!serv) { printf("no Q2U service\n"); return NO; }
    dispatch_queue_t q = dispatch_queue_create("micgain.q", NULL);
    fn_init initFn = (fn_init)(void *)objc_msgSend;
    gDev = initFn([devCls alloc],
                  sel_registerName("initWithIOService:queue:error:interestHandler:"),
                  serv, (__bridge id)q, &gErr, nil);
    if (!gDev) { printf("initWithIOService failed: %s\n", gErr.localizedDescription.UTF8String); return NO; }
    fn_open openFn = (fn_open)(void *)objc_msgSend;
    BOOL ok = openFn(gDev, sel_registerName("openWithOptions:error:"), 0, &gErr);
    printf("openWithOptions ok=%d err=%s\n", ok, gErr ? gErr.localizedDescription.UTF8String : "nil");
    if (!ok) return NO;
    fn_cfg cfgFn = (fn_cfg)(void *)objc_msgSend;
    const uint8_t *cfg = (const uint8_t *)cfgFn(gDev, sel_registerName("configurationDescriptor"));
    MGParseConfig(cfg);
    return YES;
}

static BOOL UACRead(uint8_t ch, int16_t *out) {
    if (!gDev) return NO;
    MGUsbReq r = { 0xA1, 0x81, (uint16_t)((0x02 << 8) | ch),
                   (uint16_t)((gFeatureUnit << 8) | gACInterface), 2 };
    NSMutableData *data = [NSMutableData dataWithLength:2];
    uint64_t xfer = 0;
    NSError *err = nil;
    fn_send sendFn = (fn_send)(void *)objc_msgSend;
    BOOL ok = sendFn(gDev, sel_registerName("sendDeviceRequest:data:bytesTransferred:error:"),
                     r, data, &xfer, &err);
    printf("  GET_CUR ch=%u ok=%d xfer=%llu err=%s\n", ch, ok,
           (unsigned long long)xfer, err ? err.localizedDescription.UTF8String : "nil");
    if (!ok) return NO;
    if (data.length >= 2) {
        const uint8_t *b = data.bytes;
        int16_t v = (int16_t)(b[0] | (b[1] << 8));
        if (out) *out = v;
        return YES;
    }
    return NO;
}

static BOOL UACWrite(uint8_t ch, int16_t raw) {
    if (!gDev) return NO;
    MGUsbReq r = { 0x21, 0x01, (uint16_t)((0x02 << 8) | ch),
                   (uint16_t)((gFeatureUnit << 8) | gACInterface), 2 };
    NSMutableData *data = [NSMutableData dataWithLength:2];
    uint8_t *b = data.mutableBytes;
    b[0] = (uint8_t)(raw & 0xFF);
    b[1] = (uint8_t)((raw >> 8) & 0xFF);
    uint64_t xfer = 0;
    NSError *err = nil;
    fn_send sendFn = (fn_send)(void *)objc_msgSend;
    BOOL ok = sendFn(gDev, sel_registerName("sendDeviceRequest:data:bytesTransferred:error:"),
                     r, data, &xfer, &err);
    printf("  SET_CUR ch=%u raw=%d ok=%d err=%s\n", ch, raw, ok,
           err ? err.localizedDescription.UTF8String : "nil");
    return ok;
}

static void UACGet(void) {
    if (!OpenQ2U()) return;
    for (int i = 0; i < gNumControls; i++) {
        if (!(gBma[i] & 2)) continue;
        int16_t v = 0;
        if (UACRead((uint8_t)i, &v)) printf("ch %d  raw=%d  dB=%.2f\n", i, v, v / 256.0);
    }
}

static void UACSet(double pct) {
    if (!OpenQ2U()) return;
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    double db = -14.0 + 36.0 * pct / 100.0;
    int16_t raw = (int16_t)lround(db * 256.0);
    printf("set pct=%.1f -> dB=%.2f raw=%d\n", pct, db, raw);
    for (int i = 0; i < gNumControls; i++) {
        if (!(gBma[i] & 2)) continue;
        UACWrite((uint8_t)i, raw);
        int16_t v = 0;
        if (UACRead((uint8_t)i, &v)) printf("ch %d  after raw=%d dB=%.2f\n", i, v, v / 256.0);
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSString *cmd = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"probe";
        if ([cmd isEqualToString:@"probe"]) {
            uint32_t serv = FindQ2UService();
            printf("Q2U service=0x%x\n", serv);
            if (OpenQ2U()) UACGet();
        } else if ([cmd isEqualToString:@"uacget"]) {
            UACGet();
        } else if ([cmd isEqualToString:@"uacset"] && argc > 2) {
            UACSet(atof(argv[2]));
        } else {
            printf("usage: micgainctl probe | uacget | uacset <0-100>\n");
            return 1;
        }
        return 0;
    }
}
