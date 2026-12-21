// The login item of Eco.app. macOS lists it by name under Open at Login, where the
// user can also turn it off. No agent file and no process of ours watches over it.
#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>
#include <pwd.h>
#include <stdlib.h>
#include <unistd.h>

// Login items belong to the account. A process started with another HOME, such as a
// test, must not change them.
int eco_login_available(void) {
    const char *home = getenv("HOME");
    struct passwd *user = getpwuid(getuid());
    char a[PATH_MAX], b[PATH_MAX];
    return home && user && realpath(home, a) && realpath(user->pw_dir, b) && strcmp(a, b) == 0;
}

// 0 turns it off, 1 turns it on, 2 only asks. Returns 0 off, 1 on, 2 waiting for the
// user in System Settings, or -1.
int eco_login_item(int action) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            SMAppService *app = SMAppService.mainAppService;
            NSError *error = nil;
            BOOL on = app.status == SMAppServiceStatusEnabled;
            if (action == 1 && !on && ![app registerAndReturnError:&error] &&
                app.status != SMAppServiceStatusRequiresApproval) return -1;
            if (action == 0 && app.status != SMAppServiceStatusNotRegistered &&
                app.status != SMAppServiceStatusNotFound && ![app unregisterAndReturnError:&error]) return -1;
            switch (app.status) {
            case SMAppServiceStatusEnabled: return 1;
            case SMAppServiceStatusRequiresApproval: return 2;
            default: return 0;
            }
        }
        return -1;
    }
}
