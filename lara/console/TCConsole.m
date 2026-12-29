#import "TCConsole.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <mach-o/dyld.h>

#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netdb.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <stdio.h>
#import <string.h>
#import <sys/select.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <time.h>
#import <unistd.h>

#import <dlfcn.h>
#import "libkrw.h"
#import "krw_bridge.h"
#import "offsets.h"
#import "offsets_profile.h"
#import "RemoteCall.h"
#import "rc.h"

#import <mach/mach.h>
#import <mach/thread_act.h>

// Swift bridges (lara/lara.swift) for remote lifecycle / RemoteCall recovery.
extern int32_t lara_console_lifecycle_set(int32_t phase, int32_t force);
extern int32_t lara_console_rc_reinit(void);

#pragma mark - Main-thread watchdog / sampler
//
// iPadOS 27 finding: after a lock/unlock cycle the app can wedge with its main
// queue no longer draining (queued DispatchQueue.main.async blocks never run),
// which makes the whole UI look "failing" even though the process - and the
// console's own thread - stay alive. Detect it and capture where main is stuck.

static mach_port_t gTCMainThreadPort = MACH_PORT_NULL;
static volatile int64_t gTCMainHeartbeatMs = 0;

static int64_t TCMonotonicMs(void) {
    return (int64_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL);
}

#define TC_WD_LOG_CAP 64
static char gTCWDLog[TC_WD_LOG_CAP][224];
static int gTCWDLogCount = 0;
static NSObject *gTCWDLock = nil;

static void TCWatchdogRecord(NSString *msg) {
    if (gTCWDLock == nil) gTCWDLock = [NSObject new];
    @synchronized (gTCWDLock) {
        const char *c = msg.UTF8String ?: "";
        snprintf(gTCWDLog[gTCWDLogCount % TC_WD_LOG_CAP], sizeof(gTCWDLog[0]), "%s", c);
        gTCWDLogCount++;
    }
}

static NSArray<NSString *> *TCWatchdogEntries(void) {
    if (gTCWDLock == nil) gTCWDLock = [NSObject new];
    NSMutableArray *out = [NSMutableArray array];
    @synchronized (gTCWDLock) {
        int total = gTCWDLogCount;
        int start = total > TC_WD_LOG_CAP ? total - TC_WD_LOG_CAP : 0;
        for (int i = start; i < total; i++) {
            [out addObject:[NSString stringWithUTF8String:gTCWDLog[i % TC_WD_LOG_CAP]]];
        }
    }
    return out;
}

static NSDictionary *TCSampleMainThread(void) {
    int64_t last = gTCMainHeartbeatMs;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (last > 0) out[@"main_stall_ms"] = @(TCMonotonicMs() - last);
    if (gTCMainThreadPort == MACH_PORT_NULL) {
        out[@"error"] = @"main thread port not captured";
        return out;
    }
    arm_thread_state64_t st;
    memset(&st, 0, sizeof(st));
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(gTCMainThreadPort, ARM_THREAD_STATE64,
                                        (thread_state_t)&st, &count);
    if (kr != KERN_SUCCESS) {
        out[@"error"] = [NSString stringWithFormat:@"thread_get_state kr=%d", kr];
        return out;
    }
    out[@"pc"] = [NSString stringWithFormat:@"0x%llx",
                  (unsigned long long)arm_thread_state64_get_pc(st)];
    out[@"lr"] = [NSString stringWithFormat:@"0x%llx",
                  (unsigned long long)arm_thread_state64_get_lr(st)];
    out[@"sp"] = [NSString stringWithFormat:@"0x%llx",
                  (unsigned long long)arm_thread_state64_get_sp(st)];
    out[@"fp"] = [NSString stringWithFormat:@"0x%llx",
                  (unsigned long long)arm_thread_state64_get_fp(st)];
    return out;
}

static void TCStartMainWatchdog(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            gTCMainThreadPort = mach_thread_self();
            gTCMainHeartbeatMs = TCMonotonicMs();
        });
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                         dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                                  (uint64_t)(0.25 * NSEC_PER_SEC),
                                  (uint64_t)(0.10 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            gTCMainHeartbeatMs = TCMonotonicMs();
        });
        dispatch_resume(timer);

        [NSThread detachNewThreadWithBlock:^{
            int64_t lastWarn = 0;
            for (;;) {
                [NSThread sleepForTimeInterval:1.0];
                int64_t last = gTCMainHeartbeatMs;
                if (last == 0) continue;
                int64_t now = TCMonotonicMs();
                int64_t stall = now - last;
                if (stall >= 4000 && (now - lastWarn) >= 4000) {
                    lastWarn = now;
                    NSDictionary *s = TCSampleMainThread();
                    NSString *line = [NSString stringWithFormat:
                        @"main stalled %lldms pc=%@ lr=%@ sp=%@ fp=%@ err=%@",
                        stall, s[@"pc"] ?: @"?", s[@"lr"] ?: @"?", s[@"sp"] ?: @"?",
                        s[@"fp"] ?: @"?", s[@"error"] ?: @"-"];
                    TCWatchdogRecord(line);
                    fprintf(stderr, "[watchdog] %s\n", line.UTF8String);
                    fflush(stderr);
                }
            }
        }];
    });
}

static NSString *TCHex(uint64_t value)
{
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value];
}

static NSError *TCErr(NSString *message)
{
    return [NSError errorWithDomain:@"TCConsole"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"error"}];
}

