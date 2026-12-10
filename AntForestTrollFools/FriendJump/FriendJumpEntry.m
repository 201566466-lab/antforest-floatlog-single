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

#pragma mark - 可设置项（v5.0）
// 全部走独立 key，绝不复用全能版的 waterEnergyId/waterReminderEnabled，避免与全能版互相污染
static NSString * const FJAutoJumpKey      = @"FJAutoJumpEnabled";       // 加好友后自动进入对方森林
static NSString * const FJAutoWaterKey     = @"FJAutoWaterEnabled";      // 进入后自动浇水
static NSString * const FJWaterEnergyIdKey = @"FJWaterEnergyId";         // 39=10g 40=18g 41=33g 42=66g
static NSString * const FJWaterTimesKey    = @"FJWaterTimes";            // 每人浇水次数 1~3
static NSString * const FJWaterRemindKey   = @"FJWaterReminderEnabled";  // 浇水提醒（提醒TA来收）
static NSInteger const FJDefaultEnergyId = 42;  // 默认 66g
static NSInteger const FJDefaultTimes    = 3;   // 默认 3 次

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
static id sFJCurrentBridge = nil;          // 最近活跃的 bridge（用于精准定位当前 webview 注入）
static BOOL sFJTargetLocked = NO;          // 目标是否已锁定。锁定后任何回包/URL 都不得覆盖，直到新扫码会话

#pragma mark - 已有好友资料页（v5.2）：手动点按钮进对方森林，不自动跳
static NSString *sFJProfileUserId = nil;   // 当前打开的「好友资料页」上的好友 userId
static NSString *sFJProfileURL = nil;      // 资料页原始 URL（仅用于日志/排查）

#pragma mark - 自动浇水状态（v5.0，全部独立，状态机与全能版隔离）
static BOOL sFJWaterRunning = NO;
static BOOL sFJWaterAwaitingHome = NO;
static BOOL sFJWaterAwaitingLimit = NO;
static BOOL sFJWaterAwaitingTransfer = NO;
static NSUInteger sFJWaterToken = 0;       // 超时回调防串台
static NSUInteger sFJWaterRetry = 0;
static NSUInteger sFJWaterTransferRetry = 0;
static NSString *sFJWaterBizNo = nil;      // 好友主页凭据
static NSString *sFJWaterTarget = nil;     // 本次浇水对象（刚加的这位）
static NSUInteger sFJWaterDone = 0;        // 本次已成功次数
static NSUInteger sFJWaterWanted = 3;      // 本次目标次数
static NSInteger sFJWaterEnergyId = 42;    // 39=10g 40=18g 41=33g 42=66g
static BOOL sFJWaterRemind = YES;          // 是否提醒对方来收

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
    NSInteger epoch;
    @synchronized (sFJLogs) {
        if ([sFJSeen containsObject:text]) return;
        [sFJSeen addObject:text];
        [sFJLogs addObject:[NSString stringWithFormat:@"[%@] %@", fjNow(), text]];
        while (sFJLogs.count > FJMaxLogs) [sFJLogs removeObjectAtIndex:0];
        epoch = sFJLogWriteEpoch;
    }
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

#pragma mark - 自动浇水（v5.0）：配置读取 / 回包解析 / RPC 发送

// 读取配置项（带默认值，存 NSUserDefaults）
static NSInteger fjWaterEnergyId(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSInteger v = [d objectForKey:FJWaterEnergyIdKey] ? [d integerForKey:FJWaterEnergyIdKey] : FJDefaultEnergyId;
    return (v >= 39 && v <= 42) ? v : FJDefaultEnergyId;
}
static NSInteger fjWaterTimes(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSInteger v = [d objectForKey:FJWaterTimesKey] ? [d integerForKey:FJWaterTimesKey] : FJDefaultTimes;
    return MAX(1, MIN(3, v));
}
static BOOL fjAutoWaterEnabled(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:FJAutoWaterKey] ? [d boolForKey:FJAutoWaterKey] : YES;
}
static BOOL fjAutoJumpEnabled(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:FJAutoJumpKey] ? [d boolForKey:FJAutoJumpKey] : YES;
}
static BOOL fjWaterRemindEnabled(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:FJWaterRemindKey] ? [d boolForKey:FJWaterRemindKey] : YES;
}
static NSInteger fjGramsForEnergyId(NSInteger eid) {
    switch (eid) {
        case 40: return 18;
        case 41: return 33;
        case 42: return 66;
        default: return 10;
    }
}

// 安全的 JSON 序列化（顶层为容器，避免 NSString 顶层抛异常）
static NSString *fjWaterJSON(id value) {
    @try {
        if (![NSJSONSerialization isValidJSONObject:value]) return nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
        return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    } @catch (NSException *e) { return nil; }
}

