//
//  AFFloatLogView.m
//  AntForestFloatLog · 支付宝进程内常驻日志悬浮窗
//
//  数据直读 [AntForestManager sharedInstance]（同进程内存），监听 LogUpdated 刷新。
//  作为子 view 加到支付宝 keyWindow 上——只在自身 frame 内响应触摸，
//  其余区域天然透传给支付宝，无需 hitTest 穿透（那是 SpringBoard 方案才需要的）。
//
//  v3.1：不透明卡片 + 右下角手柄可拖动调整宽高 + 任务进度条 + 今日肥料统计。
//  v3.1 修复：定时器加入 NSRunLoopCommonModes（原来默认 mode 在支付宝页面滚动/操作时被挂起，
//  导致"要点一下才刷新"）；肥料/进度数据变更主动发通知，实时刷新。
//

#import "AFFloatLogView.h"
#import "AntForestManager.h"
#import "StepSimulator.h"

static NSInteger const AFFloatLogViewTag = 941205;           // 与叶子按钮 941204 区分
static NSString * const kAFFloatFoldKey  = @"AFFloatLogFolded";
static NSString * const kAFFloatPosXKey  = @"AFFloatLogPosX";
static NSString * const kAFFloatPosYKey  = @"AFFloatLogPosY";
static NSString * const kAFFloatWKey     = @"AFFloatLogW";
static NSString * const kAFFloatHKey     = @"AFFloatLogH";

static CGFloat const kExpandedWDefault = 320.0;
static CGFloat const kExpandedHDefault = 540.0;
static CGFloat const kMinW = 240.0;                          // 最小宽
static CGFloat const kMinH = 340.0;                          // 最小高
static CGFloat const kChipW     = 250.0;                      // v3.5：加宽以容纳实时日志正文
static CGFloat const kChipH     = 44.0;
static CGFloat const kEdge      = 10.0;
static CGFloat const kHandleS   = 22.0;                      // 右下角调整手柄边长
static CGFloat const kTitleH    = 50.0;                      // 标题栏
static CGFloat const kStatsH    = 42.0;                      // 统计栏（今日/累计能量）
static CGFloat const kOverviewH = 62.0;                      // 今日成果总览（v3.3，2 行 × 3 列网格）
static CGFloat const kProgH     = 40.0;                      // 进度栏
static CGFloat const kHeaderH   = 194.0;                     // 50 + 42 + 62 + 40

#pragma mark - 右下角调整手柄（画三条斜线做握柄纹理）

@interface AFResizeHandle : UIView
@end
@implementation AFResizeHandle
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:1.0];
        self.layer.cornerRadius = 5;
        self.userInteractionEnabled = YES;
    }
    return self;
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGContextSetStrokeColorWithColor(ctx, UIColor.whiteColor.CGColor);
    CGContextSetLineWidth(ctx, 1.4);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGFloat s = self.bounds.size.width;
    for (int i = 0; i < 3; i++) {
        CGFloat o = 5 + i * 5;
        CGContextMoveToPoint(ctx, o, s - 3);
        CGContextAddLineToPoint(ctx, s - 3, o);
    }
    CGContextStrokePath(ctx);
}
@end

