#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <sys/resource.h>
#import <malloc/malloc.h>

@interface WinOnMacBridgeController : NSObject
@property (nonatomic, assign) BOOL isPaused;
@property (nonatomic, strong) NSButton *pauseResumeButton;
+ (instancetype)shared;
- (void)setup;
- (void)restoreWindow100;
- (void)toggleFullscreen;
- (void)togglePauseFromTitlebar;
- (void)applyPauseResourceReclaim;
- (void)applyResumeResourceRestore;
- (void)triggerTurboDiet;
- (void)openSharedFolder;
@end

@implementation WinOnMacBridgeController

+ (instancetype)shared {
    static WinOnMacBridgeController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[WinOnMacBridgeController alloc] init];
    });
    return instance;
}

- (NSMenuItem *)viewMenuItemTitled:(NSString *)title {
    NSMenu *mainMenu = [NSApp mainMenu];
    if (!mainMenu) return nil;
    NSMenuItem *viewBarItem = [mainMenu itemWithTitle:@"View"];
    if (!viewBarItem || !viewBarItem.submenu) return nil;
    return [viewBarItem.submenu itemWithTitle:title];
}

- (NSWindow *)qemuMainWindow {
    for (NSWindow *win in [NSApp windows]) {
        NSString *clsName = NSStringFromClass([win class]);
        if ([clsName containsString:@"NSToolbarFullScreen"] || [clsName containsString:@"NSPopup"]) {
            continue;
        }
        if (win.contentView && [NSStringFromClass([win.contentView class]) containsString:@"QemuCocoaView"]) {
            return win;
        }
    }
    return [NSApp mainWindow] ?: [[NSApp windows] firstObject];
}

- (BOOL)isCurrentlyFullscreen {
    for (NSWindow *win in [NSApp windows]) {
        if ((win.styleMask & NSWindowStyleMaskFullScreen) != 0) {
            return YES;
        }
    }
    NSMenuItem *fsItem = [self viewMenuItemTitled:@"Enter Fullscreen"];
    if (fsItem && fsItem.state == NSControlStateValueOn) {
        return YES;
    }
    return NO;
}

- (void)ensureZoomAndInterpolation {
    NSMenuItem *zoomFit = [self viewMenuItemTitled:@"Zoom To Fit"];
    if (zoomFit && zoomFit.state == NSControlStateValueOff && zoomFit.action) {
        [NSApp sendAction:zoomFit.action to:zoomFit.target from:zoomFit];
    }
    NSMenuItem *zoomInterp = [self viewMenuItemTitled:@"Zoom Interpolation"];
    if (zoomInterp && zoomInterp.state == NSControlStateValueOff && zoomInterp.action) {
        [NSApp sendAction:zoomInterp.action to:zoomInterp.target from:zoomInterp];
    }
}

- (void)apply100PercentSizeAndCenter {
    [self ensureZoomAndInterpolation];
    NSWindow *win = [self qemuMainWindow];
    if (!win) return;
    
    NSScreen *screen = win.screen ?: [NSScreen mainScreen];
    NSRect visible = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    
    const char *envW = getenv("WINONMAC_TARGET_WIDTH");
    const char *envH = getenv("WINONMAC_TARGET_HEIGHT");
    CGFloat desiredW = (envW && atoi(envW) >= 800) ? (CGFloat)atoi(envW) : 1440.0;
    CGFloat desiredH = (envH && atoi(envH) >= 600) ? (CGFloat)atoi(envH) : 900.0;
    
    CGFloat maxW = visible.size.width - 36.0;
    CGFloat maxH = visible.size.height - 56.0;
    CGFloat scale = MIN(1.0, MIN(maxW / desiredW, maxH / desiredH));
    CGFloat targetW = round(desiredW * scale);
    CGFloat targetH = round(desiredH * scale);
    
    [win setContentSize:NSMakeSize(targetW, targetH)];
    
    NSRect winFrame = win.frame;
    CGFloat newX = round(visible.origin.x + (visible.size.width - winFrame.size.width) * 0.5);
    CGFloat newY = round(visible.origin.y + (visible.size.height - winFrame.size.height) * 0.5);
    [win setFrameOrigin:NSMakePoint(newX, newY)];
    [win makeKeyAndOrderFront:nil];
}

