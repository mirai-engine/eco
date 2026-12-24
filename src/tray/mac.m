// Make the SDL window behave like an ordinary Mac app.
#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <objc/runtime.h>

static int reopened, login;

@interface EcoReopen : NSObject
@end
@implementation EcoReopen
- (void)reopen:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    (void)event; (void)reply;
    reopened = 1;
}
@end

// Before SDL starts the application, to see why macOS opened it.
void eco_mac_prepare(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification
                                                    object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        NSAppleEventDescriptor *event = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
        login = event.eventID == kAEOpenApplication &&
                [event paramDescriptorForKeyword:keyAEPropData].enumCodeValue == keyAELaunchedAsLogInItem;
    }];
}

// After it. Opening Eco again from Finder, Launchpad or Spotlight brings the window back.
void eco_mac_started(void) {
    static EcoReopen *handler;
    handler = [EcoReopen new];
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:handler andSelector:@selector(reopen:reply:)
                                                   forEventClass:kCoreEventClass andEventID:kAEReopenApplication];
    // App Nap would delay the word that keeps a screen session alive.
    static id<NSObject> activity;
    activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                            reason:@"Shows who uses the screen"];
    (void)activity;
}

// A window over everything, full-screen apps too, that never takes the keyboard from the app in use.
@interface EcoPanel : NSPanel
@end
@implementation EcoPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// The first click counts, as this window never has the keyboard to get another.
@interface EcoPanelView : NSView
@end
@implementation EcoPanelView
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
@end

void *eco_mac_panel(void) {
    @autoreleasepool {
        EcoPanel *panel = [[EcoPanel alloc] initWithContentRect:NSMakeRect(0, 0, 400, 40)
                                                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                        backing:NSBackingStoreBuffered defer:NO];
        panel.contentView = [EcoPanelView new];
        panel.hidesOnDeactivate = NO;
        panel.canHide = NO;
        panel.releasedWhenClosed = NO;
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.hasShadow = NO; // it draws a grey line around
        panel.level = NSStatusWindowLevel;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
        return (void *)CFBridgingRetain(panel);
    }
}

// SDL sets a few of these again when it adopts the window.
void eco_mac_front(void *window) {
    @autoreleasepool {
        NSWindow *panel = (__bridge NSWindow *)window;
        panel.hasShadow = NO;
        panel.level = NSStatusWindowLevel;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
        [panel orderFrontRegardless];
    }
}

int eco_mac_at_login(void) { return login; }
int eco_mac_reopened(void) { int value = reopened; reopened = 0; return value; }

// In the Dock and the app switcher only while the window is open.
void eco_mac_window(int visible) {
    @autoreleasepool {
        if (visible) {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            [NSApp unhide:nil];
            [NSApp activateIgnoringOtherApps:YES];
        } else {
            [NSApp hide:nil];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        }
    }
}

// Eco's own header is the title bar: the buttons of the window are in it, and its empty parts move the window.
static NSWindow *framed;
static int header_height;
static int (*header_empty)(int x, int y);
#define EDGE 16 // in line with the cards
#define BORDER 4 // of the window, to resize it

static BOOL full_screen(void) { return (framed.styleMask & NSWindowStyleMaskFullScreen) != 0; }

// macOS puts the buttons back where it wants them each time that it lays out the window.
static void place_buttons(void) {
    static BOOL placing;
    if (placing || full_screen()) return;
    NSButton *close = [framed standardWindowButton:NSWindowCloseButton];
    NSView *bar = close.superview.superview;
    if (!bar) return;
    placing = YES;
    [bar setFrame:NSMakeRect(0, NSHeight(framed.frame) - header_height, NSWidth(framed.frame), header_height)];
    CGFloat step = NSMinX([framed standardWindowButton:NSWindowMiniaturizeButton].frame) - NSMinX(close.frame);
    for (int i = 0; i < 3; i++) {
        NSButton *button = [framed standardWindowButton:(NSWindowButton)i];
        [button setFrameOrigin:NSMakePoint(EDGE + i * step, (header_height - NSHeight(button.frame)) / 2)];
    }
    placing = NO;
}

