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
//  功能：扫好友蚂蚁森林分享码 → 记住对方 → 加完好友后，点一下按钮进入对方森林。
//        v6.0 起已移除自动浇水与资料页识别。
//        v6.5 起彻底取消"自动跳转"：扫码只记住目标，绝不自己跳（避免好友还没加上就跳走），
//             必须由用户点击按钮后才跳转。
//        v7.0-probe：为"自动加好友"做一次性取证——抓点加好友时的 JS→原生调用(接口名+参数)，
//             以及 friendHome 页面"加好友"按钮的 DOM 结构。不自动加，只记录，供下一版写精准逻辑。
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
// 【v11.0】日志自动上报：地址/token 都放这里，可随时改。用 NSUserDefaults 可覆盖（面板可配置）。
static NSString * const FJReportURLKey  = @"FJReportURL";
static NSString * const FJReportTOKENKey = @"FJReportTOKEN";
static NSString * const FJReportURLDefault  = @"https://www.666661314.xyz/fj_log.php";
static NSString * const FJReportTOKENDefault = @"fjlog_20261216_a7x9";
static NSString * const FJInstallMarker = @"antforestFriendJumpHooksInstalled";
// 【v11.0】上报内部状态
static IMP sFJReportOrigDataTask = NULL;          // hook 前保存的原始 dataTask IMP（绕过抓包 hook）
static NSMutableArray<NSString *> *sFJReportBuf = nil;
static id sFJReportLock = nil;                    // 固定锁对象（fjEnsureLogs 中初始化）
static NSInteger sFJReportBatchSize = 12;         // 攒够多少条立即上报
static NSTimeInterval sFJReportLastFlush = 0;     // 上次上报时间
static dispatch_source_t sFJReportTimer = nil;
static const void *FJCollapsedKey = &FJCollapsedKey;
static const void *FJPanelTagKey = &FJPanelTagKey;

#pragma mark - 可设置项
// 【v6.5】已取消«自动跳转»开关：扫码只记录目标，是否跳转完全由用户点按钮决定。
// 【v8.0】自动加好友开关（默认开）：进对方森林后自动点"加好友"按钮
static NSString * const FJAutoAddKey = @"FJAutoAddEnabled";
static BOOL fjAutoAddEnabled(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:FJAutoAddKey] ? [d boolForKey:FJAutoAddKey] : YES;
}

#pragma mark - 独立探测日志（内存 + 沙盒文件，不依赖 AntForestManager）

static NSMutableArray<NSString *> *sFJLogs = nil;
static NSMutableSet<NSString *> *sFJSeen = nil;
static NSInteger const FJMaxLogs = 400;
static NSInteger sFJLogWriteEpoch = 0;  // 【v4.3.2】清空日志时自增，阻断在途异步写回

#pragma mark - 加好友跳转状态（扫分享码 → 记住对方 → 加好友成功后跳对方森林）
static NSString *sFJPendingUserId = nil;   // 本次扫码对象 userId（严格锁定，禁止被收能量回包覆盖）
static NSString *sFJPendingShareId = nil;  // 对应的 shareId（用于拼 friendHome URL）
static NSString *sFJPendingHomeURL = nil;  // 【v4.3】支付宝自己拼好的完整 friendHome URL（原样 push，避免 shareId 编码错）
static NSTimeInterval sFJPendingAt = 0;    // 记录时间（超过窗口失效）
static NSMutableSet<NSString *> *sFJJumpedKeys = nil; // 已跳转去重（userId+shareId）
static BOOL sFJFriendFound = NO;           // 是否在回包里确认「已是好友(isMyFriend=1)」
static NSString *sFJAutoJumpedFor = nil;   // 【v10.7】已安排自动跳对方森林的 userId（每个目标只自动跳一次）
static BOOL sFJPopProfileRetried = NO;     // 【v10.9】退出资料页重试标记（移到全局，供会话清理重置）
static NSString *sFJFinishedUid = nil;     // 【v10.9】已完成并清理的 userId，防止旧森林页消息把会话重新锁回来
static NSString *sFJFinishedShareId = nil; // 【v10.9】已完成并清理的 shareId，忽略旧页面重复的 BridgeURL
static id sFJCurrentBridge = nil;          // 最近活跃的 bridge（用于精准定位当前 webview 注入）
static BOOL sFJTargetLocked = NO;          // 目标是否已锁定。锁定后任何回包/URL 都不得覆盖，直到新扫码会话

// 【v8.0】自动加好友：森林 H5「加好友」按钮已点（阶段1）
static NSString *sFJAutoAddDoneFor = nil;
// 【v8.2】资料页底部原生「加好友」按钮已点（阶段2）
static NSString *sFJNativeAddDoneFor = nil;
static NSTimeInterval sFJStage1At = 0;      // 【v9.0】阶段1(进资料页)完成时刻，用于超时重试
// 【v8.1】自动加好友持续轮询：页面加载慢时，1.5/3/5s 三次早就过了，按钮还没渲染。
//         改为锁定目标后每 1.2s 尝试一次，直到点上或超时，覆盖页面加载完成时刻。
static dispatch_source_t sFJAddTimer = nil;
static NSInteger sFJAddTick = 0;
static NSInteger const FJAddMaxTicks = 120;  // 【v8.5】120 × 1.2s ≈ 144s（跳转/加载更从容）
static NSString *sFJAddTargetUid = nil;

// 【v7.0-probe】加好友探测：一次性取证，避免重复注入 JS 刷屏
static NSString *sFJProbeShareId = nil;    // 已探测过 DOM 的 shareId
static NSMutableSet<NSString *> *sFJProbeOps = nil; // 已记录的 JS→原生 op（去重）
static BOOL sFJProbeClickHookInstalled = NO; // DOM click 监听是否已注入

// 【v6.5】定时自动跳转已整体移除：扫码只锁目标，跳不跳完全听用户的
static void fjRefreshButtonLook(void);             // 【v6.4】锁定目标后按钮换"可跳"外观
static void fjToast(NSString *text);               // 轻提示（定义在下方）
static id fjWebViewForBridge(id bridge);           // 【v7.0-probe】探测 JS 注入需要（定义在下方）
static BOOL fjAutoAddFriend(id bridge);            // 【v8.1】自动加好友，返回是否点到（定义在下方）
static BOOL fjClickNativeAddFriend(void);          // 【v8.2】点击资料页底部原生「加好友」按钮
static void fjClickAddFriendH5(void);              // H5 兜底点资料页「加好友」（定义在下方）
static void fjRealTapAddFriend(id webview);        // 【v9.0】原生注入真实触摸(isTrusted=true)
static NSInteger sFJRealTapCount = 0;              // 【v9.0】真实触摸注入次数上限
// 【v9.3】注入瞬间 hook hitTest，强制让目标坐标命中网页内部(WKContentView)，绕开原生覆盖层
static IMP sFJOrigWindowHitTest = NULL;
static UIView *sFJForceHitView = nil;
static CGPoint sFJForceHitPt = {0, 0};
static BOOL sFJForceHitOn = NO;
static void fjStartAddTimer(NSString *uid);        // 【v8.1】持续轮询定时器
static void fjJumpToFriendHome(void);              // 【v10.8】自动/手动跳对方森林（定义在下方）
static void fjStopAddTimer(void);
static UIWindow *fjKeyWindow(void);                // 【v8.2】取前台 keyWindow（定义在下方）
static BOOL fjHook(Class cls, SEL sel, IMP replacement, IMP *original);
static NSString *fjTopVCName(UIWindow *w);         // 【v10.1-probe】顶层 VC 类名（定义在下方）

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
        if (!sFJReportLock) sFJReportLock = [NSObject new];   // 【v11.0】上报锁
        if (!sFJReportBuf) sFJReportBuf = [NSMutableArray array];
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

#pragma mark - 【v11.0】日志自动上报到宝塔服务器
// 读取上报地址/token（NSUserDefaults 可覆盖默认值）
static NSString *fjReportURL(void) {
    NSString *u = [[NSUserDefaults standardUserDefaults] stringForKey:FJReportURLKey];
    return (u.length > 0) ? u : FJReportURLDefault;
}
static NSString *fjReportToken(void) {
    NSString *t = [[NSUserDefaults standardUserDefaults] stringForKey:FJReportTOKENKey];
    return (t.length > 0) ? t : FJReportTOKENDefault;
}
// 判断一个 URL 是否是我们自己的上报地址（抓包 hook 用它来自我过滤）
static BOOL fjIsReportURL(NSString *u) {
    return [u containsString:@"fj_log.php"] || [u containsString:@"666661314.xyz"];
}
// 真正把当前缓冲的日志 POST 出去（后台、绕过 hook）
static void fjReportFlush(BOOL force) {
    @synchronized (sFJReportLock) {
        if (!sFJReportBuf || sFJReportBuf.count == 0) return;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!force && sFJReportBuf.count < sFJReportBatchSize && (now - sFJReportLastFlush) < 4.0) return;
        sFJReportLastFlush = now;
        NSArray *batch = [sFJReportBuf copy];
        [sFJReportBuf removeAllObjects];
        NSString *body = [batch componentsJoinedByString:@"\n"];
        NSString *token = fjReportToken();
        NSString *urlStr = fjReportURL();
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
            @try {
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                                                  cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                              timeoutInterval:10];
                req.HTTPMethod = @"POST";
                [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                NSDictionary *obj = @{@"token": token, @"log": body};
                NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
                req.HTTPBody = json;
                if (sFJReportOrigDataTask) {
                    NSURLSession *sess = [NSURLSession sharedSession];
                    void (^cb)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *r, NSError *e) {};
                    id task = ((id (*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))sFJReportOrigDataTask)(sess, @selector(dataTaskWithRequest:completionHandler:), req, cb);
                    [task resume];
                }
            } @catch (NSException *e) {}
        });
    }
}
// 【v11.1】只上报关键流程日志（抓包/H5/JSBridge/DOM 等噪音留在本地面板，不上报）
static BOOL fjIsKeyReportLine(NSString *line) {
    if (!line.length) return NO;
    // 明确排除的噪音标签
    NSArray *noise = @[@"[抓包]", @"[JS调用]", @"[DOM按钮]", @"[点击记录]", @"[AX@",
                       @"[快照#", @"[资料页DOM", @"[资料页快照", @"[手势]", @"[IVAR]",
                       @"[类名]", @"[v10.4 类名]", @"[控件树", @"[v10.4] CKP", @"[v10.4] 方法",
                       @"[v10.4] 开始 dump", @"[v10.4] 控件树 dump", @"[v10.4-probe]",
                       @"[自动加]", @"[真实触摸]", @"[点击定位]", @"[抓取]"];
    for (NSString *n in noise) if ([line containsString:n]) return NO;
    // 关键节点白名单
    NSArray *keys = @[@"已加载", @"[扫码]", @"[目标]", @"[好友]", @"[跳转]", @"自动点森林页",
                      @"已进入资料页", @"oneTapGesture", @"自动点按", @"自动进入对方蚂蚁森林",
                      @"验证弹窗", @"流程完成", @"已清除会话缓存", @"锁定对方", @"等待超时",
                      @"放弃", @"失败", @"异常", @"错误", @"未定位", @"未识别", @"未能退出"];
    for (NSString *k in keys) if ([line containsString:k]) return YES;
    // 其余（未知但非噪音）也上报，避免漏掉重要信息
    return YES;
}
// 由 fjRecord 调用：把一行日志放入上报缓冲
static void fjReportPushLine(NSString *line) {
    if (!fjIsKeyReportLine(line)) return;   // 【v11.1】噪音不上报
    @synchronized (sFJReportLock) {
        if (!sFJReportBuf) sFJReportBuf = [NSMutableArray array];
        [sFJReportBuf addObject:line];
    }
    fjReportFlush(NO);
}
// 定时兜底 flush（每 5 秒），保证低频日志也能上报
static void fjStartReportTimer(void) {
    if (sFJReportTimer) return;
    sFJReportTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0));
    dispatch_source_set_timer(sFJReportTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                              (uint64_t)(5 * NSEC_PER_SEC), (uint64_t)(1 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sFJReportTimer, ^{ fjReportFlush(NO); });
    dispatch_resume(sFJReportTimer);
}

