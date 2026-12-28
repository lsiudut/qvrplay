#pragma once
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <stdbool.h>

// Copy native RGB24 to Rust before cropping. Chroma-subsampled planes
// cannot represent an arbitrary odd-pixel crop origin without conversion.
typedef struct {
  void *out;
  bool (*copy)(void *, const uint8_t *, int, int, int);
} ImageSink;

static int deliver(AVFrame *src, ImageSink *sink, const int *crop) {
  if (src->width <= 0 || src->height <= 0 ||
      (int64_t)src->width * src->height > 16777216)
    return -1;
  int x = crop ? crop[0] : 0, y = crop ? crop[1] : 0;
  int w = crop ? crop[2] : src->width, h = crop ? crop[3] : src->height;
  if (x < 0 || y < 0 || w <= 0 || h <= 0 || x > src->width - w ||
      y > src->height - h)
    return -1;
  int result = -1;
  AVFrame *rgb = av_frame_alloc();
  if (!rgb)
    return -1;
  rgb->width = src->width;
  rgb->height = src->height;
  rgb->format = AV_PIX_FMT_RGB24;
  struct SwsContext *scale = sws_getContext(
      src->width, src->height, (enum AVPixelFormat)src->format, rgb->width,
      rgb->height, AV_PIX_FMT_RGB24, SWS_BILINEAR, NULL, NULL, NULL);
  const int *coeff = sws_getCoefficients(SWS_CS_DEFAULT);
  int full = src->color_range == AVCOL_RANGE_JPEG ||
             src->format == AV_PIX_FMT_YUVJ420P;
  if (!scale || av_frame_get_buffer(rgb, 32) < 0)
    goto done;
  sws_setColorspaceDetails(scale, coeff, full, coeff, 1, 0, 1 << 16, 1 << 16);
  if (sws_scale(scale, (const uint8_t *const *)src->data, src->linesize, 0,
                src->height, rgb->data, rgb->linesize) == rgb->height &&
      sink->copy(sink->out,
                 rgb->data[0] + (ptrdiff_t)y * rgb->linesize[0] + x * 3, w, h,
                 rgb->linesize[0]))
    result = 1;
done:
  sws_freeContext(scale);
  av_frame_free(&rgb);
  return result;
}

// Layout shared with pictures/scan.rs. First pass ranks native luma, second
// pass transfers only the winners to RGB. Never hold a decoder surface.
typedef struct {
  int64_t pts;
  double score;
  int64_t ordinal;
} Candidate;

typedef struct {
  int64_t start, end;
  int x, y, width, height, source_w, source_h;
  int scored, wanted, visited;
  Candidate frames[600];
  ImageSink *outputs[7];
  int stack_crop[4];
  bool hevc;
} Scan;

// Thresholded Tenengrad. Sobel smooths perpendicular to the derivative;
// ignore weak responses from sensor noise and compression.
static double sharpness(const uint8_t *pixels, int stride, const Scan *s) {
  double sum = 0;
  for (int y = s->y + 1; y < s->y + s->height - 1; ++y) {
    const uint8_t *b = pixels + (ptrdiff_t)y * stride + s->x;
    const uint8_t *a = b - stride, *c = b + stride;
    for (int x = 1; x < s->width - 1; ++x) {
      int gx = a[x + 1] + 2 * b[x + 1] + c[x + 1] - a[x - 1] - 2 * b[x - 1] -
               c[x - 1];
      int gy = c[x - 1] + 2 * c[x] + c[x + 1] - a[x - 1] - 2 * a[x] - a[x + 1];
      int energy = gx * gx + gy * gy;
      if (energy > 400)
        sum += energy;
    }
  }
  return sum / ((s->width - 2) * (s->height - 2));
}

static double score_frame(AVFrame *f, Scan *s) {
  enum AVPixelFormat fmt = (enum AVPixelFormat)f->format;
  const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(fmt);
  if (desc && !(desc->flags & AV_PIX_FMT_FLAG_RGB) &&
      desc->comp[0].depth == 8 && desc->comp[0].step == 1 && f->data[0])
    return sharpness(f->data[0], f->linesize[0], s);

  // Higher bit depths (e.g. P010) need a common luma scale.
  double score = -1;
  AVFrame *gray = av_frame_alloc();
  if (!gray)
    return -1;
  gray->format = AV_PIX_FMT_GRAY8;
  gray->width = f->width;
  gray->height = f->height;
  struct SwsContext *scale =
      sws_getContext(f->width, f->height, fmt, f->width, f->height,
                     AV_PIX_FMT_GRAY8, SWS_POINT, NULL, NULL, NULL);
  if (scale && av_frame_get_buffer(gray, 32) >= 0 &&
      sws_scale(scale, (const uint8_t *const *)f->data, f->linesize, 0,
                f->height, gray->data, gray->linesize) == f->height)
    score = sharpness(gray->data[0], gray->linesize[0], s);
  sws_freeContext(scale);
  av_frame_free(&gray);
  return score;
}

static bool scan_frame(AVFrame *f, Scan *s) {
  int64_t pts = f->best_effort_timestamp;
  if (pts < s->start || pts >= s->end || f->flags & AV_FRAME_FLAG_CORRUPT)
    return true;
  if (!s->source_w) {
    s->source_w = f->width;
    s->source_h = f->height;
  }
  if (s->source_w != f->width || s->source_h != f->height || s->width < 3 ||
      s->height < 3 || s->x < 0 || s->y < 0 || s->x > f->width - s->width ||
      s->y > f->height - s->height)
    return false;
  // A recorder can give two different frames the same millisecond stamp.
  int ordinal = s->visited++;
  int index = 0;
  if (s->wanted) {
    while (index < s->wanted && s->frames[index].ordinal != ordinal)
      ++index;
    if (index == s->wanted || !s->outputs[index])
      return true;
  }
  AVFrame *sw = NULL;
  if (f->hw_frames_ctx) {
    sw = av_frame_alloc();
    if (!sw || av_hwframe_transfer_data(sw, f, 0) < 0) {
      av_frame_free(&sw);
      return false;
    }
    sw->color_range = f->color_range;
    f = sw;
  }
  bool ok = false;
  if (s->wanted) {
    ok = deliver(f, s->outputs[index],
                 index && s->stack_crop[2] ? s->stack_crop : NULL) > 0;
    s->outputs[index] = NULL;
  } else if (s->scored < 600) {
    Candidate *c = &s->frames[s->scored++];
    c->pts = pts;
    c->ordinal = ordinal;
    c->score = score_frame(f, s);
    ok = c->score >= 0;
  }
  av_frame_free(&sw);
  return ok;
}

static bool scan_packet(AVCodecContext *d, const uint8_t *data, int n,
                        int64_t pts, Scan *s) {
  AVPacket *pkt = NULL;
  if (data) {
    pkt = av_packet_alloc();
    if (!pkt || av_new_packet(pkt, n) < 0) {
      av_packet_free(&pkt);
      return false;
    }
    memcpy(pkt->data, data, n);
    pkt->pts = pts;
  }
  int ret = avcodec_send_packet(d, pkt);
  av_packet_free(&pkt);
  if (ret < 0)
    return false;
  AVFrame *frame = av_frame_alloc();
  if (!frame)
    return false;
  while ((ret = avcodec_receive_frame(d, frame)) == 0) {
    if (!scan_frame(frame, s))
      break;
  }
  av_frame_free(&frame);
  return ret == AVERROR(EAGAIN) || ret == AVERROR_EOF;
}
