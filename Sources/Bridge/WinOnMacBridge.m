#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <sys/resource.h>
#import <malloc/malloc.h>

@interface WinOnMacBridgeController : NSObject
@property (nonatomic, assign) BOOL isPaused;
@property (nonatomic, strong) NSButton *pauseResumeButton;
@property (nonatomic, strong) NSPanel *fullscreenExitPanel;
@property (nonatomic, strong) NSTimer *fullscreenEdgeTimer;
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

// Two-way string table: Korean when WinOnMac (or, failing that, the system) prefers Korean, English otherwise
static BOOL WOMIsKorean(void) {
    static BOOL korean;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *forced = getenv("WINONMAC_LANG");
        NSString *lang = forced ? @(forced) : (NSLocale.preferredLanguages.firstObject ?: @"en");
        korean = [lang hasPrefix:@"ko"];
    });
    return korean;
}

static NSString *WOMText(NSString *ko, NSString *en) {
    return WOMIsKorean() ? ko : en;
}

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
    
    // QEMU maps absolute mouse input with a single height-based scale factor, so the window must keep
    // the guest's real aspect ratio or the pointer drifts horizontally. QEMU stores the guest's current
    // resolution in contentAspectRatio; prefer it over the configured size (Windows may run another mode).
    NSSize guest = win.contentAspectRatio;
    const char *envW = getenv("WINONMAC_TARGET_WIDTH");
    const char *envH = getenv("WINONMAC_TARGET_HEIGHT");
    CGFloat desiredW = (envW && atoi(envW) >= 800) ? (CGFloat)atoi(envW) : 1440.0;
    CGFloat desiredH = (envH && atoi(envH) >= 600) ? (CGFloat)atoi(envH) : 900.0;
    if (guest.width >= 320 && guest.height >= 200) {
        desiredW = guest.width;
        desiredH = guest.height;
    }
    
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
            [self.pauseResumeButton setTitle:WOMText(@" 재개", @" Resume")];
            self.pauseResumeButton.image = [NSImage imageWithSystemSymbolName:@"play.circle" accessibilityDescription:nil];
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
            [self.pauseResumeButton setTitle:WOMText(@" 절전", @" Pause")];
            self.pauseResumeButton.image = [NSImage imageWithSystemSymbolName:@"pause.circle" accessibilityDescription:nil];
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
    
    // Plain text buttons in one stack: same font, same height, centred on the title bar, no emoji
    // or bezels of different widths that made the row look uneven
    NSButton *(^textButton)(NSString *, SEL) = ^NSButton *(NSString *title, SEL action) {
        // Leading space: AppKit puts a template image flush against the title otherwise
        NSButton *btn = [NSButton buttonWithTitle:[@" " stringByAppendingString:title] target:self action:action];
        btn.bordered = NO;
        btn.imagePosition = NSImageLeading;
        btn.imageHugsTitle = YES;
        btn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        btn.contentTintColor = [NSColor secondaryLabelColor];
        [btn setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        return btn;
    };
    NSButton *btn100 = textButton(WOMText(@"100%", @"100%"), @selector(restoreWindow100));
    btn100.toolTip = WOMText(@"100% 창모드", @"100% window size");
    NSButton *btnFull = textButton(WOMText(@"전체화면", @"Full Screen"), @selector(toggleFullscreen));
    btnFull.toolTip = WOMText(@"전체화면 켜기/끄기 (⌃⌘F)", @"Toggle full screen (⌃⌘F)");
    NSButton *btnPause = textButton(WOMText(@"절전", @"Pause"), @selector(togglePauseFromTitlebar));
    btnPause.toolTip = WOMText(@"Windows 일시정지 (CPU 0%)", @"Pause Windows (0% CPU)");
    self.pauseResumeButton = btnPause;
    NSButton *btnDiet = textButton(WOMText(@"다이어트", @"Slim Down"), @selector(triggerTurboDiet));
    btnDiet.toolTip = WOMText(@"Windows 메모리·프로세스 정리", @"Free up Windows memory and processes");
    NSButton *btnShare = textButton(WOMText(@"공유 폴더", @"Shared Folder"), @selector(openSharedFolder));

    // Simple monochrome system symbols (no colour), tinted like the text
    NSImageSymbolConfiguration *symbolConfig = [NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightMedium];
    NSDictionary<NSString *, NSButton *> *symbols = @{
        @"arrow.down.right.and.arrow.up.left": btn100,
        @"arrow.up.left.and.arrow.down.right": btnFull,
        @"pause.circle": btnPause,
        @"bolt": btnDiet,
        @"folder": btnShare,
    };
    for (NSString *name in symbols) {
        NSImage *img = [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil] imageWithSymbolConfiguration:symbolConfig];
        img.template = YES;
        symbols[name].image = img;
    }

    NSStackView *barView = [NSStackView stackViewWithViews:@[btn100, btnFull, btnPause, btnDiet, btnShare]];
    barView.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    barView.alignment = NSLayoutAttributeCenterY;
    barView.spacing = 16;
    barView.edgeInsets = NSEdgeInsetsMake(0, 8, 0, 14);
    [barView layoutSubtreeIfNeeded];
    barView.frame = NSMakeRect(0, 0, barView.fittingSize.width, 28);
    // Never narrower than the title-bar buttons plus the window buttons on the left; otherwise the
    // row slides over the red/yellow/green buttons (QEMU opens a tiny window before Windows sets a mode)
    CGFloat minContentWidth = barView.frame.size.width + 90;
    win.contentMinSize = NSMakeSize(minContentWidth, round(minContentWidth * 9.0 / 16.0));
    if (win.contentLayoutRect.size.width < minContentWidth) {
        NSSize current = win.contentLayoutRect.size;
        CGFloat scale = minContentWidth / MAX(current.width, 1);
        [win setContentSize:NSMakeSize(minContentWidth, round(current.height * scale))];
    }
    
    NSTitlebarAccessoryViewController *acc = [[NSTitlebarAccessoryViewController alloc] init];
    acc.view = barView;
    acc.layoutAttribute = NSLayoutAttributeRight;
    @try {
        [win addTitlebarAccessoryViewController:acc];
    } @catch (NSException *e) {}

    // Full screen keeps Windows' aspect ratio: the Mac screen is 16:10 while Windows usually runs 16:9,
    // and stretching distorts everything. QEMU's view goes into a black container and is sized to fit.
    __block NSSize guestAspect = win.contentAspectRatio;
    void (^layoutGuestView)(void) = ^{
        NSView *container = win.contentView;
        if (![container.identifier isEqualToString:@"WinOnMacLetterbox"]) return;
        NSView *guestView = container.subviews.firstObject;
        NSRect bounds = container.bounds;
        // QEMU keeps the view's bounds in guest pixels and maps the mouse through them. A frame change
        // rescales the bounds, so put the guest size back afterwards.
        NSSize guestPixels = guestView.bounds.size;
        if ((win.styleMask & NSWindowStyleMaskFullScreen) && guestAspect.width > 0 && guestAspect.height > 0) {
            CGFloat k = MIN(bounds.size.width / guestAspect.width, bounds.size.height / guestAspect.height);
            CGFloat w = round(guestAspect.width * k), h = round(guestAspect.height * k);
            guestView.frame = NSMakeRect(round((bounds.size.width - w) / 2), round((bounds.size.height - h) / 2), w, h);
        } else {
            guestView.frame = bounds;
        }
        if (guestPixels.width >= 1 && guestPixels.height >= 1) [guestView setBoundsSize:guestPixels];
        if ([guestView respondsToSelector:@selector(updateBounds)]) [guestView performSelector:@selector(updateBounds)];
    };
    [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillEnterFullScreenNotification
                                                      object:win
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        NSSize a = win.contentAspectRatio;
        if (a.width >= 1 && a.height >= 1) guestAspect = a;
        else guestAspect = win.contentLayoutRect.size;
        NSView *current = win.contentView;
        if (![current.identifier isEqualToString:@"WinOnMacLetterbox"]) {
            NSResponder *focus = win.firstResponder;
            [current retain];
            NSView *container = [[NSView alloc] initWithFrame:current.frame];
            container.identifier = @"WinOnMacLetterbox";
            container.wantsLayer = YES;
            container.layer.backgroundColor = NSColor.blackColor.CGColor;
            container.autoresizesSubviews = NO;
            win.contentView = container;
            current.autoresizingMask = NSViewNotSizable;
            [container addSubview:current];
            [current release];
            [container release];
            [win makeFirstResponder:(focus && focus != win) ? focus : current];
        }
    }];
    for (NSNotificationName name in @[NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification]) {
        [[NSNotificationCenter defaultCenter] addObserverForName:name object:win queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) { layoutGuestView(); }];
    }
    layoutGuestView = [layoutGuestView copy];

    // QEMU resizes the window itself whenever Windows changes mode (boot screens are 640-800 px wide),
    // which bypasses contentMinSize. Scale it back up, keeping the guest's aspect ratio for the mouse.
    [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidResizeNotification
                                                      object:win
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        static BOOL adjusting = NO;
        layoutGuestView();
        if (adjusting || (win.styleMask & NSWindowStyleMaskFullScreen)) return;
        NSSize current = win.contentLayoutRect.size;
        if (current.width >= minContentWidth || current.width < 1) return;
        adjusting = YES;
        CGFloat k = minContentWidth / current.width;
        [win setContentSize:NSMakeSize(minContentWidth, round(current.height * k))];
        adjusting = NO;
    }];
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

