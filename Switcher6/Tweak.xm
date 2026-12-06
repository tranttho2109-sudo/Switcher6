#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Accelerate/Accelerate.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <signal.h>

// ============================================================================
// Switcher6 v1.3.7 — 60 FPS Fluid iPhone X Gestures + Sharp Retina Card Switcher
// Built for iPhone 4S (iOS 6, armv7, 512MB RAM, PowerVR SGX543):
// - Clean in-app UIWindow snapshots (never captures AssistiveTouch menu/dot!)
// - GPU-rasterized live in-app drag (1x texture bake -> locked 60 FPS on SGX543!)
// - Fluid modern iOS cubic-bezier curves + async off-screen snapshot decoding
// - Off-screen card culling (only composites visible 2-3 cards -> 60 FPS scroll!)
// - Auto-hiding translucent Home Bar (hidden when idle; adapts to landscape)
// - 100% opaque creamy vImage blurred backdrop + reliable app-to-app switching
// ============================================================================

static CFStringRef const kS6NotifyCaptureSnap       = CFSTR("com.solidglass.switcher6.captureSnap");
static CFStringRef const kS6NotifyCaptureSnapLandR  = CFSTR("com.solidglass.switcher6.captureSnapLandR");
static CFStringRef const kS6NotifyCaptureSnapLandL  = CFSTR("com.solidglass.switcher6.captureSnapLandL");
static CFStringRef const kS6NotifyGoHome            = CFSTR("com.solidglass.switcher6.goHome");
static CFStringRef const kS6NotifyOpenSwitcher      = CFSTR("com.solidglass.switcher6.openSwitcher");
static CFStringRef const kS6NotifyOpenSwitcherLandR = CFSTR("com.solidglass.switcher6.openSwitcherLandR");
static CFStringRef const kS6NotifyOpenSwitcherLandL = CFSTR("com.solidglass.switcher6.openSwitcherLandL");
static CFStringRef const kS6NotifySwitchPrev        = CFSTR("com.solidglass.switcher6.switchPrev");
static CFStringRef const kS6NotifySwitchNext        = CFSTR("com.solidglass.switcher6.switchNext");
static CFStringRef const kS6NotifyShowBar           = CFSTR("com.solidglass.switcher6.showBar");
static CFStringRef const kS6NotifyShowBarLandR      = CFSTR("com.solidglass.switcher6.showBarLandR");
static CFStringRef const kS6NotifyShowBarLandL      = CFSTR("com.solidglass.switcher6.showBarLandL");
static CFStringRef const kS6NotifyHideBar           = CFSTR("com.solidglass.switcher6.hideBar");
static CFStringRef const kS6NotifyRestoreApp        = CFSTR("com.solidglass.switcher6.restoreApp");
static CFStringRef const kS6NotifyRequestAppSnap    = CFSTR("com.solidglass.switcher6.reqSnap");
static CFStringRef const kS6NotifyAppSnapReady      = CFSTR("com.solidglass.switcher6.snapReady");

@interface SBIcon : NSObject
- (UIImage *)getIconImage:(int)format;
- (UIImage *)iconImage:(int)format;
- (UIImage *)generateIconImage:(int)format;
@end

@interface SBIconModel : NSObject
- (SBIcon *)applicationIconForDisplayIdentifier:(NSString *)bundleID;
@end

@interface SBIconController : NSObject
+ (id)sharedInstance;
- (SBIconModel *)model;
- (UIView *)contentView;
@end

@interface SBApplication : NSObject
- (NSString *)displayIdentifier;
- (NSString *)displayName;
- (BOOL)isRunning;
- (int)pid;
- (void)kill;
- (NSString *)sandboxPath;
- (NSString *)path;
- (UIImage *)defaultImage:(BOOL *)isDefault;
@end

@interface SBApplicationController : NSObject
+ (id)sharedInstance;
- (SBApplication *)applicationWithDisplayIdentifier:(NSString *)bundleID;
@end

@interface SBAppSwitcherModel : NSObject
+ (id)sharedInstance;
- (NSArray *)identifiers;
- (void)remove:(NSString *)bundleID;
@end

@interface SBUIController : NSObject
+ (id)sharedInstance;
- (BOOL)clickedMenuButton;
- (void)activateApplicationAnimated:(id)app;
- (void)activateApplicationFromSwitcher:(id)app;
- (BOOL)_toggleSwitcher;
- (void)activateSwitcher;
- (UIView *)contentView;
@end

@interface SBAwayController : NSObject
+ (id)sharedAwayControllerIfExists;
- (BOOL)isLocked;
- (void)lock;
- (void)unlockWithSound:(BOOL)sound;
- (void)_finishedUnlockAttemptWithStatus:(BOOL)status;
@end

@interface SpringBoard : UIApplication
- (SBApplication *)_accessibilityFrontMostApplication;
- (UIInterfaceOrientation)activeInterfaceOrientation;
- (BOOL)launchApplicationWithIdentifier:(NSString *)identifier suspended:(BOOL)suspended;
- (void)handleMenuDoubleTap;
- (void)applicationDidFinishLaunching:(id)application;
@end

typedef CFTypeRef (*S6CreateScreenUIImageFunc)(void);
typedef void (*S6TerminateAppFunc)(NSString *bundleID, int reason, BOOL report, NSString *description);

@class S6Manager;
static S6Manager *gSwitcherManager = nil;
static BOOL gBypassMenuHook = NO;
static BOOL gSwitcherLaunchingApp = NO;

// ============================================================================
// Safe SpringBoard Runtime Helpers (100% respondsToSelector-guarded)
// ============================================================================
typedef Boolean (*S6AXSBoolFunc)(void);

static BOOL S6IsAssistiveTouchEnabled(void) {
    // 1. Primary: query iOS 6 libAccessibility runtime directly (_AXSAssistiveTouchEnabled)
    static S6AXSBoolFunc sAXSFn = NULL;
    static BOOL sLookedUpAXS = NO;
    if (!sLookedUpAXS) {
        sLookedUpAXS = YES;
        void *h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
        if (h) {
            sAXSFn = (S6AXSBoolFunc)dlsym(h, "_AXSAssistiveTouchEnabled");
            if (!sAXSFn) sAXSFn = (S6AXSBoolFunc)dlsym(h, "AXSAssistiveTouchEnabled");
        }
        if (!sAXSFn) sAXSFn = (S6AXSBoolFunc)dlsym(RTLD_DEFAULT, "_AXSAssistiveTouchEnabled");
    }
    if (sAXSFn) {
        if (sAXSFn()) return YES;
    }

    // 2. Fallback: Accessibility preferences plist
    CFPreferencesAppSynchronize(CFSTR("com.apple.Accessibility"));
    Boolean valid = false;
    Boolean val = CFPreferencesGetAppBooleanValue(CFSTR("AssistiveTouchEnabled"),
                                                  CFSTR("com.apple.Accessibility"),
                                                  &valid);
    if (valid && val) return YES;

    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.apple.Accessibility.plist"];
    if (d) {
        id v1 = [d objectForKey:@"AssistiveTouchEnabled"];
        if (v1 && [v1 respondsToSelector:@selector(boolValue)] && [v1 boolValue]) return YES;
        id v2 = [d objectForKey:@"AssistiveTouchEnabledByiTunes"];
        if (v2 && [v2 respondsToSelector:@selector(boolValue)] && [v2 boolValue]) return YES;
    }
    return NO;
}

static BOOL S6IsDeviceLocked(void) {
    Class awayCls = NSClassFromString(@"SBAwayController");
    if (awayCls && [awayCls respondsToSelector:@selector(sharedAwayControllerIfExists)]) {
        SBAwayController *away = [awayCls sharedAwayControllerIfExists];
        if (away && [away respondsToSelector:@selector(isLocked)]) {
            return [away isLocked];
        }
    }
    return NO;
}

static SBApplication *S6FrontMostApplication(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (app && [app respondsToSelector:@selector(_accessibilityFrontMostApplication)]) {
        return [(SpringBoard *)app _accessibilityFrontMostApplication];
    }
    return nil;
}

static SBApplication *S6ApplicationForBundleID(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return nil;
    Class ctrlCls = NSClassFromString(@"SBApplicationController");
    if (ctrlCls && [ctrlCls respondsToSelector:@selector(sharedInstance)]) {
        SBApplicationController *ctrl = [ctrlCls sharedInstance];
        if (ctrl && [ctrl respondsToSelector:@selector(applicationWithDisplayIdentifier:)]) {
            return [ctrl applicationWithDisplayIdentifier:bundleID];
        }
    }
    return nil;
}

static NSArray *S6RecentBundleIdentifiers(void) {
    NSMutableArray *list = [NSMutableArray array];
    Class modelCls = NSClassFromString(@"SBAppSwitcherModel");
    if (modelCls && [modelCls respondsToSelector:@selector(sharedInstance)]) {
        SBAppSwitcherModel *model = [modelCls sharedInstance];
        if (model && [model respondsToSelector:@selector(identifiers)]) {
            NSArray *ids = [model identifiers];
            if ([ids isKindOfClass:[NSArray class]]) {
                for (id item in ids) {
                    if ([item isKindOfClass:[NSString class]]) {
                        NSString *bid = (NSString *)item;
                        if (bid.length > 0 && ![list containsObject:bid]) {
                            SBApplication *a = S6ApplicationForBundleID(bid);
                            if (a) {
                                [list addObject:bid];
                            }
                        }
                    }
                }
            }
        }
    }
    SBApplication *front = S6FrontMostApplication();
    if (front && [front respondsToSelector:@selector(displayIdentifier)]) {
        NSString *frontID = [front displayIdentifier];
        if (frontID.length > 0) {
            [list removeObject:frontID];
            [list insertObject:frontID atIndex:0];
        }
    }
    return list;
}

static void S6GoToHomeScreen(void) {
    // CRITICAL on iOS 6: only invoke clickedMenuButton if an app is actually foreground;
    // calling it while already on Home Screen Page 1 jumps to Spotlight Search!
    if (S6FrontMostApplication() == nil) return;
    Class uiCls = NSClassFromString(@"SBUIController");
    if (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) {
        SBUIController *uic = [uiCls sharedInstance];
        if (uic && [uic respondsToSelector:@selector(clickedMenuButton)]) {
            gBypassMenuHook = YES;
            [uic clickedMenuButton];
            gBypassMenuHook = NO;
        }
    }
}

static void S6PostDarwin(CFStringRef name) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, NULL, NULL, TRUE);
}

static void S6ActivateApplication(SBApplication *app) {
    if (!app) return;
    NSString *bid = [app respondsToSelector:@selector(displayIdentifier)] ? [app displayIdentifier] : nil;
    SBApplication *front = S6FrontMostApplication();
    UIApplication *sbApp = [UIApplication sharedApplication];

    gSwitcherLaunchingApp = YES;
    if (front != nil) {
        BOOL launched = NO;
        if (bid.length > 0 && sbApp && [sbApp respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) {
            launched = [(SpringBoard *)sbApp launchApplicationWithIdentifier:bid suspended:NO];
        }
        if (!launched) {
            Class uiCls = NSClassFromString(@"SBUIController");
            if (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) {
                SBUIController *uic = [uiCls sharedInstance];
                if (uic && [uic respondsToSelector:@selector(activateApplicationFromSwitcher:)]) {
                    [uic activateApplicationFromSwitcher:app];
                } else if (uic && [uic respondsToSelector:@selector(activateApplicationAnimated:)]) {
                    [uic activateApplicationAnimated:app];
                }
            }
        }
    } else {
        Class uiCls = NSClassFromString(@"SBUIController");
        if (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) {
            SBUIController *uic = [uiCls sharedInstance];
            if (uic && [uic respondsToSelector:@selector(activateApplicationAnimated:)]) {
                [uic activateApplicationAnimated:app];
            } else if (bid.length > 0 && sbApp && [sbApp respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) {
                [(SpringBoard *)sbApp launchApplicationWithIdentifier:bid suspended:NO];
            }
        }
    }
    gSwitcherLaunchingApp = NO;
}

static void S6KillBundleIdentifier(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return;

    SBApplication *app = S6ApplicationForBundleID(bundleID);
    BOOL running = NO;
    if (app && [app respondsToSelector:@selector(isRunning)]) {
        running = [app isRunning];
    }

    Class modelCls = NSClassFromString(@"SBAppSwitcherModel");
    if (modelCls && [modelCls respondsToSelector:@selector(sharedInstance)]) {
        SBAppSwitcherModel *model = [modelCls sharedInstance];
        if (model && [model respondsToSelector:@selector(remove:)]) {
            [model remove:bundleID];
        }
    }

    if (running) {
        static S6TerminateAppFunc sTerminateFn = NULL;
        static BOOL sLookedUpTerminate = NO;
        if (!sLookedUpTerminate) {
            sLookedUpTerminate = YES;
            sTerminateFn = (S6TerminateAppFunc)dlsym(RTLD_DEFAULT, "BKSTerminateApplicationForReasonAndReportWithDescription");
        }
        if (sTerminateFn) {
            sTerminateFn(bundleID, 5, NO, @"Switcher6 user quit");
        }
        if (app && [app respondsToSelector:@selector(kill)]) {
            [app kill];
        } else if (app && [app respondsToSelector:@selector(pid)]) {
            int p = [app pid];
            if (p > 1) {
                kill(p, SIGKILL);
            }
        }
    }
}

static UIImage *S6FallbackAppIcon(void) {
    static UIImage *sFallback = nil;
    if (sFallback) return sFallback;
    CGSize sz = CGSizeMake(57.0f, 57.0f);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.0f, 0.0f, 57.0f, 57.0f) cornerRadius:12.0f];
    [[UIColor colorWithWhite:1.0f alpha:0.32f] setFill];
    [p fill];
    sFallback = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return sFallback;
}

static UIImage *S6IconForBundleID(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return S6FallbackAppIcon();
    Class icCls = NSClassFromString(@"SBIconController");
    if (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) {
        SBIconController *ic = [icCls sharedInstance];
        if (ic && [ic respondsToSelector:@selector(model)]) {
            SBIconModel *model = [ic model];
            if (model && [model respondsToSelector:@selector(applicationIconForDisplayIdentifier:)]) {
                SBIcon *icon = [model applicationIconForDisplayIdentifier:bundleID];
                if (icon) {
                    UIImage *img = nil;
                    if ([icon respondsToSelector:@selector(getIconImage:)]) {
                        img = [icon getIconImage:2];
                    }
                    if (!img && [icon respondsToSelector:@selector(iconImage:)]) {
                        img = [icon iconImage:2];
                    }
                    if (!img && [icon respondsToSelector:@selector(generateIconImage:)]) {
                        img = [icon generateIconImage:2];
                    }
                    if (img) return img;
                }
            }
        }
    }
    return S6FallbackAppIcon();
}

// ============================================================================
// Lightweight Snapshot Capture, Disk Lookup & 64x96 vImage Blur (~2.5ms)
// ============================================================================
static NSMutableDictionary *gSnapshotCache = nil;
static NSMutableArray *gSnapshotOrder = nil;

static UIInterfaceOrientation S6CurrentSpringBoardOrientation(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (app && [app respondsToSelector:@selector(activeInterfaceOrientation)]) {
        UIInterfaceOrientation o = [(SpringBoard *)app activeInterfaceOrientation];
        if (o == UIInterfaceOrientationPortrait ||
            o == UIInterfaceOrientationPortraitUpsideDown ||
            o == UIInterfaceOrientationLandscapeLeft ||
            o == UIInterfaceOrientationLandscapeRight) {
            return o;
        }
    }
    if (app) {
        return [app statusBarOrientation];
    }
    return UIInterfaceOrientationPortrait;
}

static CGPoint S6VisualPointFromPortraitPoint(CGPoint pt, CGSize portraitSize, UIInterfaceOrientation orient, CGSize *outVisSize) {
    CGFloat w = portraitSize.width;
    CGFloat h = portraitSize.height;
    if (orient == UIInterfaceOrientationLandscapeRight) {
        if (outVisSize) *outVisSize = CGSizeMake(h, w);
        return CGPointMake(pt.y, w - pt.x);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        if (outVisSize) *outVisSize = CGSizeMake(h, w);
        return CGPointMake(h - pt.y, pt.x);
    } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
        if (outVisSize) *outVisSize = CGSizeMake(w, h);
        return CGPointMake(w - pt.x, h - pt.y);
    }
    if (outVisSize) *outVisSize = CGSizeMake(w, h);
    return pt;
}

static CGPoint S6PortraitDeltaFromVisualDelta(CGFloat vx, CGFloat vy, UIInterfaceOrientation orient) {
    if (orient == UIInterfaceOrientationLandscapeRight) {
        return CGPointMake(-vy, vx);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        return CGPointMake(vy, -vx);
    } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
        return CGPointMake(-vx, -vy);
    }
    return CGPointMake(vx, vy);
}

