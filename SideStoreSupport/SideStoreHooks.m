//
//  SideStoreHooks.m
//  zContainer
//
//  内置 SideStore 的宿主侧适配：身份认领、App Group 重定向、源认领、
//  逃逸按钮、版本水印、通知转发与启动前检。SideStore 本体零改动，
//  全部适配在宿主侧。每个钩子都先验宿主接口存在，缺失则跳过并记
//  日志，适配层不把 SideStore 带崩。
//
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
#include "XPCServer.h"
#import <sys/sysctl.h>
#import <sys/utsname.h>
@import UserNotifications;
@import UIKit;
@import CoreData;
@import AVFoundation;
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <mach/mach.h>
#include <notify.h>
#include <sys/stat.h>
#include <dlfcn.h>

// 诊断日志：Documents/Logs/ZCSS.log（与 LCBootstrap 的 ZCSSLog 同路径、
// 同格式），真机失败时一份日志定位内嵌启动问题。256KB 轮转。
// 批量写（功耗审计 P2）：常驻 O_APPEND fd + 串行队列 + formatter
// 单例，攒满 4KB 或 1 秒 flush，进后台/终止强制 flush；连续重复
// 行合并计数。SS 日志汇入后行量大（心跳、刷新期），逐行
// open/seek/write/close + NSLog 双写（还要多付一趟管道往返）是
// 纯浪费；无 LC_HOME_PATH 时才走 NSLog，那时没有文件可写。
static dispatch_queue_t ZCSSLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("zc.zcsslog", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}
static int ZCSSLogFD = -1;
static NSMutableData *ZCSSLogBuffer = nil;
static NSString *ZCSSLogLastMessage = nil;
static NSUInteger ZCSSLogRepeatCount = 0;
static NSUInteger ZCSSLogFlushGeneration = 0;
static BOOL ZCSSLogObserversInstalled = NO;

static NSString *ZCSSLogPath(void) {
    const char *lcHome = getenv("LC_HOME_PATH");
    if (!lcHome) {
        return nil;
    }
    NSString *documents = [@(lcHome) stringByAppendingPathComponent:@"Documents"];
    NSString *logs = [documents stringByAppendingPathComponent:@"Logs"];
    NSString *path = [logs stringByAppendingPathComponent:@"ZCSS.log"];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *legacy = [documents stringByAppendingPathComponent:@"ZCSS.log"];
        if ([fm fileExistsAtPath:legacy]) {
            if (![fm fileExistsAtPath:path]) {
                [fm moveItemAtPath:legacy toPath:path error:nil];
            } else {
                NSData *legacyData = [NSData dataWithContentsOfFile:legacy];
                if (legacyData.length > 0) {
                    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
                    [handle seekToEndOfFile];
                    [handle writeData:legacyData];
                    [handle closeFile];
                }
                [fm removeItemAtPath:legacy error:nil];
            }
        }
    });
    return path;
}

static void ZCSSLogFlushLocked(void) {
    if (!ZCSSLogBuffer.length) {
        return;
    }
    NSString *path = ZCSSLogPath();
    if (!path) {
        [ZCSSLogBuffer setLength:0];
        return;
    }
    if (ZCSSLogFD >= 0) {
        struct stat info;
        if (fstat(ZCSSLogFD, &info) != 0 || info.st_nlink == 0 || info.st_size > 256 * 1024) {
            close(ZCSSLogFD);
            ZCSSLogFD = -1;
            if (info.st_size > 256 * 1024) {
                unlink(path.fileSystemRepresentation);
            }
        }
    }
    if (ZCSSLogFD < 0) {
        ZCSSLogFD = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (ZCSSLogFD < 0) {
            [ZCSSLogBuffer setLength:0];
            return;
        }
    }
    const uint8_t *bytes = ZCSSLogBuffer.bytes;
    NSUInteger remaining = ZCSSLogBuffer.length;
    while (remaining > 0) {
        ssize_t written = write(ZCSSLogFD, bytes, remaining);
        if (written <= 0) {
            break;
        }
        bytes += written;
        remaining -= (NSUInteger)written;
    }
    [ZCSSLogBuffer setLength:0];
}

static void ZCSSLogAppendLineLocked(NSString *message) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
    });
    if (!ZCSSLogBuffer) {
        ZCSSLogBuffer = [NSMutableData data];
    }
    NSString *line = [NSString stringWithFormat:@"%@ [SideStoreHooks] %@\n", [formatter stringFromDate:[NSDate date]], message];
    [ZCSSLogBuffer appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
}

static void ZCSSLogScheduleFlushLocked(void) {
    NSUInteger generation = ++ZCSSLogFlushGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), ZCSSLogQueue(), ^{
        if (generation == ZCSSLogFlushGeneration) {
            ZCSSLogFlushLocked();
        }
    });
}

static void ZCSSSyncLog(NSString *message);

static void ZCSSLog(NSString *message) {
    if (!ZCSSLogPath()) {
        NSLog(@"[ZCSS] %@", message);
        return;
    }
    dispatch_async(ZCSSLogQueue(), ^{
        if (!ZCSSLogObserversInstalled) {
            ZCSSLogObserversInstalled = YES;
            for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification, UIApplicationWillTerminateNotification]) {
                [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
                    dispatch_sync(ZCSSLogQueue(), ^{
                        ZCSSLogFlushLocked();
                    });
                }];
            }
        }
        // 连续重复行只计数，下一条不同行（或攒满 100 条）时补
        // 一行汇总，心跳类高频行不再刷满文件。
        if ([message isEqualToString:ZCSSLogLastMessage]) {
            ZCSSLogRepeatCount++;
            if (ZCSSLogRepeatCount >= 100) {
                ZCSSLogAppendLineLocked([NSString stringWithFormat:@"(previous line repeated %lu times)", (unsigned long)ZCSSLogRepeatCount]);
                ZCSSLogRepeatCount = 0;
                ZCSSLogFlushLocked();
            }
            return;
        }
        if (ZCSSLogRepeatCount > 0) {
            ZCSSLogAppendLineLocked([NSString stringWithFormat:@"(previous line repeated %lu times)", (unsigned long)ZCSSLogRepeatCount]);
            ZCSSLogRepeatCount = 0;
        }
        ZCSSLogLastMessage = [message copy];
        ZCSSLogAppendLineLocked(message);
        if (ZCSSLogBuffer.length >= 4096) {
            ZCSSLogFlushLocked();
        } else {
            ZCSSLogScheduleFlushLocked();
        }
    });
}

@interface LCAuthorizedNotificationSettings : UNNotificationSettings
@end

@implementation LCAuthorizedNotificationSettings

- (UNAuthorizationStatus)authorizationStatus {
    return UNAuthorizationStatusAuthorized;
}

@end

static NSMutableDictionary<NSString *, UIWindow *> *SSVersionWindows;
static id SSSceneObserver;
static BOOL ZCPublishDeviceUDID(void);

@interface PassthroughWindow : UIWindow
@end

@implementation PassthroughWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
    return nil;
}

@end

// Launch cover (2.0.0.91): SideStore opens on its own LaunchView —
// black screen, icon, name, "正在启动/即将完成" for about a second
// (Jonny, 2026-12-23: can it go?). The SideStore binary and the
// signing chain stay untouched; the launch screen is simply never
// seen. When the first scene connects, a plain systemBackground
// window goes over it — no icon, no text — and fades out shortly
// after MyApps loads, which is when SideStore swaps the launch
// screen for the tab bar. Fail-closed on every side, because this
// sits in front of renewal and Settings: the cover passes touches
// through, never becomes key, sits below alert level so SideStore's
// own alerts still land on top of it, comes down on a 3-second hard
// cap even if MyApps never loads (pairing, a restored Settings tab),
// and any exception takes it straight down and never retries. Once
// per process: a scene reconnect after MyApps has loaded is a
// return, not a launch, and must not blank the screen.
@interface SSLaunchCoverWindow : PassthroughWindow
@end

@implementation SSLaunchCoverWindow

- (BOOL)canBecomeKeyWindow
{
    return NO;
}

@end

static UIWindow *SSLaunchCoverWindowUp;
static BOOL SSLaunchCoverRaised;
static BOOL SSMyAppsLoaded;
static NSTimeInterval SSLaunchCoverRaisedAt;
static id SSLaunchCoverConnectObserver;
static id SSLaunchCoverDisconnectObserver;

static void SSLaunchCoverDismiss(NSString *reason, BOOL animated)
{
    UIWindow *cover = SSLaunchCoverWindowUp;
    if (!cover) {
        return;
    }
    // Nil the static first: a second dismissal (the MyApps delay
    // racing the hard cap) is a no-op, and the fade's completion
    // owns the window's last moments.
    SSLaunchCoverWindowUp = nil;
    ZCSSLog([NSString stringWithFormat:@"launch cover down reason=%@ after=%.2fs",
        reason, [NSDate date].timeIntervalSince1970 - SSLaunchCoverRaisedAt]);
    @try {
        if (animated) {
            [UIView animateWithDuration:0.25 animations:^{
                cover.alpha = 0;
            } completion:^(__unused BOOL finished) {
                cover.hidden = YES;
                cover.rootViewController = nil;
            }];
        } else {
            cover.hidden = YES;
            cover.rootViewController = nil;
        }
    } @catch (NSException *exception) {
        ZCSSLog([NSString stringWithFormat:@"launch cover dismiss failed: %@", exception]);
        cover.hidden = YES;
    }
}

static void SSLaunchCoverRaise(UIWindowScene *windowScene)
{
    if (SSLaunchCoverRaised || SSMyAppsLoaded || !windowScene) {
        return;
    }
    // Raised is set before anything can fail: one attempt per
    // process, whatever happens.
    SSLaunchCoverRaised = YES;
    @try {
        SSLaunchCoverWindow *cover = [[SSLaunchCoverWindow alloc] initWithWindowScene:windowScene];
        UIViewController *coverController = [[UIViewController alloc] init];
        coverController.view.backgroundColor = UIColor.systemBackgroundColor;
        cover.rootViewController = coverController;
        // Below alert level: SideStore's alerts (pairing, errors)
        // present over the cover, never under it. The version
        // window at alert level stays readable over the plain
        // background, as it is everywhere else.
        cover.windowLevel = UIWindowLevelAlert - 1;
        cover.alpha = 1;
        cover.hidden = NO;
        SSLaunchCoverWindowUp = cover;
        SSLaunchCoverRaisedAt = [NSDate date].timeIntervalSince1970;
        ZCSSLog([NSString stringWithFormat:@"launch cover up scene=%@",
            windowScene.session.persistentIdentifier ?: @"(nil)"]);
        // Hard cap: MyApps may never load this launch (pairing
        // flow, restored non-MyApps tab). Three seconds of plain
        // background is the worst this cover can ever cost.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SSLaunchCoverDismiss(@"timeout", YES);
        });
    } @catch (NSException *exception) {
        ZCSSLog([NSString stringWithFormat:@"launch cover failed: %@", exception]);
        SSLaunchCoverDismiss(@"exception", NO);
    }
}

/// MyApps loading is SideStore swapping its launch screen for the
/// tab bar; the short delay lets that swap (and any crossfade it
/// runs) finish underneath before the cover fades.
static void SSLaunchCoverNoteMyAppsLoaded(void)
{
    SSMyAppsLoaded = YES;
    if (!SSLaunchCoverWindowUp) {
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SSLaunchCoverDismiss(@"myApps", YES);
    });
}

static void SSInstallLaunchCover(void)
{
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    SSLaunchCoverConnectObserver =
    [center addObserverForName:UISceneWillConnectNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *notification) {
        UIScene *scene = notification.object;
        if ([scene isKindOfClass:UIWindowScene.class]) {
            SSLaunchCoverRaise((UIWindowScene *)scene);
        }
    }];
    SSLaunchCoverDisconnectObserver =
    [center addObserverForName:UISceneDidDisconnectNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *notification) {
        if (SSLaunchCoverWindowUp &&
            SSLaunchCoverWindowUp.windowScene == notification.object) {
            SSLaunchCoverDismiss(@"sceneDisconnect", NO);
        }
    }];
}

@implementation UNUserNotificationCenter(SideStoreHooks)

- (void)lc_addNotificationRequest:(UNNotificationRequest*)request
            withCompletionHandler:(void (^)(NSError* error))completionHandler {
    LiveProcessSideStoreHandler* handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    [handler.server addNotificationRequest:request];
    if (completionHandler) {
        completionHandler(nil);
    }
}

- (void)lc_removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString*>*)identifiers {
    LiveProcessSideStoreHandler* handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    [handler.server removePendingNotificationRequestsWithIdentifiers:identifiers];
}

- (void)lc_getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings* settings))completionHandler {
    if (!completionHandler) {
        return;
    }

    UNNotificationSettings* settings = class_createInstance(LCAuthorizedNotificationSettings.class, 0);
    completionHandler(settings);
}

@end


// GrandSlam 登录声明（2.0.0.126 Jonny 批准，.135 收回对齐上游
// SideSign PR #13 olivame，Jonny 2026-12-28 批准）：
// Apple 自 2026-12-25 起对不声明客户端 app 名的 GrandSlam 请求
// 直接回 -20970。PR #13 只改 SideSign sendAuthenticationRequest
// 一个口（init/complete/apptokens，及 listDevices/
// removeAuthDevice 同口），全链真机验证。钩子层等价复刻：
// cpd 只加 capp=Xcode、X-Apple-I-SRL-NO 用 resolved 值（原值
// trim 后为空或 "0" 时 C02000000000，否则原值），cpd 其余字段
// 原样（布尔值、Client-Time/Locale/TimeZone/MD-LU/MD-RINFO
// 全保留）；头无条件覆盖为 Xcode 身份（App-Name/Bundle-Id/
// App-Info/SRL-NO），X-MMe-Client-Info 只做 <macOS; →
// <Mac OS X; 规范化，Accept/User-Agent/Connection 原样不动，
// X-Xcode-Version 已有非空才保留、没有不发明。
// .129-.133 的 claim 硬改、UA/Accept 改写、cpd 9 字段重写
// 全部撤掉——那套不是干净对照，登录仍 503。
// op 名在 body plist 的 Request.o；listDevices/removeAuthDevice
// 的 op 串无实查依据，钩子覆盖全部 GsService2 已解析 op
// （lookup/validate 是子路径不在此口，2FA 走 idmsa 不动）。
// 双路拦截：NSURLSession 任务创建钩子 + NSURLProtocol 兜底
// （Swift async 内部任务创建若不经 ObjC 分发，协议层仍能拦，
// .128 真机实锤协议层读 stream 才命中）。解析失败原样放行，
// fail-closed 不挡登录。SS 本体二进制零改动，单独可 revert。
static BOOL ZCSSIsGrandSlamEndpoint(NSURLRequest *request) {
    NSURL *url = request.URL;
    return [url.host isEqualToString:@"gsa.apple.com"] &&
        [url.path isEqualToString:@"/grandslam/GsService2"];
}

static NSData *ZCSSGrandSlamBodyData(NSURLRequest *request, BOOL *fromStream) {
    if (fromStream) *fromStream = NO;
    if (request.HTTPBody.length) {
        return request.HTTPBody;
    }
    NSInputStream *stream = request.HTTPBodyStream;
    if (!stream) {
        return nil;
    }
    if (fromStream) *fromStream = YES;
    NSMutableData *data = [NSMutableData data];
    [stream open];
    uint8_t buffer[8192];
    NSInteger read = 0;
    while ((read = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        [data appendBytes:buffer length:(NSUInteger)read];
    }
    [stream close];
    return data.length ? data : nil;
}

static NSURLRequest *ZCSSGrandSlamDeclaredRequest(NSURLRequest *request) {
    if (!ZCSSIsGrandSlamEndpoint(request)) {
        return request;
    }
    BOOL fromStream = NO;
    NSData *body = ZCSSGrandSlamBodyData(request, &fromStream);
    // stream 已被读走：无论改不改，都要把 body 还回去。
    NSMutableURLRequest *restored = [request mutableCopy];
    if (fromStream && body.length) {
        restored.HTTPBody = body;
        restored.HTTPBodyStream = nil;
    }
    id plist = body.length
        ? [NSPropertyListSerialization propertyListWithData:body
            options:NSPropertyListMutableContainersAndLeaves
            format:NULL error:nil]
        : nil;
    id req = [plist isKindOfClass:NSMutableDictionary.class]
        ? plist[@"Request"] : nil;
    id opValue = [req isKindOfClass:NSMutableDictionary.class]
        ? req[@"o"] : nil;
    NSString *op = [opValue isKindOfClass:NSString.class] ? opValue : nil;
    ZCSSLog([NSString stringWithFormat:
        @"GrandSlam seen op=%@ body=%lu stream=%d",
        op ?: @"(unparsed)", (unsigned long)body.length, fromStream]);
    if (!op.length) {
        // 解析失败原样放行（fail-closed 不挡登录）。
        return restored;
    }
    id cpd = [req isKindOfClass:NSMutableDictionary.class]
        ? req[@"cpd"] : nil;
    BOOL hasCpd = [cpd isKindOfClass:NSMutableDictionary.class];
    // SRL-NO resolved：cpd 原值 trim 后为空或 "0" 回退
    // C02000000000，否则原值（PR #13 原样）。
    NSString *srlRaw = nil;
    if (hasCpd) {
        id srlValue = cpd[@"X-Apple-I-SRL-NO"];
        if ([srlValue isKindOfClass:NSString.class]) {
            srlRaw = srlValue;
        } else if (srlValue) {
            srlRaw = [srlValue description];
        }
    }
    NSString *srlTrimmed = [srlRaw stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    BOOL srlFallback = !srlTrimmed.length ||
        [srlTrimmed isEqualToString:@"0"];
    NSString *srlResolved = srlFallback ? @"C02000000000" : srlTrimmed;
    NSString *deviceId = nil;
    if (hasCpd) {
        id deviceValue = cpd[@"X-Mme-Device-Id"];
        deviceId = [deviceValue isKindOfClass:NSString.class]
            ? deviceValue : [deviceValue description];
    }
    NSMutableURLRequest *declared = restored;
    if (hasCpd) {
        // cpd 只动两处：capp + SRL-NO resolved，其余原样。
        cpd[@"capp"] = @"Xcode";
        cpd[@"X-Apple-I-SRL-NO"] = srlResolved;
        NSError *serError = nil;
        NSData *newBody = [NSPropertyListSerialization
            dataWithPropertyList:plist
            format:NSPropertyListXMLFormat_v1_0
            options:0 error:&serError];
        if (!newBody.length || serError) {
            ZCSSLog([NSString stringWithFormat:
                @"GrandSlam %@ cpd reserialize failed, pass through", op]);
            return restored;
        }
        declared.HTTPBody = newBody;
        declared.HTTPBodyStream = nil;
        [declared setValue:[NSString stringWithFormat:@"%lu",
            (unsigned long)newBody.length]
            forHTTPHeaderField:@"Content-Length"];
    }
    // 头无条件覆盖为 Xcode 身份（PR #13 setValue 原样）。
    [declared setValue:@"Xcode"
        forHTTPHeaderField:@"X-Apple-Client-App-Name"];
    [declared setValue:@"com.apple.dt.Xcode"
        forHTTPHeaderField:@"X-Apple-I-Client-Bundle-Id"];
    [declared setValue:@"com.apple.gs.xcode.auth"
        forHTTPHeaderField:@"X-Apple-App-Info"];
    [declared setValue:srlResolved
        forHTTPHeaderField:@"X-Apple-I-SRL-NO"];
    // X-MMe-Client-Info 只做 <macOS; → <Mac OS X; 规范化。
    NSString *clientInfo =
        [declared valueForHTTPHeaderField:@"X-MMe-Client-Info"];
    BOOL normalized = NO;
    if ([clientInfo containsString:@"<macOS;"]) {
        clientInfo = [clientInfo stringByReplacingOccurrencesOfString:@"<macOS;"
            withString:@"<Mac OS X;"];
        [declared setValue:clientInfo
            forHTTPHeaderField:@"X-MMe-Client-Info"];
        normalized = YES;
    }
    // X-Xcode-Version 已有非空保留原值，没有不发明；空值去掉。
    NSString *xcodeVersion =
        [declared valueForHTTPHeaderField:@"X-Xcode-Version"];
    if (xcodeVersion && !xcodeVersion.length) {
        [declared setValue:nil forHTTPHeaderField:@"X-Xcode-Version"];
        xcodeVersion = nil;
    }
    // Accept/User-Agent/Connection 原样不动（基线已有）。
    ZCSSLog([NSString stringWithFormat:
        @"GrandSlam %@ declaration Xcode cpd=%d srlFallback=%d "
        @"normalized=%d xcodeVersion=%@ clientInfo=%@ deviceId=%@",
        op, hasCpd, srlFallback, normalized,
        xcodeVersion ?: @"(none)", clientInfo ?: @"(none)",
        deviceId ?: @"(none)"]);
    return declared;
}

@interface ZCSSGrandSlamProtocol : NSURLProtocol
@end

@implementation ZCSSGrandSlamProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if ([NSURLProtocol propertyForKey:@"ZCSSGrandSlamDeclared" inRequest:request]) {
        return NO;
    }
    return ZCSSIsGrandSlamEndpoint(request);
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSMutableURLRequest *declared =
        [ZCSSGrandSlamDeclaredRequest(self.request) mutableCopy];
    [NSURLProtocol setProperty:@YES forKey:@"ZCSSGrandSlamDeclared"
                     inRequest:declared];
    NSURLSessionConfiguration *config =
        NSURLSessionConfiguration.defaultSessionConfiguration;
    NSMutableArray *protocols =
        [config.protocolClasses mutableCopy] ?: [NSMutableArray array];
    [protocols removeObject:ZCSSGrandSlamProtocol.class];
    config.protocolClasses = protocols;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    __weak __typeof(self) weakSelf = self;
    NSURLSessionDataTask *task =
        [session dataTaskWithRequest:declared
                   completionHandler:^(NSData *data, NSURLResponse *response,
                                       NSError *error) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) {
            return;
        }
        if (error) {
            [self.client URLProtocol:self didFailWithError:error];
            return;
        }
        [self.client URLProtocol:self didReceiveResponse:response
              cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if (data.length) {
            [self.client URLProtocol:self didLoadData:data];
        }
        [self.client URLProtocolDidFinishLoading:self];
    }];
    [task resume];
}

- (void)stopLoading {
}

@end

@implementation NSURLSession(SideStoreHooks)

+ (NSURLSession *)ss_hook_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                          delegate:(id<NSURLSessionDelegate>)delegate
                                     delegateQueue:(NSOperationQueue *)queue {
    NSMutableArray *protocols =
        [configuration.protocolClasses mutableCopy] ?: [NSMutableArray array];
    if (![protocols containsObject:ZCSSGrandSlamProtocol.class]) {
        [protocols insertObject:ZCSSGrandSlamProtocol.class atIndex:0];
        configuration.protocolClasses = protocols;
    }
    return [self ss_hook_sessionWithConfiguration:configuration
                                         delegate:delegate
                                    delegateQueue:queue];
}

+ (NSURLSession *)ss_hook_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    return [self ss_hook_sessionWithConfiguration:configuration
                                         delegate:nil
                                    delegateQueue:nil];
}

- (NSURLSessionDataTask *)ss_hook_dataTaskWithRequest:(NSURLRequest *)request
                                    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    return [self ss_hook_dataTaskWithRequest:ZCSSGrandSlamDeclaredRequest(request)
                           completionHandler:completionHandler];
}

- (NSURLSessionDataTask *)ss_hook_dataTaskWithRequest:(NSURLRequest *)request {
    return [self ss_hook_dataTaskWithRequest:ZCSSGrandSlamDeclaredRequest(request)];
}

- (NSURLSessionUploadTask *)ss_hook_uploadTaskWithRequest:(NSURLRequest *)request
                                                 fromData:(NSData *)bodyData
                                        completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    return [self ss_hook_uploadTaskWithRequest:ZCSSGrandSlamDeclaredRequest(request)
                                      fromData:bodyData
                             completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)ss_hook_uploadTaskWithRequest:(NSURLRequest *)request
                                                 fromData:(NSData *)bodyData {
    return [self ss_hook_uploadTaskWithRequest:ZCSSGrandSlamDeclaredRequest(request)
                                      fromData:bodyData];
}

- (NSURLSessionDownloadTask *)ss_hook_downloadTaskWithRequest:(NSURLRequest *)request
                                            completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))completionHandler {
    return [self ss_hook_downloadTaskWithRequest:ZCSSGrandSlamDeclaredRequest(request)
                               completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)ss_hook_downloadTaskWithRequest:(NSURLRequest *)request {
    return [self ss_hook_downloadTaskWithRequest:ZCSSGrandSlamDeclaredRequest(request)];
}

@end

@implementation NSURLSessionConfiguration(SideStoreHooks)

+ (NSURLSessionConfiguration *)ss_hook_defaultSessionConfiguration {
    NSURLSessionConfiguration *config = [self ss_hook_defaultSessionConfiguration];
    NSMutableArray *protocols = [config.protocolClasses mutableCopy] ?: [NSMutableArray array];
    if (![protocols containsObject:ZCSSGrandSlamProtocol.class]) {
        [protocols insertObject:ZCSSGrandSlamProtocol.class atIndex:0];
        config.protocolClasses = protocols;
    }
    return config;
}

+ (NSURLSessionConfiguration *)ss_hook_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *config = [self ss_hook_ephemeralSessionConfiguration];
    NSMutableArray *protocols = [config.protocolClasses mutableCopy] ?: [NSMutableArray array];
    if (![protocols containsObject:ZCSSGrandSlamProtocol.class]) {
        [protocols insertObject:ZCSSGrandSlamProtocol.class atIndex:0];
        config.protocolClasses = protocols;
    }
    return config;
}

@end

@implementation NSFileManager(SideStoreHooks)

// 裸组名兜底：SideStore 自己的组（group.com.SideStore.SideStore
// 及其 team 后缀形态）在 zContainer 的描述文件里不存在，容器请求
// 一律映射到 zContainer 的 App Group 容器；其余组名放行原实现。
- (NSURL*)ss_hook_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    if ([groupIdentifier isEqualToString:@"group.com.SideStore.SideStore"] ||
        [groupIdentifier hasPrefix:@"group.com.SideStore.SideStore."]) {
        NSURL *url = [self ss_hook_containerURLForSecurityApplicationGroupIdentifier:LCSharedUtils.appGroupID];
        ZCSSLog([NSString stringWithFormat:@"containerURL SideStore group %@ -> %@", groupIdentifier, url.path ?: @"(nil)"]);
        return url;
    }
    return [self ss_hook_containerURLForSecurityApplicationGroupIdentifier:groupIdentifier];
}

@end

@implementation NSBundle(SideStoreHooks)

// SideStore 以 appbundleIdentifier 判断「自己是谁」。内嵌形态下
// 认领 zContainer 本体身份，刷新列表里的「自己」即 zContainer，
// 自刷新/自更新才指向 zContainer 本体。
+ (NSString*)hook_appbundleIdentifier {
    return @"app.reiko.zcontainer";
}

+ (NSString*)hook_storeAppBundleIdentifier {
    return @"app.reiko.zcontainer";
}

// SideStore 的共享目录（CoreData 存储、备份）落在 zContainer 的
// App Group 容器：altstoreAppGroup 直接给 zContainer 的组。
// 组为空时 PersistentContainer 会因无共享目录抛「no persistent
// stores」，所以这里绝不返回 nil 之外的空值——组 ID 取不到时
// 返回 nil 并记日志，由启动前检在日志里留痕。
- (NSString*)hook_altstoreAppGroup {
    NSString *group = LCSharedUtils.appGroupID;
    if (!group.length) {
        ZCSSLog(@"altstoreAppGroup: zContainer app group unavailable");
        return nil;
    }
    return group;
}

+ (NSString*)hook_baseAltStoreAppGroupID {
    return @"group.com.SideStore.SideStore";
}

+ (NSBundle*)hook_activeBundle {
    if (!NSUserDefaults.isLiveProcess) return NSUserDefaults.lcMainBundle;

    static NSBundle* lcAppBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lcAppBundle = [NSBundle bundleWithURL: NSUserDefaults.lcMainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent];
    });
    return lcAppBundle;
}

@end

NSURL* SideStoreSource_hook_altStoreSourceURL(id self, SEL cmd) {
    static NSURL* sourceURL = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sourceURL = [NSURL URLWithString:@"https://raw.githubusercontent.com/Jonny-Zhou/zContainer/release/zc-ss.json"];
    });
    return sourceURL;
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
static void SSIconPrefetchSources(void);
static void SSScheduleIconSweeps(void);
void (*SideStoreMyAppsViewController_orig_viewDidload)(UICollectionViewController* self, SEL cmd) = nil;
void SideStoreMyAppsViewController_hook_viewDidload(UICollectionViewController* self, SEL cmd) {
    if(!SideStoreMyAppsViewController_orig_viewDidload) return;
    SideStoreMyAppsViewController_orig_viewDidload(self, cmd);
    // The launch cover comes down now that SideStore is past its
    // LaunchView (see SSLaunchCoverRaise); a no-op once it is down.
    SSLaunchCoverNoteMyAppsLoaded();

    UIImage *escapeImage = [UIImage systemImageNamed:@"escape"];
    UIBarButtonItem *escapeItem = [[UIBarButtonItem alloc] initWithImage:escapeImage
                                                                   style:UIBarButtonItemStylePlain
                                                                  target:self
                                                                  action:@selector(escapeButtonTapped:)];
    NSMutableArray* oldToolBarItems = [self.navigationItem.leftBarButtonItems mutableCopy];
    [oldToolBarItems addObject:escapeItem];
    self.navigationItem.leftBarButtonItems = oldToolBarItems;
    SSIconPrefetchSources();
    SSScheduleIconSweeps();
}

void SideStoreMyAppsViewController_hook_escapeButtonTapped(UICollectionViewController* self, SEL cmd, id target) {
    // Leave the way the Home button does: cover the screen with the
    // launch wallpaper, tell SS it is going to the background so it
    // can save, give it a moment, then open zContainer. The process
    // switch then lands on the same wallpaper launch screen instead
    // of a black flash.
    static BOOL leaving = NO;
    if (leaving) {
        return;
    }
    leaving = YES;
    UIWindowScene *scene = self.view.window.windowScene;
    PassthroughWindow *coverWindow = scene ? [[PassthroughWindow alloc] initWithWindowScene:scene] : nil;
    if (coverWindow) {
        UIViewController *coverController = [[UIViewController alloc] init];
        coverController.view.backgroundColor = UIColor.systemBackgroundColor;
        // The default wallpaper by explicit bundle path
        // (2.0.0.73): since 2.0.0.72 it is a loose HEIC at
        // the host bundle root, which imageNamed: does not
        // resolve. The system background behind it is the
        // fallback when it can't load; the path and the
        // outcome go to ZCSS.log either way.
        NSString *wallpaperName = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad
            ? @"DefaultWallpaperPad" : @"DefaultWallpaperPhone";
        NSBundle *hostBundle = NSUserDefaults.lcMainBundle ?: NSBundle.mainBundle;
        NSString *wallpaperPath = [hostBundle pathForResource:wallpaperName ofType:@"heic"];
        UIImage *wallpaperImage = wallpaperPath.length ? [UIImage imageWithContentsOfFile:wallpaperPath] : nil;
        if (wallpaperImage) {
            ZCSSLog([NSString stringWithFormat:@"default wallpaper loaded %@", wallpaperPath]);
            UIImageView *wallpaper = [[UIImageView alloc] initWithImage:wallpaperImage];
            wallpaper.contentMode = UIViewContentModeScaleAspectFill;
            wallpaper.frame = coverController.view.bounds;
            wallpaper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [coverController.view addSubview:wallpaper];
        } else if (wallpaperPath.length) {
            ZCSSLog([NSString stringWithFormat:@"default wallpaper load failed: %@ did not decode", wallpaperPath]);
        } else {
            ZCSSLog([NSString stringWithFormat:@"default wallpaper load failed: %@.heic not found in bundle %@", wallpaperName, hostBundle.bundlePath]);
        }
        coverWindow.rootViewController = coverController;
        coverWindow.windowLevel = UIWindowLevelAlert + 1;
        coverWindow.alpha = 0;
        coverWindow.hidden = NO;
        [UIView animateWithDuration:0.2 animations:^{
            coverWindow.alpha = 1;
        }];
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication];
    [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:UIApplication.sharedApplication];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [LCSharedUtils launchToGuestAppWithClassicMode:0];
    });
}

static void SSInstallVersionWindow(UIWindowScene *windowScene)
{
    NSString *identifier = windowScene.session.persistentIdentifier;
    if (identifier.length == 0 || SSVersionWindows[identifier] != nil) {
        return;
    }

    NSString* ZCVersion = [NSString stringWithFormat:@"%@-%@",
                         NSUserDefaults.lcMainBundle.infoDictionary[@"CFBundleShortVersionString"],
                         NSUserDefaults.lcMainBundle.infoDictionary[@"LCVersionInfo"]];

    NSString* SSVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];

    NSString *osVersion = [[UIDevice currentDevice] systemVersion];
    size_t size = 32;
    char iosBuild[32];
    sysctlbyname("kern.osversion", iosBuild, &size, NULL, 0);

    struct utsname systemInfo;
    uname(&systemInfo);

    bool isPhone = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
    NSString* allVersionString = [NSString stringWithFormat:isPhone ? @"ZC %@, SS %@\niOS %@ (%s), %s" : @"ZC %@, SS %@, iOS %@ (%s), %s", ZCVersion, SSVersion, osVersion, iosBuild, systemInfo.machine];

    UILabel* versionLabel = [UILabel new];
    versionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    versionLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightRegular];
    versionLabel.textColor = UIColor.labelColor;
    versionLabel.textAlignment = NSTextAlignmentCenter;
    versionLabel.userInteractionEnabled = NO;
    versionLabel.text = allVersionString;
    versionLabel.numberOfLines = 0;
    versionLabel.lineBreakMode = NSLineBreakByWordWrapping;

    UIViewController *rootController = [[UIViewController alloc] init];
    rootController.view.backgroundColor = UIColor.clearColor;
    [rootController.view addSubview:versionLabel];

    if(windowScene.keyWindow.safeAreaInsets.bottom == 0) {
        // old devices with no bottom safe area
        [NSLayoutConstraint activateConstraints:@[
            [versionLabel.centerXAnchor constraintEqualToAnchor:rootController.view.centerXAnchor],
            [versionLabel.topAnchor constraintEqualToAnchor: rootController.view.safeAreaLayoutGuide.topAnchor]
        ]];
    } else {
        // new devices
        [NSLayoutConstraint activateConstraints:@[
            [versionLabel.centerXAnchor constraintEqualToAnchor:rootController.view.centerXAnchor],
            [versionLabel.bottomAnchor constraintEqualToAnchor: rootController.view.safeAreaLayoutGuide.bottomAnchor
                                                      constant: isPhone ? 22 : 0]
        ]];
    }
    PassthroughWindow *window = [[PassthroughWindow alloc] initWithWindowScene:windowScene];

    window.rootViewController = rootController;
    window.backgroundColor = UIColor.clearColor;

    window.windowLevel = UIWindowLevelAlert;

    window.hidden = NO;

    SSVersionWindows[identifier] = window;
}

@implementation NSPersistentContainer(SideStoreHooks)