@interface AFFloatLogView () <UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIView *titleBar;
@property (nonatomic, strong) UIView *statsBar;
@property (nonatomic, strong) UILabel *todayBadge;
@property (nonatomic, strong) UILabel *totalBadge;
@property (nonatomic, strong) UIView *progBar;               // v3 进度栏
@property (nonatomic, strong) UILabel *progLabel;            // 进度文字
@property (nonatomic, strong) UIView *progFill;              // 进度条填充
@property (nonatomic, strong) UIView *overviewBar;            // v3.3 今日成果总览（2 行 × 3 列）
@property (nonatomic, strong) UILabel *ovFert;                // 肥料
@property (nonatomic, strong) UILabel *ovTreasure;            // 森林寻宝
@property (nonatomic, strong) UILabel *ovFish;                // AI摸鱼
@property (nonatomic, strong) UILabel *ovFarm;                // 农场任务
@property (nonatomic, strong) UILabel *ovStep;                // 步数今日是否修改
@property (nonatomic, strong) UILabel *ovTotal;               // 合计任务次数
@property (nonatomic, strong) UILabel *fertBadge;            // 今日肥料（进度栏内）
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *collapsedChip;
@property (nonatomic, strong) UILabel *chipLabel;              // v3.5：折叠小窗显示最新一条任务日志
@property (nonatomic, strong) UIView *chipDot;                 // v3.5：运行呼吸灯
@property (nonatomic, assign) NSInteger blinkTick;             // v3.5：呼吸动画节拍
@property (nonatomic, strong) AFResizeHandle *resizeHandle;
@property (nonatomic, strong) UIPanGestureRecognizer *movePan;
@property (nonatomic, strong) UIPanGestureRecognizer *resizePan;
@property (nonatomic, strong) NSTimer *refreshTimer;            // v3.1 CommonModes 刷新定时器
@property (nonatomic, assign) BOOL folded;
@property (nonatomic, assign) CGFloat expandedW;
@property (nonatomic, assign) CGFloat expandedH;
@end

@implementation AFFloatLogView

+ (void)attachToWindow:(UIWindow *)window {
    if (!window) return;
    if ([window viewWithTag:AFFloatLogViewTag]) return; // 防重：全局仅一个

    AFFloatLogView *view = [[AFFloatLogView alloc] initWithFrame:CGRectMake(0, 0, kChipW, kChipH)];
    view.tag = AFFloatLogViewTag;
    [window addSubview:view];
    [view restorePosition];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = UIColor.clearColor;
    self.folded = [NSUserDefaults.standardUserDefaults boolForKey:kAFFloatFoldKey];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    CGFloat w = [ud floatForKey:kAFFloatWKey];
    CGFloat h = [ud floatForKey:kAFFloatHKey];
    self.expandedW = w > 0 ? w : kExpandedWDefault;
    self.expandedH = h > 0 ? h : kExpandedHDefault;

    [self buildCard];
    [self buildCollapsedChip];
    [self applyFoldStateAnimated:NO];

    self.movePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    self.movePan.delegate = self;
    [self addGestureRecognizer:self.movePan];

    self.resizePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onResizePan:)];
    self.resizePan.delegate = self;
    [self.resizeHandle addGestureRecognizer:self.resizePan];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refresh)
                                               name:@"LogUpdated"
                                             object:nil];
    // v3.1 修复：定时器加入 NSRunLoopCommonModes。
    // 原来用 scheduledTimer 默认落在 NSDefaultRunLoopMode，支付宝页面滚动/触摸时
    // runloop 切到 UITrackingRunLoopMode，定时器被挂起 → "页面一直不变、点一下才刷新"。
    self.refreshTimer = [NSTimer timerWithTimeInterval:0.6 target:self selector:@selector(refresh)
                                               userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.refreshTimer forMode:NSRunLoopCommonModes];
    [self refresh];
    return self;
}

#pragma mark - UI 构建

