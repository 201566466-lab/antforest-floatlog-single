//
//  FriendJumpEntry.m
//  加好友进对方森林 —— 完全独立的轻量插件
//
//  设计目标：与「蚂蚁森林悬浮窗」全能版共存，二插件同时注入互不干扰。
//  隔离措施：
//   1. 独立的 constructor 安装标记（antforestFriendJumpHooksInstalled）
//   2. 独立的悬浮按钮 tag（941205）与图标（person.crop.circle.badge.plus）
//   3. 独立的探测日志文件（AntForestFriendJumpProbe.log）
//   4. 所有 hook 均先调用 original，形成链式调用，不影响原插件 hook
//   5. 只 hook 必要的 3 个方法，不触发任何自动任务/收能量/轮跳
//
//  当前阶段：探测版 —— 只记录，不自动跳转。拿到日志后再加跳转逻辑。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#pragma mark - 常量（全部独立，避免与原插件冲突）

static NSInteger const FJButtonTag = 941205;                 // 原插件 941204
static NSString * const FJButtonXKey = @"FJButtonX";
static NSString * const FJButtonYKey = @"FJButtonY";
static NSString * const FJLogFileName = @"AntForestFriendJumpProbe.log";
static NSString * const FJInstallMarker = @"antforestFriendJumpHooksInstalled";
static const void *FJCollapsedKey = &FJCollapsedKey;
static const void *FJPanelTagKey = &FJPanelTagKey;

#pragma mark - 独立探测日志（内存 + 沙盒文件，不依赖 AntForestManager）

static NSMutableArray<NSString *> *sFJLogs = nil;
static NSMutableSet<NSString *> *sFJSeen = nil;
static NSInteger const FJMaxLogs = 400;

static NSString *fjNow(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss";
    return [f stringFromDate:[NSDate date]];
}

static NSString *fjLogPath(void) {
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [doc stringByAppendingPathComponent:FJLogFileName];
}

static void fjEnsureLogs(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sFJLogs = [NSMutableArray array];
        sFJSeen = [NSMutableSet set];
        @try {
            NSString *content = [NSString stringWithContentsOfFile:fjLogPath() encoding:NSUTF8StringEncoding error:nil];
            if (content.length) {
                for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
                    NSString *trim = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (trim.length) [sFJLogs addObject:trim];
                }
            }
        } @catch (NSException *e) {}
    });
}

// 记录一条探测日志（去重、落盘、内存保留）
static void fjRecord(NSString *line) {
    if (!line.length) return;
    fjEnsureLogs();
    NSString *text = line;
    if (text.length > 1000) text = [[text substringToIndex:1000] stringByAppendingString:@"…(截断)"];
    @synchronized (sFJLogs) {
        if ([sFJSeen containsObject:text]) return;
        [sFJSeen addObject:text];
        [sFJLogs addObject:[NSString stringWithFormat:@"[%@] %@", fjNow(), text]];
        while (sFJLogs.count > FJMaxLogs) [sFJLogs removeObjectAtIndex:0];
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @try {
            NSString *path = fjLogPath();
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!h) {
                [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
                h = [NSFileHandle fileHandleForWritingAtPath:path];
            }
            [h seekToEndOfFile];
            [h writeData:[[text stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
            [h closeFile];
        } @catch (NSException *e) {}
    });
}

static NSArray<NSString *> *fjAllLogs(void) {
    fjEnsureLogs();
    @synchronized (sFJLogs) {
        return sFJLogs.count ? [sFJLogs copy] : @[];
    }
}

#pragma mark - 辅助：对象序列化 / 兴趣判定 / URL 提取

static NSString *fjStringify(id obj) {
    if (!obj) return @"";
    @try {
        if ([obj isKindOfClass:NSString.class]) return (NSString *)obj;
        if ([NSJSONSerialization isValidJSONObject:obj]) {
            NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
            if (d) return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        }
        return [obj description];
    } @catch (NSException *e) { return @""; }
}

// 是否是需要重点探测的内容（扫码 / 加好友 / userId / 森林首页）
static BOOL fjInteresting(NSString *text) {
    if (!text.length) return NO;
    NSString *low = text.lowercaseString;
    NSArray *keys = @[@"operationtype", @"friend", @"addcontact", @"addfriend", @"contact",
                      @"userid", @"apply", @"scan", @"qrcode", @"qr_code", @"home.html",
                      @"247580", @"addus", @"relation", @"stranger", @"加好友",
                      @"朋友", @"forest", @"芭芭", @"蚂蚁森林"];
    for (NSString *k in keys) {
        if ([low containsString:k]) return YES;
    }
    return NO;
}

static NSURL *fjURLFromController(id controller) {
    if (!controller) return nil;
    NSArray *sels = @[@"curUrl", @"url", @"currentUrl"];
    for (NSString *selName in sels) {
        SEL sel = NSSelectorFromString(selName);
        if ([controller respondsToSelector:sel]) {
            id u = ((id (*)(id, SEL))objc_msgSend)(controller, sel);
            if ([u isKindOfClass:NSURL.class]) return u;
            if ([u isKindOfClass:NSString.class]) return [NSURL URLWithString:u];
        }
    }
    return nil;
}

#pragma mark - 独立悬浮小按钮 + 日志面板

static UIWindow *fjKeyWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) if (w.isKeyWindow) return w;
            }
        }
    }
    return UIApplication.sharedApplication.keyWindow;
}

