#import "pbr_textures.h"
#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define PBR_CACHE_MAGIC   0x424F575042523032ULL /* "BOWPBR02" */
#define PBR_CACHE_VERSION 2u
#define PBR_CACHE_ALIGN   256u

typedef struct PbrCacheHeader {
    uint64_t magic;
    uint32_t version;
    uint32_t headerBytes;
    uint64_t hash;
    uint64_t payloadBytes;
    uint32_t pbrDim;
    uint32_t pbrCount;
    uint32_t folDim;
    uint32_t folCount;
    uint32_t detailDim;
    uint32_t brdfDim;
    uint32_t skyDim;
    uint32_t skyMips;
} PbrCacheHeader;

typedef struct PbrCacheLayout {
    NSUInteger pbrAlbedoOff[PBR_MAT_COUNT];
    NSUInteger pbrNrmOff[PBR_MAT_COUNT];
    NSUInteger folAlbedoOff[FOL_CARD_COUNT];
    NSUInteger folNrmOff[FOL_CARD_COUNT];
    NSUInteger detailOff;
    NSUInteger brdfOff;
    NSUInteger skyOff[SKY_IBL_MIPS][6];
    NSUInteger totalBytes;
} PbrCacheLayout;

static NSUInteger pbr_align_up(NSUInteger v, NSUInteger a) {
    return (v + (a - 1u)) & ~(a - 1u);
}

static PbrCacheLayout pbr_make_cache_layout(void) {
    PbrCacheLayout ly;
    memset(&ly, 0, sizeof(ly));
    NSUInteger off = 0u;

    const NSUInteger pbrSlice = (NSUInteger)PBR_TEX_DIM * (NSUInteger)PBR_TEX_DIM * 4u;
    for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++) {
        off = pbr_align_up(off, PBR_CACHE_ALIGN);
        ly.pbrAlbedoOff[i] = off;
        off += pbrSlice;
    }
    for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++) {
        off = pbr_align_up(off, PBR_CACHE_ALIGN);
        ly.pbrNrmOff[i] = off;
        off += pbrSlice;
    }

    const NSUInteger folSlice = (NSUInteger)FOL_TEX_DIM * (NSUInteger)FOL_TEX_DIM * 4u;
    for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++) {
        off = pbr_align_up(off, PBR_CACHE_ALIGN);
        ly.folAlbedoOff[i] = off;
        off += folSlice;
    }
    for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++) {
        off = pbr_align_up(off, PBR_CACHE_ALIGN);
        ly.folNrmOff[i] = off;
        off += folSlice;
    }

    off = pbr_align_up(off, PBR_CACHE_ALIGN);
    ly.detailOff = off;
    off += (NSUInteger)DETAIL_TEX_DIM * (NSUInteger)DETAIL_TEX_DIM * 4u;

    off = pbr_align_up(off, PBR_CACHE_ALIGN);
    ly.brdfOff = off;
    off += (NSUInteger)BRDF_LUT_DIM * (NSUInteger)BRDF_LUT_DIM * 4u;

    for (uint32_t mip = 0u; mip < SKY_IBL_MIPS; mip++) {
        const NSUInteger dim = (NSUInteger)SKY_IBL_DIM >> mip;
        const NSUInteger faceBytes = dim * dim * 8u; /* RGBA16Float */
        for (uint32_t face = 0u; face < 6u; face++) {
            off = pbr_align_up(off, PBR_CACHE_ALIGN);
            ly.skyOff[mip][face] = off;
            off += faceBytes;
        }
    }

    ly.totalBytes = pbr_align_up(off, PBR_CACHE_ALIGN);
    return ly;
}

static uint64_t pbr_fnv1a_mix(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0u; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static bool pbr_fnv1a_stat(uint64_t *h, const char *path) {
    if (!path || !path[0]) return false;
    struct stat st;
    if (stat(path, &st) != 0) return false;
    const uint64_t sz = (uint64_t)st.st_size;
    const int64_t sec = (int64_t)st.st_mtimespec.tv_sec;
    const int64_t nsec = (int64_t)st.st_mtimespec.tv_nsec;
    *h = pbr_fnv1a_mix(*h, &sz, sizeof(sz));
    *h = pbr_fnv1a_mix(*h, &sec, sizeof(sec));
    *h = pbr_fnv1a_mix(*h, &nsec, sizeof(nsec));
    return true;
}

static uint64_t pbr_compute_cache_hash(float sx, float sy, float sz, uint64_t payloadBytes) {
    uint64_t h = 14695981039346656037ULL;
    const uint64_t magic = PBR_CACHE_MAGIC;
    const uint32_t dims[] = {
        PBR_CACHE_VERSION,
        (uint32_t)PBR_TEX_DIM,
        (uint32_t)PBR_MAT_COUNT,
        (uint32_t)FOL_TEX_DIM,
        (uint32_t)FOL_CARD_COUNT,
        (uint32_t)DETAIL_TEX_DIM,
        (uint32_t)BRDF_LUT_DIM,
        (uint32_t)SKY_IBL_DIM,
        (uint32_t)SKY_IBL_MIPS,
    };
    const float sun[3] = { sx, sy, sz };
    h = pbr_fnv1a_mix(h, &magic, sizeof(magic));
    h = pbr_fnv1a_mix(h, dims, sizeof(dims));
    h = pbr_fnv1a_mix(h, &payloadBytes, sizeof(payloadBytes));
    h = pbr_fnv1a_mix(h, sun, sizeof(sun));

    /* Mix pbr.metallib size/mtime if found. */
    bool gotLib = false;
    const char *envLib = getenv("BOW_PBR_METALLIB");
    if (envLib && pbr_fnv1a_stat(&h, envLib)) gotLib = true;
    if (!gotLib) {
        NSString *bundleLib = [[NSBundle mainBundle] pathForResource:@"pbr" ofType:@"metallib"];
        if (bundleLib && pbr_fnv1a_stat(&h, bundleLib.fileSystemRepresentation)) gotLib = true;
    }
    if (!gotLib) {
        static const char *const kLibPaths[] = {
            "pbr.metallib",
            "build/pbr.metallib",
            "bow/build/pbr.metallib",
            "../build/pbr.metallib",
        };
        for (size_t i = 0u; i < sizeof(kLibPaths) / sizeof(kLibPaths[0]); i++) {
            if (pbr_fnv1a_stat(&h, kLibPaths[i])) {
                gotLib = true;
                break;
            }
        }
    }
    const uint8_t libTag = gotLib ? 1u : 0u;
    h = pbr_fnv1a_mix(h, &libTag, sizeof(libTag));

    /* Mix shaders/tex_bake_*.metal + lib/pbr_common.h size/mtime if present. */
    static const char *const kShaders[] = {
        "tex_bake_terrain.metal",
        "tex_bake_arch.metal",
        "tex_bake_foliage.metal",
        "lib/pbr_common.h",
    };
    NSString *home = NSHomeDirectory();
    NSString *homeShaders = home ? [home stringByAppendingPathComponent:@"projects/blood-gpu-game/bow/shaders"] : nil;
    static const char *const kPrefixes[] = {
        "shaders",
        "bow/shaders",
        "../shaders",
    };
    for (size_t s = 0u; s < sizeof(kShaders) / sizeof(kShaders[0]); s++) {
        bool found = false;
        char buf[1024];
        for (size_t p = 0u; p < sizeof(kPrefixes) / sizeof(kPrefixes[0]); p++) {
            snprintf(buf, sizeof(buf), "%s/%s", kPrefixes[p], kShaders[s]);
            if (pbr_fnv1a_stat(&h, buf)) {
                found = true;
                break;
            }
        }
        if (!found && homeShaders) {
            snprintf(buf, sizeof(buf), "%s/%s", homeShaders.fileSystemRepresentation, kShaders[s]);
            found = pbr_fnv1a_stat(&h, buf);
        }
        const uint8_t tag = found ? 1u : 0u;
        h = pbr_fnv1a_mix(h, &tag, sizeof(tag));
    }
    return h;
}

static bool pbr_read_all(int fd, void *dst, size_t len) {
    uint8_t *p = (uint8_t *)dst;
    size_t rem = len;
    while (rem > 0u) {
        const size_t chunk = rem > (64u * 1024u * 1024u) ? (64u * 1024u * 1024u) : rem;
        ssize_t n = read(fd, p, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        rem -= (size_t)n;
    }
    return true;
}

static bool pbr_write_all(int fd, const void *src, size_t len) {
    const uint8_t *p = (const uint8_t *)src;
    size_t rem = len;
    while (rem > 0u) {
        const size_t chunk = rem > (64u * 1024u * 1024u) ? (64u * 1024u * 1024u) : rem;
        ssize_t n = write(fd, p, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        rem -= (size_t)n;
    }
    return true;
}

static NSString *pbr_cache_dir(void) {
    NSString *home = NSHomeDirectory();
    if (!home || home.length == 0u) return nil;
    return [home stringByAppendingPathComponent:@"Library/Caches/bow/pbr"];
}

static bool pbr_commit_and_wait(id<MTLCommandBuffer> cb,
                                const char *stage,
                                double *totalGpuMs,
                                double *maxCbGpuMs) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "[pbr_textures] command buffer '%s' failed (status=%lu): %s\n",
                stage,
                (unsigned long)cb.status,
                cb.error ? cb.error.localizedDescription.UTF8String : "unknown");
        return false;
    }
    const double gms = (cb.GPUEndTime > cb.GPUStartTime)
                           ? (cb.GPUEndTime - cb.GPUStartTime) * 1000.0
                           : 0.0;
    if (totalGpuMs) *totalGpuMs += gms;
    if (maxCbGpuMs && gms > *maxCbGpuMs) *maxCbGpuMs = gms;
    return true;
}

