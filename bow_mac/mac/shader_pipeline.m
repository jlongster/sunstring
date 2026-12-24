/*
 * ShaderForge — Runtime Metal 3.2 Shader & PSO Manager (C23 / ObjC ARC)
 *
 * Strictly zero warnings under:
 *   clang -x objective-c -fobjc-arc -std=c23 -O3 -Wall -Wextra -Werror
 */

#import "shader_pipeline.h"

#include <dispatch/dispatch.h>
#include <errno.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static NSString *const kSpErrorDomain = @"com.bow.shaderforge";
static const size_t kSpDefaultArchiveMaxBytes = 256u * 1024u * 1024u;
static const uint32_t kSpDefaultArchiveKeepN = 2u;
static const uint32_t kSpDefaultBootInflight = 6u;
static const uint32_t kSpDefaultLiveInflight = 2u;
static const uint32_t kSpDefaultPollMs = 250u;
static const uint32_t kSpDefaultDebounceMs = 150u;
static const NSUInteger kSpTgMemWarnBytes = 16384u;
static const NSUInteger kSpMaxColorAttachments = 8u;

/* -------------------------------------------------------------------------- */
/* Helpers                                                                    */
/* -------------------------------------------------------------------------- */

static double sp_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static NSError *sp_make_error(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:kSpErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: msg ?: @"unknown error" }];
}

static NSString *sp_os_build_version(void) {
    char buf[64] = {0};
    size_t len = sizeof(buf);
    if (sysctlbyname("kern.osversion", buf, &len, NULL, 0) == 0 && buf[0] != '\0') {
        buf[sizeof(buf) - 1] = '\0';
        return [NSString stringWithUTF8String:buf];
    }
    return @"unknown";
}

static NSString *sp_sanitize_token(NSString *s, NSUInteger maxLen) {
    if (!s || s.length == 0) return @"none";
    NSMutableString *out = [NSMutableString stringWithCapacity:MIN(s.length, maxLen)];
    NSUInteger n = MIN(s.length, maxLen);
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '-' || c == '.';
        [out appendFormat:@"%c", ok ? (char)c : '_'];
    }
    return out;
}

static NSString *sp_fnv1a64_hex(const void *bytes, size_t len) {
    const uint8_t *p = (const uint8_t *)bytes;
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return [NSString stringWithFormat:@"%016llx", (unsigned long long)h];
}

static NSString *sp_resolve_path(NSString *rootDir, NSString *relOrAbs) {
    if (!relOrAbs || relOrAbs.length == 0) return nil;
    if ([relOrAbs hasPrefix:@"/"]) {
        return [relOrAbs stringByStandardizingPath];
    }
    return [[rootDir stringByAppendingPathComponent:relOrAbs] stringByStandardizingPath];
}

static void sp_touch_mtime(NSString *path) {
    const char *p = path.fileSystemRepresentation;
    if (p) {
        (void)utimes(p, NULL);
    }
}

static int sp_cmp_const_val(const void *a, const void *b) {
    const SpConstVal *ca = (const SpConstVal *)a;
    const SpConstVal *cb = (const SpConstVal *)b;
    if (ca->index < cb->index) return -1;
    if (ca->index > cb->index) return 1;
    return 0;
}

static MTLDataType sp_const_mtl_type(SpConstType t) {
    switch (t) {
        case SP_CONST_BOOL: return MTLDataTypeBool;
        case SP_CONST_U32:  return MTLDataTypeUInt;
        case SP_CONST_I32:  return MTLDataTypeInt;
        case SP_CONST_F32:  return MTLDataTypeFloat;
        default:            return MTLDataTypeNone;
    }
}

static const char *sp_const_type_name(SpConstType t) {
    switch (t) {
        case SP_CONST_BOOL: return "bool";
        case SP_CONST_U32:  return "u32";
        case SP_CONST_I32:  return "i32";
        case SP_CONST_F32:  return "f32";
        default:            return "invalid";
    }
}

static bool sp_is_banned_3lane_type(MTLDataType dt) {
    switch (dt) {
        case MTLDataTypeFloat3:
        case MTLDataTypeHalf3:
        case MTLDataTypeInt3:
        case MTLDataTypeUInt3:
        case MTLDataTypeShort3:
        case MTLDataTypeUShort3:
        case MTLDataTypeChar3:
        case MTLDataTypeUChar3:
        case MTLDataTypeBool3:
        case MTLDataTypeFloat3x3:
        case MTLDataTypeFloat4x3:
        case MTLDataTypeHalf3x3:
        case MTLDataTypeHalf4x3:
        case MTLDataTypeBFloat3:
            return true;
        default:
            return false;
    }
}

static bool sp_validate_struct_type(MTLStructType *st,
                                    NSString *prefix,
                                    uint32_t depth,
                                    NSString * __autoreleasing *outErr) {
    if (!st || depth > 16u) return true;
    for (MTLStructMember *m in st.members) {
        NSString *field = prefix.length ? [NSString stringWithFormat:@"%@.%@", prefix, m.name] : m.name;
        MTLDataType dt = m.dataType;
        if (sp_is_banned_3lane_type(dt)) {
            if (outErr) {
                *outErr = [NSString stringWithFormat:
                    @"banned 3-lane/padded-matrix member '%@' (MTLDataType=%lu)",
                    field, (unsigned long)dt];
            }
            return false;
        }
        if (dt == MTLDataTypeStruct) {
            if (!sp_validate_struct_type(m.structType, field, depth + 1u, outErr)) {
                return false;
            }
        } else if (dt == MTLDataTypeArray) {
            MTLArrayType *arr = m.arrayType;
            while (arr) {
                MTLDataType et = arr.elementType;
                if (sp_is_banned_3lane_type(et)) {
                    if (outErr) {
                        *outErr = [NSString stringWithFormat:
                            @"banned 3-lane/padded-matrix array element in '%@' (MTLDataType=%lu)",
                            field, (unsigned long)et];
                    }
                    return false;
                }
                if (et == MTLDataTypeStruct) {
                    if (!sp_validate_struct_type(arr.elementStructType, field, depth + 1u, outErr)) {
                        return false;
                    }
                    break;
                }
                if (et == MTLDataTypeArray) {
                    arr = arr.elementArrayType;
                } else {
                    break;
                }
            }
        }
    }
    return true;
}

static id<MTLLibrary> sp_load_metallib_data(id<MTLDevice> device,
                                            NSString *absPath,
                                            NSString * __autoreleasing *outFallbackHash,
                                            NSError * __autoreleasing *err) {
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfFile:absPath options:0 error:&readErr];
    if (!data || data.length == 0) {
        if (err) {
            *err = readErr ?: sp_make_error(1, [NSString stringWithFormat:@"empty metallib: %@", absPath]);
        }
        return nil;
    }
    if (outFallbackHash) {
        *outFallbackHash = sp_fnv1a64_hex(data.bytes, data.length);
    }
    dispatch_data_t dd = dispatch_data_create(data.bytes,
                                              data.length,
                                              NULL,
                                              DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    if (!dd) {
        if (err) {
            *err = sp_make_error(2, [NSString stringWithFormat:@"dispatch_data_create failed for %@", absPath]);
        }
        return nil;
    }
    NSError *libErr = nil;
    id<MTLLibrary> lib = [device newLibraryWithData:dd error:&libErr];
    if (!lib && err) {
        *err = libErr ?: sp_make_error(3, [NSString stringWithFormat:@"newLibraryWithData failed for %@", absPath]);
    }
    return lib;
}

/* -------------------------------------------------------------------------- */
/* Internal ObjC Data Objects                                                 */
/* -------------------------------------------------------------------------- */

typedef struct SpFileStamp {
    time_t  mtime_sec;
    long    mtime_nsec;
    off_t   size;
    ino_t   ino;
    bool    valid;
} SpFileStamp;

static bool sp_stat_file(NSString *absPath, SpFileStamp *out) {
    struct stat st;
    if (stat(absPath.fileSystemRepresentation, &st) != 0) {
        return false;
    }
    out->mtime_sec = st.st_mtimespec.tv_sec;
    out->mtime_nsec = st.st_mtimespec.tv_nsec;
    out->size = st.st_size;
    out->ino = st.st_ino;
    out->valid = true;
    return true;
}

static bool sp_stamp_equal(const SpFileStamp *a, const SpFileStamp *b) {
    return a->valid == b->valid &&
           a->mtime_sec == b->mtime_sec &&
           a->mtime_nsec == b->mtime_nsec &&
           a->size == b->size &&
           a->ino == b->ino;
}

@interface SpManifest : NSObject
@property (nonatomic, copy) NSString *manifestHash;
@property (nonatomic, copy) NSString *abiHash;
@property (nonatomic, strong) NSSet<NSString *> *abiHeaders;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *libPaths;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *libHashes;
@property (nonatomic, strong) NSDictionary<NSString *, NSArray<NSString *> *> *reverseDeps;
@end
@implementation SpManifest
@end