static void fjClosePanel(void) {
    UIWindow *win = fjKeyWindow();
    UIView *panel = [win viewWithTag:942206];
    if (panel) [panel removeFromSuperview];
}

static void fjShowPanel(void) {
    UIWindow *win = fjKeyWindow();
    if (!win) return;
    if ([win viewWithTag:942206]) return; // 已显示

    NSArray *logs = fjAllLogs();
    NSString *body = logs.count ? [logs componentsJoinedByString:@"\n\n"] : @"（暂无记录。请扫好友的蚂蚁森林分享码并完成加好友，停留 2~3 秒后再点此按钮。）";

    UIView *mask = [[UIView alloc] initWithFrame:win.bounds];
    mask.tag = 942206;
    mask.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];

    CGFloat w = MIN(win.bounds.size.width - 32, 420);
    CGFloat h = MIN(win.bounds.size.height - 120, 560);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((win.bounds.size.width - w) / 2, (win.bounds.size.height - h) / 2, w, h)];
    card.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.16 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.35;
    card.layer.shadowRadius = 12;
    [mask addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, w - 100, 30)];
    title.text = @"🎯 加好友探测日志";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:16];
    [card addSubview:title];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(w - 52, 12, 40, 34);
    [closeBtn setTitle:@"✕" forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont systemFontOfSize:20];
    [closeBtn setTitleColor:[UIColor lightGrayColor] forState:UIControlStateNormal];
    [closeBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) { fjClosePanel(); }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeBtn];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(14, 52, w - 28, h - 118)];
    tv.text = body;
    tv.textColor = [UIColor colorWithRed:0.82 green:0.88 blue:0.95 alpha:1.0];
    tv.font = [UIFont systemFontOfSize:12];
    tv.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.11 alpha:1.0];
    tv.layer.cornerRadius = 10;
    tv.editable = NO;
    tv.selectable = YES;
    [card addSubview:tv];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    copyBtn.frame = CGRectMake(14, h - 56, w - 28, 42);
    [copyBtn setTitle:@"复制全部日志" forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [copyBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    copyBtn.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.85 alpha:1.0];
    copyBtn.layer.cornerRadius = 10;
    [copyBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        UIPasteboard.generalPasteboard.string = body;
        [copyBtn setTitle:@"✅ 已复制，去粘贴发我" forState:UIControlStateNormal];
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:copyBtn];

    [win addSubview:mask];
}

