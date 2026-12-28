// Small C ABI for codecs unavailable through Apple's public encoders.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <lame/lame.h>
#include <webp/encode.h>
#include <opus/opus.h>
#include <svt-av1/EbSvtAv1Enc.h>

void *miroc_mp3_create(int rate, int channels, int kbps) {
    lame_t h = lame_init(); if (!h) return NULL;
    lame_set_in_samplerate(h, rate); lame_set_num_channels(h, channels);
    lame_set_out_samplerate(h, rate); lame_set_brate(h, kbps);
    lame_set_quality(h, 2); lame_set_bWriteVbrTag(h, 0);
    if (lame_init_params(h) < 0) { lame_close(h); return NULL; } return h;
}
int miroc_mp3_encode(void *h, const float *left, const float *right, int frames, uint8_t *out, int capacity) {
    return lame_encode_buffer_ieee_float(h, left, right, frames, out, capacity);
}
int miroc_mp3_flush(void *h, uint8_t *out, int capacity) { return lame_encode_flush(h, out, capacity); }
void miroc_mp3_destroy(void *h) { lame_close(h); }
size_t miroc_webp_encode(const uint8_t *rgba, int width, int height, int stride, float quality, uint8_t **output) {
    return WebPEncodeRGBA(rgba, width, height, stride, quality, output);
}
void miroc_webp_free(void *p) { WebPFree(p); }
void *miroc_opus_create(int channels, int bitrate) {
    int error; OpusEncoder *h = opus_encoder_create(48000, channels, OPUS_APPLICATION_AUDIO, &error);
    if (!h || error) return NULL;
    opus_encoder_ctl(h, OPUS_SET_BITRATE(bitrate)); return h;
}
int miroc_opus_preskip(void *h) { int delay = 0; opus_encoder_ctl(h, OPUS_GET_LOOKAHEAD(&delay)); return delay; }
int miroc_opus_encode(void *h, const float *samples, int frames, uint8_t *out, int capacity) {
    return opus_encode_float(h, samples, frames, out, capacity);
}
void miroc_opus_destroy(void *h) { opus_encoder_destroy(h); }

typedef struct { EbComponentType *encoder; EbBufferHeaderType *packet; int depth; int width; int height; } MirocAV1;
void *miroc_av1_create(int width, int height, int fpsNum, int fpsDen, int kbps, int depth, int primaries, int transfer, int matrix) {
    MirocAV1 *h = calloc(1, sizeof(*h)); EbSvtAv1EncConfiguration config;
    if (!h || svt_av1_enc_init_handle(&h->encoder, &config) != EB_ErrorNone) { free(h); return NULL; }
    config.source_width = width; config.source_height = height;
    config.frame_rate_numerator = fpsNum; config.frame_rate_denominator = fpsDen;
    config.level = 63; config.encoder_bit_depth = depth; config.encoder_color_format = EB_YUV420;
    config.enc_mode = 10; config.level_of_parallelism = 2;
    config.pred_structure = LOW_DELAY; config.intra_period_length = fpsNum / fpsDen * 2 - 1;
    config.rate_control_mode = 2; config.target_bit_rate = kbps * 1000;
    config.look_ahead_distance = 0; config.enable_overlays = 0;
    config.color_primaries = primaries; config.transfer_characteristics = transfer; config.matrix_coefficients = matrix;
    if (svt_av1_enc_set_parameter(h->encoder, &config) != EB_ErrorNone || svt_av1_enc_init(h->encoder) != EB_ErrorNone) {
        svt_av1_enc_deinit_handle(h->encoder); free(h); return NULL;
    }
    h->width = width; h->height = height; h->depth = depth; return h;
}
int miroc_av1_header(void *handle, uint8_t *data, int capacity) {
    MirocAV1 *h = handle; EbBufferHeaderType *header = NULL;
    if (svt_av1_enc_stream_header(h->encoder, &header) != EB_ErrorNone || !header) return -1;
    int size = header->n_filled_len;
    if (size <= capacity) memcpy(data, header->p_buffer, size);
    svt_av1_enc_stream_header_release(header); return size;
}
int miroc_av1_send(void *handle, uint8_t *y, uint8_t *u, uint8_t *v, int yStride, int uvStride, int64_t pts) {
    MirocAV1 *h = handle; EbBufferHeaderType buffer = {0}; buffer.size = sizeof(buffer);
    EbSvtIOFormat planes = {0}; planes.luma = y; planes.cb = u; planes.cr = v;
    planes.y_stride = yStride; planes.cb_stride = uvStride; planes.cr_stride = uvStride;
    buffer.p_buffer = (uint8_t *)&planes; buffer.n_filled_len = h->width * h->height * 3 / 2 * (h->depth == 10 ? 2 : 1);
    buffer.pts = pts; buffer.pic_type = EB_AV1_INVALID_PICTURE;
    if (!y) { buffer.p_buffer = NULL; buffer.flags = EB_BUFFERFLAG_EOS; }
    return svt_av1_enc_send_picture(h->encoder, &buffer) == EB_ErrorNone ? 0 : -1;
}
int miroc_av1_receive(void *handle, const uint8_t **data, int *size, int64_t *pts, int *key, int *eos, int finished) {
    MirocAV1 *h = handle;
    if (h->packet) svt_av1_enc_release_out_buffer(&h->packet);
    EbErrorType status = svt_av1_enc_get_packet(h->encoder, &h->packet, finished);
    if (status == EB_NoErrorEmptyQueue) return 0;
    if (status != EB_ErrorNone || !h->packet) return -1;
    *data = h->packet->p_buffer; *size = h->packet->n_filled_len; *pts = h->packet->pts;
    *key = h->packet->pic_type == EB_AV1_KEY_PICTURE; *eos = (h->packet->flags & EB_BUFFERFLAG_EOS) != 0; return 1;
}
void miroc_av1_destroy(void *handle) {
    MirocAV1 *h = handle; if (h->packet) svt_av1_enc_release_out_buffer(&h->packet);
    svt_av1_enc_deinit(h->encoder); svt_av1_enc_deinit_handle(h->encoder); free(h);
}

#include <FLAC/stream_encoder.h>
void *miroc_flac_create(const char *path, int rate, int channels, int depth, int compression) {
    FLAC__StreamEncoder *h = FLAC__stream_encoder_new(); if (!h) return NULL;
    FLAC__stream_encoder_set_channels(h, channels); FLAC__stream_encoder_set_bits_per_sample(h, depth);
    FLAC__stream_encoder_set_sample_rate(h, rate); FLAC__stream_encoder_set_compression_level(h, compression);
    if (FLAC__stream_encoder_init_file(h, path, NULL, NULL) != FLAC__STREAM_ENCODER_INIT_STATUS_OK) { FLAC__stream_encoder_delete(h); return NULL; }
    return h;
}
int miroc_flac_encode(void *h, const int32_t *samples, int frames) { return FLAC__stream_encoder_process_interleaved(h, samples, frames) ? 0 : -1; }
int miroc_flac_finish(void *h) { return FLAC__stream_encoder_finish(h) ? 0 : -1; }
void miroc_flac_destroy(void *h) { FLAC__stream_encoder_delete(h); }