static SpManifest *sp_parse_manifest(NSString *manifestPath, NSError * __autoreleasing *err) {
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfFile:manifestPath options:0 error:&readErr];
    if (!data) {
        if (err) {
            *err = readErr ?: sp_make_error(10, [NSString stringWithFormat:@"failed to read manifest: %@", manifestPath]);
        }
        return nil;
    }
    NSError *jsonErr = nil;
    id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
    if (![rootObj isKindOfClass:[NSDictionary class]]) {
        if (err) {
            *err = jsonErr ?: sp_make_error(11, [NSString stringWithFormat:@"manifest root is not a JSON object: %@", manifestPath]);
        }
        return nil;
    }
    NSDictionary *root = (NSDictionary *)rootObj;
    id schemaObj = root[@"schema"];
    if (schemaObj && (![schemaObj isKindOfClass:[NSNumber class]] || [schemaObj integerValue] != 1)) {
        if (err) {
            *err = sp_make_error(12, [NSString stringWithFormat:@"unsupported manifest schema: %@", schemaObj]);
        }
        return nil;
    }
    NSDictionary *libs = [root[@"libraries"] isKindOfClass:[NSDictionary class]] ? root[@"libraries"] : nil;
    if (!libs) {
        if (err) {
            *err = sp_make_error(13, @"manifest missing 'libraries' object");
        }
        return nil;
    }

    SpManifest *m = [[SpManifest alloc] init];
    m.manifestHash = [root[@"manifest_hash"] isKindOfClass:[NSString class]] ? root[@"manifest_hash"] : @"";
    m.abiHash = [root[@"abi_hash"] isKindOfClass:[NSString class]] ? root[@"abi_hash"] : @"";

    NSMutableSet<NSString *> *abiSet = [NSMutableSet set];
    if ([root[@"abi_headers"] isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)root[@"abi_headers"]) {
            if ([item isKindOfClass:[NSString class]]) {
                [abiSet addObject:item];
            }
        }
    }
    m.abiHeaders = [abiSet copy];

    NSMutableDictionary<NSString *, NSString *> *paths = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *hashes = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *synthRev = [NSMutableDictionary dictionary];

    for (id k in libs) {
        if (![k isKindOfClass:[NSString class]]) continue;
        NSString *libName = (NSString *)k;
        id v = libs[libName];
        if (![v isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *ld = (NSDictionary *)v;
        NSString *path = [ld[@"path"] isKindOfClass:[NSString class]] ? ld[@"path"] : nil;
        if (!path || path.length == 0) {
            if (err) {
                *err = sp_make_error(14, [NSString stringWithFormat:@"manifest library '%@' missing 'path'", libName]);
            }
            return nil;
        }
        paths[libName] = path;

        NSString *h = nil;
        if ([ld[@"sha256"] isKindOfClass:[NSString class]] && [ld[@"sha256"] length] > 0) {
            h = ld[@"sha256"];
        } else if ([ld[@"air_set_hash"] isKindOfClass:[NSString class]] && [ld[@"air_set_hash"] length] > 0) {
            h = ld[@"air_set_hash"];
        } else if (m.manifestHash.length > 0) {
            h = m.manifestHash;
        }
        if (h) hashes[libName] = h;

        for (NSString *listKey in @[ @"units", @"deps" ]) {
            id arr = ld[listKey];
            if (![arr isKindOfClass:[NSArray class]]) continue;
            for (id dep in (NSArray *)arr) {
                if (![dep isKindOfClass:[NSString class]]) continue;
                NSMutableSet<NSString *> *s = synthRev[dep];
                if (!s) {
                    s = [NSMutableSet set];
                    synthRev[dep] = s;
                }
                [s addObject:libName];
            }
        }
    }
    m.libPaths = [paths copy];
    m.libHashes = [hashes copy];

    NSMutableDictionary<NSString *, NSArray<NSString *> *> *rev = [NSMutableDictionary dictionary];
    if ([root[@"reverse_deps"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *rd = (NSDictionary *)root[@"reverse_deps"];
        for (id k in rd) {
            if (![k isKindOfClass:[NSString class]]) continue;
            id arr = rd[k];
            if (![arr isKindOfClass:[NSArray class]]) continue;
            NSMutableArray<NSString *> *list = [NSMutableArray array];
            for (id ln in (NSArray *)arr) {
                if ([ln isKindOfClass:[NSString class]]) {
                    [list addObject:ln];
                }
            }
            if (list.count > 0) {
                rev[k] = [list copy];
            }
        }
    }
    /* Merge any units/deps not listed in reverse_deps so tracking is complete. */
    for (NSString *dep in synthRev) {
        if (!rev[dep]) {
            rev[dep] = [[synthRev[dep] allObjects] sortedArrayUsingSelector:@selector(compare:)];
        }
    }
    /* Ensure ABI headers are also tracked even if not referenced by reverse_deps. */
    for (NSString *ah in abiSet) {
        if (!rev[ah]) {
            rev[ah] = @[];
        }
    }
    m.reverseDeps = [rev copy];
    return m;
}

@interface SpLibEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *absPath;
@property (nonatomic, copy) NSString *libHash;
@property (nonatomic, strong) id<MTLLibrary> library;
@property (nonatomic, strong) id<MTLBinaryArchive> archive;
@property (nonatomic, copy) NSString *archivePath;
@property (nonatomic, assign) bool archiveDirty; /* guarded by archiveQueue */
@property (nonatomic, assign) bool archiveHadDiskData;
@end
@implementation SpLibEntry
@end

/* Immutable specification of a registered PSO, safe to read on worker threads. */
@interface SpPsoSpec : NSObject {
@public
    SpConstVal consts[SP_MAX_CONSTS];
    uint32_t   constCount;
}
@property (nonatomic, assign) SpPsoHandle handle;
@property (nonatomic, assign) bool isCompute;
@property (nonatomic, copy) NSString *variantKey;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *libName;
@property (nonatomic, copy) NSString *vsName;
@property (nonatomic, copy) NSString *fsName;
@property (nonatomic, copy) NSString *fnName;
@property (nonatomic, copy) MTLRenderPipelineDescriptor *renderDesc;
@property (nonatomic, copy) MTLComputePipelineDescriptor *computeDesc;
@property (nonatomic, assign) SpPsoHandle fallback;
@property (nonatomic, assign) SpPriority priority;
@property (nonatomic, assign) uint32_t minTgSize;
@property (nonatomic, assign) bool tgMultipleOfSimd;
@property (nonatomic, assign) bool optional;
@property (nonatomic, strong) NSData *vsSpecsData; /* array of SpSlotSpec */
@property (nonatomic, strong) NSData *fsSpecsData; /* array of SpSlotSpec */
@property (nonatomic, strong) NSData *csSpecsData; /* array of SpSlotSpec */
@end
@implementation SpPsoSpec
@end

@interface SpPsoEntry : NSObject
@property (nonatomic, strong) SpPsoSpec *spec;
@property (nonatomic, strong) id<MTLRenderPipelineState> activeRender;
@property (nonatomic, strong) id<MTLComputePipelineState> activeCompute;
@property (nonatomic, assign) bool ready;
@property (nonatomic, assign) bool failed;
@end
@implementation SpPsoEntry
@end

@interface SpAsyncResult : NSObject
@property (nonatomic, assign) SpPsoHandle handle;
@property (nonatomic, assign) bool isCompute;
@property (nonatomic, assign) bool ok;
@property (nonatomic, assign) bool optionalMissing;
@property (nonatomic, strong) id<MTLRenderPipelineState> renderPso;
@property (nonatomic, strong) id<MTLComputePipelineState> computePso;
@property (nonatomic, copy) NSString *errorMsg;
@end
@implementation SpAsyncResult
@end

@interface SpReloadBatch : NSObject
@property (nonatomic, assign) uint64_t reqGen;
@property (nonatomic, assign) bool ok;
@property (nonatomic, assign) double elapsedMs;
@property (nonatomic, copy) NSString *errorMsg;
@property (nonatomic, strong) NSArray<NSString *> *requestedLibs;
@property (nonatomic, strong) NSDictionary<NSString *, id<MTLLibrary>> *loadedLibs;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *loadedHashes;
@property (nonatomic, strong) NSDictionary<NSNumber *, id> *rebuiltPsos; /* handle -> PSO */
@property (nonatomic, strong) SpManifest *updatedManifest;
@end
@implementation SpReloadBatch
@end

@interface SpImpl : NSObject {
@public
    id<MTLDevice> device;
    NSString *rootDir;
    NSString *manifestPath;
    NSString *cacheDir;
    NSString *pythonBin;
    NSString *osBuild;
    bool shaderValidation;

    size_t archiveMaxBytes;
    uint32_t archiveKeepN;
    uint32_t bootMaxInflight;
    uint32_t liveMaxInflight;
    double pollIntervalS;
    double debounceS;
    bool enableArchive;
    bool strictArchive;
    bool validateReflection;
    bool enableHotReload;
    bool logTelemetry;

    /* Render-thread-owned state */
    NSMutableDictionary<NSString *, SpLibEntry *> *libs;
    NSMutableArray<SpPsoEntry *> *entries; /* index = handle - 1 */
    NSMutableDictionary<NSString *, NSNumber *> *variantMap;
    NSMutableArray<NSMutableArray<id> *> *retireRing; /* SP_RETIRE_FRAMES slots */
    uint64_t frameCounter;
    bool bootPhase;

    NSString *bootAbiHash;
    NSSet<NSString *> *abiHeaders;
    NSDictionary<NSString *, NSArray<NSString *> *> *reverseDeps;
    NSMutableDictionary<NSString *, NSValue *> *fileStamps; /* relPath -> SpFileStamp */
    NSMutableSet<NSString *> *dirtyLibs;
    NSString *abiDirtyPath;
    double lastPollS;
    double lastDirtyS;
    bool reloadInFlight;
    uint64_t reloadReqGen;
    char lastErrorBuf[SP_MAX_ERROR_BYTES];

    /* Queues */
    dispatch_queue_t archiveQueue;
    dispatch_queue_t reloadQueue;
    dispatch_queue_t retireQueue;
    dispatch_queue_t prewarmBootQueue;
    dispatch_queue_t prewarmLiveQueue;
    uint64_t archiveTmpSeq; /* guarded by archiveQueue */

    /* Shared pre-warm scheduler & completion state (guarded by schedMutex) */
    pthread_mutex_t schedMutex;
    pthread_cond_t schedCond;
    NSMutableArray<NSMutableArray<SpPsoSpec *> *> *prioQueues; /* SP_PRIO_COUNT */
    NSMutableDictionary<NSString *, SpLibEntry *> *prewarmLibSnap;
    uint32_t inflightByPrio[SP_PRIO_COUNT];
    uint32_t totalInflight;
    bool shuttingDown;
    NSMutableArray<SpAsyncResult *> *completedAsync;

    /* Shared stats & reload handoff (guarded by lock) */
    os_unfair_lock lock;
    SpStats stats;
    SpReloadBatch *pendingReload;
    NSTask *activeTask;
    uint64_t latestReloadReqGen;
}
@end

@implementation SpImpl
- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&schedMutex, NULL);
        pthread_cond_init(&schedCond, NULL);
        lock = OS_UNFAIR_LOCK_INIT;
        libs = [NSMutableDictionary dictionary];
        entries = [NSMutableArray array];
        variantMap = [NSMutableDictionary dictionary];
        retireRing = [NSMutableArray arrayWithCapacity:SP_RETIRE_FRAMES];
        for (uint32_t i = 0; i < SP_RETIRE_FRAMES; i++) {
            [retireRing addObject:[NSMutableArray array]];
        }
        fileStamps = [NSMutableDictionary dictionary];
        dirtyLibs = [NSMutableSet set];
        prioQueues = [NSMutableArray arrayWithCapacity:SP_PRIO_COUNT];
        for (uint32_t i = 0; i < SP_PRIO_COUNT; i++) {
            [prioQueues addObject:[NSMutableArray array]];
        }
        prewarmLibSnap = [NSMutableDictionary dictionary];
        completedAsync = [NSMutableArray array];
        lastPollS = -1e30;
        lastDirtyS = -1e30;
        bootPhase = true;
        lastErrorBuf[0] = '\0';
    }
    return self;
}

- (void)dealloc {
    pthread_cond_destroy(&schedCond);
    pthread_mutex_destroy(&schedMutex);
}
@end

struct ShaderPipeline {
    const void *implRef; /* CFBridgingRetain(SpImpl *) */
};

static inline SpImpl *sp_impl(const ShaderPipeline *sp) {
    return sp ? (__bridge SpImpl *)sp->implRef : nil;
}

static void sp_set_last_error(SpImpl *im, NSString *msg) {
    if (!msg || msg.length == 0) {
        im->lastErrorBuf[0] = '\0';
        return;
    }
    const char *utf8 = msg.UTF8String;
    if (!utf8) {
        im->lastErrorBuf[0] = '\0';
        return;
    }
    size_t n = strlen(utf8);
    if (n >= sizeof(im->lastErrorBuf)) {
        n = sizeof(im->lastErrorBuf) - 1;
    }
    memcpy(im->lastErrorBuf, utf8, n);
    im->lastErrorBuf[n] = '\0';
}

/* -------------------------------------------------------------------------- */
/* Binary Archive Management                                                  */
/* -------------------------------------------------------------------------- */

static NSString *sp_archive_prefix_for_lib(NSString *libName) {
    return [NSString stringWithFormat:@"sp_v1_%@__", sp_sanitize_token(libName, 48)];
}

static NSString *sp_archive_path(SpImpl *im, NSString *libName, NSString *libHash) {
    NSString *prefix = sp_archive_prefix_for_lib(libName);
    NSString *hashTok = sp_sanitize_token(libHash, 16);
    NSString *osTok = sp_sanitize_token(im->osBuild, 24);
    NSString *valSuffix = im->shaderValidation ? @"_val" : @"";
    NSString *file = [NSString stringWithFormat:@"%@%016llx_%@_%@%@.binarchive",
                      prefix,
                      (unsigned long long)im->device.registryID,
                      osTok,
                      hashTok,
                      valSuffix];
    return [im->cacheDir stringByAppendingPathComponent:file];
}

