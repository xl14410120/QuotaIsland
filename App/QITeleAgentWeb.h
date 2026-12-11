#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.9.0：TeleAgent（星辰超级智能体）积分看板（严格只读）。
///
/// 取数通道来自《TeleAgent积分数据获取方案说明》2026-12-11 本机 + GitHub Actions 实测：
///   BASE = https://agent.teleai.com.cn/superCowork/sapi
///   GET /user/portal/companyStore/userCenter   → data.current_points_balance（字符串）
///   GET /user/portal/points/detail             → data.groups[].active[] / subItems[]
/// console.teleai.com.cn 各前缀实测为 HTML 或 404，不可用；不要换域。
///
/// 凭据：~/.teleagent-signin/cookies.json（0600）内 operToken / operationToken，
///   每次现读现用、不缓存、不写日志、不打印。两值等同账号口令。
///
/// 硬约束：
///  1) 信封必须 code==200；HTTP 200 + HTML 是 SPA 兜底，不是「0 积分」。
///  2) current_points_balance / remaining_activity_points 是字符串，必须 parseFloat。
///  3) usage_percent 是剩余%，points/detail 的 usedRate 是已用%，口径相反，不可混用。
///  4) 总余额只认 current_points_balance；activities[].balance 只是单个活动的截断值。
///  5) 逐包闭合 sum(subItems.balance)==pointsBalance 不通过就拒绝写入，不把缺失当 0。
///  6) 只读：绝不调用 checkTask?type=daily_login（领取）等任何写接口。
///  7) 响应含手机号等个人字段，只取数值，其余不透传、不落盘。
@interface QITeleAgentWeb : NSObject

/// 登录入口（凭据过期时供用户重新复制 Cookie，不做自动登录）。
+ (NSURL *)reloginURL;

/// 同步取数，必须在后台队列调用（QIStore 的 _queue）。
/// 成功返回：remaining / totalGranted / usedQuota / remainPercent / usedPercent /
///   planName / expireDays / nearestExpiry(NSDate|NSNull) / rollout30 /
///   packageCount / detail(逐包原样数组) / balanceCrossCheck。
/// 失败返回 nil 并填充 error。
+ (nullable NSDictionary *)fetchCredits:(NSError **)error;

/// 纯解析，与网络解耦，供探针用 fixture 覆盖边界，不依赖真实凭据。
+ (nullable NSDictionary *)parseUserCenter:(NSData *)ucData
                                    detail:(NSData *)detailData
                                     error:(NSError **)error;

/// 不联网的本机会话状态描述（不含任何令牌内容）。
+ (NSString *)sessionStatusText;

@end

NS_ASSUME_NONNULL_END
