/* T3 Code Native macOS Desktop Shell (scriptc core.host.lib.a + Cocoa + WKWebView).
 *
 * Replaces Electron with a lightweight native macOS binary while supervising the
 * untouched real T3 Code server (`apps/server/dist/bin.mjs --bootstrap-fd 0`) and
 * rendering the real `apps/web` UI inside WKWebView with native child WKWebView
 * browser previews and native macOS menus/dialogs. */

#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <WebKit/WebKit.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

#import "core_abi.h"

static void on_core_panic(void *ctx, const uint8_t *msg, size_t len, uint64_t addr) {
  (void)ctx;
  (void)addr;
  fprintf(stderr, "[t3code desktop core panic] %.*s\n", (int)len, (const char *)msg);
  exit(1);
}

static NSString *copyCoreString(const uint8_t *ptr, size_t len) {
  NSString *str = [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
  core_reset_results();
  return str ?: @"";
}

static NSString *generateHexToken(size_t numBytes) {
  uint8_t buf[64];
  size_t count = numBytes > sizeof(buf) ? sizeof(buf) : numBytes;
  if (SecRandomCopyBytes(kSecRandomDefault, count, buf) != errSecSuccess) {
    arc4random_buf(buf, count);
  }
  NSMutableString *hex = [NSMutableString stringWithCapacity:count * 2];
  for (size_t i = 0; i < count; i++) {
    [hex appendFormat:@"%02x", buf[i]];
  }
  return hex;
}

static uint16_t pickFreeLoopbackPort(void) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 3773;
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  uint16_t port = 3773;
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
    socklen_t len = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &len) == 0) {
      port = ntohs(addr.sin_port);
    }
  }
  close(fd);
  return port;
}

static NSString *resolveT3HomeDir(void) {
  const char *envHome = getenv("T3CODE_HOME");
  NSString *dir = nil;
  if (envHome && envHome[0]) {
    dir = [[NSString stringWithUTF8String:envHome] stringByExpandingTildeInPath];
  } else {
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = dirs.firstObject ?: NSTemporaryDirectory();
    dir = [base stringByAppendingPathComponent:@"T3Code-Native"];
  }
  [[NSFileManager defaultManager] createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return dir;
}

static NSDictionary *loadRuntimeHints(void) {
  NSString *resPath = [[NSBundle mainBundle] resourcePath];
  if (resPath.length == 0) return @{};
  NSString *hintsPath = [resPath stringByAppendingPathComponent:@"runtime-paths.json"];
  NSData *data = [NSData dataWithContentsOfFile:hintsPath];
  if (!data) return @{};
  id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : @{};
}

static NSString *resolveNodeBinary(NSDictionary *hints) {
  NSFileManager *fm = [NSFileManager defaultManager];
  const char *envNode = getenv("T3CODE_NODE_BIN");
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  if (envNode && envNode[0]) [candidates addObject:[NSString stringWithUTF8String:envNode]];
  NSString *hintNode = hints[@"nodePath"];
  if ([hintNode isKindOfClass:[NSString class]] && hintNode.length > 0) {
    [candidates addObject:hintNode];
  }
  NSString *home = NSHomeDirectory();
  [candidates addObject:[home stringByAppendingPathComponent:@".local/share/vite-plus/bin/node"]];
  [candidates addObject:@"/opt/homebrew/bin/node"];
  [candidates addObject:@"/usr/local/bin/node"];
  [candidates addObject:@"/usr/bin/node"];

  for (NSString *c in candidates) {
    if (c.length > 0 && [fm isExecutableFileAtPath:c]) return c;
  }
  return @"/usr/bin/env";
}

static NSString *resolveServerEntry(NSDictionary *hints) {
  NSFileManager *fm = [NSFileManager defaultManager];
  const char *envEntry = getenv("T3CODE_SERVER_ENTRY");
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  if (envEntry && envEntry[0]) [candidates addObject:[NSString stringWithUTF8String:envEntry]];
  NSString *resPath = [[NSBundle mainBundle] resourcePath];
  if (resPath.length > 0) {
    [candidates addObject:[resPath stringByAppendingPathComponent:@"server/bin.mjs"]];
  }
  NSString *hintEntry = hints[@"serverEntry"];
  if ([hintEntry isKindOfClass:[NSString class]] && hintEntry.length > 0) {
    [candidates addObject:hintEntry];
  }
  NSString *execDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"../../../../server/dist/bin.mjs"]
                            stringByStandardizingPath]];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"../../server/dist/bin.mjs"]
                            stringByStandardizingPath]];

  for (NSString *c in candidates) {
    if (c.length > 0 && [fm fileExistsAtPath:c]) return c;
  }
  return @"";
}

static NSString *augmentedPathForChild(NSString *nodeBin) {
  NSString *existing = [NSProcessInfo processInfo].environment[@"PATH"] ?: @"/usr/bin:/bin:/usr/sbin:/sbin";
  NSString *home = NSHomeDirectory();
  NSMutableArray<NSString *> *parts = [NSMutableArray array];
  if (nodeBin.length > 0 && ![nodeBin isEqualToString:@"/usr/bin/env"]) {
    [parts addObject:[nodeBin stringByDeletingLastPathComponent]];
  }
  [parts addObject:[home stringByAppendingPathComponent:@".local/share/vite-plus/bin"]];
  [parts addObject:[home stringByAppendingPathComponent:@".local/bin"]];
  [parts addObject:[home stringByAppendingPathComponent:@".cargo/bin"]];
  [parts addObject:@"/opt/homebrew/bin"];
  [parts addObject:@"/usr/local/bin"];
  [parts addObject:@"/Applications/Tailscale.app/Contents/MacOS"];
  [parts addObject:existing];
  return [parts componentsJoinedByString:@":"];
}

static BOOL isTailscaleIpv4String(NSString *ip) {
  unsigned int a = 0, b = 0, c = 0, d = 0;
  if (sscanf(ip.UTF8String, "%u.%u.%u.%u", &a, &b, &c, &d) != 4) return NO;
  return (a == 100 && b >= 64 && b <= 127);
}

static BOOL isUsableLanIpv4String(NSString *ip) {
  if (ip.length == 0) return NO;
  if ([ip hasPrefix:@"127."] || [ip hasPrefix:@"169.254."]) return NO;
  if (isTailscaleIpv4String(ip)) return NO;
  return YES;
}

static BOOL isDeprioritizedInterfaceName(NSString *name) {
  static NSArray<NSString *> *prefixes = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    prefixes = @[
      @"bridge", @"utun", @"ipsec", @"ppp", @"tun", @"tap", @"wg",
      @"docker", @"veth", @"virbr", @"vmnet", @"vboxnet", @"awdl",
      @"llw", @"anpi", @"ap", @"br-"
    ];
  });
  for (NSString *p in prefixes) {
    if ([name hasPrefix:p]) return YES;
  }
  return NO;
}

static NSDictionary *scanNetworkInterfaces(void) {
  struct ifaddrs *ifaddr = NULL;
  if (getifaddrs(&ifaddr) != 0 || ifaddr == NULL) {
    return @{ @"lanHost": [NSNull null], @"tailscaleIps": @[], @"hasTailscaleV6": @NO };
  }
  NSString *preferredLan = nil;
  NSString *fallbackLan = nil;
  NSMutableArray<NSString *> *tailscaleIps = [NSMutableArray array];
  NSMutableSet<NSString *> *seenTsIps = [NSMutableSet set];
  BOOL hasTailscaleV6 = NO;

  for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
    if (ifa->ifa_addr == NULL) continue;
    if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
    NSString *name = [NSString stringWithUTF8String:ifa->ifa_name ?: ""];
    int family = ifa->ifa_addr->sa_family;
    if (family == AF_INET) {
      char hostBuf[INET_ADDRSTRLEN];
      struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
      if (inet_ntop(AF_INET, &sin->sin_addr, hostBuf, sizeof(hostBuf)) != NULL) {
        NSString *ip = [NSString stringWithUTF8String:hostBuf];
        if (isTailscaleIpv4String(ip)) {
          if (![seenTsIps containsObject:ip]) {
            [seenTsIps addObject:ip];
            [tailscaleIps addObject:ip];
          }
        } else if (isUsableLanIpv4String(ip)) {
          if (!isDeprioritizedInterfaceName(name)) {
            if (!preferredLan) preferredLan = ip;
          } else if (!fallbackLan) {
            fallbackLan = ip;
          }
        }
      }
    } else if (family == AF_INET6) {
      char hostBuf[INET6_ADDRSTRLEN];
      struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)ifa->ifa_addr;
      if (inet_ntop(AF_INET6, &sin6->sin6_addr, hostBuf, sizeof(hostBuf)) != NULL) {
        NSString *ip6 = [[NSString stringWithUTF8String:hostBuf] lowercaseString];
        if ([ip6 hasPrefix:@"fd7a:115c:a1e0:"]) {
          hasTailscaleV6 = YES;
        }
      }
    }
  }
  freeifaddrs(ifaddr);

  NSString *lanHost = preferredLan ?: fallbackLan;
  return @{
    @"lanHost": lanHost ?: [NSNull null],
    @"tailscaleIps": tailscaleIps,
    @"hasTailscaleV6": @(hasTailscaleV6),
  };
}

static NSString *resolveTailscaleBinary(void) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSArray<NSString *> *candidates = @[
    @"/opt/homebrew/bin/tailscale",
    @"/usr/local/bin/tailscale",
    @"/Applications/Tailscale.app/Contents/MacOS/Tailscale",
  ];
  for (NSString *c in candidates) {
    if ([fm isExecutableFileAtPath:c]) return c;
  }
  return nil;
}

static NSDictionary *readTailscaleStatusDict(void) {
  NSString *bin = resolveTailscaleBinary();
  if (bin.length == 0) return nil;
  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:bin];
  task.arguments = @[ @"status", @"--json" ];
  NSPipe *outPipe = [NSPipe pipe];
  NSPipe *errPipe = [NSPipe pipe];
  task.standardOutput = outPipe;
  task.standardError = errPipe;

  NSError *err = nil;
  if (![task launchAndReturnError:&err]) return nil;

  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  __block NSData *stdoutData = nil;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    stdoutData = [outPipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    dispatch_semaphore_signal(done);
  });
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3500 * NSEC_PER_MSEC))) != 0) {
    if (task.isRunning) [task terminate];
    return nil;
  }
  if (task.terminationStatus != 0 || stdoutData.length == 0) return nil;
  id parsed = [NSJSONSerialization JSONObjectWithData:stdoutData options:0 error:nil];
  if (![parsed isKindOfClass:[NSDictionary class]]) return nil;
  NSDictionary *root = (NSDictionary *)parsed;
  NSString *backendState = [root[@"BackendState"] isKindOfClass:[NSString class]] ? root[@"BackendState"] : @"";
  if ([backendState isEqualToString:@"Stopped"] || [backendState isEqualToString:@"NeedsLogin"]) {
    return nil;
  }
  NSDictionary *selfNode = [root[@"Self"] isKindOfClass:[NSDictionary class]] ? root[@"Self"] : nil;
  NSString *dnsName = [selfNode[@"DNSName"] isKindOfClass:[NSString class]] ? selfNode[@"DNSName"] : @"";
  while ([dnsName hasSuffix:@"."]) {
    dnsName = [dnsName substringToIndex:dnsName.length - 1];
  }
  NSMutableArray<NSString *> *ipv4s = [NSMutableArray array];
  NSArray *rawIps = [selfNode[@"TailscaleIPs"] isKindOfClass:[NSArray class]]
      ? selfNode[@"TailscaleIPs"]
      : ([root[@"TailscaleIPs"] isKindOfClass:[NSArray class]] ? root[@"TailscaleIPs"] : @[]);
  for (id item in rawIps) {
    if ([item isKindOfClass:[NSString class]] && isTailscaleIpv4String((NSString *)item)) {
      [ipv4s addObject:(NSString *)item];
    }
  }
  return @{
    @"running": @YES,
    @"magicDnsName": dnsName.length > 0 ? dnsName : [NSNull null],
    @"tailnetIpv4Addresses": ipv4s,
  };
}

static NSString *readLocalEnvironmentId(uint16_t port) {
  if (port == 0) return nil;
  NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/.well-known/t3/environment", port]];
  if (!url) return nil;
  NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:2.0];
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block NSData *respData = nil;
  __block NSInteger status = 0;
  [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    (void)error;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
      status = ((NSHTTPURLResponse *)response).statusCode;
    }
    respData = data;
    dispatch_semaphore_signal(sem);
  }] resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2500 * NSEC_PER_MSEC)));
  if (status != 200 || respData.length == 0) return nil;
  id json = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
  if ([json isKindOfClass:[NSDictionary class]] && [json[@"environmentId"] isKindOfClass:[NSString class]]) {
    return json[@"environmentId"];
  }
  return nil;
}

static BOOL probeTailscaleHttpsEndpoint(NSString *httpsBaseUrl, NSString *expectedEnvId) {
  if (httpsBaseUrl.length == 0) return NO;
  NSURL *url = [NSURL URLWithString:[httpsBaseUrl stringByAppendingString:@"/.well-known/t3/environment"]];
  if (!url) return NO;
  NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:2.5];
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block NSData *respData = nil;
  __block NSInteger status = 0;
  [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    (void)error;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
      status = ((NSHTTPURLResponse *)response).statusCode;
    }
    respData = data;
    dispatch_semaphore_signal(sem);
  }] resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3000 * NSEC_PER_MSEC)));
  if (status != 200 || respData.length == 0) return NO;
  id json = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
  if (![json isKindOfClass:[NSDictionary class]]) return NO;
  NSString *envId = [json[@"environmentId"] isKindOfClass:[NSString class]] ? json[@"environmentId"] : nil;
  if (expectedEnvId.length > 0) {
    return [envId isEqualToString:expectedEnvId];
  }
  return envId.length > 0;
}

static NSString *loadPreviewGuestScript(NSDictionary *hints) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  NSString *resPath = [[NSBundle mainBundle] resourcePath];
  if (resPath.length > 0) {
    [candidates addObject:[resPath stringByAppendingPathComponent:@"preview-guest.js"]];
  }
  NSString *repoRoot = hints[@"repoRoot"];
  if ([repoRoot isKindOfClass:[NSString class]] && repoRoot.length > 0) {
    [candidates addObject:[repoRoot stringByAppendingPathComponent:@"apps/desktop/dist/preview-guest.js"]];
  }
  NSString *execDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"preview-guest.js"] stringByStandardizingPath]];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"../../../preview-guest.js"] stringByStandardizingPath]];

  for (NSString *c in candidates) {
    if (c.length > 0 && [fm fileExistsAtPath:c]) {
      NSString *src = [NSString stringWithContentsOfFile:c encoding:NSUTF8StringEncoding error:nil];
      if (src.length > 0) return src;
    }
  }
  return nil;
}

static NSData *pngDataFlattenedOntoWhite(NSImage *image, NSUInteger *outW, NSUInteger *outH) {
  if (!image) return nil;
  CGImageRef cgImg = [image CGImageForProposedRect:NULL context:nil hints:nil];
  if (!cgImg) return nil;
  size_t w = CGImageGetWidth(cgImg);
  size_t h = CGImageGetHeight(cgImg);
  if (w == 0 || h == 0) return nil;

  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(
      NULL, w, h, 8, w * 4, cs,
      kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(cs);
  if (!ctx) return nil;

  CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
  CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h));
  CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cgImg);
  CGImageRef flat = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  if (!flat) return nil;

  NSMutableData *png = [NSMutableData data];
  CGImageDestinationRef dest =
      CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, CFSTR("public.png"), 1, NULL);
  BOOL ok = NO;
  if (dest) {
    CGImageDestinationAddImage(dest, flat, NULL);
    ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
  }
  CGImageRelease(flat);
  if (!ok || png.length == 0) return nil;
  if (outW) *outW = (NSUInteger)w;
  if (outH) *outH = (NSUInteger)h;
  return png;
}

/* ── Child WKWebView Container Record ───────────────────────────────────── */

@interface ChildWebViewRecord : NSObject
@property (strong) NSView *container;
@property (strong) WKWebView *webView;
@property (assign) BOOL audioMuted;
/** Preserved across eviction/re-materialization so a parked (webView == nil) tab reopens as-is. */
@property (copy) NSString *parkedURL;
@property (copy) NSString *colorScheme;
@property (assign) double zoomFactor;
@property (assign) CFAbsoluteTime lastActiveAt;
@end

@implementation ChildWebViewRecord
@end

/* ── Native Context Menu Handler ────────────────────────────────────────── */

@interface T3ContextMenuHandler : NSObject
@property (copy) NSString *selectedId;
- (void)handleContextMenuItem:(NSMenuItem *)sender;
@end

@implementation T3ContextMenuHandler
- (void)handleContextMenuItem:(NSMenuItem *)sender {
  if ([sender.representedObject isKindOfClass:[NSString class]]) {
    self.selectedId = (NSString *)sender.representedObject;
  }
}
@end

/* ── Custom Frontend Picker Browse Helper ───────────────────────────────── */

@interface T3CustomFrontendBrowseHelper : NSObject
@property (weak) NSTextField *sourceField;
- (void)browseFolder:(id)sender;
@end

@implementation T3CustomFrontendBrowseHelper
- (void)browseFolder:(id)sender {
  (void)sender;
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.canChooseFiles = NO;
  panel.canChooseDirectories = YES;
  panel.allowsMultipleSelection = NO;
  panel.prompt = @"Choose";
  panel.message = @"Choose a built frontend folder containing index.html";
  if ([panel runModal] == NSModalResponseOK && panel.URL.path.length > 0) {
    self.sourceField.stringValue = panel.URL.path;
  }
}
@end

/* ── Custom Frontend WKURLSchemeHandler (t3code://app) ──────────────────── */

static NSString *mimeTypeForExtension(NSString *ext) {
  NSString *lower = [ext lowercaseString];
  static NSDictionary<NSString *, NSString *> *map = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    map = @{
      @"html": @"text/html; charset=utf-8",
      @"htm": @"text/html; charset=utf-8",
      @"js": @"application/javascript; charset=utf-8",
      @"mjs": @"application/javascript; charset=utf-8",
      @"cjs": @"application/javascript; charset=utf-8",
      @"css": @"text/css; charset=utf-8",
      @"json": @"application/json; charset=utf-8",
      @"map": @"application/json; charset=utf-8",
      @"svg": @"image/svg+xml",
      @"png": @"image/png",
      @"jpg": @"image/jpeg",
      @"jpeg": @"image/jpeg",
      @"gif": @"image/gif",
      @"webp": @"image/webp",
      @"ico": @"image/x-icon",
      @"woff": @"font/woff",
      @"woff2": @"font/woff2",
      @"ttf": @"font/ttf",
      @"otf": @"font/otf",
      @"wasm": @"application/wasm",
      @"txt": @"text/plain; charset=utf-8",
      @"xml": @"application/xml; charset=utf-8",
      @"pdf": @"application/pdf",
      @"mp3": @"audio/mpeg",
      @"wav": @"audio/wav",
      @"ogg": @"audio/ogg",
      @"mp4": @"video/mp4",
      @"webm": @"video/webm",
    };
  });
  return map[lower] ?: @"application/octet-stream";
}

@interface T3CustomFrontendSchemeHandler : NSObject <WKURLSchemeHandler>
@property (copy) NSString *rootDirectory;
@end