static void pbr_encode_mipgen(id<MTLBlitCommandEncoder> be, const PbrTexBank *bank) {
    /* sRGB views give gamma-correct linear-space filtering. */
    [be generateMipmapsForTexture:bank->pbrAlbedoAo];
    [be generateMipmapsForTexture:bank->pbrNrmRh];
    [be generateMipmapsForTexture:bank->folAlbedoA];
    [be generateMipmapsForTexture:bank->folNrmRt];
    [be generateMipmapsForTexture:bank->detailNrm];
}

static void pbr_encode_cache_blit(id<MTLBlitCommandEncoder> be,
                                  const PbrTexBank *bank,
                                  id<MTLBuffer> buf,
                                  const PbrCacheLayout *ly,
                                  bool upload) {
    const MTLOrigin orig = MTLOriginMake(0u, 0u, 0u);

    const MTLSize pbrSz = MTLSizeMake(PBR_TEX_DIM, PBR_TEX_DIM, 1u);
    const NSUInteger pbrRow = (NSUInteger)PBR_TEX_DIM * 4u;
    const NSUInteger pbrImg = pbrRow * (NSUInteger)PBR_TEX_DIM;
    for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++) {
        if (upload) {
            [be copyFromBuffer:buf sourceOffset:ly->pbrAlbedoOff[i]
                sourceBytesPerRow:pbrRow sourceBytesPerImage:pbrImg sourceSize:pbrSz
                     toTexture:bank->pbrAlbedoAoStorage destinationSlice:i destinationLevel:0u
             destinationOrigin:orig];
            [be copyFromBuffer:buf sourceOffset:ly->pbrNrmOff[i]
                sourceBytesPerRow:pbrRow sourceBytesPerImage:pbrImg sourceSize:pbrSz
                     toTexture:bank->pbrNrmRh destinationSlice:i destinationLevel:0u
             destinationOrigin:orig];
        } else {
            [be copyFromTexture:bank->pbrAlbedoAoStorage sourceSlice:i sourceLevel:0u
                   sourceOrigin:orig sourceSize:pbrSz
                       toBuffer:buf destinationOffset:ly->pbrAlbedoOff[i]
              destinationBytesPerRow:pbrRow destinationBytesPerImage:pbrImg];
            [be copyFromTexture:bank->pbrNrmRh sourceSlice:i sourceLevel:0u
                   sourceOrigin:orig sourceSize:pbrSz
                       toBuffer:buf destinationOffset:ly->pbrNrmOff[i]
              destinationBytesPerRow:pbrRow destinationBytesPerImage:pbrImg];
        }
    }

    const MTLSize folSz = MTLSizeMake(FOL_TEX_DIM, FOL_TEX_DIM, 1u);
    const NSUInteger folRow = (NSUInteger)FOL_TEX_DIM * 4u;
    const NSUInteger folImg = folRow * (NSUInteger)FOL_TEX_DIM;
    for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++) {
        if (upload) {
            [be copyFromBuffer:buf sourceOffset:ly->folAlbedoOff[i]
                sourceBytesPerRow:folRow sourceBytesPerImage:folImg sourceSize:folSz
                     toTexture:bank->folAlbedoAStorage destinationSlice:i destinationLevel:0u
             destinationOrigin:orig];
            [be copyFromBuffer:buf sourceOffset:ly->folNrmOff[i]
                sourceBytesPerRow:folRow sourceBytesPerImage:folImg sourceSize:folSz
                     toTexture:bank->folNrmRt destinationSlice:i destinationLevel:0u
             destinationOrigin:orig];
        } else {
            [be copyFromTexture:bank->folAlbedoAStorage sourceSlice:i sourceLevel:0u
                   sourceOrigin:orig sourceSize:folSz
                       toBuffer:buf destinationOffset:ly->folAlbedoOff[i]
              destinationBytesPerRow:folRow destinationBytesPerImage:folImg];
            [be copyFromTexture:bank->folNrmRt sourceSlice:i sourceLevel:0u
                   sourceOrigin:orig sourceSize:folSz
                       toBuffer:buf destinationOffset:ly->folNrmOff[i]
              destinationBytesPerRow:folRow destinationBytesPerImage:folImg];
        }
    }

    const MTLSize dtlSz = MTLSizeMake(DETAIL_TEX_DIM, DETAIL_TEX_DIM, 1u);
    const NSUInteger dtlRow = (NSUInteger)DETAIL_TEX_DIM * 4u;
    const NSUInteger dtlImg = dtlRow * (NSUInteger)DETAIL_TEX_DIM;
    const MTLSize lutSz = MTLSizeMake(BRDF_LUT_DIM, BRDF_LUT_DIM, 1u);
    const NSUInteger lutRow = (NSUInteger)BRDF_LUT_DIM * 4u;
    const NSUInteger lutImg = lutRow * (NSUInteger)BRDF_LUT_DIM;
    if (upload) {
        [be copyFromBuffer:buf sourceOffset:ly->detailOff
            sourceBytesPerRow:dtlRow sourceBytesPerImage:dtlImg sourceSize:dtlSz
                 toTexture:bank->detailNrm destinationSlice:0u destinationLevel:0u
         destinationOrigin:orig];
        [be copyFromBuffer:buf sourceOffset:ly->brdfOff
            sourceBytesPerRow:lutRow sourceBytesPerImage:lutImg sourceSize:lutSz
                 toTexture:bank->brdfLut destinationSlice:0u destinationLevel:0u
         destinationOrigin:orig];
    } else {
        [be copyFromTexture:bank->detailNrm sourceSlice:0u sourceLevel:0u
               sourceOrigin:orig sourceSize:dtlSz
                   toBuffer:buf destinationOffset:ly->detailOff
          destinationBytesPerRow:dtlRow destinationBytesPerImage:dtlImg];
        [be copyFromTexture:bank->brdfLut sourceSlice:0u sourceLevel:0u
               sourceOrigin:orig sourceSize:lutSz
                   toBuffer:buf destinationOffset:ly->brdfOff
          destinationBytesPerRow:lutRow destinationBytesPerImage:lutImg];
    }

    for (uint32_t mip = 0u; mip < SKY_IBL_MIPS; mip++) {
        const NSUInteger dim = (NSUInteger)SKY_IBL_DIM >> mip;
        const MTLSize skySz = MTLSizeMake(dim, dim, 1u);
        const NSUInteger skyRow = dim * 8u;
        const NSUInteger skyImg = skyRow * dim;
        for (uint32_t face = 0u; face < 6u; face++) {
            if (upload) {
                [be copyFromBuffer:buf sourceOffset:ly->skyOff[mip][face]
                    sourceBytesPerRow:skyRow sourceBytesPerImage:skyImg sourceSize:skySz
                         toTexture:bank->skyIbl destinationSlice:face destinationLevel:mip
                 destinationOrigin:orig];
            } else {
                [be copyFromTexture:bank->skyIbl sourceSlice:face sourceLevel:mip
                       sourceOrigin:orig sourceSize:skySz
                           toBuffer:buf destinationOffset:ly->skyOff[mip][face]
                  destinationBytesPerRow:skyRow destinationBytesPerImage:skyImg];
            }
        }
    }
}

