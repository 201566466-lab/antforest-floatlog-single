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

#pragma mark - 加好友跳转状态（扫分享码 → 记住对方 → 加好友成功后跳对方森林）
static NSString *sFJPendingUserId = nil;   // 扫码分享码页识别出的对方 userId
static NSString *sFJPendingShareId = nil;  // 对应的 shareId（用于拼 friendHome URL）
static NSTimeInterval sFJPendingAt = 0;    // 记录时间（超过窗口失效）
static NSMutableSet<NSString *> *sFJJumpedKeys = nil; // 已跳转去重（userId+shareId）
static BOOL sFJFriendFound = NO;           // 是否在回包里确认「已是好友(isMyFriend=1)」
static id sFJCurrentBridge = nil;          // 最近活跃的 bridge（用于精准定位当前 webview 注入）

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

#pragma mark - 加好友后跳对方森林：解析 / 精准注入 / 跳转

// 从 URL 里取 query 参数值
static NSString *fjQueryValue(NSString *urlStr, NSString *key) {
    if (!urlStr.length || !key.length) return nil;
    NSRange q = [urlStr rangeOfString:@"?"];
    if (q.location == NSNotFound) return nil;
    NSString *query = [urlStr substringFromIndex:q.location + 1];
    for (NSString *part in [query componentsSeparatedByString:@"&"]) {
        NSArray *kv = [part componentsSeparatedByString:@"="];
        if (kv.count >= 2 && [kv[0] isEqualToString:key]) {
            NSString *v = [[kv subarrayWithRange:NSMakeRange(1, kv.count - 1)] componentsJoinedByString:@"="];
            return [v stringByRemovingPercentEncoding] ?: v;
        }
    }
    return nil;
}

// 当前页面是否已经是「对方的」friendHome 森林页
static BOOL fjAlreadyOnFriendHome(NSString *urlStr, NSString *friendId) {
    if (!urlStr || !friendId.length) return NO;
    if (![urlStr containsString:@"friendHome.html"]) return NO;
    NSString *uid = fjQueryValue(urlStr, @"userId");
    return uid.length && [uid isEqualToString:friendId];
}

// 能量雨 / PK 挑战页特征 —— 这些页面绝不能被跳转干扰
static BOOL fjIsProtectedPage(NSString *urlStr) {
    if (!urlStr) return NO;
    NSArray *bad = @[@"rain", @"energyRain", @"pk", @"challenge", @"能量雨", @"挑战"];
    NSString *low = urlStr.lowercaseString;
    for (NSString *b in bad) if ([low containsString:b.lowercaseString]) return YES;
    return NO;
}

// 从回包 JSON 里找 userEnergy.userId（分享码落地页 → 对方 userId）
static NSString *fjFriendIdFromResponse(NSString *resp) {
    if (!resp.length) return nil;
    @try {
        static NSRegularExpression *re = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            re = [NSRegularExpression regularExpressionWithPattern:@"\"userEnergy\"[^}]*?\"userId\"\\s*:\\s*\"([0-9]+)\"" options:0 error:nil];
        });
        NSTextCheckingResult *m = [re firstMatchInString:resp options:0 range:NSMakeRange(0, resp.length)];
        if (m && m.numberOfRanges > 1) return [resp substringWithRange:[m rangeAtIndex:1]];
    } @catch (NSException *e) {}
    return nil;
}

// 从回包里确认「某 userId 已是好友」isMyFriend=1（contactsDicArray）
static BOOL fjIsFriendConfirmed(NSString *resp, NSString *userId) {
    if (!resp.length || !userId.length) return NO;
    // 找到含该 userID 的字典片段，检查其中 isMyFriend=1
    NSRange u = [resp rangeOfString:userId];
    if (u.location == NSNotFound) return NO;
    NSUInteger from = u.location;
    NSUInteger to = MIN(resp.length, u.location + 400);
    NSString *seg = [resp substringWithRange:NSMakeRange(from, to - from)];
    return [seg rangeOfString:@"\"isMyFriend\":\"1\""].location != NSNotFound;
}

// 递归找 webview（限定在某个 controller 内，不遍历全 App）
static id fjFindWebViewInView(UIView *view, SEL evaluate) {
    if (!view) return nil;
    if ([view respondsToSelector:evaluate]) return view;
    for (UIView *sub in view.subviews) {
        id found = fjFindWebViewInView(sub, evaluate);
        if (found) return found;
    }
    return nil;
}