@implementation T3CustomFrontendSchemeHandler

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
  (void)webView;
  NSURL *reqUrl = urlSchemeTask.request.URL;
  NSString *rootDir = [self.rootDirectory stringByStandardizingPath];
  if (rootDir.length == 0 || !reqUrl) {
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:reqUrl ?: [NSURL URLWithString:@"t3code://app/"]
                                                          statusCode:404
                                                         HTTPVersion:@"HTTP/1.1"
                                                        headerFields:@{ @"Content-Type": @"text/plain; charset=utf-8" }];
    [urlSchemeTask didReceiveResponse:resp];
    [urlSchemeTask didReceiveData:[@"Custom frontend directory not configured" dataUsingEncoding:NSUTF8StringEncoding]];
    [urlSchemeTask didFinish];
    return;
  }

  NSString *relPath = reqUrl.path ?: @"/";
  while ([relPath hasPrefix:@"/"]) {
    relPath = [relPath substringFromIndex:1];
  }
  if (relPath.length == 0) {
    relPath = @"index.html";
  }

  NSString *candidate = [[rootDir stringByAppendingPathComponent:relPath] stringByStandardizingPath];
  NSString *rootPrefix = [rootDir hasSuffix:@"/"] ? rootDir : [rootDir stringByAppendingString:@"/"];
  BOOL insideRoot = [candidate isEqualToString:rootDir] || [candidate hasPrefix:rootPrefix];

  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *resolvedPath = nil;
  if (insideRoot) {
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:candidate isDirectory:&isDir]) {
      if (isDir) {
        NSString *nestedIndex = [candidate stringByAppendingPathComponent:@"index.html"];
        if ([fm fileExistsAtPath:nestedIndex isDirectory:&isDir] && !isDir) {
          resolvedPath = nestedIndex;
        }
      } else {
        resolvedPath = candidate;
      }
    } else if (relPath.pathExtension.length == 0) {
      NSString *fallbackIndex = [rootDir stringByAppendingPathComponent:@"index.html"];
      if ([fm fileExistsAtPath:fallbackIndex isDirectory:&isDir] && !isDir) {
        resolvedPath = fallbackIndex;
      }
    }
  }

  NSData *body = resolvedPath ? [NSData dataWithContentsOfFile:resolvedPath options:NSDataReadingMappedIfSafe error:nil] : nil;
  if (!body) {
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:reqUrl
                                                          statusCode:404
                                                         HTTPVersion:@"HTTP/1.1"
                                                        headerFields:@{
                                                          @"Content-Type": @"text/plain; charset=utf-8",
                                                          @"Cache-Control": @"no-store",
                                                        }];
    [urlSchemeTask didReceiveResponse:resp];
    [urlSchemeTask didReceiveData:[@"Not Found" dataUsingEncoding:NSUTF8StringEncoding]];
    [urlSchemeTask didFinish];
    return;
  }

  NSString *mime = mimeTypeForExtension(resolvedPath.pathExtension);
  NSDictionary<NSString *, NSString *> *headers = @{
    @"Content-Type": mime,
    @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)body.length],
    @"Cache-Control": @"no-store",
    @"Access-Control-Allow-Origin": @"*",
  };
  NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:reqUrl
                                                        statusCode:200
                                                       HTTPVersion:@"HTTP/1.1"
                                                      headerFields:headers];
  [urlSchemeTask didReceiveResponse:resp];
  [urlSchemeTask didReceiveData:body];
  [urlSchemeTask didFinish];
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
  (void)webView;
  (void)urlSchemeTask;
}

@end

/* ── Main WebView Subclass (captures last mouseDown + zoom key aliases) ─── */

@interface T3WebView : WKWebView
@property (strong) NSEvent *lastMouseDownEvent;
@property (weak) id zoomActionTarget;
@end

@implementation T3WebView
- (void)mouseDown:(NSEvent *)event {
  self.lastMouseDownEvent = event;
  [super mouseDown:event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
  NSEventModifierFlags mods =
      event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                             NSEventModifierFlagControl | NSEventModifierFlagShift);
  BOOL cmdOnly = (mods == NSEventModifierFlagCommand);
  BOOL cmdShift = (mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift));
  NSString *chars = event.charactersIgnoringModifiers ?: @"";
  if ((cmdOnly || cmdShift) && self.zoomActionTarget != nil) {
    // Handle Cmd+Shift+= (Cmd++), numpad +, numpad -, and numpad 0 in addition to menu items.
    unsigned short kc = event.keyCode;
    if ((cmdShift && ([chars isEqualToString:@"="] || [chars isEqualToString:@"+"])) ||
        (cmdOnly && ([chars isEqualToString:@"+"] || kc == 69))) {
      [NSApp sendAction:@selector(zoomInWebView:) to:self.zoomActionTarget from:self];
      return YES;
    }
    if (cmdOnly && kc == 78) {
      [NSApp sendAction:@selector(zoomOutWebView:) to:self.zoomActionTarget from:self];
      return YES;
    }
    if (cmdOnly && kc == 82) {
      [NSApp sendAction:@selector(resetZoomWebView:) to:self.zoomActionTarget from:self];
      return YES;
    }
  }
  return [super performKeyEquivalent:event];
}
@end

/* ── Main App Delegate ──────────────────────────────────────────────────── */

@interface T3DesktopDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate>
@property (strong) NSWindow *window;
@property (strong) T3WebView *webView;
@property (strong) NSMutableDictionary<NSString *, ChildWebViewRecord *> *childWebViews;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *pendingPickReqIds;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *annotationSendEnabled;
@property (strong) NSMutableDictionary<NSString *, NSString *> *artifactPaths;
/** Insertion order of artifactPaths keys, so capture can evict the oldest past the cap. */
@property (strong) NSMutableArray<NSString *> *artifactOrder;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *findOrdinals;
@property (copy) NSDictionary *annotationTheme;
@property (copy) NSString *previewGuestScript;
@property (assign) NSInteger pointerSeq;
@property (strong) NSTask *serverTask;
@property (assign) uint16_t serverPort;
@property (assign) BOOL isFullscreen;
@property (copy) NSString *bootstrapToken;
@property (copy) NSString *bearerAccessToken;
@property (copy) NSString *t3HomeDir;
@property (copy) NSString *serverExposureMode;
@property (assign) BOOL tailscaleServeEnabled;
@property (assign) uint16_t tailscaleServePort;
@property (copy) NSString *devUrl;
@property (copy) NSString *customFrontendServer;
@property (copy) NSString *customFrontendDirectory;
@property (assign) BOOL customFrontendActive;
@property (strong) T3CustomFrontendSchemeHandler *customFrontendSchemeHandler;
@property (strong) dispatch_source_t customFrontendWatchSource;
@property (assign) int customFrontendWatchFd;
@property (copy) NSDate *customFrontendIndexMtime;
@property (assign) BOOL customFrontendReloadScheduled;
@property (strong) T3CustomFrontendBrowseHelper *activeBrowseHelper;
@end

@implementation T3DesktopDelegate

- (void)hostLog:(NSString *)msg {
  fprintf(stderr, "[t3-desktop] %s\n", msg.UTF8String);
  fflush(stderr);
  if (self.t3HomeDir.length == 0) return;
  NSString *logPath = [self.t3HomeDir stringByAppendingPathComponent:@"desktop-host.log"];
  NSString *line = [NSString stringWithFormat:@"%@\n", msg];
  if (![[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
    [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
  }
  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
  [fh seekToEndOfFile];
  [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
  [fh closeFile];
}

- (NSString *)appShortVersionString {
  NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
  return ([ver isKindOfClass:[NSString class]] && ver.length > 0) ? ver : @"0.1.16-nightly.20261214.6099";
}

- (NSString *)currentCustomFrontendSource {
  if (self.customFrontendServer.length > 0) return self.customFrontendServer;
  if (self.customFrontendDirectory.length > 0) return self.customFrontendDirectory;
  return nil;
}

- (NSURL *)defaultFrontendUrl {
  if (self.devUrl.length > 0) {
    return [NSURL URLWithString:self.devUrl];
  }
  return [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/#/", self.serverPort]];
}

- (BOOL)toggleWebInspectorForWebView:(WKWebView *)wv forceShow:(BOOL)forceShow {
  if (!wv) return NO;
  if (@available(macOS 13.3, *)) {
    wv.inspectable = YES;
  }
  SEL inspSel = NSSelectorFromString(@"_inspector");
  if (![wv respondsToSelector:inspSel]) return NO;
  id inspector = ((id (*)(id, SEL))[wv methodForSelector:inspSel])(wv, inspSel);
  if (!inspector) return NO;
  SEL visSel = NSSelectorFromString(@"isVisible");
  SEL showSel = NSSelectorFromString(@"show");
  SEL closeSel = NSSelectorFromString(@"close");
  BOOL visible = NO;
  if ([inspector respondsToSelector:visSel]) {
    visible = ((BOOL (*)(id, SEL))[inspector methodForSelector:visSel])(inspector, visSel);
  }
  if (!forceShow && visible && [inspector respondsToSelector:closeSel]) {
    ((void (*)(id, SEL))[inspector methodForSelector:closeSel])(inspector, closeSel);
    return YES;
  }
  if ([inspector respondsToSelector:showSel]) {
    ((void (*)(id, SEL))[inspector methodForSelector:showSel])(inspector, showSel);
    return YES;
  }
  return NO;
}

- (void)dispatchMenuAction:(NSString *)action reveal:(BOOL)reveal {
  if (reveal && self.window) {
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
  }
  [self emitEvent:@"menu:action" data:@{ @"action": action ?: @"" }];
}

- (void)setupMainMenu {
  NSMenu *mainMenu = [[NSMenu alloc] init];

  // App menu
  NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
  NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"N3 Code"];
  NSMenuItem *aboutItem = [appMenu addItemWithTitle:@"About N3 Code"
                                             action:@selector(showAboutPanelMenuAction:)
                                      keyEquivalent:@""];
  aboutItem.target = self;
  NSMenuItem *appCheckUpdates = [appMenu addItemWithTitle:@"Check for Updates..."
                                                   action:@selector(checkForUpdatesMenuAction:)
                                            keyEquivalent:@""];
  appCheckUpdates.target = self;
  [appMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *settingsItem = [appMenu addItemWithTitle:@"Settings..."
                                                action:@selector(openSettingsMenuAction:)
                                         keyEquivalent:@","];
  settingsItem.target = self;
  [appMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *servicesItem = [appMenu addItemWithTitle:@"Services" action:nil keyEquivalent:@""];
  NSMenu *servicesMenu = [[NSMenu alloc] initWithTitle:@"Services"];
  servicesItem.submenu = servicesMenu;
  [NSApp setServicesMenu:servicesMenu];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Hide N3 Code" action:@selector(hide:) keyEquivalent:@"h"];
  NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others"
                                              action:@selector(hideOtherApplications:)
                                       keyEquivalent:@"h"];
  hideOthers.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
  [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Quit N3 Code" action:@selector(terminate:) keyEquivalent:@"q"];
  appMenuItem.submenu = appMenu;
  [mainMenu addItem:appMenuItem];

  // File menu (Cmd+W belongs to renderer tab close; Close Window intentionally has no shortcut)
  NSMenuItem *fileMenuItem = [[NSMenuItem alloc] init];
  NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
  [fileMenu addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@""];
  fileMenuItem.submenu = fileMenu;
  [mainMenu addItem:fileMenuItem];

  // Edit menu
  NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
  NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
  [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
  NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
  redo.keyEquivalentModifierMask = NSEventModifierFlagShift | NSEventModifierFlagCommand;
  [editMenu addItem:[NSMenuItem separatorItem]];
  [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
  [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
  [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
  NSMenuItem *pasteAsText = [editMenu addItemWithTitle:@"Paste as Text"
                                                action:@selector(pasteAsTextMenuAction:)
                                         keyEquivalent:@"v"];
  pasteAsText.keyEquivalentModifierMask = NSEventModifierFlagShift | NSEventModifierFlagCommand;
  pasteAsText.target = self;
  [editMenu addItemWithTitle:@"Delete" action:@selector(delete:) keyEquivalent:@""];
  [editMenu addItem:[NSMenuItem separatorItem]];
  [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
  [editMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *speechItem = [editMenu addItemWithTitle:@"Speech" action:nil keyEquivalent:@""];
  NSMenu *speechMenu = [[NSMenu alloc] initWithTitle:@"Speech"];
  [speechMenu addItemWithTitle:@"Start Speaking" action:@selector(startSpeaking:) keyEquivalent:@""];
  [speechMenu addItemWithTitle:@"Stop Speaking" action:@selector(stopSpeaking:) keyEquivalent:@""];
  speechItem.submenu = speechMenu;
  editMenuItem.submenu = editMenu;
  [mainMenu addItem:editMenuItem];

  // View menu
  NSMenuItem *viewMenuItem = [[NSMenuItem alloc] init];
  NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
  viewMenu.autoenablesItems = NO;
  NSMenuItem *reloadItem = [viewMenu addItemWithTitle:@"Reload"
                                               action:@selector(reloadWebView:)
                                        keyEquivalent:@"r"];
  reloadItem.target = self;
  NSMenuItem *forceReloadItem = [viewMenu addItemWithTitle:@"Force Reload"
                                                    action:@selector(forceReloadWebView:)
                                             keyEquivalent:@"r"];
  forceReloadItem.keyEquivalentModifierMask = NSEventModifierFlagShift | NSEventModifierFlagCommand;
  forceReloadItem.target = self;
  NSMenuItem *devToolsItem = [viewMenu addItemWithTitle:@"Toggle Developer Tools"
                                                 action:@selector(toggleDevToolsMenuAction:)
                                          keyEquivalent:@"i"];
  devToolsItem.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
  devToolsItem.target = self;
  NSMenuItem *customFrontendItem = [viewMenu addItemWithTitle:@"Use Custom Frontend…"
                                                       action:@selector(useCustomFrontendMenuAction:)
                                                keyEquivalent:@""];
  customFrontendItem.target = self;

  NSString *cfSource = [self currentCustomFrontendSource];
  if (cfSource.length > 0) {
    NSMenuItem *sourceItem = [viewMenu addItemWithTitle:cfSource action:nil keyEquivalent:@""];
    sourceItem.enabled = NO;
    if (!self.customFrontendActive) {
      NSMenuItem *unavailItem = [viewMenu addItemWithTitle:@"Saved frontend unavailable"
                                                    action:nil
                                             keyEquivalent:@""];
      unavailItem.enabled = NO;
    }
    NSString *restoreTitle =
        self.devUrl.length > 0 ? @"Restore Default Frontend" : @"Restore Bundled Frontend";
    NSMenuItem *restoreItem = [viewMenu addItemWithTitle:restoreTitle
                                                  action:@selector(restoreBundledFrontendMenuAction:)
                                           keyEquivalent:@""];
    restoreItem.target = self;
  }

  [viewMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *zoomResetItem = [viewMenu addItemWithTitle:@"Actual Size"
                                                  action:@selector(resetZoomWebView:)
                                           keyEquivalent:@"0"];
  zoomResetItem.target = self;
  NSMenuItem *zoomInItem = [viewMenu addItemWithTitle:@"Zoom In"
                                               action:@selector(zoomInWebView:)
                                        keyEquivalent:@"="];
  zoomInItem.target = self;
  NSMenuItem *zoomOutItem = [viewMenu addItemWithTitle:@"Zoom Out"
                                                action:@selector(zoomOutWebView:)
                                         keyEquivalent:@"-"];
  zoomOutItem.target = self;
  [viewMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *fullScreen = [viewMenu addItemWithTitle:@"Toggle Full Screen"
                                               action:@selector(toggleFullScreen:)
                                        keyEquivalent:@"f"];
  fullScreen.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
  viewMenuItem.submenu = viewMenu;
  [mainMenu addItem:viewMenuItem];

  // Window menu
  NSMenuItem *winMenuItem = [[NSMenuItem alloc] init];
  NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
  [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
  [winMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
  [winMenu addItem:[NSMenuItem separatorItem]];
  [winMenu addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
  winMenuItem.submenu = winMenu;
  [mainMenu addItem:winMenuItem];
  [NSApp setWindowsMenu:winMenu];

  // Help menu
  NSMenuItem *helpMenuItem = [[NSMenuItem alloc] init];
  NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:@"Help"];
  NSMenuItem *helpCheckUpdates = [helpMenu addItemWithTitle:@"Check for Updates..."
                                                     action:@selector(checkForUpdatesMenuAction:)
                                              keyEquivalent:@""];
  helpCheckUpdates.target = self;
  helpMenuItem.submenu = helpMenu;
  [mainMenu addItem:helpMenuItem];
  [NSApp setHelpMenu:helpMenu];

  [NSApp setMainMenu:mainMenu];
}

- (void)showAboutPanelMenuAction:(id)sender {
  (void)sender;
  NSString *ver = [self appShortVersionString];
  NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
  para.alignment = NSTextAlignmentCenter;
  para.lineSpacing = 3.0;

  NSDictionary *bodyAttrs = @{
    NSFontAttributeName: [NSFont systemFontOfSize:11.5],
    NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
    NSParagraphStyleAttributeName: para,
  };
  NSMutableAttributedString *credits = [[NSMutableAttributedString alloc]
      initWithString:@"Updated to scriptc by Vercel by Jason Kneen\n"
          attributes:bodyAttrs];
  NSMutableDictionary *linkAttrs = [bodyAttrs mutableCopy];
  linkAttrs[NSLinkAttributeName] = [NSURL URLWithString:@"https://x.com/jasonkneen"];
  linkAttrs[NSForegroundColorAttributeName] = [NSColor linkColor];
  [credits appendAttributedString:[[NSAttributedString alloc] initWithString:@"x.com/jasonkneen"
                                                                  attributes:linkAttrs]];
  [credits appendAttributedString:[[NSAttributedString alloc]
      initWithString:@"\n\nUnofficial fork of MIT-licensed T3 Code"
          attributes:bodyAttrs]];

  [NSApp orderFrontStandardAboutPanelWithOptions:@{
    NSAboutPanelOptionApplicationName: @"N3 Code",
    NSAboutPanelOptionApplicationVersion: ver,
    NSAboutPanelOptionVersion: @"",
    NSAboutPanelOptionCredits: credits,
  }];
}

- (void)openSettingsMenuAction:(id)sender {
  (void)sender;
  [self dispatchMenuAction:@"open-settings" reveal:YES];
}

- (void)performNativePasteAsPlainText {
  if (![NSApp sendAction:@selector(pasteAsPlainText:) to:nil from:nil]) {
    [NSApp sendAction:@selector(paste:) to:nil from:nil];
  }
}

- (void)pasteAsTextMenuAction:(id)sender {
  (void)sender;
  NSResponder *fr = NSApp.keyWindow.firstResponder;
  BOOL insideMainWebView = (NSApp.keyWindow == self.window) &&
      ((fr == self.webView) ||
       ([fr isKindOfClass:[NSView class]] && [(NSView *)fr isDescendantOf:self.webView]));
  if (insideMainWebView) {
    [self dispatchMenuAction:@"paste-as-text" reveal:NO];
  } else {
    [self performNativePasteAsPlainText];
  }
}

- (void)checkForUpdatesMenuAction:(id)sender {
  (void)sender;
  NSString *currentVer = [self appShortVersionString];
  NSURL *apiUrl = [NSURL URLWithString:@"https://api.github.com/repos/jasonkneen/n3code/releases/latest"];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:apiUrl
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:6.0];
  [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
  [req setValue:[NSString stringWithFormat:@"N3Code/%@", currentVer] forHTTPHeaderField:@"User-Agent"];

  [[[NSURLSession sharedSession] dataTaskWithRequest:req
                                   completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? ((NSHTTPURLResponse *)response).statusCode
        : 0;
    NSDictionary *json = nil;
    if (status == 200 && data.length > 0) {
      id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      if ([parsed isKindOfClass:[NSDictionary class]]) json = (NSDictionary *)parsed;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
      NSAlert *alert = [[NSAlert alloc] init];
      NSString *tagName = [json[@"tag_name"] isKindOfClass:[NSString class]] ? json[@"tag_name"] : nil;
      NSString *htmlUrl = [json[@"html_url"] isKindOfClass:[NSString class]] ? json[@"html_url"] : nil;

      if (tagName.length > 0) {
        NSString *remoteVer = [tagName hasPrefix:@"v"] ? [tagName substringFromIndex:1] : tagName;
        NSComparisonResult cmp = [currentVer compare:remoteVer options:NSNumericSearch];
        if (cmp == NSOrderedAscending) {
          alert.alertStyle = NSAlertStyleInformational;
          alert.messageText = [NSString stringWithFormat:@"N3 Code %@ is available.", remoteVer];
          alert.informativeText = [NSString stringWithFormat:@"You're running N3 Code %@.", currentVer];
          [alert addButtonWithTitle:@"Open Release Page"];
          [alert addButtonWithTitle:@"Later"];
          if ([alert runModal] == NSAlertFirstButtonReturn && htmlUrl.length > 0) {
            NSURL *u = [NSURL URLWithString:htmlUrl];
            if (u) [[NSWorkspace sharedWorkspace] openURL:u];
          }
          return;
        }
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = @"You're up to date!";
        alert.informativeText = [NSString stringWithFormat:@"N3 Code %@ is currently the newest version available.", currentVer];
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
      }

      alert.alertStyle = NSAlertStyleInformational;
      alert.messageText = @"Updates unavailable";
      if (error != nil && status == 0) {
        alert.informativeText = [NSString stringWithFormat:
            @"Could not check for updates for N3 Code %@ (%@).",
            currentVer, error.localizedDescription ?: @"network error"];
      } else {
        alert.informativeText = [NSString stringWithFormat:
            @"Automatic updates are not available for this build of N3 Code (%@). Pull and rebuild from git, or check Releases on GitHub.",
            currentVer];
      }
      [alert addButtonWithTitle:@"OK"];
      [alert addButtonWithTitle:@"Open GitHub"];
      if ([alert runModal] == NSAlertSecondButtonReturn) {
        NSURL *repoUrl = [NSURL URLWithString:@"https://github.com/jasonkneen/n3code/releases"];
        if (repoUrl) [[NSWorkspace sharedWorkspace] openURL:repoUrl];
      }
    });
  }] resume];
}

- (void)stopWatchingCustomFrontendDirectory {
  if (self.customFrontendWatchSource != nil) {
    dispatch_source_cancel(self.customFrontendWatchSource);
    self.customFrontendWatchSource = nil;
  }
  self.customFrontendWatchFd = -1;
  self.customFrontendIndexMtime = nil;
  self.customFrontendReloadScheduled = NO;
}

- (NSDate *)modificationDateForCustomIndex:(NSString *)dirPath {
  if (dirPath.length == 0) return nil;
  NSString *indexPath = [dirPath stringByAppendingPathComponent:@"index.html"];
  NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:indexPath error:nil];
  return attrs[NSFileModificationDate];
}

- (void)startWatchingCustomFrontendDirectory:(NSString *)dirPath {
  [self stopWatchingCustomFrontendDirectory];
  if (dirPath.length == 0) return;

  int fd = open(dirPath.fileSystemRepresentation, O_EVTONLY);
  if (fd < 0) return;
  self.customFrontendWatchFd = fd;
  self.customFrontendIndexMtime = [self modificationDateForCustomIndex:dirPath];

  dispatch_source_t src = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_VNODE,
      (uintptr_t)fd,
      DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_EXTEND,
      dispatch_get_main_queue());
  if (!src) {
    close(fd);
    self.customFrontendWatchFd = -1;
    return;
  }

  __weak T3DesktopDelegate *weakSelf = self;
  dispatch_source_set_event_handler(src, ^{
    T3DesktopDelegate *strongSelf = weakSelf;
    if (!strongSelf || strongSelf.customFrontendDirectory.length == 0) return;
    if (strongSelf.customFrontendReloadScheduled) return;
    strongSelf.customFrontendReloadScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
      T3DesktopDelegate *s = weakSelf;
      if (!s) return;
      s.customFrontendReloadScheduled = NO;
      NSString *dir = s.customFrontendDirectory;
      if (dir.length == 0) return;
      NSDate *nextMtime = [s modificationDateForCustomIndex:dir];
      if (nextMtime != nil && (s.customFrontendIndexMtime == nil || ![nextMtime isEqualToDate:s.customFrontendIndexMtime])) {
        s.customFrontendIndexMtime = nextMtime;
        s.customFrontendActive = YES;
        [s setupMainMenu];
        [s hostLog:[NSString stringWithFormat:@"custom frontend build updated (%@), reloading", dir]];
        [s.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"t3code://app/#/"]]];
      }
    });
  });
  dispatch_source_set_cancel_handler(src, ^{
    close(fd);
  });
  self.customFrontendWatchSource = src;
  dispatch_resume(src);
}

- (BOOL)loadConfiguredCustomFrontendIfValid {
  if (self.customFrontendServer.length > 0) {
    NSURL *u = [NSURL URLWithString:self.customFrontendServer];
    if (u && u.host.length > 0 &&
        ([[u.scheme lowercaseString] isEqualToString:@"http"] ||
         [[u.scheme lowercaseString] isEqualToString:@"https"])) {
      [self stopWatchingCustomFrontendDirectory];
      self.customFrontendSchemeHandler.rootDirectory = nil;
      self.customFrontendActive = YES;
      [self setupMainMenu];
      [self hostLog:[NSString stringWithFormat:@"loading custom frontend server=%@", u.absoluteString]];
      [self.webView loadRequest:[NSURLRequest requestWithURL:u]];
      return YES;
    }
    self.customFrontendActive = NO;
    [self setupMainMenu];
    return NO;
  }

  if (self.customFrontendDirectory.length > 0) {
    NSString *dir = [self.customFrontendDirectory stringByStandardizingPath];
    NSString *indexPath = [dir stringByAppendingPathComponent:@"index.html"];
    BOOL isDir = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:indexPath isDirectory:&isDir] && !isDir) {
      self.customFrontendSchemeHandler.rootDirectory = dir;
      self.customFrontendActive = YES;
      [self startWatchingCustomFrontendDirectory:dir];
      [self setupMainMenu];
      [self hostLog:[NSString stringWithFormat:@"loading custom frontend directory=%@ via t3code://app/#/", dir]];
      [self.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"t3code://app/#/"]]];
      return YES;
    }
    self.customFrontendSchemeHandler.rootDirectory = nil;
    self.customFrontendActive = NO;
    [self stopWatchingCustomFrontendDirectory];
    [self setupMainMenu];
    return NO;
  }

  return NO;
}

- (void)restoreBundledFrontendMenuAction:(id)sender {
  (void)sender;
  self.customFrontendServer = nil;
  self.customFrontendDirectory = nil;
  self.customFrontendActive = NO;
  self.customFrontendSchemeHandler.rootDirectory = nil;
  [self stopWatchingCustomFrontendDirectory];
  [self saveDesktopSettings];
  [self setupMainMenu];
  NSURL *targetUrl = [self defaultFrontendUrl];
  [self hostLog:[NSString stringWithFormat:@"restoring default frontend=%@", targetUrl.absoluteString ?: @"(null)"]];
  if (targetUrl) {
    [self.webView loadRequest:[NSURLRequest requestWithURL:targetUrl]];
  }
}

- (void)useCustomFrontendMenuAction:(id)sender {
  (void)sender;
  NSString *initialValue = [self currentCustomFrontendSource] ?: @"";

  while (YES) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = @"Use Custom Frontend";
    alert.informativeText =
        @"Paste a development server URL (e.g. http://localhost:5173) or choose a build folder containing index.html.\n\n"
         "Only use code you trust — a custom frontend runs with your desktop permissions.";

    NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 32)];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 4, 326, 24)];
    field.placeholderString = @"http://localhost:5173 or ~/projects/t3code/apps/web/dist";
    field.stringValue = initialValue;
    field.usesSingleLineMode = YES;
    field.cell.wraps = NO;
    field.cell.scrollable = YES;

    T3CustomFrontendBrowseHelper *browseHelper = [[T3CustomFrontendBrowseHelper alloc] init];
    browseHelper.sourceField = field;
    self.activeBrowseHelper = browseHelper;

    NSButton *browseBtn = [NSButton buttonWithTitle:@"Browse…"
                                             target:browseHelper
                                             action:@selector(browseFolder:)];
    browseBtn.frame = NSMakeRect(334, 2, 86, 28);
    [accessory addSubview:field];
    [accessory addSubview:browseBtn];

    alert.accessoryView = accessory;
    [alert addButtonWithTitle:@"Trust and Use"];
    [alert addButtonWithTitle:@"Cancel"];
    alert.window.initialFirstResponder = field;

    NSModalResponse resp = [alert runModal];
    self.activeBrowseHelper = nil;
    if (resp != NSAlertFirstButtonReturn) {
      return;
    }

    NSString *trimmed = [field.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    initialValue = trimmed;
    if (trimmed.length == 0) {
      NSAlert *errAlert = [[NSAlert alloc] init];
      errAlert.alertStyle = NSAlertStyleWarning;
      errAlert.messageText = @"Enter a URL or folder path";
      errAlert.informativeText = @"Provide an http(s) development server URL or a local build folder containing index.html.";
      [errAlert addButtonWithTitle:@"OK"];
      [errAlert runModal];
      continue;
    }

    NSString *lower = [trimmed lowercaseString];
    if ([lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"]) {
      NSURL *parsed = [NSURL URLWithString:trimmed];
      if (!parsed || parsed.host.length == 0) {
        NSAlert *errAlert = [[NSAlert alloc] init];
        errAlert.alertStyle = NSAlertStyleWarning;
        errAlert.messageText = @"Invalid frontend URL";
        errAlert.informativeText = @"Enter a valid http:// or https:// URL, such as http://localhost:5173.";
        [errAlert addButtonWithTitle:@"OK"];
        [errAlert runModal];
        continue;
      }
      self.customFrontendServer = parsed.absoluteString;
      self.customFrontendDirectory = nil;
      [self saveDesktopSettings];
      [self loadConfiguredCustomFrontendIfValid];
      return;
    }

    NSString *expanded = [[trimmed stringByExpandingTildeInPath] stringByStandardizingPath];
    BOOL isDir = NO;
    NSString *indexPath = [expanded stringByAppendingPathComponent:@"index.html"];
    BOOL hasIndex = [[NSFileManager defaultManager] fileExistsAtPath:indexPath isDirectory:&isDir] && !isDir;
    if (!hasIndex) {
      NSAlert *errAlert = [[NSAlert alloc] init];
      errAlert.alertStyle = NSAlertStyleWarning;
      errAlert.messageText = @"index.html not found";
      errAlert.informativeText = [NSString stringWithFormat:@"Could not find index.html inside:\n%@", expanded];
      [errAlert addButtonWithTitle:@"OK"];
      [errAlert runModal];
      continue;
    }

    self.customFrontendServer = nil;
    self.customFrontendDirectory = expanded;
    [self saveDesktopSettings];
    [self loadConfiguredCustomFrontendIfValid];
    return;
  }
}

- (NSMenu *)buildContextMenuFromItems:(NSArray *)items handler:(T3ContextMenuHandler *)handler {
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
  menu.autoenablesItems = NO;

  for (id raw in items) {
    if (![raw isKindOfClass:[NSDictionary class]]) continue;
    NSDictionary *item = (NSDictionary *)raw;
    NSString *itemId = [item[@"id"] isKindOfClass:[NSString class]] ? item[@"id"] : nil;
    NSString *label = [item[@"label"] isKindOfClass:[NSString class]] ? item[@"label"] : nil;
    if (itemId.length == 0 || label.length == 0) continue;
    if ([item[@"header"] isKindOfClass:[NSNumber class]] && [item[@"header"] boolValue]) continue;

    if ([item[@"separatorBefore"] isKindOfClass:[NSNumber class]] &&
        [item[@"separatorBefore"] boolValue] &&
        menu.numberOfItems > 0) {
      [menu addItem:[NSMenuItem separatorItem]];
    }

    NSString *detail = [item[@"detail"] isKindOfClass:[NSString class]] ? item[@"detail"] : nil;
    NSString *title = detail.length > 0 ? [NSString stringWithFormat:@"%@ (%@)", label, detail] : label;
    BOOL disabled = [item[@"disabled"] isKindOfClass:[NSNumber class]] && [item[@"disabled"] boolValue];
    BOOL destructive = [item[@"destructive"] isKindOfClass:[NSNumber class]] && [item[@"destructive"] boolValue];

    NSMenuItem *mi = nil;
    NSArray *children = [item[@"children"] isKindOfClass:[NSArray class]] ? item[@"children"] : nil;
    if (children.count > 0) {
      NSMenu *sub = [self buildContextMenuFromItems:children handler:handler];
      if (sub.numberOfItems == 0) continue;
      mi = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
      mi.submenu = sub;
    } else {
      mi = [[NSMenuItem alloc] initWithTitle:title
                                      action:@selector(handleContextMenuItem:)
                               keyEquivalent:@""];
      mi.target = handler;
      mi.representedObject = itemId;
    }
    mi.enabled = !disabled;

    if ([item[@"checked"] isKindOfClass:[NSNumber class]]) {
      mi.state = [item[@"checked"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }

    if (destructive && !disabled) {
      NSDictionary *attrs = @{
        NSForegroundColorAttributeName: [NSColor systemRedColor],
        NSFontAttributeName: [NSFont menuFontOfSize:0],
      };
      mi.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:attrs];
    }

    NSString *iconImage = [item[@"iconImage"] isKindOfClass:[NSString class]] ? item[@"iconImage"] : nil;
    if (iconImage.length > 0) {
      NSRange comma = [iconImage rangeOfString:@","];
      if (comma.location != NSNotFound) {
        NSString *b64 = [iconImage substringFromIndex:comma.location + 1];
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData.length > 0) {
          NSImage *img = [[NSImage alloc] initWithData:imgData];
          if (img) {
            img.size = NSMakeSize(16.0, 16.0);
            mi.image = img;
          }
        }
      }
    }

    [menu addItem:mi];
  }

  return menu;
}

- (void)syncMacosWindowButtons {
  if (!self.window || self.isFullscreen) return;
  NSButton *closeBtn = [self.window standardWindowButton:NSWindowCloseButton];
  NSButton *miniBtn = [self.window standardWindowButton:NSWindowMiniaturizeButton];
  NSButton *zoomBtn = [self.window standardWindowButton:NSWindowZoomButton];
  if (!closeBtn || !miniBtn || !zoomBtn) return;

  NSView *titlebarView = closeBtn.superview;
  if (!titlebarView) return;

  // Match Electron DesktopWindow.ts: x=16, centered in --workspace-topbar-height (52px * zoom)
  CGFloat zoom = self.webView ? self.webView.pageZoom : 1.0;
  CGFloat topbarH = 52.0 * zoom;
  CGFloat btnH = closeBtn.frame.size.height;
  CGFloat btnW = closeBtn.frame.size.width;
  CGFloat gap = 6.0;
  CGFloat leftX = 16.0;
  CGFloat topY = round((topbarH - btnH) / 2.0);
  CGFloat superH = titlebarView.bounds.size.height;
  CGFloat originY = titlebarView.isFlipped ? topY : (superH - topY - btnH);

  [closeBtn setFrameOrigin:NSMakePoint(leftX, originY)];
  [miniBtn setFrameOrigin:NSMakePoint(leftX + (btnW + gap), originY)];
  [zoomBtn setFrameOrigin:NSMakePoint(leftX + 2.0 * (btnW + gap), originY)];
}

- (void)windowDidResize:(NSNotification *)notification {
  (void)notification;
  [self syncMacosWindowButtons];
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
  (void)notification;
  self.isFullscreen = YES;
  [self emitEvent:@"window:fullscreen" data:@{ @"fullscreen": @YES }];
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
  (void)notification;
  self.isFullscreen = NO;
  [self syncMacosWindowButtons];
  [self emitEvent:@"window:fullscreen" data:@{ @"fullscreen": @NO }];
}

- (void)reloadWebView:(id)sender {
  (void)sender;
  [self.webView reload];
}

- (void)forceReloadWebView:(id)sender {
  (void)sender;
  [self.webView reloadFromOrigin];
}

- (void)toggleDevToolsMenuAction:(id)sender {
  (void)sender;
  if (![self toggleWebInspectorForWebView:self.webView forceShow:NO]) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = @"Web Inspector";
    alert.informativeText = @"Open Safari → Develop → N3 Code to inspect this window.";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
  }
}

