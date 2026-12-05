#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Accelerate/Accelerate.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <signal.h>

// ============================================================================
// Switcher6 v1.0.0 — iPhone X Home Bar Gestures + Liquid Glass Card Switcher
// Built for iPhone 4S (iOS 6, armv7, 512MB RAM, PowerVR SGX543):
// - Translucent white floating Home Bar at bottom edge (fits under LiquidGlassDock6)
// - Swipe up fast from Home Bar -> interactive card shrink & close to Home
// - Swipe up & pause (or double-click Home) -> Liquid Glass Card App Switcher
// - Swipe left/right on Home Bar -> quick switch between recent apps
// - Swipe card up -> kill app; Clear All glass pill -> close all apps cleanly
// ============================================================================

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

static void S6ActivateApplication(SBApplication *app) {
    if (!app) return;
    Class uiCls = NSClassFromString(@"SBUIController");
    if (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) {
        SBUIController *uic = [uiCls sharedInstance];
        if (uic && [uic respondsToSelector:@selector(activateApplicationAnimated:)]) {
            gSwitcherLaunchingApp = YES;
            [uic activateApplicationAnimated:app];
            gSwitcherLaunchingApp = NO;
        }
    }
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

static UIImage *S6DownscaleImage(UIImage *img, CGSize targetPts, CGFloat scale) {
    if (!img) return nil;
    UIGraphicsBeginImageContextWithOptions(targetPts, YES, scale);
    [img drawInRect:CGRectMake(0.0f, 0.0f, targetPts.width, targetPts.height)];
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

static UIImage *S6LoadDiskSnapshotForBundleID(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return nil;
    SBApplication *app = S6ApplicationForBundleID(bundleID);
    NSFileManager *fm = [NSFileManager defaultManager];

    NSMutableArray *searchDirs = [NSMutableArray array];
    if (app && [app respondsToSelector:@selector(sandboxPath)]) {
        NSString *sbPath = [app sandboxPath];
        if (sbPath.length > 0) {
            [searchDirs addObject:[sbPath stringByAppendingPathComponent:
                [NSString stringWithFormat:@"Library/Caches/Snapshots/%@", bundleID]]];
        }
    }
    [searchDirs addObject:[NSString stringWithFormat:@"/var/mobile/Library/Caches/Snapshots/%@", bundleID]];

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
                    return S6DownscaleImage(diskImg, CGSizeMake(204.0f, 306.0f), 1.5f);
                }
            }
        }
        // Fallback: any PNG inside that snapshot directory
        NSArray *contents = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *entry in contents) {
            if ([[entry lowercaseString] hasSuffix:@".png"]) {
                UIImage *diskImg = [UIImage imageWithContentsOfFile:[dir stringByAppendingPathComponent:entry]];
                if (diskImg) {
                    return S6DownscaleImage(diskImg, CGSizeMake(204.0f, 306.0f), 1.5f);
                }
            }
        }
    }

    if (app && [app respondsToSelector:@selector(defaultImage:)]) {
        BOOL isDef = NO;
        UIImage *defImg = [app defaultImage:&isDef];
        if (defImg) {
            return S6DownscaleImage(defImg, CGSizeMake(204.0f, 306.0f), 1.5f);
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

static UIImage *S6BlurredImageFromImage(UIImage *sourceImg, CGSize screenSize) {
    if (!sourceImg) return nil;
    size_t width = 64;
    size_t height = (size_t)MAX(64.0f, floorf((float)(64.0f * (screenSize.height / MAX(1.0f, screenSize.width)))));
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
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!ctx) {
        CGColorSpaceRelease(cs);
        free(inBuf);
        free(outBuf);
        return nil;
    }

    CGContextDrawImage(ctx, CGRectMake(0.0f, 0.0f, (CGFloat)width, (CGFloat)height), sourceImg.CGImage);
    CGContextRelease(ctx);

    vImage_Buffer src = { inBuf, height, width, bytesPerRow };
    vImage_Buffer dst = { outBuf, height, width, bytesPerRow };
    uint32_t kernel = 11;
    vImageBoxConvolve_ARGB8888(&src, &dst, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);
    vImageBoxConvolve_ARGB8888(&dst, &src, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);

    CGContextRef outCtx = CGBitmapContextCreate(inBuf, width, height, 8, bytesPerRow, cs,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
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
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!ctx) {
        CGColorSpaceRelease(cs);
        free(inBuf);
        free(outBuf);
        return nil;
    }

    CGContextTranslateCTM(ctx, 0.0f, (CGFloat)height);
    CGContextScaleCTM(ctx, (CGFloat)width / srcSize.width, -((CGFloat)height / srcSize.height));
    [sourceView.layer renderInContext:ctx];
    CGContextRelease(ctx);

    vImage_Buffer src = { inBuf, height, width, bytesPerRow };
    vImage_Buffer dst = { outBuf, height, width, bytesPerRow };
    uint32_t kernel = 11;
    vImageBoxConvolve_ARGB8888(&src, &dst, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);
    vImageBoxConvolve_ARGB8888(&dst, &src, NULL, 0, 0, kernel, kernel, NULL, kvImageEdgeExtend);

    CGContextRef outCtx = CGBitmapContextCreate(inBuf, width, height, 8, bytesPerRow, cs,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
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
@property (nonatomic, strong) UIImageView *previewImageView;
@property (nonatomic, strong) UIView *placeholderContainer;
@property (nonatomic, strong) CAGradientLayer *glassRimGradient;
@property (nonatomic, strong) CALayer *innerRimLayer;
@property (nonatomic, strong) UITapGestureRecognizer *tapGesture;
@property (nonatomic, strong) UIPanGestureRecognizer *killPanGesture;
@property (nonatomic, assign) BOOL isBeingKilled;
- (id)initWithFrame:(CGRect)frame bundleID:(NSString *)bundleID snapshot:(UIImage *)snapshot;
@end

@implementation S6CardView

- (id)initWithFrame:(CGRect)frame bundleID:(NSString *)bundleID snapshot:(UIImage *)snapshot {
    self = [super initWithFrame:frame];
    if (self) {
        self.bundleID = bundleID;
        self.backgroundColor = [UIColor clearColor];

        CGFloat w = frame.size.width;
        CGFloat h = frame.size.height;
        CGFloat headerH = 32.0f;
        CGFloat cardH = h - headerH;
        CGFloat radius = 22.0f;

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

        // Card container with precomputed shadowPath (zero SGX543 offscreen lag!)
        self.cardFrameView = [[UIView alloc] initWithFrame:CGRectMake(0.0f, headerH, w, cardH)];
        self.cardFrameView.backgroundColor = [UIColor clearColor];
        self.cardFrameView.layer.shadowColor = [UIColor blackColor].CGColor;
        self.cardFrameView.layer.shadowOpacity = 0.42f;
        self.cardFrameView.layer.shadowRadius = 12.0f;
        self.cardFrameView.layer.shadowOffset = CGSizeMake(0.0f, 6.0f);
        self.cardFrameView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.cardFrameView.bounds cornerRadius:radius].CGPath;
        [self addSubview:self.cardFrameView];

        UIView *clipBox = [[UIView alloc] initWithFrame:self.cardFrameView.bounds];
        clipBox.backgroundColor = [UIColor colorWithRed:0.12f green:0.14f blue:0.18f alpha:0.86f];
        clipBox.layer.cornerRadius = radius;
        clipBox.clipsToBounds = YES;
        [self.cardFrameView addSubview:clipBox];

        if (snapshot) {
            self.previewImageView = [[UIImageView alloc] initWithFrame:clipBox.bounds];
            self.previewImageView.image = snapshot;
            self.previewImageView.contentMode = UIViewContentModeScaleAspectFill;
            self.previewImageView.clipsToBounds = YES;
            [clipBox addSubview:self.previewImageView];
        } else {
            // Frosted Liquid Glass placeholder if app has no saved snapshot yet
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

        // Liquid Glass outer & inner rim highlights (matching LiquidGlassDock6/Folders6!)
        self.glassRimGradient = [CAGradientLayer layer];
        self.glassRimGradient.frame = self.cardFrameView.bounds;
        self.glassRimGradient.cornerRadius = radius;
        self.glassRimGradient.backgroundColor = [UIColor clearColor].CGColor;
        self.glassRimGradient.borderColor = [UIColor colorWithWhite:1.0f alpha:0.50f].CGColor;
        self.glassRimGradient.borderWidth = 1.0f;
        [self.cardFrameView.layer addSublayer:self.glassRimGradient];

        self.innerRimLayer = [CALayer layer];
        self.innerRimLayer.frame = CGRectInset(self.cardFrameView.bounds, 1.0f, 1.0f);
        self.innerRimLayer.cornerRadius = radius - 1.0f;
        self.innerRimLayer.backgroundColor = [UIColor clearColor].CGColor;
        self.innerRimLayer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.18f].CGColor;
        self.innerRimLayer.borderWidth = 1.0f;
        [self.cardFrameView.layer addSublayer:self.innerRimLayer];

        // Rasterize card into a single GPU texture for locked 60 FPS scrolling!
        self.layer.shouldRasterize = YES;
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
        BOOL shouldKill = (pan.state == UIGestureRecognizerStateEnded) && (tr.y < -82.0f || vel.y < -420.0f);
        if (shouldKill) {
            self.isBeingKilled = YES;
            if (self.delegate && [self.delegate respondsToSelector:@selector(cardViewSwipedToKill:)]) {
                [self.delegate cardViewSwipedToKill:self];
            }
        } else {
            [UIView animateWithDuration:0.22
                                  delay:0.0
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{
                self.transform = CGAffineTransformIdentity;
                self.alpha = 1.0f;
                if (self.delegate && [self.delegate respondsToSelector:@selector(cardViewDidCancelKill:)]) {
                    [self.delegate cardViewDidCancelKill:self];
                }
            } completion:nil];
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

        // 1. Blurred Backdrop + Frosted Veil
        self.backdropImageView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.backdropImageView.contentMode = UIViewContentModeScaleAspectFill;
        self.backdropImageView.image = backdrop;
        [self addSubview:self.backdropImageView];

        self.backdropVeilView = [[UIView alloc] initWithFrame:self.bounds];
        self.backdropVeilView.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.36f];
        self.backdropVeilView.userInteractionEnabled = NO;
        [self addSubview:self.backdropVeilView];

        // 2. Card Geometry (exact 2:3 iPhone 4S aspect ratio)
        self.cardWidth = MIN(204.0f, floorf((float)(w * 0.64f)));
        CGFloat previewH = floorf((float)(self.cardWidth * (h / MAX(1.0f, w))));
        self.cardHeight = previewH + 32.0f;
        self.cardStep = self.cardWidth + 22.0f;
        self.sideInset = floorf((float)((w - self.cardWidth) * 0.5f));
        self.cardTopY = floorf((float)((h - self.cardHeight) * 0.5f)) - 14.0f;
        if (self.cardTopY < 32.0f) self.cardTopY = 32.0f;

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
        NSUInteger count = bundleIDs.count;
        for (NSInteger i = (NSInteger)count - 1; i >= 0; i--) {
            NSString *bid = [bundleIDs objectAtIndex:(NSUInteger)i];
            NSUInteger idx = self.cardViews.count;
            CGFloat x = self.sideInset + (CGFloat)idx * self.cardStep;
            UIImage *snap = S6SnapshotForBundleID(bid);
            S6CardView *card = [[S6CardView alloc] initWithFrame:CGRectMake(x, self.cardTopY, self.cardWidth, self.cardHeight)
                                                        bundleID:bid
                                                        snapshot:snap];
            card.delegate = self;
            [self.cardsScrollView.panGestureRecognizer requireGestureRecognizerToFail:card.killPanGesture];
            [self.cardsScrollView addSubview:card];
            [self.cardViews addObject:card];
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
        CGFloat btnW = 122.0f;
        CGFloat btnH = 34.0f;
        self.clearAllButton = [UIButton buttonWithType:UIButtonTypeCustom];
        self.clearAllButton.frame = CGRectMake(floorf((float)((w - btnW) * 0.5f)), h - 50.0f, btnW, btnH);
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
    for (S6CardView *card in self.cardViews) {
        if (card.isBeingKilled) continue;
        CGFloat dist = fabsf((float)(card.center.x - viewportMidX));
        CGFloat norm = MIN(1.0f, dist / MAX(1.0f, self.cardStep));
        CGFloat sc = 1.0f - norm * 0.08f;
        card.transform = CGAffineTransformMakeScale(sc, sc);
        card.alpha = 1.0f - norm * 0.18f;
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
    self.cardsScrollView.transform = CGAffineTransformMakeScale(1.08f, 1.08f);

    [UIView animateWithDuration:0.24
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.backdropImageView.alpha = 1.0f;
        self.backdropVeilView.alpha = 1.0f;
        self.clearAllButton.alpha = 1.0f;
        self.cardsScrollView.alpha = 1.0f;
        self.cardsScrollView.transform = CGAffineTransformIdentity;
        if (transitionCard) {
            transitionCard.alpha = 0.0f;
        }
    } completion:^(BOOL finished) {
        if (transitionCard) {
            [transitionCard removeFromSuperview];
        }
    }];
}

- (void)dismissToHome:(BOOL)goHome animated:(BOOL)animated completion:(void (^)(void))completion {
    if (self.isClosing) return;
    self.isClosing = YES;
    self.userInteractionEnabled = NO;

    BOOL needGoHome = (goHome || self.frontAppWasKilled) && (self.initialFrontBundleID.length > 0);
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

    [UIView animateWithDuration:0.20
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        self.backdropImageView.alpha = 0.0f;
        self.backdropVeilView.alpha = 0.0f;
        self.clearAllButton.alpha = 0.0f;
        self.cardsScrollView.alpha = 0.0f;
        self.cardsScrollView.transform = CGAffineTransformMakeScale(0.92f, 0.92f);
    } completion:^(BOOL finished) {
        finish();
    }];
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

    // Zoom selected card smoothly toward full screen
    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        card.transform = CGAffineTransformMakeScale(1.38f, 1.38f);
        card.alpha = 0.0f;
        self.backdropImageView.alpha = 0.0f;
        self.backdropVeilView.alpha = 0.0f;
        self.clearAllButton.alpha = 0.0f;
        for (S6CardView *other in self.cardViews) {
            if (other != card) other.alpha = 0.0f;
        }
    } completion:^(BOOL finished) {
        self.backdropImageView.image = nil;
        if (targetApp) {
            S6ActivateApplication(targetApp);
        }
        if (self.onDidDismiss) {
            void (^cb)(void) = self.onDidDismiss;
            self.onDidDismiss = nil;
            cb();
        }
    }];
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

    // Reflow remaining cards smoothly
    [UIView animateWithDuration:0.24
                          delay:0.04
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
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
    } completion:^(BOOL finished) {
        if (self.cardViews.count == 0 && !self.isClosing) {
            self.emptyLabel.hidden = NO;
            self.clearAllButton.hidden = YES;
            __weak S6SwitcherView *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                S6SwitcherView *ss = weakSelf;
                if (ss && !ss.isClosing) {
                    [ss dismissToHome:YES animated:YES completion:nil];
                }
            });
        }
    }];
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

    if (self.initialFrontBundleID.length > 0) {
        S6GoToHomeScreen();
    }

    __weak S6SwitcherView *weakSelf = self;
    [UIView animateWithDuration:0.22
                          delay:0.14
                        options:UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        S6SwitcherView *ss = weakSelf;
        if (!ss) return;
        ss.backdropImageView.alpha = 0.0f;
        ss.backdropVeilView.alpha = 0.0f;
        ss.clearAllButton.alpha = 0.0f;
    } completion:^(BOOL finished) {
        S6SwitcherView *ss = weakSelf;
        if (!ss) return;
        ss.backdropImageView.image = nil;
        if (ss.onDidDismiss) {
            void (^cb)(void) = ss.onDidDismiss;
            ss.onDidDismiss = nil;
            cb();
        }
    }];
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
@property (nonatomic, assign) BOOL homeBarInstalled;
+ (S6Manager *)sharedManager;
- (void)installHomeBarIfNeeded;
- (void)refreshHomeBarAppearance;
- (void)hideHomeBarForLock:(BOOL)locked;
- (BOOL)isSwitcherOpen;
- (void)toggleSwitcherAnimated:(BOOL)animated;
- (void)openSwitcherAnimated:(BOOL)animated fromLiveCard:(UIView *)liveCard liveScreen:(UIImage *)liveScreen;
- (void)dismissSwitcherToHome:(BOOL)goHome animated:(BOOL)animated;
- (void)captureCurrentAppSnapshotIfNeeded;
@end