static void sp_prune_archives_locked(NSString *cacheDir, size_t maxBytes, uint32_t keepPerLib) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:cacheDir error:&err];
    if (!names) return;

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *full = [cacheDir stringByAppendingPathComponent:name];
        if ([name containsString:@".binarchive.tmp."]) {
            /* Clean up orphaned temp files from dead processes. */
            struct stat st;
            if (stat(full.fileSystemRepresentation, &st) == 0) {
                time_t now = time(NULL);
                if (now > st.st_mtime && (now - st.st_mtime) > 300) {
                    (void)unlink(full.fileSystemRepresentation);
                }
            }
            continue;
        }
        if (![name hasSuffix:@".binarchive"]) continue;
        struct stat st;
        if (stat(full.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) continue;

        /* Extract library prefix (between "sp_v1_" and "__"). */
        NSString *libKey = @"_other";
        if ([name hasPrefix:@"sp_v1_"]) {
            NSRange sep = [name rangeOfString:@"__" options:0 range:NSMakeRange(6, name.length - 6)];
            if (sep.location != NSNotFound) {
                libKey = [name substringWithRange:NSMakeRange(6, sep.location - 6)];
            }
        }
        double mtime = (double)st.st_mtimespec.tv_sec + (double)st.st_mtimespec.tv_nsec * 1e-9;
        [items addObject:@{
            @"path": full,
            @"lib": libKey,
            @"mtime": @(mtime),
            @"size": @((unsigned long long)st.st_size),
        }];
    }

    /* Sort newest first (LRU: oldest at the tail get evicted). */
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ma = [a[@"mtime"] doubleValue];
        double mb = [b[@"mtime"] doubleValue];
        if (ma > mb) return NSOrderedAscending;
        if (ma < mb) return NSOrderedDescending;
        return [a[@"path"] compare:b[@"path"]];
    }];

    NSMutableDictionary<NSString *, NSNumber *> *seenPerLib = [NSMutableDictionary dictionary];
    uint64_t totalBytes = 0;
    for (NSDictionary *it in items) {
        NSString *path = it[@"path"];
        NSString *libKey = it[@"lib"];
        uint64_t sz = [it[@"size"] unsignedLongLongValue];
        uint32_t cnt = [seenPerLib[libKey] unsignedIntValue];

        bool overKeep = (keepPerLib > 0 && cnt >= keepPerLib);
        bool overSize = (maxBytes > 0 && (totalBytes + sz) > (uint64_t)maxBytes);
        if (overKeep || overSize) {
            (void)unlink(path.fileSystemRepresentation);
        } else {
            seenPerLib[libKey] = @(cnt + 1u);
            totalBytes += sz;
        }
    }
}

static void sp_open_archive_for_lib(SpImpl *im, SpLibEntry *entry) {
    if (!im->enableArchive) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *dirErr = nil;
    if (![fm createDirectoryAtPath:im->cacheDir
       withIntermediateDirectories:YES
                        attributes:nil
                             error:&dirErr]) {
        NSLog(@"[ShaderForge] warning: cannot create cache dir %@: %@", im->cacheDir, dirErr.localizedDescription);
        return;
    }

    NSString *path = sp_archive_path(im, entry.name, entry.libHash);
    entry.archivePath = path;
    entry.archiveDirty = false;
    entry.archiveHadDiskData = false;

    MTLBinaryArchiveDescriptor *bd = [[MTLBinaryArchiveDescriptor alloc] init];
    if ([fm fileExistsAtPath:path]) {
        bd.url = [NSURL fileURLWithPath:path];
        NSError *loadErr = nil;
        id<MTLBinaryArchive> arch = [im->device newBinaryArchiveWithDescriptor:bd error:&loadErr];
        if (arch) {
            arch.label = [NSString stringWithFormat:@"sp.%@", entry.name];
            entry.archive = arch;
            entry.archiveHadDiskData = true;
            sp_touch_mtime(path);
            return;
        }
        /* Corrupt or incompatible archive: unlink and recreate empty. */
        NSLog(@"[ShaderForge] recreating invalid binary archive %@: %@",
              path.lastPathComponent, loadErr.localizedDescription);
        (void)unlink(path.fileSystemRepresentation);
        bd.url = nil;
    }

    NSError *newErr = nil;
    id<MTLBinaryArchive> empty = [im->device newBinaryArchiveWithDescriptor:bd error:&newErr];
    if (empty) {
        empty.label = [NSString stringWithFormat:@"sp.%@", entry.name];
        entry.archive = empty;
    } else {
        NSLog(@"[ShaderForge] warning: failed to create empty binary archive for '%@': %@",
              entry.name, newErr.localizedDescription);
    }
}

static void sp_enqueue_archive_add_render(SpImpl *im,
                                          SpLibEntry *libEntry,
                                          MTLRenderPipelineDescriptor *desc) {
    if (!im->enableArchive || !libEntry || !libEntry.archive) return;
    MTLRenderPipelineDescriptor *copy = [desc copy];
    copy.binaryArchives = nil;
    id<MTLBinaryArchive> arch = libEntry.archive;
    dispatch_async(im->archiveQueue, ^{
        NSError *err = nil;
        if ([arch addRenderPipelineFunctionsWithDescriptor:copy error:&err]) {
            libEntry.archiveDirty = true;
        }
    });
}

static void sp_enqueue_archive_add_compute(SpImpl *im,
                                           SpLibEntry *libEntry,
                                           MTLComputePipelineDescriptor *desc) {
    if (!im->enableArchive || !libEntry || !libEntry.archive) return;
    MTLComputePipelineDescriptor *copy = [desc copy];
    copy.binaryArchives = nil;
    id<MTLBinaryArchive> arch = libEntry.archive;
    dispatch_async(im->archiveQueue, ^{
        NSError *err = nil;
        if ([arch addComputePipelineFunctionsWithDescriptor:copy error:&err]) {
            libEntry.archiveDirty = true;
        }
    });
}

static void sp_serialize_archive_on_queue(SpImpl *im, SpLibEntry *entry) {
    if (!entry.archive || !entry.archivePath || !entry.archiveDirty) return;
    uint64_t seq = ++im->archiveTmpSeq;
    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp.%d.%llu",
                         entry.archivePath, (int)getpid(), (unsigned long long)seq];
    NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath];
    NSError *err = nil;
    if (![entry.archive serializeToURL:tmpUrl error:&err]) {
        NSLog(@"[ShaderForge] warning: failed to serialize archive '%@': %@",
              entry.name, err.localizedDescription);
        (void)unlink(tmpPath.fileSystemRepresentation);
        return;
    }
    struct stat st;
    if (stat(tmpPath.fileSystemRepresentation, &st) != 0 ||
        st.st_size <= 0 ||
        (im->archiveMaxBytes > 0 && (uint64_t)st.st_size > (uint64_t)im->archiveMaxBytes)) {
        NSLog(@"[ShaderForge] warning: archive '%@' exceeds max size or is empty; discarding",
              entry.name);
        (void)unlink(tmpPath.fileSystemRepresentation);
        return;
    }
    if (rename(tmpPath.fileSystemRepresentation, entry.archivePath.fileSystemRepresentation) != 0) {
        NSLog(@"[ShaderForge] warning: rename archive '%@' failed: %s",
              entry.name, strerror(errno));
        (void)unlink(tmpPath.fileSystemRepresentation);
        return;
    }
    entry.archiveDirty = false;
    entry.archiveHadDiskData = true;
}

/* -------------------------------------------------------------------------- */
/* Canonical Variant Keys & Function Specialization                           */
/* -------------------------------------------------------------------------- */

static bool sp_copy_and_sort_consts(const SpConstVal *src,
                                    uint32_t count,
                                    SpConstVal dst[SP_MAX_CONSTS],
                                    NSString * __autoreleasing *outErr) {
    if (count > SP_MAX_CONSTS) {
        if (outErr) {
            *outErr = [NSString stringWithFormat:@"const_count %u exceeds SP_MAX_CONSTS (%u)",
                       count, (uint32_t)SP_MAX_CONSTS];
        }
        return false;
    }
    if (count > 0 && !src) {
        if (outErr) *outErr = @"consts pointer is NULL with non-zero const_count";
        return false;
    }
    for (uint32_t i = 0; i < count; i++) {
        if (sp_const_mtl_type(src[i].type) == MTLDataTypeNone) {
            if (outErr) {
                *outErr = [NSString stringWithFormat:@"invalid SpConstType %u at index %u",
                           (uint32_t)src[i].type, src[i].index];
            }
            return false;
        }
        dst[i] = src[i];
    }
    if (count > 1) {
        qsort(dst, count, sizeof(SpConstVal), sp_cmp_const_val);
        for (uint32_t i = 1; i < count; i++) {
            if (dst[i].index == dst[i - 1].index) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:@"duplicate function constant index %u",
                               dst[i].index];
                }
                return false;
            }
        }
    }
    return true;
}

static void sp_append_consts_key(NSMutableString *key, const SpConstVal *consts, uint32_t count) {
    [key appendFormat:@"|fc=%u", count];
    for (uint32_t i = 0; i < count; i++) {
        const SpConstVal *c = &consts[i];
        uint32_t bits = 0;
        switch (c->type) {
            case SP_CONST_BOOL: bits = c->val.b ? 1u : 0u; break;
            case SP_CONST_U32:  bits = c->val.u32; break;
            case SP_CONST_I32:  memcpy(&bits, &c->val.i32, sizeof(bits)); break;
            case SP_CONST_F32:  memcpy(&bits, &c->val.f32, sizeof(bits)); break;
            default: break;
        }
        [key appendFormat:@",%u:%u:%08x", c->index, (uint32_t)c->type, bits];
    }
}

static NSString *sp_make_render_key(const char *lib,
                                    const char *vs,
                                    const char *fs,
                                    const SpConstVal *consts,
                                    uint32_t constCount,
                                    MTLRenderPipelineDescriptor *d) {
    NSMutableString *k = [NSMutableString stringWithFormat:@"R|%s|%s|%s",
                          lib, vs, fs ? fs : ""];
    sp_append_consts_key(k, consts, constCount);
    [k appendFormat:@"|ds=%lu,%lu|sc=%lu|a2c=%d|a2o=%d|rast=%d|topo=%lu",
     (unsigned long)d.depthAttachmentPixelFormat,
     (unsigned long)d.stencilAttachmentPixelFormat,
     (unsigned long)d.rasterSampleCount,
     d.isAlphaToCoverageEnabled ? 1 : 0,
     d.isAlphaToOneEnabled ? 1 : 0,
     d.isRasterizationEnabled ? 1 : 0,
     (unsigned long)d.inputPrimitiveTopology];
    for (NSUInteger i = 0; i < kSpMaxColorAttachments; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[i];
        if (!ca || ca.pixelFormat == MTLPixelFormatInvalid) continue;
        [k appendFormat:@"|c%lu=%lu,wm=%lu,b=%d",
         (unsigned long)i,
         (unsigned long)ca.pixelFormat,
         (unsigned long)ca.writeMask,
         ca.isBlendingEnabled ? 1 : 0];
        if (ca.isBlendingEnabled) {
            [k appendFormat:@",%lu,%lu,%lu,%lu,%lu,%lu",
             (unsigned long)ca.sourceRGBBlendFactor,
             (unsigned long)ca.destinationRGBBlendFactor,
             (unsigned long)ca.rgbBlendOperation,
             (unsigned long)ca.sourceAlphaBlendFactor,
             (unsigned long)ca.destinationAlphaBlendFactor,
             (unsigned long)ca.alphaBlendOperation];
        }
    }
    MTLVertexDescriptor *vd = d.vertexDescriptor;
    if (vd) {
        for (NSUInteger i = 0; i < 31; i++) {
            MTLVertexAttributeDescriptor *a = vd.attributes[i];
            if (a && a.format != MTLVertexFormatInvalid) {
                [k appendFormat:@"|va%lu=%lu,%lu,%lu",
                 (unsigned long)i, (unsigned long)a.format,
                 (unsigned long)a.offset, (unsigned long)a.bufferIndex];
            }
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[i];
            if (l && l.stride != 0) {
                [k appendFormat:@"|vl%lu=%lu,%lu,%lu",
                 (unsigned long)i, (unsigned long)l.stride,
                 (unsigned long)l.stepFunction, (unsigned long)l.stepRate];
            }
        }
    }
    return k;
}

static NSString *sp_make_compute_key(const char *lib,
                                     const char *fn,
                                     const SpConstVal *consts,
                                     uint32_t constCount,
                                     bool tgMultSimd,
                                     NSUInteger maxThreads) {
    NSMutableString *k = [NSMutableString stringWithFormat:@"C|%s|%s", lib, fn];
    sp_append_consts_key(k, consts, constCount);
    [k appendFormat:@"|tms=%d|mt=%lu", tgMultSimd ? 1 : 0, (unsigned long)maxThreads];
    return k;
}