static bool pbr_cache_try_load(id<MTLDevice> dev,
                               id<MTLCommandQueue> queue,
                               const PbrTexBank *bank,
                               const PbrCacheLayout *ly,
                               NSString *cachePath,
                               uint64_t expectedHash,
                               double *gpuMsOut) {
    if (!cachePath) return false;
    int fd = open(cachePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return false;

    struct stat st;
    const uint64_t expectedFileBytes = (uint64_t)sizeof(PbrCacheHeader) + (uint64_t)ly->totalBytes;
    if (fstat(fd, &st) != 0 || (uint64_t)st.st_size != expectedFileBytes) {
        close(fd);
        return false;
    }
    (void)fcntl(fd, F_RDAHEAD, 1);

    PbrCacheHeader hdr;
    if (!pbr_read_all(fd, &hdr, sizeof(hdr))) {
        close(fd);
        return false;
    }
    if (hdr.magic != PBR_CACHE_MAGIC ||
        hdr.version != PBR_CACHE_VERSION ||
        hdr.headerBytes != (uint32_t)sizeof(PbrCacheHeader) ||
        hdr.hash != expectedHash ||
        hdr.payloadBytes != (uint64_t)ly->totalBytes ||
        hdr.pbrDim != PBR_TEX_DIM || hdr.pbrCount != PBR_MAT_COUNT ||
        hdr.folDim != FOL_TEX_DIM || hdr.folCount != FOL_CARD_COUNT ||
        hdr.detailDim != DETAIL_TEX_DIM || hdr.brdfDim != BRDF_LUT_DIM ||
        hdr.skyDim != SKY_IBL_DIM || hdr.skyMips != SKY_IBL_MIPS) {
        close(fd);
        return false;
    }

    id<MTLBuffer> staging = [dev newBufferWithLength:ly->totalBytes
                                             options:MTLResourceStorageModeShared];
    if (!staging) {
        close(fd);
        return false;
    }
    const bool readOk = pbr_read_all(fd, staging.contents, (size_t)ly->totalBytes);
    close(fd);
    if (!readOk) return false;

    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
    if (!cb || !be) return false;
    cb.label = @"bow.v5.pbr_cache_load";
    be.label = @"bow.v5.pbr_cache_load.blit";
    pbr_encode_cache_blit(be, bank, staging, ly, true);
    pbr_encode_mipgen(be, bank);
    [be endEncoding];

    double gms = 0.0;
    if (!pbr_commit_and_wait(cb, "cache_load", &gms, NULL)) return false;
    if (gpuMsOut) *gpuMsOut = gms;
    return true;
}

static void pbr_cache_prune_old(NSString *dir, NSString *keepName) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in entries) {
        if ([name isEqualToString:keepName]) continue;
        if ([name hasPrefix:@"pbr_cache_"] &&
            ([name hasSuffix:@".bin"] || [name rangeOfString:@".bin.tmp"].location != NSNotFound)) {
            NSString *full = [dir stringByAppendingPathComponent:name];
            unlink(full.fileSystemRepresentation);
        }
    }
}

