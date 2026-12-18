// micgainctl —— 用 CoreAudio HAL 查/设置 USB 麦克风（Samson Q2U）的输入音量
// 用法：
//   micgainctl list        列出所有音频设备及输入音量属性
//   micgainctl get         打印 Q2U 输入音量
//   micgainctl set <0-100> 设 Q2U 输入音量（百分比）

#import <Foundation/Foundation.h>
#import <dlfcn.h>

#define AO_SYS_OBJECT            1
#define AO_SCOPE_GLOBAL          'glob'
#define AO_SCOPE_INPUT           'inpt'
#define AO_PROP_NAME             'lnam'
#define AO_PROP_DEVICES          'dev#'
#define AO_DEV_PROP_UID          'uid '
#define AO_DEV_PROP_TRANSPORT    'tran'
#define AO_DEV_PROP_STREAMS      'stm#'
#define AO_DEV_PROP_VOL_SCALAR   'volm'
#define AO_DEV_PROP_VOL_DB       'vold'
#define AO_DEV_PROP_VOL_DBRANGE  'vdrc'
#define AO_ELEMENT_MAIN          0
#define AO_TRANSPORT_USB         'usb '
#define AO_TRANSPORT_USB2        0x75736261  /* 'usba' */

typedef uint32_t AOID;

typedef struct {
    uint32_t mSelector;
    uint32_t mScope;
    uint32_t mElement;
} AOAddr;

typedef struct { double mMinimum; double mMaximum; } AOValueRange;

typedef int32_t (*fn_getdata)(AOID, const AOAddr *, uint32_t, const void *, uint32_t *, void *);
typedef int32_t (*fn_getsizedata)(AOID, const AOAddr *, uint32_t, const void *, uint32_t *);
typedef int32_t (*fn_setdata)(AOID, const AOAddr *, uint32_t, const void *, uint32_t, const void *);
typedef int32_t (*fn_issettable)(AOID, const AOAddr *, uint8_t *);

typedef struct {
    void *handle;
    fn_getdata getdata;
    fn_getsizedata getsizedata;
    fn_setdata setdata;
    fn_issettable issettable;
} AOApi;

static AOApi gAPI = {0};

static BOOL AOLoad(void) {
    if (gAPI.handle) return YES;
    gAPI.handle = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW);
    if (!gAPI.handle) { printf("dlopen AudioToolbox failed: %s\n", dlerror()); return NO; }
    gAPI.getdata     = (fn_getdata)dlsym(gAPI.handle, "AudioObjectGetPropertyData");
    gAPI.getsizedata = (fn_getsizedata)dlsym(gAPI.handle, "AudioObjectGetPropertyDataSize");
    gAPI.setdata     = (fn_setdata)dlsym(gAPI.handle, "AudioObjectSetPropertyData");
    gAPI.issettable  = (fn_issettable)dlsym(gAPI.handle, "AudioObjectIsPropertySettable");
    printf("api: get=%p size=%p set=%p settable=%p\n",
           gAPI.getdata, gAPI.getsizedata, gAPI.setdata, gAPI.issettable);
    return (gAPI.getdata && gAPI.getsizedata && gAPI.setdata);
}

static NSString *AOCopyString(AOID obj, uint32_t sel) {
    AOAddr a = { sel, AO_SCOPE_GLOBAL, AO_ELEMENT_MAIN };
    CFStringRef s = NULL;
    uint32_t size = sizeof(s);
    if (gAPI.getdata(obj, &a, 0, NULL, &size, &s) != 0 || !s) return nil;
    return CFBridgingRelease(s);
}

static BOOL AOCopyU32(AOID obj, uint32_t sel, uint32_t scope, uint32_t *out) {
    AOAddr a = { sel, scope, AO_ELEMENT_MAIN };
    uint32_t v = 0, size = sizeof(v);
    if (gAPI.getdata(obj, &a, 0, NULL, &size, &v) != 0) return NO;
    if (out) *out = v;
    return YES;
}

static int AOStreamCount(AOID dev, uint32_t scope) {
    AOAddr a = { AO_DEV_PROP_STREAMS, scope, AO_ELEMENT_MAIN };
    uint32_t size = 0;
    if (gAPI.getsizedata(dev, &a, 0, NULL, &size) != 0) return -1;
    return size / sizeof(AOID);
}

static BOOL AOScalar(AOID dev, uint32_t elem, float *out) {
    AOAddr a = { AO_DEV_PROP_VOL_SCALAR, AO_SCOPE_INPUT, elem };
    float v = 0; uint32_t size = sizeof(v);
    if (gAPI.getdata(dev, &a, 0, NULL, &size, &v) != 0) return NO;
    if (out) *out = v;
    return YES;
}

static BOOL AODB(AOID dev, uint32_t elem, float *out) {
    AOAddr a = { AO_DEV_PROP_VOL_DB, AO_SCOPE_INPUT, elem };
    float v = 0; uint32_t size = sizeof(v);
    if (gAPI.getdata(dev, &a, 0, NULL, &size, &v) != 0) return NO;
    if (out) *out = v;
    return YES;
}

