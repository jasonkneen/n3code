#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "server_core_abi.h"

typedef int (*node_start_fn)(int argc, char **argv);

static void srv_panic_sink(void *ctx, const uint8_t *msg, size_t len, uint64_t addr) {
  (void)ctx;
  fprintf(stderr, "[n3-server] scriptc core panic at 0x%llx: %.*s\n",
          (unsigned long long)addr, (int)len, (const char *)msg);
}

static NSString *resolveExeDir(void) {
  uint32_t size = 0;
  _NSGetExecutablePath(NULL, &size);
  if (size == 0) return @"";
  char *buf = (char *)malloc((size_t)size + 1);
  if (!buf) return @"";
  if (_NSGetExecutablePath(buf, &size) != 0) {
    free(buf);
    return @"";
  }
  buf[size] = '\0';
  char resolved[PATH_MAX];
  NSString *exePath = nil;
  if (realpath(buf, resolved) != NULL) {
    exePath = [NSString stringWithUTF8String:resolved];
  } else {
    exePath = [NSString stringWithUTF8String:buf];
  }
  free(buf);
  return exePath ? [exePath stringByDeletingLastPathComponent] : @"";
}

static NSString *envStr(const char *name) {
  const char *v = getenv(name);
  return v ? [NSString stringWithUTF8String:v] : @"";
}

static NSString *firstExistingFile(NSArray<NSString *> *candidates) {
  NSFileManager *fm = [NSFileManager defaultManager];
  for (NSString *c in candidates) {
    if (![c isKindOfClass:[NSString class]] || c.length == 0) continue;
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:c isDirectory:&isDir] && !isDir) {
      return c;
    }
  }
  return nil;
}

static NSString *firstExistingDir(NSArray<NSString *> *candidates) {
  NSFileManager *fm = [NSFileManager defaultManager];
  for (NSString *c in candidates) {
    if (![c isKindOfClass:[NSString class]] || c.length == 0) continue;
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:c isDirectory:&isDir] && isDir) {
      return c;
    }
  }
  return nil;
}