static UIImage *S6DownscaleImage(UIImage *img, CGSize targetPts, CGFloat scale) {
    if (!img) return nil;
    UIGraphicsBeginImageContextWithOptions(targetPts, YES, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    }
    [img drawInRect:CGRectMake(0.0f, 0.0f, targetPts.width, targetPts.height)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

// Rotates raw portrait _UICreateScreenUIImage() upright for Landscape apps
static UIImage *S6OrientedDownscaleImage(UIImage *img, UIInterfaceOrientation orient, CGFloat scale) {
    if (!img) return nil;
    if (!UIInterfaceOrientationIsLandscape(orient) && orient != UIInterfaceOrientationPortraitUpsideDown) {
        return S6DownscaleImage(img, CGSizeMake(204.0f, 306.0f), scale);
    }
    BOOL isLand = UIInterfaceOrientationIsLandscape(orient);
    CGSize outSize = isLand ? CGSizeMake(270.0f, 180.0f) : CGSizeMake(204.0f, 306.0f);
    UIGraphicsBeginImageContextWithOptions(outSize, YES, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextTranslateCTM(ctx, outSize.width * 0.5f, outSize.height * 0.5f);
        if (orient == UIInterfaceOrientationLandscapeRight) {
            CGContextRotateCTM(ctx, -(CGFloat)M_PI_2);
            [img drawInRect:CGRectMake(-outSize.height * 0.5f, -outSize.width * 0.5f, outSize.height, outSize.width)];
        } else if (orient == UIInterfaceOrientationLandscapeLeft) {
            CGContextRotateCTM(ctx, (CGFloat)M_PI_2);
            [img drawInRect:CGRectMake(-outSize.height * 0.5f, -outSize.width * 0.5f, outSize.height, outSize.width)];
        } else {
            CGContextRotateCTM(ctx, (CGFloat)M_PI);
            [img drawInRect:CGRectMake(-outSize.width * 0.5f, -outSize.height * 0.5f, outSize.width, outSize.height)];
        }
    }
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

static void S6CacheSnapshot(UIImage *img, NSString *bundleID) {
    if (!img || !bundleID || bundleID.length == 0) return;
    if (!gSnapshotCache) gSnapshotCache = [NSMutableDictionary dictionary];
    if (!gSnapshotOrder) gSnapshotOrder = [NSMutableArray array];

    [gSnapshotCache setObject:img forKey:bundleID];
    [gSnapshotOrder removeObject:bundleID];
    [gSnapshotOrder addObject:bundleID];

    // Cap to 8 lightweight thumbnails (~3MB RAM max on 512MB iPhone 4S)
    while (gSnapshotOrder.count > 8) {
        NSString *oldest = [gSnapshotOrder objectAtIndex:0];
        [gSnapshotOrder removeObjectAtIndex:0];
        [gSnapshotCache removeObjectForKey:oldest];
    }
}

static UIImage *S6LoadCleanInAppSnapshot(NSString *bundleID, NSTimeInterval maxAgeSec) {
    if (!bundleID || bundleID.length == 0) return nil;
    NSString *fname = [NSString stringWithFormat:@"s6_snap_%@.jpg", bundleID];
    NSMutableArray *paths = [NSMutableArray array];

    SBApplication *app = S6ApplicationForBundleID(bundleID);
    if (app && [app respondsToSelector:@selector(sandboxPath)]) {
        NSString *sbPath = [app sandboxPath];
        if (sbPath.length > 0) {
            [paths addObject:[[sbPath stringByAppendingPathComponent:@"tmp"] stringByAppendingPathComponent:fname]];
        }
    }
    [paths addObject:[@"/tmp" stringByAppendingPathComponent:fname]];
    [paths addObject:[@"/var/tmp" stringByAppendingPathComponent:fname]];
    [paths addObject:[@"/var/mobile/tmp" stringByAppendingPathComponent:fname]];

    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in paths) {
        if ([fm fileExistsAtPath:p]) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
            NSDate *mod = attrs ? [attrs objectForKey:NSFileModificationDate] : nil;
            if (!mod || fabsf((float)[mod timeIntervalSinceNow]) <= (float)maxAgeSec) {
                NSData *data = [NSData dataWithContentsOfFile:p];
                if (data.length > 0) {
                    UIImage *img = [UIImage imageWithData:data];
                    if (img) return img;
                }
            }
        }
    }
    return nil;
}

static UIImage *S6CaptureLiveScreenImage(void) {
    static S6CreateScreenUIImageFunc sCreateScreenFn = NULL;
    static BOOL sLookedUp = NO;
    if (!sLookedUp) {
        sLookedUp = YES;
        sCreateScreenFn = (S6CreateScreenUIImageFunc)dlsym(RTLD_DEFAULT, "_UICreateScreenUIImage");
    }
    if (!sCreateScreenFn) return nil;
    CFTypeRef raw = sCreateScreenFn();
    if (!raw) return nil;
    id obj = CFBridgingRelease(raw);
    if ([obj isKindOfClass:[UIImage class]]) {
        return (UIImage *)obj;
    }
    return nil;
}

static NSArray *S6SnapshotSearchDirsForBundleID(NSString *bundleID) {
    NSMutableArray *searchDirs = [NSMutableArray array];
    if (!bundleID || bundleID.length == 0) return searchDirs;
    SBApplication *app = S6ApplicationForBundleID(bundleID);
    if (app && [app respondsToSelector:@selector(sandboxPath)]) {
        NSString *sbPath = [app sandboxPath];
        if (sbPath.length > 0) {
            [searchDirs addObject:[sbPath stringByAppendingPathComponent:
                [NSString stringWithFormat:@"Library/Caches/Snapshots/%@", bundleID]]];
        }
    }
    [searchDirs addObject:[NSString stringWithFormat:@"/var/mobile/Library/Caches/Snapshots/%@", bundleID]];
    return searchDirs;
}

static UIImage *S6LoadDiskSnapshotFromDirs(NSArray *searchDirs) {
    if (!searchDirs || searchDirs.count == 0) return nil;
    NSFileManager *fm = [[NSFileManager alloc] init];
    NSArray *candidateNames = [NSArray arrayWithObjects:
        @"UIApplicationAutomaticSnapshotDefault-Portrait@2x.png",
        @"UIApplicationAutomaticSnapshotDefault-Portrait.png",
        @"UIApplicationAutomaticSnapshotDefault@2x.png",
        @"UIApplicationAutomaticSnapshotDefault.png",
        @"UIApplicationAutomaticSnapshotDefault-568h@2x.png",
        nil];

    for (NSString *dir in searchDirs) {
        for (NSString *fname in candidateNames) {
            NSString *fullPath = [dir stringByAppendingPathComponent:fname];
            if ([fm fileExistsAtPath:fullPath]) {
                UIImage *diskImg = [UIImage imageWithContentsOfFile:fullPath];
                if (diskImg) {
                    return S6DownscaleImage(diskImg, CGSizeMake(204.0f, 306.0f), [UIScreen mainScreen].scale);
                }
            }
        }
        NSArray *contents = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *entry in contents) {
            if ([[entry lowercaseString] hasSuffix:@".png"]) {
                UIImage *diskImg = [UIImage imageWithContentsOfFile:[dir stringByAppendingPathComponent:entry]];
                if (diskImg) {
                    return S6DownscaleImage(diskImg, CGSizeMake(204.0f, 306.0f), [UIScreen mainScreen].scale);
                }
            }
        }
    }
    return nil;
}

static UIImage *S6LoadDiskSnapshotForBundleID(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return nil;
    NSArray *dirs = S6SnapshotSearchDirsForBundleID(bundleID);
    UIImage *img = S6LoadDiskSnapshotFromDirs(dirs);
    if (img) return img;

    SBApplication *app = S6ApplicationForBundleID(bundleID);
    if (app && [app respondsToSelector:@selector(defaultImage:)]) {
        BOOL isDef = NO;
        UIImage *defImg = [app defaultImage:&isDef];
        if (defImg) {
            return S6DownscaleImage(defImg, CGSizeMake(204.0f, 306.0f), [UIScreen mainScreen].scale);
        }
    }
    return nil;
}

static UIImage *S6SnapshotForBundleID(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return nil;
    UIImage *cached = gSnapshotCache ? [gSnapshotCache objectForKey:bundleID] : nil;
    if (cached) return cached;
    UIImage *disk = S6LoadDiskSnapshotForBundleID(bundleID);
    if (disk) {
        S6CacheSnapshot(disk, bundleID);
    }
    return disk;
}

static UIImage *S6BlurredImageFromImage(UIImage *sourceImg, CGSize targetSize) {
    if (!sourceImg) return nil;
    BOOL isLand = (targetSize.width > targetSize.height);
    size_t width = isLand ? 96 : 64;
    size_t height = isLand ? 64 : (size_t)MAX(64.0f, floorf((float)(64.0f * (targetSize.height / MAX(1.0f, targetSize.width)))));
    size_t bytesPerRow = width * 4;
    size_t bufSize = bytesPerRow * height;

    void *inBuf = calloc(1, bufSize);
    void *outBuf = malloc(bufSize);
    if (!inBuf || !outBuf) {
        if (inBuf) free(inBuf);
        if (outBuf) free(outBuf);
        return nil;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(inBuf, width, height, 8, bytesPerRow, cs,
                                             kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    if (!ctx) {
        CGColorSpaceRelease(cs);
        free(inBuf);
        free(outBuf);
        return nil;
    }

    // Solid opaque base so unblurred app pixels can NEVER bleed through
    CGContextSetRGBFillColor(ctx, 0.08f, 0.09f, 0.12f, 1.0f);
    CGContextFillRect(ctx, CGRectMake(0.0f, 0.0f, (CGFloat)width, (CGFloat)height));
    CGContextDrawImage(ctx, CGRectMake(0.0f, 0.0f, (CGFloat)width, (CGFloat)height), sourceImg.CGImage);
    CGContextRelease(ctx);

    vImage_Buffer src = { inBuf, height, width, bytesPerRow };
    vImage_Buffer dst = { outBuf, height, width, bytesPerRow };
    uint32_t kernel = 15;
    vImageBoxConvolve_ARGB8888(&src, &dst, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);
    vImageBoxConvolve_ARGB8888(&dst, &src, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);

    // Output 100% opaque image (kCGImageAlphaNoneSkipLast)
    CGContextRef outCtx = CGBitmapContextCreate(inBuf, width, height, 8, bytesPerRow, cs,
                                                kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    UIImage *result = nil;
    if (outCtx) {
        CGImageRef imgRef = CGBitmapContextCreateImage(outCtx);
        if (imgRef) {
            result = [UIImage imageWithCGImage:imgRef];
            CGImageRelease(imgRef);
        }
        CGContextRelease(outCtx);
    }

    CGColorSpaceRelease(cs);
    free(inBuf);
    free(outBuf);
    return result;
}

static UIImage *S6BlurredSpringBoardBackdrop(void) {
    UIView *sourceView = nil;
    Class icCls = NSClassFromString(@"SBIconController");
    if (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) {
        SBIconController *ic = [icCls sharedInstance];
        if (ic && [ic respondsToSelector:@selector(contentView)]) {
            UIView *cv = [ic contentView];
            sourceView = (cv && cv.window) ? cv.window : cv;
        }
    }
    if (!sourceView) {
        sourceView = [UIApplication sharedApplication].keyWindow;
    }
    if (!sourceView) return nil;

    CGSize srcSize = sourceView.bounds.size;
    if (srcSize.width < 100.0f || srcSize.height < 100.0f) return nil;

    size_t width = 64;
    size_t height = (size_t)MAX(64.0f, floorf((float)(64.0f * (srcSize.height / srcSize.width))));
    size_t bytesPerRow = width * 4;
    size_t bufSize = bytesPerRow * height;

    void *inBuf = calloc(1, bufSize);
    void *outBuf = malloc(bufSize);
    if (!inBuf || !outBuf) {
        if (inBuf) free(inBuf);
        if (outBuf) free(outBuf);
        return nil;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(inBuf, width, height, 8, bytesPerRow, cs,
                                             kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    if (!ctx) {
        CGColorSpaceRelease(cs);
        free(inBuf);
        free(outBuf);
        return nil;
    }

    CGContextSetRGBFillColor(ctx, 0.08f, 0.09f, 0.12f, 1.0f);
    CGContextFillRect(ctx, CGRectMake(0.0f, 0.0f, (CGFloat)width, (CGFloat)height));
    CGContextTranslateCTM(ctx, 0.0f, (CGFloat)height);
    CGContextScaleCTM(ctx, (CGFloat)width / srcSize.width, -((CGFloat)height / srcSize.height));
    [sourceView.layer renderInContext:ctx];
    CGContextRelease(ctx);

    vImage_Buffer src = { inBuf, height, width, bytesPerRow };
    vImage_Buffer dst = { outBuf, height, width, bytesPerRow };
    uint32_t kernel = 15;
    vImageBoxConvolve_ARGB8888(&src, &dst, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);
    vImageBoxConvolve_ARGB8888(&dst, &src, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);

    CGContextRef outCtx = CGBitmapContextCreate(inBuf, width, height, 8, bytesPerRow, cs,
                                                kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    UIImage *result = nil;
    if (outCtx) {
        CGImageRef imgRef = CGBitmapContextCreateImage(outCtx);
        if (imgRef) {
            result = [UIImage imageWithCGImage:imgRef];
            CGImageRelease(imgRef);
        }
        CGContextRelease(outCtx);
    }

    CGColorSpaceRelease(cs);
    free(inBuf);
    free(outBuf);
    return result;
}

// ============================================================================
// Modern iOS Fluid Deceleration Curve (Spring-like feel on iOS 6!)
// ============================================================================
static void S6FluidAnimate(NSTimeInterval duration,
                           void (^animations)(void),
                           void (^completion)(BOOL finished)) {
    [CATransaction begin];
    [CATransaction setAnimationTimingFunction:
        [CAMediaTimingFunction functionWithControlPoints:0.20f :0.96f :0.30f :1.0f]];
    [UIView animateWithDuration:duration
                          delay:0.0
                        options:(UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState)
                     animations:animations
                     completion:completion];
    [CATransaction commit];
}

static UIView *S6HomeContentView(void) {
    Class icCls = NSClassFromString(@"SBIconController");
    if (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) {
        SBIconController *ic = [icCls sharedInstance];
        if (ic && [ic respondsToSelector:@selector(contentView)]) {
            UIView *cv = [ic contentView];
            if (cv) return cv;
        }
    }
    return nil;
}

static void S6PlayHomeReturnZoomAnimation(void) {
    UIView *hv = S6HomeContentView();
    if (!hv) return;
    CALayer *layer = hv.layer;
    [layer removeAnimationForKey:@"s6HomeReturnZoom"];
    [layer removeAnimationForKey:@"s6HomeReturnFade"];
    hv.transform = CGAffineTransformIdentity;
    hv.alpha = 1.0f;

    CAMediaTimingFunction *timing = [CAMediaTimingFunction functionWithControlPoints:0.22f :1.0f :0.36f :1.0f];

    CABasicAnimation *zoomAnim = [CABasicAnimation animationWithKeyPath:@"transform"];
    zoomAnim.fromValue = [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.20f, 1.20f, 1.0f)];
    zoomAnim.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    zoomAnim.duration = 0.46;
    zoomAnim.timingFunction = timing;
    zoomAnim.fillMode = kCAFillModeBackwards;

    CABasicAnimation *fadeAnim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fadeAnim.fromValue = [NSNumber numberWithFloat:0.15f];
    fadeAnim.toValue = [NSNumber numberWithFloat:1.0f];
    fadeAnim.duration = 0.32;
    fadeAnim.timingFunction = timing;
    fadeAnim.fillMode = kCAFillModeBackwards;

    [layer addAnimation:zoomAnim forKey:@"s6HomeReturnZoom"];
    [layer addAnimation:fadeAnim forKey:@"s6HomeReturnFade"];
}

// ============================================================================
// Liquid Glass App Switcher Card View (Swipe Up to Kill, Tap to Switch)
// ============================================================================
@class S6CardView;

@protocol S6CardViewDelegate <NSObject>
- (void)cardViewTapped:(S6CardView *)card;
- (void)cardViewSwipedToKill:(S6CardView *)card;
- (void)cardViewDidCancelKill:(S6CardView *)card;
@end

@interface S6CardView : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, assign) id<S6CardViewDelegate> delegate;
@property (nonatomic, strong) UIImageView *iconImageView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIView *cardFrameView;
@property (nonatomic, strong) UIView *clipBoxView;
@property (nonatomic, strong) UIImageView *previewImageView;
@property (nonatomic, strong) UIView *placeholderContainer;
@property (nonatomic, strong) UITapGestureRecognizer *tapGesture;
@property (nonatomic, strong) UIPanGestureRecognizer *killPanGesture;
@property (nonatomic, assign) BOOL isBeingKilled;
- (id)initWithFrame:(CGRect)frame bundleID:(NSString *)bundleID snapshot:(UIImage *)snapshot;
- (void)applySnapshotImage:(UIImage *)snapshot animated:(BOOL)animated;
@end

@implementation S6CardView

- (id)initWithFrame:(CGRect)frame bundleID:(NSString *)bundleID snapshot:(UIImage *)snapshot {
    self = [super initWithFrame:frame];
    if (self) {
        self.bundleID = bundleID;
        self.backgroundColor = [UIColor clearColor];

        CGFloat w = frame.size.width;
        CGFloat h = frame.size.height;
        BOOL isLandscapeCard = (w > h);
        CGFloat headerH = isLandscapeCard ? 28.0f : 32.0f;
        CGFloat cardH = h - headerH;
        CGFloat radius = isLandscapeCard ? 18.0f : 22.0f;

        SBApplication *app = S6ApplicationForBundleID(bundleID);
        NSString *name = (app && [app respondsToSelector:@selector(displayName)]) ? [app displayName] : bundleID;
        UIImage *iconImg = S6IconForBundleID(bundleID);

        // Header: rounded icon + app title above card (iPhone X style)
        self.iconImageView = [[UIImageView alloc] initWithFrame:CGRectMake(4.0f, 2.0f, 24.0f, 24.0f)];
        self.iconImageView.image = iconImg;
        self.iconImageView.contentMode = UIViewContentModeScaleAspectFit;
        self.iconImageView.layer.cornerRadius = 5.5f;
        self.iconImageView.clipsToBounds = YES;
        [self addSubview:self.iconImageView];

        UIFont *titleFont = [UIFont fontWithName:@"HelveticaNeue-Medium" size:14.5f];
        if (!titleFont) titleFont = [UIFont boldSystemFontOfSize:14.5f];
        self.titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(34.0f, 2.0f, w - 38.0f, 24.0f)];
        self.titleLabel.backgroundColor = [UIColor clearColor];
        self.titleLabel.textColor = [UIColor whiteColor];
        self.titleLabel.font = titleFont;
        self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.titleLabel.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.55f];
        self.titleLabel.shadowOffset = CGSizeMake(0.0f, 1.0f);
        self.titleLabel.text = (name.length > 0) ? name : @"App";
        [self addSubview:self.titleLabel];

        // Card container with precomputed tight shadowPath (low SGX543 tile fill-rate!)
        self.cardFrameView = [[UIView alloc] initWithFrame:CGRectMake(0.0f, headerH, w, cardH)];
        self.cardFrameView.backgroundColor = [UIColor clearColor];
        self.cardFrameView.layer.shadowColor = [UIColor blackColor].CGColor;
        self.cardFrameView.layer.shadowOpacity = 0.34f;
        self.cardFrameView.layer.shadowRadius = 8.0f;
        self.cardFrameView.layer.shadowOffset = CGSizeMake(0.0f, 5.0f);
        self.cardFrameView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.cardFrameView.bounds cornerRadius:radius].CGPath;
        [self addSubview:self.cardFrameView];

        UIView *clipBox = [[UIView alloc] initWithFrame:self.cardFrameView.bounds];
        clipBox.backgroundColor = [UIColor colorWithRed:0.12f green:0.14f blue:0.18f alpha:0.86f];
        clipBox.layer.cornerRadius = radius;
        clipBox.clipsToBounds = YES;
        self.clipBoxView = clipBox;
        [self.cardFrameView addSubview:clipBox];

        if (snapshot) {
            self.previewImageView = [[UIImageView alloc] initWithFrame:clipBox.bounds];
            self.previewImageView.opaque = YES;
            self.previewImageView.image = snapshot;
            self.previewImageView.contentMode = UIViewContentModeScaleAspectFill;
            self.previewImageView.clipsToBounds = YES;
            [clipBox addSubview:self.previewImageView];
        } else {
            // Frosted placeholder shown immediately while disk snapshot loads asynchronously
            self.placeholderContainer = [[UIView alloc] initWithFrame:clipBox.bounds];
            self.placeholderContainer.backgroundColor = [UIColor clearColor];
            CAGradientLayer *phGrad = [CAGradientLayer layer];
            phGrad.frame = self.placeholderContainer.bounds;
            phGrad.colors = [NSArray arrayWithObjects:
                (id)[UIColor colorWithRed:0.94f green:0.96f blue:1.00f alpha:0.26f].CGColor,
                (id)[UIColor colorWithRed:0.14f green:0.17f blue:0.24f alpha:0.55f].CGColor,
                nil];
            [self.placeholderContainer.layer addSublayer:phGrad];

            UIImageView *bigIcon = [[UIImageView alloc] initWithFrame:CGRectMake(floorf((float)((w - 64.0f) * 0.5f)),
                                                                                 floorf((float)((cardH - 64.0f) * 0.5f)),
                                                                                 64.0f, 64.0f)];
            bigIcon.image = iconImg;
            bigIcon.contentMode = UIViewContentModeScaleAspectFit;
            bigIcon.layer.cornerRadius = 14.0f;
            bigIcon.clipsToBounds = YES;
            [self.placeholderContainer addSubview:bigIcon];
            [clipBox addSubview:self.placeholderContainer];
        }

        // Full native Retina @2x rasterization on visible cards (off-screen cards culled -> 60 FPS & razor sharp!)
        self.layer.shouldRasterize = NO;
        self.layer.rasterizationScale = [UIScreen mainScreen].scale;

        // Tap to launch/switch
        self.tapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTapped)];
        [self addGestureRecognizer:self.tapGesture];

        // Vertical swipe up to kill app (only begins on vertical pan -> never blocks horizontal scroll!)
        self.killPanGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onKillPan:)];
        self.killPanGesture.delegate = self;
        [self addGestureRecognizer:self.killPanGesture];
    }
    return self;
}