/// Parses a value that may arrive as a JSON number or a hex/decimal string.
static uint64_t TCParseU64(id value, uint64_t fallback)
{
    if ([value isKindOfClass:NSNumber.class]) {
        return [(NSNumber *)value unsignedLongLongValue];
    }
    if ([value isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (s.length == 0) return fallback;
        const char *c = s.UTF8String;
        if (c[0] == '0' && (c[1] == 'x' || c[1] == 'X')) {
            return strtoull(c, NULL, 16);
        }
        return strtoull(c, NULL, 0);
    }
    return fallback;
}

/// Does this process actually sign pointers? PACIA X16, X17 is a NOP when the
/// process runs as plain arm64 (no PAC), which makes RemoteCall impossible.
static uint64_t TCPACIA(uint64_t value, uint64_t modifier)
{
    uint64_t result = value;
    __asm__ volatile(
        "mov x16, %[value]\n"
        "mov x17, %[modifier]\n"
        ".long 0xdac10230\n"
        "mov %[value], x16\n"
        : [value] "+r"(result)
        : [modifier] "r"(modifier)
        : "x16", "x17");
    return result;
}

@interface TCConsole ()
{
    NSLock *_fdLock;
    NSLock *_cmdLock;
    NSLock *_ringLock;
    int _fd;
    BOOL _stopping;
    BOOL _running;
    BOOL _builtinsRegistered;
    int _captureReadFd;
    int _originalStderr;
    int _captureReadFdOut;
    int _originalStdout;
    BOOL _captureInstalled;
    NSTimeInterval _backoff;
    NSMutableDictionary<NSString *, TCConsoleHandler> *_handlers;
    NSMutableDictionary<NSString *, NSString *> *_summaries;
    NSMutableArray<NSString *> *_order;
    NSMutableArray<NSString *> *_ring;
    JSContext *_jsContext;
    dispatch_queue_t _jsQueue;
    RemoteCall *_rcSession;
}
- (JSContext *)jsContextLocked;
- (id)sanitizeJS:(id)object;
- (void)registerJSCommand:(NSString *)name
                  summary:(NSString *)summary
                 function:(JSValue *)function;
- (void)evaluateJSScript:(NSString *)script completion:(TCConsoleReply)reply;
@end

@implementation TCConsole

+ (TCConsole *)shared
{
    static TCConsole *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[TCConsole alloc] init]; });
    return instance;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _fdLock = [[NSLock alloc] init];
        _cmdLock = [[NSLock alloc] init];
        _ringLock = [[NSLock alloc] init];
        _fd = -1;
        _captureReadFd = -1;
        _captureReadFdOut = -1;
        _originalStderr = -1;
        _originalStdout = -1;
        _backoff = 1.0;
        _enabled = YES;
        _handlers = [NSMutableDictionary dictionary];
        _summaries = [NSMutableDictionary dictionary];
        _order = [NSMutableArray array];
        _ring = [NSMutableArray array];
        _jsQueue = dispatch_queue_create("dev.lara.console.js", DISPATCH_QUEUE_SERIAL);

        _host = @"192.168.1.132";
        _port = 1337;
        _authToken = @"devconsole_auth";
    }
    return self;
}

#pragma mark - Lifecycle

- (BOOL)isRunning { return _running; }

- (void)start
{
    if (!self.enabled) return;
    if (_running) return;
    _running = YES;
    _stopping = NO;
    _backoff = 1.0;

    [self installLogCapture];
    [self registerBuiltinCommands];
    TCStartMainWatchdog();

    [NSThread detachNewThreadSelector:@selector(connectionLoop)
                             toTarget:self
                           withObject:nil];
}

- (void)stop
{
    if (!_running) return;
    _running = NO;
    _stopping = YES;
    [_fdLock lock];
    int fd = _fd;
    if (fd >= 0) shutdown(fd, SHUT_RDWR);
    [_fdLock unlock];
}

#pragma mark - Command registry

- (void)registerCommand:(NSString *)name
                summary:(NSString *)summary
                handler:(TCConsoleHandler)handler
{
    if (name.length == 0 || handler == nil) return;
    [_cmdLock lock];
    if (_handlers[name] == nil) [_order addObject:name];
    _handlers[name] = handler;
    if (summary.length) _summaries[name] = summary;
    [_cmdLock unlock];
}

- (NSArray<NSString *> *)commandList
{
    [_cmdLock lock];
    NSArray<NSString *> *copy = [_order copy];
    [_cmdLock unlock];
    return copy;
}

- (void)executeLocalCommand:(NSString *)name
                       args:(NSDictionary *)args
                 completion:(TCConsoleReply)completion
{
    if (completion == nil) return;
    if (name.length == 0) { completion(nil, TCErr(@"empty command")); return; }
    [_cmdLock lock];
    TCConsoleHandler handler = _handlers[name];
    [_cmdLock unlock];
    if (handler == nil) {
        completion(nil, TCErr([NSString stringWithFormat:@"unknown command: %@", name]));
        return;
    }
    __block BOOL replied = NO;
    TCConsoleReply once = ^(id result, NSError *error) {
        if (replied) return;
        replied = YES;
        completion(result, error);
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            handler(args, once);
        } @catch (NSException *exception) {
            once(nil, TCErr(exception.reason ?: @"handler exception"));
        }
    });
}

#pragma mark - Logging

- (void)emitLog:(NSString *)message level:(NSString *)level
{
    NSString *text = message ?: @"";
    NSString *lvl = level.length ? level.uppercaseString : @"INFO";

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    time_t sec = tv.tv_sec;
    localtime_r(&sec, &tmv);
    char stamp[32];
    snprintf(stamp, sizeof(stamp), "%02d:%02d:%02d.%03d",
             tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(tv.tv_usec / 1000));

    NSString *formatted = [NSString stringWithFormat:@"[%s] [%@] %@", stamp, lvl, text];

    [_ringLock lock];
    [_ring addObject:formatted];
    if (_ring.count > 500) [_ring removeObjectsInRange:NSMakeRange(0, _ring.count - 500)];
    [_ringLock unlock];

    void (^onLog)(NSString *) = self.onLog;
    if (onLog) dispatch_async(dispatch_get_main_queue(), ^{ onLog(formatted); });

    [self sendJSON:@{
        @"type": @"log",
        @"level": lvl,
        @"message": text,
        @"timestamp": @([[NSDate date] timeIntervalSince1970]),
    }];
}

#pragma mark - Socket

- (void)connectionLoop
{
    @autoreleasepool {
        while (!_stopping) {
            int fd = [self connectSocket];
            if (fd < 0) {
                [self postStatus:TCConsoleStatusError
                          detail:[NSString stringWithFormat:@"cannot reach %@:%u",
                                  self.host, self.port]];
                [self sleepBackoff];
                continue;
            }
            [_fdLock lock];
            _fd = fd;
            [_fdLock unlock];
            _backoff = 1.0;
            [self postStatus:TCConsoleStatusConnected
                      detail:[NSString stringWithFormat:@"%@:%u", self.host, self.port]];
            [self sendJSON:@{
                @"type": @"hello",
                @"deviceId": [self deviceId],
                @"appVersion": [self appVersion],
                @"authToken": self.authToken ?: @"",
            }];
            [self readLoop:fd];
            [_fdLock lock];
            if (_fd == fd) _fd = -1;
            [_fdLock unlock];
            close(fd);
            if (_stopping) break;
            [self postStatus:TCConsoleStatusDisconnected detail:@"disconnected"];
            [self sleepBackoff];
        }
        [self postStatus:TCConsoleStatusDisconnected detail:@"stopped"];
    }
}

