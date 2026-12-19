#pragma once

#include <QObject>
#include <QNetworkAccessManager>
#include <QFile>
#include <QVector>
#include <QStringList>
#include <QCryptographicHash>

class QTimer;
class QNetworkReply;

// Checks this fork's GitHub releases and can download and install an update in place.
class AutoUpdateChecker : public QObject
{
    Q_OBJECT

    Q_PROPERTY(QString currentVersion READ currentVersion CONSTANT)
    Q_PROPERTY(QString latestVersion READ latestVersion NOTIFY stateChanged)
    Q_PROPERTY(QString releaseNotes READ releaseNotes NOTIFY stateChanged)
    Q_PROPERTY(bool updateAvailable READ updateAvailable NOTIFY stateChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY stateChanged)
    Q_PROPERTY(QString status READ status NOTIFY stateChanged)
    Q_PROPERTY(double progress READ progress NOTIFY progressChanged)

public:
    explicit AutoUpdateChecker(QObject *parent = nullptr);

    // Silent check (at startup)
    Q_INVOKABLE void start();
    // Check triggered by the user: always reports a result through status
    Q_INVOKABLE void checkNow();
    // Download the release for this platform, install it and restart
    Q_INVOKABLE void installUpdate();

    QString currentVersion() const { return VERSION_STR; }
    QString latestVersion() const { return m_LatestVersion; }
    QString releaseNotes() const { return m_ReleaseNotes; }
    bool updateAvailable() const { return m_UpdateAvailable; }
    bool busy() const { return m_Busy; }
    QString status() const { return m_Status; }
    double progress() const { return m_Progress; }

signals:
    void onUpdateAvailable(QString newVersion, QString url);
    void stateChanged();
    void progressChanged();

private:
    void requestReleaseInfo(bool interactive);
    void handleReleaseInfo(QNetworkReply* reply, bool interactive);
    void startDownload();
    void handleDownloadFinished(QNetworkReply* reply);
    void checkDownloadSpeed();
    bool launchInstaller(const QString& path, QString& error);
    void setStatus(const QString& status, bool busy);

    static QVector<int> parseVersion(QString version);
    static int compareVersion(const QVector<int>& version1, const QVector<int>& version2);
    static bool assetMatchesPlatform(const QString& name);

    QNetworkAccessManager* m_Nam;
    QString m_LatestVersion;
    QString m_ReleaseNotes;
    QString m_ReleaseUrl;
    QString m_AssetUrl;
    QString m_AssetName;
    QString m_AssetSha256;
    QStringList m_Sources;       // download URLs, tried in order
    int m_SourceIndex;
    QNetworkReply* m_DownloadReply;
    QTimer* m_StallTimer;
    qint64 m_BytesAtLastCheck;
    QCryptographicHash m_Hash;
    bool m_UpdateAvailable;
    bool m_Busy;
    QString m_Status;
    double m_Progress;
    QFile* m_DownloadFile;
};