// 记录一条探测日志（去重、落盘、内存保留）
static void fjRecord(NSString *line) {
    if (!line.length) return;
    fjEnsureLogs();
    NSString *text = line;
    if (text.length > 1000) text = [[text substringToIndex:1000] stringByAppendingString:@"…(截断)"];
    NSInteger epoch;
    @synchronized (sFJLogs) {
        if ([sFJSeen containsObject:text]) return;
        [sFJSeen addObject:text];
        [sFJLogs addObject:[NSString stringWithFormat:@"[%@] %@", fjNow(), text]];
        while (sFJLogs.count > FJMaxLogs) [sFJLogs removeObjectAtIndex:0];
        epoch = sFJLogWriteEpoch;
    }
    fjReportPushLine(text);   // 【v11.0】同步上报到宝塔服务器（去重后的新日志）
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        // 【v4.3.2】若期间用户点了清空日志，版本已变，放弃这次写回
        @synchronized (sFJLogs) {
            if (epoch != sFJLogWriteEpoch) return;
        }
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

// 【v4.3.2】清空日志：清内存数组 + 去重集合 + 磁盘文件，且阻断在途的异步写回
static void fjClearLogs(void) {
    fjEnsureLogs();
    @synchronized (sFJLogs) {
        [sFJLogs removeAllObjects];
        [sFJSeen removeAllObjects];
    }
    // 版本号自增：让已排队的 dispatch_async 写回发现版本变化后放弃写入
    sFJLogWriteEpoch++;
    @try {
        [[NSFileManager defaultManager] removeItemAtPath:fjLogPath() error:nil];
    } @catch (NSException *e) {}
    // 同时清掉跳转去重，方便重新测试同一好友
    @synchronized (sFJJumpedKeys) {
        [sFJJumpedKeys removeAllObjects];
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

#pragma mark - 【v7.0-probe】加好友取证：抓 JS→原生调用 + 页面按钮 DOM + 点击事件
// 目标：拿到"点加好友"时真正调用的接口名与参数（下一版可直接构造这个调用实现自动加），
//      以及 friendHome 页面"加好友"按钮的 DOM 特征（作为模拟点击备选路径）。
// 本版只记录、不自动加，绝不干扰用户手动操作。

// 已知常规轮询/查询接口（噪音，不记录）
static BOOL fjProbeIsNoise(NSString *op) {
    NSArray *noise = @[@"queryTaskList", @"queryFriendHomePage", @"queryCommonSign", @"queryHomePage",
                       @"queryEnergyRanking", @"queryMiscInfo", @"queryBizType", @"takeLook",
                       @"transferEnergy", @"waterReminder", @"waterRemind", @"applyTask",
                       @"collectEnergy", @"queryBubble", @"queryEnergy", @"getEnergy",
                       @"queryFriendRank", @"syncData", @"getConfig", @"queryUser", @"queryBizType"];
    for (NSString *n in noise) if ([op rangeOfString:n options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

// 加好友相关关键词（用于抓包筛选）
static NSArray<NSString *> *fjProbeFriendKeys(void) {
    return @[@"addfriend", @"applyfriend", @"addcontact", @"friendapply", @"applyadd",
             @"add_friend", @"friend_apply", @"addnewfriend", @"agreeadd", @"confirmadd",
             @"antfriend", @"relation", @"contact", @"social"];
}
static BOOL fjProbeHasFriendKey(NSString *s) {
    if (!s.length) return NO;
    NSString *low = s.lowercaseString;
    for (NSString *k in fjProbeFriendKeys()) if ([low containsString:k]) return YES;
    return NO;
}

// 【v10.0-probe】抓包版：不是只记录"有 operationType 的非查询 op"，而是把每条 JS→原生调用都看一遍：
// - 常规 op：保持原样记 [JS调用]（去重）
// - 无 operationType 但数据含加好友关键词：记 [抓包][JSBridge]
// - 原始消息含关键词：兜底记 [抓包][JSBridge-raw]
static NSInteger sFJProbeHitCount = 0;
static void fjProbeOutgoingMsg(id msg) {
    @try {
        NSString *raw = fjStringify(msg);
        BOOL rawHit = fjProbeHasFriendKey(raw);
        NSArray *arr = nil;
        if ([msg isKindOfClass:NSArray.class]) {
            arr = (NSArray *)msg;
        } else if ([msg isKindOfClass:NSString.class]) {
            NSData *d = [(NSString *)msg dataUsingEncoding:NSUTF8StringEncoding];
            id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([o isKindOfClass:NSArray.class]) arr = (NSArray *)o;
        }
        if (!arr.count) {
            if (rawHit && sFJProbeHitCount < 60) {
                sFJProbeHitCount++;
                fjRecord([NSString stringWithFormat:@"[抓包][JSBridge-raw] %@", raw]);
            }
            return;
        }
        if (!sFJProbeOps) sFJProbeOps = [NSMutableSet set];
        for (id item in arr) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *d = (NSDictionary *)item;
            NSDictionary *data = [d objectForKey:@"data"];
            NSString *handler = [d objectForKey:@"handlerName"] ?: @"?";
            NSString *op = [data isKindOfClass:NSDictionary.class] ? [data objectForKey:@"operationType"] : nil;
            if (![op isKindOfClass:NSString.class]) op = @"";
            if (op.length && fjProbeIsNoise(op)) continue;
            NSString *dataStr = data ? fjStringify(data) : fjStringify(d);
            BOOL hit = fjProbeHasFriendKey(dataStr);
            if (op.length) {
                if ([sFJProbeOps containsObject:op]) continue;  // 同一接口只记一次，避免刷屏
                [sFJProbeOps addObject:op];
                fjRecord([NSString stringWithFormat:@"[JS调用] handler=%@ op=%@ 参数=%@", handler, op, dataStr]);
            } else if ((hit || rawHit) && sFJProbeHitCount < 60) {
                NSString *dedup = [NSString stringWithFormat:@"%@|%@", handler, dataStr];
                if (![sFJProbeOps containsObject:dedup]) {
                    [sFJProbeOps addObject:dedup];
                    sFJProbeHitCount++;
                    fjRecord([NSString stringWithFormat:@"[抓包][JSBridge] handler=%@ data=%@", handler, dataStr]);
                }
            }
        }
    } @catch (NSException *e) {}
}

// 注入 JS 到当前 webview
static void fjProbeEvalJS(id bridge, NSString *js, NSString *tag) {
    id webview = fjWebViewForBridge(bridge);
    if (!webview) {
        fjRecord([NSString stringWithFormat:@"[%@] 未定位到 webview，跳过", tag]);
        return;
    }
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, ^(id result, NSError *error) {
        @try {
            if (error) { fjRecord([NSString stringWithFormat:@"[%@] JS错误: %@", tag, error.localizedDescription]); return; }
            NSString *s = [result isKindOfClass:NSString.class] ? (NSString *)result : fjStringify(result);
            if (!s.length || [s isEqualToString:@"null"] || [s isEqualToString:@"<null>"]) s = @"(空)";
            fjRecord([NSString stringWithFormat:@"[%@] %@", tag, s]);
        } @catch (NSException *e) {}
    });
}

// 安装一次 click 捕获监听 + 抓当前页面"加好友"按钮 DOM
static void fjProbeInstallClickHook(id bridge) {
    NSString *js =
    @"(function(){try{"
    @"if(!window.__fjClickInstalled){window.__fjClickInstalled=true;window.__fjClicks=[];"
    @"window.__fjOnEv=function(e){try{"
    @"var t=e.target;var info={ev:e.type,tag:t.tagName||'',id:t.id||'',"
    @"cls:(typeof t.className==='string'?t.className:'').slice(0,120),"
    @"txt:(t.textContent||t.innerText||'').trim().slice(0,60),"
    @"html:(t.outerHTML||'').slice(0,280)};"
    @"var p=t;for(var i=0;i<5&&p;i++){var a=p.getAttribute&&(p.getAttribute('data-action')||p.getAttribute('onclick'));"
    @"if(a||p.tagName==='BUTTON'||p.tagName==='A'){info.clickable={tag:p.tagName,id:p.id||'',"
    @"cls:(typeof p.className==='string'?p.className:'').slice(0,120),html:(p.outerHTML||'').slice(0,280)};break;}p=p.parentElement;}"
    @"window.__fjClicks.push(info);if(window.__fjClicks.length>20)window.__fjClicks.shift();"
    @"}catch(err){}};"
    @"document.addEventListener('click',window.__fjOnEv,true);"
    @"document.addEventListener('touchend',window.__fjOnEv,true);}"
    @"var out=[];var all=document.querySelectorAll('*');"
    @"for(var i=0;i<all.length;i++){var e=all[i];var txt=(e.textContent||e.innerText||'').trim();"
    @"if(txt&&txt.length<=20&&(txt.indexOf('加好友')>=0||txt.indexOf('加为好友')>=0||txt.indexOf('添加')>=0||txt.indexOf('好友')>=0)){"
    @"var r=e.getBoundingClientRect();if(r.width>0&&r.height>0){"
    @"out.push({tag:e.tagName,id:e.id||'',cls:(typeof e.className==='string'?e.className:'').slice(0,100),"
    @"txt:txt,html:(e.outerHTML||'').slice(0,250),x:Math.round(r.left),y:Math.round(r.top)});}}"
    @"}return JSON.stringify({url:location.href,btns:out.slice(0,15)});"
    @"}catch(err){return 'ERR:'+err.message;}})()";
    fjProbeEvalJS(bridge, js, @"DOM按钮");
}

// 读取已捕获的点击事件（用户手动点加好友后调用）
static void fjProbeReadClicks(id bridge) {
    NSString *js = @"(function(){try{return JSON.stringify({clicks:(window.__fjClicks||[]).slice(-12)});}"
                   @"catch(err){return 'ERR:'+err.message;}})()";
    fjProbeEvalJS(bridge, js, @"点击记录");
}

#pragma mark - 【v10.1-probe】资料页取证：pushWindow(profile) 之后的页面 DOM / 原生控件 / 点击定位
// v10.0 日志证实：friendHome 的“加好友”按钮只调用 pushWindow 跳到 appId=20000166 个人主页，
// 真正加好友发生在资料页。这里在跳转后周期快照资料页：所有 WKWebView 的 URL+好友按钮 DOM，
// 所有原生控件的“好友/添加/申请”文字，以及用户点击命中的控件。
static BOOL sFJProfileProbeOn = NO;
static NSInteger sFJProfileProbeTicks = 0;
static NSInteger sFJProbeTapLogCount = 0;
static NSString *sFJProfileLastSnap = nil;
static dispatch_source_t sFJProfileTimer = nil;
static IMP sFJOrigSendEvent = NULL;

static NSString *fjProbeViewText(UIView *v) {
    if (!v) return @"";
    NSMutableString *s = [NSMutableString string];
    UIView *cur = v;
    for (int i = 0; i < 7 && cur; i++) {
        NSString *t = nil;
        if ([cur isKindOfClass:UILabel.class]) t = ((UILabel *)cur).text;
        else if ([cur isKindOfClass:UIButton.class]) t = [((UIButton *)cur) titleForState:UIControlStateNormal];
        else if ([cur isKindOfClass:UITextField.class]) t = ((UITextField *)cur).text;
        if (!t.length) t = cur.accessibilityLabel;
        if (t.length) [s appendFormat:@"%@=%@; ", NSStringFromClass(cur.class), [t substringToIndex:MIN(t.length, 24)]];
        cur = cur.superview;
    }
    return s;
}

// 【v10.2-probe】短描述命中链：Class(x,y wxh)[文本]，最多8级，单条 <240 字
static NSString *fjProbeShortChain(UIView *v) {
    NSMutableString *s = [NSMutableString string];
    UIView *cur = v;
    for (int i = 0; i < 9 && cur; i++) {
        if (i) [s appendString:@" < "];
        [s appendFormat:@"%@(%.0f,%.0f %.0fx%.0f)",
         NSStringFromClass(cur.class), cur.frame.origin.x, cur.frame.origin.y,
         cur.frame.size.width, cur.frame.size.height];
        NSString *t = nil;
        if ([cur isKindOfClass:UILabel.class]) t = ((UILabel *)cur).text;
        else if ([cur isKindOfClass:UIButton.class]) t = [((UIButton *)cur) titleForState:UIControlStateNormal];
        if (!t.length) t = cur.accessibilityLabel;
        if (t.length) [s appendFormat:@"{%@}", [t substringToIndex:MIN(t.length, 14)]];
        if (s.length > 240) break;
        cur = cur.superview;
    }
    return s;
}

// 【v10.3-probe】资料页是 Falcon(CK) 自绘引擎（B2HPageViewController + CKFalconPageView + CKPView），
// 没有 UIButton/UIControl、也没有 WKWebView，所以前几版的 DOM/hitTest 都找不到按钮。
// 自绘引擎通常会把按钮挂到无障碍树上（UIAccessibilityElement），这里遍历无障碍树并尝试 accessibilityActivate。
static NSInteger sFJAXLogCount = 0;
static NSInteger sFJAXTryCount = 0;
static BOOL sFJAXActivated = NO;
static BOOL sFJAXAfterTapDumped = NO;
static BOOL sFJGestureDumped = NO;
static BOOL sFJClassNamesDumped = NO;

// 【v10.4-probe】Falcon 资料页：CKSelf-drawn 引擎没有无障碍节点，但底栏 CKPView 的原生手势
// 处理器是 CKPView.oneTapGesture:。这里直接构造一个“已完成点击”的假手势并调用该 handler，
// 同时 dump CKPView 的 _oneTap/_longPress/_conflictPan 等 ivar，确认真实事件绑定。
static BOOL sFJAutoTapScheduled = NO;
static BOOL sFJAutoTapDone = NO;
static UIView *sFJAutoTapBar = nil;
static CGPoint sFJAutoTapWinPt = {0, 0};
static NSString *sFJHierPrefix = @"控件树";
static IMP sFJOrigOneTap = NULL;

static void fjProbeDumpAX(NSString *tag);
static void fjProbeDumpGestures(void);
static void fjProbeDumpIvarList(NSString *clsName);
static void fjProbeDumpClassNames(void);
static void fjProbeDumpHier(UIView *v, NSInteger depth, NSInteger *idx);

static BOOL fjViewTreeContainsClass(UIView *v, Class cls, NSInteger depth) {
    if (!v || !cls || depth > 14) return NO;
    if ([v isKindOfClass:cls]) return YES;
    for (UIView *s in v.subviews) {
        if (fjViewTreeContainsClass(s, cls, depth + 1)) return YES;
    }
    return NO;
}

// 资料页是否可见：顶层 VC 是 B2HPageViewController 或窗口里出现 CKFalconPageView。
// 注意不能用“页面URL变化”判断——进对方森林 H5(friendHome.html) 时 URL 也会变，会提前误触发。
// 【v10.7】递归检查 VC 树（含 childViewControllers / presentedViewController）是否含某类名。
// 资料页 B2HPageViewController 常被 push 在子控制器里，只查 presentedViewController 会漏判，
// 导致森林页阶段1以为还没进资料页而重复点击『加好友』，资料页被 pushWindow 刷新两次。
static BOOL fjVCContainsClass(UIViewController *vc, NSString *clsName, NSInteger depth) {
    if (!vc || !clsName.length || depth > 10) return NO;
    if ([NSStringFromClass(vc.class) containsString:clsName]) return YES;
    for (UIViewController *c in vc.childViewControllers) {
        if (fjVCContainsClass(c, clsName, depth + 1)) return YES;
    }
    if (vc.presentedViewController) return fjVCContainsClass(vc.presentedViewController, clsName, depth + 1);
    return NO;
}

static BOOL fjProfilePageVisible(void) {
    @try {
        Class falcon = NSClassFromString(@"CKFalconPageView");
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.hidden || w.alpha <= 0.01) continue;
            if (fjVCContainsClass(w.rootViewController, @"B2HPageViewController", 0)) return YES;
            if (falcon) {
                UIView *root = w.rootViewController.view ?: w;
                if (fjViewTreeContainsClass(root, falcon, 0)) return YES;
            }
        }
    } @catch (NSException *e) {}
    return NO;
}

static void fjCollectCKPViews(UIView *v, NSInteger depth, NSMutableArray<UIView *> *out) {
    if (!v || depth > 16 || out.count >= 12) return;
    if (v.tag == FJButtonTag) return;
    if ([NSStringFromClass(v.class) isEqualToString:@"CKPView"]) [out addObject:v];
    for (UIView *s in v.subviews) fjCollectCKPViews(s, depth + 1, out);
}

static NSString *fjProbeIvarValueDesc(id obj, NSString *ivName) {
    @try {
        Ivar iv = class_getInstanceVariable([obj class], ivName.UTF8String);
        if (!iv) iv = class_getInstanceVariable([obj class], [@"_" stringByAppendingString:ivName].UTF8String);
        if (!iv) return @"(noivar)";
        const char *enc = ivar_getTypeEncoding(iv);
        if (!enc || enc[0] != '@') return [NSString stringWithFormat:@"(%s)", enc ?: "?"];
        id val = object_getIvar(obj, iv);
        if (!val) return @"nil";
        NSString *d = @"";
        @try { d = [val description] ?: @""; } @catch (NSException *e) { d = @"(desc-err)"; }
        d = [d stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        if (d.length > 90) d = [d substringToIndex:90];
        return [NSString stringWithFormat:@"%@{%@}", NSStringFromClass([val class]), d];
    } @catch (NSException *e) { return @"(err)"; }
}

static void fjProbeDumpCKPInteresting(NSString *tag) {
    NSMutableArray<UIView *> *bars = [NSMutableArray array];
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || w.alpha <= 0.01) continue;
        fjCollectCKPViews(w.rootViewController.view ?: w, 0, bars);
    }
    fjRecord([NSString stringWithFormat:@"[v10.4] CKPView 共%lu个 (%@)", (unsigned long)bars.count, tag ?: @""]);
    NSInteger n = 0;
    for (UIView *v in bars) {
        if (n >= 8) break;
        n++;
        fjRecord([NSString stringWithFormat:@"[v10.4] CKP%ld(%.0f,%.0f %.0fx%.0f) id=%@ tap=%@ lp=%@ cf=%@ gr=%lu",
                  (long)n, v.frame.origin.x, v.frame.origin.y, v.frame.size.width, v.frame.size.height,
                  fjProbeIvarValueDesc(v, @"uniqueId"),
                  fjProbeIvarValueDesc(v, @"oneTap"),
                  fjProbeIvarValueDesc(v, @"longPress"),
                  fjProbeIvarValueDesc(v, @"conflictPan"),
                  (unsigned long)v.gestureRecognizers.count]);
    }
}

static void fjProbeDumpMethods(NSString *clsName, NSArray<NSString *> *keys, NSInteger maxN) {
    @try {
        Class c = NSClassFromString(clsName);
        if (!c) { fjRecord([NSString stringWithFormat:@"[v10.4] 类不存在 %@", clsName]); return; }
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        NSMutableArray<NSString *> *hits = [NSMutableArray array];
        for (unsigned int i = 0; i < n && hits.count < (NSUInteger)maxN; i++) {
            NSString *sn = NSStringFromSelector(method_getName(ms[i]));
            NSString *low = sn.lowercaseString;
            BOOL ok = (keys.count == 0);
            for (NSString *k in keys) {
                if ([low containsString:k]) { ok = YES; break; }
            }
            if (ok && ![hits containsObject:sn]) [hits addObject:sn];
        }
        free(ms);
        fjRecord([NSString stringWithFormat:@"[v10.4] 方法 %@(%u) 命中%lu个", clsName, n, (unsigned long)hits.count]);
        for (NSUInteger i = 0; i < hits.count; i += 3) {
            NSRange r = NSMakeRange(i, MIN(3, hits.count - i));
            fjRecord([NSString stringWithFormat:@"[v10.4] %@: %@", clsName,
                      [[hits subarrayWithRange:r] componentsJoinedByString:@", "]]);
        }
    } @catch (NSException *e) {}
}

// 假手势：继承 UIGestureRecognizer，覆盖 state/locationInView:/view 等，模拟“点已结束”
static CGPoint fjFakeGRLocationInView(id self, SEL _cmd, UIView *view) {
    if (!view) return sFJAutoTapWinPt;
    return [view convertPoint:sFJAutoTapWinPt fromView:nil];
}
static CGPoint fjFakeGRLocationOfTouch(id self, SEL _cmd, NSUInteger idx, UIView *view) {
    return fjFakeGRLocationInView(self, _cmd, view);
}
static UIGestureRecognizerState fjFakeGRState(id self, SEL _cmd) { return UIGestureRecognizerStateEnded; }
static UIView *fjFakeGRView(id self, SEL _cmd) { return sFJAutoTapBar; }
static NSUInteger fjFakeGRNumber(id self, SEL _cmd) { return 1; }

static id fjProbeMakeFakeTapGesture(void) {
    Class base = [UIGestureRecognizer class];
    Class cls = NSClassFromString(@"FJFakeTapGestureRecognizer");
    if (!cls) {
        cls = objc_allocateClassPair(base, "FJFakeTapGestureRecognizer", 0);
        if (cls) {
            Method m;
            m = class_getInstanceMethod(base, @selector(locationInView:));
            if (m) class_addMethod(cls, @selector(locationInView:), (IMP)fjFakeGRLocationInView, method_getTypeEncoding(m));
            m = class_getInstanceMethod(base, @selector(locationOfTouch:inView:));
            if (m) class_addMethod(cls, @selector(locationOfTouch:inView:), (IMP)fjFakeGRLocationOfTouch, method_getTypeEncoding(m));
            m = class_getInstanceMethod(base, @selector(state));
            if (m) class_addMethod(cls, @selector(state), (IMP)fjFakeGRState, method_getTypeEncoding(m));
            m = class_getInstanceMethod(base, @selector(view));
            if (m) class_addMethod(cls, @selector(view), (IMP)fjFakeGRView, method_getTypeEncoding(m));
            m = class_getInstanceMethod(base, @selector(numberOfTouches));
            if (m) class_addMethod(cls, @selector(numberOfTouches), (IMP)fjFakeGRNumber, method_getTypeEncoding(m));
            objc_registerClassPair(cls);
        }
    }
    if (!cls) return nil;
    id g = nil;
    @try { g = [[cls alloc] initWithTarget:nil action:NULL]; } @catch (NSException *e) {}
    if (!g) { @try { g = [[cls alloc] init]; } @catch (NSException *e) {} }
    if (g) {
        @try { [g setValue:@(UIGestureRecognizerStateEnded) forKey:@"state"]; } @catch (NSException *e) {}
    }
    return g;
}

static void fjProbeDumpHierOnce(NSString *prefix, NSInteger budget);

// 【v10.8】资料页自动点按后的收尾监控：
// 资料页是原生 Falcon 页面，加好友后森林 H5 不会自动刷新，桥回包里的 isMyFriend 确认事件收不到，
// 所以改为以“自动点按完加好友按钮”为起点：无验证弹窗等 2.5s 后自动进森林；有验证弹窗等弹窗关闭后再进。
static dispatch_source_t sFJPostTapTimer = nil;
static BOOL sFJPostTapSawDialog = NO;
static NSInteger sFJPostTapTicks = 0;
static NSInteger sFJPostTapDialogGoneTicks = 0;

static void fjStopPostTapWatch(void) {
    if (sFJPostTapTimer) { dispatch_source_cancel(sFJPostTapTimer); sFJPostTapTimer = nil; }
}

static BOOL fjFindVisibleTextView(UIView *v, NSInteger depth) {
    if (!v || v.hidden || v.alpha < 0.05 || depth > 14) return NO;
    if ([v isKindOfClass:UITextView.class]) {
        CGRect f = [v convertRect:v.bounds toView:nil];
        if (f.size.width > 60 && f.size.height > 40) return YES;
    }
    for (UIView *s in v.subviews) {
        if (fjFindVisibleTextView(s, depth + 1)) return YES;
    }
    return NO;
}

static BOOL fjVerifyDialogVisible(void) {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || w.alpha < 0.05) continue;
        if (fjFindVisibleTextView(w, 0)) return YES;
    }
    return NO;
}

static void fjScheduleAutoEnterForest(NSString *reason) {
    NSString *uidNow = [sFJPendingUserId copy];
    if (!uidNow.length || !fjAutoAddEnabled()) return;
    if (sFJAutoJumpedFor && [sFJAutoJumpedFor isEqualToString:uidNow]) return;
    sFJAutoJumpedFor = uidNow;
    fjRecord([NSString stringWithFormat:@"[v10.8] %@，自动进入对方蚂蚁森林", reason ?: @"加好友完成"]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![uidNow isEqualToString:sFJPendingUserId]) return;
        if (!fjAutoAddEnabled()) return;
        fjJumpToFriendHome();
    });
}

static void fjStartPostTapWatch(void) {
    fjStopPostTapWatch();
    sFJPostTapSawDialog = NO;
    sFJPostTapTicks = 0;
    sFJPostTapDialogGoneTicks = 0;
    sFJPostTapTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sFJPostTapTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.5 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sFJPostTapTimer, ^{
        @try {
            sFJPostTapTicks++;
            NSString *uidNow = sFJPendingUserId;
            if (!uidNow.length || (sFJAutoJumpedFor && [sFJAutoJumpedFor isEqualToString:uidNow])) {
                fjStopPostTapWatch();
                return;
            }
            if (!fjProfilePageVisible()) {
                if (sFJPostTapTicks >= 6) fjStopPostTapWatch(); // 已不在资料页，交给其它路径
                return;
            }
            BOOL dlg = fjVerifyDialogVisible();
            if (dlg) {
                if (!sFJPostTapSawDialog) {
                    sFJPostTapSawDialog = YES;
                    fjRecord(@"[v10.8] 检测到加好友验证弹窗，等弹窗关闭后再自动进入森林");
                }
                sFJPostTapDialogGoneTicks = 0;
                return;
            }
            if (sFJPostTapSawDialog) {
                sFJPostTapDialogGoneTicks++;
                if (sFJPostTapDialogGoneTicks >= 2) {
                    fjStopPostTapWatch();
                    fjScheduleAutoEnterForest(@"验证弹窗已关闭");
                }
                return;
            }
            // 无弹窗：点按后等 2.5s 视为加好友已完成
            if (sFJPostTapTicks >= 5) {
                fjStopPostTapWatch();
                fjScheduleAutoEnterForest(@"资料页加好友点按完成");
            }
        } @catch (NSException *e) { fjStopPostTapWatch(); }
    });
    dispatch_resume(sFJPostTapTimer);
}