// 递归查找字段（回包可能多层嵌套）
static id fjFindValue(id value, NSString *key, NSUInteger depth) {
    if (depth > 8 || !key) return nil;
    if ([value isKindOfClass:NSDictionary.class]) {
        id direct = ((NSDictionary *)value)[key];
        if (direct) return direct;
        for (id child in ((NSDictionary *)value).allValues) {
            id found = fjFindValue(child, key, depth + 1);
            if (found) return found;
        }
    } else if ([value isKindOfClass:NSArray.class]) {
        for (id child in (NSArray *)value) {
            id found = fjFindValue(child, key, depth + 1);
            if (found) return found;
        }
    }
    return nil;
}
static BOOL fjWaterRespSucceeded(id value) {
    id success = fjFindValue(value, @"success", 0);
    if ([success respondsToSelector:@selector(boolValue)] && [success boolValue]) return YES;
    id result = fjFindValue(value, @"resultCode", 0);
    if ([result isKindOfClass:NSString.class] && [result caseInsensitiveCompare:@"SUCCESS"] == NSOrderedSame) return YES;
    result = fjFindValue(value, @"result", 0);
    return [result respondsToSelector:@selector(integerValue)] && [result integerValue] == 1;
}
static NSString *fjWaterRespCode(id value) {
    id code = fjFindValue(value, @"resultCode", 0);
    return [code isKindOfClass:NSString.class] ? [(NSString *)code uppercaseString] : @"";
}

// 浇水每日次数（独立 key，避免与全能版 waterDailyCounts 冲突）
static NSString *fjWaterTodayKey(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"yyyy-MM-dd";
    return [f stringFromDate:NSDate.date];
}
static NSMutableDictionary<NSString *, NSNumber *> *fjWaterDailyCounts(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *today = fjWaterTodayKey();
    if (![[d stringForKey:@"fjWaterDailyDate"] isEqualToString:today]) {
        [d setObject:today forKey:@"fjWaterDailyDate"];
        [d setObject:@{} forKey:@"fjWaterDailyCounts"];
    }
    NSDictionary *saved = [d dictionaryForKey:@"fjWaterDailyCounts"] ?: @{};
    return saved.mutableCopy;
}
static void fjSaveWaterDailyCounts(NSDictionary *counts) {
    [NSUserDefaults.standardUserDefaults setObject:counts forKey:@"fjWaterDailyCounts"];
}

// 发送浇水 RPC（复用全能版已验证的 handlerName:rpc 通道）
static void fjWaterSendRPC(NSString *operation, NSDictionary *body) {
    id bridge = sFJCurrentBridge;
    if (!bridge || ![bridge respondsToSelector:@selector(_doFlushMessageQueue:url:)]) {
        fjRecord(@"[浇水] H5 Bridge 未连接，放弃发送");
        return;
    }
    NSString *ts = [NSString stringWithFormat:@"%ld", (long)(NSDate.date.timeIntervalSince1970 * 1000)];
    // 【v5.1】提醒类 RPC 用独立前缀，回包不再进浇水状态机，避免迟到的提醒回包被当成
    // 好友主页凭据(bizNo)串台，导致第 2/3 次浇水用错 bizNo 被服务端拒绝。
    BOOL isRemind = [operation rangeOfString:@"waterReminder"].location != NSNotFound;
    NSString *prefix = isRemind ? @"fjremind" : @"fjwater";
    NSString *callback = [NSString stringWithFormat:@"%@_%@.%u", prefix, ts, arc4random_uniform(1000000)];
    NSDictionary *data = @{
        @"handlerName": @"rpc",
        @"data": @{
            @"operationType": operation,
            @"headers": @{ @"source": @"chInfo_ch_appcenter__chsub_9patch", @"ags-source": @"chInfo_ch_appcenter__chsub_9patch" },
            @"requestData": @[body],
            @"getResponse": @YES
        },
        @"callbackId": callback
    };
    NSString *queue = fjWaterJSON(@[data]);
    if (!queue.length) { fjRecord(@"[浇水] 请求编码失败"); return; }
    NSString *url = @"https://render.alipay.com/p/yuyan/180020010001247580/home.html?caprMode=sync&__webview_options__=bc%3D3194732";
    ((void (*)(id, SEL, id, id))objc_msgSend)(bridge, @selector(_doFlushMessageQueue:url:), queue, url);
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
    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
    if (![uid isEqualToString:sFJPendingUserId]) {
        sFJPendingUserId = uid;
        sFJFriendFound = NO;
        @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; } // 换人后允许重新跳
        fjRecord([NSString stringWithFormat:@"[目标] 🎯 锁定对方 userId=%@", uid]);
    }
    NSString *sid = fjQueryValue(urlStr, @"shareId");
    if (sid.length) sFJPendingShareId = sid;
    // 【v4.3】保存支付宝拼好的完整 URL（含正确编码的 shareId/userId），跳转时原样 push
    sFJPendingHomeURL = urlStr;
    sFJPendingAt = [[NSDate date] timeIntervalSince1970];
    sFJTargetLocked = YES;
}

