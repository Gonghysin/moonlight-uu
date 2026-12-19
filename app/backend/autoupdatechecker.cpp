#include "autoupdatechecker.h"

#include <QNetworkReply>
#include <QJsonDocument>
#include <QJsonArray>
#include <QJsonObject>
#include <QCoreApplication>
#include <QGuiApplication>
#include <QStandardPaths>
#include <QProcess>
#include <QDir>
#include <QFileInfo>
#include <QTimer>
#include <QSysInfo>
#include <QNetworkProxyFactory>

// Releases of this fork. Each release carries one asset per platform.
static const char* kReleaseApi = "https://api.github.com/repos/Gonghysin/moonlight-uu/releases/latest";

// Download mirrors tried after GitHub itself when it is too slow. Downloads are
// checked against the SHA-256 that the GitHub API reports, so a mirror can't
// slip in a different file. MOONLIGHT_UPDATE_MIRRORS (";"-separated URL
// prefixes) replaces this list.
static const char* kDefaultMirrors[] = {
    "https://gh-proxy.com/",
    "https://ghfast.top/",
};

// Give up on a download source that delivers less than this in 15 seconds
static const qint64 kMinBytesPerCheck = 512 * 1024;
static const int kStallCheckMs = 15000;

// Moonlight disables proxies for host connections. Updates go to GitHub,
// which often needs the system proxy (e.g. Clash) to be reachable at speed.
class SystemProxyFactory : public QNetworkProxyFactory
{
public:
    QList<QNetworkProxy> queryProxy(const QNetworkProxyQuery& query) override
    {
        QList<QNetworkProxy> proxies = QNetworkProxyFactory::systemProxyForQuery(query);
        // On Linux, systemProxyForQuery() only reads the environment
        return proxies.isEmpty() ? QList<QNetworkProxy>{ QNetworkProxy::NoProxy } : proxies;
    }
};

AutoUpdateChecker::AutoUpdateChecker(QObject *parent) :
    QObject(parent),
    m_Nam(new QNetworkAccessManager(this)),
    m_UpdateAvailable(false),
    m_Busy(false),
    m_Progress(0),
    m_DownloadFile(nullptr),
    m_SourceIndex(0),
    m_DownloadReply(nullptr),
    m_StallTimer(new QTimer(this)),
    m_BytesAtLastCheck(0),
    m_Hash(QCryptographicHash::Sha256)
{
    m_Nam->setProxyFactory(new SystemProxyFactory());
    m_StallTimer->setInterval(kStallCheckMs);
    connect(m_StallTimer, &QTimer::timeout, this, &AutoUpdateChecker::checkDownloadSpeed);
    m_Nam->setStrictTransportSecurityEnabled(true);
    m_Nam->setRedirectPolicy(QNetworkRequest::NoLessSafeRedirectPolicy);
    qDebug() << "Current Moonlight version:" << VERSION_STR;
}

void AutoUpdateChecker::start()
{
    // Give the network a moment after startup, then check quietly
    QTimer::singleShot(3000, this, [this]() { requestReleaseInfo(false); });
}

void AutoUpdateChecker::checkNow()
{
    if (m_Busy) {
        return;
    }
    setStatus(QString::fromUtf8("正在检查更新…"), true);
    requestReleaseInfo(true);
}

void AutoUpdateChecker::setStatus(const QString& status, bool busy)
{
    m_Status = status;
    m_Busy = busy;
    emit stateChanged();
}

void AutoUpdateChecker::requestReleaseInfo(bool interactive)
{
    QNetworkRequest request{QUrl(kReleaseApi)};
    request.setRawHeader("Accept", "application/vnd.github+json");
    request.setRawHeader("User-Agent", "moonlight-uu-updater");
    request.setTransferTimeout(20000);
    QNetworkReply* reply = m_Nam->get(request);
    connect(reply, &QNetworkReply::finished, this, [this, reply, interactive]() {
        handleReleaseInfo(reply, interactive);
    });
}