static void fjProbeAutoTapProfileBar(void) {
    if (sFJAutoTapDone) return;
    sFJAutoTapDone = YES;
    @try {
        NSMutableArray<UIView *> *bars = [NSMutableArray array];
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.hidden || w.alpha <= 0.01) continue;
            fjCollectCKPViews(w.rootViewController.view ?: w, 0, bars);
        }
        UIView *bar = nil;
        for (UIView *v in bars) {
            if (![v respondsToSelector:NSSelectorFromString(@"oneTapGesture:")]) continue;
            if (!bar || v.frame.origin.y > bar.frame.origin.y) bar = v;
        }
        if (!bar) { fjRecord(@"[v10.4] 自动点按：未找到带 oneTapGesture 的 CKPView"); return; }
        // 右下角『加好友』按钮位置（用户实测(322,785)命中该底栏）
        CGFloat lx = bar.bounds.size.width - 71;
        if (lx < 16) lx = bar.bounds.size.width * 0.82;
        CGPoint local = CGPointMake(lx, bar.bounds.size.height * 0.5);
        CGPoint winPt = [bar convertPoint:local toView:nil];
        sFJAutoTapBar = bar;
        sFJAutoTapWinPt = winPt;
        fjRecord([NSString stringWithFormat:@"[v10.4] 自动点按底栏 bar=(%.0f,%.0f %.0fx%.0f) local=(%.0f,%.0f) win=(%.0f,%.0f)",
                  bar.frame.origin.x, bar.frame.origin.y, bar.frame.size.width, bar.frame.size.height,
                  local.x, local.y, winPt.x, winPt.y]);
        id g = fjProbeMakeFakeTapGesture();
        if (!g) { fjRecord(@"[v10.4] 自动点按：创建假手势失败"); return; }
        SEL sel = NSSelectorFromString(@"oneTapGesture:");
        fjRecord(@"[v10.4] 自动点按：调用 oneTapGesture: 开始");
        ((void (*)(id, SEL, id))objc_msgSend)(bar, sel, g);
        fjRecord(@"[v10.4] 自动点按：oneTapGesture: 返回");
        // 【v10.8】点按已发出：启动收尾监控，加好友完成后自动进入对方森林
        fjStartPostTapWatch();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            fjProbeDumpCKPInteresting(@"点按后");
            fjProbeDumpAX(@"自动点按后");
            fjProbeDumpHierOnce(@"点按后树", 55);
        });
    } @catch (NSException *e) {
        fjRecord([NSString stringWithFormat:@"[v10.4] 自动点按异常: %@", e.reason]);
    }
}

static NSString *fjProbeAXDesc(id e) {
    if (!e) return @"";
    @try {
        NSString *cls = NSStringFromClass([e class]);
        NSString *label = nil;
        NSString *ident = nil;
        CGRect fr = CGRectZero;
        UIAccessibilityTraits traits = 0;
        if ([e respondsToSelector:@selector(accessibilityLabel)]) label = [e accessibilityLabel];
        if ([e respondsToSelector:@selector(accessibilityIdentifier)]) ident = [e accessibilityIdentifier];
        if ([e respondsToSelector:@selector(accessibilityFrame)]) fr = [e accessibilityFrame];
        if ([e respondsToSelector:@selector(accessibilityTraits)]) traits = [e accessibilityTraits];
        NSMutableString *s = [NSMutableString stringWithFormat:@"%@(%.0f,%.0f %.0fx%.0f) tr=%llu",
                              cls, fr.origin.x, fr.origin.y, fr.size.width, fr.size.height,
                              (unsigned long long)traits];
        if (label.length) {
            NSString *one = [label stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            [s appendFormat:@" L=%@", one.length > 40 ? [one substringToIndex:40] : one];
        }
        if (ident.length) [s appendFormat:@" id=%@", ident.length > 24 ? [ident substringToIndex:24] : ident];
        return s.length > 170 ? [s substringToIndex:170] : s;
    } @catch (NSException *ex) { return @""; }
}

static void fjProbeAXCollectElements(NSArray *els, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (![els isKindOfClass:NSArray.class] || depth > 10 || out.count >= 45) return;
    for (id e in els) {
        if (out.count >= 45) break;
        if ([e isKindOfClass:NSArray.class]) { fjProbeAXCollectElements((NSArray *)e, depth + 1, out); continue; }
        if ([e isKindOfClass:UIView.class]) continue; // UIView 由 subviews 递归处理
        NSString *d = fjProbeAXDesc(e);
        if (d.length) [out addObject:d];
        @try {
            if ([e respondsToSelector:@selector(accessibilityElements)]) {
                id sub = [e accessibilityElements];
                if ([sub isKindOfClass:NSArray.class] && ((NSArray *)sub).count) {
                    fjProbeAXCollectElements((NSArray *)sub, depth + 1, out);
                }
            }
        } @catch (NSException *ex) {}
    }
}

static void fjProbeAXWalkView(UIView *v, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!v || depth > 16 || out.count >= 45) return;
    if (v.hidden || v.alpha <= 0.01) return;
    @try {
        // 视图自身若带无障碍标签也记录（自绘容器有时直接把按钮标签挂在节点上）
        NSString *vl = v.accessibilityLabel;
        if (vl.length) {
            NSString *one = [vl stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            [out addObject:[NSString stringWithFormat:@"· 视图 %@(%.0f,%.0f %.0fx%.0f) L=%@",
                            NSStringFromClass(v.class), v.frame.origin.x, v.frame.origin.y,
                            v.frame.size.width, v.frame.size.height,
                            one.length > 30 ? [one substringToIndex:30] : one]];
        }
        // 1) 新式 accessibilityElements（自绘容器常返回 UIAccessibilityElement 数组）
        id els = nil;
        if ([v respondsToSelector:@selector(accessibilityElements)]) els = v.accessibilityElements;
        if ([els isKindOfClass:NSArray.class] && ((NSArray *)els).count) {
            NSInteger before = out.count;
            fjProbeAXCollectElements((NSArray *)els, depth, out);
            if (out.count > before) {
                [out insertObject:[NSString stringWithFormat:@"· 容器 %@ els=%lu", NSStringFromClass(v.class),
                                   (unsigned long)((NSArray *)els).count] atIndex:before];
            }
        }
        // 2) 旧式 accessibilityElementCount/AtIndex（部分自绘引擎只实现这套）
        if ([v respondsToSelector:@selector(accessibilityElementCount)]) {
            NSInteger cnt = [v accessibilityElementCount];
            if (cnt > 0 && cnt < 120) {
                for (NSInteger i = 0; i < cnt && out.count < 70; i++) {
                    id el = [v accessibilityElementAtIndex:i];
                    if (!el || [el isKindOfClass:UIView.class]) continue;
                    [out addObject:[NSString stringWithFormat:@"· 旧API[%ld] %@", (long)i, fjProbeAXDesc(el)]];
                }
            }
        }
    } @catch (NSException *ex) {}
    for (UIView *s in v.subviews) fjProbeAXWalkView(s, depth + 1, out);
}

static void fjProbeDumpAX(NSString *tag) {
    @try {
        NSMutableArray<NSString *> *out = [NSMutableArray array];
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.hidden || w.alpha <= 0.01) continue;
            UIView *root = w.rootViewController.view ?: w;
            fjProbeAXWalkView(root, 0, out);
            if (out.count >= 45) break;
        }
        fjRecord([NSString stringWithFormat:@"[AX@%@] 共%lu项", tag, (unsigned long)out.count]);
        for (NSString *s in out) {
            if (sFJAXLogCount >= 120) { fjRecord(@"[AX] 日志条数达上限"); break; }
            sFJAXLogCount++;
            fjRecord([NSString stringWithFormat:@"[AX@%@] %@", tag, s.length > 170 ? [s substringToIndex:170] : s]);
        }
    } @catch (NSException *e) {
        fjRecord([NSString stringWithFormat:@"[AX@%@] 异常: %@", tag, e.reason]);
    }
}

static BOOL fjProbeIsAddFriendAX(id e) {
    @try {
        NSString *label = nil;
        if ([e respondsToSelector:@selector(accessibilityLabel)]) label = [e accessibilityLabel];
        if (!label.length) return NO;
        if ([label containsString:@"取消"] || [label containsString:@"已添加"] || [label containsString:@"已是好友"]) return NO;
        return [label containsString:@"加好友"] || [label containsString:@"添加好友"] ||
               [label containsString:@"加为好友"] || [label containsString:@"申请加"];
    } @catch (NSException *ex) { return NO; }
}

static void fjProbeAXCollectCandidates(UIView *v, NSInteger depth, NSMutableArray *out) {
    if (!v || depth > 16 || out.count >= 10) return;
    if (v.hidden || v.alpha <= 0.01) return;
    @try {
        id els = nil;
        if ([v respondsToSelector:@selector(accessibilityElements)]) els = v.accessibilityElements;
        if ([els isKindOfClass:NSArray.class]) {
            for (id e in (NSArray *)els) {
                if (![e isKindOfClass:UIView.class] && fjProbeIsAddFriendAX(e)) {
                    if (![out containsObject:e]) [out addObject:e];
                }
            }
        }
        if ([v respondsToSelector:@selector(accessibilityElementCount)]) {
            NSInteger cnt = [v accessibilityElementCount];
            if (cnt > 0 && cnt < 120) {
                for (NSInteger i = 0; i < cnt && out.count < 10; i++) {
                    id el = [v accessibilityElementAtIndex:i];
                    if (el && ![el isKindOfClass:UIView.class] && fjProbeIsAddFriendAX(el)) {
                        if (![out containsObject:el]) [out addObject:el];
                    }
                }
            }
        }
    } @catch (NSException *ex) {}
    for (UIView *s in v.subviews) fjProbeAXCollectCandidates(s, depth + 1, out);
}

// 读取手势的 target/action（UIGestureRecognizer 私有 _targets）
static NSString *fjProbeGestureTargetsStr(UIGestureRecognizer *g) {
    @try {
        id targets = [g valueForKey:@"_targets"];
        if ([targets isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            for (id t in (NSArray *)targets) {
                id target = nil;
                SEL action = NULL;
                @try {
                    Ivar ti = class_getInstanceVariable([t class], "_target");
                    if (ti) target = object_getIvar(t, ti);
                    Ivar ai = class_getInstanceVariable([t class], "_action");
                    if (ai) {
                        void *raw = (__bridge void *)object_getIvar(t, ai);
                        action = (SEL)raw;
                    }
                } @catch (NSException *ex) {}
                NSString *ts = target ? NSStringFromClass([target class]) : @"?";
                NSString *as = action ? NSStringFromSelector(action) : @"?";
                [parts addObject:[NSString stringWithFormat:@"%@.%@", ts, as]];
            }
            return [parts componentsJoinedByString:@","];
        }
    } @catch (NSException *ex) {}
    return @"";
}

static void fjProbeCollectGestureViews(UIView *v, NSInteger depth, NSMutableArray<UIView *> *out) {
    if (!v || depth > 20 || out.count >= 12) return;
    NSString *cn = NSStringFromClass(v.class);
    if (([cn containsString:@"CKPView"] || [cn containsString:@"CKFalcon"] || [v isKindOfClass:UIControl.class]) &&
        v.gestureRecognizers.count) {
        [out addObject:v];
    }
    for (UIView *s in v.subviews) fjProbeCollectGestureViews(s, depth + 1, out);
}

static void fjProbeDumpGestures(void) {
    @try {
        NSMutableArray<UIView *> *vs = [NSMutableArray array];
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.hidden || w.alpha <= 0.01) continue;
            fjProbeCollectGestureViews(w.rootViewController.view ?: w, 0, vs);
        }
        NSInteger n = 0;
        for (UIView *v in vs) {
            for (UIGestureRecognizer *g in v.gestureRecognizers) {
                if (n >= 15) return;
                n++;
                fjRecord([NSString stringWithFormat:@"[手势] %@(%.0f,%.0f %.0fx%.0f) %@ tgt=%@",
                          NSStringFromClass(v.class), v.frame.origin.x, v.frame.origin.y,
                          v.frame.size.width, v.frame.size.height,
                          NSStringFromClass(g.class), fjProbeGestureTargetsStr(g)]);
            }
        }
        if (n == 0) fjRecord(@"[手势] 未找到 CKPView/CKFalcon 手势");
    } @catch (NSException *e) {}
}

static void fjProbeDumpIvarList(NSString *clsName) {
    @try {
        Class c = NSClassFromString(clsName);
        if (!c) { fjRecord([NSString stringWithFormat:@"[IVAR] %@ 不存在", clsName]); return; }
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(c, &n);
        NSMutableString *s = [NSMutableString string];
        for (unsigned int i = 0; i < n && i < 45; i++) {
            const char *name = ivs[i] ? ivar_getName(ivs[i]) : NULL;
            if (name) {
                if (s.length) [s appendString:@","];
                [s appendString:[NSString stringWithUTF8String:name]];
            }
        }
        free(ivs);
        if (s.length > 300) s = [[s substringToIndex:300] mutableCopy];
        fjRecord([NSString stringWithFormat:@"[IVAR] %@(%u): %@", clsName, n, s]);
    } @catch (NSException *e) {}
}

static void fjProbeDumpClassNames(void) {
    if (sFJClassNamesDumped) return;
    sFJClassNamesDumped = YES;
    @try {
        int numClasses = objc_getClassList(NULL, 0);
        if (numClasses <= 0) return;
        Class *classes = (Class *)malloc(sizeof(Class) * (size_t)numClasses);
        if (!classes) return;
        numClasses = objc_getClassList(classes, numClasses);
        NSMutableArray<NSString *> *hits = [NSMutableArray array];
        // 【v10.4】资料页是 CK/Falcon 引擎：只看 CK*、*Worklet*、*Falcon* 相关类
        for (int i = 0; i < numClasses && hits.count < 70; i++) {
            NSString *name = NSStringFromClass(classes[i]);
            if (name.length < 4) continue;
            if ([name hasPrefix:@"NS"] || [name hasPrefix:@"UI"] || [name hasPrefix:@"WK"] ||
                [name hasPrefix:@"_"] || [name hasPrefix:@"CF"] || [name hasPrefix:@"PL"]) continue;
            NSString *low = name.lowercaseString;
            if ([name hasPrefix:@"CK"] || [low containsString:@"worklet"] || [low containsString:@"falcon"]) {
                [hits addObject:name];
            }
        }
        free(classes);
        NSArray<NSString *> *sorted = [[NSSet setWithArray:hits].allObjects sortedArrayUsingSelector:@selector(compare:)];
        fjRecord([NSString stringWithFormat:@"[v10.4] CK/Falcon 类名 %lu 个", (unsigned long)sorted.count]);
        for (NSUInteger i = 0; i < sorted.count; i += 4) {
            NSRange r = NSMakeRange(i, MIN(4, sorted.count - i));
            fjRecord([NSString stringWithFormat:@"[v10.4 类名] %@", [[sorted subarrayWithRange:r] componentsJoinedByString:@", "]]);
        }
    } @catch (NSException *e) {}
}

static void fjProbeTryAXActivate(void) {
    if (sFJAXActivated) return;
    @try {
        NSMutableArray *cands = [NSMutableArray array];
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.hidden || w.alpha <= 0.01) continue;
            UIView *root = w.rootViewController.view ?: w;
            fjProbeAXCollectCandidates(root, 0, cands);
        }
        if (!cands.count) return;
        id e = cands.firstObject;
        sFJAXActivated = YES;
        sFJAXTryCount++;
        fjRecord([NSString stringWithFormat:@"[v10.3] 找到无障碍『加好友』: %@", fjProbeAXDesc(e)]);
        BOOL ok = NO;
        @try {
            if ([e respondsToSelector:@selector(accessibilityActivate)]) {
                ok = ((BOOL (*)(id, SEL))objc_msgSend)(e, @selector(accessibilityActivate));
            }
        } @catch (NSException *ex) {}
        fjRecord([NSString stringWithFormat:@"[v10.3] accessibilityActivate=%@ (第%ld次)", ok ? @"YES" : @"NO", (long)sFJAXTryCount]);
        if (!ok && sFJAXTryCount < 5) sFJAXActivated = NO; // 返回 NO 时允许后续 tick 重试，最多 5 次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            fjProbeDumpAX(@"激活后");
            fjProbeDumpGestures();
        });
    } @catch (NSException *e) {}
}