// MARK: - Mac shortcuts: Command acts as Control inside the Windows window

// Device-dependent modifier bits (IOLLEvent.h)
#define WOM_DEVICE_LCTL 0x00000001
#define WOM_DEVICE_LCMD 0x00000008
#define WOM_DEVICE_RCMD 0x00000010

static IMP winOnMac_originalSendEvent = NULL;
// Set while a Command press was reported to the guest as Control, so its release is translated too
// even if the guest window lost key status in between (otherwise Control would stay held in Windows)
static BOOL winOnMac_commandRemapped = NO;

static BOOL winOnMac_isGuestWindowKey(void) {
    NSWindow *w = [NSApp keyWindow];
    return w && [NSStringFromClass([w.contentView class]) containsString:@"QemuCocoaView"];
}

// QEMU keeps Command combos for its own menus unless the mouse is grabbed, so Cmd+C / Cmd+V never reach
// Windows. Rewrite Command into Control before QEMU sees the event: Cmd+C becomes Ctrl+C, and the
// Command key itself is reported as the Control key so presses and releases stay balanced.
static NSEvent *winOnMac_remapCommandToControl(NSEvent *event) {
    NSEventType type = event.type;
    if (type != NSEventTypeKeyDown && type != NSEventTypeKeyUp && type != NSEventTypeFlagsChanged) return event;
    BOOL isCommandKey = (type == NSEventTypeFlagsChanged) && (event.keyCode == 55 || event.keyCode == 54);
    BOOL pendingRelease = isCommandKey && winOnMac_commandRemapped && !(event.modifierFlags & NSEventModifierFlagCommand);
    if (!winOnMac_isGuestWindowKey() && !pendingRelease) return event;
    if (!(event.modifierFlags & NSEventModifierFlagCommand) && !isCommandKey) return event;
    
    CGEventRef cg = CGEventCreateCopy(event.CGEvent);
    if (!cg) return event;
    CGEventFlags flags = CGEventGetFlags(cg);
    if (flags & kCGEventFlagMaskCommand) {
        flags &= ~(kCGEventFlagMaskCommand | WOM_DEVICE_LCMD | WOM_DEVICE_RCMD);
        flags |= kCGEventFlagMaskControl | WOM_DEVICE_LCTL;
    }
    CGEventSetFlags(cg, flags);
    if (isCommandKey) {
        winOnMac_commandRemapped = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
        // kVK_Command (55) / kVK_RightCommand (54) -> kVK_Control (59) / kVK_RightControl (62)
        CGEventSetIntegerValueField(cg, kCGKeyboardEventKeycode, event.keyCode == 54 ? 62 : 59);
    }
    NSEvent *mapped = [NSEvent eventWithCGEvent:cg];
    CFRelease(cg);
    return mapped ?: event;
}