// 【v5.2】已有好友资料页：从当前页面 URL 抓 userId，只用于「手动点按钮」，绝不自动跳。
// 排除森林页/扫码页，避免把收能量遍历或分享码对象误当成资料页好友。
static void fjUpdateProfileTargetFromURL(NSString *urlStr) {
    if (!urlStr.length) return;
    // BridgeURL 走 fjStringify，可能带 JSON 引号；先剥掉再解析 query
    if (urlStr.length > 2 && [urlStr hasPrefix:@"\""] && [urlStr hasSuffix:@"\""]) {
        urlStr = [urlStr substringWithRange:NSMakeRange(1, urlStr.length - 2)];
    }
    NSString *low = urlStr.lowercaseString;
    if ([low containsString:@"friendhome.html"]) return;
    if ([low containsString:@"fxyoushangjiao"]) return;
    if ([low containsString:@"/antforest/"]) return;
    NSString *uid = fjQueryValue(urlStr, @"userId") ?: fjQueryValue(urlStr, @"user_id") ?: fjQueryValue(urlStr, @"uid");
    if (!uid.length) return;
    // 支付宝 userId 基本都是 2088 开头的 16~20 位数字，明显不符的不认
    BOOL digits = YES;
    for (NSInteger i = 0; i < uid.length; i++) {
        unichar c = [uid characterAtIndex:i];
        if (c < '0' || c > '9') { digits = NO; break; }
    }
    if (!digits || uid.length < 8 || uid.length > 24) return;
    if (![uid isEqualToString:sFJProfileUserId]) {
        sFJProfileUserId = [uid copy];
        sFJProfileURL = [urlStr copy];
        fjRecord([NSString stringWithFormat:@"[资料页] 👤 识别到好友 userId=%@（手动点按钮进森林，不会自动跳）", uid]);
    }
}

// 面板用：当前可用的手动目标（分享码对象优先，否则用资料页好友）
static NSString *fjManualTargetUserId(void) {
    return sFJPendingUserId.length ? sFJPendingUserId : sFJProfileUserId;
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
static void fjScheduleAutoWater(NSString *uid); // 前向声明：跳转成功后触发自动浇水

static void fjJumpToFriendHome(void) {
    NSString *friendId = sFJPendingUserId;
    NSString *shareId = sFJPendingShareId;
    if (!friendId.length) {
        fjRecord(@"[跳转] 未识别到对方 userId，跳过");
        return;
    }
    // 窗口有效性：分享码记录超过 15 分钟不跳（避免误触发旧数据；加好友操作可能较慢，放宽到 15 分钟）
    if (sFJPendingAt > 0 && [[NSDate date] timeIntervalSince1970] - sFJPendingAt > 900) {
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
        fjScheduleAutoWater(friendId);
        return;
    }
    if (fjIsProtectedPage(curUrl)) {
        fjRecord([NSString stringWithFormat:@"[跳转] 当前是受保护页面(能量雨/PK)，放弃跳转：%@", curUrl]);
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
    if (!webview) {
        fjRecord(@"[跳转] 未定位到当前 webview，放弃（绝不遍历全 App）");
        return;
    }
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, nil);
    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys addObject:key]; }
    fjRecord([NSString stringWithFormat:@"[跳转] ✅ 已跳转对方森林 userId=%@ shareId=%@", friendId, shareId ?: @"(无)"]);
    // 【v5.0】跳进对方森林后自动浇水（延迟 2.5s 等页面/bridge 就绪）
    fjScheduleAutoWater(friendId);
}

static void fjScheduleAutoWater(NSString *uid); // 前向声明（下面定义）

// 【v5.2】已有好友：从资料页手动进对方森林，不依赖分享码/shareId，不自动跳。
// URL 用森林页固定入口 + 资料页识别到的 userId（分享码只是来源参数，普通入口不需要）。
static void fjJumpToProfileFriend(void) {
    NSString *uid = sFJProfileUserId;
    if (!uid.length) {
        fjRecord(@"[资料页] 未识别到好友 userId，请先打开这位好友的资料页再点按钮");
        return;
    }
    id controller = nil;
    id contentView = [sFJCurrentBridge respondsToSelector:@selector(contentView)] ? ((id (*)(id, SEL))objc_msgSend)(sFJCurrentBridge, @selector(contentView)) : nil;
    for (NSString *name in @[@"rvkViewController", @"psdViewController"]) {
        SEL sel = NSSelectorFromString(name);
        if ([contentView respondsToSelector:sel]) { controller = ((id (*)(id, SEL))objc_msgSend)(contentView, sel); if (controller) break; }
    }
    NSString *curUrl = fjURLFromController(controller).absoluteString ?: @"";
    if (fjAlreadyOnFriendHome(curUrl, uid)) {
        fjRecord([NSString stringWithFormat:@"[资料页] 已在 %@ 的森林，直接浇水", uid]);
        fjScheduleAutoWater(uid);
        return;
    }
    if (fjIsProtectedPage(curUrl)) {
        fjRecord(@"[资料页] 当前是受保护页面(能量雨/PK)，放弃跳转");
        return;
    }
    NSString *url = [NSString stringWithFormat:
        @"https://render.alipay.com/p/yuyan/180020010001247580/friendHome.html?caprMode=sync&source=ANTFOREST&userId=%@", uid];
    NSString *escaped = [url stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    NSString *js = [NSString stringWithFormat:
        @"(()=>{try{if(window.AlipayJSBridge&&window.AlipayJSBridge.call){"
        "window.AlipayJSBridge.call('pushWindow',{url:'%@',animated:true});"
        "}}catch(e){console.log('FriendJump err',e);}})();", escaped];
    id webview = fjWebViewForBridge(sFJCurrentBridge);
    if (!webview) {
        fjRecord(@"[资料页] 未定位到当前 webview，放弃（不遍历全 App）");
        return;
    }
    SEL evaluate = @selector(evaluateJavaScript:completionHandler:);
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(webview, evaluate, js, nil);
    fjRecord([NSString stringWithFormat:@"[资料页] ✅ 已跳转好友森林 userId=%@", uid]);
    fjScheduleAutoWater(uid);
}

#pragma mark - 自动浇水状态机（queryFriendHome → queryMiscInfo → transferEnergy ×N → waterReminder）

static void fjWaterStartForTarget(NSString *uid);

// 跳转完成后，延迟启动自动浇水（等对方森林页面加载、bridge 就绪）
static void fjScheduleAutoWater(NSString *uid) {
    if (!fjAutoWaterEnabled()) return;
    if (!uid.length) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        fjWaterStartForTarget(uid);
    });
}

