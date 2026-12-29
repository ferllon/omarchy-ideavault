import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "ferllon.ideavault"
  ipcTarget: "ferllon.ideavault"

  // BarWidget parity properties injected by the bar host
  property string fixedEdge: "center"
  property bool inTraySection: false
  property bool underFullscreen: false
  readonly property bool vertical: bar ? bar.vertical : false

  // Preview-only state for `omarchy agent look plugin --set demo=...`
  // Values: "", "ideas", "detail", "vault-locked", "vault-unlocked", "settings"
  property string demo: ""

  implicitWidth: barButton.implicitWidth
  implicitHeight: barButton.implicitHeight

  readonly property color mutedText: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.62)
  readonly property color subtleText: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.78)

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // Signals to push fresh form values into TextField / TextArea controls without breaking bindings
  signal syncIdeaForm()
  signal syncVaultForm()
  signal syncVaultPasswordField()

  // ---- Paths & settings
  readonly property string scriptPath: {
    var url = String(Qt.resolvedUrl("scripts/ideavault.py"))
    return url.indexOf("file://") === 0 ? decodeURIComponent(url.slice(7)) : url
  }

  readonly property string configuredDir: String(setting("storageDir", "") || "")
  readonly property string configuredFile: String(setting("ideasFile", "") || "")
  readonly property int configuredAutoLock: {
    var v = setting("autoLockMinutes", 3)
    var n = Number(v)
    return isNaN(n) ? 3 : Math.max(0, Math.min(60, Math.floor(n)))
  }
  readonly property int clipboardClearSeconds: {
    var v = setting("clipboardClearSeconds", 25)
    var n = Number(v)
    return isNaN(n) ? 25 : Math.max(0, Math.min(300, Math.floor(n)))
  }

  property string activeStorageDir: ""
  property string homeDir: ""
  property string activeIdeasFile: "ideas.md"
  property int savedAutoLockMinutes: -1
  readonly property int effectiveAutoLockMinutes: savedAutoLockMinutes >= 0 ? savedAutoLockMinutes : configuredAutoLock

  // ---- Navigation & UI state
  // activeTab: "ideas" | "vault"
  property string activeTab: "ideas"
  // viewMode: "list" | "detail" | "edit" | "settings"
  property string viewMode: "list"
  property bool editingExisting: false

  // ---- Ideas state
  property var ideas: []
  property var mdFiles: []
  property string ideasSearch: ""
  property string selectedIdeaId: ""
  property string confirmDeleteIdeaId: ""

  readonly property var filteredIdeas: Model.filterItems(ideas, ideasSearch, ["title", "body"])
  readonly property var selectedIdea: {
    for (var i = 0; i < ideas.length; i++) {
      if (ideas[i].id === selectedIdeaId) return ideas[i]
    }
    return null
  }

  // ---- Vault state (decrypted data lives only in memory while unlocked)
  property bool vaultExists: false
  property bool vaultUnlocked: false
  property string vaultPin: ""
  property var vaultEntries: []
  property string vaultSearch: ""
  property string selectedVaultId: ""
  property string confirmDeleteVaultId: ""
  property string vaultError: ""
  property bool vaultPasswordRevealed: false
  property int vaultLockRemainingSeconds: 0
  property int vaultUnlockToken: 0

  readonly property var filteredVaultEntries: Model.filterItems(vaultEntries, vaultSearch, ["title", "username", "url", "notes"])
  readonly property var selectedVaultEntry: {
    for (var i = 0; i < vaultEntries.length; i++) {
      if (vaultEntries[i].id === selectedVaultId) return vaultEntries[i]
    }
    return null
  }

  // ---- Native file/folder picker state
  property bool pickingExternal: false
  property string pickerStdout: ""

  // ---- Status / toast feedback
  property string bannerText: ""
  property bool bannerIsError: false
  property string copiedFieldKey: ""

  // ---- Editor form state
  property string editIdeaId: ""
  property string editIdeaTitle: ""
  property string editIdeaBody: ""

  property string editVaultId: ""
  property string editVaultTitle: ""
  property string editVaultUsername: ""
  property string editVaultUrl: ""
  property string editVaultPassword: ""
  property string editVaultNotes: ""
  property bool editVaultPasswordRevealed: false

  // ---- Deadlock-proof backend request queue (stdin JSON, never argv)
  property var requestQueue: []
  property bool backendBusy: false
  property string backendStdout: ""

  function callBackend(payload, callback) {
    if (demo !== "") return
    var req = Object.assign({}, payload)
    if (req.storageDir === undefined) {
      req.storageDir = activeStorageDir !== "" ? activeStorageDir : configuredDir
    }
    if (req.ideasFile === undefined) {
      req.ideasFile = activeIdeasFile !== "" ? activeIdeasFile : configuredFile
    }
    requestQueue.push({ payload: req, callback: callback || null })
    drainQueue()
  }

  function drainQueue() {
    if (backendBusy || backendProc.running || requestQueue.length === 0) return
    var next = requestQueue.shift()
    backendBusy = true
    backendStdout = ""
    backendProc.pendingCallback = next.callback
    backendProc.payload = JSON.stringify(next.payload)
    backendProc.command = ["python3", root.scriptPath]
    backendProc.stdinEnabled = true
    backendWatchdog.restart()
    backendProc.running = true
  }

  function finishBackend(res) {
    backendWatchdog.stop()
    var cb = backendProc.pendingCallback
    backendProc.pendingCallback = null
    backendBusy = false
    if (cb) cb(res)
    Qt.callLater(root.drainQueue)
  }

  Timer {
    id: backendWatchdog
    interval: 12000
    onTriggered: {
      if (!root.backendBusy) return
      if (backendProc.running) backendProc.running = false
      root.finishBackend({ ok: false, code: "timeout", error: "Backend operation timed out" })
    }
  }

  Process {
    id: backendProc
    property string payload: ""
    property var pendingCallback: null

    onStarted: {
      if (stdinEnabled) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }

    stdout: StdioCollector {
      onStreamFinished: root.backendStdout = text
    }

    // Complete ONLY after the process has fully exited so `running` is false
    // before the next queued request starts.
    onExited: function(exitCode) {
      if (!root.backendBusy) return
      var raw = root.backendStdout
      root.backendStdout = ""
      var res = { ok: false, code: "exit_error", error: "Backend exited with code " + exitCode }
      if (raw && raw.trim() !== "") {
        try {
          res = JSON.parse(raw)
        } catch (e) {
          res = { ok: false, code: "parse_error", error: String(e) }
        }
      }
      root.finishBackend(res)
    }

    onRunningChanged: {
      if (!running && !root.backendBusy && root.requestQueue.length > 0) {
        Qt.callLater(root.drainQueue)
      }
    }
  }

  // Dedicated process for native XDG FileChooser dialog (Folio) so browsing
  // never times out or blocks normal backend saves.
  Process {
    id: pickerProc
    property string payload: ""

    onStarted: {
      if (stdinEnabled) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }

    stdout: StdioCollector {
      onStreamFinished: root.pickerStdout = text
    }

    onExited: function(exitCode) {
      var raw = root.pickerStdout
      root.pickerStdout = ""
      root.pickingExternal = false
      if (!raw || raw.trim() === "") return
      var res = null
      try {
        res = JSON.parse(raw)
      } catch (e) {
        root.showBanner(String(e), true)
        return
      }
      if (!res.ok) {
        root.showBanner(res.error || "Failed to open file manager", true)
        return
      }
      if (res.cancelled) return
      var dirChanged = root.activeStorageDir !== "" && root.activeStorageDir !== res.storageDir
      root.activeStorageDir = res.storageDir || root.activeStorageDir
      root.homeDir = res.home || root.homeDir
      root.activeIdeasFile = res.ideasFile || "ideas.md"
      root.mdFiles = res.mdFiles || []
      root.vaultExists = res.vaultExists === true
      root.ideas = Model.parseIdeasMarkdown(res.content || "", root.activeIdeasFile.replace(/\.md$/i, ""))
      root.selectedIdeaId = ""
      if (dirChanged) {
        root.vaultUnlockToken += 1
        if (root.vaultUnlocked) root.lockVault()
      }
      root.showBanner(strings.t("settings.saved"), false)
    }
  }

  // ---- Auto-lock timer (runs ONLY while vault is unlocked and timeout > 0)
  Timer {
    id: autoLockTimer
    interval: 1000
    repeat: true
    running: root.vaultUnlocked && root.effectiveAutoLockMinutes > 0 && root.demo === ""
    onTriggered: {
      if (root.vaultLockRemainingSeconds <= 1) {
        root.lockVault()
      } else {
        root.vaultLockRemainingSeconds -= 1
      }
    }
  }

  Timer {
    id: bannerTimer
    interval: 2600
    onTriggered: {
      root.bannerText = ""
      root.bannerIsError = false
    }
  }

  Timer {
    id: copiedFieldTimer
    interval: 1800
    onTriggered: root.copiedFieldKey = ""
  }

  function showBanner(msg, isError) {
    bannerText = String(msg || "")
    bannerIsError = isError === true
    if (bannerText !== "") bannerTimer.restart()
  }

  function touchVaultActivity() {
    if (!vaultUnlocked) return
    if (effectiveAutoLockMinutes > 0) {
      vaultLockRemainingSeconds = effectiveAutoLockMinutes * 60
    } else {
      vaultLockRemainingSeconds = 0
    }
  }

  function lockVault() {
    vaultUnlockToken += 1
    vaultUnlocked = false
    vaultPin = ""
    vaultEntries = []
    selectedVaultId = ""
    confirmDeleteVaultId = ""
    vaultPasswordRevealed = false
    vaultError = ""
    vaultLockRemainingSeconds = 0
    editVaultId = ""
    editVaultTitle = ""
    editVaultUsername = ""
    editVaultUrl = ""
    editVaultPassword = ""
    editVaultNotes = ""
    editVaultPasswordRevealed = false
    if (activeTab === "vault" && viewMode !== "settings") {
      viewMode = "list"
    }
  }

  // ---- Data operations
  function loadStatus(overrideDir, overrideFile) {
    var payload = { action: "status" }
    if (overrideDir !== undefined) payload.storageDir = overrideDir
    if (overrideFile !== undefined) payload.ideasFile = overrideFile
    callBackend(payload, function(res) {
      if (!res.ok) {
        showBanner(res.error || "Failed to load IdeaVault", true)
        return
      }
      var dirChanged = activeStorageDir !== "" && activeStorageDir !== res.storageDir
      activeStorageDir = res.storageDir || ""
      homeDir = res.home || ""
      activeIdeasFile = res.ideasFile || "ideas.md"
      mdFiles = res.mdFiles || []
      vaultExists = res.vaultExists === true
      if (res.autoLockMinutes !== undefined && res.autoLockMinutes !== null) {
        savedAutoLockMinutes = Number(res.autoLockMinutes)
      }
      ideas = Model.parseIdeasMarkdown(res.content || "", activeIdeasFile.replace(/\.md$/i, ""))
      if (dirChanged) {
        vaultUnlockToken += 1
        if (vaultUnlocked) lockVault()
      }
    })
  }

  function persistIdeas(nextIdeas, onDone) {
    var serialized = Model.serializeIdeasMarkdown(nextIdeas)
    callBackend({ action: "save_ideas", content: serialized }, function(res) {
      if (!res.ok) {
        showBanner(res.error || "Failed to save ideas", true)
        return
      }
      ideas = nextIdeas
      mdFiles = res.mdFiles || mdFiles
      if (onDone) onDone()
    })
  }

  function startNewIdea() {
    activeTab = "ideas"
    editingExisting = false
    editIdeaId = ""
    editIdeaTitle = ""
    editIdeaBody = ""
    confirmDeleteIdeaId = ""
    viewMode = "edit"
    Qt.callLater(function() { root.syncIdeaForm() })
  }

  function startEditIdea(idea) {
    if (!idea) return
    activeTab = "ideas"
    editingExisting = true
    editIdeaId = idea.id
    editIdeaTitle = idea.title
    editIdeaBody = idea.body
    confirmDeleteIdeaId = ""
    viewMode = "edit"
    Qt.callLater(function() { root.syncIdeaForm() })
  }

  function saveCurrentIdea(liveTitle, liveBody) {
    if (liveTitle !== undefined) editIdeaTitle = String(liveTitle)
    if (liveBody !== undefined) editIdeaBody = String(liveBody)
    var title = editIdeaTitle.trim()
    if (title === "") {
      title = editIdeaBody.trim().split("\n")[0] || "Untitled"
      title = Model.clampString(title.replace(/^#+\s*/, ""), 60)
    }
    var now = Model.nowIso()
    var next = ideas.slice()
    var savedId = editIdeaId
    if (editingExisting && editIdeaId !== "") {
      var found = false
      for (var i = 0; i < next.length; i++) {
        if (next[i].id === editIdeaId) {
          next[i] = {
            id: next[i].id,
            title: title,
            body: editIdeaBody,
            createdAt: next[i].createdAt || now,
            updatedAt: now,
            hasCode: Model.hasFencedCode(editIdeaBody)
          }
          found = true
          break
        }
      }
      if (!found) {
        savedId = Model.makeId("idea")
        next.unshift({
          id: savedId,
          title: title,
          body: editIdeaBody,
          createdAt: now,
          updatedAt: now,
          hasCode: Model.hasFencedCode(editIdeaBody)
        })
      }
    } else {
      savedId = Model.makeId("idea")
      next.unshift({
        id: savedId,
        title: title,
        body: editIdeaBody,
        createdAt: now,
        updatedAt: now,
        hasCode: Model.hasFencedCode(editIdeaBody)
      })
    }
    if (demo !== "") {
      ideas = next
      selectedIdeaId = savedId
      viewMode = "detail"
      showBanner(strings.t("action.saved"), false)
      return
    }
    persistIdeas(next, function() {
      selectedIdeaId = savedId
      viewMode = "detail"
      showBanner(strings.t("action.saved"), false)
    })
  }

  function deleteIdea(id) {
    var next = ideas.filter(function(item) { return item.id !== id })
    confirmDeleteIdeaId = ""
    if (demo !== "") {
      ideas = next
      if (selectedIdeaId === id) { selectedIdeaId = ""; viewMode = "list" }
      return
    }
    persistIdeas(next, function() {
      if (selectedIdeaId === id) {
        selectedIdeaId = ""
        viewMode = "list"
      }
    })
  }

  // ---- Vault operations
  function initVault(pin, confirmPin) {
    vaultError = ""
    if (pin.length < 4) {
      vaultError = strings.t("vault.error.pinShort")
      return
    }
    if (pin !== confirmPin) {
      vaultError = strings.t("vault.error.pinMismatch")
      return
    }
    vaultUnlockToken += 1
    var reqToken = vaultUnlockToken
    var reqDir = activeStorageDir !== "" ? activeStorageDir : configuredDir
    callBackend({ action: "vault_init", pin: pin }, function(res) {
      if (!res.ok) {
        if (reqToken === vaultUnlockToken && opened) {
          vaultError = res.error || "Failed to create vault"
        }
        return
      }
      var currentDir = activeStorageDir !== "" ? activeStorageDir : configuredDir
      if (currentDir === reqDir) {
        vaultExists = true
      }
      // Discard pending unlock if the panel closed, locked, or started a newer request
      if (reqToken !== vaultUnlockToken || !opened) {
        return
      }
      vaultPin = pin
      vaultEntries = []
      vaultUnlocked = true
      touchVaultActivity()
      viewMode = "list"
    })
  }

  function unlockVault(pin) {
    vaultError = ""
    if (pin.length < 4) {
      vaultError = strings.t("vault.error.pinShort")
      return
    }
    vaultUnlockToken += 1
    var reqToken = vaultUnlockToken
    callBackend({ action: "vault_unlock", pin: pin }, function(res) {
      // Discard pending unlock result if the panel closed, locked, or switched folder
      if (reqToken !== vaultUnlockToken || !opened) {
        return
      }
      if (!res.ok) {
        vaultError = res.code === "wrong_pin" ? strings.t("vault.error.wrongPin") : (res.error || strings.t("vault.error.wrongPin"))
        return
      }
      vaultPin = pin
      vaultEntries = (res.entries || []).map(Model.normalizeVaultEntry)
      vaultUnlocked = true
      touchVaultActivity()
      viewMode = "list"
    })
  }

  function persistVault(nextEntries, onDone) {
    if (!vaultUnlocked || vaultPin === "") return
    var reqToken = vaultUnlockToken
    touchVaultActivity()
    callBackend({ action: "vault_save", pin: vaultPin, entries: nextEntries }, function(res) {
      if (!res.ok) {
        showBanner(res.error || "Failed to save vault", true)
        return
      }
      vaultExists = true
      if (!vaultUnlocked || reqToken !== vaultUnlockToken) return
      vaultEntries = nextEntries
      if (onDone) onDone()
    })
  }

  function startNewVaultEntry() {
    if (!vaultUnlocked) return
    touchVaultActivity()
    activeTab = "vault"
    editingExisting = false
    editVaultId = ""
    editVaultTitle = ""
    editVaultUsername = ""
    editVaultUrl = ""
    editVaultPassword = ""
    editVaultNotes = ""
    editVaultPasswordRevealed = false
    confirmDeleteVaultId = ""
    viewMode = "edit"
    Qt.callLater(function() { root.syncVaultForm() })
  }

  function startEditVaultEntry(entry) {
    if (!vaultUnlocked || !entry) return
    touchVaultActivity()
    activeTab = "vault"
    editingExisting = true
    editVaultId = entry.id
    editVaultTitle = entry.title
    editVaultUsername = entry.username
    editVaultUrl = entry.url
    editVaultPassword = entry.password
    editVaultNotes = entry.notes
    editVaultPasswordRevealed = false
    confirmDeleteVaultId = ""
    viewMode = "edit"
    Qt.callLater(function() { root.syncVaultForm() })
  }

  function saveCurrentVaultEntry(liveTitle, liveUser, liveUrl, livePass, liveNotes) {
    if (!vaultUnlocked) return
    touchVaultActivity()
    if (liveTitle !== undefined) editVaultTitle = String(liveTitle)
    if (liveUser !== undefined) editVaultUsername = String(liveUser)
    if (liveUrl !== undefined) editVaultUrl = String(liveUrl)
    if (livePass !== undefined) editVaultPassword = String(livePass)
    if (liveNotes !== undefined) editVaultNotes = String(liveNotes)

    var now = Model.nowIso()
    var title = editVaultTitle.trim() || editVaultUrl.trim() || editVaultUsername.trim() || "Untitled"
    var next = vaultEntries.slice()
    var savedId = editVaultId
    if (editingExisting && editVaultId !== "") {
      var found = false
      for (var i = 0; i < next.length; i++) {
        if (next[i].id === editVaultId) {
          next[i] = Model.normalizeVaultEntry({
            id: next[i].id,
            title: title,
            username: editVaultUsername,
            url: editVaultUrl,
            password: editVaultPassword,
            notes: editVaultNotes,
            createdAt: next[i].createdAt || now,
            updatedAt: now
          })
          found = true
          break
        }
      }
      if (!found) {
        savedId = Model.makeId("vault")
        next.unshift(Model.normalizeVaultEntry({
          id: savedId,
          title: title,
          username: editVaultUsername,
          url: editVaultUrl,
          password: editVaultPassword,
          notes: editVaultNotes,
          createdAt: now,
          updatedAt: now
        }))
      }
    } else {
      savedId = Model.makeId("vault")
      next.unshift(Model.normalizeVaultEntry({
        id: savedId,
        title: title,
        username: editVaultUsername,
        url: editVaultUrl,
        password: editVaultPassword,
        notes: editVaultNotes,
        createdAt: now,
        updatedAt: now
      }))
    }
    if (demo !== "") {
      vaultEntries = next
      selectedVaultId = savedId
      viewMode = "detail"
      showBanner(strings.t("action.saved"), false)
      return
    }
    persistVault(next, function() {
      selectedVaultId = savedId
      vaultPasswordRevealed = false
      viewMode = "detail"
      showBanner(strings.t("action.saved"), false)
    })
  }

  function deleteVaultEntry(id) {
    if (!vaultUnlocked) return
    touchVaultActivity()
    var next = vaultEntries.filter(function(item) { return item.id !== id })
    confirmDeleteVaultId = ""
    if (demo !== "") {
      vaultEntries = next
      if (selectedVaultId === id) { selectedVaultId = ""; viewMode = "list" }
      return
    }
    persistVault(next, function() {
      if (selectedVaultId === id) {
        selectedVaultId = ""
        viewMode = "list"
      }
    })
  }

  function generatePassword() {
    touchVaultActivity()
    callBackend({ action: "generate_password", length: 20 }, function(res) {
      if (res.ok && res.password) {
        editVaultPassword = res.password
        editVaultPasswordRevealed = true
        root.syncVaultPasswordField()
      }
    })
  }

  function changeVaultPin(currentPin, newPin, confirmPin, onSuccess) {
    if (newPin.length < 4) {
      showBanner(strings.t("vault.error.pinShort"), true)
      return
    }
    if (newPin !== confirmPin) {
      showBanner(strings.t("vault.error.pinMismatch"), true)
      return
    }
    callBackend({ action: "vault_change_pin", currentPin: currentPin, newPin: newPin }, function(res) {
      if (!res.ok) {
        showBanner(res.code === "wrong_pin" ? strings.t("vault.error.wrongPin") : (res.error || "Failed to change PIN"), true)
        return
      }
      if (vaultUnlocked && vaultPin === currentPin) {
        vaultPin = newPin
        touchVaultActivity()
      }
      showBanner(strings.t("settings.pinChanged"), false)
      if (onSuccess) onSuccess()
    })
  }

  function copyText(text, sensitive, fieldKey) {
    if (sensitive) touchVaultActivity()
    if (demo !== "") {
      if (fieldKey) {
        copiedFieldKey = fieldKey
        copiedFieldTimer.restart()
      }
      showBanner(sensitive ? strings.t("action.copiedSensitive").arg(clipboardClearSeconds) : strings.t("action.copied"), false)
      return
    }
    callBackend({
      action: "copy",
      text: text,
      sensitive: sensitive === true,
      clearAfter: sensitive ? clipboardClearSeconds : 0
    }, function(res) {
      if (!res.ok) {
        showBanner(res.error || "Copy failed", true)
        return
      }
      if (fieldKey) {
        copiedFieldKey = fieldKey
        copiedFieldTimer.restart()
      }
      if (sensitive && clipboardClearSeconds > 0) {
        showBanner(strings.t("action.copiedSensitive").arg(clipboardClearSeconds), false)
      } else {
        showBanner(strings.t("action.copied"), false)
      }
    })
  }

  // ---- Storage settings helpers
  function pickNativeFolder() {
    if (pickerProc.running || demo !== "") return
    pickingExternal = true
    pickerStdout = ""
    pickerProc.payload = JSON.stringify({
      action: "pick_folder",
      storageDir: activeStorageDir !== "" ? activeStorageDir : configuredDir,
      title: strings.t("settings.pickFolderTitle")
    })
    pickerProc.command = ["python3", root.scriptPath]
    pickerProc.stdinEnabled = true
    pickerProc.running = true
  }

  function pickNativeFile() {
    if (pickerProc.running || demo !== "") return
    pickingExternal = true
    pickerStdout = ""
    pickerProc.payload = JSON.stringify({
      action: "pick_file",
      storageDir: activeStorageDir !== "" ? activeStorageDir : configuredDir,
      title: strings.t("settings.pickFileTitle")
    })
    pickerProc.command = ["python3", root.scriptPath]
    pickerProc.stdinEnabled = true
    pickerProc.running = true
  }

  function applyStorageDir(dirPath) {
    callBackend({ action: "set_config", storageDir: dirPath }, function(res) {
      if (!res.ok) {
        showBanner(res.error || "Failed to switch folder", true)
        return
      }
      var dirChanged = activeStorageDir !== res.storageDir
      activeStorageDir = res.storageDir
      activeIdeasFile = res.ideasFile
      mdFiles = res.mdFiles || []
      vaultExists = res.vaultExists === true
      ideas = Model.parseIdeasMarkdown(res.content || "", activeIdeasFile.replace(/\.md$/i, ""))
      selectedIdeaId = ""
      if (dirChanged) {
        vaultUnlockToken += 1
        if (vaultUnlocked) lockVault()
      }
      showBanner(strings.t("settings.saved"), false)
    })
  }

  function selectIdeasFile(filename) {
    callBackend({ action: "set_config", storageDir: activeStorageDir, ideasFile: filename }, function(res) {
      if (!res.ok) {
        showBanner(res.error || "Failed to open file", true)
        return
      }
      activeIdeasFile = res.ideasFile
      mdFiles = res.mdFiles || []
      ideas = Model.parseIdeasMarkdown(res.content || "", activeIdeasFile.replace(/\.md$/i, ""))
      selectedIdeaId = ""
      activeTab = "ideas"
      viewMode = "list"
      showBanner(strings.t("settings.saved"), false)
    })
  }

  function setAutoLockMinutes(minutes) {
    callBackend({ action: "set_config", autoLockMinutes: minutes }, function(res) {
      if (!res.ok) return
      savedAutoLockMinutes = minutes
      if (vaultUnlocked) touchVaultActivity()
    })
  }

  function openStorageFolderExternal() {
    callBackend({ action: "open_folder" }, function(res) {
      if (!res.ok) showBanner(res.error || "Failed to open folder", true)
    })
  }

  // Helper to insert a ready-to-type ```\n\n``` Markdown code block directly into a TextArea
  function insertCodeTemplateInto(textArea) {
    if (!textArea) return
    var start = textArea.selectionStart
    var end = textArea.selectionEnd
    var selected = textArea.selectedText || ""
    var before = textArea.text.slice(0, start)
    var needsLeadingBreak = before.length > 0 && before.slice(-1) !== "\n"
    var lead = needsLeadingBreak ? "\n\n" : (before.length > 0 && before.slice(-2) !== "\n\n" ? "\n" : "")

    if (selected !== "") {
      var wrapped = lead + "```\n" + selected + "\n```\n"
      textArea.remove(start, end)
      textArea.insert(start, wrapped)
      textArea.cursorPosition = start + wrapped.length
    } else {
      var snippet = lead + "```\n\n```"
      textArea.insert(start, snippet)
      // Place cursor on the empty line right inside ``` ... ```
      textArea.cursorPosition = start + lead.length + 4
    }
    textArea.forceActiveFocus()
  }

  // ---- Demo seeding for `omarchy agent look plugin`
  function applyDemoState() {
    if (demo === "") return
    homeDir = "/home/user"
    activeStorageDir = "/home/user/Documents/IdeaVault"
    activeIdeasFile = "ideas.md"
    mdFiles = ["ideas.md", "work-snippets.md"]
    vaultExists = true
    ideas = [
      {
        id: "demo-1",
        title: "SMTP Relay Quick Config",
        body: "Use port 587 with STARTTLS for transactional notifications.\n\n```env\nSMTP_HOST=smtp.mailgun.org\nSMTP_PORT=587\nSMTP_TLS=starttls\n```\n\n- Test with staging credentials first\n- Rotate key quarterly",
        createdAt: "2026-12-28T10:00:00Z",
        updatedAt: "2026-12-28T10:00:00Z",
        hasCode: true
      },
      {
        id: "demo-2",
        title: "Offline Backup Automation",
        body: "Sync IdeaVault folder nightly via rsync to NAS.\n\n```bash\nrsync -av ~/Documents/IdeaVault/ nas:/backups/ideavault/\n```",
        createdAt: "2026-12-27T18:30:00Z",
        updatedAt: "2026-12-27T18:30:00Z",
        hasCode: true
      },
      {
        id: "demo-3",
        title: "Keyboard-first Invoice Generator",
        body: "Minimal CLI tool to turn a YAML project sheet into a clean PDF invoice.",
        createdAt: "2026-12-26T09:15:00Z",
        updatedAt: "2026-12-26T09:15:00Z",
        hasCode: false
      }
    ]
    vaultEntries = [
      Model.normalizeVaultEntry({
        id: "dv-1",
        title: "SMTP Production",
        username: "noreply@acme.dev",
        url: "smtp.postmarkapp.com:587",
        password: "demo-super-secret-token",
        notes: "Relay configuration snippet:\n\n```env\nSMTP_USER=noreply@acme.dev\nSMTP_PORT=587\n```"
      }),
      Model.normalizeVaultEntry({
        id: "dv-2",
        title: "Postgres Staging",
        username: "app_staging",
        url: "db.staging.internal:5432",
        password: "another-secret-value",
        notes: ""
      })
    ]

    if (demo === "ideas") {
      activeTab = "ideas"; viewMode = "list"; vaultUnlocked = false
    } else if (demo === "detail") {
      activeTab = "ideas"; selectedIdeaId = "demo-1"; viewMode = "detail"; vaultUnlocked = false
    } else if (demo === "vault-locked") {
      activeTab = "vault"; viewMode = "list"; vaultUnlocked = false
    } else if (demo === "vault-unlocked") {
      activeTab = "vault"; selectedVaultId = "dv-1"; viewMode = "detail"; vaultUnlocked = true; vaultLockRemainingSeconds = 165
    } else if (demo === "settings") {
      activeTab = "ideas"; viewMode = "settings"; vaultUnlocked = false
    }
    open()
  }

  onDemoChanged: applyDemoState()

  onOpenedChanged: {
    if (opened) {
      modalWindow.everOpened = true
      if (demo === "") {
        loadStatus()
      }
      if (vaultUnlocked) touchVaultActivity()
    } else {
      confirmDeleteIdeaId = ""
      confirmDeleteVaultId = ""
      vaultUnlockToken += 1
      if (vaultUnlocked && effectiveAutoLockMinutes === 0 && demo === "") {
        lockVault()
      }
    }
  }

  Component.onCompleted: {
    if (demo !== "") applyDemoState()
    else loadStatus()
  }

  // ---- Bar button
  BarIconButton {
    id: barButton
    anchors.fill: parent
    bar: root.bar
    slotSize: Commons.Style.bar.statusSlot
    text: root.vaultUnlocked ? "󰛩" : "󰌶"
    active: root.vaultUnlocked
    tooltipText: {
      var countStr = strings.tn("count.ideas", root.ideas.length).arg(Commons.I18n.formatNumber(root.ideas.length))
      var raw = root.vaultUnlocked
        ? strings.t("tooltip.unlocked").arg(countStr)
        : strings.t("tooltip.locked").arg(countStr)
      return Model.neutralizeMarkup(raw)
    }
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) {
        if (root.vaultUnlocked) root.lockVault()
        else { root.open(); root.viewMode = "settings" }
      } else {
        root.toggle()
      }
    }
  }

  // ---- Centered Screen Modal (OverlayWindow)
  OverlayWindow {
    id: modalWindow
    property bool everOpened: false
    property alias content: modalContentComponent

    // Temporarily yield overlay while the native file manager (Folio) picker is open
    shown: root.opened && !root.pickingExternal
    WlrLayershell.namespace: "omarchy-ideavault-modal"

    // Backdrop scrim: clicking outside the modal closes it cleanly
    Rectangle {
      anchors.fill: parent
      color: Commons.Color.menu.scrim

      MouseArea {
        anchors.fill: parent
        onClicked: root.close()
      }
    }

    BorderSurface {
      id: modalCard
      readonly property int cardPadding: Commons.Style.spacing.popupPadding + Commons.Style.space(4)
      readonly property real maxModalW: Math.max(Commons.Style.space(320), modalWindow.width - Commons.Style.space(48))
      readonly property real maxModalH: Math.max(Commons.Style.space(280), modalWindow.height - Commons.Style.space(64))
      readonly property real desiredH: modalLoader.item
        ? modalLoader.item.implicitHeight + contentTopInset + contentBottomInset
        : Commons.Style.space(340)

      anchors.centerIn: parent
      width: Math.round(Math.min(maxModalW, Commons.Style.space(540)))
      height: Math.round(Math.min(maxModalH, Math.max(Commons.Style.space(300), desiredH)))
      radius: Commons.Style.cornerRadius
      color: Commons.Color.popups.background
      borderSpec: Commons.Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Commons.Style.space(2)))
      padding: cardPadding
      clip: true

      // Swallow clicks inside the modal card so they never close it
      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
      }

      Loader {
        id: modalLoader
        anchors.fill: parent
        anchors.topMargin: modalCard.contentTopInset
        anchors.bottomMargin: modalCard.contentBottomInset
        anchors.leftMargin: modalCard.contentLeftInset
        anchors.rightMargin: modalCard.contentRightInset
        active: modalWindow.everOpened
        focus: true
        sourceComponent: modalContentComponent
        onLoaded: if (root.opened && item) item.forceActiveFocus()
      }
    }
  }

  Component {
    id: modalContentComponent

    Item {
      id: bodyRoot
      implicitHeight: mainCol.implicitHeight
      clip: true
      focus: true

      Keys.onEscapePressed: function(event) {
        if (root.viewMode !== "list") {
          root.viewMode = "list"
          event.accepted = true
        } else {
          root.close()
          event.accepted = true
        }
      }

      Connections {
        target: root
        function onSyncIdeaForm() {
          ideaTitleInput.text = root.editIdeaTitle
          ideaBodyInput.text = root.editIdeaBody
          ideaTitleInput.forceActiveFocus()
        }
        function onSyncVaultForm() {
          vaultTitleInput.text = root.editVaultTitle
          vaultUserInput.text = root.editVaultUsername
          vaultUrlInput.text = root.editVaultUrl
          vaultPassInput.text = root.editVaultPassword
          vaultNotesInput.text = root.editVaultNotes
          vaultTitleInput.forceActiveFocus()
        }
        function onSyncVaultPasswordField() {
          vaultPassInput.text = root.editVaultPassword
        }
      }

      Column {
        id: mainCol
        width: parent.width
        bottomPadding: Commons.Style.space(4)
        spacing: Commons.Style.space(10)

        // ---- Top Header (Tabs + Action buttons)
        Item {
          width: parent.width
          height: Math.max(tabsRow.implicitHeight, headerActions.implicitHeight)

          Row {
            id: tabsRow
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: Commons.Style.space(4)

            Button {
              bordered: true
              selected: root.activeTab === "ideas" && root.viewMode !== "settings"
              iconText: "󰌶"
              text: strings.t("tab.ideas")
              horizontalPadding: Commons.Style.space(10)
              verticalPadding: Commons.Style.space(4)
              onClicked: {
                root.activeTab = "ideas"
                root.viewMode = "list"
              }
            }

            Button {
              bordered: true
              selected: root.activeTab === "vault" && root.viewMode !== "settings"
              iconText: root.vaultUnlocked ? "󰍀" : "󰍁"
              text: strings.t("tab.vault")
              horizontalPadding: Commons.Style.space(10)
              verticalPadding: Commons.Style.space(4)
              onClicked: {
                root.activeTab = "vault"
                root.viewMode = "list"
                root.vaultError = ""
                if (root.vaultUnlocked) root.touchVaultActivity()
              }
            }
          }

          Row {
            id: headerActions
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Commons.Style.space(4)

            Button {
              visible: root.viewMode !== "edit" && root.viewMode !== "settings"
                && (root.activeTab === "ideas" || root.vaultUnlocked)
              bordered: true
              iconText: "󰐕"
              text: strings.t("action.new")
              horizontalPadding: Commons.Style.space(8)
              verticalPadding: Commons.Style.space(4)
              onClicked: {
                if (root.activeTab === "ideas") root.startNewIdea()
                else root.startNewVaultEntry()
              }
            }

            Button {
              visible: root.vaultUnlocked
              bordered: true
              iconText: "󰍁"
              tooltipText: Model.neutralizeMarkup(strings.t("action.lock"))
              horizontalPadding: Commons.Style.space(7)
              verticalPadding: Commons.Style.space(4)
              onClicked: root.lockVault()
            }

            Button {
              bordered: true
              selected: root.viewMode === "settings"
              iconText: "󰢻"
              tooltipText: Model.neutralizeMarkup(strings.t("settings.title"))
              horizontalPadding: Commons.Style.space(7)
              verticalPadding: Commons.Style.space(4)
              onClicked: {
                if (root.viewMode === "settings") {
                  root.viewMode = "list"
                } else {
                  root.viewMode = "settings"
                }
              }
            }

            Button {
              bordered: true
              iconText: "󰅖"
              tooltipText: Model.neutralizeMarkup(strings.t("action.close"))
              horizontalPadding: Commons.Style.space(7)
              verticalPadding: Commons.Style.space(4)
              onClicked: root.close()
            }
          }
        }

        // ---- Inline Toast Banner
        Rectangle {
          visible: root.bannerText !== ""
          width: parent.width
          height: visible ? bannerLabel.implicitHeight + Commons.Style.space(10) : 0
          radius: Commons.Style.cornerRadius
          color: root.bannerIsError
            ? Qt.rgba(Commons.Color.urgent.r, Commons.Color.urgent.g, Commons.Color.urgent.b, 0.18)
            : Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.16)
          border.width: 1
          border.color: root.bannerIsError ? Commons.Color.urgent : Commons.Color.accent

          PlainText {
            id: bannerLabel
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Commons.Style.space(8)
            text: root.bannerText
            font.pixelSize: Commons.Style.font.caption
            color: root.bannerIsError ? Commons.Color.urgent : Commons.Color.popups.text
            wrapMode: Text.Wrap
          }
        }

        // ==================================================================
        // VIEW 1: IDEAS LIST
        // ==================================================================
        Column {
          visible: root.activeTab === "ideas" && root.viewMode === "list"
          width: parent.width
          spacing: Commons.Style.space(8)

          TextField {
            id: ideasSearchField
            width: parent.width
            placeholderText: strings.t("search.ideas")
            text: root.ideasSearch
            onTextChanged: root.ideasSearch = text
          }

          // Active file strip (click to open Storage settings)
          Item {
            width: parent.width
            height: fileStripRow.implicitHeight

            Row {
              id: fileStripRow
              anchors.left: parent.left
              anchors.right: ideasCountText.left
              anchors.rightMargin: Commons.Style.space(8)
              spacing: Commons.Style.space(5)

              PlainText {
                text: "󰧮"
                font.pixelSize: Commons.Style.font.caption
                color: Commons.Color.accent
              }

              PlainText {
                width: Math.max(40, parent.width - Commons.Style.space(18))
                elide: Text.ElideMiddle
                font.pixelSize: Commons.Style.font.caption
                color: root.mutedText
                text: Model.shortenPath(root.activeStorageDir + "/" + root.activeIdeasFile, root.homeDir)
              }
            }

            PlainText {
              id: ideasCountText
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              font.pixelSize: Commons.Style.font.caption
              color: root.mutedText
              text: strings.tn("count.ideas", root.ideas.length).arg(Commons.I18n.formatNumber(root.ideas.length))
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.viewMode = "settings"
            }
          }

          // Empty state
          Column {
            visible: root.filteredIdeas.length === 0
            width: parent.width
            spacing: Commons.Style.space(6)
            topPadding: Commons.Style.space(18)
            bottomPadding: Commons.Style.space(18)

            PlainText {
              anchors.horizontalCenter: parent.horizontalCenter
              text: root.ideas.length === 0 ? "󰌶" : "󰍉"
              font.pixelSize: Commons.Style.space(26)
              color: root.mutedText
            }

            PlainText {
              anchors.horizontalCenter: parent.horizontalCenter
              text: root.ideas.length === 0 ? strings.t("empty.ideas.title") : strings.t("empty.noMatches")
              font.bold: true
            }

            PlainText {
              visible: root.ideas.length === 0
              width: parent.width - Commons.Style.space(24)
              anchors.horizontalCenter: parent.horizontalCenter
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.Wrap
              font.pixelSize: Commons.Style.font.caption
              color: root.mutedText
              text: strings.t("empty.ideas.subtitle")
            }

            Button {
              visible: root.ideas.length === 0
              anchors.horizontalCenter: parent.horizontalCenter
              bordered: true
              iconText: "󰐕"
              text: strings.t("action.newIdea")
              onClicked: root.startNewIdea()
            }
          }

          // Scrollable ideas list
          Flickable {
            visible: root.filteredIdeas.length > 0
            width: parent.width
            height: Math.min(Commons.Style.space(420), ideasListCol.implicitHeight)
            contentWidth: width
            contentHeight: ideasListCol.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            Column {
              id: ideasListCol
              width: parent.width
              spacing: Commons.Style.space(6)

              Repeater {
                model: root.filteredIdeas
                delegate: Rectangle {
                  id: ideaRow
                  required property var modelData
                  width: ideasListCol.width
                  height: ideaRowCol.implicitHeight + Commons.Style.space(14)
                  radius: Commons.Style.cornerRadius
                  color: ideaRowMouse.containsMouse
                    ? Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.09)
                    : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.04)
                  border.width: 1
                  border.color: ideaRowMouse.containsMouse
                    ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.45)
                    : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.1)

                  MouseArea {
                    id: ideaRowMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                      root.selectedIdeaId = ideaRow.modelData.id
                      root.confirmDeleteIdeaId = ""
                      root.viewMode = "detail"
                    }
                  }

                  Column {
                    id: ideaRowCol
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Commons.Style.space(8)
                    spacing: Commons.Style.space(3)

                    Item {
                      width: parent.width
                      height: Math.max(ideaTitleTxt.implicitHeight, ideaQuickActions.implicitHeight)

                      PlainText {
                        id: ideaTitleTxt
                        anchors.left: parent.left
                        anchors.right: ideaQuickActions.left
                        anchors.rightMargin: Commons.Style.space(6)
                        anchors.verticalCenter: parent.verticalCenter
                        text: ideaRow.modelData.title
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Row {
                        id: ideaQuickActions
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: Commons.Style.space(4)

                        Rectangle {
                          visible: ideaRow.modelData.hasCode === true
                          anchors.verticalCenter: parent.verticalCenter
                          width: codeBadgeTxt.implicitWidth + Commons.Style.space(8)
                          height: codeBadgeTxt.implicitHeight + Commons.Style.space(3)
                          radius: Commons.Style.space(3)
                          color: Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.16)

                          PlainText {
                            id: codeBadgeTxt
                            anchors.centerIn: parent
                            text: strings.t("badge.code")
                            font.pixelSize: Math.max(9, Commons.Style.font.caption - 1)
                            color: Commons.Color.accent
                          }
                        }

                        Button {
                          iconText: "󰲶"
                          horizontalPadding: Commons.Style.space(4)
                          verticalPadding: Commons.Style.space(2)
                          fontSize: Commons.Style.font.caption
                          iconSize: Commons.Style.font.caption
                          tooltipText: Model.neutralizeMarkup(strings.t("action.edit"))
                          onClicked: root.startEditIdea(ideaRow.modelData)
                        }
                      }
                    }

                    PlainText {
                      visible: text !== ""
                      width: parent.width
                      text: Model.previewSnippet(ideaRow.modelData.body)
                      font.pixelSize: Commons.Style.font.caption
                      color: root.mutedText
                      elide: Text.ElideRight
                      maximumLineCount: 2
                      wrapMode: Text.Wrap
                    }
                  }
                }
              }
            }
          }
        }

        // ==================================================================
        // VIEW 2: IDEA DETAIL (Safe Markdown + Copyable Code Blocks)
        // ==================================================================
        Column {
          visible: root.activeTab === "ideas" && root.viewMode === "detail" && root.selectedIdea !== null
          width: parent.width
          spacing: Commons.Style.space(10)

          Item {
            width: parent.width
            height: detailBackBtn.implicitHeight

            Button {
              id: detailBackBtn
              anchors.left: parent.left
              bordered: true
              iconText: "󰁍"
              text: strings.t("action.back")
              horizontalPadding: Commons.Style.space(8)
              verticalPadding: Commons.Style.space(4)
              onClicked: { root.viewMode = "list"; root.confirmDeleteIdeaId = "" }
            }

            Row {
              anchors.right: parent.right
              spacing: Commons.Style.space(4)

              Button {
                bordered: true
                iconText: "󰲶"
                text: strings.t("action.edit")
                horizontalPadding: Commons.Style.space(8)
                verticalPadding: Commons.Style.space(4)
                onClicked: root.startEditIdea(root.selectedIdea)
              }

              Button {
                bordered: true
                iconText: "󰧧"
                text: root.selectedIdea && root.confirmDeleteIdeaId === root.selectedIdea.id
                  ? strings.t("action.confirmDelete") : ""
                active: root.selectedIdea && root.confirmDeleteIdeaId === root.selectedIdea.id
                horizontalPadding: Commons.Style.space(8)
                verticalPadding: Commons.Style.space(4)
                tooltipText: Model.neutralizeMarkup(strings.t("action.delete"))
                onClicked: {
                  if (!root.selectedIdea) return
                  if (root.confirmDeleteIdeaId === root.selectedIdea.id) {
                    root.deleteIdea(root.selectedIdea.id)
                  } else {
                    root.confirmDeleteIdeaId = root.selectedIdea.id
                  }
                }
              }
            }
          }

          PlainText {
            width: parent.width
            text: root.selectedIdea ? root.selectedIdea.title : ""
            font.bold: true
            font.pixelSize: Commons.Style.font.subtitle
            wrapMode: Text.Wrap
          }

          Flickable {
            width: parent.width
            height: Math.min(Commons.Style.space(420), ideaMdRenderer.implicitHeight + Commons.Style.space(8))
            contentWidth: width
            contentHeight: ideaMdRenderer.implicitHeight + Commons.Style.space(4)
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            MarkdownBlocks {
              id: ideaMdRenderer
              width: parent.width
              markdown: root.selectedIdea ? root.selectedIdea.body : ""
              sensitive: false
              copyLabel: strings.t("action.copy")
              copiedLabel: strings.t("action.copied")
              onCopyRequested: function(text, sensitive) {
                root.copyText(text, sensitive, "")
              }
            }
          }
        }

        // ==================================================================
        // VIEW 3: IDEA EDITOR
        // ==================================================================
        Column {
          visible: root.activeTab === "ideas" && root.viewMode === "edit"
          width: parent.width
          spacing: Commons.Style.space(8)

          TextField {
            id: ideaTitleInput
            width: parent.width
            placeholderText: strings.t("editor.ideaTitle")
            onTextChanged: root.editIdeaTitle = text
          }

          // Description header with prominent "+ Código (```)" template button
          Item {
            width: parent.width
            height: Math.max(ideaDescLabel.implicitHeight, insertIdeaCodeBtn.implicitHeight)

            PlainText {
              id: ideaDescLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: strings.t("editor.descriptionLabel")
              font.pixelSize: Commons.Style.font.caption
              font.bold: true
              color: root.mutedText
            }

            Button {
              id: insertIdeaCodeBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              bordered: true
              fontSize: Commons.Style.font.caption
              horizontalPadding: Commons.Style.space(8)
              verticalPadding: Commons.Style.space(3)
              text: strings.t("action.insertCode")
              onClicked: root.insertCodeTemplateInto(ideaBodyInput)
            }
          }

          Rectangle {
            width: parent.width
            height: Commons.Style.space(260)
            radius: Commons.Style.cornerRadius
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)
            border.width: 1
            border.color: ideaBodyInput.activeFocus
              ? Commons.Color.accent
              : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.22)

            Controls.ScrollView {
              anchors.fill: parent
              anchors.margins: Commons.Style.space(4)
              clip: true

              Controls.TextArea {
                id: ideaBodyInput
                placeholderText: strings.t("editor.ideaBody")
                wrapMode: TextEdit.Wrap
                font.family: Commons.Style.font.family
                font.pixelSize: Commons.Style.font.body
                color: Commons.Color.popups.text
                placeholderTextColor: root.mutedText
                selectionColor: Commons.Style.selectionFillFor(Commons.Color.popups.text, Commons.Color.accent)
                selectedTextColor: Commons.Color.popups.text
                background: null
                onTextChanged: root.editIdeaBody = text
                Keys.onPressed: function(event) {
                  if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
                      && (event.modifiers & Qt.ControlModifier)) {
                    root.saveCurrentIdea(ideaTitleInput.text, ideaBodyInput.text)
                    event.accepted = true
                  }
                }
              }
            }
          }

          PlainText {
            width: parent.width
            text: strings.t("editor.markdownHint")
            font.pixelSize: Commons.Style.font.caption
            color: root.mutedText
            wrapMode: Text.Wrap
          }

          Item {
            width: parent.width
            height: ideaSaveBtn.implicitHeight

            Button {
              anchors.left: parent.left
              bordered: true
              text: strings.t("action.cancel")
              onClicked: root.viewMode = root.editingExisting && root.selectedIdea ? "detail" : "list"
            }

            Button {
              id: ideaSaveBtn
              anchors.right: parent.right
              bordered: true
              selected: true
              iconText: "󰄬"
              text: strings.t("action.save")
              onClicked: root.saveCurrentIdea(ideaTitleInput.text, ideaBodyInput.text)
            }
          }
        }

        // ==================================================================
        // VIEW 4: VAULT — SETUP OR LOCKED PIN GATE
        // ==================================================================
        Column {
          visible: root.activeTab === "vault" && root.viewMode !== "settings" && !root.vaultUnlocked
          width: parent.width
          spacing: Commons.Style.space(10)
          topPadding: Commons.Style.space(12)
          bottomPadding: Commons.Style.space(12)

          PlainText {
            anchors.horizontalCenter: parent.horizontalCenter
            text: root.vaultExists ? "󰍁" : "󰳌"
            font.pixelSize: Commons.Style.space(30)
            color: Commons.Color.accent
          }

          PlainText {
            anchors.horizontalCenter: parent.horizontalCenter
            text: root.vaultExists ? strings.t("vault.locked.title") : strings.t("vault.setup.title")
            font.bold: true
            font.pixelSize: Commons.Style.font.subtitle
          }

          PlainText {
            width: parent.width - Commons.Style.space(16)
            anchors.horizontalCenter: parent.horizontalCenter
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            font.pixelSize: Commons.Style.font.caption
            color: root.mutedText
            text: root.vaultExists ? strings.t("vault.locked.subtitle") : strings.t("vault.setup.subtitle")
          }

          TextField {
            id: pinPrimaryField
            width: parent.width
            password: true
            placeholderText: root.vaultExists ? strings.t("vault.locked.pin") : strings.t("vault.setup.pin")
            onAccepted: {
              if (root.vaultExists) {
                var p = text
                text = ""
                root.unlockVault(p)
              } else {
                pinConfirmField.forceActiveFocus()
              }
            }
          }

          TextField {
            id: pinConfirmField
            visible: !root.vaultExists
            width: parent.width
            password: true
            placeholderText: strings.t("vault.setup.confirm")
            onAccepted: {
              var p1 = pinPrimaryField.text
              var p2 = text
              pinPrimaryField.text = ""
              text = ""
              root.initVault(p1, p2)
            }
          }

          PlainText {
            visible: root.vaultError !== ""
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            text: root.vaultError
            color: Commons.Color.urgent
            font.pixelSize: Commons.Style.font.caption
            wrapMode: Text.Wrap
          }

          Button {
            anchors.horizontalCenter: parent.horizontalCenter
            bordered: true
            selected: true
            iconText: root.vaultExists ? "󰍀" : "󰳌"
            text: root.vaultExists ? strings.t("action.unlock") : strings.t("action.createVault")
            horizontalPadding: Commons.Style.space(16)
            onClicked: {
              if (root.vaultExists) {
                var p = pinPrimaryField.text
                pinPrimaryField.text = ""
                root.unlockVault(p)
              } else {
                var p1 = pinPrimaryField.text
                var p2 = pinConfirmField.text
                pinPrimaryField.text = ""
                pinConfirmField.text = ""
                root.initVault(p1, p2)
              }
            }
          }
        }

        // ==================================================================
        // VIEW 5: VAULT — UNLOCKED LIST
        // ==================================================================
        Column {
          visible: root.activeTab === "vault" && root.vaultUnlocked && root.viewMode === "list"
          width: parent.width
          spacing: Commons.Style.space(8)

          TextField {
            width: parent.width
            placeholderText: strings.t("search.vault")
            text: root.vaultSearch
            onTextChanged: {
              root.vaultSearch = text
              root.touchVaultActivity()
            }
          }

          Item {
            width: parent.width
            height: vaultMetaTxt.implicitHeight

            PlainText {
              id: vaultMetaTxt
              anchors.left: parent.left
              font.pixelSize: Commons.Style.font.caption
              color: Commons.Color.accent
              text: root.effectiveAutoLockMinutes > 0
                ? "󰍀 " + strings.t("vault.locksIn").arg(Model.formatCountdown(root.vaultLockRemainingSeconds))
                : "󰍀 " + strings.t("vault.lockOnClose")
            }

            PlainText {
              anchors.right: parent.right
              font.pixelSize: Commons.Style.font.caption
              color: root.mutedText
              text: strings.tn("count.secrets", root.vaultEntries.length).arg(Commons.I18n.formatNumber(root.vaultEntries.length))
            }
          }

          // Empty vault state
          Column {
            visible: root.filteredVaultEntries.length === 0
            width: parent.width
            spacing: Commons.Style.space(6)
            topPadding: Commons.Style.space(18)
            bottomPadding: Commons.Style.space(18)

            PlainText {
              anchors.horizontalCenter: parent.horizontalCenter
              text: "󰷖"
              font.pixelSize: Commons.Style.space(26)
              color: root.mutedText
            }

            PlainText {
              anchors.horizontalCenter: parent.horizontalCenter
              text: root.vaultEntries.length === 0 ? strings.t("empty.vault.title") : strings.t("empty.noMatches")
              font.bold: true
            }

            PlainText {
              visible: root.vaultEntries.length === 0
              width: parent.width - Commons.Style.space(24)
              anchors.horizontalCenter: parent.horizontalCenter
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.Wrap
              font.pixelSize: Commons.Style.font.caption
              color: root.mutedText
              text: strings.t("empty.vault.subtitle")
            }

            Button {
              visible: root.vaultEntries.length === 0
              anchors.horizontalCenter: parent.horizontalCenter
              bordered: true
              iconText: "󰐕"
              text: strings.t("action.newSecret")
              onClicked: root.startNewVaultEntry()
            }
          }

          // Scrollable vault list
          Flickable {
            visible: root.filteredVaultEntries.length > 0
            width: parent.width
            height: Math.min(Commons.Style.space(410), vaultListCol.implicitHeight)
            contentWidth: width
            contentHeight: vaultListCol.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            Column {
              id: vaultListCol
              width: parent.width
              spacing: Commons.Style.space(6)

              Repeater {
                model: root.filteredVaultEntries
                delegate: Rectangle {
                  id: vaultRow
                  required property var modelData
                  width: vaultListCol.width
                  height: vaultRowInner.implicitHeight + Commons.Style.space(14)
                  radius: Commons.Style.cornerRadius
                  color: vaultRowMouse.containsMouse
                    ? Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.09)
                    : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.04)
                  border.width: 1
                  border.color: vaultRowMouse.containsMouse
                    ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.45)
                    : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.1)

                  MouseArea {
                    id: vaultRowMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                      root.touchVaultActivity()
                      root.selectedVaultId = vaultRow.modelData.id
                      root.vaultPasswordRevealed = false
                      root.confirmDeleteVaultId = ""
                      root.viewMode = "detail"
                    }
                  }

                  Item {
                    id: vaultRowInner
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Commons.Style.space(8)
                    implicitHeight: Math.max(vaultInfoCol.implicitHeight, vaultRowBtns.implicitHeight)

                    Column {
                      id: vaultInfoCol
                      anchors.left: parent.left
                      anchors.right: vaultRowBtns.left
                      anchors.rightMargin: Commons.Style.space(6)
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: Commons.Style.space(2)

                      PlainText {
                        width: parent.width
                        text: vaultRow.modelData.title
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      PlainText {
                        visible: text !== ""
                        width: parent.width
                        text: vaultRow.modelData.username !== ""
                          ? vaultRow.modelData.username
                          : (vaultRow.modelData.url !== "" ? vaultRow.modelData.url : Model.previewSnippet(vaultRow.modelData.notes))
                        font.pixelSize: Commons.Style.font.caption
                        color: root.mutedText
                        elide: Text.ElideRight
                      }
                    }

                    Row {
                      id: vaultRowBtns
                      anchors.right: parent.right
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: Commons.Style.space(4)

                      Button {
                        visible: vaultRow.modelData.password !== ""
                        bordered: true
                        iconText: root.copiedFieldKey === ("row-pw-" + vaultRow.modelData.id) ? "󰄬" : "󰷖"
                        selected: root.copiedFieldKey === ("row-pw-" + vaultRow.modelData.id)
                        horizontalPadding: Commons.Style.space(6)
                        verticalPadding: Commons.Style.space(3)
                        fontSize: Commons.Style.font.caption
                        iconSize: Commons.Style.font.caption
                        tooltipText: Model.neutralizeMarkup(strings.t("action.copy") + " " + strings.t("field.password"))
                        onClicked: root.copyText(vaultRow.modelData.password, true, "row-pw-" + vaultRow.modelData.id)
                      }
                    }
                  }
                }
              }
            }
          }
        }

        // ==================================================================
        // VIEW 6: VAULT — UNLOCKED DETAIL (Hybrid Fields + Sensitive Markdown)
        // ==================================================================
        Column {
          visible: root.activeTab === "vault" && root.vaultUnlocked && root.viewMode === "detail" && root.selectedVaultEntry !== null
          width: parent.width
          spacing: Commons.Style.space(8)

          Item {
            width: parent.width
            height: vaultDetailBack.implicitHeight

            Button {
              id: vaultDetailBack
              anchors.left: parent.left
              bordered: true
              iconText: "󰁍"
              text: strings.t("action.back")
              horizontalPadding: Commons.Style.space(8)
              verticalPadding: Commons.Style.space(4)
              onClicked: {
                root.touchVaultActivity()
                root.viewMode = "list"
                root.vaultPasswordRevealed = false
                root.confirmDeleteVaultId = ""
              }
            }

            Row {
              anchors.right: parent.right
              spacing: Commons.Style.space(4)

              Button {
                bordered: true
                iconText: "󰲶"
                text: strings.t("action.edit")
                horizontalPadding: Commons.Style.space(8)
                verticalPadding: Commons.Style.space(4)
                onClicked: root.startEditVaultEntry(root.selectedVaultEntry)
              }

              Button {
                bordered: true
                iconText: "󰧧"
                text: root.selectedVaultEntry && root.confirmDeleteVaultId === root.selectedVaultEntry.id
                  ? strings.t("action.confirmDelete") : ""
                active: root.selectedVaultEntry && root.confirmDeleteVaultId === root.selectedVaultEntry.id
                horizontalPadding: Commons.Style.space(8)
                verticalPadding: Commons.Style.space(4)
                onClicked: {
                  if (!root.selectedVaultEntry) return
                  if (root.confirmDeleteVaultId === root.selectedVaultEntry.id) {
                    root.deleteVaultEntry(root.selectedVaultEntry.id)
                  } else {
                    root.confirmDeleteVaultId = root.selectedVaultEntry.id
                  }
                }
              }
            }
          }

          PlainText {
            width: parent.width
            text: root.selectedVaultEntry ? root.selectedVaultEntry.title : ""
            font.bold: true
            font.pixelSize: Commons.Style.font.subtitle
            wrapMode: Text.Wrap
          }

          Flickable {
            width: parent.width
            height: Math.min(Commons.Style.space(420), vaultDetailCol.implicitHeight + Commons.Style.space(8))
            contentWidth: width
            contentHeight: vaultDetailCol.implicitHeight + Commons.Style.space(4)
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            Column {
              id: vaultDetailCol
              width: parent.width
              spacing: Commons.Style.space(8)

              // Username field
              Rectangle {
                visible: root.selectedVaultEntry && root.selectedVaultEntry.username !== ""
                width: parent.width
                height: visible ? userFieldRow.implicitHeight + Commons.Style.space(12) : 0
                radius: Commons.Style.cornerRadius
                color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)

                Item {
                  id: userFieldRow
                  anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                  anchors.margins: Commons.Style.space(8)
                  implicitHeight: Math.max(userTextCol.implicitHeight, userCopyBtn.implicitHeight)

                  Column {
                    id: userTextCol
                    anchors.left: parent.left; anchors.right: userCopyBtn.left; anchors.rightMargin: Commons.Style.space(6)
                    PlainText {
                      text: strings.t("field.username")
                      font.pixelSize: Commons.Style.font.caption
                      color: root.mutedText
                    }
                    PlainText {
                      width: parent.width
                      text: root.selectedVaultEntry ? root.selectedVaultEntry.username : ""
                      elide: Text.ElideRight
                    }
                  }

                  Button {
                    id: userCopyBtn
                    anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                    bordered: true
                    iconText: root.copiedFieldKey === "detail-user" ? "󰄬" : "󰆏"
                    selected: root.copiedFieldKey === "detail-user"
                    horizontalPadding: Commons.Style.space(6); verticalPadding: Commons.Style.space(3)
                    onClicked: root.copyText(root.selectedVaultEntry.username, false, "detail-user")
                  }
                }
              }

              // URL field
              Rectangle {
                visible: root.selectedVaultEntry && root.selectedVaultEntry.url !== ""
                width: parent.width
                height: visible ? urlFieldRow.implicitHeight + Commons.Style.space(12) : 0
                radius: Commons.Style.cornerRadius
                color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)

                Item {
                  id: urlFieldRow
                  anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                  anchors.margins: Commons.Style.space(8)
                  implicitHeight: Math.max(urlTextCol.implicitHeight, urlCopyBtn.implicitHeight)

                  Column {
                    id: urlTextCol
                    anchors.left: parent.left; anchors.right: urlCopyBtn.left; anchors.rightMargin: Commons.Style.space(6)
                    PlainText {
                      text: strings.t("field.url")
                      font.pixelSize: Commons.Style.font.caption
                      color: root.mutedText
                    }
                    PlainText {
                      width: parent.width
                      text: root.selectedVaultEntry ? root.selectedVaultEntry.url : ""
                      elide: Text.ElideRight
                    }
                  }

                  Button {
                    id: urlCopyBtn
                    anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                    bordered: true
                    iconText: root.copiedFieldKey === "detail-url" ? "󰄬" : "󰆏"
                    selected: root.copiedFieldKey === "detail-url"
                    horizontalPadding: Commons.Style.space(6); verticalPadding: Commons.Style.space(3)
                    onClicked: root.copyText(root.selectedVaultEntry.url, false, "detail-url")
                  }
                }
              }

              // Password field (masked + reveal toggle + sensitive copy)
              Rectangle {
                visible: root.selectedVaultEntry && root.selectedVaultEntry.password !== ""
                width: parent.width
                height: visible ? pwFieldRow.implicitHeight + Commons.Style.space(12) : 0
                radius: Commons.Style.cornerRadius
                color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)
                border.width: 1
                border.color: Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.28)

                Item {
                  id: pwFieldRow
                  anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                  anchors.margins: Commons.Style.space(8)
                  implicitHeight: Math.max(pwTextCol.implicitHeight, pwActionBtns.implicitHeight)

                  Column {
                    id: pwTextCol
                    anchors.left: parent.left; anchors.right: pwActionBtns.left; anchors.rightMargin: Commons.Style.space(6)
                    PlainText {
                      text: strings.t("field.password")
                      font.pixelSize: Commons.Style.font.caption
                      color: Commons.Color.accent
                    }
                    PlainText {
                      width: parent.width
                      text: root.selectedVaultEntry
                        ? (root.vaultPasswordRevealed ? root.selectedVaultEntry.password : "••••••••••••")
                        : ""
                      wrapMode: Text.WrapAnywhere
                    }
                  }

                  Row {
                    id: pwActionBtns
                    anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                    spacing: Commons.Style.space(4)

                    Button {
                      bordered: true
                      iconText: root.vaultPasswordRevealed ? "󰛑" : "󰛐"
                      horizontalPadding: Commons.Style.space(6); verticalPadding: Commons.Style.space(3)
                      onClicked: {
                        root.touchVaultActivity()
                        root.vaultPasswordRevealed = !root.vaultPasswordRevealed
                      }
                    }

                    Button {
                      bordered: true
                      iconText: root.copiedFieldKey === "detail-pw" ? "󰄬" : "󰆏"
                      selected: root.copiedFieldKey === "detail-pw"
                      horizontalPadding: Commons.Style.space(6); verticalPadding: Commons.Style.space(3)
                      onClicked: root.copyText(root.selectedVaultEntry.password, true, "detail-pw")
                    }
                  }
                }
              }

              // Encrypted Markdown Notes (all code blocks copy as --sensitive!)
              MarkdownBlocks {
                visible: root.selectedVaultEntry && root.selectedVaultEntry.notes !== ""
                width: parent.width
                markdown: root.selectedVaultEntry ? root.selectedVaultEntry.notes : ""
                sensitive: true
                copyLabel: strings.t("action.copy")
                copiedLabel: strings.t("action.copied")
                onCopyRequested: function(text, sensitive) {
                  root.copyText(text, sensitive, "")
                }
              }
            }
          }
        }

        // ==================================================================
        // VIEW 7: VAULT — UNLOCKED EDITOR
        // ==================================================================
        Column {
          visible: root.activeTab === "vault" && root.vaultUnlocked && root.viewMode === "edit"
          width: parent.width
          spacing: Commons.Style.space(7)

          TextField {
            id: vaultTitleInput
            width: parent.width
            placeholderText: strings.t("editor.secretTitle")
            onTextChanged: { root.editVaultTitle = text; root.touchVaultActivity() }
          }

          TextField {
            id: vaultUserInput
            width: parent.width
            placeholderText: strings.t("editor.username")
            onTextChanged: { root.editVaultUsername = text; root.touchVaultActivity() }
          }

          TextField {
            id: vaultUrlInput
            width: parent.width
            placeholderText: strings.t("editor.url")
            onTextChanged: { root.editVaultUrl = text; root.touchVaultActivity() }
          }

          Row {
            width: parent.width
            spacing: Commons.Style.space(4)

            TextField {
              id: vaultPassInput
              width: Math.max(80, parent.width - pwEditToggle.implicitWidth - pwGenBtn.implicitWidth - Commons.Style.space(8))
              password: true
              revealed: root.editVaultPasswordRevealed
              placeholderText: strings.t("editor.password")
              onTextChanged: { root.editVaultPassword = text; root.touchVaultActivity() }
            }

            Button {
              id: pwEditToggle
              bordered: true
              iconText: root.editVaultPasswordRevealed ? "󰛑" : "󰛐"
              horizontalPadding: Commons.Style.space(6)
              onClicked: { root.editVaultPasswordRevealed = !root.editVaultPasswordRevealed; root.touchVaultActivity() }
            }

            Button {
              id: pwGenBtn
              bordered: true
              iconText: "󰷖"
              text: strings.t("action.generate")
              horizontalPadding: Commons.Style.space(8)
              onClicked: root.generatePassword()
            }
          }

          // Notes header with "+ Código (```)" template button
          Item {
            width: parent.width
            height: Math.max(vaultNotesLabel.implicitHeight, insertVaultCodeBtn.implicitHeight)

            PlainText {
              id: vaultNotesLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: strings.t("editor.notesLabel")
              font.pixelSize: Commons.Style.font.caption
              font.bold: true
              color: root.mutedText
            }

            Button {
              id: insertVaultCodeBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              bordered: true
              fontSize: Commons.Style.font.caption
              horizontalPadding: Commons.Style.space(8)
              verticalPadding: Commons.Style.space(3)
              text: strings.t("action.insertCode")
              onClicked: root.insertCodeTemplateInto(vaultNotesInput)
            }
          }

          Rectangle {
            width: parent.width
            height: Commons.Style.space(160)
            radius: Commons.Style.cornerRadius
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.05)
            border.width: 1
            border.color: vaultNotesInput.activeFocus
              ? Commons.Color.accent
              : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.22)

            Controls.ScrollView {
              anchors.fill: parent
              anchors.margins: Commons.Style.space(4)
              clip: true

              Controls.TextArea {
                id: vaultNotesInput
                placeholderText: strings.t("editor.secretNotes")
                wrapMode: TextEdit.Wrap
                font.family: Commons.Style.font.family
                font.pixelSize: Commons.Style.font.body
                color: Commons.Color.popups.text
                placeholderTextColor: root.mutedText
                selectionColor: Commons.Style.selectionFillFor(Commons.Color.popups.text, Commons.Color.accent)
                selectedTextColor: Commons.Color.popups.text
                background: null
                onTextChanged: { root.editVaultNotes = text; root.touchVaultActivity() }
                Keys.onPressed: function(event) {
                  if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
                      && (event.modifiers & Qt.ControlModifier)) {
                    root.saveCurrentVaultEntry(vaultTitleInput.text, vaultUserInput.text, vaultUrlInput.text, vaultPassInput.text, vaultNotesInput.text)
                    event.accepted = true
                  }
                }
              }
            }
          }

          Item {
            width: parent.width
            height: vaultSaveBtn.implicitHeight

            Button {
              anchors.left: parent.left
              bordered: true
              text: strings.t("action.cancel")
              onClicked: root.viewMode = root.editingExisting && root.selectedVaultEntry ? "detail" : "list"
            }

            Button {
              id: vaultSaveBtn
              anchors.right: parent.right
              bordered: true
              selected: true
              iconText: "󰄬"
              text: strings.t("action.save")
              onClicked: root.saveCurrentVaultEntry(vaultTitleInput.text, vaultUserInput.text, vaultUrlInput.text, vaultPassInput.text, vaultNotesInput.text)
            }
          }
        }

        // ==================================================================
        // VIEW 8: STORAGE & SECURITY SETTINGS
        // ==================================================================
        Flickable {
          visible: root.viewMode === "settings"
          width: parent.width
          height: visible ? Math.min(Commons.Style.space(520), settingsCol.implicitHeight + Commons.Style.space(8)) : 0
          contentWidth: width
          contentHeight: settingsCol.implicitHeight + Commons.Style.space(8)
          clip: true
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: settingsCol
            width: parent.width
            spacing: Commons.Style.space(10)

            PlainText {
              text: strings.t("settings.folder")
              font.bold: true
              font.pixelSize: Commons.Style.font.caption
            }

            Row {
              width: parent.width
              spacing: Commons.Style.space(4)

              TextField {
                id: folderPathInput
                width: Math.max(100, parent.width - applyFolderBtn.implicitWidth - Commons.Style.space(4))
                placeholderText: strings.t("settings.folderPlaceholder")
                text: Model.shortenPath(root.activeStorageDir, root.homeDir)
                onAccepted: root.applyStorageDir(text)
              }

              Button {
                id: applyFolderBtn
                bordered: true
                text: strings.t("action.apply")
                onClicked: root.applyStorageDir(folderPathInput.text)
              }
            }

            Flow {
              width: parent.width
              spacing: Commons.Style.space(6)

              Button {
                bordered: true
                iconText: "󰷏"
                text: strings.t("action.browseFolder")
                verticalPadding: Commons.Style.space(4)
                onClicked: root.pickNativeFolder()
              }

              Button {
                bordered: true
                iconText: "󰧮"
                text: strings.t("action.browseFile")
                verticalPadding: Commons.Style.space(4)
                onClicked: root.pickNativeFile()
              }

              Button {
                bordered: true
                iconText: "󰉖"
                text: strings.t("action.openFolder")
                verticalPadding: Commons.Style.space(4)
                onClicked: root.openStorageFolderExternal()
              }
            }

            PlainText {
              width: parent.width
              text: strings.t("settings.folderHint")
              font.pixelSize: Commons.Style.font.caption
              color: root.mutedText
              wrapMode: Text.Wrap
            }

            PanelSeparator { width: parent.width }

            // Existing .md files in folder
            PlainText {
              text: strings.t("settings.files")
              font.bold: true
              font.pixelSize: Commons.Style.font.caption
            }

            PlainText {
              visible: root.mdFiles.length === 0
              width: parent.width
              wrapMode: Text.Wrap
              text: strings.t("settings.noFiles")
              font.pixelSize: Commons.Style.font.caption
              color: root.mutedText
            }

            Flow {
              visible: root.mdFiles.length > 0
              width: parent.width
              spacing: Commons.Style.space(4)

              Repeater {
                model: root.mdFiles
                delegate: Button {
                  required property string modelData
                  bordered: true
                  selected: modelData === root.activeIdeasFile
                  iconText: "󰧮"
                  text: modelData
                  fontSize: Commons.Style.font.caption
                  iconSize: Commons.Style.font.caption
                  horizontalPadding: Commons.Style.space(8)
                  verticalPadding: Commons.Style.space(4)
                  onClicked: root.selectIdeasFile(modelData)
                }
              }
            }

            PanelSeparator { width: parent.width }

            // Auto-lock timeout
            PlainText {
              text: strings.t("settings.autoLock")
              font.bold: true
              font.pixelSize: Commons.Style.font.caption
            }

            Flow {
              width: parent.width
              spacing: Commons.Style.space(4)

              Repeater {
                model: [0, 1, 3, 5, 10]
                delegate: Button {
                  required property int modelData
                  bordered: true
                  selected: root.effectiveAutoLockMinutes === modelData
                  text: modelData === 0
                    ? strings.t("settings.autoLock.close")
                    : strings.t("settings.autoLock.minutes").arg(Commons.I18n.formatNumber(modelData))
                  fontSize: Commons.Style.font.caption
                  horizontalPadding: Commons.Style.space(8)
                  verticalPadding: Commons.Style.space(4)
                  onClicked: root.setAutoLockMinutes(modelData)
                }
              }
            }

            // Change PIN (only when vault exists)
            Column {
              visible: root.vaultExists
              width: parent.width
              spacing: Commons.Style.space(6)

              PlainText {
                text: strings.t("settings.changePin")
                font.bold: true
                font.pixelSize: Commons.Style.font.caption
              }

              TextField {
                id: curPinField
                width: parent.width
                password: true
                placeholderText: strings.t("settings.currentPin")
              }

              Row {
                width: parent.width
                spacing: Commons.Style.space(4)

                TextField {
                  id: newPinField
                  width: (parent.width - Commons.Style.space(4)) / 2
                  password: true
                  placeholderText: strings.t("settings.newPin")
                }

                TextField {
                  id: confirmNewPinField
                  width: (parent.width - Commons.Style.space(4)) / 2
                  password: true
                  placeholderText: strings.t("settings.confirmNewPin")
                }
              }

              Button {
                bordered: true
                iconText: "󰳌"
                text: strings.t("action.changePin")
                verticalPadding: Commons.Style.space(4)
                onClicked: {
                  var cp = curPinField.text
                  var np = newPinField.text
                  var cf = confirmNewPinField.text
                  root.changeVaultPin(cp, np, cf, function() {
                    curPinField.text = ""
                    newPinField.text = ""
                    confirmNewPinField.text = ""
                  })
                }
              }
            }
          }
        }
      }
    }
  }
}
