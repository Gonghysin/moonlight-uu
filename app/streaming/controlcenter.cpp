#include "controlcenter.h"
#include "session.h"
#include "input/input.h"
#include "backend/nvcomputer.h"

#include <Limelight.h>

#include <QImage>
#include <QPainter>
#include <QPainterPath>
#include <QFont>
#include <QGuiApplication>
#include <QFontMetricsF>
#include <QProcess>
#include <QFile>
#include <QFileInfo>
#include <QDir>
#include <QHostAddress>
#include <QReadLocker>
#include <QStandardPaths>
#include <QSettings>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonArray>
#include <QTcpSocket>

#include <atomic>

#include <cmath>
#include <cstring>
#include <thread>

// Geometry, in window points
static const float kMargin = 14;
static const float kBall = 44;
static const float kGap = 8;
static const float kItemH = 34;
static const float kSepH = 9;
static const float kPad = 6;
static const float kRadius = 12;

#ifdef Q_OS_DARWIN
static const float kPanelW = 264;
#else
static const float kPanelW = 330;
#endif

static const QColor kBlue(0x2F, 0x6B, 0xFF);
static const QColor kRed(0xFF, 0x3B, 0x30);
static const QColor kText(0x1D, 0x1D, 0x1F);
static const QColor kSubText(0x8E, 0x8E, 0x93);

Uint32 ControlCenter::s_EventType = 0;

// Codes of our private SDL event
enum {
    EventPickCancelled = 1,
    EventTransferStarted,
    EventTransferFinished,
    EventToastExpired,
    EventPrivacy,
};

// Values carried by EventPrivacy
enum {
    PrivacyUnlocked = 0,
    PrivacyLocked,
    PrivacyLocalUnlock,
    PrivacyUnavailable,
};

// Port of the host's privacy-screen helper (tools/uu-privacy)
static const quint16 kPrivacyPort = 47900;

// Shared between the stream thread and the privacy worker thread
struct PrivacyLink
{
    std::atomic<int> desired{0};   // 1 = host should be locked
    std::atomic<bool> stop{false};
    QString host;
    Uint32 eventType = 0;
};

static void pushControlCenterEvent(Uint32 type, int code, void* data)
{
    SDL_Event event;
    SDL_zero(event);
    event.type = type;
    event.user.code = code;
    event.user.data1 = data;
    SDL_PushEvent(&event);
}

// Ask the user for files with the platform's own file dialog. Runs on a worker thread.
static QStringList pickFiles()
{
    const QString title = QString::fromUtf8("选择要发送到远程电脑的文件");
    QProcess process;
#if defined(Q_OS_DARWIN)
    process.start("osascript", {
        "-e", QString("set fs to choose file with prompt \"%1\" with multiple selections allowed").arg(title),
        "-e", "set out to \"\"",
        "-e", "repeat with f in fs",
        "-e", "set out to out & POSIX path of f & linefeed",
        "-e", "end repeat",
        "-e", "return out"
    });
#elif defined(Q_OS_WIN32)
    process.start("powershell.exe", {
        "-NoProfile", "-STA", "-Command",
        QString("[Console]::OutputEncoding = [Text.Encoding]::UTF8; "
                "Add-Type -AssemblyName System.Windows.Forms; "
                "$d = New-Object System.Windows.Forms.OpenFileDialog; "
                "$d.Multiselect = $true; $d.Title = '%1'; "
                "if ($d.ShowDialog() -eq 'OK') { $d.FileNames -join \"`n\" }").arg(title)
    });
#else
    process.start("zenity", {"--file-selection", "--multiple", "--separator=\n", "--title=" + title});
    if (!process.waitForStarted(5000)) {
        process.start("kdialog", {"--getopenfilename", "--multiple", "--separate-output", QDir::homePath()});
    }
#endif
    if (!process.waitForStarted(5000)) {
        return {};
    }
    process.waitForFinished(-1);

    QStringList files;
    for (const QString& line : QString::fromUtf8(process.readAllStandardOutput()).split('\n')) {
        QString path = line.trimmed();
        if (!path.isEmpty() && QFileInfo(path).exists()) {
            files.append(path);
        }
    }
    return files;
}