- (void)ss_hook_loadPersistentStoresWithCompletionHandler:(void (^)(NSPersistentStoreDescription *, NSError * _Nullable))completionHandler {
    for (NSPersistentStoreDescription *desc in self.persistentStoreDescriptions) {
        ZCSSLog([NSString stringWithFormat:@"loadPersistentStores desc url=%@ type=%@ modelEntities=%lu", desc.URL.path, desc.type, (unsigned long)self.managedObjectModel.entities.count]);
    }
    if (self.persistentStoreDescriptions.count == 0) {
        ZCSSLog(@"loadPersistentStores: NO store descriptions");
    }
    void (^wrapped)(NSPersistentStoreDescription *, NSError * _Nullable) = ^(NSPersistentStoreDescription *desc, NSError * _Nullable error) {
        ZCSSLog([NSString stringWithFormat:@"loadPersistentStores done url=%@ error=%@ stores=%lu", desc.URL.path, error ? error.localizedDescription : @"(null)", (unsigned long)self.persistentStoreCoordinator.persistentStores.count]);
        if (completionHandler) completionHandler(desc, error);
    };
    [self ss_hook_loadPersistentStoresWithCompletionHandler:wrapped];
}

@end

@implementation NSManagedObjectContext(SideStoreHooks)

- (BOOL)ss_hook_save:(NSError * _Nullable *)error {
    if (!self.parentContext && self.persistentStoreCoordinator && self.persistentStoreCoordinator.persistentStores.count == 0) {
        ZCSSLog(@"save: called with ZERO persistent stores (would throw no-persistent-stores)");
    }
    return [self ss_hook_save:error];
}

@end



// 配对是否还需要保活级待遇（配对文件缺失或 isPairingReset）：
// 定义在保活一节，VPN 探针的拉起门控与保活共用同一判断。
static BOOL SSPairingNeedsKeepalive(void);

// LocalDevVPN 隧道探针：SS 的 minimuxer 经隧道向设备 lockdownd
// （10.7.0.1:62078）建会话。先枚举 utun 接口，再直连 62078；
// 两者都不过才拉起 LocalDevVPN。探针在 SS 场景激活后跑，不占
// 变身启动前置的同步时间。拉起只服务配对（功耗审计 P3）：配对
// 已完成时隧道断了靠 SS 自身报错兜底，不把用户拽去 LocalDevVPN
// 再顺带触发后台保活。
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/socket.h>
static BOOL ZCHasUTunInterface(void) {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) {
        return NO;
    }
    BOOL found = NO;
    for (struct ifaddrs *iface = interfaces; iface; iface = iface->ifa_next) {
        if (iface->ifa_name && strncmp(iface->ifa_name, "utun", 4) == 0 && iface->ifa_addr) {
            found = YES;
            break;
        }
    }
    freeifaddrs(interfaces);
    return found;
}

static void ZCProbeLocalDevVPNLoopback(void) {
    BOOL hasUTun = ZCHasUTunInterface();
    BOOL reachable = NO;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        ZCSSLog([NSString stringWithFormat:@"vpn probe socket failed errno=%d utun=%d", errno, hasUTun]);
    } else {
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        struct sockaddr_in addr = {0};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(62078);
        inet_pton(AF_INET, "10.7.0.1", &addr.sin_addr);
        int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
        if (rc == 0) {
            reachable = YES;
        } else if (errno == EINPROGRESS) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(fd, &wfds);
            struct timeval tv = {.tv_sec = 0, .tv_usec = 300 * 1000};
            if (select(fd + 1, NULL, &wfds, NULL, &tv) > 0) {
                int err = 0;
                socklen_t len = sizeof(err);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
                reachable = (err == 0);
                if (!reachable) {
                    ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 unreachable err=%d utun=%d", err, hasUTun]);
                }
            } else {
                ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 timeout utun=%d (LocalDevVPN likely not connected)", hasUTun]);
            }
        } else {
            ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 connect failed errno=%d utun=%d", errno, hasUTun]);
        }
        close(fd);
    }
    if (reachable) {
        ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 reachable utun=%d", hasUTun]);
        return;
    }
    if (!SSPairingNeedsKeepalive()) {
        ZCSSLog(@"vpn probe unreachable, pairing complete, not opening LocalDevVPN (SS surfaces its own error)");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSURL *vpnURL = [NSURL URLWithString:@"localdevvpn://enable?scheme=zcontainer"];
        ZCSSLog(@"vpn probe unreachable, opening LocalDevVPN connect URL");
        [UIApplication.sharedApplication openURL:vpnURL options:@{} completionHandler:^(BOOL success) {
            ZCSSLog([NSString stringWithFormat:@"vpn connect URL open success=%d", success]);
        }];
    });
}

// 配对开关播种：SS 启动 minimuxer 的门控读两个 UserDefaults 键——
// isPairingReset（注册默认 true）与 activePairingProtocol（默认
// 空）。宿主文件拷贝式播种只拷配对文件、不置键时，fetchPairingFile
// 返回 nil，minimuxer 永不启动，UDID 必失败。客体 Documents 里
// 有配对文件时按 SS 迁移同规则置键：iOS 17.4+ 且 remote 文件在
// 用 rppairing，否则 lockdown。用户已选的协议（preferred 或
// active 且文件在）不覆盖；只补缺失/失效的键，并打日志。
static BOOL SSSeedPairingDefaults(NSString *ssDocs) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *lockdownPath = [ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"];
    NSString *remotePath = [ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"];
    BOOL hasLockdown = [fm fileExistsAtPath:lockdownPath] && [[fm attributesOfItemAtPath:lockdownPath error:nil] fileSize] > 0;
    BOOL hasRemote = [fm fileExistsAtPath:remotePath] && [[fm attributesOfItemAtPath:remotePath error:nil] fileSize] > 0;
    if (!hasLockdown && !hasRemote) {
        ZCSSLog(@"pairing defaults seed skipped: no pairing files");
        return NO;
    }
    NSString *chosen = nil;
    if (@available(iOS 17.4, *)) {
        chosen = hasRemote ? @"rppairing" : @"lockdown";
    } else {
        chosen = hasLockdown ? @"lockdown" : @"rppairing";
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *preferred = [defaults stringForKey:@"preferredPairingProtocol"];
    BOOL preferredUsable = ([preferred isEqualToString:@"lockdown"] && hasLockdown) ||
                           ([preferred isEqualToString:@"rppairing"] && hasRemote);
    NSString *active = [defaults stringForKey:@"activePairingProtocol"];
    BOOL activeUsable = ([active isEqualToString:@"lockdown"] && hasLockdown) ||
                        ([active isEqualToString:@"rppairing"] && hasRemote);
    BOOL seededReset = NO;
    BOOL seededProtocol = NO;
    if ([defaults boolForKey:@"isPairingReset"]) {
        [defaults setBool:NO forKey:@"isPairingReset"];
        seededReset = YES;
    }
    if (!preferredUsable && !activeUsable) {
        [defaults setObject:chosen forKey:@"activePairingProtocol"];
        seededProtocol = YES;
    }
    if (seededReset || seededProtocol) {
        [defaults synchronize];
    }
    ZCSSLog([NSString stringWithFormat:@"pairing defaults seeded reset=%d protocol=%@ preferred=%@ active=%@ changed=%d",
        seededReset ? 0 : ([defaults boolForKey:@"isPairingReset"] ? 1 : 0),
        [defaults stringForKey:@"activePairingProtocol"] ?: @"(none)",
        preferred ?: @"(none)", active ?: @"(none)",
        (seededReset || seededProtocol) ? 1 : 0]);
    return seededReset || seededProtocol;
}

// SideJITServer 开关播种（2.0.0.12）：SS 启动序列的 JIT 检查在
// 开关关闭时跑 Bonjour 发现 → getaddrinfo 回退 → HTTP 探测；
// 2.0.0.10/11 真机每次 SS 启动都在第二轮 Bonjour 超时后、
// getaddrinfo/探测窗口内整进程死亡（ZCSS-cccc61e6.log 五次
// 启动同型），续签被堵死。ZC 客体里没有局域网 SideJITServer
// 可发现，JIT 由 ZC/StikDebug/minimuxer 直连负责，这条发现链
// 纯属风险面。键缺失时播种为开启（跳过启动发现）；用户在 SS
// 设置里明确关过的不覆盖。签名链不碰，只写客体 defaults。
static void SSSeedSideJITDefaults(void) {
    // SS 的设置键走共享 App Group 域（AltStoreCore 的
    // UserDefaults.shared），只写标准域它读不到（2.0.0.12
    // 真机 Bonjour 照跑）。两个域都补：任一域已有键（用户
    // 在 SS 设置里明确选过）就不覆盖。
    NSUserDefaults *standard = NSUserDefaults.standardUserDefaults;
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    BOOL seeded = NO;
    for (NSString *key in @[@"isSideJITServerEnabled", @"sidejitenable"]) {
        // Per-domain seeding (2.0.0.14): the earlier
        // both-missing rule never filled the shared domain
        // once the standard domain had a value, so the two
        // domains disagreed. An explicit value in either
        // domain wins and mirrors to the other; only a key
        // missing everywhere seeds to enabled.
        id standardValue = [standard objectForKey:key];
        id sharedValue = [shared objectForKey:key];
        if (standardValue && !sharedValue) {
            [shared setObject:standardValue forKey:key];
            seeded = YES;
        } else if (!standardValue && sharedValue) {
            [standard setObject:sharedValue forKey:key];
            seeded = YES;
        } else if (!standardValue && !sharedValue) {
            [standard setBool:YES forKey:key];
            [shared setBool:YES forKey:key];
            seeded = YES;
        }
    }
    if (seeded) {
        [standard synchronize];
        [shared synchronize];
    }
    ZCSSLog([NSString stringWithFormat:@"sidejit defaults seeded=%d shared=%d standard=%d",
        seeded ? 1 : 0,
        [shared boolForKey:@"isSideJITServerEnabled"] ? 1 : 0,
        [standard boolForKey:@"isSideJITServerEnabled"] ? 1 : 0]);
}

// 配对文件签名：两个配对文件的存在/大小/修改时间拼成一串，驻留
// 监听靠它判断「文件变了」而不是被目录里其它文件的写入惊动。
static NSString *SSPairingFilesSignature(NSString *ssDocs) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableString *signature = [NSMutableString string];
    for (NSString *name in @[@"PairingFile_Lockdown.plist", @"PairingFile_RemoteRP.plist"]) {
        NSString *path = [ssDocs stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (attrs) {
            [signature appendFormat:@"%@:%llu:%.3f;", name,
                [attrs fileSize], [[attrs fileModificationDate] timeIntervalSince1970]];
        } else {
            [signature appendFormat:@"%@:absent;", name];
        }
    }
    return signature;
}

static NSString *SSLastPairingSignature = nil;
static NSTimeInterval SSLastBootTriggerTime = 0;
static dispatch_source_t SSPairingWatchSource = nil;
static BOOL SSPairingRecheckScheduled = NO;

// Swift 方法调用跳板：AppBootManager.performBootSequence 是纯
// Swift 方法（ObjC 运行时无此 selector，真机二进制已核实），
// 调用约定为 self 在 x20。跳板保存全部被调用方保存寄存器后
// 置 x20 再跳 IMP，IMP 与实例的真伪由 Swift 垫片在调用前
// 逐项核验（类型解析 + 指令字 + isa），核验不过绝不调用。
void SSCallSwiftSelfMethod(void *imp, void *selfPtr) {
    __asm__ volatile(
        "stp x19, x20, [sp, #-0xa0]!\n"
        "stp x21, x22, [sp, #0x10]\n"
        "stp x23, x24, [sp, #0x20]\n"
        "stp x25, x26, [sp, #0x30]\n"
        "stp x27, x28, [sp, #0x40]\n"
        "stp x29, x30, [sp, #0x50]\n"
        "stp d8, d9, [sp, #0x60]\n"
        "stp d10, d11, [sp, #0x70]\n"
        "stp d12, d13, [sp, #0x80]\n"
        "stp d14, d15, [sp, #0x90]\n"
        "mov x20, %1\n"
        "blr %0\n"
        "ldp d14, d15, [sp, #0x90]\n"
        "ldp d12, d13, [sp, #0x80]\n"
        "ldp d10, d11, [sp, #0x70]\n"
        "ldp d8, d9, [sp, #0x60]\n"
        "ldp x29, x30, [sp, #0x50]\n"
        "ldp x27, x28, [sp, #0x40]\n"
        "ldp x25, x26, [sp, #0x30]\n"
        "ldp x23, x24, [sp, #0x20]\n"
        "ldp x21, x22, [sp, #0x10]\n"
        "ldp x19, x20, [sp], #0xa0\n"
        :
        : "r"(imp), "r"(selfPtr)
        : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7",
          "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15",
          "x16", "x17", "x18", "x30",
          "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
          "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
          "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31",
          "memory", "cc");
}

// 触发 SS 启动序列：优先 ObjC 可见路径（未来 SS 若把方法
// 暴露给 ObjC 运行时，这里直接命中），否则走 Swift 垫片
// （SSBootShim，SideStoreClient.swift）。两路都缺失则记日志，
// 靠下次 SS 启动的播种兜底，绝不硬闯。2 秒内只触发一次，
// 防目录事件风暴反复拉起启动序列。
static void SSRequestSideStoreBoot(NSString *reason) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - SSLastBootTriggerTime < 2.0) {
        ZCSSLog([NSString stringWithFormat:@"boot trigger debounced reason=%@", reason]);
        return;
    }
    SSLastBootTriggerTime = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        Class bootClass = NSClassFromString(@"SideStore.AppBootManager") ?: PrivClass(AppBootManager);
        id shared = nil;
        if (bootClass && [bootClass respondsToSelector:@selector(shared)]) {
            shared = [bootClass performSelector:@selector(shared)];
        }
        if (shared && [shared respondsToSelector:@selector(performBootSequence)]) {
            [shared performSelector:@selector(performBootSequence)];
            ZCSSLog([NSString stringWithFormat:@"boot trigger via ObjC performBootSequence reason=%@", reason]);
            return;
        }
        Class shimClass = PrivClass(SSBootShim);
        if (shimClass && [shimClass respondsToSelector:@selector(triggerBoot)]) {
            NSString *result = [shimClass performSelector:@selector(triggerBoot)];
            ZCSSLog([NSString stringWithFormat:@"boot trigger via Swift shim reason=%@ result=%@", reason, result ?: @"(nil)"]);
            return;
        }
        ZCSSLog([NSString stringWithFormat:@"boot trigger unavailable (no ObjC selector, no Swift shim) reason=%@, relying on next SS start", reason]);
    });
}

static void SSScheduleKeepaliveStopAfterPairing(void);

// 配对文件变化后的复检：签名变了才重播种；播种改了键、或签名
// 显示新配对文件出现时触发启动序列（minimuxer 在启动序列里
// 拉起）。签名没变直接返回，目录里其它文件写入不惊动启动。
static void SSRecheckPairingFiles(NSString *reason) {
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *signature = SSPairingFilesSignature(ssDocs);
    if (SSLastPairingSignature && [signature isEqualToString:SSLastPairingSignature]) {
        return;
    }
    BOOL hadPairingBefore = SSLastPairingSignature && ![SSLastPairingSignature containsString:@":absent;PairingFile_RemoteRP.plist:absent;"];
    SSLastPairingSignature = [signature copy];
    ZCSSLog([NSString stringWithFormat:@"pairing files changed reason=%@ signature=%@", reason, signature]);
    // A re-pair lands here first (2.0.0.14): publish the UDID
    // it leaves, off the main thread, instead of polling the
    // keychain on a repeating timer.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        ZCPublishDeviceUDID();
    });
    BOOL changed = SSSeedPairingDefaults(ssDocs);
    BOOL hasPairingNow = ![signature containsString:@":absent;PairingFile_RemoteRP.plist:absent;"];
    if (hasPairingNow) {
        SSScheduleKeepaliveStopAfterPairing();
    }
    if (changed || (hasPairingNow && !hadPairingBefore)) {
        SSRequestSideStoreBoot(reason);
    } else {
        ZCSSLog([NSString stringWithFormat:@"pairing recheck: no boot needed changed=%d hasPairing=%d", changed, hasPairingNow]);
    }
}

static void SSSchedulePairingRecheck(NSString *reason) {
    if (SSPairingRecheckScheduled) {
        return;
    }
    SSPairingRecheckScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SSPairingRecheckScheduled = NO;
        SSRecheckPairingFiles(reason);
    });
}

// 驻留配对监听：无线配对在系统设置里完成，PairingFile_RemoteRP
// 在 SS 运行中途落盘，只在启动时播种一次的话 minimuxer 永不
// 启动（真机已证）。SS 前台期间监听 Documents 目录变化并在
// 回到前台时复检，变化即重播种 + 触发启动序列。
static void SSInstallPairingWatcher(void) {
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    SSLastPairingSignature = [SSPairingFilesSignature(ssDocs) copy];
    int fd = open(ssDocs.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) {
        ZCSSLog(@"pairing watcher: open Documents failed, relying on foreground rechecks");
    } else {
        SSPairingWatchSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
            DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_ATTRIB,
            dispatch_get_main_queue());
        dispatch_source_set_event_handler(SSPairingWatchSource, ^{
            SSSchedulePairingRecheck(@"documents-vnode");
        });
        dispatch_source_set_cancel_handler(SSPairingWatchSource, ^{
            close(fd);
        });
        dispatch_resume(SSPairingWatchSource);
        ZCSSLog([NSString stringWithFormat:@"pairing watcher installed signature=%@", SSLastPairingSignature]);
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SSSchedulePairingRecheck(@"did-become-active");
    }];
    [center addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SSSchedulePairingRecheck(@"scene-activated");
    }];
}

// SS 日志汇入：SS 的 debugLog 走 Swift print（stdout），客体里无
// 人接收，真机排查只能靠 ZCSS.log。把 stdout/stderr 接到管道，
// 逐行转写进 ZCSS.log（[SS] 前缀），配对/minimuxer 事件一眼可判。
// 功耗收敛（2.0.0.6）：诊断关键行全量保留；普通 debug 行在源头
// 限流合并——重复行计数、每 5 秒最多 30 行、超额丢弃并定期汇总，
// SS 静置时日志管道不再持续唤醒写者。
static BOOL SSLogLineIsImportant(NSString *line) {
    NSString *lower = line.lowercaseString;
    for (NSString *keyword in @[@"error", @"fail", @"exception", @"crash", @"pair", @"minimuxer",
                                @"anisette", @"sign", @"install", @"refresh", @"session", @"expired",
                                @"vpn", @"udid", @"ssl", @"tls", @"certificate", @"provisioning",
                                @"warning", @"denied", @"timeout"]) {
        if ([lower containsString:keyword]) {
            return YES;
        }
    }
    return NO;
}

static void SSLogCapturedLine(NSString *line) {
    // Only the capture thread calls this, serially.
    static NSString *lastDebugLine = nil;
    static NSUInteger debugRepeatCount = 0;
    static NSTimeInterval windowStart = 0;
    static NSUInteger windowCount = 0;
    static NSUInteger droppedCount = 0;
    static NSTimeInterval lastDropSummary = 0;

    if (SSLogLineIsImportant(line)) {
        if (debugRepeatCount > 0) {
            ZCSSLog([NSString stringWithFormat:@"[SS] (previous debug line repeated %lu times)", (unsigned long)debugRepeatCount]);
            debugRepeatCount = 0;
        }
        ZCSSLog([NSString stringWithFormat:@"[SS] %@", line]);
        return;
    }
    if ([line isEqualToString:lastDebugLine]) {
        debugRepeatCount++;
        if (debugRepeatCount >= 100) {
            ZCSSLog([NSString stringWithFormat:@"[SS] (previous debug line repeated %lu times)", (unsigned long)debugRepeatCount]);
            debugRepeatCount = 0;
        }
        return;
    }
    if (debugRepeatCount > 0) {
        ZCSSLog([NSString stringWithFormat:@"[SS] (previous debug line repeated %lu times)", (unsigned long)debugRepeatCount]);
        debugRepeatCount = 0;
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - windowStart > 5) {
        windowStart = now;
        windowCount = 0;
    }
    if (windowCount >= 30) {
        droppedCount++;
        if (now - lastDropSummary > 30) {
            ZCSSLog([NSString stringWithFormat:@"[SS] debug log throttled: %lu lines dropped", (unsigned long)droppedCount]);
            droppedCount = 0;
            lastDropSummary = now;
        }
        return;
    }
    windowCount++;
    lastDebugLine = [line copy];
    ZCSSLog([NSString stringWithFormat:@"[SS] %@", line]);
}

static void SSStartLogCapture(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int pipefd[2];
        if (pipe(pipefd) != 0) {
            ZCSSLog(@"log capture: pipe failed, SS logs not merged");
            return;
        }
        int readFD = pipefd[0];
        int writeFD = pipefd[1];
        if (dup2(writeFD, STDOUT_FILENO) < 0 || dup2(writeFD, STDERR_FILENO) < 0) {
            ZCSSLog(@"log capture: dup2 failed, SS logs not merged");
            close(readFD);
            close(writeFD);
            return;
        }
        close(writeFD);
        setvbuf(stdout, NULL, _IOLBF, 0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            FILE *stream = fdopen(readFD, "r");
            if (!stream) {
                return;
            }
            char buffer[4096];
            NSMutableString *pending = [NSMutableString string];
            while (fgets(buffer, sizeof(buffer), stream)) {
                // SS/minimuxer 输出按 UTF-8 处理；非 UTF-8 字节
                // 不能让 @(buffer) 在捕获线程抛异常带崩进程，
                // 退到 Latin-1 逐字节保留。
                NSString *chunk = [[NSString alloc] initWithBytes:buffer length:strlen(buffer) encoding:NSUTF8StringEncoding]
                    ?: [[NSString alloc] initWithBytes:buffer length:strlen(buffer) encoding:NSISOLatin1StringEncoding];
                if (chunk) {
                    [pending appendString:chunk];
                }
                NSRange newline;
                while ((newline = [pending rangeOfString:@"\n"]).location != NSNotFound) {
                    NSString *line = [pending substringToIndex:newline.location];
                    [pending deleteCharactersInRange:NSMakeRange(0, NSMaxRange(newline))];
                    if (line.length > 0 && ![line containsString:@"[ZCSS]"]) {
                        SSLogCapturedLine(line);
                    }
                }
                if (pending.length > 8192) {
                    SSLogCapturedLine([pending copy]);
                    [pending setString:@""];
                }
            }
            fclose(stream);
        });
        ZCSSLog(@"log capture: SS stdout/stderr merged into ZCSS.log");
    });
}

// 配对保活：无线配对要切到系统设置输密码，SS 客体进程进后台后
// 若被挂起，配对监听冻结、握手超时。保活只服务配对握手本身，
// 门控启动：配对文件缺失或 isPairingReset 时才启动，配对文件
// 落盘后 60 秒自动停，硬上限 10 分钟，回前台即释放；停止时停
// 播放器并停用音频会话。配对已完成的用户进后台完全不保活，
// 进程正常挂起（省电审计 P0，Jonny 2026-12-18 同意）。
static UIBackgroundTaskIdentifier SSPairingKeepaliveTask; // set to UIBackgroundTaskInvalid at install
static AVAudioPlayer *SSPairingKeepalivePlayer = nil;
static NSUInteger SSPairingKeepaliveGeneration = 0;
static BOOL SSPairingKeepaliveStopScheduled = NO;

static BOOL SSPairingNeedsKeepalive(void) {
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL hasPairingFile = NO;
    for (NSString *name in @[@"PairingFile_Lockdown.plist", @"PairingFile_RemoteRP.plist"]) {
        NSString *path = [ssDocs stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:path] && [[fm attributesOfItemAtPath:path error:nil] fileSize] > 0) {
            hasPairingFile = YES;
            break;
        }
    }
    BOOL pairingReset = [NSUserDefaults.standardUserDefaults boolForKey:@"isPairingReset"];
    return !hasPairingFile || pairingReset;
}

static NSData *SSSilentWAVData(void) {
    // 0.5 秒 8kHz 单声道 16 位静音，循环播放持有进程。
    uint32_t sampleRate = 8000;
    uint32_t samples = sampleRate / 2;
    uint32_t dataSize = samples * 2;
    NSMutableData *data = [NSMutableData dataWithCapacity:44 + dataSize];
    [data appendBytes:"RIFF" length:4];
    uint32_t riffSize = 36 + dataSize;
    [data appendBytes:&riffSize length:4];
    [data appendBytes:"WAVE" length:4];
    [data appendBytes:"fmt " length:4];
    uint32_t fmtSize = 16;
    [data appendBytes:&fmtSize length:4];
    uint16_t audioFormat = 1;
    [data appendBytes:&audioFormat length:2];
    uint16_t channels = 1;
    [data appendBytes:&channels length:2];
    [data appendBytes:&sampleRate length:4];
    uint32_t byteRate = sampleRate * 2;
    [data appendBytes:&byteRate length:4];
    uint16_t blockAlign = 2;
    [data appendBytes:&blockAlign length:2];
    uint16_t bitsPerSample = 16;
    [data appendBytes:&bitsPerSample length:2];
    [data appendBytes:"data" length:4];
    [data appendBytes:&dataSize length:4];
    [data increaseLengthBy:dataSize];
    return data;
}

static void SSStopPairingKeepaliveWithReason(NSString *reason) {
    SSPairingKeepaliveGeneration++;
    SSPairingKeepaliveStopScheduled = NO;
    BOOL wasActive = SSPairingKeepalivePlayer != nil || SSPairingKeepaliveTask != UIBackgroundTaskInvalid;
    [SSPairingKeepalivePlayer stop];
    SSPairingKeepalivePlayer = nil;
    if (wasActive) {
        NSError *deactivateError = nil;
        [AVAudioSession.sharedInstance setActive:NO error:&deactivateError];
    }
    if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:SSPairingKeepaliveTask];
        SSPairingKeepaliveTask = UIBackgroundTaskInvalid;
    }
    if (wasActive) {
        ZCSSLog([NSString stringWithFormat:@"pairing keepalive stopped reason=%@", reason]);
    }
}

static void SSStartPairingKeepalive(void) {
    if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
        return;
    }
    if (!SSPairingNeedsKeepalive()) {
        ZCSSLog(@"pairing keepalive skipped: pairing complete");
        return;
    }
    UIApplication *app = UIApplication.sharedApplication;
    SSPairingKeepaliveTask = [app beginBackgroundTaskWithName:@"ZC SideStore pairing keepalive" expirationHandler:^{
        ZCSSLog(@"pairing keepalive: background task expiring");
        SSStopPairingKeepaliveWithReason(@"task-expiring");
    }];
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *sessionError = nil;
    [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&sessionError];
    BOOL activated = [session setActive:YES error:&sessionError];
    NSError *playerError = nil;
    SSPairingKeepalivePlayer = [[AVAudioPlayer alloc] initWithData:SSSilentWAVData() error:&playerError];
    SSPairingKeepalivePlayer.numberOfLoops = -1;
    SSPairingKeepalivePlayer.volume = 0.01;
    BOOL playing = [SSPairingKeepalivePlayer play];
    ZCSSLog([NSString stringWithFormat:@"pairing keepalive started task=%lu session=%d playing=%d err=%@",
        (unsigned long)SSPairingKeepaliveTask, activated, playing,
        playerError.localizedDescription ?: sessionError.localizedDescription ?: @"(null)"]);
    NSUInteger generation = ++SSPairingKeepaliveGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation == SSPairingKeepaliveGeneration) {
            SSStopPairingKeepaliveWithReason(@"hard-cap-600s");
        }
    });
}

static void SSStopPairingKeepalive(void) {
    SSStopPairingKeepaliveWithReason(@"foreground");
}

// 配对文件落盘后延迟 60 秒停保活：给握手收尾留余量，之后进
// 后台不再续跑。触发时复检门控，配对又被重置则继续保活。
static void SSScheduleKeepaliveStopAfterPairing(void) {
    if (SSPairingKeepaliveTask == UIBackgroundTaskInvalid || SSPairingKeepaliveStopScheduled) {
        return;
    }
    SSPairingKeepaliveStopScheduled = YES;
    NSUInteger generation = SSPairingKeepaliveGeneration;
    ZCSSLog(@"pairing keepalive: pairing file present, stop scheduled in 60s");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SSPairingKeepaliveStopScheduled = NO;
        if (generation != SSPairingKeepaliveGeneration) {
            return;
        }
        if (SSPairingNeedsKeepalive()) {
            ZCSSLog(@"pairing keepalive: stop cancelled, pairing needed again");
            return;
        }
        SSStopPairingKeepaliveWithReason(@"pairing-complete-60s");
    });
}

static void SSInstallPairingKeepalive(void) {
    SSPairingKeepaliveTask = UIBackgroundTaskInvalid;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        ZCSSLog(@"app entered background (SS guest)");
        SSStartPairingKeepalive();
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        ZCSSLog(@"app will enter foreground (SS guest)");
        SSStopPairingKeepalive();
    }];
}