- (void)emitMainWindowZoom {
  CGFloat zoom = self.webView ? self.webView.pageZoom : 1.0;
  [self emitEvent:@"window:zoom" data:@{ @"zoomFactor": @(zoom) }];
}

- (void)zoomInWebView:(id)sender {
  (void)sender;
  self.webView.pageZoom = MIN(3.0, round((self.webView.pageZoom + 0.1) * 100.0) / 100.0);
  [self syncMacosWindowButtons];
  [self emitMainWindowZoom];
}

- (void)zoomOutWebView:(id)sender {
  (void)sender;
  self.webView.pageZoom = MAX(0.5, round((self.webView.pageZoom - 0.1) * 100.0) / 100.0);
  [self syncMacosWindowButtons];
  [self emitMainWindowZoom];
}

- (void)resetZoomWebView:(id)sender {
  (void)sender;
  self.webView.pageZoom = 1.0;
  [self syncMacosWindowButtons];
  [self emitMainWindowZoom];
}

- (void)loadDesktopSettings {
  self.serverExposureMode = @"local-only";
  self.tailscaleServeEnabled = NO;
  self.tailscaleServePort = 443;
  self.customFrontendServer = nil;
  self.customFrontendDirectory = nil;
  self.customFrontendActive = NO;
  if (self.t3HomeDir.length == 0) return;
  NSString *path = [self.t3HomeDir stringByAppendingPathComponent:@"desktop-settings.json"];
  NSData *data = [NSData dataWithContentsOfFile:path];
  if (!data) return;
  id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![parsed isKindOfClass:[NSDictionary class]]) return;
  NSDictionary *dict = (NSDictionary *)parsed;
  NSString *mode = dict[@"serverExposureMode"];
  if ([mode isKindOfClass:[NSString class]] &&
      ([mode isEqualToString:@"network-accessible"] || [mode isEqualToString:@"local-only"])) {
    self.serverExposureMode = mode;
  }
  if ([dict[@"tailscaleServeEnabled"] isKindOfClass:[NSNumber class]]) {
    self.tailscaleServeEnabled = [dict[@"tailscaleServeEnabled"] boolValue];
  }
  if ([dict[@"tailscaleServePort"] isKindOfClass:[NSNumber class]]) {
    NSInteger p = [dict[@"tailscaleServePort"] integerValue];
    if (p >= 1 && p <= 65535) {
      self.tailscaleServePort = (uint16_t)p;
    }
  }
  NSDictionary *cf = [dict[@"customFrontend"] isKindOfClass:[NSDictionary class]] ? dict[@"customFrontend"] : nil;
  if (cf) {
    NSString *server = [cf[@"server"] isKindOfClass:[NSString class]] ? cf[@"server"] : nil;
    NSString *dir = [cf[@"directory"] isKindOfClass:[NSString class]] ? cf[@"directory"] : nil;
    if (server.length > 0) {
      self.customFrontendServer = server;
    } else if (dir.length > 0) {
      self.customFrontendDirectory = dir;
    }
  }
}

- (void)saveDesktopSettings {
  if (self.t3HomeDir.length == 0) return;
  NSString *path = [self.t3HomeDir stringByAppendingPathComponent:@"desktop-settings.json"];
  NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithDictionary:@{
    @"serverExposureMode": self.serverExposureMode ?: @"local-only",
    @"tailscaleServeEnabled": @(self.tailscaleServeEnabled),
    @"tailscaleServePort": @(self.tailscaleServePort > 0 ? self.tailscaleServePort : 443),
  }];
  if (self.customFrontendServer.length > 0) {
    dict[@"customFrontend"] = @{ @"server": self.customFrontendServer };
  } else if (self.customFrontendDirectory.length > 0) {
    dict[@"customFrontend"] = @{ @"directory": self.customFrontendDirectory };
  }
  NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:nil];
  if (data) {
    [data writeToFile:path atomically:YES];
  }
}

- (NSDictionary *)buildExposureStateDict {
  BOOL isNetwork = [self.serverExposureMode isEqualToString:@"network-accessible"];
  NSDictionary *net = scanNetworkInterfaces();
  NSString *lanHost = [net[@"lanHost"] isKindOfClass:[NSString class]] ? net[@"lanHost"] : nil;
  NSString *endpointUrl = (isNetwork && lanHost.length > 0 && self.serverPort > 0)
      ? [NSString stringWithFormat:@"http://%@:%u", lanHost, self.serverPort]
      : nil;
  return @{
    @"mode": isNetwork ? @"network-accessible" : @"local-only",
    @"endpointUrl": endpointUrl ?: [NSNull null],
    @"advertisedHost": (isNetwork && lanHost.length > 0) ? lanHost : [NSNull null],
    @"tailscaleServeEnabled": @(self.tailscaleServeEnabled),
    @"tailscaleServePort": @(self.tailscaleServePort > 0 ? self.tailscaleServePort : 443),
  };
}