// 【v10.2-probe】资料页控件树：每行一个控件（短），用于定位资料页的“加好友”按钮到底是什么
static NSInteger sFJProbeHierBudget = 0;
static void fjProbeDumpHier(UIView *v, NSInteger depth, NSInteger *idx) {
    if (!v || sFJProbeHierBudget <= 0 || depth > 12) return;
    if (v.tag == FJButtonTag || v.tag == 942206 || v.tag == 942208) return;
    if (v.hidden || v.alpha <= 0.01) return;
    sFJProbeHierBudget--;
    (*idx)++;
    NSMutableString *s = [NSMutableString stringWithFormat:@"[%@ %ld] d=%ld %@(%.0f,%.0f,%.0fx%.0f)",
                          sFJHierPrefix, (long)*idx, (long)depth, NSStringFromClass(v.class),
                          v.frame.origin.x, v.frame.origin.y, v.frame.size.width, v.frame.size.height];
    if ([v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length) {
        NSString *t = ((UILabel *)v).text; t = [t stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        [s appendFormat:@" t=%@", [t substringToIndex:MIN(t.length, 24)]];
    } else if ([v isKindOfClass:UIButton.class]) {
        NSString *t = [((UIButton *)v) titleForState:UIControlStateNormal];
        if (t.length) [s appendFormat:@" t=%@", [t substringToIndex:MIN(t.length, 24)]];
        [s appendString:@" BTN"];
    }
    if (v.accessibilityLabel.length) [s appendFormat:@" a=%@", [v.accessibilityLabel substringToIndex:MIN(v.accessibilityLabel.length, 16)]];
    if (v.accessibilityIdentifier.length) [s appendFormat:@" id=%@", [v.accessibilityIdentifier substringToIndex:MIN(v.accessibilityIdentifier.length, 16)]];
    if ([v isKindOfClass:UIControl.class]) [s appendString:@" CTL"];
    if (!v.isUserInteractionEnabled) [s appendString:@" noUI"];
    if (v.gestureRecognizers.count) [s appendFormat:@" gr=%lu", (unsigned long)v.gestureRecognizers.count];
    if (v.tag) [s appendFormat:@" tag=%ld", (long)v.tag];
    fjRecord(s);
    for (UIView *sub in v.subviews) fjProbeDumpHier(sub, depth + 1, idx);
}
static BOOL sFJHierDumped = NO;
static NSString *sFJHierDumpedVC = nil;

static void fjProbeDumpHierOnce(NSString *prefix, NSInteger budget) {
    @try {
        UIWindow *w = fjKeyWindow();
        if (!w) return;
        NSString *old = sFJHierPrefix;
        sFJHierPrefix = prefix ?: @"控件树";
        sFJProbeHierBudget = budget;
        NSInteger idx = 0;
        fjRecord([NSString stringWithFormat:@"[v10.4] 开始 dump %@ (budget=%ld)", sFJHierPrefix, (long)budget]);
        fjProbeDumpHier(w.rootViewController.view ?: w, 0, &idx);
        fjRecord([NSString stringWithFormat:@"[v10.4] %@ dump 完成 共%ld个节点", sFJHierPrefix, (long)idx]);
        sFJHierPrefix = old;
    } @catch (NSException *e) {}
}

static void fjProbeCollectWebViews(UIView *view, NSMutableArray *out) {
    if (!view || out.count >= 6) return;
    Class wk = NSClassFromString(@"WKWebView");
    if (wk && [view isKindOfClass:wk]) { [out addObject:view]; return; }
    for (UIView *s in view.subviews) fjProbeCollectWebViews(s, out);
}

static void fjProbeCollectNativeBtns(UIView *view, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!view || depth > 30 || out.count >= 25) return;
    if (view.tag == FJButtonTag || view.tag == 942206) return;
    if (view.hidden || view.alpha <= 0.01) return;
    NSString *txt = nil;
    if ([view isKindOfClass:UILabel.class]) txt = ((UILabel *)view).text;
    else if ([view isKindOfClass:UIButton.class]) txt = [((UIButton *)view) titleForState:UIControlStateNormal];
    NSString *al = view.accessibilityLabel;
    NSString *comb = [NSString stringWithFormat:@"%@ %@", txt ?: @"", al ?: @""];
    if (comb.length > 1 && ([comb rangeOfString:@"好友"].location != NSNotFound ||
                            [comb rangeOfString:@"申请"].location != NSNotFound ||
                            [comb rangeOfString:@"关注"].location != NSNotFound ||
                            [comb rangeOfString:@"添加"].location != NSNotFound ||
                            [comb rangeOfString:@"加为"].location != NSNotFound)) {
        if (txt.length || al.length) {
            [out addObject:[NSString stringWithFormat:@"%@(%@) frame=(%.0f,%.0f,%.0fx%.0f) txt=%@ al=%@",
                            NSStringFromClass(view.class), view.isUserInteractionEnabled ? @"可点" : @"不可点",
                            view.frame.origin.x, view.frame.origin.y, view.frame.size.width, view.frame.size.height,
                            txt.length > 20 ? [txt substringToIndex:20] : (txt ?: @""),
                            al.length > 20 ? [al substringToIndex:20] : (al ?: @"")]];
        }
    }
    for (UIView *s in view.subviews) fjProbeCollectNativeBtns(s, depth + 1, out);
}

static NSString *fjProbeDOMJS(void) {
    return @"(function(){try{"
    @"var out={url:(location.href||'').slice(0,220),title:document.title||'',btns:[]};"
    @"var all=document.querySelectorAll('*');"
    @"for(var i=0;i<all.length;i++){var e=all[i];"
    @"var t=(e.innerText||e.textContent||'').replace(/\\s+/g,' ').trim();"
    @"if(!t||t.length>20)continue;"
    @"if(!(t.indexOf('加好友')>=0||t.indexOf('加为好友')>=0||t.indexOf('添加好友')>=0||t.indexOf('申请')>=0||t.indexOf('关注')>=0))continue;"
    @"var r=e.getBoundingClientRect();if(r.width<=0||r.height<=0)continue;"
    @"out.btns.push({tag:e.tagName,cls:(typeof e.className==='string'?e.className:'').slice(0,80),"
    @"txt:t,al:(e.getAttribute&&e.getAttribute('aria-label'))||'',"
    @"x:Math.round(r.left+r.width/2),y:Math.round(r.top+r.height/2)});"
    @"if(out.btns.length>=8)break;}"
    @"return JSON.stringify(out);}catch(e){return 'ERR:'+e.message;}})()";
}

static void fjProbeSnapshotProfile(void) {
    @try {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        // 1. 窗口 + 顶层 VC
        NSArray *wins = UIApplication.sharedApplication.windows;
        NSMutableArray *webviews = [NSMutableArray array];
        for (UIWindow *w in wins) {
            if (!w.hidden) {
                [lines addObject:[NSString stringWithFormat:@"VC=%@", fjTopVCName(w)]];
                if (w.rootViewController && w.rootViewController.view) {
                    fjProbeCollectWebViews(w.rootViewController.view, webviews);
                } else {
                    fjProbeCollectWebViews(w, webviews);
                }
            }
        }
        // 2. 原生控件（文字含 好友/申请/关注/添加）
        NSMutableArray<NSString *> *nbtns = [NSMutableArray array];
        for (UIWindow *w in wins) {
            if (!w.hidden) fjProbeCollectNativeBtns(w, 0, nbtns);
        }
        if (nbtns.count) [lines addObject:[@"原生按钮: " stringByAppendingString:[nbtns componentsJoinedByString:@" | "]]];
        else [lines addObject:@"原生按钮: 无"];
        // 2.5 【v10.2】遇到新的内容页 VC(非 NXDefaultViewController/键盘窗) 就 dump 一次控件树
        for (UIWindow *w in wins) {
            if (w.hidden) continue;
            NSString *vcn = fjTopVCName(w);
            if (!vcn.length || [vcn containsString:@"EditingOverlay"] || [vcn containsString:@"TextEffects"]) continue;
            if ([vcn isEqualToString:@"NXDefaultViewController"]) continue;
            if (!sFJHierDumped || ![vcn isEqualToString:sFJHierDumpedVC]) {
                sFJHierDumped = YES;
                sFJHierDumpedVC = [vcn copy];
                fjRecord([NSString stringWithFormat:@"[v10.4] 开始 dump 控件树 VC=%@", vcn]);
                sFJProbeHierBudget = 130;
                NSInteger idx = 0;
                UIView *root = w.rootViewController.view ?: w;
                fjProbeDumpHier(root, 0, &idx);
                fjRecord([NSString stringWithFormat:@"[v10.4] 控件树 dump 完成 共%ld个节点", (long)idx]);
                if (!sFJGestureDumped) {
                    sFJGestureDumped = YES;
                    fjProbeDumpGestures();
                }
                // 【v10.4】资料页 Falcon 引擎：dump CKPView 事件 ivar + 方法名，并安排自动调用原生手势 handler
                if ([vcn containsString:@"B2H"] || fjProfilePageVisible()) {
                    fjProbeDumpCKPInteresting(@"进入资料页");
                    fjProbeDumpMethods(@"CKPView", @[@"tap", @"click", @"event", @"action", @"handler", @"gesture", @"dispatch", @"invoke", @"rpc"], 30);
                    fjProbeDumpMethods(@"CKFalconPageView", @[@"event", @"gesture", @"tap", @"click", @"js", @"eval", @"engine", @"handler", @"rpc"], 30);
                    if (!sFJAutoTapScheduled) {
                        sFJAutoTapScheduled = YES;
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            if (!sFJProfileProbeOn) return;
                            fjProbeAutoTapProfileBar();
                        });
                    }
                }
            }
        }
        // 3. 每个 webview 的好友按钮 DOM
        for (NSUInteger i = 0; i < webviews.count; i++) {
            id wv = webviews[i];
            NSString *u = @"";
            @try {
                id uobj = [wv valueForKey:@"URL"];
                if ([uobj isKindOfClass:NSURL.class]) u = ((NSURL *)uobj).absoluteString ?: @"";
                else if ([uobj isKindOfClass:NSString.class]) u = (NSString *)uobj;
            } @catch (NSException *e) {}
            [lines addObject:[NSString stringWithFormat:@"wv%lu url=%@", (unsigned long)i, [u substringToIndex:MIN(u.length, 100)]]];
            SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
            if ([wv respondsToSelector:evaluate]) {
                ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(wv, evaluate, fjProbeDOMJS(), ^(id result, NSError *error) {
                    @try {
                        if (error) return;
                        NSString *s = [result isKindOfClass:NSString.class] ? (NSString *)result : fjStringify(result);
                        fjRecord([NSString stringWithFormat:@"[资料页DOM] wv%lu %@", (unsigned long)i, s.length > 280 ? [s substringToIndex:280] : s]);
                    } @catch (NSException *e) {}
                });
            }
        }
        NSString *snap = [lines componentsJoinedByString:@" | "];
        if (!sFJProfileLastSnap || ![snap isEqualToString:sFJProfileLastSnap]) {
            sFJProfileLastSnap = [snap copy];
            fjRecord([NSString stringWithFormat:@"[快照#%ld] %@", (long)sFJProfileProbeTicks, snap.length > 280 ? [snap substringToIndex:280] : snap]);
        }
    } @catch (NSException *e) {
        fjRecord([NSString stringWithFormat:@"[资料页快照] 异常: %@", e.reason]);
    }
}

static void fjHookedOneTapGesture(id self, SEL _cmd, id gesture) {
    @try {
        NSString *gcn = gesture ? NSStringFromClass([gesture class]) : @"nil";
        CGPoint gp = CGPointZero;
        if (gesture && [gesture respondsToSelector:@selector(locationInView:)]) {
            gp = ((CGPoint (*)(id, SEL, id))objc_msgSend)(gesture, @selector(locationInView:), nil);
        }
        UIView *v = [self isKindOfClass:UIView.class] ? (UIView *)self : nil;
        fjRecord([NSString stringWithFormat:@"[v10.4] oneTapGesture 触发 v=%@(%.0f,%.0f %.0fx%.0f) g=%@ pt=(%.0f,%.0f)",
                  NSStringFromClass([self class]), v ? v.frame.origin.x : 0, v ? v.frame.origin.y : 0,
                  v ? v.frame.size.width : 0, v ? v.frame.size.height : 0, gcn, gp.x, gp.y]);
    } @catch (NSException *e) {}
    if (sFJOrigOneTap) ((void (*)(id, SEL, id))sFJOrigOneTap)(self, _cmd, gesture);
}

static void fjProbeStartProfileProbe(NSString *reason) {
    if (sFJProfileProbeOn) return;
    sFJProfileProbeOn = YES;
    sFJProfileProbeTicks = 0;
    sFJProfileLastSnap = nil;
    sFJHierDumped = NO;
    sFJHierDumpedVC = nil;
    sFJAXActivated = NO;
    sFJAXTryCount = 0;
    sFJAXAfterTapDumped = NO;
    sFJGestureDumped = NO;
    sFJAutoTapScheduled = NO;
    sFJAutoTapDone = NO;
    sFJAutoTapBar = nil;
    fjRecord([NSString stringWithFormat:@"[v10.4-probe] 检测到资料页(%@)，开始取证+自动触发原生手势", reason ?: @"?"]);
    // 确保 hook 到 CKPView.oneTapGesture:
    Class ckpCls = NSClassFromString(@"CKPView");
    if (ckpCls && !sFJOrigOneTap) {
        fjHook(ckpCls, NSSelectorFromString(@"oneTapGesture:"), (IMP)fjHookedOneTapGesture, &sFJOrigOneTap);
    }
    // 【v10.4】CK/Falcon 类名 + Falcon 页面类 ivar
    fjProbeDumpClassNames();
    fjProbeDumpIvarList(@"CKFalconPageView");
    fjProbeDumpIvarList(@"CKPView");
    if (sFJProfileTimer) { dispatch_source_cancel(sFJProfileTimer); sFJProfileTimer = nil; }
    sFJProfileTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sFJProfileTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                              (uint64_t)(1.2 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sFJProfileTimer, ^{
        sFJProfileProbeTicks++;
        if (sFJProfileProbeTicks > 18) {
            if (sFJProfileTimer) { dispatch_source_cancel(sFJProfileTimer); sFJProfileTimer = nil; }
            fjRecord(@"[v10.4-probe] 资料页快照结束（18次）");
            return;
        }
        fjProbeSnapshotProfile();
    });
    dispatch_resume(sFJProfileTimer);
}

// 被动监听用户点击（只记录，不拦截）：点中哪个控件、屏幕坐标
static void fjHookedSendEvent(id self, SEL _cmd, UIEvent *ev) {
    @try {
        if (sFJProfileProbeOn && ev && ev.type == UIEventTypeTouches && sFJProbeTapLogCount < 40) {
            NSSet *ts = [ev allTouches];
            for (UITouch *t in ts) {
                if (t.phase == UITouchPhaseEnded) {
                    CGPoint pt = [t locationInView:nil];
                    UIView *v = t.view;
                    if (!v && [self isKindOfClass:UIWindow.class]) {
                        // Ended 阶段 t.view 可能已清空：用 hitTest 补一次
                        @try { v = [(UIWindow *)self hitTest:[t locationInView:(UIWindow *)self] withEvent:ev]; } @catch (NSException *e) {}
                    }
                    NSString *chain = fjProbeShortChain(v);
                    sFJProbeTapLogCount++;
                    fjRecord([NSString stringWithFormat:@"[点击定位] (%.0f,%.0f) %@",
                              pt.x, pt.y, v ? chain : @"view=nil"]);
                    // 【v10.3】点击资料页按钮后 0.8s dump 一次无障碍树，观察是否弹出验证/提示
                    if (!sFJAXAfterTapDumped) {
                        sFJAXAfterTapDumped = YES;
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            fjProbeDumpAX(@"点击后");
                        });
                    }
                }
            }
        }
    } @catch (NSException *e) {}
    if (sFJOrigSendEvent) ((void (*)(id, SEL, UIEvent *))sFJOrigSendEvent)(self, _cmd, ev);
}

// 【v10.0-probe】H5 网络层抓包：hook XHR / fetch / AlipayJSBridge.call，把请求压到 window.__fjNetLogs。
// 只记录、不改变行为（原函数照常调用）。
static void fjProbeInstallNetHook(id bridge) {
    id webview = fjWebViewForBridge(bridge);
    if (!webview) return;
    NSString *js =
    @"(function(){try{"
    @"if(window.__fjNetHook)return 'already';"
    @"window.__fjNetHook=true;window.__fjNetLogs=[];"
    @"var push=function(o){try{o.t=Date.now();window.__fjNetLogs.push(o);if(window.__fjNetLogs.length>80)window.__fjNetLogs.shift();}catch(e){}};"
    @"var XO=XMLHttpRequest.prototype.open,XS=XMLHttpRequest.prototype.send;"
    @"XMLHttpRequest.prototype.open=function(m,u){this.__fjM=m;this.__fjU=(''+u);return XO.apply(this,arguments);};"
    @"XMLHttpRequest.prototype.send=function(b){try{push({k:'xhr',m:this.__fjM||'',u:(this.__fjU||'').slice(0,300),b:(''+(b||'')).slice(0,500)});}catch(e){};return XS.apply(this,arguments);};"
    @"if(window.fetch){var F=window.fetch;window.fetch=function(u,o){try{push({k:'fetch',m:(o&&o.method)||'GET',u:(''+(typeof u==='string'?u:((u&&u.url)||''))).slice(0,300),b:(''+(o&&o.body)||'').slice(0,500)});}catch(e){};return F.apply(this,arguments);};}"
    @"if(window.AlipayJSBridge&&window.AlipayJSBridge.call){var C=window.AlipayJSBridge.call;window.AlipayJSBridge.call=function(n,p){try{push({k:'bridge',n:(''+(n||'')).slice(0,60),p:(JSON.stringify(p||{})||'').slice(0,500)});}catch(e){};return C.apply(this,arguments);};}"
    @"return 'installed';}catch(e){return 'ERR:'+e.message;}})()";
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, nil);
}

static NSInteger sFJLastHookInstallAt = 0;
static dispatch_source_t sFJNetLogTimer = nil;
// 【v10.0-probe】轮询读取 H5 抓到的请求并写入日志（读取后清空，避免重复）
static void fjStartNetLogTimer(void) {
    if (sFJNetLogTimer) return;
    sFJNetLogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sFJNetLogTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                              (uint64_t)(1.2 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sFJNetLogTimer, ^{
        // 【v10.4】轮询识别资料页：不依赖 pushWindow 消息/URL 变化，窗口里出现 CKFalconPageView 才启动
        if (!sFJProfileProbeOn && fjProfilePageVisible()) {
            fjProbeStartProfileProbe(@"轮询检测到CKFalcon资料页");
        }
        id webview = fjWebViewForBridge(sFJCurrentBridge);
        if (!webview) return;
        NSString *js = @"(function(){try{var a=window.__fjNetLogs||[];if(!a.length)return '';window.__fjNetLogs=[];return JSON.stringify(a);}catch(e){return '';}})()";
        SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
        ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, ^(id result, NSError *error) {
            @try {
                if (error) return;
                NSString *s = [result isKindOfClass:NSString.class] ? (NSString *)result : @"";
                if (s.length < 3) return;
                NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
                id arr = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                if (![arr isKindOfClass:NSArray.class]) return;
                for (id it in (NSArray *)arr) {
                    if (![it isKindOfClass:NSDictionary.class]) continue;
                    NSDictionary *o = (NSDictionary *)it;
                    NSString *k = [o objectForKey:@"k"] ?: @"?";
                    fjRecord([NSString stringWithFormat:@"[抓包][H5] k=%@ %@", k, fjStringify(o)]);
                }
            } @catch (NSException *e) {}
        });
    });
    dispatch_resume(sFJNetLogTimer);
}

// 【v10.6】清掉上一次资料页探针的残留状态。
// 之前新扫码时没清 sFJProfileProbeOn，森林页阶段1第1秒就会误判“已进入资料页”，直接停掉自动点『加好友』。
static void fjResetProfileProbeState(void) {
    if (sFJProfileTimer) { dispatch_source_cancel(sFJProfileTimer); sFJProfileTimer = nil; }
    fjStopPostTapWatch();
    sFJPostTapSawDialog = NO;
    sFJPostTapTicks = 0;
    sFJPostTapDialogGoneTicks = 0;
    sFJProfileProbeOn = NO;
    sFJProfileProbeTicks = 0;
    sFJProfileLastSnap = nil;
    sFJHierDumped = NO;
    sFJHierDumpedVC = nil;
    sFJAXActivated = NO;
    sFJAXTryCount = 0;
    sFJAXAfterTapDumped = NO;
    sFJGestureDumped = NO;
    sFJAutoTapScheduled = NO;
    sFJAutoTapDone = NO;
    sFJAutoTapBar = nil;
    sFJProbeTapLogCount = 0;
}

// 【v10.5】恢复「蚂蚁森林页面的跳转」：进入好友森林 H5 后，自动点页面上的『加好友』按钮，
// 由支付宝自己的 H5 逻辑 pushWindow 跳到对方资料页（原生资料页的加好友仍由 v10.4 的 oneTapGesture 完成）。
static dispatch_source_t sFJStage1Timer = nil;
static NSInteger sFJStage1Ticks = 0;
static NSInteger sFJStage1Clicks = 0;

static void fjStopStage1Timer(void) {
    if (sFJStage1Timer) { dispatch_source_cancel(sFJStage1Timer); sFJStage1Timer = nil; }
}

// 【v10.9】彻底清理一次扫码会话的所有一次性状态。
// 用户反馈“第一次加成功，第二次扫码就不再加了”：资料页探针 sFJProfileProbeOn 等标志在成功后会残留，
// 第二次进入资料页时 fjProbeStartProfileProbe 直接 return，自动点按/收尾跳转都不会再跑。
// 成功跳转后、换新目标、新分享码落地时都会调用本函数，保证每次扫码从干净状态开始。
static void fjCleanupSessionState(BOOL clearTarget) {
    fjStopStage1Timer();
    fjResetProfileProbeState();   // 停资料页定时器/收尾监控，清 AX/自动点按/点击计数
    fjStopAddTimer();
    sFJProbeShareId = nil;
    sFJProbeClickHookInstalled = NO;
    sFJProbeHitCount = 0;
    if (sFJProbeOps) [sFJProbeOps removeAllObjects];
    sFJAutoJumpedFor = nil;
    sFJFriendFound = NO;
    sFJAutoAddDoneFor = nil;
    sFJNativeAddDoneFor = nil;
    sFJStage1At = 0;
    sFJRealTapCount = 0;
    sFJPopProfileRetried = NO;
    sFJLastHookInstallAt = 0;   // 允许新页面立即重装 H5 抓包 hook
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; }
    if (clearTarget) {
        sFJFinishedUid = [sFJPendingUserId copy];
        sFJFinishedShareId = [sFJPendingShareId copy];
        sFJPendingUserId = nil;
        sFJPendingShareId = nil;
        sFJPendingHomeURL = nil;
        sFJPendingAt = 0;
        sFJTargetLocked = NO;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ fjRefreshButtonLook(); });
}