// QEMU maps the mouse from the event's window coordinates and assumes its view starts at the window
// origin. With full-screen black bars the view is offset, so shift mouse events into the view's space.
static NSEvent *winOnMac_letterboxAdjusted(NSEvent *event) {
    switch (event.type) {
        case NSEventTypeMouseMoved: case NSEventTypeLeftMouseDown: case NSEventTypeLeftMouseUp:
        case NSEventTypeLeftMouseDragged: case NSEventTypeRightMouseDown: case NSEventTypeRightMouseUp:
        case NSEventTypeRightMouseDragged: case NSEventTypeOtherMouseDown: case NSEventTypeOtherMouseUp:
        case NSEventTypeOtherMouseDragged: break;
        default: return event;
    }
    NSWindow *win = event.window;
    NSView *container = win.contentView;
    if (!win || ![container.identifier isEqualToString:@"WinOnMacLetterbox"]) return event;
    NSView *guestView = container.subviews.firstObject;
    NSPoint origin = guestView.frame.origin;
    if (origin.x == 0 && origin.y == 0) return event;
    NSSize size = guestView.frame.size;
    NSPoint p = event.locationInWindow;
    p.x = MIN(MAX(p.x - origin.x, 0), size.width - 1);
    p.y = MIN(MAX(p.y - origin.y, 0), size.height - 1);
    NSEvent *adjusted = [NSEvent mouseEventWithType:event.type location:p modifierFlags:event.modifierFlags
                                          timestamp:event.timestamp windowNumber:event.windowNumber context:nil
                                        eventNumber:event.eventNumber clickCount:event.clickCount pressure:event.pressure];
    return adjusted ?: event;
}

