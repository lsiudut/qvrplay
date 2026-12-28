#include <QApplication>
#include "mcp.h"
#include <QAudioSink>
#include <QElapsedTimer>
#include <atomic>
#include <memory>
#include <QClipboard>
#include <QMimeData>
#include <QDateTime>
#include <QDesktopServices>
#include <QDir>
#include <QFileDialog>
#include <QFileInfo>
#include <QLineEdit>
#include <QGuiApplication>
#include <QHash>
#include <QIcon>
#include <QMutex>
#include <QPainter>
#include <QPainterPath>
#include <QVariantList>
#include <QPointer>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickImageProvider>
#include <QQuickPaintedItem>
#include <QQuickWindow>
#include <QScreen>
#include <QSettings>
#include <QSysInfo>
#include <QTemporaryFile>
#include <QThreadPool>
#include <QTimer>
#include <QVideoFrame>
#include <QVideoSink>
#include <QWindow>

extern "C" {
#include <libavutil/avutil.h>
}

extern "C" void request(const char *);
extern "C" int64_t video_bitrate(int, int64_t);
extern "C" void detect_objects(int, const char *, const char *, int, bool,
                               void *, int, int);
extern "C" void release_detector();
extern "C" char *poll_event();
extern "C" void release_event(char *);

// Keep only the newest frame per attached tile. A detached generation cannot
// deliver to a new sink, even when its network worker is still unwinding.
struct Mailbox {
  QMutex lock;
  QHash<int, QVideoFrame> frames;
  QHash<int, QImage> previews;
};
static Mailbox &mailbox() {
  static auto *m = new Mailbox;
  return *m;
}
void present(int id, QVideoFrame frame) {
  auto &m = mailbox();
  QMutexLocker lock(&m.lock);
  if (m.frames.contains(id))
    m.frames[id] = std::move(frame);
}
// Each preview has a unique request token. The QML cache releases it on
// eviction, day changes or disconnect. QImage copies share the pixel storage.
void publishPreview(int token, QImage image) {
  auto &m = mailbox();
  QMutexLocker lock(&m.lock);
  m.previews.insert(token, std::move(image));
}

// Only the serialized agent worker uses this reserved preview slot.
struct ImageSink {
  void *out;
  bool (*copy)(void *, const uint8_t *, int, int, int);
};
extern "C" void take_mcp_image(ImageSink *sink) {
  auto &m = mailbox();
  QImage image;
  {
    QMutexLocker lock(&m.lock);
    image = m.previews.take(INT_MIN);
  }
  image.convertTo(QImage::Format_RGB888);
  if (!image.isNull())
    sink->copy(sink->out, image.constBits(), image.width(), image.height(),
               int(image.bytesPerLine()));
}

class Previews final : public QQuickImageProvider {
public:
  Previews() : QQuickImageProvider(QQuickImageProvider::Image) {}
  QImage requestImage(const QString &id, QSize *size, const QSize &) override {
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    auto image = m.previews.value(id.toInt());
    if (size)
      *size = image.size();
    return image;
  }
};