static MTLFunctionConstantValues *sp_build_fcv(const SpConstVal *consts, uint32_t count) {
    if (count == 0) return nil;
    MTLFunctionConstantValues *fcv = [[MTLFunctionConstantValues alloc] init];
    for (uint32_t i = 0; i < count; i++) {
        const SpConstVal *c = &consts[i];
        switch (c->type) {
            case SP_CONST_BOOL: {
                bool v = c->val.b;
                [fcv setConstantValue:&v type:MTLDataTypeBool atIndex:c->index];
                break;
            }
            case SP_CONST_U32: {
                uint32_t v = c->val.u32;
                [fcv setConstantValue:&v type:MTLDataTypeUInt atIndex:c->index];
                break;
            }
            case SP_CONST_I32: {
                int32_t v = c->val.i32;
                [fcv setConstantValue:&v type:MTLDataTypeInt atIndex:c->index];
                break;
            }
            case SP_CONST_F32: {
                float v = c->val.f32;
                [fcv setConstantValue:&v type:MTLDataTypeFloat atIndex:c->index];
                break;
            }
            default:
                break;
        }
    }
    return fcv;
}

static bool sp_validate_function_constants(id<MTLLibrary> lib,
                                           NSString *fnName,
                                           const SpConstVal *consts,
                                           uint32_t constCount,
                                           NSString * __autoreleasing *outErr) {
    id<MTLFunction> raw = [lib newFunctionWithName:fnName];
    if (!raw) return true; /* Missing function will be reported by newFunctionWithDescriptor:. */
    NSDictionary<NSString *, MTLFunctionConstant *> *dict = raw.functionConstantsDictionary;
    if (!dict || dict.count == 0) return true;

    for (NSString *k in dict) {
        MTLFunctionConstant *fc = dict[k];
        const SpConstVal *found = NULL;
        for (uint32_t i = 0; i < constCount; i++) {
            if ((NSUInteger)consts[i].index == fc.index) {
                found = &consts[i];
                break;
            }
        }
        if (!found) {
            if (fc.required) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:
                        @"function '%@' missing required function_constant(%lu) '%@'",
                        fnName, (unsigned long)fc.index, fc.name];
                }
                return false;
            }
        } else {
            MTLDataType want = sp_const_mtl_type(found->type);
            if (want != fc.type) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:
                        @"function '%@' function_constant(%lu) '%@' type mismatch: supplied %s (MTLDataType=%lu), shader expects %lu",
                        fnName, (unsigned long)fc.index, fc.name,
                        sp_const_type_name(found->type), (unsigned long)want, (unsigned long)fc.type];
                }
                return false;
            }
        }
    }
    return true;
}

static id<MTLFunction> sp_load_function(id<MTLLibrary> lib,
                                        NSString *fnName,
                                        const SpConstVal *consts,
                                        uint32_t constCount,
                                        id<MTLBinaryArchive> archive,
                                        bool validateFc,
                                        NSString * __autoreleasing *outErr) {
    if (validateFc) {
        if (!sp_validate_function_constants(lib, fnName, consts, constCount, outErr)) {
            return nil;
        }
    }
    MTLFunctionDescriptor *fd = [[MTLFunctionDescriptor alloc] init];
    fd.name = fnName;
    if (constCount > 0) {
        fd.constantValues = sp_build_fcv(consts, constCount);
        /* Metal requires specializedName to be a valid C/MSL identifier. */
        NSMutableString *specName = [NSMutableString stringWithFormat:@"%@__fc%u", fnName, constCount];
        for (uint32_t i = 0; i < constCount; i++) {
            const SpConstVal *c = &consts[i];
            uint32_t bits = 0;
            switch (c->type) {
                case SP_CONST_BOOL: bits = c->val.b ? 1u : 0u; break;
                case SP_CONST_U32:  bits = c->val.u32; break;
                case SP_CONST_I32:  memcpy(&bits, &c->val.i32, sizeof(bits)); break;
                case SP_CONST_F32:  memcpy(&bits, &c->val.f32, sizeof(bits)); break;
                default: break;
            }
            [specName appendFormat:@"_%ut%uv%08x", c->index, (uint32_t)c->type, bits];
        }
        fd.specializedName = specName;
    }
    if (archive) {
        fd.binaryArchives = @[ archive ];
    }
    NSError *err = nil;
    id<MTLFunction> fn = [lib newFunctionWithDescriptor:fd error:&err];
    if (!fn && outErr) {
        /* Strictly NO silent fallback to unspecialized newFunctionWithName:. */
        *outErr = [NSString stringWithFormat:@"failed to load/specialize function '%@': %@",
                   fnName, err.localizedDescription ?: @"not found"];
    }
    return fn;
}

/* -------------------------------------------------------------------------- */
/* Reflection Validation & Occupancy Reporting                                */
/* -------------------------------------------------------------------------- */

static bool sp_validate_bindings(NSString *stageLabel,
                                 NSArray<id<MTLBinding>> *bindings,
                                 NSData *specsData,
                                 NSString * __autoreleasing *outErr) {
    /* 1. Ban 3-lane vector / padded matrix members in all reflected buffer structs. */
    for (id<MTLBinding> b in bindings) {
        if (b.type == MTLBindingTypeBuffer && [b conformsToProtocol:@protocol(MTLBufferBinding)]) {
            id<MTLBufferBinding> bb = (id<MTLBufferBinding>)b;
            if (bb.bufferStructType) {
                NSString *stErr = nil;
                if (!sp_validate_struct_type(bb.bufferStructType, b.name, 0u, &stErr)) {
                    if (outErr) {
                        *outErr = [NSString stringWithFormat:@"%@ buffer(%lu): %@",
                                   stageLabel, (unsigned long)b.index, stErr];
                    }
                    return false;
                }
            }
        }
    }

    /* 2. Check caller-declared SpSlotSpec[] expectations. */
    if (!specsData || specsData.length == 0) return true;
    const SpSlotSpec *specs = (const SpSlotSpec *)specsData.bytes;
    size_t count = specsData.length / sizeof(SpSlotSpec);
    for (size_t i = 0; i < count; i++) {
        const SpSlotSpec *s = &specs[i];
        id<MTLBinding> match = nil;
        for (id<MTLBinding> b in bindings) {
            if (b.index == (NSUInteger)s->index && b.type == s->type) {
                match = b;
                break;
            }
        }
        if (!match) {
            if (s->optional) continue;
            if (outErr) {
                *outErr = [NSString stringWithFormat:
                    @"%@ missing declared binding type=%ld index=%u",
                    stageLabel, (long)s->type, s->index];
            }
            return false;
        }
        if (s->type == MTLBindingTypeBuffer && [match conformsToProtocol:@protocol(MTLBufferBinding)]) {
            id<MTLBufferBinding> bb = (id<MTLBufferBinding>)match;
            if (s->elem_size > 0 && bb.bufferDataSize != (NSUInteger)s->elem_size) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:
                        @"%@ buffer(%u) '%@' size mismatch: reflected %lu != expected %u",
                        stageLabel, s->index, bb.name,
                        (unsigned long)bb.bufferDataSize, s->elem_size];
                }
                return false;
            }
            if (s->min_align > 0 && bb.bufferAlignment > (NSUInteger)s->min_align) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:
                        @"%@ buffer(%u) '%@' alignment %lu exceeds min_align %u",
                        stageLabel, s->index, bb.name,
                        (unsigned long)bb.bufferAlignment, s->min_align];
                }
                return false;
            }
        } else if (s->type == MTLBindingTypeTexture && [match conformsToProtocol:@protocol(MTLTextureBinding)]) {
            id<MTLTextureBinding> tb = (id<MTLTextureBinding>)match;
            if (tb.textureType != s->tex_type) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:
                        @"%@ texture(%u) '%@' type mismatch: reflected %lu != expected %lu",
                        stageLabel, s->index, tb.name,
                        (unsigned long)tb.textureType, (unsigned long)s->tex_type];
                }
                return false;
            }
            if ((bool)tb.isDepthTexture != s->is_depth) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:
                        @"%@ texture(%u) '%@' depth mismatch: reflected %d != expected %d",
                        stageLabel, s->index, tb.name,
                        tb.isDepthTexture ? 1 : 0, s->is_depth ? 1 : 0];
                }
                return false;
            }
        }
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* Core PSO Compilation (thread-safe; called on render, prewarm, or reload)   */
/* -------------------------------------------------------------------------- */