@implementation S6Manager

+ (S6Manager *)sharedManager {
    if (!gSwitcherManager) {
        gSwitcherManager = [[S6Manager alloc] init];
    }
    return gSwitcherManager;
}

- (void)installHomeBarIfNeeded {
    if (self.homeBarInstalled) return;
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    if (screenBounds.size.width < 100.0f || screenBounds.size.height < 100.0f) return;

    self.homeBarInstalled = YES;
    CGFloat w = screenBounds.size.width;
    CGFloat h = screenBounds.size.height;

    // Slim 14pt bottom touch strip centered (leaves far-left & far-right 40pt corners free)
    CGFloat barWinH = 14.0f;
    CGFloat barWinX = 40.0f;
    CGFloat barWinW = w - barWinX * 2.0f;

    self.homeBarWindow = [[UIWindow alloc] initWithFrame:CGRectMake(barWinX, h - barWinH, barWinW, barWinH)];
    self.homeBarWindow.windowLevel = 1050.0f;
    self.homeBarWindow.backgroundColor = [UIColor clearColor];
    self.homeBarWindow.clipsToBounds = NO;
    self.homeBarWindow.userInteractionEnabled = YES;

    // Translucent white iPhone X Home Indicator pill (118x4pt)
    CGFloat pillW = 118.0f;
    CGFloat pillH = 4.0f;
    self.homeBarPill = [[UIView alloc] initWithFrame:CGRectMake(floorf((float)((barWinW - pillW) * 0.5f)),
                                                                barWinH - pillH - 4.0f,
                                                                pillW, pillH)];
    self.homeBarPill.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.82f];
    self.homeBarPill.layer.cornerRadius = pillH * 0.5f;
    self.homeBarPill.layer.shadowColor = [UIColor blackColor].CGColor;
    self.homeBarPill.layer.shadowOpacity = 0.48f;
    self.homeBarPill.layer.shadowRadius = 2.0f;
    self.homeBarPill.layer.shadowOffset = CGSizeMake(0.0f, 0.5f);
    self.homeBarPill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.homeBarPill.bounds cornerRadius:pillH * 0.5f].CGPath;
    self.homeBarPill.userInteractionEnabled = NO;
    [self.homeBarWindow addSubview:self.homeBarPill];

    self.homeBarPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onHomeBarPan:)];
    self.homeBarPan.delegate = self;
    [self.homeBarWindow addGestureRecognizer:self.homeBarPan];

    // Never call makeKeyAndVisible -> keeps keyboard/first-responder intact in all apps!
    self.homeBarWindow.hidden = S6IsDeviceLocked();
    [self refreshHomeBarAppearance];
}