// Keeps the host's lock state in line with link->desired over a small TCP
// line protocol. Runs on its own thread with blocking sockets, because the
// stream's event loop does not run Qt's.
static void privacyWorker(std::shared_ptr<PrivacyLink> link)
{
    QTcpSocket socket;
    QByteArray buffer;
    int confirmed = -1;     // host state last reported: -1 unknown, 0, 1
    int sent = -1;          // what we sent on the current connection
    bool gaveUpUnlock = false;
    bool reported = false;
    Uint32 lastPing = 0;

    auto sleepFor = [&](int ms) {
        for (int i = 0; i < ms / 100 && !link->stop.load(); i++) {
            SDL_Delay(100);
        }
    };

    for (;;) {
        int want = link->desired.load();
        bool stopping = link->stop.load();

        if (want == 0 && (confirmed == 0 || gaveUpUnlock)) {
            // Nothing to keep: drop the connection and idle
            if (socket.state() != QAbstractSocket::UnconnectedState) {
                socket.abort();
                sent = -1;
            }
            if (stopping) {
                break;
            }
            SDL_Delay(100);
            continue;
        }
        if (stopping && confirmed != 1) {
            break;
        }
        if (want == 1) {
            gaveUpUnlock = false;
        }

        if (socket.state() != QAbstractSocket::ConnectedState) {
            socket.abort();
            buffer.clear();
            sent = -1;
            socket.connectToHost(link->host, kPrivacyPort);
            if (!socket.waitForConnected(2500)) {
                socket.abort();
                if (want == 0 || stopping) {
                    gaveUpUnlock = true;   // host has no helper or is gone
                    continue;
                }
                if (!reported) {
                    reported = true;
                    pushControlCenterEvent(link->eventType, EventPrivacy, (void*)(intptr_t)PrivacyUnavailable);
                }
                sleepFor(3000);
                continue;
            }
            socket.setSocketOption(QAbstractSocket::LowDelayOption, 1);
            reported = false;
        }

        if (sent != want) {
            socket.write(want ? "LOCK\n" : "UNLOCK\n");
            socket.flush();
            sent = want;
            lastPing = SDL_GetTicks();
        }
        else if (want == 1 && SDL_GetTicks() - lastPing > 5000) {
            socket.write("PING\n");
            socket.flush();
            lastPing = SDL_GetTicks();
        }

        if (socket.waitForReadyRead(stopping ? 1500 : 200)) {
            buffer += socket.readAll();
            int newline;
            while ((newline = buffer.indexOf('\n')) >= 0) {
                QByteArray line = buffer.left(newline).trimmed();
                buffer.remove(0, newline + 1);
                int state = -1;
                if (line == "STATE LOCKED") {
                    state = 1;
                }
                else if (line == "STATE UNLOCKED") {
                    state = 0;
                }
                else if (line == "EVENT LOCAL_UNLOCK") {
                    pushControlCenterEvent(link->eventType, EventPrivacy, (void*)(intptr_t)PrivacyLocalUnlock);
                }
                if (state >= 0 && state != confirmed) {
                    confirmed = state;
                    pushControlCenterEvent(link->eventType, EventPrivacy,
                                           (void*)(intptr_t)(state ? PrivacyLocked : PrivacyUnlocked));
                }
            }
        }
        else if (stopping) {
            break;      // the host did not answer the final UNLOCK in time
        }
    }
    socket.abort();
}

ControlCenter::ControlCenter(Session* session, SDL_Window* window)
    : m_Session(session),
      m_Window(window),
      m_BallVisible(true),
      m_MenuOpen(false),
      m_Hover(HitNone),
      m_Pressed(HitNone),
      m_SwallowButtonUp(false),
      m_PointerInside(false),
      m_SavedCursorState(SDL_DISABLE),
      m_CursorForced(false),
      m_UncapturedForMenu(false),
      m_Transferring(false),
      m_ToastSerial(0),
      m_PrivacyWanted(false),
      m_PrivacyLocked(false),
      m_PrivacyReportedUnavailable(false),
      m_WindowW(0),
      m_WindowH(0),
      m_Scale(1)
{
    if (s_EventType == 0) {
        // SDL_USEREVENT itself is used by Session, so take a type after it
        s_EventType = SDL_RegisterEvents(1);
        if (s_EventType == SDL_USEREVENT) {
            s_EventType = SDL_RegisterEvents(1);
        }
    }

    // Files dropped on the stream window are sent to the host
    SDL_EventState(SDL_DROPFILE, SDL_ENABLE);
#if SDL_VERSION_ATLEAST(2, 0, 5)
    SDL_EventState(SDL_DROPBEGIN, SDL_ENABLE);
    SDL_EventState(SDL_DROPCOMPLETE, SDL_ENABLE);
#endif

    // Restore the remembered privacy-screen choice for this host. The worker
    // also runs when it is off, to clear a lock left over from a dropped session.
    m_PrivacyWanted = QSettings().value(privacySettingKey(), false).toBool();
    startPrivacyLink();

    buildItems();
    layout();
}

QString ControlCenter::privacySettingKey() const
{
    QReadLocker lock(&m_Session->m_Computer->lock);
    return QStringLiteral("privacyLock/") + m_Session->m_Computer->uuid;
}

void ControlCenter::startPrivacyLink()
{
    if (m_PrivacyLink) {
        return;
    }
    m_PrivacyLink = std::make_shared<PrivacyLink>();
    m_PrivacyLink->host = transferTarget();
    m_PrivacyLink->eventType = s_EventType;
    m_PrivacyLink->desired = m_PrivacyWanted ? 1 : 0;
    m_PrivacyThread = std::thread(privacyWorker, m_PrivacyLink);
}