// 【v10.9】成功跳进对方森林后延迟清理本次会话（等资料页退出后再清，避免定时器又把资料页识别成进行中）
static void fjSchedulePostSuccessCleanup(NSString *uid) {
    if (!uid.length) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![uid isEqualToString:sFJPendingUserId]) return;
        if (fjProfilePageVisible()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (![uid isEqualToString:sFJPendingUserId]) return;
                fjRecord([NSString stringWithFormat:@"[v10.9] 本次加好友流程完成，已清除会话缓存 userId=%@", uid]);
                fjCleanupSessionState(YES);
            });
            return;
        }
        fjRecord([NSString stringWithFormat:@"[v10.9] 本次加好友流程完成，已清除会话缓存 userId=%@", uid]);
        fjCleanupSessionState(YES);
    });
}

static NSString *fjStage1ClickJS(void) {
    return @"(function(){try{"
    @"if(window.__fjStage1At&&Date.now()-window.__fjStage1At<5000)return 'WAIT';"
    @"function vis(e){var r=e.getBoundingClientRect();return r.width>0&&r.height>0;}"
    @"var b=document.querySelector('[class*=\"addFriendAction\"]');"
    @"if(!b)b=document.querySelector('[role=\"button\"][aria-label=\"加好友\"]');"
    @"if(!b)b=document.querySelector('[aria-label=\"加好友\"]');"
    @"if(!b){var all=document.querySelectorAll('button,[role=button],div,span,a');"
    @"for(var i=0;i<all.length;i++){var e=all[i];if(!vis(e))continue;"
    @"var t=(e.textContent||'').trim();"
    @"if(t==='加好友'||t==='加为好友'||t==='添加好友'||"
    @"(e.getAttribute&&((e.getAttribute('aria-label')||'').indexOf('加好友')>=0))){b=e;break;}}}"
    @"if(!b)return 'NOTFOUND'; if(!vis(b))return 'INVISIBLE';"
    @"var r=b.getBoundingClientRect();var x=r.left+r.width/2,y=r.top+r.height/2;"
    @"window.__fjStage1At=Date.now();"
    @"function mE(t){try{return new MouseEvent(t,{bubbles:true,cancelable:true,view:window,clientX:x,clientY:y});}catch(e){return null;}}"
    @"function mT(t){try{var T=window.Touch,TE=window.TouchEvent;if(!T||!TE)return null;"
    @"var tt=new T({identifier:1,target:b,clientX:x,clientY:y,pageX:x,pageY:y,screenX:x,screenY:y});"
    @"var o={touches:[tt],targetTouches:[tt],changedTouches:[tt],bubbles:true,cancelable:true};"
    @"if(t==='touchend'){o.touches=[];o.targetTouches=[];}"
    @"return new TE(t,o);}catch(e){return null;}}"
    @"function fire(t){var e=mT(t);if(!e)e=mE(t);if(e)try{b.dispatchEvent(e);}catch(er){}}"
    @"fire('touchstart');fire('mousedown');fire('touchend');fire('mouseup');fire('click');"
    @"try{if(typeof b.click==='function')b.click();}catch(e){}"
    @"return 'TAPPED';}catch(e){return 'ERR:'+e.message;}})()";
}

static void fjRestartStage1AutoJump(id bridge) {
    fjStopStage1Timer();
    fjResetProfileProbeState();   // 【v10.6】新会话先清掉旧资料页探针，避免误判“已进入资料页”
    sFJStage1Ticks = 0;
    sFJStage1Clicks = 0;
    id capturedBridge = bridge;
    sFJStage1Timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sFJStage1Timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                              (uint64_t)(1.2 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sFJStage1Timer, ^{
        sFJStage1Ticks++;
        if (sFJStage1Ticks > 14) {
            fjStopStage1Timer();
            if (!sFJProfileProbeOn && !fjProfilePageVisible()) fjRecord(@"[v10.5] 森林页自动跳转等待超时（可手动点加好友）");
            return;
        }
        if (sFJProfileProbeOn || fjProfilePageVisible()) {
            fjRecord([NSString stringWithFormat:@"[v10.7] ✅ 已自动进入资料页（森林页跳转成功，第%.0fs）", sFJStage1Ticks * 1.2]);
            fjStopStage1Timer();
            return;
        }
        if (sFJStage1Clicks >= 3) return; // 已点 3 次，只等页面跳转
        id webview = fjWebViewForBridge(sFJCurrentBridge ?: capturedBridge);
        if (!webview) return;
        SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
        ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, fjStage1ClickJS(), ^(id result, NSError *error) {
            @try {
                if (error) return;
                NSString *s = [result isKindOfClass:NSString.class] ? (NSString *)result : @"";
                if ([s hasPrefix:@"TAPPED"]) {
                    sFJStage1Clicks++;
                    fjRecord([NSString stringWithFormat:@"[v10.5] ✅ 已自动点森林页『加好友』(第%ld次)，正在跳转资料页", (long)sFJStage1Clicks]);
                } else if (s.length) {
                    if (sFJStage1Ticks <= 2 || sFJStage1Ticks % 5 == 0)
                        fjRecord([NSString stringWithFormat:@"[v10.6] 森林页自动跳转状态: %@", s]);
                }
            } @catch (NSException *e) {}
        });
    });
    dispatch_resume(sFJStage1Timer);
}

// 新分享码会话开始探测：延迟安装 click/net hook + 抓 DOM，并在几个时间点读点击记录
static void fjProbeBegin(id bridge, NSString *shareId) {
    if (!bridge || !shareId.length) return;
    if ([shareId isEqualToString:sFJProbeShareId]) return; // 同一次扫码只探测一次
    sFJProbeShareId = shareId;
    sFJAutoJumpedFor = nil;   // 【v10.9】新会话允许再次自动跳对方森林
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; }
    if (!sFJProbeOps) sFJProbeOps = [NSMutableSet set];
    [sFJProbeOps removeAllObjects];
    sFJProbeHitCount = 0;
    fjRecord(@"[v10.6] 已锁定对方：将自动点森林页『加好友』跳资料页 → 自动点资料页『加好友』（也可手动点）");
    __weak id weakBridge = bridge;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        fjProbeInstallClickHook(weakBridge);
        fjProbeInstallNetHook(weakBridge);
    });
    // 多点几次读取，覆盖用户点加好友的时刻
    for (int i = 1; i <= 6; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            fjProbeReadClicks(weakBridge);
        });
    }
    // 【v10.5】恢复森林页自动跳转（自动点 H5『加好友』→ 资料页）
    if (fjAutoAddEnabled()) fjRestartStage1AutoJump(bridge);
}

#pragma mark - 【v8.1】自动加好友持续轮询定时器
static void fjStopAddTimer(void) {
    if (sFJAddTimer) {
        dispatch_source_cancel(sFJAddTimer);
        sFJAddTimer = nil;
    }
    sFJAddTick = 0;
}

static void fjStartAddTimer(NSString *uid) {
    // 【v10.0-probe】抓包版：禁止自动点击/触摸注入，只做被动抓包；用户手动点『加好友』。
    return;
    fjStopAddTimer();
    if (!uid.length || !fjAutoAddEnabled()) return;
    sFJAddTargetUid = [uid copy];
    // 【v8.4 修复】v8.3 这里判断「阶段1点过就不启动」，导致阶段1成功后只要有人再调一次
    // fjStartAddTimer（跳转/重新锁定等），定时器就被停掉且不再重启，阶段2永远不跑。
    // 现在只有「阶段1+阶段2都完成」才不启动。
    if ([uid isEqualToString:sFJAutoAddDoneFor] && [uid isEqualToString:sFJNativeAddDoneFor]) return;
    fjRecord([NSString stringWithFormat:@"[v10.2-probe] 轮询启动：阶段1=%@ 阶段2=%@",
              [uid isEqualToString:sFJAutoAddDoneFor] ? @"已点" : @"待点",
              [uid isEqualToString:sFJNativeAddDoneFor] ? @"已点" : @"待点"]);
    sFJAddTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sFJAddTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.2 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
    __weak id weakBridge = sFJCurrentBridge;
    dispatch_source_set_event_handler(sFJAddTimer, ^{
        // 每次都用最新的 bridge（跳转后 bridge 可能换），避免注入到旧 webview
        id bridge = sFJCurrentBridge ?: weakBridge;
        // 【阶段1】森林页 H5「加好友」按钮（点完会跳到支付宝好友资料页）
        if (![sFJAddTargetUid isEqualToString:sFJAutoAddDoneFor]) {
            fjAutoAddFriend(bridge);
        }
        // 【v9.0】唯一成功信号 = 回包确认已是好友(isMyFriend=1)。阶段1「进资料页」绝不算成功！
        if (sFJFriendFound && sFJPendingUserId.length && [sFJAddTargetUid isEqualToString:sFJPendingUserId]) {
            fjRecord(@"[自动加] 🎉 已确认成为好友，停止轮询");
            fjStopAddTimer();
            return;
        }
        // 【阶段2 v9.0】阶段1点了森林页按钮(已进资料页)后，立即每轮点资料页『加好友』按钮。
        // 原生按钮 + H5 两条路都试，直到成为好友。不再等 tick>=12。
        BOOL stage1Done = [sFJAddTargetUid length] && [sFJAddTargetUid isEqualToString:sFJAutoAddDoneFor];
        if (stage1Done) {
            // 【v9.0】核心：合成事件被风控忽略，改用原生真实触摸(isTrusted=true)。
            // 每2轮注入一次真实触摸，总上限15次，直到回包确认 isMyFriend。
            // 【v9.3】每轮都试真实触摸（上限提高到30），不再夹杂合成点击——
            // 合成事件 isTrusted=false 会制造假 touchend 干扰探针和页面，v9.3 阶段2只走真实触摸。
            if (sFJRealTapCount < 30) {
                sFJRealTapCount++;
                fjRealTapAddFriend(fjWebViewForBridge(bridge));
            }
        }
        sFJAddTick++;
        BOOL done = NO;  // 只有 sFJFriendFound 才算完成（见上）
        if (done || sFJAddTick >= FJAddMaxTicks) {
            if (!done && sFJAddTick >= FJAddMaxTicks) {
                fjRecord([NSString stringWithFormat:@"[自动加] ⏱ 轮询超时（阶段1H5=%@ 阶段2原生=%@）",
                          [sFJAddTargetUid isEqualToString:sFJAutoAddDoneFor] ? @"已点" : @"未点",
                          [sFJAddTargetUid isEqualToString:sFJNativeAddDoneFor] ? @"已点" : @"未点"]);
            }
            fjStopAddTimer();
        }
    });
    dispatch_resume(sFJAddTimer);
}

#pragma mark - 【v8.0】自动加好友：模拟点击对方森林的"加好友"按钮
// 依据 v7.0 抓到的真实 DOM：
//   <div class="addFriendAction___S96sp" role="button" aria-label="加好友" __uepelementid="2"></div>
// 该按钮文字在 aria-label 里、正文为空，故用 aria-label / class 前缀定位，多策略兜底。
static BOOL fjAutoAddFriend(id bridge) {
    if (!fjAutoAddEnabled()) return NO;
    NSString *uid = sFJPendingUserId ?: @"";
    if (!uid.length) return NO;
    if ([uid isEqualToString:sFJAutoAddDoneFor]) return YES; // 已确认成功
    id webview = fjWebViewForBridge(bridge ?: sFJCurrentBridge);
    if (!webview) return NO;
    // 【v8.7】合成 MouseEvent(isTrusted=false) 被支付宝 UE 元素(__uepelementid)忽略。
    // 改发 touchstart/touchend+mouse 全序列；点击后 setTimeout 检查按钮是否消失作为成功判据。
    NSString *js =
    @"(function(){try{"
    @"if(window.__fjAutoAddClicked)return 'ALREADY';"
    @"function vis(e){var r=e.getBoundingClientRect();return r.width>0&&r.height>0;}"
    @"var b=null;"
    @"b=document.querySelector('[class*=\"addFriendAction\"]');"
    @"if(!b)b=document.querySelector('[role=\"button\"][aria-label=\"加好友\"]');"
    @"if(!b)b=document.querySelector('[aria-label=\"加好友\"]');"
    @"if(!b){var all=document.querySelectorAll('button,[role=button],div,span,a');"
    @"for(var i=0;i<all.length;i++){var e=all[i];if(!vis(e))continue;"
    @"var t=(e.textContent||'').trim();"
    @"if(t==='加好友'||t==='加为好友'||t==='添加好友'||"
    @"(e.getAttribute&&((e.getAttribute('aria-label')||'').indexOf('加好友')>=0))){b=e;break;}}}"
    @"if(!b)return 'NOTFOUND';"
    @"if(!vis(b))return 'INVISIBLE';"
    @"window.__fjAutoAddClicked=true;"
    @"var r=b.getBoundingClientRect();var x=r.left+r.width/2,y=r.top+r.height/2;"
    @"function mE(t){try{return new MouseEvent(t,{bubbles:true,cancelable:true,view:window,clientX:x,clientY:y});}catch(e){return null;}}"
    @"function mT(t){try{var T=window.Touch,TE=window.TouchEvent;if(!T||!TE)return null;"
    @"var tt=new T({identifier:1,target:b,clientX:x,clientY:y,pageX:x,pageY:y,screenX:x,screenY:y});"
    @"var o={touches:[tt],targetTouches:[tt],changedTouches:[tt],bubbles:true,cancelable:true};"
    @"if(t==='touchend'){o.touches=[];o.targetTouches=[];}"
    @"return new TE(t,o);}catch(e){return null;}}"
    @"function fire(t){var e=mT(t);if(!e)e=mE(t);if(e)try{b.dispatchEvent(e);}catch(er){}}"
    @"fire('touchstart');fire('mousedown');fire('touchend');fire('mouseup');fire('click');"
    @"try{if(typeof b.click==='function')b.click();}catch(e){}"
    @"window.__fjAddResult='PENDING';"
    @"setTimeout(function(){try{"
    @"var still=document.querySelector('[class*=\"addFriendAction\"]');"
    @"var body=document.body?document.body.innerText:'';"
    @"var ok=(!still)||body.indexOf('已添加')>=0||body.indexOf('TA的森林')>=0||body.indexOf('发消息')>=0;"
    @"window.__fjAddResult=ok?'SUCCESS':'FAIL';}catch(e){window.__fjAddResult='ERR';}},1200);"
    @"return 'TAPPED tag='+b.tagName+' cls='+(typeof b.className==='string'?b.className:'').slice(0,40);"
    @"}catch(e){return 'ERR:'+e.message;}})()";
    NSString *vjs =
    @"(function(){try{"
    @"var r=window.__fjAddResult||'NONE';"
    @"var ck=window.__fjClicks||[];var real=false;"
    @"for(var i=0;i<ck.length;i++){var c=ck[i];"
    @"if(c.cls&&c.cls.indexOf('addFriendAction')>=0){real=true;break;}}"
    @"if(r==='FAIL'||r==='ERR'||r==='NONE')window.__fjAutoAddClicked=false;"
    @"return r+'|'+(real?'REALHIT':'NOHIT');"
    @"}catch(e){return 'ERR';}})()";
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    __block BOOL didClick = NO;
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, ^(id result, NSError *error) {
        @try {
            NSString *s = [result isKindOfClass:NSString.class] ? (NSString *)result : fjStringify(result);
            if (error) { fjRecord([NSString stringWithFormat:@"[自动加] JS错误: %@", error.localizedDescription]); return; }
            if ([s hasPrefix:@"TAPPED"]) {
                didClick = YES;
                // v9.0: 点到森林页按钮 = 已进入资料页,绝不等于加好友成功。只标记阶段1完成。
                if (![uid isEqualToString:sFJAutoAddDoneFor]) {
                    sFJAutoAddDoneFor = [uid copy];
                    sFJStage1At = [NSDate date].timeIntervalSinceReferenceDate;
                    fjRecord([NSString stringWithFormat:@"[自动加1] OK 已点森林加好友进资料页(%@),转阶段2", s]);
                }
            } else if ([s hasPrefix:@"NOTFOUND"] || [s hasPrefix:@"INVISIBLE"]) {
                if (sFJAddTick % 10 == 0) fjRecord(@"[自动加] 仍在等『加好友』按钮出现…");
            } else if (![s hasPrefix:@"ALREADY"]) {
                fjRecord([NSString stringWithFormat:@"[自动加] 结果: %@", s ?: @"空"]);
            }
        } @catch (NSException *e) {}
    });
    return didClick;
}

#pragma mark - 【v8.5】阶段2：点击好友资料页底部的「加好友」按钮（宽匹配 + 诊断）
// v8.4 日志证据：[自动加2] 阶段2开始找『加好友』按钮，窗口数=1 原生按钮: (无标题按钮)
//   → 页面上确实有控件，但都不是「带 currentTitle 的 UIButton」。支付宝资料页底部按钮
//     可能是配置式 UIButton(UIButton.Configuration)、自定义 UIControl、带 UILabel 子视图的容器，
//     甚至资料页本身是 H5。
// v8.5：逐个视图提取"可见文字"来源（currentTitle / titleForState / attributedTitle /
//       configuration.title / accessibilityLabel / 子 UILabel）统一匹配"加好友"；
//       匹配到 UIControl 就 sendActions，否则尝试 accessibilityActivate；
//       并把页面诊断（顶层VC、可见相关文字）随页面变化输出，便于下次精确校准。

static BOOL fjTextLooksLikeAddFriend(NSString *txt);   // 【v8.5】定义在下方

// 提取一个视图自身的可读文字（不含子视图递归）
static NSString *fjOwnTexts(UIView *v) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        NSString *t = b.currentTitle;
        if (t.length) [parts addObject:t];
        NSAttributedString *at = [b attributedTitleForState:UIControlStateNormal];
        if (at.string.length) [parts addObject:at.string];
        if (!t.length) {
            NSString *t2 = [b titleForState:UIControlStateNormal];
            if (t2.length) [parts addObject:t2];
        }
        if (@available(iOS 15.0, *)) {
            if (b.configuration && b.configuration.title.length) [parts addObject:b.configuration.title];
        }
    }
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text;
        if (t.length) [parts addObject:t];
    }
    if (v.accessibilityLabel.length) [parts addObject:v.accessibilityLabel];
    if (v.accessibilityIdentifier.length) [parts addObject:v.accessibilityIdentifier];
    return [parts componentsJoinedByString:@"/"];
}