- (void)buildCard {
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.expandedW, self.expandedH)];
    card.backgroundColor = [UIColor colorWithRed:0.97 green:0.99 blue:0.97 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.16;
    card.layer.shadowRadius = 10;
    card.layer.shadowOffset = CGSizeMake(0, 3);
    card.clipsToBounds = NO;
    [self addSubview:card];
    self.card = card;

    // 标题栏
    UIView *titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.expandedW, kTitleH)];
    titleBar.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:1.0];
    titleBar.layer.cornerRadius = 16;
    titleBar.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    [card addSubview:titleBar];
    self.titleBar = titleBar;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"收取记录";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:16];
    [titleBar addSubview:title];

    UIButton *fold = [UIButton buttonWithType:UIButtonTypeSystem];
    [fold setTitle:@"—" forState:UIControlStateNormal];
    [fold setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    fold.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    [fold addTarget:self action:@selector(toggleFold) forControlEvents:UIControlEventTouchUpInside];
    [titleBar addSubview:fold];

    // 统计栏（能量）
    UIView *stats = [[UIView alloc] initWithFrame:CGRectMake(0, kTitleH, self.expandedW, kStatsH)];
    stats.backgroundColor = [UIColor colorWithRed:0.91 green:0.96 blue:0.92 alpha:1.0];
    [card addSubview:stats];
    self.statsBar = stats;

    UILabel *today = [[UILabel alloc] init];
    today.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    today.textColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:1.0];
    [stats addSubview:today];
    self.todayBadge = today;

    UILabel *total = [[UILabel alloc] init];
    total.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    total.textColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:1.0];
    [stats addSubview:total];
    self.totalBadge = total;

    // 今日成果总览（v3.3）：2 行 × 3 列网格，一排 3 个，高度更小
    CGFloat ovY = kTitleH + kStatsH;
    UIView *overview = [[UIView alloc] initWithFrame:CGRectMake(0, ovY, self.expandedW, kOverviewH)];
    overview.backgroundColor = [UIColor colorWithRed:0.95 green:0.97 blue:0.94 alpha:1.0];
    overview.layer.borderColor = [UIColor colorWithRed:0.80 green:0.88 blue:0.81 alpha:1.0].CGColor;
    overview.layer.borderWidth = 0.5;
    [card addSubview:overview];
    self.overviewBar = overview;

    // 两列分隔线
    CGFloat cellW = self.expandedW / 3.0;
    CGFloat rowH = kOverviewH / 2.0;
    for (int c = 1; c < 3; c++) {
        UIView *vline = [[UIView alloc] initWithFrame:CGRectMake(cellW * c, 6, 0.5, kOverviewH - 12)];
        vline.backgroundColor = [UIColor colorWithRed:0.82 green:0.88 blue:0.83 alpha:1.0];
        vline.tag = 900 + c;
        [overview addSubview:vline];
    }
    UIView *hline = [[UIView alloc] initWithFrame:CGRectMake(8, rowH, self.expandedW - 16, 0.5)];
    hline.backgroundColor = [UIColor colorWithRed:0.82 green:0.88 blue:0.83 alpha:1.0];
    hline.tag = 999;
    [overview addSubview:hline];

    // 每格：上行小标题 + 下行数值（两行 label）
    UILabel *(^makeCell)(NSInteger, NSString *, NSString *) = ^UILabel *(NSInteger idx, NSString *title, NSString *value) {
        NSInteger col = idx % 3, row = idx / 3;
        UILabel *cell = [[UILabel alloc] initWithFrame:CGRectMake(cellW * col + 2, rowH * row, cellW - 4, rowH)];
        cell.numberOfLines = 2;
        cell.textAlignment = NSTextAlignmentCenter;
        NSString *text = [NSString stringWithFormat:@"%@\n%@", title, value];
        UIColor *main = [UIColor colorWithRed:0.06 green:0.32 blue:0.18 alpha:1.0];
        NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:text];
        [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:9 weight:UIFontWeightRegular] range:NSMakeRange(0, title.length)];
        [as addAttribute:NSForegroundColorAttributeName value:[UIColor colorWithRed:0.40 green:0.50 blue:0.43 alpha:1.0] range:NSMakeRange(0, title.length)];
        [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:12 weight:UIFontWeightBold] range:NSMakeRange(title.length + 1, value.length)];
        [as addAttribute:NSForegroundColorAttributeName value:main range:NSMakeRange(title.length + 1, value.length)];
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        [as addAttribute:NSParagraphStyleAttributeName value:ps range:NSMakeRange(0, as.length)];
        cell.attributedText = as;
        [overview addSubview:cell];
        return cell;
    };
    // 位置：0肥料 1寻宝 2摸鱼 / 3农场 4步数 5合计
    self.ovFert     = makeCell(0, @"肥料", @"0");
    self.ovTreasure = makeCell(1, @"寻宝", @"0");
    self.ovFish     = makeCell(2, @"摸鱼", @"0");
    self.ovFarm     = makeCell(3, @"农场", @"0");
    self.ovStep     = makeCell(4, @"步数", @"未修改");
    self.ovTotal    = makeCell(5, @"合计", @"0");

    // 进度栏（v3）
    UIView *prog = [[UIView alloc] initWithFrame:CGRectMake(0, kTitleH + kStatsH + kOverviewH, self.expandedW, kProgH)];
    prog.backgroundColor = [UIColor colorWithRed:0.86 green:0.93 blue:0.87 alpha:1.0];
    [card addSubview:prog];
    self.progBar = prog;

    UILabel *progLabel = [[UILabel alloc] init];
    progLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    progLabel.textColor = [UIColor colorWithRed:0.05 green:0.30 blue:0.17 alpha:1.0];
    progLabel.text = @"任务空闲";
    [prog addSubview:progLabel];
    self.progLabel = progLabel;

    UIView *progFill = [[UIView alloc] initWithFrame:CGRectMake(0, kProgH - 3, 0, 3)];
    progFill.backgroundColor = [UIColor colorWithRed:0.10 green:0.55 blue:0.28 alpha:0.95];
    [prog addSubview:progFill];
    self.progFill = progFill;

    UILabel *fert = [[UILabel alloc] init];
    fert.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    fert.textColor = [UIColor colorWithRed:0.55 green:0.30 blue:0.05 alpha:1.0];
    [prog addSubview:fert];
    self.fertBadge = fert;

    // 日志表
    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectMake(0, kHeaderH, self.expandedW, self.expandedH - kHeaderH)
                                                   style:UITableViewStylePlain];
    tv.dataSource = self;
    tv.delegate = self;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    tv.rowHeight = 50;
    tv.showsVerticalScrollIndicator = YES;
    tv.bounces = NO;
    tv.userInteractionEnabled = YES;
    [tv registerClass:UITableViewCell.class forCellReuseIdentifier:@"AFFloatLogCell"];
    [card addSubview:tv];
    self.tableView = tv;

    AFResizeHandle *handle = [[AFResizeHandle alloc] initWithFrame:CGRectMake(self.expandedW - kHandleS - 4, self.expandedH - kHandleS - 4, kHandleS, kHandleS)];
    [card addSubview:handle];
    self.resizeHandle = handle;

    title.translatesAutoresizingMaskIntoConstraints = NO;
    fold.translatesAutoresizingMaskIntoConstraints = NO;
    today.translatesAutoresizingMaskIntoConstraints = NO;
    total.translatesAutoresizingMaskIntoConstraints = NO;
    progLabel.translatesAutoresizingMaskIntoConstraints = NO;
    fert.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:titleBar.leadingAnchor constant:14],
        [title.centerYAnchor constraintEqualToAnchor:titleBar.centerYAnchor],
        [fold.trailingAnchor constraintEqualToAnchor:titleBar.trailingAnchor constant:-12],
        [fold.centerYAnchor constraintEqualToAnchor:titleBar.centerYAnchor],
        [fold.widthAnchor constraintEqualToConstant:32],
        [today.leadingAnchor constraintEqualToAnchor:stats.leadingAnchor constant:14],
        [today.centerYAnchor constraintEqualToAnchor:stats.centerYAnchor],
        [total.trailingAnchor constraintEqualToAnchor:stats.trailingAnchor constant:-14],
        [total.centerYAnchor constraintEqualToAnchor:stats.centerYAnchor],
        [progLabel.leadingAnchor constraintEqualToAnchor:prog.leadingAnchor constant:14],
        [progLabel.centerYAnchor constraintEqualToAnchor:prog.centerYAnchor constant:-5],
        [fert.trailingAnchor constraintEqualToAnchor:prog.trailingAnchor constant:-14],
        [fert.centerYAnchor constraintEqualToAnchor:prog.centerYAnchor constant:-5],
    ]];
}

