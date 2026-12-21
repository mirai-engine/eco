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
