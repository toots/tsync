#include "tray.h"

#include <QClipboard>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QGuiApplication>

namespace tsync {

// Above the tray's own deadline for an owner, so that the tray's answer is
// the one the popup reads. Run waits on what the action waits on, an unlock
// dialog included, for as long as the user leaves it open.
static constexpr int callTimeoutMs = 30000;
static constexpr int runTimeoutMs = 3600000;

void Tray::call(const QString &method, const QVariantList &arguments, QJSValue done)
{
    const int timeoutMs = method == QLatin1String("Run") ? runTimeoutMs : callTimeoutMs;
    QDBusMessage message = QDBusMessage::createMethodCall(
        QStringLiteral("org.tsync.Tray"), QStringLiteral("/Tray"), QStringLiteral("org.tsync.Tray"), method);
    message.setArguments(arguments);
    auto *watcher = new QDBusPendingCallWatcher(
        QDBusConnection::sessionBus().asyncCall(message, timeoutMs), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [watcher, done]() mutable {
        const QDBusPendingReply<QString> reply = *watcher;
        if (done.isCallable()) {
            if (reply.isError())
                done.call({QString(), reply.error().message()});
            else
                done.call({reply.value(), QString()});
        }
        watcher->deleteLater();
    });
}

void Tray::state(const QJSValue &done)
{
    call(QStringLiteral("State"), {}, done);
}

void Tray::ask(const QString &domain, const QString &request, const QJSValue &done)
{
    call(QStringLiteral("Ask"), {domain, request}, done);
}

void Tray::run(const QString &action, const QJSValue &done)
{
    call(QStringLiteral("Run"), {action}, done);
}

void Tray::copyText(const QString &text)
{
    QGuiApplication::clipboard()->setText(text);
}

}
