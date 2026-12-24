/*
 * bow v3 — Binary Creature Pack (`creatures.bcr`, BCR1) Loader (ObjC ARC, C23)
 */

#import "creature_pack.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <mach-o/dyld.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void cp_reset(CreaturePack *out) {
    out->vb            = nil;
    out->ib            = nil;
    out->batBuf        = nil;
    out->archMetaBuf   = nil;
    memset(out->archMeta, 0, sizeof(out->archMeta));
    memset(out->slices, 0, sizeof(out->slices));
    memset(&out->quadSlice, 0, sizeof(out->quadSlice));
    out->presentMask   = 0u;
    out->presentCount  = 0u;
    out->totalVerts    = 0u;
    out->totalIndices  = 0u;
    out->totalBoneMats = 0u;
    out->totalBytes    = 0u;
    out->loadedPath[0] = '\0';
}

static NSString *cp_executable_dir(void) {
    uint32_t sz = 0u;
    (void)_NSGetExecutablePath(NULL, &sz);
    if (sz == 0u || sz > 16384u) return nil;
    char *buf = (char *)malloc((size_t)sz + 1u);
    if (buf == NULL) return nil;
    NSString *dir = nil;
    if (_NSGetExecutablePath(buf, &sz) == 0) {
        buf[sz] = '\0';
        NSString *p = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:buf
                                                                                  length:strlen(buf)];
        if (p != nil) {
            dir = [[p stringByResolvingSymlinksInPath] stringByDeletingLastPathComponent];
        }
    }
    free(buf);
    return dir;
}

static NSString *cp_find_pack_path(const char *explicitPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithCapacity:5];

    if (explicitPath != NULL && explicitPath[0] != '\0') {
        NSString *ep = [NSString stringWithUTF8String:explicitPath];
        if (ep != nil) [candidates addObject:ep];
    }

    NSString *exeDir = cp_executable_dir();
    if (exeDir != nil) {
        [candidates addObject:[exeDir stringByAppendingPathComponent:@"creatures.bcr"]];
        NSString *parent = [exeDir stringByDeletingLastPathComponent];
        [candidates addObject:[[parent stringByAppendingPathComponent:@"build"]
                                  stringByAppendingPathComponent:@"creatures.bcr"]];
    }

    [candidates addObject:@"build/creatures.bcr"];

    NSString *resDir = [[NSBundle mainBundle] resourcePath];
    if (resDir.length > 0) {
        [candidates addObject:[[resDir stringByAppendingPathComponent:@"build"]
                                  stringByAppendingPathComponent:@"creatures.bcr"]];
        [candidates addObject:[resDir stringByAppendingPathComponent:@"creatures.bcr"]];
        [candidates addObject:[[resDir stringByAppendingPathComponent:@"assets"]
                                  stringByAppendingPathComponent:@"creatures.bcr"]];
    }

    if (exeDir != nil) {
        NSString *parent = [exeDir stringByDeletingLastPathComponent];
        [candidates addObject:[[parent stringByAppendingPathComponent:@"assets"]
                                  stringByAppendingPathComponent:@"creatures.bcr"]];
    }
    [candidates addObject:@"assets/creatures.bcr"];

    for (NSString *cand in candidates) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:cand isDirectory:&isDir] && !isDir) {
            return cand;
        }
    }
    return nil;
}

static bool cp_range_ok(uint64_t off, uint64_t len, uint64_t fileLen) {
    if ((off & 15u) != 0u) return false;
    if (off > fileLen) return false;
    return len <= (fileLen - off);
}

static bool cp_slice_ok(EnemyMeshSlice sl, uint32_t totalVerts, uint32_t totalIndices) {
    if (sl.indexCount == 0u || (sl.indexCount % 3u) != 0u) return false;
    if (sl.vertexCount == 0u || sl.vertexCount > 65535u) return false;
    if ((uint64_t)sl.baseVertex + (uint64_t)sl.vertexCount > (uint64_t)totalVerts) return false;
    if ((uint64_t)sl.indexOffset + (uint64_t)sl.indexCount > (uint64_t)totalIndices) return false;
    return true;
}

static bool cp_finite_vec4(const float v[4]) {
    return isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]) && isfinite(v[3]);
}