// 按钮拖动
static void fjHandlePan(UIPanGestureRecognizer *gesture) {
    UIButton *button = (UIButton *)gesture.view;
    UIView *view = button.superview;
    if (!view) return;
    CGPoint translation = [gesture translationInView:view];
    CGPoint center = button.center;
    center.x += translation.x;
    center.y += translation.y;
    UIEdgeInsets safe = view.safeAreaInsets;
    center.x = MIN(MAX(center.x, 28), view.bounds.size.width - 28);
    center.y = MIN(MAX(center.y, safe.top + 24), view.bounds.size.height - safe.bottom - 24);
    button.center = center;
    [gesture setTranslation:CGPointZero inView:view];
    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        [[NSUserDefaults standardUserDefaults] setFloat:center.x / view.bounds.size.width forKey:FJButtonXKey];
        [[NSUserDefaults standardUserDefaults] setFloat:center.y / view.bounds.size.height forKey:FJButtonYKey];
    }
}

static void fjAddButton(id controller) {
    UIWindow *win = fjKeyWindow();
    if (!win) return;
    // 全局唯一（独立 tag）
    if ([win viewWithTag:FJButtonTag]) return;
    if (![controller isKindOfClass:UIViewController.class]) return;
    UIViewController *vc = (UIViewController *)controller;
    if (!vc.view) return;

    NSArray *clsOK = @[@"H5WebViewController", @"DTViewController"];
    NSString *clsName = NSStringFromClass(vc.class);
    BOOL ok = NO;
    for (NSString *c in clsOK) if ([clsName isEqualToString:c] || [clsName containsString:@"Launcher"]) { ok = YES; break; }
    if (!ok) return;

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = FJButtonTag;
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.85 alpha:0.95]; // 蓝色，区别于原插件绿色叶子
    button.layer.cornerRadius = 22;
    button.layer.shadowColor = UIColor.blackColor.CGColor;
    button.layer.shadowOpacity = 0.25;
    button.layer.shadowRadius = 8;
    button.frame = CGRectMake(win.bounds.size.width - 64, win.safeAreaInsets.top + 216, 44, 44); // 在叶子按钮下方
    UIImage *img = [UIImage systemImageNamed:@"person.crop.circle.badge.plus"];
    if (!img) img = [UIImage systemImageNamed:@"person.add"];
    [button setImage:img forState:UIControlStateNormal];
    [win addSubview:button];
    [button addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) { fjShowPanel(); }] forControlEvents:UIControlEventTouchUpInside];

    CGFloat sx = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonXKey];
    CGFloat sy = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonYKey];
    if (sx > 0 && sy > 0) button.center = CGPointMake(sx * win.bounds.size.width, sy * win.bounds.size.height);

    Class wc = win.class;
    if (!class_getInstanceMethod(wc, @selector(fjHandlePan:))) {
        class_addMethod(wc, @selector(fjHandlePan:), (IMP)fjHandlePan, "v@:@");
    }
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:win action:@selector(fjHandlePan:)];
    [button addGestureRecognizer:pan];
}

#pragma mark - Hook（全部调用 original，链式共存）

static void (*origFJWebVDA)(id, SEL, BOOL);
static void (*origFJDTVDA)(id, SEL, BOOL);
static id (*origFJTransform)(id, SEL, id);
static void (*origFJFlush)(id, SEL, id, id);

static void fjViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (origFJWebVDA) origFJWebVDA(self, _cmd, animated);
    @try {
        NSURL *url = fjURLFromController(self);
        NSString *urlStr = url.absoluteString;
        if (fjInteresting(urlStr)) fjRecord([NSString stringWithFormat:@"[页面] %@", urlStr]);
    } @catch (NSException *e) {}
    fjAddButton(self);
}

static void fjDTViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (origFJDTVDA) origFJDTVDA(self, _cmd, animated);
    fjAddButton(self);
}

static id fjTransformResponseData(id self, SEL _cmd, id value) {
    @try {
        NSString *resp = fjStringify(value);
        if (fjInteresting(resp)) fjRecord([NSString stringWithFormat:@"[回包] %@", resp]);
    } @catch (NSException *e) {}
    if (origFJTransform) return origFJTransform(self, _cmd, value);
    return value;
}