static void winOnMac_sendEvent(id self, SEL _cmd, NSEvent *event) {
    if (!winOnMac_originalSendEvent) return;
    event = winOnMac_letterboxAdjusted(event);
    // Control-Command-F is the macOS full-screen shortcut. Plain Command-F can't be used any more
    // because Command is sent to Windows as Control, so this one is handled here and never forwarded.
    if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) && event.keyCode == 3 /* F */) {
        NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        if ((mods & NSEventModifierFlagCommand) && (mods & NSEventModifierFlagControl)) {
            if (event.type == NSEventTypeKeyDown && !event.isARepeat) {
                [[WinOnMacBridgeController shared] toggleFullscreen];
            }
            return;
        }
    }
    ((void (*)(id, SEL, NSEvent *))winOnMac_originalSendEvent)(self, _cmd, winOnMac_remapCommandToControl(event));
}

- (void)installCommandAsControl {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class appCls = [NSApp class];
        Method m = class_getInstanceMethod(appCls, @selector(sendEvent:));
        if (!m) return;
        // Add an override on QEMU's own class if it only inherits sendEvent:, so NSApplication stays untouched
        if (class_addMethod(appCls, @selector(sendEvent:), (IMP)winOnMac_sendEvent, method_getTypeEncoding(m))) {
            winOnMac_originalSendEvent = method_getImplementation(m);
        } else {
            winOnMac_originalSendEvent = method_setImplementation(m, (IMP)winOnMac_sendEvent);
        }
    });
}

// MARK: - Drop files on the Windows window to save them on the Windows desktop

static NSArray<NSString *> *winOnMac_filePaths(id<NSDraggingInfo> info) {
    NSArray<NSURL *> *urls = [[info draggingPasteboard] readObjectsForClasses:@[[NSURL class]]
                                                                     options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *u in urls) {
        if (u.path) [paths addObject:u.path];
    }
    return paths;
}

static NSDragOperation winOnMac_draggingEntered(id self, SEL _cmd, id<NSDraggingInfo> info) {
    return winOnMac_filePaths(info).count > 0 ? NSDragOperationCopy : NSDragOperationNone;
}

static NSDragOperation winOnMac_draggingUpdated(id self, SEL _cmd, id<NSDraggingInfo> info) {
    return winOnMac_draggingEntered(self, _cmd, info);
}

static BOOL winOnMac_prepareForDrag(id self, SEL _cmd, id<NSDraggingInfo> info) {
    return YES;
}

static BOOL winOnMac_performDrag(id self, SEL _cmd, id<NSDraggingInfo> info) {
    NSArray<NSString *> *paths = winOnMac_filePaths(info);
    if (paths.count == 0) return NO;
    // The manager app owns the transfer queue and the guest agent connection
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@"com.jjshim.WinOnMac.GuestAction"
                      object:nil
                    userInfo:@{@"action": @"SEND_FILES", @"paths": paths,
                               @"token": [NSString stringWithUTF8String:getenv("WINONMAC_DROP_TOKEN") ?: ""]}
          deliverImmediately:YES];
    return YES;
}

