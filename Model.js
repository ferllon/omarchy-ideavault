.pragma library

var MAX_TITLE_LENGTH = 160
var MAX_BODY_LENGTH = 65536
var MAX_FIELD_LENGTH = 2048

function clampString(value, maxLen) {
  var text = String(value === undefined || value === null ? "" : value)
  return text.length > maxLen ? text.slice(0, maxLen) : text
}

// Neutralize HTML/QML rich-text markup before passing any dynamic string to an
// Omarchy-owned component whose internal Text.textFormat we cannot control
// (for example tooltips or notifications).
function neutralizeMarkup(value) {
  var text = String(value === undefined || value === null ? "" : value)
  return text
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}

function makeId(prefix) {
  var now = Date.now().toString(36)
  var rand = Math.floor(Math.random() * 0x1000000).toString(36)
  return (prefix || "id") + "_" + now + "_" + rand
}

function nowIso() {
  return new Date().toISOString()
}

// Check if a line contains a complete single-line fenced block like:
//   ``` Teste ```   or   prefix ``` code ``` suffix
function isSingleLineFence(line) {
  return /(?:`{3,}|~{3,})/.test(line) && /(`{3,})([\s\S]+?)\1|(~{3,})([\s\S]+?)\3/.test(line)
}

// Parse a single Markdown file into an array of idea objects:
// { id, title, body, createdAt, updatedAt, hasCode }
// Respects both multi-line and single-line fenced code blocks so `## heading`
// inside code never splits an idea, and a single-line ```foo``` never leaves
// the parser stuck in fence mode.
function parseIdeasMarkdown(content, fallbackTitle) {
  var raw = String(content || "").replace(/\r\n/g, "\n").replace(/\r/g, "\n")
  if (raw.trim() === "") return []

  var lines = raw.split("\n")
  var ideas = []
  var current = null
  var bodyLines = []
  var inFence = false
  var fenceChar = ""
  var fenceLen = 0
  var preambleLines = []

  function flushCurrent() {
    if (!current) return
    var body = bodyLines.join("\n").replace(/^\n+/, "").replace(/\n+$/, "")
    current.body = clampString(body, MAX_BODY_LENGTH)
    current.hasCode = hasFencedCode(current.body)
    ideas.push(current)
    current = null
    bodyLines = []
  }

  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]

    // A complete single-line fence like ``` Teste ``` does not toggle multi-line fence state
    if (!inFence && isSingleLineFence(line)) {
      if (current) bodyLines.push(line)
      else preambleLines.push(line)
      continue
    }

    var fenceMatch = line.match(/^\s*(`{3,}|~{3,})\s*([^\s`~]*)\s*$/)
    if (fenceMatch) {
      var marker = fenceMatch[1]
      if (!inFence) {
        inFence = true
        fenceChar = marker.charAt(0)
        fenceLen = marker.length
      } else if (marker.charAt(0) === fenceChar && marker.length >= fenceLen && fenceMatch[2] === "") {
        inFence = false
        fenceChar = ""
        fenceLen = 0
      }
      if (current) bodyLines.push(line)
      else preambleLines.push(line)
      continue
    }

    if (!inFence) {
      var h2 = line.match(/^##\s+(.+?)\s*$/)
      if (h2) {
        flushCurrent()
        current = {
          id: makeId("idea"),
          title: clampString(h2[1], MAX_TITLE_LENGTH),
          body: "",
          createdAt: "",
          updatedAt: "",
          hasCode: false
        }
        // Check if the next line is our metadata comment
        if (i + 1 < lines.length) {
          var meta = parseMetaComment(lines[i + 1])
          if (meta) {
            if (meta.id) current.id = meta.id
            if (meta.created) current.createdAt = meta.created
            if (meta.updated) current.updatedAt = meta.updated
            i++
          }
        }
        continue
      }
    }

    if (current) bodyLines.push(line)
    else preambleLines.push(line)
  }
  flushCurrent()

  // Compatibility when opening a plain existing .md file with no `## ` headings
  if (ideas.length === 0) {
    var trimmed = preambleLines.join("\n").trim()
    if (trimmed !== "") {
      var title = fallbackTitle || "Note"
      var h1 = trimmed.match(/^#\s+(.+?)(?:\n|$)/)
      var bodyText = trimmed
      if (h1) {
        title = clampString(h1[1].trim(), MAX_TITLE_LENGTH)
        bodyText = trimmed.slice(h1[0].length).replace(/^\n+/, "")
      }
      ideas.push({
        id: makeId("idea"),
        title: title,
        body: clampString(bodyText, MAX_BODY_LENGTH),
        createdAt: "",
        updatedAt: "",
        hasCode: hasFencedCode(bodyText)
      })
    }
  }

  return ideas
}