void ControlCenter::setPrivacyWanted(bool wanted, bool remember)
{
    m_PrivacyWanted = wanted;
    if (remember) {
        QSettings().setValue(privacySettingKey(), wanted);
    }
    m_PrivacyReportedUnavailable = false;
    m_PrivacyLink->desired = wanted ? 1 : 0;
    buildItems();
}

ControlCenter::~ControlCenter()
{
    // Leaving the stream normally lifts the host's privacy screen
    if (m_PrivacyLink) {
        m_PrivacyLink->desired = 0;
        m_PrivacyLink->stop = true;
        if (m_PrivacyThread.joinable()) {
            m_PrivacyThread.join();
        }
    }
    if (m_CursorForced) {
        SDL_ShowCursor(m_SavedCursorState);
    }
    m_Session->getOverlayManager().setCustomOverlaySurface(Overlay::OverlayControlCenter, nullptr);
}

QString ControlCenter::shortcutText(char key) const
{
#ifdef Q_OS_DARWIN
    return QString::fromUtf8("\u2303\u2325\u21E7") + QChar(key);
#else
    return QStringLiteral("Ctrl+Alt+Shift+") + QChar(key);
#endif
}

void ControlCenter::buildItems()
{
    SdlInputHandler* input = m_Session->m_InputHandler;
    bool fullScreen = m_Session->m_IsFullScreen;
    bool stats = m_Session->getOverlayManager().isOverlayEnabled(Overlay::OverlayDebug);
    bool muted = m_Session->m_AudioMuted;
    bool absMouse = input != nullptr && input->m_AbsoluteMouseMode;

    m_Items.clear();
    m_Items.append({ActionFullScreen, fullScreen ? QString::fromUtf8("退出全屏") : QString::fromUtf8("进入全屏"), shortcutText('X'), false, false, false, false, {}});
    m_Items.append({ActionMinimize, QString::fromUtf8("最小化窗口"), shortcutText('D'), false, false, false, false, {}});
    m_Items.append({ActionStats, QString::fromUtf8("显示网络状态"), shortcutText('S'), true, stats, false, true, {}});
    m_Items.append({ActionMute, QString::fromUtf8("本机静音"), QString(), true, muted, false, false, {}});
    m_Items.append({ActionMouseMode, QString::fromUtf8("远程桌面鼠标模式"), shortcutText('M'), true, absMouse, false, false, {}});
    m_Items.append({ActionPrivacy, QString::fromUtf8("被控机黑屏锁定"), QString::fromUtf8("本机密码可解"), true, m_PrivacyWanted, false, false, {}});
    m_Items.append({ActionSendFiles, m_Transferring ? QString::fromUtf8("正在发送文件…") : QString::fromUtf8("发送文件到远程…"), QString::fromUtf8("可拖入窗口"), false, false, false, true, {}});
    m_Items.append({ActionCtrlAltDel, QString::fromUtf8("发送 Ctrl+Alt+Del"), QString(), false, false, false, false, {}});
    m_Items.append({ActionWinKey, QString::fromUtf8("发送 Win 键"), QString(), false, false, false, false, {}});
    m_Items.append({ActionPaste, QString::fromUtf8("粘贴剪贴板文字"), shortcutText('V'), false, false, false, false, {}});
    m_Items.append({ActionHideBall, m_BallVisible ? QString::fromUtf8("隐藏悬浮球") : QString::fromUtf8("显示悬浮球"), shortcutText('G'), false, false, false, true, {}});
    m_Items.append({ActionQuit, QString::fromUtf8("退出远控"), shortcutText('Q'), false, false, true, true, {}});
}

void ControlCenter::layout()
{
    int w = 0, h = 0, pw = 0, ph = 0;
    SDL_GetWindowSize(m_Window, &w, &h);
#if SDL_VERSION_ATLEAST(2, 26, 0)
    SDL_GetWindowSizeInPixels(m_Window, &pw, &ph);
#else
    pw = w;
    ph = h;
#endif
    m_WindowW = w;
    m_WindowH = h;
    m_Scale = (w > 0 && pw > 0) ? (float)pw / (float)w : 1.0f;

    m_BallRect = QRectF(m_WindowW - kMargin - kBall, kMargin, kBall, kBall);

    float y = m_BallRect.bottom() + kGap + kPad;
    float panelLeft = m_WindowW - kMargin - kPanelW;
    for (Item& item : m_Items) {
        if (item.separatorBefore) {
            y += kSepH;
        }
        item.rect = QRectF(panelLeft, y, kPanelW, kItemH);
        y += kItemH;
    }
    m_PanelRect = QRectF(panelLeft, m_BallRect.bottom() + kGap, kPanelW, y + kPad - (m_BallRect.bottom() + kGap));

    m_ToastRect = QRectF();
    if (!m_Toast.isEmpty()) {
        QFont font = QGuiApplication::font();
        font.setPixelSize(13);
        float width = QFontMetricsF(font).horizontalAdvance(m_Toast) + 32;
        float right = (m_BallVisible || m_MenuOpen) ? m_BallRect.left() - 10 : m_WindowW - kMargin;
        m_ToastRect = QRectF(right - width, m_BallRect.center().y() - 16, width, 32);
    }

    QRectF content = m_MenuOpen ? m_BallRect.united(m_PanelRect) : m_BallRect;
    if (!m_ToastRect.isNull()) {
        content = content.united(m_ToastRect);
    }
    m_Bounds = QRectF(content.left() - kMargin, 0, m_WindowW - (content.left() - kMargin), content.bottom() + kMargin);
}

