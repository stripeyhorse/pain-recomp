// The iPhone app around the recompiled game: finds the player's game files, sets the same environment the Mac
// launcher does (macos/Launcher.swift), gives the Metal backend a layer and runs the game on a thread of its own.
#import <GameController/GameController.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>
#import <os/proc.h>
#import <pthread.h>
#import "PadView.h"
#import "rsx_metal_backend.h"

int  pain_main(int argc, char **argv);   // main.cpp
void SDL_SetMainReady(void);             // this app has its own main, not SDL's

static const CGFloat kPictureAspect = 16.0 / 9.0;

// ---- the player's files ----------------------------------------------------------------------------------------

static NSString *documents(void)
{
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
/// Documents/GameData, shown in the Files app and in the Finder: EBOOT.elf, PS3_GAME, hdd0, levels, shader-recipes.bin.
static NSString *gameData(void) { return [documents() stringByAppendingPathComponent:@"GameData"]; }

static NSArray<NSString *> *missingFiles(void)
{
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *name in @[ @"EBOOT.elf", @"PS3_GAME/PARAM.SFO", @"PS3_GAME/USRDIR",
                              @"hdd0/game/BCES00548/USRDIR/CacheFlags/CacheDone.flg", @"levels/modules" ])
        if (![NSFileManager.defaultManager fileExistsAtPath:[gameData() stringByAppendingPathComponent:name]])
            [missing addObject:name];
    return missing;
}

static void logToFile(void)
{
    if (getenv("PAIN_LOG_CONSOLE")) return;
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *logs = [documents() stringByAppendingPathComponent:@"Logs"];
    [files createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *log = [logs stringByAppendingPathComponent:@"game.log"];
    NSString *last = [logs stringByAppendingPathComponent:@"game-previous.log"];
    [files removeItemAtPath:last error:nil];
    [files moveItemAtPath:log toPath:last error:nil];
    if (!freopen(log.fileSystemRepresentation, "w", stderr)) return;
    dup2(fileno(stderr), STDOUT_FILENO);
    setvbuf(stdout, NULL, _IOLBF, 0);
}

static void setDefault(const char *name, NSString *value) { setenv(name, value.fileSystemRepresentation, 0); }

static void setGameEnvironment(void)
{
    NSString *data = gameData(), *docs = documents();
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *msl = [caches stringByAppendingPathComponent:@"Shaders/MSL"];
    NSString *pipelines = [caches stringByAppendingPathComponent:@"Shaders/Pipelines"];
    NSString *hdd1 = [docs stringByAppendingPathComponent:@"hdd1"];
    for (NSString *dir in @[ msl, pipelines, hdd1 ])
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    setDefault("PS3_VERBOSE", @"0");
    setDefault("PS3_PRIO_START", @"1");
    setDefault("PS3_TITLE", @"PAIN");
    setDefault("PAIN_BUILD", [NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] stringByAppendingString:@" iOS"]);
    setDefault("PS3_VFS_ROOT", data);
    setDefault("PS3_HDD0_ROOT", [data stringByAppendingPathComponent:@"hdd0"]);
    setDefault("PS3_HDD1_ROOT", hdd1);
    setDefault("PS3_GAMEDATA_ROOT", [docs stringByAppendingPathComponent:@"gamedata"]);
    setDefault("PAIN_SETTINGS_PATH", [docs stringByAppendingPathComponent:@"settings.ini"]);
    setDefault("PAIN_LEVELSCRIPT_DIR", [data stringByAppendingPathComponent:@"levels"]);
    setDefault("PS3RECOMP_MSL_CACHE", msl);
    setDefault("PS3RECOMP_PIPELINE_CACHE", pipelines);
    setDefault("PS3RECOMP_METAL_FPS", @"1");
    setDefault("AUDIO_RATE", @"1");
    setDefault("SDL_AUDIO_CATEGORY", @"playback");   // sound with the ring switch off, as a game has
    NSString *recipes = [data stringByAppendingPathComponent:@"shader-recipes.bin"];
    if ([NSFileManager.defaultManager isReadableFileAtPath:recipes]) {
        setDefault("PS3RECOMP_SHADER_RECIPES", recipes);
        setDefault("PS3RECOMP_SHADER_GAME_DIR", [data stringByAppendingPathComponent:@"hdd0/game/BCES00548/USRDIR"]);
    }
    chdir(docs.fileSystemRepresentation);
}