- (void)installFileDropTarget {
    NSWindow *win = [self qemuMainWindow];
    NSView *view = win.contentView;
    if (!view || ![NSStringFromClass([view class]) containsString:@"QemuCocoaView"]) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [view class];
        class_addMethod(cls, @selector(draggingEntered:), (IMP)winOnMac_draggingEntered, "Q@:@");
        class_addMethod(cls, @selector(draggingUpdated:), (IMP)winOnMac_draggingUpdated, "Q@:@");
        class_addMethod(cls, @selector(prepareForDragOperation:), (IMP)winOnMac_prepareForDrag, "B@:@");
        class_addMethod(cls, @selector(performDragOperation:), (IMP)winOnMac_performDrag, "B@:@");
    });
    [view registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
}

// MARK: - Hide the QEMU brand (window title, app menu, Dock icon)

static IMP winOnMac_originalSetTitle = NULL;

static void winOnMac_setTitle(id self, SEL _cmd, NSString *title) {
    // QEMU rewrites the title on mouse grab ("QEMU - (Press ⌃⌥G ...)"); always keep it as "Windows"
    if ([title hasPrefix:@"QEMU"]) {
        title = @"Windows";
    }
    ((void (*)(id, SEL, NSString *))winOnMac_originalSetTitle)(self, _cmd, title);
}

- (void)installWindowTitleOverride {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method m = class_getInstanceMethod([NSWindow class], @selector(setTitle:));
        if (m) {
            winOnMac_originalSetTitle = method_setImplementation(m, (IMP)winOnMac_setTitle);
        }
    });
    NSWindow *win = [self qemuMainWindow];
    if (win) {
        win.title = @"Windows";
    }
}

- (void)rebrandMenu:(NSMenu *)menu {
    for (NSMenuItem *item in menu.itemArray) {
        if ([item.title hasPrefix:@"About QEMU"]) {
            item.hidden = YES;
        } else if ([item.title hasPrefix:@"Quit QEMU"]) {
            item.title = WOMText(@"Windows 종료", @"Quit Windows");
        } else if ([item.title hasPrefix:@"Hide QEMU"]) {
            item.title = WOMText(@"Windows 가리기", @"Hide Windows");
        } else if ([item.title containsString:@"QEMU"]) {
            item.title = [item.title stringByReplacingOccurrencesOfString:@"QEMU" withString:@"Windows"];
        }
        if (item.submenu) {
            [self rebrandMenu:item.submenu];
        }
    }
}

- (NSImage *)dockIconImage {
    // Same look as the WinOnMac sidebar tile: Windows-blue gradient with a four-pane glyph
    return [NSImage imageWithSize:NSMakeSize(512, 512) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        NSRect tile = NSInsetRect(rect, 50, 50);
        NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:tile xRadius:92 yRadius:92];
        NSGradient *gradient = [[NSGradient alloc] initWithColors:@[
            [NSColor colorWithSRGBRed:0.03 green:0.16 blue:0.42 alpha:1],
            [NSColor colorWithSRGBRed:0.07 green:0.36 blue:0.82 alpha:1],
            [NSColor colorWithSRGBRed:0.36 green:0.64 blue:0.98 alpha:1]
        ]];
        [gradient drawInBezierPath:shape angle:45];

        [[NSColor whiteColor] setFill];
        CGFloat glyph = 180, gap = 14, pane = (glyph - gap) / 2;
        CGFloat x0 = NSMidX(tile) - glyph / 2, y0 = NSMidY(tile) - glyph / 2;
        for (int r = 0; r < 2; r++) {
            for (int c = 0; c < 2; c++) {
                NSRect p = NSMakeRect(x0 + c * (pane + gap), y0 + r * (pane + gap), pane, pane);
                [[NSBezierPath bezierPathWithRoundedRect:p xRadius:8 yRadius:8] fill];
            }
        }
        return YES;
    }];
}

- (void)applyBranding {
    [NSApp setApplicationIconImage:[self dockIconImage]];
    [self installWindowTitleOverride];
    if ([NSApp mainMenu]) {
        [self rebrandMenu:[NSApp mainMenu]];
    }
}

// MARK: - Way out of full screen: a small bar slides in when the pointer touches the top edge