- (void)buildCollapsedChip {
    UIView *chip = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kChipW, kChipH)];
    chip.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:1.0];
    chip.layer.cornerRadius = 12;
    chip.layer.shadowColor = UIColor.blackColor.CGColor;
    chip.layer.shadowOpacity = 0.18;
    chip.layer.shadowRadius = 6;
    chip.layer.shadowOffset = CGSizeMake(0, 2);

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleFold)];
    [chip addGestureRecognizer:tap];
    chip.userInteractionEnabled = YES;

    // 左侧运行呼吸灯：任务进行中时绿灯闪烁，空闲时灰灯常亮
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(11, (kChipH - 9) / 2, 9, 9)];
    dot.backgroundColor = [UIColor colorWithRed:0.55 green:0.60 blue:0.56 alpha:1.0];
    dot.layer.cornerRadius = 4.5;
    [chip addSubview:dot];
    self.chipDot = dot;

    // 右侧两行：上行最新任务日志正文，下行时间戳
    CGFloat tx = 27;
    CGFloat tw = kChipW - tx - 10;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(tx, 3, tw, kChipH - 6)];
    label.text = @"任务准备中…";
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    label.textAlignment = NSTextAlignmentLeft;
    label.numberOfLines = 2;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [chip addSubview:label];
    self.chipLabel = label;

    [self addSubview:chip];
    self.collapsedChip = chip;
}