static bool sp_compile_spec(SpImpl *im,
                            SpPsoSpec *spec,
                            id<MTLLibrary> lib,
                            SpLibEntry *archiveOwner, /* nil during hot-reload */
                            bool isReload,
                            id<MTLRenderPipelineState> __autoreleasing *outRender,
                            id<MTLComputePipelineState> __autoreleasing *outCompute,
                            bool *outOptionalMissing,
                            NSString * __autoreleasing *outErr) {
    if (outOptionalMissing) *outOptionalMissing = false;
    if (!lib) {
        if (outErr) *outErr = [NSString stringWithFormat:@"library '%@' not loaded", spec.libName];
        return false;
    }

    double t0 = sp_now_ms();
    bool useArchive = (!isReload && im->enableArchive && archiveOwner && archiveOwner.archive != nil);
    id<MTLBinaryArchive> arch = useArchive ? archiveOwner.archive : nil;
    bool wantRefl = im->validateReflection;
    MTLPipelineOption reflOpts = wantRefl
        ? (MTLPipelineOptionBindingInfo | MTLPipelineOptionBufferTypeInfo)
        : MTLPipelineOptionNone;

    if (!spec.isCompute) {
        NSString *fnErr = nil;
        id<MTLFunction> vs = sp_load_function(lib, spec.vsName, spec->consts, spec->constCount,
                                              arch, wantRefl, &fnErr);
        if (!vs) {
            if (outErr) *outErr = [NSString stringWithFormat:@"[%@] %@", spec.label, fnErr];
            return false;
        }
        id<MTLFunction> fs = nil;
        if (spec.fsName.length > 0) {
            fs = sp_load_function(lib, spec.fsName, spec->consts, spec->constCount,
                                  arch, wantRefl, &fnErr);
            if (!fs) {
                if (outErr) *outErr = [NSString stringWithFormat:@"[%@] %@", spec.label, fnErr];
                return false;
            }
        }

        MTLRenderPipelineDescriptor *rd = [spec.renderDesc copy];
        rd.label = spec.label;
        rd.vertexFunction = vs;
        rd.fragmentFunction = fs;
        rd.binaryArchives = arch ? @[ arch ] : nil;

        id<MTLRenderPipelineState> pso = nil;
        MTLAutoreleasedRenderPipelineReflection refl = nil;
        NSError *err = nil;
        bool hit = false;

        if (useArchive) {
            pso = [im->device newRenderPipelineStateWithDescriptor:rd
                                                           options:(MTLPipelineOptionFailOnBinaryArchiveMiss | reflOpts)
                                                        reflection:(wantRefl ? &refl : NULL)
                                                             error:&err];
            if (pso) {
                hit = true;
            }
        }

        if (useArchive) {
            os_unfair_lock_lock(&im->lock);
            if (hit) im->stats.archive_hits++;
            else im->stats.archive_misses++;
            os_unfair_lock_unlock(&im->lock);
        }

        if (!pso) {
            if (useArchive && im->strictArchive) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:@"[%@] strict binary archive miss: %@",
                               spec.label, err.localizedDescription ?: @"miss"];
                }
                return false;
            }
            err = nil;
            refl = nil;
            pso = [im->device newRenderPipelineStateWithDescriptor:rd
                                                           options:reflOpts
                                                        reflection:(wantRefl ? &refl : NULL)
                                                             error:&err];
            if (!pso) {
                if (outErr) {
                    *outErr = [NSString stringWithFormat:@"[%@] render PSO compile failed: %@",
                               spec.label, err.localizedDescription ?: @"unknown error"];
                }
                return false;
            }
            if (useArchive) {
                sp_enqueue_archive_add_render(im, archiveOwner, rd);
            }
        }

        if (wantRefl && refl) {
            NSString *vErr = nil;
            NSString *vsTag = [NSString stringWithFormat:@"[%@:vs:%@]", spec.label, spec.vsName];
            if (!sp_validate_bindings(vsTag, refl.vertexBindings, spec.vsSpecsData, &vErr)) {
                os_unfair_lock_lock(&im->lock);
                im->stats.reflection_failures++;
                os_unfair_lock_unlock(&im->lock);
                if (outErr) *outErr = vErr;
                return false;
            }
            if (fs) {
                NSString *fsTag = [NSString stringWithFormat:@"[%@:fs:%@]", spec.label, spec.fsName];
                if (!sp_validate_bindings(fsTag, refl.fragmentBindings, spec.fsSpecsData, &vErr)) {
                    os_unfair_lock_lock(&im->lock);
                    im->stats.reflection_failures++;
                    os_unfair_lock_unlock(&im->lock);
                    if (outErr) *outErr = vErr;
                    return false;
                }
            }
        }

        double dt = sp_now_ms() - t0;
        os_unfair_lock_lock(&im->lock);
        im->stats.last_compile_ms = dt;
        os_unfair_lock_unlock(&im->lock);

        if (outRender) *outRender = pso;
        return true;
    }

    /* Compute PSO (always via MTLComputePipelineDescriptor). */
    if (spec.optional && ![lib.functionNames containsObject:spec.fnName]) {
        if (outOptionalMissing) *outOptionalMissing = true;
        return true;
    }

    NSString *fnErr = nil;
    id<MTLFunction> fn = sp_load_function(lib, spec.fnName, spec->consts, spec->constCount,
                                          arch, wantRefl, &fnErr);
    if (!fn) {
        if (outErr) *outErr = [NSString stringWithFormat:@"[%@] %@", spec.label, fnErr];
        return false;
    }

    MTLComputePipelineDescriptor *cd = spec.computeDesc
        ? [spec.computeDesc copy]
        : [[MTLComputePipelineDescriptor alloc] init];
    cd.label = spec.label;
    cd.computeFunction = fn;
    if (spec.tgMultipleOfSimd) {
        cd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
    }
    cd.binaryArchives = arch ? @[ arch ] : nil;

    id<MTLComputePipelineState> pso = nil;
    MTLAutoreleasedComputePipelineReflection refl = nil;
    NSError *err = nil;
    bool hit = false;

    if (useArchive) {
        pso = [im->device newComputePipelineStateWithDescriptor:cd
                                                        options:(MTLPipelineOptionFailOnBinaryArchiveMiss | reflOpts)
                                                     reflection:(wantRefl ? &refl : NULL)
                                                          error:&err];
        if (pso) {
            hit = true;
        }
    }

    if (useArchive) {
        os_unfair_lock_lock(&im->lock);
        if (hit) im->stats.archive_hits++;
        else im->stats.archive_misses++;
        os_unfair_lock_unlock(&im->lock);
    }

    if (!pso) {
        if (useArchive && im->strictArchive) {
            if (outErr) {
                *outErr = [NSString stringWithFormat:@"[%@] strict binary archive miss: %@",
                           spec.label, err.localizedDescription ?: @"miss"];
            }
            return false;
        }
        err = nil;
        refl = nil;
        pso = [im->device newComputePipelineStateWithDescriptor:cd
                                                        options:reflOpts
                                                     reflection:(wantRefl ? &refl : NULL)
                                                          error:&err];
        if (!pso) {
            if (outErr) {
                *outErr = [NSString stringWithFormat:@"[%@] compute PSO compile failed: %@",
                           spec.label, err.localizedDescription ?: @"unknown error"];
            }
            return false;
        }
        if (useArchive) {
            sp_enqueue_archive_add_compute(im, archiveOwner, cd);
        }
    }

    NSUInteger maxT = pso.maxTotalThreadsPerThreadgroup;
    NSUInteger tew = pso.threadExecutionWidth;
    NSUInteger tgMem = pso.staticThreadgroupMemoryLength;

    if (wantRefl || im->logTelemetry) {
        NSLog(@"[ShaderForge] compute '%@' (%@): maxTotalThreadsPerThreadgroup=%lu threadExecutionWidth=%lu staticThreadgroupMemoryLength=%lu",
              spec.label, spec.fnName, (unsigned long)maxT, (unsigned long)tew, (unsigned long)tgMem);
    }
    if (tgMem > im->device.maxThreadgroupMemoryLength) {
        if (outErr) {
            *outErr = [NSString stringWithFormat:
                @"[%@] staticThreadgroupMemoryLength %lu exceeds device max %lu",
                spec.label, (unsigned long)tgMem, (unsigned long)im->device.maxThreadgroupMemoryLength];
        }
        return false;
    }
    if (spec.minTgSize > 0 && maxT < (NSUInteger)spec.minTgSize) {
        if (outErr) {
            *outErr = [NSString stringWithFormat:
                @"[%@] maxTotalThreadsPerThreadgroup %lu < required min_tg_size %u",
                spec.label, (unsigned long)maxT, spec.minTgSize];
        }
        return false;
    }
    if (tgMem > kSpTgMemWarnBytes) {
        os_unfair_lock_lock(&im->lock);
        im->stats.tg_mem_warnings++;
        os_unfair_lock_unlock(&im->lock);
        if (wantRefl || im->logTelemetry) {
            NSLog(@"[ShaderForge] warning: compute '%@' staticThreadgroupMemoryLength=%lu > %lu (Apple7 occupancy risk)",
                  spec.label, (unsigned long)tgMem, (unsigned long)kSpTgMemWarnBytes);
        }
    }

    if (wantRefl && refl) {
        NSString *vErr = nil;
        NSString *csTag = [NSString stringWithFormat:@"[%@:cs:%@]", spec.label, spec.fnName];
        if (!sp_validate_bindings(csTag, refl.bindings, spec.csSpecsData, &vErr)) {
            os_unfair_lock_lock(&im->lock);
            im->stats.reflection_failures++;
            os_unfair_lock_unlock(&im->lock);
            if (outErr) *outErr = vErr;
            return false;
        }
    }

    double dt = sp_now_ms() - t0;
    os_unfair_lock_lock(&im->lock);
    im->stats.last_compile_ms = dt;
    os_unfair_lock_unlock(&im->lock);

    if (outCompute) *outCompute = pso;
    return true;
}

/* -------------------------------------------------------------------------- */
/* Bounded Priority Async Pre-Warm Scheduler                                  */
/* -------------------------------------------------------------------------- */

static void sp_pump_prewarm_locked(SpImpl *im);

static void sp_dispatch_prewarm_worker(SpImpl *im, SpPsoSpec *spec, SpLibEntry *libEntry, bool useBootQ) {
    dispatch_queue_t q = useBootQ ? im->prewarmBootQueue : im->prewarmLiveQueue;
    uint32_t prio = (uint32_t)spec.priority;
    if (prio >= SP_PRIO_COUNT) prio = SP_PRIO_SPECULATIVE;

    dispatch_async(q, ^{
        @autoreleasepool {
            SpAsyncResult *res = [[SpAsyncResult alloc] init];
            res.handle = spec.handle;
            res.isCompute = spec.isCompute;

            id<MTLRenderPipelineState> rpso = nil;
            id<MTLComputePipelineState> cpso = nil;
            bool optMissing = false;
            NSString *errMsg = nil;
            bool ok = sp_compile_spec(im, spec, libEntry.library, libEntry, false,
                                      &rpso, &cpso, &optMissing, &errMsg);
            res.ok = ok;
            res.optionalMissing = optMissing;
            res.renderPso = rpso;
            res.computePso = cpso;
            res.errorMsg = errMsg;

            os_unfair_lock_lock(&im->lock);
            if (im->stats.async_pending > 0) im->stats.async_pending--;
            if (!ok) im->stats.async_failed++;
            os_unfair_lock_unlock(&im->lock);

            pthread_mutex_lock(&im->schedMutex);
            [im->completedAsync addObject:res];
            if (im->inflightByPrio[prio] > 0) im->inflightByPrio[prio]--;
            if (im->totalInflight > 0) im->totalInflight--;
            sp_pump_prewarm_locked(im);
            pthread_cond_broadcast(&im->schedCond);
            pthread_mutex_unlock(&im->schedMutex);
        }
    });
}

static void sp_pump_prewarm_locked(SpImpl *im) {
    if (im->shuttingDown) return;
    uint32_t cap = im->bootPhase ? im->bootMaxInflight : im->liveMaxInflight;
    if (cap == 0) cap = 1;

    while (im->totalInflight < cap) {
        SpPsoSpec *next = nil;
        uint32_t chosenPrio = 0;
        for (uint32_t p = 0; p < SP_PRIO_COUNT; p++) {
            NSMutableArray<SpPsoSpec *> *q = im->prioQueues[p];
            if (q.count > 0) {
                next = q[0];
                [q removeObjectAtIndex:0];
                chosenPrio = p;
                break;
            }
        }
        if (!next) break;
        SpLibEntry *le = im->prewarmLibSnap[next.libName];
        im->inflightByPrio[chosenPrio]++;
        im->totalInflight++;
        bool useBootQ = (im->bootPhase || chosenPrio == SP_PRIO_BOOT);
        sp_dispatch_prewarm_worker(im, next, le, useBootQ);
    }
}

static void sp_enqueue_prewarm(SpImpl *im, SpPsoSpec *spec, SpLibEntry *libEntry) {
    uint32_t prio = (uint32_t)spec.priority;
    if (prio >= SP_PRIO_COUNT) prio = SP_PRIO_SPECULATIVE;

    os_unfair_lock_lock(&im->lock);
    im->stats.async_pending++;
    os_unfair_lock_unlock(&im->lock);

    pthread_mutex_lock(&im->schedMutex);
    if (libEntry) {
        im->prewarmLibSnap[spec.libName] = libEntry;
    }
    [im->prioQueues[prio] addObject:spec];
    sp_pump_prewarm_locked(im);
    pthread_mutex_unlock(&im->schedMutex);
}

static bool sp_commit_completed_async(SpImpl *im) {
    NSArray<SpAsyncResult *> *batch = nil;
    pthread_mutex_lock(&im->schedMutex);
    if (im->completedAsync.count > 0) {
        batch = [im->completedAsync copy];
        [im->completedAsync removeAllObjects];
    }
    pthread_mutex_unlock(&im->schedMutex);

    if (!batch) return true;
    bool allOk = true;
    for (SpAsyncResult *r in batch) {
        if (r.handle == SP_INVALID_HANDLE || (NSUInteger)(r.handle - 1u) >= im->entries.count) {
            continue;
        }
        SpPsoEntry *e = im->entries[r.handle - 1u];
        if (r.ok) {
            if (r.isCompute) {
                if (!e.activeCompute) e.activeCompute = r.computePso;
            } else {
                if (!e.activeRender) e.activeRender = r.renderPso;
            }
            e.ready = true;
            e.failed = false;
        } else {
            e.failed = true;
            allOk = false;
            sp_set_last_error(im, r.errorMsg);
            NSLog(@"[ShaderForge] async PSO failed: %@", r.errorMsg);
        }
    }
    return allOk;
}

static bool sp_has_pending_up_to_locked(SpImpl *im, uint32_t maxPrio) {
    if (maxPrio >= SP_PRIO_COUNT) maxPrio = SP_PRIO_COUNT - 1u;
    for (uint32_t p = 0; p <= maxPrio; p++) {
        if (im->prioQueues[p].count > 0 || im->inflightByPrio[p] > 0) {
            return true;
        }
    }
    return false;
}

/* -------------------------------------------------------------------------- */
/* File Tracking & Hot-Reload                                                 */
/* -------------------------------------------------------------------------- */

static void sp_snapshot_tracked_files(SpImpl *im) {
    [im->fileStamps removeAllObjects];
    for (NSString *rel in im->reverseDeps) {
        NSString *abs = sp_resolve_path(im->rootDir, rel);
        SpFileStamp st = {0};
        if (abs && sp_stat_file(abs, &st)) {
            im->fileStamps[rel] = [NSValue valueWithBytes:&st objCType:@encode(SpFileStamp)];
        }
    }
}