int ControlCenter::hitTest(float x, float y) const
{
    QPointF p(x, y);
    if (!m_Bounds.contains(p)) {
        return HitNone;
    }

    if (m_BallVisible || m_MenuOpen) {
        QPointF d = p - m_BallRect.center();
        if (d.x() * d.x() + d.y() * d.y() <= (kBall / 2) * (kBall / 2)) {
            return HitBall;
        }
    }

    if (m_MenuOpen && m_PanelRect.contains(p)) {
        for (int i = 0; i < m_Items.size(); i++) {
            if (m_Items[i].rect.contains(p)) {
                return i;
            }
        }
        return HitPanel;
    }

    return HitNone;
}

void ControlCenter::render()
{
    Overlay::OverlayManager& overlays = m_Session->getOverlayManager();

    if ((!m_BallVisible && !m_MenuOpen && m_Toast.isEmpty()) || m_WindowW <= 0) {
        overlays.setCustomOverlaySurface(Overlay::OverlayControlCenter, nullptr);
        requestRedraw();
        return;
    }

    int pw = (int)std::ceil(m_Bounds.width() * m_Scale);
    int ph = (int)std::ceil(m_Bounds.height() * m_Scale);
    if (pw <= 0 || ph <= 0) {
        return;
    }

    QImage image(pw, ph, QImage::Format_ARGB32_Premultiplied);
    image.fill(Qt::transparent);

    {
        QPainter p(&image);
        p.setRenderHint(QPainter::Antialiasing);
        p.setRenderHint(QPainter::TextAntialiasing);
        p.scale(m_Scale, m_Scale);
        p.translate(-m_Bounds.left(), -m_Bounds.top());
        p.setPen(Qt::NoPen);

        // Floating ball
        if (m_BallVisible || m_MenuOpen) {
            QColor fill = m_MenuOpen ? kBlue
                        : (m_Hover == HitBall ? QColor(29, 29, 31, 235) : QColor(29, 29, 31, 165));
            p.setBrush(QColor(0, 0, 0, 40));
            p.drawEllipse(m_BallRect.translated(0, 1.5).adjusted(-1, -1, 1, 1));
            p.setBrush(fill);
            p.drawEllipse(m_BallRect);
            p.setPen(QPen(QColor(255, 255, 255, 70), 1));
            p.setBrush(Qt::NoBrush);
            p.drawEllipse(m_BallRect.adjusted(0.5, 0.5, -0.5, -0.5));
            p.setPen(Qt::NoPen);

            // Four small rounded squares, like a control-center glyph
            const float s = 7, gap = 3;
            QPointF c = m_BallRect.center();
            p.setBrush(QColor(255, 255, 255, 240));
            for (int row = 0; row < 2; row++) {
                for (int col = 0; col < 2; col++) {
                    QRectF r(c.x() - s - gap / 2 + col * (s + gap),
                             c.y() - s - gap / 2 + row * (s + gap), s, s);
                    if (row == 1 && col == 1) {
                        p.drawEllipse(r);
                    }
                    else {
                        p.drawRoundedRect(r, 2, 2);
                    }
                }
            }
        }

        // Status toast next to the ball
        if (!m_ToastRect.isNull()) {
            p.setBrush(QColor(29, 29, 31, 225));
            p.drawRoundedRect(m_ToastRect, 16, 16);
            QFont toastFont = QGuiApplication::font();
            toastFont.setPixelSize(13);
            p.setFont(toastFont);
            p.setPen(Qt::white);
            p.drawText(m_ToastRect, Qt::AlignCenter, m_Toast);
            p.setPen(Qt::NoPen);
        }

        // Menu panel
        if (m_MenuOpen) {
            for (int i = 1; i <= 5; i++) {
                p.setBrush(QColor(0, 0, 0, 9));
                p.drawRoundedRect(m_PanelRect.adjusted(-i, -i + 2, i, i + 2), kRadius + i, kRadius + i);
            }
            p.setBrush(QColor(255, 255, 255, 250));
            p.setPen(QPen(QColor(0, 0, 0, 28), 1));
            p.drawRoundedRect(m_PanelRect, kRadius, kRadius);
            p.setPen(Qt::NoPen);

            QFont itemFont = QGuiApplication::font();
            itemFont.setPixelSize(14);
            QFont hintFont = QGuiApplication::font();
            hintFont.setPixelSize(12);

            for (int i = 0; i < m_Items.size(); i++) {
                const Item& item = m_Items[i];
                bool hovered = (m_Hover == i);

                if (item.separatorBefore) {
                    float sy = item.rect.top() - kSepH / 2;
                    p.setPen(QPen(QColor(0xE5, 0xE5, 0xEA), 1));
                    p.drawLine(QPointF(m_PanelRect.left() + 12, sy), QPointF(m_PanelRect.right() - 12, sy));
                    p.setPen(Qt::NoPen);
                }

                if (hovered) {
                    p.setBrush(item.danger ? kRed : kBlue);
                    p.drawRoundedRect(item.rect.adjusted(6, 1, -6, -1), 7, 7);
                }

                QColor textColor = hovered ? QColor(Qt::white) : (item.danger ? kRed : kText);
                QColor hintColor = hovered ? QColor(255, 255, 255, 210) : kSubText;

                if (item.checkable && item.checked) {
                    p.setPen(textColor);
                    p.setFont(itemFont);
                    p.drawText(QRectF(item.rect.left() + 12, item.rect.top(), 18, item.rect.height()),
                               Qt::AlignVCenter | Qt::AlignLeft, QString::fromUtf8("\u2713"));
                }

                p.setPen(textColor);
                p.setFont(itemFont);
                p.drawText(QRectF(item.rect.left() + 32, item.rect.top(), item.rect.width() - 44, item.rect.height()),
                           Qt::AlignVCenter | Qt::AlignLeft, item.text);

                if (!item.shortcut.isEmpty()) {
                    p.setPen(hintColor);
                    p.setFont(hintFont);
                    p.drawText(QRectF(item.rect.left() + 32, item.rect.top(), item.rect.width() - 46, item.rect.height()),
                               Qt::AlignVCenter | Qt::AlignRight, item.shortcut);
                }
                p.setPen(Qt::NoPen);
            }
        }
    }

    // Renderers expect straight-alpha ARGB8888, which matches QImage::Format_ARGB32
    QImage straight = image.convertToFormat(QImage::Format_ARGB32);
    SDL_Surface* surface = SDL_CreateRGBSurfaceWithFormat(0, pw, ph, 32, SDL_PIXELFORMAT_ARGB8888);
    if (surface == nullptr) {
        return;
    }
    for (int row = 0; row < ph; row++) {
        memcpy((Uint8*)surface->pixels + row * surface->pitch, straight.constScanLine(row), pw * 4);
    }

    overlays.setCustomOverlaySurface(Overlay::OverlayControlCenter, surface);
    requestRedraw();
}