#pragma mark - 折叠 / 展开

- (void)toggleFold {
    self.folded = !self.folded;
    [NSUserDefaults.standardUserDefaults setBool:self.folded forKey:kAFFloatFoldKey];
    [self applyFoldStateAnimated:YES];
}

- (void)applyFoldStateAnimated:(BOOL)animated {
    void (^block)(void) = ^{
        self.card.hidden = self.folded;
        self.collapsedChip.hidden = !self.folded;
        self.resizeHandle.hidden = self.folded;
        CGSize target = self.folded ? CGSizeMake(kChipW, kChipH) : CGSizeMake(self.expandedW, self.expandedH);
        CGRect f = self.frame;
        f.size = target;
        self.frame = f;
        [self clampToScreen];
    };
    if (animated) {
        [UIView animateWithDuration:0.22 animations:block];
    } else {
        block();
    }
}

#pragma mark - 子视图随尺寸重排

- (void)layoutForCurrentSize {
    CGRect f = self.frame;
    f.size = CGSizeMake(self.expandedW, self.expandedH);
    self.frame = f;

    self.card.frame = CGRectMake(0, 0, self.expandedW, self.expandedH);
    CGRect tb = self.titleBar.frame; tb.size.width = self.expandedW; self.titleBar.frame = tb;
    CGRect sb = self.statsBar.frame; sb.size.width = self.expandedW; self.statsBar.frame = sb;
    CGRect ob = self.overviewBar.frame; ob.size.width = self.expandedW; self.overviewBar.frame = ob;
    // v3.3 总览 2×3 网格：重排 6 格与分隔线
    CGFloat cellW = self.expandedW / 3.0;
    CGFloat rowH = kOverviewH / 2.0;
    NSArray<UILabel *> *cells = @[self.ovFert, self.ovTreasure, self.ovFish, self.ovFarm, self.ovStep, self.ovTotal];
    for (NSInteger i = 0; i < cells.count; i++) {
        NSInteger col = i % 3, row = i / 3;
        cells[i].frame = CGRectMake(cellW * col + 2, rowH * row, cellW - 4, rowH);
    }
    for (int c = 1; c < 3; c++) {
        UIView *vline = [self.overviewBar viewWithTag:900 + c];
        vline.frame = CGRectMake(cellW * c, 6, 0.5, kOverviewH - 12);
    }
    UIView *hline = [self.overviewBar viewWithTag:999];
    hline.frame = CGRectMake(8, rowH, self.expandedW - 16, 0.5);
    CGRect pb = self.progBar.frame; pb.size.width = self.expandedW; self.progBar.frame = pb;
    self.tableView.frame = CGRectMake(0, kHeaderH, self.expandedW, self.expandedH - kHeaderH);
    self.resizeHandle.frame = CGRectMake(self.expandedW - kHandleS - 4, self.expandedH - kHandleS - 4, kHandleS, kHandleS);
}

