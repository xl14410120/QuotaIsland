#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

@class QIStore;
@class QIRefreshReport;

@interface QIStore : NSObject
+ (instancetype)shared;

/// 全部来源（按用户排序），含被禁用的来源。只读快照，主线程安全。
@property (atomic, copy, readonly) NSArray<QIProvider *> *providers;
@property (atomic, copy, readonly) NSArray<QIProvider *> *activeProviders;
@property (atomic, strong, readonly) NSDate *lastSync;
@property (atomic, copy, readonly) NSString *statusLine;
@property (atomic, assign, readonly) BOOL refreshing;
@property (atomic, strong, readonly) QIRefreshReport *lastReport;

/// 常规轻量刷新：本机会话凭据 → 服务端直连（跨设备实时）；失败即「数据不可用」。
/// 不启动任何 GUI 客户端、不读别的 App 的钥匙串、不显示旧值或快照。
- (void)refreshAllWithCompletion:(nullable void (^)(void))completion;
/// 用户主动触发的「获取最新值」：强制重导凭据 + 全部启用来源本次取数，并给出结果报告。
- (void)refreshLatestWithCompletion:(void (^)(QIRefreshReport *report))completion;
/// v1.7.8：只刷新 TRAE CN 一个来源，供失效态的轻量自动重试使用。
/// 不重导别的凭据、不惊动其他来源；回调 ok=YES 表示 TRAE 本次拿到实时值。
- (void)refreshTraeWithCompletion:(nullable void (^)(BOOL ok))completion;
/// v1.8.0：只刷新 Qoder 一个来源，供登录续期等待器的轻量轮询使用。
- (void)refreshQoderWithCompletion:(nullable void (^)(BOOL ok))completion;
/// v1.8.15：只刷新 Qoder 国际版一个来源，供国际站登录续期轮询使用。
- (void)refreshQoderIntlWithCompletion:(nullable void (^)(BOOL ok))completion;
/// 阻塞版，仅用于 QI_PROBE 自检（主线程调用不会死锁）
- (BOOL)refreshTraeBlocking;
/// 阻塞版，仅用于 QI_PROBE 自检。
- (QIRefreshReport *)refreshLatestBlocking;
- (void)refreshAllBlocking;
/// 用户主动触发：会读取 Cursor 钥匙串（可能弹一次系统授权）；成功后本机记住，重启无需再点。
- (void)authorizeCursorWithCompletion:(nullable void (^)(BOOL ok, NSString *message))completion;
/// v1.5.2：真实授权状态（不再用「曾经点过」的偏好标记冒充）。
- (NSString *)cursorAuthorizationStatusText;
- (BOOL)cursorAuthorizationPersisted;
- (void)clearCursorAuthorization;
- (BOOL)probeCaptureCursorKey;
- (BOOL)probeCursorKeyPersistenceRoundTrip;

/// v1.7.1 自检钩子：直接驱动 Qoder 子进程执行器（不触发官网取数），
/// 返回退出码 / stdout 字节 / stderr / 超时标志 / 已分类原因，供 QI_PROBE 断言。
+ (NSDictionary<NSString *, id> *)probeQoderRunWithScript:(NSString *)script
                                                     node:(nullable NSString *)node
                                                  timeout:(NSTimeInterval)timeout;
/// Qoder 取数诊断日志路径（系统临时目录，滚动上限 64KB）。
+ (NSString *)qoderDiagnosticLogPath;
/// v1.7.1 自检钩子：用指定 fixture 直接跑一次 applyQoder，返回 Qoder 列最终状态。
- (NSDictionary<NSString *, id> *)probeApplyQoderWithScript:(NSString *)script;
/// v1.7.2 自检钩子：对给定快照套用失败态，验证 plan / unit / showNote 等
/// 上一轮成功态的残留字段被一并清干净（QIMarkUnavailable 是文件内 static）。
+ (void)probeMarkUnavailable:(QIProvider *)provider reason:(NSString *)reason;

/// v1.8.0：WorkBuddy 双源健康度纯函数（A 可用天数 + C 临期兜底，取更严重者）。
/// 供 QI_PROBE=wbhealth 断言，无副作用、不联网。
QIState QIStateForWBHealth(double balance, double cycleUsed30d,
                           NSDate * _Nullable nearest, double loss);

- (void)moveFromIndex:(NSUInteger)from toIndex:(NSUInteger)to;
- (void)setEnabled:(BOOL)enabled forIdentifier:(NSString *)identifier;
- (BOOL)isEnabled:(NSString *)identifier;
- (void)setRefreshInterval:(NSTimeInterval)seconds;
- (NSTimeInterval)refreshInterval;
/// 本机会话凭据导入器的当前状态（设置窗口展示用，不含令牌）。
- (NSString *)credentialStatusText;
/// 用户显式点「重新导入凭据」：清空内存缓存，立即直连刷新，回调给出新状态。
- (void)reimportCredentialsWithCompletion:(nullable void (^)(NSString *status))completion;
@end

NS_ASSUME_NONNULL_END