// Overlays are only composited when a video frame is drawn. A static remote
// desktop produces no frames, so ask the host for one (rate limited).
void ControlCenter::requestRedraw()
{
    static Uint32 lastRequest = 0;
    Uint32 now = SDL_GetTicks();
    if (lastRequest == 0 || SDL_TICKS_PASSED(now, lastRequest + 150)) {
        lastRequest = now;
        LiRequestIdrFrame();
    }
}

void ControlCenter::refresh()
{
    buildItems();
    layout();
    render();
}

void ControlCenter::updateCursor()
{
    bool want = m_PointerInside || m_MenuOpen;
    if (want && !m_CursorForced) {
        m_SavedCursorState = SDL_ShowCursor(SDL_QUERY);
        SDL_ShowCursor(SDL_ENABLE);
        m_CursorForced = true;
    }
    else if (!want && m_CursorForced) {
        SDL_ShowCursor(m_SavedCursorState);
        m_CursorForced = false;
    }
}

void ControlCenter::setPointerInside(bool inside)
{
    if (inside != m_PointerInside) {
        m_PointerInside = inside;
        updateCursor();
    }
}

void ControlCenter::setMenuOpen(bool open)
{
    if (open == m_MenuOpen) {
        return;
    }

    SdlInputHandler* input = m_Session->m_InputHandler;

    if (open && SDL_GetRelativeMouseMode() && input != nullptr) {
        // A captured (relative) mouse can't point at the menu; release it while the menu is open
        input->setCaptureActive(false);
        m_UncapturedForMenu = true;
    }

    m_MenuOpen = open;
    m_Hover = HitNone;
    m_Pressed = HitNone;

    if (!open && m_UncapturedForMenu) {
        m_UncapturedForMenu = false;
        if (input != nullptr) {
            input->setCaptureActive(true);
        }
    }

    refresh();
    updateCursor();
}

void ControlCenter::toggleMenu()
{
    setMenuOpen(!m_MenuOpen);
}

