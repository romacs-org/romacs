#import <AppKit/AppKit.h>
#include <crt_externs.h>
#include <dlfcn.h>

// Chromium consults this protocol while delivering nested events.
@protocol CrAppProtocol
- (BOOL)isHandlingSendEvent;
@end
@protocol CrAppControlProtocol <CrAppProtocol>
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent;
@end
@protocol CefAppProtocol <CrAppControlProtocol>
@end
@interface RomacsBrowserApplication : NSApplication <CefAppProtocol> { BOOL handling_; }
@end
@implementation RomacsBrowserApplication
- (BOOL)isHandlingSendEvent { return handling_; }
- (void)setHandlingSendEvent:(BOOL)v { handling_ = v; }
- (void)sendEvent:(NSEvent *)event {
    BOOL outer = handling_;
    handling_ = YES;
    [super sendEvent:event];
    handling_ = outer;
}
@end

static void *sandbox;
static void (*destroy)(void *);

static void finishSandbox(void) {
    destroy(sandbox);
}

// CEF's helper sandbox must run before loading Chromium. Keep both
// libraries resident for the process lifetime, including exit handlers.
static bool sandboxHelper(NSString *framework) {
    NSString *path = [framework stringByAppendingPathComponent:@"Libraries/libcef_sandbox.dylib"];
    void *lib = dlopen(path.fileSystemRepresentation, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
    if (!lib) return false;
    void *(*initialize)(int, char **) = dlsym(lib, "cef_sandbox_initialize");
    destroy = dlsym(lib, "cef_sandbox_destroy");
    if (!initialize || !destroy) return false;
    sandbox = initialize(*_NSGetArgc(), *_NSGetArgv());
    return sandbox && atexit(finishSandbox) == 0;
}

bool romacs_load_framework(void) {
    @autoreleasepool {
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        bool helper = [bundle.pathExtension isEqualToString:@"app"] &&
                      [bundle.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:@"Frameworks"];
        for (NSString *argument in NSProcessInfo.processInfo.arguments) {
            if (!helper && [argument hasPrefix:@"--type="]) {
                fprintf(stderr, "romacs-browser: subprocess outside its Helper bundle\n");
                return false;
            }
        }
        NSString *dir = helper ? bundle.stringByDeletingLastPathComponent :
                                 [bundle stringByAppendingPathComponent:@"Contents/Frameworks"];
        NSString *framework = [dir stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
        if (helper && !sandboxHelper(framework)) {
            fprintf(stderr, "romacs-browser: could not initialize Chromium subprocess sandbox\n");
            return false;
        }
        NSString *lib = [framework stringByAppendingPathComponent:@"Chromium Embedded Framework"];
        if (dlopen(lib.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL)) return true;
        fprintf(stderr, "romacs-browser: %s\n", dlerror());
        return false;
    }
}

void romacs_application(void) {
    @autoreleasepool {
        // Chromium reads the Cocoa scrollbar policy when computing page
        // geometry. Override only this helper's in-memory argument domain.
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSMutableDictionary *arguments = [[defaults volatileDomainForName:NSArgumentDomain] mutableCopy];
        arguments[@"AppleShowScrollBars"] = @"WhenScrolling";
        [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
        [RomacsBrowserApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}