// 递归收集所有"可能是按钮"的视图：UIControl 或 accessibilityTraits 含 button
static void fjCollectCandidates(UIView *view, NSInteger depth, NSMutableArray<UIView *> *out,
                                NSMutableArray<NSString *> *diag) {
    if (!view || depth > 24) return;
    if (view.tag == FJButtonTag || view.tag == 942206 || view.tag == 942208) return; // 跳过本插件自己的 UI
    for (UIView *pv = view.superview; pv; pv = pv.superview) {
        if (pv.tag == FJButtonTag || pv.tag == 942206 || pv.tag == 942208) return;
    }
    if (view.hidden || view.alpha <= 0.01) return;
    BOOL isCtrl = [view isKindOfClass:[UIControl class]];
    BOOL isBtnTrait = (view.accessibilityTraits & UIAccessibilityTraitButton) != 0;
    // 【v8.5】即使不是 UIControl/无 button trait，只要自身文字就是"加好友"也纳入候选
    if (!isCtrl && !isBtnTrait && fjTextLooksLikeAddFriend(fjOwnTexts(view))) isCtrl = YES;
    if (isCtrl || isBtnTrait) {
        NSString *txt = fjOwnTexts(view);
        // 有些按钮文字在子 UILabel 里，补一层子视图文字（仅诊断与匹配用）
        NSMutableArray<NSString *> *childTxt = [NSMutableArray array];
        for (UIView *sub in view.subviews) {
            if ([sub isKindOfClass:[UILabel class]]) {
                NSString *st = ((UILabel *)sub).text;
                if (st.length) [childTxt addObject:st];
            }
        }
        NSString *allTxt = childTxt.count ? [txt stringByAppendingFormat:@"/%@", [childTxt componentsJoinedByString:@"/"]] : txt;
        if (diag.count < 30) {
            [diag addObject:[NSString stringWithFormat:@"%@<%@>", NSStringFromClass(view.class), allTxt.length ? allTxt : @"-"]];
        }
        [out addObject:view];
        // 若容器命中，不再深入其子控件，避免把内部子元素当目标
        if (allTxt.length) return;
    }
    for (UIView *sub in view.subviews) fjCollectCandidates(sub, depth + 1, out, diag);
}

// 顶层 view controller 类名（诊断）
static NSString *fjTopVCName(UIWindow *w) {
    UIViewController *vc = w.rootViewController;
    for (int i = 0; i < 12 && vc; i++) {
        if (vc.presentedViewController) vc = vc.presentedViewController;
        else break;
    }
    // 向下找最顶上的 child
    for (int i = 0; i < 12 && vc; i++) {
        UIViewController *last = vc;
        if ([vc isKindOfClass:[UINavigationController class]]) last = ((UINavigationController *)vc).topViewController;
        else if ([vc isKindOfClass:[UITabBarController class]]) last = ((UITabBarController *)vc).selectedViewController;
        else if (vc.childViewControllers.count) last = vc.childViewControllers.lastObject;
        if (last == vc) break;
        vc = last;
    }
    return vc ? NSStringFromClass(vc.class) : @"?";
}

// 收集所有可见 UILabel 文字（诊断，过滤出含 好友/加/备注/资料 的）
static void fjCollectLabels(UIView *view, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!view || depth > 24 || out.count >= 25) return;
    if (view.tag == FJButtonTag || view.tag == 942206) return;
    if (view.hidden || view.alpha <= 0.01) return;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)view).text;
        if (t.length && t.length < 30 &&
            ([t rangeOfString:@"好友"].location != NSNotFound || [t rangeOfString:@"加"].location != NSNotFound ||
             [t rangeOfString:@"备注"].location != NSNotFound || [t rangeOfString:@"资料"].location != NSNotFound)) {
            [out addObject:t];
        }
    }
    for (UIView *sub in view.subviews) fjCollectLabels(sub, depth + 1, out);
}

static BOOL fjTextLooksLikeAddFriend(NSString *txt) {
    if (!txt.length) return NO;
    if ([txt rangeOfString:@"自动"].location != NSNotFound) return NO;
    // 【v8.6】排除插件自身 toast/面板文案，避免误把提示当按钮
    if ([txt rangeOfString:@"进入好友资料页"].location != NSNotFound ||
        [txt rangeOfString:@"准备点"].location != NSNotFound ||
        [txt rangeOfString:@"已点『"].location != NSNotFound ||
        [txt rangeOfString:@"等对方通过"].location != NSNotFound ||
        [txt rangeOfString:@"点绿色箭头"].location != NSNotFound ||
        [txt rangeOfString:@"已发出好友申请"].location != NSNotFound) return NO;
    return ([txt rangeOfString:@"加好友"].location != NSNotFound ||
            [txt rangeOfString:@"加为好友"].location != NSNotFound ||
            [txt rangeOfString:@"添加好友"].location != NSNotFound);
}

// H5 兜底：资料页若是 H5，注入 JS 点 aria-label / 文字 含"加好友"的元素
// 独立标记 __fjAdd2Clicked 去重；用内容匹配而非精确相等，覆盖 aria-label / 子 span / 带空格等情况。
static void fjClickAddFriendH5(void) {
    id webview = fjWebViewForBridge(sFJCurrentBridge);
    if (!webview) return;
    NSString *js =
    @"(function(){try{"
    @"var href=location.href||'';"
    @"if(window.__fjAdd2Url!==href){window.__fjAdd2Url=href;window.__fjAdd2Clicked=false;}"
    @"if(window.__fjAdd2Clicked)return 'ALREADY';"
    @"var all=document.querySelectorAll('button,[role=button],a,div,span');"
    @"for(var i=0;i<all.length;i++){var e=all[i];var r=e.getBoundingClientRect();"
    @"if(r.width<=0||r.height<=0)continue;"
    @"var al=e.getAttribute('aria-label')||'';"
    @"var t=(e.textContent||'').trim();"
    @"if(t.length>12)t='';"
    @"function hit(x){return x.indexOf('加好友')>=0||x.indexOf('加为好友')>=0||x.indexOf('添加好友')>=0;}"
    @"if(!(hit(al)||hit(t)))continue;"
    @"if((al+t).indexOf('自动')>=0)continue;"
    @"window.__fjAdd2Clicked=true;var x=r.left+r.width/2,y=r.top+r.height/2;"
    @"function mkE(k){try{var T=window.Touch,TE=window.TouchEvent;if((k==='touchstart'||k==='touchend')&&T&&TE){"
    @"var tt=new T({identifier:1,target:e,clientX:x,clientY:y,pageX:x,pageY:y});"
    @"var o={touches:[tt],targetTouches:[tt],changedTouches:[tt],bubbles:true,cancelable:true};"
    @"if(k==='touchend'){o.touches=[];o.targetTouches=[];}"
    @"return new TE(k,o);}return new MouseEvent(k,{bubbles:true,cancelable:true,view:window,clientX:x,clientY:y});}catch(er){return null;}}"
    @"['touchstart','mousedown','touchend','mouseup','click'].forEach(function(k){var ev=mkE(k);if(ev)try{e.dispatchEvent(ev);}catch(er){}});"
    @"try{if(typeof e.click==='function')e.click();}catch(er){}"
    @"return 'CLICKED2 tag='+e.tagName+' al='+al+' t='+t+' cls='+(e.className||'').slice(0,50);}"
    @"return 'NOTFOUND2';}catch(er){return 'ERR2:'+er.message;}})()";
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, ^(id result, NSError *error) {
        @try {
            NSString *s = [result isKindOfClass:NSString.class] ? (NSString *)result : fjStringify(result);
            static NSString *sFJLastH5Result = nil;
            if (![s isEqualToString:sFJLastH5Result]) {
                sFJLastH5Result = [s copy];
                fjRecord([NSString stringWithFormat:@"[自动加2] H5兜底: %@", s]);
            }
            if ([s hasPrefix:@"CLICKED2"] && ![sFJAddTargetUid isEqualToString:sFJNativeAddDoneFor]) {
                sFJNativeAddDoneFor = sFJAddTargetUid;
                fjRecord([NSString stringWithFormat:@"[自动加2] ✅ H5点了资料页『加好友』(%@)", s]);
                dispatch_async(dispatch_get_main_queue(), ^{ fjToast(@"已发出好友申请，等对方通过"); });
            }
        } @catch (NSException *e) {}
    });
}

// ============ 【v9.2】原生注入真实触摸（isTrusted=true）============
// v9.0：sendEvent 分发被 hitTest 命中 UIView（网页被原生覆盖层挡住），触摸进不了 WebKit。
// v9.1：改直接对 WKContentView 调 touchesBegan: —— 私有 UIEvent 字段不全导致闪退（已证实）。
// v9.2：回退系统 sendEvent: 安全分发（UIKit 补全事件状态，不崩），触摸 view 用 hitTest 命中的
//       真实控件保证分发链完整；加"命中网页外覆盖层就跳过"安全闸；isTrusted 探针保留确诊。

// 递归找 WKContentView —— WebKit 真正接收触摸的 view
static UIView *fjFindWKContentView(UIView *v) {
    if (!v) return nil;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn containsString:@"WKContentView"]) return v;
    for (UIView *sub in v.subviews) {
        UIView *r = fjFindWKContentView(sub);
        if (r) return r;
    }
    return nil;
}

static void fjSetIvarObj(id obj, const char *name, id val) {
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (iv) object_setIvar(obj, iv, val);
}
static void fjSetIvarPoint(id obj, const char *name, CGPoint pt) {
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (iv) { CGPoint *p = (CGPoint *)((char *)(__bridge void *)obj + ivar_getOffset(iv)); *p = pt; }
}
static void fjSetIvarInt(id obj, const char *name, NSInteger v) {
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (iv) { NSInteger *p = (NSInteger *)((char *)(__bridge void *)obj + ivar_getOffset(iv)); *p = v; }
}
static void fjSetIvarDbl(id obj, const char *name, double v) {
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (iv) { double *p = (double *)((char *)(__bridge void *)obj + ivar_getOffset(iv)); *p = v; }
}

static UITouch *fjNewTouch(CGPoint winPt, UIView *hitView) {
    UITouch *t = [[UITouch alloc] init];
    fjSetIvarObj(t, "_view", hitView);
    fjSetIvarObj(t, "_window", hitView.window);
    fjSetIvarPoint(t, "_location", winPt);          // iOS14+ UITouch._location = window 坐标
    fjSetIvarPoint(t, "_previousLocation", winPt);
    fjSetIvarInt(t, "_phase", UITouchPhaseBegan);
    fjSetIvarInt(t, "_tapCount", 1);
    fjSetIvarDbl(t, "_timestamp", [[NSDate date] timeIntervalSinceReferenceDate]);
    fjSetIvarInt(t, "_type", 0); // UITouchTypeDirect
    fjSetIvarObj(t, "_gestureRecognizers", [NSMutableSet set]);
    fjSetIvarObj(t, "_mutationListeners", [NSMutableArray array]);
    return t;
}

static void fjSendTouchEvent(UITouch *touch) {
    // 【v9.2】走系统 sendEvent: 分发，让 UIKit 补全事件内部状态（不崩）。
    UIEvent *ev = [[UIEvent alloc] init];
    fjSetIvarInt(ev, "_type", 0);                    // UIEventTypeTouches
    fjSetIvarObj(ev, "_allTouches", [NSSet setWithObject:touch]);
    fjSetIvarDbl(ev, "_timestamp", [[NSDate date] timeIntervalSinceReferenceDate]);
    [[UIApplication sharedApplication] sendEvent:ev];
}

// 【v9.3】hook UIWindow 的 hitTest:withEvent: —— 注入期间让目标坐标强制命中 WKContentView。
// 系统 sendEvent 仍走完整事件链（不崩），但 hitTest 被我们改成返回网页内部 view，
// 从而绕开盖在网页上的原生 UIView 覆盖层（v9.2 的 inWeb=0 问题）。
static UIView *fjHookedHitTest(id self, SEL _cmd, CGPoint pt, UIEvent *ev) {
    if (sFJForceHitOn && sFJForceHitView) {
        CGFloat dx = pt.x - sFJForceHitPt.x, dy = pt.y - sFJForceHitPt.y;
        if (dx < 0) dx = -dx; if (dy < 0) dy = -dy;
        if (dx <= 4 && dy <= 4) return sFJForceHitView;
    }
    if (sFJOrigWindowHitTest) {
        return ((UIView *(*)(id, SEL, CGPoint, UIEvent *))sFJOrigWindowHitTest)(self, _cmd, pt, ev);
    }
    return nil;
}

static void fjInjectRealTapAt(UIView *webview, CGFloat cssX, CGFloat cssY) {
    UIWindow *win = webview.window;
    if (!win) { fjRecord(@"[真实触摸] 无 window，跳过"); return; }
    UIView *content = fjFindWKContentView(webview) ?: webview;
    // 【v9.3】坐标修正：webview 占满屏(frame=0,0,W,H)，CSS 视口坐标直接就是屏幕坐标。
    // v9.2 用 convertPoint 把 x=198 算成 x=80（webview 被横向容器偏移 118），是错的。
    // 交替尝试：偶数次用视口坐标(主)，奇数次用 convertPoint(备)，覆盖不同页面状态。
    CGPoint vp = CGPointMake(cssX, cssY);
    CGPoint cv = [webview convertPoint:vp toView:nil];
    BOOL useVP = (sFJRealTapCount % 2 == 1);
    CGPoint winPt = useVP ? vp : cv;
    fjRecord([NSString stringWithFormat:@"[真实触摸] vp=(%.0f,%.0f) cv=(%.0f,%.0f) use=%@ target=%@",
              vp.x, vp.y, cv.x, cv.y, useVP?@"VP":@"CV", NSStringFromClass(content.class)]);

    // 开闸：注入期间 hitTest 强制命中网页
    sFJForceHitView = content;
    sFJForceHitPt = winPt;
    sFJForceHitOn = YES;

    UITouch *touch = fjNewTouch(winPt, content);
    fjSendTouchEvent(touch); // began
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.09 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            fjSetIvarInt(touch, "_phase", UITouchPhaseEnded);
            fjSetIvarPoint(touch, "_location", winPt);
            fjSetIvarDbl(touch, "_timestamp", [[NSDate date] timeIntervalSinceReferenceDate]);
            fjSendTouchEvent(touch); // ended
            fjRecord(@"[真实触摸] ended 已发");
        } @catch (NSException *e) { fjRecord([NSString stringWithFormat:@"[真实触摸] ended异常: %@", e.reason]); }
        @finally { sFJForceHitOn = NO; sFJForceHitView = nil; }
    });
}
static NSString *sFJLastTrustProbe = nil;
static void fjRealTapAddFriend(id webview) {
    if (!webview) return;
    // 【v9.1】首次注入 isTrusted 探针：记录 addFriendAction 按钮上收到的真实事件是否 trusted。
    // 返回格式：X|x|y|cls|probe   probe= 每轮变化的 trusted 计数，如 "T1-F3"
    NSString *js =
    @"(function(){try{"
    @"if(!window.__fjTrustOn){window.__fjTrustOn=true;window.__fjTrustT=0;window.__fjTrustF=0;"
    @"document.addEventListener('touchend',function(e){var t=e.target||{};var c=(typeof t.className==='string')?t.className:'';"
    @"if(c.indexOf('addFriendAction')>=0||(t.getAttribute&&t.getAttribute('aria-label')==='加好友')){"
    @"if(e.isTrusted)window.__fjTrustT++;else window.__fjTrustF++;}},true);}"
    @"var all=document.querySelectorAll('[class*=\"addFriendAction\"],[aria-label=\"加好友\"],[role=button]');"
    @"for(var i=0;i<all.length;i++){var e=all[i];var r=e.getBoundingClientRect();"
    @"if(r.width<=0||r.height<=0)continue;"
    @"var al=e.getAttribute('aria-label')||'';var cn=(typeof e.className==='string')?e.className:'';"
    @"if(al.indexOf('加好友')<0&&cn.indexOf('addFriendAction')<0)continue;"
    @"var pr='T'+window.__fjTrustT+'-F'+window.__fjTrustF;"
    @"return 'X|'+(r.left+r.width/2)+'|'+(r.top+r.height/2)+'|'+cn.slice(0,40)+'|'+pr;}"
    @"return 'NO|T'+window.__fjTrustT+'-F'+window.__fjTrustF;}"
    @"catch(er){return 'ERR:'+er.message;}})()";
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, ^(id result, NSError *error) {
        @try {
            if (error) return;
            NSString *str = [result isKindOfClass:NSString.class] ? (NSString *)result : fjStringify(result);
            NSArray *parts = [str componentsSeparatedByString:@"|"];
            if (parts.count >= 5) {
                NSString *probe = parts[4];
                if (![probe isEqualToString:sFJLastTrustProbe]) {
                    sFJLastTrustProbe = [probe copy];
                    fjRecord([NSString stringWithFormat:@"[真实触摸] isTrusted探针 %@", probe]);
                }
            }
            if (![str hasPrefix:@"X|"] || parts.count < 3) return;
            CGFloat x = [parts[1] doubleValue], y = [parts[2] doubleValue];
            fjRecord([NSString stringWithFormat:@"[真实触摸] 找到按钮 x=%.0f y=%.0f cls=%@", x, y, parts.count>3?parts[3]:@""]);
            dispatch_async(dispatch_get_main_queue(), ^{ fjInjectRealTapAt((UIView *)webview, x, y); });
        } @catch (NSException *e) { fjRecord([NSString stringWithFormat:@"[真实触摸] 异常: %@", e.reason]); }
    });
}

// 【v8.4】收集所有前台窗口，资料页可能是独立 window/scene，只找 keyWindow 可能漏
static NSArray<UIWindow *> *fjAllForegroundWindows(void) {
    NSMutableArray<UIWindow *> *arr = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) if (!w.hidden) [arr addObject:w];
            }
        }
    }
    if (arr.count == 0) {
        UIWindow *kw = fjKeyWindow();
        if (kw) [arr addObject:kw];
    }
    return arr;
}

static void fjTapTarget(UIView *target) {
    if ([target isKindOfClass:[UIControl class]]) {
        [(UIControl *)target sendActionsForControlEvents:UIControlEventTouchUpInside];
        return;
    }
    // 非 UIControl：尝试无障碍激活（很多自定义按钮实现了它）
    if ([target respondsToSelector:@selector(accessibilityActivate)]) {
        [target accessibilityActivate];
        return;
    }
    // 最后：向父链找 UIControl
    UIView *p = target.superview;
    for (int i = 0; i < 6 && p; i++) {
        if ([p isKindOfClass:[UIControl class]]) {
            [(UIControl *)p sendActionsForControlEvents:UIControlEventTouchUpInside];
            return;
        }
        p = p.superview;
    }
}

