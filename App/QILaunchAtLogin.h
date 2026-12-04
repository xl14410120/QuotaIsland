#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

/// 开机自启：优先用系统登录项 API（SMAppService），用户可在
/// 「系统设置 → 通用 → 登录项与扩展」里看到并管理；
/// 若本机注册失败，回落到 ~/Library/LaunchAgents plist。
/// 关闭时两条通道都会清理，避免重复启动。
@interface QILaunchAtLogin : NSObject
+ (BOOL)isEnabled;
+ (BOOL)setEnabled:(BOOL)enabled error:(NSError **)error;
+ (NSString *)statusDescription;
@end

NS_ASSUME_NONNULL_END
