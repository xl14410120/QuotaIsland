// RETIRED in v1.5 — 已从 build.sh 移除，保留仅为历史追溯。
// 用户明确否定「一刷新就打开客户端」：v1.5 改为本机会话凭据 + 服务端直连。
// 不要再把这个文件加回编译列表。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// v1.4：客户端关闭后仍要拿「最新值」而不是旧快照。
/// 本地 IPC 依赖客户端进程，endpoint.json 只在客户端运行时存在；
/// 手动刷新会临时拉起对应客户端，等 IPC 就绪后由官方通道代发只读请求，
/// 取完再恢复用户原本的关闭状态。整个过程不接触、不保存任何 token。
typedef NS_ENUM(NSUInteger, QIWakeTarget) {
    QIWakeTargetWorkBuddyCN = 0,
    QIWakeTargetWorkBuddyIntl,
};

@interface QIClientWake : NSObject

/// 目标客户端的展示名，用于刷新结果反馈。
+ (NSString *)displayNameForTarget:(QIWakeTarget)target;

/// 该目标的 IPC endpoint 当前是否可用（文件存在且可读）。
+ (BOOL)endpointReadyForTarget:(QIWakeTarget)target;

/// 确保 endpoint 可用。返回 NO 表示超时或启动失败。
/// wasLaunched 输出「本次是否由我们拉起」，调用方据此决定是否恢复关闭状态。
/// 仅在后台队列调用；最长阻塞约 12 秒。
+ (BOOL)ensureEndpointForTarget:(QIWakeTarget)target
                    wasLaunched:(BOOL *)wasLaunched
                        elapsed:(NSTimeInterval *)elapsed;

/// 若本次由我们拉起，温和退出并等待 endpoint 消失，恢复用户原状。
/// 仅在后台队列调用。
+ (void)restoreIfLaunched:(BOOL)wasLaunched target:(QIWakeTarget)target;

@end

NS_ASSUME_NONNULL_END