static BOOL fjClickNativeAddFriend(void) {
    NSString *uid = sFJAddTargetUid ?: @"";
    if (!uid.length) return NO;
    // 【v9.0】去掉一次性去重，改节流：每3轮(约3.6s)点一次，直到 isMyFriend 确认，避免点早了就没机会
    if (sFJAddTick % 3 != 0) return NO;
    NSArray<UIWindow *> *wins = fjAllForegroundWindows();
    if (!wins.count) return NO;
    NSMutableArray<UIView *> *cands = [NSMutableArray array];
    NSMutableArray<NSString *> *diag = [NSMutableArray array];
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (UIWindow *w in wins) {
        fjCollectCandidates(w, 0, cands, diag);
        fjCollectLabels(w, 0, labels);
    }
    // 诊断签名：页面变化时才输出，不刷屏
    static NSString *sFJLastDiagSig = nil;
    NSMutableArray<NSString *> *topNames = [NSMutableArray array];
    for (UIWindow *w in wins) [topNames addObject:fjTopVCName(w)];
    NSString *sig = [NSString stringWithFormat:@"%@#%@#%@", [diag componentsJoinedByString:@","],
                     [labels componentsJoinedByString:@","], [topNames componentsJoinedByString:@","]];
    if (![sig isEqualToString:sFJLastDiagSig]) {
        sFJLastDiagSig = [sig copy];
        fjRecord([NSString stringWithFormat:@"[自动加2] 页面诊断 VC=%@ 控件=%@ 文字=%@",
                  [topNames componentsJoinedByString:@" | "],
                  diag.count ? [diag componentsJoinedByString:@" | "] : @"(无)",
                  labels.count ? [labels componentsJoinedByString:@" / "] : @"(无)"]);
    }
    // 匹配含"加好友"的候选控件
    UIView *target = nil;
    for (UIView *v in cands) {
        if (fjTextLooksLikeAddFriend(fjOwnTexts(v))) { target = v; break; }
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:[UILabel class]] && fjTextLooksLikeAddFriend(((UILabel *)sub).text)) { target = v; break; }
        }
        if (target) break;
    }
    // 【v9.0核心】无标题兜底：资料页加好友常是图标按钮(文字=无)，之前一直漏掉。
    // 取屏幕下半部、尺寸够大的可点击控件，排除导航栏(返回/关闭/更多/森林标题)。
    BOOL fallback = NO;
    if (!target) {
        CGFloat sh = [UIScreen mainScreen].bounds.size.height;
        for (UIView *v in cands) {
            CGRect f = [v convertRect:v.bounds toView:nil];
            if (f.origin.y < sh * 0.35) continue;
            if (f.size.width < 40 || f.size.height < 20) continue;
            NSString *t = fjOwnTexts(v);
            if ([t rangeOfString:@"返回"].location != NSNotFound ||
                [t rangeOfString:@"关闭"].location != NSNotFound ||
                [t rangeOfString:@"更多"].location != NSNotFound ||
                [t rangeOfString:@"森林"].location != NSNotFound) continue;
            target = v; fallback = YES; break;
        }
    }
    if (!target) {
        fjRecord(@"[自动加2] 无可用按钮，转 H5 兜底");
        fjClickAddFriendH5();
        return NO;
    }
    sFJNativeAddDoneFor = uid;
    NSString *info = [NSString stringWithFormat:@"%@<%@> text=%@%@", NSStringFromClass(target.class), NSStringFromCGRect(target.frame), fjOwnTexts(target), fallback ? @" [无标题兜底]" : @""];
    fjRecord([NSString stringWithFormat:@"[自动加2] ✅ 已点资料页按钮(%@)，等回包确认", info]);
    fjTapTarget(target);
    dispatch_async(dispatch_get_main_queue(), ^{
        fjToast(@"已发出好友申请，等对方通过");
        UINotificationFeedbackGenerator *n = [[UINotificationFeedbackGenerator alloc] init];
        [n notificationOccurred:UINotificationFeedbackTypeSuccess];
    });
    return YES;
}

// 是否是需要重点探测的内容（扫码 / 加好友 / userId / 森林首页）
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

// 【v10.9】扫码落地页(home.html?source=fxyoushangjiao&shareId=xxx)：shareId 变化即视为新会话，
// 不论 viewDidAppear 是否因页面复用没触发，都彻底清理上一次会话的状态。
static void fjHandleScanLandingURL(NSString *urlStr) {
    if (!urlStr.length) return;
    if (!([urlStr containsString:@"fxyoushangjiao"] && [urlStr containsString:@"home.html"])) return;
    NSString *sid = fjQueryValue(urlStr, @"shareId");
    if (!sid.length) return;
    // 【v10.9】已完成会话的旧页面还会继续发 BridgeURL，忽略它，别把刚清掉的会话重新锁回来
    if (sFJFinishedShareId.length && [sid isEqualToString:sFJFinishedShareId]) return;
    if (![sid isEqualToString:sFJPendingShareId]) {
        fjCleanupSessionState(YES);
        sFJFinishedUid = nil;
        sFJFinishedShareId = nil;
        sFJPendingShareId = sid;
        sFJPendingAt = [[NSDate date] timeIntervalSince1970];
        fjRecord([NSString stringWithFormat:@"[扫码] 新会话 shareId=%@，已清除上次会话缓存，等待锁定对方", sid]);
    } else {
        sFJPendingAt = [[NSDate date] timeIntervalSince1970];
    }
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

// 【v4.3 核心修复】从「当前页面 URL」锁定本次扫码对象 userId。
// 唯一可信来源：当前打开的 friendHome.html 且带 source=fxyoushangjiao（支付宝分享码场景）。
// 绝不抓 userEnergy.userId / bubbles[].userId / takeLook.friendId —— 那些是全能版收能量遍历的好友，
// v4.2 就是误抓这些导致 sFJPendingUserId 被覆盖 14 次、跳错人的。
// 用户浏览合集里的不同好友时，允许随当前页面更新目标（这也符合"看到谁就加谁"）。
static void fjUpdateTargetFromPageURL(NSString *urlStr) {
    if (!urlStr.length) return;
    if (![urlStr containsString:@"friendHome.html"]) return;
    if (![urlStr containsString:@"fxyoushangjiao"]) return; // 必须分享码场景，排除普通好友森林/收能量
    NSString *uid = fjQueryValue(urlStr, @"userId");
    if (!uid.length) return;
    // 【v10.9】已完成的旧森林页消息不再重新锁定（等新扫码会话的 landing 清掉 finished 标记）
    if (!sFJTargetLocked && sFJFinishedUid.length && [uid isEqualToString:sFJFinishedUid]) return;
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    if (![uid isEqualToString:sFJPendingUserId]) {
        // 【v10.9】换目标：先清掉上一次资料页/自动点按/自动跳转等一次性状态，避免第二次扫码残留
        fjCleanupSessionState(NO);
        sFJFinishedUid = nil;
        sFJFinishedShareId = nil;
        sFJPendingUserId = uid;
        sFJFriendFound = NO;
        fjRecord([NSString stringWithFormat:@"[目标] 🎯 锁定对方 userId=%@（等你点按钮再跳）", uid]);
        // 【v6.5】只把按钮变绿提示"可以点了"，绝不自动跳 —— 扫码时好友往往还没加上
        dispatch_async(dispatch_get_main_queue(), ^{
            fjRefreshButtonLook();
            NSString *suffix = uid.length >= 4 ? [uid substringFromIndex:uid.length - 4] : uid;
            fjToast([NSString stringWithFormat:@"已记住对方 ···%@，加完好友点绿色箭头", suffix]);
        });
    }
    NSString *sid = fjQueryValue(urlStr, @"shareId");
    if (sid.length) sFJPendingShareId = sid;
    // 【v4.3】保存支付宝拼好的完整 URL（含正确编码的 shareId/userId），跳转时原样 push
    sFJPendingHomeURL = urlStr;
    sFJPendingAt = [[NSDate date] timeIntervalSince1970];
    sFJTargetLocked = YES;
}

// 从回包里确认「某 userId 已是好友」（contactsDicArray）
// 【v6.3】放宽：支付宝回包里 isMyFriend 可能是 "1" / 1 / true，且字段顺序不固定，
// 在 userId 前后各 600 字符内找 isMyFriend 且值为真，兼容多种写法与转义。
static BOOL fjIsFriendConfirmed(NSString *resp, NSString *userId) {
    if (!resp.length || !userId.length) return NO;
    NSRange u = [resp rangeOfString:userId];
    if (u.location == NSNotFound) return NO;
    NSUInteger from = u.location > 600 ? u.location - 600 : 0;
    NSUInteger to = MIN(resp.length, u.location + 600);
    NSString *seg = [resp substringWithRange:NSMakeRange(from, to - from)];
    // 兼容转义形式：把 \" 归一成 "
    NSString *norm = [seg stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
    NSArray *yesForms = @[@"\"isMyFriend\":\"1\"", @"\"isMyFriend\":1", @"\"isMyFriend\":true",
                          @"isMyFriend\\\":\\\"1", @"isMyFriend\":\"1", @"isMyFriend\":\"1"];
    for (NSString *form in yesForms) {
        if ([norm rangeOfString:form].location != NSNotFound) return YES;
    }
    return NO;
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

// 【v10.5】在资料页直接点绿色箭头跳森林时：先退回资料页，再让森林 H5 pushWindow
// 【v10.9】sFJPopProfileRetried 声明移到全局（见顶部），便于会话清理重置

static UIViewController *fjFindProfileVC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 10) return nil;
    if ([NSStringFromClass(vc.class) containsString:@"B2HPageViewController"]) return vc;
    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *r = fjFindProfileVC(c, depth + 1);
        if (r) return r;
    }
    if (vc.presentedViewController) return fjFindProfileVC(vc.presentedViewController, depth + 1);
    return nil;
}

static void fjPopProfilePage(void) {
    @try {
        UIWindow *win = fjKeyWindow();
        UIViewController *b2h = fjFindProfileVC(win.rootViewController, 0);
        NSString *cn = b2h ? NSStringFromClass(b2h.class) : @"nil";
        fjRecord([NSString stringWithFormat:@"[跳转] 当前在资料页(%@)，先退出资料页", cn]);
        // 【v10.7】B2H 可能挂在导航栈里、也可能被 present：沿 parent 链逐级找可 pop/dismiss 的入口
        UIViewController *cur = b2h;
        for (int i = 0; i < 6 && cur; i++) {
            if (cur.navigationController) {
                [cur.navigationController popViewControllerAnimated:NO];
                return;
            }
            UIViewController *pv = cur.presentingViewController;
            if (pv && pv != cur) {
                [pv dismissViewControllerAnimated:NO completion:nil];
                return;
            }
            cur = cur.parentViewController;
        }
    } @catch (NSException *e) {}
}

static id fjFindFriendHomeWebView(NSString *uid) {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || w.alpha <= 0.01) continue;
        NSMutableArray *wvs = [NSMutableArray array];
        fjProbeCollectWebViews(w.rootViewController.view ?: w, wvs);
        for (id wv in wvs) {
            NSString *u = @"";
            @try {
                id uo = [wv valueForKey:@"URL"];
                if ([uo isKindOfClass:NSURL.class]) u = ((NSURL *)uo).absoluteString ?: @"";
                else if ([uo isKindOfClass:NSString.class]) u = (NSString *)uo;
            } @catch (NSException *e) {}
            if ([u containsString:@"friendHome.html"] && (!uid.length || [u containsString:uid])) return wv;
        }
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
    // 窗口有效性：分享码记录超过 30 分钟不跳（纯手动模式下 15 分钟偶尔不够，放宽到 30 分钟）
    if (sFJPendingAt > 0 && [[NSDate date] timeIntervalSince1970] - sFJPendingAt > 1800) {
        fjRecord(@"[跳转] 分享码记录已过期（超 30 分钟），请重新扫码");
        dispatch_async(dispatch_get_main_queue(), ^{
            fjToast(@"记录已过期，请重新扫一次对方的分享码");
            fjRefreshButtonLook();
        });
        return;
    }
    // 去重
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    NSString *key = [NSString stringWithFormat:@"%@|%@", friendId, shareId ?: @""];
    @synchronized (sFJJumpedKeys) {
        if ([sFJJumpedKeys containsObject:key]) return;
    }

    // 【v10.5】当前在原生资料页(B2H/CKFalcon)时，pushWindow 会压在资料页下面看不见 →
    // 先退出资料页，再对下面的森林 H5 注入 pushWindow 重载成对方森林。
    if (fjProfilePageVisible()) {
        if (!sFJPopProfileRetried) {
            sFJPopProfileRetried = YES;
            fjPopProfilePage();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                sFJPopProfileRetried = NO;
                @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeObject:key]; }
                fjJumpToFriendHome();
            });
            return;
        }
        sFJPopProfileRetried = NO;
        fjRecord(@"[跳转] 资料页未能退出，停止跳转");
        return;
    }

    // 当前页面已是对方森林 → 不重复跳
    id controller = nil;
    id contentView = [sFJCurrentBridge respondsToSelector:@selector(contentView)] ? ((id (*)(id, SEL))objc_msgSend)(sFJCurrentBridge, @selector(contentView)) : nil;
    for (NSString *name in @[@"rvkViewController", @"psdViewController"]) {
        SEL sel = NSSelectorFromString(name);
        if ([contentView respondsToSelector:sel]) { controller = ((id (*)(id, SEL))objc_msgSend)(contentView, sel); if (controller) break; }
    }
    NSString *curUrl = fjURLFromController(controller).absoluteString ?: @"";
    // 【v6.5】扫码落地页本身可能就是对方的 friendHome。此时不能"直接返回不跳"，
    // 否则用户加完好友点按钮毫无反应（页面还停在"加好友"状态）。
    // 改为照常 pushWindow 同一个 URL 重载一次，页面就会刷新成已加好友的森林。
    if (fjAlreadyOnFriendHome(curUrl, friendId)) {
        fjRecord([NSString stringWithFormat:@"[跳转] 当前已在对方森林(%@)，重载刷新一次", friendId]);
    }
    if (fjIsProtectedPage(curUrl)) {
        fjRecord([NSString stringWithFormat:@"[跳转] 当前是受保护页面(能量雨/PK)，放弃跳转：%@", curUrl]);
        dispatch_async(dispatch_get_main_queue(), ^{ fjToast(@"当前在能量雨/PK 页面，稍后再点"); });
        return;
    }

    // 【v4.3】优先用支付宝自己拼好的完整 URL（shareId 编码正确）；没有才手工兜底拼
    NSString *url = sFJPendingHomeURL.length ? sFJPendingHomeURL :
        [NSString stringWithFormat:@"https://render.alipay.com/p/yuyan/180020010001247580/friendHome.html?caprMode=sync&source=fxyoushangjiao&shareId=%@&userId=%@", shareId ?: @"", friendId];
    // 【v4.3.1 闪退修复】不用 NSJSONSerialization 序列化 NSString 顶层对象
    // （iOS 上必须带 NSJSONWritingFragmentsAllowed，否则抛异常闪退，error:nil 挡不住）。
    // 改为手动转义反斜杠与单引号，零依赖、绝不抛异常。
    NSString *escaped = [url stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    NSString *js = [NSString stringWithFormat:
        @"(()=>{try{if(window.AlipayJSBridge&&window.AlipayJSBridge.call){"
        "window.AlipayJSBridge.call('pushWindow',{url:'%@',animated:true});"
        "}}catch(e){console.log('FriendJump err',e);}})();", escaped];

    id webview = fjWebViewForBridge(sFJCurrentBridge);
    if (!webview) webview = fjFindFriendHomeWebView(friendId); // 【v10.5】退回后 bridge 失效时按 URL 兜底找森林页
    if (!webview) {
        fjRecord(@"[跳转] 未定位到当前 webview，放弃（绝不遍历全 App）");
        dispatch_async(dispatch_get_main_queue(), ^{ fjToast(@"没找到蚂蚁森林页面，先打开一次森林再点"); });
        return;
    }
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, nil);
    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys addObject:key]; }
    fjRecord([NSString stringWithFormat:@"[跳转] ✅ 已跳转对方森林 userId=%@ shareId=%@", friendId, shareId ?: @"(无)"]);
    // 【v10.9】本次流程成功：稍后清除本次会话缓存（资料页探针/AX/自动点按/去重等），第二次扫码可正常自动加
    fjSchedulePostSuccessCleanup(friendId);
    // 【v8.1】跳转后新页面重载，"加好友"按钮才渲染出来 → 重启轮询确保能覆盖这一刻
    // （若已点过，fjStartAddTimer 内部会识别去重标记直接不启动）
    if (fjAutoAddEnabled()) fjStartAddTimer(friendId);
}

#pragma mark - 独立悬浮小按钮 + 日志面板

static UIWindow *fjKeyWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive) {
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
    // 【v4.3】面板顶部显示当前锁定目标，方便用户跳之前核对是不是刚加的那个人
    NSString *targetLine;
    if (sFJPendingUserId.length) {
        targetLine = [NSString stringWithFormat:@"🎯 当前锁定对方：%@\n（若不是你刚加的好友，请重新扫一次对方的分享码）\n\n————————————\n\n", sFJPendingUserId];
    } else {
        targetLine = @"⚠️ 尚未锁定对方：请先扫好友的蚂蚁森林分享码\n\n————————————\n\n";
    }
    NSString *logBody = logs.count ? [logs componentsJoinedByString:@"\n\n"] : @"（暂无记录。先扫好友的蚂蚁森林分享码 → 把好友加上 → 再点上面的按钮进入对方森林。长按悬浮按钮可随时回到这里。）";
    NSString *body = [targetLine stringByAppendingString:logBody];

    UIView *mask = [[UIView alloc] initWithFrame:win.bounds];
    mask.tag = 942206;
    mask.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];

    CGFloat w = MIN(win.bounds.size.width - 32, 420);
    // v6.2: 半屏高度（原接近全屏）。clamp 380~460，保证日志区不被挤没。
    CGFloat h = MIN(MAX(win.bounds.size.height * 0.5, 380), 460);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((win.bounds.size.width - w) / 2, (win.bounds.size.height - h) / 2, w, h)];
    card.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.16 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.35;
    card.layer.shadowRadius = 12;
    [mask addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, w - 100, 30)];
    title.text = @"🎯 加好友·自动 v11.1";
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

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(14, 52, w - 28, h - 240)];
    tv.text = body;
    tv.textColor = [UIColor colorWithRed:0.82 green:0.88 blue:0.95 alpha:1.0];
    tv.font = [UIFont systemFontOfSize:12];
    tv.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.11 alpha:1.0];
    tv.layer.cornerRadius = 10;
    tv.editable = NO;
    tv.selectable = YES;
    [card addSubview:tv];

    // 【v4.3.2】清空日志小按钮（标题栏，✕ 左侧），不占底部两个主按钮空间
    UIButton *clearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clearBtn.frame = CGRectMake(w - 118, 12, 60, 34);
    [clearBtn setTitle:@"清空日志" forState:UIControlStateNormal];
    clearBtn.titleLabel.font = [UIFont systemFontOfSize:12];
    [clearBtn setTitleColor:[UIColor colorWithRed:1.0 green:0.55 blue:0.55 alpha:1.0] forState:UIControlStateNormal];
    [clearBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        fjClearLogs();
        tv.text = @"（日志已清空。请重新扫一次好友分享码。）";
        [clearBtn setTitle:@"✓ 已清空" forState:UIControlStateNormal];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [clearBtn setTitle:@"清空日志" forState:UIControlStateNormal];
        });
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:clearBtn];

    // 【v8.0】自动加好友开关
    __block UIButton *addSw = [UIButton buttonWithType:UIButtonTypeCustom];
    BOOL addOn = fjAutoAddEnabled();
    addSw.tag = addOn ? 1 : 0;
    addSw.frame = CGRectMake(14, h - 174, w - 28, 40);
    addSw.layer.cornerRadius = 10;
    addSw.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    void (^refreshAddSw)(void) = ^{
        BOOL on = (addSw.tag == 1);
        addSw.backgroundColor = on ? [UIColor colorWithRed:0.12 green:0.42 blue:0.24 alpha:1.0]
                                   : [UIColor colorWithRed:0.28 green:0.28 blue:0.30 alpha:1.0];
        [addSw setTitle:[NSString stringWithFormat:@"自动加好友（进对方森林自动点『加好友』）   %@", on ? @"开 ✅" : @"关"]
               forState:UIControlStateNormal];
        [addSw setTitleColor:on ? [UIColor colorWithRed:0.55 green:1.0 blue:0.6 alpha:1.0] : [UIColor lightGrayColor]
             forState:UIControlStateNormal];
    };
    refreshAddSw();
    [addSw addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        BOOL on = (addSw.tag == 0);
        addSw.tag = on ? 1 : 0;
        [NSUserDefaults.standardUserDefaults setBool:on forKey:FJAutoAddKey];
        refreshAddSw();
        fjToast(on ? @"自动加好友：开" : @"自动加好友：关");
        sFJAutoAddDoneFor = nil;  // 切换开关后允许重新触发
        sFJNativeAddDoneFor = nil;
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:addSw];

    // 【v6.5】主操作：加完好友点这里进对方森林（插件不再自动跳）
    UIButton *jumpBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    jumpBtn.frame = CGRectMake(14, h - 126, w - 28, 44);
    NSString *jumpTitle = @"➡️ 进入对方森林";
    if (sFJPendingUserId.length >= 4) {
        jumpTitle = [jumpTitle stringByAppendingFormat:@" ···%@", [sFJPendingUserId substringFromIndex:sFJPendingUserId.length - 4]];
    }
    [jumpBtn setTitle:jumpTitle forState:UIControlStateNormal];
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
    copyBtn.frame = CGRectMake(14, h - 72, w - 28, 44);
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
// 【v4.3.3 闪退修复】作为 ObjC 方法注册（类型编码 v@:@ = 返回void + self + _cmd + gesture），
// 函数是 3 参数实现；之前只写 1 参数导致参数错位，gesture 实际收到 self(UIWindow)，
// 访问 gesture.view → win.view 不存在的 selector → 长按/拖动闪退。
static void fjHandlePan(id self, SEL _cmd, UIPanGestureRecognizer *gesture) {
    (void)self; (void)_cmd;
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

#pragma mark - 【v6.5】一键跳转（只有用户点按钮才跳，长按看日志）

// 轻提示：屏幕下方浮一个短句，1.2s 自动消失
static void fjToast(NSString *text) {
    UIWindow *win = fjKeyWindow();
    if (!win || !text.length) return;
    UILabel *lb = [[UILabel alloc] init];
    lb.tag = 942208;
    lb.text = text;
    lb.textColor = UIColor.whiteColor;
    lb.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    lb.textAlignment = NSTextAlignmentCenter;
    lb.numberOfLines = 0;
    lb.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
    lb.layer.cornerRadius = 10;
    lb.clipsToBounds = YES;
    CGSize maxSize = CGSizeMake(win.bounds.size.width - 80, 200);
    CGRect r = [text boundingRectWithSize:maxSize options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName: lb.font} context:nil];
    CGFloat tw = MIN(r.size.width + 28, win.bounds.size.width - 60);
    CGFloat th = r.size.height + 18;
    lb.frame = CGRectMake((win.bounds.size.width - tw) / 2, win.bounds.size.height * 0.72, tw, th);
    [win addSubview:lb];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.25 animations:^{ lb.alpha = 0; } completion:^(BOOL f) { [lb removeFromSuperview]; }];
    });
}