QVector<int> AutoUpdateChecker::parseVersion(QString version)
{
    if (version.startsWith('v') || version.startsWith('V')) {
        version.remove(0, 1);
    }
    QVector<int> result;
    for (const QString& component : version.split('.')) {
        result.append(component.toInt());
    }
    return result;
}

int AutoUpdateChecker::compareVersion(const QVector<int>& version1, const QVector<int>& version2)
{
    for (int i = 0; i < qMax(version1.count(), version2.count()); i++) {
        int v1 = i < version1.count() ? version1[i] : 0;
        int v2 = i < version2.count() ? version2[i] : 0;
        if (v1 != v2) {
            return v1 < v2 ? -1 : 1;
        }
    }
    return 0;
}

bool AutoUpdateChecker::assetMatchesPlatform(const QString& name)
{
    QString lower = name.toLower();
#if defined(Q_OS_WIN32)
    return lower.endsWith(".msi") && lower.contains("x64");
#elif defined(Q_OS_DARWIN)
    return lower.endsWith(".dmg");
#else
    return lower.endsWith(".appimage") && lower.contains(QSysInfo::currentCpuArchitecture() == "arm64" ? "aarch64" : "x86_64");
#endif
}

void AutoUpdateChecker::handleReleaseInfo(QNetworkReply* reply, bool interactive)
{
    reply->deleteLater();

    if (reply->error() != QNetworkReply::NoError) {
        qWarning() << "Update check failed:" << reply->errorString();
        if (interactive) {
            setStatus(QString::fromUtf8("检查更新失败：无法连接 GitHub"), false);
        }
        return;
    }

    QJsonObject release = QJsonDocument::fromJson(reply->readAll()).object();
    QString tag = release["tag_name"].toString();
    if (tag.isEmpty()) {
        if (interactive) {
            setStatus(QString::fromUtf8("检查更新失败：发布信息不完整"), false);
        }
        return;
    }

    m_LatestVersion = tag.startsWith('v') ? tag.mid(1) : tag;
    m_ReleaseNotes = release["body"].toString();
    m_ReleaseUrl = release["html_url"].toString();
    m_AssetUrl.clear();
    m_AssetName.clear();
    for (const QJsonValue& asset : release["assets"].toArray()) {
        QJsonObject obj = asset.toObject();
        if (assetMatchesPlatform(obj["name"].toString())) {
            m_AssetName = obj["name"].toString();
            m_AssetUrl = obj["browser_download_url"].toString();
            QString digest = obj["digest"].toString();
            m_AssetSha256 = digest.startsWith("sha256:") ? digest.mid(7).toLower() : QString();
            break;
        }
    }

    bool newer = compareVersion(parseVersion(VERSION_STR), parseVersion(m_LatestVersion)) < 0;
    m_UpdateAvailable = newer && !m_AssetUrl.isEmpty();
    qDebug() << "Latest release:" << m_LatestVersion << "asset:" << m_AssetName << "update available:" << m_UpdateAvailable;

    if (m_UpdateAvailable) {
        emit onUpdateAvailable(m_LatestVersion, m_ReleaseUrl);
        setStatus(QString::fromUtf8("发现新版本 %1").arg(m_LatestVersion), false);
    }
    else if (interactive) {
        setStatus(newer ? QString::fromUtf8("新版本 %1 还没有这个系统的安装包").arg(m_LatestVersion)
                        : QString::fromUtf8("已是最新版本（%1）").arg(VERSION_STR), false);
    }
    else {
        emit stateChanged();
    }
}