static bool pbr_cache_save(id<MTLDevice> dev,
                           id<MTLCommandQueue> queue,
                           const PbrTexBank *bank,
                           const PbrCacheLayout *ly,
                           NSString *dir,
                           NSString *fileName,
                           uint64_t hash,
                           double *totalGpuMs,
                           double *maxCbGpuMs) {
    if (!dir || !fileName) return false;
    NSError *err = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&err]) {
        fprintf(stderr, "[pbr_textures] cache mkdir failed: %s\n",
                err ? err.localizedDescription.UTF8String : "unknown");
        return false;
    }

    id<MTLBuffer> staging = [dev newBufferWithLength:ly->totalBytes
                                             options:MTLResourceStorageModeShared];
    if (!staging) {
        fprintf(stderr, "[pbr_textures] cache staging alloc failed\n");
        return false;
    }

    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
    if (!cb || !be) return false;
    cb.label = @"bow.v5.pbr_cache_readback";
    be.label = @"bow.v5.pbr_cache_readback.blit";
    pbr_encode_cache_blit(be, bank, staging, ly, false);
    [be endEncoding];
    if (!pbr_commit_and_wait(cb, "cache_readback", totalGpuMs, maxCbGpuMs)) return false;

    NSString *finalPath = [dir stringByAppendingPathComponent:fileName];
    NSString *tmpName = [NSString stringWithFormat:@"%@.tmp.%d", fileName, (int)getpid()];
    NSString *tmpPath = [dir stringByAppendingPathComponent:tmpName];

    int fd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        fprintf(stderr, "[pbr_textures] cache open tmp failed: %s\n", strerror(errno));
        return false;
    }

    PbrCacheHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic        = PBR_CACHE_MAGIC;
    hdr.version      = PBR_CACHE_VERSION;
    hdr.headerBytes  = (uint32_t)sizeof(PbrCacheHeader);
    hdr.hash         = hash;
    hdr.payloadBytes = (uint64_t)ly->totalBytes;
    hdr.pbrDim       = PBR_TEX_DIM;
    hdr.pbrCount     = PBR_MAT_COUNT;
    hdr.folDim       = FOL_TEX_DIM;
    hdr.folCount     = FOL_CARD_COUNT;
    hdr.detailDim    = DETAIL_TEX_DIM;
    hdr.brdfDim      = BRDF_LUT_DIM;
    hdr.skyDim       = SKY_IBL_DIM;
    hdr.skyMips      = SKY_IBL_MIPS;

    bool ok = pbr_write_all(fd, &hdr, sizeof(hdr))
           && pbr_write_all(fd, staging.contents, (size_t)ly->totalBytes);
    if (close(fd) != 0) ok = false;
    if (!ok) {
        unlink(tmpPath.fileSystemRepresentation);
        fprintf(stderr, "[pbr_textures] cache write failed: %s\n", strerror(errno));
        return false;
    }
    if (rename(tmpPath.fileSystemRepresentation, finalPath.fileSystemRepresentation) != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        fprintf(stderr, "[pbr_textures] cache rename failed: %s\n", strerror(errno));
        return false;
    }
    pbr_cache_prune_old(dir, fileName);
    return true;
}

static bool pbr_bake_layer_batch(id<MTLCommandQueue> queue,
                                 id<MTLComputePipelineState> pso,
                                 id<MTLTexture> tex0,
                                 id<MTLTexture> tex1,
                                 MTLSize grid,
                                 MTLSize tg,
                                 uint32_t firstLayer,
                                 uint32_t endLayer,
                                 NSString *label,
                                 double *totalGpuMs,
                                 double *maxCbGpuMs) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
    if (!cb || !ce) {
        fprintf(stderr, "[pbr_textures] failed to create CB/encoder for %s\n", label.UTF8String);
        return false;
    }
    cb.label = label;
    ce.label = label;
    [ce setComputePipelineState:pso];
    [ce setTexture:tex0 atIndex:0];
    [ce setTexture:tex1 atIndex:1];
    for (uint32_t layer = firstLayer; layer < endLayer; layer++) {
        [ce setBytes:&layer length:sizeof(layer) atIndex:0];
        [ce dispatchThreadgroups:grid threadsPerThreadgroup:tg];
    }
    [ce endEncoding];
    return pbr_commit_and_wait(cb, label.UTF8String, totalGpuMs, maxCbGpuMs);
}

static double pbr_now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0.0;
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static NSUInteger pbr_mip_count(NSUInteger dim) {
    NSUInteger mips = 1u;
    while (dim > 1u) {
        dim >>= 1u;
        mips++;
    }
    return mips;
}

static id<MTLComputePipelineState> pbr_make_pso(id<MTLDevice> dev,
                                                id<MTLLibrary> lib,
                                                NSString *name) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) {
        fprintf(stderr, "[pbr_textures] missing compute kernel '%s'\n", name.UTF8String);
        return nil;
    }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) {
        fprintf(stderr, "[pbr_textures] failed to build PSO '%s': %s\n",
                name.UTF8String,
                err ? err.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    return pso;
}

static id<MTLTexture> pbr_make_tex(id<MTLDevice> dev,
                                   MTLTextureType type,
                                   MTLPixelFormat fmt,
                                   NSUInteger dim,
                                   NSUInteger arrayLen,
                                   NSUInteger mipCount,
                                   MTLTextureUsage usage,
                                   NSString *label) {
    MTLTextureDescriptor *td = [[MTLTextureDescriptor alloc] init];
    td.textureType = type;
    td.pixelFormat = fmt;
    td.width = dim;
    td.height = dim;
    td.depth = 1u;
    td.arrayLength = arrayLen;
    td.mipmapLevelCount = mipCount;
    td.sampleCount = 1u;
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) {
        fprintf(stderr, "[pbr_textures] failed to allocate texture '%s' (%lux%lu x%lu mips=%lu)\n",
                label.UTF8String,
                (unsigned long)dim, (unsigned long)dim,
                (unsigned long)arrayLen, (unsigned long)mipCount);
        return nil;
    }
    tex.label = label;
    return tex;
}

void pbr_textures_release(PbrTexBank *bank) {
    if (!bank) return;
    bank->pbrAlbedoAo = nil;
    bank->pbrAlbedoAoStorage = nil;
    bank->pbrNrmRh = nil;
    bank->folAlbedoA = nil;
    bank->folAlbedoAStorage = nil;
    bank->folNrmRt = nil;
    bank->detailNrm = nil;
    bank->brdfLut = nil;
    bank->skyIbl = nil;
    bank->anisoSampler = nil;
    bank->clampSampler = nil;
    bank->bakeWallMs = 0.0;
    bank->bakeGpuMs = 0.0;
    bank->vramBytes = 0u;
}