#pragma mark - 数据（直读 manager 内存）

- (void)refresh {
    @try {
        AntForestManager *manager = [AntForestManager sharedInstance];
        if (!manager) return;

        long long today = manager.todayCollectedEnergy;
        long long total = manager.totalCollectedEnergy;
        self.todayBadge.text = [NSString stringWithFormat:@"今日 %lld g", today];
        if (total >= 1000) {
            self.totalBadge.text = [NSString stringWithFormat:@"累计 %.2f kg", total / 1000.0];
        } else {
            self.totalBadge.text = [NSString stringWithFormat:@"累计 %lld g", total];
        }

        // 进度（v3）：优先显示 manager 暴露的实时进度，否则回退到"空闲/运行中"
        NSString *prog = manager.floatTaskProgress;
        BOOL running = manager.floatTaskRunning;
        NSInteger qt = manager.floatQueueTotal;
        NSInteger qd = manager.floatQueueDone;
        if (prog.length) {
            self.progLabel.text = (running && qt > 0)
                ? [NSString stringWithFormat:@"任务 %@ · %@", prog, @"进行中"]
                : prog;
        } else if (running) {
            self.progLabel.text = @"任务进行中…";
        } else {
            self.progLabel.text = @"任务空闲（进对应页面自动做）";
        }
        // v3.4 自动轮跳：开启时进度栏显示轮跳状态，优先于普通任务进度
        if (manager.enableAutoPageLoop) {
            NSString *ls = manager.loopStatus.length ? manager.loopStatus : @"轮跳准备中";
            self.progLabel.text = [NSString stringWithFormat:@"🔄 %@", ls];
        }
        CGFloat ratio = (qt > 0) ? (CGFloat)qd / (CGFloat)qt : 0.0;
        if (!running && qt > 0 && qd >= qt) ratio = 1.0;
        CGRect pf = self.progFill.frame;
        pf.size.width = (self.progBar.bounds.size.width - 0) * MIN(MAX(ratio, 0), 1);
        self.progFill.frame = pf;

        // 今日肥料（v3）
        NSInteger fert = manager.todayFertilizer;
        self.fertBadge.text = fert > 0 ? [NSString stringWithFormat:@"今日肥料 %ld", (long)fert] : @"肥料 0";

        // ── v3.3 今日成果总览（2 行 × 3 列）──
        AFStepSimulator *step = AFStepSimulator.shared;
        NSString *stepValue = step.todayModified ? @"已修改" : @"未修改";
        void (^setCell)(UILabel *, NSString *, NSString *) = ^(UILabel *cell, NSString *title, NSString *value) {
            NSString *text = [NSString stringWithFormat:@"%@\n%@", title, value];
            UIColor *main = [UIColor colorWithRed:0.06 green:0.32 blue:0.18 alpha:1.0];
            NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:text];
            [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:9 weight:UIFontWeightRegular] range:NSMakeRange(0, title.length)];
            [as addAttribute:NSForegroundColorAttributeName value:[UIColor colorWithRed:0.40 green:0.50 blue:0.43 alpha:1.0] range:NSMakeRange(0, title.length)];
            [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:12 weight:UIFontWeightBold] range:NSMakeRange(title.length + 1, value.length)];
            [as addAttribute:NSForegroundColorAttributeName value:main range:NSMakeRange(title.length + 1, value.length)];
            NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
            ps.alignment = NSTextAlignmentCenter;
            [as addAttribute:NSParagraphStyleAttributeName value:ps range:NSMakeRange(0, as.length)];
            cell.attributedText = as;
        };
        setCell(self.ovFert,     @"肥料", [NSString stringWithFormat:@"%ld", (long)fert]);
        setCell(self.ovTreasure, @"寻宝", [NSString stringWithFormat:@"%ld", (long)manager.todayLotteryDone]);
        setCell(self.ovFish,     @"摸鱼", [NSString stringWithFormat:@"%ld", (long)manager.todayAIFishDone]);
        setCell(self.ovFarm,     @"农场", [NSString stringWithFormat:@"%ld 项", (long)manager.todayFarmTaskDone]);
        setCell(self.ovStep,     @"步数", stepValue);
        setCell(self.ovTotal,    @"合计", [NSString stringWithFormat:@"%ld 次", (long)manager.todayTaskDone]);

        // ── v3.5 折叠小窗：实时任务日志 + 运行呼吸灯 ──
        // 从日志数组倒序取最新一条非诊断记录，格式 "时间\n正文"
        NSArray *logs = manager.logRecord;
        NSString *latest = nil;
        for (NSInteger i = (NSInteger)logs.count - 1; i >= 0; i--) {
            NSString *cand = logs[i];
            if ([cand isKindOfClass:NSString.class] && cand.length &&
                ![cand containsString:@"诊断 ·"] && ![cand hasPrefix:@"诊断 ·"]) {
                latest = cand;
                break;
            }
        }
        NSString *logBody = @"";
        NSString *logTime = @"";
        if (latest.length) {
            NSArray *parts = [latest componentsSeparatedByString:@"\n"];
            if (parts.count >= 2) {
                logTime = parts.firstObject;
                logBody = [[parts subarrayWithRange:NSMakeRange(1, parts.count - 1)] componentsJoinedByString:@" "];
            } else {
                logBody = latest;
            }
        }
        if (!logBody.length) {
            logBody = manager.floatTaskRunning ? @"任务执行中…" : @"等待任务（进对应页面自动做）";
        }
        NSString *chipText = logTime.length ? [NSString stringWithFormat:@"%@\n%@", logBody, logTime] : logBody;
        NSMutableAttributedString *chipAS = [[NSMutableAttributedString alloc] initWithString:chipText];
        NSUInteger bodyLen = MIN(logBody.length, chipAS.length);
        [chipAS addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:11 weight:UIFontWeightSemibold] range:NSMakeRange(0, bodyLen)];
        [chipAS addAttribute:NSForegroundColorAttributeName value:UIColor.whiteColor range:NSMakeRange(0, bodyLen)];
        if (logTime.length && bodyLen + 1 + logTime.length <= chipAS.length) {
            NSRange tr = NSMakeRange(bodyLen + 1, logTime.length);
            [chipAS addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:9 weight:UIFontWeightRegular] range:tr];
            [chipAS addAttribute:NSForegroundColorAttributeName value:[UIColor colorWithRed:0.78 green:0.88 blue:0.80 alpha:1.0] range:tr];
        }
        self.chipLabel.attributedText = chipAS;

        // 呼吸灯：任务进行中（含轮跳）绿灯闪烁，空闲灰灯常亮
        self.blinkTick++;
        BOOL chipRunning = manager.floatTaskRunning || manager.enableAutoPageLoop;
        if (chipRunning) {
            self.chipDot.backgroundColor = [UIColor colorWithRed:0.35 green:1.0 blue:0.48 alpha:1.0];
            self.chipDot.alpha = (self.blinkTick % 2 == 0) ? 1.0 : 0.22;
            self.chipDot.layer.shadowColor = [UIColor colorWithRed:0.35 green:1.0 blue:0.48 alpha:1.0].CGColor;
            self.chipDot.layer.shadowOpacity = 0.9;
            self.chipDot.layer.shadowRadius = 4;
        } else {
            self.chipDot.backgroundColor = [UIColor colorWithRed:0.55 green:0.60 blue:0.56 alpha:1.0];
            self.chipDot.alpha = 0.9;
            self.chipDot.layer.shadowOpacity = 0;
        }

        [self.tableView reloadData];
    } @catch (__unused NSException *e) {
    }
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSArray *logs = [AntForestManager sharedInstance].logRecord;
    return MIN(logs.count, 40);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AFFloatLogCell" forIndexPath:indexPath];
    NSArray *logs = [AntForestManager sharedInstance].logRecord;
    if (indexPath.row < logs.count) {
        cell.textLabel.text = logs[logs.count - indexPath.row - 1];
    } else {
        cell.textLabel.text = @"";
    }
    cell.textLabel.font = [UIFont systemFontOfSize:12];
    cell.textLabel.numberOfLines = 2;
    cell.textLabel.textColor = [UIColor colorWithRed:0.08 green:0.20 blue:0.14 alpha:1.0];
    cell.backgroundColor = UIColor.clearColor;
    cell.contentView.backgroundColor = UIColor.clearColor;
    return cell;
}

