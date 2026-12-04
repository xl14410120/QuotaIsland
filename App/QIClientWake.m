#import "QIClientWake.h"
#import <AppKit/AppKit.h>
#import <signal.h>
#import <unistd.h>
#import <stdlib.h>
#import <stdarg.h>
#import <string.h>
#import <unistd.h>
#import <sys/socket.h>
#import <sys/un.h>

static void QIWakeLog(const char *fmt, ...) {
    if (!getenv("QI_DEBUG_TIMING")) return;
    va_list ap; va_start(ap, fmt);
    fprintf(stderr, "[wake] "); vfprintf(stderr, fmt, ap); fprintf(stderr, "\n");
    va_end(ap);
}

static NSString *QIBundleId(QIWakeTarget t) {
    return t == QIWakeTargetWorkBuddyIntl
        ? @"com.workbuddy.workbuddy-ai"
        : @"com.tencent.workbuddy.mac";
}

static NSString *QIEndpointPath(QIWakeTarget t) {
    NSString *rel = t == QIWakeTargetWorkBuddyIntl
        ? @".workbuddy-ai/wbipc/endpoint.json"
        : @".workbuddy/wbipc/endpoint.json";
    return [NSHomeDirectory() stringByAppendingPathComponent:rel];
}

/// 文件存在不等于可用：客户端退出后 endpoint.json 可能残留，只判断文件
/// 会让恢复流程白等 7 秒，也会让下一次兜底误以为 IPC 仍通。
/// 直接对 Unix socket 做一次 connect，能连上才算真正就绪。
static BOOL QIEndpointLive(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d.length) return NO;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    NSString *ep = [j isKindOfClass:NSDictionary.class] ? j[@"endpoint"] : nil;
    if (![ep isKindOfClass:NSString.class] || !ep.length) return NO;
    NSString *sockPath = [ep hasPrefix:@"unix://"] ? [ep substringFromIndex:7] : ep;
    if (!sockPath.length || sockPath.length >= sizeof(((struct sockaddr_un *)0)->sun_path)) return NO;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sockPath.UTF8String, sizeof(addr.sun_path));
    int ok = connect(fd, (struct sockaddr *)&addr, SUN_LEN(&addr));
    close(fd);
    return ok == 0;
}

static void QIWaitEndpoint(NSString *path, BOOL wantPresent, NSTimeInterval limit,
                           NSTimeInterval *outElapsed) {
    NSDate *start = [NSDate date];
    while ([[NSDate date] timeIntervalSinceDate:start] < limit) {
        BOOL present = QIEndpointLive(path);
        if (present == wantPresent) break;
        [NSThread sleepForTimeInterval:0.10];
    }
    if (outElapsed) *outElapsed = [[NSDate date] timeIntervalSinceDate:start];
}

@implementation QIClientWake

+ (NSString *)displayNameForTarget:(QIWakeTarget)target {
    return target == QIWakeTargetWorkBuddyIntl ? @"WorkBuddy AI" : @"WorkBuddy";
}

+ (BOOL)endpointReadyForTarget:(QIWakeTarget)target {
    return QIEndpointLive(QIEndpointPath(target));
}

+ (BOOL)ensureEndpointForTarget:(QIWakeTarget)target
                    wasLaunched:(BOOL *)wasLaunched
                        elapsed:(NSTimeInterval *)elapsed {
    if (wasLaunched) *wasLaunched = NO;
    if (elapsed) *elapsed = 0;
    NSString *path = QIEndpointPath(target);
    NSDate *start = [NSDate date];

    // 客户端已在运行、只是 endpoint 尚未写完时，先给一点时间，不重复启动。
    if (QIEndpointLive(path)) return YES;
    NSArray<NSRunningApplication *> *existing =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:QIBundleId(target)];
    if (existing.count == 0) {
        NSTask *task = [NSTask new];
        task.launchPath = @"/usr/bin/open";
        task.arguments = @[@"-b", QIBundleId(target)];
        task.standardOutput = [NSPipe pipe];
        task.standardError = [NSPipe pipe];
        @try {
            [task launch];
            [task waitUntilExit];
        } @catch (NSException *exception) {
            QIWakeLog("launch failed: %s", exception.description.UTF8String ?: "?");
            if (elapsed) *elapsed = [[NSDate date] timeIntervalSinceDate:start];
            return NO;
        }
        QIWakeLog("launch returned after %.2fs", [[NSDate date] timeIntervalSinceDate:start]);
        if (wasLaunched) *wasLaunched = YES;
    }

    NSTimeInterval waited = 0;
    QIWaitEndpoint(path, YES, 12.0, &waited);
    QIWakeLog("wait endpoint %.2fs ready=%d", waited, QIEndpointLive(path));
    if (elapsed) *elapsed = [[NSDate date] timeIntervalSinceDate:start];
    return QIEndpointLive(path);
}

+ (void)restoreIfLaunched:(BOOL)wasLaunched target:(QIWakeTarget)target {
    if (!wasLaunched) return;
    NSString *path = QIEndpointPath(target);
    NSArray<NSRunningApplication *> *apps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:QIBundleId(target)];
    NSDate *t0 = [NSDate date];
    NSTimeInterval ignored = 0;
    QIWakeLog("restore target=%s, %lu main app(s)",
              [self displayNameForTarget:target].UTF8String, (unsigned long)apps.count);

    // 不发 [app terminate]：Electron 的 quit 事件会让 daemon 把主进程重新拉起，
    // 实测会留下一个用户没主动打开过的客户端。直接对该 App 的全部进程
    // 一次性 TERM（含 daemon / helper），再补一轮处理竞态中新起的进程。
    // 不用 kill -9，保证 Electron 有机会清理自己的临时状态。
    NSString *pattern = [NSString stringWithFormat:@"/Applications/%@.app",
                         [self displayNameForTarget:target]];
    for (NSUInteger pass = 0; pass < 2; pass++) {
        NSTask *task = [NSTask new];
        task.launchPath = @"/usr/bin/pkill";
        task.arguments = @[@"-TERM", @"-f", pattern];
        task.standardOutput = [NSPipe pipe];
        task.standardError = [NSPipe pipe];
        @try {
            [task launch];
            [task waitUntilExit];
        } @catch (NSException *exception) {
            QIWakeLog("pkill failed: %s", exception.description.UTF8String ?: "?");
        }
        if (pass == 0) [NSThread sleepForTimeInterval:0.4];
    }
    QIWaitEndpoint(path, NO, 1.5, &ignored);
    QIWakeLog("after restore %.2fs endpointGone=%d", ignored, !QIEndpointLive(path));
    QIWakeLog("restore total %.2fs", [[NSDate date] timeIntervalSinceDate:t0]);
}

@end