bool pbr_textures_bake(id<MTLDevice> dev,
                       id<MTLCommandQueue> queue,
                       id<MTLLibrary> pbrLib,
                       float sun_x,
                       float sun_y,
                       float sun_z,
                       PbrTexBank *out) {
    if (!out) return false;
    pbr_textures_release(out);
    if (!dev || !queue || !pbrLib) {
        fprintf(stderr, "[pbr_textures] invalid dev/queue/pbrLib\n");
        return false;
    }

    @autoreleasepool {
        const double t0 = pbr_now_ms();

        const MTLTextureUsage rwUsage =
            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLTextureUsage rwViewUsage =
            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;

        const NSUInteger pbrMips    = pbr_mip_count(PBR_TEX_DIM);
        const NSUInteger folMips    = pbr_mip_count(FOL_TEX_DIM);
        const NSUInteger detailMips = pbr_mip_count(DETAIL_TEX_DIM);

        out->pbrAlbedoAoStorage = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                               PBR_TEX_DIM, PBR_MAT_COUNT, pbrMips, rwViewUsage,
                                               @"bow.v5.pbrAlbedoAo.storage");
        out->pbrNrmRh = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                     PBR_TEX_DIM, PBR_MAT_COUNT, pbrMips, rwUsage,
                                     @"bow.v5.pbrNrmRh");
        out->folAlbedoAStorage = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                              FOL_TEX_DIM, FOL_CARD_COUNT, folMips, rwViewUsage,
                                              @"bow.v5.folAlbedoA.storage");
        out->folNrmRt = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                     FOL_TEX_DIM, FOL_CARD_COUNT, folMips, rwUsage,
                                     @"bow.v5.folNrmRt");
        out->detailNrm = pbr_make_tex(dev, MTLTextureType2D, MTLPixelFormatRGBA8Unorm,
                                      DETAIL_TEX_DIM, 1u, detailMips, rwUsage,
                                      @"bow.v5.detailNrm");
        out->brdfLut = pbr_make_tex(dev, MTLTextureType2D, MTLPixelFormatRG16Float,
                                    BRDF_LUT_DIM, 1u, 1u, rwUsage,
                                    @"bow.v5.brdfLut");
        out->skyIbl = pbr_make_tex(dev, MTLTextureTypeCube, MTLPixelFormatRGBA16Float,
                                   SKY_IBL_DIM, 1u, SKY_IBL_MIPS, rwViewUsage,
                                   @"bow.v5.skyIbl");

        if (!out->pbrAlbedoAoStorage || !out->pbrNrmRh ||
            !out->folAlbedoAStorage || !out->folNrmRt ||
            !out->detailNrm || !out->brdfLut || !out->skyIbl) {
            pbr_textures_release(out);
            return false;
        }

        /* sRGB sample views over the RGBA8Unorm compute-writable backing textures. */
        out->pbrAlbedoAo = [out->pbrAlbedoAoStorage newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];
        out->folAlbedoA  = [out->folAlbedoAStorage  newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];
        if (!out->pbrAlbedoAo || !out->folAlbedoA) {
            fprintf(stderr, "[pbr_textures] failed to create RGBA8Unorm_sRGB texture views\n");
            pbr_textures_release(out);
            return false;
        }
        out->pbrAlbedoAo.label = @"bow.v5.pbrAlbedoAo.srgb";
        out->folAlbedoA.label  = @"bow.v5.folAlbedoA.srgb";

        /* Samplers. */
        MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeRepeat;
        sd.tAddressMode = MTLSamplerAddressModeRepeat;
        sd.rAddressMode = MTLSamplerAddressModeRepeat;
        sd.maxAnisotropy = PBR_MAX_ANISO;
        sd.label = @"bow.v5.aniso16";
        out->anisoSampler = [dev newSamplerStateWithDescriptor:sd];

        MTLSamplerDescriptor *cd = [[MTLSamplerDescriptor alloc] init];
        cd.minFilter = MTLSamplerMinMagFilterLinear;
        cd.magFilter = MTLSamplerMinMagFilterLinear;
        cd.mipFilter = MTLSamplerMipFilterLinear;
        cd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        cd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        cd.rAddressMode = MTLSamplerAddressModeClampToEdge;
        cd.maxAnisotropy = 1u;
        cd.label = @"bow.v5.clamp";
        out->clampSampler = [dev newSamplerStateWithDescriptor:cd];

        if (!out->anisoSampler || !out->clampSampler) {
            fprintf(stderr, "[pbr_textures] failed to create sampler states\n");
            pbr_textures_release(out);
            return false;
        }

        /* Sum only backing storage textures (views alias parent storage). */
        out->vramBytes = (uint64_t)out->pbrAlbedoAoStorage.allocatedSize
                       + (uint64_t)out->pbrNrmRh.allocatedSize
                       + (uint64_t)out->folAlbedoAStorage.allocatedSize
                       + (uint64_t)out->folNrmRt.allocatedSize
                       + (uint64_t)out->detailNrm.allocatedSize
                       + (uint64_t)out->brdfLut.allocatedSize
                       + (uint64_t)out->skyIbl.allocatedSize;

        /* Normalize sun direction (fallback to warm golden-hour angle if degenerate). */
        float slen = sqrtf(sun_x * sun_x + sun_y * sun_y + sun_z * sun_z);
        float sx = 0.62f, sy = 0.34f, sz = -0.707f;
        if (slen > 1e-5f) {
            sx = sun_x / slen;
            sy = sun_y / slen;
            sz = sun_z / slen;
        } else {
            float fl = sqrtf(sx * sx + sy * sy + sz * sz);
            sx /= fl; sy /= fl; sz /= fl;
        }

        /* Fast disk cache lookup (skip PSO compilation completely on warm hit). */
        const char *noCacheEnv = getenv("BOW_PBR_NO_CACHE");
        const bool useCache = !(noCacheEnv && strcmp(noCacheEnv, "1") == 0);
        const PbrCacheLayout cacheLayout = pbr_make_cache_layout();
        const uint64_t cacheHash = useCache
            ? pbr_compute_cache_hash(sx, sy, sz, (uint64_t)cacheLayout.totalBytes)
            : 0u;
        NSString *cacheDir = useCache ? pbr_cache_dir() : nil;
        NSString *cacheName = useCache
            ? [NSString stringWithFormat:@"pbr_cache_v2_%016" PRIx64 ".bin", cacheHash]
            : nil;
        NSString *cachePath = (cacheDir && cacheName)
            ? [cacheDir stringByAppendingPathComponent:cacheName]
            : nil;

        if (useCache && cachePath) {
            double loadGpuMs = 0.0;
            if (pbr_cache_try_load(dev, queue, out, &cacheLayout, cachePath, cacheHash, &loadGpuMs)) {
                out->bakeWallMs = pbr_now_ms() - t0;
                out->bakeGpuMs  = loadGpuMs;
                printf("[pbr_textures] cache HIT (%s) in %.2f ms wall (%.2f ms gpu), VRAM %.2f MB\n",
                       cacheName.UTF8String,
                       out->bakeWallMs, out->bakeGpuMs,
                       (double)out->vramBytes / (1024.0 * 1024.0));
                return true;
            }
        }

        /* Cache miss (or BOW_PBR_NO_CACHE=1): compile compute PSOs & bake. */
        id<MTLComputePipelineState> psoTerrain = pbr_make_pso(dev, pbrLib, @"pbr_bake_terrain");
        id<MTLComputePipelineState> psoArch    = pbr_make_pso(dev, pbrLib, @"pbr_bake_arch");
        id<MTLComputePipelineState> psoFoliage = pbr_make_pso(dev, pbrLib, @"pbr_bake_foliage");
        id<MTLComputePipelineState> psoDetail  = pbr_make_pso(dev, pbrLib, @"pbr_bake_detail");
        id<MTLComputePipelineState> psoBrdf    = pbr_make_pso(dev, pbrLib, @"pbr_bake_brdf_lut");
        id<MTLComputePipelineState> psoSky     = pbr_make_pso(dev, pbrLib, @"pbr_bake_sky_ibl");
        if (!psoTerrain || !psoArch || !psoFoliage || !psoDetail || !psoBrdf || !psoSky) {
            pbr_textures_release(out);
            return false;
        }

        /* Per-mip cube views for pbr_bake_sky_ibl (mip 0..5, all 6 faces). */
        id<MTLTexture> skyMipViews[SKY_IBL_MIPS];
        for (uint32_t mip = 0u; mip < SKY_IBL_MIPS; mip++) {
            skyMipViews[mip] = [out->skyIbl newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float
                                                              textureType:MTLTextureTypeCube
                                                                   levels:NSMakeRange(mip, 1u)
                                                                   slices:NSMakeRange(0u, 6u)];
            if (!skyMipViews[mip]) {
                fprintf(stderr, "[pbr_textures] failed to create skyIbl mip %u view\n", mip);
                pbr_textures_release(out);
                return false;
            }
        }

        /* Watchdog-safe multi-CB bake: 1 layer per CB, committed sequentially. */
        const MTLSize tg16    = MTLSizeMake(16u, 16u, 1u);
        const MTLSize pbrGrid = MTLSizeMake(PBR_TEX_DIM / 16u, PBR_TEX_DIM / 16u, 1u);
        const MTLSize folGrid = MTLSizeMake(FOL_TEX_DIM / 16u, FOL_TEX_DIM / 16u, 1u);
        const MTLSize dtlGrid = MTLSizeMake(DETAIL_TEX_DIM / 16u, DETAIL_TEX_DIM / 16u, 1u);
        const MTLSize lutGrid = MTLSizeMake(BRDF_LUT_DIM / 16u, BRDF_LUT_DIM / 16u, 1u);

        double totalGpuMs = 0.0;
        double maxCbGpuMs = 0.0;
        uint32_t cbCount  = 0u;

        /* 1. Terrain PBR layers 0..5 (1 layer per CB to stay well under 250 ms) */
        for (uint32_t l = 0u; l <= PBR_MAT_SNOW; l++) {
            NSString *lbl = [NSString stringWithFormat:@"bow.v5.pbr_bake.terrain.%u", l];
            if (!pbr_bake_layer_batch(queue, psoTerrain, out->pbrAlbedoAoStorage, out->pbrNrmRh,
                                      pbrGrid, tg16, l, l + 1u, lbl, &totalGpuMs, &maxCbGpuMs)) {
                pbr_textures_release(out);
                return false;
            }
            cbCount++;
        }

        /* 2. Architecture / prop PBR layers 6..13 (1 layer per CB) */
        for (uint32_t l = PBR_MAT_ASHLAR_STONE; l < PBR_MAT_COUNT; l++) {
            NSString *lbl = [NSString stringWithFormat:@"bow.v5.pbr_bake.arch.%u", l];
            if (!pbr_bake_layer_batch(queue, psoArch, out->pbrAlbedoAoStorage, out->pbrNrmRh,
                                      pbrGrid, tg16, l, l + 1u, lbl, &totalGpuMs, &maxCbGpuMs)) {
                pbr_textures_release(out);
                return false;
            }
            cbCount++;
        }

        /* 3. Alpha-cutout foliage cards 0..3 (1 layer per CB) */
        for (uint32_t l = 0u; l < FOL_CARD_COUNT; l++) {
            NSString *lbl = [NSString stringWithFormat:@"bow.v5.pbr_bake.foliage.%u", l];
            if (!pbr_bake_layer_batch(queue, psoFoliage, out->folAlbedoAStorage, out->folNrmRt,
                                      folGrid, tg16, l, l + 1u, lbl, &totalGpuMs, &maxCbGpuMs)) {
                pbr_textures_release(out);
                return false;
            }
            cbCount++;
        }

        /* 4-5. Micro-detail & GGX BRDF LUT (1 CB) */
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
            if (!cb || !ce) {
                fprintf(stderr, "[pbr_textures] failed to create detail/brdf compute CB\n");
                pbr_textures_release(out);
                return false;
            }
            cb.label = @"bow.v5.pbr_bake.detail_brdf";
            ce.label = @"bow.v5.pbr_bake.detail_brdf";

            [ce setComputePipelineState:psoDetail];
            [ce setTexture:out->detailNrm atIndex:0];
            [ce dispatchThreadgroups:dtlGrid threadsPerThreadgroup:tg16];

            [ce setComputePipelineState:psoBrdf];
            [ce setTexture:out->brdfLut atIndex:0];
            [ce dispatchThreadgroups:lutGrid threadsPerThreadgroup:tg16];
            [ce endEncoding];
            if (!pbr_commit_and_wait(cb, "detail_brdf", &totalGpuMs, &maxCbGpuMs)) {
                pbr_textures_release(out);
                return false;
            }
            cbCount++;
        }

        /* 6. Prefiltered sky IBL cubemap (1 CB) */
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
            if (!cb || !ce) {
                fprintf(stderr, "[pbr_textures] failed to create sky_ibl compute CB\n");
                pbr_textures_release(out);
                return false;
            }
            cb.label = @"bow.v5.pbr_bake.sky_ibl";
            ce.label = @"bow.v5.pbr_bake.sky_ibl";

            [ce setComputePipelineState:psoSky];
            for (uint32_t mip = 0u; mip < SKY_IBL_MIPS; mip++) {
                const NSUInteger dim = (NSUInteger)SKY_IBL_DIM >> mip;
                const NSUInteger tw = dim < 16u ? dim : 16u;
                const float rough = (float)mip / (float)(SKY_IBL_MIPS - 1u);
                const float sunDirRough[4] = { sx, sy, sz, rough };
                [ce setTexture:skyMipViews[mip] atIndex:0];
                [ce setBytes:sunDirRough length:sizeof(sunDirRough) atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake(dim / tw, dim / tw, 6u)
                   threadsPerThreadgroup:MTLSizeMake(tw, tw, 1u)];
            }
            [ce endEncoding];
            if (!pbr_commit_and_wait(cb, "sky_ibl", &totalGpuMs, &maxCbGpuMs)) {
                pbr_textures_release(out);
                return false;
            }
            cbCount++;
        }

        /* 7. Generate full mip chains (1 CB) */
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
            if (!cb || !be) {
                fprintf(stderr, "[pbr_textures] failed to create mipgen blit CB\n");
                pbr_textures_release(out);
                return false;
            }
            cb.label = @"bow.v5.pbr_bake.mips";
            be.label = @"bow.v5.pbr_bake.mips";
            pbr_encode_mipgen(be, out);
            [be endEncoding];
            if (!pbr_commit_and_wait(cb, "mips", &totalGpuMs, &maxCbGpuMs)) {
                pbr_textures_release(out);
                return false;
            }
            cbCount++;
        }

        /* 8. Write atomic disk cache (non-fatal on I/O failure). */
        bool savedCache = false;
        double cacheSaveMs = 0.0;
        if (useCache && cacheDir && cacheName) {
            const double tc0 = pbr_now_ms();
            savedCache = pbr_cache_save(dev, queue, out, &cacheLayout,
                                        cacheDir, cacheName, cacheHash,
                                        &totalGpuMs, &maxCbGpuMs);
            cacheSaveMs = pbr_now_ms() - tc0;
        }

        const double t1 = pbr_now_ms();
        out->bakeWallMs = t1 - t0;
        out->bakeGpuMs  = totalGpuMs;

        printf("[pbr_textures] baked %ux%u^2 PBR + %ux%u^2 foliage + detail/brdf/skyIBL "
               "in %.2f ms wall (%.2f ms gpu, %u CBs, max CB %.2f ms), cache=%s (%.1f ms), VRAM %.2f MB\n",
               (unsigned)PBR_MAT_COUNT, (unsigned)PBR_TEX_DIM,
               (unsigned)FOL_CARD_COUNT, (unsigned)FOL_TEX_DIM,
               out->bakeWallMs, out->bakeGpuMs,
               (unsigned)cbCount, maxCbGpuMs,
               savedCache ? "saved" : (useCache ? "failed" : "off"),
               cacheSaveMs,
               (double)out->vramBytes / (1024.0 * 1024.0));
        return true;
    }
}