- (int)connectSocket
{
    NSString *service = [NSString stringWithFormat:@"%u", self.port];
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    int gai = getaddrinfo(self.host.UTF8String, service.UTF8String, &hints, &res);
    if (gai != 0 || res == NULL) return -1;
    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) { freeaddrinfo(res); return -1; }
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int rc = connect(fd, res->ai_addr, res->ai_addrlen);
    freeaddrinfo(res);
    if (rc != 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (rc != 0) {
        fd_set writable;
        FD_ZERO(&writable);
        FD_SET(fd, &writable);
        struct timeval tv; tv.tv_sec = 3; tv.tv_usec = 0;
        int ready = select(fd + 1, NULL, &writable, NULL, &tv);
        if (ready <= 0) { close(fd); return -1; }
        int err = 0;
        socklen_t elen = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0 || err != 0) {
            close(fd);
            return -1;
        }
    }
    fcntl(fd, F_SETFL, flags);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    return fd;
}

- (void)readLoop:(int)fd
{
    NSMutableData *buffer = [NSMutableData data];
    uint8_t chunk[4096];
    for (;;) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n > 0) {
            [buffer appendBytes:chunk length:(NSUInteger)n];
            [self drainLines:buffer];
        } else if (n == 0) {
            break;
        } else {
            if (errno == EINTR) continue;
            break;
        }
    }
}

- (void)drainLines:(NSMutableData *)buffer
{
    for (;;) {
        NSUInteger length = buffer.length;
        if (length == 0) break;
        const uint8_t *bytes = buffer.bytes;
        NSUInteger newline = NSNotFound;
        for (NSUInteger i = 0; i < length; i++) {
            if (bytes[i] == '\n') { newline = i; break; }
        }
        if (newline == NSNotFound) break;
        NSData *lineData = [buffer subdataWithRange:NSMakeRange(0, newline)];
        [buffer replaceBytesInRange:NSMakeRange(0, newline + 1) withBytes:NULL length:0];
        NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
        line = [line stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0) continue;
        [self handleIncomingLine:line];
    }
}

- (void)handleIncomingLine:(NSString *)line
{
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![object isKindOfClass:NSDictionary.class]) return;
    NSDictionary *payload = object;
    NSString *type = payload[@"type"];
    if ([type isEqualToString:@"exec"]) {
        NSString *name = payload[@"command"];
        id rawArgs = payload[@"args"];
        NSString *requestId = [payload[@"id"] isKindOfClass:NSString.class] ? payload[@"id"] : @"req";
        NSDictionary *args = [rawArgs isKindOfClass:NSDictionary.class] ? rawArgs : nil;
        [self emitLog:[NSString stringWithFormat:@"exec %@", name ?: @"?"] level:@"CMD"];
        [self executeLocalCommand:name ?: @"" args:args
                       completion:^(id result, NSError *error) {
            id body = error ? (error.localizedDescription ?: @"error") : (result ?: @{});
            [self sendJSON:@{
                @"type": @"result",
                @"id": requestId,
                @"status": error ? @"error" : @"ok",
                @"data": body,
            }];
            [self emitLog:[NSString stringWithFormat:@"result %@ %@", requestId,
                           error ? @"error" : @"ok"] level:@"CMD"];
        }];
    } else if ([type isEqualToString:@"welcome"]) {
        [self emitLog:[NSString stringWithFormat:@"listener: %@",
                       payload[@"message"] ?: @"connected"] level:@"INFO"];
    }
}

- (void)sendJSON:(NSDictionary *)object
{
    if (![NSJSONSerialization isValidJSONObject:object]) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    if (json == nil) return;
    NSMutableData *framed = [json mutableCopy];
    [framed appendBytes:"\n" length:1];
    [self sendBytes:framed];
}

- (void)sendBytes:(NSData *)data
{
    if (data.length == 0) return;
    [_fdLock lock];
    int fd = _fd;
    if (fd >= 0) {
        const uint8_t *bytes = data.bytes;
        size_t remaining = data.length;
        size_t offset = 0;
        while (offset < remaining) {
            ssize_t wrote = send(fd, bytes + offset, remaining - offset, 0);
            if (wrote > 0) offset += (size_t)wrote;
            else if (wrote < 0 && errno == EINTR) continue;
            else break;
        }
    }
    [_fdLock unlock];
}

- (void)postStatus:(TCConsoleStatus)status detail:(NSString *)detail
{
    void (^onStatus)(TCConsoleStatus, NSString *) = self.onStatus;
    if (onStatus) {
        NSString *text = detail ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{ onStatus(status, text); });
    }
}

- (void)sleepBackoff
{
    NSTimeInterval delay = _backoff;
    if (delay < 1.0) delay = 1.0;
    if (delay > 15.0) delay = 15.0;
    _backoff = delay * 2.0;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:delay];
    while (!_stopping && [deadline timeIntervalSinceNow] > 0.0) {
        [NSThread sleepForTimeInterval:0.2];
    }
}

#pragma mark - Log capture (stdout + stderr)

- (void)installLogCapture
{
    if (_captureInstalled) return;
    _captureInstalled = YES;
    [self captureFd:STDOUT_FILENO readFd:&_captureReadFdOut original:&_originalStdout label:@"out"];
    [self captureFd:STDERR_FILENO readFd:&_captureReadFd original:&_originalStderr label:@"err"];
    // lara logs with printf; with fd 1 on a pipe the C library would fully
    // buffer it, so make stdout line-buffered to keep logs live.
    setvbuf(stdout, NULL, _IOLBF, 0);
}

- (void)captureFd:(int)target readFd:(int *)readFd original:(int *)original label:(NSString *)label
{
    int fds[2];
    if (pipe(fds) != 0) return;
    int saved = dup(target);
    if (dup2(fds[1], target) < 0) {
        close(fds[0]);
        close(fds[1]);
        if (saved >= 0) close(saved);
        return;
    }
    close(fds[1]);
    *readFd = fds[0];
    *original = saved;
    NSThread *thread = [[NSThread alloc] initWithTarget:self
                                               selector:@selector(captureLoop:)
                                                 object:@{@"read": @(fds[0]), @"saved": @(saved)}];
    [thread start];
}

- (void)captureLoop:(NSDictionary *)info
{
    @autoreleasepool {
        int fd = [info[@"read"] intValue];
        int saved = [info[@"saved"] intValue];
        NSMutableData *buffer = [NSMutableData data];
        uint8_t chunk[2048];
        for (;;) {
            ssize_t n = read(fd, chunk, sizeof(chunk));
            if (n > 0) {
                if (saved >= 0) {
                    size_t offset = 0;
                    while (offset < (size_t)n) {
                        ssize_t wrote = write(saved, chunk + offset, (size_t)n - offset);
                        if (wrote <= 0) break;
                        offset += (size_t)wrote;
                    }
                }
                [buffer appendBytes:chunk length:(NSUInteger)n];
                [self drainCaptureLines:buffer];
            } else if (n == 0) {
                break;
            } else {
                if (errno == EINTR) continue;
                break;
            }
        }
    }
}

