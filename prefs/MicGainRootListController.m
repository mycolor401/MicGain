#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>

@interface MicGainRootListController : PSListController
@end

static NSString *const kMGDomain = @"com.jdev.micgain";
static NSString *const kMGDiagDomain = @"com.jdev.micgain.diag";

static double MGReadNumberIn(NSString *domain, NSString *key, double fallback) {
    CFStringRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                              (__bridge CFStringRef)domain);
    double result = fallback;
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) {
            double d = 0;
            if (CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d)) result = d;
        }
        CFRelease(v);
    }
    return result;
}

static void MGWriteNumber(NSString *key, double value) {
    NSNumber *number = @(value);
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFNumberRef)number,
                             (__bridge CFStringRef)kMGDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMGDomain);
}

static void MGWriteBool(NSString *key, BOOL value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             value ? kCFBooleanTrue : kCFBooleanFalse,
                             (__bridge CFStringRef)kMGDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMGDomain);
}

static NSString *MGReadDiagString(NSString *key) {
    CFStringRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                              (__bridge CFStringRef)kMGDiagDomain);
    if (!v) return nil;
    return CFBridgingRelease(v);
}

static int MGCurrentPercent(void) {
    double g = MGReadNumberIn(kMGDomain, @"gain", 0.5);
    if (g < 0.0) g = 0.0;
    if (g > 1.0) g = 1.0;
    return (int)lround(g * 100.0);
}

static NSString *MGStatusText(void) {
    NSString *last = MGReadDiagString(@"last_apply");
    NSString *ctor = MGReadDiagString(@"ctor");
    NSString *s = @"还没应用过。请先去用 Q2U 录一次音（例如语音备忘录），再回来这里看。\n";
    if (last.length > 0) {
        s = [s stringByAppendingFormat:@"最近一次：%@\n", last];
    }
    if (ctor.length > 0) {
        s = [s stringByAppendingFormat:@"插件加载：%@", ctor];
    }
    return s;
}

@implementation MicGainRootListController

- (PSSpecifier *)groupSpecifier:(NSString *)name footer:(NSString *)footer {
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:name];
    if (footer.length > 0) {
        [group setProperty:footer forKey:@"footerText"];
    }
    return group;
}

- (PSSpecifier *)switchSpecifier:(NSString *)title key:(NSString *)key def:(BOOL)def {
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:title
                                                       target:self
                                                          set:@selector(setPreferenceValue:specifier:)
                                                          get:@selector(readPreferenceValue:)
                                                       detail:nil
                                                         cell:PSSwitchCell
                                                         edit:nil];
    [spec setProperty:key forKey:@"key"];
    [spec setProperty:kMGDomain forKey:@"defaults"];
    [spec setProperty:@(def) forKey:@"default"];
    return spec;
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;

    NSMutableArray *specs = [NSMutableArray array];

    [specs addObject:[self groupSpecifier:@""
                                   footer:@"这个值会写到 com.jdev.micgain，录制 App 激活音频会话时通过 AVAudioSession setInputGain 应用到 Q2U 的 USB 声卡。\n0% = 最小，100% = 最大（Q2U 硬件范围约 -14dB ~ +22dB），50% 是默认。"]];
    [specs addObject:[self switchSpecifier:@"启用" key:@"enabled" def:YES]];

    int pct = MGCurrentPercent();
    PSSpecifier *gain = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"麦克风增益　%d%%", pct]
                                                        target:self
                                                           set:NULL
                                                           get:NULL
                                                        detail:nil
                                                          cell:PSButtonCell
                                                          edit:nil];
    gain.buttonAction = @selector(editGain:);
    [specs addObject:gain];

    [specs addObject:[self groupSpecifier:@"状态" footer:MGStatusText()]];

    PSSpecifier *reset = [PSSpecifier preferenceSpecifierNamed:@"重置为 50%"
                                                        target:self
                                                           set:NULL
                                                           get:NULL
                                                        detail:nil
                                                          cell:PSButtonCell
                                                          edit:nil];
    reset.buttonAction = @selector(resetGain);
    [specs addObject:reset];

    _specifiers = specs;
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

- (void)editGain:(PSSpecifier *)specifier {
    int pct = MGCurrentPercent();

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"麦克风增益"
                                                                   message:@"输入 0 - 100 的百分比"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak MicGainRootListController *weakSelf = self;
    __weak UIAlertController *weakAlert = alert;

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.textAlignment = NSTextAlignmentCenter;
        textField.text = [NSString stringWithFormat:@"%d", pct];
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                             style:UIAlertActionStyleCancel
                                           handler:nil]];

    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
        NSString *text = weakAlert.textFields.firstObject.text;
        if (text.length == 0) return;
        int v = [text intValue];
        if (v < 0) v = 0;
        if (v > 100) v = 100;
        MGWriteNumber(@"gain", v / 100.0);
        [weakSelf reloadSpecifiers];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)resetGain {
    MGWriteNumber(@"gain", 0.5);
    [self reloadSpecifiers];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMGDomain);
}

@end