void creature_pack_apply_arch_specs(
    const BcrArchMeta meta[HORDE_ARCH_COUNT],
    HordeArchSpec specs[HORDE_ARCH_COUNT]
) {
    if (meta == NULL || specs == NULL) return;
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        const BcrArchMeta *m = &meta[a];
        if (m->present == 0u) continue;
        if (isfinite(m->radius) && m->radius > 0.05f) {
            specs[a].radius = m->radius;
        }
        if (isfinite(m->height) && m->height > 0.05f) {
            specs[a].height = m->height;
        }
        if (isfinite(m->head_local[1])) {
            specs[a].head_y = m->head_local[1];
        }
        if (isfinite(m->head_local[2])) {
            specs[a].head_part_id = horde_arch_pack_head(
                horde_arch_head_part(specs[a].head_part_id), m->head_local[2]);
        }
        if (isfinite(m->head_local[3]) && m->head_local[3] > 0.02f) {
            specs[a].head_r = m->head_local[3];
        }
        if (specs[a].is_flying == 0u) {
            if (specs[a].radius <= 0.5f) {
                specs[a].hgrid_tier = HGRID_TIER_L0;
            } else if (specs[a].radius <= 1.0f) {
                specs[a].hgrid_tier = HGRID_TIER_L1;
            } else {
                specs[a].hgrid_tier = HGRID_TIER_L2;
            }
        }
    }
}