// 启动前检：确认框架 Info.plist 无 ALTAppGroups（构建期已剥离，
// 这里留痕）、App Group 可达、预期存储文件状态；损坏的旧存储
// 挪走，避免 loadPersistentStores 因坏库失败。存储主路径是
// App Group 容器的 Database/SideStore.sqlite（现行库名，
// AltStore.sqlite 为旧库名一并检查），客体 Application
// Support 下的同名文件一并检查（旧路径残留）。
static void SSPreflightStoreCheck(void) {
    NSBundle *mainBundle = NSBundle.mainBundle;
    id altAppGroups = [mainBundle objectForInfoDictionaryKey:@"ALTAppGroups"];
    NSString *groupID = LCSharedUtils.appGroupID;
    NSURL *groupURL = groupID.length ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID] : nil;
    ZCSSLog([NSString stringWithFormat:@"preflight mainBundle=%@ ALTAppGroups=%@ group=%@ groupURL=%@ home=%@",
        mainBundle.bundlePath, altAppGroups ?: @"(absent)", groupID ?: @"(nil)", groupURL.path ?: @"(nil)", NSHomeDirectory()]);

    // 自刷新宿主注册前检：SideStore 的 DatabaseManager.prepareDatabase
    // 以 activeBundle（宿主包）注册「自己」，宿主包缺描述文件会直接
    // 抛 invalidApp。这里把认领结果与描述文件状态写进日志，真机一
    // 眼可判自刷新链路是否就绪。
    NSBundle *activeBundle = [NSBundle respondsToSelector:@selector(activeBundle)]
        ? [NSBundle performSelector:@selector(activeBundle)] : nil;
    NSString *claimedID = [NSBundle respondsToSelector:@selector(appbundleIdentifier)]
        ? [NSBundle performSelector:@selector(appbundleIdentifier)] : nil;
    NSString *profilePath = activeBundle
        ? [activeBundle.bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"] : nil;
    ZCSSLog([NSString stringWithFormat:@"preflight hostRegistration activeBundle=%@ id=%@ claim=%@ profile=%@",
        activeBundle.bundlePath ?: @"(nil)", activeBundle.bundleIdentifier ?: @"(nil)",
        claimedID ?: @"(nil)",
        profilePath && [NSFileManager.defaultManager fileExistsAtPath:profilePath] ? @"present" : @"MISSING"]);

    // UDID 前检：SideStore 经 minimuxer 向 lockdown 取 UDID，前提是
    // 客体 Documents 里有配对文件且 LocalDevVPN 回环可达。配对文件
    // 缺失时 fetchUDID 直接报 unknownUDID，这里把三个配对文件名
    // 的存在状态写进日志，真机一眼可判 UDID 链路卡在哪一步。
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    ZCSSLog([NSString stringWithFormat:@"preflight pairing lockdown=%@ remote=%@ legacy=%@ docs=%@",
        [NSFileManager.defaultManager fileExistsAtPath:[ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"]] ? @"present" : @"MISSING",
        [NSFileManager.defaultManager fileExistsAtPath:[ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"]] ? @"present" : @"MISSING",
        [NSFileManager.defaultManager fileExistsAtPath:[ssDocs stringByAppendingPathComponent:@"ALTPairingFile.mobiledevicepairing"]] ? @"present" : @"MISSING",
        ssDocs]);
    SSSeedPairingDefaults(ssDocs);
    SSSeedSideJITDefaults();

    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    // 现行库名 SideStore.sqlite 在前，旧库名 AltStore.sqlite
    // 在后（2.0.0.67：只查旧库名时真机日志 stores 为空）。
    for (NSString *storeName in @[@"SideStore.sqlite", @"AltStore.sqlite"]) {
        if (groupURL) {
            [candidates addObject:[[groupURL.path stringByAppendingPathComponent:@"Database"] stringByAppendingPathComponent:storeName]];
        }
        [candidates addObject:[[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"] stringByAppendingPathComponent:storeName]];
    }

    for (NSString *storePath in candidates) {
        if (![fm fileExistsAtPath:storePath]) {
            ZCSSLog([NSString stringWithFormat:@"preflight store absent (fresh): %@", storePath]);
            continue;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:storePath error:nil];
        NSError *metaError = nil;
        NSDictionary *metadata = [NSPersistentStoreCoordinator metadataForPersistentStoreOfType:NSSQLiteStoreType URL:[NSURL fileURLWithPath:storePath] options:nil error:&metaError];
        ZCSSLog([NSString stringWithFormat:@"preflight store exists size=%@ metadata=%@ metaError=%@ path=%@", attrs[NSFileSize], metadata ? @"ok" : @"nil", metaError ? metaError.localizedDescription : @"(null)", storePath]);
        if (!metadata) {
            NSString *bakPath = [storePath stringByAppendingFormat:@".bak-%@", [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]]];
            NSError *moveError = nil;
            BOOL moved = [fm moveItemAtPath:storePath toPath:bakPath error:&moveError];
            // WAL 附属文件一并挪走，避免新库读到旧 wal。
            for (NSString *suffix in @[@"-wal", @"-shm"]) {
                NSString *side = [storePath stringByAppendingString:suffix];
                if ([fm fileExistsAtPath:side]) {
                    [fm moveItemAtPath:side toPath:[bakPath stringByAppendingString:suffix] error:nil];
                }
            }
            ZCSSLog([NSString stringWithFormat:@"preflight corrupt store moved=%d to=%@ err=%@", moved, bakPath, moveError ? moveError.localizedDescription : @"(null)"]);
        }
    }
}


#pragma mark - Anisette status header

/// A connection status header for SideStore's Anisette Servers page,
/// in the spirit of AltStore's Remote AltServer page: a colored dot,
/// the state, and a line saying what it means. SideStore itself is
/// untouched; the header lives inside the list's scroll content,
/// above "Available Servers", and probes the selected server's
/// /v3/client_info, the same
/// lightweight endpoint SideStore's own Client Config page uses.

static const NSInteger SSAnisetteHeaderTag = 0x5A434E41; // "ZCNA"

/// AltStore's Remote AltServer status section, ported from
/// RemoteAltServerView.swift (Jonny-Zhou/AltStore, classic):
/// "Status" on the left, the state text and its dot on the
/// right, and the section footer line below. The row itself
/// is a full capsule (2.0.0.16), as wide as the server list
/// card under it. No Retry button: AltStore refreshes on
/// appear and on selection change only.
@interface SSAnisetteStatusHeader : UIView
@property (nonatomic) UIView *card;
@property (nonatomic) UIView *dot;
@property (nonatomic) UILabel *stateLabel;
@property (nonatomic) UILabel *detailLabel;
@property (nonatomic, copy) NSString *probedURL;
@property (nonatomic, copy) void (^heightChanged)(void);
@property (nonatomic) NSLayoutConstraint *statusLeadingConstraint;
@property (nonatomic) NSLayoutConstraint *dotTrailingConstraint;
- (CGFloat)preferredHeightForWidth:(CGFloat)width;
/// Lines the row up with the server rows below: "Status"
/// starts where the server names start, and the state and
/// its dot end where the latency values end. Both x's are
/// in window coordinates, measured off a live row.
- (void)alignToNameX:(CGFloat)nameX latencyRightX:(CGFloat)latencyRightX;
@end

@implementation SSAnisetteStatusHeader

- (instancetype)init {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;

    // The row as one capsule (2.0.0.16): secondary grouped
    // background, fully rounded ends, 16pt section margins
    // so it lines up with the server list card below, 44pt
    // tall.
    self.card = [[UIView alloc] init];
    self.card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.card.layer.cornerRadius = 22;
    self.card.layer.cornerCurve = kCACornerCurveContinuous;
    self.card.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.card];

    UILabel *statusLabel = [[UILabel alloc] init];
    statusLabel.text = @"Status";
    statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    statusLabel.textColor = UIColor.labelColor;
    statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.card addSubview:statusLabel];

    // LabeledContent value: body text in secondary color, then
    // circle.fill at caption size (12pt), 8pt HStack spacing.
    self.stateLabel = [[UILabel alloc] init];
    self.stateLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.stateLabel.textColor = UIColor.secondaryLabelColor;
    self.stateLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.card addSubview:self.stateLabel];

    self.dot = [[UIView alloc] init];
    self.dot.layer.cornerRadius = 6;
    self.dot.backgroundColor = UIColor.systemGrayColor;
    self.dot.translatesAutoresizingMaskIntoConstraints = NO;
    [self.card addSubview:self.dot];

    // Section footer: footnote, secondary, aligned with the
    // card's text inset (16 section margin + 16 row inset).
    self.detailLabel = [[UILabel alloc] init];
    self.detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.detailLabel.textColor = UIColor.secondaryLabelColor;
    self.detailLabel.numberOfLines = 0;
    self.detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.detailLabel];

    self.statusLeadingConstraint = [statusLabel.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:16];
    self.dotTrailingConstraint = [self.dot.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor constant:-24];
    [NSLayoutConstraint activateConstraints:@[
        [self.card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
        [self.card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
        [self.card.topAnchor constraintEqualToAnchor:self.topAnchor constant:12],
        [self.card.heightAnchor constraintEqualToConstant:44],
        self.statusLeadingConstraint,
        [statusLabel.centerYAnchor constraintEqualToAnchor:self.card.centerYAnchor],
        [self.dot.widthAnchor constraintEqualToConstant:12],
        [self.dot.heightAnchor constraintEqualToConstant:12],
        // The state and its dot sit a little further in from
        // the capsule's right end (2.0.0.16); the sweep then
        // lines them up with the latency column below.
        self.dotTrailingConstraint,
        [self.dot.centerYAnchor constraintEqualToAnchor:self.card.centerYAnchor],
        [self.stateLabel.trailingAnchor constraintEqualToAnchor:self.dot.leadingAnchor constant:-8],
        [self.stateLabel.centerYAnchor constraintEqualToAnchor:self.card.centerYAnchor],
        [self.stateLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:statusLabel.trailingAnchor constant:8],
        [self.detailLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:32],
        [self.detailLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-32],
        [self.detailLabel.topAnchor constraintEqualToAnchor:self.card.bottomAnchor constant:6],
    ]];
    return self;
}

- (CGFloat)preferredHeightForWidth:(CGFloat)width {
    CGFloat footerWidth = MAX(width - 64, 1);
    CGRect footerRect = [self.detailLabel.text ?: @"" boundingRectWithSize:CGSizeMake(footerWidth, CGFLOAT_MAX)
                                                                    options:NSStringDrawingUsesLineFragmentOrigin
                                                                 attributes:@{NSFontAttributeName: self.detailLabel.font}
                                                                    context:nil];
    // 12 top + 44 card + 6 footer gap + footer + 10 section spacing
    return 12 + 44 + 6 + ceil(footerRect.size.height) + 10;
}

- (void)alignToNameX:(CGFloat)nameX latencyRightX:(CGFloat)latencyRightX {
    if (!self.window) {
        return;
    }
    CGRect cardFrame = [self.card convertRect:self.card.bounds toView:nil];
    if (CGRectIsEmpty(cardFrame)) {
        return;
    }
    CGFloat leading = nameX - CGRectGetMinX(cardFrame);
    CGFloat trailing = CGRectGetMaxX(cardFrame) - latencyRightX;
    // Only sane readings move the row; a wild measurement
    // (a cell mid-layout) leaves the defaults standing.
    if (leading >= 8 && leading <= 96) {
        self.statusLeadingConstraint.constant = leading;
    }
    if (trailing >= 8 && trailing <= 96) {
        self.dotTrailingConstraint.constant = -trailing;
    }
}

- (void)setState:(NSString *)state color:(UIColor *)color detail:(NSString *)detail checking:(BOOL)checking {
    self.stateLabel.text = state;
    self.dot.backgroundColor = color;
    self.detailLabel.text = detail;
    if (self.heightChanged) {
        self.heightChanged();
    }
}

- (void)probe {
    // Power convergence (2.0.0.6): probe only while the Anisette
    // page is actually on screen and the app is active. Off-screen
    // headers (kept alive by the weak registry) never probe.
    if (!self.window || self.hidden || self.alpha < 0.01 ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"useOnDeviceAnisette"]) {
        self.probedURL = nil;
        [self setState:@"On-Device" color:UIColor.systemBlueColor
                detail:@"Anisette data is generated on this device." checking:NO];
        return;
    }
    NSString *server = [defaults stringForKey:@"menuAnisetteURL"] ?: @"";
    if (server.length == 0) {
        self.probedURL = nil;
        [self setState:@"Not Connected" color:UIColor.systemRedColor
                detail:@"Pick a server below to fetch anisette data." checking:NO];
        return;
    }
    self.probedURL = server;
    NSString *host = [NSURL URLWithString:server].host ?: server;
    // 同一服务器 15 分钟内的探针结果直接复用（功耗审计 P3，
    // 2.0.0.6 延长）：切页回来不再重复发请求。无 Retry 按钮
    // （AltStore 同样没有），状态只在进页与切换服务器时刷新。
    static NSMutableDictionary<NSString *, NSDictionary *> *probeCache = nil;
    if (!probeCache) {
        probeCache = [NSMutableDictionary dictionary];
    }
    NSDictionary *cached = probeCache[server];
    if (cached && [[NSDate date] timeIntervalSinceDate:cached[@"date"]] < 900) {
        [self setState:cached[@"state"] color:cached[@"color"] detail:cached[@"detail"] checking:NO];
        ZCSSLog([NSString stringWithFormat:@"anisette probe %@ cached", host]);
        return;
    }
    [self setState:@"Checking" color:UIColor.systemGrayColor
            detail:[NSString stringWithFormat:@"Contacting %@…", host] checking:YES];

    NSString *probeString = [server stringByAppendingString:@"/v3/client_info"];
    NSURL *probeURL = [NSURL URLWithString:probeString];
    if (!probeURL) {
        [self setState:@"Not Connected" color:UIColor.systemRedColor
                detail:[NSString stringWithFormat:@"%@ is not a valid server address.", server] checking:NO];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:probeURL];
    request.timeoutInterval = 5;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (!self || ![self.probedURL isEqualToString:server]) return;
            NSString *state = nil;
            UIColor *color = nil;
            NSString *detail = nil;
            NSString *logLine = nil;
            if (error) {
                state = @"Not Connected";
                color = UIColor.systemRedColor;
                detail = @"Turn on Wi-Fi and LocalDevVPN to connect.";
                logLine = [NSString stringWithFormat:@"anisette probe %@ failed: %@", host, error.localizedDescription];
            } else {
                NSInteger status = [(NSHTTPURLResponse *)response statusCode];
                BOOL json = data.length > 0 && [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] != nil;
                if (status >= 200 && status < 300 && json) {
                    state = @"Connected";
                    color = UIColor.systemGreenColor;
                    detail = @"The Anisette server is ready to sign apps.";
                    logLine = [NSString stringWithFormat:@"anisette probe %@ connected", host];
                } else {
                    state = @"Not Connected";
                    color = UIColor.systemRedColor;
                    detail = [NSString stringWithFormat:@"%@ answered with HTTP %ld instead of anisette data.", host, (long)status];
                    logLine = [NSString stringWithFormat:@"anisette probe %@ HTTP %ld", host, (long)status];
                }
            }
            [self setState:state color:color detail:detail checking:NO];
            probeCache[server] = @{@"date": [NSDate date], @"state": state, @"color": color, @"detail": detail};
            ZCSSLog(logLine);
        });
    }] resume];
}

@end

static void (*SSUIViewController_orig_viewWillAppear)(UIViewController *self, SEL cmd, BOOL animated) = NULL;
static void (*SSUIViewController_orig_viewDidAppear)(UIViewController *self, SEL cmd, BOOL animated) = NULL;
static NSHashTable<SSAnisetteStatusHeader *> *SSAnisetteHeaders = nil;
static NSMutableSet<NSString *> *SSAnisetteDiagLogged = nil;
static void SSAnisetteLatencySweep(UIViewController *vc, BOOL probe, BOOL force);
static void SSInstallPopGestureOnNav(UINavigationController *nav);
static void SSAnisetteLatencyStartRealignTimer(UIViewController *vc);
static void SSUIViewController_hook_viewWillDisappear(UIViewController *self, SEL cmd, BOOL animated);
static void (*SSUIViewController_orig_viewWillDisappear)(UIViewController *self, SEL cmd, BOOL animated);

// 递归收集视图层级里的 UILabel 文本（深度与数量封顶），供
// Anisette 页识别与失败诊断用。SwiftUI 的 navigationTitle 只
// 出现在导航栏大标题 label 里、vc.title 恒 nil，单查 title
// 在真机上漏检过，所以识别必须落到 label 文本上。
static void SSCollectLabelTexts(UIView *view, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!view || depth > 12 || out.count >= 40) {
        return;
    }
    if ([view isKindOfClass:UILabel.class]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length > 0) {
            [out addObject:text];
        }
    }
    for (UIView *subview in view.subviews) {
        SSCollectLabelTexts(subview, depth + 1, out);
    }
}

static BOOL SSIsAnisetteServersPage(UIViewController *vc, BOOL logDiagnostics) {
    // Fail closed: no signal, no header. Signals, any of:
    // title names Anisette; a label in the page or the navigation
    // bar reads "Anisette Servers" / "Available Servers" (the
    // SwiftUI large title and section header); the navigation bar
    // shows an Anisette title. Label signals require a hosting
    // controller so unrelated pages mentioning servers in passing
    // stay untouched.
    //
    // Cheap signals first (功耗审计 P3): this runs on every
    // viewWillAppear/viewDidAppear of every view controller, and
    // the full page label walk is the expensive part. Title and
    // navigation bar (a small tree) settle most pages; a hosting
    // page already walked and missed is negative-cached for ten
    // minutes under its class/title/navigation identity, so
    // returning to it doesn't re-walk. The Anisette page itself
    // names Anisette in its navigation bar, so it never sits in
    // the negative cache.
    NSString *className = NSStringFromClass(vc.class);
    BOOL isHosting = [className containsString:@"HostingController"];
    NSString *title = vc.navigationItem.title ?: vc.title;
    BOOL titleHit = title && [title containsString:@"Anisette"];
    NSMutableArray<NSString *> *navLabels = [NSMutableArray array];
    if (vc.navigationController.navigationBar) {
        SSCollectLabelTexts(vc.navigationController.navigationBar, 0, navLabels);
    }
    BOOL navHit = NO;
    for (NSString *text in navLabels) {
        if ([text containsString:@"Anisette"]) {
            navHit = YES;
            break;
        }
    }
    if (titleHit || navHit) {
        return YES;
    }
    // Bisect gate (2.0.0.14): the full page label walk below
    // runs on every hosting-controller appearance, My Apps
    // included, inside the window the 2.0.0.10–13 deaths
    // occupy. The Anisette page names Anisette in its
    // navigation bar (device-verified), so title/nav signals
    // alone identify it; the walk stays off until the death
    // is attributed. A localized-title miss degrades the
    // header, never SideStore itself.
    return NO;
    if (!isHosting) {
        return NO;
    }
    static NSMutableDictionary<NSString *, NSDate *> *negativeCache = nil;
    if (!negativeCache) {
        negativeCache = [NSMutableDictionary dictionary];
    }
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@|%@", className, title ?: @"(nil)",
        [navLabels componentsJoinedByString:@"|"]];
    NSDate *missedAt = negativeCache[cacheKey];
    if (missedAt && [[NSDate date] timeIntervalSinceDate:missedAt] < 600) {
        return NO;
    }
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    if (vc.isViewLoaded) {
        SSCollectLabelTexts(vc.view, 0, labels);
    }
    BOOL labelHit = NO;
    for (NSString *text in labels) {
        if ([text containsString:@"Anisette Servers"] || [text containsString:@"Available Servers"] ||
            [text containsString:@"可用服务器"] || [text containsString:@"Anisette 服务器"]) {
            labelHit = YES;
            break;
        }
    }
    BOOL matched = labelHit;
    if (!matched) {
        if (negativeCache.count > 64) {
            [negativeCache removeAllObjects];
        }
        negativeCache[cacheKey] = [NSDate date];
    }
    if (!matched && logDiagnostics && isHosting) {
        if (!SSAnisetteDiagLogged) {
            SSAnisetteDiagLogged = [NSMutableSet set];
        }
        NSString *key = [NSString stringWithFormat:@"%@|%@|%@", className, title ?: @"(nil)", labels.firstObject ?: @"(none)"];
        if (![SSAnisetteDiagLogged containsObject:key] && SSAnisetteDiagLogged.count < 64) {
            [SSAnisetteDiagLogged addObject:key];
            NSArray<NSString *> *sample = [labels subarrayWithRange:NSMakeRange(0, MIN(labels.count, (NSUInteger)6))];
            ZCSSLog([NSString stringWithFormat:@"anisette detect miss class=%@ title=%@ navTitle=%@ labels=%@ navLabels=%@",
                className, title ?: @"(nil)", vc.navigationItem.title ?: @"(nil)",
                [sample componentsJoinedByString:@" | "],
                [navLabels componentsJoinedByString:@" | "]]);
        }
    }
    return matched;
}

static const CGFloat SSAnisetteHeaderHeight = 64;
static const void *SSAnisetteBaseInsetKey = &SSAnisetteBaseInsetKey;
static const void *SSAnisetteInsetObserverKey = &SSAnisetteInsetObserverKey;

/// Keeps the header's space reserved: SwiftUI resets a list's
/// contentInset during its own layout passes, which would slide
/// the header under the first rows. Re-assert our top inset
/// whenever it shrinks below base + header height.
@interface SSAnisetteInsetObserver : NSObject
@property (nonatomic, weak) UIScrollView *scrollView;
@property (nonatomic) CGFloat requiredTopInset;
@property (nonatomic) BOOL applying;
@end

@implementation SSAnisetteInsetObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (self.applying || !self.scrollView) {
        return;
    }
    UIEdgeInsets inset = self.scrollView.contentInset;
    if (inset.top < self.requiredTopInset - 0.5) {
        self.applying = YES;
        inset.top = self.requiredTopInset;
        self.scrollView.contentInset = inset;
        self.applying = NO;
    }
}
@end

static UIScrollView *SSFindListScrollView(UIView *root) {
    UIScrollView *best = nil;
    CGFloat bestArea = 0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([view isKindOfClass:UIScrollView.class] && view != root) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = (UIScrollView *)view;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return best;
}

static void SSAnisetteInstallOrUpdate(UIViewController *vc, BOOL probe) {
    if (!SSIsAnisetteServersPage(vc, probe)) {
        return;
    }
    // The header lives inside the list's scroll content, above
    // "Available Servers", and scrolls with it. The 2.0.0.4
    // overlay pinned to the hosting view detached from the
    // SwiftUI list (additionalSafeAreaInsets does not move it),
    // leaving the dot and Retry floating over rows.
    UIScrollView *scrollView = SSFindListScrollView(vc.view);
    if (!scrollView) {
        if (probe) {
            NSMutableArray<NSString *> *classes = [NSMutableArray array];
            for (UIView *sub in vc.view.subviews) {
                [classes addObject:NSStringFromClass(sub.class)];
            }
            ZCSSLog([NSString stringWithFormat:@"anisette status header: no scroll view found, subviews=%@", [classes componentsJoinedByString:@","]]);
        }
        return;
    }
    SSAnisetteStatusHeader *header = (SSAnisetteStatusHeader *)[scrollView viewWithTag:SSAnisetteHeaderTag];
    NSNumber *baseInsetNum = objc_getAssociatedObject(scrollView, SSAnisetteBaseInsetKey);
    CGFloat baseTopInset = baseInsetNum ? baseInsetNum.doubleValue : scrollView.contentInset.top;
    if (!baseInsetNum) {
        objc_setAssociatedObject(scrollView, SSAnisetteBaseInsetKey, @(baseTopInset), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!header) {
        header = [[SSAnisetteStatusHeader alloc] init];
        header.tag = SSAnisetteHeaderTag;
        header.translatesAutoresizingMaskIntoConstraints = NO;
        [scrollView addSubview:header];
        NSLayoutConstraint *heightConstraint = [header.heightAnchor constraintEqualToConstant:SSAnisetteHeaderHeight];
        [NSLayoutConstraint activateConstraints:@[
            [header.leadingAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.leadingAnchor],
            [header.trailingAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.trailingAnchor],
            [header.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor],
            heightConstraint,
        ]];
        SSAnisetteInsetObserver *observer = [[SSAnisetteInsetObserver alloc] init];
        observer.scrollView = scrollView;
        observer.requiredTopInset = baseTopInset + SSAnisetteHeaderHeight;
        [scrollView addObserver:observer forKeyPath:@"contentInset" options:NSKeyValueObservingOptionNew context:NULL];
        objc_setAssociatedObject(scrollView, SSAnisetteInsetObserverKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        __weak UIScrollView *weakScrollView = scrollView;
        __weak SSAnisetteStatusHeader *weakHeader = header;
        header.heightChanged = ^{
            UIScrollView *sv = weakScrollView;
            SSAnisetteStatusHeader *h = weakHeader;
            if (!sv || !h) return;
            CGFloat width = sv.bounds.size.width;
            if (width <= 0) return;
            CGFloat height = [h preferredHeightForWidth:width];
            if (fabs(heightConstraint.constant - height) < 0.5) return;
            heightConstraint.constant = height;
            SSAnisetteInsetObserver *obs = objc_getAssociatedObject(sv, SSAnisetteInsetObserverKey);
            CGFloat required = baseTopInset + height;
            obs.requiredTopInset = required;
            UIEdgeInsets inset = sv.contentInset;
            inset.top = required;
            sv.contentInset = inset;
        };
        if (!SSAnisetteHeaders) {
            SSAnisetteHeaders = [NSHashTable weakObjectsHashTable];
        }
        [SSAnisetteHeaders addObject:header];
        ZCSSLog([NSString stringWithFormat:@"anisette status header installed in scroll content class=%@ scroll=%@ baseInset=%.1f", NSStringFromClass(vc.class), NSStringFromClass(scrollView.class), baseTopInset]);
    }
    if (header.heightChanged) {
        header.heightChanged();
    }
    CGFloat requiredTopInset = baseTopInset + [header preferredHeightForWidth:scrollView.bounds.size.width];
    SSAnisetteInsetObserver *observer = objc_getAssociatedObject(scrollView, SSAnisetteInsetObserverKey);
    observer.requiredTopInset = requiredTopInset;
    UIEdgeInsets inset = scrollView.contentInset;
    if (inset.top < requiredTopInset - 0.5) {
        inset.top = requiredTopInset;
        scrollView.contentInset = inset;
    }
    if (probe) {
        [header probe];
    }
}

static void SSUIViewController_hook_viewWillAppear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSUIViewController_orig_viewWillAppear) SSUIViewController_orig_viewWillAppear(self, cmd, animated);
    SSAnisetteInstallOrUpdate(self, NO);
    SSAnisetteLatencySweep(self, NO, NO);
    // SwiftUI may set its title only after viewWillAppear; re-check
    // once the runloop settles, and again in viewDidAppear.
    __weak UIViewController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = weakSelf;
        if (vc && vc.view.window) {
            SSAnisetteInstallOrUpdate(vc, NO);
        }
    });
}

static void SSUIViewController_hook_viewDidAppear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSUIViewController_orig_viewDidAppear) SSUIViewController_orig_viewDidAppear(self, cmd, animated);
    // Navigation stacks SwiftUI creates after the
    // launch sweeps get their root swipe here
    // (2.0.0.58); installation is once per nav.
    if (self.navigationController) {
        SSInstallPopGestureOnNav(self.navigationController);
    }
    SSAnisetteInstallOrUpdate(self, YES);
    SSAnisetteLatencySweep(self, YES, NO);
    SSAnisetteLatencyStartRealignTimer(self);
    // SwiftUI rows materialize and re-layout after appear;
    // re-apply the sweep once the list settles.
    __weak UIViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *vc = weakSelf;
        if (vc && vc.view.window) {
            SSAnisetteLatencySweep(vc, YES, NO);
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *vc = weakSelf;
        if (vc && vc.view.window) {
            SSAnisetteLatencySweep(vc, NO, NO);
        }
    });
}

static void SSInstallAnisetteStatusHeader(void) {
    Method willMethod = class_getInstanceMethod(UIViewController.class, @selector(viewWillAppear:));
    Method didMethod = class_getInstanceMethod(UIViewController.class, @selector(viewDidAppear:));
    if (!willMethod || !didMethod) {
        ZCSSLog(@"UIViewController appear methods missing, anisette status header skipped");
        return;
    }
    SSUIViewController_orig_viewWillAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(willMethod);
    method_setImplementation(willMethod, (IMP)SSUIViewController_hook_viewWillAppear);
    SSUIViewController_orig_viewDidAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(didMethod);
    method_setImplementation(didMethod, (IMP)SSUIViewController_hook_viewDidAppear);
    Method disappearMethod = class_getInstanceMethod(UIViewController.class, @selector(viewWillDisappear:));
    if (disappearMethod) {
        SSUIViewController_orig_viewWillDisappear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(disappearMethod);
        method_setImplementation(disappearMethod, (IMP)SSUIViewController_hook_viewWillDisappear);
    }
    // 选中的服务器在页面可见期间被改动时立即重探，不等下次进页。
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (!SSAnisetteHeaders) {
            return;
        }
        NSString *server = [NSUserDefaults.standardUserDefaults stringForKey:@"menuAnisetteURL"] ?: @"";
        BOOL onDevice = [NSUserDefaults.standardUserDefaults boolForKey:@"useOnDeviceAnisette"];
        for (SSAnisetteStatusHeader *header in SSAnisetteHeaders.allObjects) {
            if (!header.window) {
                continue;
            }
            BOOL stale = onDevice ? (header.probedURL != nil) : ![header.probedURL isEqualToString:server];
            if (stale) {
                ZCSSLog(@"anisette defaults changed while visible, re-probing");
                [header probe];
            }
        }
    }];
    ZCSSLog([NSString stringWithFormat:@"anisette status header hooks installed liveProcess=%d", NSUserDefaults.isLiveProcess]);
}

#pragma mark - Anisette per-server latency

/// Per-server latency in the Anisette server list, ported from
/// vaeann's SideStore-native implementation (probe GET
/// /v3/client_info, 5s timeout, round-trip ms; <1000ms shows
/// "123ms", >=1000 shows "1.2s"; <=2000ms green, >2000 yellow,
/// unreachable red + "超时"). Host-side only: rows are matched by
/// the address text they already show, a 76pt status view (8pt
/// dot + caption2 monospaced-digit latency, small spinner while
/// probing) is overlaid at the row's trailing side, probes run
/// concurrently for every row on page enter with a 60s auto
/// throttle, cached results (persisted across launches) show
/// first, and tapping a row's status re-probes that row past
/// the throttle. The status view's tap recognizer runs
/// simultaneously with the row's own tap, so it never blocks
/// row selection. Latency lives on the rows only: the Status
/// header card above the list shows connection state, never a
/// latency figure (vaeann's list page has no latency header).
/// Probes only run while the page is on screen; a lightweight
/// realign sweep keeps status views attached and addressed
/// correctly through SwiftUI row reuse while the page shows.

static const NSInteger SSLatencyStatusTag = 0x5A434C41; // "ZCLA"
static NSMutableDictionary<NSString *, NSDictionary *> *SSLatencyCache = nil;
static NSMutableSet<NSString *> *SSLatencyProbing = nil;
static NSMutableArray<NSURLSessionDataTask *> *SSLatencyTasks = nil;
static NSUInteger SSLatencyGeneration = 0;
static NSTimer *SSLatencyRealignTimer = nil;

static NSString *const SSLatencyCacheDefaultsKey = @"ZCAnisetteLatencyCache";

static void SSLatencyLoadCacheIfNeeded(void) {
    if (SSLatencyCache) {
        return;
    }
    SSLatencyCache = [NSMutableDictionary dictionary];
    SSLatencyProbing = [NSMutableSet set];
    SSLatencyTasks = [NSMutableArray array];
    NSDictionary *stored = [NSUserDefaults.standardUserDefaults dictionaryForKey:SSLatencyCacheDefaultsKey];
    for (NSString *address in stored) {
        NSDictionary *entry = stored[address];
        if (![entry isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSNumber *date = entry[@"date"];
        NSNumber *ok = entry[@"ok"];
        NSNumber *ms = entry[@"ms"];
        if (![date isKindOfClass:NSNumber.class] || ![ok isKindOfClass:NSNumber.class]) {
            continue;
        }
        SSLatencyCache[address] = @{@"date": [NSDate dateWithTimeIntervalSince1970:date.doubleValue],
                                    @"ok": ok, @"ms": ms ?: @(-1)};
    }
}

static void SSLatencySaveCache(void) {
    NSMutableDictionary *stored = [NSMutableDictionary dictionary];
    for (NSString *address in SSLatencyCache) {
        NSDictionary *entry = SSLatencyCache[address];
        stored[address] = @{@"date": @([(NSDate *)entry[@"date"] timeIntervalSince1970]),
                            @"ok": entry[@"ok"] ?: @NO, @"ms": entry[@"ms"] ?: @(-1)};
    }
    [NSUserDefaults.standardUserDefaults setObject:stored forKey:SSLatencyCacheDefaultsKey];
}

static NSString *SSFormatLatency(NSInteger ms) {
    if (ms < 1000) {
        return [NSString stringWithFormat:@"%ldms", (long)ms];
    }
    return [NSString stringWithFormat:@"%.1fs", ms / 1000.0];
}

static NSURL *SSLatencyProbeURL(NSString *address) {
    NSString *base = [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![base hasPrefix:@"http://"] && ![base hasPrefix:@"https://"]) {
        base = [@"https://" stringByAppendingString:base];
    }
    while ([base hasSuffix:@"/"]) {
        base = [base substringToIndex:base.length - 1];
    }
    if ([base hasSuffix:@"/v3/client_info"]) {
        return [NSURL URLWithString:base];
    }
    return [NSURL URLWithString:[base stringByAppendingString:@"/v3/client_info"]];
}

static void SSLatencyRefreshStatusViews(UIView *root);
static void SSLatencyStripRefreshAll(void);

static void SSLatencyProbe(NSString *address, BOOL force) {
    if (!address.length) {
        return;
    }
    SSLatencyLoadCacheIfNeeded();
    if ([SSLatencyProbing containsObject:address]) {
        return;
    }
    NSDictionary *cached = SSLatencyCache[address];
    if (!force && cached && [[NSDate date] timeIntervalSinceDate:cached[@"date"]] < 60) {
        return;
    }
    NSURL *url = SSLatencyProbeURL(address);
    if (!url) {
        SSLatencyCache[address] = @{@"date": [NSDate date], @"ok": @NO, @"ms": @(-1)};
        SSLatencySaveCache();
        return;
    }
    [SSLatencyProbing addObject:address];
    NSUInteger generation = SSLatencyGeneration;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    // 20s, not 5s (2.0.0.74, defense audit item 6):
    // this probe serves the server list and the My
    // Apps strip, where a slow-but-usable server
    // (6–20s) must show its real latency instead of a
    // false "timeout". The status-header probe keeps
    // its 5s immediate-feedback budget.
    request.timeoutInterval = 20;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSDate *started = [NSDate date];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [SSLatencyProbing removeObject:address];
            if (generation != SSLatencyGeneration) {
                return;
            }
            NSInteger ms = (NSInteger)llround([[NSDate date] timeIntervalSinceDate:started] * 1000);
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            BOOL ok = !error && status >= 200 && status < 300;
            SSLatencyCache[address] = @{@"date": [NSDate date], @"ok": @(ok), @"ms": @(ok ? ms : -1)};
            SSLatencySaveCache();
            ZCSSLog([NSString stringWithFormat:@"anisette latency %@ %@", address, ok ? SSFormatLatency(ms) : @"timeout"]);
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) {
                    continue;
                }
                for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                    SSLatencyRefreshStatusViews(window);
                }
            }
            SSLatencyStripRefreshAll();
        });
    }];
    [SSLatencyTasks addObject:task];
    [task resume];
}

static void SSLatencyCancelProbes(void) {
    SSLatencyGeneration++;
    for (NSURLSessionDataTask *task in SSLatencyTasks) {
        [task cancel];
    }
    [SSLatencyTasks removeAllObjects];
    [SSLatencyProbing removeAllObjects];
}

@interface SSLatencyStatusView : UIView
@property (nonatomic) UIView *dot;
@property (nonatomic) UILabel *label;
@property (nonatomic) UIActivityIndicatorView *spinner;
@property (nonatomic, copy) NSString *address;
@property (nonatomic) NSLayoutConstraint *centerYConstraint;
/// Re-reads the address from the row this view sits in and
/// re-aligns after SwiftUI row reuse. Set by the sweep.
@property (nonatomic, copy) void (^realign)(SSLatencyStatusView *status);
- (void)applyCached;
@end

@implementation SSLatencyStatusView

- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 0, 84, 22)];
    if (!self) return nil;
    // Plain dot and value (2.0.0.16), right-aligned in the
    // same fixed 84pt column the capsule chip used, so every
    // row's status shares one right edge without a pill
    // container behind it.
    self.backgroundColor = UIColor.clearColor;
    self.dot = [[UIView alloc] initWithFrame:CGRectMake(10, 7.5, 7, 7)];
    self.dot.layer.cornerRadius = 3.5;
    self.dot.backgroundColor = UIColor.systemGrayColor;
    [self addSubview:self.dot];
    self.label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 84, 22)];
    // caption2 with monospaced digits, as vaeann renders it.
    self.label.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.label.textColor = UIColor.labelColor;
    self.label.textAlignment = NSTextAlignmentRight;
    self.label.text = @"…";
    [self addSubview:self.label];
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.frame = CGRectMake(4, 4, 14, 14);
    self.spinner.transform = CGAffineTransformMakeScale(0.55, 0.55);
    self.spinner.hidden = YES;
    [self addSubview:self.spinner];
    // The status is a readout, not a control (2.0.0.10): it
    // takes no touches, so row taps, swipe-to-hide and drag
    // reordering pass exactly as SideStore built them, and it
    // stays out of the accessibility tree so the row's own
    // label is never polluted. Re-probes ride the sweep's
    // throttle instead of a tap.
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO;
    self.dot.isAccessibilityElement = NO;
    self.label.isAccessibilityElement = NO;
    self.spinner.isAccessibilityElement = NO;
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // The dot hugs the value's left, and the pair ends at
    // the column's right edge whatever the value's width.
    CGFloat textWidth = [self.label.text ?: @"" sizeWithAttributes:@{NSFontAttributeName: self.label.font}].width;
    CGFloat dotX = MAX(self.bounds.size.width - ceil(textWidth) - 11, 0);
    self.dot.frame = CGRectMake(dotX, (self.bounds.size.height - 7) / 2, 7, 7);
    self.spinner.frame = CGRectMake(dotX - 3.5, (self.bounds.size.height - 14) / 2, 14, 14);
    // Row reuse re-lays the row out with new content; re-align
    // the address this view reports so a recycled row never
    // shows the previous server's latency.
    if (self.realign) {
        self.realign(self);
    }
}

- (void)applyCached {
    SSLatencyLoadCacheIfNeeded();
    NSDictionary *cached = self.address.length ? SSLatencyCache[self.address] : nil;
    BOOL probing = self.address.length && [SSLatencyProbing containsObject:self.address];
    self.spinner.hidden = !probing;
    self.dot.hidden = probing;
    if (probing) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
    if (!cached) {
        self.label.text = @"…";
        self.dot.backgroundColor = UIColor.systemGrayColor;
        [self setNeedsLayout];
        return;
    }
    if (![cached[@"ok"] boolValue]) {
        self.label.text = @"超时";
        self.dot.backgroundColor = UIColor.systemRedColor;
        [self setNeedsLayout];
        return;
    }
    NSInteger ms = [cached[@"ms"] integerValue];
    self.label.text = SSFormatLatency(ms);
    self.dot.backgroundColor = ms <= 2000 ? UIColor.systemGreenColor : UIColor.systemYellowColor;
    [self setNeedsLayout];
}

@end

static void SSLatencyRefreshStatusViews(UIView *root) {
    if (!root) {
        return;
    }
    if ([root isKindOfClass:SSLatencyStatusView.class]) {
        [(SSLatencyStatusView *)root applyCached];
    }
    for (UIView *subview in root.subviews) {
        SSLatencyRefreshStatusViews(subview);
    }
}

