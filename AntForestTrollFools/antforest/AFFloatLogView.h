//
//  AFFloatLogView.h
//  AntForestFloatLog · 支付宝进程内常驻日志悬浮窗
//
//  单 dylib 方案：悬浮窗画在支付宝进程内，直读 AntForestManager 内存数据，
//  监听 LogUpdated 通知刷新。不依赖 SpringBoard、不写共享文件、不需要 deb。
//

#import <UIKit/UIKit.h>

@interface AFFloatLogView : UIView

/// 挂载到指定 window（带 tag 防重，全局仅一个）
+ (void)attachToWindow:(UIWindow *)window;

/// 从偏好设置恢复上次拖动位置
- (void)restorePosition;

@end