void ControlCenter::sendKeyCombo(const short* keys, int count, char)
{
    auto modifierFor = [](short vk) -> char {
        switch (vk) {
        case 0xA2: return MODIFIER_CTRL;
        case 0xA4: return MODIFIER_ALT;
        case 0x5B: return MODIFIER_META;
        default: return 0;
        }
    };

    char mods = 0;
    for (int i = 0; i < count; i++) {
        mods |= modifierFor(keys[i]);
        LiSendKeyboardEvent2(0x8000 | keys[i], KEY_ACTION_DOWN, mods, 0);
    }
    for (int i = count - 1; i >= 0; i--) {
        mods &= ~modifierFor(keys[i]);
        LiSendKeyboardEvent2(0x8000 | keys[i], KEY_ACTION_UP, mods, 0);
    }
}

void ControlCenter::activate(int index)
{
    if (index < 0 || index >= m_Items.size()) {
        return;
    }

    SdlInputHandler* input = m_Session->m_InputHandler;

    switch (m_Items[index].action) {
    case ActionFullScreen:
        setMenuOpen(false);
        m_Session->toggleFullscreen();
        if (input != nullptr) {
            input->raiseAllKeys();
        }
        break;

    case ActionMinimize:
        setMenuOpen(false);
        SDL_MinimizeWindow(m_Window);
        break;

    case ActionStats:
        m_Session->getOverlayManager().setOverlayState(Overlay::OverlayDebug,
                                                       !m_Session->getOverlayManager().isOverlayEnabled(Overlay::OverlayDebug));
        refresh();
        break;

    case ActionMute:
        m_Session->m_AudioMuted = !m_Session->m_AudioMuted;
        refresh();
        break;

    case ActionMouseMode:
        setMenuOpen(false);
        if (input != nullptr) {
            input->performSpecialKeyCombo(SdlInputHandler::KeyComboToggleMouseMode);
            if (input->m_AbsoluteMouseMode) {
                showToast(QString::fromUtf8("已切回远程桌面鼠标模式，鼠标可自由移出窗口"), 4000);
            }
            else {
                // Relative mode locks the pointer in the window: say how to get it back
                showToast(QString::fromUtf8("鼠标已锁定在远控窗口内，按 %1 释放，或切换到其他窗口")
                              .arg(shortcutText('Z')), 8000);
            }
        }
        break;

    case ActionPrivacy:
        setPrivacyWanted(!m_PrivacyWanted, true);
        showToast(m_PrivacyWanted ? QString::fromUtf8("正在让被控机黑屏…")
                                  : QString::fromUtf8("正在解除被控机黑屏…"), 4000);
        break;

    case ActionSendFiles:
        setMenuOpen(false);
        pickAndSendFiles();
        break;

    case ActionCtrlAltDel: {
        setMenuOpen(false);
        const short keys[] = { 0xA2, 0xA4, 0x2E };  // LCtrl, LAlt, Delete
        sendKeyCombo(keys, 3, 0);
        break;
    }

    case ActionWinKey: {
        setMenuOpen(false);
        const short keys[] = { 0x5B };  // Left Windows key
        sendKeyCombo(keys, 1, 0);
        break;
    }

    case ActionPaste:
        setMenuOpen(false);
        if (input != nullptr) {
            input->performSpecialKeyCombo(SdlInputHandler::KeyComboPasteText);
        }
        break;

    case ActionHideBall:
        m_BallVisible = !m_BallVisible;
        setMenuOpen(false);
        refresh();
        break;

    case ActionQuit: {
        setMenuOpen(false);
        SDL_Event quit;
        quit.type = SDL_QUIT;
        quit.quit.timestamp = SDL_GetTicks();
        SDL_PushEvent(&quit);
        break;
    }
    }
}