static NSString *SSLatencyAddressInText(NSString *text) {
    if (!text.length) {
        return nil;
    }
    static NSRegularExpression *urlRegex = nil;
    static NSRegularExpression *hostRegex = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        urlRegex = [NSRegularExpression regularExpressionWithPattern:@"https?://[A-Za-z0-9._~:/?#\\[\\]@!$&'()*+,;=%-]+" options:0 error:nil];
        hostRegex = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+(:\\d+)?(/[A-Za-z0-9._~/-]*)?" options:0 error:nil];
    });
    NSTextCheckingResult *urlMatch = [urlRegex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (urlMatch) {
        return [text substringWithRange:urlMatch.range];
    }
    NSTextCheckingResult *hostMatch = [hostRegex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!hostMatch) {
        return nil;
    }
    NSString *host = [text substringWithRange:hostMatch.range];
    // Reject version-like and file-like strings. A dotted quad
    // of pure numbers is an IPv4 address (a LAN Anisette server
    // is a real case), not a version number.
    NSString *lower = host.lowercaseString;
    if ([lower hasSuffix:@".json"] || [lower hasSuffix:@".plist"] || [lower hasSuffix:@".ipa"] || [lower hasSuffix:@".dylib"]) {
        return nil;
    }
    NSArray<NSString *> *parts = [host componentsSeparatedByString:@"."];
    BOOL allNumeric = parts.count == 4;
    for (NSString *part in parts) {
        if ([part rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) {
            allNumeric = NO;
            break;
        }
    }
    if (allNumeric) {
        return host;
    }
    // A real host name ends in an all-letter TLD; "1.2s" (a
    // latency label) and version strings do not.
    NSString *tld = parts.lastObject;
    if (tld.length < 2 ||
        [tld rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet.invertedSet].location != NSNotFound) {
        return nil;
    }
    return host;
}

/// The server rows' identity comes from SideStore's own
/// directory file, their place from the list's index paths
/// (2.0.0.10). The 2.0.0.9 sweep anchored on accessibility
/// text, which never materializes in-process without an
/// accessibility client connected, and read the
/// accessibilityElements property where UIKit containers
/// vend children through the container protocol — zero
/// matches on device, forever. SideStore persists its
/// ordered server list to Documents/anisette-servers.json
/// (mirrored under Application Support), and its SwiftUI
/// List is a collection view whose section 0 is exactly
/// that list's visible items. File says who, indexPath
/// says where; a count gate fails closed when the two
/// disagree, and accessibility text only vetoes.
static NSArray<NSDictionary *> *SSLoadAnisetteServers(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (documents) {
        [paths addObject:[documents stringByAppendingPathComponent:@"anisette-servers.json"]];
    }
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (appSupport) {
        [paths addObject:[[appSupport stringByAppendingPathComponent:@"SideStore"] stringByAppendingPathComponent:@"anisette-servers-backup.json"]];
    }
    for (NSString *path in paths) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) {
            continue;
        }
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *items = nil;
        if ([parsed isKindOfClass:NSArray.class]) {
            items = parsed;
        } else if ([parsed isKindOfClass:NSDictionary.class]) {
            items = parsed[@"servers"];
        }
        if (![items isKindOfClass:NSArray.class]) {
            continue;
        }
        NSMutableArray<NSDictionary *> *servers = [NSMutableArray array];
        for (id item in items) {
            if (![item isKindOfClass:NSDictionary.class]) {
                continue;
            }
            NSString *address = item[@"address"];
            if (![address isKindOfClass:NSString.class] || !address.length) {
                continue;
            }
            // The display name rides along for the My Apps
            // latency strip; the list sweep ignores it.
            NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"";
            [servers addObject:@{@"address": address,
                                  @"name": name ?: @"",
                                  @"isHidden": @([item[@"isHidden"] boolValue])}];
        }
        if (servers.count) {
            return servers;
        }
    }
    (void)fm;
    return nil;
}

static UICollectionView *SSFindCollectionView(UIView *root) {
    UICollectionView *best = nil;
    CGFloat bestArea = 0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([view isKindOfClass:UICollectionView.class] && view != root) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = (UICollectionView *)view;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return best;
}

/// Texts an accessibility element vends, through both the
/// container protocol and the elements property. Used only
/// to veto a file/indexPath mapping that the row's own
/// text contradicts — never as the anchor.
static void SSCollectAccessibilityTexts(id element, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!element || depth > 6 || out.count >= 40) {
        return;
    }
    if ([element isKindOfClass:SSLatencyStatusView.class]) {
        return;
    }
    if ([element respondsToSelector:@selector(accessibilityLabel)]) {
        NSString *label = [element accessibilityLabel];
        if (label.length > 0) {
            [out addObject:label];
        }
    }
    if ([element respondsToSelector:@selector(accessibilityValue)]) {
        NSString *value = [element accessibilityValue];
        if (value.length > 0) {
            [out addObject:value];
        }
    }
    if ([element respondsToSelector:@selector(accessibilityElementCount)] &&
        [element respondsToSelector:@selector(accessibilityElementAtIndex:)]) {
        NSInteger count = [element accessibilityElementCount];
        if (count > 0 && count <= 64) {
            for (NSInteger i = 0; i < count; i++) {
                SSCollectAccessibilityTexts([element accessibilityElementAtIndex:i], depth + 1, out);
            }
        }
    }
    if ([element respondsToSelector:@selector(accessibilityElements)]) {
        for (id child in [element accessibilityElements]) {
            SSCollectAccessibilityTexts(child, depth + 1, out);
        }
    }
}

static void SSCollectCellTexts(UIView *view, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!view || depth > 12 || out.count >= 40 || [view isKindOfClass:SSLatencyStatusView.class]) {
        return;
    }
    if ([view isKindOfClass:UILabel.class]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length > 0) {
            [out addObject:text];
        }
    } else if ([view isKindOfClass:UITextView.class]) {
        NSString *text = ((UITextView *)view).text;
        if (text.length > 0) {
            [out addObject:text];
        }
    }
    SSCollectAccessibilityTexts(view, 0, out);
    for (UIView *subview in view.subviews) {
        SSCollectCellTexts(subview, depth + 1, out);
    }
}

/// Whether an address found in a row's own text agrees with
/// the mapped one, by host. Either side unreadable means no
/// veto: the mapping stands.
static BOOL SSAddressesAgree(NSString *found, NSString *mapped) {
    if (!found.length || !mapped.length) {
        return YES;
    }
    NSString *(^hostOf)(NSString *) = ^NSString *(NSString *address) {
        NSString *host = address.lowercaseString;
        NSRange scheme = [host rangeOfString:@"://"];
        if (scheme.location != NSNotFound) {
            host = [host substringFromIndex:scheme.location + scheme.length];
        }
        NSRange slash = [host rangeOfString:@"/"];
        if (slash.location != NSNotFound) {
            host = [host substringToIndex:slash.location];
        }
        return host;
    };
    NSString *foundHost = hostOf(found);
    NSString *mappedHost = hostOf(mapped);
    return !foundHost.length || !mappedHost.length || [foundHost isEqualToString:mappedHost];
}

static void SSCollectStatusViews(UIView *view, NSMutableArray<SSLatencyStatusView *> *out) {
    if (!view) {
        return;
    }
    if ([view isKindOfClass:SSLatencyStatusView.class]) {
        [out addObject:(SSLatencyStatusView *)view];
        return;
    }
    for (UIView *subview in view.subviews) {
        SSCollectStatusViews(subview, out);
    }
}

/// The visible addresses from the last gated sweep, for
/// realigning a reused cell between sweeps.
static NSArray<NSString *> *SSLatencyVisibleAddresses = nil;
static NSString *SSLatencyLastLogSignature = nil;

/// The label holding a server row's name: the topmost text
/// label in the cell that isn't the address line and isn't
/// our own status view.
static UILabel *SSAnisetteNameLabel(UIView *view) {
    UILabel *best = nil;
    CGFloat bestY = CGFLOAT_MAX;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:view];
    while (stack.count) {
        UIView *current = stack.lastObject;
        [stack removeLastObject];
        if ([current isKindOfClass:SSLatencyStatusView.class]) {
            continue;
        }
        if ([current isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)current;
            if (label.text.length && !SSLatencyAddressInText(label.text)) {
                CGRect frame = [label convertRect:label.bounds toView:nil];
                if (CGRectGetMinY(frame) < bestY) {
                    bestY = CGRectGetMinY(frame);
                    best = label;
                }
            }
            continue;
        }
        [stack addObjectsFromArray:current.subviews];
    }
    return best;
}

/// How far into the name label's text the name itself
/// starts, past a "#N" numbering prefix when the row
/// carries one in the same label.
static CGFloat SSAnisetteNamePrefixWidth(UILabel *label) {
    NSString *text = label.text ?: @"";
    if (![text hasPrefix:@"#"]) {
        return 0;
    }
    NSRange space = [text rangeOfString:@" "];
    if (space.location == NSNotFound || space.location > 6) {
        return 0;
    }
    NSString *prefix = [text substringToIndex:space.location + 1];
    return ceil([prefix sizeWithAttributes:@{NSFontAttributeName: label.font}].width);
}

static void SSAnisetteLatencySweep(UIViewController *vc, BOOL probe, BOOL force) {
    if (!SSIsAnisetteServersPage(vc, NO) || !vc.isViewLoaded || !vc.view.window) {
        return;
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        return;
    }
    UICollectionView *collectionView = SSFindCollectionView(vc.view);
    NSArray<NSDictionary *> *servers = SSLoadAnisetteServers();
    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    for (NSDictionary *server in servers ?: @[]) {
        if (![server[@"isHidden"] boolValue]) {
            [filtered addObject:server];
        }
    }
    NSInteger section0 = -1;
    if (collectionView && [collectionView numberOfSections] > 0) {
        section0 = [collectionView numberOfItemsInSection:0];
    }
    NSArray<NSDictionary *> *visible = nil;
    NSString *visibleKind = nil;
    if (section0 >= 0 && servers) {
        if ((NSInteger)filtered.count == section0) {
            visible = filtered;
            visibleKind = @"filtered";
        } else if ((NSInteger)servers.count == section0) {
            visible = servers;
            visibleKind = @"all";
        }
    }
    if (!collectionView || !visible) {
        // Fail closed: no mapping, no overlays.
        if (collectionView) {
            NSMutableArray<SSLatencyStatusView *> *stale = [NSMutableArray array];
            SSCollectStatusViews(collectionView, stale);
            for (SSLatencyStatusView *status in stale) {
                [status removeFromSuperview];
            }
        }
        SSLatencyVisibleAddresses = nil;
        NSString *reason = !collectionView ? @"no-collection" : (!servers ? @"file-parse" : @"count-mismatch");
        NSString *signature = [NSString stringWithFormat:@"none|%@|%ld|%lu|%lu", reason, (long)section0,
                               (unsigned long)servers.count, (unsigned long)filtered.count];
        if (force || ![signature isEqualToString:SSLatencyLastLogSignature]) {
            SSLatencyLastLogSignature = signature;
            ZCSSLog([NSString stringWithFormat:@"anisette latency: no overlay reason=%@ section0=%ld file=%lu filtered=%lu",
                     reason, (long)section0, (unsigned long)servers.count, (unsigned long)filtered.count]);
        }
        return;
    }
    NSMutableArray<NSString *> *addresses = [NSMutableArray array];
    for (NSDictionary *server in visible) {
        [addresses addObject:server[@"address"]];
    }
    SSLatencyVisibleAddresses = [addresses copy];
    // The status rides the address line: the row's text stack
    // is name over address, so its center sits half a name
    // line (plus the 2pt stack gap) below the row center.
    CGFloat centerYOffset = ([UIFont preferredFontForTextStyle:UIFontTextStyleBody].lineHeight + 2) / 2;
    NSMutableSet<SSLatencyStatusView *> *kept = [NSMutableSet set];
    NSUInteger matched = 0;
    NSUInteger vetoed = 0;
    UICollectionViewCell *firstMatchedCell = nil;
    SSLatencyStatusView *firstMatchedStatus = nil;
    __weak UICollectionView *weakCollectionView = collectionView;
    for (UICollectionViewCell *cell in collectionView.visibleCells) {
        NSIndexPath *indexPath = [collectionView indexPathForCell:cell];
        if (!indexPath || indexPath.section != 0 || indexPath.item < 0 ||
            indexPath.item >= (NSInteger)addresses.count) {
            continue;
        }
        CGFloat height = cell.bounds.size.height;
        if (!cell.window || height < 40 || height > 160) {
            continue;
        }
        NSString *address = addresses[indexPath.item];
        // Accessibility veto: if the row's own text names a
        // different host, the mapping is wrong for this cell
        // (a reorder the file hasn't caught up with) — skip
        // it this sweep rather than badge the wrong server.
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        SSCollectCellTexts(cell, 0, texts);
        BOOL veto = NO;
        for (NSString *text in texts) {
            NSString *found = SSLatencyAddressInText(text);
            if (found && !SSAddressesAgree(found, address)) {
                veto = YES;
                break;
            }
        }
        if (veto) {
            vetoed++;
            continue;
        }
        UIView *content = cell.contentView;
        SSLatencyStatusView *status = (SSLatencyStatusView *)[content viewWithTag:SSLatencyStatusTag];
        if (!status) {
            status = [[SSLatencyStatusView alloc] init];
            status.tag = SSLatencyStatusTag;
            status.translatesAutoresizingMaskIntoConstraints = NO;
            [content addSubview:status];
            status.centerYConstraint = [status.centerYAnchor constraintEqualToAnchor:content.centerYAnchor constant:centerYOffset];
            [NSLayoutConstraint activateConstraints:@[
                [status.widthAnchor constraintEqualToConstant:84],
                [status.heightAnchor constraintEqualToConstant:22],
                // 16pt row padding + 20pt checkmark slot + 8pt
                // gap: the selected row's check stays clear.
                [status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-44],
                status.centerYConstraint,
            ]];
        }
        status.centerYConstraint.constant = centerYOffset;
        // SwiftUI re-layout can bury the overlay under fresh
        // row content; keep it on top.
        [content bringSubviewToFront:status];
        [kept addObject:status];
        matched++;
        if (!firstMatchedCell) {
            firstMatchedCell = cell;
            firstMatchedStatus = status;
        }
        status.address = address;
        status.realign = ^(SSLatencyStatusView *view) {
            UICollectionView *cv = weakCollectionView;
            UIView *ancestor = view.superview;
            while (ancestor && ![ancestor isKindOfClass:UICollectionViewCell.class]) {
                ancestor = ancestor.superview;
            }
            if (!cv || !ancestor) {
                return;
            }
            NSIndexPath *path = [cv indexPathForCell:(UICollectionViewCell *)ancestor];
            NSArray<NSString *> *current = SSLatencyVisibleAddresses;
            if (!path || path.section != 0 || path.item < 0 || path.item >= (NSInteger)current.count) {
                return;
            }
            NSString *now = current[path.item];
            if (now.length && ![now isEqualToString:view.address]) {
                view.address = now;
                [view applyCached];
                SSLatencyProbe(now, NO);
                [view applyCached];
            }
        };
        [status applyCached];
        if (probe) {
            SSLatencyProbe(address, force);
            [status applyCached];
        }
    }
    // Line the status header up with the rows (2.0.0.16):
    // "Status" starts where the server names start (past
    // any #N prefix), and the state ends where the latency
    // values end. Measured off the first live row.
    if (firstMatchedCell && firstMatchedStatus && SSAnisetteHeaders.count) {
        [firstMatchedCell layoutIfNeeded];
        CGRect statusFrame = [firstMatchedStatus convertRect:firstMatchedStatus.bounds toView:nil];
        UILabel *nameLabel = SSAnisetteNameLabel(firstMatchedCell);
        if (!CGRectIsEmpty(statusFrame) && nameLabel) {
            CGRect nameFrame = [nameLabel convertRect:nameLabel.bounds toView:nil];
            CGFloat nameX = CGRectGetMinX(nameFrame) + SSAnisetteNamePrefixWidth(nameLabel);
            CGFloat latencyRightX = CGRectGetMaxX(statusFrame);
            for (SSAnisetteStatusHeader *header in SSAnisetteHeaders.allObjects) {
                [header alignToNameX:nameX latencyRightX:latencyRightX];
            }
        }
    }
    // Overlays whose cells left the mapping (hidden, reordered
    // away, vetoed) come off.
    NSMutableArray<SSLatencyStatusView *> *all = [NSMutableArray array];
    SSCollectStatusViews(collectionView, all);
    for (SSLatencyStatusView *status in all) {
        if (![kept containsObject:status]) {
            [status removeFromSuperview];
        }
    }
    NSString *signature = [NSString stringWithFormat:@"ok|%lu|%ld|%lu|%@|%lu|%d",
                           (unsigned long)matched, (long)section0, (unsigned long)servers.count,
                           visibleKind, (unsigned long)vetoed, probe];
    if (force || ![signature isEqualToString:SSLatencyLastLogSignature]) {
        SSLatencyLastLogSignature = signature;
        ZCSSLog([NSString stringWithFormat:@"anisette latency: matched=%lu section0=%ld file=%lu visible=%@ axVeto=%lu probe=%d",
                 (unsigned long)matched, (long)section0, (unsigned long)servers.count,
                 visibleKind, (unsigned long)vetoed, probe]);
    }
}

/// While the Anisette page shows, SS materializes its server
/// rows asynchronously (the list arrives after the page
/// appears), and SwiftUI recycles rows on scroll and
/// re-layout. The 2.0.0.7 sweeps stopped 1.2s after appear,
/// so late rows never got a status view. A 2s sweep while the
/// page is visible re-attaches and re-addresses status views
/// and probes rows whose cache is missing or stale (the 60s
/// per-address throttle inside the probe keeps traffic
/// bounded). Stops when the page disappears.
static void SSAnisetteLatencyStartRealignTimer(UIViewController *vc) {
    if (!SSIsAnisetteServersPage(vc, NO)) {
        return;
    }
    [SSLatencyRealignTimer invalidate];
    __weak UIViewController *weakVC = vc;
    SSLatencyRealignTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        UIViewController *strongVC = weakVC;
        if (!strongVC || !strongVC.isViewLoaded || !strongVC.view.window ||
            UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
            return;
        }
        SSAnisetteLatencySweep(strongVC, YES, NO);
    }];
    ZCSSLog(@"anisette latency: realign timer started");
}

static void SSAnisetteLatencyStopRealignTimer(void) {
    [SSLatencyRealignTimer invalidate];
    SSLatencyRealignTimer = nil;
}

static void (*SSUIViewController_orig_viewWillDisappear)(UIViewController *self, SEL cmd, BOOL animated) = NULL;

static void SSUIViewController_hook_viewWillDisappear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSIsAnisetteServersPage(self, NO)) {
        SSLatencyCancelProbes();
        SSAnisetteLatencyStopRealignTimer();
    }
    if (SSUIViewController_orig_viewWillDisappear) {
        SSUIViewController_orig_viewWillDisappear(self, cmd, animated);
    }
}

#pragma mark - My Apps latency strip

/// An Anisette latency strip in SideStore's My Apps page
/// (2.0.0.73, Jonny approved the v2 preview 2026-12-21):
/// under the Active section title, a slim horizontal
/// strip that scrolls with the list — top row "● current
/// server · latency", bottom row three equal capsules
/// for the three fastest servers, latency first and
/// grade-coloured (2.0.0.76, the D layout Jonny picked:
/// no "最低延迟 3 台" caption, panel shaped like the app
/// cards under it, selected capsule green-edged and
/// marked 当前). Display only: tapping the strip
/// re-probes, nothing ever switches servers.
///
/// Mount points, all verified at install and fail-closed
/// (any miss logs to ZCSS.log and SideStore runs untouched;
/// the SideStore framework binary is never modified):
/// - The supplementary data source that actually serves
///   My Apps is wrapped. 2.0.0.73 wrapped only
///   MyAppsViewController's own
///   collectionView:viewForSupplementaryElementOfKind:
///   atIndexPath:, but on device the collection view's
///   dataSource is SideStore's
///   CompositeCollectionViewPrefetchingDataSource
///   <InstalledApp, UIImage> (ZCSS.log 2026-12-22:
///   "My Apps dataSource is _TtGC9SideStore44Composite…,
///   not MyAppsViewController"), so that wrap never fired
///   and the strip never mounted. 2.0.0.74 follows the
///   real dataSource: the class found on the collection
///   view at My Apps appear time is wrapped (once per
///   class), visible headers are configured right after
///   wrapping, and two independent backstops ride along —
///   willDisplaySupplementaryView on MyAppsViewController
///   (wrapped, or added when SideStore doesn't implement
///   it) and the header's own didMoveToWindow/layout
///   passes. Every trigger funnels into the same gated
///   configure: only headers of class
///   InstalledAppsCollectionHeaderView whose title reads
///   Active/Installed (已激活/已安装 after translation)
///   get the strip, in whichever section that header
///   verifiably sits (the verified section is recorded
///   and is the only section whose height grows), so
///   section-index drift or a title set late degrades to
///   no strip, never a misplaced one.
/// - Header height grows by the strip's height through
///   the flow-layout delegate (sizeForSupplementary when
///   SideStore implements it, else
///   referenceSizeForHeaderInSection wrapped or added
///   reproducing headerReferenceSize), gated on the title
///   verification above so an unverified section never
///   gains empty space. Compositional layouts grow
///   through preferredLayoutAttributesFittingAttributes
///   on the header class instead. Any other layout class
///   fails closed at configure time.
/// - The header's own title label and button keep their
///   constraints; when the taller header would center
///   them into the strip, they are shifted up by a
///   transform (original transforms saved and restored
///   on reuse/removal). The strip stays hidden until the
///   header has actually grown enough to hold it.
///
/// Probes reuse SSLatencyProbe wholesale (same
/// /v3/client_info GET, 20s timeout since 2.0.0.74,
/// cache, grading and formatting as the server list):
/// a concurrent sweep of
/// every visible server on My Apps appear, 300s auto
/// throttle, cached results render first, tap re-probes
/// past both throttles, a strip generation keeps stale
/// settle refreshes from overwriting newer state, and
/// on-device Anisette shows a green dot with no probes.
/// The zc.ssLatencyStripEnabled defaults switch (host
/// defaults, like zc.translatorEnabled; on unless turned
/// off) gates hook installation entirely.

static const NSInteger SSLatencyStripTag = 0x5A434C53; // "ZCLS"
static const CGFloat SSLatencyStripHeight = 72; // D: slim horizontal strip (2.0.0.76)
static const CGFloat SSLatencyStripTopGap = 8;
static const CGFloat SSLatencyStripExtraHeight = 80; // strip height + top gap

typedef NS_ENUM(NSInteger, SSStripLatencyState) {
    SSStripLatencyUnknown = 0,
    SSStripLatencyProbing = 1,
    SSStripLatencyOK = 2,
    SSStripLatencyTimeout = 3,
};

static BOOL SSStripInstalled = NO;
/// The section whose Active header verified, or -1.
/// Recorded by configure (2.0.0.74): the strip follows
/// the verifiably-Active header instead of assuming
/// section 1, and only this section's height grows.
static NSInteger SSStripVerifiedSection = -1;
static BOOL SSStripCompositionalSupported = NO;
static BOOL SSStripReferenceSizeAdded = NO;
static NSUInteger SSStripGeneration = 0;
static NSDate *SSStripLastAutoSweep = nil;
static NSString *SSStripLastLogSignature = nil;
static NSString *SSStripLastSelectionSignature = nil;
static Class SSStripHeaderClass = Nil;
static NSHashTable *SSStripViews = nil;

static UICollectionReusableView *(*SSMyApps_orig_viewForSupplementary)(id self, SEL cmd, UICollectionView *collectionView, NSString *kind, NSIndexPath *indexPath) = NULL;
static CGSize (*SSMyApps_orig_referenceSizeForHeader)(id self, SEL cmd, UICollectionView *collectionView, UICollectionViewLayout *layout, NSInteger section) = NULL;
static CGSize (*SSMyApps_orig_sizeForSupplementary)(id self, SEL cmd, UICollectionView *collectionView, UICollectionViewLayout *layout, NSString *kind, NSIndexPath *indexPath) = NULL;
static void (*SSMyApps_orig_viewDidAppear)(UIViewController *self, SEL cmd, BOOL animated) = NULL;
static void (*SSMyApps_orig_willDisplaySupplementary)(id self, SEL cmd, UICollectionView *collectionView, UICollectionReusableView *view, NSString *kind, NSIndexPath *indexPath) = NULL;
static UICollectionViewLayoutAttributes *(*SSStripHeader_orig_preferredAttributes)(UICollectionReusableView *self, SEL cmd, UICollectionViewLayoutAttributes *layoutAttributes) = NULL;
static void (*SSStripHeader_orig_layoutSubviews)(UIView *self, SEL cmd) = NULL;
static void (*SSStripHeader_orig_didMoveToWindow)(UIView *self, SEL cmd) = NULL;
/// Original IMPs of runtime-wrapped classes (the real
/// My Apps dataSource, and the delegate when it isn't
/// MyAppsViewController), keyed by class name (2.0.0.74).
static NSMutableDictionary<NSString *, NSValue *> *SSStripDataSourceOrigIMPs = nil;
static NSMutableDictionary<NSString *, NSValue *> *SSStripDelegateHeightOrigIMPs = nil;
static const void *SSStripLayoutAttemptKey = &SSStripLayoutAttemptKey;

static void SSLatencyStripSweep(BOOL bypassThrottle, BOOL forceProbes, NSString *reason);
static void SSStripConfigureHeader(UICollectionView *collectionView, UICollectionReusableView *header, NSString *kind, NSIndexPath *indexPath);
static void SSStripWrapRuntimeMounts(UICollectionView *collectionView, UIViewController *viewController);
static void SSStripConfigureVisibleHeaders(UICollectionView *collectionView);

static void SSStripLogOnce(NSString *signature, NSString *message) {
    if ([signature isEqualToString:SSStripLastLogSignature]) {
        return;
    }
    SSStripLastLogSignature = [signature copy];
    ZCSSLog(message);
}

/// The host defaults switch, mirroring zc.translatorEnabled:
/// on unless explicitly turned off.
static BOOL SSLatencyStripEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
    id enabled = [defaults objectForKey:@"zc.ssLatencyStripEnabled"];
    return !enabled || [enabled boolValue];
}

static NSString *SSStripHostOf(NSString *address) {
    NSString *host = [NSURL URLWithString:address].host;
    if (host.length) {
        return host;
    }
    NSString *trimmed = [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange scheme = [trimmed rangeOfString:@"://"];
    if (scheme.location != NSNotFound) {
        trimmed = [trimmed substringFromIndex:scheme.location + scheme.length];
    }
    NSRange slash = [trimmed rangeOfString:@"/"];
    if (slash.location != NSNotFound) {
        trimmed = [trimmed substringToIndex:slash.location];
    }
    return trimmed;
}

/// Whether two address spellings name the same server:
/// exact match, or equal non-empty hosts. Stricter than
/// the list sweep's veto helper, which treats an
/// unreadable host as agreement.
static BOOL SSStripAddressesMatch(NSString *a, NSString *b) {
    if (!a.length || !b.length) {
        return NO;
    }
    if ([a isEqualToString:b]) {
        return YES;
    }
    NSString *aHost = SSStripHostOf(a);
    NSString *bHost = SSStripHostOf(b);
    return aHost.length && bHost.length &&
           [aHost caseInsensitiveCompare:bHost] == NSOrderedSame;
}

static NSString *SSStripDisplayName(NSString *address, NSDictionary *server) {
    NSString *name = server ? server[@"name"] : nil;
    if ([name isKindOfClass:NSString.class] && name.length) {
        return name;
    }
    NSString *host = SSStripHostOf(address);
    return host.length ? host : address;
}

/// The servers the strip talks about: SideStore's visible
/// list from its directory file, plus the selected server
/// when the file doesn't carry it (a custom address still
/// gets probed and shown as current).
static NSArray<NSDictionary *> *SSStripServerEntries(NSString *currentAddress) {
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    NSArray<NSDictionary *> *servers = SSLoadAnisetteServers() ?: @[];
    NSUInteger order = 0;
    for (NSDictionary *server in servers) {
        if ([server[@"isHidden"] boolValue]) {
            continue;
        }
        NSString *address = server[@"address"];
        if (![address isKindOfClass:NSString.class] || !address.length) {
            continue;
        }
        [entries addObject:@{@"address": address,
                             @"name": SSStripDisplayName(address, server),
                             @"order": @(order++)}];
    }
    if (currentAddress.length) {
        BOOL found = NO;
        for (NSDictionary *entry in entries) {
            if (SSStripAddressesMatch(entry[@"address"], currentAddress)) {
                found = YES;
                break;
            }
        }
        if (!found) {
            [entries addObject:@{@"address": currentAddress,
                                 @"name": SSStripDisplayName(currentAddress, nil),
                                 @"order": @(order)}];
        }
    }
    return entries;
}

static NSDictionary *SSStripStateEntry(NSDictionary *entry, BOOL selected) {
    NSString *address = entry[@"address"];
    NSDictionary *cached = SSLatencyCache[address];
    SSStripLatencyState state = SSStripLatencyUnknown;
    NSInteger ms = -1;
    if (cached) {
        if ([cached[@"ok"] boolValue]) {
            state = SSStripLatencyOK;
            ms = [cached[@"ms"] integerValue];
        } else {
            state = SSStripLatencyTimeout;
        }
    }
    BOOL probing = [SSLatencyProbing containsObject:address];
    if (probing && !cached) {
        state = SSStripLatencyProbing;
    }
    return @{@"address": address,
             @"name": entry[@"name"],
             @"order": entry[@"order"],
             @"selected": @(selected),
             @"state": @(state),
             @"ms": @(ms),
             @"probing": @(probing)};
}

/// Render model: on-device flag, the current server's
/// state entry (NSNull when none is selected), and the
/// three capsules — fastest reachable first, remaining
/// slots filled in list order so the row never collapses.
static NSDictionary *SSStripBuildModel(void) {
    SSLatencyLoadCacheIfNeeded();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL onDevice = [defaults boolForKey:@"useOnDeviceAnisette"];
    NSString *currentAddress = [defaults stringForKey:@"menuAnisetteURL"] ?: @"";
    NSArray<NSDictionary *> *entries = SSStripServerEntries(currentAddress);
    NSMutableArray<NSDictionary *> *stateEntries = [NSMutableArray array];
    NSDictionary *current = nil;
    for (NSDictionary *entry in entries) {
        BOOL selected = SSStripAddressesMatch(entry[@"address"], currentAddress);
        NSDictionary *stateEntry = SSStripStateEntry(entry, selected);
        [stateEntries addObject:stateEntry];
        if (selected && !current) {
            current = stateEntry;
        }
    }
    NSMutableArray<NSDictionary *> *reachable = [NSMutableArray array];
    for (NSDictionary *entry in stateEntries) {
        if ([entry[@"state"] integerValue] == SSStripLatencyOK) {
            [reachable addObject:entry];
        }
    }
    [reachable sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger aMs = [a[@"ms"] integerValue];
        NSInteger bMs = [b[@"ms"] integerValue];
        if (aMs != bMs) {
            return aMs < bMs ? NSOrderedAscending : NSOrderedDescending;
        }
        NSUInteger aOrder = [a[@"order"] unsignedIntegerValue];
        NSUInteger bOrder = [b[@"order"] unsignedIntegerValue];
        return aOrder < bOrder ? NSOrderedAscending : (aOrder > bOrder ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableArray<NSDictionary *> *top3 = [NSMutableArray array];
    for (NSDictionary *entry in reachable) {
        if (top3.count >= 3) {
            break;
        }
        [top3 addObject:entry];
    }
    if (top3.count < 3) {
        for (NSDictionary *entry in stateEntries) {
            if (top3.count >= 3) {
                break;
            }
            if (![top3 containsObject:entry]) {
                [top3 addObject:entry];
            }
        }
    }
    return @{@"onDevice": @(onDevice),
             @"current": current ?: NSNull.null,
             @"top3": [top3 copy],
             @"serverCount": @(stateEntries.count)};
}

static NSString *SSStripSelectionSignature(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [NSString stringWithFormat:@"%@|%d",
        [defaults stringForKey:@"menuAnisetteURL"] ?: @"",
        [defaults boolForKey:@"useOnDeviceAnisette"] ? 1 : 0];
}

/// One concurrent sweep of every strip server through the
/// shared probe. Auto sweeps throttle at 300s; selection
/// changes bypass the strip throttle (the probe's own
/// 60s per-address cache still applies); a tap forces
/// fresh probes. On-device Anisette never probes.
static void SSLatencyStripSweep(BOOL bypassThrottle, BOOL forceProbes, NSString *reason) {
    if (!SSStripInstalled) {
        return;
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"useOnDeviceAnisette"]) {
        SSStripLogOnce(@"ondevice", @"latency strip: on-device Anisette, probes skipped");
        SSLatencyStripRefreshAll();
        return;
    }
    NSDate *now = [NSDate date];
    if (!bypassThrottle && SSStripLastAutoSweep &&
        [now timeIntervalSinceDate:SSStripLastAutoSweep] < 300) {
        return;
    }
    SSStripLastAutoSweep = now;
    NSUInteger generation = ++SSStripGeneration;
    NSString *currentAddress = [defaults stringForKey:@"menuAnisetteURL"] ?: @"";
    NSArray<NSDictionary *> *entries = SSStripServerEntries(currentAddress);
    for (NSDictionary *entry in entries) {
        SSLatencyProbe(entry[@"address"], forceProbes);
    }
    ZCSSLog([NSString stringWithFormat:@"latency strip: sweep reason=%@ servers=%lu force=%d generation=%lu",
        reason, (unsigned long)entries.count, forceProbes ? 1 : 0, (unsigned long)generation]);
    SSLatencyStripRefreshAll();
    // A probe cancelled from the Anisette page finishes
    // through the probe's generation guard without a
    // refresh; settle once (past the 20s probe timeout)
    // so its spinner still clears.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(21.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation == SSStripGeneration) {
            SSLatencyStripRefreshAll();
        }
    });
}

/// One capsule's line (2.0.0.76): the latency first, big
/// and grade-coloured, the server name after it in small
/// secondary type. Name-first truncated the latency away
/// behind long server names, which read as three
/// unexplained capsules; latency-first keeps the number
/// — the thing the row is for — always whole, and the
/// name truncates instead. One horizontal line, as
/// before: no taller strip.
static NSAttributedString *SSStripCapsuleText(NSString *name, NSString *latency, UIColor *latencyColor) {
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] init];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"● " attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:9 weight:UIFontWeightRegular],
        NSForegroundColorAttributeName: latencyColor,
    }]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:latency attributes:@{
        NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: latencyColor,
    }]];
    if (name.length) {
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:[@" " stringByAppendingString:name] attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightRegular],
            NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        }]];
    }
    return text;
}

static const void *SSStripOrigTransformKey = &SSStripOrigTransformKey;
static const void *SSStripDeferredKey = &SSStripDeferredKey;

@interface SSLatencyStripView : UIView
@property (nonatomic) UIView *dot;
@property (nonatomic) UIActivityIndicatorView *spinner;
@property (nonatomic) UILabel *currentLabel;
@property (nonatomic) NSArray<UIView *> *capsules;
@property (nonatomic) NSArray<UILabel *> *capsuleLabels;
@property (nonatomic) NSMutableArray<UIView *> *shiftedViews;
@property (nonatomic, weak) UICollectionView *collectionView;
@property (nonatomic, weak) UILabel *titleLabelRef;
@property (nonatomic, weak) UIButton *buttonRef;
- (void)render;
- (void)alignTitle;
- (void)resetTitleShift;
@end

@implementation SSLatencyStripView