static bool sp_run_shader_build_single(SpImpl *im,
                                       NSString *libName,
                                       NSString * __autoreleasing *outOutput) {
    NSTask *task = [[NSTask alloc] init];
    if ([im->pythonBin containsString:@"/"]) {
        task.executableURL = [NSURL fileURLWithPath:im->pythonBin];
        task.arguments = @[ @"tools/shader_build.py", @"--single", libName ];
    } else {
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
        task.arguments = @[ im->pythonBin, @"tools/shader_build.py", @"--single", libName ];
    }
    task.currentDirectoryURL = [NSURL fileURLWithPath:im->rootDir];

    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;

    os_unfair_lock_lock(&im->lock);
    im->activeTask = task;
    os_unfair_lock_unlock(&im->lock);

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        os_unfair_lock_lock(&im->lock);
        if (im->activeTask == task) im->activeTask = nil;
        os_unfair_lock_unlock(&im->lock);
        if (outOutput) {
            *outOutput = [NSString stringWithFormat:@"failed to launch shader_build.py: %@",
                          launchErr.localizedDescription ?: @"unknown error"];
        }
        return false;
    }

    /* Drain pipe to EOF BEFORE waitUntilExit to avoid 64 KiB pipe deadlock. */
    NSFileHandle *rd = pipe.fileHandleForReading;
    NSError *readErr = nil;
    NSData *raw = [rd readDataToEndOfFileAndReturnError:&readErr];
    (void)[rd closeAndReturnError:nil];
    [task waitUntilExit];

    os_unfair_lock_lock(&im->lock);
    if (im->activeTask == task) im->activeTask = nil;
    os_unfair_lock_unlock(&im->lock);

    if (outOutput && raw.length > 0) {
        NSUInteger cap = MIN(raw.length, (NSUInteger)(SP_MAX_ERROR_BYTES - 128u));
        NSData *slice = (raw.length > cap) ? [raw subdataWithRange:NSMakeRange(raw.length - cap, cap)] : raw;
        NSString *txt = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
        if (!txt) {
            txt = [[NSString alloc] initWithData:slice encoding:NSISOLatin1StringEncoding];
        }
        *outOutput = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return (task.terminationReason == NSTaskTerminationReasonExit && task.terminationStatus == 0);
}

static void sp_start_reload(SpImpl *im, NSArray<NSString *> *dirtyList) {
    if (dirtyList.count == 0) return;
    im->reloadInFlight = true;
    uint64_t reqGen = ++im->reloadReqGen;

    os_unfair_lock_lock(&im->lock);
    im->latestReloadReqGen = reqGen;
    os_unfair_lock_unlock(&im->lock);

    /* Snapshot affected lib paths and PSO specs on the render thread. */
    NSSet<NSString *> *dirtySet = [NSSet setWithArray:dirtyList];
    NSMutableDictionary<NSString *, NSString *> *libPaths = [NSMutableDictionary dictionary];
    for (NSString *ln in dirtyList) {
        SpLibEntry *le = im->libs[ln];
        if (le) libPaths[ln] = le.absPath;
    }
    NSMutableArray<SpPsoSpec *> *affectedSpecs = [NSMutableArray array];
    for (SpPsoEntry *e in im->entries) {
        if ([dirtySet containsObject:e.spec.libName]) {
            [affectedSpecs addObject:e.spec];
        }
    }
    NSString *bootAbi = im->bootAbiHash;
    NSString *manifestPath = im->manifestPath;
    NSString *rootDir = im->rootDir;

    dispatch_async(im->reloadQueue, ^{
        @autoreleasepool {
            double t0 = sp_now_ms();
            SpReloadBatch *batch = [[SpReloadBatch alloc] init];
            batch.reqGen = reqGen;
            batch.requestedLibs = dirtyList;
            batch.ok = false;

            /* 1. Run `python3 tools/shader_build.py --single <lib>` for each dirty lib. */
            for (NSString *ln in dirtyList) {
                os_unfair_lock_lock(&im->lock);
                bool stale = (im->latestReloadReqGen != reqGen);
                os_unfair_lock_unlock(&im->lock);
                if (stale) {
                    batch.errorMsg = @"superseded";
                    goto publish;
                }
                NSString *out = nil;
                if (!sp_run_shader_build_single(im, ln, &out)) {
                    batch.errorMsg = [NSString stringWithFormat:
                        @"shader_build.py --single %@ failed%@",
                        ln, (out.length > 0) ? [NSString stringWithFormat:@":\n%@", out] : @""];
                    goto publish;
                }
            }

            /* 2. Re-parse manifest if present and enforce ABI-hash lock. */
            {
                NSError *mErr = nil;
                SpManifest *newM = nil;
                if (manifestPath && [[NSFileManager defaultManager] fileExistsAtPath:manifestPath]) {
                    newM = sp_parse_manifest(manifestPath, &mErr);
                    if (!newM) {
                        batch.errorMsg = [NSString stringWithFormat:@"manifest reload failed: %@",
                                          mErr.localizedDescription];
                        goto publish;
                    }
                    if (bootAbi.length > 0 && newM.abiHash.length > 0 &&
                        ![newM.abiHash isEqualToString:bootAbi]) {
                        batch.errorMsg = @"restart required: ABI header changed (abi_hash mismatch)";
                        goto publish;
                    }
                    batch.updatedManifest = newM;
                }

                /* 3. Reload .metallib bytes via newLibraryWithData:. */
                NSMutableDictionary<NSString *, id<MTLLibrary>> *newLibs = [NSMutableDictionary dictionary];
                NSMutableDictionary<NSString *, NSString *> *newHashes = [NSMutableDictionary dictionary];
                for (NSString *ln in dirtyList) {
                    NSString *abs = nil;
                    if (newM && newM.libPaths[ln]) {
                        abs = sp_resolve_path(rootDir, newM.libPaths[ln]);
                    } else {
                        abs = libPaths[ln];
                    }
                    if (!abs) {
                        batch.errorMsg = [NSString stringWithFormat:@"unknown library '%@' during reload", ln];
                        goto publish;
                    }
                    NSString *fbHash = nil;
                    NSError *lErr = nil;
                    id<MTLLibrary> lib = sp_load_metallib_data(im->device, abs, &fbHash, &lErr);
                    if (!lib) {
                        batch.errorMsg = [NSString stringWithFormat:@"failed to reload '%@' (%@): %@",
                                          ln, abs, lErr.localizedDescription];
                        goto publish;
                    }
                    newLibs[ln] = lib;
                    newHashes[ln] = (newM && newM.libHashes[ln]) ? newM.libHashes[ln] : (fbHash ?: @"");
                }

                /* 4. Rebuild ALL affected PSOs off-thread (all-or-nothing, no archive mutation). */
                NSMutableDictionary<NSNumber *, id> *newPsos = [NSMutableDictionary dictionary];
                for (SpPsoSpec *spec in affectedSpecs) {
                    os_unfair_lock_lock(&im->lock);
                    bool stale = (im->latestReloadReqGen != reqGen);
                    os_unfair_lock_unlock(&im->lock);
                    if (stale) {
                        batch.errorMsg = @"superseded";
                        goto publish;
                    }
                    id<MTLLibrary> lib = newLibs[spec.libName];
                    id<MTLRenderPipelineState> rpso = nil;
                    id<MTLComputePipelineState> cpso = nil;
                    bool optMissing = false;
                    NSString *cErr = nil;
                    if (!sp_compile_spec(im, spec, lib, nil, true, &rpso, &cpso, &optMissing, &cErr)) {
                        batch.errorMsg = [NSString stringWithFormat:@"reload PSO failed: %@", cErr];
                        goto publish;
                    }
                    if (spec.isCompute) {
                        if (cpso) newPsos[@(spec.handle)] = cpso;
                    } else {
                        if (rpso) newPsos[@(spec.handle)] = rpso;
                    }
                }

                batch.loadedLibs = newLibs;
                batch.loadedHashes = newHashes;
                batch.rebuiltPsos = newPsos;
                batch.ok = true;
            }

        publish:
            batch.elapsedMs = sp_now_ms() - t0;
            os_unfair_lock_lock(&im->lock);
            im->pendingReload = batch;
            im->stats.last_compile_ms = batch.elapsedMs;
            os_unfair_lock_unlock(&im->lock);
        }
    });
}

static void sp_apply_pending_reload(SpImpl *im, NSMutableArray<id> *retireSlot) {
    SpReloadBatch *batch = nil;
    os_unfair_lock_lock(&im->lock);
    if (im->pendingReload) {
        batch = im->pendingReload;
        im->pendingReload = nil;
    }
    os_unfair_lock_unlock(&im->lock);
    if (!batch) return;

    im->reloadInFlight = false;

    /* Discard stale batch if a newer edit arrived while it was compiling. */
    if (batch.reqGen != im->reloadReqGen) {
        [im->dirtyLibs addObjectsFromArray:batch.requestedLibs];
        return;
    }

    if (!batch.ok) {
        os_unfair_lock_lock(&im->lock);
        im->stats.reload_errors++;
        os_unfair_lock_unlock(&im->lock);
        sp_set_last_error(im, batch.errorMsg);
        NSLog(@"[ShaderForge] hot-reload failed (keeping last-good PSOs): %@", batch.errorMsg);
        return;
    }

    /* All-or-nothing atomic swap on the render thread; retire old objects for 4 frames. */
    for (NSString *ln in batch.loadedLibs) {
        SpLibEntry *le = im->libs[ln];
        if (!le) continue;
        if (le.library) [retireSlot addObject:le.library];
        le.library = batch.loadedLibs[ln];
        if (batch.loadedHashes[ln]) le.libHash = batch.loadedHashes[ln];
    }
    for (NSNumber *hk in batch.rebuiltPsos) {
        SpPsoHandle h = hk.unsignedIntValue;
        if (h == SP_INVALID_HANDLE || (NSUInteger)(h - 1u) >= im->entries.count) continue;
        SpPsoEntry *e = im->entries[h - 1u];
        id newObj = batch.rebuiltPsos[hk];
        if (e.spec.isCompute) {
            if (e.activeCompute) [retireSlot addObject:e.activeCompute];
            e.activeCompute = (id<MTLComputePipelineState>)newObj;
        } else {
            if (e.activeRender) [retireSlot addObject:e.activeRender];
            e.activeRender = (id<MTLRenderPipelineState>)newObj;
        }
        e.ready = true;
        e.failed = false;
    }

    if (batch.updatedManifest) {
        im->reverseDeps = batch.updatedManifest.reverseDeps;
        im->abiHeaders = batch.updatedManifest.abiHeaders;
        sp_snapshot_tracked_files(im);
    }

    sp_set_last_error(im, nil);
    os_unfair_lock_lock(&im->lock);
    im->stats.reload_gen++;
    im->stats.reload_count++;
    uint32_t gen = im->stats.reload_gen;
    os_unfair_lock_unlock(&im->lock);

    NSLog(@"[ShaderForge] hot-reload gen=%u swapped (%lu libs, %lu PSOs) in %.1f ms",
          gen,
          (unsigned long)batch.loadedLibs.count,
          (unsigned long)batch.rebuiltPsos.count,
          batch.elapsedMs);
}

/* -------------------------------------------------------------------------- */
/* Public API                                                                 */
/* -------------------------------------------------------------------------- */

SpConfig sp_default_config(void) {
    return (SpConfig){
        .root_dir           = ".",
        .manifest_path      = NULL,
        .cache_dir          = NULL,
        .python_bin         = "python3",
        .archive_max_bytes  = kSpDefaultArchiveMaxBytes,
        .archive_keep_n     = kSpDefaultArchiveKeepN,
        .boot_max_inflight  = kSpDefaultBootInflight,
        .live_max_inflight  = kSpDefaultLiveInflight,
        .poll_interval_ms   = kSpDefaultPollMs,
        .debounce_ms        = kSpDefaultDebounceMs,
        .enable_archive     = true,
        .strict_archive     = false,
        .validateReflection = false,
        .enable_hot_reload  = true,
        .log_telemetry      = false,
    };
}