- (NSArray<NSDictionary *> *)buildAdvertisedEndpointsArray {
  NSMutableArray<NSDictionary *> *endpoints = [NSMutableArray array];
  uint16_t port = self.serverPort;
  if (port == 0) return endpoints;

  BOOL isNetwork = [self.serverExposureMode isEqualToString:@"network-accessible"];
  NSDictionary *net = scanNetworkInterfaces();
  NSString *lanHost = [net[@"lanHost"] isKindOfClass:[NSString class]] ? net[@"lanHost"] : nil;
  NSArray<NSString *> *ifaceTsIps = [net[@"tailscaleIps"] isKindOfClass:[NSArray class]] ? net[@"tailscaleIps"] : @[];
  BOOL hasTailscaleV6 = [net[@"hasTailscaleV6"] boolValue];

  NSDictionary *coreProvider = @{
    @"id": @"desktop-core",
    @"label": @"Desktop",
    @"kind": @"core",
    @"isAddon": @NO,
  };
  NSDictionary *tsProvider = @{
    @"id": @"tailscale",
    @"label": @"Tailscale",
    @"kind": @"private-network",
    @"isAddon": @YES,
  };
  NSDictionary *vpnProvider = @{
    @"id": @"vpn",
    @"label": @"VPN",
    @"kind": @"private-network",
    @"isAddon": @YES,
  };

  NSString *localHttp = [NSString stringWithFormat:@"http://127.0.0.1:%u", port];
  NSString *localWs = [NSString stringWithFormat:@"ws://127.0.0.1:%u", port];
  [endpoints addObject:@{
    @"id": [NSString stringWithFormat:@"loopback:%@", localHttp],
    @"label": @"This computer",
    @"provider": coreProvider,
    @"httpBaseUrl": localHttp,
    @"wsBaseUrl": localWs,
    @"reachability": @"loopback",
    @"compatibility": @{
      @"hostedHttpsApp": @"compatible",
      @"desktopApp": @"compatible",
    },
    @"source": @"desktop-core",
    @"status": @"available",
    @"isDefault": @(!isNetwork || lanHost.length == 0),
    @"description": @"Only reachable from this machine.",
  }];

  if (isNetwork && lanHost.length > 0) {
    NSString *lanHttp = [NSString stringWithFormat:@"http://%@:%u", lanHost, port];
    NSString *lanWs = [NSString stringWithFormat:@"ws://%@:%u", lanHost, port];
    [endpoints addObject:@{
      @"id": [NSString stringWithFormat:@"lan:%@", lanHttp],
      @"label": @"Local network",
      @"provider": coreProvider,
      @"httpBaseUrl": lanHttp,
      @"wsBaseUrl": lanWs,
      @"reachability": @"lan",
      @"compatibility": @{
        @"hostedHttpsApp": @"mixed-content-blocked",
        @"desktopApp": @"compatible",
      },
      @"source": @"desktop-core",
      @"status": @"available",
      @"isDefault": @YES,
      @"description": @"Reachable from devices on the same local network.",
    }];
  }

  // Only probe Tailscale when Network access or Tailscale Serve is enabled.
  if (isNetwork || self.tailscaleServeEnabled) {
    NSDictionary *tsStatus = readTailscaleStatusDict();
    NSArray<NSString *> *statusIps = [tsStatus[@"tailnetIpv4Addresses"] isKindOfClass:[NSArray class]]
        ? tsStatus[@"tailnetIpv4Addresses"]
        : @[];
    NSString *magicDns = [tsStatus[@"magicDnsName"] isKindOfClass:[NSString class]]
        ? tsStatus[@"magicDnsName"]
        : nil;
    BOOL hostRunsTailscale = (statusIps.count > 0 || hasTailscaleV6 || magicDns.length > 0);

    NSMutableSet<NSString *> *seenIps = [NSMutableSet set];
    NSMutableArray<NSString *> *allTsCandidates = [NSMutableArray arrayWithArray:statusIps];
    for (NSString *ip in ifaceTsIps) {
      if (![allTsCandidates containsObject:ip]) [allTsCandidates addObject:ip];
    }
    for (NSString *ip in allTsCandidates) {
      if ([seenIps containsObject:ip]) continue;
      BOOL isTailscaleAddr = [statusIps containsObject:ip] || hasTailscaleV6;
      if (!isTailscaleAddr && hostRunsTailscale) continue;
      [seenIps addObject:ip];
      NSString *ipHttp = [NSString stringWithFormat:@"http://%@:%u", ip, port];
      NSString *ipWs = [NSString stringWithFormat:@"ws://%@:%u", ip, port];
      [endpoints addObject:@{
        @"id": [NSString stringWithFormat:@"%@:%@", isTailscaleAddr ? @"tailscale-ip" : @"vpn-ip", ipHttp],
        @"label": isTailscaleAddr ? @"Tailscale IP" : @"VPN IP",
        @"provider": isTailscaleAddr ? tsProvider : vpnProvider,
        @"httpBaseUrl": ipHttp,
        @"wsBaseUrl": ipWs,
        @"reachability": @"private-network",
        @"compatibility": @{
          @"hostedHttpsApp": @"mixed-content-blocked",
          @"desktopApp": @"compatible",
        },
        @"source": @"desktop-addon",
        @"status": @"available",
        @"description": isTailscaleAddr
            ? @"Reachable from devices on the same Tailnet."
            : @"Reachable from devices on the same VPN.",
      }];
    }

    if (magicDns.length > 0) {
      uint16_t servePort = self.tailscaleServePort > 0 ? self.tailscaleServePort : 443;
      NSString *httpsUrl = servePort == 443
          ? [NSString stringWithFormat:@"https://%@", magicDns]
          : [NSString stringWithFormat:@"https://%@:%u", magicDns, servePort];
      NSString *wssUrl = servePort == 443
          ? [NSString stringWithFormat:@"wss://%@", magicDns]
          : [NSString stringWithFormat:@"wss://%@:%u", magicDns, servePort];
      BOOL isReachable = NO;
      if (self.tailscaleServeEnabled) {
        NSString *localEnvId = readLocalEnvironmentId(port);
        isReachable = probeTailscaleHttpsEndpoint(httpsUrl, localEnvId);
      }
      [endpoints addObject:@{
        @"id": [NSString stringWithFormat:@"tailscale-magicdns:%@", httpsUrl],
        @"label": @"Tailscale HTTPS",
        @"provider": tsProvider,
        @"httpBaseUrl": httpsUrl,
        @"wsBaseUrl": wssUrl,
        @"reachability": @"private-network",
        @"compatibility": @{
          @"hostedHttpsApp": isReachable ? @"compatible" : @"requires-configuration",
          @"desktopApp": @"compatible",
        },
        @"source": @"desktop-addon",
        @"status": isReachable ? @"available" : @"unavailable",
        @"description": isReachable
            ? @"HTTPS endpoint served by Tailscale Serve."
            : @"MagicDNS hostname. Configure Tailscale Serve for HTTPS access.",
      }];
    }
  }
  return endpoints;
}

- (BOOL)restartRealServer {
  if (self.serverTask != nil && self.serverTask.isRunning) {
    [self hostLog:[NSString stringWithFormat:@"stopping embedded server (pid=%d) for exposure change", self.serverTask.processIdentifier]];
    [self.serverTask terminate];
    for (int i = 0; i < 40 && self.serverTask.isRunning; i++) {
      usleep(100000);
    }
    if (self.serverTask.isRunning) {
      kill(self.serverTask.processIdentifier, SIGKILL);
      usleep(200000);
    }
    self.serverTask = nil;
  }
  self.bearerAccessToken = nil;
  BOOL ok = [self startRealServer];
  if (ok && self.tailscaleServeEnabled) {
    // Allow manageTailscaleServe to finish publishing the MagicDNS route.
    usleep(800000);
  }
  return ok;
}

- (BOOL)startRealServer {
  NSDictionary *hints = loadRuntimeHints();
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
  NSString *bundledNativeServer = [bundlePath stringByAppendingPathComponent:@"Contents/MacOS/n3-server"];
  NSString *bundledLibnode = [bundlePath stringByAppendingPathComponent:@"Contents/Frameworks/libnode.137.dylib"];
  NSString *bundledServerEntry = [bundlePath stringByAppendingPathComponent:@"Contents/Resources/server/bin.mjs"];
  const char *forceNodeEnv = getenv("T3CODE_USE_NODE_SERVER");
  BOOL forceNode = (forceNodeEnv && strcmp(forceNodeEnv, "1") == 0);
  BOOL useBundledNativeServer =
      !forceNode &&
      [fm isExecutableFileAtPath:bundledNativeServer] &&
      [fm fileExistsAtPath:bundledLibnode] &&
      [fm fileExistsAtPath:bundledServerEntry];

  NSString *serverEntry = useBundledNativeServer ? bundledServerEntry : resolveServerEntry(hints);
  if (serverEntry.length == 0) {
    fprintf(stderr, "[t3-desktop] could not locate apps/server/dist/bin.mjs\n");
    return NO;
  }
  NSString *nodeBin = useBundledNativeServer ? bundledNativeServer : resolveNodeBinary(hints);
  NSString *repoRoot = hints[@"repoRoot"];
  if (![repoRoot isKindOfClass:[NSString class]] || repoRoot.length == 0 || ![fm fileExistsAtPath:repoRoot]) {
    const char *envRoot = getenv("T3CODE_REPO_ROOT");
    repoRoot = (envRoot && envRoot[0]) ? [NSString stringWithUTF8String:envRoot] : self.t3HomeDir;
  }

  if (self.serverPort == 0) {
    const char *envPort = getenv("T3CODE_PORT");
    long parsedPort = (envPort && envPort[0]) ? strtol(envPort, NULL, 10) : 0;
    self.serverPort = (parsedPort > 0 && parsedPort <= 65535)
                          ? (uint16_t)parsedPort
                          : pickFreeLoopbackPort();
  }
  if (self.bootstrapToken.length == 0) {
    self.bootstrapToken = generateHexToken(32);
  }

  BOOL isNetwork = [self.serverExposureMode isEqualToString:@"network-accessible"];
  NSString *bindHost = isNetwork ? @"0.0.0.0" : @"127.0.0.1";
  uint16_t servePort = self.tailscaleServePort > 0 ? self.tailscaleServePort : 443;

  // Build exact DesktopBackendBootstrap JSON via our 100% static scriptc core
  NSData *hostData = [bindHost dataUsingEncoding:NSUTF8StringEncoding];
  NSData *homeData = [self.t3HomeDir dataUsingEncoding:NSUTF8StringEncoding];
  NSData *tokData = [self.bootstrapToken dataUsingEncoding:NSUTF8StringEncoding];
  const uint8_t *outPtr = NULL;
  size_t outLen = 0;
  core_build_backend_bootstrap_json(
      (double)self.serverPort,
      (const uint8_t *)hostData.bytes, hostData.length,
      (const uint8_t *)homeData.bytes, homeData.length,
      (const uint8_t *)tokData.bytes, tokData.length,
      self.tailscaleServeEnabled ? true : false,
      (double)servePort,
      &outPtr, &outLen);
  NSString *bootstrapJson = copyCoreString(outPtr, outLen);

  // Record chosen port in static core state
  NSString *portAction = [NSString stringWithFormat:@"{\"kind\":\"server.set_port\",\"port\":%u}", self.serverPort];
  NSData *portActionData = [portAction dataUsingEncoding:NSUTF8StringEncoding];
  core_dispatch_json((const uint8_t *)portActionData.bytes, portActionData.length, &outPtr, &outLen);
  core_reset_results();

  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:nodeBin];
  if (useBundledNativeServer) {
    task.arguments = @[ @"--bootstrap-fd", @"0" ];
  } else if ([nodeBin isEqualToString:@"/usr/bin/env"]) {
    task.arguments = @[ @"node", serverEntry, @"--bootstrap-fd", @"0" ];
  } else {
    task.arguments = @[ serverEntry, @"--bootstrap-fd", @"0" ];
  }
  task.currentDirectoryURL = [NSURL fileURLWithPath:useBundledNativeServer ? self.t3HomeDir : repoRoot];

  NSMutableDictionary<NSString *, NSString *> *env =
      [[[NSProcessInfo processInfo] environment] mutableCopy];
  env[@"PATH"] = augmentedPathForChild(nodeBin);
  env[@"T3CODE_HOME"] = self.t3HomeDir;
  env[@"T3CODE_PORT"] = [NSString stringWithFormat:@"%u", self.serverPort];
  env[@"T3CODE_HOST"] = bindHost;
  env[@"T3CODE_TAILSCALE_SERVE"] = self.tailscaleServeEnabled ? @"true" : @"false";
  env[@"T3CODE_TAILSCALE_SERVE_PORT"] = [NSString stringWithFormat:@"%u", servePort];
  [env removeObjectForKey:@"PORT"];
  [env removeObjectForKey:@"ELECTRON_RUN_AS_NODE"];
  task.environment = env;

  NSPipe *stdinPipe = [NSPipe pipe];
  task.standardInput = stdinPipe;

  NSString *logPath = [self.t3HomeDir stringByAppendingPathComponent:@"desktop-server.log"];
  [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
  NSFileHandle *logHandle = [NSFileHandle fileHandleForWritingAtPath:logPath];
  [logHandle seekToEndOfFile];
  task.standardOutput = logHandle;
  task.standardError = logHandle;

  NSError *err = nil;
  if (![task launchAndReturnError:&err]) {
    fprintf(stderr, "[t3-desktop] failed to launch real server: %s\n",
            err.localizedDescription.UTF8String);
    return NO;
  }
  self.serverTask = task;

  // Deliver one-time DesktopBackendBootstrap JSON envelope on fd 0 (stdin) and close EOF
  NSString *line = [bootstrapJson stringByAppendingString:@"\n"];
  NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
  @try {
    [stdinPipe.fileHandleForWriting writeData:lineData];
    [stdinPipe.fileHandleForWriting closeFile];
  } @catch (NSException *ex) {
    fprintf(stderr, "[t3-desktop] bootstrap write error: %s\n", ex.reason.UTF8String);
  }

  // Wait for real apps/server readiness (/.well-known/t3/environment)
  NSURL *readyUrl = [NSURL URLWithString:
      [NSString stringWithFormat:@"http://127.0.0.1:%u/.well-known/t3/environment", self.serverPort]];
  [self hostLog:[NSString stringWithFormat:@"waiting for server %@ (pid=%d)",
                          readyUrl.absoluteString, task.processIdentifier]];
  NSError *lastProbeErr = nil;
  for (int i = 0; i < 200; i++) {
    if (!task.isRunning) {
      [self hostLog:[NSString stringWithFormat:@"server exited prematurely (code %d)", task.terminationStatus]];
      return NO;
    }
    NSError *probeErr = nil;
    NSData *probe = [NSData dataWithContentsOfURL:readyUrl options:NSDataReadingUncached error:&probeErr];
    if (probe != nil && probe.length > 0) {
      [self hostLog:[NSString stringWithFormat:@"server ready after %d polls (%lu bytes)",
                              i + 1, (unsigned long)probe.length]];
      [self ensureBearerAccessToken];
      return YES;
    }
    lastProbeErr = probeErr;
    usleep(100000);
  }
  [self hostLog:[NSString stringWithFormat:@"timed out waiting for server at %@ (lastErr=%@)",
                          readyUrl.absoluteString, lastProbeErr.localizedDescription ?: @"none"]];
  return NO;
}

- (NSString *)ensureBearerAccessToken {
  if (self.bearerAccessToken.length > 0) return self.bearerAccessToken;
  if (self.serverPort == 0 || self.bootstrapToken.length == 0) return @"";

  NSURL *tokenUrl = [NSURL URLWithString:
      [NSString stringWithFormat:@"http://127.0.0.1:%u/oauth/token", self.serverPort]];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:tokenUrl];
  req.HTTPMethod = @"POST";
  [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
  NSString *body = [NSString stringWithFormat:
      @"grant_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Agrant-type%%3Atoken-exchange"
       "&subject_token=%@"
       "&subject_token_type=urn%%3At3%%3Aparams%%3Aoauth%%3Atoken-type%%3Aenvironment-bootstrap"
       "&requested_token_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Atoken-type%%3Aaccess_token"
       "&client_label=N3+Code+Desktop"
       "&client_device_type=desktop",
      self.bootstrapToken];
  req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
  req.timeoutInterval = 10.0;

  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block NSData *respData = nil;
  __block NSInteger statusCode = 0;
  __block NSError *respErr = nil;

  NSURLSessionDataTask *dataTask = [[NSURLSession sharedSession]
      dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
          respData = data;
          respErr = error;
          if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
          }
          dispatch_semaphore_signal(sem);
        }];
  [dataTask resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)));

  if (statusCode == 200 && respData.length > 0) {
    id json = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    if ([json isKindOfClass:[NSDictionary class]]) {
      NSString *tok = json[@"access_token"];
      if ([tok isKindOfClass:[NSString class]] && tok.length > 0) {
        self.bearerAccessToken = tok;
        [self hostLog:@"exchanged desktop bootstrap token for bearer access token"];
        return tok;
      }
    }
  }
  [self hostLog:[NSString stringWithFormat:@"bearer token exchange failed (status=%ld err=%@)",
                          (long)statusCode, respErr.localizedDescription ?: @"none"]];
  return @"";
}

