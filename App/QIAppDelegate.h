#import "QICommon.h"

NS_ASSUME_NONNULL_BEGIN

@class QIPanelView;

@interface QIAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
/// 展开看板（供自检模式与状态项复用）
- (void)openPanel;
/// v1.6.5：面板内关闭按钮回调，自检模式可直接调用验证 pinned 清理与 hover 抑制
- (void)panelDidRequestClose:(QIPanelView *)view;
/// 打开设置窗口（供自检模式验证控件已全部实例化）
- (void)openSettings;
/// 退出应用（右键菜单与自检共用）
- (void)quitApp;
/// 自检：返回当前右键菜单的全部标题（分隔线除外）
- (NSArray<NSString *> *)contextMenuTitlesForProbe;
/// v1.7.8 自检：TRAE 失效态自动监视器是否在跑（不含对象本身）
- (BOOL)traeAutoWatchActiveForProbe;
/// v1.8.15 自检：记录 panel:didRequestReloginFor: 实际收到的来源 id。
@property (nonatomic, copy, nullable) NSString *lastReloginRouteForProbe;
/// v1.8.15 自检：直接驱动失效卡片点击路由（QI_TEST_RELOGIN=1 时不开浏览器）。
- (void)panel:(nullable QIPanelView *)view didRequestReloginFor:(NSString *)identifier;
@end

NS_ASSUME_NONNULL_END