// 从 bridge 精准定位它自己绑定的 webview（关键：避免遍历所有 webview 踢掉能量雨）
static id fjWebViewForBridge(id bridge) {
    if (!bridge) return nil;
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    id contentView = [bridge respondsToSelector:@selector(contentView)] ? ((id (*)(id, SEL))objc_msgSend)(bridge, @selector(contentView)) : nil;
    id controller = nil;
    for (NSString *name in @[@"rvkViewController", @"psdViewController"]) {
        SEL sel = NSSelectorFromString(name);
        if ([contentView respondsToSelector:sel]) {
            controller = ((id (*)(id, SEL))objc_msgSend)(contentView, sel);
            if (controller) break;
        }
    }
    if (!controller) return nil;
    if ([controller respondsToSelector:@selector(view)]) {
        UIView *v = ((id (*)(id, SEL))objc_msgSend)(controller, @selector(view));
        return fjFindWebViewInView(v, evaluate);
    }
    return nil;
}

// 执行跳转：只对当前 bridge 的 webview 注入 pushWindow
static void fjJumpToFriendHome(void) {
    NSString *friendId = sFJPendingUserId;
    NSString *shareId = sFJPendingShareId;
    if (!friendId.length) {
        fjRecord(@"[跳转] 未识别到对方 userId，跳过");
        return;
    }
    // 窗口有效性：分享码记录超过 5 分钟不跳（避免误触发旧数据）
    if (sFJPendingAt > 0 && [[NSDate date] timeIntervalSince1970] - sFJPendingAt > 300) {
        fjRecord(@"[跳转] 分享码记录已过期，跳过");
        return;
    }
    // 去重
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    NSString *key = [NSString stringWithFormat:@"%@|%@", friendId, shareId ?: @""];
    @synchronized (sFJJumpedKeys) {
        if ([sFJJumpedKeys containsObject:key]) return;
    }

    // 当前页面已是对方森林 → 不重复跳
    id controller = nil;
    id contentView = [sFJCurrentBridge respondsToSelector:@selector(contentView)] ? ((id (*)(id, SEL))objc_msgSend)(sFJCurrentBridge, @selector(contentView)) : nil;
    for (NSString *name in @[@"rvkViewController", @"psdViewController"]) {
        SEL sel = NSSelectorFromString(name);
        if ([contentView respondsToSelector:sel]) { controller = ((id (*)(id, SEL))objc_msgSend)(contentView, sel); if (controller) break; }
    }
    NSString *curUrl = fjURLFromController(controller).absoluteString ?: @"";
    if (fjAlreadyOnFriendHome(curUrl, friendId)) {
        @synchronized (sFJJumpedKeys) { [sFJJumpedKeys addObject:key]; }
        fjRecord([NSString stringWithFormat:@"[跳转] 当前已在对方森林(%@)，无需跳转", friendId]);
        return;
    }
    if (fjIsProtectedPage(curUrl)) {
        fjRecord([NSString stringWithFormat:@"[跳转] 当前是受保护页面(能量雨/PK)，放弃跳转：%@", curUrl]);
        return;
    }

    NSString *url = [NSString stringWithFormat:@"https://render.alipay.com/p/yuyan/180020010001247580/friendHome.html?caprMode=sync&source=fxyoushangjiao&shareId=%@&userId=%@", shareId ?: @"", friendId];
    NSString *js = [NSString stringWithFormat:
        @"(()=>{try{if(window.AlipayJSBridge&&window.AlipayJSBridge.call){"
        "window.AlipayJSBridge.call('pushWindow',{url:'%@',animated:true});"
        "}}catch(e){console.log('FriendJump err',e);}})();", url];

    id webview = fjWebViewForBridge(sFJCurrentBridge);
    if (!webview) {
        fjRecord(@"[跳转] 未定位到当前 webview，放弃（绝不遍历全 App）");
        return;
    }
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, nil);
    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys addObject:key]; }
    fjRecord([NSString stringWithFormat:@"[跳转] ✅ 已跳转对方森林 userId=%@ shareId=%@", friendId, shareId ?: @"(无)"]);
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

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(14, 52, w - 28, h - 162)];
    tv.text = body;
    tv.textColor = [UIColor colorWithRed:0.82 green:0.88 blue:0.95 alpha:1.0];
    tv.font = [UIFont systemFontOfSize:12];
    tv.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.11 alpha:1.0];
    tv.layer.cornerRadius = 10;
    tv.editable = NO;
    tv.selectable = YES;
    [card addSubview:tv];

    // 手动兜底：加完好友若自动跳转没触发，点这里直接进入对方森林
    UIButton *jumpBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    jumpBtn.frame = CGRectMake(14, h - 104, w - 28, 42);
    [jumpBtn setTitle:@"➡️ 进入对方森林" forState:UIControlStateNormal];
    jumpBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [jumpBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    jumpBtn.backgroundColor = [UIColor colorWithRed:0.85 green:0.45 blue:0.10 alpha:1.0];
    jumpBtn.layer.cornerRadius = 10;
    [jumpBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        // 清掉去重，允许手动再次触发
        @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; }
        fjClosePanel();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            fjJumpToFriendHome();
        });
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:jumpBtn];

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
        // 识别蚂蚁森林分享码落地页 home.html?source=fxyoushangjiao&shareId=xxx
        if ([urlStr containsString:@"fxyoushangjiao"] && [urlStr containsString:@"home.html"]) {
            NSString *sid = fjQueryValue(urlStr, @"shareId");
            if (sid.length) {
                sFJPendingShareId = sid;
                sFJPendingAt = [[NSDate date] timeIntervalSince1970];
                sFJFriendFound = NO;
                fjRecord([NSString stringWithFormat:@"[扫码] 捕获分享码 shareId=%@", sid]);
            }
        }
        // 已经是对方的 friendHome 页 → 也记下对方 userId（兜底）
        if ([urlStr containsString:@"friendHome.html"]) {
            NSString *uid = fjQueryValue(urlStr, @"userId");
            if (uid.length) { sFJPendingUserId = uid; sFJPendingAt = [[NSDate date] timeIntervalSince1970]; }
        }
    } @catch (NSException *e) {}
    fjAddButton(self);
}

