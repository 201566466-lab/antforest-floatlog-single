//
//  AFFloatLogView.m
//  AntForestFloatLog · 支付宝进程内常驻日志悬浮窗
//
//  数据直读 [AntForestManager sharedInstance]（同进程内存），监听 LogUpdated 刷新。
//  作为子 view 加到支付宝 keyWindow 上——只在自身 frame 内响应触摸，
//  其余区域天然透传给支付宝，无需 hitTest 穿透（那是 SpringBoard 方案才需要的）。
//
//  v2：半透明卡片 + 右下角手柄可拖动调整宽高（尺寸持久化到 NSUserDefaults）。
//

#import "AFFloatLogView.h"
#import "AntForestManager.h"

static NSInteger const AFFloatLogViewTag = 941205;           // 与叶子按钮 941204 区分
static NSString * const kAFFloatFoldKey  = @"AFFloatLogFolded";
static NSString * const kAFFloatPosXKey  = @"AFFloatLogPosX";
static NSString * const kAFFloatPosYKey  = @"AFFloatLogPosY";
static NSString * const kAFFloatWKey     = @"AFFloatLogW";
static NSString * const kAFFloatHKey     = @"AFFloatLogH";

static CGFloat const kExpandedWDefault = 300.0;
static CGFloat const kExpandedHDefault = 430.0;
static CGFloat const kMinW = 210.0;                          // 最小宽
static CGFloat const kMinH = 240.0;                          // 最小高
static CGFloat const kChipW     = 132.0;
static CGFloat const kChipH     = 40.0;
static CGFloat const kEdge      = 10.0;
static CGFloat const kHandleS   = 22.0;                      // 右下角调整手柄边长
static CGFloat const kHeaderH   = 98.0;                      // 标题栏52 + 统计栏46

#pragma mark - 右下角调整手柄（画三条斜线做握柄纹理）

@interface AFResizeHandle : UIView
@end
@implementation AFResizeHandle
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:0.68];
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
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *collapsedChip;
@property (nonatomic, strong) UILabel *chipLabel;
@property (nonatomic, strong) AFResizeHandle *resizeHandle;
@property (nonatomic, strong) UIPanGestureRecognizer *movePan;
@property (nonatomic, strong) UIPanGestureRecognizer *resizePan;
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

    // 读回用户自定义宽高（无记录则用默认值）
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    CGFloat w = [ud floatForKey:kAFFloatWKey];
    CGFloat h = [ud floatForKey:kAFFloatHKey];
    self.expandedW = w > 0 ? w : kExpandedWDefault;
    self.expandedH = h > 0 ? h : kExpandedHDefault;

    [self buildCard];
    [self buildCollapsedChip];
    [self applyFoldStateAnimated:NO];

    // 移动手势
    self.movePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    self.movePan.delegate = self;
    [self addGestureRecognizer:self.movePan];

    // 缩放手势（挂在手柄上）
    self.resizePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onResizePan:)];
    self.resizePan.delegate = self;
    [self.resizeHandle addGestureRecognizer:self.resizePan];

    // 日志更新通知（复用原项目已有的 LogUpdated）
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refresh)
                                               name:@"LogUpdated"
                                             object:nil];
    // 定时兜底
    [NSTimer scheduledTimerWithTimeInterval:3.0 target:self selector:@selector(refresh)
                                   userInfo:nil repeats:YES];
    [self refresh];
    return self;
}

#pragma mark - UI 构建

