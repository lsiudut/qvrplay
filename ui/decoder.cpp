#include <QBuffer>
#include <QImageReader>
#include <QVideoFrame>
#include <QVideoFrameFormat>
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
}
#include "video_buffer.h"
#include <QQuickWindow>
#include <algorithm>
#include <memory>

void present(int, QVideoFrame);
void publishPreview(int, QImage);

static constexpr QSize previewBounds(256, 144);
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
  reader.setScaledSize(size.scaled(previewBounds, Qt::KeepAspectRatio));
  auto image = reader.read();
  if (image.isNull())
    return false;
  publishPreview(token, std::move(image));
  return true;
}

// The serial thumbnail queue shares a VA display across short-lived decoders.
static AVBufferRef *previewDevice() {
  static const auto device = [] {
    AVBufferRef *ref = nullptr;
    av_hwdevice_ctx_create(&ref, AV_HWDEVICE_TYPE_VAAPI, nullptr, nullptr, 0);
    return std::shared_ptr<AVBufferRef>(
        ref, [](AVBufferRef *p) { av_buffer_unref(&p); });
  }();
  return device ? av_buffer_ref(device.get()) : nullptr;
}

static QImage scalePreview(const AVFrame *f) {
  const QSize size =
      QSize(f->width, f->height).scaled(previewBounds, Qt::KeepAspectRatio);
  QImage out(size, QImage::Format_RGBA8888);
  if (out.isNull())
    return {};
  auto sws = sws_getContext(f->width, f->height, AVPixelFormat(f->format),
                            out.width(), out.height(), AV_PIX_FMT_RGBA,
                            SWS_BILINEAR, nullptr, nullptr, nullptr);
  if (!sws)
    return {};
  uint8_t *planes[4] = {out.bits()};
  int strides[4] = {int(out.bytesPerLine())};
  int rows =
      sws_scale(sws, f->data, f->linesize, 0, f->height, planes, strides);
  sws_freeContext(sws);
  return rows == out.height() ? out : QImage();
}

extern "C" int pace(void *, int64_t, bool);
static AVPixelFormat choose(AVCodecContext *, const AVPixelFormat *formats) {
  for (auto p = formats; *p != AV_PIX_FMT_NONE; p++)
    if (*p == AV_PIX_FMT_VAAPI)
      return *p;
  for (auto p = formats; *p != AV_PIX_FMT_NONE; p++)
    if (!(av_pix_fmt_desc_get(*p)->flags & AV_PIX_FMT_FLAG_HWACCEL))
      return *p;
  return AV_PIX_FMT_NONE;
}
struct Decoder {
#ifdef QVRPLAY_DMABUF
  video::State imports = std::make_shared<video::ImportState>();
#endif
  int id;
  bool va;
  bool reportedMemory = false;
  void *clock;
  // A preview has no playback clock. Decode pre-roll but only transfer and
  // scale the first presentation frame at or after the requested timestamp.
  int64_t previewAt = 0;
  QImage preview;
  AVCodecContext *ctx = nullptr;
  AVFrame *frame = av_frame_alloc(), *cpu = av_frame_alloc();
  SwsContext *scale = nullptr;
  Decoder(int id, bool va, void *clock) : id(id), va(va), clock(clock) {
#ifdef QVRPLAY_DMABUF
    imports->id = id;
    imports->enabled =
        clock && !qEnvironmentVariableIsSet("QVRPLAY_NO_DMABUF") &&
        QQuickWindow::graphicsApi() == QSGRendererInterface::OpenGL;
#endif
  }
  ~Decoder() {
    sws_freeContext(scale);
    av_frame_free(&frame);
    av_frame_free(&cpu);
    avcodec_free_context(&ctx);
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
    if (va) {
      if (clock)
        av_hwdevice_ctx_create(&ctx->hw_device_ctx, AV_HWDEVICE_TYPE_VAAPI,
                               nullptr, nullptr, 0);
      else
        ctx->hw_device_ctx = previewDevice();
    }
    if (ctx->hw_device_ctx) {
      ctx->get_format = choose;
      ctx->extra_hw_frames = clock ? 8 : 0;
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
      bool hw = frame->format == AV_PIX_FMT_VAAPI;
      if (!clock) {
        if (!preview.isNull() || frame->best_effort_timestamp < previewAt)
          continue;
      } else {
        int action = pace(clock, frame->best_effort_timestamp, hw);
        if (action == 0)
          return false;
        if (action == 2)
          continue;
      }
      AVFrame *f = frame;
      if (hw) {
#ifdef QVRPLAY_DMABUF
        if (imports->enabled) {
          auto surface = video::importSurface(frame, imports);
          if (surface.isValid()) {
            present(id, std::move(surface));
            continue;
          }
          imports->enabled = false;
          if (qEnvironmentVariableIsSet("QVRPLAY_VIDEO_STATS"))
            qInfo("QVR Play DMA-BUF export unavailable");
        }
#endif
        av_frame_unref(cpu);
        if (av_hwframe_transfer_data(cpu, frame, 0) < 0)
          return false;
        f = cpu;
      }
      if (!clock) {
        preview = scalePreview(f);
        if (preview.isNull())
          return false;
        continue;
      }
      if (!reportedMemory) {
        video_delivery(id, false);
        reportedMemory = true;
      }
      if (auto shared = video::wrap(f); shared.isValid()) {
        present(id, std::move(shared));
        continue;
      }
      int w = f->width, h = f->height;
      QVideoFrameFormat format(QSize(w, h), QVideoFrameFormat::Format_YUV420P);
      if (f->format == AV_PIX_FMT_YUVJ420P ||
          f->color_range == AVCOL_RANGE_JPEG)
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
                                   AV_PIX_FMT_YUV420P, SWS_FAST_BILINEAR,
                                   nullptr, nullptr, nullptr);
      bool ok = scale && sws_scale(scale, f->data, f->linesize, 0, h, planes,
                                   strides) == h;
      out.unmap();
      if (!ok)
        return false;
      present(id, std::move(out));
    }
  }
};
extern "C" Decoder *create_decoder(int id, bool va, void *clock) {
  return new Decoder(id, va, clock);
}
extern "C" Decoder *create_preview(int token, bool va, int64_t at) {
  auto d = new Decoder(token, va, nullptr);
  d->previewAt = at;
  return d;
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
      while ((ret = av_read_frame(fmt, pkt)) >= 0) {
        auto st = fmt->streams[pkt->stream_index];
        if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
          av_packet_rescale_ts(pkt, st->time_base, {1, 1000});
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