- (instancetype)init {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    // Panel shaped like the app cards under it
    // (2.0.0.76): same continuous corner and hairline
    // edge, colours untouched from the original strip.
    self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.layer.cornerRadius = 24;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0;
    self.shiftedViews = [NSMutableArray array];

    self.dot = [[UIView alloc] init];
    self.dot.layer.cornerRadius = 4;
    self.dot.backgroundColor = UIColor.systemGrayColor;
    self.dot.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.dot];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.transform = CGAffineTransformMakeScale(0.6, 0.6);
    self.spinner.hidden = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.spinner];

    UILabel *prefixLabel = [[UILabel alloc] init];
    prefixLabel.text = @"当前服务器";
    prefixLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    prefixLabel.textColor = UIColor.secondaryLabelColor;
    prefixLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [prefixLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self addSubview:prefixLabel];

    self.currentLabel = [[UILabel alloc] init];
    self.currentLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.currentLabel.textColor = UIColor.labelColor;
    self.currentLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.currentLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.currentLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [self addSubview:self.currentLabel];

    UIStackView *capsuleStack = [[UIStackView alloc] init];
    capsuleStack.axis = UILayoutConstraintAxisHorizontal;
    capsuleStack.spacing = 8;
    capsuleStack.distribution = UIStackViewDistributionFillEqually;
    capsuleStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:capsuleStack];

    NSMutableArray<UIView *> *capsules = [NSMutableArray array];
    NSMutableArray<UILabel *> *capsuleLabels = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        UIView *capsule = [[UIView alloc] init];
        capsule.backgroundColor = UIColor.systemGray4Color;
        capsule.layer.cornerRadius = 14;
        capsule.layer.cornerCurve = kCACornerCurveContinuous;
        capsule.layer.borderWidth = 0.5;
        capsule.layer.borderColor = UIColor.separatorColor.CGColor;
        capsule.userInteractionEnabled = NO;
        UILabel *label = [[UILabel alloc] init];
        label.textAlignment = NSTextAlignmentCenter;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [capsule addSubview:label];
        [NSLayoutConstraint activateConstraints:@[
            [label.centerXAnchor constraintEqualToAnchor:capsule.centerXAnchor],
            [label.centerYAnchor constraintEqualToAnchor:capsule.centerYAnchor],
            [label.leadingAnchor constraintGreaterThanOrEqualToAnchor:capsule.leadingAnchor constant:6],
            [label.trailingAnchor constraintLessThanOrEqualToAnchor:capsule.trailingAnchor constant:-6],
        ]];
        [capsuleStack addArrangedSubview:capsule];
        [capsules addObject:capsule];
        [capsuleLabels addObject:label];
    }
    self.capsules = capsules;
    self.capsuleLabels = capsuleLabels;

    [NSLayoutConstraint activateConstraints:@[
        [self.dot.widthAnchor constraintEqualToConstant:8],
        [self.dot.heightAnchor constraintEqualToConstant:8],
        [self.dot.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
        [self.dot.centerYAnchor constraintEqualToAnchor:self.topAnchor constant:18],
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.dot.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.dot.centerYAnchor],
        [prefixLabel.leadingAnchor constraintEqualToAnchor:self.dot.trailingAnchor constant:6],
        [prefixLabel.centerYAnchor constraintEqualToAnchor:self.dot.centerYAnchor],
        [self.currentLabel.leadingAnchor constraintEqualToAnchor:prefixLabel.trailingAnchor constant:6],
        [self.currentLabel.centerYAnchor constraintEqualToAnchor:self.dot.centerYAnchor],
        [self.currentLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-12],
        [capsuleStack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
        [capsuleStack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
        [capsuleStack.topAnchor constraintEqualToAnchor:self.topAnchor constant:34],
        [capsuleStack.heightAnchor constraintEqualToConstant:28],
    ]];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(stripTapped)];
    [self addGestureRecognizer:tap];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityHint = @"轻点重新测速";
    self.dot.isAccessibilityElement = NO;
    self.spinner.isAccessibilityElement = NO;
    prefixLabel.isAccessibilityElement = NO;
    self.currentLabel.isAccessibilityElement = NO;
    for (UIView *capsule in self.capsules) {
        capsule.isAccessibilityElement = NO;
    }
    for (UILabel *label in self.capsuleLabels) {
        label.isAccessibilityElement = NO;
    }
    return self;
}

- (void)stripTapped {
    ZCSSLog(@"latency strip: manual re-probe");
    SSLatencyStripSweep(YES, YES, @"tap");
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    self.layer.borderColor = UIColor.separatorColor.CGColor;
    if (self.window) {
        [self render];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self alignTitle];
}

- (void)resetTitleShift {
    for (UIView *view in self.shiftedViews) {
        NSValue *original = objc_getAssociatedObject(view, SSStripOrigTransformKey);
        if (original) {
            view.transform = [original CGAffineTransformValue];
            objc_setAssociatedObject(view, SSStripOrigTransformKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    [self.shiftedViews removeAllObjects];
}

/// Keeps SideStore's title row clear of the strip. The
/// header's own constraints are untouched: when the
/// taller header centers the title/button into the
/// strip, they shift up by transform; while the header
/// has not grown yet (the layout pass right after
/// verification), the strip stays hidden instead of
/// covering the title or the first card.
- (void)alignTitle {
    UIView *host = self.superview;
    while (host && ![host isKindOfClass:UICollectionReusableView.class]) {
        host = host.superview;
    }
    if (!host || !self.titleLabelRef) {
        return;
    }
    [self resetTitleShift];
    CGRect titleFrame = [self.titleLabelRef convertRect:self.titleLabelRef.bounds toView:host];
    CGFloat titleTop = CGRectGetMinY(titleFrame);
    CGFloat titleBottom = CGRectGetMaxY(titleFrame);
    if (self.buttonRef) {
        CGRect buttonFrame = [self.buttonRef convertRect:self.buttonRef.bounds toView:host];
        titleTop = MIN(titleTop, CGRectGetMinY(buttonFrame));
        titleBottom = MAX(titleBottom, CGRectGetMaxY(buttonFrame));
    }
    CGRect stripFrame = [self convertRect:self.bounds toView:host];
    CGFloat overlap = (titleBottom + SSLatencyStripTopGap) - CGRectGetMinY(stripFrame);
    if (overlap <= 0.5) {
        self.hidden = NO;
        return;
    }
    if (titleTop - overlap < 0) {
        // 2.0.0.75: never hide the strip waiting for a
        // header growth that may never land (the .74
        // device failure: strip mounted, header height
        // unchanged, alignTitle hid it forever). Clamp
        // the title shift to the header's top edge and
        // show the strip; the height hooks below grow
        // the header on the next layout pass.
        overlap = MAX(titleTop, 0);
        if (overlap <= 0.5) {
            self.hidden = NO;
            return;
        }
    }
    NSMutableArray<UIView *> *views = [NSMutableArray arrayWithObject:self.titleLabelRef];
    if (self.buttonRef) {
        [views addObject:self.buttonRef];
    }
    for (UIView *view in views) {
        if (!objc_getAssociatedObject(view, SSStripOrigTransformKey)) {
            objc_setAssociatedObject(view, SSStripOrigTransformKey,
                [NSValue valueWithCGAffineTransform:view.transform], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        CGAffineTransform original = [objc_getAssociatedObject(view, SSStripOrigTransformKey) CGAffineTransformValue];
        view.transform = CGAffineTransformTranslate(original, 0, -overlap);
        [self.shiftedViews addObject:view];
    }
    self.hidden = NO;
}

- (void)render {
    NSDictionary *model = SSStripBuildModel();
    BOOL onDevice = [model[@"onDevice"] boolValue];
    NSDictionary *current = model[@"current"] == NSNull.null ? nil : model[@"current"];
    NSArray<NSDictionary *> *top3 = model[@"top3"];
    BOOL anyProbing = [current[@"probing"] boolValue];
    for (NSDictionary *entry in top3) {
        if ([entry[@"probing"] boolValue]) {
            anyProbing = YES;
            break;
        }
    }
    self.spinner.hidden = !anyProbing;
    self.dot.hidden = anyProbing;
    if (anyProbing) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
    NSString *currentSummary = nil;
    if (onDevice) {
        self.dot.backgroundColor = UIColor.systemGreenColor;
        self.currentLabel.text = @"本机 Anisette";
        currentSummary = @"本机 Anisette";
    } else if (!current) {
        self.dot.backgroundColor = UIColor.systemRedColor;
        self.currentLabel.text = @"未选择服务器";
        currentSummary = @"未选择服务器";
    } else {
        SSStripLatencyState state = [current[@"state"] integerValue];
        NSString *name = current[@"name"];
        if (state == SSStripLatencyOK) {
            NSInteger ms = [current[@"ms"] integerValue];
            // Rate colour = is the current server the
            // fastest measured (2.0.0.77): green when
            // optimal, yellow when a faster server
            // exists. Display only, no switching.
            NSInteger fastest = NSIntegerMax;
            for (NSDictionary *entry in top3) {
                if ([entry[@"state"] integerValue] == SSStripLatencyOK) {
                    fastest = MIN(fastest, [entry[@"ms"] integerValue]);
                }
            }
            UIColor *rateColor = ms <= fastest ? UIColor.systemGreenColor : UIColor.systemYellowColor;
            self.dot.backgroundColor = rateColor;
            NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:[name stringByAppendingString:@" · "] attributes:@{
                NSFontAttributeName: self.currentLabel.font,
                NSForegroundColorAttributeName: UIColor.labelColor,
            }];
            [text appendAttributedString:[[NSAttributedString alloc] initWithString:SSFormatLatency(ms) attributes:@{
                NSFontAttributeName: self.currentLabel.font,
                NSForegroundColorAttributeName: rateColor,
            }]];
            self.currentLabel.attributedText = text;
        } else if (state == SSStripLatencyTimeout) {
            self.dot.backgroundColor = UIColor.systemRedColor;
            self.currentLabel.text = [NSString stringWithFormat:@"%@ · 超时", name];
        } else {
            self.dot.backgroundColor = UIColor.systemGrayColor;
            self.currentLabel.text = [NSString stringWithFormat:@"%@ · …", name];
        }
        currentSummary = self.currentLabel.text;
    }
    NSMutableArray<NSString *> *capsuleSummaries = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        UIView *capsule = self.capsules[i];
        UILabel *label = self.capsuleLabels[i];
        NSDictionary *entry = i < (NSInteger)top3.count ? top3[i] : nil;
        if (!entry) {
            label.attributedText = SSStripCapsuleText(@"", @"—", UIColor.secondaryLabelColor);
            capsule.backgroundColor = UIColor.systemGray4Color;
            capsule.layer.borderWidth = 0.5;
            capsule.layer.borderColor = UIColor.separatorColor.CGColor;
            capsule.alpha = 0.5;
            continue;
        }
        capsule.alpha = 1;
        SSStripLatencyState state = [entry[@"state"] integerValue];
        BOOL selected = [entry[@"selected"] boolValue];
        NSString *latency = nil;
        UIColor *latencyColor = UIColor.secondaryLabelColor;
        if (state == SSStripLatencyOK) {
            // Grade colour on every capsule (2.0.0.76),
            // the server list's own grading: green to
            // 2s, yellow past it. The selected server
            // keeps its green edge below.
            NSInteger ms = [entry[@"ms"] integerValue];
            latency = SSFormatLatency(ms);
            latencyColor = ms <= 2000 ? UIColor.systemGreenColor : UIColor.systemYellowColor;
        } else if (state == SSStripLatencyTimeout) {
            latency = @"超时";
            latencyColor = UIColor.systemRedColor;
        } else {
            latency = onDevice ? @"—" : @"测速中";
        }
        // The selected capsule says 当前 instead of the
        // name (2.0.0.76): the top row already names it,
        // and the green edge alone didn't say why.
        label.attributedText = SSStripCapsuleText(selected ? @"当前" : entry[@"name"], latency, latencyColor);
        if (selected) {
            capsule.backgroundColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.15];
            capsule.layer.borderWidth = 1.5;
            capsule.layer.borderColor = UIColor.systemGreenColor.CGColor;
        } else {
            capsule.backgroundColor = UIColor.systemGray4Color;
            capsule.layer.borderWidth = 0.5;
            capsule.layer.borderColor = UIColor.separatorColor.CGColor;
        }
        [capsuleSummaries addObject:[NSString stringWithFormat:@"%@ %@", entry[@"name"], latency]];
    }
    self.accessibilityLabel = [NSString stringWithFormat:@"当前服务器 %@，延迟：%@",
        currentSummary ?: @"", [capsuleSummaries componentsJoinedByString:@"、"]];
}

@end

static void SSLatencyStripRefreshAll(void) {
    if (!SSStripViews) {
        return;
    }
    for (SSLatencyStripView *strip in SSStripViews.allObjects) {
        if (strip.window) {
            [strip render];
        }
    }
}

/// Collects the header's title label and button. The
/// button's internal label is not the title, so button
/// subtrees are recorded and never descended into; the
/// strip's own labels are excluded the same way.
static void SSStripCollectHeaderControls(UIView *view, NSMutableArray<UILabel *> *labels, NSMutableArray<UIButton *> *buttons) {
    if (!view || [view isKindOfClass:SSLatencyStripView.class]) {
        return;
    }
    if ([view isKindOfClass:UIButton.class]) {
        [buttons addObject:(UIButton *)view];
        return;
    }
    if ([view isKindOfClass:UILabel.class]) {
        [labels addObject:(UILabel *)view];
    }
    for (UIView *subview in view.subviews) {
        SSStripCollectHeaderControls(subview, labels, buttons);
    }
}

static void SSStripFindTitleAndButton(UICollectionReusableView *header, UILabel **titleOut, UIButton **buttonOut) {
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
    SSStripCollectHeaderControls([header respondsToSelector:@selector(contentView)] ? [(id)header contentView] : header, labels, buttons);
    UILabel *bestTitle = nil;
    CGFloat bestTitleY = CGFLOAT_MAX;
    CGFloat bestTitleX = CGFLOAT_MAX;
    // Prefer a label that already carries text; fall back
    // to the topmost label so a title set in willDisplay
    // still resolves (its text is re-checked async).
    for (NSInteger pass = 0; pass < 2 && !bestTitle; pass++) {
        for (UILabel *label in labels) {
            if (pass == 0 && !label.text.length) {
                continue;
            }
            CGRect frame = [label convertRect:label.bounds toView:header];
            CGFloat y = CGRectGetMinY(frame);
            CGFloat x = CGRectGetMinX(frame);
            if (y < bestTitleY - 0.5 || (fabs(y - bestTitleY) <= 0.5 && x < bestTitleX)) {
                bestTitle = label;
                bestTitleY = y;
                bestTitleX = x;
            }
        }
    }
    UIButton *bestButton = nil;
    CGFloat bestButtonY = CGFLOAT_MAX;
    for (UIButton *button in buttons) {
        CGRect frame = [button convertRect:button.bounds toView:header];
        if (CGRectGetMinY(frame) < bestButtonY) {
            bestButton = button;
            bestButtonY = CGRectGetMinY(frame);
        }
    }
    if (titleOut) *titleOut = bestTitle;
    if (buttonOut) *buttonOut = bestButton;
}

static BOOL SSStripTitleIsInactive(NSString *text) {
    if (!text.length) {
        return NO;
    }
    return [text.lowercaseString containsString:@"inactive"] || [text containsString:@"未激活"];
}

static BOOL SSStripTitleIsActive(NSString *text) {
    if (!text.length) {
        return NO;
    }
    NSString *lower = text.lowercaseString;
    // "Inactive" contains "active": rule the inactive
    // section out first so index drift can never pass.
    if (SSStripTitleIsInactive(text)) {
        return NO;
    }
    return [lower containsString:@"active"] || [lower containsString:@"installed"] ||
           [text containsString:@"已激活"] || [text containsString:@"已安装"];
}

static void SSStripRemoveFromHeader(UICollectionReusableView *header) {
    UIView *tagged = [header viewWithTag:SSLatencyStripTag];
    if ([tagged isKindOfClass:SSLatencyStripView.class]) {
        [(SSLatencyStripView *)tagged resetTitleShift];
        [tagged removeFromSuperview];
    }
    objc_setAssociatedObject(header, SSStripDeferredKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void SSStripConfigureHeader(UICollectionView *collectionView, UICollectionReusableView *header, NSString *kind, NSIndexPath *indexPath) {
    @try {
        if (![kind isEqualToString:UICollectionElementKindSectionHeader]) {
            SSStripRemoveFromHeader(header);
            return;
        }
        UICollectionViewLayout *layout = collectionView.collectionViewLayout;
        BOOL isFlow = [layout isKindOfClass:UICollectionViewFlowLayout.class];
        BOOL isCompositional = [layout isKindOfClass:UICollectionViewCompositionalLayout.class];
        if (!isFlow && !(isCompositional && SSStripCompositionalSupported)) {
            SSStripRemoveFromHeader(header);
            SSStripLogOnce([NSString stringWithFormat:@"layout|%@", NSStringFromClass(layout.class)],
                [NSString stringWithFormat:@"latency strip: unsupported My Apps layout %@, skipped", NSStringFromClass(layout.class)]);
            return;
        }
        if (SSStripHeaderClass && ![header isKindOfClass:SSStripHeaderClass]) {
            SSStripRemoveFromHeader(header);
            SSStripLogOnce([NSString stringWithFormat:@"headerclass|%@", NSStringFromClass(header.class)],
                [NSString stringWithFormat:@"latency strip: section %ld header %@ is not InstalledAppsCollectionHeaderView, skipped", (long)indexPath.section, NSStringFromClass(header.class)]);
            return;
        }
        UILabel *title = nil;
        UIButton *button = nil;
        SSStripFindTitleAndButton(header, &title, &button);
        if (!title) {
            SSStripRemoveFromHeader(header);
            NSMutableArray<NSString *> *classes = [NSMutableArray array];
            for (UIView *subview in ([header respondsToSelector:@selector(contentView)] ? [(id)header contentView] : header).subviews) {
                [classes addObject:NSStringFromClass(subview.class)];
            }
            SSStripLogOnce([NSString stringWithFormat:@"notitle|%@", [classes componentsJoinedByString:@","]],
                [NSString stringWithFormat:@"latency strip: no title label in Active header, subviews=%@, skipped", [classes componentsJoinedByString:@","]]);
            return;
        }
        NSString *titleText = title.text ?: @"";
        if (!SSStripTitleIsActive(titleText)) {
            // A verifiably Inactive header (a reused
            // Active header scrolling into that section)
            // loses the strip at once, no deferral: the
            // title is final, not late (2.0.0.74).
            BOOL deferred = SSStripTitleIsInactive(titleText) ||
                [objc_getAssociatedObject(header, SSStripDeferredKey) boolValue];
            if (!deferred) {
                // SideStore may set the title in willDisplay;
                // re-check once the header is on screen
                // before judging the section mapping.
                objc_setAssociatedObject(header, SSStripDeferredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                SSStripLogOnce([NSString stringWithFormat:@"defer|%ld|%@", (long)indexPath.section, titleText],
                    [NSString stringWithFormat:@"latency strip: section %ld title '%@' not Active yet, re-checking after display", (long)indexPath.section, titleText]);
                __weak UICollectionView *weakCollectionView = collectionView;
                __weak UICollectionReusableView *weakHeader = header;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    UICollectionView *cv = weakCollectionView;
                    UICollectionReusableView *h = weakHeader;
                    if (!cv || !h || !h.window) {
                        return;
                    }
                    if ([cv supplementaryViewForElementKind:kind atIndexPath:indexPath] != h) {
                        return;
                    }
                    SSStripConfigureHeader(cv, h, kind, indexPath);
                });
                return;
            }
            BOOL wasVerified = SSStripVerifiedSection == indexPath.section;
            if (wasVerified) {
                SSStripVerifiedSection = -1;
            }
            SSStripRemoveFromHeader(header);
            if (wasVerified) {
                [collectionView.collectionViewLayout invalidateLayout];
            }
            SSStripLogOnce([NSString stringWithFormat:@"title|%ld|%@", (long)indexPath.section, titleText],
                [NSString stringWithFormat:@"latency strip: section %ld title '%@' is not Active/Installed, skipped", (long)indexPath.section, titleText]);
            return;
        }
        objc_setAssociatedObject(header, SSStripDeferredKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BOOL wasVerified = SSStripVerifiedSection == indexPath.section;
        SSStripVerifiedSection = indexPath.section;
        UIView *host = [header respondsToSelector:@selector(contentView)] ? [(id)header contentView] : header;
        SSLatencyStripView *strip = nil;
        UIView *tagged = [header viewWithTag:SSLatencyStripTag];
        if ([tagged isKindOfClass:SSLatencyStripView.class]) {
            strip = (SSLatencyStripView *)tagged;
        } else if (tagged) {
            SSStripLogOnce(@"tagcollision", @"latency strip: strip tag collides with a SideStore view, skipped");
            return;
        }
        if (!strip) {
            strip = [[SSLatencyStripView alloc] init];
            strip.tag = SSLatencyStripTag;
            strip.translatesAutoresizingMaskIntoConstraints = NO;
            strip.hidden = YES;
            [host addSubview:strip];
            [NSLayoutConstraint activateConstraints:@[
                [strip.leadingAnchor constraintEqualToAnchor:host.leadingAnchor constant:16],
                [strip.trailingAnchor constraintEqualToAnchor:host.trailingAnchor constant:-16],
                [strip.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
                [strip.heightAnchor constraintEqualToConstant:SSLatencyStripHeight],
            ]];
            if (!SSStripViews) {
                SSStripViews = [NSHashTable weakObjectsHashTable];
            }
            [SSStripViews addObject:strip];
            ZCSSLog([NSString stringWithFormat:@"latency strip: installed in Active header section=%ld", (long)indexPath.section]);
        }
        strip.collectionView = collectionView;
        strip.titleLabelRef = title;
        strip.buttonRef = button;
        [host bringSubviewToFront:strip];
        [header layoutIfNeeded];
        [strip render];
        [strip alignTitle];
        if (!wasVerified) {
            [collectionView.collectionViewLayout invalidateLayout];
            ZCSSLog([NSString stringWithFormat:@"latency strip: Active header verified section=%ld, layout invalidated for strip height", (long)indexPath.section]);
            __weak SSLatencyStripView *weakStrip = strip;
            __weak UICollectionReusableView *weakHeader = header;
            __weak UICollectionView *weakCollectionView = collectionView;
            dispatch_async(dispatch_get_main_queue(), ^{
                UICollectionReusableView *h = weakHeader;
                SSLatencyStripView *s = weakStrip;
                if (!h || !s) {
                    return;
                }
                [h layoutIfNeeded];
                [s render];
                [s alignTitle];
            });
            // 2.0.0.75: an invalidate issued from inside
            // willDisplay/dequeue can be dropped by the
            // in-flight layout pass, so the header never
            // grew on device. Re-invalidate once the
            // pass has settled and log the result.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UICollectionView *cv = weakCollectionView;
                UICollectionReusableView *h = weakHeader;
                SSLatencyStripView *s = weakStrip;
                if (!cv || !h || !s || !h.window) {
                    return;
                }
                [cv.collectionViewLayout invalidateLayout];
                [cv layoutIfNeeded];
                [s render];
                [s alignTitle];
                ZCSSLog([NSString stringWithFormat:@"latency strip: settle headerHeight=%.0f stripHidden=%d stripFrame=%@",
                    CGRectGetHeight(h.bounds), s.hidden ? 1 : 0, NSStringFromCGRect(s.frame)]);
            });
        }
        SSLatencyStripSweep(NO, NO, @"configure");
    } @catch (NSException *exception) {
        SSStripRemoveFromHeader(header);
        ZCSSLog([NSString stringWithFormat:@"latency strip: configure failed %@, strip removed", exception]);
    }
}

static UICollectionReusableView *SSMyApps_hook_viewForSupplementary(id self, SEL cmd, UICollectionView *collectionView, NSString *kind, NSIndexPath *indexPath) {
    UICollectionReusableView *view = SSMyApps_orig_viewForSupplementary
        ? SSMyApps_orig_viewForSupplementary(self, cmd, collectionView, kind, indexPath) : nil;
    if (view) {
        SSStripConfigureHeader(collectionView, view, kind, indexPath);
    }
    return view;
}

/// The original IMP recorded for a runtime-wrapped
/// class, walking up superclasses (2.0.0.74).
static IMP SSStripOrigIMP(NSDictionary<NSString *, NSValue *> *imps, Class cls) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        NSValue *value = imps[NSStringFromClass(c)];
        if (value) {
            return (IMP)[value pointerValue];
        }
    }
    return NULL;
}

static CGSize SSMyApps_hook_referenceSizeForHeader(id self, SEL cmd, UICollectionView *collectionView, UICollectionViewLayout *layout, NSInteger section) {
    CGSize size = CGSizeZero;
    IMP delegateOrig = SSStripOrigIMP(SSStripDelegateHeightOrigIMPs, [self class]);
    if (delegateOrig) {
        size = ((CGSize (*)(id, SEL, UICollectionView *, UICollectionViewLayout *, NSInteger))delegateOrig)(self, cmd, collectionView, layout, section);
    } else if (SSMyApps_orig_referenceSizeForHeader) {
        size = SSMyApps_orig_referenceSizeForHeader(self, cmd, collectionView, layout, section);
    } else if (SSStripReferenceSizeAdded && [layout isKindOfClass:UICollectionViewFlowLayout.class]) {
        size = ((UICollectionViewFlowLayout *)layout).headerReferenceSize;
    }
    if (SSStripVerifiedSection >= 0 && section == SSStripVerifiedSection) {
        // 2.0.0.75: a zero reference height (header
        // self-sized by constraints) used to skip the
        // growth entirely, leaving the strip no room.
        // Fall back to a title-row height so the grown
        // header always holds title + strip.
        if (size.height <= 0) {
            size.height = 52;
        }
        if (size.width <= 0 && collectionView) {
            size.width = CGRectGetWidth(collectionView.bounds);
        }
        size.height += SSLatencyStripExtraHeight;
    }
    return size;
}

static CGSize SSMyApps_hook_sizeForSupplementary(id self, SEL cmd, UICollectionView *collectionView, UICollectionViewLayout *layout, NSString *kind, NSIndexPath *indexPath) {
    IMP delegateOrig = SSStripOrigIMP(SSStripDelegateHeightOrigIMPs, [self class]);
    CGSize size = delegateOrig
        ? ((CGSize (*)(id, SEL, UICollectionView *, UICollectionViewLayout *, NSString *, NSIndexPath *))delegateOrig)(self, cmd, collectionView, layout, kind, indexPath)
        : (SSMyApps_orig_sizeForSupplementary
            ? SSMyApps_orig_sizeForSupplementary(self, cmd, collectionView, layout, kind, indexPath) : CGSizeZero);
    if ([kind isEqualToString:UICollectionElementKindSectionHeader] &&
        SSStripVerifiedSection >= 0 && indexPath.section == SSStripVerifiedSection) {
        if (size.height <= 0) {
            size.height = 52;
        }
        size.height += SSLatencyStripExtraHeight;
    }
    return size;
}

/// The real dataSource's supplementary method, wrapped
/// at runtime (2.0.0.74): SideStore serves My Apps
/// through CompositeCollectionViewPrefetchingDataSource,
/// not MyAppsViewController, so the mount follows the
/// class actually on the collection view.
static UICollectionReusableView *SSStripDataSource_hook_viewForSupplementary(id self, SEL cmd, UICollectionView *collectionView, NSString *kind, NSIndexPath *indexPath) {
    IMP orig = SSStripOrigIMP(SSStripDataSourceOrigIMPs, [self class]);
    UICollectionReusableView *view = orig
        ? ((UICollectionReusableView *(*)(id, SEL, UICollectionView *, NSString *, NSIndexPath *))orig)(self, cmd, collectionView, kind, indexPath)
        : nil;
    if (view) {
        SSStripConfigureHeader(collectionView, view, kind, indexPath);
    }
    return view;
}

/// willDisplay backstop (2.0.0.74): the delegate sees
/// every header with its title already set, whatever
/// object the dataSource is.
static void SSMyApps_hook_willDisplaySupplementary(id self, SEL cmd, UICollectionView *collectionView, UICollectionReusableView *view, NSString *kind, NSIndexPath *indexPath) {
    if (SSMyApps_orig_willDisplaySupplementary) {
        SSMyApps_orig_willDisplaySupplementary(self, cmd, collectionView, view, kind, indexPath);
    }
    if (view) {
        SSStripConfigureHeader(collectionView, view, kind, indexPath);
    }
}

/// Configures a header found on screen, locating its
/// collection view and section by identity (2.0.0.74).
static void SSStripConfigureVisibleHeader(UICollectionReusableView *header) {
    UIView *ancestor = header.superview;
    while (ancestor && ![ancestor isKindOfClass:UICollectionView.class]) {
        ancestor = ancestor.superview;
    }
    UICollectionView *collectionView = (UICollectionView *)ancestor;
    if (!collectionView) {
        return;
    }
    for (NSInteger section = 0; section < collectionView.numberOfSections; section++) {
        NSIndexPath *indexPath = [NSIndexPath indexPathForItem:0 inSection:section];
        if ([collectionView supplementaryViewForElementKind:UICollectionElementKindSectionHeader atIndexPath:indexPath] == header) {
            SSStripConfigureHeader(collectionView, header, UICollectionElementKindSectionHeader, indexPath);
            return;
        }
    }
}

/// Configures every header the collection view is
/// currently showing (2.0.0.74): covers headers
/// created before the runtime dataSource wrap landed.
static void SSStripConfigureVisibleHeaders(UICollectionView *collectionView) {
    if (!collectionView) {
        return;
    }
    for (NSInteger section = 0; section < collectionView.numberOfSections; section++) {
        NSIndexPath *indexPath = [NSIndexPath indexPathForItem:0 inSection:section];
        UICollectionReusableView *header = [collectionView supplementaryViewForElementKind:UICollectionElementKindSectionHeader atIndexPath:indexPath];
        if (header) {
            SSStripConfigureHeader(collectionView, header, UICollectionElementKindSectionHeader, indexPath);
        }
    }
}

/// Compositional layouts size supplementary views through
/// fitting attributes, not the flow delegate: grow only
/// headers that already carry a verified strip, and only
/// under a compositional layout (the flow path grows
/// through the delegate hooks above, never twice).
static UICollectionViewLayoutAttributes *SSStripHeader_hook_preferredAttributes(UICollectionReusableView *self, SEL cmd, UICollectionViewLayoutAttributes *layoutAttributes) {
    UICollectionViewLayoutAttributes *attributes = SSStripHeader_orig_preferredAttributes
        ? SSStripHeader_orig_preferredAttributes(self, cmd, layoutAttributes) : layoutAttributes;
    @try {
        if (!attributes || ![attributes.representedElementKind isEqualToString:UICollectionElementKindSectionHeader]) {
            return attributes;
        }
        UIView *tagged = [self viewWithTag:SSLatencyStripTag];
        if (![tagged isKindOfClass:SSLatencyStripView.class]) {
            return attributes;
        }
        UICollectionView *collectionView = [(SSLatencyStripView *)tagged collectionView];
        BOOL compositional = [collectionView.collectionViewLayout isKindOfClass:UICollectionViewCompositionalLayout.class];
        if (attributes.size.height <= 0) {
            return attributes;
        }
        // 2.0.0.75: flow layouts that self-size headers
        // also consult fitting attributes; grow there
        // too, but only while the header is still
        // title-row sized, so a header already grown by
        // the delegate hooks never grows twice.
        if (!compositional && attributes.size.height > 70) {
            return attributes;
        }
        UICollectionViewLayoutAttributes *grown = [attributes copy];
        CGSize size = grown.size;
        size.height += SSLatencyStripExtraHeight;
        grown.size = size;
        return grown;
    } @catch (NSException *exception) {
        return attributes;
    }
}

static void SSStripHeader_hook_layoutSubviews(UIView *self, SEL cmd) {
    if (SSStripHeader_orig_layoutSubviews) {
        SSStripHeader_orig_layoutSubviews(self, cmd);
    }
    UIView *tagged = [self viewWithTag:SSLatencyStripTag];
    if ([tagged isKindOfClass:SSLatencyStripView.class]) {
        [(SSLatencyStripView *)tagged alignTitle];
        return;
    }
    // Backstop (2.0.0.74): a header on screen with no
    // strip tries to mount once per distinct title, so
    // a title set after creation (or a trigger that
    // never fired) still lands, without retrying on
    // every layout pass.
    if (!self.window) {
        return;
    }
    UILabel *title = nil;
    SSStripFindTitleAndButton((UICollectionReusableView *)self, &title, NULL);
    NSString *signature = title.text ?: @"";
    if ([signature isEqualToString:objc_getAssociatedObject(self, SSStripLayoutAttemptKey)]) {
        return;
    }
    objc_setAssociatedObject(self, SSStripLayoutAttemptKey, signature, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SSStripConfigureVisibleHeader((UICollectionReusableView *)self);
}

static void SSStripHeader_hook_didMoveToWindow(UIView *self, SEL cmd) {
    if (SSStripHeader_orig_didMoveToWindow) {
        SSStripHeader_orig_didMoveToWindow(self, cmd);
    }
    if (!self.window) {
        return;
    }
    __weak UICollectionReusableView *weakHeader = (UICollectionReusableView *)self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UICollectionReusableView *header = weakHeader;
        if (header && header.window) {
            SSStripConfigureVisibleHeader(header);
        }
    });
}

static void SSMyApps_hook_viewDidAppear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSMyApps_orig_viewDidAppear) {
        SSMyApps_orig_viewDidAppear(self, cmd, animated);
    }
    // Follow the real dataSource/delegate (2.0.0.74):
    // SideStore serves My Apps through a composite
    // dataSource object, so the runtime classes found
    // here are wrapped and the headers already on
    // screen are configured immediately.
    UICollectionView *collectionView = [(UICollectionViewController *)self collectionView];
    SSStripWrapRuntimeMounts(collectionView, self);
    SSStripConfigureVisibleHeaders(collectionView);
    SSLatencyStripRefreshAll();
    SSLatencyStripSweep(NO, NO, @"appear");
}

/// Wraps an instance method on cls, whether cls owns it
/// or inherits it: an inherited method gains an override
/// on cls (the superclass keeps its own IMP, returned as
/// the original), an owned method is replaced in place.
static BOOL SSStripWrapMethod(Class cls, SEL sel, IMP newIMP, IMP *origOut) {
    if (!cls || !sel || !newIMP || !origOut) {
        return NO;
    }
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        return NO;
    }
    IMP orig = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    if (!orig || !types) {
        return NO;
    }
    if (class_addMethod(cls, sel, newIMP, types)) {
        *origOut = orig;
        return YES;
    }
    *origOut = orig;
    method_setImplementation(method, newIMP);
    return YES;
}

/// Wraps the supplementary method of the class that
/// actually serves My Apps headers, and the header
/// height method of the delegate when the delegate
/// isn't MyAppsViewController (2.0.0.74). Each class
/// is wrapped once; the mount state is logged so a
/// device log names the exact classes involved.
static void SSStripWrapRuntimeMounts(UICollectionView *collectionView, UIViewController *viewController) {
    if (!collectionView) {
        return;
    }
    @try {
        Class dataSourceClass = collectionView.dataSource ? [collectionView.dataSource class] : Nil;
        Class delegateClass = collectionView.delegate ? [collectionView.delegate class] : Nil;
        SSStripLogOnce([NSString stringWithFormat:@"mounts|%@|%@|%@",
                            NSStringFromClass(dataSourceClass), NSStringFromClass(delegateClass),
                            NSStringFromClass(collectionView.collectionViewLayout.class)],
            [NSString stringWithFormat:@"latency strip: My Apps mounts dataSource=%@ delegate=%@ layout=%@ sections=%ld",
                NSStringFromClass(dataSourceClass), NSStringFromClass(delegateClass),
                NSStringFromClass(collectionView.collectionViewLayout.class), (long)collectionView.numberOfSections]);
        SEL supplementarySel = @selector(collectionView:viewForSupplementaryElementOfKind:atIndexPath:);
        if (dataSourceClass && !SSStripDataSourceOrigIMPs[NSStringFromClass(dataSourceClass)] &&
            class_getInstanceMethod(dataSourceClass, supplementarySel)) {
            IMP orig = NULL;
            if (SSStripWrapMethod(dataSourceClass, supplementarySel, (IMP)SSStripDataSource_hook_viewForSupplementary, &orig)) {
                if (!SSStripDataSourceOrigIMPs) {
                    SSStripDataSourceOrigIMPs = [NSMutableDictionary dictionary];
                }
                SSStripDataSourceOrigIMPs[NSStringFromClass(dataSourceClass)] = [NSValue valueWithPointer:(void *)orig];
                ZCSSLog([NSString stringWithFormat:@"latency strip: dataSource wrapped class=%@", NSStringFromClass(dataSourceClass)]);
            } else {
                SSStripLogOnce([NSString stringWithFormat:@"dswrapfail|%@", NSStringFromClass(dataSourceClass)],
                    [NSString stringWithFormat:@"latency strip: dataSource wrap failed class=%@, willDisplay/header backstops remain", NSStringFromClass(dataSourceClass)]);
            }
        }
        if (delegateClass && delegateClass != [viewController class] &&
            !SSStripDelegateHeightOrigIMPs[NSStringFromClass(delegateClass)]) {
            SEL sizeSel = @selector(collectionView:layout:sizeForSupplementaryViewOfKind:atIndexPath:);
            SEL referenceSel = @selector(collectionView:layout:referenceSizeForHeaderInSection:);
            IMP orig = NULL;
            BOOL wrapped = NO;
            if (class_getInstanceMethod(delegateClass, sizeSel)) {
                wrapped = SSStripWrapMethod(delegateClass, sizeSel, (IMP)SSMyApps_hook_sizeForSupplementary, &orig);
            } else if (class_getInstanceMethod(delegateClass, referenceSel)) {
                wrapped = SSStripWrapMethod(delegateClass, referenceSel, (IMP)SSMyApps_hook_referenceSizeForHeader, &orig);
            }
            if (wrapped) {
                if (!SSStripDelegateHeightOrigIMPs) {
                    SSStripDelegateHeightOrigIMPs = [NSMutableDictionary dictionary];
                }
                SSStripDelegateHeightOrigIMPs[NSStringFromClass(delegateClass)] = [NSValue valueWithPointer:(void *)orig];
                ZCSSLog([NSString stringWithFormat:@"latency strip: delegate height wrapped class=%@", NSStringFromClass(delegateClass)]);
            }
        }
    } @catch (NSException *exception) {
        ZCSSLog([NSString stringWithFormat:@"latency strip: runtime mount wrap failed %@, backstops remain", exception]);
    }
}