- (void)applySnapshotImage:(UIImage *)snapshot animated:(BOOL)animated {
    if (!snapshot || !self.clipBoxView || self.isBeingKilled) return;
    if (!self.previewImageView) {
        self.previewImageView = [[UIImageView alloc] initWithFrame:self.clipBoxView.bounds];
        self.previewImageView.opaque = YES;
        self.previewImageView.contentMode = UIViewContentModeScaleAspectFill;
        self.previewImageView.clipsToBounds = YES;
        self.previewImageView.alpha = animated ? 0.0f : 1.0f;
        [self.clipBoxView addSubview:self.previewImageView];
    }
    self.previewImageView.image = snapshot;
    if (animated) {
        [UIView animateWithDuration:0.15 animations:^{
            self.previewImageView.alpha = 1.0f;
        } completion:^(BOOL finished) {
            [self.placeholderContainer removeFromSuperview];
            self.placeholderContainer = nil;
        }];
    } else {
        self.previewImageView.alpha = 1.0f;
        [self.placeholderContainer removeFromSuperview];
        self.placeholderContainer = nil;
    }
}

- (void)dealloc {
    self.killPanGesture.delegate = nil;
    self.delegate = nil;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.killPanGesture) {
        if (self.isBeingKilled) return NO;
        CGPoint v = [self.killPanGesture velocityInView:self.superview];
        return (fabsf((float)v.y) > fabsf((float)v.x) * 1.15f);
    }
    return YES;
}

- (void)onTapped {
    if (self.isBeingKilled) return;
    if (self.delegate && [self.delegate respondsToSelector:@selector(cardViewTapped:)]) {
        [self.delegate cardViewTapped:self];
    }
}

- (void)onKillPan:(UIPanGestureRecognizer *)pan {
    if (self.isBeingKilled) return;
    CGPoint tr = [pan translationInView:self.superview];
    CGPoint vel = [pan velocityInView:self.superview];

    if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat ty = tr.y;
        if (ty > 0.0f) {
            // Subtle rubber-band if dragged downward
            ty = ty * 0.25f;
        }
        self.transform = CGAffineTransformMakeTranslation(0.0f, ty);
        CGFloat fade = 1.0f - MIN(0.75f, MAX(0.0f, (-ty - 40.0f) / 180.0f));
        self.alpha = fade;
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat killThresh = (self.bounds.size.width > self.bounds.size.height) ? -58.0f : -82.0f;
        BOOL shouldKill = (pan.state == UIGestureRecognizerStateEnded) && (tr.y < killThresh || vel.y < -420.0f);
        if (shouldKill) {
            self.isBeingKilled = YES;
            if (self.delegate && [self.delegate respondsToSelector:@selector(cardViewSwipedToKill:)]) {
                [self.delegate cardViewSwipedToKill:self];
            }
        } else {
            S6FluidAnimate(0.24, ^{
                self.transform = CGAffineTransformIdentity;
                self.alpha = 1.0f;
                if (self.delegate && [self.delegate respondsToSelector:@selector(cardViewDidCancelKill:)]) {
                    [self.delegate cardViewDidCancelKill:self];
                }
            }, nil);
        }
    }
}

@end

// ============================================================================
// Full-Screen Liquid Glass App Switcher View
// ============================================================================
@interface S6SwitcherView : UIView <UIScrollViewDelegate, S6CardViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIImageView *backdropImageView;
@property (nonatomic, strong) UIView *backdropVeilView;
@property (nonatomic, strong) UIScrollView *cardsScrollView;
@property (nonatomic, strong) NSMutableArray *cardViews;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIButton *clearAllButton;
@property (nonatomic, strong) UITapGestureRecognizer *dismissTap;
@property (nonatomic, copy) NSString *initialFrontBundleID;
@property (nonatomic, assign) BOOL frontAppWasKilled;
@property (nonatomic, assign) BOOL isClosing;
@property (nonatomic, assign) CGFloat cardWidth;
@property (nonatomic, assign) CGFloat cardHeight;
@property (nonatomic, assign) CGFloat cardStep;
@property (nonatomic, assign) CGFloat cardTopY;
@property (nonatomic, assign) CGFloat sideInset;
@property (nonatomic, copy) void (^onDidDismiss)(void);
- (id)initWithFrame:(CGRect)frame
          bundleIDs:(NSArray *)bundleIDs
     frontBundleID:(NSString *)frontID
   blurredBackdrop:(UIImage *)backdrop;
- (void)presentAnimated:(BOOL)animated fromScaleCard:(UIView *)transitionCard;
- (void)dismissToHome:(BOOL)goHome animated:(BOOL)animated completion:(void (^)(void))completion;
@end

@implementation S6SwitcherView

- (id)initWithFrame:(CGRect)frame
          bundleIDs:(NSArray *)bundleIDs
     frontBundleID:(NSString *)frontID
   blurredBackdrop:(UIImage *)backdrop {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.initialFrontBundleID = frontID;
        self.cardViews = [NSMutableArray array];

        CGFloat w = frame.size.width;
        CGFloat h = frame.size.height;
        BOOL isLandscape = (w > h);

        // 1. 100% Opaque Blurred Backdrop + Frosted Veil (zero sharp app bleed-through!)
        self.backdropImageView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.backdropImageView.opaque = YES;
        self.backdropImageView.backgroundColor = [UIColor colorWithRed:0.08f green:0.09f blue:0.12f alpha:1.0f];
        self.backdropImageView.contentMode = UIViewContentModeScaleAspectFill;
        self.backdropImageView.clipsToBounds = YES;
        self.backdropImageView.image = backdrop;
        [self addSubview:self.backdropImageView];

        self.backdropVeilView = [[UIView alloc] initWithFrame:self.bounds];
        self.backdropVeilView.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.28f];
        self.backdropVeilView.userInteractionEnabled = NO;
        [self addSubview:self.backdropVeilView];

        // 2. Card Geometry (Portrait 2:3 vs Landscape 3:2)
        if (isLandscape) {
            self.cardWidth = MIN(248.0f, floorf((float)(w * 0.52f)));
            CGFloat previewH = floorf((float)(self.cardWidth * (h / MAX(1.0f, w))));
            self.cardHeight = previewH + 28.0f;
            self.cardStep = self.cardWidth + 22.0f;
            self.sideInset = floorf((float)((w - self.cardWidth) * 0.5f));
            self.cardTopY = floorf((float)((h - self.cardHeight) * 0.5f)) - 14.0f;
            if (self.cardTopY < 16.0f) self.cardTopY = 16.0f;
        } else {
            self.cardWidth = MIN(204.0f, floorf((float)(w * 0.64f)));
            CGFloat previewH = floorf((float)(self.cardWidth * (h / MAX(1.0f, w))));
            self.cardHeight = previewH + 32.0f;
            self.cardStep = self.cardWidth + 22.0f;
            self.sideInset = floorf((float)((w - self.cardWidth) * 0.5f));
            self.cardTopY = floorf((float)((h - self.cardHeight) * 0.5f)) - 14.0f;
            if (self.cardTopY < 32.0f) self.cardTopY = 32.0f;
        }

        // 3. Horizontal Carousel
        self.cardsScrollView = [[UIScrollView alloc] initWithFrame:self.bounds];
        self.cardsScrollView.backgroundColor = [UIColor clearColor];
        self.cardsScrollView.showsHorizontalScrollIndicator = NO;
        self.cardsScrollView.showsVerticalScrollIndicator = NO;
        self.cardsScrollView.alwaysBounceHorizontal = YES;
        self.cardsScrollView.decelerationRate = UIScrollViewDecelerationRateFast;
        self.cardsScrollView.delegate = self;
        [self addSubview:self.cardsScrollView];

        // Tap outside cards -> dismiss to Home Screen (iPhone X style)
        self.dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onBackdropTapped)];
        self.dismissTap.delegate = self;
        [self addGestureRecognizer:self.dismissTap];

        // 4. Populate Cards (oldest on left -> newest/current on right, like iPhone X!)
        // Decode only top 2 visible cards synchronously; load older disk snapshots async -> ZERO open hitch!
        NSUInteger count = bundleIDs.count;
        for (NSInteger i = (NSInteger)count - 1; i >= 0; i--) {
            NSString *bid = [bundleIDs objectAtIndex:(NSUInteger)i];
            NSUInteger idx = self.cardViews.count;
            CGFloat x = self.sideInset + (CGFloat)idx * self.cardStep;

            UIImage *snap = gSnapshotCache ? [gSnapshotCache objectForKey:bid] : nil;
            BOOL needAsyncDisk = NO;
            if (!snap) {
                if (i <= 1) {
                    snap = S6SnapshotForBundleID(bid);
                } else {
                    needAsyncDisk = YES;
                }
            }

            S6CardView *card = [[S6CardView alloc] initWithFrame:CGRectMake(x, self.cardTopY, self.cardWidth, self.cardHeight)
                                                        bundleID:bid
                                                        snapshot:snap];
            card.delegate = self;
            [self.cardsScrollView.panGestureRecognizer requireGestureRecognizerToFail:card.killPanGesture];
            [self.cardsScrollView addSubview:card];
            [self.cardViews addObject:card];

            if (needAsyncDisk) {
                NSArray *searchDirs = S6SnapshotSearchDirsForBundleID(bid);
                __weak S6CardView *weakCard = card;
                NSString *bidCopy = [bid copy];
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    UIImage *diskImg = S6LoadDiskSnapshotFromDirs(searchDirs);
                    if (!diskImg) return;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        S6CacheSnapshot(diskImg, bidCopy);
                        S6CardView *sc = weakCard;
                        if (sc && !sc.isBeingKilled) {
                            [sc applySnapshotImage:diskImg animated:!sc.hidden];
                        }
                    });
                });
            }
        }

        [self updateScrollContentSize];
        if (self.cardViews.count > 0) {
            CGFloat rightOffsetX = (CGFloat)(self.cardViews.count - 1) * self.cardStep;
            self.cardsScrollView.contentOffset = CGPointMake(rightOffsetX, 0.0f);
        }
        [self updateCardDepthTransforms];

        // 5. Empty State Label
        UIFont *emptyFont = [UIFont fontWithName:@"HelveticaNeue-Medium" size:17.0f];
        if (!emptyFont) emptyFont = [UIFont boldSystemFontOfSize:17.0f];
        self.emptyLabel = [[UILabel alloc] initWithFrame:CGRectMake(24.0f, floorf((float)(h * 0.5f)) - 18.0f, w - 48.0f, 36.0f)];
        self.emptyLabel.backgroundColor = [UIColor clearColor];
        self.emptyLabel.textAlignment = NSTextAlignmentCenter;
        self.emptyLabel.textColor = [UIColor colorWithWhite:1.0f alpha:0.82f];
        self.emptyLabel.font = emptyFont;
        self.emptyLabel.text = @"No Recent Apps";
        self.emptyLabel.hidden = (self.cardViews.count > 0);
        self.emptyLabel.userInteractionEnabled = NO;
        [self addSubview:self.emptyLabel];

        // 6. Liquid Glass "Clear All" Pill Button at bottom
        CGFloat btnW = isLandscape ? 114.0f : 122.0f;
        CGFloat btnH = isLandscape ? 30.0f : 34.0f;
        CGFloat btnBottomPad = isLandscape ? 10.0f : 16.0f;
        self.clearAllButton = [UIButton buttonWithType:UIButtonTypeCustom];
        self.clearAllButton.frame = CGRectMake(floorf((float)((w - btnW) * 0.5f)), h - btnH - btnBottomPad, btnW, btnH);
        self.clearAllButton.backgroundColor = [UIColor clearColor];
        self.clearAllButton.layer.cornerRadius = btnH * 0.5f;
        self.clearAllButton.layer.shadowColor = [UIColor blackColor].CGColor;
        self.clearAllButton.layer.shadowOpacity = 0.28f;
        self.clearAllButton.layer.shadowRadius = 8.0f;
        self.clearAllButton.layer.shadowOffset = CGSizeMake(0.0f, 3.0f);
        self.clearAllButton.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.clearAllButton.bounds cornerRadius:btnH * 0.5f].CGPath;

        CAGradientLayer *btnGrad = [CAGradientLayer layer];
        btnGrad.frame = self.clearAllButton.bounds;
        btnGrad.cornerRadius = btnH * 0.5f;
        btnGrad.masksToBounds = YES;
        btnGrad.colors = [NSArray arrayWithObjects:
            (id)[UIColor colorWithRed:0.97f green:0.98f blue:1.00f alpha:0.36f].CGColor,
            (id)[UIColor colorWithRed:0.90f green:0.93f blue:0.98f alpha:0.24f].CGColor,
            nil];
        btnGrad.borderColor = [UIColor colorWithWhite:1.0f alpha:0.55f].CGColor;
        btnGrad.borderWidth = 1.0f;
        [self.clearAllButton.layer insertSublayer:btnGrad atIndex:0];

        UIFont *btnFont = [UIFont fontWithName:@"HelveticaNeue-Medium" size:13.5f];
        if (!btnFont) btnFont = [UIFont boldSystemFontOfSize:13.5f];
        [self.clearAllButton setTitle:@"Clear All" forState:UIControlStateNormal];
        [self.clearAllButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [self.clearAllButton setTitleColor:[UIColor colorWithWhite:1.0f alpha:0.55f] forState:UIControlStateHighlighted];
        self.clearAllButton.titleLabel.font = btnFont;
        self.clearAllButton.titleLabel.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.35f];
        self.clearAllButton.titleLabel.shadowOffset = CGSizeMake(0.0f, 1.0f);
        [self.clearAllButton addTarget:self action:@selector(onClearAllTapped) forControlEvents:UIControlEventTouchUpInside];
        self.clearAllButton.hidden = (self.cardViews.count == 0);
        [self addSubview:self.clearAllButton];
    }
    return self;
}