- (NSString *)buildDesktopBridgeUserScript {
  NSString *localeId = [[NSLocale currentLocale] localeIdentifier] ?: @"en_US";
  localeId = [localeId stringByReplacingOccurrencesOfString:@"_" withString:@"-"];

  NSString *httpBase = [NSString stringWithFormat:@"http://127.0.0.1:%u", self.serverPort];
  NSString *wsBase = [NSString stringWithFormat:@"ws://127.0.0.1:%u", self.serverPort];
  NSString *tok = self.bootstrapToken ?: @"";
  NSString *appVer = [self appShortVersionString];
  NSString *updateChannel = [appVer containsString:@"nightly"] ? @"nightly" : @"latest";

  return [NSString stringWithFormat:
    @"window.__SCRIPTC_PLATFORM__ = 'macOS native';\n"
    @"  window.__T3_NATIVE_HOST__ = true;\n"
    @"(function(){\n"
    @"  function postLog(level, msg) {\n"
    @"    try { window.webkit.messageHandlers.scriptc.postMessage(JSON.stringify({ id: 0, op: 'debug.log', payload: level + ': ' + String(msg) })); } catch (e) {}\n"
    @"  }\n"
    @"  window.addEventListener('error', function(e) {\n"
    @"    postLog('ERROR', (e && e.message ? e.message : String(e)) + ' @ ' + (e && e.filename ? e.filename + ':' + e.lineno + ':' + e.colno : '') + (e && e.error && e.error.stack ? '\\n' + e.error.stack : ''));\n"
    @"  });\n"
    @"  window.addEventListener('unhandledrejection', function(e) {\n"
    @"    var r = e && e.reason;\n"
    @"    postLog('REJECTION', (r && r.stack) ? r.stack : String(r));\n"
    @"  });\n"
    @"  var origErr = console.error;\n"
    @"  console.error = function() {\n"
    @"    try { postLog('CONSOLE.ERROR', Array.prototype.slice.call(arguments).map(function(a){ try { return typeof a === 'object' ? JSON.stringify(a) : String(a); } catch(_) { return String(a); } }).join(' ')); } catch(e) {}\n"
    @"    return origErr.apply(console, arguments);\n"
    @"  };\n"
    @"  var reqSeq = 1;\n"
    @"  var pending = new Map();\n"
    @"  var stateListeners = new Set();\n"
    @"  var pointerListeners = new Set();\n"
    @"  var openLinkListeners = new Set();\n"
    @"  var findResultListeners = new Set();\n"
    @"  var voiceListeners = new Set();\n"
    @"  var recordingInputListeners = new Set();\n"
    @"  var fullscreenListeners = new Set();\n"
    @"  var menuActionListeners = new Set();\n"
    @"  var isWindowFullscreen = false;\n"
    @"  var currentWindowZoom = 1;\n"
    @"  var tabStates = new Map();\n"
    @"  var noopUnsub = function(){ return function(){}; };\n"
    @"  var bootstrapList = [%@];\n"
    @"  var bootstrapToken = %@;\n"
    @"  function invokeNative(op, payload) {\n"
    @"    return new Promise(function(resolve){\n"
    @"      var id = reqSeq++;\n"
    @"      pending.set(id, resolve);\n"
    @"      try {\n"
    @"        window.webkit.messageHandlers.scriptc.postMessage(JSON.stringify({ id: id, op: op, payload: payload }));\n"
    @"      } catch (e) {\n"
    @"        pending.delete(id);\n"
    @"        resolve({ ok: false, error: String(e) });\n"
    @"      }\n"
    @"    });\n"
    @"  }\n"
    @"  window.__scriptcNativeReply = function(msg){\n"
    @"    if (!msg) return;\n"
    @"    var r = pending.get(msg.id);\n"
    @"    if (r) { pending.delete(msg.id); r(msg); }\n"
    @"  };\n"
    @"  function defaultTabState(tabId){\n"
    @"    var cur = tabStates.get(tabId);\n"
    @"    if (cur) return cur;\n"
    @"    cur = {\n"
    @"      tabId: tabId, webContentsId: 1,\n"
    @"      navStatus: { kind: 'Idle' },\n"
    @"      canGoBack: false, canGoForward: false,\n"
    @"      zoomFactor: 1, pictureInPicture: false,\n"
    @"      colorScheme: 'system', audioMuted: false, audible: false,\n"
    @"      controller: 'human', capturing: false, viewerSize: null,\n"
    @"      updatedAt: new Date().toISOString()\n"
    @"    };\n"
    @"    tabStates.set(tabId, cur);\n"
    @"    return cur;\n"
    @"  }\n"
    @"  function emitTabState(tabId, next){\n"
    @"    tabStates.set(tabId, next);\n"
    @"    stateListeners.forEach(function(fn){ try { fn(tabId, next); } catch(e){} });\n"
    @"  }\n"
    @"  window.__scriptcNativeEvent = function(evt){\n"
    @"    if (!evt) return;\n"
    @"    if (evt.type === 'window:fullscreen' && evt.data) {\n"
    @"      isWindowFullscreen = Boolean(evt.data.fullscreen);\n"
    @"      fullscreenListeners.forEach(function(fn){ try { fn(isWindowFullscreen); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'window:zoom' && evt.data && typeof evt.data.zoomFactor === 'number') {\n"
    @"      currentWindowZoom = evt.data.zoomFactor;\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'menu:action' && evt.data && typeof evt.data.action === 'string') {\n"
    @"      menuActionListeners.forEach(function(fn){ try { fn(evt.data.action); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:pointer' && evt.data) {\n"
    @"      pointerListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:openLink' && evt.data) {\n"
    @"      openLinkListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:findResult' && evt.data) {\n"
    @"      findResultListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:voice' && evt.data) {\n"
    @"      voiceListeners.forEach(function(fn){ try { fn(evt.data.tabId, evt.data.event); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:recordingInput' && evt.data) {\n"
    @"      recordingInputListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type !== 'webview:state' || !evt.data) return;\n"
    @"    var d = evt.data;\n"
    @"    var tabId = String(d.id || 'default');\n"
    @"    var prev = defaultTabState(tabId);\n"
    @"    var url = String(d.url || '');\n"
    @"    var title = String(d.title || url || 'Browser');\n"
    @"    var navStatus;\n"
    @"    if (d.error) {\n"
    @"      navStatus = { kind: 'LoadFailed', url: url || 'about:blank', title: title, code: Number(d.code || -1), description: String(d.error) };\n"
    @"    } else if (!url || url === 'about:blank') {\n"
    @"      navStatus = { kind: 'Idle' };\n"
    @"    } else if (d.loading) {\n"
    @"      navStatus = { kind: 'Loading', url: url, title: title };\n"
    @"    } else {\n"
    @"      navStatus = { kind: 'Success', url: url, title: title };\n"
    @"    }\n"
    @"    var next = Object.assign({}, prev, {\n"
    @"      navStatus: navStatus,\n"
    @"      canGoBack: Boolean(d.canGoBack),\n"
    @"      canGoForward: Boolean(d.canGoForward),\n"
    @"      updatedAt: new Date().toISOString()\n"
    @"    });\n"
    @"    if (d.favicon && d.favicon.dataUrl) next.favicon = d.favicon;\n"
    @"    emitTabState(tabId, next);\n"
    @"  };\n"
    @"  window.__t3NativeSyncPreviewRect = function(tabId, rect, initialUrl){\n"
    @"    var payload = { id: tabId, rect: rect };\n"
    @"    if (initialUrl && initialUrl !== 'about:blank') payload.url = initialUrl;\n"
    @"    return invokeNative('webview.open', JSON.stringify(payload));\n"
    @"  };\n"
    @"  window.__t3NativeEvalPreview = async function(tabId, script){\n"
    @"    var r = await invokeNative('webview.eval', JSON.stringify({ id: tabId, script: String(script || '') }));\n"
    @"    if (!r || !r.ok) throw new Error((r && r.error) || 'eval failed');\n"
    @"    return r.result || '';\n"
    @"  };\n"
    @"  function base64ToUint8Array(b64){\n"
    @"    var bin = atob(b64 || '');\n"
    @"    var out = new Uint8Array(bin.length);\n"
    @"    for (var i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);\n"
    @"    return out;\n"
    @"  }\n"
    @"  function uint8ArrayToBase64(bytes){\n"
    @"    var arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);\n"
    @"    var chunks = [];\n"
    @"    for (var i = 0; i < arr.length; i += 8192) {\n"
    @"      chunks.push(String.fromCharCode.apply(null, arr.subarray(i, i + 8192)));\n"
    @"    }\n"
    @"    return btoa(chunks.join(''));\n"
    @"  }\n"
    @"  var preview = {\n"
    @"    setForwardedShortcuts: async function(){},\n"
    @"    createTab: async function(tabId){ emitTabState(tabId, defaultTabState(tabId)); },\n"
    @"    closeTab: async function(tabId){ tabStates.delete(tabId); await invokeNative('webview.close', String(tabId)); },\n"
    @"    registerWebview: async function(){},\n"
    @"    navigate: async function(tabId, url){\n"
    @"      var norm = await invokeNative('core.normalizeUrl', String(url || ''));\n"
    @"      var target = (norm && norm.ok && norm.result) ? String(norm.result) : String(url || 'about:blank');\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { navStatus: target === 'about:blank' ? { kind: 'Idle' } : { kind: 'Loading', url: target, title: target }, updatedAt: new Date().toISOString() }));\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'navigate', url: target }));\n"
    @"    },\n"
    @"    goBack: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'back' })); },\n"
    @"    goForward: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'forward' })); },\n"
    @"    refresh: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'reload' })); },\n"
    @"    hardReload: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'hardReload' })); },\n"
    @"    stopLoading: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'stop' })); },\n"
    @"    zoomIn: async function(tabId){\n"
    @"      var prev = defaultTabState(tabId); var z = Math.min(3, Math.round((prev.zoomFactor + 0.1) * 100) / 100);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: z }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: z, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    zoomOut: async function(tabId){\n"
    @"      var prev = defaultTabState(tabId); var z = Math.max(0.25, Math.round((prev.zoomFactor - 0.1) * 100) / 100);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: z }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: z, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    resetZoom: async function(tabId){\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: 1 }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: 1, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    setZoomFactor: async function(tabId, z){\n"
    @"      var prev = defaultTabState(tabId); var n = Number(z || 1);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: n }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: n, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    setColorScheme: async function(tabId, cs){\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'colorScheme', colorScheme: cs }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { colorScheme: cs, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    setAudioMuted: async function(tabId, muted){\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'audioMuted', muted: Boolean(muted) }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { audioMuted: Boolean(muted), updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    findInPage: async function(tabId, text, options){\n"
    @"      await invokeNative('preview.findInPage', JSON.stringify({ tabId: tabId, text: String(text || ''), options: options || { forward: true, newSession: true } }));\n"
    @"    },\n"
    @"    stopFindInPage: async function(tabId){\n"
    @"      await invokeNative('preview.stopFindInPage', String(tabId || ''));\n"
    @"    },\n"
    @"    setShown: async function(tabId, shown){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'shown', visible: Boolean(shown) })); },\n"
    @"    setCaptureDrawn: async function(){},\n"
    @"    openDevTools: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'devtools' })); },\n"
    @"    clearCookies: async function(){ await invokeNative('preview.clearCookies', ''); },\n"
    @"    clearCache: async function(){ await invokeNative('preview.clearCache', ''); },\n"
    @"    getPreviewConfig: async function(){ return { partition: 'persist:t3-native', webPreferences: '', preloadUrl: 'wkwebview://t3-preview-guest' }; },\n"
    @"    onTunnelAccessRequest: noopUnsub,\n"
    @"    resolveTunnelAccess: async function(){},\n"
    @"    forwardPort: async function(envId, port){ return { environmentId: envId, remotePort: port, localPort: port, url: 'http://127.0.0.1:' + port }; },\n"
    @"    stopPortForward: async function(){},\n"
    @"    listPortForwards: async function(){ return []; },\n"
    @"    sharesLoopback: async function(){ return true; },\n"
    @"    onPortForwards: noopUnsub,\n"
    @"    listBrowserImportSources: async function(){ return []; },\n"
    @"    importBrowserCookies: async function(){ return { importedCount: 0, skippedCount: 0 }; },\n"
    @"    setAnnotationTheme: async function(theme){ await invokeNative('preview.setAnnotationTheme', JSON.stringify(theme || null)); },\n"
    @"    setAnnotationSendEnabled: async function(tabId, enabled){ await invokeNative('preview.setAnnotationSendEnabled', JSON.stringify({ tabId: tabId, enabled: Boolean(enabled) })); },\n"
    @"    annotationVoice: {\n"
    @"      onEvent: function(fn){ voiceListeners.add(fn); return function(){ voiceListeners.delete(fn); }; },\n"
    @"      update: async function(state){ await invokeNative('preview.updateAnnotationVoice', JSON.stringify(state || null)); }\n"
    @"    },\n"
    @"    pickElement: async function(tabId, voice){\n"
    @"      var r = await invokeNative('preview.pickElement', JSON.stringify({ tabId: tabId, voice: voice || null }));\n"
    @"      if (!r || !r.ok) throw new Error((r && r.error) || 'Element picker unavailable');\n"
    @"      return r.result || null;\n"
    @"    },\n"
    @"    cancelPickElement: async function(tabId){ await invokeNative('preview.cancelPickElement', String(tabId || '')); },\n"
    @"    captureScreenshot: async function(tabId){\n"
    @"      var r = await invokeNative('preview.captureScreenshot', String(tabId || ''));\n"
    @"      if (r && r.ok && r.result) return r.result;\n"
    @"      return { _tag: 'PreviewCaptureFailure', reason: 'capture-failed', message: (r && r.error) || 'Capture failed' };\n"
    @"    },\n"
    @"    revealArtifact: async function(path){ await invokeNative('preview.revealArtifact', String(path || '')); },\n"
    @"    copyArtifactToClipboard: async function(path){ await invokeNative('preview.copyArtifactToClipboard', String(path || '')); },\n"
    @"    readArtifact: async function(artifactId, maxBytes){\n"
    @"      var r = await invokeNative('preview.readArtifact', JSON.stringify({ artifactId: artifactId, maxBytes: Number(maxBytes || 26214400) }));\n"
    @"      if (!r || !r.ok) throw new Error((r && r.error) || 'Failed to read artifact');\n"
    @"      return base64ToUint8Array(r.result || '');\n"
    @"    },\n"
    @"    pictureInPicture: { open: async function(){}, close: async function(){} },\n"
    @"    recording: {\n"
    @"      onInput: function(fn){ recordingInputListeners.add(fn); return function(){ recordingInputListeners.delete(fn); }; },\n"
    @"      startScreencast: async function(){},\n"
    @"      stopScreencast: async function(){},\n"
    @"      save: async function(){ return { id: '', path: '', mimeType: 'video/webm', sizeBytes: 0 }; }\n"
    @"    },\n"
    @"    onStateChange: function(fn){\n"
    @"      stateListeners.add(fn);\n"
    @"      tabStates.forEach(function(st, tid){ try { fn(tid, st); } catch(e){} });\n"
    @"      return function(){ stateListeners.delete(fn); };\n"
    @"    },\n"
    @"    onPointerEvent: function(fn){ pointerListeners.add(fn); return function(){ pointerListeners.delete(fn); }; },\n"
    @"    onOpenLink: function(fn){ openLinkListeners.add(fn); return function(){ openLinkListeners.delete(fn); }; },\n"
    @"    onFindResult: function(fn){ findResultListeners.add(fn); return function(){ findResultListeners.delete(fn); }; }\n"
    @"  };\n"
    @"  var httpBaseUrl = %@;\n"
    @"  var defaultUpdateState = {\n"
    @"    enabled: false,\n"
    @"    status: 'disabled',\n"
    @"    channel: '%@',\n"
    @"    currentVersion: '%@',\n"
    @"    hostArch: 'arm64',\n"
    @"    appArch: 'arm64',\n"
    @"    runningUnderArm64Translation: false,\n"
    @"    availableVersion: null,\n"
    @"    downloadedVersion: null,\n"
    @"    releaseNotes: [],\n"
    @"    omittedReleaseCount: 0,\n"
    @"    downloadPercent: null,\n"
    @"    checkedAt: null,\n"
    @"    message: null,\n"
    @"    errorContext: null,\n"
    @"    canRetry: false\n"
    @"  };\n"
    @"  var defaultCliState = { supported: false, installedPath: null, onPath: false, launcherPath: null };\n"
    @"  var defaultExposureState = {\n"
    @"    mode: 'local-only',\n"
    @"    endpointUrl: null,\n"
    @"    advertisedHost: null,\n"
    @"    tailscaleServeEnabled: false,\n"
    @"    tailscaleServePort: 443\n"
    @"  };\n"
    @"  var defaultWslState = {\n"
    @"    enabled: false,\n"
    @"    distro: null,\n"
    @"    available: false,\n"
    @"    wslOnly: false,\n"
    @"    distros: [],\n"
    @"    preflightError: null\n"
    @"  };\n"
    @"  var defaultSnapShotState = {\n"
    @"    mode: 'unavailable',\n"
    @"    shortcut: { kind: 'both-shift-keys' },\n"
    @"    shortcutRegistered: false,\n"
    @"    shortcutMessage: null,\n"
    @"    message: null\n"
    @"  };\n"
    @"  if (typeof window.queryLocalFonts !== 'function') {\n"
    @"    window.queryLocalFonts = async function(){\n"
    @"      try {\n"
    @"        var r = await invokeNative('system.listFonts', '');\n"
    @"        var list = (r && r.ok && r.result) ? JSON.parse(r.result) : [];\n"
    @"        return Array.isArray(list) ? list.map(function(f){ return { family: String(f) }; }) : [];\n"
    @"      } catch(e) { return []; }\n"
    @"    };\n"
    @"  }\n"
    @"  window.desktopBridge = {\n"
    @"    connectConfig: null,\n"
    @"    getAppBranding: function(){ return { baseName: 'N3 Code', stageLabel: 'Beta', displayName: 'N3 Code (Beta)' }; },\n"
    @"    getRelayTelemetryEnabled: function(){ return false; },\n"
    @"    getPathForFile: function(f){ return (f && f.path) ? String(f.path) : ''; },\n"
    @"    getClientPlatform: function(){ return 'darwin'; },\n"
    @"    setNotificationBadge: async function(){},\n"
    @"    onNotificationBadgeClear: noopUnsub,\n"
    @"    onTrackpadScrollBegin: noopUnsub,\n"
    @"    onTrackpadScrollEnd: noopUnsub,\n"
    @"    revealWindow: async function(){ await invokeNative('window.reveal', ''); },\n"
    @"    allowThreadPopout: async function(){},\n"
    @"    revealThreadPopout: async function(){},\n"
    @"    getSystemLocale: function(){ return '%@'; },\n"
    @"    getPreferredSystemLanguages: function(){ return ['%@']; },\n"
    @"    getLocalEnvironmentBootstraps: function(){ return bootstrapList; },\n"
    @"    getLocalEnvironmentEnabled: function(){ return true; },\n"
    @"    setLocalEnvironmentEnabled: async function(){},\n"
    @"    getLocalEnvironmentBearerToken: async function(){\n"
    @"      var r = await invokeNative('auth.getBearerToken', '');\n"
    @"      if (r && r.ok && r.result) return String(r.result);\n"
    @"      throw new Error((r && r.error) || 'Failed to obtain local bearer token');\n"
    @"    },\n"
    @"    getClientSettings: async function(){\n"
    @"      var r = await invokeNative('storage.read', 'client-settings.json');\n"
    @"      if (r && r.ok && r.result) { try { return JSON.parse(r.result); } catch(e){} }\n"
    @"      return null;\n"
    @"    },\n"
    @"    setClientSettings: async function(s){ await invokeNative('storage.write', JSON.stringify({ file: 'client-settings.json', content: JSON.stringify(s) })); },\n"
    @"    getConnectionCatalog: async function(){\n"
    @"      var r = await invokeNative('storage.read', 'connection-catalog.json');\n"
    @"      return (r && r.ok && r.result) ? String(r.result) : null;\n"
    @"    },\n"
    @"    setConnectionCatalog: async function(c){ var r = await invokeNative('storage.write', JSON.stringify({ file: 'connection-catalog.json', content: String(c) })); return Boolean(r && r.ok); },\n"
    @"    discoverSshHosts: async function(){ return []; },\n"
    @"    resolveSshHost: async function(a){ return { alias: a, hostname: a, username: null, port: null }; },\n"
    @"    requestSnapShotPermissions: async function(){},\n"
    @"    getSnapShotState: async function(){ return defaultSnapShotState; },\n"
    @"    setupSnapShot: async function(){},\n"
    @"    previewSnapShotConfig: async function(){ return null; },\n"
    @"    applySnapShotConfig: async function(){ return { backupPath: null, warning: null }; },\n"
    @"    checkSnapShotShortcut: async function(){ return { available: true, message: null }; },\n"
    @"    setSnapShotShortcutSuppressed: async function(){},\n"
    @"    listPendingSnapShots: async function(){ return []; },\n"
    @"    readSnapShot: async function(){ return null; },\n"
    @"    setSnapShotAnimationDestination: async function(){},\n"
    @"    dismissSnapShotAnimation: async function(){},\n"
    @"    acknowledgeSnapShot: async function(){},\n"
    @"    ensureSshEnvironment: async function(){ throw new Error('SSH not configured'); },\n"
    @"    releaseSshTunnelClaim: async function(){},\n"
    @"    disconnectSshEnvironment: async function(){},\n"
    @"    fetchSshEnvironmentDescriptor: async function(){ throw new Error('SSH not configured'); },\n"
    @"    bootstrapSshBearerSession: async function(){ throw new Error('SSH not configured'); },\n"
    @"    fetchSshSessionState: async function(){ throw new Error('SSH not configured'); },\n"
    @"    onSshPasswordPrompt: noopUnsub,\n"
    @"    onSshPasswordPromptSettled: noopUnsub,\n"
    @"    resolveSshPasswordPrompt: async function(){},\n"
    @"    getServerExposureState: async function(){\n"
    @"      var r = await invokeNative('server.getExposureState', '');\n"
    @"      if (r && r.ok && r.result) { try { return JSON.parse(r.result); } catch(e){} }\n"
    @"      return defaultExposureState;\n"
    @"    },\n"
    @"    setServerExposureMode: async function(m){\n"
    @"      var r = await invokeNative('server.setExposureMode', String(m || 'local-only'));\n"
    @"      if (!r || !r.ok) throw new Error((r && r.error) || 'Failed to update network exposure');\n"
    @"      return JSON.parse(r.result);\n"
    @"    },\n"
    @"    setTailscaleServeEnabled: async function(inp){\n"
    @"      var r = await invokeNative('server.setTailscaleServe', JSON.stringify(inp || {}));\n"
    @"      if (!r || !r.ok) throw new Error((r && r.error) || 'Failed to update Tailscale HTTPS');\n"
    @"      return JSON.parse(r.result);\n"
    @"    },\n"
    @"    getAdvertisedEndpoints: async function(){\n"
    @"      var r = await invokeNative('server.getAdvertisedEndpoints', '');\n"
    @"      if (r && r.ok && r.result) { try { return JSON.parse(r.result); } catch(e){} }\n"
    @"      return [];\n"
    @"    },\n"
    @"    getWslState: async function(){ return defaultWslState; },\n"
    @"    setWslBackendEnabled: async function(){ return defaultWslState; },\n"
    @"    setWslDistro: async function(){ return defaultWslState; },\n"
    @"    setWslOnly: async function(){ return defaultWslState; },\n"
    @"    pickFolder: async function(opts){\n"
    @"      var r = await invokeNative('dialog.pickFolder', JSON.stringify(opts || {}));\n"
    @"      return (r && r.ok && r.result) ? String(r.result) : null;\n"
    @"    },\n"
    @"    toLocalBackendPath: async function(_b, p){ return p; },\n"
    @"    pickProjectFavicon: async function(){ return null; },\n"
    @"    pickThemeFiles: async function(){ return null; },\n"
    @"    setTheme: async function(){},\n"
    @"    showContextMenu: async function(items, position, source){\n"
    @"      var r = await invokeNative('menu.showContextMenu', JSON.stringify({ items: Array.isArray(items) ? items : [], position: position || null, source: source || null }));\n"
    @"      return (r && r.ok && typeof r.result === 'string' && r.result.length > 0) ? r.result : null;\n"
    @"    },\n"
    @"    receiveProviderAuthCallback: async function(){ throw new Error('OAuth callback unavailable'); },\n"
    @"    cancelProviderAuthCallback: async function(){},\n"
    @"    startFileDrag: async function(){ return false; },\n"
    @"    openExternal: async function(url){ var r = await invokeNative('shell.openExternal', String(url || '')); return Boolean(r && r.ok); },\n"
    @"    readMedia: async function(){ return null; },\n"
    @"    writeClipboardPng: async function(png){ await invokeNative('clipboard.writePng', uint8ArrayToBase64(png)); },\n"
    @"    openSystemSettings: async function(){ return false; },\n"
    @"    checkSystemPermission: async function(){ return true; },\n"
    @"    probeRemoteEditors: async function(){ return ['vscode', 'cursor', 'zed']; },\n"
    @"    pasteAsText: async function(){ await invokeNative('edit.pasteAsText', ''); },\n"
    @"    onMenuAction: function(fn){ menuActionListeners.add(fn); return function(){ menuActionListeners.delete(fn); }; },\n"
    @"    onSnapShotEvent: noopUnsub,\n"
    @"    onQuitShortcut: noopUnsub,\n"
    @"    getWindowFullscreenState: function(){ return isWindowFullscreen; },\n"
    @"    onWindowFullscreenStateChange: function(fn){ fullscreenListeners.add(fn); return function(){ fullscreenListeners.delete(fn); }; },\n"
    @"    getWindowZoomFactor: function(){ return currentWindowZoom; },\n"
    @"    getUpdateState: async function(){ return defaultUpdateState; },\n"
    @"    setUpdateChannel: async function(c){ return Object.assign({}, defaultUpdateState, { channel: c || 'latest' }); },\n"
    @"    checkForUpdate: async function(){ return { checked: false, state: defaultUpdateState }; },\n"
    @"    downloadUpdate: async function(){ return { accepted: false, completed: false, state: defaultUpdateState }; },\n"
    @"    installUpdate: async function(){ return { accepted: false, completed: false, state: defaultUpdateState }; },\n"
    @"    onUpdateState: noopUnsub,\n"
    @"    cliCommand: { getState: async function(){ return defaultCliState; }, install: async function(){ return defaultCliState; }, uninstall: async function(){ return defaultCliState; }, addToPath: async function(){ return defaultCliState; } },\n"
    @"    webLinks: { setReady: async function(){}, onOpen: noopUnsub },\n"
    @"    appActivation: { setReady: async function(){}, complete: async function(){}, onRequest: noopUnsub },\n"
    @"    preview: preview\n"
    @"  };\n"
    @"  function isInDragRegion(target) {\n"
    @"    if (!target || target.nodeType !== 1) return false;\n"
    @"    if (target.closest('button, a, input, textarea, select, [role=\"button\"], [role=\"menuitem\"], [role=\"tab\"], [contenteditable], [data-drag-region-clipped-no-drag]')) return false;\n"
    @"    var el = target;\n"
    @"    while (el && el !== document.documentElement) {\n"
    @"      var ar = getComputedStyle(el).getPropertyValue('-webkit-app-region').trim();\n"
    @"      if (ar === 'no-drag') return false;\n"
    @"      if (ar === 'drag' || (el.classList && el.classList.contains('drag-region'))) return true;\n"
    @"      el = el.parentElement;\n"
    @"    }\n"
    @"    return false;\n"
    @"  }\n"
    @"  document.addEventListener('mousedown', function(e) {\n"
    @"    if (e.button !== 0 || e.detail > 1) return;\n"
    @"    if (isInDragRegion(e.target)) {\n"
    @"      invokeNative('window.startDrag', '');\n"
    @"    }\n"
    @"  }, true);\n"
    @"  document.addEventListener('dblclick', function(e) {\n"
    @"    if (e.button !== 0) return;\n"
    @"    if (isInDragRegion(e.target)) {\n"
    @"      invokeNative('window.doubleClickTitlebar', '');\n"
    @"    }\n"
    @"  }, true);\n"
    @"})();\n",
    self.serverPort > 0
      ? [NSString stringWithFormat:@"{ id: 'primary', label: 'Local', httpBaseUrl: '%@', wsBaseUrl: '%@', bootstrapToken: '%@' }", httpBase, wsBase, tok]
      : @"",
    [NSString stringWithFormat:@"'%@'", tok],
    [NSString stringWithFormat:@"'%@'", httpBase],
    updateChannel,
    appVer,
    localeId,
    localeId];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  self.childWebViews = [NSMutableDictionary dictionary];
  self.pendingPickReqIds = [NSMutableDictionary dictionary];
  self.annotationSendEnabled = [NSMutableDictionary dictionary];
  self.artifactPaths = [NSMutableDictionary dictionary];
  self.artifactOrder = [NSMutableArray array];
  self.findOrdinals = [NSMutableDictionary dictionary];
  self.customFrontendWatchFd = -1;
  self.t3HomeDir = resolveT3HomeDir();
  [self loadDesktopSettings];
  self.previewGuestScript = loadPreviewGuestScript(loadRuntimeHints());
  [self hostLog:[NSString stringWithFormat:@"preview-guest.js loaded (%lu bytes)",
                          (unsigned long)self.previewGuestScript.length]];

  const char *devUrlEnv = getenv("T3CODE_DEV_URL") ?: getenv("VITE_DEV_SERVER_URL");
  self.devUrl = (devUrlEnv && devUrlEnv[0]) ? [NSString stringWithUTF8String:devUrlEnv] : nil;
  [self setupMainMenu];

  // Always start the real untouched apps/server unless T3CODE_SKIP_SERVER=1
  const char *skipServer = getenv("T3CODE_SKIP_SERVER");
  if (!(skipServer && strcmp(skipServer, "1") == 0)) {
    [self startRealServer];
  }

  WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
  self.customFrontendSchemeHandler = [[T3CustomFrontendSchemeHandler alloc] init];
  [cfg setURLSchemeHandler:self.customFrontendSchemeHandler forURLScheme:@"t3code"];
  @try {
    [cfg.preferences setValue:@YES forKey:@"developerExtrasEnabled"];
  } @catch (NSException *ex) {
    (void)ex;
  }
  WKUserContentController *ucc = cfg.userContentController;
  [ucc addScriptMessageHandler:self name:@"scriptc"];

  WKUserScript *bridgeScript = [[WKUserScript alloc]
        initWithSource:[self buildDesktopBridgeUserScript]
         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:YES];
  [ucc addUserScript:bridgeScript];

  NSRect frame = NSMakeRect(0, 0, 1380, 880);
  NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                            NSWindowStyleMaskFullSizeContentView;
  self.window = [[NSWindow alloc] initWithContentRect:frame
                                            styleMask:style
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
  self.window.title = @"N3 Code";
  self.window.titleVisibility = NSWindowTitleHidden;
  self.window.titlebarAppearsTransparent = YES;
  self.window.movableByWindowBackground = NO;
  self.window.backgroundColor = [NSColor blackColor];
  self.window.delegate = self;

  // Unified transparent toolbar expands the native titlebar container to 52pt so
  // inset traffic lights sit vertically centered inside --workspace-topbar-height without clipping.
  NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"T3CodeTitlebar"];
  self.window.toolbar = toolbar;
  if (@available(macOS 11.0, *)) {
    self.window.toolbarStyle = NSWindowToolbarStyleUnified;
  }

  [self.window center];
  self.window.contentView.wantsLayer = YES;

  self.webView = [[T3WebView alloc] initWithFrame:self.window.contentView.bounds configuration:cfg];
  self.webView.zoomActionTarget = self;
  if (@available(macOS 13.3, *)) {
    self.webView.inspectable = YES;
  }
  self.webView.navigationDelegate = self;
  self.webView.UIDelegate = self;
  self.webView.wantsLayer = YES;
  self.webView.layer.zPosition = 0;
  self.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [self.window.contentView addSubview:self.webView];

  if (![self loadConfiguredCustomFrontendIfValid]) {
    NSURL *targetUrl = [self defaultFrontendUrl];
    [self hostLog:[NSString stringWithFormat:@"loading targetUrl=%@", targetUrl.absoluteString ?: @"(null)"]];
    if (targetUrl) {
      [self.webView loadRequest:[NSURLRequest requestWithURL:targetUrl]];
    }
  }
  [self.window makeKeyAndOrderFront:nil];
  [self syncMacosWindowButtons];
  [NSApp activateIgnoringOtherApps:YES];

  if (getenv("T3CODE_DIAG") != NULL) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [self.webView evaluateJavaScript:
        @"JSON.stringify({ href: location.href, title: document.title, rootLen: (document.getElementById('root') && document.getElementById('root').innerHTML.length) || 0, textLen: (document.body && document.body.innerText.trim().length) || 0, bg: getComputedStyle(document.body).backgroundColor, textSample: (document.body && document.body.innerText.trim().slice(0, 200)) || '' })"
                     completionHandler:^(id res, NSError *err) {
                       [self hostLog:[NSString stringWithFormat:@"dom@4s res=%@ err=%@",
                                               res ?: @"(null)",
                                               err.localizedDescription ?: @"(none)"]];
                     }];
    });
  }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  [self stopWatchingCustomFrontendDirectory];
  if (self.serverTask != nil && self.serverTask.isRunning) {
    NSTask *task = self.serverTask;
    [task terminate];
    // Mirrors restartRealServer's grace period: never leave the bundled server orphaned on quit.
    for (int i = 0; i < 30 && task.isRunning; i++) {
      usleep(100000);
    }
    if (task.isRunning) {
      kill(task.processIdentifier, SIGKILL);
    }
  }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  (void)sender;
  return YES;
}