static void fjDoFlushMessageQueue(id self, SEL _cmd, id msg, id url) {
    @try {
        NSString *msgStr = fjStringify(msg);
        if (fjInteresting(msgStr)) fjRecord([NSString stringWithFormat:@"[JS→原生] %@", msgStr]);
        NSString *urlStr = fjStringify(url);
        if (fjInteresting(urlStr)) fjRecord([NSString stringWithFormat:@"[BridgeURL] %@", urlStr]);
    } @catch (NSException *e) {}
    if (origFJFlush) origFJFlush(self, _cmd, msg, url);
}

static BOOL fjHook(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls || !sel || !replacement) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP existing = method_getImplementation(m);
    if (existing == replacement) return NO;
    IMP prev = method_setImplementation(m, replacement);
    if (original && !*original) *original = prev;
    return YES;
}

static void fjMarker(id self, SEL _cmd) {}

#pragma mark - 入口

__attribute__((constructor))
static void fjInstall(void) {
    @autoreleasepool {
        BOOL first = NO;
        @synchronized (NSProcessInfo.class) {
            first = class_addMethod(NSProcessInfo.class, sel_registerName("antforestFriendJumpHooksInstalled"), (IMP)fjMarker, "v@:");
        }
        if (!first) return; // 已安装（防重复注入）

        fjEnsureLogs();
        fjRecord(@"🚀 加好友探测插件已加载（独立版，探测模式）");

        // 注册页面出现 hook（与原插件形成链）
        Class web = NSClassFromString(@"H5WebViewController");
        if (web) fjHook(web, @selector(viewDidAppear:), (IMP)fjViewDidAppear, (IMP *)&origFJWebVDA);
        Class dt = NSClassFromString(@"DTViewController");
        if (dt) fjHook(dt, @selector(viewDidAppear:), (IMP)fjDTViewDidAppear, (IMP *)&origFJDTVDA);

        // 注册 Bridge hook（回包 / JS→原生）
        Class psd = NSClassFromString(@"PSDJsBridge");
        Class rvk = NSClassFromString(@"RVKJsBridge");
        Class bridge = psd ?: rvk;
        if (bridge) {
            fjHook(bridge, @selector(transformResponseData:), (IMP)fjTransformResponseData, (IMP *)&origFJTransform);
            fjHook(bridge, @selector(_doFlushMessageQueue:url:), (IMP)fjDoFlushMessageQueue, (IMP *)&origFJFlush);
        }

        // App 激活时延迟挂按钮
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification * _Nonnull n) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIWindow *win = fjKeyWindow();
                if (win && ![win viewWithTag:FJButtonTag]) {
                    // 用一个伪 controller 触发（内部只检查类，这里直接构造按钮）
                    if (![win viewWithTag:FJButtonTag]) {
                        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
                        button.tag = FJButtonTag;
                        button.tintColor = UIColor.whiteColor;
                        button.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.85 alpha:0.95];
                        button.layer.cornerRadius = 22;
                        button.layer.shadowColor = UIColor.blackColor.CGColor;
                        button.layer.shadowOpacity = 0.25;
                        button.layer.shadowRadius = 8;
                        button.frame = CGRectMake(win.bounds.size.width - 64, win.safeAreaInsets.top + 216, 44, 44);
                        UIImage *img = [UIImage systemImageNamed:@"person.crop.circle.badge.plus"];
                        if (!img) img = [UIImage systemImageNamed:@"person.add"];
                        [button setImage:img forState:UIControlStateNormal];
                        [win addSubview:button];
                        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) { fjShowPanel(); }] forControlEvents:UIControlEventTouchUpInside];
                        CGFloat sx = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonXKey];
                        CGFloat sy = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonYKey];
                        if (sx > 0 && sy > 0) button.center = CGPointMake(sx * win.bounds.size.width, sy * win.bounds.size.height);
                        Class wc = win.class;
                        if (!class_getInstanceMethod(wc, @selector(fjHandlePan:))) {
                            class_addMethod(wc, @selector(fjHandlePan:), (IMP)fjHandlePan, "v@:@");
                        }
                        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:win action:@selector(fjHandlePan:)];
                        [button addGestureRecognizer:pan];
                    }
                }
            });
        }];

        NSLog(@"[FriendJump] installed (independent, coexists with AntForestPort).");
    }
}
