// The recorder supplies Annex B elementary video. Use libavformat's raw
// demuxers to recognize access units, keyframes and codec parameter sets.
#include <array>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>

int mux_read(void *, uint8_t *, int);
int mux_write(void *, const uint8_t *, int);
int64_t mux_seek(void *, int64_t);
}

namespace {
// A malformed Annex B stream without frame boundaries must not make the
// parser buffer a whole recording. QVR caps each access unit at 16 MiB.
struct Source {
  void *io;
  int remaining = 32 << 20;
};

int readBytes(void *io, uint8_t *data, int size) {
  auto &source = *static_cast<Source *>(io);
  if (size > source.remaining)
    return AVERROR_INVALIDDATA;
  const int n = mux_read(source.io, data, size);
  if (n > 0)
    source.remaining -= n;
  return n == 0 ? AVERROR_EOF : n < 0 ? AVERROR(EIO) : n;
}

#if LIBAVFORMAT_VERSION_MAJOR < 61
int writeBytes(void *io, uint8_t *data, int size) {
#else
int writeBytes(void *io, const uint8_t *data, int size) {
#endif
  return mux_write(io, data, size) == size ? size : AVERROR(EIO);
}

// MP4 finalization seeks back to patch the size of the media data box.
// AVIO translates relative seeks into absolute positions for its callback.
int64_t seekBytes(void *io, int64_t offset, int whence) {
  if (whence != SEEK_SET || offset < 0)
    return AVERROR(ENOSYS);
  return mux_seek(io, offset) == offset ? offset : AVERROR(EIO);
}

AVIOContext *buffered(void *io, bool output) {
  constexpr int size = 64 * 1024;
  auto *buffer = static_cast<uint8_t *>(av_mallocz(size));
  if (!buffer)
    return nullptr;
  auto *ctx = avio_alloc_context(
      buffer, size, output, io, output ? nullptr : readBytes,
      output ? writeBytes : nullptr, output ? seekBytes : nullptr);
  if (!ctx)
    av_free(buffer);
  return ctx;
}

// Decode order differs from display order for B-frames. The raw demuxer
// doesn't supply timestamps. Rank the parser's picture numbers within the
// codec's reorder window, then write the compressed packets in decode order.
struct Timeline {
  AVCodecParserContext *parser = nullptr;
  AVCodecContext *context = nullptr;
  struct Picture {
    AVPacket *packet;
    int order;
  };
  std::array<Picture, 64> queue{};
  size_t head = 0, count = 0;
  int64_t bytes = 0, decoded = 0, presented = 0;
  int delay = 0;
  AVRational tick;
  AVFormatContext *out;

  ~Timeline() {
    for (auto &picture : queue)
      av_packet_free(&picture.packet);
    if (parser)
      av_parser_close(parser);
    avcodec_free_context(&context);
  }

  int init(AVFormatContext *output, int fps) {
    out = output;
    tick = {1, fps};
    const auto *par = out->streams[0]->codecpar;
    delay = par->video_delay;
    if (delay < 0 || delay >= int(queue.size()))
      return AVERROR_INVALIDDATA;
    if (!delay)
      return 0;
    parser = av_parser_init(par->codec_id);
    context = avcodec_alloc_context3(nullptr);
    if (!parser || !context)
      return AVERROR(ENOMEM);
    parser->flags |= PARSER_FLAG_COMPLETE_FRAMES;
    return avcodec_parameters_to_context(context, par);
  }

  int write(AVPacket *pkt) {
    pkt->duration = 1;
    av_packet_rescale_ts(pkt, tick, out->streams[0]->time_base);
    int ret = av_write_frame(out, pkt);
    return ret < 0 ? ret : out->pb->error;
  }

  int drain(int keep) {
    while (decoded - presented > keep) {
      Picture *next = nullptr;
      for (size_t i = 0; i < count; ++i) {
        auto &p = queue[(head + i) % queue.size()];
        if (p.packet->pts == AV_NOPTS_VALUE && (!next || p.order < next->order))
          next = &p;
      }
      if (!next)
        return AVERROR_INVALIDDATA;
      next->packet->pts = presented++;
      while (count && queue[head].packet->pts != AV_NOPTS_VALUE) {
        auto *&pkt = queue[head].packet;
        int ret = write(pkt);
        if (ret < 0)
          return ret;
        bytes -= pkt->size;
        av_packet_free(&pkt);
        head = (head + 1) % queue.size();
        --count;
      }
    }
    return 0;
  }

  int push(AVPacket *pkt) {
    if (!decoded && !(pkt->flags & AV_PKT_FLAG_KEY))
      return 0;
    if (!delay) {
      pkt->pts = pkt->dts = decoded++;
      return write(pkt);
    }
    uint8_t *data;
    int size;
    if (av_parser_parse2(parser, context, &data, &size, pkt->data, pkt->size,
                         AV_NOPTS_VALUE, AV_NOPTS_VALUE, -1) < 0 ||
        !size)
      return AVERROR_INVALIDDATA;
    int order = parser->output_picture_number;
    if ((pkt->flags & AV_PKT_FLAG_KEY) && !order) {
      int ret = drain(0);
      if (ret < 0)
        return ret;
    }
    if (count == queue.size() || bytes + pkt->size > (32 << 20))
      return AVERROR_INVALIDDATA;
    auto &p = queue[(head + count) % queue.size()];
    p = {av_packet_clone(pkt), order};
    if (!p.packet)
      return AVERROR(ENOMEM);
    ++count;
    bytes += pkt->size;
    p.packet->pts = AV_NOPTS_VALUE;
    p.packet->dts = decoded++ - delay;
    return drain(delay);
  }
};

struct Remux {
  Source source{};
  AVIOContext *reader = nullptr, *writer = nullptr;
  AVFormatContext *input = nullptr, *output = nullptr;
  AVPacket *packet = av_packet_alloc();

  ~Remux() {
    av_packet_free(&packet);
    avformat_close_input(&input);
    avformat_free_context(output);
    for (auto *io : {reader, writer}) {
      if (io) {
        av_freep(&io->buffer);
        avio_context_free(&io);
      }
    }
  }

  int run(void *io, bool hevc, int fps, bool transport) {
    auto *format = av_find_input_format(hevc ? "hevc" : "h264");
    if (!format || fps < 1 || fps > 120)
      return AVERROR(EINVAL);
    source.io = io;
    reader = buffered(&source, false);
    writer = buffered(io, true);
    input = avformat_alloc_context();
    if (!packet || !reader || !writer || !input)
      return AVERROR(ENOMEM);
    input->pb = reader;
    input->flags |= AVFMT_FLAG_CUSTOM_IO;
    input->probesize = 4 << 20;
    input->max_analyze_duration = AV_TIME_BASE;
    int ret = avformat_open_input(&input, nullptr, format, nullptr);
    if (ret < 0)
      return ret;
    if (input->nb_streams != 1)
      return AVERROR_INVALIDDATA;
    AVDictionary *options = nullptr;
    av_dict_set_int(&options, "max_pixels", 4096 * 2304, 0);
    av_dict_set_int(&options, "threads", 1, 0);
    ret = avformat_find_stream_info(input, &options);
    av_dict_free(&options);
    if (ret < 0)
      return ret;
    auto *codec = input->streams[0]->codecpar;
    if (codec->width <= 0 || codec->height <= 0 || !codec->extradata_size)
      return AVERROR_INVALIDDATA;

    ret = avformat_alloc_output_context2(&output, nullptr,
                                         transport ? "mpegts" : "mp4", nullptr);
    if (ret < 0)
      return ret;
    output->pb = writer;
    output->flags |= AVFMT_FLAG_CUSTOM_IO;
    auto *stream = avformat_new_stream(output, nullptr);
    if (!stream)
      return AVERROR(ENOMEM);
    ret = avcodec_parameters_copy(stream->codecpar, codec);
    if (ret < 0)
      return ret;
    stream->codecpar->codec_tag = 0;
    stream->avg_frame_rate = {fps, 1};
    stream->time_base = {1, fps};
    ret = avformat_write_header(output, nullptr);
    if (ret < 0)
      return ret;

    Timeline timeline;
    ret = timeline.init(output, fps);
    if (ret < 0)
      return ret;
    while ((ret = av_read_frame(input, packet)) >= 0) {
      source.remaining = 32 << 20;
      ret = timeline.push(packet);
      av_packet_unref(packet);
      if (ret < 0)
        return ret;
    }
    if (ret != AVERROR_EOF)
      return ret;
    if (reader->error < 0 && reader->error != AVERROR_EOF)
      return reader->error;
    if (!timeline.decoded)
      return AVERROR_INVALIDDATA;
    if (timeline.delay && (ret = timeline.drain(0)) < 0)
      return ret;
    ret = av_write_trailer(output);
    avio_flush(writer);
    return ret < 0 ? ret : writer->error;
  }
};
} // namespace

extern "C" int remux_video(void *io, bool hevc, int fps, bool transport) {
  return Remux{}.run(io, hevc, fps, transport);
}