static void fjWaterFinish(NSString *status) {
    if (status.length) fjRecord([NSString stringWithFormat:@"[浇水] 结束：%@", status]);
    sFJWaterRunning = NO;
    sFJWaterAwaitingHome = sFJWaterAwaitingLimit = sFJWaterAwaitingTransfer = NO;
    sFJWaterToken++;
    sFJWaterBizNo = nil;
}

static void fjWaterRequestHome(void);
static void fjWaterRequestLimit(void);
static void fjWaterTransferOnce(void);

static void fjWaterStartForTarget(NSString *uid) {
    if (!uid.length) return;
    if (!fjAutoWaterEnabled()) { fjRecord(@"[浇水] 自动浇水开关关闭，跳过"); return; }
    if (sFJWaterRunning) { fjRecord(@"[浇水] 已有浇水任务进行中，跳过"); return; }
    if (!sFJCurrentBridge) { fjRecord(@"[浇水] 当前无可用 Bridge，跳过"); return; }
    NSInteger doneToday = fjWaterDailyCounts()[uid].integerValue;
    NSInteger want = fjWaterTimes();
    NSInteger remain = want - doneToday;
    if (remain <= 0) {
        fjRecord([NSString stringWithFormat:@"[浇水] %@ 今日已浇满 %ld 次，跳过", uid, (long)want]);
        return;
    }
    sFJWaterTarget = uid.copy;
    sFJWaterWanted = (NSUInteger)remain;
    sFJWaterDone = 0;
    sFJWaterRetry = 0;
    sFJWaterTransferRetry = 0;
    sFJWaterEnergyId = fjWaterEnergyId();
    sFJWaterRemind = fjWaterRemindEnabled();
    sFJWaterRunning = YES;
    fjRecord([NSString stringWithFormat:@"[浇水] 🚰 开始：对方=%@，%ld g × %ld 次（提醒=%@，仅第1次附带）",
              uid, (long)fjGramsForEnergyId(sFJWaterEnergyId), (long)remain, sFJWaterRemind ? @"开" : @"关"]);
    fjWaterRequestHome();
}

// 1) queryFriendHomePage → 拿 bizNo
static void fjWaterRequestHome(void) {
    NSUInteger token = ++sFJWaterToken;
    sFJWaterAwaitingHome = YES;
    sFJWaterAwaitingLimit = sFJWaterAwaitingTransfer = NO;
    NSDictionary *body = @{
        @"userId": sFJWaterTarget ?: @"",
        @"version": @"20241025",
        @"source": @"chInfo_ch_appcenter__chsub_9patch",
        @"fromAct": @"TAKE_LOOK",
        @"configVersionMap": @{ @"wateringBubbleConfig": @"0" },
        @"skipWhackMole": @NO,
        @"activityParam": @{},
        @"currentEnergy": @99999999,
        @"currentVitalityAmount": @8888888
    };
    fjWaterSendRPC(@"alipay.antforest.forest.h5.queryFriendHomePage", body);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!sFJWaterRunning || token != sFJWaterToken || !sFJWaterAwaitingHome) return;
        if (sFJWaterRetry++ == 0) { fjWaterRequestHome(); return; }
        fjWaterFinish(@"好友主页回包超时，已跳过");
    });
}

// 2) queryMiscInfo waterLimit → 校验限额
static void fjWaterRequestLimit(void) {
    NSUInteger token = ++sFJWaterToken;
    sFJWaterAwaitingHome = NO;
    sFJWaterAwaitingLimit = YES;
    sFJWaterRetry = 0;
    NSDictionary *body = @{
        @"queryBizType": @"waterLimit",
        @"source": @"SELF_HOME",
        @"targetUserId": sFJWaterTarget ?: @"",
        @"version": @"20230501"
    };
    fjWaterSendRPC(@"alipay.antforest.forest.h5.queryMiscInfo", body);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!sFJWaterRunning || token != sFJWaterToken || !sFJWaterAwaitingLimit) return;
        if (sFJWaterRetry++ == 0) { fjWaterRequestLimit(); return; }
        fjWaterFinish(@"浇水限额回包超时，已跳过");
    });
}