- (void)restoreWindow100 {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        if ([self isCurrentlyFullscreen]) {
            NSMenuItem *fsItem = [self viewMenuItemTitled:@"Enter Fullscreen"];
            if (fsItem && fsItem.action) {
                [NSApp sendAction:fsItem.action to:fsItem.target from:fsItem];
            } else {
                NSWindow *win = [self qemuMainWindow];
                [win toggleFullScreen:nil];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self apply100PercentSizeAndCenter];
            });
        } else {
            [self apply100PercentSizeAndCenter];
        }
    });
}

- (void)toggleFullscreen {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        [self ensureZoomAndInterpolation];
        NSMenuItem *fsItem = [self viewMenuItemTitled:@"Enter Fullscreen"];
        if (fsItem && fsItem.action) {
            [NSApp sendAction:fsItem.action to:fsItem.target from:fsItem];
        } else {
            NSWindow *win = [self qemuMainWindow];
            if (win) {
                [win toggleFullScreen:nil];
            }
        }
    });
}

// Override QemuCocoaAppController's verifyQuit and windowShouldClose: so "Are you sure you want to quit QEMU?" never pops up; clicking (x) cleanly pauses & hides instead
static BOOL winOnMac_verifyQuit(id self, SEL _cmd) {
    return NO;
}

static BOOL winOnMac_windowShouldClose(id self, SEL _cmd, id sender) {
    if (![WinOnMacBridgeController shared].isPaused) {
        [[WinOnMacBridgeController shared] togglePauseFromTitlebar];
    } else {
        [NSApp hide:nil];
    }
    return NO;
}

- (void)suppressQemuQuitConfirmationDialog {
    Class appCtrlCls = NSClassFromString(@"QemuCocoaAppController");
    if (!appCtrlCls) return;
    Method mVerify = class_getInstanceMethod(appCtrlCls, NSSelectorFromString(@"verifyQuit"));
    if (mVerify) {
        method_setImplementation(mVerify, (IMP)winOnMac_verifyQuit);
    }
    Method mClose = class_getInstanceMethod(appCtrlCls, @selector(windowShouldClose:));
    if (mClose) {
        method_setImplementation(mClose, (IMP)winOnMac_windowShouldClose);
    }
}

- (void)togglePauseFromTitlebar {
    if (self.isPaused) {
        [self applyResumeResourceRestore];
        [[NSDistributedNotificationCenter defaultCenter]
            postNotificationName:@"com.jjshim.WinOnMac.GuestAction"
                          object:nil
                        userInfo:@{@"action": @"RESUME_VM"}
              deliverImmediately:YES];
    } else {
        [self applyPauseResourceReclaim];
        [[NSDistributedNotificationCenter defaultCenter]
            postNotificationName:@"com.jjshim.WinOnMac.GuestAction"
                          object:nil
                        userInfo:@{@"action": @"PAUSE_VM"}
              deliverImmediately:YES];
    }
}

- (void)applyPauseResourceReclaim {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isPaused = YES;
        if (self.pauseResumeButton) {
            [self.pauseResumeButton setTitle:@"▶ 재개"];
        }
        malloc_zone_pressure_relief(NULL, 0);
        setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
        [NSApp hide:nil];
    });
}

- (void)applyResumeResourceRestore {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isPaused = NO;
        if (self.pauseResumeButton) {
            [self.pauseResumeButton setTitle:@"⏸ 절전"];
        }
        setpriority(PRIO_DARWIN_PROCESS, 0, 0);
        [NSApp unhideWithoutActivation];
        NSWindow *win = [self qemuMainWindow];
        if (win) {
            if (win.isMiniaturized) {
                [win deminiaturize:nil];
            }
            [NSApp activateIgnoringOtherApps:YES];
            [win makeKeyAndOrderFront:nil];
        }
    });
}

- (void)triggerTurboDiet {
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@"com.jjshim.WinOnMac.GuestAction"
                      object:nil
                    userInfo:@{@"action": @"RUN_OPTIMIZER"}
          deliverImmediately:YES];
}

- (void)openSharedFolder {
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@"com.jjshim.WinOnMac.GuestAction"
                      object:nil
                    userInfo:@{@"action": @"OPEN_SHARED_FOLDER"}
          deliverImmediately:YES];
}

