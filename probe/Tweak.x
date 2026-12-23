// KGProbe — 探针：记录全民K歌 (com.tencent.QQKSong) 的 AVAudioSession 配置，用来定位破音来源
// 日志写到 App 自己的 tmp 目录：<App数据容器>/tmp/kgprobe.log

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

static NSString *KGLogPath(void) {
    static NSString *p = nil;
    if (!p) p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"kgprobe.log"];
    return p;
}

static void KLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[KGProbe] %@", msg);
    NSString *line = [NSString stringWithFormat:@"%@\n", msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:KGLogPath()];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:KGLogPath() contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:KGLogPath()];
    }
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

static void KLogSession(NSString *tag) {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    KLog(@"%@ cat=%@ mode=%@ opts=0x%lx sr=%.0f buf=%.4f inCh=%lu outCh=%lu inGain=%.2f settable=%d outVol=%.2f",
         tag, s.category, s.mode, (unsigned long)s.categoryOptions, s.sampleRate, s.IOBufferDuration,
         (unsigned long)s.inputNumberOfChannels, (unsigned long)s.outputNumberOfChannels,
         s.inputGain, (int)s.isInputGainSettable, s.outputVolume);
}

%ctor {
    KLog(@"=== KGProbe loaded pid=%d ===", getpid());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        KLogSession(@"initial");
    });
}

%hook AVAudioSession

- (BOOL)setCategory:(NSString *)category error:(NSError **)error {
    KLog(@"CALL setCategory: cat=%@", category);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@", r, error ? *error : nil);
    return r;
}

- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode options:(NSUInteger)options error:(NSError **)error {
    KLog(@"CALL setCategory:mode:options: cat=%@ mode=%@ opt=0x%lx", category, mode, (unsigned long)options);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@", r, error ? *error : nil);
    KLogSession(@"  after");
    return r;
}

- (BOOL)setCategory:(NSString *)category withOptions:(NSUInteger)options error:(NSError **)error {
    KLog(@"CALL setCategory:withOptions: cat=%@ opt=0x%lx", category, (unsigned long)options);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@", r, error ? *error : nil);
    KLogSession(@"  after");
    return r;
}

- (BOOL)setMode:(NSString *)mode error:(NSError **)error {
    KLog(@"CALL setMode: %@", mode);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@", r, error ? *error : nil);
    return r;
}

- (BOOL)setActive:(BOOL)active withOptions:(NSUInteger)options error:(NSError **)error {
    KLog(@"CALL setActive:%d opt=0x%lx", (int)active, (unsigned long)options);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@", r, error ? *error : nil);
    KLogSession(@"  after");
    return r;
}

- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    KLog(@"CALL setActive:%d (no opt)", (int)active);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@", r, error ? *error : nil);
    return r;
}

- (BOOL)setInputGain:(float)gain error:(NSError **)error {
    KLog(@"CALL setInputGain:%.3f", gain);
    BOOL r = %orig;
    KLog(@"  ret=%d err=%@ nowInGain=%.3f", r, error ? *error : nil,
         [AVAudioSession sharedInstance].inputGain);
    return r;
}

- (BOOL)setPreferredSampleRate:(double)rate error:(NSError **)error {
    KLog(@"CALL setPreferredSampleRate: %.0f", rate);
    return %orig;
}

- (BOOL)setPreferredIOBufferDuration:(NSTimeInterval)duration error:(NSError **)error {
    KLog(@"CALL setPreferredIOBufferDuration: %.5f", duration);
    return %orig;
}

- (BOOL)setPreferredInputNumberOfChannels:(NSInteger)count error:(NSError **)error {
    KLog(@"CALL setPreferredInputNumberOfChannels: %ld", (long)count);
    return %orig;
}

- (BOOL)overrideOutputAudioPort:(AVAudioSessionPortOverride)portOverride error:(NSError **)error {
    KLog(@"CALL overrideOutputAudioPort: %lu", (unsigned long)portOverride);
    return %orig;
}

- (BOOL)setPreferredInput:(AVAudioSessionPortDescription *)inPort error:(NSError **)error {
    KLog(@"CALL setPreferredInput: %@", inPort.portName);
    return %orig;
}

%end