// 3) transferEnergy → 真正浇水（提醒开关写进 extInfo）
static void fjWaterTransferOnce(void) {
    NSUInteger token = ++sFJWaterToken;
    sFJWaterAwaitingLimit = NO;
    sFJWaterAwaitingTransfer = YES;
    NSDictionary *extInfo;
    // 【v5.3 回退】恢复全能版验证过的逻辑：每次浇水都带完整提醒参数。
    // v5.1 曾改成"只第1次带"，结果对方收不到提醒，已回退到与全能版完全一致。
    BOOL withRemind = sFJWaterRemind;
    if (withRemind) {
        extInfo = @{
            @"sendChat": @"true", @"sendMsg": @"true", @"remind": @"true",
            @"remindCollect": @"true", @"notice": @"true", @"remindFriend": @"true",
            @"fillMsg": @"true", @"waterRemind": @"true",
            @"remindText": @"提醒TA来收（7天不收会退回）"
        };
    } else {
        extInfo = @{ @"sendChat": @"false", @"remind": @"false" };
    }
    NSString *extInfoStr = fjWaterJSON(extInfo) ?: @"{}";
    NSDictionary *body = @{
        @"bizNo": sFJWaterBizNo ?: @"",
        @"energyId": @(sFJWaterEnergyId),
        @"extInfo": extInfo,
        @"extInfoStr": extInfoStr,
        @"from": @"",
        @"source": @"chInfo_ch_appcenter__chsub_9patch",
        @"targetUser": sFJWaterTarget ?: @"",
        @"transferType": @"WATERING",
        @"version": @"20241025"
    };
    fjRecord([NSString stringWithFormat:@"[浇水] 请求第 %lu/%lu 次（提醒=%@）",
              (unsigned long)(sFJWaterDone + 1), (unsigned long)sFJWaterWanted,
              withRemind ? @"开" : @"关"]);
    fjWaterSendRPC(@"alipay.antforest.forest.h5.transferEnergy", body);
    fjWaterSendRPC(@"alipay.antmember.forest.h5.transferEnergy", body);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!sFJWaterRunning || token != sFJWaterToken || !sFJWaterAwaitingTransfer) return;
        if (sFJWaterTransferRetry++ == 0) {
            sFJWaterAwaitingTransfer = NO;
            sFJWaterRetry = 0;
            fjRecord(@"[浇水] 收取回包超时，重新获取凭据后重试");
            fjWaterRequestHome();
            return;
        }
        fjWaterFinish([NSString stringWithFormat:@"第 %lu 次浇水未确认，已跳过", (unsigned long)(sFJWaterDone + 1)]);
    });
}

