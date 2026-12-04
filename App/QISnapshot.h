// RETIRED in v1.5 — 已从 build.sh 移除，保留仅为历史追溯。
// 用户明确否定「显示旧值 / 快照」：v1.5 改为服务端直连，失败即「数据不可用」。
// 不要再把这个文件加回编译列表。
#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

/// 本地快照：只持久化「展示用数值」，绝不写入 ticket / endpoint / token / uid。
/// 关键约束：按来源合并，绝不整包覆盖。某一来源本次失败时，保留它上一次
/// 成功的值与原始时间戳，避免「客户端一关，快照被下一轮刷新抹掉」。
@interface QISnapshot : NSObject

/// 合并写入本次「实时成功」的来源；失败 / 缓存态的来源保留原条目与时间。
+ (void)saveProviders:(NSArray<QIProvider *> *)providers;

/// 读回快照根节点；文件不存在 / 损坏 / 版本不符返回 nil。
+ (nullable NSDictionary *)load;

/// 整个快照最近一次写入时间（自检用）。
+ (nullable NSDate *)savedAtForRoot:(NSDictionary *)root;

/// 单个来源的快照时间（v2 起逐条记录；v1 回落全局时间）。
+ (nullable NSDate *)savedAtForRoot:(NSDictionary *)root identifier:(NSString *)identifier;

/// 把某来源的快照灌进 provider，并标记为 QIStateCached。返回 NO 表示无可用快照。
+ (BOOL)applyRoot:(nullable NSDictionary *)root
      toProvider:(QIProvider *)provider
          reason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