#pragma mark - 拖动 / 缩放

- (void)onPan:(UIPanGestureRecognizer *)gesture {
    CGPoint delta = [gesture translationInView:self.superview];
    CGPoint center = self.center;
    center.x += delta.x;
    center.y += delta.y;
    self.center = center;
    [gesture setTranslation:CGPointZero inView:self.superview];
    [self clampToScreen];

    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud setFloat:self.center.x forKey:kAFFloatPosXKey];
        [ud setFloat:self.center.y forKey:kAFFloatPosYKey];
    }
}

- (void)onResizePan:(UIPanGestureRecognizer *)gesture {
    if (self.folded) return;
    CGPoint delta = [gesture translationInView:self];
    [gesture setTranslation:CGPointZero inView:self];

    CGFloat newW = self.expandedW + delta.x;
    CGFloat newH = self.expandedH + delta.y;
    UIView *sv = self.superview;
    CGFloat maxW = sv ? sv.bounds.size.width  - 2 * kEdge : 480;
    CGFloat maxH = sv ? sv.bounds.size.height - 80 : 720;
    self.expandedW = MIN(MAX(newW, kMinW), maxW);
    self.expandedH = MIN(MAX(newH, kMinH), maxH);

    [self layoutForCurrentSize];
    [self clampToScreen];

    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud setFloat:self.expandedW forKey:kAFFloatWKey];
        [ud setFloat:self.expandedH forKey:kAFFloatHKey];
    }
}

