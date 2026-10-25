#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

@interface WinOnMacBridgeController : NSObject
+ (instancetype)shared;
- (void)setup;
- (void)restoreWindow100;
- (void)toggleFullscreen;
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
    
    CGFloat targetW = MIN(1440.0, visible.size.width - 40.0);
    CGFloat targetH = MIN(900.0, visible.size.height - 60.0);
    if (targetW < 1024.0) targetW = 1280.0;
    if (targetH < 640.0) targetH = 800.0;
    
    [win setContentSize:NSMakeSize(targetW, targetH)];
    
    NSRect winFrame = win.frame;
    CGFloat newX = visible.origin.x + (visible.size.width - winFrame.size.width) * 0.5;
    CGFloat newY = visible.origin.y + (visible.size.height - winFrame.size.height) * 0.5;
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
    
    static char kAttachedKey;
    if (objc_getAssociatedObject(win, &kAttachedKey)) {
        return;
    }
    objc_setAssociatedObject(win, &kAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    NSView *barView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 26)];
    
    NSButton *btn100 = [NSButton buttonWithTitle:@"100% 창모드" target:self action:@selector(restoreWindow100)];
    btn100.bezelStyle = NSBezelStyleAccessoryBarAction;
    btn100.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    btn100.frame = NSMakeRect(4, 2, 82, 22);
    
    NSButton *btnFull = [NSButton buttonWithTitle:@"전체화면" target:self action:@selector(toggleFullscreen)];
    btnFull.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnFull.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    btnFull.frame = NSMakeRect(90, 2, 66, 22);
    
    NSButton *btnDiet = [NSButton buttonWithTitle:@"⚡ 다이어트" target:self action:@selector(triggerTurboDiet)];
    btnDiet.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnDiet.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    btnDiet.frame = NSMakeRect(160, 2, 78, 22);
    
    NSButton *btnShare = [NSButton buttonWithTitle:@"📂 공유폴더" target:self action:@selector(openSharedFolder)];
    btnShare.bezelStyle = NSBezelStyleAccessoryBarAction;
    btnShare.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    btnShare.frame = NSMakeRect(242, 2, 74, 22);
    
    [barView addSubview:btn100];
    [barView addSubview:btnFull];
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
    } else if ([cmd isEqualToString:@"SMOOTH_ZOOM"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ensureZoomAndInterpolation];
        });
    }
}

- (void)setup {
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(handleDistributedCommand:)
               name:@"com.jjshim.WinOnMac.WindowCommand"
             object:nil
         suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self ensureZoomAndInterpolation];
        [self attachTitlebarControlsIfNeeded];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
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