bool ControlCenter::handleEvent(const SDL_Event* event)
{
    if (s_EventType != 0 && event->type == s_EventType) {
        handleUserEvent(event->user);
        return true;
    }

    // A captured relative mouse has no meaningful position, so only the
    // keyboard shortcut can open the menu in that mode.
    bool pointerUsable = m_MenuOpen || (m_BallVisible && !SDL_GetRelativeMouseMode());

    switch (event->type) {
    case SDL_MOUSEMOTION: {
        if (!pointerUsable) {
            setPointerInside(false);
            return false;
        }
        int hit = hitTest(event->motion.x, event->motion.y);
        setPointerInside(hit != HitNone);
        int hover = (hit >= 0 || hit == HitBall) ? hit : (int)HitNone;
        if (hover != m_Hover) {
            m_Hover = hover;
            render();
        }
        return m_MenuOpen || hit != HitNone;
    }

    case SDL_MOUSEBUTTONDOWN: {
        if (!pointerUsable) {
            return false;
        }
        int hit = hitTest(event->button.x, event->button.y);
        if (hit != HitNone) {
            m_Pressed = hit;
            return true;
        }
        if (m_MenuOpen) {
            // Clicking outside closes the menu without clicking the remote desktop
            setMenuOpen(false);
            m_SwallowButtonUp = true;
            return true;
        }
        return false;
    }

    case SDL_MOUSEBUTTONUP: {
        if (m_SwallowButtonUp) {
            m_SwallowButtonUp = false;
            return true;
        }
        if (m_Pressed == HitNone) {
            return false;
        }
        int pressed = m_Pressed;
        m_Pressed = HitNone;
        int hit = hitTest(event->button.x, event->button.y);
        if (event->button.button == SDL_BUTTON_LEFT && hit == pressed) {
            if (hit == HitBall) {
                setMenuOpen(!m_MenuOpen);
            }
            else if (hit >= 0) {
                activate(hit);
            }
        }
        return true;
    }

    case SDL_MOUSEWHEEL:
        return m_MenuOpen || m_PointerInside;

    case SDL_KEYDOWN:
        if (m_MenuOpen && event->key.keysym.sym == SDLK_ESCAPE) {
            setMenuOpen(false);
            return true;
        }
        return false;

#if SDL_VERSION_ATLEAST(2, 0, 5)
    case SDL_DROPBEGIN:
        m_DroppedFiles.clear();
        return true;

    case SDL_DROPCOMPLETE:
        if (!m_DroppedFiles.isEmpty()) {
            sendFiles(m_DroppedFiles);
            m_DroppedFiles.clear();
        }
        return true;

    case SDL_DROPTEXT:
        SDL_free(event->drop.file);
        return true;
#endif

    case SDL_DROPFILE:
        if (event->drop.file != nullptr) {
            m_DroppedFiles.append(QString::fromUtf8(event->drop.file));
            SDL_free(event->drop.file);
        }
#if !SDL_VERSION_ATLEAST(2, 0, 5)
        sendFiles(m_DroppedFiles);
        m_DroppedFiles.clear();
#endif
        return true;

    case SDL_WINDOWEVENT:
        if (event->window.event == SDL_WINDOWEVENT_SIZE_CHANGED) {
            refresh();
        }
        else if (event->window.event == SDL_WINDOWEVENT_LEAVE) {
            setPointerInside(false);
            if (m_Hover != HitNone) {
                m_Hover = HitNone;
                render();
            }
        }
        return false;

    default:
        return false;
    }
}

QString ControlCenter::tailscaleCommand()
{
    QString inPath = QStandardPaths::findExecutable("tailscale");
    if (!inPath.isEmpty()) {
        return inPath;
    }

    const char* candidates[] = {
#if defined(Q_OS_DARWIN)
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
#elif defined(Q_OS_WIN32)
        "C:\\Program Files\\Tailscale\\tailscale.exe",
#else
        "/usr/bin/tailscale",
        "/usr/local/bin/tailscale",
#endif
    };
    for (const char* candidate : candidates) {
        if (QFile::exists(candidate)) {
            return candidate;
        }
    }
    return QString();
}

// Taildrop needs the host's tailnet address (100.64.0.0/10) or its machine name
QString ControlCenter::transferTarget() const
{
    NvComputer* computer = m_Session->m_Computer;
    QReadLocker lock(&computer->lock);

    const QPair<QHostAddress, int> tailnet = QHostAddress::parseSubnet("100.64.0.0/10");
    for (const NvAddress& address : { computer->manualAddress, computer->activeAddress,
                                      computer->localAddress, computer->remoteAddress }) {
        QHostAddress host(address.address());
        if (!host.isNull() && host.isInSubnet(tailnet)) {
            return host.toString();
        }
    }
    QString name = computer->name;
    lock.unlock();

    // Added by a LAN address: ask Tailscale for the peer with the same host
    // name. The bare name is a last resort; a local DNS proxy may map it to a
    // fake address.
    QString tailscale = tailscaleCommand();
    if (!tailscale.isEmpty()) {
        QProcess process;
        process.start(tailscale, { "status", "--json" });
        if (process.waitForFinished(3000) && process.exitCode() == 0) {
            QJsonObject status = QJsonDocument::fromJson(process.readAllStandardOutput()).object();
            QJsonObject peers = status.value("Peer").toObject();
            for (auto it = peers.begin(); it != peers.end(); ++it) {
                QJsonObject peer = it.value().toObject();
                QString dnsLabel = peer.value("DNSName").toString().section('.', 0, 0);
                if (peer.value("HostName").toString().compare(name, Qt::CaseInsensitive) == 0 ||
                        dnsLabel.compare(name, Qt::CaseInsensitive) == 0) {
                    for (const QJsonValue& ip : peer.value("TailscaleIPs").toArray()) {
                        QHostAddress host(ip.toString());
                        if (host.protocol() == QAbstractSocket::IPv4Protocol) {
                            return host.toString();
                        }
                    }
                }
            }
        }
    }
    return name.toLower();
}