function parseMetaComment(line) {
  var match = String(line || "").match(/^\s*<!--\s*ideavault:\s*(.+?)\s*-->\s*$/)
  if (!match) return null
  var meta = {}
  var parts = match[1].split(/\s+/)
  for (var i = 0; i < parts.length; i++) {
    var eq = parts[i].indexOf("=")
    if (eq > 0) {
      var k = parts[i].slice(0, eq)
      var v = parts[i].slice(eq + 1)
      if (/^[A-Za-z0-9._:-]+$/.test(v)) meta[k] = v
    }
  }
  return meta
}

function serializeIdeasMarkdown(ideas) {
  if (!ideas || ideas.length === 0) return ""
  var blocks = []
  for (var i = 0; i < ideas.length; i++) {
    var item = ideas[i]
    var title = clampString(String(item.title || "Untitled").replace(/\r?\n/g, " ").trim() || "Untitled", MAX_TITLE_LENGTH)
    var id = String(item.id || makeId("idea")).replace(/[^A-Za-z0-9._-]/g, "")
    var created = String(item.createdAt || "").replace(/[^A-Za-z0-9.:TZ-]/g, "")
    var updated = String(item.updatedAt || "").replace(/[^A-Za-z0-9.:TZ-]/g, "")
    var metaParts = ["id=" + id]
    if (created) metaParts.push("created=" + created)
    if (updated) metaParts.push("updated=" + updated)
    var body = clampString(String(item.body || "").replace(/\r\n/g, "\n").replace(/\r/g, "\n").replace(/\n+$/, ""), MAX_BODY_LENGTH)
    var section = "## " + title + "\n<!-- ideavault: " + metaParts.join(" ") + " -->"
    if (body !== "") section += "\n\n" + body
    blocks.push(section)
  }
  return blocks.join("\n\n") + "\n"
}

