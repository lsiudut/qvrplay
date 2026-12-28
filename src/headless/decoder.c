#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libswscale/swscale.h>
#include <stdint.h>
#include <string.h>

// glibc passes the original writable argv to ELF constructors. Rust takes
// its owned copies before calling scrub_password_args at startup.
#ifdef __GLIBC__
static int count;
static char **args;
__attribute__((constructor)) static void save_args(int argc, char **argv,
                                                   char **envp) {
  (void)envp;
  count = argc;
  args = argv;
}
void scrub_password_args(void) {
  for (int i = 1; i < count; i++) {
    char *value = NULL;
    if (!strcmp(args[i], "--password") && i + 1 < count)
      value = args[++i];
    else if (!strncmp(args[i], "--password=", 11))
      value = args[i] + 11;
    if (value)
      memset(value, '*', strlen(value));
  }
}
#else
void scrub_password_args(void) {}
#endif

#include "../client/scan.h"
bool agent_scan(AVCodecContext *d, const uint8_t *bytes, int n, int64_t pts, Scan *scan) {
  return scan_packet(d, bytes, n, pts, scan);
}

AVCodecContext *agent_decoder(int kind) {
  enum AVCodecID id = kind == 2 ? AV_CODEC_ID_MJPEG
                      : kind    ? AV_CODEC_ID_HEVC
                                : AV_CODEC_ID_H264;
  const AVCodec *codec = avcodec_find_decoder(id);
  if (!codec)
    return NULL;
  AVCodecContext *d = avcodec_alloc_context3(codec);
  if (!d)
    return NULL;
  d->max_pixels = 16777216;
  d->thread_count = 1;
  if (avcodec_open2(d, codec, NULL) < 0)
    avcodec_free_context(&d);
  return d;
}
void agent_free(AVCodecContext *d) { avcodec_free_context(&d); }

static int decode(AVCodecContext *d, AVPacket *pkt, int64_t at, ImageSink *sink) {
  if (!d || avcodec_send_packet(d, pkt) < 0)
    return -1;
  AVFrame *f = av_frame_alloc();
  if (!f)
    return -1;
  int n = 0;
  while (avcodec_receive_frame(d, f) == 0) {
    if (f->best_effort_timestamp >= at) {
      n = deliver(f, sink, NULL);
      break;
    }
  }
  av_frame_free(&f);
  return n;
}

int agent_packet(AVCodecContext *d, const uint8_t *data, int size,
                 int64_t stamp, int64_t at, ImageSink *sink) {
  if (!size)
    return decode(d, NULL, at, sink);
  AVPacket *pkt = av_packet_alloc();
  int n = -1;
  if (pkt && av_new_packet(pkt, size) == 0) {
    memcpy(pkt->data, data, size);
    pkt->pts = stamp;
    n = decode(d, pkt, at, sink);
  }
  av_packet_free(&pkt);
  return n;
}

typedef struct {
  const uint8_t *p;
  int size;
} Segment;
static int read_segment(void *opaque, uint8_t *buffer, int length) {
  Segment *s = opaque;
  if (!s->size)
    return AVERROR_EOF;
  int n = FFMIN(s->size, length);
  memcpy(buffer, s->p, n);
  s->p += n;
  s->size -= n;
  return n;
}
int agent_segment(const uint8_t *data, int size, ImageSink *sink) {
  Segment s = {data, size};
  uint8_t *buf = av_malloc(32768);
  if (!buf)
    return -1;
  AVIOContext *io =
      avio_alloc_context(buf, 32768, 0, &s, read_segment, NULL, NULL);
  if (!io) {
    av_free(buf);
    return -1;
  }
  AVFormatContext *fmt = avformat_alloc_context();
  AVPacket *pkt = av_packet_alloc();
  AVCodecContext *d = NULL;
  int n = 0, stream = -1;
  if (!fmt || !pkt)
    goto done;
  fmt->pb = io;
  fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
  if (avformat_open_input(&fmt, NULL, av_find_input_format("mpegts"), NULL) < 0)
    goto done;
  for (int i = 0; i < 512 && !n && av_read_frame(fmt, pkt) >= 0; i++) {
    enum AVCodecID id = fmt->streams[pkt->stream_index]->codecpar->codec_id;
    if (!d && (id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC)) {
      d = agent_decoder(id == AV_CODEC_ID_HEVC);
      stream = pkt->stream_index;
    }
    if (d && pkt->stream_index == stream)
      n = decode(d, pkt, INT64_MIN, sink);
    av_packet_unref(pkt);
  }
  if (!n && d)
    n = decode(d, NULL, INT64_MIN, sink);
done:
  agent_free(d);
  av_packet_free(&pkt);
  avformat_close_input(&fmt);
  av_freep(&io->buffer);
  avio_context_free(&io);
  return n;
}
