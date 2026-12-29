#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Connection state surfaced to the in-app console UI.
typedef NS_ENUM(NSInteger, TCConsoleStatus) {
    TCConsoleStatusDisconnected = 0,
    TCConsoleStatusConnecting = 1,
    TCConsoleStatusConnected = 2,
    TCConsoleStatusError = 3,
};

/// One command reply. Exactly one of `result` / `error` is set.
typedef void (^TCConsoleReply)(id _Nullable result, NSError * _Nullable error);

/// A command handler. May run off the main thread and may reply
/// asynchronously.
typedef void (^TCConsoleHandler)(NSDictionary * _Nullable args,
                                 TCConsoleReply reply);

/// Embedded developer console: a command registry plus an outbound TCP
/// client that streams logs and executes registered commands on request,
/// and a live JavaScript layer (js.eval / js.define) so behaviour can be
/// changed over the wire without reinstalling.
@interface TCConsole : NSObject

@property (class, readonly) TCConsole *shared;

@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, copy) NSString *authToken;
@property (nonatomic, assign, getter=isEnabled) BOOL enabled;

/// Called on the main queue for every captured log line.
@property (nonatomic, copy, nullable) void (^onLog)(NSString *line);

/// Called on the main queue whenever the connection state changes.
@property (nonatomic, copy, nullable) void (^onStatus)(TCConsoleStatus status,
                                                       NSString *detail);

- (void)start;
- (void)stop;

@property (nonatomic, readonly, getter=isRunning) BOOL running;

- (void)registerCommand:(NSString *)name
                summary:(NSString *)summary
                handler:(TCConsoleHandler)handler;

- (NSArray<NSString *> *)commandList;

- (void)executeLocalCommand:(NSString *)name
                       args:(nullable NSDictionary *)args
                 completion:(TCConsoleReply)completion;

- (void)emitLog:(NSString *)message level:(NSString *)level;

@end

NS_ASSUME_NONNULL_END