- (void)restorePosition {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    CGFloat x = [ud floatForKey:kAFFloatPosXKey];
    CGFloat y = [ud floatForKey:kAFFloatPosYKey];
    UIView *superV = self.superview;
    if (x > 0 && y > 0 && superV) {
        self.center = CGPointMake(x, y);
    } else if (superV) {
        self.center = CGPointMake(superV.bounds.size.width - kChipW / 2 - 12, 220);
    }
    [self clampToScreen];
}

- (void)clampToScreen {
    UIView *superV = self.superview;
    if (!superV) return;
    CGFloat w = superV.bounds.size.width;
    CGFloat h = superV.bounds.size.height;
    CGFloat halfW = self.bounds.size.width / 2;
    CGFloat halfH = self.bounds.size.height / 2;
    self.center = CGPointMake(MIN(MAX(self.center.x, halfW + kEdge), w - halfW - kEdge),
                              MIN(MAX(self.center.y, halfH + 40), h - halfH - kEdge));
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == self.resizePan) {
        return [touch.view isDescendantOfView:self.resizeHandle];
    }
    if (gestureRecognizer == self.movePan) {
        if ([touch.view isDescendantOfView:self.tableView]) return NO;
        if ([touch.view isDescendantOfView:self.resizeHandle]) return NO;
        if ([touch.view isKindOfClass:UIButton.class]) return NO;
    }
    return YES;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

@end