static void *gameThread(void *unused)
{
    pthread_setname_np("pain main");
    static char eboot[PATH_MAX];
    snprintf(eboot, sizeof eboot, "%s/EBOOT.elf", gameData().fileSystemRepresentation);
    static char *argv[] = { "PAIN", eboot, NULL };
    fprintf(stderr, "[ios] %zu MB available to this process\n", os_proc_available_memory() >> 20);
    exit(pain_main(2, argv));
}

// ---- the game screen -------------------------------------------------------------------------------------------

@interface GameView : UIView
@end
@implementation GameView
+ (Class)layerClass { return CAMetalLayer.class; }
- (void)layoutSubviews
{
    [super layoutSubviews];
    const CGFloat scale = self.window.windowScene.screen.nativeScale ?: self.traitCollection.displayScale;
    self.contentScaleFactor = scale;
    rsx_metal_backend_ios_set_size((uint32_t)lround(self.bounds.size.width * scale),
                                   (uint32_t)lround(self.bounds.size.height * scale));
}
@end

@interface GameController : UIViewController
@end

@implementation GameController {
    GameView *_game;
    PadView *_pad;
    UILabel *_fps;
    UIStackView *_setup;
    UILabel *_setupText;
    UIActivityIndicatorView *_busy;
    BOOL _running;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    _game = [GameView new];
    _game.isAccessibilityElement = YES;
    _game.accessibilityLabel = @"PAIN";
    _game.accessibilityTraits = UIAccessibilityTraitAllowsDirectInteraction;
    [self.view addSubview:_game];
    _pad = [[PadView alloc] initWithFrame:CGRectZero];
    _pad.hidden = YES;
    [self.view addSubview:_pad];

    _fps = [UILabel new];
    _fps.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    _fps.textColor = UIColor.whiteColor;
    _fps.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
    _fps.hidden = YES;
    [self.view addSubview:_fps];

    _busy = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _busy.accessibilityLabel = @"Starting PAIN";
    [self.view addSubview:_busy];

    NSNotificationCenter *centre = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[ GCControllerDidConnectNotification, GCControllerDidDisconnectNotification ])
        [centre addObserver:self selector:@selector(controllersChanged) name:name object:nil];
    if (@available(iOS 27.1, *)) {
        __weak typeof(self) weak = self;
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:
            ^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) { [weak.view setNeedsLayout]; }]];
    }
    __weak typeof(self) me = self;
    [centre addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) { [me.view setNeedsLayout]; }];
    [self controllersChanged];
    [self startOrExplain];
}

// The on-screen controls go when a controller is used and come back when the screen is touched. Being connected is
// not enough: the Simulator always reports a gamepad.
- (void)controllersChanged
{
    __weak typeof(self) weak = self;
    for (GCController *c in GCController.controllers)
        c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *pad, GCControllerElement *element) {
            const BOOL stick = element == pad.leftThumbstick || element == pad.rightThumbstick;
            GCControllerDirectionPad *d = stick ? (GCControllerDirectionPad *)element : nil;
            if (!stick || hypotf(d.xAxis.value, d.yAxis.value) > 0.5f) [weak showPad:NO];
        };
    if (!GCController.controllers.count) [self showPad:YES];
}

- (void)showPad:(BOOL)show
{
    show = show && _running;
    if (_pad.hidden != show) return;
    _pad.hidden = !show;
    if (!show) [_pad releaseAll];
    [self.view setNeedsLayout];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self showPad:YES]; }

// An iPhone Duo standing half folded: the fold, in this view, when it runs across it.
- (CGRect)fold
{
    if (@available(iOS 27.1, *)) {
        const CGRect b = self.view.bounds;
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind]) {
            const CGRect f = region.frame;
            if (f.size.width >= b.size.width * 0.9 && CGRectGetMinY(f) > 0 && CGRectGetMaxY(f) < CGRectGetMaxY(b)) return f;
        }
    }
    return CGRectNull;
}

