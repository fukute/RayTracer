// =====================================================================
// Main.qml — RayTracer Qt 版の画面 (デスクトップとスマートフォン・タブレットで共通)
// Desktop: controls on the left, image on the right.
// Phone / narrow window: image on top, controls below (scrollable).
// 文字列は日本語で書き、英語は i18n/en.json から (qsTr)
// =====================================================================
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs

ApplicationWindow {
    id: win
    width: rc.isMobile ? 400 : 1200
    height: rc.isMobile ? 800 : 780
    visible: true
    title: rc.sceneLoaded ? "RayTracer — " + rc.sceneName : "RayTracer"

    readonly property bool wide: width >= 820
    property int pendingQuality: 0

    // ------------------------------------------------------------ ダイアログ
    FileDialog {
        id: openDialog
        title: qsTr("シーン・3D モデルを開く")
        nameFilters: [qsTr("シーン・3D モデル (*.json *.gltf *.glb *.obj *.stl)"), qsTr("JSON シーン (*.json)"), qsTr("3D モデル (*.gltf *.glb *.obj *.stl)"), qsTr("すべてのファイル (*)")]
        onAccepted: rc.openScene(selectedFile)
    }
    FileDialog {
        id: saveDialog
        title: qsTr("画像を保存")
        fileMode: FileDialog.SaveFile
        nameFilters: ["PNG (*.png)"]
        defaultSuffix: "png"
        onAccepted: rc.saveImage(selectedFile)
    }
    FileDialog {
        id: videoDialog
        title: qsTr("MP4 で書き出し")
        fileMode: FileDialog.SaveFile
        defaultSuffix: "mp4"
        nameFilters: [qsTr("MP4 動画 (*.mp4)")]
        onAccepted: rc.exportVideo(selectedFile)
    }
    FileDialog {
        id: motionSaveDialog
        title: qsTr("動きを保存")
        fileMode: FileDialog.SaveFile
        defaultSuffix: "anim.json"
        nameFilters: [qsTr("動きのファイル (*.anim.json)")]
        onAccepted: rc.saveMotion(selectedFile)
    }
    FileDialog {
        id: motionOpenDialog
        title: qsTr("動きを読み込む")
        nameFilters: [qsTr("動きのファイル (*.anim.json)"), qsTr("すべてのファイル (*)")]
        onAccepted: rc.loadMotion(selectedFile)
    }
    FileDialog {
        id: sceneSaveDialog
        title: qsTr("シーンを保存")
        fileMode: FileDialog.SaveFile
        defaultSuffix: "json"
        nameFilters: [qsTr("JSON シーン (*.json)")]
        onAccepted: rc.saveScene(selectedFile)
    }
    FolderDialog {
        id: battleDialog
        title: qsTr("宇宙戦闘シーンの保存先")
        onAccepted: rc.generateSpaceBattle(selectedFolder)
    }
    FolderDialog {
        id: folderDialog
        title: qsTr("フレームを保存するフォルダを選択")
        onAccepted: rc.exportAnimation(selectedFolder)
    }

    // ------------------------------------------------------------ ツールバー
    header: ToolBar {
        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 6
            anchors.rightMargin: 6
            spacing: 4
            ToolButton {
                text: qsTr("開く")
                icon.name: "document-open"
                onClicked: openDialog.open()
                ToolTip.visible: hovered
                ToolTip.text: qsTr("シーン・3D モデルを開く")
            }
            ToolButton {
                text: qsTr("サンプル")
                onClicked: sampleMenu.open()
                Menu {
                    id: sampleMenu
                    Repeater {
                        model: rc.samples
                        MenuItem {
                            text: modelData
                            onTriggered: rc.openSample(modelData)
                        }
                    }
                    MenuSeparator {}
                    MenuItem {
                        text: qsTr("宇宙戦闘シーンを生成…")
                        onTriggered: rc.isMobile ? rc.generateSpaceBattle("") : battleDialog.open()
                    }
                }
            }
            ToolButton {
                text: qsTr("リロード")
                enabled: rc.sceneLoaded && !rc.rendering
                onClicked: rc.reload()
            }
            Item { Layout.fillWidth: true }
            Label {
                text: "RayTracer"
                font.bold: true
                visible: win.wide
            }
            Item { Layout.fillWidth: true }
            ToolButton {
                text: lang.effective === "ja" ? "🌐 日本語" : "🌐 English"
                onClicked: langMenu.open()
                Menu {
                    id: langMenu
                    MenuItem { text: "システムの設定に合わせる / System"; checkable: true; checked: lang.language === "system"; onTriggered: lang.language = "system" }
                    MenuItem { text: "日本語"; checkable: true; checked: lang.language === "ja"; onTriggered: lang.language = "ja" }
                    MenuItem { text: "English"; checkable: true; checked: lang.language === "en"; onTriggered: lang.language = "en" }
                }
            }
            ToolButton {
                text: qsTr("情報")
                onClicked: aboutDialog.open()
            }
        }
    }

    Dialog {
        id: aboutDialog
        title: "RayTracer (Qt)"
        standardButtons: Dialog.Ok
        anchors.centerIn: parent
        width: Math.min(win.width - 40, 460)
        Label {
            width: aboutDialog.availableWidth
            wrapMode: Text.WordWrap
            text: qsTr("パストレーシング・レイトレーサー Qt 版 (開発途中)。\nこのアプリのコードは AI (Anthropic の Claude) が生成したものです。\nMIT ライセンス — github.com/fukute/RayTracer")
        }
    }

    // ------------------------------------------------------------ 本体
    GridLayout {
        anchors.fill: parent
        columns: win.wide ? 2 : 1
        rowSpacing: 0
        columnSpacing: 0

        // 操作パネル (広い画面では左、狭い画面では画像の下)
        ScrollView {
            id: panelScroll
            Layout.preferredWidth: win.wide ? 340 : win.width
            Layout.fillHeight: true
            Layout.row: win.wide ? 0 : 1
            Layout.column: 0
            Layout.minimumHeight: win.wide ? 0 : win.height * 0.4
            clip: true
            contentWidth: availableWidth

            ColumnLayout {
                width: panelScroll.availableWidth
                spacing: 10

                Item { height: 4 }

                // シーン
                GroupBox {
                    title: qsTr("シーン")
                    Layout.fillWidth: true
                    Layout.leftMargin: 8
                    Layout.rightMargin: 8
                    ColumnLayout {
                        anchors.fill: parent
                        Label {
                            text: rc.sceneLoaded ? rc.sceneName : qsTr("シーンが読み込まれていません")
                            font.bold: true
                            elide: Text.ElideMiddle
                            Layout.fillWidth: true
                        }
                        Label {
                            text: rc.sceneInfo
                            visible: rc.sceneLoaded
                            wrapMode: Text.WordWrap
                            font.pixelSize: 12
                            opacity: 0.8
                            Layout.fillWidth: true
                        }
                        Label {
                            text: qsTr("「開く」または「サンプル」で始める")
                            visible: !rc.sceneLoaded
                            wrapMode: Text.WordWrap
                            opacity: 0.7
                            Layout.fillWidth: true
                        }
                    }
                }

                // レンダリング
                GroupBox {
                    title: qsTr("レンダリング")
                    Layout.fillWidth: true
                    Layout.leftMargin: 8
                    Layout.rightMargin: 8
                    enabled: rc.sceneLoaded
                    ColumnLayout {
                        anchors.fill: parent
                        RowLayout {
                            Layout.fillWidth: true
                            Button { text: qsTr("プレビュー"); Layout.fillWidth: true; enabled: !rc.rendering; onClicked: rc.render(0) }
                            Button { text: qsTr("ミディアム"); Layout.fillWidth: true; enabled: !rc.rendering; onClicked: rc.render(1) }
                        }
                        Button {
                            text: rc.rendering ? qsTr("レンダリング停止") : qsTr("フル品質レンダリング")
                            highlighted: !rc.rendering
                            Layout.fillWidth: true
                            onClicked: rc.rendering ? rc.cancel() : rc.render(2)
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Label { text: qsTr("レンダラ") }
                            ComboBox {
                                id: rendererBox
                                Layout.fillWidth: true
                                model: [qsTr("CPU パストレーシング"), qsTr("GPU パストレーシング (OpenGL)")]
                                currentIndex: rc.renderer
                                enabled: !rc.rendering
                                onActivated: (i) => { rc.renderer = i; currentIndex = Qt.binding(() => rc.renderer) }
                                ToolTip.visible: hovered && rc.gpuInfo.length > 0
                                ToolTip.text: "GPU: " + rc.gpuInfo
                            }
                        }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 4
                            CheckBox {
                                text: qsTr("ノイズ除去")
                                checked: rc.denoise
                                onToggled: rc.denoise = checked
                                ToolTip.visible: hovered
                                ToolTip.text: qsTr("輪郭を保ってざらつきを取ります (少ないサンプル数でも見やすく)")
                            }
                            CheckBox {
                                text: qsTr("適応サンプリング")
                                checked: rc.adaptive
                                onToggled: rc.adaptive = checked
                                ToolTip.visible: hovered
                                ToolTip.text: qsTr("落ち着いた画素は早めに打ち切って速くします")
                            }
                        }
                        ProgressBar {
                            value: rc.progress
                            Layout.fillWidth: true
                        }
                        Label {
                            text: rc.status
                            font.pixelSize: 12
                            wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }
                        Button {
                            text: qsTr("画像を保存")
                            enabled: rc.hasImage && !rc.rendering
                            Layout.fillWidth: true
                            // スマートフォンはピクチャフォルダへ直接保存、デスクトップは保存先を選ぶ
                            onClicked: rc.isMobile ? rc.saveImage("") : saveDialog.open()
                        }
                    }
                }

                // アニメーション
                GroupBox {
                    title: qsTr("アニメーション")
                    Layout.fillWidth: true
                    Layout.leftMargin: 8
                    Layout.rightMargin: 8
                    visible: rc.sceneLoaded
                    ColumnLayout {
                        anchors.fill: parent
                        // カメラワークの自動生成
                        RowLayout {
                            Layout.fillWidth: true
                            ComboBox {
                                id: workBox
                                Layout.fillWidth: true
                                model: [qsTr("カメラが周りを一周"), qsTr("物体がその場で回転"), qsTr("一周 + 物体の回転"),
                                        qsTr("ダイナミック (一周・上下・寄り引き + 回転)"), qsTr("らせん上昇 (見上げ → 見下ろし)"),
                                        qsTr("フライバイ (近づいて通り過ぎる)"), qsTr("おまかせ (毎回ちがうアングル)"),
                                        qsTr("全方向 360° (上・下を通って一回り)"), qsTr("宙返り + 一周 (縦 2 回転)")]
                                currentIndex: 3
                            }
                            SpinBox {
                                id: workSeconds
                                from: 2; to: 120; value: 8
                                editable: true
                                Layout.preferredWidth: 110
                                textFromValue: (v) => v + qsTr(" 秒")
                                valueFromText: (t) => parseInt(t)
                            }
                        }
                        Button {
                            text: qsTr("カメラワークを付ける")
                            enabled: !rc.rendering || rc.playing
                            Layout.fillWidth: true
                            onClicked: rc.applyCameraWork(workBox.currentIndex, workSeconds.value)
                            ToolTip.visible: hovered && workBox.currentIndex >= 7 && rc.hasFloor
                            ToolTip.text: qsTr("床の下も通るので、床は隠します")
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Button {
                                text: rc.playing ? qsTr("⏸ 停止") : qsTr("▶ 再生")
                                enabled: rc.duration > 0 && (!rc.rendering || rc.playing)
                                Layout.fillWidth: true
                                onClicked: rc.play(!rc.playing)
                            }
                            Button {
                                text: qsTr("動き ▾")
                                enabled: !rc.rendering
                                Layout.fillWidth: true
                                onClicked: motionMenu.popup()
                                Menu {
                                    id: motionMenu
                                    MenuItem { text: qsTr("動きを保存 (.anim.json)…"); enabled: rc.duration > 0
                                               onTriggered: rc.isMobile ? rc.saveMotion("") : motionSaveDialog.open() }
                                    MenuItem { text: qsTr("動きを読み込む…"); onTriggered: motionOpenDialog.open() }
                                    MenuSeparator {}
                                    MenuItem { text: qsTr("シーンを保存 (.json)…"); onTriggered: sceneSaveDialog.open() }
                                }
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            visible: rc.duration > 0
                            Label { text: qsTr("時刻") }
                            Slider {
                                id: timeSlider
                                from: 0
                                to: Math.max(0.001, rc.duration)
                                value: rc.time
                                Layout.fillWidth: true
                                onMoved: rc.time = value
                                onPressedChanged: if (!pressed && !rc.rendering) rc.render(0)
                            }
                            Label { text: rc.time.toFixed(2) + " s" }
                        }
                        Label {
                            visible: rc.duration > 0
                            text: qsTr("長さ %1 秒 / %2 fps / %3 フレーム").arg(rc.duration.toFixed(1)).arg(rc.fps.toFixed(0)).arg(Math.round(rc.duration * rc.fps))
                            font.pixelSize: 12
                            opacity: 0.8
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            visible: rc.duration > 0
                            Label { text: qsTr("書き出しの画質") }
                            ComboBox {
                                Layout.fillWidth: true
                                model: [qsTr("プレビュー"), qsTr("ミディアム"), qsTr("フル品質")]
                                currentIndex: rc.exportQuality
                                onActivated: (i) => rc.exportQuality = i
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            visible: rc.duration > 0
                            Button {
                                text: qsTr("MP4 で書き出し…")
                                enabled: !rc.rendering
                                Layout.fillWidth: true
                                onClicked: rc.isMobile ? rc.exportVideo("") : videoDialog.open()
                            }
                            Button {
                                text: qsTr("PNG 連番…")
                                enabled: !rc.rendering
                                Layout.fillWidth: true
                                onClicked: rc.isMobile ? rc.exportAnimation("") : folderDialog.open()
                            }
                        }
                        Label {
                            text: qsTr("MP4: %1").arg(rc.videoInfo)
                            font.pixelSize: 11
                            opacity: 0.6
                            wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }
                    }
                }

                // ログ
                GroupBox {
                    title: qsTr("ログ")
                    Layout.fillWidth: true
                    Layout.leftMargin: 8
                    Layout.rightMargin: 8
                    Layout.preferredHeight: 220
                    ListView {
                        id: logView
                        anchors.fill: parent
                        clip: true
                        model: rc.logLines
                        delegate: Label {
                            width: logView.width
                            text: modelData
                            font.pixelSize: 11
                            font.family: "monospace"
                            wrapMode: Text.WrapAnywhere
                        }
                        onCountChanged: positionViewAtEnd()
                    }
                }
                Item { height: 8 }
            }
        }

        // 画像
        Rectangle {
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.row: 0
            Layout.column: win.wide ? 1 : 0
            Layout.preferredHeight: win.wide ? -1 : win.height * 0.45
            color: "#202024"
            Image {
                anchors.fill: parent
                anchors.margins: 8
                fillMode: Image.PreserveAspectFit
                cache: false
                smooth: true
                source: rc.hasImage ? "image://render/" + rc.frameId : ""
            }
            Column {
                anchors.centerIn: parent
                visible: !rc.hasImage
                spacing: 8
                Label { text: "🔆"; font.pixelSize: 48; anchors.horizontalCenter: parent.horizontalCenter }
                Label { text: qsTr("JSON シーンや glTF / GLB / OBJ / STL を開いてレンダリング"); color: "#cccccc"; anchors.horizontalCenter: parent.horizontalCenter }
            }
            BusyIndicator {
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: 12
                running: rc.rendering
                visible: rc.rendering
            }
        }
    }

    // 保存などの結果を短く表示
    ToolTip {
        id: toast
        timeout: 3500
        x: (win.width - width) / 2
        y: win.height - height - 40
    }
    Connections {
        target: rc
        function onMessage(text) { toast.text = text; toast.open() }
    }
}