ShaderPipeline *sp_create(id<MTLDevice> device,
                          const SpConfig *cfgIn,
                          NSError * __autoreleasing *err) {
    if (!device) {
        if (err) *err = sp_make_error(1, @"sp_create: device is nil");
        return NULL;
    }
    SpConfig cfg = cfgIn ? *cfgIn : sp_default_config();

    SpImpl *im = [[SpImpl alloc] init];
    im->device = device;
    im->rootDir = [[NSString stringWithUTF8String:(cfg.root_dir && cfg.root_dir[0]) ? cfg.root_dir : "."]
                   stringByStandardizingPath];
    if (cfg.manifest_path && cfg.manifest_path[0]) {
        im->manifestPath = sp_resolve_path(im->rootDir, [NSString stringWithUTF8String:cfg.manifest_path]);
    } else {
        im->manifestPath = [im->rootDir stringByAppendingPathComponent:@"build/shaders.manifest.json"];
    }
    if (cfg.cache_dir && cfg.cache_dir[0]) {
        im->cacheDir = [[NSString stringWithUTF8String:cfg.cache_dir] stringByExpandingTildeInPath];
    } else {
        im->cacheDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/bow/shaders"];
    }
    im->pythonBin = [NSString stringWithUTF8String:(cfg.python_bin && cfg.python_bin[0]) ? cfg.python_bin : "python3"];
    im->osBuild = sp_os_build_version();
    const char *sv = getenv("MTL_SHADER_VALIDATION");
    im->shaderValidation = (sv && strcmp(sv, "1") == 0);

    im->archiveMaxBytes = cfg.archive_max_bytes ? cfg.archive_max_bytes : kSpDefaultArchiveMaxBytes;
    im->archiveKeepN = cfg.archive_keep_n ? cfg.archive_keep_n : kSpDefaultArchiveKeepN;
    im->bootMaxInflight = cfg.boot_max_inflight ? cfg.boot_max_inflight : kSpDefaultBootInflight;
    im->liveMaxInflight = cfg.live_max_inflight ? cfg.live_max_inflight : kSpDefaultLiveInflight;
    im->pollIntervalS = (double)(cfg.poll_interval_ms ? cfg.poll_interval_ms : kSpDefaultPollMs) * 1e-3;
    im->debounceS = (double)(cfg.debounce_ms ? cfg.debounce_ms : kSpDefaultDebounceMs) * 1e-3;
    im->enableArchive = cfg.enable_archive;
    im->strictArchive = cfg.strict_archive;
    im->validateReflection = cfg.validateReflection;
    im->enableHotReload = cfg.enable_hot_reload;
    im->logTelemetry = cfg.log_telemetry;

    dispatch_queue_attr_t utilSerial = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    dispatch_queue_attr_t bgSerial = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
    dispatch_queue_attr_t bootConc = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_attr_t liveConc = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0);

    im->archiveQueue = dispatch_queue_create("com.bow.shaderforge.archive", utilSerial);
    im->reloadQueue = dispatch_queue_create("com.bow.shaderforge.reload", utilSerial);
    im->retireQueue = dispatch_queue_create("com.bow.shaderforge.retire", bgSerial);
    im->prewarmBootQueue = dispatch_queue_create("com.bow.shaderforge.prewarm.boot", bootConc);
    im->prewarmLiveQueue = dispatch_queue_create("com.bow.shaderforge.prewarm.live", liveConc);

    if (im->enableArchive) {
        sp_prune_archives_locked(im->cacheDir, im->archiveMaxBytes, im->archiveKeepN);
    }

    /* Load manifest and all declared .metallibs. */
    NSError *mErr = nil;
    SpManifest *manifest = sp_parse_manifest(im->manifestPath, &mErr);
    if (!manifest) {
        if (err) *err = mErr;
        return NULL;
    }
    im->bootAbiHash = manifest.abiHash;
    im->abiHeaders = manifest.abiHeaders;
    im->reverseDeps = manifest.reverseDeps;

    NSArray<NSString *> *sortedNames = [manifest.libPaths.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in sortedNames) {
        NSString *abs = sp_resolve_path(im->rootDir, manifest.libPaths[name]);
        NSString *fbHash = nil;
        NSError *lErr = nil;
        id<MTLLibrary> lib = sp_load_metallib_data(device, abs, &fbHash, &lErr);
        if (!lib) {
            if (err) *err = lErr;
            return NULL;
        }
        SpLibEntry *le = [[SpLibEntry alloc] init];
        le.name = name;
        le.absPath = abs;
        le.libHash = manifest.libHashes[name] ?: (fbHash ?: @"");
        le.library = lib;
        sp_open_archive_for_lib(im, le);
        im->libs[name] = le;
    }

    if (im->enableHotReload) {
        sp_snapshot_tracked_files(im);
    }

    ShaderPipeline *sp = (ShaderPipeline *)calloc(1, sizeof(ShaderPipeline));
    if (!sp) {
        if (err) *err = sp_make_error(99, @"out of memory");
        return NULL;
    }
    sp->implRef = CFBridgingRetain(im);
    return sp;
}

bool sp_load_library(ShaderPipeline *sp,
                     const char *name,
                     const char *path,
                     const char *hash_or_null,
                     NSError * __autoreleasing *err) {
    SpImpl *im = sp_impl(sp);
    if (!im || !name || !name[0] || !path || !path[0]) {
        if (err) *err = sp_make_error(1, @"sp_load_library: invalid arguments");
        return false;
    }
    NSString *nsName = [NSString stringWithUTF8String:name];
    NSString *abs = sp_resolve_path(im->rootDir, [NSString stringWithUTF8String:path]);
    NSString *fbHash = nil;
    id<MTLLibrary> lib = sp_load_metallib_data(im->device, abs, &fbHash, err);
    if (!lib) return false;

    SpLibEntry *le = [[SpLibEntry alloc] init];
    le.name = nsName;
    le.absPath = abs;
    le.libHash = (hash_or_null && hash_or_null[0])
        ? [NSString stringWithUTF8String:hash_or_null]
        : (fbHash ?: @"");
    le.library = lib;
    sp_open_archive_for_lib(im, le);
    im->libs[nsName] = le;
    return true;
}

void sp_destroy(ShaderPipeline *sp) {
    if (!sp) return;
    SpImpl *im = sp_impl(sp);
    if (im) {
        /* Stop queuing new pre-warm jobs and wait for in-flight workers. */
        pthread_mutex_lock(&im->schedMutex);
        im->shuttingDown = true;
        for (uint32_t p = 0; p < SP_PRIO_COUNT; p++) {
            [im->prioQueues[p] removeAllObjects];
        }
        while (im->totalInflight > 0) {
            pthread_cond_wait(&im->schedCond, &im->schedMutex);
        }
        pthread_mutex_unlock(&im->schedMutex);

        /* Terminate any running shader_build.py NSTask and drain queues. */
        os_unfair_lock_lock(&im->lock);
        im->latestReloadReqGen++;
        NSTask *task = im->activeTask;
        os_unfair_lock_unlock(&im->lock);
        if (task && task.isRunning) {
            [task terminate];
        }
        dispatch_sync(im->reloadQueue, ^{});
        dispatch_sync(im->archiveQueue, ^{});
        dispatch_sync(im->retireQueue, ^{});

        CFBridgingRelease(sp->implRef);
        sp->implRef = NULL;
    }
    free(sp);
}

static void sp_wait_for_entry(SpImpl *im, SpPsoEntry *entry) {
    while (!entry.ready && !entry.failed) {
        (void)sp_commit_completed_async(im);
        if (entry.ready || entry.failed) break;
        pthread_mutex_lock(&im->schedMutex);
        if (im->completedAsync.count == 0 && sp_has_pending_up_to_locked(im, SP_PRIO_COUNT - 1u)) {
            pthread_cond_wait(&im->schedCond, &im->schedMutex);
        }
        pthread_mutex_unlock(&im->schedMutex);
    }
}

SpPsoHandle sp_register_render(ShaderPipeline *sp, const SpRenderDesc *d, bool async) {
    SpImpl *im = sp_impl(sp);
    if (!im || !d || !d->lib || !d->vs || !d->desc) {
        if (im) sp_set_last_error(im, @"sp_register_render: missing required field (lib/vs/desc)");
        return SP_INVALID_HANDLE;
    }
    SpConstVal sorted[SP_MAX_CONSTS];
    NSString *cErr = nil;
    if (!sp_copy_and_sort_consts(d->consts, d->const_count, sorted, &cErr)) {
        sp_set_last_error(im, cErr);
        return SP_INVALID_HANDLE;
    }

    NSString *key = sp_make_render_key(d->lib, d->vs, d->fs, sorted, d->const_count, d->desc);
    NSNumber *existing = im->variantMap[key];
    if (existing) {
        SpPsoHandle h = existing.unsignedIntValue;
        if (!async) {
            SpPsoEntry *e = im->entries[h - 1u];
            sp_wait_for_entry(im, e);
            if (e.failed) return SP_INVALID_HANDLE;
        }
        return h;
    }

    NSString *libName = [NSString stringWithUTF8String:d->lib];
    SpLibEntry *le = im->libs[libName];
    if (!le) {
        sp_set_last_error(im, [NSString stringWithFormat:@"sp_register_render: unknown library '%@'", libName]);
        return SP_INVALID_HANDLE;
    }

    SpPsoHandle handle = (SpPsoHandle)(im->entries.count + 1u);
    SpPsoSpec *spec = [[SpPsoSpec alloc] init];
    spec.handle = handle;
    spec.isCompute = false;
    spec.variantKey = key;
    spec.label = d->label ? [NSString stringWithUTF8String:d->label]
                          : [NSString stringWithFormat:@"%s:%s/%s", d->lib, d->vs, d->fs ? d->fs : "-"];
    spec.libName = libName;
    spec.vsName = [NSString stringWithUTF8String:d->vs];
    spec.fsName = (d->fs && d->fs[0]) ? [NSString stringWithUTF8String:d->fs] : nil;
    spec.renderDesc = [d->desc copy];
    spec.fallback = d->fallback;
    spec.priority = (d->priority < SP_PRIO_COUNT) ? d->priority : SP_PRIO_SPECULATIVE;
    spec->constCount = d->const_count;
    if (d->const_count > 0) {
        memcpy(spec->consts, sorted, d->const_count * sizeof(SpConstVal));
    }
    if (d->vs_specs && d->vs_spec_count > 0) {
        spec.vsSpecsData = [NSData dataWithBytes:d->vs_specs length:d->vs_spec_count * sizeof(SpSlotSpec)];
    }
    if (d->fs_specs && d->fs_spec_count > 0) {
        spec.fsSpecsData = [NSData dataWithBytes:d->fs_specs length:d->fs_spec_count * sizeof(SpSlotSpec)];
    }

    SpPsoEntry *entry = [[SpPsoEntry alloc] init];
    entry.spec = spec;

    if (!async) {
        id<MTLRenderPipelineState> pso = nil;
        NSString *errMsg = nil;
        if (!sp_compile_spec(im, spec, le.library, le, false, &pso, NULL, NULL, &errMsg)) {
            sp_set_last_error(im, errMsg);
            return SP_INVALID_HANDLE;
        }
        entry.activeRender = pso;
        entry.ready = true;
    }

    [im->entries addObject:entry];
    im->variantMap[key] = @(handle);
    os_unfair_lock_lock(&im->lock);
    im->stats.pso_count = (uint32_t)im->entries.count;
    os_unfair_lock_unlock(&im->lock);

    if (async) {
        sp_enqueue_prewarm(im, spec, le);
    }
    return handle;
}