- (void)drainCaptureLines:(NSMutableData *)buffer
{
    for (;;) {
        NSUInteger length = buffer.length;
        if (length == 0) break;
        const uint8_t *bytes = buffer.bytes;
        NSUInteger newline = NSNotFound;
        for (NSUInteger i = 0; i < length; i++) {
            if (bytes[i] == '\n') { newline = i; break; }
        }
        if (newline == NSNotFound) break;
        NSData *lineData = [buffer subdataWithRange:NSMakeRange(0, newline)];
        [buffer replaceBytesInRange:NSMakeRange(0, newline + 1) withBytes:NULL length:0];
        NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
        line = [line stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0) continue;
        [self emitLog:line level:[self levelForLine:line]];
    }
}

- (NSString *)levelForLine:(NSString *)line
{
    NSString *upper = line.uppercaseString;
    if ([upper containsString:@"ERROR"] || [upper containsString:@"FAILED"] ||
        [upper containsString:@"PANIC"] || [upper containsString:@"ABORT"]) return @"ERROR";
    if ([upper containsString:@"WARN"]) return @"WARN";
    return @"INFO";
}

#pragma mark - JS runtime

static NSString *const kTCJSPrelude =
    @"function hex(n){ return '0x' + BigInt(n).toString(16); }\n"
    @"function dec(x){ return BigInt(x).toString(10); }\n"
    @"function u64(x){ return BigInt(x); }\n";

static uint64_t TCU64FromJSValue(JSValue *value, uint64_t fallback)
{
    if (value == nil || [value isUndefined] || [value isNull]) return fallback;
    return TCParseU64([value toObject], fallback);
}

- (id)sanitizeJS:(id)object
{
    if ([object isKindOfClass:JSValue.class]) {
        JSValue *value = object;
        if ([value isUndefined]) return @"";
        if ([value isNull]) return [NSNull null];
        if ([value isString]) return [value toString];
        if ([value isBoolean]) return @([value toBool]);
        if ([value isNumber]) return [value toNumber];
        id inner = [value toObject];
        if (inner == nil || inner == value) return [value toString] ?: @"";
        return [self sanitizeJS:inner];
    }
    if ([object isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        [(NSDictionary *)object enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            out[[key description]] = [self sanitizeJS:value];
        }];
        return out;
    }
    if ([object isKindOfClass:NSArray.class]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id value in (NSArray *)object) [out addObject:[self sanitizeJS:value]];
        return out;
    }
    if ([object isKindOfClass:NSString.class] || [object isKindOfClass:NSNumber.class] ||
        [object isKindOfClass:NSNull.class]) return object;
    return [object description] ?: @"";
}

static NSDictionary *TCLaraStatus(void)
{
    const krw_ctx_t *ctx = krw_ctx();
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"ready"] = @(ctx != NULL && ctx->ready != 0);
    out[@"slide"] = TCHex(ctx ? ctx->slide : 0);
    out[@"kernelBase"] = TCHex(ctx ? ctx->kernel_base : 0);
    out[@"kslide"] = TCHex(kslide());
    out[@"kbase"] = TCHex(kbase());
    out[@"loadCount"] = @(krw_load_count());
    out[@"mteEnabled"] = @(ds_hw_mte_enabled());
    out[@"mteCarrierOnly"] = @(ds_mte_carrier_only());
    out[@"mteDegraded"] = @(ds_mte_degraded_mode());
    out[@"terminusReady"] = @(ds_terminus_runtime_ready());
    out[@"carrierActive"] = @(ds_carrier_active());
    out[@"dsReady"] = @(ds_is_ready());
    return out;
}