- (void)buildCard {
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.expandedW, self.expandedH)];
    // 半透明卡片：alpha 0.80，能透出森林背景，文字仍清晰
    card.backgroundColor = [UIColor colorWithRed:0.97 green:0.99 blue:0.97 alpha:0.80];
    card.layer.cornerRadius = 16;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.18;
    card.layer.shadowRadius = 10;
    card.layer.shadowOffset = CGSizeMake(0, 3);
    card.clipsToBounds = NO;
    [self addSubview:card];
    self.card = card;

    UIView *titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.expandedW, 52)];
    titleBar.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:0.88];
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

    UIView *stats = [[UIView alloc] initWithFrame:CGRectMake(0, 52, self.expandedW, 46)];
    stats.backgroundColor = [UIColor colorWithRed:0.91 green:0.96 blue:0.92 alpha:0.78];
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

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectMake(0, kHeaderH, self.expandedW, self.expandedH - kHeaderH)
                                                   style:UITableViewStylePlain];
    tv.dataSource = self;
    tv.delegate = self;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    tv.rowHeight = 52;
    tv.showsVerticalScrollIndicator = YES;
    tv.bounces = NO;
    tv.userInteractionEnabled = YES;
    [tv registerClass:UITableViewCell.class forCellReuseIdentifier:@"AFFloatLogCell"];
    [card addSubview:tv];
    self.tableView = tv;

    // 右下角缩放手柄
    AFResizeHandle *handle = [[AFResizeHandle alloc] initWithFrame:CGRectMake(self.expandedW - kHandleS - 4, self.expandedH - kHandleS - 4, kHandleS, kHandleS)];
    [card addSubview:handle];
    self.resizeHandle = handle;

    title.translatesAutoresizingMaskIntoConstraints = NO;
    fold.translatesAutoresizingMaskIntoConstraints = NO;
    today.translatesAutoresizingMaskIntoConstraints = NO;
    total.translatesAutoresizingMaskIntoConstraints = NO;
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
    ]];
}

- (void)buildCollapsedChip {
    UIView *chip = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kChipW, kChipH)];
    // 折叠胶囊也调低不透明度
    chip.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:0.82];
    chip.layer.cornerRadius = kChipH / 2;
    chip.layer.shadowColor = UIColor.blackColor.CGColor;
    chip.layer.shadowOpacity = 0.20;
    chip.layer.shadowRadius = 6;
    chip.layer.shadowOffset = CGSizeMake(0, 2);

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleFold)];
    [chip addGestureRecognizer:tap];
    chip.userInteractionEnabled = YES;

    UILabel *label = [[UILabel alloc] init];
    label.text = @"收取记录";
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textAlignment = NSTextAlignmentCenter;
    label.frame = chip.bounds;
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
        self.resizeHandle.hidden = self.folded;             // 折叠时隐藏手柄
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
        self.chipLabel.text = [NSString stringWithFormat:@"收取 %lld g", today];
        [self.tableView reloadData];
    } @catch (__unused NSException *e) {
        // 读取失败保持旧数据
    }
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSArray *logs = [AntForestManager sharedInstance].logRecord;
    return MIN(logs.count, 40); // 最多显示最近 40 条
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AFFloatLogCell" forIndexPath:indexPath];
    NSArray *logs = [AntForestManager sharedInstance].logRecord;
    if (indexPath.row < logs.count) {
        cell.textLabel.text = logs[logs.count - indexPath.row - 1]; // 最新在最上
    } else {
        cell.textLabel.text = @"";
    }
    cell.textLabel.font = [UIFont systemFontOfSize:12];
    cell.textLabel.numberOfLines = 2;
    cell.textLabel.textColor = [UIColor colorWithRed:0.08 green:0.20 blue:0.14 alpha:1.0];
    cell.backgroundColor = UIColor.clearColor;
    // 单元格背景也跟随透明，避免挡住卡片半透明效果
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
    // 缩放手势只接收手柄上的触摸
    if (gestureRecognizer == self.resizePan) {
        return [touch.view isDescendantOfView:self.resizeHandle];
    }
    // 移动手势：表格滚动、折叠按钮、手柄区域都让出去
    if (gestureRecognizer == self.movePan) {
        if ([touch.view isDescendantOfView:self.tableView]) return NO;
        if ([touch.view isDescendantOfView:self.resizeHandle]) return NO;
        if ([touch.view isKindOfClass:UIButton.class]) return NO;
    }
    return YES;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

@end