// 按钮外观：锁定目标后变"绿色箭头=点我就跳"；未锁定保持蓝色小人
static void fjRefreshButtonLook(void) {
    UIWindow *win = fjKeyWindow();
    UIButton *btn = (UIButton *)[win viewWithTag:FJButtonTag];
    if (!btn) return;
    BOOL ready = (sFJPendingUserId.length > 0);
    UIImage *img = ready ? [UIImage systemImageNamed:@"arrow.right.circle.fill"]
                         : [UIImage systemImageNamed:@"person.crop.circle.badge.plus"];
    if (!img) img = ready ? [UIImage systemImageNamed:@"arrow.right.circle"]
                          : [UIImage systemImageNamed:@"person.add"];
    [btn setImage:img forState:UIControlStateNormal];
    btn.backgroundColor = ready ? [UIColor colorWithRed:0.12 green:0.62 blue:0.34 alpha:0.95]  // 绿=可跳
                                : [UIColor colorWithRed:0.10 green:0.45 blue:0.85 alpha:0.95]; // 蓝=待扫码
}

// 单击：锁定了就直接跳（一键）；没锁定就开面板提示先扫码
static void fjQuickJump(void) {
    if (!sFJPendingUserId.length) {
        fjToast(@"请先扫好友的蚂蚁森林分享码");
        fjShowPanel();
        return;
    }
    // 清去重，允许用户主动再跳一次
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; }
    fjToast([NSString stringWithFormat:@"正在进入对方森林 ···%@",
             sFJPendingUserId.length >= 4 ? [sFJPendingUserId substringFromIndex:sFJPendingUserId.length - 4] : sFJPendingUserId]);
    UIImpactFeedbackGenerator *h = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [h impactOccurred];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        fjJumpToFriendHome();
    });
}

// 长按：开日志面板
static void fjHandleLongPress(id self, SEL _cmd, UILongPressGestureRecognizer *gesture) {
    (void)self; (void)_cmd;
    if (gesture.state == UIGestureRecognizerStateBegan) fjShowPanel();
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
    // 【v6.4】单击=一键跳转；长按=看日志
    [button addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) { fjQuickJump(); }] forControlEvents:UIControlEventTouchUpInside];

    CGFloat sx = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonXKey];
    CGFloat sy = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonYKey];
    if (sx > 0 && sy > 0) button.center = CGPointMake(sx * win.bounds.size.width, sy * win.bounds.size.height);

    Class wc = win.class;
    if (!class_getInstanceMethod(wc, @selector(fjHandlePan:))) {
        class_addMethod(wc, @selector(fjHandlePan:), (IMP)fjHandlePan, "v@:@");
    }
    if (!class_getInstanceMethod(wc, @selector(fjHandleLongPress:))) {
        class_addMethod(wc, @selector(fjHandleLongPress:), (IMP)fjHandleLongPress, "v@:@");
    }
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:win action:@selector(fjHandlePan:)];
    [button addGestureRecognizer:pan];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:win action:@selector(fjHandleLongPress:)];
    lp.minimumPressDuration = 0.55;
    [button addGestureRecognizer:lp];
    fjRefreshButtonLook();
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
        // 【v10.9】统一由落地页 helper 识别新扫码会话（shareId 变化即彻底清缓存）
        fjHandleScanLandingURL(urlStr);
        // 【v4.3】严格从当前页面 URL 锁定分享码对象（不碰收能量回包）
        fjUpdateTargetFromPageURL(urlStr);
    } @catch (NSException *e) {}
    fjAddButton(self);
}

static void fjDTViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (origFJDTVDA) origFJDTVDA(self, _cmd, animated);
    fjAddButton(self);
    @try {
        NSString *cn = NSStringFromClass([self class]);
        if ([cn containsString:@"B2HPageViewController"]) {
            fjProbeStartProfileProbe(@"B2H viewDidAppear");
        }
    } @catch (NSException *e) {}
}

static id fjTransformResponseData(id self, SEL _cmd, id value) {
    sFJCurrentBridge = self; // 记住当前 bridge，供精准注入使用
    @try {
        NSString *resp = fjStringify(value);
        // 【v4.3】绝不从回包抓 userId —— 收能量遍历的 userEnergy/bubbles/takeLook 会疯狂覆盖目标。
        // 目标只由当前页面 URL（viewDidAppear / BridgeURL）里的分享码 friendHome 决定。
        // 好友确认：contactsDicArray 里 isMyFriend=1 且 userID=已锁定目标（针对本次对象）
        // 【v6.5】确认好友后只提示、不跳转 —— 跳不跳由用户点按钮决定
        if (sFJTargetLocked && sFJPendingUserId.length && fjIsFriendConfirmed(resp, sFJPendingUserId)) {
            if (!sFJFriendFound) {
                sFJFriendFound = YES;
                fjRecord([NSString stringWithFormat:@"[好友] ✅ 目标 %@ 已是好友，可以点按钮进森林了", sFJPendingUserId]);
                // 【v10.7】加好友成功（或已是好友）后自动跳对方蚂蚁森林；悬浮绿色按钮仍保留可手动点
                NSString *uidNow = [sFJPendingUserId copy];
                BOOL needAutoJump = (fjAutoAddEnabled() && !(sFJAutoJumpedFor && [sFJAutoJumpedFor isEqualToString:uidNow]));
                if (needAutoJump) {
                    sFJAutoJumpedFor = uidNow;
                    fjStopStage1Timer();
                    fjRecord(@"[v10.7] 好友已加上，1.2s 后自动进入对方蚂蚁森林");
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    fjRefreshButtonLook();
                    fjToast(needAutoJump ? @"好友已加上 ✅ 正在进入对方森林…" : @"好友已加上 ✅ 点绿色箭头进对方森林");
                    UINotificationFeedbackGenerator *n = [[UINotificationFeedbackGenerator alloc] init];
                    [n notificationOccurred:UINotificationFeedbackTypeSuccess];
                });
                if (needAutoJump) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (![uidNow isEqualToString:sFJPendingUserId]) return;
                        if (!fjAutoAddEnabled()) return;
                        fjJumpToFriendHome();
                    });
                }
            }
        }
    } @catch (NSException *e) {}
    if (origFJTransform) return origFJTransform(self, _cmd, value);
    return value;
}

#pragma mark - 【v10.0-probe】原生网络层抓包（NSURLSession）
// 只读记录，不影响原请求：URL/body 里含加好友关键词时才记录，上限 50 条。
static IMP sFJOrigDataTaskComp = NULL;
static IMP sFJOrigDataTask = NULL;
static NSInteger sFJNetLogCount = 0;

static void fjLogNetRequest(NSURLRequest *req, NSString *tag) {
    if (!req || sFJNetLogCount >= 80) return;
    @try {
        NSString *u = req.URL.absoluteString ?: @"";
        if (fjIsReportURL(u)) return;   // 【v11.0】忽略我们自己的日志上报请求
        NSString *m = req.HTTPMethod ?: @"GET";
        NSData *b = req.HTTPBody;
        NSString *bs = @"";
        if (b.length) bs = [[NSString alloc] initWithData:b encoding:NSUTF8StringEncoding] ?: @"";
        NSString *all = [NSString stringWithFormat:@"%@ %@ %@", m, u, bs];
        BOOL hit = fjProbeHasFriendKey(all);
        // 【v10.2】资料页阶段：POST/带 body 的请求全记（加好友接口大概率是 POST RPC），过滤静态资源
        if (!hit) {
            if (!sFJProfileProbeOn) return;
            if (!(b.length > 0 || [m isEqualToString:@"POST"])) return;
            if ([u rangeOfString:@"alipayobjects.com"].location != NSNotFound) return;
        }
        sFJNetLogCount++;
        fjRecord([NSString stringWithFormat:@"[抓包][网络] %@ %@ %@ body=%@",
                  tag, m, u.length > 150 ? [u substringToIndex:150] : u, bs.length > 120 ? [bs substringToIndex:120] : bs]);
    } @catch (NSException *e) {}
}

static id fjHookedDataTaskComp(id self, SEL _cmd, NSURLRequest *req,
                               void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    fjLogNetRequest(req, @"session-cb");
    if (!sFJOrigDataTaskComp) return nil;
    return ((id (*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))sFJOrigDataTaskComp)(self, _cmd, req, cb);
}

static id fjHookedDataTask(id self, SEL _cmd, NSURLRequest *req) {
    fjLogNetRequest(req, @"session");
    if (!sFJOrigDataTask) return nil;
    return ((id (*)(id, SEL, NSURLRequest *))sFJOrigDataTask)(self, _cmd, req);
}

// 【v10.3-probe】覆盖其它网络入口：NSURLSessionTask resume（所有 session task，含 uploadTask）、NSURLConnection 三件套
static IMP sFJOrigTaskResume = NULL;
static void fjHookedTaskResume(id self, SEL _cmd) {
    @try {
        if (sFJProfileProbeOn) {
            NSURLRequest *req = nil;
            @try { req = [self valueForKey:@"originalRequest"]; } @catch (NSException *e) {}
            if (![req isKindOfClass:NSURLRequest.class]) {
                @try { req = [self valueForKey:@"currentRequest"]; } @catch (NSException *e) {}
            }
            if ([req isKindOfClass:NSURLRequest.class]) fjLogNetRequest(req, @"task-resume");
        }
    } @catch (NSException *e) {}
    if (sFJOrigTaskResume) ((void (*)(id, SEL))sFJOrigTaskResume)(self, _cmd);
}

static IMP sFJOrigConnAsync = NULL;
static void fjHookedConnAsync(id self, SEL _cmd, NSURLRequest *req, NSOperationQueue *q,
                              void (^cb)(NSURLResponse *, NSData *, NSError *)) {
    fjLogNetRequest(req, @"conn-async");
    if (sFJOrigConnAsync) {
        ((void (*)(id, SEL, NSURLRequest *, NSOperationQueue *,
                  void (^)(NSURLResponse *, NSData *, NSError *)))sFJOrigConnAsync)(self, _cmd, req, q, cb);
    }
}

static IMP sFJOrigConnSync = NULL;
static NSData *fjHookedConnSync(id self, SEL _cmd, NSURLRequest *req,
                                NSURLResponse * __autoreleasing *resp, NSError * __autoreleasing *err) {
    fjLogNetRequest(req, @"conn-sync");
    if (sFJOrigConnSync) {
        return ((NSData *(*)(id, SEL, NSURLRequest *,
                             NSURLResponse * __autoreleasing *, NSError * __autoreleasing *))sFJOrigConnSync)(self, _cmd, req, resp, err);
    }
    return nil;
}

static IMP sFJOrigConnDelegate = NULL;
static id fjHookedConnDelegate(id self, SEL _cmd, NSURLRequest *req, id delegate) {
    fjLogNetRequest(req, @"conn-delegate");
    if (sFJOrigConnDelegate) {
        return ((id (*)(id, SEL, NSURLRequest *, id))sFJOrigConnDelegate)(self, _cmd, req, delegate);
    }
    return nil;
}

static NSInteger sFJNavLogCount = 0;
static void fjDoFlushMessageQueue(id self, SEL _cmd, id msg, id url) {
    sFJCurrentBridge = self;
    @try {
        NSString *urlStr = fjStringify(url);
        // 【v10.9】页面复用导致 viewDidAppear 没触发时，靠 BridgeURL 也能识别新扫码并清缓存
        fjHandleScanLandingURL(urlStr);
        // 【v4.3】BridgeURL 是当前打开的页面 URL，可靠；走严格函数（带 fxyoushangjiao 约束）
        fjUpdateTargetFromPageURL(urlStr);
        // msgStr 里可能含多个 pushWindow（含收能量遍历），不从中抓 userId，避免污染目标
        // 【v7.0-probe】抓 JS→原生里"非查询"调用（加好友接口就在这里）
        fjProbeOutgoingMsg(msg);
        // 【v10.1-probe】监听 pushWindow：friendHome「加好友」按钮实际只做 pushWindow 到个人主页(appId=20000166)
        @try {
            NSString *rawMsg = fjStringify(msg);
            if ([rawMsg rangeOfString:@"pushWindow"].location != NSNotFound && sFJNavLogCount < 20) {
                sFJNavLogCount++;
                fjRecord([NSString stringWithFormat:@"[抓包][nav] pushWindow 消息: %@", rawMsg.length > 400 ? [rawMsg substringToIndex:400] : rawMsg]);
            }
            if ([rawMsg rangeOfString:@"20000166"].location != NSNotFound ||
                [rawMsg rangeOfString:@"actionType=profile"].location != NSNotFound ||
                [rawMsg rangeOfString:@"stranger_to_profile"].location != NSNotFound) {
                fjProbeStartProfileProbe(@"pushWindow profile");
            }
        } @catch (NSException *e) {}
        // 【v7.0-probe】进入对方森林页后，开启 DOM/点击取证
        if (sFJTargetLocked && sFJPendingShareId.length &&
            [urlStr containsString:@"friendHome.html"] && [urlStr containsString:@"fxyoushangjiao"]) {
            fjProbeBegin(self, sFJPendingShareId);
        }
        // 【v10.0-probe】节流重装 H5 抓包 hook（覆盖页面刷新/跳转后的新 document）
        if (sFJTargetLocked && [urlStr containsString:@"friendHome.html"]) {
            NSInteger now = (NSInteger)[[NSDate date] timeIntervalSince1970];
            if (now != sFJLastHookInstallAt) {
                sFJLastHookInstallAt = now;
                fjProbeInstallNetHook(self);
            }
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
        fjRecord(@"🚀 加好友插件 v11.1 已加载（关键日志上报，抓包噪音仅留本地）");

        // 【v10.0-probe】不再注入触摸，也不再 hook hitTest（v9.3 的那行安装已移除，源码保留备查）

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

        // 【v11.0】hook 前保存原始 dataTask IMP 供日志上报专用（绕过所有抓包 hook，避免递归）
        if (!sFJReportOrigDataTask) {
            sFJReportOrigDataTask = class_getMethodImplementation([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:));
        }
        // 【v10.0-probe】原生网络层抓包（只读记录，不改行为）+ H5 抓包日志读取定时器
        fjHook([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:), (IMP)fjHookedDataTaskComp, &sFJOrigDataTaskComp);
        fjHook([NSURLSession class], @selector(dataTaskWithRequest:), (IMP)fjHookedDataTask, &sFJOrigDataTask);
        // 【v10.3-probe】补网络入口：NSURLSessionTask resume（覆盖所有 task/uploadTask）+ NSURLConnection 类方法
        fjHook([NSURLSessionTask class], @selector(resume), (IMP)fjHookedTaskResume, &sFJOrigTaskResume);
        Class connMeta = object_getClass([NSURLConnection class]);
        if (connMeta) {
            fjHook(connMeta, @selector(sendAsynchronousRequest:queue:completionHandler:), (IMP)fjHookedConnAsync, &sFJOrigConnAsync);
            fjHook(connMeta, @selector(sendSynchronousRequest:returningResponse:error:), (IMP)fjHookedConnSync, &sFJOrigConnSync);
            fjHook(connMeta, @selector(connectionWithRequest:delegate:), (IMP)fjHookedConnDelegate, &sFJOrigConnDelegate);
        }
        // 【v10.1-probe】被动记录用户在资料页的点击位置/控件（不拦截、不修改事件）
        fjHook([UIWindow class], @selector(sendEvent:), (IMP)fjHookedSendEvent, &sFJOrigSendEvent);
        // 【v10.4-probe】hook Falcon 底栏原生手势处理入口 CKPView.oneTapGesture:
        Class ckpCls0 = NSClassFromString(@"CKPView");
        if (ckpCls0) fjHook(ckpCls0, NSSelectorFromString(@"oneTapGesture:"), (IMP)fjHookedOneTapGesture, &sFJOrigOneTap);
        fjStartNetLogTimer();
        fjStartReportTimer();   // 【v11.0】日志自动上报定时器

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
                        // 【v6.4】单击=一键跳转；长按=看日志
                        [button addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) { fjQuickJump(); }] forControlEvents:UIControlEventTouchUpInside];
                        CGFloat sx = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonXKey];
                        CGFloat sy = [[NSUserDefaults standardUserDefaults] floatForKey:FJButtonYKey];
                        if (sx > 0 && sy > 0) button.center = CGPointMake(sx * win.bounds.size.width, sy * win.bounds.size.height);
                        Class wc = win.class;
                        if (!class_getInstanceMethod(wc, @selector(fjHandlePan:))) {
                            class_addMethod(wc, @selector(fjHandlePan:), (IMP)fjHandlePan, "v@:@");
                        }
                        if (!class_getInstanceMethod(wc, @selector(fjHandleLongPress:))) {
                            class_addMethod(wc, @selector(fjHandleLongPress:), (IMP)fjHandleLongPress, "v@:@");
                        }
                        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:win action:@selector(fjHandlePan:)];
                        [button addGestureRecognizer:pan];
                        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:win action:@selector(fjHandleLongPress:)];
                        lp.minimumPressDuration = 0.55;
                        [button addGestureRecognizer:lp];
                        fjRefreshButtonLook();
                    }
                }
            });
        }];

        NSLog(@"[FriendJump] v11.1 installed (key-log-only upload).");
    }
}
