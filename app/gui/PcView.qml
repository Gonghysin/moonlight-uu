import QtQuick 2.9
import QtQuick.Controls 2.2
import QtQuick.Layouts 1.3
import QtQuick.Controls.Material 2.2

import ComputerModel 1.0

import ComputerManager 1.0
import StreamingPreferences 1.0
import SystemProperties 1.0
import SdlGamepadKeyNavigation 1.0
import AutoUpdateChecker 1.0

// Two-pane device page: a sidebar listing the hosts and a detail pane for
// the selected host, with a large "enter desktop" card and quick-launch apps.
FocusScope {
    id: pcView

    property ComputerModel computerModel : createModel()
    property int selectedIndex: -1
    property var appModel: null
    property int appModelFor: -1
    property bool devicesExpanded: true
    property bool manageExpanded: true

    // Bumped whenever the computer model changes, so the bindings below re-read it.
    property int rev: 0

    objectName: qsTr("Computers")
    focus: true

    Material.theme: Material.Light
    Material.accent: uuBlue

    readonly property color uuBlue: "#2F6BFF"
    readonly property color uuGreen: "#34C759"
    readonly property color uuOrange: "#FF9F0A"
    readonly property color uuGray: "#B4B4B8"
    readonly property color sidebarColor: "#F7F7F7"
    readonly property color textColor: "#1D1D1F"
    readonly property color subTextColor: "#6E6E73"
    readonly property color lineColor: "#EBEBEB"

    // ComputerModel roles (see computermodel.h)
    readonly property int roleName: 256
    readonly property int roleOnline: 257
    readonly property int rolePaired: 258
    readonly property int roleWakeable: 260
    readonly property int roleStatusUnknown: 261
    readonly property int roleServerSupported: 262
    readonly property int roleDetails: 263

    // AppModel roles (see appmodel.h)
    readonly property int appRoleName: 256
    readonly property int appRoleRunning: 257
    readonly property int appRoleAppId: 260

    function role(i, r) {
        var unused = rev
        if (i < 0 || i >= computerModel.rowCount()) {
            return undefined
        }
        return computerModel.data(computerModel.index(i, 0), r)
    }

    readonly property bool hasSel: rev >= 0 && selectedIndex >= 0 && selectedIndex < computerModel.rowCount()
    readonly property string selName: hasSel ? role(selectedIndex, roleName) : ""
    readonly property bool selOnline: hasSel && role(selectedIndex, roleOnline) === true
    readonly property bool selPaired: hasSel && role(selectedIndex, rolePaired) === true
    readonly property bool selUnknown: hasSel && role(selectedIndex, roleStatusUnknown) === true
    readonly property bool selWakeable: hasSel && role(selectedIndex, roleWakeable) === true
    readonly property bool selSupported: hasSel && role(selectedIndex, roleServerSupported) !== false
    readonly property bool selReady: selOnline && selPaired && !selUnknown

    onSelectedIndexChanged: refreshApps()
    onSelReadyChanged: refreshApps()

    Component.onCompleted: ensureSelection()

    // Note: Any initialization done here that is critical for streaming must
    // also be done in CliStartStreamSegue.qml, since this code does not run
    // for command-line initiated streams.
    StackView.onActivated: {
        ComputerManager.computerAddCompleted.connect(addComplete)
        deviceList.forceActiveFocus()
    }

    StackView.onDeactivating: {
        ComputerManager.computerAddCompleted.disconnect(addComplete)
    }

    function pairingComplete(error)
    {
        // Close the PIN dialog
        pairDialog.close()

        // Display a failed dialog if we got an error
        if (error !== undefined) {
            errorDialog.text = error
            errorDialog.helpText = ""
            errorDialog.open()
        }
    }

    function addComplete(success, detectedPortBlocking)
    {
        if (!success) {
            errorDialog.text = qsTr("Unable to connect to the specified PC.")

            if (detectedPortBlocking) {
                errorDialog.text += "\n\n" + qsTr("This PC's Internet connection is blocking Moonlight. Streaming over the Internet may not work while connected to this network.")
            }
            else {
                errorDialog.helpText = qsTr("Click the Help button for possible solutions.")
            }

            errorDialog.open()
        }
    }

    function createModel()
    {
        var model = Qt.createQmlObject('import ComputerModel 1.0; ComputerModel {}', pcView, '')
        model.initialize(ComputerManager)
        model.pairingCompleted.connect(pairingComplete)
        model.connectionTestCompleted.connect(testConnectionDialog.connectionTestComplete)
        model.dataChanged.connect(modelChanged)
        model.rowsInserted.connect(modelChanged)
        model.rowsRemoved.connect(modelChanged)
        model.modelReset.connect(modelChanged)
        return model
    }

    function modelChanged()
    {
        rev++
        ensureSelection()
    }

    // Keep a valid selection, preferring a host that is ready to stream.
    function ensureSelection()
    {
        var count = computerModel.rowCount()
        if (count === 0) {
            selectedIndex = -1
            return
        }
        if (selectedIndex >= 0 && selectedIndex < count) {
            return
        }
        for (var i = 0; i < count; i++) {
            if (role(i, roleOnline) && role(i, rolePaired)) {
                selectedIndex = i
                return
            }
        }
        selectedIndex = 0
    }

    // Load the app list of the selected host once it can stream.
    function refreshApps()
    {
        var want = selReady ? selectedIndex : -1
        if (want === appModelFor) {
            return
        }

        var old = appModel
        appModel = null
        appModelFor = want
        if (old) {
            old.destroy()
        }

        if (want >= 0) {
            var model = Qt.createQmlObject('import AppModel 1.0; AppModel {}', pcView, '')
            model.initialize(ComputerManager, want, false)
            model.computerLost.connect(function() {
                appModelFor = -2
                refreshApps()
            })
            appModel = model
        }
    }

    function appData(i, r) {
        return appModel.data(appModel.index(i, 0), r)
    }

    function launchApp(appIndex)
    {
        if (!appModel || appIndex < 0) {
            return
        }

        // If something else is already running, resume it rather than
        // asking the host to quit it.
        var runningId = appModel.getRunningAppId()
        if (runningId !== 0 && runningId !== appData(appIndex, appRoleAppId)) {
            for (var i = 0; i < appModel.rowCount(); i++) {
                if (appData(i, appRoleAppId) === runningId) {
                    appIndex = i
                    break
                }
            }
        }

        var component = Qt.createComponent("StreamSegue.qml")
        var segue = component.createObject(stackView, {
                                               "appName": appData(appIndex, appRoleName),
                                               "session": appModel.createSessionForApp(appIndex),
                                               "isResume": runningId !== 0 && runningId === appData(appIndex, appRoleAppId)
                                           })
        stackView.push(segue)
    }

    function desktopAppIndex()
    {
        if (!appModel) {
            return -1
        }
        for (var i = 0; i < appModel.rowCount(); i++) {
            if (appData(i, appRoleName) === "Desktop") {
                return i
            }
        }
        return appModel.rowCount() > 0 ? 0 : -1
    }

    function openAllApps()
    {
        var component = Qt.createComponent("AppView.qml")
        var appView = component.createObject(stackView, {"computerIndex": selectedIndex, "objectName": selName, "showHiddenGames": true})
        stackView.push(appView)
    }

    // The main action for the selected host: stream its desktop, pair, or wake it.
    function primaryAction()
    {
        if (!hasSel || selUnknown) {
            return
        }

        if (!selOnline) {
            if (selWakeable) {
                computerModel.wakeComputer(selectedIndex)
            }
            else {
                deviceMenu.popup()
            }
            return
        }

        if (!selSupported) {
            errorDialog.text = qsTr("The version of GeForce Experience on %1 is not supported by this build of Moonlight. You must update Moonlight to stream from %1.").arg(selName)
            errorDialog.helpText = ""
            errorDialog.open()
            return
        }

        if (!selPaired) {
            var pin = computerModel.generatePinString()
            computerModel.pairComputer(selectedIndex, pin)
            pairDialog.pin = pin
            pairDialog.open()
            return
        }

        var idx = desktopAppIndex()
        if (idx >= 0) {
            launchApp(idx)
        }
        else {
            openAllApps()
        }
    }

    function stateColor(online, paired, unknown) {
        return unknown ? uuGray : !online ? uuGray : !paired ? uuOrange : uuGreen
    }

    function stateText(online, paired, unknown) {
        return unknown ? qsTr("检测中") : !online ? qsTr("离线") : !paired ? qsTr("未配对") : qsTr("在线")
    }

    // Window background behind both panes
    Rectangle {
        anchors.fill: parent
        color: "#FFFFFF"
    }

    // ---------------------------------------------------------------- sidebar

    Rectangle {
        id: sidebar
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 260
        color: sidebarColor

        Rectangle {
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 1
            color: lineColor
        }

        Flickable {
            anchors.fill: parent
            anchors.topMargin: 18
            contentHeight: sideColumn.height + 24
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            Column {
                id: sideColumn
                width: parent.width

                SidebarSection {
                    iconSrc: "qrc:/res/uu/devices.svg"
                    text: qsTr("我的设备")
                    expanded: devicesExpanded
                    onClicked: devicesExpanded = !devicesExpanded
                }

                ListView {
                    id: deviceList
                    width: parent.width
                    height: devicesExpanded ? contentHeight : 0
                    visible: devicesExpanded
                    interactive: false
                    focus: true
                    model: computerModel
                    currentIndex: selectedIndex

                    Keys.onUpPressed: if (selectedIndex > 0) selectedIndex--
                    Keys.onDownPressed: if (selectedIndex < count - 1) selectedIndex++
                    Keys.onReturnPressed: primaryAction()
                    Keys.onEnterPressed: primaryAction()
                    Keys.onDeletePressed: {
                        if (hasSel) {
                            deletePcDialog.pcIndex = selectedIndex
                            deletePcDialog.pcName = selName
                            deletePcDialog.open()
                        }
                    }

                    delegate: SidebarItem {
                        width: deviceList.width
                        text: model.name
                        selected: index === selectedIndex
                        dimmed: !model.online && !model.statusUnknown
                        showDot: model.online || model.statusUnknown
                        dotColor: stateColor(model.online, model.paired, model.statusUnknown)
                        iconSource: "qrc:/res/uu/monitor_white.svg"
                        onClicked: selectedIndex = index
                        onDoubleClicked: {
                            selectedIndex = index
                            primaryAction()
                        }
                    }
                }

                Row {
                    visible: devicesExpanded && deviceList.count === 0
                    height: 48
                    leftPadding: 30
                    spacing: 10

                    BusyIndicator {
                        anchors.verticalCenter: parent.verticalCenter
                        width: 22; height: 22
                        visible: StreamingPreferences.enableMdns
                        running: visible
                    }

                    Label {
                        anchors.verticalCenter: parent.verticalCenter
                        text: StreamingPreferences.enableMdns ? qsTr("正在搜索设备…") : qsTr("暂无设备")
                        color: subTextColor
                        font.pixelSize: 14
                    }
                }

                Item { width: 1; height: 10 }

                SidebarSection {
                    iconSrc: "qrc:/res/uu/manage.svg"
                    text: qsTr("管理")
                    expanded: manageExpanded
                    onClicked: manageExpanded = !manageExpanded
                }

                SidebarItem {
                    visible: manageExpanded
                    width: parent.width
                    text: qsTr("添加设备")
                    iconSource: "qrc:/res/uu/add_device.svg"
                    onClicked: addPcDialog.open()
                }

                SidebarItem {
                    visible: manageExpanded
                    width: parent.width
                    text: qsTr("设置")
                    iconSource: "qrc:/res/uu/gear_white.svg"
                    onClicked: navigateTo("qrc:/gui/SettingsView.qml", SettingsView)
                }

                SidebarItem {
                    visible: manageExpanded
                    width: parent.width
                    text: AutoUpdateChecker.updateAvailable ? qsTr("有新版本") : qsTr("检查更新")
                    iconSource: "qrc:/res/uu/info.svg"
                    onClicked: {
                        if (!AutoUpdateChecker.updateAvailable) {
                            AutoUpdateChecker.checkNow()
                        }
                        updateDialog.open()
                    }
                }
            }
        }
    }

    // Sidebar section header: icon, title and a collapse chevron.
    component SidebarSection: ItemDelegate {
        property string iconSrc
        property bool expanded: true

        width: parent ? parent.width : 0
        height: 52
        focusPolicy: Qt.NoFocus
        background: Item {}

        contentItem: Item {
            Image {
                id: sectionIcon
                anchors.left: parent.left
                anchors.leftMargin: 14
                anchors.verticalCenter: parent.verticalCenter
                source: iconSrc
                sourceSize { width: 22; height: 22 }
            }

            Label {
                anchors.left: sectionIcon.right
                anchors.leftMargin: 12
                anchors.verticalCenter: parent.verticalCenter
                text: parent.parent.text
                color: textColor
                font.pixelSize: 17
                font.weight: Font.Medium
            }

            Image {
                anchors.right: parent.right
                anchors.rightMargin: 12
                anchors.verticalCenter: parent.verticalCenter
                source: "qrc:/res/uu/chevron_up.svg"
                sourceSize { width: 18; height: 18 }
                rotation: expanded ? 0 : 180
                Behavior on rotation { NumberAnimation { duration: 150 } }
            }
        }
    }

    // Sidebar row: status dot, rounded blue icon tile and the name.
    component SidebarItem: ItemDelegate {
        property bool selected: false
        property bool dimmed: false
        property bool showDot: false
        property color dotColor: uuGreen
        property string iconSource

        height: visible ? 54 : 0
        focusPolicy: Qt.NoFocus
        Accessible.role: Accessible.Button
        Accessible.name: text
        Accessible.onPressAction: clicked()

        background: Rectangle {
            anchors.fill: parent
            anchors.leftMargin: 10
            anchors.rightMargin: 10
            anchors.topMargin: 3
            anchors.bottomMargin: 3
            radius: 8
            color: selected ? "#E5E5E7" : parent.hovered ? "#EEEEF0" : "transparent"
        }

        contentItem: Item {
            Rectangle {
                id: dot
                visible: showDot
                anchors.left: parent.left
                anchors.leftMargin: 18
                anchors.verticalCenter: parent.verticalCenter
                width: 8; height: 8; radius: 4
                color: dotColor
            }

            Rectangle {
                id: tile
                anchors.left: parent.left
                anchors.leftMargin: 38
                anchors.verticalCenter: parent.verticalCenter
                width: 30; height: 30
                radius: 7
                color: dimmed ? "#C9C9CE" : uuBlue

                Image {
                    anchors.centerIn: parent
                    source: iconSource
                    sourceSize { width: 20; height: 20 }
                }
            }

            Label {
                anchors.left: tile.right
                anchors.leftMargin: 12
                anchors.right: parent.right
                anchors.rightMargin: 14
                anchors.verticalCenter: parent.verticalCenter
                text: parent.parent.text
                color: dimmed ? subTextColor : textColor
                font.pixelSize: 16
                elide: Text.ElideRight
            }
        }
    }

    // ------------------------------------------------------------ detail pane

    Item {
        id: detail
        anchors.left: sidebar.right
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom

        // Top bar: state pill, device name, menu, and round action buttons.
        Item {
            id: topBar
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: 76

            Row {
                anchors.left: parent.left
                anchors.leftMargin: 40
                anchors.verticalCenter: parent.verticalCenter
                spacing: 14
                visible: hasSel

                Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    height: 30
                    width: pillRow.width + 22
                    radius: height / 2
                    color: selReady ? "#1D1D1F" : "#F0F0F2"

                    Row {
                        id: pillRow
                        anchors.centerIn: parent
                        spacing: 6

                        Rectangle {
                            anchors.verticalCenter: parent.verticalCenter
                            width: 9; height: 9; radius: 4.5
                            color: stateColor(selOnline, selPaired, selUnknown)
                        }

                        Label {
                            anchors.verticalCenter: parent.verticalCenter
                            text: stateText(selOnline, selPaired, selUnknown)
                            color: selReady ? "#FFFFFF" : subTextColor
                            font.pixelSize: 14
                            font.weight: Font.Medium
                        }
                    }
                }

                Label {
                    anchors.verticalCenter: parent.verticalCenter
                    text: selName
                    color: textColor
                    font.pixelSize: 22
                    font.bold: true
                    elide: Text.ElideRight
                    width: Math.min(implicitWidth, topBar.width - 420)
                }

                RoundIconButton {
                    id: moreButton
                    anchors.verticalCenter: parent.verticalCenter
                    size: 34
                    bordered: false
                    iconSrc: "qrc:/res/uu/more.svg"
                    onClicked: deviceMenu.popup()
                }
            }

            Label {
                anchors.left: parent.left
                anchors.leftMargin: 40
                anchors.verticalCenter: parent.verticalCenter
                visible: !hasSel
                text: qsTr("设备")
                color: textColor
                font.pixelSize: 22
                font.bold: true
            }

            Row {
                anchors.right: parent.right
                anchors.rightMargin: 24
                anchors.verticalCenter: parent.verticalCenter
                spacing: 12

                // "New version" pill, shown once the startup check finds an update
                AbstractButton {
                    id: updatePill
                    visible: AutoUpdateChecker.updateAvailable || AutoUpdateChecker.busy
                    anchors.verticalCenter: parent.verticalCenter
                    height: 34
                    width: pillLabel.implicitWidth + 28
                    focusPolicy: Qt.NoFocus
                    hoverEnabled: true
                    onClicked: updateDialog.open()

                    background: Rectangle {
                        radius: height / 2
                        color: updatePill.down ? "#1F55E0" : uuBlue
                    }
                    contentItem: Label {
                        id: pillLabel
                        text: AutoUpdateChecker.busy
                              ? qsTr("更新中 %1%").arg(Math.round(AutoUpdateChecker.progress * 100))
                              : qsTr("新版本 %1").arg(AutoUpdateChecker.latestVersion)
                        color: "white"
                        font.pixelSize: 13
                        font.bold: true
                        horizontalAlignment: Text.AlignHCenter
                        verticalAlignment: Text.AlignVCenter
                    }
                }

                RoundIconButton {
                    iconSrc: "qrc:/res/uu/add.svg"
                    tip: qsTr("添加设备")
                    onClicked: addPcDialog.open()
                }

                RoundIconButton {
                    visible: SystemProperties.hasBrowser
                    iconSrc: "qrc:/res/uu/help.svg"
                    tip: qsTr("帮助")
                    onClicked: Qt.openUrlExternally("https://github.com/moonlight-stream/moonlight-docs/wiki/Setup-Guide")
                }

                RoundIconButton {
                    iconSrc: "qrc:/res/uu/settings.svg"
                    tip: qsTr("设置")
                    onClicked: navigateTo("qrc:/gui/SettingsView.qml", SettingsView)
                }
            }

            Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: 1
                color: lineColor
            }
        }

        Flickable {
            id: detailFlick
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: topBar.bottom
            anchors.bottom: parent.bottom
            contentHeight: detailColumn.height + 60
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: ScrollBar {}

            Column {
                id: detailColumn
                x: 40
                y: 36
                width: Math.min(detailFlick.width - 80, 1100)
                spacing: 0

                // Empty state when no host is known yet
                Column {
                    visible: !hasSel
                    width: parent.width
                    topPadding: 120
                    spacing: 14

                    Label {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: StreamingPreferences.enableMdns ? qsTr("正在搜索局域网中的设备…") : qsTr("还没有设备")
                        color: textColor
                        font.pixelSize: 20
                    }

                    Label {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: qsTr("点击右上角的 + 手动添加设备的 IP 地址")
                        color: subTextColor
                        font.pixelSize: 14
                    }
                }

                // Main card: artwork with the primary action, and a tool row
                Rectangle {
                    id: mainCard
                    visible: hasSel
                    width: parent.width
                    height: hero.height + toolRow.height
                    radius: 14
                    color: "#FFFFFF"
                    border.color: "#E6E6E8"
                    border.width: 1

                    Canvas {
                        id: hero
                        x: 1; y: 1
                        width: parent.width - 2
                        height: Math.round(width * 0.4)
                        property bool live: selReady
                        onLiveChanged: requestPaint()
                        onWidthChanged: requestPaint()
                        onHeightChanged: requestPaint()

                        onPaint: {
                            var ctx = getContext("2d")
                            var w = width, h = height, r = 13
                            ctx.reset()

                            // Rounded top corners, square bottom (the tool row sits below)
                            ctx.beginPath()
                            ctx.moveTo(0, h)
                            ctx.lineTo(0, r)
                            ctx.arcTo(0, 0, r, 0, r)
                            ctx.lineTo(w - r, 0)
                            ctx.arcTo(w, 0, w, r, r)
                            ctx.lineTo(w, h)
                            ctx.closePath()
                            ctx.clip()

                            var base = ctx.createLinearGradient(0, 0, w, h)
                            if (live) {
                                base.addColorStop(0.0, "#9FB3C8")
                                base.addColorStop(0.45, "#B9AECB")
                                base.addColorStop(1.0, "#4F5FBF")
                            }
                            else {
                                base.addColorStop(0.0, "#C9CCD2")
                                base.addColorStop(1.0, "#9DA1AA")
                            }
                            ctx.fillStyle = base
                            ctx.fillRect(0, 0, w, h)

                            // Soft colour blobs, like an out-of-focus wallpaper
                            function blob(cx, cy, rad, color, alpha) {
                                var g = ctx.createRadialGradient(cx * w, cy * h, 0, cx * w, cy * h, rad * w)
                                g.addColorStop(0, color)
                                g.addColorStop(1, "transparent")
                                ctx.globalAlpha = alpha
                                ctx.fillStyle = g
                                ctx.fillRect(0, 0, w, h)
                            }

                            // A fold of fabric: many thin offset curves blended together
                            function fold(c0, c1, x0, y0, cx1, cy1, cx2, cy2, x1, y1, spread, layers, alpha) {
                                var g = ctx.createLinearGradient(x0 * w, y0 * h, x1 * w, y1 * h)
                                g.addColorStop(0, c0)
                                g.addColorStop(1, c1)
                                ctx.strokeStyle = g
                                ctx.lineCap = "round"
                                for (var k = 0; k < layers; k++) {
                                    var d = (k / layers) * spread
                                    ctx.globalAlpha = alpha * (1 - k / layers)
                                    ctx.lineWidth = h * 0.05 * (1 - k / (layers * 1.4))
                                    ctx.beginPath()
                                    ctx.moveTo(x0 * w, (y0 + d) * h)
                                    ctx.bezierCurveTo(cx1 * w, (cy1 + d) * h, (cx2 - d * 0.6) * w, (cy2 + d) * h, x1 * w, (y1 + d) * h)
                                    ctx.stroke()
                                }
                            }

                            if (live) {
                                blob(0.18, 0.15, 0.35, "#DCE6F2", 0.9)
                                blob(0.30, 0.95, 0.42, "#F7B98A", 0.95)
                                blob(0.58, 0.62, 0.38, "#EE8FD8", 0.85)
                                blob(0.88, 0.25, 0.34, "#6D63E2", 0.80)
                                blob(0.80, 1.00, 0.30, "#3446BE", 0.75)
                                fold("#FFD3B0", "#F2A2E6", -0.10, 1.05, 0.20, 0.45, 0.55, 0.15, 1.25, -0.05, 0.55, 22, 0.55)
                                fold("#F6B3EC", "#9B6BE0", 0.10, 1.15, 0.40, 0.60, 0.66, 0.30, 1.25, 0.25, 0.45, 18, 0.50)
                                fold("#FFE2C4", "#F7A0C8", -0.10, 0.80, 0.10, 0.55, 0.30, 0.55, 0.45, 1.10, 0.30, 14, 0.35)
                                blob(0.50, 0.50, 0.30, "#FFFFFF", 0.10)
                            }
                            else {
                                blob(0.25, 0.30, 0.40, "#E6E8EC", 0.9)
                                blob(0.75, 0.80, 0.40, "#9EA3AE", 0.8)
                                fold("#F2F3F5", "#B9BEC8", -0.05, 1.05, 0.25, 0.50, 0.52, 0.25, 1.00, 0.15, 0.50, 18, 0.45)
                            }
                            ctx.globalAlpha = 1.0
                        }

                        MouseArea {
                            id: heroMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: selUnknown ? Qt.ArrowCursor : Qt.PointingHandCursor
                            onClicked: primaryAction()
                        }

                        // Darken slightly on hover
                        Rectangle {
                            anchors.fill: parent
                            color: "#000000"
                            opacity: heroMouse.containsMouse && !selUnknown ? 0.08 : 0
                            Behavior on opacity { NumberAnimation { duration: 120 } }
                        }

                        Row {
                            anchors.centerIn: parent
                            spacing: 18

                            BusyIndicator {
                                anchors.verticalCenter: parent.verticalCenter
                                visible: selUnknown
                                running: visible
                                width: 36; height: 36
                                Material.accent: "#FFFFFF"
                            }

                            Label {
                                anchors.verticalCenter: parent.verticalCenter
                                text: selUnknown ? qsTr("正在连接设备…")
                                      : !selOnline ? (selWakeable ? qsTr("设备离线，点击唤醒") : qsTr("设备离线"))
                                      : !selPaired ? qsTr("点击配对此设备")
                                      : qsTr("进入桌面")
                                color: "#FFFFFF"
                                font.pixelSize: 28
                                font.weight: Font.DemiBold
                            }

                            Image {
                                anchors.verticalCenter: parent.verticalCenter
                                visible: selReady
                                source: "qrc:/res/uu/arrow_right_white.svg"
                                sourceSize { width: 30; height: 30 }
                            }
                        }
                    }

                    Rectangle {
                        anchors.left: hero.left
                        anchors.right: hero.right
                        anchors.top: hero.bottom
                        height: 1
                        color: "#EFEFF1"
                    }

                    RowLayout {
                        id: toolRow
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: hero.bottom
                        anchors.leftMargin: 18
                        anchors.rightMargin: 18
                        height: 78
                        spacing: 0

                        ToolRowButton {
                            iconSrc: "qrc:/res/uu/apps.svg"
                            text: qsTr("全部应用")
                            enabled: selReady
                            onClicked: openAllApps()
                        }
                        ToolSeparator {}
                        ToolRowButton {
                            iconSrc: "qrc:/res/uu/network.svg"
                            text: qsTr("测试网络")
                            onClicked: {
                                computerModel.testConnectionForComputer(selectedIndex)
                                testConnectionDialog.open()
                            }
                        }
                        ToolSeparator {}
                        ToolRowButton {
                            iconSrc: "qrc:/res/uu/power.svg"
                            text: qsTr("唤醒设备")
                            enabled: !selOnline && selWakeable
                            onClicked: computerModel.wakeComputer(selectedIndex)
                        }
                        ToolSeparator {}
                        ToolRowButton {
                            iconSrc: "qrc:/res/uu/info.svg"
                            text: qsTr("设备详情")
                            onClicked: {
                                showPcDetailsDialog.pcDetails = role(selectedIndex, roleDetails)
                                showPcDetailsDialog.open()
                            }
                        }
                    }
                }

                Item { width: 1; height: 40; visible: hasSel }

                Label {
                    visible: hasSel
                    text: qsTr("快速启动")
                    color: textColor
                    font.pixelSize: 20
                    font.bold: true
                }

                Item { width: 1; height: 18; visible: hasSel }

                // Dashed container with the host's apps
                Item {
                    id: quickBox
                    visible: hasSel
                    width: parent.width
                    height: Math.max(220, appFlow.height + 48)

                    Canvas {
                        anchors.fill: parent
                        onWidthChanged: requestPaint()
                        onHeightChanged: requestPaint()
                        onPaint: {
                            var ctx = getContext("2d")
                            ctx.reset()
                            ctx.strokeStyle = "#D9D9DE"
                            ctx.lineWidth = 1.2
                            ctx.setLineDash([6, 5])
                            var r = 12, w = width - 1, h = height - 1
                            ctx.beginPath()
                            ctx.moveTo(0.5 + r, 0.5)
                            ctx.lineTo(w - r, 0.5)
                            ctx.arcTo(w, 0.5, w, 0.5 + r, r)
                            ctx.lineTo(w, h - r)
                            ctx.arcTo(w, h, w - r, h, r)
                            ctx.lineTo(0.5 + r, h)
                            ctx.arcTo(0.5, h, 0.5, h - r, r)
                            ctx.lineTo(0.5, 0.5 + r)
                            ctx.arcTo(0.5, 0.5, 0.5 + r, 0.5, r)
                            ctx.stroke()
                        }
                    }

                    Label {
                        anchors.centerIn: parent
                        visible: !selReady
                        text: qsTr("设备在线并配对后，这里会显示可以直接启动的应用")
                        color: subTextColor
                        font.pixelSize: 15
                    }

                    Flow {
                        id: appFlow
                        visible: selReady
                        x: 24
                        y: 24
                        width: parent.width - 48
                        spacing: 22

                        Repeater {
                            model: appModel ? appModel : 0

                            delegate: AppTile {
                                appName: model.name
                                boxArt: model.boxart
                                running: model.running
                                onClicked: launchApp(index)
                            }
                        }

                        // "Add" tile: opens the full app list to show hidden apps
                        AppTile {
                            appName: qsTr("管理应用")
                            isAddTile: true
                            onClicked: openAllApps()
                        }
                    }
                }
            }
        }
    }

    // Round outlined icon button used in the top bar.
    Dialog {
        id: updateDialog
        modal: true
        anchors.centerIn: parent
        width: 440
        padding: 24
        title: qsTr("软件更新")

        Material.theme: Material.Light
        Material.accent: uuBlue

        ColumnLayout {
            width: parent.width
            spacing: 12

            Label {
                text: qsTr("当前版本：%1").arg(AutoUpdateChecker.currentVersion)
                color: subTextColor
            }
            Label {
                visible: AutoUpdateChecker.latestVersion !== ""
                text: qsTr("最新版本：%1").arg(AutoUpdateChecker.latestVersion)
                color: textColor
                font.bold: AutoUpdateChecker.updateAvailable
            }
            Label {
                Layout.fillWidth: true
                visible: AutoUpdateChecker.updateAvailable && AutoUpdateChecker.releaseNotes !== ""
                text: AutoUpdateChecker.releaseNotes
                wrapMode: Text.Wrap
                maximumLineCount: 8
                elide: Text.ElideRight
                color: subTextColor
                font.pixelSize: 13
            }
            ProgressBar {
                Layout.fillWidth: true
                visible: AutoUpdateChecker.busy
                indeterminate: AutoUpdateChecker.progress <= 0
                value: AutoUpdateChecker.progress
            }
            Label {
                Layout.fillWidth: true
                visible: AutoUpdateChecker.status !== ""
                text: AutoUpdateChecker.status
                wrapMode: Text.Wrap
                color: textColor
            }
            Row {
                Layout.alignment: Qt.AlignRight
                spacing: 8
                Button {
                    flat: true
                    text: qsTr("关闭")
                    onClicked: updateDialog.close()
                }
                Button {
                    visible: !AutoUpdateChecker.updateAvailable
                    enabled: !AutoUpdateChecker.busy
                    flat: true
                    text: qsTr("重新检查")
                    onClicked: AutoUpdateChecker.checkNow()
                }
                Button {
                    visible: AutoUpdateChecker.updateAvailable
                    enabled: !AutoUpdateChecker.busy
                    highlighted: true
                    text: qsTr("立即更新")
                    onClicked: AutoUpdateChecker.installUpdate()
                }
            }
        }
    }

    component RoundIconButton: AbstractButton {
        property string iconSrc
        property string tip
        property int size: 46
        property bool bordered: true

        width: size; height: size
        focusPolicy: Qt.NoFocus
        hoverEnabled: true

        ToolTip.delay: 800
        ToolTip.visible: hovered && tip !== ""
        ToolTip.text: tip

        background: Rectangle {
            radius: width / 2
            color: parent.down ? "#E8E8EA" : parent.hovered ? "#F3F3F5" : "#FFFFFF"
            border.width: bordered ? 1 : 0
            border.color: "#E4E4E7"
        }

        contentItem: Item {
            Image {
                anchors.centerIn: parent
                source: iconSrc
                sourceSize { width: 22; height: 22 }
            }
        }
    }

    // Icon + label button in the main card's tool row.
    component ToolRowButton: AbstractButton {
        property string iconSrc

        Layout.fillWidth: true
        Layout.fillHeight: true
        focusPolicy: Qt.NoFocus
        hoverEnabled: true
        opacity: enabled ? 1.0 : 0.35

        background: Rectangle {
            anchors.fill: parent
            anchors.margins: 10
            radius: 8
            color: parent.hovered && parent.enabled ? "#F3F3F5" : "transparent"
        }

        contentItem: Item {
            Row {
                anchors.centerIn: parent
                spacing: 10

                Image {
                    anchors.verticalCenter: parent.verticalCenter
                    source: iconSrc
                    sourceSize { width: 24; height: 24 }
                }

                Label {
                    anchors.verticalCenter: parent.verticalCenter
                    text: parent.parent.parent.text
                    color: textColor
                    font.pixelSize: 17
                }
            }
        }
    }

    component ToolSeparator: Rectangle {
        Layout.preferredWidth: 1
        Layout.preferredHeight: 26
        Layout.alignment: Qt.AlignVCenter
        color: "#E2E2E5"
    }

    // Quick-launch tile: box art (or a "+" circle) with the app name.
    component AppTile: AbstractButton {
        property string appName
        property string boxArt
        property bool running: false
        property bool isAddTile: false

        width: 124
        height: 210
        hoverEnabled: true
        focusPolicy: Qt.NoFocus

        background: Item {}

        contentItem: Column {
            spacing: 10

            Item {
                width: 124
                height: 166

                Rectangle {
                    anchors.fill: parent
                    visible: !isAddTile
                    radius: 10
                    color: "#EEEEF1"
                    clip: true

                    Image {
                        anchors.fill: parent
                        source: boxArt
                        fillMode: Image.PreserveAspectCrop
                        asynchronous: true
                    }
                }

                Rectangle {
                    anchors.fill: parent
                    visible: !isAddTile
                    radius: 10
                    color: "#000000"
                    opacity: parent.parent.parent.hovered ? 0.10 : 0
                }

                Rectangle {
                    visible: running
                    anchors.left: parent.left
                    anchors.top: parent.top
                    anchors.margins: 8
                    height: 22
                    width: runLabel.width + 16
                    radius: 11
                    color: "#1D1D1F"

                    Label {
                        id: runLabel
                        anchors.centerIn: parent
                        text: qsTr("运行中")
                        color: "#FFFFFF"
                        font.pixelSize: 12
                    }
                }

                Rectangle {
                    visible: isAddTile
                    anchors.centerIn: parent
                    width: 84; height: 84
                    radius: 42
                    color: parent.parent.parent.hovered ? "#E6E6E9" : "#EFEFF1"

                    Image {
                        anchors.centerIn: parent
                        source: "qrc:/res/uu/add.svg"
                        sourceSize { width: 30; height: 30 }
                    }
                }
            }

            Label {
                width: 124
                text: appName
                color: textColor
                font.pixelSize: 15
                horizontalAlignment: Text.AlignHCenter
                elide: Text.ElideRight
            }
        }
    }

    // Actions for the selected host, opened from the "more" button.
    NavigableMenu {
        id: deviceMenu
        initiator: moreButton
        parent: moreButton

        MenuItem {
            text: qsTr("PC Status: %1").arg(selOnline ? qsTr("Online") : qsTr("Offline"))
            font.bold: true
            enabled: false
        }
        NavigableMenuItem {
            text: qsTr("View All Apps")
            onTriggered: openAllApps()
            visible: selReady
        }
        NavigableMenuItem {
            text: qsTr("Wake PC")
            onTriggered: computerModel.wakeComputer(selectedIndex)
            visible: !selOnline && selWakeable
        }
        NavigableMenuItem {
            text: qsTr("Test Network")
            onTriggered: {
                computerModel.testConnectionForComputer(selectedIndex)
                testConnectionDialog.open()
            }
        }
        NavigableMenuItem {
            text: qsTr("Rename PC")
            onTriggered: {
                renamePcDialog.pcIndex = selectedIndex
                renamePcDialog.originalName = selName
                renamePcDialog.open()
            }
        }
        NavigableMenuItem {
            text: qsTr("Delete PC")
            onTriggered: {
                deletePcDialog.pcIndex = selectedIndex
                deletePcDialog.pcName = selName
                deletePcDialog.open()
            }
        }
        NavigableMenuItem {
            text: qsTr("View Details")
            onTriggered: {
                showPcDetailsDialog.pcDetails = role(selectedIndex, roleDetails)
                showPcDetailsDialog.open()
            }
        }
    }

    ErrorMessageDialog {
        id: errorDialog

        // Using Setup-Guide here instead of Troubleshooting because it's likely that users
        // will arrive here by forgetting to enable GameStream or not forwarding ports.
        helpUrl: "https://github.com/moonlight-stream/moonlight-docs/wiki/Setup-Guide"
    }

    NavigableMessageDialog {
        id: pairDialog
        closePolicy: Popup.CloseOnEscape

        // don't allow edits to the rest of the window while open
        property string pin : "0000"
        text:qsTr("Please enter %1 on your host PC. This dialog will close when pairing is completed.").arg(pin)+"\n\n"+
             qsTr("If your host PC is running Sunshine, navigate to the Sunshine web UI to enter the PIN.")
        standardButtons: Dialog.Cancel
        onRejected: {
            // FIXME: We should interrupt pairing here
        }
    }

    NavigableMessageDialog {
        id: deletePcDialog
        // don't allow edits to the rest of the window while open
        property int pcIndex : -1
        property string pcName : ""
        text: qsTr("Are you sure you want to remove '%1'?").arg(pcName)
        standardButtons: Dialog.Yes | Dialog.No

        onAccepted: {
            computerModel.deleteComputer(pcIndex)
        }
    }

    NavigableMessageDialog {
        id: testConnectionDialog
        closePolicy: Popup.CloseOnEscape
        standardButtons: Dialog.Ok

        onAboutToShow: {
            testConnectionDialog.text = qsTr("Moonlight is testing your network connection to determine if any required ports are blocked.") + "\n\n" + qsTr("This may take a few seconds…")
            showSpinner = true
        }

        function connectionTestComplete(result, blockedPorts)
        {
            if (result === -1) {
                text = qsTr("The network test could not be performed because none of Moonlight's connection testing servers were reachable from this PC. Check your Internet connection or try again later.")
                imageSrc = "qrc:/res/baseline-warning-24px.svg"
            }
            else if (result === 0) {
                text = qsTr("This network does not appear to be blocking Moonlight. If you still have trouble connecting, check your PC's firewall settings.") + "\n\n" + qsTr("If you are trying to stream over the Internet, install the Moonlight Internet Hosting Tool on your gaming PC and run the included Internet Streaming Tester to check your gaming PC's Internet connection.")
                imageSrc = "qrc:/res/baseline-check_circle_outline-24px.svg"
            }
            else {
                text = qsTr("Your PC's current network connection seems to be blocking Moonlight. Streaming over the Internet may not work while connected to this network.") + "\n\n" + qsTr("The following network ports were blocked:") + "\n"
                text += blockedPorts
                imageSrc = "qrc:/res/baseline-error_outline-24px.svg"
            }

            // Stop showing the spinner and show the image instead
            showSpinner = false
        }
    }

    NavigableDialog {
        id: renamePcDialog
        property string label: qsTr("Enter the new name for this PC:")
        property string originalName
        property int pcIndex : -1;

        standardButtons: Dialog.Ok | Dialog.Cancel

        onOpened: {
            // Force keyboard focus on the textbox so keyboard navigation works
            editText.forceActiveFocus()
        }

        onClosed: {
            editText.clear()
        }

        onAccepted: {
            if (editText.text) {
                computerModel.renameComputer(pcIndex, editText.text)
            }
        }

        ColumnLayout {
            Label {
                text: renamePcDialog.label
                font.bold: true
            }

            TextField {
                id: editText
                placeholderText: renamePcDialog.originalName
                Layout.fillWidth: true
                focus: true

                Keys.onReturnPressed: {
                    renamePcDialog.accept()
                }

                Keys.onEnterPressed: {
                    renamePcDialog.accept()
                }
            }
        }
    }

    NavigableMessageDialog {
        id: showPcDetailsDialog
        property string pcDetails : "";
        text: showPcDetailsDialog.pcDetails
        imageSrc: "qrc:/res/baseline-help_outline-24px.svg"
        standardButtons: Dialog.Ok
    }

}