- (void)refreshHomeBarAppearance {
    if (!self.homeBarWindow) return;
    if (S6IsDeviceLocked() || self.switcherView != nil) {
        self.homeBarWindow.hidden = YES;
        return;
    }
    self.homeBarWindow.hidden = NO;
    BOOL inApp = (S6FrontMostApplication() != nil);
    CGFloat targetAlpha = inApp ? 0.86f : 0.54f;
    [UIView animateWithDuration:0.18 animations:^{
        self.homeBarPill.alpha = targetAlpha;
    }];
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
    SBApplication *front = S6FrontMostApplication();
    if (!front || ![front respondsToSelector:@selector(displayIdentifier)]) return;
    NSString *bid = [front displayIdentifier];
    if (bid.length == 0) return;
    UIImage *live = S6CaptureLiveScreenImage();
    if (live) {
        UIImage *thumb = S6DownscaleImage(live, CGSizeMake(204.0f, 306.0f), 1.5f);
        if (thumb) {
            S6CacheSnapshot(thumb, bid);
        }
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
    self.homeBarPill.transform = CGAffineTransformIdentity;
}

- (void)ensureOverlayWindow {
    if (!self.overlayWindow) {
        CGRect sb = [UIScreen mainScreen].bounds;
        self.overlayWindow = [[UIWindow alloc] initWithFrame:sb];
        self.overlayWindow.windowLevel = 1060.0f;
        self.overlayWindow.backgroundColor = [UIColor clearColor];
        self.overlayWindow.hidden = NO;
    }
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

            // Hold detection: dragged up >= 52pt and slowed down -> enter App Switcher!
            if (dy >= 52.0f && fabsf((float)vel.y) < 130.0f) {
                if (!self.holdTimer) {
                    self.holdTimer = [NSTimer scheduledTimerWithTimeInterval:0.17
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
        [UIView animateWithDuration:0.18 animations:^{
            self.homeBarPill.transform = CGAffineTransformIdentity;
        }];

        // On Home Screen: swipe up -> open Switcher, swipe right -> resume last app
        if (self.dragFrontBundleID.length == 0) {
            if (pan.state == UIGestureRecognizerStateEnded) {
                if (-tr.y >= 42.0f || -vel.y >= 380.0f) {
                    [self openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil];
                } else if (tr.x >= 50.0f || vel.x >= 380.0f) {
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

        // Vertical release: Fast flick up / high drag -> Go Home; Slow mid-height -> Switcher; Small -> Cancel
        CGFloat dy = -tr.y;
        CGFloat vy = -vel.y;
        if ((vy > 440.0f && dy > 22.0f) || (dy > 118.0f && vy >= -120.0f)) {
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
        } else if (dy >= 52.0f) {
            // Open App Switcher smoothly from current card
            [self transitionDragToSwitcher];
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
    if (self.switcherView) {
        [self dismissSwitcherToHome:NO animated:animated];
    } else {
        [self openSwitcherAnimated:animated fromLiveCard:nil liveScreen:nil];
    }
}

- (void)openSwitcherAnimated:(BOOL)animated fromLiveCard:(UIView *)liveCard liveScreen:(UIImage *)liveScreen {
    if (S6IsDeviceLocked()) return;
    if (self.switcherView) return;

    SBApplication *front = S6FrontMostApplication();
    NSString *frontID = (front && [front respondsToSelector:@selector(displayIdentifier)]) ? [front displayIdentifier] : nil;

    if (frontID.length > 0) {
        UIImage *src = liveScreen ? liveScreen : S6CaptureLiveScreenImage();
        if (src) {
            UIImage *thumb = S6DownscaleImage(src, CGSizeMake(204.0f, 306.0f), 1.5f);
            if (thumb) S6CacheSnapshot(thumb, frontID);
        }
    }

    NSArray *ids = S6RecentBundleIdentifiers();
    CGRect sb = [UIScreen mainScreen].bounds;

    UIImage *blurredBg = S6BlurredSpringBoardBackdrop();
    if (!blurredBg && liveScreen) {
        blurredBg = S6BlurredImageFromImage(liveScreen, sb.size);
    }

    [self ensureOverlayWindow];
    self.homeBarPill.transform = CGAffineTransformIdentity;
    self.homeBarWindow.hidden = YES;

    S6SwitcherView *sv = [[S6SwitcherView alloc] initWithFrame:sb
                                                     bundleIDs:ids
                                                 frontBundleID:frontID
                                               blurredBackdrop:blurredBg];
    __weak S6Manager *weakSelf = self;
    sv.onDidDismiss = ^{
        S6Manager *ss = weakSelf;
        if (!ss) return;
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
}

- (void)dismissSwitcherToHome:(BOOL)goHome animated:(BOOL)animated {
    if (!self.switcherView) return;
    [self.switcherView dismissToHome:goHome animated:animated completion:nil];
}

@end

// ============================================================================
// Safe iOS 6 SpringBoard Hooks (Zero Safe Mode, Replaces Double-Tap Switcher)
// ============================================================================
%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[S6Manager sharedManager] installHomeBarIfNeeded];
    });
}

- (void)handleMenuDoubleTap {
    if (!S6IsDeviceLocked()) {
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] toggleSwitcherAnimated:YES];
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
    if (!gBypassMenuHook) {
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
        [[S6Manager sharedManager] toggleSwitcherAnimated:YES];
        return YES;
    }
    return %orig;
}

- (void)activateSwitcher {
    if (!S6IsDeviceLocked()) {
        [[S6Manager sharedManager] installHomeBarIfNeeded];
        [[S6Manager sharedManager] openSwitcherAnimated:YES fromLiveCard:nil liveScreen:nil];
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