- (void)attachTitlebarControlsIfNeeded {
    NSWindow *win = [self qemuMainWindow];
    if (!win) return;
    
    win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    win.titleVisibility = NSWindowTitleHidden;
    
    static char kAttachedKey;
    if (objc_getAssociatedObject(win, &kAttachedKey)) {
        return;
    }
    objc_setAssociatedObject(win, &kAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    NSView *barView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 380, 26)];
    
    NSButton *btn100 = [NSButton buttonWithTitle:@"100% 창모드" target:self action:@selector(restoreWindow100)];
    btn100.bezelStyle = NSBezelStyleAccessoryBarAction;
    btn100.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    btn100.frame = NSMakeRect(4, 2, 78, 22);
    
    NSButton *btnFull = [NSButton buttonWithTitle:@"전체화면" target:self action:@selector(toggleFullscreen)];
    btnFull.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnFull.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    btnFull.frame = NSMakeRect(86, 2, 62, 22);
    
    NSButton *btnPause = [NSButton buttonWithTitle:@"⏸ 절전" target:self action:@selector(togglePauseFromTitlebar)];
    btnPause.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnPause.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    btnPause.frame = NSMakeRect(152, 2, 60, 22);
    self.pauseResumeButton = btnPause;
    
    NSButton *btnDiet = [NSButton buttonWithTitle:@"⚡ 다이어트" target:self action:@selector(triggerTurboDiet)];
    btnDiet.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnDiet.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    btnDiet.frame = NSMakeRect(216, 2, 74, 22);
    
    NSButton *btnShare = [NSButton buttonWithTitle:@"📂 공유폴더" target:self action:@selector(openSharedFolder)];
    btnShare.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnShare.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    btnShare.frame = NSMakeRect(294, 2, 72, 22);
    
    [barView addSubview:btn100];
    [barView addSubview:btnFull];
    [barView addSubview:btnPause];
    [barView addSubview:btnDiet];
    [barView addSubview:btnShare];
    
    NSTitlebarAccessoryViewController *acc = [[NSTitlebarAccessoryViewController alloc] init];
    acc.view = barView;
    acc.layoutAttribute = NSLayoutAttributeRight;
    @try {
        [win addTitlebarAccessoryViewController:acc];
    } @catch (NSException *e) {}
}

- (void)handleDistributedCommand:(NSNotification *)note {
    NSString *cmd = note.userInfo[@"command"];
    if (!cmd) return;
    if ([cmd isEqualToString:@"WINDOW_100"]) {
        [self restoreWindow100];
    } else if ([cmd isEqualToString:@"TOGGLE_FULLSCREEN"]) {
        [self toggleFullscreen];
    } else if ([cmd isEqualToString:@"PAUSE_VM"]) {
        [self applyPauseResourceReclaim];
    } else if ([cmd isEqualToString:@"RESUME_VM"]) {
        [self applyResumeResourceRestore];
    } else if ([cmd isEqualToString:@"SMOOTH_ZOOM"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ensureZoomAndInterpolation];
        });
    }
}

- (void)setup {
    [NSApp setAppearance:[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]];
    [self suppressQemuQuitConfirmationDialog];
    
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(handleDistributedCommand:)
               name:@"com.jjshim.WinOnMac.WindowCommand"
             object:nil
         suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSWindowDidBecomeKeyNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        [self attachTitlebarControlsIfNeeded];
    }];
    
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (self.isPaused) {
            [self applyResumeResourceRestore];
            [[NSDistributedNotificationCenter defaultCenter]
                postNotificationName:@"com.jjshim.WinOnMac.GuestAction"
                              object:nil
                            userInfo:@{@"action": @"RESUME_VM"}
                  deliverImmediately:YES];
        }
    }];
    
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self suppressQemuQuitConfirmationDialog];
        [self ensureZoomAndInterpolation];
        [self attachTitlebarControlsIfNeeded];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self ensureZoomAndInterpolation];
        [self attachTitlebarControlsIfNeeded];
    });
}

@end

__attribute__((constructor))
static void initWinOnMacBridge(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[WinOnMacBridgeController shared] setup];
    });
}
