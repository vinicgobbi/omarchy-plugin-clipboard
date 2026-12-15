import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ClipboardHistory.js" as ClipboardHistory

// Clipboard history popup. Same shape as the other bar-icon popups
// (power, network, ...) rather than a full-screen overlay: recent text
// and image copies in a scrollable list, with copy/paste/delete actions
// and an eye button that previews an image entry inline instead of
// showing every image inline by default.
Panel {
  id: root
  moduleName: "vinicgobbi.clipboard"
  ipcTarget: "vinicgobbi.clipboard"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property string historyPath: Quickshell.env("HOME") + "/.local/state/omarchy/clipboard-history.json"
  property string captureScript: Qt.resolvedUrl("capture.sh").toString().replace(/^file:\/\//, "")
  property int historyLimit: 300
  // Same limit as capture.sh (1 MiB there, in bytes); this one also covers
  // entries from an older version or a hand-edited history.
  readonly property int textMaxChars: 1024 * 1024
  readonly property string imageDir: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy/clipboard-images"

  property var history: []
  property string filterText: ""
  // Pinned rows come first; `index` on each row still points at its real
  // position in `history`, which is what --history-index (paste, remove,
  // toggle-pin) needs, so only the display order changes here. Ordering is
  // done inside displayRows — never with Array.sort, which isn't stable in
  // the QML JS engine.
  // `pos` is the position in the *displayed* order (pinned first), which is what
  // the arrow keys walk. `index` on the same row stays the position inside
  // `history`, which is what paste/delete need.
  readonly property var displayRows: {
    var rows = ClipboardHistory.displayRows(root.history, root.filterText, 50)
    for (var i = 0; i < rows.length; i++) rows[i].pos = i
    return rows
  }
  // Keyboard cursor over the list, while the caret sits in the filter field.
  property int selectedIndex: 0
  // "Clear history" only ever touches unpinned entries, so it has
  // nothing to do once everything left is pinned.
  readonly property bool hasClearableHistory: root.history.some(function(e) { return !e.pinned })

  property bool clearConfirmOpen: false
  // Preview is gated behind a size/dimension check before it ever reaches
  // Image: an "image" entry is whatever the system clipboard held (any app
  // can write to it, e.g. a web page's "copy image"), and a "file" entry's
  // previewImage is any local path a copied file:// line happens to end in
  // an image extension with — neither is validated at capture time beyond
  // capture.sh's byte cap, and Image has no built-in limit on decoded
  // pixel count. A small file claiming extreme dimensions would otherwise
  // make the shell allocate far more memory than a thumbnail needs, or
  // crash outright, the moment someone clicks the eye button.
  property string previewPath: ""
  property string _previewPendingPath: ""
  property int _previewGeneration: 0
  property int _previewPendingGeneration: 0
  readonly property int previewMaxBytes: 20 * 1024 * 1024
  readonly property int previewMaxDimension: 8192

  // Whether `history` really reflects the file: the orphan-image cleanup
  // only runs then, so an unreadable/corrupt history (parsed as empty) can
  // never make every image look unused.
  property bool _historyTrusted: false

  function loadHistory(raw, missing) {
    root.history = ClipboardHistory.parseHistory(raw)
    var ok = missing === true
    if (!ok) { try { JSON.parse(String(raw || "")); ok = true } catch (e) { ok = false } }
    root._historyTrusted = ok
    if (ok) imageCleanupDelay.restart()
  }

  // The history holds everything you copied, so it's written readable only
  // by you: umask 077 + mktemp give the new file 0600 from the start (a
  // chmod after FileView's atomic write would leave it world-readable for a
  // moment, and every write replaces the file). It goes over stdin, never
  // argv, and head -c reads exactly its size so nothing waits for an EOF.
  property bool _saveQueued: false

  function saveHistory() {
    // No slice to historyLimit here: addEntry already enforces the cap, and
    // it deliberately lets pinned entries exceed it. Slicing again would
    // cut the array's tail — exactly where old pins sit.
    if (saveProc.running) { root._saveQueued = true; return }
    var text = JSON.stringify(root.history, null, 2) + "\n"
    saveProc.pendingText = text
    saveProc.command = ["sh", "-c", root._saveScript, "_", root.historyPath, String(unescape(encodeURIComponent(text)).length)]
    saveProc.running = true
    imageCleanupDelay.restart()
  }

  // --- Images nothing points to anymore ---
  // An image leaves the history (aged out past historyLimit, deleted,
  // cleared) but its file stayed in clipboard-images forever. This removes
  // only files named the way capture.sh names them (sha256 + image
  // extension) that no entry references, and only once they're a few
  // minutes old: capture.sh writes the file just before the panel adds its
  // entry, and moves a fresh copy over a reused one, so a capture in flight
  // is never taken. Runs under the folder's .lock, like capture.sh and the
  // native clipboard's own cleanup.
  readonly property string _imageCleanupScript: [
    "cd -- \"$1\" 2>/dev/null || exit 0",
    "shift",
    "umask 077",
    "{ exec 9>.lock && flock -w 5 9; } 2>/dev/null || exit 0",
    "keep=\" $* \"",
    "for f in *; do",
    "  [[ $f =~ ^[0-9a-f]{64}\\.(png|jpg|webp|gif|bmp|tiff)$ ]] || continue",
    "  case \"$keep\" in *\" $f \"*) continue;; esac",
    "  [ -n \"$(find \"./$f\" -maxdepth 0 -type f -mmin +5 2>/dev/null)\" ] || continue",
    "  rm -f -- \"./$f\"",
    "done"
  ].join("\n")

  function cleanupImages() {
    if (!root._historyTrusted) return
    if (imageCleanupProc.running) { imageCleanupDelay.restart(); return }
    var keep = []
    var prefix = root.imageDir + "/"
    for (var i = 0; i < root.history.length; i++) {
      var e = root.history[i]
      if (e && e.type === "image" && String(e.path || "").indexOf(prefix) === 0)
        keep.push(String(e.path).slice(prefix.length))
    }
    imageCleanupProc.command = ["bash", "-c", root._imageCleanupScript, "_", root.imageDir].concat(keep)
    imageCleanupProc.running = true
  }

  Timer {
    id: imageCleanupDelay
    interval: 30000
    onTriggered: root.cleanupImages()
  }

  Process { id: imageCleanupProc }

  readonly property string _saveScript: [
    "umask 077",
    "mkdir -p -- \"$(dirname -- \"$1\")\" || exit 1",
    "tmp=$(mktemp -- \"$1.XXXXXX\") || exit 1",
    "head -c \"$2\" > \"$tmp\" && mv -f -- \"$tmp\" \"$1\" || { rm -f -- \"$tmp\"; exit 1; }"
  ].join("\n")

  function addClipboardEntry(entry) {
    var normalized = ClipboardHistory.normalizeEntry(entry)
    if (!normalized) return
    if (normalized.type === "text" && normalized.text.length > root.textMaxChars) return
    root.history = ClipboardHistory.addEntry(root.history, normalized, root.historyLimit)
    root.saveHistory()
  }

  function addClipboardJson(line) {
    root.addClipboardEntry(ClipboardHistory.parseEntryJson(line))
  }

  function removeRow(row) {
    root.history = ClipboardHistory.removeEntryAt(root.history, row.index)
    root.saveHistory()
  }

  function togglePin(row) {
    root.history = ClipboardHistory.togglePinned(root.history, row.index)
    root.saveHistory()
  }

  function pasteRow(row) {
    if (row.entryType === "image") {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-file", row.mime, row.path])
    } else if (row.fullText) {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-text", "--shift-insert", "--history-index", String(row.index)])
    }
    root.close()
  }

  function copyRow(row) {
    if (row.entryType === "image") {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-file", "--copy-only", row.mime, row.path])
    } else if (row.fullText) {
      Quickshell.execDetached([root.omarchyPath + "/bin/omarchy-clipboard-paste-text", "--copy-only", "--history-index", String(row.index)])
    }
    root.close()
  }

  readonly property string _previewCheckScript: [
    "p=\"$1\"",
    "size=$(stat -c%s -- \"$p\" 2>/dev/null) || exit 1",
    "[ \"$size\" -le \"$2\" ] || exit 1",
    // Only real image formats the capture keeps, told apart by their first
    // bytes, with the decoder named: left to guess, ImageMagick would hand a
    // PostScript/PDF/SVG copied as "image/png" to Ghostscript or an SVG
    // renderer.
    "[ -f \"$p\" ] || exit 1",
    "sig=$(head -c 12 -- \"$p\" | od -An -tx1 | tr -d ' \\n')",
    "case \"$sig\" in",
    "  89504e470d0a1a0a*) fmt=png;;",
    "  ffd8ff*) fmt=jpeg;;",
    "  474946383761*|474946383961*) fmt=gif;;",
    "  52494646????????57454250) fmt=webp;;",
    "  424d*) fmt=bmp;;",
    "  49492a00*|4d4d002a*) fmt=tiff;;",
    "  *) exit 1;;",
    "esac",
    "dims=$(timeout 5 identify -limit area 64MB -limit memory 64MB -limit map 64MB -format '%w %h' -- \"${fmt}:${p}[0]\" 2>/dev/null) || exit 1",
    "w=${dims%% *}",
    "h=${dims##* }",
    "case \"$w\" in ''|*[!0-9]*) exit 1;; esac",
    "case \"$h\" in ''|*[!0-9]*) exit 1;; esac",
    "[ \"$w\" -le \"$3\" ] && [ \"$h\" -le \"$3\" ]"
  ].join("\n")

  function _startPreviewCheck(path, generation) {
    previewCheckProcess.generation = generation
    previewCheckProcess.targetPath = path
    previewCheckProcess.command = ["bash", "-c", root._previewCheckScript, "_",
      path, String(root.previewMaxBytes), String(root.previewMaxDimension)]
    previewCheckProcess.running = true
  }

  function openPreview(path) {
    if (!path) return
    root._previewGeneration += 1
    var generation = root._previewGeneration
    // At most one check runs at a time, same reasoning as media's art
    // fetch: reassigning command/running on an already-running Process is
    // undefined here, so a second click while one is in flight replaces
    // the pending request instead of starting a second one.
    if (previewCheckProcess.running) {
      root._previewPendingPath = path
      root._previewPendingGeneration = generation
      return
    }
    root._startPreviewCheck(path, generation)
  }

  function closePreview() {
    // Bumping the generation means a check already in flight for the
    // preview being closed can't resurrect it once it lands.
    root._previewGeneration += 1
    root.previewPath = ""
    root._previewPendingPath = ""
  }

  function requestClearHistory() {
    if (!root.hasClearableHistory) return
    root.clearConfirmOpen = true
  }

  function confirmClearHistory() {
    root.history = ClipboardHistory.clearHistory(root.history)
    root.saveHistory()
    root.clearConfirmOpen = false
  }

  // The only path that scrolls the list. Hover must never come through here:
  // scrolling under a still mouse would select another row and start over.
  function revealSelection() {
    if (historyList) historyList.positionViewAtIndex(root.selectedIndex, ListView.Contiguous)
  }

  onOpenedChanged: {
    if (opened) {
      // The list survives closing the popup: bring it back to the selected row.
      Qt.callLater(root.revealSelection)
      // KeyboardPanel focuses `focusTarget` (the key catcher) through its own
      // Qt.callLater once the surface is mapped. Park the caret in the filter
      // one more turn later, otherwise the two calls race and the catcher wins
      // — that's why opening with the keyboard shortcut left nowhere to type.
      Qt.callLater(function() {
        Qt.callLater(function() {
          if (root.opened) filterField.forceActiveFocus()
        })
      })
      return
    }
    root.clearConfirmOpen = false
    root.closePreview()
    root.filterText = ""
    root.selectedIndex = 0
  }

  // Clamp the cursor to what is actually on screen: typing in the filter shrinks
  // the list, and the cursor must not be left pointing past the last row.
  onDisplayRowsChanged: root.selectedIndex = Math.max(0, Math.min(root.selectedIndex, root.displayRows.length - 1))
  // callLater: wait for the new model and the clamp above.
  onFilterTextChanged: Qt.callLater(root.revealSelection)

  function moveSelection(dx) {
    var count = root.displayRows.length
    if (count === 0) { root.selectedIndex = 0; return }
    var next = root.selectedIndex + dx
    // Wrap: the list is short and the shortcut opens it straight into the filter,
    // so hitting the end and having to walk back is pure friction.
    if (next < 0) next = count - 1
    else if (next >= count) next = 0
    root.selectedIndex = next
    root.revealSelection()
  }

  function pasteSelected() {
    if (root.displayRows.length === 0) return
    root.pasteRow(root.displayRows[Math.max(0, Math.min(root.selectedIndex, root.displayRows.length - 1))])
  }

  Component.onCompleted: initProc.running = true

  Process {
    id: saveProc
    property string pendingText: ""
    stdinEnabled: true
    onStarted: {
      write(pendingText)
      pendingText = ""
    }
    onExited: function(exitCode) {
      if (exitCode === 0) root._historyTrusted = true
      if (!root._saveQueued) return
      root._saveQueued = false
      root.saveHistory()
    }
  }

  FileView {
    id: historyFile
    path: root.historyPath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadHistory(text())
    onLoadFailed: root.loadHistory("[]", true)
    onFileChanged: reload()
  }

  // Reap watchers left behind by a previous shell instance, then start our
  // own. The pdeathsig on the watchers makes the kernel kill them whenever
  // the shell exits, however it exits, so no further lifecycle management.
  Process {
    id: initProc
    command: ["pkill", "-f", "wl-paste .*--watch .*/vinicgobbi\\.clipboard/capture\\.sh"]
    onExited: {
      currentProc.running = true
      textWatchProc.running = true
      imageWatchProc.running = true
    }
  }

  Process {
    id: currentProc
    command: [root.captureScript]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.addClipboardJson(text)
    }
  }

  Process {
    id: textWatchProc
    command: ["setpriv", "--pdeathsig", "TERM", "wl-paste", "--type", "text", "--watch", root.captureScript, "text"]
    onExited: watchRestartTimer.restart()
    stdout: SplitParser {
      onRead: function(data) { root.addClipboardJson(data) }
    }
  }

  Process {
    id: imageWatchProc
    command: ["setpriv", "--pdeathsig", "TERM", "wl-paste", "--type", "image/png", "--watch", root.captureScript, "image/png"]
    onExited: watchRestartTimer.restart()
    stdout: SplitParser {
      onRead: function(data) { root.addClipboardJson(data) }
    }
  }

  // A watcher that dies takes clipboard history with it, silently: copying still
  // works, the picker still opens, and the old entries are all still there, so
  // nothing recorded until the next shell reload. Bring it back instead.
  Timer {
    id: watchRestartTimer
    interval: 1000
    repeat: false
    onTriggered: {
      if (!textWatchProc.running) textWatchProc.running = true
      if (!imageWatchProc.running) imageWatchProc.running = true
    }
  }

  Process {
    id: previewCheckProcess
    property string targetPath: ""
    property int generation: 0
    onExited: function(exitCode) {
      // Only publish a result that's still the one currently wanted — the
      // preview (or the whole popup) may have been closed, or a different
      // row clicked, while this check was in flight.
      if (exitCode === 0 && generation === root._previewGeneration) root.previewPath = targetPath

      var pending = root._previewPendingPath
      var pendingGeneration = root._previewPendingGeneration
      root._previewPendingPath = ""
      if (pending) root._startPreviewCheck(pending, pendingGeneration)
    }
  }

  implicitWidth: 1
  implicitHeight: 1

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    // Grows past the list's own size while previewing an image, so there's
    // actually room to see what's in it instead of a postage stamp.
    contentWidth: panel.fittedContentWidth(root.previewPath !== "" ? Style.space(500) : Style.space(380))
    contentHeight: panel.fittedContentHeight(
      root.previewPath !== "" ? Style.space(500) : column.implicitHeight,
      root.previewPath !== "" ? Style.space(580) : Style.space(500))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: filterField.activeFocus
      onCloseRequested: {
        if (root.clearConfirmOpen) root.clearConfirmOpen = false
        else if (root.previewPath !== "") root.closePreview()
        else root.close()
      }

      Column {
        id: column
        width: parent.width
        spacing: Style.space(8)

        Item {
          width: parent.width
          height: Math.max(title.implicitHeight, clearButton.implicitHeight)

          Text {
            id: title
            text: "Clipboard"
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.heading
            font.bold: true
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }

          PanelActionButton {
            id: clearButton
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            iconText: "󰧧"
            tooltipText: "Clear history (keeps pinned)"
            foreground: root.foreground
            hoverColor: root.urgent
            enabled: root.hasClearableHistory
            onClicked: root.requestClearHistory()
          }
        }

        TextField {
          id: filterField
          width: parent.width
          placeholderText: "Filter…"
          foreground: root.foreground
          text: root.filterText
          onTextChanged: root.filterText = text
          // The key catcher is deliberately blocked while this field has focus,
          // so Escape, Enter and the arrows never reach it — handle them here,
          // otherwise the whole popup is mouse-only.
          Keys.onDownPressed: function(event) { root.moveSelection(1); event.accepted = true }
          Keys.onUpPressed: function(event) { root.moveSelection(-1); event.accepted = true }
          Keys.onEscapePressed: function(event) {
            if (root.filterText) root.filterText = ""
            else root.close()
            event.accepted = true
          }
          onAccepted: root.pasteSelected()
        }

        PanelSeparator {
          foreground: root.foreground
        }

        Text {
          visible: root.displayRows.length === 0
          width: parent.width
          text: root.filterText ? "No matches" : "No clipboard history yet"
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          horizontalAlignment: Text.AlignHCenter
        }

        ListView {
          id: historyList
          visible: root.displayRows.length > 0
          width: parent.width
          height: Math.min(contentHeight, Style.space(360))
          spacing: Style.space(4)
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height
          // currentIndex stays unbound: rows paint the cursor from
          // root.selectedIndex themselves. Bound to it, a hover that selected a
          // half-visible row scrolled it into view, which slid the next row
          // under a still mouse, which selected and scrolled again, so the list
          // ran away downward. Only revealSelection() scrolls now.

          ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

          model: root.displayRows

          delegate: HistoryRow {
            required property var modelData
            width: ListView.view.width
            entry: modelData
          }
        }
      }

      ConfirmDialog {
        anchors.fill: parent
        opened: root.clearConfirmOpen
        message: "Clear clipboard history? Pinned items are kept."
        confirmText: "Clear"
        onCanceled: root.clearConfirmOpen = false
        onConfirmed: root.confirmClearHistory()
      }

      // Inline image preview instead of a second popup window — a
      // PopupCard anchored off a row deep inside this already-popped-up
      // panel fought the outside-click/focus-grab handling of the panel
      // itself and could get stuck open with nothing rendered. This is
      // just another full-size layer over the same content, same as
      // ConfirmDialog above.
      Item {
        id: previewOverlay
        anchors.fill: parent
        visible: root.previewPath !== ""

        Rectangle {
          anchors.fill: parent
          color: Util.alpha(Commons.Color.background, 0.85)
        }

        MouseArea {
          anchors.fill: parent
          onClicked: root.closePreview()
        }

        BorderSurface {
          id: previewCard
          anchors.fill: parent
          anchors.margins: Style.space(12)
          color: Commons.Color.popups.background
          borderSpec: Border.flat(root.foreground, Style.normalBorderWidth)
          radius: Style.cornerRadius
          padding: Style.space(10)

          MouseArea { anchors.fill: parent; onClicked: {} }

          Image {
            anchors.fill: parent
            source: root.previewPath ? Util.fileUrl(root.previewPath) : ""
            fillMode: Image.PreserveAspectFit
            asynchronous: true
            cache: false
          }

          PanelActionButton {
            anchors.top: parent.top
            anchors.right: parent.right
            iconText: "󰅖"
            tooltipText: "Close"
            foreground: root.foreground
            onClicked: root.closePreview()
          }
        }
      }
    }
  }

  component HistoryRow: CursorSurface {
    id: rowItem
    required property var entry
    readonly property bool isImage: entry.entryType === "image" || (entry.entryType === "file" && entry.previewImage !== "")

    implicitHeight: Style.space(44)
    foreground: root.foreground
    bordered: true
    // The keyboard cursor is what paints the selected row; the pin has its own
    // button/icon, so it must not compete for the same highlight.
    current: rowItem.entry.pos === root.selectedIndex
    onHasCursorChanged: if (hasCursor) root.selectedIndex = rowItem.entry.pos

    MouseArea {
      anchors.fill: parent
      anchors.rightMargin: actions.width + Style.space(6)
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: rowItem.hasCursor = true
      onExited: rowItem.hasCursor = false
      onClicked: root.pasteRow(rowItem.entry)
    }

    Row {
      anchors.left: parent.left
      anchors.right: actions.left
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(8)

      Text {
        text: rowItem.isImage ? "󰥶" : "󰅍"
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        anchors.verticalCenter: parent.verticalCenter
      }

      Text {
        width: parent.width - Style.space(28)
        textFormat: Text.PlainText
        text: rowItem.entry.previewText
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
        anchors.verticalCenter: parent.verticalCenter
      }
    }

    Row {
      id: actions
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.rightMargin: Style.space(6)
      spacing: Style.space(4)

      PanelActionButton {
        size: Style.space(24)
        iconText: rowItem.entry.pinned ? "󰐃" : "󰤱"
        tooltipText: rowItem.entry.pinned ? "Unpin" : "Pin to top"
        foreground: rowItem.entry.pinned ? Commons.Color.accent : root.foreground
        anchors.verticalCenter: parent.verticalCenter
        onClicked: root.togglePin(rowItem.entry)
      }

      PanelActionButton {
        visible: rowItem.isImage
        size: Style.space(24)
        iconText: "󰛐"
        tooltipText: "Preview"
        foreground: root.foreground
        anchors.verticalCenter: parent.verticalCenter
        onClicked: root.openPreview(rowItem.entry.previewImage)
      }

      PanelActionButton {
        size: Style.space(24)
        iconText: "󰆏"
        tooltipText: "Copy"
        foreground: root.foreground
        anchors.verticalCenter: parent.verticalCenter
        onClicked: root.copyRow(rowItem.entry)
      }

      PanelActionButton {
        size: Style.space(24)
        iconText: "󰅖"
        tooltipText: "Delete"
        foreground: root.foreground
        hoverColor: root.urgent
        anchors.verticalCenter: parent.verticalCenter
        onClicked: root.removeRow(rowItem.entry)
      }
    }
  }
}