static void SSInstallLatencyStrip(void) {
    if (SSStripInstalled) {
        ZCSSLog(@"latency strip: already installed");
        return;
    }
    if (!SSLatencyStripEnabled()) {
        ZCSSLog(@"latency strip: disabled by zc.ssLatencyStripEnabled, hooks skipped");
        return;
    }
    Class myAppsClass = NSClassFromString(@"SideStore.MyAppsViewController") ?: PrivClass(MyAppsViewController);
    if (!myAppsClass) {
        ZCSSLog(@"latency strip: MyAppsViewController class missing, skipped");
        return;
    }
    SSStripHeaderClass = NSClassFromString(@"SideStore.InstalledAppsCollectionHeaderView") ?: PrivClass(InstalledAppsCollectionHeaderView);
    if (!SSStripHeaderClass || ![SSStripHeaderClass isSubclassOfClass:UICollectionReusableView.class]) {
        ZCSSLog(@"latency strip: InstalledAppsCollectionHeaderView class missing, skipped");
        return;
    }
    SEL supplementarySel = @selector(collectionView:viewForSupplementaryElementOfKind:atIndexPath:);
    if (!class_getInstanceMethod(myAppsClass, supplementarySel)) {
        ZCSSLog(@"latency strip: MyApps supplementary data source method missing, skipped");
        return;
    }
    if (!class_getInstanceMethod(myAppsClass, @selector(viewDidAppear:))) {
        ZCSSLog(@"latency strip: MyApps viewDidAppear missing, skipped");
        return;
    }
    IMP orig = NULL;
    if (!SSStripWrapMethod(myAppsClass, supplementarySel, (IMP)SSMyApps_hook_viewForSupplementary, &orig)) {
        ZCSSLog(@"latency strip: supplementary wrap failed, skipped");
        return;
    }
    SSMyApps_orig_viewForSupplementary = (UICollectionReusableView *(*)(id, SEL, UICollectionView *, NSString *, NSIndexPath *))orig;
    // Header height: sizeForSupplementary wins when
    // SideStore implements it; otherwise
    // referenceSizeForHeaderInSection, wrapped when
    // present and added (reproducing headerReferenceSize)
    // when the storyboard flow layout carries the size.
    NSString *heightStrategy = nil;
    SEL sizeSel = @selector(collectionView:layout:sizeForSupplementaryViewOfKind:atIndexPath:);
    SEL referenceSel = @selector(collectionView:layout:referenceSizeForHeaderInSection:);
    // When SideStore implements sizeForSupplementary, the
    // flow layout never consults referenceSize, so a
    // failed size wrap must fail closed rather than fall
    // through to an inert referenceSize wrap.
    BOOL sizeImplemented = class_getInstanceMethod(myAppsClass, sizeSel) != NULL;
    if (sizeImplemented &&
        SSStripWrapMethod(myAppsClass, sizeSel, (IMP)SSMyApps_hook_sizeForSupplementary, &orig)) {
        SSMyApps_orig_sizeForSupplementary = (CGSize (*)(id, SEL, UICollectionView *, UICollectionViewLayout *, NSString *, NSIndexPath *))orig;
        heightStrategy = @"sizeForSupplementary";
    }
    if (!sizeImplemented && !heightStrategy && class_getInstanceMethod(myAppsClass, referenceSel) &&
        SSStripWrapMethod(myAppsClass, referenceSel, (IMP)SSMyApps_hook_referenceSizeForHeader, &orig)) {
        SSMyApps_orig_referenceSizeForHeader = (CGSize (*)(id, SEL, UICollectionView *, UICollectionViewLayout *, NSInteger))orig;
        heightStrategy = @"referenceSize";
    }
    if (!sizeImplemented && !heightStrategy) {
        struct objc_method_description description = protocol_getMethodDescription(@protocol(UICollectionViewDelegateFlowLayout), referenceSel, NO, YES);
        const char *types = description.types ?: "{CGSize=dd}@:@@l";
        if (class_addMethod(myAppsClass, referenceSel, (IMP)SSMyApps_hook_referenceSizeForHeader, types)) {
            SSStripReferenceSizeAdded = YES;
            heightStrategy = @"referenceSize-added";
        }
    }
    if (!heightStrategy) {
        Method supplementaryMethod = class_getInstanceMethod(myAppsClass, supplementarySel);
        if (supplementaryMethod && SSMyApps_orig_viewForSupplementary) {
            method_setImplementation(supplementaryMethod, (IMP)SSMyApps_orig_viewForSupplementary);
        }
        SSMyApps_orig_viewForSupplementary = NULL;
        ZCSSLog(@"latency strip: no header height hook point, supplementary wrap rolled back, skipped");
        return;
    }
    BOOL preferredOK = SSStripWrapMethod(SSStripHeaderClass, @selector(preferredLayoutAttributesFittingAttributes:), (IMP)SSStripHeader_hook_preferredAttributes, &orig);
    if (preferredOK) {
        SSStripHeader_orig_preferredAttributes = (UICollectionViewLayoutAttributes *(*)(UICollectionReusableView *, SEL, UICollectionViewLayoutAttributes *))orig;
        SSStripCompositionalSupported = YES;
    } else {
        ZCSSLog(@"latency strip: preferred-attributes wrap failed, compositional layouts will fail closed");
    }
    BOOL layoutOK = SSStripWrapMethod(SSStripHeaderClass, @selector(layoutSubviews), (IMP)SSStripHeader_hook_layoutSubviews, &orig);
    if (layoutOK) {
        SSStripHeader_orig_layoutSubviews = (void (*)(UIView *, SEL))orig;
    } else {
        ZCSSLog(@"latency strip: header layoutSubviews wrap failed, title alignment falls back to configure-time passes");
    }
    BOOL moveOK = SSStripWrapMethod(SSStripHeaderClass, @selector(didMoveToWindow), (IMP)SSStripHeader_hook_didMoveToWindow, &orig);
    if (moveOK) {
        SSStripHeader_orig_didMoveToWindow = (void (*)(UIView *, SEL))orig;
    } else {
        ZCSSLog(@"latency strip: header didMoveToWindow wrap failed, other mount triggers remain");
    }
    // willDisplay backstop (2.0.0.74): wrap
    // MyAppsViewController's willDisplaySupplementary
    // when SideStore implements it, add it when it
    // doesn't (the delegate is the view controller, so
    // an added optional delegate method is called).
    BOOL willDisplayOK = NO;
    SEL willDisplaySel = @selector(collectionView:willDisplaySupplementaryView:forElementKind:atIndexPath:);
    if (class_getInstanceMethod(myAppsClass, willDisplaySel)) {
        willDisplayOK = SSStripWrapMethod(myAppsClass, willDisplaySel, (IMP)SSMyApps_hook_willDisplaySupplementary, &orig);
        if (willDisplayOK) {
            SSMyApps_orig_willDisplaySupplementary = (void (*)(id, SEL, UICollectionView *, UICollectionReusableView *, NSString *, NSIndexPath *))orig;
        }
    } else {
        struct objc_method_description description = protocol_getMethodDescription(@protocol(UICollectionViewDelegate), willDisplaySel, NO, YES);
        const char *types = description.types ?: "v@:@@@@" ;
        willDisplayOK = class_addMethod(myAppsClass, willDisplaySel, (IMP)SSMyApps_hook_willDisplaySupplementary, types);
    }
    if (!willDisplayOK) {
        ZCSSLog(@"latency strip: willDisplaySupplementary wrap failed, dataSource/header backstops remain");
    }
    if (SSStripWrapMethod(myAppsClass, @selector(viewDidAppear:), (IMP)SSMyApps_hook_viewDidAppear, &orig)) {
        SSMyApps_orig_viewDidAppear = (void (*)(UIViewController *, SEL, BOOL))orig;
    } else {
        ZCSSLog(@"latency strip: viewDidAppear wrap failed, sweeps ride header configuration only");
    }
    SSStripViews = [NSHashTable weakObjectsHashTable];
    SSStripLastSelectionSignature = SSStripSelectionSignature();
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSString *signature = SSStripSelectionSignature();
        if ([signature isEqualToString:SSStripLastSelectionSignature]) {
            return;
        }
        SSStripLastSelectionSignature = signature;
        SSLatencyStripRefreshAll();
        SSLatencyStripSweep(YES, NO, @"selection");
    }];
    SSStripInstalled = YES;
    ZCSSLog([NSString stringWithFormat:@"latency strip: hooks installed myApps=%@ header=%@ height=%@ preferred=%d layout=%d move=%d willDisplay=%d liveProcess=%d",
        NSStringFromClass(myAppsClass), NSStringFromClass(SSStripHeaderClass), heightStrategy,
        preferredOK ? 1 : 0, layoutOK ? 1 : 0, moveOK ? 1 : 0, willDisplayOK ? 1 : 0, NSUserDefaults.isLiveProcess ? 1 : 0]);
}

#pragma mark - News tab removal

/// SideStore's News tab is dead weight in zContainer (Jonny,
/// 2026-12-18): remove it host-side. SS's tab bar is a storyboard
/// UITabBarController (verified in the embedded binary:
/// NewsViewController / MyAppsViewController in Main.storyboardc),
/// so filtering the viewControllers array is enough.
///
/// The 2.0.0.4 attempt failed on device. Two holes, both fixed
/// here: (1) storyboard/KVC assigns tabs through the plain
/// `setViewControllers:` setter, bypassing a swizzle of only
/// `setViewControllers:animated:`; (2) the scene-activation walk
/// only checked window.rootViewController, but the guest root
/// wraps the tab controller deeper in the hierarchy. This version
/// swizzles both setters, deep-walks every window's VC tree,
/// retries briefly while storyboard stacks settle, and matches
/// News by several signals (any nav-stack class containing
/// "News", tab title News/新闻， accessibility identifier).
/// No match leaves tabs untouched and logs what was seen.

static void (*SSUITabBarController_orig_setViewControllersAnimated)(UITabBarController *self, SEL cmd, NSArray<UIViewController *> *viewControllers, BOOL animated) = NULL;
static void (*SSUITabBarController_orig_setViewControllers)(UITabBarController *self, SEL cmd, NSArray<UIViewController *> *viewControllers) = NULL;
static const void *SSNewsLandingFixedKey = &SSNewsLandingFixedKey;
static const void *SSNewsRemovedKey = &SSNewsRemovedKey;
static const void *SSNewsAttemptsKey = &SSNewsAttemptsKey;

static NSArray<UIViewController *> *SSNavStack(UIViewController *vc) {
    if ([vc isKindOfClass:UINavigationController.class]) {
        return ((UINavigationController *)vc).viewControllers ?: @[];
    }
    return vc ? @[vc] : @[];
}

static BOOL SSClassContains(UIViewController *vc, NSString *needle) {
    return [NSStringFromClass(vc.class) containsString:needle];
}

static BOOL SSViewControllerIsNews(UIViewController *vc, NSString **signalOut) {
    for (UIViewController *inner in SSNavStack(vc)) {
        if (SSClassContains(inner, @"News")) {
            if (signalOut) *signalOut = [NSString stringWithFormat:@"class %@", NSStringFromClass(inner.class)];
            return YES;
        }
    }
    NSString *title = vc.tabBarItem.title;
    if (title && ([title caseInsensitiveCompare:@"News"] == NSOrderedSame || [title containsString:@"新闻"])) {
        if (signalOut) *signalOut = [NSString stringWithFormat:@"title %@", title];
        return YES;
    }
    NSString *aid = vc.tabBarItem.accessibilityIdentifier;
    if (aid && [aid rangeOfString:@"news" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        if (signalOut) *signalOut = [NSString stringWithFormat:@"accessibility %@", aid];
        return YES;
    }
    for (UIViewController *inner in SSNavStack(vc)) {
        NSString *innerTitle = inner.navigationItem.title ?: inner.title;
        if (innerTitle && ([innerTitle caseInsensitiveCompare:@"News"] == NSOrderedSame || [innerTitle containsString:@"新闻"])) {
            if (signalOut) *signalOut = [NSString stringWithFormat:@"inner title %@", innerTitle];
            return YES;
        }
    }
    return NO;
}

static BOOL SSViewControllerIsMyApps(UIViewController *vc) {
    for (UIViewController *inner in SSNavStack(vc)) {
        if (SSClassContains(inner, @"MyApps")) {
            return YES;
        }
    }
    NSString *title = vc.tabBarItem.title;
    return title && ([title caseInsensitiveCompare:@"My Apps"] == NSOrderedSame || [title containsString:@"我的应用"]);
}

static NSString *SSTabSummary(NSArray<UIViewController *> *viewControllers) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (UIViewController *vc in viewControllers) {
        NSMutableArray<NSString *> *stack = [NSMutableArray array];
        for (UIViewController *inner in SSNavStack(vc)) {
            [stack addObject:NSStringFromClass(inner.class)];
        }
        [parts addObject:[NSString stringWithFormat:@"%@(%@)", vc.tabBarItem.title ?: @"(untitled)", [stack componentsJoinedByString:@">"]]];
    }
    return [parts componentsJoinedByString:@", "];
}

static void SSRemoveNewsTabIfNeeded(UITabBarController *tabController) {
    if (objc_getAssociatedObject(tabController, SSNewsRemovedKey)) {
        return;
    }
    NSArray<UIViewController *> *tabs = tabController.viewControllers;
    if (tabs.count == 0) {
        return;
    }
    NSMutableArray<UIViewController *> *kept = [NSMutableArray array];
    NSString *signal = nil;
    BOOL removed = NO;
    for (UIViewController *vc in tabs) {
        NSString *sig = nil;
        if (SSViewControllerIsNews(vc, &sig)) {
            removed = YES;
            signal = sig;
        } else {
            [kept addObject:vc];
        }
    }
    if (!removed) {
        // Setters pre-filter (2.0.0.6), so a clean pass means News
        // never reached the tab bar. Mark done; later additions
        // still pass through the filtering setters.
        objc_setAssociatedObject(tabController, SSNewsRemovedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ZCSSLog([NSString stringWithFormat:@"news tab: none present (pre-filtered), tabs: %@", SSTabSummary(tabs)]);
        return;
    }
    if (kept.count == 0) {
        ZCSSLog(@"news tab: removal would leave zero tabs, leaving untouched");
        return;
    }
    objc_setAssociatedObject(tabController, SSNewsRemovedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIViewController *selectedBefore = tabController.selectedViewController;
    BOOL selectionRemoved = selectedBefore && SSViewControllerIsNews(selectedBefore, NULL);
    if (SSUITabBarController_orig_setViewControllersAnimated) {
        SSUITabBarController_orig_setViewControllersAnimated(tabController, @selector(setViewControllers:animated:), kept, NO);
    } else if (SSUITabBarController_orig_setViewControllers) {
        SSUITabBarController_orig_setViewControllers(tabController, @selector(setViewControllers:), kept);
    } else {
        tabController.viewControllers = kept;
    }
    ZCSSLog([NSString stringWithFormat:@"news tab removed (signal: %@), remaining: %@", signal ?: @"?", SSTabSummary(kept)]);
    // Land on My Apps once, when SS had selected News (or the
    // default first tab). Later user choices are left alone.
    if (!objc_getAssociatedObject(tabController, SSNewsLandingFixedKey)) {
        objc_setAssociatedObject(tabController, SSNewsLandingFixedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (selectionRemoved || tabController.selectedIndex == 0) {
            for (NSUInteger i = 0; i < kept.count; i++) {
                if (SSViewControllerIsMyApps(kept[i])) {
                    tabController.selectedIndex = i;
                    ZCSSLog([NSString stringWithFormat:@"news tab: landed on My Apps index=%lu", (unsigned long)i]);
                    break;
                }
            }
        }
    }
}

static void SSCollectTabControllers(UIViewController *vc, NSMutableArray<UITabBarController *> *out, NSUInteger depth) {
    if (!vc || depth > 8) {
        return;
    }
    if ([vc isKindOfClass:UITabBarController.class] && ![out containsObject:(UITabBarController *)vc]) {
        [out addObject:(UITabBarController *)vc];
    }
    for (UIViewController *child in vc.childViewControllers) {
        SSCollectTabControllers(child, out, depth + 1);
    }
    if (vc.presentedViewController) {
        SSCollectTabControllers(vc.presentedViewController, out, depth + 1);
    }
}

static void SSSweepNewsTabs(void) {
    NSMutableArray<UITabBarController *> *found = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            SSCollectTabControllers(window.rootViewController, found, 0);
        }
    }
    for (UITabBarController *tabController in found) {
        SSRemoveNewsTabIfNeeded(tabController);
    }
}


#pragma mark - Native swipe back (2.0.0.57, reworked 2.0.0.58)

/// Gives SideStore's last swipe somewhere to go:
/// pages pop level by level on UIKit's own
/// interactive pop recognizer, untouched, and a
/// root-level edge swipe closes the guest window
/// back to the desktop. The root swipe is a
/// separate edge recognizer that only begins at
/// the root. The pop recognizer's delegate is
/// UIKit's own and must never be replaced —
/// replacing it breaks the pop transition itself
/// (the .57 hook did, and swipe-back died with
/// it). The signing chain is untouched.
@interface SSRootSwipeHelper : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UINavigationController *nav;
@end

@implementation SSRootSwipeHelper
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    // Only at the root; with a page pushed the
    // native pop recognizer owns the edge.
    return self.nav.viewControllers.count <= 1;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}
- (void)rootSwipeChanged:(UIScreenEdgePanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) {
        return;
    }
    if (!self.nav || self.nav.viewControllers.count > 1) {
        return;
    }
    if ([gesture translationInView:gesture.view].x > 60) {
        ZCSSLog(@"swipe back: root swipe, closing to desktop");
        // The guest window closes when the guest
        // process ends; SS is at its root, so no
        // signing operation is in flight.
        dispatch_async(dispatch_get_main_queue(), ^{
            exit(0);
        });
    }
}
@end

static const void *SSPopInstalledKey = &SSPopInstalledKey;

static void SSInstallPopGestureOnNav(UINavigationController *nav) {
    nav.interactivePopGestureRecognizer.enabled = YES;
    if (objc_getAssociatedObject(nav, SSPopInstalledKey)) {
        return;
    }
    SSRootSwipeHelper *helper = [[SSRootSwipeHelper alloc] init];
    helper.nav = nav;
    UIScreenEdgePanGestureRecognizer *swipe = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:helper action:@selector(rootSwipeChanged:)];
    swipe.edges = UIRectEdgeLeft;
    swipe.delegate = helper;
    swipe.cancelsTouchesInView = NO;
    [nav.view addGestureRecognizer:swipe];
    objc_setAssociatedObject(nav, SSPopInstalledKey, helper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void SSCollectNavControllers(UIViewController *vc, NSMutableArray<UINavigationController *> *out, NSUInteger depth) {
    if (!vc || depth > 8) {
        return;
    }
    if ([vc isKindOfClass:UINavigationController.class] && ![out containsObject:(UINavigationController *)vc]) {
        [out addObject:(UINavigationController *)vc];
    }
    for (UIViewController *child in vc.childViewControllers) {
        SSCollectNavControllers(child, out, depth + 1);
    }
    if (vc.presentedViewController) {
        SSCollectNavControllers(vc.presentedViewController, out, depth + 1);
    }
}

static void SSSweepPopGestures(void) {
    NSMutableArray<UINavigationController *> *found = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            SSCollectNavControllers(window.rootViewController, found, 0);
        }
    }
    for (UINavigationController *nav in found) {
        SSInstallPopGestureOnNav(nav);
    }
}

static void SSScheduleNewsSweeps(void) {
    // Storyboard stacks and tab items settle over the first
    // runloops; sweep a few times, bounded. Removal marks the
    // controller, so later sweeps are no-ops.
    dispatch_async(dispatch_get_main_queue(), ^{ SSSweepNewsTabs(); SSSweepPopGestures(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ SSSweepNewsTabs(); SSSweepPopGestures(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ SSSweepNewsTabs(); SSSweepPopGestures(); });
}

// Filter BEFORE the original setter runs (2.0.0.6): the News tab
// must never reach a rendered frame. Calling the original first and
// removing after flashed News on SS open.
static NSArray<UIViewController *> *SSFilterNewsTabs(NSArray<UIViewController *> *viewControllers) {
    NSMutableArray<UIViewController *> *kept = [NSMutableArray array];
    BOOL removed = NO;
    for (UIViewController *vc in viewControllers) {
        if (SSViewControllerIsNews(vc, NULL)) {
            removed = YES;
        } else {
            [kept addObject:vc];
        }
    }
    if (!removed || kept.count == 0) {
        return viewControllers;
    }
    return kept;
}

static void SSUITabBarController_hook_setViewControllersAnimated(UITabBarController *self, SEL cmd, NSArray<UIViewController *> *viewControllers, BOOL animated) {
    NSArray<UIViewController *> *filtered = SSFilterNewsTabs(viewControllers);
    if (SSUITabBarController_orig_setViewControllersAnimated) {
        SSUITabBarController_orig_setViewControllersAnimated(self, cmd, filtered, animated);
    }
    SSRemoveNewsTabIfNeeded(self);
    SSScheduleNewsSweeps();
}

static void SSUITabBarController_hook_setViewControllers(UITabBarController *self, SEL cmd, NSArray<UIViewController *> *viewControllers) {
    NSArray<UIViewController *> *filtered = SSFilterNewsTabs(viewControllers);
    if (SSUITabBarController_orig_setViewControllers) {
        SSUITabBarController_orig_setViewControllers(self, cmd, filtered);
    }
    SSRemoveNewsTabIfNeeded(self);
    SSScheduleNewsSweeps();
}

// Belt and braces: filter again in viewWillAppear, before the tab
// bar's first visible frame, for tabs assigned through any path the
// setters missed.
static void (*SSUITabBarController_orig_viewWillAppear)(UITabBarController *self, SEL cmd, BOOL animated) = NULL;
static void SSUITabBarController_hook_viewWillAppear(UITabBarController *self, SEL cmd, BOOL animated) {
    SSRemoveNewsTabIfNeeded(self);
    if (SSUITabBarController_orig_viewWillAppear) {
        SSUITabBarController_orig_viewWillAppear(self, cmd, animated);
    }
}

static void SSInstallNewsTabRemoval(void) {
    Method animatedMethod = class_getInstanceMethod(UITabBarController.class, @selector(setViewControllers:animated:));
    Method plainMethod = class_getInstanceMethod(UITabBarController.class, @selector(setViewControllers:));
    if (!animatedMethod && !plainMethod) {
        ZCSSLog(@"UITabBarController.setViewControllers missing, news tab removal skipped");
        return;
    }
    if (animatedMethod) {
        SSUITabBarController_orig_setViewControllersAnimated = (void (*)(UITabBarController *, SEL, NSArray<UIViewController *> *, BOOL))method_getImplementation(animatedMethod);
        method_setImplementation(animatedMethod, (IMP)SSUITabBarController_hook_setViewControllersAnimated);
    }
    if (plainMethod) {
        SSUITabBarController_orig_setViewControllers = (void (*)(UITabBarController *, SEL, NSArray<UIViewController *> *))method_getImplementation(plainMethod);
        method_setImplementation(plainMethod, (IMP)SSUITabBarController_hook_setViewControllers);
    }
    Method appearMethod = class_getInstanceMethod(UITabBarController.class, @selector(viewWillAppear:));
    if (appearMethod) {
        SSUITabBarController_orig_viewWillAppear = (void (*)(UITabBarController *, SEL, BOOL))method_getImplementation(appearMethod);
        method_setImplementation(appearMethod, (IMP)SSUITabBarController_hook_viewWillAppear);
    }
    // Tabs set before this hook landed, or assigned through a
    // path that skips both setters, are caught by sweeping the
    // whole VC tree whenever a scene activates.
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SSScheduleNewsSweeps();
    }];
    SSScheduleNewsSweeps();
    ZCSSLog(@"news tab removal hooks installed (both setters + tree sweep)");
}

#pragma mark - Installed-app icon fallback

/// My Apps icons for externally installed apps spin forever in the
/// zContainer guest: SS fetches them through the CoreDevice icon
/// service (idevice icon_service, verified in the embedded binary),
/// which never answers inside the guest. The host app icon works
/// because it resolves locally. Host-side fallback: when an
/// AppIconImageView inside an InstalledAppCollectionViewCell still
/// has no image (or its spinner is still running) a couple of
/// seconds after appearing, fill it from the app's source iconURL.
/// The bundleID/name -> iconURL map comes from the two sources the
/// host already claims (zc-ss + Jonny's Apps merged source);
/// downloads are cached under Library/Caches/ZCAppIcons. If SS's
/// own fetch lands later it simply overwrites ours. SS keeps no
/// disk cache for device icons (no such path in the binary), so a
/// runtime fill is the mechanism, not cache seeding.

static NSMutableDictionary<NSString *, NSString *> *SSIconURLByBundleID = nil;
static NSMutableDictionary<NSString *, NSString *> *SSIconURLByName = nil;
static BOOL SSIconSourcesFetched = NO;
static BOOL SSIconSourcesFetching = NO;
/// Sources that answered definitively (parseable JSON with an
/// apps array), whether or not they carried icons. Negative
/// caching waits for every source to be in this set: locking
/// an app out because one source answered while the other
/// failed on a bad network is how file-installed apps stayed
/// on the white placeholder (2.0.0.7).
static NSMutableSet<NSString *> *SSIconSourcesOK = nil;
static NSMutableSet<NSString *> *SSIconUnmatchedLogged = nil;

static BOOL SSIconAllSourcesOK(void) {
    return SSIconSourcesOK.count >= 2;
}
static void (*SSAppIconImageView_orig_setImage)(UIImageView *self, SEL cmd, UIImage *image) = NULL;
static void (*SSAppIconImageView_orig_didMoveToWindow)(UIView *self, SEL cmd) = NULL;

static NSString *SSIconCacheDirectory(void) {
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dir = [caches stringByAppendingPathComponent:@"ZCAppIcons"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *SSIconCacheKey(NSString *bundleID, NSString *name) {
    NSString *key = bundleID.length ? bundleID : name;
    if (!key.length) {
        return nil;
    }
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:"];
    return [[key componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
}

static NSUInteger SSIconMergeSourceJSON(NSData *data, NSString *sourceName) {
    if (!data.length) {
        return 0;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *apps = [json isKindOfClass:NSDictionary.class] ? json[@"apps"] : nil;
    if (![apps isKindOfClass:NSArray.class]) {
        ZCSSLog([NSString stringWithFormat:@"icon fallback: source %@ has no apps array", sourceName]);
        return 0;
    }
    if (!SSIconURLByBundleID) {
        SSIconURLByBundleID = [NSMutableDictionary dictionary];
        SSIconURLByName = [NSMutableDictionary dictionary];
    }
    NSUInteger added = 0;
    for (NSDictionary *app in apps) {
        if (![app isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSString *iconURL = app[@"iconURL"];
        if (![iconURL isKindOfClass:NSString.class] || iconURL.length == 0) {
            continue;
        }
        NSString *bundleID = app[@"bundleIdentifier"];
        NSString *name = app[@"name"];
        if ([bundleID isKindOfClass:NSString.class] && bundleID.length) {
            SSIconURLByBundleID[bundleID] = iconURL;
            added++;
        }
        if ([name isKindOfClass:NSString.class] && name.length) {
            SSIconURLByName[name] = iconURL;
        }
    }
    ZCSSLog([NSString stringWithFormat:@"icon fallback: merged %@ icons=%lu total=%lu", sourceName, (unsigned long)added, (unsigned long)SSIconURLByBundleID.count]);
    return added;
}

static NSString *SSIconSourceCachePath(NSString *name) {
    return [SSIconCacheDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"source-%@.json", name]];
}

static void SSIconPrefetchSources(void) {
    if (SSIconAllSourcesOK() || SSIconSourcesFetching) {
        return;
    }
    if (!SSIconSourcesOK) {
        SSIconSourcesOK = [NSMutableSet set];
    }
    SSIconSourcesFetching = YES;
    ZCSSLog([NSString stringWithFormat:@"icon fallback: cache dir=%@", SSIconCacheDirectory()]);
    NSDictionary<NSString *, NSString *> *sources = @{
        @"zc-ss": @"https://raw.githubusercontent.com/Jonny-Zhou/zContainer/release/zc-ss.json",
        @"jonny-apps": @"https://raw.githubusercontent.com/Jonny-Zhou/Source/release/apps.json",
    };
    dispatch_group_t group = dispatch_group_create();
    for (NSString *name in sources) {
        if ([SSIconSourcesOK containsObject:name]) {
            continue;
        }
        // 源 JSON 落盘缓存 12 小时（功耗审计 P3）：图标映射变得
        // 慢，没必要每次进 SS 都与 SS 自身的源拉取重复一遍网络。
        // 缓存过期或读不出才走网络，成功后回写缓存。调用点都在
        // 主线程（MyApps viewDidLoad、图标兜底），落盘合并直接做。
        NSString *cachePath = SSIconSourceCachePath(name);
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:cachePath error:nil];
        if (attrs && [[NSDate date] timeIntervalSinceDate:[attrs fileModificationDate]] < 12 * 3600) {
            NSData *cached = [NSData dataWithContentsOfFile:cachePath];
            NSDictionary *json = cached.length ? [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil] : nil;
            if ([json isKindOfClass:NSDictionary.class] && [json[@"apps"] isKindOfClass:NSArray.class]) {
                SSIconMergeSourceJSON(cached, name);
                [SSIconSourcesOK addObject:name];
                ZCSSLog([NSString stringWithFormat:@"icon fallback: source %@ from disk cache", name]);
                continue;
            }
        }
        NSURL *url = [NSURL URLWithString:sources[name]];
        if (!url) {
            continue;
        }
        dispatch_group_enter(group);
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 15;
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    ZCSSLog([NSString stringWithFormat:@"icon fallback: source %@ fetch failed: %@", name, error.localizedDescription]);
                } else {
                    NSDictionary *json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                    if ([json isKindOfClass:NSDictionary.class] && [json[@"apps"] isKindOfClass:NSArray.class]) {
                        [data writeToFile:cachePath atomically:YES];
                        SSIconMergeSourceJSON(data, name);
                        [SSIconSourcesOK addObject:name];
                    } else {
                        ZCSSLog([NSString stringWithFormat:@"icon fallback: source %@ answered unparseable JSON, not marking OK", name]);
                    }
                }
                dispatch_group_leave(group);
            });
        }] resume];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        SSIconSourcesFetching = NO;
        // Fetched means every source answered definitively. A
        // round where one source failed must not latch the
        // fallback off or negative-cache apps the failed source
        // might carry; retry the failed sources a few times.
        SSIconSourcesFetched = SSIconAllSourcesOK();
        if (!SSIconSourcesFetched) {
            static NSUInteger fetchAttempts = 0;
            fetchAttempts++;
            if (fetchAttempts < 3) {
                ZCSSLog([NSString stringWithFormat:@"icon fallback: sources not all OK (%lu/2), retry %lu in 10s",
                    (unsigned long)SSIconSourcesOK.count, (unsigned long)fetchAttempts]);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    SSIconPrefetchSources();
                });
            } else {
                ZCSSLog(@"icon fallback: sources still not all OK after retries, giving up this launch (no negative caching)");
            }
        }
    });
}

static UIView *SSFindAncestorView(UIView *view, NSString *classNamePart) {
    UIView *current = view;
    while (current) {
        if ([NSStringFromClass(current.class) containsString:classNamePart]) {
            return current;
        }
        current = current.superview;
    }
    return nil;
}