bool creature_pack_load(
    id<MTLDevice> dev,
    const char *explicitPath,
    CreaturePack *out
) {
    if (out == NULL) return false;
    cp_reset(out);
    if (dev == nil) return false;

    @autoreleasepool {
        NSString *path = cp_find_pack_path(explicitPath);
        if (path == nil) {
            return false;
        }

        NSError *err = nil;
        NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:&err];
        if (data == nil) {
            NSLog(@"[creature_pack] failed to read '%@': %@", path, err.localizedDescription);
            return false;
        }

        const uint64_t fileLen = (uint64_t)data.length;
        if (fileLen < (uint64_t)sizeof(BcrHeader) || fileLen > (uint64_t)(256u * 1024u * 1024u)) {
            NSLog(@"[creature_pack] '%@' invalid size %llu B", path, (unsigned long long)fileLen);
            return false;
        }

        const uint8_t *bytes = (const uint8_t *)data.bytes;
        BcrHeader hdr;
        memcpy(&hdr, bytes, sizeof(hdr));

        const bool archCountOk = (hdr.arch_count == BCR_ARCH_COUNT_LEGACY ||
                                  hdr.arch_count == HORDE_ARCH_COUNT);
        if (hdr.magic != BCR_MAGIC || hdr.version != BCR_VERSION || !archCountOk) {
            NSLog(@"[creature_pack] '%@' bad header (magic=0x%08x ver=%u arch_count=%u)",
                  path, hdr.magic, hdr.version, hdr.arch_count);
            return false;
        }
        const uint64_t minLen = (uint64_t)sizeof(BcrHeader) +
                                (uint64_t)hdr.arch_count * (uint64_t)sizeof(BcrArchMeta);
        if (fileLen < minLen) {
            NSLog(@"[creature_pack] '%@' truncated meta table (%llu < %llu B)",
                  path, (unsigned long long)fileLen, (unsigned long long)minLen);
            return false;
        }
        if (hdr.total_verts == 0u || hdr.total_indices == 0u || hdr.total_bone_mats == 0u) {
            NSLog(@"[creature_pack] '%@' empty counts (v=%u i=%u bm=%u)",
                  path, hdr.total_verts, hdr.total_indices, hdr.total_bone_mats);
            return false;
        }

        const uint64_t vertsBytes   = (uint64_t)hdr.total_verts * (uint64_t)sizeof(SkinnedVert32C);
        const uint64_t indicesBytes = (uint64_t)hdr.total_indices * (uint64_t)sizeof(uint16_t);
        const uint64_t bonesBytes   = (uint64_t)hdr.total_bone_mats * (uint64_t)BCR_BONE_MAT_BYTES;

        if ((uint64_t)hdr.verts_offset < minLen ||
            !cp_range_ok(hdr.verts_offset, vertsBytes, fileLen) ||
            !cp_range_ok(hdr.indices_offset, indicesBytes, fileLen) ||
            !cp_range_ok(hdr.bones_offset, bonesBytes, fileLen)) {
            NSLog(@"[creature_pack] '%@' section offset/size out of bounds or misaligned", path);
            return false;
        }

        BcrArchMeta metas[HORDE_ARCH_COUNT];
        memset(metas, 0, sizeof(metas));
        memcpy(metas, bytes + sizeof(BcrHeader),
               (size_t)hdr.arch_count * sizeof(BcrArchMeta));

        const uint16_t *idxPtr = (const uint16_t *)(bytes + hdr.indices_offset);
        uint32_t presentMask = 0u;
        uint32_t presentCount = 0u;

        for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
            const BcrArchMeta *m = &metas[a];
            if (m->present == 0u) continue;
            if (m->present != 1u || m->bone_count == 0u || m->bone_count > BCR_MAX_BONES ||
                m->head_bone >= m->bone_count) {
                NSLog(@"[creature_pack] '%@' arch %u invalid bone metadata (present=%u bones=%u head=%u)",
                      path, a, m->present, m->bone_count, m->head_bone);
                return false;
            }
            if (!cp_finite_vec4(m->head_local) || !cp_finite_vec4(m->bounds_min) ||
                !cp_finite_vec4(m->bounds_max) || !isfinite(m->radius) || !isfinite(m->height) ||
                m->radius <= 0.0f || m->height <= 0.0f || m->head_local[3] <= 0.0f) {
                NSLog(@"[creature_pack] '%@' arch %u invalid bounds/hitbox", path, a);
                return false;
            }
            for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
                EnemyMeshSlice sl = m->lods[l];
                if (!cp_slice_ok(sl, hdr.total_verts, hdr.total_indices)) {
                    NSLog(@"[creature_pack] '%@' arch %u lod %u slice out of bounds", path, a, l);
                    return false;
                }
                for (uint32_t k = 0u; k < sl.indexCount; ++k) {
                    if (idxPtr[sl.indexOffset + k] >= sl.vertexCount) {
                        NSLog(@"[creature_pack] '%@' arch %u lod %u index out of range", path, a, l);
                        return false;
                    }
                }
            }
            for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
                BcrClipMeta cl = m->clips[c];
                if (cl.frame_count == 0u || !isfinite(cl.fps) || cl.fps <= 0.0f) {
                    NSLog(@"[creature_pack] '%@' arch %u clip %u invalid", path, a, c);
                    return false;
                }
                uint64_t need = (uint64_t)cl.frame_count * (uint64_t)m->bone_count;
                if ((uint64_t)cl.first_mat + need > (uint64_t)hdr.total_bone_mats) {
                    NSLog(@"[creature_pack] '%@' arch %u clip %u bone mats out of bounds", path, a, c);
                    return false;
                }
            }
            presentMask |= (1u << a);
            presentCount += 1u;
        }

        if (presentCount == 0u) {
            NSLog(@"[creature_pack] '%@' contains zero present archetypes", path);
            return false;
        }

        EnemyMeshSlice quad = { 0u, 0u, 0u, 0u };
        if ((hdr.flags & BCR_FLAG_HAS_QUAD) != 0u) {
            quad = (EnemyMeshSlice){ hdr.pad[0], hdr.pad[1], hdr.pad[2], hdr.pad[3] };
            if (!cp_slice_ok(quad, hdr.total_verts, hdr.total_indices) || quad.indexCount != 6u || quad.vertexCount != 4u) {
                NSLog(@"[creature_pack] '%@' invalid billboard quad slice", path);
                return false;
            }
        } else if (hdr.total_verts >= 4u && hdr.total_indices >= 6u) {
            quad = (EnemyMeshSlice){ hdr.total_indices - 6u, 6u, hdr.total_verts - 4u, 4u };
        } else {
            NSLog(@"[creature_pack] '%@' missing billboard quad slice", path);
            return false;
        }

        const MTLResourceOptions opts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;

        id<MTLBuffer> vb = [dev newBufferWithBytes:(bytes + hdr.verts_offset)
                                            length:(NSUInteger)vertsBytes
                                           options:opts];
        id<MTLBuffer> ib = [dev newBufferWithBytes:(bytes + hdr.indices_offset)
                                            length:(NSUInteger)indicesBytes
                                           options:opts];
        id<MTLBuffer> bat = [dev newBufferWithBytes:(bytes + hdr.bones_offset)
                                             length:(NSUInteger)bonesBytes
                                            options:opts];
        const NSUInteger metaLen = (sizeof(metas) + 255u) & ~(NSUInteger)255u;
        id<MTLBuffer> metaBuf = [dev newBufferWithLength:metaLen options:opts];

        if (vb == nil || ib == nil || bat == nil || metaBuf == nil) {
            NSLog(@"[creature_pack] '%@' Metal buffer allocation failed", path);
            return false;
        }
        vb.label      = @"horde.creatures_vb";
        ib.label      = @"horde.creatures_ib";
        bat.label     = @"horde.creatures_bat";
        metaBuf.label = @"horde.creatures_arch_meta";
        memset(metaBuf.contents, 0, metaLen);
        memcpy(metaBuf.contents, metas, sizeof(metas));

        out->vb            = vb;
        out->ib            = ib;
        out->batBuf        = bat;
        out->archMetaBuf   = metaBuf;
        memcpy(out->archMeta, metas, sizeof(metas));
        out->quadSlice     = quad;
        out->presentMask   = presentMask;
        out->presentCount  = presentCount;
        out->totalVerts    = hdr.total_verts;
        out->totalIndices  = hdr.total_indices;
        out->totalBoneMats = hdr.total_bone_mats;
        out->totalBytes    = (uint32_t)fileLen;

        for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
            if (metas[a].present != 0u) {
                out->slices[a][0] = metas[a].lods[0];
                out->slices[a][1] = metas[a].lods[1];
                out->slices[a][2] = metas[a].lods[2];
                out->slices[a][3] = quad;
            }
        }

        const char *utf8 = path.UTF8String;
        if (utf8 != NULL) {
            snprintf(out->loadedPath, sizeof(out->loadedPath), "%s", utf8);
        }
        return true;
    }
}