- (void)dealloc {
    self.cardsScrollView.delegate = nil;
    self.dismissTap.delegate = nil;
    for (S6CardView *c in self.cardViews) {
        c.delegate = nil;
    }
}

- (void)updateScrollContentSize {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (self.cardViews.count == 0) {
        self.cardsScrollView.contentSize = CGSizeMake(w, h);
    } else {
        CGFloat totalW = self.sideInset * 2.0f + self.cardWidth + (CGFloat)(self.cardViews.count - 1) * self.cardStep;
        self.cardsScrollView.contentSize = CGSizeMake(MAX(w, totalW), h);
    }
}

- (void)updateCardDepthTransforms {
    CGFloat viewportMidX = self.cardsScrollView.contentOffset.x + self.bounds.size.width * 0.5f;
    CGFloat cullDist = self.cardStep * 1.85f;
    for (S6CardView *card in self.cardViews) {
        if (card.isBeingKilled) continue;
        CGFloat dist = fabsf((float)(card.center.x - viewportMidX));
        if (dist > cullDist) {
            if (!card.hidden) card.hidden = YES;
            if (card.layer.shouldRasterize) card.layer.shouldRasterize = NO;
            continue;
        }
        if (card.hidden) card.hidden = NO;
        if (!card.layer.shouldRasterize) card.layer.shouldRasterize = YES;
        CGFloat norm = MIN(1.0f, dist / MAX(1.0f, self.cardStep));
        CGFloat sc = 1.0f - norm * 0.08f;
        card.transform = CGAffineTransformMakeScale(sc, sc);
        card.alpha = 1.0f - norm * 0.16f;
    }
}

- (void)presentAnimated:(BOOL)animated fromScaleCard:(UIView *)transitionCard {
    if (!animated) {
        self.alpha = 1.0f;
        return;
    }
    self.backdropImageView.alpha = 0.0f;
    self.backdropVeilView.alpha = 0.0f;
    self.clearAllButton.alpha = 0.0f;
    self.cardsScrollView.alpha = 0.0f;
    self.cardsScrollView.transform = CGAffineTransformMakeScale(1.06f, 1.06f);

    S6FluidAnimate(0.28, ^{
        self.backdropImageView.alpha = 1.0f;
        self.backdropVeilView.alpha = 1.0f;
        self.clearAllButton.alpha = 1.0f;
        self.cardsScrollView.alpha = 1.0f;
        self.cardsScrollView.transform = CGAffineTransformIdentity;
        if (transitionCard) {
            transitionCard.alpha = 0.0f;
        }
    }, ^(BOOL finished) {
        if (transitionCard) {
            [transitionCard removeFromSuperview];
        }
    });
}

- (void)dismissToHome:(BOOL)goHome animated:(BOOL)animated completion:(void (^)(void))completion {
    if (self.isClosing) return;
    self.isClosing = YES;
    self.userInteractionEnabled = NO;

    // If front app was killed, SpringBoard already returns to Home automatically;
    // calling clickedMenuButton again on Home Page 1 would trigger iOS 6 Spotlight Search!
    BOOL needGoHome = (goHome && !self.frontAppWasKilled) && (self.initialFrontBundleID.length > 0);
    if (needGoHome) {
        S6GoToHomeScreen();
    }

    void (^finish)(void) = ^{
        self.backdropImageView.image = nil;
        if (self.onDidDismiss) {
            void (^cb)(void) = self.onDidDismiss;
            self.onDidDismiss = nil;
            cb();
        }
        if (completion) completion();
    };

    if (!animated) {
        finish();
        return;
    }

    if (self.frontAppWasKilled || self.initialFrontBundleID.length == 0) {
        S6PlayHomeReturnZoomAnimation();
    }

    S6FluidAnimate(0.24, ^{
        self.backdropImageView.alpha = 0.0f;
        self.backdropVeilView.alpha = 0.0f;
        self.clearAllButton.alpha = 0.0f;
        self.cardsScrollView.alpha = 0.0f;
        self.cardsScrollView.transform = CGAffineTransformMakeScale(0.93f, 0.93f);
    }, ^(BOOL finished) {
        finish();
    });
}

#pragma mark - Gestures & UIScrollViewDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == self.dismissTap) {
        CGPoint pt = [touch locationInView:self];
        if (!self.clearAllButton.hidden && CGRectContainsPoint(self.clearAllButton.frame, pt)) {
            return NO;
        }
        CGPoint scrollPt = [touch locationInView:self.cardsScrollView];
        for (S6CardView *card in self.cardViews) {
            if (CGRectContainsPoint(card.frame, scrollPt)) {
                return NO;
            }
        }
    }
    return YES;
}

- (void)onBackdropTapped {
    [self dismissToHome:YES animated:YES completion:nil];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == self.cardsScrollView) {
        [self updateCardDepthTransforms];
    }
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset {
    if (scrollView != self.cardsScrollView || self.cardViews.count == 0) return;
    CGFloat rawIdx = targetContentOffset->x / MAX(1.0f, self.cardStep);
    NSInteger idx = (NSInteger)lroundf((float)rawIdx);
    if (idx < 0) idx = 0;
    if (idx >= (NSInteger)self.cardViews.count) idx = (NSInteger)self.cardViews.count - 1;
    targetContentOffset->x = (CGFloat)idx * self.cardStep;
}

#pragma mark - S6CardViewDelegate & Clear All

- (void)cardViewDidCancelKill:(S6CardView *)card {
    [self updateCardDepthTransforms];
}

- (void)cardViewTapped:(S6CardView *)card {
    if (self.isClosing || !card) return;
    NSString *targetID = card.bundleID;
    BOOL isSameFront = (!self.frontAppWasKilled && self.initialFrontBundleID.length > 0 && [self.initialFrontBundleID isEqualToString:targetID]);

    self.isClosing = YES;
    self.userInteractionEnabled = NO;

    SBApplication *targetApp = isSameFront ? nil : S6ApplicationForBundleID(targetID);

    // Start switching app underneath immediately so target app is already live as card zooms out!
    if (targetApp) {
        S6ActivateApplication(targetApp);
    }

    // Zoom selected card smoothly toward full screen
    S6FluidAnimate(0.20, ^{
        card.transform = CGAffineTransformMakeScale(1.36f, 1.36f);
        card.alpha = 0.0f;
        self.backdropImageView.alpha = 0.0f;
        self.backdropVeilView.alpha = 0.0f;
        self.clearAllButton.alpha = 0.0f;
        for (S6CardView *other in self.cardViews) {
            if (other != card) other.alpha = 0.0f;
        }
    }, ^(BOOL finished) {
        self.backdropImageView.image = nil;
        if (self.onDidDismiss) {
            void (^cb)(void) = self.onDidDismiss;
            self.onDidDismiss = nil;
            cb();
        }
    });
}

- (void)cardViewSwipedToKill:(S6CardView *)card {
    if (self.isClosing || !card) return;
    NSString *bid = card.bundleID;
    if (self.initialFrontBundleID.length > 0 && [self.initialFrontBundleID isEqualToString:bid]) {
        self.frontAppWasKilled = YES;
    }

    S6KillBundleIdentifier(bid);
    if (gSnapshotCache) [gSnapshotCache removeObjectForKey:bid];
    if (gSnapshotOrder) [gSnapshotOrder removeObject:bid];

    NSUInteger removedIdx = [self.cardViews indexOfObject:card];
    if (removedIdx != NSNotFound) {
        [self.cardViews removeObjectAtIndex:removedIdx];
    }

    CGFloat flyY = -(self.bounds.size.height);
    [UIView animateWithDuration:0.20
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
        card.transform = CGAffineTransformMakeTranslation(0.0f, flyY);
        card.alpha = 0.0f;
    } completion:^(BOOL finished) {
        [card removeFromSuperview];
    }];

    // Reflow remaining cards with silky fluid motion
    S6FluidAnimate(0.28, ^{
        for (NSUInteger i = 0; i < self.cardViews.count; i++) {
            S6CardView *c = [self.cardViews objectAtIndex:i];
            c.transform = CGAffineTransformIdentity;
            CGFloat nx = self.sideInset + (CGFloat)i * self.cardStep;
            c.frame = CGRectMake(nx, self.cardTopY, self.cardWidth, self.cardHeight);
        }
        [self updateScrollContentSize];
        CGFloat maxOffX = MAX(0.0f, self.cardsScrollView.contentSize.width - self.bounds.size.width);
        if (self.cardsScrollView.contentOffset.x > maxOffX) {
            self.cardsScrollView.contentOffset = CGPointMake(maxOffX, 0.0f);
        }
        [self updateCardDepthTransforms];
    }, ^(BOOL finished) {
        if (self.cardViews.count == 0 && !self.isClosing) {
            self.clearAllButton.hidden = YES;
            __weak S6SwitcherView *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                S6SwitcherView *ss = weakSelf;
                if (ss && !ss.isClosing) {
                    [ss dismissToHome:YES animated:YES completion:nil];
                }
            });
        }
    });
}

- (void)onClearAllTapped {
    if (self.isClosing || self.cardViews.count == 0) return;
    self.isClosing = YES;
    self.userInteractionEnabled = NO;

    NSArray *cardsCopy = [NSArray arrayWithArray:self.cardViews];
    for (S6CardView *c in cardsCopy) {
        c.isBeingKilled = YES;
        if (self.initialFrontBundleID.length > 0 && [self.initialFrontBundleID isEqualToString:c.bundleID]) {
            self.frontAppWasKilled = YES;
        }
        S6KillBundleIdentifier(c.bundleID);
    }
    if (gSnapshotCache) [gSnapshotCache removeAllObjects];
    if (gSnapshotOrder) [gSnapshotOrder removeAllObjects];

    CGFloat flyY = -(self.bounds.size.height);
    NSUInteger n = cardsCopy.count;
    for (NSUInteger i = 0; i < n; i++) {
        S6CardView *c = [cardsCopy objectAtIndex:i];
        NSTimeInterval stagger = MIN(0.18, (NSTimeInterval)i * 0.035);
        [UIView animateWithDuration:0.22
                              delay:stagger
                            options:UIViewAnimationOptionCurveEaseIn
                         animations:^{
            c.transform = CGAffineTransformMakeTranslation(0.0f, flyY);
            c.alpha = 0.0f;
        } completion:nil];
    }

    // Only call S6GoToHomeScreen if the frontmost app wasn't already killed above
    // (killing the frontmost app already exits to Home; extra clickedMenuButton opens Spotlight!)
    if (self.initialFrontBundleID.length > 0 && !self.frontAppWasKilled) {
        S6GoToHomeScreen();
    }

    __weak S6SwitcherView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        S6SwitcherView *ss = weakSelf;
        if (!ss) return;
        S6PlayHomeReturnZoomAnimation();
        [UIView animateWithDuration:0.24
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            ss.backdropImageView.alpha = 0.0f;
            ss.backdropVeilView.alpha = 0.0f;
            ss.clearAllButton.alpha = 0.0f;
        } completion:^(BOOL finished) {
            ss.backdropImageView.image = nil;
            if (ss.onDidDismiss) {
                void (^cb)(void) = ss.onDidDismiss;
                ss.onDidDismiss = nil;
                cb();
            }
        }];
    });
}

@end

// ============================================================================
// Floating Home Bar + Interactive Gesture Controller + Switcher Coordinator
// ============================================================================
typedef enum {
    S6DragModeUndecided = 0,
    S6DragModeVertical  = 1,
    S6DragModeHorizontal = 2,
    S6DragModeSwitcherOpened = 3
} S6DragMode;

@interface S6Manager : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIWindow *homeBarWindow;
@property (nonatomic, strong) UIView *homeBarPill;
@property (nonatomic, strong) UIPanGestureRecognizer *homeBarPan;
@property (nonatomic, strong) UIWindow *overlayWindow;
@property (nonatomic, strong) S6SwitcherView *switcherView;
// Interactive drag state
@property (nonatomic, assign) S6DragMode dragMode;
@property (nonatomic, copy) NSString *dragFrontBundleID;
@property (nonatomic, strong) NSArray *dragRecentIDs;
@property (nonatomic, strong) UIImageView *dragBackdropView;
@property (nonatomic, strong) UIView *dragDimView;
@property (nonatomic, strong) UIImageView *dragCardView;
@property (nonatomic, strong) UIImageView *dragNeighborCardView;
@property (nonatomic, copy) NSString *dragNeighborBundleID;
@property (nonatomic, strong) NSTimer *holdTimer;
@property (nonatomic, strong) NSTimer *barAutoHideTimer;
@property (nonatomic, assign) BOOL homeBarInstalled;
@property (nonatomic, assign) BOOL darwinRegistered;
@property (nonatomic, copy) NSString *lastSnapBundleID;
@property (nonatomic, assign) CFAbsoluteTime lastSnapTime;
@property (nonatomic, assign) UIInterfaceOrientation lastSnapOrientation;
@property (nonatomic, assign) NSUInteger pendingOpenToken;
@property (nonatomic, assign) BOOL waitingForCleanSnap;
@property (nonatomic, strong) UIImage *cachedHomeBlur;
@property (nonatomic, weak) UIView *bouncedHomeView;
+ (S6Manager *)sharedManager;
- (void)installHomeBarIfNeeded;
- (void)registerDarwinObserversIfNeeded;
- (void)layoutHomeBarForOrientation:(UIInterfaceOrientation)orient;
- (void)refreshHomeBarAppearance;
- (void)showHomeBarForOrientation:(UIInterfaceOrientation)orient;
- (void)hideHomeBarAnimated:(BOOL)animated;
- (void)hideHomeBarForLock:(BOOL)locked;
- (BOOL)isSwitcherOpen;
- (void)toggleSwitcherAnimated:(BOOL)animated;
- (void)toggleSwitcherFromHomeButton;
- (void)openSwitcherFromHomeButton;
- (void)handleCleanAppSnapReady;
- (void)openSwitcherAnimated:(BOOL)animated fromLiveCard:(UIView *)liveCard liveScreen:(UIImage *)liveScreen;
- (void)openSwitcherAnimated:(BOOL)animated fromLiveCard:(UIView *)liveCard liveScreen:(UIImage *)liveScreen orientation:(UIInterfaceOrientation)orient preferPreSnap:(BOOL)preferPreSnap;
- (void)dismissSwitcherToHome:(BOOL)goHome animated:(BOOL)animated;
- (void)captureCurrentAppSnapshotIfNeeded;
- (void)captureCurrentAppSnapshotForOrientation:(UIInterfaceOrientation)orient;
- (void)handleRemoteGoHome;
- (void)handleRemoteOpenSwitcherWithOrientation:(UIInterfaceOrientation)orient;
- (void)handleRemoteSwitchRelative:(NSInteger)delta;
@end