// The camera, in this view, where iOS says what it covers (the iPhone Duo).
- (CGRect)camera
{
    CGRect all = CGRectNull;
    if (@available(iOS 27.1, *))
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.occlusionRegionKind])
            all = CGRectUnion(all, CGRectIntersection(region.frame, self.view.bounds));
    return CGRectIsEmpty(all) ? CGRectNull : all;
}

// The largest 16:9 picture in `space` clear of the camera, at the top of its room when the controls go under it.
static CGRect pictureIn(CGRect space, CGRect camera, BOOL top)
{
    const CGFloat x0 = CGRectGetMinX(space), x1 = CGRectGetMaxX(space), y0 = CGRectGetMinY(space), y1 = CGRectGetMaxY(space);
    const CGFloat cx0 = CGRectGetMinX(camera), cx1 = CGRectGetMaxX(camera), cy0 = CGRectGetMinY(camera), cy1 = CGRectGetMaxY(camera);
    const CGRect rooms[] = { space, { { x0, cy1 }, { x1 - x0, y1 - cy1 } }, { { x0, y0 }, { x1 - x0, cy0 - y0 } },
                             { { cx1, y0 }, { x1 - cx1, y1 - y0 } }, { { x0, y0 }, { cx0 - x0, y1 - y0 } } };
    CGRect best = CGRectZero;
    for (int i = 0; i < (CGRectIsNull(camera) ? 1 : 5); i++) {
        const CGRect room = rooms[i];
        if (room.size.width <= 0 || room.size.height <= 0) continue;
        const CGFloat w = floor(fmin(room.size.width, room.size.height * kPictureAspect)), h = floor(w / kPictureAspect);
        const CGRect fit = CGRectMake(floor(CGRectGetMidX(room) - w / 2),
                                      top ? room.origin.y : floor(CGRectGetMidY(room) - h / 2), w, h);
        if (w > best.size.width && (CGRectIsNull(camera) || !CGRectIntersectsRect(fit, camera))) best = fit;
    }
    return best;
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    const CGRect b = self.view.bounds, safe = UIEdgeInsetsInsetRect(b, self.view.safeAreaInsets);
    const CGRect fold = [self fold], camera = [self camera];
    const BOOL folded = !CGRectIsNull(fold), upright = b.size.height > b.size.width;
    CGRect space = b, controls = safe;
    if (CGRectIsNull(camera) && (folded || upright)) {
        space.origin.y = safe.origin.y;
        space.size.height = CGRectGetMaxY(b) - safe.origin.y;
    }
    if (folded) space.size.height = CGRectGetMinY(fold) - space.origin.y;
    // On its side the picture fills the screen under the controls, unless Settings asks for a strip of their own.
    const BOOL below = !folded && !upright && !_pad.hidden && [NSUserDefaults.standardUserDefaults boolForKey:@"controlsBelow"];
    if (below) space.size.height -= 134;             // a stick and its margins
    const CGRect picture = pictureIn(space, camera, (upright || below) && !folded && !_pad.hidden);
    if (folded || upright) {   // the controls under the picture: on the flat half of a standing Duo
        controls = b;
        controls.origin.y = folded ? CGRectGetMaxY(fold) : CGRectGetMaxY(picture);
        controls.size.height = CGRectGetMaxY(safe) - controls.origin.y;
        if (!CGRectIsNull(camera) && CGRectIntersectsRect(controls, camera)) controls = CGRectIntersection(controls, safe);
    }
    _game.frame = picture;
    if (below) controls.size.height = CGRectGetMaxY(b) + 6 - controls.origin.y;
    _pad.frame = b;
    _pad.low = below || folded || upright;
    _pad.area = controls;
    _busy.center = CGPointMake(CGRectGetMidX(picture), CGRectGetMidY(picture));
    _fps.frame = CGRectMake(CGRectGetMidX(picture) - 30, CGRectGetMinY(picture) + 4, 60, 18);
    _fps.textAlignment = NSTextAlignmentCenter;
}

