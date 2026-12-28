#include <QBuffer>
#include <QDateTime>
#include <QImageReader>
#include <QVideoFrame>
#include <QVideoFrameFormat>
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include "../src/client/scan.h"
}
#include "video_buffer.h"
#include <QQuickWindow>
#include <algorithm>
#include <memory>

void present(int, QVideoFrame);
extern "C" void remember_segment_packet(void *, const uint8_t *, int, int64_t,
                                        bool);
void publishPreview(int, QImage);

// Full-range YUV uses the same planes as its limited-range counterpart.
static AVPixelFormat planeLayout(AVPixelFormat format) {
  switch (format) {
  case AV_PIX_FMT_YUVJ420P:
    return AV_PIX_FMT_YUV420P;
  case AV_PIX_FMT_YUVJ422P:
    return AV_PIX_FMT_YUV422P;
  case AV_PIX_FMT_YUVJ444P:
    return AV_PIX_FMT_YUV444P;
  default:
    return format;
  }
}

// sws_scale receives only planes, so NV12 readbacks lose the frame's range
// unless it is passed explicitly to the YUV-to-RGB converter.
static void setFullRange(SwsContext *sws) {
  const int *coeff = sws_getCoefficients(SWS_CS_DEFAULT);
  sws_setColorspaceDetails(sws, coeff, 1, coeff, 1, 0, 1 << 16, 1 << 16);
}

// Read the sampled planes directly into a small RGB image. Mapping a DMA-BUF
// reads back just this frame and does not change delivery of subsequent frames.
extern "C" bool sample_rgb(void *opaque, uint8_t *rgb, int width, int height,
                           int stride) {
  auto frame = std::move(*static_cast<QVideoFrame *>(opaque));
  AVPixelFormat format;
  switch (frame.pixelFormat()) {
  case QVideoFrameFormat::Format_YUV420P:
    format = AV_PIX_FMT_YUV420P;
    break;
  case QVideoFrameFormat::Format_NV12:
    format = AV_PIX_FMT_NV12;
    break;
  case QVideoFrameFormat::Format_P010:
    format = AV_PIX_FMT_P010LE;
    break;
  default:
    return false;
  }
  if (!frame.map(QVideoFrame::ReadOnly))
    return false;
  const uint8_t *planes[4] = {};
  int strides[4] = {};
  for (int i = 0; i < frame.planeCount(); ++i) {
    planes[i] = frame.bits(i);
    strides[i] = frame.bytesPerLine(i);
  }
  auto sws =
      sws_getContext(frame.width(), frame.height(), format, width, height,
                     AV_PIX_FMT_RGB24, SWS_BILINEAR, nullptr, nullptr, nullptr);
  if (sws &&
      frame.surfaceFormat().colorRange() == QVideoFrameFormat::ColorRange_Full)
    setFullRange(sws);
  uint8_t *out[4] = {rgb};
  int lines[4] = {stride};
  bool ok = sws && sws_scale(sws, planes, strides, 0, frame.height(), out,
                             lines) == height;
  sws_freeContext(sws);
  frame.unmap();
  return ok;
}

static QSize previewBounds(int token, QSize source) {
  if (token != INT_MIN)
    return source.scaled(256, 144, Qt::KeepAspectRatio);
  // MCP crops need original pixels. Only the overview is resized in Rust.
  return source;
}
extern "C" bool jpeg_preview(int token, const uint8_t *bytes, int n) {
  QBuffer input;
  input.setData(
      QByteArray::fromRawData(reinterpret_cast<const char *>(bytes), n));
  input.open(QIODevice::ReadOnly);
  QImageReader reader(&input, "jpeg");
  reader.setAutoDetectImageFormat(false);
  const QSize size = reader.size();
  if (size.isEmpty() || int64_t(size.width()) * size.height() > 4096 * 2304)
    return false;
  reader.setScaledSize(previewBounds(token, size));
  auto image = reader.read();
  if (image.isNull())
    return false;
  publishPreview(token, std::move(image));
  return true;
}