static void fjDTViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (origFJDTVDA) origFJDTVDA(self, _cmd, animated);
    fjAddButton(self);
}

static id fjTransformResponseData(id self, SEL _cmd, id value) {
    sFJCurrentBridge = self; // 记住当前 bridge，供精准注入使用
    @try {
        NSString *resp = fjStringify(value);
        if (fjInteresting(resp)) fjRecord([NSString stringWithFormat:@"[回包] %@", resp]);
        // 1) 分享码页回包 userEnergy.userId → 记下对方 userId
        NSString *friendId = fjFriendIdFromResponse(resp);
        if (friendId.length && sFJPendingShareId.length) {
            // 排除自己：自己 id 在 loginUserBaseInfo/userBaseInfo，这里只取 userEnergy（分享码页是对方的）
            if (![friendId isEqualToString:sFJPendingUserId]) {
                sFJPendingUserId = friendId;
                sFJPendingAt = [[NSDate date] timeIntervalSince1970];
                fjRecord([NSString stringWithFormat:@"[扫码] 捕获对方 userId=%@", friendId]);
            }
        }
        // 2) 检测「已是好友」确认：contactsDicArray 里 isMyFriend=1 且 userID=对方
        if (sFJPendingUserId.length && fjIsFriendConfirmed(resp, sFJPendingUserId)) {
            if (!sFJFriendFound) {
                sFJFriendFound = YES;
                fjRecord([NSString stringWithFormat:@"[好友] 确认已是好友 userId=%@，准备跳转", sFJPendingUserId]);
                // 延迟 0.8s 跳，等页面栈稳定
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    fjJumpToFriendHome();
                });
            }
        }
    } @catch (NSException *e) {}
    if (origFJTransform) return origFJTransform(self, _cmd, value);
    return value;
}

static void fjDoFlushMessageQueue(id self, SEL _cmd, id msg, id url) {
    sFJCurrentBridge = self;
    @try {
        NSString *msgStr = fjStringify(msg);
        if (fjInteresting(msgStr)) fjRecord([NSString stringWithFormat:@"[JS→原生] %@", msgStr]);
        NSString *urlStr = fjStringify(url);
        if (fjInteresting(urlStr)) fjRecord([NSString stringWithFormat:@"[BridgeURL] %@", urlStr]);
        // 兜底：JS 里出现 friendHome.html?userId=xxx 也记下对方
        if ([msgStr containsString:@"friendHome.html"]) {
            NSString *uid = fjQueryValue(msgStr, @"userId");
            if (uid.length) { sFJPendingUserId = uid; sFJPendingAt = [[NSDate date] timeIntervalSince1970]; }
        }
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