static void S6DarwinNotificationCallback(CFNotificationCenterRef center,
                                         void *observer,
                                         CFStringRef name,
                                         const void *object,
                                         CFDictionaryRef userInfo) {
    if (!name) return;
    NSString *n = (__bridge NSString *)name;
    void (^work)(void) = ^{
        S6Manager *mgr = [S6Manager sharedManager];
        if ([n isEqualToString:(__bridge NSString *)kS6NotifyCaptureSnap]) {
            [mgr captureCurrentAppSnapshotForOrientation:UIInterfaceOrientationPortrait];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyCaptureSnapLandR]) {
            [mgr captureCurrentAppSnapshotForOrientation:UIInterfaceOrientationLandscapeRight];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyCaptureSnapLandL]) {
            [mgr captureCurrentAppSnapshotForOrientation:UIInterfaceOrientationLandscapeLeft];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyGoHome]) {
            [mgr handleRemoteGoHome];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyOpenSwitcher]) {
            [mgr handleRemoteOpenSwitcherWithOrientation:UIInterfaceOrientationPortrait];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyOpenSwitcherLandR]) {
            [mgr handleRemoteOpenSwitcherWithOrientation:UIInterfaceOrientationLandscapeRight];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyOpenSwitcherLandL]) {
            [mgr handleRemoteOpenSwitcherWithOrientation:UIInterfaceOrientationLandscapeLeft];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifySwitchPrev]) {
            [mgr handleRemoteSwitchRelative:1];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifySwitchNext]) {
            [mgr handleRemoteSwitchRelative:-1];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyShowBar]) {
            [mgr showHomeBarForOrientation:UIInterfaceOrientationPortrait];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyShowBarLandR]) {
            [mgr showHomeBarForOrientation:UIInterfaceOrientationLandscapeRight];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyShowBarLandL]) {
            [mgr showHomeBarForOrientation:UIInterfaceOrientationLandscapeLeft];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyHideBar]) {
            [mgr hideHomeBarAnimated:YES];
        } else if ([n isEqualToString:(__bridge NSString *)kS6NotifyAppSnapReady]) {
            [mgr handleCleanAppSnapReady];
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

@implementation S6Manager

+ (S6Manager *)sharedManager {
    if (!gSwitcherManager) {
        gSwitcherManager = [[S6Manager alloc] init];
    }
    return gSwitcherManager;
}

- (void)registerDarwinObserversIfNeeded {
    if (self.darwinRegistered) return;
    self.darwinRegistered = YES;
    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    CFStringRef names[] = {
        kS6NotifyCaptureSnap, kS6NotifyCaptureSnapLandR, kS6NotifyCaptureSnapLandL,
        kS6NotifyGoHome,
        kS6NotifyOpenSwitcher, kS6NotifyOpenSwitcherLandR, kS6NotifyOpenSwitcherLandL,
        kS6NotifySwitchPrev, kS6NotifySwitchNext,
        kS6NotifyShowBar, kS6NotifyShowBarLandR, kS6NotifyShowBarLandL,
        kS6NotifyHideBar, kS6NotifyAppSnapReady
    };
    size_t count = sizeof(names) / sizeof(names[0]);
    for (size_t i = 0; i < count; i++) {
        CFNotificationCenterAddObserver(nc, (__bridge const void *)self, S6DarwinNotificationCallback,
                                        names[i], NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}

- (void)layoutHomeBarForOrientation:(UIInterfaceOrientation)orient {
    if (!self.homeBarWindow || !self.homeBarPill) return;
    CGRect sb = [UIScreen mainScreen].bounds;
    CGFloat w = sb.size.width;
    CGFloat h = sb.size.height;
    CGFloat strip = 18.0f;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (orient == UIInterfaceOrientationLandscapeRight) {
        // Visual bottom is x = 0 (volume button side)
        CGFloat barH = h - 80.0f;
        self.homeBarWindow.frame = CGRectMake(0.0f, 40.0f, strip, barH);
        CGFloat pillW = 4.0f;
        CGFloat pillH = 144.0f;
        self.homeBarPill.frame = CGRectMake(4.0f, floorf((float)((barH - pillH) * 0.5f)), pillW, pillH);
        self.homeBarPill.layer.cornerRadius = 2.0f;
        self.homeBarPill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.homeBarPill.bounds cornerRadius:2.0f].CGPath;
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        // Visual bottom is x = w (SIM tray side)
        CGFloat barH = h - 80.0f;
        self.homeBarWindow.frame = CGRectMake(w - strip, 40.0f, strip, barH);
        CGFloat pillW = 4.0f;
        CGFloat pillH = 144.0f;
        self.homeBarPill.frame = CGRectMake(strip - pillW - 4.0f, floorf((float)((barH - pillH) * 0.5f)), pillW, pillH);
        self.homeBarPill.layer.cornerRadius = 2.0f;
        self.homeBarPill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.homeBarPill.bounds cornerRadius:2.0f].CGPath;
    } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
        CGFloat barW = w - 72.0f;
        self.homeBarWindow.frame = CGRectMake(36.0f, 0.0f, barW, strip);
        CGFloat pillW = 118.0f;
        CGFloat pillH = 4.0f;
        self.homeBarPill.frame = CGRectMake(floorf((float)((barW - pillW) * 0.5f)), 4.0f, pillW, pillH);
        self.homeBarPill.layer.cornerRadius = 2.0f;
        self.homeBarPill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.homeBarPill.bounds cornerRadius:2.0f].CGPath;
    } else {
        CGFloat barW = w - 72.0f;
        self.homeBarWindow.frame = CGRectMake(36.0f, h - strip, barW, strip);
        CGFloat pillW = 118.0f;
        CGFloat pillH = 4.0f;
        self.homeBarPill.frame = CGRectMake(floorf((float)((barW - pillW) * 0.5f)), strip - pillH - 4.0f, pillW, pillH);
        self.homeBarPill.layer.cornerRadius = 2.0f;
        self.homeBarPill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.homeBarPill.bounds cornerRadius:2.0f].CGPath;
    }
    [CATransaction commit];
}

- (void)installHomeBarIfNeeded {
    [self registerDarwinObserversIfNeeded];
    if (self.homeBarInstalled) return;
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    if (screenBounds.size.width < 100.0f || screenBounds.size.height < 100.0f) return;

    self.homeBarInstalled = YES;

    self.homeBarWindow = [[UIWindow alloc] initWithFrame:CGRectZero];
    self.homeBarWindow.windowLevel = 1050.0f;
    self.homeBarWindow.backgroundColor = [UIColor clearColor];
    self.homeBarWindow.clipsToBounds = NO;
    self.homeBarWindow.userInteractionEnabled = YES;

    self.homeBarPill = [[UIView alloc] initWithFrame:CGRectZero];
    self.homeBarPill.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.82f];
    self.homeBarPill.layer.shadowColor = [UIColor blackColor].CGColor;
    self.homeBarPill.layer.shadowOpacity = 0.48f;
    self.homeBarPill.layer.shadowRadius = 2.0f;
    self.homeBarPill.layer.shadowOffset = CGSizeMake(0.0f, 0.5f);
    self.homeBarPill.alpha = 0.0f;
    self.homeBarPill.userInteractionEnabled = NO;
    [self.homeBarWindow addSubview:self.homeBarPill];

    [self layoutHomeBarForOrientation:UIInterfaceOrientationPortrait];

    self.homeBarPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onHomeBarPan:)];
    self.homeBarPan.delegate = self;
    [self.homeBarWindow addGestureRecognizer:self.homeBarPan];

    // Never call makeKeyAndVisible -> keeps keyboard/first-responder intact in all apps!
    self.homeBarWindow.hidden = S6IsDeviceLocked();
    [self refreshHomeBarAppearance];
}

- (void)invalidateBarAutoHideTimer {
    if (self.barAutoHideTimer) {
        [self.barAutoHideTimer invalidate];
        self.barAutoHideTimer = nil;
    }
}

- (void)showHomeBarForOrientation:(UIInterfaceOrientation)orient {
    if (!self.homeBarWindow || S6IsDeviceLocked() || self.switcherView != nil) return;
    [self layoutHomeBarForOrientation:orient];
    self.homeBarWindow.hidden = NO;
    [self invalidateBarAutoHideTimer];
    [UIView animateWithDuration:0.12 animations:^{
        self.homeBarPill.alpha = 0.86f;
    }];
    // Failsafe auto-hide so Home Bar can never stay stuck visible over app content
    self.barAutoHideTimer = [NSTimer scheduledTimerWithTimeInterval:0.95
                                                             target:self
                                                           selector:@selector(onBarAutoHideTimerFired)
                                                           userInfo:nil
                                                            repeats:NO];
}

- (void)onBarAutoHideTimerFired {
    [self invalidateBarAutoHideTimer];
    [self hideHomeBarAnimated:YES];
}

- (void)hideHomeBarAnimated:(BOOL)animated {
    [self invalidateBarAutoHideTimer];
    if (!self.homeBarPill) return;
    if (!animated) {
        self.homeBarPill.alpha = 0.0f;
        return;
    }
    [UIView animateWithDuration:0.25 animations:^{
        self.homeBarPill.alpha = 0.0f;
    }];
}

- (void)refreshHomeBarAppearance {
    if (!self.homeBarWindow) return;
    if (S6IsDeviceLocked() || self.switcherView != nil) {
        [self invalidateBarAutoHideTimer];
        self.homeBarPill.alpha = 0.0f;
        self.homeBarWindow.hidden = YES;
        return;
    }
    self.homeBarWindow.hidden = NO;
    BOOL inApp = (S6FrontMostApplication() != nil);
    if (!inApp) {
        [self layoutHomeBarForOrientation:UIInterfaceOrientationPortrait];
    }
    self.homeBarWindow.userInteractionEnabled = !inApp;
    // Stay hidden when idle so bottom tab bars / content are never covered!
    [self hideHomeBarAnimated:YES];
}

- (void)hideHomeBarForLock:(BOOL)locked {
    if (!self.homeBarWindow) return;
    if (locked) {
        [self cancelDragImmediate];
        [self dismissSwitcherToHome:NO animated:NO];
        self.homeBarWindow.hidden = YES;
    } else {
        [self refreshHomeBarAppearance];
    }
}

- (BOOL)isSwitcherOpen {
    return (self.switcherView != nil);
}

- (void)captureCurrentAppSnapshotIfNeeded {
    [self captureCurrentAppSnapshotForOrientation:S6CurrentSpringBoardOrientation()];
}

- (void)captureCurrentAppSnapshotForOrientation:(UIInterfaceOrientation)orient {
    SBApplication *front = S6FrontMostApplication();
    if (!front || ![front respondsToSelector:@selector(displayIdentifier)]) return;
    NSString *bid = [front displayIdentifier];
    if (bid.length == 0) return;
    UIImage *live = S6CaptureLiveScreenImage();
    if (live) {
        UIImage *thumb = S6OrientedDownscaleImage(live, orient, [UIScreen mainScreen].scale);
        if (thumb) {
            S6CacheSnapshot(thumb, bid);
            self.lastSnapBundleID = bid;
            self.lastSnapTime = CFAbsoluteTimeGetCurrent();
            self.lastSnapOrientation = orient;
        }
    }
}

- (void)handleRemoteGoHome {
    if (S6IsDeviceLocked()) return;
    [self hideHomeBarAnimated:NO];
    if (self.switcherView) {
        [self dismissSwitcherToHome:YES animated:YES];
        return;
    }
    if (S6FrontMostApplication() != nil) {
        S6GoToHomeScreen();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            S6PostDarwin(kS6NotifyRestoreApp);
            [self refreshHomeBarAppearance];
        });
    }
}

- (void)handleRemoteOpenSwitcherWithOrientation:(UIInterfaceOrientation)orient {
    if (S6IsDeviceLocked()) return;
    [self installHomeBarIfNeeded];
    if (!self.switcherView) {
        [self openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil orientation:orient preferPreSnap:YES];
    }
}

- (void)handleRemoteSwitchRelative:(NSInteger)delta {
    if (S6IsDeviceLocked() || self.switcherView != nil) return;
    NSArray *ids = S6RecentBundleIdentifiers();
    if (ids.count < 2) return;

    SBApplication *front = S6FrontMostApplication();
    NSString *frontID = (front && [front respondsToSelector:@selector(displayIdentifier)]) ? [front displayIdentifier] : nil;
    NSUInteger curIdx = (frontID.length > 0) ? [ids indexOfObject:frontID] : 0;
    if (curIdx == NSNotFound) curIdx = 0;

    NSInteger targetIdx = (NSInteger)curIdx + delta;
    if (targetIdx < 0 || targetIdx >= (NSInteger)ids.count) return;

    NSString *targetID = [ids objectAtIndex:(NSUInteger)targetIdx];
    SBApplication *targetApp = S6ApplicationForBundleID(targetID);
    if (targetApp) {
        S6ActivateApplication(targetApp);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            S6PostDarwin(kS6NotifyRestoreApp);
            [self refreshHomeBarAppearance];
        });
    }
}

#pragma mark - Interactive Overlay Cleanup

- (void)invalidateHoldTimer {
    if (self.holdTimer) {
        [self.holdTimer invalidate];
        self.holdTimer = nil;
    }
}

- (void)clearDragViews {
    [self invalidateHoldTimer];
    [self.dragBackdropView removeFromSuperview];
    [self.dragDimView removeFromSuperview];
    [self.dragNeighborCardView removeFromSuperview];
    [self.dragCardView removeFromSuperview];
    self.dragBackdropView = nil;
    self.dragDimView = nil;
    self.dragNeighborCardView = nil;
    self.dragCardView = nil;
    self.dragNeighborBundleID = nil;
    self.dragFrontBundleID = nil;
    self.dragRecentIDs = nil;
    self.dragMode = S6DragModeUndecided;

    if (!self.switcherView && self.overlayWindow) {
        self.overlayWindow.hidden = YES;
        self.overlayWindow = nil;
    }
}

- (void)cancelDragImmediate {
    [self clearDragViews];
    [self restoreBouncedHomeViewAnimated:NO];
    [self invalidateBarAutoHideTimer];
    self.homeBarPill.transform = CGAffineTransformIdentity;
    self.homeBarPill.alpha = 0.0f;
}

- (UIView *)homeContentViewForBounce {
    return S6HomeContentView();
}

- (void)restoreBouncedHomeViewAnimated:(BOOL)animated {
    UIView *hv = self.bouncedHomeView;
    self.bouncedHomeView = nil;
    if (!hv) return;
    if (!animated) {
        hv.transform = CGAffineTransformIdentity;
        hv.alpha = 1.0f;
        return;
    }
    S6FluidAnimate(0.28, ^{
        hv.transform = CGAffineTransformIdentity;
        hv.alpha = 1.0f;
    }, nil);
}

- (void)playEmptyHomeBounce {
    UIView *hv = [self homeContentViewForBounce];
    if (!hv) return;
    [self clearDragViews];
    self.bouncedHomeView = hv;

    CGRect screenBounds = [UIScreen mainScreen].bounds;
    UIImage *blurredBg = S6BlurredSpringBoardBackdrop();
    if (blurredBg) {
        self.cachedHomeBlur = blurredBg;
    } else {
        blurredBg = self.cachedHomeBlur;
    }

    UIImageView *bg = nil;
    UIView *dim = nil;
    if (blurredBg) {
        [self ensureOverlayWindow];
        self.overlayWindow.windowLevel = 1040.0f;
        self.overlayWindow.userInteractionEnabled = NO;

        bg = [[UIImageView alloc] initWithFrame:screenBounds];
        bg.contentMode = UIViewContentModeScaleAspectFill;
        bg.image = blurredBg;
        bg.alpha = 0.0f;
        [self.overlayWindow addSubview:bg];
        self.dragBackdropView = bg;

        dim = [[UIView alloc] initWithFrame:screenBounds];
        dim.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.34f];
        dim.alpha = 0.0f;
        [self.overlayWindow addSubview:dim];
        self.dragDimView = dim;
    }

    __weak S6Manager *weakSelf = self;
    [UIView animateWithDuration:0.15
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        hv.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(0.955f, 0.955f),
            CGAffineTransformMakeTranslation(0.0f, -12.0f));
        if (bg) bg.alpha = 1.0f;
        if (dim) dim.alpha = 0.65f;
    } completion:^(BOOL finished) {
        S6Manager *ss = weakSelf;
        if (ss) {
            [ss restoreBouncedHomeViewAnimated:YES];
        } else {
            hv.transform = CGAffineTransformIdentity;
        }
        if (bg) {
            S6FluidAnimate(0.32, ^{
                bg.alpha = 0.0f;
                if (dim) dim.alpha = 0.0f;
            }, ^(BOOL done) {
                S6Manager *ss2 = weakSelf;
                if (ss2 && ss2.dragBackdropView == bg) {
                    [ss2 clearDragViews];
                } else {
                    [bg removeFromSuperview];
                    [dim removeFromSuperview];
                }
            });
        }
    }];
}

- (void)ensureOverlayWindow {
    if (!self.overlayWindow) {
        CGRect sb = [UIScreen mainScreen].bounds;
        self.overlayWindow = [[UIWindow alloc] initWithFrame:sb];
        self.overlayWindow.backgroundColor = [UIColor clearColor];
        self.overlayWindow.hidden = NO;
    }
    self.overlayWindow.windowLevel = 1060.0f;
    self.overlayWindow.userInteractionEnabled = YES;
}

#pragma mark - Home Bar Pan Gesture (Swipe Up Home / Hold Switcher / Swipe Side App Switch)