// 由 fjTransformResponseData 调用：把回包喂给状态机
static void fjWaterHandleResponse(id args) {
    if (!sFJWaterRunning || ![args isKindOfClass:NSDictionary.class]) return;
    // 【v5.3】提醒回包：明确记录结果，但不喂给浇水状态机（避免串台）
    id cb = fjFindValue(args, @"callbackId", 0);
    BOOL isRemindResp = ([cb isKindOfClass:NSString.class] && [(NSString *)cb hasPrefix:@"fjremind"])
                     || fjFindValue(args, @"totalCountByDay", 0) != nil;
    if (isRemindResp) {
        fjRecord([NSString stringWithFormat:@"[浇水] 🔔 提醒接口回包：%@（totalCountByDay=%@）",
                  fjWaterRespSucceeded(args) ? @"成功" : @"失败",
                  fjFindValue(args, @"totalCountByDay", 0) ?: @"?"]);
        return;
    }
    if (sFJWaterAwaitingHome) {
        id bizNo = fjFindValue(args, @"bizNo", 0);
        if (![bizNo isKindOfClass:NSString.class] || ![(NSString *)bizNo length]) return;
        sFJWaterBizNo = [(NSString *)bizNo copy];
        fjRecord(@"[浇水] 已获取好友主页凭据");
        fjWaterRequestLimit();
        return;
    }
    if (sFJWaterAwaitingLimit) {
        if (!fjFindValue(args, @"waterLimit", 0)) return;
        fjRecord(@"[浇水] 已通过浇水限额校验");
        fjWaterTransferOnce();
        return;
    }
    if (!sFJWaterAwaitingTransfer) return;
    if (!fjWaterRespSucceeded(args)) {
        NSString *code = fjWaterRespCode(args);
        if ([code isEqualToString:@"WATERING_TIMES_LIMIT"]) {
            NSMutableDictionary *counts = fjWaterDailyCounts();
            counts[sFJWaterTarget] = @3;
            fjSaveWaterDailyCounts(counts);
            fjWaterFinish(@"服务端确认今日已浇满 3 次");
            return;
        }
        if ([code isEqualToString:@"WATER_NOT_GET_LOCK"] || [code isEqualToString:@"PARAM_ILLEGAL"]) {
            sFJWaterAwaitingTransfer = NO;
            sFJWaterToken++;
            if (sFJWaterTransferRetry++ == 0) {
                NSTimeInterval delay = [code isEqualToString:@"WATER_NOT_GET_LOCK"] ? 2.0 : 1.5;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (sFJWaterRunning && !sFJWaterAwaitingHome && !sFJWaterAwaitingLimit && !sFJWaterAwaitingTransfer) {
                        fjWaterRequestHome();
                    }
                });
                return;
            }
            fjWaterFinish([NSString stringWithFormat:@"浇水被服务端拒绝（%@）", code]);
            return;
        }
        return;
    }
    // 成功一次
    sFJWaterAwaitingTransfer = NO;
    sFJWaterRetry = 0;
    sFJWaterTransferRetry = 0;
    sFJWaterDone++;
    NSMutableDictionary *counts = fjWaterDailyCounts();
    counts[sFJWaterTarget] = @([counts[sFJWaterTarget] integerValue] + 1);
    fjSaveWaterDailyCounts(counts);
    fjRecord([NSString stringWithFormat:@"[浇水] ✅ 成功 %lu/%lu，%ld g",
              (unsigned long)sFJWaterDone, (unsigned long)sFJWaterWanted, (long)fjGramsForEnergyId(sFJWaterEnergyId)]);
    // 【v5.3 回退】提醒对方来收：与全能版完全一致，每成功一次都发一次提醒接口
    if (sFJWaterRemind && sFJWaterTarget.length) {
        fjWaterSendRPC(@"alipay.antmember.forest.h5.waterReminder", @{
            @"targetUserId": sFJWaterTarget,
            @"bizType": @"WATERING",
            @"source": @"chInfo_ch_appcenter__chsub_9patch",
            @"version": @"20230501"
        });
        fjRecord(@"[浇水] 🔔 已提醒对方来收（7 天不收会退回）");
    }
    if (sFJWaterDone >= sFJWaterWanted) {
        fjWaterFinish(@"本次完成");
    } else {
        // 提醒开启时多留 0.7s，让提醒回包先落地再进入下一次取凭据
        NSTimeInterval gap = sFJWaterRemind ? 2.2 : 1.5;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gap * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (sFJWaterRunning) fjWaterRequestHome();
        });
    }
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
    // 【v4.3】面板顶部显示当前锁定目标，方便用户跳之前核对是不是刚加的那个人
    NSString *targetLine;
    if (sFJPendingUserId.length) {
        targetLine = [NSString stringWithFormat:@"🎯 当前锁定对方：%@\n（若不是你刚加的好友，请重新扫一次对方的分享码）\n\n————————————\n\n", sFJPendingUserId];
    } else {
        targetLine = @"⚠️ 尚未锁定对方：请先扫好友的蚂蚁森林分享码\n\n————————————\n\n";
    }
    NSString *logBody = logs.count ? [logs componentsJoinedByString:@"\n\n"] : @"（暂无记录。请扫好友的蚂蚁森林分享码并完成加好友，停留 2~3 秒后再点此按钮。）";
    NSString *body = [targetLine stringByAppendingString:logBody];

    UIView *mask = [[UIView alloc] initWithFrame:win.bounds];
    mask.tag = 942206;
    mask.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];

    CGFloat w = MIN(win.bounds.size.width - 32, 420);
    CGFloat h = MIN(win.bounds.size.height - 100, 680);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((win.bounds.size.width - w) / 2, (win.bounds.size.height - h) / 2, w, h)];
    card.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.16 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.35;
    card.layer.shadowRadius = 12;
    [mask addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, w - 100, 30)];
    title.text = @"🎯 加好友·进森林·浇水 v5.3";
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

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(14, 52, w - 28, h - 360)];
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

    // ===== 【v5.0】设置区：自动进入 / 自动浇水 / 提醒 / 克数 / 次数 =====
    CGFloat sy = h - 302;
    UIView *setBox = [[UIView alloc] initWithFrame:CGRectMake(14, sy, w - 28, 186)];
    setBox.backgroundColor = [UIColor colorWithRed:0.13 green:0.16 blue:0.23 alpha:1.0];
    setBox.layer.cornerRadius = 10;
    [card addSubview:setBox];

    UILabel *setTitle = [[UILabel alloc] initWithFrame:CGRectMake(12, 6, 130, 24)];
    setTitle.text = @"⚙️ 自动执行设置";
    setTitle.textColor = [UIColor colorWithRed:0.65 green:0.82 blue:1.0 alpha:1.0];
    setTitle.font = [UIFont boldSystemFontOfSize:13];
    [setBox addSubview:setTitle];

    // 开关工厂：点击即写 NSUserDefaults，标签实时反映状态
    UIButton * (^fjSwitch)(NSString *, NSString *, NSString *, BOOL) = ^UIButton *(NSString *text, NSString *key, NSString *onText, BOOL defOn) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        BOOL on = [NSUserDefaults.standardUserDefaults objectForKey:key] ? [NSUserDefaults.standardUserDefaults boolForKey:key] : defOn;
        b.tag = on ? 1 : 0;
        NSString *label = [NSString stringWithFormat:@"%@  %@", text, on ? onText : @"关"];
        [b setTitle:label forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:12];
        [b setTitleColor:on ? [UIColor colorWithRed:0.45 green:0.95 blue:0.55 alpha:1.0] : [UIColor lightGrayColor] forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithRed:0.20 green:0.24 blue:0.32 alpha:1.0];
        b.layer.cornerRadius = 8;
        return b;
    };
    // 用 __block 持有按钮引用，供 action 回调内改标题
    CGFloat swW = (w - 28 - 36) / 3.0;
    __block UIButton *jumpSw = fjSwitch(@"自动进入", FJAutoJumpKey, @"开", YES);
    jumpSw.frame = CGRectMake(12, 34, swW, 34);
    [jumpSw addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        BOOL on = ![NSUserDefaults.standardUserDefaults boolForKey:FJAutoJumpKey];
        [NSUserDefaults.standardUserDefaults setBool:on forKey:FJAutoJumpKey];
        [jumpSw setTitle:[NSString stringWithFormat:@"自动进入  %@", on ? @"开" : @"关"] forState:UIControlStateNormal];
        [jumpSw setTitleColor:on ? [UIColor colorWithRed:0.45 green:0.95 blue:0.55 alpha:1.0] : [UIColor lightGrayColor] forState:UIControlStateNormal];
    }] forControlEvents:UIControlEventTouchUpInside];
    [setBox addSubview:jumpSw];

    __block UIButton *waterSw = fjSwitch(@"自动浇水", FJAutoWaterKey, @"开", YES);
    waterSw.frame = CGRectMake(12 + swW + 6, 34, swW, 34);
    [waterSw addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        BOOL on = ![NSUserDefaults.standardUserDefaults boolForKey:FJAutoWaterKey];
        [NSUserDefaults.standardUserDefaults setBool:on forKey:FJAutoWaterKey];
        [waterSw setTitle:[NSString stringWithFormat:@"自动浇水  %@", on ? @"开" : @"关"] forState:UIControlStateNormal];
        [waterSw setTitleColor:on ? [UIColor colorWithRed:0.45 green:0.95 blue:0.55 alpha:1.0] : [UIColor lightGrayColor] forState:UIControlStateNormal];
    }] forControlEvents:UIControlEventTouchUpInside];
    [setBox addSubview:waterSw];

    __block UIButton *remindSw = fjSwitch(@"提醒TA收", FJWaterRemindKey, @"开", YES);
    remindSw.frame = CGRectMake(12 + (swW + 6) * 2, 34, swW, 34);
    [remindSw addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        BOOL on = ![NSUserDefaults.standardUserDefaults boolForKey:FJWaterRemindKey];
        [NSUserDefaults.standardUserDefaults setBool:on forKey:FJWaterRemindKey];
        [remindSw setTitle:[NSString stringWithFormat:@"提醒TA收  %@", on ? @"开" : @"关"] forState:UIControlStateNormal];
        [remindSw setTitleColor:on ? [UIColor colorWithRed:0.45 green:0.95 blue:0.55 alpha:1.0] : [UIColor lightGrayColor] forState:UIControlStateNormal];
    }] forControlEvents:UIControlEventTouchUpInside];
    [setBox addSubview:remindSw];

    // 克数选择：10 / 18 / 33 / 66 g（默认 66）
    UILabel *gLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 80, 60, 24)];
    gLabel.text = @"每次浇水";
    gLabel.textColor = [UIColor colorWithRed:0.78 green:0.84 blue:0.92 alpha:1.0];
    gLabel.font = [UIFont systemFontOfSize:12];
    [setBox addSubview:gLabel];
    NSArray *gramItems = @[@"10g", @"18g", @"33g", @"66g"];
    UISegmentedControl *gramSeg = [[UISegmentedControl alloc] initWithItems:gramItems];
    gramSeg.frame = CGRectMake(76, 78, w - 28 - 88, 28);
    gramSeg.selectedSegmentIndex = fjWaterEnergyId() - 39;
    gramSeg.tintColor = [UIColor colorWithRed:0.20 green:0.60 blue:0.95 alpha:1.0];
    [gramSeg addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        [NSUserDefaults.standardUserDefaults setInteger:(39 + gramSeg.selectedSegmentIndex) forKey:FJWaterEnergyIdKey];
    }] forControlEvents:UIControlEventValueChanged];
    [setBox addSubview:gramSeg];

    // 次数选择：1 / 2 / 3 次（默认 3）
    UILabel *tLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 118, 60, 24)];
    tLabel.text = @"浇水次数";
    tLabel.textColor = [UIColor colorWithRed:0.78 green:0.84 blue:0.92 alpha:1.0];
    tLabel.font = [UIFont systemFontOfSize:12];
    [setBox addSubview:tLabel];
    NSArray *timesItems = @[@"1 次", @"2 次", @"3 次"];
    UISegmentedControl *timesSeg = [[UISegmentedControl alloc] initWithItems:timesItems];
    timesSeg.frame = CGRectMake(76, 116, w - 28 - 88, 28);
    timesSeg.selectedSegmentIndex = fjWaterTimes() - 1;
    timesSeg.tintColor = [UIColor colorWithRed:0.20 green:0.60 blue:0.95 alpha:1.0];
    [timesSeg addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        [NSUserDefaults.standardUserDefaults setInteger:(1 + timesSeg.selectedSegmentIndex) forKey:FJWaterTimesKey];
    }] forControlEvents:UIControlEventValueChanged];
    [setBox addSubview:timesSeg];

    // 立即浇水（对当前锁定的好友手动跑一次，方便验证）
    UIButton *waterNowBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    waterNowBtn.frame = CGRectMake(12, 150, w - 28 - 24, 30);
    [waterNowBtn setTitle:@"💧 给锁定好友立即浇水" forState:UIControlStateNormal];
    waterNowBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [waterNowBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    waterNowBtn.backgroundColor = [UIColor colorWithRed:0.10 green:0.55 blue:0.65 alpha:1.0];
    waterNowBtn.layer.cornerRadius = 8;
    [waterNowBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        NSString *uid = fjManualTargetUserId();
        fjClosePanel();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            fjWaterStartForTarget(uid);
        });
    }] forControlEvents:UIControlEventTouchUpInside];
    [setBox addSubview:waterNowBtn];

    // 【v5.2】手动入口：分享码对象走原跳转；已有好友资料页对象走新跳转（进森林后自动浇水）
    UIButton *jumpBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    jumpBtn.frame = CGRectMake(14, h - 104, w - 28, 42);
    NSString *manualTarget = fjManualTargetUserId();
    NSString *jumpTitle = sFJPendingUserId.length ? @"➡️ 进入对方森林" : @"➡️ 进TA森林并浇水";
    if (manualTarget.length >= 4) {
        jumpTitle = [jumpTitle stringByAppendingFormat:@" ···%@", [manualTarget substringFromIndex:manualTarget.length - 4]];
    }
    [jumpBtn setTitle:jumpTitle forState:UIControlStateNormal];
    jumpBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [jumpBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    jumpBtn.backgroundColor = [UIColor colorWithRed:0.85 green:0.45 blue:0.10 alpha:1.0];
    jumpBtn.layer.cornerRadius = 10;
    BOOL fromShareCode = sFJPendingUserId.length > 0;
    [jumpBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull a) {
        // 清掉去重，允许手动再次触发
        @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; }
        fjClosePanel();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (fromShareCode) fjJumpToFriendHome();
            else fjJumpToProfileFriend();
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
                // 【v4.3】新一次扫码：只有 shareId 真的变了才清空旧目标，避免把本次目标误清
                if (![sid isEqualToString:sFJPendingShareId]) {
                    sFJPendingUserId = nil;
                    sFJPendingHomeURL = nil;
                    sFJFriendFound = NO;
                    sFJTargetLocked = NO;
                    if (!sFJJumpedKeys) sFJJumpedKeys = [NSMutableSet set];
                    @synchronized (sFJJumpedKeys) { [sFJJumpedKeys removeAllObjects]; }
                    fjRecord([NSString stringWithFormat:@"[扫码] 新会话 shareId=%@，等待锁定对方", sid]);
                }
                sFJPendingShareId = sid;
                sFJPendingAt = [[NSDate date] timeIntervalSince1970];
            }
        }
        // 【v4.3】严格从当前页面 URL 锁定分享码对象（不碰收能量回包）
        fjUpdateTargetFromPageURL(urlStr);
        // 【v5.2】已有好友资料页识别（只记目标，不自动跳）
        fjUpdateProfileTargetFromURL(urlStr);
    } @catch (NSException *e) {}
    fjAddButton(self);
}

