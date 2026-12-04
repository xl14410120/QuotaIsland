#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class QIStatusWindow;

@protocol QIStatusWindowDelegate <NSObject>
- (void)statusWindowDidRequestPanel:(QIStatusWindow *)window;
- (void)statusWindowDidRequestSettings:(QIStatusWindow *)window;
@end

/// v1.5.4：紧凑状态小窗。App 装在 /Applications 供访达双击启动，
/// 但运行时是 LSUIElement 菜单栏应用、没有 Dock 图标，因此这里由
/// 菜单栏右键「显示状态小窗…」或再次启动 App 时唤出。
/// 默认不创建，关闭小窗不会退出看板；菜单栏单灯与刘海看板继续常驻。
@interface QIStatusWindow : NSObject
@property (nonatomic, weak, nullable) id<QIStatusWindowDelegate> delegate;
+ (instancetype)shared;
- (void)show;
- (void)reload;
@end

NS_ASSUME_NONNULL_END