// Keep these values in sync with pace() in src/media.rs.
enum class Backend : int { Cpu = 0, Vaapi = 1, Vdpau = 2, D3d11va = 3 };
static Backend backend(int format) {
  switch (format) {
  case AV_PIX_FMT_VAAPI:
    return Backend::Vaapi;
  case AV_PIX_FMT_VDPAU:
    return Backend::Vdpau;
  case AV_PIX_FMT_D3D11:
    return Backend::D3d11va;
  default:
    return Backend::Cpu;
  }
}

template <AVHWDeviceType type> static AVBufferRef *device(bool shared) {
  auto create = [] {
    AVBufferRef *ref = nullptr;
    av_hwdevice_ctx_create(&ref, type, nullptr, nullptr, 0);
    return ref;
  };
  if (!shared)
    return create();
  static const std::shared_ptr<AVBufferRef> cached(
      create(), [](AVBufferRef *p) { av_buffer_unref(&p); });
  return cached ? av_buffer_ref(cached.get()) : nullptr;
}

static QImage scalePreview(int token, const AVFrame *f) {
  const QSize size =
      previewBounds(token, QSize(f->width, f->height));
  QImage out(size, QImage::Format_RGBA8888);
  if (out.isNull())
    return {};
  const auto layout = planeLayout(AVPixelFormat(f->format));
  auto sws =
      sws_getContext(f->width, f->height, layout, out.width(), out.height(),
                     AV_PIX_FMT_RGBA, SWS_BILINEAR, nullptr, nullptr, nullptr);
  if (!sws)
    return {};
  if (layout != f->format || f->color_range == AVCOL_RANGE_JPEG)
    setFullRange(sws);
  uint8_t *planes[4] = {out.bits()};
  int strides[4] = {int(out.bytesPerLine())};
  int rows =
      sws_scale(sws, f->data, f->linesize, 0, f->height, planes, strides);
  sws_freeContext(sws);
  return rows == out.height() ? out : QImage();
}

extern "C" int pace(void *, int64_t, Backend);
struct Decoder {
#ifdef QVRPLAY_DMABUF
  video::State imports = std::make_shared<video::ImportState>();
#endif
  int id;
  bool accelerate;
#ifdef Q_OS_LINUX
  bool allowVdpau = false;
#endif
  bool reportedMemory = false;
  void *clock;
  // A preview has no playback clock. Decode pre-roll but only transfer and
  // scale the first presentation frame at or after the requested timestamp.
  int64_t previewAt = 0;
  QImage preview;
  bool stepping = false;
  int direction = 0;
  bool crossed = false;
  AVFrame *candidate = nullptr;
  int64_t segmentOrigin = AV_NOPTS_VALUE, segmentOffset = 0;

