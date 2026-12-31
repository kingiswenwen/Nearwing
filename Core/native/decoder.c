// Software fallback for RustDesk 8-bit I420/I444. One instance per decoder
// queue. Plane pointers remain inside their decoder until the next decode call.
#include "lingju.h"
#include <vpx/vp8dx.h>
#include <vpx/vpx_decoder.h>
#include <aom/aomdx.h>
#include <aom/aom_decoder.h>
#include <libyuv/convert_argb.h>
#include <stdlib.h>
#include <limits.h>

struct LJSoftwareDecoder {
    uint8_t kind;
    bool started;
    union { vpx_codec_ctx_t vpx; aom_codec_ctx_t aom; };
    const uint8_t *planes[3];
    int strides[3];
    const struct YuvConstants *matrix;
    bool i444;
    unsigned width, height;
};

static bool fits(unsigned w, unsigned h) {
    return w && h && w <= 8192 && h <= 8192 && (size_t)w * h <= 33554432;
}

static vpx_codec_iface_t *vpx_interface(uint8_t kind) {
    return kind == 7 ? vpx_codec_vp8_dx() : vpx_codec_vp9_dx();
}

LJSoftwareDecoder *lj_decoder_create(uint8_t kind) {
    if (kind < 7 || kind > 9) return NULL;
    LJSoftwareDecoder *d = calloc(1, sizeof(*d));
    if (!d) return NULL;
    d->kind = kind;
    if (kind == 9) {
        aom_codec_dec_cfg_t cfg = {.threads=2, .allow_lowbitdepth=1};
        if (aom_codec_dec_init(&d->aom, aom_codec_av1_dx(), &cfg, 0) == AOM_CODEC_OK) return d;
    } else {
        vpx_codec_dec_cfg_t cfg = {.threads=2};
        if (vpx_codec_dec_init(&d->vpx, vpx_interface(kind), &cfg, 0) == VPX_CODEC_OK) return d;
    }
    free(d);
    return NULL;
}

void lj_decoder_destroy(LJSoftwareDecoder *d) {
    if (!d) return;
    if (d->kind == 9) aom_codec_destroy(&d->aom);
    else vpx_codec_destroy(&d->vpx);
    free(d);
}

static bool prepare(LJSoftwareDecoder *d, unsigned w, unsigned h, bool i444,
                    uint8_t *const *plane, const int *stride, bool full, bool bt709,
                    uint32_t *width, uint32_t *height) {
    if (!fits(w,h) || !plane[0] || !plane[1] || !plane[2]) return false;
    int chroma = i444 ? (int)w : (int)(w+1)/2;
    if (stride[0] < (int)w || stride[1] < chroma || stride[2] < chroma) return false;
    d->matrix = bt709
        ? (full ? &kYuvF709Constants : &kYuvH709Constants)
        : (full ? &kYuvJPEGConstants : &kYuvI601Constants);
    for (int i=0; i<3; ++i) {
        d->planes[i] = plane[i];
        d->strides[i] = stride[i];
    }
    d->width = *width = w;
    d->height = *height = h;
    d->i444 = i444;
    d->started = true;
    return true;
}

bool lj_decoder_copy(LJSoftwareDecoder *d, uint8_t *dst, size_t stride, size_t length) {
    if (!d || !dst || !d->width || !d->height || stride < d->width * 4 ||
        stride > INT_MAX || d->height > length / stride) return false;
    return (d->i444 ? I444ToARGBMatrix : I420ToARGBMatrix)(
        d->planes[0], d->strides[0], d->planes[1], d->strides[1], d->planes[2], d->strides[2],
        dst, (int)stride, d->matrix, (int)d->width, (int)d->height) == 0;
}

bool lj_decoder_decode(LJSoftwareDecoder *d, const uint8_t *bytes, size_t count,
                       uint32_t *width, uint32_t *height) {
    if (!d || !width || !height) return false;
    *width = *height = d->width = d->height = 0;
    if (!bytes || !count || count > 8 * 1024 * 1024) return false;
    if (d->kind == 9) {
        aom_codec_stream_info_t info = {0};
        int valid = aom_codec_peek_stream_info(aom_codec_av1_dx(), bytes, count, &info) == AOM_CODEC_OK;
        if (!d->started && (!valid || !info.is_kf)) return false;
        if (valid && info.is_kf && !fits(info.w, info.h)) return false;
        if (aom_codec_decode(&d->aom, bytes, count, NULL) != AOM_CODEC_OK) return false;
        aom_codec_iter_t iter = NULL;
        aom_image_t *img = aom_codec_get_frame(&d->aom, &iter);
        if (!img || (img->fmt != AOM_IMG_FMT_I420 && img->fmt != AOM_IMG_FMT_I444)) return false;
        return prepare(d, img->d_w, img->d_h, img->fmt == AOM_IMG_FMT_I444,
                       img->planes, img->stride, img->range == AOM_CR_FULL_RANGE, img->mc == AOM_CICP_MC_BT_709, width, height);
    }
    vpx_codec_stream_info_t info = {.sz = sizeof(info)};
    int valid = vpx_codec_peek_stream_info(vpx_interface(d->kind), bytes, (unsigned)count, &info) == VPX_CODEC_OK;
    if (!d->started && (!valid || !info.is_kf)) return false;
    if (valid && info.is_kf && !fits(info.w, info.h)) return false;
    if (vpx_codec_decode(&d->vpx, bytes, (unsigned)count, NULL, 0) != VPX_CODEC_OK) return false;
    vpx_codec_iter_t iter = NULL;
    vpx_image_t *img = vpx_codec_get_frame(&d->vpx, &iter);
    if (!img || (img->fmt != VPX_IMG_FMT_I420 && img->fmt != VPX_IMG_FMT_I444)) return false;
    return prepare(d, img->d_w, img->d_h, img->fmt == VPX_IMG_FMT_I444,
                   img->planes, img->stride, img->range == VPX_CR_FULL_RANGE, img->cs == VPX_CS_BT_709, width, height);
}