/* ── Native Child WKWebView Browser Previews ────────────────────────────── */

- (void)emitEvent:(NSString *)type data:(NSDictionary *)data {
  NSDictionary *evt = @{ @"type": type, @"data": data ?: @{} };
  NSData *json = [NSJSONSerialization dataWithJSONObject:evt options:0 error:nil];
  if (!json) return;
  NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  NSString *js = [NSString stringWithFormat:@"window.__scriptcNativeEvent && window.__scriptcNativeEvent(%@);", str];
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.webView evaluateJavaScript:js completionHandler:nil];
  });
}

- (NSRect)cocoaRectFromDom:(NSDictionary *)r {
  CGFloat viewW = self.webView.frame.size.width;
  CGFloat viewH = self.webView.frame.size.height;
  CGFloat vw = [r[@"vw"] doubleValue];
  CGFloat vh = [r[@"vh"] doubleValue];
  CGFloat sx = (vw > 0) ? (viewW / vw) : 1.0;
  CGFloat sy = (vh > 0) ? (viewH / vh) : 1.0;
  CGFloat x = [r[@"x"] doubleValue] * sx;
  CGFloat y = [r[@"y"] doubleValue] * sy;
  CGFloat w = [r[@"width"] doubleValue] * sx;
  CGFloat h = [r[@"height"] doubleValue] * sy;
  return NSMakeRect(x, viewH - y - h, w > 1 ? w : 1, h > 1 ? h : 1);
}

- (NSString *)idForChildWebView:(WKWebView *)wv {
  for (NSString *key in self.childWebViews) {
    if (self.childWebViews[key].webView == wv) return key;
  }
  return nil;
}

- (void)emitChildState:(WKWebView *)wv id:(NSString *)wvId loading:(BOOL)loading {
  [self emitEvent:@"webview:state"
             data:@{
               @"id": wvId ?: @"default",
               @"url": wv.URL.absoluteString ?: @"",
               @"title": wv.title ?: @"",
               @"canGoBack": @(wv.canGoBack),
               @"canGoForward": @(wv.canGoForward),
               @"loading": @(loading),
             }];
}

- (void)sendToChild:(NSString *)tabId channel:(NSString *)channel args:(NSArray *)args {
  ChildWebViewRecord *rec = self.childWebViews[tabId];
  if (!rec || !rec.webView) return;
  NSMutableArray *all = [NSMutableArray arrayWithObject:channel ?: @""];
  if (args) [all addObjectsFromArray:args];
  NSData *json = [NSJSONSerialization dataWithJSONObject:all options:0 error:nil];
  if (!json) return;
  NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  NSString *js = [NSString stringWithFormat:@"window.__t3GuestReceive && window.__t3GuestReceive.apply(null, %@);", str];
  dispatch_async(dispatch_get_main_queue(), ^{
    [rec.webView evaluateJavaScript:js completionHandler:nil];
  });
}

- (void)cancelPendingPickForTab:(NSString *)tabId sendCancel:(BOOL)sendCancel {
  NSNumber *reqId = self.pendingPickReqIds[tabId];
  if (reqId) {
    [self.pendingPickReqIds removeObjectForKey:tabId];
    [self sendReply:@{ @"id": reqId, @"ok": @YES, @"result": [NSNull null] }];
  }
  if (sendCancel) {
    [self sendToChild:tabId channel:@"preview:cancel-pick" args:@[]];
  }
}

- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
  (void)configuration;
  (void)windowFeatures;
  NSString *wvId = [self idForChildWebView:webView];
  NSString *url = navigationAction.request.URL.absoluteString ?: @"";
  if (wvId && url.length > 0) {
    BOOL bg = (navigationAction.modifierFlags & NSEventModifierFlagCommand) != 0;
    [self emitEvent:@"preview:openLink" data:@{ @"tabId": wvId, @"url": url, @"background": @(bg) }];
  } else if (url.length > 0) {
    [[NSWorkspace sharedWorkspace] openURL:navigationAction.request.URL];
  }
  return nil;
}

- (void)webView:(WKWebView *)webView
    requestMediaCapturePermissionForOrigin:(WKSecurityOrigin *)origin
                          initiatedByFrame:(WKFrameInfo *)frame
                                      type:(WKMediaCaptureType)type
                           decisionHandler:(void (^)(WKPermissionDecision decision))decisionHandler {
  (void)frame;
  BOOL isMainUi = (webView == self.webView);
  BOOL isLoopback = [origin.host isEqualToString:@"127.0.0.1"] ||
                    [origin.host isEqualToString:@"localhost"] ||
                    [origin.host isEqualToString:@"::1"];
  if (isMainUi && isLoopback && type == WKMediaCaptureTypeMicrophone) {
    decisionHandler(WKPermissionDecisionGrant);
    return;
  }
  decisionHandler(WKPermissionDecisionPrompt);
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
  (void)navigation;
  if (webView == self.webView) [self teardownAllChildWebViews];
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
  (void)navigation;
  NSString *wvId = [self idForChildWebView:webView];
  if (wvId) {
    [self cancelPendingPickForTab:wvId sendCancel:NO];
    [self emitChildState:webView id:wvId loading:YES];
  }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
  (void)navigation;
  if (webView == self.webView) {
    [self hostLog:[NSString stringWithFormat:@"didFinishNavigation: %@", webView.URL.absoluteString ?: @"(null)"]];
    [self emitMainWindowZoom];
    if ([self currentCustomFrontendSource].length > 0 && !self.customFrontendActive) {
      NSString *loaded = webView.URL.absoluteString ?: @"";
      BOOL matchesCustom =
          (self.customFrontendDirectory.length > 0 && [loaded hasPrefix:@"t3code://"]) ||
          (self.customFrontendServer.length > 0 && [loaded hasPrefix:self.customFrontendServer]);
      if (matchesCustom) {
        self.customFrontendActive = YES;
        [self setupMainMenu];
      }
    }
    return;
  }
  NSString *wvId = [self idForChildWebView:webView];
  if (!wvId) return;
  [self emitChildState:webView id:wvId loading:NO];
  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (rec && rec.audioMuted) {
    [webView evaluateJavaScript:@"document.querySelectorAll('audio,video').forEach(function(m){m.muted=true;});"
              completionHandler:nil];
  }
  if (self.annotationTheme) {
    [self sendToChild:wvId channel:@"preview:annotation-theme" args:@[ self.annotationTheme ]];
  }
  NSNumber *sendEn = self.annotationSendEnabled[wvId];
  if (sendEn) {
    [self sendToChild:wvId channel:@"preview:annotation-send-enabled" args:@[ sendEn ]];
  }
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
  (void)navigation;
  if (webView == self.webView) {
    [self hostLog:[NSString stringWithFormat:@"didFailNavigation: code=%ld %@ url=%@",
                            (long)error.code,
                            error.localizedDescription ?: @"",
                            webView.URL.absoluteString ?: @"(null)"]];
    if (error.code != NSURLErrorCancelled && [self currentCustomFrontendSource].length > 0 && self.customFrontendActive) {
      self.customFrontendActive = NO;
      [self setupMainMenu];
      NSString *src = [self currentCustomFrontendSource] ?: @"";
      NSString *restoreTitle =
          self.devUrl.length > 0 ? @"Use Default Frontend" : @"Use Bundled Frontend";
      dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = @"Custom frontend failed to load";
        alert.informativeText = [NSString stringWithFormat:@"Could not load %@.\n%@",
                                 src, error.localizedDescription ?: @"Check that the server or build folder is available."];
        [alert addButtonWithTitle:restoreTitle];
        [alert addButtonWithTitle:@"Try Again"];
        [alert addButtonWithTitle:@"Cancel"];
        NSModalResponse resp = [alert runModal];
        if (resp == NSAlertFirstButtonReturn) {
          [self restoreBundledFrontendMenuAction:nil];
        } else if (resp == NSAlertSecondButtonReturn) {
          [self loadConfiguredCustomFrontendIfValid];
        }
      });
    }
    return;
  }
  NSString *wvId = [self idForChildWebView:webView];
  if (!wvId || error.code == NSURLErrorCancelled) return;
  [self emitEvent:@"webview:state"
             data:@{
               @"id": wvId,
               @"url": webView.URL.absoluteString ?: @"",
               @"title": webView.title ?: @"Load failed",
               @"canGoBack": @(webView.canGoBack),
               @"canGoForward": @(webView.canGoForward),
               @"loading": @NO,
               @"code": @(error.code),
               @"error": error.localizedDescription ?: @"Navigation failed",
             }];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  fprintf(stderr, "[t3-webview] webContentProcessDidTerminate (main=%d)\n",
          webView == self.webView ? 1 : 0);
  fflush(stderr);
  if (webView == self.webView) {
    [self teardownAllChildWebViews];
  } else {
    NSString *wvId = [self idForChildWebView:webView];
    if (wvId) {
      [self unmaterializeChildWebView:wvId];
    }
  }
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
  [self webView:webView didFailNavigation:navigation withError:error];
}

// Caps the number of live (materialized) child WKWebViews; the rest stay parked as URL/zoom/
// colorScheme state on their ChildWebViewRecord and re-materialize on next activation.
static const NSUInteger kMaxLiveChildWebViews = 4;

- (ChildWebViewRecord *)childWebViewRecord:(NSString *)wvId createIfMissing:(BOOL)create {
  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (!rec && create) {
    rec = [[ChildWebViewRecord alloc] init];
    rec.colorScheme = @"system";
    rec.zoomFactor = 1.0;
    self.childWebViews[wvId] = rec;
  }
  return rec;
}

- (void)materializeChildWebView:(ChildWebViewRecord *)rec frame:(NSRect)frame {
  if (rec.webView) return;
  NSView *container = [[NSView alloc] initWithFrame:frame];
  container.wantsLayer = YES;
  container.layer.zPosition = 100.0;
  container.layer.cornerRadius = 6.0;
  container.layer.masksToBounds = YES;
  container.autoresizingMask = NSViewNotSizable;

  WKWebViewConfiguration *childCfg = [[WKWebViewConfiguration alloc] init];
  childCfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
  @try {
    [childCfg.preferences setValue:@YES forKey:@"developerExtrasEnabled"];
  } @catch (NSException *ex) {
    (void)ex;
  }
  WKUserContentController *childUcc = childCfg.userContentController;
  [childUcc addScriptMessageHandler:self name:@"t3Guest"];
  if (self.previewGuestScript.length > 0) {
    WKUserScript *guestScript = [[WKUserScript alloc]
          initWithSource:self.previewGuestScript
           injectionTime:WKUserScriptInjectionTimeAtDocumentStart
        forMainFrameOnly:YES];
    [childUcc addUserScript:guestScript];
  }

  WKWebView *child = [[WKWebView alloc] initWithFrame:container.bounds configuration:childCfg];
  child.navigationDelegate = self;
  child.UIDelegate = self;
  if (@available(macOS 13.3, *)) {
    child.inspectable = YES;
  }
  child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  child.pageZoom = rec.zoomFactor > 0 ? rec.zoomFactor : 1.0;
  if ([rec.colorScheme isEqualToString:@"dark"]) {
    child.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  } else if ([rec.colorScheme isEqualToString:@"light"]) {
    child.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
  }
  [container addSubview:child];
  [self.window.contentView addSubview:container positioned:NSWindowAbove relativeTo:self.webView];

  rec.container = container;
  rec.webView = child;
  if (rec.parkedURL.length > 0) {
    NSURL *target = [NSURL URLWithString:rec.parkedURL];
    if (target) [child loadRequest:[NSURLRequest requestWithURL:target]];
  }
}

/** Full WKWebView teardown; does not touch the record itself (callers decide to park or drop it). */
- (void)teardownChildWebView:(WKWebView *)wv {
  [wv stopLoading];
  [wv.configuration.userContentController removeAllUserScripts];
  [wv.configuration.userContentController removeScriptMessageHandlerForName:@"t3Guest"];
  wv.navigationDelegate = nil;
  wv.UIDelegate = nil;
}