- (void)onHomeBarPan:(UIPanGestureRecognizer *)pan {
    if (S6IsDeviceLocked() || self.switcherView != nil) return;

    CGRect screenBounds = [UIScreen mainScreen].bounds;
    CGFloat w = screenBounds.size.width;
    CGFloat h = screenBounds.size.height;
    CGPoint tr = [pan translationInView:self.homeBarWindow];
    CGPoint vel = [pan velocityInView:self.homeBarWindow];

    if (pan.state == UIGestureRecognizerStateBegan) {
        [self clearDragViews];
        self.dragMode = S6DragModeUndecided;
        self.dragRecentIDs = S6RecentBundleIdentifiers();

        SBApplication *front = S6FrontMostApplication();
        if (front && [front respondsToSelector:@selector(displayIdentifier)]) {
            self.dragFrontBundleID = [front displayIdentifier];
        } else {
            self.dragFrontBundleID = nil;
        }

        // Tactile pill stretch on touch
        [UIView animateWithDuration:0.10 animations:^{
            self.homeBarPill.transform = CGAffineTransformMakeScale(1.08f, 1.0f);
            self.homeBarPill.alpha = 1.0f;
        }];

        if (self.dragFrontBundleID.length > 0) {
            UIImage *liveScreen = S6CaptureLiveScreenImage();
            if (liveScreen) {
                UIImage *thumb = S6DownscaleImage(liveScreen, CGSizeMake(204.0f, 306.0f), 1.5f);
                if (thumb) S6CacheSnapshot(thumb, self.dragFrontBundleID);
            }

            [self ensureOverlayWindow];

            UIImage *blurredBg = S6BlurredSpringBoardBackdrop();
            if (!blurredBg && liveScreen) {
                blurredBg = S6BlurredImageFromImage(liveScreen, screenBounds.size);
            }

            self.dragBackdropView = [[UIImageView alloc] initWithFrame:screenBounds];
            self.dragBackdropView.contentMode = UIViewContentModeScaleAspectFill;
            self.dragBackdropView.image = blurredBg;
            self.dragBackdropView.alpha = 0.0f;
            [self.overlayWindow addSubview:self.dragBackdropView];

            self.dragDimView = [[UIView alloc] initWithFrame:screenBounds];
            self.dragDimView.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.34f];
            self.dragDimView.alpha = 0.0f;
            [self.overlayWindow addSubview:self.dragDimView];

            self.dragCardView = [[UIImageView alloc] initWithFrame:screenBounds];
            self.dragCardView.contentMode = UIViewContentModeScaleAspectFill;
            self.dragCardView.image = liveScreen ? liveScreen : S6SnapshotForBundleID(self.dragFrontBundleID);
            self.dragCardView.backgroundColor = [UIColor blackColor];
            self.dragCardView.clipsToBounds = YES;
            self.dragCardView.layer.cornerRadius = 0.0f;
            [self.overlayWindow addSubview:self.dragCardView];
        } else if (self.dragRecentIDs.count == 0) {
            UIImage *blurredBg = S6BlurredSpringBoardBackdrop();
            if (blurredBg) {
                self.cachedHomeBlur = blurredBg;
            } else {
                blurredBg = self.cachedHomeBlur;
            }
            if (blurredBg) {
                [self ensureOverlayWindow];
                self.overlayWindow.windowLevel = 1040.0f;
                self.overlayWindow.userInteractionEnabled = NO;

                self.dragBackdropView = [[UIImageView alloc] initWithFrame:screenBounds];
                self.dragBackdropView.contentMode = UIViewContentModeScaleAspectFill;
                self.dragBackdropView.image = blurredBg;
                self.dragBackdropView.alpha = 0.0f;
                [self.overlayWindow addSubview:self.dragBackdropView];

                self.dragDimView = [[UIView alloc] initWithFrame:screenBounds];
                self.dragDimView.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.34f];
                self.dragDimView.alpha = 0.0f;
                [self.overlayWindow addSubview:self.dragDimView];
            }
        }
        return;
    }

    if (self.dragMode == S6DragModeSwitcherOpened) {
        return;
    }

    if (pan.state == UIGestureRecognizerStateChanged) {
        // Subtle pill nudge following thumb
        CGFloat pillTx = MAX(-14.0f, MIN(14.0f, tr.x * 0.16f));
        CGFloat pillTy = MAX(-4.0f, MIN(1.0f, tr.y * 0.05f));
        self.homeBarPill.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(1.08f, 1.0f),
            CGAffineTransformMakeTranslation(pillTx, pillTy));

        // On Home Screen (no foreground app)
        if (self.dragFrontBundleID.length == 0) {
            // iPhone X empty-switcher rubber-band bounce when NO recent apps are open!
            if (self.dragRecentIDs.count == 0) {
                CGFloat dy = MAX(0.0f, -tr.y);
                UIView *hv = self.bouncedHomeView ? self.bouncedHomeView : [self homeContentViewForBounce];
                if (hv) {
                    self.bouncedHomeView = hv;
                    CGFloat res = (dy > 0.0f) ? (1.0f - 1.0f / (1.0f + dy / 140.0f)) : 0.0f;
                    CGFloat sc = 1.0f - res * 0.055f;
                    CGFloat ty = -res * 18.0f;
                    hv.transform = CGAffineTransformConcat(
                        CGAffineTransformMakeScale(sc, sc),
                        CGAffineTransformMakeTranslation(0.0f, ty));
                }
                if (self.dragBackdropView) {
                    CGFloat blurProg = (dy > 24.0f) ? MIN(1.0f, (dy - 24.0f) / 150.0f) : 0.0f;
                    CGFloat eased = blurProg * (2.0f - blurProg);
                    self.dragBackdropView.alpha = eased * 1.0f;
                    self.dragDimView.alpha = eased * 0.65f;
                }
            }
            return;
        }

        // Decide drag direction once finger moves >= 10pt
        if (self.dragMode == S6DragModeUndecided) {
            CGFloat absX = fabsf((float)tr.x);
            CGFloat absY = fabsf((float)tr.y);
            if (absX > 10.0f || absY > 10.0f) {
                if (absX > absY * 1.30f && tr.y > -24.0f) {
                    self.dragMode = S6DragModeHorizontal;
                    [self prepareNeighborCardForHorizontalDirection:(tr.x >= 0.0f)];
                } else {
                    self.dragMode = S6DragModeVertical;
                }
            }
        }

        if (self.dragMode == S6DragModeVertical) {
            CGFloat dy = MAX(0.0f, -tr.y);
            CGFloat progress = MIN(1.0f, dy / 220.0f);
            CGFloat scale = 1.0f - progress * 0.44f; // 1.0 -> 0.56
            CGFloat tx = tr.x * 0.42f;
            CGFloat ty = -dy * 0.46f;

            self.dragCardView.layer.cornerRadius = MIN(26.0f, progress * 34.0f);
            self.dragCardView.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(scale, scale),
                CGAffineTransformMakeTranslation(tx, ty));
            self.dragBackdropView.alpha = MIN(1.0f, progress * 1.4f);
            self.dragDimView.alpha = MIN(1.0f, progress * 1.4f);

            // Hold detection: dragged up >= 76pt and paused still (~0.30s) -> enter App Switcher!
            if (dy >= 76.0f && fabsf((float)vel.y) < 65.0f) {
                if (!self.holdTimer) {
                    self.holdTimer = [NSTimer scheduledTimerWithTimeInterval:0.30
                                                                      target:self
                                                                    selector:@selector(onHoldTimerFired)
                                                                    userInfo:nil
                                                                     repeats:NO];
                }
            } else {
                [self invalidateHoldTimer];
            }
        } else if (self.dragMode == S6DragModeHorizontal) {
            [self invalidateHoldTimer];
            CGFloat dx = tr.x;
            BOOL goingRight = (dx >= 0.0f);
            [self prepareNeighborCardForHorizontalDirection:goingRight];

            BOOL hasTarget = (self.dragNeighborBundleID.length > 0);
            CGFloat effDx = hasTarget ? dx : (dx * 0.24f);
            CGFloat progress = MIN(1.0f, fabsf((float)effDx) / w);
            CGFloat scale = 1.0f - progress * 0.08f;

            self.dragCardView.layer.cornerRadius = MIN(20.0f, progress * 36.0f);
            self.dragCardView.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(scale, scale),
                CGAffineTransformMakeTranslation(effDx, 0.0f));
            self.dragBackdropView.alpha = MIN(1.0f, progress * 1.6f);
            self.dragDimView.alpha = MIN(1.0f, progress * 1.6f);

            if (self.dragNeighborCardView && hasTarget) {
                CGFloat startX = goingRight ? (-w - 16.0f) : (w + 16.0f);
                self.dragNeighborCardView.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeScale(0.92f + progress * 0.08f, 0.92f + progress * 0.08f),
                    CGAffineTransformMakeTranslation(startX + effDx, 0.0f));
                self.dragNeighborCardView.alpha = 1.0f;
            }
        }
        return;
    }

    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        [self invalidateHoldTimer];
        [UIView animateWithDuration:0.22 animations:^{
            self.homeBarPill.transform = CGAffineTransformIdentity;
            self.homeBarPill.alpha = 0.0f;
        }];

        // On Home Screen: bounce back if empty; otherwise deliberate swipe up -> Switcher, swipe right -> last app
        if (self.dragFrontBundleID.length == 0) {
            if (self.dragRecentIDs.count == 0) {
                [self restoreBouncedHomeViewAnimated:YES];
                UIImageView *bg = self.dragBackdropView;
                UIView *dim = self.dragDimView;
                if (bg && bg.alpha > 0.001f) {
                    __weak S6Manager *weakSelf = self;
                    S6FluidAnimate(0.28, ^{
                        bg.alpha = 0.0f;
                        dim.alpha = 0.0f;
                    }, ^(BOOL finished) {
                        S6Manager *ss = weakSelf;
                        if (ss && ss.dragBackdropView == bg) {
                            [ss clearDragViews];
                        } else {
                            [bg removeFromSuperview];
                            [dim removeFromSuperview];
                        }
                    });
                } else {
                    [self clearDragViews];
                }
                [self refreshHomeBarAppearance];
                return;
            }
            if (pan.state == UIGestureRecognizerStateEnded) {
                if (-tr.y >= 72.0f || (-vel.y >= 460.0f && -tr.y >= 44.0f)) {
                    [self openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil];
                } else if (tr.x >= 68.0f || (vel.x >= 420.0f && tr.x >= 36.0f)) {
                    if (self.dragRecentIDs.count > 0) {
                        NSString *lastID = [self.dragRecentIDs objectAtIndex:0];
                        SBApplication *lastApp = S6ApplicationForBundleID(lastID);
                        if (lastApp) S6ActivateApplication(lastApp);
                    }
                }
            }
            [self clearDragViews];
            [self refreshHomeBarAppearance];
            return;
        }

        if (pan.state == UIGestureRecognizerStateCancelled) {
            [self animateDragCancel];
            return;
        }

        if (self.dragMode == S6DragModeHorizontal) {
            BOOL commit = (self.dragNeighborBundleID.length > 0) &&
                          (fabsf((float)tr.x) >= 64.0f || fabsf((float)vel.x) >= 340.0f);
            if (commit) {
                NSString *targetID = [self.dragNeighborBundleID copy];
                BOOL goingRight = (tr.x >= 0.0f);
                CGFloat exitX = goingRight ? (w + 20.0f) : (-w - 20.0f);
                [UIView animateWithDuration:0.20
                                      delay:0.0
                                    options:UIViewAnimationOptionCurveEaseOut
                                 animations:^{
                    self.dragCardView.transform = CGAffineTransformMakeTranslation(exitX, 0.0f);
                    self.dragNeighborCardView.transform = CGAffineTransformIdentity;
                    self.dragNeighborCardView.layer.cornerRadius = 0.0f;
                } completion:^(BOOL finished) {
                    SBApplication *targetApp = S6ApplicationForBundleID(targetID);
                    if (targetApp) {
                        S6ActivateApplication(targetApp);
                    }
                    [self clearDragViews];
                    [self refreshHomeBarAppearance];
                }];
            } else {
                [self animateDragCancel];
            }
            return;
        }

        // Vertical release: swipe up & release -> Go Home; short nudge -> Cancel (Switcher requires hold)
        CGFloat dy = -tr.y;
        CGFloat vy = -vel.y;
        if ((vy > 240.0f && dy >= 30.0f) || (dy >= 64.0f && vy >= -120.0f)) {
            // Go Home!
            S6GoToHomeScreen();
            [UIView animateWithDuration:0.22
                                  delay:0.0
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{
                self.dragCardView.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeScale(0.20f, 0.20f),
                    CGAffineTransformMakeTranslation(0.0f, -h * 0.14f));
                self.dragCardView.alpha = 0.0f;
                self.dragBackdropView.alpha = 0.0f;
                self.dragDimView.alpha = 0.0f;
            } completion:^(BOOL finished) {
                [self clearDragViews];
                [self refreshHomeBarAppearance];
            }];
        } else {
            [self animateDragCancel];
        }
    }
}

- (void)prepareNeighborCardForHorizontalDirection:(BOOL)goingRight {
    if (!self.dragRecentIDs || self.dragRecentIDs.count < 2 || !self.dragFrontBundleID) {
        self.dragNeighborBundleID = nil;
        return;
    }
    NSUInteger curIdx = [self.dragRecentIDs indexOfObject:self.dragFrontBundleID];
    if (curIdx == NSNotFound) curIdx = 0;

    NSInteger nextIdx = goingRight ? ((NSInteger)curIdx + 1) : ((NSInteger)curIdx - 1);
    if (nextIdx < 0 || nextIdx >= (NSInteger)self.dragRecentIDs.count) {
        self.dragNeighborBundleID = nil;
        self.dragNeighborCardView.alpha = 0.0f;
        return;
    }

    NSString *targetID = [self.dragRecentIDs objectAtIndex:(NSUInteger)nextIdx];
    if (self.dragNeighborBundleID && [self.dragNeighborBundleID isEqualToString:targetID] && self.dragNeighborCardView) {
        return;
    }

    self.dragNeighborBundleID = targetID;
    [self.dragNeighborCardView removeFromSuperview];
    CGRect sb = [UIScreen mainScreen].bounds;
    self.dragNeighborCardView = [[UIImageView alloc] initWithFrame:sb];
    self.dragNeighborCardView.contentMode = UIViewContentModeScaleAspectFill;
    self.dragNeighborCardView.backgroundColor = [UIColor colorWithRed:0.12f green:0.14f blue:0.18f alpha:1.0f];
    self.dragNeighborCardView.image = S6SnapshotForBundleID(targetID);
    self.dragNeighborCardView.clipsToBounds = YES;
    self.dragNeighborCardView.layer.cornerRadius = 18.0f;
    [self.overlayWindow insertSubview:self.dragNeighborCardView belowSubview:self.dragCardView];
}

- (void)onHoldTimerFired {
    [self invalidateHoldTimer];
    if (self.dragMode != S6DragModeVertical || self.switcherView != nil) return;
    [self transitionDragToSwitcher];
}

- (void)transitionDragToSwitcher {
    self.dragMode = S6DragModeSwitcherOpened;
    self.homeBarPill.transform = CGAffineTransformIdentity;
    UIView *cardToHandOff = self.dragCardView;
    UIImage *liveImg = self.dragCardView.image;
    self.dragCardView = nil;
    [self.dragBackdropView removeFromSuperview];
    [self.dragDimView removeFromSuperview];
    [self.dragNeighborCardView removeFromSuperview];
    self.dragBackdropView = nil;
    self.dragDimView = nil;
    self.dragNeighborCardView = nil;
    self.dragNeighborBundleID = nil;

    [self openSwitcherAnimated:YES fromLiveCard:cardToHandOff liveScreen:liveImg];
}

- (void)animateDragCancel {
    [UIView animateWithDuration:0.20
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.dragCardView.transform = CGAffineTransformIdentity;
        self.dragCardView.layer.cornerRadius = 0.0f;
        self.dragBackdropView.alpha = 0.0f;
        self.dragDimView.alpha = 0.0f;
        if (self.dragNeighborCardView) {
            self.dragNeighborCardView.alpha = 0.0f;
        }
    } completion:^(BOOL finished) {
        [self clearDragViews];
        [self refreshHomeBarAppearance];
    }];
}

#pragma mark - App Switcher Presentation

- (void)toggleSwitcherAnimated:(BOOL)animated {
    if (S6IsDeviceLocked()) return;
    self.pendingOpenToken = self.pendingOpenToken + 1;
    if (self.switcherView) {
        [self dismissSwitcherToHome:NO animated:animated];
    } else {
        [self openSwitcherAnimated:animated fromLiveCard:nil liveScreen:nil];
    }
}

- (void)toggleSwitcherFromHomeButton {
    if (S6IsDeviceLocked()) return;
    if (self.switcherView) {
        self.pendingOpenToken = self.pendingOpenToken + 1;
        [self dismissSwitcherToHome:NO animated:YES];
        return;
    }
    [self openSwitcherFromHomeButton];
}

- (void)openSwitcherFromHomeButton {
    if (S6IsDeviceLocked() || self.switcherView != nil) return;
    self.pendingOpenToken = self.pendingOpenToken + 1;
    SBApplication *front = S6FrontMostApplication();
    if (front != nil) {
        // Ask foreground app to render its own clean UIWindow (0% AssistiveTouch menu or dot!)
        self.waitingForCleanSnap = YES;
        NSUInteger tok = self.pendingOpenToken;
        S6PostDarwin(kS6NotifyRequestAppSnap);

        // Fallback timeout (~0.14s) for OpenGL games or frozen apps that don't reply
        __weak S6Manager *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            S6Manager *ss = weakSelf;
            if (!ss || !ss.waitingForCleanSnap || ss.pendingOpenToken != tok || ss.switcherView != nil || S6IsDeviceLocked()) return;
            ss.waitingForCleanSnap = NO;
            [ss openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil orientation:S6CurrentSpringBoardOrientation() preferPreSnap:YES];
        });
    } else {
        [self openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil];
    }
}