- (JSContext *)jsContextLocked
{
    if (_jsContext) return _jsContext;
    JSContext *ctx = [[JSContext alloc] init];
    _jsContext = ctx;
    __weak TCConsole *weakSelf = self;
    __weak JSContext *weakCtx = ctx;

    ctx[@"log"] = ^(JSValue *message) { [weakSelf emitLog:[message toString] level:@"JS"]; };
    ctx[@"info"] = ^JSValue *{
        TCConsole *tc = weakSelf;
        UIDevice *device = UIDevice.currentDevice;
        return [JSValue valueWithObject:@{
            @"console": @"lara-console-11",
            @"bundleId": NSBundle.mainBundle.bundleIdentifier ?: @"",
            @"appVersion": [tc appVersion] ?: @"",
            @"deviceModel": device.model ?: @"",
            @"systemVersion": device.systemVersion ?: @"",
            @"host": tc.host ?: @"",
            @"port": @(tc.port),
        } inContext:weakCtx];
    };
    ctx[@"commands"] = ^JSValue *{
        return [JSValue valueWithObject:[weakSelf commandList] inContext:weakCtx];
    };
    ctx[@"deviceInfo"] = ^JSValue *{
        return [JSValue valueWithObject:@{
            @"machine": [NSString stringWithUTF8String:lara_profile_current_machine()],
            @"build": [NSString stringWithUTF8String:lara_profile_current_build()],
            @"kernelUUID": [NSString stringWithUTF8String:lara_profile_current_kernel_uuid()],
            @"profileMachine": [NSString stringWithUTF8String:lara_profile_selected_machine()],
            @"profileBuild": [NSString stringWithUTF8String:lara_profile_selected_build()],
            @"profileSource": [NSString stringWithUTF8String:lara_profile_selected_source()],
        } inContext:weakCtx];
    };
    ctx[@"status"] = ^JSValue *{
        return [JSValue valueWithObject:TCLaraStatus() inContext:weakCtx];
    };
    ctx[@"krwReady"] = ^BOOL {
        const krw_ctx_t *c = krw_ctx();
        return c != NULL && c->ready != 0;
    };
    ctx[@"krwStatus"] = ^JSValue *{
        return [JSValue valueWithObject:TCLaraStatus() inContext:weakCtx];
    };
    ctx[@"krwInit"] = ^JSValue *{
        int status = ds_run();
        NSMutableDictionary *out = [TCLaraStatus() mutableCopy];
        out[@"dsRun"] = @(status);
        return [JSValue valueWithObject:out inContext:weakCtx];
    };
    ctx[@"krwLoad"] = ^JSValue *{
        int status = krw_init();
        NSMutableDictionary *out = [TCLaraStatus() mutableCopy];
        out[@"krwInit"] = @(status);
        return [JSValue valueWithObject:out inContext:weakCtx];
    };
    ctx[@"krwFini"] = ^JSValue *{
        ds_fini();
        krw_fini();
        return [JSValue valueWithObject:TCLaraStatus() inContext:weakCtx];
    };
    ctx[@"kread64"] = ^JSValue *(JSValue *address) {
        uint64_t addr = TCU64FromJSValue(address, 0);
        uint64_t value = 0;
        if (addr == 0) return [JSValue valueWithObject:@{@"error": @"address required"} inContext:weakCtx];
        if (kread64(addr, &value) != 0) {
            return [JSValue valueWithObject:@{@"error": @"kread64 failed"} inContext:weakCtx];
        }
        return [JSValue valueWithObject:@{@"value": TCHex(value), @"decimal": @(value)} inContext:weakCtx];
    };
    ctx[@"kread"] = ^JSValue *(JSValue *address, JSValue *length) {
        uint64_t addr = TCU64FromJSValue(address, 0);
        uint64_t len = TCU64FromJSValue(length, 0);
        if (addr == 0) return [JSValue valueWithObject:@{@"error": @"address required"} inContext:weakCtx];
        if (len == 0 || len > 0x4000) return [JSValue valueWithObject:@{@"error": @"length must be 1..16384"} inContext:weakCtx];
        NSMutableData *buffer = [NSMutableData dataWithLength:(NSUInteger)len];
        if (kread_buf(addr, buffer.mutableBytes, buffer.length) != 0) {
            return [JSValue valueWithObject:@{@"error": @"kread_buf failed"} inContext:weakCtx];
        }
        const uint8_t *bytes = buffer.bytes;
        NSMutableString *hex = [NSMutableString stringWithCapacity:buffer.length * 2];
        for (NSUInteger i = 0; i < buffer.length; i++) [hex appendFormat:@"%02x", bytes[i]];
        return [JSValue valueWithObject:@{@"address": TCHex(addr), @"hex": hex} inContext:weakCtx];
    };
    ctx[@"kwrite64"] = ^JSValue *(JSValue *address, JSValue *value) {
        uint64_t addr = TCU64FromJSValue(address, 0);
        uint64_t val = TCU64FromJSValue(value, 0);
        if (addr == 0) return [JSValue valueWithObject:@{@"error": @"address required"} inContext:weakCtx];
        if (kwrite64(addr, val) != 0) {
            return [JSValue valueWithObject:@{@"error": @"kwrite64 failed"} inContext:weakCtx];
        }
        return [JSValue valueWithObject:@{@"address": TCHex(addr), @"value": TCHex(val)} inContext:weakCtx];
    };
    ctx[@"ksym"] = ^JSValue *(JSValue *name) {
        uint64_t addr = ksym([[name toString] UTF8String]);
        if (addr == 0) return [JSValue valueWithObject:@{@"error": @"symbol not found"} inContext:weakCtx];
        return [JSValue valueWithObject:@{@"address": TCHex(addr)} inContext:weakCtx];
    };
    ctx[@"isKptr"] = ^BOOL(JSValue *value) {
        return krw_is_kptr(TCU64FromJSValue(value, 0)) != 0;
    };
    ctx[@"selftest"] = ^JSValue *{
        int status = krw_selftest();
        return [JSValue valueWithObject:@{@"status": @(status)} inContext:weakCtx];
    };
    ctx[@"suspendCarrier"] = ^JSValue *{
        ds_suspend_carrier();
        return [JSValue valueWithObject:TCLaraStatus() inContext:weakCtx];
    };
    ctx[@"resumeCarrier"] = ^JSValue *{
        int status = ds_resume_carrier();
        NSMutableDictionary *out = [TCLaraStatus() mutableCopy];
        out[@"resume"] = @(status);
        return [JSValue valueWithObject:out inContext:weakCtx];
    };
    ctx[@"sleep"] = ^(double milliseconds) {
        [NSThread sleepForTimeInterval:MAX(0.0, milliseconds) / 1000.0];
    };
    ctx[@"registerCommand"] = ^(JSValue *name, JSValue *summary, JSValue *function) {
        [weakSelf registerJSCommand:[name toString]
                            summary:[summary isUndefined] ? @"" : [summary toString]
                           function:function];
    };
    ctx[@"callCommand"] = ^(JSValue *name, JSValue *argsValue, JSValue *callback) {
        id rawArgs = [argsValue isUndefined] ? nil : [argsValue toObject];
        NSDictionary *args = [rawArgs isKindOfClass:NSDictionary.class] ? rawArgs : nil;
        [weakSelf executeLocalCommand:[name toString] args:args completion:^(id result, NSError *error) {
            TCConsole *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            dispatch_async(strongSelf->_jsQueue, ^{
                JSContext *c = [strongSelf jsContextLocked];
                JSValue *resultValue = [JSValue valueWithObject:[strongSelf sanitizeJS:result ?: @{}] inContext:c];
                JSValue *errorValue = error ? [JSValue valueWithObject:error.localizedDescription inContext:c]
                                            : [JSValue valueWithNullInContext:c];
                [callback callWithArguments:@[resultValue, errorValue]];
            });
        }];
    };

    [ctx evaluateScript:kTCJSPrelude];
    return ctx;
}

- (void)registerJSCommand:(NSString *)name
                  summary:(NSString *)summary
                 function:(JSValue *)function
{
    if (name.length == 0 || function == nil) return;
    JSValue *captured = function;
    __weak TCConsole *weakSelf = self;
    [self registerCommand:name summary:summary handler:^(NSDictionary *args, TCConsoleReply reply) {
        TCConsole *strongSelf = weakSelf;
        if (strongSelf == nil) { reply(nil, TCErr(@"console gone")); return; }
        dispatch_async(strongSelf->_jsQueue, ^{
            JSContext *ctx = [strongSelf jsContextLocked];
            JSValue *arguments = [JSValue valueWithObject:(args ?: @{}) inContext:ctx];
            if ([[captured valueForProperty:@"length"] toInt32] >= 2) {
                JSValue *replyFn = [JSValue valueWithObject:^(JSValue *result, JSValue *errorText) {
                    if (![errorText isUndefined] && ![errorText isNull]) {
                        reply(nil, TCErr([errorText toString]));
                    } else {
                        reply([strongSelf sanitizeJS:result], nil);
                    }
                } inContext:ctx];
                [captured callWithArguments:@[arguments, replyFn]];
            } else {
                JSValue *result = [captured callWithArguments:@[arguments]];
                JSValue *exception = ctx.exception;
                if (exception) {
                    ctx.exception = nil;
                    reply(nil, TCErr([exception toString]));
                } else {
                    reply([strongSelf sanitizeJS:result], nil);
                }
            }
        });
    }];
}

- (void)evaluateJSScript:(NSString *)script completion:(TCConsoleReply)reply
{
    __weak TCConsole *weakSelf = self;
    dispatch_async(_jsQueue, ^{
        TCConsole *strongSelf = weakSelf;
        if (strongSelf == nil) { reply(nil, TCErr(@"console gone")); return; }
        JSContext *ctx = [strongSelf jsContextLocked];
        JSValue *value = [ctx evaluateScript:script];
        JSValue *exception = ctx.exception;
        if (exception) {
            ctx.exception = nil;
            reply(nil, TCErr([exception toString]));
            return;
        }
        reply([strongSelf sanitizeJS:value], nil);
    });
}

