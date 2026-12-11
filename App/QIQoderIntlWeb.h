#import <Foundation/Foundation.h>
#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

/// v1.8.7：Qoder 国际版官网「用量明细」只读取数。
/// 与 SDK（getUsageInfo）不同口径：官网 big_model_credits 给出套餐内 + 个人资源包
/// + 总可用，且带逐资源包到期明细（SDK 不返回逐包）。与 Qoder CN 同构，域名换 qoder.com。
/// 只读：仅一个 GET，不调用任何写接口；凭据现取现用，只发 qoder_session_cookie。
@interface QIQoderIntlWeb : NSObject

/// 国际站登录入口（实测 qoder.com/account/usage 的 302 Location）。
+ (NSURL *)reloginURL;

/// 返回与 QIQoderWeb 同构的字典：ok / used / total / remaining / percentage /
/// packageCount / nearestExpiry(NSDate|NSNull) / soonCount / soonCredits /
/// detail(逐包原样数组) / cookieSource。
/// 另外带 planRemaining / planTotal / totalRemaining（total_quota 口径）。
/// 失败返回 nil 并写 error。
+ (nullable NSDictionary *)fetchUsage:(NSError **)error;

/// v1.8.10：把官网返回的 JSON 解析成上面的字典，与网络层解耦，供探针用 fixture
/// 覆盖 dedicated 桶 / 字段缺失 / 负值 / 秒级时间戳 / 过期包等边界，不依赖真实网络。
+ (nullable NSDictionary *)parseUsageData:(NSData *)data error:(NSError **)error;

/// 会话状态文案（设置窗诊断用）：已授权 / 未授权，主密钥字节数与权限。
+ (NSString *)sessionStatusText;

@end

NS_ASSUME_NONNULL_END
