#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

@class QIPanelView;
@protocol QIPanelViewDelegate <NSObject>
- (void)panelDidRequestRefresh:(QIPanelView *)view;
/// v1.6.5：面板内关闭按钮。菜单栏状态图标被其他图标遮挡时，
/// 用户仍可取消固定（pinned）并收起面板，不必先退出别的应用。
- (void)panelDidRequestClose:(QIPanelView *)view;
- (void)panelDidChangeOrder:(QIPanelView *)view;
- (void)panelMouseDidEnter:(QIPanelView *)view;
- (void)panelMouseDidExit:(QIPanelView *)view;
/// v1.7.7：点击「数据不可用」的卡片，请上层唤起浏览器重新登录该来源的网页会话。
/// 上层只处理自己能恢复的来源（当前为 trae），其余 identifier 直接忽略。
@optional
- (void)panel:(QIPanelView *)view didRequestReloginFor:(NSString *)identifier;
@end

/// 看板内容视图：完全 NSView 自绘，无 WebView / 无 SwiftUI。
/// 布局与 v4 demo 一致：标题栏 / 动态列 / 进度条 / 4 组维度 / 页脚。
@interface QIPanelView : NSView
@property (nonatomic, weak) id<QIPanelViewDelegate> delegate;
@property (nonatomic, copy) NSArray<QIProvider *> *providers;
@property (nonatomic, copy) NSString *statusLine;
@property (nonatomic, assign) BOOL locked;

// v1.4 刷新反馈：按下 / 进行中 / 结果三态，让用户明确知道刷新是否成功。
@property (nonatomic, assign) BOOL refreshBusy;
@property (nonatomic, assign) CGFloat refreshPhase;      // 0...1，仅进行中期间由上层推进
@property (nonatomic, assign) BOOL showRefreshResult;
@property (nonatomic, assign) BOOL refreshAllLive;
@property (nonatomic, copy) NSString *refreshHeadline;
@property (nonatomic, copy) NSString *refreshDetail;

// v1.6.1 手感效果：只保留乱码解码 / 点击涟漪 / 磁吸按钮，不做面板微倾斜。
// 涟漪为「扩散环 + 溢出圆钮」（带深色衬底描边），不再是被圆钮裁满的实心白圆。
// 三者共用一个按需启停的定时器，面板收起时 stopEffects 全部归零，无常驻循环动画。
@property (nonatomic, assign, readonly) BOOL effectsActive;
- (void)playDecodeAnimation;
- (void)startRippleAtPoint:(NSPoint)point;
- (void)stopEffects;
- (void)reload;

// v1.6.5 关闭按钮：淡色幽灵圆钮（默认只有细线 ×，hover / 按下才浮出淡底），
// 与实心刷新圆钮形成「一轻一重」层次；点击由 panelDidRequestClose: 交给上层
// 取消固定并收起面板。探针读取几何与 hover 态，验证两个按钮命中区不重叠。
@property (nonatomic, assign, readonly) BOOL closeButtonHovered;
- (NSRect)closeButtonRect;
- (NSRect)refreshButtonRect;

// v1.6.2 方案 G：到期行三档文案 + 悬浮逐笔明细。
// 鼠标移入到期行展开浮层；浮层打开时倒计时每秒刷新，其余时间每分钟刷新，
// 面板收起（stopEffects）即停表。系统「减弱动态效果」下浮层静态出现。
@property (nonatomic, assign, readonly) BOOL expiryPopoverVisible;
@property (nonatomic, assign, readonly) BOOL expiryTickerActive;  // 探针：收起后必须为 NO
/// 供探针 / 离屏截图钩子驱动悬停态（-1 收起），与真实鼠标走同一状态机。
- (void)setExpiryHoverColumn:(NSInteger)index;
/// 面板展开（窗口已可见）时由 QIAppDelegate 调用，启动分钟级兜底刷新。
- (void)resumeExpiryTicker;
/// 探针读取绘制层实际生成的三档文案与颜色，避免只测数据层。
- (NSString *)expiryRowTextForColumn:(NSUInteger)index;
- (NSColor *)expiryRowColorForColumn:(NSUInteger)index;
/// v1.6.3：探针读取浮层逐笔首行文字，校验跨天档位带 MM-dd、当天档位保持短时刻。
- (NSString *)expiryPopoverEntryTextForColumn:(NSUInteger)index;
/// v1.6.3：探针读取浮层末行标题（WorkBuddy「MM-dd 起滚出」/ Qoder「MM-dd 起失效」）。
- (NSString *)expiryPopoverFooterTextForColumn:(NSUInteger)index;