  AVCodecContext *ctx = nullptr;
  AVFrame *frame = av_frame_alloc(), *cpu = av_frame_alloc();
  SwsContext *scale = nullptr;
  Decoder(int id, bool accelerate, void *clock)
      : id(id), accelerate(accelerate), clock(clock) {
#ifdef QVRPLAY_DMABUF
    imports->id = id;
    imports->enabled =
        clock && !qEnvironmentVariableIsSet("QVRPLAY_NO_DMABUF") &&
        QQuickWindow::graphicsApi() == QSGRendererInterface::OpenGL;
#endif
  }
  ~Decoder() {
    sws_freeContext(scale);
    av_frame_free(&candidate);
    av_frame_free(&frame);
    av_frame_free(&cpu);
    avcodec_free_context(&ctx);
  }
#ifdef Q_OS_LINUX
  // FFmpeg can call get_format again without VA-API if the driver rejects
  // this profile. Supply VDPAU frames here, leaving hw_device_ctx untouched
  // after avcodec_open2. FFmpeg owns the frames until it renegotiates.
  static bool initVdpau(AVCodecContext *ctx) {
    auto &d = *static_cast<Decoder *>(ctx->opaque);
    if (!d.allowVdpau)
      return false;
    // One X11 connection for the wall. Each stream still has its own
    // decoder and surface pool, including when it falls back independently.
    auto ref = device<AV_HWDEVICE_TYPE_VDPAU>(true);
    if (!ref)
      return false;
    AVBufferRef *frames = nullptr;
    int result =
        avcodec_get_hw_frames_parameters(ctx, ref, AV_PIX_FMT_VDPAU, &frames);
    av_buffer_unref(&ref);
    if (result < 0)
      return false;
    // VDPAU accepts the planar layouts but not FFmpeg's legacy full-range
    // aliases. Change only the surface layout, leaving the stream range intact.
    auto pool = reinterpret_cast<AVHWFramesContext *>(frames->data);
    pool->sw_format = planeLayout(pool->sw_format);
    if (av_hwframe_ctx_init(frames) < 0) {
      av_buffer_unref(&frames);
      return false;
    }
    ctx->hw_frames_ctx = frames;
    return true;
  }
#endif
  static AVPixelFormat choose(AVCodecContext *ctx,
                              const AVPixelFormat *formats) {
    auto offered = [formats](AVPixelFormat format) {
      for (auto p = formats; *p != AV_PIX_FMT_NONE; ++p)
        if (*p == format)
          return true;
      return false;
    };
#ifdef Q_OS_WIN
    if (ctx->hw_device_ctx && offered(AV_PIX_FMT_D3D11))
      return AV_PIX_FMT_D3D11;
#else
    if (ctx->hw_device_ctx && offered(AV_PIX_FMT_VAAPI))
      return AV_PIX_FMT_VAAPI;
#endif
#ifdef Q_OS_LINUX
    if (offered(AV_PIX_FMT_VDPAU) && initVdpau(ctx))
      return AV_PIX_FMT_VDPAU;
#endif
    for (auto p = formats; *p != AV_PIX_FMT_NONE; ++p)
      if (!(av_pix_fmt_desc_get(*p)->flags & AV_PIX_FMT_FLAG_HWACCEL))
        return *p;
    return AV_PIX_FMT_NONE;
  }
  bool open(AVCodecID codec, AVCodecParameters *par) {
    if (ctx)
      return ctx->codec_id == codec;
    if (codec != AV_CODEC_ID_H264 && codec != AV_CODEC_ID_HEVC)
      return false;
    auto dec = avcodec_find_decoder(codec);
    if (!dec || !(ctx = avcodec_alloc_context3(dec)))
      return false;
    if (par && avcodec_parameters_to_context(ctx, par) < 0)
      return false;
    ctx->max_pixels = 4096 * 2304;
    ctx->thread_count = 2;
    ctx->get_format = choose;
    ctx->opaque = this;
    if (accelerate) {
      ctx->extra_hw_frames = clock ? 8 : 0;
      // Reuse a device across short-lived preview and frame step jobs.
      const bool shared = !clock;
#ifdef Q_OS_WIN
      ctx->hw_device_ctx = device<AV_HWDEVICE_TYPE_D3D11VA>(shared);
#else
      const auto requested = qgetenv("QVRPLAY_HWACCEL").toLower();
      if (requested != "vdpau")
        ctx->hw_device_ctx = device<AV_HWDEVICE_TYPE_VAAPI>(shared);
#ifdef Q_OS_LINUX
      allowVdpau =
          requested != "vaapi" && !qEnvironmentVariableIsEmpty("DISPLAY");
      // FFmpeg 8.1 can abort in pthread_frame.c when a VDPAU pool is
      // rejected during get_format. Keep fallback within one frame context.
      if (allowVdpau)
        ctx->thread_type = FF_THREAD_SLICE;
#endif
#endif
    }
    return avcodec_open2(ctx, dec, nullptr) >= 0;
  }
  bool send(AVPacket *pkt) {
    if (avcodec_send_packet(ctx, pkt) < 0)
      return false;
    for (;;) {
      int ret = avcodec_receive_frame(ctx, frame);
      if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF)
        return true;
      if (ret < 0)
        return false;
      const auto pts = frame->best_effort_timestamp;
      if (stepping) {
        if (pts == AV_NOPTS_VALUE || crossed)
          continue;
        // Hold one decoder reference. Transfer only the chosen frame.
        if (direction > 0) {
          if (pts <= previewAt)
            continue;
          crossed = true;
        } else if (direction < 0 ? pts >= previewAt : pts > previewAt) {
          crossed = true;
          continue;
        }
        av_frame_free(&candidate);
        candidate = av_frame_clone(frame);
        if (!candidate)
          return false;
        continue;
      }
      if (!clock) {
        if (!preview.isNull() || frame->best_effort_timestamp < previewAt)
          continue;
      } else {
        int action = pace(clock, pts, backend(frame->format));
        if (action == 0)
          return false;
        if (action == 2)
          continue;
      }
      if (!deliver())
        return false;
    }
  }
  void display(QVideoFrame out) {
    const auto pts = frame->best_effort_timestamp;
    if (pts > 0 && pts <= INT64_MAX / 1000)
      out.setStartTime(pts * 1000);
    present(id, std::move(out));
  }
  bool deliver() {
    AVFrame *f = frame;
    if (frame->hw_frames_ctx) {
#ifdef QVRPLAY_DMABUF
      if (frame->format == AV_PIX_FMT_VAAPI && imports->enabled) {
        auto surface = video::importSurface(frame, imports);
        if (surface.isValid()) {
          display(std::move(surface));
          return true;
        }
        imports->enabled = false;
        if (qEnvironmentVariableIsSet("QVRPLAY_VIDEO_STATS"))
          qInfo("QVR Play DMA-BUF export unavailable");
      }
#endif
      av_frame_unref(cpu);
      if (av_hwframe_transfer_data(cpu, frame, 0) < 0)
        return false;
      // av_hwframe_transfer_data copies pixels without color metadata.
      cpu->color_range = frame->color_range;
      f = cpu;
    }
    if (!clock && !stepping) {
      preview = scalePreview(id, f);
      if (preview.isNull())
        return false;
      return true;
    }
    if (!reportedMemory) {
      video_delivery(id, false);
      reportedMemory = true;
    }
    if (auto shared = video::wrap(f); shared.isValid()) {
      display(std::move(shared));
      return true;
    }
    int w = f->width, h = f->height;
    QVideoFrameFormat format(QSize(w, h), QVideoFrameFormat::Format_YUV420P);
    if (f->format == AV_PIX_FMT_YUVJ420P || f->color_range == AVCOL_RANGE_JPEG)
      format.setColorRange(QVideoFrameFormat::ColorRange_Full);
    QVideoFrame out(format);
    if (!out.map(QVideoFrame::WriteOnly))
      return false;
    uint8_t *planes[4] = {};
    int strides[4] = {};
    for (int i = 0; i < 3; i++) {
      planes[i] = out.bits(i);
      strides[i] = out.bytesPerLine(i);
    }
    scale = sws_getCachedContext(scale, w, h, AVPixelFormat(f->format), w, h,
                                 AV_PIX_FMT_YUV420P, SWS_FAST_BILINEAR, nullptr,
                                 nullptr, nullptr);
    bool ok = scale && sws_scale(scale, f->data, f->linesize, 0, h, planes,
                                 strides) == h;
    out.unmap();
    if (!ok)
      return false;
    display(std::move(out));
    return true;
  }
};
extern "C" Decoder *create_decoder(int id, bool accelerate, void *clock) {
  return new Decoder(id, accelerate, clock);
}
extern "C" Decoder *create_step(int token, bool accelerate, int64_t at,
                                int direction) {
  auto d = new Decoder(token, accelerate, nullptr);
  d->stepping = true;
  d->direction = direction;
  d->previewAt = at;
  return d;
}
extern "C" bool step_ready(Decoder *d) { return d->crossed; }
extern "C" int64_t finish_step(Decoder *d) {
  if (!d->ctx || (!d->crossed && !d->send(nullptr)) || !d->candidate)
    return 0;
  av_frame_unref(d->frame);
  av_frame_move_ref(d->frame, d->candidate);
  if (!d->deliver())
    return 0;
  return d->frame->best_effort_timestamp;
}
extern "C" Decoder *create_preview(int token, bool accelerate, int64_t at) {
  auto d = new Decoder(token, accelerate, nullptr);
  d->previewAt = at;
  return d;
}
extern "C" bool preview_scan(Decoder *d, const uint8_t *bytes, int n,
                             int64_t pts, Scan *scan) {
  return d->open(scan->hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264, nullptr) &&
         scan_packet(d->ctx, bytes, n, pts, scan);
}
extern "C" bool finish_preview(Decoder *d) {
  if (!d->ctx || !d->send(nullptr) || d->preview.isNull())
    return false;
  publishPreview(d->id, std::move(d->preview));
  return true;
}
extern "C" void free_decoder(Decoder *d) { delete d; }
extern "C" bool frame_packet(Decoder *d, const uint8_t *bytes, int n,
                             int64_t pts, bool hevc) {
  if (!bytes)
    return !d->ctx || d->send(nullptr);
  if (!d->open(hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264, nullptr))
    return false;
  AVPacket *pkt = av_packet_alloc();
  if (!pkt)
    return false;
  bool ok = av_new_packet(pkt, n) >= 0;
  if (ok) {
    memcpy(pkt->data, bytes, n);
    pkt->pts = pts;
    ok = d->send(pkt);
  }
  av_packet_free(&pkt);
  return ok;
}
struct Segment {
  const uint8_t *data;
  int left;
  static int read(void *opaque, uint8_t *dst, int n) {
    auto &s = *static_cast<Segment *>(opaque);
    if (!s.left)
      return AVERROR_EOF;
    n = std::min(n, s.left);
    memcpy(dst, s.data, n);
    s.data += n;
    s.left -= n;
    return n;
  }
};
// Demux only the supplied bytes. FFmpeg never receives a network URL.
extern "C" bool transport_stream(Decoder *d, const uint8_t *data, int n) {
  Segment seg{data, n};
  auto io = avio_alloc_context((uint8_t *)av_malloc(32768), 32768, 0, &seg,
                               Segment::read, nullptr, nullptr);
  auto fmt = avformat_alloc_context();
  auto pkt = av_packet_alloc();
  bool ok = false;
  if (io && fmt && pkt) {
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    if (avformat_open_input(&fmt, nullptr, av_find_input_format("mpegts"),
                            nullptr) >= 0) {
      int ret;
      bool first = true;
      while ((ret = av_read_frame(fmt, pkt)) >= 0) {
        auto st = fmt->streams[pkt->stream_index];
        if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
          av_packet_rescale_ts(pkt, st->time_base, {1, 1000});
          // MPEG-TS uses a relative clock. Map it onto wall time once
          // per discontinuity for pausing, while keeping inter-frame deltas.
          if (pkt->pts != AV_NOPTS_VALUE) {
            if (first) {
              const auto now = QDateTime::currentMSecsSinceEpoch();
              if (d->segmentOrigin == AV_NOPTS_VALUE ||
                  pkt->pts <= d->segmentOrigin ||
                  qAbs(now - pkt->pts - d->segmentOffset) > 5000)
                d->segmentOffset = now - pkt->pts;
              d->segmentOrigin = pkt->pts;
              first = false;
            }
            pkt->pts += d->segmentOffset;
            if (pkt->dts != AV_NOPTS_VALUE)
              pkt->dts += d->segmentOffset;
            remember_segment_packet(d->clock, pkt->data, pkt->size, pkt->pts,
                                    st->codecpar->codec_id == AV_CODEC_ID_HEVC);
          }
          ok = d->open(st->codecpar->codec_id, st->codecpar) && d->send(pkt);
          if (!ok)
            break;
        }
        av_packet_unref(pkt);
      }
      ok = ok && ret == AVERROR_EOF;
    }
  }
  av_packet_free(&pkt);
  avformat_close_input(&fmt);
  if (io)
    av_freep(&io->buffer);
  avio_context_free(&io);
  return ok;
}
