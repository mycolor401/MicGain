// micgaind — root 守护进程：读 com.jdev.micgain 里的 gain，通过 USB Audio Class SET_CUR 直接调 Q2U 输入音量

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <dispatch/dispatch.h>
#import <unistd.h>
#import <math.h>
#import <glob.h>

// daemon 跑在真实 rootfs 视角，设置 app 写的是 AppGroup 下的 jbroot 副本
static NSString * const kPrefsPath    = @"/var/mobile/Library/Preferences/com.jdev.micgain.plist";
static NSString * const kAppGroupGlob = @"/private/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Library/Preferences/com.jdev.micgain.plist";
static NSString * const kLogPath      = @"/var/mobile/Library/Preferences/com.jdev.micgain.daemon.log";

static void DLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    NSLog(@"micgaind: %@", msg);
    @synchronized ([NSFileManager class]) {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:kLogPath contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    }
}

// ---------- IOKit ----------

typedef CFMutableDictionaryRef (*fn_IOServiceMatching)(const char *);
typedef uint32_t (*fn_IOServiceGetMatchingServices)(uint32_t, CFDictionaryRef, uint32_t *);
typedef uint32_t (*fn_IOIteratorNext)(uint32_t);
typedef uint32_t (*fn_IOObjectRelease)(uint32_t);
typedef uint32_t (*fn_IOServiceOpen)(uint32_t, uint32_t, uint32_t, uint32_t *);
typedef uint32_t (*fn_IOServiceClose)(uint32_t);
typedef CFTypeRef (*fn_IORegistryEntryCreateCFProperty)(uint32_t, CFStringRef, CFAllocatorRef, uint32_t);

typedef struct __attribute__((packed)) {
    uint8_t  bmRequestType;
    uint8_t  bRequest;
    uint16_t wValue;
    uint16_t wIndex;
    uint16_t wLength;
} MGUsbReq;

static fn_IOServiceMatching sMatching;
static fn_IOServiceGetMatchingServices sGetMatching;
static fn_IOIteratorNext sNext;
static fn_IOObjectRelease sRelease;
static fn_IOServiceOpen sOpen;
static fn_IOServiceClose sClose;
static fn_IORegistryEntryCreateCFProperty sProp;

static BOOL LoadIOKit(void) {
    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) return NO;
    sMatching = (fn_IOServiceMatching)dlsym(h, "IOServiceMatching");
    sGetMatching = (fn_IOServiceGetMatchingServices)dlsym(h, "IOServiceGetMatchingServices");
    sNext = (fn_IOIteratorNext)dlsym(h, "IOIteratorNext");
    sRelease = (fn_IOObjectRelease)dlsym(h, "IOObjectRelease");
    sOpen = (fn_IOServiceOpen)dlsym(h, "IOServiceOpen");
    sClose = (fn_IOServiceClose)dlsym(h, "IOServiceClose");
    sProp = (fn_IORegistryEntryCreateCFProperty)dlsym(h, "IORegistryEntryCreateCFProperty");
    return sMatching && sGetMatching && sNext && sProp;
}

static uint32_t FindQ2UService(void) {
    if (!LoadIOKit()) return 0;
    CFDictionaryRef dict = sMatching("IOUSBHostDevice");
    uint32_t iter = 0;
    if (sGetMatching(0, dict, &iter) != 0) return 0;
    uint32_t serv = 0, found = 0;
    while ((serv = sNext(iter)) != 0) {
        CFTypeRef r = sProp(serv, CFSTR("USB Product Name"), NULL, 0);
        NSString *name = r ? CFBridgingRelease(r) : nil;
        if (!found && name && [name rangeOfString:@"Q2U"].location != NSNotFound) found = serv;
        else if (sRelease) sRelease(serv);
    }
    return found;
}

// ---------- UAC ----------

static uint8_t gACInterface = 0xFF;
static uint8_t gFeatureUnit = 0;
static int gNumControls = 0;
static uint8_t gBma[16];
static id gDev = nil;

typedef id (*fn_init)(id, SEL, uint32_t, id, NSError * __autoreleasing *, id);
typedef BOOL (*fn_open)(id, SEL, uint64_t, NSError * __autoreleasing *);
typedef const void *(*fn_cfg)(id, SEL);
typedef BOOL (*fn_send)(id, SEL, MGUsbReq, id, uint64_t *, NSError * __autoreleasing *);

static int16_t UACRead(uint8_t ch, BOOL *okp);

// 解析出来的终端 / 单元
static struct { uint8_t id; uint16_t type; } gTerm[16];
static int gNTerm = 0;
static struct { uint8_t id; uint8_t src; int n; uint8_t ctl[16]; } gFU[8];
static int gNFU = 0;