- (void)startOrExplain
{
    NSArray<NSString *> *missing = missingFiles();
    if (missing.count) { [self explain:missing]; return; }
    [_setup.superview removeFromSuperview];
    _setup = nil;
    _running = YES;
    [self showPad:YES];
    [_busy startAnimating];
    UIApplication.sharedApplication.idleTimerDisabled = YES;

    logToFile();
    setGameEnvironment();
    SDL_SetMainReady();
    rsx_metal_backend_ios_set_layer((__bridge void *)_game.layer);
    [self.view layoutIfNeeded];

    pthread_attr_t attr;
    pthread_t thread;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u << 20);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_create(&thread, &attr, gameThread, NULL);
    pthread_attr_destroy(&attr);

    __weak typeof(self) weak = self;
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { [weak tick]; }];
}

- (void)tick
{
    const double fps = rsx_metal_backend_ios_fps();
    if (fps > 0) [_busy stopAnimating];
    // Documents/settings.ini is the game's own file; these switches are the app's, in the Settings app.
    _fps.hidden = ![NSUserDefaults.standardUserDefaults boolForKey:@"showFPS"];
    _fps.text = [NSString stringWithFormat:@"%.0f fps", fps];
}

- (void)explain:(NSArray<NSString *> *)missing
{
    if (!_setup) {
        // An empty folder to drop the files in, so it shows in the Files app.
        [NSFileManager.defaultManager createDirectoryAtPath:gameData() withIntermediateDirectories:YES attributes:nil error:nil];
        UILabel *title = [UILabel new];
        title.text = @"PAIN needs your game files";
        title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle1];
        title.accessibilityTraits = UIAccessibilityTraitHeader;
        _setupText = [UILabel new];
        _setupText.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        UIButtonConfiguration *look = [UIButtonConfiguration filledButtonConfiguration];
        look.title = @"Check again";
        UIButton *again = [UIButton buttonWithConfiguration:look primaryAction:
            [UIAction actionWithHandler:^(UIAction *action) { [self startOrExplain]; }]];
        _setup = [[UIStackView alloc] initWithArrangedSubviews:@[ title, _setupText, again ]];
        _setup.axis = UILayoutConstraintAxisVertical;
        _setup.alignment = UIStackViewAlignmentLeading;
        _setup.spacing = 16;
        for (UILabel *label in @[ title, _setupText ]) {
            label.textColor = UIColor.whiteColor;
            label.numberOfLines = 0;
            label.adjustsFontForContentSizeCategory = YES;
        }
        _setup.translatesAutoresizingMaskIntoConstraints = NO;
        UIScrollView *scroll = [UIScrollView new];
        scroll.translatesAutoresizingMaskIntoConstraints = NO;
        [scroll addSubview:_setup];
        [self.view addSubview:scroll];
        UILayoutGuide *safe = self.view.safeAreaLayoutGuide, *content = scroll.contentLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
            [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
            [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
            [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
            [_setup.topAnchor constraintEqualToAnchor:content.topAnchor constant:24],
            [_setup.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-24],
            [_setup.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
            [_setup.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
            [_setup.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-48],
        ]];
    }
    _setupText.text = [NSString stringWithFormat:
        @"Copy the prepared GameData folder into On My iPhone › PAIN with the Files app, or into PAIN on the Files tab "
        @"of this iPhone in the Finder.\n\nMissing: %@", [missing componentsJoinedByString:@", "]];
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, _setupText);
}

@end

// ---- the app ---------------------------------------------------------------------------------------------------

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic) UIWindow *window;
@end
@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options
{
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [GameController new];
    [self.window makeKeyAndVisible];
}
// iOS refuses GPU work from the background: the renderer waits, the game with it, and iOS then suspends the process.
- (void)sceneDidEnterBackground:(UIScene *)scene { rsx_metal_backend_ios_set_background(1); }
- (void)sceneWillEnterForeground:(UIScene *)scene { rsx_metal_backend_ios_set_background(0); }
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
@end

int main(int argc, char **argv)
{
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