void ControlCenter::sendFiles(const QStringList& files)
{
    if (files.isEmpty()) {
        return;
    }
    if (m_Transferring) {
        showToast(QString::fromUtf8("上一次的文件还在发送中，请稍候"), 3000);
        return;
    }

    QString tailscale = tailscaleCommand();
    if (tailscale.isEmpty()) {
        showToast(QString::fromUtf8("没有找到 Tailscale，无法传输文件"), 5000);
        return;
    }

    QString target = transferTarget();
    QString hostName = m_Session->m_Computer->name;
    Uint32 eventType = s_EventType;

    m_Transferring = true;
    showToast(QString::fromUtf8("正在发送 %1 个文件到 %2…").arg(files.size()).arg(hostName), 0);

    std::thread([=]() {
        QProcess process;
        QStringList args = { "file", "cp" };
        args.append(files);
        args.append(target + ":");
        process.start(tailscale, args);

        QString* result;
        if (!process.waitForStarted(10000)) {
            result = new QString(QString::fromUtf8("无法启动 Tailscale"));
        }
        else {
            process.waitForFinished(-1);
            if (process.exitStatus() == QProcess::NormalExit && process.exitCode() == 0) {
                result = new QString(QString::fromUtf8("已发送 %1 个文件到 %2 的“下载”文件夹").arg(files.size()).arg(hostName));
            }
            else {
                QString error = QString::fromUtf8(process.readAllStandardError()).trimmed();
                error = error.section('\n', 0, 0).left(60);
                result = new QString(QString::fromUtf8("发送失败：%1").arg(error.isEmpty() ? QString::number(process.exitCode()) : error));
            }
        }
        pushControlCenterEvent(eventType, EventTransferFinished, result);
    }).detach();
}

void ControlCenter::pickAndSendFiles()
{
    if (m_Transferring) {
        showToast(QString::fromUtf8("上一次的文件还在发送中，请稍候"), 3000);
        return;
    }

    Uint32 eventType = s_EventType;
    m_Transferring = true;
    showToast(QString::fromUtf8("请在弹出的窗口中选择文件"), 0);

    // The file dialog blocks, so run it off the stream's event loop
    std::thread([eventType]() {
        QStringList files = pickFiles();
        if (files.isEmpty()) {
            pushControlCenterEvent(eventType, EventPickCancelled, nullptr);
        }
        else {
            pushControlCenterEvent(eventType, EventTransferStarted, new QStringList(files));
        }
    }).detach();
}

void ControlCenter::showToast(const QString& text, Uint32 durationMs)
{
    m_Toast = text;
    m_ToastSerial++;
    if (durationMs > 0) {
        SDL_AddTimer(durationMs, toastTimerCallback, (void*)(uintptr_t)m_ToastSerial);
    }
    refresh();
}

Uint32 ControlCenter::toastTimerCallback(Uint32, void* param)
{
    pushControlCenterEvent(s_EventType, EventToastExpired, param);
    return 0;
}

void ControlCenter::handleUserEvent(const SDL_UserEvent& user)
{
    switch (user.code) {
    case EventPickCancelled:
        m_Transferring = false;
        m_Toast.clear();
        refresh();
        break;

    case EventTransferStarted: {
        QStringList* files = (QStringList*)user.data1;
        m_Transferring = false;
        sendFiles(*files);
        delete files;
        break;
    }

    case EventTransferFinished: {
        QString* text = (QString*)user.data1;
        m_Transferring = false;
        showToast(*text, 6000);
        delete text;
        break;
    }

    case EventPrivacy:
        switch ((int)(intptr_t)user.data1) {
        case PrivacyLocked:
            m_PrivacyLocked = true;
            showToast(QString::fromUtf8("被控机已黑屏，本地键盘鼠标已锁定"), 4000);
            break;
        case PrivacyUnlocked:
            if (m_PrivacyLocked) {
                showToast(QString::fromUtf8("被控机已解除黑屏"), 3000);
            }
            m_PrivacyLocked = false;
            break;
        case PrivacyLocalUnlock:
            // Someone at the host typed the password: stop for this session,
            // but keep the remembered choice for the next one
            m_PrivacyLocked = false;
            setPrivacyWanted(false, false);
            showToast(QString::fromUtf8("被控机已在本地输入密码解锁"), 6000);
            break;
        case PrivacyUnavailable:
            if (m_PrivacyWanted && !m_PrivacyReportedUnavailable) {
                m_PrivacyReportedUnavailable = true;
                showToast(QString::fromUtf8("连不上被控机的黑屏助手，请先在被控机上安装"), 6000);
            }
            break;
        }
        refresh();
        break;

    case EventToastExpired:
        if ((uintptr_t)user.data1 == m_ToastSerial) {
            m_Toast.clear();
            refresh();
        }
        break;
    }
}
