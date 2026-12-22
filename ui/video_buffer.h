#pragma once

#include <QAbstractVideoBuffer>
#include <QVideoFrame>
#include <atomic>
#include <memory>

extern "C" {
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
}

#if defined(QVRPLAY_DMABUF) && !__has_include(<libavutil/hwcontext_drm.h>)
#undef QVRPLAY_DMABUF
#endif

extern "C" void video_delivery(int id, bool dmabuf);

#ifdef QVRPLAY_DMABUF
#include <QtMultimedia/private/qdmabufvideobuffer_p.h>
#include <QtMultimedia/private/qvideoframe_p.h>
extern "C" {
#include <libavutil/hwcontext_drm.h>
}
#endif

namespace video {
using Format = QVideoFrameFormat;
using Frame = std::shared_ptr<AVFrame>;
inline Frame own(AVFrame *f) {
  return Frame(f, [](AVFrame *p) { av_frame_free(&p); });
}
inline Format::PixelFormat pixelFormat(int fmt) {
  switch (fmt) {
  case AV_PIX_FMT_YUV420P:
  case AV_PIX_FMT_YUVJ420P:
    return Format::Format_YUV420P;
  case AV_PIX_FMT_NV12:
    return Format::Format_NV12;
  case AV_PIX_FMT_P010LE:
    return Format::Format_P010;
  default:
    return Format::Format_Invalid;
  }
}

using MapData = QAbstractVideoBuffer::MapData;
inline MapData planes(const AVFrame &f) {
  MapData m;
  m.planeCount = pixelFormat(f.format) == Format::Format_YUV420P ? 3 : 2;
  for (int i = 0; i < m.planeCount; ++i) {
    if (!f.data[i] || f.linesize[i] <= 0)
      return {};
    m.data[i] = f.data[i];
    m.bytesPerLine[i] = f.linesize[i];
    m.dataSize[i] = f.linesize[i] * (i == 0 ? f.height : (f.height + 1) / 2);
  }
  return m;
}

// Retain the codec's reference-counted planes until Qt releases the frame.
// The decoder can reuse its AVFrame struct immediately.
class MemoryBuffer final : public QAbstractVideoBuffer {
  Frame frame;
  Format layout;

public:
  MemoryBuffer(Frame f, Format fmt)
      : frame(std::move(f)), layout(std::move(fmt)) {}
  Format format() const override { return layout; }
  MapData map(QVideoFrame::MapMode mode) override {
    return mode == QVideoFrame::ReadOnly ? planes(*frame) : MapData{};
  }
};

inline QVideoFrame wrap(AVFrame *f) {
  auto fmt = pixelFormat(f->format);
  if (fmt == Format::Format_Invalid || !planes(*f).planeCount)
    return {};
  auto ref = own(av_frame_clone(f));
  if (!ref)
    return {};
  Format layout(QSize(f->width, f->height), fmt);
  if (f->format == AV_PIX_FMT_YUVJ420P || f->color_range == AVCOL_RANGE_JPEG)
    layout.setColorRange(Format::ColorRange_Full);
  return QVideoFrame(std::make_unique<MemoryBuffer>(std::move(ref), layout));
}

#ifdef QVRPLAY_DMABUF
// The render thread can reject import even after a successful DRM export.
// Keep a single-frame CPU readback path and disable export for later frames.
struct ImportState {
  std::atomic<bool> enabled{true};
  std::atomic<bool> reported{false};
  int id = 0;
};
using State = std::shared_ptr<ImportState>;
class Surface final : public QHwVideoBuffer {
  Frame source;
  Frame readback;
  State state;
  QtMultimediaPrivate::QDmaBufVideoBuffer dma;

public:
  Surface(Frame f, Frame drm, const State &s, const Format &layout,
          QSpan<const QtMultimediaPrivate::DmaBufPlane> desc)
      : QHwVideoBuffer(QVideoFrame::RhiTextureHandle), source(std::move(f)),
        state(s),
        dma(layout.pixelFormat(), layout.frameSize(), desc, std::move(drm)) {}
  QVideoFrameTexturesUPtr mapTextures(QRhi &rhi,
                                      QVideoFrameTexturesUPtr &old) override {
    auto textures = dma.mapTextures(rhi, old);
    if (!textures)
      state->enabled = false;
    if (!state->reported.exchange(true) || !textures) {
      video_delivery(state->id, bool(textures));
      if (qEnvironmentVariableIsSet("QVRPLAY_VIDEO_STATS"))
        qInfo("QVR Play DMA-BUF import: %s", textures ? "active" : "fallback");
    }
    return textures;
  }
  MapData map(QVideoFrame::MapMode mode) override {
    if (mode != QVideoFrame::ReadOnly)
      return {};
    if (!readback) {
      auto f = own(av_frame_alloc());
      if (!f || av_hwframe_transfer_data(f.get(), source.get(), 0) < 0 ||
          pixelFormat(f->format) != dma.pixelFormat())
        return {};
      readback = std::move(f);
    }
    return planes(*readback);
  }
};

inline QVideoFrame importSurface(AVFrame *frame, const State &state) {
  using namespace QtMultimediaPrivate;
  if (!frame->hw_frames_ctx)
    return {};
  auto *ctx = reinterpret_cast<AVHWFramesContext *>(frame->hw_frames_ctx->data);
  auto fmt = pixelFormat(ctx->sw_format);
  if (fmt != Format::Format_NV12 && fmt != Format::Format_P010)
    return {};
  auto drm = own(av_frame_alloc());
  if (!drm)
    return {};
  drm->format = AV_PIX_FMT_DRM_PRIME;
  if (av_hwframe_map(drm.get(), frame, AV_HWFRAME_MAP_READ) < 0)
    return {};
  auto *desc = reinterpret_cast<AVDRMFrameDescriptor *>(drm->data[0]);
  if (!desc)
    return {};
  const auto formats = dmaBufFourccFromPixelFormat(fmt);
  std::array<DmaBufPlane, 2> planes{};
  int count = 0;
  for (int i = 0; i < desc->nb_layers; i++) {
    const auto &layer = desc->layers[i];
    for (int j = 0; j < layer.nb_planes; j++) {
      const auto &p = layer.planes[j];
      if (count >= 2 || p.object_index < 0 ||
          p.object_index >= desc->nb_objects || p.offset < 0 ||
          p.offset > UINT32_MAX || p.pitch <= 0 || p.pitch > UINT32_MAX)
        return {};
      const auto &obj = desc->objects[p.object_index];
      if (obj.fd < 0)
        return {};
      planes[count] = {obj.fd, uint32_t(p.offset), uint32_t(p.pitch),
                       formats[count], DRMModifier(obj.format_modifier)};
      count++;
    }
  }
  if (count != 2)
    return {};
  // The DRM mapping pins the source VA surface and owns the exported fds.
  // Qt's texture handles retain that mapping across in-flight render slots.
  auto source = own(av_frame_clone(frame));
  if (!source)
    return {};
  Format layout(QSize(frame->width, frame->height), fmt);
  if (frame->color_range == AVCOL_RANGE_JPEG)
    layout.setColorRange(Format::ColorRange_Full);
  auto buffer = std::make_unique<Surface>(std::move(source), std::move(drm),
                                          state, layout, planes);
  return QVideoFramePrivate::createFrame(std::move(buffer), layout);
}
#endif
} // namespace video