- (void)setChildWebView:(WKWebView *)wv mediaPlaybackSuspended:(BOOL)suspended {
  if (!wv) return;
  [wv setAllMediaPlaybackSuspended:suspended completionHandler:^{}];
}

- (void)teardownAllChildWebViews {
  NSArray<NSString *> *allIds = [self.childWebViews.allKeys copy];
  for (NSString *wvId in allIds) {
    [self closeChildWebView:wvId];
  }
}

/** Tears down the live WKWebView but keeps the record (parked URL/zoom/colorScheme) for reopening. */
- (void)unmaterializeChildWebView:(NSString *)wvId {
  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (!rec || !rec.webView) return;
  [self cancelPendingPickForTab:wvId sendCancel:NO];
  rec.parkedURL = rec.webView.URL.absoluteString ?: rec.parkedURL;
  rec.zoomFactor = rec.webView.pageZoom;
  [self teardownChildWebView:rec.webView];
  [rec.container removeFromSuperview];
  rec.webView = nil;
  rec.container = nil;
}

- (void)evictLeastRecentlyActiveHiddenChildWebViewsExcept:(NSString *)keepId {
  NSMutableArray<NSString *> *liveHiddenIds = [NSMutableArray array];
  NSUInteger liveCount = 0;
  for (NSString *key in self.childWebViews) {
    ChildWebViewRecord *rec = self.childWebViews[key];
    if (rec.webView == nil) continue;
    liveCount++;
    if (![key isEqualToString:keepId] && rec.container.hidden) [liveHiddenIds addObject:key];
  }
  if (liveCount <= kMaxLiveChildWebViews) return;
  [liveHiddenIds sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
    CFAbsoluteTime ta = self.childWebViews[a].lastActiveAt;
    CFAbsoluteTime tb = self.childWebViews[b].lastActiveAt;
    return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
  }];
  NSUInteger overBy = liveCount - kMaxLiveChildWebViews;
  for (NSString *wvId in liveHiddenIds) {
    if (overBy == 0) break;
    [self unmaterializeChildWebView:wvId];
    overBy--;
  }
}

- (void)openOrUpdateChildWebView:(NSDictionary *)params {
  NSString *wvId = params[@"id"] ?: @"default";
  NSString *urlStr = params[@"url"];
  NSDictionary *rectDict = params[@"rect"];
  BOOL visible = rectDict[@"visible"] != nil ? [rectDict[@"visible"] boolValue] : YES;
  NSRect nextFrame = [self cocoaRectFromDom:rectDict];

  ChildWebViewRecord *rec = [self childWebViewRecord:wvId createIfMissing:YES];
  if (urlStr.length > 0) rec.parkedURL = urlStr;

  if (!visible) {
    // Not yet (or no longer) shown: keep the tab parked instead of spinning up a hidden WKWebView.
    if (rec.webView) {
      [CATransaction begin];
      [CATransaction setDisableActions:YES];
      rec.container.hidden = YES;
      [CATransaction commit];
      [self setChildWebView:rec.webView mediaPlaybackSuspended:YES];
      if (urlStr.length > 0) {
        NSURL *target = [NSURL URLWithString:urlStr];
        if (target) [rec.webView loadRequest:[NSURLRequest requestWithURL:target]];
      }
      [self evictLeastRecentlyActiveHiddenChildWebViewsExcept:nil];
    }
    return;
  }

  BOOL wasMaterialized = rec.webView != nil;
  BOOL wasHidden = wasMaterialized && rec.container.hidden;
  if (!wasMaterialized) {
    [self materializeChildWebView:rec frame:nextFrame];
  }
  rec.lastActiveAt = CFAbsoluteTimeGetCurrent();

  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  rec.container.hidden = NO;
  if (!NSEqualRects(rec.container.frame, nextFrame)) {
    rec.container.frame = nextFrame;
    rec.webView.frame = rec.container.bounds;
  }
  [CATransaction commit];
  if (wasHidden) [self setChildWebView:rec.webView mediaPlaybackSuspended:NO];

  if (wasMaterialized && urlStr.length > 0) {
    NSURL *target = [NSURL URLWithString:urlStr];
    if (target) [rec.webView loadRequest:[NSURLRequest requestWithURL:target]];
  }

  [self evictLeastRecentlyActiveHiddenChildWebViewsExcept:wvId];
}

- (void)controlChildWebView:(NSDictionary *)params {
  NSString *wvId = params[@"id"] ?: @"default";
  NSString *action = params[@"action"] ?: @"";
  if ([action isEqualToString:@"navigate"] && !self.childWebViews[wvId]) {
    [self openOrUpdateChildWebView:@{
      @"id": wvId,
      @"url": params[@"url"] ?: @"",
      @"rect": @{ @"x": @0, @"y": @0, @"width": @1, @"height": @1, @"vw": @1, @"vh": @1, @"visible": @NO }
    }];
    return;
  }
  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (!rec) return;
  if ([action isEqualToString:@"back"] && rec.webView.canGoBack) [rec.webView goBack];
  else if ([action isEqualToString:@"forward"] && rec.webView.canGoForward) [rec.webView goForward];
  else if ([action isEqualToString:@"reload"]) [rec.webView reload];
  else if ([action isEqualToString:@"hardReload"]) [rec.webView reloadFromOrigin];
  else if ([action isEqualToString:@"stop"]) [rec.webView stopLoading];
  else if ([action isEqualToString:@"shown"]) {
    BOOL vis = [params[@"visible"] boolValue];
    if (vis && !rec.webView) {
      [self materializeChildWebView:rec frame:NSMakeRect(0, 0, 1, 1)];
      [self evictLeastRecentlyActiveHiddenChildWebViewsExcept:wvId];
    }
    if (rec.webView) {
      [CATransaction begin];
      [CATransaction setDisableActions:YES];
      rec.container.hidden = !vis;
      [CATransaction commit];
      [self setChildWebView:rec.webView mediaPlaybackSuspended:!vis];
      if (!vis) [self evictLeastRecentlyActiveHiddenChildWebViewsExcept:nil];
    }
    if (vis) rec.lastActiveAt = CFAbsoluteTimeGetCurrent();
  } else if ([action isEqualToString:@"zoom"]) {
    double z = [params[@"zoomFactor"] doubleValue];
    if (z >= 0.25 && z <= 5.0) {
      rec.zoomFactor = z;
      if (rec.webView) rec.webView.pageZoom = z;
    }
  } else if ([action isEqualToString:@"colorScheme"]) {
    NSString *cs = params[@"colorScheme"] ?: @"system";
    rec.colorScheme = cs;
    if (rec.webView) {
      if ([cs isEqualToString:@"dark"]) {
        rec.webView.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
      } else if ([cs isEqualToString:@"light"]) {
        rec.webView.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
      } else {
        rec.webView.appearance = nil;
      }
    }
  } else if ([action isEqualToString:@"audioMuted"]) {
    BOOL muted = [params[@"muted"] boolValue];
    rec.audioMuted = muted;
    if (rec.webView) {
      NSString *js = muted
          ? @"document.querySelectorAll('audio,video').forEach(function(m){m.muted=true;});"
          : @"document.querySelectorAll('audio,video').forEach(function(m){m.muted=false;});";
      [rec.webView evaluateJavaScript:js completionHandler:nil];
    }
  } else if ([action isEqualToString:@"devtools"]) {
    if (rec.webView) {
      [self toggleWebInspectorForWebView:rec.webView forceShow:YES];
      [self emitChildState:rec.webView id:wvId loading:rec.webView.isLoading];
    }
  } else if ([action isEqualToString:@"navigate"]) {
    NSString *urlStr = params[@"url"] ?: @"";
    rec.parkedURL = urlStr;
    if (rec.webView) {
      NSURL *target = [NSURL URLWithString:urlStr];
      if (target) [rec.webView loadRequest:[NSURLRequest requestWithURL:target]];
    }
  }
}

- (void)closeChildWebView:(NSString *)wvId {
  NSString *key = wvId ?: @"default";
  [self cancelPendingPickForTab:key sendCancel:NO];
  ChildWebViewRecord *rec = self.childWebViews[key];
  if (rec) {
    if (rec.webView) {
      [self teardownChildWebView:rec.webView];
      [rec.container removeFromSuperview];
    }
    [self.childWebViews removeObjectForKey:key];
  }
  [self.annotationSendEnabled removeObjectForKey:key];
  [self.findOrdinals removeObjectForKey:key];
}