// v1.6.7 横滑：视口固定显示 4 栏，第 5 栏（TRAE CN）靠左右横滑露出。
// v1.7.0：第 6 源 QuWork 加入后内容可滑 2 栏，页数不再写死 2 页，
// 改为按「单栏步进 = 列宽 + 间距」动态计算（5 源 2 页 / 6 源 3 页）。
// 圆点数量、左右箭头可用性、松手吸附、点击圆点全部走同一组分页函数。
// 滚动只在内容超出视口时启用；静止时没有任何常驻定时器，面板收起即归零。
@property (nonatomic, assign, readonly) CGFloat scrollOffset;      // 当前横向偏移
@property (nonatomic, assign) CGFloat scrollOffsetOverride;        // 探针/离屏截图用：直接设定偏移
- (CGFloat)scrollTargetForProbe;                                   // v1.7.5 探针：缓动的最终目标偏移
@property (nonatomic, assign, readonly) CGFloat maxScrollOffset;   // 内容宽 - 视口宽
@property (nonatomic, assign, readonly) NSUInteger visibleColumnCount;
- (void)scrollByDelta:(CGFloat)delta;      // 触控板/滚轮驱动，带缓动与吸附
- (void)scrollToPage:(NSUInteger)page animated:(BOOL)animated;
- (void)resetScroll;                        // 面板收起时回到第一页
/// 绘制层与探针共用的分页几何：页数 / 当前页 / 某页的目标偏移。
- (NSUInteger)pageCount;
- (NSUInteger)currentPage;
- (CGFloat)offsetForPage:(NSUInteger)page;
/// 探针专用：把私有命中测试暴露出来，验证横滑后点击换算是否正确。
- (NSInteger)columnAtPointForProbe:(NSPoint)pt;
/// v1.7.8 探针：直接驱动一次「非拖拽点击」的判定，避开 CGEvent 屏幕坐标在
/// 多显示器 / 负 originY 布局下的换算差异。与真实 mouseUp 共用同一判定方法。
- (void)simulateTapForProbe:(NSInteger)column;

// v1.6.9e 背景样式：设置窗口三选一，默认经典纯黑。
// frostedGlassOverride 仍是旧探针用的「纯黑 / 玻璃」二态开关；
// backgroundStyleOverride 是三态开关，优先级更高（自检渲染三种样式时用）。
@property (nonatomic, strong, nullable) NSNumber *frostedGlassOverride;
@property (nonatomic, strong, nullable) NSNumber *backgroundStyleOverride;
+ (BOOL)frostedGlassEnabled;
+ (QIBackgroundStyle)currentBackgroundStyle;
/// 验证玻璃背景位图整进程只加载一次（两次取到同一 NSImage），
/// 杜绝逐帧噪点 / 常驻动画那类持续 CPU 开销。
+ (BOOL)frostedBackdropIsCached;

// v1.6.9 文案去重：这三个方法返回绘制层「实际会画出来」的文案（nil = 不画）。
// 探针直接读它们，避免只测数据层而漏掉界面上的重复。
// 常态下状态行只在页脚左出现一次，只读声明只在标题栏徽章出现一次。
- (nullable NSString *)titleStatusText;
- (nonnull NSString *)footerLeftText;
- (nullable NSString *)footerRightText;
/// v1.8.9：9 个来源里「最近一笔仍有余额的临期」——取各来源 expiry.rolloutStart
/// （有余额的最早失效日，排除 remain=0 的空包）中最早者，供页脚右侧展示。
- (nullable NSString *)nearestEffectiveExpiryText;

/// v1.7.0：探针读取绘制层实际会用的维度值颜色，确保「无到期积分」这类
/// 中性文案不会沿用橙色的到期告警色（与 drawRect 走同一个取色函数）。
- (NSColor *)dimValueColorForProbeAtColumn:(NSUInteger)index row:(NSUInteger)row;
@end

NS_ASSUME_NONNULL_END