void AutoUpdateChecker::installUpdate()
{
    if (m_Busy || !m_UpdateAvailable || m_AssetUrl.isEmpty()) {
        return;
    }

    m_Sources.clear();
    m_Sources.append(m_AssetUrl);
    QStringList mirrors;
    if (qEnvironmentVariableIsSet("MOONLIGHT_UPDATE_MIRRORS")) {
        mirrors = qEnvironmentVariable("MOONLIGHT_UPDATE_MIRRORS").split(';', Qt::SkipEmptyParts);
    }
    else {
        for (const char* mirror : kDefaultMirrors) {
            mirrors.append(mirror);
        }
    }
    // Without a checksum we can't trust a mirror, so only use GitHub itself
    if (!m_AssetSha256.isEmpty()) {
        for (const QString& mirror : mirrors) {
            m_Sources.append(mirror + m_AssetUrl);
        }
    }

    m_SourceIndex = 0;
    startDownload();
}

void AutoUpdateChecker::startDownload()
{
    QString dir = QStandardPaths::writableLocation(QStandardPaths::TempLocation) + "/moonlight-update";
    QDir().mkpath(dir);
    QString path = dir + "/" + m_AssetName;
    QFile::remove(path);

    m_DownloadFile = new QFile(path, this);
    if (!m_DownloadFile->open(QIODevice::WriteOnly)) {
        setStatus(QString::fromUtf8("无法写入临时文件"), false);
        delete m_DownloadFile;
        m_DownloadFile = nullptr;
        return;
    }
    m_Hash.reset();

    m_Progress = 0;
    emit progressChanged();
    setStatus(m_SourceIndex == 0 ? QString::fromUtf8("正在下载 %1…").arg(m_LatestVersion)
                                 : QString::fromUtf8("下载太慢，换用备用线路 %1…").arg(m_SourceIndex), true);

    QNetworkRequest request{QUrl(m_Sources[m_SourceIndex])};
    request.setRawHeader("User-Agent", "moonlight-uu-updater");
    m_DownloadReply = m_Nam->get(request);
    QNetworkReply* reply = m_DownloadReply;
    connect(reply, &QNetworkReply::readyRead, this, [this, reply]() {
        QByteArray data = reply->readAll();
        m_Hash.addData(data);
        m_DownloadFile->write(data);
    });
    connect(reply, &QNetworkReply::downloadProgress, this, [this](qint64 received, qint64 total) {
        if (total > 0) {
            m_Progress = (double)received / (double)total;
            emit progressChanged();
        }
    });
    connect(reply, &QNetworkReply::finished, this, [this, reply]() {
        handleDownloadFinished(reply);
    });

    m_BytesAtLastCheck = 0;
    m_StallTimer->start();
}

void AutoUpdateChecker::checkDownloadSpeed()
{
    if (m_DownloadReply == nullptr || m_DownloadFile == nullptr) {
        m_StallTimer->stop();
        return;
    }

    qint64 now = m_DownloadFile->size();
    bool tooSlow = now - m_BytesAtLastCheck < kMinBytesPerCheck;
    m_BytesAtLastCheck = now;

    if (tooSlow && m_SourceIndex + 1 < m_Sources.count()) {
        qWarning() << "Update download too slow from" << m_Sources[m_SourceIndex] << "- trying next source";
        m_DownloadReply->setProperty("switchingSource", true);
        m_DownloadReply->abort();
    }
}