// SDL sets the style again after full screen, and does not see that the page grew.
static void join_header(void) {
    if (!(framed.styleMask & NSWindowStyleMaskFullSizeContentView)) {
        NSResponder *next = framed.contentView.nextResponder;
        framed.styleMask |= NSWindowStyleMaskFullSizeContentView;
        framed.contentView.nextResponder = next;
        [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidResizeNotification object:framed];
    }
    place_buttons();
}

// Without this macOS takes every press in the first points of the page as one that moves the window.
static NSRect whole_view(NSView *view, SEL name) { (void)name; return view.bounds; }

static NSEvent *press(NSEvent *event) {
    NSPoint at = event.locationInWindow;
    int y = (int)(NSHeight(framed.frame) - at.y);
    if (event.window != framed || full_screen() || y < BORDER || y >= header_height ||
        at.x < BORDER || at.x >= NSWidth(framed.frame) - BORDER) return event;
    for (int i = 0; i < 3; i++) {
        NSButton *button = [framed standardWindowButton:(NSWindowButton)i];
        if (NSPointInRect(at, [button convertRect:button.bounds toView:nil])) return event;
    }
    if (!header_empty((int)at.x, y)) return event;
    if (event.clickCount == 2) {
        // What the owner chose in System Settings for a double click on a title bar.
        NSString *action = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleActionOnDoubleClick"];
        if ([action isEqualToString:@"Minimize"]) [framed performMiniaturize:nil];
        else if (![action isEqualToString:@"None"]) [framed performZoom:nil];
        return nil;
    }
    if (!framed.keyWindow) [framed makeKeyAndOrderFront:nil];
    [framed performWindowDragWithEvent:event];
    return nil;
}

void eco_mac_header(void *window, int height, int (*empty)(int x, int y)) {
    @autoreleasepool {
        framed = (__bridge NSWindow *)window;
        header_height = height;
        header_empty = empty;
        framed.titlebarAppearsTransparent = YES;
        framed.titleVisibility = NSWindowTitleHidden;
        framed.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        class_replaceMethod(framed.contentView.class, NSSelectorFromString(@"_opaqueRectForWindowMoveWhenInTitlebar"),
                            (IMP)whole_view, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
        NSButton *close = [framed standardWindowButton:NSWindowCloseButton];
        for (NSView *view in @[close, close.superview.superview]) {
            view.postsFrameChangedNotifications = YES;
            [NSNotificationCenter.defaultCenter addObserverForName:NSViewFrameDidChangeNotification object:view queue:nil
                                                        usingBlock:^(NSNotification *note) { (void)note; place_buttons(); }];
        }
        // SDL gives the window a title bar on the way to full screen and does not take its height back.
        static NSRect before;
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillEnterFullScreenNotification object:framed queue:nil
                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            before = [framed contentRectForFrameRect:framed.frame];
            framed.titlebarAppearsTransparent = NO; // it comes down over the page with the menu bar
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidExitFullScreenNotification object:framed queue:nil
                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            join_header();
            [framed setFrame:before display:YES];
            framed.titlebarAppearsTransparent = YES;
        }];
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *event) { return press(event); }];
        join_header();
    }
}

// Where the header is free of the buttons. In full screen macOS hides them.
int eco_mac_header_start(void) {
    if (!framed || full_screen()) return 0;
    place_buttons();
    return (int)ceil(NSMaxX([framed standardWindowButton:NSWindowZoomButton].frame));
}

void eco_mac_settings(int page) {
    @autoreleasepool {
        if (page == 0) {
            if (@available(macOS 13.0, *)) [SMAppService openSystemSettingsLoginItems];
            return;
        }
        NSString *name = page == 1 ? @"Privacy_ScreenCapture" : @"Privacy_Accessibility";
        NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:name];
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
    }
}