- (NSPanel *)makeFullscreenExitPanel {
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 330, 40)
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:YES];
    panel.releasedWhenClosed = NO;
    [panel autorelease];  // built without ARC; the fullscreenExitPanel property keeps it
    panel.level = NSStatusWindowLevel;
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.hidesOnDeactivate = NO;
    panel.becomesKeyOnlyIfNeeded = YES;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary
                             | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSVisualEffectView *bg = [[[NSVisualEffectView alloc] initWithFrame:panel.contentView.bounds] autorelease];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.state = NSVisualEffectStateActive;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 12;
    bg.layer.masksToBounds = YES;
    bg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [panel.contentView addSubview:bg];

    NSButton *exitBtn = [NSButton buttonWithTitle:WOMText(@"전체화면 끝내기  ⌃⌘F", @"Exit Full Screen  ⌃⌘F")
                                           target:self action:@selector(exitFullscreenFromBar)];
    NSButton *sizeBtn = [NSButton buttonWithTitle:WOMText(@"100% 창모드", @"100% Window")
                                           target:self action:@selector(restoreWindow100FromBar)];
    CGFloat x = 8;
    for (NSButton *b in @[exitBtn, sizeBtn]) {
        b.bezelStyle = NSBezelStyleRounded;
        b.controlSize = NSControlSizeRegular;
        b.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        [b sizeToFit];
        b.frame = NSMakeRect(x, 6, b.frame.size.width + 6, 28);
        x += b.frame.size.width + 6;
        [bg addSubview:b];
    }
    [panel setContentSize:NSMakeSize(x + 2, 40)];
    return panel;
}

- (void)exitFullscreenFromBar {
    [self.fullscreenExitPanel orderOut:nil];
    if ([self isCurrentlyFullscreen]) [self toggleFullscreen];
}

- (void)restoreWindow100FromBar {
    [self.fullscreenExitPanel orderOut:nil];
    [self restoreWindow100];
}

- (void)checkFullscreenTopEdge {
    BOOL fullscreen = [self isCurrentlyFullscreen];
    NSPanel *panel = self.fullscreenExitPanel;
    // Only while the Windows window is the active, visible app (not from another app or Space, not when paused/hidden)
    if (!fullscreen || !NSApp.isActive || NSApp.isHidden) {
        if (panel.isVisible) [panel orderOut:nil];
        return;
    }
    NSWindow *win = [self qemuMainWindow];
    NSScreen *screen = win.screen ?: [NSScreen mainScreen];
    if (!screen) return;
    NSPoint mouse = [NSEvent mouseLocation];
    NSRect sf = screen.frame;
    if (!NSPointInRect(mouse, NSInsetRect(sf, -1, -1))) return;
    if (!panel) {
        panel = [self makeFullscreenExitPanel];
        self.fullscreenExitPanel = panel;
    }
    NSRect pf = panel.frame;
    NSRect target = NSMakeRect(round(NSMidX(sf) - pf.size.width / 2), NSMaxY(sf) - pf.size.height - 8, pf.size.width, pf.size.height);
    BOOL atTopEdge = mouse.y >= NSMaxY(sf) - 3;
    BOOL overPanel = panel.isVisible && NSPointInRect(mouse, NSInsetRect(target, -24, -24));
    if (atTopEdge && !panel.isVisible) {
        [panel setFrame:target display:NO];
        [panel orderFrontRegardless];
    } else if (!atTopEdge && !overPanel && panel.isVisible) {
        [panel orderOut:nil];
    }
}

- (void)startFullscreenEdgeWatcher {
    if (self.fullscreenEdgeTimer) return;
    self.fullscreenEdgeTimer = [NSTimer scheduledTimerWithTimeInterval:0.15
                                                                target:self
                                                              selector:@selector(checkFullscreenTopEdge)
                                                              userInfo:nil
                                                               repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.fullscreenEdgeTimer forMode:NSRunLoopCommonModes];
}

- (void)setup {
    [NSApp setAppearance:[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]];
    [self applyBranding];
    [self suppressQemuQuitConfirmationDialog];
    [self installCommandAsControl];
    [self startFullscreenEdgeWatcher];
    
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
        [self installFileDropTarget];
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
        [self applyBranding];
        [self suppressQemuQuitConfirmationDialog];
        [self ensureZoomAndInterpolation];
        [self attachTitlebarControlsIfNeeded];
        [self installFileDropTarget];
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
