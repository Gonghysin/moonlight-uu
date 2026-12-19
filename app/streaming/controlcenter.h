#pragma once

#include "SDL_compat.h"

#include <QString>
#include <QVector>
#include <QRectF>
#include <QStringList>

#include <memory>
#include <thread>

class Session;
struct PrivacyLink;

// In-stream "control center": a floating ball in the top-right corner of the
// stream window that opens a menu of session actions (full screen, mute,
// stats, send keys, quit...). It is drawn with QPainter into an overlay
// surface, so it works with every renderer that supports the control center
// overlay type, and it intercepts mouse events that land on it so they are
// not sent to the host.
class ControlCenter
{
public:
    explicit ControlCenter(Session* session, SDL_Window* window);
    ~ControlCenter();

    // Returns true if the event was consumed and must not reach the host.
    bool handleEvent(const SDL_Event* event);

    // Open or close the menu (keyboard shortcut).
    void toggleMenu();

    // Redraw, e.g. after the window or the renderer changed.
    void refresh();

    // Send local files to the remote host's Downloads folder (Tailscale Taildrop)
    void sendFiles(const QStringList& files);

private:
    enum Action {
        ActionFullScreen,
        ActionMinimize,
        ActionStats,
        ActionMute,
        ActionMouseMode,
        ActionPrivacy,
        ActionSendFiles,
        ActionCtrlAltDel,
        ActionWinKey,
        ActionPaste,
        ActionHideBall,
        ActionQuit,
    };

    struct Item {
        Action action;
        QString text;
        QString shortcut;
        bool checkable;
        bool checked;
        bool danger;
        bool separatorBefore;
        QRectF rect;   // in window points, set by layout()
    };

    enum { HitNone = -100, HitBall = -1, HitPanel = -2 };

    void setMenuOpen(bool open);
    void buildItems();
    void layout();
    void render();
    int hitTest(float x, float y) const;
    void activate(int index);
    void setPointerInside(bool inside);
    void updateCursor();
    void requestRedraw();
    void sendKeyCombo(const short* keys, int count, char modifiers);
    QString shortcutText(char key) const;
    void pickAndSendFiles();
    void showToast(const QString& text, Uint32 durationMs);
    void handleUserEvent(const SDL_UserEvent& user);
    QString transferTarget() const;
    static QString tailscaleCommand();
    static Uint32 toastTimerCallback(Uint32 interval, void* param);
    void setPrivacyWanted(bool wanted, bool remember);
    void startPrivacyLink();
    QString privacySettingKey() const;

    Session* m_Session;
    SDL_Window* m_Window;

    bool m_BallVisible;
    bool m_MenuOpen;
    int m_Hover;
    int m_Pressed;
    bool m_SwallowButtonUp;
    bool m_PointerInside;
    int m_SavedCursorState;
    bool m_CursorForced;
    bool m_UncapturedForMenu;

    QVector<Item> m_Items;

    // File transfer
    bool m_Transferring;
    QStringList m_DroppedFiles;
    QString m_Toast;
    Uint32 m_ToastSerial;
    QRectF m_ToastRect;
    static Uint32 s_EventType;

    // Host privacy screen (black screen + local input lock on the host)
    bool m_PrivacyWanted;
    bool m_PrivacyLocked;
    bool m_PrivacyReportedUnavailable;
    std::shared_ptr<PrivacyLink> m_PrivacyLink;
    std::thread m_PrivacyThread;

    // Geometry in window points
    float m_WindowW;
    float m_WindowH;
    float m_Scale;      // pixels per point
    QRectF m_Bounds;    // whole overlay
    QRectF m_BallRect;
    QRectF m_PanelRect;
};
