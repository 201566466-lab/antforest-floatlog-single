//
//  AFFloatLogView.m
//  AntForestFloatLog · 支付宝进程内常驻日志悬浮窗
//
//  数据直读 [AntForestManager sharedInstance]（同进程内存），监听 LogUpdated 刷新。
//  作为子 view 加到支付宝 keyWindow 上——只在自身 frame 内响应触摸，
//  其余区域天然透传给支付宝，无需 hitTest 穿透（那是 SpringBoard 方案才需要的）。
//

#import "AFFloatLogView.h"
#import "AntForestManager.h"

static NSInteger const AFFloatLogViewTag = 941205;           // 与叶子按钮 941204 区分
static NSString * const kAFFloatFoldKey  = @"AFFloatLogFolded";
static NSString * const kAFFloatPosXKey  = @"AFFloatLogPosX";
static NSString * const kAFFloatPosYKey  = @"AFFloatLogPosY";

static CGFloat const kExpandedW = 300.0;
static CGFloat const kExpandedH = 430.0;
static CGFloat const kChipW     = 132.0;
static CGFloat const kChipH     = 40.0;
static CGFloat const kEdge      = 10.0;

@interface AFFloatLogView () <UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UILabel *todayBadge;
@property (nonatomic, strong) UILabel *totalBadge;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *collapsedChip;
@property (nonatomic, strong) UILabel *chipLabel;
@property (nonatomic, assign) BOOL folded;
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

    [self buildCard];
    [self buildCollapsedChip];
    [self applyFoldStateAnimated:NO];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    pan.delegate = self;
    [self addGestureRecognizer:pan];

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
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kExpandedW, kExpandedH)];
    card.backgroundColor = [UIColor colorWithRed:0.97 green:0.99 blue:0.97 alpha:0.97];
    card.layer.cornerRadius = 16;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.22;
    card.layer.shadowRadius = 10;
    card.layer.shadowOffset = CGSizeMake(0, 3);
    card.clipsToBounds = NO;
    [self addSubview:card];
    self.card = card;

    UIView *titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kExpandedW, 52)];
    titleBar.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:1.0];
    titleBar.layer.cornerRadius = 16;
    titleBar.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    [card addSubview:titleBar];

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

    UIView *stats = [[UIView alloc] initWithFrame:CGRectMake(0, 52, kExpandedW, 46)];
    stats.backgroundColor = [UIColor colorWithRed:0.91 green:0.96 blue:0.92 alpha:1.0];
    [card addSubview:stats];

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

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectMake(0, 98, kExpandedW, kExpandedH - 98)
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
    chip.backgroundColor = [UIColor colorWithRed:0.06 green:0.35 blue:0.20 alpha:0.94];
    chip.layer.cornerRadius = kChipH / 2;
    chip.layer.shadowColor = UIColor.blackColor.CGColor;
    chip.layer.shadowOpacity = 0.25;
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
        CGSize target = self.folded ? CGSizeMake(kChipW, kChipH) : CGSizeMake(kExpandedW, kExpandedH);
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
    return cell;
}

#pragma mark - 拖动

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
    if ([touch.view isDescendantOfView:self.tableView]) return NO; // 表格滚动优先
    return YES;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

@end
