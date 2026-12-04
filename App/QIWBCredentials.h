#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.5：从本机 WorkBuddy / WorkBuddy AI 登录会话中只读解出的账户凭据。
/// 只存在于内存中，不写钥匙串、不写文件、不进日志。
@interface QIWBCredential : NSObject
@property (nonatomic, copy) NSString *token;
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, assign) NSTimeInterval expiresAt;   // Unix 秒
@property (nonatomic, assign) long long modified;        // 会话文件 mtime（毫秒）
@end

/// 凭据缓存。常规刷新零外部进程；仅在「首次 / 会话文件变化 / 令牌临近到期 /
/// 用户主动刷新」时运行一次无窗口的只读导入器。
@interface QIWBCredentials : NSObject
+ (instancetype)shared;

- (nullable QIWBCredential *)credentialForInternational:(BOOL)intl;
- (void)invalidate;                                   // 下次取用强制重新导入
- (nullable NSString *)lastError;
- (nullable NSDate *)expiryDateForInternational:(BOOL)intl;
- (NSString *)statusText;                             // 设置窗口用
- (NSDictionary *)diagnostics;                        // QI_PROBE=credentials 用（不含令牌）
@end

NS_ASSUME_NONNULL_END