/* ---- Contact-sheet PPM writer (tiny 3x5 bitmap labels, 2x scaled) ---- */

static uint16_t pbr_glyph3x5(char c) {
    /* 5 rows of 3 bits (MSB = top-left, row 0 in bits 14..12). */
    switch (c) {
        case '0': return 0x7B6Fu; /* 111 101 101 101 111 */
        case '1': return 0x2497u; /* 010 010 010 010 111 */
        case '2': return 0x73E7u; /* 111 001 111 100 111 */
        case '3': return 0x73CFu; /* 111 001 111 001 111 */
        case '4': return 0x5BC9u; /* 101 101 111 001 001 */
        case '5': return 0x79CFu; /* 111 100 111 001 111 */
        case '6': return 0x79EFu; /* 111 100 111 101 111 */
        case '7': return 0x7249u; /* 111 001 001 001 001 */
        case '8': return 0x7BEFu; /* 111 101 111 101 111 */
        case '9': return 0x7BCFu; /* 111 101 111 001 111 */
        case 'A': return 0x2BEBu; /* 010 101 111 101 101 */
        case 'D': return 0x6B6Eu; /* 110 101 101 101 110 */
        case 'F': return 0x79E4u; /* 111 100 111 100 100 */
        case 'L': return 0x4927u; /* 100 100 100 100 111 */
        case 'N': return 0x5FEBu; /* 101 111 111 101 101 */
        case 'R': return 0x6BEBu; /* 110 101 111 101 101 */
        case 'T': return 0x7492u; /* 111 010 010 010 010 */
        default:  return 0u;
    }
}