SpPsoHandle sp_register_compute(ShaderPipeline *sp, const SpComputeDesc *d, bool async) {
    SpImpl *im = sp_impl(sp);
    if (!im || !d || !d->lib || !d->fn) {
        if (im) sp_set_last_error(im, @"sp_register_compute: missing required field (lib/fn)");
        return SP_INVALID_HANDLE;
    }
    SpConstVal sorted[SP_MAX_CONSTS];
    NSString *cErr = nil;
    if (!sp_copy_and_sort_consts(d->consts, d->const_count, sorted, &cErr)) {
        sp_set_last_error(im, cErr);
        return SP_INVALID_HANDLE;
    }

    bool tms = d->tg_multiple_of_simd ||
               (d->desc && d->desc.threadGroupSizeIsMultipleOfThreadExecutionWidth);
    NSUInteger maxT = d->desc ? d->desc.maxTotalThreadsPerThreadgroup : 0;
    NSString *key = sp_make_compute_key(d->lib, d->fn, sorted, d->const_count, tms, maxT);
    NSNumber *existing = im->variantMap[key];
    if (existing) {
        SpPsoHandle h = existing.unsignedIntValue;
        if (!async) {
            SpPsoEntry *e = im->entries[h - 1u];
            sp_wait_for_entry(im, e);
            if (e.failed) return SP_INVALID_HANDLE;
        }
        return h;
    }

    NSString *libName = [NSString stringWithUTF8String:d->lib];
    SpLibEntry *le = im->libs[libName];
    if (!le) {
        sp_set_last_error(im, [NSString stringWithFormat:@"sp_register_compute: unknown library '%@'", libName]);
        return SP_INVALID_HANDLE;
    }

    SpPsoHandle handle = (SpPsoHandle)(im->entries.count + 1u);
    SpPsoSpec *spec = [[SpPsoSpec alloc] init];
    spec.handle = handle;
    spec.isCompute = true;
    spec.variantKey = key;
    spec.label = d->label ? [NSString stringWithUTF8String:d->label]
                          : [NSString stringWithFormat:@"%s:%s", d->lib, d->fn];
    spec.libName = libName;
    spec.fnName = [NSString stringWithUTF8String:d->fn];
    spec.computeDesc = d->desc ? [d->desc copy] : nil;
    spec.minTgSize = d->min_tg_size;
    spec.tgMultipleOfSimd = tms;
    spec.optional = d->optional;
    spec.priority = (d->priority < SP_PRIO_COUNT) ? d->priority : SP_PRIO_SPECULATIVE;
    spec->constCount = d->const_count;
    if (d->const_count > 0) {
        memcpy(spec->consts, sorted, d->const_count * sizeof(SpConstVal));
    }
    if (d->specs && d->spec_count > 0) {
        spec.csSpecsData = [NSData dataWithBytes:d->specs length:d->spec_count * sizeof(SpSlotSpec)];
    }

    SpPsoEntry *entry = [[SpPsoEntry alloc] init];
    entry.spec = spec;

    if (!async) {
        id<MTLComputePipelineState> pso = nil;
        bool optMissing = false;
        NSString *errMsg = nil;
        if (!sp_compile_spec(im, spec, le.library, le, false, NULL, &pso, &optMissing, &errMsg)) {
            sp_set_last_error(im, errMsg);
            return SP_INVALID_HANDLE;
        }
        entry.activeCompute = pso;
        entry.ready = true;
    }

    [im->entries addObject:entry];
    im->variantMap[key] = @(handle);
    os_unfair_lock_lock(&im->lock);
    im->stats.pso_count = (uint32_t)im->entries.count;
    os_unfair_lock_unlock(&im->lock);

    if (async) {
        sp_enqueue_prewarm(im, spec, le);
    }
    return handle;
}

SpPsoHandle sp_prewarm_render(ShaderPipeline *sp, const SpRenderDesc *d) {
    return sp_register_render(sp, d, true);
}

SpPsoHandle sp_prewarm_compute(ShaderPipeline *sp, const SpComputeDesc *d) {
    return sp_register_compute(sp, d, true);
}

bool sp_wait_prewarm_priority(ShaderPipeline *sp, SpPriority max_prio) {
    SpImpl *im = sp_impl(sp);
    if (!im) return false;

    pthread_mutex_lock(&im->schedMutex);
    while (sp_has_pending_up_to_locked(im, (uint32_t)max_prio)) {
        pthread_cond_wait(&im->schedCond, &im->schedMutex);
    }
    pthread_mutex_unlock(&im->schedMutex);

    bool ok = sp_commit_completed_async(im);
    if (max_prio >= SP_PRIO_BOOT) {
        im->bootPhase = false;
    }
    /* Also report false if any registered entry <= max_prio is in failed state. */
    for (SpPsoEntry *e in im->entries) {
        if (e.spec.priority <= max_prio && e.failed) {
            ok = false;
        }
    }
    return ok;
}

bool sp_wait_prewarm(ShaderPipeline *sp) {
    return sp_wait_prewarm_priority(sp, SP_PRIO_SPECULATIVE);
}

void sp_flush_archives(ShaderPipeline *sp, bool sync) {
    SpImpl *im = sp_impl(sp);
    if (!im || !im->enableArchive) return;
    NSArray<SpLibEntry *> *allLibs = [im->libs.allValues copy];
    NSString *cacheDir = im->cacheDir;
    size_t maxBytes = im->archiveMaxBytes;
    uint32_t keepN = im->archiveKeepN;

    void (^work)(void) = ^{
        @autoreleasepool {
            for (SpLibEntry *le in allLibs) {
                sp_serialize_archive_on_queue(im, le);
            }
            sp_prune_archives_locked(cacheDir, maxBytes, keepN);
        }
    };
    if (sync) {
        dispatch_sync(im->archiveQueue, work);
    } else {
        dispatch_async(im->archiveQueue, work);
    }
}

id<MTLRenderPipelineState> sp_get_render(const ShaderPipeline *sp, SpPsoHandle h) {
    SpImpl *im = sp_impl(sp);
    if (!im || h == SP_INVALID_HANDLE || (NSUInteger)(h - 1u) >= im->entries.count) return nil;
    SpPsoEntry *e = im->entries[h - 1u];
    if (e.spec.isCompute) return nil;
    if (e.activeRender) return e.activeRender;
    SpPsoHandle fb = e.spec.fallback;
    if (fb != SP_INVALID_HANDLE && fb != h && (NSUInteger)(fb - 1u) < im->entries.count) {
        SpPsoEntry *fe = im->entries[fb - 1u];
        if (!fe.spec.isCompute) return fe.activeRender;
    }
    return nil;
}

id<MTLComputePipelineState> sp_get_compute(const ShaderPipeline *sp, SpPsoHandle h) {
    SpImpl *im = sp_impl(sp);
    if (!im || h == SP_INVALID_HANDLE || (NSUInteger)(h - 1u) >= im->entries.count) return nil;
    SpPsoEntry *e = im->entries[h - 1u];
    if (!e.spec.isCompute) return nil;
    return e.activeCompute;
}

id<MTLLibrary> sp_get_library(const ShaderPipeline *sp, const char *lib) {
    SpImpl *im = sp_impl(sp);
    if (!im || !lib || !lib[0]) return nil;
    SpLibEntry *le = im->libs[[NSString stringWithUTF8String:lib]];
    return le ? le.library : nil;
}

void sp_set_hot_reload(ShaderPipeline *sp, bool enabled) {
    SpImpl *im = sp_impl(sp);
    if (!im) return;
    if (enabled) {
        NSString *script = sp_resolve_path(im->rootDir, @"tools/shader_build.py");
        if (!script || ![[NSFileManager defaultManager] fileExistsAtPath:script]) {
            return;
        }
        if (!im->enableHotReload) {
            im->enableHotReload = true;
            sp_snapshot_tracked_files(im);
        }
    } else {
        im->enableHotReload = false;
        [im->dirtyLibs removeAllObjects];
        im->abiDirtyPath = nil;
    }
}

uint32_t sp_poll_reload(ShaderPipeline *sp, double now_s) {
    SpImpl *im = sp_impl(sp);
    if (!im) return 0u;

    /* 1. Drain the 4-frame-old retirement slot asynchronously. */
    NSUInteger slotIdx = (NSUInteger)(im->frameCounter % SP_RETIRE_FRAMES);
    im->frameCounter++;
    NSMutableArray<id> *slot = im->retireRing[slotIdx];
    if (slot.count > 0) {
        NSArray<id> *dead = [slot copy];
        [slot removeAllObjects];
        dispatch_async(im->retireQueue, ^{
            (void)dead;
        });
    }

    /* 2. Commit completed async pre-warm PSOs and any completed reload batch. */
    (void)sp_commit_completed_async(im);
    sp_apply_pending_reload(im, slot);

    /* 3. Throttled stat() poll of tracked .metal/.h files. */
    if (im->enableHotReload && im->reverseDeps.count > 0) {
        if ((now_s - im->lastPollS) >= im->pollIntervalS) {
            im->lastPollS = now_s;
            for (NSString *rel in im->reverseDeps) {
                NSString *abs = sp_resolve_path(im->rootDir, rel);
                SpFileStamp cur = {0};
                if (!abs || !sp_stat_file(abs, &cur)) {
                    /* Ignore transient ENOENT during atomic editor rename. */
                    continue;
                }
                NSValue *prevVal = im->fileStamps[rel];
                if (!prevVal) {
                    im->fileStamps[rel] = [NSValue valueWithBytes:&cur objCType:@encode(SpFileStamp)];
                    continue;
                }
                SpFileStamp prev = {0};
                [prevVal getValue:&prev];
                if (!sp_stamp_equal(&prev, &cur)) {
                    im->fileStamps[rel] = [NSValue valueWithBytes:&cur objCType:@encode(SpFileStamp)];
                    im->lastDirtyS = now_s;
                    if ([im->abiHeaders containsObject:rel]) {
                        im->abiDirtyPath = rel;
                    } else {
                        NSArray<NSString *> *affected = im->reverseDeps[rel];
                        for (NSString *ln in affected) {
                            if (im->libs[ln]) {
                                [im->dirtyLibs addObject:ln];
                            }
                        }
                    }
                    if (im->reloadInFlight) {
                        im->reloadReqGen++;
                        os_unfair_lock_lock(&im->lock);
                        im->latestReloadReqGen = im->reloadReqGen;
                        os_unfair_lock_unlock(&im->lock);
                    }
                }
            }
        }

        /* 4. Debounce and launch background rebuild. */
        if ((im->dirtyLibs.count > 0 || im->abiDirtyPath != nil) &&
            (now_s - im->lastDirtyS) >= im->debounceS) {
            if (im->abiDirtyPath != nil) {
                NSString *msg = [NSString stringWithFormat:
                    @"restart required: ABI header changed (%@)", im->abiDirtyPath];
                sp_set_last_error(im, msg);
                os_unfair_lock_lock(&im->lock);
                im->stats.reload_errors++;
                os_unfair_lock_unlock(&im->lock);
                NSLog(@"[ShaderForge] %@", msg);
                im->abiDirtyPath = nil;
                [im->dirtyLibs removeAllObjects];
            } else if (!im->reloadInFlight) {
                NSArray<NSString *> *list = [[im->dirtyLibs allObjects]
                    sortedArrayUsingSelector:@selector(compare:)];
                [im->dirtyLibs removeAllObjects];
                sp_start_reload(im, list);
            }
        }
    }

    os_unfair_lock_lock(&im->lock);
    uint32_t gen = im->stats.reload_gen;
    os_unfair_lock_unlock(&im->lock);
    return gen;
}

void sp_trigger_reload(ShaderPipeline *sp, const char *lib_or_null) {
    SpImpl *im = sp_impl(sp);
    if (!im) return;
    if (lib_or_null && lib_or_null[0]) {
        NSString *ln = [NSString stringWithUTF8String:lib_or_null];
        if (!im->libs[ln]) {
            sp_set_last_error(im, [NSString stringWithFormat:@"sp_trigger_reload: unknown library '%@'", ln]);
            return;
        }
        [im->dirtyLibs addObject:ln];
    } else {
        [im->dirtyLibs addObjectsFromArray:im->libs.allKeys];
    }
    if (im->dirtyLibs.count == 0) return;
    if (im->reloadInFlight) {
        im->reloadReqGen++;
        os_unfair_lock_lock(&im->lock);
        im->latestReloadReqGen = im->reloadReqGen;
        os_unfair_lock_unlock(&im->lock);
        im->lastDirtyS = -1e30;
    } else {
        NSArray<NSString *> *list = [[im->dirtyLibs allObjects]
            sortedArrayUsingSelector:@selector(compare:)];
        [im->dirtyLibs removeAllObjects];
        sp_start_reload(im, list);
    }
}

const char *sp_last_error(const ShaderPipeline *sp) {
    SpImpl *im = sp_impl(sp);
    return im ? im->lastErrorBuf : "";
}

SpStats sp_get_stats(const ShaderPipeline *sp) {
    SpImpl *im = sp_impl(sp);
    if (!im) return (SpStats){0};
    os_unfair_lock_lock(&im->lock);
    SpStats s = im->stats;
    os_unfair_lock_unlock(&im->lock);
    return s;
}