function hasFencedCode(text) {
  var raw = String(text || "")
  if (/(?:^|\n)\s*(?:`{3,}|~{3,})/.test(raw)) return true
  if (/(`{3,})([^\n]+?)\1|(~{3,})([^\n]+?)\3/.test(raw)) return true
  if (/(?:^|\n)\s*`([^`\n]+)`\s*(?:$|\n)/.test(raw)) return true
  return false
}

// Parse Markdown into structured blocks so QML can render every piece with
// Text.PlainText (zero RichText/HTML injection risk) and attach interactive
// Copy buttons directly to fenced code blocks.
// Supports:
// - Multi-line fenced code blocks (```lang\n...\n``` or ~~~)
// - Single-line fenced code blocks (``` Teste ``` or prefix ``` code ``` suffix)
// - Standalone single-backtick code lines (`my-token-123`)
// - Headings (#..###), bullet/numbered lists, blockquotes (>), paragraphs
function parseMarkdownBlocks(markdown) {
  var raw = String(markdown || "").replace(/\r\n/g, "\n").replace(/\r/g, "\n")
  if (raw.trim() === "") return []

  var lines = raw.split("\n")
  var blocks = []
  var paraLines = []
  var listItems = []
  var quoteLines = []
  var inFence = false
  var fenceChar = ""
  var fenceLen = 0
  var codeLang = ""
  var codeLines = []

  function flushParagraph() {
    if (paraLines.length === 0) return
    blocks.push({ type: "paragraph", text: paraLines.join("\n") })
    paraLines = []
  }

  function flushList() {
    if (listItems.length === 0) return
    blocks.push({ type: "list", items: listItems.slice() })
    listItems = []
  }

  function flushQuote() {
    if (quoteLines.length === 0) return
    blocks.push({ type: "quote", text: quoteLines.join("\n") })
    quoteLines = []
  }

  function flushAll() {
    flushParagraph()
    flushList()
    flushQuote()
  }

  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]

    // 1. Single-line triple-backtick / tilde block: ``` Teste ``` (standalone or embedded)
    if (!inFence) {
      var inlineFenceRe = /(`{3,})([^`\n]+?)\1|(~{3,})([^~\n]+?)\3/g
      if (inlineFenceRe.test(line)) {
        inlineFenceRe.lastIndex = 0
        flushAll()
        var lastIdx = 0
        var m
        while ((m = inlineFenceRe.exec(line)) !== null) {
          var before = line.slice(lastIdx, m.index).trim()
          if (before !== "") blocks.push({ type: "paragraph", text: before })
          var codeText = String(m[2] !== undefined ? m[2] : m[4]).trim()
          if (codeText !== "") blocks.push({ type: "code", language: "", text: codeText })
          lastIdx = m.index + m[0].length
        }
        var after = line.slice(lastIdx).trim()
        if (after !== "") blocks.push({ type: "paragraph", text: after })
        continue
      }

      // Standalone single-backtick line: `smtp.example.com`
      var singleTickMatch = line.match(/^\s*`([^`\n]+)`\s*$/)
      if (singleTickMatch) {
        flushAll()
        blocks.push({ type: "code", language: "", text: singleTickMatch[1].trim() })
        continue
      }
    }

    // 2. Multi-line fenced code block open/close
    var fenceMatch = line.match(/^\s*(`{3,}|~{3,})\s*([^\s`~]*)\s*$/)
    if (fenceMatch) {
      var marker = fenceMatch[1]
      if (!inFence) {
        flushAll()
        inFence = true
        fenceChar = marker.charAt(0)
        fenceLen = marker.length
        codeLang = clampString(fenceMatch[2] || "", 24)
        codeLines = []
        continue
      } else if (marker.charAt(0) === fenceChar && marker.length >= fenceLen && fenceMatch[2] === "") {
        blocks.push({ type: "code", language: codeLang, text: codeLines.join("\n") })
        inFence = false
        fenceChar = ""
        fenceLen = 0
        codeLang = ""
        codeLines = []
        continue
      }
    }

    if (inFence) {
      codeLines.push(line)
      continue
    }

    if (line.trim() === "") {
      flushAll()
      continue
    }

    var headingMatch = line.match(/^(#{1,4})\s+(.+?)\s*$/)
    if (headingMatch) {
      flushAll()
      blocks.push({
        type: "heading",
        level: Math.min(3, headingMatch[1].length),
        text: headingMatch[2]
      })
      continue
    }

    var listMatch = line.match(/^\s*(?:[-*+]|\d+\.)\s+(.+?)\s*$/)
    if (listMatch) {
      flushParagraph()
      flushQuote()
      listItems.push(listMatch[1])
      continue
    }

    var quoteMatch = line.match(/^\s*>\s?(.*)$/)
    if (quoteMatch) {
      flushParagraph()
      flushList()
      quoteLines.push(quoteMatch[1])
      continue
    }

    flushList()
    flushQuote()
    paraLines.push(line)
  }

  if (inFence) {
    blocks.push({ type: "code", language: codeLang, text: codeLines.join("\n") })
  }
  flushAll()
  return blocks
}

function previewSnippet(body) {
  var raw = String(body || "").replace(/\r\n/g, "\n").trim()
  if (raw === "") return ""
  var cleaned = raw
    .replace(/```[^\n]*\n?/g, "")
    .replace(/~~~[^\n]*\n?/g, "")
    .replace(/^#{1,6}\s+/gm, "")
    .replace(/^\s*[-*+>]\s+/gm, "")
    .replace(/\s+/g, " ")
    .trim()
  return cleaned.length > 110 ? cleaned.slice(0, 107) + "..." : cleaned
}

function normalizeVaultEntry(entry) {
  var src = entry || {}
  return {
    id: clampString(src.id || makeId("vault"), 64),
    title: clampString(String(src.title || "").trim() || "Untitled", MAX_TITLE_LENGTH),
    username: clampString(src.username || "", MAX_FIELD_LENGTH),
    password: clampString(src.password || "", MAX_FIELD_LENGTH),
    url: clampString(src.url || "", MAX_FIELD_LENGTH),
    notes: clampString(src.notes || "", MAX_BODY_LENGTH),
    createdAt: clampString(src.createdAt || nowIso(), 40),
    updatedAt: clampString(src.updatedAt || nowIso(), 40)
  }
}

function filterItems(items, query, fields) {
  var list = items || []
  var q = String(query || "").trim().toLowerCase()
  if (q === "") return list
  var out = []
  for (var i = 0; i < list.length; i++) {
    var item = list[i]
    var matched = false
    for (var j = 0; j < fields.length; j++) {
      var val = String(item[fields[j]] || "").toLowerCase()
      if (val.indexOf(q) >= 0) {
        matched = true
        break
      }
    }
    if (matched) out.push(item)
  }
  return out
}

function formatCountdown(seconds) {
  var s = Math.max(0, Math.floor(Number(seconds) || 0))
  var m = Math.floor(s / 60)
  var rem = s % 60
  return m + ":" + (rem < 10 ? "0" : "") + rem
}

function shortenPath(path, homeDir) {
  var p = String(path || "")
  var h = String(homeDir || "")
  if (h !== "" && p.indexOf(h) === 0) {
    return "~" + p.slice(h.length)
  }
  return p
}
