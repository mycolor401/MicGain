// MicGain Tweak.x  v1.0.0
// 目的：让 USB 麦克风（Samson Q2U）的输入增益可以在「设置 → 麦克风增益」里调。
// 机制：hook AVAudioSession 的 setActive:...，会话激活成功后调用 setInputGain:error:
//       （前提 isInputGainSettable 为 YES）。结果写 com.jdev.micgain.diag 供设置页显示。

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

    if (settable && [session respondsToSelector:selSetter]) {
        NSError *err = nil;
        ok = ((BOOL (*)(id, SEL, float, NSError **))objc_msgSend)(session, selSetter, want, &err);
        if (err) errDesc = err.localizedDescription ?: @"err";
    }

    float after = [session respondsToSelector:selGain]
        ? ((float (*)(id, SEL))objc_msgSend)(session, selGain) : -1.0f;

    MGDiag(@"last_apply",
           [NSString stringWithFormat:@"%@ settable=%d want=%.2f before=%.2f after=%.2f ok=%d err=%@",
            why ?: @"", settable, want, before, after, ok, errDesc]);
}

@interface AVAudioSession : NSObject
- (BOOL)setActive:(BOOL)active error:(NSError **)error;
- (BOOL)setActive:(BOOL)active withOptions:(NSUInteger)options error:(NSError **)error;
@end

%group MGHook
%hook AVAudioSession

- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    BOOL r = %orig;
    if (r && active) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MGApply(@"setActive:error:");
        });
    }
    return r;
}

- (BOOL)setActive:(BOOL)active withOptions:(NSUInteger)options error:(NSError **)error {
    BOOL r = %orig;
    if (r && active) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MGApply(@"setActive:withOptions:error:");
        });
    }
    return r;
}

%end
%end

%ctor {
    if (objc_getClass("AVAudioSession")) {
        MGDiag(@"ctor", [NSString stringWithFormat:@"%@ pid=%d",
                         [NSProcessInfo processInfo].processName, getpid()]);
        %init(MGHook);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        MGApply(@"ctor+3s");
    });
}
