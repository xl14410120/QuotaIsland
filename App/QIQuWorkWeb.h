#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.7.0：QuWork 积分看板（严格只读）。
///
/// 取数通道来自《QuWork 积分数据获取方案说明》（2026-11-15 本机实测）：
///   GET https://llm.rrzu.com/api/user/self
///   GET https://llm.rrzu.com/api/user/daily-reward/status
///   鉴权 = Authorization: Bearer <accessToken>
/// Token 从本机客户端数据库只读取得：
///   ~/Library/Application Support/qurwork-desktop/qurwork-desktop.sqlite
///   SELECT session_json FROM auth_session WHERE id = 1  →  accessToken
///
/// 三条硬约束（文档明确要求）：
///  1) 鉴权失败返回 HTTP 200 而非 401，必须判断响应体的 success 字段；
///  2) 只做 GET 只读查询，绝不调用 /daily-reward/claim（会真实签到）或
///     /api/user/refresh（会签发新令牌，且需要改写客户端数据库）；
///  3) /api/user/self 的 data 里含 access_token / password 等敏感字段，
///     这里只解析 points_entitlement，令牌只在内存中使用，不写盘、不进日志。
///
/// 数值口径：total_points == permanent_points + limited_points（2 位小数），
/// 不闭合即判定数据异常、绝不显示旧值。QuWork 没有积分包明细、没有具体到期
/// 日期、没有总量上限、没有消费明细，看板不得编造这些维度。
@interface QIQuWorkWeb : NSObject

/// 同步取数，必须在后台队列调用（QIStore 的 _queue）。
/// 成功返回：
///   ok / total / permanent / limited / requestCount
///   planName / planExpiresAt（无套餐时为空串 / NSNull）
///   claimed / consecutiveDays / dailyAvailable（签到接口失败时降级，不致命）
///   tokenExpires（NSDate 或 NSNull，来自 session_json 的毫秒时间戳）
/// 失败返回 nil 并填充 error（会话失效、地域拦截、字段缺失、数值不闭合、网络失败等）。
+ (nullable NSDictionary *)fetchCredits:(NSError **)error;

/// 不联网的本机会话状态描述，供设置/自检显示（不含任何令牌内容）。
+ (NSString *)sessionStatusText;

@end

NS_ASSUME_NONNULL_END
