// Make the SDL window behave like an ordinary Mac app.
#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>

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
        panel.hasShadow = YES;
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
        panel.level = NSStatusWindowLevel;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
        [panel orderFrontRegardless];
    }
}

// The shadow follows what is drawn. SDL leaves transparent windows without one.
void eco_mac_shadow(void *window) {
    @autoreleasepool {
        NSWindow *panel = (__bridge NSWindow *)window;
        panel.hasShadow = YES;
        [panel invalidateShadow];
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