// One painter for the zoomable overlay, the detached still and full-size PNGs.
// Coordinates always refer to the unzoomed image, excluding letterboxing.
static void drawMarks(QPainter &p, const QRectF &rect, const QVariantList &marks) {
  p.save();
  p.setRenderHint(QPainter::Antialiasing);
  p.setClipRect(rect);
  p.translate(rect.topLeft());
  const qreal stroke = qMax(2.0, qMin(rect.width(), rect.height()) / 180.);
  for (const auto &item : marks) {
    const auto m = item.toMap();
    const QPointF a(m["x1"].toDouble() * rect.width(), m["y1"].toDouble() * rect.height());
    const QPointF b(m["x2"].toDouble() * rect.width(), m["y2"].toDouble() * rect.height());
    const auto name = m["color"].toString();
    const QColor color(name == "red" ? "#ff5454" : name == "cyan" ? "#41ecff" :
                       name == "green" ? "#65fa92" : "#ffda37");
    QPainterPath path;
    if (m["type"] == "box") {
      path.addRect(QRectF(a, b).normalized());
    } else {
      const auto length = QLineF(a, b).length();
      if (length <= 0)
        continue;
      const auto head = (b - a) * qMin(0.45, 5 * stroke / length);
      const QPointF side(-head.y() * 0.55, head.x() * 0.55);
      path.moveTo(a);
      path.lineTo(b);
      path.moveTo(b - head + side);
      path.lineTo(b);
      path.lineTo(b - head - side);
    }
    p.setPen(QPen(QColor(0, 0, 0, 190), stroke * 1.8, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.drawPath(path);
    p.setPen(QPen(color, stroke, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.drawPath(path);
  }
  p.restore();
}

class FrameMarks : public QQuickPaintedItem {
  Q_OBJECT
  Q_PROPERTY(QVariantList marks READ marks WRITE setMarks)
  QVariantList shapes;
  QImage still;

public:
  QVariantList marks() const { return shapes; }
  void setMarks(const QVariantList &marks) {
    shapes = marks;
    update();
  }
  Q_INVOKABLE bool freeze(QObject *source) {
    auto sink = qobject_cast<QVideoSink *>(source);
    still = sink ? sink->videoFrame().toImage() : QImage();
    update();
    return !still.isNull();
  }
  void paint(QPainter *p) override {
    auto rect = boundingRect();
    if (!still.isNull()) {
      rect.setSize(QSizeF(still.size()).scaled(rect.size(), Qt::KeepAspectRatio));
      rect.moveCenter(boundingRect().center());
      p->setRenderHint(QPainter::SmoothPixmapTransform);
      p->drawImage(rect, still);
    }
    drawMarks(*p, rect, shapes);
  }
};

// The software scene graph cannot render VideoOutput's YUV shaders.
class SoftwareVideo : public QQuickPaintedItem {
  Q_OBJECT
  Q_PROPERTY(QObject *source WRITE setSource READ source)
  QPointer<QVideoSink> sink;
  QImage image;

public:
  QObject *source() const { return sink; }
  void setSource(QObject *s) {
    if (sink)
      disconnect(sink, nullptr, this, nullptr);
    sink = qobject_cast<QVideoSink *>(s);
    if (sink) {
      // A hidden feed can keep advancing or be stepped while fullscreen.
      // A paused feed will not emit another frame when the grid returns.
      image = sink->videoFrame().toImage();
      update();
      connect(sink, &QVideoSink::videoFrameChanged, this,
              [this](const QVideoFrame &f) {
                if (isVisible()) {
                  image = f.toImage();
                  update();
                }
              });
    }
  }
  void paint(QPainter *p) override {
    if (image.isNull())
      return;
    QSizeF size = image.size();
    size.scale(boundingRect().size(), Qt::KeepAspectRatio);
    QRectF rect(QPointF(), size);
    rect.moveCenter(boundingRect().center());
    p->drawImage(rect, image);
  }
};
// Prefer the platform picker. Without a desktop integration plugin, Qt
// Widgets still provides a location editor and a Show Hidden Files action.
class DesktopPicker : public QObject {
  Q_OBJECT
  QPointer<QFileDialog> dialog;

public:
  enum Mode { Folder, Model, Video };
  Q_ENUM(Mode)

  ~DesktopPicker() override { delete dialog.data(); }

  Q_INVOKABLE void open(QWindow *owner, Mode mode, const QString &title,
                        const QString &initial = {}, const QString &filter = {}) {
    if (dialog)
      return;
    auto *picker = new QFileDialog(nullptr, title);
    dialog = picker;
#ifdef QVRPLAY_SMOKE
    if (qEnvironmentVariableIsSet("QVRPLAY_SMOKE_DIR"))
      picker->setOption(QFileDialog::DontUseNativeDialog);
#endif
    if (mode == Folder) {
      picker->setFileMode(QFileDialog::Directory);
      picker->setOption(QFileDialog::ShowDirsOnly);
    } else if (mode == Video) {
      picker->setAcceptMode(QFileDialog::AcceptSave);
      picker->setDefaultSuffix("mp4");
    } else {
      picker->setFileMode(QFileDialog::ExistingFile);
    }
    if (!filter.isEmpty())
      picker->setNameFilter(filter);
    if (!initial.isEmpty()) {
      if (mode == Folder)
        picker->setDirectory(initial);
      else
        picker->selectFile(initial);
    }
    picker->winId();
    picker->windowHandle()->setTransientParent(owner);
    picker->setWindowModality(Qt::ApplicationModal);
    connect(picker, &QDialog::finished, this, [this, picker](int result) {
      const auto paths = picker->selectedFiles();
      dialog = nullptr;
      picker->deleteLater();
      if (result == QDialog::Accepted && !paths.isEmpty() && !paths.first().isEmpty())
        emit selected(paths.first());
      else
        emit canceled();
    });
    picker->show();
  }

#ifdef QVRPLAY_SMOKE
  // Exercise the real path editor without automating the desktop portal.
  Q_INVOKABLE bool enterPath(const QString &path) {
    if (!dialog || !dialog->isVisible())
      return false;
    auto *edit = dialog->findChild<QLineEdit *>("fileNameEdit");
    if (!edit)
      return false;
    edit->setText(path);
    QMetaObject::invokeMethod(dialog, "accept");
    return !dialog;
  }
#endif

signals:
  void selected(const QString &path);
  void canceled();
};

// One active feed, bounded independently of frame delivery. Only the GUI
// thread owns the device. A slow sink never blocks a playback worker.
struct AudioChunk {
  qint64 stamp;
  int rate;
  QByteArray pcm;
};
static std::atomic<int> audioSource{0};
static QMutex audioMutex;
static QList<AudioChunk> audioQueue;

extern "C" bool listening(int id) { return id > 0 && audioSource == id; }
extern "C" void enqueue_audio(int id, int64_t stamp, uint32_t rate,
                              const int16_t *samples, int count) {
  QMutexLocker lock(&audioMutex);
  if (!listening(id))
    return;
  if (audioQueue.size() >= 16)
    audioQueue.removeFirst();
  audioQueue.append(AudioChunk{stamp, int(rate),
                               QByteArray(reinterpret_cast<const char *>(samples),
                                          count * 2)});
}

class Bridge : public QObject {
  Q_OBJECT
  QHash<int, QPointer<QVideoSink>> sinks;
  McpServer mcp;
  QElapsedTimer uptime;
  std::unique_ptr<QAudioSink> sound;
  QIODevice *output = nullptr;
  AudioChunk chunk{};

  void resetSound() {
    output = nullptr;
    if (sound)
      sound->reset();
    sound.reset();
    chunk = {};
  }

  void pumpSound() {
    const auto id = audioSource.load();
    if (!id)
      return;
    if (chunk.pcm.isEmpty()) {
      QMutexLocker lock(&audioMutex);
      if (audioQueue.isEmpty())
        return;
      chunk = audioQueue.takeFirst();
    }
    const auto video = frameTime(id);
    if (!video)
      return;
    // Allow relative clocks for live cameras, but discard stale replay data.
    if (chunk.stamp > video - 86400000 && chunk.stamp < video + 86400000) {
      if (chunk.stamp < video - 1000 || chunk.stamp > video + 2000) {
        chunk = {};
        return;
      }
      if (chunk.stamp > video + 150)
        return;
    }
    if (!sound || sound->format().sampleRate() != chunk.rate) {
      QAudioFormat format;
      format.setChannelCount(1);
      format.setSampleRate(chunk.rate);
      format.setSampleFormat(QAudioFormat::Int16);
      sound = std::make_unique<QAudioSink>(format);
      sound->setBufferSize(chunk.rate / 2);
      output = sound->start();
    }
    if (!output || sound->state() == QtAudio::StoppedState) {
      chunk = {};
      return;
    }
    auto size = qMin<qsizetype>(sound->bytesFree(), chunk.pcm.size());
    if (size > 0) {
      auto n = output->write(chunk.pcm.constData(), size);
      if (n < 0)
        chunk = {};
      else
        chunk.pcm.remove(0, n);
    }
  }

  QImage snapshot;
  QString snapshotName;
  QThreadPool writer;
  QThreadPool inference;
  const QString settingsPath;
  QPointer<QWindow> grid;
  QRect normal;
  bool maximized = false;

  void captureGrid() {
    if (!grid)
      return;
    // A minimized window or a fullscreen camera must never replace the
    // grid's last normal rectangle or its maximized state.
    if (grid->visibility() == QWindow::Windowed) {
      normal = grid->geometry();
      maximized = false;
    } else if (grid->visibility() == QWindow::Maximized) {
      maximized = true;
    }
  }

  void saveGrid() {
    if (!grid)
      return;
    captureGrid();
    if (settingsPath.isEmpty())
      return;
    QSettings settings(settingsPath, QSettings::IniFormat);
    settings.setValue("normal", normal);
    settings.setValue("maximized", maximized);
  }

public:
  ~Bridge() override { releaseDetector(); }
  explicit Bridge(const QString &path) : settingsPath(path) {
    uptime.start();
    writer.setMaxThreadCount(1);
    inference.setMaxThreadCount(1);
    if (!path.isEmpty()) {
      QSettings settings(path, QSettings::IniFormat);
      normal = settings.value("normal").toRect();
      maximized = settings.value("maximized", false).toBool();
    }
    connect(qApp, &QCoreApplication::aboutToQuit, this, &Bridge::saveGrid);
  }

  Q_INVOKABLE QString executable() const {
    return qEnvironmentVariable("APPIMAGE", QCoreApplication::applicationFilePath());
  }
  // A sink update can precede rendering. Report the next swap on the GUI
  // thread, including when a paused frame needs a one-off redraw.
  Q_INVOKABLE void confirmView(quint64 request, QQuickWindow *window) {
    if (!window)
      return;
    connect(window, &QQuickWindow::frameSwapped, this,
            [this, request] { emit viewPresented(request); },
            Qt::ConnectionType(Qt::QueuedConnection | Qt::SingleShotConnection));
    window->update();
  }
  Q_INVOKABLE bool mcpCurrent(quint64 epoch) const {
    return epoch && epoch == mcp_generation();
  }
  Q_INVOKABLE QString buildDetails() const {
    return QStringLiteral("%1 · %2\nQt %3\nFFmpeg %4")
        .arg(QSysInfo::kernelType(), QSysInfo::currentCpuArchitecture(),
             QString::fromLatin1(qVersion()), QString::fromLatin1(av_version_info()));
  }
  Q_INVOKABLE void copyText(const QString &text) {
    QGuiApplication::clipboard()->setText(text);
  }

  Q_INVOKABLE void showGrid(QWindow *window, QWindow *login) {
    if (!grid) {
      grid = window;
      // Read size and state together once Qt has applied the window change.
      // MinGW can put import thunks in a signal initializer list, which
      // prevents Qt from looking up the signals in QWindow's metaobject.
      connect(grid, &QWindow::xChanged, this, &Bridge::captureGrid,
              Qt::QueuedConnection);
      connect(grid, &QWindow::yChanged, this, &Bridge::captureGrid,
              Qt::QueuedConnection);
      connect(grid, &QWindow::widthChanged, this, &Bridge::captureGrid,
              Qt::QueuedConnection);
      connect(grid, &QWindow::heightChanged, this, &Bridge::captureGrid,
              Qt::QueuedConnection);
      connect(grid, &QWindow::visibilityChanged, this, &Bridge::captureGrid,
              Qt::QueuedConnection);
    }
    const bool wayland = QGuiApplication::platformName().startsWith("wayland");
    QScreen *screen = nullptr;
    if (!wayland && normal.isValid())
      screen = QGuiApplication::screenAt(normal.center());
    if (!screen)
      screen = login->screen();
    const QRect area = screen->availableGeometry();
    if (!normal.isValid()) {
      normal.setSize(QSize(qMin(1360, qRound(area.width() * 0.9)),
                           qMin(850, qRound(area.height() * 0.88))));
      normal.moveCenter(area.center());
    }
    normal.setSize(
        normal.size().boundedTo(area.size()).expandedTo(grid->minimumSize()));
    if (!area.contains(normal))
      normal.moveCenter(area.center());
    if (wayland)
      grid->resize(normal.size());
    else
      grid->setGeometry(normal);
    // Give the native window a normal size before requesting maximization.
    grid->create();
    if (maximized)
      grid->showMaximized();
    else
      grid->showNormal();
  }

  Q_INVOKABLE void hideGrid() {
    saveGrid();
    grid->hide();
  }

  Q_INVOKABLE void enterCameraFullscreen(QWindow *window) {
    // showFullScreen() clears WindowMaximized. Keep it set so Wayland
    // compositors can restore the maximized grid when fullscreen ends.
    if (window)
      window->setWindowStates(window->windowStates() | Qt::WindowFullScreen);
  }
  Q_INVOKABLE void releasePreview(int token) {
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    m.previews.remove(token);
  }
  // Only the GUI thread touches the sink. The worker owns a reference to
  // one displayed frame, released as soon as the scaled copy is ready.
  Q_INVOKABLE bool detect(int id, int job, const QString &path,
                          const QString &classes, int confidence,
                          bool hardware) {
    const auto sink = sinks.value(id);
    if (!sink)
      return false;
    auto frame = sink->videoFrame();
    if (!frame.isValid())
      return false;
    inference.start([frame, job, model = path.toUtf8(),
                     filter = classes.toUtf8(), confidence,
                     hardware]() mutable {
      detect_objects(job, model.constData(), filter.constData(), confidence,
                     hardware, &frame, frame.width(), frame.height());
    });
    return true;
  }
  Q_INVOKABLE void releaseDetector() {
    inference.start([] { release_detector(); });
  }

  // Capture before the folder dialog. Never re-read the sink when it closes.
  Q_INVOKABLE bool capture(int id, int channel, const QVariantList &marks) {
    auto sink = sinks.value(id);
    if (!sink)
      return false;
    const auto frame = sink->videoFrame();
    snapshot = frame.toImage();
    if (snapshot.isNull())
      return false;
    if (!marks.isEmpty()) {
      snapshot = snapshot.convertToFormat(QImage::Format_ARGB32_Premultiplied);
      if (snapshot.isNull())
        return false;
      QPainter painter(&snapshot);
      drawMarks(painter, snapshot.rect(), marks);
    }
    const auto stamp = frame.startTime() > 0
                           ? QDateTime::fromMSecsSinceEpoch(frame.startTime() / 1000)
                           : QDateTime::currentDateTime();
    snapshotName = QString("QVR-%1-%2-XXXXXX.png")
                       .arg(channel)
                       .arg(stamp.toString("yyyyMMdd-HHmmss-zzz"));
    return true;
  }
  Q_INVOKABLE bool copySnapshot() {
    auto *clipboard = QGuiApplication::clipboard();
    if (snapshot.isNull() || !clipboard) {
      snapshot = {};
      return false;
    }
    clipboard->setImage(snapshot);
    snapshot = {};
    const auto *data = clipboard->mimeData();
    return data && data->hasImage();
  }
#ifdef QVRPLAY_SMOKE
  Q_INVOKABLE bool clipboardMatchesFrame(int id) const {
    const auto sink = sinks.value(id);
    const auto image = QGuiApplication::clipboard()->image();
    return sink && !image.isNull() && image == sink->videoFrame().toImage();
  }
#endif
  Q_INVOKABLE void discardSnapshot() { snapshot = {}; }
  Q_INVOKABLE void saveSnapshot(const QString &path) {
    if (snapshot.isNull())
      return;
    writer.start([this, path, name = snapshotName, image = std::move(snapshot)] {
      QDir dir(path);
      QTemporaryFile output(dir.filePath(name));
      // On Linux QTemporaryFile can stay anonymous until fileName() links it.
      const bool saved = !path.isEmpty() && dir.isAbsolute() && output.open() &&
                         image.save(&output, "PNG") && output.flush() &&
                         !output.fileName().isEmpty();
      if (saved)
        output.setAutoRemove(false);
      emit snapshotSaved(saved);
    });
  }
  Q_INVOKABLE void showFolder(const QString &path) {
    QDesktopServices::openUrl(
        QUrl::fromLocalFile(QFileInfo(path).absolutePath()));
  }
  Q_INVOKABLE void send(QString data) { request(data.toUtf8().constData()); }
  Q_INVOKABLE void attach(int id, QObject *sink) {
    sinks[id] = qobject_cast<QVideoSink *>(sink);
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    m.frames.insert(id, QVideoFrame());
  }
  // Change generation without clearing the picture held by VideoOutput.
  Q_INVOKABLE void replaceStream(int previous, int id) {
    auto sink = sinks.take(previous);
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    m.frames.remove(previous);
    sinks.insert(id, sink);
    m.frames.insert(id, QVideoFrame());
  }
  Q_INVOKABLE qint64 elapsed() const { return uptime.elapsed(); }
  Q_INVOKABLE void listen(int previous, int next) {
    if (!next && !listening(previous))
      return;
    {
      QMutexLocker lock(&audioMutex);
      audioSource = next;
      audioQueue.clear();
    }
    resetSound();
  }
  Q_INVOKABLE qint64 frameTime(int id) const {
    const auto sink = sinks.value(id);
    return sink ? sink->videoFrame().startTime() / 1000 : 0;
  }
  Q_INVOKABLE qint64 bitrate(int id, qint64 stamp) const {
    return video_bitrate(id, stamp);
  }
  Q_INVOKABLE void clearFrame(int id) {
    if (auto sink = sinks.value(id))
      sink->setVideoFrame({});
  }
  Q_INVOKABLE qint64 freeze(int id) {
    // Drop any in-flight delivery and keep the exact image in the sink.
    auto &m = mailbox();
    {
      QMutexLocker lock(&m.lock);
      m.frames.remove(id);
    }
    return frameTime(id);
  }
  Q_INVOKABLE void prepareStep(int job) {
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    m.frames.insert(job, QVideoFrame());
  }
  Q_INVOKABLE bool finishStep(int job, int id) {
    auto &m = mailbox();
    QVideoFrame frame;
    {
      QMutexLocker lock(&m.lock);
      frame = m.frames.take(job);
    }
    const auto sink = sinks.value(id);
    if (!sink || !frame.isValid())
      return false;
    sink->setVideoFrame(frame);
    return true;
  }
  Q_INVOKABLE void detach(int id) {
    if (auto sink = sinks.take(id))
      sink->setVideoFrame({});
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    m.frames.remove(id);
  }
  void tick() {
    if (!mcp.update())
      emit eventReady(QStringLiteral(R"({"type":"mcpFailed"})"));
    pumpSound();
    while (auto s = poll_event()) {
      emit eventReady(QString::fromUtf8(s));
      release_event(s);
    }
    auto &m = mailbox();
    for (auto it = sinks.cbegin(); it != sinks.cend(); ++it) {
      QVideoFrame f;
      {
        QMutexLocker lock(&m.lock);
        auto pending = m.frames.find(it.key());
        if (pending != m.frames.end())
          f.swap(pending.value());
      }
      if (f.isValid() && it.value())
        it.value()->setVideoFrame(f);
    }
  }
signals:
  void viewPresented(quint64 request);
  void snapshotSaved(bool saved);
  void eventReady(QString data);
};
// Match qvrplay.svg even when launched without an installed icon theme
// entry or the Qt SVG plugin (for example, from a portable build).
static QIcon applicationIcon() {
  QIcon icon;
  for (int size : {16, 24, 32, 48, 64, 128, 256}) {
    QPixmap pixmap(size, size);
    pixmap.fill(Qt::transparent);
    QPainter painter(&pixmap);
    painter.setRenderHint(QPainter::Antialiasing);
    painter.setWindow(0, 0, 120, 120);
    painter.setPen(Qt::NoPen);
    painter.setBrush(QColor(0x56, 0xe0, 0xc3));
    painter.drawRoundedRect(QRectF(0, 0, 120, 120), 32, 32);
    for (int y : {28, 64}) {
      for (int x : {28, 64}) {
        painter.setBrush(x == 64 && y == 64 ? QColor(0x00, 0x6f, 0x60)
                                            : QColor(0x10, 0x1e, 0x29));
        painter.drawRoundedRect(QRectF(x, y, 28, 28), 6, 6);
      }
    }
    painter.end();
    icon.addPixmap(pixmap);
  }
  return icon;
}

extern "C" int run_ui(const char *qml, const char *windowSettings) {
  int argc = 1;
  char name[] = "qvrplay";
  char *argv[] = {name, nullptr};
  QApplication app(argc, argv);
  app.setApplicationName("qvrplay");
  app.setApplicationDisplayName("QVR Play");
  app.setDesktopFileName("qvrplay");
  app.setWindowIcon(applicationIcon());
  qmlRegisterType<DesktopPicker>("QvrPlay", 1, 0, "DesktopPicker");
  qmlRegisterType<FrameMarks>("QvrPlay", 1, 0, "FrameMarks");
  qmlRegisterType<SoftwareVideo>("QvrPlay", 1, 0, "SoftwareVideo");
  Bridge bridge(QString::fromUtf8(windowSettings));
  QQmlApplicationEngine engine;
  engine.addImageProvider("previews", new Previews());
  engine.rootContext()->setContextProperty("backend", &bridge);
  engine.loadData(QByteArray(qml), QUrl("qrc:/Main.qml"));
  if (engine.rootObjects().isEmpty())
    return 1;
  QTimer timer;
  QObject::connect(&timer, &QTimer::timeout, &bridge, &Bridge::tick);
  timer.start(16);
  return app.exec();
}
#include "bridge.moc"
