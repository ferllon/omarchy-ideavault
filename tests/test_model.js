#!/usr/bin/env node
"use strict";

const assert = require("assert");
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const modelSource = fs
  .readFileSync(path.join(__dirname, "..", "Model.js"), "utf8")
  .replace(/^\.pragma library\s*/m, "");

const sandbox = {};
vm.runInNewContext(modelSource, sandbox, { filename: "Model.js" });

// 1. Round-trip parsing and serialization of ideas.md, including `## ` inside fenced code blocks
{
  const original = [
    {
      id: "idea_1",
      title: "SMTP Setup",
      body: "Notes before code.\n\n```bash\n## not a new idea heading\necho ok\n```\n\n- item 1\n- item 2",
      createdAt: "2026-12-28T10:00:00Z",
      updatedAt: "2026-12-28T10:05:00Z",
      hasCode: true,
    },
    {
      id: "idea_2",
      title: "Second Idea",
      body: "Simple plain text idea.",
      createdAt: "2026-12-28T11:00:00Z",
      updatedAt: "2026-12-28T11:00:00Z",
      hasCode: false,
    },
  ];

  const md = sandbox.serializeIdeasMarkdown(original);
  const parsed = sandbox.parseIdeasMarkdown(md, "ideas");
  assert.strictEqual(parsed.length, 2, "Expected 2 ideas after roundtrip");
  assert.strictEqual(parsed[0].id, "idea_1");
  assert.strictEqual(parsed[0].title, "SMTP Setup");
  assert.strictEqual(parsed[0].hasCode, true);
  assert.ok(parsed[0].body.includes("## not a new idea heading"), "Heading inside code fence must stay in body");
  assert.strictEqual(parsed[1].id, "idea_2");
  assert.strictEqual(parsed[1].hasCode, false);
}

// 2. Opening a hand-written existing .md file with no ## headings
{
  const existingMd = "# My Project Notes\n\nSome content\n\n```env\nKEY=123\n```";
  const parsed = sandbox.parseIdeasMarkdown(existingMd, "existing");
  assert.strictEqual(parsed.length, 1);
  assert.strictEqual(parsed[0].title, "My Project Notes");
  assert.strictEqual(parsed[0].hasCode, true);
}

// 3. Markdown block parser: headings, lists, quotes, paragraphs, fenced code blocks
{
  const md = [
    "### Configuration",
    "",
    "Intro paragraph line 1",
    "line 2",
    "",
    "> Keep credentials in the vault",
    "",
    "- Step one",
    "- Step two",
    "",
    "```env",
    "SMTP_HOST=smtp.example.com",
    "SMTP_PORT=587",
    "```",
  ].join("\n");

  const blocks = sandbox.parseMarkdownBlocks(md);
  assert.deepStrictEqual(
    Array.from(blocks, (b) => b.type),
    ["heading", "paragraph", "quote", "list", "code"]
  );
  assert.strictEqual(blocks[0].level, 3);
  assert.strictEqual(blocks[3].items.length, 2);
  assert.strictEqual(blocks[4].language, "env");
  assert.strictEqual(blocks[4].text, "SMTP_HOST=smtp.example.com\nSMTP_PORT=587");
}

// 3b. Single-line triple-backtick blocks (``` Teste ```), embedded inline fences, and single-backtick lines
{
  const single = "Criar um app de cobranças\n\n``` Teste ```\n\nSenha: ``` s3cr3t-99 ```\n\n`token-abc`";
  const blocks = sandbox.parseMarkdownBlocks(single);
  assert.deepStrictEqual(
    Array.from(blocks, (b) => b.type),
    ["paragraph", "code", "paragraph", "code", "code"]
  );
  assert.strictEqual(blocks[1].text, "Teste");
  assert.strictEqual(blocks[3].text, "s3cr3t-99");
  assert.strictEqual(blocks[4].text, "token-abc");
  assert.strictEqual(sandbox.hasFencedCode(single), true);

  // Single-line fence must not swallow a following ## heading in ideas.md
  const twoIdeas = "## First\n\n``` Teste ```\n\n## Second\n\nBody 2\n";
  const parsed = sandbox.parseIdeasMarkdown(twoIdeas, "ideas");
  assert.strictEqual(parsed.length, 2);
  assert.strictEqual(parsed[0].hasCode, true);
  assert.strictEqual(parsed[1].title, "Second");
}

// 4. Security regression: markup-shaped input is neutralized for tooltip/notification sinks
{
  const malicious = '<img src="https://example.invalid/tracker"> & "<b>evil</b>"';
  const safe = sandbox.neutralizeMarkup(malicious);
  assert.ok(!safe.includes("<img"), "Angle brackets must be escaped");
  assert.strictEqual(
    safe,
    "&lt;img src=&quot;https://example.invalid/tracker&quot;&gt; &amp; &quot;&lt;b&gt;evil&lt;/b&gt;&quot;"
  );
}

// 5. Formatting helpers
{
  assert.strictEqual(sandbox.formatCountdown(165), "2:45");
  assert.strictEqual(sandbox.formatCountdown(5), "0:05");
  assert.strictEqual(sandbox.shortenPath("/home/ferllon/Documents/IdeaVault", "/home/ferllon"), "~/Documents/IdeaVault");
}

console.log("test_model.js: all assertions passed");