#pragma mark - Helpers

- (NSString *)deviceId
{
    static NSString *identifier;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        identifier = [[UIDevice currentDevice] identifierForVendor].UUIDString ?: @"unknown";
    });
    return identifier;
}

- (NSString *)appVersion
{
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    NSString *build = NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"];
    return [NSString stringWithFormat:@"%@ (%@)", version ?: @"?", build ?: @"?"];
}

- (NSString *)helpText
{
    NSMutableString *text = [NSMutableString stringWithString:@"commands:\n"];
    [_cmdLock lock];
    NSArray<NSString *> *names = [_order copy];
    NSDictionary<NSString *, NSString *> *summaries = [_summaries copy];
    [_cmdLock unlock];
    for (NSString *name in names) {
        [text appendFormat:@"  %-16@ %@\n", name, summaries[name] ?: @""];
    }
    return text;
}

#pragma mark - Built-in commands

- (void)registerBuiltinCommands
{
    if (_builtinsRegistered) return;
    _builtinsRegistered = YES;
    __weak TCConsole *weakSelf = self;

    [self registerCommand:@"help" summary:@"list commands"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        reply([weakSelf helpText], nil);
    }];

    [self registerCommand:@"ping" summary:@"health check"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        reply(@{@"pong": @YES, @"host": weakSelf.host ?: @"",
                @"port": @(weakSelf.port), @"connected": @(weakSelf.isRunning)}, nil);
    }];

    [self registerCommand:@"app.info" summary:@"bundle, device, console config"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        TCConsole *tc = weakSelf;
        UIDevice *device = UIDevice.currentDevice;
        reply(@{
            @"console": @"lara-console-11",
            @"bundleId": NSBundle.mainBundle.bundleIdentifier ?: @"",
            @"appVersion": [tc appVersion] ?: @"",
            @"deviceModel": device.model ?: @"",
            @"deviceName": device.name ?: @"",
            @"systemVersion": device.systemVersion ?: @"",
            @"host": tc.host ?: @"",
            @"port": @(tc.port),
            @"running": @(tc.isRunning),
        }, nil);
    }];

    [self registerCommand:@"device.info" summary:@"machine, build, kernel uuid, profile source"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        reply(@{
            @"machine": [NSString stringWithUTF8String:lara_profile_current_machine()],
            @"build": [NSString stringWithUTF8String:lara_profile_current_build()],
            @"kernelUUID": [NSString stringWithUTF8String:lara_profile_current_kernel_uuid()],
            @"profileMachine": [NSString stringWithUTF8String:lara_profile_selected_machine()],
            @"profileBuild": [NSString stringWithUTF8String:lara_profile_selected_build()],
            @"profileSource": [NSString stringWithUTF8String:lara_profile_selected_source()],
            @"pubkeyFpr": [NSString stringWithUTF8String:lara_profile_pubkey_fpr()],
        }, nil);
    }];

    [self registerCommand:@"app.log" summary:@"{message} emit a log line"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *message = args[@"message"];
        if (![message isKindOfClass:NSString.class]) message = @"";
        [weakSelf emitLog:message level:@"INFO"];
        reply(@{@"logged": @YES}, nil);
    }];

    [self registerCommand:@"state" summary:@"KRW / carrier / MTE / profile status"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        reply(TCLaraStatus(), nil);
    }];

    [self registerCommand:@"krw.init" summary:@"run ds_run (exploit + carrier)"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        int status = ds_run();
        NSMutableDictionary *out = [TCLaraStatus() mutableCopy];
        out[@"dsRun"] = @(status);
        reply(out, nil);
    }];

    [self registerCommand:@"krw.load" summary:@"run krw_init only"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        int status = krw_init();
        NSMutableDictionary *out = [TCLaraStatus() mutableCopy];
        out[@"krwInit"] = @(status);
        reply(out, nil);
    }];

    [self registerCommand:@"krw.fini" summary:@"ds_fini + krw_fini"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        ds_fini();
        krw_fini();
        reply(TCLaraStatus(), nil);
    }];

    [self registerCommand:@"krw.selftest" summary:@"run krw_selftest"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        int status = krw_selftest();
        reply(@{@"status": @(status)}, nil);
    }];

    [self registerCommand:@"krw.read" summary:@"{address,length} read kernel bytes"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        uint64_t address = TCParseU64(args[@"address"], 0);
        uint64_t length = TCParseU64(args[@"length"], 16);
        if (address == 0) { reply(nil, TCErr(@"address required")); return; }
        if (length == 0 || length > 4096) { reply(nil, TCErr(@"length must be 1..4096")); return; }
        NSMutableData *buffer = [NSMutableData dataWithLength:(NSUInteger)length];
        if (kread_buf(address, buffer.mutableBytes, buffer.length) != 0) {
            reply(nil, TCErr(@"kread_buf failed")); return;
        }
        const uint8_t *bytes = buffer.bytes;
        NSMutableString *hex = [NSMutableString stringWithCapacity:buffer.length * 2];
        for (NSUInteger i = 0; i < buffer.length; i++) [hex appendFormat:@"%02x", bytes[i]];
        reply(@{@"address": TCHex(address), @"length": @(length), @"hex": hex}, nil);
    }];

    [self registerCommand:@"krw.read64" summary:@"{address} read one u64"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        uint64_t address = TCParseU64(args[@"address"], 0);
        if (address == 0) { reply(nil, TCErr(@"address required")); return; }
        uint64_t value = 0;
        if (kread64(address, &value) != 0) { reply(nil, TCErr(@"kread64 failed")); return; }
        reply(@{@"address": TCHex(address), @"value": TCHex(value), @"decimal": @(value)}, nil);
    }];

    [self registerCommand:@"krw.write64" summary:@"{address,value} write one u64"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        uint64_t address = TCParseU64(args[@"address"], 0);
        uint64_t value = TCParseU64(args[@"value"], 0);
        if (address == 0) { reply(nil, TCErr(@"address required")); return; }
        if (kwrite64(address, value) != 0) { reply(nil, TCErr(@"kwrite64 failed")); return; }
        reply(@{@"address": TCHex(address), @"value": TCHex(value)}, nil);
    }];

    [self registerCommand:@"krw.sym" summary:@"{name} resolve a kernel symbol"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *name = args[@"name"];
        if (![name isKindOfClass:NSString.class] || name.length == 0) {
            reply(nil, TCErr(@"name required")); return;
        }
        uint64_t address = ksym(name.UTF8String);
        if (address == 0) { reply(nil, TCErr([NSString stringWithFormat:@"no symbol %@", name])); return; }
        reply(@{@"name": name, @"address": TCHex(address)}, nil);
    }];

    [self registerCommand:@"carrier.suspend" summary:@"suspend the socket carrier"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        ds_suspend_carrier();
        reply(TCLaraStatus(), nil);
    }];

    [self registerCommand:@"carrier.resume" summary:@"resume the socket carrier"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        int status = ds_resume_carrier();
        NSMutableDictionary *out = [TCLaraStatus() mutableCopy];
        out[@"resume"] = @(status);
        reply(out, nil);
    }];

    [self registerCommand:@"krw.ctx" summary:@"dump the KRW context (proc/task/map/pmap)"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        const krw_ctx_t *c = krw_ctx();
        if (c == NULL) { reply(nil, TCErr(@"no KRW context")); return; }
        reply(@{
            @"ready": @(c->ready),
            @"slide": TCHex(c->slide),
            @"kernelBase": TCHex(c->kernel_base),
            @"task": TCHex(c->task),
            @"proc": TCHex(c->proc),
            @"procRO": TCHex(c->proc_ro),
            @"ucred": TCHex(c->ucred),
            @"vmMap": TCHex(c->vm_map),
            @"pmap": TCHex(c->pmap),
            @"kernelPmap": TCHex(c->kernel_pmap),
            @"kp_tte": TCHex(c->kp_tte),
            @"kp_ttep": TCHex(c->kp_ttep),
            @"kp_delta": TCHex(c->kp_delta),
            @"pa_proc_ro": TCHex(c->pa_proc_ro),
            @"pa_ucred": TCHex(c->pa_ucred),
            @"aneMax": @(c->ane_max),
            @"capMode": @(c->cap_mode),
        }, nil);
    }];

    [self registerCommand:@"log.tail" summary:@"{lines} recent captured log lines"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        uint64_t count = TCParseU64(args[@"lines"], 40);
        [weakSelf ringSnapshot:(NSUInteger)count completion:reply];
    }];

    [self registerCommand:@"log.clear" summary:@"clear captured log buffer"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        [weakSelf clearRing];
        reply(@{@"cleared": @YES}, nil);
    }];

    [self registerCommand:@"diag.read" summary:@"read the on-disk diagnostic logs"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *documents = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        for (NSString *file in @[@"lara.log", @"TCConsole.log", @"DemoDiagnostics.log"]) {
            NSString *path = [documents stringByAppendingPathComponent:file];
            NSString *contents = [NSString stringWithContentsOfFile:path
                                                          encoding:NSUTF8StringEncoding error:nil];
            out[file] = contents ?: @"";
        }
        reply(out, nil);
    }];

    [self registerCommand:@"file.read" summary:@"{path} read a file inside the app container"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *rel = args[@"path"];
        if (![rel isKindOfClass:NSString.class] || rel.length == 0) {
            reply(nil, TCErr(@"path required")); return;
        }
        if ([rel hasPrefix:@"/"]) { reply(nil, TCErr(@"path must be relative")); return; }
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:rel];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data == nil) { reply(nil, TCErr([NSString stringWithFormat:@"cannot read %@", rel])); return; }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        reply(@{@"path": rel, @"size": @(data.length), @"text": text ?: @"",
                @"base64": text ? @"" : [data base64EncodedStringWithOptions:0]}, nil);
    }];

    [self registerCommand:@"file.list" summary:@"{path} list a directory inside the app container"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *rel = args[@"path"];
        if (![rel isKindOfClass:NSString.class]) rel = @"";
        if ([rel hasPrefix:@"/"]) { reply(nil, TCErr(@"path must be relative")); return; }
        NSString *path = rel.length ? [NSHomeDirectory() stringByAppendingPathComponent:rel]
                                    : NSHomeDirectory();
        NSArray<NSString *> *entries = [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:path error:nil];
        reply(@{@"path": rel, @"entries": entries ?: @[]}, nil);
    }];

    [self registerCommand:@"js.eval" summary:@"{script} evaluate JavaScript live (no reinstall)"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *script = args[@"script"];
        if (![script isKindOfClass:NSString.class]) script = args[@"code"];
        if (![script isKindOfClass:NSString.class] || script.length == 0) {
            reply(nil, TCErr(@"script required")); return;
        }
        [weakSelf evaluateJSScript:script completion:reply];
    }];

    [self registerCommand:@"js.define" summary:@"{name,summary,script} register a JS-backed command live"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSString *name = args[@"name"];
        NSString *script = args[@"script"];
        if (![script isKindOfClass:NSString.class]) script = args[@"body"];
        NSString *text = args[@"summary"];
        if (![text isKindOfClass:NSString.class]) text = @"";
        if (![name isKindOfClass:NSString.class] || name.length == 0 ||
            ![script isKindOfClass:NSString.class] || script.length == 0) {
            reply(nil, TCErr(@"name and script required")); return;
        }
        TCConsole *strongSelf = weakSelf;
        if (strongSelf == nil) { reply(nil, TCErr(@"console gone")); return; }
        dispatch_async(strongSelf->_jsQueue, ^{
            JSContext *ctx = [strongSelf jsContextLocked];
            JSValue *function = [ctx evaluateScript:[NSString stringWithFormat:@"(%@)", script]];
            JSValue *exception = ctx.exception;
            if (exception) {
                ctx.exception = nil;
                reply(nil, TCErr([exception toString]));
                return;
            }
            if (![function isObject]) {
                reply(nil, TCErr(@"script did not evaluate to a function"));
                return;
            }
            [strongSelf registerJSCommand:name summary:text function:function];
            [strongSelf emitLog:[NSString stringWithFormat:@"defined command %@", name] level:@"JS"];
            reply(@{@"registered": name}, nil);
        });
    }];

    // --- PAC / RemoteCall diagnostics -------------------------------------

    [self registerCommand:@"pac.diag" summary:@"loaded slice + PAC test + RemoteCall runtime"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        const struct mach_header_64 *header =
            (const struct mach_header_64 *)_dyld_get_image_header(0);
        uint64_t in = UINT64_C(0x401);
        uint64_t signedValue = TCPACIA(in, UINT64_C(0x7481000000000000));
        BOOL pacOk = ((signedValue & UINT64_C(0x7fffffffff)) == in) && signedValue != in;
        reply(@{
            @"cpuType": @(header ? header->cputype : 0),
            @"cpuSubtype": @(header ? (header->cpusubtype & 0xff) : 0),
            @"subtypeIsArm64e": @(((header ? header->cpusubtype : 0) & 0xff) == 2),
            @"paciaIn": TCHex(in),
            @"paciaOut": TCHex(signedValue),
            @"pacOk": @(pacOk),
            @"isLiveContainerRuntime": @([RemoteCall isLiveContainerRuntime]),
            @"isLiveProcessRuntime": @([RemoteCall isLiveProcessRuntime]),
            @"lastInitError": [RemoteCall lastInitError] ?: @"",
        }, nil);
    }];

    [self registerCommand:@"rc.status" summary:@"RemoteCall session state"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        TCConsole *strongSelf = weakSelf;
        if (strongSelf == nil) { reply(nil, TCErr(@"console gone")); return; }
        RemoteCall *rc = strongSelf->_rcSession;
        reply(@{
            @"session": @(rc != nil),
            @"pid": @(rc ? rc.pid : -1),
            @"isBroken": @(rc ? rc.isBroken : YES),
            @"isTargetAlive": @(rc ? rc.isTargetAlive : NO),
            @"processName": rc.processName ?: @"",
            @"taskAddr": rc ? TCHex(rc.taskAddr) : @"0x0",
            @"lastError": rc.lastError ?: @"",
            @"lastInitError": [RemoteCall lastInitError] ?: @"",
        }, nil);
    }];

    [self registerCommand:@"rc.init" summary:@"{process} initialize RemoteCall and report"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        TCConsole *strongSelf = weakSelf;
        if (strongSelf == nil) { reply(nil, TCErr(@"console gone")); return; }
        NSString *process = args[@"process"];
        if (![process isKindOfClass:NSString.class] || process.length == 0) process = @"SpringBoard";
        [strongSelf emitLog:[NSString stringWithFormat:@"rc.init %@", process] level:@"RC"];
        RemoteCall *rc = [[RemoteCall alloc] initWithProcess:process useMigFilterBypass:NO];
        strongSelf->_rcSession = rc;
        NSDictionary *out = @{
            @"process": process,
            @"pid": @(rc ? rc.pid : -1),
            @"isBroken": @(rc ? rc.isBroken : YES),
            @"isTargetAlive": @(rc ? rc.isTargetAlive : NO),
            @"processName": rc.processName ?: @"",
            @"taskAddr": rc ? TCHex(rc.taskAddr) : @"0x0",
            @"lastError": rc.lastError ?: @"",
            @"lastInitError": [RemoteCall lastInitError] ?: @"",
        };
        [strongSelf emitLog:[NSString stringWithFormat:@"rc.init result %@", out] level:@"RC"];
        reply(out, nil);
    }];

    [self registerCommand:@"rc.call" summary:@"{name} call a symbol inside the remote process"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        TCConsole *strongSelf = weakSelf;
        if (strongSelf == nil) { reply(nil, TCErr(@"console gone")); return; }
        RemoteCall *rc = strongSelf->_rcSession;
        if (rc == nil) { reply(nil, TCErr(@"no RemoteCall session; run rc.init first")); return; }
        NSString *name = args[@"name"];
        if (![name isKindOfClass:NSString.class] || name.length == 0) name = @"getpid";
        void *symbol = dlsym(RTLD_DEFAULT, name.UTF8String);
        if (symbol == NULL) {
            reply(nil, TCErr([NSString stringWithFormat:@"no symbol %@", name]));
            return;
        }
        char cName[128];
        snprintf(cName, sizeof(cName), "%s", name.UTF8String);
        uint64_t value = 0;
        if ([rc respondsToSelector:
                @selector(doRemoteCallStableWithTimeout:functionName:functionPointer:args:argCount:)]) {
            value = [rc doRemoteCallStableWithTimeout:100
                                         functionName:cName
                                      functionPointer:symbol
                                                 args:NULL
                                             argCount:0];
        }
        reply(@{@"name": name, @"value": @(value), @"lastError": rc.lastError ?: @""}, nil);
    }];

    [self registerCommand:@"rc.destroy" summary:@"destroy the RemoteCall session"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        TCConsole *strongSelf = weakSelf;
        RemoteCall *rc = strongSelf ? strongSelf->_rcSession : nil;
        int status = rc ? [rc destroyRemoteCall] : 0;
        if (strongSelf) strongSelf->_rcSession = nil;
        reply(@{@"status": @(status)}, nil);
    }];

    [self registerCommand:@"lifecycle.set" summary:@"{phase:0|1|2,force?} drive the app lifecycle handlers (0=inactive 1=background 2=active)"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        int32_t phase = (int32_t)[args[@"phase"] intValue];
        int32_t force = (int32_t)[args[@"force"] intValue];
        int32_t status = lara_console_lifecycle_set(phase, force);
        reply(@{@"phase": @(phase), @"force": @(force), @"scheduled": @(status == 0)}, nil);
    }];

    [self registerCommand:@"rc.uiinit" summary:@"reinitialize RemoteCall through the app lifecycle recovery path"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        int32_t status = lara_console_rc_reinit();
        reply(@{@"scheduled": @(status == 0)}, nil);
    }];

    [self registerCommand:@"main.ping" summary:@"probe whether the main queue is draining"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        NSLock *lock = [NSLock new];
        __block BOOL replied = NO;
        void (^once)(NSDictionary *) = ^(NSDictionary *payload) {
            [lock lock];
            BOOL go = !replied;
            if (go) replied = YES;
            [lock unlock];
            if (go) reply(payload, nil);
        };
        int64_t startMs = TCMonotonicMs();
        dispatch_async(dispatch_get_main_queue(), ^{
            once(@{@"pong": @YES, @"latency_ms": @(TCMonotonicMs() - startMs)});
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            once(@{@"pong": @NO, @"note": @"main queue unresponsive",
                   @"sample": TCSampleMainThread()});
        });
    }];

    [self registerCommand:@"thread.main" summary:@"sample the app main thread (pc/lr/sp/fp)"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        reply(TCSampleMainThread(), nil);
    }];

    [self registerCommand:@"watchdog.log" summary:@"recent main-thread stall reports"
                  handler:^(NSDictionary *args, TCConsoleReply reply) {
        reply(@{@"entries": TCWatchdogEntries()}, nil);
    }];
}

- (void)ringSnapshot:(NSUInteger)count completion:(TCConsoleReply)reply
{
    [_ringLock lock];
    NSArray<NSString *> *all = [_ring copy];
    [_ringLock unlock];
    if (count == 0 || count > all.count) count = all.count;
    NSArray<NSString *> *tail = count ? [all subarrayWithRange:NSMakeRange(all.count - count, count)] : @[];
    reply(@{@"lines": tail}, nil);
}

- (void)clearRing
{
    [_ringLock lock];
    [_ring removeAllObjects];
    [_ringLock unlock];
}

@end
