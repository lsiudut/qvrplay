#include <QDesktopServices>
#include <QFileInfo>
#include <QGuiApplication>
#include <QHash>
#include <QMutex>
#include <QPainter>
#include <QPointer>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickImageProvider>
#include <QQuickPaintedItem>
#include <QQuickWindow>
#include <QTimer>
#include <QVideoFrame>
#include <QVideoSink>
#include <QWindow>

extern "C" void request(const char *);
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
    if (sink)
      connect(sink, &QVideoSink::videoFrameChanged, this,
              [this](const QVideoFrame &f) {
                if (isVisible()) {
                  image = f.toImage();
                  update();
                }
              });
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
class Bridge : public QObject {
  Q_OBJECT
  QHash<int, QPointer<QVideoSink>> sinks;

public:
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
  Q_INVOKABLE void detach(int id) {
    if (auto sink = sinks.take(id))
      sink->setVideoFrame({});
    auto &m = mailbox();
    QMutexLocker lock(&m.lock);
    m.frames.remove(id);
  }
  void tick() {
    while (auto s = poll_event()) {
      emit eventReady(QString::fromUtf8(s));
      release_event(s);
    }
    auto &m = mailbox();
    for (auto it = sinks.cbegin(); it != sinks.cend(); ++it) {
      QVideoFrame f;
      {
        QMutexLocker lock(&m.lock);
        f.swap(m.frames[it.key()]);
      }
      if (f.isValid() && it.value())
        it.value()->setVideoFrame(f);
    }
  }
signals:
  void eventReady(QString data);
};
extern "C" int run_ui(const char *qml) {
  int argc = 1;
  char name[] = "qvrplay";
  char *argv[] = {name, nullptr};
  QGuiApplication app(argc, argv);
  app.setApplicationName("QVR Play");
  qmlRegisterType<SoftwareVideo>("QvrPlay", 1, 0, "SoftwareVideo");
  Bridge bridge;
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
