#import "QILaunchAtLogin.h"
#import <ServiceManagement/ServiceManagement.h>

static NSString *const kLabel = @"local.quota-island.login";
static NSString *const kMethodKey = @"QI.loginMethod.v1";   // "sma" | "agent" | ""

static NSString *QIPlistPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/LaunchAgents/%@.plist", kLabel]];
}

static BOOL QIAgentInstalled(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:QIPlistPath()];
}

static NSError *QIErr(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:@"QILaunchAtLogin" code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

@implementation QILaunchAtLogin

+ (BOOL)isEnabled {
    if ([SMAppService mainAppService].status == SMAppServiceStatusEnabled) return YES;
    return QIAgentInstalled();
}

+ (NSString *)statusDescription {
    SMAppServiceStatus st = [SMAppService mainAppService].status;
    if (st == SMAppServiceStatusEnabled) return @"已启用 · 系统登录项（可在系统设置里管理）";
    if (st == SMAppServiceStatusRequiresApproval) return @"待批准 · 请在系统设置 → 登录项与扩展里允许";
    if (QIAgentInstalled()) return @"已启用 · LaunchAgent（下次登录生效）";
    return @"未启用";
}

+ (BOOL)setEnabled:(BOOL)enabled error:(NSError **)error {
    if (!enabled) {
        // 两条通道都清一遍，保证不留残留、不会双启动
        NSError *e1 = nil, *e2 = nil;
        SMAppService *svc = [SMAppService mainAppService];
        if (svc.status == SMAppServiceStatusEnabled ||
            svc.status == SMAppServiceStatusRequiresApproval) {
            [svc unregisterAndReturnError:&e1];
        }
        if (QIAgentInstalled()) {
            [NSFileManager.defaultManager removeItemAtPath:QIPlistPath() error:&e2];
        }
        [NSUserDefaults.standardUserDefaults setObject:@"" forKey:kMethodKey];
        if (e1 && !e2) { if (error) *error = QIErr(2, @"关闭系统登录项失败，LaunchAgent 已清理"); return NO; }
        if (e2) { if (error) *error = QIErr(3, @"删除 LaunchAgent plist 失败"); return NO; }
        return YES;
    }

    // 主路径：系统登录项。成功且状态为 enabled 才采纳。
    SMAppService *svc = [SMAppService mainAppService];
    NSError *smaErr = nil;
    BOOL ok = [svc registerAndReturnError:&smaErr];
    if (ok && svc.status == SMAppServiceStatusEnabled) {
        [NSUserDefaults.standardUserDefaults setObject:@"sma" forKey:kMethodKey];
        return YES;
    }

    // 回落：写 LaunchAgent plist。不执行 bootstrap（RunAtLoad 会在本次会话
    // 立刻拉起第二个实例），让系统在下次登录时自动加载。
    NSString *exe = [NSBundle mainBundle].executablePath;
    if (!exe.length) {
        if (error) *error = QIErr(4, @"取不到 App 可执行文件路径");
        return NO;
    }
    NSDictionary *plist = @{
        @"Label": kLabel,
        @"ProgramArguments": @[exe],
        @"RunAtLoad": @YES,
        @"KeepAlive": @NO,
        @"ProcessType": @"Interactive",
        @"LimitLoadToSessionType": @[@"Aqua"]
    };
    NSString *dir = [QIPlistPath() stringByDeletingLastPathComponent];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                          withIntermediateDirectories:YES attributes:nil error:NULL];
    BOOL written = [plist writeToFile:QIPlistPath() atomically:YES];
    if (!written) {
        if (error) *error = QIErr(5, [NSString stringWithFormat:@"系统登录项注册失败（%@），且无法写入 LaunchAgent",
                                     smaErr.localizedDescription ?: @"未知原因"]);
        return NO;
    }
    [NSUserDefaults.standardUserDefaults setObject:@"agent" forKey:kMethodKey];
    return YES;
}

@end
