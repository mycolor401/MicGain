// micgaind — root 守护进程：读 com.jdev.micgain 里的 gain（麦克风）/ hp（耳机口），通过 UAC SET_CUR 调 Q2U
// 每秒读一次设备的麦克风真实值，被系统或硬件改回去会立刻重新写（drift 纠正）；
// 耳机口不强制回写（留给手机音量键/系统控制音量），只在设置里改 hp 时写一次。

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
static uint8_t gFeatureUnit = 0;   // 麦克风 FU
static int gNumControls = 0;
static uint8_t gBma[16];
static uint8_t gHpFU = 0;          // 耳机 FU
static int gHpCtrl = 0;
static uint8_t gHpCtl[16];
static id gDev = nil;

typedef id (*fn_init)(id, SEL, uint32_t, id, NSError * __autoreleasing *, id);
typedef BOOL (*fn_open)(id, SEL, uint64_t, NSError * __autoreleasing *);
typedef const void *(*fn_cfg)(id, SEL);
typedef BOOL (*fn_send)(id, SEL, MGUsbReq, id, uint64_t *, NSError * __autoreleasing *);

static struct { uint8_t id; uint16_t type; } gTerm[16];
static int gNTerm = 0;
static struct { uint8_t id; uint8_t src; int n; uint8_t ctl[16]; } gFU[8];
static int gNFU = 0;

static int16_t UACReadU(uint8_t unit, uint8_t ch, BOOL *okp);
static BOOL UACWriteU(uint8_t unit, uint8_t ch, int16_t raw);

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
            uint8_t tid = p[off + 3];
            uint16_t ttype = (uint16_t)(p[off + 4] | (p[off + 5] << 8));
            if (gNTerm < 16) { gTerm[gNTerm].id = tid; gTerm[gNTerm].type = ttype; gNTerm++; }
            DLog(@"IT id=%u type=0x%04x", tid, ttype);
        } else if (type == 0x24 && len >= 7 && p[off + 2] == 0x06) {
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

static void ChooseFeatureUnits(void) {
    gFeatureUnit = 0; gNumControls = 0; memset(gBma, 0, sizeof(gBma));
    gHpFU = 0; gHpCtrl = 0; memset(gHpCtl, 0, sizeof(gHpCtl));
    int chosen = -1;
    for (int i = 0; i < gNFU; i++) {
        if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2) && TermType(gFU[i].src) == 0x0201) { chosen = i; break; }
    }
    if (chosen < 0) {
        for (int i = 0; i < gNFU; i++) {
            if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2) && TermType(gFU[i].src) != 0x0301) { chosen = i; break; }
        }
    }
    if (chosen < 0) {
        for (int i = 0; i < gNFU; i++) {
            if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2)) { chosen = i; break; }
        }
    }
    if (chosen >= 0) {
        gFeatureUnit = gFU[chosen].id;
        gNumControls = gFU[chosen].n;
        for (int i = 0; i < gNumControls; i++) gBma[i] = gFU[chosen].ctl[i];
        DLog(@"chosen MIC FU id=%u src=%u controls=%d", gFeatureUnit, gFU[chosen].src, gNumControls);
    } else {
        DLog(@"no mic feature unit found");
    }

    int hpIdx = -1;
    for (int i = 0; i < gNFU; i++) {
        if (i == chosen) continue;
        if (gFU[i].n > 1 && (gFU[i].ctl[1] & 2) && TermType(gFU[i].src) != 0x0201) { hpIdx = i; break; }
    }
    if (hpIdx < 0) {
        for (int i = 0; i < gNFU; i++) {
            if (i != chosen && gFU[i].n > 1 && (gFU[i].ctl[1] & 2)) { hpIdx = i; break; }
        }
    }
    if (hpIdx >= 0) {
        gHpFU = gFU[hpIdx].id;
        gHpCtrl = gFU[hpIdx].n;
        for (int i = 0; i < gHpCtrl; i++) gHpCtl[i] = gFU[hpIdx].ctl[i];
        DLog(@"chosen HP FU id=%u src=%u controls=%d", gHpFU, gFU[hpIdx].src, gHpCtrl);
    } else {
        DLog(@"no headphone feature unit found");
    }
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
    if (!gDev) { if (verbose) DLog(@"initWithIOService failed: %@", err.localizedDescription); return NO; }
    err = nil;
    fn_open openFn = (fn_open)(void *)objc_msgSend;
    BOOL ok = openFn(gDev, sel_registerName("openWithOptions:error:"), 0, &err);
    if (!ok) { if (verbose) DLog(@"openWithOptions failed: %@", err.localizedDescription); gDev = nil; return NO; }
    fn_cfg cfgFn = (fn_cfg)(void *)objc_msgSend;
    const uint8_t *cfg = (const uint8_t *)cfgFn(gDev, sel_registerName("configurationDescriptor"));
    gACInterface = 0xFF; gNTerm = 0; gNFU = 0;
    ParseConfig(cfg);
    ChooseFeatureUnits();
    if (verbose) {
        DLog(@"opened Q2U AC iface=%u MIC=%u HP=%u", gACInterface, gFeatureUnit, gHpFU);
        for (int i = 1; i < gNumControls; i++) {
            BOOL ok2 = NO; int16_t v = UACReadU(gFeatureUnit, (uint8_t)i, &ok2);
            DLog(@"   MIC GET_CUR ch=%d ok=%d %.2f dB", i, ok2, v / 256.0);
        }
        for (int i = 1; i < gHpCtrl; i++) {
            BOOL ok2 = NO; int16_t v = UACReadU(gHpFU, (uint8_t)i, &ok2);
            DLog(@"   HP  GET_CUR ch=%d ok=%d %.2f dB", i, ok2, v / 256.0);
        }
    }
    return YES;
}