- (void)handleCleanAppSnapReady {
    SBApplication *front = S6FrontMostApplication();
    NSString *frontID = (front && [front respondsToSelector:@selector(displayIdentifier)]) ? [front displayIdentifier] : nil;
    if (frontID.length > 0) {
        UIImage *cleanImg = S6LoadCleanInAppSnapshot(frontID, 5.0);
        if (cleanImg) {
            S6CacheSnapshot(cleanImg, frontID);
            self.lastSnapBundleID = frontID;
            self.lastSnapTime = CFAbsoluteTimeGetCurrent();
            self.lastSnapOrientation = S6CurrentSpringBoardOrientation();
        }
    }
    if (self.waitingForCleanSnap && !self.switcherView && !S6IsDeviceLocked()) {
        self.waitingForCleanSnap = NO;
        self.pendingOpenToken = self.pendingOpenToken + 1;
        [self openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil orientation:S6CurrentSpringBoardOrientation() preferPreSnap:YES];
    }
}

- (void)openSwitcherAnimated:(BOOL)animated fromLiveCard:(UIView *)liveCard liveScreen:(UIImage *)liveScreen {
    UIInterfaceOrientation orient = S6CurrentSpringBoardOrientation();
    [self openSwitcherAnimated:animated fromLiveCard:liveCard liveScreen:liveScreen orientation:orient preferPreSnap:NO];
}

- (void)openSwitcherAnimated:(BOOL)animated fromLiveCard:(UIView *)liveCard liveScreen:(UIImage *)liveScreen orientation:(UIInterfaceOrientation)orient preferPreSnap:(BOOL)preferPreSnap {
    if (S6IsDeviceLocked()) return;
    if (self.switcherView) return;

    SBApplication *front = S6FrontMostApplication();
    NSString *frontID = (front && [front respondsToSelector:@selector(displayIdentifier)]) ? [front displayIdentifier] : nil;

    // On Home Screen always stay Portrait
    if (frontID.length == 0) {
        orient = UIInterfaceOrientationPortrait;
    }

    UIImage *frontThumb = nil;
    if (frontID.length > 0) {
        // 1. Check fresh clean in-app UIWindow snapshot first (zero AssistiveTouch!)
        UIImage *cleanDisk = S6LoadCleanInAppSnapshot(frontID, 4.0);
        if (cleanDisk) {
            S6CacheSnapshot(cleanDisk, frontID);
            self.lastSnapBundleID = frontID;
            self.lastSnapTime = CFAbsoluteTimeGetCurrent();
            self.lastSnapOrientation = orient;
            frontThumb = cleanDisk;
        }
        // 2. Otherwise check fresh pre-captured cache
        if (!frontThumb) {
            BOOL hasFreshPreSnap = (preferPreSnap &&
                                    self.lastSnapBundleID && [self.lastSnapBundleID isEqualToString:frontID] &&
                                    (CFAbsoluteTimeGetCurrent() - self.lastSnapTime) < 4.0 &&
                                    gSnapshotCache && [gSnapshotCache objectForKey:frontID] != nil);
            if (hasFreshPreSnap) {
                frontThumb = [gSnapshotCache objectForKey:frontID];
            }
        }
        // 3. Fallback: live screen capture (used for OpenGL games)
        if (!frontThumb) {
            UIImage *src = liveScreen ? liveScreen : S6CaptureLiveScreenImage();
            if (src) {
                UIImage *thumb = S6OrientedDownscaleImage(src, orient, [UIScreen mainScreen].scale);
                if (thumb) {
                    S6CacheSnapshot(thumb, frontID);
                    self.lastSnapBundleID = frontID;
                    self.lastSnapTime = CFAbsoluteTimeGetCurrent();
                    self.lastSnapOrientation = orient;
                    frontThumb = thumb;
                }
            }
        }
    }

    NSArray *ids = S6RecentBundleIdentifiers();
    // iPhone X behavior: if on Home Screen with NO recent apps, play gentle Home bounce instead of empty Switcher!
    if (ids.count == 0 && frontID.length == 0) {
        [self playEmptyHomeBounce];
        return;
    }

    CGRect sb = [UIScreen mainScreen].bounds;
    BOOL isLand = UIInterfaceOrientationIsLandscape(orient);
    CGSize svSize = isLand ? CGSizeMake(sb.size.height, sb.size.width) : sb.size;

    // Build 100% opaque frosted blurred backdrop:
    // - Inside any app: blur the foreground app's upright snapshot (never SpringBoard's transparent hole!)
    // - On Home Screen: blur SpringBoard Home Screen and cache it as fallback
    UIImage *blurredBg = nil;
    if (frontID.length > 0) {
        UIImage *blurSrc = frontThumb ? frontThumb : (liveScreen ? S6OrientedDownscaleImage(liveScreen, orient, 1.0f) : nil);
        if (blurSrc) {
            blurredBg = S6BlurredImageFromImage(blurSrc, svSize);
        }
        if (!blurredBg) {
            blurredBg = self.cachedHomeBlur;
        }
    } else {
        blurredBg = S6BlurredSpringBoardBackdrop();
        if (blurredBg) {
            self.cachedHomeBlur = blurredBg;
        }
    }

    [self ensureOverlayWindow];
    [self invalidateBarAutoHideTimer];
    self.homeBarPill.alpha = 0.0f;
    self.homeBarPill.transform = CGAffineTransformIdentity;
    self.homeBarWindow.hidden = YES;

    S6SwitcherView *sv = [[S6SwitcherView alloc] initWithFrame:CGRectMake(0.0f, 0.0f, svSize.width, svSize.height)
                                                     bundleIDs:ids
                                                 frontBundleID:frontID
                                               blurredBackdrop:blurredBg];
    sv.center = CGPointMake(sb.size.width * 0.5f, sb.size.height * 0.5f);
    if (orient == UIInterfaceOrientationLandscapeRight) {
        sv.transform = CGAffineTransformMakeRotation((CGFloat)M_PI_2);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        sv.transform = CGAffineTransformMakeRotation(-(CGFloat)M_PI_2);
    } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
        sv.transform = CGAffineTransformMakeRotation((CGFloat)M_PI);
    }
    __weak S6Manager *weakSelf = self;
    sv.onDidDismiss = ^{
        S6Manager *ss = weakSelf;
        if (!ss) return;
        S6PostDarwin(kS6NotifyRestoreApp);
        [ss.switcherView removeFromSuperview];
        ss.switcherView = nil;
        [ss clearDragViews];
        if (ss.overlayWindow) {
            ss.overlayWindow.hidden = YES;
            ss.overlayWindow = nil;
        }
        [ss refreshHomeBarAppearance];
    };

    self.switcherView = sv;
    if (liveCard && liveCard.superview == self.overlayWindow) {
        [self.overlayWindow insertSubview:sv belowSubview:liveCard];
    } else {
        [self.overlayWindow addSubview:sv];
    }
    [sv presentAnimated:animated fromScaleCard:liveCard];
    // Once opaque Switcher covers the screen, tell foreground app to silently restore its window transform!
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        S6PostDarwin(kS6NotifyRestoreApp);
    });
}

- (void)dismissSwitcherToHome:(BOOL)goHome animated:(BOOL)animated {
    if (!self.switcherView) return;
    [self.switcherView dismissToHome:goHome animated:animated completion:nil];
}

@end

// ============================================================================
// Safe iOS 6 SpringBoard Hooks (Zero Safe Mode, Replaces Double-Tap Switcher)
// ============================================================================
%group SpringBoardGroup

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    [[S6Manager sharedManager] registerDarwinObserversIfNeeded];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[S6Manager sharedManager] installHomeBarIfNeeded];
    });
}

- (void)handleMenuDoubleTap {
    if (!S6IsDeviceLocked()) {
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] toggleSwitcherFromHomeButton];
        return;
    }
    %orig;
}

%end

%hook SBUIController

- (BOOL)clickedMenuButton {
    if (!gBypassMenuHook && [[S6Manager sharedManager] isSwitcherOpen]) {
        [[S6Manager sharedManager] dismissSwitcherToHome:YES animated:YES];
        return YES;
    }
    if (!gBypassMenuHook && !S6IsAssistiveTouchEnabled()) {
        [[S6Manager sharedManager] captureCurrentAppSnapshotIfNeeded];
    }
    BOOL res = %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[S6Manager sharedManager] refreshHomeBarAppearance];
    });
    return res;
}

- (BOOL)_toggleSwitcher {
    if (!S6IsDeviceLocked()) {
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] toggleSwitcherFromHomeButton];
        return YES;
    }
    return %orig;
}

- (void)activateSwitcher {
    if (!S6IsDeviceLocked()) {
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] openSwitcherFromHomeButton];
        return;
    }
    %orig;
}

- (void)activateApplicationAnimated:(id)app {
    if (!gSwitcherLaunchingApp) {
        [[S6Manager sharedManager] captureCurrentAppSnapshotIfNeeded];
        if ([[S6Manager sharedManager] isSwitcherOpen]) {
            [[S6Manager sharedManager] dismissSwitcherToHome:NO animated:NO];
        }
    }
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] refreshHomeBarAppearance];
    });
}

- (void)finishedUnscattering {
    %orig;
    [[S6Manager sharedManager] installHomeBarIfNeeded];
    [[S6Manager sharedManager] hideHomeBarForLock:NO];
}

%end

%hook SBAwayController

- (void)lock {
    [[S6Manager sharedManager] hideHomeBarForLock:YES];
    %orig;
}

- (void)unlockWithSound:(BOOL)sound {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] hideHomeBarForLock:NO];
    });
}

- (void)_unlockWithSound:(BOOL)sound isAutoUnlock:(BOOL)autoUnlock unlockType:(int)unlockType {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] hideHomeBarForLock:NO];
    });
}

- (void)_finishedUnlockAttemptWithStatus:(BOOL)status {
    %orig;
    if (status) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[S6Manager sharedManager] installHomeBarIfNeeded];
            [[S6Manager sharedManager] hideHomeBarForLock:NO];
        });
    }
}

%end

%end

// ============================================================================
// In-App Bottom-Edge Home Bar Gesture Engine (Works in EVERY Foreground App!)
// Captures bottom-edge swipe up / hold / swipe left-right via UIApplication
// sendEvent:, animates live app window at 60 FPS, and signals SpringBoard
// via sandbox-safe Darwin notifications (zero dead tap zone for tab bars!).
// ============================================================================
static void S6PostCaptureForOrientation(UIInterfaceOrientation orient) {
    if (orient == UIInterfaceOrientationLandscapeRight) {
        S6PostDarwin(kS6NotifyCaptureSnapLandR);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        S6PostDarwin(kS6NotifyCaptureSnapLandL);
    } else {
        S6PostDarwin(kS6NotifyCaptureSnap);
    }
}

static void S6PostShowBarForOrientation(UIInterfaceOrientation orient) {
    if (orient == UIInterfaceOrientationLandscapeRight) {
        S6PostDarwin(kS6NotifyShowBarLandR);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        S6PostDarwin(kS6NotifyShowBarLandL);
    } else {
        S6PostDarwin(kS6NotifyShowBar);
    }
}

static void S6PostOpenSwitcherForOrientation(UIInterfaceOrientation orient) {
    if (orient == UIInterfaceOrientationLandscapeRight) {
        S6PostDarwin(kS6NotifyOpenSwitcherLandR);
    } else if (orient == UIInterfaceOrientationLandscapeLeft) {
        S6PostDarwin(kS6NotifyOpenSwitcherLandL);
    } else {
        S6PostDarwin(kS6NotifyOpenSwitcher);
    }
}

@interface S6AppGestureController : NSObject
@property (nonatomic, assign) BOOL tracking;
@property (nonatomic, assign) BOOL committed;
@property (nonatomic, assign) BOOL holdFired;
@property (nonatomic, assign) S6DragMode dragMode;
@property (nonatomic, assign) UIInterfaceOrientation dragOrientation;
@property (nonatomic, assign) CGPoint startPoint;
@property (nonatomic, assign) CGPoint lastPoint;
@property (nonatomic, assign) NSTimeInterval startTimestamp;
@property (nonatomic, assign) NSTimeInterval lastTimestamp;
@property (nonatomic, assign) CGFloat velX;
@property (nonatomic, assign) CGFloat velY;
@property (nonatomic, assign) CGFloat peakVelY;
@property (nonatomic, assign) CGFloat shrinkStartDy;
@property (nonatomic, strong) UITouch *trackedTouch;
@property (nonatomic, strong) NSTimer *holdTimer;
@property (nonatomic, weak) UIWindow *transformedWindow;
@property (nonatomic, assign) BOOL hasSavedWindowState;
@property (nonatomic, assign) CGAffineTransform savedTransform;
@property (nonatomic, assign) BOOL savedClips;
@property (nonatomic, assign) CGFloat savedCornerRadius;
@property (nonatomic, assign) BOOL savedRasterize;
@property (nonatomic, assign) CGFloat savedRasterScale;
@property (nonatomic, assign) NSUInteger gestureToken;
+ (S6AppGestureController *)shared;
- (BOOL)handleEvent:(UIEvent *)event;
- (void)restoreWindowAnimated:(BOOL)animated;
@end

static S6AppGestureController *gAppGestureCtrl = nil;

static BOOL S6LayerContainsOpenGL(CALayer *layer, int depth) {
    if (!layer || depth > 8) return NO;
    Class glCls = NSClassFromString(@"CAEAGLLayer");
    if (glCls && [layer isKindOfClass:glCls]) return YES;
    NSArray *subs = layer.sublayers;
    for (CALayer *sub in subs) {
        if (S6LayerContainsOpenGL(sub, depth + 1)) return YES;
    }
    return NO;
}

static BOOL S6WriteCleanAppSnapshot(UIInterfaceOrientation orient, BOOL asyncDiskWrite) {
    UIWindow *kw = [UIApplication sharedApplication].keyWindow;
    if (!kw || kw.bounds.size.width < 100.0f || kw.bounds.size.height < 100.0f) return NO;
    if (S6LayerContainsOpenGL(kw.layer, 0)) return NO;

    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (!bid || bid.length == 0) return NO;

    BOOL isLand = UIInterfaceOrientationIsLandscape(orient);
    CGSize outSize = isLand ? CGSizeMake(270.0f, 180.0f) : CGSizeMake(204.0f, 306.0f);
    CGSize winSize = kw.bounds.size;

    // Temporarily ensure identity transform during clean capture
    CGAffineTransform savedT = kw.transform;
    BOOL savedRaster = kw.layer.shouldRasterize;
    BOOL needsReset = !CGAffineTransformIsIdentity(savedT);
    if (needsReset) {
        kw.layer.shouldRasterize = NO;
        kw.transform = CGAffineTransformIdentity;
    }

    // Render at full native Retina @2x (408x612 / 540x360) for razor-sharp text & icons inside cards!
    UIGraphicsBeginImageContextWithOptions(outSize, YES, [UIScreen mainScreen].scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        [[UIColor blackColor] setFill];
        UIRectFill(CGRectMake(0.0f, 0.0f, outSize.width, outSize.height));

        if (orient == UIInterfaceOrientationLandscapeRight) {
            CGContextTranslateCTM(ctx, outSize.width * 0.5f, outSize.height * 0.5f);
            CGContextRotateCTM(ctx, -(CGFloat)M_PI_2);
            CGContextTranslateCTM(ctx, -outSize.height * 0.5f, -outSize.width * 0.5f);
            CGContextScaleCTM(ctx, outSize.height / winSize.width, outSize.width / winSize.height);
        } else if (orient == UIInterfaceOrientationLandscapeLeft) {
            CGContextTranslateCTM(ctx, outSize.width * 0.5f, outSize.height * 0.5f);
            CGContextRotateCTM(ctx, (CGFloat)M_PI_2);
            CGContextTranslateCTM(ctx, -outSize.height * 0.5f, -outSize.width * 0.5f);
            CGContextScaleCTM(ctx, outSize.height / winSize.width, outSize.width / winSize.height);
        } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
            CGContextTranslateCTM(ctx, outSize.width * 0.5f, outSize.height * 0.5f);
            CGContextRotateCTM(ctx, (CGFloat)M_PI);
            CGContextTranslateCTM(ctx, -outSize.width * 0.5f, -outSize.height * 0.5f);
            CGContextScaleCTM(ctx, outSize.width / winSize.width, outSize.height / winSize.height);
        } else {
            CGContextScaleCTM(ctx, outSize.width / winSize.width, outSize.height / winSize.height);
        }
        [kw.layer renderInContext:ctx];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    if (needsReset) {
        kw.transform = savedT;
        kw.layer.shouldRasterize = savedRaster;
    }

    if (!img) return NO;
    NSString *fname = [NSString stringWithFormat:@"s6_snap_%@.jpg", bid];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fname];

    if (asyncDiskWrite) {
        // Offload JPEG encoding & disk write off main thread so quick flick-up has ZERO hitch!
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            NSData *jpg = UIImageJPEGRepresentation(img, 0.90f);
            if (jpg && jpg.length > 0) {
                [jpg writeToFile:path atomically:YES];
            }
        });
        return YES;
    }

    NSData *jpg = UIImageJPEGRepresentation(img, 0.90f);
    if (!jpg || jpg.length == 0) return NO;
    return [jpg writeToFile:path atomically:YES];
}

