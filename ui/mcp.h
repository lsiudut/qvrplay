// One local request per socket. Only the stdio adapter speaks MCP to clients.
#pragma once
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDir>
#include <QLocalServer>
#include <QLocalSocket>
#include <QLockFile>
#include <QPointer>
#include <QStandardPaths>
#include <QThreadPool>
#include <QTimer>
#include <memory>

extern "C" uint64_t mcp_generation();
extern "C" char *mcp_call(uint64_t, const char *);
extern "C" void mcp_stdio();
extern "C" void mcp_shutdown();
extern "C" void release_event(char *);

static QString mcpName() {
#ifdef Q_OS_WIN
  return "qvrplay-" + QString::fromLatin1(QCryptographicHash::hash(
      QDir::homePath().toUtf8(), QCryptographicHash::Sha256).toHex());
#else
  auto dir = QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation);
  return dir.isEmpty() ? QString() : dir + "/qvrplay-mcp";
#endif
}

extern "C" void mcp_main() {
  int argc = 1;
  char name[] = "qvrplay";
  char *argv[] = {name, nullptr};
  QCoreApplication app(argc, argv);
  mcp_stdio();
}

// Returned storage is copied immediately by the synchronous stdio adapter.
extern "C" const char *mcp_exchange(const char *request) {
  static QByteArray response;
  response.clear();
  QLocalSocket socket;
  const auto name = mcpName();
  if (name.isEmpty())
    return nullptr;
  socket.connectToServer(name);
  if (!socket.waitForConnected(1500))
    return nullptr;
  socket.write(QByteArray(request) + '\n');
  socket.flush();
  while (!socket.canReadLine()) {
    if (socket.bytesAvailable() > 16 * 1024 * 1024 ||
        !socket.waitForReadyRead(60000))
      return nullptr;
  }
  response = socket.readLine();
  return response.constData();
}

class McpServer : public QObject {
  QLocalServer server;
  QThreadPool pool;
  uint64_t generation = 0;
#ifndef Q_OS_WIN
  std::unique_ptr<QLockFile> lock;
#endif

  static void expired(QLocalSocket *peer) {
    // Drop the previous session's data, but tell the adapter why.
    peer->write(R"({"code":"SESSION_CHANGED","error":"Viewer session changed. Call list_cameras again."})" "\n");
    peer->disconnectFromServer();
  }

  void accept() {
    while (auto *s = server.nextPendingConnection()) {
      s->setReadBufferSize(65537);
      connect(s, &QLocalSocket::disconnected, s, &QObject::deleteLater);
      auto timeout = new QTimer(s);
      connect(timeout, &QTimer::timeout, s, &QLocalSocket::abort);
      timeout->start(3000);
      auto read = [this, s, timeout, epoch = generation] {
        if (!timeout->isActive() || !s->canReadLine())
          return;
        timeout->stop();
        auto line = s->readLine();
        if (epoch != generation) {
          expired(s);
          return;
        }
        if (line.contains('\0') || line.size() > 65536) {
          s->abort();
          return;
        }
        // No backlog of recorder jobs. Keep socket I/O on the UI thread.
        if (!pool.tryStart([this, peer = QPointer<QLocalSocket>(s), epoch, line] {
              auto *result = mcp_call(epoch, line.constData());
              QByteArray reply(result);
              release_event(result);
              QMetaObject::invokeMethod(this, [this, peer, epoch, reply] {
                if (peer && epoch == generation && epoch == mcp_generation()) {
                  peer->write(reply + '\n');
                  peer->disconnectFromServer();
                } else if (peer) {
                  expired(peer);
                }
              }, Qt::QueuedConnection);
            })) {
          s->write(R"({"code":"VIEWER_BUSY","error":"Viewer busy. Retry shortly."})" "\n");
          s->disconnectFromServer();
        }
      };
      connect(s, &QLocalSocket::readyRead, s, read);
      read();
    }
  }

public:
  McpServer() {
    pool.setMaxThreadCount(1);
    server.setSocketOptions(QLocalServer::UserAccessOption);
    connect(&server, &QLocalServer::newConnection, this, &McpServer::accept);
  }
  ~McpServer() override {
    server.close();
    mcp_shutdown();
    pool.waitForDone();
  }
  bool update() {
    auto epoch = mcp_generation();
    if (epoch == generation)
      return true;
    server.close();
    generation = epoch;
#ifndef Q_OS_WIN
    lock.reset();
#endif
    if (!epoch)
      return true;
    const auto name = mcpName();
    if (name.isEmpty())
      return false;
#ifndef Q_OS_WIN
    lock = std::make_unique<QLockFile>(name + ".lock");
    lock->setStaleLockTime(0);
    if (!lock->tryLock())
      return false;
    QLocalServer::removeServer(name);
#endif
    return server.listen(name);
  }
};