static BOOL UACWriteU(uint8_t unit, uint8_t ch, int16_t raw) {
    if (!gDev || !unit) return NO;
    MGUsbReq r = { 0x21, 0x01, (uint16_t)((0x02 << 8) | ch),
                   (uint16_t)((unit << 8) | gACInterface), 2 };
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

static int16_t UACReadU(uint8_t unit, uint8_t ch, BOOL *okp) {
    MGUsbReq r = { 0xA1, 0x81, (uint16_t)((0x02 << 8) | ch),
                   (uint16_t)((unit << 8) | gACInterface), 2 };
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

static BOOL ReadPrefs(BOOL *enabled, double *gain, double *hp) {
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
    id h = d[@"hp"];
    *hp = [h respondsToSelector:@selector(doubleValue)] ? [h doubleValue] : 0.5;
    if (*hp < 0) *hp = 0;
    if (*hp > 1) *hp = 1;
    return YES;
}

static double MicDbForGain(double gain) { return -14.0 + 36.0 * gain; }
static double HpDbForGain(double hp)    { return -30.0 + 62.0 * hp; }

static BOOL ApplyMic(double gain) {
    if (!gFeatureUnit) return NO;
    double db = MicDbForGain(gain);
    int16_t raw = (int16_t)lround(db * 256.0);
    int n = 0;
    for (int i = 1; i < gNumControls; i++) {
        if (!(gBma[i] & 2)) continue;
        BOOL w = UACWriteU(gFeatureUnit, (uint8_t)i, raw);
        BOOL ok2 = NO; int16_t back = UACReadU(gFeatureUnit, (uint8_t)i, &ok2);
        DLog(@"   MIC ch=%d write=%d read=%.2f dB", i, w, back / 256.0);
        if (w) n++;
    }
    DLog(@"apply MIC gain=%.2f db=%.1f raw=%d wrote=%d", gain, db, raw, n);
    return n > 0;
}

static BOOL ApplyHP(double hp) {
    if (!gHpFU) return NO;
    double db = HpDbForGain(hp);
    int16_t raw = (int16_t)lround(db * 256.0);
    int n = 0;
    for (int i = 1; i < gHpCtrl; i++) {
        if (!(gHpCtl[i] & 2)) continue;
        BOOL w = UACWriteU(gHpFU, (uint8_t)i, raw);
        BOOL ok2 = NO; int16_t back = UACReadU(gHpFU, (uint8_t)i, &ok2);
        DLog(@"   HP  ch=%d write=%d read=%.2f dB", i, w, back / 256.0);
        if (w) n++;
    }
    DLog(@"apply HP hp=%.2f db=%.1f raw=%d wrote=%d", hp, db, raw, n);
    return n > 0;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        DLog(@"started uid=%d", getuid());
        double appliedMic = -1, appliedHp = -1;
        double lastHpSeen = -999.0;
        time_t lastTry = 0;
        for (;;) {
            @autoreleasepool {
                BOOL enabled = YES; double gain = 0.5, hp = 0.5;
                if (!ReadPrefs(&enabled, &gain, &hp)) { sleep(1); continue; }
                if (!enabled) { sleep(1); continue; }

                BOOL needMic = (appliedMic < 0 || fabs(gain - appliedMic) > 0.0005);
                BOOL needHp  = (appliedHp  < 0 || fabs(hp - appliedHp) > 0.0005);

                if (!gDev) {
                    if (time(NULL) - lastTry >= 5) {
                        lastTry = time(NULL);
                        if (OpenDevice(appliedMic < 0)) { needMic = YES; needHp = YES; }
                    }
                } else {
                    // 麦克风：每秒校验设备真实值，被系统/硬件改回去就重写
                    if (!needMic && gFeatureUnit) {
                        BOOL ok = NO; int16_t v = UACReadU(gFeatureUnit, 1, &ok);
                        if (!ok) {
                            DLog(@"device lost, will reopen");
                            gDev = nil; appliedMic = -1; appliedHp = -1; needMic = YES; needHp = YES;
                        } else if (lround(v / 256.0) != lround(MicDbForGain(gain))) {
                            DLog(@"MIC drift: dev=%.2f want=%.2f", v / 256.0, MicDbForGain(gain));
                            needMic = YES;
                        }
                    }
                    // 耳机口：只观测，不强制回写（留给手机音量键 / 系统去调）
                    if (gDev && gHpFU) {
                        BOOL ok = NO; int16_t v = UACReadU(gHpFU, 1, &ok);
                        if (!ok) {
                            DLog(@"device lost, will reopen");
                            gDev = nil; appliedMic = -1; appliedHp = -1; needMic = YES; needHp = YES;
                        } else {
                            double dv = v / 256.0;
                            if (lround(dv) != lround(HpDbForGain(hp)) && fabs(dv - lastHpSeen) > 0.5) {
                                DLog(@"HP 现值 %.2f dB（不是设置里的 %.2f，未强制回写）", dv, HpDbForGain(hp));
                                lastHpSeen = dv;
                            }
                        }
                    }
                }

                if (gDev && (needMic || needHp)) {
                    if (needMic && ApplyMic(gain)) appliedMic = gain;
                    if (needHp && ApplyHP(hp)) appliedHp = hp;
                }
                sleep(1);
            }
        }
        return 0;
    }
}