static void S6AppRequestSnapDarwinCallback(CFNotificationCenterRef center,
                                           void *observer,
                                           CFStringRef name,
                                           const void *object,
                                           CFDictionaryRef userInfo) {
    void (^work)(void) = ^{
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
        UIInterfaceOrientation orient = [UIApplication sharedApplication].statusBarOrientation;
        if (S6WriteCleanAppSnapshot(orient, NO)) {
            S6PostDarwin(kS6NotifyAppSnapReady);
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

static void S6AppRestoreDarwinCallback(CFNotificationCenterRef center,
                                       void *observer,
                                       CFStringRef name,
                                       const void *object,
                                       CFDictionaryRef userInfo) {
    void (^work)(void) = ^{
        if (gAppGestureCtrl) {
            [gAppGestureCtrl restoreWindowAnimated:NO];
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

@implementation S6AppGestureController

+ (S6AppGestureController *)shared {
    if (!gAppGestureCtrl) {
        gAppGestureCtrl = [[S6AppGestureController alloc] init];
        // Restore ONLY on DidEnterBackground (NOT WillResignActive, which fires on frame 0
        // of Go-Home animation and caused a 1-frame snap-back jerk!)
        [[NSNotificationCenter defaultCenter] addObserver:gAppGestureCtrl
                                                 selector:@selector(onAppDidEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)gAppGestureCtrl,
                                        S6AppRestoreDarwinCallback,
                                        kS6NotifyRestoreApp,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)gAppGestureCtrl,
                                        S6AppRequestSnapDarwinCallback,
                                        kS6NotifyRequestAppSnap,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return gAppGestureCtrl;
}

- (void)onAppDidEnterBackground {
    [self invalidateHoldTimer];
    self.tracking = NO;
    self.committed = NO;
    self.holdFired = NO;
    self.trackedTouch = nil;
    [self restoreWindowAnimated:NO];
}

- (void)invalidateHoldTimer {
    if (self.holdTimer) {
        [self.holdTimer invalidate];
        self.holdTimer = nil;
    }
}

- (void)beginWindowTransformIfPossible {
    if (self.hasSavedWindowState) return;
    UIWindow *kw = [UIApplication sharedApplication].keyWindow;
    if (!kw || kw.windowLevel >= UIWindowLevelStatusBar) return;
    if (!CGAffineTransformIsIdentity(kw.transform)) return;

    self.transformedWindow = kw;
    self.savedTransform = kw.transform;
    self.savedClips = kw.clipsToBounds;
    self.savedCornerRadius = kw.layer.cornerRadius;
    self.savedRasterize = kw.layer.shouldRasterize;
    self.savedRasterScale = kw.layer.rasterizationScale;
    self.hasSavedWindowState = YES;

    // Bake window ONCE into a GPU texture with fixed rounded corners -> locked 60 FPS drag on SGX543!
    kw.clipsToBounds = YES;
    kw.layer.cornerRadius = 18.0f;
    kw.layer.rasterizationScale = 1.25f;
    kw.layer.shouldRasterize = YES;
}

- (void)restoreWindowAnimated:(BOOL)animated {
    if (!self.hasSavedWindowState) return;
    UIWindow *kw = self.transformedWindow;
    CGAffineTransform origT = self.savedTransform;
    BOOL origClips = self.savedClips;
    CGFloat origRadius = self.savedCornerRadius;
    BOOL origRaster = self.savedRasterize;
    CGFloat origRasterScale = self.savedRasterScale;

    self.hasSavedWindowState = NO;
    self.transformedWindow = nil;
    if (!kw) return;

    if (!animated) {
        kw.layer.shouldRasterize = origRaster;
        kw.layer.rasterizationScale = origRasterScale;
        kw.transform = origT;
        kw.layer.cornerRadius = origRadius;
        kw.clipsToBounds = origClips;
        return;
    }

    S6FluidAnimate(0.22, ^{
        kw.transform = origT;
    }, ^(BOOL finished) {
        kw.layer.shouldRasterize = origRaster;
        kw.layer.rasterizationScale = origRasterScale;
        kw.layer.cornerRadius = origRadius;
        kw.clipsToBounds = origClips;
    });
}

- (void)scheduleSilentRestore {
    NSUInteger tok = self.gestureToken;
    __weak S6AppGestureController *weakSelf = self;
    // Wait 0.48s so iOS 6's ~0.35s exit-to-Home zoom finishes cleanly BEFORE restoring window!
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.48 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        S6AppGestureController *ss = weakSelf;
        if (ss && ss.gestureToken == tok) {
            [ss restoreWindowAnimated:NO];
        }
    });
}

- (void)cancelAppTouch:(UITouch *)touch event:(UIEvent *)event {
    if (!touch) return;
    NSArray *grs = [NSArray arrayWithArray:touch.gestureRecognizers];
    for (UIGestureRecognizer *gr in grs) {
        if (gr.enabled) {
            gr.enabled = NO;
            gr.enabled = YES;
        }
    }
    UIView *v = touch.view;
    while (v) {
        if ([v isKindOfClass:[UIControl class]]) {
            [(UIControl *)v cancelTrackingWithEvent:event];
            break;
        }
        v = v.superview;
    }
}

- (void)onHoldTimerFired {
    [self invalidateHoldTimer];
    if (!self.tracking || !self.committed || self.holdFired || self.dragMode != S6DragModeVertical) return;
    self.holdFired = YES;
    S6PostOpenSwitcherForOrientation(self.dragOrientation);
    [self scheduleSilentRestore];
}

// Converts a UITouch back to IMMUTABLE physical screen coordinates even while
// touch.window.transform is actively scaled & translated (eliminates jitter loop!)
static CGPoint S6PhysicalScreenPointForTouch(UITouch *t) {
    if (!t) return CGPointZero;
    UIWindow *tw = t.window;
    if (!tw) return [t locationInView:nil];
    CGPoint rawLocal = [t locationInView:tw];
    if (CGAffineTransformIsIdentity(tw.transform)) {
        return rawLocal;
    }
    CGPoint c = tw.center;
    CGPoint ap = tw.layer.anchorPoint;
    CGPoint anchor = CGPointMake(tw.bounds.size.width * ap.x, tw.bounds.size.height * ap.y);
    CGPoint rel = CGPointMake(rawLocal.x - anchor.x, rawLocal.y - anchor.y);
    CGPoint screenRel = CGPointApplyAffineTransform(rel, tw.transform);
    return CGPointMake(c.x + screenRel.x, c.y + screenRel.y);
}

// Returns YES if event should be swallowed (NOT forwarded to app)
- (BOOL)handleEvent:(UIEvent *)event {
    if (!event || event.type != UIEventTypeTouches) return NO;
    NSSet *touches = [event allTouches];
    if (!touches || touches.count == 0) return NO;

    // If not tracking yet, check for single-finger touch starting on VISUAL bottom Home Bar edge
    // (automatically adapts to Portrait, LandscapeRight, LandscapeLeft & PortraitUpsideDown!)
    if (!self.tracking) {
        if (touches.count != 1) return NO;
        UITouch *t = [touches anyObject];
        if (!t || t.phase != UITouchPhaseBegan) return NO;

        UIWindow *tw = t.window;
        if (!tw || tw.windowLevel >= UIWindowLevelStatusBar) return NO;
        CGSize screenSize = [UIScreen mainScreen].bounds.size;
        if (screenSize.height < 200.0f || screenSize.width < 200.0f) return NO;

        UIInterfaceOrientation orient = [UIApplication sharedApplication].statusBarOrientation;
        CGPoint rawLoc = S6PhysicalScreenPointForTouch(t);
        CGSize visSize = CGSizeZero;
        CGPoint visLoc = S6VisualPointFromPortraitPoint(rawLoc, screenSize, orient, &visSize);

        CGFloat edgeBand = UIInterfaceOrientationIsLandscape(orient) ? 28.0f : 26.0f;
        CGFloat sideMargin = UIInterfaceOrientationIsLandscape(orient) ? 32.0f : 24.0f;
        if (visLoc.y < visSize.height - edgeBand) return NO;
        if (visLoc.x < sideMargin || visLoc.x > visSize.width - sideMargin) return NO;

        if (self.hasSavedWindowState) {
            [self restoreWindowAnimated:NO];
        }

        self.gestureToken = self.gestureToken + 1;
        self.tracking = YES;
        self.committed = NO;
        self.holdFired = NO;
        self.dragMode = S6DragModeUndecided;
        self.dragOrientation = orient;
        self.trackedTouch = t;
        self.startPoint = visLoc;
        self.lastPoint = visLoc;
        self.startTimestamp = t.timestamp;
        self.lastTimestamp = t.timestamp;
        self.velX = 0.0f;
        self.velY = 0.0f;
        self.peakVelY = 0.0f;
        self.shrinkStartDy = 0.0f;
        // Let Began reach app so normal taps near bottom still work with 0ms overhead!
        return NO;
    }

    UITouch *t = self.trackedTouch;
    if (!t || ![touches containsObject:t]) {
        return self.committed;
    }

    CGSize screenSize = [UIScreen mainScreen].bounds.size;
    CGPoint rawLoc = S6PhysicalScreenPointForTouch(t);
    CGSize visSize = CGSizeZero;
    CGPoint visLoc = S6VisualPointFromPortraitPoint(rawLoc, screenSize, self.dragOrientation, &visSize);

    CGFloat dx = visLoc.x - self.startPoint.x;
    CGFloat dy = self.startPoint.y - visLoc.y; // positive = dragging visual UP
    CGFloat stepDx = visLoc.x - self.lastPoint.x;
    CGFloat stepDy = self.lastPoint.y - visLoc.y;
    NSTimeInterval dt = t.timestamp - self.lastTimestamp;
    // Only update instantaneous velocity on actual finger movement (never let stationary Ended zero out velY!)
    if (t.phase == UITouchPhaseMoved && dt > 0.001) {
        if (fabsf((float)stepDx) > 0.25f || fabsf((float)stepDy) > 0.25f) {
            CGFloat instVx = (CGFloat)(stepDx / dt);
            CGFloat instVy = (CGFloat)(stepDy / dt); // positive = visual UP
            self.velX = self.velX * 0.35f + instVx * 0.65f;
            self.velY = self.velY * 0.35f + instVy * 0.65f;
            if (self.velY > self.peakVelY) self.peakVelY = self.velY;
            self.lastPoint = visLoc;
            self.lastTimestamp = t.timestamp;
        }
    }

    if (t.phase == UITouchPhaseMoved) {
        if (!self.committed) {
            CGFloat absX = fabsf((float)dx);
            if (dy >= 14.0f || (absX >= 20.0f && absX > fabsf((float)dy) * 1.25f)) {
                self.committed = YES;
                self.dragMode = (dy >= 14.0f && dy >= absX * 0.85f) ? S6DragModeVertical : S6DragModeHorizontal;
                // Capture clean UIWindow snapshot synchronously BEFORE any transform (offload JPEG encoding to bg!)
                if (!S6WriteCleanAppSnapshot(self.dragOrientation, YES)) {
                    S6PostCaptureForOrientation(self.dragOrientation);
                }
                S6PostShowBarForOrientation(self.dragOrientation);
                [self cancelAppTouch:t event:event];
                if (self.dragMode == S6DragModeHorizontal) {
                    [self beginWindowTransformIfPossible];
                }
            } else {
                return NO;
            }
        }

        if (self.holdFired) return YES;

        BOOL isLand = UIInterfaceOrientationIsLandscape(self.dragOrientation);
        if (self.dragMode == S6DragModeVertical) {
            // Fast flick-up to Go Home skips window shrinking completely (goes straight to native Home exit!).
            // Deliberate drag toward App Switcher smoothly activates window shrinking seamlessly from scale 1.0.
            if (!self.hasSavedWindowState) {
                CGFloat slowShrinkDy = isLand ? 30.0f : 38.0f;
                CGFloat highShrinkDy = isLand ? 72.0f : 105.0f;
                CGFloat slowVelLimit = isLand ? 240.0f : 260.0f;
                if ((dy >= slowShrinkDy && fabsf((float)self.velY) < slowVelLimit) || dy >= highShrinkDy) {
                    self.shrinkStartDy = dy;
                    [self beginWindowTransformIfPossible];
                }
            }

            UIWindow *kw = self.transformedWindow;
            if (kw) {
                CGFloat relDy = MAX(0.0f, dy - self.shrinkStartDy);
                CGFloat maxSpan = isLand ? 120.0f : 180.0f;
                CGFloat prog = MIN(1.0f, relDy / maxSpan);
                CGFloat sc = 1.0f - prog * 0.38f;
                CGPoint pDelta = S6PortraitDeltaFromVisualDelta(dx * 0.35f, -relDy * 0.42f, self.dragOrientation);
                // Pure GPU transform on rasterized texture using immutable screen deltas -> silky 60 FPS!
                kw.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeScale(sc, sc),
                    CGAffineTransformMakeTranslation(pDelta.x, pDelta.y));
            }
            // Dragged past half the screen -> immediately open App Switcher (no pause/hold needed!)
            [self invalidateHoldTimer];
            if (visLoc.y <= visSize.height * 0.50f) {
                self.holdFired = YES;
                S6PostDarwin(kS6NotifyHideBar);
                S6PostOpenSwitcherForOrientation(self.dragOrientation);
                [self scheduleSilentRestore];
            }
        } else if (self.dragMode == S6DragModeHorizontal) {
            [self invalidateHoldTimer];
            UIWindow *kw = self.transformedWindow;
            if (kw) {
                CGFloat prog = MIN(1.0f, fabsf((float)dx) / 260.0f);
                CGFloat sc = 1.0f - prog * 0.08f;
                CGPoint pDelta = S6PortraitDeltaFromVisualDelta(dx * 0.55f, 0.0f, self.dragOrientation);
                kw.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeScale(sc, sc),
                    CGAffineTransformMakeTranslation(pDelta.x, pDelta.y));
            }
        }
        return YES;
    }

    if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) {
        [self invalidateHoldTimer];
        BOOL wasCommitted = self.committed;
        BOOL wasHoldFired = self.holdFired;
        S6DragMode mode = self.dragMode;
        UIInterfaceOrientation orient = self.dragOrientation;
        CGFloat finalVx = self.velX;
        CGFloat finalVy = self.velY;
        CGFloat peakVy = self.peakVelY;
        NSTimeInterval totalDt = MAX(0.01, t.timestamp - self.startTimestamp);
        CGFloat avgVy = (CGFloat)(dy / totalDt);

        self.tracking = NO;
        self.committed = NO;
        self.holdFired = NO;
        self.trackedTouch = nil;
        self.dragMode = S6DragModeUndecided;

        if (!wasCommitted) {
            // Catch ultra-fast flick up that jumped straight from Began -> Ended!
            if (t.phase == UITouchPhaseEnded && dy >= 26.0f && dy > fabsf((float)dx) * 1.10f && avgVy >= 190.0f) {
                if (!S6WriteCleanAppSnapshot(orient, YES)) {
                    S6PostCaptureForOrientation(orient);
                }
                [self cancelAppTouch:t event:event];
                S6PostDarwin(kS6NotifyGoHome);
                return YES;
            }
            return NO; // Normal tap -> let app handle it
        }
        S6PostDarwin(kS6NotifyHideBar);
        if (wasHoldFired) {
            [self restoreWindowAnimated:NO];
            return YES;
        }
        if (t.phase == UITouchPhaseCancelled) {
            [self restoreWindowAnimated:YES];
            return YES;
        }

        BOOL isLand = UIInterfaceOrientationIsLandscape(orient);
        if (mode == S6DragModeHorizontal) {
            if (dx >= 48.0f || finalVx >= 300.0f) {
                S6PostDarwin(kS6NotifySwitchPrev);
                [self scheduleSilentRestore];
            } else if (dx <= -48.0f || finalVx <= -300.0f) {
                S6PostDarwin(kS6NotifySwitchNext);
                [self scheduleSilentRestore];
            } else {
                [self restoreWindowAnimated:YES];
            }
        } else {
            // Past half screen -> open App Switcher; below half screen -> Go Home (or bounce back if tiny nudge)
            if (visLoc.y <= visSize.height * 0.50f) {
                S6PostOpenSwitcherForOrientation(orient);
                [self scheduleSilentRestore];
            } else {
                CGFloat homeDist = isLand ? 38.0f : 46.0f;
                BOOL fastFlickUp = (dy >= 24.0f) && (finalVy > 180.0f || peakVy > 260.0f || avgVy > 220.0f);
                BOOL pulledHigh = (dy >= homeDist && finalVy >= -120.0f);
                if (fastFlickUp || pulledHigh) {
                    S6PostDarwin(kS6NotifyGoHome);
                    [self scheduleSilentRestore];
                } else {
                    [self restoreWindowAnimated:YES];
                }
            }
        }
        return YES;
    }

    return self.committed;
}

@end

%group AppGestureGroup

%hook UIApplication

- (void)sendEvent:(UIEvent *)event {
    if ([[S6AppGestureController shared] handleEvent:event]) {
        return;
    }
    %orig;
}

%end

%end

// ============================================================================
// Process-Safe Constructor (SpringBoard vs Foreground UIKit Apps)
// ============================================================================
%ctor {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (!bid || bid.length == 0) return;
    if ([bid isEqualToString:@"com.apple.springboard"]) {
        %init(SpringBoardGroup);
    } else {
        %init(AppGestureGroup);
        // Initialize Darwin snap/restore observers right after app finishes booting!
        dispatch_async(dispatch_get_main_queue(), ^{
            [S6AppGestureController shared];
        });
    }
}