static uint16_t TermType(uint8_t id) {
    for (int i = 0; i < gNTerm; i++) if (gTerm[i].id == id) return gTerm[i].type;
    return 0;
}

static void ParseConfig(const uint8_t *p) {
    if (!p) return;
    uint16_t total = (uint16_t)(p[2] | (p[3] << 8));
    int off = 0;
    while (off + 2 <= total) {
        uint8_t len = p[off];
        if (len == 0) break;
        uint8_t type = p[off + 1];
        if (type == 4 && len >= 9) {
            if (p[off + 5] == 1 && p[off + 6] == 1) gACInterface = p[off + 2];
        } else if (type == 0x24 && len >= 6 && p[off + 2] == 0x02) {
            // INPUT_TERMINAL
            uint8_t tid = p[off + 3];
            uint16_t ttype = (uint16_t)(p[off + 4] | (p[off + 5] << 8));
            if (gNTerm < 16) { gTerm[gNTerm].id = tid; gTerm[gNTerm].type = ttype; gNTerm++; }
            DLog(@"IT id=%u type=0x%04x", tid, ttype);
        } else if (type == 0x24 && len >= 7 && p[off + 2] == 0x06) {
            // FEATURE_UNIT
            uint8_t uid = p[off + 3];
            uint8_t src = p[off + 4];
            uint8_t bCS = p[off + 5];
            if (bCS == 0) bCS = 1;
            int cnt = (len - 6) / bCS;
            if (cnt > 16) cnt = 16;
            if (gNFU < 8) {
                gFU[gNFU].id = uid; gFU[gNFU].src = src; gFU[gNFU].n = cnt;
                for (int i = 0; i < cnt; i++) {
                    uint16_t v = 0;
                    for (int k = 0; k < bCS && k < 2; k++)
                        v |= (uint16_t)p[off + 6 + i * bCS + k] << (8 * k);
                    gFU[gNFU].ctl[i] = (uint8_t)v;
                }
                DLog(@"FU id=%u src=%u bCS=%u ctl0=0x%02x ctl1=0x%02x ctl2=0x%02x",
                     uid, src, bCS, gFU[gNFU].ctl[0], cnt > 1 ? gFU[gNFU].ctl[1] : 0,
                     cnt > 2 ? gFU[gNFU].ctl[2] : 0);
                gNFU++;
            }
        }
        off += len;
    }
}

static void ChooseMicFeatureUnit(void) {
    gFeatureUnit = 0;
    gNumControls = 0;
    memset(gBma, 0, sizeof(gBma));
    int chosen = -1;
    // 1) source 终端类型是 Microphone (0x0201) 且有通道音量
    for (int i = 0; i < gNFU; i++) {
        if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2) && TermType(gFU[i].src) == 0x0201) { chosen = i; break; }
    }
    // 2) 退而求其次：任意有通道音量且 source 不是 speaker 的
    if (chosen < 0) {
        for (int i = 0; i < gNFU; i++) {
            if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2) && TermType(gFU[i].src) != 0x0301) { chosen = i; break; }
        }
    }
    // 3) 最后：任意有通道音量的
    if (chosen < 0) {
        for (int i = 0; i < gNFU; i++) {
            if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2)) { chosen = i; break; }
        }
    }
    if (chosen < 0) {
        DLog(@"no volume feature unit found (nFU=%d nTerm=%d)", gNFU, gNTerm);
        return;
    }
    gFeatureUnit = gFU[chosen].id;
    gNumControls = gFU[chosen].n;
    for (int i = 0; i < gNumControls; i++) gBma[i] = gFU[chosen].ctl[i];
    DLog(@"chosen FU id=%u src=%u controls=%d", gFeatureUnit, gFU[chosen].src, gNumControls);
}