/** Caps retained preview-screenshot artifacts; drops the oldest file and its dictionary entry. */
- (void)evictOldPreviewArtifacts {
  static const NSUInteger kMaxPreviewArtifacts = 30;
  while (self.artifactOrder.count > kMaxPreviewArtifacts) {
    NSString *oldestId = self.artifactOrder.firstObject;
    [self.artifactOrder removeObjectAtIndex:0];
    NSString *path = self.artifactPaths[oldestId];
    [self.artifactPaths removeObjectForKey:oldestId];
    if (path.length > 0) {
      [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
  }
}

- (void)handleGuestMessage:(WKScriptMessage *)message {
  NSString *tabId = [self idForChildWebView:message.webView];
  if (!tabId || ![message.body isKindOfClass:[NSString class]]) return;
  NSData *raw = [(NSString *)message.body dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
  if (![msg isKindOfClass:[NSDictionary class]]) return;

  NSString *channel = msg[@"channel"] ?: @"";
  NSArray *args = [msg[@"args"] isKindOfClass:[NSArray class]] ? msg[@"args"] : @[];

  if ([channel isEqualToString:@"preview:pointer-down"]) {
    self.pointerSeq += 1;
    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    [self emitEvent:@"preview:pointer"
               data:@{
                 @"tabId": tabId,
                 @"phase": @"click",
                 @"x": @0,
                 @"y": @0,
                 @"sequence": @(self.pointerSeq),
                 @"createdAt": [iso stringFromDate:[NSDate date]],
               }];
  } else if ([channel isEqualToString:@"preview:human-input"]) {
    NSDictionary *info = (args.count > 0 && [args[0] isKindOfClass:[NSDictionary class]]) ? args[0] : nil;
    if (info && [info[@"kind"] isEqualToString:@"pointer"]) {
      self.pointerSeq += 1;
      NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
      [self emitEvent:@"preview:pointer"
                 data:@{
                   @"tabId": tabId,
                   @"phase": @"click",
                   @"x": info[@"x"] ?: @0,
                   @"y": info[@"y"] ?: @0,
                   @"sequence": @(self.pointerSeq),
                   @"createdAt": [iso stringFromDate:[NSDate date]],
                 }];
    }
  } else if ([channel isEqualToString:@"preview:thumb-press"]) {
    NSString *dir = (args.count > 0 && [args[0] isKindOfClass:[NSString class]]) ? args[0] : @"";
    if ([dir isEqualToString:@"back"] && message.webView.canGoBack) [message.webView goBack];
    else if ([dir isEqualToString:@"forward"] && message.webView.canGoForward) [message.webView goForward];
  } else if ([channel isEqualToString:@"preview:annotation-voice-event"]) {
    if (args.count > 0 && [args[0] isKindOfClass:[NSDictionary class]]) {
      [self emitEvent:@"preview:voice" data:@{ @"tabId": tabId, @"event": args[0] }];
    }
  } else if ([channel isEqualToString:@"preview:recording-input"]) {
    if (args.count > 0 && [args[0] isKindOfClass:[NSDictionary class]]) {
      [self emitEvent:@"preview:recordingInput" data:@{ @"tabId": tabId, @"input": args[0] }];
    }
  } else if ([channel isEqualToString:@"preview:element-picked"]) {
    NSNumber *reqId = self.pendingPickReqIds[tabId];
    if (!reqId) return;
    [self.pendingPickReqIds removeObjectForKey:tabId];

    id payloadObj = args.count > 0 ? args[0] : nil;
    if (![payloadObj isKindOfClass:[NSDictionary class]]) {
      [self sendReply:@{ @"id": reqId, @"ok": @YES, @"result": [NSNull null] }];
      return;
    }

    NSDictionary *payload = (NSDictionary *)payloadObj;
    NSDictionary *cropDict = (args.count > 1 && [args[1] isKindOfClass:[NSDictionary class]]) ? args[1] : nil;
    NSString *reqSub = (args.count > 2 && [args[2] isKindOfClass:[NSString class]]) ? args[2] : @"attach";
    BOOL sendEnabled = [self.annotationSendEnabled[tabId] boolValue];
    NSString *submission = ([reqSub isEqualToString:@"send"] && sendEnabled) ? @"send" : @"attach";

    WKWebView *child = message.webView;
    WKSnapshotConfiguration *snapCfg = [[WKSnapshotConfiguration alloc] init];
    CGRect bounds = child.bounds;
    CGRect cropRect = bounds;
    if (cropDict) {
      CGFloat cx = MAX(0.0, [cropDict[@"x"] doubleValue]);
      CGFloat cy = MAX(0.0, [cropDict[@"y"] doubleValue]);
      CGFloat cw = [cropDict[@"width"] doubleValue];
      CGFloat ch = [cropDict[@"height"] doubleValue];
      if (cw > 1.0 && ch > 1.0) {
        CGFloat clampedW = MIN(cw, MAX(1.0, bounds.size.width - cx));
        CGFloat clampedH = MIN(ch, MAX(1.0, bounds.size.height - cy));
        cropRect = CGRectMake(cx, cy, clampedW, clampedH);
        snapCfg.rect = cropRect;
      }
    }

    [child takeSnapshotWithConfiguration:snapCfg
                       completionHandler:^(NSImage *snapshotImage, NSError *error) {
                         @autoreleasepool {
                           [self sendToChild:tabId channel:@"preview:annotation-captured" args:@[]];
                           NSMutableDictionary *mutablePayload = [payload mutableCopy];
                           NSUInteger imgW = 0, imgH = 0;
                           NSData *png = (!error && snapshotImage)
                               ? pngDataFlattenedOntoWhite(snapshotImage, &imgW, &imgH)
                               : nil;
                           if (png.length > 0) {
                             NSString *dataUrl = [NSString stringWithFormat:@"data:image/png;base64,%@",
                                                  [png base64EncodedStringWithOptions:0]];
                             mutablePayload[@"screenshot"] = @{
                               @"dataUrl": dataUrl,
                               @"width": @(imgW),
                               @"height": @(imgH),
                               @"cropRect": @{
                                 @"x": @(cropRect.origin.x),
                                 @"y": @(cropRect.origin.y),
                                 @"width": @(cropRect.size.width),
                                 @"height": @(cropRect.size.height),
                               },
                             };
                             [self sendReply:@{
                               @"id": reqId,
                               @"ok": @YES,
                               @"result": @{ @"annotation": mutablePayload, @"submission": submission },
                             }];
                           } else {
                             [self sendReply:@{
                               @"id": reqId,
                               @"ok": @YES,
                               @"result": @{
                                 @"annotation": mutablePayload,
                                 @"submission": submission,
                                 @"screenshotFailed": @YES,
                               },
                             }];
                           }
                         }
                       }];
  }
}

/* ── IPC Message Handler ────────────────────────────────────────────────── */

- (void)sendReply:(NSDictionary *)reply {
  @autoreleasepool {
    if (@available(macOS 11.0, *)) {
      [self.webView callAsyncJavaScript:@"window.__scriptcNativeReply(msg);"
                              arguments:@{ @"msg": reply ?: @{} }
                                inFrame:nil
                         inContentWorld:[WKContentWorld pageWorld]
                      completionHandler:nil];
      return;
    }
    NSData *replyData = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
    if (!replyData) return;
    NSString *replyJson = [[NSString alloc] initWithData:replyData encoding:NSUTF8StringEncoding];
    NSString *js = [NSString stringWithFormat:@"window.__scriptcNativeReply(%@);", replyJson];
    [self.webView evaluateJavaScript:js completionHandler:nil];
  }
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
  (void)userContentController;
  if ([message.name isEqualToString:@"t3Guest"]) {
    [self handleGuestMessage:message];
    return;
  }
  if (![message.body isKindOfClass:[NSString class]]) return;
  NSData *raw = [(NSString *)message.body dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *req = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
  if (![req isKindOfClass:[NSDictionary class]]) return;

  NSNumber *reqId = req[@"id"] ?: @0;
  NSString *op = req[@"op"] ?: @"";
  NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                                        reqId, @"id", @YES, @"ok", nil];

  if ([op isEqualToString:@"debug.log"]) {
    NSString *msg = req[@"payload"] ?: @"";
    fprintf(stderr, "[t3-js] %s\n", msg.UTF8String);
    fflush(stderr);
    NSString *logPath = [self.t3HomeDir stringByAppendingPathComponent:@"webview.log"];
    NSString *line = [NSString stringWithFormat:@"%@\n", msg];
    if (![[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
      [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
    return;
  } else if ([op isEqualToString:@"auth.getBearerToken"]) {
    NSString *tok = [self ensureBearerAccessToken];
    if (tok.length > 0) {
      reply[@"result"] = tok;
    } else {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Bearer token exchange failed";
    }
  } else if ([op isEqualToString:@"core.normalizeUrl"]) {
    NSString *u = req[@"payload"] ?: @"";
    NSData *d = [u dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *outPtr = NULL;
    size_t outLen = 0;
    core_normalize_preview_url((const uint8_t *)d.bytes, d.length, &outPtr, &outLen);
    reply[@"result"] = copyCoreString(outPtr, outLen);
  } else if ([op isEqualToString:@"webview.open"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if ([p isKindOfClass:[NSDictionary class]]) [self openOrUpdateChildWebView:p];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"webview.control"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if ([p isKindOfClass:[NSDictionary class]]) [self controlChildWebView:p];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"webview.close"]) {
    [self closeChildWebView:req[@"payload"] ?: @"default"];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"webview.eval"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *wvId = [p isKindOfClass:[NSDictionary class]] ? (p[@"id"] ?: @"default") : @"default";
    NSString *script = [p isKindOfClass:[NSDictionary class]] ? (p[@"script"] ?: @"") : @"";
    ChildWebViewRecord *rec = self.childWebViews[wvId];
    if (!rec || !rec.webView) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"child webview not found";
      [self sendReply:reply];
      return;
    }
    [rec.webView evaluateJavaScript:script
                  completionHandler:^(id result, NSError *error) {
                    if (error) {
                      reply[@"ok"] = @NO;
                      reply[@"error"] = error.localizedDescription ?: @"eval error";
                    } else {
                      reply[@"result"] = result ? [NSString stringWithFormat:@"%@", result] : @"";
                    }
                    [self sendReply:reply];
                  }];
    return;
  } else if ([op isEqualToString:@"server.getExposureState"]) {
    NSDictionary *state = [self buildExposureStateDict];
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    reply[@"result"] = jsonData
        ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding]
        : @"{}";
  } else if ([op isEqualToString:@"server.getAdvertisedEndpoints"]) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSArray<NSDictionary *> *endpoints = [self buildAdvertisedEndpointsArray];
      NSData *jsonData = [NSJSONSerialization dataWithJSONObject:endpoints options:0 error:nil];
      NSString *jsonStr = jsonData
          ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding]
          : @"[]";
      dispatch_async(dispatch_get_main_queue(), ^{
        reply[@"result"] = jsonStr;
        [self sendReply:reply];
      });
    });
    return;
  } else if ([op isEqualToString:@"server.setExposureMode"]) {
    NSString *mode = [req[@"payload"] isKindOfClass:[NSString class]] ? req[@"payload"] : @"local-only";
    if (![mode isEqualToString:@"network-accessible"] && ![mode isEqualToString:@"local-only"]) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Invalid server exposure mode";
      [self sendReply:reply];
      return;
    }
    if ([mode isEqualToString:@"network-accessible"]) {
      NSDictionary *net = scanNetworkInterfaces();
      BOOL hasLan = [net[@"lanHost"] isKindOfClass:[NSString class]] && ((NSString *)net[@"lanHost"]).length > 0;
      BOOL hasTs = [net[@"tailscaleIps"] isKindOfClass:[NSArray class]] && ((NSArray *)net[@"tailscaleIps"]).count > 0;
      if (!hasLan && !hasTs) {
        reply[@"ok"] = @NO;
        reply[@"error"] = @"No local network or Tailscale IPv4 address is available on this machine.";
        [self sendReply:reply];
        return;
      }
    }
    NSString *prevMode = self.serverExposureMode;
    BOOL changed = ![prevMode isEqualToString:mode];
    self.serverExposureMode = mode;
    [self saveDesktopSettings];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      BOOL restarted = YES;
      if (changed && self.serverTask != nil) {
        restarted = [self restartRealServer];
      }
      NSDictionary *state = [self buildExposureStateDict];
      NSData *jsonData = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
      NSString *jsonStr = jsonData
          ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding]
          : @"{}";
      dispatch_async(dispatch_get_main_queue(), ^{
        if (!restarted) {
          self.serverExposureMode = prevMode;
          [self saveDesktopSettings];
          reply[@"ok"] = @NO;
          reply[@"error"] = @"Server failed to restart with updated network exposure.";
        } else {
          reply[@"result"] = jsonStr;
        }
        [self sendReply:reply];
      });
    });
    return;
  } else if ([op isEqualToString:@"server.setTailscaleServe"]) {
    NSString *payload = [req[@"payload"] isKindOfClass:[NSString class]] ? req[@"payload"] : @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    BOOL enabled = [p isKindOfClass:[NSDictionary class]] ? [p[@"enabled"] boolValue] : NO;
    uint16_t port = self.tailscaleServePort > 0 ? self.tailscaleServePort : 443;
    if ([p isKindOfClass:[NSDictionary class]] && [p[@"port"] isKindOfClass:[NSNumber class]]) {
      NSInteger pv = [p[@"port"] integerValue];
      if (pv >= 1 && pv <= 65535) port = (uint16_t)pv;
    }
    BOOL prevEnabled = self.tailscaleServeEnabled;
    uint16_t prevPort = self.tailscaleServePort;
    self.tailscaleServeEnabled = enabled;
    self.tailscaleServePort = port;
    [self saveDesktopSettings];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      BOOL restarted = YES;
      if (self.serverTask != nil) {
        restarted = [self restartRealServer];
      }
      NSDictionary *state = [self buildExposureStateDict];
      NSData *jsonData = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
      NSString *jsonStr = jsonData
          ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding]
          : @"{}";
      dispatch_async(dispatch_get_main_queue(), ^{
        if (!restarted) {
          self.tailscaleServeEnabled = prevEnabled;
          self.tailscaleServePort = prevPort;
          [self saveDesktopSettings];
          reply[@"ok"] = @NO;
          reply[@"error"] = @"Server failed to restart with Tailscale HTTPS configuration.";
        } else {
          reply[@"result"] = jsonStr;
        }
        [self sendReply:reply];
      });
    });
    return;
  } else if ([op isEqualToString:@"system.listFonts"]) {
    NSArray<NSString *> *families = [[NSFontManager sharedFontManager] availableFontFamilies] ?: @[];
    NSMutableArray<NSString *> *filtered = [NSMutableArray arrayWithCapacity:families.count];
    for (NSString *family in families) {
      if ([family isKindOfClass:[NSString class]] && family.length > 0 && ![family hasPrefix:@"."]) {
        [filtered addObject:family];
      }
    }
    [filtered sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:filtered options:0 error:nil];
    reply[@"result"] = jsonData
        ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding]
        : @"[]";
  } else if ([op isEqualToString:@"preview.setAnnotationTheme"]) {
    NSString *payload = req[@"payload"] ?: @"";
    id parsed = payload.length > 0
        ? [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]
        : nil;
    if ([parsed isKindOfClass:[NSDictionary class]]) {
      self.annotationTheme = (NSDictionary *)parsed;
      for (NSString *tabId in self.childWebViews) {
        [self sendToChild:tabId channel:@"preview:annotation-theme" args:@[ self.annotationTheme ]];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.setAnnotationSendEnabled"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *tabId = [p isKindOfClass:[NSDictionary class]] ? (p[@"tabId"] ?: @"") : @"";
    BOOL enabled = [p isKindOfClass:[NSDictionary class]] ? [p[@"enabled"] boolValue] : NO;
    if (tabId.length > 0) {
      self.annotationSendEnabled[tabId] = @(enabled);
      [self sendToChild:tabId channel:@"preview:annotation-send-enabled" args:@[ @(enabled) ]];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.updateAnnotationVoice"]) {
    NSString *payload = req[@"payload"] ?: @"";
    NSDictionary *state = payload.length > 0
        ? [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]
        : nil;
    if ([state isKindOfClass:[NSDictionary class]]) {
      NSString *tabId = state[@"tabId"] ?: @"";
      if (tabId.length > 0) {
        [self sendToChild:tabId channel:@"preview:annotation-voice-state" args:@[ state ]];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.pickElement"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *tabId = [p isKindOfClass:[NSDictionary class]] ? (p[@"tabId"] ?: @"") : @"";
    id voice = [p isKindOfClass:[NSDictionary class]] ? (p[@"voice"] ?: [NSNull null]) : [NSNull null];
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    if (!rec || !rec.webView) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Preview tab is not active";
      [self sendReply:reply];
      return;
    }
    [self cancelPendingPickForTab:tabId sendCancel:YES];
    self.pendingPickReqIds[tabId] = reqId;
    [self.window makeFirstResponder:rec.webView];
    BOOL sendEnabled = [self.annotationSendEnabled[tabId] boolValue];
    id themeArg = self.annotationTheme ?: [NSNull null];
    [self sendToChild:tabId channel:@"preview:start-pick" args:@[ themeArg, @(sendEnabled), voice ]];
    return;
  } else if ([op isEqualToString:@"preview.cancelPickElement"]) {
    NSString *tabId = req[@"payload"] ?: @"";
    if (tabId.length > 0) {
      [self cancelPendingPickForTab:tabId sendCancel:YES];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.captureScreenshot"]) {
    NSString *tabId = req[@"payload"] ?: @"";
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    if (!rec || !rec.webView) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Preview tab not found";
      [self sendReply:reply];
      return;
    }
    [rec.webView takeSnapshotWithConfiguration:nil
                             completionHandler:^(NSImage *image, NSError *error) {
                               @autoreleasepool {
                                 NSUInteger w = 0, h = 0;
                                 NSData *png = (!error && image)
                                     ? pngDataFlattenedOntoWhite(image, &w, &h)
                                     : nil;
                                 if (png.length == 0) {
                                   reply[@"ok"] = @NO;
                                   reply[@"error"] = error.localizedDescription ?: @"Snapshot failed";
                                   [self sendReply:reply];
                                   return;
                                 }
                                 NSString *artDir = [self.t3HomeDir stringByAppendingPathComponent:@"preview-artifacts"];
                                 [[NSFileManager defaultManager] createDirectoryAtPath:artDir
                                                           withIntermediateDirectories:YES
                                                                            attributes:nil
                                                                                 error:nil];
                                 NSString *artId = [[NSUUID UUID] UUIDString].lowercaseString;
                                 NSString *filePath = [artDir stringByAppendingPathComponent:
                                     [NSString stringWithFormat:@"%@.png", artId]];
                                 [png writeToFile:filePath atomically:YES];
                                 self.artifactPaths[artId] = filePath;
                                 [self.artifactOrder addObject:artId];
                                 [self evictOldPreviewArtifacts];
                                 NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
                                 reply[@"result"] = @{
                                   @"id": artId,
                                   @"tabId": tabId,
                                   @"path": filePath,
                                   @"mimeType": @"image/png",
                                   @"sizeBytes": @(png.length),
                                   @"createdAt": [iso stringFromDate:[NSDate date]],
                                 };
                                 [self sendReply:reply];
                               }
                             }];
    return;
  } else if ([op isEqualToString:@"preview.readArtifact"]) {
    @autoreleasepool {
      NSString *payload = req[@"payload"] ?: @"{}";
      NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
      NSString *artId = [p isKindOfClass:[NSDictionary class]] ? (p[@"artifactId"] ?: @"") : @"";
      NSUInteger maxBytes = [p isKindOfClass:[NSDictionary class]] ? [p[@"maxBytes"] unsignedIntegerValue] : 26214400;
      NSString *filePath = self.artifactPaths[artId];
      if (filePath.length == 0 && artId.length > 0) {
        NSString *candidate = [[self.t3HomeDir stringByAppendingPathComponent:@"preview-artifacts"]
            stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", artId.lastPathComponent]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) filePath = candidate;
      }
      NSDictionary *attrs = filePath.length > 0
          ? [[NSFileManager defaultManager] attributesOfItemAtPath:filePath error:nil]
          : nil;
      if (!attrs) {
        reply[@"ok"] = @NO;
        reply[@"error"] = @"Artifact not found";
      } else if ([attrs fileSize] > maxBytes) {
        reply[@"ok"] = @NO;
        reply[@"error"] = @"Artifact exceeds maxBytes";
      } else {
        NSString *b64 = nil;
        @autoreleasepool {
          NSData *data = [NSData dataWithContentsOfFile:filePath
                                                options:NSDataReadingMappedIfSafe
                                                  error:nil];
          if (data && data.length <= maxBytes) {
            b64 = [data base64EncodedStringWithOptions:0];
          }
        }
        if (b64) {
          reply[@"result"] = b64;
        } else {
          reply[@"ok"] = @NO;
          reply[@"error"] = @"Artifact not found";
        }
      }
      [self sendReply:reply];
    }
    return;
  } else if ([op isEqualToString:@"preview.revealArtifact"]) {
    NSString *path = req[@"payload"] ?: @"";
    if (path.length > 0) {
      [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:path] ]];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.copyArtifactToClipboard"]) {
    @autoreleasepool {
      NSString *path = req[@"payload"] ?: @"";
      NSDictionary *attrs = path.length > 0
          ? [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil]
          : nil;
      const NSUInteger limit = 50 * 1024 * 1024;
      NSData *png = [attrs fileSize] > 0 && [attrs fileSize] <= limit
          ? [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil]
          : nil;
      BOOL copied = NO;
      if (png.length > 0 && png.length <= limit) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        copied = [pb setData:png forType:NSPasteboardTypePNG];
      }
      if (copied) {
        reply[@"result"] = @"ok";
      } else {
        reply[@"ok"] = @NO;
        reply[@"error"] = [attrs fileSize] > limit ? @"Artifact exceeds 50 MiB" : @"Could not copy artifact";
      }
    }
  } else if ([op isEqualToString:@"clipboard.writePng"]) {
    @autoreleasepool {
      NSString *b64 = req[@"payload"] ?: @"";
      NSData *png = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
      if (png.length > 0) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setData:png forType:NSPasteboardTypePNG];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.findInPage"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *tabId = [p isKindOfClass:[NSDictionary class]] ? (p[@"tabId"] ?: @"") : @"";
    NSString *text = [p isKindOfClass:[NSDictionary class]] ? (p[@"text"] ?: @"") : @"";
    NSDictionary *opts = [p isKindOfClass:[NSDictionary class]] && [p[@"options"] isKindOfClass:[NSDictionary class]] ? p[@"options"] : @{};
    BOOL forward = opts[@"forward"] != nil ? [opts[@"forward"] boolValue] : YES;
    BOOL newSession = opts[@"newSession"] != nil ? [opts[@"newSession"] boolValue] : YES;
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    if (rec && rec.webView && text.length > 0) {
      if (@available(macOS 11.0, *)) {
        WKFindConfiguration *fc = [[WKFindConfiguration alloc] init];
        fc.backwards = !forward;
        fc.caseSensitive = NO;
        fc.wraps = YES;
        [rec.webView findString:text
              withConfiguration:fc
              completionHandler:^(WKFindResult *res) {
                NSData *qJson = [NSJSONSerialization dataWithJSONObject:@[ text ] options:0 error:nil];
                NSString *qArr = qJson ? [[NSString alloc] initWithData:qJson encoding:NSUTF8StringEncoding] : @"[\"\"]";
                NSString *countJs = [NSString stringWithFormat:
                    @"(function(){ var q = (%@)[0].toLowerCase(); if (!q) return 0; var t = (document.body && document.body.innerText || '').toLowerCase(); var c = 0, i = 0; while ((i = t.indexOf(q, i)) !== -1) { c++; i += q.length; } return c; })()",
                    qArr];
                [rec.webView evaluateJavaScript:countJs
                              completionHandler:^(id countRes, NSError *err) {
                                (void)err;
                                NSInteger total = [countRes respondsToSelector:@selector(integerValue)] ? [countRes integerValue] : (res.matchFound ? 1 : 0);
                                if (res.matchFound && total == 0) total = 1;
                                NSInteger cur = [self.findOrdinals[tabId] integerValue];
                                if (!res.matchFound || total == 0) {
                                  cur = 0;
                                } else if (newSession) {
                                  cur = 1;
                                } else {
                                  cur = forward ? ((cur % total) + 1) : (cur <= 1 ? total : cur - 1);
                                }
                                self.findOrdinals[tabId] = @(cur);
                                [self emitEvent:@"preview:findResult"
                                           data:@{
                                             @"tabId": tabId,
                                             @"activeMatchOrdinal": @(cur),
                                             @"matches": @(total),
                                           }];
                              }];
              }];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.stopFindInPage"]) {
    NSString *tabId = req[@"payload"] ?: @"";
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    self.findOrdinals[tabId] = @0;
    if (rec && rec.webView) {
      [rec.webView evaluateJavaScript:@"window.getSelection && window.getSelection().removeAllRanges();"
                    completionHandler:nil];
    }
    [self emitEvent:@"preview:findResult"
               data:@{ @"tabId": tabId, @"activeMatchOrdinal": @0, @"matches": @0 }];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.clearCookies"]) {
    NSSet<NSString *> *types = [NSSet setWithObject:WKWebsiteDataTypeCookies];
    [[WKWebsiteDataStore defaultDataStore] removeDataOfTypes:types
                                               modifiedSince:[NSDate distantPast]
                                           completionHandler:^{
                                             [self sendReply:reply];
                                           }];
    return;
  } else if ([op isEqualToString:@"preview.clearCache"]) {
    NSSet<NSString *> *types = [NSSet setWithObjects:WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, nil];
    [[WKWebsiteDataStore defaultDataStore] removeDataOfTypes:types
                                               modifiedSince:[NSDate distantPast]
                                           completionHandler:^{
                                             [self sendReply:reply];
                                           }];
    return;
  } else if ([op isEqualToString:@"shell.openExternal"]) {
    NSString *urlStr = req[@"payload"] ?: @"";
    NSURL *u = [NSURL URLWithString:urlStr];
    BOOL opened = (u != nil) ? [[NSWorkspace sharedWorkspace] openURL:u] : NO;
    reply[@"ok"] = @(opened);
    reply[@"result"] = opened ? @"ok" : @"failed";
  } else if ([op isEqualToString:@"window.reveal"]) {
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"window.startDrag"]) {
    NSEvent *ev = self.webView.lastMouseDownEvent ?: NSApp.currentEvent;
    if (ev && self.window) {
      [self.window performWindowDragWithEvent:ev];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"window.doubleClickTitlebar"]) {
    NSString *action = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleActionOnDoubleClick"];
    if ([action isEqualToString:@"Minimize"]) {
      [self.window performMiniaturize:nil];
    } else if (![action isEqualToString:@"None"]) {
      [self.window performZoom:nil];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"storage.read"]) {
    NSString *fname = [(req[@"payload"] ?: @"") lastPathComponent];
    NSString *full = [self.t3HomeDir stringByAppendingPathComponent:fname];
    NSString *content = [NSString stringWithContentsOfFile:full encoding:NSUTF8StringEncoding error:nil];
    reply[@"result"] = content ?: @"";
  } else if ([op isEqualToString:@"storage.write"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *fname = [(p[@"file"] ?: @"") lastPathComponent];
    NSString *content = p[@"content"] ?: @"";
    if (fname.length > 0) {
      NSString *full = [self.t3HomeDir stringByAppendingPathComponent:fname];
      BOOL ok = [content writeToFile:full atomically:YES encoding:NSUTF8StringEncoding error:nil];
      reply[@"ok"] = @(ok);
      reply[@"result"] = ok ? @"ok" : @"write failed";
    } else {
      reply[@"ok"] = @NO;
    }
  } else if ([op isEqualToString:@"edit.pasteAsText"]) {
    [self performNativePasteAsPlainText];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"menu.showContextMenu"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSArray *items = ([p isKindOfClass:[NSDictionary class]] && [p[@"items"] isKindOfClass:[NSArray class]]) ? p[@"items"] : @[];
    NSDictionary *pos = ([p isKindOfClass:[NSDictionary class]] && [p[@"position"] isKindOfClass:[NSDictionary class]]) ? p[@"position"] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      T3ContextMenuHandler *handler = [[T3ContextMenuHandler alloc] init];
      NSMenu *menu = [self buildContextMenuFromItems:items handler:handler];
      if (menu.numberOfItems > 0 && self.webView != nil) {
        NSPoint pt;
        if (pos && [pos[@"x"] isKindOfClass:[NSNumber class]] && [pos[@"y"] isKindOfClass:[NSNumber class]]) {
          CGFloat zoom = self.webView.pageZoom > 0 ? self.webView.pageZoom : 1.0;
          CGFloat x = [pos[@"x"] doubleValue] * zoom;
          CGFloat y = [pos[@"y"] doubleValue] * zoom;
          pt = self.webView.isFlipped ? NSMakePoint(x, y) : NSMakePoint(x, self.webView.bounds.size.height - y);
        } else {
          NSPoint winPt = [self.window convertPointFromScreen:[NSEvent mouseLocation]];
          pt = [self.webView convertPoint:winPt fromView:nil];
        }
        [menu popUpMenuPositioningItem:nil atLocation:pt inView:self.webView];
      }
      NSMutableDictionary *asyncReply = [NSMutableDictionary
          dictionaryWithObjectsAndKeys:reqId, @"id", @YES, @"ok", nil];
      asyncReply[@"result"] = handler.selectedId ?: [NSNull null];
      [self sendReply:asyncReply];
    });
    return;
  } else if ([op isEqualToString:@"dialog.pickFolder"]) {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse resp) {
                    NSMutableDictionary *asyncReply = [NSMutableDictionary
                        dictionaryWithObjectsAndKeys:reqId, @"id", @YES, @"ok", nil];
                    if (resp == NSModalResponseOK && panel.URL != nil) {
                      asyncReply[@"result"] = panel.URL.path ?: @"";
                    } else {
                      asyncReply[@"result"] = @"";
                    }
                    [self sendReply:asyncReply];
                  }];
    return;
  } else {
    reply[@"ok"] = @NO;
    reply[@"error"] = @"unknown op";
  }

  [self sendReply:reply];
}

@end

static int runSelfTest(void) {
  const uint8_t *ptr = NULL;
  size_t len = 0;

  const char *act = "{\"kind\":\"server.set_port\",\"port\":4123}";
  core_dispatch_json((const uint8_t *)act, strlen(act), &ptr, &len);
  BOOL dispatchOk = (memmem(ptr, len, "\"serverPort\":4123", 17) != NULL);
  core_reset_results();

  // SC4013 poison-proof test
  const char *poison = "{bad json";
  core_dispatch_json((const uint8_t *)poison, strlen(poison), &ptr, &len);
  BOOL poisonSafe = (memmem(ptr, len, "\"serverPort\":4123", 17) != NULL);
  core_reset_results();

  // Bootstrap JSON test
  const char *h = "127.0.0.1";
  const char *home = "/tmp/t3-test";
  const char *tok = "abc123";
  core_build_backend_bootstrap_json(
      4123.0, (const uint8_t *)h, strlen(h), (const uint8_t *)home, strlen(home),
      (const uint8_t *)tok, strlen(tok), false, 443.0, &ptr, &len);
  BOOL bootstrapOk = (memmem(ptr, len, "\"desktopBootstrapToken\":\"abc123\"", 32) != NULL);
  core_reset_results();

  // URL normalization test
  const char *rawUrl = "localhost:5173";
  core_normalize_preview_url((const uint8_t *)rawUrl, strlen(rawUrl), &ptr, &len);
  BOOL urlNormOk = (len == 21 && memcmp(ptr, "http://localhost:5173", 21) == 0);
  core_reset_results();

  BOOL ok = dispatchOk && poisonSafe && bootstrapOk && urlNormOk;
  printf("{\"ok\":%s,\"abiVersion\":%u,\"buildId\":\"%016llx\",\"dispatchOk\":%s,\"poisonSafe\":%s,\"bootstrapOk\":%s,\"urlNormOk\":%s}\n",
         ok ? "true" : "false",
         core_abi_version(),
         (unsigned long long)core_build_id(),
         dispatchOk ? "true" : "false",
         poisonSafe ? "true" : "false",
         bootstrapOk ? "true" : "false",
         urlNormOk ? "true" : "false");
  return ok ? 0 : 1;
}

int main(int argc, const char *argv[]) {
  core_set_panic_sink(on_core_panic, NULL);
  core_init();

  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--self-test") == 0) {
      return runSelfTest();
    }
  }

  @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    T3DesktopDelegate *delegate = [[T3DesktopDelegate alloc] init];
    [app setDelegate:delegate];
    [app run];
  }
  return 0;
}