static void pbr_draw_label(uint8_t *rgb, uint32_t imgW, uint32_t imgH,
                           uint32_t x0, uint32_t y0, const char *txt) {
    const size_t len = strlen(txt);
    if (len == 0u) return;
    const uint32_t scale = 2u;
    const uint32_t pad = 3u;
    const uint32_t bw = (uint32_t)len * 4u * scale - scale + pad * 2u;
    const uint32_t bh = 5u * scale + pad * 2u;
    for (uint32_t dy = 0u; dy < bh; dy++) {
        uint32_t y = y0 + dy;
        if (y >= imgH) break;
        for (uint32_t dx = 0u; dx < bw; dx++) {
            uint32_t x = x0 + dx;
            if (x >= imgW) break;
            uint8_t *p = rgb + ((size_t)y * imgW + x) * 3u;
            p[0] = (uint8_t)(p[0] >> 2);
            p[1] = (uint8_t)(p[1] >> 2);
            p[2] = (uint8_t)(p[2] >> 2);
        }
    }
    for (size_t i = 0u; i < len; i++) {
        uint16_t g = pbr_glyph3x5(txt[i]);
        uint32_t gx = x0 + pad + (uint32_t)i * 4u * scale;
        uint32_t gy = y0 + pad;
        for (uint32_t r = 0u; r < 5u; r++) {
            for (uint32_t c = 0u; c < 3u; c++) {
                if (!((g >> ((4u - r) * 3u + (2u - c))) & 1u)) continue;
                for (uint32_t sy = 0u; sy < scale; sy++) {
                    for (uint32_t sx = 0u; sx < scale; sx++) {
                        uint32_t x = gx + c * scale + sx;
                        uint32_t y = gy + r * scale + sy;
                        if (x >= imgW || y >= imgH) continue;
                        uint8_t *p = rgb + ((size_t)y * imgW + x) * 3u;
                        p[0] = 242u; p[1] = 240u; p[2] = 232u;
                    }
                }
            }
        }
    }
}

typedef enum PbrTileMode {
    TILE_SRGB_ALBEDO = 0,
    TILE_NORMAL_RG   = 1,
    TILE_FOL_ALPHA   = 2,
    TILE_DETAIL_RA   = 3,
} PbrTileMode;

static void pbr_blit_tile(uint8_t *dstRgb, uint32_t imgW, uint32_t imgH,
                          uint32_t col, uint32_t row, uint32_t tile, uint32_t gap,
                          const uint8_t *srcRgba, PbrTileMode mode, const char *label) {
    const uint32_t x0 = gap + col * (tile + gap);
    const uint32_t y0 = gap + row * (tile + gap);
    for (uint32_t y = 0u; y < tile; y++) {
        uint8_t *dr = dstRgb + ((size_t)(y0 + y) * imgW + x0) * 3u;
        const uint8_t *sr = srcRgba + (size_t)y * tile * 4u;
        for (uint32_t x = 0u; x < tile; x++) {
            const uint8_t r = sr[x * 4u + 0u];
            const uint8_t g = sr[x * 4u + 1u];
            const uint8_t b = sr[x * 4u + 2u];
            const uint8_t a = sr[x * 4u + 3u];
            if (mode == TILE_SRGB_ALBEDO) {
                dr[x * 3u + 0u] = r;
                dr[x * 3u + 1u] = g;
                dr[x * 3u + 2u] = b;
            } else if (mode == TILE_NORMAL_RG) {
                float nx = ((float)r / 255.0f) * 2.0f - 1.0f;
                float ny = ((float)g / 255.0f) * 2.0f - 1.0f;
                float nz2 = 1.0f - nx * nx - ny * ny;
                float nz = sqrtf(nz2 > 1e-4f ? nz2 : 1e-4f);
                int bz = (int)lrintf((nz * 0.5f + 0.5f) * 255.0f);
                if (bz < 0) bz = 0;
                if (bz > 255) bz = 255;
                dr[x * 3u + 0u] = r;
                dr[x * 3u + 1u] = g;
                dr[x * 3u + 2u] = (uint8_t)bz;
            } else if (mode == TILE_FOL_ALPHA) {
                uint32_t chk = (((x >> 4u) + (y >> 4u)) & 1u) ? 58u : 34u;
                uint32_t af = (uint32_t)a;
                uint32_t ia = 255u - af;
                dr[x * 3u + 0u] = (uint8_t)((r * af + chk * ia + 127u) / 255u);
                dr[x * 3u + 1u] = (uint8_t)((g * af + chk * ia + 127u) / 255u);
                dr[x * 3u + 2u] = (uint8_t)((b * af + chk * ia + 127u) / 255u);
            } else {
                /* TILE_DETAIL_RA: R=micro-roughness, G=micro-AO, B=micro-AO */
                dr[x * 3u + 0u] = b;
                dr[x * 3u + 1u] = a;
                dr[x * 3u + 2u] = a;
            }
        }
    }
    if (label) pbr_draw_label(dstRgb, imgW, imgH, x0 + 4u, y0 + 4u, label);
}