static BOOL OpenDevice(BOOL verbose) {
    if (gDev) return YES;
    void *h = dlopen("/System/Library/PrivateFrameworks/IOUSBHost.framework/IOUSBHost", RTLD_NOW);
    if (!h) { if (verbose) DLog(@"dlopen IOUSBHost failed"); return NO; }
    Class cls = objc_getClass("IOUSBHostDevice");
    if (!cls) { if (verbose) DLog(@"no IOUSBHostDevice class"); return NO; }
    uint32_t serv = FindQ2UService();
    if (!serv) { if (verbose) DLog(@"Q2U 未连接"); return NO; }

    dispatch_queue_t q = dispatch_queue_create("micgaind.q", NULL);
    NSError *err = nil;
    fn_init initFn = (fn_init)(void *)objc_msgSend;
    gDev = initFn([cls alloc],
                  sel_registerName("initWithIOService:queue:error:interestHandler:"),
                  serv, q, &err, nil);
    if (!gDev) {
        if (verbose) DLog(@"initWithIOService failed: %@", err.localizedDescription);
        return NO;
    }
    err = nil;
    fn_open openFn = (fn_open)(void *)objc_msgSend;
    BOOL ok = openFn(gDev, sel_registerName("openWithOptions:error:"), 0, &err);
    if (!ok) {
        if (verbose) DLog(@"openWithOptions failed: %@", err.localizedDescription);
        gDev = nil;
        return NO;
    }
    fn_cfg cfgFn = (fn_cfg)(void *)objc_msgSend;
    const uint8_t *cfg = (const uint8_t *)cfgFn(gDev, sel_registerName("configurationDescriptor"));
    gACInterface = 0xFF; gNTerm = 0; gNFU = 0;
    ParseConfig(cfg);
    ChooseMicFeatureUnit();
    if (verbose) {
        DLog(@"opened Q2U AC iface=%u FU=%u controls=%d", gACInterface, gFeatureUnit, gNumControls);
        for (int i = 0; i < gNumControls; i++) {
            BOOL ok2 = NO;
            int16_t v = UACRead((uint8_t)i, &ok2);
            DLog(@"   GET_CUR ch=%d ok=%d raw=%d dB=%.2f", i, ok2, v, v / 256.0);
        }
    }
    return YES;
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
    return sendFn(gDev, sel_registerName("sendDeviceRequest:data:bytesTransferred:error:"),
                  r, data, &xfer, &err);
}

static int16_t UACRead(uint8_t ch, BOOL *okp) {
    MGUsbReq r = { 0xA1, 0x81, (uint16_t)((0x02 << 8) | ch),
                   (uint16_t)((gFeatureUnit << 8) | gACInterface), 2 };
    NSMutableData *data = [NSMutableData dataWithLength:2];
    uint64_t xfer = 0;
    NSError *err = nil;
    fn_send sendFn = (fn_send)(void *)objc_msgSend;
    BOOL ok = sendFn(gDev, sel_registerName("sendDeviceRequest:data:bytesTransferred:error:"),
                     r, data, &xfer, &err);
    if (okp) *okp = ok;
    if (!ok || data.length < 2) return 0;
    const uint8_t *b = data.bytes;
    return (int16_t)(b[0] | (b[1] << 8));
}

// ---------- 偏好 ----------

static NSString *FindPrefsPath(void) {
    glob_t g;
    if (glob([kAppGroupGlob UTF8String], 0, NULL, &g) == 0 && g.gl_pathc > 0) {
        NSString *p = nil;
        for (size_t i = 0; i < g.gl_pathc; i++) {
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                               [NSString stringWithUTF8String:g.gl_pathv[i]]];
            if (d && d[@"gain"]) { p = [NSString stringWithUTF8String:g.gl_pathv[i]]; break; }
        }
        globfree(&g);
        if (p) return p;
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:kPrefsPath]) return kPrefsPath;
    return nil;
}

static BOOL ReadPrefs(BOOL *enabled, double *gain) {
    NSString *p = FindPrefsPath();
    if (!p) return NO;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
    if (!d) return NO;
    id e = d[@"enabled"];
    *enabled = [e respondsToSelector:@selector(boolValue)] ? [e boolValue] : YES;
    id g = d[@"gain"];
    *gain = [g respondsToSelector:@selector(doubleValue)] ? [g doubleValue] : 0.5;
    if (*gain < 0) *gain = 0;
    if (*gain > 1) *gain = 1;
    return YES;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        DLog(@"started uid=%d", getuid());
        double applied = -1;
        time_t lastTry = 0;
        for (;;) {
            @autoreleasepool {
                BOOL enabled = YES; double gain = 0.5;
                if (!ReadPrefs(&enabled, &gain)) { sleep(1); continue; }
                if (!enabled) { sleep(1); continue; }
                if (applied < 0 || fabs(gain - applied) > 0.0005) {
                    if (gDev || time(NULL) - lastTry >= 5) {
                        lastTry = time(NULL);
                        if (OpenDevice(applied < 0)) {
                            double db = -14.0 + 36.0 * gain;
                            int16_t raw = (int16_t)lround(db * 256.0);
                            int n = 0;
                            for (int i = 0; i < gNumControls; i++) {
                                if (!(gBma[i] & 2)) continue;
                                BOOL w = UACWrite((uint8_t)i, raw);
                                BOOL ok2 = NO;
                                int16_t back = UACRead((uint8_t)i, &ok2);
                                DLog(@"   ch=%d write=%d read.ok=%d read=%.2f dB", i, w, ok2, back / 256.0);
                                if (w) n++;
                            }
                            DLog(@"apply gain=%.2f db=%.1f raw=%d wrote=%d", gain, db, raw, n);
                            if (n > 0) applied = gain;
                        }
                    }
                }
                sleep(1);
            }
        }
        return 0;
    }
}
