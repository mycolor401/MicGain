// micgainctl —— 查/设置 USB 麦克风（Samson Q2U）的输入音量
// 用法：
//   micgainctl list        列出 CoreAudio HAL 音频设备
//   micgainctl get         打印 Q2U 输入音量
//   micgainctl set <0-100> 设 Q2U 输入音量（HAL，iOS 上大概率无效）
//   micgainctl probe       探测 IOUSBHost 框架：类/方法、IOServiceOpen 返回码

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>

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
        uint32_t tr = 0;
        AOCopyU32(dev, AO_DEV_PROP_TRANSPORT, AO_SCOPE_GLOBAL, &tr);
        int ins = AOStreamCount(dev, AO_SCOPE_INPUT);
        printf("  id=%u  name=%s  transport=%c%c%c%c  inputStreams=%d\n",
               dev, name.UTF8String,
               (char)(tr >> 24), (char)(tr >> 16), (char)(tr >> 8), (char)tr, ins);
        if (verbose && ins > 0) {
            for (uint32_t elem = 0; elem <= 2; elem++) {
                float sc = 0;
                BOOL hs = AOScalar(dev, elem, &sc);
                printf("      elem=%u scalar=%s%.3f\n", elem, hs ? "" : "x", sc);
            }
        }
    }
}

// ---------- IOUSBHost 探测 ----------

typedef uint32_t (*fn_IOServiceMatching)(const char *);
typedef uint32_t (*fn_IOServiceGetMatchingServices)(uint32_t mainPort, CFDictionaryRef matching, uint32_t *existing);
typedef uint32_t (*fn_IOIteratorNext)(uint32_t iter);
typedef uint32_t (*fn_IOServiceOpen)(uint32_t service, uint32_t owningTask, uint32_t type, uint32_t *connect);
typedef uint32_t (*fn_IOServiceClose)(uint32_t conn);
typedef uint32_t (*fn_IOObjectRelease)(uint32_t obj);
typedef CFTypeRef (*fn_IORegistryEntryCreateCFProperty)(uint32_t entry, CFStringRef key, CFAllocatorRef alloc, uint32_t options);

static void MGProbeClasses(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/IOUSBHost.framework/IOUSBHost", RTLD_NOW);
    printf("IOUSBHost dlopen=%p %s\n", h, h ? "" : dlerror());
    int count = objc_getClassList(NULL, 0);
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    objc_getClassList(classes, count);
    for (int i = 0; i < count; i++) {
        const char *name = class_getName(classes[i]);
        if (strncmp(name, "IOUSBHost", 9) != 0) continue;
        printf("class %s\n", name);
        unsigned int mcount = 0;
        Method *ms = class_copyMethodList(classes[i], &mcount);
        for (unsigned int j = 0; j < mcount; j++) {
            printf("   -%s %s\n", sel_getName(method_getName(ms[j])), method_getTypeEncoding(ms[j]));
        }
        free(ms);
        Method *cms = class_copyMethodList(object_getClass(classes[i]), &mcount);
        for (unsigned int j = 0; j < mcount; j++) {
            printf("   +%s %s\n", sel_getName(method_getName(cms[j])), method_getTypeEncoding(cms[j]));
        }
        free(cms);
    }
    free(classes);
}

static void MGProbeIOKit(void) {
    void *k = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    printf("IOKit dlopen=%p\n", k);
    if (!k) return;
    fn_IOServiceMatching matching = (fn_IOServiceMatching)dlsym(k, "IOServiceMatching");
    fn_IOServiceGetMatchingServices getm = (fn_IOServiceGetMatchingServices)dlsym(k, "IOServiceGetMatchingServices");
    fn_IOIteratorNext next = (fn_IOIteratorNext)dlsym(k, "IOIteratorNext");
    fn_IOServiceOpen open = (fn_IOServiceOpen)dlsym(k, "IOServiceOpen");
    fn_IOServiceClose closefn = (fn_IOServiceClose)dlsym(k, "IOServiceClose");
    fn_IOObjectRelease rel = (fn_IOObjectRelease)dlsym(k, "IOObjectRelease");
    fn_IORegistryEntryCreateCFProperty prop = (fn_IORegistryEntryCreateCFProperty)dlsym(k, "IORegistryEntryCreateCFProperty");
    printf("syms: %p %p %p %p %p\n", matching, getm, next, open, prop);
    if (!matching || !getm || !next || !open || !prop) return;

    CFDictionaryRef dict = (CFDictionaryRef)matching("IOUSBHostDevice");
    uint32_t iter = 0;
    uint32_t kr = getm(0, dict, &iter);
    printf("IOServiceGetMatchingServices kr=0x%x iter=0x%x\n", kr, iter);
    if (kr != 0) return;

    uint32_t serv = 0;
    while ((serv = next(iter)) != 0) {
        CFTypeRef nameRef = prop(serv, CFSTR("USB Product Name"), NULL, 0);
        NSString *name = nameRef ? CFBridgingRelease(nameRef) : nil;
        printf("device serv=0x%x name=%s\n", serv, name.UTF8String ?: "?");
        for (uint32_t t = 0; t < 4; t++) {
            uint32_t conn = 0;
            uint32_t r = open(serv, mach_task_self(), t, &conn);
            printf("   IOServiceOpen(type=%u) -> kr=0x%x conn=0x%x\n", t, r, conn);
            if (r == 0 && closefn) closefn(conn);
        }
        if (rel) rel(serv);
    }
}

static void MGProbe(void) {
    MGProbeClasses();
    MGProbeIOKit();
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSString *cmd = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"probe";
        if ([cmd isEqualToString:@"probe"]) {
            MGProbe();
            return 0;
        }
        if (!AOLoad()) return 1;
        if ([cmd isEqualToString:@"list"]) {
            PrintDevices(YES);
        } else if ([cmd isEqualToString:@"get"] || [cmd isEqualToString:@"set"]) {
            PrintDevices(YES);
        } else {
            printf("usage: micgainctl list | probe\n");
            return 1;
        }
        return 0;
    }
}