static void fjDTViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (origFJDTVDA) origFJDTVDA(self, _cmd, animated);
    @try {
        NSString *urlStr = fjURLFromController(self).absoluteString;
        if (urlStr.length) {
            fjUpdateProfileTargetFromURL(urlStr);
            if (fjInteresting(urlStr)) fjRecord([NSString stringWithFormat:@"[页面] %@", urlStr]);
        }
    } @catch (NSException *e) {}
    fjAddButton(self);
}

static id fjTransformResponseData(id self, SEL _cmd, id value) {
    sFJCurrentBridge = self; // 记住当前 bridge，供精准注入使用
    @try {
        // 【v5.0】浇水回包优先喂给独立状态机（只在本插件 waterRunning 时生效）
        if (sFJWaterRunning) fjWaterHandleResponse(value);
        NSString *resp = fjStringify(value);
        if (fjInteresting(resp)) fjRecord([NSString stringWithFormat:@"[回包] %@", resp]);
        // 【v4.3】绝不从回包抓 userId —— 收能量遍历的 userEnergy/bubbles/takeLook 会疯狂覆盖目标。
        // 目标只由当前页面 URL（viewDidAppear / BridgeURL）里的分享码 friendHome 决定。
        // 好友确认：contactsDicArray 里 isMyFriend=1 且 userID=已锁定目标（针对本次对象）
        if (sFJTargetLocked && sFJPendingUserId.length && fjIsFriendConfirmed(resp, sFJPendingUserId)) {
            if (!sFJFriendFound) {
                sFJFriendFound = YES;
                if (fjAutoJumpEnabled()) {
                    fjRecord([NSString stringWithFormat:@"[好友] 目标 %@ 已是好友，准备跳转", sFJPendingUserId]);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        fjJumpToFriendHome();
                    });
                } else {
                    fjRecord([NSString stringWithFormat:@"[好友] 目标 %@ 已是好友（自动进入已关闭，跳过跳转）", sFJPendingUserId]);
                }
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
        // 【v4.3】BridgeURL 是当前打开的页面 URL，可靠；走严格函数（带 fxyoushangjiao 约束）
        fjUpdateTargetFromPageURL(urlStr);
        // 【v5.2】已有好友资料页识别（同样只记目标，不自动跳）
        fjUpdateProfileTargetFromURL(urlStr);
        // msgStr 里可能含多个 pushWindow（含收能量遍历），不从中抓 userId，避免污染目标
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
        fjRecord(@"🚀 加好友进森林插件 v5.3 已加载（提醒逻辑回退全能版：每次都带+每次都发，独立版）");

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

        NSLog(@"[FriendJump] v5.3 installed (reminder reverted to full-version behavior, independent).");
    }
}