void AutoUpdateChecker::handleDownloadFinished(QNetworkReply* reply)
{
    m_StallTimer->stop();
    m_DownloadReply = nullptr;
    reply->deleteLater();

    QByteArray rest = reply->readAll();
    m_Hash.addData(rest);
    m_DownloadFile->write(rest);
    m_DownloadFile->close();
    QString path = m_DownloadFile->fileName();
    delete m_DownloadFile;
    m_DownloadFile = nullptr;

    bool switching = reply->property("switchingSource").toBool();
    bool failed = reply->error() != QNetworkReply::NoError;
    QString hash = QString::fromLatin1(m_Hash.result().toHex());
    bool badHash = !failed && !m_AssetSha256.isEmpty() && hash != m_AssetSha256;
    if (badHash) {
        qWarning() << "Update checksum mismatch from" << m_Sources[m_SourceIndex] << hash;
    }

    if (switching || failed || badHash) {
        QFile::remove(path);
        if (m_SourceIndex + 1 < m_Sources.count()) {
            m_SourceIndex++;
            startDownload();
        }
        else {
            setStatus(badHash ? QString::fromUtf8("下载的文件校验失败，已放弃安装")
                              : QString::fromUtf8("下载失败：%1").arg(reply->errorString()), false);
        }
        return;
    }

    setStatus(QString::fromUtf8("正在安装，完成后会自动重新打开…"), true);

    QString error;
    if (!launchInstaller(path, error)) {
        setStatus(QString::fromUtf8("安装失败：%1").arg(error), false);
        return;
    }

    // The installer waits for us to exit before replacing our files
    QTimer::singleShot(500, qApp, &QCoreApplication::quit);
}

bool AutoUpdateChecker::launchInstaller(const QString& path, QString& error)
{
    qint64 pid = QCoreApplication::applicationPid();

#if defined(Q_OS_WIN32)
    // msiexec asks for elevation itself; once it's done, start the installed copy again
    QString exe = QDir::toNativeSeparators(QCoreApplication::applicationFilePath());
    QString script = QString(
        "Wait-Process -Id %1 -ErrorAction SilentlyContinue; "
        "$p = Start-Process msiexec.exe -ArgumentList '/i \"%2\" ADDDESKTOPSHORTCUT=1 /passive /norestart' -Wait -PassThru; "
        "Start-Process '%3'")
        .arg(pid)
        .arg(QDir::toNativeSeparators(path))
        .arg(exe);
    if (!QProcess::startDetached("powershell.exe", {"-NoProfile", "-WindowStyle", "Hidden", "-Command", script})) {
        error = QString::fromUtf8("无法启动安装程序");
        return false;
    }
    return true;
#elif defined(Q_OS_DARWIN)
    // Replace the running .app bundle with the one in the disk image, then reopen it
    QDir bundle(QCoreApplication::applicationDirPath());
    bundle.cdUp();
    bundle.cdUp();
    QString bundlePath = bundle.absolutePath();
    if (!bundlePath.endsWith(".app")) {
        error = QString::fromUtf8("找不到程序所在位置");
        return false;
    }
    QString script = QString(
        "while kill -0 %1 2>/dev/null; do sleep 0.3; done; "
        "MNT=$(mktemp -d); "
        "hdiutil attach -nobrowse -readonly -mountpoint \"$MNT\" \"%2\" || exit 1; "
        "APP=$(ls -d \"$MNT\"/*.app | head -1); "
        "rm -rf \"%3.old\"; mv \"%3\" \"%3.old\" && ditto \"$APP\" \"%3\" && rm -rf \"%3.old\" || mv \"%3.old\" \"%3\"; "
        "hdiutil detach \"$MNT\" -quiet; rm -f \"%2\"; "
        "open \"%3\"")
        .arg(pid).arg(path).arg(bundlePath);
    if (!QProcess::startDetached("/bin/sh", {"-c", script})) {
        error = QString::fromUtf8("无法启动更新脚本");
        return false;
    }
    return true;
#else
    // AppImage: swap the file in place and run the new one
    QString appImage = qEnvironmentVariable("APPIMAGE");
    if (appImage.isEmpty()) {
        error = QString::fromUtf8("当前不是 AppImage 版本，请手动更新");
        return false;
    }
    QString script = QString(
        "while kill -0 %1 2>/dev/null; do sleep 0.3; done; "
        "chmod +x \"%2\" && mv -f \"%2\" \"%3\"; "
        "nohup \"%3\" >/dev/null 2>&1 &")
        .arg(pid).arg(path).arg(appImage);
    if (!QProcess::startDetached("/bin/sh", {"-c", script})) {
        error = QString::fromUtf8("无法启动更新脚本");
        return false;
    }
    return true;
#endif
}
