// MicGain Tweak.x  v1.0.1
// v1.0.1：不管 isInputGainSettable 直接尝试 setInputGain；setActive 后多次重试；按进程写 diag

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <unistd.h>
#import <substrate.h>

static NSString * const kDomain = @"com.jdev.micgain";
static NSString * const kDiag   = @"com.jdev.micgain.diag";

static void MGDiag(NSString *key, NSString *val) {
    if (!key) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFStringRef)(val ?: @""),
                             (__bridge CFStringRef)kDiag);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kDiag);
}

static BOOL MGBoolPref(NSString *key, BOOL def) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)kDomain));
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue];
    return def;
}

static float MGGainPref(void) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("gain"),
                                                        (__bridge CFStringRef)kDomain));
    double d = 0.5;
    if ([v respondsToSelector:@selector(doubleValue)]) d = [v doubleValue];
    if (d < 0.0) d = 0.0;
    if (d > 1.0) d = 1.0;
    return (float)d;
}

static NSString *MGProcName(void) {
    NSString *n = [NSProcessInfo processInfo].processName;
    return n.length ? n : @"?";
}

static void MGApply(NSString *why) {
    if (!MGBoolPref(@"enabled", YES)) return;

    Class cls = NSClassFromString(@"AVAudioSession");
    if (!cls) return;

    id session = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("sharedInstance"));
    if (!session) return;

    SEL selSettable = sel_registerName("isInputGainSettable");
    SEL selGain     = sel_registerName("inputGain");
    SEL selSetter   = sel_registerName("setInputGain:error:");

    BOOL settable = [session respondsToSelector:selSettable]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(session, selSettable) : NO;

    float before = [session respondsToSelector:selGain]
        ? ((float (*)(id, SEL))objc_msgSend)(session, selGain) : -1.0f;

    float want = MGGainPref();
    BOOL ok = NO;
    NSString *errDesc = @"n/a";

    // 不看 isInputGainSettable，直接试，把返回值与 NSError 都记下来
    if ([session respondsToSelector:selSetter]) {
        NSError *err = nil;
        ok = ((BOOL (*)(id, SEL, float, NSError **))objc_msgSend)(session, selSetter, want, &err);
        errDesc = err ? (err.localizedDescription ?: @"err") : @"nil";
    } else {
        errDesc = @"no-selector";
    }

    float after = [session respondsToSelector:selGain]
        ? ((float (*)(id, SEL))objc_msgSend)(session, selGain) : -1.0f;

    NSString *line = [NSString stringWithFormat:@"%@ settable=%d want=%.2f before=%.2f after=%.2f ok=%d err=%@",
                      why ?: @"", settable, want, before, after, ok, errDesc];
    MGDiag(@"last_apply", line);
    MGDiag([NSString stringWithFormat:@"apply_%@", MGProcName()], line);
}

static void MGApplyDelayed(NSString *why) {
    dispatch_async(dispatch_get_main_queue(), ^{
        MGApply(why);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ MGApply([why stringByAppendingString:@"+0.4s"]); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ MGApply([why stringByAppendingString:@"+1.2s"]); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ MGApply([why stringByAppendingString:@"+2.5s"]); });
}

@interface AVAudioSession : NSObject
- (BOOL)setActive:(BOOL)active error:(NSError **)error;
- (BOOL)setActive:(BOOL)active withOptions:(NSUInteger)options error:(NSError **)error;
@end

%group MGHook
%hook AVAudioSession

- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    BOOL r = %orig;
    if (r && active) MGApplyDelayed(@"setActive:error:");
    return r;
}

- (BOOL)setActive:(BOOL)active withOptions:(NSUInteger)options error:(NSError **)error {
    BOOL r = %orig;
    if (r && active) MGApplyDelayed(@"setActive:withOptions:error:");
    return r;
}

%end
%end

%ctor {
    NSString *pname = MGProcName();
    BOOL hasClass = (objc_getClass("AVAudioSession") != nil);
    MGDiag([NSString stringWithFormat:@"ctor_%@", pname],
           [NSString stringWithFormat:@"class=%d pid=%d", hasClass, getpid()]);
    if (hasClass) {
        MGDiag(@"ctor", [NSString stringWithFormat:@"%@ pid=%d", pname, getpid()]);
        %init(MGHook);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        MGApply(@"ctor+3s");
    });
}