bool pbr_textures_dump_sheet(id<MTLDevice> dev,
                             id<MTLCommandQueue> queue,
                             const PbrTexBank *bank,
                             const char *ppm_path) {
    if (!dev || !queue || !bank || !ppm_path || !ppm_path[0]) return false;
    if (!bank->pbrAlbedoAoStorage || !bank->pbrNrmRh ||
        !bank->folAlbedoAStorage || !bank->folNrmRt || !bank->detailNrm) {
        fprintf(stderr, "[pbr_textures] dump_sheet: bank is incomplete\n");
        return false;
    }

    @autoreleasepool {
        const uint32_t tile = 256u;
        const uint32_t gap = 4u;
        const uint32_t cols = 8u;
        const uint32_t rows = 5u;
        const NSUInteger rowBytes = (NSUInteger)tile * 4u;
        const NSUInteger tileBytes = rowBytes * (NSUInteger)tile;
        /* 14 PBR albedo + 14 PBR nrm + 4 fol albedo + 4 fol nrm + 1 detail = 37 tiles. */
        const uint32_t totalTiles = PBR_MAT_COUNT * 2u + FOL_CARD_COUNT * 2u + 1u;
        const NSUInteger bufBytes = tileBytes * (NSUInteger)totalTiles;

        id<MTLBuffer> rb = [dev newBufferWithLength:bufBytes options:MTLResourceStorageModeShared];
        if (!rb) {
            fprintf(stderr, "[pbr_textures] dump_sheet: failed to alloc readback buffer\n");
            return false;
        }

        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        if (!cb || !be) return false;
        cb.label = @"bow.v5.pbr_dump_sheet";

        const MTLOrigin orig = MTLOriginMake(0u, 0u, 0u);
        const MTLSize sz = MTLSizeMake(tile, tile, 1u);
        const NSUInteger pbrMip = 2u; /* 1024 >> 2 == 256 */
        const NSUInteger folMip = 1u; /*  512 >> 1 == 256 */
        const NSUInteger dtlMip = 1u; /*  512 >> 1 == 256 */

        uint32_t slot = 0u;
        for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++, slot++) {
            [be copyFromTexture:bank->pbrAlbedoAoStorage sourceSlice:i sourceLevel:pbrMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++, slot++) {
            [be copyFromTexture:bank->pbrNrmRh sourceSlice:i sourceLevel:pbrMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++, slot++) {
            [be copyFromTexture:bank->folAlbedoAStorage sourceSlice:i sourceLevel:folMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++, slot++) {
            [be copyFromTexture:bank->folNrmRt sourceSlice:i sourceLevel:folMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        [be copyFromTexture:bank->detailNrm sourceSlice:0u sourceLevel:dtlMip
               sourceOrigin:orig sourceSize:sz
                   toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
          destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];

        [be endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "[pbr_textures] dump_sheet: blit failed\n");
            return false;
        }

        const uint32_t imgW = cols * tile + (cols + 1u) * gap;
        const uint32_t imgH = rows * tile + (rows + 1u) * gap;
        const size_t imgBytes = (size_t)imgW * (size_t)imgH * 3u;
        uint8_t *img = (uint8_t *)malloc(imgBytes);
        if (!img) return false;
        for (size_t i = 0u; i < (size_t)imgW * (size_t)imgH; i++) {
            img[i * 3u + 0u] = 20u;
            img[i * 3u + 1u] = 22u;
            img[i * 3u + 2u] = 26u;
        }

        const uint8_t *base = (const uint8_t *)rb.contents;
        char lbl[16];
        for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++) {
            uint32_t col = i % 7u;
            uint32_t band = (i / 7u) * 2u;
            snprintf(lbl, sizeof(lbl), "A%02u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, col, band, tile, gap,
                          base + (size_t)i * tileBytes, TILE_SRGB_ALBEDO, lbl);
            snprintf(lbl, sizeof(lbl), "N%02u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, col, band + 1u, tile, gap,
                          base + (size_t)(PBR_MAT_COUNT + i) * tileBytes, TILE_NORMAL_RG, lbl);
        }
        const uint32_t folBase = PBR_MAT_COUNT * 2u;
        for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++) {
            snprintf(lbl, sizeof(lbl), "F%u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, i, 4u, tile, gap,
                          base + (size_t)(folBase + i) * tileBytes, TILE_FOL_ALPHA, lbl);
            snprintf(lbl, sizeof(lbl), "FN%u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, 4u + i, 4u, tile, gap,
                          base + (size_t)(folBase + FOL_CARD_COUNT + i) * tileBytes,
                          TILE_NORMAL_RG, lbl);
        }
        const uint8_t *dtlPtr = base + (size_t)(folBase + FOL_CARD_COUNT * 2u) * tileBytes;
        pbr_blit_tile(img, imgW, imgH, 7u, 0u, tile, gap, dtlPtr, TILE_NORMAL_RG, "DTL");
        pbr_blit_tile(img, imgW, imgH, 7u, 1u, tile, gap, dtlPtr, TILE_DETAIL_RA, "DRA");

        FILE *fp = fopen(ppm_path, "wb");
        if (!fp) {
            fprintf(stderr, "[pbr_textures] dump_sheet: cannot open '%s'\n", ppm_path);
            free(img);
            return false;
        }
        bool ok = (fprintf(fp, "P6\n%u %u\n255\n", (unsigned)imgW, (unsigned)imgH) > 0)
               && (fwrite(img, 1u, imgBytes, fp) == imgBytes);
        if (fclose(fp) != 0) ok = false;
        free(img);
        if (ok) {
            printf("[pbr_textures] wrote contact sheet %ux%u -> %s\n",
                   (unsigned)imgW, (unsigned)imgH, ppm_path);
        }
        return ok;
    }
}