int main(int argc, char **argv) {
  node_start_fn start_fn = NULL;
  BOOL nodePassthrough = NO;
  char *serverEntryDup = NULL;

  @autoreleasepool {
    srvcore_set_panic_sink(srv_panic_sink, NULL);
    srvcore_init();

    if (srvcore_build_id() != SRVCORE_EXPECTED_BUILD_ID) {
      fprintf(stderr, "[n3-server] core build_id mismatch\n");
      return 2;
    }

    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithCapacity:(NSUInteger)(argc > 1 ? argc - 1 : 0)];
    for (int i = 1; i < argc; i++) {
      NSString *s = [NSString stringWithUTF8String:argv[i]];
      if (s) [args addObject:s];
    }

    char cwdBuf[PATH_MAX];
    NSString *cwd = getcwd(cwdBuf, sizeof(cwdBuf)) ? [NSString stringWithUTF8String:cwdBuf] : @"/";

    NSDictionary *req = @{
      @"argv": args,
      @"exeDir": resolveExeDir(),
      @"cwd": cwd ?: @"/",
      @"homeDir": NSHomeDirectory() ?: @"",
      @"currentPath": envStr("PATH"),
      @"envLibnode": envStr("N3_LIBNODE_PATH"),
      @"envServerEntry": envStr("N3_SERVER_ENTRY"),
      @"envWebDist": envStr("T3CODE_WEB_DIST"),
      @"envDptyBin": envStr("DPTY_BIN"),
    };

    NSError *err = nil;
    NSData *reqData = [NSJSONSerialization dataWithJSONObject:req options:0 error:&err];
    if (!reqData) {
      fprintf(stderr, "[n3-server] failed to encode launch request\n");
      return 1;
    }

    const uint8_t *outPtr = NULL;
    size_t outLen = 0;
    srvcore_prepare_launch_json((const uint8_t *)reqData.bytes, reqData.length, &outPtr, &outLen);
    NSData *planData = (outPtr && outLen > 0) ? [NSData dataWithBytes:outPtr length:outLen] : nil;
    srvcore_reset_results();

    NSDictionary *plan = planData
      ? [NSJSONSerialization JSONObjectWithData:planData options:0 error:&err]
      : nil;
    if (![plan isKindOfClass:[NSDictionary class]] || ![plan[@"ok"] boolValue]) {
      fprintf(stderr, "[n3-server] invalid launch plan: %s\n",
              [plan[@"error"] isKindOfClass:[NSString class]] ? [plan[@"error"] UTF8String] : "unknown");
      return 1;
    }

    NSString *action = plan[@"action"];
    if ([action isEqualToString:@"print_version"]) {
      NSString *version = [plan[@"version"] isKindOfClass:[NSString class]] ? plan[@"version"] : @"0.0.0";
      printf("%s\n", [version UTF8String]);
      return 0;
    }

    if ([action isEqualToString:@"self_test"]) {
      const uint8_t *stPtr = NULL;
      size_t stLen = 0;
      srvcore_run_self_test_json(&stPtr, &stLen);
      NSData *stData = (stPtr && stLen > 0) ? [NSData dataWithBytes:stPtr length:stLen] : nil;
      srvcore_reset_results();
      if (!stData) {
        fprintf(stderr, "[n3-server] self-test returned empty output\n");
        return 1;
      }
      fwrite(stData.bytes, 1, stData.length, stdout);
      fputc('\n', stdout);
      NSDictionary *stObj = [NSJSONSerialization JSONObjectWithData:stData options:0 error:nil];
      return ([stObj isKindOfClass:[NSDictionary class]] && [stObj[@"ok"] boolValue]) ? 0 : 1;
    }

    NSString *augmentedPath = plan[@"augmentedPath"];
    if ([augmentedPath isKindOfClass:[NSString class]] && augmentedPath.length > 0) {
      setenv("PATH", [augmentedPath UTF8String], 1);
    }

    if ([plan[@"needsChdir"] boolValue]) {
      NSString *fallbackCwd = plan[@"fallbackCwd"];
      if ([fallbackCwd isKindOfClass:[NSString class]] && fallbackCwd.length > 0) {
        [[NSFileManager defaultManager] createDirectoryAtPath:fallbackCwd
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        chdir([fallbackCwd UTF8String]);
      }
    }

    NSString *webDist = firstExistingDir(plan[@"webDistCandidates"]);
    if (webDist && envStr("T3CODE_WEB_DIST").length == 0) {
      setenv("T3CODE_WEB_DIST", [webDist UTF8String], 1);
    }

    NSString *dptyBin = firstExistingFile(plan[@"dptyCandidates"]);
    if (dptyBin && envStr("DPTY_BIN").length == 0) {
      setenv("DPTY_BIN", [dptyBin UTF8String], 1);
    }

    NSString *libnodePath = firstExistingFile(plan[@"libnodeCandidates"]);
    if (!libnodePath) {
      fprintf(stderr, "[n3-server] could not locate libnode.137.dylib (set N3_LIBNODE_PATH or bundle in Contents/Frameworks/)\n");
      return 1;
    }

    nodePassthrough = [action isEqualToString:@"node_passthrough"];
    if (!nodePassthrough && argc > 1 && argv[1][0] != '-') {
      NSString *firstArg = [NSString stringWithUTF8String:argv[1]];
      BOOL isDir = NO;
      if (firstArg && [[NSFileManager defaultManager] fileExistsAtPath:firstArg isDirectory:&isDir] && !isDir) {
        nodePassthrough = YES;
      }
    }

    void *handle = dlopen([libnodePath UTF8String], RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
      fprintf(stderr, "[n3-server] dlopen(%s) failed: %s\n", [libnodePath UTF8String], dlerror());
      return 1;
    }

    start_fn = (node_start_fn)dlsym(handle, "_ZN4node5StartEiPPc");
    if (!start_fn) {
      fprintf(stderr, "[n3-server] dlsym(_ZN4node5StartEiPPc) failed: %s\n", dlerror());
      return 1;
    }

    if (!nodePassthrough) {
      NSString *serverEntry = firstExistingFile(plan[@"serverEntryCandidates"]);
      if (!serverEntry) {
        fprintf(stderr, "[n3-server] could not locate server bin.mjs (set N3_SERVER_ENTRY or bundle in Contents/Resources/server/)\n");
        return 1;
      }
      serverEntryDup = strdup([serverEntry UTF8String]);
      if (!serverEntryDup) return 1;
    }
  }

  if (nodePassthrough) {
    return start_fn(argc, argv);
  }

  int nargc = argc + 1;
  char **nargv = (char **)calloc((size_t)nargc + 1, sizeof(char *));
  if (!nargv) {
    free(serverEntryDup);
    return 1;
  }
  nargv[0] = argv[0];
  nargv[1] = serverEntryDup;
  for (int i = 1; i < argc; i++) {
    nargv[i + 1] = argv[i];
  }
  int exitCode = start_fn(nargc, nargv);
  free(serverEntryDup);
  free(nargv);
  return exitCode;
}