static BOOL AODBRange(AOID dev, uint32_t elem, double *lo, double *hi) {
    AOAddr a = { AO_DEV_PROP_VOL_DBRANGE, AO_SCOPE_INPUT, elem };
    AOValueRange r = {0,0}; uint32_t size = sizeof(r);
    if (gAPI.getdata(dev, &a, 0, NULL, &size, &r) != 0) return NO;
    if (lo) *lo = r.mMinimum;
    if (hi) *hi = r.mMaximum;
    return YES;
}

static BOOL AOIsSettable(AOID dev, uint32_t elem) {
    AOAddr a = { AO_DEV_PROP_VOL_SCALAR, AO_SCOPE_INPUT, elem };
    uint8_t s = 0;
    if (!gAPI.issettable) return NO;
    if (gAPI.issettable(dev, &a, &s) != 0) return NO;
    return s != 0;
}

static NSArray *AODevices(void) {
    AOAddr a = { AO_PROP_DEVICES, AO_SCOPE_GLOBAL, AO_ELEMENT_MAIN };
    uint32_t size = 0;
    if (gAPI.getsizedata(AO_SYS_OBJECT, &a, 0, NULL, &size) != 0 || size == 0) return @[];
    NSMutableData *d = [NSMutableData dataWithLength:size];
    if (gAPI.getdata(AO_SYS_OBJECT, &a, 0, NULL, &size, d.mutableBytes) != 0) return @[];
    AOID *ids = (AOID *)d.bytes;
    int n = (int)(size / sizeof(AOID));
    NSMutableArray *res = [NSMutableArray array];
    for (int i = 0; i < n; i++) [res addObject:@(ids[i])];
    return res;
}

static void PrintDevices(BOOL verbose) {
    NSArray *devs = AODevices();
    printf("devices: %lu\n", (unsigned long)devs.count);
    for (NSNumber *num in devs) {
        AOID dev = num.unsignedIntValue;
        NSString *name = AOCopyString(dev, AO_PROP_NAME) ?: @"?";
        NSString *uid  = AOCopyString(dev, AO_DEV_PROP_UID) ?: @"?";
        uint32_t tr = 0;
        AOCopyU32(dev, AO_DEV_PROP_TRANSPORT, AO_SCOPE_GLOBAL, &tr);
        int ins = AOStreamCount(dev, AO_SCOPE_INPUT);
        printf("  id=%u  name=%s  transport=%c%c%c%c  inputStreams=%d\n",
               dev, name.UTF8String,
               (char)(tr >> 24), (char)(tr >> 16), (char)(tr >> 8), (char)tr, ins);
        if (verbose) printf("      uid=%s\n", uid.UTF8String);
        if (ins > 0) {
            for (uint32_t elem = 0; elem <= 2; elem++) {
                float sc = 0, db = 0; double lo = 0, hi = 0;
                BOOL hs = AOScalar(dev, elem, &sc);
                BOOL hd = AODB(dev, elem, &db);
                BOOL hr = AODBRange(dev, elem, &lo, &hi);
                BOOL st = AOIsSettable(dev, elem);
                printf("      elem=%u scalar=%s%.3f dB=%s%.2f range=%s[%.1f,%.1f] settable=%d\n",
                       elem, hs ? "" : "x", sc, hd ? "" : "x", db,
                       hr ? "" : "x", lo, hi, st);
            }
        }
    }
}

static AOID FindTargetDevice(void) {
    for (NSNumber *num in AODevices()) {
        AOID dev = num.unsignedIntValue;
        NSString *name = AOCopyString(dev, AO_PROP_NAME) ?: @"";
        NSString *uid  = AOCopyString(dev, AO_DEV_PROP_UID) ?: @"";
        if ([name rangeOfString:@"Q2U"].location != NSNotFound ||
            [name rangeOfString:@"Samson" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [uid rangeOfString:@"Samson" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return dev;
        }
    }
    return 0;
}

static int SetGainPercent(double pct) {
    AOID dev = FindTargetDevice();
    if (!dev) { printf("Q2U device not found\n"); return 2; }
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    float want = (float)(pct / 100.0);
    printf("target dev=%u want scalar=%.3f\n", dev, want);
    int okcount = 0;
    for (uint32_t elem = 0; elem <= 2; elem++) {
        if (!AOIsSettable(dev, elem)) { printf("  elem=%u not settable\n", elem); continue; }
        AOAddr a = { AO_DEV_PROP_VOL_SCALAR, AO_SCOPE_INPUT, elem };
        int32_t rc = gAPI.setdata(dev, &a, 0, NULL, sizeof(want), &want);
        float after = 0;
        AOScalar(dev, elem, &after);
        printf("  elem=%u set rc=%d after=%.3f\n", elem, rc, after);
        if (rc == 0) okcount++;
    }
    return okcount > 0 ? 0 : 3;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (!AOLoad()) return 1;
        NSString *cmd = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"list";
        if ([cmd isEqualToString:@"list"]) {
            PrintDevices(YES);
        } else if ([cmd isEqualToString:@"get"]) {
            AOID dev = FindTargetDevice();
            printf("target dev=%u\n", dev);
            if (dev) PrintDevices(NO);
        } else if ([cmd isEqualToString:@"set"] && argc > 2) {
            double pct = atof(argv[2]);
            return SetGainPercent(pct);
        } else {
            printf("usage: micgainctl list | get | set <0-100>\n");
            return 1;
        }
        return 0;
    }
}