static BOOL SSViewHasAnimatingSpinner(UIView *view, NSInteger depth) {
    if (!view || depth > 8) {
        return NO;
    }
    if ([view isKindOfClass:UIActivityIndicatorView.class] && ((UIActivityIndicatorView *)view).isAnimating) {
        return YES;
    }
    for (UIView *subview in view.subviews) {
        if (SSViewHasAnimatingSpinner(subview, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

/// SS fills a failed device-icon fetch with a flat white
/// placeholder image and stops the spinner, so "image set, no
/// spinner" does not mean the icon landed (MimicStore sat on
/// the white placeholder while zContainer's icon resolved).
/// A placeholder is (near-)uniform: sampled pixels barely vary
/// and sit at white or full transparency. A real flat-color
/// app icon would also match, but the fallback then replaces
/// it with the same bundle icon, so the cost is nil.
static BOOL SSImageLooksLikePlaceholder(UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (!cgImage) {
        return YES;
    }
    size_t width = CGImageGetWidth(cgImage);
    size_t height = CGImageGetHeight(cgImage);
    if (width == 0 || height == 0) {
        return YES;
    }
    const size_t sampleSize = 8;
    uint8_t pixels[sampleSize * sampleSize * 4];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, sampleSize, sampleSize, 8, sampleSize * 4,
                                                 space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!context) {
        return NO;
    }
    CGContextDrawImage(context, CGRectMake(0, 0, sampleSize, sampleSize), cgImage);
    CGContextRelease(context);
    NSInteger minSum = NSIntegerMax, maxSum = NSIntegerMin;
    NSInteger alphaSum = 0;
    for (size_t i = 0; i < sampleSize * sampleSize; i++) {
        NSInteger sum = pixels[i * 4] + pixels[i * 4 + 1] + pixels[i * 4 + 2];
        minSum = MIN(minSum, sum);
        maxSum = MAX(maxSum, sum);
        alphaSum += pixels[i * 4 + 3];
    }
    BOOL uniform = (maxSum - minSum) <= 24;
    BOOL nearWhite = maxSum >= 3 * 245;
    BOOL transparent = alphaSum <= (NSInteger)(sampleSize * sampleSize) * 8;
    return uniform && (nearWhite || transparent);
}

static void SSScheduleIconFallbackCheck(UIImageView *iconView, NSTimeInterval delay);

// The cell's bundle ID through whichever KVC path SS exposes;
// Swift properties without @objc do not answer valueForKey, so try
// the app-object paths too before falling back to name matching.
static NSString *SSBundleIDFromCell(UIView *cell) {
    for (NSString *keyPath in @[@"bundleIdentifier", @"app.bundleIdentifier",
                                @"installedApp.bundleIdentifier", @"bundleID", @"app.bundleID"]) {
        @try {
            id value = [cell valueForKeyPath:keyPath];
            if ([value isKindOfClass:NSString.class] && [value length]) {
                return value;
            }
        } @catch (NSException *exception) {
            continue;
        }
    }
    return nil;
}

// Once the fallback icon lands, the cell's spinner has nothing left
// to wait for: stop it so the placeholder state ends with the icon.
static void SSStopCellSpinner(UIView *view, NSInteger depth) {
    if (!view || depth > 8) {
        return;
    }
    if ([view isKindOfClass:UIActivityIndicatorView.class]) {
        [(UIActivityIndicatorView *)view stopAnimating];
    }
    for (UIView *subview in view.subviews) {
        SSStopCellSpinner(subview, depth + 1);
    }
}

// Installed-bundle icon (2.0.0.7): apps installed from a file
// have no source entry, so source matching never fills their
// icon. Take the icon from the installed app bundle itself:
// first through whatever bundle path the cell's app object
// exposes, then by scanning SideStore's own containers for a
// .app whose Info.plist carries the bundle ID.
static NSMutableDictionary<NSString *, NSString *> *SSBundlePathByID = nil;
static NSMutableDictionary<NSString *, NSString *> *SSBundlePathByName = nil;
static NSMutableSet<NSString *> *SSBundleScanMissed = nil;
static NSDate *SSBundleScanDate = nil;

static NSString *SSBundlePathCandidate(id value) {
    NSString *path = nil;
    if ([value isKindOfClass:NSURL.class]) {
        path = [(NSURL *)value path];
    } else if ([value isKindOfClass:NSString.class]) {
        path = value;
    }
    if (path.length && [path hasSuffix:@".app"] &&
        [NSFileManager.defaultManager fileExistsAtPath:path]) {
        return path;
    }
    return nil;
}

static NSString *SSBundlePathFromCell(UIView *cell) {
    for (NSString *keyPath in @[@"app.bundleURL", @"installedApp.bundleURL", @"app.fileURL",
                                @"installedApp.fileURL", @"bundleURL", @"app.bundlePath",
                                @"installedApp.bundlePath", @"app.path", @"installedApp.path"]) {
        @try {
            NSString *path = SSBundlePathCandidate([cell valueForKeyPath:keyPath]);
            if (path) {
                return path;
            }
        } @catch (NSException *exception) {
            continue;
        }
    }
    // Introspect the app object for bundle/file/path properties.
    id appObject = nil;
    for (NSString *key in @[@"app", @"installedApp"]) {
        @try {
            appObject = [cell valueForKey:key];
        } @catch (NSException *exception) {
            appObject = nil;
        }
        if (appObject) {
            break;
        }
    }
    if (!appObject) {
        return nil;
    }
    Class cls = [appObject class];
    while (cls && cls != NSObject.class) {
        unsigned int count = 0;
        objc_property_t *properties = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *name = [NSString stringWithUTF8String:property_getName(properties[i])];
            NSString *lower = name.lowercaseString;
            if (![lower containsString:@"bundle"] && ![lower containsString:@"file"] &&
                ![lower containsString:@"path"] && ![lower containsString:@"url"]) {
                continue;
            }
            @try {
                NSString *path = SSBundlePathCandidate([appObject valueForKey:name]);
                if (path) {
                    free(properties);
                    return path;
                }
            } @catch (NSException *exception) {
                continue;
            }
        }
        free(properties);
        cls = class_getSuperclass(cls);
    }
    return nil;
}

static void SSScanBundlesInDirectory(NSString *dir, NSInteger depth) {
    if (!dir.length || depth > 4 || SSBundlePathByID.count > 512) {
        return;
    }
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *entry in entries) {
        NSString *path = [dir stringByAppendingPathComponent:entry];
        if ([entry hasSuffix:@".app"]) {
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
            NSString *bundleID = info[@"CFBundleIdentifier"];
            if ([bundleID isKindOfClass:NSString.class] && bundleID.length) {
                SSBundlePathByID[bundleID] = path;
            }
            // Name index: SS's cell does not always expose the
            // bundle ID through KVC (Swift InstalledApp), so the
            // display name is the second resolution path.
            for (NSString *key in @[@"CFBundleDisplayName", @"CFBundleName", @"CFBundleExecutable"]) {
                NSString *name = info[key];
                if ([name isKindOfClass:NSString.class] && name.length && !SSBundlePathByName[name]) {
                    SSBundlePathByName[name] = path;
                }
            }
            continue;
        }
        BOOL isDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            SSScanBundlesInDirectory(path, depth + 1);
        }
    }
}

static NSString *SSInstalledBundlePath(NSString *bundleID, UIView *cell) {
    NSString *fromCell = SSBundlePathFromCell(cell);
    if (fromCell) {
        return fromCell;
    }
    if (!SSBundlePathByID) {
        SSBundlePathByID = [NSMutableDictionary dictionary];
        SSBundlePathByName = [NSMutableDictionary dictionary];
        SSBundleScanMissed = [NSMutableSet set];
    }
    if (bundleID.length) {
        NSString *cached = SSBundlePathByID[bundleID];
        if (cached) {
            return cached;
        }
        if ([SSBundleScanMissed containsObject:bundleID] && SSBundleScanDate &&
            [[NSDate date] timeIntervalSinceDate:SSBundleScanDate] < 120) {
            return nil;
        }
    }
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    [roots addObject:[home stringByAppendingPathComponent:@"Documents"]];
    [roots addObject:[home stringByAppendingPathComponent:@"Library/Application Support"]];
    NSString *groupID = LCSharedUtils.appGroupID;
    NSURL *groupURL = groupID.length ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID] : nil;
    if (groupURL.path.length) {
        [roots addObject:groupURL.path];
    }
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome && lcHome[0]) {
        [roots addObject:[@(lcHome) stringByAppendingPathComponent:@"Documents/Applications"]];
        [roots addObject:[@(lcHome) stringByAppendingPathComponent:@"Documents"]];
    }
    for (NSString *root in roots) {
        SSScanBundlesInDirectory(root, 0);
    }
    SSBundleScanDate = [NSDate date];
    NSString *found = bundleID.length ? SSBundlePathByID[bundleID] : nil;
    if (!found) {
        // Resolve by the name the cell shows: file-installed
        // apps whose bundle ID never reaches us still match
        // their installed bundle by display name.
        NSMutableArray<NSString *> *labels = [NSMutableArray array];
        SSCollectLabelTexts(cell, 0, labels);
        for (NSString *text in labels) {
            NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            found = SSBundlePathByName[trimmed];
            if (found) {
                ZCSSLog([NSString stringWithFormat:@"icon fallback: bundle resolved by name %@ -> %@", trimmed, found.lastPathComponent]);
                break;
            }
        }
    }
    if (!found && bundleID.length) {
        [SSBundleScanMissed addObject:bundleID];
        ZCSSLog([NSString stringWithFormat:@"icon fallback: stage=bundle-path failed bundleID=%@ scanned=%lu names=%lu", bundleID, (unsigned long)SSBundlePathByID.count, (unsigned long)SSBundlePathByName.count]);
    }
    return found;
}

/// Reads the primary icon straight from an installed app
/// bundle: the named icon set in its Assets.car first (what
/// SpringBoard itself resolves), then the loose icon files
/// CFBundleIconFiles declares, then any icon-looking PNG at
/// the bundle root. Covers file-installed apps whose icon is
/// in no source and in none of SS's caches. Logs which route
/// hit so ZCSS.log shows the fallback working.
static UIImage *SSIconFromBundlePath(NSString *bundlePath) {
    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    if (!bundle) {
        return nil;
    }
    NSDictionary *info = bundle.infoDictionary;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *iconsKey in @[@"CFBundleIcons", @"CFBundleIcons~ipad"]) {
        NSDictionary *icons = info[iconsKey];
        NSDictionary *primary = [icons isKindOfClass:NSDictionary.class] ? icons[@"CFBundlePrimaryIcon"] : nil;
        if (![primary isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSString *iconName = primary[@"CFBundleIconName"];
        if ([iconName isKindOfClass:NSString.class] && iconName.length && ![names containsObject:iconName]) {
            [names addObject:iconName];
        }
        NSArray *iconFiles = primary[@"CFBundleIconFiles"];
        if ([iconFiles isKindOfClass:NSArray.class]) {
            for (id file in iconFiles) {
                if ([file isKindOfClass:NSString.class] && [file length] && ![names containsObject:file]) {
                    [names addObject:file];
                }
            }
        }
    }
    for (NSString *fallback in @[@"AppIcon", @"AppIcon60x60", @"AppIcon76x76", @"AppIcon83.5x83.5", @"Icon"]) {
        if (![names containsObject:fallback]) {
            [names addObject:fallback];
        }
    }
    for (NSString *name in names) {
        UIImage *image = [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil];
        if (image && image.size.width > 0 && image.CGImage) {
            ZCSSLog([NSString stringWithFormat:@"icon fallback: bundle icon via named %@ in %@", name, bundlePath.lastPathComponent]);
            return image;
        }
        for (NSString *candidate in @[[name stringByAppendingString:@"@3x"], [name stringByAppendingString:@"@2x"], name]) {
            NSString *path = [bundlePath stringByAppendingPathComponent:[candidate stringByAppendingPathExtension:@"png"]];
            UIImage *fileImage = [UIImage imageWithContentsOfFile:path];
            if (fileImage && fileImage.CGImage) {
                ZCSSLog([NSString stringWithFormat:@"icon fallback: bundle icon via file %@ in %@", candidate, bundlePath.lastPathComponent]);
                return fileImage;
            }
        }
    }
    // Last resort: the largest icon-looking PNG at the bundle
    // root (actool also leaves loose copies of icon renditions
    // beside the car in many bundles).
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:bundlePath error:nil];
    NSString *bestPath = nil;
    unsigned long long bestSize = 0;
    for (NSString *entry in entries) {
        NSString *lower = entry.lowercaseString;
        if (![lower hasSuffix:@".png"] || ![lower containsString:@"icon"]) {
            continue;
        }
        NSString *path = [bundlePath stringByAppendingPathComponent:entry];
        unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] fileSize];
        if (size > bestSize) {
            bestSize = size;
            bestPath = path;
        }
    }
    if (bestPath) {
        UIImage *image = [UIImage imageWithContentsOfFile:bestPath];
        if (image && image.CGImage) {
            ZCSSLog([NSString stringWithFormat:@"icon fallback: bundle icon via root scan %@ in %@", bestPath.lastPathComponent, bundlePath.lastPathComponent]);
            return image;
        }
    }
    ZCSSLog([NSString stringWithFormat:@"icon fallback: stage=bundle-icon failed in bundle %@ names=%@", bundlePath.lastPathComponent, [names componentsJoinedByString:@","]]);
    return nil;
}

static void SSApplyIconFallback(UIImageView *iconView) {
    if (!iconView.window) {
        return;
    }
    UIView *cell = SSFindAncestorView(iconView, @"InstalledAppCollectionViewCell");
    if (!cell) {
        return;
    }
    // The spinner lives in the cell, not necessarily inside the
    // icon view, and SS may already have set a placeholder image:
    // a missing image, a running spinner, or a flat white
    // placeholder all mean the device icon never landed.
    BOOL spinner = SSViewHasAnimatingSpinner(cell, 0);
    BOOL placeholder = iconView.image != nil && SSImageLooksLikePlaceholder(iconView.image);
    BOOL needsFallback = iconView.image == nil || spinner || placeholder;
    if (!needsFallback) {
        return;
    }
    NSString *fallbackReason = iconView.image == nil ? @"no-image" : (placeholder ? @"white-placeholder" : @"spinner");
    NSString *bundleID = SSBundleIDFromCell(cell);
    if (!bundleID.length) {
        // Stage 1 failure is recoverable: name-based bundle
        // resolution below covers cells whose bundle ID never
        // reaches us. Log once per cell label set.
        if (!SSIconUnmatchedLogged) {
            SSIconUnmatchedLogged = [NSMutableSet set];
        }
        NSMutableArray<NSString *> *stageLabels = [NSMutableArray array];
        SSCollectLabelTexts(cell, 0, stageLabels);
        NSString *stageKey = [@"noid:" stringByAppendingString:stageLabels.firstObject ?: @"(none)"];
        if (![SSIconUnmatchedLogged containsObject:stageKey] && SSIconUnmatchedLogged.count < 64) {
            [SSIconUnmatchedLogged addObject:stageKey];
            ZCSSLog([NSString stringWithFormat:@"icon fallback: stage=bundle-id failed labels=%@ reason=%@ (name resolution next)",
                [stageLabels componentsJoinedByString:@" | "], fallbackReason]);
        }
    }
    // Installed-bundle icon first (2.0.0.7): covers file installs
    // that no source knows. Cached under the same ZCAppIcons dir.
    {
        NSString *bundleCacheKey = SSIconCacheKey(bundleID, nil);
        NSString *bundleCachePath = bundleCacheKey ? [SSIconCacheDirectory() stringByAppendingPathComponent:[bundleCacheKey stringByAppendingPathExtension:@"png"]] : nil;
        NSData *bundleCached = bundleCachePath ? [NSData dataWithContentsOfFile:bundleCachePath] : nil;
        UIImage *bundleImage = bundleCached.length ? [UIImage imageWithData:bundleCached] : nil;
        if (!bundleImage) {
            NSString *bundlePath = SSInstalledBundlePath(bundleID, cell);
            if (bundlePath) {
                bundleImage = SSIconFromBundlePath(bundlePath);
                if (bundleImage && bundleCachePath) {
                    [UIImagePNGRepresentation(bundleImage) writeToFile:bundleCachePath atomically:YES];
                }
            }
        }
        if (bundleImage) {
            if (SSAppIconImageView_orig_setImage) {
                SSAppIconImageView_orig_setImage(iconView, @selector(setImage:), bundleImage);
            } else {
                iconView.image = bundleImage;
            }
            SSStopCellSpinner(cell, 0);
            ZCSSLog([NSString stringWithFormat:@"icon fallback: applied installed-bundle icon bundleID=%@ reason=%@", bundleID ?: @"(nil)", fallbackReason]);
            return;
        }
    }
    // 负缓存（功耗审计 P3）：全部源都给出确定答复仍匹配不上的
    // bundleID 才记下；任一源失败时不锁，失败源可能正带着它。
    static NSMutableSet<NSString *> *unmatchedBundleIDs = nil;
    if (SSIconAllSourcesOK() && bundleID.length && [unmatchedBundleIDs containsObject:bundleID]) {
        return;
    }
    NSString *iconURL = nil;
    NSString *matchedName = nil;
    if (bundleID.length) {
        iconURL = SSIconURLByBundleID[bundleID];
    }
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    if (!iconURL) {
        // 名字匹配才需要标签文本；bundleID 命中时不遍历层级。
        SSCollectLabelTexts(cell, 0, labels);
        for (NSString *text in labels) {
            NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            NSString *candidate = SSIconURLByName[trimmed];
            if (candidate) {
                iconURL = candidate;
                matchedName = trimmed;
                break;
            }
        }
        if (!iconURL) {
            // Cell labels may carry the name inside a longer string
            // (version/expiry lines); accept a containment match.
            for (NSString *text in labels) {
                for (NSString *name in SSIconURLByName) {
                    if (name.length >= 3 && [text containsString:name]) {
                        iconURL = SSIconURLByName[name];
                        matchedName = name;
                        break;
                    }
                }
                if (iconURL) {
                    break;
                }
            }
        }
    }
    if (!iconURL) {
        if (SSIconAllSourcesOK() && bundleID.length) {
            if (!unmatchedBundleIDs) {
                unmatchedBundleIDs = [NSMutableSet set];
            }
            if (unmatchedBundleIDs.count > 256) {
                [unmatchedBundleIDs removeAllObjects];
            }
            [unmatchedBundleIDs addObject:bundleID];
        }
        if (!SSIconUnmatchedLogged) {
            SSIconUnmatchedLogged = [NSMutableSet set];
        }
        NSString *key = bundleID ?: labels.firstObject ?: @"(none)";
        if (![SSIconUnmatchedLogged containsObject:key] && SSIconUnmatchedLogged.count < 64) {
            [SSIconUnmatchedLogged addObject:key];
            ZCSSLog([NSString stringWithFormat:@"icon fallback: stage=source-match failed bundleID=%@ labels=%@ sourcesOK=%lu/2 reason=%@",
                bundleID ?: @"(nil)", [labels componentsJoinedByString:@" | "],
                (unsigned long)SSIconSourcesOK.count, fallbackReason]);
        }
        if (!SSIconAllSourcesOK()) {
            SSIconPrefetchSources();
            __weak UIImageView *weakView = iconView;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (weakView) {
                    SSApplyIconFallback(weakView);
                }
            });
        }
        return;
    }
    NSString *cacheKey = SSIconCacheKey(bundleID, matchedName);
    NSString *cachePath = cacheKey ? [SSIconCacheDirectory() stringByAppendingPathComponent:[cacheKey stringByAppendingPathExtension:@"png"]] : nil;
    NSData *cached = cachePath ? [NSData dataWithContentsOfFile:cachePath] : nil;
    if (cached.length) {
        UIImage *image = [UIImage imageWithData:cached];
        if (image) {
            if (SSAppIconImageView_orig_setImage) {
                SSAppIconImageView_orig_setImage(iconView, @selector(setImage:), image);
            } else {
                iconView.image = image;
            }
            SSStopCellSpinner(cell, 0);
            ZCSSLog([NSString stringWithFormat:@"icon fallback: applied cached icon bundleID=%@ name=%@", bundleID ?: @"(nil)", matchedName ?: @"(nil)"]);
            return;
        }
    }
    NSURL *url = [NSURL URLWithString:iconURL];
    if (!url) {
        ZCSSLog([NSString stringWithFormat:@"icon fallback: invalid iconURL %@ for bundleID=%@", iconURL, bundleID ?: @"(nil)"]);
        return;
    }
    __weak UIImageView *weakView = iconView;
    NSString *expectedBundleID = bundleID;
    NSString *expectedName = matchedName;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 10;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIImageView *view = weakView;
            if (!view || !view.window) {
                return;
            }
            if (error || !data.length || ![UIImage imageWithData:data]) {
                ZCSSLog([NSString stringWithFormat:@"icon fallback: stage=download failed bundleID=%@ url=%@ err=%@",
                    expectedBundleID ?: @"(nil)", iconURL, error ? error.localizedDescription : @"(bad image)"]);
                // Bounded retry: a transient network failure must
                // not leave the spinner placeholder forever.
                static const void *attemptsKey = &attemptsKey;
                NSNumber *attempts = objc_getAssociatedObject(view, attemptsKey);
                NSUInteger n = attempts ? attempts.unsignedIntegerValue + 1 : 1;
                objc_setAssociatedObject(view, attemptsKey, @(n), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (n < 3) {
                    SSScheduleIconFallbackCheck(view, 3.0);
                }
                return;
            }
            if (cachePath) {
                [data writeToFile:cachePath atomically:YES];
            }
            // The cell may have been reused for another app while
            // downloading; only apply if identity still matches.
            UIView *currentCell = SSFindAncestorView(view, @"InstalledAppCollectionViewCell");
            if (!currentCell) {
                return;
            }
            NSString *currentBundleID = SSBundleIDFromCell(currentCell);
            BOOL identityMatches = (expectedBundleID.length && [currentBundleID isEqualToString:expectedBundleID]) ||
                (!expectedBundleID.length && expectedName.length);
            if (!identityMatches) {
                return;
            }
            if (view.image != nil && !SSViewHasAnimatingSpinner(currentCell, 0) &&
                !SSImageLooksLikePlaceholder(view.image)) {
                return;
            }
            UIImage *image = [UIImage imageWithData:data];
            if (SSAppIconImageView_orig_setImage) {
                SSAppIconImageView_orig_setImage(view, @selector(setImage:), image);
            } else {
                view.image = image;
            }
            SSStopCellSpinner(currentCell, 0);
            ZCSSLog([NSString stringWithFormat:@"icon fallback: applied downloaded icon bundleID=%@ name=%@", expectedBundleID ?: @"(nil)", expectedName ?: @"(nil)"]);
        });
    }] resume];
}

static void SSScheduleIconFallbackCheck(UIImageView *iconView, NSTimeInterval delay) {
    __weak UIImageView *weakView = iconView;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakView) {
            SSApplyIconFallback(weakView);
        }
    });
}

// Sweep every visible My Apps cell and offer its icon view the
// fallback (2.0.0.6). The per-view hooks cover the common path;
// the sweep covers cells whose icon view never fired a hook we
// catch (placeholder set before hooks landed, reuse races).
static void SSCollectIconViews(UIView *view, NSMutableArray<UIImageView *> *out, NSInteger depth) {
    if (!view || depth > 10) {
        return;
    }
    if ([NSStringFromClass(view.class) containsString:@"InstalledAppCollectionViewCell"]) {
        for (UIView *subview in view.subviews) {
            SSCollectIconViews(subview, out, depth + 1);
        }
        return;
    }
    if ([view isKindOfClass:UIImageView.class] &&
        [NSStringFromClass(view.class) containsString:@"AppIcon"]) {
        [out addObject:(UIImageView *)view];
        return;
    }
    for (UIView *subview in view.subviews) {
        SSCollectIconViews(subview, out, depth + 1);
    }
}

static void SSSweepIconFallbacks(void) {
    NSMutableArray<UIImageView *> *iconViews = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            SSCollectIconViews(window, iconViews, 0);
        }
    }
    for (UIImageView *iconView in iconViews) {
        SSApplyIconFallback(iconView);
    }
    if (iconViews.count) {
        ZCSSLog([NSString stringWithFormat:@"icon fallback: sweep offered %lu icon view(s)", (unsigned long)iconViews.count]);
    }
}

static void SSScheduleIconSweeps(void) {
    // SS's own fetch gets first chance; the fallback steps in only
    // for icons still spinning after a few seconds. One sweep
    // (2.0.0.14): the per-cell hooks cover late cells, and a
    // second hierarchy walk at +6s landed inside the window
    // the 2.0.0.10–13 SideStore deaths occupy.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ZCSSSyncLog(@"icon sweep start");
        SSSweepIconFallbacks();
        ZCSSSyncLog(@"icon sweep done");
    });
}

static void SSAppIconImageView_hook_setImage(UIImageView *self, SEL cmd, UIImage *image) {
    if (SSAppIconImageView_orig_setImage) {
        SSAppIconImageView_orig_setImage(self, cmd, image);
    }
    // SS setting the flat white placeholder is the failure
    // signal for file-installed apps: schedule the fallback
    // exactly as for a nil image.
    if (!image || SSImageLooksLikePlaceholder(image)) {
        SSScheduleIconFallbackCheck(self, 2.0);
    }
}

static void SSAppIconImageView_hook_didMoveToWindow(UIView *self, SEL cmd) {
    if (SSAppIconImageView_orig_didMoveToWindow) {
        SSAppIconImageView_orig_didMoveToWindow(self, cmd);
    }
    if (self.window) {
        SSScheduleIconFallbackCheck((UIImageView *)self, 2.0);
    }
}

static void SSInstallIconFallback(void) {
    Class iconClass = PrivClass(AppIconImageView);
    if (!iconClass) {
        ZCSSLog(@"AppIconImageView missing, icon fallback skipped");
        return;
    }
    Method setImageMethod = class_getInstanceMethod(iconClass, @selector(setImage:));
    if (setImageMethod) {
        SSAppIconImageView_orig_setImage = (void (*)(UIImageView *, SEL, UIImage *))method_getImplementation(setImageMethod);
        method_setImplementation(setImageMethod, (IMP)SSAppIconImageView_hook_setImage);
    }
    Method moveMethod = class_getInstanceMethod(UIView.class, @selector(didMoveToWindow));
    if (moveMethod) {
        SSAppIconImageView_orig_didMoveToWindow = (void (*)(UIView *, SEL))method_getImplementation(moveMethod);
        class_addMethod(iconClass, @selector(didMoveToWindow), (IMP)SSAppIconImageView_hook_didMoveToWindow, "v@:");
    }
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        SSIconPrefetchSources();
        SSScheduleIconSweeps();
    }];
    ZCSSLog(@"icon fallback hooks installed");
}

#pragma mark - Alternate app icons

// SS 设置「更改应用图标」：客体里 UIApplication 的备用图标 API 认
// 的是宿主 app 的注册（app.reiko.zcontainer），ZC 的备用图标名
// （Blue/Gold/...）与 SS 的（BlueIcon/...）对不上，直调必报错，
// alternateIconName 读到的也是 ZC 的选择。宿主侧接管三件套：
// 选择落盘到 App Group 的 ZCAltIcon/（名称 + 渲染好的 PNG），
// ZC 桌面图标读同一份；原实现永不调用，ZC 本体图标不受 SS 影
// 响。框架 Info.plist 的 CFBundleAlternateIcons 声明与每图标
// 一个 180px 渲染 + 预览图已在打包期恢复（check.py 守卫）；
// 声明缺失时不装钩子，SS 页面保持原样失败关闭，绝不把 SS 带
// 崩。SS 签名代码不碰：这里只改显示与选择落盘。

static NSString *SSAltIconDirectory(void) {
    NSString *groupID = LCSharedUtils.appGroupID;
    NSURL *groupURL = groupID.length
        ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID]
        : nil;
    NSString *base = groupURL.path ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    return [base stringByAppendingPathComponent:@"ZCAltIcon"];
}

static NSString *SSAltIconNamePath(void) {
    return [SSAltIconDirectory() stringByAppendingPathComponent:@"SideStoreAltIconName.txt"];
}

static NSString *SSAltIconPNGPath(void) {
    return [SSAltIconDirectory() stringByAppendingPathComponent:@"SideStoreAltIcon.png"];
}

static NSString *SSAltIconPersistedName(void) {
    NSString *name = [NSString stringWithContentsOfFile:SSAltIconNamePath()
                                                encoding:NSUTF8StringEncoding
                                                   error:nil];
    name = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return name.length ? name : nil;
}

static NSDictionary *SSAltIconDeclarations(void) {
    NSDictionary *icons = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleIcons"];
    NSDictionary *declared = icons[@"CFBundleAlternateIcons"];
    return [declared isKindOfClass:NSDictionary.class] ? declared : @{};
}

// AltIcons.plist 的映射：iconName "BlueIcon" 的预览图集叫 "Blue"，
// 原版（nil）叫 "App"。先按映射找，再按 iconName 本身找，最后
// 按 loose 图标文件基名（BlueIcon60x60）找。
static UIImage *SSAltIconPreviewImage(NSString *iconName) {
    NSString *imageName = @"App";
    if (iconName) {
        imageName = [iconName hasSuffix:@"Icon"] && iconName.length > 4
            ? [iconName substringToIndex:iconName.length - 4]
            : iconName;
    }
    UIImage *image = [UIImage imageNamed:imageName];
    if (!image && iconName) {
        image = [UIImage imageNamed:iconName];
    }
    if (!image && iconName) {
        image = [UIImage imageNamed:[iconName stringByAppendingString:@"60x60"]];
    }
    return image;
}

static NSError *SSAltIconError(NSString *message) {
    return [NSError errorWithDomain:@"ZCAltIcon" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *SSAltIcon_hook_alternateIconName(UIApplication *self, SEL cmd) {
    return SSAltIconPersistedName();
}

static BOOL SSAltIcon_hook_supportsAlternateIcons(UIApplication *self, SEL cmd) {
    return SSAltIconDeclarations().count > 0;
}

static void SSAltIcon_hook_setAlternateIconName(UIApplication *self, SEL cmd, NSString *iconName,
                                                void (^completionHandler)(NSError *error)) {
    void (^done)(NSError *) = ^(NSError *error) {
        if (completionHandler) {
            completionHandler(error);
        }
    };
    NSDictionary *declared = SSAltIconDeclarations();
    if (iconName && !declared[iconName]) {
        ZCSSLog([NSString stringWithFormat:@"alternate icon: undeclared name %@ rejected", iconName]);
        done(SSAltIconError(@"The requested alternate icon is not declared by SideStore."));
        return;
    }
    UIImage *image = SSAltIconPreviewImage(iconName);
    NSData *png = image ? UIImagePNGRepresentation(image) : nil;
    if (iconName && !png) {
        ZCSSLog([NSString stringWithFormat:@"alternate icon: preview image missing for %@", iconName]);
        done(SSAltIconError(@"The requested alternate icon image could not be loaded."));
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:SSAltIconDirectory() withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = YES;
    if (iconName) {
        ok = [png writeToFile:SSAltIconPNGPath() atomically:YES];
        ok = ok && [[iconName dataUsingEncoding:NSUTF8StringEncoding] writeToFile:SSAltIconNamePath() atomically:YES];
    } else {
        [fm removeItemAtPath:SSAltIconPNGPath() error:nil];
        [fm removeItemAtPath:SSAltIconNamePath() error:nil];
    }
    ZCSSLog([NSString stringWithFormat:@"alternate icon: set %@ ok=%d dir=%@",
        iconName ?: @"(original)", ok, SSAltIconDirectory()]);
    done(ok ? nil : SSAltIconError(@"The alternate icon selection could not be saved."));
}

static void SSInstallAlternateIcons(void) {
    if (SSAltIconDeclarations().count == 0) {
        ZCSSLog(@"alternate icons: framework declares none, hooks skipped");
        return;
    }
    Method nameMethod = class_getInstanceMethod(UIApplication.class, @selector(alternateIconName));
    if (nameMethod) {
        method_setImplementation(nameMethod, (IMP)SSAltIcon_hook_alternateIconName);
    }
    Method supportsMethod = class_getInstanceMethod(UIApplication.class, @selector(supportsAlternateIcons));
    if (supportsMethod) {
        method_setImplementation(supportsMethod, (IMP)SSAltIcon_hook_supportsAlternateIcons);
    }
    Method setMethod = class_getInstanceMethod(UIApplication.class, @selector(setAlternateIconName:completionHandler:));
    if (setMethod) {
        method_setImplementation(setMethod, (IMP)SSAltIcon_hook_setAlternateIconName);
    }
    ZCSSLog([NSString stringWithFormat:@"alternate icons hooks installed declared=%lu current=%@",
        (unsigned long)SSAltIconDeclarations().count, SSAltIconPersistedName() ?: @"(original)"]);
}

// 崩溃诊断（2.0.0.12）：SS 变身进程死亡时 ZCSS.log 只剩
// 最后一行普通日志，死因无从判定。未捕获异常与致命信号在
// 进程倒下前同步写一行进 ZCSS.log（信号路径只用 write()），
// 并在 SS 场景激活后 +3/+6/+10s 打存活面包屑（带内存占用），
// 下次死亡能区分代码崩溃与 jetsam。诊断只写日志，不改变
// 任何崩溃语义：异常链回原 handler，信号恢复默认后重抛。
static char ZCCrashLogPathBuffer[1024];
static NSUncaughtExceptionHandler *ZCPreviousExceptionHandler = NULL;

static void ZCCrashSignalHandler(int signalNumber) {
    // Open per crash: the batched logger unlinks ZCSS.log
    // past 256KB, which would strand a long-lived FD on a
    // deleted inode and lose the crash line (2.0.0.12 logs
    // showed no crash line for exactly this class of death).
    int fd = ZCCrashLogPathBuffer[0] ? open(ZCCrashLogPathBuffer, O_WRONLY | O_APPEND | O_CREAT, 0644) : -1;
    if (fd >= 0) {
        char buffer[64];
        int length = snprintf(buffer, sizeof(buffer), "[ZC] crash signal=%d\n", signalNumber);
        if (length > 0) {
            write(fd, buffer, (size_t)length);
        }
        close(fd);
    }
    signal(signalNumber, SIG_DFL);
    raise(signalNumber);
}

static void ZCCrashExceptionHandler(NSException *exception) {
    ZCSSLog([NSString stringWithFormat:@"[ZC] crash exception=%@ reason=%@", exception.name, exception.reason]);
    if (ZCPreviousExceptionHandler) {
        ZCPreviousExceptionHandler(exception);
    }
}

static void ZCInstallCrashDiagnostics(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = ZCSSLogPath();
        if (path.length) {
            strlcpy(ZCCrashLogPathBuffer, path.fileSystemRepresentation, sizeof(ZCCrashLogPathBuffer));
        }
        ZCPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(ZCCrashExceptionHandler);
        // SIGTRAP covers Swift runtime traps (force-unwrap,
        // fatalError, bounds) which the earlier signal set
        // missed; SIGTERM covers catchable system terminations.
        // SIGKILL stays uncatchable by design — the heartbeat
        // below brackets it to the last second instead.
        const int signals[] = {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP, SIGTERM};
        for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
            signal(signals[i], ZCCrashSignalHandler);
        }
        ZCSSLog(@"crash diagnostics installed");
    });
}

static void ZCSSBootWatchdog(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSNumber *delay in @[@3, @6, @10, @20]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                mach_task_basic_info_data_t info;
                mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
                kern_return_t result = task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count);
                double residentMB = result == KERN_SUCCESS ? (double)info.resident_size / 1048576.0 : -1;
                // phys_footprint is the jetsam metric; resident
                // alone understates compressed memory.
                task_vm_info_data_t vmInfo;
                mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
                kern_return_t vmResult = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount);
                double physMB = vmResult == KERN_SUCCESS ? (double)vmInfo.phys_footprint / 1048576.0 : -1;
                ZCSSLog([NSString stringWithFormat:@"ss watchdog alive t=+%gs resident=%.0fMB phys=%.0fMB", delay.doubleValue, residentMB, physMB]);
            });
        }
    });
}

// Synchronous log write (2.0.0.14): the batched logger flushes
// every 1s/4KB, so a SIGKILL death loses up to a second of
// lines — exactly the second that matters. Heartbeat and
// lifecycle lines go through open/write/close per line, so
// the last one on disk is at most a second old when the
// process vanishes.
static void ZCSSSyncLog(NSString *message) {
    NSString *path = ZCSSLogPath();
    if (!path.length) {
        ZCSSLog(message);
        return;
    }
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd < 0) {
        return;
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    NSString *line = [NSString stringWithFormat:@"%@ [SideStoreHooks] %@\n",
        [formatter stringFromDate:[NSDate date]], message];
    const char *bytes = line.UTF8String;
    if (bytes) {
        write(fd, bytes, strlen(bytes));
    }
    close(fd);
}

// One-second main-queue heartbeat for the first two minutes
// of a SideStore scene (2.0.0.14). The 2.0.0.10–13 deaths
// left no crash line and no .ips: either the main thread
// stopped (beats stop, then silence) or the process was
// killed instantly (beats run to the last second). The
// beat's scene/app state separates a hang from a kill and
// from a scene disconnect.
static void ZCSSStartHeartbeat(void) {
    static dispatch_source_t timer = NULL;
    static NSTimeInterval startedAt = 0;
    static NSUInteger beats = 0;
    if (timer) {
        return;
    }
    startedAt = [NSDate date].timeIntervalSince1970;
    beats = 0;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        beats++;
        NSTimeInterval elapsed = [NSDate date].timeIntervalSince1970 - startedAt;
        task_vm_info_data_t vmInfo;
        mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
        kern_return_t vmResult = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount);
        double physMB = vmResult == KERN_SUCCESS ? (double)vmInfo.phys_footprint / 1048576.0 : -1;
        UIApplication *app = UIApplication.sharedApplication;
        NSUInteger scenes = app.connectedScenes.count;
        long sceneState = -1;
        for (UIScene *scene in app.connectedScenes) {
            sceneState = (long)scene.activationState;
            break;
        }
        ZCSSSyncLog([NSString stringWithFormat:@"heartbeat t=+%.0fs phys=%.0fMB appState=%ld scenes=%lu sceneState=%ld",
            elapsed, physMB, (long)app.applicationState, (unsigned long)scenes, sceneState]);
        if (beats >= 120) {
            dispatch_source_cancel(timer);
            timer = NULL;
            ZCSSSyncLog(@"heartbeat stopped after 120s");
        }
    });
    dispatch_resume(timer);
    ZCSSSyncLog(@"heartbeat started");
}

// Scene/app lifecycle lines, synchronously flushed
// (2.0.0.14): a scene disconnect or resign right before
// the heartbeat stops points at scene termination; their
// absence points at an instant kill.
static void ZCSSInstallLifecycleLogging(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        NSArray<NSNotificationName> *sceneNames = @[
            UISceneWillConnectNotification,
            UISceneDidDisconnectNotification,
            UISceneDidActivateNotification,
            UISceneWillDeactivateNotification,
        ];
        for (NSNotificationName name in sceneNames) {
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                UIScene *scene = note.object;
                ZCSSSyncLog([NSString stringWithFormat:@"lifecycle %@ scene=%@ state=%ld",
                    name, scene.session.persistentIdentifier ?: @"(nil)", (long)scene.activationState]);
            }];
        }
        NSArray<NSNotificationName> *appNames = @[
            UIApplicationWillResignActiveNotification,
            UIApplicationDidEnterBackgroundNotification,
            UIApplicationWillEnterForegroundNotification,
            UIApplicationDidBecomeActiveNotification,
            UIApplicationWillTerminateNotification,
        ];
        for (NSNotificationName name in appNames) {
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                ZCSSSyncLog([NSString stringWithFormat:@"lifecycle %@", name]);
            }];
        }
        ZCSSSyncLog(@"lifecycle logging installed");
    });
}

// Background URLSession events in the SideStore process
// (2.0.0.14). Guest background sessions run under
// zContainer's identity, so nsurlsessiond delivers their
// wake-ups to whichever process zContainer currently is —
// including this SideStore incarnation, whose app delegate
// has no handleEventsForBackgroundURLSession: of its own
// for foreign sessions. An uncalled completion handler is
// a system kill waiting for its timeout. The handler
// below completes every delivery promptly: foreign
// sessions go through a courier session into the shared
// BackgroundDownloads inbox (the owning guest picks files
// up by manifest, as the host courier does), and an
// original SideStore implementation, when present, still
// runs — behind a once-guard with an 8s backstop so the
// handler fires exactly once either way.
static NSMutableDictionary<NSString *, id> *ZCSSBackgroundCouriers = nil;

@interface ZCSSBackgroundCourierDelegate : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) void (^finishOnce)(void);
@end

@implementation ZCSSBackgroundCourierDelegate

- (void)urlSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(NSURL *)location {
    NSString *groupID = LCSharedUtils.appGroupID;
    NSURL *groupURL = groupID.length ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID] : nil;
    if (!groupURL) {
        return;
    }
    NSMutableString *sanitized = [NSMutableString string];
    for (NSUInteger i = 0; i < self.sessionID.length; i++) {
        unichar c = [self.sessionID characterAtIndex:i];
        [sanitized appendFormat:@"%C", (unichar)((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_' ? c : '_')];
    }
    NSURL *inbox = [[groupURL URLByAppendingPathComponent:@"BackgroundDownloads"] URLByAppendingPathComponent:sanitized];
    NSString *fileName = [NSString stringWithFormat:@"%ld-%@", (long)downloadTask.taskIdentifier, location.lastPathComponent];
    NSURL *destination = [inbox URLByAppendingPathComponent:fileName];
    NSError *error = nil;
    [NSFileManager.defaultManager createDirectoryAtURL:inbox withIntermediateDirectories:YES attributes:nil error:&error];
    if ([NSFileManager.defaultManager moveItemAtURL:location toURL:destination error:&error]) {
        NSURL *manifestURL = [[groupURL URLByAppendingPathComponent:@"BackgroundDownloads"] URLByAppendingPathComponent:@"manifest.json"];
        NSMutableArray *entries = [NSMutableArray array];
        NSData *existing = [NSData dataWithContentsOfURL:manifestURL];
        if (existing) {
            id parsed = [NSJSONSerialization JSONObjectWithData:existing options:0 error:nil];
            if ([parsed isKindOfClass:NSArray.class]) {
                [entries addObjectsFromArray:parsed];
            }
        }
        [entries addObject:@{
            @"sessionID": self.sessionID ?: @"",
            @"taskID": @(downloadTask.taskIdentifier),
            @"url": downloadTask.originalRequest.URL.absoluteString ?: @"",
            @"file": [NSString stringWithFormat:@"BackgroundDownloads/%@/%@", sanitized, fileName],
            @"statusCode": @([(NSHTTPURLResponse *)downloadTask.response statusCode]),
            @"finishedAt": @([NSDate date].timeIntervalSince1970),
        }];
        if (entries.count > 200) {
            [entries removeObjectsInRange:NSMakeRange(0, entries.count - 200)];
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:entries options:0 error:nil];
        [data writeToURL:manifestURL options:NSDataWritingAtomic error:nil];
        ZCSSSyncLog([NSString stringWithFormat:@"background courier stored id=%@ task=%ld", self.sessionID, (long)downloadTask.taskIdentifier]);
    } else {
        ZCSSSyncLog([NSString stringWithFormat:@"background courier store failed id=%@ error=%@", self.sessionID, error.localizedDescription]);
    }
}

- (void)urlSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    ZCSSSyncLog([NSString stringWithFormat:@"background courier finished id=%@", self.sessionID]);
    if (self.finishOnce) {
        self.finishOnce();
    }
}

@end

static void ZCSSHandleBackgroundEvents(id self, SEL _cmd, UIApplication *application, NSString *identifier, void (^completionHandler)(void)) {
    ZCSSSyncLog([NSString stringWithFormat:@"background events id=%@ state=%ld (SS process)", identifier, (long)application.applicationState]);
    __block BOOL finished = NO;
    void (^finishOnce)(void) = ^{
        if (finished) {
            return;
        }
        finished = YES;
        [ZCSSBackgroundCouriers removeObjectForKey:identifier];
        completionHandler();
    };
    // Backstop: the handler must fire even if neither the
    // courier nor an original implementation completes.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!finished) {
            ZCSSSyncLog([NSString stringWithFormat:@"background events id=%@ backstop completing", identifier]);
            finishOnce();
        }
    });
    ZCSSBackgroundCourierDelegate *delegate = [[ZCSSBackgroundCourierDelegate alloc] init];
    delegate.sessionID = identifier;
    delegate.finishOnce = finishOnce;
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:identifier];
    configuration.sessionSendsLaunchEvents = YES;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:delegate delegateQueue:nil];
    if (!ZCSSBackgroundCouriers) {
        ZCSSBackgroundCouriers = [NSMutableDictionary dictionary];
    }
    ZCSSBackgroundCouriers[identifier] = @{@"delegate": delegate, @"session": session};
    ZCSSSyncLog([NSString stringWithFormat:@"background courier session created id=%@", identifier]);
}

static void ZCSSInstallBackgroundEventsHandler(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id delegate = UIApplication.sharedApplication.delegate;
        Class delegateClass = delegate ? [delegate class] : NSClassFromString(@"SideStore.AppDelegate");
        if (!delegateClass) {
            ZCSSSyncLog(@"background events: app delegate class missing, handler skipped");
            return;
        }
        SEL selector = @selector(application:handleEventsForBackgroundURLSession:completionHandler:);
        Method existing = class_getInstanceMethod(delegateClass, selector);
        if (existing) {
            // Wrap: courier + backstop run first, then the
            // original implementation with the guarded
            // handler, so SideStore's own sessions keep
            // their handling and foreign ones still finish.
            IMP original = method_getImplementation(existing);
            IMP wrapper = imp_implementationWithBlock(^(id self, UIApplication *application, NSString *identifier, void (^completionHandler)(void)) {
                __block BOOL finished = NO;
                void (^guarded)(void) = ^{
                    if (finished) {
                        return;
                    }
                    finished = YES;
                    completionHandler();
                };
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!finished) {
                        ZCSSSyncLog([NSString stringWithFormat:@"background events id=%@ backstop completing (wrapped)", identifier]);
                        guarded();
                    }
                });
                ZCSSSyncLog([NSString stringWithFormat:@"background events id=%@ state=%ld (SS process, wrapped)", identifier, (long)application.applicationState]);
                ((void (*)(id, SEL, UIApplication *, NSString *, void (^)(void)))original)(self, selector, application, identifier, guarded);
            });
            method_setImplementation(existing, wrapper);
            ZCSSSyncLog(@"background events: wrapped existing app delegate handler");
        } else {
            class_addMethod(delegateClass, selector, (IMP)ZCSSHandleBackgroundEvents, "v@:@@@");
            ZCSSSyncLog(@"background events: installed app delegate handler");
        }
    });
}


// ---------------------------------------------------------------------------
// 导入登录投递 (2.0.0.136): the host Settings page writes a
// sign-in note (Library/Preferences/signin-courier.plist in the
// guest container) from a BariStore session export; this courier
// delivers it inside the guest on launch — keychain items under
// both service names, standard defaults, then CoreData Account/
// Team activation once SideStore's own store is open — and
// deletes the note. Shape follows iLoaderX's SignInCourier.
// SideStore itself is untouched; remove this section together
// with SideStoreTokenImportView.swift when upstream sign-in
// works again. Secrets are never logged.

static NSString *ZCSignInNotePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/signin-courier.plist"];
}

// Security symbols resolve dynamically: this framework does not
// link Security (same as ZCPublishDeviceUDID).
typedef OSStatus (*ZCSecItemFn)(CFDictionaryRef, CFTypeRef *);
static CFStringRef ZCSecConstant(const char *name) {
    CFStringRef *slot = dlsym(RTLD_DEFAULT, name);
    return slot ? *slot : NULL;
}

static NSString *ZCKeychainReadString(NSString *service, NSString *account) {
    ZCSecItemFn copyMatching = dlsym(RTLD_DEFAULT, "SecItemCopyMatching");
    if (!copyMatching) return nil;
    NSDictionary *query = @{
        (__bridge id)ZCSecConstant("kSecClass"): (__bridge id)ZCSecConstant("kSecClassGenericPassword"),
        (__bridge id)ZCSecConstant("kSecAttrService"): service,
        (__bridge id)ZCSecConstant("kSecAttrAccount"): account,
        (__bridge id)ZCSecConstant("kSecAttrSynchronizable"): (__bridge id)ZCSecConstant("kSecAttrSynchronizableAny"),
        (__bridge id)ZCSecConstant("kSecReturnData"): @YES,
        (__bridge id)ZCSecConstant("kSecMatchLimit"): (__bridge id)ZCSecConstant("kSecMatchLimitOne"),
    };
    CFTypeRef result = NULL;
    if (copyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess || !result) {
        return nil;
    }
    return [[NSString alloc] initWithData:(__bridge_transfer NSData *)result encoding:NSUTF8StringEncoding];
}

static BOOL ZCKeychainWrite(NSString *service, NSString *account, NSData *data) {
    ZCSecItemFn add = dlsym(RTLD_DEFAULT, "SecItemAdd");
    OSStatus (*deleteItem)(CFDictionaryRef) = dlsym(RTLD_DEFAULT, "SecItemDelete");
    if (!add || !deleteItem) return NO;
    NSDictionary *identity = @{
        (__bridge id)ZCSecConstant("kSecClass"): (__bridge id)ZCSecConstant("kSecClassGenericPassword"),
        (__bridge id)ZCSecConstant("kSecAttrService"): service,
        (__bridge id)ZCSecConstant("kSecAttrAccount"): account,
        (__bridge id)ZCSecConstant("kSecAttrSynchronizable"): (__bridge id)ZCSecConstant("kSecAttrSynchronizableAny"),
    };
    deleteItem((__bridge CFDictionaryRef)identity);
    NSMutableDictionary *item = [identity mutableCopy];
    item[(__bridge id)ZCSecConstant("kSecAttrSynchronizable")] = @YES;
    item[(__bridge id)ZCSecConstant("kSecAttrAccessible")] = (__bridge id)ZCSecConstant("kSecAttrAccessibleAfterFirstUnlock");
    item[(__bridge id)ZCSecConstant("kSecValueData")] = data;
    OSStatus status = add((__bridge CFDictionaryRef)item, NULL);
    if (status != errSecSuccess) {
        ZCSSLog([NSString stringWithFormat:@"token import: keychain write %@/%@ failed status=%d", service, account, (int)status]);
        return NO;
    }
    return YES;
}

static void ZCKeychainDelete(NSString *service, NSString *account) {
    OSStatus (*deleteItem)(CFDictionaryRef) = dlsym(RTLD_DEFAULT, "SecItemDelete");
    if (!deleteItem) return;
    NSDictionary *identity = @{
        (__bridge id)ZCSecConstant("kSecClass"): (__bridge id)ZCSecConstant("kSecClassGenericPassword"),
        (__bridge id)ZCSecConstant("kSecAttrService"): service,
        (__bridge id)ZCSecConstant("kSecAttrAccount"): account,
        (__bridge id)ZCSecConstant("kSecAttrSynchronizable"): (__bridge id)ZCSecConstant("kSecAttrSynchronizableAny"),
    };
    deleteItem((__bridge CFDictionaryRef)identity);
}

static BOOL ZCActivateImportedAccount(NSDictionary *note, NSPersistentStoreCoordinator *coordinator) {
    NSDictionary *accountInfo = note[@"account"];
    NSDictionary *teamInfo = note[@"team"];
    NSManagedObjectModel *model = coordinator.managedObjectModel;
    NSEntityDescription *accountEntity = model.entitiesByName[@"Account"];
    NSEntityDescription *teamEntity = model.entitiesByName[@"Team"];
    if (!accountEntity || !teamEntity ||
        !accountEntity.attributesByName[@"appleID"] || !teamEntity.attributesByName[@"identifier"]) {
        ZCSSLog(@"token import: Account/Team entities missing, activation skipped");
        return NO;
    }
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSPrivateQueueConcurrencyType];
    context.persistentStoreCoordinator = coordinator;
    context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy;
    __block BOOL ok = NO;
    [context performBlockAndWait:^{
        @try {
            NSFetchRequest *teamFetch = [NSFetchRequest fetchRequestWithEntityName:@"Team"];
            teamFetch.predicate = [NSPredicate predicateWithFormat:@"identifier == %@", teamInfo[@"identifier"]];
            NSManagedObject *team = [context executeFetchRequest:teamFetch error:nil].firstObject;
            NSManagedObject *account = [team valueForKey:@"account"];
            if (!account) {
                NSFetchRequest *accountFetch = [NSFetchRequest fetchRequestWithEntityName:@"Account"];
                accountFetch.predicate = [NSPredicate predicateWithFormat:@"identifier == %@ OR appleID ==[c] %@",
                                          accountInfo[@"identifier"], accountInfo[@"appleID"]];
                account = [context executeFetchRequest:accountFetch error:nil].firstObject;
            }
            if (!account) {
                account = [[NSManagedObject alloc] initWithEntity:accountEntity insertIntoManagedObjectContext:context];
                [account setValue:accountInfo[@"identifier"] forKey:@"identifier"];
                [account setValue:accountInfo[@"firstName"] ?: @"" forKey:@"firstName"];
                [account setValue:accountInfo[@"lastName"] ?: @"" forKey:@"lastName"];
            }
            if (!team) {
                team = [[NSManagedObject alloc] initWithEntity:teamEntity insertIntoManagedObjectContext:context];
                [team setValue:teamInfo[@"identifier"] forKey:@"identifier"];
            }
            [account setValue:accountInfo[@"appleID"] forKey:@"appleID"];
            [team setValue:teamInfo[@"name"] ?: @"" forKey:@"name"];
            [team setValue:teamInfo[@"type"] ?: @0 forKey:@"type"];
            if (![team valueForKey:@"account"]) {
                [team setValue:account forKey:@"account"];
            }
            for (NSManagedObject *other in [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Account"] error:nil]) {
                [other setValue:@(other == account) forKey:@"isActiveAccount"];
            }
            for (NSManagedObject *other in [context executeFetchRequest:[NSFetchRequest fetchRequestWithEntityName:@"Team"] error:nil]) {
                [other setValue:@(other == team) forKey:@"isActiveTeam"];
            }
            NSError *error = nil;
            ok = [context save:&error];
            ZCSSLog([NSString stringWithFormat:@"token import: CoreData activation %@%@",
                     ok ? @"done" : @"failed", error ? [NSString stringWithFormat:@" (%@)", error.localizedDescription] : @""]);
        } @catch (NSException *exception) {
            ZCSSLog([NSString stringWithFormat:@"token import: CoreData activation exception %@", exception.name]);
        }
    }];
    return ok;
}

static void ZCDeliverSignInNote(void) {
    NSString *path = ZCSignInNotePath();
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSDictionary *note = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *accountInfo = note[@"account"];
    NSDictionary *teamInfo = note[@"team"];
    NSDate *until = note[@"until"];
    if (![note isKindOfClass:NSDictionary.class] || [note[@"format"] intValue] != 1 ||
        ![until isKindOfClass:NSDate.class] || until.timeIntervalSinceNow < 0 ||
        ![accountInfo[@"appleID"] isKindOfClass:NSString.class] ||
        ![accountInfo[@"identifier"] isKindOfClass:NSString.class] ||
        ![teamInfo[@"identifier"] isKindOfClass:NSString.class]) {
        ZCSSLog(@"token import: note invalid or expired, dropped");
        [fm removeItemAtPath:path error:nil];
        return;
    }
    NSArray<NSString *> *services = note[@"services"];
    if (![services isKindOfClass:NSArray.class] || services.count == 0) {
        services = @[@"app.reiko.zcontainer", @"com.SideStore.SideStore"];
    }
    // The note only exists because the user explicitly tapped
    // 导入登录 in host Settings (2.0.0.138): it replaces whatever
    // account residue is in the keychain. A leftover email with
    // no certificate/active account must not block it (that was
    // the .137 failure). Log the replaced domain only.
    for (NSString *service in services) {
        NSString *existing = ZCKeychainReadString(service, @"appleIDEmailAddress");
        if (existing.length && [existing caseInsensitiveCompare:accountInfo[@"appleID"]] != NSOrderedSame) {
            NSString *domain = [existing componentsSeparatedByString:@"@"].lastObject ?: @"?";
            ZCSSLog([NSString stringWithFormat:@"token import: explicit import replaces existing account (%@, %@)", service, domain]);
        }
    }
    NSMutableDictionary *keychain = [note[@"keychain"] isKindOfClass:NSDictionary.class]
        ? [note[@"keychain"] mutableCopy] : nil;
    // deviceUDID: the host only knows it after SideStore's pairing
    // channel published it, so the note may lack it (udid=false).
    // Preserve any UDID already in the keychain under either
    // service and mirror it to both; SideStore re-learns it from
    // pairing otherwise. Not required for token sign-in itself.
    if (keychain && !keychain[@"deviceUDID"]) {
        for (NSString *service in services) {
            NSString *udid = ZCKeychainReadString(service, @"deviceUDID");
            if (udid.length >= 20) {
                keychain[@"deviceUDID"] = udid;
                ZCSSLog(@"token import: deviceUDID preserved from existing keychain");
                break;
            }
        }
        if (!keychain[@"deviceUDID"]) {
            ZCSSLog(@"token import: deviceUDID absent, SideStore pairing will supply it");
        }
    }
    NSSet<NSString *> *allowed = [NSSet setWithArray:@[
        @"appleIDEmailAddress", @"appleIDAdsid", @"appleIDXcodeToken",
        @"identifier",
        @"signingCertificate", @"signingCertificatePassword",
        @"deviceUDID"]];
    // 2.0.0.140: keep BariStore's identifier (SideStore parses
    // its base64 form into the same UUID), clear only adiPb so
    // SideStore re-provisions it in hex under that identity.
    // Importing adiPb as-is was -45061 (.138); clearing the
    // identifier too made Apple reject the session (1100, .139).
    NSArray<NSString *> *clearKeys = note[@"clearKeychain"];
    if ([clearKeys isKindOfClass:NSArray.class]) {
        for (NSString *service in services) {
            for (NSString *key in clearKeys) {
                if ([key isEqualToString:@"identifier"] || [key isEqualToString:@"adiPb"]) {
                    ZCKeychainDelete(service, key);
                }
            }
        }
        ZCSSLog(@"token import: adiPb cleared, identifier kept, SideStore will re-provision");
    }
    BOOL allWritten = YES;
    if ([keychain isKindOfClass:NSDictionary.class]) {
        for (NSString *service in services) {
            for (NSString *key in keychain) {
                if (![allowed containsObject:key]) continue;
                id value = keychain[key];
                NSData *bytes = [value isKindOfClass:NSData.class] ? value
                    : [value isKindOfClass:NSString.class] ? [value dataUsingEncoding:NSUTF8StringEncoding] : nil;
                if (bytes && !ZCKeychainWrite(service, key, bytes)) {
                    allWritten = NO;
                }
            }
        }
    }
    if (!allWritten) {
        // Keep the note; next launch retries.
        ZCSSLog(@"token import: keychain delivery incomplete, note kept for retry");
        return;
    }
    // Secrets leave the note the moment they are delivered.
    NSMutableDictionary *stripped = [note mutableCopy];
    [stripped removeObjectForKey:@"keychain"];
    NSData *strippedData = [NSPropertyListSerialization dataWithPropertyList:stripped format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    [strippedData writeToFile:path atomically:YES];

    NSDictionary *defaults = note[@"defaults"];
    if ([defaults isKindOfClass:NSDictionary.class]) {
        NSUserDefaults *standard = NSUserDefaults.standardUserDefaults;
        for (NSString *key in defaults) {
            // isDeviceRegistered / activeAppsLimit only seed when
            // absent (courier rule); the anisette alignment keys
            // must win over whatever was picked before.
            BOOL seedOnly = [key isEqualToString:@"isDeviceRegistered"] || [key isEqualToString:@"activeAppsLimit"];
            if (seedOnly && [standard objectForKey:key]) continue;
            [standard setObject:defaults[key] forKey:key];
        }
        [standard removeObjectForKey:@"customAnisetteSerialNumber"];
        [standard synchronize];
    }
    ZCSSLog(@"token import: keychain+defaults delivered, waiting for store");

    // CoreData activation waits for SideStore's own coordinator
    // to open its store; the note (now secret-free) is deleted
    // once activation lands.
    __block id observer = nil;
    observer = [NSNotificationCenter.defaultCenter
        addObserverForName:NSPersistentStoreCoordinatorStoresDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *notification) {
        NSPersistentStoreCoordinator *coordinator = notification.object;
        if (![coordinator isKindOfClass:NSPersistentStoreCoordinator.class] ||
            coordinator.persistentStores.count == 0) {
            return;
        }
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (ZCActivateImportedAccount(note, coordinator)) {
                [NSFileManager.defaultManager removeItemAtPath:path error:nil];
                ZCSSLog(@"token import: note delivered and removed");
            } else {
                ZCSSLog(@"token import: activation failed, note kept");
            }
        });
    }];
}

void installSideStoreHooks(void) {
    ZCInstallCrashDiagnostics();
    ZCDeliverSignInNote();

    // 每个钩子都先验宿主接口存在，缺失则跳过并记日志。
    if ([NSBundle respondsToSelector:@selector(appbundleIdentifier)]) {
        swizzleClassMethod(NSBundle.class, @selector(appbundleIdentifier), @selector(hook_appbundleIdentifier));
    } else {
        ZCSSLog(@"NSBundle appbundleIdentifier missing, identity claim skipped");
    }
    if ([NSBundle respondsToSelector:@selector(storeAppBundleIdentifier)]) {
        swizzleClassMethod(NSBundle.class, @selector(storeAppBundleIdentifier), @selector(hook_storeAppBundleIdentifier));
    } else {
        ZCSSLog(@"NSBundle storeAppBundleIdentifier missing, store identity claim skipped");
    }
    if ([NSBundle instancesRespondToSelector:@selector(altstoreAppGroup)]) {
        swizzle(NSBundle.class, @selector(altstoreAppGroup), @selector(hook_altstoreAppGroup));
    } else {
        ZCSSLog(@"NSBundle altstoreAppGroup missing, app group redirection skipped");
    }
    if ([NSBundle respondsToSelector:@selector(activeBundle)]) {
        swizzleClassMethod(NSBundle.class, @selector(activeBundle), @selector(hook_activeBundle));
    }
    if ([NSBundle respondsToSelector:@selector(baseAltStoreAppGroupID)]) {
        swizzleClassMethod(NSBundle.class, @selector(baseAltStoreAppGroupID), @selector(hook_baseAltStoreAppGroupID));
    }
    // 裸组名容器兜底（见 NSFileManager(SideStoreHooks) 注释）。
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(ss_hook_containerURLForSecurityApplicationGroupIdentifier:));
    // GrandSlam 登录声明（见 NSURLSession(SideStoreHooks)）。
    swizzle(NSURLSession.class,
            @selector(dataTaskWithRequest:completionHandler:),
            @selector(ss_hook_dataTaskWithRequest:completionHandler:));
    swizzle(NSURLSession.class,
            @selector(dataTaskWithRequest:),
            @selector(ss_hook_dataTaskWithRequest:));
    swizzle(NSURLSession.class,
            @selector(uploadTaskWithRequest:fromData:completionHandler:),
            @selector(ss_hook_uploadTaskWithRequest:fromData:completionHandler:));
    swizzle(NSURLSession.class,
            @selector(uploadTaskWithRequest:fromData:),
            @selector(ss_hook_uploadTaskWithRequest:fromData:));
    swizzle(NSURLSession.class,
            @selector(downloadTaskWithRequest:completionHandler:),
            @selector(ss_hook_downloadTaskWithRequest:completionHandler:));
    swizzle(NSURLSession.class,
            @selector(downloadTaskWithRequest:),
            @selector(ss_hook_downloadTaskWithRequest:));
    // Swift async data(for:) 兜底：协议层拦截 + 新建 session 配置注入。
    [NSURLProtocol registerClass:ZCSSGrandSlamProtocol.class];
    swizzleClassMethod(NSURLSession.class,
            @selector(sessionWithConfiguration:delegate:delegateQueue:),
            @selector(ss_hook_sessionWithConfiguration:delegate:delegateQueue:));
    swizzleClassMethod(NSURLSession.class,
            @selector(sessionWithConfiguration:),
            @selector(ss_hook_sessionWithConfiguration:));
    ZCSSLog(@"GrandSlam declaration hooks installed (protocol+session injection)");
    swizzleClassMethod(NSURLSessionConfiguration.class,
            @selector(defaultSessionConfiguration),
            @selector(ss_hook_defaultSessionConfiguration));
    swizzleClassMethod(NSURLSessionConfiguration.class,
            @selector(ephemeralSessionConfiguration),
            @selector(ss_hook_ephemeralSessionConfiguration));
    ZCSSLog(@"hooks installed: identity=app.reiko.zcontainer group fallback on");

    // CoreData 诊断：存储加载与 save 时刻的 stores 数写进 ZCSS.log。
    if ([NSPersistentContainer instancesRespondToSelector:@selector(loadPersistentStoresWithCompletionHandler:)]) {
        swizzle(NSPersistentContainer.class, @selector(loadPersistentStoresWithCompletionHandler:), @selector(ss_hook_loadPersistentStoresWithCompletionHandler:));
    }
    if ([NSManagedObjectContext instancesRespondToSelector:@selector(save:)]) {
        swizzle(NSManagedObjectContext.class, @selector(save:), @selector(ss_hook_save:));
    }
    SSPreflightStoreCheck();
    SSInstallPairingWatcher();

    // replace altStoreSourceURL
    Class sourceClass = PrivClass(Source);
    Method altStoreSourceURLMethod = sourceClass ? class_getClassMethod(sourceClass, @selector(altStoreSourceURL)) : NULL;
    if (altStoreSourceURLMethod) {
        method_setImplementation(altStoreSourceURLMethod, (IMP)SideStoreSource_hook_altStoreSourceURL);
        ZCSSLog(@"source claim: altStoreSourceURL -> zc-ss apps.json");
    } else {
        ZCSSLog(@"Source.altStoreSourceURL missing, source claim skipped");
    }

    SSStartLogCapture();

    // Anisette 状态头、News 页签移除、图标兜底与进程形态无关：
    // 内置 SS 以变身形态在宿主进程运行（isLiveProcess=false），
    // 但 SS 也会在 LiveProcess 里跑刷新，那边装上这些钩子同样
    // 无害。旧版把状态头锁在 !isLiveProcess 分支里，真机上
    // 一旦进程形态判断漂移状态头就整体消失，所以移出分支并
    // 把分支结果写进日志。保活仍只在宿主进程装。
    ZCSSLog([NSString stringWithFormat:@"install branch liveProcess=%d sideStore=%d", NSUserDefaults.isLiveProcess, NSUserDefaults.isSideStore]);
    SSInstallAnisetteStatusHeader();
    SSInstallLatencyStrip();
    SSInstallNewsTabRemoval();
    SSInstallIconFallback();
    SSInstallAlternateIcons();

    if (!NSUserDefaults.isLiveProcess) {
        SSInstallPairingKeepalive();
        // Cover SideStore's own launch screen (2.0.0.91); the
        // observer is in place from +load, before any scene
        // connects, and the cover itself is fail-closed.
        SSInstallLaunchCover();
        // add escape button
        Class myAppsClass = PrivClass(MyAppsViewController);
        Method viewDidLoadMethod = myAppsClass ? class_getInstanceMethod(myAppsClass, @selector(viewDidLoad)) : NULL;
        if (viewDidLoadMethod) {
            SideStoreMyAppsViewController_orig_viewDidload = (void (*)(UICollectionViewController *, SEL))method_getImplementation(viewDidLoadMethod);
            method_setImplementation(viewDidLoadMethod, (IMP)SideStoreMyAppsViewController_hook_viewDidload);
            class_addMethod(myAppsClass, @selector(escapeButtonTapped:), (IMP)SideStoreMyAppsViewController_hook_escapeButtonTapped, "v@:@");
        } else {
            ZCSSLog(@"MyAppsViewController.viewDidLoad missing, escape button skipped");
        }

        // add version number
        SSVersionWindows = [NSMutableDictionary dictionary];

        SSSceneObserver =
        [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *notification) {
            UIScene *scene = notification.object;

            if ([scene isKindOfClass:UIWindowScene.class]) {
                SSInstallVersionWindow((UIWindowScene *)scene);
                ZCSSBootWatchdog();
                ZCSSInstallLifecycleLogging();
                ZCSSInstallBackgroundEventsHandler();
                ZCSSStartHeartbeat();
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    ZCPublishDeviceUDID();
                });
                static dispatch_once_t probeOnce;
                dispatch_once(&probeOnce, ^{
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        ZCProbeLocalDevVPNLoopback();
                    });
                });
                // Re-pairing finishes while SideStore is already
                // active, so activation alone misses the UDID it
                // leaves (2.0.0.10). Bisect revert (2.0.0.14):
                // the repeating 5s keychain timer goes back to
                // the 2.0.0.9 shape — activation publish plus
                // one delayed retry — and the pairing watcher
                // publishes on pairing-file changes, which is
                // the moment a re-pair actually lands. Reads
                // stay off the main thread.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    ZCSSSyncLog(@"udid delayed retry");
                    ZCPublishDeviceUDID();
                });
            }
        }];
    }
}
#pragma clang diagnostic pop

// The device UDID channel (2.0.0.9): SideStore learns the UDID
// from pairing and keeps it in its keychain. Guests that need
// it (source apps filling the UDID for unlock flows) can't read
// SideStore's keychain, so the value is republished to the app
// group's defaults under ZCDeviceUDID, where any guest can read
// it through the shared suite. Read-only and one-way: nothing
// writes back into SideStore, and the value itself is never
// logged. Security symbols resolve dynamically so the support
// framework gains no new link dependency.
static BOOL ZCPublishDeviceUDID(void) {
    static NSString *lastPublished = nil;
    @try {
        void *copyMatching = dlsym(RTLD_DEFAULT, "SecItemCopyMatching");
        if (!copyMatching) {
            return NO;
        }
        CFStringRef (^constant)(const char *) = ^CFStringRef(const char *name) {
            CFStringRef *slot = dlsym(RTLD_DEFAULT, name);
            return slot ? *slot : NULL;
        };
        CFStringRef secClass = constant("kSecClass");
        CFStringRef secClassGeneric = constant("kSecClassGenericPassword");
        CFStringRef secService = constant("kSecAttrService");
        CFStringRef secAccount = constant("kSecAttrAccount");
        CFStringRef secReturnData = constant("kSecReturnData");
        CFStringRef secMatchLimit = constant("kSecMatchLimit");
        CFStringRef secMatchLimitOne = constant("kSecMatchLimitOne");
        if (!secClass || !secClassGeneric || !secService || !secAccount ||
            !secReturnData || !secMatchLimit || !secMatchLimitOne) {
            return NO;
        }
        // No synchronizable-any clause (2.0.0.14): it drags
        // the iCloud Keychain sync daemon into a plain local
        // read and can stall the caller for seconds. The
        // SideStore UDID item is device-local.
        NSMutableDictionary *query = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            (__bridge id)secClassGeneric, (__bridge id)secClass,
            @"com.SideStore.SideStore", (__bridge id)secService,
            @"deviceUDID", (__bridge id)secAccount,
            @YES, (__bridge id)secReturnData,
            (__bridge id)secMatchLimitOne, (__bridge id)secMatchLimit,
            nil];
        CFTypeRef result = NULL;
        OSStatus status = ((OSStatus (*)(CFDictionaryRef, CFTypeRef *))copyMatching)((__bridge CFDictionaryRef)query, &result);
        if (status != errSecSuccess || !result) {
            return NO;
        }
        NSString *udid = [[NSString alloc] initWithData:(__bridge_transfer NSData *)result encoding:NSUTF8StringEncoding];
        if (udid.length < 20) {
            return NO;
        }
        if ([udid isEqualToString:lastPublished]) {
            return YES;
        }
        lastPublished = udid;
        [NSUserDefaults.lcSharedDefaults setObject:udid forKey:@"ZCDeviceUDID"];
        // Tell the host at once, so DeviceInfo.json refreshes
        // without waiting for a Zeus query or a restart.
        notify_post("com.kdt.livecontainer.udidPublished");
        ZCSSLog(@"udid channel: device UDID published to shared defaults");
        return YES;
    } @catch (NSException *exception) {
        ZCSSLog([NSString stringWithFormat:@"udid channel failed: %@", exception]);
        return NO;
    }
}

void installSideStoreNotificationHooks(void) {
    swizzle(UNUserNotificationCenter.class,
            @selector(addNotificationRequest:withCompletionHandler:),
            @selector(lc_addNotificationRequest:withCompletionHandler:));
    swizzle(UNUserNotificationCenter.class,
            @selector(removePendingNotificationRequestsWithIdentifiers:),
            @selector(lc_removePendingNotificationRequestsWithIdentifiers:));
    swizzle(UNUserNotificationCenter.class,
            @selector(getNotificationSettingsWithCompletionHandler:),
            @selector(lc_getNotificationSettingsWithCompletionHandler:));
}
